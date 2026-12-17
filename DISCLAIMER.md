# Disclaimer & Security Notice

**Your mileage may vary (YMMV).** TubeGuide is an experimental personal macOS project shared openly in case someone else finds it useful. Expect quirks, rough edges, and upstream breakage whenever YouTube changes its web player or internal endpoints.

## AI-Assisted Development

A large part of this codebase, including Swift modules, tests, packaging scripts, and docs, was written with heavy help from AI coding tools alongside manual testing and iteration. Even with a sizable automated test suite and code review passes, AI-generated code can still contain subtle bugs or security mistakes. Look over the code yourself before trusting it with accounts or networks you care about.

## Security Trade-Offs to Know About

1. **Optional iCloud Drive Sync of Google/YouTube Sessions:**
   - When *"Sync Google & YouTube Sign-In via iCloud Drive"* is enabled in Settings, TubeGuide exports your Google OAuth credentials/tokens and `.youtube.com` / `.google.com` WebKit session cookies to `~/Library/Mobile Documents/com~apple~CloudDocs/TubeGuide/CloudSync/auth-sessions/` as JSON files with `0600` POSIX permissions.
   - These files live in your private iCloud Drive, but they are **not encrypted with a separate app-level master password**. Any unlocked Mac or process with access to your macOS account or iCloud Drive can read them.
   - If you aren't comfortable with that, leave the toggle **off** and click **Clear Cloud Sessions** under **Settings -> Account & Sync**.
2. **Ad-Hoc Unsigned Builds & Local Credential File (`0600`):**
   - Precompiled releases and local unsigned builds are ad-hoc signed rather than notarized with a paid Apple Developer ID. Because ad-hoc binaries trigger a macOS Keychain password prompt on every launch, unsigned builds store OAuth tokens in `~/Library/Application Support/TubeGuide/auth-credentials.json` (`0600`) instead of Keychain.
   - Any process running under your macOS user account can read that file. Signed Developer ID builds use macOS Keychain automatically.
3. **Local HTTP REST API (Plaintext HTTP + Bearer Token):**
   - The local REST API (`127.0.0.1:17842` by default) checks a random 256-bit Bearer token in constant time (stored locally with `0600` permissions, never synced to iCloud), caps request size at 16 KB, and closes stalled connections after 5 seconds.
   - It speaks **unencrypted HTTP** (no TLS). Only turn on **Allow Local Network (LAN) access (`0.0.0.0`)** on a private home network you trust, because the Bearer token is sent in plaintext HTTP headers across the LAN.
4. **System Audio Recording Permission (CoreAudio Process Tap):**
   - For real-time loudness normalization and on-device AI speech restoration on macOS 14.2+, TubeGuide uses Apple's `AudioHardwareCreateProcessTap` API scoped specifically to TubeGuide's own audio processes (including its `WebKit.GPU` helper). All audio processing happens locally in memory and is never recorded to disk or sent anywhere.
5. **Unofficial YouTube Endpoints & Web Injection:**
   - Background watch-history sync (`/feed/history`), player chrome stripping, caption toggling, and in-player subscribe/unsubscribe rely on YouTube's web page DOM and internal web APIs, which Google can change or block at any time. Use at your own discretion and in line with YouTube's Terms of Service.
6. **SponsorBlock Lookups:**
   - When SponsorBlock is enabled, TubeGuide sends 4-character SHA-256 video ID prefixes to `sponsor.ajay.app` so full video IDs aren't exposed directly, though your IP address and lookup timing are still visible to SponsorBlock's servers.
7. **No Warranty:**
   - This software has not had a formal third-party security audit and is provided **"AS IS"**, without warranty of any kind, under the [MIT License](LICENSE).

## No Affiliation

TubeGuide is an independent open-source project and is not affiliated with, endorsed by, or sponsored by Google LLC, YouTube, Apple Inc., SponsorBlock, or Bitfocus.
