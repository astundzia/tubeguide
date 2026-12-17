import Foundation
import Testing
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideScheduler
import TubeGuideSharedUI
import TubeGuideTestSupport

@Suite("ThemeEditorViewModel")
@MainActor
struct ThemeEditorViewModelTests {
    @Test("suggestedNextChannelNumber fills gaps and increments cleanly")
    func suggestedNextChannelNumber() async throws {
        let store = try SQLiteDatabaseStore(inMemory: true)
        let scheduler = EPGScheduler(store: store, segmentProvider: MockSegmentProvider())
        let clock = FixedClock()
        let vm = ThemeEditorViewModel(store: store, scheduler: scheduler, clock: clock)

        await vm.load()
        #expect(vm.suggestedNextChannelNumber() == 1)

        let t1 = try #require(await vm.createTheme(name: "News", colorHex: "#E53935", iconName: "newspaper"))
        #expect(t1.channelNumber == 1)
        #expect(vm.suggestedNextChannelNumber() == 2)

        // Seed channel 3 directly so gap at 2 exists
        try await store.upsertTheme(Theme(themeId: "t-ch3", channelNumber: 3, name: "Design", sortOrder: 3))
        await vm.load()
        #expect(vm.suggestedNextChannelNumber() == 2)

        let t2 = try #require(await vm.createTheme(name: "Coding", colorHex: "#3B82F6", iconName: "terminal"))
        #expect(t2.channelNumber == 2)
        #expect(vm.suggestedNextChannelNumber() == 4)
    }

    @Test("create, update, and delete theme persist changes and clean up audio overrides")
    func themeCreateUpdateDelete() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = ThemeEditorViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()

        #expect(vm.themes.count == 4)

        // Create
        let created = try #require(await vm.createTheme(name: "Music & Live", colorHex: "#9B59B6", iconName: "music.note"))
        #expect(created.channelNumber == 1) // smallest unused (seed has 2, 4, 7, 9)
        #expect(vm.selectedThemeId == created.themeId)
        #expect(vm.themes.contains { $0.themeId == created.themeId })

        // Update
        var edited = created
        edited.name = "Music & Concerts"
        edited.minDurationSec = 240
        edited.maxDurationSec = 5400
        await vm.saveTheme(edited)
        #expect(vm.errorMessage == nil)
        let persisted = try #require(try await env.store.fetchTheme(id: created.themeId))
        #expect(persisted.name == "Music & Concerts")
        #expect(persisted.minDurationSec == 240)
        #expect(persisted.maxDurationSec == 5400)

        // Attach audio override, then delete theme and verify override cleanup
        await vm.setThemeAudioOverride(.attenuateOnly)
        #expect(vm.selectedThemeAudioOverride == .attenuateOnly)

        await vm.deleteTheme(created.themeId)
        #expect(try await env.store.fetchTheme(id: created.themeId) == nil)
        #expect(!vm.themes.contains { $0.themeId == created.themeId })
        #expect(vm.selectedThemeId != created.themeId)

        let settingsAfterDelete = try await env.store.fetchCurationSettings()
        #expect(settingsAfterDelete.perThemeAudioOverrides[created.themeId] == nil)
    }

    @Test("toggleChannelAssignment and filteredChannels manage channel membership")
    func channelAssignmentToggleAndFiltering() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = ThemeEditorViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()

        await vm.selectTheme("theme-history")
        #expect(vm.assignedChannelIds == ["UC_HIST_1", "UC_HIST_2"])

        // Filter search
        vm.channelSearchQuery = "Silicon"
        #expect(vm.filteredChannels.map(\.channelId) == ["UC_TECH_1"])
        vm.channelSearchQuery = ""
        #expect(vm.filteredChannels.count == 9)

        // Assign UC_TECH_1 to theme-history
        await vm.toggleChannelAssignment("UC_TECH_1")
        #expect(vm.assignedChannelIds.contains("UC_TECH_1"))
        #expect((try await env.store.fetchChannelIds(forTheme: "theme-history")).contains("UC_TECH_1"))

        // Remove UC_TECH_1 from theme-history
        await vm.toggleChannelAssignment("UC_TECH_1")
        #expect(!vm.assignedChannelIds.contains("UC_TECH_1"))
        #expect(!(try await env.store.fetchChannelIds(forTheme: "theme-history")).contains("UC_TECH_1"))
    }

    @Test("addKeywordRule and deleteKeywordRule persist rules and rebuild theme schedule")
    func keywordRulesCRUD() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = ThemeEditorViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()
        await vm.selectTheme("theme-tech")

        await vm.addKeywordRule(type: .include, pattern: "FPGA")
        await vm.addKeywordRule(type: .exclude, pattern: "Unboxing")

        #expect(vm.errorMessage == nil)
        #expect(vm.keywordRules.count == 2)
        #expect(vm.keywordRules[0].ruleType == .include)
        #expect(vm.keywordRules[0].pattern == "FPGA")
        #expect(vm.keywordRules[1].ruleType == .exclude)
        #expect(vm.keywordRules[1].pattern == "Unboxing")

        // Empty pattern rejected cleanly
        await vm.addKeywordRule(type: .include, pattern: "   ")
        #expect(vm.errorMessage != nil)
        #expect(vm.keywordRules.count == 2)

        // Delete first rule
        let firstRuleId = try #require(vm.keywordRules.first?.ruleId)
        await vm.deleteKeywordRule(firstRuleId)
        #expect(vm.errorMessage == nil)
        #expect(vm.keywordRules.count == 1)
        #expect(vm.keywordRules.first?.pattern == "Unboxing")

        let persistedRules = try await env.store.fetchKeywordRules(forTheme: "theme-tech")
        #expect(persistedRules.count == 1)
    }

    @Test("setThemeAudioOverride sets and clears override without clobbering unrelated settings")
    func perThemeAudioOverride() async throws {
        let env = try await SeededGuideEnvironment.make()
        var initial = CurationSettings()
        initial.viewPriority = .low
        initial.preferSubscribedRatio = 0.55
        try await env.store.saveCurationSettings(initial, updatedAt: env.clock.nowUnix)

        let vm = ThemeEditorViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        await vm.load()
        await vm.selectTheme("theme-science")

        #expect(vm.selectedThemeAudioOverride == nil)

        await vm.setThemeAudioOverride(.attenuateOnly)
        #expect(vm.selectedThemeAudioOverride == .attenuateOnly)

        let saved = try await env.store.fetchCurationSettings()
        #expect(saved.perThemeAudioOverrides["theme-science"] == .attenuateOnly)
        #expect(saved.effectiveAudioMode(for: "theme-science") == .attenuateOnly)
        // Unrelated settings preserved
        #expect(saved.viewPriority == .low)
        #expect(saved.preferSubscribedRatio == 0.55)

        // Clear override back to global default
        await vm.setThemeAudioOverride(nil)
        #expect(vm.selectedThemeAudioOverride == nil)
        let cleared = try await env.store.fetchCurationSettings()
        #expect(cleared.perThemeAudioOverrides["theme-science"] == nil)
        #expect(cleared.effectiveAudioMode(for: "theme-science") == .standardBroadcast)
    }

    @Test("onDidMutateThemes notifies listeners and rapid selectTheme switches do not cross-contaminate state")
    func selectionGuardAndMutationCallback() async throws {
        let env = try await SeededGuideEnvironment.make()
        let vm = ThemeEditorViewModel(store: env.store, scheduler: env.scheduler, clock: env.clock)
        var mutationCount = 0
        vm.onDidMutateThemes = {
            mutationCount += 1
        }
        await vm.load()

        // Rapidly switch themes while the first selection is mid-flight -> final state must match the latest selection.
        let firstSwitch = Task { @MainActor in
            await vm.selectTheme("theme-tech")
        }
        await Task.yield()
        await vm.selectTheme("theme-history")
        await firstSwitch.value

        #expect(vm.selectedThemeId == "theme-history")
        #expect(vm.assignedChannelIds == ["UC_HIST_1", "UC_HIST_2"])

        await vm.addKeywordRule(type: .include, pattern: "Rome")
        #expect(mutationCount == 1)
    }
}
