import Foundation
import TubeGuideDomain

/// Parses YouTube public channel Atom XML feeds (`https://www.youtube.com/feeds/videos.xml?channel_id=<ID>`)
/// into `RSSVideoStub` values using Foundation's `XMLParser`.
public struct YouTubeAtomParser: Sendable {
    public init() {}

    /// Parses raw Atom XML bytes into an ordered array of `RSSVideoStub` entries.
    ///
    /// - Parameters:
    ///   - data: Raw UTF-8/XML payload returned by YouTube's Atom feed endpoint.
    ///   - fallbackChannelId: Optional channel ID used when an `<entry>` omits `<yt:channelId>`.
    /// - Returns: Parsed video stubs in feed order. Malformed individual entries are skipped gracefully.
    /// - Throws: `DomainError.decodingError` if `data` is empty, not well-formed XML, or not an Atom `<feed>`.
    public func parse(data: Data, fallbackChannelId: String? = nil) throws -> [RSSVideoStub] {
        guard !data.isEmpty else {
            throw DomainError.decodingError("Atom feed payload is empty.")
        }

        let delegate = AtomXMLParserDelegate(fallbackChannelId: fallbackChannelId)
        let (succeeded, xmlParserError): (Bool, Error?) = autoreleasepool {
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = false
            parser.shouldReportNamespacePrefixes = false
            parser.shouldResolveExternalEntities = false
            parser.delegate = delegate
            let ok = parser.parse()
            return (ok, parser.parserError)
        }
        if !succeeded {
            let reason = delegate.parseError?.localizedDescription
                ?? xmlParserError?.localizedDescription
                ?? "Unknown XML parsing failure."
            throw DomainError.decodingError("Invalid Atom XML: \(reason)")
        }

        if let parseError = delegate.parseError {
            throw DomainError.decodingError("Invalid Atom XML: \(parseError.localizedDescription)")
        }

        guard let rootElement = delegate.rootElementName else {
            throw DomainError.decodingError("Atom XML contained no root element.")
        }

        guard Self.isFeedElement(rootElement) else {
            throw DomainError.decodingError("Unexpected Atom XML root element '\(rootElement)'.")
        }

        return delegate.entries
    }

    private static func isFeedElement(_ name: String) -> Bool {
        name == "feed" || name == "atom:feed"
    }
}

// MARK: - XMLParserDelegate Implementation

private final class AtomXMLParserDelegate: NSObject, XMLParserDelegate {
    private struct EntryBuilder {
        var videoId: String?
        var atomId: String?
        var channelId: String?
        var title: String?
        var mediaTitle: String?
        var publishedRaw: String?
        var thumbnailURL: String?
        var description: String?
    }

    private let fallbackChannelId: String?
    private let fractionalDateFormatter: ISO8601DateFormatter
    private let standardDateFormatter: ISO8601DateFormatter

    private(set) var rootElementName: String?
    private(set) var entries: [RSSVideoStub] = []
    private(set) var parseError: Error?

    private var feedChannelId: String?
    private var elementStack: [String] = []
    private var currentEntry: EntryBuilder?
    private var currentText: String = ""
    private var isCapturingText: Bool = false

    init(fallbackChannelId: String?) {
        self.fallbackChannelId = Self.nonEmptyTrimmed(fallbackChannelId)

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.fractionalDateFormatter = fractional

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        self.standardDateFormatter = standard

        super.init()
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if rootElementName == nil {
            rootElementName = elementName
        }

        let parent = elementStack.last
        elementStack.append(elementName)
        currentText.removeAll(keepingCapacity: true)
        isCapturingText = false

        if Self.isEntryElement(elementName), currentEntry == nil, let parent, Self.isFeedElement(parent) {
            currentEntry = EntryBuilder()
            return
        }

        if currentEntry != nil, elementName == "media:thumbnail" {
            if currentEntry?.thumbnailURL == nil,
               let url = Self.nonEmptyTrimmed(attributeDict["url"])
            {
                currentEntry?.thumbnailURL = url
            }
            return
        }

        isCapturingText = shouldCaptureText(elementName: elementName, parent: parent)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard isCapturingText else { return }
        currentText.append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard isCapturingText else { return }
        if let string = String(data: CDATABlock, encoding: .utf8) {
            currentText.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        defer {
            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
            currentText.removeAll(keepingCapacity: true)
            isCapturingText = false
        }

        let parent = elementStack.count >= 2 ? elementStack[elementStack.count - 2] : nil

        if currentEntry == nil {
            if elementName == "yt:channelId", let parent, Self.isFeedElement(parent) {
                feedChannelId = Self.nonEmptyTrimmed(currentText)
            }
            return
        }

        if Self.isEntryElement(elementName), let parent, Self.isFeedElement(parent) {
            if let builder = currentEntry, let stub = finalizeEntry(builder) {
                entries.append(stub)
            }
            currentEntry = nil
            return
        }

        switch elementName {
        case "yt:videoId":
            if let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.videoId = value
            }
        case "id", "atom:id":
            if let parent, Self.isEntryElement(parent), let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.atomId = value
            }
        case "yt:channelId":
            if let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.channelId = value
            }
        case "title", "atom:title":
            if let parent, Self.isEntryElement(parent), let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.title = value
            }
        case "media:title":
            if let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.mediaTitle = value
            }
        case "published", "atom:published":
            if let parent, Self.isEntryElement(parent), let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.publishedRaw = value
            }
        case "media:description":
            if let value = Self.nonEmptyTrimmed(currentText) {
                currentEntry?.description = value
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }

    func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) {
        self.parseError = validationError
    }

    private func shouldCaptureText(elementName: String, parent: String?) -> Bool {
        if currentEntry == nil {
            return elementName == "yt:channelId" && parent.map(Self.isFeedElement) == true
        }
        switch elementName {
        case "yt:videoId", "yt:channelId", "media:title", "media:description":
            return true
        case "id", "atom:id", "title", "atom:title", "published", "atom:published":
            return parent.map(Self.isEntryElement) == true
        default:
            return false
        }
    }

    private func finalizeEntry(_ builder: EntryBuilder) -> RSSVideoStub? {
        guard let videoId = resolvedVideoId(from: builder),
              let channelId = builder.channelId ?? fallbackChannelId ?? feedChannelId,
              let title = builder.title ?? builder.mediaTitle,
              let publishedRaw = builder.publishedRaw,
              let publishedAt = parseISO8601Unix(publishedRaw)
        else {
            return nil
        }

        return RSSVideoStub(
            videoId: videoId,
            channelId: channelId,
            title: title,
            publishedAt: publishedAt,
            thumbnailURL: builder.thumbnailURL,
            description: builder.description
        )
    }

    private func resolvedVideoId(from builder: EntryBuilder) -> String? {
        if let videoId = builder.videoId, !videoId.isEmpty {
            return videoId
        }
        guard let atomId = builder.atomId else { return nil }
        let prefix = "yt:video:"
        guard atomId.hasPrefix(prefix) else { return nil }
        let extracted = String(atomId.dropFirst(prefix.count))
        return Self.nonEmptyTrimmed(extracted)
    }

    private func parseISO8601Unix(_ value: String) -> Int? {
        if value.contains(".") {
            if let date = fractionalDateFormatter.date(from: value) {
                return Int(date.timeIntervalSince1970)
            }
            if let date = standardDateFormatter.date(from: value) {
                return Int(date.timeIntervalSince1970)
            }
        } else {
            if let date = standardDateFormatter.date(from: value) {
                return Int(date.timeIntervalSince1970)
            }
            if let date = fractionalDateFormatter.date(from: value) {
                return Int(date.timeIntervalSince1970)
            }
        }
        return nil
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isFeedElement(_ name: String) -> Bool {
        name == "feed" || name == "atom:feed"
    }

    private static func isEntryElement(_ name: String) -> Bool {
        name == "entry" || name == "atom:entry"
    }
}
