import CloudKit
import Foundation
import Testing
@testable import TubeGuideCloudSync
import TubeGuideDomain
import TubeGuideTestSupport

@Suite("CloudKitRecordMapper & CloudKitSyncTransport")
struct CloudKitRecordMapperTests {
    private let mapper = CloudKitRecordMapper()

    @Test("Uses canonical container identifier and custom private sync zone")
    func containerAndZoneConfiguration() {
        #expect(mapper.containerIdentifier == ConfigConstants.cloudKitContainerId)
        #expect(mapper.containerIdentifier == "iCloud.com.astundzia.tubeguide")
        #expect(mapper.zoneName == "TubeGuideSyncZone")
        #expect(mapper.zoneID.zoneName == "TubeGuideSyncZone")
        #expect(mapper.zoneID.ownerName == CKCurrentUserDefaultName)

        let zone = mapper.makeRecordZone()
        #expect(zone.zoneID == mapper.zoneID)
    }

    @Test("Produces deterministic, collision-free recordName and recordType across devices")
    func deterministicRecordNaming() {
        let themeA = TestFixtures.theme(id: "theme-sci", channelNumber: 4, name: "Science & Space")
        let themeB = TestFixtures.theme(id: "theme-sci", channelNumber: 9, name: "Renamed Science")

        let envA = CloudSyncRecordEnvelope.theme(themeA, updatedAt: 1_000)
        let envB = CloudSyncRecordEnvelope.theme(themeB, updatedAt: 2_000)
        #expect(envA.recordName == envB.recordName)
        #expect(envA.recordName == "theme:theme-sci")
        #expect(envA.recordType == CloudSyncRecordType.theme.rawValue)

        // Composite keys with delimiter characters cannot collide.
        let tc1 = CloudSyncRecordEnvelope.themeChannel(
            ThemeChannel(themeId: "a:b", channelId: "c"),
            updatedAt: 1_000
        )
        let tc2 = CloudSyncRecordEnvelope.themeChannel(
            ThemeChannel(themeId: "a", channelId: "b:c"),
            updatedAt: 1_000
        )
        #expect(tc1.recordName != tc2.recordName)
        #expect(tc1.recordType == CloudSyncRecordType.themeChannel.rawValue)

        // Settings singleton always resolves to the same recordName.
        let s1 = CloudSyncRecordEnvelope.settings(CurationSettings(viewPriority: .low), updatedAt: 10)
        let s2 = CloudSyncRecordEnvelope.settings(CurationSettings(viewPriority: .maximum), updatedAt: 20)
        #expect(s1.recordName == s2.recordName)
        #expect(s1.recordName == "settings:curation_settings")
        #expect(s1.recordType == CloudSyncRecordType.settings.rawValue)
    }

    @Test("Losslessly round-trips all 6 durable record types through real CKRecord")
    func losslessCKRecordRoundTripAllRecordTypes() throws {
        let theme = Theme(
            themeId: "theme-retro-01",
            channelNumber: 7,
            name: "Retro Computing & Hardware",
            colorHex: "#F59E0B",
            iconName: "desktopcomputer",
            isActive: true,
            minDurationSec: 300,
            maxDurationSec: 5400,
            allowShorts: false,
            discoveryQueries: ["retro computing documentary", "vintage silicon teardown"],
            sortOrder: 3
        )
        let themeChannel = ThemeChannel(themeId: theme.themeId, channelId: "UC_RETRO_001")
        let exclusion = ThemeExcludedChannel(
            themeId: theme.themeId,
            channelId: "UC_NOISY_999",
            excludedAt: 1_765_900_123
        )
        let settings = CurationSettings(
            doNotReplayWatched: true,
            watchedThresholdPct: 20,
            viewPriority: .maximum,
            preferSubscribedRatio: 0.65,
            dynamicCreatorVariety: false,
            recencyWindow: .pastMonth,
            defaultQuality: .hd2160,
            audioNormalizationMode: .lateNightBoost,
            perThemeAudioOverrides: [theme.themeId: .off],
            launchFullScreenOnSelect: true,
            continuousPlay: true,
            channelTuningMode: .startFromBeginning,
            sponsorBlockEnabled: true,
            sponsorBlockCategoryRules: [
                .sponsor: .autoSkip,
                .selfpromo: .promptToSkip,
                .intro: .seekbarOnly,
                .outro: .off
            ],
            rssPollIntervalSec: 3600,
            epgZoomPointsPerMinute: 10.5,
            launchAtLogin: true,
            cloudKitSyncEnabled: true
        )
        let watchEntry = WatchHistoryEntry(
            videoId: "dQw4w9WgXcQ",
            watchedAt: 1_765_900_555,
            progressSec: 185,
            percentWatched: 87,
            allowReplay: true,
            source: .tvos
        )

        let envelopes: [CloudSyncRecordEnvelope] = [
            .theme(theme, updatedAt: 1_765_900_001),
            .themeChannel(themeChannel, updatedAt: 1_765_900_002),
            .blockedChannel(
                channelId: "UC_BLOCKED_42",
                title: "Clickbait Central",
                isBlocked: true,
                updatedAt: 1_765_900_003
            ),
            .themeExclusion(exclusion, updatedAt: 1_765_900_004),
            .settings(settings, updatedAt: 1_765_900_005),
            .watchLedger(watchEntry, updatedAt: 1_765_900_006)
        ]

        for envelope in envelopes {
            // Verify envelope itself is directly Codable round-trippable.
            let encodedEnvelope = try JSONEncoder().encode(envelope)
            let decodedEnvelope = try JSONDecoder().decode(CloudSyncRecordEnvelope.self, from: encodedEnvelope)
            #expect(decodedEnvelope == envelope)

            let ckRecord = try mapper.makeCKRecord(from: envelope)
            #expect(ckRecord.recordType == envelope.recordType)
            #expect(ckRecord.recordID.recordName == envelope.recordName)
            #expect(ckRecord.recordID.zoneID == mapper.zoneID)
            #expect((ckRecord[CloudKitRecordMapper.FieldKey.updatedAt] as? Int64) == Int64(envelope.updatedAt))
            #expect((ckRecord[CloudKitRecordMapper.FieldKey.isDeleted] as? Int64) == 0)
            #expect((ckRecord[CloudKitRecordMapper.FieldKey.schemaVersion] as? Int64) == Int64(CloudSyncRecordEnvelope.currentSchemaVersion))

            let decoded = try mapper.decodeEnvelope(from: ckRecord)
            #expect(decoded == envelope)
        }
    }

    @Test("Losslessly round-trips tombstone records for all 6 durable record types")
    func losslessTombstoneRoundTrip() throws {
        let theme = TestFixtures.theme(id: "theme-del", channelNumber: 12, name: "Temporary Theme")
        let watchEntry = WatchHistoryEntry(
            videoId: "vid_tombstone",
            watchedAt: 1_765_901_000,
            progressSec: 600,
            percentWatched: 100,
            allowReplay: false,
            source: .local
        )
        let tombstones: [CloudSyncRecordEnvelope] = [
            .theme(theme, updatedAt: 1_765_902_001, isDeleted: true),
            .themeChannel(ThemeChannel(themeId: theme.themeId, channelId: "UC_1"), updatedAt: 1_765_902_002, isDeleted: true),
            .blockedChannel(channelId: "UC_2", title: "Restored Creator", isBlocked: false, updatedAt: 1_765_902_003, isDeleted: true),
            .themeExclusion(ThemeExcludedChannel(themeId: theme.themeId, channelId: "UC_3", excludedAt: 1_765_900_000), updatedAt: 1_765_902_004, isDeleted: true),
            .settings(CurationSettings(), updatedAt: 1_765_902_005, isDeleted: true),
            .watchLedger(watchEntry, updatedAt: 1_765_902_006, isDeleted: true)
        ]

        for tombstone in tombstones {
            let ckRecord = try mapper.makeCKRecord(from: tombstone)
            #expect((ckRecord[CloudKitRecordMapper.FieldKey.isDeleted] as? Int64) == 1)

            let decoded = try mapper.decodeEnvelope(from: ckRecord)
            #expect(decoded == tombstone)
            #expect(decoded.isDeleted == true)
        }
    }

    @Test("Populates existing CKRecord in-place while rejecting mismatched recordType")
    func populateExistingCKRecord() throws {
        let initialTheme = TestFixtures.theme(id: "theme-edit", channelNumber: 5, name: "Before")
        let updatedTheme = TestFixtures.theme(id: "theme-edit", channelNumber: 5, name: "After")

        let initialEnvelope = CloudSyncRecordEnvelope.theme(initialTheme, updatedAt: 100)
        let updatedEnvelope = CloudSyncRecordEnvelope.theme(updatedTheme, updatedAt: 200)

        let record = try mapper.makeCKRecord(from: initialEnvelope)
        try mapper.populate(record, from: updatedEnvelope)

        let decoded = try mapper.decodeEnvelope(from: record)
        #expect(decoded == updatedEnvelope)

        let wrongEnvelope = CloudSyncRecordEnvelope.settings(CurationSettings(), updatedAt: 300)
        #expect(throws: DomainError.self) {
            try mapper.populate(record, from: wrongEnvelope)
        }
    }

    @Test("Rejects corrupted or mismatched CKRecord fields during decode")
    func decodeValidationErrors() throws {
        let validEnvelope = CloudSyncRecordEnvelope.watchLedger(
            WatchHistoryEntry(videoId: "vid_ok", watchedAt: 500, source: .local),
            updatedAt: 500
        )

        // Missing payloadJSON
        let missingPayload = CKRecord(
            recordType: validEnvelope.recordType,
            recordID: mapper.recordID(for: validEnvelope)
        )
        missingPayload[CloudKitRecordMapper.FieldKey.updatedAt] = Int64(500) as CKRecordValue
        missingPayload[CloudKitRecordMapper.FieldKey.isDeleted] = Int64(0) as CKRecordValue
        missingPayload[CloudKitRecordMapper.FieldKey.schemaVersion] = Int64(1) as CKRecordValue
        #expect(throws: DomainError.self) {
            _ = try mapper.decodeEnvelope(from: missingPayload)
        }

        // Mismatched recordID name
        let wrongNameRecord = CKRecord(
            recordType: validEnvelope.recordType,
            recordID: mapper.recordID(named: "watchLedger:different_video")
        )
        let validRecord = try mapper.makeCKRecord(from: validEnvelope)
        wrongNameRecord[CloudKitRecordMapper.FieldKey.payloadJSON] = validRecord[CloudKitRecordMapper.FieldKey.payloadJSON]
        wrongNameRecord[CloudKitRecordMapper.FieldKey.updatedAt] = Int64(500) as CKRecordValue
        wrongNameRecord[CloudKitRecordMapper.FieldKey.isDeleted] = Int64(0) as CKRecordValue
        wrongNameRecord[CloudKitRecordMapper.FieldKey.schemaVersion] = Int64(1) as CKRecordValue
        #expect(throws: DomainError.self) {
            _ = try mapper.decodeEnvelope(from: wrongNameRecord)
        }
    }

    @Test("CloudKitSyncTransport fails gracefully without crashing when unsigned/unentitled")
    func cloudKitTransportSafeWithoutEntitlements() async {
        let transport = CloudKitSyncTransport()

        // Must never crash with an unhandled Objective-C CKException in unsigned test runs.
        let available = await transport.checkAccountAvailability()
        #expect(available == false)

        let sample = CloudSyncRecordEnvelope.settings(CurationSettings(), updatedAt: 1_765_900_000)

        do {
            try await transport.pushRecords([sample])
            Issue.record("Expected pushRecords to throw DomainError.syncError when unentitled.")
        } catch let error as DomainError {
            if case .syncError = error {
                // Expected.
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        } catch {
            Issue.record("Expected DomainError.syncError, received \(error).")
        }

        do {
            _ = try await transport.pullRecords(sinceToken: nil)
            Issue.record("Expected pullRecords to throw DomainError.syncError when unentitled.")
        } catch let error as DomainError {
            if case .syncError = error {
                // Expected.
            } else {
                Issue.record("Expected DomainError.syncError, received \(error).")
            }
        } catch {
            Issue.record("Expected DomainError.syncError, received \(error).")
        }
    }

    @Test("Forward-compatible schema checks reject future schemaVersion in decodeEnvelope and skip unknown types/versions in resilient helpers")
    func forwardCompatibleSchemaAndResilientCollectionDecoding() throws {
        let validEnvelope = CloudSyncRecordEnvelope.theme(
            TestFixtures.theme(id: "theme-compat", channelNumber: 3, name: "Compat Theme"),
            updatedAt: 1_766_150_000
        )

        // 1. CKRecord with future schemaVersion == 2:
        //    - strict decodeEnvelope throws DomainError.decodingError (prevents stripping v2 fields)
        //    - decodeSupportedEnvelope returns nil (cleanly skipped during pull)
        let futureVersionRecord = try mapper.makeCKRecord(from: validEnvelope)
        futureVersionRecord[CloudKitRecordMapper.FieldKey.schemaVersion] = Int64(2) as CKRecordValue
        #expect(throws: DomainError.self) {
            _ = try mapper.decodeEnvelope(from: futureVersionRecord)
        }
        #expect(try mapper.decodeSupportedEnvelope(from: futureVersionRecord) == nil)

        // 2. CKRecord with unknown future recordType:
        //    - decodeSupportedEnvelope returns nil cleanly
        let unknownTypeRecord = CKRecord(
            recordType: "TGFutureSmartPlaylist",
            recordID: mapper.recordID(named: "futurePlaylist:01")
        )
        unknownTypeRecord[CloudKitRecordMapper.FieldKey.payloadJSON] = "{}" as CKRecordValue
        unknownTypeRecord[CloudKitRecordMapper.FieldKey.updatedAt] = Int64(1_766_150_000) as CKRecordValue
        unknownTypeRecord[CloudKitRecordMapper.FieldKey.isDeleted] = Int64(0) as CKRecordValue
        unknownTypeRecord[CloudKitRecordMapper.FieldKey.schemaVersion] = Int64(2) as CKRecordValue
        #expect(try mapper.decodeSupportedEnvelope(from: unknownTypeRecord) == nil)

        // 3. Corrupt v1 record still throws in decodeSupportedEnvelope so pulls do not silently skip corruption.
        let corruptV1Record = CKRecord(
            recordType: validEnvelope.recordType,
            recordID: mapper.recordID(for: validEnvelope)
        )
        corruptV1Record[CloudKitRecordMapper.FieldKey.payloadJSON] = "{corrupt" as CKRecordValue
        corruptV1Record[CloudKitRecordMapper.FieldKey.updatedAt] = Int64(1_766_150_000) as CKRecordValue
        corruptV1Record[CloudKitRecordMapper.FieldKey.isDeleted] = Int64(0) as CKRecordValue
        corruptV1Record[CloudKitRecordMapper.FieldKey.schemaVersion] = Int64(1) as CKRecordValue
        #expect(throws: DomainError.self) {
            _ = try mapper.decodeSupportedEnvelope(from: corruptV1Record)
        }

        // 4. Resilient array & dictionary decoders isolate unknown/future entries.
        let validJSON = try #require(String(data: try JSONEncoder().encode(validEnvelope), encoding: .utf8))
        let mixedArrayJSON = """
        [
          \(validJSON),
          { "payload": { "futureThing": { "x": 1 } }, "updatedAt": 100, "isDeleted": false, "schemaVersion": 2 }
        ]
        """
        let decodedArray = try CloudKitRecordMapper.decodeEnvelopeArrayResiliently(from: Data(mixedArrayJSON.utf8))
        #expect(decodedArray == [validEnvelope])

        let mixedDictJSON = """
        {
          "\(validEnvelope.recordName)": \(validJSON),
          "futureThing:1": { "payload": { "futureThing": { "x": 1 } }, "updatedAt": 100, "isDeleted": false, "schemaVersion": 2 }
        }
        """
        let decodedDict = try CloudKitRecordMapper.decodeEnvelopeDictionaryResiliently(from: Data(mixedDictJSON.utf8))
        #expect(decodedDict == [validEnvelope.recordName: validEnvelope])
    }

    @Test("CloudKitEntitlementChecker parses entitlements plists, mobileprovisions, and Mach-O code signatures")
    func entitlementCheckerParsesPlistsAndCodeSignatures() {
        let validPlistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>com.apple.developer.icloud-services</key>
            <array><string>CloudKit</string></array>
            <key>com.apple.developer.icloud-container-identifiers</key>
            <array><string>iCloud.com.astundzia.tubeguide</string></array>
        </dict>
        </plist>
        """
        let validData = Data(validPlistXML.utf8)
        #expect(
            CloudKitEntitlementChecker.entitlementsPlistGrantsCloudKit(
                validData,
                containerIdentifier: "iCloud.com.astundzia.tubeguide"
            ) == true
        )
        #expect(
            CloudKitEntitlementChecker.entitlementsPlistGrantsCloudKit(
                validData,
                containerIdentifier: "iCloud.com.other.app"
            ) == false
        )

        let freePersonalTeamPlist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>get-task-allow</key><true/></dict></plist>
        """
        #expect(
            CloudKitEntitlementChecker.entitlementsPlistGrantsCloudKit(
                Data(freePersonalTeamPlist.utf8),
                containerIdentifier: "iCloud.com.astundzia.tubeguide"
            ) == false
        )

        // Wrap valid entitlements inside a synthetic Apple SuperBlob (0xfade0cc0) -> CSSLOT_ENTITLEMENTS (0xfade7171)
        var superBlob = Data()
        func appendBE32(_ val: UInt32) {
            var big = val.bigEndian
            withUnsafeBytes(of: &big) { superBlob.append(contentsOf: $0) }
        }
        let blobOffset: UInt32 = 20 // 12-byte SuperBlob header + 8-byte single index entry
        let blobLength = UInt32(8 + validData.count)
        appendBE32(0xFADE_0CC0)
        appendBE32(blobOffset + blobLength)
        appendBE32(1) // 1 blob
        appendBE32(5) // CSSLOT_ENTITLEMENTS slot type
        appendBE32(blobOffset)
        appendBE32(0xFADE_7171)
        appendBE32(blobLength)
        superBlob.append(validData)

        let extracted = CloudKitEntitlementChecker.extractEntitlementsFromCodeSignature(superBlob)
        #expect(extracted == validData)
        #expect(CloudKitEntitlementChecker.extractEntitlementsFromCodeSignature(Data([0, 1, 2, 3])) == nil)

        // Wrap inside a synthetic CMS-signed embedded.mobileprovision payload
        let provisionXML = """
        CMS_HEADER_BYTES<?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>Entitlements</key><dict>
            <key>com.apple.developer.icloud-services</key><array><string>CloudKit</string></array>
            <key>com.apple.developer.icloud-container-identifiers</key>
            <array><string>iCloud.com.astundzia.tubeguide</string></array>
        </dict></dict></plist>CMS_TRAILER
        """
        #expect(
            CloudKitEntitlementChecker.mobileProvisionGrantsCloudKit(
                Data(provisionXML.utf8),
                containerIdentifier: "iCloud.com.astundzia.tubeguide"
            ) == true
        )
    }

    @Test("CloudKitSyncTransport classifies transient CKAccountStatus cleanly and treats zoneNotFound/userDeletedZone as empty zone")
    func cloudKitTransientStatusAndEmptyZoneClassification() async {
        #expect(CloudKitSyncTransport.classifyAccountStatus(.available) == .available)
        #expect(CloudKitSyncTransport.classifyAccountStatus(.temporarilyUnavailable) == .transientError)
        #expect(CloudKitSyncTransport.classifyAccountStatus(.couldNotDetermine) == .transientError)
        #expect(CloudKitSyncTransport.classifyAccountStatus(.noAccount) == .unavailable)
        #expect(CloudKitSyncTransport.classifyAccountStatus(.restricted) == .unavailable)

        let zoneNotFound = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.zoneNotFound.rawValue))
        let userDeleted = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.userDeletedZone.rawValue))
        let networkFailure = CKError(_nsError: NSError(domain: CKErrorDomain, code: CKError.networkFailure.rawValue))
        #expect(CloudKitSyncTransport.isEmptyZoneFetchError(zoneNotFound) == true)
        #expect(CloudKitSyncTransport.isEmptyZoneFetchError(userDeleted) == true)
        #expect(CloudKitSyncTransport.isEmptyZoneFetchError(networkFailure) == false)
    }
}
