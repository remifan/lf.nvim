---@mod lf.diagram.chrome Headless Chrome driven over the DevTools pipe
---
--- Chrome is started with `--remote-debugging-pipe`: DevTools protocol messages
--- are NUL-terminated JSON on file descriptors 3 (commands) and 4 (replies and
--- events), so no debugging port is opened.

local config = require("lf.config")

local M = {}

local CANDIDATES = {
  "google-chrome-stable",
  "google-chrome",
  "chromium",
  "chromium-browser",
  "microsoft-edge",
  "brave-browser",
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/Applications/Chromium.app/Contents/MacOS/Chromium",
}

--- Locate a Chrome/Chromium binary (`diagram.chrome`, `$CHROME_PATH`, then common names).
---@return string?
function M.find()
  local wanted = config.diagram.chrome or vim.env.CHROME_PATH
  local list = (wanted and wanted ~= "") and { wanted } or CANDIDATES
  for _, name in ipairs(list) do
    local path = vim.fn.exepath(vim.fn.expand(name))
    if path ~= "" then
      return path
    end
  end
end

---@class lf.Chrome
---@field proc uv.uv_process_t
---@field session? string  flattened session of the page
---@field closed? boolean
local Chrome = {}
Chrome.__index = Chrome

---@class lf.chrome.Opts
---@field on_event fun(method: string, params: table)  page events (main loop)
---@field on_exit? fun(code: integer)

--- Start a headless browser.
---@param opts lf.chrome.Opts
---@return lf.Chrome? chrome, string? err
function M.launch(opts)
  local bin = M.find()
  if not bin then
    return nil, "Chrome/Chromium not found (set `diagram.chrome`)"
  end
  local uv = vim.uv
  local profile = vim.fn.tempname() .. "-lf-chrome"
  local stdin, stdout, stderr = uv.new_pipe(false), uv.new_pipe(false), uv.new_pipe(false)
  local to_chrome, from_chrome = uv.new_pipe(false), uv.new_pipe(false)
  local self = setmetatable({ next_id = 0, pending = {}, opts = opts, profile = profile }, Chrome)
  local log ---@type file*?
  local proc, pid = uv.spawn(bin, {
    args = {
      "--headless=new",
      "--remote-debugging-pipe",
      "--user-data-dir=" .. profile,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-extensions",
      "--disable-background-networking",
      "--disable-sync",
      "--hide-scrollbars",
      "--no-proxy-server",
      "--password-store=basic", -- no keyring over D-Bus (can stall the first request for 25 s)
      "--use-mock-keychain",
      "--mute-audio",
      "about:blank",
    },
    stdio = { stdin, stdout, stderr, to_chrome, from_chrome },
  }, function(code)
    for _, p in ipairs({ stdin, stdout, stderr, to_chrome, from_chrome, self.proc }) do
      if not p:is_closing() then
        p:close()
      end
    end
    if log then
      log:close()
      log = nil
    end
    self.closed = true
    vim.schedule(function()
      -- requests the browser will never answer
      local pending = self.pending
      self.pending = {}
      for _, cb in pairs(pending) do
        if cb then
          cb({ message = "the browser exited" }, nil)
        end
      end
      vim.fn.delete(profile, "rf")
      if opts.on_exit then
        opts.on_exit(code)
      end
    end)
  end)
  if not proc then
    for _, p in ipairs({ stdin, stdout, stderr, to_chrome, from_chrome }) do
      p:close()
    end
    return nil, ("cannot start %s: %s"):format(bin, tostring(pid))
  end
  self.proc, self.pipe = proc, to_chrome
  -- Browser output goes to stdpath("log")/lf-chrome.log with vim.g.lf_diagram_debug.
  log = vim.g.lf_diagram_debug and io.open(vim.fs.joinpath(vim.fn.stdpath("log"), "lf-chrome.log"), "a") or nil
  local function drain(_, data)
    if log and data then
      log:write(data)
      log:flush()
    end
  end
  stdout:read_start(drain)
  stderr:read_start(drain)
  local buf = ""
  from_chrome:read_start(function(err, chunk)
    if err or not chunk then
      return
    end
    buf = buf .. chunk
    while true do
      local nul = buf:find("\0", 1, true)
      if not nul then
        break
      end
      local text = buf:sub(1, nul - 1)
      buf = buf:sub(nul + 1)
      vim.schedule(function()
        self:_dispatch(text)
      end)
    end
  end)
  return self
end

function Chrome:_dispatch(text)
  local ok, msg = pcall(vim.json.decode, text)
  if not ok or type(msg) ~= "table" then
    return
  end
  if msg.id then
    local cb = self.pending[msg.id]
    self.pending[msg.id] = nil
    if cb then
      cb(msg.error, msg.result)
    end
  elseif msg.method and (msg.sessionId == nil or msg.sessionId == self.session) then
    self.opts.on_event(msg.method, msg.params or {})
  end
end

--- Send a DevTools command (to the page session unless `browser` is set).
---@param method string
---@param params? table
---@param cb? fun(err: table?, result: table?)
---@param browser? boolean
function Chrome:send(method, params, cb, browser)
  if self.closed or self.pipe:is_closing() then
    return cb and cb({ message = "browser closed" })
  end
  self.next_id = self.next_id + 1
  self.pending[self.next_id] = cb
  local msg = { id = self.next_id, method = method, params = params or vim.empty_dict() }
  if not browser then
    msg.sessionId = self.session
  end
  self.pipe:write(vim.json.encode(msg) .. "\0")
end

---@class lf.chrome.PageOpts
---@field size { width: integer, height: integer }  CSS pixels
---@field inject? string      JavaScript run before the page's scripts
---@field user_agent? string

--- Open `url` in a new page.
---@param url string
---@param opts lf.chrome.PageOpts
---@param cb fun(err?: string)
function Chrome:open(url, opts, cb)
  -- Each step waits for the previous reply.
  local steps = {
    { "Target.createTarget", { url = "about:blank" }, true },
    function(res)
      return { "Target.attachToTarget", { targetId = res.targetId, flatten = true }, true }
    end,
    function(res)
      self.session = res.sessionId
      return { "Page.enable" }
    end,
  }
  if opts.inject then
    steps[#steps + 1] = { "Page.addScriptToEvaluateOnNewDocument", { source = opts.inject } }
  end
  if opts.user_agent then
    steps[#steps + 1] = { "Network.setUserAgentOverride", { userAgent = opts.user_agent } }
  end
  steps[#steps + 1] = { "Emulation.setDeviceMetricsOverride", self:_metrics(opts.size) }
  steps[#steps + 1] = { "Page.navigate", { url = url } }
  local i = 0
  local function step(res)
    i = i + 1
    local s = steps[i]
    if not s then
      return cb()
    end
    if type(s) == "function" then
      s = s(res)
    end
    self:send(s[1], s[2], function(err, result)
      if err then
        return cb(("%s: %s"):format(s[1], err.message or vim.inspect(err)))
      end
      step(result)
    end, s[3])
  end
  step()
end

function Chrome:_metrics(size)
  return { width = size.width, height = size.height, deviceScaleFactor = 1, mobile = false }
end

---@param size { width: integer, height: integer }
---@param cb? fun(err: any, result: any) once the page has the new size
function Chrome:resize(size, cb)
  self:send("Emulation.setDeviceMetricsOverride", self:_metrics(size), cb)
end

--- Close the browser (killed if it does not exit promptly).
function Chrome:close()
  if self.closed then
    return
  end
  self:send("Browser.close", nil, nil, true)
  local proc = self.proc
  vim.defer_fn(function()
    if not proc:is_closing() then
      proc:kill("sigkill")
    end
  end, 1500)
end

--- Kill the browser immediately (used on exit).
function Chrome:kill()
  if not self.closed and not self.proc:is_closing() then
    self.proc:kill("sigkill")
  end
  vim.fn.delete(self.profile, "rf")
end

return M
