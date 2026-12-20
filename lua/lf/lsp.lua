---@mod lf.lsp Lingua Franca language server client

local config = require("lf.config")
local util = require("lf.util")

local M = {}

M.NAME = "lf_ls"

--- Locate the language server jar.
--- Order: lsp.jar_path, $LF_LSP_JAR, :LFLspInstall location, common build locations.
---@return string? path, string? source
function M.find_jar()
  local function first(pattern)
    if not pattern or pattern == "" then
      return nil
    end
    -- glob() expands ~ and $VARS itself; expand() first would join several
    -- matches into one newline-separated name.
    local matches = vim.fn.glob(pattern, false, true)
    return util.newest_jar(matches)
  end
  local candidates = {
    { config.lsp.jar_path, "lsp.jar_path" },
    { vim.env.LF_LSP_JAR, "$LF_LSP_JAR" },
    { vim.fs.joinpath(require("lf.lsp_install").install_dir(), "lsp-*-all.jar"), ":LFLspInstall" },
    { "~/lingua-franca/lsp/build/libs/lsp-*-all.jar", "~/lingua-franca" },
  }
  for _, c in ipairs(candidates) do
    local jar = first(c[1])
    if jar then
      return jar, c[2]
    end
  end
end

local function capabilities()
  local caps = vim.lsp.protocol.make_client_capabilities()
  caps.experimental = vim.tbl_deep_extend("force", caps.experimental or {}, {
    linguaFranca = { ast = true, build = true, diagram = true, libraryReactors = true },
  })
  if config.lsp.capabilities then
    caps = vim.tbl_deep_extend("force", caps, config.lsp.capabilities)
  end
  return caps
end

local severity = { error = vim.log.levels.ERROR, warn = vim.log.levels.WARN, info = vim.log.levels.INFO }

---@type table<string, lsp.Handler>
local handlers = {
  ["window/showMessage"] = function(_, result)
    -- LSP MessageType: 1 Error, 2 Warning, 3 Info, 4 Log
    local level = ({ vim.log.levels.ERROR, vim.log.levels.WARN, vim.log.levels.INFO, vim.log.levels.DEBUG })[result.type]
      or vim.log.levels.INFO
    if level >= config.lsp.message_level then
      util.notify(result.message, level)
    end
  end,

  -- KLighD: general/sendMessage(message, type)
  ["general/sendMessage"] = function(_, params)
    local msg, kind = params[1], params[2]
    if type(msg) == "string" then
      util.notify(msg, severity[kind] or vim.log.levels.INFO)
    end
  end,

  -- KLighD interactive layout writes constraints back into the source.
  ["general/replaceContentInFile"] = function(_, params, ctx)
    local uri, content, range = params[1], params[2], params[3]
    local client = vim.lsp.get_client_by_id(ctx.client_id)
    local bufnr = vim.uri_to_bufnr(uri)
    vim.fn.bufload(bufnr)
    vim.lsp.util.apply_text_edits(
      { { range = range, newText = content } },
      bufnr,
      client and client.offset_encoding or "utf-16"
    )
  end,

  ["diagram/accept"] = function(_, message)
    require("lf.diagram").on_server_action(message)
  end,

  ["diagram/openInTextEditor"] = function(_, message)
    require("lf.diagram").on_open_in_editor(message)
  end,

  ["notify/sendLibraryReactors"] = function() end,
}

--- Start (or reuse) the language server for `bufnr`.
---@param bufnr? integer
---@return integer? client_id
function M.start(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not util.is_lf(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return
  end
  local jar = M.find_jar()
  if not jar then
    if not M._warned then
      M._warned = true
      util.warn(
        "Lingua Franca language server not found.\n"
          .. "Run :LFLspInstall, set `lsp.jar_path`, or disable it with `lsp = { enabled = false }`."
      )
    end
    return
  end
  if vim.fn.executable(config.lsp.java_cmd) == 0 then
    if not M._warned then
      M._warned = true
      util.error(("Java executable `%s` not found (Java 17+ is required)."):format(config.lsp.java_cmd))
    end
    return
  end

  local cmd = { config.lsp.java_cmd }
  vim.list_extend(cmd, config.lsp.java_args or {})
  vim.list_extend(cmd, { "-jar", jar })

  local root = util.project_root(bufnr)
  return vim.lsp.start({
    name = M.NAME,
    cmd = cmd,
    root_dir = root,
    workspace_folders = root and { { uri = vim.uri_from_fname(root), name = root } } or nil,
    capabilities = capabilities(),
    settings = config.lsp.settings,
    handlers = handlers,
    on_attach = config.lsp.on_attach,
    on_exit = vim.schedule_wrap(function(code, _, client_id)
      require("lf.build").on_client_exit(client_id)
      if package.loaded["lf.diagram"] then
        require("lf.diagram").on_client_exit(client_id)
      end
      if code ~= 0 and code ~= 143 then
        util.warn(("Lingua Franca language server exited with code %d (see :LspLog)."):format(code))
      end
    end),
  }, { bufnr = bufnr })
end

---@param bufnr? integer
---@return vim.lsp.Client?
function M.get_client(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local clients = vim.lsp.get_clients({ bufnr = bufnr, name = M.NAME })
  if clients[1] then
    return clients[1]
  end
  -- Fall back to any running LF server (e.g. when called from a non-LF buffer).
  return vim.lsp.get_clients({ name = M.NAME })[1]
end

--- Like get_client() but tells the user when the server is not running.
---@param bufnr? integer
---@return vim.lsp.Client?
function M.require_client(bufnr)
  local client = M.get_client(bufnr)
  if not client then
    util.error("Lingua Franca language server is not running (see :checkhealth lf).")
  end
  return client
end

function M.stop()
  for _, client in ipairs(vim.lsp.get_clients({ name = M.NAME })) do
    client:stop()
  end
end

local RESTART_POLL_MS = 50
local RESTART_TIMEOUT_MS = 10000

--- Stop the servers and start new ones for their buffers once the old ones
--- are gone (vim.lsp.start would attach to a server that is still exiting).
function M.restart()
  local bufs, seen, old = {}, {}, {}
  for _, client in ipairs(vim.lsp.get_clients({ name = M.NAME })) do
    old[client.id] = true
    for b in pairs(client.attached_buffers) do
      if not seen[b] then
        seen[b] = true
        bufs[#bufs + 1] = b
      end
    end
    client:stop(true)
  end
  M._warned = false
  if #bufs == 0 and util.is_lf(0) then
    bufs = { vim.api.nvim_get_current_buf() }
  end
  local function start()
    for _, b in ipairs(bufs) do
      if vim.api.nvim_buf_is_valid(b) then
        M.start(b)
      end
    end
  end
  local function exiting()
    return vim.iter(vim.lsp.get_clients({ name = M.NAME })):any(function(c)
      return old[c.id]
    end)
  end
  local waited = 0
  local function poll()
    if not exiting() then
      return start()
    end
    if waited >= RESTART_TIMEOUT_MS then
      return util.warn(
        ("The old Lingua Franca language server has not exited after %d s; try :LFRestart again."):format(
          RESTART_TIMEOUT_MS / 1000
        )
      )
    end
    waited = waited + RESTART_POLL_MS
    vim.defer_fn(poll, RESTART_POLL_MS)
  end
  poll()
end

return M
