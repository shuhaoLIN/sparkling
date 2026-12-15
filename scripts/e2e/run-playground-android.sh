#!/usr/bin/env bash
# Copyright (c) 2026 TikTok Pte. Ltd.
# Licensed under the Apache License Version 2.0 that can be found in the
# LICENSE file in the root directory of this source tree.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PLAYGROUND_DIR="$ROOT_DIR/packages/playground"
ANDROID_DIR="$PLAYGROUND_DIR/android"
APK_PATH="$ANDROID_DIR/app/build/outputs/apk/debug/app-debug.apk"
APP_ID="com.tiktok.sparkling.playground"
LAUNCH_ACTIVITY="com.tiktok.sparkling.playground.SplashActivity"
FLOW_DIR="${E2E_FLOW_DIR:-$ROOT_DIR/e2e/flows/playground}"
ARTIFACTS_DIR="${E2E_ARTIFACTS_DIR:-$ROOT_DIR/.e2e-artifacts/playground-android}"
ABI_FILTERS="${SPARKLING_ABI_FILTERS:-x86_64}"
MAESTRO_BIN="${MAESTRO_BIN:-${HOME}/.maestro/bin/maestro}"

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
  echo "==> [e2e:android] Step: $label"
  local status=0
  "$@" 2>&1 | tee "$log_file" || status=${PIPESTATUS[0]}
  if [[ "$status" -ne 0 ]]; then
    local tail_msg
    tail_msg="$(tail -n 20 "$log_file" | tr -s '[:space:]' ' ' | cut -c1-900)"
    echo "::error::[e2e:android] Step '$label' failed (exit $status): $tail_msg"
    exit "$status"
  fi
}

build_android() {
  cd "$ROOT_DIR"
  run_step "build-cli" pnpm --filter sparkling-app-cli build
  run_step "build-playground" pnpm --filter sparkling-playground build

  cd "$PLAYGROUND_DIR"
  run_step "autolink-android" pnpm exec sparkling-app-cli autolink --platform android
  run_step "bundle-copy-android" pnpm exec sparkling-app-cli build --copy

  if [[ ! -f "$ANDROID_DIR/app/src/main/assets/main.lynx.bundle" ]]; then
    echo "::error::Missing bundled Lynx asset at $ANDROID_DIR/app/src/main/assets/main.lynx.bundle"
    exit 1
  fi

  cd "$ANDROID_DIR"
  run_step "gradle-assemble-debug" env SPARKLING_USE_NATIVE_ASSETS=true ./gradlew assembleDebug \
    "-PsparklingAbiFilters=$ABI_FILTERS" \
    --no-daemon

  if [[ ! -f "$APK_PATH" ]]; then
    echo "::error::Built APK not found at $APK_PATH"
    exit 1
  fi
  echo "==> [e2e:android] Built APK: $APK_PATH"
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

resolve_android_device() {
  if [[ -n "${ANDROID_SERIAL:-}" ]]; then
    echo "$ANDROID_SERIAL"
    return 0
  fi
  local serial
  serial="$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
  if [[ -z "$serial" ]]; then
    echo "::error::No connected Android device or emulator found" >&2
    adb devices >&2 || true
    return 1
  fi
  echo "$serial"
}

test_android() {
  mkdir -p "$ARTIFACTS_DIR"
  local maestro_cmd
  maestro_cmd="$(resolve_maestro)"
  local device_serial
  device_serial="$(resolve_android_device)"

  echo "==> [e2e:android] Using device: $device_serial"
  echo "==> [e2e:android] Using Maestro: $("$maestro_cmd" --version 2>/dev/null || echo "$maestro_cmd")"

  if [[ ! -f "$APK_PATH" ]]; then
    echo "::error::APK not found at $APK_PATH. Run with --build-only first."
    exit 1
  fi

  adb -s "$device_serial" wait-for-device
  adb -s "$device_serial" shell settings put secure anr_show_background 0 >/dev/null 2>&1 || true
  adb -s "$device_serial" shell wm dismiss-keyguard >/dev/null 2>&1 || true
  adb -s "$device_serial" shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS >/dev/null 2>&1 || true
  adb -s "$device_serial" logcat -c || true

  echo "==> [e2e:android] Installing $APK_PATH"
  adb -s "$device_serial" install -r -t -g "$APK_PATH"
  adb -s "$device_serial" shell pm grant "$APP_ID" android.permission.READ_MEDIA_IMAGES >/dev/null 2>&1 || true
  adb -s "$device_serial" shell run-as "$APP_ID" rm -rf cache/ >/dev/null 2>&1 || true

  local fixture_port="${E2E_FIXTURE_PORT:-18923}"
  python3 "$ROOT_DIR/scripts/e2e/fixture-server.py" 0.0.0.0 "$fixture_port" \
    > "$ARTIFACTS_DIR/fixture-server.log" 2>&1 &
  local fixture_pid=$!
  trap 'kill "$fixture_pid" 2>/dev/null || true' RETURN
  sleep 1
  local download_test_url="${DOWNLOAD_TEST_URL:-http://10.0.2.2:${fixture_port}/sample.png}"
  echo "==> [e2e:android] Local fixture server running (PID=$fixture_pid, url=$download_test_url)"

  echo "==> [e2e:android] Smoke-launching $APP_ID/$LAUNCH_ACTIVITY"
  adb -s "$device_serial" shell am start -W -n "$APP_ID/$LAUNCH_ACTIVITY"
  sleep 5

  local pid
  pid="$(adb -s "$device_serial" shell pidof "$APP_ID" | tr -d '\r' || true)"
  if [[ -z "$pid" ]]; then
    echo "::error::App process $APP_ID is not running after launch"
    adb -s "$device_serial" exec-out screencap -p > "$ARTIFACTS_DIR/launch-failed.png" || true
    adb -s "$device_serial" logcat -d > "$ARTIFACTS_DIR/logcat.txt" || true
    exit 1
  fi
  echo "==> [e2e:android] App process running (PID=$pid)"

  adb -s "$device_serial" exec-out screencap -p > "$ARTIFACTS_DIR/initial-launch.png" || true
  adb -s "$device_serial" shell uiautomator dump /sdcard/window.xml >/dev/null 2>&1 || true
  adb -s "$device_serial" pull /sdcard/window.xml "$ARTIFACTS_DIR/initial-window.xml" >/dev/null 2>&1 || true
  "$maestro_cmd" --no-ansi --platform android --device "$device_serial" hierarchy \
    > "$ARTIFACTS_DIR/initial-maestro-hierarchy.json" 2>&1 || true

  echo "==> [e2e:android] Running Maestro flows from $FLOW_DIR"
  local test_status=0
  "$maestro_cmd" --no-ansi --platform android --device "$device_serial" test \
    -e "APP_ID=$APP_ID" \
    -e "DOWNLOAD_TEST_URL=$download_test_url" \
    --format junit \
    --output "$ARTIFACTS_DIR/report.xml" \
    --test-output-dir "$ARTIFACTS_DIR/maestro-output" \
    --debug-output "$ARTIFACTS_DIR/maestro-debug" \
    "$FLOW_DIR" 2>&1 | tee "$ARTIFACTS_DIR/maestro-stdout.txt" || test_status=${PIPESTATUS[0]}

  echo "==> [e2e:android] Collecting post-test artifacts into $ARTIFACTS_DIR"
  adb -s "$device_serial" exec-out screencap -p > "$ARTIFACTS_DIR/final-screen.png" || true
  adb -s "$device_serial" shell uiautomator dump /sdcard/window-final.xml >/dev/null 2>&1 || true
  adb -s "$device_serial" pull /sdcard/window-final.xml "$ARTIFACTS_DIR/final-window.xml" >/dev/null 2>&1 || true
  adb -s "$device_serial" logcat -d > "$ARTIFACTS_DIR/logcat.txt" || true

  if python3 - "$ARTIFACTS_DIR/logcat.txt" "$APP_ID" <<'PY'
import re
import sys

log_path, app_id = sys.argv[1], sys.argv[2]
with open(log_path, "r", encoding="utf-8", errors="replace") as f:
    lines = f.readlines()

hits = []
for idx, line in enumerate(lines):
    if re.search(r"FATAL EXCEPTION|Fatal signal|ANR in ", line):
        window = "".join(lines[max(0, idx - 2) : min(len(lines), idx + 12)])
        if app_id in window:
            hits.append((idx + 1, window))

if hits:
    print(f"::error::Detected {len(hits)} crash/ANR block(s) for {app_id} in logcat:")
    for line_no, block in hits[:5]:
        print(f"--- logcat line {line_no} ---")
        print(block.rstrip())
    sys.exit(1)
sys.exit(0)
PY
  then
    echo "==> [e2e:android] No crashes or ANRs detected for $APP_ID in logcat"
  else
    if [[ "$test_status" -eq 0 ]]; then
      test_status=1
    fi
  fi

  if [[ "$test_status" -ne 0 ]]; then
    python3 - "$ARTIFACTS_DIR" "$device_serial" <<'PY' || true
import json
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

artifacts_dir, serial = sys.argv[1], sys.argv[2]

try:
    focus = subprocess.check_output(
        ["adb", "-s", serial, "shell", "dumpsys", "window", "displays"],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    focus_lines = [l.strip() for l in focus.splitlines() if "mCurrentFocus" in l or "mFocusedApp" in l][:4]
    if focus_lines:
        print("::warning::Android focused window: " + " | ".join(focus_lines))
except Exception:
    pass

for fname in ("initial-window.xml", "final-window.xml"):
    fpath = os.path.join(artifacts_dir, fname)
    if not os.path.isfile(fpath):
        continue
    try:
        tree = ET.parse(fpath)
        items = []
        for elem in tree.iter("node"):
            txt = (elem.attrib.get("text") or "").strip()
            desc = (elem.attrib.get("content-desc") or "").strip()
            cls = (elem.attrib.get("class") or "").split(".")[-1]
            rid = (elem.attrib.get("resource-id") or "").split("/")[-1]
            if txt or desc:
                items.append(f"{cls}({rid}):text={txt!r},desc={desc!r}")
            elif cls in ("LynxView", "SimpleLynxKitView", "WebView", "TextView", "Button", "FrameLayout") and rid:
                items.append(f"{cls}({rid})")
        print(f"::warning::Android {fname} nodes ({len(items)}): " + " ; ".join(items[:25])[:900])
    except Exception as e:
        print(f"::warning::Failed parsing {fname}: {e}")

hpath = os.path.join(artifacts_dir, "initial-maestro-hierarchy.json")
if os.path.isfile(hpath):
    raw = open(hpath, "r", encoding="utf-8", errors="replace").read().strip()
    try:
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
        print(f"::warning::Android maestro hierarchy texts ({len(texts)}): " + " ; ".join(texts[:40])[:900])
    except Exception:
        print(f"::warning::Android initial-maestro-hierarchy ({len(raw)}B): " + re.sub(r"\s+", " ", raw)[:900])

lpath = os.path.join(artifacts_dir, "logcat.txt")
if os.path.isfile(lpath):
    hits = []
    pat = re.compile(r"Lynx|Sparkling|Hybrid|UnsatisfiedLink|dlopen|Template|lynx\.bundle|sparkling\.playground|AndroidRuntime|ERROR|Exception", re.I)
    for line in open(lpath, "r", encoding="utf-8", errors="replace"):
        if pat.search(line):
            hits.append(line.strip())
    if hits:
        print(f"::warning::Android logcat highlights ({len(hits)} hits, last 12): " + " || ".join(hits[-12:])[:950])
PY
    if [[ -f "$ARTIFACTS_DIR/maestro-stdout.txt" ]]; then
      local summary
      summary="$(tail -n 25 "$ARTIFACTS_DIR/maestro-stdout.txt" | tr -s '[:space:]' ' ' | cut -c1-800)"
      echo "::error::Android Maestro output tail: $summary"
    fi
    echo "::error::Android Playground E2E failed (exit $test_status). Artifacts: $ARTIFACTS_DIR"
    exit "$test_status"
  fi

  echo "==> [e2e:android] Android Playground E2E passed!"
}

case "$MODE" in
  build) build_android ;;
  test) test_android ;;
  all)
    build_android
    test_android
    ;;
esac
