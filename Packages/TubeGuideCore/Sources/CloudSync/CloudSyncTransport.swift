import Foundation
import TubeGuideDomain

/// Abstraction over private cloud record transport (implemented by `CloudKitSyncTransport`
/// for production macOS/tvOS and `InMemoryCloudSyncTransport` for deterministic offline tests).
public protocol CloudSyncTransport: Sendable {
    func checkAccountAvailability() async -> Bool
    func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws
    func pullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?)
}

/// Shared simulated private CloudKit zone with monotonic change-token tracking and
/// server-side Last-Write-Wins (LWW) conflict merging for end-to-end offline multi-device tests.
public actor InMemoryCloudSyncTransport: CloudSyncTransport {
    private struct StoredEntry: Sendable {
        var envelope: CloudSyncRecordEnvelope
        var revision: UInt64
    }

    private struct ChangeTokenPayload: Sendable, Codable {
        var zoneName: String
        var revision: UInt64
    }

    public let zoneName: String

    private var accountAvailable: Bool
    private var simulatedFailure: DomainError?
    private var entriesByRecordName: [String: StoredEntry] = [:]
    private var currentRevision: UInt64 = 0
    private var availabilityChecks: Int = 0
    private var pushCalls: Int = 0
    private var pullCalls: Int = 0

    public init(
        accountAvailable: Bool = true,
        zoneName: String = CloudKitRecordMapper.defaultZoneName
    ) {
        self.accountAvailable = accountAvailable
        self.zoneName = zoneName
    }

    // MARK: - CloudSyncTransport

    public func checkAccountAvailability() async -> Bool {
        availabilityChecks += 1
        return accountAvailable
    }

    public func pushRecords(_ records: [CloudSyncRecordEnvelope]) async throws {
        pushCalls += 1
        if let simulatedFailure {
            throw simulatedFailure
        }
        guard accountAvailable else {
            throw DomainError.syncError("iCloud account is unavailable.")
        }

        for envelope in records {
            mergeServerRecord(envelope, bypassLWW: false)
        }
    }

    public func pullRecords(sinceToken: Data?) async throws -> (records: [CloudSyncRecordEnvelope], nextToken: Data?) {
        pullCalls += 1
        if let simulatedFailure {
            throw simulatedFailure
        }
        guard accountAvailable else {
            throw DomainError.syncError("iCloud account is unavailable.")
        }

        let sinceRevision: UInt64
        if let sinceToken {
            do {
                let decoded = try JSONDecoder().decode(ChangeTokenPayload.self, from: sinceToken)
                guard decoded.zoneName == zoneName else {
                    throw DomainError.syncError(
                        "Change token zone '\(decoded.zoneName)' does not match '\(zoneName)'."
                    )
                }
                sinceRevision = decoded.revision
            } catch let domainError as DomainError {
                throw domainError
            } catch {
                throw DomainError.syncError("Invalid in-memory sync change token: \(error.localizedDescription)")
            }
        } else {
            sinceRevision = 0
        }

        let changedEntries = entriesByRecordName.values
            .filter { $0.revision > sinceRevision }
            .sorted { lhs, rhs in
                if lhs.revision != rhs.revision {
                    return lhs.revision < rhs.revision
                }
                return lhs.envelope.recordName < rhs.envelope.recordName
            }

        let nextTokenPayload = ChangeTokenPayload(zoneName: zoneName, revision: currentRevision)
        let nextTokenData: Data
        do {
            nextTokenData = try JSONEncoder().encode(nextTokenPayload)
        } catch {
            throw DomainError.syncError("Failed to encode sync change token: \(error.localizedDescription)")
        }

        return (records: changedEntries.map(\.envelope), nextToken: nextTokenData)
    }

    // MARK: - Test Controls & Inspection

    public func setAccountAvailable(_ available: Bool) {
        self.accountAvailable = available
    }

    public func setSimulatedFailure(_ error: DomainError?) {
        self.simulatedFailure = error
    }

    /// Directly injects records into the simulated server zone (optionally bypassing LWW
    /// so tests can construct stale-remote delivery scenarios cleanly).
    public func seedRecords(_ records: [CloudSyncRecordEnvelope], bypassLWW: Bool = false) {
        for envelope in records {
            mergeServerRecord(envelope, bypassLWW: bypassLWW)
        }
    }

    public func allStoredRecords() -> [CloudSyncRecordEnvelope] {
        entriesByRecordName.values
            .sorted { $0.revision < $1.revision }
            .map(\.envelope)
    }

    public func storedRecord(named recordName: String) -> CloudSyncRecordEnvelope? {
        entriesByRecordName[recordName]?.envelope
    }

    public func availabilityCheckCount() -> Int {
        availabilityChecks
    }

    public func pushCallCount() -> Int {
        pushCalls
    }

    public func pullCallCount() -> Int {
        pullCalls
    }

    public func resetCallCounts() {
        availabilityChecks = 0
        pushCalls = 0
        pullCalls = 0
    }

    // MARK: - Server LWW Merge

    private func mergeServerRecord(_ envelope: CloudSyncRecordEnvelope, bypassLWW: Bool) {
        let key = envelope.recordName
        if let existing = entriesByRecordName[key], !bypassLWW {
            guard envelope.updatedAt > existing.envelope.updatedAt else {
                return
            }
        }
        currentRevision += 1
        entriesByRecordName[key] = StoredEntry(envelope: envelope, revision: currentRevision)
    }
}
