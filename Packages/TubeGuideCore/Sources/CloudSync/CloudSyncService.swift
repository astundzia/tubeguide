import Foundation
import TubeGuideDomain

/// Canonical `settings` table keys used by `CloudSyncService` to persist sync metadata.
public enum CloudSyncMetadataKey {
    public static let lastSyncedAt = "cloud_sync_last_synced_at"
    public static let changeToken = "cloud_sync_change_token"
    public static let recordTimestamps = "cloud_sync_record_timestamps"
    public static let recordSnapshots = "cloud_sync_record_snapshots"
    public static let curationSettings = "curation_settings"
}

/// Actor coordinating bidirectional private-CloudKit delta synchronization of TubeGuide's
/// durable state (`Theme`, `ThemeChannel`, blocked channels, `ThemeExcludedChannel`,
/// `CurationSettings`, and `WatchHistoryEntry`) with Last-Write-Wins (LWW) conflict
/// resolution and tombstone propagation.
public actor CloudSyncService: CloudSyncing {
    private static let unavailableAccountMessage = "iCloud account is unavailable."

    private let store: any DatabaseStore
    private let transport: any CloudSyncTransport
    private let clock: any ClockProviding
    private let sortedJSONEncoder: JSONEncoder
    private let jsonDecoder = JSONDecoder()

    private var lastErrorMessage: String?
    private var pendingOperationTail: Task<Void, Never>?

    public init(
        store: any DatabaseStore,
        transport: any CloudSyncTransport,
        clock: any ClockProviding = SystemClock()
    ) {
        self.store = store
        self.transport = transport
        self.clock = clock
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.sortedJSONEncoder = encoder
    }

    private func runSerialized<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = pendingOperationTail
        let task = Task<T, Error> {
            _ = await previous?.value
            try Task.checkCancellation()
            return try await operation()
        }
        pendingOperationTail = Task {
            _ = try? await task.value
        }
        return try await task.value
    }

    // MARK: - CloudSyncing

    public func syncStatus() async -> CloudSyncStatus {
        let lastSyncedAt = (try? await loadLastSyncedAt()) ?? nil
        let isEnabled = (try? await isCloudKitSyncEnabled()) ?? true

        guard isEnabled else {
            return CloudSyncStatus(
                isEnabled: false,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: 0,
                lastError: nil
            )
        }

        let accountAvailable = await transport.checkAccountAvailability()
        let pendingCount = (try? await computePendingLocalEnvelopes().count) ?? 0

        return CloudSyncStatus(
            isEnabled: true,
            accountAvailable: accountAvailable,
            lastSyncedAt: lastSyncedAt,
            pendingChangesCount: pendingCount,
            lastError: lastErrorMessage
        )
    }

    public func pushLocalChanges() async throws -> CloudSyncStatus {
        try await runSerialized {
            try await self.performPushLocalChanges()
        }
    }

    private func performPushLocalChanges() async throws -> CloudSyncStatus {
        let isEnabled = try await isCloudKitSyncEnabled()
        let lastSyncedAt = try await loadLastSyncedAt()

        guard isEnabled else {
            return CloudSyncStatus(
                isEnabled: false,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: 0,
                lastError: nil
            )
        }

        let accountAvailable = await transport.checkAccountAvailability()
        guard accountAvailable else {
            lastErrorMessage = Self.unavailableAccountMessage
            let pendingCount = try await computePendingLocalEnvelopes().count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: pendingCount,
                lastError: lastErrorMessage
            )
        }

        do {
            let (timestamps, snapshots) = try await loadSyncMetadata()
            _ = try await performPushPhase(timestamps: timestamps, snapshots: snapshots)
            let now = clock.nowUnix
            try await saveLastSyncedAt(now)
            lastErrorMessage = nil
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: true,
                lastSyncedAt: now,
                pendingChangesCount: 0,
                lastError: nil
            )
        } catch {
            let syncError = Self.wrapSyncError(error)
            lastErrorMessage = syncError.localizedDescription
            throw syncError
        }
    }

    public func pullRemoteChanges() async throws -> CloudSyncStatus {
        try await runSerialized {
            try await self.performPullRemoteChanges()
        }
    }

    private func performPullRemoteChanges() async throws -> CloudSyncStatus {
        let isEnabled = try await isCloudKitSyncEnabled()
        let lastSyncedAt = try await loadLastSyncedAt()

        guard isEnabled else {
            return CloudSyncStatus(
                isEnabled: false,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: 0,
                lastError: nil
            )
        }

        let accountAvailable = await transport.checkAccountAvailability()
        guard accountAvailable else {
            lastErrorMessage = Self.unavailableAccountMessage
            let pendingCount = try await computePendingLocalEnvelopes().count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: pendingCount,
                lastError: lastErrorMessage
            )
        }

        do {
            let (timestamps, snapshots) = try await loadSyncMetadata()
            let updatedMeta = try await performPullPhase(
                timestamps: timestamps,
                snapshots: snapshots
            )
            let now = clock.nowUnix
            try await saveLastSyncedAt(now)
            lastErrorMessage = nil
            let remainingPending = try await computePendingLocalEnvelopes(
                timestamps: updatedMeta.timestamps,
                snapshots: updatedMeta.snapshots
            ).count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: true,
                lastSyncedAt: now,
                pendingChangesCount: remainingPending,
                lastError: nil
            )
        } catch {
            let syncError = Self.wrapSyncError(error)
            lastErrorMessage = syncError.localizedDescription
            throw syncError
        }
    }

    public func syncNow() async throws -> CloudSyncStatus {
        try await runSerialized {
            try await self.performSyncNow()
        }
    }

    private func performSyncNow() async throws -> CloudSyncStatus {
        let currentSettings = try await store.fetchCurationSettings()
        let lastSyncedAt = try await loadLastSyncedAt()

        guard currentSettings.cloudKitSyncEnabled else {
            return CloudSyncStatus(
                isEnabled: false,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: 0,
                lastError: nil
            )
        }

        let accountAvailable = await transport.checkAccountAvailability()
        guard accountAvailable else {
            lastErrorMessage = Self.unavailableAccountMessage
            let pendingCount = try await computePendingLocalEnvelopes().count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: pendingCount,
                lastError: lastErrorMessage
            )
        }

        do {
            let savedToken = try await loadChangeToken()
            let (savedTimestamps, savedSnapshots) = try await loadSyncMetadata()
            let isInitialSync = lastSyncedAt == nil
                && savedToken == nil
                && savedSnapshots.isEmpty
                && savedTimestamps.isEmpty

            // Always pull before pushing so newer remote edits, tombstones, and existing cloud
            // state from other Macs are reconciled before emitting local deltas (prevents offline
            // edits or fresh 2nd-Mac starter-theme defaults from overwriting remote state).
            // Reuse in-memory `(timestamps, snapshots)`, `savedToken`, and `currentSettings`
            // across pull -> push to avoid redundant SQLite/JSON reads.
            let afterPull = try await performPullPhase(
                ignoreSavedToken: false,
                preloadedChangeToken: savedToken,
                preloadedLocalSettings: currentSettings,
                preferRemote: false,
                preferRemoteOverStarterDefaults: isInitialSync,
                timestamps: savedTimestamps,
                snapshots: savedSnapshots
            )
            _ = try await performPushPhase(
                timestamps: afterPull.timestamps,
                snapshots: afterPull.snapshots
            )
            let now = clock.nowUnix
            try await saveLastSyncedAt(now)
            lastErrorMessage = nil
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: true,
                lastSyncedAt: now,
                pendingChangesCount: 0,
                lastError: nil
            )
        } catch {
            let syncError = Self.wrapSyncError(error)
            lastErrorMessage = syncError.localizedDescription
            throw syncError
        }
    }

    /// Performs a full pull from iCloud (ignoring any stale change token and preferring remote records
    /// over freshly seeded local defaults) so a new Mac can restore themes, settings, blocked channels,
    /// and watch history cleanly during initial setup.
    public func restoreFromRemote() async throws -> CloudSyncStatus {
        try await runSerialized {
            try await self.performRestoreFromRemote()
        }
    }

    private func performRestoreFromRemote() async throws -> CloudSyncStatus {
        let lastSyncedAt = try await loadLastSyncedAt()
        let accountAvailable = await transport.checkAccountAvailability()
        guard accountAvailable else {
            lastErrorMessage = Self.unavailableAccountMessage
            let pendingCount = try await computePendingLocalEnvelopes().count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: false,
                lastSyncedAt: lastSyncedAt,
                pendingChangesCount: pendingCount,
                lastError: lastErrorMessage
            )
        }

        do {
            let (timestamps, snapshots) = try await loadSyncMetadata()
            let afterPull = try await performPullPhase(
                ignoreSavedToken: true,
                preferRemote: true,
                timestamps: timestamps,
                snapshots: snapshots
            )
            let now = clock.nowUnix
            try await saveLastSyncedAt(now)
            lastErrorMessage = nil
            let remainingPending = try await computePendingLocalEnvelopes(
                timestamps: afterPull.timestamps,
                snapshots: afterPull.snapshots
            ).count
            return CloudSyncStatus(
                isEnabled: true,
                accountAvailable: true,
                lastSyncedAt: now,
                pendingChangesCount: remainingPending,
                lastError: nil
            )
        } catch {
            let syncError = Self.wrapSyncError(error)
            lastErrorMessage = syncError.localizedDescription
            throw syncError
        }
    }

    // MARK: - Push Phase

    private func loadSyncMetadata() async throws -> (timestamps: [String: Int], snapshots: [String: CloudSyncRecordEnvelope]) {
        let timestamps = try await loadRecordTimestamps()
        let snapshots = try await loadRecordSnapshots()
        return (timestamps, snapshots)
    }

    @discardableResult
    private func performPushPhase(
        timestamps initialTimestamps: [String: Int],
        snapshots initialSnapshots: [String: CloudSyncRecordEnvelope]
    ) async throws -> (timestamps: [String: Int], snapshots: [String: CloudSyncRecordEnvelope]) {
        var timestamps = initialTimestamps
        var snapshots = initialSnapshots
        let pendingEnvelopes = try await computePendingLocalEnvelopes(
            timestamps: timestamps,
            snapshots: snapshots
        )

        guard !pendingEnvelopes.isEmpty else {
            return (timestamps, snapshots)
        }

        try await transport.pushRecords(pendingEnvelopes)

        for envelope in pendingEnvelopes {
            timestamps[envelope.recordName] = envelope.updatedAt
            snapshots[envelope.recordName] = envelope
        }

        try await persistRecordMetadata(timestamps: timestamps, snapshots: snapshots)
        try? await store.clearSyncDirtyTimestamps(recordNames: pendingEnvelopes.map(\.recordName))
        return (timestamps, snapshots)
    }

    // MARK: - Pull Phase (FK-Safe Ordered LWW Application)

    private func performPullPhase(
        ignoreSavedToken: Bool = false,
        preloadedChangeToken: Data?? = nil,
        preloadedLocalSettings: CurationSettings? = nil,
        preferRemote: Bool = false,
        preferRemoteOverStarterDefaults: Bool = false,
        timestamps initialTimestamps: [String: Int],
        snapshots initialSnapshots: [String: CloudSyncRecordEnvelope]
    ) async throws -> (timestamps: [String: Int], snapshots: [String: CloudSyncRecordEnvelope]) {
        let savedToken: Data?
        if ignoreSavedToken {
            savedToken = nil
        } else if let preloadedChangeToken {
            savedToken = preloadedChangeToken
        } else {
            savedToken = try await loadChangeToken()
        }
        let (rawRemoteRecords, nextToken) = try await transport.pullRecords(sinceToken: savedToken)
        let remoteRecords = rawRemoteRecords.filter(\.isSupportedSchemaVersion)

        var timestamps = initialTimestamps
        var snapshots = initialSnapshots
        var didMutateMetadata = false
        var hadUnresolvedOrphanChildren = false
        var appliedRecordNames: [String] = []

        if !remoteRecords.isEmpty {
            // Compute local effective envelopes for any uncommitted local mutations so stale
            // remote records never overwrite newer local changes and equal-timestamp conflicts
            // resolve identically with transports via unified total-order `winsLWW`.
            let pendingLocal = try await computePendingLocalEnvelopes(
                timestamps: timestamps,
                snapshots: snapshots
            )
            var localPendingByName: [String: CloudSyncRecordEnvelope] = [:]
            localPendingByName.reserveCapacity(pendingLocal.count)
            for envelope in pendingLocal {
                localPendingByName[envelope.recordName] = envelope
            }

            // Collapse duplicate recordNames in the incoming batch using unified total-order LWW.
            var latestRemoteByName: [String: CloudSyncRecordEnvelope] = [:]
            for remote in remoteRecords {
                if let existing = latestRemoteByName[remote.recordName],
                   !remote.winsLWW(over: existing) {
                    continue
                }
                latestRemoteByName[remote.recordName] = remote
            }

            // During initial-setup restore or first sync onto a brand-new Mac, remove untouched
            // starter themes not part of the remote lineup so the fresh Mac adopts the user's
            // synced channels instead of pushing default starter themes over remote state.
            if preferRemote || preferRemoteOverStarterDefaults {
                let remoteThemeIds: Set<String> = Set(
                    latestRemoteByName.values.compactMap { envelope in
                        guard !envelope.isDeleted, case .theme(let t) = envelope.payload else { return nil }
                        return t.themeId
                    }
                )
                if !remoteThemeIds.isEmpty {
                    let localThemes = try await store.fetchAllThemes()
                    for localTheme in localThemes where localTheme.themeId.hasPrefix("starter-") && !remoteThemeIds.contains(localTheme.themeId) {
                        try await store.deleteTheme(themeId: localTheme.themeId)
                        appliedRecordNames.append(SyncRecordKeyFormatter.themeRecordName(themeId: localTheme.themeId))
                    }
                }
            }

            let localSettingsAreStarterDefault: Bool
            if preferRemoteOverStarterDefaults && !preferRemote {
                let localSettings: CurationSettings
                if let preloadedLocalSettings {
                    localSettings = preloadedLocalSettings
                } else {
                    localSettings = try await store.fetchCurationSettings()
                }
                var normalized = localSettings
                normalized.perThemeAudioOverrides = normalized.perThemeAudioOverrides.filter {
                    !$0.key.hasPrefix("starter-")
                }
                localSettingsAreStarterDefault = (normalized == CurationSettings())
            } else {
                localSettingsAreStarterDefault = false
            }

            // Partition winning remote envelopes by dependency order.
            var blockedChannels: [CloudSyncRecordEnvelope] = []
            var themeDeletions: [CloudSyncRecordEnvelope] = []
            var themeUpserts: [CloudSyncRecordEnvelope] = []
            var themeChannels: [CloudSyncRecordEnvelope] = []
            var themeExclusions: [CloudSyncRecordEnvelope] = []
            var settingsRecords: [CloudSyncRecordEnvelope] = []
            var watchLedgerRecords: [CloudSyncRecordEnvelope] = []

            for remote in latestRemoteByName.values.sorted(by: { $0.recordName < $1.recordName }) {
                let bypassLocalPendingForStarterDefault: Bool
                if preferRemoteOverStarterDefaults {
                    switch remote.payload {
                    case .theme(let remoteTheme):
                        bypassLocalPendingForStarterDefault = remoteTheme.themeId.hasPrefix("starter-")
                    case .themeChannel(let mapping):
                        bypassLocalPendingForStarterDefault = mapping.themeId.hasPrefix("starter-")
                    case .settings:
                        bypassLocalPendingForStarterDefault = localSettingsAreStarterDefault
                    default:
                        bypassLocalPendingForStarterDefault = false
                    }
                } else {
                    bypassLocalPendingForStarterDefault = false
                }

                if !preferRemote && !bypassLocalPendingForStarterDefault {
                    if let localPending = localPendingByName[remote.recordName] {
                        if !remote.winsLWW(over: localPending) {
                            continue
                        }
                    } else if let syncedSnapshot = snapshots[remote.recordName] {
                        if !remote.winsLWW(over: syncedSnapshot) {
                            continue
                        }
                    } else if let localTs = timestamps[remote.recordName], remote.updatedAt <= localTs {
                        continue
                    }
                }

                switch remote.payload {
                case .blockedChannel:
                    blockedChannels.append(remote)
                case .theme:
                    if remote.isDeleted {
                        themeDeletions.append(remote)
                    } else {
                        themeUpserts.append(remote)
                    }
                case .themeChannel:
                    themeChannels.append(remote)
                case .themeExclusion:
                    themeExclusions.append(remote)
                case .settings:
                    settingsRecords.append(remote)
                case .watchLedger:
                    watchLedgerRecords.append(remote)
                }
            }

            // Pass 1: Global blocked channels (may create/update `channels` rows before FKs).
            for envelope in blockedChannels {
                guard case .blockedChannel(let channelId, let title, let isBlocked) = envelope.payload else {
                    continue
                }
                let effectiveBlocked = !envelope.isDeleted && isBlocked
                try await applyBlockedChannel(
                    channelId: channelId,
                    title: title,
                    isBlocked: effectiveBlocked
                )
                appliedRecordNames.append(envelope.recordName)
                recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
            }

            // Pass 2a: Theme deletions first (frees channel numbers before upserting updated themes).
            var knownDeletedThemeIds: Set<String> = []
            for envelope in themeDeletions {
                guard case .theme(let theme) = envelope.payload else { continue }
                knownDeletedThemeIds.insert(theme.themeId)
                try await store.deleteTheme(themeId: theme.themeId)
                appliedRecordNames.append(envelope.recordName)
                recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
                markCascadedThemeChildrenTombstoned(
                    themeId: theme.themeId,
                    updatedAt: envelope.updatedAt,
                    timestamps: &timestamps,
                    snapshots: &snapshots,
                    didMutate: &didMutateMetadata
                )
            }

            // Pass 2b: Theme upserts (atomically handling channel_number swaps/collisions).
            if !themeUpserts.isEmpty {
                try await applyThemeUpserts(
                    themeUpserts,
                    timestamps: &timestamps,
                    snapshots: &snapshots,
                    didMutate: &didMutateMetadata
                )
                appliedRecordNames.append(contentsOf: themeUpserts.map(\.recordName))
            }

            // Pass 3: Theme-channel memberships (FK requires both theme and channel rows).
            for envelope in themeChannels {
                guard case .themeChannel(let mapping) = envelope.payload else { continue }
                if envelope.isDeleted {
                    try await store.removeChannel(mapping.channelId, fromTheme: mapping.themeId)
                    appliedRecordNames.append(envelope.recordName)
                    recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
                } else {
                    guard try await store.fetchTheme(id: mapping.themeId) != nil else {
                        let parentRecordName = SyncRecordKeyFormatter.themeRecordName(themeId: mapping.themeId)
                        let parentKnownDeleted = knownDeletedThemeIds.contains(mapping.themeId)
                            || (snapshots[parentRecordName]?.isDeleted == true)
                        if !parentKnownDeleted {
                            hadUnresolvedOrphanChildren = true
                        }
                        continue
                    }
                    try await ensureChannelExists(channelId: mapping.channelId)
                    try await store.assignChannel(mapping.channelId, toTheme: mapping.themeId)
                    appliedRecordNames.append(envelope.recordName)
                    recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
                }
            }

            // Pass 4: Per-theme excluded channels (FK requires both theme and channel rows).
            for envelope in themeExclusions {
                guard case .themeExclusion(let exclusion) = envelope.payload else { continue }
                if envelope.isDeleted {
                    try await store.removeExcludedChannel(exclusion.channelId, fromTheme: exclusion.themeId)
                    appliedRecordNames.append(envelope.recordName)
                    recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
                } else {
                    guard try await store.fetchTheme(id: exclusion.themeId) != nil else {
                        let parentRecordName = SyncRecordKeyFormatter.themeRecordName(themeId: exclusion.themeId)
                        let parentKnownDeleted = knownDeletedThemeIds.contains(exclusion.themeId)
                            || (snapshots[parentRecordName]?.isDeleted == true)
                        if !parentKnownDeleted {
                            hadUnresolvedOrphanChildren = true
                        }
                        continue
                    }
                    try await ensureChannelExists(channelId: exclusion.channelId)
                    try await store.excludeChannel(
                        exclusion.channelId,
                        fromTheme: exclusion.themeId,
                        excludedAt: exclusion.excludedAt
                    )
                    appliedRecordNames.append(envelope.recordName)
                    recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
                }
            }

            // Pass 5: Global curation settings.
            for envelope in settingsRecords {
                guard case .settings(let settings) = envelope.payload else { continue }
                if !envelope.isDeleted {
                    try await store.saveCurationSettings(settings, updatedAt: envelope.updatedAt)
                }
                appliedRecordNames.append(envelope.recordName)
                recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
            }

            // Pass 6: Watch history ledger (no FK to videos table) — batch upserts in a single
            // SQLite transaction so pulling 15k-50k Takeout entries completes in milliseconds.
            var watchEntriesToUpsert: [WatchHistoryEntry] = []
            var watchIdsToDelete: [String] = []
            watchEntriesToUpsert.reserveCapacity(watchLedgerRecords.count)

            for envelope in watchLedgerRecords {
                guard case .watchLedger(let entry) = envelope.payload else { continue }
                if envelope.isDeleted {
                    watchIdsToDelete.append(entry.videoId)
                } else {
                    watchEntriesToUpsert.append(entry)
                }
            }
            if !watchEntriesToUpsert.isEmpty {
                try await store.upsertWatchHistoryBatch(watchEntriesToUpsert)
            }
            for videoId in watchIdsToDelete {
                try await store.deleteWatchHistory(videoId: videoId)
            }
            for envelope in watchLedgerRecords {
                guard case .watchLedger = envelope.payload else { continue }
                appliedRecordNames.append(envelope.recordName)
                recordApplied(envelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutateMetadata)
            }

            if !appliedRecordNames.isEmpty {
                try? await store.clearSyncDirtyTimestamps(recordNames: appliedRecordNames)
            }

            if didMutateMetadata {
                try await persistRecordMetadata(timestamps: timestamps, snapshots: snapshots)
            }
        }

        if !hadUnresolvedOrphanChildren, let nextToken, nextToken != savedToken {
            try await saveChangeToken(nextToken)
        }
        return (timestamps, snapshots)
    }

    // MARK: - FK-Safe Apply Helpers

    private func applyBlockedChannel(
        channelId: String,
        title: String,
        isBlocked: Bool
    ) async throws {
        if var existing = try await store.fetchChannel(id: channelId) {
            if existing.title == existing.channelId, !title.isEmpty, title != existing.title {
                existing.title = title
                existing.isBlocked = isBlocked
                try await store.upsertChannel(existing)
            } else {
                try await store.setChannelBlocked(channelId: channelId, isBlocked: isBlocked)
            }
        } else if isBlocked {
            let resolvedTitle = title.isEmpty ? channelId : title
            try await store.upsertChannel(
                Channel(
                    channelId: channelId,
                    title: resolvedTitle,
                    isSubscribed: false,
                    isBlocked: true
                )
            )
        }
    }

    private func applyThemeUpserts(
        _ envelopes: [CloudSyncRecordEnvelope],
        timestamps: inout [String: Int],
        snapshots: inout [String: CloudSyncRecordEnvelope],
        didMutate: inout Bool
    ) async throws {
        let existingThemes = try await store.fetchAllThemes()
        var existingById: [String: Theme] = Dictionary(
            uniqueKeysWithValues: existingThemes.map { ($0.themeId, $0) }
        )

        var incomingById: [String: Theme] = [:]
        for envelope in envelopes {
            if case .theme(let theme) = envelope.payload {
                incomingById[theme.themeId] = theme
            }
        }

        // Park ALL existing themes in this batch whose current channelNumber appears in
        // `desiredNumbers` (even when target.channelNumber == existing.channelNumber), so
        // an incoming batch with duplicate target numbers or swaps can never hit UNIQUE
        // collisions mid-loop. Execute parked + final writes inside one atomic SQLite transaction.
        let desiredNumbers = Set(incomingById.values.map(\.channelNumber))
        var tempChannelNumber = -1_000_000
        var parkedThemes: [Theme] = []
        for existing in existingThemes where incomingById[existing.themeId] != nil {
            if desiredNumbers.contains(existing.channelNumber) {
                var parked = existing
                parked.channelNumber = tempChannelNumber
                tempChannelNumber -= 1
                parkedThemes.append(parked)
                existingById[parked.themeId] = parked
            }
        }

        // Track channel numbers held by themes NOT being updated in this batch.
        var occupiedByOtherThemes = Set(
            existingById.values
                .filter { incomingById[$0.themeId] == nil }
                .map(\.channelNumber)
        )
        var maxChannelNumber = max(
            existingById.values.map(\.channelNumber).max() ?? 0,
            incomingById.values.map(\.channelNumber).max() ?? 0
        )

        let sortedEnvelopes = envelopes.sorted { lhs, rhs in
            if case .theme(let lt) = lhs.payload, case .theme(let rt) = rhs.payload {
                if lt.sortOrder != rt.sortOrder { return lt.sortOrder < rt.sortOrder }
                if lt.channelNumber != rt.channelNumber { return lt.channelNumber < rt.channelNumber }
            }
            return lhs.recordName < rhs.recordName
        }

        var finalThemes: [Theme] = []
        var appliedEnvelopes: [CloudSyncRecordEnvelope] = []
        finalThemes.reserveCapacity(sortedEnvelopes.count)
        appliedEnvelopes.reserveCapacity(sortedEnvelopes.count)

        for envelope in sortedEnvelopes {
            guard case .theme(var theme) = envelope.payload else { continue }
            var appliedEnvelope = envelope
            if occupiedByOtherThemes.contains(theme.channelNumber) {
                maxChannelNumber += 1
                theme.channelNumber = maxChannelNumber
                appliedEnvelope = CloudSyncRecordEnvelope(
                    payload: .theme(theme),
                    updatedAt: envelope.updatedAt,
                    isDeleted: false,
                    schemaVersion: envelope.schemaVersion
                )
            }
            occupiedByOtherThemes.insert(theme.channelNumber)
            finalThemes.append(theme)
            appliedEnvelopes.append(appliedEnvelope)
        }

        try await store.applyThemeUpsertsAtomically(
            parkedThemes: parkedThemes,
            finalThemes: finalThemes
        )
        for appliedEnvelope in appliedEnvelopes {
            recordApplied(appliedEnvelope, timestamps: &timestamps, snapshots: &snapshots, didMutate: &didMutate)
        }
    }

    private func ensureChannelExists(channelId: String) async throws {
        if try await store.fetchChannel(id: channelId) == nil {
            try await store.upsertChannel(
                Channel(
                    channelId: channelId,
                    title: channelId,
                    isSubscribed: false,
                    isBlocked: false
                )
            )
        }
    }

    private func recordApplied(
        _ envelope: CloudSyncRecordEnvelope,
        timestamps: inout [String: Int],
        snapshots: inout [String: CloudSyncRecordEnvelope],
        didMutate: inout Bool
    ) {
        if timestamps[envelope.recordName] != envelope.updatedAt || snapshots[envelope.recordName] != envelope {
            didMutate = true
        }
        timestamps[envelope.recordName] = envelope.updatedAt
        snapshots[envelope.recordName] = envelope
    }

    private func markCascadedThemeChildrenTombstoned(
        themeId: String,
        updatedAt: Int,
        timestamps: inout [String: Int],
        snapshots: inout [String: CloudSyncRecordEnvelope],
        didMutate: inout Bool
    ) {
        for (recordName, previous) in snapshots {
            guard !previous.isDeleted, previous.updatedAt <= updatedAt else { continue }
            switch previous.payload {
            case .themeChannel(let mapping) where mapping.themeId == themeId:
                let tombstone = CloudSyncRecordEnvelope(
                    payload: previous.payload,
                    updatedAt: updatedAt,
                    isDeleted: true,
                    schemaVersion: previous.schemaVersion
                )
                snapshots[recordName] = tombstone
                timestamps[recordName] = updatedAt
                didMutate = true
            case .themeExclusion(let exclusion) where exclusion.themeId == themeId:
                let tombstone = CloudSyncRecordEnvelope(
                    payload: previous.payload,
                    updatedAt: updatedAt,
                    isDeleted: true,
                    schemaVersion: previous.schemaVersion
                )
                snapshots[recordName] = tombstone
                timestamps[recordName] = updatedAt
                didMutate = true
            default:
                break
            }
        }
    }

    // MARK: - Local Durable Snapshot & Dirty Diffing

    private struct LocalDurableRecord: Sendable {
        var payload: CloudSyncRecordEnvelope.Payload
        var recordName: String
        var explicitUpdatedAt: Int?
    }

    private func computePendingLocalEnvelopes() async throws -> [CloudSyncRecordEnvelope] {
        let timestamps = try await loadRecordTimestamps()
        let snapshots = try await loadRecordSnapshots()
        return try await computePendingLocalEnvelopes(timestamps: timestamps, snapshots: snapshots)
    }

    private func computePendingLocalEnvelopes(
        timestamps: [String: Int],
        snapshots: [String: CloudSyncRecordEnvelope]
    ) async throws -> [CloudSyncRecordEnvelope] {
        let currentLocal = try await collectLocalDurableRecords()
        let dirtyTimestamps = (try? await store.fetchSyncDirtyTimestamps()) ?? [:]
        let now = clock.nowUnix
        var pending: [CloudSyncRecordEnvelope] = []

        func validDirtyTimestamp(for recordName: String) -> Int? {
            guard let ts = dirtyTimestamps[recordName], ts > 0, ts <= now + 60 else {
                return nil
            }
            return ts
        }

        // 1. New or modified local records (including re-created previously tombstoned records).
        for (recordName, localRecord) in currentLocal {
            let previousSnapshot = snapshots[recordName]
            let previousTimestamp = max(
                timestamps[recordName] ?? Int.min,
                previousSnapshot?.updatedAt ?? Int.min
            )
            let hasPrevious = (timestamps[recordName] != nil) || (previousSnapshot != nil)

            if let previousSnapshot,
               !previousSnapshot.isDeleted,
               previousSnapshot.payload == localRecord.payload {
                // Unchanged since last sync.
                continue
            }

            // If record timestamps were seeded externally without snapshot payloads,
            // treat the existing local record as already tracked at its recorded timestamp.
            if previousSnapshot == nil, timestamps[recordName] != nil {
                continue
            }

            let dirtyTs = validDirtyTimestamp(for: recordName)
            let observedMutationTs: Int?
            switch (localRecord.explicitUpdatedAt, dirtyTs) {
            case let (explicit?, dirty?):
                observedMutationTs = max(explicit, dirty)
            case let (explicit?, nil):
                observedMutationTs = explicit
            case let (nil, dirty?):
                observedMutationTs = dirty
            case (nil, nil):
                observedMutationTs = nil
            }

            let updatedAt: Int
            if let observedMutationTs {
                if hasPrevious && observedMutationTs <= previousTimestamp {
                    updatedAt = dirtyTs != nil ? (previousTimestamp + 1) : max(now, previousTimestamp + 1)
                } else {
                    updatedAt = observedMutationTs
                }
            } else if hasPrevious {
                updatedAt = max(now, previousTimestamp + 1)
            } else {
                updatedAt = now
            }

            pending.append(
                CloudSyncRecordEnvelope(
                    payload: localRecord.payload,
                    updatedAt: updatedAt,
                    isDeleted: false
                )
            )
        }

        // 2. Deleted local records (previously synced as active, now absent locally -> emit tombstone).
        for (recordName, previousSnapshot) in snapshots {
            guard !previousSnapshot.isDeleted else { continue }
            guard currentLocal[recordName] == nil else { continue }

            let previousTimestamp = max(
                timestamps[recordName] ?? previousSnapshot.updatedAt,
                previousSnapshot.updatedAt
            )
            let tombstoneUpdatedAt: Int
            if let dirtyTs = validDirtyTimestamp(for: recordName) {
                tombstoneUpdatedAt = max(dirtyTs, previousTimestamp + 1)
            } else {
                tombstoneUpdatedAt = max(now, previousTimestamp + 1)
            }
            let tombstonePayload = try await makeTombstonePayload(from: previousSnapshot.payload)

            pending.append(
                CloudSyncRecordEnvelope(
                    payload: tombstonePayload,
                    updatedAt: tombstoneUpdatedAt,
                    isDeleted: true
                )
            )
        }

        pending.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.recordName < rhs.recordName
        }

        return pending
    }

    private func collectLocalDurableRecords() async throws -> [String: LocalDurableRecord] {
        var records: [String: LocalDurableRecord] = [:]

        // 1. Themes & ThemeChannel assignments.
        let themes = try await store.fetchAllThemes()
        for theme in themes {
            let themePayload: CloudSyncRecordEnvelope.Payload = .theme(theme)
            let themeRecordName = CloudSyncRecordEnvelope.recordName(for: themePayload)
            records[themeRecordName] = LocalDurableRecord(
                payload: themePayload,
                recordName: themeRecordName,
                explicitUpdatedAt: nil
            )

            let assignedChannelIds = try await store.fetchChannelIds(forTheme: theme.themeId)
            for channelId in assignedChannelIds {
                let mapping = ThemeChannel(themeId: theme.themeId, channelId: channelId)
                let mappingPayload: CloudSyncRecordEnvelope.Payload = .themeChannel(mapping)
                let mappingRecordName = CloudSyncRecordEnvelope.recordName(for: mappingPayload)
                records[mappingRecordName] = LocalDurableRecord(
                    payload: mappingPayload,
                    recordName: mappingRecordName,
                    explicitUpdatedAt: nil
                )
            }
        }

        // 2. Globally blocked channels.
        let blockedChannels = try await store.fetchBlockedChannels()
        for channel in blockedChannels {
            let payload: CloudSyncRecordEnvelope.Payload = .blockedChannel(
                channelId: channel.channelId,
                title: channel.title,
                isBlocked: true
            )
            let recordName = CloudSyncRecordEnvelope.recordName(for: payload)
            records[recordName] = LocalDurableRecord(
                payload: payload,
                recordName: recordName,
                explicitUpdatedAt: nil
            )
        }

        // 3. Per-theme channel exclusions.
        let exclusions = try await store.fetchAllThemeExclusions()
        for exclusion in exclusions {
            let payload: CloudSyncRecordEnvelope.Payload = .themeExclusion(exclusion)
            let recordName = CloudSyncRecordEnvelope.recordName(for: payload)
            records[recordName] = LocalDurableRecord(
                payload: payload,
                recordName: recordName,
                explicitUpdatedAt: exclusion.excludedAt > 0 ? exclusion.excludedAt : nil
            )
        }

        // 4. Global curation settings (only included when explicitly saved so a fresh empty
        // device does not overwrite older custom settings on another device). Decode directly
        // from the already-fetched row to avoid reading `curation_settings` twice.
        if let rawSetting = try await store.fetchSetting(key: CloudSyncMetadataKey.curationSettings) {
            let curationSettings = try decodeCurationSettings(from: rawSetting.valueJSON)
            let payload: CloudSyncRecordEnvelope.Payload = .settings(curationSettings)
            let recordName = CloudSyncRecordEnvelope.recordName(for: payload)
            records[recordName] = LocalDurableRecord(
                payload: payload,
                recordName: recordName,
                explicitUpdatedAt: rawSetting.updatedAt > 0 ? rawSetting.updatedAt : nil
            )
        }

        // 5. Watch history ledger.
        let watchHistory = try await store.fetchAllWatchHistory()
        for entry in watchHistory {
            let payload: CloudSyncRecordEnvelope.Payload = .watchLedger(entry)
            let recordName = CloudSyncRecordEnvelope.recordName(for: payload)
            records[recordName] = LocalDurableRecord(
                payload: payload,
                recordName: recordName,
                explicitUpdatedAt: entry.watchedAt > 0 ? entry.watchedAt : nil
            )
        }

        return records
    }

    private func makeTombstonePayload(
        from previous: CloudSyncRecordEnvelope.Payload
    ) async throws -> CloudSyncRecordEnvelope.Payload {
        switch previous {
        case .blockedChannel(let channelId, let previousTitle, _):
            let currentTitle = try await store.fetchChannel(id: channelId)?.title ?? previousTitle
            return .blockedChannel(channelId: channelId, title: currentTitle, isBlocked: false)
        case .theme, .themeChannel, .themeExclusion, .settings, .watchLedger:
            return previous
        }
    }

    private func effectiveLocalUpdatedAt(
        for recordName: String,
        syncedTimestamps: [String: Int],
        pendingTimestamps: [String: Int]
    ) -> Int? {
        switch (syncedTimestamps[recordName], pendingTimestamps[recordName]) {
        case let (synced?, pending?):
            return max(synced, pending)
        case let (synced?, nil):
            return synced
        case let (nil, pending?):
            return pending
        case (nil, nil):
            return nil
        }
    }

    // MARK: - Settings & Persisted Sync Metadata

    private func isCloudKitSyncEnabled() async throws -> Bool {
        let settings = try await store.fetchCurationSettings()
        return settings.cloudKitSyncEnabled
    }

    private func decodeCurationSettings(from valueJSON: String) throws -> CurationSettings {
        guard let data = valueJSON.data(using: .utf8) else {
            throw DomainError.decodingError("Stored curation_settings value is not valid UTF-8.")
        }
        do {
            return try jsonDecoder.decode(CurationSettings.self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode curation_settings JSON: \(error.localizedDescription)")
        }
    }

    private func loadLastSyncedAt() async throws -> Int? {
        guard let setting = try await store.fetchSetting(key: CloudSyncMetadataKey.lastSyncedAt),
              let data = setting.valueJSON.data(using: .utf8) else {
            return nil
        }
        return try? jsonDecoder.decode(Int.self, from: data)
    }

    private func saveLastSyncedAt(_ timestamp: Int) async throws {
        let data = try sortedJSONEncoder.encode(timestamp)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_sync_last_synced_at.")
        }
        try await store.saveSetting(
            key: CloudSyncMetadataKey.lastSyncedAt,
            valueJSON: json,
            updatedAt: timestamp
        )
    }

    private func loadChangeToken() async throws -> Data? {
        guard let setting = try await store.fetchSetting(key: CloudSyncMetadataKey.changeToken),
              let data = setting.valueJSON.data(using: .utf8) else {
            return nil
        }
        let base64 = try jsonDecoder.decode(String.self, from: data)
        guard !base64.isEmpty else { return nil }
        return Data(base64Encoded: base64)
    }

    private func saveChangeToken(_ token: Data) async throws {
        let base64 = token.base64EncodedString()
        let data = try sortedJSONEncoder.encode(base64)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_sync_change_token.")
        }
        try await store.saveSetting(
            key: CloudSyncMetadataKey.changeToken,
            valueJSON: json,
            updatedAt: clock.nowUnix
        )
    }

    private func loadRecordTimestamps() async throws -> [String: Int] {
        guard let setting = try await store.fetchSetting(key: CloudSyncMetadataKey.recordTimestamps),
              let data = setting.valueJSON.data(using: .utf8) else {
            return [:]
        }
        return try jsonDecoder.decode([String: Int].self, from: data)
    }

    private func loadRecordSnapshots() async throws -> [String: CloudSyncRecordEnvelope] {
        guard let setting = try await store.fetchSetting(key: CloudSyncMetadataKey.recordSnapshots),
              let data = setting.valueJSON.data(using: .utf8) else {
            return [:]
        }
        return try CloudKitRecordMapper.decodeEnvelopeDictionaryResiliently(from: data)
    }

    private func persistRecordMetadata(
        timestamps: [String: Int],
        snapshots: [String: CloudSyncRecordEnvelope]
    ) async throws {
        let now = clock.nowUnix

        let tsData = try sortedJSONEncoder.encode(timestamps)
        guard let tsJSON = String(data: tsData, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_sync_record_timestamps.")
        }
        try await store.saveSetting(
            key: CloudSyncMetadataKey.recordTimestamps,
            valueJSON: tsJSON,
            updatedAt: now
        )

        let snapData = try sortedJSONEncoder.encode(snapshots)
        guard let snapJSON = String(data: snapData, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_sync_record_snapshots.")
        }
        try await store.saveSetting(
            key: CloudSyncMetadataKey.recordSnapshots,
            valueJSON: snapJSON,
            updatedAt: now
        )
    }

    private static func wrapSyncError(_ error: Error) -> DomainError {
        if let domainError = error as? DomainError {
            return domainError
        }
        return DomainError.syncError(error.localizedDescription)
    }
}
