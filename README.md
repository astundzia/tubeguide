# TubeGuide

A macOS app that turns your YouTube subscriptions into an old-school cable TV guide.

![TubeGuide on macOS](Docs/screenshots/tubeguide-macos.jpg)

> **Quick disclaimer:** This is a personal hobby project put together with a lot of help from AI coding tools. It works well on my own Mac, but your mileage may vary (YMMV). YouTube breaks things occasionally, and there are a few real security trade-offs with local unsigned builds and iCloud sync that you should read about below and in [`DISCLAIMER.md`](DISCLAIMER.md). Everything here is released under the [MIT License](LICENSE).

## Features

**TV Guide & Video Player**
- **Numbered themed channels & Smart Feeds:** Includes `CH 01 • For You` (your live YouTube Home + Subscriptions + Up Next recommendations) and `CH 03 • Watch Later` (your YouTube Watch Later queue — automatically hidden whenever empty) alongside your numbered themed channels (`CH 02`, `CH 04`, `CH 06`, etc.) in a 24-hour scrolling Electronic Program Guide (EPG).
- **Split-Deck and native macOS Full Screen:** Watch in the top-left 16:9 player with the live video description, next-up preview, and SponsorBlock log beside it, or **double-click the video** (or hit `F`) to go into real macOS Full Screen and back without reloading or resetting the video position. Includes a slide-up Mini-Guide (`G`), channel-surf banner, and `0-9` channel number tuning.
- **Automatic startup channel refresh:** If you open TubeGuide and any channels are empty or have less than 3 hours of queued content, it immediately starts refreshing them (RSS feeds, local cache, and discovery when enabled) and shows live progress in the bottom status bar.
- **Full lineup regeneration (`New Lineup`):** Click **New Lineup** in the top bar (or right-click any channel row → **Regenerate Channel Lineup**) to pull deeper back-catalog uploads (`playlistItems.list`), advance paginated discovery queries (`relevance` → `date` → `viewCount`), and shuffle out the current schedule for a completely fresh set of videos.
- **Mid-video resume & end-screen skip:** Close the app mid-video and reopening puts the TV Guide right back on that channel and timestamp (even if SponsorBlock has a `0:00` intro segment). Optional settings let you resume partially watched videos you started earlier (even months ago) and skip the last few seconds before YouTube's "Recommended for you" end-screen while still marking the video 100% watched. Also automatically recovers if video frames freeze after buffering while audio keeps going.
- **Untuned channels stay paused:** Any channel you aren't tuned into stays frozen at `0:00` so videos never get marked watched behind your back. If you start a video and switch away, the timeline shows how much time is actually left on it.
- **On-video controls, video age & hover-only `NEW` badge:** Volume slider and mute (`M`), closed captions toggle (`C`), **Thumbs Up / Thumbs Down** rating buttons, **Subscribe / Unsubscribe** button right on the player, live-edge jump for livestreams, AirPlay 2 output selection, plus a published age readout (`Xh ago` / `Xd ago` switching to the exact publish date at 14+ days) and a lower-left **`NEW`** badge for uploads ≤ 72 hours old (visible only while moving the mouse in Full Screen, windowed hover HUD, and the Split-Deck guide).
- **Quick curation from the player or timeline:**
  - Click any video in the grid to swap it into the player right away.
  - Hover a video in the timeline to get a quick title/description preview right next to it.
  - Right-click a slot (or press `N` / click **Skip Video**) to skip it once, hide it for 30 days, skip it forever, choose **Show Less from This Channel** (progressively dials back a creator's frequency across your guide without fully blocking them, with 6-second Undo and reset controls in **Settings → Curation**), or **Mark as Watched (100%)** inside TubeGuide (it never touches your YouTube history or likes).
  - Mark a video as **Watched (100%)** right from the **Now Airing** panel, the **Skip Video** popup, the player's `•••` menu, timeline right-click, or the **Watch History** tab.
  - Hide a creator from a single theme or block a channel globally (with a confirmation dialog and a 6-second Undo banner). Blocking a channel immediately clears every upcoming video from that channel off your timelines.

**Real-Time Volume Normalization & AI Speech Restoration**
- **Broadcast volume leveling:** YouTube turns loud videos down, but it won't turn quiet videos up. TubeGuide taps its own macOS audio output through CoreAudio and runs a 3-stage leveling chain: YouTube's content loudness metadata for initial pre-gain, a BS.1770 stereo-summed rolling RMS follower (`-50 dBFS` noise gate so silence doesn't boost hiss, configurable max boost cap defaulting to `+6 dB` so vocals stay clean without over-amplifying), and a gentle post-AGC leveling compressor plus `-1.0 dB` peak limiter. Pick between `Standard Broadcast (-16 LUFS)`, `Late Night Boost (-14 LUFS)`, `Attenuate Only` (good for music channels), or `Off`, with per-channel overrides (`Shift+A` to cycle).
- **AI noise reduction and dialogue clarity (`Shift+V`):** Built because I watch a lot of police interrogation videos where the room mic is terrible. On macOS 14.2+, TubeGuide runs Apple's on-device neural `AUSoundIsolation` model alongside a 5-band speech restoration EQ (cuts HVAC rumble, boxy room resonance, and preamp hiss while boosting vocal clarity and consonant intelligibility) and speech dynamics leveling. Pick `Voice Clean` for general background noise or `Dialogue Clarity` for distant/whispered room mics.
- *Note:* macOS will ask once for **System Audio Recording Only** permission so CoreAudio can process TubeGuide's own WebKit audio stream. If you decline, playback and the volume slider still work normally using native browser audio.

**SponsorBlock**
- Fetches segments in the background using SponsorBlock's hash-prefix API (`sponsor.ajay.app/api/skipSegments/<4-hex-prefix>`).
- Per-category rules (Auto-Skip, Mute, Prompt with `[S]`, Seekbar Only, or Off) for Sponsor, Self-Promo, Intro, Outro, Interaction, Preview, Filler, and Non-Music sections.
- Adjusts EPG slot lengths for auto-skipped time, draws colored markers on the scrub bar, supports one-key undo (`S`), and keeps a running total of time saved.

**Watch History & Smart Scheduling**
- Tracks what you finish locally, pulls your recent YouTube watch history in the background from `/feed/history` so videos you already watched on your phone don't show up again, and supports one-time Google Takeout `watch-history.json` imports.
- **Record Watch History / Don't Record Watch History toggle:** Click **Record History** in the top bar (or in the player `•••` menu, Watch History tab, Settings, or REST API) to switch to **History Paused** whenever you leave TubeGuide running in the background and walk away. Videos played while paused won't get marked watched locally and won't be pulled back in as watched by YouTube's `/feed/history` sync later.
- **Intelligent YouTube multi-feed & per-channel topic tag feeds (0 API quota):** Uses your signed-in YouTube web session in the background (with zero YouTube Data API v3 quota cost) to sync your personalized **Home feed** (plus up to 6 matched topic chips), **Subscriptions feed**, **Watch Later (`WL`)**, **Liked videos (`LL`)**, anonymous per-channel **Topic Tag** searches (never polluting your YouTube search history), and passively harvests YouTube's **"Up Next" related sidebar** while you watch. Guide slots show subtle provenance badges (`Home Feed`, `Watch Later`, `Up Next`, `Sub Feed`, `Topic`, `Tag Feed`, or cyan `Gemini • XX%`) so you can see why each video was picked.
- **Smart theme routing, livestream filtering, AI-story/fake-crime filtering, optional Google Gemini Decisions AI & on-device personalization:** Routes relevant videos from your YouTube Home, Topic Chip, Tag, and Up Next feeds into matching themed channels using a fast off-main-thread on-device semantic matcher, automatically polls zero-quota RSS feeds for all theme-assigned creators (including unsubscribed creators) and implicit favorites, filters out **live streams and recorded livestream replays** by default (while preserving normal edited YouTube Premieres, music concerts, and `Watch Later`, toggleable in **Settings → Curation**), filters channel lineups by **Preferred Video Language** (YouTube language metadata + on-device detection), prevents different creators from repeating the **same story or crime case on the same day** (via on-device entity matching + optional Gemini Decisions pairwise verification), and filters **AI-generated "real" stories, fake/simulated crime & bodycam videos, and hypothetical crime scenarios** (without blocking legitimate tech/AI explainers or creative storytelling). Optionally opt into the **Google Gemini Decisions API** (`gemini-decision-2` / `gemini-decision-1`, **off by default**, strictly local API key never synced to iCloud) in **Settings → Smart Feeds & Personalization** with live daily USD spend tracking, a configurable Daily Spend Cap, 30-day spend totals, clickbait & synthetic-story authenticity filtering, and per-channel AI routing instructions.
- Can scan your watch history to suggest starter themes and channel groupings automatically, and schedules channels so the same YouTube creator never plays two videos back-to-back.
- Local SQLite cache + zero-quota Atom RSS polling keep YouTube API usage very low (more detail below).

**Private iCloud Sync**
- Syncs themes, channel lists, blocklists, settings, Takeout & local watch history, compressed video/channel metadata caches, and live guide snapshots across your Macs via iCloud Drive (or CloudKit on Developer ID signed builds).
- Optionally syncs your Google/YouTube sign-in sessions so a second Mac can load the exact same TV guide in one click. Read the security notes below before turning that option on.

**Local REST API (Bitfocus Companion)**
- Runs a small local HTTP REST API with Bearer token auth and simple zero-body KISS endpoints (`channel/next`, `channel/previous`, `skip/30d`, `mark-watched`, `record-history`, `volume/up`, `volume/down`, `mute`, `captions`, `voice-enhance`, etc.) so you can wire up buttons in **Bitfocus Companion** on a Stream Deck without messing with JSON payloads.

## Why I Made This

I miss the old cable and satellite TV guides from before everything turned into an algorithmic thumbnail wall. You didn't spend 20 minutes picking something to watch. You just flipped to a channel with the vibe you wanted and let it endlessly play in the background.

I wanted that same experience for my YouTube subscriptions on macOS: pick a theme channel, let it run continuously without loud/quiet volume jumps or sponsor reads, and control it from a Stream Deck running Bitfocus Companion.

## Download & Install (macOS)

1. Grab the latest `.dmg` or `.zip` from the [GitHub Releases](https://github.com/astundzia/tubeguide/releases) page (Apple Silicon `arm64`, macOS 14+).
2. Open the `.dmg` and drag **TubeGuide.app** into **Applications**.
3. Because the precompiled builds are **ad-hoc signed** (no paid Apple Developer ID certificate or Apple notarization), macOS Gatekeeper blocks downloaded builds on first launch with an *"unverified"* / *"Apple could not verify TubeGuide"* warning. Skipping this warning for downloaded builds requires signing and notarizing with a paid Apple Developer ID. To allow a downloaded build:
   - **macOS 15 (Sequoia) and newer:** Try opening **TubeGuide.app** once and click **Done** on the warning, then open **System Settings → Privacy & Security**, scroll to **Security**, click **Open Anyway** next to TubeGuide, and confirm.
   - **macOS 14 (Sonoma):** Right-click **TubeGuide.app** → **Open** → **Open**.
   - **Faster Terminal option:** Remove the quarantine attribute once:
     ```bash
     xattr -dr com.apple.quarantine /Applications/TubeGuide.app
     ```
   - **Skip Gatekeeper by building locally:** Compiling from source on your own Mac (`make install` or `make open`, see [Building From Source](#building-from-source)) produces a local bundle with no quarantine attribute, so it opens immediately without the Gatekeeper prompt.

## Google API Usage & Creating Your `client_secret.json`

TubeGuide doesn't bundle a shared Google API key, so you create your own free Desktop OAuth client in Google Cloud. Google gives every personal project **10,000 YouTube Data API v3 units per day** for free.

TubeGuide caches every channel and video locally in SQLite and uses YouTube's public Atom RSS feeds for ongoing upload checks, so normal daily usage barely touches that quota:

| Operation | Endpoint | Quota Cost | When It Runs |
| --- | --- | --- | --- |
| Sync subscriptions | `subscriptions.list` | 1 unit / 50 channels | Manual or periodic refresh |
| Fetch video details | `videos.list` | 1 unit / 50 videos | Only for video IDs not already cached |
| Poll new uploads | YouTube Atom RSS XML | 0 units | Every 15 to 60 minutes |
| Optional discovery search | `search.list` | 100 units / call | Capped at 3,000 units/day, cached 48 hours |

You can watch your live daily UTC quota usage in **Settings -> Account & Sync**.

### How to create `client_secret_*.json`

1. **Create a project:** Go to [Google Cloud Console](https://console.cloud.google.com/) and create a new project (for example, `TubeGuide`).
2. **Enable the API:** Open **APIs & Services -> Library**, search for **YouTube Data API v3**, and click **Enable**.
3. **Set up the OAuth consent screen:** Open **Google Auth Platform -> Audience**:
   - If you use Google Workspace, select **Internal** (no 7-day token expiration and no warning screen).
   - If you use a normal `@gmail.com` account, select **External**:
     - *Fastest option (Testing mode):* Under **Audience -> Test users**, click **+ Add users**, add your own Gmail address, and save. You can sign in right away without filling out privacy policy URLs. Google expires Testing refresh tokens every 7 days, so you just click Sign In again once a week.
     - *Avoid 7-day expiry (Production mode):* Fill out **Branding** (app name, support email, homepage/privacy URLs, developer email), save, then click **Publish app** under **Audience**. You do not need to submit the app for Google verification for personal use. Just click **Advanced -> Go to TubeGuide** once on the warning screen.
4. **Add the read-only scope:** Go to **Google Auth Platform -> Data Access -> Add or remove scopes**. Search for `youtube.readonly` (or paste `https://www.googleapis.com/auth/youtube.readonly` into *Manually add scopes*), check the box, click **Update**, and click **Save**. TubeGuide only asks for read-only access.
5. **Create a Desktop client:** Go to **Google Auth Platform -> Clients** (or **APIs & Services -> Credentials**) -> **+ Create Client** -> pick **Desktop app** -> name it `TubeGuide Desktop` -> click **Create**, then click **Download JSON**.
6. **Import into TubeGuide:** Open TubeGuide, sign in to your YouTube media session, and drag the downloaded `client_secret_*.json` file into the onboarding window (or use **Import `client_secret.json`...** in **Settings -> Account & Sync**).

## Local REST API & Bitfocus Companion

I built the local REST API because I wanted to control TubeGuide from **[Bitfocus Companion](https://bitfocus.io/companion)** on a Stream Deck without touching the mouse or keyboard. It works great if TubeGuide is running on a second monitor or a Mac plugged into a TV.

For full JSON request bodies, responses, and copy-paste `curl` commands for every single endpoint, see **[`REST_API.md`](REST_API.md)**.

### Setup

1. Open **Settings -> General -> Remote Control REST API** (you can toggle the local REST API server on or off anytime here).
2. The server runs on `127.0.0.1:17842` by default. Copy your auto-generated Bearer token (stored locally with `0600` permissions, never synced to iCloud). You can rotate it anytime with **Regenerate**.
3. If Companion is running on another machine on your home network, flip on **Allow Local Network (LAN) access (`0.0.0.0`)** and connect to `http://<your-mac-ip>:17842`.

### Bitfocus Companion (`generic-http`)

1. Add a **Generic HTTP (`generic-http`)** connection in Companion with Base URL `http://127.0.0.1:17842` (or your Mac's LAN IP).
2. Add an **HTTP: POST** action to a button:
   - **URI:** `/api/v1/player/channel/next` (or any KISS endpoint below; no JSON body needed!)
   - **Header input (JSON):** `{"Authorization": "Bearer YOUR_TOKEN_HERE"}`
   - **Body:** leave blank (or pass JSON for advanced options like specific channel IDs or exact volume percentages)

### Endpoints

Every request must include `Authorization: Bearer <token>`. Missing or wrong tokens get `401 Unauthorized`.

**KISS Zero-Body Shortcuts (great for Bitfocus Companion / Stream Deck):**

| Method | Endpoint | What it does |
| --- | --- | --- |
| `POST` | `/api/v1/player/channel/next` | Surf to next channel (`+1`) |
| `POST` | `/api/v1/player/channel/previous` (or `/prev`) | Surf to previous channel (`-1`) |
| `POST` | `/api/v1/player/channel/<number>` | Jump straight to a channel number (for example `/api/v1/player/channel/6`) |
| `POST` | `/api/v1/player/untune` | Stop watching the active channel without marking videos watched |
| `POST` | `/api/v1/player/skip` (or `/skip/once`) | Skip current video once |
| `POST` | `/api/v1/player/skip/30d` | Hide current video for 30 days in TubeGuide |
| `POST` | `/api/v1/player/skip/forever` | Never show current video again in TubeGuide |
| `POST` | `/api/v1/player/skip/show-less` | Hide current video for 30 days and show less from this channel |
| `POST` | `/api/v1/player/mark-watched` | Mark current video as 100% watched and advance to next |
| `POST` | `/api/v1/player/record-history` | Toggle Record Watch History / History Paused |
| `POST` | `/api/v1/player/record-history/on` | Resume recording watch history |
| `POST` | `/api/v1/player/record-history/off` | Pause recording watch history (Don't Record Watch History) |
| `POST` | `/api/v1/player/pause` | Pause playback |
| `POST` | `/api/v1/player/play` | Resume playback |
| `POST` | `/api/v1/player/toggle-play` | Toggle play/pause |
| `POST` | `/api/v1/player/mute` | Toggle mute |
| `POST` | `/api/v1/player/volume/up` | Increase volume by 5% |
| `POST` | `/api/v1/player/volume/down` | Decrease volume by 5% |
| `POST` | `/api/v1/player/captions` | Toggle closed captions |
| `POST` | `/api/v1/player/audio-norm` | Cycle volume normalization mode |
| `POST` | `/api/v1/player/voice-enhance` | Cycle AI voice isolation / dialogue clarity mode |
| `POST` | `/api/v1/player/subscribe` | Toggle subscribe / unsubscribe on current channel |
| `POST` | `/api/v1/guide/regenerate` | Regenerate all channels with a completely fresh lineup of videos |

**Status & JSON-Parameterized Endpoints:**

| Method | Endpoint | JSON Body | What it does |
| --- | --- | --- | --- |
| `GET` | `/api/v1/status` | (none) | Playback state, mute, volume, captions, `recordWatchHistory`, audio norm, voice AI, active channel, Now Airing, Next Up |
| `GET` | `/api/v1/channels` | (none) | List active themed channels and what's currently airing on each |
| `POST` | `/api/v1/player/skip` | `{"scope": "once" \| "thirtyDays" \| "forever" \| "showLess"}` (optional `themeId`, `videoId`) | Skip current video or a specific timeline slot inside TubeGuide |
| `POST` | `/api/v1/player/block` | `{"scope": "theme" \| "global"}` (optional `channelId`, `themeId`) | Hide creator from current theme or block channel across all themes |
| `POST` | `/api/v1/player/channel` | `{"channelNumber": 6}` or `{"themeId": "..."}` or `{"delta": 1}` or `{"untune": true}` | Tune by channel number/ID, surf up (`+1`) / down (`-1`), or untune |
| `POST` | `/api/v1/player/mute` | `{"muted": true \| false}` | Explicitly set mute state |
| `POST` | `/api/v1/player/volume` | `{"volume": 0.65}` or `{"percent": 65}` | Set exact volume (`0.0-1.0` or `0-100`) |
| `POST` | `/api/v1/player/audio-norm` | `{"mode": "off" \| "standard_broadcast" \| "late_night_boost" \| "attenuate_only"}` | Set specific volume normalization mode |
| `POST` | `/api/v1/player/captions` | `{"enabled": true \| false}` | Explicitly enable/disable closed captions |
| `POST` | `/api/v1/player/voice-enhance` | `{"mode": "off" \| "voice_isolation" \| "dialogue_clarity"}` | Set specific AI voice isolation / dialogue clarity mode |
| `POST` | `/api/v1/player/subscribe` | `{"subscribed": true \| false, "channelId": "..."}` | Explicitly subscribe/unsubscribe on current (or specified) channel |
| `POST` | `/api/v1/player/record-history` | `{"enabled": true \| false}` | Explicitly enable or pause watch history recording |
| `POST` | `/api/v1/player/mark-watched` | `{"videoId": "..."}` | Mark a specific video (or active video) 100% watched |
| `POST` | `/api/v1/guide/regenerate` | `{"themeId": "...", "channelNumber": 6, "fetchFresh": true}` | Regenerate all channels (or one channel) with fresh videos |

### Example `curl` commands

```bash
export TG_URL="http://127.0.0.1:17842"
export TG_TOKEN="paste-your-token-here"

# Check status
curl -s "$TG_URL/api/v1/status" -H "Authorization: Bearer $TG_TOKEN"

# Next / previous channel (zero-body KISS endpoints)
curl -X POST "$TG_URL/api/v1/player/channel/next" -H "Authorization: Bearer $TG_TOKEN"
curl -X POST "$TG_URL/api/v1/player/channel/previous" -H "Authorization: Bearer $TG_TOKEN"
curl -X POST "$TG_URL/api/v1/player/channel/6" -H "Authorization: Bearer $TG_TOKEN"

# Skip current video for 30 days, or mark it 100% watched
curl -X POST "$TG_URL/api/v1/player/skip/30d" -H "Authorization: Bearer $TG_TOKEN"
curl -X POST "$TG_URL/api/v1/player/mark-watched" -H "Authorization: Bearer $TG_TOKEN"

# Pause watch history recording when walking away
curl -X POST "$TG_URL/api/v1/player/record-history/off" -H "Authorization: Bearer $TG_TOKEN"

# Turn on Dialogue Clarity AI mode (for noisy/interrogation audio)
curl -X POST "$TG_URL/api/v1/player/voice-enhance" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"mode":"dialogue_clarity"}'

# Volume up / down, or set exact percent
curl -X POST "$TG_URL/api/v1/player/volume/up" -H "Authorization: Bearer $TG_TOKEN"
curl -X POST "$TG_URL/api/v1/player/volume" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"percent":50}'
```

## Cloud Sync & Security Trade-Offs

Please read [`DISCLAIMER.md`](DISCLAIMER.md) before enabling iCloud auth sync or LAN API access. The main things to know:

- **iCloud Drive session sync is NOT separately encrypted:** On ad-hoc unsigned builds, iCloud sync writes to your private iCloud Drive folder (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/`). If you turn on **Sync Google & YouTube Sign-In via iCloud Drive**, your OAuth tokens and YouTube/Google cookies are saved in `auth-sessions/<deviceId>.json` with `0600` permissions, without an extra app-level encryption passphrase. Anyone or any process with access to your unlocked macOS account or iCloud Drive can read those tokens. If you don't want that, keep the toggle off and click **Clear Cloud Sessions** in **Settings -> Account & Sync**.
- **Unsigned local credential storage (`0600`):** Signed Developer ID builds use macOS Keychain. Ad-hoc unsigned builds store local OAuth credentials (and your optional Google Gemini API key, if configured) in `~/Library/Application Support/TubeGuide/auth-credentials.json` (`0600`) so macOS doesn't spam you with Keychain password popups on every launch. Your Gemini API key is strictly local and is never synced to iCloud Drive, CloudKit, or database backups. Any process running as your user can read that file.
- **Optional Google Gemini Decisions API (Off by default):** Only if you explicitly opt in and provide your own local Gemini API key, TubeGuide sends candidate video metadata (titles, channel names, tags, short descriptions, optional thumbnails if enabled) and your channel routing descriptions to `generativelanguage.googleapis.com/v1beta/decisions` using your API key. Keep the toggle off to stay 100% on-device.
- **Plaintext local HTTP API:** The REST API uses constant-time Bearer token checking and binds strictly to `127.0.0.1` by default, but it is plain HTTP (no TLS). Only turn on `0.0.0.0` LAN access on a private home network you trust.
- **Unofficial YouTube web hooks:** Watch history sync (`/feed/history`), multi-feed sync (Home, Subscriptions, Watch Later, Liked videos, and Up Next sidebar harvesting), player controls, and in-player subscribing rely on YouTube's web frontend and internal endpoints, which Google can change at any time.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` / `K` / `Click Video` | Play / Pause |
| `M` | Mute / Unmute |
| `Mouse Wheel` | Volume Up / Down (Full Screen) |
| `C` | Toggle Closed Captions |
| `F` / `Double-Click Video` | Toggle native macOS Full Screen |
| `N` / `W` | Open Skip menu (Once / 30 Days / Forever / Show Less from This Channel) |
| `S` | Confirm prompted SponsorBlock skip (or Undo last skip) |
| `Shift+A` | Cycle Audio Normalization mode |
| `Shift+V` | Cycle AI Voice Isolation / Dialogue Clarity mode |
| `Shift+B` | Open Don't Show / Block Channel options |
| `0-9` | Direct channel number tuning |
| `↑` / `↓` | Surf previous / next channel (Full Screen) |
| `G` | Toggle 4-row Mini-Guide drawer (Full Screen) |
| `Esc` | Dismiss HUD menus / Mini-Guide / exit Full Screen |

## Building From Source

Requires macOS 14+ and Swift 6.0+ (Command Line Tools or Xcode 16+). No external Swift packages required.

```bash
git clone https://github.com/astundzia/tubeguide.git
cd tubeguide

# Build release dist/TubeGuide.app (default target)
make

# Build and install to /Applications (clears quarantine attributes)
make install

# Build and launch dist/TubeGuide.app
make open

# Run the offline Swift Testing suite
make test

# Build a local DMG + SHA-256 + Homebrew Cask
make dmg SKIP_NOTARIZE=1

# List all targets and configurable variables
make help
```

Building locally avoids the Gatekeeper warning on the Mac that built the app because locally compiled bundles do not carry `com.apple.quarantine`. You can also invoke the underlying scripts directly (e.g., `./Scripts/test.sh`, `./Scripts/Release/build_app_bundle.sh`, and `./Scripts/Release/package_dmg.sh`).

## License

Released under the [MIT License](LICENSE). Use it, break it, fork it, whatever you want. Not affiliated with Google, YouTube, Apple, SponsorBlock, or Bitfocus.
