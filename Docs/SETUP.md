# TubeGuide — Developer Setup & Operations Guide

This guide covers building, running, authenticating, syncing, and packaging **TubeGuide** for macOS.

---

## 1. System Prerequisites

| Requirement | Minimum | Notes |
| :--- | :--- | :--- |
| **macOS** | macOS 14.0 (Sonoma) or newer | Apple Silicon (`arm64`) or Intel (`x86_64`) |
| **Swift Toolchain** | Swift 6.0+ | Provided by Xcode Command Line Tools (`xcode-select --install`) |
| **Full Xcode** | *Optional* | Not required to build, test, or run `TubeGuideMac` via Swift Package Manager |
| **SwiftLint** | *Optional* | Used locally or in CI (`brew install swiftlint`) |
| **Apple Developer ID** | *Optional* | Only needed for signed/notarized `.dmg` distribution or private iCloud (`CloudKit`) sync |

Verify your toolchain:

```bash
xcode-select --install   # skip if already installed
swift --version          # expect Swift 6.0 or newer
```

---

## 2. Building, Testing, and Running

### Build All Targets

```bash
git clone https://github.com/astundzia/tubeguide.git
cd tubeguide
swift build
```

### Run the Test Suite

Always run tests via `./Scripts/test.sh` rather than bare `swift test`:

```bash
./Scripts/test.sh
# Or in parallel:
./Scripts/test.sh --parallel
```

> **Why `./Scripts/test.sh`?** TubeGuide uses Swift Testing (`--disable-xctest --enable-swift-testing`). When running on macOS with Command Line Tools (without full Xcode selected), `Scripts/test.sh` automatically passes `-load-plugin-library` for `libTestingMacros.dylib` so `@Test` macros compile cleanly.

All unit and integration tests run 100% offline using recorded fixtures and stubbed transports—no Google credentials or network access are required.

### Run the macOS App Locally

```bash
swift run TubeGuideMac
```

On first launch (with zero environment variables required), TubeGuide opens directly into the built-in **Google Sign-In onboarding flow**:
1. **Step 1 — Google & YouTube Premium Sign-In:** Sign in via the embedded WebKit view so playback stays ad-free with `1080p Enhanced Bitrate` / `4K` and background `/feed/history` sync.
2. **Step 2 — Connect YouTube Subscriptions (OAuth 2.0):** Click **Import `client_secret.json` & Sign in with Google** (or paste your Desktop OAuth Client ID once) to persist it securely in your macOS Keychain and immediately launch Google OAuth, or choose **Continue Without API Sync**.

TubeGuide stores its local data in standard macOS user locations:

- **SQLite WAL database:** `~/Library/Application Support/TubeGuide/tubeguide.sqlite`
- **OAuth client configuration & tokens:** macOS Keychain under service `com.astundzia.tubeguide.auth`
- **Media session cookies:** Persistent `WKWebsiteDataStore` (`YouTubeWebPlayerView` + background history sync)

---

## 3. Google Cloud Console OAuth 2.0 Setup (Control Plane)

TubeGuide uses a personal Google Cloud OAuth 2.0 **Desktop App** client with PKCE (`S256`) and loopback redirect (`http://127.0.0.1:<ephemeral_port>`) to sync your YouTube subscriptions and enrich video metadata via YouTube Data API v3.

### Step-by-Step Setup

1. **Create a Google Cloud Project**
   - Open [Google Cloud Console](https://console.cloud.google.com/) and create a new personal project (e.g., `TubeGuide Personal`).
2. **Enable YouTube Data API v3**
   - Navigate to **APIs & Services → Library**, search for **YouTube Data API v3**, and click **Enable**.
3. **Configure the OAuth Consent Screen**
   - Navigate to **Google Auth Platform → Overview / Audience / Data Access** (or **APIs & Services → OAuth consent screen**).
   - Select **External** user type and fill in basic app info (app name `TubeGuide`, your support/developer email).
   - Open **Data Access → Add or remove scopes**. In the right drawer, either type `youtube.readonly` into the **Filter** box at the top (the list is sorted A→Z by API, so YouTube is on the last page), or scroll down to **Manually add scopes**, paste the scope below, and click **Add to table**:
     ```text
     https://www.googleapis.com/auth/youtube.readonly
     ```
     Check **`.../auth/youtube.readonly`** (*View your YouTube account*), click **Update**, then click **Save** on the Data Access page. *(Refresh the page if YouTube scopes don't appear immediately after enabling YouTube Data API v3.)*
   - **Configure Branding & Publishing Status:**
     - **Google Workspace accounts — _Internal_ (Easiest):** If your Google account belongs to a Google Workspace organization, simply select **Internal** under **Audience** and skip Branding & Publishing completely (no URLs required, no 7-day token expiry, and no unverified-app prompt).
     - **Personal `@gmail.com` — Option A: _In Production_ (Recommended, no 7-day token expiry):** Before Google enables the **Publish app** button, open **Google Auth Platform → Branding** and fill in all required fields: **App name** (`TubeGuide`), **User support email**, **Application home page URL**, **Application privacy policy URL** (plus **Authorized domains** if using a custom domain), and **Developer contact email**, then click **Save**. Return to **Audience → Publishing status** and click **Publish app**. You do not need public Google verification for personal use—during your one-time sign-in, click **Advanced → Go to TubeGuide (unsafe)** to authorize your own account.
     - **Personal `@gmail.com` — Option B: Quick Start (_Testing_ mode, no URLs required):** Leave Publishing status in **Testing**, go to **Audience → Test users → + Add users**, add your own Google email, and click **Save**. This works immediately, though Google expires Testing-mode refresh tokens every **7 days** until you complete Branding and publish.
4. **Create a Desktop App OAuth Client ID**
   - Navigate to **APIs & Services → Credentials → Create Credentials → OAuth client ID**.
   - Set **Application type** to **Desktop app** (loopback `127.0.0.1` redirects are enabled automatically).
   - Download the JSON file (`client_secret_*.json`) or copy the generated **Client ID** (`<digits>-<hash>.apps.googleusercontent.com`).
5. **Sign In Directly Inside TubeGuide (No Environment Variables Needed)**
   - Launch TubeGuide (`swift run TubeGuideMac` or open `TubeGuide.app`).
   - On Step 2 of the startup **Google Sign-In** flow (or anytime later under **Settings → Account & Sync**):
     - Click **Import `client_secret.json`…** and select the JSON file downloaded from Google Cloud Console, **or** paste your **Client ID** (and optional Client Secret) into the form.
   - TubeGuide saves your client configuration permanently in macOS Keychain and immediately opens Google Sign-In in your browser. Once approved, your subscriptions sync automatically and tokens persist in Keychain.
   - *(Optional for pre-configured builds)*: You can also embed a default Client ID in `Info.plist` (`TubeGuideOAuthClientID`) via `./Scripts/Release/build_app_bundle.sh --oauth-client-id "<id>"`, or override via `TUBEGUIDE_OAUTH_CLIENT_ID` when unconfigured in Keychain.

---

## 4. Daily YouTube Data API v3 Quota Budget

Every personal Google Cloud project starts with **10,000 API units/day**. TubeGuide tracks every API call in a SQLite daily quota ledger (keyed by UTC date) and enforces hard ceilings so background workers never exhaust your quota:

- **Total daily cap:** `10,000` units/day (`ConfigConstants.maxDailyTotalQuotaUnits`)
- **Discovery search cap:** `3,000` units/day (`ConfigConstants.maxDailySearchQuotaUnits` — max 30 `search.list` calls/day, cached for 48 hours)
- **Zero-quota upload polling:** Subscribed channel uploads are polled every 30 minutes via public Atom RSS feeds (`https://www.youtube.com/feeds/videos.xml?channel_id=<ID>`) across up to 8 concurrent connections using `ETag` (`If-None-Match`) and `If-Modified-Since` conditional `304 Not Modified` requests at **0 API units**.

| Operation | Endpoint | Unit Cost | Frequency | Est. Daily Units |
| :--- | :--- | :--- | :--- | :--- |
| Sync ~300 subscriptions | `subscriptions.list` | 1 unit / 50 subs | 1x / day | 6 units |
| Poll subscribed uploads | Public Atom RSS XML | **0 units** | Every 30 min | 0 units |
| Enrich ~250 new uploads | `videos.list` (batch 50) | 1 unit / 50 videos | Incremental | 5 units |
| Non-subscribed theme discovery | `search.list` (max 30/day) | 100 units / query | Cached 48h | 0 – 3,000 units |
| Enrich discovery results | `videos.list` (batch 50) | 1 unit / 50 videos | Incremental | 0 – 30 units |
| **Typical Daily Total** | — | — | — | **11 – 3,041 units** |

> **Tip:** Setting **Prefer subscribed channels** to `100%` in **Settings → Guide & Content Curation** disables `search.list` discovery calls completely, keeping daily consumption near ~11 units/day. Monitor real-time usage under **Settings → Account & Sync → YouTube Data API v3 Daily Quota Meter**.

---

## 5. One-Time YouTube Premium Media Session Sign-In

TubeGuide uses dual-plane authentication: OAuth powers metadata ingestion, while a persistent `WKWebsiteDataStore` session powers playback so your YouTube Premium benefits remain active (ad-free playback, `1080p Enhanced Bitrate` / `4K`, server-side watch history updates, and offscreen `/feed/history` sync).

1. Open **Settings → Account & Sync**.
2. In the **YouTube Media Session (WKWebsiteDataStore)** card, click **Sign In to YouTube (Media Session)**.
3. Sign in with your YouTube Premium Google account in the embedded WebKit sheet and close the sheet once YouTube finishes loading.
4. Click the refresh button next to the session status to confirm active cookies are detected and verify the **YouTube Premium** pill badge appears in the top window bar.
5. Once authenticated, TubeGuide's background history worker periodically scrapes `/feed/history` (every 30 minutes, or on demand via **Sync Watch History Now**) so videos you watch on phones, browsers, or TVs are excluded from re-airing.

---

## 6. Importing Historical Watch History (Google Takeout)

Because the YouTube Data API v3 no longer exposes historical watch history, you can bulk-seed your prior watch history once from Google Takeout so TubeGuide immediately avoids scheduling videos you have already watched:

1. Go to [Google Takeout](https://takeout.google.com/).
2. Click **Deselect all**.
3. Scroll down and check **YouTube and YouTube Music**.
4. Click **Multiple formats** and change the **history** format from `HTML` to **`JSON`**.
5. Click **All YouTube data included**, deselect everything except **history**, and create the export.
6. Download and unzip the archive, then locate:
   ```text
   Takeout/YouTube and YouTube Music/history/watch-history.json
   ```
7. In TubeGuide, open **Settings → Account & Sync → Google Takeout Watch History Importer**.
8. Click **Import Takeout JSON...** and select `watch-history.json`.

TubeGuide streams and deduplicates the JSON file into SQLite (`watch_history` with `source = 'takeout'`) and reports total, imported, duplicate, and malformed entry counts. You can always allow a specific video to air again via right-click → **Allow Replay** or inside **Watch History**.

---

## 7. Optional Private iCloud (`CloudKit`) Sync Setup

TubeGuide supports private `CKSyncEngine` delta sync across your own Apple devices using container:

```text
iCloud.com.astundzia.tubeguide
```

Synced durable records include themes, channel memberships, blocked/theme-muted channels, global curation settings, and your compact watch ledger.

> **Safe fallback for unsigned local builds:** `CloudKitSyncTransport` inspects process entitlements via `SecTaskCopyValueForEntitlement` before instantiating `CKContainer`. In `swift run` launches or ad-hoc signed `.app` bundles without iCloud entitlements, CloudKit safely reports **Unavailable** without crashing.

### Enabling CloudKit in a Signed Build

1. Enroll in the **Apple Developer Program** and create a **Developer ID Application** signing certificate in Keychain Access.
2. In the Apple Developer Portal:
   - Register App ID `com.astundzia.tubeguide` with the **iCloud (CloudKit)** capability.
   - Register iCloud container `iCloud.com.astundzia.tubeguide` and associate it with `com.astundzia.tubeguide`.
3. Create an entitlements file (e.g., `TubeGuide.entitlements`, kept outside git or injected via CI secret):

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.developer.icloud-services</key>
    <array>
        <string>CloudKit</string>
    </array>
    <key>com.apple.developer.icloud-container-identifiers</key>
    <array>
        <string>iCloud.com.astundzia.tubeguide</string>
    </array>
</dict>
</plist>
```

4. Build and sign `TubeGuide.app` with your Developer ID and entitlements:

```bash
export DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"
./Scripts/Release/build_app_bundle.sh \
  --version 1.0.0 \
  --entitlements /path/to/TubeGuide.entitlements
```

5. Launch the signed `TubeGuide.app`, enable iCloud sync in **Settings → General**, and verify status under **Settings → Account & Sync → iCloud (CloudKit) Sync Diagnostics**.

---

## 8. Packaging a Local `.app` / `.dmg` and Notarized Releases

Release scripts live in `Scripts/Release/` and output artifacts into `dist/` (which is `.gitignore`d).

### Local Unsigned (Ad-Hoc Signed) Build & DMG

```bash
# Quick Makefile shortcuts (defaults VERSION to latest git tag or 1.0.0)
make app                    # Build release dist/TubeGuide.app (ad-hoc signed)
make install                # Install dist/TubeGuide.app to /Applications (clears xattr)
make dmg SKIP_NOTARIZE=1    # Package dist/TubeGuide-<version>.dmg, .sha256, and tubeguide.rb

# Or invoke the release scripts directly:
./Scripts/Release/build_app_bundle.sh --version 1.0.0
./Scripts/Release/package_dmg.sh --version 1.0.0
```

> **Gatekeeper behavior:** Locally built `.app` bundles open immediately on the Mac that built them because they do not carry macOS's `com.apple.quarantine` extended attribute. If you download or share an unsigned/ad-hoc `.dmg` or `.zip`, macOS Gatekeeper blocks it on first launch—allow it via **System Settings → Privacy & Security → Open Anyway** (macOS 15+), right-click → **Open** (macOS 14), or `xattr -dr com.apple.quarantine /Applications/TubeGuide.app`. To eliminate Gatekeeper prompts on distributed builds, follow **Signed & Notarized Local Release** below.

Pass `--skip-build` to `build_app_bundle.sh` if you already ran `swift build -c release --product TubeGuideMac`.

### Signed & Notarized Local Release

Store your notarytool credentials once in Keychain (recommended):

```bash
xcrun notarytool store-credentials "tubeguide-notary" \
  --apple-id "you@example.com" \
  --team-id "YOUR_TEAM_ID" \
  --password "xxxx-xxxx-xxxx-xxxx"
```

Then run both scripts with signing and notarization enabled:

```bash
export DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)"
export NOTARYTOOL_KEYCHAIN_PROFILE="tubeguide-notary"
# Alternatively set APPLE_ID, APPLE_TEAM_ID, and APPLE_APP_PASSWORD

./Scripts/Release/build_app_bundle.sh --version 1.0.0
./Scripts/Release/package_dmg.sh --version 1.0.0
```

Outputs generated in `dist/`:
- `dist/TubeGuide.app` — macOS application bundle (`com.astundzia.tubeguide`, `tubeguide://` URL scheme)
- `dist/TubeGuide-1.0.0.dmg` — Compressed UDZO disk image containing `TubeGuide.app` and `/Applications` symlink (stapled when notarized)
- `dist/TubeGuide-1.0.0.dmg.sha256` — SHA-256 checksum verified after stapling
- `dist/tubeguide.rb` — Rendered Homebrew Cask formula ready for a personal tap or `brew install --cask ./dist/tubeguide.rb`

### Automated GitHub Actions Release Workflow

`.github/workflows/release.yml` runs on `macos-15` whenever you push a semver tag (`v*`) or trigger **Run workflow** (`workflow_dispatch`) manually:

```bash
git tag v1.0.0
git push origin v1.0.0
```

The workflow runs `./Scripts/test.sh --parallel`, builds `TubeGuide.app`, packages `TubeGuide-<version>.dmg` + `.sha256` + `tubeguide.rb`, and attaches them to the GitHub Release (manual `workflow_dispatch` runs create a draft release for review).

Configure these optional repository secrets under **Settings → Secrets and variables → Actions** to enable Developer ID signing and Apple notarization in CI (when omitted, CI falls back gracefully to ad-hoc signing and skips notarization):

| Secret | Required For | Description |
| :--- | :--- | :--- |
| `MACOS_CERT_P12_BASE64` | Signing | Base64-encoded Developer ID Application `.p12` certificate (`base64 -i cert.p12 \| pbcopy`) |
| `MACOS_CERT_PASSWORD` | Signing | Export password for the `.p12` certificate |
| `DEVELOPER_ID_APPLICATION` | Signing | Full signing identity name (e.g., `Developer ID Application: Name (TEAMID)`) |
| `MACOS_ENTITLEMENTS_BASE64` | *Optional* | Base64-encoded entitlements plist (for CloudKit iCloud sync builds) |
| `APPLE_ID` | Notarization | Apple ID email for `xcrun notarytool` |
| `APPLE_TEAM_ID` | Notarization | 10-character Apple Developer Team ID |
| `APPLE_APP_PASSWORD` | Notarization | App-specific password generated at `appleid.apple.com` |
