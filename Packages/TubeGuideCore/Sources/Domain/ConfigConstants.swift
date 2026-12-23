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
    /// Periodic background cadence to auto-refresh and top up the rolling EPG guide (30 minutes).
    public static let epgAutoRefreshIntervalSec: Int = 1800
    /// Remaining queue threshold below which the guide refreshes faster to avoid running empty (3 hours).
    public static let epgLowQueueThresholdSec: Int = 3 * 3600
    /// Polling interval used to inspect remaining guide queue depth for low-queue fast refresh (5 minutes).
    public static let epgLowQueueCheckIntervalSec: Int = 300
    /// Minimum cooldown between consecutive low-queue top-up passes so small themes never spin (5 minutes).
    public static let epgLowQueueRefreshCooldownSec: Int = 300
    /// Minimum hours before an unwatched video can reappear.
    public static let scheduleDedupHours: Int = 72
    /// Minimum eligible videos before recency window steps out one tier.
    public static let minCandidatePoolSize: Int = 15
    /// Minimum intervening slots before the same creator repeats.
    public static let creatorCooldownSlots: Int = 2
    /// Maximum escalation level for per-channel "Show Less" frequency reduction (`1...3`).
    public static let showLessMaxLevel: Int = 3
    /// Maximum positional cooldown window retained during slot packing for reduced-frequency creators.
    public static let showLessMaxCooldownSlots: Int = 14

    /// Composite score penalty subtracted unconditionally for creators marked "Show Less" (`1...3`).
    public static func showLessScorePenalty(forLevel level: Int) -> Double {
        switch min(showLessMaxLevel, max(0, level)) {
        case 1: return 0.22
        case 2: return 0.38
        case 3: return 0.52
        default: return 0.0
        }
    }

    /// Extended positional cooldown (intervening slots) before a "Show Less" creator can reappear.
    public static func showLessCooldownSlots(forLevel level: Int) -> Int {
        switch min(showLessMaxLevel, max(0, level)) {
        case 1: return 6
        case 2: return 10
        case 3: return 14
        default: return creatorCooldownSlots
        }
    }
    /// Hard daily ceiling on `search.list` discovery API units.
    public static let maxDailySearchQuotaUnits: Int = 3000
    /// Default personal Google Cloud YouTube Data API v3 daily quota budget.
    public static let maxDailyTotalQuotaUnits: Int = 10_000
    /// Discovery `search.list` cache TTL (48 hours).
    public static let discoveryCacheTTLSec: Int = 48 * 3600
    /// Non-blocking HTTP timeout for SponsorBlock segment lookups (ms).
    public static let sponsorBlockTimeoutMs: Int = 6000
    /// Maximum number of transient retry attempts for SponsorBlock lookups.
    public static let sponsorBlockMaxRetries: Int = 2
    /// Cache TTL (seconds) for empty/404 SponsorBlock lookups on mature videos (30 minutes).
    public static let sponsorBlockEmptyCacheTTLSec: Int = 1800
    /// Cache TTL (seconds) for SponsorBlock lookups on videos uploaded within `sponsorBlockRecentUploadAgeSec` (5 minutes).
    public static let sponsorBlockRecentUploadTTLSec: Int = 300
    /// Age threshold (seconds) below which a video is considered a recent upload whose segments may still be arriving (48 hours).
    public static let sponsorBlockRecentUploadAgeSec: Int = 48 * 3600
    /// Cache TTL (seconds) for mature videos that already have full-category SponsorBlock segments cached (7 days).
    public static let sponsorBlockPopulatedCacheTTLSec: Int = 7 * 86400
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
    /// Background YouTube Home / Subscriptions / Watch Later web feed sync cadence (30 minutes).
    public static let feedSyncIntervalSec: Int = 1800
    /// Retention window for ephemeral Home/Subscriptions/Up Next feed signals (14 days).
    public static let feedSignalRetentionSec: Int = 14 * 86_400
    /// Minimum semantic + lexical confidence threshold for smart auto-routing into a theme.
    public static let smartThemeMinConfidence: Double = 0.42
    /// Minimum watched videos from an unsubscribed creator to qualify as an implicit favorite for RSS polling.
    public static let implicitFavoriteMinWatches: Int = 3
    /// Upper bound on unsubscribed implicit favorite creators polled via RSS per cycle.
    public static let implicitFavoriteMaxChannels: Int = 25
    /// Maximum age (seconds) for showing the hover-only "NEW" badge on recently published videos (72 hours).
    public static let newVideoBadgeMaxAgeSec: Int = 72 * 3600
    /// Age threshold (days) at which relative age switches to the exact publish date (14 days).
    public static let videoAgeExactDateThresholdDays: Int = 14
    /// Maximum number of per-channel topic tags stored on a theme.
    public static let maxTopicTagsPerTheme: Int = 15
    /// Minimum view count floor for unsubscribed tag-pulled videos older than 48 hours.
    public static let minTagVideoViewsOlder48h: Int = 1_000
    /// Minimum view count floor for fresh unsubscribed tag-pulled videos published within 48 hours.
    public static let minTagVideoViewsRecent48h: Int = 250
    /// Maximum uncategorized non-feed videos scanned per `SmartThemeRouter` pass to keep routing sub-second.
    public static let smartRouterMaxUncategorizedVideos: Int = 1_500

    // MARK: - Optional Google Gemini Decisions API Constants

    /// Official Google Gemini Decisions API v1beta endpoint.
    public static let geminiDecisionsEndpointURL: String = "https://generativelanguage.googleapis.com/v1beta/decisions"
    /// Default Gemini Decisions model (`gemini-decision-2`).
    public static let geminiDefaultModel: String = "gemini-decision-2"
    /// Local-only credential storage key for the optional Gemini API key (never synced to iCloud).
    public static let geminiAPIKeyCredentialKey: String = "gemini_decisions_api_key"
    /// API hard limit on independent questions per Decisions request.
    public static let geminiMaxQuestionsPerRequest: Int = 1_000
    /// Per-request HTTP timeout (seconds) for Gemini Decisions calls.
    public static let geminiRequestTimeoutSec: TimeInterval = 15.0
    /// Overall resource timeout (seconds) for Gemini Decisions calls.
    public static let geminiResourceTimeoutSec: TimeInterval = 30.0
    /// Maximum transient retry attempts on HTTP 429/503/network errors.
    public static let geminiMaxRetries: Int = 3
    /// Maximum videos packed into a single batched text Decisions request.
    public static let geminiMaxVideosPerBatch: Int = 12
    /// Maximum videos packed into a single multimodal (thumbnail + text) Decisions request.
    public static let geminiMaxVideosPerMultimodalBatch: Int = 4
    /// Maximum questions packed into a single batched text Decisions request.
    public static let geminiMaxQuestionsPerBatch: Int = 400
    /// Default daily request budget cap for Gemini Decisions calls.
    public static let geminiDefaultDailyRequestBudget: Int = 150
    /// Default daily estimated spend cap in USD for Gemini Decisions calls (`0` = no dollar cap).
    public static let geminiDefaultDailyCostCapUSD: Double = 0.25
    /// Standard Google Gemini Developer API paid-tier input price per 1,000,000 tokens (USD; 0 output tokens).
    public static let geminiStandardInputCostPerMillionUSD: Double = 0.10
    /// Default max candidate videos evaluated per routing run.
    public static let geminiDefaultMaxCandidatesPerRun: Int = 40
    /// Default minimum calibrated `noul` probability required for primary channel assignment.
    public static let geminiDefaultMinProbability: Double = 0.65
    /// Minimum `noul` confidence for accepting primary Gemini channel match (`noul` confidence is `max(p, 1 - p)`).
    public static let geminiMinModelConfidence: Double = 0.50
    /// Local `SmartThemeRouter` score at or above which `.hybrid` skips calling Gemini.
    public static let geminiLocalFastAcceptConfidence: Double = 0.78
    /// Minimum probability required for secondary theme assignment (slot 2 of `maxThemesPerVideo`).
    public static let geminiSecondaryMinProbability: Double = 0.72
    /// Minimum confidence required for secondary theme assignment.
    public static let geminiSecondaryMinConfidence: Double = 0.60
    /// Maximum probability drop from primary match allowed for secondary theme assignment.
    public static let geminiSecondaryMaxDelta: Double = 0.18
    /// Minimum `noul` probability for hybrid corroboration with local router.
    public static let geminiHybridMinProbability: Double = 0.58
    /// Minimum local score for hybrid corroboration.
    public static let geminiHybridMinLocalScore: Double = 0.35
    /// Minimum blended confidence for hybrid corroboration.
    public static let geminiHybridMinBlendedConfidence: Double = 0.60
    /// Upper `noul` threshold below which Gemini rejects weak local matches in hybrid/verify modes.
    public static let geminiLocalRejectMaxProbability: Double = 0.35
    /// Minimum confidence required for Gemini to veto a weak local match.
    public static let geminiLocalRejectMinConfidence: Double = 0.65
    /// Minimum expected score on the 0..3 quality rubric to accept unsubscribed/tag videos when quality filtering is on
    /// (0.85 blocks Level 0 spam/slop while preserving Level 1 casual watches).
    public static let geminiQualityMinScore: Double = 0.85
    /// Minimum calibrated authenticity probability (`noul`) required to accept a video as real/human-made
    /// (below 0.30 means >= 70% negative confidence that the video is AI-generated slop or fabricated crime).
    public static let geminiMinAuthenticityProbability: Double = 0.30
    /// Retention TTL (seconds) for safety-blocked single-video sentinel rows (7 days) so they don't poison batches every sync.
    public static let geminiBlockedVideoCacheTTLSec: Int = 7 * 86_400
    /// Maximum character length for per-theme custom AI routing instructions.
    public static let geminiMaxRoutingInstructionsLength: Int = 600
    /// Retention TTL (seconds) for cached positive Gemini decisions (90 days).
    public static let geminiCachePositiveTTLSec: Int = 90 * 86_400
    /// Retention TTL (seconds) for cached negative Gemini decisions (30 days).
    public static let geminiCacheNegativeTTLSec: Int = 30 * 86_400
    /// Maximum total rows retained in `gemini_routing_cache`.
    public static let geminiCacheMaxRows: Int = 50_000
    /// Retention window (days) for `gemini_usage_ledger`.
    public static let geminiUsageLedgerRetentionDays: Int = 90
}
