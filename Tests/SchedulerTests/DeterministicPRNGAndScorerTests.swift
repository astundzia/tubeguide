import Foundation
import Testing
import TubeGuideDomain
import TubeGuideScheduler
import TubeGuideTestSupport

@Suite("DeterministicPRNG & CompositeScorer Tests")
struct DeterministicPRNGAndScorerTests {

    // MARK: - DeterministicPRNG

    @Test("UTC date string formatting is exact across epoch, leap year, and modern dates")
    func utcDateFormatting() {
        #expect(DeterministicPRNG.utcDateString(from: 0) == "1970-01-01")
        // 2024-02-29T12:34:56Z
        #expect(DeterministicPRNG.utcDateString(from: 1_709_210_096) == "2024-02-29")
        // 2025-03-01T00:00:00Z
        #expect(DeterministicPRNG.utcDateString(from: 1_740_787_200) == "2025-03-01")
        // 2026-12-16T00:00:00Z = 1797379200
        #expect(DeterministicPRNG.utcDateString(from: 1_797_379_200) == "2026-12-16")
    }

    @Test("FNV-1a 64-bit hash matches standard test vectors")
    func fnv1aStandardVectors() {
        // Canonical FNV-1a 64-bit test vectors
        #expect(DeterministicPRNG.fnv1a64("") == 0xcbf2_9ce4_8422_2325)
        #expect(DeterministicPRNG.fnv1a64("a") == 0xaf63_dc4c_8601_ec8c)
        #expect(DeterministicPRNG.fnv1a64("foobar") == 0x8594_4171_f739_67e8)
    }

    @Test("SplitMix64 PRNG is deterministic across repeated instantiations and bounded properly")
    func deterministicReproducibilityAndBounds() {
        var prngA = DeterministicPRNG(utcDateString: "2026-12-16", themeId: "theme-tech", slotIndex: 4)
        var prngB = DeterministicPRNG(utcDateString: "2026-12-16", themeId: "theme-tech", slotIndex: 4)
        let prngDifferentSlot = DeterministicPRNG(utcDateString: "2026-12-16", themeId: "theme-tech", slotIndex: 5)
        let prngDifferentTheme = DeterministicPRNG(utcDateString: "2026-12-16", themeId: "theme-sci", slotIndex: 4)
        let prngDifferentDate = DeterministicPRNG(utcDateString: "2026-12-17", themeId: "theme-tech", slotIndex: 4)

        #expect(prngA == prngB)
        #expect(prngA.state != prngDifferentSlot.state)
        #expect(prngA.state != prngDifferentTheme.state)
        #expect(prngA.state != prngDifferentDate.state)

        // Field delimiter collision resistance: ("ab", 1) != ("a", 1) with different boundary
        let seed1 = DeterministicPRNG.seed(utcDateString: "2026-12-16", themeId: "ab", slotIndex: 1)
        let seed2 = DeterministicPRNG.seed(utcDateString: "2026-12-16", themeId: "a", slotIndex: 1)
        #expect(seed1 != seed2)

        for _ in 0..<2_000 {
            let uA = prngA.nextUnitDouble()
            let uB = prngB.nextUnitDouble()
            #expect(uA == uB)
            #expect(uA >= 0.0 && uA < 1.0)
        }

        for idx in 0..<2_000 {
            let jitterA = DeterministicPRNG.jitter(
                utcDateString: "2026-12-16",
                themeId: "theme-tech",
                slotIndex: idx,
                videoId: "vid_\(idx)"
            )
            let jitterB = DeterministicPRNG.jitter(
                utcDateString: "2026-12-16",
                themeId: "theme-tech",
                slotIndex: idx,
                videoId: "vid_\(idx)"
            )
            #expect(jitterA == jitterB)
            #expect(jitterA >= -0.03 && jitterA <= 0.03)
        }
    }

    @Test("Precomputed slot/jitter prefix hashes are bit-for-bit identical to full seed and jitter calculations")
    func prefixHashHelpersMatchFullSeedAndJitterBitForBit() {
        let slotIndices = [0, 1, 2, 10, 42, 9_999, -1, -42, Int.max, Int.min]
        let videoIds = ["", "dQw4w9WgXcQ", "vid_001", "unicode-🎬-id"]

        for slotIndex in slotIndices {
            let slotPrefix = DeterministicPRNG.slotSeedPrefix(
                utcDateString: "2026-12-17",
                themeId: "theme-tech",
                slotIndex: slotIndex
            )
            let fullNoDisc = DeterministicPRNG.seed(
                utcDateString: "2026-12-17",
                themeId: "theme-tech",
                slotIndex: slotIndex
            )
            #expect(slotPrefix == fullNoDisc)
            #expect(DeterministicPRNG.seed(fromSlotPrefix: slotPrefix) == fullNoDisc)

            let jitterPrefixA = DeterministicPRNG.jitterSeedPrefix(fromSlotPrefix: slotPrefix)
            let jitterPrefixB = DeterministicPRNG.jitterSeedPrefix(
                utcDateString: "2026-12-17",
                themeId: "theme-tech",
                slotIndex: slotIndex
            )
            #expect(jitterPrefixA == jitterPrefixB)

            for videoId in videoIds {
                let fullWithDisc = DeterministicPRNG.seed(
                    utcDateString: "2026-12-17",
                    themeId: "theme-tech",
                    slotIndex: slotIndex,
                    discriminator: videoId
                )
                let prefixWithDisc = DeterministicPRNG.seed(
                    fromSlotPrefix: slotPrefix,
                    discriminator: videoId
                )
                #expect(prefixWithDisc == fullWithDisc)

                let fullJitter = DeterministicPRNG.jitter(
                    utcDateString: "2026-12-17",
                    themeId: "theme-tech",
                    slotIndex: slotIndex,
                    videoId: videoId
                )
                let prefixJitter = DeterministicPRNG.jitter(
                    fromJitterPrefix: jitterPrefixA,
                    videoId: videoId
                )
                #expect(prefixJitter.bitPattern == fullJitter.bitPattern)
            }
        }
    }

    // MARK: - Percentile Rank

    @Test("percentileRank handles distinct, tied, singleton, empty, and external values accurately")
    func percentileRankEdgeCases() {
        #expect(CompositeScorer.percentileRank(of: 10, in: []) == 0.5)
        #expect(CompositeScorer.percentileRank(of: 10, in: [10]) == 0.5)
        #expect(CompositeScorer.percentileRank(of: 5, in: [10]) == 0.0)
        #expect(CompositeScorer.percentileRank(of: 20, in: [10]) == 1.0)

        let distinct = [30.0, 10.0, 20.0]
        #expect(CompositeScorer.percentileRank(of: 10.0, in: distinct) == 0.0)
        #expect(CompositeScorer.percentileRank(of: 20.0, in: distinct) == 0.5)
        #expect(CompositeScorer.percentileRank(of: 30.0, in: distinct) == 1.0)

        let withTies = [10.0, 20.0, 20.0, 30.0]
        #expect(CompositeScorer.percentileRank(of: 10.0, in: withTies) == 0.0)
        #expect(CompositeScorer.percentileRank(of: 20.0, in: withTies) == 0.5)
        #expect(CompositeScorer.percentileRank(of: 30.0, in: withTies) == 1.0)

        let allEqual = [42.0, 42.0, 42.0]
        #expect(CompositeScorer.percentileRank(of: 42.0, in: allEqual) == 0.5)
    }

    // MARK: - Section 5.3 Composite Scoring Exact Math

    @Test("CompositeScorer matches Section 5.3 V_norm, F, E, and S(v) equations verbatim")
    func exactCompositeScoringMath() throws {
        let now = 1_797_379_200 // 2026-12-16T00:00:00Z
        let window = RecencyWindow.pastMonth // tau = 15.0 days

        // Two channels: niche creator (median 10k) and mainstream creator (median 1M).
        let nicheChannel = TestFixtures.channel(id: "CH_NICHE", title: "Niche Lab", medianViews: 10_000)
        let bigChannel = TestFixtures.channel(id: "CH_BIG", title: "Mainstream TV", medianViews: 1_000_000)
        let channelsById = [nicheChannel.channelId: nicheChannel, bigChannel.channelId: bigChannel]

        // 4 videos across the 2 channels:
        // v1 (niche): 5k views (0.5x median), 100 likes (2.0% eng), age 0 days
        // v2 (niche): 50k views (5.0x median), 5k likes (10.0% eng), age 15 days (1 half-life -> F = 0.5)
        // v3 (big): 200k views (0.2x median), 8k likes (4.0% eng), age 30 days (2 half-lives -> F = 0.25)
        // v4 (big): 2M views (2.0x median), 120k likes (6.0% eng), future publishedAt (clamped -> F = 1.0)
        let v1 = TestFixtures.video(
            id: "v1",
            channelId: "CH_NICHE",
            publishedAt: now,
            viewCount: 5_000,
            likeCount: 100
        )
        let v2 = TestFixtures.video(
            id: "v2",
            channelId: "CH_NICHE",
            publishedAt: now - 15 * 86_400,
            viewCount: 50_000,
            likeCount: 5_000
        )
        let v3 = TestFixtures.video(
            id: "v3",
            channelId: "CH_BIG",
            publishedAt: now - 30 * 86_400,
            viewCount: 200_000,
            likeCount: 8_000
        )
        let v4 = TestFixtures.video(
            id: "v4",
            channelId: "CH_BIG",
            publishedAt: now + 3_600,
            viewCount: 2_000_000,
            likeCount: 120_000
        )

        let scorer = CompositeScorer()
        let settings = CurationSettings(viewPriority: .high) // w_views = 1.5
        let scored = scorer.scoreCandidates(
            [v1, v2, v3, v4],
            channelsById: channelsById,
            settings: settings,
            activeRecencyWindow: window,
            now: now,
            themeId: "theme-tech",
            slotIndex: 3
        )
        let byId = Dictionary(uniqueKeysWithValues: scored.map { ($0.video.videoId, $0) })

        // Verify v2 exact math:
        // log10(views+1) sorted across [5k, 50k, 200k, 2M] -> v2 is index 1 of 4 => Pct_theme = 1/3
        // channel rel views for CH_NICHE: [0.5, 5.0] -> v2 is max of 2 => Pct_channel = 1.0
        // V_norm(v2) = 0.5 * (1/3) + 0.5 * 1.0 = 2/3
        // F(v2) = 2^(-15 / 15) = 0.5
        // engagement ratios: v1=0.02, v3=0.04, v4=0.06, v2=0.10 -> v2 is highest of 4 => E(v2) = 1.0
        // base(v2) = (1.5 * (2/3) + 0.6 * 0.5 + 0.4 * 1.0) / (1.5 + 0.6 + 0.4) = (1.0 + 0.3 + 0.4) / 2.5 = 0.68
        let s2 = try #require(byId["v2"])
        #expect(abs(s2.components.themeViewPercentile - (1.0 / 3.0)) < 1e-12)
        #expect(abs(s2.components.channelViewPercentile - 1.0) < 1e-12)
        #expect(abs(s2.vNorm - (2.0 / 3.0)) < 1e-12)
        #expect(abs(s2.freshness - 0.5) < 1e-12)
        #expect(abs(s2.engagement - 1.0) < 1e-12)
        #expect(abs(s2.baseScore - 0.68) < 1e-12)

        let expectedJitter2 = DeterministicPRNG.jitter(
            utcDateString: "2026-12-16",
            themeId: "theme-tech",
            slotIndex: 3,
            videoId: "v2"
        )
        #expect(s2.jitter == expectedJitter2)
        #expect(abs(s2.score - (0.68 + expectedJitter2)) < 1e-12)

        // Verify v3 exact math:
        // Pct_theme = 2/3, Pct_channel = 0.0 (0.2 < 2.0) => V_norm = 1/3
        // F(v3) = 2^(-30 / 15) = 0.25
        // E(v3) = 1/3 (0.04 is 2nd of 4)
        // base(v3) = (1.5 * (1/3) + 0.6 * 0.25 + 0.4 * (1/3)) / 2.5 = (0.5 + 0.15 + 0.4/3) / 2.5
        let s3 = try #require(byId["v3"])
        let expectedBase3 = (1.5 * (1.0 / 3.0) + 0.6 * 0.25 + 0.4 * (1.0 / 3.0)) / 2.5
        #expect(abs(s3.vNorm - (1.0 / 3.0)) < 1e-12)
        #expect(abs(s3.freshness - 0.25) < 1e-12)
        #expect(abs(s3.engagement - (1.0 / 3.0)) < 1e-12)
        #expect(abs(s3.baseScore - expectedBase3) < 1e-12)

        // Verify v4 future publishedAt clamps age to 0 => F == 1.0
        let s4 = try #require(byId["v4"])
        #expect(abs(s4.freshness - 1.0) < 1e-12)

        // Reversed input order produces identical scores and ordering
        let scoredReversed = scorer.scoreCandidates(
            [v4, v3, v2, v1],
            channelsById: channelsById,
            settings: settings,
            activeRecencyWindow: window,
            now: now,
            themeId: "theme-tech",
            slotIndex: 3
        )
        #expect(scored == scoredReversed)
    }

    @Test("View priority weights span {0.0, 0.5, 1.0, 1.5, 2.0} and zero counts never yield NaN")
    func viewPriorityWeightsAndZeroSafety() throws {
        let now = 1_797_379_200
        let ch = TestFixtures.channel(id: "CH_ZERO", medianViews: 0)
        let vLowViews = TestFixtures.video(
            id: "vLow",
            channelId: "CH_ZERO",
            publishedAt: now,
            viewCount: 0,
            likeCount: 0
        )
        let vHighViews = TestFixtures.video(
            id: "vHigh",
            channelId: "CH_ZERO",
            publishedAt: now - 90 * 86_400, // 1 half-life at past6Months -> F = 0.5
            viewCount: 500_000,
            likeCount: 0
        )

        let scorer = CompositeScorer()
        let offScored = scorer.scoreCandidates(
            [vLowViews, vHighViews],
            channelsById: [ch.channelId: ch],
            settings: CurationSettings(viewPriority: .off),
            activeRecencyWindow: .past6Months,
            now: now,
            themeId: "t",
            slotIndex: 0
        )
        let offById = Dictionary(uniqueKeysWithValues: offScored.map { ($0.video.videoId, $0) })
        // With viewPriority = .off (w_views = 0), baseScore depends purely on 0.6*F + 0.4*E
        // Both have 0 engagement (tied => E = 0.5); vLow has F = 1.0 -> base = 0.8; vHigh has F = 0.5 -> base = 0.5
        let lowOff = try #require(offById["vLow"])
        let highOff = try #require(offById["vHigh"])
        #expect(lowOff.baseScore.isFinite && highOff.baseScore.isFinite)
        #expect(abs(lowOff.baseScore - 0.8) < 1e-12)
        #expect(abs(highOff.baseScore - 0.5) < 1e-12)

        // With viewPriority = .maximum (w_views = 2.0), vHigh (V_norm = 1.0) overtakes vLow (V_norm = 0.0)
        let maxScored = scorer.scoreCandidates(
            [vLowViews, vHighViews],
            channelsById: [ch.channelId: ch],
            settings: CurationSettings(viewPriority: .maximum),
            activeRecencyWindow: .past6Months,
            now: now,
            themeId: "t",
            slotIndex: 0
        )
        let maxById = Dictionary(uniqueKeysWithValues: maxScored.map { ($0.video.videoId, $0) })
        let lowMax = try #require(maxById["vLow"])
        let highMax = try #require(maxById["vHigh"])
        // vHigh base = (2.0 * 1.0 + 0.6 * 0.5 + 0.4 * 0.5) / 3.0 = 2.5 / 3.0
        // vLow  base = (2.0 * 0.0 + 0.6 * 1.0 + 0.4 * 0.5) / 3.0 = 0.8 / 3.0
        #expect(abs(highMax.baseScore - (2.5 / 3.0)) < 1e-12)
        #expect(abs(lowMax.baseScore - (0.8 / 3.0)) < 1e-12)
        #expect(maxScored.first?.video.videoId == "vHigh")
    }
}
