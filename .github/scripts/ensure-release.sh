#!/usr/bin/env bash
# Create the rolling "artifacts" release if needed and refresh its title/notes.
# Usage: ensure-release.sh   (needs GH_TOKEN and GITHUB_REPOSITORY)
set -euo pipefail

lf_ver=$(cat .lf-upstream-version 2>/dev/null || echo "unknown")
notes="Pre-built artifacts for lf.nvim, published automatically by GitHub Actions.
The title names the LF version the grammar follows; the other files are updated on their own.

- \`lsp-<version>-all.jar\`: Lingua Franca language server (\`:LFLspInstall\` takes the newest).
  Each LF release adds one and older ones are kept, so that a project on an older
  \`lfc\` can use the matching server: \`:LFLspInstall 0.12.1\`, or \`:LFLspInstall!\` to pick.
- \`treesitter-<os>-<arch>.{so,dll}\` + \`treesitter.stamp\`: tree-sitter parser (\`:LFTSInstall\`) for
  Linux x64/arm64 (\`.so\`), macOS x64/arm64 (\`darwin\`, \`.so\`) and Windows x64/arm64 (\`win\`, \`.dll\`)
- \`diagram-viewer.tar.gz\`: diagram viewer (\`:LFDiagram\`)
- \`queries.zip\`: queries for older plugin versions

Each file has a \`<file>.sha256\` that lf.nvim checks downloads against. Files built since
December 2026 also have a build provenance attestation (language-server jars of earlier LF
versions do not): \`gh attestation verify <file> --repo ${GITHUB_REPOSITORY}\`."

# (another workflow may create it at the same moment: then edit theirs)
if gh release view artifacts --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1 ||
  ! gh release create artifacts --repo "$GITHUB_REPOSITORY" --title "Artifacts for LF ${lf_ver}" --notes "$notes"; then
  gh release edit artifacts --repo "$GITHUB_REPOSITORY" --title "Artifacts for LF ${lf_ver}" --notes "$notes"
fi
