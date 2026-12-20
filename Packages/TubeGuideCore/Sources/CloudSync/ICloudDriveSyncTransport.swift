import CryptoKit
import Darwin
import Foundation
import Security
import TubeGuideDomain

// MARK: - Remote Backup Summary

/// Lightweight snapshot summarizing existing TubeGuide data stored in iCloud,
/// surfaced during initial setup so a new Mac can choose to restore from iCloud.
public struct CloudBackupSummary: Sendable, Codable, Equatable {
    public var backendName: String
    public var themeCount: Int
    public var watchHistoryCount: Int
    public var blockedChannelCount: Int
    public var hasSettings: Bool
    public var hasOAuthClientConfig: Bool
    public var hasSyncedAuthSession: Bool
    public var syncedMediaCookieCount: Int
    public var guideSnapshotSlotCount: Int
    public var guideSnapshotGeneratedAt: Int?
    public var lastUpdatedAt: Int?

    public init(
        backendName: String,
        themeCount: Int = 0,
        watchHistoryCount: Int = 0,
        blockedChannelCount: Int = 0,
        hasSettings: Bool = false,
        hasOAuthClientConfig: Bool = false,
        hasSyncedAuthSession: Bool = false,
        syncedMediaCookieCount: Int = 0,
        guideSnapshotSlotCount: Int = 0,
        guideSnapshotGeneratedAt: Int? = nil,
        lastUpdatedAt: Int? = nil
    ) {
        self.backendName = backendName
        self.themeCount = themeCount
        self.watchHistoryCount = watchHistoryCount
        self.blockedChannelCount = blockedChannelCount
        self.hasSettings = hasSettings
        self.hasOAuthClientConfig = hasOAuthClientConfig
        self.hasSyncedAuthSession = hasSyncedAuthSession
        self.syncedMediaCookieCount = syncedMediaCookieCount
        self.guideSnapshotSlotCount = guideSnapshotSlotCount
        self.guideSnapshotGeneratedAt = guideSnapshotGeneratedAt
        self.lastUpdatedAt = lastUpdatedAt
    }

    public var hasRestorableData: Bool {
        themeCount > 0 || watchHistoryCount > 0 || blockedChannelCount > 0 || hasSettings || hasOAuthClientConfig || hasSyncedAuthSession || guideSnapshotSlotCount > 0
    }

    public var compactDescription: String {
        var parts: [String] = []
        if themeCount > 0 {
            parts.append("\(themeCount) \(themeCount == 1 ? "theme" : "themes")")
        }
        if guideSnapshotSlotCount > 0 {
            parts.append("\(guideSnapshotSlotCount) live guide \(guideSnapshotSlotCount == 1 ? "slot" : "slots")")
        }
        if watchHistoryCount > 0 {
            parts.append("\(watchHistoryCount) watched \(watchHistoryCount == 1 ? "video" : "videos")")
        }
        if blockedChannelCount > 0 {
            parts.append("\(blockedChannelCount) blocked \(blockedChannelCount == 1 ? "channel" : "channels")")
        }
        if hasSyncedAuthSession {
            parts.append("Google & YouTube Sign-In")
        } else if hasOAuthClientConfig {
            parts.append("OAuth Client Config")
        }
        if parts.isEmpty && hasSettings {
            parts.append("Saved preferences")
        }
        return parts.isEmpty ? "Empty iCloud container" : parts.joined(separator: " • ")
    }
}

/// Optional Google Desktop ("installed app") OAuth client metadata (`client_id` and optional
/// `client_secret`) synced to private iCloud Drive (`oauth-client-v1.json`) with `0600`
/// owner-only POSIX permissions so restoring on a second Mac skips re-importing
/// `client_secret_*.json`.
public struct CloudSyncedOAuthClient: Sendable, Codable, Equatable {
    public var clientId: String
    public var clientSecret: String?
    public var updatedAt: Int

    public init(clientId: String, clientSecret: String? = nil, updatedAt: Int) {
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.updatedAt = updatedAt
    }
}

/// Optional user-enabled Google OAuth token & YouTube WebKit session cookie bundle synced
/// per-device (`auth-sessions/<deviceId>.json`) in private iCloud Drive with strict `0600`
/// owner-only POSIX permissions so a second Mac on the same Apple ID can sign in automatically
/// with 1 click.
public struct CloudSyncedAuthSession: Sendable, Codable, Equatable {
    public static let currentSchemaVersion: Int = 1

    public var schemaVersion: Int
    public var sourceDeviceId: String
    public var updatedAt: Int
    public var oauthTokens: OAuthTokenSet?
    public var mediaCookies: [SyncedHTTPCookie]

    public init(
        schemaVersion: Int = CloudSyncedAuthSession.currentSchemaVersion,
        sourceDeviceId: String,
        updatedAt: Int,
        oauthTokens: OAuthTokenSet? = nil,
        mediaCookies: [SyncedHTTPCookie] = []
    ) {
        self.schemaVersion = schemaVersion
        self.sourceDeviceId = sourceDeviceId
        self.updatedAt = updatedAt
        self.oauthTokens = oauthTokens
        self.mediaCookies = mediaCookies
    }

    public var hasAnyCredentials: Bool {
        oauthTokens != nil || !mediaCookies.isEmpty
    }
}

// MARK: - iCloud Drive Sync Transport (Zero-Entitlement Multi-Mac Sync)

/// Private iCloud Drive (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync`)
/// transport implementing `CloudSyncTransport` with per-device atomic JSON ledgers coordinated
/// via `NSFileCoordinator` on a dedicated background queue (off Swift's cooperative thread pool).
///
/// Works on both Apple-Developer-signed and ad-hoc locally-signed macOS builds whenever the
/// user is signed into iCloud Drive, with zero cross-device file-write conflicts because each
/// Mac only writes its own `devices/<deviceId>.json` ledger and reads/merges all peer ledgers
/// using Last-Write-Wins (LWW) by `updatedAt`.
public actor ICloudDriveSyncTransport: CloudSyncTransport, GuideSnapshotTransporting {
    public static let backendDisplayName = "iCloud Drive (TubeGuide)"
    private static let deviceIDDefaultsKey = "com.astundzia.tubeguide.icloud_sync_device_id"
    private static let deviceHardwareHashDefaultsKey = "com.astundzia.tubeguide.icloud_sync_device_hw_hash"

    /// Dedicated bounded-concurrency queue for blocking `NSFileCoordinator` and ubiquitous I/O
    /// so Swift Concurrency's cooperative pool is never stalled and a single hung File Provider
    /// dataless file cannot head-of-line block unrelated reads/writes.
    private static let fileCoordinationQueue = DispatchQueue(
        label: "com.astundzia.tubeguide.icloud-drive-coordinator",
        qos: .utility,
        attributes: .concurrent
    )
    private static let fileCoordinationConcurrencyLimit = DispatchSemaphore(value: 4)
    private static let fileCoordinationTimeoutSec: TimeInterval = 8.0
    private static let authSessionKeychainService = "com.astundzia.tubeguide.icloud-auth-sync"
    private static let authSessionKeychainAccount = "auth-session-master-key-v1"

    private struct EncryptedAuthSessionEnvelope: Sendable, Codable {
        static let formatIdentifier = "tg-auth-aesgcm-v2"

        var format: String
        var sourceDeviceId: String
        var saltBase64: String
        var combinedBase64: String
    }

    private struct DeviceLedgerFile: Sendable, Codable {
        static let currentSchemaVersion: Int = 1

        var schemaVersion: Int
        var deviceId: String
        var revision: UInt64
        var updatedAt: Int
        var envelopesByRecordName: [String: CloudSyncRecordEnvelope]
        /// Future-schema or unrecognized record entries preserved verbatim when re-writing own ledger.
        var preservedRawEntries: [String: AnyCodableJSON]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case deviceId
            case revision
            case updatedAt
            case envelopesByRecordName
        }

        init(
            schemaVersion: Int = DeviceLedgerFile.currentSchemaVersion,
            deviceId: String,
            revision: UInt64,
            updatedAt: Int,
            envelopesByRecordName: [String: CloudSyncRecordEnvelope],
            preservedRawEntries: [String: AnyCodableJSON] = [:]
        ) {
            self.schemaVersion = schemaVersion
            self.deviceId = deviceId
            self.revision = revision
            self.updatedAt = updatedAt
            self.envelopesByRecordName = envelopesByRecordName
            self.preservedRawEntries = preservedRawEntries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let parsedVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
                ?? Self.currentSchemaVersion
            guard parsedVersion >= 1 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .schemaVersion,
                    in: container,
                    debugDescription: "Invalid DeviceLedgerFile schemaVersion \(parsedVersion)."
                )
            }
            self.schemaVersion = parsedVersion
            self.deviceId = try container.decode(String.self, forKey: .deviceId)
            self.revision = try container.decode(UInt64.self, forKey: .revision)
            self.updatedAt = try container.decode(Int.self, forKey: .updatedAt)

            // Decode each envelope independently so a single future-schema or corrupt record
            // inside a peer ledger never drops the entire ledger.
            let rawBoxes = try container.decode(
                [String: LossyCloudSyncEnvelopeBox].self,
                forKey: .envelopesByRecordName
            )
            var decoded: [String: CloudSyncRecordEnvelope] = [:]
            var preserved: [String: AnyCodableJSON] = [:]
            decoded.reserveCapacity(rawBoxes.count)
            for (recordName, box) in rawBoxes {
                if let envelope = box.envelope {
                    decoded[recordName] = envelope
                } else if let rawJSON = box.rawJSON {
                    preserved[recordName] = rawJSON
                }
            }
            self.envelopesByRecordName = decoded
            self.preservedRawEntries = preserved
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(schemaVersion, forKey: .schemaVersion)
            try container.encode(deviceId, forKey: .deviceId)
            try container.encode(revision, forKey: .revision)
            try container.encode(updatedAt, forKey: .updatedAt)
            var envelopesContainer = container.nestedContainer(
                keyedBy: DynamicCodingKey.self,
                forKey: .envelopesByRecordName
            )
            for (key, rawJSON) in preservedRawEntries where envelopesByRecordName[key] == nil {
                try envelopesContainer.encode(rawJSON, forKey: DynamicCodingKey(unchecked: key))
            }
            for (key, envelope) in envelopesByRecordName {
                try envelopesContainer.encode(envelope, forKey: DynamicCodingKey(unchecked: key))
            }
        }
    }

    private struct DriveChangeToken: Sendable, Codable {
        var seenRevisionsByDevice: [String: UInt64]
    }

    private struct MediaCatalogSidecarMetadata: Sendable, Codable, Equatable {
        var schemaVersion: Int
        var deviceId: String
        var revision: UInt64
        var updatedAt: Int
        var contentHash: String
    }

    private let syncDirectoryURL: URL
    private let availabilityProbeURL: URL
    private let usesDefaultICloudDriveRoot: Bool
    private let deviceId: String
    private let authSessionKeyProvider: (@Sendable () throws -> SymmetricKey)?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var highestKnownLedgerRevision: UInt64 = 0
    private var highestKnownSnapshotRevision: UInt64 = 0
    private var highestKnownCatalogRevision: UInt64 = 0

    /// Default base directory used for iCloud Drive resolution on macOS (`~`) or
    /// fallback caches storage on non-macOS Apple platforms (tvOS/iOS).
    public static func defaultBaseDirectoryURL() -> URL {
        #if os(macOS)
        return FileManager.default.homeDirectoryForCurrentUser
        #else
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        #endif
    }

    /// Default macOS iCloud Drive container root (`~/Library/Mobile Documents/com~apple~CloudDocs`).
    public static func defaultICloudDriveRootURL(
        homeDirectory: URL = ICloudDriveSyncTransport.defaultBaseDirectoryURL()
    ) -> URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Mobile Documents", isDirectory: true)
            .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
    }

    /// Default TubeGuide sync directory inside iCloud Drive.
    public static func defaultSyncDirectoryURL(
        homeDirectory: URL = ICloudDriveSyncTransport.defaultBaseDirectoryURL()
    ) -> URL {
        defaultICloudDriveRootURL(homeDirectory: homeDirectory)
            .appendingPathComponent("TubeGuide", isDirectory: true)
            .appendingPathComponent("CloudSync", isDirectory: true)
    }

    /// Creates a production iCloud Drive transport backed by macOS's ubiquitous CloudDocs folder.
    public init(
        homeDirectory: URL = ICloudDriveSyncTransport.defaultBaseDirectoryURL(),
        deviceId: String? = nil,
        authSessionKeyProvider: (@Sendable () throws -> SymmetricKey)? = nil
    ) {
        let cloudDocsRoot = Self.defaultICloudDriveRootURL(homeDirectory: homeDirectory)
        self.availabilityProbeURL = cloudDocsRoot
        self.syncDirectoryURL = Self.defaultSyncDirectoryURL(homeDirectory: homeDirectory)
        self.usesDefaultICloudDriveRoot = true
        self.deviceId = deviceId ?? Self.resolveStableDeviceID()
        self.authSessionKeyProvider = authSessionKeyProvider
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    /// Creates a transport targeting a custom directory (used by deterministic offline unit tests).
    public init(
        customSyncDirectoryURL: URL,
        availabilityProbeURL: URL? = nil,
        deviceId: String,
        authSessionKeyProvider: (@Sendable () throws -> SymmetricKey)? = nil
    ) {
        self.syncDirectoryURL = customSyncDirectoryURL
        self.availabilityProbeURL = availabilityProbeURL ?? customSyncDirectoryURL
        self.usesDefaultICloudDriveRoot = false
        self.deviceId = deviceId
        self.authSessionKeyProvider = authSessionKeyProvider
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    public nonisolated var storagePathDescription: String {
        syncDirectoryURL.path
    }

    // MARK: - CloudSyncTransport

    public func checkAccountAvailability() async -> Bool {
        #if !os(macOS)
        if usesDefaultICloudDriveRoot {
            return false
        }
        #endif
        let probeURL = availabilityProbeURL
        return await Self.runOffCooperativePool {
            let fm = FileManager.default
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: probeURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                return false
            }
            return fm.isWritableFile(atPath: probeURL.path)
        }
    }

    public func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
        guard await checkAccountAvailability() else {
            throw DomainError.syncError("iCloud Drive is unavailable on this Mac.")
        }
        guard !records.isEmpty else { return }

        let devicesDir = try await ensureDevicesDirectory()
        let ownFileURL = devicesDir.appendingPathComponent("\(deviceId).json", isDirectory: false)

        // Never wipe own ledger or reset revision to 1 if own file is currently evicted as a `.icloud` placeholder.
        try await ensureNotEvictedPlaceholder(at: ownFileURL)

        var ledger: DeviceLedgerFile
        if let existingData = try await readCoordinatedData(at: ownFileURL) {
            do {
                let decoded = try decoder.decode(DeviceLedgerFile.self, from: existingData)
                guard decoded.schemaVersion <= DeviceLedgerFile.currentSchemaVersion else {
                    throw DomainError.syncError(
                        "Own iCloud Drive ledger '\(ownFileURL.lastPathComponent)' uses newer schemaVersion \(decoded.schemaVersion); refusing to downgrade."
                    )
                }
                ledger = decoded
                highestKnownLedgerRevision = max(highestKnownLedgerRevision, decoded.revision)
            } catch let domainError as DomainError {
                throw domainError
            } catch {
                if !existingData.isEmpty {
                    await preserveCorruptBackup(of: ownFileURL, data: existingData)
                }
                throw DomainError.syncError(
                    "Own iCloud Drive ledger '\(ownFileURL.lastPathComponent)' failed to decode (\(error.localizedDescription)); preserved corrupt backup instead of resetting revision."
                )
            }
        } else {
            ledger = DeviceLedgerFile(
                deviceId: deviceId,
                revision: highestKnownLedgerRevision,
                updatedAt: Int(Date().timeIntervalSince1970),
                envelopesByRecordName: [:]
            )
        }

        var mutated = false
        var maxTimestamp = ledger.updatedAt
        for envelope in records {
            let key = envelope.recordName
            if let existing = ledger.envelopesByRecordName[key],
               !envelope.winsLWW(over: existing) {
                continue
            }
            ledger.envelopesByRecordName[key] = envelope
            maxTimestamp = max(maxTimestamp, envelope.updatedAt)
            mutated = true
        }

        guard mutated else { return }
        ledger.revision = max(ledger.revision, highestKnownLedgerRevision) + 1
        ledger.updatedAt = maxTimestamp

        let encoded: Data
        do {
            encoded = try encoder.encode(ledger)
        } catch {
            throw DomainError.syncError("Failed to encode iCloud Drive sync ledger: \(error.localizedDescription)")
        }

        try await writeCoordinatedData(encoded, to: ownFileURL)
        highestKnownLedgerRevision = max(highestKnownLedgerRevision, ledger.revision)
    }

    public func pullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?) {
        guard await checkAccountAvailability() else {
            throw DomainError.syncError("iCloud Drive is unavailable on this Mac.")
        }

        let previousSeen: [String: UInt64]
        if let sinceToken,
           let decodedToken = try? decoder.decode(DriveChangeToken.self, from: sinceToken) {
            previousSeen = decodedToken.seenRevisionsByDevice
        } else {
            previousSeen = [:]
        }

        let ledgers = try await readAllDeviceLedgers(failOnEvictedOrUnreadable: true)
        var nextSeen = previousSeen
        var winningByRecordName: [String: CloudSyncRecordEnvelope] = [:]

        for ledger in ledgers {
            let priorRevision = previousSeen[ledger.deviceId] ?? 0
            if ledger.revision > priorRevision {
                for (recordName, envelope) in ledger.envelopesByRecordName {
                    if let existing = winningByRecordName[recordName],
                       !envelope.winsLWW(over: existing) {
                        continue
                    }
                    winningByRecordName[recordName] = envelope
                }
            }
            nextSeen[ledger.deviceId] = max(priorRevision, ledger.revision)
        }

        let sortedRecords = winningByRecordName.values.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.recordName < rhs.recordName
        }

        let nextTokenData = try? encoder.encode(DriveChangeToken(seenRevisionsByDevice: nextSeen))
        return (records: sortedRecords, nextToken: nextTokenData)
    }

    // MARK: - Backup Inspection & OAuth Client Config Sync

    /// Inspects all device ledgers in iCloud Drive to summarize restorable data for initial setup.
    public func inspectBackupSummary(now: Date = Date()) async -> CloudBackupSummary? {
        guard await checkAccountAvailability() else {
            return nil
        }

        let ledgers = (try? await readAllDeviceLedgers(failOnEvictedOrUnreadable: false)) ?? []
        var merged: [String: CloudSyncRecordEnvelope] = [:]
        for ledger in ledgers {
            for (name, envelope) in ledger.envelopesByRecordName {
                if let existing = merged[name], !envelope.winsLWW(over: existing) {
                    continue
                }
                merged[name] = envelope
            }
        }

        var themeCount = 0
        var watchHistoryCount = 0
        var blockedCount = 0
        var hasSettings = false
        var latestTimestamp: Int?

        for envelope in merged.values {
            if let currentMax = latestTimestamp {
                latestTimestamp = max(currentMax, envelope.updatedAt)
            } else {
                latestTimestamp = envelope.updatedAt
            }
            guard !envelope.isDeleted else { continue }
            switch envelope.payload {
            case .theme:
                themeCount += 1
            case .watchLedger:
                watchHistoryCount += 1
            case .blockedChannel(_, _, let isBlocked):
                if isBlocked { blockedCount += 1 }
            case .settings:
                hasSettings = true
            case .themeChannel, .themeExclusion:
                break
            }
        }

        let syncedOAuth = await loadOAuthClientConfiguration()
        if let oauthUpdatedAt = syncedOAuth?.updatedAt {
            latestTimestamp = max(latestTimestamp ?? oauthUpdatedAt, oauthUpdatedAt)
        }

        let latestSnapshot = await loadLatestGuideSnapshot(excludingOwnDevice: false)
        if let snapAt = latestSnapshot?.generatedAt {
            latestTimestamp = max(latestTimestamp ?? snapAt, snapAt)
        }

        let latestAuthSession = await loadLatestAuthSession(now: now)
        if let sessionAt = latestAuthSession?.updatedAt {
            latestTimestamp = max(latestTimestamp ?? sessionAt, sessionAt)
        }

        let summary = CloudBackupSummary(
            backendName: Self.backendDisplayName,
            themeCount: themeCount,
            watchHistoryCount: watchHistoryCount,
            blockedChannelCount: blockedCount,
            hasSettings: hasSettings,
            hasOAuthClientConfig: syncedOAuth != nil,
            hasSyncedAuthSession: latestAuthSession?.hasAnyCredentials == true,
            syncedMediaCookieCount: latestAuthSession?.mediaCookies.count ?? 0,
            guideSnapshotSlotCount: latestSnapshot?.slots.count ?? 0,
            guideSnapshotGeneratedAt: latestSnapshot?.generatedAt,
            lastUpdatedAt: latestTimestamp
        )
        return summary.hasRestorableData ? summary : nil
    }

    // MARK: - GuideSnapshotTransporting (Per-Device Conflict-Free Guide Snapshots)

    public func currentDeviceId() async -> String {
        deviceId
    }

    /// Writes this device's live Guide Snapshot to `guide-snapshots/<deviceId>.json` using
    /// coordinated atomic replacement with strictly monotonic per-device revisions across restarts.
    /// Never wipes or resets revision to 1 when the existing file is an evicted `.icloud`
    /// placeholder or fails JSON decoding.
    public func saveGuideSnapshot(_ snapshot: CloudGuideSnapshot) async throws {
        guard await checkAccountAvailability() else {
            throw DomainError.syncError("iCloud Drive is unavailable on this Mac.")
        }
        guard !snapshot.slots.isEmpty else { return }

        let dir = try await ensureGuideSnapshotsDirectory()
        let ownFileURL = dir.appendingPathComponent("\(deviceId).json", isDirectory: false)

        // Never reset revision to 1 if own snapshot is currently evicted in iCloud Drive.
        try await ensureNotEvictedPlaceholder(at: ownFileURL)

        var stamped = snapshot
        stamped.deviceId = deviceId
        if let existingData = try await readCoordinatedData(at: ownFileURL) {
            do {
                let existing = try decoder.decode(CloudGuideSnapshot.self, from: existingData)
                guard existing.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion else {
                    throw DomainError.syncError(
                        "Own iCloud Drive Guide Snapshot '\(ownFileURL.lastPathComponent)' uses newer schemaVersion \(existing.schemaVersion); refusing to downgrade."
                    )
                }
                highestKnownSnapshotRevision = max(highestKnownSnapshotRevision, existing.revision)
                stamped.revision = max(snapshot.revision, existing.revision + 1, highestKnownSnapshotRevision + 1)
            } catch let domainError as DomainError {
                throw domainError
            } catch {
                if !existingData.isEmpty {
                    await preserveCorruptBackup(of: ownFileURL, data: existingData)
                }
                throw DomainError.syncError(
                    "Own iCloud Drive Guide Snapshot '\(ownFileURL.lastPathComponent)' failed to decode (\(error.localizedDescription)); preserved corrupt backup instead of resetting revision."
                )
            }
        } else {
            stamped.revision = max(snapshot.revision, highestKnownSnapshotRevision + 1, 1)
        }

        let data: Data
        do {
            data = try encoder.encode(stamped)
        } catch {
            throw DomainError.syncError("Failed to encode Guide Snapshot: \(error.localizedDescription)")
        }
        try await writeCoordinatedData(data, to: ownFileURL)
        highestKnownSnapshotRevision = max(highestKnownSnapshotRevision, stamped.revision)
    }

    /// Scans all per-device Guide Snapshot files in `guide-snapshots/` once and returns every
    /// valid supported snapshot.
    public func loadAllGuideSnapshots() async -> [CloudGuideSnapshot] {
        guard await checkAccountAvailability() else { return [] }
        return (try? await readAllGuideSnapshots()) ?? []
    }

    /// Scans all per-device Guide Snapshot files in `guide-snapshots/` and returns the
    /// deterministically newest non-empty supported snapshot by `(generatedAt, revision, deviceId)`.
    public func loadLatestGuideSnapshot(excludingOwnDevice: Bool) async -> CloudGuideSnapshot? {
        guard await checkAccountAvailability() else { return nil }
        let snapshots = (try? await readAllGuideSnapshots()) ?? []
        var winner: CloudGuideSnapshot?
        for candidate in snapshots {
            guard candidate.schemaVersion >= 1,
                  candidate.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion,
                  !candidate.slots.isEmpty else { continue }
            if excludingOwnDevice && candidate.deviceId == deviceId {
                continue
            }
            if let current = winner {
                if candidate.isNewer(than: current) {
                    winner = candidate
                }
            } else {
                winner = candidate
            }
        }
        return winner
    }

    /// Aggregates real (non-placeholder) channel metadata across all per-device Guide Snapshots
    /// in `guide-snapshots/` so a device with `UC...` FK stub channels can always heal its
    /// channel titles, handles, and thumbnails from any peer Mac.
    public func loadMergedChannelCatalog() async -> [Channel] {
        guard await checkAccountAvailability() else { return [] }
        let snapshots = (try? await readAllGuideSnapshots()) ?? []
        // Sort newest-first so fresher metadata wins while real titles always beat placeholders.
        let ordered = snapshots
            .filter { $0.schemaVersion >= 1 && $0.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion }
            .sorted { lhs, rhs in lhs.isNewer(than: rhs) }

        var byId: [String: Channel] = [:]
        for snapshot in ordered {
            for channel in snapshot.channels {
                if let existing = byId[channel.channelId] {
                    byId[channel.channelId] = GuideSnapshotCoordinator.mergeChannel(existing: existing, remote: channel)
                } else {
                    byId[channel.channelId] = channel
                }
            }
        }
        return byId.values.sorted { $0.channelId < $1.channelId }
    }

    // MARK: - Compressed Per-Device Media Catalog Sync (Videos & Channels)

    /// Writes this device's full cached channels & videos catalog (including Takeout metadata)
    /// as a zlib-compressed file (`video-catalogs/<deviceId>.json.zlib`) alongside a tiny
    /// `<deviceId>.meta.json` sidecar with monotonic revisions. Never silently resets revision
    /// to `1` on a transient decode failure of the existing catalog.
    public func saveMediaCatalog(_ catalog: CloudMediaCatalog) async throws {
        guard await checkAccountAvailability() else {
            throw DomainError.syncError("iCloud Drive is unavailable on this Mac.")
        }
        guard !catalog.videos.isEmpty || !catalog.channels.isEmpty else { return }

        let dir = try await ensureVideoCatalogsDirectory()
        let ownFileURL = dir.appendingPathComponent("\(deviceId).json.zlib", isDirectory: false)
        let ownMetaURL = dir.appendingPathComponent("\(deviceId).meta.json", isDirectory: false)
        try await ensureNotEvictedPlaceholder(at: ownFileURL)
        try await ensureNotEvictedPlaceholder(at: ownMetaURL)

        var stamped = catalog
        stamped.deviceId = deviceId

        // Prefer the tiny sidecar metadata to determine our prior revision without decompressing
        // our own multi-megabyte `.json.zlib` file on every publish.
        var resolvedPriorRevision: UInt64?
        if let metaData = try await readCoordinatedData(at: ownMetaURL) {
            if let existingMeta = try? decoder.decode(MediaCatalogSidecarMetadata.self, from: metaData) {
                guard existingMeta.schemaVersion <= CloudMediaCatalog.currentSchemaVersion else {
                    throw DomainError.syncError(
                        "Own iCloud Drive video catalog metadata '\(ownMetaURL.lastPathComponent)' uses newer schemaVersion \(existingMeta.schemaVersion); refusing to downgrade."
                    )
                }
                highestKnownCatalogRevision = max(highestKnownCatalogRevision, existingMeta.revision)
                resolvedPriorRevision = existingMeta.revision
            }
        }

        if let priorRevision = resolvedPriorRevision {
            stamped.revision = max(catalog.revision, priorRevision + 1, highestKnownCatalogRevision + 1)
        } else if let existingCompressed = try await readCoordinatedData(at: ownFileURL) {
            do {
                guard let existingRaw = Self.decompressZlib(existingCompressed) else {
                    throw DomainError.decodingError("Failed to decompress existing zlib media catalog.")
                }
                let existing = try decoder.decode(CloudMediaCatalog.self, from: existingRaw)
                guard existing.schemaVersion <= CloudMediaCatalog.currentSchemaVersion else {
                    throw DomainError.syncError(
                        "Own iCloud Drive video catalog '\(ownFileURL.lastPathComponent)' uses newer schemaVersion \(existing.schemaVersion); refusing to downgrade."
                    )
                }
                highestKnownCatalogRevision = max(highestKnownCatalogRevision, existing.revision)
                stamped.revision = max(catalog.revision, existing.revision + 1, highestKnownCatalogRevision + 1)
            } catch let domainError as DomainError {
                if case .syncError = domainError {
                    throw domainError
                }
                if !existingCompressed.isEmpty {
                    await preserveCorruptBackup(of: ownFileURL, data: existingCompressed)
                }
                throw DomainError.syncError(
                    "Own iCloud Drive video catalog '\(ownFileURL.lastPathComponent)' failed to decode (\(domainError.localizedDescription)); preserved corrupt backup instead of resetting revision."
                )
            } catch {
                if !existingCompressed.isEmpty {
                    await preserveCorruptBackup(of: ownFileURL, data: existingCompressed)
                }
                throw DomainError.syncError(
                    "Own iCloud Drive video catalog '\(ownFileURL.lastPathComponent)' failed to decode (\(error.localizedDescription)); preserved corrupt backup instead of resetting revision."
                )
            }
        } else {
            stamped.revision = max(catalog.revision, highestKnownCatalogRevision + 1, 1)
        }

        let jsonData: Data
        do {
            jsonData = try encoder.encode(stamped)
        } catch {
            throw DomainError.syncError("Failed to encode Media Catalog: \(error.localizedDescription)")
        }
        guard let compressed = Self.compressZlib(jsonData) else {
            throw DomainError.syncError("Failed to compress Media Catalog.")
        }

        let sidecar = MediaCatalogSidecarMetadata(
            schemaVersion: stamped.schemaVersion,
            deviceId: deviceId,
            revision: stamped.revision,
            updatedAt: stamped.updatedAt,
            contentHash: Self.sha256Hex(jsonData)
        )
        let sidecarData: Data
        do {
            sidecarData = try encoder.encode(sidecar)
        } catch {
            throw DomainError.syncError("Failed to encode Media Catalog sidecar metadata: \(error.localizedDescription)")
        }

        // Write payload first so peers never observe a newer sidecar revision before the
        // corresponding compressed catalog is atomically in place.
        try await writeCoordinatedData(compressed, to: ownFileURL)
        try await writeCoordinatedData(sidecarData, to: ownMetaURL)
        highestKnownCatalogRevision = max(highestKnownCatalogRevision, stamped.revision)
    }

    /// Reads all peer Macs' compressed video & channel catalogs from `video-catalogs/*.json.zlib`.
    public func loadPeerMediaCatalogs(excludingOwnDevice: Bool) async -> [CloudMediaCatalog] {
        await loadPeerMediaCatalogs(excludingOwnDevice: excludingOwnDevice, seenRevisionsByDevice: [:])
    }

    /// Reads peer Macs' compressed video & channel catalogs from `video-catalogs/*.json.zlib`,
    /// skipping this device's own file by filename before reading/decompressing and consulting
    /// optional `<deviceId>.meta.json` sidecars to skip unchanged peer catalogs without
    /// decompressing them. Fully backward-compatible with legacy `.json.zlib` files lacking sidecars.
    public func loadPeerMediaCatalogs(
        excludingOwnDevice: Bool,
        seenRevisionsByDevice: [String: UInt64]
    ) async -> [CloudMediaCatalog] {
        guard await checkAccountAvailability() else { return [] }
        let dir = videoCatalogsDirectoryURL
        let ownFilename = "\(deviceId).json.zlib"
        let ownPlaceholderFilename = ".\(ownFilename).icloud"
        let ownMetaPlaceholderFilename = ".\(deviceId).meta.json.icloud"
        let urls: [URL] = await Self.runOffCooperativePool { () -> [URL] in
            let fm = FileManager.default
            guard fm.fileExists(atPath: dir.path) else { return [] }
            let entries = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )) ?? []
            var files: [URL] = []
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let filename = url.lastPathComponent
                if url.pathExtension == "icloud" {
                    if excludingOwnDevice && (filename == ownPlaceholderFilename || filename == ownMetaPlaceholderFilename) {
                        continue
                    }
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    continue
                }
                if filename.hasSuffix(".json.zlib") {
                    if excludingOwnDevice && filename == ownFilename {
                        continue
                    }
                    files.append(url)
                }
            }
            return files
        }

        var catalogs: [CloudMediaCatalog] = []
        for url in urls {
            let filename = url.lastPathComponent
            if excludingOwnDevice && filename == ownFilename {
                continue
            }

            // Check tiny sibling `<deviceId>.meta.json` sidecar before reading/decompressing
            // a potentially multi-megabyte `.json.zlib` peer catalog.
            let stem = String(filename.dropLast(".json.zlib".count))
            let sidecarURL = dir.appendingPathComponent("\(stem).meta.json", isDirectory: false)
            if let metaData = try? await readCoordinatedData(at: sidecarURL),
               let meta = try? decoder.decode(MediaCatalogSidecarMetadata.self, from: metaData) {
                guard meta.schemaVersion >= 1,
                      meta.schemaVersion <= CloudMediaCatalog.currentSchemaVersion else {
                    continue
                }
                if excludingOwnDevice && meta.deviceId == deviceId {
                    continue
                }
                if let seenRevision = seenRevisionsByDevice[meta.deviceId],
                   meta.revision <= seenRevision {
                    continue
                }
            }

            if let compressed = try? await readCoordinatedData(at: url),
               let raw = Self.decompressZlib(compressed),
               let catalog = try? decoder.decode(CloudMediaCatalog.self, from: raw),
               catalog.schemaVersion >= 1,
               catalog.schemaVersion <= CloudMediaCatalog.currentSchemaVersion {
                if excludingOwnDevice && catalog.deviceId == deviceId {
                    continue
                }
                catalogs.append(catalog)
            }
        }
        return catalogs
    }

    private static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func compressZlib(_ data: Data) -> Data? {
        (try? (data as NSData).compressed(using: .zlib)) as Data?
    }

    private static func decompressZlib(_ data: Data) -> Data? {
        (try? (data as NSData).decompressed(using: .zlib)) as Data?
    }

    /// Saves Google Desktop ("installed app") OAuth client ID/secret metadata to private iCloud Drive
    /// (`oauth-client-v1.json`) with `0600` owner-only POSIX permissions, enforcing `updatedAt` LWW
    /// and evicted-placeholder safety so stale peers cannot overwrite a rotated client config.
    public func saveOAuthClientConfiguration(_ config: CloudSyncedOAuthClient) async throws {
        guard await checkAccountAvailability() else { return }
        try await ensureSyncDirectory()
        let fileURL = oauthConfigFileURL()
        try await ensureNotEvictedPlaceholder(at: fileURL)
        if let existingData = try await readCoordinatedData(at: fileURL),
           let existing = try? decoder.decode(CloudSyncedOAuthClient.self, from: existingData) {
            if existing.updatedAt > config.updatedAt {
                return
            }
            if existing.clientId == config.clientId && existing.clientSecret == config.clientSecret {
                return
            }
        }
        let data = try encoder.encode(config)
        try await writeCoordinatedData(data, to: fileURL, posixPermissions: 0o600)
    }

    /// Loads previously backed-up Google Desktop ("installed app") OAuth client ID/secret metadata
    /// from private iCloud Drive (`oauth-client-v1.json`), if present. User OAuth access and refresh
    /// tokens remain strictly local.
    public func loadOAuthClientConfiguration() async -> CloudSyncedOAuthClient? {
        guard await checkAccountAvailability() else { return nil }
        let fileURL = oauthConfigFileURL()
        await triggerDownloadIfUbiquitousPlaceholder(at: fileURL)
        guard let data = try? await readCoordinatedData(at: fileURL) else { return nil }
        return try? decoder.decode(CloudSyncedOAuthClient.self, from: data)
    }

    /// Removes `oauth-client-v1.json` (and any evicted `.oauth-client-v1.json.icloud` placeholder)
    /// from private iCloud Drive when the user clears OAuth settings.
    public func deleteOAuthClientConfiguration() async throws {
        guard await checkAccountAvailability() else { return }
        let fileURL = oauthConfigFileURL()
        let placeholderURL = Self.ubiquitousPlaceholderURL(for: fileURL)
        try await Self.runOffCooperativePool {
            let fm = FileManager.default
            for candidate in [fileURL, placeholderURL] where fm.fileExists(atPath: candidate.path) {
                try Self.deleteCoordinatedItem(at: candidate, errorPrefix: "Failed to delete iCloud Drive OAuth config")
            }
        }
    }

    // MARK: - Per-Device Encrypted Auth Session Sync (OAuth Tokens + .youtube.com Cookies)

    private func resolveAuthSessionMasterKey(createIfMissing: Bool) throws -> SymmetricKey {
        if let provider = authSessionKeyProvider {
            return try provider()
        }
        return try Self.loadICloudKeychainMasterKey(createIfMissing: createIfMissing)
    }

    /// Loads (or creates, when `createIfMissing` is true) a random 256-bit master key stored
    /// exclusively in iCloud Keychain (`kSecAttrSynchronizable = true`), never in iCloud Drive.
    /// Fails closed when iCloud Keychain is unavailable (e.g., unsigned ad-hoc builds).
    private static func loadICloudKeychainMasterKey(createIfMissing: Bool) throws -> SymmetricKey {
        func queryExistingKey() -> (status: OSStatus, key: SymmetricKey?) {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: authSessionKeychainService,
                kSecAttrAccount as String: authSessionKeychainAccount,
                kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
                kSecReturnData as String: kCFBooleanTrue as Any,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data, data.count == 32 {
                return (errSecSuccess, SymmetricKey(data: data))
            }
            return (status, nil)
        }

        let initial = queryExistingKey()
        if let existing = initial.key {
            return existing
        }
        if initial.status == errSecItemNotFound && createIfMissing {
            let generated = SymmetricKey(size: .bits256)
            let rawBytes = generated.withUnsafeBytes { Data($0) }
            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: authSessionKeychainService,
                kSecAttrAccount as String: authSessionKeychainAccount,
                kSecAttrSynchronizable as String: kCFBooleanTrue as Any,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
                kSecValueData as String: rawBytes
            ]
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecSuccess {
                return generated
            }
            if addStatus == errSecDuplicateItem, let raced = queryExistingKey().key {
                return raced
            }
            throw DomainError.syncError(
                "iCloud Auth Session Sync requires a signed build with iCloud Keychain access (OSStatus \(addStatus))."
            )
        }
        throw DomainError.syncError(
            "iCloud Auth Session Sync encryption key unavailable in iCloud Keychain (OSStatus \(initial.status))."
        )
    }

    private static func deriveAuthSessionKey(
        masterKey: SymmetricKey,
        salt: Data,
        sourceDeviceId: String
    ) -> SymmetricKey {
        let info = Data("TubeGuide.AuthSession.AESGCM.v2:\(sourceDeviceId)".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: info,
            outputByteCount: 32
        )
    }

    private func encodeEncryptedAuthSession(_ session: CloudSyncedAuthSession) throws -> Data {
        let masterKey = try resolveAuthSessionMasterKey(createIfMissing: true)
        let plaintext = try encoder.encode(session)
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = Self.deriveAuthSessionKey(
            masterKey: masterKey,
            salt: salt,
            sourceDeviceId: session.sourceDeviceId
        )
        let aad = Data("\(EncryptedAuthSessionEnvelope.formatIdentifier):\(session.sourceDeviceId)".utf8)
        let sealedBox = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealedBox.combined else {
            throw DomainError.syncError("Failed to seal encrypted auth session envelope.")
        }
        let envelope = EncryptedAuthSessionEnvelope(
            format: EncryptedAuthSessionEnvelope.formatIdentifier,
            sourceDeviceId: session.sourceDeviceId,
            saltBase64: salt.base64EncodedString(),
            combinedBase64: combined.base64EncodedString()
        )
        return try encoder.encode(envelope)
    }

    private func decodeAuthSession(from data: Data) throws -> CloudSyncedAuthSession {
        if let envelope = try? decoder.decode(EncryptedAuthSessionEnvelope.self, from: data),
           envelope.format == EncryptedAuthSessionEnvelope.formatIdentifier {
            guard let salt = Data(base64Encoded: envelope.saltBase64),
                  let combined = Data(base64Encoded: envelope.combinedBase64) else {
                throw DomainError.decodingError("Malformed base64 in encrypted iCloud auth session.")
            }
            let masterKey = try resolveAuthSessionMasterKey(createIfMissing: false)
            let key = Self.deriveAuthSessionKey(
                masterKey: masterKey,
                salt: salt,
                sourceDeviceId: envelope.sourceDeviceId
            )
            let aad = Data("\(EncryptedAuthSessionEnvelope.formatIdentifier):\(envelope.sourceDeviceId)".utf8)
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            let plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: aad)
            return try decoder.decode(CloudSyncedAuthSession.self, from: plaintext)
        }
        // Backward-compatible fallback for legacy plaintext files prior to AES-GCM encryption;
        // subsequent saves automatically upgrade them to encrypted envelopes.
        return try decoder.decode(CloudSyncedAuthSession.self, from: data)
    }

    /// Saves this Mac's Google OAuth tokens and strictly `.youtube.com`-scoped WebKit cookies
    /// encrypted with CryptoKit AES-256-GCM to `auth-sessions/<deviceId>.json` (`0600` POSIX).
    /// Propagates coordinated read errors so transient I/O failures never wipe the sibling plane.
    public func saveAuthSession(
        oauthTokens: OAuthTokenSet?,
        mediaCookies: [SyncedHTTPCookie],
        updatedAt: Int = Int(Date().timeIntervalSince1970)
    ) async throws {
        guard await checkAccountAvailability() else { return }
        let nowDate = Date(timeIntervalSince1970: TimeInterval(updatedAt))
        let filteredCookies: [SyncedHTTPCookie] = mediaCookies.compactMap { cookie in
            guard let normalizedDomain = SyncedHTTPCookie.normalizedAllowedYouTubeDomain(cookie.domain),
                  !cookie.name.isEmpty,
                  !cookie.value.isEmpty,
                  !cookie.isExpired(at: nowDate) else {
                return nil
            }
            var sanitized = cookie
            sanitized.domain = normalizedDomain
            return sanitized
        }
        guard oauthTokens != nil || !filteredCookies.isEmpty else { return }

        let dir = try await ensureAuthSessionsDirectory()
        let ownFileURL = dir.appendingPathComponent("\(deviceId).json", isDirectory: false)
        try await ensureNotEvictedPlaceholder(at: ownFileURL)

        // Preserve any non-nil field already stored in our own session file if the caller
        // only refreshed one plane (e.g., refreshed OAuth tokens before WebKit hydrated).
        // Propagate coordinated read errors rather than swallowing them with `try?`.
        var mergedTokens = oauthTokens
        var mergedCookies = filteredCookies
        var existingSession: CloudSyncedAuthSession?
        var existingWasPlaintext = false
        if let existingData = try await readCoordinatedData(at: ownFileURL) {
            if let existing = try? decodeAuthSession(from: existingData) {
                existingSession = existing
                existingWasPlaintext = (try? decoder.decode(EncryptedAuthSessionEnvelope.self, from: existingData)) == nil
                if mergedTokens == nil {
                    mergedTokens = existing.oauthTokens
                }
                if mergedCookies.isEmpty {
                    mergedCookies = existing.mediaCookies.compactMap { cookie in
                        guard let normalizedDomain = SyncedHTTPCookie.normalizedAllowedYouTubeDomain(cookie.domain),
                              !cookie.isExpired(at: nowDate) else {
                            return nil
                        }
                        var sanitized = cookie
                        sanitized.domain = normalizedDomain
                        return sanitized
                    }
                }
            }
        }

        let sortedMergedCookies = Self.canonicalSortedCookies(mergedCookies)
        if let existing = existingSession,
           !existingWasPlaintext,
           existing.schemaVersion == CloudSyncedAuthSession.currentSchemaVersion,
           existing.sourceDeviceId == deviceId,
           existing.oauthTokens == mergedTokens,
           Self.canonicalSortedCookies(existing.mediaCookies) == sortedMergedCookies {
            return
        }

        let payload = CloudSyncedAuthSession(
            schemaVersion: CloudSyncedAuthSession.currentSchemaVersion,
            sourceDeviceId: deviceId,
            updatedAt: updatedAt,
            oauthTokens: mergedTokens,
            mediaCookies: sortedMergedCookies
        )
        let data = try encodeEncryptedAuthSession(payload)
        try await writeCoordinatedData(data, to: ownFileURL, posixPermissions: 0o600)
    }

    private static func canonicalSortedCookies(_ cookies: [SyncedHTTPCookie]) -> [SyncedHTTPCookie] {
        cookies.sorted { lhs, rhs in
            if lhs.domain != rhs.domain { return lhs.domain < rhs.domain }
            if lhs.path != rhs.path { return lhs.path < rhs.path }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return (lhs.expiresAt ?? -1) < (rhs.expiresAt ?? -1)
        }
    }

    /// Reads all per-device `auth-sessions/*.json` files in private iCloud Drive and merges
    /// the freshest OAuth token set (preferring refresh-token-backed sets) with the freshest
    /// non-empty allowlisted YouTube/Google cookie jar.
    public func loadLatestAuthSession(now: Date = Date()) async -> CloudSyncedAuthSession? {
        guard await checkAccountAvailability() else { return nil }
        let sessions = (try? await readAllAuthSessions()) ?? []
        return Self.mergeAuthSessions(sessions, now: now, fallbackDeviceId: deviceId)
    }

    /// Pure synchronous merge helper (kept outside the async frame for clarity and Swift 6.1 SIL stability).
    private static func mergeAuthSessions(
        _ sessions: [CloudSyncedAuthSession],
        now: Date,
        fallbackDeviceId: String
    ) -> CloudSyncedAuthSession? {
        guard !sessions.isEmpty else { return nil }

        let validSessions = sessions.filter {
            $0.schemaVersion >= 1 && $0.schemaVersion <= CloudSyncedAuthSession.currentSchemaVersion
        }

        let oauthCandidates: [(tokens: OAuthTokenSet, updatedAt: Int, deviceId: String)] = validSessions.compactMap { session in
            guard let tokens = session.oauthTokens, !tokens.accessToken.isEmpty else { return nil }
            return (tokens, session.updatedAt, session.sourceDeviceId)
        }
        let bestOAuth = oauthCandidates.max { lhs, rhs in
            let lhsHasRefresh = (lhs.tokens.refreshToken?.isEmpty == false)
            let rhsHasRefresh = (rhs.tokens.refreshToken?.isEmpty == false)
            if lhsHasRefresh != rhsHasRefresh {
                return !lhsHasRefresh && rhsHasRefresh
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.deviceId < rhs.deviceId
        }

        let cookieCandidates: [(cookies: [SyncedHTTPCookie], updatedAt: Int, deviceId: String)] = validSessions.compactMap { session in
            let activeCookies = session.mediaCookies.filter {
                SyncedHTTPCookie.isAllowedYouTubeSessionDomain($0.domain)
                    && !$0.name.isEmpty
                    && !$0.value.isEmpty
                    && !$0.isExpired(at: now)
            }
            guard !activeCookies.isEmpty else { return nil }
            return (activeCookies, session.updatedAt, session.sourceDeviceId)
        }
        let bestCookies = cookieCandidates.max { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            if lhs.cookies.count != rhs.cookies.count {
                return lhs.cookies.count < rhs.cookies.count
            }
            return lhs.deviceId < rhs.deviceId
        }

        guard bestOAuth != nil || bestCookies != nil else { return nil }
        let latestAt = max(bestOAuth?.updatedAt ?? 0, bestCookies?.updatedAt ?? 0)
        let sourceDevice = bestCookies?.deviceId ?? bestOAuth?.deviceId ?? fallbackDeviceId
        return CloudSyncedAuthSession(
            schemaVersion: CloudSyncedAuthSession.currentSchemaVersion,
            sourceDeviceId: sourceDevice,
            updatedAt: latestAt,
            oauthTokens: bestOAuth?.tokens,
            mediaCookies: bestCookies?.cookies ?? []
        )
    }

    /// Deletes all synced `auth-sessions/*.json` files AND any evicted `.*.json.icloud`
    /// placeholder files from private iCloud Drive.
    public func deleteAllAuthSessions() async throws {
        guard await checkAccountAvailability() else { return }
        let dir = authSessionsDirectoryURL
        try await Self.runOffCooperativePool {
            let fm = FileManager.default
            guard fm.fileExists(atPath: dir.path) else { return }
            let entries = (try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )) ?? []
            for url in entries where url.pathExtension == "json" || url.pathExtension == "icloud" {
                try Self.deleteCoordinatedItem(at: url, errorPrefix: "Failed to delete iCloud Drive auth session")
            }
        }
    }

    // MARK: - Coordinated File I/O Helpers

    private var devicesDirectoryURL: URL {
        syncDirectoryURL.appendingPathComponent("devices", isDirectory: true)
    }

    private var guideSnapshotsDirectoryURL: URL {
        syncDirectoryURL.appendingPathComponent("guide-snapshots", isDirectory: true)
    }

    private var videoCatalogsDirectoryURL: URL {
        syncDirectoryURL.appendingPathComponent("video-catalogs", isDirectory: true)
    }

    private var authSessionsDirectoryURL: URL {
        syncDirectoryURL.appendingPathComponent("auth-sessions", isDirectory: true)
    }

    private func ensureAuthSessionsDirectory() async throws -> URL {
        let dir = authSessionsDirectoryURL
        return try await Self.runOffCooperativePool {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                _ = Darwin.chmod(dir.path, 0o700)
                return dir
            } catch {
                throw DomainError.syncError("Failed to prepare iCloud Drive auth-sessions folder: \(error.localizedDescription)")
            }
        }
    }

    private func readAllAuthSessions() async throws -> [CloudSyncedAuthSession] {
        let dir = authSessionsDirectoryURL
        let entries: [URL] = try await Self.runOffCooperativePool {
            let fm = FileManager.default
            guard fm.fileExists(atPath: dir.path) else { return [] }
            let raw = try fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsSubdirectoryDescendants]
            )
            var jsonURLs: [URL] = []
            for url in raw.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if url.pathExtension == "icloud" {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    continue
                }
                if url.pathExtension == "json" {
                    jsonURLs.append(url)
                }
            }
            return jsonURLs
        }

        var sessions: [CloudSyncedAuthSession] = []
        for url in entries {
            if let data = try? await readCoordinatedData(at: url),
               let session = try? decodeAuthSession(from: data) {
                sessions.append(session)
            }
        }
        return sessions
    }

    private func oauthConfigFileURL() -> URL {
        syncDirectoryURL.appendingPathComponent("oauth-client-v1.json", isDirectory: false)
    }

    private static func ubiquitousPlaceholderURL(for targetURL: URL) -> URL {
        let placeholderName = ".\(targetURL.lastPathComponent).icloud"
        return targetURL.deletingLastPathComponent().appendingPathComponent(placeholderName, isDirectory: false)
    }

    private static func isFileProviderDataless(at url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]),
              let status = values.ubiquitousItemDownloadingStatus else {
            return false
        }
        return status == .notDownloaded
    }

    private static func runWithCoordinatorTimeout(
        coordinator: NSFileCoordinator,
        timeoutSec: TimeInterval = fileCoordinationTimeoutSec,
        _ block: () -> Void
    ) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + max(0.5, timeoutSec))
        timer.setEventHandler {
            coordinator.cancel()
        }
        timer.resume()
        defer { timer.cancel() }
        block()
    }

    private static func deleteCoordinatedItem(at url: URL, errorPrefix: String) throws {
        var coordinatorError: NSError?
        var removeError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        runWithCoordinatorTimeout(coordinator: coordinator) {
            coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &coordinatorError) { coordinatedURL in
                do {
                    if FileManager.default.fileExists(atPath: coordinatedURL.path) {
                        try FileManager.default.removeItem(at: coordinatedURL)
                    }
                } catch {
                    removeError = error
                }
            }
        }
        if let coordinatorError {
            throw DomainError.syncError("iCloud Drive delete coordination failed: \(coordinatorError.localizedDescription)")
        }
        if let removeError {
            throw DomainError.syncError("\(errorPrefix): \(removeError.localizedDescription)")
        }
    }

    private static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            fileCoordinationQueue.async {
                fileCoordinationConcurrencyLimit.wait()
                defer { fileCoordinationConcurrencyLimit.signal() }
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func runOffCooperativePool<T: Sendable>(
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            fileCoordinationQueue.async {
                fileCoordinationConcurrencyLimit.wait()
                defer { fileCoordinationConcurrencyLimit.signal() }
                continuation.resume(returning: work())
            }
        }
    }

    @discardableResult
    private func ensureSyncDirectory() async throws -> URL {
        let dir = syncDirectoryURL
        return try await Self.runOffCooperativePool {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                throw DomainError.syncError("Failed to prepare iCloud Drive sync folder: \(error.localizedDescription)")
            }
        }
    }

    private func ensureDevicesDirectory() async throws -> URL {
        let dir = devicesDirectoryURL
        return try await Self.runOffCooperativePool {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                throw DomainError.syncError("Failed to prepare iCloud Drive devices folder: \(error.localizedDescription)")
            }
        }
    }

    private func ensureGuideSnapshotsDirectory() async throws -> URL {
        let dir = guideSnapshotsDirectoryURL
        return try await Self.runOffCooperativePool {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                throw DomainError.syncError("Failed to prepare iCloud Drive guide-snapshots folder: \(error.localizedDescription)")
            }
        }
    }

    private func ensureVideoCatalogsDirectory() async throws -> URL {
        let dir = videoCatalogsDirectoryURL
        return try await Self.runOffCooperativePool {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                return dir
            } catch {
                throw DomainError.syncError("Failed to prepare iCloud Drive video-catalogs folder: \(error.localizedDescription)")
            }
        }
    }

    /// Checks whether `targetURL` is currently evicted as a legacy `.<name>.icloud` placeholder
    /// OR a macOS 14+ File Provider (`FPFS`) dataless file (`ubiquitousItemDownloadingStatus == .notDownloaded`).
    /// If so, kicks off download and throws a retryable sync error so the caller never wipes or
    /// resets revision on an unmaterialized file.
    private func ensureNotEvictedPlaceholder(at targetURL: URL) async throws {
        let placeholderURL = Self.ubiquitousPlaceholderURL(for: targetURL)
        let isEvicted = await Self.runOffCooperativePool { () -> Bool in
            let fm = FileManager.default
            if fm.fileExists(atPath: targetURL.path) {
                if Self.isFileProviderDataless(at: targetURL) {
                    try? fm.startDownloadingUbiquitousItem(at: targetURL)
                    return true
                }
                return false
            }
            guard fm.fileExists(atPath: placeholderURL.path) else { return false }
            try? fm.startDownloadingUbiquitousItem(at: placeholderURL)
            return true
        }
        if isEvicted {
            throw DomainError.syncError(
                "iCloud file '\(targetURL.lastPathComponent)' is still downloading from iCloud Drive; retry sync shortly."
            )
        }
    }

    private func preserveCorruptBackup(of originalURL: URL, data: Data) async {
        let ts = Int(Date().timeIntervalSince1970)
        let dir = originalURL.deletingLastPathComponent()
        let baseName = "\(originalURL.lastPathComponent).corrupt-\(ts)"
        let backupURL = await Self.runOffCooperativePool { () -> URL in
            let primary = dir.appendingPathComponent(baseName, isDirectory: false)
            if !FileManager.default.fileExists(atPath: primary.path) {
                return primary
            }
            let suffix = UUID().uuidString.prefix(6).lowercased()
            return dir.appendingPathComponent("\(baseName)-\(suffix)", isDirectory: false)
        }
        try? await writeCoordinatedData(data, to: backupURL)
    }

    private func readAllGuideSnapshots() async throws -> [CloudGuideSnapshot] {
        let dir = guideSnapshotsDirectoryURL
        let jsonURLs = try await Self.runOffCooperativePool { () -> [URL] in
            let fm = FileManager.default
            guard fm.fileExists(atPath: dir.path) else {
                return []
            }
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: nil,
                    options: [.skipsSubdirectoryDescendants]
                )
            } catch {
                throw DomainError.syncError("Failed to list iCloud Drive guide snapshots: \(error.localizedDescription)")
            }

            var materialized: [URL] = []
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                if url.pathExtension == "icloud" {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    continue
                }
                guard url.pathExtension == "json" else { continue }
                materialized.append(url)
            }
            return materialized
        }

        var snapshots: [CloudGuideSnapshot] = []
        for url in jsonURLs {
            if let data = try? await readCoordinatedData(at: url),
               let snapshot = try? decoder.decode(CloudGuideSnapshot.self, from: data),
               snapshot.schemaVersion >= 1,
               snapshot.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion {
                snapshots.append(snapshot)
            }
        }
        return snapshots
    }

    private func readAllDeviceLedgers(
        failOnEvictedOrUnreadable: Bool = true
    ) async throws -> [DeviceLedgerFile] {
        let dir = devicesDirectoryURL
        let scanResult = try await Self.runOffCooperativePool { () -> (urls: [URL], evictedCount: Int) in
            let fm = FileManager.default
            guard fm.fileExists(atPath: dir.path) else {
                return ([], 0)
            }
            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: [.ubiquitousItemDownloadingStatusKey],
                    options: [.skipsSubdirectoryDescendants]
                )
            } catch {
                throw DomainError.syncError("Failed to list iCloud Drive sync files: \(error.localizedDescription)")
            }

            var materialized: [URL] = []
            var evictedCount = 0
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                // Trigger download for legacy evicted `.icloud` placeholder files (`*.json.icloud`).
                if url.pathExtension == "icloud" {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    evictedCount += 1
                    continue
                }
                guard url.pathExtension == "json" else { continue }
                // Also detect macOS 14+ File Provider dataless items before blocking on coordination.
                if Self.isFileProviderDataless(at: url) {
                    try? fm.startDownloadingUbiquitousItem(at: url)
                    evictedCount += 1
                    continue
                }
                materialized.append(url)
            }
            return (materialized, evictedCount)
        }

        if failOnEvictedOrUnreadable && scanResult.evictedCount > 0 {
            throw DomainError.syncError(
                "\(scanResult.evictedCount) peer iCloud Drive ledger(s) are still downloading; retry sync shortly."
            )
        }

        var ledgers: [DeviceLedgerFile] = []
        for url in scanResult.urls {
            do {
                if let data = try await readCoordinatedData(at: url) {
                    let ledger = try decoder.decode(DeviceLedgerFile.self, from: data)
                    ledgers.append(ledger)
                }
            } catch {
                if failOnEvictedOrUnreadable {
                    if let domainError = error as? DomainError {
                        throw domainError
                    }
                    throw DomainError.syncError(
                        "Failed to read or decode peer ledger '\(url.lastPathComponent)': \(error.localizedDescription)"
                    )
                }
            }
        }
        return ledgers
    }

    private func triggerDownloadIfUbiquitousPlaceholder(at targetURL: URL) async {
        let placeholderURL = Self.ubiquitousPlaceholderURL(for: targetURL)
        await Self.runOffCooperativePool {
            let fm = FileManager.default
            if fm.fileExists(atPath: targetURL.path) {
                if Self.isFileProviderDataless(at: targetURL) {
                    try? fm.startDownloadingUbiquitousItem(at: targetURL)
                }
                return
            }
            if fm.fileExists(atPath: placeholderURL.path) {
                try? fm.startDownloadingUbiquitousItem(at: placeholderURL)
            }
        }
    }

    private func readCoordinatedData(at url: URL) async throws -> Data? {
        try await Self.runOffCooperativePool {
            guard FileManager.default.fileExists(atPath: url.path) else {
                return nil
            }
            var coordinatorError: NSError?
            var readResult: Result<Data, Error>?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            Self.runWithCoordinatorTimeout(coordinator: coordinator) {
                coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { coordinatedURL in
                    readResult = Result { try Data(contentsOf: coordinatedURL) }
                }
            }
            if let coordinatorError {
                throw DomainError.syncError("iCloud Drive read coordination failed: \(coordinatorError.localizedDescription)")
            }
            guard let readResult else { return nil }
            switch readResult {
            case .success(let data):
                return data
            case .failure(let error):
                throw DomainError.syncError("Failed to read iCloud Drive sync file: \(error.localizedDescription)")
            }
        }
    }

    private func writeCoordinatedData(
        _ data: Data,
        to url: URL,
        posixPermissions: mode_t? = nil
    ) async throws {
        try await Self.runOffCooperativePool {
            var coordinatorError: NSError?
            var writeError: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            Self.runWithCoordinatorTimeout(coordinator: coordinator) {
                coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { coordinatedURL in
                    do {
                        if let permissions = posixPermissions {
                            try Self.writeAtomicallyWithPermissions(data, to: coordinatedURL, permissions: permissions)
                        } else {
                            try data.write(to: coordinatedURL, options: .atomic)
                        }
                    } catch {
                        writeError = error
                    }
                }
            }
            if let coordinatorError {
                throw DomainError.syncError("iCloud Drive write coordination failed: \(coordinatorError.localizedDescription)")
            }
            if let writeError {
                if let domainError = writeError as? DomainError {
                    throw domainError
                }
                throw DomainError.syncError("Failed to write iCloud Drive sync file: \(writeError.localizedDescription)")
            }
        }
    }

    /// Atomically writes `data` to `destinationURL` via a sibling temporary file created with
    /// explicit `permissions` (e.g. `0o600`), `fchmod`, `fsync`, and `rename` so sensitive config
    /// files are never exposed with default `0644` permissions even transiently.
    private static func writeAtomicallyWithPermissions(
        _ data: Data,
        to destinationURL: URL,
        permissions: mode_t
    ) throws {
        let directoryURL = destinationURL.deletingLastPathComponent()
        let tempName = ".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString)"
        let tempURL = directoryURL.appendingPathComponent(tempName, isDirectory: false)
        let tempPath = tempURL.path

        let fd = tempPath.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, permissions)
        }
        guard fd >= 0 else {
            throw DomainError.syncError(
                "Failed to create secure temporary sync file (errno \(errno))."
            )
        }

        var didClose = false
        func cleanupOnFailure() {
            if !didClose {
                _ = Darwin.close(fd)
                didClose = true
            }
            _ = tempPath.withCString { Darwin.unlink($0) }
        }

        if Darwin.fchmod(fd, permissions) != 0 {
            let errCode = errno
            cleanupOnFailure()
            throw DomainError.syncError(
                "Failed to enforce POSIX permissions on sync file (errno \(errCode))."
            )
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return }
                var totalWritten = 0
                let count = rawBuffer.count
                while totalWritten < count {
                    let written = Darwin.write(
                        fd,
                        baseAddress.advanced(by: totalWritten),
                        count - totalWritten
                    )
                    if written <= 0 {
                        if written < 0 && errno == EINTR { continue }
                        let errCode = written < 0 ? errno : EIO
                        throw DomainError.syncError(
                            "Failed to write secure sync file (errno \(errCode), written \(written))."
                        )
                    }
                    totalWritten += written
                }
            }
        } catch {
            cleanupOnFailure()
            throw error
        }

        if Darwin.fsync(fd) != 0 {
            let errCode = errno
            cleanupOnFailure()
            throw DomainError.syncError(
                "Failed to flush secure sync file (errno \(errCode))."
            )
        }

        if Darwin.close(fd) != 0 {
            didClose = true
            let errCode = errno
            _ = tempPath.withCString { Darwin.unlink($0) }
            throw DomainError.syncError(
                "Failed to close secure sync file (errno \(errCode))."
            )
        }
        didClose = true

        let renameStatus = tempPath.withCString { src in
            destinationURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        if renameStatus != 0 {
            let errCode = errno
            _ = tempPath.withCString { Darwin.unlink($0) }
            throw DomainError.syncError(
                "Failed to atomically replace secure sync file (errno \(errCode))."
            )
        }
    }

    /// Reads the current Mac's hardware UUID via `Darwin.gethostuuid` (macOS only).
    public static func currentHardwareUUID() -> String? {
        #if os(macOS)
        var uuidBytes = [UInt8](repeating: 0, count: 16)
        var timeout = timespec(tv_sec: 1, tv_nsec: 0)
        let status = uuidBytes.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let baseAddress = buffer.baseAddress else { return -1 }
            return Darwin.gethostuuid(baseAddress, &timeout)
        }
        guard status == 0 else { return nil }
        let uuid = UUID(uuid: (
            uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3],
            uuidBytes[4], uuidBytes[5], uuidBytes[6], uuidBytes[7],
            uuidBytes[8], uuidBytes[9], uuidBytes[10], uuidBytes[11],
            uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]
        ))
        let string = uuid.uuidString
        guard string != "00000000-0000-0000-0000-000000000000" else { return nil }
        return string
        #else
        return nil
        #endif
    }

    /// Resolves a stable per-Mac device ID bound to the current Mac's hardware UUID hash so a Mac
    /// cloned via Migration Assistant or Time Machine restore automatically mints a fresh distinct
    /// `deviceId` instead of colliding with the original Mac.
    public static func resolveStableDeviceID(
        defaults: UserDefaults = .standard,
        hardwareUUIDProvider: () -> String? = ICloudDriveSyncTransport.currentHardwareUUID,
        hostNameProvider: () -> String = { ProcessInfo.processInfo.hostName }
    ) -> String {
        let rawHardwareUUID = hardwareUUIDProvider()?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let rawHardwareUUID, !rawHardwareUUID.isEmpty {
            let digest = SHA256.hash(data: Data(rawHardwareUUID.utf8))
            let hwHash = digest.map { String(format: "%02x", $0) }.joined()
            let hwTag = String(hwHash.prefix(8))
            let scopedKey = "\(deviceIDDefaultsKey).\(hwTag)"

            if let existingScoped = defaults.string(forKey: scopedKey), !existingScoped.isEmpty {
                defaults.set(existingScoped, forKey: deviceIDDefaultsKey)
                defaults.set(hwHash, forKey: deviceHardwareHashDefaultsKey)
                return existingScoped
            }

            if let existingLegacy = defaults.string(forKey: deviceIDDefaultsKey),
               !existingLegacy.isEmpty,
               defaults.string(forKey: deviceHardwareHashDefaultsKey) == hwHash {
                defaults.set(existingLegacy, forKey: scopedKey)
                return existingLegacy
            }

            let generated = makeDeviceID(hostName: hostNameProvider(), hardwareTag: hwTag)
            defaults.set(generated, forKey: scopedKey)
            defaults.set(generated, forKey: deviceIDDefaultsKey)
            defaults.set(hwHash, forKey: deviceHardwareHashDefaultsKey)
            return generated
        }

        if let existing = defaults.string(forKey: deviceIDDefaultsKey), !existing.isEmpty {
            return existing
        }
        let generated = makeDeviceID(hostName: hostNameProvider(), hardwareTag: nil)
        defaults.set(generated, forKey: deviceIDDefaultsKey)
        return generated
    }

    private static func makeDeviceID(hostName: String, hardwareTag: String?) -> String {
        let trimmedHost = hostName.hasSuffix(".local")
            ? String(hostName.dropLast(".local".count))
            : hostName
        let hostSlug = trimmedHost
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .prefix(3)
            .joined(separator: "-")
        let base = hostSlug.isEmpty ? "mac" : hostSlug
        let shortUUID = UUID().uuidString.prefix(8).lowercased()
        if let hardwareTag, !hardwareTag.isEmpty {
            return "\(base)-\(hardwareTag)-\(shortUUID)"
        }
        return "\(base)-\(shortUUID)"
    }
}

// MARK: - Adaptive Cloud Sync Transport (CloudKit Primary + iCloud Drive Fallback)

/// Selects native Apple CloudKit (`CKSyncEngine`) when the app is signed with valid CloudKit
/// entitlements and an active iCloud account, and automatically falls back to private
/// iCloud Drive sync (`ICloudDriveSyncTransport`) for ad-hoc/locally built macOS apps.
///
/// Change tokens are tagged and namespaced per backend so switching between CloudKit and
/// iCloud Drive cleanly ignores incompatible tokens without corrupting either backend's cursor.
public actor AdaptiveCloudSyncTransport: CloudSyncTransport, GuideSnapshotTransporting {
    public enum ActiveBackend: String, Sendable, Equatable {
        case cloudKit
        case iCloudDrive
        case unavailable

        public var displayName: String {
            switch self {
            case .cloudKit:
                return "iCloud CloudKit (Private DB)"
            case .iCloudDrive:
                return ICloudDriveSyncTransport.backendDisplayName
            case .unavailable:
                return "Unavailable"
            }
        }
    }

    private struct NamespacedChangeToken: Sendable, Codable {
        static let formatVersion = "tg_adaptive_token_v1"

        var format: String
        var backend: String
        var token: Data?
        var tokensByBackend: [String: Data]?

        init(
            backend: ActiveBackend,
            token: Data?,
            tokensByBackend: [String: Data]
        ) {
            self.format = Self.formatVersion
            self.backend = backend.rawValue
            self.token = token
            self.tokensByBackend = tokensByBackend
        }
    }

    private struct LegacyDriveChangeTokenProbe: Decodable {
        var seenRevisionsByDevice: [String: UInt64]
    }

    private static let defaultBackendProbeCacheTTL: TimeInterval = 20.0

    private let cloudKitTransport: any CloudSyncTransport
    private let iCloudDriveTransport: ICloudDriveSyncTransport
    private let backendProbeCacheTTL: TimeInterval
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var cachedBackendProbe: (backend: ActiveBackend, probedAt: TimeInterval)?

    public init(
        cloudKitTransport: any CloudSyncTransport = CloudKitSyncTransport(),
        iCloudDriveTransport: ICloudDriveSyncTransport = ICloudDriveSyncTransport(),
        backendProbeCacheTTL: TimeInterval? = nil
    ) {
        self.cloudKitTransport = cloudKitTransport
        self.iCloudDriveTransport = iCloudDriveTransport
        if let backendProbeCacheTTL {
            self.backendProbeCacheTTL = max(0, backendProbeCacheTTL)
        } else {
            self.backendProbeCacheTTL = (cloudKitTransport is CloudKitSyncTransport)
                ? Self.defaultBackendProbeCacheTTL
                : 0
        }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.encoder = enc
        self.decoder = JSONDecoder()
    }

    public func activeBackend() async -> ActiveBackend {
        if backendProbeCacheTTL > 0,
           let cached = cachedBackendProbe,
           ProcessInfo.processInfo.systemUptime - cached.probedAt < backendProbeCacheTTL {
            return cached.backend
        }
        let resolved = await probeActiveBackend()
        if backendProbeCacheTTL > 0 {
            cachedBackendProbe = (backend: resolved, probedAt: ProcessInfo.processInfo.systemUptime)
        }
        return resolved
    }

    private func probeActiveBackend() async -> ActiveBackend {
        if let realCloudKit = cloudKitTransport as? CloudKitSyncTransport {
            switch await realCloudKit.accountAvailabilityState() {
            case .available:
                return .cloudKit
            case .transientError:
                // Avoid silently flipping an entitled CloudKit build onto iCloud Drive
                // during a transient CloudKit/network outage (prevents split-brain).
                return .unavailable
            case .unavailable:
                // Reserve iCloud Drive fallback strictly for unentitled / ad-hoc builds;
                // never split-brain an entitled CloudKit build onto iCloud Drive.
                if await realCloudKit.hasCloudKitEntitlement() {
                    return .unavailable
                }
                break
            }
        } else if await cloudKitTransport.checkAccountAvailability() {
            return .cloudKit
        }
        if await iCloudDriveTransport.checkAccountAvailability() {
            return .iCloudDrive
        }
        return .unavailable
    }

    public func activeBackendDisplayName() async -> String {
        await activeBackend().displayName
    }

    public func checkAccountAvailability() async -> Bool {
        await activeBackend() != .unavailable
    }

    public func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
        switch await activeBackend() {
        case .cloudKit:
            try await cloudKitTransport.pushRecords(records)
        case .iCloudDrive:
            try await iCloudDriveTransport.pushRecords(records)
        case .unavailable:
            throw DomainError.syncError("iCloud account is unavailable.")
        }
    }

    public func pullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?) {
        switch await activeBackend() {
        case .cloudKit:
            let (backendToken, preservedMap) = extractToken(for: .cloudKit, from: sinceToken)
            let result = try await cloudKitTransport.pullRecords(sinceToken: backendToken)
            let wrapped = wrapToken(result.nextToken, for: .cloudKit, preserving: preservedMap)
            return (records: result.records, nextToken: wrapped)

        case .iCloudDrive:
            let (backendToken, preservedMap) = extractToken(for: .iCloudDrive, from: sinceToken)
            let result = try await iCloudDriveTransport.pullRecords(sinceToken: backendToken)
            let wrapped = wrapToken(result.nextToken, for: .iCloudDrive, preserving: preservedMap)
            return (records: result.records, nextToken: wrapped)

        case .unavailable:
            throw DomainError.syncError("iCloud account is unavailable.")
        }
    }

    /// Inspects whether an existing TubeGuide backup exists on the active sync backend for initial-setup restore.
    public func inspectBackupSummary() async -> CloudBackupSummary? {
        let driveSummary = await iCloudDriveTransport.inspectBackupSummary()
        let backend = await activeBackend()
        if backend == .cloudKit {
            if let ckTransport = cloudKitTransport as? CloudKitSyncTransport,
               let ckSummary = await ckTransport.inspectCachedBackupSummary(mergingWith: driveSummary) {
                return ckSummary
            }
            if let inMemory = cloudKitTransport as? InMemoryCloudSyncTransport {
                let records = await inMemory.allStoredRecords()
                if !records.isEmpty {
                    var themeCount = 0
                    var watchCount = 0
                    var blockedCount = 0
                    var hasSettings = false
                    var latestAt: Int?
                    for env in records {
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
                        backendName: ActiveBackend.cloudKit.displayName,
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
            }
        }
        return driveSummary
    }

    public func saveOAuthClientConfiguration(_ config: CloudSyncedOAuthClient) async throws {
        try await iCloudDriveTransport.saveOAuthClientConfiguration(config)
    }

    public func loadOAuthClientConfiguration() async -> CloudSyncedOAuthClient? {
        await iCloudDriveTransport.loadOAuthClientConfiguration()
    }

    public func deleteOAuthClientConfiguration() async throws {
        try await iCloudDriveTransport.deleteOAuthClientConfiguration()
    }

    public func saveAuthSession(
        oauthTokens: OAuthTokenSet?,
        mediaCookies: [SyncedHTTPCookie],
        updatedAt: Int = Int(Date().timeIntervalSince1970)
    ) async throws {
        try await iCloudDriveTransport.saveAuthSession(
            oauthTokens: oauthTokens,
            mediaCookies: mediaCookies,
            updatedAt: updatedAt
        )
    }

    public func loadLatestAuthSession(now: Date = Date()) async -> CloudSyncedAuthSession? {
        await iCloudDriveTransport.loadLatestAuthSession(now: now)
    }

    public func deleteAllAuthSessions() async throws {
        try await iCloudDriveTransport.deleteAllAuthSessions()
    }

    public func currentDeviceId() async -> String {
        await iCloudDriveTransport.currentDeviceId()
    }

    public func saveGuideSnapshot(_ snapshot: CloudGuideSnapshot) async throws {
        try await iCloudDriveTransport.saveGuideSnapshot(snapshot)
    }

    public func loadAllGuideSnapshots() async -> [CloudGuideSnapshot] {
        await iCloudDriveTransport.loadAllGuideSnapshots()
    }

    public func loadLatestGuideSnapshot(excludingOwnDevice: Bool) async -> CloudGuideSnapshot? {
        await iCloudDriveTransport.loadLatestGuideSnapshot(excludingOwnDevice: excludingOwnDevice)
    }

    public func loadMergedChannelCatalog() async -> [Channel] {
        await iCloudDriveTransport.loadMergedChannelCatalog()
    }

    public func saveMediaCatalog(_ catalog: CloudMediaCatalog) async throws {
        try await iCloudDriveTransport.saveMediaCatalog(catalog)
    }

    public func loadPeerMediaCatalogs(excludingOwnDevice: Bool) async -> [CloudMediaCatalog] {
        await iCloudDriveTransport.loadPeerMediaCatalogs(excludingOwnDevice: excludingOwnDevice)
    }

    public func loadPeerMediaCatalogs(
        excludingOwnDevice: Bool,
        seenRevisionsByDevice: [String: UInt64]
    ) async -> [CloudMediaCatalog] {
        await iCloudDriveTransport.loadPeerMediaCatalogs(
            excludingOwnDevice: excludingOwnDevice,
            seenRevisionsByDevice: seenRevisionsByDevice
        )
    }

    // MARK: - Namespaced Token Helpers

    private func extractToken(
        for targetBackend: ActiveBackend,
        from rawToken: Data?
    ) -> (backendToken: Data?, tokensByBackend: [String: Data]) {
        guard let rawToken else {
            return (nil, [:])
        }

        if let wrapped = try? decoder.decode(NamespacedChangeToken.self, from: rawToken),
           wrapped.format == NamespacedChangeToken.formatVersion {
            var map = wrapped.tokensByBackend ?? [:]
            if let token = wrapped.token, map[wrapped.backend] == nil {
                map[wrapped.backend] = token
            }
            return (map[targetBackend.rawValue], map)
        }

        // Legacy unwrapped token migration: detect whether it belongs to iCloud Drive or CloudKit
        // so an incompatible legacy token is never fed into the wrong backend.
        let isLegacyDriveToken = (try? decoder.decode(LegacyDriveChangeTokenProbe.self, from: rawToken)) != nil
        if isLegacyDriveToken {
            let map = [ActiveBackend.iCloudDrive.rawValue: rawToken]
            return (targetBackend == .iCloudDrive ? rawToken : nil, map)
        } else {
            let map = [ActiveBackend.cloudKit.rawValue: rawToken]
            return (targetBackend == .cloudKit ? rawToken : nil, map)
        }
    }

    private func wrapToken(
        _ newToken: Data?,
        for backend: ActiveBackend,
        preserving existingMap: [String: Data]
    ) -> Data? {
        var updatedMap = existingMap
        if let newToken {
            updatedMap[backend.rawValue] = newToken
        } else {
            updatedMap.removeValue(forKey: backend.rawValue)
        }
        guard newToken != nil || !updatedMap.isEmpty else {
            return nil
        }
        let wrapper = NamespacedChangeToken(
            backend: backend,
            token: newToken,
            tokensByBackend: updatedMap
        )
        return try? encoder.encode(wrapper)
    }
}
