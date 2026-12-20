import Foundation
import TubeGuideDomain
#if os(tvOS) && canImport(TVServices)
import TVServices
#endif

/// Atomic JSON cache bridge between `TubeGuideTV` and the `TubeGuideTVTopShelf` extension
/// via the shared App Group (`group.com.astundzia.tubeguide`), avoiding SQLite cross-process
/// locking contention while keeping Apple TV Home Screen `ON NOW` cards up to date.
public struct TopShelfCacheBridge: Sendable {
    public static let maxCards: Int = 12

    public let appGroupIdentifier: String
    public let fileName: String
    private let customDirectoryURL: URL?

    public init(
        directoryURL: URL? = nil,
        appGroupIdentifier: String = TopShelfSnapshot.appGroupIdentifier,
        fileName: String = TopShelfSnapshot.snapshotFileName
    ) {
        self.customDirectoryURL = directoryURL
        self.appGroupIdentifier = appGroupIdentifier
        self.fileName = fileName
    }

    /// Resolves the target storage directory (custom injected directory for tests, or the
    /// shared App Group container in production tvOS builds).
    public func resolveDirectoryURL() -> URL? {
        if let customDirectoryURL {
            return customDirectoryURL
        }
        return FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        )
    }

    /// Full file URL to `topshelf-on-now-v1.json`, or `nil` when the App Group is unavailable.
    public var snapshotFileURL: URL? {
        resolveDirectoryURL()?.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Atomically encodes and writes `snapshot` to disk so the Top Shelf extension never reads
    /// a half-written JSON payload.
    public func saveSnapshot(_ snapshot: TopShelfSnapshot) throws {
        guard let directoryURL = resolveDirectoryURL() else {
            throw DomainError.persistenceError(
                "Shared App Group container '\(appGroupIdentifier)' is unavailable."
            )
        }
        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(snapshot)
            let targetURL = directoryURL.appendingPathComponent(fileName, isDirectory: false)
            try data.write(to: targetURL, options: [.atomic])
            notifyTopShelfContentDidChange()
        } catch let domainError as DomainError {
            throw domainError
        } catch {
            throw DomainError.persistenceError(
                "Failed to save Top Shelf snapshot: \(error.localizedDescription)"
            )
        }
    }

    /// Loads the latest persisted `TopShelfSnapshot`, returning `nil` if absent or unreadable.
    public func loadSnapshot() -> TopShelfSnapshot? {
        guard let fileURL = snapshotFileURL,
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            return try JSONDecoder().decode(TopShelfSnapshot.self, from: data)
        } catch {
            return nil
        }
    }

    /// Removes the persisted Top Shelf snapshot file if present (e.g. on Sign Out).
    public func clearSnapshot() throws {
        guard let fileURL = snapshotFileURL,
              FileManager.default.fileExists(atPath: fileURL.path)
        else {
            return
        }
        do {
            try FileManager.default.removeItem(at: fileURL)
            notifyTopShelfContentDidChange()
        } catch {
            throw DomainError.persistenceError(
                "Failed to clear Top Shelf snapshot: \(error.localizedDescription)"
            )
        }
    }

    /// Returns only currently airing (`endTime > now`) cards from `snapshot` when the snapshot
    /// itself is not stale (> 24h old), filtering out ended shows from the Home Screen shelf.
    public static func activeCards(
        in snapshot: TopShelfSnapshot,
        at now: Int,
        maxAgeSec: Int = 24 * 3600
    ) -> [TopShelfChannelCard] {
        guard now - snapshot.generatedAt <= maxAgeSec else {
            return []
        }
        return snapshot.cards.filter { $0.endTime > now }
    }

    private func notifyTopShelfContentDidChange() {
        #if os(tvOS) && canImport(TVServices)
        TVTopShelfContentProvider.topShelfContentDidChange()
        #endif
    }

    /// Builds a deterministic `TopShelfSnapshot` containing the live `ON NOW` slot per active
    /// theme ordered by `channelNumber` ascending, capped at 12 cards (`tubeguide://tune/ch/XX`).
    public func buildSnapshot(
        themes: [Theme],
        slotsByTheme: [String: [EnrichedEPGSlot]],
        now: Int
    ) -> TopShelfSnapshot {
        Self.buildSnapshot(themes: themes, slotsByTheme: slotsByTheme, now: now)
    }

    /// Convenience helper building and atomically persisting the `ON NOW` snapshot.
    @discardableResult
    public func buildAndSaveSnapshot(
        themes: [Theme],
        slotsByTheme: [String: [EnrichedEPGSlot]],
        now: Int
    ) throws -> TopShelfSnapshot {
        let snapshot = buildSnapshot(themes: themes, slotsByTheme: slotsByTheme, now: now)
        try saveSnapshot(snapshot)
        return snapshot
    }

    /// Pure deterministic snapshot builder (instance-independent for Top Shelf & tests).
    public static func buildSnapshot(
        themes: [Theme],
        slotsByTheme: [String: [EnrichedEPGSlot]],
        now: Int
    ) -> TopShelfSnapshot {
        let orderedActiveThemes = themes
            .filter(\.isActive)
            .sorted { lhs, rhs in
                if lhs.channelNumber != rhs.channelNumber {
                    return lhs.channelNumber < rhs.channelNumber
                }
                if lhs.sortOrder != rhs.sortOrder {
                    return lhs.sortOrder < rhs.sortOrder
                }
                return lhs.themeId < rhs.themeId
            }

        var cards: [TopShelfChannelCard] = []
        cards.reserveCapacity(min(maxCards, orderedActiveThemes.count))

        for theme in orderedActiveThemes {
            if cards.count >= maxCards {
                break
            }
            guard let themeSlots = slotsByTheme[theme.themeId], !themeSlots.isEmpty else {
                continue
            }
            guard let liveSlot = resolveOnNowSlot(in: themeSlots, at: now) else {
                continue
            }

            cards.append(
                TopShelfChannelCard(
                    themeId: theme.themeId,
                    channelNumber: theme.channelNumber,
                    themeName: theme.name,
                    themeColorHex: theme.colorHex,
                    videoId: liveSlot.video.videoId,
                    videoTitle: liveSlot.video.title,
                    creatorTitle: liveSlot.channel.title,
                    thumbnailURL: liveSlot.video.thumbnailURL,
                    startTime: liveSlot.slot.startTime,
                    endTime: liveSlot.slot.endTime
                )
            )
        }

        return TopShelfSnapshot(generatedAt: now, cards: cards)
    }

    private static func resolveOnNowSlot(
        in slots: [EnrichedEPGSlot],
        at now: Int
    ) -> EnrichedEPGSlot? {
        let sorted = slots.sorted { lhs, rhs in
            if lhs.slot.startTime != rhs.slot.startTime {
                return lhs.slot.startTime < rhs.slot.startTime
            }
            return lhs.video.videoId < rhs.video.videoId
        }

        if let airing = sorted.first(where: { $0.slot.isAiring(at: now) }) {
            return airing
        }
        if let upcoming = sorted.first(where: { $0.slot.endTime > now }) {
            return upcoming
        }
        return nil
    }
}
