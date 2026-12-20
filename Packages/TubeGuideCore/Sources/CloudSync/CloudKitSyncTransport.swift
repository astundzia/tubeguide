import CloudKit
import Foundation
import MachO
import Security
import TubeGuideDomain

/// Checks whether the current process carries the iCloud CloudKit entitlements required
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
        // tvOS/iOS do not expose SecTask APIs. Inspect the main executable's embedded entitlements
        // (__TEXT,__entitlements on Simulator, LC_CODE_SIGNATURE on device) and mobileprovision so
        // unsigned/Simulator or free personal-team builds return `false` instead of crashing with CKException.
        guard let bundleId = Bundle.main.bundleIdentifier, !bundleId.isEmpty else {
            return false
        }
        if let sectionData = readMachOEntitlementsSection() {
            return entitlementsPlistGrantsCloudKit(sectionData, containerIdentifier: containerIdentifier)
        }
        if let executableURL = Bundle.main.executableURL,
           let codeSigPlist = readCodeSignatureEntitlements(fromExecutableURL: executableURL) {
            return entitlementsPlistGrantsCloudKit(codeSigPlist, containerIdentifier: containerIdentifier)
        }
        if let profileURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let profileData = try? Data(contentsOf: profileURL) {
            return mobileProvisionGrantsCloudKit(profileData, containerIdentifier: containerIdentifier)
        }
        return false
        #endif
    }

    /// Reads the `__TEXT,__entitlements` section from the main Mach-O image (used on Simulators
    /// and binaries with embedded XML entitlements).
    internal static func readMachOEntitlementsSection() -> Data? {
        guard let rawHeader = _dyld_get_image_header(0) else { return nil }
        let headerPtr = UnsafeRawPointer(rawHeader).assumingMemoryBound(to: mach_header_64.self)
        guard headerPtr.pointee.magic == MH_MAGIC_64 else { return nil }
        var sectionSize: UInt = 0
        guard let bytes = getsectiondata(headerPtr, "__TEXT", "__entitlements", &sectionSize),
              sectionSize > 0 else {
            return nil
        }
        return Data(bytes: bytes, count: Int(sectionSize))
    }

    /// Parses an XML or binary entitlements property list and verifies that both CloudKit
    /// (`com.apple.developer.icloud-services`) and `containerIdentifier` are granted.
    internal static func entitlementsPlistGrantsCloudKit(
        _ plistData: Data,
        containerIdentifier: String
    ) -> Bool {
        guard let dict = try? PropertyListSerialization.propertyList(
            from: plistData,
            options: [],
            format: nil
        ) as? [String: Any] else {
            return false
        }
        return entitlementsDictionaryGrantsCloudKit(dict, containerIdentifier: containerIdentifier)
    }

    /// Parses an `embedded.mobileprovision` CMS container by locating the embedded `<plist>...</plist>`
    /// payload and inspecting its `Entitlements` dictionary.
    internal static func mobileProvisionGrantsCloudKit(
        _ profileData: Data,
        containerIdentifier: String
    ) -> Bool {
        guard let startTag = "<plist".data(using: .utf8),
              let endTag = "</plist>".data(using: .utf8),
              let startRange = profileData.range(of: startTag),
              let endRange = profileData.range(of: endTag, in: startRange.lowerBound..<profileData.endIndex) else {
            return false
        }
        let plistSlice = profileData[startRange.lowerBound..<endRange.upperBound]
        guard let root = try? PropertyListSerialization.propertyList(
            from: Data(plistSlice),
            options: [],
            format: nil
        ) as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any] else {
            return false
        }
        return entitlementsDictionaryGrantsCloudKit(entitlements, containerIdentifier: containerIdentifier)
    }

    /// Extracts the `CS_MAGIC_EMBEDDED_ENTITLEMENTS` (`0xfade7171`) XML plist blob from a raw
    /// Apple code-signature SuperBlob (`0xfade0cc0`) buffer.
    internal static func extractEntitlementsFromCodeSignature(_ signatureData: Data) -> Data? {
        guard signatureData.count >= 12 else { return nil }
        let superBlobMagic = readBigEndianUInt32(signatureData, offset: 0)
        guard superBlobMagic == 0xFADE_0CC0 else { return nil }
        let blobCount = Int(readBigEndianUInt32(signatureData, offset: 8))
        guard blobCount > 0, blobCount <= 64 else { return nil }

        for idx in 0..<blobCount {
            let indexOffset = 12 + idx * 8
            guard indexOffset + 8 <= signatureData.count else { break }
            let blobOffset = Int(readBigEndianUInt32(signatureData, offset: indexOffset + 4))
            guard blobOffset >= 0, blobOffset + 8 <= signatureData.count else { continue }
            let blobMagic = readBigEndianUInt32(signatureData, offset: blobOffset)
            let blobLength = Int(readBigEndianUInt32(signatureData, offset: blobOffset + 4))
            if blobMagic == 0xFADE_7171,
               blobLength > 8,
               blobOffset + blobLength <= signatureData.count {
                return Data(signatureData[(blobOffset + 8)..<(blobOffset + blobLength)])
            }
        }
        return nil
    }

    private static func readCodeSignatureEntitlements(fromExecutableURL url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: MemoryLayout<mach_header_64>.size),
              headerData.count == MemoryLayout<mach_header_64>.size else {
            return nil
        }
        let magic = headerData.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard magic == MH_MAGIC_64 else { return nil }
        let ncmds = headerData.withUnsafeBytes { $0.load(fromByteOffset: 16, as: UInt32.self) }
        let sizeofcmds = headerData.withUnsafeBytes { $0.load(fromByteOffset: 20, as: UInt32.self) }
        guard ncmds > 0, sizeofcmds > 0, sizeofcmds <= 2 * 1024 * 1024 else { return nil }
        guard let commandsData = try? handle.read(upToCount: Int(sizeofcmds)),
              commandsData.count == Int(sizeofcmds) else {
            return nil
        }

        var cursor = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= commandsData.count else { break }
            let cmd = commandsData.withUnsafeBytes { $0.load(fromByteOffset: cursor, as: UInt32.self) }
            let cmdSize = Int(commandsData.withUnsafeBytes { $0.load(fromByteOffset: cursor + 4, as: UInt32.self) })
            guard cmdSize >= 8, cursor + cmdSize <= commandsData.count else { break }
            if cmd == UInt32(LC_CODE_SIGNATURE), cmdSize >= 16 {
                let dataOffset = UInt64(commandsData.withUnsafeBytes { $0.load(fromByteOffset: cursor + 8, as: UInt32.self) })
                let dataSize = Int(commandsData.withUnsafeBytes { $0.load(fromByteOffset: cursor + 12, as: UInt32.self) })
                guard dataSize > 0, dataSize <= 4 * 1024 * 1024 else { return nil }
                try? handle.seek(toOffset: dataOffset)
                guard let sigData = try? handle.read(upToCount: dataSize),
                      sigData.count == dataSize else {
                    return nil
                }
                return extractEntitlementsFromCodeSignature(sigData)
            }
            cursor += cmdSize
        }
        return nil
    }

    private static func entitlementsDictionaryGrantsCloudKit(
        _ dict: [String: Any],
        containerIdentifier: String
    ) -> Bool {
        let services = (dict["com.apple.developer.icloud-services"] as? [String]) ?? []
        let hasCloudKitService = services.contains {
            $0.caseInsensitiveCompare("CloudKit") == .orderedSame
        }
        guard hasCloudKitService else { return false }
        let containers = (dict["com.apple.developer.icloud-container-identifiers"] as? [String]) ?? []
        return containers.contains(containerIdentifier) || containers.contains("*")
    }

    private static func readBigEndianUInt32(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[data.startIndex + offset]) << 24
        let b1 = UInt32(data[data.startIndex + offset + 1]) << 16
        let b2 = UInt32(data[data.startIndex + offset + 2]) << 8
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return b0 | b1 | b2 | b3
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
    /// FIFO serialization tail ensuring concurrent `pushRecords` and `pullRecords` never interleave
    /// or invalidate an active `CKSyncEngine` mid-operation.
    private var pendingOperationTail: Task<Void, Never>?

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

    internal static func classifyAccountStatus(_ status: CKAccountStatus) -> AccountAvailabilityState {
        switch status {
        case .available:
            return .available
        case .temporarilyUnavailable, .couldNotDetermine:
            return .transientError
        case .noAccount, .restricted:
            return .unavailable
        @unknown default:
            return .transientError
        }
    }

    internal static func isEmptyZoneFetchError(_ error: Error) -> Bool {
        guard let ckError = error as? CKError else { return false }
        return ckError.code == .zoneNotFound || ckError.code == .userDeletedZone
    }

    internal func hasCloudKitEntitlement() -> Bool {
        entitlementCheck(containerIdentifier)
    }

    internal func inspectCachedBackupSummary(mergingWith driveSummary: CloudBackupSummary?) async -> CloudBackupSummary? {
        var allRecords = preservedCachedServerRecords
        if let bridge = delegateBridge {
            for (recordID, record) in await bridge.snapshotCachedServerRecords() {
                allRecords[recordID] = record
            }
        }
        guard !allRecords.isEmpty else { return driveSummary }
        var themeCount = 0
        var watchCount = 0
        var blockedCount = 0
        var hasSettings = false
        var latestAt: Int?
        for record in allRecords.values {
            guard let env = try? mapper.decodeSupportedEnvelope(from: record) else { continue }
            latestAt = max(latestAt ?? env.updatedAt, env.updatedAt)
            guard !env.isDeleted else { continue }
            switch env.payload {
            case .theme: themeCount += 1
            case .watchLedger: watchCount += 1
            case .blockedChannel(_, _, let isBlocked) where isBlocked: blockedCount += 1
            case .settings: hasSettings = true
            default: break
            }
        }
        let mergedUpdatedAt = max(latestAt ?? 0, driveSummary?.lastUpdatedAt ?? 0)
        return CloudBackupSummary(
            backendName: "iCloud CloudKit",
            themeCount: max(themeCount, driveSummary?.themeCount ?? 0),
            watchHistoryCount: max(watchCount, driveSummary?.watchHistoryCount ?? 0),
            blockedChannelCount: max(blockedCount, driveSummary?.blockedChannelCount ?? 0),
            hasSettings: hasSettings || (driveSummary?.hasSettings ?? false),
            hasOAuthClientConfig: driveSummary?.hasOAuthClientConfig ?? false,
            hasSyncedAuthSession: driveSummary?.hasSyncedAuthSession ?? false,
            syncedMediaCookieCount: driveSummary?.syncedMediaCookieCount ?? 0,
            guideSnapshotSlotCount: driveSummary?.guideSnapshotSlotCount ?? 0,
            guideSnapshotGeneratedAt: driveSummary?.guideSnapshotGeneratedAt,
            lastUpdatedAt: mergedUpdatedAt == 0 ? nil : mergedUpdatedAt
        )
    }

    internal func accountAvailabilityState() async -> AccountAvailabilityState {
        guard entitlementCheck(containerIdentifier) else {
            return .unavailable
        }
        do {
            let activeContainer = try resolveContainer()
            let status = try await activeContainer.accountStatus()
            return Self.classifyAccountStatus(status)
        } catch {
            return .transientError
        }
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

    // MARK: - CloudSyncTransport

    public func checkAccountAvailability() async -> Bool {
        await accountAvailabilityState() == .available
    }

    public func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
        try await runSerialized {
            try await self.performPushRecords(records)
        }
    }

    private func performPushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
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

        func clearUnsentStagedState() async {
            await bridge.clearOutgoingEnvelopes(for: stagedRecordIDs)
            engine.state.remove(pendingRecordZoneChanges: pendingZoneChanges)
        }

        for _ in 0..<maxTotalIterations {
            do {
                try await engine.sendChanges(options)
            } catch {
                _ = await absorbConflictWinners(from: bridge)
                await clearUnsentStagedState()
                throw Self.wrapSyncError(error, context: "pushRecords")
            }

            if let sendError = await bridge.takeLastSendError() {
                _ = await absorbConflictWinners(from: bridge)
                await clearUnsentStagedState()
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
            await clearUnsentStagedState()
            throw DomainError.syncError(
                "CloudKit pushRecords left \(remainingForZone.count) pending record(s) unsent in zone '\(mapper.zoneName)'."
            )
        }

        let unsentStagedCount = await bridge.remainingOutgoingCount(for: stagedRecordIDs)
        if unsentStagedCount > 0 {
            await clearUnsentStagedState()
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
        try await runSerialized {
            try await self.performPullRecords(sinceToken: sinceToken)
        }
    }

    private func performPullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?) {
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
            if Self.isEmptyZoneFetchError(error) {
                engine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
                hasQueuedZoneCreation = true
                await bridge.clearCachedServerRecords(inZone: mapper.zoneID)
            } else {
                await invalidateEngineAfterFailedPull()
                throw Self.wrapSyncError(error, context: "pullRecords")
            }
        }

        if let fetchError = await bridge.takeLastFetchError() {
            if Self.isEmptyZoneFetchError(fetchError) {
                engine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
                hasQueuedZoneCreation = true
                await bridge.clearCachedServerRecords(inZone: mapper.zoneID)
            } else {
                await invalidateEngineAfterFailedPull()
                throw Self.wrapSyncError(fetchError, context: "pullRecords")
            }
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
               !envelope.winsLWW(over: existing) {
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
               !envelope.winsLWW(over: existing) {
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

    func clearOutgoingEnvelopes(for recordIDs: [CKRecord.ID]) {
        for recordID in recordIDs {
            outgoingEnvelopes.removeValue(forKey: recordID)
        }
    }

    func clearCachedServerRecords(inZone zoneID: CKRecordZone.ID) {
        cachedServerRecords = cachedServerRecords.filter { $0.key.zoneID != zoneID }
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
            var supersededPending: [CKSyncEngine.PendingRecordZoneChange] = []
            for modification in changes.modifications {
                let record = modification.record
                cachedServerRecords[record.recordID] = record
                // Clear any stale staged outgoing write for this record so an aborted push can never
                // overwrite the freshly fetched server record using its new recordChangeTag.
                if outgoingEnvelopes.removeValue(forKey: record.recordID) != nil {
                    supersededPending.append(.saveRecord(record.recordID))
                }
                do {
                    if let envelope = try mapper.decodeSupportedEnvelope(from: record) {
                        if let existing = fetchedEnvelopesByName[envelope.recordName],
                           !envelope.winsLWW(over: existing) {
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
            if !supersededPending.isEmpty {
                syncEngine.state.remove(pendingRecordZoneChanges: supersededPending)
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
                               localEnvelope.winsLWW(over: serverEnvelope) {
                                // Local change wins unified LWW: re-apply onto server record and retry.
                                retryChanges.append(.saveRecord(serverRecord.recordID))
                            } else {
                                // Server wins unified LWW (or matches identically): drop outgoing local write.
                                outgoingEnvelopes.removeValue(forKey: serverRecord.recordID)
                                if localEnvelope != serverEnvelope {
                                    if let existing = conflictWinningServerEnvelopesByName[serverEnvelope.recordName],
                                       !serverEnvelope.winsLWW(over: existing) {
                                        // Keep winning buffered server envelope.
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
                if CloudKitSyncTransport.isEmptyZoneFetchError(error) {
                    // Brand-new iCloud account or purged zone: treat as empty zone and re-queue
                    // zone creation so initial pull succeeds and subsequent push creates the zone.
                    cachedServerRecords = cachedServerRecords.filter { $0.key.zoneID != didFetchZone.zoneID }
                    syncEngine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
                } else {
                    lastFetchError = error
                }
            }

        case .fetchedDatabaseChanges(let dbChanges):
            for deletion in dbChanges.deletions where deletion.zoneID == mapper.zoneID {
                cachedServerRecords = cachedServerRecords.filter { $0.key.zoneID != deletion.zoneID }
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(mapper.makeRecordZone())])
            }

        case .willFetchChanges,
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
