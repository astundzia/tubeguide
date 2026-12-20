import CryptoKit
import Foundation
import TubeGuideDomain

/// Canonical CloudKit record types for TubeGuide's durable private-database sync schema.
public enum CloudSyncRecordType: String, Sendable, Codable, CaseIterable, Hashable {
    case theme = "TGTheme"
    case themeChannel = "TGThemeChannel"
    case blockedChannel = "TGBlockedChannel"
    case themeExclusion = "TGThemeExclusion"
    case settings = "TGSettings"
    case watchLedger = "TGWatchLedger"
}

/// Versioned, Last-Write-Wins (LWW) sync envelope with tombstone support wrapping each
/// durable TubeGuide record synchronized across macOS and tvOS devices.
public struct CloudSyncRecordEnvelope: Sendable, Codable, Equatable, Hashable {
    public static let currentSchemaVersion: Int = 1

    /// Canonical durable record payloads (Section 8.5 of the Technical Specification).
    public enum Payload: Sendable, Codable, Equatable, Hashable {
        case theme(Theme)
        case themeChannel(ThemeChannel)
        case blockedChannel(channelId: String, title: String, isBlocked: Bool)
        case themeExclusion(ThemeExcludedChannel)
        case settings(CurationSettings)
        case watchLedger(WatchHistoryEntry)
    }

    public var payload: Payload
    public var updatedAt: Int
    public var isDeleted: Bool
    public var schemaVersion: Int

    private enum CodingKeys: String, CodingKey {
        case payload
        case updatedAt
        case isDeleted
        case schemaVersion
    }

    public init(
        payload: Payload,
        updatedAt: Int,
        isDeleted: Bool = false,
        schemaVersion: Int = CloudSyncRecordEnvelope.currentSchemaVersion
    ) {
        self.payload = payload
        self.updatedAt = updatedAt
        self.isDeleted = isDeleted
        self.schemaVersion = schemaVersion
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.payload = try container.decode(Payload.self, forKey: .payload)
        self.updatedAt = try container.decode(Int.self, forKey: .updatedAt)
        self.isDeleted = try container.decodeIfPresent(Bool.self, forKey: .isDeleted) ?? false
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(payload, forKey: .payload)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(isDeleted, forKey: .isDeleted)
        try container.encode(schemaVersion, forKey: .schemaVersion)
    }

    /// Returns `true` when this envelope uses a schema version supported by this build.
    public var isSupportedSchemaVersion: Bool {
        schemaVersion >= 1 && schemaVersion <= Self.currentSchemaVersion
    }

    /// Strongly typed CloudKit record type for this envelope's payload.
    public var syncRecordType: CloudSyncRecordType {
        switch payload {
        case .theme:
            return .theme
        case .themeChannel:
            return .themeChannel
        case .blockedChannel:
            return .blockedChannel
        case .themeExclusion:
            return .themeExclusion
        case .settings:
            return .settings
        case .watchLedger:
            return .watchLedger
        }
    }

    /// CloudKit `CKRecord.RecordType` string.
    public var recordType: String {
        syncRecordType.rawValue
    }

    /// Deterministic, collision-free CloudKit record name so identical logical entities
    /// resolve to identical `CKRecord.ID` values across every device.
    public var recordName: String {
        Self.recordName(for: payload)
    }

    /// Computes the deterministic record name for a given payload.
    public static func recordName(for payload: Payload) -> String {
        switch payload {
        case .theme(let theme):
            return SyncRecordKeyFormatter.themeRecordName(themeId: theme.themeId)
        case .themeChannel(let mapping):
            return SyncRecordKeyFormatter.themeChannelRecordName(themeId: mapping.themeId, channelId: mapping.channelId)
        case .blockedChannel(let channelId, _, _):
            return SyncRecordKeyFormatter.blockedChannelRecordName(channelId: channelId)
        case .themeExclusion(let exclusion):
            return SyncRecordKeyFormatter.themeExclusionRecordName(themeId: exclusion.themeId, channelId: exclusion.channelId)
        case .settings:
            return SyncRecordKeyFormatter.curationSettingsRecordName
        case .watchLedger(let entry):
            return SyncRecordKeyFormatter.watchLedgerRecordName(videoId: entry.videoId)
        }
    }

    /// Canonical SHA-256 hex digest of this envelope's payload using sorted-key JSON encoding,
    /// used as a deterministic tie-breaker when two distinct envelopes share the exact same
    /// `(updatedAt, isDeleted)` tuple.
    public func canonicalPayloadSHA256() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(payload)) ?? Data(recordName.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Unified strict total-order Last-Write-Wins (LWW) comparator shared across
    /// `CloudSyncService`, `CloudKitSyncTransport`, `ICloudDriveSyncTransport`, and
    /// `InMemoryCloudSyncTransport`.
    ///
    /// For any two distinct envelopes (`self != other`), exactly one of `a.winsLWW(over: b)`
    /// or `b.winsLWW(over: a)` returns `true`, eliminating equal-timestamp sync livelocks
    /// regardless of pull/push direction or device ID ordering.
    public func winsLWW(over other: CloudSyncRecordEnvelope) -> Bool {
        if updatedAt != other.updatedAt {
            return updatedAt > other.updatedAt
        }
        if isDeleted != other.isDeleted {
            return isDeleted && !other.isDeleted
        }
        if payload == other.payload {
            return false
        }
        return canonicalPayloadSHA256() > other.canonicalPayloadSHA256()
    }

    // MARK: - Convenience Constructors

    public static func theme(
        _ theme: Theme,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(payload: .theme(theme), updatedAt: updatedAt, isDeleted: isDeleted)
    }

    public static func themeChannel(
        _ themeChannel: ThemeChannel,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(payload: .themeChannel(themeChannel), updatedAt: updatedAt, isDeleted: isDeleted)
    }

    public static func blockedChannel(
        channelId: String,
        title: String,
        isBlocked: Bool,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(
            payload: .blockedChannel(channelId: channelId, title: title, isBlocked: isBlocked),
            updatedAt: updatedAt,
            isDeleted: isDeleted
        )
    }

    public static func themeExclusion(
        _ exclusion: ThemeExcludedChannel,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(payload: .themeExclusion(exclusion), updatedAt: updatedAt, isDeleted: isDeleted)
    }

    public static func settings(
        _ settings: CurationSettings,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(payload: .settings(settings), updatedAt: updatedAt, isDeleted: isDeleted)
    }

    public static func watchLedger(
        _ entry: WatchHistoryEntry,
        updatedAt: Int,
        isDeleted: Bool = false
    ) -> CloudSyncRecordEnvelope {
        CloudSyncRecordEnvelope(payload: .watchLedger(entry), updatedAt: updatedAt, isDeleted: isDeleted)
    }

    // MARK: - Identifier Escaping

    private static func escapeIdentifier(_ raw: String) -> String {
        SyncRecordKeyFormatter.escapeIdentifier(raw)
    }
}

// MARK: - Internal Forward-Compatible JSON Helpers

internal struct DynamicCodingKey: CodingKey, Sendable {
    var stringValue: String
    var intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }

    init(unchecked stringValue: String) {
        self.stringValue = stringValue
        self.intValue = nil
    }
}

/// Lossless JSON value tree used to preserve unrecognized/future-schema sync entries verbatim
/// when decoding and re-encoding per-device sync ledgers.
internal enum AnyCodableJSON: Sendable, Codable, Equatable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([AnyCodableJSON])
    case object([String: AnyCodableJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([AnyCodableJSON].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: AnyCodableJSON].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value encountered during resilient decode."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let values):
            try container.encode(values)
        case .object(let dict):
            try container.encode(dict)
        }
    }
}

/// Per-entry resilient wrapper for decoding `CloudSyncRecordEnvelope` inside arrays or dictionaries.
/// Never throws on an individual unsupported future-schema or malformed entry so container
/// iteration always advances cleanly.
internal struct LossyCloudSyncEnvelopeBox: Sendable, Decodable {
    let envelope: CloudSyncRecordEnvelope?
    let rawJSON: AnyCodableJSON?

    init(from decoder: Decoder) throws {
        if let decoded = try? CloudSyncRecordEnvelope(from: decoder),
           decoded.isSupportedSchemaVersion {
            self.envelope = decoded
            self.rawJSON = nil
        } else {
            self.envelope = nil
            self.rawJSON = try? AnyCodableJSON(from: decoder)
        }
    }
}
