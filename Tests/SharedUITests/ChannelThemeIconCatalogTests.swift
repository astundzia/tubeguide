import Foundation
import Testing
import TubeGuideDomain
import TubeGuideSharedUI

@Suite("ChannelThemeIconCatalog & Tune Banner Views")
@MainActor
struct ChannelThemeIconCatalogTests {
    @Test("All 16 generated channel theme icon PNGs resolve and load from TubeGuideSharedUI bundle")
    func allBundledIconsLoadCleanly() {
        #expect(ChannelThemeIconKey.allCases.count == 16)
        for key in ChannelThemeIconKey.allCases {
            let url = ChannelThemeIconCatalog.imageURL(for: key)
            #expect(url != nil, "Missing bundled PNG resource for \(key.rawValue)")
            #if canImport(AppKit)
            let image = ChannelThemeIconCatalog.nsImage(for: key)
            #expect(image != nil, "Could not decode NSImage for \(key.rawValue)")
            if let image {
                #expect(image.size.width > 0 && image.size.height > 0)
            }
            #endif
            #expect(ChannelThemeIconCatalog.swiftUIImage(for: key) != nil)
        }
    }

    @Test("Starter themes, recommended themes, and custom themes resolve accurately without substring collisions")
    func themeIconKeyResolution() {
        let expectedStarters: [String: ChannelThemeIconKey] = [
            StarterThemesCatalog.allSubscriptionsThemeId: .allSubscriptions,
            "starter-tech-hardware": .techHardware,
            "starter-science-space": .scienceSpace,
            "starter-docs-essays": .docsEssays,
            "starter-gaming": .gaming,
            "starter-entertainment": .entertainmentFilm,
            "starter-music": .music,
            "starter-news-world": .newsWorld
        ]

        for definition in StarterThemesCatalog.definitions {
            let resolved = ChannelThemeIconCatalog.resolveKey(for: definition.theme)
            #expect(resolved == expectedStarters[definition.theme.themeId])
        }

        // Verify common recommended themes (including subtle collision checks like Aviation vs AI,
        // and Comedy & Podcasts whose default SF Symbol is `tv`).
        #expect(ChannelThemeIconCatalog.resolveKey(name: "AI & Machine Learning", iconName: "sparkles") == .aiML)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Software & Coding", iconName: "terminal") == .softwareCoding)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Finance & Economics", iconName: "graduationcap") == .financeEconomics)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Comedy & Podcasts", iconName: "tv") == .comedyPodcasts)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Cooking & Food", iconName: "flame") == .cookingFood)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Cars, Aviation & Engineering", iconName: "car") == .carsAviation)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Sports & Fitness", iconName: "sportscourt") == .sportsFitness)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Travel & Outdoors", iconName: "globe") == .travelOutdoors)

        // Arbitrary custom theme without matching keywords or mapped SF Symbol falls back cleanly to nil.
        let customTheme = Theme(
            themeId: "custom-late-night",
            channelNumber: 99,
            name: "Late Uncategorized",
            colorHex: "#64748B",
            iconName: "star",
            isActive: true
        )
        #expect(ChannelThemeIconCatalog.resolveKey(for: customTheme) == nil)
    }

    @Test("ChannelThemeIconView, ChannelTuneBannerView, and ChannelBadgeView construct across all presentation styles")
    func iconAndTuneBannerViewsConstruct() {
        let starter = StarterThemesCatalog.definitions[1].theme
        let custom = Theme(
            themeId: "custom-99",
            channelNumber: 99,
            name: "My Custom Mix",
            colorHex: "#8B5CF6",
            iconName: "star",
            isActive: true
        )

        _ = ChannelThemeIconView(theme: starter, size: 48).body
        _ = ChannelThemeIconView(theme: custom, size: 32).body
        _ = ChannelBadgeView(theme: starter, size: .compact).body
        _ = ChannelBadgeView(theme: starter, size: .standard, showName: true, showIcon: false).body
        _ = ChannelBadgeView(theme: custom, size: .compact).body

        for style in [ChannelTuneBannerView.PresentationStyle.splitDeck, .fullScreen, .tv] {
            _ = ChannelTuneBannerView(
                theme: starter,
                videoTitle: "Inside the M5 Ultra Silicon Architecture",
                channelTitle: "Hardware Deep Dive",
                style: style
            ).body
            _ = ChannelTuneBannerView(theme: custom, style: style).body
        }
    }

    @Test("Explicit non-default SF Symbol picks override bundled artwork and word-boundary matching prevents substring collisions")
    func explicitSFSymbolOverridesAndWordBoundaryMatching() {
        // 1. Custom non-keyword themes with any SF Symbol from ThemeEditorPresets render that SF Symbol (nil artwork key)
        for symbol in ["tv", "flame", "globe", "camera", "paintbrush", "waveform", "star"] {
            let custom = Theme(
                themeId: "custom-symbol-\(symbol)",
                channelNumber: 50,
                name: "Evening Mix",
                colorHex: "#3B82F6",
                iconName: symbol,
                isActive: true
            )
            #expect(ChannelThemeIconCatalog.resolveKey(for: custom) == nil)
        }

        // 2. Picking a non-default SF Symbol on a starter or keyword-matched theme overrides generated artwork
        var customizedStarter = StarterThemesCatalog.definitions[1].theme // starter-tech-hardware (default: cpu)
        customizedStarter.iconName = "bolt"
        #expect(ChannelThemeIconCatalog.resolveKey(for: customizedStarter) == nil)

        let customTechWithDefaultTV = Theme(
            themeId: "custom-tech",
            channelNumber: 51,
            name: "My Tech Channel",
            colorHex: "#00CEC9",
            iconName: "tv",
            isActive: true
        )
        #expect(ChannelThemeIconCatalog.resolveKey(for: customTechWithDefaultTV) == .techHardware)

        var customTechWithExplicitStar = customTechWithDefaultTV
        customTechWithExplicitStar.iconName = "star"
        #expect(ChannelThemeIconCatalog.resolveKey(for: customTechWithExplicitStar) == nil)

        // 3. Word-boundary matching prevents substring collisions like Apple Pie / Grapple / Audio Engineering
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Apple Pie Baking", iconName: "tv") == .cookingFood)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Grapple Tactics", iconName: "tv") == nil)
        #expect(ChannelThemeIconCatalog.resolveKey(name: "Audio Engineering Lab", iconName: "tv") == .music)
    }
}
