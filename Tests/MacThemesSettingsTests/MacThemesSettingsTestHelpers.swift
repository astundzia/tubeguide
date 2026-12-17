import Foundation
import TubeGuideDomain
import TubeGuideMacHistorySync

/// Lightweight deterministic `EPGScheduling` stub for `MacThemesSettingsTests`.
actor MockEPGScheduler: EPGScheduling {
    private(set) var rebuildAllCount = 0
    private(set) var rebuiltThemeIds: [String] = []

    func ensureRollingSchedule(now: Int) async throws {}

    func rebuildSchedule(now: Int) async throws {
        rebuildAllCount += 1
    }

    func rebuildSchedule(forTheme themeId: String, now: Int) async throws {
        rebuiltThemeIds.append(themeId)
    }

    func skipCurrentVideo(themeId: String, videoId: String, watchedSec: Int, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .skipVideo, message: "Skipped", themeId: themeId, videoId: videoId, createdAt: now, expiresAt: now + 6)
    }

    func dismissVideo(themeId: String, videoId: String, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .dismissVideo, message: "Dismissed", themeId: themeId, videoId: videoId, createdAt: now, expiresAt: now + 6)
    }

    func hideCreatorFromTheme(themeId: String, channelId: String, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .hideCreatorFromTheme, message: "Hidden", themeId: themeId, channelId: channelId, videoId: currentVideoId, createdAt: now, expiresAt: now + 6)
    }

    func blockChannelGlobally(channelId: String, activeThemeId: String?, currentVideoId: String?, now: Int) async throws -> CurationUndoAction {
        CurationUndoAction(kind: .blockChannelGlobally, message: "Blocked", themeId: activeThemeId, channelId: channelId, videoId: currentVideoId, createdAt: now, expiresAt: now + 6)
    }

    func undoCurationAction(_ action: CurationUndoAction, now: Int) async throws {}

    func replaceUnplayableVideo(themeId: String, videoId: String, now: Int) async throws -> EPGSlot? {
        nil
    }
}

/// Offline `HistoryPageLoading` stub for constructing `BackgroundHistorySyncService` in tests.
struct StubHistoryPageLoader: HistoryPageLoading {
    func loadHistoryPageHTML() async throws -> String {
        "<html><body>var ytInitialData = {};</body></html>"
    }
}
