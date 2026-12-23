local M = {}

local h = vim.health

local function version_of(cmd)
  local ok, res = pcall(function()
    return vim.system(cmd, { text = true }):wait(5000)
  end)
  if not ok or res.code ~= 0 then
    return nil
  end
  return vim.trim((res.stdout ~= "" and res.stdout or res.stderr):match("[^\n]*"))
end

function M.check()
  local cfg = require("lf.config").options
  local util = require("lf.util")

  h.start("lf.nvim")
  if vim.fn.has("nvim-0.11") == 1 then
    h.ok("Neovim " .. tostring(vim.version()))
  else
    h.error("Neovim >= 0.11 is required")
  end

  h.start("Syntax (tree-sitter)")
  local ts = require("lf.treesitter")
  if ts.is_current() then
    h.ok("Parser installed and up to date: " .. ts.parser_path())
  elseif ts.is_installed() then
    h.warn("Parser is older than this plugin's grammar", { "Run :LFTSInstall!" })
  else
    h.warn("Parser not installed", { "Open a .lf file or run :LFTSInstall" })
  end
  local queries = vim.api.nvim_get_runtime_file("queries/lf/highlights.scm", true)
  if queries[1] and util.is_inside(queries[1], util.root()) then
    h.ok("Queries: " .. vim.fs.dirname(queries[1]))
  elseif queries[1] then
    h.warn("Queries are shadowed by " .. vim.fs.dirname(queries[1]), { "Delete that directory (a copy installed by an older lf.nvim or nvim-treesitter)" })
  else
    h.error("Queries not found on 'runtimepath'")
  end
  for _, lang in ipairs({ "c", "cpp", "python", "rust", "typescript" }) do
    if not pcall(vim.treesitter.language.add, lang) then
      h.info(("No %s parser: code blocks of that target are not highlighted"):format(lang))
    end
  end

  h.start("Language server")
  if not cfg.lsp.enabled then
    h.info("Disabled (lsp.enabled = false)")
  else
    local java = version_of({ cfg.lsp.java_cmd, "-version" })
    if not java then
      h.error(("Java not found (`%s`)"):format(cfg.lsp.java_cmd), { "Install Java 17+, e.g. https://adoptium.net/" })
    else
      local major = tonumber(java:match('version "(%d+)') or java:match("(%d+)%.%d+%.%d+") or "")
      if major and major < 17 then
        h.error("Java 17+ is required, found: " .. java)
      else
        h.ok("Java: " .. java)
      end
    end
    local lsp = require("lf.lsp")
    local jar, source = lsp.find_jar()
    if jar then
      h.ok(("Server jar: %s (%s)"):format(jar, source))
    else
      h.error("Server jar not found", { "Run :LFLspInstall", "Or build it: ./gradlew :lsp:shadowJar in lingua-franca" })
    end
    local clients = vim.lsp.get_clients({ name = lsp.NAME })
    if #clients > 0 then
      for _, c in ipairs(clients) do
        h.ok(("Running (id %d), root %s"):format(c.id, c.root_dir or "?"))
      end
    else
      h.info("Not running (starts when an LF file is opened)")
    end
  end

  h.start("Diagrams")
  local dir, current = require("lf.diagram.assets").find()
  if dir and current then
    h.ok("Viewer: " .. dir)
  elseif dir then
    h.warn("Viewer is outdated: " .. dir, { "Run :LFDiagramBuild" })
  else
    h.info("Viewer not installed yet (downloaded on first :LFDiagram, or built with npm)")
  end
  local display = require("lf.config").diagram.display or "browser"
  local report = display == "browser" and h.info or h.warn
  local kitty_ok, terminal = require("lf.diagram.kitty").detect()
  if kitty_ok then
    local cw, ch = require("lf.diagram.kitty").cell_size()
    h.ok(
      ("Diagrams in Neovim: %s, cell %s, images sent as %s"):format(
        terminal,
        cw and ("%dx%d px"):format(cw, ch) or "size unknown",
        require("lf.diagram.kitty").transfer() == "file" and "temporary files" or "inline data"
      )
    )
    if not cw then
      h.info("The terminal does not report its cell size; set `diagram.cell_size` if clicks land off target")
    end
  else
    report("Diagrams in Neovim unavailable: " .. terminal)
  end
  local chrome = require("lf.diagram.chrome").find()
  if chrome then
    h.ok("Chrome for diagrams in Neovim: " .. chrome)
  elseif (require("lf.config").diagram.renderer or "auto") ~= "chrome" then
    h.info("Chrome/Chromium not found: only lf.nvim's language server jar draws diagrams in Neovim then")
  else
    report("Chrome/Chromium not found (needed for diagram.renderer = \"chrome\"; set `diagram.chrome`)")
  end
  if vim.fn.executable("lfd") == 1 then
    h.ok("lfd found (:LFDiagramExport)")
  else
    h.info("lfd not found: :LFDiagramExport is unavailable")
  end

  h.start("Tools")
  for _, t in ipairs({ { "curl", "downloads" }, { "tar", "diagram viewer download" } }) do
    if vim.fn.executable(t[1]) == 1 then
      h.ok(t[1] .. " found")
    else
      h.warn(t[1] .. " not found (needed for " .. t[2] .. ")")
    end
  end
  local cc
  for _, c in ipairs(ts.compilers()) do
    if vim.fn.executable(c) == 1 then
      cc = c
      break
    end
  end
  if cc then
    h.ok("C compiler: " .. cc)
  else
    h.info("No C compiler: the parser can only be downloaded")
  end
end

return M
