import Foundation
import TubeGuideDomain

/// Streaming importer for Google Takeout `watch-history.json` archives.
///
/// Streams top-level JSON array objects in fixed-size chunks so multi-dozen-megabyte
/// Takeout exports can be seeded into `watch_history` without decoding the full array
/// into memory at once. Preserves existing user overrides (`allowReplay == true`) and
/// higher-priority `.local`, `.manual`, and `.tvos` watch history entries.
public struct GoogleTakeoutImporter: HistoryImporting, Sendable {
    private static let defaultChunkSize = 65_536

    public let store: any DatabaseStore
    public let batchSize: Int
    private let chunkSize: Int

    public init(store: any DatabaseStore, batchSize: Int = 500) {
        self.store = store
        self.batchSize = max(1, batchSize)
        self.chunkSize = Self.defaultChunkSize
    }

    internal init(store: any DatabaseStore, batchSize: Int = 500, chunkSize: Int) {
        self.store = store
        self.batchSize = max(1, batchSize)
        self.chunkSize = max(1, chunkSize)
    }

    public func importTakeoutJSON(from url: URL) async throws -> TakeoutImportSummary {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw DomainError.notFound("Takeout watch-history file not found at \(url.path).")
        }
        guard !isDirectory.boolValue else {
            throw DomainError.invalidInput("Takeout path is a directory, not a JSON file: \(url.path).")
        }

        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            let nsError = error as NSError
            let isMissingFile =
                (nsError.domain == NSCocoaErrorDomain &&
                    (nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError)) ||
                (nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT))
            if isMissingFile {
                throw DomainError.notFound("Takeout watch-history file not found at \(url.path).")
            }
            throw DomainError.invalidInput("Unable to open Takeout file at \(url.path): \(error.localizedDescription)")
        }
        defer {
            try? handle.close()
        }

        var session = ImportSession(store: store, batchSize: batchSize)

        while true {
            try Task.checkCancellation()
            let chunk: Data? = try autoreleasepool {
                do {
                    return try handle.read(upToCount: chunkSize)
                } catch {
                    throw DomainError.invalidInput("Unable to read Takeout file at \(url.path): \(error.localizedDescription)")
                }
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            try await session.processChunk(chunk)
        }

        return try await session.finalize()
    }

    public func importTakeoutJSON(data: Data) async throws -> TakeoutImportSummary {
        var session = ImportSession(store: store, batchSize: batchSize)

        var offset = data.startIndex
        while offset < data.endIndex {
            try Task.checkCancellation()
            let end = data.index(offset, offsetBy: chunkSize, limitedBy: data.endIndex) ?? data.endIndex
            try await session.processChunk(data[offset..<end])
            offset = end
        }

        return try await session.finalize()
    }
}

// MARK: - Internal Streaming Import Session

private struct RawTakeoutEntry: Decodable {
    struct Subtitle: Decodable {
        let name: String?
        let url: String?
    }

    let header: String?
    let title: String?
    let titleUrl: String?
    let time: String?
    let subtitles: [Subtitle]?
}

private struct TakeoutVideoMetadata {
    let title: String
    let channelId: String
    let channelTitle: String
    let watchedAt: Int
}

private struct ImportSession {
    private struct SeenVideoState {
        var latestWatchedAt: Int
        var evaluatedAgainstDB: Bool
        var importedInRun: Bool
    }

    private let store: any DatabaseStore
    private let batchSize: Int
    private let decoder = JSONDecoder()

    private var scanner = StreamingJSONArrayScanner()
    private var seenVideos: [String: SeenVideoState] = [:]
    private var pendingBatch: [String: Int] = [:]
    private var pendingMetadata: [String: TakeoutVideoMetadata] = [:]
    private var pendingOrder: [String] = []

    // Pre-fetched once per import session to eliminate O(N²) channel scans and N+1 watch_history queries.
    private var hasPreloadedStoreState: Bool = false
    private var existingWatchHistoryByVideoId: [String: WatchHistoryEntry] = [:]
    private var knownChannelIds: Set<String> = []
    private var cachedMetadataVideoIds: Set<String> = []

    private var totalEntries: Int = 0
    private var importedCount: Int = 0
    private var skippedDuplicates: Int = 0
    private var malformedCount: Int = 0

    init(store: any DatabaseStore, batchSize: Int) {
        self.store = store
        self.batchSize = batchSize
        self.pendingBatch.reserveCapacity(batchSize)
        self.pendingOrder.reserveCapacity(batchSize)
    }

    mutating func processChunk(_ chunk: Data) async throws {
        let elements: [StreamingJSONArrayScanner.ScannedElement] = try autoreleasepool {
            try scanner.feed(chunk)
        }
        var index = 0
        while index < elements.count {
            let needsFlush: Bool = try autoreleasepool {
                while index < elements.count {
                    let element = elements[index]
                    index += 1
                    if try handleElementSynchronously(element) {
                        return true
                    }
                }
                return false
            }
            if needsFlush {
                try await flushPendingBatch()
            }
        }
    }

    mutating func finalize() async throws -> TakeoutImportSummary {
        try scanner.finish()
        try await flushPendingBatch()
        return TakeoutImportSummary(
            totalEntries: totalEntries,
            importedCount: importedCount,
            skippedDuplicates: skippedDuplicates,
            malformedCount: malformedCount
        )
    }

    private mutating func handleElementSynchronously(_ element: StreamingJSONArrayScanner.ScannedElement) throws -> Bool {
        totalEntries += 1

        switch element.kind {
        case .other:
            // Validate that non-object array elements are still syntactically valid JSON.
            do {
                _ = try JSONSerialization.jsonObject(with: element.data, options: [.fragmentsAllowed])
            } catch {
                throw DomainError.decodingError("Invalid JSON element in Takeout array: \(error.localizedDescription)")
            }
            malformedCount += 1
            return false

        case .object:
            let rawEntry: RawTakeoutEntry
            do {
                rawEntry = try decoder.decode(RawTakeoutEntry.self, from: element.data)
            } catch let decodingError as DecodingError {
                switch decodingError {
                case .typeMismatch, .valueNotFound, .keyNotFound:
                    // Syntactically valid JSON object with incompatible Takeout field types.
                    malformedCount += 1
                    return false
                case .dataCorrupted(let context):
                    if !context.codingPath.isEmpty || Self.isStringEncodingOrSurrogateError(context) {
                        // Tolerate field-level Unicode/surrogate errors in a single entry title
                        // rather than aborting a multi-batch import mid-commit.
                        malformedCount += 1
                        return false
                    }
                    throw DomainError.decodingError("Invalid JSON object in Takeout array: \(context.debugDescription)")
                @unknown default:
                    throw DomainError.decodingError("Failed to decode Takeout JSON object: \(decodingError.localizedDescription)")
                }
            } catch {
                throw DomainError.decodingError("Failed to decode Takeout JSON object: \(error.localizedDescription)")
            }

            guard let titleUrl = rawEntry.titleUrl,
                  let videoId = YouTubeURLVideoIDExtractor.extractVideoID(from: titleUrl),
                  let rawTime = rawEntry.time,
                  let watchedAt = ISO8601TimestampParser.parseUnixSeconds(rawTime)
            else {
                malformedCount += 1
                return false
            }

            if !cachedMetadataVideoIds.contains(videoId),
               pendingMetadata[videoId] == nil,
               let metadata = Self.extractMetadata(from: rawEntry, watchedAt: watchedAt)
            {
                pendingMetadata[videoId] = metadata
            }

            if var seen = seenVideos[videoId] {
                skippedDuplicates += 1
                if watchedAt > seen.latestWatchedAt {
                    seen.latestWatchedAt = watchedAt
                    seenVideos[videoId] = seen
                    if pendingBatch[videoId] == nil {
                        pendingOrder.append(videoId)
                    }
                    pendingBatch[videoId] = watchedAt
                }
            } else {
                seenVideos[videoId] = SeenVideoState(
                    latestWatchedAt: watchedAt,
                    evaluatedAgainstDB: false,
                    importedInRun: false
                )
                pendingOrder.append(videoId)
                pendingBatch[videoId] = watchedAt
            }

            return pendingOrder.count >= batchSize || pendingMetadata.count >= batchSize
        }
    }

    private mutating func preloadStoreStateIfNeeded() async throws {
        guard !hasPreloadedStoreState else { return }

        let existingHistory = try await store.fetchAllWatchHistory()
        existingWatchHistoryByVideoId.reserveCapacity(existingHistory.count)
        for entry in existingHistory {
            existingWatchHistoryByVideoId[entry.videoId] = entry
        }

        let existingChannels = try await store.fetchAllChannels()
        knownChannelIds.reserveCapacity(existingChannels.count)
        for channel in existingChannels {
            knownChannelIds.insert(channel.channelId)
        }

        hasPreloadedStoreState = true
    }

    private mutating func flushPendingBatch() async throws {
        guard !pendingOrder.isEmpty || !pendingMetadata.isEmpty else { return }

        try await preloadStoreStateIfNeeded()

        if !pendingOrder.isEmpty {
            var entriesToUpsert: [WatchHistoryEntry] = []
            entriesToUpsert.reserveCapacity(pendingOrder.count)

            for videoId in pendingOrder {
                guard let candidateWatchedAt = pendingBatch[videoId],
                      var state = seenVideos[videoId]
                else {
                    continue
                }

                let existing = existingWatchHistoryByVideoId[videoId]
                let shouldWrite: Bool
                if let existing {
                    if Self.isProtected(existing) {
                        shouldWrite = false
                    } else {
                        shouldWrite = candidateWatchedAt > existing.watchedAt
                    }
                } else {
                    shouldWrite = true
                }

                if shouldWrite {
                    entriesToUpsert.append(
                        WatchHistoryEntry(
                            videoId: videoId,
                            watchedAt: candidateWatchedAt,
                            progressSec: 0,
                            percentWatched: 100,
                            allowReplay: false,
                            source: .takeout
                        )
                    )

                    if !state.evaluatedAgainstDB {
                        importedCount += 1
                    } else if !state.importedInRun {
                        // Previously counted as skipped when an earlier batch had an older timestamp
                        // than an existing unprotected record, now updated by a newer watch in this run.
                        skippedDuplicates -= 1
                        importedCount += 1
                    }
                    state.importedInRun = true
                } else if !state.evaluatedAgainstDB {
                    skippedDuplicates += 1
                }

                state.evaluatedAgainstDB = true
                seenVideos[videoId] = state
            }

            if !entriesToUpsert.isEmpty {
                try await store.upsertWatchHistoryBatch(entriesToUpsert)
                for entry in entriesToUpsert {
                    existingWatchHistoryByVideoId[entry.videoId] = entry
                }
            }
        }

        // Non-destructively cache video titles & creator names extracted from Takeout JSON (0 API calls)
        // so Watch History and Watch-History Theme Recommendations work offline immediately.
        if !pendingMetadata.isEmpty {
            let metaVideoIds = pendingMetadata.keys.filter { !cachedMetadataVideoIds.contains($0) }.sorted()
            if !metaVideoIds.isEmpty {
                let existingVideos = try await store.fetchVideos(ids: metaVideoIds)
                let existingVideoIds = Set(existingVideos.map(\.videoId))

                var channelsToInsert: [Channel] = []
                var videosToInsert: [Video] = []

                for videoId in metaVideoIds {
                    cachedMetadataVideoIds.insert(videoId)
                    guard !existingVideoIds.contains(videoId),
                          let meta = pendingMetadata[videoId]
                    else {
                        continue
                    }

                    if knownChannelIds.insert(meta.channelId).inserted {
                        channelsToInsert.append(
                            Channel(
                                channelId: meta.channelId,
                                title: meta.channelTitle,
                                isSubscribed: false
                            )
                        )
                    }
                    videosToInsert.append(
                        Video(
                            videoId: videoId,
                            channelId: meta.channelId,
                            title: meta.title,
                            publishedAt: meta.watchedAt,
                            rawDurationSec: 0,
                            effectiveDurationSec: 0,
                            fetchedAt: meta.watchedAt
                        )
                    )
                }

                if !channelsToInsert.isEmpty {
                    try await store.upsertChannels(channelsToInsert)
                }
                if !videosToInsert.isEmpty {
                    try await store.upsertVideos(videosToInsert)
                }
            }
        }

        pendingBatch.removeAll(keepingCapacity: true)
        pendingMetadata.removeAll(keepingCapacity: true)
        pendingOrder.removeAll(keepingCapacity: true)
    }

    private static func isStringEncodingOrSurrogateError(_ context: DecodingError.Context) -> Bool {
        let nsError = context.underlyingError as NSError?
        let debugUserInfo = (nsError?.userInfo[NSDebugDescriptionErrorKey] as? String) ?? ""
        let combined = [
            context.debugDescription,
            debugUserInfo,
            nsError?.localizedDescription ?? "",
            String(describing: context.underlyingError)
        ].joined(separator: " ").lowercased()
        return combined.contains("surrogate")
            || combined.contains("hex escape")
            || combined.contains("hex digit")
            || combined.contains("no low character")
            || combined.contains("no high character")
            || combined.contains("unicode")
            || combined.contains("utf-16")
            || combined.contains("utf-8")
            || combined.contains("invalid escape")
            || combined.contains("unable to convert")
    }

    private static func extractMetadata(from raw: RawTakeoutEntry, watchedAt: Int) -> TakeoutVideoMetadata? {
        guard var title = raw.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            return nil
        }
        if title.hasPrefix("Watched ") {
            title = String(title.dropFirst("Watched ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !title.isEmpty,
              !title.hasPrefix("https://"),
              title != "a video that has been removed"
        else {
            return nil
        }

        let subtitle = raw.subtitles?.first
        let resolvedChannelTitle: String
        if let channelTitle = subtitle?.name?.trimmingCharacters(in: .whitespacesAndNewlines),
           !channelTitle.isEmpty
        {
            resolvedChannelTitle = channelTitle
        } else {
            resolvedChannelTitle = "YouTube Creator"
        }
        let channelId = extractChannelID(from: subtitle?.url)
            ?? "takeout-ch-\(slugify(resolvedChannelTitle))"

        return TakeoutVideoMetadata(
            title: title,
            channelId: channelId,
            channelTitle: resolvedChannelTitle,
            watchedAt: watchedAt
        )
    }

    private static func extractChannelID(from urlString: String?) -> String? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        let components = url.pathComponents
        if let idx = components.firstIndex(of: "channel"), idx + 1 < components.count {
            let id = components[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty { return id }
        }
        return nil
    }

    private static func slugify(_ text: String) -> String {
        let lower = text.lowercased()
        let allowed = lower.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(allowed).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "unknown" : String(collapsed.prefix(48))
    }

    private static func isProtected(_ entry: WatchHistoryEntry) -> Bool {
        if entry.allowReplay {
            return true
        }
        switch entry.source {
        case .local, .manual, .tvos:
            return true
        case .takeout, .ytHistorySync:
            return false
        }
    }
}
