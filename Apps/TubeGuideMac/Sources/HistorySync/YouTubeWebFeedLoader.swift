import Foundation
import TubeGuideDomain
import WebKit

// MARK: - Multi-Feed Payload & Request Contracts

/// A topic-chip-filtered Home feed response paired with its chip title (e.g., `"New to you"`).
public struct HomeTopicChipPayload: Sendable, Equatable {
    public var chipTitle: String
    public var json: String

    public init(chipTitle: String, json: String) {
        self.chipTitle = chipTitle
        self.json = json
    }
}

/// Zero-quota YouTube web search or hashtag query associated with a specific TubeGuide theme channel.
public struct TagFeedQuery: Sendable, Codable, Equatable, Hashable {
    public var themeId: String
    public var tag: String
    /// Optional YouTube search filter `params` (`sp`) such as video-only + medium/long duration.
    public var searchParams: String?

    public init(themeId: String, tag: String, searchParams: String? = nil) {
        self.themeId = themeId
        self.tag = tag
        self.searchParams = searchParams
    }
}

/// Raw JSON payload returned for a per-channel tag search or hashtag browse.
public struct TagFeedPayload: Sendable, Equatable {
    public var themeId: String
    public var tag: String
    public var json: String

    public init(themeId: String, tag: String, json: String) {
        self.themeId = themeId
        self.tag = tag
        self.json = json
    }
}

/// Complete multi-feed snapshot retrieved from a single authenticated YouTube WebKit session.
public struct YouTubeWebFeedPayload: Sendable, Equatable {
    public var homePages: [String]
    public var homeChipPages: [HomeTopicChipPayload]
    public var subscriptionsPages: [String]
    public var watchLaterPages: [String]
    public var likedVideosPages: [String]
    public var tagFeedPages: [TagFeedPayload]
    public var didFetchWatchLater: Bool

    public init(
        homePages: [String] = [],
        homeChipPages: [HomeTopicChipPayload] = [],
        subscriptionsPages: [String] = [],
        watchLaterPages: [String] = [],
        likedVideosPages: [String] = [],
        tagFeedPages: [TagFeedPayload] = [],
        didFetchWatchLater: Bool = false
    ) {
        self.homePages = homePages
        self.homeChipPages = homeChipPages
        self.subscriptionsPages = subscriptionsPages
        self.watchLaterPages = watchLaterPages
        self.likedVideosPages = likedVideosPages
        self.tagFeedPages = tagFeedPages
        self.didFetchWatchLater = didFetchWatchLater
    }
}

/// Configuration controlling which YouTube web feeds, topic chips, and per-channel tags are loaded.
public struct YouTubeWebFeedRequest: Sendable, Equatable {
    public var includeHomeFeed: Bool
    public var includeSubscriptionsFeed: Bool
    public var includeWatchLater: Bool
    public var includeLikedVideos: Bool
    public var maxHomeContinuationPages: Int
    public var maxHomeTopicChips: Int
    public var maxSubscriptionPages: Int
    public var maxWatchLaterPages: Int
    /// Active theme names & topic tags used to prioritize matching Home topic chips.
    public var preferredTopicKeywords: [String]
    /// Per-channel zero-quota tag search queries evaluated via same-origin `/youtubei/v1/search`.
    public var tagQueries: [TagFeedQuery]
    /// Optional ISO-639-1 preferred language code (e.g. `"en"`) passed as `context.client.hl` on tag searches.
    public var preferredLanguageCode: String?

    public init(
        includeHomeFeed: Bool = true,
        includeSubscriptionsFeed: Bool = true,
        includeWatchLater: Bool = true,
        includeLikedVideos: Bool = true,
        maxHomeContinuationPages: Int = 3,
        maxHomeTopicChips: Int = 6,
        maxSubscriptionPages: Int = 3,
        maxWatchLaterPages: Int = 2,
        preferredTopicKeywords: [String] = [],
        tagQueries: [TagFeedQuery] = [],
        preferredLanguageCode: String? = nil
    ) {
        self.includeHomeFeed = includeHomeFeed
        self.includeSubscriptionsFeed = includeSubscriptionsFeed
        self.includeWatchLater = includeWatchLater
        self.includeLikedVideos = includeLikedVideos
        self.maxHomeContinuationPages = max(0, maxHomeContinuationPages)
        self.maxHomeTopicChips = max(0, maxHomeTopicChips)
        self.maxSubscriptionPages = max(0, maxSubscriptionPages)
        self.maxWatchLaterPages = max(0, maxWatchLaterPages)
        self.preferredTopicKeywords = preferredTopicKeywords
        self.tagQueries = tagQueries
        self.preferredLanguageCode = preferredLanguageCode
    }
}

/// Abstraction for loading authenticated YouTube personalized web feeds (Home, Subscriptions, Watch Later, Liked).
public protocol YouTubeWebFeedLoading: Sendable {
    func loadFeeds(request: YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload
}

/// Deterministic offline `YouTubeWebFeedLoading` implementation for unit tests and previews.
public struct StaticYouTubeWebFeedLoader: YouTubeWebFeedLoading, Sendable {
    private let provider: @Sendable (YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload

    public init(payload: YouTubeWebFeedPayload) {
        self.provider = { _ in payload }
    }

    public init(error: any Error) {
        self.provider = { _ in throw error }
    }

    public init(provider: @escaping @Sendable (YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload) {
        self.provider = provider
    }

    public func loadFeeds(request: YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload {
        try await provider(request)
    }
}

// MARK: - Offscreen WKWebView Multi-Feed Loader

/// Loads `https://www.youtube.com/` inside a single offscreen `WKWebView` sharing
/// `WKWebsiteDataStore.default()`, then invokes same-origin `/youtubei/v1/browse` requests
/// signed with `SAPISIDHASH` to gather:
/// - Personalized Home feed (`FEwhat_to_watch`) + continuation pages + top topic chips
/// - Subscriptions video feed (`FEsubscriptions`)
/// - Watch Later playlist (`VLWL`)
/// - Liked Videos (`VLLL`) as a positive taste signal
/// All at **0 YouTube Data API search quota**.
public struct OffscreenWKWebViewFeedLoader: YouTubeWebFeedLoading, Sendable {
    public static let defaultHomeURL: URL = {
        guard let url = URL(string: "https://www.youtube.com/") else {
            preconditionFailure("Invalid static YouTube home URL.")
        }
        return url
    }()

    public static let defaultTimeoutSeconds: TimeInterval = 50.0

    public let homeURL: URL
    public let timeoutSeconds: TimeInterval
    private let dataStoreProvider: @MainActor @Sendable () -> WKWebsiteDataStore

    public init(
        homeURL: URL = OffscreenWKWebViewFeedLoader.defaultHomeURL,
        timeoutSeconds: TimeInterval = OffscreenWKWebViewFeedLoader.defaultTimeoutSeconds,
        dataStoreProvider: @escaping @MainActor @Sendable () -> WKWebsiteDataStore = { @MainActor in
            WKWebsiteDataStore.default()
        }
    ) {
        self.homeURL = homeURL
        self.timeoutSeconds = max(1.0, timeoutSeconds)
        self.dataStoreProvider = dataStoreProvider
    }

    public func loadFeeds(request: YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload {
        try Task.checkCancellation()
        let session = await MainActor.run {
            OffscreenFeedWebViewSession(
                dataStore: dataStoreProvider(),
                timeoutSeconds: timeoutSeconds
            )
        }
        return try await withTaskCancellationHandler {
            try await session.loadFeeds(url: homeURL, request: request)
        } onCancel: {
            Task { @MainActor in
                session.cancel()
            }
        }
    }
}

// MARK: - Feed Loader JavaScript

internal enum YouTubeFeedScripts: Sendable {
    /// Async JS function body executed via `WKWebView.callAsyncJavaScript` on `https://www.youtube.com/`.
    /// Returns a JSON string with keys:
    /// `{ homePages: [string], homeChipPages: [{chipTitle, json}], subscriptionsPages: [string], watchLaterPages: [string], likedVideosPages: [string], didFetchWatchLater: bool }`
    static let fetchMultiFeedScriptBody = """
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

        const getCookie = (name) => {
            const parts = (document.cookie || '').split(';');
            for (const part of parts) {
                const idx = part.indexOf('=');
                if (idx < 0) continue;
                const k = part.slice(0, idx).trim();
                if (k === name) return part.slice(idx + 1).trim();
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
                const directTok = ep && ep.continuationCommand && ep.continuationCommand.token;
                if (typeof directTok === 'string' && directTok.length > 0) return directTok;
                const cmds = ep && ep.commandExecutorCommand && Array.isArray(ep.commandExecutorCommand.commands)
                    ? ep.commandExecutorCommand.commands
                    : null;
                if (cmds) {
                    for (const cmd of cmds) {
                        const cmdTok = cmd && cmd.continuationCommand && cmd.continuationCommand.token;
                        if (typeof cmdTok === 'string' && cmdTok.length > 0) return cmdTok;
                    }
                }
            }
            for (const key of Object.keys(node)) {
                if (key === 'topbar' || key === 'header' || key === 'responseContext' || key === 'trackingParams'
                    || key === 'richShelfRenderer' || key === 'reloadContinuationData') {
                    continue;
                }
                const tok = findContinuationToken(node[key]);
                if (tok) return tok;
            }
            return null;
        };

        const extractTopicChips = (root) => {
            const chips = [];
            const seen = new Set();
            const skipped = new Set(['all', 'live', 'shorts', 'posts', 'watched']);
            const walk = (node) => {
                if (!node || typeof node !== 'object') return;
                if (Array.isArray(node)) {
                    for (const item of node) walk(item);
                    return;
                }
                if (node.chipCloudChipRenderer) {
                    const r = node.chipCloudChipRenderer;
                    let title = '';
                    if (r.text && typeof r.text.simpleText === 'string') title = r.text.simpleText;
                    else if (r.text && Array.isArray(r.text.runs)) title = r.text.runs.map((x) => x.text || '').join('');
                    title = title.trim();
                    const tok = r.navigationEndpoint && r.navigationEndpoint.continuationCommand && r.navigationEndpoint.continuationCommand.token;
                    if (title && tok && !skipped.has(title.toLowerCase()) && !seen.has(title.toLowerCase())) {
                        seen.add(title.toLowerCase());
                        chips.push({ title, token: tok });
                    }
                    return;
                }
                for (const key of Object.keys(node)) {
                    if (key === 'topbar' || key === 'responseContext' || key === 'trackingParams') continue;
                    walk(node[key]);
                }
            };
            walk(root);
            return chips;
        };

        const result = {
            homePages: [],
            homeChipPages: [],
            subscriptionsPages: [],
            watchLaterPages: [],
            likedVideosPages: [],
            tagFeedPages: [],
            didFetchWatchLater: false,
            authRequired: false
        };

        const ytcfg = window.ytcfg;
        const apiKey = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_API_KEY') : null;
        const context = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT') : null;
        const authUser = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('SESSION_INDEX') : null) ?? '0';
        const visitorData = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('VISITOR_DATA') : null;
        const pageId = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('DELEGATED_SESSION_ID') : null;
        const loggedInFlag = ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('LOGGED_IN') : null;
        const clientName = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CONTEXT_CLIENT_NAME') : null) ?? 1;
        const clientVersion = (ytcfg && typeof ytcfg.get === 'function' ? ytcfg.get('INNERTUBE_CLIENT_VERSION') : null)
            || (context && context.client && context.client.clientVersion)
            || '';
        const authHeader = await buildAuthHeader();

        const wantsAuthenticatedFeeds = Boolean(includeHomeFeed || includeSubscriptionsFeed || includeWatchLater || includeLikedVideos);
        if (wantsAuthenticatedFeeds && (!authHeader || loggedInFlag === false)) {
            result.authRequired = true;
            return JSON.stringify(result);
        }

        const innerTubePost = async (endpointPath, bodyObj) => {
            if (!apiKey || !context) return null;
            const origin = window.location.origin;
            const controller = new AbortController();
            const timer = setTimeout(() => controller.abort(), 7000);
            try {
                const headers = {
                    'Content-Type': 'application/json',
                    'X-Origin': origin,
                    'X-Goog-AuthUser': String(authUser),
                    'X-Youtube-Client-Name': String(clientName)
                };
                if (authHeader) headers['Authorization'] = authHeader;
                if (clientVersion) headers['X-Youtube-Client-Version'] = String(clientVersion);
                if (visitorData) headers['X-Goog-Visitor-Id'] = String(visitorData);
                if (pageId) headers['X-Goog-PageId'] = String(pageId);

                // Keep hl='en' so YouTubeFeedInitialDataParser reliably parses view counts, dates, and badges.
                const normalizedClient = Object.assign({}, context.client || {}, { hl: 'en' });
                const normalizedContext = Object.assign({}, context, { client: normalizedClient });

                const resp = await fetch(`/youtubei/v1/${endpointPath}?key=${encodeURIComponent(apiKey)}`, {
                    method: 'POST',
                    credentials: 'include',
                    headers,
                    body: JSON.stringify(Object.assign({ context: normalizedContext }, bodyObj)),
                    signal: controller.signal
                });
                clearTimeout(timer);
                if (!resp.ok) return null;
                return await resp.json();
            } catch (_) {
                clearTimeout(timer);
                return null;
            }
        };

        const browsePost = async (bodyObj) => {
            if (!authHeader) return null;
            return await innerTubePost('browse', bodyObj);
        };

        // Run automated channel-tag searches ANONYMOUSLY (credentials: 'omit', no Authorization / cookies / PageId)
        // so background tag queries NEVER pollute the user's YouTube Search History or Home recommendation algorithm!
        const searchPost = async (queryStr, paramsStr) => {
            if (!apiKey) return null;
            const controller = new AbortController();
            const timer = setTimeout(() => controller.abort(), 7000);
            try {
                const anonContext = {
                    client: {
                        clientName: 'WEB',
                        clientVersion: String(clientVersion || '2.20260101.00.00'),
                        hl: 'en',
                        gl: (context && context.client && context.client.gl) ? String(context.client.gl) : 'US'
                    }
                };
                const payload = { context: anonContext, query: String(queryStr || '') };
                if (paramsStr && typeof paramsStr === 'string' && paramsStr.length > 0) {
                    // Defensively decode %3D if percent-encoded; InnerTube JSON expects raw Base64.
                    payload.params = paramsStr.includes('%') ? decodeURIComponent(paramsStr) : paramsStr;
                }
                const headers = {
                    'Content-Type': 'application/json',
                    'X-Youtube-Client-Name': String(clientName)
                };
                if (clientVersion) headers['X-Youtube-Client-Version'] = String(clientVersion);
                const resp = await fetch(`/youtubei/v1/search?key=${encodeURIComponent(apiKey)}`, {
                    method: 'POST',
                    credentials: 'omit',
                    headers,
                    body: JSON.stringify(payload),
                    signal: controller.signal
                });
                clearTimeout(timer);
                if (!resp.ok) return null;
                return await resp.json();
            } catch (_) {
                clearTimeout(timer);
                return null;
            }
        };

        const trimBrowsePayload = (obj) => {
            if (!obj || typeof obj !== 'object') return null;
            return JSON.stringify({
                contents: obj.contents || null,
                onResponseReceivedActions: obj.onResponseReceivedActions || null,
                onResponseReceivedEndpoints: obj.onResponseReceivedEndpoints || null,
                onResponseReceivedCommands: obj.onResponseReceivedCommands || null
            });
        };

        // 1. Home Feed (FEwhat_to_watch) + continuation pages + top personalized topic chips
        if (includeHomeFeed) {
            let homeSeed = initial;
            if (!homeSeed || !homeSeed.contents) {
                homeSeed = await browsePost({ browseId: 'FEwhat_to_watch' });
            }
            if (homeSeed) {
                const trimmedInitial = trimBrowsePayload(homeSeed);
                if (trimmedInitial) result.homePages.push(trimmedInitial);

                let nextTok = findContinuationToken(homeSeed.contents);
                const seenToks = new Set();
                const homeLimit = typeof maxHomeContinuationPages === 'number' ? Math.max(0, Math.floor(maxHomeContinuationPages)) : 0;
                for (let p = 0; p < homeLimit && nextTok && !seenToks.has(nextTok); p++) {
                    seenToks.add(nextTok);
                    const data = await browsePost({ continuation: nextTok });
                    if (!data) break;
                    const trimmed = trimBrowsePayload(data);
                    if (trimmed) result.homePages.push(trimmed);
                    nextTok = findContinuationToken(data.onResponseReceivedActions || data.contents);
                }

                // Topic Chips: prioritize "New to you" / "Recently uploaded", then chips matching active channel themes/tags
                const chipLimit = typeof maxHomeTopicChips === 'number' ? Math.max(0, Math.floor(maxHomeTopicChips)) : 0;
                if (chipLimit > 0) {
                    const chips = extractTopicChips(homeSeed.contents);
                    const priorityNames = ['new to you', 'recently uploaded'];
                    const prefKeywords = Array.isArray(preferredTopicKeywords)
                        ? preferredTopicKeywords.map((k) => String(k || '').toLowerCase().trim()).filter((k) => k.length >= 2)
                        : [];
                    const chipPriority = (title) => {
                        const lower = title.toLowerCase();
                        if (priorityNames.includes(lower)) return 0;
                        const chipWords = new Set(lower.split(/[^a-z0-9]+/).filter((w) => w.length >= 2));
                        for (const kw of prefKeywords) {
                            if (kw === lower || chipWords.has(kw)) return 1;
                            if (kw.length >= 4 && (lower.includes(kw) || kw.includes(lower))) return 1;
                        }
                        return 2;
                    };
                    chips.sort((a, b) => chipPriority(a.title) - chipPriority(b.title));
                    for (const chip of chips.slice(0, chipLimit)) {
                        const chipData = await browsePost({ continuation: chip.token });
                        if (!chipData) continue;
                        const trimmed = trimBrowsePayload(chipData);
                        if (trimmed) {
                            result.homeChipPages.push({ chipTitle: chip.title, json: trimmed });
                        }
                    }
                }
            }
        }

        // 2. Subscriptions Feed (FEsubscriptions)
        if (includeSubscriptionsFeed) {
            const subLimit = typeof maxSubscriptionPages === 'number' ? Math.max(1, Math.floor(maxSubscriptionPages)) : 1;
            const firstPage = await browsePost({ browseId: 'FEsubscriptions' });
            if (firstPage) {
                const trimmed = trimBrowsePayload(firstPage);
                if (trimmed) result.subscriptionsPages.push(trimmed);
                let nextTok = findContinuationToken(firstPage.contents);
                const seenToks = new Set();
                for (let p = 1; p < subLimit && nextTok && !seenToks.has(nextTok); p++) {
                    seenToks.add(nextTok);
                    const data = await browsePost({ continuation: nextTok });
                    if (!data) break;
                    const pageStr = trimBrowsePayload(data);
                    if (pageStr) result.subscriptionsPages.push(pageStr);
                    nextTok = findContinuationToken(data.onResponseReceivedActions || data.contents);
                }
            }
        }

        // 3. Watch Later Playlist (VLWL) — only mark didFetchWatchLater when a valid playlist shell arrived.
        if (includeWatchLater) {
            const wlLimit = typeof maxWatchLaterPages === 'number' ? Math.max(1, Math.floor(maxWatchLaterPages)) : 1;
            const firstWL = await browsePost({ browseId: 'VLWL' });
            if (firstWL && firstWL.contents) {
                const trimmed = trimBrowsePayload(firstWL);
                if (trimmed && (trimmed.includes('playlistVideoListRenderer') || trimmed.includes('playlistVideoRenderer') || trimmed.includes('messageRenderer'))) {
                    result.didFetchWatchLater = true;
                    result.watchLaterPages.push(trimmed);
                    let nextTok = findContinuationToken(firstWL.contents);
                    const seenToks = new Set();
                    for (let p = 1; p < wlLimit && nextTok && !seenToks.has(nextTok); p++) {
                        seenToks.add(nextTok);
                        const data = await browsePost({ continuation: nextTok });
                        if (!data) break;
                        const pageStr = trimBrowsePayload(data);
                        if (pageStr) result.watchLaterPages.push(pageStr);
                        nextTok = findContinuationToken(data.onResponseReceivedActions || data.contents);
                    }
                }
            }
        }

        // 4. Liked Videos (VLLL) — 1 page for positive creator taste signals
        if (includeLikedVideos) {
            const likedPage = await browsePost({ browseId: 'VLLL' });
            if (likedPage) {
                const trimmed = trimBrowsePayload(likedPage);
                if (trimmed) result.likedVideosPages.push(trimmed);
            }
        }

        // 5. Per-Channel Zero-Quota Topic Tag Search (/youtubei/v1/search)
        if (Array.isArray(tagQueries) && tagQueries.length > 0) {
            const cappedTags = tagQueries.slice(0, 12);
            for (const tq of cappedTags) {
                if (!tq || !tq.themeId || !tq.tag) continue;
                const searchData = await searchPost(tq.tag, tq.searchParams || '');
                if (!searchData) continue;
                const trimmed = trimBrowsePayload(searchData);
                if (trimmed) {
                    result.tagFeedPages.push({
                        themeId: String(tq.themeId),
                        tag: String(tq.tag),
                        json: trimmed
                    });
                }
            }
        }

        return JSON.stringify(result);
        """
}

// MARK: - Offscreen WKWebView Feed Session (@MainActor)

@MainActor
private final class OffscreenFeedWebViewSession: NSObject, WKNavigationDelegate {
    private let webView: WKWebView
    private let timeoutSeconds: TimeInterval
    private var navigationContinuation: CheckedContinuation<Void, any Error>?
    private var evaluationContinuation: CheckedContinuation<String?, any Error>?
    private var timeoutTask: Task<Void, Never>?
    private var isCancelled = false
    private var isTimedOut = false
    private var isCleanedUp = false

    private struct RawScriptBundle: Decodable {
        struct RawChip: Decodable {
            let chipTitle: String
            let json: String
        }
        struct RawTagPage: Decodable {
            let themeId: String
            let tag: String
            let json: String
        }
        let homePages: [String]?
        let homeChipPages: [RawChip]?
        let subscriptionsPages: [String]?
        let watchLaterPages: [String]?
        let likedVideosPages: [String]?
        let tagFeedPages: [RawTagPage]?
        let didFetchWatchLater: Bool?
        let authRequired: Bool?
    }

    init(dataStore: WKWebsiteDataStore, timeoutSeconds: TimeInterval) {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = .all

        self.webView = WKWebView(
            frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            configuration: configuration
        )
        self.timeoutSeconds = timeoutSeconds
        super.init()
        self.webView.navigationDelegate = self
    }

    func loadFeeds(url: URL, request: YouTubeWebFeedRequest) async throws -> YouTubeWebFeedPayload {
        guard HistoryPageURLPolicy.isAllowedYouTubeURL(url) else {
            if HistoryPageURLPolicy.isGoogleAccountsURL(url) {
                throw DomainError.authenticationRequired
            }
            throw DomainError.networkError("Refused to load YouTube feed from untrusted URL: \(url.absoluteString)")
        }

        startTimeoutTimer()
        defer { cleanup() }

        try await waitForNavigation(to: url)

        if HistoryPageURLPolicy.isGoogleAccountsURL(webView.url) {
            throw DomainError.authenticationRequired
        }
        guard HistoryPageURLPolicy.isAllowedYouTubeURL(webView.url) else {
            throw DomainError.networkError("Unexpected YouTube feed origin: \(webView.url?.absoluteString ?? "nil")")
        }

        let serializedTagQueries: [[String: String]] = request.tagQueries.map { item in
            var dict: [String: String] = [
                "themeId": item.themeId,
                "tag": item.tag
            ]
            if let sp = item.searchParams, !sp.isEmpty {
                dict["searchParams"] = sp
            }
            return dict
        }

        let arguments: [String: Any] = [
            "includeHomeFeed": request.includeHomeFeed,
            "includeSubscriptionsFeed": request.includeSubscriptionsFeed,
            "includeWatchLater": request.includeWatchLater,
            "includeLikedVideos": request.includeLikedVideos,
            "maxHomeContinuationPages": request.maxHomeContinuationPages,
            "maxHomeTopicChips": request.maxHomeTopicChips,
            "maxSubscriptionPages": request.maxSubscriptionPages,
            "maxWatchLaterPages": request.maxWatchLaterPages,
            "preferredTopicKeywords": request.preferredTopicKeywords,
            "tagQueries": serializedTagQueries,
            "preferredLanguageCode": request.preferredLanguageCode ?? ""
        ]

        guard let rawJSON = try await callAsyncJavaScriptString(
            YouTubeFeedScripts.fetchMultiFeedScriptBody,
            arguments: arguments
        ), !rawJSON.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainError.decodingError("Offscreen WKWebView returned empty feed payload.")
        }

        // Decode large JSON bundle off @MainActor inside an autoreleasepool to avoid UI stalls and RAM spikes.
        let decoded: RawScriptBundle
        do {
            decoded = try await Task.detached(priority: .userInitiated) {
                try autoreleasepool {
                    try JSONDecoder().decode(RawScriptBundle.self, from: Data(rawJSON.utf8))
                }
            }.value
        } catch {
            throw DomainError.decodingError("Failed to decode YouTube feed bundle: \(error.localizedDescription)")
        }

        if decoded.authRequired == true {
            throw DomainError.authenticationRequired
        }

        return YouTubeWebFeedPayload(
            homePages: decoded.homePages ?? [],
            homeChipPages: (decoded.homeChipPages ?? []).map {
                HomeTopicChipPayload(chipTitle: $0.chipTitle, json: $0.json)
            },
            subscriptionsPages: decoded.subscriptionsPages ?? [],
            watchLaterPages: decoded.watchLaterPages ?? [],
            likedVideosPages: decoded.likedVideosPages ?? [],
            tagFeedPages: (decoded.tagFeedPages ?? []).map {
                TagFeedPayload(themeId: $0.themeId, tag: $0.tag, json: $0.json)
            },
            didFetchWatchLater: decoded.didFetchWatchLater ?? false
        )
    }

    func cancel() {
        isCancelled = true
        failPendingContinuations(with: CancellationError())
        cleanup()
    }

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
            "Timed out loading YouTube feeds after \(String(format: "%.1f", timeoutSeconds))s."
        )
        failPendingContinuations(with: error)
        cleanup()
    }

    private func cleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true
        timeoutTask?.cancel()
        timeoutTask = nil
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeAllUserScripts()
        // Unload active document immediately so timed-out/cancelled JS fetch loops terminate.
        webView.loadHTMLString("", baseURL: nil)
    }

    private func waitForNavigation(to url: URL) async throws {
        if isCancelled { throw CancellationError() }
        if isTimedOut { throw DomainError.networkError("Timed out loading YouTube feed page.") }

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

    private func callAsyncJavaScriptString(
        _ functionBody: String,
        arguments: [String: Any]
    ) async throws -> String? {
        if isCancelled { throw CancellationError() }
        if isTimedOut { throw DomainError.networkError("Timed out evaluating YouTube feed script.") }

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
                            "Blocked untrusted YouTube feed navigation to \(targetURL?.absoluteString ?? "unknown")."
                        )
                    )
                )
                return
            }
            decisionHandler(.allow)
            return
        }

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
        resolveNavigation(.failure(DomainError.networkError("YouTube feed load failed: \(error.localizedDescription)")))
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
            .failure(DomainError.networkError("YouTube feed provisional load failed: \(error.localizedDescription)"))
        )
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failPendingContinuations(
            with: DomainError.networkError("WebKit content process terminated while loading YouTube feeds.")
        )
    }
}
