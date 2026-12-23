import CryptoKit
import Foundation
import TubeGuideDomain

// MARK: - Cloud Guide Snapshot Model

/// Compact, self-contained snapshot of the live & upcoming EPG schedule plus only the
/// channels, videos, and SponsorBlock segments referenced by those active slots.
///
/// Stored per-device (`guide-snapshots/<deviceId>.json`) in private iCloud Drive so
/// multiple Macs never overwrite the same file and never produce iCloud conflict copies.
public struct CloudGuideSnapshot: Sendable, Codable, Equatable {
    public static let currentSchemaVersion: Int = 1

    public var schemaVersion: Int
    public var deviceId: String
    public var revision: UInt64
    public var generatedAt: Int
    public var horizonEnd: Int
    public var activeThemeIds: [String]
    public var channels: [Channel]
    public var videos: [Video]
    public var slots: [EPGSlot]
    public var sponsorSegments: [SponsorSegment]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case deviceId
        case revision
        case generatedAt
        case horizonEnd
        case activeThemeIds
        case channels
        case videos
        case slots
        case sponsorSegments
    }

    private struct LossySponsorSegmentBox: Decodable {
        let segment: SponsorSegment?

        init(from decoder: Decoder) throws {
            if let decoded = try? SponsorSegment(from: decoder) {
                self.segment = decoded
            } else {
                _ = try? AnyCodableJSON(from: decoder)
                self.segment = nil
            }
        }
    }

    public init(
        schemaVersion: Int = CloudGuideSnapshot.currentSchemaVersion,
        deviceId: String,
        revision: UInt64,
        generatedAt: Int,
        horizonEnd: Int,
        activeThemeIds: [String],
        channels: [Channel],
        videos: [Video],
        slots: [EPGSlot],
        sponsorSegments: [SponsorSegment] = []
    ) {
        self.schemaVersion = schemaVersion
        self.deviceId = deviceId
        self.revision = revision
        self.generatedAt = generatedAt
        self.horizonEnd = horizonEnd
        self.activeThemeIds = activeThemeIds
        self.channels = channels
        self.videos = videos
        self.slots = slots
        self.sponsorSegments = sponsorSegments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
            ?? Self.currentSchemaVersion
        self.deviceId = try container.decode(String.self, forKey: .deviceId)
        self.revision = try container.decode(UInt64.self, forKey: .revision)
        self.generatedAt = try container.decode(Int.self, forKey: .generatedAt)
        self.horizonEnd = try container.decode(Int.self, forKey: .horizonEnd)
        self.activeThemeIds = try container.decodeIfPresent([String].self, forKey: .activeThemeIds) ?? []
        self.channels = try container.decodeIfPresent([Channel].self, forKey: .channels) ?? []
        self.videos = try container.decodeIfPresent([Video].self, forKey: .videos) ?? []
        self.slots = try container.decodeIfPresent([EPGSlot].self, forKey: .slots) ?? []
        if let segmentBoxes = try container.decodeIfPresent([LossySponsorSegmentBox].self, forKey: .sponsorSegments) {
            self.sponsorSegments = segmentBoxes.compactMap(\.segment)
        } else {
            self.sponsorSegments = []
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(revision, forKey: .revision)
        try container.encode(generatedAt, forKey: .generatedAt)
        try container.encode(horizonEnd, forKey: .horizonEnd)
        try container.encode(activeThemeIds, forKey: .activeThemeIds)
        try container.encode(channels, forKey: .channels)
        try container.encode(videos, forKey: .videos)
        try container.encode(slots, forKey: .slots)
        try container.encode(sponsorSegments, forKey: .sponsorSegments)
    }

    /// Unique deterministic key identifying this exact snapshot version across devices.
    public var snapshotKey: String {
        "\(deviceId):\(revision):\(generatedAt)"
    }

    /// Deterministic total ordering across devices: `(generatedAt, revision, deviceId)`.
    public func isNewer(than other: CloudGuideSnapshot) -> Bool {
        if generatedAt != other.generatedAt {
            return generatedAt > other.generatedAt
        }
        if revision != other.revision {
            return revision > other.revision
        }
        return deviceId > other.deviceId
    }
}

// MARK: - Cloud Media Catalog Model (Synced Cached Videos & Channels)

/// Compressed per-device catalog of all cached YouTube & Takeout channels and videos
/// (`video-catalogs/<deviceId>.json.zlib` in iCloud Drive), enabling multiple Macs to share
/// Takeout video titles/creators and YouTube Data API enriched metadata without re-importing
/// Takeout or burning duplicate API quota.
public struct CloudMediaCatalog: Sendable, Codable, Equatable {
    public static let currentSchemaVersion: Int = 1

    public var schemaVersion: Int
    public var deviceId: String
    public var revision: UInt64
    public var updatedAt: Int
    public var channels: [Channel]
    public var videos: [Video]

    public init(
        schemaVersion: Int = CloudMediaCatalog.currentSchemaVersion,
        deviceId: String,
        revision: UInt64,
        updatedAt: Int,
        channels: [Channel],
        videos: [Video]
    ) {
        self.schemaVersion = schemaVersion
        self.deviceId = deviceId
        self.revision = revision
        self.updatedAt = updatedAt
        self.channels = channels
        self.videos = videos
    }
}

public struct CloudMediaCatalogMergeOutcome: Sendable, Equatable {
    public let peersMerged: Int
    public let channelsMerged: Int
    public let videosMerged: Int

    public init(peersMerged: Int = 0, channelsMerged: Int = 0, videosMerged: Int = 0) {
        self.peersMerged = peersMerged
        self.channelsMerged = channelsMerged
        self.videosMerged = videosMerged
    }
}

// MARK: - Snapshot Transport Protocol

/// Abstraction for per-device conflict-free Guide Snapshot & Media Catalog persistence (iCloud Drive / tests).
public protocol GuideSnapshotTransporting: Sendable {
    func currentDeviceId() async -> String
    func checkAccountAvailability() async -> Bool
    func saveGuideSnapshot(_ snapshot: CloudGuideSnapshot) async throws
    func loadAllGuideSnapshots() async -> [CloudGuideSnapshot]
    func loadLatestGuideSnapshot(excludingOwnDevice: Bool) async -> CloudGuideSnapshot?
    func loadMergedChannelCatalog() async -> [Channel]
    func saveMediaCatalog(_ catalog: CloudMediaCatalog) async throws
    func loadPeerMediaCatalogs(excludingOwnDevice: Bool) async -> [CloudMediaCatalog]
    func loadPeerMediaCatalogs(excludingOwnDevice: Bool, seenRevisionsByDevice: [String: UInt64]) async -> [CloudMediaCatalog]
}

public extension GuideSnapshotTransporting {
    func loadAllGuideSnapshots() async -> [CloudGuideSnapshot] {
        if let latest = await loadLatestGuideSnapshot(excludingOwnDevice: false) {
            return [latest]
        }
        return []
    }

    func loadMergedChannelCatalog() async -> [Channel] {
        guard let latest = await loadLatestGuideSnapshot(excludingOwnDevice: false) else {
            return []
        }
        return latest.channels
    }

    func saveMediaCatalog(_ catalog: CloudMediaCatalog) async throws {}

    func loadPeerMediaCatalogs(excludingOwnDevice: Bool) async -> [CloudMediaCatalog] {
        []
    }

    func loadPeerMediaCatalogs(
        excludingOwnDevice: Bool,
        seenRevisionsByDevice: [String: UInt64]
    ) async -> [CloudMediaCatalog] {
        await loadPeerMediaCatalogs(excludingOwnDevice: excludingOwnDevice)
    }
}

// MARK: - Snapshot Apply Outcome

public enum GuideSnapshotSkipReason: String, Sendable, Equatable {
    case cloudUnavailable
    case noRemoteSnapshot
    case ownDeviceSnapshot
    case expiredSnapshot
    case alreadyApplied
    case supersededByLocalMutation
    case noEligibleSlotsForLocalThemes
}

public struct GuideSnapshotApplyOutcome: Sendable, Equatable {
    public let applied: Bool
    public let skipReason: GuideSnapshotSkipReason?
    public let sourceDeviceId: String?
    public let generatedAt: Int?
    public let themesUpdated: Int
    public let slotsApplied: Int
    public let channelsMerged: Int
    public let videosMerged: Int
    public let sponsorSegmentsMerged: Int

    public static func skipped(_ reason: GuideSnapshotSkipReason) -> GuideSnapshotApplyOutcome {
        GuideSnapshotApplyOutcome(
            applied: false,
            skipReason: reason,
            sourceDeviceId: nil,
            generatedAt: nil,
            themesUpdated: 0,
            slotsApplied: 0,
            channelsMerged: 0,
            videosMerged: 0,
            sponsorSegmentsMerged: 0
        )
    }
}

// MARK: - Metadata Keys

public enum GuideSnapshotMetadataKey {
    public static let lastAppliedKey = "cloud_guide_snapshot_last_applied_key"
    public static let lastAppliedAt = "cloud_guide_snapshot_last_applied_at"
    public static let lastLocalMutationAt = "cloud_guide_snapshot_last_local_mutation_at"
    public static let lastAppliedRevisionsByDevice = "cloud_guide_snapshot_last_applied_revisions_by_device"
    public static let lastPublishedSnapshotHash = "cloud_guide_snapshot_last_published_hash"
    public static let lastPublishedCatalogFingerprint = "cloud_media_catalog_last_published_fingerprint"
    public static let seenCatalogRevisionsByDevice = "cloud_media_catalog_seen_revisions_by_device"
}

// MARK: - Race-Free Guide Snapshot Coordinator Actor

/// Actor that strictly serializes (FIFO across all `await` suspension points) all local
/// Guide Snapshot publishes, remote snapshot applications, and local schedule-mutation
/// watermark updates so concurrent syncs, onboarding restores, and background schedule repairs
/// can never interleave, race, or clobber newer state.
public actor GuideSnapshotCoordinator {
    /// Maximum tolerated forward clock skew (seconds) when recording a peer snapshot's
    /// `generatedAt` into `lastAppliedAt`, preventing a fast-clock peer Mac from permanently
    /// poisoning local sync watermarks into the far future.
    public static let maxForwardClockSkewSec: Int = 300

    private let store: any DatabaseStore
    private let transport: any GuideSnapshotTransporting
    private let clock: any ClockProviding
    private let sortedJSONEncoder: JSONEncoder
    private let jsonDecoder = JSONDecoder()

    private var localPublishRevision: UInt64 = 0
    private var localCatalogPublishRevision: UInt64 = 0
    private var latestLocalMutationAtInMemory: Int = 0
    /// Internal FIFO serialization tail eliminating actor reentrancy across `await` boundaries.
    private var pendingTaskTail: Task<Void, Never>?

    public init(
        store: any DatabaseStore,
        transport: any GuideSnapshotTransporting,
        clock: any ClockProviding = SystemClock()
    ) {
        self.store = store
        self.transport = transport
        self.clock = clock
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        self.sortedJSONEncoder = enc
    }

    // MARK: - Internal FIFO Reentrancy Guard

    private func runSerialized<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let previous = pendingTaskTail
        let task = Task<T, Error> {
            _ = await previous?.value
            return try await operation()
        }
        pendingTaskTail = Task<Void, Never> {
            _ = try? await task.value
        }
        return try await task.value
    }

    private func runSerialized<T: Sendable>(
        _ operation: @escaping @Sendable () async -> T
    ) async -> T {
        let previous = pendingTaskTail
        let task = Task<T, Never> {
            _ = await previous?.value
            return await operation()
        }
        pendingTaskTail = Task<Void, Never> {
            _ = await task.value
        }
        return await task.value
    }

    /// Records the timestamp of an explicit local schedule mutation (skip, swap, hide creator,
    /// block channel, rebuild guide) immediately outside the serialized snapshot queue so an
    /// in-flight `applyLatestRemoteSnapshot` sees the newer local mutation before writing slots.
    public func recordLocalScheduleMutation(at timestamp: Int? = nil) async {
        let ts = timestamp ?? clock.nowUnix
        if ts > latestLocalMutationAtInMemory {
            latestLocalMutationAtInMemory = ts
        }
        let targetTs = latestLocalMutationAtInMemory
        _ = try? await store.updateSetting(
            key: GuideSnapshotMetadataKey.lastLocalMutationAt,
            now: targetTs
        ) { existingJSON in
            let existing = existingJSON.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? 0
            return String(max(targetTs, existing))
        }
    }

    /// Captures the live & upcoming EPG schedule (`endTime > now`) together with its referenced
    /// channels, videos, and SponsorBlock segments, and publishes it to this device's isolated
    /// iCloud Drive snapshot file.
    ///
    /// Never publishes an empty snapshot so a newly installed Mac cannot clobber a populated Mac.
    /// Skips writing/uploading when the deterministic content hash of guide slots and metadata
    /// matches `lastPublishedSnapshotHash` (eliminating cross-Mac snapshot ping-pong).
    @discardableResult
    public func publishCurrentGuideSnapshot(now: Int? = nil, force: Bool = false) async throws -> CloudGuideSnapshot? {
        try await runSerialized {
            try await self.performPublishCurrentGuideSnapshot(now: now, force: force)
        }
    }

    private func performPublishCurrentGuideSnapshot(now: Int?, force: Bool) async throws -> CloudGuideSnapshot? {
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        guard settings.cloudKitSyncEnabled else { return nil }
        guard await transport.checkAccountAvailability() else { return nil }

        let currentNow = now ?? clock.nowUnix
        // Heal any local `UC...` placeholder channels from peer snapshots before publishing.
        _ = try? await performRepairPlaceholderChannelsFromCloud()
        let horizonLookahead = max(3600, ConfigConstants.epgFutureHorizonSec)
        let activeThemes = try await store.fetchActiveThemes()
        let activeThemeIdSet = Set(activeThemes.map(\.themeId))
        guard !activeThemeIdSet.isEmpty else { return nil }

        let allSlots = try await store.fetchAllSlots(
            from: currentNow,
            to: currentNow + horizonLookahead + 3600
        )
        let liveAndUpcomingSlots = allSlots.filter {
            $0.endTime > currentNow && activeThemeIdSet.contains($0.themeId)
        }
        guard !liveAndUpcomingSlots.isEmpty else {
            return nil
        }

        let referencedVideoIds = Array(Set(liveAndUpcomingSlots.map(\.videoId))).sorted()
        let referencedVideos = try await store.fetchVideos(ids: referencedVideoIds)
        let videoById = Dictionary(uniqueKeysWithValues: referencedVideos.map { ($0.videoId, $0) })

        let validSlots = liveAndUpcomingSlots.filter { videoById[$0.videoId] != nil }
        guard !validSlots.isEmpty else {
            return nil
        }

        var referencedChannelIds = Set(referencedVideos.map(\.channelId))
        for theme in activeThemes {
            if let assigned = try? await store.fetchChannelIds(forTheme: theme.themeId) {
                referencedChannelIds.formUnion(assigned)
            }
        }
        if let exclusions = try? await store.fetchAllThemeExclusions() {
            for exclusion in exclusions {
                referencedChannelIds.insert(exclusion.channelId)
            }
        }

        let allChannels = try await store.fetchAllChannels()
        let referencedChannels = allChannels
            .filter { ch in
                let isSynthetic = ch.channelId.hasPrefix("oembed-ch-") || ch.channelId.hasPrefix("history-ch-")
                if isSynthetic {
                    return referencedChannelIds.contains(ch.channelId)
                }
                return referencedChannelIds.contains(ch.channelId) || ch.isSubscribed || ch.isBlocked
            }
            .sorted { $0.channelId < $1.channelId }

        let segmentsByVideo = try await store.fetchSegments(forVideos: referencedVideoIds)
        let flatSegments = referencedVideoIds.flatMap { segmentsByVideo[$0] ?? [] }

        let maxEndTime = validSlots.map(\.endTime).max() ?? currentNow
        let activeThemeIds = activeThemes.map(\.themeId)
        let sortedVideos = referencedVideos.sorted { $0.videoId < $1.videoId }
        let sortedSlots = validSlots.sorted { lhs, rhs in
            if lhs.themeId != rhs.themeId { return lhs.themeId < rhs.themeId }
            if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
            return lhs.videoId < rhs.videoId
        }

        let snapshotHash = computeSnapshotContentHash(
            schemaVersion: CloudGuideSnapshot.currentSchemaVersion,
            horizonEnd: maxEndTime,
            activeThemeIds: activeThemeIds,
            channels: referencedChannels,
            videos: sortedVideos,
            slots: sortedSlots,
            sponsorSegments: flatSegments
        )
        if !force {
            let lastPublishedHash = await loadStringSetting(key: GuideSnapshotMetadataKey.lastPublishedSnapshotHash)
            if lastPublishedHash == snapshotHash {
                return nil
            }
        }

        let deviceId = await transport.currentDeviceId()
        localPublishRevision += 1

        let snapshot = CloudGuideSnapshot(
            schemaVersion: CloudGuideSnapshot.currentSchemaVersion,
            deviceId: deviceId,
            revision: localPublishRevision,
            generatedAt: currentNow,
            horizonEnd: maxEndTime,
            activeThemeIds: activeThemeIds,
            channels: referencedChannels,
            videos: sortedVideos,
            slots: sortedSlots,
            sponsorSegments: flatSegments
        )

        try await transport.saveGuideSnapshot(snapshot)
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastPublishedSnapshotHash,
            valueJSON: snapshotHash,
            updatedAt: currentNow
        )
        return snapshot
    }

    /// Pulls and applies the freshest valid remote Guide Snapshot into local SQLite without
    /// clobbering newer local mutations, blocked channels, watched videos, or active playback.
    ///
    /// - Parameters:
    ///   - now: Current Unix timestamp (defaults to `clock.nowUnix`).
    ///   - preferRemote: `true` during explicit 1-click initial-setup restore (`Sync from iCloud`);
    ///     `false` during automatic background syncs.
    ///   - preservingActiveVideo: Currently playing `(themeId, videoId)` pair, if any, so an
    ///     in-flight video is never yanked out mid-playback during background sync.
    @discardableResult
    public func applyLatestRemoteSnapshot(
        now: Int? = nil,
        preferRemote: Bool = false,
        preservingActiveVideo: (themeId: String, videoId: String)? = nil
    ) async throws -> GuideSnapshotApplyOutcome {
        let activeThemeId = preservingActiveVideo?.themeId
        let activeVideoId = preservingActiveVideo?.videoId
        return try await runSerialized {
            try await self.performApplyLatestRemoteSnapshot(
                now: now,
                preferRemote: preferRemote,
                preservingActiveThemeId: activeThemeId,
                preservingActiveVideoId: activeVideoId
            )
        }
    }

    /// Returns `true` when `title` is empty or a synthetic/FK placeholder (such as a raw YouTube
    /// `UC...` channel UID created by `CloudSyncService.ensureChannelExists` prior to channel enrichment).
    public static func isPlaceholderChannelTitle(_ title: String, channelId: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        if trimmed == channelId { return true }
        if trimmed == "YouTube Creator" { return true }
        return false
    }

    /// Merges remote channel metadata into a local channel row without ever altering local
    /// `isBlocked` or `isSubscribed` curation flags (`CloudSyncService` is the sole authority
    /// for `isBlocked`), erasing local RSS metadata, or keeping a `UC...` UID placeholder when
    /// a real channel name is available.
    public static func mergeChannel(existing: Channel, remote: Channel) -> Channel {
        let existingIsPlaceholder = isPlaceholderChannelTitle(existing.title, channelId: existing.channelId)
        let remoteIsPlaceholder = isPlaceholderChannelTitle(remote.title, channelId: remote.channelId)
        let resolvedTitle: String
        if existingIsPlaceholder && !remoteIsPlaceholder {
            resolvedTitle = remote.title
        } else if !existingIsPlaceholder {
            resolvedTitle = existing.title
        } else {
            resolvedTitle = remote.title.isEmpty ? existing.title : remote.title
        }

        let resolvedHandle: String? = (existing.handle?.isEmpty == false) ? existing.handle : remote.handle
        let resolvedThumb: String? = (existing.thumbnailURL?.isEmpty == false) ? existing.thumbnailURL : remote.thumbnailURL
        let mergedLastPolled = max(existing.lastPolledAt ?? 0, remote.lastPolledAt ?? 0)

        return Channel(
            channelId: existing.channelId,
            title: resolvedTitle,
            handle: resolvedHandle,
            thumbnailURL: resolvedThumb,
            isSubscribed: existing.isSubscribed,
            isBlocked: existing.isBlocked,
            medianViews: max(existing.medianViews, remote.medianViews),
            rssETag: existing.rssETag ?? remote.rssETag,
            rssLastModified: existing.rssLastModified ?? remote.rssLastModified,
            lastPolledAt: mergedLastPolled == 0 ? nil : mergedLastPolled
        )
    }

    /// Heals any local placeholder channels (`title == channelId` / `"UC..."`) using real channel
    /// names and handles gathered across all peer Guide Snapshots in iCloud Drive.
    @discardableResult
    public func repairPlaceholderChannelsFromCloud() async throws -> Int {
        try await runSerialized {
            try await self.performRepairPlaceholderChannelsFromCloud()
        }
    }

    /// Merges remote video metadata into a local video row non-destructively:
    /// rich metadata (`rawDurationSec > 0`) always upgrades a Takeout stub (`rawDurationSec == 0`),
    /// non-empty titles/descriptions/tags/thumbnails are preserved, and `isDismissed` / `isUnavailable`
    /// flags are never cleared.
    public static func mergeVideo(
        existing: Video,
        remote: Video,
        validThemeIds: Set<String>
    ) -> Video {
        let existingDiscovery = existing.discoveryThemeId.flatMap { validThemeIds.contains($0) ? $0 : nil }
        let remoteDiscovery = remote.discoveryThemeId.flatMap { validThemeIds.contains($0) ? $0 : nil }
        let existingHasRich = existing.rawDurationSec > 0
        let remoteHasRich = remote.rawDurationSec > 0

        let resolvedTitle: String = {
            if !existing.title.isEmpty && existing.title != existing.videoId {
                return existing.title
            }
            return remote.title.isEmpty ? existing.title : remote.title
        }()

        let resolvedDescription: String? = (existing.description?.isEmpty == false)
            ? existing.description
            : remote.description

        let resolvedChannelId: String = {
            if existingHasRich || !remoteHasRich {
                return existing.channelId
            }
            // Upgrade synthetic Takeout channel stub to real YouTube channel ID when rich metadata arrives.
            if existing.channelId.hasPrefix("takeout-ch-") || existing.channelId.hasPrefix("history-ch-") {
                return remote.channelId
            }
            return existing.channelId
        }()

        let resolvedLanguageCode: String? = {
            let existingLang = Video.normalizedLanguageCode(existing.languageCode)
            let remoteLang = Video.normalizedLanguageCode(remote.languageCode)
            if remoteHasRich && !existingHasRich {
                return remoteLang ?? existingLang
            }
            return existingLang ?? remoteLang
        }()

        return Video(
            videoId: existing.videoId,
            channelId: resolvedChannelId,
            title: resolvedTitle,
            description: resolvedDescription,
            publishedAt: existing.publishedAt > 0 ? existing.publishedAt : remote.publishedAt,
            rawDurationSec: existingHasRich ? existing.rawDurationSec : remote.rawDurationSec,
            effectiveDurationSec: existing.effectiveDurationSec > 0 ? existing.effectiveDurationSec : remote.effectiveDurationSec,
            viewCount: max(existing.viewCount, remote.viewCount),
            likeCount: max(existing.likeCount, remote.likeCount),
            thumbnailURL: (existing.thumbnailURL?.isEmpty == false) ? existing.thumbnailURL : remote.thumbnailURL,
            tags: existing.tags.isEmpty ? remote.tags : existing.tags,
            categoryId: (existing.categoryId?.isEmpty == false) ? existing.categoryId : remote.categoryId,
            isShort: existing.isShort || remote.isShort,
            isLiveOrUpcoming: existingHasRich ? existing.isLiveOrUpcoming : remote.isLiveOrUpcoming,
            isRecordedLivestream: existing.isRecordedLivestream || remote.isRecordedLivestream,
            isUnavailable: existing.isUnavailable || remote.isUnavailable,
            isDismissed: existing.isDismissed || remote.isDismissed,
            discoveryThemeId: existingDiscovery ?? remoteDiscovery,
            languageCode: resolvedLanguageCode,
            fetchedAt: max(existing.fetchedAt, remote.fetchedAt)
        )
    }

    /// Publishes this device's full cached channel & video catalog (including Takeout titles/creators
    /// and enriched API metadata) as a compressed iCloud Drive catalog file whenever it changes.
    @discardableResult
    public func publishMediaCatalogIfChanged(now: Int? = nil, force: Bool = false) async throws -> Int {
        try await runSerialized {
            try await self.performPublishMediaCatalogIfChanged(now: now, force: force)
        }
    }

    /// Pulls and merges all peer Macs' compressed video & channel catalogs into local SQLite
    /// in fast single-transaction batches so Takeout video metadata and API-enriched video caches
    /// stay identical across all of the user's Macs.
    @discardableResult
    public func mergeRemoteMediaCatalogs(preferRemote: Bool = false) async throws -> CloudMediaCatalogMergeOutcome {
        try await runSerialized {
            try await self.performMergeRemoteMediaCatalogs(preferRemote: preferRemote)
        }
    }

    private func performPublishMediaCatalogIfChanged(now: Int?, force: Bool) async throws -> Int {
        let settings = (try? await store.fetchCurationSettings()) ?? CurationSettings()
        guard settings.cloudKitSyncEnabled else { return 0 }
        guard await transport.checkAccountAvailability() else { return 0 }

        let allChannels = try await store.fetchAllChannels()
        let allVideos = try await store.fetchAllVideos()
        guard !allVideos.isEmpty || !allChannels.isEmpty else { return 0 }

        let fingerprint = Self.computeCatalogFingerprint(channels: allChannels, videos: allVideos)
        if !force {
            let lastFingerprint = await loadStringSetting(key: GuideSnapshotMetadataKey.lastPublishedCatalogFingerprint)
            if lastFingerprint == fingerprint {
                return 0
            }
        }

        let currentNow = now ?? clock.nowUnix
        let deviceId = await transport.currentDeviceId()
        localCatalogPublishRevision += 1

        let catalog = CloudMediaCatalog(
            schemaVersion: CloudMediaCatalog.currentSchemaVersion,
            deviceId: deviceId,
            revision: localCatalogPublishRevision,
            updatedAt: currentNow,
            channels: allChannels.sorted { $0.channelId < $1.channelId },
            videos: allVideos.sorted { $0.videoId < $1.videoId }
        )
        try await transport.saveMediaCatalog(catalog)
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastPublishedCatalogFingerprint,
            valueJSON: fingerprint,
            updatedAt: currentNow
        )
        return allVideos.count
    }

    private func performMergeRemoteMediaCatalogs(preferRemote: Bool) async throws -> CloudMediaCatalogMergeOutcome {
        guard await transport.checkAccountAvailability() else {
            return CloudMediaCatalogMergeOutcome()
        }

        var seenRevisions = await loadCatalogSeenRevisionsByDevice()
        let catalogs = await transport.loadPeerMediaCatalogs(
            excludingOwnDevice: !preferRemote,
            seenRevisionsByDevice: preferRemote ? [:] : seenRevisions
        )
        guard !catalogs.isEmpty else {
            return CloudMediaCatalogMergeOutcome()
        }

        let eligibleCatalogs = catalogs.filter { catalog in
            guard catalog.schemaVersion >= 1,
                  catalog.schemaVersion <= CloudMediaCatalog.currentSchemaVersion,
                  !catalog.videos.isEmpty || !catalog.channels.isEmpty else {
                return false
            }
            if preferRemote {
                return true
            }
            let seen = seenRevisions[catalog.deviceId] ?? 0
            return catalog.revision > seen
        }
        guard !eligibleCatalogs.isEmpty else {
            return CloudMediaCatalogMergeOutcome()
        }

        let localThemes = try await store.fetchAllThemes()
        let validThemeIds = Set(localThemes.map(\.themeId))

        let localChannels = try await store.fetchAllChannels()
        var mergedChannelById = Dictionary(uniqueKeysWithValues: localChannels.map { ($0.channelId, $0) })

        var incomingVideoIds: Set<String> = []
        for catalog in eligibleCatalogs {
            for video in catalog.videos {
                incomingVideoIds.insert(video.videoId)
            }
        }
        let localVideos = try await store.fetchVideos(ids: Array(incomingVideoIds))
        var mergedVideoById = Dictionary(uniqueKeysWithValues: localVideos.map { ($0.videoId, $0) })

        var dirtyChannelIds: Set<String> = []
        var dirtyVideoIds: Set<String> = []

        // Merge oldest-to-newest so newer revisions refine earlier ones.
        let orderedCatalogs = eligibleCatalogs.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt < rhs.updatedAt }
            if lhs.revision != rhs.revision { return lhs.revision < rhs.revision }
            return lhs.deviceId < rhs.deviceId
        }

        for catalog in orderedCatalogs {
            for remoteCh in catalog.channels {
                if let existing = mergedChannelById[remoteCh.channelId] {
                    let merged = Self.mergeChannel(existing: existing, remote: remoteCh)
                    if merged != existing {
                        mergedChannelById[merged.channelId] = merged
                        dirtyChannelIds.insert(merged.channelId)
                    }
                } else {
                    var sanitized = remoteCh
                    sanitized.isBlocked = false
                    mergedChannelById[sanitized.channelId] = sanitized
                    dirtyChannelIds.insert(sanitized.channelId)
                }
            }

            for remoteVid in catalog.videos {
                guard mergedChannelById[remoteVid.channelId] != nil else { continue }
                if let existing = mergedVideoById[remoteVid.videoId] {
                    let merged = Self.mergeVideo(existing: existing, remote: remoteVid, validThemeIds: validThemeIds)
                    if merged != existing {
                        mergedVideoById[merged.videoId] = merged
                        dirtyVideoIds.insert(merged.videoId)
                    }
                } else {
                    var sanitized = remoteVid
                    sanitized.discoveryThemeId = remoteVid.discoveryThemeId.flatMap { validThemeIds.contains($0) ? $0 : nil }
                    mergedVideoById[sanitized.videoId] = sanitized
                    dirtyVideoIds.insert(sanitized.videoId)
                }
            }

            seenRevisions[catalog.deviceId] = max(seenRevisions[catalog.deviceId] ?? 0, catalog.revision)
        }

        let channelsToUpsert = dirtyChannelIds.compactMap { mergedChannelById[$0] }
        let videosToUpsert = dirtyVideoIds.compactMap { mergedVideoById[$0] }

        if !channelsToUpsert.isEmpty {
            try await store.upsertChannels(channelsToUpsert)
        }
        if !videosToUpsert.isEmpty {
            try await store.upsertVideos(videosToUpsert)
        }

        try await saveCatalogSeenRevisionsByDevice(seenRevisions, updatedAt: clock.nowUnix)

        return CloudMediaCatalogMergeOutcome(
            peersMerged: orderedCatalogs.count,
            channelsMerged: channelsToUpsert.count,
            videosMerged: videosToUpsert.count
        )
    }

    private static func computeCatalogFingerprint(channels: [Channel], videos: [Video]) -> String {
        var richVideos = 0
        var dismissedVideos = 0
        var languageTaggedVideos = 0
        var maxFetchedAt = 0
        var videoXOR: UInt64 = 0
        for v in videos {
            if v.rawDurationSec > 0 { richVideos += 1 }
            if v.isDismissed { dismissedVideos += 1 }
            if v.languageCode != nil { languageTaggedVideos += 1 }
            if v.fetchedAt > maxFetchedAt { maxFetchedAt = v.fetchedAt }
            videoXOR ^= fnv1a64(v.videoId)
        }

        var subscribedChannels = 0
        var blockedChannels = 0
        var namedChannels = 0
        var channelXOR: UInt64 = 0
        for ch in channels {
            if ch.isSubscribed { subscribedChannels += 1 }
            if ch.isBlocked { blockedChannels += 1 }
            if !isPlaceholderChannelTitle(ch.title, channelId: ch.channelId) { namedChannels += 1 }
            channelXOR ^= fnv1a64(ch.channelId)
        }
        return "v2:\(channels.count):\(subscribedChannels):\(blockedChannels):\(namedChannels):\(channelXOR)|\(videos.count):\(richVideos):\(dismissedVideos):\(languageTaggedVideos):\(maxFetchedAt):\(videoXOR)"
    }

    private static func fnv1a64(_ string: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private struct SnapshotContentHashPayload: Encodable {
        struct ChannelEntry: Encodable {
            let channelId: String
            let title: String
            let handle: String?
            let thumbnailURL: String?
            let isSubscribed: Bool
            let isBlocked: Bool
            let medianViews: Int
        }

        struct VideoEntry: Encodable {
            let videoId: String
            let channelId: String
            let title: String
            let description: String?
            let publishedAt: Int
            let rawDurationSec: Int
            let effectiveDurationSec: Int
            let viewCount: Int
            let likeCount: Int
            let thumbnailURL: String?
            let tags: [String]
            let categoryId: String?
            let isShort: Bool
            let isLiveOrUpcoming: Bool
            let isRecordedLivestream: Bool
            let isUnavailable: Bool
            let isDismissed: Bool
            let discoveryThemeId: String?
            let languageCode: String?
        }

        struct SlotEntry: Encodable {
            let themeId: String
            let videoId: String
            let startTime: Int
            let endTime: Int
            let curationScoreBits: UInt64
        }

        let schemaVersion: Int
        let horizonEnd: Int
        let activeThemeIds: [String]
        let channels: [ChannelEntry]
        let videos: [VideoEntry]
        let slots: [SlotEntry]
        let sponsorSegments: [SponsorSegment]
    }

    private func computeSnapshotContentHash(
        schemaVersion: Int,
        horizonEnd: Int,
        activeThemeIds: [String],
        channels: [Channel],
        videos: [Video],
        slots: [EPGSlot],
        sponsorSegments: [SponsorSegment]
    ) -> String {
        let payload = SnapshotContentHashPayload(
            schemaVersion: schemaVersion,
            horizonEnd: horizonEnd,
            activeThemeIds: activeThemeIds,
            channels: channels.map {
                SnapshotContentHashPayload.ChannelEntry(
                    channelId: $0.channelId,
                    title: $0.title,
                    handle: $0.handle,
                    thumbnailURL: $0.thumbnailURL,
                    isSubscribed: $0.isSubscribed,
                    isBlocked: $0.isBlocked,
                    medianViews: $0.medianViews
                )
            },
            videos: videos.map {
                SnapshotContentHashPayload.VideoEntry(
                    videoId: $0.videoId,
                    channelId: $0.channelId,
                    title: $0.title,
                    description: $0.description,
                    publishedAt: $0.publishedAt,
                    rawDurationSec: $0.rawDurationSec,
                    effectiveDurationSec: $0.effectiveDurationSec,
                    viewCount: $0.viewCount,
                    likeCount: $0.likeCount,
                    thumbnailURL: $0.thumbnailURL,
                    tags: $0.tags,
                    categoryId: $0.categoryId,
                    isShort: $0.isShort,
                    isLiveOrUpcoming: $0.isLiveOrUpcoming,
                    isRecordedLivestream: $0.isRecordedLivestream,
                    isUnavailable: $0.isUnavailable,
                    isDismissed: $0.isDismissed,
                    discoveryThemeId: $0.discoveryThemeId,
                    languageCode: $0.languageCode
                )
            },
            slots: slots.map {
                SnapshotContentHashPayload.SlotEntry(
                    themeId: $0.themeId,
                    videoId: $0.videoId,
                    startTime: $0.startTime,
                    endTime: $0.endTime,
                    curationScoreBits: $0.curationScore.bitPattern
                )
            },
            sponsorSegments: sponsorSegments
        )
        let data = (try? sortedJSONEncoder.encode(payload)) ?? Data()
        let digest = SHA256.hash(data: data)
        return "v1:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func selectNewestSnapshot(
        from snapshots: [CloudGuideSnapshot],
        excludingDeviceId: String?
    ) -> CloudGuideSnapshot? {
        var winner: CloudGuideSnapshot?
        for candidate in snapshots {
            guard candidate.schemaVersion >= 1,
                  candidate.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion,
                  !candidate.slots.isEmpty else { continue }
            if let excludingDeviceId, candidate.deviceId == excludingDeviceId {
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

    private static func mergeChannelsFromSnapshots(_ snapshots: [CloudGuideSnapshot]) -> [Channel] {
        let ordered = snapshots
            .filter { $0.schemaVersion >= 1 && $0.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion }
            .sorted { lhs, rhs in lhs.isNewer(than: rhs) }

        var byId: [String: Channel] = [:]
        for snapshot in ordered {
            for channel in snapshot.channels {
                if let existing = byId[channel.channelId] {
                    byId[channel.channelId] = mergeChannel(existing: existing, remote: channel)
                } else {
                    byId[channel.channelId] = channel
                }
            }
        }
        return byId.values.sorted { $0.channelId < $1.channelId }
    }

    private func performRepairPlaceholderChannelsFromCloud() async throws -> Int {
        guard await transport.checkAccountAvailability() else { return 0 }
        let cloudChannels = await transport.loadMergedChannelCatalog()
        return try await performRepairPlaceholderChannels(using: cloudChannels)
    }

    private func performRepairPlaceholderChannels(using cloudChannels: [Channel]) async throws -> Int {
        guard !cloudChannels.isEmpty else { return 0 }

        let localChannels = try await store.fetchAllChannels()
        let localById = Dictionary(uniqueKeysWithValues: localChannels.map { ($0.channelId, $0) })

        var toUpsert: [Channel] = []
        for remoteCh in cloudChannels {
            guard !Self.isPlaceholderChannelTitle(remoteCh.title, channelId: remoteCh.channelId) else {
                continue
            }
            if let existing = localById[remoteCh.channelId] {
                let needsTitleRepair = Self.isPlaceholderChannelTitle(existing.title, channelId: existing.channelId)
                let needsHandleRepair = (existing.handle?.isEmpty ?? true) && (remoteCh.handle?.isEmpty == false)
                let needsThumbRepair = (existing.thumbnailURL?.isEmpty ?? true) && (remoteCh.thumbnailURL?.isEmpty == false)
                guard needsTitleRepair || needsHandleRepair || needsThumbRepair else {
                    continue
                }
                var repaired = existing
                if needsTitleRepair {
                    repaired.title = remoteCh.title
                }
                if needsHandleRepair {
                    repaired.handle = remoteCh.handle
                }
                if needsThumbRepair {
                    repaired.thumbnailURL = remoteCh.thumbnailURL
                }
                if repaired != existing {
                    toUpsert.append(repaired)
                }
            }
        }
        if !toUpsert.isEmpty {
            try await store.upsertChannels(toUpsert)
        }
        return toUpsert.count
    }

    private func performApplyLatestRemoteSnapshot(
        now: Int?,
        preferRemote: Bool,
        preservingActiveThemeId: String?,
        preservingActiveVideoId: String?
    ) async throws -> GuideSnapshotApplyOutcome {
        guard await transport.checkAccountAvailability() else {
            return .skipped(.cloudUnavailable)
        }

        // Read `guide-snapshots/` ONCE and reuse the loaded snapshots for both placeholder-channel
        // repair and newest-snapshot selection (eliminating duplicate directory scans & JSON decodes).
        let allSnapshots = await transport.loadAllGuideSnapshots()
        let mergedCloudChannels = Self.mergeChannelsFromSnapshots(allSnapshots)
        _ = try? await performRepairPlaceholderChannels(using: mergedCloudChannels)

        let currentNow = now ?? clock.nowUnix
        let ownDeviceId = await transport.currentDeviceId()

        let peerSnapshot = Self.selectNewestSnapshot(from: allSnapshots, excludingDeviceId: ownDeviceId)
        let candidateSnapshot: CloudGuideSnapshot?
        if let peerSnapshot,
           peerSnapshot.horizonEnd > currentNow
        {
            candidateSnapshot = peerSnapshot
        } else if preferRemote {
            candidateSnapshot = Self.selectNewestSnapshot(from: allSnapshots, excludingDeviceId: nil)
        } else {
            candidateSnapshot = peerSnapshot
        }

        guard let snapshot = candidateSnapshot else {
            return .skipped(.noRemoteSnapshot)
        }

        guard snapshot.schemaVersion >= 1,
              snapshot.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion else {
            return .skipped(.noRemoteSnapshot)
        }

        if !preferRemote && snapshot.deviceId == ownDeviceId {
            return .skipped(.ownDeviceSnapshot)
        }

        guard snapshot.horizonEnd > currentNow, !snapshot.slots.isEmpty else {
            return .skipped(.expiredSnapshot)
        }

        let lastAppliedKey = await loadStringSetting(key: GuideSnapshotMetadataKey.lastAppliedKey)
        let lastAppliedAt = await loadIntSetting(key: GuideSnapshotMetadataKey.lastAppliedAt) ?? 0
        let persistedLocalMutationAt = await loadIntSetting(key: GuideSnapshotMetadataKey.lastLocalMutationAt) ?? 0
        let lastLocalMutationAt = max(persistedLocalMutationAt, latestLocalMutationAtInMemory)
        let seenRevisionsByDevice = await loadSeenRevisionsByDevice()

        if !preferRemote {
            if lastAppliedKey == snapshot.snapshotKey {
                return .skipped(.alreadyApplied)
            }
            let seenRevisionForPeer = seenRevisionsByDevice[snapshot.deviceId]
            if let seenRevisionForPeer, snapshot.revision <= seenRevisionForPeer {
                return .skipped(.alreadyApplied)
            }
            if snapshot.generatedAt <= lastLocalMutationAt {
                return .skipped(.supersededByLocalMutation)
            }
            // Clamp persisted `lastAppliedAt` against `currentNow + maxForwardClockSkewSec` so a
            // fast-clock peer cannot permanently freeze subsequent snapshots from accurate peers.
            // If the same peer publishes a strictly higher revision (e.g., after NTP clock fix),
            // allow it through as long as it is newer than local mutations.
            let effectiveLastAppliedAt = min(lastAppliedAt, currentNow + Self.maxForwardClockSkewSec)
            if seenRevisionForPeer == nil, snapshot.generatedAt <= effectiveLastAppliedAt {
                return .skipped(.supersededByLocalMutation)
            }
        }

        // 1. Load local state for FK-safe, non-destructive merge and local curation filtering.
        let localThemes = try await store.fetchAllThemes()
        let localThemesById = Dictionary(uniqueKeysWithValues: localThemes.map { ($0.themeId, $0) })
        guard !localThemesById.isEmpty else {
            return .skipped(.noEligibleSlotsForLocalThemes)
        }

        let localChannels = try await store.fetchAllChannels()
        let localChannelById = Dictionary(uniqueKeysWithValues: localChannels.map { ($0.channelId, $0) })
        let referencedVideoIds = Array(
            Set(snapshot.videos.map(\.videoId))
                .union(snapshot.slots.map(\.videoId))
                .union(snapshot.sponsorSegments.map(\.videoId))
        )
        let localVideos = try await store.fetchVideos(ids: referencedVideoIds)
        let localVideoById = Dictionary(uniqueKeysWithValues: localVideos.map { ($0.videoId, $0) })
        let slotVideoIds = Array(Set(snapshot.slots.map(\.videoId)))
        let watchHistoryByVideoId = try await store.fetchWatchHistory(videoIds: slotVideoIds)
        let settings = try await store.fetchCurationSettings()

        var excludedByTheme: [String: Set<String>] = [:]
        for exclusion in try await store.fetchAllThemeExclusions() {
            excludedByTheme[exclusion.themeId, default: []].insert(exclusion.channelId)
        }

        // 2. Non-destructive channel merge (replaces `UC...` FK placeholder titles with real names,
        // while never un-blocking locally blocked channels or erasing local RSS metadata).
        var channelsToUpsert: [Channel] = []
        var mergedChannelById = localChannelById
        for remoteCh in snapshot.channels {
            if let existing = localChannelById[remoteCh.channelId] {
                let merged = Self.mergeChannel(existing: existing, remote: remoteCh)
                if merged != existing {
                    channelsToUpsert.append(merged)
                }
                mergedChannelById[merged.channelId] = merged
            } else {
                var sanitized = remoteCh
                sanitized.isBlocked = false
                channelsToUpsert.append(sanitized)
                mergedChannelById[sanitized.channelId] = sanitized
            }
        }
        if !channelsToUpsert.isEmpty {
            try await store.upsertChannels(channelsToUpsert)
        }

        // 3. Non-destructive, FK-safe video merge using canonical `mergeVideo` (upgrades stubs,
        // preserves rich metadata, never resurrects locally dismissed/unavailable videos, and
        // sanitizes `discoveryThemeId` against `validThemeIds`).
        let validThemeIds = Set(localThemesById.keys)
        var videosToUpsert: [Video] = []
        var mergedVideoById = localVideoById
        for remoteVid in snapshot.videos {
            guard mergedChannelById[remoteVid.channelId] != nil else { continue }
            if let existing = localVideoById[remoteVid.videoId] {
                let merged = Self.mergeVideo(
                    existing: existing,
                    remote: remoteVid,
                    validThemeIds: validThemeIds
                )
                if merged != existing {
                    videosToUpsert.append(merged)
                }
                mergedVideoById[merged.videoId] = merged
            } else {
                var sanitizedRemote = remoteVid
                sanitizedRemote.discoveryThemeId = remoteVid.discoveryThemeId.flatMap { themeId in
                    validThemeIds.contains(themeId) ? themeId : nil
                }
                videosToUpsert.append(sanitizedRemote)
                mergedVideoById[sanitizedRemote.videoId] = sanitizedRemote
            }
        }
        if !videosToUpsert.isEmpty {
            try await store.upsertVideos(videosToUpsert)
        }

        // 4. Hydrate SponsorBlock segments for snapshot videos that have none cached locally.
        var segmentsMergedCount = 0
        if !snapshot.sponsorSegments.isEmpty {
            let groupedRemote = Dictionary(grouping: snapshot.sponsorSegments, by: \.videoId)
            let existingSegmentsMap = try await store.fetchSegments(forVideos: Array(groupedRemote.keys))
            for (videoId, remoteSegs) in groupedRemote {
                guard mergedVideoById[videoId] != nil else { continue }
                if (existingSegmentsMap[videoId] ?? []).isEmpty, !remoteSegs.isEmpty {
                    try await store.replaceSegments(forVideo: videoId, segments: remoteSegs)
                    segmentsMergedCount += remoteSegs.count
                }
            }
        }

        // 5. Filter snapshot slots against local themes, blocks, exclusions, and canonical watch history.
        var slotsByTheme: [String: [EPGSlot]] = [:]

        for slot in snapshot.slots {
            guard slot.endTime > currentNow else { continue }
            guard localThemesById[slot.themeId] != nil else { continue }
            guard let video = mergedVideoById[slot.videoId] else { continue }
            guard !video.isDismissed && !video.isUnavailable && !video.isLiveOrUpcoming else { continue }

            if let channel = mergedChannelById[video.channelId], channel.isBlocked {
                continue
            }
            if excludedByTheme[slot.themeId]?.contains(video.channelId) == true {
                continue
            }
            if settings.doNotReplayWatched,
               let history = watchHistoryByVideoId[video.videoId],
               history.isConsideredWatched(settings: settings)
            {
                continue
            }
            if slot.themeId != SpecialThemeIDs.watchLater {
                if settings.avoidLivestreamsAndReplays,
                   LivestreamFilter.isLivestreamOrReplay(video: video)
                {
                    continue
                }
                if settings.preferredVideoLanguage != .any,
                   !VideoLanguageFilter.matches(video: video, preferredLanguage: settings.preferredVideoLanguage)
                {
                    continue
                }
                let channel = mergedChannelById[video.channelId]
                if settings.filterSyntheticAndFakeStories,
                   channel?.isSubscribed != true,
                   SyntheticStoryFilter.isLikelySyntheticOrFakeStory(
                       video: video,
                       channelTitle: channel?.title,
                       theme: localThemesById[slot.themeId]
                   )
                {
                    continue
                }
            }

            slotsByTheme[slot.themeId, default: []].append(slot)
        }

        guard !slotsByTheme.isEmpty else {
            return .skipped(.noEligibleSlotsForLocalThemes)
        }

        // Re-check local mutation watermark immediately before mutating epg_schedule so any user
        // curation action that raced while this snapshot was loading from iCloud is never clobbered.
        if !preferRemote {
            let freshPersistedMutationAt = await loadIntSetting(key: GuideSnapshotMetadataKey.lastLocalMutationAt) ?? 0
            let freshLocalMutationAt = max(freshPersistedMutationAt, latestLocalMutationAtInMemory)
            if snapshot.generatedAt <= freshLocalMutationAt {
                return .skipped(.supersededByLocalMutation)
            }
        }

        // 6. Write slots per theme while preserving any currently-playing active slot mid-playback.
        var totalSlotsApplied = 0
        var themesUpdated = 0

        for (themeId, rawSlots) in slotsByTheme.sorted(by: { $0.key < $1.key }) {
            let sortedSlots = rawSlots.sorted { $0.startTime < $1.startTime }
            guard !sortedSlots.isEmpty else { continue }

            if let preservingThemeId = preservingActiveThemeId,
               let preservingVideoId = preservingActiveVideoId,
               preservingThemeId == themeId,
               let activeLocalSlot = (try? await store.fetchSlots(
                   forTheme: themeId,
                   from: currentNow - 86_400,
                   to: currentNow + 86_400
               ))?.first(where: { $0.videoId == preservingVideoId && $0.endTime > currentNow })
            {
                // Preserve the active slot and append non-overlapping remote upcoming slots after it.
                let upcomingRemote = sortedSlots.filter {
                    $0.videoId != activeLocalSlot.videoId && $0.startTime >= activeLocalSlot.endTime
                }
                try await store.replaceSlots(
                    forTheme: themeId,
                    fromStartTime: activeLocalSlot.endTime,
                    with: upcomingRemote
                )
                totalSlotsApplied += upcomingRemote.count
            } else {
                try await store.replaceAllSlots(forTheme: themeId, with: sortedSlots)
                totalSlotsApplied += sortedSlots.count
            }
            themesUpdated += 1
        }

        // 7. Persist applied snapshot watermarks (clamping remote `generatedAt` against
        // `currentNow + maxForwardClockSkewSec` and tracking per-peer revisions).
        let clampedAppliedAt = min(snapshot.generatedAt, currentNow + Self.maxForwardClockSkewSec)
        var updatedSeenRevisions = seenRevisionsByDevice
        updatedSeenRevisions[snapshot.deviceId] = max(
            updatedSeenRevisions[snapshot.deviceId] ?? 0,
            snapshot.revision
        )

        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastAppliedKey,
            valueJSON: snapshot.snapshotKey,
            updatedAt: currentNow
        )
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastAppliedAt,
            valueJSON: String(clampedAppliedAt),
            updatedAt: currentNow
        )
        try await saveSeenRevisionsByDevice(updatedSeenRevisions, updatedAt: currentNow)

        return GuideSnapshotApplyOutcome(
            applied: true,
            skipReason: nil,
            sourceDeviceId: snapshot.deviceId,
            generatedAt: snapshot.generatedAt,
            themesUpdated: themesUpdated,
            slotsApplied: totalSlotsApplied,
            channelsMerged: channelsToUpsert.count,
            videosMerged: videosToUpsert.count,
            sponsorSegmentsMerged: segmentsMergedCount
        )
    }

    // MARK: - Internal Settings Helpers

    private func loadStringSetting(key: String) async -> String? {
        try? await store.fetchSetting(key: key)?.valueJSON
    }

    private func loadIntSetting(key: String) async -> Int? {
        guard let raw = try? await store.fetchSetting(key: key)?.valueJSON else {
            return nil
        }
        return Int(raw)
    }

    private func loadSeenRevisionsByDevice() async -> [String: UInt64] {
        guard let raw = try? await store.fetchSetting(key: GuideSnapshotMetadataKey.lastAppliedRevisionsByDevice)?.valueJSON,
              let data = raw.data(using: .utf8),
              let decoded = try? jsonDecoder.decode([String: UInt64].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveSeenRevisionsByDevice(_ map: [String: UInt64], updatedAt: Int) async throws {
        let data = try sortedJSONEncoder.encode(map)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_guide_snapshot_last_applied_revisions_by_device.")
        }
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastAppliedRevisionsByDevice,
            valueJSON: json,
            updatedAt: updatedAt
        )
    }

    private func loadCatalogSeenRevisionsByDevice() async -> [String: UInt64] {
        guard let raw = try? await store.fetchSetting(key: GuideSnapshotMetadataKey.seenCatalogRevisionsByDevice)?.valueJSON,
              let data = raw.data(using: .utf8),
              let decoded = try? jsonDecoder.decode([String: UInt64].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveCatalogSeenRevisionsByDevice(_ map: [String: UInt64], updatedAt: Int) async throws {
        let data = try sortedJSONEncoder.encode(map)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_media_catalog_seen_revisions_by_device.")
        }
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.seenCatalogRevisionsByDevice,
            valueJSON: json,
            updatedAt: updatedAt
        )
    }
}
