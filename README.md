# TubeGuide

**Turn your YouTube subscriptions into a classic, endlessly playing cable-style TV Guide for macOS (and Apple TV / tvOS).**

![TubeGuide macOS Split-Deck Live Guide](Docs/screenshots/tubeguide-macos.jpg)

> **Heads up — Your Mileage May Vary (YMMV):** This is a personal hobby project created with **heavy influence and code generation from AI**. It works great on my own setup, but you should expect rough edges, YouTube breakage over time, and real security trade-offs documented clearly below and in [`DISCLAIMER.md`](DISCLAIMER.md). Licensed openly under the [MIT License](LICENSE).

---

## Why I Built This (Inspiration)

I got the inspiration for TubeGuide from the **old cable and satellite TV guides from the time before algorithmic feeds**. Back then, you didn't spend 20 minutes scrolling thumbnails trying to decide what to watch—you just flipped on a channel of a certain theme and let it **endlessly play** in the background while you worked, cooked, or relaxed.

TubeGuide brings that laid-back, lean-back broadcast feel to your own YouTube Premium subscriptions: custom numbered channels organized by theme (`CH 02`, `CH 04`, `CH 06`…), a scrolling 24-hour Electronic Program Guide (EPG), real-time broadcast audio leveling so quiet creators and loud creators sit at the same volume, automatic SponsorBlock skipping, and a local REST API so I can flip channels, skip, mute, or block straight from **Bitfocus Companion** on a Stream Deck.

---

## Features

### Live Multi-Channel EPG & Broadcast Player
- **Split-Deck & Full Screen Modes (macOS):** Watch a 16:9 embedded YouTube Premium player on the top deck alongside a live video description, *Next Up* preview, and SponsorBlock skip log, while browsing a smooth virtualized 24-hour EPG timeline below—or press `F` for full-bleed Full Screen with a slide-up Mini-Guide (`G`), retro channel-surf banner, and `0–9` direct channel number tuning.
- **Standalone Apple TV (`tvOS 17+`) Target:** Includes a 10-foot Siri Remote UI, Device OAuth + QR sign-in, InnerTube HLS playback, Top Shelf `ON NOW` extension, and CoreAudio loudness processing.
- **Untuned Channels Don't Spoil Your Queue:** Untuned channels stay frozen at `0:00` until you click into them—they never mark videos watched behind your back. Already-started videos show their real remaining time directly on the timeline.
- **Fast Mid-Stream Curation:**
  - Click any video in the timeline to swap it into the player immediately.
  - Hover any timeline video for a single compact preview card anchored right next to the cell.
  - Right-click any timeline video (or click **Skip Video** / press `N`) to **Skip Video**, **Skip for 30 Days**, or **Skip Forever** (strictly within TubeGuide—never touches your YouTube account), or **Mark as Watched** from either the timeline or the video player's `•••` options menu.
  - **Hide Creator from Theme** or **Block Channel Globally** (with confirmation + 6-second Undo toast) immediately removes **every** scheduled video from that channel across affected timelines.
  - **Live-Edge Jump:** Automatically jumps live broadcasts to the latest live edge on start.
  - **On-Video Volume Slider & Mute (`M`):** Compact translucent volume slider right on the video (in both Split-Deck and Full Screen) that scales post-limiter output cleanly without fighting loudness normalization.

### 3-Stage Real-Time Volume Normalization
YouTube normalizes overly loud creators *down*, but never brings whisper-quiet creators *up*. TubeGuide injects a 3-stage real-time broadcast loudness chain (Web Audio API `AudioWorkletNode` + `AnalyserNode` fallback on macOS; CoreAudio `MTAudioProcessingTap` on tvOS):
1. **Stage 1 — YouTube Loudness Pre-Gain:** Reads YouTube's creator content-loudness telemetry to immediately estimate makeup or attenuation gain without double-attenuating.
2. **Stage 2 — Rolling RMS Follower (AGC):** Tracks 400 ms momentary and 3,000 ms short-term RMS with a `-50 dBFS` noise gate (silence never boosts background hiss), smooth `1.5 dB/sec` slew rate, and a `+12 dB` upward ceiling.
3. **Stage 3 — Two-Stage Dynamics Processing:** Leveling compressor + `-1.0 dB` brickwall true-peak limiter, followed by a post-limiter master volume node controlled by the on-video volume slider.
- **4 Modes + Per-Channel Overrides (`Shift+A` to cycle):** `Standard Broadcast (-16 LUFS)`, `Late Night Boost (-14 LUFS)`, `Attenuate Only`, and `Off` (full bypass leaving native `<video>` / AirPlay untouched).

### Native SponsorBlock Integration
- Queries the privacy-preserving SponsorBlock hash-prefix API (`sponsor.ajay.app/api/skipSegments/<4-hex-prefix>`) for upcoming videos in the background.
- Per-category rules (**Auto-Skip**, **Mute**, **Prompt `[S]`**, or **Off**) across Sponsor, Self-Promotion, Intro, Outro, Interaction Reminder, Filler/Tangent, and Preview/Recap.
- Automatically adjusts EPG slot durations to reflect auto-skipped segment time, draws color-coded segment markers on the scrub bar, supports one-key undo (`S`), and tracks cumulative time saved in **SponsorBlock Stats**.

### 3-Tier Watch History & Smart Scheduling
- **Local Playback Tracking:** Marks videos watched locally once they cross your configurable completion threshold.
- **Background `/feed/history` Sync:** Paginated offscreen WebKit sync pulls your actual YouTube account watch history so videos you already watched on your phone or browser are automatically evicted from upcoming EPG slots.
- **Google Takeout Import & Theme Recommender:** Import `watch-history.json` once to seed historical watched videos and automatically generate personalized Theme/Channel recommendations based on your viewing habits.
- **Deterministic EPG Packing:** Scores candidate videos with freshness decay, subscribed/discovery balance, 72-hour cross-theme deduplication, and 2-slot creator cooldowns.

### Quota-Conscious YouTube Data API v3 + Zero-Quota RSS Polling
- **Cache-First Local SQLite Store:** Every fetched channel and video metadata record is stored locally so TubeGuide avoids burning API quota on repeat launches.
- **Zero-Quota Atom RSS Poller:** Polls subscribed creators' public YouTube Atom XML feeds every 15–60 minutes (`0` API units) and only calls the YouTube Data API (`videos.list`, 1 unit per 50 videos) for brand-new uncached video IDs.
- **Hard Daily Quota Ledger:** Tracks daily UTC usage against Google's 10,000-unit default ceiling (with a dedicated 3,000-unit discovery search cap) visible live in **Settings → Account & Sync**.

### Private iCloud Sync (Multi-Mac & Apple TV)
- Syncs themes, channel assignments, blocklists, curation settings, watch history, and race-free per-device Live Guide snapshots across your machines via CloudKit (signed builds) or iCloud Drive (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/` for unsigned/ad-hoc builds).
- **Optional 1-Click Session Restore:** Can optionally sync your Google OAuth tokens and YouTube Premium cookies across Macs on your Apple ID so a second Mac (such as a Mac mini hooked up to a TV) can jump straight into the exact same live guide—see the [Cloud Sync Security Issues](#cloud-sync--security-considerations) section below before enabling this!

### Local REST API (Built for Bitfocus Companion)
- Includes a lightweight, zero-dependency local HTTP/1.1 REST API (`127.0.0.1:17842` by default) authenticated with a 256-bit **Bearer token** so you can trigger **Skip, Skip 30 Days, Block, Change Channel, Pause/Play, Mute, Volume, and Audio Normalization** from **Bitfocus Companion** (Stream Deck), Apple Shortcuts, Home Assistant, or `curl`.

---

## Download & Install (macOS)

1. Download the latest compiled release (`.dmg` or `.zip`) from the [**GitHub Releases**](https://github.com/astundzia/tubeguide/releases) page (Apple Silicon `arm64`, macOS 14+).
2. Open `TubeGuide-<version>.dmg` and drag **TubeGuide.app** into **Applications**.
3. **First Launch (Unsigned / Ad-Hoc Build):** Because precompiled releases are ad-hoc signed without an Apple Developer ID certificate, macOS Gatekeeper will warn on the first open:
   - Right-click (or Control-click) **TubeGuide.app** in Applications → click **Open** → click **Open** again, *or* run:
     ```bash
     xattr -dr com.apple.quarantine /Applications/TubeGuide.app
     ```

---

## Setting Up Your Google Cloud API Key (`client_secret.json`)

TubeGuide does **not** ship with a shared Google API key—you bring your own free personal Google Cloud Desktop OAuth credentials. Google's free tier grants **10,000 YouTube Data API v3 quota units/day**, which is plenty for hundreds of subscriptions thanks to TubeGuide's local cache and zero-quota RSS polling.

### How TubeGuide Uses Google API Quota
| Operation | YouTube Data API Endpoint | Cost | Frequency |
| --- | --- | --- | --- |
| Import subscriptions | `subscriptions.list` | 1 unit / 50 channels | Manual / periodic refresh |
| Enrich new video metadata | `videos.list` | 1 unit / 50 videos | Only for uncached videos |
| Poll new uploads | YouTube Atom RSS XML | **0 units** | Every 15–60 min |
| Optional discovery search | `search.list` | 100 units / call | Hard-capped at 3,000 units/day (cached 48h) |

### Step-by-Step: Creating Your `client_secret_*.json`
1. **Create a Google Cloud Project:**
   - Go to [Google Cloud Console](https://console.cloud.google.com/) and create a new project (e.g., `TubeGuide`).
2. **Enable YouTube Data API v3:**
   - Navigate to **APIs & Services → Library**, search for **YouTube Data API v3**, and click **Enable**.
3. **Configure the OAuth Consent Screen (Google Auth Platform):**
   - Open **Google Auth Platform → Overview / Audience**:
     - **Google Workspace account:** Choose **Internal** (no expiry, no verification warning).
     - **Personal `@gmail.com` account:** Choose **External**:
       - *Quick Start (Testing mode):* Go to **Audience → Test users → + Add users**, add your own Gmail address, and click **Save**. (Works immediately without filling out homepage/privacy URLs; note Google expires Testing-mode refresh tokens every **7 days**, after which you just click Sign In again.)
       - *No 7-Day Expiry (In Production):* Open **Branding**, fill in App name (`TubeGuide`), support email, homepage/privacy URLs, and developer contact email → Save → under **Audience** click **Publish app**. You do *not* need Google public verification for personal use—click **Advanced → Go to TubeGuide** once during sign-in.
4. **Add the Read-Only YouTube Scope:**
   - Open **Google Auth Platform → Data Access → Add or remove scopes**.
   - Filter for `youtube.readonly` (or paste `https://www.googleapis.com/auth/youtube.readonly` under *Manually add scopes*), check it, click **Update**, and click **Save**. TubeGuide only ever requests read-only scope.
5. **Create a Desktop App OAuth Client ID:**
   - Open **Google Auth Platform → Clients** (or **APIs & Services → Credentials**) → **+ Create Client / OAuth client ID**.
   - Set **Application type** to **Desktop app**, name it `TubeGuide Desktop`, and click **Create**.
   - Click **Download JSON** to save `client_secret_<id>.apps.googleusercontent.com.json`.
6. **Import into TubeGuide:**
   - Launch TubeGuide, sign into your YouTube Premium media session, then drag-and-drop `client_secret_*.json` (or click **Import `client_secret.json`…**) in the onboarding wizard or **Settings → Account & Sync**. TubeGuide extracts `client_id` & `client_secret` and runs loopback OAuth PKCE sign-in.

---

## Local REST API & Bitfocus Companion Control

I added a lightweight local REST API specifically so I could control TubeGuide from **[Bitfocus Companion](https://bitfocus.io/companion)** (Stream Deck / hardware buttons) without having to grab a keyboard or mouse—ideal when running TubeGuide on a secondary monitor or living-room Mac mini.

### Configuring the API
Open **Settings → General → Remote Control REST API**:
- **Enable local HTTP REST API** (enabled by default on `127.0.0.1:17842`).
- Copy your auto-generated 256-bit **Bearer Token** (stored locally with `0600` permissions, never synced to iCloud) or click **Regenerate** to rotate it at any time.
- If Bitfocus Companion runs on a **different machine on your trusted LAN**, enable **Allow Local Network (LAN) access (`0.0.0.0`)** and point Companion at `http://<mac-lan-ip>:17842`.

### Bitfocus Companion Setup (`generic-http`)
1. In Bitfocus Companion, add a **Generic HTTP (`generic-http`)** connection.
2. Set **Base URL** to `http://127.0.0.1:17842` (same Mac) or `http://<mac-lan-ip>:17842` (LAN).
3. For each button action, choose **HTTP: POST** with:
   - **URI:** e.g. `/api/v1/player/skip`
   - **Header input (JSON):** `{"Authorization": "Bearer YOUR_TOKEN_HERE", "Content-Type": "application/json"}`
   - **Body:** e.g. `{"scope": "thirtyDays"}` (or `{}` for pause/mute toggle)

### Endpoints Reference
Every endpoint requires `Authorization: Bearer <token>`. Unauthorized requests return `401 Unauthorized`.

| Method | Endpoint | Body (JSON) | Description |
| --- | --- | --- | --- |
| `GET` | `/api/v1/status` | — | Current playback state, mute, volume %, active channel, Now Airing, and Next Up |
| `GET` | `/api/v1/channels` | — | List all active themed channels (`themeId`, `channelNumber`, `name`, `nowAiringTitle`) |
| `POST` | `/api/v1/player/skip` | `{"scope": "once" \| "thirtyDays" \| "forever"}` *(optional `themeId`, `videoId`)* | Skip current video (or a specific timeline slot) within TubeGuide |
| `POST` | `/api/v1/player/block` | `{"scope": "theme" \| "global"}` *(optional `channelId`, `themeId`)* | Hide current creator from theme or block channel globally across all timelines |
| `POST` | `/api/v1/player/channel` | `{"channelNumber": 6}` or `{"themeId": "..."}` or `{"delta": 1}` or `{"untune": true}` | Tune to a channel number/theme, surf channel up (`+1`) / down (`-1`), or untune |
| `POST` | `/api/v1/player/pause` | `{}` | Pause active video |
| `POST` | `/api/v1/player/play` | `{}` | Resume active video |
| `POST` | `/api/v1/player/toggle-play` | `{}` | Toggle play / pause |
| `POST` | `/api/v1/player/mute` | `{}` *(toggle)* or `{"muted": true \| false}` | Toggle or explicitly set mute state |
| `POST` | `/api/v1/player/volume` | `{"volume": 0.65}` or `{"volume": 65}` or `{"percent": 65}` | Set player volume (`0.0–1.0` or `0–100`) |
| `POST` | `/api/v1/player/audio-norm` | `{}` *(cycle)* or `{"mode": "off" \| "standard_broadcast" \| "late_night_boost" \| "attenuate_only"}` | Cycle or set real-time audio loudness normalization mode |

### Quick `curl` Examples
```bash
export TG_URL="http://127.0.0.1:17842"
export TG_TOKEN="<paste-your-bearer-token>"

# Check what's playing
curl -s "$TG_URL/api/v1/status" -H "Authorization: Bearer $TG_TOKEN"

# Skip current video for 30 days
curl -X POST "$TG_URL/api/v1/player/skip" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"scope":"thirtyDays"}'

# Channel up (+1)
curl -X POST "$TG_URL/api/v1/player/channel" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"delta":1}'

# Block current channel globally
curl -X POST "$TG_URL/api/v1/player/block" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"scope":"global"}'

# Toggle mute or set volume to 50%
curl -X POST "$TG_URL/api/v1/player/mute" -H "Authorization: Bearer $TG_TOKEN"
curl -X POST "$TG_URL/api/v1/player/volume" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"percent":50}'
```

---

## Cloud Sync & Security Considerations

> Please read [`DISCLAIMER.md`](DISCLAIMER.md) in full before enabling cloud auth sync or LAN API access.

- **iCloud Drive Sync & Session Cookies (Important Security Trade-Off):**
  - On ad-hoc unsigned builds, TubeGuide syncs themes, curation settings, watch history, and per-device Live Guide snapshots through your private iCloud Drive folder (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/`).
  - If you enable the optional **Sync Google & YouTube Sign-In via iCloud Drive** toggle in **Settings → Account & Sync**, TubeGuide writes your Google OAuth credentials/tokens and `.youtube.com` / `.google.com` session cookies into `auth-sessions/<deviceId>.json` (`0600` file permissions, `0700` directory).
  - **Security issue to be aware of:** While stored in your private iCloud Drive container with `0600` permissions, those session files are **not encrypted with a separate app-level master password**. Any unlocked Mac or process with access to your macOS user account / Apple ID iCloud Drive could read those OAuth tokens or YouTube cookies. If that does not fit your threat model, keep this toggle **off** and click **Clear Cloud Sessions** to delete any previously uploaded session files.
- **Unsigned Local Credential Store (`0600`):**
  - Signed Developer ID builds store OAuth tokens in macOS Keychain. Unsigned/ad-hoc builds fall back to a local `0600` JSON file (`~/Library/Application Support/TubeGuide/auth-credentials.json`) to avoid macOS Keychain password prompts on every launch—meaning any process running under your same macOS user account can read it.
- **Plaintext Local HTTP REST API:**
  - The local REST API uses constant-time Bearer token comparison, 16 KB request caps, 5-second read timeouts, and defaults strictly to `127.0.0.1` loopback. However, it speaks **unencrypted HTTP**—only enable **Allow LAN (`0.0.0.0`)** on a private home network you trust.
- **Unofficial YouTube Endpoints:**
  - Watch history sync (`/feed/history`) and tvOS InnerTube playback rely on undocumented YouTube client behavior that may break if YouTube changes its frontend or API contracts.

---

## Keyboard Shortcuts (macOS)

| Key | Action |
| --- | --- |
| `Space` / `K` | Play / Pause |
| `M` | Mute / Unmute |
| `F` | Toggle Full Screen Mode |
| `N` / `W` | Open TubeGuide Skip menu (Now / 30 Days / Forever) |
| `S` | Confirm prompted SponsorBlock skip (or Undo last skip) |
| `Shift+A` | Cycle Audio Normalization mode |
| `Shift+B` | Open Don't Show / Block Channel options |
| `0–9` | Direct numeric channel tune |
| `↑` / `↓` | Surf previous / next channel (Full Screen) |
| `G` | Toggle 4-row Mini-Guide drawer (Full Screen) |
| `Esc` | Dismiss HUD menus / Mini-Guide / exit Full Screen |

---

## Building & Testing From Source

Requires macOS 14+ and Swift 6.0+ (Command Line Tools or Xcode 16+). Zero external Swift Package dependencies.

```bash
git clone https://github.com/astundzia/tubeguide.git
cd tubeguide

# Run the entire offline Swift Testing suite (22 test targets)
./Scripts/test.sh

# Build TubeGuide.app and TubeGuide-1.0.0.dmg locally
./Scripts/Release/build_app_bundle.sh --version 1.0.0
./Scripts/Release/package_dmg.sh --version 1.0.0 --skip-notarize
open dist/TubeGuide.app
```

For Apple TV (`tvOS 17+`) XcodeGen project generation and sideloading instructions, see [`Docs/SETUP.md`](Docs/SETUP.md) and [`Scripts/Release/deploy_tvos.sh`](Scripts/Release/deploy_tvos.sh).

---

## Disclaimer & License

- **Created with Heavy AI Influence:** Much of this repository was authored collaboratively with AI coding agents. Expect quirks, review the security trade-offs above, and remember: **your mileage may vary**.
- **Not Affiliated with Google or YouTube:** TubeGuide is an independent community project.
- **License:** Released under the permissive [MIT License](LICENSE) — use, modify, fork, and share freely.
