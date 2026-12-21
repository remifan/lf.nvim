local M = {}

M.REPO = "remifan/lf.nvim"
M.ARTIFACTS_URL = "https://github.com/" .. M.REPO .. "/releases/download/artifacts"

---@param msg string
---@param level? integer
function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "lf.nvim" })
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.error(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

local root ---@type string?
--- Absolute path of the plugin checkout.
function M.root()
  if not root then
    local source = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")
    root = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(source))))
  end
  return root
end

--- Directory for files downloaded/built by the plugin.
---@param sub? string
function M.data_dir(sub)
  local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "lf.nvim", sub)
  vim.fn.mkdir(dir, "p")
  return dir
end

--- Run a command asynchronously; `on_exit` is called in the main loop.
---@param cmd string[]
---@param opts? vim.SystemOpts
---@param on_exit fun(res: vim.SystemCompleted)
function M.run(cmd, opts, on_exit)
  local ok, err = pcall(vim.system, cmd, opts or {}, vim.schedule_wrap(on_exit))
  if not ok then
    vim.schedule(function()
      on_exit({ code = -1, signal = 0, stdout = "", stderr = tostring(err) })
    end)
  end
end

--- `n` random bytes from the system's secure source, as hex; nil if none.
---@param n integer
---@return string?
function M.random_hex(n)
  local ok, rnd = pcall(vim.uv.random, n)
  if not ok or type(rnd) ~= "string" then
    return nil
  end
  return (rnd:gsub(".", function(c)
    return ("%02x"):format(c:byte())
  end))
end

--- Move `src` to `dest`, replacing `dest` (os.rename can't on Windows).
---@param src string
---@param dest string
---@return boolean ok, string? err
function M.replace(src, dest)
  local ok, err = vim.uv.fs_rename(src, dest)
  return ok == true, err
end

--- SHA-256 of a file as lowercase hex, or nil. Neovim 0.11's sha256() can't
--- take binary data (a string with NULs becomes a Blob): then an external
--- tool hashes it (without reading the file into memory first).
---@param path string
---@param cb fun(hex?: string)
function M.sha256_file(path, cb)
  if pcall(vim.fn.sha256, "a\0b") then
    local data = M.read_file(path)
    return cb(data and vim.fn.sha256(data) or nil)
  end
  local cmd, line_hex
  if vim.fn.executable("sha256sum") == 1 then
    cmd = { "sha256sum", "--", path }
  elseif vim.fn.executable("shasum") == 1 then
    cmd = { "shasum", "-a", "256", "--", path }
  elseif vim.fn.executable("certutil") == 1 then
    -- "SHA256 hash of <path>:", then the hash (spaced out on old Windows)
    cmd, line_hex = { "certutil", "-hashfile", path, "SHA256" }, true
  else
    return cb(nil)
  end
  M.run(cmd, { text = true }, function(res)
    local out = res.code == 0 and res.stdout or ""
    if not line_hex then
      local hex = out:match("^\\?(%x+)%s") -- "<hash>  <path>"
      return cb(hex and #hex == 64 and hex:lower() or nil)
    end
    for line in out:gmatch("[^\r\n]+") do
      local hex = line:gsub("%s", "")
      if #hex == 64 and hex:match("^%x+$") then
        return cb(hex:lower())
      end
    end
    cb(nil)
  end)
end

--- Download `url` to `dest` atomically (via a temporary file), checked
--- against the SHA-256 published next to it (`<url>.sha256`, by CI).
---@param url string
---@param dest string
---@param cb fun(err?: string)
function M.download(url, dest, cb)
  if vim.fn.executable("curl") == 0 then
    return cb("curl is not installed")
  end
  M.run({ "curl", "-fsSL", "--retry", "2", url .. ".sha256" }, { text = true }, function(sres)
    if sres.code ~= 0 then
      return cb(("download of %s.sha256 failed: %s"):format(url, vim.trim(sres.stderr or "")))
    end
    local want = (sres.stdout or ""):match("^%s*(%x+)%s*$")
    if not want or #want ~= 64 then
      return cb(("no valid checksum published for %s"):format(url))
    end
    -- (a name of its own: another Neovim may be downloading the same file)
    local tmp = ("%s.%s.part"):format(dest, M.random_hex(6) or vim.fn.getpid())
    vim.fn.mkdir(vim.fs.dirname(dest), "p")
    M.run({ "curl", "-fsSL", "--retry", "2", "-o", tmp, url }, {}, function(res)
      if res.code ~= 0 then
        os.remove(tmp)
        return cb(("download of %s failed: %s"):format(url, vim.trim(res.stderr or "")))
      end
      M.sha256_file(tmp, function(got)
        if got ~= want:lower() then
          os.remove(tmp)
          return cb(
            got and ("%s does not match its published checksum (the release may be updating: try again in a few minutes)"):format(url)
              or ("cannot compute the checksum of %s (no sha256sum, shasum or certutil)"):format(url)
          )
        end
        local ok, err = M.replace(tmp, dest)
        if not ok then
          os.remove(tmp)
        end
        cb(not ok and err or nil)
      end)
    end)
  end)
end

---@param path string
---@return string?
function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

---@param path string
---@param data string
---@return boolean
function M.write_file(path, data)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  local f = io.open(path, "wb")
  if not f then
    return false
  end
  f:write(data)
  f:close()
  return true
end

function M.exists(path)
  return vim.uv.fs_stat(path) ~= nil
end

--- Whether `path` is the directory `dir` or inside it (links resolved; both
--- must exist). Compares whole path components: /a/b-c is not inside /a/b.
---@param path string
---@param dir string
---@return boolean
function M.is_inside(path, dir)
  local p, d = vim.uv.fs_realpath(path), vim.uv.fs_realpath(dir)
  if not p or not d then
    return false
  end
  p, d = vim.fs.normalize(p), vim.fs.normalize(d)
  return p == d or vim.startswith(p, d:sub(-1) == "/" and d or d .. "/")
end

--- sha256 of the concatenated content of several files, i.e. the same as
--- `cat FILES... | sha256sum` (used to match stamps published by CI).
---@param paths string[]
---@return string
function M.hash_files(paths)
  local parts = {}
  for _, p in ipairs(paths) do
    parts[#parts + 1] = M.read_file(p) or ""
  end
  -- CI hashes LF line endings; a Windows checkout may have CRLF.
  return vim.fn.sha256((table.concat(parts):gsub("\r\n", "\n")))
end

--- Extract the version of an LSP jar file name, e.g. lsp-0.13.0-all.jar -> 0.13.0
---@param path string
---@return vim.Version?
function M.jar_version(path)
  local v = vim.fs.basename(path):match("^lsp%-(.-)%-all%.jar$")
  return v and vim.version.parse(v, { strict = false }) or nil
end

--- Order jars oldest first: jars without a version before versioned ones,
--- versions by semver, ties by name. A strict order, as table.sort needs.
---@param a string
---@param b string
---@return boolean
function M.jar_older(a, b)
  local va, vb = M.jar_version(a), M.jar_version(b)
  if va and vb and va ~= vb then
    return va < vb
  end
  if (va == nil) ~= (vb == nil) then
    return va == nil
  end
  return a < b
end

--- Pick the newest jar out of a list of paths (the list is left as it is).
---@param jars string[]
---@return string?
function M.newest_jar(jars)
  local best
  for _, j in ipairs(jars) do
    if not best or M.jar_older(best, j) then
      best = j
    end
  end
  return best
end

--- Project root of an LF file: the directory holding Lingo.toml, or the parent
--- of the enclosing `src` directory (LF convention), or the VCS root.
---@param bufnr integer
---@return string?
function M.project_root(bufnr)
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local lingo = vim.fs.root(bufnr, { "Lingo.toml" })
  if lingo then
    return lingo
  end
  for dir in vim.fs.parents(name) do
    if vim.fs.basename(dir) == "src" then
      return vim.fs.dirname(dir)
    end
  end
  return vim.fs.root(bufnr, { ".git" }) or vim.fs.dirname(name)
end

--- Relative path from directory `from` to `to` (may contain `..`).
---@param from string
---@param to string
---@return string
function M.relative(from, to)
  local a = vim.split(vim.fs.normalize(from), "/", { trimempty = true })
  local b = vim.split(vim.fs.normalize(to), "/", { trimempty = true })
  local i = 1
  while a[i] and b[i] and a[i] == b[i] do
    i = i + 1
  end
  local parts = {}
  for _ = i, #a do
    parts[#parts + 1] = ".."
  end
  for j = i, #b do
    parts[#parts + 1] = b[j]
  end
  return table.concat(parts, "/")
end

--- Whether `bufnr` holds an LF file.
function M.is_lf(bufnr)
  return vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].filetype == "lf"
end

--- Open `path` (if needed) and place the cursor at an LSP position.
---@param path string
---@param pos? { line: integer, character: integer }
--- Byte column of an LSP (UTF-16) character offset in `text`.
---@param text string
---@param character integer
function M.byte_col(text, character)
  return vim.str_byteindex(text, "utf-16", math.min(character, vim.str_utfindex(text, "utf-16")), false)
end

---@return integer bufnr
function M.jump(path, pos)
  local bufnr = vim.fn.bufadd(path)
  -- Prefer a window of this tab page already showing the buffer, then the
  -- current window (not another tab page: the jump would leave this one).
  local tab = vim.api.nvim_get_current_tabpage()
  local win = vim.iter(vim.fn.win_findbuf(bufnr)):find(function(w)
    return vim.api.nvim_win_get_tabpage(w) == tab
  end)
  if win then
    vim.api.nvim_set_current_win(win)
  else
    vim.cmd.edit(vim.fn.fnameescape(path))
  end
  if pos then
    vim.bo[bufnr].buflisted = true
    local line = math.min(pos.line + 1, vim.api.nvim_buf_line_count(bufnr))
    local text = vim.api.nvim_buf_get_lines(bufnr, line - 1, line, false)[1] or ""
    local col = M.byte_col(text, pos.character)
    vim.api.nvim_win_set_cursor(0, { line, col })
    vim.cmd("normal! zv")
  end
  return bufnr
end

return M
