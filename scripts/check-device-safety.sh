#!/bin/bash
# Hard guardrail: fails if any script or workflow invokes destructive `devicectl` commands
# against a live iPhone app container.
#
# Incident (2026-12-18): `xcrun devicectl device copy to --remove-existing-content true`
# was used to truncate a single log file; despite Apple's `--help` claiming the flag only
# applies to directories, iOS CoreDevice wiped the ENTIRE `appDataContainer` (destroying
# hundreds of user RAW photos). Never allow `devicectl device copy to` or
# `--remove-existing-content` in repository automation.
set -euo pipefail
cd "$(dirname "$0")/.."

FORBIDDEN_REGEX='devicectl[[:space:]]+device[[:space:]]+(copy[[:space:]]+to|uninstall)|--remove-existing-content'

TARGETS=()
for f in scripts/*.sh scripts/*.py .github/workflows/*.yml .github/scripts/*; do
  [ -f "$f" ] || continue
  [ "$f" = "scripts/check-device-safety.sh" ] && continue
  TARGETS+=("$f")
done

FAILED=0
for f in "${TARGETS[@]}"; do
  # Strip pure comment lines (`# ...`) so warning comments are allowed while executable code is blocked.
  HITS=$(grep -nE "$FORBIDDEN_REGEX" "$f" | grep -vE '^[0-9]+:[[:space:]]*#' || true)
  if [ -n "$HITS" ]; then
    printf '\033[31mSAFETY CHECK FAILED:\033[0m forbidden destructive devicectl command in %s:\n%s\n' "$f" "$HITS" >&2
    FAILED=1
  fi
done

if [ "$FAILED" -ne 0 ]; then
  cat >&2 <<'EOF'

BLOCKED: Never use `devicectl device copy to`, `--remove-existing-content`, or
`devicectl device uninstall` in scripts/workflows. On iOS CoreDevice,
`--remove-existing-content` can wipe the ENTIRE app container (including user photos).
Device scripts must stay strictly read-only (`copy from`, `info files`) plus `install app`.
EOF
  exit 1
fi
