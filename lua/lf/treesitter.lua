---@mod lf.treesitter Tree-sitter parser management and target-language injections
---
--- Queries ship with the plugin (queries/lf/*.scm on 'runtimepath'). Only the
--- parser library is installed: downloaded from the GitHub artifacts release
--- (when it matches this checkout) or compiled from tree-sitter-lf/src.
--- A stamp records which grammar the installed parser was built from, so the
--- parser is refreshed automatically after the plugin updates its grammar.

local util = require("lf.util")

local M = {}

local is_win = vim.fn.has("win32") == 1
local EXT = is_win and "dll" or "so"

--- C compilers to try, in order.
function M.compilers()
  local list = {}
  if vim.env.CC and vim.env.CC ~= "" then
    list[1] = vim.env.CC
  end
  vim.list_extend(list, { "cc", "gcc", "clang" })
  return list
end

function M.parser_path()
  local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "site", "parser")
  vim.fn.mkdir(dir, "p")
  return vim.fs.joinpath(dir, "lf." .. EXT)
end

local function stamp_path()
  return vim.fs.joinpath(util.data_dir(), "parser.stamp")
end

local function grammar_dir()
  return vim.fs.joinpath(util.root(), "tree-sitter-lf")
end

local expected ---@type string?
--- Hash identifying the grammar of this plugin checkout. CI publishes the same
--- hash (`cat grammar.js src/scanner.c | sha256sum`) next to the binaries.
function M.expected_stamp()
  if not expected then
    local dir = grammar_dir()
    expected = util.hash_files({ vim.fs.joinpath(dir, "grammar.js"), vim.fs.joinpath(dir, "src", "scanner.c") })
  end
  return expected
end

function M.installed_stamp()
  local s = util.read_file(stamp_path())
  return s and vim.trim(s) or nil
end

function M.is_installed()
  return util.exists(M.parser_path())
end

function M.is_current()
  return M.is_installed() and M.installed_stamp() == M.expected_stamp()
end

--- A pre-built parser of a different grammar revision was installed as a
--- fallback for this checkout; don't retry automatically on every start.
local function is_fallback()
  return M.is_installed() and M.installed_stamp() == "fallback:" .. M.expected_stamp()
end

--- Platform suffix of the pre-built artifacts, e.g. "linux-x64".
local function platform()
  local u = vim.uv.os_uname()
  local os_name = u.sysname:lower()
  local plat = (os_name == "linux" and "linux") or (os_name == "darwin" and "darwin") or (is_win and "win") or nil
  local arch = ({ x86_64 = "x64", amd64 = "x64", AMD64 = "x64", aarch64 = "arm64", arm64 = "arm64", ARM64 = "arm64" })[u.machine]
  return plat and arch and (plat .. "-" .. arch) or nil
end

local function find_compiler()
  for _, cc in ipairs(M.compilers()) do
    if vim.fn.executable(cc) == 1 then
      return cc
    end
  end
end

---@param out string
---@param cb fun(err?: string)
local function compile(out, cb)
  local cc = find_compiler()
  if not cc then
    return cb("no C compiler found (tried $CC, cc, gcc, clang)")
  end
  local src = vim.fs.joinpath(grammar_dir(), "src")
  util.notify(("Compiling the Lingua Franca parser with %s ..."):format(cc))
  local args = { cc, "-o", out, "-shared", "-Os", "-I" .. src }
  if not is_win then
    table.insert(args, "-fPIC")
  end
  vim.list_extend(args, { vim.fs.joinpath(src, "parser.c"), vim.fs.joinpath(src, "scanner.c") })
  util.run(args, {}, function(res)
    cb(res.code ~= 0 and ("compilation failed:\n" .. (res.stderr or "")) or nil)
  end)
end

---@param out string
---@param cb fun(err?: string, matches?: boolean)  matches: binary corresponds to this checkout
local function download(out, cb)
  local plat = platform()
  if not plat then
    return cb("no pre-built parser for this platform")
  end
  local url = ("%s/treesitter-%s.%s"):format(util.ARTIFACTS_URL, plat, EXT)
  util.download(url, out, function(err)
    if err then
      return cb(err)
    end
    local stamp_file = out .. ".stamp"
    util.download(util.ARTIFACTS_URL .. "/treesitter.stamp", stamp_file, function(serr)
      local remote = not serr and vim.trim(util.read_file(stamp_file) or "") or nil
      os.remove(stamp_file)
      cb(nil, remote == M.expected_stamp())
    end)
  end)
end

--- Remove queries/parsers that older versions of lf.nvim copied into other
--- runtime directories; they would shadow the queries shipped with the plugin.
--- Older plugin versions copied their queries to <data>/site/queries/lf, where
--- they shadow the bundled ones. Remove that copy: the files named like the
--- bundled queries, and the directory if nothing else is left in it (other
--- files there are the user's; other shadowing copies are reported by
--- :checkhealth lf).
local function cleanup_legacy()
  local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "site", "queries", "lf")
  local real, plugin = vim.uv.fs_realpath(dir), vim.uv.fs_realpath(util.root())
  if not real or not plugin or vim.startswith(real, plugin) then
    return
  end
  local head = (util.read_file(vim.fs.joinpath(dir, "highlights.scm")) or ""):sub(1, 80)
  if not head:find("Lingua Franca", 1, true) then
    return
  end
  for _, f in ipairs(vim.fn.glob(vim.fs.joinpath(util.root(), "queries", "lf", "*.scm"), false, true)) do
    os.remove(vim.fs.joinpath(dir, vim.fs.basename(f)))
  end
  vim.uv.fs_rmdir(dir) -- only if empty
end

local function activate()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and util.is_lf(buf) then
      M.start(buf)
    end
  end
end

local installing = false
local waiters = {} ---@type fun(ok: boolean)[]

--- Install (or update) the parser.
---@param opts? { force?: boolean, compile?: boolean, on_done?: fun(ok: boolean) }
---   compile: build from the bundled sources instead of downloading
--- An install is running.
function M.busy()
  return installing
end

function M.install(opts)
  opts = opts or {}
  if opts.on_done then
    waiters[#waiters + 1] = opts.on_done
  end
  if installing then
    return
  end
  if M.is_current() and not opts.force then
    if not opts.on_done then
      util.notify("Lingua Franca parser is up to date (use :LFTSInstall! to reinstall).")
    end
    for _, w in ipairs(waiters) do
      w(true)
    end
    waiters = {}
    return
  end

  installing = true
  local was_loaded = vim._ts_has_language and vim._ts_has_language("lf")
  local target = M.parser_path()
  local tmp = ("%s.%s.tmp"):format(target, util.random_hex(6) or vim.fn.getpid()) -- (one per install)

  local function done(err, note, fallback)
    installing = false
    os.remove(tmp)
    local ok = err == nil
    if ok then
      util.write_file(stamp_path(), (fallback and "fallback:" or "") .. M.expected_stamp())
      cleanup_legacy()
      local msg = "Lingua Franca parser installed" .. (note and (" (" .. note .. ")") or "") .. "."
      if was_loaded then
        msg = msg .. " Restart Neovim to load the new parser."
      end
      util.notify(msg)
      if not was_loaded then
        activate()
      end
    else
      util.error("Installing the Lingua Franca parser failed: " .. err)
    end
    local ws = waiters
    waiters = {}
    for _, w in ipairs(ws) do
      w(ok)
    end
  end

  local function commit(note, fallback, src)
    local ok, err = util.replace(src or tmp, target)
    if not ok then
      return done(("could not write %s: %s"):format(target, err))
    end
    done(nil, note, fallback)
  end

  util.notify("Installing the Lingua Franca tree-sitter parser ...")
  if opts.compile then
    return compile(tmp, function(cerr)
      if cerr then
        return done(cerr)
      end
      commit("compiled")
    end)
  end
  download(tmp, function(derr, matches)
    if not derr and matches then
      return commit("pre-built")
    end
    -- Compile next to the downloaded binary, which stays the fallback.
    local built = tmp .. ".cc"
    compile(built, function(cerr)
      if not cerr then
        os.remove(tmp)
        return commit("compiled", nil, built)
      end
      os.remove(built)
      if not derr then
        -- Pre-built binary from a different grammar revision: better than nothing.
        return commit("pre-built for another plugin version, " .. cerr, true)
      end
      done(derr .. "; " .. cerr)
    end)
  end)
end

function M.uninstall()
  local removed = os.remove(M.parser_path())
  os.remove(stamp_path())
  cleanup_legacy()
  util.notify(removed and "Lingua Franca parser removed (restart Neovim to unload it)." or "Parser was not installed.")
end

--- Load the parser (from our install location first) and start highlighting.
---@param bufnr integer
---@return boolean started
function M.start(bufnr)
  local path = M.parser_path()
  local ok = pcall(vim.treesitter.language.add, "lf", util.exists(path) and { path = path } or nil)
  if not ok then
    return false
  end
  return pcall(vim.treesitter.start, bufnr, "lf")
end

--- Called for every LF buffer: start highlighting, installing the parser if needed.
---@param bufnr integer
function M.attach(bufnr)
  local auto = require("lf.config").syntax.auto_install
  if M.is_current() or is_fallback() or not auto then
    if not M.start(bufnr) and auto then
      M.install({ on_done = function() end })
    end
    return
  end
  -- Missing or outdated: start with what we have (if anything) and refresh in the background.
  M.start(bufnr)
  M.install({ on_done = function() end })
end

---------------------------------------------------------------------------
-- Target language detection for injections
---------------------------------------------------------------------------

M.target_parsers = {
  c = "c",
  ccpp = "cpp",
  cpp = "cpp",
  python = "python",
  typescript = "typescript",
  rust = "rust",
}

local cache = {} ---@type table<integer, { tick: integer, lang: string|false }>

--- Name of the target declared in `bufnr` ("C", "Python", ...), if any.
---@param bufnr integer
---@return string?
function M.declared_target(bufnr)
  for _, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, 200, false)) do
    local t = line:match("^%s*target%s+([%a_][%w_]*)")
    if t then
      return t
    end
  end
end

--- Parser language used for code blocks of `bufnr`.
---@param bufnr integer
---@return string?
function M.injection_language(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local override = vim.b[bufnr].lf_target_language
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  local c = cache[bufnr]
  if not override and c and c.tick == tick then
    return c.lang or nil
  end
  local syntax = require("lf.config").syntax
  local target = override or (syntax.auto_detect_target and M.declared_target(bufnr)) or syntax.target_language
  local lang = target and (M.target_parsers[target:lower()] or target:lower()) or false
  if not override then -- (the cache holds what the buffer itself declares)
    cache[bufnr] = { tick = tick, lang = lang }
  end
  return lang or nil
end

vim.api.nvim_create_autocmd("BufWipeout", {
  group = vim.api.nvim_create_augroup("lf.treesitter", { clear = true }),
  callback = function(ev)
    cache[ev.buf] = nil
  end,
})

function M.status()
  local lines = {
    "Parser:     " .. vim.fn.fnamemodify(M.parser_path(), ":~") .. (M.is_installed() and "" or " (not installed)"),
    "Up to date: " .. (M.is_current() and "yes" or "no"),
    "Queries:    " .. vim.fn.fnamemodify(vim.fs.joinpath(util.root(), "queries", "lf"), ":~"),
    "Artifacts:  " .. (platform() or "unsupported platform"),
    "Compiler:   " .. (find_compiler() or "none"),
  }
  util.notify(table.concat(lines, "\n"))
end

return M
