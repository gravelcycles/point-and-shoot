#!/bin/bash
# Shared by deploy-iphone.sh and iphone-logs.sh: Xcode, the bundle ID and the connected iPhone.
# Source it from the repo root; it sets XCV, BUNDLE_ID and DEVICE (each can be passed in).
#
# SAFETY WARNING (2026-12-18): NEVER call `devicectl device copy to` or
# `--remove-existing-content` against a live iPhone! Despite Apple's `--help`, CoreDevice
# wipes the ENTIRE appDataContainer (all user photos + data). Device scripts must remain
# strictly read-only (`copy from`, `info files`) plus `install app`.

if [ -f "scripts/check-device-safety.sh" ]; then
  bash scripts/check-device-safety.sh
fi

say() { printf '\033[1m==> %s\033[0m\n' "$*"; }
die() { printf '\033[31merror:\033[0m %s\n' "$*" >&2; exit 1; }
warn() { printf '\033[33mnote:\033[0m %s\n' "$*" >&2; }

# Use Xcode even if xcode-select still points at the Command Line Tools (no sudo needed).
if ! xcodebuild -version >/dev/null 2>&1; then
  XCODE_APP=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort -V | tail -1 || true)
  [ -n "$XCODE_APP" ] || die "Xcode isn't installed. Get it from the Mac App Store, open it once, then re-run."
  export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
  xcodebuild -version >/dev/null 2>&1 || die "Xcode at $XCODE_APP isn't set up yet. Open it once (it installs components
and asks you to accept the license), then re-run."
fi
XCV=$(xcodebuild -version | head -1 | awk '{print $2}')
[ "${XCV%%.*}" -ge 16 ] || die "Xcode $XCV is too old; the project needs Xcode 16 or newer."
say "Xcode $XCV"

# Default: the project's own APP_BUNDLE_ID.
PROJECT_BUNDLE_ID=$(sed -n 's/.*APP_BUNDLE_ID = \([^;]*\);.*/\1/p' PointAndShoot.xcodeproj/project.pbxproj | head -1)
BUNDLE_ID="${BUNDLE_ID:-${PROJECT_BUNDLE_ID:-io.github.gravelcycles.pointandshoot}}"

# --- Device --------------------------------------------------------------------------------------
if [ -z "${DEVICE:-}" ]; then
  JSON=$(mktemp)
  xcrun devicectl list devices --json-output "$JSON" >/dev/null 2>&1 || true
  DEVICE=$(python3 - "$JSON" <<'PY'
import json, sys
try:
    devs = json.load(open(sys.argv[1]))["result"]["devices"]
except Exception:
    devs = []
phones = [d for d in devs
          if d.get("hardwareProperties", {}).get("platform") == "iOS"
          and d.get("connectionProperties", {}).get("pairingState") == "paired"]
connected = [d for d in phones if d.get("connectionProperties", {}).get("tunnelState") in ("connected", "available")] or phones
for d in connected:
    print(d["hardwareProperties"]["udid"], d.get("deviceProperties", {}).get("name", "?"), sep="\t", file=sys.stderr)
print(connected[0]["hardwareProperties"]["udid"] if len(connected) == 1 else "")
PY
)
  rm -f "$JSON"
  [ -n "$DEVICE" ] || die "Couldn't pick exactly one paired iPhone (see list above, if any). Plug it in, unlock it,
tap Trust, enable Developer Mode, or pass DEVICE=<udid> (xcrun devicectl list devices)."
fi
say "Device $DEVICE"

# --- Logs ----------------------------------------------------------------------------------------
# pull_logs <dir>: the app's diagnostics.log (development builds only: iOS lets Xcode read their
# files) into <dir>, and iOS's own crash reports for the app (.ips, with Swift's error message)
# into logs/iphone/crashes/, each copied once. Never fatal: logs are a bonus.
pull_logs() {
  local dest="$1" json names name got=0
  mkdir -p "$dest" logs/iphone/crashes
  if xcrun devicectl device copy from --device "$DEVICE" --domain-type appDataContainer \
       --domain-identifier "$BUNDLE_ID" --source "Library/Application Support/diagnostics.log" \
       --destination "$dest/diagnostics.log" >/dev/null 2>&1; then
    echo "  diagnostics.log → $dest/diagnostics.log"
  else
    warn "couldn't copy the app's diagnostics.log (not installed yet?). On the iPhone: Preferences → Diagnostics → Share."
  fi
  json=$(mktemp)
  if xcrun devicectl device info files --device "$DEVICE" --domain-type systemCrashLogs \
       --json-output "$json" >/dev/null 2>&1; then
    names=$(python3 - "$json" <<'PY'
import json, re, sys
found = set()
def walk(v):
    if isinstance(v, dict): [walk(x) for x in v.values()]
    elif isinstance(v, list): [walk(x) for x in v]
    elif isinstance(v, str) and re.search(r"(^|/)PointAndShoot[^/]*\.ips$", v): found.add(v)
try: walk(json.load(open(sys.argv[1])))
except Exception: pass
print("\n".join(sorted(found)))
PY
)
    while IFS= read -r name; do
      [ -n "$name" ] || continue
      [ -e "logs/iphone/crashes/$(basename "$name")" ] && continue
      if xcrun devicectl device copy from --device "$DEVICE" --domain-type systemCrashLogs \
           --source "$name" --destination "logs/iphone/crashes/$(basename "$name")" >/dev/null 2>&1; then
        echo "  new crash report → logs/iphone/crashes/$(basename "$name")"; got=$((got + 1))
      fi
    done <<< "$names"
    [ "$got" -gt 0 ] || echo "  no new iOS crash reports for the app"
  else
    warn "couldn't list iOS's crash reports. Xcode → Window → Devices and Simulators → your iPhone →
Open Recent Logs, or on the iPhone: Settings → Privacy & Security → Analytics & Improvements →
Analytics Data → PointAndShoot-…"
  fi
  rm -f "$json"
  if [ -f "$dest/diagnostics.log" ]; then
    if [ -f "scripts/ml-metrics-report.py" ]; then
      python3 scripts/ml-metrics-report.py --logs-root logs/iphone --snapshot "$dest/diagnostics.log" || true
    fi
    local crashes
    crashes=$(grep -c '\[crash\]' "$dest/diagnostics.log" || true)
    echo "  $crashes [crash] lines in the log. Its end, from just before the last launch:"
    # From the last launch on (the previous run's crash, if any, comes just before it).
    awk '/— launch —/ { start = NR } { line[NR] = $0 } END { for (i = (start > 15 ? start - 15 : 1); i <= NR; i++) print "    " line[i] }' \
      "$dest/diagnostics.log" | tail -60
  fi
}
