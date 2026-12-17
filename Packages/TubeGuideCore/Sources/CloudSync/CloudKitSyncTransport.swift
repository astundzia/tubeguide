import CloudKit
import Foundation
import Security
import TubeGuideDomain

/// Checks whether the current process carries the macOS iCloud CloudKit entitlements required
/// to instantiate `CKContainer(identifier:)` safely without triggering an uncaught Obj-C exception.
internal enum CloudKitEntitlementChecker {
    static func hasCloudKitEntitlement(
        containerIdentifier: String = ConfigConstants.cloudKitContainerId
    ) -> Bool {
        hasPrivateContainerEntitlement(containerIdentifier: containerIdentifier)
    }

    static func hasPrivateContainerEntitlement(containerIdentifier: String) -> Bool {
        #if os(macOS)
        // CloudKit requires an app bundle identifier; CLI and swift-test runners lack one.
        guard let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty else {
            return false
        }
        guard let task = SecTaskCreateFromSelf(nil) else {
            return false
        }

        let servicesValue = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-services" as CFString,
            nil
        )
        let services = (servicesValue as? [String]) ?? []
        let hasCloudKitService = services.contains {
            $0.caseInsensitiveCompare("CloudKit") == .orderedSame
        }
        guard hasCloudKitService else {
            return false
        }

        let containersValue = SecTaskCopyValueForEntitlement(
            task,
            "com.apple.developer.icloud-container-identifiers" as CFString,
            nil
        )
        let containers = (containersValue as? [String]) ?? []
        return containers.contains(containerIdentifier) || containers.contains("*")
        #else
        // tvOS/iOS apps run inside signed containers and do not expose SecTask APIs;
        // defer directly to the signed CloudKit container.
        _ = containerIdentifier
        return true
        #endif
    }
}

/// Production macOS private CloudKit transport powered by `CKContainer` and `CKSyncEngine`.
///
/// The `CKContainer` and `CKSyncEngine` are instantiated **lazily** on demand only after verifying
/// that the process is signed with the required iCloud CloudKit entitlements. In unsigned local
/// development builds or `swift test` runs without entitlements, `checkAccountAvailability()`
/// cleanly returns `false` and push/pull operations throw `DomainError.syncError` without ever
/// invoking `CKContainer(identifier:)` or raising an Objective-C exception.
public actor CloudKitSyncTransport: CloudSyncTransport {
    internal enum AccountAvailabilityState: Sendable, Equatable {
        case available
        case unavailable
        case transientError
    }

    public let containerIdentifier: String
    public let mapper: CloudKitRecordMapper

    private let entitlementCheck: @Sendable (String) -> Bool
    private var container: CKContainer?
    private var syncEngine: CKSyncEngine?
    private var delegateBridge: SyncEngineDelegateBridge?
    private var hasQueuedZoneCreation: Bool = false
    /// Exact serialized token representing `syncEngine`'s position after the last successful pull.
    private var lastCommittedPullTokenData: Data?
    private var hasCompletedPullOnCurrentEngine: Bool = false
    /// Preserved server records across engine resets so change tags survive transient pull errors.
    private var preservedCachedServerRecords: [CKRecord.ID: CKRecord] = [:]
    /// Server-winning LWW conflict records captured during `pushRecords`, preserved across engine
    /// re-hydration and delivered on the next successful `pullRecords`.
    private var pendingConflictWinnersByName: [String: CloudSyncRecordEnvelope] = [:]

    public init(
        containerIdentifier: String = ConfigConstants.cloudKitContainerId,
        zoneName: String = CloudKitRecordMapper.defaultZoneName
    ) {
        self.containerIdentifier = containerIdentifier
        self.mapper = CloudKitRecordMapper(
            containerIdentifier: containerIdentifier,
            zoneName: zoneName
        )
        self.entitlementCheck = CloudKitEntitlementChecker.hasPrivateContainerEntitlement
    }

    internal init(
        containerIdentifier: String = ConfigConstants.cloudKitContainerId,
        zoneName: String = CloudKitRecordMapper.defaultZoneName,
        entitlementCheck: @escaping @Sendable (String) -> Bool
    ) {
        self.containerIdentifier = containerIdentifier
        self.mapper = CloudKitRecordMapper(
            containerIdentifier: containerIdentifier,
            zoneName: zoneName
        )
        self.entitlementCheck = entitlementCheck
    }

    internal func hasCloudKitEntitlement() -> Bool {
        entitlementCheck(containerIdentifier)
    }

    internal func accountAvailabilityState() async -> AccountAvailabilityState {
        guard entitlementCheck(containerIdentifier) else {
            return .unavailable
        }
        do {
            let activeContainer = try resolveContainer()
            let status = try await activeContainer.accountStatus()
            return status == .available ? .available : .unavailable
        } catch {
            return .transientError
        }
    }

    // MARK: - CloudSyncTransport

    public func checkAccountAvailability() async -> Bool {
        await accountAvailabilityState() == .available
    }

    public func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
        guard entitlementCheck(containerIdentifier) else {
            throw DomainError.syncError(
                "iCloud CloudKit entitlement is unavailable for container '\(containerIdentifier)'."
            )
        }
        guard !records.isEmpty else { return }

        let (engine, bridge) = try await resolveSyncEngineForPush()

        if !hasQueuedZoneCreation {
            engine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
            hasQueuedZoneCreation = true
        }

        _ = await bridge.takeLastSendError()

        var pendingZoneChanges: [CKSyncEngine.PendingRecordZoneChange] = []
        var stagedRecordIDs: [CKRecord.ID] = []
        pendingZoneChanges.reserveCapacity(records.count)
        stagedRecordIDs.reserveCapacity(records.count)

        for envelope in records {
            let recordID = mapper.recordID(for: envelope)
            await bridge.stageOutgoingEnvelope(envelope, for: recordID)
            pendingZoneChanges.append(.saveRecord(recordID))
            stagedRecordIDs.append(recordID)
        }

        engine.state.add(pendingRecordZoneChanges: pendingZoneChanges)

        let options = CKSyncEngine.SendChangesOptions(scope: .zoneIDs([mapper.zoneID]))
        let maxTotalIterations = max(16, (records.count / 50) + 10)
        let maxConsecutiveStalls = 3
        var consecutiveStalls = 0
        var previousRemainingCount = Int.max

        for _ in 0..<maxTotalIterations {
            do {
                try await engine.sendChanges(options)
            } catch {
                _ = await absorbConflictWinners(from: bridge)
                throw Self.wrapSyncError(error, context: "pushRecords")
            }

            if let sendError = await bridge.takeLastSendError() {
                _ = await absorbConflictWinners(from: bridge)
                throw Self.wrapSyncError(sendError, context: "pushRecords")
            }

            let remainingForZone = engine.state.pendingRecordZoneChanges.filter {
                options.scope.contains($0)
            }
            if remainingForZone.isEmpty {
                break
            }

            if remainingForZone.count < previousRemainingCount {
                previousRemainingCount = remainingForZone.count
                consecutiveStalls = 0
            } else {
                consecutiveStalls += 1
                if consecutiveStalls >= maxConsecutiveStalls {
                    break
                }
            }
        }

        let conflictWinnersCount = await absorbConflictWinners(from: bridge)

        let remainingForZone = engine.state.pendingRecordZoneChanges.filter {
            options.scope.contains($0)
        }
        if !remainingForZone.isEmpty {
            throw DomainError.syncError(
                "CloudKit pushRecords left \(remainingForZone.count) pending record(s) unsent in zone '\(mapper.zoneName)'."
            )
        }

        let unsentStagedCount = await bridge.remainingOutgoingCount(for: stagedRecordIDs)
        if unsentStagedCount > 0 {
            throw DomainError.syncError(
                "CloudKit pushRecords did not confirm delivery of \(unsentStagedCount) record(s) in zone '\(mapper.zoneName)'."
            )
        }

        if conflictWinnersCount > 0 {
            throw DomainError.syncError(
                "CloudKit server held newer versions for \(conflictWinnersCount) conflicting record(s); pull remote changes before retrying."
            )
        }
    }

    public func pullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?) {
        guard entitlementCheck(containerIdentifier) else {
            throw DomainError.syncError(
                "iCloud CloudKit entitlement is unavailable for container '\(containerIdentifier)'."
            )
        }

        let (engine, bridge) = try await resolveSyncEngineForPull(sinceToken: sinceToken)

        if !hasQueuedZoneCreation {
            engine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
            hasQueuedZoneCreation = true
        }

        _ = await bridge.takeLastFetchError()

        do {
            let options = CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([mapper.zoneID]))
            try await engine.fetchChanges(options)
        } catch {
            await invalidateEngineAfterFailedPull()
            throw Self.wrapSyncError(error, context: "pullRecords")
        }

        if let fetchError = await bridge.takeLastFetchError() {
            await invalidateEngineAfterFailedPull()
            throw Self.wrapSyncError(fetchError, context: "pullRecords")
        }

        let fetchedEnvelopes = await bridge.drainFetchedEnvelopes()
        let nextToken: Data?
        do {
            nextToken = try await bridge.serializedStateToken()
        } catch {
            await invalidateEngineAfterFailedPull()
            throw Self.wrapSyncError(error, context: "pullRecords")
        }

        var mergedByName = pendingConflictWinnersByName
        for envelope in fetchedEnvelopes {
            if let existing = mergedByName[envelope.recordName],
               existing.updatedAt > envelope.updatedAt {
                continue
            }
            mergedByName[envelope.recordName] = envelope
        }

        pendingConflictWinnersByName.removeAll()
        lastCommittedPullTokenData = nextToken
        hasCompletedPullOnCurrentEngine = true

        let sortedEnvelopes = mergedByName.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.recordName < rhs.recordName
        }

        return (records: sortedEnvelopes, nextToken: nextToken)
    }

    // MARK: - Lazy CloudKit Container & CKSyncEngine Lifecycle

    private func resolveContainer() throws -> CKContainer {
        guard entitlementCheck(containerIdentifier) else {
            throw DomainError.syncError(
                "iCloud CloudKit entitlement is unavailable for container '\(containerIdentifier)'."
            )
        }
        if let existing = container {
            return existing
        }
        let created = CKContainer(identifier: containerIdentifier)
        container = created
        return created
    }

    private func resolveSyncEngineForPush() async throws -> (CKSyncEngine, SyncEngineDelegateBridge) {
        if let existingEngine = syncEngine, let existingBridge = delegateBridge {
            return (existingEngine, existingBridge)
        }
        return try await recreateSyncEngine(stateToken: lastCommittedPullTokenData)
    }

    private func resolveSyncEngineForPull(
        sinceToken: Data?
    ) async throws -> (CKSyncEngine, SyncEngineDelegateBridge) {
        // Reuse the live CKSyncEngine ONLY when it already matches the exact token the caller passed.
        // Whenever `sinceToken == nil` (e.g. `restoreFromRemote()`) or differs from our last committed
        // token (e.g. caller failed to apply records to SQLite and retried with an older token),
        // cancel and reinitialize CKSyncEngine from `sinceToken` so no records are skipped.
        if let existingEngine = syncEngine,
           let existingBridge = delegateBridge,
           hasCompletedPullOnCurrentEngine,
           let sinceToken,
           sinceToken == lastCommittedPullTokenData {
            return (existingEngine, existingBridge)
        }
        return try await recreateSyncEngine(stateToken: sinceToken)
    }

    private func recreateSyncEngine(
        stateToken: Data?
    ) async throws -> (CKSyncEngine, SyncEngineDelegateBridge) {
        let activeContainer = try resolveContainer()

        if let existingEngine = syncEngine, let existingBridge = delegateBridge {
            _ = await absorbConflictWinners(from: existingBridge)
            let snapshot = await existingBridge.snapshotCachedServerRecords()
            for (recordID, record) in snapshot {
                preservedCachedServerRecords[recordID] = record
            }
            await existingEngine.cancelOperations()
        }

        let stateSerialization: CKSyncEngine.State.Serialization?
        if let stateToken {
            do {
                stateSerialization = try JSONDecoder().decode(
                    CKSyncEngine.State.Serialization.self,
                    from: stateToken
                )
            } catch {
                // Corrupt or incompatible token: start fresh with nil serialization.
                stateSerialization = nil
            }
        } else {
            stateSerialization = nil
        }

        let bridge = SyncEngineDelegateBridge(
            mapper: mapper,
            initialStateSerialization: stateSerialization,
            initialCachedServerRecords: preservedCachedServerRecords
        )
        var configuration = CKSyncEngine.Configuration(
            database: activeContainer.privateCloudDatabase,
            stateSerialization: stateSerialization,
            delegate: bridge
        )
        configuration.automaticallySync = false

        let engine = CKSyncEngine(configuration)
        self.delegateBridge = bridge
        self.syncEngine = engine
        self.hasQueuedZoneCreation = false
        self.hasCompletedPullOnCurrentEngine = false
        self.lastCommittedPullTokenData = nil
        return (engine, bridge)
    }

    private func invalidateEngineAfterFailedPull() async {
        if let existingEngine = syncEngine, let existingBridge = delegateBridge {
            _ = await absorbConflictWinners(from: existingBridge)
            let snapshot = await existingBridge.snapshotCachedServerRecords()
            for (recordID, record) in snapshot {
                preservedCachedServerRecords[recordID] = record
            }
            await existingEngine.cancelOperations()
        }
        self.syncEngine = nil
        self.delegateBridge = nil
        self.hasQueuedZoneCreation = false
        self.hasCompletedPullOnCurrentEngine = false
        self.lastCommittedPullTokenData = nil
    }

    @discardableResult
    private func absorbConflictWinners(from bridge: SyncEngineDelegateBridge) async -> Int {
        let winners = await bridge.drainConflictWinningServerEnvelopes()
        for envelope in winners {
            if let existing = pendingConflictWinnersByName[envelope.recordName],
               existing.updatedAt > envelope.updatedAt {
                continue
            }
            pendingConflictWinnersByName[envelope.recordName] = envelope
        }
        return winners.count
    }

    private static func wrapSyncError(_ error: Error, context: String) -> DomainError {
        if let domainError = error as? DomainError {
            return domainError
        }
        return DomainError.syncError("CloudKit \(context) failed: \(error.localizedDescription)")
    }
}

// MARK: - CKSyncEngineDelegate Bridge

/// Actor-isolated `CKSyncEngineDelegate` managing outgoing record batches, server conflict
/// resolution (LWW), incoming record buffering, and state serialization persistence.
private actor SyncEngineDelegateBridge: CKSyncEngineDelegate {
    private let mapper: CloudKitRecordMapper
    private var latestStateSerialization: CKSyncEngine.State.Serialization?
    private var outgoingEnvelopes: [CKRecord.ID: CloudSyncRecordEnvelope] = [:]
    private var cachedServerRecords: [CKRecord.ID: CKRecord] = [:]
    private var fetchedEnvelopesByName: [String: CloudSyncRecordEnvelope] = [:]
    private var conflictWinningServerEnvelopesByName: [String: CloudSyncRecordEnvelope] = [:]
    private var lastSendError: Error?
    private var lastFetchError: Error?

    init(
        mapper: CloudKitRecordMapper,
        initialStateSerialization: CKSyncEngine.State.Serialization?,
        initialCachedServerRecords: [CKRecord.ID: CKRecord]
    ) {
        self.mapper = mapper
        self.latestStateSerialization = initialStateSerialization
        self.cachedServerRecords = initialCachedServerRecords
    }

    func snapshotCachedServerRecords() -> [CKRecord.ID: CKRecord] {
        cachedServerRecords
    }

    func stageOutgoingEnvelope(_ envelope: CloudSyncRecordEnvelope, for recordID: CKRecord.ID) {
        outgoingEnvelopes[recordID] = envelope
    }

    func remainingOutgoingCount(for recordIDs: [CKRecord.ID]) -> Int {
        var count = 0
        for recordID in recordIDs where outgoingEnvelopes[recordID] != nil {
            count += 1
        }
        return count
    }

    func drainFetchedEnvelopes() -> [CloudSyncRecordEnvelope] {
        let envelopes = fetchedEnvelopesByName.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.recordName < rhs.recordName
        }
        fetchedEnvelopesByName.removeAll()
        return envelopes
    }

    func drainConflictWinningServerEnvelopes() -> [CloudSyncRecordEnvelope] {
        let envelopes = conflictWinningServerEnvelopesByName.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.recordName < rhs.recordName
        }
        conflictWinningServerEnvelopesByName.removeAll()
        return envelopes
    }

    func serializedStateToken() throws -> Data? {
        guard let latestStateSerialization else { return nil }
        do {
            return try JSONEncoder().encode(latestStateSerialization)
        } catch {
            throw DomainError.syncError(
                "Failed to serialize CKSyncEngine state token: \(error.localizedDescription)"
            )
        }
    }

    func takeLastSendError() -> Error? {
        let error = lastSendError
        lastSendError = nil
        return error
    }

    func takeLastFetchError() -> Error? {
        let error = lastFetchError
        lastFetchError = nil
        return error
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            latestStateSerialization = update.stateSerialization

        case .accountChange(let accountChange):
            switch accountChange.changeType {
            case .signOut, .switchAccounts:
                outgoingEnvelopes.removeAll()
                cachedServerRecords.removeAll()
                fetchedEnvelopesByName.removeAll()
                conflictWinningServerEnvelopesByName.removeAll()
            case .signIn:
                break
            @unknown default:
                break
            }

        case .fetchedRecordZoneChanges(let changes):
            for modification in changes.modifications {
                let record = modification.record
                cachedServerRecords[record.recordID] = record
                do {
                    if let envelope = try mapper.decodeSupportedEnvelope(from: record) {
                        if let existing = fetchedEnvelopesByName[envelope.recordName],
                           existing.updatedAt > envelope.updatedAt {
                            continue
                        }
                        fetchedEnvelopesByName[envelope.recordName] = envelope
                    }
                    // nil indicates an unsupported future recordType or schemaVersion; skip cleanly.
                } catch {
                    // Record corrupt v1 decode failures so pullRecords throws instead of advancing
                    // the change token past unreadable records.
                    if lastFetchError == nil {
                        lastFetchError = error
                    }
                }
            }

        case .sentRecordZoneChanges(let sent):
            for saved in sent.savedRecords {
                cachedServerRecords[saved.recordID] = saved
                outgoingEnvelopes.removeValue(forKey: saved.recordID)
            }

            var retryChanges: [CKSyncEngine.PendingRecordZoneChange] = []
            for failed in sent.failedRecordSaves {
                switch failed.error.code {
                case .serverRecordChanged:
                    guard let serverRecord = failed.error.serverRecord else {
                        lastSendError = failed.error
                        continue
                    }
                    cachedServerRecords[serverRecord.recordID] = serverRecord
                    let localEnvelope = outgoingEnvelopes[serverRecord.recordID]

                    do {
                        if let serverEnvelope = try mapper.decodeSupportedEnvelope(from: serverRecord) {
                            if let localEnvelope,
                               localEnvelope.updatedAt > serverEnvelope.updatedAt {
                                // Local change is strictly newer: re-apply onto server record and retry.
                                retryChanges.append(.saveRecord(serverRecord.recordID))
                            } else {
                                // Server wins LWW (or matches identically): drop outgoing local write.
                                outgoingEnvelopes.removeValue(forKey: serverRecord.recordID)
                                if localEnvelope != serverEnvelope {
                                    if let existing = conflictWinningServerEnvelopesByName[serverEnvelope.recordName],
                                       existing.updatedAt > serverEnvelope.updatedAt {
                                        // Keep strictly newer buffered server winner.
                                    } else {
                                        conflictWinningServerEnvelopesByName[serverEnvelope.recordName] = serverEnvelope
                                    }
                                }
                            }
                        } else {
                            // Server record uses a newer schemaVersion or unknown future recordType:
                            // never downgrade or overwrite it from an older build.
                            outgoingEnvelopes.removeValue(forKey: serverRecord.recordID)
                        }
                    } catch {
                        // Server record is unreadable; re-apply our valid local envelope onto it.
                        retryChanges.append(.saveRecord(serverRecord.recordID))
                    }

                case .zoneNotFound:
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
                    retryChanges.append(.saveRecord(failed.record.recordID))

                case .unknownItem:
                    cachedServerRecords.removeValue(forKey: failed.record.recordID)
                    retryChanges.append(.saveRecord(failed.record.recordID))

                default:
                    lastSendError = failed.error
                }
            }

            if !retryChanges.isEmpty {
                syncEngine.state.add(pendingRecordZoneChanges: retryChanges)
            }

        case .sentDatabaseChanges(let sentDB):
            if let firstZoneFailure = sentDB.failedZoneSaves.first {
                lastSendError = firstZoneFailure.error
            }

        case .didFetchRecordZoneChanges(let didFetchZone):
            if let error = didFetchZone.error {
                lastFetchError = error
            }

        case .fetchedDatabaseChanges,
             .willFetchChanges,
             .willFetchRecordZoneChanges,
             .didFetchChanges,
             .willSendChanges,
             .didSendChanges:
            break

        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext,
        syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let scope = context.options.scope
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        guard !pending.isEmpty else { return nil }

        // Prune orphaned saveRecord changes that no longer have a staged outgoing envelope
        // so they cannot stay stuck in pendingRecordZoneChanges forever.
        var orphaned: [CKSyncEngine.PendingRecordZoneChange] = []
        var validPending: [CKSyncEngine.PendingRecordZoneChange] = []
        for change in pending {
            switch change {
            case .saveRecord(let recordID):
                if outgoingEnvelopes[recordID] == nil {
                    orphaned.append(change)
                } else {
                    validPending.append(change)
                }
            default:
                validPending.append(change)
            }
        }
        if !orphaned.isEmpty {
            syncEngine.state.remove(pendingRecordZoneChanges: orphaned)
        }
        guard !validPending.isEmpty else { return nil }

        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: validPending) { recordID in
            await self.buildRecordForSend(recordID: recordID, syncEngine: syncEngine)
        }
    }

    private func buildRecordForSend(
        recordID: CKRecord.ID,
        syncEngine: CKSyncEngine
    ) -> CKRecord? {
        guard let envelope = outgoingEnvelopes[recordID] else {
            syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(recordID)])
            return nil
        }

        if let baseRecord = cachedServerRecords[recordID],
           baseRecord.recordType == envelope.recordType {
            do {
                try mapper.populate(baseRecord, from: envelope)
                return baseRecord
            } catch {
                lastSendError = error
                return nil
            }
        }

        do {
            return try mapper.makeCKRecord(from: envelope)
        } catch {
            lastSendError = error
            return nil
        }
    }
}
