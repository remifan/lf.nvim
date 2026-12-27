# lf.nvim

Neovim support for [Lingua Franca](https://www.lf-lang.org/) (v0.13.0, `.lf` and `.ulf`).

![The diagram inside Neovim: double-click to expand, click to jump to the code, the options, docking the float, and the code cursor highlighting its element](assets/diagram-nvim.gif)

<sub>The demos use the Neovim setup and theme from [remifan/nvimconf](https://github.com/remifan/nvimconf).</sub>

- Tree-sitter highlighting, with `{= … =}` code blocks highlighted in the target language
- The LF language server: diagnostics, completion, hover, go-to-definition, symbols, …
- Build and run programs, with errors in the quickfix list
- Interactive reactor diagrams, synced both ways with the editor, right inside
  Neovim (kitty/Ghostty) or in the browser
- Library browser that inserts `import` statements, and an AST viewer

## Requirements

- Neovim 0.11+
- `curl` to download the pre-built parser (Linux, macOS and Windows; x64 and arm64),
  or a C compiler to build it locally
- Java 17+ for the language server (Linux/macOS)

## Installation

```lua
vim.pack.add({ "https://github.com/remifan/lf.nvim" })  -- or { "remifan/lf.nvim" } with lazy.nvim
```

No setup is required: the parser installs itself when you first open an LF file.
Install the language server once with `:LFLspInstall`, then check `:checkhealth lf`.
It installs the server of the newest LF release; for a project on an older `lfc`,
install the matching one (`:LFLspInstall 0.12.1`), or pick one with `:LFLspInstall!`.

## Configuration

`setup()` is optional. The options most often changed:

```lua
require("lf").setup({
  lsp = { java_args = { "-Xmx2G" } },
  build = { progress = "echo" },              -- "notify", or false with fidget.nvim
  diagram = { display = "browser", sync_cursor = false }, -- or "split"/"float"
  keymaps = { build = "<leader>lb", run = "<leader>lr", diagram = "<leader>ld" },
})
```

All options are listed in `:help lf-configuration`.

## Usage

| Command | |
| --- | --- |
| `:LFBuild` / `:LFRun` | Build, or build and run (`:LFBuild build-type=Release`) |
| `:LFDiagram [split\|float]` | Open the interactive diagram (browser by default) |
| `:LFDiagramSync` | Toggle selecting the diagram element under the cursor |
| `:LFLibrary` / `:LFImport` | Browse library reactors / insert an import |
| `:LFShowAST` | Show the AST |
| `:LFInfo` | Status of the buffer, parser, server and diagram |

See `:help lf-commands` for the rest.

**Diagrams in Neovim.** `:LFDiagram split` (or `float`) draws the diagram in a
Neovim window with the kitty graphics protocol, mouse and keyboard included. The
language server installed by `:LFLspInstall` draws it itself: no browser and no
port, so each Neovim has its own, and it redraws as you edit (another server shows
it in the browser instead). Clicks jump to the code, a double-click expands a
reactor, `o` or a right-click changes the diagram options, and with `:LFDiagramSync` on the cursor
in the code highlights its element; the wheel, drag and `+` `-` zoom and pan. The
float stays open when a click jumps to the code, and can be docked to a side
(`diagram.float.position = "bottom"`); in it, `h` `j` `k` `l` dock it and `m`
centres it. This needs kitty or Ghostty (tmux works with `allow-passthrough
on`); see `:help lf-diagram-nvim`. To make it the default, set
`diagram.display` to `"split"` or `"float"`.

**Diagrams in the browser.** `:LFDiagram` serves the KLighD viewer from Neovim
itself (no sidecar process), and works in any terminal. Clicking an element jumps
to its code. Moving the cursor selects the element in the diagram; like in VS Code,
turn this on with the sidebar's *Text Selects Diagram* or `:LFDiagramSync`. The
viewer listens on 127.0.0.1 only, under a secret path (`:LFDiagramStatus` shows the
URL); over SSH, forward the port (`ssh -L 8765:127.0.0.1:8765 …`).

**Symbols.** Neovim's `gO` lists the symbols of a file. With
[Telescope](https://github.com/nvim-telescope/telescope.nvim),
`:Telescope lsp_document_symbols` adds filtering and a preview. The server installed
by `:LFLspInstall` tells their kinds apart: reactors are classes, instances objects,
inputs and outputs interfaces, timers and actions events, state variables fields. So
typing `:class:` lists only the reactors.

![The symbols of a file in Telescope: filtering by name, previewing, jumping to one, and listing only the reactors](assets/symbols.gif)

## Development

| Directory | |
| --- | --- |
| [`xtext2ts/`](xtext2ts) | Generates the tree-sitter grammar from the upstream Xtext grammar |
| [`tree-sitter-lf/`](tree-sitter-lf) | The generated grammar and parser, plus the scanner for `{= … =}` |
| [`html/`](html) | The KLighD diagram viewer page served by `:LFDiagram` |
| `queries/lf/` | Highlights, injections, folds, indents, locals, text objects |
| [`lsp-render/`](lsp-render) | Added to the language server jar: diagrams drawn as pictures, for the view in Neovim; the kinds of symbols |
| `lua/lf/` | The plugin; `lua/lf/diagram/` is the viewer's server and the view in Neovim |

The grammar in `tree-sitter-lf/` is generated from the upstream Xtext grammar:

```sh
python3 -m xtext2ts --xtext LinguaFranca.xtext --output tree-sitter-lf/grammar.js
(cd tree-sitter-lf && npx tree-sitter-cli@0.25.10 generate --abi 14)
nvim --headless -u NONE -i NONE -l tests/run.lua   # tests
```

CI checks the grammar against all upstream test programs and publishes to the
[`artifacts`](https://github.com/remifan/lf.nvim/releases/tag/artifacts) release: the parser
for each platform, a language server jar for each LF release (older ones are kept), and
the diagram viewer.

## License

[MIT](LICENSE)
