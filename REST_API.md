# TubeGuide Local REST API Reference

TubeGuide runs a small local HTTP REST API so you can control playback, switch channels, skip or block videos, toggle watch history recording, and tweak audio or captions from **[Bitfocus Companion](https://bitfocus.io/companion)** (Stream Deck), Apple Shortcuts, Home Assistant, or shell scripts.

## Setup & Authentication

1. Open **Settings -> General -> Remote Control REST API**.
2. Leave **Enable local HTTP REST API** turned on. By default it binds strictly to `127.0.0.1:17842` (this Mac only).
3. Copy your auto-generated **Bearer Token** (stored locally in `~/Library/Application Support/TubeGuide/remote-api-config.json` with `0600` permissions; never synced to iCloud).
4. If Bitfocus Companion is on another machine on your home network, enable **Allow Local Network (LAN) access (`0.0.0.0`)** and use `http://<your-mac-ip>:17842` instead of `127.0.0.1`. (Keep in mind it is plain HTTP with Bearer auth, so only enable LAN access on a private network you trust.)

Every request requires the `Authorization` header:

```text
Authorization: Bearer YOUR_TOKEN_HERE
```

Requests without a valid token receive `401 Unauthorized`.

For all `curl` examples below, set these two shell variables first:

```bash
export TG_URL="http://127.0.0.1:17842"
export TG_TOKEN="paste-your-bearer-token-here"
```

### Bitfocus Companion Quick Tip (`generic-http`)

1. Add a **Generic HTTP (`generic-http`)** connection with Base URL `http://127.0.0.1:17842` (or `http://<mac-ip>:17842`).
2. For any KISS zero-body button (Next Channel, Prev Channel, Skip 30 Days, Mark Watched, Pause History, Volume Up/Down, Mute, Captions, etc.), add an **HTTP: POST** action:
   - **URI:** `/api/v1/player/channel/next` (or any path below)
   - **Header input (JSON):** `{"Authorization": "Bearer YOUR_TOKEN_HERE"}`
   - **Body:** *(leave empty)*

---

## Status & Channels

### 1. Get Live Player & Guide Status
`GET /api/v1/status`

**Request Body:** None

**`curl` example:**
```bash
curl -s "$TG_URL/api/v1/status" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**Example Response (`200 OK`):**
```json
{
  "activeChannel": {
    "channelNumber": 6,
    "formattedChannelNumber": "CH 06",
    "name": "Science & Space",
    "nowAiringTitle": "I Restored a Rare Dual Car and gave Rides in NYC",
    "slotCount": 42,
    "themeId": "starter-science-space"
  },
  "audioNormalizationMode": "standard_broadcast",
  "isCaptionsEnabled": false,
  "isFullScreen": false,
  "isMuted": false,
  "isPlaying": true,
  "nextUp": {
    "channelId": "UCBJycsmduvYEL83R_U4JriQ",
    "channelTitle": "Marques Brownlee",
    "durationSec": 1245,
    "elapsedSec": 0,
    "isSubscribed": true,
    "title": "Next Scheduled Video",
    "videoId": "dQw4w9WgXcQ"
  },
  "nowAiring": {
    "channelId": "UC_EXAMPLE_CHANNEL",
    "channelTitle": "Prop Department",
    "durationSec": 1452,
    "elapsedSec": 112,
    "isSubscribed": true,
    "title": "I Restored a Rare Dual Car and gave Rides in NYC",
    "videoId": "abc123XYZ00"
  },
  "recordWatchHistory": true,
  "speechEnhancementMode": "off",
  "status": "ok",
  "volume": 0.85,
  "volumePercent": 85
}
```

---

### 2. List Active Channels
`GET /api/v1/channels`

**Request Body:** None

**`curl` example:**
```bash
curl -s "$TG_URL/api/v1/channels" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**Example Response (`200 OK`):**
```json
{
  "channels": [
    {
      "channelNumber": 2,
      "formattedChannelNumber": "CH 02",
      "name": "All Subscriptions",
      "nowAiringTitle": "Latest Upload Title",
      "slotCount": 55,
      "themeId": "starter-all-subscriptions"
    },
    {
      "channelNumber": 6,
      "formattedChannelNumber": "CH 06",
      "name": "Science & Space",
      "nowAiringTitle": "I Restored a Rare Dual Car and gave Rides in NYC",
      "slotCount": 42,
      "themeId": "starter-science-space"
    }
  ]
}
```

---

## Channel Switching (KISS & Parameterized)

### 3. Next Channel (KISS)
`POST /api/v1/player/channel/next`

Surfs forward by one active channel (`+1`).

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/channel/next" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 4. Previous Channel (KISS)
`POST /api/v1/player/channel/previous` (alias: `POST /api/v1/player/channel/prev`)

Surfs backward by one active channel (`-1`).

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/channel/previous" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 5. Tune Directly by Channel Number (KISS)
`POST /api/v1/player/channel/<number>`

Jumps straight to a specific channel number (for example `2`, `04`, `6`, `12`).

**Request Body:** None

**`curl` example (tune to `CH 06`):**
```bash
curl -X POST "$TG_URL/api/v1/player/channel/6" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 6. Untune Active Channel (KISS)
`POST /api/v1/player/untune`

Stops playback on the current channel without marking any video as watched.

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/untune" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 7. Change Channel (JSON Parameterized)
`POST /api/v1/player/channel`

Accepts one of: `channelNumber`, `themeId`, `delta`, or `untune`.

**Example Body (by channel number):**
```json
{
  "channelNumber": 6
}
```

**Example Body (by theme ID):**
```json
{
  "themeId": "starter-science-space"
}
```

**Example Body (relative surf `+1` or `-1`):**
```json
{
  "delta": 1
}
```

**Example Body (untune):**
```json
{
  "untune": true
}
```

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/channel" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"channelNumber": 6}'
```

---

## Playback, Volume & Mute

### 8. Pause Playback
`POST /api/v1/player/pause`

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/pause" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 9. Resume Playback
`POST /api/v1/player/play`

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/play" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 10. Toggle Play / Pause
`POST /api/v1/player/toggle-play`

**Request Body:** None

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/toggle-play" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 11. Mute / Unmute
`POST /api/v1/player/mute`

Omit the body (or send `{}`) to toggle mute, or pass `{"muted": true}` / `{"muted": false}` to set it explicitly.

**Example Body (explicit mute):**
```json
{
  "muted": true
}
```

**`curl` example (toggle mute, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/mute" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (explicitly mute):**
```bash
curl -X POST "$TG_URL/api/v1/player/mute" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"muted": true}'
```

---

### 12. Volume Up / Down (KISS)
`POST /api/v1/player/volume/up` (+5%)
`POST /api/v1/player/volume/down` (-5%)

**Request Body:** None

**`curl` examples:**
```bash
# Increase volume by 5%
curl -X POST "$TG_URL/api/v1/player/volume/up" \
  -H "Authorization: Bearer $TG_TOKEN"

# Decrease volume by 5%
curl -X POST "$TG_URL/api/v1/player/volume/down" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 13. Set Exact Volume
`POST /api/v1/player/volume`

Accepts either `"percent"` (`0` to `100`) or `"volume"` (`0.0` to `1.0`, or `0` to `100`). Setting volume above `0` also unmutes the player.

**Example Body (percent):**
```json
{
  "percent": 65
}
```

**Example Body (normalized float):**
```json
{
  "volume": 0.65
}
```

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/volume" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"percent": 65}'
```

---

## Skip, Mark Watched, Watch History Pause & Block

### 14. Skip Video (KISS Presets)
`POST /api/v1/player/skip/once` (skip once now)
`POST /api/v1/player/skip/30d` (hide for 30 days in TubeGuide)
`POST /api/v1/player/skip/forever` (never show again in TubeGuide)
`POST /api/v1/player/skip/show-less` (hide for 30 days and progressively show less from this channel)

**Request Body:** None

**`curl` examples:**
```bash
# Skip once
curl -X POST "$TG_URL/api/v1/player/skip/once" \
  -H "Authorization: Bearer $TG_TOKEN"

# Hide for 30 days in TubeGuide
curl -X POST "$TG_URL/api/v1/player/skip/30d" \
  -H "Authorization: Bearer $TG_TOKEN"

# Skip forever in TubeGuide
curl -X POST "$TG_URL/api/v1/player/skip/forever" \
  -H "Authorization: Bearer $TG_TOKEN"

# Hide for 30 days and show less from this channel
curl -X POST "$TG_URL/api/v1/player/skip/show-less" \
  -H "Authorization: Bearer $TG_TOKEN"
```

---

### 15. Skip Video (JSON Parameterized)
`POST /api/v1/player/skip`

`scope` accepts `"once"`, `"thirtyDays"` (or `"30d"`), `"forever"`, or `"showLess"` (aliases `"show_less"`, `"show-less"`). Omit `themeId` and `videoId` to skip whatever is currently playing, or include them to skip an upcoming slot in the guide.

**Example Body (current video, 30 days):**
```json
{
  "scope": "thirtyDays"
}
```

**Example Body (specific upcoming slot):**
```json
{
  "scope": "forever",
  "themeId": "starter-science-space",
  "videoId": "abc123XYZ00"
}
```

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/skip" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"scope": "thirtyDays"}'
```

---

### 16. Mark Video as Watched (100%)
`POST /api/v1/player/mark-watched`

Marks the currently playing video (or a specific `videoId`) as `100%` watched in TubeGuide's watch history and immediately advances to the next scheduled video.

**Example Body (optional; omit for currently playing video):**
```json
{
  "videoId": "abc123XYZ00"
}
```

**`curl` example (mark current video 100% watched, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/mark-watched" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (mark a specific video ID 100% watched):**
```bash
curl -X POST "$TG_URL/api/v1/player/mark-watched" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"videoId": "abc123XYZ00"}'
```

---

### 17. Record Watch History / Pause Watch History
`POST /api/v1/player/record-history` (toggle, or pass `{"enabled": true|false}`)
`POST /api/v1/player/record-history/on` (KISS enable)
`POST /api/v1/player/record-history/off` (KISS pause: Don't Record Watch History)

When paused (`enabled: false`), TubeGuide stops marking unattended background playback as watched locally and remembers those video IDs so YouTube `/feed/history` sync won't pull them back in as watched later.

**Example Body (explicit pause):**
```json
{
  "enabled": false
}
```

**`curl` examples:**
```bash
# KISS: pause watch history recording when walking away
curl -X POST "$TG_URL/api/v1/player/record-history/off" \
  -H "Authorization: Bearer $TG_TOKEN"

# KISS: resume watch history recording
curl -X POST "$TG_URL/api/v1/player/record-history/on" \
  -H "Authorization: Bearer $TG_TOKEN"

# Toggle current state (no body)
curl -X POST "$TG_URL/api/v1/player/record-history" \
  -H "Authorization: Bearer $TG_TOKEN"

# Explicit JSON body
curl -X POST "$TG_URL/api/v1/player/record-history" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"enabled": false}'
```

---

### 18. Block Channel (From Theme or Globally)
`POST /api/v1/player/block`

`scope` accepts `"theme"` (hide creator from the active theme only) or `"global"` (block channel across every theme and immediately remove all its scheduled slots). Omit `channelId` and `themeId` to act on the currently playing channel.

**Example Body (block current channel everywhere):**
```json
{
  "scope": "global"
}
```

**Example Body (hide a specific channel from a specific theme):**
```json
{
  "scope": "theme",
  "channelId": "UC_EXAMPLE_CHANNEL",
  "themeId": "starter-science-space"
}
```

**`curl` example:**
```bash
curl -X POST "$TG_URL/api/v1/player/block" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"scope": "global"}'
```

---

## Audio Normalization, AI Voice Enhancement, Captions & Subscribe

### 19. Volume Normalization Mode
`POST /api/v1/player/audio-norm`

Omit the body to cycle modes (`Standard Broadcast` -> `Late Night Boost` -> `Off`), or pass an explicit `"mode"`:
- `"off"`
- `"standard_broadcast"` (alias: `"standard"`, `"broadcast"`)
- `"late_night_boost"` (alias: `"night"`)
- `"attenuate_only"` (alias: `"attenuate"`)

**Example Body:**
```json
{
  "mode": "late_night_boost"
}
```

**`curl` example (cycle mode, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/audio-norm" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (explicit mode):**
```bash
curl -X POST "$TG_URL/api/v1/player/audio-norm" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"mode": "late_night_boost"}'
```

---

### 20. AI Voice Isolation / Dialogue Clarity
`POST /api/v1/player/voice-enhance`

Omit the body to cycle (`Off` -> `Dialogue Clarity` -> `Voice Clean` -> `Off`), or pass an explicit `"mode"`:
- `"off"`
- `"voice_isolation"` (alias: `"clean"`, `"voice"`)
- `"dialogue_clarity"` (alias: `"dialogue"`, `"clarity"`, `"interrogation"`, `"boost"`)

**Example Body:**
```json
{
  "mode": "dialogue_clarity"
}
```

**`curl` example (cycle mode, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/voice-enhance" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (turn on Dialogue Clarity for interrogation / noisy room audio):**
```bash
curl -X POST "$TG_URL/api/v1/player/voice-enhance" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"mode": "dialogue_clarity"}'
```

---

### 21. Closed Captions (CC)
`POST /api/v1/player/captions`

Omit the body to toggle captions on/off, or pass `{"enabled": true}` / `{"enabled": false}`.

**Example Body:**
```json
{
  "enabled": true
}
```

**`curl` example (toggle, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/captions" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (explicitly turn on):**
```bash
curl -X POST "$TG_URL/api/v1/player/captions" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"enabled": true}'
```

---

### 22. Subscribe / Unsubscribe Channel
`POST /api/v1/player/subscribe`

Omit the body to toggle subscription on the currently playing channel, or pass `"subscribed"` and/or `"channelId"`. Updates YouTube via your signed-in session and updates your local `All Subscriptions` channel.

**Example Body (subscribe to current channel):**
```json
{
  "subscribed": true
}
```

**Example Body (unsubscribe from a specific channel):**
```json
{
  "subscribed": false,
  "channelId": "UC_EXAMPLE_CHANNEL"
}
```

**`curl` example (toggle current channel, no body):**
```bash
curl -X POST "$TG_URL/api/v1/player/subscribe" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (explicit subscribe):**
```bash
curl -X POST "$TG_URL/api/v1/player/subscribe" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"subscribed": true}'
```

---

### 23. Regenerate Channel Lineup (Fresh Videos)
`POST /api/v1/guide/regenerate`

Fetches fresh YouTube content (RSS updates, deeper back-catalog uploads via `playlistItems.list`, and paginated/rotated discovery queries when discovery is enabled) and shuffles out the current lineup for a completely fresh list of videos. Omit the body to regenerate every active channel, or scope to a single channel with `themeId` or `channelNumber`.

**Example Body (all fields optional):**
```json
{
  "themeId": "starter-science-space",
  "fetchFresh": true
}
```

**`curl` example (regenerate all channels, no body):**
```bash
curl -X POST "$TG_URL/api/v1/guide/regenerate" \
  -H "Authorization: Bearer $TG_TOKEN"
```

**`curl` example (regenerate channel 6 from local cache only):**
```bash
curl -X POST "$TG_URL/api/v1/guide/regenerate" \
  -H "Authorization: Bearer $TG_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{"channelNumber": 6, "fetchFresh": false}'
```

---

## Standard Command Response & Error Format

Every `POST` command returns `200 OK` with the updated `status` snapshot so Bitfocus Companion variables stay in sync:

```json
{
  "action": "channel",
  "message": "Surfed channel by +1",
  "ok": true,
  "status": {
    "activeChannel": { "..." : "..." },
    "audioNormalizationMode": "standard_broadcast",
    "isCaptionsEnabled": false,
    "isFullScreen": false,
    "isMuted": false,
    "isPlaying": true,
    "recordWatchHistory": true,
    "speechEnhancementMode": "off",
    "status": "ok",
    "volume": 0.85,
    "volumePercent": 85
  }
}
```

Errors return an appropriate HTTP status code (`400`, `401`, `404`, `405`, `409`, `413`, `500`) with:

```json
{
  "error": "unauthorized",
  "message": "Missing or invalid Bearer token."
}
```
