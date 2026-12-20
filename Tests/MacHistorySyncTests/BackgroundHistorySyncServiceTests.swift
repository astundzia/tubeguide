import Foundation
import JavaScriptCore
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideTestSupport
@testable import TubeGuideMacHistorySync

@Suite("BackgroundHistorySyncService")
struct BackgroundHistorySyncServiceTests {
    // MARK: - Sync & SQLite Persistence

    @Test("syncWatchHistoryNow persists parsed /feed/history entries into SQLite and updates status")
    func syncsEntriesIntoSQLiteAndUpdatesStatus() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_910_000)
        let html = Self.makeHistoryHTML(entries: [
            (videoId: "vid_sync_01", length: "12:34", percent: 42),
            (videoId: "vid_sync_02", length: "1:02:05", percent: 95),
            (videoId: "vid_sync_03", length: "05:00", percent: nil) // defaults to 100%
        ])

        let loader = StaticHistoryPageLoader(html: html)
        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: loader,
            clock: clock,
            pollIntervalSec: 1800
        )

        let initialStatus = await service.status()
        #expect(initialStatus == HistorySyncStatus(
            isRunning: false,
            lastSyncAt: nil,
            lastSyncedCount: 0,
            lastError: nil
        ))

        let syncedCount = try await service.syncWatchHistoryNow()
        #expect(syncedCount == 3)

        let postStatus = await service.status()
        #expect(postStatus == HistorySyncStatus(
            isRunning: false,
            lastSyncAt: 1_765_910_000,
            lastSyncedCount: 3,
            lastError: nil
        ))

        let row1 = try #require(try await store.fetchWatchHistory(videoId: "vid_sync_01"))
        #expect(row1 == WatchHistoryEntry(
            videoId: "vid_sync_01",
            watchedAt: 1_765_910_000,
            progressSec: 316, // Int(754.0 * 42.0 / 100.0)
            percentWatched: 42,
            allowReplay: false,
            source: .ytHistorySync
        ))

        let row2 = try #require(try await store.fetchWatchHistory(videoId: "vid_sync_02"))
        #expect(row2 == WatchHistoryEntry(
            videoId: "vid_sync_02",
            watchedAt: 1_765_910_000,
            progressSec: 3538, // Int(3725.0 * 95.0 / 100.0)
            percentWatched: 95,
            allowReplay: false,
            source: .ytHistorySync
        ))

        let row3 = try #require(try await store.fetchWatchHistory(videoId: "vid_sync_03"))
        #expect(row3 == WatchHistoryEntry(
            videoId: "vid_sync_03",
            watchedAt: 1_765_910_000,
            progressSec: 300,
            percentWatched: 100,
            allowReplay: false,
            source: .ytHistorySync
        ))
    }

    // MARK: - Non-Destructive Merge Invariants

    @Test("Preserves allowReplay == true across all existing watch_history sources")
    func preservesAllowReplayTrue() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_920_000)

        try await store.upsertWatchHistoryBatch([
            WatchHistoryEntry(
                videoId: "replay_manual",
                watchedAt: 1_765_900_000,
                progressSec: 120,
                percentWatched: 20,
                allowReplay: true,
                source: .manual
            ),
            WatchHistoryEntry(
                videoId: "replay_local",
                watchedAt: 1_765_900_000,
                progressSec: 300,
                percentWatched: 50,
                allowReplay: true,
                source: .local
            ),
            WatchHistoryEntry(
                videoId: "replay_sync",
                watchedAt: 1_765_900_000,
                progressSec: 600,
                percentWatched: 100,
                allowReplay: true,
                source: .ytHistorySync
            ),
            WatchHistoryEntry(
                videoId: "replay_takeout",
                watchedAt: 1_765_900_000,
                progressSec: 0,
                percentWatched: 100,
                allowReplay: true,
                source: .takeout
            )
        ])

        let html = Self.makeHistoryHTML(entries: [
            (videoId: "replay_manual", length: "10:00", percent: 95),
            (videoId: "replay_local", length: "10:00", percent: 95),
            (videoId: "replay_sync", length: "10:00", percent: 40),
            (videoId: "replay_takeout", length: "10:00", percent: 75)
        ])

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: html),
            clock: clock
        )

        let synced = try await service.syncWatchHistoryNow()
        #expect(synced == 4)

        let manual = try #require(try await store.fetchWatchHistory(videoId: "replay_manual"))
        #expect(manual.allowReplay == true)
        #expect(manual.source == .manual)
        #expect(manual.percentWatched == 95)
        #expect(manual.progressSec == 570)

        let local = try #require(try await store.fetchWatchHistory(videoId: "replay_local"))
        #expect(local.allowReplay == true)
        #expect(local.source == .ytHistorySync) // incoming 95% > local 50%
        #expect(local.percentWatched == 95)
        #expect(local.progressSec == 570)

        let sync = try #require(try await store.fetchWatchHistory(videoId: "replay_sync"))
        #expect(sync.allowReplay == true)
        #expect(sync.source == .ytHistorySync)
        #expect(sync.percentWatched == 100) // never downgraded from 100 to 40
        #expect(sync.progressSec == 600)

        let takeout = try #require(try await store.fetchWatchHistory(videoId: "replay_takeout"))
        #expect(takeout.allowReplay == true)
        #expect(takeout.source == .ytHistorySync)
        #expect(takeout.percentWatched == 100) // never downgraded from 100 to 75
        #expect(takeout.progressSec == 450) // upgraded from 0 to 450
    }

    @Test("Never downgrades progress and preserves .local and .manual sources appropriately")
    func preservesHigherLocalAndManualProgress() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_930_000)

        try await store.upsertWatchHistoryBatch([
            // Local progress higher than incoming sync -> preserve .local, 85%, 510s, watchedAt
            WatchHistoryEntry(
                videoId: "local_higher",
                watchedAt: 1_765_900_000,
                progressSec: 510,
                percentWatched: 85,
                allowReplay: false,
                source: .local
            ),
            // Local progress lower than incoming sync -> upgrade to .ytHistorySync, 90%, 540s
            WatchHistoryEntry(
                videoId: "local_lower",
                watchedAt: 1_765_900_000,
                progressSec: 180,
                percentWatched: 30,
                allowReplay: false,
                source: .local
            ),
            // Manual with lower incoming progress -> preserve .manual, 100%, 600s
            WatchHistoryEntry(
                videoId: "manual_higher",
                watchedAt: 1_765_900_000,
                progressSec: 600,
                percentWatched: 100,
                allowReplay: false,
                source: .manual
            ),
            // Manual with higher incoming progress -> still preserve .manual, upgrade progress
            WatchHistoryEntry(
                videoId: "manual_lower",
                watchedAt: 1_765_900_000,
                progressSec: 60,
                percentWatched: 10,
                allowReplay: false,
                source: .manual
            )
        ])

        let html = Self.makeHistoryHTML(entries: [
            (videoId: "local_higher", length: "10:00", percent: 40),
            (videoId: "local_lower", length: "10:00", percent: 90),
            (videoId: "manual_higher", length: "10:00", percent: 25),
            (videoId: "manual_lower", length: "10:00", percent: 80)
        ])

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: html),
            clock: clock
        )

        let count = try await service.syncWatchHistoryNow()
        #expect(count == 4)

        let localHigher = try #require(try await store.fetchWatchHistory(videoId: "local_higher"))
        #expect(localHigher == WatchHistoryEntry(
            videoId: "local_higher",
            watchedAt: 1_765_900_000,
            progressSec: 510,
            percentWatched: 85,
            allowReplay: false,
            source: .local
        ))

        let localLower = try #require(try await store.fetchWatchHistory(videoId: "local_lower"))
        #expect(localLower == WatchHistoryEntry(
            videoId: "local_lower",
            watchedAt: 1_765_930_000,
            progressSec: 540,
            percentWatched: 90,
            allowReplay: false,
            source: .ytHistorySync
        ))

        let manualHigher = try #require(try await store.fetchWatchHistory(videoId: "manual_higher"))
        #expect(manualHigher == WatchHistoryEntry(
            videoId: "manual_higher",
            watchedAt: 1_765_900_000,
            progressSec: 600,
            percentWatched: 100,
            allowReplay: false,
            source: .manual
        ))

        let manualLower = try #require(try await store.fetchWatchHistory(videoId: "manual_lower"))
        #expect(manualLower == WatchHistoryEntry(
            videoId: "manual_lower",
            watchedAt: 1_765_930_000,
            progressSec: 480,
            percentWatched: 80,
            allowReplay: false,
            source: .manual
        ))
    }

    // MARK: - Error Reporting & Recovery

    @Test("Surfaces loader and parser errors in status().lastError and clears on subsequent success")
    func surfacesErrorsAndRecoversOnNextSuccess() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_940_000)
        let scriptedLoader = ScriptedHistoryPageLoader(responses: [
            .success(Self.makeHistoryHTML(entries: [(videoId: "vid_ok_0001", length: "05:00", percent: 50)])),
            .failure(DomainError.networkError("Timed out loading /feed/history")),
            .success("<html><body>No initial data here</body></html>"),
            .success(Self.makeHistoryHTML(entries: [
                (videoId: "vid_ok_0001", length: "05:00", percent: 100),
                (videoId: "vid_ok_0002", length: "02:00", percent: 60)
            ]))
        ])

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: scriptedLoader,
            clock: clock
        )

        // 1. Initial success
        let firstCount = try await service.syncWatchHistoryNow()
        #expect(firstCount == 1)
        let status1 = await service.status()
        #expect(status1.lastSyncAt == 1_765_940_000)
        #expect(status1.lastSyncedCount == 1)
        #expect(status1.lastError == nil)

        // 2. Loader network failure preserves lastSyncAt/lastSyncedCount and sets lastError
        clock.advance(by: 1800)
        do {
            _ = try await service.syncWatchHistoryNow()
            Issue.record("Expected loader networkError")
        } catch let error as DomainError {
            #expect(error == .networkError("Timed out loading /feed/history"))
        }
        let status2 = await service.status()
        #expect(status2.lastSyncAt == 1_765_940_000)
        #expect(status2.lastSyncedCount == 1)
        #expect(status2.lastError?.contains("Timed out loading /feed/history") == true)

        // 3. Invalid HTML parser failure also captured cleanly in status().lastError
        clock.advance(by: 1800)
        do {
            _ = try await service.syncWatchHistoryNow()
            Issue.record("Expected parser decodingError")
        } catch let error as DomainError {
            if case .decodingError = error {
                // Expected
            } else {
                Issue.record("Expected decodingError, got \(error)")
            }
        }
        let status3 = await service.status()
        #expect(status3.lastSyncAt == 1_765_940_000)
        #expect(status3.lastError?.contains("ytInitialData") == true)

        // 4. Subsequent success updates lastSyncAt, lastSyncedCount, and clears lastError
        clock.advance(by: 1800)
        let fourthCount = try await service.syncWatchHistoryNow()
        #expect(fourthCount == 2)
        let status4 = await service.status()
        #expect(status4.lastSyncAt == 1_765_945_400)
        #expect(status4.lastSyncedCount == 2)
        #expect(status4.lastError == nil)
    }

    // MARK: - Periodic Sync Lifecycle

    @Test("startPeriodicSync runs immediately, repeats across intervals, survives errors, and stops cleanly")
    func periodicSyncLifecycle() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_950_000)
        let gate = PeriodicTickRecorder()

        let scriptedLoader = ScriptedHistoryPageLoader(responses: [
            .success(Self.makeHistoryHTML(entries: [(videoId: "tick_vid_01", length: "04:00", percent: 50)])),
            .failure(DomainError.networkError("Transient offline blip")),
            .success(Self.makeHistoryHTML(entries: [(videoId: "tick_vid_02", length: "04:00", percent: 80)]))
        ])

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: scriptedLoader,
            clock: clock,
            pollIntervalSec: 1800,
            sleepInterval: { seconds in
                await gate.recordSleep(seconds: seconds)
                clock.advance(by: seconds)
                try await Task.sleep(for: .milliseconds(10))
            }
        )

        await service.startPeriodicSync()
        // Duplicate start must be a no-op.
        await service.startPeriodicSync()

        let runningStatus = await service.status()
        #expect(runningStatus.isRunning == true)

        // Wait until all 3 sync attempts have fully completed (each tick sleeps after syncWatchHistoryNow returns).
        let completed = await gate.waitUntilSleepCount(atLeast: 3, timeoutMs: 6000)
        #expect(completed == true)
        #expect(await scriptedLoader.callCount() >= 3)

        await service.stopPeriodicSync()
        let stoppedStatus = await service.status()
        #expect(stoppedStatus.isRunning == false)
        #expect(stoppedStatus.lastError == nil)
        #expect(stoppedStatus.lastSyncedCount == 1)

        let recordedIntervals = await gate.recordedIntervals()
        #expect(recordedIntervals.count >= 2)
        #expect(recordedIntervals.allSatisfy { $0 == 1800 })

        let v1 = try await store.fetchWatchHistory(videoId: "tick_vid_01")
        let v2 = try await store.fetchWatchHistory(videoId: "tick_vid_02")
        #expect(v1?.percentWatched == 50)
        #expect(v2?.percentWatched == 80)

        let callsAfterStop = await scriptedLoader.callCount()
        try await Task.sleep(for: .milliseconds(40))
        #expect(await scriptedLoader.callCount() == callsAfterStop)
    }

    // MARK: - Loader Helpers & OffscreenWKWebViewHistoryLoader Defaults

    @Test("StaticHistoryPageLoader supports html, error, result, and custom provider")
    func staticHistoryPageLoaderVariants() async throws {
        let htmlLoader = StaticHistoryPageLoader(html: "{}")
        #expect(try await htmlLoader.loadHistoryPageHTML() == "{}")

        let errorLoader = StaticHistoryPageLoader(error: DomainError.authenticationRequired)
        await #expect(throws: DomainError.authenticationRequired) {
            _ = try await errorLoader.loadHistoryPageHTML()
        }

        let resultLoader = StaticHistoryPageLoader(result: .success("{\"ok\":true}"))
        #expect(try await resultLoader.loadHistoryPageHTML() == "{\"ok\":true}")

        let providerLoader = StaticHistoryPageLoader { "{\"dynamic\":1}" }
        #expect(try await providerLoader.loadHistoryPageHTML() == "{\"dynamic\":1}")
    }

    @Test("OffscreenWKWebViewHistoryLoader configures defaults and respects pre-cancelled tasks without network")
    func offscreenLoaderDefaultsAndCancellation() async {
        let defaultLoader = OffscreenWKWebViewHistoryLoader()
        #expect(defaultLoader.historyURL.absoluteString == "https://www.youtube.com/feed/history")
        #expect(defaultLoader.timeoutSeconds == OffscreenWKWebViewHistoryLoader.defaultTimeoutSeconds)

        let clampedLoader = OffscreenWKWebViewHistoryLoader(timeoutSeconds: -5)
        #expect(clampedLoader.timeoutSeconds >= 0.1)

        let task = Task {
            try await defaultLoader.loadHistoryPageHTML()
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError for pre-cancelled OffscreenWKWebViewHistoryLoader task")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
    }

    @Test("syncWatchHistoryNow scrapes and caches missing video titles & channels from /feed/history at 0 API quota")
    func cachesScrapedTitlesAndChannelsNonDestructively() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_930_000)

        // Pre-seed one video to confirm sync never overwrites full API-enriched metadata.
        try await store.upsertChannel(TestFixtures.channel(id: "UC_KEEP", title: "Kept Creator", isSubscribed: true))
        try await store.upsertVideo(
            TestFixtures.video(id: "vid_keep_01", channelId: "UC_KEEP", title: "Original Enriched Title", rawDurationSec: 1800)
        )

        let html = """
        <!DOCTYPE html>
        <html><body><script>
        var ytInitialData = {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [
                            {
                              "videoRenderer": {
                                "videoId": "vid_keep_01",
                                "title": { "runs": [{ "text": "Scraped Duplicate Title" }] },
                                "ownerText": {
                                  "runs": [{
                                    "text": "Other Creator",
                                    "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_OTHER_01" } }
                                  }]
                                },
                                "lengthText": { "simpleText": "30:00" }
                              }
                            },
                            {
                              "videoRenderer": {
                                "videoId": "vid_new_002",
                                "title": { "runs": [{ "text": "Building Swift 6 Concurrency Apps" }] },
                                "ownerText": {
                                  "runs": [{
                                    "text": "Swift Lab",
                                    "navigationEndpoint": { "browseEndpoint": { "browseId": "UC_SWIFTLAB" } }
                                  }]
                                },
                                "lengthText": { "simpleText": "18:45" }
                              }
                            }
                          ]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        };
        </script></body></html>
        """

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: html),
            clock: clock
        )
        let synced = try await service.syncWatchHistoryNow()
        #expect(synced == 2)

        // Pre-existing video stays intact
        let kept = try #require(try await store.fetchVideo(id: "vid_keep_01"))
        #expect(kept.title == "Original Enriched Title")
        #expect(kept.rawDurationSec == 1800)

        // Newly scraped video & channel are stored locally as rawDurationSec == 0 stubs so
        // YouTubeDataAPIClient enrichment and channel medianViews are never poisoned.
        let scraped = try #require(try await store.fetchVideo(id: "vid_new_002"))
        #expect(scraped.title == "Building Swift 6 Concurrency Apps")
        #expect(scraped.channelId == "UC_SWIFTLAB")
        #expect(scraped.rawDurationSec == 0)

        let channel = try #require(try await store.fetchChannel(id: "UC_SWIFTLAB"))
        #expect(channel.title == "Swift Lab")
    }

    @Test("syncWatchHistoryNow parses multi-page continuation actions and invokes onHistorySynced callback")
    func multiPageContinuationAndCallback() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_960_000)
        let callbackCounter = CallbackRecorder()

        let combinedPayload = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [{
                            "videoRenderer": {
                              "videoId": "page1_vid_01",
                              "title": { "simpleText": "Page One Video" },
                              "lengthText": { "simpleText": "10:00" },
                              "thumbnailOverlays": [{
                                "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 10 }
                              }]
                            }
                          }]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          },
          "onResponseReceivedActions": [{
            "appendContinuationItemsAction": {
              "continuationItems": [{
                "itemSectionRenderer": {
                  "contents": [{
                    "videoRenderer": {
                      "videoId": "page2_vid_02",
                      "title": { "simpleText": "Page Two Continuation Video" },
                      "lengthText": { "simpleText": "20:00" },
                      "thumbnailOverlays": [{
                        "thumbnailOverlayResumePlaybackRenderer": { "percentDurationWatched": 75 }
                      }]
                    }
                  }]
                }
              }]
            }
          }]
        }
        """

        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: combinedPayload),
            clock: clock,
            onHistorySynced: { count in
                await callbackCounter.record(count: count)
            }
        )

        let synced = try await service.syncWatchHistoryNow()
        #expect(synced == 2)
        #expect(await callbackCounter.counts() == [2])

        let p1 = try #require(try await store.fetchWatchHistory(videoId: "page1_vid_01"))
        let p2 = try #require(try await store.fetchWatchHistory(videoId: "page2_vid_02"))
        #expect(p1.percentWatched == 10)
        #expect(p2.percentWatched == 75)
    }

    @Test("Concurrent syncWatchHistoryNow calls coalesce onto a single in-flight page load")
    func coalescesConcurrentSyncWatchHistoryCalls() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_970_000)
        let html = Self.makeHistoryHTML(entries: [
            (videoId: "coalesce_v1", length: "10:00", percent: 50),
            (videoId: "coalesce_v2", length: "08:00", percent: 90)
        ])

        actor DelayedCountingLoader: HistoryPageLoading {
            private let html: String
            private var loads: Int = 0

            init(html: String) {
                self.html = html
            }

            func loadHistoryPageHTML() async throws -> String {
                loads += 1
                try await Task.sleep(for: .milliseconds(50))
                return html
            }

            func loadCount() -> Int { loads }
        }

        let loader = DelayedCountingLoader(html: html)
        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: loader,
            clock: clock
        )

        async let c1 = service.syncWatchHistoryNow()
        async let c2 = service.syncWatchHistoryNow()
        async let c3 = service.syncWatchHistoryNow()
        async let c4 = service.syncWatchHistoryNow()
        let results = try await [c1, c2, c3, c4]

        #expect(results == [2, 2, 2, 2])
        #expect(await loader.loadCount() == 1)
    }

    @Test("HistoryPageURLPolicy enforces HTTPS YouTube origins and SAPISIDHASH JS hashes cookies verbatim without decodeURIComponent")
    func urlPolicyAndVerbatimCookieHashingJS() throws {
        // Allowed HTTPS YouTube origins
        #expect(HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://www.youtube.com/feed/history")))
        #expect(HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://m.youtube.com/feed/history")))
        #expect(HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://youtube.com/feed/history")))

        // Rejected schemes & hosts
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "http://www.youtube.com/feed/history")))
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://consent.youtube.com/m")))
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://accounts.google.com/ServiceLogin")))
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "https://evil.example.com/feed/history")))
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(URL(string: "file:///etc/passwd")))
        #expect(!HistoryPageURLPolicy.isAllowedYouTubeURL(nil))

        #expect(HistoryPageURLPolicy.isGoogleAccountsURL(URL(string: "https://accounts.google.com/v3/signin")))
        #expect(HistoryPageURLPolicy.isGoogleAccountsURL(URL(string: "https://my.accounts.google.com/")))
        #expect(!HistoryPageURLPolicy.isGoogleAccountsURL(URL(string: "https://www.youtube.com/feed/history")))

        // Verify SAPISIDHASH script compiles cleanly in JavaScriptCore, guards origin, and never decodeURIComponent-mangles cookies.
        let body = HistoryPageScripts.fetchContinuationHistoryScriptBody
        #expect(!body.contains("decodeURIComponent"))
        #expect(body.contains("allowedOrigins"))

        let jsContext = try #require(JSContext())
        var jsException: String?
        jsContext.exceptionHandler = { _, exc in
            jsException = exc?.toString()
        }
        let compiled = jsContext.evaluateScript("(async function(maxPages) { \(body)\n })")
        #expect(jsException == nil)
        #expect(compiled?.isUndefined == false)
    }

    // MARK: - Test Support Helpers

    private static func makeHistoryHTML(
        entries: [(videoId: String, length: String?, percent: Int?)]
    ) -> String {
        let items: [String] = entries.map { entry in
            var fields: [String] = ["\"videoId\": \"\(entry.videoId)\""]
            if let length = entry.length {
                fields.append("\"lengthText\": { \"simpleText\": \"\(length)\" }")
            }
            if let percent = entry.percent {
                fields.append("""
                    "thumbnailOverlays": [{
                      "thumbnailOverlayResumePlaybackRenderer": {
                        "percentDurationWatched": \(percent)
                      }
                    }]
                    """)
            }
            return "{ \"videoRenderer\": { \(fields.joined(separator: ", ")) } }"
        }

        return """
        <!DOCTYPE html>
        <html>
        <body>
        <script>
        var ytInitialData = {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "sectionListRenderer": {
                      "contents": [{
                        "itemSectionRenderer": {
                          "contents": [\(items.joined(separator: ","))]
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        };
        </script>
        </body>
        </html>
        """
    }

    @Test("syncWatchHistoryNow skips videos recorded in PausedWatchHistoryRegistry while importing other YouTube history entries")
    func skipsPausedWatchIgnoredVideoIdsDuringHistorySync() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_960_000)

        // User had TubeGuide playing 'bg_ignored_01' while "Don't Record Watch History" was enabled
        _ = await PausedWatchHistoryRegistry.add(videoId: "bg_ignored_01", in: store, now: clock.nowUnix)

        // Later, YouTube /feed/history contains both the ignored background video and a video watched on phone
        let loader = ScriptedHistoryPageLoader(responses: [
            .success(Self.makeHistoryHTML(entries: [
                (videoId: "bg_ignored_01", length: "20:00", percent: 95),
                (videoId: "phone_watch_02", length: "15:00", percent: 80)
            ]))
        ])

        let service = BackgroundHistorySyncService(store: store, pageLoader: loader, clock: clock)
        let syncedCount = try await service.syncWatchHistoryNow()

        #expect(syncedCount == 1)
        #expect(try await store.fetchWatchHistory(videoId: "bg_ignored_01") == nil)
        let phoneWatch = try #require(try await store.fetchWatchHistory(videoId: "phone_watch_02"))
        #expect(phoneWatch.percentWatched == 80)
        #expect(phoneWatch.source == .ytHistorySync)
    }

    @Test("Enforces pausedIgnoredVideoIds unconditionally, guards recordWatchHistory=false, skips no-op callbacks, and unwinds cancelled waiters promptly")
    func pausedPrivacyGuardsNoOpSuppressionAndWaiterCancellation() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: 1_765_980_000)

        // Pre-seed a partial (5%) row for a video later played while paused
        try await store.upsertWatchHistory(WatchHistoryEntry(
            videoId: "partial_ign",
            watchedAt: clock.nowUnix - 500,
            progressSec: 30,
            percentWatched: 5,
            allowReplay: false,
            source: .local
        ))
        _ = await PausedWatchHistoryRegistry.add(videoId: "partial_ign", in: store, now: clock.nowUnix)

        let callbackRecorder = CallbackRecorder()
        let html = Self.makeHistoryHTML(entries: [
            (videoId: "partial_ign", length: "10:00", percent: 100),
            (videoId: "normal_vid1", length: "10:00", percent: 80)
        ])
        let service = BackgroundHistorySyncService(
            store: store,
            pageLoader: StaticHistoryPageLoader(html: html),
            clock: clock,
            onHistorySynced: { count in await callbackRecorder.record(count: count) }
        )

        // 1. When recordWatchHistory == false, syncWatchHistoryNow returns 0 without writing
        try await store.saveCurationSettings(CurationSettings(recordWatchHistory: false), updatedAt: clock.nowUnix)
        let pausedCount = try await service.syncWatchHistoryNow()
        #expect(pausedCount == 0)
        #expect(try await store.fetchWatchHistory(videoId: "normal_vid1") == nil)

        // 2. Re-enable recordWatchHistory: partial_ign MUST remain 5% (never upgraded to 100%)
        try await store.saveCurationSettings(CurationSettings(recordWatchHistory: true), updatedAt: clock.nowUnix + 1)
        let synced1 = try await service.syncWatchHistoryNow()
        #expect(synced1 == 1)
        #expect(try await store.fetchWatchHistory(videoId: "partial_ign")?.percentWatched == 5)
        #expect(try await store.fetchWatchHistory(videoId: "normal_vid1")?.percentWatched == 80)
        #expect(await callbackRecorder.counts() == [1])

        // 3. No-op re-poll with identical data must NOT fire onHistorySynced again
        _ = try await service.syncWatchHistoryNow()
        #expect(await callbackRecorder.counts() == [1])

        // 4. DOM fallback missing progress sentinel parses as 0% (never 100%)
        let domPayload = """
        {
          "contents": null,
          "onResponseReceivedActions": [{
            "appendContinuationItemsAction": {
              "continuationItems": [{
                "videoRenderer": {
                  "videoId": "dom_miss_01",
                  "title": { "simpleText": "DOM Fallback Card" },
                  "tgDomFallbackMissingProgress": true
                }
              }]
            }
          }]
        }
        """
        let parsedDom = try YouTubeInitialDataParser().parseHistoryItems(from: domPayload, syncedAt: clock.nowUnix)
        #expect(parsedDom.first?.entry.percentWatched == 0)

        // 5. Cancelling one coalesced waiter unwinds immediately without blocking on sibling waiter
        let slowLoader = StaticHistoryPageLoader {
            try await Task.sleep(for: .milliseconds(250))
            return html
        }
        let coalescedService = BackgroundHistorySyncService(store: store, pageLoader: slowLoader, clock: clock)
        let waiterA = Task { try await coalescedService.syncWatchHistoryNow() }
        let waiterB = Task { try await coalescedService.syncWatchHistoryNow() }
        try await Task.sleep(for: .milliseconds(20))
        waiterA.cancel()
        let startCancel = ContinuousClock.now
        do {
            _ = try await waiterA.value
            Issue.record("Expected CancellationError for cancelled waiterA")
        } catch is CancellationError {
            #expect(ContinuousClock.now - startCancel < .milliseconds(120))
        }
        let bResult = try await waiterB.value
        #expect(bResult == 1)
    }
}

private actor ScriptedHistoryPageLoader: HistoryPageLoading {
    private let responses: [Result<String, any Error>]
    private var calls: Int = 0

    init(responses: [Result<String, any Error>]) {
        self.responses = responses
    }

    func loadHistoryPageHTML() async throws -> String {
        let index = min(calls, max(0, responses.count - 1))
        calls += 1
        guard !responses.isEmpty else {
            return "{}"
        }
        return try responses[index].get()
    }

    func callCount() -> Int {
        calls
    }

    func waitUntilCallCount(atLeast target: Int, timeoutMs: Int) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while calls < target {
            if ContinuousClock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private actor PeriodicTickRecorder {
    private var intervals: [Int] = []

    func recordSleep(seconds: Int) {
        intervals.append(seconds)
    }

    func recordedIntervals() -> [Int] {
        intervals
    }

    func waitUntilSleepCount(atLeast target: Int, timeoutMs: Int) async -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(timeoutMs)
        while intervals.count < target {
            if ContinuousClock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private actor CallbackRecorder {
    private var values: [Int] = []

    func record(count: Int) {
        values.append(count)
    }

    func counts() -> [Int] {
        values
    }
}
