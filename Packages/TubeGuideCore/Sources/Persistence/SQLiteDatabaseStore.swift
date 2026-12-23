import Darwin
import Foundation
import SQLite3
import TubeGuideDomain

/// Metadata describing an automatic quarantine and recovery of a corrupt on-disk SQLite database.
public struct DatabaseCorruptionRecovery: Sendable, Equatable {
    public let originalURL: URL
    public let quarantinedURL: URL
    public let quarantinedSidecarURLs: [URL]
    public let reason: String

    public init(
        originalURL: URL,
        quarantinedURL: URL,
        quarantinedSidecarURLs: [URL],
        reason: String
    ) {
        self.originalURL = originalURL
        self.quarantinedURL = quarantinedURL
        self.quarantinedSidecarURLs = quarantinedSidecarURLs
        self.reason = reason
    }
}

/// Thread-safe actor implementing `DatabaseStore` backed by SQLite3 in WAL mode
/// with foreign key enforcement and versioned schema migrations.
public actor SQLiteDatabaseStore: DatabaseStore {
    private static let curationSettingsKey = "curation_settings"
    private static let sqlInClauseBatchSize = 500
    private static let defaultBackupBusyTimeoutSec: TimeInterval = 10.0
    private static let defaultBackupMaxBusyRetries: Int = 2_000
    private static let backupPagesPerStep: Int32 = 256

    private final class BackupHandle: @unchecked Sendable {
        var pointer: OpaquePointer?
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
        @discardableResult
        func finish() -> Int32 {
            guard let ptr = pointer else { return SQLITE_OK }
            pointer = nil
            return sqlite3_backup_finish(ptr)
        }
        deinit {
            if let ptr = pointer {
                _ = sqlite3_backup_finish(ptr)
            }
        }
    }

    private struct CorruptionDetectedError: Error {
        let underlyingError: DomainError
        let reason: String
    }

    private let connection: SQLiteConnection
    private let databaseURL: URL?
    private let clock: any ClockProviding
    public nonisolated let corruptionRecovery: DatabaseCorruptionRecovery?
    private let jsonEncoder = JSONEncoder()
    private let sortedJSONEncoder = SQLiteDatabaseStore.makeSortedJSONEncoder()
    private let jsonDecoder = JSONDecoder()
    private var isBackupInProgress: Bool = false

    private static func makeSortedJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    // MARK: - Default Path & Initialization

    /// Returns the default persistent SQLite database URL for the current platform:
    /// `~/Library/Application Support/TubeGuide/tubeguide.sqlite` on macOS
    /// (and `Library/Caches/TubeGuide/tubeguide.sqlite` on tvOS).
    public static func defaultDatabaseURL() -> URL {
        #if os(tvOS)
        let baseDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        #else
        let baseDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        #endif
        return baseDirectory
            .appendingPathComponent("TubeGuide", isDirectory: true)
            .appendingPathComponent("tubeguide.sqlite", isDirectory: false)
    }

    /// Opens or creates a SQLite database at the given file URL, creating parent directories if needed.
    /// Runs `PRAGMA quick_check(1)` to fail fast if the on-disk database or WAL sidecars are corrupt.
    public init(url: URL, clock: any ClockProviding = SystemClock()) throws {
        try Self.ensureParentDirectory(for: url)
        do {
            let conn = try Self.openConfiguredConnection(at: url.path, verifyIntegrity: true, isInMemory: false)
            self.connection = conn
            self.databaseURL = url
            self.clock = clock
            self.corruptionRecovery = nil
        } catch let corruption as CorruptionDetectedError {
            throw corruption.underlyingError
        }
    }

    /// Opens an in-memory SQLite database when `inMemory` is `true`, or opens the
    /// platform default persistent database at `defaultDatabaseURL()` when `false`.
    public init(inMemory: Bool = true, clock: any ClockProviding = SystemClock()) throws {
        if inMemory {
            let conn = try Self.openConfiguredConnection(at: ":memory:", verifyIntegrity: false, isInMemory: true)
            self.connection = conn
            self.databaseURL = nil
            self.clock = clock
            self.corruptionRecovery = nil
        } else {
            let url = Self.defaultDatabaseURL()
            try Self.ensureParentDirectory(for: url)
            do {
                let conn = try Self.openConfiguredConnection(at: url.path, verifyIntegrity: true, isInMemory: false)
                self.connection = conn
                self.databaseURL = url
                self.clock = clock
                self.corruptionRecovery = nil
            } catch let corruption as CorruptionDetectedError {
                throw corruption.underlyingError
            }
        }
    }

    private init(
        connection: SQLiteConnection,
        databaseURL: URL?,
        clock: any ClockProviding,
        corruptionRecovery: DatabaseCorruptionRecovery?
    ) {
        self.connection = connection
        self.databaseURL = databaseURL
        self.clock = clock
        self.corruptionRecovery = corruptionRecovery
    }

    /// Opens an on-disk SQLite database with integrity verification (`PRAGMA quick_check(1)`).
    /// If `SQLITE_CORRUPT`, `SQLITE_NOTADB`, or an integrity check failure is detected, the corrupt
    /// database file and any `-wal`/`-shm`/`-journal` sidecars are quarantined to
    /// `<filename>.corrupt-<timestamp>` and a fresh, migrated on-disk database is initialized in place.
    /// Non-corruption errors (such as permission errors) are rethrown without moving user files.
    public static func openWithCorruptionRecovery(
        url: URL,
        now: Date = Date(),
        clock: any ClockProviding = SystemClock()
    ) throws -> (store: SQLiteDatabaseStore, recovery: DatabaseCorruptionRecovery?) {
        try ensureParentDirectory(for: url)
        do {
            let conn = try openConfiguredConnection(at: url.path, verifyIntegrity: true, isInMemory: false)
            let store = SQLiteDatabaseStore(
                connection: conn,
                databaseURL: url,
                clock: clock,
                corruptionRecovery: nil
            )
            return (store, nil)
        } catch let corruption as CorruptionDetectedError {
            let recovery = try quarantineCorruptDatabaseFiles(
                at: url,
                reason: corruption.reason,
                now: now
            )
            do {
                let freshConn = try openConfiguredConnection(at: url.path, verifyIntegrity: true, isInMemory: false)
                let store = SQLiteDatabaseStore(
                    connection: freshConn,
                    databaseURL: url,
                    clock: clock,
                    corruptionRecovery: recovery
                )
                return (store, recovery)
            } catch let secondCorruption as CorruptionDetectedError {
                throw secondCorruption.underlyingError
            }
        }
    }

    private static func ensureParentDirectory(for url: URL) throws {
        let parentDirectory = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        } catch {
            throw DomainError.persistenceError("Failed to create database directory at \(parentDirectory.path): \(error.localizedDescription)")
        }
    }

    private static func openConfiguredConnection(
        at path: String,
        verifyIntegrity: Bool,
        isInMemory: Bool
    ) throws -> SQLiteConnection {
        let conn = try SQLiteConnection(path: path)
        try configureAndMigrate(conn, verifyIntegrity: verifyIntegrity, isInMemory: isInMemory)
        return conn
    }

    private static func configureAndMigrate(
        _ connection: SQLiteConnection,
        verifyIntegrity: Bool,
        isInMemory: Bool
    ) throws {
        try connection.execute("PRAGMA busy_timeout = 5000;")

        do {
            try connection.execute("PRAGMA temp_store = MEMORY;")
            try connection.execute("PRAGMA cache_size = -8000;")

            if verifyIntegrity {
                let checkResult = try connection.queryScalarString("PRAGMA quick_check(1);")
                let normalized = checkResult?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if normalized != "ok" {
                    let detail = checkResult ?? "empty result"
                    let domainError = DomainError.persistenceError(
                        "SQLite quick_check(1) detected database corruption: \(detail)"
                    )
                    throw CorruptionDetectedError(
                        underlyingError: domainError,
                        reason: "PRAGMA quick_check(1) returned: \(detail)"
                    )
                }
            }

            let actualMode = (try connection.queryScalarString("PRAGMA journal_mode = WAL;") ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !isInMemory && actualMode != "wal" {
                throw DomainError.persistenceError(
                    "SQLite failed to activate WAL journal mode (active mode: '\(actualMode)')."
                )
            }
            try connection.execute("PRAGMA synchronous = NORMAL;")
            try connection.execute("PRAGMA journal_size_limit = 33554432;")
            try connection.execute("PRAGMA foreign_keys = ON;")
            try DatabaseMigrator.migrate(connection)
        } catch let corruption as CorruptionDetectedError {
            throw corruption
        } catch let error as DomainError {
            if verifyIntegrity && SQLiteConnection.isCorruptionResultCode(connection.lastErrorCode) {
                throw CorruptionDetectedError(
                    underlyingError: error,
                    reason: "SQLite reported corruption during open/migration (code \(connection.lastErrorCode)): \(connection.lastErrorMessage)"
                )
            }
            throw error
        }
    }

    private static func quarantineTimestamp(from date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d-%02d%02d%02dZ",
            comps.year ?? 1970,
            comps.month ?? 1,
            comps.day ?? 1,
            comps.hour ?? 0,
            comps.minute ?? 0,
            comps.second ?? 0
        )
    }

    private static func quarantineCorruptDatabaseFiles(
        at url: URL,
        reason: String,
        now: Date
    ) throws -> DatabaseCorruptionRecovery {
        let fileManager = FileManager.default
        let baseStamp = quarantineTimestamp(from: now)
        var baseQuarantinePath = "\(url.path).corrupt-\(baseStamp)"
        if fileManager.fileExists(atPath: baseQuarantinePath)
            || fileManager.fileExists(atPath: baseQuarantinePath + "-wal")
            || fileManager.fileExists(atPath: baseQuarantinePath + "-shm")
            || fileManager.fileExists(atPath: baseQuarantinePath + "-journal")
        {
            baseQuarantinePath = "\(url.path).corrupt-\(baseStamp)-\(UUID().uuidString.prefix(8))"
        }

        let quarantinedMainURL = URL(fileURLWithPath: baseQuarantinePath, isDirectory: false)
        if fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.moveItem(at: url, to: quarantinedMainURL)
            } catch {
                throw DomainError.persistenceError(
                    "Failed to quarantine corrupt database from \(url.path) to \(quarantinedMainURL.path): \(error.localizedDescription)"
                )
            }
        }

        var quarantinedSidecars: [URL] = []
        for suffix in ["-wal", "-shm", "-journal"] {
            let sourceSidecarPath = url.path + suffix
            guard fileManager.fileExists(atPath: sourceSidecarPath) else { continue }
            let destSidecarURL = URL(fileURLWithPath: baseQuarantinePath + suffix, isDirectory: false)
            do {
                try fileManager.moveItem(
                    at: URL(fileURLWithPath: sourceSidecarPath, isDirectory: false),
                    to: destSidecarURL
                )
                quarantinedSidecars.append(destSidecarURL)
            } catch {
                throw DomainError.persistenceError(
                    "Failed to quarantine corrupt database sidecar \(sourceSidecarPath): \(error.localizedDescription)"
                )
            }
        }

        return DatabaseCorruptionRecovery(
            originalURL: url,
            quarantinedURL: quarantinedMainURL,
            quarantinedSidecarURLs: quarantinedSidecars,
            reason: reason
        )
    }

    // MARK: - Diagnostics & Test Inspection

    public func journalMode() throws -> String {
        try connection.queryScalarString("PRAGMA journal_mode;") ?? ""
    }

    public func foreignKeysEnabled() throws -> Bool {
        (try connection.queryScalarInt("PRAGMA foreign_keys;") ?? 0) != 0
    }

    public func schemaVersion() throws -> Int {
        try connection.queryScalarInt("PRAGMA user_version;") ?? 0
    }

    internal func executeRawSQL(_ sql: String) throws {
        try connection.execute(sql)
    }

    internal func queryScalarInt(_ sql: String) throws -> Int? {
        try connection.queryScalarInt(sql)
    }

    internal func queryScalarString(_ sql: String) throws -> String? {
        try connection.queryScalarString(sql)
    }

    // MARK: - Backup

    public func backupDatabase(to destinationURL: URL) async throws {
        try await backupDatabase(
            to: destinationURL,
            busyTimeoutSec: Self.defaultBackupBusyTimeoutSec,
            maxBusyRetries: Self.defaultBackupMaxBusyRetries
        )
    }

    internal func backupDatabase(
        to destinationURL: URL,
        busyTimeoutSec: TimeInterval,
        maxBusyRetries: Int
    ) async throws {
        guard !isBackupInProgress else {
            throw DomainError.persistenceError("Another SQLite backup operation is already in progress.")
        }
        isBackupInProgress = true
        defer { isBackupInProgress = false }

        if let activeURL = databaseURL {
            let activeFamily = [
                activeURL,
                URL(fileURLWithPath: activeURL.path + "-wal", isDirectory: false),
                URL(fileURLWithPath: activeURL.path + "-shm", isDirectory: false),
                URL(fileURLWithPath: activeURL.path + "-journal", isDirectory: false)
            ]
            if activeFamily.contains(where: { Self.isSameFilePath($0, destinationURL) }) {
                throw DomainError.invalidInput("Backup destination URL must differ from the active database URL.")
            }
        }

        let fileManager = FileManager.default
        var destinationIsDir: ObjCBool = false
        if fileManager.fileExists(atPath: destinationURL.path, isDirectory: &destinationIsDir),
           destinationIsDir.boolValue
        {
            throw DomainError.invalidInput("Backup destination URL must be a file path, not a directory.")
        }

        let parentDirectory = destinationURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: parentDirectory, withIntermediateDirectories: true)
        } catch {
            throw DomainError.persistenceError("Failed to create backup directory at \(parentDirectory.path): \(error.localizedDescription)")
        }

        // Write to a sibling temporary file in the destination directory so any existing
        // backup remains intact if backup initialization, stepping, or flushing fails.
        let tempURL = parentDirectory.appendingPathComponent(
            ".tubeguide-backup-\(UUID().uuidString).sqlite",
            isDirectory: false
        )
        var didCommitSwap = false
        defer {
            if !didCommitSwap {
                for tempPath in [
                    tempURL.path,
                    tempURL.path + "-wal",
                    tempURL.path + "-shm",
                    tempURL.path + "-journal"
                ] where fileManager.fileExists(atPath: tempPath) {
                    try? fileManager.removeItem(atPath: tempPath)
                }
            }
        }

        do {
            let destinationConnection = try SQLiteConnection(path: tempURL.path)
            guard let rawBackup = sqlite3_backup_init(destinationConnection.pointer, "main", connection.pointer, "main") else {
                throw DomainError.persistenceError("sqlite3_backup_init failed: \(destinationConnection.lastErrorMessage)")
            }
            let backupHandle = BackupHandle(rawBackup)

            let effectiveMaxRetries = max(1, maxBusyRetries)
            let deadline = ProcessInfo.processInfo.systemUptime + max(0.01, busyTimeoutSec)
            var stepResult: Int32 = SQLITE_OK
            var busyRetries = 0
            var timedOut = false
            var cancelled = false

            repeat {
                if Task.isCancelled {
                    cancelled = true
                    break
                }
                guard let activePtr = backupHandle.pointer else {
                    break
                }
                stepResult = sqlite3_backup_step(activePtr, Self.backupPagesPerStep)
                if stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED {
                    busyRetries += 1
                    if busyRetries >= effectiveMaxRetries || ProcessInfo.processInfo.systemUptime >= deadline {
                        timedOut = true
                        break
                    }
                    do {
                        try await Task.sleep(nanoseconds: 5_000_000)
                    } catch {
                        cancelled = true
                        break
                    }
                }
            } while stepResult == SQLITE_OK || stepResult == SQLITE_BUSY || stepResult == SQLITE_LOCKED

            let finishResult = backupHandle.finish()

            if cancelled || Task.isCancelled {
                throw CancellationError()
            }
            if timedOut {
                throw DomainError.persistenceError(
                    "SQLite backup timed out after \(busyRetries) retries due to lock contention (code \(stepResult))."
                )
            }
            if stepResult != SQLITE_DONE {
                throw DomainError.persistenceError(
                    "sqlite3_backup_step failed (code \(stepResult)): \(destinationConnection.lastErrorMessage)"
                )
            }
            if finishResult != SQLITE_OK {
                throw DomainError.persistenceError(
                    "sqlite3_backup_finish failed (code \(finishResult)): \(destinationConnection.lastErrorMessage)"
                )
            }

            // Switch destination out of WAL mode before closing so the backup file is
            // self-contained without lingering WAL header flags or sidecars.
            try destinationConnection.execute("PRAGMA journal_mode = DELETE;")
        }

        // Enforce owner-only permissions (0600) on the backup before atomically swapping it into place.
        _ = Darwin.chmod(tempURL.path, 0o600)

        // Destination SQLiteConnection is now closed; atomically swap the temp file into place.
        guard Darwin.rename(tempURL.path, destinationURL.path) == 0 else {
            let err = errno
            let message = Darwin.strerror(err).map { String(cString: $0) } ?? "errno \(err)"
            throw DomainError.persistenceError(
                "Failed to atomically replace backup file at \(destinationURL.path): \(message) (errno \(err))"
            )
        }
        didCommitSwap = true

        // Remove any stale WAL/SHM/journal sidecars left behind from a prior open of destinationURL.
        for stalePath in [
            destinationURL.path + "-wal",
            destinationURL.path + "-shm",
            destinationURL.path + "-journal",
            tempURL.path + "-wal",
            tempURL.path + "-shm",
            tempURL.path + "-journal"
        ] where fileManager.fileExists(atPath: stalePath) {
            try? fileManager.removeItem(atPath: stalePath)
        }
    }

    private static func isSameFilePath(_ urlA: URL, _ urlB: URL) -> Bool {
        let canonicalA = urlA.resolvingSymlinksInPath().standardizedFileURL
        let canonicalB = urlB.resolvingSymlinksInPath().standardizedFileURL
        if canonicalA.path == canonicalB.path {
            return true
        }

        var statA = stat()
        var statB = stat()
        if stat(canonicalA.path, &statA) == 0 && stat(canonicalB.path, &statB) == 0 {
            if statA.st_dev == statB.st_dev && statA.st_ino == statB.st_ino {
                return true
            }
        }
        if stat(urlA.path, &statA) == 0 && stat(urlB.path, &statB) == 0 {
            if statA.st_dev == statB.st_dev && statA.st_ino == statB.st_ino {
                return true
            }
        }
        return false
    }
}

// MARK: - ChannelRepository

extension SQLiteDatabaseStore {
    private static let channelSelectColumns = """
        channel_id, title, handle, thumbnail_url, is_subscribed, is_blocked,
        median_views, rss_etag, rss_last_modified, last_polled_at
        """

    private static let channelUpsertSQL = """
        INSERT INTO channels (
            channel_id, title, handle, thumbnail_url, is_subscribed, is_blocked,
            median_views, rss_etag, rss_last_modified, last_polled_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(channel_id) DO UPDATE SET
            title = excluded.title,
            handle = excluded.handle,
            thumbnail_url = excluded.thumbnail_url,
            is_subscribed = excluded.is_subscribed,
            is_blocked = excluded.is_blocked,
            median_views = excluded.median_views,
            rss_etag = excluded.rss_etag,
            rss_last_modified = excluded.rss_last_modified,
            last_polled_at = excluded.last_polled_at;
        """

    public func upsertChannel(_ channel: Channel) async throws {
        try connection.inTransaction {
            let previousBlocked = try fetchChannelBlockedLocked(channelId: channel.channelId)
            let stmt = try connection.prepare(Self.channelUpsertSQL)
            try bindChannel(channel, to: stmt)
            try stmt.stepDone()
            if channel.isBlocked || previousBlocked == true {
                if previousBlocked != channel.isBlocked || channel.isBlocked {
                    try recordSyncDirtyTimestampLocked(
                        recordName: SyncRecordKeyFormatter.blockedChannelRecordName(channelId: channel.channelId),
                        mutatedAt: clock.nowUnix
                    )
                }
            }
        }
    }

    public func upsertChannels(_ channels: [Channel]) async throws {
        guard !channels.isEmpty else { return }
        try connection.inTransaction {
            let now = clock.nowUnix
            let stmt = try connection.prepare(Self.channelUpsertSQL)
            for channel in channels {
                let previousBlocked = try fetchChannelBlockedLocked(channelId: channel.channelId)
                try bindChannel(channel, to: stmt)
                try stmt.stepDone()
                try stmt.reset()
                if previousBlocked != channel.isBlocked && (channel.isBlocked || previousBlocked == true) {
                    try recordSyncDirtyTimestampLocked(
                        recordName: SyncRecordKeyFormatter.blockedChannelRecordName(channelId: channel.channelId),
                        mutatedAt: now
                    )
                }
            }
        }
    }

    private static let channelInsertIfAbsentSQL = """
        INSERT INTO channels (
            channel_id, title, handle, thumbnail_url, is_subscribed, is_blocked,
            median_views, rss_etag, rss_last_modified, last_polled_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(channel_id) DO NOTHING;
        """

    public func insertChannelsIfAbsent(_ channels: [Channel]) async throws {
        guard !channels.isEmpty else { return }
        try connection.inTransaction {
            let now = clock.nowUnix
            let stmt = try connection.prepare(Self.channelInsertIfAbsentSQL)
            for channel in channels {
                let existed = try fetchChannelBlockedLocked(channelId: channel.channelId) != nil
                try bindChannel(channel, to: stmt)
                try stmt.stepDone()
                try stmt.reset()
                if !existed && channel.isBlocked {
                    try recordSyncDirtyTimestampLocked(
                        recordName: SyncRecordKeyFormatter.blockedChannelRecordName(channelId: channel.channelId),
                        mutatedAt: now
                    )
                }
            }
        }
    }

    public func fetchChannel(id: String) async throws -> Channel? {
        let stmt = try connection.prepare("SELECT \(Self.channelSelectColumns) FROM channels WHERE channel_id = ?;")
        try stmt.bindText(id, at: 1)
        guard try stmt.step() else { return nil }
        return readChannel(from: stmt)
    }

    public func fetchAllChannels() async throws -> [Channel] {
        let stmt = try connection.prepare("SELECT \(Self.channelSelectColumns) FROM channels ORDER BY title COLLATE NOCASE ASC, channel_id ASC;")
        var results: [Channel] = []
        while try stmt.step() {
            results.append(readChannel(from: stmt))
        }
        return results
    }

    public func fetchSubscribedChannels() async throws -> [Channel] {
        let stmt = try connection.prepare("SELECT \(Self.channelSelectColumns) FROM channels WHERE is_subscribed = 1 ORDER BY title COLLATE NOCASE ASC, channel_id ASC;")
        var results: [Channel] = []
        while try stmt.step() {
            results.append(readChannel(from: stmt))
        }
        return results
    }

    public func fetchBlockedChannels() async throws -> [Channel] {
        let stmt = try connection.prepare("SELECT \(Self.channelSelectColumns) FROM channels WHERE is_blocked = 1 ORDER BY title COLLATE NOCASE ASC, channel_id ASC;")
        var results: [Channel] = []
        while try stmt.step() {
            results.append(readChannel(from: stmt))
        }
        return results
    }

    public func fetchAllThemeAssignedChannels() async throws -> [Channel] {
        let stmt = try connection.prepare("""
            SELECT c.channel_id, c.title, c.handle, c.thumbnail_url, c.is_subscribed,
                   c.is_blocked, c.median_views, c.rss_etag, c.rss_last_modified, c.last_polled_at
            FROM channels c
            WHERE c.is_blocked = 0
              AND EXISTS (
                  SELECT 1
                  FROM theme_channels tc
                  INNER JOIN themes t ON t.theme_id = tc.theme_id
                  WHERE tc.channel_id = c.channel_id
                    AND t.is_active = 1
                    AND NOT EXISTS (
                        SELECT 1 FROM theme_excluded_channels tec
                        WHERE tec.theme_id = tc.theme_id AND tec.channel_id = tc.channel_id
                    )
              )
            ORDER BY c.title COLLATE NOCASE ASC, c.channel_id ASC;
            """)
        var results: [Channel] = []
        while try stmt.step() {
            results.append(readChannel(from: stmt))
        }
        return results
    }

    public func setChannelBlocked(channelId: String, isBlocked: Bool) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("UPDATE channels SET is_blocked = ? WHERE channel_id = ?;")
            try stmt.bindBool(isBlocked, at: 1)
            try stmt.bindText(channelId, at: 2)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.blockedChannelRecordName(channelId: channelId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    private func fetchChannelBlockedLocked(channelId: String) throws -> Bool? {
        let stmt = try connection.prepare("SELECT is_blocked FROM channels WHERE channel_id = ?;")
        try stmt.bindText(channelId, at: 1)
        guard try stmt.step() else { return nil }
        return stmt.columnBool(0)
    }

    public func updateChannelRSSMetadata(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int) async throws {
        let stmt = try connection.prepare("UPDATE channels SET rss_etag = ?, rss_last_modified = ?, last_polled_at = ? WHERE channel_id = ?;")
        try stmt.bindText(etag, at: 1)
        try stmt.bindText(lastModified, at: 2)
        try stmt.bindInt(lastPolledAt, at: 3)
        try stmt.bindText(channelId, at: 4)
        try stmt.stepDone()
    }

    public func updateChannelRSSMetadataBatch(_ updates: [(channelId: String, etag: String?, lastModified: String?, lastPolledAt: Int)]) async throws {
        guard !updates.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("UPDATE channels SET rss_etag = ?, rss_last_modified = ?, last_polled_at = ? WHERE channel_id = ?;")
            for item in updates {
                try stmt.bindText(item.etag, at: 1)
                try stmt.bindText(item.lastModified, at: 2)
                try stmt.bindInt(item.lastPolledAt, at: 3)
                try stmt.bindText(item.channelId, at: 4)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func updateChannelMedianViews(channelId: String, medianViews: Int) async throws {
        let stmt = try connection.prepare("UPDATE channels SET median_views = ? WHERE channel_id = ?;")
        try stmt.bindInt(medianViews, at: 1)
        try stmt.bindText(channelId, at: 2)
        try stmt.stepDone()
    }

    private func bindChannel(_ channel: Channel, to stmt: SQLiteStatement) throws {
        try stmt.bindText(channel.channelId, at: 1)
        try stmt.bindText(channel.title, at: 2)
        try stmt.bindText(channel.handle, at: 3)
        try stmt.bindText(channel.thumbnailURL, at: 4)
        try stmt.bindBool(channel.isSubscribed, at: 5)
        try stmt.bindBool(channel.isBlocked, at: 6)
        try stmt.bindInt(channel.medianViews, at: 7)
        try stmt.bindText(channel.rssETag, at: 8)
        try stmt.bindText(channel.rssLastModified, at: 9)
        try stmt.bindInt(channel.lastPolledAt, at: 10)
    }

    private func readChannel(from stmt: SQLiteStatement) -> Channel {
        Channel(
            channelId: stmt.columnString(0),
            title: stmt.columnString(1),
            handle: stmt.columnOptionalString(2),
            thumbnailURL: stmt.columnOptionalString(3),
            isSubscribed: stmt.columnBool(4),
            isBlocked: stmt.columnBool(5),
            medianViews: stmt.columnInt(6),
            rssETag: stmt.columnOptionalString(7),
            rssLastModified: stmt.columnOptionalString(8),
            lastPolledAt: stmt.columnOptionalInt(9)
        )
    }
}

// MARK: - ThemeRepository

extension SQLiteDatabaseStore {
    private static let themeSelectColumns = """
        theme_id, channel_number, name, color_hex, icon_name, is_active,
        min_duration_sec, max_duration_sec, allow_shorts, discovery_queries, sort_order,
        routing_instructions, topic_tags
        """

    private func upsertThemeLocked(_ theme: Theme) throws {
        let normalizedTags = Theme.normalizeTopicTags(theme.topicTags)
        let normalizedInstructions = Theme.normalizeRoutingInstructions(theme.routingInstructions)
        let queriesJSON = try PersistenceJSONCodec.encodeStringArray(theme.discoveryQueries, using: jsonEncoder)
        let tagsJSON = try PersistenceJSONCodec.encodeStringArray(normalizedTags, using: jsonEncoder)
        let stmt = try connection.prepare("""
            INSERT INTO themes (
                theme_id, channel_number, name, color_hex, icon_name, is_active,
                min_duration_sec, max_duration_sec, allow_shorts, discovery_queries, sort_order,
                routing_instructions, topic_tags
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(theme_id) DO UPDATE SET
                channel_number = excluded.channel_number,
                name = excluded.name,
                color_hex = excluded.color_hex,
                icon_name = excluded.icon_name,
                is_active = excluded.is_active,
                min_duration_sec = excluded.min_duration_sec,
                max_duration_sec = excluded.max_duration_sec,
                allow_shorts = excluded.allow_shorts,
                discovery_queries = excluded.discovery_queries,
                sort_order = excluded.sort_order,
                routing_instructions = excluded.routing_instructions,
                topic_tags = excluded.topic_tags;
            """)
        try stmt.bindText(theme.themeId, at: 1)
        try stmt.bindInt(theme.channelNumber, at: 2)
        try stmt.bindText(theme.name, at: 3)
        try stmt.bindText(theme.colorHex, at: 4)
        try stmt.bindText(theme.iconName, at: 5)
        try stmt.bindBool(theme.isActive, at: 6)
        try stmt.bindInt(theme.minDurationSec, at: 7)
        try stmt.bindInt(theme.maxDurationSec, at: 8)
        try stmt.bindBool(theme.allowShorts, at: 9)
        try stmt.bindText(queriesJSON, at: 10)
        try stmt.bindInt(theme.sortOrder, at: 11)
        try stmt.bindText(normalizedInstructions, at: 12)
        try stmt.bindText(tagsJSON, at: 13)
        try stmt.stepDone()
    }

    public func upsertTheme(_ theme: Theme) async throws {
        try connection.inTransaction {
            try upsertThemeLocked(theme)
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.themeRecordName(themeId: theme.themeId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    public func applyThemeUpsertsAtomically(parkedThemes: [Theme], finalThemes: [Theme]) async throws {
        try connection.inTransaction {
            for parked in parkedThemes {
                try upsertThemeLocked(parked)
            }
            for theme in finalThemes {
                try upsertThemeLocked(theme)
            }
        }
    }

    public func deleteTheme(themeId: String) async throws {
        try connection.inTransaction {
            let now = clock.nowUnix
            var childRecordNames: [String] = []
            let tcStmt = try connection.prepare("SELECT channel_id FROM theme_channels WHERE theme_id = ?;")
            try tcStmt.bindText(themeId, at: 1)
            while try tcStmt.step() {
                childRecordNames.append(
                    SyncRecordKeyFormatter.themeChannelRecordName(themeId: themeId, channelId: tcStmt.columnString(0))
                )
            }
            let exStmt = try connection.prepare("SELECT channel_id FROM theme_excluded_channels WHERE theme_id = ?;")
            try exStmt.bindText(themeId, at: 1)
            while try exStmt.step() {
                childRecordNames.append(
                    SyncRecordKeyFormatter.themeExclusionRecordName(themeId: themeId, channelId: exStmt.columnString(0))
                )
            }

            let stmt = try connection.prepare("DELETE FROM themes WHERE theme_id = ?;")
            try stmt.bindText(themeId, at: 1)
            try stmt.stepDone()

            let dcStmt = try connection.prepare("DELETE FROM discovery_cache WHERE theme_id = ?;")
            try dcStmt.bindText(themeId, at: 1)
            try dcStmt.stepDone()

            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.themeRecordName(themeId: themeId),
                mutatedAt: now
            )
            for childName in childRecordNames {
                try recordSyncDirtyTimestampLocked(recordName: childName, mutatedAt: now)
            }
        }
    }

    public func fetchTheme(id: String) async throws -> Theme? {
        let stmt = try connection.prepare("SELECT \(Self.themeSelectColumns) FROM themes WHERE theme_id = ?;")
        try stmt.bindText(id, at: 1)
        guard try stmt.step() else { return nil }
        return try readTheme(from: stmt)
    }

    public func fetchAllThemes() async throws -> [Theme] {
        let stmt = try connection.prepare("SELECT \(Self.themeSelectColumns) FROM themes ORDER BY sort_order ASC, channel_number ASC;")
        var results: [Theme] = []
        while try stmt.step() {
            results.append(try readTheme(from: stmt))
        }
        return results
    }

    public func fetchActiveThemes() async throws -> [Theme] {
        let stmt = try connection.prepare("SELECT \(Self.themeSelectColumns) FROM themes WHERE is_active = 1 ORDER BY sort_order ASC, channel_number ASC;")
        var results: [Theme] = []
        while try stmt.step() {
            results.append(try readTheme(from: stmt))
        }
        return results
    }

    public func assignChannel(_ channelId: String, toTheme themeId: String) async throws {
        try await assignChannels([(channelId: channelId, themeId: themeId)])
    }

    public func assignChannels(_ pairs: [(channelId: String, themeId: String)]) async throws {
        guard !pairs.isEmpty else { return }
        try connection.inTransaction {
            let now = clock.nowUnix
            let stmt = try connection.prepare("""
                INSERT INTO theme_channels (theme_id, channel_id)
                VALUES (?, ?)
                ON CONFLICT(theme_id, channel_id) DO NOTHING;
                """)
            let dirtyStmt = try connection.prepare("""
                INSERT INTO sync_dirty_timestamps (record_name, mutated_at)
                VALUES (?, ?)
                ON CONFLICT(record_name) DO UPDATE SET
                    mutated_at = MAX(sync_dirty_timestamps.mutated_at, excluded.mutated_at);
                """)
            for pair in pairs {
                try stmt.bindText(pair.themeId, at: 1)
                try stmt.bindText(pair.channelId, at: 2)
                try stmt.stepDone()
                let inserted = connection.changes > 0
                try stmt.reset()
                if inserted {
                    let recordName = SyncRecordKeyFormatter.themeChannelRecordName(themeId: pair.themeId, channelId: pair.channelId)
                    try dirtyStmt.bindText(recordName, at: 1)
                    try dirtyStmt.bindInt(now, at: 2)
                    try dirtyStmt.stepDone()
                    try dirtyStmt.reset()
                }
            }
        }
    }

    public func removeChannel(_ channelId: String, fromTheme themeId: String) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("DELETE FROM theme_channels WHERE theme_id = ? AND channel_id = ?;")
            try stmt.bindText(themeId, at: 1)
            try stmt.bindText(channelId, at: 2)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.themeChannelRecordName(themeId: themeId, channelId: channelId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    public func fetchChannelIds(forTheme themeId: String) async throws -> Set<String> {
        let stmt = try connection.prepare("SELECT channel_id FROM theme_channels WHERE theme_id = ?;")
        try stmt.bindText(themeId, at: 1)
        var ids: Set<String> = []
        while try stmt.step() {
            ids.insert(stmt.columnString(0))
        }
        return ids
    }

    public func excludeChannel(_ channelId: String, fromTheme themeId: String, excludedAt: Int) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                INSERT INTO theme_excluded_channels (theme_id, channel_id, excluded_at)
                VALUES (?, ?, ?)
                ON CONFLICT(theme_id, channel_id) DO UPDATE SET
                    excluded_at = excluded.excluded_at;
                """)
            try stmt.bindText(themeId, at: 1)
            try stmt.bindText(channelId, at: 2)
            try stmt.bindInt(excludedAt, at: 3)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.themeExclusionRecordName(themeId: themeId, channelId: channelId),
                mutatedAt: excludedAt > 0 ? excludedAt : clock.nowUnix
            )
        }
    }

    public func removeExcludedChannel(_ channelId: String, fromTheme themeId: String) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("DELETE FROM theme_excluded_channels WHERE theme_id = ? AND channel_id = ?;")
            try stmt.bindText(themeId, at: 1)
            try stmt.bindText(channelId, at: 2)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.themeExclusionRecordName(themeId: themeId, channelId: channelId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    public func fetchExcludedChannelIds(forTheme themeId: String) async throws -> Set<String> {
        let stmt = try connection.prepare("SELECT channel_id FROM theme_excluded_channels WHERE theme_id = ?;")
        try stmt.bindText(themeId, at: 1)
        var ids: Set<String> = []
        while try stmt.step() {
            ids.insert(stmt.columnString(0))
        }
        return ids
    }

    public func fetchAllThemeExclusions() async throws -> [ThemeExcludedChannel] {
        let stmt = try connection.prepare("""
            SELECT theme_id, channel_id, excluded_at
            FROM theme_excluded_channels
            ORDER BY excluded_at DESC, theme_id ASC, channel_id ASC;
            """)
        var results: [ThemeExcludedChannel] = []
        while try stmt.step() {
            results.append(ThemeExcludedChannel(
                themeId: stmt.columnString(0),
                channelId: stmt.columnString(1),
                excludedAt: stmt.columnInt(2)
            ))
        }
        return results
    }

    public func addKeywordRule(_ rule: ThemeKeywordRule) async throws -> ThemeKeywordRule {
        var saved = rule
        if let explicitId = rule.ruleId {
            let stmt = try connection.prepare("""
                INSERT INTO theme_keyword_rules (rule_id, theme_id, rule_type, pattern)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(rule_id) DO UPDATE SET
                    theme_id = excluded.theme_id,
                    rule_type = excluded.rule_type,
                    pattern = excluded.pattern;
                """)
            try stmt.bindInt64(explicitId, at: 1)
            try stmt.bindText(rule.themeId, at: 2)
            try stmt.bindText(rule.ruleType.rawValue, at: 3)
            try stmt.bindText(rule.pattern, at: 4)
            try stmt.stepDone()
            saved.ruleId = explicitId
        } else {
            let stmt = try connection.prepare("""
                INSERT INTO theme_keyword_rules (theme_id, rule_type, pattern)
                VALUES (?, ?, ?);
                """)
            try stmt.bindText(rule.themeId, at: 1)
            try stmt.bindText(rule.ruleType.rawValue, at: 2)
            try stmt.bindText(rule.pattern, at: 3)
            try stmt.stepDone()
            saved.ruleId = connection.lastInsertRowID
        }
        return saved
    }

    public func deleteKeywordRule(ruleId: Int64) async throws {
        let stmt = try connection.prepare("DELETE FROM theme_keyword_rules WHERE rule_id = ?;")
        try stmt.bindInt64(ruleId, at: 1)
        try stmt.stepDone()
    }

    public func fetchKeywordRules(forTheme themeId: String) async throws -> [ThemeKeywordRule] {
        let stmt = try connection.prepare("""
            SELECT rule_id, theme_id, rule_type, pattern
            FROM theme_keyword_rules
            WHERE theme_id = ?
            ORDER BY rule_id ASC;
            """)
        try stmt.bindText(themeId, at: 1)
        var rules: [ThemeKeywordRule] = []
        while try stmt.step() {
            let ruleTypeRaw = stmt.columnString(2)
            guard let ruleType = ThemeKeywordRule.RuleType(rawValue: ruleTypeRaw) else {
                throw DomainError.persistenceError("Invalid theme_keyword_rules.rule_type value: '\(ruleTypeRaw)'")
            }
            rules.append(ThemeKeywordRule(
                ruleId: stmt.columnInt64(0),
                themeId: stmt.columnString(1),
                ruleType: ruleType,
                pattern: stmt.columnString(3)
            ))
        }
        return rules
    }

    private func readTheme(from stmt: SQLiteStatement) throws -> Theme {
        let queries = try stmt.columnStringArray(9, using: jsonDecoder)
        let topicTags = try stmt.columnStringArray(12, using: jsonDecoder)
        return Theme(
            themeId: stmt.columnString(0),
            channelNumber: stmt.columnInt(1),
            name: stmt.columnString(2),
            colorHex: stmt.columnString(3),
            iconName: stmt.columnString(4),
            isActive: stmt.columnBool(5),
            minDurationSec: stmt.columnInt(6),
            maxDurationSec: stmt.columnInt(7),
            allowShorts: stmt.columnBool(8),
            discoveryQueries: queries,
            topicTags: topicTags,
            routingInstructions: stmt.columnOptionalString(11),
            sortOrder: stmt.columnInt(10)
        )
    }
}

// MARK: - VideoRepository

extension SQLiteDatabaseStore {
    private static let videoSelectColumns = """
        video_id, channel_id, title, description, published_at, raw_duration_sec,
        effective_duration_sec, view_count, like_count, thumbnail_url, tags_json,
        category_id, is_short, is_live_or_upcoming, is_recorded_livestream, is_unavailable, is_dismissed,
        discovery_theme_id, language_code, fetched_at
        """

    private static let videoUpsertSQL = """
        INSERT INTO videos (
            video_id, channel_id, title, description, published_at, raw_duration_sec,
            effective_duration_sec, view_count, like_count, thumbnail_url, tags_json,
            category_id, is_short, is_live_or_upcoming, is_recorded_livestream, is_unavailable, is_dismissed,
            discovery_theme_id, language_code, fetched_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(video_id) DO UPDATE SET
            channel_id = excluded.channel_id,
            title = excluded.title,
            description = excluded.description,
            published_at = excluded.published_at,
            raw_duration_sec = excluded.raw_duration_sec,
            effective_duration_sec = excluded.effective_duration_sec,
            view_count = excluded.view_count,
            like_count = excluded.like_count,
            thumbnail_url = excluded.thumbnail_url,
            tags_json = excluded.tags_json,
            category_id = excluded.category_id,
            is_short = excluded.is_short,
            is_live_or_upcoming = excluded.is_live_or_upcoming,
            is_recorded_livestream = MAX(videos.is_recorded_livestream, excluded.is_recorded_livestream),
            is_unavailable = excluded.is_unavailable,
            is_dismissed = excluded.is_dismissed,
            discovery_theme_id = excluded.discovery_theme_id,
            language_code = COALESCE(excluded.language_code, videos.language_code),
            fetched_at = excluded.fetched_at;
        """

    public func upsertVideo(_ video: Video) async throws {
        let stmt = try connection.prepare(Self.videoUpsertSQL)
        try bindVideo(video, to: stmt)
        try stmt.stepDone()
    }

    public func upsertVideos(_ videos: [Video]) async throws {
        guard !videos.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare(Self.videoUpsertSQL)
            for video in videos {
                try bindVideo(video, to: stmt)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    private static let videoInsertIfAbsentSQL = """
        INSERT INTO videos (
            video_id, channel_id, title, description, published_at, raw_duration_sec,
            effective_duration_sec, view_count, like_count, thumbnail_url, tags_json,
            category_id, is_short, is_live_or_upcoming, is_recorded_livestream, is_unavailable, is_dismissed,
            discovery_theme_id, language_code, fetched_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(video_id) DO NOTHING;
        """

    public func insertVideosIfAbsent(_ videos: [Video]) async throws {
        guard !videos.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare(Self.videoInsertIfAbsentSQL)
            for video in videos {
                try bindVideo(video, to: stmt)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func updateVideoDiscoveryThemeIfNil(videoIds: [String], themeId: String) async throws {
        guard !videoIds.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                UPDATE videos
                SET discovery_theme_id = ?
                WHERE video_id = ? AND discovery_theme_id IS NULL AND is_unavailable = 0;
                """)
            for videoId in videoIds {
                try stmt.bindText(themeId, at: 1)
                try stmt.bindText(videoId, at: 2)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func fetchVideo(id: String) async throws -> Video? {
        let stmt = try connection.prepare("SELECT \(Self.videoSelectColumns) FROM videos WHERE video_id = ?;")
        try stmt.bindText(id, at: 1)
        guard try stmt.step() else { return nil }
        return try readVideo(from: stmt)
    }

    public func fetchVideos(ids: [String]) async throws -> [Video] {
        guard !ids.isEmpty else { return [] }
        let uniqueIds = Array(Set(ids))
        var results = try connection.inReadTransaction { () throws -> [Video] in
            var rows: [Video] = []
            rows.reserveCapacity(uniqueIds.count)

            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let stmt = try connection.prepare("SELECT \(Self.videoSelectColumns) FROM videos WHERE video_id IN (\(placeholders));")
                for index in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + index], at: Int32(index + 1))
                }
                while try stmt.step() {
                    rows.append(try readVideo(from: stmt))
                }
                offset = end
            }
            return rows
        }

        results.sort { lhs, rhs in
            if lhs.publishedAt != rhs.publishedAt {
                return lhs.publishedAt > rhs.publishedAt
            }
            return lhs.videoId < rhs.videoId
        }
        return results
    }

    public func fetchAllVideos() async throws -> [Video] {
        let stmt = try connection.prepare("SELECT \(Self.videoSelectColumns) FROM videos ORDER BY published_at DESC, video_id ASC;")
        var results: [Video] = []
        while try stmt.step() {
            results.append(try readVideo(from: stmt))
        }
        return results
    }

    public func countVideos() async throws -> Int {
        let stmt = try connection.prepare("SELECT COUNT(*) FROM videos;")
        guard try stmt.step() else { return 0 }
        return Int(stmt.columnInt64(0))
    }

    public func fetchCandidateVideos() async throws -> [Video] {
        let stmt = try connection.prepare("""
            SELECT \(Self.videoSelectColumns)
            FROM videos
            WHERE is_unavailable = 0 AND is_live_or_upcoming = 0 AND is_dismissed = 0
            ORDER BY published_at DESC, video_id ASC;
            """)
        var results: [Video] = []
        while try stmt.step() {
            results.append(try readVideo(from: stmt))
        }
        return results
    }

    public func updateEffectiveDuration(videoId: String, effectiveDurationSec: Int) async throws {
        let stmt = try connection.prepare("UPDATE videos SET effective_duration_sec = ? WHERE video_id = ?;")
        try stmt.bindInt(effectiveDurationSec, at: 1)
        try stmt.bindText(videoId, at: 2)
        try stmt.stepDone()
    }

    public func updateEffectiveDurationsBatch(_ updates: [(videoId: String, effectiveDurationSec: Int)]) async throws {
        guard !updates.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("UPDATE videos SET effective_duration_sec = ? WHERE video_id = ?;")
            for item in updates {
                try stmt.bindInt(item.effectiveDurationSec, at: 1)
                try stmt.bindText(item.videoId, at: 2)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func setVideoDismissed(videoId: String, isDismissed: Bool) async throws {
        let stmt = try connection.prepare("UPDATE videos SET is_dismissed = ? WHERE video_id = ?;")
        try stmt.bindBool(isDismissed, at: 1)
        try stmt.bindText(videoId, at: 2)
        try stmt.stepDone()
    }

    public func setVideoUnavailable(videoId: String, isUnavailable: Bool) async throws {
        let stmt = try connection.prepare("UPDATE videos SET is_unavailable = ? WHERE video_id = ?;")
        try stmt.bindBool(isUnavailable, at: 1)
        try stmt.bindText(videoId, at: 2)
        try stmt.stepDone()
    }

    private func bindVideo(_ video: Video, to stmt: SQLiteStatement) throws {
        let tagsJSON = try PersistenceJSONCodec.encodeStringArray(video.tags, using: jsonEncoder)
        try stmt.bindText(video.videoId, at: 1)
        try stmt.bindText(video.channelId, at: 2)
        try stmt.bindText(video.title, at: 3)
        try stmt.bindText(video.description, at: 4)
        try stmt.bindInt(video.publishedAt, at: 5)
        try stmt.bindInt(video.rawDurationSec, at: 6)
        try stmt.bindInt(video.effectiveDurationSec, at: 7)
        try stmt.bindInt(video.viewCount, at: 8)
        try stmt.bindInt(video.likeCount, at: 9)
        try stmt.bindText(video.thumbnailURL, at: 10)
        try stmt.bindText(tagsJSON, at: 11)
        try stmt.bindText(video.categoryId, at: 12)
        try stmt.bindBool(video.isShort, at: 13)
        try stmt.bindBool(video.isLiveOrUpcoming, at: 14)
        try stmt.bindBool(video.isRecordedLivestream, at: 15)
        try stmt.bindBool(video.isUnavailable, at: 16)
        try stmt.bindBool(video.isDismissed, at: 17)
        try stmt.bindText(video.discoveryThemeId, at: 18)
        try stmt.bindText(Video.normalizedLanguageCode(video.languageCode), at: 19)
        try stmt.bindInt(video.fetchedAt, at: 20)
    }

    private func readVideo(from stmt: SQLiteStatement) throws -> Video {
        let tags = try stmt.columnStringArray(10, using: jsonDecoder)
        return Video(
            videoId: stmt.columnString(0),
            channelId: stmt.columnString(1),
            title: stmt.columnString(2),
            description: stmt.columnOptionalString(3),
            publishedAt: stmt.columnInt(4),
            rawDurationSec: stmt.columnInt(5),
            effectiveDurationSec: stmt.columnInt(6),
            viewCount: stmt.columnInt(7),
            likeCount: stmt.columnInt(8),
            thumbnailURL: stmt.columnOptionalString(9),
            tags: tags,
            categoryId: stmt.columnOptionalString(11),
            isShort: stmt.columnBool(12),
            isLiveOrUpcoming: stmt.columnBool(13),
            isRecordedLivestream: stmt.columnBool(14),
            isUnavailable: stmt.columnBool(15),
            isDismissed: stmt.columnBool(16),
            discoveryThemeId: stmt.columnOptionalString(17),
            languageCode: stmt.columnOptionalString(18),
            fetchedAt: stmt.columnInt(19)
        )
    }
}

// MARK: - SponsorSegmentRepository

extension SQLiteDatabaseStore {
    public func replaceSegments(forVideo videoId: String, segments: [SponsorSegment]) async throws {
        try connection.inTransaction {
            try replaceSegmentsInCurrentTransaction(forVideo: videoId, segments: segments)
        }
    }

    public func replaceSegments(
        forVideo videoId: String,
        segments: [SponsorSegment],
        fetchedAt: Int,
        queriedAllCategories: Bool
    ) async throws {
        try connection.inTransaction {
            try replaceSegmentsInCurrentTransaction(forVideo: videoId, segments: segments)
            try upsertSponsorFetchMetadataInCurrentTransaction(
                SponsorSegmentFetchMetadata(
                    videoId: videoId,
                    fetchedAt: fetchedAt,
                    segmentCount: segments.count,
                    queriedAllCategories: queriedAllCategories
                )
            )
        }
    }

    private func replaceSegmentsInCurrentTransaction(
        forVideo videoId: String,
        segments: [SponsorSegment]
    ) throws {
        let deleteStmt = try connection.prepare("DELETE FROM sponsor_segments WHERE video_id = ?;")
        try deleteStmt.bindText(videoId, at: 1)
        try deleteStmt.stepDone()

        guard !segments.isEmpty else { return }

        let insertStmt = try connection.prepare("""
            INSERT INTO sponsor_segments (
                segment_uuid, video_id, category, action_type, start_sec, end_sec, votes
            ) VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(segment_uuid) DO UPDATE SET
                video_id = excluded.video_id,
                category = excluded.category,
                action_type = excluded.action_type,
                start_sec = excluded.start_sec,
                end_sec = excluded.end_sec,
                votes = excluded.votes;
            """)

        for segment in segments {
            try insertStmt.bindText(segment.segmentUUID, at: 1)
            try insertStmt.bindText(videoId, at: 2)
            try insertStmt.bindText(segment.category.rawValue, at: 3)
            try insertStmt.bindText(segment.actionType.rawValue, at: 4)
            try insertStmt.bindDouble(segment.startSec, at: 5)
            try insertStmt.bindDouble(segment.endSec, at: 6)
            try insertStmt.bindInt(segment.votes, at: 7)
            try insertStmt.stepDone()
            try insertStmt.reset()
        }
    }

    public func recordSponsorFetchMetadata(_ metadata: SponsorSegmentFetchMetadata) async throws {
        try upsertSponsorFetchMetadataInCurrentTransaction(metadata)
    }

    private func upsertSponsorFetchMetadataInCurrentTransaction(_ metadata: SponsorSegmentFetchMetadata) throws {
        let stmt = try connection.prepare("""
            INSERT INTO sponsor_fetch_metadata (
                video_id, fetched_at, segment_count, queried_all_categories
            ) VALUES (?, ?, ?, ?)
            ON CONFLICT(video_id) DO UPDATE SET
                fetched_at = excluded.fetched_at,
                segment_count = excluded.segment_count,
                queried_all_categories = excluded.queried_all_categories;
            """)
        try stmt.bindText(metadata.videoId, at: 1)
        try stmt.bindInt(metadata.fetchedAt, at: 2)
        try stmt.bindInt(metadata.segmentCount, at: 3)
        try stmt.bindBool(metadata.queriedAllCategories, at: 4)
        try stmt.stepDone()
    }

    public func fetchSponsorFetchMetadata(forVideo videoId: String) async throws -> SponsorSegmentFetchMetadata? {
        let stmt = try connection.prepare("""
            SELECT video_id, fetched_at, segment_count, queried_all_categories
            FROM sponsor_fetch_metadata
            WHERE video_id = ?;
            """)
        try stmt.bindText(videoId, at: 1)
        guard try stmt.step() else { return nil }
        return SponsorSegmentFetchMetadata(
            videoId: stmt.columnString(0),
            fetchedAt: stmt.columnInt(1),
            segmentCount: stmt.columnInt(2),
            queriedAllCategories: stmt.columnBool(3)
        )
    }

    public func fetchSponsorFetchMetadata(
        forVideos videoIds: [String]
    ) async throws -> [String: SponsorSegmentFetchMetadata] {
        guard !videoIds.isEmpty else { return [:] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var map: [String: SponsorSegmentFetchMetadata] = [:]
            map.reserveCapacity(uniqueIds.count)

            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let stmt = try connection.prepare("""
                    SELECT video_id, fetched_at, segment_count, queried_all_categories
                    FROM sponsor_fetch_metadata
                    WHERE video_id IN (\(placeholders));
                    """)
                for index in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + index], at: Int32(index + 1))
                }
                while try stmt.step() {
                    let meta = SponsorSegmentFetchMetadata(
                        videoId: stmt.columnString(0),
                        fetchedAt: stmt.columnInt(1),
                        segmentCount: stmt.columnInt(2),
                        queriedAllCategories: stmt.columnBool(3)
                    )
                    map[meta.videoId] = meta
                }
                offset = end
            }
            return map
        }
    }

    public func fetchSegments(forVideo videoId: String) async throws -> [SponsorSegment] {
        let stmt = try connection.prepare("""
            SELECT segment_uuid, video_id, category, action_type, start_sec, end_sec, votes
            FROM sponsor_segments
            WHERE video_id = ?
            ORDER BY start_sec ASC, end_sec DESC, segment_uuid ASC;
            """)
        try stmt.bindText(videoId, at: 1)
        var segments: [SponsorSegment] = []
        while try stmt.step() {
            segments.append(try readSponsorSegment(from: stmt))
        }
        return segments
    }

    public func fetchSegments(forVideos videoIds: [String]) async throws -> [String: [SponsorSegment]] {
        guard !videoIds.isEmpty else { return [:] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var grouped: [String: [SponsorSegment]] = [:]
            grouped.reserveCapacity(uniqueIds.count)

            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let stmt = try connection.prepare("""
                    SELECT segment_uuid, video_id, category, action_type, start_sec, end_sec, votes
                    FROM sponsor_segments
                    WHERE video_id IN (\(placeholders))
                    ORDER BY video_id ASC, start_sec ASC, end_sec DESC, segment_uuid ASC;
                    """)
                for index in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + index], at: Int32(index + 1))
                }
                while try stmt.step() {
                    let segment = try readSponsorSegment(from: stmt)
                    grouped[segment.videoId, default: []].append(segment)
                }
                offset = end
            }
            return grouped
        }
    }

    public func recordSponsorStat(_ stat: SponsorBlockStat) async throws {
        if let statId = stat.statId {
            let stmt = try connection.prepare("""
                INSERT INTO sponsorblock_stats (
                    stat_id, video_id, segment_uuid, category, saved_sec, skipped_at
                ) VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(stat_id) DO UPDATE SET
                    video_id = excluded.video_id,
                    segment_uuid = excluded.segment_uuid,
                    category = excluded.category,
                    saved_sec = excluded.saved_sec,
                    skipped_at = excluded.skipped_at;
                """)
            try stmt.bindInt64(statId, at: 1)
            try stmt.bindText(stat.videoId, at: 2)
            try stmt.bindText(stat.segmentUUID, at: 3)
            try stmt.bindText(stat.category.rawValue, at: 4)
            try stmt.bindDouble(stat.savedSec, at: 5)
            try stmt.bindInt(stat.skippedAt, at: 6)
            try stmt.stepDone()
        } else {
            let stmt = try connection.prepare("""
                INSERT INTO sponsorblock_stats (
                    video_id, segment_uuid, category, saved_sec, skipped_at
                ) VALUES (?, ?, ?, ?, ?);
                """)
            try stmt.bindText(stat.videoId, at: 1)
            try stmt.bindText(stat.segmentUUID, at: 2)
            try stmt.bindText(stat.category.rawValue, at: 3)
            try stmt.bindDouble(stat.savedSec, at: 4)
            try stmt.bindInt(stat.skippedAt, at: 5)
            try stmt.stepDone()
        }
    }

    public func fetchSponsorStats() async throws -> [SponsorBlockStat] {
        let stmt = try connection.prepare("""
            SELECT stat_id, video_id, segment_uuid, category, saved_sec, skipped_at
            FROM sponsorblock_stats
            ORDER BY skipped_at DESC, stat_id DESC;
            """)
        var results: [SponsorBlockStat] = []
        while try stmt.step() {
            let categoryRaw = stmt.columnString(3)
            guard let category = SponsorCategory(rawValue: categoryRaw) else {
                throw DomainError.persistenceError("Invalid sponsorblock_stats.category value: '\(categoryRaw)'")
            }
            results.append(SponsorBlockStat(
                statId: stmt.columnInt64(0),
                videoId: stmt.columnString(1),
                segmentUUID: stmt.columnString(2),
                category: category,
                savedSec: stmt.columnDouble(4),
                skippedAt: stmt.columnInt(5)
            ))
        }
        return results
    }

    public func totalTimeSavedSeconds() async throws -> Double {
        let stmt = try connection.prepare("SELECT COALESCE(SUM(saved_sec), 0.0) FROM sponsorblock_stats;")
        guard try stmt.step() else { return 0.0 }
        return stmt.columnDouble(0)
    }

    private func readSponsorSegment(from stmt: SQLiteStatement) throws -> SponsorSegment {
        let categoryRaw = stmt.columnString(2)
        guard let category = SponsorCategory(rawValue: categoryRaw) else {
            throw DomainError.persistenceError("Invalid sponsor_segments.category value: '\(categoryRaw)'")
        }
        let actionRaw = stmt.columnString(3)
        guard let actionType = SponsorActionType(rawValue: actionRaw) else {
            throw DomainError.persistenceError("Invalid sponsor_segments.action_type value: '\(actionRaw)'")
        }
        return SponsorSegment(
            segmentUUID: stmt.columnString(0),
            videoId: stmt.columnString(1),
            category: category,
            actionType: actionType,
            startSec: stmt.columnDouble(4),
            endSec: stmt.columnDouble(5),
            votes: stmt.columnInt(6)
        )
    }
}

// MARK: - WatchHistoryRepository

extension SQLiteDatabaseStore {
    private static let watchHistoryUpsertSQL = """
        INSERT INTO watch_history (
            video_id, watched_at, progress_sec, percent_watched, allow_replay, source
        ) VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(video_id) DO UPDATE SET
            watched_at = excluded.watched_at,
            progress_sec = excluded.progress_sec,
            percent_watched = excluded.percent_watched,
            allow_replay = excluded.allow_replay,
            source = excluded.source;
        """

    public func upsertWatchHistory(_ entry: WatchHistoryEntry) async throws {
        let stmt = try connection.prepare(Self.watchHistoryUpsertSQL)
        try bindWatchHistory(entry, to: stmt)
        try stmt.stepDone()
    }

    public func upsertWatchHistoryBatch(_ entries: [WatchHistoryEntry]) async throws {
        guard !entries.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare(Self.watchHistoryUpsertSQL)
            for entry in entries {
                try bindWatchHistory(entry, to: stmt)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func fetchWatchHistory(videoId: String) async throws -> WatchHistoryEntry? {
        let stmt = try connection.prepare("""
            SELECT video_id, watched_at, progress_sec, percent_watched, allow_replay, source
            FROM watch_history
            WHERE video_id = ?;
            """)
        try stmt.bindText(videoId, at: 1)
        guard try stmt.step() else { return nil }
        return try readWatchHistory(from: stmt)
    }

    public func fetchWatchHistory(videoIds: [String]) async throws -> [String: WatchHistoryEntry] {
        guard !videoIds.isEmpty else { return [:] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var results: [String: WatchHistoryEntry] = [:]
            results.reserveCapacity(uniqueIds.count)

            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let stmt = try connection.prepare("""
                    SELECT video_id, watched_at, progress_sec, percent_watched, allow_replay, source
                    FROM watch_history
                    WHERE video_id IN (\(placeholders));
                    """)
                for index in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + index], at: Int32(index + 1))
                }
                while try stmt.step() {
                    let entry = try readWatchHistory(from: stmt)
                    results[entry.videoId] = entry
                }
                offset = end
            }
            return results
        }
    }

    public func fetchRecentWatchHistory(limit: Int) async throws -> [WatchHistoryEntry] {
        guard limit > 0 else { return [] }
        let stmt = try connection.prepare("""
            SELECT video_id, watched_at, progress_sec, percent_watched, allow_replay, source
            FROM watch_history
            ORDER BY watched_at DESC, video_id ASC
            LIMIT ?;
            """)
        try stmt.bindInt(limit, at: 1)
        var results: [WatchHistoryEntry] = []
        results.reserveCapacity(min(limit, 1024))
        while try stmt.step() {
            results.append(try readWatchHistory(from: stmt))
        }
        return results
    }

    public func fetchAllWatchHistory() async throws -> [WatchHistoryEntry] {
        let stmt = try connection.prepare("""
            SELECT video_id, watched_at, progress_sec, percent_watched, allow_replay, source
            FROM watch_history
            ORDER BY watched_at DESC, video_id ASC;
            """)
        var results: [WatchHistoryEntry] = []
        while try stmt.step() {
            results.append(try readWatchHistory(from: stmt))
        }
        return results
    }

    public func deleteWatchHistory(videoId: String) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("DELETE FROM watch_history WHERE video_id = ?;")
            try stmt.bindText(videoId, at: 1)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.watchLedgerRecordName(videoId: videoId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    public func setAllowReplay(videoId: String, allowReplay: Bool) async throws {
        try connection.inTransaction {
            let stmt = try connection.prepare("UPDATE watch_history SET allow_replay = ? WHERE video_id = ?;")
            try stmt.bindBool(allowReplay, at: 1)
            try stmt.bindText(videoId, at: 2)
            try stmt.stepDone()
            try recordSyncDirtyTimestampLocked(
                recordName: SyncRecordKeyFormatter.watchLedgerRecordName(videoId: videoId),
                mutatedAt: clock.nowUnix
            )
        }
    }

    private func bindWatchHistory(_ entry: WatchHistoryEntry, to stmt: SQLiteStatement) throws {
        try stmt.bindText(entry.videoId, at: 1)
        try stmt.bindInt(entry.watchedAt, at: 2)
        try stmt.bindInt(entry.progressSec, at: 3)
        try stmt.bindInt(entry.percentWatched, at: 4)
        try stmt.bindBool(entry.allowReplay, at: 5)
        try stmt.bindText(entry.source.rawValue, at: 6)
    }

    private func readWatchHistory(from stmt: SQLiteStatement) throws -> WatchHistoryEntry {
        let sourceRaw = stmt.columnString(5)
        guard let source = WatchHistorySource(rawValue: sourceRaw) else {
            throw DomainError.persistenceError("Invalid watch_history.source value: '\(sourceRaw)'")
        }
        return WatchHistoryEntry(
            videoId: stmt.columnString(0),
            watchedAt: stmt.columnInt(1),
            progressSec: stmt.columnInt(2),
            percentWatched: stmt.columnInt(3),
            allowReplay: stmt.columnBool(4),
            source: source
        )
    }
}

// MARK: - ScheduleRepository

extension SQLiteDatabaseStore {
    private static let scheduleInsertSQL = """
        INSERT INTO epg_schedule (
            theme_id, video_id, start_time, end_time, curation_score
        ) VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(theme_id, start_time) DO UPDATE SET
            video_id = excluded.video_id,
            end_time = excluded.end_time,
            curation_score = excluded.curation_score;
        """

    public func replaceSlots(forTheme themeId: String, fromStartTime: Int, with slots: [EPGSlot]) async throws {
        try connection.inTransaction {
            let deleteStmt = try connection.prepare("DELETE FROM epg_schedule WHERE theme_id = ? AND start_time >= ?;")
            try deleteStmt.bindText(themeId, at: 1)
            try deleteStmt.bindInt(fromStartTime, at: 2)
            try deleteStmt.stepDone()

            try insertScheduleSlots(slots, forTheme: themeId)
        }
    }

    public func replaceAllSlots(forTheme themeId: String, with slots: [EPGSlot]) async throws {
        try connection.inTransaction {
            let deleteStmt = try connection.prepare("DELETE FROM epg_schedule WHERE theme_id = ?;")
            try deleteStmt.bindText(themeId, at: 1)
            try deleteStmt.stepDone()

            try insertScheduleSlots(slots, forTheme: themeId)
        }
    }

    public func fetchSlots(forTheme themeId: String, from startTime: Int, to endTime: Int) async throws -> [EPGSlot] {
        let stmt = try connection.prepare("""
            SELECT slot_id, theme_id, video_id, start_time, end_time, curation_score
            FROM epg_schedule
            WHERE theme_id = ? AND end_time > ? AND start_time < ?
            ORDER BY start_time ASC;
            """)
        try stmt.bindText(themeId, at: 1)
        try stmt.bindInt(startTime, at: 2)
        try stmt.bindInt(endTime, at: 3)
        var slots: [EPGSlot] = []
        while try stmt.step() {
            slots.append(readEPGSlot(from: stmt))
        }
        return slots
    }

    public func fetchAllSlots(from startTime: Int, to endTime: Int) async throws -> [EPGSlot] {
        let stmt = try connection.prepare("""
            SELECT slot_id, theme_id, video_id, start_time, end_time, curation_score
            FROM epg_schedule
            WHERE end_time > ? AND start_time < ?
            ORDER BY start_time ASC, theme_id ASC;
            """)
        try stmt.bindInt(startTime, at: 1)
        try stmt.bindInt(endTime, at: 2)
        var slots: [EPGSlot] = []
        while try stmt.step() {
            slots.append(readEPGSlot(from: stmt))
        }
        return slots
    }

    public func fetchScheduledVideoIds(from startTime: Int, to endTime: Int) async throws -> Set<String> {
        let stmt = try connection.prepare("""
            SELECT DISTINCT video_id
            FROM epg_schedule
            WHERE end_time > ? AND start_time < ?;
            """)
        try stmt.bindInt(startTime, at: 1)
        try stmt.bindInt(endTime, at: 2)
        var ids: Set<String> = []
        while try stmt.step() {
            ids.insert(stmt.columnString(0))
        }
        return ids
    }

    public func deleteSlotsBefore(timestamp: Int) async throws {
        let stmt = try connection.prepare("DELETE FROM epg_schedule WHERE end_time <= ?;")
        try stmt.bindInt(timestamp, at: 1)
        try stmt.stepDone()
    }

    private func insertScheduleSlots(_ slots: [EPGSlot], forTheme themeId: String) throws {
        guard !slots.isEmpty else { return }
        let insertStmt = try connection.prepare(Self.scheduleInsertSQL)
        for slot in slots {
            try insertStmt.bindText(themeId, at: 1)
            try insertStmt.bindText(slot.videoId, at: 2)
            try insertStmt.bindInt(slot.startTime, at: 3)
            try insertStmt.bindInt(slot.endTime, at: 4)
            try insertStmt.bindDouble(slot.curationScore, at: 5)
            try insertStmt.stepDone()
            try insertStmt.reset()
        }
    }

    private func readEPGSlot(from stmt: SQLiteStatement) -> EPGSlot {
        EPGSlot(
            slotId: stmt.columnInt64(0),
            themeId: stmt.columnString(1),
            videoId: stmt.columnString(2),
            startTime: stmt.columnInt(3),
            endTime: stmt.columnInt(4),
            curationScore: stmt.columnDouble(5)
        )
    }
}

// MARK: - SettingsRepository

extension SQLiteDatabaseStore {
    private func saveSettingLocked(key: String, valueJSON: String, updatedAt: Int) throws {
        let stmt = try connection.prepare("""
            INSERT INTO settings (key, value_json, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at = excluded.updated_at;
            """)
        try stmt.bindText(key, at: 1)
        try stmt.bindText(valueJSON, at: 2)
        try stmt.bindInt(updatedAt, at: 3)
        try stmt.stepDone()
    }

    private func fetchSettingLocked(key: String) throws -> (valueJSON: String, updatedAt: Int)? {
        let stmt = try connection.prepare("SELECT value_json, updated_at FROM settings WHERE key = ?;")
        try stmt.bindText(key, at: 1)
        guard try stmt.step() else { return nil }
        return (valueJSON: stmt.columnString(0), updatedAt: stmt.columnInt(1))
    }

    public func saveSetting(key: String, valueJSON: String, updatedAt: Int) async throws {
        try saveSettingLocked(key: key, valueJSON: valueJSON, updatedAt: updatedAt)
    }

    public func fetchSetting(key: String) async throws -> (valueJSON: String, updatedAt: Int)? {
        try fetchSettingLocked(key: key)
    }

    @discardableResult
    public func updateSetting(
        key: String,
        now: Int,
        transform: @Sendable (String?) throws -> String?
    ) async throws -> String? {
        try connection.inTransaction {
            let existing = try fetchSettingLocked(key: key)?.valueJSON
            if let updated = try transform(existing) {
                try saveSettingLocked(key: key, valueJSON: updated, updatedAt: now)
                return updated
            }
            return existing
        }
    }

    private func fetchCurationSettingsLocked(recoveryTimestamp: Int? = nil) throws -> CurationSettings {
        guard let setting = try fetchSettingLocked(key: Self.curationSettingsKey) else {
            return CurationSettings()
        }
        if let data = setting.valueJSON.data(using: .utf8),
           let decoded = try? jsonDecoder.decode(CurationSettings.self, from: data) {
            return decoded
        }
        // Quarantine corrupt curation_settings JSON and reset to defaults so the app never wedges.
        let now = recoveryTimestamp ?? max(setting.updatedAt, Int(Date().timeIntervalSince1970))
        let quarantineKey = "\(Self.curationSettingsKey)_corrupt_\(now)"
        let defaults = CurationSettings()
        try? saveSettingLocked(key: quarantineKey, valueJSON: setting.valueJSON, updatedAt: now)
        try? saveCurationSettingsLocked(defaults, updatedAt: now)
        return defaults
    }

    private func saveCurationSettingsLocked(_ settings: CurationSettings, updatedAt: Int) throws {
        let data: Data
        do {
            data = try sortedJSONEncoder.encode(settings)
        } catch {
            throw DomainError.persistenceError("Failed to encode curation_settings JSON: \(error.localizedDescription)")
        }
        guard let jsonString = String(data: data, encoding: .utf8) else {
            throw DomainError.persistenceError("Failed to encode curation_settings UTF-8 string.")
        }
        try saveSettingLocked(key: Self.curationSettingsKey, valueJSON: jsonString, updatedAt: updatedAt)
    }

    public func fetchCurationSettings() async throws -> CurationSettings {
        try fetchCurationSettingsLocked()
    }

    public func saveCurationSettings(_ settings: CurationSettings, updatedAt: Int) async throws {
        try saveCurationSettingsLocked(settings, updatedAt: updatedAt)
    }

    @discardableResult
    public func updateCurationSettings(
        now: Int,
        transform: @Sendable (CurationSettings) throws -> CurationSettings
    ) async throws -> CurationSettings {
        try connection.inTransaction {
            let current = try fetchCurationSettingsLocked(recoveryTimestamp: now)
            let updated = try transform(current)
            try saveCurationSettingsLocked(updated, updatedAt: now)
            return updated
        }
    }

    // MARK: - Sync Dirty Timestamps

    private func recordSyncDirtyTimestampLocked(recordName: String, mutatedAt: Int) throws {
        let stmt = try connection.prepare("""
            INSERT INTO sync_dirty_timestamps (record_name, mutated_at)
            VALUES (?, ?)
            ON CONFLICT(record_name) DO UPDATE SET
                mutated_at = MAX(sync_dirty_timestamps.mutated_at, excluded.mutated_at);
            """)
        try stmt.bindText(recordName, at: 1)
        try stmt.bindInt(mutatedAt, at: 2)
        try stmt.stepDone()
    }

    public func recordSyncDirtyTimestamp(recordName: String, mutatedAt: Int) async throws {
        try recordSyncDirtyTimestampLocked(recordName: recordName, mutatedAt: mutatedAt)
    }

    public func fetchSyncDirtyTimestamps() async throws -> [String: Int] {
        let stmt = try connection.prepare("SELECT record_name, mutated_at FROM sync_dirty_timestamps;")
        var result: [String: Int] = [:]
        while try stmt.step() {
            result[stmt.columnString(0)] = stmt.columnInt(1)
        }
        return result
    }

    public func clearSyncDirtyTimestamps(recordNames: [String]) async throws {
        guard !recordNames.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("DELETE FROM sync_dirty_timestamps WHERE record_name = ?;")
            for name in recordNames {
                try stmt.bindText(name, at: 1)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }
}

// MARK: - QuotaRepository

extension SQLiteDatabaseStore {
    public func fetchQuotaStatus(dateKey: String) async throws -> DailyQuotaStatus {
        let stmt = try connection.prepare("""
            SELECT total_units_used, search_units_used
            FROM api_quota_ledger
            WHERE date_key = ?;
            """)
        try stmt.bindText(dateKey, at: 1)
        guard try stmt.step() else {
            return DailyQuotaStatus(dateKey: dateKey, totalUnitsUsed: 0, searchUnitsUsed: 0)
        }
        return DailyQuotaStatus(
            dateKey: dateKey,
            totalUnitsUsed: stmt.columnInt(0),
            searchUnitsUsed: stmt.columnInt(1)
        )
    }

    public func recordQuotaUsage(dateKey: String, units: Int, isSearch: Bool) async throws -> DailyQuotaStatus {
        guard units >= 0 else {
            throw DomainError.invalidInput("Quota units must be non-negative (received \(units)).")
        }
        let searchDelta = isSearch ? units : 0

        return try connection.inTransaction {
            let upsertStmt = try connection.prepare("""
                INSERT INTO api_quota_ledger (date_key, total_units_used, search_units_used)
                VALUES (?, ?, ?)
                ON CONFLICT(date_key) DO UPDATE SET
                    total_units_used = api_quota_ledger.total_units_used + excluded.total_units_used,
                    search_units_used = api_quota_ledger.search_units_used + excluded.search_units_used;
                """)
            try upsertStmt.bindText(dateKey, at: 1)
            try upsertStmt.bindInt(units, at: 2)
            try upsertStmt.bindInt(searchDelta, at: 3)
            try upsertStmt.stepDone()

            let readStmt = try connection.prepare("""
                SELECT total_units_used, search_units_used
                FROM api_quota_ledger
                WHERE date_key = ?;
                """)
            try readStmt.bindText(dateKey, at: 1)
            guard try readStmt.step() else {
                return DailyQuotaStatus(dateKey: dateKey, totalUnitsUsed: 0, searchUnitsUsed: 0)
            }
            return DailyQuotaStatus(
                dateKey: dateKey,
                totalUnitsUsed: readStmt.columnInt(0),
                searchUnitsUsed: readStmt.columnInt(1)
            )
        }
    }

    public func fetchDiscoveryCache(queryKey: String) async throws -> DiscoveryCacheEntry? {
        let stmt = try connection.prepare("""
            SELECT query_key, theme_id, video_ids_json, cached_at
            FROM discovery_cache
            WHERE query_key = ?;
            """)
        try stmt.bindText(queryKey, at: 1)
        guard try stmt.step() else { return nil }
        let videoIds = try stmt.columnStringArray(2, using: jsonDecoder)
        return DiscoveryCacheEntry(
            queryKey: stmt.columnString(0),
            themeId: stmt.columnString(1),
            videoIds: videoIds,
            cachedAt: stmt.columnInt(3)
        )
    }

    public func saveDiscoveryCache(_ entry: DiscoveryCacheEntry) async throws {
        let videoIdsJSON = try PersistenceJSONCodec.encodeStringArray(entry.videoIds, using: jsonEncoder)
        let stmt = try connection.prepare("""
            INSERT INTO discovery_cache (query_key, theme_id, video_ids_json, cached_at)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(query_key) DO UPDATE SET
                theme_id = excluded.theme_id,
                video_ids_json = excluded.video_ids_json,
                cached_at = excluded.cached_at;
            """)
        try stmt.bindText(entry.queryKey, at: 1)
        try stmt.bindText(entry.themeId, at: 2)
        try stmt.bindText(videoIdsJSON, at: 3)
        try stmt.bindInt(entry.cachedAt, at: 4)
        try stmt.stepDone()
    }

    /// Purges all account-scoped local SQLite data inside a single atomic transaction (used on
    /// tvOS sign-out so switching Google accounts never leaks the prior account's cached library).
    public func purgeAllAccountData() async throws {
        try connection.inTransaction {
            let statements = [
                "DELETE FROM epg_schedule;",
                "DELETE FROM gemini_story_pairs;",
                "DELETE FROM gemini_routing_cache;",
                "DELETE FROM gemini_usage_ledger;",
                "DELETE FROM smart_theme_assignments;",
                "DELETE FROM feed_signals;",
                "DELETE FROM video_interactions;",
                "DELETE FROM theme_channels;",
                "DELETE FROM theme_excluded_channels;",
                "DELETE FROM theme_keyword_rules;",
                "DELETE FROM sponsor_segments;",
                "DELETE FROM sponsor_fetch_metadata;",
                "DELETE FROM sponsorblock_stats;",
                "DELETE FROM watch_history;",
                "DELETE FROM discovery_cache;",
                "DELETE FROM api_quota_ledger;",
                "DELETE FROM videos;",
                "DELETE FROM themes;",
                "DELETE FROM channels;",
                "DELETE FROM settings;",
                "DELETE FROM sync_dirty_timestamps;"
            ]
            for sql in statements {
                try connection.execute(sql)
            }
        }
        // Reclaim freelist pages and truncate WAL so purged account data does not linger on disk.
        _ = try? connection.execute("PRAGMA wal_checkpoint(TRUNCATE);")
        _ = try? connection.execute("VACUUM;")
    }
}

// MARK: - FeedSignalRepository

extension SQLiteDatabaseStore {
    private static let feedSignalUpsertSQL = """
        INSERT INTO feed_signals (
            video_id, source, rank, topic_label, source_video_id, seen_at
        ) VALUES (?, ?, ?, ?, ?, ?)
        ON CONFLICT(video_id, source) DO UPDATE SET
            rank = excluded.rank,
            topic_label = COALESCE(excluded.topic_label, feed_signals.topic_label),
            source_video_id = COALESCE(excluded.source_video_id, feed_signals.source_video_id),
            seen_at = MAX(feed_signals.seen_at, excluded.seen_at);
        """

    public func upsertFeedSignals(_ signals: [FeedSignal]) async throws {
        guard !signals.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare(Self.feedSignalUpsertSQL)
            for signal in signals {
                try stmt.bindText(signal.videoId, at: 1)
                try stmt.bindText(signal.source.rawValue, at: 2)
                try stmt.bindInt(signal.rank, at: 3)
                try stmt.bindText(signal.topicLabel, at: 4)
                try stmt.bindText(signal.sourceVideoId, at: 5)
                try stmt.bindInt(signal.seenAt, at: 6)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func fetchFeedSignals(forVideos videoIds: [String]) async throws -> [String: [FeedSignal]] {
        try await fetchFeedSignals(forVideos: videoIds, since: nil)
    }

    public func fetchFeedSignals(forVideos videoIds: [String], since cutoffUnix: Int?) async throws -> [String: [FeedSignal]] {
        guard !videoIds.isEmpty else { return [:] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var grouped: [String: [FeedSignal]] = [:]
            grouped.reserveCapacity(uniqueIds.count)

            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let sql: String
                if cutoffUnix != nil {
                    sql = """
                        SELECT video_id, source, rank, topic_label, source_video_id, seen_at
                        FROM feed_signals
                        WHERE video_id IN (\(placeholders))
                          AND (seen_at >= ? OR source IN ('watch_later', 'liked_videos'))
                        ORDER BY seen_at DESC, rank ASC;
                        """
                } else {
                    sql = """
                        SELECT video_id, source, rank, topic_label, source_video_id, seen_at
                        FROM feed_signals
                        WHERE video_id IN (\(placeholders))
                        ORDER BY seen_at DESC, rank ASC;
                        """
                }
                let stmt = try connection.prepare(sql)
                for index in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + index], at: Int32(index + 1))
                }
                if let cutoffUnix {
                    try stmt.bindInt(cutoffUnix, at: Int32(batchCount + 1))
                }
                while try stmt.step() {
                    if let signal = readFeedSignal(from: stmt) {
                        grouped[signal.videoId, default: []].append(signal)
                    }
                }
                offset = end
            }
            return grouped
        }
    }

    public func fetchAllFeedSignals(since cutoffUnix: Int?) async throws -> [FeedSignal] {
        let stmt: SQLiteStatement
        if let cutoffUnix {
            stmt = try connection.prepare("""
                SELECT video_id, source, rank, topic_label, source_video_id, seen_at
                FROM feed_signals
                WHERE seen_at >= ?
                ORDER BY seen_at DESC, rank ASC, video_id ASC;
                """)
            try stmt.bindInt(cutoffUnix, at: 1)
        } else {
            stmt = try connection.prepare("""
                SELECT video_id, source, rank, topic_label, source_video_id, seen_at
                FROM feed_signals
                ORDER BY seen_at DESC, rank ASC, video_id ASC;
                """)
        }
        var results: [FeedSignal] = []
        while try stmt.step() {
            if let signal = readFeedSignal(from: stmt) {
                results.append(signal)
            }
        }
        return results
    }

    public func fetchFeedVideoIds(sources: [VideoFeedSource], since cutoffUnix: Int?) async throws -> Set<String> {
        let uniqueSources = Array(Set(sources))
        guard !uniqueSources.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: uniqueSources.count).joined(separator: ", ")
        let sql: String
        if cutoffUnix != nil {
            sql = "SELECT DISTINCT video_id FROM feed_signals WHERE source IN (\(placeholders)) AND seen_at >= ?;"
        } else {
            sql = "SELECT DISTINCT video_id FROM feed_signals WHERE source IN (\(placeholders));"
        }
        let stmt = try connection.prepare(sql)
        for (idx, source) in uniqueSources.enumerated() {
            try stmt.bindText(source.rawValue, at: Int32(idx + 1))
        }
        if let cutoffUnix {
            try stmt.bindInt(cutoffUnix, at: Int32(uniqueSources.count + 1))
        }
        var ids: Set<String> = []
        while try stmt.step() {
            ids.insert(stmt.columnString(0))
        }
        return ids
    }

    public func replaceWatchLaterSignals(_ signals: [FeedSignal]) async throws {
        try connection.inTransaction {
            let deleteStmt = try connection.prepare("DELETE FROM feed_signals WHERE source = ?;")
            try deleteStmt.bindText(VideoFeedSource.watchLater.rawValue, at: 1)
            try deleteStmt.stepDone()

            guard !signals.isEmpty else { return }
            let insertStmt = try connection.prepare(Self.feedSignalUpsertSQL)
            for signal in signals where signal.source == .watchLater {
                try insertStmt.bindText(signal.videoId, at: 1)
                try insertStmt.bindText(VideoFeedSource.watchLater.rawValue, at: 2)
                try insertStmt.bindInt(signal.rank, at: 3)
                try insertStmt.bindText(signal.topicLabel, at: 4)
                try insertStmt.bindText(signal.sourceVideoId, at: 5)
                try insertStmt.bindInt(signal.seenAt, at: 6)
                try insertStmt.stepDone()
                try insertStmt.reset()
            }
        }
    }

    public func pruneFeedSignals(olderThan cutoffUnix: Int) async throws {
        // Keep Watch Later and Liked signals intact; prune only ephemeral discovery feeds.
        let stmt = try connection.prepare("""
            DELETE FROM feed_signals
            WHERE seen_at < ? AND source NOT IN (?, ?);
            """)
        try stmt.bindInt(cutoffUnix, at: 1)
        try stmt.bindText(VideoFeedSource.watchLater.rawValue, at: 2)
        try stmt.bindText(VideoFeedSource.likedVideos.rawValue, at: 3)
        try stmt.stepDone()
    }

    public func upsertSmartThemeAssignments(_ assignments: [SmartThemeAssignment]) async throws {
        guard !assignments.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                INSERT INTO smart_theme_assignments (
                    video_id, theme_id, confidence, reason, assigned_at,
                    routing_source, model_name, model_confidence
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(video_id, theme_id) DO UPDATE SET
                    confidence = excluded.confidence,
                    reason = excluded.reason,
                    assigned_at = excluded.assigned_at,
                    routing_source = excluded.routing_source,
                    model_name = excluded.model_name,
                    model_confidence = excluded.model_confidence;
                """)
            for item in assignments {
                try stmt.bindText(item.videoId, at: 1)
                try stmt.bindText(item.themeId, at: 2)
                try stmt.bindDouble(item.confidence, at: 3)
                try stmt.bindText(item.reason, at: 4)
                try stmt.bindInt(item.assignedAt, at: 5)
                try stmt.bindText(item.source.rawValue, at: 6)
                try stmt.bindText(item.modelName, at: 7)
                try stmt.bindDouble(item.modelConfidence, at: 8)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    /// Inserts smart assignments only when no existing row is present (or updates local heuristic only),
    /// ensuring background tag ingestion never downgrades `.geminiDecisions` / `.hybrid` rows.
    public func insertSmartThemeAssignmentsIfAbsent(_ assignments: [SmartThemeAssignment]) async throws {
        guard !assignments.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                INSERT INTO smart_theme_assignments (
                    video_id, theme_id, confidence, reason, assigned_at,
                    routing_source, model_name, model_confidence
                )
                SELECT ?, ?, ?, ?, ?, ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM videos WHERE video_id = ?)
                  AND EXISTS (SELECT 1 FROM themes WHERE theme_id = ?)
                ON CONFLICT(video_id, theme_id) DO UPDATE SET
                    confidence = MAX(smart_theme_assignments.confidence, excluded.confidence),
                    reason = excluded.reason,
                    assigned_at = MAX(smart_theme_assignments.assigned_at, excluded.assigned_at)
                WHERE smart_theme_assignments.routing_source = 'local_heuristic';
                """)
            for item in assignments {
                try stmt.bindText(item.videoId, at: 1)
                try stmt.bindText(item.themeId, at: 2)
                try stmt.bindDouble(item.confidence, at: 3)
                try stmt.bindText(item.reason, at: 4)
                try stmt.bindInt(item.assignedAt, at: 5)
                try stmt.bindText(item.source.rawValue, at: 6)
                try stmt.bindText(item.modelName, at: 7)
                try stmt.bindDouble(item.modelConfidence, at: 8)
                try stmt.bindText(item.videoId, at: 9)
                try stmt.bindText(item.themeId, at: 10)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    /// Atomically replaces smart assignments across `themeIds` inside a single SQLite transaction
    /// with FK guards (`WHERE EXISTS(...)`) so concurrent EPG reads never see a wiped table and
    /// mid-flight theme/video deletion cannot roll back the entire batch.
    public func replaceSmartThemeAssignments(
        forThemeIds themeIds: [String],
        replacingOnlySource: SmartThemeAssignmentSource?,
        preservingGeminiBacked: Bool,
        with assignments: [SmartThemeAssignment],
        pruneOlderThan cutoffUnix: Int?
    ) async throws {
        try connection.inTransaction {
            if !themeIds.isEmpty {
                if let source = replacingOnlySource {
                    let delStmt = try connection.prepare(
                        "DELETE FROM smart_theme_assignments WHERE theme_id = ? AND routing_source = ?;"
                    )
                    for themeId in themeIds {
                        try delStmt.bindText(themeId, at: 1)
                        try delStmt.bindText(source.rawValue, at: 2)
                        try delStmt.stepDone()
                        try delStmt.reset()
                    }
                } else {
                    let delStmt = try connection.prepare("DELETE FROM smart_theme_assignments WHERE theme_id = ?;")
                    for themeId in themeIds {
                        try delStmt.bindText(themeId, at: 1)
                        try delStmt.stepDone()
                        try delStmt.reset()
                    }
                }
            }

            if !assignments.isEmpty {
                let conflictClause: String
                if preservingGeminiBacked {
                    conflictClause = """
                        ON CONFLICT(video_id, theme_id) DO UPDATE SET
                            confidence = excluded.confidence,
                            reason = excluded.reason,
                            assigned_at = excluded.assigned_at,
                            routing_source = excluded.routing_source,
                            model_name = excluded.model_name,
                            model_confidence = excluded.model_confidence
                        WHERE smart_theme_assignments.routing_source = 'local_heuristic';
                        """
                } else {
                    conflictClause = """
                        ON CONFLICT(video_id, theme_id) DO UPDATE SET
                            confidence = excluded.confidence,
                            reason = excluded.reason,
                            assigned_at = excluded.assigned_at,
                            routing_source = excluded.routing_source,
                            model_name = excluded.model_name,
                            model_confidence = excluded.model_confidence;
                        """
                }
                let insertStmt = try connection.prepare("""
                    INSERT INTO smart_theme_assignments (
                        video_id, theme_id, confidence, reason, assigned_at,
                        routing_source, model_name, model_confidence
                    )
                    SELECT ?, ?, ?, ?, ?, ?, ?, ?
                    WHERE EXISTS (SELECT 1 FROM videos WHERE video_id = ?)
                      AND EXISTS (SELECT 1 FROM themes WHERE theme_id = ?)
                    \(conflictClause)
                    """)
                for item in assignments {
                    try insertStmt.bindText(item.videoId, at: 1)
                    try insertStmt.bindText(item.themeId, at: 2)
                    try insertStmt.bindDouble(item.confidence, at: 3)
                    try insertStmt.bindText(item.reason, at: 4)
                    try insertStmt.bindInt(item.assignedAt, at: 5)
                    try insertStmt.bindText(item.source.rawValue, at: 6)
                    try insertStmt.bindText(item.modelName, at: 7)
                    try insertStmt.bindDouble(item.modelConfidence, at: 8)
                    try insertStmt.bindText(item.videoId, at: 9)
                    try insertStmt.bindText(item.themeId, at: 10)
                    try insertStmt.stepDone()
                    try insertStmt.reset()
                }
            }

            if let cutoffUnix {
                let pruneStmt = try connection.prepare("DELETE FROM smart_theme_assignments WHERE assigned_at < ?;")
                try pruneStmt.bindInt(cutoffUnix, at: 1)
                try pruneStmt.stepDone()
            }
        }
    }

    public func fetchSmartThemeAssignments(forTheme themeId: String) async throws -> [SmartThemeAssignment] {
        let stmt = try connection.prepare("""
            SELECT video_id, theme_id, confidence, reason, assigned_at,
                   routing_source, model_name, model_confidence
            FROM smart_theme_assignments
            WHERE theme_id = ?
            ORDER BY confidence DESC, assigned_at DESC, video_id ASC;
            """)
        try stmt.bindText(themeId, at: 1)
        var results: [SmartThemeAssignment] = []
        while try stmt.step() {
            results.append(readSmartThemeAssignment(from: stmt))
        }
        return results
    }

    public func fetchAllSmartThemeAssignments() async throws -> [SmartThemeAssignment] {
        let stmt = try connection.prepare("""
            SELECT video_id, theme_id, confidence, reason, assigned_at,
                   routing_source, model_name, model_confidence
            FROM smart_theme_assignments
            ORDER BY theme_id ASC, confidence DESC, video_id ASC;
            """)
        var results: [SmartThemeAssignment] = []
        while try stmt.step() {
            results.append(readSmartThemeAssignment(from: stmt))
        }
        return results
    }

    public func deleteSmartThemeAssignments(forTheme themeId: String) async throws {
        let stmt = try connection.prepare("DELETE FROM smart_theme_assignments WHERE theme_id = ?;")
        try stmt.bindText(themeId, at: 1)
        try stmt.stepDone()
    }

    public func deleteSmartThemeAssignments(
        forTheme themeId: String,
        source: SmartThemeAssignmentSource
    ) async throws {
        let stmt = try connection.prepare(
            "DELETE FROM smart_theme_assignments WHERE theme_id = ? AND routing_source = ?;"
        )
        try stmt.bindText(themeId, at: 1)
        try stmt.bindText(source.rawValue, at: 2)
        try stmt.stepDone()
    }

    public func pruneSmartThemeAssignments(olderThan cutoffUnix: Int) async throws {
        let stmt = try connection.prepare("DELETE FROM smart_theme_assignments WHERE assigned_at < ?;")
        try stmt.bindInt(cutoffUnix, at: 1)
        try stmt.stepDone()
    }

    public func recordVideoInteraction(_ interaction: VideoInteractionSignal) async throws {
        try await recordVideoInteractions([interaction])
    }

    public func recordVideoInteractions(_ interactions: [VideoInteractionSignal]) async throws {
        guard !interactions.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                INSERT INTO video_interactions (
                    video_id, channel_id, kind, recorded_at
                ) VALUES (?, ?, ?, ?)
                ON CONFLICT(video_id, kind) DO UPDATE SET
                    channel_id = excluded.channel_id,
                    recorded_at = MAX(video_interactions.recorded_at, excluded.recorded_at);
                """)
            for item in interactions {
                try stmt.bindText(item.videoId, at: 1)
                try stmt.bindText(item.channelId, at: 2)
                try stmt.bindText(item.kind.rawValue, at: 3)
                try stmt.bindInt(item.recordedAt, at: 4)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func deleteVideoInteraction(videoId: String, kind: VideoInteractionKind) async throws {
        let stmt = try connection.prepare("DELETE FROM video_interactions WHERE video_id = ? AND kind = ?;")
        try stmt.bindText(videoId, at: 1)
        try stmt.bindText(kind.rawValue, at: 2)
        try stmt.stepDone()
    }

    public func fetchVideoInteractions(since cutoffUnix: Int?) async throws -> [VideoInteractionSignal] {
        let stmt: SQLiteStatement
        if let cutoffUnix {
            stmt = try connection.prepare("""
                SELECT video_id, channel_id, kind, recorded_at
                FROM video_interactions
                WHERE recorded_at >= ?
                ORDER BY recorded_at DESC, video_id ASC;
                """)
            try stmt.bindInt(cutoffUnix, at: 1)
        } else {
            stmt = try connection.prepare("""
                SELECT video_id, channel_id, kind, recorded_at
                FROM video_interactions
                ORDER BY recorded_at DESC, video_id ASC;
                """)
        }
        var results: [VideoInteractionSignal] = []
        while try stmt.step() {
            if let item = readVideoInteraction(from: stmt) {
                results.append(item)
            }
        }
        return results
    }

    private func readFeedSignal(from stmt: SQLiteStatement) -> FeedSignal? {
        guard let source = VideoFeedSource(rawValue: stmt.columnString(1)) else {
            return nil
        }
        return FeedSignal(
            videoId: stmt.columnString(0),
            source: source,
            rank: stmt.columnInt(2),
            topicLabel: stmt.columnOptionalString(3),
            sourceVideoId: stmt.columnOptionalString(4),
            seenAt: stmt.columnInt(5)
        )
    }

    private func readSmartThemeAssignment(from stmt: SQLiteStatement) -> SmartThemeAssignment {
        let rawSource = stmt.columnOptionalString(5) ?? SmartThemeAssignmentSource.localHeuristic.rawValue
        let source = SmartThemeAssignmentSource(rawValue: rawSource) ?? .localHeuristic
        return SmartThemeAssignment(
            videoId: stmt.columnString(0),
            themeId: stmt.columnString(1),
            confidence: stmt.columnDouble(2),
            reason: stmt.columnString(3),
            assignedAt: stmt.columnInt(4),
            source: source,
            modelName: stmt.columnOptionalString(6),
            modelConfidence: stmt.columnOptionalDouble(7)
        )
    }

    private func readVideoInteraction(from stmt: SQLiteStatement) -> VideoInteractionSignal? {
        guard let kind = VideoInteractionKind(rawValue: stmt.columnString(2)) else {
            return nil
        }
        return VideoInteractionSignal(
            videoId: stmt.columnString(0),
            channelId: stmt.columnString(1),
            kind: kind,
            recordedAt: stmt.columnInt(3)
        )
    }
}

// MARK: - GeminiDecisionRepository

extension SQLiteDatabaseStore {
    private static let geminiCacheSelectColumns = """
        video_id, theme_id, theme_profile_hash, video_content_hash, model,
        used_thumbnail, decision, probability, confidence, quality_score, authenticity_prob, reason, evaluated_at
        """

    public func fetchGeminiRoutingCache(
        videoIds: [String],
        themeId: String,
        themeProfileHash: String,
        model: String,
        usedThumbnail: Bool
    ) async throws -> [String: GeminiRoutingCacheEntry] {
        guard !videoIds.isEmpty else { return [:] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var results: [String: GeminiRoutingCacheEntry] = [:]
            results.reserveCapacity(uniqueIds.count)
            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let stmt = try connection.prepare("""
                    SELECT \(Self.geminiCacheSelectColumns)
                    FROM gemini_routing_cache
                    WHERE theme_id = ?
                      AND theme_profile_hash = ?
                      AND model = ?
                      AND used_thumbnail = ?
                      AND video_id IN (\(placeholders));
                    """)
                try stmt.bindText(themeId, at: 1)
                try stmt.bindText(themeProfileHash, at: 2)
                try stmt.bindText(model, at: 3)
                try stmt.bindBool(usedThumbnail, at: 4)
                for idx in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + idx], at: Int32(5 + idx))
                }
                while try stmt.step() {
                    let entry = readGeminiRoutingCacheEntry(from: stmt)
                    results[entry.videoId] = entry
                }
                offset = end
            }
            return results
        }
    }

    public func fetchGeminiRoutingCache(
        forVideos videoIds: [String],
        model: String,
        usedThumbnail: Bool?
    ) async throws -> [GeminiRoutingCacheEntry] {
        guard !videoIds.isEmpty else { return [] }
        let uniqueIds = Array(Set(videoIds))
        return try connection.inReadTransaction {
            var results: [GeminiRoutingCacheEntry] = []
            var offset = 0
            while offset < uniqueIds.count {
                let end = min(offset + Self.sqlInClauseBatchSize, uniqueIds.count)
                let batchCount = end - offset
                let placeholders = Array(repeating: "?", count: batchCount).joined(separator: ", ")
                let thumbFilter = usedThumbnail != nil ? "AND used_thumbnail = ?" : ""
                let stmt = try connection.prepare("""
                    SELECT \(Self.geminiCacheSelectColumns)
                    FROM gemini_routing_cache
                    WHERE model = ?
                      \(thumbFilter)
                      AND video_id IN (\(placeholders));
                    """)
                var bindIndex: Int32 = 1
                try stmt.bindText(model, at: bindIndex)
                bindIndex += 1
                if let usedThumbnail {
                    try stmt.bindBool(usedThumbnail, at: bindIndex)
                    bindIndex += 1
                }
                for idx in 0..<batchCount {
                    try stmt.bindText(uniqueIds[offset + idx], at: bindIndex + Int32(idx))
                }
                while try stmt.step() {
                    results.append(readGeminiRoutingCacheEntry(from: stmt))
                }
                offset = end
            }
            return results
        }
    }

    public func upsertGeminiRoutingCache(_ entries: [GeminiRoutingCacheEntry]) async throws {
        guard !entries.isEmpty else { return }
        try connection.inTransaction {
            // FK-guarded insert so deleting a theme or video mid-flight never rolls back an entire paid batch.
            // Preserve existing quality_score / authenticity_prob only when video_content_hash is unchanged.
            let stmt = try connection.prepare("""
                INSERT INTO gemini_routing_cache (
                    video_id, theme_id, theme_profile_hash, video_content_hash, model,
                    used_thumbnail, decision, probability, confidence, quality_score, authenticity_prob, reason, evaluated_at
                )
                SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM videos WHERE video_id = ?)
                  AND EXISTS (SELECT 1 FROM themes WHERE theme_id = ?)
                ON CONFLICT(video_id, theme_id, theme_profile_hash, model, used_thumbnail) DO UPDATE SET
                    video_content_hash = excluded.video_content_hash,
                    decision = excluded.decision,
                    probability = excluded.probability,
                    confidence = excluded.confidence,
                    quality_score = CASE
                        WHEN excluded.video_content_hash = gemini_routing_cache.video_content_hash
                        THEN COALESCE(excluded.quality_score, gemini_routing_cache.quality_score)
                        ELSE excluded.quality_score
                    END,
                    authenticity_prob = CASE
                        WHEN excluded.video_content_hash = gemini_routing_cache.video_content_hash
                        THEN COALESCE(excluded.authenticity_prob, gemini_routing_cache.authenticity_prob)
                        ELSE excluded.authenticity_prob
                    END,
                    reason = excluded.reason,
                    evaluated_at = excluded.evaluated_at;
                """)
            for entry in entries {
                try stmt.bindText(entry.videoId, at: 1)
                try stmt.bindText(entry.themeId, at: 2)
                try stmt.bindText(entry.themeProfileHash, at: 3)
                try stmt.bindText(entry.videoContentHash, at: 4)
                try stmt.bindText(entry.model, at: 5)
                try stmt.bindBool(entry.usedThumbnail, at: 6)
                try stmt.bindBool(entry.decision, at: 7)
                try stmt.bindDouble(entry.probability, at: 8)
                try stmt.bindDouble(entry.confidence, at: 9)
                try stmt.bindDouble(entry.qualityScore, at: 10)
                try stmt.bindDouble(entry.authenticityProbability, at: 11)
                try stmt.bindText(entry.reason, at: 12)
                try stmt.bindInt(entry.evaluatedAt, at: 13)
                try stmt.bindText(entry.videoId, at: 14)
                try stmt.bindText(entry.themeId, at: 15)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func deleteGeminiRoutingCache(
        forTheme themeId: String,
        keepingProfileHash: String?
    ) async throws {
        if let keepingProfileHash {
            let stmt = try connection.prepare("""
                DELETE FROM gemini_routing_cache
                WHERE theme_id = ? AND theme_profile_hash != ?;
                """)
            try stmt.bindText(themeId, at: 1)
            try stmt.bindText(keepingProfileHash, at: 2)
            try stmt.stepDone()
        } else {
            let stmt = try connection.prepare("DELETE FROM gemini_routing_cache WHERE theme_id = ?;")
            try stmt.bindText(themeId, at: 1)
            try stmt.stepDone()
        }
    }

    @discardableResult
    public func deleteAllGeminiRoutingCache() async throws -> Int {
        try connection.inTransaction {
            let beforeRouting = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_routing_cache;") ?? 0
            let beforePairs = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_story_pairs;") ?? 0
            try connection.execute("DELETE FROM gemini_routing_cache;")
            try connection.execute("DELETE FROM gemini_story_pairs;")
            return beforeRouting + beforePairs
        }
    }

    public func countGeminiRoutingCacheEntries() async throws -> Int {
        try connection.inReadTransaction {
            let routing = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_routing_cache;") ?? 0
            let pairs = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_story_pairs;") ?? 0
            return routing + pairs
        }
    }

    @discardableResult
    public func pruneGeminiRoutingCache(
        positiveCutoffUnix: Int,
        negativeCutoffUnix: Int,
        maxRows: Int?
    ) async throws -> Int {
        try connection.inTransaction {
            let before = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_routing_cache;") ?? 0
            let ttlStmt = try connection.prepare("""
                DELETE FROM gemini_routing_cache
                WHERE (decision = 1 AND evaluated_at < ?)
                   OR (decision = 0 AND evaluated_at < ?);
                """)
            try ttlStmt.bindInt(positiveCutoffUnix, at: 1)
            try ttlStmt.bindInt(negativeCutoffUnix, at: 2)
            try ttlStmt.stepDone()

            if let maxRows, maxRows >= 0 {
                let current = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_routing_cache;") ?? 0
                if current > maxRows {
                    let overflow = current - maxRows
                    let capStmt = try connection.prepare("""
                        DELETE FROM gemini_routing_cache
                        WHERE rowid IN (
                            SELECT rowid FROM gemini_routing_cache
                            ORDER BY evaluated_at ASC
                            LIMIT ?
                        );
                        """)
                    try capStmt.bindInt(overflow, at: 1)
                    try capStmt.stepDone()
                }
            }
            let after = try connection.queryScalarInt("SELECT COUNT(*) FROM gemini_routing_cache;") ?? 0
            return max(0, before - after)
        }
    }

    public func fetchGeminiDailyUsage(dateKey: String) async throws -> GeminiDailyUsage {
        let stmt = try connection.prepare("""
            SELECT date_key, request_count, candidates_evaluated, input_tokens,
                   cached_tokens, cache_hits, errors_count, estimated_cost_usd, updated_at
            FROM gemini_usage_ledger
            WHERE date_key = ?;
            """)
        try stmt.bindText(dateKey, at: 1)
        guard try stmt.step() else {
            return GeminiDailyUsage(dateKey: dateKey)
        }
        return readGeminiDailyUsage(from: stmt)
    }

    @discardableResult
    public func recordGeminiUsage(
        dateKey: String,
        requestDelta: Int,
        candidatesDelta: Int,
        inputTokensDelta: Int,
        cachedTokensDelta: Int,
        cacheHitsDelta: Int,
        errorsDelta: Int,
        estimatedCostUSDDelta: Double,
        updatedAt: Int
    ) async throws -> GeminiDailyUsage {
        guard requestDelta >= 0,
              candidatesDelta >= 0,
              inputTokensDelta >= 0,
              cachedTokensDelta >= 0,
              cacheHitsDelta >= 0,
              errorsDelta >= 0,
              estimatedCostUSDDelta.isFinite,
              estimatedCostUSDDelta >= 0 else {
            throw DomainError.invalidInput("Gemini usage deltas must be non-negative.")
        }
        return try connection.inTransaction {
            let upsert = try connection.prepare("""
                INSERT INTO gemini_usage_ledger (
                    date_key, request_count, candidates_evaluated, input_tokens,
                    cached_tokens, cache_hits, errors_count, estimated_cost_usd, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(date_key) DO UPDATE SET
                    request_count = request_count + excluded.request_count,
                    candidates_evaluated = candidates_evaluated + excluded.candidates_evaluated,
                    input_tokens = input_tokens + excluded.input_tokens,
                    cached_tokens = cached_tokens + excluded.cached_tokens,
                    cache_hits = cache_hits + excluded.cache_hits,
                    errors_count = errors_count + excluded.errors_count,
                    estimated_cost_usd = estimated_cost_usd + excluded.estimated_cost_usd,
                    updated_at = MAX(updated_at, excluded.updated_at);
                """)
            try upsert.bindText(dateKey, at: 1)
            try upsert.bindInt(requestDelta, at: 2)
            try upsert.bindInt(candidatesDelta, at: 3)
            try upsert.bindInt(inputTokensDelta, at: 4)
            try upsert.bindInt(cachedTokensDelta, at: 5)
            try upsert.bindInt(cacheHitsDelta, at: 6)
            try upsert.bindInt(errorsDelta, at: 7)
            try upsert.bindDouble(estimatedCostUSDDelta, at: 8)
            try upsert.bindInt(updatedAt, at: 9)
            try upsert.stepDone()

            let select = try connection.prepare("""
                SELECT date_key, request_count, candidates_evaluated, input_tokens,
                       cached_tokens, cache_hits, errors_count, estimated_cost_usd, updated_at
                FROM gemini_usage_ledger
                WHERE date_key = ?;
                """)
            try select.bindText(dateKey, at: 1)
            guard try select.step() else {
                return GeminiDailyUsage(dateKey: dateKey)
            }
            return readGeminiDailyUsage(from: select)
        }
    }

    public func fetchRecentGeminiUsage(limitDays: Int) async throws -> [GeminiDailyUsage] {
        guard limitDays > 0 else { return [] }
        let stmt = try connection.prepare("""
            SELECT date_key, request_count, candidates_evaluated, input_tokens,
                   cached_tokens, cache_hits, errors_count, estimated_cost_usd, updated_at
            FROM gemini_usage_ledger
            ORDER BY date_key DESC
            LIMIT ?;
            """)
        try stmt.bindInt(limitDays, at: 1)
        var results: [GeminiDailyUsage] = []
        while try stmt.step() {
            results.append(readGeminiDailyUsage(from: stmt))
        }
        return results
    }

    public func pruneGeminiUsageLedger(beforeDateKey cutoffDateKey: String) async throws {
        let stmt = try connection.prepare("DELETE FROM gemini_usage_ledger WHERE date_key < ?;")
        try stmt.bindText(cutoffDateKey, at: 1)
        try stmt.stepDone()
    }

    public func fetchGeminiStoryPairs(
        forVideoIds videoIds: [String],
        model: String
    ) async throws -> [GeminiStoryPairEntry] {
        let uniqueIds = Array(Set(videoIds))
        guard !uniqueIds.isEmpty else { return [] }

        return try connection.inReadTransaction {
            var byKey: [String: GeminiStoryPairEntry] = [:]
            for start in stride(from: 0, to: uniqueIds.count, by: 400) {
                let chunk = Array(uniqueIds[start..<min(start + 400, uniqueIds.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let sql = """
                    SELECT video_id_a, video_id_b, model, is_same_story, probability, confidence, evaluated_at
                    FROM gemini_story_pairs
                    WHERE model = ?
                      AND (video_id_a IN (\(placeholders)) OR video_id_b IN (\(placeholders)));
                    """
                let stmt = try connection.prepare(sql)
                try stmt.bindText(model, at: 1)
                for (idx, vid) in chunk.enumerated() {
                    try stmt.bindText(vid, at: Int32(2 + idx))
                    try stmt.bindText(vid, at: Int32(2 + chunk.count + idx))
                }
                while try stmt.step() {
                    let entry = GeminiStoryPairEntry(
                        videoIdA: stmt.columnString(0),
                        videoIdB: stmt.columnString(1),
                        model: stmt.columnString(2),
                        isSameStory: stmt.columnBool(3),
                        probability: stmt.columnDouble(4),
                        confidence: stmt.columnDouble(5),
                        evaluatedAt: stmt.columnInt(6)
                    )
                    byKey[entry.canonicalPairKey] = entry
                }
            }
            return Array(byKey.values)
        }
    }

    public func fetchRecentGeminiStoryPairs(
        model: String,
        since cutoffUnix: Int
    ) async throws -> [GeminiStoryPairEntry] {
        let stmt = try connection.prepare("""
            SELECT video_id_a, video_id_b, model, is_same_story, probability, confidence, evaluated_at
            FROM gemini_story_pairs
            WHERE model = ? AND evaluated_at >= ?;
            """)
        try stmt.bindText(model, at: 1)
        try stmt.bindInt(cutoffUnix, at: 2)
        var results: [GeminiStoryPairEntry] = []
        while try stmt.step() {
            results.append(
                GeminiStoryPairEntry(
                    videoIdA: stmt.columnString(0),
                    videoIdB: stmt.columnString(1),
                    model: stmt.columnString(2),
                    isSameStory: stmt.columnBool(3),
                    probability: stmt.columnDouble(4),
                    confidence: stmt.columnDouble(5),
                    evaluatedAt: stmt.columnInt(6)
                )
            )
        }
        return results
    }

    public func upsertGeminiStoryPairs(_ entries: [GeminiStoryPairEntry]) async throws {
        guard !entries.isEmpty else { return }
        try connection.inTransaction {
            let stmt = try connection.prepare("""
                INSERT INTO gemini_story_pairs (
                    video_id_a, video_id_b, model, is_same_story, probability, confidence, evaluated_at
                )
                SELECT ?, ?, ?, ?, ?, ?, ?
                WHERE EXISTS (SELECT 1 FROM videos WHERE video_id = ?)
                  AND EXISTS (SELECT 1 FROM videos WHERE video_id = ?)
                ON CONFLICT(video_id_a, video_id_b, model) DO UPDATE SET
                    is_same_story = excluded.is_same_story,
                    probability = excluded.probability,
                    confidence = excluded.confidence,
                    evaluated_at = excluded.evaluated_at;
                """)
            for entry in entries {
                let (idA, idB) = entry.videoIdA <= entry.videoIdB
                    ? (entry.videoIdA, entry.videoIdB)
                    : (entry.videoIdB, entry.videoIdA)
                guard idA != idB else { continue }
                try stmt.bindText(idA, at: 1)
                try stmt.bindText(idB, at: 2)
                try stmt.bindText(entry.model, at: 3)
                try stmt.bindBool(entry.isSameStory, at: 4)
                try stmt.bindDouble(entry.probability, at: 5)
                try stmt.bindDouble(entry.confidence, at: 6)
                try stmt.bindInt(entry.evaluatedAt, at: 7)
                try stmt.bindText(idA, at: 8)
                try stmt.bindText(idB, at: 9)
                try stmt.stepDone()
                try stmt.reset()
            }
        }
    }

    public func pruneGeminiStoryPairs(olderThan cutoffUnix: Int) async throws {
        let stmt = try connection.prepare("DELETE FROM gemini_story_pairs WHERE evaluated_at < ?;")
        try stmt.bindInt(cutoffUnix, at: 1)
        try stmt.stepDone()
    }

    public func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String
    ) async throws -> Set<String> {
        try await fetchGeminiSyntheticFlaggedVideoIds(
            belowAuthenticityProb: threshold,
            model: model,
            since: nil
        )
    }

    /// Returns only videos whose **most recent** within-TTL authenticity evaluation scored below `threshold`,
    /// so newer (e.g. thumbnail-assisted) high-authenticity evaluations cleanly supersede older flags.
    public func fetchGeminiSyntheticFlaggedVideoIds(
        belowAuthenticityProb threshold: Double,
        model: String,
        since cutoffUnix: Int?
    ) async throws -> Set<String> {
        let sql: String
        if cutoffUnix != nil {
            sql = """
                WITH latest_auth AS (
                    SELECT video_id,
                           authenticity_prob,
                           ROW_NUMBER() OVER (
                               PARTITION BY video_id
                               ORDER BY evaluated_at DESC, used_thumbnail DESC
                           ) AS rn
                    FROM gemini_routing_cache
                    WHERE model = ?
                      AND authenticity_prob IS NOT NULL
                      AND evaluated_at >= ?
                )
                SELECT video_id
                FROM latest_auth
                WHERE rn = 1 AND authenticity_prob < ?;
                """
        } else {
            sql = """
                WITH latest_auth AS (
                    SELECT video_id,
                           authenticity_prob,
                           ROW_NUMBER() OVER (
                               PARTITION BY video_id
                               ORDER BY evaluated_at DESC, used_thumbnail DESC
                           ) AS rn
                    FROM gemini_routing_cache
                    WHERE model = ?
                      AND authenticity_prob IS NOT NULL
                )
                SELECT video_id
                FROM latest_auth
                WHERE rn = 1 AND authenticity_prob < ?;
                """
        }
        let stmt = try connection.prepare(sql)
        try stmt.bindText(model, at: 1)
        if let cutoffUnix {
            try stmt.bindInt(cutoffUnix, at: 2)
            try stmt.bindDouble(threshold, at: 3)
        } else {
            try stmt.bindDouble(threshold, at: 2)
        }
        var flagged: Set<String> = []
        while try stmt.step() {
            flagged.insert(stmt.columnString(0))
        }
        return flagged
    }

    private func readGeminiRoutingCacheEntry(from stmt: SQLiteStatement) -> GeminiRoutingCacheEntry {
        GeminiRoutingCacheEntry(
            videoId: stmt.columnString(0),
            themeId: stmt.columnString(1),
            themeProfileHash: stmt.columnString(2),
            videoContentHash: stmt.columnString(3),
            model: stmt.columnString(4),
            usedThumbnail: stmt.columnBool(5),
            decision: stmt.columnBool(6),
            probability: stmt.columnDouble(7),
            confidence: stmt.columnDouble(8),
            qualityScore: stmt.columnOptionalDouble(9),
            authenticityProbability: stmt.columnOptionalDouble(10),
            reason: stmt.columnOptionalString(11),
            evaluatedAt: stmt.columnInt(12)
        )
    }

    private func readGeminiDailyUsage(from stmt: SQLiteStatement) -> GeminiDailyUsage {
        GeminiDailyUsage(
            dateKey: stmt.columnString(0),
            requestCount: stmt.columnInt(1),
            candidatesEvaluated: stmt.columnInt(2),
            inputTokens: stmt.columnInt(3),
            cachedTokens: stmt.columnInt(4),
            cacheHits: stmt.columnInt(5),
            errorsCount: stmt.columnInt(6),
            estimatedCostUSD: stmt.columnDouble(7),
            updatedAt: stmt.columnInt(8)
        )
    }
}
