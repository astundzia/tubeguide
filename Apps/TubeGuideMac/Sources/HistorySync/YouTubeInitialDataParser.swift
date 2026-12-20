import Foundation
import TubeGuideDomain

/// Rich parsed `/feed/history` entry carrying optional video title, creator metadata, and duration
/// extracted directly from YouTube's `ytInitialData` at zero API quota cost.
public struct ParsedHistoryItem: Sendable, Equatable {
    public let entry: WatchHistoryEntry
    public let title: String?
    public let channelId: String?
    public let channelTitle: String?
    public let rawDurationSec: Int?

    public init(
        entry: WatchHistoryEntry,
        title: String? = nil,
        channelId: String? = nil,
        channelTitle: String? = nil,
        rawDurationSec: Int? = nil
    ) {
        self.entry = entry
        self.title = title
        self.channelId = channelId
        self.channelTitle = channelTitle
        self.rawDurationSec = rawDurationSec
    }
}

/// Extracts and parses YouTube's `ytInitialData` payload from `/feed/history` HTML pages
/// or raw `JSON.stringify(window.ytInitialData)` output into `WatchHistoryEntry` values.
public struct YouTubeInitialDataParser: Sendable {
    private static let initialDataNeedle: [UInt8] = Array("ytInitialData".utf8)

    public init() {}

    /// Extracts the balanced JSON object assigned to `ytInitialData` from HTML
    /// (`var ytInitialData = {...};`, `window["ytInitialData"] = {...};`, `ytInitialData = {...};`)
    /// or validates and returns a direct raw JSON object payload.
    public func extractInitialDataJSON(from html: String) throws -> Data {
        try Self.extractInitialDataJSON(from: html)
    }

    /// Extracts the balanced JSON object assigned to `ytInitialData` from HTML
    /// (`var ytInitialData = {...};`, `window["ytInitialData"] = {...};`, `ytInitialData = {...};`)
    /// or validates and returns a direct raw JSON object payload.
    public static func extractInitialDataJSON(from html: String) throws -> Data {
        let bytes = Array(html.utf8)
        guard !bytes.isEmpty else {
            throw DomainError.decodingError("Empty input while extracting ytInitialData.")
        }

        var start = 0
        // Skip optional UTF-8 BOM.
        if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF {
            start = 3
        }
        start = skipWhitespace(in: bytes, from: start)

        guard start < bytes.count else {
            throw DomainError.decodingError("Whitespace-only input while extracting ytInitialData.")
        }

        // Support direct raw JSON object input (e.g. from JSON.stringify(window.ytInitialData)).
        if bytes[start] == 0x7B { // '{'
            guard let endIndex = scanBalancedJSONObject(in: bytes, startingAt: start) else {
                throw DomainError.decodingError("Unbalanced JSON object in direct ytInitialData input.")
            }
            let trailing = skipWhitespace(in: bytes, from: endIndex + 1)
            guard trailing == bytes.count else {
                throw DomainError.decodingError("Unexpected trailing characters after ytInitialData JSON object.")
            }
            let data = Data(bytes[start...endIndex])
            guard let object = try? JSONSerialization.jsonObject(with: data),
                  object is [String: Any]
            else {
                throw DomainError.decodingError("Direct ytInitialData input is not a valid JSON object.")
            }
            return data
        }

        var searchIndex = start
        var fallbackEmptyObject: Data?
        var sawMalformedCandidate = false

        while let matchIndex = findBytes(initialDataNeedle, in: bytes, from: searchIndex) {
            let afterNeedle = matchIndex + initialDataNeedle.count
            searchIndex = afterNeedle

            guard let afterIdentifier = matchAssignmentIdentifierEnd(
                in: bytes,
                matchStart: matchIndex,
                matchEnd: afterNeedle
            ) else {
                continue
            }

            var cursor = skipWhitespace(in: bytes, from: afterIdentifier)
            // Require single '=' assignment operator (not '==' or '===').
            guard cursor < bytes.count, bytes[cursor] == 0x3D else {
                continue
            }
            if cursor + 1 < bytes.count, bytes[cursor + 1] == 0x3D {
                continue
            }

            cursor = skipWhitespace(in: bytes, from: cursor + 1)
            guard cursor < bytes.count, bytes[cursor] == 0x7B else { // '{'
                continue
            }

            guard let endIndex = scanBalancedJSONObject(in: bytes, startingAt: cursor) else {
                sawMalformedCandidate = true
                continue
            }

            let candidateData = Data(bytes[cursor...endIndex])
            guard let parsed = try? JSONSerialization.jsonObject(with: candidateData) as? [String: Any] else {
                sawMalformedCandidate = true
                continue
            }

            if !parsed.isEmpty {
                return candidateData
            }
            if fallbackEmptyObject == nil {
                fallbackEmptyObject = candidateData
            }
        }

        if let fallbackEmptyObject {
            return fallbackEmptyObject
        }

        if sawMalformedCandidate {
            throw DomainError.decodingError("Found ytInitialData assignment, but its JSON object was unbalanced or invalid.")
        }
        throw DomainError.decodingError("Could not locate ytInitialData JSON assignment in HTML.")
    }

    /// Parses YouTube `/feed/history` watch history entries from raw `ytInitialData` JSON or full HTML.
    public func parseHistoryEntries(from htmlOrJSON: String, syncedAt: Int) throws -> [WatchHistoryEntry] {
        try Self.parseHistoryEntries(from: htmlOrJSON, syncedAt: syncedAt)
    }

    /// Parses YouTube `/feed/history` watch history items including zero-quota titles and creator metadata.
    public func parseHistoryItems(from htmlOrJSON: String, syncedAt: Int) throws -> [ParsedHistoryItem] {
        try Self.parseHistoryItems(from: htmlOrJSON, syncedAt: syncedAt)
    }

    /// Parses YouTube `/feed/history` watch history entries from raw `ytInitialData` JSON or full HTML.
    public static func parseHistoryEntries(from htmlOrJSON: String, syncedAt: Int) throws -> [WatchHistoryEntry] {
        try parseHistoryItems(from: htmlOrJSON, syncedAt: syncedAt).map(\.entry)
    }

    /// Parses YouTube `/feed/history` watch history items including zero-quota titles and creator metadata.
    public static func parseHistoryItems(from htmlOrJSON: String, syncedAt: Int) throws -> [ParsedHistoryItem] {
        let jsonData = try extractInitialDataJSON(from: htmlOrJSON)
        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: jsonData)
        } catch {
            throw DomainError.decodingError("Failed to parse ytInitialData JSON: \(error.localizedDescription)")
        }

        guard let root = parsedObject as? [String: Any] else {
            throw DomainError.decodingError("ytInitialData root value must be a JSON object.")
        }

        var collected: [ParsedHistoryItem] = []
        if root["contents"] != nil || root["onResponseReceivedActions"] != nil {
            if let contents = root["contents"] {
                traverseNode(contents, syncedAt: syncedAt, into: &collected)
            }
            if let actions = root["onResponseReceivedActions"] {
                traverseNode(actions, syncedAt: syncedAt, into: &collected)
            }
        } else {
            traverseNode(root, syncedAt: syncedAt, into: &collected)
        }

        return deduplicateItems(collected)
    }

    // MARK: - Duration & Video ID Helpers

    /// Parses a YouTube display timestamp (`MM:SS` or `HH:MM:SS`) into total seconds.
    internal static func parseDurationSeconds(from rawText: String) -> Int? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var numericParts: [Int] = []
        numericParts.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty, part.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
                  let value = Int(part)
            else {
                return nil
            }
            numericParts.append(value)
        }

        if numericParts.count == 2 {
            let minutes = numericParts[0]
            let seconds = numericParts[1]
            guard seconds < 60 else { return nil }
            let (mSec, overflow1) = minutes.multipliedReportingOverflow(by: 60)
            guard !overflow1 else { return nil }
            let (total, overflow2) = mSec.addingReportingOverflow(seconds)
            return overflow2 ? nil : total
        } else {
            let hours = numericParts[0]
            let minutes = numericParts[1]
            let seconds = numericParts[2]
            guard minutes < 60, seconds < 60 else { return nil }
            let (hSec, overflow1) = hours.multipliedReportingOverflow(by: 3600)
            guard !overflow1 else { return nil }
            let (mSec, overflow2) = minutes.multipliedReportingOverflow(by: 60)
            guard !overflow2 else { return nil }
            let (hm, overflow3) = hSec.addingReportingOverflow(mSec)
            guard !overflow3 else { return nil }
            let (total, overflow4) = hm.addingReportingOverflow(seconds)
            return overflow4 ? nil : total
        }
    }

    /// Validates that a candidate YouTube video ID is non-empty, <= 64 bytes,
    /// and contains only ASCII alphanumerics, hyphens (`-`), or underscores (`_`).
    internal static func isValidVideoID(_ candidate: String) -> Bool {
        guard !candidate.isEmpty, candidate.utf8.count <= 64 else {
            return false
        }
        for byte in candidate.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isUpper = byte >= 0x41 && byte <= 0x5A
            let isLower = byte >= 0x61 && byte <= 0x7A
            let isAllowedSymbol = byte == 0x2D || byte == 0x5F // '-' or '_'
            if !(isDigit || isUpper || isLower || isAllowedSymbol) {
                return false
            }
        }
        return true
    }

    // MARK: - Recursive Traversal & Renderer Extraction

    private static func traverseNode(
        _ node: Any,
        syncedAt: Int,
        into results: inout [ParsedHistoryItem]
    ) {
        if let array = node as? [Any] {
            for element in array {
                traverseNode(element, syncedAt: syncedAt, into: &results)
            }
            return
        }

        guard let dict = node as? [String: Any] else {
            return
        }

        var handledKeys: Set<String> = []

        if let videoRenderer = dict["videoRenderer"] as? [String: Any] {
            handledKeys.insert("videoRenderer")
            if let item = parseStandardVideoRenderer(videoRenderer, syncedAt: syncedAt) {
                results.append(item)
            }
        }

        if let compactRenderer = dict["compactVideoRenderer"] as? [String: Any] {
            handledKeys.insert("compactVideoRenderer")
            if let item = parseStandardVideoRenderer(compactRenderer, syncedAt: syncedAt) {
                results.append(item)
            }
        }

        if let lockup = dict["lockupViewModel"] as? [String: Any] {
            handledKeys.insert("lockupViewModel")
            if let item = parseLockupViewModel(lockup, syncedAt: syncedAt) {
                results.append(item)
            }
        }

        for key in dict.keys.sorted() where !handledKeys.contains(key) {
            if let child = dict[key] {
                traverseNode(child, syncedAt: syncedAt, into: &results)
            }
        }
    }

    private static func parseStandardVideoRenderer(
        _ renderer: [String: Any],
        syncedAt: Int
    ) -> ParsedHistoryItem? {
        guard let videoId = renderer["videoId"] as? String,
              isValidVideoID(videoId)
        else {
            return nil
        }

        let isDomMissingProgress = (renderer["tgDomFallbackMissingProgress"] as? Bool) == true
        let percentWatched = extractResumePercent(fromOverlays: renderer["thumbnailOverlays"])
            ?? (isDomMissingProgress ? 0 : 100)
        let totalDurationSec = extractDurationSeconds(fromStandardRenderer: renderer)
        let progressSec = computeProgressSeconds(totalSeconds: totalDurationSec, percentWatched: percentWatched)
        let title = extractDisplayText(from: renderer["title"])
        let (channelId, channelTitle) = extractStandardChannelInfo(from: renderer)

        let entry = WatchHistoryEntry(
            videoId: videoId,
            watchedAt: syncedAt,
            progressSec: progressSec,
            percentWatched: percentWatched,
            allowReplay: false,
            source: .ytHistorySync
        )
        return ParsedHistoryItem(
            entry: entry,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            rawDurationSec: totalDurationSec
        )
    }

    private static func parseLockupViewModel(
        _ lockup: [String: Any],
        syncedAt: Int
    ) -> ParsedHistoryItem? {
        if let contentType = lockup["contentType"] as? String {
            let upper = contentType.uppercased()
            guard upper.contains("VIDEO") || upper.contains("CLIP") else {
                return nil
            }
        }

        guard let videoId = extractLockupVideoID(from: lockup),
              isValidVideoID(videoId)
        else {
            return nil
        }

        let percentWatched = extractResumePercent(fromOverlays: lockup["thumbnailOverlays"])
            ?? findLockupProgressPercent(in: lockup["contentImage"])
            ?? 100

        let totalDurationSec = extractDurationSeconds(fromStandardRenderer: lockup)
            ?? findLockupDurationSeconds(in: lockup["contentImage"])
        let progressSec = computeProgressSeconds(totalSeconds: totalDurationSec, percentWatched: percentWatched)
        let (title, channelId, channelTitle) = extractLockupMetadata(from: lockup)

        let entry = WatchHistoryEntry(
            videoId: videoId,
            watchedAt: syncedAt,
            progressSec: progressSec,
            percentWatched: percentWatched,
            allowReplay: false,
            source: .ytHistorySync
        )
        return ParsedHistoryItem(
            entry: entry,
            title: title,
            channelId: channelId,
            channelTitle: channelTitle,
            rawDurationSec: totalDurationSec
        )
    }

    private static func extractDisplayText(from value: Any?) -> String? {
        guard let dict = value as? [String: Any] else {
            if let str = value as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        if let simple = dict["simpleText"] as? String {
            let trimmed = simple.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let content = dict["content"] as? String {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            let joined = runs.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty { return joined }
        }
        return nil
    }

    private static func extractStandardChannelInfo(from renderer: [String: Any]) -> (String?, String?) {
        let candidates: [Any?] = [
            renderer["ownerText"],
            renderer["longBylineText"],
            renderer["shortBylineText"]
        ]
        for candidate in candidates {
            guard let dict = candidate as? [String: Any] else { continue }
            let title = extractDisplayText(from: dict)
            var channelId: String?
            if let runs = dict["runs"] as? [[String: Any]] {
                for run in runs {
                    if let nav = run["navigationEndpoint"] as? [String: Any],
                       let browse = nav["browseEndpoint"] as? [String: Any],
                       let browseId = browse["browseId"] as? String,
                       !browseId.isEmpty {
                        channelId = browseId
                        break
                    }
                }
            }
            if title != nil || channelId != nil {
                return (channelId, title)
            }
        }
        return (nil, nil)
    }

    private static func extractLockupMetadata(from lockup: [String: Any]) -> (title: String?, channelId: String?, channelTitle: String?) {
        guard let metadata = lockup["metadata"] as? [String: Any],
              let lockupMeta = metadata["lockupMetadataViewModel"] as? [String: Any]
        else {
            return (extractDisplayText(from: lockup["title"]), nil, nil)
        }

        let title = extractDisplayText(from: lockupMeta["title"])
        var channelTitle: String?
        var channelId: String?

        if let contentMeta = (lockupMeta["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any],
           let rows = contentMeta["metadataRows"] as? [[String: Any]],
           let firstRow = rows.first,
           let parts = firstRow["metadataParts"] as? [[String: Any]],
           let firstPart = parts.first
        {
            channelTitle = extractDisplayText(from: firstPart["text"])
        }

        if let image = lockupMeta["image"] as? [String: Any],
           let avatar = image["decoratedAvatarViewModel"] as? [String: Any],
           let ctx = avatar["rendererContext"] as? [String: Any],
           let cmdCtx = ctx["commandContext"] as? [String: Any],
           let onTap = cmdCtx["onTap"] as? [String: Any],
           let inner = onTap["innertubeCommand"] as? [String: Any],
           let browse = inner["browseEndpoint"] as? [String: Any],
           let browseId = browse["browseId"] as? String,
           !browseId.isEmpty
        {
            channelId = browseId
        }

        return (title, channelId, channelTitle)
    }

    private static func deduplicateItems(_ items: [ParsedHistoryItem]) -> [ParsedHistoryItem] {
        var indexByVideoId: [String: Int] = [:]
        var deduped: [ParsedHistoryItem] = []
        deduped.reserveCapacity(items.count)

        for item in items {
            let vid = item.entry.videoId
            if let existingIndex = indexByVideoId[vid] {
                let current = deduped[existingIndex]
                let bestEntry: WatchHistoryEntry
                if item.entry.percentWatched > current.entry.percentWatched
                    || (item.entry.percentWatched == current.entry.percentWatched && item.entry.progressSec > current.entry.progressSec)
                {
                    bestEntry = item.entry
                } else {
                    bestEntry = current.entry
                }
                deduped[existingIndex] = ParsedHistoryItem(
                    entry: bestEntry,
                    title: current.title ?? item.title,
                    channelId: current.channelId ?? item.channelId,
                    channelTitle: current.channelTitle ?? item.channelTitle,
                    rawDurationSec: current.rawDurationSec ?? item.rawDurationSec
                )
            } else {
                indexByVideoId[vid] = deduped.count
                deduped.append(item)
            }
        }
        return deduped
    }

    private static func extractLockupVideoID(from lockup: [String: Any]) -> String? {
        if let direct = lockup["videoId"] as? String, isValidVideoID(direct) {
            return direct
        }
        if let contentId = lockup["contentId"] as? String, isValidVideoID(contentId) {
            return contentId
        }
        if let rendererContext = lockup["rendererContext"] as? [String: Any],
           let commandContext = rendererContext["commandContext"] as? [String: Any],
           let onTap = commandContext["onTap"] as? [String: Any],
           let innertubeCommand = onTap["innertubeCommand"] as? [String: Any],
           let watchEndpoint = innertubeCommand["watchEndpoint"] as? [String: Any],
           let endpointVideoId = watchEndpoint["videoId"] as? String,
           isValidVideoID(endpointVideoId)
        {
            return endpointVideoId
        }
        return nil
    }

    private static func extractResumePercent(fromOverlays overlaysAny: Any?) -> Int? {
        guard let overlays = overlaysAny as? [[String: Any]] else {
            return nil
        }
        for overlay in overlays {
            if let resumeRenderer = overlay["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any],
               let percent = extractClampedPercent(resumeRenderer["percentDurationWatched"])
            {
                return percent
            }
        }
        return nil
    }

    private static func findLockupProgressPercent(in node: Any?) -> Int? {
        guard let node else { return nil }
        if let array = node as? [Any] {
            for element in array {
                if let found = findLockupProgressPercent(in: element) {
                    return found
                }
            }
            return nil
        }
        guard let dict = node as? [String: Any] else { return nil }

        if let progressBar = dict["thumbnailOverlayProgressBarViewModel"] as? [String: Any],
           let percent = extractClampedPercent(progressBar["startPercent"])
        {
            return percent
        }
        if let resume = dict["thumbnailOverlayResumePlaybackRenderer"] as? [String: Any],
           let percent = extractClampedPercent(resume["percentDurationWatched"])
        {
            return percent
        }

        for key in dict.keys.sorted() {
            if let found = findLockupProgressPercent(in: dict[key]) {
                return found
            }
        }
        return nil
    }

    private static func extractDurationSeconds(fromStandardRenderer renderer: [String: Any]) -> Int? {
        if let lengthText = extractText(from: renderer["lengthText"]),
           let parsed = parseDurationSeconds(from: lengthText)
        {
            return parsed
        }
        if let overlays = renderer["thumbnailOverlays"] as? [[String: Any]] {
            for overlay in overlays {
                if let timeStatus = overlay["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
                   let text = extractText(from: timeStatus["text"]),
                   let parsed = parseDurationSeconds(from: text)
                {
                    return parsed
                }
            }
        }
        return nil
    }

    private static func findLockupDurationSeconds(in node: Any?) -> Int? {
        guard let node else { return nil }
        if let array = node as? [Any] {
            for element in array {
                if let found = findLockupDurationSeconds(in: element) {
                    return found
                }
            }
            return nil
        }
        guard let dict = node as? [String: Any] else { return nil }

        if let badge = dict["thumbnailBadgeViewModel"] as? [String: Any],
           let text = extractText(from: badge["text"]),
           let parsed = parseDurationSeconds(from: text)
        {
            return parsed
        }
        if let timeStatus = dict["thumbnailOverlayTimeStatusRenderer"] as? [String: Any],
           let text = extractText(from: timeStatus["text"]),
           let parsed = parseDurationSeconds(from: text)
        {
            return parsed
        }

        for key in dict.keys.sorted() {
            if let found = findLockupDurationSeconds(in: dict[key]) {
                return found
            }
        }
        return nil
    }

    private static func extractText(from value: Any?) -> String? {
        if let string = value as? String {
            return string
        }
        guard let dict = value as? [String: Any] else {
            return nil
        }
        if let simpleText = dict["simpleText"] as? String {
            return simpleText
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            let combined = runs.compactMap { $0["text"] as? String }.joined()
            return combined.isEmpty ? nil : combined
        }
        return nil
    }

    private static func extractClampedPercent(_ value: Any?) -> Int? {
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return nil }
            if doubleValue <= 0 { return 0 }
            if doubleValue >= 100 { return 100 }
            return Int(doubleValue)
        }
        if let string = value as? String,
           let parsed = Int(string.trimmingCharacters(in: .whitespacesAndNewlines))
        {
            return min(100, max(0, parsed))
        }
        return nil
    }

    private static func computeProgressSeconds(totalSeconds: Int?, percentWatched: Int) -> Int {
        guard let totalSeconds, totalSeconds > 0 else { return 0 }
        return Int(Double(totalSeconds) * Double(percentWatched) / 100.0)
    }

    // MARK: - Low-Level UTF-8 Byte Scanner

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D // ' ', '\t', '\n', '\r'
    }

    private static func isJSIdentifierChar(_ byte: UInt8) -> Bool {
        let isDigit = byte >= 0x30 && byte <= 0x39
        let isUpper = byte >= 0x41 && byte <= 0x5A
        let isLower = byte >= 0x61 && byte <= 0x7A
        return isDigit || isUpper || isLower || byte == 0x5F || byte == 0x24 // '_' or '$'
    }

    private static func skipWhitespace(in bytes: [UInt8], from index: Int) -> Int {
        var idx = index
        while idx < bytes.count, isASCIIWhitespace(bytes[idx]) {
            idx += 1
        }
        return idx
    }

    private static func findBytes(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        let needleCount = needle.count
        guard needleCount > 0, start >= 0, haystack.count >= needleCount, start <= haystack.count - needleCount else {
            return nil
        }
        let firstByte = needle[0]
        let limit = haystack.count - needleCount
        var i = start
        while i <= limit {
            if haystack[i] == firstByte {
                var matched = true
                var j = 1
                while j < needleCount {
                    if haystack[i + j] != needle[j] {
                        matched = false
                        break
                    }
                    j += 1
                }
                if matched {
                    return i
                }
            }
            i += 1
        }
        return nil
    }

    /// Validates that a `ytInitialData` occurrence is either a standalone JS identifier
    /// (`var ytInitialData`, `window.ytInitialData`, `ytInitialData`) or a bracketed property
    /// (`window["ytInitialData"]`, `window['ytInitialData']`) and returns the byte index right
    /// after the identifier (or closing `]`).
    private static func matchAssignmentIdentifierEnd(
        in bytes: [UInt8],
        matchStart: Int,
        matchEnd: Int
    ) -> Int? {
        if matchStart >= 1, (bytes[matchStart - 1] == 0x22 || bytes[matchStart - 1] == 0x27) {
            let quote = bytes[matchStart - 1]
            guard matchEnd < bytes.count, bytes[matchEnd] == quote else {
                return nil
            }

            // Look backwards before the opening quote for '['.
            var left = matchStart - 2
            while left >= 0, isASCIIWhitespace(bytes[left]) {
                left -= 1
            }
            guard left >= 0, bytes[left] == 0x5B else { // '['
                return nil
            }

            // Look forwards after the closing quote for ']'.
            let right = skipWhitespace(in: bytes, from: matchEnd + 1)
            guard right < bytes.count, bytes[right] == 0x5D else { // ']'
                return nil
            }
            return right + 1
        }

        if matchStart > 0, isJSIdentifierChar(bytes[matchStart - 1]) {
            return nil
        }
        if matchEnd < bytes.count, isJSIdentifierChar(bytes[matchEnd]) {
            return nil
        }
        return matchEnd
    }

    /// Scans forward from a `{` byte to its matching `}`, accurately skipping nested objects
    /// and ignoring braces or escaped quotes inside JSON string literals.
    private static func scanBalancedJSONObject(in bytes: [UInt8], startingAt startIndex: Int) -> Int? {
        guard startIndex < bytes.count, bytes[startIndex] == 0x7B else { // '{'
            return nil
        }

        var depth = 0
        var inString = false
        var escaped = false
        var idx = startIndex

        while idx < bytes.count {
            let byte = bytes[idx]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
            } else {
                if byte == 0x22 { // '"'
                    inString = true
                } else if byte == 0x7B { // '{'
                    depth += 1
                } else if byte == 0x7D { // '}'
                    depth -= 1
                    if depth == 0 {
                        return idx
                    }
                }
            }
            idx += 1
        }

        return nil
    }
}
