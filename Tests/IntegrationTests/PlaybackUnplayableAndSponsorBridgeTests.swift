import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacHoverHUD
import TubeGuideMacThemesSettings
import TubeGuideMacWebPlayer
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideSponsorBlock
import TubeGuideTestSupport

@Suite("Workflow 4: Unplayable Video 3s Auto-Replacement & SponsorBlock Skip Bridge E2E")
struct PlaybackUnplayableAndSponsorBridgeTests {
    private static let baseNow = 1_797_422_400

    @Test("SponsorBlockSkipController waits >= 3.0s of continuous unavailability before emitting confirmUnplayable and swapping active slot")
    @MainActor
    func unplayableVideo3sAutoReplacementE2E() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)

        // Seed 3 channels, 1 theme, and 6 videos so a healthy replacement is always available.
        let channelIds = ["UC_PLAY_01", "UC_PLAY_02", "UC_PLAY_03"]
        try await store.upsertChannels(
            channelIds.enumerated().map { idx, id in
                TestFixtures.channel(id: id, title: "Playback Creator \(idx + 1)", isSubscribed: true, medianViews: 100_000)
            }
        )

        let theme = TestFixtures.theme(id: "theme-playback", channelNumber: 4, name: "Cinema & Tech")
        try await store.upsertTheme(theme)
        for id in channelIds {
            try await store.assignChannel(id, toTheme: theme.themeId)
        }

        let videos = (0..<6).map { idx in
            TestFixtures.video(
                id: "vid_play_0\(idx + 1)",
                channelId: channelIds[idx % channelIds.count],
                title: "Playback Video \(idx + 1)",
                publishedAt: Self.baseNow - ((idx + 1) * 3600),
                rawDurationSec: 1800,
                viewCount: 300_000 - (idx * 20_000),
                fetchedAt: Self.baseNow
            )
        }
        try await store.upsertVideos(videos)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)

        let brokenSlot = try #require(guideVM.activeSlot)
        let brokenVideoId = brokenSlot.video.videoId

        var controller = SponsorBlockSkipController(
            videoId: brokenVideoId,
            segments: brokenSlot.segments,
            settings: guideVM.settings
        )

        let unavailableFrame = PlayerTelemetry(
            videoId: brokenVideoId,
            currentTimeSec: 0,
            durationSec: Double(brokenSlot.video.rawDurationSec),
            isPlaying: false,
            isUnavailable: true
        )
        let healthyFrame = PlayerTelemetry(
            videoId: brokenVideoId,
            currentTimeSec: 0.5,
            durationSec: Double(brokenSlot.video.rawDurationSec),
            isPlaying: true,
            isUnavailable: false
        )

        // Continuous unavailability under 3.0s must NOT trigger replacement.
        let d0 = controller.evaluate(telemetry: unavailableFrame, now: 100.0)
        #expect(!d0.contains(.confirmUnplayable(videoId: brokenVideoId)))
        let d1 = controller.evaluate(telemetry: unavailableFrame, now: 101.5)
        #expect(!d1.contains(.confirmUnplayable(videoId: brokenVideoId)))
        let d2 = controller.evaluate(telemetry: unavailableFrame, now: 102.9)
        #expect(!d2.contains(.confirmUnplayable(videoId: brokenVideoId)))

        // Transient recovery resets the 3s timer cleanly.
        let recoveryDecisions = controller.evaluate(telemetry: healthyFrame, now: 102.95)
        #expect(recoveryDecisions.isEmpty)

        // Fresh continuous outage: still < 3.0s at 112.9, then confirms at 113.0 (elapsed == 3.0s).
        let d3 = controller.evaluate(telemetry: unavailableFrame, now: 110.0)
        #expect(!d3.contains(.confirmUnplayable(videoId: brokenVideoId)))
        let d4 = controller.evaluate(telemetry: unavailableFrame, now: 112.9)
        #expect(!d4.contains(.confirmUnplayable(videoId: brokenVideoId)))

        let confirmDecisions = controller.evaluate(telemetry: unavailableFrame, now: 113.0)
        #expect(confirmDecisions == [.confirmUnplayable(videoId: brokenVideoId)])

        // Subsequent unavailable frames for the same video must not emit duplicate confirmations.
        let postConfirmDecisions = controller.evaluate(telemetry: unavailableFrame, now: 114.0)
        #expect(postConfirmDecisions.isEmpty)

        // Bridge `.confirmUnplayable` directly into GuideViewModel.handleUnplayableVideo(videoId:).
        var confirmedVideoId: String?
        for decision in confirmDecisions {
            if case .confirmUnplayable(let videoId) = decision {
                confirmedVideoId = videoId
                await guideVM.handleUnplayableVideo(videoId: videoId)
            }
        }
        #expect(confirmedVideoId == brokenVideoId)

        // Verify SQLite marked the broken video unavailable and activeSlot immediately swapped to a healthy replacement.
        let persistedBroken = try #require(try await store.fetchVideo(id: brokenVideoId))
        #expect(persistedBroken.isUnavailable == true)

        let replacementSlot = try #require(guideVM.activeSlot)
        #expect(replacementSlot.video.videoId != brokenVideoId)
        #expect(replacementSlot.video.isUnavailable == false)

        let remainingIds = Set((guideVM.slotsByTheme[theme.themeId] ?? []).map(\.video.videoId))
        #expect(!remainingIds.contains(brokenVideoId))
        #expect(remainingIds.contains(replacementSlot.video.videoId))
    }

    @Test("SponsorBlockSkipController seekTo/prompt/mute bridge records stats in SQLite and aggregates via SponsorBlockStatsAggregator")
    @MainActor
    func sponsorBlockSkipBridgePersistenceAndAggregationE2E() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let clock = FixedClock(nowUnix: Self.baseNow)

        let channel = TestFixtures.channel(id: "UC_SB_01", title: "Maker Lab", isSubscribed: true, medianViews: 200_000)
        try await store.upsertChannel(channel)

        let theme = TestFixtures.theme(id: "theme-maker", channelNumber: 6, name: "Maker & DIY")
        try await store.upsertTheme(theme)
        try await store.assignChannel(channel.channelId, toTheme: theme.themeId)

        let video = TestFixtures.video(
            id: "vid_sb_bridge_01",
            channelId: channel.channelId,
            title: "Precision CNC Mill Restoration",
            publishedAt: Self.baseNow - 3600,
            rawDurationSec: 1200,
            viewCount: 250_000,
            fetchedAt: Self.baseNow
        )
        try await store.upsertVideo(video)

        let segments: [SponsorSegment] = [
            SponsorSegment(
                segmentUUID: "seg-intro-01",
                videoId: video.videoId,
                category: .intro,
                actionType: .skip,
                startSec: 0,
                endSec: 15,
                votes: 12
            ),
            SponsorSegment(
                segmentUUID: "seg-sponsor-01",
                videoId: video.videoId,
                category: .sponsor,
                actionType: .skip,
                startSec: 120,
                endSec: 185,
                votes: 48
            ),
            SponsorSegment(
                segmentUUID: "seg-music-prompt-01",
                videoId: video.videoId,
                category: .musicOfftopic,
                actionType: .skip,
                startSec: 300,
                endSec: 340,
                votes: 10
            ),
            SponsorSegment(
                segmentUUID: "seg-selfpromo-mute-01",
                videoId: video.videoId,
                category: .selfpromo,
                actionType: .mute,
                startSec: 450,
                endSec: 470,
                votes: 7
            )
        ]
        try await store.replaceSegments(forVideo: video.videoId, segments: segments)

        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: SponsorBlockClient(),
            prefetchSponsorBlockOnSchedule: false
        )
        let guideVM = GuideViewModel(store: store, scheduler: scheduler, clock: clock)
        await guideVM.loadGuide(ensureSchedule: true)

        let activeSlot = try #require(guideVM.activeSlot)
        #expect(activeSlot.video.videoId == video.videoId)
        #expect(activeSlot.segments.count == 4)

        var controller = SponsorBlockSkipController(
            videoId: activeSlot.video.videoId,
            segments: activeSlot.segments,
            settings: guideVM.settings
        )

        // 1. Auto-skip Intro [0, 15] entered at currentTimeSec = 1.0 -> saves 14.0s.
        let introDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 1.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 1)
        )
        guard case .seekTo(let introTarget, let introEvent) = introDecisions.first else {
            Issue.record("Expected .seekTo for intro segment, got \(introDecisions)")
            return
        }
        #expect(introTarget == 15.0)
        #expect(introEvent.category == .intro)
        #expect(introEvent.savedSec == 14.0)
        await guideVM.recordSponsorSkip(introEvent)

        // 2. Auto-skip Sponsor [120, 185] entered at currentTimeSec = 120.0 -> saves 65.0s.
        let sponsorDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 120.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 106)
        )
        guard case .seekTo(let sponsorTarget, let sponsorEvent) = sponsorDecisions.first else {
            Issue.record("Expected .seekTo for sponsor segment, got \(sponsorDecisions)")
            return
        }
        #expect(sponsorTarget == 185.0)
        #expect(sponsorEvent.category == .sponsor)
        #expect(sponsorEvent.savedSec == 65.0)
        await guideVM.recordSponsorSkip(sponsorEvent)

        // Verify 's' shortcut routes to undoSponsorSkip when an undoable skip exists, and 10s grace lock prevents immediate re-skip.
        let undoShortcut = KeyboardShortcutRouter.route(
            KeyEventInput(characters: "s", hasPendingSponsorPrompt: false, hasUndoableSponsorSkip: controller.lastSkippedEvent != nil)
        )
        #expect(undoShortcut == .undoSponsorSkip)
        let undoStart = controller.undoLastSkip(now: Double(Self.baseNow + 107))
        #expect(undoStart == 120.0)
        let duringGrace = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 122.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 110) // 3s into 10s grace lock
        )
        #expect(duringGrace.isEmpty)

        // 3. Prompt-to-skip Music Offtopic [300, 340] entered at 305.0 -> confirmed via 's' shortcut -> saves 35.0s.
        let promptDecisions = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 305.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 226)
        )
        guard case .promptSkip(let promptedSegment) = promptDecisions.first else {
            Issue.record("Expected .promptSkip for musicOfftopic, got \(promptDecisions)")
            return
        }
        guideVM.pendingSponsorPrompt = promptedSegment

        let shortcutAction = KeyboardShortcutRouter.route(
            KeyEventInput(characters: "s", hasPendingSponsorPrompt: guideVM.pendingSponsorPrompt != nil)
        )
        #expect(shortcutAction == .confirmSponsorSkip)

        let rawConfirmDecision = controller.confirmPromptedSkip(now: Double(Self.baseNow + 227))
        let confirmDecision = try #require(rawConfirmDecision)
        guard case .seekTo(let musicTarget, let musicEvent) = confirmDecision else {
            Issue.record("Expected .seekTo from confirmPromptedSkip, got \(confirmDecision)")
            return
        }
        #expect(musicTarget == 340.0)
        #expect(musicEvent.category == .musicOfftopic)
        #expect(musicEvent.savedSec == 35.0)
        await guideVM.recordSponsorSkip(musicEvent)
        #expect(guideVM.pendingSponsorPrompt == nil)

        // 4. Mute action segment [450, 470] mutes on entry and unmutes on exit.
        let muteEnter = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 452.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 338)
        )
        #expect(muteEnter == [.setMuted(true, segment: segments[3])])

        let muteExit = controller.evaluate(
            telemetry: PlayerTelemetry(videoId: video.videoId, currentTimeSec: 471.0, durationSec: 1200, isPlaying: true),
            now: Double(Self.baseNow + 357)
        )
        #expect(muteExit == [.setMuted(false, segment: nil)])

        // 5. Verify GuideViewModel state, SQLite SponsorBlockStat persistence, SponsorBlockStatsAggregator, & StatsViewModel.
        let expectedTotalSaved = 14.0 + 65.0 + 35.0 // 114.0s
        #expect(guideVM.recentSkipEvents.count == 3)
        #expect(guideVM.totalTimeSavedSec == expectedTotalSaved)

        let persistedStats = try await store.fetchSponsorStats()
        #expect(persistedStats.count == 3)

        let summary = SponsorBlockStatsAggregator.summarize(persistedStats)
        #expect(summary.totalSavedSec == expectedTotalSaved)
        #expect(summary.totalSkipCount == 3)
        #expect(summary.topCategory?.category == .sponsor)
        #expect(summary.topCategory?.savedSec == 65.0)
        #expect(summary.byCategory.map(\.category) == [.sponsor, .musicOfftopic, .intro])

        let totalShare = summary.byCategory.reduce(0.0) { $0 + $1.percentageShare }
        #expect(abs(totalShare - 1.0) < 0.0001)

        // Verify SponsorBlockStatsViewModel loads the same summary and resolves video titles from SQLite.
        let statsVM = SponsorBlockStatsViewModel(store: store)
        await statsVM.load()
        #expect(statsVM.errorMessage == nil)
        #expect(statsVM.summary == summary)
        #expect(statsVM.title(for: video.videoId) == "Precision CNC Mill Restoration")
    }
}
