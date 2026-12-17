import Foundation
import Testing
import TubeGuideDomain
import TubeGuideMacThemesSettings
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("WatchHistoryViewModel")
@MainActor
struct WatchHistoryViewModelTests {
    private func makeSeededStore() async throws -> SQLiteDatabaseStore {
        let store = try SQLiteDatabaseStore(inMemory: true)

        try await store.upsertChannels([
            TestFixtures.channel(id: "UC_SILICON", title: "Silicon Craft"),
            TestFixtures.channel(id: "UC_ORBIT", title: "Orbital Frontier")
        ])

        try await store.upsertVideos([
            TestFixtures.video(
                id: "vid_local_01",
                channelId: "UC_SILICON",
                title: "RISC-V Out-of-Order Execution Explained",
                rawDurationSec: 1200
            ),
            TestFixtures.video(
                id: "vid_sync_02",
                channelId: "UC_ORBIT",
                title: "James Webb Deep Field Spectroscopy",
                rawDurationSec: 1800
            ),
            TestFixtures.video(
                id: "vid_takeout_03",
                channelId: "UC_SILICON",
                title: "Transistor Lithography at 2nm",
                rawDurationSec: 900
            )
            // Note: vid_manual_04 intentionally omitted from `videos` to test fallback to videoId
        ])

        try await store.upsertWatchHistoryBatch([
            WatchHistoryEntry(
                videoId: "vid_local_01",
                watchedAt: 1_765_900_400,
                progressSec: 960,
                percentWatched: 80,
                allowReplay: false,
                source: .local
            ),
            WatchHistoryEntry(
                videoId: "vid_sync_02",
                watchedAt: 1_765_900_300,
                progressSec: 1800,
                percentWatched: 100,
                allowReplay: true,
                source: .ytHistorySync
            ),
            WatchHistoryEntry(
                videoId: "vid_takeout_03",
                watchedAt: 1_765_900_200,
                progressSec: 900,
                percentWatched: 100,
                allowReplay: false,
                source: .takeout
            ),
            WatchHistoryEntry(
                videoId: "vid_manual_04",
                watchedAt: 1_765_900_100,
                progressSec: 120,
                percentWatched: 25,
                allowReplay: false,
                source: .manual
            )
        ])

        return store
    }

    @Test("load joins watch_history with cached video titles, channel titles, and falls back to videoId when uncached")
    func loadJoinsVideoTitlesAndChannelTitles() async throws {
        let store = try await makeSeededStore()
        let vm = WatchHistoryViewModel(store: store)

        await vm.load()

        #expect(vm.errorMessage == nil)
        #expect(vm.isLoading == false)
        #expect(vm.items.map(\.entry.videoId) == ["vid_local_01", "vid_sync_02", "vid_takeout_03", "vid_manual_04"])

        let localItem = try #require(vm.items.first { $0.entry.videoId == "vid_local_01" })
        #expect(localItem.videoTitle == "RISC-V Out-of-Order Execution Explained")
        #expect(localItem.displayTitle == "RISC-V Out-of-Order Execution Explained")
        #expect(localItem.channelTitle == "Silicon Craft")
        #expect(localItem.rawDurationSec == 1200)

        let uncachedItem = try #require(vm.items.first { $0.entry.videoId == "vid_manual_04" })
        #expect(uncachedItem.videoTitle == nil)
        #expect(uncachedItem.displayTitle == "vid_manual_04")
        #expect(uncachedItem.channelTitle == nil)
    }

    @Test("searchQuery filters case-insensitively by video title, videoId, and channel title")
    func searchFilteringByTitleVideoIdAndChannel() async throws {
        let store = try await makeSeededStore()
        let vm = WatchHistoryViewModel(store: store)
        await vm.load()

        // Match by video title
        vm.searchQuery = "  spectroscopy "
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_sync_02"])

        // Match by videoId (uncached entry)
        vm.searchQuery = "MANUAL_04"
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_manual_04"])

        // Match by channel title
        vm.searchQuery = "silicon craft"
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_local_01", "vid_takeout_03"])

        // Empty query restores all
        vm.searchQuery = "   "
        #expect(vm.filteredItems.count == 4)
    }

    @Test("selectedSourceFilter filters by WatchHistorySource and combines cleanly with searchQuery")
    func sourceFilteringAndCombinedSearch() async throws {
        let store = try await makeSeededStore()
        let vm = WatchHistoryViewModel(store: store)
        await vm.load()

        vm.selectedSourceFilter = .local
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_local_01"])

        vm.selectedSourceFilter = .ytHistorySync
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_sync_02"])

        vm.selectedSourceFilter = .takeout
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_takeout_03"])

        vm.selectedSourceFilter = .manual
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_manual_04"])

        // Combine source filter + search query
        vm.selectedSourceFilter = .takeout
        vm.searchQuery = "Silicon Craft"
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_takeout_03"])

        vm.searchQuery = "RISC-V"
        #expect(vm.filteredItems.isEmpty)

        // Reset to All
        vm.selectedSourceFilter = nil
        #expect(vm.filteredItems.map(\.entry.videoId) == ["vid_local_01"])
    }

    @Test("toggleAllowReplay persists to SQLite and updates in-memory items")
    func toggleAllowReplayPersists() async throws {
        let store = try await makeSeededStore()
        let vm = WatchHistoryViewModel(store: store)
        await vm.load()

        #expect(vm.items.first { $0.entry.videoId == "vid_local_01" }?.entry.allowReplay == false)

        await vm.toggleAllowReplay(videoId: "vid_local_01")
        #expect(vm.errorMessage == nil)
        #expect(vm.items.first { $0.entry.videoId == "vid_local_01" }?.entry.allowReplay == true)
        #expect((try await store.fetchWatchHistory(videoId: "vid_local_01"))?.allowReplay == true)

        await vm.toggleAllowReplay(videoId: "vid_local_01")
        #expect(vm.items.first { $0.entry.videoId == "vid_local_01" }?.entry.allowReplay == false)
        #expect((try await store.fetchWatchHistory(videoId: "vid_local_01"))?.allowReplay == false)
    }

    @Test("deleteEntry removes the watch history row from SQLite and view model items")
    func deleteEntryPersists() async throws {
        let store = try await makeSeededStore()
        let vm = WatchHistoryViewModel(store: store)
        await vm.load()
        #expect(vm.items.count == 4)

        await vm.deleteEntry(videoId: "vid_takeout_03")

        #expect(vm.errorMessage == nil)
        #expect(vm.items.count == 3)
        #expect(!vm.items.contains { $0.entry.videoId == "vid_takeout_03" })
        #expect(try await store.fetchWatchHistory(videoId: "vid_takeout_03") == nil)
    }
}
