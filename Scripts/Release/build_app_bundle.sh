#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

VERSION="1.0.0"
BUILD_NUMBER=""
OUTPUT_DIR="$REPO_ROOT/dist"
BINARY_OVERRIDE=""
ENTITLEMENTS_PATH="${ENTITLEMENTS_PATH:-}"
PROVISIONING_PROFILE_PATH="${APP_PROVISIONING_PROFILE:-${PROVISIONING_PROFILE_PATH:-}}"
OAUTH_CLIENT_ID=""
UNIVERSAL_BUILD=false
SKIP_BUILD=false

usage() {
  cat <<'EOF'
Usage: Scripts/Release/build_app_bundle.sh [options]

Builds TubeGuideMac and packages it into a macOS .app bundle (dist/TubeGuide.app).

Options:
  --version <semver>              App marketing version (default: 1.0.0; leading 'v' is stripped)
  --build-number <string>         CFBundleVersion override (defaults to numeric --version prefix)
  --output-dir <dir>              Output directory for TubeGuide.app (default: dist)
  --binary <path>                 Explicit path to a prebuilt TubeGuideMac binary
  --entitlements <path>           Entitlements plist path (used when DEVELOPER_ID_APPLICATION is set)
  --provisioning-profile <path>   Developer ID provisioning profile copied to Contents/embedded.provisionprofile
  --oauth-client-id <id>          Explicit Google Desktop OAuth Client ID to embed into Info.plist
  --universal                     Build a universal binary (--arch arm64 --arch x86_64)
  --skip-build                    Skip running 'swift build -c release --product TubeGuideMac'
  -h, --help                      Show this help message

Environment:
  DEVELOPER_ID_APPLICATION        Codesign identity (e.g. "Developer ID Application: Name (TEAMID)").
                                  When unset, falls back to ad-hoc signing ('codesign --force --sign -').
  ENTITLEMENTS_PATH               Optional default entitlements plist path for signed builds.
  APP_PROVISIONING_PROFILE        Optional Developer ID provisioning profile path (required for restricted
                                  entitlements such as CloudKit / com.apple.developer.*).
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || { echo "Error: --version requires a value" >&2; exit 1; }
      VERSION="$2"
      shift 2
      ;;
    --version=*)
      VERSION="${1#*=}"
      shift
      ;;
    --build-number)
      [[ $# -ge 2 ]] || { echo "Error: --build-number requires a value" >&2; exit 1; }
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --build-number=*)
      BUILD_NUMBER="${1#*=}"
      shift
      ;;
    --output-dir)
      [[ $# -ge 2 ]] || { echo "Error: --output-dir requires a value" >&2; exit 1; }
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --output-dir=*)
      OUTPUT_DIR="${1#*=}"
      shift
      ;;
    --binary)
      [[ $# -ge 2 ]] || { echo "Error: --binary requires a value" >&2; exit 1; }
      BINARY_OVERRIDE="$2"
      shift 2
      ;;
    --binary=*)
      BINARY_OVERRIDE="${1#*=}"
      shift
      ;;
    --entitlements)
      [[ $# -ge 2 ]] || { echo "Error: --entitlements requires a value" >&2; exit 1; }
      ENTITLEMENTS_PATH="$2"
      shift 2
      ;;
    --entitlements=*)
      ENTITLEMENTS_PATH="${1#*=}"
      shift
      ;;
    --provisioning-profile)
      [[ $# -ge 2 ]] || { echo "Error: --provisioning-profile requires a value" >&2; exit 1; }
      PROVISIONING_PROFILE_PATH="$2"
      shift 2
      ;;
    --provisioning-profile=*)
      PROVISIONING_PROFILE_PATH="${1#*=}"
      shift
      ;;
    --oauth-client-id)
      [[ $# -ge 2 ]] || { echo "Error: --oauth-client-id requires a value" >&2; exit 1; }
      OAUTH_CLIENT_ID="$2"
      shift 2
      ;;
    --oauth-client-id=*)
      OAUTH_CLIENT_ID="${1#*=}"
      shift
      ;;
    --universal)
      UNIVERSAL_BUILD=true
      shift
      ;;
    --skip-build)
      SKIP_BUILD=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

# Normalize optional leading 'v' (e.g. v1.0.0 -> 1.0.0)
VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9A-Za-z._+-]+$ ]]; then
  echo "Error: Invalid --version '$VERSION'. Expected semver characters only." >&2
  exit 1
fi

# Normalize CFBundleVersion to strict Apple dot-separated numeric components
# (strip any SemVer -prerelease or +build metadata suffixes).
if [[ -z "$BUILD_NUMBER" ]]; then
  BUILD_NUMBER="${VERSION%%[-+]*}"
else
  BUILD_NUMBER="${BUILD_NUMBER%%[-+]*}"
fi

if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "Error: Invalid CFBundleVersion '$BUILD_NUMBER' (derived from --build-number/--version)." >&2
  echo "CFBundleVersion must contain only dot-separated numeric components (e.g. 1.0.0 or 42)." >&2
  exit 1
fi

SWIFT_BUILD_ARGS=(-c release)
if [[ "$UNIVERSAL_BUILD" == true ]]; then
  SWIFT_BUILD_ARGS+=(--arch arm64 --arch x86_64)
fi

if [[ "$SKIP_BUILD" == false ]]; then
  if [[ "$UNIVERSAL_BUILD" == true ]]; then
    echo "==> Building TubeGuideMac (release, universal: arm64 + x86_64)..."
  else
    echo "==> Building TubeGuideMac (release)..."
  fi
  (
    cd "$REPO_ROOT"
    swift build "${SWIFT_BUILD_ARGS[@]}" --product TubeGuideMac
  )
else
  echo "==> Skipping swift build (--skip-build)"
fi

if [[ -n "$BINARY_OVERRIDE" ]]; then
  BINARY_PATH="$BINARY_OVERRIDE"
  BIN_DIR="$(dirname "$BINARY_PATH")"
else
  BIN_DIR="$(cd "$REPO_ROOT" && swift build "${SWIFT_BUILD_ARGS[@]}" --show-bin-path)"
  BINARY_PATH="$BIN_DIR/TubeGuideMac"
fi

if [[ ! -f "$BINARY_PATH" ]]; then
  echo "Error: Release binary not found at '$BINARY_PATH'." >&2
  echo "Run without --skip-build or pass --binary <path>." >&2
  exit 1
fi

if [[ "$UNIVERSAL_BUILD" == true ]] && command -v lipo >/dev/null 2>&1; then
  BINARY_ARCHS="$(lipo -archs "$BINARY_PATH" 2>/dev/null || true)"
  if [[ " $BINARY_ARCHS " == *" arm64 "* && " $BINARY_ARCHS " == *" x86_64 "* ]]; then
    echo "==> Verified universal binary architectures: $BINARY_ARCHS"
  else
    echo "Error: --universal was requested, but '$BINARY_PATH' does not contain both arm64 and x86_64 (found: '${BINARY_ARCHS:-unknown}')." >&2
    exit 1
  fi
fi

APP_BUNDLE="$OUTPUT_DIR/TubeGuide.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
INFO_PLIST="$CONTENTS_DIR/Info.plist"
APP_ICON_SOURCE="$REPO_ROOT/Resources/AppIcon.icns"

echo "==> Packaging $APP_BUNDLE (version $VERSION, build $BUILD_NUMBER)..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$BINARY_PATH" "$MACOS_DIR/TubeGuide"
chmod +x "$MACOS_DIR/TubeGuide"

# Copy any SwiftPM resource bundles emitted alongside the executable
shopt -s nullglob
for bundle in "$BIN_DIR"/*.bundle; do
  ditto --norsrc "$bundle" "$RESOURCES_DIR/$(basename "$bundle")"
done
shopt -u nullglob

# Copy macOS app icon into bundle Resources when present
HAS_APP_ICON=false
if [[ -f "$APP_ICON_SOURCE" ]]; then
  cp "$APP_ICON_SOURCE" "$RESOURCES_DIR/AppIcon.icns"
  HAS_APP_ICON=true
fi

printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

cat > "$INFO_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>TubeGuide</string>
    <key>CFBundleExecutable</key>
    <string>TubeGuide</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.astundzia.tubeguide</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>TubeGuide</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>CFBundleURLTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>com.astundzia.tubeguide</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>tubeguide</string>
            </array>
        </dict>
    </array>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.entertainment</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>TubeGuide captures only its own YouTube playback audio to apply real-time loudness normalization and on-device AI speech restoration.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>TubeGuide optionally accesses your iCloud Drive folder to sync your channels, themes, and watch history across Macs.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSRequiresAquaSystemAppearance</key>
    <false/>
</dict>
</plist>
EOF

if command -v plutil >/dev/null 2>&1; then
  if [[ "$HAS_APP_ICON" == false ]]; then
    plutil -remove CFBundleIconFile "$INFO_PLIST"
  fi
  if [[ -n "$OAUTH_CLIENT_ID" ]]; then
    echo "==> Embedding explicit --oauth-client-id into Info.plist (TubeGuideOAuthClientID)..."
    plutil -insert TubeGuideOAuthClientID -string "$OAUTH_CLIENT_ID" "$INFO_PLIST"
  fi
  plutil -lint "$INFO_PLIST" >/dev/null
elif [[ -n "$OAUTH_CLIENT_ID" ]]; then
  echo "Error: plutil is required to embed --oauth-client-id into Info.plist." >&2
  exit 1
fi

SIGN_ARGS=()
if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  SIGN_ARGS=(--force --options runtime --timestamp --sign "$DEVELOPER_ID_APPLICATION")
  REQUIRES_PROVISIONING_PROFILE=false
  RESTRICTED_KEYS=""

  if [[ -n "$ENTITLEMENTS_PATH" ]]; then
    if [[ ! -f "$ENTITLEMENTS_PATH" ]]; then
      echo "Error: Entitlements file not found at '$ENTITLEMENTS_PATH'." >&2
      exit 1
    fi
    if command -v plutil >/dev/null 2>&1; then
      plutil -lint "$ENTITLEMENTS_PATH" >/dev/null
    fi
    SIGN_ARGS+=(--entitlements "$ENTITLEMENTS_PATH")

    # Restricted com.apple.developer.* entitlements (such as CloudKit:
    # com.apple.developer.icloud-services / com.apple.developer.icloud-container-identifiers)
    # require a matching Developer ID provisioning profile at Contents/embedded.provisionprofile;
    # otherwise macOS AMFI sends SIGKILL at launch.
    RESTRICTED_KEYS="$(python3 - "$ENTITLEMENTS_PATH" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    plist = plistlib.load(f)
if isinstance(plist, dict):
    for key in sorted(k for k in plist.keys() if k.startswith("com.apple.developer.")):
        print(key)
PY
)"
    if [[ -n "$RESTRICTED_KEYS" ]]; then
      REQUIRES_PROVISIONING_PROFILE=true
    fi
  fi

  if [[ -n "$PROVISIONING_PROFILE_PATH" ]]; then
    if [[ ! -f "$PROVISIONING_PROFILE_PATH" ]]; then
      echo "Error: Provisioning profile not found at '$PROVISIONING_PROFILE_PATH'." >&2
      exit 1
    fi
    echo "==> Embedding provisioning profile into $CONTENTS_DIR/embedded.provisionprofile..."
    cp "$PROVISIONING_PROFILE_PATH" "$CONTENTS_DIR/embedded.provisionprofile"
    chmod 0644 "$CONTENTS_DIR/embedded.provisionprofile"
  elif [[ "$REQUIRES_PROVISIONING_PROFILE" == true ]]; then
    echo "Error: Entitlements plist '$ENTITLEMENTS_PATH' declares restricted macOS entitlements:" >&2
    printf '%s\n' "$RESTRICTED_KEYS" | sed 's/^/  - /' >&2
    echo "Signing with DEVELOPER_ID_APPLICATION without an embedded Developer ID provisioning profile" >&2
    echo "causes macOS AMFI to terminate TubeGuide with SIGKILL at launch." >&2
    echo "Pass --provisioning-profile <path> or set APP_PROVISIONING_PROFILE." >&2
    exit 1
  fi
elif [[ -n "$PROVISIONING_PROFILE_PATH" ]]; then
  echo "==> Note: Ignoring provisioning profile because DEVELOPER_ID_APPLICATION is not set."
fi

# Scrub Finder/provenance/quarantine extended attributes prior to codesigning
if command -v xattr >/dev/null 2>&1; then
  echo "==> Scrubbing extended attributes from $APP_BUNDLE..."
  xattr -cr "$APP_BUNDLE"
fi

if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  echo "==> Codesigning $APP_BUNDLE with Developer ID identity..."
  shopt -s nullglob
  for res_bundle in "$RESOURCES_DIR"/*.bundle; do
    if [[ -f "$res_bundle/Contents/Info.plist" || -f "$res_bundle/Info.plist" ]]; then
      codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$res_bundle"
    fi
  done
  shopt -u nullglob

  codesign "${SIGN_ARGS[@]}" "$APP_BUNDLE"
else
  echo "==> DEVELOPER_ID_APPLICATION not set; applying ad-hoc signature for local use..."
  shopt -s nullglob
  for res_bundle in "$RESOURCES_DIR"/*.bundle; do
    if [[ -f "$res_bundle/Contents/Info.plist" || -f "$res_bundle/Info.plist" ]]; then
      codesign --force --sign - "$res_bundle"
    fi
  done
  shopt -u nullglob

  codesign --force --sign - "$APP_BUNDLE"
fi

codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
echo "==> Successfully created $APP_BUNDLE"
