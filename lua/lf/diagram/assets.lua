---@mod lf.diagram.assets Locate, download or build the browser diagram viewer

local util = require("lf.util")

local M = {}

--- Files whose content identifies a viewer build. CI computes the same hash:
---   (cd html && cat package.json package-lock.json webpack.config.js tsconfig.json \
---     src/index.html src/main.ts src/diagram-connection.ts | sha256sum)
M.STAMP_FILES = {
  "package.json",
  "package-lock.json",
  "webpack.config.js",
  "tsconfig.json",
  "src/index.html",
  "src/main.ts",
  "src/diagram-connection.ts",
}

local function html_dir()
  return vim.fs.joinpath(util.root(), "html")
end

local expected ---@type string?
function M.expected_stamp()
  if not expected then
    local dir = html_dir()
    expected = util.hash_files(vim.tbl_map(function(f)
      return vim.fs.joinpath(dir, f)
    end, M.STAMP_FILES))
  end
  return expected
end

local function stamp_of(dir)
  local s = util.read_file(vim.fs.joinpath(dir, ".stamp"))
  return s and vim.trim(s) or nil
end

local function complete(dir)
  return util.exists(vim.fs.joinpath(dir, "index.html")) and util.exists(vim.fs.joinpath(dir, "bundle.js"))
end

function M.local_dir()
  return vim.fs.joinpath(html_dir(), "dist")
end

function M.download_dir()
  return util.data_dir("diagram")
end

--- Directory with an up-to-date viewer, if any.
---@return string? dir, boolean? current
function M.find()
  local want = M.expected_stamp()
  local fallback
  for _, dir in ipairs({ M.local_dir(), M.download_dir() }) do
    if complete(dir) then
      if stamp_of(dir) == want then
        return dir, true
      end
      fallback = fallback or dir
    end
  end
  return fallback, false
end

---@param cb fun(err?: string)
function M.build(cb)
  if vim.fn.executable("npm") == 0 then
    return cb("npm is not installed")
  end
  local dir = html_dir()
  util.notify("Building the diagram viewer (npm ci && npm run build), this can take a minute ...")
  util.run({ "npm", "ci", "--no-audit", "--no-fund" }, { cwd = dir }, function(res)
    if res.code ~= 0 then
      return cb("npm ci failed:\n" .. (res.stderr or ""))
    end
    util.run({ "npm", "run", "build" }, { cwd = dir }, function(res2)
      if res2.code ~= 0 then
        return cb("npm run build failed:\n" .. (res2.stderr or res2.stdout or ""))
      end
      util.write_file(vim.fs.joinpath(M.local_dir(), ".stamp"), M.expected_stamp())
      cb()
    end)
  end)
end

---@param cb fun(err?: string, current?: boolean)
function M.download(cb)
  local dir = M.download_dir()
  -- (names of their own: another Neovim may be updating the viewer too)
  local id = util.random_hex(6) or tostring(vim.fn.getpid())
  local archive = vim.fs.joinpath(vim.fn.stdpath("cache"), ("lf-diagram-viewer.%s.tar.gz"):format(id))
  util.download(util.ARTIFACTS_URL .. "/diagram-viewer.tar.gz", archive, function(err)
    if err then
      return cb(err)
    end
    local staging = ("%s.%s.new"):format(dir, id)
    vim.fn.delete(staging, "rf")
    vim.fn.mkdir(staging, "p")
    util.run({ "tar", "-xzf", archive, "-C", staging }, {}, function(res)
      os.remove(archive)
      if res.code ~= 0 or not complete(staging) then
        vim.fn.delete(staging, "rf")
        return cb("could not extract the diagram viewer archive")
      end
      vim.fn.delete(dir, "rf")
      local ok, rerr = util.replace(staging, dir)
      if not ok then
        -- (fine if another Neovim just put the same viewer there)
        local staged = stamp_of(staging)
        vim.fn.delete(staging, "rf")
        if not (staged and complete(dir) and stamp_of(dir) == staged) then
          return cb(("could not install the diagram viewer in %s: %s"):format(dir, rerr))
        end
      end
      cb(nil, stamp_of(dir) == M.expected_stamp())
    end)
  end)
end

local pending ---@type fun(dir?: string)[]?

--- Make sure a viewer matching this plugin version is available; calls
--- `cb(dir)` (dir is nil on failure). A viewer from another version is
--- replaced first, not used meanwhile: the page and Neovim must speak the
--- same protocol (a viewer from before the secret path can't connect).
---@param opts { force?: boolean }
---@param cb fun(dir?: string)
function M.ensure(opts, cb)
  local dir, current = M.find()
  if dir and current and not opts.force then
    return cb(dir)
  end
  local outdated = not opts.force and dir or nil
  if outdated then
    util.notify("Updating the diagram viewer for this plugin version ...")
  end
  if pending then
    table.insert(pending, cb)
    return
  end
  pending = { cb }
  local function finish(d, err)
    local waiters = pending or {}
    pending = nil
    if err then
      util.error("Diagram viewer unavailable: " .. err)
    end
    for _, w in ipairs(waiters) do
      w(d)
    end
  end
  M.download(function(derr, ok)
    if not derr and ok then
      return finish(M.download_dir())
    end
    M.build(function(berr)
      if not berr then
        return finish(M.local_dir())
      end
      if not derr then
        util.warn("Using a pre-built diagram viewer that may not match this plugin version (" .. berr .. ").")
        return finish(M.download_dir())
      end
      if outdated then
        util.warn(
          ("Could not update the diagram viewer (%s; %s); using the installed one, which may not connect."):format(
            derr,
            berr
          )
        )
        return finish(outdated)
      end
      finish(nil, derr .. "; " .. berr)
    end)
  end)
end

return M
