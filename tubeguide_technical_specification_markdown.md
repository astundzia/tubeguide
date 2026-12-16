# TubeGuide — The TV Guide for YouTube Premium
**Product, System Architecture & Parallel Implementation Plan**  
*Standalone Native macOS & Apple TV (tvOS) Monorepo Client (`github.com/astundzia/tubeguide`) with Content Themes, Electronic Program Guide Scheduling, Audio Normalization, and Native SponsorBlock*

---

## 1. Product Overview & Scope

**TubeGuide** is a native Swift + SwiftUI application suite for macOS and Apple TV (tvOS) built for YouTube Premium subscribers and maintained in a single shared repository (`https://github.com/astundzia/tubeguide`). It transforms YouTube into a classic multi-channel Electronic Program Guide (EPG) where every numbered television channel corresponds to a user-defined content theme, requiring zero external companion servers.

### 1.1 Core Objectives
* **Preserve YouTube Premium:** Authenticate with a Google account so playback stays ad-free, unlocks 1080p Enhanced Bitrate and 4K streams, and records watch history back to YouTube.
* **Theme-Driven TV Guide:** Group subscriptions and topic discovery results into numbered virtual TV channels (`CH 02`, `CH 04`, etc.) across a rolling timeline grid.
* **Deterministic Curation:** Schedule slots through a local scoring engine that respects watch status, normalized view-count weight, subscription ratio, creator variety, and upload recency.
* **Native Full-Screen & Living-Room Playback:** Support one-key full-screen playback on macOS, Siri Remote channel surfing on Apple TV, and a translucent on-screen mini-guide overlay.
* **Real-Time Audio Loudness Normalization:** Maintain consistent broadcast-grade loudness across disparate creators and channels using a real-time Web Audio / CoreAudio dynamics processing chain so quiet essays and loud tech intros play at a uniform target level.
* **Interactive On-Hover Playback Curation:** Provide a quick-action HUD when hovering over active video playback (or invoking quick actions on tvOS) to immediately skip the current video, hide a creator from the active theme, or block a channel globally with instant EPG schedule repair.
* **SponsorBlock Integration:** Fetch crowd-sourced segment timestamps via privacy-preserving hash-prefix queries, render colored markers on the scrub bar, auto-skip sponsor reads, and track total time saved.

### 1.2 Non-Goals (v1.0)
* Public App Store redistribution of unofficial stream extractors; all network retrieval operates strictly for personal authenticated single-user consumption.
* Multi-tenant cloud hosting; state lives locally in SQLite, macOS/tvOS Keychain, and optional private iCloud (CloudKit) sync between the user's own Mac and Apple TV.
* Social or creator tooling (live chat, comment authoring, video uploads, or vertical YouTube Shorts feeds).

---

## 2. System Architecture (macOS & Standalone tvOS)

TubeGuide shares a unified Swift core package (`TubeGuideCore`) across macOS and tvOS while tailoring the media-plane player to each Apple platform: an authenticated chrome-stripped `WKWebView` on macOS and a 100% standalone native `AVPlayer` + built-in Swift InnerTube & SponsorBlock engine on tvOS, synchronized via private iCloud (`CloudKit`).

```text
+-----------------------------------------------------------------------------------+
|                   Shared Swift Package: TubeGuideCore (macOS + tvOS)              |
|  - SQLite WAL Store & Deterministic EPG Scheduler                                 |
|  - CloudKit Private DB Sync (Themes, Curation Rules, Blocklists, Watch Ledger)    |
|  - Native SponsorBlock Hash-Prefix Client (CryptoKit SHA-256 + Segment Cache)     |
|  - Ingestion Clients (RSS Atom Poller, YouTube Data API v3, Swift InnerTube)      |
+-----------------------------------------+-----------------------------------------+
                                          |
                 +------------------------+------------------------+
                 v                                                 v
+-----------------------------------------+   +-------------------------------------+
|        macOS App Shell (SwiftUI)        |   |    Standalone tvOS App (SwiftUI)    |
| - Google OAuth PKCE + Persistent Cookie |   | - Google TV Device OAuth (/activate)|
| - Stripped WKWebView (up to 4K60/1080p+)|   | - Built-in VISIONOS/IOS InnerTube   |
| - Web Audio 3-Stage -16 LUFS Normalizer |   | - Native AVPlayer + Boundary Skips  |
| - Hover Quick-Curation HUD & AirPlay 2  |   | - MTAudioProcessingTap -16 LUFS DSP |
+-----------------------------------------+   +-------------------------------------+
```

### 2.1 Dual-Plane Authentication (macOS)
1. **Control Plane (Google OAuth 2.0 + PKCE):** Uses a personal Google Cloud project with the Desktop App loopback redirect (`http://127.0.0.1:<ephemeral_port>`) and the `https://www.googleapis.com/auth/youtube.readonly` scope. Access and refresh tokens reside in the macOS Keychain. In Google Cloud Console, the OAuth consent screen is set to **In Production** (external, unverified personal app) so refresh tokens do not expire after 7 days.
2. **Media Plane (Persistent `WKWebsiteDataStore`):** A one-time sign-in sheet opens `https://accounts.google.com` inside a persistent `WKWebsiteDataStore`. The resulting YouTube session cookies enable YouTube Premium entitlement checks, 1080p Enhanced Bitrate streams, and automatic server-side watch history updates during playback.

---

## 3. Data Ingestion & Watch History Sync

### 3.1 Subscription & Video Ingestion
1. **Subscription Sync:** On startup and once every 24 hours, TubeGuide calls `subscriptions.list` (`mine=true`, `maxResults=50`) to reconcile subscribed channel IDs, titles, and avatars.
2. **Zero-Quota Upload Polling:** Every 30 minutes, a background worker polls public Atom feeds (`https://www.youtube.com/feeds/videos.xml?channel_id=<ID>`) across up to 8 concurrent connections using `If-None-Match` (ETag) and `If-Modified-Since` headers so unchanged feeds return `304 Not Modified` at zero API quota cost.
3. **Batch Metadata Enrichment:** New video IDs enter an enrichment queue that calls `videos.list` (`part=contentDetails,statistics,snippet`, up to 50 IDs per request) to fetch exact ISO-8601 duration, view count, like count, category ID, tags, and live-broadcast status.
4. **Non-Subscribed Discovery:** When a theme permits non-subscribed content (`prefer_subscribed_channels < 1.0`), a background task runs `search.list` (`type=video`, `videoEmbeddable=true`) for that theme's discovery queries and caches results for 48 hours.

### 3.2 Three-Tier Watch History Detection
Because Google removed watch-history read endpoints from the official YouTube Data API v3, TubeGuide enforces **"Do not re-play already watched content"** across all devices via a unified `watch_history` table populated from three tiers:
1. **Local Playback Ledger (Real-Time):** As soon as playback inside TubeGuide (macOS or Apple TV) crosses `WATCHED_PROGRESS_THRESHOLD_PCT` (default `15%`) or `WATCHED_MIN_SECONDS` (default `60s`), the app writes `video_id` to `watch_history` with `source = 'local'`.
2. **Background Session History Sync (Every 30 Minutes & On Launch):** A hidden offscreen `WKWebView` sharing the authenticated `WKWebsiteDataStore` loads `https://www.youtube.com/feed/history`, parses `ytInitialData`, extracts rendered `videoId` entries and `percentDurationWatched` values from `thumbnailOverlayResumePlaybackRenderer`, and upserts them with `source = 'yt_history_sync'`. (On tvOS, this sync runs via InnerTube `/browse` for `FEhistory`).
3. **Historical Seed & Manual Override:** Settings provides a one-time import for Google Takeout's `watch-history.json` (`source = 'takeout'`) to seed prior watch history, alongside a right-click / long-press action on any guide slot to toggle `Mark as Watched` or `Allow Replay` (`source = 'manual'`).

### 3.3 YouTube Data API v3 Daily Quota Budget
Default personal Google Cloud projects allocate **10,000 units/day**. TubeGuide enforces strict daily ceilings in SQLite so background discovery cannot exhaust quota:

| Operation | Endpoint | Cost / Call | Frequency | Est. Daily Units |
| :--- | :--- | :--- | :--- | :--- |
| Sync 300 subscriptions | `subscriptions.list` | 1 unit / 50 subs | 1x / day | 6 units |
| Poll channel uploads | Public RSS/Atom XML | **0 units** | Every 30 min | 0 units |
| Enrich ~250 new uploads | `videos.list` (batch 50) | 1 unit / 50 videos | Incremental | 5 units |
| Theme discovery (max 30 queries) | `search.list` | 100 units / query | Cached 48h | 0 – 3,000 units |
| Enrich discovery results | `videos.list` (batch 50) | 1 unit / 50 videos | Incremental | 30 units |
| **Total Daily Consumption** | — | — | — | **11 – 3,041 units** |

---

## 4. Local Database Schema (SQLite)

The database operates with `PRAGMA journal_mode = WAL;` and `PRAGMA foreign_keys = ON;`. All timestamps are stored as UTC Unix epoch seconds (`INTEGER`).

```sql
CREATE TABLE channels (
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

CREATE TABLE themes (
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

CREATE TABLE theme_channels (
    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
    channel_id          TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    PRIMARY KEY (theme_id, channel_id)
);

CREATE TABLE theme_excluded_channels (
    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
    channel_id          TEXT NOT NULL REFERENCES channels(channel_id) ON DELETE CASCADE,
    excluded_at         INTEGER NOT NULL,
    PRIMARY KEY (theme_id, channel_id)
);

CREATE TABLE theme_keyword_rules (
    rule_id             INTEGER PRIMARY KEY AUTOINCREMENT,
    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
    rule_type           TEXT NOT NULL CHECK (rule_type IN ('include', 'exclude')),
    pattern             TEXT NOT NULL
);

CREATE TABLE videos (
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

CREATE TABLE sponsor_segments (
    segment_uuid        TEXT PRIMARY KEY,
    video_id            TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
    category            TEXT NOT NULL,
    action_type         TEXT NOT NULL,
    start_sec           REAL NOT NULL,
    end_sec             REAL NOT NULL,
    votes               INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE watch_history (
    video_id            TEXT PRIMARY KEY,
    watched_at          INTEGER NOT NULL,
    progress_sec        INTEGER NOT NULL DEFAULT 0,
    percent_watched     INTEGER NOT NULL DEFAULT 100,
    allow_replay        INTEGER NOT NULL DEFAULT 0,
    source              TEXT NOT NULL CHECK (source IN ('local', 'yt_history_sync', 'takeout', 'manual', 'tvos'))
);

CREATE TABLE epg_schedule (
    slot_id             INTEGER PRIMARY KEY AUTOINCREMENT,
    theme_id            TEXT NOT NULL REFERENCES themes(theme_id) ON DELETE CASCADE,
    video_id            TEXT NOT NULL REFERENCES videos(video_id) ON DELETE CASCADE,
    start_time          INTEGER NOT NULL,
    end_time            INTEGER NOT NULL,
    curation_score      REAL NOT NULL,
    UNIQUE (theme_id, start_time)
);

CREATE TABLE sponsorblock_stats (
    stat_id             INTEGER PRIMARY KEY AUTOINCREMENT,
    video_id            TEXT NOT NULL,
    segment_uuid        TEXT NOT NULL,
    category            TEXT NOT NULL,
    saved_sec           REAL NOT NULL,
    skipped_at          INTEGER NOT NULL
);

CREATE TABLE settings (
    key                 TEXT PRIMARY KEY,
    value_json          TEXT NOT NULL,
    updated_at          INTEGER NOT NULL
);
```

---

## 5. Curation & EPG Scheduling Engine

The scheduler maintains a rolling schedule from `now - 2 hours` through `now + 24 hours` for every active theme. Past and currently airing slots remain immutable unless the user clicks **Rebuild Schedule**.

### 5.1 Step 1 — Candidate Filtering (Hard Rules)
For a target theme $T$, a video $v$ enters the candidate pool only when all seven conditions hold:
1. **Availability & Dismissal:** `v.is_unavailable == 0`, `v.is_live_or_upcoming == 0`, and `v.is_dismissed == 0`.
2. **Channel Blocklist Filter:** The video's parent creator must have `channels.is_blocked == 0` (global blocklist) and must not appear in `theme_excluded_channels` for theme $T$ (per-theme channel mute).
3. **Duration Bounds:** `v.raw_duration_sec` lies between `T.min_duration_sec` and `T.max_duration_sec`, and `v.is_short <= T.allow_shorts`.
4. **Theme Membership:** Either `v.channel_id` maps to $T$ in `theme_channels`, `v.discovery_theme_id == T.theme_id`, or `v.title` / `v.tags_json` matches an `include` rule for $T$ with zero matching `exclude` rules.
5. **Watch Filter (`do_not_replay_watched`):** When enabled, `v.video_id` must not exist in `watch_history` with `allow_replay == 0` and `percent_watched >= watched_threshold_pct` (default `15%`).
6. **Schedule Deduplication:** `v.video_id` must not appear in `epg_schedule` across any theme within the past or upcoming `SCHEDULE_DEDUP_HOURS` (default `72` hours).
7. **Recency Window (`content_recency_window`):** `v.published_at >= now - window_sec` (`7d`, `30d`, `180d`, `365d`, or `all_time`). If fewer than `MIN_CANDIDATE_POOL_SIZE` (default `15`) videos pass, the engine steps the recency window out by one tier until `all_time`, without ever relaxing the watched-video or blocked-channel filters.

### 5.2 Step 2 — Subscription Pool Split (`prefer_subscribed_channels`)
Let $p_{\text{sub}} \in [0.0, 1.0]$ represent the **Prefer subscribed channels** setting (default `0.80`). Eligible candidates partition into $P_{\text{sub}}$ (`is_subscribed == 1`) and $P_{\text{disc}}$ (`is_subscribed == 0`). For each slot, the scheduler draws from $P_{\text{sub}}$ with probability $p_{\text{sub}}$ and from $P_{\text{disc}}$ with probability $1 - p_{\text{sub}}$, falling back to the non-empty pool when needed. At $p_{\text{sub}} = 1.0$, non-subscribed videos never schedule and background `search.list` queries pause completely.

### 5.3 Step 3 — Normalized View & Composite Scoring (`prefer_higher_viewed_content`)
Because niche technical channels and mainstream entertainment channels differ by orders of magnitude in raw view count, view performance blends within-theme percentile rank and within-channel relative performance:

$$V_{\text{norm}}(v) = 0.5 \cdot \text{Pct}_{\text{theme}}\!\left(\log_{10}(\text{views}_v + 1)\right) + 0.5 \cdot \text{Pct}_{\text{channel}}\!\left(\frac{\text{views}_v}{\max(\text{median\_views}_c, 1)}\right)$$

Each candidate receives a composite curation score $S(v) \in [0, 1]$:

$$S(v) = \frac{w_{\text{views}} \cdot V_{\text{norm}}(v) + w_{\text{fresh}} \cdot F(v) + w_{\text{eng}} \cdot E(v)}{w_{\text{views}} + w_{\text{fresh}} + w_{\text{eng}}} + J$$

* $w_{\text{views}} \in \{0.0, 0.5, 1.0, 1.5, 2.0\}$: Controlled by the 5-stop **Prefer higher viewed content** slider.
* $F(v) \in [0.0, 1.0]$: Exponential freshness decay $2^{-\text{age\_days} / \tau}$ where half-life $\tau$ equals half of the active recency window ($w_{\text{fresh}} = 0.6$).
* $E(v) \in [0.0, 1.0]$: Percentile rank of `like_count / max(view_count, 1)` within the theme candidate pool ($w_{\text{eng}} = 0.4$).
* $J \in [-0.03, +0.03]$: Deterministic PRNG jitter seeded by `(date, theme_id, slot_index)`.

### 5.4 Step 4 — Creator Variety & Effective Duration Packing
* **Creator Cooldown (`dynamic_mix_creator_variety`):** Any `channel_id` scheduled in the preceding `CREATOR_COOLDOWN_SLOTS` (default `2`) on the same theme is skipped unless fewer than 3 distinct creators remain in the candidate pool.
* **SponsorBlock-Adjusted Slot Duration:** Before committing a slot, the engine prefetches SponsorBlock segments, merges overlapping intervals across categories set to `Auto-Skip`, and sets:
  $$\text{effective\_duration\_sec} = \max\!\left(60,\; \text{raw\_duration\_sec} - \sum \text{skipped\_intervals}\right)$$
  Slot `end_time` equals `start_time + effective_duration_sec`.

---

## 6. Media Playback & SponsorBlock Engine (macOS)

### 6.1 Full-Page `WKWebView` Chrome Stripping
Rather than loading `/embed/` URLs—which fail on channels that disable external embeds and frequently omit YouTube Premium's `1080p Premium` enhanced bitrate stream—TubeGuide loads `https://www.youtube.com/watch?v=<ID>` inside its persistent `WKWebView` and injects a `WKUserScript` at `atDocumentStart`:
* **Injected CSS:** Sets `html, body { overflow: hidden !important; background: #000 !important; }`, hides `#masthead-container`, `#secondary`, `#below`, `#comments`, `.ytp-chrome-top`, `.ytp-endscreen-content`, and `.ytp-ce-element`, and pins `#movie_player` and `video.html5-main-video` to `position: fixed; inset: 0; width: 100vw; height: 100vh; z-index: 999999;`.
* **Quality Enforcement:** Calls `player.setPlaybackQualityRange(preferredQuality, preferredQuality)` supporting `hd2160`, `hd1440`, `hd1080`, and selects the `1080p Premium` enhanced bitrate track when present.

### 6.2 SponsorBlock Privacy API & Skip Bridge
1. **Hash-Prefix Lookup:** Computes `SHA256(video_id)` and queries `GET https://sponsor.ajay.app/api/skipSegments/<first_4_hex_chars>?categories=[...]` with a `2000ms` timeout, filtering locally for the exact `video_id` so the user's watch stream is never exposed to third-party servers in plaintext.
2. **Bidirectional JS Bridge (`window.webkit.messageHandlers.tubeguide`):** Streams `4 Hz` player telemetry to render colored SponsorBlock markers on the native scrub bar, executes instant seeks when `currentTime` enters `[seg.start, seg.end - 0.25)`, logs time saved to `sponsorblock_stats`, and suppresses auto-skip for `10s` after any manual user scrub into a segment.

### 6.3 Real-Time Audio Loudness Normalization
YouTube creators upload audio across wide dynamic ranges—some videos peak near `-6 LUFS` while quiet essays or older retro hardware reviews sit below `-22 LUFS`, and YouTube's built-in *Stable Volume* only attenuates loud uploads without boosting quiet ones. TubeGuide attaches a real-time broadcast loudness normalization stage targeting **`-16 LUFS`** (or `-14 LUFS` in *Late Night Boost* preset):
* **Web Audio Graph Injection (macOS `WKWebView`):** When `video.html5-main-video` attaches, the injected controller binds an `AudioContext` via `createMediaElementSource(video)` and routes audio through a three-stage DSP chain before `audioCtx.destination`:
  1. **YouTube Telemetry Pre-Gain:** Reads YouTube's internal `player.getStatsForNerds().volume_normalized` / `contentLoudnessDb` metadata when present to set an immediate baseline Makeup Gain node (`GainNode`) without pumping artifacts at video start.
  2. **RMS / K-Weighted Loudness Follower & Automatic Gain Control (AGC):** Samples rolling `400ms` momentary and `3000ms` short-term RMS windows via an `AudioWorkletNode` (with `AnalyserNode` fallback), smoothly adjusting makeup gain up to `+12 dB` (slewed at `1.5 dB/sec` and gated below `-50 dBFS` noise floor so silent pauses do not hiss).
  3. **Lookahead Dynamics Compressor & Brickwall Limiter:** A two-stage `DynamicsCompressorNode` chain (gentle leveling compressor at `threshold: -20 dB, knee: 12 dB, ratio: 3.5:1, attack: 10ms, release: 250ms` followed by a safety true-peak limiter at `threshold: -1.0 dB, knee: 0 dB, ratio: 20:1, attack: 1ms, release: 80ms`) prevents clipping on sudden laughter, explosions, or sound effects.
* **Per-Creator Trim Memory & Bypass:** Users can toggle normalization directly from the player hover HUD or Settings (`Off`, `Standard Broadcast -16 LUFS`, `Night Mode -14 LUFS + Tight Dynamic Range`). Music themes (`Music & Live`) can optionally default to `Attenuate Only (Preserve Dynamics)` so musical crescendos are not flattened.

---

## 7. User Interface Specification (macOS)

### 7.1 Global Window Chrome & Navigation
* **Dimensions & Theme:** Minimum `1180 x 740 pt` (default `1440 x 900 pt`), dark broadcast palette (`#121417` surface, `#1B1F24` panels, `#2A3038` 1px hairline borders).
* **Top Bar:** Application title, verified `YouTube Premium` pill badge, signed-in Google account indicator, and global search bar (`Cmd+K`).
* **Left Sidebar (`220 pt`):** Primary navigation (`Live Guide`, `Themes & Channels`, `SponsorBlock Stats`, `Full Screen Mode (F)`, `Watch History`, `Settings`) plus quick-jump pills under `ACTIVE THEMES`.
* **Status Footer (`28 pt`):** Premium sync indicator, active keyboard shortcut hints, AirPlay / Apple TV connection badge, and live SponsorBlock time-saved counter.

### 7.2 Live Guide (Split-Deck EPG)
* **Top Deck (45% height):** Left `16:9` embedded player with colored SponsorBlock scrub bar overlays (`#2ECC71` Sponsor, `#F1C40F` Self-Promo, `#00CEC9` Intro/Intermission, `#9B59B6` Endcards, `#E84393` Interaction) and interactive on-hover quick-action overlay; right *Now Airing* metadata card with channel header, title, time remaining, `Next up` slot, live audio gain telemetry badge (e.g., `Norm: +4.2 dB • -16 LUFS`), and live SponsorBlock skip log.
* **Bottom Deck (55% height):** Sticky 30-minute time ruler with live `LIVE: HH:MM PM` badge and vertical red playhead line; sticky `190 pt` channel column with numbered color badges; horizontally scrollable program cells sized proportionally to `effective_duration_sec` (`1 min = 8 pt` default zoom).

### 7.3 Interactive On-Hover Video Playback Overlay (Quick Curation HUD)
Moving the cursor over the active video player (in both the Split-Deck mini-player and macOS Full Screen Mode) fades in a translucent upper-right & bottom control HUD within `120ms` (and auto-hides after `2.5s` of pointer inactivity). This lets the viewer curate the channel mid-playback without opening menus:
* **Primary Hover Pill Bar (Top-Left / Top-Right Overlay):**
  * **`Skip Video` (`N` key):** Immediately terminates the current video, marks it watched/skipped in `watch_history` (or `videos.is_dismissed = 1` if watched under `15s` so it never resurfaces), shifts or fills the active channel's timeline seamlessly, and starts the next scheduled slot within `400ms`.
  * **`Don't Show Channel` Split Dropdown:** Clicking opens a crisp two-option popover:
    1. *Hide "<Creator Name>" from this Theme (`CH XX`):* Inserts into `theme_excluded_channels`, purges all upcoming slots from that creator on the active theme, backfills replacement slots immediately, and skips to the next video.
    2. *Block "<Creator Name>" Across All Channels:* Sets `channels.is_blocked = 1`, removes the creator from every theme's rolling 24-hour schedule, skips the active video immediately, and presents a 6-second non-blocking `Undo` toast at the bottom of the player.
  * **`Not Interested / Never Play Video`:** Marks `videos.is_dismissed = 1` without blocking the creator, advancing immediately to the next video.
  * **`Audio Norm` Quick Toggle Badge:** Displays live loudness status (`Norm ON` / `Night` / `Off`) with one-click cycle and real-time gain reduction/boost meter.
  * **`Restart from 0:00` & `Open on YouTube`:** Secondary overflow menu (`•••`) for jumping to the start of a live-clock-synced slot, toggling `Allow Replay`, or copying the video URL.
* **Undo & Blocked Channels Management:** Every destructive hover action (`Skip`, `Hide from Theme`, `Block Channel`) triggers an ephemeral `6s` toast notification with a one-click **Undo** button, and all hidden/blocked creators remain editable under `Settings -> Guide & Content Curation -> Manage Blocked & Muted Channels`.

### 7.4 Settings / Options Page
Organized into five sub-tabs with auto-save plus an explicit **Save & Apply to Live Guide** rebuild trigger:
1. **General:** Launch at login, RSS poll interval, EPG zoom scale, iCloud (`CloudKit`) sync status & manual push/pull trigger, and database backup.
2. **Guide & Content Curation:**
   * **Do not re-play already watched content** (toggle, default `ON`, plus watched threshold stepper at `15%`).
   * **Prefer higher viewed content** (5-stop slider: `Off` to `Maximum Priority`, default `High Priority`).
   * **Prefer subscribed channels** (stepped slider `0% – 100%`, default `80%`).
   * **Dynamic mix of creator variety** (toggle, default `ON`).
   * **Content Recency Window** (dropdown: `Past Week`, `Past Month`, `Past 6 Months`, `Past Year`, `Anytime Classic`).
   * **Blocked & Theme-Muted Channels Manager:** Searchable drawer listing all creators muted via the player's *Don't Show Channel* hover action, with one-click restore per theme or globally.
3. **Playback, Audio & Full Screen:**
   * **Default Video Quality:** `1080p Enhanced Bitrate (YouTube Premium)`, `1440p`, `2160p 4K`.
   * **Audio Loudness Normalization:** Segmented mode selector (`Off`, `Standard Broadcast (-16 LUFS)`, `Late Night Boost (-14 LUFS + Dynamic Compression)`, `Attenuate Only`) plus per-theme override support for Music channels.
   * **Full Screen & Tuning:** **Launch full screen directly on video selection**, **Continuous Play (Auto-Play Next)**, and channel tuning mode (`Start from 0:00` vs. `Sync to Live Guide Clock`).
4. **SponsorBlock:** Master auto-skip toggle plus per-category rules (`Auto-Skip`, `Prompt to Skip`, `Seekbar Only`, `Off`).
5. **Account & Sync:** OAuth credentials, live daily API quota meter, media session health, Google Takeout JSON importer, iCloud sync diagnostics, and remote InnerTube client-profile version override.

---

## 8. Standalone Apple TV (tvOS) Architecture

Because Apple excludes `WKWebView` and WebKit from the tvOS SDK, TubeGuide for Apple TV runs as a **100% standalone native SwiftUI + `AVPlayer` application** with zero dependency on a Mac companion daemon or external server. Both stream extraction (via a built-in Swift InnerTube client) and SponsorBlock skipping execute directly on the Apple TV, while private iCloud (`CloudKit`) keeps themes, channel lineups, blocklists, and watch history synchronized with the macOS app.

> **Standalone tvOS Design Guarantee:** Your MacBook can remain powered off or away from home while you watch on Apple TV. Authentication, feed refresh, SponsorBlock hash-prefix queries, EPG scheduling, `-16 LUFS` audio loudness normalization, and watch-history telemetry all execute natively on tvOS. (AirPlay 2 from macOS also remains supported automatically for zero-install second-screen casting.)

### 8.1 Built-In tvOS Google Device-Code OAuth
* **Zero-Keyboard Sign-In (`youtube.com/activate`):** On first launch, the tvOS app initiates Google's OAuth 2.0 TV & Limited-Input Device flow, displaying an 8-character activation code and scannable QR code on the TV. Once approved on a phone or Mac, the tvOS app persists the OAuth access and refresh tokens inside the tvOS Keychain.
* **Authenticated Bearer Context:** Every InnerTube request attaches `Authorization: Bearer <access_token>`, validating YouTube Premium entitlement (ad-free manifests) and linking playback directly to the user's Google account.

### 8.2 Built-In Swift InnerTube Client & Hot-Swappable Profiles
1. **HLS Stream Extraction (`POST /youtubei/v1/player`):** Desktop `WEB` streams require dynamic JavaScript signature deciphering and browser BotGuard `poToken` generation unavailable on tvOS. Instead, TubeGuide's built-in `InnerTubeClient` submits authenticated player requests impersonating Apple's `VISIONOS` (primary) or `IOS` (fallback) client context. YouTube returns pre-signed adaptive HLS master playlists (`streamingData.hlsManifestUrl` as `.m3u8` up to **1080p60 H.264**) playable natively in hardware by `AVPlayer` with zero JavaScript cipher execution.
2. **Quota-Free Feed & Watch History Sync (`POST /youtubei/v1/browse`):** In addition to shared RSS polling, the tvOS target queries `FEsubscriptions` and `FEhistory` directly through InnerTube, extracting cross-device watched video IDs and `percentDurationWatched` overlays without consuming daily YouTube Data API v3 quota units.
3. **Watch-Time & History Writeback (`/api/stats/watchtime`):** Because `AVPlayer` plays raw HLS manifests, `PlaybackTelemetryTracker` parses `playbackTracking.videostatsPlaybackUrl` and `videostatsWatchtimeUrl` from the `/player` response, generates a 16-character Client Playback Nonce (`cpn`), fires an initial playback ping on stream start, and transmits watch-time heartbeats every `30s` (plus on pause/channel switch) so YouTube's server-side watch history updates accurately across all devices.
4. **Hot-Swappable Client Profile Config:** Because YouTube periodically deprecates older client version strings, InnerTube profile headers (`clientName`, `clientVersion`, `userAgent`, `osVersion`) load dynamically from iCloud Key-Value Store (`NSUbiquitousKeyValueStore`) or an optional raw GitHub JSON URL in `astundzia/tubeguide`, falling back to compiled defaults so client version bumps never require an Xcode rebuild.

### 8.3 Direct Native SponsorBlock Engine on tvOS
* **On-Device Hash-Prefix Lookup:** Using Apple's `CryptoKit`, the tvOS app computes `SHA256(video_id)` and calls `GET https://sponsor.ajay.app/api/skipSegments/<4_hex_prefix>?categories=[...]` directly via `URLSession`, caching matched segments in the local SQLite database inside `Library/Caches/TubeGuide/` so future 24-hour EPG slots compute accurate `effective_duration_sec` durations locally.
* **Dual-Observer Frame-Accurate `AVPlayer` Skips:** When an `AVPlayerItem` loads, `SponsorBlockAVCoordinator` registers every segment start boundary via `AVPlayer.addBoundaryTimeObserver(forTimes:queue:using:)` at timescale `600`, backed by a `0.25s` `addPeriodicTimeObserver` to catch segments starting at `0.0s` or landed on via manual scrubbing. Entering an `auto_skip` range invokes `player.seek(to: endCMTime, toleranceBefore: .zero, toleranceAfter: .zero)` (or toggles `player.isMuted` for `mute` actions), logs time saved, and displays a 4-second top-right HUD toast (`Skipped Sponsor • Press Back to Undo`) with a 10-second manual-scrub grace lock.
* **Timeline Markers:** Segment ranges map onto custom colored category ticks on the SwiftUI transport bar (and optional `AVPlayerItem.interstitialTimeRanges` markers).

### 8.4 Native tvOS Audio Loudness Normalization (`-16 LUFS`)
On Apple TV, TubeGuide attaches an `AVAudioMix` with a real-time CoreAudio `MTAudioProcessingTap` directly to each `AVPlayerItem`'s audio track:
* **Pre-Gain + CoreAudio Dynamics Chain:** Applies initial makeup offset from InnerTube's `playerConfig.audioConfig.loudnessDb` field when supplied, followed by a rolling `400ms`/`3000ms` RMS envelope follower (up to `+12 dB` boost gated at `-50 dBFS`) feeding Apple's hardware-accelerated `kAudioUnitSubType_DynamicsProcessor` and `kAudioUnitSubType_PeakLimiter` AudioUnits at a `-1.0 dBFS` ceiling.

### 8.5 CloudKit Sync & tvOS Cache Resilience
tvOS restricts permanent local file storage to ephemeral caches (`Library/Caches`), which tvOS may purge when disk space runs low while the app is closed. TubeGuide maps all durable user state to a private `CKContainer` (`iCloud.com.astundzia.tubeguide`):
* **Synced Durable Records (CloudKit Private DB):** `Theme` definitions, channel numbers, `ThemeChannel` memberships, `BlockedChannel` / `ThemeExcludedChannel` rules, global settings sliders, and compact `WatchLedgerEntry` records (`CKSyncEngine` delta sync).
* **Ephemeral Reconstructible Cache (`Library/Caches` SQLite):** Enriched video metadata, cached SponsorBlock segments, and the rolling 24-hour `epg_schedule`—all automatically rebuilt on launch if tvOS ever evicts the cache.

### 8.6 tvOS 10-Foot User Interface & Siri Remote Controls
* **Typography & Safe Areas:** Built for 10-foot viewing inside tvOS `60 pt` horizontal / `90 pt` vertical safe zones using `29 pt` body text, `38 pt` headers, and crisp high-contrast focus borders.
* **Siri Remote Interaction Map:**
  * **Clickpad Ring Up / Down (Full Screen):** Instant channel surf (`CH+` / `CH-`) with the retro upper-left channel banner OSD (`CH 04 • SCIENCE & SPACE`).
  * **Clickpad Swipe Down (Quick Curation & Audio Bar):** Reveals top focusable pills for **`Skip Video`**, **`Hide Creator from Theme`**, **`Block Channel Globally`**, and **`Audio Normalization Mode`**.
  * **Clickpad Swipe Up:** Slides up the translucent 4-row **Mini-Guide Drawer** over the bottom 40% of live playback.
  * **Long-Press Play/Pause:** Marks current video watched and jumps immediately to the next scheduled slot.
* **tvOS Top Shelf Extension:** Exposes live `ON NOW` channel cards on the Apple TV Home Screen that deep-link (`tubeguide://tune/ch/04`) straight into full-screen playback.

---

## 9. Keyboard & Siri Remote Input Matrix

| macOS Key / Shortcut | Apple TV Siri Remote | Context | Action |
| :--- | :--- | :--- | :--- |
| `F` | `Select` on active slot | Global / Guide | Toggle Full Screen Mode |
| `Space` or `K` | `Play/Pause` | Global / Player | Play / Pause active video |
| `Up` / `Down` | Clickpad Ring `Up` / `Down` | Full Screen | Surf to previous / next active themed TV channel |
| `0`–`9` (2 digits) | — | Guide / Full Screen | Direct numeric channel tune (e.g., `04` tunes to `CH 04`) |
| `G` | Clickpad `Swipe Up` | Full Screen | Toggle translucent bottom 4-row Mini-Guide overlay |
| `W` or `N` | Long-press `Play/Pause` (or Swipe Down → Skip) | Guide / Player | Skip current video immediately & advance to next slot |
| `Shift + B` | Swipe Down → `Don't Show Channel` | Player / Full Screen | Block creator globally or hide from active theme (with Undo) |
| `Shift + A` | Swipe Down → `Audio Norm` | Player / Full Screen | Cycle Audio Normalization (`-16 LUFS` / `Night` / `Off`) |
| `S` | Clickpad `Center` on Prompt | Player / Full Screen | Confirm skip on a prompted SponsorBlock segment (or Undo skip) |

---

## 10. Named Configuration Constants

All operational thresholds are centralized in a single typed configuration table with overrides stored in `settings`:

| Constant Name | Default | Description |
| :--- | :--- | :--- |
| `RSS_POLL_INTERVAL_SEC` | `1800` | Background Atom feed poll cadence (30 minutes) |
| `RSS_MAX_CONCURRENCY` | `8` | Maximum parallel HTTP requests during RSS refresh |
| `HISTORY_SYNC_INTERVAL_SEC` | `1800` | Cadence for hidden `WKWebView` `/feed/history` sync |
| `WATCHED_PROGRESS_THRESHOLD_PCT` | `15` | Playback percentage that marks a video as watched |
| `WATCHED_MIN_SECONDS` | `60` | Minimum playback seconds that marks a long video as watched |
| `EPG_PAST_HORIZON_SEC` | `7200` | Retained past guide window visible on timeline (2 hours) |
| `EPG_FUTURE_HORIZON_SEC` | `86400` | Pre-scheduled future guide window (24 hours) |
| `SCHEDULE_DEDUP_HOURS` | `72` | Minimum hours before an unwatched video can reappear |
| `MIN_CANDIDATE_POOL_SIZE` | `15` | Minimum eligible videos before recency window steps out one tier |
| `CREATOR_COOLDOWN_SLOTS` | `2` | Minimum intervening slots before the same creator repeats |
| `MAX_DAILY_SEARCH_QUOTA_UNITS` | `3000` | Hard daily ceiling on `search.list` discovery API units |
| `SPONSORBLOCK_TIMEOUT_MS` | `2000` | Non-blocking HTTP timeout for SponsorBlock segment lookups |
| `SPONSORBLOCK_MANUAL_SEEK_GRACE_SEC` | `10` | Grace window after manual scrub into a skipped segment |
| `AUDIO_NORM_TARGET_LUFS` | `-16.0` | Default broadcast loudness normalization target (`-14.0` in Night Mode) |
| `AUDIO_NORM_MAX_MAKEUP_GAIN_DB` | `12.0` | Maximum upward gain boost applied to quiet videos above noise gate |
| `AUDIO_NORM_NOISE_GATE_DBFS` | `-50.0` | Silence threshold below which upward AGC gain freezes to prevent hiss |
| `HOVER_HUD_AUTOHIDE_MS` | `2500` | Pointer inactivity timeout before the on-hover player overlay fades out |
| `CURATION_ACTION_UNDO_WINDOW_SEC` | `6` | Duration of the Undo toast after skipping or blocking a channel |
| `INNERTUBE_PRIMARY_CLIENT_PROFILE` | `VISIONOS` | Default Apple HLS InnerTube client profile on tvOS (fallback: `IOS`) |
| `INNERTUBE_WATCHTIME_HEARTBEAT_SEC` | `30` | Interval for tvOS `/api/stats/watchtime` progress pings to YouTube |
| `CLOUDKIT_CONTAINER_ID` | `iCloud.com.astundzia.tubeguide` | Shared private CloudKit container for macOS & tvOS state sync |

---

## 11. Monorepo Architecture & Parallel Implementation Plan

All code lives in a single repository: `https://github.com/astundzia/tubeguide`. To maximize parallel development across independent contributors or coding agents without merge collisions, the codebase is partitioned into decoupled Swift Package Manager (SPM) targets inside `Packages/TubeGuideCore` alongside thin platform app shells in `Apps/`. Every module communicates strictly through protocol contracts defined in Wave 0.

### 11.1 Repository Layout (`github.com/astundzia/tubeguide`)

```text
tubeguide/
├── .github/workflows/               # Parallel macOS + tvOS build & unit test CI
├── Package.swift                    # Root SPM workspace for headless core modules & tests
├── TubeGuide.xcodeproj              # Thin Xcode project wiring macOS, tvOS, and TopShelf targets
├── Packages/
│   └── TubeGuideCore/
│       ├── Domain/                  # Pure value types, protocols, ConfigConstants (zero deps)
│       ├── Persistence/             # SQLite WAL engine, migrations, repositories
│       ├── CloudSync/               # CKSyncEngine private CloudKit adapter
│       ├── Auth/                    # macOS PKCE OAuth + tvOS Device-Code OAuth + Keychain
│       ├── Ingestion/               # RSS Atom poller + YouTube Data API v3 batch client
│       ├── InnerTube/               # Swift VISIONOS/IOS player, browse, watchtime, remote profile
│       ├── SponsorBlock/            # CryptoKit SHA-256 prefix client + segment interval merger
│       ├── Scheduler/               # Curation filter, normalized scorer, 24h EPG slot packer
│       └── AudioDSP/                # CoreAudio MTAudioProcessingTap (-16 LUFS) + WebAudio JS DSP
└── Apps/
    ├── SharedUI/                    # Design tokens, color badges, shared ViewModels
    ├── TubeGuideMac/                # macOS SwiftUI shell, stripped WKWebView, Hover Curation HUD
    ├── TubeGuideTV/                 # tvOS SwiftUI 10-foot shell, AVPlayer + Boundary Skip coordinator
    └── TubeGuideTVTopShelf/         # tvOS Top Shelf ON NOW extension
```

### 11.2 Execution Waves & Small Parallel Work Units
Work is organized into **25 small, self-contained PR units across 6 waves**. After Wave 0 establishes shared domain protocols (taking ~0.5 day), **up to 7 tracks can execute concurrently** with mocked protocol boundaries and independent unit test suites.

| Unit ID | Wave | Module / Directory | Scope & Deliverable (Single PR Unit) | Depends On |
| :--- | :--- | :--- | :--- | :--- |
| **W0-1** | Wave 0 | `Repo & CI` | Initialize `Package.swift`, `TubeGuide.xcodeproj` (macOS + tvOS schemes), SwiftLint, and GitHub Actions CI matrix building both platforms. | None |
| **W0-2** | Wave 0 | `Core/Domain` | Define immutable models (`Channel`, `Theme`, `Video`, `EPGSlot`, `SponsorSegment`), `ConfigConstants`, and service protocols (`VideoRepository`, `StreamResolving`, `SegmentProviding`, `AuthProviding`). | W0-1 |
| **W1-1** | Wave 1 (Parallel) | `Core/Persistence` | SQLite WAL connection pool (resolving `Application Support` on macOS vs. `Library/Caches` on tvOS), schema migrations, and CRUD repositories + in-memory SQLite tests. | W0-2 |
| **W1-2** | Wave 1 (Parallel) | `Core/SponsorBlock` | `CryptoKit` 4-hex SHA-256 prefix REST client, JSON decoder, overlapping interval merger, and `effective_duration_sec` calculator + fixture tests. | W0-2 |
| **W1-3** | Wave 1 (Parallel) | `Core/Auth-Mac` | macOS Google OAuth 2.0 loopback PKCE authenticator, token auto-refresh actor, and shared Keychain credential store. | W0-2 |
| **W1-4** | Wave 1 (Parallel) | `Core/Auth-TV` | tvOS Google OAuth Device-Code flow (`/device/code` polling + QR generator) writing to shared Keychain credential store. | W0-2 |
| **W1-5** | Wave 1 (Parallel) | `Core/Ingestion-RSS` | 8-way concurrent YouTube Atom XML feed parser with `ETag` / `If-Modified-Since` `304` handling. | W0-2 |
| **W1-6** | Wave 1 (Parallel) | `Core/InnerTube` | Swift `InnerTubeClient` supporting `VISIONOS`/`IOS` `/player` HLS manifest extraction, `/browse` (`FEsubscriptions`, `FEhistory`), and remote JSON profile hot-swap loader. | W0-2 |
| **W1-7** | Wave 1 (Parallel) | `Core/AudioDSP` | Standalone audio normalization deliverables: (a) Web Audio 3-stage AGC + compressor JS bundle for macOS, and (b) CoreAudio `MTAudioProcessingTap` `-16 LUFS` processor for tvOS. | W0-2 |
| **W2-1** | Wave 2 (Parallel) | `Core/Ingestion-API` | YouTube Data API v3 client (`subscriptions.list`, 50-ID batched `videos.list`, 48h-cached `search.list`) with SQLite daily quota ledger enforcement. | W1-1, W1-3 |
| **W2-2** | Wave 2 (Parallel) | `Core/Scheduler` | Deterministic EPG Curation Engine: 7 hard candidate filters, $p_{\text{sub}}$ pool split, dual-percentile view scorer, 2-slot creator cooldown, rolling 24h slot packer, and instant mid-stream schedule repair on skip/block. | W1-1, W1-2 |
| **W2-3** | Wave 2 (Parallel) | `Core/CloudSync` | `CKSyncEngine` adapter syncing `Theme`, settings, blocklists, and `WatchLedgerEntry` deltas across macOS and tvOS with conflict-free last-writer-wins timestamps. | W1-1 |
| **W2-4** | Wave 2 (Parallel) | `Core/Telemetry` | Google Takeout `watch-history.json` streaming importer + tvOS InnerTube `/api/stats/watchtime` 30s heartbeat reporter. | W1-1, W1-6 |
| **W3-1** | Wave 3 (Parallel) | `Mac/WebPlayer` | Persistent `WKWebsiteDataStore` player view, `atDocumentStart` CSS chrome stripper, `1080p Premium`/`4K` selector, `4 Hz` SponsorBlock JS skip bridge, Web Audio DSP injection, and AirPlay 2 route button. | W1-2, W1-7 |
| **W3-2** | Wave 3 (Parallel) | `Mac/HistorySync` | Offscreen background `WKWebView` scraping `/feed/history` `ytInitialData` every 30 minutes into `watch_history`. | W1-1, W1-3 |
| **W3-3** | Wave 3 (Parallel) | `TV/AVPlayerEngine` | Native tvOS `AVPlayer` wrapper integrating `InnerTubeClient` HLS streams, dual-observer SponsorBlock zero-tolerance seeks, Undo-skip toast, and `MTAudioProcessingTap` loudness normalizer. | W1-2, W1-6, W1-7, W2-4 |
| **W4-1** | Wave 4 (Parallel) | `Apps/SharedUI` | Cross-platform dark broadcast design system, SponsorBlock colored timeline bar component, and shared observable ViewModels (`GuideViewModel`, `SettingsViewModel`, `ThemeEditorViewModel`). | W2-2 |
| **W4-2** | Wave 4 (Parallel) | `Mac/GuideGridUI` | macOS Split-Deck Live Guide: *Now Airing* telemetry panel, sticky 30-min time ruler, live red playhead, virtualized horizontal EPG grid, and 2-digit keyboard channel surfer. | W4-1 |
| **W4-3** | Wave 4 (Parallel) | `Mac/HoverHUD` | macOS On-Hover Player Quick Curation HUD (`Skip Video`, `Don't Show Channel` theme/global split menu, `Never Play`, `Audio Norm` toggle, and 6-second Undo toast) + Full Screen OSD & `G` Mini-Guide drawer. | W3-1, W2-2 |
| **W4-4** | Wave 4 (Parallel) | `Mac/ThemesSettings` | macOS Themes & Channels CRUD manager and 5-tab Settings window (curation sliders, blocked-channel restore drawer, SponsorBlock matrix, quota meter, Takeout import). | W4-1, W2-1, W2-3 |
| **W4-5** | Wave 4 (Parallel) | `TV/GuideAndOSD` | tvOS 10-foot EPG Grid with Focus-Engine navigation, Siri Remote ring channel surfing, Swipe-Up 4-row Mini-Guide drawer, and Swipe-Down Quick Curation & Audio Action Bar. | W3-3, W4-1 |
| **W4-6** | Wave 4 (Parallel) | `TV/SettingsAndAuth` | tvOS QR Device-Code onboarding screen, curation & SponsorBlock preferences view, and iCloud sync status screen. | W1-4, W2-3, W4-1 |
| **W5-1** | Wave 5 (Parallel) | `TV/TopShelf` | `TubeGuideTVTopShelf` extension reading shared App Group cache to display live `ON NOW` cards with `tubeguide://tune/ch/XX` deep links. | W4-5 |
| **W5-2** | Wave 5 (Parallel) | `QA/Integration` | End-to-end integration tests: tvOS cache-eviction recovery from CloudKit, InnerTube remote JSON fallback drill, unplayable video `3s` auto-replacement, and 300-channel EPG scroll profiling (`120fps` ProMotion / `60fps` Apple TV 4K). | W4-2..W4-6 |
| **W5-3** | Wave 5 (Parallel) | `Release/Signing` | macOS notarized DMG / Homebrew tap workflow and wireless Xcode / internal TestFlight packaging scripts for Apple TV 4K deployment. | W4-2..W4-6 |

### 11.3 Critical-Path & Concurrency Rules for Parallel Contributors
* **Zero Shared Mutable Files Across Parallel Units:** Each Wave 1–4 work unit resides in its own subdirectory under `Packages/TubeGuideCore/<Module>` or `Apps/<Target>/<Feature>`. Only `W0-1` and `W0-2` edit root workspace definitions or shared protocol signatures.
* **Fixture-Driven Offline Testing:** Every network and player unit (`W1-2` SponsorBlock, `W1-5` RSS, `W1-6` InnerTube, `W2-2` Scheduler) compiles and passes `swift test` using recorded JSON/XML fixtures via custom `URLProtocol` stubs—requiring zero live Google credentials in GitHub Actions CI.
* **Fastest Critical Path to First Playable Build:** Completing `W0-1 -> W0-2 -> {W1-1, W1-2, W1-4, W1-6, W1-7} -> W2-2 -> W3-3 -> W4-5` yields a working, standalone SponsorBlock-enabled Apple TV build in just 5 sequential hops while the macOS UI, CloudKit sync, and Settings tabs assemble concurrently in parallel branches.