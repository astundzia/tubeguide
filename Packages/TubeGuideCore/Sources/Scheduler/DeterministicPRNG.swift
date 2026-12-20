import Foundation

/// Deterministic SplitMix64 pseudo-random number generator seeded with a stable FNV-1a 64-bit hash.
///
/// Never uses Swift's process-randomized `Hasher`, guaranteeing identical jitter values and
/// subscription pool-split draws for the same `(utcDateString, themeId, slotIndex)` across runs
/// and processes.
public struct DeterministicPRNG: Sendable, Equatable {
    /// Standard 64-bit FNV-1a offset basis.
    public static let fnvOffsetBasis: UInt64 = 0xcbf2_9ce4_8422_2325
    /// Standard 64-bit FNV-1a prime.
    public static let fnvPrime: UInt64 = 0x0000_0100_0000_01b3
    /// Default curation score jitter half-range (`[-0.03, +0.03]`).
    public static let defaultJitterAmplitude: Double = 0.03

    public private(set) var state: UInt64

    /// Initializes the PRNG directly from a 64-bit seed.
    public init(seed: UInt64) {
        self.state = seed
    }

    /// Initializes the PRNG deterministically from `(utcDateString, themeId, slotIndex)` and an
    /// optional domain discriminator (such as a `videoId` for per-candidate jitter).
    public init(
        utcDateString: String,
        themeId: String,
        slotIndex: Int,
        discriminator: String? = nil
    ) {
        self.state = Self.seed(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex,
            discriminator: discriminator
        )
    }

    /// Computes a stable, cross-process 64-bit FNV-1a hash of the UTF-8 representation of `string`.
    public static func fnv1a64(_ string: String) -> UInt64 {
        var hash = fnvOffsetBasis
        for byte in string.utf8 {
            hash ^= UInt64(byte)
            hash &*= fnvPrime
        }
        return hash
    }

    /// Derives a collision-resistant 64-bit FNV-1a seed from `(utcDateString, themeId, slotIndex)`
    /// and an optional `discriminator`.
    public static func seed(
        utcDateString: String,
        themeId: String,
        slotIndex: Int,
        discriminator: String? = nil
    ) -> UInt64 {
        let prefix = slotSeedPrefix(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex
        )
        return seed(fromSlotPrefix: prefix, discriminator: discriminator)
    }

    /// Precomputes the 64-bit FNV-1a prefix hash for `(utcDateString, themeId, slotIndex)` so
    /// per-candidate hashing does not re-hash the slot tuple or allocate `String(slotIndex)`.
    public static func slotSeedPrefix(
        utcDateString: String,
        themeId: String,
        slotIndex: Int
    ) -> UInt64 {
        var hash = fnvOffsetBasis
        mixString(utcDateString, into: &hash)
        mixString(themeId, into: &hash)
        mixInt(slotIndex, into: &hash)
        return hash
    }

    /// Variant of `slotSeedPrefix` that mixes an optional regeneration seed so full lineup
    /// regenerations produce a fresh ordering while keeping `regenerationSeed == nil`
    /// bit-for-bit identical to the deterministic daily schedule.
    public static func slotSeedPrefix(
        utcDateString: String,
        themeId: String,
        slotIndex: Int,
        regenerationSeed: UInt64?
    ) -> UInt64 {
        let base = slotSeedPrefix(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex
        )
        guard let regenSeed = regenerationSeed else {
            return base
        }
        var hash = base
        hash ^= UInt64(UInt8(ascii: "r"))
        hash &*= fnvPrime
        hash ^= 0x1F
        hash &*= fnvPrime
        var remaining = regenSeed
        for _ in 0..<8 {
            hash ^= remaining & 0xFF
            hash &*= fnvPrime
            remaining >>= 8
        }
        hash ^= 0x1F
        hash &*= fnvPrime
        return hash
    }

    /// Extends a precomputed `slotSeedPrefix` with the `"d"` discriminator domain marker so
    /// per-candidate jitter draws only need to mix each candidate's `videoId`.
    public static func jitterSeedPrefix(fromSlotPrefix slotPrefix: UInt64) -> UInt64 {
        var hash = slotPrefix
        hash ^= UInt64(UInt8(ascii: "d"))
        hash &*= fnvPrime
        hash ^= 0x1F
        hash &*= fnvPrime
        return hash
    }

    /// Precomputes the 64-bit FNV-1a prefix hash for per-candidate jitter draws in a slot.
    public static func jitterSeedPrefix(
        utcDateString: String,
        themeId: String,
        slotIndex: Int
    ) -> UInt64 {
        jitterSeedPrefix(
            fromSlotPrefix: slotSeedPrefix(
                utcDateString: utcDateString,
                themeId: themeId,
                slotIndex: slotIndex
            )
        )
    }

    /// Finishes a precomputed `slotSeedPrefix` with an optional `discriminator`, producing a
    /// bit-for-bit identical 64-bit FNV-1a seed to `seed(utcDateString:themeId:slotIndex:discriminator:)`.
    public static func seed(
        fromSlotPrefix slotPrefix: UInt64,
        discriminator: String? = nil
    ) -> UInt64 {
        guard let discriminator else {
            return slotPrefix
        }
        var hash = jitterSeedPrefix(fromSlotPrefix: slotPrefix)
        mixString(discriminator, into: &hash)
        return hash
    }

    /// Computes deterministic jitter in `[-amplitude, +amplitude]` from a precomputed
    /// `jitterSeedPrefix` and candidate `videoId` with zero heap allocations.
    public static func jitter(
        fromJitterPrefix jitterPrefix: UInt64,
        videoId: String,
        amplitude: Double = DeterministicPRNG.defaultJitterAmplitude
    ) -> Double {
        var hash = jitterPrefix
        mixString(videoId, into: &hash)
        var prng = DeterministicPRNG(seed: hash)
        return prng.nextJitter(amplitude: amplitude)
    }

    @inline(__always)
    private static func mixString(_ value: String, into hash: inout UInt64) {
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= fnvPrime
        }
        // Unit separator prevents boundary ambiguity across concatenated fields.
        hash ^= 0x1F
        hash &*= fnvPrime
    }

    @inline(__always)
    private static func mixInt(_ value: Int, into hash: inout UInt64) {
        if value == 0 {
            hash ^= UInt64(UInt8(ascii: "0"))
            hash &*= fnvPrime
            hash ^= 0x1F
            hash &*= fnvPrime
            return
        }

        var magnitude: UInt64
        if value < 0 {
            hash ^= UInt64(UInt8(ascii: "-"))
            hash &*= fnvPrime
            magnitude = UInt64(value.magnitude)
        } else {
            magnitude = UInt64(value)
        }

        // UInt64 decimal representation has at most 20 ASCII digits; write into a fixed stack tuple.
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 20) { buffer in
            var count = 0
            while magnitude > 0 {
                buffer[count] = UInt8(ascii: "0") &+ UInt8(magnitude % 10)
                magnitude /= 10
                count += 1
            }
            var idx = count
            while idx > 0 {
                idx -= 1
                hash ^= UInt64(buffer[idx])
                hash &*= fnvPrime
            }
        }
        hash ^= 0x1F
        hash &*= fnvPrime
    }

    /// Formats a UTC Unix epoch timestamp (seconds) as an ISO-8601 UTC date string (`YYYY-MM-DD`).
    ///
    /// Uses pure integer proleptic Gregorian arithmetic (Howard Hinnant's civil-from-days formula)
    /// so formatting is locale-independent, thread-safe, and deterministic.
    public static func utcDateString(from unixTimestamp: Int) -> String {
        let secondsPerDay = 86_400
        let days: Int64
        if unixTimestamp >= 0 {
            days = Int64(unixTimestamp / secondsPerDay)
        } else {
            days = Int64((unixTimestamp - (secondsPerDay - 1)) / secondsPerDay)
        }

        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        let year = y + (month <= 2 ? 1 : 0)

        return String(format: "%04lld-%02lld-%02lld", year, month, day)
    }

    /// Advances the SplitMix64 generator and returns the next uniformly distributed `UInt64`.
    public mutating func nextUInt64() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }

    /// Returns a deterministic floating-point draw uniformly distributed in `[0.0, 1.0)`.
    public mutating func nextUnitDouble() -> Double {
        let mantissa = nextUInt64() >> 11
        return Double(mantissa) * (1.0 / Double(UInt64(1) << 53))
    }

    /// Returns a deterministic jitter value in `[-amplitude, +amplitude]` (default `[-0.03, +0.03]`).
    public mutating func nextJitter(amplitude: Double = DeterministicPRNG.defaultJitterAmplitude) -> Double {
        let maxMantissa = Double((UInt64(1) << 53) - 1)
        let unit = Double(nextUInt64() >> 11) / maxMantissa
        return (unit * 2.0 - 1.0) * amplitude
    }

    /// Convenience helper returning deterministic jitter in `[-amplitude, +amplitude]` for a slot
    /// (and optional candidate `videoId`).
    public static func jitter(
        utcDateString: String,
        themeId: String,
        slotIndex: Int,
        videoId: String? = nil,
        amplitude: Double = DeterministicPRNG.defaultJitterAmplitude
    ) -> Double {
        var prng = DeterministicPRNG(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex,
            discriminator: videoId
        )
        return prng.nextJitter(amplitude: amplitude)
    }

    /// Convenience helper returning the deterministic `p_sub` pool-split draw in `[0.0, 1.0)`.
    public static func poolSplitDraw(
        utcDateString: String,
        themeId: String,
        slotIndex: Int
    ) -> Double {
        var prng = DeterministicPRNG(
            utcDateString: utcDateString,
            themeId: themeId,
            slotIndex: slotIndex
        )
        return prng.nextUnitDouble()
    }
}
