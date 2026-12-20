#!/usr/bin/env bash
# Publish a <file>.sha256 for release files that lack one (files published
# before checksums were introduced, e.g. older language-server jars).
# Usage: backfill-checksums.sh   (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

assets=$(gh release view artifacts --repo "$GITHUB_REPOSITORY" --json assets --jq '.assets[].name')
dir=$(mktemp -d)
for name in $assets; do
  case "$name" in *.sha256) continue ;; esac
  if ! grep -qxF "$name.sha256" <<<"$assets"; then
    echo "checksum for $name"
    gh release download artifacts --repo "$GITHUB_REPOSITORY" --pattern "$name" --dir "$dir"
    sha256sum "$dir/$name" | cut -d' ' -f1 > "$dir/$name.sha256"
    gh release upload artifacts "$dir/$name.sha256" --repo "$GITHUB_REPOSITORY" --clobber
    rm -f "$dir/$name"
  fi
done
