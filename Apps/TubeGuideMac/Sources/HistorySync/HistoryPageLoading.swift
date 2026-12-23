import Foundation
import TubeGuideDomain
import WebKit

/// Abstraction for loading the authenticated YouTube `/feed/history` payload
/// (either serialized `window.ytInitialData` JSON or the raw HTML document).
public protocol HistoryPageLoading: Sendable {
    func loadHistoryPageHTML() async throws -> String
}

/// Deterministic offline `HistoryPageLoading` implementation for unit tests and previews.
public struct StaticHistoryPageLoader: HistoryPageLoading, Sendable {
    private let provider: @Sendable () async throws -> String

    public init(html: String) {
        self.provider = { html }
    }

    public init(error: any Error) {
        self.provider = { throw error }
    }

    public init(result: Result<String, any Error>) {
        self.provider = { try result.get() }
    }

    public init(provider: @escaping @Sendable () async throws -> String) {
        self.provider = provider
    }

    public func loadHistoryPageHTML() async throws -> String {
        try await provider()
    }
}

/// Loads `https://www.youtube.com/feed/history` inside an offscreen `WKWebView`
/// sharing `WKWebsiteDataStore.default()`, evaluating `JSON.stringify(window.ytInitialData)`
/// with a document HTML fallback and an enforced timeout so background sync never hangs.
public struct OffscreenWKWebViewHistoryLoader: HistoryPageLoading, Sendable {
    public static let defaultHistoryURL: URL = {
        guard let url = URL(string: "https://www.youtube.com/feed/history") else {
            preconditionFailure("Invalid static YouTube history URL.")
        }
        return url
    }()

    public static let defaultTimeoutSeconds: TimeInterval = 45.0
    public static let defaultMaxScrollPages: Int = 15

    public let historyURL: URL
    public let timeoutSeconds: TimeInterval
    public let maxScrollPages: Int
    private let dataStoreProvider: @MainActor @Sendable () -> WKWebsiteDataStore

    public init(
        historyURL: URL = OffscreenWKWebViewHistoryLoader.defaultHistoryURL,
        timeoutSeconds: TimeInterval = OffscreenWKWebViewHistoryLoader.defaultTimeoutSeconds,
        maxScrollPages: Int = OffscreenWKWebViewHistoryLoader.defaultMaxScrollPages,
        dataStoreProvider: @escaping @MainActor @Sendable () -> WKWebsiteDataStore = { @MainActor in
            WKWebsiteDataStore.default()
        }
    ) {
        self.historyURL = historyURL
        self.timeoutSeconds = max(0.1, timeoutSeconds)
        self.maxScrollPages = max(0, maxScrollPages)
        self.dataStoreProvider = dataStoreProvider
    }

    public func loadHistoryPageHTML() async throws -> String {
        try Task.checkCancellation()
        let session = await MainActor.run {
            OffscreenHistoryWebViewSession(
                dataStore: dataStoreProvider(),
                timeoutSeconds: timeoutSeconds,
                maxScrollPages: maxScrollPages
            )
        }
        return try await withTaskCancellationHandler {
            try await session.loadInitialDataOrHTML(url: historyURL)
        } onCancel: {
            Task { @MainActor in
                session.cancel()
            }
        }
    }
}

// MARK: - History Navigation Origin Policy & JS Scripts

internal enum HistoryPageURLPolicy: Sendable {
    static let allowedHosts: Set<String> = [
        "www.youtube.com",
        "m.youtube.com",
        "youtube.com"
    ]

    static func isAllowedYouTubeURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return allowedHosts.contains(host)
    }

    static func isGoogleAccountsURL(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "accounts.google.com" || host.hasSuffix(".accounts.google.com")
    }
}

internal enum HistoryPageScripts: Sendable {
    /// Async JavaScript body (run via `WKWebView.callAsyncJavaScript`) that starts from
    /// `window.ytInitialData` and fetches up to `maxPages` `/youtubei/v1/browse` continuation
    /// pages using the authenticated YouTube WebKit session cookies and `SAPISIDHASH`.
    /// Returns a JSON string shaped `{ "contents": ..., "onResponseReceivedActions": [...], "continuationPageCount": N }`
    /// so `YouTubeInitialDataParser` parses every page with full native metadata & resume percentages.
    static let fetchContinuationHistoryScriptBody = """
        const allowedOrigins = new Set([
            'https://www.youtube.com',
            'https://m.youtube.com',
            'https://youtube.com'
        ]);
        if (!allowedOrigins.has(window.location.origin)) {
            return null;
        }

        const initial = (typeof window.ytInitialData === 'object' && window.ytInitialData !== null)
            ? window.ytInitialData
            : null;
        if (!initial || !initial.contents) {
            return null;
        }

        const getCookie = (name) => {
            const parts = (document.cookie || '').split(';');
            for (const part of parts) {
                const idx = part.indexOf('=');
                if (idx < 0) continue;
                const k = part.slice(0, idx).trim();
                if (k === name) {
                    // Hash the raw cookie value verbatim as transmitted in the Cookie header
                    // (avoid percent-decoding, which mutates %XX sequences before SHA-1).
                    return part.slice(idx + 1).trim();
                }
            }
            return null;
        };

        const sha1Hex = async (text) => {
            const bytes = new TextEncoder().encode(text);
            const digest = await window.crypto.subtle.digest('SHA-1', bytes);
            return Array.from(new Uint8Array(digest))
                .map((b) => b.toString(16).padStart(2, '0'))
                .join('');
        };

        const buildAuthHeader = async () => {
            if (!window.crypto || !window.crypto.subtle) return null;
            const origin = window.location.origin;
            if (!allowedOrigins.has(origin)) return null;
            const ts = Math.floor(Date.now() / 1000);
            const schemes = [
                ['SAPISIDHASH', getCookie('SAPISID')],
                ['SAPISID1PHASH', getCookie('__Secure-1PAPISID')],
                ['SAPISID3PHASH', getCookie('__Secure-3PAPISID')]
            ];
            const tokens = [];
            for (const [scheme, val] of schemes) {
                if (!val) continue;
                const h = await sha1Hex(`${ts} ${val} ${origin}`);
                tokens.push(`${scheme} ${ts}_${h}`);
            }
            return tokens.length > 0 ? tokens.join(' ') : null;
        };

        const findContinuationToken = (node) => {
            if (!node || typeof node !== 'object') return null;
            if (Array.isArray(node)) {
                for (let i = node.length - 1; i >= 0; i--) {
                    const tok = findContinuationToken(node[i]);
                    if (tok) return tok;
                }
                return null;
            }
            if (node.continuationItemRenderer) {
                const ep = node.continuationItemRenderer.continuationEndpoint;
                const tok = ep && ep.continuationCommand && ep.continuationCommand.token;
                if (typeof tok === 'string' && tok.length > 0) return tok;
            }
            for (const key of Object.keys(node)) {
                if (key === 'topbar' || key === 'header' || key === 'responseContext' || key === 'trackingParams') {
                    continue;
                }
                const tok = findContinuationToken(node[key]);
                if (tok) return tok;
            }
            return null;
        };

        const allActions = Array.isArray(initial.onResponseReceivedActions)
            ? [...initial.onResponseReceivedActions]
            : [];
        let continuationPageCount = 0;
        let hasInitialContinuationToken = false;

        try {
            const ytcfg = window.ytcfg;
            const apiKey = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_API_KEY') : null;
            const context = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT') : null;
            const authUser = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('SESSION_INDEX') : null) ?? '0';
            const visitorData = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('VISITOR_DATA') : null;
            const pageId = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('DELEGATED_SESSION_ID') : null;
            const clientName = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT_CLIENT_NAME') : null) ?? 1;
            const clientVersion = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CLIENT_VERSION') : null)
                || (context && context.client && context.client.clientVersion)
                || '';
            const authHeader = await buildAuthHeader();

            let nextToken = findContinuationToken(initial.contents);
            hasInitialContinuationToken = Boolean(nextToken);
            const seenTokens = new Set();
            const limit = typeof maxPages === 'number' && maxPages > 0 ? Math.floor(maxPages) : 0;

            if (apiKey && context && authHeader && limit > 0) {
                const origin = window.location.origin;
                for (let page = 0; page < limit && nextToken && !seenTokens.has(nextToken); page++) {
                    seenTokens.add(nextToken);
                    const controller = new AbortController();
                    const timer = setTimeout(() => controller.abort(), 5000);
                    try {
                        const headers = {
                            'Content-Type': 'application/json',
                            'Authorization': authHeader,
                            'X-Origin': origin,
                            'X-Goog-AuthUser': String(authUser),
                            'X-Youtube-Client-Name': String(clientName)
                        };
                        if (clientVersion) headers['X-Youtube-Client-Version'] = String(clientVersion);
                        if (visitorData) headers['X-Goog-Visitor-Id'] = String(visitorData);
                        if (pageId) headers['X-Goog-PageId'] = String(pageId);

                        const resp = await fetch(`/youtubei/v1/browse?key=${encodeURIComponent(apiKey)}`, {
                            method: 'POST',
                            credentials: 'include',
                            headers,
                            body: JSON.stringify({ context, continuation: nextToken }),
                            signal: controller.signal
                        });
                        clearTimeout(timer);
                        if (!resp.ok) break;
                        const data = await resp.json();
                        const actions = data && data.onResponseReceivedActions;
                        if (!Array.isArray(actions) || actions.length === 0) break;
                        for (const action of actions) {
                            allActions.push(action);
                        }
                        continuationPageCount += 1;
                        nextToken = findContinuationToken(actions);
                    } catch (_) {
                        clearTimeout(timer);
                        break;
                    }
                }
            }
        } catch (_) {}

        return JSON.stringify({
            contents: initial.contents,
            onResponseReceivedActions: allActions,
            continuationPageCount,
            hasInitialContinuationToken
        });
        """
}

// MARK: - Offscreen WKWebView Session (@MainActor)

@MainActor
private final class OffscreenHistoryWebViewSession: NSObject, WKNavigationDelegate {
    private static let fetchContinuationHistoryScriptBody = HistoryPageScripts.fetchContinuationHistoryScriptBody

    private static let scrollStepScript = """
        (() => {
            try {
                const scroller = document.scrollingElement || document.documentElement || document.body;
                if (scroller) {
                    window.scrollTo(0, scroller.scrollHeight);
                    window.dispatchEvent(new Event('scroll'));
                }
                const cont = document.querySelector('ytd-continuation-item-renderer');
                if (cont && typeof cont.scrollIntoView === 'function') {
                    cont.scrollIntoView({ behavior: 'instant', block: 'end' });
                }
                const links = document.querySelectorAll('a[href*="/watch?v="], a[href*="/shorts/"]');
                return String(links.length);
            } catch (_) {
                return "0";
            }
        })()
        """

    private static let combinedInitialAndDOMHistoryScript = """
        (() => {
            try {
                const videoIdFromHref = (href) => {
                    if (!href) return null;
                    try {
                        const u = new URL(href, window.location.origin);
                        const v = u.searchParams.get('v');
                        if (v && /^[A-Za-z0-9_-]{11}$/.test(v)) return v;
                        const m = u.pathname.match(/^\\/shorts\\/([A-Za-z0-9_-]{11})/);
                        if (m) return m[1];
                    } catch (_) {}
                    return null;
                };

                const parsePercent = (el) => {
                    if (!el) return null;
                    const bar = el.querySelector('#progress, .ytThumbnailOverlayProgressBarHostWatchedProgressBarSegment, ytd-thumbnail-overlay-resume-playback-renderer #progress');
                    if (bar && bar.style && bar.style.width) {
                        const num = parseFloat(bar.style.width);
                        if (Number.isFinite(num) && num >= 0 && num <= 100) {
                            return Math.round(num);
                        }
                    }
                    return null;
                };

                const initial = (typeof window.ytInitialData === 'object' && window.ytInitialData !== null)
                    ? window.ytInitialData
                    : null;

                // Seed `seen` with every videoId already present in `window.ytInitialData` so DOM
                // fallback cards never overwrite real partial progress from `ytInitialData.contents`.
                const seen = new Set();
                const collectInitialVideoIds = (node) => {
                    if (!node || typeof node !== 'object') return;
                    if (Array.isArray(node)) {
                        for (let i = 0; i < node.length; i++) collectInitialVideoIds(node[i]);
                        return;
                    }
                    if (typeof node.videoId === 'string' && /^[A-Za-z0-9_-]{11}$/.test(node.videoId)) {
                        seen.add(node.videoId);
                    }
                    if (typeof node.contentId === 'string' && /^[A-Za-z0-9_-]{11}$/.test(node.contentId)) {
                        seen.add(node.contentId);
                    }
                    for (const key of Object.keys(node)) {
                        if (key === 'topbar' || key === 'header' || key === 'responseContext' || key === 'trackingParams') {
                            continue;
                        }
                        collectInitialVideoIds(node[key]);
                    }
                };
                if (initial) {
                    collectInitialVideoIds(initial.contents);
                    collectInitialVideoIds(initial.onResponseReceivedActions);
                }

                const scrolledRenderers = [];
                const cards = document.querySelectorAll('ytd-video-renderer, yt-lockup-view-model');

                for (const card of cards) {
                    const link = card.querySelector('a#video-title, a#thumbnail, a[href*="/watch?v="], a[href*="/shorts/"]');
                    const vid = videoIdFromHref(link ? link.getAttribute('href') : null);
                    if (!vid || seen.has(vid)) continue;
                    seen.add(vid);

                    const titleEl = card.querySelector('#video-title, h3 a, .yt-lockup-metadata-view-model__title, a[title]');
                    const titleText = (titleEl && (titleEl.textContent || titleEl.getAttribute('title')) || '').trim();

                    const chLink = card.querySelector('ytd-channel-name a, a[href*="/channel/"], a[href*="/@"]');
                    const chTitle = (chLink && chLink.textContent || '').trim();
                    let chId = null;
                    if (chLink) {
                        const chHref = chLink.getAttribute('href') || '';
                        const cm = chHref.match(/\\/channel\\/(UC[A-Za-z0-9_-]+)/);
                        if (cm) chId = cm[1];
                    }

                    const durEl = card.querySelector('ytd-thumbnail-overlay-time-status-renderer #text, .badge-shape-wiz__text, badge-shape .yt-badge-shape__text');
                    const durText = (durEl && durEl.textContent || '').trim();
                    const pct = parsePercent(card);

                    const renderer = { videoId: vid };
                    if (titleText) renderer.title = { simpleText: titleText };
                    if (chTitle) {
                        const run = { text: chTitle };
                        if (chId) {
                            run.navigationEndpoint = { browseEndpoint: { browseId: chId } };
                        }
                        renderer.ownerText = { runs: [run] };
                    }
                    if (durText) renderer.lengthText = { simpleText: durText };
                    if (pct !== null) {
                        renderer.thumbnailOverlays = [{
                            thumbnailOverlayResumePlaybackRenderer: { percentDurationWatched: pct }
                        }];
                    } else {
                        // Never assume an unhydrated/missing DOM progress bar means 100% watched.
                        renderer.tgDomFallbackMissingProgress = true;
                    }
                    scrolledRenderers.push({ videoRenderer: renderer });
                }

                const actions = [];
                if (initial && Array.isArray(initial.onResponseReceivedActions)) {
                    for (const a of initial.onResponseReceivedActions) actions.push(a);
                }
                if (scrolledRenderers.length > 0) {
                    actions.push({
                        appendContinuationItemsAction: {
                            continuationItems: scrolledRenderers
                        }
                    });
                }
                if (!initial && actions.length === 0) {
                    return null;
                }
                const payload = {
                    contents: initial ? initial.contents : null,
                    onResponseReceivedActions: actions
                };
                return JSON.stringify(payload);
            } catch (_) {
                try {
                    if (typeof window.ytInitialData === 'object' && window.ytInitialData !== null) {
                        return JSON.stringify(window.ytInitialData);
                    }
                } catch (_) {}
                return null;
            }
        })()
        """

    private static let initialDataScript = """
        (() => {
            try {
                if (typeof window.ytInitialData === 'object' && window.ytInitialData !== null) {
                    return JSON.stringify(window.ytInitialData);
                }
            } catch (_) {}
            return null;
        })()
        """

    private static let documentHTMLScript = """
        (() => {
            return document.documentElement ? document.documentElement.outerHTML : '';
        })()
        """

    private let webView: WKWebView
    private let timeoutSeconds: TimeInterval
    private let maxScrollPages: Int
    private var navigationContinuation: CheckedContinuation<Void, any Error>?
    private var evaluationContinuation: CheckedContinuation<String?, any Error>?
    private var timeoutTask: Task<Void, Never>?
    private var isCancelled = false
    private var isTimedOut = false

    init(dataStore: WKWebsiteDataStore, timeoutSeconds: TimeInterval, maxScrollPages: Int = 10) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        self.webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            configuration: configuration
        )
        self.timeoutSeconds = timeoutSeconds
        self.maxScrollPages = maxScrollPages
        super.init()
        self.webView.navigationDelegate = self
    }

    func loadInitialDataOrHTML(url: URL) async throws -> String {
        guard HistoryPageURLPolicy.isAllowedYouTubeURL(url) else {
            if HistoryPageURLPolicy.isGoogleAccountsURL(url) {
                throw DomainError.authenticationRequired
            }
            throw DomainError.networkError(
                "Refused to load YouTube watch history from untrusted URL: \(url.absoluteString)"
            )
        }

        startTimeoutTimer()
        defer { cleanup() }

        try await waitForNavigation(to: url)

        if HistoryPageURLPolicy.isGoogleAccountsURL(webView.url) {
            throw DomainError.authenticationRequired
        }
        guard HistoryPageURLPolicy.isAllowedYouTubeURL(webView.url) else {
            throw DomainError.networkError(
                "Refused to run watch history sync on unexpected origin: \(webView.url?.absoluteString ?? "nil")"
            )
        }

        // Primary path: fetch up to `maxScrollPages` InnerTube `/youtubei/v1/browse` continuation
        // pages directly inside the authenticated `/feed/history` WebKit session so we capture
        // 1,000+ recent watched videos with exact resume percentages even offscreen.
        do {
            if let paginatedJSON = try await callAsyncJavaScriptString(
                Self.fetchContinuationHistoryScriptBody,
                arguments: ["maxPages": maxScrollPages]
            ), !paginatedJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Avoid decoding multi-MB JSON synchronously on @MainActor just to check continuationPageCount.
                let hasExtraPages = paginatedJSON.contains("\"continuationPageCount\":")
                    && !paginatedJSON.contains("\"continuationPageCount\":0")
                let hadNoContinuationToken = paginatedJSON.contains("\"hasInitialContinuationToken\":false")
                if hasExtraPages || hadNoContinuationToken || maxScrollPages == 0 {
                    return paginatedJSON
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            // Fall through to DOM scroll fallback when InnerTube pagination is unavailable.
        }

        // Fallback path: scroll the DOM in case InnerTube continuation headers changed.
        if maxScrollPages > 0 {
            let domScrollCap = min(maxScrollPages, 6)
            var lastLinkCount = 0
            var stagnantPasses = 0
            for _ in 0..<domScrollCap {
                if isCancelled || isTimedOut || Task.isCancelled { break }
                let countStr = (try? await evaluateJavaScriptString(Self.scrollStepScript)) ?? "0"
                let currentCount = Int(countStr) ?? 0
                if currentCount > lastLinkCount {
                    lastLinkCount = currentCount
                    stagnantPasses = 0
                } else {
                    stagnantPasses += 1
                    if stagnantPasses >= 2 {
                        break
                    }
                }
                try? await Task.sleep(nanoseconds: 750_000_000)
            }
        }

        do {
            if let combinedJSON = try await evaluateJavaScriptString(Self.combinedInitialAndDOMHistoryScript),
               !combinedJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return combinedJSON
            }
            if let initialDataJSON = try await evaluateJavaScriptString(Self.initialDataScript),
               !initialDataJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return initialDataJSON
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            // Fall through to full HTML extraction when direct ytInitialData evaluation fails.
        }

        if let html = try await evaluateJavaScriptString(Self.documentHTMLScript),
           !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return html
        }

        throw DomainError.decodingError(
            "Offscreen WKWebView returned empty payload for \(url.absoluteString)."
        )
    }

    func cancel() {
        isCancelled = true
        failPendingContinuations(with: CancellationError())
        cleanup()
    }

    // MARK: - Internal Helpers

    private func startTimeoutTimer() {
        let timeout = timeoutSeconds
        timeoutTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            self?.handleTimeout()
        }
    }

    private func handleTimeout() {
        isTimedOut = true
        let error = DomainError.networkError(
            "Timed out loading YouTube watch history after \(String(format: "%.1f", timeoutSeconds))s."
        )
        failPendingContinuations(with: error)
        cleanup()
    }

    private var isCleanedUp: Bool = false

    private func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        timeoutTask?.cancel()
        timeoutTask = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllUserScripts()
    }

    private func waitForNavigation(to url: URL) async throws {
        if isCancelled {
            throw CancellationError()
        }
        if isTimedOut {
            throw DomainError.networkError("Timed out loading YouTube watch history.")
        }

        let request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalCacheData,
            timeoutInterval: timeoutSeconds
        )

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            self.navigationContinuation = continuation
            self.webView.load(request)
        }
    }

    private func evaluateJavaScriptString(_ script: String) async throws -> String? {
        if isCancelled {
            throw CancellationError()
        }
        if isTimedOut {
            throw DomainError.networkError("Timed out evaluating YouTube watch history script.")
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, any Error>) in
            self.evaluationContinuation = continuation
            self.webView.evaluateJavaScript(script) { [weak self] result, error in
                guard let self else { return }
                if let error {
                    self.resolveEvaluation(.failure(error))
                } else if let string = result as? String {
                    self.resolveEvaluation(.success(string))
                } else {
                    self.resolveEvaluation(.success(nil))
                }
            }
        }
    }

    private func callAsyncJavaScriptString(
        _ functionBody: String,
        arguments: [String: Any]
    ) async throws -> String? {
        if isCancelled {
            throw CancellationError()
        }
        if isTimedOut {
            throw DomainError.networkError("Timed out evaluating YouTube watch history pagination script.")
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String?, any Error>) in
            self.evaluationContinuation = continuation
            self.webView.callAsyncJavaScript(
                functionBody,
                arguments: arguments,
                in: nil,
                in: .page
            ) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let value):
                    self.resolveEvaluation(.success(value as? String))
                case .failure(let error):
                    self.resolveEvaluation(.failure(error))
                }
            }
        }
    }

    private func resolveNavigation(_ result: Result<Void, any Error>) {
        guard let continuation = navigationContinuation else { return }
        navigationContinuation = nil
        continuation.resume(with: result)
    }

    private func resolveEvaluation(_ result: Result<String?, any Error>) {
        guard let continuation = evaluationContinuation else { return }
        evaluationContinuation = nil
        continuation.resume(with: result)
    }

    private func failPendingContinuations(with error: any Error) {
        resolveNavigation(.failure(error))
        resolveEvaluation(.failure(error))
    }

    // MARK: - WKNavigationDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let targetURL = navigationAction.request.url

        if isMainFrame {
            if HistoryPageURLPolicy.isGoogleAccountsURL(targetURL) {
                decisionHandler(.cancel)
                resolveNavigation(.failure(DomainError.authenticationRequired))
                return
            }
            guard HistoryPageURLPolicy.isAllowedYouTubeURL(targetURL) else {
                decisionHandler(.cancel)
                resolveNavigation(
                    .failure(
                        DomainError.networkError(
                            "Blocked untrusted watch history navigation to \(targetURL?.absoluteString ?? "unknown")."
                        )
                    )
                )
                return
            }
            decisionHandler(.allow)
            return
        }

        // Subframes: allow only HTTPS or about:blank.
        let scheme = targetURL?.scheme?.lowercased()
        if scheme == "https" || targetURL?.absoluteString == "about:blank" {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        resolveNavigation(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled, !isCancelled, !isTimedOut {
            return
        }
        resolveNavigation(.failure(DomainError.networkError("History page load failed: \(error.localizedDescription)")))
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorCancelled, !isCancelled, !isTimedOut {
            return
        }
        resolveNavigation(
            .failure(DomainError.networkError("History page provisional load failed: \(error.localizedDescription)"))
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failPendingContinuations(
            with: DomainError.networkError("WebKit content process terminated while loading YouTube watch history.")
        )
    }
}
