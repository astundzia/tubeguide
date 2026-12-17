import Darwin
import Foundation
import Security
import TubeGuideDomain

/// Owner-only (`0600`) local file credential store in `~/Library/Application Support/TubeGuide`
/// used automatically for ad-hoc / locally built macOS apps so rebuilds never trigger repeated
/// legacy login-Keychain password prompts due to changing ad-hoc `CDHash` values.
public final class FileProtectedCredentialStore: CredentialStoring, @unchecked Sendable {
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
    private let lock = NSLock()

    public init(fileURL: URL = FileProtectedCredentialStore.defaultStorageURL()) {
        self.fileURL = fileURL
    }

    public func saveData(_ data: Data, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var map = try loadMapLocked()
        map[key] = data.base64EncodedString()
        try saveMapLocked(map)
    }

    public func loadData(forKey key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }

        let map = try loadMapLocked()
        guard let encoded = map[key] else { return nil }
        guard let decoded = Data(base64Encoded: encoded) else {
            throw DomainError.decodingError("Stored credential for key '\(key)' is not valid base64.")
        }
        return decoded
    }

    public func deleteData(forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }

        var map = try loadMapLocked()
        guard map.removeValue(forKey: key) != nil else { return }
        try saveMapLocked(map)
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

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = Darwin.read(fd, &buffer, buffer.count)
            if bytesRead > 0 {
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
        do {
            return try JSONDecoder().decode([String: String].self, from: data)
        } catch {
            throw DomainError.decodingError("Failed to decode local credentials file: \(error.localizedDescription)")
        }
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
            data = try encoder.encode(map)
        } catch {
            throw DomainError.persistenceError(
                "Failed to encode local credentials file: \(error.localizedDescription)"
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
        } else {
            self.activeBackend = .localProtectedFile
            self.underlying = fileStore
        }
        #endif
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
