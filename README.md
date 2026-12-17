# TubeGuide

A macOS app that turns your YouTube subscriptions into an old-school cable TV guide.

![TubeGuide on macOS](Docs/screenshots/tubeguide-macos.jpg)

> **Quick disclaimer:** This is a personal hobby project put together with a lot of help from AI coding tools. It works well on my own Mac, but your mileage may vary (YMMV). YouTube breaks things occasionally, and there are a few real security trade-offs with local unsigned builds and iCloud sync that you should read about below and in [`DISCLAIMER.md`](DISCLAIMER.md). Everything here is released under the [MIT License](LICENSE).

## Features

**TV Guide & Video Player**
- **Numbered themed channels** (`CH 02`, `CH 04`, `CH 06`, etc.) with a 24-hour scrolling Electronic Program Guide (EPG).
- **Split-Deck and native macOS Full Screen:** Watch in the top-left 16:9 player with the live video description, next-up preview, and SponsorBlock log beside it, or hit `F` to go into real macOS Full Screen with a slide-up Mini-Guide (`G`), channel-surf banner, and `0-9` channel number tuning.
- **Untuned channels stay paused:** Any channel you aren't tuned into stays frozen at `0:00` so videos never get marked watched behind your back. If you start a video and switch away, the timeline shows how much time is actually left on it.
- **On-video controls:** Volume slider and mute (`M`), closed captions toggle (`C`), **Subscribe / Unsubscribe** button right on the player, live-edge jump for livestreams, and AirPlay 2 output selection.
- **Quick curation from the player or timeline:**
  - Click any video in the grid to swap it into the player right away.
  - Hover a video in the timeline to get a quick title/description preview right next to it.
  - Right-click a slot (or press `N` / click **Skip Video**) to skip it once, hide it for 30 days, or skip it forever inside TubeGuide (it never touches your YouTube history or likes).
  - Mark a video as watched from the timeline or the player's `•••` menu.
  - Hide a creator from a single theme or block a channel globally (with a confirmation dialog and a 6-second Undo banner). Blocking a channel immediately clears every upcoming video from that channel off your timelines.

**Real-Time Volume Normalization & AI Speech Restoration**
- **Broadcast volume leveling:** YouTube turns loud videos down, but it won't turn quiet videos up. TubeGuide taps its own macOS audio output through CoreAudio and runs a 3-stage leveling chain: YouTube's content loudness metadata for initial pre-gain, a rolling 400 ms / 3,000 ms RMS follower (`-50 dBFS` noise gate so silence doesn't boost hiss, `1.5 dB/s` slew rate, `+12 dB` boost cap), and a leveling compressor plus `-1.0 dB` peak limiter. Pick between `Standard Broadcast (-16 LUFS)`, `Late Night Boost (-14 LUFS)`, `Attenuate Only` (good for music channels), or `Off`, with per-channel overrides (`Shift+A` to cycle).
- **AI noise reduction and dialogue clarity (`Shift+V`):** Built because I watch a lot of police interrogation videos where the room mic is terrible. On macOS 14.2+, TubeGuide runs Apple's on-device neural `AUSoundIsolation` model alongside a 5-band speech restoration EQ (cuts HVAC rumble, boxy room resonance, and preamp hiss while boosting vocal clarity and consonant intelligibility) and speech dynamics leveling. Pick `Voice Clean` for general background noise or `Dialogue Clarity` for distant/whispered room mics.
- *Note:* macOS will ask once for **System Audio Recording Only** permission so CoreAudio can process TubeGuide's own WebKit audio stream. If you decline, playback and the volume slider still work normally using native browser audio.

**SponsorBlock**
- Fetches segments in the background using SponsorBlock's hash-prefix API (`sponsor.ajay.app/api/skipSegments/<4-hex-prefix>`).
- Per-category rules (Auto-Skip, Mute, Prompt with `[S]`, Seekbar Only, or Off) for Sponsor, Self-Promo, Intro, Outro, Interaction, Preview, Filler, and Non-Music sections.
- Adjusts EPG slot lengths for auto-skipped time, draws colored markers on the scrub bar, supports one-key undo (`S`), and keeps a running total of time saved.

**Watch History & Smart Scheduling**
- Tracks what you finish locally, pulls your recent YouTube watch history in the background from `/feed/history` so videos you already watched on your phone don't show up again, and supports one-time Google Takeout `watch-history.json` imports.
- Can scan your watch history to suggest starter themes and channel groupings automatically.
- Local SQLite cache + zero-quota Atom RSS polling keep YouTube API usage very low (more detail below).

**Private iCloud Sync**
- Syncs themes, channel lists, blocklists, settings, watch history, and live guide snapshots across your Macs via iCloud Drive (or CloudKit on Developer ID signed builds).
- Optionally syncs your Google/YouTube sign-in sessions so a second Mac can load the exact same TV guide in one click. Read the security notes below before turning that option on.

**Local REST API (Bitfocus Companion)**
- Runs a small local HTTP REST API with Bearer token auth so you can control playback, skip, block, change channels, mute, adjust volume, toggle captions, switch voice AI modes, or subscribe from **Bitfocus Companion** on a Stream Deck or from scripts.

## Why I Made This

I miss the old cable and satellite TV guides from before everything turned into an algorithmic thumbnail wall. You didn't spend 20 minutes picking something to watch. You just flipped to a channel with the vibe you wanted and let it endlessly play in the background.

I wanted that same experience for my YouTube subscriptions on macOS: pick a theme channel, let it run continuously without loud/quiet volume jumps or sponsor reads, and control it from a Stream Deck running Bitfocus Companion.

## Download & Install (macOS)

1. Grab the latest `.dmg` or `.zip` from the [GitHub Releases](https://github.com/astundzia/tubeguide/releases) page (Apple Silicon `arm64`, macOS 14+).
2. Open the `.dmg` and drag **TubeGuide.app** into **Applications**.
3. Because the precompiled builds are ad-hoc signed (no paid Apple Developer ID cert), Gatekeeper will block it the first time you double-click it. Either right-click **TubeGuide.app** -> **Open** -> **Open**, or run:
   ```bash
   xattr -dr com.apple.quarantine /Applications/TubeGuide.app
   ```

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

### Setup

1. Open **Settings -> General -> Remote Control REST API**.
2. The server runs on `127.0.0.1:17842` by default. Copy your auto-generated Bearer token (stored locally with `0600` permissions, never synced to iCloud). You can rotate it anytime with **Regenerate**.
3. If Companion is running on another machine on your home network, flip on **Allow Local Network (LAN) access (`0.0.0.0`)** and connect to `http://<your-mac-ip>:17842`.

### Bitfocus Companion (`generic-http`)

1. Add a **Generic HTTP (`generic-http`)** connection in Companion with Base URL `http://127.0.0.1:17842` (or your Mac's LAN IP).
2. Add an **HTTP: POST** action to a button:
   - **URI:** `/api/v1/player/skip` (or any endpoint below)
   - **Header input (JSON):** `{"Authorization": "Bearer YOUR_TOKEN_HERE", "Content-Type": "application/json"}`
   - **Body:** `{"scope": "thirtyDays"}` (or `{}` for simple toggles)

### Endpoints

Every request must include `Authorization: Bearer <token>`. Missing or wrong tokens get `401 Unauthorized`.

| Method | Endpoint | JSON Body | What it does |
| --- | --- | --- | --- |
| `GET` | `/api/v1/status` | (none) | Playback state, mute, volume, captions, audio norm, voice AI, active channel, Now Airing, Next Up |
| `GET` | `/api/v1/channels` | (none) | List active themed channels and what's currently airing on each |
| `POST` | `/api/v1/player/skip` | `{"scope": "once" \| "thirtyDays" \| "forever"}` (optional `themeId`, `videoId`) | Skip current video or a specific timeline slot inside TubeGuide |
| `POST` | `/api/v1/player/block` | `{"scope": "theme" \| "global"}` (optional `channelId`, `themeId`) | Hide creator from current theme or block channel across all themes |
| `POST` | `/api/v1/player/channel` | `{"channelNumber": 6}` or `{"themeId": "..."}` or `{"delta": 1}` or `{"untune": true}` | Tune by channel number/ID, surf up (`+1`) / down (`-1`), or untune |
| `POST` | `/api/v1/player/pause` | `{}` | Pause playback |
| `POST` | `/api/v1/player/play` | `{}` | Resume playback |
| `POST` | `/api/v1/player/toggle-play` | `{}` | Toggle play/pause |
| `POST` | `/api/v1/player/mute` | `{}` or `{"muted": true \| false}` | Toggle or set mute |
| `POST` | `/api/v1/player/volume` | `{"volume": 0.65}` or `{"percent": 65}` | Set volume (`0.0-1.0` or `0-100`) |
| `POST` | `/api/v1/player/audio-norm` | `{}` or `{"mode": "off" \| "standard_broadcast" \| "late_night_boost" \| "attenuate_only"}` | Cycle or set volume normalization |
| `POST` | `/api/v1/player/captions` | `{}` or `{"enabled": true \| false}` | Toggle or set closed captions |
| `POST` | `/api/v1/player/voice-enhance` | `{}` or `{"mode": "off" \| "voice_isolation" \| "dialogue_clarity"}` | Cycle or set AI voice isolation / dialogue clarity |
| `POST` | `/api/v1/player/subscribe` | `{}` or `{"subscribed": true \| false, "channelId": "..."}` | Toggle or set subscription on current (or specified) channel |

### Example `curl` commands

```bash
export TG_URL="http://127.0.0.1:17842"
export TG_TOKEN="paste-your-token-here"

# Check status
curl -s "$TG_URL/api/v1/status" -H "Authorization: Bearer $TG_TOKEN"

# Skip current video for 30 days
curl -X POST "$TG_URL/api/v1/player/skip" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"scope":"thirtyDays"}'

# Next channel
curl -X POST "$TG_URL/api/v1/player/channel" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"delta":1}'

# Turn on Dialogue Clarity AI mode (for noisy/interrogation audio)
curl -X POST "$TG_URL/api/v1/player/voice-enhance" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"mode":"dialogue_clarity"}'

# Toggle closed captions
curl -X POST "$TG_URL/api/v1/player/captions" -H "Authorization: Bearer $TG_TOKEN"

# Set volume to 50%
curl -X POST "$TG_URL/api/v1/player/volume" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"percent":50}'
```

## Cloud Sync & Security Trade-Offs

Please read [`DISCLAIMER.md`](DISCLAIMER.md) before enabling iCloud auth sync or LAN API access. The main things to know:

- **iCloud Drive session sync is NOT separately encrypted:** On ad-hoc unsigned builds, iCloud sync writes to your private iCloud Drive folder (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/`). If you turn on **Sync Google & YouTube Sign-In via iCloud Drive**, your OAuth tokens and YouTube/Google cookies are saved in `auth-sessions/<deviceId>.json` with `0600` permissions, without an extra app-level encryption passphrase. Anyone or any process with access to your unlocked macOS account or iCloud Drive can read those tokens. If you don't want that, keep the toggle off and click **Clear Cloud Sessions** in **Settings -> Account & Sync**.
- **Unsigned local credential storage (`0600`):** Signed Developer ID builds use macOS Keychain. Ad-hoc unsigned builds store local OAuth credentials in `~/Library/Application Support/TubeGuide/auth-credentials.json` (`0600`) so macOS doesn't spam you with Keychain password popups on every launch. Any process running as your user can read that file.
- **Plaintext local HTTP API:** The REST API uses constant-time Bearer token checking and binds strictly to `127.0.0.1` by default, but it is plain HTTP (no TLS). Only turn on `0.0.0.0` LAN access on a private home network you trust.
- **Unofficial YouTube web hooks:** Watch history scraping (`/feed/history`), player controls, and in-player subscribing rely on YouTube's web frontend and internal endpoints, which Google can change at any time.

## Keyboard Shortcuts

| Key | Action |
| --- | --- |
| `Space` / `K` | Play / Pause |
| `M` | Mute / Unmute |
| `Mouse Wheel` | Volume Up / Down (Full Screen) |
| `C` | Toggle Closed Captions |
| `F` | Toggle native macOS Full Screen |
| `N` / `W` | Open Skip menu (Once / 30 Days / Forever) |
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

# Run the offline Swift Testing suite
./Scripts/test.sh

# Build TubeGuide.app and a local DMG
./Scripts/Release/build_app_bundle.sh --version 1.0.1
./Scripts/Release/package_dmg.sh --version 1.0.1 --skip-notarize
open dist/TubeGuide.app
```

## License

Released under the [MIT License](LICENSE). Use it, break it, fork it, whatever you want. Not affiliated with Google, YouTube, Apple, SponsorBlock, or Bitfocus.
