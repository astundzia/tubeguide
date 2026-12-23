import Foundation
import Observation
import TubeGuideDomain

/// Shared main-actor ViewModel powering the 5-tab Settings window (Section 7.4):
/// curation sliders, SponsorBlock rules, blocked & theme-muted channel restoration,
/// daily API quota telemetry, iCloud sync, Google Takeout import, and database backups.
@MainActor
@Observable
public final class SettingsViewModel {
    // MARK: - Observable State

    public var settings: CurationSettings = CurationSettings()
    public var selectedTab: SettingsTab = .general
    public var blockedChannels: [Channel] = []
    public var themeExclusions: [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)] = []
    public var showLessChannels: [(channelId: String, channelTitle: String, handle: String?, level: Int)] = []
    public var quotaStatus: DailyQuotaStatus
    public var cachedVideoCount: Int = 0
    public var cachedChannelCount: Int = 0
    public var cloudSyncStatus: CloudSyncStatus = CloudSyncStatus()
    public var lastTakeoutSummary: TakeoutImportSummary?
    private var activeBusyCount: Int = 0
    public var isBusy: Bool { activeBusyCount > 0 }
    public var statusMessage: String?
    public var errorMessage: String?
    public var hasPendingRebuildChanges: Bool = false

    // MARK: - Dependencies & Internal State

    @ObservationIgnored private let store: any DatabaseStore
    @ObservationIgnored private let scheduler: any EPGScheduling
    @ObservationIgnored private let cloudSync: (any CloudSyncing)?
    @ObservationIgnored private let takeoutImporter: (any HistoryImporting)?
    @ObservationIgnored private let clock: any ClockProviding
    @ObservationIgnored private var appliedCurationBaseline: CurationSettings?
    @ObservationIgnored private var hasNonSettingsPendingRebuildChanges: Bool = false
    @ObservationIgnored private var localSettingsEditGeneration: UInt64 = 0
    @ObservationIgnored private var saveTailTask: Task<Void, Never>?
    @ObservationIgnored private var saveTailToken: UUID?
    @ObservationIgnored public var onDidSaveSettings: (@MainActor () async -> Void)?
    @ObservationIgnored public var onBeforeScheduleRebuild: (@MainActor (Int) async -> Void)?
    @ObservationIgnored public var onDidApplyToLiveGuide: (@MainActor () async -> Void)?

    public init(
        store: any DatabaseStore,
        scheduler: any EPGScheduling,
        cloudSync: (any CloudSyncing)? = nil,
        takeoutImporter: (any HistoryImporting)? = nil,
        clock: any ClockProviding = SystemClock()
    ) {
        self.store = store
        self.scheduler = scheduler
        self.cloudSync = cloudSync
        self.takeoutImporter = takeoutImporter
        self.clock = clock
        self.quotaStatus = DailyQuotaStatus(dateKey: Self.utcDateKey(from: clock.nowDate))
    }

    // MARK: - Loading & Persistence

    public func load(preserveFeedback: Bool = false) async {
        beginBusy()
        if !preserveFeedback {
            errorMessage = nil
        }
        defer { endBusy() }

        let editGenerationAtStart = localSettingsEditGeneration

        do {
            let loadedSettings = try await store.fetchCurationSettings()
            if appliedCurationBaseline == nil {
                appliedCurationBaseline = loadedSettings
            }
            if localSettingsEditGeneration == editGenerationAtStart && saveTailTask == nil {
                self.settings = loadedSettings
            }
            recomputePendingRebuildChanges()

            let allChannels = try await store.fetchAllChannels()
            self.blockedChannels = try await store.fetchBlockedChannels()
            self.themeExclusions = try await loadFormattedThemeExclusions(allChannels: allChannels)
            self.showLessChannels = Self.formatShowLessChannels(
                levelsByChannelId: loadedSettings.channelShowLessLevels,
                allChannels: allChannels
            )
            self.cachedChannelCount = allChannels.count
            self.cachedVideoCount = try await store.countVideos()
            self.quotaStatus = try await store.fetchQuotaStatus(
                dateKey: Self.utcDateKey(from: clock.nowDate)
            )

            if let cloudSync {
                self.cloudSyncStatus = await cloudSync.syncStatus()
            } else {
                self.cloudSyncStatus = CloudSyncStatus(
                    isEnabled: self.settings.cloudKitSyncEnabled,
                    accountAvailable: false
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func markScheduleRebuilt() {
        appliedCurationBaseline = settings
        hasNonSettingsPendingRebuildChanges = false
        hasPendingRebuildChanges = false
    }

    /// Synchronizes externally mutated `CurationSettings` (e.g., keyboard shortcut or Remote API
    /// toggles of audio normalization, speech enhancement, or watch-history recording) into the
    /// Settings view model without letting an older in-flight `saveSettings()` overwrite them.
    public func applyExternalSettingsSync(_ updated: CurationSettings) {
        localSettingsEditGeneration &+= 1
        settings = updated
        recomputePendingRebuildChanges()
    }

    public func saveSettings() async {
        localSettingsEditGeneration &+= 1
        let editGeneration = localSettingsEditGeneration
        let snapshot = settings
        let timestamp = clock.nowUnix
        errorMessage = nil

        let previous = saveTailTask
        let token = UUID()
        saveTailToken = token

        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return }
            // Coalesce rapid slider drags: skip superseded writes before touching SQLite or reloading Live Guide.
            guard self.localSettingsEditGeneration == editGeneration else { return }
            do {
                let merged = try await self.store.updateCurationSettings(now: timestamp) { persisted in
                    var next = snapshot
                    next.perThemeAudioOverrides = persisted.perThemeAudioOverrides
                    next.channelShowLessLevels = persisted.channelShowLessLevels
                    return next
                }
                if self.localSettingsEditGeneration == editGeneration {
                    self.settings = merged
                }
                if merged.channelShowLessLevels != snapshot.channelShowLessLevels {
                    let allChannels = (try? await self.store.fetchAllChannels()) ?? []
                    self.showLessChannels = Self.formatShowLessChannels(
                        levelsByChannelId: merged.channelShowLessLevels,
                        allChannels: allChannels
                    )
                }
                self.recomputePendingRebuildChanges()
                self.statusMessage = "Settings saved."
                await self.onDidSaveSettings?()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
        saveTailTask = task
        await task.value
        if saveTailToken == token {
            saveTailTask = nil
            saveTailToken = nil
        }
    }

    public func saveAndApplyToLiveGuide() async {
        beginBusy()
        errorMessage = nil
        statusMessage = nil
        defer { endBusy() }

        let previous = saveTailTask
        let token = UUID()
        saveTailToken = token

        // Chain directly onto `saveTailTask` so concurrent edits in Settings cannot interleave
        // or be overwritten by a stale pre-await snapshot.
        let task = Task { @MainActor [weak self] in
            _ = await previous?.value
            guard let self else { return }

            let editGeneration = self.localSettingsEditGeneration
            let snapshot = self.settings

            do {
                let now = self.clock.nowUnix
                let merged = try await self.store.updateCurationSettings(now: now) { persisted in
                    var next = snapshot
                    next.perThemeAudioOverrides = persisted.perThemeAudioOverrides
                    next.channelShowLessLevels = persisted.channelShowLessLevels
                    return next
                }
                await self.onBeforeScheduleRebuild?(now)
                try await self.scheduler.rebuildSchedule(now: now)
                if self.localSettingsEditGeneration == editGeneration {
                    self.settings = merged
                }
                if merged.channelShowLessLevels != snapshot.channelShowLessLevels {
                    let allChannels = (try? await self.store.fetchAllChannels()) ?? []
                    self.showLessChannels = Self.formatShowLessChannels(
                        levelsByChannelId: merged.channelShowLessLevels,
                        allChannels: allChannels
                    )
                }
                self.appliedCurationBaseline = merged
                self.hasNonSettingsPendingRebuildChanges = false
                self.recomputePendingRebuildChanges()
                self.statusMessage = "Settings saved and Live Guide rebuilt."
                await self.onDidApplyToLiveGuide?()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
        saveTailTask = task
        await task.value
        if saveTailToken == token {
            saveTailTask = nil
            saveTailToken = nil
        }
    }

    // MARK: - Blocked & Muted Channels Management

    public func unblockChannel(_ channelId: String) async {
        beginBusy()
        errorMessage = nil
        defer { endBusy() }

        do {
            try await store.setChannelBlocked(channelId: channelId, isBlocked: false)
            blockedChannels = try await store.fetchBlockedChannels()
            hasNonSettingsPendingRebuildChanges = true
            hasPendingRebuildChanges = true
            statusMessage = "Channel unblocked."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func unmuteChannel(_ channelId: String, fromTheme themeId: String) async {
        beginBusy()
        errorMessage = nil
        defer { endBusy() }

        do {
            try await store.removeExcludedChannel(channelId, fromTheme: themeId)
            themeExclusions = try await loadFormattedThemeExclusions()
            hasNonSettingsPendingRebuildChanges = true
            hasPendingRebuildChanges = true
            statusMessage = "Channel restored to theme."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resetShowLessChannel(_ channelId: String) async {
        beginBusy()
        errorMessage = nil
        defer { endBusy() }

        do {
            let now = clock.nowUnix
            let updated = try await store.updateCurationSettings(now: now) { current in
                var next = current
                next.channelShowLessLevels.removeValue(forKey: channelId)
                return next
            }
            settings.channelShowLessLevels = updated.channelShowLessLevels
            let allChannels = try await store.fetchAllChannels()
            showLessChannels = Self.formatShowLessChannels(
                levelsByChannelId: updated.channelShowLessLevels,
                allChannels: allChannels
            )
            hasNonSettingsPendingRebuildChanges = true
            hasPendingRebuildChanges = true
            statusMessage = "Channel frequency reset to normal."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func formatShowLessChannels(
        levelsByChannelId: [String: Int],
        allChannels: [Channel]
    ) -> [(channelId: String, channelTitle: String, handle: String?, level: Int)] {
        guard !levelsByChannelId.isEmpty else { return [] }
        let channelsById = Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0) })
        return levelsByChannelId
            .compactMap { channelId, rawLevel -> (channelId: String, channelTitle: String, handle: String?, level: Int)? in
                let level = min(ConfigConstants.showLessMaxLevel, max(0, rawLevel))
                guard level > 0 else { return nil }
                let ch = channelsById[channelId]
                return (
                    channelId: channelId,
                    channelTitle: ch?.title ?? channelId,
                    handle: ch?.handle,
                    level: level
                )
            }
            .sorted { lhs, rhs in
                if lhs.level != rhs.level { return lhs.level > rhs.level }
                let cmp = lhs.channelTitle.localizedCaseInsensitiveCompare(rhs.channelTitle)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.channelId < rhs.channelId
            }
    }

    // MARK: - Cloud Sync, Takeout Import & Database Backup

    public func triggerCloudSync() async {
        guard let cloudSync else {
            errorMessage = "iCloud Sync is not configured."
            return
        }

        beginBusy()
        errorMessage = nil
        statusMessage = nil
        defer { endBusy() }

        do {
            let status = try await cloudSync.syncNow()
            cloudSyncStatus = status
            if let lastError = status.lastError, !lastError.isEmpty {
                errorMessage = lastError
            } else {
                statusMessage = "iCloud sync completed."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func importTakeout(from url: URL) async {
        guard let takeoutImporter else {
            errorMessage = "Google Takeout importer is not configured."
            return
        }

        beginBusy()
        errorMessage = nil
        statusMessage = nil
        defer { endBusy() }

        do {
            let summary = try await takeoutImporter.importTakeoutJSON(from: url)
            lastTakeoutSummary = summary
            if summary.importedCount > 0 {
                hasNonSettingsPendingRebuildChanges = true
                hasPendingRebuildChanges = true
            }
            statusMessage = "Imported \(summary.importedCount) watched videos (\(summary.skippedDuplicates) duplicates skipped)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func backupDatabase(to url: URL) async {
        beginBusy()
        errorMessage = nil
        statusMessage = nil
        defer { endBusy() }

        do {
            try await store.backupDatabase(to: url)
            statusMessage = "Database backed up to \(url.lastPathComponent)."
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Internal Helpers

    private func beginBusy() {
        activeBusyCount += 1
    }

    private func endBusy() {
        activeBusyCount = max(0, activeBusyCount - 1)
    }

    private func recomputePendingRebuildChanges() {
        let settingsDifferFromBaseline = appliedCurationBaseline.map {
            Self.requiresScheduleRebuild(from: $0, to: settings)
        } ?? false
        hasPendingRebuildChanges = hasNonSettingsPendingRebuildChanges || settingsDifferFromBaseline
    }

    private func loadFormattedThemeExclusions(
        allChannels preloadedChannels: [Channel]? = nil
    ) async throws -> [(exclusion: ThemeExcludedChannel, channelTitle: String, themeName: String)] {
        let exclusions = try await store.fetchAllThemeExclusions()
        guard !exclusions.isEmpty else { return [] }

        let allChannels: [Channel]
        if let preloadedChannels {
            allChannels = preloadedChannels
        } else {
            allChannels = try await store.fetchAllChannels()
        }
        let channelTitleById = Dictionary(uniqueKeysWithValues: allChannels.map { ($0.channelId, $0.title) })

        let allThemes = try await store.fetchAllThemes()
        let themeNameById = Dictionary(uniqueKeysWithValues: allThemes.map { ($0.themeId, $0.name) })

        return exclusions.map { exclusion in
            (
                exclusion: exclusion,
                channelTitle: channelTitleById[exclusion.channelId] ?? exclusion.channelId,
                themeName: themeNameById[exclusion.themeId] ?? exclusion.themeId
            )
        }
    }

    private static func requiresScheduleRebuild(
        from baseline: CurationSettings,
        to updated: CurationSettings
    ) -> Bool {
        baseline.doNotReplayWatched != updated.doNotReplayWatched
            || baseline.watchedThresholdPct != updated.watchedThresholdPct
            || baseline.viewPriority != updated.viewPriority
            || baseline.preferSubscribedRatio != updated.preferSubscribedRatio
            || baseline.dynamicCreatorVariety != updated.dynamicCreatorVariety
            || baseline.recencyWindow != updated.recencyWindow
            || baseline.sponsorBlockEnabled != updated.sponsorBlockEnabled
            || baseline.sponsorBlockCategoryRules != updated.sponsorBlockCategoryRules
            || abs(baseline.personalizationStrength - updated.personalizationStrength) > 0.001
            || baseline.autoRouteFeedVideosToThemes != updated.autoRouteFeedVideosToThemes
            || baseline.geminiDecisionsEnabled != updated.geminiDecisionsEnabled
            || baseline.geminiDecisionsModel != updated.geminiDecisionsModel
            || baseline.geminiRoutingMode != updated.geminiRoutingMode
            || abs(baseline.geminiMinProbability - updated.geminiMinProbability) > 0.001
            || baseline.geminiQualityFilterEnabled != updated.geminiQualityFilterEnabled
            || baseline.geminiIncludeThumbnails != updated.geminiIncludeThumbnails
            || baseline.preferredVideoLanguage != updated.preferredVideoLanguage
            || baseline.avoidDuplicateStoriesSameDay != updated.avoidDuplicateStoriesSameDay
            || baseline.filterSyntheticAndFakeStories != updated.filterSyntheticAndFakeStories
    }

    /// Formats UTC `YYYY-MM-DD` matching `YouTubeDataAPIClient` quota ledger keys.
    private static func utcDateKey(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = components.year ?? 1970
        let month = components.month ?? 1
        let day = components.day ?? 1
        return String(format: "%04d-%02d-%02d", year, month, day)
    }
}
