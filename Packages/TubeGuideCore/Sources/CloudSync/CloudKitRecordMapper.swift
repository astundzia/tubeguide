import CloudKit
import Foundation
import TubeGuideDomain

/// Losslessly maps `CloudSyncRecordEnvelope` values to and from CloudKit `CKRecord` instances
/// inside TubeGuide's custom private record zone (`TubeGuideSyncZone`).
public struct CloudKitRecordMapper: Sendable {
    public static let defaultContainerIdentifier: String = ConfigConstants.cloudKitContainerId
    public static let defaultZoneName: String = "TubeGuideSyncZone"

    private final class SharedJSONCodec: @unchecked Sendable {
        static let shared = SharedJSONCodec()

        private let sortedEncoder: JSONEncoder
        private let decoder: JSONDecoder

        private init() {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            self.sortedEncoder = encoder
            self.decoder = JSONDecoder()
        }

        func encode<T: Encodable>(_ value: T) throws -> Data {
            try sortedEncoder.encode(value)
        }

        func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
            try decoder.decode(type, from: data)
        }
    }

    public enum FieldKey {
        public static let payloadJSON = "payloadJSON"
        public static let updatedAt = "updatedAt"
        public static let isDeleted = "isDeleted"
        public static let schemaVersion = "schemaVersion"
    }

    public let containerIdentifier: String
    public let zoneName: String

    public init(
        containerIdentifier: String = CloudKitRecordMapper.defaultContainerIdentifier,
        zoneName: String = CloudKitRecordMapper.defaultZoneName
    ) {
        self.containerIdentifier = containerIdentifier
        self.zoneName = zoneName
    }

    /// Private custom zone identifier (`TubeGuideSyncZone`) owned by the current iCloud user.
    public var zoneID: CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zoneName, ownerName: CKCurrentUserDefaultName)
    }

    /// Constructs the custom `CKRecordZone` descriptor for the private database.
    public func makeRecordZone() -> CKRecordZone {
        CKRecordZone(zoneID: zoneID)
    }

    /// Deterministic `CKRecord.ID` for a given sync envelope inside `zoneID`.
    public func recordID(for envelope: CloudSyncRecordEnvelope) -> CKRecord.ID {
        CKRecord.ID(recordName: envelope.recordName, zoneID: zoneID)
    }

    /// Deterministic `CKRecord.ID` for a logical record name inside `zoneID`.
    public func recordID(named recordName: String) -> CKRecord.ID {
        CKRecord.ID(recordName: recordName, zoneID: zoneID)
    }

    /// Creates a new `CKRecord` representing `envelope` in the private sync zone.
    public func makeCKRecord(from envelope: CloudSyncRecordEnvelope) throws -> CKRecord {
        let record = CKRecord(
            recordType: envelope.recordType,
            recordID: recordID(for: envelope)
        )
        try populate(record, from: envelope)
        return record
    }

    /// Encodes `envelope` fields onto an existing `CKRecord` (preserving CloudKit system
    /// metadata and change tags during conflict updates).
    public func populate(_ record: CKRecord, from envelope: CloudSyncRecordEnvelope) throws {
        guard record.recordType == envelope.recordType else {
            throw DomainError.invalidInput(
                "CKRecord recordType '\(record.recordType)' does not match envelope recordType '\(envelope.recordType)'."
            )
        }

        let payloadData: Data
        do {
            payloadData = try SharedJSONCodec.shared.encode(envelope.payload)
        } catch {
            throw DomainError.decodingError(
                "Failed to encode CloudSyncRecordEnvelope payload (\(envelope.recordName)): \(error.localizedDescription)"
            )
        }

        guard let payloadString = String(data: payloadData, encoding: .utf8) else {
            throw DomainError.decodingError(
                "Failed to convert encoded payload to UTF-8 string for \(envelope.recordName)."
            )
        }

        record[FieldKey.payloadJSON] = payloadString as CKRecordValue
        record[FieldKey.updatedAt] = Int64(envelope.updatedAt) as CKRecordValue
        record[FieldKey.isDeleted] = Int64(envelope.isDeleted ? 1 : 0) as CKRecordValue
        record[FieldKey.schemaVersion] = Int64(envelope.schemaVersion) as CKRecordValue
    }

    /// Decodes a `CKRecord` back into a `CloudSyncRecordEnvelope`, validating required fields
    /// and record identity consistency.
    public func decodeEnvelope(from record: CKRecord) throws -> CloudSyncRecordEnvelope {
        guard let payloadString = record[FieldKey.payloadJSON] as? String,
              let payloadData = payloadString.data(using: .utf8) else {
            throw DomainError.decodingError(
                "CKRecord '\(record.recordID.recordName)' is missing valid '\(FieldKey.payloadJSON)' string."
            )
        }

        guard let updatedAt = Self.extractInt(from: record[FieldKey.updatedAt]) else {
            throw DomainError.decodingError(
                "CKRecord '\(record.recordID.recordName)' is missing valid '\(FieldKey.updatedAt)' integer."
            )
        }

        guard let isDeleted = Self.extractBool(from: record[FieldKey.isDeleted]) else {
            throw DomainError.decodingError(
                "CKRecord '\(record.recordID.recordName)' is missing valid '\(FieldKey.isDeleted)' flag."
            )
        }

        guard let schemaVersion = Self.extractInt(from: record[FieldKey.schemaVersion]),
              schemaVersion >= 1 else {
            throw DomainError.decodingError(
                "CKRecord '\(record.recordID.recordName)' is missing valid '\(FieldKey.schemaVersion)' integer."
            )
        }

        guard schemaVersion <= CloudSyncRecordEnvelope.currentSchemaVersion else {
            throw DomainError.decodingError(
                "CKRecord '\(record.recordID.recordName)' uses unsupported future schemaVersion \(schemaVersion) (max supported: \(CloudSyncRecordEnvelope.currentSchemaVersion))."
            )
        }

        let payload: CloudSyncRecordEnvelope.Payload
        do {
            payload = try SharedJSONCodec.shared.decode(CloudSyncRecordEnvelope.Payload.self, from: payloadData)
        } catch {
            throw DomainError.decodingError(
                "Failed to decode payload JSON for CKRecord '\(record.recordID.recordName)': \(error.localizedDescription)"
            )
        }

        let envelope = CloudSyncRecordEnvelope(
            payload: payload,
            updatedAt: updatedAt,
            isDeleted: isDeleted,
            schemaVersion: schemaVersion
        )

        guard record.recordType == envelope.recordType else {
            throw DomainError.decodingError(
                "CKRecord type mismatch for '\(record.recordID.recordName)': expected '\(envelope.recordType)', got '\(record.recordType)'."
            )
        }

        guard record.recordID.recordName == envelope.recordName else {
            throw DomainError.decodingError(
                "CKRecord name mismatch: expected '\(envelope.recordName)', got '\(record.recordID.recordName)'."
            )
        }

        return envelope
    }

    /// Forward-compatible decode helper for remote sync pulls:
    /// - Returns `nil` for unknown future `recordType` values or `schemaVersion` values newer than
    ///   `CloudSyncRecordEnvelope.currentSchemaVersion` so older builds skip them cleanly without
    ///   stripping future fields or crashing the pull.
    /// - Throws `DomainError.decodingError` for genuinely malformed records of a supported schema/type.
    public func decodeSupportedEnvelope(from record: CKRecord) throws -> CloudSyncRecordEnvelope? {
        guard CloudSyncRecordType(rawValue: record.recordType) != nil else {
            return nil
        }
        if let schemaVersion = Self.extractInt(from: record[FieldKey.schemaVersion]),
           schemaVersion > CloudSyncRecordEnvelope.currentSchemaVersion {
            return nil
        }
        return try decodeEnvelope(from: record)
    }

    /// Decodes a JSON array of `CloudSyncRecordEnvelope` values element-by-element so a single
    /// unknown future record type, newer `schemaVersion`, or corrupted entry does not drop the
    /// remaining valid records. Throws if the top-level JSON payload itself is not a valid array.
    public static func decodeEnvelopeArrayResiliently(from data: Data) throws -> [CloudSyncRecordEnvelope] {
        let boxes: [LossyCloudSyncEnvelopeBox]
        do {
            boxes = try SharedJSONCodec.shared.decode([LossyCloudSyncEnvelopeBox].self, from: data)
        } catch {
            throw DomainError.decodingError(
                "Failed to decode envelope array JSON: \(error.localizedDescription)"
            )
        }
        return boxes.compactMap(\.envelope)
    }

    /// Decodes a JSON dictionary (`[String: CloudSyncRecordEnvelope]`) entry-by-entry so a single
    /// unknown future record type, newer `schemaVersion`, or corrupted entry does not drop an
    /// entire peer ledger or local snapshot map. Throws if the top-level JSON is not a valid object.
    public static func decodeEnvelopeDictionaryResiliently(
        from data: Data
    ) throws -> [String: CloudSyncRecordEnvelope] {
        let boxes: [String: LossyCloudSyncEnvelopeBox]
        do {
            boxes = try SharedJSONCodec.shared.decode([String: LossyCloudSyncEnvelopeBox].self, from: data)
        } catch {
            throw DomainError.decodingError(
                "Failed to decode envelope dictionary JSON: \(error.localizedDescription)"
            )
        }
        var result: [String: CloudSyncRecordEnvelope] = [:]
        result.reserveCapacity(boxes.count)
        for (key, box) in boxes {
            if let envelope = box.envelope {
                result[key] = envelope
            }
        }
        return result
    }

    // MARK: - Field Extraction Helpers

    private static func extractInt(from value: (any CKRecordValueProtocol)?) -> Int? {
        if let int64Value = value as? Int64 {
            return Int(int64Value)
        }
        if let intValue = value as? Int {
            return intValue
        }
        if let number = value as? NSNumber {
            return number.intValue
        }
        return nil
    }

    private static func extractBool(from value: (any CKRecordValueProtocol)?) -> Bool? {
        if let int64Value = value as? Int64 {
            return int64Value != 0
        }
        if let boolValue = value as? Bool {
            return boolValue
        }
        if let intValue = value as? Int {
            return intValue != 0
        }
        if let number = value as? NSNumber {
            return number.int64Value != 0
        }
        return nil
    }
}
