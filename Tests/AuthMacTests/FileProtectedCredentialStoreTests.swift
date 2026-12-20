import Darwin
import Foundation
import Testing
import TubeGuideAuth
import TubeGuideDomain
import TubeGuideTestSupport

@Suite("FileProtectedCredentialStore & AdaptiveCredentialStore")
struct FileProtectedCredentialStoreTests {
    @Test("FileProtectedCredentialStore persists, updates, deletes credentials with strict 0600 permissions")
    func fileProtectedCredentialStoreRoundTripAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-cred-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("auth-credentials.json", isDirectory: false)
        let store = FileProtectedCredentialStore(fileURL: fileURL)

        #expect(try store.loadData(forKey: "missing") == nil)

        let payload1 = Data("secret-token-v1".utf8)
        try store.saveData(payload1, forKey: "google_oauth_tokens")
        #expect(try store.loadData(forKey: "google_oauth_tokens") == payload1)

        // Verify strict owner-only 0600 POSIX permissions.
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o600)

        // Update existing key
        let payload2 = Data("secret-token-v2".utf8)
        try store.saveData(payload2, forKey: "google_oauth_tokens")
        #expect(try store.loadData(forKey: "google_oauth_tokens") == payload2)

        // Delete key
        try store.deleteData(forKey: "google_oauth_tokens")
        #expect(try store.loadData(forKey: "google_oauth_tokens") == nil)
    }

    @Test("FileProtectedCredentialStore tightens pre-existing 0755 directory to 0700, excludes file from backup, and leaves no temp files")
    func enforcesDirectoryPermissionsBackupExclusionAndAtomicCleanup() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-cred-perms-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Simulate SQLiteDatabaseStore creating ~/Library/Application Support/TubeGuide with 0755 first.
        #expect(Darwin.chmod(dir.path, mode_t(0o755)) == 0)

        let fileURL = dir.appendingPathComponent("auth-credentials.json", isDirectory: false)
        let store = FileProtectedCredentialStore(fileURL: fileURL)

        let secretPayload = Data("refresh-token-top-secret".utf8)
        try store.saveData(secretPayload, forKey: "google_oauth_tokens")

        // Parent directory must be tightened to 0700 and credential file must be 0600.
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let dirPerms = (dirAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(dirPerms == 0o700)

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let filePerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(filePerms == 0o600)

        // Credential file must be excluded from Time Machine / local backups.
        let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)

        // Overwrite and confirm backup exclusion + 0600 survive atomic replacement with no stray temp files.
        try store.saveData(Data("refresh-token-v2".utf8), forKey: "google_oauth_tokens")
        let updatedAttrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        #expect((updatedAttrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        let dirContents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(dirContents == ["auth-credentials.json"])
    }

    @Test("FileProtectedCredentialStore refuses symlink targets on read/write and throws DomainError on unwritable parent directory")
    func refusesSymlinksAndReportsPermissionErrors() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-cred-symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            _ = Darwin.chmod(dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: dir)
        }

        let decoyURL = dir.appendingPathComponent("decoy.json", isDirectory: false)
        try Data("{\"k\":\"dmFs\"}".utf8).write(to: decoyURL)

        let symlinkURL = dir.appendingPathComponent("auth-credentials.json", isDirectory: false)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: decoyURL)

        let symlinkStore = FileProtectedCredentialStore(fileURL: symlinkURL)
        #expect(throws: DomainError.self) {
            _ = try symlinkStore.loadData(forKey: "k")
        }
        #expect(throws: DomainError.self) {
            try symlinkStore.saveData(Data("secret".utf8), forKey: "k")
        }

        // Unwritable directory (cannot create nested directory or enforce chmod) must throw DomainError.persistenceError.
        let roDir = dir.appendingPathComponent("readonly-subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer { _ = Darwin.chmod(roDir.path, mode_t(0o700)) }
        #expect(Darwin.chmod(roDir.path, mode_t(0o500)) == 0)

        let nestedUnwritable = roDir
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("auth-credentials.json", isDirectory: false)
        let nestedStore = FileProtectedCredentialStore(fileURL: nestedUnwritable)
        #expect(throws: DomainError.self) {
            try nestedStore.saveData(Data("secret".utf8), forKey: "k")
        }

        // Parent directory not owned by current user must fail chmod(0700) with DomainError.
        let nonOwnedDirStore = FileProtectedCredentialStore(
            fileURL: URL(fileURLWithPath: "/usr/tubeguide-permission-check-\(UUID().uuidString).json", isDirectory: false)
        )
        #expect(throws: DomainError.self) {
            try nonOwnedDirStore.saveData(Data("secret".utf8), forKey: "k")
        }
    }

    @Test("AdaptiveCredentialStore uses Keychain when Developer-signed and local 0600 file when ad-hoc signed")
    func adaptiveCredentialStoreBackendSelection() throws {
        let mockKeychain = InMemoryCredentialStore()
        let mockFile = InMemoryCredentialStore()

        let adHocAdaptive = AdaptiveCredentialStore(
            keychainStore: mockKeychain,
            fileStore: mockFile,
            hasDeveloperSignature: false
        )
        #expect(adHocAdaptive.activeBackend == .localProtectedFile)
        try adHocAdaptive.saveData(Data("adhoc".utf8), forKey: "k1")
        #expect(try mockFile.loadData(forKey: "k1") == Data("adhoc".utf8))
        #expect(try mockKeychain.loadData(forKey: "k1") == nil)

        let devSignedAdaptive = AdaptiveCredentialStore(
            keychainStore: mockKeychain,
            fileStore: mockFile,
            hasDeveloperSignature: true
        )
        #expect(devSignedAdaptive.activeBackend == .keychain)
        try devSignedAdaptive.saveData(Data("devsigned".utf8), forKey: "k2")
        #expect(try mockKeychain.loadData(forKey: "k2") == Data("devsigned".utf8))
        #expect(try mockFile.loadData(forKey: "k2") == nil)
    }

    @Test("FileProtectedCredentialStore encrypts payloads with AES-GCM, recovers from corrupt JSON, and AdaptiveCredentialStore migrates file credentials to Keychain")
    func encryptionCorruptRecoveryAndKeychainMigration() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-cred-enc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("auth-credentials.json", isDirectory: false)
        let fileStore = FileProtectedCredentialStore(fileURL: fileURL)
        let secret = Data("ya29.super-secret-refresh-token-value".utf8)
        try fileStore.saveData(secret, forKey: "google_oauth_tokens")

        // Raw file on disk MUST NOT contain plaintext or raw base64 of the secret
        let rawOnDisk = try Data(contentsOf: fileURL)
        let rawString = String(decoding: rawOnDisk, as: UTF8.self)
        #expect(rawString.contains("tg-local-cred-aesgcm-v1"))
        #expect(!rawString.contains("super-secret-refresh-token"))
        #expect(!rawString.contains(secret.base64EncodedString()))
        #expect(try fileStore.loadData(forKey: "google_oauth_tokens") == secret)

        // Upgrading to a Developer-signed AdaptiveCredentialStore migrates credentials into Keychain and removes legacy file
        let mockKeychain = InMemoryCredentialStore()
        let upgraded = AdaptiveCredentialStore(
            keychainStore: mockKeychain,
            fileStore: fileStore,
            hasDeveloperSignature: true
        )
        #expect(upgraded.activeBackend == .keychain)
        #expect(try mockKeychain.loadData(forKey: "google_oauth_tokens") == secret)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        // Corrupt JSON recovery on both deleteData and saveData (never permanently bricks sign-out/sign-in)
        try Data("{truncated-corrupt-json".utf8).write(to: fileURL)
        #expect(Darwin.chmod(fileURL.path, mode_t(0o600)) == 0)
        try fileStore.deleteData(forKey: "google_oauth_tokens")
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))

        try Data("{corrupt-again".utf8).write(to: fileURL)
        #expect(Darwin.chmod(fileURL.path, mode_t(0o600)) == 0)
        let recoveredSecret = Data("fresh-after-corruption".utf8)
        try fileStore.saveData(recoveredSecret, forKey: "google_oauth_tokens")
        #expect(try fileStore.loadData(forKey: "google_oauth_tokens") == recoveredSecret)
    }
}
