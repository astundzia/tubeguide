import CryptoKit
import Foundation
import Testing
import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuidePersistence
import TubeGuideTestSupport

@Suite("ICloudDriveSyncTransport & AdaptiveCloudSyncTransport")
struct ICloudDriveSyncTransportTests {
    private func makeTempSyncDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tubeguide-icloud-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Multi-Mac iCloud Drive sync pushes from Mac A, summarizes backup, and restores cleanly onto fresh Mac B during initial setup")
    func multiMacSyncAndInitialSetupRestore() async throws {
        let sharedICloudDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedICloudDir) }

        // --- Mac A (existing setup) ---
        let storeA = try SQLiteDatabaseStore(inMemory: true)
        let clockA = FixedClock(nowUnix: 1_765_950_000)
        let transportA = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedICloudDir,
            deviceId: "mac-studio-a"
        )
        let syncA = CloudSyncService(store: storeA, transport: transportA, clock: clockA)

        let customTheme = TestFixtures.theme(
            id: "theme-ai-custom",
            channelNumber: 5,
            name: "AI & Systems",
            colorHex: "#00CEC9"
        )
        try await storeA.upsertTheme(customTheme)
        try await storeA.upsertChannel(TestFixtures.channel(id: "UC_BLOCKED", title: "Clickbait TV", isSubscribed: false, isBlocked: true))
        try await storeA.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: "vid_hist_01",
                watchedAt: 1_765_949_000,
                progressSec: 600,
                percentWatched: 100,
                source: .ytHistorySync
            )
        )
        var settingsA = CurationSettings()
        settingsA.viewPriority = .high
        settingsA.preferSubscribedRatio = 0.85
        try await storeA.saveCurationSettings(settingsA, updatedAt: 1_765_949_500)

        let pushStatus = try await syncA.syncNow()
        #expect(pushStatus.accountAvailable == true)
        #expect(pushStatus.lastSyncedAt == 1_765_950_000)
        #expect(pushStatus.pendingChangesCount == 0)

        try await transportA.saveOAuthClientConfiguration(
            CloudSyncedOAuthClient(
                clientId: "123456789012-test.apps.googleusercontent.com",
                clientSecret: "GOCSPX-test-secret",
                updatedAt: 1_765_950_000
            )
        )

        // --- Mac B (brand-new install with pre-seeded starter theme) ---
        let storeB = try SQLiteDatabaseStore(inMemory: true)
        let clockB = FixedClock(nowUnix: 1_765_960_000) // Later wall clock than Mac A!
        let transportB = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedICloudDir,
            deviceId: "macbook-pro-b"
        )
        let syncB = CloudSyncService(store: storeB, transport: transportB, clock: clockB)

        // Seed an untouched local starter theme on Mac B to ensure restoreFromRemote replaces it cleanly.
        try await storeB.upsertTheme(
            TestFixtures.theme(id: "starter-tech-hardware", channelNumber: 4, name: "Tech & Hardware")
        )

        let backupSummary = try #require(await transportB.inspectBackupSummary())
        #expect(backupSummary.themeCount == 1)
        #expect(backupSummary.watchHistoryCount == 1)
        #expect(backupSummary.blockedChannelCount == 1)
        #expect(backupSummary.hasSettings == true)
        #expect(backupSummary.hasOAuthClientConfig == true)
        #expect(backupSummary.compactDescription.contains("1 theme"))
        #expect(backupSummary.compactDescription.contains("1 watched video"))

        let restoreStatus = try await syncB.restoreFromRemote()
        #expect(restoreStatus.accountAvailable == true)
        #expect(restoreStatus.lastError == nil)

        let restoredThemes = try await storeB.fetchAllThemes()
        #expect(restoredThemes.map(\.themeId) == ["theme-ai-custom"])
        #expect(restoredThemes.first?.name == "AI & Systems")

        let restoredSettings = try await storeB.fetchCurationSettings()
        #expect(restoredSettings.viewPriority == .high)
        #expect(restoredSettings.preferSubscribedRatio == 0.85)

        let restoredBlocked = try await storeB.fetchBlockedChannels()
        #expect(restoredBlocked.map(\.channelId) == ["UC_BLOCKED"])

        let restoredHistory = try await storeB.fetchWatchHistory(videoId: "vid_hist_01")
        #expect(restoredHistory?.percentWatched == 100)

        let restoredOAuth = try #require(await transportB.loadOAuthClientConfiguration())
        #expect(restoredOAuth.clientId == "123456789012-test.apps.googleusercontent.com")
        #expect(restoredOAuth.clientSecret == "GOCSPX-test-secret")

        // --- Incremental round-trip: Mac B watches a new video and syncs back to Mac A ---
        clockB.advance(by: 100)
        try await storeB.upsertWatchHistory(
            WatchHistoryEntry(
                videoId: "vid_hist_02",
                watchedAt: clockB.nowUnix,
                progressSec: 300,
                percentWatched: 50,
                source: .local
            )
        )
        _ = try await syncB.syncNow()

        clockA.set(nowUnix: clockB.nowUnix + 10)
        _ = try await syncA.syncNow()
        let syncedBack = try #require(await storeA.fetchWatchHistory(videoId: "vid_hist_02"))
        #expect(syncedBack.percentWatched == 50)
    }

    @Test("AdaptiveCloudSyncTransport prefers CloudKit when available and falls back to iCloud Drive when CloudKit is unavailable")
    func adaptiveTransportBackendSelection() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let cloudKitStub = InMemoryCloudSyncTransport(accountAvailable: false)
        let driveTransport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "adaptive-test-device"
        )
        let adaptive = AdaptiveCloudSyncTransport(
            cloudKitTransport: cloudKitStub,
            iCloudDriveTransport: driveTransport
        )

        // CloudKit unavailable -> automatically selects iCloud Drive
        #expect(await adaptive.activeBackend() == .iCloudDrive)
        #expect(await adaptive.checkAccountAvailability() == true)
        #expect(await adaptive.activeBackendDisplayName() == ICloudDriveSyncTransport.backendDisplayName)

        let env = CloudSyncRecordEnvelope.watchLedger(
            WatchHistoryEntry(videoId: "v_drive_01", watchedAt: 1_765_950_000, progressSec: 120, percentWatched: 80, source: .local),
            updatedAt: 1_765_950_000
        )
        try await adaptive.pushRecords([env])
        let (pulled, _) = try await adaptive.pullRecords(sinceToken: nil)
        #expect(pulled.count == 1)
        #expect(pulled.first?.recordName == env.recordName)

        // When CloudKit becomes available -> automatically selects CloudKit
        await cloudKitStub.setAccountAvailable(true)
        #expect(await adaptive.activeBackend() == .cloudKit)
        #expect(await adaptive.activeBackendDisplayName() == "iCloud CloudKit (Private DB)")
    }

    @Test("Evicted .icloud placeholder prevents wiping own ledger or resetting revision to 1 on pushRecords and saveGuideSnapshot")
    func evictedICloudPlaceholderProtection() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let deviceId = "mac-evicted-test"
        let devicesDir = sharedDir.appendingPathComponent("devices", isDirectory: true)
        let snapshotsDir = sharedDir.appendingPathComponent("guide-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshotsDir, withIntermediateDirectories: true)

        // Simulate macOS Optimize Mac Storage evicting own ledger and own Guide Snapshot to `.icloud` placeholders.
        let ledgerPlaceholder = devicesDir.appendingPathComponent(".\(deviceId).json.icloud")
        let snapshotPlaceholder = snapshotsDir.appendingPathComponent(".\(deviceId).json.icloud")
        try Data("bplist-evicted-placeholder".utf8).write(to: ledgerPlaceholder)
        try Data("bplist-evicted-placeholder".utf8).write(to: snapshotPlaceholder)

        let transport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: deviceId
        )

        let env = CloudSyncRecordEnvelope.theme(
            TestFixtures.theme(id: "t-evict", channelNumber: 3, name: "Evicted Test"),
            updatedAt: 1_766_100_000
        )

        do {
            try await transport.pushRecords([env])
            Issue.record("Expected pushRecords to throw retryable DomainError.syncError when .icloud placeholder exists.")
        } catch let error as DomainError {
            if case .syncError(let msg) = error {
                #expect(msg.lowercased().contains("downloading"))
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        }

        // Must NOT have created a revision-1 ledger file overwriting the evicted file!
        let ownLedgerURL = devicesDir.appendingPathComponent("\(deviceId).json")
        #expect(!FileManager.default.fileExists(atPath: ownLedgerURL.path))
        #expect(FileManager.default.fileExists(atPath: ledgerPlaceholder.path))

        // Same protection for saveGuideSnapshot.
        let snap = CloudGuideSnapshot(
            deviceId: deviceId,
            revision: 1,
            generatedAt: 1_766_100_000,
            horizonEnd: 1_766_103_600,
            activeThemeIds: ["t-evict"],
            channels: [],
            videos: [],
            slots: [EPGSlot(themeId: "t-evict", videoId: "v1", startTime: 1_766_100_000, endTime: 1_766_103_600, curationScore: 80)]
        )
        do {
            try await transport.saveGuideSnapshot(snap)
            Issue.record("Expected saveGuideSnapshot to throw retryable DomainError.syncError when .icloud placeholder exists.")
        } catch let error as DomainError {
            if case .syncError(let msg) = error {
                #expect(msg.lowercased().contains("downloading"))
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        }

        let ownSnapshotURL = snapshotsDir.appendingPathComponent("\(deviceId).json")
        #expect(!FileManager.default.fileExists(atPath: ownSnapshotURL.path))
        #expect(FileManager.default.fileExists(atPath: snapshotPlaceholder.path))
    }

    @Test("Corrupt own ledger and Guide Snapshot preserve .corrupt backup and throw without overwriting with revision 1")
    func corruptOwnLedgerAndSnapshotNonWipe() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let deviceId = "mac-corrupt-test"
        let devicesDir = sharedDir.appendingPathComponent("devices", isDirectory: true)
        let snapshotsDir = sharedDir.appendingPathComponent("guide-snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: snapshotsDir, withIntermediateDirectories: true)

        let corruptBytes = Data("{truncated-corrupt-json".utf8)
        let ownLedgerURL = devicesDir.appendingPathComponent("\(deviceId).json")
        let ownSnapshotURL = snapshotsDir.appendingPathComponent("\(deviceId).json")
        try corruptBytes.write(to: ownLedgerURL)
        try corruptBytes.write(to: ownSnapshotURL)

        let transport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: deviceId
        )

        let env = CloudSyncRecordEnvelope.theme(
            TestFixtures.theme(id: "t-corrupt", channelNumber: 4, name: "Should Not Wipe"),
            updatedAt: 1_766_110_000
        )

        do {
            try await transport.pushRecords([env])
            Issue.record("Expected pushRecords to throw DomainError.syncError on corrupt own ledger.")
        } catch let error as DomainError {
            if case .syncError = error {
                // Expected.
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        }

        // Original corrupt file must NOT be overwritten with revision 1, and a `.corrupt-<ts>` backup must exist.
        #expect(try Data(contentsOf: ownLedgerURL) == corruptBytes)
        let deviceFiles = try FileManager.default.contentsOfDirectory(atPath: devicesDir.path)
        #expect(deviceFiles.contains { $0.hasPrefix("\(deviceId).json.corrupt-") })

        // Same protection for saveGuideSnapshot.
        let snap = CloudGuideSnapshot(
            deviceId: deviceId,
            revision: 1,
            generatedAt: 1_766_110_000,
            horizonEnd: 1_766_113_600,
            activeThemeIds: ["t-corrupt"],
            channels: [],
            videos: [],
            slots: [EPGSlot(themeId: "t-corrupt", videoId: "v1", startTime: 1_766_110_000, endTime: 1_766_113_600, curationScore: 80)]
        )
        do {
            try await transport.saveGuideSnapshot(snap)
            Issue.record("Expected saveGuideSnapshot to throw DomainError.syncError on corrupt own snapshot.")
        } catch let error as DomainError {
            if case .syncError = error {
                // Expected.
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        }

        #expect(try Data(contentsOf: ownSnapshotURL) == corruptBytes)
        let snapshotFiles = try FileManager.default.contentsOfDirectory(atPath: snapshotsDir.path)
        #expect(snapshotFiles.contains { $0.hasPrefix("\(deviceId).json.corrupt-") })
    }

    @Test("resolveStableDeviceID binds to hardware UUID so Migration Assistant clones mint distinct deviceIds")
    func hardwareUUIDDeviceIDSeparation() throws {
        let suiteName = "com.astundzia.tubeguide.tests.deviceid.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let hwMac1 = "11111111-AAAA-BBBB-CCCC-111111111111"
        let hwMac2 = "22222222-DDDD-EEEE-FFFF-222222222222"

        let idMac1First = ICloudDriveSyncTransport.resolveStableDeviceID(
            defaults: defaults,
            hardwareUUIDProvider: { hwMac1 },
            hostNameProvider: { "Test-MacBook-Pro.local" }
        )
        let idMac1Second = ICloudDriveSyncTransport.resolveStableDeviceID(
            defaults: defaults,
            hardwareUUIDProvider: { hwMac1 },
            hostNameProvider: { "Test-MacBook-Pro.local" }
        )
        #expect(!idMac1First.isEmpty)
        #expect(idMac1First == idMac1Second)

        // Simulate Migration Assistant copying UserDefaults verbatim onto a second Mac with a different hardware UUID.
        let idMac2First = ICloudDriveSyncTransport.resolveStableDeviceID(
            defaults: defaults,
            hardwareUUIDProvider: { hwMac2 },
            hostNameProvider: { "Test-MacBook-Pro.local" }
        )
        let idMac2Second = ICloudDriveSyncTransport.resolveStableDeviceID(
            defaults: defaults,
            hardwareUUIDProvider: { hwMac2 },
            hostNameProvider: { "Test-MacBook-Pro.local" }
        )
        #expect(!idMac2First.isEmpty)
        #expect(idMac2First == idMac2Second)
        #expect(idMac2First != idMac1First)
    }

    @Test("saveOAuthClientConfiguration enforces 0600 owner-only POSIX permissions on oauth-client-v1.json")
    func oauthClientConfigEnforces0600Permissions() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let transport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-perms"
        )
        try await transport.saveOAuthClientConfiguration(
            CloudSyncedOAuthClient(
                clientId: "123456789-desktop.apps.googleusercontent.com",
                clientSecret: "GOCSPX-installed-app-secret",
                updatedAt: 1_766_120_000
            )
        )

        let oauthFileURL = sharedDir.appendingPathComponent("oauth-client-v1.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: oauthFileURL.path)
        let permissions = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((permissions & 0o777) == 0o600)
    }

    @Test("Peer ledger with unknown future record types or v2 schemaVersion still delivers all valid v1 records")
    func resilientPeerLedgerDecodingSkipsUnknownRecords() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let devicesDir = sharedDir.appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesDir, withIntermediateDirectories: true)

        let validTheme = TestFixtures.theme(id: "theme-valid-v1", channelNumber: 2, name: "Valid V1 Theme")
        let validEnvelope = CloudSyncRecordEnvelope.theme(validTheme, updatedAt: 1_766_130_000)
        let validEnvelopeJSON = try #require(String(data: try JSONEncoder().encode(validEnvelope), encoding: .utf8))
        let validPayloadJSON = try #require(String(data: try JSONEncoder().encode(validEnvelope.payload), encoding: .utf8))

        // Peer ledger containing 1 valid v1 record, 1 unknown future payload case, and 1 v2 schema record.
        let peerLedgerJSON = """
        {
          "schemaVersion": 1,
          "deviceId": "mac-future-peer",
          "revision": 4,
          "updatedAt": 1766130005,
          "envelopesByRecordName": {
            "\(validEnvelope.recordName)": \(validEnvelopeJSON),
            "futureWidget:abc": {
              "payload": { "futureWidget": { "id": "abc", "enabled": true } },
              "updatedAt": 1766130002,
              "isDeleted": false,
              "schemaVersion": 2
            },
            "theme:v2-only": {
              "payload": \(validPayloadJSON),
              "updatedAt": 1766130003,
              "isDeleted": false,
              "schemaVersion": 2
            }
          }
        }
        """
        let peerURL = devicesDir.appendingPathComponent("mac-future-peer.json")
        try Data(peerLedgerJSON.utf8).write(to: peerURL)

        let localTransport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-v1-local"
        )
        let (pulled, _) = try await localTransport.pullRecords(sinceToken: nil)
        #expect(pulled.count == 1)
        #expect(pulled.first == validEnvelope)
    }

    @Test("AdaptiveCloudSyncTransport namespaces change tokens per backend so switching backends never corrupts tokens")
    func adaptiveTransportNamespacedChangeTokensAcrossBackendSwitch() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let cloudKitStub = InMemoryCloudSyncTransport(accountAvailable: false)
        let driveTransport = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "adaptive-token-device"
        )
        let adaptive = AdaptiveCloudSyncTransport(
            cloudKitTransport: cloudKitStub,
            iCloudDriveTransport: driveTransport
        )

        // 1. Push and pull on iCloud Drive -> receives namespaced Drive token.
        let driveEnv = CloudSyncRecordEnvelope.watchLedger(
            WatchHistoryEntry(videoId: "v_drive_tok", watchedAt: 1_766_140_000, progressSec: 120, percentWatched: 80, source: .local),
            updatedAt: 1_766_140_000
        )
        try await adaptive.pushRecords([driveEnv])
        let (drivePulled1, tokenAfterDrive) = try await adaptive.pullRecords(sinceToken: nil)
        #expect(drivePulled1.map(\.recordName) == [driveEnv.recordName])
        #expect(tokenAfterDrive != nil)

        // 2. Switch to CloudKit and pass the Drive-originated token -> must NOT throw invalid-token error!
        let ckEnv = CloudSyncRecordEnvelope.watchLedger(
            WatchHistoryEntry(videoId: "v_ck_tok", watchedAt: 1_766_140_100, progressSec: 200, percentWatched: 90, source: .local),
            updatedAt: 1_766_140_100
        )
        await cloudKitStub.setAccountAvailable(true)
        await cloudKitStub.seedRecords([ckEnv])

        let (ckPulled, tokenAfterCK) = try await adaptive.pullRecords(sinceToken: tokenAfterDrive)
        #expect(ckPulled.map(\.recordName) == [ckEnv.recordName])
        #expect(tokenAfterCK != nil)

        // 3. Switch back to iCloud Drive passing tokenAfterCK -> Drive cursor was preserved, so 0 duplicate records!
        await cloudKitStub.setAccountAvailable(false)
        let (drivePulled2, _) = try await adaptive.pullRecords(sinceToken: tokenAfterCK)
        #expect(drivePulled2.isEmpty)
    }

    @Test("Per-device 0600 auth session sync merges freshest OAuth tokens and YouTube cookies, rejects third-party domains, and deletes cleanly")
    func authSessionSyncPermissionsMergeAndDeletion() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let now = 1_766_200_000
        let nowDate = Date(timeIntervalSince1970: TimeInterval(now))
        let sharedKey = SymmetricKey(size: .bits256)
        let mac1 = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-studio",
            authSessionKeyProvider: { sharedKey }
        )
        let mac2 = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-mini-tv",
            authSessionKeyProvider: { sharedKey }
        )

        let oauthTokens = OAuthTokenSet(
            accessToken: "ya29.mac1-token",
            refreshToken: "1//mac1-refresh",
            expiresAt: now + 3600,
            accountEmail: "user@example.com"
        )
        let cookies: [SyncedHTTPCookie] = [
            SyncedHTTPCookie(name: "SID", value: "sid_val", domain: ".youtube.com", path: "/", expiresAt: Double(now + 86_400), isSecure: true, isHTTPOnly: false),
            SyncedHTTPCookie(name: "SAPISID", value: "sapisid_val", domain: ".youtube.com", path: "/", expiresAt: Double(now + 86_400), isSecure: true, isHTTPOnly: false),
            SyncedHTTPCookie(name: "LOGIN_INFO", value: "login_val", domain: ".youtube.com", path: "/", expiresAt: Double(now + 86_400), isSecure: true, isHTTPOnly: true),
            SyncedHTTPCookie(name: "EXPIRED", value: "old", domain: ".youtube.com", path: "/", expiresAt: Double(now - 60), isSecure: true),
            SyncedHTTPCookie(name: "TRACKER", value: "evil", domain: ".evil-tracker.example", path: "/", expiresAt: Double(now + 86_400), isSecure: true)
        ]

        try await mac1.saveAuthSession(oauthTokens: oauthTokens, mediaCookies: cookies, updatedAt: now)

        // Verify strict 0600 POSIX permissions on the per-device session file
        let sessionURL = sharedDir
            .appendingPathComponent("auth-sessions", isDirectory: true)
            .appendingPathComponent("mac-studio.json")
        let attrs = try FileManager.default.attributesOfItem(atPath: sessionURL.path)
        let perms = try #require((attrs[.posixPermissions] as? NSNumber)?.intValue)
        #expect((perms & 0o777) == 0o600)

        // Mac 2 inspects backup summary & loads merged session
        let summary = try #require(await mac2.inspectBackupSummary(now: nowDate))
        #expect(summary.hasSyncedAuthSession == true)
        #expect(summary.syncedMediaCookieCount == 3)
        #expect(summary.compactDescription.contains("Google & YouTube Sign-In"))

        let restored = try #require(await mac2.loadLatestAuthSession(now: nowDate))
        #expect(restored.oauthTokens == oauthTokens)
        #expect(Set(restored.mediaCookies.map(\.name)) == ["SID", "SAPISID", "LOGIN_INFO"])

        // Clear Cloud Sessions deletes all synced auth session files
        try await mac2.deleteAllAuthSessions()
        #expect(await mac1.loadLatestAuthSession(now: nowDate) == nil)
    }

    @Test("ICloudDriveSyncTransport encrypts auth sessions, scopes cookies to .youtube.com, removes .icloud stubs, enforces OAuth LWW, and rejects evicted ledgers")
    func iCloudDrivePhase4SecurityAndEvictionHardening() async throws {
        let sharedDir = try makeTempSyncDirectory()
        defer { try? FileManager.default.removeItem(at: sharedDir) }

        let now = 1_766_300_000
        let nowDate = Date(timeIntervalSince1970: TimeInterval(now))
        let sharedKey = SymmetricKey(size: .bits256)
        let wrongKey = SymmetricKey(size: .bits256)
        let mac1 = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-a",
            authSessionKeyProvider: { sharedKey }
        )
        let mac2 = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-b",
            authSessionKeyProvider: { sharedKey }
        )
        let macWrongKey = ICloudDriveSyncTransport(
            customSyncDirectoryURL: sharedDir,
            deviceId: "mac-wrong",
            authSessionKeyProvider: { wrongKey }
        )

        // 1. Auth session is encrypted on disk (no plaintext tokens or cookies) and excludes `.google.com` cookies
        let oauth = OAuthTokenSet(accessToken: "ya29.plaintext-must-not-appear", refreshToken: "1//secret-refresh-never-plain", expiresAt: now + 3600)
        let cookies = [
            SyncedHTTPCookie(name: "LOGIN_INFO", value: "yt-secret-cookie", domain: ".youtube.com", expiresAt: Double(now + 3600)),
            SyncedHTTPCookie(name: "SID", value: "google-cookie-blocked", domain: ".google.com", expiresAt: Double(now + 3600))
        ]
        try await mac1.saveAuthSession(oauthTokens: oauth, mediaCookies: cookies, updatedAt: now)

        let sessionURL = sharedDir
            .appendingPathComponent("auth-sessions", isDirectory: true)
            .appendingPathComponent("mac-a.json")
        let rawText = String(decoding: try Data(contentsOf: sessionURL), as: UTF8.self)
        #expect(rawText.contains("tg-auth-aesgcm-v2"))
        #expect(!rawText.contains("plaintext-must-not-appear"))
        #expect(!rawText.contains("secret-refresh-never-plain"))
        #expect(!rawText.contains("yt-secret-cookie"))

        // Peer with wrong Keychain key cannot decrypt the auth session (no hardcoded key seed fallback)
        #expect(await macWrongKey.loadLatestAuthSession(now: nowDate) == nil)

        let restored = try #require(await mac2.loadLatestAuthSession(now: nowDate))
        #expect(restored.oauthTokens == oauth)
        #expect(restored.mediaCookies.map(\.name) == ["LOGIN_INFO"])

        // 2. deleteAllAuthSessions also deletes evicted `.icloud` placeholders
        let evictedSession = sharedDir
            .appendingPathComponent("auth-sessions", isDirectory: true)
            .appendingPathComponent(".mac-c.json.icloud")
        try Data("stub".utf8).write(to: evictedSession)
        try await mac2.deleteAllAuthSessions()
        #expect(!FileManager.default.fileExists(atPath: evictedSession.path))

        // 3. OAuth client config enforces updatedAt LWW & deletes `.icloud` placeholder
        try await mac1.saveOAuthClientConfiguration(CloudSyncedOAuthClient(clientId: "newer-id", clientSecret: "s2", updatedAt: now + 100))
        try await mac2.saveOAuthClientConfiguration(CloudSyncedOAuthClient(clientId: "stale-id", clientSecret: "s1", updatedAt: now))
        #expect(await mac1.loadOAuthClientConfiguration()?.clientId == "newer-id")

        let oauthPlaceholder = sharedDir.appendingPathComponent(".oauth-client-v1.json.icloud")
        try Data("stub".utf8).write(to: oauthPlaceholder)
        try await mac1.deleteOAuthClientConfiguration()
        #expect(!FileManager.default.fileExists(atPath: oauthPlaceholder.path))

        // 4. Evicted peer ledger `.icloud` causes pullRecords to throw retryable DomainError.syncError instead of silent partial pull
        let devicesDir = sharedDir.appendingPathComponent("devices", isDirectory: true)
        try FileManager.default.createDirectory(at: devicesDir, withIntermediateDirectories: true)
        try Data("evicted-peer".utf8).write(to: devicesDir.appendingPathComponent(".peer-mac.json.icloud"))
        await #expect(throws: DomainError.self) {
            _ = try await mac2.pullRecords(sinceToken: nil)
        }
    }
}
