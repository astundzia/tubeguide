import SwiftUI
import TubeGuideDomain

/// Numbered broadcast channel badge (`CH 02`) styled with the theme's accent color and channel icon.
public struct ChannelBadgeView: View {
    public enum Size: Sendable, Equatable {
        case compact
        case standard
    }

    public let channelNumber: Int
    public let colorHex: String
    public let iconName: String
    public let title: String?
    public let size: Size
    public let themeId: String?
    public let themeName: String?
    public let showIcon: Bool

    public init(
        theme: Theme,
        size: Size = .standard,
        showName: Bool = false,
        showIcon: Bool = true
    ) {
        self.channelNumber = theme.channelNumber
        self.colorHex = theme.colorHex
        self.iconName = theme.iconName
        self.title = showName ? theme.name : nil
        self.size = size
        self.themeId = theme.themeId
        self.themeName = theme.name
        self.showIcon = showIcon
    }

    public init(
        channelNumber: Int,
        colorHex: String,
        iconName: String,
        title: String? = nil,
        size: Size = .standard,
        themeId: String? = nil,
        showIcon: Bool = true
    ) {
        self.channelNumber = channelNumber
        self.colorHex = colorHex
        self.iconName = iconName
        self.title = title
        self.size = size
        self.themeId = themeId
        self.themeName = title
        self.showIcon = showIcon
    }

    private var formattedNumber: String {
        String(format: "CH %02d", channelNumber)
    }

    private var accentColor: Color {
        Color(hex: colorHex)
    }

    private var resolvedArtworkKey: ChannelThemeIconKey? {
        ChannelThemeIconCatalog.resolveKey(
            themeId: themeId,
            name: themeName ?? title,
            iconName: iconName
        )
    }

    public var body: some View {
        HStack(spacing: size == .compact ? 4 : 6) {
            if showIcon {
                if let resolvedArtworkKey {
                    ChannelThemeIconView(
                        iconKey: resolvedArtworkKey,
                        fallbackSymbol: iconName,
                        colorHex: colorHex,
                        size: size == .compact ? 14 : 18,
                        cornerRadius: size == .compact ? 3 : 4,
                        showBorder: false
                    )
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: size == .compact ? 10 : 12, weight: .semibold))
                        .foregroundStyle(accentColor)
                }
            }

            Text(formattedNumber)
                .font(.system(size: size == .compact ? 10 : 12, weight: .bold, design: .monospaced))
                .foregroundStyle(BroadcastTheme.textPrimary)

            if let title, !title.isEmpty {
                Text(title)
                    .font(.system(size: size == .compact ? 11 : 12, weight: .medium))
                    .foregroundStyle(BroadcastTheme.textSecondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, size == .compact ? 6 : 8)
        .padding(.vertical, size == .compact ? 3 : 5)
        .background(
            RoundedRectangle(cornerRadius: size == .compact ? 5 : 6, style: .continuous)
                .fill(accentColor.opacity(0.18))
        )
        .overlay(
            RoundedRectangle(cornerRadius: size == .compact ? 5 : 6, style: .continuous)
                .strokeBorder(accentColor.opacity(0.55), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title.map { "\(formattedNumber), \($0)" } ?? formattedNumber)
    }
}
