import Foundation
import Observation
import TubeGuideDomain

/// Shared main-actor ViewModel for creating, editing, and deleting virtual TV channel Themes,
/// managing channel memberships, keyword include/exclude rules, and per-theme audio overrides.
@MainActor
@Observable
public final class ThemeEditorViewModel {
    // MARK: - Observable State

    public var themes: [Theme] = []
    public var allChannels: [Channel] = []
    public var selectedThemeId: String?
    public var assignedChannelIds: Set<String> = []
    public var keywordRules: [ThemeKeywordRule] = []
    public var channelSearchQuery: String = ""
    public var errorMessage: String?
    public var perThemeAudioOverrides: [String: AudioNormalizationMode] = [:]
    public var inFlightChannelToggleIds: Set<String> = []
    public var isWatchLaterEmpty: Bool = false

    // MARK: - Dependencies

    @ObservationIgnored private let store: any DatabaseStore
    @ObservationIgnored private let scheduler: any EPGScheduling
    @ObservationIgnored private let clock: any ClockProviding
    @ObservationIgnored private var selectionGeneration: UInt64 = 0
    @ObservationIgnored private var mutationTail: Task<Void, Never>?
    @ObservationIgnored private var themeRebuildGenerations: [String: UInt64] = [:]
    @ObservationIgnored public var onDidMutateThemes: (@MainActor () async -> Void)?

    public init(
        store: any DatabaseStore,
        scheduler: any EPGScheduling,
        clock: any ClockProviding = SystemClock()
    ) {
        self.store = store
        self.scheduler = scheduler
        self.clock = clock
    }

    // MARK: - Computed Properties

    public var selectedTheme: Theme? {
        guard let selectedThemeId else { return nil }
        return themes.first { $0.themeId == selectedThemeId }
    }

    public var selectedThemeAudioOverride: AudioNormalizationMode? {
        guard let selectedThemeId else { return nil }
        return perThemeAudioOverrides[selectedThemeId]
    }

    public var filteredChannels: [Channel] {
        let query = channelSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return allChannels }
        return allChannels.filter { channel in
            channel.title.localizedCaseInsensitiveContains(query)
                || (channel.handle?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }

    // MARK: - Loading & Selection

    public func load() async {
        errorMessage = nil
        do {
            themes = try await store.fetchAllThemes()
            let fetchedChannels = try await store.fetchAllChannels()
            allChannels = fetchedChannels.filter { channel in
                channel.isSubscribed
                    || (!channel.channelId.hasPrefix("oembed-ch-") && !channel.channelId.hasPrefix("history-ch-"))
            }
            let settings = try await store.fetchCurationSettings()
            perThemeAudioOverrides = settings.perThemeAudioOverrides
            let now = clock.nowUnix
            let wlSlots = (try? await store.fetchSlots(
                forTheme: SpecialThemeIDs.watchLater,
                from: now,
                to: now + ConfigConstants.epgFutureHorizonSec
            )) ?? []
            isWatchLaterEmpty = !wlSlots.contains { $0.endTime > now }

            let targetThemeId: String?
            if let selectedThemeId, themes.contains(where: { $0.themeId == selectedThemeId }) {
                targetThemeId = selectedThemeId
            } else {
                targetThemeId = themes.first?.themeId
            }
            await selectTheme(targetThemeId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func restoreStarterThemes() async {
        errorMessage = nil
        do {
            _ = try await StarterThemesCatalog.restoreStarterThemes(in: store, now: clock.nowUnix)
            let subscribed = try await store.fetchSubscribedChannels()
            let videos = try await store.fetchAllVideos()
            try await StarterThemesCatalog.assignSubscribedChannels(subscribed, videos: videos, in: store)
            try await scheduler.rebuildSchedule(now: clock.nowUnix)
            await load()
            await onDidMutateThemes?()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func selectTheme(_ themeId: String?) async {
        selectionGeneration &+= 1
        let generation = selectionGeneration
        errorMessage = nil
        selectedThemeId = themeId

        guard let themeId else {
            assignedChannelIds = []
            keywordRules = []
            return
        }

        do {
            let fetchedChannels = try await store.fetchChannelIds(forTheme: themeId)
            guard selectionGeneration == generation, selectedThemeId == themeId else { return }
            let fetchedRules = try await store.fetchKeywordRules(forTheme: themeId)
            guard selectionGeneration == generation, selectedThemeId == themeId else { return }
            assignedChannelIds = fetchedChannels
            keywordRules = fetchedRules
        } catch {
            guard selectionGeneration == generation else { return }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Theme CRUD

    public func suggestedNextChannelNumber() -> Int {
        let usedNumbers = Set(themes.map(\.channelNumber))
        var candidate = 1
        while usedNumbers.contains(candidate) {
            candidate += 1
        }
        return candidate
    }

    @discardableResult
    public func createTheme(
        name: String,
        colorHex: String = BroadcastTheme.accentBlueHex,
        iconName: String = "tv"
    ) async -> Theme? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Theme name cannot be empty."
            return nil
        }

        errorMessage = nil
        let channelNumber = suggestedNextChannelNumber()
        let nextSortOrder = (themes.map(\.sortOrder).max() ?? 0) + 1
        let newTheme = Theme(
            channelNumber: channelNumber,
            name: trimmedName,
            colorHex: colorHex,
            iconName: iconName,
            sortOrder: nextSortOrder
        )

        do {
            try await store.upsertTheme(newTheme)
            themes = try await store.fetchAllThemes()
            await selectTheme(newTheme.themeId)
            await onDidMutateThemes?()
            return newTheme
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    public func saveTheme(_ theme: Theme) async {
        let trimmedName = theme.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            errorMessage = "Theme name cannot be empty."
            return
        }
        guard theme.channelNumber > 0 else {
            errorMessage = "Channel number must be positive."
            return
        }
        guard theme.minDurationSec <= theme.maxDurationSec else {
            errorMessage = "Minimum duration cannot exceed maximum duration."
            return
        }

        var normalized = theme
        normalized.name = trimmedName
        errorMessage = nil

        let rebuildGen = bumpRebuildGeneration(for: normalized.themeId)
        await runSerializedMutation {
            do {
                try await self.store.upsertTheme(normalized)
                self.themes = try await self.store.fetchAllThemes()
                if self.themeRebuildGenerations[normalized.themeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: normalized.themeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Patches only `discoveryQueries` onto the currently persisted theme row so adding or removing
    /// a discovery query never commits or wipes unrelated unsaved draft fields in the Theme Editor.
    public func updateDiscoveryQueries(forTheme themeId: String, queries: [String]) async {
        errorMessage = nil
        let rebuildGen = bumpRebuildGeneration(for: themeId)
        await runSerializedMutation {
            do {
                guard var persisted = try await self.store.fetchTheme(id: themeId) else {
                    self.errorMessage = "Theme not found."
                    return
                }
                persisted.discoveryQueries = queries
                try await self.store.upsertTheme(persisted)
                self.themes = try await self.store.fetchAllThemes()
                if self.themeRebuildGenerations[themeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: themeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Patches only `topicTags` onto the currently persisted theme row so adding/removing tags
    /// never commits or wipes unrelated unsaved draft fields in the Theme Editor.
    public func updateTopicTags(forTheme themeId: String, tags: [String]) async {
        errorMessage = nil
        let normalized = Theme.normalizeTopicTags(tags)
        let rebuildGen = bumpRebuildGeneration(for: themeId)
        await runSerializedMutation {
            do {
                guard var persisted = try await self.store.fetchTheme(id: themeId) else {
                    self.errorMessage = "Theme not found."
                    return
                }
                persisted.topicTags = normalized
                try await self.store.upsertTheme(persisted)
                self.themes = try await self.store.fetchAllThemes()
                if self.themeRebuildGenerations[themeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: themeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func deleteTheme(_ themeId: String) async {
        errorMessage = nil
        await runSerializedMutation {
            do {
                try await self.store.deleteTheme(themeId: themeId)

                let updatedSettings = try await self.store.updateCurationSettings(now: self.clock.nowUnix) { settings in
                    var updated = settings
                    updated.perThemeAudioOverrides.removeValue(forKey: themeId)
                    return updated
                }
                self.perThemeAudioOverrides = updatedSettings.perThemeAudioOverrides

                self.themes = try await self.store.fetchAllThemes()
                if self.selectedThemeId == themeId {
                    await self.selectTheme(self.themes.first?.themeId)
                }
                await self.onDidMutateThemes?()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Channel Membership & Keyword Rules

    public func toggleChannelAssignment(_ channelId: String) async {
        guard let themeId = selectedThemeId else { return }
        guard inFlightChannelToggleIds.insert(channelId).inserted else { return }
        let generation = selectionGeneration
        let rebuildGen = bumpRebuildGeneration(for: themeId)
        errorMessage = nil

        await runSerializedMutation {
            defer { self.inFlightChannelToggleIds.remove(channelId) }
            do {
                let currentAssigned = try await self.store.fetchChannelIds(forTheme: themeId)
                let wasAssigned = currentAssigned.contains(channelId)
                if wasAssigned {
                    try await self.store.removeChannel(channelId, fromTheme: themeId)
                    if self.selectionGeneration == generation && self.selectedThemeId == themeId {
                        self.assignedChannelIds.remove(channelId)
                    }
                } else {
                    try await self.store.assignChannel(channelId, toTheme: themeId)
                    if self.selectionGeneration == generation && self.selectedThemeId == themeId {
                        self.assignedChannelIds.insert(channelId)
                    }
                }
                if self.themeRebuildGenerations[themeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: themeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func addKeywordRule(type: ThemeKeywordRule.RuleType, pattern: String) async {
        guard let themeId = selectedThemeId else { return }
        let generation = selectionGeneration
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Keyword pattern cannot be empty."
            return
        }

        errorMessage = nil
        let rebuildGen = bumpRebuildGeneration(for: themeId)
        await runSerializedMutation {
            do {
                let rule = ThemeKeywordRule(
                    themeId: themeId,
                    ruleType: type,
                    pattern: trimmed
                )
                _ = try await self.store.addKeywordRule(rule)
                let updatedRules = try await self.store.fetchKeywordRules(forTheme: themeId)
                if self.selectionGeneration == generation && self.selectedThemeId == themeId {
                    self.keywordRules = updatedRules
                }
                if self.themeRebuildGenerations[themeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: themeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    public func deleteKeywordRule(_ ruleId: Int64) async {
        let targetThemeId = keywordRules.first(where: { $0.ruleId == ruleId })?.themeId ?? selectedThemeId
        let generation = selectionGeneration
        errorMessage = nil
        let rebuildGen = targetThemeId.map { bumpRebuildGeneration(for: $0) }
        await runSerializedMutation {
            do {
                try await self.store.deleteKeywordRule(ruleId: ruleId)
                if self.selectionGeneration == generation && self.selectedThemeId == targetThemeId {
                    self.keywordRules.removeAll { $0.ruleId == ruleId }
                }
                if let targetThemeId, self.themeRebuildGenerations[targetThemeId] == rebuildGen {
                    try await self.scheduler.rebuildSchedule(forTheme: targetThemeId, now: self.clock.nowUnix)
                    await self.onDidMutateThemes?()
                } else if targetThemeId == nil {
                    await self.onDidMutateThemes?()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Per-Theme Audio Override

    public func setThemeAudioOverride(_ mode: AudioNormalizationMode?) async {
        guard let themeId = selectedThemeId else { return }
        errorMessage = nil

        await runSerializedMutation {
            do {
                let updated = try await self.store.updateCurationSettings(now: self.clock.nowUnix) { settings in
                    var next = settings
                    if let mode {
                        next.perThemeAudioOverrides[themeId] = mode
                    } else {
                        next.perThemeAudioOverrides.removeValue(forKey: themeId)
                    }
                    return next
                }
                self.perThemeAudioOverrides = updated.perThemeAudioOverrides
                await self.onDidMutateThemes?()
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func bumpRebuildGeneration(for themeId: String) -> UInt64 {
        let next = (themeRebuildGenerations[themeId] ?? 0) &+ 1
        themeRebuildGenerations[themeId] = next
        return next
    }

    private func runSerializedMutation(
        _ operation: @escaping @MainActor () async -> Void
    ) async {
        let previous = mutationTail
        let task = Task<Void, Never> { @MainActor in
            _ = await previous?.value
            await operation()
        }
        mutationTail = task
        await task.value
    }
}
