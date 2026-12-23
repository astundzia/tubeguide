import CryptoKit
import Darwin
import Foundation
import os
import Security
import TubeGuideDomain

@_silgen_name("flock")
private func tgFlock(_ fd: Int32, _ operation: Int32) -> Int32

/// Owner-only (`0600`) AES-256-GCM encrypted local file credential store in
/// `~/Library/Application Support/TubeGuide` used automatically for ad-hoc / locally built
/// macOS apps so rebuilds never trigger repeated legacy login-Keychain password prompts due
/// to changing ad-hoc `CDHash` values.
public final class FileProtectedCredentialStore: CredentialStoring, @unchecked Sendable {
    public static let maxCredentialFileBytes: Int = 256 * 1024
    private static let encryptedFormatIdentifier = "tg-local-cred-aesgcm-v1"
    private static let keyDomainSalt = "com.astundzia.tubeguide.local-credentials.aesgcm.v1"

    /// Process-wide per-path lock registry so separate `FileProtectedCredentialStore` instances
    /// targeting the same path serialize cleanly even before directory `flock(2)` is acquired.
    private static let pathLocks = OSAllocatedUnfairLock<[String: NSLock]>(initialState: [:])

    private struct EncryptedStoreEnvelope: Codable {
        var format: String
        var saltBase64: String
        var combinedBase64: String
    }

    public static func defaultStorageURL() -> URL {
        #if os(macOS)
        let baseDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        #else
        let baseDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        #endif
        return baseDirectory
            .appendingPathComponent("TubeGuide", isDirectory: true)
            .appendingPathComponent("auth-credentials.json", isDirectory: false)
    }

    /// Returns the default platform-appropriate credentials file path
    /// (`Application Support` on macOS, `Library/Caches` on tvOS/iOS).
    public static func defaultCredentialsURL() -> URL {
        defaultStorageURL()
    }

    public let fileURL: URL

    public init(fileURL: URL = FileProtectedCredentialStore.defaultStorageURL()) {
        self.fileURL = fileURL
    }

    public func saveData(_ data: Data, forKey key: String) throws {
        try withFileLock(exclusive: true) {
            var map: [String: String]
            do {
                map = try loadMapLocked()
            } catch DomainError.decodingError {
                quarantineCorruptFileLocked()
                map = [:]
            }
            map[key] = data.base64EncodedString()
            try saveMapLocked(map)
        }
    }

    public func loadData(forKey key: String) throws -> Data? {
        try withFileLock(exclusive: false) {
            let map = try loadMapLocked()
            guard let encoded = map[key] else { return nil }
            guard let decoded = Data(base64Encoded: encoded) else {
                throw DomainError.decodingError("Stored credential for key '\(key)' is not valid base64.")
            }
            return decoded
        }
    }

    public func deleteData(forKey key: String) throws {
        try withFileLock(exclusive: true) {
            var map: [String: String]
            do {
                map = try loadMapLocked()
            } catch DomainError.decodingError {
                quarantineCorruptFileLocked()
                return
            }
            guard map.removeValue(forKey: key) != nil else { return }
            try saveMapLocked(map)
        }
    }

    /// Loads every valid key/value pair from this file store (used by `AdaptiveCredentialStore`
    /// to migrate ad-hoc credentials into Keychain when upgrading to a Developer-signed build).
    internal func loadAllEntries() throws -> [String: Data] {
        try withFileLock(exclusive: false) {
            let map = try loadMapLocked()
            var entries: [String: Data] = [:]
            entries.reserveCapacity(map.count)
            for (key, encoded) in map {
                if let decoded = Data(base64Encoded: encoded) {
                    entries[key] = decoded
                }
            }
            return entries
        }
    }

    /// Removes the underlying credential file (only called after successful Keychain migration).
    internal func removeStorageFile() throws {
        try withFileLock(exclusive: true) {
            var st = Darwin.stat()
            guard Darwin.lstat(fileURL.path, &st) == 0 else { return }
            guard (st.st_mode & S_IFMT) == S_IFREG else { return }
            if Darwin.unlink(fileURL.path) != 0 && errno != ENOENT {
                throw DomainError.persistenceError(
                    "Failed to remove migrated local credentials file: \(Self.errnoMessage(errno))"
                )
            }
        }
    }

    // MARK: - Cross-Instance & Cross-Process Locking

    private func withFileLock<T>(exclusive: Bool, _ body: () throws -> T) throws -> T {
        let canonicalPath = fileURL.standardizedFileURL.path
        let processLock = Self.pathLocks.withLock { table -> NSLock in
            if let existing = table[canonicalPath] {
                return existing
            }
            let created = NSLock()
            table[canonicalPath] = created
            return created
        }

        processLock.lock()
        defer { processLock.unlock() }

        let dirURL = fileURL.deletingLastPathComponent()
        let dirPath = dirURL.path
        if exclusive {
            try? FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            _ = Darwin.chmod(dirPath, mode_t(0o700))
        }
        let dirFD = Darwin.open(dirPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            let flockOp = exclusive ? LOCK_EX : LOCK_SH
            while tgFlock(dirFD, flockOp) != 0 && errno == EINTR {}
        }
        defer {
            if dirFD >= 0 {
                _ = tgFlock(dirFD, LOCK_UN)
                _ = Darwin.close(dirFD)
            }
        }

        return try body()
    }

    // MARK: - Device-Bound AES-256-GCM Encryption

    private static func deviceBindingSeed() -> Data {
        var seed = keyDomainSalt
        seed += "|uid=\(Darwin.getuid())"
        #if os(macOS)
        var uuidBytes = [UInt8](repeating: 0, count: 16)
        var timeout = timespec(tv_sec: 1, tv_nsec: 0)
        let rc = uuidBytes.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return Darwin.gethostuuid(base, &timeout)
        }
        if rc == 0 {
            let hex = uuidBytes.map { String(format: "%02x", $0) }.joined()
            seed += "|hw=\(hex)"
        } else {
            seed += "|home=\(FileManager.default.homeDirectoryForCurrentUser.path)"
        }
        #else
        seed += "|home=\(FileManager.default.homeDirectoryForCurrentUser.path)"
        #endif
        return Data(seed.utf8)
    }

    private static func deriveEncryptionKey(salt: Data) -> SymmetricKey {
        let ikm = SymmetricKey(data: deviceBindingSeed())
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: salt,
            info: Data(encryptedFormatIdentifier.utf8),
            outputByteCount: 32
        )
    }

    private static func encryptPayload(_ plaintext: Data) throws -> Data {
        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = deriveEncryptionKey(salt: salt)
        let aad = Data(encryptedFormatIdentifier.utf8)
        let sealedBox = try AES.GCM.seal(plaintext, using: key, authenticating: aad)
        guard let combined = sealedBox.combined else {
            throw DomainError.persistenceError("Failed to seal encrypted local credentials payload.")
        }
        let envelope = EncryptedStoreEnvelope(
            format: encryptedFormatIdentifier,
            saltBase64: salt.base64EncodedString(),
            combinedBase64: combined.base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    private static func decodeAndDecryptMap(from data: Data) throws -> [String: String] {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(EncryptedStoreEnvelope.self, from: data),
           envelope.format == encryptedFormatIdentifier {
            guard let salt = Data(base64Encoded: envelope.saltBase64),
                  let combined = Data(base64Encoded: envelope.combinedBase64) else {
                throw DomainError.decodingError("Malformed base64 in encrypted local credentials envelope.")
            }
            let key = deriveEncryptionKey(salt: salt)
            let aad = Data(encryptedFormatIdentifier.utf8)
            do {
                let sealedBox = try AES.GCM.SealedBox(combined: combined)
                let plaintext = try AES.GCM.open(sealedBox, using: key, authenticating: aad)
                return try decoder.decode([String: String].self, from: plaintext)
            } catch {
                throw DomainError.decodingError(
                    "Failed to decrypt local credentials file: \(error.localizedDescription)"
                )
            }
        }
        // Seamless migration from legacy plaintext JSON maps; next save re-encrypts with AES-GCM.
        do {
            return try decoder.decode([String: String].self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode local credentials file: \(error.localizedDescription)")
        }
    }

    private func quarantineCorruptFileLocked() {
        var st = Darwin.stat()
        guard Darwin.lstat(fileURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let dir = fileURL.deletingLastPathComponent()
        let quarantineURL = dir.appendingPathComponent(
            "\(fileURL.lastPathComponent).corrupt-\(stamp)-\(UUID().uuidString.prefix(6).lowercased())",
            isDirectory: false
        )
        if Darwin.rename(fileURL.path, quarantineURL.path) != 0 {
            _ = Darwin.unlink(fileURL.path)
        } else {
            _ = Darwin.chmod(quarantineURL.path, mode_t(0o600))
            var mutableQ = quarantineURL
            var rv = URLResourceValues()
            rv.isExcludedFromBackup = true
            try? mutableQ.setResourceValues(rv)
        }
    }

    // MARK: - Private Locked I/O (0600 Owner-Only)

    private func loadMapLocked() throws -> [String: String] {
        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return [:]
            }
            if err == ELOOP {
                throw DomainError.persistenceError(
                    "Refusing to read local credentials file through a symbolic link."
                )
            }
            throw DomainError.persistenceError(
                "Failed to open local credentials file: \(Self.errnoMessage(err))"
            )
        }
        defer { _ = Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DomainError.persistenceError(
                "Failed to inspect local credentials file metadata: \(Self.errnoMessage(errno))"
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DomainError.persistenceError(
                "Local credentials path is not a regular file."
            )
        }
        guard st.st_uid == Darwin.getuid() else {
            throw DomainError.persistenceError(
                "Local credentials file is not owned by the current user."
            )
        }
        if (st.st_mode & 0o077) != 0 {
            guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
                throw DomainError.persistenceError(
                    "Local credentials file has overly permissive permissions and could not be tightened to 0600."
                )
            }
        }
        guard st.st_size <= Int64(Self.maxCredentialFileBytes) else {
            throw DomainError.decodingError(
                "Local credentials file exceeds maximum size limit (\(Self.maxCredentialFileBytes) bytes)."
            )
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead > 0 {
                if data.count + bytesRead > Self.maxCredentialFileBytes {
                    throw DomainError.decodingError(
                        "Local credentials file exceeds maximum size limit (\(Self.maxCredentialFileBytes) bytes)."
                    )
                }
                data.append(contentsOf: buffer[0..<bytesRead])
            } else if bytesRead == 0 {
                break
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                throw DomainError.persistenceError(
                    "Failed to read local credentials file: \(Self.errnoMessage(err))"
                )
            }
        }

        guard !data.isEmpty else { return [:] }
        return try Self.decodeAndDecryptMap(from: data)
    }

    private func saveMapLocked(_ map: [String: String]) throws {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw DomainError.persistenceError(
                "Failed to create local credentials directory: \(error.localizedDescription)"
            )
        }

        // Unconditionally enforce owner-only (0700) permissions on the parent directory even if it pre-existed.
        guard Darwin.chmod(dir.path, mode_t(0o700)) == 0 else {
            throw DomainError.persistenceError(
                "Failed to enforce 0700 permissions on local credentials directory: \(Self.errnoMessage(errno))"
            )
        }

        // Refuse to replace a symlink at the target credential path.
        var existingStat = Darwin.stat()
        if Darwin.lstat(fileURL.path, &existingStat) == 0,
           (existingStat.st_mode & S_IFMT) == S_IFLNK
        {
            throw DomainError.persistenceError(
                "Refusing to write local credentials over a symbolic link."
            )
        }

        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let plaintext = try encoder.encode(map)
            data = try Self.encryptPayload(plaintext)
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            throw DomainError.persistenceError(
                "Failed to encrypt local credentials file: \(error.localizedDescription)"
            )
        }

        let tempURL = dir.appendingPathComponent(
            ".\(fileURL.lastPathComponent).tmp-\(UUID().uuidString)",
            isDirectory: false
        )
        let tempPath = tempURL.path

        // Create sibling temp file with strict 0600 permissions from birth (no 0644 TOCTOU window).
        let fd = Darwin.open(
            tempPath,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else {
            throw DomainError.persistenceError(
                "Failed to create temporary credentials file: \(Self.errnoMessage(errno))"
            )
        }

        var fdClosed = false
        var didRename = false
        defer {
            if !fdClosed {
                _ = Darwin.close(fd)
            }
            if !didRename {
                _ = Darwin.unlink(tempPath)
            }
        }

        // Explicitly verify/enforce 0600 on the open descriptor before writing any secret bytes.
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            throw DomainError.persistenceError(
                "Failed to enforce 0600 permissions on temporary credentials file: \(Self.errnoMessage(errno))"
            )
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: totalWritten),
                    rawBuffer.count - totalWritten
                )
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    let err = written < 0 ? errno : EIO
                    throw DomainError.persistenceError(
                        "Failed to write temporary credentials file: \(Self.errnoMessage(err))"
                    )
                }
            }
        }

        guard Darwin.fsync(fd) == 0 else {
            throw DomainError.persistenceError(
                "Failed to fsync temporary credentials file: \(Self.errnoMessage(errno))"
            )
        }

        let closeResult = Darwin.close(fd)
        fdClosed = true
        guard closeResult == 0 else {
            throw DomainError.persistenceError(
                "Failed to close temporary credentials file: \(Self.errnoMessage(errno))"
            )
        }

        // Exclude credential file from Time Machine / local backups before making it visible.
        var mutableTempURL = tempURL
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        do {
            try mutableTempURL.setResourceValues(resourceValues)
        } catch {
            throw DomainError.persistenceError(
                "Failed to mark local credentials file excluded from backups: \(error.localizedDescription)"
            )
        }

        guard Darwin.rename(tempPath, fileURL.path) == 0 else {
            throw DomainError.persistenceError(
                "Failed to atomically replace local credentials file: \(Self.errnoMessage(errno))"
            )
        }
        didRename = true
    }

    private static func errnoMessage(_ code: Int32) -> String {
        if let cString = Darwin.strerror(code) {
            return "\(String(cString: cString)) (errno \(code))"
        }
        return "errno \(code)"
    }
}

/// Inspects the current macOS process code signature to detect whether it carries a stable
/// Apple Developer Team ID (safe for macOS Keychain ACL persistence across rebuilds) or is
/// ad-hoc / unsigned (where legacy login Keychain would prompt for a password on every rebuild).
public enum ProcessCodeSignatureInspector: Sendable {
    public static func hasStableDeveloperSignature() -> Bool {
        #if os(macOS)
        var code: SecCode?
        guard SecCodeCopySelf(SecCSFlags(), &code) == errSecSuccess, let code else {
            return false
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode) == errSecSuccess, let staticCode else {
            return false
        }
        var infoRef: CFDictionary?
        let status = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoRef
        )
        guard status == errSecSuccess, let info = infoRef as? [String: Any] else {
            return false
        }

        if let flags = info[kSecCodeInfoFlags as String] as? UInt32 {
            // kSecCodeSignatureAdhoc = 0x0002
            if (flags & 0x0002) != 0 {
                return false
            }
        }
        if let teamId = info[kSecCodeInfoTeamIdentifier as String] as? String,
           !teamId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
        #else
        // tvOS/iOS apps run inside signed sandboxed containers and always use Keychain directly.
        return true
        #endif
    }
}

/// Selects macOS Keychain when signed with a stable Apple Developer certificate, and falls back
/// seamlessly to owner-only (`0600`) local file storage for ad-hoc signed builds so launch never
/// triggers repeated Keychain password dialogs. On tvOS, always routes directly to Keychain.
public final class AdaptiveCredentialStore: CredentialStoring, Sendable {
    public enum Backend: String, Sendable, Equatable {
        case keychain
        case localProtectedFile
    }

    public let activeBackend: Backend
    private let underlying: any CredentialStoring

    public init(
        keychainStore: any CredentialStoring = KeychainCredentialStore(),
        fileStore: any CredentialStoring = FileProtectedCredentialStore(),
        hasDeveloperSignature: Bool = ProcessCodeSignatureInspector.hasStableDeveloperSignature()
    ) {
        #if os(tvOS)
        _ = fileStore
        _ = hasDeveloperSignature
        self.activeBackend = .keychain
        self.underlying = keychainStore
        #else
        if hasDeveloperSignature {
            self.activeBackend = .keychain
            self.underlying = keychainStore
            Self.migrateLegacyFileCredentialsIfPresent(from: fileStore, to: keychainStore)
        } else {
            self.activeBackend = .localProtectedFile
            self.underlying = fileStore
        }
        #endif
    }

    /// Migrates any credentials stored in `FileProtectedCredentialStore` (from an earlier ad-hoc
    /// or unsigned build) into macOS Keychain upon upgrading to a Developer-signed build, then
    /// removes the legacy file once all keys are safely persisted in Keychain.
    private static func migrateLegacyFileCredentialsIfPresent(
        from fileStore: any CredentialStoring,
        to keychainStore: any CredentialStoring
    ) {
        guard let localFileStore = fileStore as? FileProtectedCredentialStore else { return }
        guard FileManager.default.fileExists(atPath: localFileStore.fileURL.path) else { return }
        guard let entries = try? localFileStore.loadAllEntries() else { return }

        var allMigrated = true
        for (key, value) in entries {
            do {
                if try keychainStore.loadData(forKey: key) == nil {
                    try keychainStore.saveData(value, forKey: key)
                }
            } catch {
                allMigrated = false
            }
        }
        if allMigrated {
            try? localFileStore.removeStorageFile()
        }
    }

    public func saveData(_ data: Data, forKey key: String) throws {
        try underlying.saveData(data, forKey: key)
    }

    public func loadData(forKey key: String) throws -> Data? {
        try underlying.loadData(forKey: key)
    }

    public func deleteData(forKey key: String) throws {
        try underlying.deleteData(forKey: key)
    }
}
