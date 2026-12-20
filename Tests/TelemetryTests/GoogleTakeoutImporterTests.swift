import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
@testable import TubeGuideTelemetry

@Suite("GoogleTakeoutImporter")
struct GoogleTakeoutImporterTests {

    @Test("Imports realistic Google Takeout JSON with mixed timestamps, deleted videos, non-video entries, and deduplication")
    func importsRealisticTakeoutJSON() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store)

        // Note: Real Google Takeout encodes '=' and '&' with Gson HTML-safe escapes (\u003d, \u0026)
        // and lists watches newest-first, though duplicate entries may appear in either order.
        let json = #"""
        [
          {
            "header": "YouTube",
            "title": "Watched Deep Dive \"Systems\" {Part 1} \\ Recap",
            "titleUrl": "https://www.youtube.com/watch?v\u003dvidAlpha_01\u0026t\u003d12s",
            "subtitles": [
              {
                "name": "Engineering Channel",
                "url": "https://www.youtube.com/channel/UC_ENG_01"
              }
            ],
            "time": "2025-11-14T18:42:31.482Z",
            "products": ["YouTube"],
            "activityControls": ["YouTube watch history"]
          },
          {
            "header": "YouTube",
            "title": "Watched Deep Dive Earlier Watch (Duplicate Older)",
            "titleUrl": "https://m.youtube.com/watch?v=vidAlpha_01",
            "time": "2025-10-01T08:00:00Z",
            "products": ["YouTube"]
          },
          {
            "header": "YouTube Music",
            "title": "Watched Synthwave Live Session",
            "titleUrl": "https://music.youtube.com/watch?v=vidMusic_02&list=RDAMVMvidMusic_02",
            "time": "2025-11-12T22:01:05Z",
            "products": ["YouTube"]
          },
          {
            "header": "YouTube",
            "title": "Watched a video that has been removed",
            "time": "2025-11-10T09:15:00.123456Z",
            "products": ["YouTube"]
          },
          {
            "header": "YouTube",
            "title": "Viewed community post",
            "titleUrl": "https://www.youtube.com/post/UgkxNotAVideo",
            "time": "2025-11-09T12:00:00Z"
          },
          {
            "header": "YouTube",
            "title": "Opened playlist only",
            "titleUrl": "https://www.youtube.com/playlist?list=PL1234567",
            "time": "2025-11-08T12:00:00Z"
          },
          {
            "header": "YouTube",
            "title": "Watched Short Clip (Older First)",
            "titleUrl": "https://www.youtube.com/shorts/vidShort_03?feature=share",
            "time": "2025-11-01T10:00:00+02:00"
          },
          {
            "header": "YouTube",
            "title": "Watched Short Clip (Newer Second)",
            "titleUrl": "https://youtu.be/vidShort_03",
            "time": "2025-11-05T05:30:00.5-05:00"
          },
          {
            "header": "YouTube",
            "title": "Broken Timestamp Entry",
            "titleUrl": "https://www.youtube.com/watch?v=vidBadTm_04",
            "time": "not-an-iso-date"
          },
          {
            "header": "YouTube",
            "titleUrl": 12345,
            "time": "2025-11-01T10:00:00Z"
          },
          null,
          {
            "title": "Minimal Entry Without Header",
            "titleUrl": "https://www.youtube.com/embed/vidEmbed_05",
            "time": "2025-11-03T15:00:00.75Z"
          }
        ]
        """#

        let summary = try await importer.importTakeoutJSON(data: Data(json.utf8))

        #expect(summary.totalEntries == 12)
        #expect(summary.importedCount == 4)
        #expect(summary.skippedDuplicates == 2)
        #expect(summary.malformedCount == 6)
        #expect(summary.importedCount + summary.skippedDuplicates + summary.malformedCount == summary.totalEntries)

        let alpha = try #require(await store.fetchWatchHistory(videoId: "vidAlpha_01"))
        #expect(alpha.watchedAt == 1_763_145_751) // 2025-11-14T18:42:31Z (newer kept)
        #expect(alpha.source == .takeout)
        #expect(alpha.percentWatched == 100)
        #expect(alpha.progressSec == 0)
        #expect(alpha.allowReplay == false)

        let music = try #require(await store.fetchWatchHistory(videoId: "vidMusic_02"))
        #expect(music.watchedAt == 1_762_984_865) // 2025-11-12T22:01:05Z
        #expect(music.source == .takeout)

        let short = try #require(await store.fetchWatchHistory(videoId: "vidShort_03"))
        #expect(short.watchedAt == 1_762_338_600) // 2025-11-05T05:30:00-05:00 == 2025-11-05T10:30:00Z
        #expect(short.source == .takeout)

        let embed = try #require(await store.fetchWatchHistory(videoId: "vidEmbed_05"))
        #expect(embed.watchedAt == 1_762_182_000) // 2025-11-03T15:00:00Z
        #expect(embed.source == .takeout)

        #expect(try await store.fetchWatchHistory(videoId: "vidBadTm_04") == nil)
    }

    @Test("Never overwrites existing local progress, manual overrides, or allowReplay entries on import and re-import")
    func preservesExistingProtectedWatchHistoryEntries() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)

        let existingLocal = WatchHistoryEntry(
            videoId: "vidLocal_01",
            watchedAt: 1_700_000_000,
            progressSec: 425,
            percentWatched: 68,
            allowReplay: false,
            source: .local
        )
        let existingManualAllowReplay = WatchHistoryEntry(
            videoId: "vidReplay02",
            watchedAt: 1_700_000_100,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: true,
            source: .manual
        )
        let existingManualWatched = WatchHistoryEntry(
            videoId: "vidManual03",
            watchedAt: 1_700_000_200,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: false,
            source: .manual
        )
        let existingTakeoutAllowReplay = WatchHistoryEntry(
            videoId: "vidTkRply04",
            watchedAt: 1_700_000_300,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: true,
            source: .takeout
        )
        let existingTakeoutOlder = WatchHistoryEntry(
            videoId: "vidTkUpd_05",
            watchedAt: 1_700_000_400,
            progressSec: 0,
            percentWatched: 100,
            allowReplay: false,
            source: .takeout
        )
        let existingTvos = WatchHistoryEntry(
            videoId: "vidTvos__06",
            watchedAt: 1_700_000_500,
            progressSec: 610,
            percentWatched: 92,
            allowReplay: false,
            source: .tvos
        )

        try await store.upsertWatchHistoryBatch([
            existingLocal,
            existingManualAllowReplay,
            existingManualWatched,
            existingTakeoutAllowReplay,
            existingTakeoutOlder,
            existingTvos
        ])

        // All Takeout timestamps below are NEWER (2025-12-01) than existing records (2023-11-14).
        let json = """
        [
          { "title": "Local Video", "titleUrl": "https://www.youtube.com/watch?v=vidLocal_01", "time": "2025-12-01T00:00:00Z" },
          { "title": "Manual Replay", "titleUrl": "https://www.youtube.com/watch?v=vidReplay02", "time": "2025-12-01T00:01:00Z" },
          { "title": "Manual Watched", "titleUrl": "https://www.youtube.com/watch?v=vidManual03", "time": "2025-12-01T00:02:00Z" },
          { "title": "Takeout With AllowReplay", "titleUrl": "https://www.youtube.com/watch?v=vidTkRply04", "time": "2025-12-01T00:03:00Z" },
          { "title": "Takeout Newer Timestamp", "titleUrl": "https://www.youtube.com/watch?v=vidTkUpd_05", "time": "2025-12-01T00:04:00Z" },
          { "title": "tvOS Playback", "titleUrl": "https://www.youtube.com/watch?v=vidTvos__06", "time": "2025-12-01T00:05:00Z" },
          { "title": "Brand New Video", "titleUrl": "https://www.youtube.com/watch?v=vidBrand_07", "time": "2025-12-01T00:06:00Z" }
        ]
        """

        let importer = GoogleTakeoutImporter(store: store, batchSize: 3)
        let firstPass = try await importer.importTakeoutJSON(data: Data(json.utf8))

        #expect(firstPass.totalEntries == 7)
        #expect(firstPass.importedCount == 2) // vidTkUpd_05 updated + vidBrand_07 inserted
        #expect(firstPass.skippedDuplicates == 5)
        #expect(firstPass.malformedCount == 0)

        // Protected records must remain byte-for-byte identical.
        #expect(try await store.fetchWatchHistory(videoId: "vidLocal_01") == existingLocal)
        #expect(try await store.fetchWatchHistory(videoId: "vidReplay02") == existingManualAllowReplay)
        #expect(try await store.fetchWatchHistory(videoId: "vidManual03") == existingManualWatched)
        #expect(try await store.fetchWatchHistory(videoId: "vidTkRply04") == existingTakeoutAllowReplay)
        #expect(try await store.fetchWatchHistory(videoId: "vidTvos__06") == existingTvos)

        // Unprotected older takeout record updated to newer timestamp; new video added.
        let updated = try #require(await store.fetchWatchHistory(videoId: "vidTkUpd_05"))
        #expect(updated.watchedAt == 1_764_547_440) // 2025-12-01T00:04:00Z
        #expect(updated.source == .takeout)
        #expect(updated.allowReplay == false)

        let brandNew = try #require(await store.fetchWatchHistory(videoId: "vidBrand_07"))
        #expect(brandNew.watchedAt == 1_764_547_560) // 2025-12-01T00:06:00Z
        #expect(brandNew.source == .takeout)
        #expect(brandNew.percentWatched == 100)
        #expect(brandNew.progressSec == 0)
        #expect(brandNew.allowReplay == false)

        // Re-importing the exact same Takeout JSON must be fully idempotent.
        let secondPass = try await importer.importTakeoutJSON(data: Data(json.utf8))
        #expect(secondPass.totalEntries == 7)
        #expect(secondPass.importedCount == 0)
        #expect(secondPass.skippedDuplicates == 7)
        #expect(secondPass.malformedCount == 0)
    }

    @Test("Cross-batch deduplication produces batch-size-invariant results and keeps newest timestamp")
    func crossBatchDeduplicationIsBatchSizeInvariant() async throws {
        let json = """
        [
          { "titleUrl": "https://www.youtube.com/watch?v=dupVid_0001", "time": "2024-01-01T00:00:00Z" },
          { "titleUrl": "https://www.youtube.com/watch?v=uniqVid_002", "time": "2024-02-01T00:00:00Z" },
          { "titleUrl": "https://www.youtube.com/watch?v=dupVid_0001", "time": "2025-06-01T12:00:00Z" },
          { "titleUrl": "https://www.youtube.com/watch?v=uniqVid_003", "time": "2024-03-01T00:00:00Z" },
          { "titleUrl": "https://www.youtube.com/watch?v=dupVid_0001", "time": "2024-05-01T00:00:00Z" }
        ]
        """
        let data = Data(json.utf8)

        let storeSmallBatch = try SQLiteDatabaseStore(inMemory: true)
        let storeLargeBatch = try SQLiteDatabaseStore(inMemory: true)

        // Pre-seed dupVid_0001 with an intermediate unprotected .takeout timestamp (2025-01-01)
        // so batch 1 sees an older timestamp (2024-01-01) and batch 2 sees a newer one (2025-06-01).
        let seed = WatchHistoryEntry(
            videoId: "dupVid_0001",
            watchedAt: 1_735_689_600, // 2025-01-01T00:00:00Z
            progressSec: 0,
            percentWatched: 100,
            allowReplay: false,
            source: .takeout
        )
        try await storeSmallBatch.upsertWatchHistory(seed)
        try await storeLargeBatch.upsertWatchHistory(seed)

        let summarySmall = try await GoogleTakeoutImporter(store: storeSmallBatch, batchSize: 1)
            .importTakeoutJSON(data: data)
        let summaryLarge = try await GoogleTakeoutImporter(store: storeLargeBatch, batchSize: 500)
            .importTakeoutJSON(data: data)

        #expect(summarySmall == summaryLarge)
        #expect(summarySmall.totalEntries == 5)
        #expect(summarySmall.importedCount == 3) // dupVid_0001 updated + 2 unique videos
        #expect(summarySmall.skippedDuplicates == 2)
        #expect(summarySmall.malformedCount == 0)

        let smallFinal = try await storeSmallBatch.fetchAllWatchHistory()
        let largeFinal = try await storeLargeBatch.fetchAllWatchHistory()
        #expect(smallFinal == largeFinal)

        let dupRow = try #require(await storeSmallBatch.fetchWatchHistory(videoId: "dupVid_0001"))
        #expect(dupRow.watchedAt == 1_748_779_200) // 2025-06-01T12:00:00Z
    }

    @Test("Handles UTF-8 BOM, multi-byte emoji/CJK strings, and escape sequences split across tiny chunks")
    func handlesChunkBoundarySplitting() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store, batchSize: 2, chunkSize: 7)

        let bom = Data([0xEF, 0xBB, 0xBF])
        let body = #"""
        [
          {
            "header": "YouTube",
            "title": "🎬 日本語テスト \"quoted } ] [ {\" trailing backslash \\",
            "titleUrl": "https://www.youtube.com/watch?v=utf8Vid_001",
            "time": "2025-07-04T12:34:56.789Z"
          },
          {
            "header": "YouTube",
            "title": "Second 🎥 Entry with \\\"escaped\\\"",
            "titleUrl": "https://youtu.be/utf8Vid_002",
            "time": "2025-07-05T01:02:03Z"
          }
        ]
        """#
        var payload = bom
        payload.append(Data(body.utf8))

        let summary = try await importer.importTakeoutJSON(data: payload)

        #expect(summary == TakeoutImportSummary(
            totalEntries: 2,
            importedCount: 2,
            skippedDuplicates: 0,
            malformedCount: 0
        ))
        #expect(try await store.fetchWatchHistory(videoId: "utf8Vid_001")?.watchedAt == 1_751_632_496)
        #expect(try await store.fetchWatchHistory(videoId: "utf8Vid_002")?.watchedAt == 1_751_677_323)
    }

    @Test("Empty JSON array imports cleanly with zero counts")
    func emptyArraySucceeds() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store)

        let summary = try await importer.importTakeoutJSON(data: Data("  [ \n\t ]  ".utf8))
        #expect(summary == TakeoutImportSummary(totalEntries: 0, importedCount: 0, skippedDuplicates: 0, malformedCount: 0))
        #expect(try await store.fetchAllWatchHistory().isEmpty)
    }

    @Test("Invalid or truncated JSON throws DomainError.decodingError")
    func invalidAndTruncatedJSONThrowsDecodingError() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store)

        let invalidPayloads: [(label: String, content: String)] = [
            ("empty", ""),
            ("whitespace-only", "   \n\t  "),
            ("top-level object", #"{"titleUrl":"https://youtu.be/dQw4w9WgXcQ","time":"2025-01-01T00:00:00Z"}"#),
            ("top-level string", #""not an array""#),
            ("top-level number", "42"),
            ("truncated array", #"[{"titleUrl":"https://youtu.be/dQw4w9WgXcQ","time":"2025-01-01T00:00:00Z""#),
            ("truncated string", #"[{"title":"unterminated"#),
            ("unclosed array", #"[{"titleUrl":"https://youtu.be/dQw4w9WgXcQ","time":"2025-01-01T00:00:00Z"}"#),
            ("mismatched delimiters", #"[{"nested":[1, 2}}]"#),
            ("trailing comma", #"[{"titleUrl":"https://youtu.be/dQw4w9WgXcQ","time":"2025-01-01T00:00:00Z"},]"#),
            ("missing comma", #"[{"a":1} {"b":2}]"#),
            ("double comma", #"[{"a":1},,{"b":2}]"#),
            ("trailing garbage", #"[] trailing"#),
            ("corrupt object syntax", #"[{"title": broken}]"#),
            ("corrupt primitive syntax", #"[tru]"#)
        ]

        for payload in invalidPayloads {
            var threwDecodingError = false
            do {
                _ = try await importer.importTakeoutJSON(data: Data(payload.content.utf8))
            } catch let error as DomainError {
                if case .decodingError = error {
                    threwDecodingError = true
                }
            }
            #expect(threwDecodingError, "Expected DomainError.decodingError for case '\(payload.label)'")
        }
    }

    @Test("Missing file URL throws DomainError.notFound")
    func missingFileThrowsNotFound() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store)
        let missingURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-nonexistent-\(UUID().uuidString).json")

        var threwNotFound = false
        do {
            _ = try await importer.importTakeoutJSON(from: missingURL)
        } catch let error as DomainError {
            if case .notFound = error {
                threwNotFound = true
            }
        }
        #expect(threwNotFound)
    }

    @Test("Streaming file import of 5,000 generated Takeout entries verifies counts, batching, and fast completion")
    func streamingFileImportWith5000Entries() async throws {
        let backingStore = try SQLiteDatabaseStore(inMemory: true)
        let spyStore = BatchTrackingDatabaseStore(wrapping: backingStore)
        let batchSize = 500
        let importer = GoogleTakeoutImporter(store: spyStore, batchSize: batchSize)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-takeout-5000-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
        }

        // Generate 5,000 realistic Google Takeout entries:
        // - Every 20th entry (i % 20 == 0): removed video with no titleUrl -> 250 malformed
        // - Every 20th entry (i % 20 == 1): non-video YouTube post URL -> 250 malformed
        // - Every 10th entry (i % 10 == 2): duplicate of video 000003 with an older or newer timestamp -> 500 entries
        //   (first one at i == 2 imports video `dupTarget01`; remaining 499 are duplicates -> 499 skippedDuplicates)
        // - Remaining 4,000 entries: unique valid videos
        // Expected totals:
        //   totalEntries = 5,000
        //   malformedCount = 500
        //   importedCount = 4,001 (4,000 unique + 1 dupTarget01)
        //   skippedDuplicates = 499
        let totalCount = 5_000
        let baseEpoch = 1_700_000_000 // 2023-11-14T22:13:20Z
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        var jsonLines: [String] = []
        jsonLines.reserveCapacity(totalCount + 2)
        jsonLines.append("[")

        var expectedNewestDupEpoch = 0

        for i in 0..<totalCount {
            let suffix = i == totalCount - 1 ? "" : ","
            let timestampEpoch = baseEpoch + i * 60
            let dateString = isoFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestampEpoch)))

            if i % 20 == 0 {
                jsonLines.append("""
                {"header":"YouTube","title":"Watched a video that has been removed","time":"\(dateString)"}\(suffix)
                """)
            } else if i % 20 == 1 {
                jsonLines.append("""
                {"header":"YouTube","title":"Viewed a post","titleUrl":"https://www.youtube.com/post/UgkxPost\(i)","time":"\(dateString)"}\(suffix)
                """)
            } else if i % 10 == 2 {
                expectedNewestDupEpoch = max(expectedNewestDupEpoch, timestampEpoch)
                jsonLines.append("""
                {"header":"YouTube","title":"Watched Replayed Video #\(i)","titleUrl":"https://www.youtube.com/watch?v=dupTarget01&t=5s","time":"\(dateString)"}\(suffix)
                """)
            } else {
                let videoId = String(format: "vid_%07d", i)
                let urlVariant: String
                switch i % 4 {
                case 0: urlVariant = "https://www.youtube.com/watch?v=\(videoId)"
                case 1: urlVariant = "https://youtu.be/\(videoId)"
                case 2: urlVariant = "https://www.youtube.com/shorts/\(videoId)"
                default: urlVariant = "https://music.youtube.com/watch?v=\(videoId)"
                }
                jsonLines.append("""
                {"header":"YouTube","title":"Watched Video \(i)","titleUrl":"\(urlVariant)","subtitles":[{"name":"Creator \(i % 50)"}],"time":"\(dateString)","products":["YouTube"]}\(suffix)
                """)
            }
        }
        jsonLines.append("]")

        let payload = jsonLines.joined(separator: "\n")
        try Data(payload.utf8).write(to: tempURL, options: .atomic)

        let clock = ContinuousClock()
        let start = clock.now
        let summary = try await importer.importTakeoutJSON(from: tempURL)
        let elapsed = clock.now - start

        #expect(summary.totalEntries == 5_000)
        #expect(summary.importedCount == 4_001)
        #expect(summary.skippedDuplicates == 499)
        #expect(summary.malformedCount == 500)
        #expect(summary.importedCount + summary.skippedDuplicates + summary.malformedCount == 5_000)

        let storedRows = try await backingStore.fetchAllWatchHistory()
        #expect(storedRows.count == 4_001)

        let dupRecord = try #require(await backingStore.fetchWatchHistory(videoId: "dupTarget01"))
        #expect(dupRecord.watchedAt == expectedNewestDupEpoch)
        #expect(dupRecord.source == .takeout)
        #expect(dupRecord.percentWatched == 100)
        #expect(dupRecord.progressSec == 0)
        #expect(dupRecord.allowReplay == false)

        // Verify writes occurred in bounded batches (<= batchSize) across multiple batch calls.
        let batchSizes = await spyStore.recordedBatchSizes()
        #expect(batchSizes.count >= 8) // 4,001 entries across batchSize 500 => >= 9 batches
        #expect(batchSizes.allSatisfy { $0 > 0 && $0 <= batchSize })

        // Verify O(N^2) full-table scans and N+1 watch_history queries are eliminated:
        // per-batch `fetchWatchHistory(videoIds:)` and `insert*IfAbsent` avoid full-table
        // `fetchAllChannels` / `fetchAllWatchHistory` scans and per-video loops entirely.
        #expect(await spyStore.recordedFetchAllChannelsCount() == 0)
        #expect(await spyStore.recordedFetchAllWatchHistoryCount() == 0)
        #expect(await spyStore.recordedSingleWatchHistoryFetchCount() == 0)

        // Fast completion check (< 5 seconds; typically well under 250ms).
        #expect(elapsed < .seconds(5))
    }

    @Test("ISO8601TimestampParser matches Foundation ISO8601DateFormatter and rejects invalid dates")
    func timestampParserAccuracyAndValidation() {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        let validSamples = [
            "1970-01-01T00:00:00Z",
            "2000-02-29T12:34:56Z",
            "2024-02-29T23:59:59.999Z",
            "2025-11-14T18:42:31.482Z",
            "2025-11-14T18:42:31.5Z",
            "2025-11-14T18:42:31.123456Z",
            "2025-11-14T20:42:31+02:00",
            "2025-11-14T13:12:31-05:30",
            "2025-11-14T20:42:31.789+02:00"
        ]

        for sample in validSamples {
            let parsed = ISO8601TimestampParser.parseUnixSeconds(sample)
            let expectedDate = fractional.date(from: sample) ?? standard.date(from: sample)
            #expect(parsed != nil, "Expected valid timestamp for \(sample)")
            if let expectedDate {
                #expect(parsed == Int(expectedDate.timeIntervalSince1970), "Mismatch for \(sample)")
            }
        }

        let invalidSamples = [
            "",
            "not-a-date",
            "2025-11-14",
            "2025-11-14T18:42:31",
            "2025-02-29T12:00:00Z",
            "1900-02-29T12:00:00Z",
            "2025-13-01T00:00:00Z",
            "2025-04-31T00:00:00Z",
            "2025-11-14T24:00:00Z",
            "2025-11-14T18:60:00Z",
            "2025-11-14T18:42:60Z",
            "2025-11-14T18:42:31.Z",
            "2025-11-14T18:42:31Zextra",
            "2025-11-14T18:42:31+25:00"
        ]

        for sample in invalidSamples {
            #expect(ISO8601TimestampParser.parseUnixSeconds(sample) == nil, "Expected nil for \(sample)")
        }
    }

    @Test("Non-destructively caches video titles and subtitle channels from Takeout JSON at 0 API quota")
    func cachesVideoTitlesAndChannelsNonDestructively() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store)

        // Pre-seed one already-enriched video to confirm Takeout never overwrites full metadata.
        try await store.upsertChannel(Channel(channelId: "UC_PRE", title: "Full Creator", isSubscribed: true))
        try await store.upsertVideo(
            Video(
                videoId: "vidPreEnr01",
                channelId: "UC_PRE",
                title: "Full Enriched Title",
                publishedAt: 1_760_000_000,
                rawDurationSec: 1200,
                effectiveDurationSec: 1150,
                fetchedAt: 1_760_000_000
            )
        )

        let json = #"""
        [
          {
            "header": "YouTube",
            "title": "Watched Full Enriched Title (Takeout Duplicate)",
            "titleUrl": "https://www.youtube.com/watch?v=vidPreEnr01",
            "subtitles": [{ "name": "Other Name", "url": "https://www.youtube.com/channel/UC_OTHER" }],
            "time": "2025-11-15T10:00:00Z"
          },
          {
            "header": "YouTube",
            "title": "Watched Sourdough Baking & Cast Iron Steak",
            "titleUrl": "https://www.youtube.com/watch?v=vidTakeout2",
            "subtitles": [{ "name": "Bistro Kitchen", "url": "https://www.youtube.com/channel/UC_BISTRO_99" }],
            "time": "2025-11-14T18:00:00Z"
          }
        ]
        """#

        let summary = try await importer.importTakeoutJSON(data: Data(json.utf8))
        #expect(summary.importedCount == 2)

        // Existing enriched video must be preserved untouched.
        let preserved = try #require(await store.fetchVideo(id: "vidPreEnr01"))
        #expect(preserved.title == "Full Enriched Title")
        #expect(preserved.rawDurationSec == 1200)

        // New video & channel should be cached with "Watched " stripped.
        let cachedVideo = try #require(await store.fetchVideo(id: "vidTakeout2"))
        #expect(cachedVideo.title == "Sourdough Baking & Cast Iron Steak")
        #expect(cachedVideo.channelId == "UC_BISTRO_99")

        let cachedChannel = try #require(await store.fetchChannel(id: "UC_BISTRO_99"))
        #expect(cachedChannel.title == "Bistro Kitchen")
    }

    @Test("StreamingJSONArrayScanner enforces maxElementBytes and shrinks oversized buffer capacity after emit")
    func scannerEnforcesMaxElementBytesAndReleasesOversizedCapacity() throws {
        // 1. Custom small limit rejects oversized object, string, and primitive elements.
        var tinyScanner = StreamingJSONArrayScanner(maxElementBytes: 64)
        let oversizedObj = Data(#"[{"title":"\#(String(repeating: "A", count: 80))"}]"#.utf8)
        var threwOversized = false
        do {
            _ = try tinyScanner.feed(oversizedObj)
        } catch let error as DomainError {
            if case .decodingError = error {
                threwOversized = true
            }
        }
        #expect(threwOversized)

        // 2. Default 1 MiB scanner allows an 80 KB element and releases peak capacity (> 65,536) after emitting it.
        var defaultScanner = StreamingJSONArrayScanner()
        let largeTitle = String(repeating: "X", count: 80_000)
        let payload = Data(#"[{"title":"\#(largeTitle)"},{"title":"small"}]"#.utf8)
        let elements = try defaultScanner.feed(payload)
        try defaultScanner.finish()
        #expect(elements.count == 2)
        #expect(defaultScanner.elementBufferCapacityForTesting <= 65_536)

        // 3. Exceeding the default 1 MiB cap throws DomainError.decodingError.
        var capScanner = StreamingJSONArrayScanner()
        let overOneMiB = Data(#"[{"title":"\#(String(repeating: "Z", count: StreamingJSONArrayScanner.defaultMaxElementBytes + 16))"}]"#.utf8)
        var threwOverCap = false
        do {
            _ = try capScanner.feed(overOneMiB)
        } catch let error as DomainError {
            if case .decodingError = error {
                threwOverCap = true
            }
        }
        #expect(threwOverCap)
    }

    @Test("GoogleTakeoutImporter flushes trailing duplicate metadata and tolerates a lone UTF-16 surrogate entry")
    func flushesTrailingDuplicateMetadataAndToleratesLoneSurrogate() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let importer = GoogleTakeoutImporter(store: store, batchSize: 1)

        // Entry 1 (newer) has no title metadata and flushes in batch 1.
        // Entry 2 (older duplicate) carries title & channel metadata; must STILL flush at finalize().
        // Entry 3 has a lone UTF-16 surrogate in its title; must count as malformed without aborting Entry 4.
        let json = #"""
        [
          {
            "titleUrl": "https://www.youtube.com/watch?v=vidTrail_01",
            "time": "2025-12-02T10:00:00Z"
          },
          {
            "title": "Watched Recovered Metadata Title",
            "titleUrl": "https://www.youtube.com/watch?v=vidTrail_01",
            "subtitles": [{ "name": "Recovered Creator", "url": "https://www.youtube.com/channel/UC_RECOV_01" }],
            "time": "2025-12-01T10:00:00Z"
          },
          {
            "title": "Watched Broken \uD83D Surrogate",
            "titleUrl": "https://www.youtube.com/watch?v=vidSurr__02",
            "time": "2025-12-03T10:00:00Z"
          },
          {
            "title": "Watched Healthy Final Entry",
            "titleUrl": "https://www.youtube.com/watch?v=vidGood__03",
            "time": "2025-12-04T10:00:00Z"
          }
        ]
        """#

        let summary = try await importer.importTakeoutJSON(data: Data(json.utf8))
        #expect(summary.totalEntries == 4)
        #expect(summary.importedCount == 2)
        #expect(summary.skippedDuplicates == 1)
        #expect(summary.malformedCount == 1)

        let trailingVideo = try #require(await store.fetchVideo(id: "vidTrail_01"))
        #expect(trailingVideo.title == "Recovered Metadata Title")
        #expect(trailingVideo.channelId == "UC_RECOV_01")
        #expect(try await store.fetchWatchHistory(videoId: "vidGood__03") != nil)
    }
}

// MARK: - Test Helper Spy Store

private actor BatchTrackingDatabaseStore: DatabaseStore {
    private let wrapped: any DatabaseStore
    private var batchSizes: [Int] = []
    private var fetchAllChannelsCount: Int = 0
    private var fetchAllWatchHistoryCount: Int = 0
    private var singleWatchHistoryFetchCount: Int = 0

    init(wrapping store: any DatabaseStore) {
        self.wrapped = store
    }

    func recordedBatchSizes() -> [Int] {
        batchSizes
    }

    func recordedFetchAllChannelsCount() -> Int {
        fetchAllChannelsCount
    }

    func recordedFetchAllWatchHistoryCount() -> Int {
        fetchAllWatchHistoryCount
    }

    func recordedSingleWatchHistoryFetchCount() -> Int {
        singleWatchHistoryFetchCount
    }

    func backupDatabase(to destinationURL: URL) async throws {
        try await wrapped.backupDatabase(to: destinationURL)
    }

    // ChannelRepository
    func upsertChannel(_ channel: Channel) async throws { try await wrapped.upsertChannel(channel) }
    func upsertChannels(_ channels: [Channel]) async throws { try await wrapped.upsertChannels(channels) }
    func insertChannelsIfAbsent(_ channels: [Channel]) async throws {
        try await wrapped.insertChannelsIfAbsent(channels)
    }
    func fetchChannel(id: String) async throws -> Channel? { try await wrapped.fetchChannel(id: id) }
    func fetchAllChannels() async throws -> [Channel] {
        fetchAllChannelsCount += 1
        return try await wrapped.fetchAllChannels()
    }
    func fetchSubscribedChannels() async throws -> [Channel] { try await wrapped.fetchSubscribedChannels() }
    func fetchBlockedChannels() async throws -> [Channel] { try await wrapped.fetchBlockedChannels() }
    func setChannelBlocked(channelId: String, isBlocked: Bool) async throws { try await wrapped.setChannelBlocked(channelId: channelId, isBlocked: isBlocked) }
    func updateChannelRSSMetadata(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int) async throws {
        try await wrapped.updateChannelRSSMetadata(channelId: channelId, etag: etag, lastModified: lastModified, lastPolledAt: lastPolledAt)
    }
    func updateChannelMedianViews(channelId: String, medianViews: Int) async throws {
        try await wrapped.updateChannelMedianViews(channelId: channelId, medianViews: medianViews)
    }

    // ThemeRepository
    func upsertTheme(_ theme: Theme) async throws { try await wrapped.upsertTheme(theme) }
    func deleteTheme(themeId: String) async throws { try await wrapped.deleteTheme(themeId: themeId) }
    func fetchTheme(id: String) async throws -> Theme? { try await wrapped.fetchTheme(id: id) }
    func fetchAllThemes() async throws -> [Theme] { try await wrapped.fetchAllThemes() }
    func fetchActiveThemes() async throws -> [Theme] { try await wrapped.fetchActiveThemes() }
    func assignChannel(_ channelId: String, toTheme themeId: String) async throws { try await wrapped.assignChannel(channelId, toTheme: themeId) }
    func removeChannel(_ channelId: String, fromTheme themeId: String) async throws { try await wrapped.removeChannel(channelId, fromTheme: themeId) }
    func fetchChannelIds(forTheme themeId: String) async throws -> Set<String> { try await wrapped.fetchChannelIds(forTheme: themeId) }
    func excludeChannel(_ channelId: String, fromTheme themeId: String, excludedAt: Int) async throws { try await wrapped.excludeChannel(channelId, fromTheme: themeId, excludedAt: excludedAt) }
    func removeExcludedChannel(_ channelId: String, fromTheme themeId: String) async throws { try await wrapped.removeExcludedChannel(channelId, fromTheme: themeId) }
    func fetchExcludedChannelIds(forTheme themeId: String) async throws -> Set<String> { try await wrapped.fetchExcludedChannelIds(forTheme: themeId) }
    func fetchAllThemeExclusions() async throws -> [ThemeExcludedChannel] { try await wrapped.fetchAllThemeExclusions() }
    func addKeywordRule(_ rule: ThemeKeywordRule) async throws -> ThemeKeywordRule { try await wrapped.addKeywordRule(rule) }
    func deleteKeywordRule(ruleId: Int64) async throws { try await wrapped.deleteKeywordRule(ruleId: ruleId) }
    func fetchKeywordRules(forTheme themeId: String) async throws -> [ThemeKeywordRule] { try await wrapped.fetchKeywordRules(forTheme: themeId) }

    // VideoRepository
    func upsertVideo(_ video: Video) async throws { try await wrapped.upsertVideo(video) }
    func upsertVideos(_ videos: [Video]) async throws { try await wrapped.upsertVideos(videos) }
    func insertVideosIfAbsent(_ videos: [Video]) async throws {
        try await wrapped.insertVideosIfAbsent(videos)
    }
    func updateVideoDiscoveryThemeIfNil(videoIds: [String], themeId: String) async throws {
        try await wrapped.updateVideoDiscoveryThemeIfNil(videoIds: videoIds, themeId: themeId)
    }
    func fetchVideo(id: String) async throws -> Video? { try await wrapped.fetchVideo(id: id) }
    func fetchVideos(ids: [String]) async throws -> [Video] { try await wrapped.fetchVideos(ids: ids) }
    func fetchAllVideos() async throws -> [Video] { try await wrapped.fetchAllVideos() }
    func fetchCandidateVideos() async throws -> [Video] { try await wrapped.fetchCandidateVideos() }
    func updateEffectiveDuration(videoId: String, effectiveDurationSec: Int) async throws { try await wrapped.updateEffectiveDuration(videoId: videoId, effectiveDurationSec: effectiveDurationSec) }
    func setVideoDismissed(videoId: String, isDismissed: Bool) async throws { try await wrapped.setVideoDismissed(videoId: videoId, isDismissed: isDismissed) }
    func setVideoUnavailable(videoId: String, isUnavailable: Bool) async throws { try await wrapped.setVideoUnavailable(videoId: videoId, isUnavailable: isUnavailable) }

    // SponsorSegmentRepository
    func replaceSegments(forVideo videoId: String, segments: [SponsorSegment]) async throws { try await wrapped.replaceSegments(forVideo: videoId, segments: segments) }
    func fetchSegments(forVideo videoId: String) async throws -> [SponsorSegment] { try await wrapped.fetchSegments(forVideo: videoId) }
    func fetchSegments(forVideos videoIds: [String]) async throws -> [String: [SponsorSegment]] { try await wrapped.fetchSegments(forVideos: videoIds) }
    func recordSponsorStat(_ stat: SponsorBlockStat) async throws { try await wrapped.recordSponsorStat(stat) }
    func fetchSponsorStats() async throws -> [SponsorBlockStat] { try await wrapped.fetchSponsorStats() }
    func totalTimeSavedSeconds() async throws -> Double { try await wrapped.totalTimeSavedSeconds() }

    // WatchHistoryRepository
    func upsertWatchHistory(_ entry: WatchHistoryEntry) async throws { try await wrapped.upsertWatchHistory(entry) }
    func upsertWatchHistoryBatch(_ entries: [WatchHistoryEntry]) async throws {
        batchSizes.append(entries.count)
        try await wrapped.upsertWatchHistoryBatch(entries)
    }
    func fetchWatchHistory(videoId: String) async throws -> WatchHistoryEntry? {
        singleWatchHistoryFetchCount += 1
        return try await wrapped.fetchWatchHistory(videoId: videoId)
    }
    func fetchWatchHistory(videoIds: [String]) async throws -> [String: WatchHistoryEntry] {
        try await wrapped.fetchWatchHistory(videoIds: videoIds)
    }
    func fetchRecentWatchHistory(limit: Int) async throws -> [WatchHistoryEntry] {
        try await wrapped.fetchRecentWatchHistory(limit: limit)
    }
    func fetchAllWatchHistory() async throws -> [WatchHistoryEntry] {
        fetchAllWatchHistoryCount += 1
        return try await wrapped.fetchAllWatchHistory()
    }
    func deleteWatchHistory(videoId: String) async throws { try await wrapped.deleteWatchHistory(videoId: videoId) }
    func setAllowReplay(videoId: String, allowReplay: Bool) async throws { try await wrapped.setAllowReplay(videoId: videoId, allowReplay: allowReplay) }

    // ScheduleRepository
    func replaceSlots(forTheme themeId: String, fromStartTime: Int, with slots: [EPGSlot]) async throws { try await wrapped.replaceSlots(forTheme: themeId, fromStartTime: fromStartTime, with: slots) }
    func replaceAllSlots(forTheme themeId: String, with slots: [EPGSlot]) async throws { try await wrapped.replaceAllSlots(forTheme: themeId, with: slots) }
    func fetchSlots(forTheme themeId: String, from startTime: Int, to endTime: Int) async throws -> [EPGSlot] { try await wrapped.fetchSlots(forTheme: themeId, from: startTime, to: endTime) }
    func fetchAllSlots(from startTime: Int, to endTime: Int) async throws -> [EPGSlot] { try await wrapped.fetchAllSlots(from: startTime, to: endTime) }
    func fetchScheduledVideoIds(from startTime: Int, to endTime: Int) async throws -> Set<String> { try await wrapped.fetchScheduledVideoIds(from: startTime, to: endTime) }
    func deleteSlotsBefore(timestamp: Int) async throws { try await wrapped.deleteSlotsBefore(timestamp: timestamp) }

    // SettingsRepository
    func saveSetting(key: String, valueJSON: String, updatedAt: Int) async throws { try await wrapped.saveSetting(key: key, valueJSON: valueJSON, updatedAt: updatedAt) }
    func fetchSetting(key: String) async throws -> (valueJSON: String, updatedAt: Int)? { try await wrapped.fetchSetting(key: key) }
    func fetchCurationSettings() async throws -> CurationSettings { try await wrapped.fetchCurationSettings() }
    func saveCurationSettings(_ settings: CurationSettings, updatedAt: Int) async throws { try await wrapped.saveCurationSettings(settings, updatedAt: updatedAt) }

    // QuotaRepository
    func fetchQuotaStatus(dateKey: String) async throws -> DailyQuotaStatus { try await wrapped.fetchQuotaStatus(dateKey: dateKey) }
    func recordQuotaUsage(dateKey: String, units: Int, isSearch: Bool) async throws -> DailyQuotaStatus { try await wrapped.recordQuotaUsage(dateKey: dateKey, units: units, isSearch: isSearch) }
    func fetchDiscoveryCache(queryKey: String) async throws -> DiscoveryCacheEntry? { try await wrapped.fetchDiscoveryCache(queryKey: queryKey) }
    func saveDiscoveryCache(_ entry: DiscoveryCacheEntry) async throws { try await wrapped.saveDiscoveryCache(entry) }
}
