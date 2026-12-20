#!/usr/bin/env bash
# Upload files to the rolling "artifacts" release, each with a <file>.sha256
# that lf.nvim checks downloads against (lua/lf/util.lua, M.download).
# Usage: publish.sh FILE...   (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

.github/scripts/ensure-release.sh
sums=()
for f in "$@"; do
  sha256sum "$f" | cut -d' ' -f1 > "$f.sha256"
  sums+=("$f.sha256")
done
# Files first, then their checksums: a download in between fails the check
# (and is retried by the user) instead of passing with a stale file.
gh release upload artifacts "$@" --repo "$GITHUB_REPOSITORY" --clobber
gh release upload artifacts "${sums[@]}" --repo "$GITHUB_REPOSITORY" --clobber
