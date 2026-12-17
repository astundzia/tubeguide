import SwiftUI
import TubeGuideDomain

// MARK: - Hex Color Parsing

/// Pure, platform-agnostic hex color parser for exact dark broadcast tokens and unit testing.
public enum HexColorParser: Sendable {
    /// Parses `#RGB`, `RGB`, `#RRGGBB`, `RRGGBB`, `#RRGGBBAA`, or `RRGGBBAA` into normalized sRGB components `[0.0, 1.0]`.
    public static func rgb(from hex: String) -> (r: Double, g: Double, b: Double)? {
        guard let components = rgba(from: hex) else { return nil }
        return (r: components.r, g: components.g, b: components.b)
    }

    /// Parses `#RGB`, `RGB`, `#RRGGBB`, `RRGGBB`, `#RRGGBBAA`, or `RRGGBBAA` into normalized sRGB + alpha components `[0.0, 1.0]`.
    public static func rgba(from hex: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        var cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("#") {
            cleaned.removeFirst()
        }

        guard !cleaned.isEmpty,
              cleaned.unicodeScalars.allSatisfy({ scalar in
                  (0x30...0x39).contains(scalar.value) || // 0-9
                  (0x41...0x46).contains(scalar.value) || // A-F
                  (0x61...0x66).contains(scalar.value)    // a-f
              })
        else {
            return nil
        }

        switch cleaned.count {
        case 3:
            guard let raw = UInt64(cleaned, radix: 16) else { return nil }
            let r = Double((raw & 0xF00) >> 8) / 15.0
            let g = Double((raw & 0x0F0) >> 4) / 15.0
            let b = Double(raw & 0x00F) / 15.0
            return (r: r, g: g, b: b, a: 1.0)

        case 6:
            guard let raw = UInt64(cleaned, radix: 16) else { return nil }
            let r = Double((raw & 0xFF0000) >> 16) / 255.0
            let g = Double((raw & 0x00FF00) >> 8) / 255.0
            let b = Double(raw & 0x0000FF) / 255.0
            return (r: r, g: g, b: b, a: 1.0)

        case 8:
            guard let raw = UInt64(cleaned, radix: 16) else { return nil }
            let r = Double((raw & 0xFF000000) >> 24) / 255.0
            let g = Double((raw & 0x00FF0000) >> 16) / 255.0
            let b = Double((raw & 0x0000FF00) >> 8) / 255.0
            let a = Double(raw & 0x000000FF) / 255.0
            return (r: r, g: g, b: b, a: a)

        default:
            return nil
        }
    }
}

public extension Color {
    /// Initializes an sRGB `Color` from a hex string (`#RRGGBB`, `RRGGBB`, `#RGB`, or `#RRGGBBAA`).
    /// Falls back to `#3B82F6` (broadcast accent blue) if the hex string is malformed.
    init(hex: String) {
        if let rgba = HexColorParser.rgba(from: hex) {
            self.init(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a)
        } else {
            self.init(.sRGB, red: 59.0 / 255.0, green: 130.0 / 255.0, blue: 246.0 / 255.0, opacity: 1.0)
        }
    }
}

// MARK: - Dark Broadcast Design Tokens (Sections 7.1 & 7.2)

public enum BroadcastTheme: Sendable {
    // Hex string constants
    public static let surfaceBackgroundHex = "#121417"
    public static let panelBackgroundHex = "#1B1F24"
    public static let elevatedPanelHex = "#232830"
    public static let hairlineBorderHex = "#2A3038"
    public static let liveRedHex = "#E53935"
    public static let premiumGoldHex = "#F59E0B"
    public static let accentBlueHex = "#3B82F6"
    public static let textPrimaryHex = "#F3F4F6"
    public static let textSecondaryHex = "#9CA3AF"
    public static let textMutedHex = "#6B7280"

    // Surface & border tokens
    public static let surfaceBackground = Color(hex: surfaceBackgroundHex)
    public static let panelBackground = Color(hex: panelBackgroundHex)
    public static let elevatedPanel = Color(hex: elevatedPanelHex)
    public static let hairlineBorder = Color(hex: hairlineBorderHex)

    // Semantic accent tokens
    public static let liveRed = Color(hex: liveRedHex)
    public static let premiumGold = Color(hex: premiumGoldHex)
    public static let accentBlue = Color(hex: accentBlueHex)

    // Typography tokens
    public static let textPrimary = Color(hex: textPrimaryHex)
    public static let textSecondary = Color(hex: textSecondaryHex)
    public static let textMuted = Color(hex: textMutedHex)

    // Layout metrics from Section 7.1 & 7.2
    public static let minWindowWidth: CGFloat = 1180
    public static let minWindowHeight: CGFloat = 740
    public static let defaultWindowWidth: CGFloat = 1440
    public static let defaultWindowHeight: CGFloat = 900
    public static let sidebarWidth: CGFloat = 220
    public static let channelColumnWidth: CGFloat = 190
    public static let footerHeight: CGFloat = 28

    /// Returns the exact Section 7.2 hex string for a SponsorBlock category.
    public static func sponsorColorHex(for category: SponsorCategory) -> String {
        switch category {
        case .sponsor:
            return "#2ECC71"
        case .selfpromo:
            return "#F1C40F"
        case .intro, .preview:
            return "#00CEC9"
        case .outro:
            return "#9B59B6"
        case .interaction:
            return "#E84393"
        case .musicOfftopic:
            return "#E67E22"
        case .filler:
            return "#74B9FF"
        }
    }

    private static let sponsorColorSponsor = Color(hex: "#00D400")
    private static let sponsorColorSelfPromo = Color(hex: "#FFFF00")
    private static let sponsorColorIntro = Color(hex: "#00FFFF")
    private static let sponsorColorPreview = Color(hex: "#00CEC9")
    private static let sponsorColorOutro = Color(hex: "#9B59B6")
    private static let sponsorColorInteraction = Color(hex: "#E84393")
    private static let sponsorColorMusicOfftopic = Color(hex: "#E67E22")
    private static let sponsorColorFiller = Color(hex: "#74B9FF")

    /// Returns the exact Section 7.2 SwiftUI `Color` for a SponsorBlock category (pre-cached).
    public static func sponsorColor(for category: SponsorCategory) -> Color {
        switch category {
        case .sponsor: return sponsorColorSponsor
        case .selfpromo: return sponsorColorSelfPromo
        case .intro: return sponsorColorIntro
        case .preview: return sponsorColorPreview
        case .outro: return sponsorColorOutro
        case .interaction: return sponsorColorInteraction
        case .musicOfftopic: return sponsorColorMusicOfftopic
        case .filler: return sponsorColorFiller
        }
    }
}

// MARK: - Navigation Destinations (Sections 7.1 & 7.4)

public enum AppDestination: String, CaseIterable, Sendable, Hashable, Identifiable {
    case liveGuide = "live_guide"
    case themesAndChannels = "themes_and_channels"
    case sponsorBlockStats = "sponsorblock_stats"
    case watchHistory = "watch_history"
    case settings = "settings"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .liveGuide:
            return "Live Guide"
        case .themesAndChannels:
            return "Themes & Channels"
        case .sponsorBlockStats:
            return "SponsorBlock Stats"
        case .watchHistory:
            return "Watch History"
        case .settings:
            return "Settings"
        }
    }

    public var systemImage: String {
        switch self {
        case .liveGuide:
            return "tv"
        case .themesAndChannels:
            return "square.grid.2x2"
        case .sponsorBlockStats:
            return "shield.lefthalf.filled"
        case .watchHistory:
            return "clock.arrow.circlepath"
        case .settings:
            return "gearshape"
        }
    }
}

public enum SettingsTab: String, CaseIterable, Sendable, Hashable, Identifiable {
    case general = "general"
    case curation = "curation"
    case playbackAudio = "playback_audio"
    case sponsorBlock = "sponsorblock"
    case accountSync = "account_sync"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general:
            return "General"
        case .curation:
            return "Guide & Content Curation"
        case .playbackAudio:
            return "Playback & Audio"
        case .sponsorBlock:
            return "SponsorBlock"
        case .accountSync:
            return "Account & Sync"
        }
    }

    public var systemImage: String {
        switch self {
        case .general:
            return "gearshape"
        case .curation:
            return "slider.horizontal.3"
        case .playbackAudio:
            return "speaker.wave.2"
        case .sponsorBlock:
            return "forward.end.alt"
        case .accountSync:
            return "person.crop.circle.badge.checkmark"
        }
    }
}
