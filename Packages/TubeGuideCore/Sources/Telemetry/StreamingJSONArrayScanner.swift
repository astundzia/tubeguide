import Foundation
import TubeGuideDomain

/// Incremental RFC 8259 byte scanner that streams elements out of a top-level JSON array
/// chunk-by-chunk without buffering or decoding the entire array into memory at once.
internal struct StreamingJSONArrayScanner: Sendable {
    internal enum ElementKind: Sendable, Equatable {
        case object
        case other
    }

    internal struct ScannedElement: Sendable {
        internal let data: Data
        internal let kind: ElementKind
    }

    private enum State: Sendable {
        case awaitingArrayStart
        case awaitingFirstElementOrEnd
        case awaitingNextElement
        case insideComposite(kind: ElementKind)
        case insideString
        case insidePrimitive
        case awaitingCommaOrEnd
        case finished
    }

    private static let maxNestingDepth = 128
    internal static let defaultMaxElementBytes = 1_048_576 // 1 MiB
    private static let maxRetainedBufferCapacity = 65_536
    private static let defaultBufferCapacity = 1024

    private let maxElementBytes: Int
    private var state: State = .awaitingArrayStart
    private var bomStage: UInt8 = 0 // 0 = initial, 1 = saw 0xEF, 2 = saw 0xEF 0xBB, 3 = past BOM
    private var elementBuffer: [UInt8] = []
    private var delimiterStack: [UInt8] = []
    private var inString: Bool = false
    private var escapeNext: Bool = false

    internal var elementBufferCapacityForTesting: Int {
        elementBuffer.capacity
    }

    internal init(maxElementBytes: Int = StreamingJSONArrayScanner.defaultMaxElementBytes) {
        self.maxElementBytes = max(1, maxElementBytes)
        self.elementBuffer.reserveCapacity(Self.defaultBufferCapacity)
        self.delimiterStack.reserveCapacity(8)
    }

    /// Feeds the next chunk of raw UTF-8 JSON bytes and returns any top-level array
    /// elements completed within this chunk.
    internal mutating func feed(_ chunk: Data) throws -> [ScannedElement] {
        var emitted: [ScannedElement] = []

        try chunk.withUnsafeBytes { rawBuffer in
            for byte in rawBuffer {
                try processByte(byte, emitted: &emitted)
            }
        }

        return emitted
    }

    /// Verifies that the streamed input formed a complete, properly closed top-level JSON array.
    internal func finish() throws {
        guard case .finished = state else {
            throw DomainError.decodingError("Truncated or incomplete top-level JSON array.")
        }
    }

    private mutating func processByte(_ byte: UInt8, emitted: inout [ScannedElement]) throws {
        // Optional UTF-8 BOM (EF BB BF) at the very start of the stream
        if bomStage < 3 {
            switch bomStage {
            case 0:
                if byte == 0xEF {
                    bomStage = 1
                    return
                }
                bomStage = 3
            case 1:
                guard byte == 0xBB else {
                    throw DomainError.decodingError("Invalid leading UTF-8 byte sequence in JSON input.")
                }
                bomStage = 2
                return
            case 2:
                guard byte == 0xBF else {
                    throw DomainError.decodingError("Invalid leading UTF-8 byte sequence in JSON input.")
                }
                bomStage = 3
                return
            default:
                break
            }
        }

        switch state {
        case .awaitingArrayStart:
            if Self.isWhitespace(byte) { return }
            guard byte == 0x5B else { // '['
                throw DomainError.decodingError("Expected top-level JSON array starting with '['.")
            }
            state = .awaitingFirstElementOrEnd

        case .awaitingFirstElementOrEnd:
            if Self.isWhitespace(byte) { return }
            if byte == 0x5D { // ']'
                state = .finished
                return
            }
            try beginElement(firstByte: byte)

        case .awaitingNextElement:
            if Self.isWhitespace(byte) { return }
            if byte == 0x5D { // ']'
                throw DomainError.decodingError("Unexpected trailing comma before ']' in JSON array.")
            }
            try beginElement(firstByte: byte)

        case .insideComposite(let kind):
            try appendToElementBuffer(byte)
            if inString {
                if escapeNext {
                    escapeNext = false
                } else if byte == 0x5C { // '\'
                    escapeNext = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
            } else {
                switch byte {
                case 0x22: // '"'
                    inString = true
                    escapeNext = false
                case 0x7B: // '{'
                    guard delimiterStack.count < Self.maxNestingDepth else {
                        throw DomainError.decodingError("JSON nesting depth exceeded maximum limit.")
                    }
                    delimiterStack.append(0x7D) // expects '}'
                case 0x5B: // '['
                    guard delimiterStack.count < Self.maxNestingDepth else {
                        throw DomainError.decodingError("JSON nesting depth exceeded maximum limit.")
                    }
                    delimiterStack.append(0x5D) // expects ']'
                case 0x7D, 0x5D: // '}' or ']'
                    guard let expected = delimiterStack.popLast(), expected == byte else {
                        throw DomainError.decodingError("Mismatched JSON delimiter inside array element.")
                    }
                    if delimiterStack.isEmpty {
                        emitted.append(ScannedElement(data: Data(elementBuffer), kind: kind))
                        resetElementBuffer()
                        state = .awaitingCommaOrEnd
                    }
                default:
                    break
                }
            }

        case .insideString:
            try appendToElementBuffer(byte)
            if escapeNext {
                escapeNext = false
            } else if byte == 0x5C { // '\'
                escapeNext = true
            } else if byte == 0x22 { // '"'
                emitted.append(ScannedElement(data: Data(elementBuffer), kind: .other))
                resetElementBuffer()
                state = .awaitingCommaOrEnd
            }

        case .insidePrimitive:
            if Self.isWhitespace(byte) {
                emitted.append(ScannedElement(data: Data(elementBuffer), kind: .other))
                resetElementBuffer()
                state = .awaitingCommaOrEnd
            } else if byte == 0x2C { // ','
                emitted.append(ScannedElement(data: Data(elementBuffer), kind: .other))
                resetElementBuffer()
                state = .awaitingNextElement
            } else if byte == 0x5D { // ']'
                emitted.append(ScannedElement(data: Data(elementBuffer), kind: .other))
                resetElementBuffer()
                state = .finished
            } else if byte == 0x7B || byte == 0x7D || byte == 0x5B || byte == 0x22 { // '{', '}', '[', '"'
                throw DomainError.decodingError("Unexpected delimiter inside JSON primitive element.")
            } else {
                try appendToElementBuffer(byte)
            }

        case .awaitingCommaOrEnd:
            if Self.isWhitespace(byte) { return }
            if byte == 0x2C { // ','
                state = .awaitingNextElement
            } else if byte == 0x5D { // ']'
                state = .finished
            } else {
                throw DomainError.decodingError("Expected ',' or ']' after JSON array element.")
            }

        case .finished:
            if Self.isWhitespace(byte) { return }
            throw DomainError.decodingError("Unexpected trailing data after top-level JSON array.")
        }
    }

    private mutating func beginElement(firstByte byte: UInt8) throws {
        if byte == 0x2C { // ','
            throw DomainError.decodingError("Unexpected ',' in JSON array.")
        }
        if byte == 0x7D { // '}'
            throw DomainError.decodingError("Unexpected '}' in JSON array.")
        }

        resetElementBuffer()
        try appendToElementBuffer(byte)

        if byte == 0x7B { // '{'
            delimiterStack.removeAll(keepingCapacity: true)
            delimiterStack.append(0x7D)
            inString = false
            escapeNext = false
            state = .insideComposite(kind: .object)
        } else if byte == 0x5B { // '['
            delimiterStack.removeAll(keepingCapacity: true)
            delimiterStack.append(0x5D)
            inString = false
            escapeNext = false
            state = .insideComposite(kind: .other)
        } else if byte == 0x22 { // '"'
            escapeNext = false
            state = .insideString
        } else {
            state = .insidePrimitive
        }
    }

    private mutating func appendToElementBuffer(_ byte: UInt8) throws {
        guard elementBuffer.count < maxElementBytes else {
            throw DomainError.decodingError(
                "JSON array element exceeded maximum allowed size of \(maxElementBytes) bytes."
            )
        }
        elementBuffer.append(byte)
    }

    private mutating func resetElementBuffer() {
        if elementBuffer.capacity > Self.maxRetainedBufferCapacity {
            elementBuffer = []
            elementBuffer.reserveCapacity(Self.defaultBufferCapacity)
        } else {
            elementBuffer.removeAll(keepingCapacity: true)
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }
}
