#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PROJECT_YML="$REPO_ROOT/project.yml"
XCODEPROJ="$REPO_ROOT/TubeGuide.xcodeproj"
SCHEME="TubeGuideTV"
BUNDLE_ID="com.astundzia.tubeguide.tv"

MODE=""
TARGET_SPEC=""
CONFIGURATION="Debug"
TEAM_ID="${DEVELOPMENT_TEAM:-}"
DERIVED_DATA_DIR="$REPO_ROOT/.build/tvos-derived"
SKIP_GENERATE=false
NO_LAUNCH=false
LIST_DEVICES=false

usage() {
  cat <<'EOF'
Usage: Scripts/Release/deploy_tvos.sh (--simulator [name|udid] | --device <udid|name> | --list-devices) [options]

Generates TubeGuide.xcodeproj via XcodeGen, builds TubeGuideTV (with the embedded
TubeGuideTVTopShelf extension), and installs/launches it on an Apple TV 4K simulator
or a wirelessly paired physical Apple TV 4K.

Modes (choose one):
  --simulator [name|udid]   Build for tvOS Simulator and deploy via xcrun simctl.
                            If omitted, selects the first available Apple TV 4K simulator.
  --device <udid|name>      Build for physical Apple TV (tvOS) and deploy wirelessly via xcrun devicectl.
  --list-devices            List paired Apple TV devices (devicectl) and available tvOS simulators.

Options:
  --configuration <cfg>     Xcode build configuration: Debug or Release (default: Debug)
  --team-id <TEAMID>        Apple Developer Team ID for automatic signing (or set DEVELOPMENT_TEAM)
  --derived-data <dir>      Xcode derived data path (default: .build/tvos-derived)
  --skip-generate           Skip running 'xcodegen generate' even if project.yml changed
  --no-launch               Build and install without launching the app
  -h, --help                Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --simulator)
      MODE="simulator"
      if [[ $# -ge 2 && "$2" != --* ]]; then
        TARGET_SPEC="$2"
        shift 2
      else
        shift
      fi
      ;;
    --simulator=*)
      MODE="simulator"
      TARGET_SPEC="${1#*=}"
      shift
      ;;
    --device)
      [[ $# -ge 2 ]] || { echo "Error: --device requires a UDID or device name." >&2; exit 1; }
      MODE="device"
      TARGET_SPEC="$2"
      shift 2
      ;;
    --device=*)
      MODE="device"
      TARGET_SPEC="${1#*=}"
      shift
      ;;
    --list-devices)
      LIST_DEVICES=true
      shift
      ;;
    --configuration)
      [[ $# -ge 2 ]] || { echo "Error: --configuration requires Debug or Release." >&2; exit 1; }
      CONFIGURATION="$2"
      shift 2
      ;;
    --configuration=*)
      CONFIGURATION="${1#*=}"
      shift
      ;;
    --team-id)
      [[ $# -ge 2 ]] || { echo "Error: --team-id requires a Team ID." >&2; exit 1; }
      TEAM_ID="$2"
      shift 2
      ;;
    --team-id=*)
      TEAM_ID="${1#*=}"
      shift
      ;;
    --derived-data)
      [[ $# -ge 2 ]] || { echo "Error: --derived-data requires a directory path." >&2; exit 1; }
      DERIVED_DATA_DIR="$2"
      shift 2
      ;;
    --derived-data=*)
      DERIVED_DATA_DIR="${1#*=}"
      shift
      ;;
    --skip-generate)
      SKIP_GENERATE=true
      shift
      ;;
    --no-launch)
      NO_LAUNCH=true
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

check_xcode() {
  if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "Error: xcodebuild is not available. Install full Xcode from the App Store." >&2
    exit 1
  fi

  local dev_dir
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ "$dev_dir" == "/Library/Developer/CommandLineTools" || -z "$dev_dir" ]]; then
    echo "Error: Active developer directory is '$dev_dir' instead of Xcode.app." >&2
    echo "Switch with: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer" >&2
    exit 1
  fi

  if ! xcodebuild -version >/dev/null 2>&1; then
    echo "Error: Xcode license or first-launch setup has not been completed." >&2
    echo "Run: sudo xcodebuild -license accept && xcodebuild -runFirstLaunch" >&2
    exit 1
  fi
}

list_targets() {
  echo "==> Paired Apple TV / physical devices (xcrun devicectl):"
  xcrun devicectl list devices 2>/dev/null || echo "  (devicectl unavailable)"
  echo ""
  echo "==> Available tvOS Simulators (xcrun simctl):"
  xcrun simctl list devices available tvOS 2>/dev/null || echo "  (no tvOS simulator runtime installed)"
}

if [[ "$LIST_DEVICES" == true ]]; then
  check_xcode
  list_targets
  exit 0
fi

if [[ -z "$MODE" ]]; then
  echo "Error: Specify either --simulator [name|udid] or --device <udid|name>." >&2
  usage >&2
  exit 1
fi

if [[ "$CONFIGURATION" != "Debug" && "$CONFIGURATION" != "Release" ]]; then
  echo "Error: --configuration must be 'Debug' or 'Release' (got '$CONFIGURATION')." >&2
  exit 1
fi

check_xcode

# Step 1: Generate TubeGuide.xcodeproj via XcodeGen when needed.
if [[ "$SKIP_GENERATE" == false ]]; then
  if [[ ! -f "$PROJECT_YML" ]]; then
    echo "Error: XcodeGen specification not found at '$PROJECT_YML'." >&2
    exit 1
  fi

  if [[ ! -d "$XCODEPROJ" || "$PROJECT_YML" -nt "$XCODEPROJ/project.pbxproj" ]]; then
    if ! command -v xcodegen >/dev/null 2>&1; then
      echo "Error: 'xcodegen' is required to generate $XCODEPROJ from project.yml." >&2
      echo "Install with: brew install xcodegen" >&2
      exit 1
    fi
    echo "==> Generating TubeGuide.xcodeproj from project.yml..."
    (
      cd "$REPO_ROOT"
      xcodegen generate --spec "$PROJECT_YML"
    )
  else
    echo "==> TubeGuide.xcodeproj is up to date."
  fi
elif [[ ! -d "$XCODEPROJ" ]]; then
  echo "Error: --skip-generate was set, but '$XCODEPROJ' does not exist." >&2
  exit 1
fi

resolve_simulator_udid() {
  local query="$1"
  python3 - "$query" <<'PY'
import json, subprocess, sys

query = sys.argv[1].strip()
raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
data = json.loads(raw)

candidates = []
for runtime, devices in data.get("devices", {}).items():
    if "tvOS" not in runtime:
        continue
    for dev in devices:
        if not dev.get("isAvailable", False):
            continue
        candidates.append((runtime, dev))

if not candidates:
    sys.exit(2)

if query:
    for _, dev in candidates:
        if dev.get("udid") == query or dev.get("name", "").lower() == query.lower():
            print(dev["udid"])
            sys.exit(0)
    for _, dev in candidates:
        if query.lower() in dev.get("name", "").lower():
            print(dev["udid"])
            sys.exit(0)
    sys.exit(3)

# Prefer booted Apple TV 4K, then any Apple TV 4K, then first available tvOS simulator.
for _, dev in candidates:
    if dev.get("state") == "Booted" and "4K" in dev.get("name", ""):
        print(dev["udid"])
        sys.exit(0)
for _, dev in candidates:
    if "4K" in dev.get("name", ""):
        print(dev["udid"])
        sys.exit(0)
print(candidates[0][1]["udid"])
PY
}

resolve_physical_device() {
  local query="$1"
  local tmp_json
  tmp_json="$(mktemp "${TMPDIR:-/tmp}/devicectl-XXXXXX.json")"
  trap 'rm -f "$tmp_json"' RETURN

  if ! xcrun devicectl list devices --json-output "$tmp_json" >/dev/null 2>&1; then
    echo "$query"
    return 0
  fi

  python3 - "$tmp_json" "$query" <<'PY'
import json, sys

path, query = sys.argv[1], sys.argv[2].strip()
with open(path, "r", encoding="utf-8") as f:
    payload = json.load(f)

devices = payload.get("result", {}).get("devices", [])
for dev in devices:
    hw = dev.get("hardwareProperties", {})
    props = dev.get("deviceProperties", {})
    udid = hw.get("udid") or dev.get("identifier") or ""
    identifier = dev.get("identifier") or udid
    name = props.get("name") or ""
    if query in (udid, identifier) or name.lower() == query.lower():
        print(f"{udid}\t{identifier}\t{name}")
        sys.exit(0)

# Substring match fallback
for dev in devices:
    hw = dev.get("hardwareProperties", {})
    props = dev.get("deviceProperties", {})
    udid = hw.get("udid") or dev.get("identifier") or ""
    identifier = dev.get("identifier") or udid
    name = props.get("name") or ""
    if query.lower() in name.lower():
        print(f"{udid}\t{identifier}\t{name}")
        sys.exit(0)

print(f"{query}\t{query}\t{query}")
PY
}

COMMON_BUILD_ARGS=(
  -project "$XCODEPROJ"
  -scheme "$SCHEME"
  -configuration "$CONFIGURATION"
  -derivedDataPath "$DERIVED_DATA_DIR"
)

if [[ -n "$TEAM_ID" ]]; then
  COMMON_BUILD_ARGS+=("DEVELOPMENT_TEAM=$TEAM_ID")
fi

if [[ "$MODE" == "simulator" ]]; then
  if ! SIM_UDID="$(resolve_simulator_udid "$TARGET_SPEC")"; then
    echo "Error: Could not find an available tvOS Simulator matching '${TARGET_SPEC:-Apple TV 4K}'." >&2
    echo "Install the tvOS Simulator runtime in Xcode -> Settings -> Components, or run --list-devices." >&2
    exit 1
  fi

  echo "==> Target tvOS Simulator UDID: $SIM_UDID"
  xcrun simctl boot "$SIM_UDID" >/dev/null 2>&1 || true

  echo "==> Building $SCHEME ($CONFIGURATION) for tvOS Simulator..."
  xcodebuild "${COMMON_BUILD_ARGS[@]}" \
    -sdk appletvsimulator \
    -destination "platform=tvOS Simulator,id=$SIM_UDID" \
    CODE_SIGNING_ALLOWED=NO \
    build

  APP_PATH="$DERIVED_DATA_DIR/Build/Products/${CONFIGURATION}-appletvsimulator/TubeGuide.app"
  if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Built tvOS app not found at '$APP_PATH'." >&2
    exit 1
  fi

  echo "==> Installing $APP_PATH onto tvOS Simulator ($SIM_UDID)..."
  xcrun simctl install "$SIM_UDID" "$APP_PATH"

  if [[ "$NO_LAUNCH" == false ]]; then
    echo "==> Launching $BUNDLE_ID on tvOS Simulator..."
    open -a Simulator >/dev/null 2>&1 || true
    xcrun simctl launch "$SIM_UDID" "$BUNDLE_ID"
  fi

  echo "==> tvOS Simulator deployment complete."
else
  RESOLVED_LINE="$(resolve_physical_device "$TARGET_SPEC")"
  IFS=$'\t' read -r DEVICE_UDID DEVICE_CTL_ID DEVICE_NAME <<< "$RESOLVED_LINE"
  DEVICE_UDID="${DEVICE_UDID:-$TARGET_SPEC}"
  DEVICE_CTL_ID="${DEVICE_CTL_ID:-$DEVICE_UDID}"

  echo "==> Target physical Apple TV: ${DEVICE_NAME:-$TARGET_SPEC} (UDID: $DEVICE_UDID)"
  echo "==> Building $SCHEME ($CONFIGURATION) for tvOS device..."
  xcodebuild "${COMMON_BUILD_ARGS[@]}" \
    -sdk appletvos \
    -destination "platform=tvOS,id=$DEVICE_UDID" \
    -allowProvisioningUpdates \
    build

  APP_PATH="$DERIVED_DATA_DIR/Build/Products/${CONFIGURATION}-appletvos/TubeGuide.app"
  if [[ ! -d "$APP_PATH" ]]; then
    echo "Error: Built tvOS app not found at '$APP_PATH'." >&2
    exit 1
  fi

  echo "==> Wirelessly installing $APP_PATH to Apple TV ($DEVICE_CTL_ID) via devicectl..."
  xcrun devicectl device install app --device "$DEVICE_CTL_ID" "$APP_PATH"

  if [[ "$NO_LAUNCH" == false ]]; then
    echo "==> Launching $BUNDLE_ID on Apple TV ($DEVICE_CTL_ID)..."
    xcrun devicectl device process launch --device "$DEVICE_CTL_ID" "$BUNDLE_ID"
  fi

  echo "==> Wireless Apple TV deployment complete."
fi
