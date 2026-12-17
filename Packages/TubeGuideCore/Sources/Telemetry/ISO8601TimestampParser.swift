import Foundation

/// High-throughput, `Sendable` ISO-8601 / RFC 3339 timestamp parser converting
/// timestamps (with or without fractional seconds and with `Z` or `±HH:MM` / `±HHMM`
/// timezone offsets) into UTC Unix epoch seconds.
internal enum ISO8601TimestampParser {
    /// Parses an ISO-8601 timestamp string into UTC Unix epoch seconds, returning `nil`
    /// if the string is malformed or represents an invalid calendar date/time.
    internal static func parseUnixSeconds(_ raw: String) -> Int? {
        var copy = raw
        return copy.withUTF8 { rawBuffer in
            var start = 0
            var end = rawBuffer.count
            while start < end, isASCIIWhitespace(rawBuffer[start]) {
                start += 1
            }
            while end > start, isASCIIWhitespace(rawBuffer[end - 1]) {
                end -= 1
            }
            let count = end - start

            // Minimum valid form: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
            guard count >= 20 else { return nil }
            let bytes = UnsafeBufferPointer(rebasing: rawBuffer[start..<end])

            // Date: YYYY-MM-DD
            guard let year = parseDigits(bytes, start: 0, length: 4),
                  bytes[4] == 0x2D, // '-'
                  let month = parseDigits(bytes, start: 5, length: 2),
                  bytes[7] == 0x2D, // '-'
                  let day = parseDigits(bytes, start: 8, length: 2)
            else {
                return nil
            }

            // Date-time separator: 'T' or 't'
            guard bytes[10] == 0x54 || bytes[10] == 0x74 else {
                return nil
            }

            // Time: HH:MM:SS
            guard let hour = parseDigits(bytes, start: 11, length: 2),
                  bytes[13] == 0x3A, // ':'
                  let minute = parseDigits(bytes, start: 14, length: 2),
                  bytes[16] == 0x3A, // ':'
                  let second = parseDigits(bytes, start: 17, length: 2)
            else {
                return nil
            }

            guard year >= 1, year <= 9999,
                  month >= 1, month <= 12,
                  day >= 1, day <= daysInMonth(year: year, month: month),
                  hour >= 0, hour <= 23,
                  minute >= 0, minute <= 59,
                  second >= 0, second <= 59
            else {
                return nil
            }

            var index = 19

            // Optional fractional seconds: '.' followed by one or more ASCII digits
            if index < count, bytes[index] == 0x2E { // '.'
                index += 1
                let fracStart = index
                while index < count, bytes[index] >= 0x30, bytes[index] <= 0x39 {
                    index += 1
                }
                guard index > fracStart else {
                    return nil
                }
            }

            // Required timezone designator: 'Z'/'z' or '+/-HH:MM' or '+/-HHMM'
            guard index < count else {
                return nil
            }

            let offsetSec: Int
            let tzByte = bytes[index]
            if tzByte == 0x5A || tzByte == 0x7A { // 'Z' or 'z'
                index += 1
                guard index == count else { return nil }
                offsetSec = 0
            } else if tzByte == 0x2B || tzByte == 0x2D { // '+' or '-'
                let sign = tzByte == 0x2B ? 1 : -1
                index += 1
                guard index + 2 <= count,
                      let tzHour = parseDigits(bytes, start: index, length: 2)
                else {
                    return nil
                }
                index += 2

                if index < count, bytes[index] == 0x3A { // Optional ':'
                    index += 1
                }

                guard index + 2 == count,
                      let tzMinute = parseDigits(bytes, start: index, length: 2),
                      tzHour <= 23,
                      tzMinute <= 59
                else {
                    return nil
                }

                offsetSec = sign * (tzHour * 3600 + tzMinute * 60)
            } else {
                return nil
            }

            let days = daysSinceUnixEpoch(year: year, month: month, day: day)
            return days * 86_400 + hour * 3600 + minute * 60 + second - offsetSec
        }
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func parseDigits(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, length: Int) -> Int? {
        guard start + length <= bytes.count else { return nil }
        var value = 0
        for i in start..<(start + length) {
            let b = bytes[i]
            guard b >= 0x30, b <= 0x39 else { return nil }
            value = value * 10 + Int(b - 0x30)
        }
        return value
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2: return isLeapYear(year) ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's civil-to-days algorithm returning days relative to 1970-01-01.
    private static func daysSinceUnixEpoch(year: Int, month: Int, day: Int) -> Int {
        let adjustedYear = month <= 2 ? year - 1 : year
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yearOfEra = adjustedYear - era * 400
        let shiftedMonth = month > 2 ? month - 3 : month + 9
        let dayOfYear = (153 * shiftedMonth + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }
}
