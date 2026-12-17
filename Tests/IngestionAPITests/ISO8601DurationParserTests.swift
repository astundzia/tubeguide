import Testing
import TubeGuideIngestionAPI

@Suite("ISO8601DurationParser")
struct ISO8601DurationParserTests {
    @Test("Parses standard YouTube hour, minute, and second durations")
    func parsesStandardTimeDurations() {
        #expect(ISO8601DurationParser.parse("PT1H23M45S") == 5_025)
        #expect(ISO8601DurationParser.parse("PT1H2M3S") == 3_723)
        #expect(ISO8601DurationParser.parse("PT15M") == 900)
        #expect(ISO8601DurationParser.parse("PT45S") == 45)
        #expect(ISO8601DurationParser.parse("PT59S") == 59)
        #expect(ISO8601DurationParser.parse("PT1H") == 3_600)
        #expect(ISO8601DurationParser.parse("PT1H30S") == 3_630)
        #expect(ISO8601DurationParser.parse("PT1M30S") == 90)
        #expect(ISO8601DurationParser.parse("PT0S") == 0)
        #expect(ISO8601DurationParser.parse("PT0H0M0S") == 0)
    }

    @Test("Parses day and week ISO-8601 durations")
    func parsesDayAndWeekDurations() {
        #expect(ISO8601DurationParser.parse("P1DT2H3M4S") == 93_784)
        #expect(ISO8601DurationParser.parse("P1DT1H") == 90_000)
        #expect(ISO8601DurationParser.parse("P2D") == 172_800)
        #expect(ISO8601DurationParser.parse("P0D") == 0)
        #expect(ISO8601DurationParser.parse("P1W") == 604_800)
        #expect(ISO8601DurationParser.parse("P1W2DT3H4M5S") == 788_645)
    }

    @Test("Rejects malformed, out-of-order, negative, and overflowing duration strings")
    func rejectsInvalidDurations() {
        let invalidInputs = [
            "",
            "P",
            "PT",
            "P1DT",
            "1H2M3S",
            "15M",
            "45S",
            "P1H",
            "P1M",
            "P1Y",
            "PT1D",
            "PT1W",
            "PT1M2H",
            "PT1S2M",
            "PT1M2M",
            "P1D2D",
            "PT-5S",
            "-PT5S",
            "PT1.5S",
            "PTabcS",
            "pt15m",
            "PT1H2M3",
            "PT1H2M3S ",
            " PT15M",
            "PT1TT1S",
            "invalid",
            "PT99999999999999999999999S"
        ]

        for invalid in invalidInputs {
            #expect(ISO8601DurationParser.parse(invalid) == nil, "Expected nil for '\(invalid)'")
        }
    }
}
