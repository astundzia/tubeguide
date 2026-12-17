import Testing
import TubeGuideDomain
import TubeGuideMacHoverHUD

@Suite("MiniGuideWindowing")
@MainActor
struct MiniGuideWindowingTests {
    @Test("visibleThemes handles 0, 2, and 4 themes cleanly without padding or crashing")
    func handlesSmallThemeCounts() {
        #expect(MiniGuideWindowing.visibleThemes(allThemes: [], activeThemeId: nil).isEmpty)

        let twoThemes = HoverHUDTestFactory.makeThemes(count: 2)
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: twoThemes, activeThemeId: twoThemes[1].themeId)
                .map(\.themeId) == ["theme-1", "theme-2"]
        )

        let fourThemes = HoverHUDTestFactory.makeThemes(count: 4)
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: fourThemes, activeThemeId: fourThemes[2].themeId)
                .map(\.themeId) == ["theme-1", "theme-2", "theme-3", "theme-4"]
        )
    }

    @Test("visibleThemes clamps cleanly at top, middle, and bottom of a 10-theme channel lineup")
    func clamps10ThemesAcrossAllPositions() {
        let tenThemes = HoverHUDTestFactory.makeThemes(count: 10)

        // First active (index 0) -> top-clamped [1, 2, 3, 4]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-1").map(\.themeId)
                == ["theme-1", "theme-2", "theme-3", "theme-4"]
        )

        // Second active (index 1) -> [1, 2, 3, 4]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-2").map(\.themeId)
                == ["theme-1", "theme-2", "theme-3", "theme-4"]
        )

        // Middle active (index 4 -> theme-5) -> centered [4, 5, 6, 7]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-5").map(\.themeId)
                == ["theme-4", "theme-5", "theme-6", "theme-7"]
        )

        // Middle active (index 5 -> theme-6) -> centered [5, 6, 7, 8]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-6").map(\.themeId)
                == ["theme-5", "theme-6", "theme-7", "theme-8"]
        )

        // Second-to-last active (index 8 -> theme-9) -> bottom-clamped [7, 8, 9, 10]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-9").map(\.themeId)
                == ["theme-7", "theme-8", "theme-9", "theme-10"]
        )

        // Last active (index 9 -> theme-10) -> bottom-clamped [7, 8, 9, 10]
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-10").map(\.themeId)
                == ["theme-7", "theme-8", "theme-9", "theme-10"]
        )
    }

    @Test("visibleThemes handles nil/unknown activeThemeId and edge maxRows bounds")
    func handlesFallbacksAndMaxRowsBounds() {
        let tenThemes = HoverHUDTestFactory.makeThemes(count: 10)

        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: nil).map(\.themeId)
                == ["theme-1", "theme-2", "theme-3", "theme-4"]
        )
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "non-existent").map(\.themeId)
                == ["theme-1", "theme-2", "theme-3", "theme-4"]
        )
        #expect(MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-5", maxRows: 0).isEmpty)
        #expect(MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-5", maxRows: -2).isEmpty)
        #expect(
            MiniGuideWindowing.visibleThemes(allThemes: tenThemes, activeThemeId: "theme-5", maxRows: 1).map(\.themeId)
                == ["theme-5"]
        )
    }

    @Test("rowSummaries resolves currently airing slot, next up slot, remaining time, and progress")
    func resolvesRowSummariesAccurately() throws {
        let now = 1_765_900_300
        let vm = HoverHUDTestFactory.makePopulatedGuideViewModel(themeCount: 6, nowUnix: now)
        vm.activeThemeId = "theme-4"

        let summaries = MiniGuideWindowing.rowSummaries(
            allThemes: vm.themes,
            slotsByTheme: vm.slotsByTheme,
            activeThemeId: vm.activeThemeId,
            now: now
        )

        #expect(summaries.count == 4)
        #expect(summaries.map(\.theme.themeId) == ["theme-3", "theme-4", "theme-5", "theme-6"])

        let activeRow = try #require(summaries.first { $0.theme.themeId == "theme-4" })
        #expect(activeRow.isActive == true)
        #expect(activeRow.currentSlot?.video.title == "Airing on Channel 4")
        #expect(activeRow.nextSlot?.video.title == "Next on Channel 4")
        // Slot runs from now-300 to now+900 (1200s total, 300s elapsed -> 900s = 15:00 left, 25% progress)
        #expect(activeRow.remainingSeconds == 900)
        #expect(activeRow.remainingLabel == "15:00 left")
        #expect(abs(activeRow.progressRatio - 0.25) < 0.001)

        // Off-air theme produces nil slots and nil remainingLabel
        let emptySummaries = MiniGuideWindowing.rowSummaries(
            allThemes: [vm.themes[0]],
            slotsByTheme: [:],
            activeThemeId: vm.themes[0].themeId,
            now: now
        )
        #expect(emptySummaries.count == 1)
        #expect(emptySummaries[0].currentSlot == nil)
        #expect(emptySummaries[0].nextSlot == nil)
        #expect(emptySummaries[0].remainingLabel == nil)
    }
}
