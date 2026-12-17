import SwiftUI
import TubeGuideDomain

/// Numbered broadcast channel badge (`CH 02`) styled with the theme's accent color and SF Symbol.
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

    public init(
        theme: Theme,
        size: Size = .standard,
        showName: Bool = false
    ) {
        self.channelNumber = theme.channelNumber
        self.colorHex = theme.colorHex
        self.iconName = theme.iconName
        self.title = showName ? theme.name : nil
        self.size = size
    }

    public init(
        channelNumber: Int,
        colorHex: String,
        iconName: String,
        title: String? = nil,
        size: Size = .standard
    ) {
        self.channelNumber = channelNumber
        self.colorHex = colorHex
        self.iconName = iconName
        self.title = title
        self.size = size
    }

    private var formattedNumber: String {
        String(format: "CH %02d", channelNumber)
    }

    private var accentColor: Color {
        Color(hex: colorHex)
    }

    public var body: some View {
        HStack(spacing: size == .compact ? 4 : 6) {
            Image(systemName: iconName)
                .font(.system(size: size == .compact ? 10 : 12, weight: .semibold))
                .foregroundStyle(accentColor)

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
