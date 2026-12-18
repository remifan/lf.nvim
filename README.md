# lf.nvim

Neovim support for [Lingua Franca](https://www.lf-lang.org/): tree-sitter syntax
highlighting with embedded target-language highlighting, the LF language server
(diagnostics, completion, hover, go-to-definition, …), building and running
programs, and interactive reactor diagrams in the browser that stay in sync with
the editor.

![lf.nvim demo](assets/preview.gif)

Tracks Lingua Franca **v0.13.0** (including untargeted `.ulf` files).

## Requirements

- Neovim **0.11+**
- `curl` (downloads the parser, language server and diagram viewer), or a C compiler to build the parser locally
- For language features: Java 17+ (Linux/macOS; Lingua Franca does not support Windows natively)
- Optional: tree-sitter parsers for the target languages (`c`, `cpp`, `python`, `rust`, `typescript`) to highlight code blocks; `lfd` for SVG export

## Installation

```lua
-- vim.pack (Neovim 0.12+)
vim.pack.add({ "https://github.com/remifan/lf.nvim" })

-- lazy.nvim
{ "remifan/lf.nvim", ft = "lf", opts = {} }
```

`setup()` is optional; the plugin works out of the box. On first opening an `.lf`
file it installs the tree-sitter parser (a pre-built binary that matches the
plugin's grammar, otherwise compiled locally). Install the language server once:

```vim
:LFLspInstall
```

Run `:checkhealth lf` to see what is set up.

## Configuration

Defaults (pass only what you want to change):

```lua
require("lf").setup({
  syntax = {
    target_language = nil,      -- fallback for code blocks when there is no `target` (e.g. .ulf)
    auto_detect_target = true,  -- inject the language named by the `target` declaration
    auto_install = true,        -- install/update the parser automatically
    indent = { size = 4, use_tabs = false },
  },
  lsp = {
    enabled = true,             -- false on Windows
    jar_path = nil,             -- see "Language server" below
    java_cmd = "java",
    java_args = { "-Xmx2G" },
    auto_start = true,
    on_attach = nil,            -- function(client, bufnr)
    capabilities = nil,
    settings = {},
    message_level = vim.log.levels.WARN, -- minimum level of server messages to show
  },
  build = {
    auto_validate = true,       -- validate on save (fast, no code generation)
    save = true,                -- write the buffer before building
    progress = "echo",          -- "echo", "notify" or false (e.g. when using fidget.nvim)
    open_quickfix = true,       -- open the quickfix list on build errors
    run_split = "botright 15split",
  },
  diagram = {
    host = "127.0.0.1",
    port = 8765,                -- 0 picks a free port
    no_browser = true,          -- only print the URL (set false to open the browser)
    auto_update = true,         -- diagrams follow the current LF buffer
    sync_cursor = false,        -- select the diagram element under the cursor (:LFDiagramSync)
  },
  keymaps = {                   -- buffer-local; false disables a mapping
    build = "<leader>lb",
    run = "<leader>lr",
    validate = false,
    diagram = "<leader>ld",
    library = "<leader>ll",
    show_ast = "<leader>la",
  },
})
```

Options from older versions (`enable_lsp`, `build.show_progress`, `ui.*`) are
still accepted. Override the code-block language of a single buffer with
`vim.b.lf_target_language = "Python"`.

## Commands

| Command | Description |
| --- | --- |
| `:LFBuild [key=value …]` | Generate code and compile. Arguments are target properties, e.g. `:LFBuild build-type=Release fast` (completion available) |
| `:LFRun [key=value …]` | Build, then run the program in a terminal split |
| `:LFValidate` | Validate the buffer without generating code |
| `:LFCancel` | Cancel the running build |
| `:LFDiagram` / `:LFDiagramClose` / `:LFDiagramToggle` | Open or close the interactive diagram |
| `:LFDiagramSync [on\|off]` | Toggle selecting the diagram element under the cursor |
| `:LFDiagramStatus` | Show diagram server status and URL |
| `:LFDiagramExport [file.svg]` | Export the diagram to SVG (needs `lfd`) |
| `:LFLibrary` | Browse reactors in `src/lib` and installed packages, jump to them |
| `:LFImport` | Pick a library reactor and insert the `import` statement |
| `:LFShowAST` / `:LFExportAST [file]` | Show or export the AST |
| `:LFStart` / `:LFStop` / `:LFRestart` | Control the language server |
| `:LFInfo` | Summary of the current buffer and plugin state |
| `:LFTSInstall[!]` / `:LFTSUninstall` / `:LFTSStatus` | Manage the tree-sitter parser |
| `:LFLspInstall [version][!]` / `:LFLspStatus` | Download the language server (`!` picks a version) |
| `:LFDiagramBuild` | Build the diagram viewer from source (needs `npm`) |

Build errors go to the quickfix list; build progress is shown as it is reported
by the server.

## Language server

The server jar is looked up in this order:

1. `lsp.jar_path` (globs allowed)
2. `$LF_LSP_JAR`
3. `:LFLspInstall` downloads (`stdpath("data")/lf-lsp/`)
4. `~/lingua-franca/lsp/build/libs/lsp-*-all.jar`

To build it yourself: `./gradlew :lsp:shadowJar` in a
[lingua-franca](https://github.com/lf-lang/lingua-franca) checkout.

## Diagrams

`:LFDiagram` starts a small server inside Neovim (no Node, Python or other
sidecar process) and serves the KLighD diagram viewer to your browser, which
talks to the language server through Neovim:

- **diagram → code:** clicking an element jumps to its definition and briefly
  highlights it;
- **code → diagram:** moving the cursor selects (and zooms to) the matching
  element. Like in VS Code this is off by default: tick *Text Selects Diagram*
  in the viewer's sidebar, run `:LFDiagramSync`, or set `diagram.sync_cursor`;
- the diagram follows the LF buffer you are editing and refreshes on save;
- synthesis and layout options in the viewer's sidebar work as in VS Code.

The server only listens on `127.0.0.1` and rejects requests from other web
origins. Over SSH, forward the port (`ssh -L 8765:localhost:8765 …`) and open
the printed URL locally. The viewer is downloaded on first use (or built from
`html/` with `:LFDiagramBuild`).

## Syntax highlighting

The tree-sitter grammar in `tree-sitter-lf/` is generated from the upstream
Xtext grammar by `xtext2ts/`, and is checked against all of Lingua Franca's
test programs. Code blocks `{= … =}` are highlighted with the parser of the
file's target language. `queries/lf/textobjects.scm` works with
[nvim-treesitter-textobjects](https://github.com/nvim-treesitter/nvim-treesitter-textobjects).

## Development

```sh
# Regenerate the grammar for a Lingua Franca release
curl -fsSL https://raw.githubusercontent.com/lf-lang/lingua-franca/v0.13.0/core/src/main/java/org/lflang/LinguaFranca.xtext -o /tmp/LinguaFranca.xtext
python3 -m xtext2ts --xtext /tmp/LinguaFranca.xtext --output tree-sitter-lf/grammar.js
(cd tree-sitter-lf && npx tree-sitter-cli@0.25.10 generate --abi 14)

# Run the tests (isolated from your Neovim data directory)
nvim --headless -u NONE -i NONE -l tests/run.lua

# Build the diagram viewer
(cd html && npm ci && npm run build)
```

GitHub Actions run the tests, check that the generated grammar is up to date,
open a pull request when a new Lingua Franca release changes the grammar, and
publish the parser binaries, language server jar and diagram viewer to the
[`artifacts`](https://github.com/remifan/lf.nvim/releases/tag/artifacts) release.

## License

[MIT](LICENSE)
