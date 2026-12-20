import AppKit
import Combine
import SwiftUI
import WebKit

/// Observable view model managing media-plane session health checks for `GoogleSignInSheetView`.
@MainActor
public final class GoogleSignInSheetModel: ObservableObject {
    @Published public var sessionHealth = MediaSessionHealth()
    @Published public var isCheckingStatus = false

    private let sessionStore: WebPlayerSessionStore
    private let onSessionHealthChange: (@MainActor (MediaSessionHealth) -> Void)?

    public init(
        sessionStore: WebPlayerSessionStore = .shared,
        onSessionHealthChange: (@MainActor (MediaSessionHealth) -> Void)? = nil
    ) {
        self.sessionStore = sessionStore
        self.onSessionHealthChange = onSessionHealthChange
    }

    @discardableResult
    public func refreshStatus() async -> MediaSessionHealth {
        isCheckingStatus = true
        defer { isCheckingStatus = false }
        let health = await sessionStore.checkYouTubeSessionHealth()
        sessionHealth = health
        onSessionHealthChange?(health)
        return health
    }
}

/// SwiftUI sheet hosting an authenticated Google / YouTube Sign-In `WKWebView` backed by the
/// shared persistent `WKWebsiteDataStore` so playback inherits YouTube Premium session cookies.
public struct GoogleSignInSheetView: View {
    public static let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube")!

    @Environment(\.dismiss) private var dismiss

    private let sessionStore: WebPlayerSessionStore
    private let onDone: (@MainActor (MediaSessionHealth) -> Void)?

    @StateObject private var model: GoogleSignInSheetModel

    public init(
        sessionStore: WebPlayerSessionStore = .shared,
        onSessionHealthChange: (@MainActor (MediaSessionHealth) -> Void)? = nil,
        onDone: (@MainActor (MediaSessionHealth) -> Void)? = nil
    ) {
        self.sessionStore = sessionStore
        self.onDone = onDone
        self._model = StateObject(
            wrappedValue: GoogleSignInSheetModel(
                sessionStore: sessionStore,
                onSessionHealthChange: onSessionHealthChange
            )
        )
    }

    public var body: some View {
        VStack(spacing: 0) {
            toolbarHeader
            Divider()
                .overlay(Color(red: 0.165, green: 0.188, blue: 0.220))
            GoogleEmbeddedSignInWebView(
                url: Self.signInURL,
                sessionStore: sessionStore,
                onNavigationFinished: {
                    Task { await model.refreshStatus() }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Color(red: 0.071, green: 0.078, blue: 0.090))
        .frame(minWidth: 520, idealWidth: 640, minHeight: 620, idealHeight: 740)
        .task {
            await model.refreshStatus()
        }
    }

    private var toolbarHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("YouTube Media Session Sign-In")
                    .font(.headline)
                    .foregroundStyle(.white)
                statusIndicator
            }

            Spacer()

            Button {
                Task { await model.refreshStatus() }
            } label: {
                Label("Refresh Status", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .disabled(model.isCheckingStatus)

            Button("Done") {
                Task {
                    let latest = await model.refreshStatus()
                    onDone?(latest)
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("w", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(red: 0.106, green: 0.122, blue: 0.141))
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        if model.sessionHealth.hasPremiumSessionCookies {
            return Color(red: 0.180, green: 0.800, blue: 0.443)
        }
        if model.sessionHealth.isSignedIn {
            return Color(red: 0.945, green: 0.769, blue: 0.059)
        }
        return Color.gray
    }

    private var statusText: String {
        if model.isCheckingStatus {
            return "Checking YouTube session cookies..."
        }
        if model.sessionHealth.hasPremiumSessionCookies {
            return "Signed in • YouTube session ready (\(model.sessionHealth.cookieCount) cookies)"
        }
        if model.sessionHealth.isSignedIn {
            return "Google account detected • Finish redirecting to YouTube (\(model.sessionHealth.cookieCount) cookies)"
        }
        return "Not signed in • Sign in with your YouTube Premium Google account"
    }
}

/// Reusable embedded Google / YouTube Sign-In `WKWebView` backed by the shared persistent
/// `WKWebsiteDataStore` so startup onboarding and Settings sheets share the exact same login flow.
public struct GoogleEmbeddedSignInWebView: NSViewRepresentable {
    public let url: URL
    public let sessionStore: WebPlayerSessionStore
    public let onNavigationFinished: @MainActor () -> Void

    public init(
        url: URL = GoogleSignInSheetView.signInURL,
        sessionStore: WebPlayerSessionStore = .shared,
        onNavigationFinished: @escaping @MainActor () -> Void
    ) {
        self.url = url
        self.sessionStore = sessionStore
        self.onNavigationFinished = onNavigationFinished
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onNavigationFinished: onNavigationFinished)
    }

    public func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = sessionStore.dataStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.underPageBackgroundColor = NSColor(srgbRed: 0.071, green: 0.078, blue: 0.090, alpha: 1.0)
        webView.load(URLRequest(url: url))
        return webView
    }

    public func updateNSView(_ nsView: WKWebView, context: Context) {
        context.coordinator.onNavigationFinished = onNavigationFinished
    }

    public static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        nsView.navigationDelegate = nil
        nsView.uiDelegate = nil
        nsView.stopLoading()
    }

    @MainActor
    public final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onNavigationFinished: @MainActor () -> Void

        init(onNavigationFinished: @escaping @MainActor () -> Void) {
            self.onNavigationFinished = onNavigationFinished
        }

        public func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            guard let url = navigationAction.request.url else {
                decisionHandler(.cancel)
                return
            }
            let scheme = url.scheme?.lowercased() ?? ""
            if scheme == "https" || scheme == "about" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        public func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url,
               url.scheme?.lowercased() == "https" {
                webView.load(URLRequest(url: url))
            }
            return nil
        }

        public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onNavigationFinished()
        }
    }
}
