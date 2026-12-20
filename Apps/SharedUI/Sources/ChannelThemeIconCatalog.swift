import Foundation
import SwiftUI
import TubeGuideDomain

#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Bundled high-resolution artwork keys for common TubeGuide channel themes.
public enum ChannelThemeIconKey: String, CaseIterable, Sendable, Hashable {
    case allSubscriptions = "all_subscriptions"
    case techHardware = "tech_hardware"
    case scienceSpace = "science_space"
    case docsEssays = "docs_essays"
    case gaming = "gaming"
    case entertainmentFilm = "entertainment_film"
    case music = "music"
    case newsWorld = "news_world"
    case aiML = "ai_ml"
    case softwareCoding = "software_coding"
    case financeEconomics = "finance_economics"
    case comedyPodcasts = "comedy_podcasts"
    case cookingFood = "cooking_food"
    case carsAviation = "cars_aviation"
    case sportsFitness = "sports_fitness"
    case travelOutdoors = "travel_outdoors"
}

/// Resolves TubeGuide `Theme` records to bundled channel icon artwork (with clean SF Symbol fallback).
public enum ChannelThemeIconCatalog: Sendable {
    private static let exactThemeIdMap: [String: ChannelThemeIconKey] = [
        StarterThemesCatalog.allSubscriptionsThemeId: .allSubscriptions,
        "starter-tech-hardware": .techHardware,
        "starter-science-space": .scienceSpace,
        "starter-docs-essays": .docsEssays,
        "starter-gaming": .gaming,
        "starter-entertainment": .entertainmentFilm,
        "starter-music": .music,
        "starter-news-world": .newsWorld,
        "rec-ai-ml": .aiML,
        "rec-software-dev": .softwareCoding,
        "rec-tech-hardware": .techHardware,
        "rec-science-space": .scienceSpace,
        "rec-history-docs": .docsEssays,
        "rec-finance-econ": .financeEconomics,
        "rec-gaming-retro": .gaming,
        "rec-film-tv-anime": .entertainmentFilm,
        "rec-comedy-podcasts": .comedyPodcasts,
        "rec-music-live": .music,
        "rec-cooking-food": .cookingFood,
        "rec-cars-aviation": .carsAviation,
        "rec-diy-maker": .techHardware,
        "rec-sports-fitness": .sportsFitness,
        "rec-travel-outdoors": .travelOutdoors,
        "rec-news-geopolitics": .newsWorld,
        "rec-photo-cinema": .entertainmentFilm,
        "rec-design-art": .entertainmentFilm
    ]

    /// Default catalog SF Symbols for built-in starter & recommended themes. If a user explicitly
    /// picks a different SF Symbol in the Theme Editor, their custom symbol overrides the bundled artwork.
    private static let defaultIconNameByExactThemeId: [String: String] = [
        StarterThemesCatalog.allSubscriptionsThemeId: "tv",
        "starter-tech-hardware": "cpu",
        "starter-science-space": "atom",
        "starter-docs-essays": "book.closed",
        "starter-gaming": "gamecontroller",
        "starter-entertainment": "film",
        "starter-music": "music.note",
        "starter-news-world": "newspaper",
        "rec-ai-ml": "sparkles",
        "rec-software-dev": "terminal",
        "rec-tech-hardware": "cpu",
        "rec-science-space": "atom",
        "rec-history-docs": "book.closed",
        "rec-finance-econ": "graduationcap",
        "rec-gaming-retro": "gamecontroller",
        "rec-film-tv-anime": "film",
        "rec-comedy-podcasts": "tv",
        "rec-music-live": "music.note",
        "rec-cooking-food": "flame",
        "rec-cars-aviation": "car",
        "rec-diy-maker": "wrench.and.screwdriver",
        "rec-sports-fitness": "sportscourt",
        "rec-travel-outdoors": "globe",
        "rec-news-geopolitics": "newspaper",
        "rec-photo-cinema": "camera",
        "rec-design-art": "paintbrush"
    ]

    /// Default symbols associated with each artwork key (including the generic `"tv"` default).
    /// Any explicit user-picked SF Symbol outside this set on a custom/renamed theme overrides artwork.
    private static let defaultSymbolsByKey: [ChannelThemeIconKey: Set<String>] = [
        .allSubscriptions: ["tv"],
        .techHardware: ["tv", "cpu", "desktopcomputer", "wrench.and.screwdriver"],
        .scienceSpace: ["tv", "atom"],
        .docsEssays: ["tv", "book.closed", "book"],
        .gaming: ["tv", "gamecontroller"],
        .entertainmentFilm: ["tv", "film", "camera", "paintbrush"],
        .music: ["tv", "music.note", "headphones", "guitars"],
        .newsWorld: ["tv", "newspaper"],
        .aiML: ["tv", "sparkles", "brain"],
        .softwareCoding: ["tv", "terminal", "chevron.left.forwardslash.chevron.right"],
        .financeEconomics: ["tv", "graduationcap", "chart.line.uptrend.xyaxis", "dollarsign.circle", "banknote"],
        .comedyPodcasts: ["tv", "mic", "waveform"],
        .cookingFood: ["tv", "flame", "fork.knife"],
        .carsAviation: ["tv", "car", "airplane"],
        .sportsFitness: ["tv", "sportscourt", "figure.run", "dumbbell"],
        .travelOutdoors: ["tv", "mountain.2", "tent", "globe"]
    ]

    /// Resolves the best matching bundled icon key for a `Theme` (or `nil` for arbitrary custom themes
    /// or themes where the user explicitly picked a non-default SF Symbol override).
    public static func resolveKey(for theme: Theme) -> ChannelThemeIconKey? {
        resolveKey(themeId: theme.themeId, name: theme.name, iconName: theme.iconName)
    }

    /// Resolves a bundled icon key from `themeId` or display `name` keywords, honoring explicit
    /// non-default SF Symbol picks as an override back to the chosen SF Symbol.
    public static func resolveKey(
        themeId: String? = nil,
        name: String? = nil,
        iconName: String? = nil
    ) -> ChannelThemeIconKey? {
        let normalizedSymbol: String? = iconName.flatMap { raw in
            let cleaned = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: ".fill", with: "")
            return cleaned.isEmpty ? nil : cleaned
        }

        if let themeId {
            let normalizedId = themeId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let exact = exactThemeIdMap[normalizedId] {
                if let symbol = normalizedSymbol,
                   let defaultSymbol = defaultIconNameByExactThemeId[normalizedId],
                   symbol != defaultSymbol && symbol != "tv" {
                    return nil
                }
                return exact
            }
        }

        if let name {
            let lowered = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lowered.isEmpty, let matchedByName = matchName(lowered) {
                if let symbol = normalizedSymbol {
                    let allowedDefaults = defaultSymbolsByKey[matchedByName] ?? ["tv"]
                    if !allowedDefaults.contains(symbol) {
                        return nil
                    }
                }
                return matchedByName
            }
        }

        return nil
    }

    /// Resolves the bundled PNG URL for `key` from `Bundle.module` (with `.app` resource bundle fallbacks).
    public static func imageURL(for key: ChannelThemeIconKey) -> URL? {
        for bundle in candidateResourceBundles() {
            if let url = bundle.url(forResource: key.rawValue, withExtension: "png") {
                return url
            }
            if let url = bundle.url(
                forResource: key.rawValue,
                withExtension: "png",
                subdirectory: "ChannelIcons"
            ) {
                return url
            }
        }
        return nil
    }

    #if canImport(AppKit)
    @MainActor
    private static var nsImageCache: [ChannelThemeIconKey: NSImage?] = [:]

    @MainActor
    public static func nsImage(for key: ChannelThemeIconKey) -> NSImage? {
        if let cached = nsImageCache[key] {
            return cached
        }
        let loaded = imageURL(for: key).flatMap { NSImage(contentsOf: $0) }
        nsImageCache[key] = loaded
        return loaded
    }
    #elseif canImport(UIKit)
    @MainActor
    private static var uiImageCache: [ChannelThemeIconKey: UIImage?] = [:]

    @MainActor
    public static func uiImage(for key: ChannelThemeIconKey) -> UIImage? {
        if let cached = uiImageCache[key] {
            return cached
        }
        let loaded = imageURL(for: key).flatMap { UIImage(contentsOfFile: $0.path) }
        uiImageCache[key] = loaded
        return loaded
    }
    #endif

    @MainActor
    public static func swiftUIImage(for key: ChannelThemeIconKey) -> Image? {
        #if canImport(AppKit)
        return nsImage(for: key).map { Image(nsImage: $0) }
        #elseif canImport(UIKit)
        return uiImage(for: key).map { Image(uiImage: $0) }
        #else
        return nil
        #endif
    }

    private final class BundleAnchor {}

    private static let cachedResourceBundles: [Bundle] = resolveCandidateResourceBundles()

    private static func candidateResourceBundles() -> [Bundle] {
        cachedResourceBundles
    }

    private static func resolveCandidateResourceBundles() -> [Bundle] {
        var bundles: [Bundle] = []
        let bundleName = "TubeGuide_TubeGuideSharedUI.bundle"

        func appendIfPresent(_ url: URL?) {
            guard let url, FileManager.default.fileExists(atPath: url.path),
                  let bundle = Bundle(url: url),
                  !bundles.contains(bundle) else {
                return
            }
            bundles.append(bundle)
        }

        appendIfPresent(Bundle.main.resourceURL?.appendingPathComponent(bundleName))
        appendIfPresent(Bundle.main.bundleURL.appendingPathComponent(bundleName))

        let anchorBundle = Bundle(for: BundleAnchor.self)
        appendIfPresent(anchorBundle.resourceURL?.appendingPathComponent(bundleName))
        appendIfPresent(anchorBundle.bundleURL.appendingPathComponent(bundleName))
        appendIfPresent(
            anchorBundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent(bundleName)
        )

        if !bundles.contains(anchorBundle) {
            bundles.append(anchorBundle)
        }
        if !bundles.contains(Bundle.main) {
            bundles.append(Bundle.main)
        }
        return bundles
    }

    private static func matchName(_ lowered: String) -> ChannelThemeIconKey? {
        let tokenSequence = lowered
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
        let tokens = Set(tokenSequence)

        func containsPhraseTokens(_ phrase: String) -> Bool {
            let phraseTokens = phrase
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
            guard !phraseTokens.isEmpty, phraseTokens.count <= tokenSequence.count else {
                return false
            }
            if phraseTokens.count == 1 {
                return tokens.contains(phraseTokens[0])
            }
            let maxStart = tokenSequence.count - phraseTokens.count
            for start in 0...maxStart {
                var matched = true
                for offset in 0..<phraseTokens.count where tokenSequence[start + offset] != phraseTokens[offset] {
                    matched = false
                    break
                }
                if matched { return true }
            }
            return false
        }

        func matches(tokens wantedTokens: [String] = [], phrases: [String] = []) -> Bool {
            if wantedTokens.contains(where: { tokens.contains($0) }) {
                return true
            }
            return phrases.contains { containsPhraseTokens($0) }
        }

        if matches(tokens: ["subscriptions"], phrases: ["all subscription", "all subscriptions", "all channels"]) {
            return .allSubscriptions
        }
        if matches(
            tokens: ["ai", "ml", "llm", "llms", "neural", "openai", "claude", "gemini"],
            phrases: ["machine learning", "artificial intelligence", "deep learning"]
        ) {
            return .aiML
        }
        if matches(
            tokens: ["coding", "programming", "software", "developer", "devops", "swift", "python", "rust", "linux", "code"],
            phrases: ["web dev", "comp sci", "computer science"]
        ) {
            return .softwareCoding
        }
        if matches(
            tokens: ["car", "cars", "auto", "automotive", "aviation", "flight", "airplane", "plane", "planes", "f1", "racing", "motorsport", "motorcycle", "ev", "supercar"],
            phrases: ["formula 1"]
        ) {
            return .carsAviation
        }
        if matches(
            tokens: ["cooking", "food", "recipe", "recipes", "chef", "culinary", "baking", "kitchen", "bbq", "coffee", "espresso", "ramen", "pie", "dessert"],
            phrases: ["street food", "taste test"]
        ) {
            return .cookingFood
        }
        if matches(
            tokens: ["finance", "economics", "economy", "investing", "stocks", "market", "markets", "crypto", "bitcoin", "business", "money", "startup"],
            phrases: ["wall street", "personal finance", "real estate"]
        ) {
            return .financeEconomics
        }
        if matches(
            tokens: ["comedy", "podcast", "podcasts", "standup", "interview", "interviews", "humor", "roast"],
            phrases: ["stand up", "talk show", "late night"]
        ) {
            return .comedyPodcasts
        }
        if matches(
            tokens: ["music", "concert", "concerts", "album", "vinyl", "guitar", "piano", "synth", "lofi", "audio"],
            phrases: ["live session", "lo fi", "tiny desk", "audio engineering"]
        ) {
            return .music
        }
        if matches(
            tokens: ["hardware", "tech", "gadget", "gadgets", "computer", "pc", "homelab", "silicon", "diy", "maker", "woodworking", "electronics", "apple"],
            phrases: ["3d print", "3d printing"]
        ) {
            return .techHardware
        }
        if matches(
            tokens: ["science", "space", "physics", "astronomy", "nasa", "biology", "chemistry", "math", "mathematics", "cosmos", "quantum", "engineering"],
            phrases: ["black hole"]
        ) {
            return .scienceSpace
        }
        if matches(
            tokens: ["documentary", "documentaries", "essay", "essays", "history", "mystery", "investigative", "explained"],
            phrases: ["video essay", "deep dive", "true crime"]
        ) {
            return .docsEssays
        }
        if matches(
            tokens: ["gaming", "game", "games", "retro", "nintendo", "playstation", "xbox", "esports", "rpg", "minecraft", "speedrun"],
            phrases: ["video game", "video games"]
        ) {
            return .gaming
        }
        if matches(
            tokens: ["news", "world", "geopolitics", "politics", "breaking", "briefing", "journalism", "election"],
            phrases: ["current events", "global affairs"]
        ) {
            return .newsWorld
        }
        if matches(
            tokens: ["sport", "sports", "fitness", "workout", "gym", "nba", "nfl", "soccer", "football", "ufc", "mma", "golf", "tennis", "running", "cycling", "baseball", "hockey"]
        ) {
            return .sportsFitness
        }
        if matches(
            tokens: ["travel", "outdoor", "outdoors", "hiking", "camping", "nature", "adventure", "vanlife", "backpacking", "bushcraft"],
            phrases: ["national park", "road trip"]
        ) {
            return .travelOutdoors
        }
        if matches(
            tokens: ["entertainment", "film", "movie", "movies", "cinema", "anime", "series", "photography", "filmmaking", "design", "art", "architecture"],
            phrases: ["tv show", "color grading"]
        ) {
            return .entertainmentFilm
        }

        return nil
    }
}

/// Renders a channel theme's generated 3D obsidian-glass artwork (or a matching glowing SF Symbol
/// tile for custom themes) inside a broadcast rounded-square emblem frame.
public struct ChannelThemeIconView: View {
    public let iconKey: ChannelThemeIconKey?
    public let fallbackSymbol: String
    public let colorHex: String
    public let size: CGFloat
    public let cornerRadius: CGFloat
    public let showBorder: Bool

    public init(
        theme: Theme,
        size: CGFloat = 36,
        cornerRadius: CGFloat? = nil,
        showBorder: Bool = true
    ) {
        self.iconKey = ChannelThemeIconCatalog.resolveKey(for: theme)
        self.fallbackSymbol = theme.iconName
        self.colorHex = theme.colorHex
        self.size = size
        self.cornerRadius = cornerRadius ?? max(4, (size * 0.24).rounded())
        self.showBorder = showBorder
    }

    public init(
        iconKey: ChannelThemeIconKey?,
        fallbackSymbol: String,
        colorHex: String,
        size: CGFloat = 36,
        cornerRadius: CGFloat? = nil,
        showBorder: Bool = true
    ) {
        self.iconKey = iconKey
        self.fallbackSymbol = fallbackSymbol
        self.colorHex = colorHex
        self.size = size
        self.cornerRadius = cornerRadius ?? max(4, (size * 0.24).rounded())
        self.showBorder = showBorder
    }

    private var accentColor: Color {
        Color(hex: colorHex)
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        ZStack {
            if let iconKey, let artwork = ChannelThemeIconCatalog.swiftUIImage(for: iconKey) {
                artwork
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
                    .frame(width: size, height: size)
            } else {
                LinearGradient(
                    colors: [
                        Color(hex: "#161E2B"),
                        Color(hex: "#0D121A")
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                RadialGradient(
                    colors: [
                        accentColor.opacity(0.28),
                        Color.clear
                    ],
                    center: .center,
                    startRadius: 1,
                    endRadius: size * 0.65
                )

                Image(systemName: fallbackSymbol.isEmpty ? "tv" : fallbackSymbol)
                    .font(.system(size: max(9, size * 0.44), weight: .semibold))
                    .foregroundStyle(accentColor)
                    .shadow(color: accentColor.opacity(0.45), radius: max(2, size * 0.12))
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay {
            if showBorder {
                shape.strokeBorder(
                    LinearGradient(
                        colors: [
                            accentColor.opacity(0.75),
                            Color.white.opacity(0.18),
                            accentColor.opacity(0.35)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: size >= 44 ? 1.5 : 1.0
                )
            }
        }
        .shadow(
            color: showBorder ? accentColor.opacity(size >= 44 ? 0.30 : 0.16) : .clear,
            radius: size >= 44 ? 10 : 4,
            y: size >= 44 ? 3 : 1
        )
    }
}

/// Broadcast tune-in popup banner displaying the generated channel icon, channel number & name,
/// and the currently airing video title + creator (used on macOS Split-Deck, Full Screen, and tvOS).
public struct ChannelTuneBannerView: View {
    public enum PresentationStyle: Sendable, Equatable {
        case splitDeck
        case fullScreen
        case tv
    }

    public let theme: Theme
    public let headline: String
    public let videoTitle: String?
    public let channelTitle: String?
    public let style: PresentationStyle

    public init(
        theme: Theme,
        headline: String? = nil,
        videoTitle: String? = nil,
        channelTitle: String? = nil,
        style: PresentationStyle = .fullScreen
    ) {
        self.theme = theme
        self.headline = headline ?? "\(theme.formattedChannelNumber) • \(theme.name.uppercased())"
        self.videoTitle = videoTitle
        self.channelTitle = channelTitle
        self.style = style
    }

    private var accentColor: Color {
        Color(hex: theme.colorHex)
    }

    private var iconSize: CGFloat {
        switch style {
        case .splitDeck: return 46
        case .fullScreen: return 54
        case .tv: return 82
        }
    }

    private var headlineFontSize: CGFloat {
        switch style {
        case .splitDeck: return 14
        case .fullScreen: return 16
        case .tv: return 34
        }
    }

    private var subtitleFontSize: CGFloat {
        switch style {
        case .splitDeck: return 11.5
        case .fullScreen: return 12.5
        case .tv: return 25
        }
    }

    private var cornerRadius: CGFloat {
        switch style {
        case .splitDeck: return 11
        case .fullScreen: return 12
        case .tv: return 22
        }
    }

    public var body: some View {
        let horizontalPad: CGFloat = style == .tv ? 26 : (style == .fullScreen ? 14 : 12)
        let verticalPad: CGFloat = style == .tv ? 18 : (style == .fullScreen ? 10 : 9)
        let itemSpacing: CGFloat = style == .tv ? 20 : 12

        HStack(spacing: itemSpacing) {
            ChannelThemeIconView(
                theme: theme,
                size: iconSize,
                cornerRadius: style == .tv ? 18 : 11,
                showBorder: true
            )

            VStack(alignment: .leading, spacing: style == .tv ? 6 : 4) {
                HStack(spacing: style == .tv ? 10 : 6) {
                    Circle()
                        .fill(accentColor)
                        .frame(width: style == .tv ? 10 : 7, height: style == .tv ? 10 : 7)

                    Text(headline)
                        .font(.system(size: headlineFontSize, weight: .heavy, design: .monospaced))
                        .foregroundStyle(BroadcastTheme.textPrimary)
                        .tracking(0.6)
                        .lineLimit(1)
                }

                if let subtitle = formattedSubtitle {
                    Text(subtitle)
                        .font(.system(size: subtitleFontSize, weight: .medium))
                        .foregroundStyle(BroadcastTheme.textSecondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, horizontalPad)
        .padding(.vertical, verticalPad)
        .background(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.black.opacity(style == .tv ? 0.90 : 0.86))
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(accentColor.opacity(style == .tv ? 0.82 : 0.65), lineWidth: style == .tv ? 2.5 : 1.1)
        )
        .shadow(color: Color.black.opacity(0.65), radius: style == .tv ? 24 : 16, y: style == .tv ? 8 : 5)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(formattedSubtitle.map { "\(headline), \($0)" } ?? headline)
    }

    private var formattedSubtitle: String? {
        let cleanTitle = videoTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cleanChannel = channelTitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanTitle.isEmpty && !cleanChannel.isEmpty {
            return "\(cleanTitle) • \(cleanChannel)"
        }
        if !cleanTitle.isEmpty {
            return cleanTitle
        }
        if !cleanChannel.isEmpty {
            return cleanChannel
        }
        return nil
    }
}
