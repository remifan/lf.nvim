#!/usr/bin/env bash
# Create the rolling "artifacts" release if needed and refresh its title/notes.
# Usage: ensure-release.sh   (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

lf_ver=$(cat .lf-upstream-version 2>/dev/null || echo "unknown")
notes="Pre-built artifacts for lf.nvim, published automatically by GitHub Actions:

- \`lsp-<version>-all.jar\`: Lingua Franca language server (\`:LFLspInstall\`)
- \`treesitter-<os>-<arch>.{so,dll}\` + \`treesitter.stamp\`: tree-sitter parser (\`:LFTSInstall\`)
- \`diagram-viewer.tar.gz\`: browser diagram viewer (\`:LFDiagram\`)
- \`queries.zip\`: queries for older plugin versions"

if ! gh release view artifacts --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
  gh release create artifacts --repo "$GITHUB_REPOSITORY" --title "Artifacts for LF ${lf_ver}" --notes "$notes"
else
  gh release edit artifacts --repo "$GITHUB_REPOSITORY" --title "Artifacts for LF ${lf_ver}" --notes "$notes"
fi
