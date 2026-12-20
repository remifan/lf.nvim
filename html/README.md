# Diagram viewer

The web page behind `:LFDiagram`: the
[KLighD](https://github.com/kieler/klighd-vscode) diagram client (on
[Sprotty](https://sprotty.org/)) that the Lingua Franca VS Code extension
uses, packaged as a stand-alone page. It is the same page in a browser tab
and inside Neovim (`split`/`float`, where a headless Chrome renders it and
kitty graphics draw it).

| File | |
| --- | --- |
| `src/main.ts` | Creates the KLighD diagram container, connects, requests the model, and handles lf.nvim's control messages |
| `src/diagram-connection.ts` | KLighD `Connection` over a WebSocket to Neovim |
| `src/index.html` | Page template: diagram area, status header |
| `webpack.config.js` | Bundles everything into `dist/` (`index.html`, `bundle.js`) |

## How it talks to Neovim

No separate server: `lua/lf/diagram/server.lua` serves `dist/` and a
WebSocket at `/<token>/ws` on localhost (port 8765 by default; the token is a
secret path prefix, so the page connects next to its own URL), and relays the
messages to the LF language server, which builds the diagrams (KLighD's
`diagram/*` and `keith/*` LSP extensions).

JSON text frames on the WebSocket:

- **page → Neovim:** a Sprotty `ActionMessage` (`{clientId, action}`), which
  Neovim sends to the language server as `diagram/accept`; or
  `{method, params}` for KLighD's `keith/*` notifications.
- **Neovim → page:** `ActionMessage`s from the language server. Actions whose
  `kind` starts with `lf/` come from lf.nvim itself: `lf/refresh` (request the
  model again, e.g. for another file) and `lf/status` (status line text).

Each tab gets its own Sprotty client id, so several tabs can be open at once.
Neovim fills in the file to show (`sourceUri`) and handles the jumps between
the diagram and the code.

## Build and install

lf.nvim uses `html/dist/` of this checkout, or a copy downloaded into
Neovim's data directory, preferring one whose `.stamp` matches this checkout.
When there is none, or only an outdated one (which is used meanwhile), it:

1. downloads `diagram-viewer.tar.gz` from the
   [`artifacts`](https://github.com/remifan/lf.nvim/releases/tag/artifacts)
   release, and keeps it if its stamp matches;
2. otherwise builds it here with `npm ci && npm run build`;
3. if the build fails, keeps the downloaded one anyway, with a warning.

`:LFDiagramBuild` does this on demand; `:LFDiagramStatus` shows what is in use.

The stamp is the `sha256` of `package.json`, `src/index.html`, `src/main.ts`
and `src/diagram-connection.ts`, concatenated in that order. The list is
`STAMP_FILES` in `lua/lf/diagram/assets.lua` and is repeated in the *Build
Diagram Viewer* workflow, which publishes the bundle on every change to
`html/` on `main`; keep both lists in step if you add a source file.

For development:

```sh
cd html
npm ci
npm run build      # or: npm run dev (rebuilds on change)
```

then `:LFDiagram` in Neovim uses `html/dist/`.
