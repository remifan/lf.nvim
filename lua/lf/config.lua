---@mod lf.config Configuration for lf.nvim

local M = {}

---@class lf.Config
local defaults = {
  syntax = {
    -- Fallback target language for embedded code ("C", "Cpp", "Python", "Rust", "TypeScript")
    -- when a file has no `target` declaration (e.g. `.ulf` files).
    target_language = nil,
    -- Detect the embedded language from the `target` declaration.
    auto_detect_target = true,
    -- Download/compile the tree-sitter parser automatically when missing or outdated.
    auto_install = true,
    indent = { size = 4, use_tabs = false },
  },

  lsp = {
    -- Lingua Franca does not support Windows natively (use WSL).
    enabled = vim.fn.has("win32") == 0,
    -- Path (globs allowed) to lsp-*-all.jar. Auto-detected when nil, see :help lf-lsp-jar.
    jar_path = nil,
    java_cmd = "java",
    java_args = { "-Xmx2G" },
    auto_start = true,
    on_attach = nil, ---@type fun(client: vim.lsp.Client, bufnr: integer)?
    capabilities = nil, ---@type table?
    settings = {},
    -- Minimum level of `window/showMessage` notifications to display.
    message_level = vim.log.levels.WARN,
  },

  build = {
    -- Run a fast validation (generator/partialBuild) on save.
    auto_validate = true,
    -- Write the buffer before building.
    save = true,
    -- Show build progress reported by the server ("echo", "notify" or false).
    -- Set to false if a progress UI such as fidget.nvim already shows LSP progress.
    progress = "echo",
    -- Populate (and open) the quickfix list with build errors.
    open_quickfix = true,
    -- Command used to open the terminal for :LFRun.
    run_split = "botright 15split",
  },

  diagram = {
    -- Where :LFDiagram shows the diagram: "browser", or inside Neovim in a
    -- "split" or "float" (needs kitty or Ghostty).
    display = "browser",
    -- Who draws the diagram inside Neovim: "server" (lf.nvim's language
    -- server jar draws it: no browser needed; clicks jump to code, zoom and
    -- pan, but no expanding/collapsing or options yet), "chrome" (a headless
    -- Chrome runs the browser viewer: all of it, ~370 MB more), or "auto"
    -- (the server when it can, else Chrome).
    renderer = "auto",
    -- Window command for display = "split".
    split = "botright vsplit",
    -- The float for display = "float": size (fraction of the editor), border,
    -- and position: "center", or docked "right"/"left" (full height, `width`
    -- wide) or "top"/"bottom" (full width, `height` high), leaving the code
    -- beside it visible. Clicking an element jumps to its code and the float
    -- stays open (close_on_jump = true closes it).
    float = { width = 0.8, height = 0.8, border = "rounded", position = "center", close_on_jump = false },
    -- Animate diagram changes (expand/collapse, fit, ...) inside Neovim. Off by
    -- default: every animation frame is an image sent to the terminal, which
    -- looks choppy, so the diagram goes straight to the end state. The browser
    -- viewer always animates.
    animate = false,
    -- Chrome/Chromium used to render the diagram inside Neovim (auto-detected).
    chrome = nil, ---@type string?
    -- How images reach the terminal: "file" (temporary files, flicker-free;
    -- the terminal must run on this machine), "stream" (inline data, works
    -- over SSH) or "auto" (file unless in an SSH session).
    transfer = "auto",
    -- Terminal cell size in pixels when the terminal does not report it.
    cell_size = nil, ---@type [integer, integer]?
    host = "127.0.0.1",
    -- Each Neovim has its own server: if the port is in use (another Neovim),
    -- the next 9 are tried, then any free port. 0 picks any free port.
    port = 8765,
    -- Do not open a browser, only print the URL (handy over SSH).
    no_browser = true,
    -- Follow the current LF buffer in open diagrams.
    auto_update = true,
    -- Select (and zoom to) the diagram element under the cursor as it moves
    -- (initial state; toggle with :LFDiagramSync or the viewer's sidebar).
    sync_cursor = false,
  },

  -- Buffer-local keymaps (set any to false to disable).
  keymaps = {
    build = "<leader>lb",
    run = "<leader>lr",
    validate = false,
    diagram = "<leader>ld",
    library = "<leader>ll",
    show_ast = "<leader>la",
  },
}

M.defaults = defaults

---@type lf.Config
M.options = vim.deepcopy(defaults)

--- Translate legacy option names so old configs keep working.
local function migrate(opts)
  opts = vim.deepcopy(opts or {})
  if opts.enable_lsp ~= nil then
    opts.lsp = opts.lsp or {}
    if opts.lsp.enabled == nil then
      opts.lsp.enabled = opts.enable_lsp
    end
    opts.enable_lsp = nil
  end
  if opts.build and opts.build.show_progress == false then
    opts.build.progress = false
  end
  if opts.ui and opts.ui.progress_style and (opts.build == nil or opts.build.progress == nil) then
    opts.build = opts.build or {}
    opts.build.progress = opts.ui.progress_style
  end
  if opts.build then
    opts.build.show_progress = nil
  end
  opts.ui = nil -- telescope is picked up automatically through vim.ui.select
  return opts
end

local function validate(o)
  vim.validate("syntax", o.syntax, "table")
  vim.validate("lsp", o.lsp, "table")
  vim.validate("lsp.java_args", o.lsp.java_args, "table")
  vim.validate("lsp.on_attach", o.lsp.on_attach, "function", true)
  vim.validate("build", o.build, "table")
  vim.validate("diagram", o.diagram, "table")
  vim.validate("diagram.port", o.diagram.port, "number")
  vim.validate("diagram.display", o.diagram.display, function(v)
    return v == "browser" or v == "split" or v == "float"
  end, '"browser", "split" or "float"')
  vim.validate("diagram.float", o.diagram.float, "table")
  vim.validate("diagram.float.position", o.diagram.float.position, function(v)
    return v == nil or v == "center" or v == "right" or v == "left" or v == "top" or v == "bottom"
  end, '"center", "right", "left", "top" or "bottom"')
  vim.validate("diagram.renderer", o.diagram.renderer, function(v)
    return v == "auto" or v == "server" or v == "chrome"
  end, '"auto", "server" or "chrome"')
  vim.validate("diagram.animate", o.diagram.animate, "boolean")
  vim.validate("diagram.transfer", o.diagram.transfer, function(v)
    return v == "auto" or v == "file" or v == "stream"
  end, '"auto", "file" or "stream"')
  vim.validate("keymaps", o.keymaps, { "table", "boolean" })
end

---@param opts? table
function M.setup(opts)
  local o = vim.tbl_deep_extend("force", vim.deepcopy(defaults), migrate(opts))
  local ok, err = pcall(validate, o)
  if not ok then
    vim.notify("lf.nvim: invalid configuration: " .. err, vim.log.levels.ERROR)
    return
  end
  M.options = o
end

return setmetatable(M, {
  __index = function(_, k)
    return M.options[k]
  end,
})
