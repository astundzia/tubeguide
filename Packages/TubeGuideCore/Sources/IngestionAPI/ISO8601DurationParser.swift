import Foundation

/// Parses YouTube Data API v3 ISO-8601 duration strings (e.g. `PT1H23M45S`, `PT15M`, `PT45S`,
/// `P1DT2H3M4S`, `PT0S`) into whole seconds.
public enum ISO8601DurationParser {
    private static let secondsPerMinute = 60
    private static let secondsPerHour = 3_600
    private static let secondsPerDay = 86_400
    private static let secondsPerWeek = 7 * 86_400

    /// Parses an ISO-8601 duration string into total seconds, returning `nil` if the input is
    /// malformed, contains unsupported or out-of-order components, or overflows `Int`.
    public static func parse(_ duration: String) -> Int? {
        let bytes = Array(duration.utf8)
        guard bytes.count >= 2, bytes[0] == UInt8(ascii: "P") else {
            return nil
        }

        var index = 1
        var inTimeSection = false
        var hasAnyComponent = false
        var hasTimeComponent = false
        var lastDateOrder = -1
        var lastTimeOrder = -1
        var totalSeconds = 0

        while index < bytes.count {
            if bytes[index] == UInt8(ascii: "T") {
                guard !inTimeSection else { return nil }
                inTimeSection = true
                index += 1
                continue
            }

            var componentValue = 0
            var digitCount = 0
            while index < bytes.count,
                  bytes[index] >= UInt8(ascii: "0"),
                  bytes[index] <= UInt8(ascii: "9")
            {
                let digit = Int(bytes[index] - UInt8(ascii: "0"))
                let (multiplied, mulOverflow) = componentValue.multipliedReportingOverflow(by: 10)
                guard !mulOverflow else { return nil }
                let (added, addOverflow) = multiplied.addingReportingOverflow(digit)
                guard !addOverflow else { return nil }
                componentValue = added
                digitCount += 1
                index += 1
            }

            guard digitCount > 0, index < bytes.count else {
                return nil
            }

            let designator = bytes[index]
            index += 1

            let multiplier: Int
            if !inTimeSection {
                switch designator {
                case UInt8(ascii: "W"):
                    guard lastDateOrder < 0 else { return nil }
                    lastDateOrder = 0
                    multiplier = secondsPerWeek
                case UInt8(ascii: "D"):
                    guard lastDateOrder < 1 else { return nil }
                    lastDateOrder = 1
                    multiplier = secondsPerDay
                default:
                    return nil
                }
            } else {
                switch designator {
                case UInt8(ascii: "H"):
                    guard lastTimeOrder < 0 else { return nil }
                    lastTimeOrder = 0
                    multiplier = secondsPerHour
                case UInt8(ascii: "M"):
                    guard lastTimeOrder < 1 else { return nil }
                    lastTimeOrder = 1
                    multiplier = secondsPerMinute
                case UInt8(ascii: "S"):
                    guard lastTimeOrder < 2 else { return nil }
                    lastTimeOrder = 2
                    multiplier = 1
                default:
                    return nil
                }
                hasTimeComponent = true
            }

            let (componentSeconds, multOverflow) = componentValue.multipliedReportingOverflow(by: multiplier)
            guard !multOverflow else { return nil }
            let (updatedTotal, addOverflow) = totalSeconds.addingReportingOverflow(componentSeconds)
            guard !addOverflow else { return nil }

            totalSeconds = updatedTotal
            hasAnyComponent = true
        }

        guard hasAnyComponent else { return nil }
        if inTimeSection && !hasTimeComponent {
            return nil
        }

        return totalSeconds
    }
}
