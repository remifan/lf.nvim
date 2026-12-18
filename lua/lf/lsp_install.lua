---@mod lf.lsp_install Download pre-built language server jars

local util = require("lf.util")

local M = {}

local API = "https://api.github.com/repos/" .. util.REPO .. "/releases/tags/artifacts"

function M.install_dir()
  local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "lf-lsp")
  vim.fn.mkdir(dir, "p")
  return dir
end

---@return string?
function M.installed()
  return util.newest_jar(vim.fn.glob(vim.fs.joinpath(M.install_dir(), "lsp-*-all.jar"), false, true))
end

--- List the jars published in the artifacts release (newest first).
---@param cb fun(jars?: string[], err?: string)
function M.available(cb)
  if vim.fn.executable("curl") == 0 then
    return cb(nil, "curl is not installed")
  end
  util.run({ "curl", "-fsSL", "-H", "Accept: application/vnd.github+json", API }, {}, function(res)
    if res.code ~= 0 then
      return cb(nil, "could not query GitHub: " .. vim.trim(res.stderr or ""))
    end
    local ok, release = pcall(vim.json.decode, res.stdout)
    if not ok or type(release) ~= "table" then
      return cb(nil, "unexpected response from GitHub")
    end
    local jars = {}
    for _, asset in ipairs(release.assets or {}) do
      if asset.name:match("^lsp%-.+%-all%.jar$") then
        jars[#jars + 1] = asset.name
      end
    end
    if #jars == 0 then
      return cb(nil, "no language server jars published")
    end
    table.sort(jars, function(a, b)
      return util.newest_jar({ a, b }) == a
    end)
    cb(jars)
  end)
end

local function download(name)
  local dir = M.install_dir()
  local dest = vim.fs.joinpath(dir, name)
  util.notify(("Downloading %s ..."):format(name))
  util.download(util.ARTIFACTS_URL .. "/" .. name, dest, function(err)
    if err then
      return util.error(err)
    end
    local f = io.open(dest, "rb")
    local magic = f and f:read(2)
    if f then
      f:close()
    end
    if magic ~= "PK" then
      os.remove(dest)
      return util.error("Downloaded file is not a jar: " .. name)
    end
    -- Keep a single jar so the selection is unambiguous.
    for _, old in ipairs(vim.fn.glob(vim.fs.joinpath(dir, "lsp-*-all.jar"), false, true)) do
      if vim.fs.basename(old) ~= name then
        os.remove(old)
      end
    end
    util.notify("Installed " .. vim.fn.fnamemodify(dest, ":~"))
    local lsp = require("lf.lsp")
    lsp._warned = false
    if lsp.get_client() then
      lsp.restart()
    elseif util.is_lf(0) then
      lsp.start(0)
    end
  end)
end

--- Install the newest jar, a specific version (e.g. "0.12.1"), or pick one when `select` is true.
---@param opts? { version?: string, select?: boolean }
function M.install(opts)
  opts = opts or {}
  M.available(function(jars, err)
    if not jars then
      return util.error("LSP install failed: " .. err)
    end
    if opts.version and opts.version ~= "" then
      local want = ("lsp-%s-all.jar"):format(opts.version:gsub("^v", ""))
      if not vim.tbl_contains(jars, want) then
        return util.error(("Version %s is not available. Available: %s"):format(opts.version, table.concat(jars, ", ")))
      end
      return download(want)
    end
    if opts.select and #jars > 1 then
      return vim.ui.select(jars, { prompt = "Lingua Franca language server" }, function(choice)
        if choice then
          download(choice)
        end
      end)
    end
    download(jars[1])
  end)
end

function M.status()
  local lsp = require("lf.lsp")
  local jar, source = lsp.find_jar()
  local lines = {
    "Install directory: " .. vim.fn.fnamemodify(M.install_dir(), ":~"),
    "Installed jar:     " .. (M.installed() and vim.fs.basename(M.installed()) or "none"),
    "Jar in use:        " .. (jar and (vim.fn.fnamemodify(jar, ":~") .. " (" .. source .. ")") or "none"),
  }
  local client = lsp.get_client()
  lines[#lines + 1] = "Server:            " .. (client and ("running (id " .. client.id .. ")") or "not running")
  util.notify(table.concat(lines, "\n"))
end

return M
