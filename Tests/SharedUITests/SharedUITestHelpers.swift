import Foundation
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideTestSupport

// MARK: - Mock Segment Provider

final class MockSegmentProvider: SegmentProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var segmentsByVideo: [String: [SponsorSegment]]

    init(segmentsByVideo: [String: [SponsorSegment]] = [:]) {
        self.segmentsByVideo = segmentsByVideo
    }

    func setSegments(_ segments: [SponsorSegment], for videoId: String) {
        lock.withLock {
            segmentsByVideo[videoId] = segments
        }
    }

    func fetchSegments(videoId: String, categories: [SponsorCategory]) async throws -> [SponsorSegment] {
        let all = lock.withLock {
            segmentsByVideo[videoId] ?? []
        }
        let allowed = Set(categories)
        return all.filter { allowed.contains($0.category) }
    }

    func mergeOverlappingIntervals(
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> [TimeIntervalRange] {
        let sorted = segments
            .filter { autoSkipCategories.contains($0.category) && $0.actionType == .skip && $0.endSec > $0.startSec }
            .map { TimeIntervalRange(start: $0.startSec, end: $0.endSec) }
            .sorted { $0.start < $1.start }

        guard let first = sorted.first else { return [] }
        var merged: [TimeIntervalRange] = [first]
        for interval in sorted.dropFirst() {
            if interval.start <= merged[merged.count - 1].end {
                merged[merged.count - 1].end = max(merged[merged.count - 1].end, interval.end)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    func effectiveDuration(
        rawDurationSec: Int,
        segments: [SponsorSegment],
        autoSkipCategories: Set<SponsorCategory>
    ) -> Int {
        let merged = mergeOverlappingIntervals(segments: segments, autoSkipCategories: autoSkipCategories)
        let skipped = merged.reduce(0.0) { $0 + $1.duration }
        return max(ConfigConstants.minEffectiveDurationSec, rawDurationSec - Int(skipped.rounded()))
    }
}

// MARK: - Mock Cloud Sync

actor MockCloudSyncService: CloudSyncing {
    private var status: CloudSyncStatus
    private var syncError: Error?
    private(set) var syncNowCallCount = 0

    init(
        status: CloudSyncStatus = CloudSyncStatus(isEnabled: true, accountAvailable: true, lastSyncedAt: nil, pendingChangesCount: 2),
        syncError: Error? = nil
    ) {
        self.status = status
        self.syncError = syncError
    }

    func syncStatus() async -> CloudSyncStatus {
        status
    }

    func pushLocalChanges() async throws -> CloudSyncStatus {
        status
    }

    func pullRemoteChanges() async throws -> CloudSyncStatus {
        status
    }

    func syncNow() async throws -> CloudSyncStatus {
        syncNowCallCount += 1
        if let syncError {
            throw syncError
        }
        status.lastSyncedAt = 1_765_900_500
        status.pendingChangesCount = 0
        status.lastError = nil
        return status
    }
}

// MARK: - Mock History Importer

final class MockTakeoutImporter: HistoryImporting, @unchecked Sendable {
    private let lock = NSLock()
    private let summary: TakeoutImportSummary
    private let errorToThrow: Error?
    private var _importedURLs: [URL] = []

    var importedURLs: [URL] {
        lock.withLock { _importedURLs }
    }

    init(summary: TakeoutImportSummary, errorToThrow: Error? = nil) {
        self.summary = summary
        self.errorToThrow = errorToThrow
    }

    func importTakeoutJSON(from url: URL) async throws -> TakeoutImportSummary {
        lock.withLock {
            _importedURLs.append(url)
        }
        if let errorToThrow {
            throw errorToThrow
        }
        return summary
    }

    func importTakeoutJSON(data: Data) async throws -> TakeoutImportSummary {
        if let errorToThrow {
            throw errorToThrow
        }
        return summary
    }
}

// MARK: - Seeded Store Builder

struct SeededGuideEnvironment {
    let store: SQLiteDatabaseStore
    let segmentProvider: MockSegmentProvider
    let scheduler: EPGScheduler
    let clock: FixedClock
    let themeTech: Theme
    let themeScience: Theme
    let themeHistory: Theme
    let inactiveTheme: Theme

    static func make(baseNow: Int = 1_765_900_000) async throws -> SeededGuideEnvironment {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let segmentProvider = MockSegmentProvider()
        let scheduler = EPGScheduler(
            store: store,
            segmentProvider: segmentProvider,
            prefetchSponsorBlockOnSchedule: true
        )
        let clock = FixedClock(nowUnix: baseNow)

        // Create 3 active themes (CH 02, CH 04, CH 07) + 1 inactive theme (CH 09)
        let themeTech = Theme(
            themeId: "theme-tech",
            channelNumber: 2,
            name: "Tech & Hardware",
            colorHex: "#3B82F6",
            iconName: "cpu",
            isActive: true,
            sortOrder: 1
        )
        let themeScience = Theme(
            themeId: "theme-science",
            channelNumber: 4,
            name: "Science & Space",
            colorHex: "#10B981",
            iconName: "atom",
            isActive: true,
            sortOrder: 2
        )
        let themeHistory = Theme(
            themeId: "theme-history",
            channelNumber: 7,
            name: "History Docs",
            colorHex: "#F59E0B",
            iconName: "book.closed",
            isActive: true,
            sortOrder: 3
        )
        let inactiveTheme = Theme(
            themeId: "theme-inactive",
            channelNumber: 9,
            name: "Archived Theme",
            colorHex: "#6B7280",
            iconName: "archivebox",
            isActive: false,
            sortOrder: 4
        )

        for theme in [themeTech, themeScience, themeHistory, inactiveTheme] {
            try await store.upsertTheme(theme)
        }

        // Seed distinct subscribed channels across themes
        let channels: [Channel] = [
            TestFixtures.channel(id: "UC_TECH_1", title: "Silicon Lab", isSubscribed: true, medianViews: 100_000),
            TestFixtures.channel(id: "UC_TECH_2", title: "Kernel Craft", isSubscribed: true, medianViews: 80_000),
            TestFixtures.channel(id: "UC_TECH_3", title: "Retro Chips", isSubscribed: true, medianViews: 90_000),
            TestFixtures.channel(id: "UC_TECH_4", title: "Circuit Works", isSubscribed: true, medianViews: 75_000),
            TestFixtures.channel(id: "UC_SCI_1", title: "Orbital Mechanics", isSubscribed: true, medianViews: 150_000),
            TestFixtures.channel(id: "UC_SCI_2", title: "Quantum Bench", isSubscribed: true, medianViews: 120_000),
            TestFixtures.channel(id: "UC_SCI_3", title: "Deep Telescope", isSubscribed: true, medianViews: 110_000),
            TestFixtures.channel(id: "UC_HIST_1", title: "Ancient Archives", isSubscribed: true, medianViews: 95_000),
            TestFixtures.channel(id: "UC_HIST_2", title: "Maritime Chronicles", isSubscribed: true, medianViews: 85_000)
        ]
        try await store.upsertChannels(channels)

        for cid in ["UC_TECH_1", "UC_TECH_2", "UC_TECH_3", "UC_TECH_4"] {
            try await store.assignChannel(cid, toTheme: themeTech.themeId)
        }
        // Also assign UC_TECH_1 to themeScience to test global channel block across multiple themes
        for cid in ["UC_SCI_1", "UC_SCI_2", "UC_SCI_3", "UC_TECH_1"] {
            try await store.assignChannel(cid, toTheme: themeScience.themeId)
        }
        for cid in ["UC_HIST_1", "UC_HIST_2"] {
            try await store.assignChannel(cid, toTheme: themeHistory.themeId)
        }

        var videos: [Video] = []
        // Tech videos (multiple per creator so skip/hide/block always has replacements)
        let techCreators = ["UC_TECH_1", "UC_TECH_2", "UC_TECH_3", "UC_TECH_4"]
        for (cIdx, cid) in techCreators.enumerated() {
            for vIdx in 1...4 {
                let videoId = "vid_tech_\(cIdx + 1)_\(vIdx)"
                videos.append(
                    TestFixtures.video(
                        id: videoId,
                        channelId: cid,
                        title: "Tech Episode \(cIdx + 1).\(vIdx) FPGA Pipeline",
                        publishedAt: baseNow - (vIdx * 86_400) - (cIdx * 3_600),
                        rawDurationSec: 1200,
                        viewCount: 250_000 - (cIdx * 20_000) - (vIdx * 10_000),
                        likeCount: 15_000 - (cIdx * 1_000),
                        tags: ["hardware", "fpga", "tech"],
                        fetchedAt: baseNow - 600
                    )
                )
            }
        }

        // Science videos
        let sciCreators = ["UC_SCI_1", "UC_SCI_2", "UC_SCI_3"]
        for (cIdx, cid) in sciCreators.enumerated() {
            for vIdx in 1...4 {
                let videoId = "vid_sci_\(cIdx + 1)_\(vIdx)"
                videos.append(
                    TestFixtures.video(
                        id: videoId,
                        channelId: cid,
                        title: "Science Documentary \(cIdx + 1).\(vIdx) Mars Orbit",
                        publishedAt: baseNow - (vIdx * 86_400) - (cIdx * 3_600),
                        rawDurationSec: 1500,
                        viewCount: 220_000 - (cIdx * 15_000),
                        likeCount: 14_000,
                        tags: ["space", "astronomy"],
                        fetchedAt: baseNow - 600
                    )
                )
            }
        }

        // History videos
        let histCreators = ["UC_HIST_1", "UC_HIST_2"]
        for (cIdx, cid) in histCreators.enumerated() {
            for vIdx in 1...4 {
                let videoId = "vid_hist_\(cIdx + 1)_\(vIdx)"
                videos.append(
                    TestFixtures.video(
                        id: videoId,
                        channelId: cid,
                        title: "History Monograph \(cIdx + 1).\(vIdx) Bronze Age",
                        publishedAt: baseNow - (vIdx * 86_400) - (cIdx * 3_600),
                        rawDurationSec: 1800,
                        viewCount: 180_000 - (cIdx * 10_000),
                        likeCount: 12_000,
                        tags: ["history", "ancient"],
                        fetchedAt: baseNow - 600
                    )
                )
            }
        }

        try await store.upsertVideos(videos)

        // Attach a SponsorBlock segment on a tech video to verify enriched slot loading
        let sponsorSeg = SponsorSegment(
            segmentUUID: "seg-tech-sponsor-1",
            videoId: "vid_tech_1_1",
            category: .sponsor,
            actionType: .skip,
            startSec: 120,
            endSec: 180,
            votes: 12
        )
        segmentProvider.setSegments([sponsorSeg], for: "vid_tech_1_1")
        try await store.replaceSegments(forVideo: "vid_tech_1_1", segments: [sponsorSeg])

        return SeededGuideEnvironment(
            store: store,
            segmentProvider: segmentProvider,
            scheduler: scheduler,
            clock: clock,
            themeTech: themeTech,
            themeScience: themeScience,
            themeHistory: themeHistory,
            inactiveTheme: inactiveTheme
        )
    }
}
