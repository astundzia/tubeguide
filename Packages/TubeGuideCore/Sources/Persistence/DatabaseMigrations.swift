import Foundation
import TubeGuideDomain

internal struct DatabaseMigration: Sendable {
    internal let version: Int
    internal let name: String
    internal let statements: [String]
}

internal enum DatabaseMigrator {
    internal static let latestVersion: Int = migrations.map(\.version).max() ?? 0

    internal static let migrations: [DatabaseMigration] = [
        DatabaseMigration(
            version: 1,
            name: "initial_schema_v1",
            statements: [
                // Section 4: Verbatim core tables
                """
                CREATE TABLE IF NOT EXISTS channels (
                    channel_id          TEXT PRIMARY KEY,
                    title               TEXT NOT NULL,
                    handle              TEXT,
                    thumbnail_url       TEXT,
                    is_subscribed       INTEGER NOT NULL DEFAULT 0,
                    is_blocked          INTEGER NOT NULL DEFAULT 0,
                    median_views        INTEGER NOT NULL DEFAULT 0,
                    rss_etag            TEXT,
                    rss_last_modified   TEXT,
                    last_polled_at      INTEGER
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS themes (
                    theme_id            TEXT PRIMARY KEY,
                    channel_number      INTEGER NOT NULL UNIQUE,
                    name                TEXT NOT NULL,
                    color_hex           TEXT NOT NULL,
                    icon_name           TEXT NOT NULL,
                    is_active           INTEGER NOT NULL DEFAULT 1,
                    min_duration_sec    INTEGER NOT NULL DEFAULT 180,
                    max_duration_sec    INTEGER NOT NULL DEFAULT 7200,
                    allow_shorts        INTEGER NOT NULL DEFAULT 0,
                    discovery_queries   TEXT NOT NULL DEFAULT '[]',
                    sort_order          INTEGER NOT NULL DEFAULT 0
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS theme_channels (
                    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    channel_id          TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
                    PRIMARY KEY (theme_id, channel_id)
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS theme_excluded_channels (
                    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    channel_id          TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
                    excluded_at         INTEGER NOT NULL,
                    PRIMARY KEY (theme_id, channel_id)
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS theme_keyword_rules (
                    rule_id             INTEGER PRIMARY KEY AUTOINCREMENT,
                    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    rule_type           TEXT NOT NULL CHECK (rule_type IN ('include', 'exclude')),
                    pattern             TEXT NOT NULL
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS videos (
                    video_id                TEXT PRIMARY KEY,
                    channel_id              TEXT NOT NULL REFERENCES channels(channel_id),
                    title                   TEXT NOT NULL,
                    description             TEXT,
                    published_at            INTEGER NOT NULL,
                    raw_duration_sec        INTEGER NOT NULL,
                    effective_duration_sec  INTEGER NOT NULL,
                    view_count              INTEGER NOT NULL DEFAULT 0,
                    like_count              INTEGER NOT NULL DEFAULT 0,
                    thumbnail_url           TEXT,
                    tags_json               TEXT NOT NULL DEFAULT '[]',
                    category_id             TEXT,
                    is_short                INTEGER NOT NULL DEFAULT 0,
                    is_live_or_upcoming     INTEGER NOT NULL DEFAULT 0,
                    is_unavailable          INTEGER NOT NULL DEFAULT 0,
                    is_dismissed            INTEGER NOT NULL DEFAULT 0,
                    discovery_theme_id      TEXT REFERENCES themes(theme_id) ON DELETE SET NULL,
                    fetched_at              INTEGER NOT NULL
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS sponsor_segments (
                    segment_uuid        TEXT PRIMARY KEY,
                    video_id            TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    category            TEXT NOT NULL,
                    action_type         TEXT NOT NULL,
                    start_sec           REAL NOT NULL,
                    end_sec             REAL NOT NULL,
                    votes               INTEGER NOT NULL DEFAULT 0
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS watch_history (
                    video_id            TEXT PRIMARY KEY,
                    watched_at          INTEGER NOT NULL,
                    progress_sec        INTEGER NOT NULL DEFAULT 0,
                    percent_watched     INTEGER NOT NULL DEFAULT 100,
                    allow_replay        INTEGER NOT NULL DEFAULT 0,
                    source              TEXT NOT NULL CHECK (source IN ('local', 'yt_history_sync', 'takeout', 'manual', 'tvos'))
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS epg_schedule (
                    slot_id             INTEGER PRIMARY KEY AUTOINCREMENT,
                    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    video_id            TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    start_time          INTEGER NOT NULL,
                    end_time            INTEGER NOT NULL,
                    curation_score      REAL NOT NULL,
                    UNIQUE (theme_id, start_time)
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS sponsorblock_stats (
                    stat_id             INTEGER PRIMARY KEY AUTOINCREMENT,
                    video_id            TEXT NOT NULL,
                    segment_uuid        TEXT NOT NULL,
                    category            TEXT NOT NULL,
                    saved_sec           REAL NOT NULL,
                    skipped_at          INTEGER NOT NULL
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS settings (
                    key                 TEXT PRIMARY KEY,
                    value_json          TEXT NOT NULL,
                    updated_at          INTEGER NOT NULL
                );
                """,
                // Operational quota & discovery cache tables
                """
                CREATE TABLE IF NOT EXISTS api_quota_ledger (
                    date_key            TEXT PRIMARY KEY,
                    total_units_used    INTEGER NOT NULL DEFAULT 0,
                    search_units_used   INTEGER NOT NULL DEFAULT 0
                );
                """,
                """
                CREATE TABLE IF NOT EXISTS discovery_cache (
                    query_key           TEXT PRIMARY KEY,
                    theme_id            TEXT NOT NULL,
                    video_ids_json      TEXT NOT NULL DEFAULT '[]',
                    cached_at           INTEGER NOT NULL
                );
                """,
                // Helpful query indexes
                "CREATE INDEX IF NOT EXISTS idx_videos_channel_id ON videos(channel_id);",
                "CREATE INDEX IF NOT EXISTS idx_videos_published_at ON videos(published_at);",
                "CREATE INDEX IF NOT EXISTS idx_epg_schedule_theme_start ON epg_schedule(theme_id, start_time);",
                "CREATE INDEX IF NOT EXISTS idx_epg_schedule_video_id ON epg_schedule(video_id);",
                "CREATE INDEX IF NOT EXISTS idx_sponsor_segments_video_id ON sponsor_segments(video_id);",
                "CREATE INDEX IF NOT EXISTS idx_theme_keyword_rules_theme_id ON theme_keyword_rules(theme_id);",
                "CREATE INDEX IF NOT EXISTS idx_discovery_cache_theme_id ON discovery_cache(theme_id);"
            ]
        ),
        DatabaseMigration(
            version: 2,
            name: "query_performance_indexes_v2",
            statements: [
                "CREATE INDEX IF NOT EXISTS idx_watch_history_source_pct ON watch_history(source, allow_replay, percent_watched);",
                "CREATE INDEX IF NOT EXISTS idx_watch_history_watched_at ON watch_history(watched_at DESC, video_id ASC);",
                "CREATE INDEX IF NOT EXISTS idx_videos_channel_flags ON videos(channel_id, is_unavailable, is_live_or_upcoming, is_dismissed);",
                "CREATE INDEX IF NOT EXISTS idx_videos_discovery_theme_id ON videos(discovery_theme_id) WHERE discovery_theme_id IS NOT NULL;",
                "CREATE INDEX IF NOT EXISTS idx_videos_published_at_id ON videos(published_at DESC, video_id ASC);",
                "CREATE INDEX IF NOT EXISTS idx_videos_candidates_published ON videos(published_at DESC, video_id ASC) WHERE is_unavailable = 0 AND is_live_or_upcoming = 0 AND is_dismissed = 0;",
                "CREATE INDEX IF NOT EXISTS idx_epg_schedule_theme_end ON epg_schedule(theme_id, end_time, start_time);",
                "CREATE INDEX IF NOT EXISTS idx_epg_schedule_end_time ON epg_schedule(end_time);",
                "CREATE INDEX IF NOT EXISTS idx_epg_schedule_start_end ON epg_schedule(start_time, end_time);",
                "CREATE INDEX IF NOT EXISTS idx_sponsorblock_stats_skipped_at ON sponsorblock_stats(skipped_at DESC, stat_id DESC);"
            ]
        ),
        DatabaseMigration(
            version: 3,
            name: "partial_channel_indexes_and_prune_redundant_v3",
            statements: [
                "CREATE INDEX IF NOT EXISTS idx_channels_blocked ON channels(title COLLATE NOCASE, channel_id) WHERE is_blocked = 1;",
                "CREATE INDEX IF NOT EXISTS idx_channels_subscribed ON channels(title COLLATE NOCASE, channel_id) WHERE is_subscribed = 1;",
                "DROP INDEX IF EXISTS idx_epg_schedule_theme_start;",
                "DROP INDEX IF EXISTS idx_videos_published_at;"
            ]
        ),
        DatabaseMigration(
            version: 4,
            name: "sponsor_fetch_metadata_v4",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS sponsor_fetch_metadata (
                    video_id                TEXT PRIMARY KEY REFERENCES videos(video_id) ON DELETE CASCADE,
                    fetched_at              INTEGER NOT NULL,
                    segment_count           INTEGER NOT NULL DEFAULT 0,
                    queried_all_categories  INTEGER NOT NULL DEFAULT 1
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_sponsor_fetch_metadata_fetched_at ON sponsor_fetch_metadata(fetched_at);"
            ]
        ),
        DatabaseMigration(
            version: 5,
            name: "sync_dirty_timestamps_and_index_cleanup_v5",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS sync_dirty_timestamps (
                    record_name             TEXT PRIMARY KEY,
                    mutated_at              INTEGER NOT NULL
                );
                """,
                "DROP INDEX IF EXISTS idx_watch_history_source_pct;",
                "DROP INDEX IF EXISTS idx_videos_channel_id;"
            ]
        ),
        DatabaseMigration(
            version: 6,
            name: "intelligent_feeds_and_personalization_v6",
            statements: [
                """
                CREATE TABLE IF NOT EXISTS feed_signals (
                    video_id                TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    source                  TEXT NOT NULL,
                    rank                    INTEGER NOT NULL DEFAULT 0,
                    topic_label             TEXT,
                    source_video_id         TEXT,
                    seen_at                 INTEGER NOT NULL,
                    PRIMARY KEY (video_id, source)
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_feed_signals_source_seen ON feed_signals(source, seen_at DESC, rank ASC);",
                "CREATE INDEX IF NOT EXISTS idx_feed_signals_seen_at ON feed_signals(seen_at DESC);",
                """
                CREATE TABLE IF NOT EXISTS smart_theme_assignments (
                    video_id                TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    theme_id                TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    confidence              REAL NOT NULL,
                    reason                  TEXT NOT NULL,
                    assigned_at             INTEGER NOT NULL,
                    PRIMARY KEY (video_id, theme_id)
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_smart_theme_assignments_theme ON smart_theme_assignments(theme_id, confidence DESC);",
                """
                CREATE TABLE IF NOT EXISTS video_interactions (
                    video_id                TEXT NOT NULL,
                    channel_id              TEXT NOT NULL,
                    kind                    TEXT NOT NULL,
                    recorded_at             INTEGER NOT NULL,
                    PRIMARY KEY (video_id, kind)
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_video_interactions_channel ON video_interactions(channel_id, recorded_at DESC);"
            ]
        ),
        DatabaseMigration(
            version: 7,
            name: "gemini_routing_and_channel_tags_v7",
            statements: [
                "ALTER TABLE themes ADD COLUMN routing_instructions TEXT;",
                "ALTER TABLE themes ADD COLUMN topic_tags TEXT NOT NULL DEFAULT '[]';",
                "ALTER TABLE smart_theme_assignments ADD COLUMN routing_source TEXT NOT NULL DEFAULT 'local_heuristic';",
                "ALTER TABLE smart_theme_assignments ADD COLUMN model_name TEXT;",
                "ALTER TABLE smart_theme_assignments ADD COLUMN model_confidence REAL;",
                """
                CREATE TABLE IF NOT EXISTS gemini_routing_cache (
                    video_id                TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    theme_id                TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
                    theme_profile_hash      TEXT NOT NULL,
                    video_content_hash      TEXT NOT NULL DEFAULT '',
                    model                   TEXT NOT NULL,
                    used_thumbnail          INTEGER NOT NULL DEFAULT 0,
                    decision                INTEGER NOT NULL CHECK (decision IN (0, 1)),
                    probability             REAL NOT NULL,
                    confidence              REAL NOT NULL,
                    quality_score           REAL,
                    reason                  TEXT,
                    evaluated_at            INTEGER NOT NULL,
                    PRIMARY KEY (video_id, theme_id, theme_profile_hash, model, used_thumbnail)
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_gemini_routing_cache_theme_hash ON gemini_routing_cache(theme_id, theme_profile_hash, model);",
                "CREATE INDEX IF NOT EXISTS idx_gemini_routing_cache_evaluated_at ON gemini_routing_cache(evaluated_at);",
                """
                CREATE TABLE IF NOT EXISTS gemini_usage_ledger (
                    date_key                TEXT PRIMARY KEY,
                    request_count           INTEGER NOT NULL DEFAULT 0,
                    candidates_evaluated    INTEGER NOT NULL DEFAULT 0,
                    input_tokens            INTEGER NOT NULL DEFAULT 0,
                    cached_tokens           INTEGER NOT NULL DEFAULT 0,
                    cache_hits              INTEGER NOT NULL DEFAULT 0,
                    errors_count            INTEGER NOT NULL DEFAULT 0,
                    updated_at              INTEGER NOT NULL DEFAULT 0
                );
                """
            ]
        ),
        DatabaseMigration(
            version: 8,
            name: "gemini_cost_and_video_language_v8",
            statements: [
                "ALTER TABLE gemini_usage_ledger ADD COLUMN estimated_cost_usd REAL NOT NULL DEFAULT 0.0;",
                "UPDATE gemini_usage_ledger SET estimated_cost_usd = (CAST(input_tokens AS REAL) / 1000000.0) * 0.10 WHERE input_tokens > 0 AND estimated_cost_usd = 0.0;",
                "ALTER TABLE videos ADD COLUMN language_code TEXT;",
                """
                CREATE TABLE IF NOT EXISTS gemini_story_pairs (
                    video_id_a              TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    video_id_b              TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
                    model                   TEXT NOT NULL,
                    is_same_story           INTEGER NOT NULL CHECK (is_same_story IN (0, 1)),
                    probability             REAL NOT NULL,
                    confidence              REAL NOT NULL,
                    evaluated_at            INTEGER NOT NULL,
                    PRIMARY KEY (video_id_a, video_id_b, model)
                );
                """,
                "CREATE INDEX IF NOT EXISTS idx_gemini_story_pairs_b ON gemini_story_pairs(video_id_b, model);",
                "CREATE INDEX IF NOT EXISTS idx_gemini_story_pairs_evaluated_at ON gemini_story_pairs(evaluated_at);"
            ]
        ),
        DatabaseMigration(
            version: 9,
            name: "gemini_authenticity_filter_and_perf_indexes_v9",
            statements: [
                "ALTER TABLE gemini_routing_cache ADD COLUMN authenticity_prob REAL;",
                "UPDATE gemini_usage_ledger SET estimated_cost_usd = (CAST(input_tokens AS REAL) / 1000000.0) * 0.10 WHERE input_tokens > 0 AND estimated_cost_usd < (CAST(input_tokens AS REAL) / 1000000.0) * 0.05;",
                "CREATE INDEX IF NOT EXISTS idx_gemini_routing_cache_auth ON gemini_routing_cache(model, authenticity_prob, video_id, evaluated_at) WHERE authenticity_prob IS NOT NULL;",
                "CREATE INDEX IF NOT EXISTS idx_gemini_story_pairs_model_eval ON gemini_story_pairs(model, evaluated_at);",
                "CREATE INDEX IF NOT EXISTS idx_video_interactions_recorded_at ON video_interactions(recorded_at DESC, video_id ASC);",
                "DROP INDEX IF EXISTS idx_video_interactions_channel;",
                "CREATE INDEX IF NOT EXISTS idx_smart_theme_assignments_assigned_at ON smart_theme_assignments(assigned_at);",
                "CREATE INDEX IF NOT EXISTS idx_theme_channels_channel_id ON theme_channels(channel_id, theme_id);"
            ]
        ),
        DatabaseMigration(
            version: 10,
            name: "video_recorded_livestream_v10",
            statements: [
                "ALTER TABLE videos ADD COLUMN is_recorded_livestream INTEGER NOT NULL DEFAULT 0;"
            ]
        )
    ]

    internal static func migrate(_ connection: SQLiteConnection) throws {
        let initialVersion = try connection.queryScalarInt("PRAGMA user_version;") ?? 0
        if initialVersion > latestVersion {
            throw DomainError.persistenceError(
                "Database schema version \(initialVersion) is newer than supported version \(latestVersion)."
            )
        }
        guard initialVersion < latestVersion else { return }

        let orderedMigrations = migrations.sorted { $0.version < $1.version }
        try connection.inTransaction {
            // Re-read PRAGMA user_version inside BEGIN IMMEDIATE to prevent concurrent openers
            // from racing and downgrading user_version or re-running non-idempotent DDL.
            let liveVersion = try connection.queryScalarInt("PRAGMA user_version;") ?? 0
            if liveVersion > latestVersion {
                throw DomainError.persistenceError(
                    "Database schema version \(liveVersion) is newer than supported version \(latestVersion)."
                )
            }
            for migration in orderedMigrations where migration.version > liveVersion {
                for sql in migration.statements {
                    try connection.execute(sql)
                }
                try connection.execute("PRAGMA user_version = \(migration.version);")
            }
        }
    }
}
