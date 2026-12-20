import AppKit
import AVKit
import SwiftUI

/// macOS `NSViewRepresentable` wrapping `AVKit.AVRoutePickerView` styled with TubeGuide's dark broadcast tint.
public struct AirPlayRoutePickerView: NSViewRepresentable {
    /// Default normal icon tint (`#CBD5E1`) for dark broadcast chrome.
    public static let defaultNormalTint = NSColor(srgbRed: 0.796, green: 0.835, blue: 0.882, alpha: 1.0)
    /// Default highlighted hover tint (`#FFFFFF`).
    public static let defaultHighlightedTint = NSColor.white
    /// Default active AirPlay route tint (`#3B82F6`).
    public static let defaultActiveTint = NSColor(srgbRed: 0.231, green: 0.510, blue: 0.965, alpha: 1.0)
    /// Default active-highlighted tint (`#60A5FA`).
    public static let defaultActiveHighlightedTint = NSColor(srgbRed: 0.376, green: 0.647, blue: 0.980, alpha: 1.0)

    public let normalTint: NSColor
    public let highlightedTint: NSColor
    public let activeTint: NSColor
    public let activeHighlightedTint: NSColor
    public let isBordered: Bool
    public let onWillBeginPresentingRoutes: (@MainActor () -> Void)?
    public let onDidEndPresentingRoutes: (@MainActor () -> Void)?

    public init(
        normalTint: NSColor = AirPlayRoutePickerView.defaultNormalTint,
        highlightedTint: NSColor = AirPlayRoutePickerView.defaultHighlightedTint,
        activeTint: NSColor = AirPlayRoutePickerView.defaultActiveTint,
        activeHighlightedTint: NSColor = AirPlayRoutePickerView.defaultActiveHighlightedTint,
        isBordered: Bool = false,
        onWillBeginPresentingRoutes: (@MainActor () -> Void)? = nil,
        onDidEndPresentingRoutes: (@MainActor () -> Void)? = nil
    ) {
        self.normalTint = normalTint
        self.highlightedTint = highlightedTint
        self.activeTint = activeTint
        self.activeHighlightedTint = activeHighlightedTint
        self.isBordered = isBordered
        self.onWillBeginPresentingRoutes = onWillBeginPresentingRoutes
        self.onDidEndPresentingRoutes = onDidEndPresentingRoutes
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            onWillBeginPresentingRoutes: onWillBeginPresentingRoutes,
            onDidEndPresentingRoutes: onDidEndPresentingRoutes
        )
    }

    public func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.delegate = context.coordinator
        applyBroadcastStyling(to: picker)
        return picker
    }

    public func updateNSView(_ nsView: AVRoutePickerView, context: Context) {
        context.coordinator.onWillBeginPresentingRoutes = onWillBeginPresentingRoutes
        context.coordinator.onDidEndPresentingRoutes = onDidEndPresentingRoutes
        applyBroadcastStyling(to: nsView)
    }

    public static func dismantleNSView(_ nsView: AVRoutePickerView, coordinator: Coordinator) {
        nsView.delegate = nil
        if coordinator.isPresentingRoutes {
            coordinator.isPresentingRoutes = false
            coordinator.onDidEndPresentingRoutes?()
        }
    }

    public func applyBroadcastStyling(to picker: AVRoutePickerView) {
        picker.appearance = NSAppearance(named: .darkAqua)
        picker.isRoutePickerButtonBordered = isBordered
        picker.setRoutePickerButtonColor(normalTint, for: .normal)
        picker.setRoutePickerButtonColor(highlightedTint, for: .normalHighlighted)
        picker.setRoutePickerButtonColor(activeTint, for: .active)
        picker.setRoutePickerButtonColor(activeHighlightedTint, for: .activeHighlighted)
    }

    @MainActor
    public final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var onWillBeginPresentingRoutes: (@MainActor () -> Void)?
        var onDidEndPresentingRoutes: (@MainActor () -> Void)?
        var isPresentingRoutes: Bool = false

        init(
            onWillBeginPresentingRoutes: (@MainActor () -> Void)?,
            onDidEndPresentingRoutes: (@MainActor () -> Void)?
        ) {
            self.onWillBeginPresentingRoutes = onWillBeginPresentingRoutes
            self.onDidEndPresentingRoutes = onDidEndPresentingRoutes
        }

        public nonisolated func routePickerViewWillBeginPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            // Execute synchronously on MainActor so HoverHUDController locks auto-hide BEFORE
            // macOS fires `.onContinuousHover(.ended)` when the AirPlay popover steals hover.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.isPresentingRoutes = true
                    self.onWillBeginPresentingRoutes?()
                }
            } else {
                Task { @MainActor in
                    self.isPresentingRoutes = true
                    self.onWillBeginPresentingRoutes?()
                }
            }
        }

        public nonisolated func routePickerViewDidEndPresentingRoutes(_ routePickerView: AVRoutePickerView) {
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self.isPresentingRoutes = false
                    self.onDidEndPresentingRoutes?()
                }
            } else {
                Task { @MainActor in
                    self.isPresentingRoutes = false
                    self.onDidEndPresentingRoutes?()
                }
            }
        }
    }
}
