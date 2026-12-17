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

// MARK: - Snapshot Transport Protocol

/// Abstraction for per-device conflict-free Guide Snapshot persistence (iCloud Drive / tests).
public protocol GuideSnapshotTransporting: Sendable {
    func currentDeviceId() async -> String
    func checkAccountAvailability() async -> Bool
    func saveGuideSnapshot(_ snapshot: CloudGuideSnapshot) async throws
    func loadLatestGuideSnapshot(excludingOwnDevice: Bool) async -> CloudGuideSnapshot?
    func loadMergedChannelCatalog() async -> [Channel]
}

public extension GuideSnapshotTransporting {
    func loadMergedChannelCatalog() async -> [Channel] {
        guard let latest = await loadLatestGuideSnapshot(excludingOwnDevice: false) else {
            return []
        }
        return latest.channels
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

    private var localPublishRevision: UInt64 = 0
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
    /// block channel, rebuild guide) so older remote snapshots from another Mac cannot overwrite
    /// this device's newer schedule.
    public func recordLocalScheduleMutation(at timestamp: Int? = nil) async {
        await runSerialized {
            await self.performRecordLocalScheduleMutation(at: timestamp)
        }
    }

    private func performRecordLocalScheduleMutation(at timestamp: Int?) async {
        let ts = timestamp ?? clock.nowUnix
        let existing = await loadIntSetting(key: GuideSnapshotMetadataKey.lastLocalMutationAt) ?? 0
        let monotonicTs = max(ts, existing)
        try? await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastLocalMutationAt,
            valueJSON: String(monotonicTs),
            updatedAt: monotonicTs
        )
    }

    /// Captures the live & upcoming EPG schedule (`endTime > now`) together with its referenced
    /// channels, videos, and SponsorBlock segments, and publishes it to this device's isolated
    /// iCloud Drive snapshot file.
    ///
    /// Never publishes an empty snapshot so a newly installed Mac cannot clobber a populated Mac.
    @discardableResult
    public func publishCurrentGuideSnapshot(now: Int? = nil) async throws -> CloudGuideSnapshot? {
        try await runSerialized {
            try await self.performPublishCurrentGuideSnapshot(now: now)
        }
    }

    private func performPublishCurrentGuideSnapshot(now: Int?) async throws -> CloudGuideSnapshot? {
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
        let deviceId = await transport.currentDeviceId()
        localPublishRevision += 1

        let snapshot = CloudGuideSnapshot(
            schemaVersion: CloudGuideSnapshot.currentSchemaVersion,
            deviceId: deviceId,
            revision: localPublishRevision,
            generatedAt: currentNow,
            horizonEnd: maxEndTime,
            activeThemeIds: activeThemes.map(\.themeId),
            channels: referencedChannels,
            videos: referencedVideos.sorted { $0.videoId < $1.videoId },
            slots: validSlots.sorted { lhs, rhs in
                if lhs.themeId != rhs.themeId { return lhs.themeId < rhs.themeId }
                if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
                return lhs.videoId < rhs.videoId
            },
            sponsorSegments: flatSegments
        )

        try await transport.saveGuideSnapshot(snapshot)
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

    /// Merges remote channel metadata into a local channel row without ever un-blocking locally
    /// blocked channels, erasing local RSS metadata, or keeping a `UC...` UID placeholder when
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
            isSubscribed: existing.isSubscribed || remote.isSubscribed,
            isBlocked: existing.isBlocked || remote.isBlocked,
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

    private func performRepairPlaceholderChannelsFromCloud() async throws -> Int {
        guard await transport.checkAccountAvailability() else { return 0 }
        let cloudChannels = await transport.loadMergedChannelCatalog()
        guard !cloudChannels.isEmpty else { return 0 }

        let localChannels = try await store.fetchAllChannels()
        let localById = Dictionary(uniqueKeysWithValues: localChannels.map { ($0.channelId, $0) })

        var toUpsert: [Channel] = []
        for remoteCh in cloudChannels {
            guard !Self.isPlaceholderChannelTitle(remoteCh.title, channelId: remoteCh.channelId) else {
                continue
            }
            if let existing = localById[remoteCh.channelId] {
                let merged = Self.mergeChannel(existing: existing, remote: remoteCh)
                if merged != existing {
                    toUpsert.append(merged)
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

        // Always heal any local `UC...` placeholder channel rows from peer cloud catalogs first,
        // even if the schedule slots themselves are already applied or superseded.
        _ = try? await performRepairPlaceholderChannelsFromCloud()

        let currentNow = now ?? clock.nowUnix
        let ownDeviceId = await transport.currentDeviceId()

        let peerSnapshot = await transport.loadLatestGuideSnapshot(excludingOwnDevice: true)
        let candidateSnapshot: CloudGuideSnapshot?
        if let peerSnapshot,
           peerSnapshot.schemaVersion >= 1,
           peerSnapshot.schemaVersion <= CloudGuideSnapshot.currentSchemaVersion,
           peerSnapshot.horizonEnd > currentNow,
           !peerSnapshot.slots.isEmpty
        {
            candidateSnapshot = peerSnapshot
        } else if preferRemote {
            candidateSnapshot = await transport.loadLatestGuideSnapshot(excludingOwnDevice: false)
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
        let lastLocalMutationAt = await loadIntSetting(key: GuideSnapshotMetadataKey.lastLocalMutationAt) ?? 0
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
        let watchHistoryEntries = try await store.fetchAllWatchHistory()
        let watchHistoryByVideoId = Dictionary(uniqueKeysWithValues: watchHistoryEntries.map { ($0.videoId, $0) })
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
                channelsToUpsert.append(remoteCh)
                mergedChannelById[remoteCh.channelId] = remoteCh
            }
        }
        if !channelsToUpsert.isEmpty {
            try await store.upsertChannels(channelsToUpsert)
        }

        // 3. Non-destructive, FK-safe video merge (never resurrect locally dismissed/unavailable
        // videos, and sanitize `discoveryThemeId` against `localThemesById` so SQLite's
        // `videos(discovery_theme_id) REFERENCES themes(theme_id)` FK constraint never fails).
        var videosToUpsert: [Video] = []
        var mergedVideoById = localVideoById
        for remoteVid in snapshot.videos {
            guard mergedChannelById[remoteVid.channelId] != nil else { continue }
            let sanitizedRemoteDiscoveryThemeId: String? = remoteVid.discoveryThemeId.flatMap { themeId in
                localThemesById[themeId] != nil ? themeId : nil
            }
            if let existing = localVideoById[remoteVid.videoId] {
                let sanitizedExistingDiscoveryThemeId: String? = existing.discoveryThemeId.flatMap { themeId in
                    localThemesById[themeId] != nil ? themeId : nil
                }
                let merged = Video(
                    videoId: existing.videoId,
                    channelId: existing.channelId,
                    title: existing.title.isEmpty ? remoteVid.title : existing.title,
                    description: existing.description ?? remoteVid.description,
                    publishedAt: existing.publishedAt > 0 ? existing.publishedAt : remoteVid.publishedAt,
                    rawDurationSec: existing.rawDurationSec > 0 ? existing.rawDurationSec : remoteVid.rawDurationSec,
                    effectiveDurationSec: existing.effectiveDurationSec > 0 ? existing.effectiveDurationSec : remoteVid.effectiveDurationSec,
                    viewCount: max(existing.viewCount, remoteVid.viewCount),
                    likeCount: max(existing.likeCount, remoteVid.likeCount),
                    thumbnailURL: existing.thumbnailURL ?? remoteVid.thumbnailURL,
                    tags: existing.tags.isEmpty ? remoteVid.tags : existing.tags,
                    categoryId: existing.categoryId ?? remoteVid.categoryId,
                    isShort: existing.isShort || remoteVid.isShort,
                    isLiveOrUpcoming: existing.isLiveOrUpcoming,
                    isUnavailable: existing.isUnavailable || remoteVid.isUnavailable,
                    isDismissed: existing.isDismissed || remoteVid.isDismissed,
                    discoveryThemeId: sanitizedExistingDiscoveryThemeId ?? sanitizedRemoteDiscoveryThemeId,
                    fetchedAt: max(existing.fetchedAt, remoteVid.fetchedAt)
                )
                if merged != existing {
                    videosToUpsert.append(merged)
                }
                mergedVideoById[merged.videoId] = merged
            } else {
                var sanitizedRemote = remoteVid
                sanitizedRemote.discoveryThemeId = sanitizedRemoteDiscoveryThemeId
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

            slotsByTheme[slot.themeId, default: []].append(slot)
        }

        guard !slotsByTheme.isEmpty else {
            return .skipped(.noEligibleSlotsForLocalThemes)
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
              let decoded = try? JSONDecoder().decode([String: UInt64].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveSeenRevisionsByDevice(_ map: [String: UInt64], updatedAt: Int) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(map)
        guard let json = String(data: data, encoding: .utf8) else {
            throw DomainError.syncError("Failed to encode cloud_guide_snapshot_last_applied_revisions_by_device.")
        }
        try await store.saveSetting(
            key: GuideSnapshotMetadataKey.lastAppliedRevisionsByDevice,
            valueJSON: json,
            updatedAt: updatedAt
        )
    }
}
