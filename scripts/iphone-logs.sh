#!/bin/bash
# The app's logs from a connected iPhone (USB or the same Wi-Fi, paired with this Mac).
#
#   scripts/iphone-logs.sh          # save diagnostics.log + new iOS crash reports to logs/iphone/
#   scripts/iphone-logs.sh live     # relaunch the app and stream its log here (Ctrl-C to stop)
#
# Works for builds installed by scripts/deploy-iphone.sh (development-signed; iOS doesn't let a
# Mac read a TestFlight or App Store app's files: use Preferences → Diagnostics → Share there).
# DEVICE=<udid> and BUNDLE_ID=… work as in deploy-iphone.sh. logs/ is gitignored: logs hold
# personal details (places, times), so never commit them.
set -euo pipefail
cd "$(dirname "$0")/.."
. scripts/iphone-common.sh

case "${1:-pull}" in
  pull)
    dest="logs/iphone/$(date +%Y-%m-%d_%H%M%S)"
    say "Saving logs to $dest"
    pull_logs "$dest"
    ;;
  live)
    if xcrun devicectl device process launch --help 2>&1 | grep -q -- '--console'; then
      say "Streaming $BUNDLE_ID (relaunched; Ctrl-C stops the stream and the app)"
      exec xcrun devicectl device process launch --device "$DEVICE" --terminate-existing --console \
        --environment-variables '{"PS_LOG_CONSOLE": "1"}' "$BUNDLE_ID"
    fi
    die "This Xcode's devicectl can't attach a console (needs Xcode 16+). Instead: open Console.app,
pick the iPhone in the sidebar, press Start, and search  subsystem:$BUNDLE_ID"
    ;;
  *)
    die "usage: $0 [pull|live]"
    ;;
esac
