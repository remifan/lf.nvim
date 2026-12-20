---@mod lf.build Build, run, validate and cancel through the language server

local config = require("lf.config")
local lsp = require("lf.lsp")
local util = require("lf.util")

local M = {}

---@class lf.BuildState
---@field client_id integer
---@field kind "build"|"run"
---@field file string
---@field token? integer|string  progress token announced by the server

---@type lf.BuildState?
M.active = nil

--- Target properties that can be overridden from the command line.
M.properties = {
  "auth", "build", "build-type", "cmake", "cmake-include", "compiler", "compiler-flags",
  "docker", "export-dependency-graph", "export-to-yaml", "fast", "files", "keepalive",
  "logging", "no-compile", "no-runtime-validation", "protobufs", "runtime-version",
  "rust-include", "scheduler", "single-file-project", "single-threaded", "timeout",
  "tracing", "workers",
}

local function coerce(v)
  if v == "true" or v == "false" then
    return v == "true"
  end
  return tonumber(v) or v
end

--- Turn `key=value` words (or a raw JSON object) into the JSON string expected
--- by the server (`{"properties": {...}}`, the format consumed by lfc --json).
---@param args? string[]
---@return string? json, string? err
function M.encode_args(args)
  if not args or #args == 0 then
    return ""
  end
  local joined = table.concat(args, " ")
  if joined:match("^%s*{") then
    local ok, decoded = pcall(vim.json.decode, joined)
    if not ok or type(decoded) ~= "table" then
      return nil, "invalid JSON: " .. joined
    end
    return joined
  end
  local props = {}
  for _, word in ipairs(args) do
    local k, v = word:match("^([%w%-_]+)=(.*)$")
    if k then
      props[k] = coerce(v)
    elseif word:match("^[%w%-_]+$") then
      props[word] = true
    else
      return nil, "expected key=value, got: " .. word
    end
  end
  return vim.json.encode({ properties = props })
end

--- Command-line completion for :LFBuild / :LFRun
function M.complete(arglead)
  local items = {}
  for _, p in ipairs(M.properties) do
    if vim.startswith(p, arglead) then
      items[#items + 1] = p .. "="
    end
  end
  return items
end

--- Prepare a build request for the current buffer.
---@return vim.lsp.Client?, table?
local function prepare(args)
  local bufnr = vim.api.nvim_get_current_buf()
  if not util.is_lf(bufnr) then
    util.warn("Not a Lingua Franca buffer.")
    return
  end
  if M.active then
    util.warn("A build is already running (:LFCancel to stop it).")
    return
  end
  local client = lsp.require_client(bufnr)
  if not client then
    return
  end
  local json, err = M.encode_args(args)
  if not json then
    util.error(err)
    return
  end
  if config.build.save and vim.bo[bufnr].modified then
    vim.cmd("silent update")
  end
  return client, { uri = vim.uri_from_bufnr(bufnr), json = json }
end

--- Collect build diagnostics from the language server into the quickfix list.
---@return integer errors
local function report_diagnostics(client)
  local ns = vim.lsp.diagnostic.get_namespace(client.id)
  local diags = vim.diagnostic.get(nil, { namespace = ns, severity = { min = vim.diagnostic.severity.WARN } })
  local errors = 0
  for _, d in ipairs(diags) do
    if d.severity == vim.diagnostic.severity.ERROR then
      errors = errors + 1
    end
  end
  if config.build.open_quickfix then
    vim.fn.setqflist({}, " ", { title = "LF build", items = vim.diagnostic.toqflist(diags) })
    if errors > 0 then
      vim.cmd("botright copen")
    end
  end
  return errors
end

local function finish()
  M.active = nil
  if config.build.progress == "echo" then
    vim.api.nvim_echo({ { "" } }, false, {})
  end
end

--- Send a build request; `on_result` runs only for the build still tracked
--- (a server that exits drops its pending replies: on_client_exit ends it).
---@param client vim.lsp.Client
---@param method string
---@param params table
---@param active table
---@param on_result fun(err?: table, result: any)
local function request(client, method, params, active, on_result)
  M.active = active
  local ok = client:request(method, params, function(err, result)
    if M.active ~= active then
      return
    end
    finish()
    on_result(err, result)
  end)
  if not ok then
    finish()
    util.error("The Lingua Franca language server is not running; the build was not started.")
  end
end

--- The language server exited: a build it was running is over.
---@param client_id integer
function M.on_client_exit(client_id)
  if M.active and M.active.client_id == client_id then
    local file = M.active.file
    finish()
    util.warn(("The language server stopped; the build of %s was interrupted."):format(file))
  end
end

---@param args? string[]  target property overrides, e.g. { "build-type=Release" }
function M.build(args)
  local client, params = prepare(args)
  if not client then
    return
  end
  local file = vim.fs.basename(vim.uri_to_fname(params.uri))
  request(client, "generator/build", params, { client_id = client.id, kind = "build", file = file }, function(err, result)
    if err then
      return util.error("Build failed: " .. err.message)
    end
    local errors = report_diagnostics(client)
    local msg = type(result) == "string" and result ~= "" and result or ("Built " .. file)
    util.notify(msg, errors > 0 and vim.log.levels.ERROR or vim.log.levels.INFO)
  end)
end

M._term = nil ---@type integer?

--- Run a command in a (reused) terminal split.
---@param cwd string
---@param argv string[]
function M.run_in_terminal(cwd, argv)
  if M._term and vim.api.nvim_buf_is_valid(M._term) then
    vim.api.nvim_buf_delete(M._term, { force = true })
  end
  local prev = vim.api.nvim_get_current_win()
  vim.cmd(config.build.run_split)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_win_set_buf(0, buf)
  vim.fn.jobstart(argv, { term = true, cwd = cwd })
  M._term = buf
  vim.api.nvim_buf_set_name(buf, ("lf-run://%s"):format(table.concat(argv, " ")))
  vim.cmd("normal! G")
  vim.api.nvim_set_current_win(prev)
end

---@param args? string[]
function M.run(args)
  local client, params = prepare(args)
  if not client then
    return
  end
  local file = vim.fs.basename(vim.uri_to_fname(params.uri))
  request(client, "generator/buildAndRun", params, { client_id = client.id, kind = "run", file = file }, function(err, result)
    if err then
      return util.error("Build failed: " .. err.message)
    end
    local errors = report_diagnostics(client)
    -- result: { cwd, program, args... } or null when the build did not complete
    if type(result) ~= "table" or #result < 2 then
      return util.error(("Build of %s failed%s."):format(file, errors > 0 and " (see quickfix)" or ""))
    end
    local cwd = table.remove(result, 1)
    M.run_in_terminal(cwd, result)
  end)
end

--- Fast validation (code generation without full compilation).
---@param bufnr? integer
function M.validate(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local client = lsp.get_client(bufnr)
  if not client or not util.is_lf(bufnr) then
    return
  end
  client:notify("generator/partialBuild", { uri = vim.uri_from_bufnr(bufnr), json = "" })
end

function M.cancel()
  local active = M.active
  if not active then
    return util.notify("No build in progress.")
  end
  local client = vim.lsp.get_client_by_id(active.client_id)
  if not client or client:is_stopped() then
    finish()
    return util.notify(("The language server has stopped; the build of %s is no longer running."):format(active.file))
  end
  if active.token ~= nil then
    client:notify("window/workDoneProgress/cancel", { token = active.token })
    util.notify(("Cancelling build of %s..."):format(active.file))
  else
    util.warn("The server has not reported a cancellable build yet.")
  end
end

local titles = {} ---@type table<integer|string, string>

--- Track `$/progress` of builds (for cancellation and display).
function M.on_progress(ev)
  local client = vim.lsp.get_client_by_id(ev.data.client_id)
  if not client or client.name ~= lsp.NAME then
    return
  end
  local params = ev.data.params
  local value = params.value or {}
  if value.kind == "begin" and M.active and M.active.client_id == client.id and value.cancellable then
    M.active.token = params.token
  end
  local mode = config.build.progress
  if not mode then
    return
  end
  if value.kind == "begin" then
    titles[params.token] = value.title
  end
  local title = titles[params.token] or ""
  if value.kind == "end" then
    titles[params.token] = nil
  end
  local text = table.concat(
    vim.tbl_filter(function(s)
      return s ~= ""
    end, { title, value.message or "", value.percentage and (value.percentage .. "%") or "" }),
    " "
  )
  if mode == "notify" then
    if value.kind == "begin" then
      util.notify(title ~= "" and title or "Building...")
    end
  elseif value.kind ~= "end" and text ~= "" then
    vim.api.nvim_echo({ { "LF: " .. text, "Comment" } }, false, {})
  end
end

return M
