---@mod lf.commands User commands (registered at startup, modules load lazily)

local M = {}

local function cmd(name, fn, opts)
  vim.api.nvim_create_user_command(name, fn, opts or {})
end

local function args_of(o)
  return o.fargs
end

--- The viewer's URL without its secret part (:LFInfo output gets pasted into
--- bug reports).
local function diagram_info()
  local url = package.loaded["lf.diagram"] and require("lf.diagram").url()
  return url and (url:gsub("/%x+/$", "/<token>/ (:LFDiagramStatus shows it)")) or "not running"
end

function M.info()
  local util = require("lf.util")
  local cfg = require("lf.config").options
  local lsp = require("lf.lsp")
  local ts = require("lf.treesitter")
  local bufnr = vim.api.nvim_get_current_buf()
  local client = lsp.get_client(bufnr)
  local jar, source = lsp.find_jar()
  local lines = {
    "Target:      "
      .. (ts.declared_target(bufnr) or "none")
      .. " (code blocks: "
      .. (util.is_lf(bufnr) and ts.injection_language(bufnr) or "-")
      .. ")",
    "Parser:      " .. (ts.is_current() and "up to date" or ts.is_installed() and "outdated" or "not installed"),
    "LSP:         " .. (client and ("running, root " .. vim.fn.fnamemodify(client.root_dir or "?", ":~")) or "not running"),
    "LSP jar:     " .. (jar and (vim.fn.fnamemodify(jar, ":~") .. " (" .. source .. ")") or "not found"),
    "Diagram:     " .. diagram_info(),
    "Indent:      " .. cfg.syntax.indent.size .. (cfg.syntax.indent.use_tabs and " (tabs)" or " (spaces)"),
  }
  util.notify(table.concat(lines, "\n"))
end

function M.register()
  local B = function()
    return require("lf.build")
  end
  local build_opts = { nargs = "*", complete = function(a)
    return B().complete(a)
  end }

  -- Build
  cmd("LFBuild", function(o)
    B().build(args_of(o))
  end, vim.tbl_extend("force", build_opts, { desc = "Build the current LF program (args: key=value target properties)" }))
  cmd("LFRun", function(o)
    B().run(args_of(o))
  end, vim.tbl_extend("force", build_opts, { desc = "Build and run the current LF program" }))
  cmd("LFValidate", function()
    B().validate()
  end, { desc = "Validate the current LF file (fast, no compilation)" })
  cmd("LFCancel", function()
    B().cancel()
  end, { desc = "Cancel the running build" })

  -- Language server
  cmd("LFStart", function()
    require("lf.lsp").start(0)
  end, { desc = "Start the LF language server" })
  cmd("LFStop", function()
    require("lf.lsp").stop()
  end, { desc = "Stop the LF language server" })
  cmd("LFRestart", function()
    require("lf.lsp").restart()
  end, { desc = "Restart the LF language server" })
  cmd("LFInfo", M.info, { desc = "Show lf.nvim status" })

  -- AST & library
  cmd("LFShowAST", function()
    require("lf.ast").show()
  end, { desc = "Show the AST of the current file" })
  cmd("LFExportAST", function(o)
    require("lf.ast").export(o.args)
  end, { nargs = "?", complete = "file", desc = "Write the AST to a file" })
  cmd("LFLibrary", function()
    require("lf.library").browse()
  end, { desc = "Browse library reactors" })
  cmd("LFImport", function()
    require("lf.library").import()
  end, { desc = "Import a library reactor" })
  cmd("LFTargetPosition", function()
    require("lf.library").goto_target()
  end, { desc = "Jump to the target declaration" })

  -- Diagrams
  local D = function()
    return require("lf.diagram")
  end
  local display_opts = {
    nargs = "?",
    complete = function()
      return { "browser", "split", "float" }
    end,
    desc = "Open the interactive diagram ([browser|split|float])",
  }
  cmd("LFDiagram", function(o)
    D().open(o.args)
  end, display_opts)
  cmd("LFDiagramOpen", function(o)
    D().open(o.args)
  end, display_opts)
  cmd("LFDiagramClose", function()
    D().close()
  end, { desc = "Stop the diagram viewer" })
  cmd("LFDiagramToggle", function()
    D().toggle()
  end, { desc = "Toggle the diagram viewer" })
  cmd("LFDiagramSync", function(o)
    local arg = o.args
    if arg ~= "" and arg ~= "on" and arg ~= "off" then
      return require("lf.util").error("Usage: :LFDiagramSync [on|off]")
    end
    -- (not `arg == "" and nil or ...`: that never toggles)
    local on ---@type boolean?
    if arg ~= "" then
      on = arg == "on"
    end
    require("lf.diagram").set_sync(on)
  end, {
    nargs = "?",
    complete = function()
      return { "on", "off" }
    end,
    desc = "Toggle selecting the diagram element under the cursor",
  })
  cmd("LFDiagramStatus", function()
    D().status()
  end, { desc = "Show diagram viewer status" })
  cmd("LFDiagramBuild", function()
    D().install()
  end, { desc = "Download or build the browser diagram viewer" })
  cmd("LFDiagramExport", function(o)
    D().export(o.args)
  end, { nargs = "?", complete = "file", desc = "Export an SVG diagram with lfd" })
  cmd("LFExportDiagram", function(o)
    D().export(o.args)
  end, { nargs = "?", complete = "file", desc = "Export an SVG diagram with lfd (alias)" })

  -- Installation
  cmd("LFTSInstall", function(o)
    require("lf.treesitter").install({ force = o.bang })
  end, { bang = true, desc = "Install the LF tree-sitter parser (! to reinstall)" })
  cmd("LFTSUninstall", function()
    require("lf.treesitter").uninstall()
  end, { desc = "Remove the LF tree-sitter parser" })
  cmd("LFTSStatus", function()
    require("lf.treesitter").status()
  end, { desc = "Show tree-sitter parser status" })
  cmd("LFLspInstall", function(o)
    require("lf.lsp_install").install({ version = o.args, select = o.bang })
  end, { nargs = "?", bang = true, desc = "Install the LF language server ([version], ! to choose)" })
  cmd("LFLspStatus", function()
    require("lf.lsp_install").status()
  end, { desc = "Show language server installation status" })
end

return M
