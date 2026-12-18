# lf.nvim

Neovim support for [Lingua Franca](https://www.lf-lang.org/) (v0.13.0, `.lf` and `.ulf`).

![lf.nvim demo](assets/preview.gif)

- Tree-sitter highlighting, with `{= … =}` code blocks highlighted in the target language
- The LF language server: diagnostics, completion, hover, go-to-definition, …
- Build and run programs, with errors in the quickfix list
- Interactive reactor diagrams in the browser, synced both ways with the editor
- Library browser that inserts `import` statements, and an AST viewer

## Requirements

- Neovim 0.11+
- `curl`, or a C compiler to build the parser locally
- Java 17+ for the language server (Linux/macOS)

## Installation

```lua
vim.pack.add({ "https://github.com/remifan/lf.nvim" })  -- or { "remifan/lf.nvim" } with lazy.nvim
```

No setup is required: the parser installs itself when you first open an LF file.
Install the language server once with `:LFLspInstall`, then check `:checkhealth lf`.

## Configuration

`setup()` is optional. The options most often changed:

```lua
require("lf").setup({
  lsp = { java_args = { "-Xmx2G" } },
  build = { progress = "echo" },              -- "notify", or false with fidget.nvim
  diagram = { no_browser = true, sync_cursor = false },
  keymaps = { build = "<leader>lb", run = "<leader>lr", diagram = "<leader>ld" },
})
```

All options are listed in `:help lf-configuration`.

## Usage

| Command | |
| --- | --- |
| `:LFBuild` / `:LFRun` | Build, or build and run (`:LFBuild build-type=Release`) |
| `:LFDiagram` | Open the interactive diagram |
| `:LFDiagramSync` | Toggle selecting the diagram element under the cursor |
| `:LFLibrary` / `:LFImport` | Browse library reactors / insert an import |
| `:LFShowAST` | Show the AST |
| `:LFInfo` | Status of the buffer, parser, server and diagram |

See `:help lf-commands` for the rest.

**Diagrams.** `:LFDiagram` serves the KLighD viewer from Neovim itself (no
sidecar process). Clicking an element jumps to its code. Moving the cursor selects
the element in the diagram; like in VS Code, turn this on with the sidebar's
*Text Selects Diagram* or `:LFDiagramSync`. The viewer listens on localhost
only; over SSH, forward the port (`ssh -L 8765:localhost:8765 …`).

## Development

The grammar in `tree-sitter-lf/` is generated from the upstream Xtext grammar:

```sh
python3 -m xtext2ts --xtext LinguaFranca.xtext --output tree-sitter-lf/grammar.js
(cd tree-sitter-lf && npx tree-sitter-cli@0.25.10 generate --abi 14)
nvim --headless -u NONE -i NONE -l tests/run.lua   # tests
```

CI checks the grammar against all upstream test programs and publishes the parser,
language server and viewer to the [`artifacts`](https://github.com/remifan/lf.nvim/releases/tag/artifacts) release.

## License

[MIT](LICENSE)
