import Foundation

/// Centralized operational thresholds defined in Section 10 of the TubeGuide Technical Specification.
public enum ConfigConstants {
    /// Background Atom feed poll cadence (30 minutes).
    public static let rssPollIntervalSec: Int = 1800
    /// Maximum parallel HTTP requests during RSS refresh.
    public static let rssMaxConcurrency: Int = 8
    /// Cadence for hidden WKWebView `/feed/history` sync (30 minutes).
    public static let historySyncIntervalSec: Int = 1800
    /// Playback percentage that marks a video as watched.
    public static let watchedProgressThresholdPct: Int = 15
    /// Minimum playback seconds that marks a long video as watched.
    public static let watchedMinSeconds: Int = 60
    /// Retained past guide window visible on timeline (2 hours).
    public static let epgPastHorizonSec: Int = 7200
    /// Pre-scheduled future guide window (24 hours).
    public static let epgFutureHorizonSec: Int = 86400
    /// Minimum hours before an unwatched video can reappear.
    public static let scheduleDedupHours: Int = 72
    /// Minimum eligible videos before recency window steps out one tier.
    public static let minCandidatePoolSize: Int = 15
    /// Minimum intervening slots before the same creator repeats.
    public static let creatorCooldownSlots: Int = 2
    /// Hard daily ceiling on `search.list` discovery API units.
    public static let maxDailySearchQuotaUnits: Int = 3000
    /// Default personal Google Cloud YouTube Data API v3 daily quota budget.
    public static let maxDailyTotalQuotaUnits: Int = 10_000
    /// Discovery `search.list` cache TTL (48 hours).
    public static let discoveryCacheTTLSec: Int = 48 * 3600
    /// Non-blocking HTTP timeout for SponsorBlock segment lookups (ms).
    public static let sponsorBlockTimeoutMs: Int = 2000
    /// Grace window after manual scrub into a skipped segment (seconds).
    public static let sponsorBlockManualSeekGraceSec: Int = 10
    /// Default broadcast loudness normalization target (-16.0 LUFS; -14.0 in Night Mode).
    public static let audioNormTargetLUFS: Double = -16.0
    /// Late Night Boost target loudness (-14.0 LUFS).
    public static let audioNormNightTargetLUFS: Double = -14.0
    /// Maximum upward gain boost applied to quiet videos above noise gate (dB).
    public static let audioNormMaxMakeupGainDb: Double = 12.0
    /// Silence threshold below which upward AGC gain freezes to prevent hiss (dBFS).
    public static let audioNormNoiseGateDbfs: Double = -50.0
    /// Maximum upward gain slew rate (dB/sec).
    public static let audioNormGainSlewDbPerSec: Double = 1.5
    /// Pointer inactivity timeout before the on-hover player overlay fades out (ms).
    public static let hoverHUDAutohideMs: Int = 2500
    /// On-hover HUD fade-in animation duration (ms).
    public static let hoverHUDFadeInMs: Int = 120
    /// Duration of the Undo toast after skipping or blocking a channel (seconds).
    public static let curationActionUndoWindowSec: Int = 6
    /// Seconds watched threshold under which Skip marks a video dismissed so it never resurfaces.
    public static let quickSkipDismissThresholdSec: Int = 15
    /// Delay before automatically replacing an unplayable video in live playback (seconds).
    public static let unplayableAutoReplaceDelaySec: Int = 3
    /// Default Apple HLS InnerTube client profile (reserved for future tvOS target).
    public static let innerTubePrimaryClientProfile: String = "VISIONOS"
    /// Interval for watchtime progress pings (reserved for future tvOS target).
    public static let innerTubeWatchtimeHeartbeatSec: Int = 30
    /// Shared private CloudKit container identifier.
    public static let cloudKitContainerId: String = "iCloud.com.astundzia.tubeguide"
    /// Default EPG horizontal zoom scale (1 minute = 8 pt).
    public static let defaultEPGZoomPointsPerMinute: Double = 8.0
    /// Minimum EPG horizontal zoom scale (1 minute = 4 pt).
    public static let minEPGZoomPointsPerMinute: Double = 4.0
    /// Maximum EPG horizontal zoom scale (1 minute = 16 pt).
    public static let maxEPGZoomPointsPerMinute: Double = 16.0
    /// Minimum effective slot duration in seconds after SponsorBlock adjustment.
    public static let minEffectiveDurationSec: Int = 60
}
