import CoreGraphics
import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacGuideGrid
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Workflow 6: 300-Channel Scale EPG Generation & Scroll Layout Performance Benchmark")
struct ScalePerformanceBenchmarkTests {
    private static let baseNow = 1_797_422_400

    private static func seconds(from duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + (Double(components.attoseconds) / 1e18)
    }

    @Test("300 channels across 20 active themes with 1,500 videos generate 24h EPG and full scroll geometry in < 10.0s with zero invariant violations")
    @MainActor
    func scale300ChannelEPGAndScrollLayoutBenchmark() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let fixedClock = FixedClock(nowUnix: Self.baseNow)

        let themeCount = 20
        let channelsPerTheme = 15 // 20 * 15 = 300 channels
        let videosPerChannel = 5  // 300 * 5 = 1,500 eligible videos

        // 1. Seed 300 subscribed channels, 20 active themes, 1,500 videos, and cached SponsorBlock segments.
        var channels: [Channel] = []
        channels.reserveCapacity(themeCount * channelsPerTheme)

        var themes: [Theme] = []
        themes.reserveCapacity(themeCount)

        var videos: [Video] = []
        videos.reserveCapacity(themeCount * channelsPerTheme * videosPerChannel)

        var videoChannelById: [String: String] = [:]
        videoChannelById.reserveCapacity(themeCount * channelsPerTheme * videosPerChannel)

        var assignments: [(channelId: String, themeId: String)] = []
        assignments.reserveCapacity(themeCount * channelsPerTheme)

        var videosWithSponsorSegments: [String] = []
        videosWithSponsorSegments.reserveCapacity(themeCount * channelsPerTheme)

        for tIdx in 0..<themeCount {
            let themeId = String(format: "theme-scale-%02d", tIdx + 1)
            let theme = TestFixtures.theme(
                id: themeId,
                channelNumber: tIdx + 1,
                name: "Scale Channel \(tIdx + 1)",
                minDurationSec: 180,
                maxDurationSec: 7200
            )
            themes.append(theme)

            for cLocal in 0..<channelsPerTheme {
                let globalChannelIndex = tIdx * channelsPerTheme + cLocal
                let channelId = String(format: "UC_SCALE_%03d", globalChannelIndex + 1)
                let medianViews = 50_000 + ((globalChannelIndex * 7_919) % 450_000)
                channels.append(
                    TestFixtures.channel(
                        id: channelId,
                        title: "Scale Creator \(globalChannelIndex + 1)",
                        isSubscribed: true,
                        medianViews: medianViews
                    )
                )
                assignments.append((channelId: channelId, themeId: themeId))

                for vLocal in 0..<videosPerChannel {
                    let globalVideoIndex = globalChannelIndex * videosPerChannel + vLocal
                    let videoId = String(format: "vid_scale_%04d", globalVideoIndex + 1)
                    // Vary durations from 1800s (30m) to 2700s (45m) so 75 videos/theme easily span > 45h.
                    let rawDurationSec = 1800 + ((globalVideoIndex * 137) % 901)
                    // Spread published timestamps within the past 90 days (well inside default 180d recency window).
                    let ageSec = 3600 + ((globalVideoIndex * 4_999) % (90 * 86_400))
                    let viewCount = Int(Double(medianViews) * (0.4 + Double((globalVideoIndex * 29) % 220) / 100.0))
                    let likeCount = max(100, viewCount / 20)

                    videos.append(
                        TestFixtures.video(
                            id: videoId,
                            channelId: channelId,
                            title: "Scale Episode \(globalVideoIndex + 1)",
                            publishedAt: Self.baseNow - ageSec,
                            rawDurationSec: rawDurationSec,
                            viewCount: viewCount,
                            likeCount: likeCount,
                            fetchedAt: Self.baseNow
                        )
                    )
                    videoChannelById[videoId] = channelId

                    // Cache a SponsorBlock segment on 1 video per channel (300 videos) to exercise
                    // real SponsorBlock segment lookup + effective duration adjustment at scale.
                    if vLocal == 0 {
                        videosWithSponsorSegments.append(videoId)
                    }
                }
            }
        }

        try await store.upsertChannels(channels)
        for theme in themes {
            try await store.upsertTheme(theme)
        }
        for assignment in assignments {
            try await store.assignChannel(assignment.channelId, toTheme: assignment.themeId)
        }
        try await store.upsertVideos(videos)

        for videoId in videosWithSponsorSegments {
            try await store.replaceSegments(
                forVideo: videoId,
                segments: [
                    SponsorSegment(
                        segmentUUID: "sb-scale-\(videoId)",
                        videoId: videoId,
                        category: .sponsor,
                        actionType: .skip,
                        startSec: 90,
                        endSec: 150,
                        votes: 15
                    )
                ]
            )
        }

        // Verify seeded scale counts in SQLite.
        #expect(try await store.fetchAllChannels().count == 300)
        #expect(try await store.fetchActiveThemes().count == 20)
        #expect(try await store.fetchAllVideos().count == 1_500)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )

        // 2. Measure full 24h rolling EPG generation across all 20 themes (300 channels / 1,500 videos).
        let perfClock = ContinuousClock()
        let epgStart = perfClock.now
        try await scheduler.ensureRollingSchedule(now: Self.baseNow)
        let epgElapsed = perfClock.now - epgStart

        // 3. Measure full EPG scroll layout math across all generated slots.
        let layoutStart = perfClock.now
        let window = GuideGridMath.makeWindow(now: Self.baseNow)
        let markers = GuideGridMath.halfHourMarkers(in: window)
        let playheadX = GuideGridMath.playheadX(now: Self.baseNow, in: window)

        let allSlots = try await store.fetchAllSlots(
            from: Self.baseNow - ConfigConstants.epgPastHorizonSec,
            to: Self.baseNow + ConfigConstants.epgFutureHorizonSec + 10_000
        )

        var computedFramesCount = 0
        for slot in allSlots {
            let frame = try #require(
                GuideGridMath.slotFrame(for: slot, in: window),
                "Expected valid layout frame for slot \(slot.themeId)/\(slot.videoId)"
            )
            #expect(frame.x.isFinite && frame.x >= 0)
            #expect(frame.width.isFinite && frame.width > 0)
            #expect(frame.x + frame.width <= window.totalWidth + 0.001)
            computedFramesCount += 1
        }
        let layoutElapsed = perfClock.now - layoutStart

        let epgSec = Self.seconds(from: epgElapsed)
        let layoutSec = Self.seconds(from: layoutElapsed)
        let totalSec = epgSec + layoutSec

        print(
            String(
                format: "[ScaleBenchmark] 300 channels / 20 themes / 1,500 videos -> %d slots | EPG: %.3fs | Layout: %.4fs | Total: %.3fs",
                allSlots.count,
                epgSec,
                layoutSec,
                totalSec
            )
        )

        // 4. Verify strict performance budget (< 10.0s even in Debug mode).
        #expect(totalSec < 10.0, "300-channel EPG + layout benchmark took \(totalSec)s (budget: < 10.0s)")
        #expect(computedFramesCount == allSlots.count)
        #expect(!markers.isEmpty)
        #expect(playheadX >= 0 && playheadX <= window.totalWidth)

        // 5. Verify zero duplicate videos within the 72h dedup window across ALL 20 themes.
        let uniqueScheduledVideoIds = Set(allSlots.map(\.videoId))
        #expect(uniqueScheduledVideoIds.count == allSlots.count, "Duplicate video detected within 72h dedup window")

        // 6. Verify 24h non-empty coverage, contiguity, and ZERO creator cooldown violations across all 20 themes.
        let slotsByTheme = Dictionary(grouping: allSlots, by: \.themeId)
        let expectedHorizonEnd = Self.baseNow + ConfigConstants.epgFutureHorizonSec

        for theme in themes {
            let themeSlots = (slotsByTheme[theme.themeId] ?? []).sorted { $0.startTime < $1.startTime }
            #expect(!themeSlots.isEmpty, "Theme \(theme.themeId) has empty schedule")

            let first = try #require(themeSlots.first)
            let last = try #require(themeSlots.last)
            #expect(first.startTime == Self.baseNow)
            #expect(
                last.endTime >= expectedHorizonEnd,
                "Theme \(theme.themeId) ended at \(last.endTime), short of 24h horizon \(expectedHorizonEnd)"
            )

            var themeChannels: [String] = []
            themeChannels.reserveCapacity(themeSlots.count)

            for idx in themeSlots.indices {
                let slot = themeSlots[idx]
                #expect(slot.endTime > slot.startTime)
                if idx > 0 {
                    #expect(slot.startTime == themeSlots[idx - 1].endTime)
                }

                let channelId = try #require(videoChannelById[slot.videoId])
                if idx >= 1 {
                    #expect(
                        channelId != themeChannels[idx - 1],
                        "Creator cooldown violation (gap 1) in \(theme.themeId) at slot \(idx): \(channelId)"
                    )
                }
                if idx >= 2 {
                    #expect(
                        channelId != themeChannels[idx - 2],
                        "Creator cooldown violation (gap 2) in \(theme.themeId) at slot \(idx): \(channelId)"
                    )
                }
                themeChannels.append(channelId)
            }
        }

        // 7. Verify GuideViewModel loads the entire 20-theme scale guide snapshot cleanly.
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: fixedClock)
        await guideVM.loadGuide(ensureSchedule: false)
        #expect(guideVM.errorMessage == nil)
        #expect(guideVM.themes.count == 20)
        #expect(guideVM.activeSlot != nil)
        #expect(guideVM.nextSlot != nil)
    }
}
