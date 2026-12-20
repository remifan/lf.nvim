#!/usr/bin/env bash
# Publish a <jar>.sha256 for language-server jars that lack one (published
# before checksums existed). Jars never change once published (one per LF
# version), so their checksums can't go stale; existing ones are not
# overwritten. Rolling files (parser, viewer) are published with theirs.
# Usage: backfill-checksums.sh   (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

if ! assets=$(gh release view artifacts --repo "$GITHUB_REPOSITORY" --json assets --jq '.assets[].name'); then
  echo "No artifacts release yet."
  exit 0
fi
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
while IFS= read -r name; do
  case "$name" in lsp-*-all.jar) ;; *) continue ;; esac
  if grep -qxF "$name.sha256" <<<"$assets"; then
    continue
  fi
  echo "checksum for $name"
  gh release download artifacts --repo "$GITHUB_REPOSITORY" --pattern "$name" --dir "$dir"
  sha256sum "$dir/$name" | cut -d' ' -f1 > "$dir/$name.sha256"
  # (no --clobber: if one appeared meanwhile, it was published with its jar)
  gh release upload artifacts "$dir/$name.sha256" --repo "$GITHUB_REPOSITORY" || true
  rm -f "$dir/$name"
done <<<"$assets"
