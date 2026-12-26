#!/usr/bin/env bash
# Manage the headless Android 15 ARM64 emulator used for Snapseed automation.
# Usage:
#   scripts/snapseed-emu.sh start    # launch headless emulator in background and wait for boot
#   scripts/snapseed-emu.sh status   # check running emulator and Snapseed version
#   scripts/snapseed-emu.sh stop     # shut down emulator cleanly
set -euo pipefail

export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}"
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}"
export ANDROID_HOME="$ANDROID_SDK_ROOT"
export PATH="$JAVA_HOME/bin:/opt/homebrew/bin:$ANDROID_SDK_ROOT/cmdline-tools/latest/bin:$ANDROID_SDK_ROOT/platform-tools:$ANDROID_SDK_ROOT/emulator:$PATH"

AVD_NAME="${AVD_NAME:-snapseed_api35}"
LOG_FILE="${LOG_FILE:-snapseed-dataset/work/emulator.log}"

cmd="${1:-status}"
case "$cmd" in
  start)
    if adb devices 2>/dev/null | grep -q "emulator-"; then
      echo "Emulator already running:"
      adb devices -l
      exit 0
    fi
    mkdir -p "$(dirname "$LOG_FILE")"
    nohup emulator -avd "$AVD_NAME" -no-window -no-audio -no-boot-anim -gpu host -memory 4096 -cores 4 -no-snapshot-load >"$LOG_FILE" 2>&1 &
    echo "Started headless emulator ($AVD_NAME), waiting for boot..."
    adb wait-for-device
    for _ in $(seq 1 60); do
      if [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; then
        adb shell settings put global window_animation_scale 0
        adb shell settings put global transition_animation_scale 0
        adb shell settings put global animator_duration_scale 0
        adb shell settings put system screen_off_timeout 2147483647
        adb shell svc power stayon true
        adb shell wm dismiss-keyguard
        echo "Emulator booted and configured for headless automation."
        exit 0
      fi
      sleep 2
    done
    echo "Timed out waiting for emulator boot; see $LOG_FILE" >&2
    exit 1
    ;;
  status)
    adb devices -l
    if adb devices | grep -q "emulator-"; then
      adb shell dumpsys package com.niksoftware.snapseed 2>/dev/null | grep -E "versionName|versionCode|primaryCpuAbi" | head -n 4 || true
    fi
    ;;
  stop)
    adb emu kill 2>/dev/null || true
    ;;
  *)
    echo "Usage: $0 {start|status|stop}" >&2
    exit 2
    ;;
esac
