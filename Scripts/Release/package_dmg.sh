#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

VERSION="1.0.0"
OUTPUT_DIR="$REPO_ROOT/dist"
APP_BUNDLE=""
TEMPLATE_PATH="$SCRIPT_DIR/tubeguide.rb.template"
SKIP_NOTARIZE=false

usage() {
  cat <<'EOF'
Usage: Scripts/Release/package_dmg.sh --version <semver> [options]

Packages dist/TubeGuide.app into a compressed UDZO DMG with an /Applications
symlink, optionally notarizes and staples both TubeGuide.app (before DMG
creation) and the signed .dmg, writes a SHA-256 checksum file, and renders the
Homebrew Cask formula dist/tubeguide.rb.

Options:
  --version <semver>    Release version (default: 1.0.0; leading 'v' is stripped)
  --app <path>          Path to TubeGuide.app (default: <output-dir>/TubeGuide.app)
  --output-dir <dir>    Output directory (default: dist)
  --template <path>     Homebrew Cask template path (default: Scripts/Release/tubeguide.rb.template)
  --skip-notarize       Skip Apple notarization even if credentials are present
  -h, --help            Show this help message

Environment (optional signing & notarization):
  DEVELOPER_ID_APPLICATION     Signs the generated .dmg and gates Apple notarization.
                               Notarization is never run unless DEVELOPER_ID_APPLICATION is set.
  NOTARYTOOL_KEYCHAIN_PROFILE  Keychain profile name for 'xcrun notarytool' (recommended).
  NOTARYTOOL_KEYCHAIN_PATH     Optional keychain file path passed to '--keychain'.
  NOTARYTOOL_API_KEY_PATH      Optional App Store Connect API .p8 key file path
                               (used with NOTARYTOOL_API_KEY_ID and optional NOTARYTOOL_API_ISSUER).
  NOTARYTOOL_API_KEY_ID        App Store Connect API Key ID.
  NOTARYTOOL_API_ISSUER        App Store Connect API Issuer UUID (for team keys).
  APPLE_ID                     Apple ID email for notarization (used with APPLE_TEAM_ID &
                               APPLE_APP_PASSWORD via an ephemeral keychain profile).
  APPLE_TEAM_ID                Apple Developer Team ID.
  APPLE_APP_PASSWORD           App-specific password for notarization (never passed in argv).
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
    --app)
      [[ $# -ge 2 ]] || { echo "Error: --app requires a value" >&2; exit 1; }
      APP_BUNDLE="$2"
      shift 2
      ;;
    --app=*)
      APP_BUNDLE="${1#*=}"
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
    --template)
      [[ $# -ge 2 ]] || { echo "Error: --template requires a value" >&2; exit 1; }
      TEMPLATE_PATH="$2"
      shift 2
      ;;
    --template=*)
      TEMPLATE_PATH="${1#*=}"
      shift
      ;;
    --skip-notarize)
      SKIP_NOTARIZE=true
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

VERSION="${VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9A-Za-z._+-]+$ ]]; then
  echo "Error: Invalid --version '$VERSION'. Expected semver characters only." >&2
  exit 1
fi

if [[ -z "$APP_BUNDLE" ]]; then
  APP_BUNDLE="$OUTPUT_DIR/TubeGuide.app"
fi

if [[ ! -d "$APP_BUNDLE" ]]; then
  echo "Error: App bundle not found at '$APP_BUNDLE'." >&2
  echo "Run Scripts/Release/build_app_bundle.sh first or pass --app <path>." >&2
  exit 1
fi

if [[ ! -f "$TEMPLATE_PATH" ]]; then
  echo "Error: Homebrew Cask template not found at '$TEMPLATE_PATH'." >&2
  exit 1
fi

mkdir -p "$OUTPUT_DIR"

DMG_FILENAME="TubeGuide-${VERSION}.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_FILENAME"
SHA256_FILENAME="${DMG_FILENAME}.sha256"
SHA256_PATH="$OUTPUT_DIR/$SHA256_FILENAME"
CASK_PATH="$OUTPUT_DIR/tubeguide.rb"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/tubeguide-dmg.XXXXXX")"
STAGING_DIR="$WORK_DIR/staging"
MOUNT_DIR="$WORK_DIR/mnt"
RW_DMG_PATH="$WORK_DIR/TubeGuide-rw.dmg"
APP_NOTARY_ZIP="$WORK_DIR/TubeGuide-${VERSION}.app.zip"
EPHEMERAL_KEYCHAIN_PATH=""
ATTACHED_DEVICE=""
MOUNTED=false
CLEANUP_DONE=false

cleanup() {
  if [[ "$CLEANUP_DONE" == true ]]; then
    return 0
  fi
  CLEANUP_DONE=true
  set +e
  if [[ "$MOUNTED" == true ]]; then
    local detach_target="${ATTACHED_DEVICE:-$MOUNT_DIR}"
    sync >/dev/null 2>&1 || true
    hdiutil detach "$detach_target" -quiet >/dev/null 2>&1 \
      || hdiutil detach "$detach_target" -force -quiet >/dev/null 2>&1 \
      || hdiutil detach "$MOUNT_DIR" -force -quiet >/dev/null 2>&1 \
      || true
    MOUNTED=false
    ATTACHED_DEVICE=""
  fi
  if [[ -n "$EPHEMERAL_KEYCHAIN_PATH" && -f "$EPHEMERAL_KEYCHAIN_PATH" ]]; then
    security delete-keychain "$EPHEMERAL_KEYCHAIN_PATH" >/dev/null 2>&1 || true
    EPHEMERAL_KEYCHAIN_PATH=""
  fi
  if [[ -n "${WORK_DIR:-}" && -d "$WORK_DIR" ]]; then
    rm -rf "$WORK_DIR"
  fi
}

# Explicit INT/TERM traps are required on macOS Bash 3.2 so mounted RW images
# and temporary directories/keychains are always cleaned up on Ctrl-C or SIGTERM.
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

create_ephemeral_notary_profile() {
  local profile_name="$1"
  local kc_password=""
  EPHEMERAL_KEYCHAIN_PATH="$WORK_DIR/notary.keychain-db"
  kc_password="$(openssl rand -hex 24)"

  # Pass the random ephemeral keychain password via stdin to keep it off argv
  security -i >/dev/null <<EOF
create-keychain -p "${kc_password}" "${EPHEMERAL_KEYCHAIN_PATH}"
set-keychain-settings -lut 3600 "${EPHEMERAL_KEYCHAIN_PATH}"
unlock-keychain -p "${kc_password}" "${EPHEMERAL_KEYCHAIN_PATH}"
EOF

  # Store APPLE_APP_PASSWORD via a private PTY so it never appears in process argv
  APPLE_APP_PASSWORD="$APPLE_APP_PASSWORD" python3 - \
    "$EPHEMERAL_KEYCHAIN_PATH" \
    "$profile_name" \
    "$APPLE_ID" \
    "$APPLE_TEAM_ID" <<'PY'
import os
import pty
import select
import signal
import sys
import time

keychain_path = sys.argv[1]
profile_name = sys.argv[2]
apple_id = sys.argv[3]
team_id = sys.argv[4]
app_password = os.environ.get("APPLE_APP_PASSWORD", "")

if not app_password:
    sys.stderr.write("Error: APPLE_APP_PASSWORD environment variable is empty.\n")
    sys.exit(1)

pid, master_fd = pty.fork()
if pid == 0:
    os.execvp("xcrun", [
        "xcrun", "notarytool", "store-credentials", profile_name,
        "--apple-id", apple_id,
        "--team-id", team_id,
        "--keychain", keychain_path,
        "--no-validate",
    ])

buf = bytearray()
sent = False
deadline = time.monotonic() + 30.0
timed_out = False
status = 0

try:
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            break
        rlist, _, _ = select.select([master_fd], [], [], min(0.25, remaining))
        if rlist:
            try:
                chunk = os.read(master_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf.extend(chunk)
            if not sent and b"password" in bytes(buf).lower():
                os.write(master_fd, (app_password + "\n").encode("utf-8"))
                sent = True
        else:
            wpid, status = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                pid = 0
                break
finally:
    if timed_out and pid > 0:
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
    if pid > 0:
        _, status = os.waitpid(pid, 0)
    os.close(master_fd)

rc = os.waitstatus_to_exitcode(status)
if timed_out or rc != 0:
    safe_output = bytes(buf).decode("utf-8", "replace").replace(app_password, "***")
    sys.stderr.write(
        f"Error: Failed to store ephemeral notarytool credentials (rc={rc}, timeout={timed_out}).\n"
    )
    if safe_output.strip():
        sys.stderr.write(safe_output + "\n")
    sys.exit(1)
PY
}

notarize_artifact() {
  local artifact_path="$1"
  local label="$2"
  local submit_json="$WORK_DIR/notary-submit-${label}.json"

  echo "==> Submitting ${label} (${artifact_path}) for Apple notarization..."
  local submit_rc=0
  xcrun notarytool submit "$artifact_path" \
    "${NOTARY_AUTH_ARGS[@]}" \
    --output-format json \
    --wait > "$submit_json" || submit_rc=$?

  if [[ ! -s "$submit_json" ]]; then
    echo "Error: xcrun notarytool submit produced no JSON output for ${label} (exit code ${submit_rc})." >&2
    exit 1
  fi

  local submission_id=""
  local submission_status=""
  submission_id="$(python3 - "$submit_json" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        print(data.get("id") or "")
except Exception:
    pass
PY
)"
  submission_status="$(python3 - "$submit_json" <<'PY'
import json, sys
try:
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        data = json.load(f)
    if isinstance(data, dict):
        print(data.get("status") or "")
except Exception:
    pass
PY
)"

  echo "==> Notarization result for ${label}: status='${submission_status:-unknown}' id='${submission_id:-unknown}'"

  if [[ "$submit_rc" -ne 0 || "$submission_status" != "Accepted" ]]; then
    echo "Error: Apple notarization did not accept ${label} (exit=${submit_rc}, status='${submission_status:-unknown}')." >&2
    echo "--- notarytool submit output (${label}) ---" >&2
    cat "$submit_json" >&2
    echo "" >&2
    if [[ -n "$submission_id" ]]; then
      echo "--- xcrun notarytool log ${submission_id} ---" >&2
      xcrun notarytool log "$submission_id" "${NOTARY_AUTH_ARGS[@]}" >&2 || true
    fi
    exit 1
  fi
}

# Report bundled executable architectures (warn if single-architecture)
APP_EXECUTABLE="$APP_BUNDLE/Contents/MacOS/TubeGuide"
if [[ -f "$APP_EXECUTABLE" ]] && command -v lipo >/dev/null 2>&1; then
  BUNDLE_ARCHS="$(lipo -archs "$APP_EXECUTABLE" 2>/dev/null || true)"
  if [[ -n "$BUNDLE_ARCHS" ]]; then
    echo "==> App bundle architectures: $BUNDLE_ARCHS"
    if [[ " $BUNDLE_ARCHS " != *" arm64 "* || " $BUNDLE_ARCHS " != *" x86_64 "* ]]; then
      echo "==> Note: TubeGuide.app is single-architecture ($BUNDLE_ARCHS); pass --universal to build_app_bundle.sh for Universal releases."
    fi
  fi
fi

# Gate notarization strictly on DEVELOPER_ID_APPLICATION being set
SHOULD_NOTARIZE=false
NOTARY_AUTH_ARGS=()
if [[ "$SKIP_NOTARIZE" == true ]]; then
  echo "==> Skipping Apple notarization (--skip-notarize)"
elif [[ -z "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  if [[ -n "${NOTARYTOOL_KEYCHAIN_PROFILE:-}" || -n "${NOTARYTOOL_API_KEY_PATH:-}" || -n "${APPLE_ID:-}" || -n "${APPLE_APP_PASSWORD:-}" ]]; then
    echo "==> DEVELOPER_ID_APPLICATION is not set; skipping Apple notarization (will not submit ad-hoc-signed app or unsigned DMG)."
  else
    echo "==> DEVELOPER_ID_APPLICATION not set; packaging unsigned DMG without notarization."
  fi
else
  echo "==> Verifying Developer ID code signature on $APP_BUNDLE..."
  codesign --verify --deep --strict "$APP_BUNDLE"
  APP_SIGN_INFO="$(codesign -dvv "$APP_BUNDLE" 2>&1 || true)"
  if printf '%s\n' "$APP_SIGN_INFO" | grep -q 'Signature=adhoc'; then
    echo "Error: '$APP_BUNDLE' is ad-hoc signed, but DEVELOPER_ID_APPLICATION is set." >&2
    echo "Rebuild TubeGuide.app with DEVELOPER_ID_APPLICATION set before signing/notarizing a DMG." >&2
    exit 1
  fi

  if [[ -n "${NOTARYTOOL_KEYCHAIN_PROFILE:-}" ]]; then
    NOTARY_AUTH_ARGS=(--keychain-profile "$NOTARYTOOL_KEYCHAIN_PROFILE")
    if [[ -n "${NOTARYTOOL_KEYCHAIN_PATH:-}" ]]; then
      NOTARY_AUTH_ARGS+=(--keychain "$NOTARYTOOL_KEYCHAIN_PATH")
    fi
    SHOULD_NOTARIZE=true
    echo "==> Notarization enabled via keychain profile '$NOTARYTOOL_KEYCHAIN_PROFILE'."
  elif [[ -n "${NOTARYTOOL_API_KEY_PATH:-}" && -n "${NOTARYTOOL_API_KEY_ID:-}" ]]; then
    if [[ ! -f "$NOTARYTOOL_API_KEY_PATH" ]]; then
      echo "Error: NOTARYTOOL_API_KEY_PATH not found at '$NOTARYTOOL_API_KEY_PATH'." >&2
      exit 1
    fi
    NOTARY_AUTH_ARGS=(--key "$NOTARYTOOL_API_KEY_PATH" --key-id "$NOTARYTOOL_API_KEY_ID")
    if [[ -n "${NOTARYTOOL_API_ISSUER:-}" ]]; then
      NOTARY_AUTH_ARGS+=(--issuer "$NOTARYTOOL_API_ISSUER")
    fi
    SHOULD_NOTARIZE=true
    echo "==> Notarization enabled via App Store Connect API key."
  elif [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    EPHEMERAL_PROFILE="tubeguide-ephemeral-notary"
    echo "==> Creating ephemeral notarytool keychain profile for Apple ID credentials..."
    create_ephemeral_notary_profile "$EPHEMERAL_PROFILE"
    NOTARY_AUTH_ARGS=(--keychain-profile "$EPHEMERAL_PROFILE" --keychain "$EPHEMERAL_KEYCHAIN_PATH")
    SHOULD_NOTARIZE=true
  else
    echo "==> Notarization credentials not configured; signing DMG without notarization."
  fi
fi

mkdir -p "$STAGING_DIR"

echo "==> Staging TubeGuide.app..."
ditto --norsrc "$APP_BUNDLE" "$STAGING_DIR/TubeGuide.app"

if [[ "$SHOULD_NOTARIZE" == true ]]; then
  echo "==> Archiving TubeGuide.app for Apple notarization before DMG packaging..."
  rm -f "$APP_NOTARY_ZIP"
  ditto -c -k --keepParent "$STAGING_DIR/TubeGuide.app" "$APP_NOTARY_ZIP"
  notarize_artifact "$APP_NOTARY_ZIP" "app"
  rm -f "$APP_NOTARY_ZIP"

  echo "==> Stapling notarization ticket to staged TubeGuide.app..."
  xcrun stapler staple "$STAGING_DIR/TubeGuide.app"
  xcrun stapler validate "$STAGING_DIR/TubeGuide.app"

  if [[ -w "$APP_BUNDLE" ]]; then
    echo "==> Stapling notarization ticket to source $APP_BUNDLE..."
    xcrun stapler staple "$APP_BUNDLE" >/dev/null 2>&1 || true
  fi
fi

echo "==> Adding /Applications symlink to DMG staging directory..."
ln -s /Applications "$STAGING_DIR/Applications"

VOLUME_ICON_SOURCE=""
if [[ -f "$STAGING_DIR/TubeGuide.app/Contents/Resources/AppIcon.icns" ]]; then
  VOLUME_ICON_SOURCE="$STAGING_DIR/TubeGuide.app/Contents/Resources/AppIcon.icns"
elif [[ -f "$REPO_ROOT/Resources/AppIcon.icns" ]]; then
  VOLUME_ICON_SOURCE="$REPO_ROOT/Resources/AppIcon.icns"
fi

SETFILE_BIN=""
if command -v SetFile >/dev/null 2>&1; then
  SETFILE_BIN="$(command -v SetFile)"
elif command -v xcrun >/dev/null 2>&1 && xcrun --find SetFile >/dev/null 2>&1; then
  SETFILE_BIN="$(xcrun --find SetFile)"
fi

echo "==> Creating compressed UDZO disk image $DMG_PATH..."
rm -f "$DMG_PATH"
if [[ -n "$VOLUME_ICON_SOURCE" && -n "$SETFILE_BIN" ]]; then
  echo "==> Embedding custom DMG volume icon from $VOLUME_ICON_SOURCE..."
  cp "$VOLUME_ICON_SOURCE" "$STAGING_DIR/.VolumeIcon.icns"
  mkdir -p "$MOUNT_DIR"
  hdiutil create \
    -volname "TubeGuide ${VERSION}" \
    -srcfolder "$STAGING_DIR" \
    -fs HFS+ \
    -ov \
    -format UDRW \
    "$RW_DMG_PATH"

  ATTACH_OUTPUT="$(hdiutil attach \
    -nobrowse \
    -noautoopen \
    -readwrite \
    -mountpoint "$MOUNT_DIR" \
    "$RW_DMG_PATH")"
  MOUNTED=true
  ATTACHED_DEVICE="$(printf '%s\n' "$ATTACH_OUTPUT" | awk '/^\/dev\/disk[0-9]+/ {print $1; exit}')"
  if [[ -z "$ATTACHED_DEVICE" ]]; then
    ATTACHED_DEVICE="$MOUNT_DIR"
  fi

  "$SETFILE_BIN" -a C "$MOUNT_DIR"
  sync

  DETACHED=false
  for attempt in 1 2 3 4 5; do
    sync
    if hdiutil detach "$ATTACHED_DEVICE" >/dev/null 2>&1; then
      DETACHED=true
      break
    fi
    echo "==> Waiting for DMG volume ($ATTACHED_DEVICE) to detach (attempt ${attempt}/5)..."
    sleep 2
  done
  if [[ "$DETACHED" != true ]]; then
    sync
    hdiutil detach -force "$ATTACHED_DEVICE"
  fi
  MOUNTED=false
  ATTACHED_DEVICE=""
  sync

  hdiutil convert \
    "$RW_DMG_PATH" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -ov \
    -o "$DMG_PATH"
else
  hdiutil create \
    -volname "TubeGuide ${VERSION}" \
    -srcfolder "$STAGING_DIR" \
    -fs HFS+ \
    -ov \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$DMG_PATH"
fi

if [[ -n "${DEVELOPER_ID_APPLICATION:-}" ]]; then
  echo "==> Signing $DMG_PATH with Developer ID identity..."
  codesign --force --timestamp --sign "$DEVELOPER_ID_APPLICATION" "$DMG_PATH"
  codesign --verify --strict --verbose=2 "$DMG_PATH"
fi

if [[ "$SHOULD_NOTARIZE" == true ]]; then
  notarize_artifact "$DMG_PATH" "dmg"
  echo "==> Stapling notarization ticket to $DMG_PATH..."
  xcrun stapler staple "$DMG_PATH"
  xcrun stapler validate "$DMG_PATH"
fi

echo "==> Computing SHA-256 checksum..."
(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$DMG_FILENAME" > "$SHA256_FILENAME"
)
SHA256="$(awk '{print $1}' "$SHA256_PATH")"

echo "==> Rendering Homebrew Cask formula $CASK_PATH..."
sed \
  -e "s|{{VERSION}}|${VERSION}|g" \
  -e "s|{{SHA256}}|${SHA256}|g" \
  "$TEMPLATE_PATH" > "$CASK_PATH"

if grep -qE '\{\{(VERSION|SHA256)\}\}' "$CASK_PATH"; then
  echo "Error: Unsubstituted template placeholder remained in $CASK_PATH." >&2
  exit 1
fi

echo "==> Release packaging complete:"
echo "    DMG:    $DMG_PATH"
echo "    SHA256: $SHA256_PATH ($SHA256)"
echo "    Cask:   $CASK_PATH"
