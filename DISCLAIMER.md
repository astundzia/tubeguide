# Disclaimer & Security Notice

> **Your mileage may vary (YMMV).** TubeGuide is an experimental personal project shared openly in case others find it useful. Expect rough edges, breaking changes when upstream YouTube surfaces shift, and platform quirks—especially on unsigned local builds.

## Heavy AI Influence Disclosure

This codebase, its architecture, tests, packaging scripts, and documentation were **created with a large amount of influence and code generation from AI assistants** guided through iterative prototyping and manual testing. While the project includes an extensive automated Swift Testing suite and multiple code-review passes, AI-assisted software can still harbor subtle logic flaws, edge-case regressions, or unintended security weaknesses. Review the code yourself before trusting it with sensitive accounts or networks.

## Security Issues & Known Trade-Offs

Please understand these security characteristics before using TubeGuide:

1. **Optional iCloud Drive Sync of Auth Tokens & Session Cookies:**
   - When *"Sync Google & YouTube Sign-In via iCloud Drive"* is enabled in Settings, TubeGuide exports your Google OAuth credentials/tokens and `.youtube.com` / `.google.com` WebKit session cookies into JSON files (`0600` POSIX permissions) inside your private iCloud Drive folder (`~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/auth-sessions/`).
   - Although stored in your private Apple ID iCloud container with `0600` file permissions, these files are **not encrypted with a separate app-level passphrase** and are accessible to any unlocked device or process running under your macOS user account or Apple ID iCloud Drive.
   - If you prefer not to store credentials or cookies in iCloud Drive, leave this toggle **off** and click **Clear Cloud Sessions** in **Settings → Account & Sync**.
2. **Ad-Hoc Unsigned macOS Builds & Local Credential Storage:**
   - Precompiled releases and local unsigned builds are ad-hoc signed rather than Apple Developer ID notarized. Because macOS Keychain ACLs prompt for your login password on every relaunch of an ad-hoc binary, unsigned builds fall back to a local `0600` JSON file (`~/Library/Application Support/TubeGuide/auth-credentials.json`) instead of macOS Keychain.
   - Any process running under your same macOS user account can read `0600` files in `~/Library/Application Support/TubeGuide/`. Signed Developer ID builds use macOS Keychain automatically.
3. **Local Remote-Control REST API (Plaintext HTTP + Bearer Token):**
   - TubeGuide includes a local HTTP/1.1 REST API (default `127.0.0.1:17842`) protected by a randomly generated 256-bit Bearer token stored locally (`0600`, never synced to iCloud) and verified with constant-time comparison.
   - Traffic is **unencrypted HTTP** (no TLS). By default it binds strictly to loopback (`127.0.0.1`). If you enable **Allow Local Network (LAN) access (`0.0.0.0`)** (for example, to control a Mac connected to a TV from Bitfocus Companion on another device), only do so on a trusted private LAN, as bearer tokens travel in plaintext HTTP headers over your local network.
4. **Unofficial YouTube Surfaces & Fragility:**
   - Watch-history sync (`/feed/history` via offscreen `WKWebView`) and the tvOS InnerTube HLS client rely on undocumented YouTube web/client endpoints that Google/YouTube can change or break at any time without notice.
   - Playback uses YouTube's web player with injected CSS/JavaScript (chrome stripping, Web Audio DSP, telemetry bridge). Use at your own discretion and in accordance with YouTube's Terms of Service.
5. **Third-Party SponsorBlock Requests:**
   - When SponsorBlock is enabled, TubeGuide queries the public SponsorBlock API (`sponsor.ajay.app`) using SHA-256 hash prefixes (`skipSegments/<4-hex-prefix>`) for scheduled videos to preserve privacy, though network metadata is still visible to the SponsorBlock endpoint.
6. **No Warranty / No Formal Security Audit:**
   - This software has not received a formal third-party security audit and is provided **"AS IS"**, without warranty of any kind, under the [MIT License](LICENSE).

## No Affiliation

TubeGuide is an independent open-source project and is **not affiliated with, endorsed by, or sponsored by** Google LLC, YouTube, Apple Inc., SponsorBlock, or Bitfocus. All product names, trademarks, and registered trademarks are property of their respective owners.
