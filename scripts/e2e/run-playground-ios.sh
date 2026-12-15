#!/usr/bin/env bash
# Copyright (c) 2026 TikTok Pte. Ltd.
# Licensed under the Apache License Version 2.0 that can be found in the
# LICENSE file in the root directory of this source tree.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PLAYGROUND_DIR="$ROOT_DIR/packages/playground"
IOS_DIR="$PLAYGROUND_DIR/ios"
DERIVED_DATA="${IOS_DERIVED_DATA:-$IOS_DIR/build}"
SCHEME="${SPARKLING_IOS_SCHEME:-SparklingGoInHouse}"
APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/${SCHEME}.app"
APP_ID="com.sparkling.playground"
FLOW_DIR="${E2E_FLOW_DIR:-$ROOT_DIR/e2e/flows/playground}"
ARTIFACTS_DIR="${E2E_ARTIFACTS_DIR:-$ROOT_DIR/.e2e-artifacts/playground-ios}"
MAESTRO_BIN="${MAESTRO_BIN:-${HOME}/.maestro/bin/maestro}"
BUNDLE_GEMFILE="${BUNDLE_GEMFILE:-$ROOT_DIR/Gemfile}"

MODE="all"
for arg in "$@"; do
  case "$arg" in
    --build-only) MODE="build" ;;
    --test-only) MODE="test" ;;
    -h|--help)
      echo "Usage: $0 [--build-only | --test-only]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

export MAESTRO_CLI_NO_ANALYTICS=1
export MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true

mkdir -p "$ARTIFACTS_DIR"

run_step() {
  local label="$1"
  shift
  local log_file="$ARTIFACTS_DIR/${label}.log"
  echo "==> [e2e:ios] Step: $label"
  local status=0
  "$@" 2>&1 | tee "$log_file" || status=${PIPESTATUS[0]}
  if [[ "$status" -ne 0 ]]; then
    local tail_msg
    tail_msg="$(tail -n 20 "$log_file" | tr -s '[:space:]' ' ' | cut -c1-900)"
    echo "::error::[e2e:ios] Step '$label' failed (exit $status): $tail_msg"
    exit "$status"
  fi
}

pick_simulator_udid() {
  python3 - "${SPARKLING_IOS_SIMULATOR:-}" <<'PY'
import json
import re
import subprocess
import sys

preferred = sys.argv[1].strip() if len(sys.argv) > 1 else ""
raw = subprocess.check_output(
    ["xcrun", "simctl", "list", "devices", "available", "--json"],
    text=True,
)
data = json.loads(raw)

def runtime_version(runtime_key):
    m = re.search(r"iOS-(\d+)(?:-(\d+))?", runtime_key)
    if not m:
        return (0, 0)
    return (int(m.group(1)), int(m.group(2) or 0))

candidates = []
for runtime, devices in data.get("devices", {}).items():
    if "ios" not in runtime.lower():
        continue
    ver = runtime_version(runtime)
    for dev in devices:
        if not dev.get("isAvailable"):
            continue
        name = dev.get("name", "")
        udid = dev.get("udid", "")
        state = (dev.get("state") or "").lower()
        if preferred and (preferred == udid or preferred == name):
            print(udid)
            sys.exit(0)
        if "iphone" in name.lower():
            candidates.append((state == "booted", ver, name, udid))

if not candidates:
    sys.stderr.write("No available iPhone simulator found.\n")
    sys.exit(1)

preferred_order = [
    "iPhone 17 Pro",
    "iPhone 17",
    "iPhone 16 Pro",
    "iPhone 16",
    "iPhone 15 Pro",
    "iPhone 15",
    "iPhone 14 Pro",
    "iPhone 14",
]

def rank(item):
    is_booted, ver, name, _ = item
    pref_idx = len(preferred_order)
    for idx, label in enumerate(preferred_order):
        if label in name:
            pref_idx = idx
            break
    return (1 if is_booted else 0, ver[0], ver[1], -pref_idx, name)

candidates.sort(key=rank, reverse=True)
print(candidates[0][3])
PY
}

resolve_maestro() {
  if [[ -x "$MAESTRO_BIN" ]]; then
    echo "$MAESTRO_BIN"
    return 0
  fi
  if command -v maestro >/dev/null 2>&1; then
    command -v maestro
    return 0
  fi
  echo "::error::Maestro CLI not found (checked $MAESTRO_BIN and PATH)" >&2
  return 1
}

build_ios() {
  local sim_udid="$1"
  cd "$ROOT_DIR"
  run_step "build-cli" pnpm --filter sparkling-app-cli build
  run_step "build-playground" pnpm --filter sparkling-playground build

  cd "$PLAYGROUND_DIR"
  run_step "autolink-ios" pnpm exec sparkling-app-cli autolink --platform ios
  run_step "bundle-copy-ios" pnpm exec sparkling-app-cli build --copy

  if [[ ! -f "$IOS_DIR/LynxResources/main.lynx.bundle" ]]; then
    echo "::error::Missing bundled Lynx asset at $IOS_DIR/LynxResources/main.lynx.bundle"
    exit 1
  fi

  cd "$IOS_DIR"
  if [[ -f "$BUNDLE_GEMFILE" ]] && command -v bundle >/dev/null 2>&1; then
    BUNDLE_GEMFILE="$BUNDLE_GEMFILE" bundle check || run_step "bundle-install" env BUNDLE_GEMFILE="$BUNDLE_GEMFILE" bundle install
    run_step "pod-install" env BUNDLE_GEMFILE="$BUNDLE_GEMFILE" bundle exec pod install
  else
    run_step "pod-install" pod install
  fi

  run_step "xcodebuild" xcodebuild \
    -workspace "$IOS_DIR/SparklingGo.xcworkspace" \
    -scheme "$SCHEME" \
    -configuration Debug \
    -sdk iphonesimulator \
    -derivedDataPath "$DERIVED_DATA" \
    -destination "id=$sim_udid" \
    CODE_SIGN_IDENTITY= \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_ENTITLEMENTS= \
    build

  if [[ ! -d "$APP_PATH" ]]; then
    echo "::error::Built .app not found at $APP_PATH"
    exit 1
  fi
  echo "==> [e2e:ios] Built app: $APP_PATH"
}

test_ios() {
  local sim_udid="$1"
  mkdir -p "$ARTIFACTS_DIR"
  local maestro_cmd
  maestro_cmd="$(resolve_maestro)"

  if [[ ! -d "$APP_PATH" ]]; then
    echo "::error::Built .app not found at $APP_PATH. Run with --build-only first."
    exit 1
  fi

  echo "==> [e2e:ios] Using simulator UDID: $sim_udid"
  echo "==> [e2e:ios] Using Maestro: $("$maestro_cmd" --version 2>/dev/null || echo "$maestro_cmd")"

  local marker_file
  marker_file="$(mktemp)"
  trap 'rm -f "$marker_file"' RETURN

  echo "==> [e2e:ios] Booting simulator $sim_udid"
  if ! xcrun simctl list devices booted | grep -q "$sim_udid"; then
    xcrun simctl boot "$sim_udid"
  fi
  xcrun simctl bootstatus "$sim_udid"

  echo "==> [e2e:ios] Installing $APP_PATH"
  xcrun simctl install "$sim_udid" "$APP_PATH"

  echo "==> [e2e:ios] Smoke-launching $APP_ID"
  xcrun simctl terminate "$sim_udid" "$APP_ID" 2>/dev/null || true
  xcrun simctl launch "$sim_udid" "$APP_ID"
  sleep 5

  xcrun simctl io "$sim_udid" screenshot "$ARTIFACTS_DIR/initial-launch.png" || true
  "$maestro_cmd" --no-ansi --platform ios --device "$sim_udid" hierarchy \
    > "$ARTIFACTS_DIR/initial-maestro-hierarchy.json" 2>&1 || true

  echo "==> [e2e:ios] Running Maestro flows from $FLOW_DIR"
  local test_status=0
  "$maestro_cmd" --no-ansi --platform ios --device "$sim_udid" test \
    -e "APP_ID=$APP_ID" \
    --format junit \
    --output "$ARTIFACTS_DIR/report.xml" \
    --test-output-dir "$ARTIFACTS_DIR/maestro-output" \
    --debug-output "$ARTIFACTS_DIR/maestro-debug" \
    "$FLOW_DIR" 2>&1 | tee "$ARTIFACTS_DIR/maestro-stdout.txt" || test_status=${PIPESTATUS[0]}

  echo "==> [e2e:ios] Collecting post-test artifacts into $ARTIFACTS_DIR"
  xcrun simctl io "$sim_udid" screenshot "$ARTIFACTS_DIR/final-screen.png" || true
  xcrun simctl spawn "$sim_udid" log show --last 10m --style compact \
    --predicate 'process == "SparklingGoInHouse" OR process == "SparklingGo"' \
    > "$ARTIFACTS_DIR/ios-app-log.txt" 2>&1 || true

  local crash_dir="$HOME/Library/Logs/DiagnosticReports"
  if [[ -d "$crash_dir" ]]; then
    local crashes
    crashes="$(find "$crash_dir" -maxdepth 2 -newer "$marker_file" \( -name 'SparklingGo*.ips' -o -name 'SparklingGo*.crash' \) 2>/dev/null || true)"
    if [[ -n "$crashes" ]]; then
      echo "::error::Detected iOS crash report(s) during E2E run:"
      echo "$crashes"
      mkdir -p "$ARTIFACTS_DIR/crash-reports"
      while IFS= read -r report; do
        [[ -n "$report" ]] && cp "$report" "$ARTIFACTS_DIR/crash-reports/" || true
      done <<< "$crashes"
      if [[ "$test_status" -eq 0 ]]; then
        test_status=1
      fi
    fi
  fi

  if [[ "$test_status" -ne 0 ]]; then
    python3 - "$ARTIFACTS_DIR" <<'PY' || true
import os
import re
import sys

artifacts_dir = sys.argv[1]
hpath = os.path.join(artifacts_dir, "initial-maestro-hierarchy.json")
if os.path.isfile(hpath):
    raw = open(hpath, "r", encoding="utf-8", errors="replace").read().strip()
    try:
        import json
        data = json.loads(raw)
        texts = []
        def walk(n):
            attrs = n.get("attributes") or {}
            t = (attrs.get("text") or "").strip()
            a = (attrs.get("accessibilityText") or "").strip()
            if t or a:
                texts.append(t if t == a or not a else (a if not t else f"{t}|{a}"))
            for c in n.get("children") or []:
                walk(c)
        walk(data)
        print(f"::warning::iOS maestro hierarchy texts ({len(texts)}): " + " ; ".join(texts[:40])[:900])
    except Exception:
        print(f"::warning::iOS initial-maestro-hierarchy ({len(raw)}B): " + re.sub(r"\s+", " ", raw)[:900])

lpath = os.path.join(artifacts_dir, "ios-app-log.txt")
if os.path.isfile(lpath):
    hits = []
    pat = re.compile(r"Lynx|Sparkling|Hybrid|Template|lynx\.bundle|error|exception|fail", re.I)
    for line in open(lpath, "r", encoding="utf-8", errors="replace"):
        if pat.search(line):
            hits.append(line.strip())
    if hits:
        print(f"::warning::iOS app log highlights ({len(hits)} hits, last 12): " + " || ".join(hits[-12:])[:950])
PY
    if [[ -f "$ARTIFACTS_DIR/maestro-stdout.txt" ]]; then
      local summary
      summary="$(tail -n 25 "$ARTIFACTS_DIR/maestro-stdout.txt" | tr -s '[:space:]' ' ' | cut -c1-800)"
      echo "::error::iOS Maestro output tail: $summary"
    fi
    echo "::error::iOS Playground E2E failed (exit $test_status). Artifacts: $ARTIFACTS_DIR"
    exit "$test_status"
  fi

  echo "==> [e2e:ios] iOS Playground E2E passed!"
}

SIM_UDID="$(pick_simulator_udid)"
echo "==> [e2e:ios] Selected simulator: $SIM_UDID"

case "$MODE" in
  build) build_ios "$SIM_UDID" ;;
  test) test_ios "$SIM_UDID" ;;
  all)
    build_ios "$SIM_UDID"
    test_ios "$SIM_UDID"
    ;;
esac
