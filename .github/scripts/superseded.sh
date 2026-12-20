#!/usr/bin/env bash
# Exit 0 (superseded) if main has moved on with changes to PATH... since the
# commit this run builds: that commit's own run publishes, and this older
# build must not overwrite it. Needs a checkout with full history.
# Usage: superseded.sh PATH...
set -euo pipefail

if [ "$(git rev-parse origin/main)" = "$GITHUB_SHA" ]; then
  exit 1
fi
if git diff --quiet "$GITHUB_SHA" origin/main -- "$@"; then
  exit 1 # main moved on, but not in these files: this build is current
fi
echo "main has newer changes to $*; the run for them publishes instead."
exit 0
