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

-- The server keeps running when its input closes: it must be told to exit
-- ("shutdown", then "exit") or be stopped. On quit, Neovim 0.11 sends
-- "shutdown" but doesn't wait for the answer, so "exit" never goes out;
-- 0.12 skips servers still starting. Wait for them up to this long (they
-- exit in well under a second), then stop them.
local EXIT_TIMEOUT_MS = 3000

--- LF clients, also those still starting (get_clients leaves them out).
local function all_clients()
  return vim.lsp.get_clients({ name = M.NAME, _uninitialized = true })
end

-- A restart in progress: per old server, the buffers to start a new one for
-- once it has exited.
---@type { groups: { id: integer, root?: string, bufs: integer[] }[] }?
local restarting
local restart_gen = 0

--- Start (or reuse) the language server for `bufnr`.
---@param bufnr? integer
---@return integer? client_id
function M.start(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  if restarting and util.is_lf(bufnr) then
    -- (its project's old server is still exiting: vim.lsp.start would attach
    -- the buffer to it; the restart starts it with the others)
    local root = util.project_root(bufnr)
    for _, g in ipairs(restarting.groups) do
      if g.root == root then
        if not vim.tbl_contains(g.bufs, bufnr) then
          g.bufs[#g.bufs + 1] = bufnr
        end
        return
      end
    end
  end
  return M._start_now(bufnr)
end

--- Whether the kernel can stop the server when this Neovim dies, however
--- it dies (`kill -9` included): Linux, with util-linux's setpriv.
--- (nil: not checked yet; the tests set it to false.)
---@type boolean?
M._pdeathsig = nil

local function has_pdeathsig()
  if M._pdeathsig == nil then
    M._pdeathsig = vim.uv.os_uname().sysname == "Linux"
      and vim.fn.executable("setpriv") == 1
      and (vim.fn.system({ "setpriv", "--help" }) or ""):find("--pdeathsig", 1, true) ~= nil
  end
  return M._pdeathsig
end

--- Stop the LF servers when Neovim quits: wait for those told to shut down,
--- stop those still starting, and stop any left after EXIT_TIMEOUT_MS.
--- (Registered after vim.lsp's own exit handler, so it runs after it.)
local function on_vim_leave()
  restart_gen = restart_gen + 1 -- (no restart from here on)
  restarting = nil
  local waiting = {}
  for _, client in ipairs(all_clients()) do
    if not client:is_stopped() then
      if client.initialized then
        waiting[#waiting + 1] = client
      else
        client:stop(true) -- (can't take "shutdown" yet)
      end
    end
  end
  if #waiting == 0 then
    return
  end
  vim.wait(EXIT_TIMEOUT_MS, function()
    return vim.iter(waiting):all(function(c)
      return c:is_stopped()
    end)
  end, 10)
  for _, client in ipairs(waiting) do
    if not client:is_stopped() then
      client:stop(true)
    end
  end
end

local exit_handler_set = false

---@param bufnr integer
function M._start_now(bufnr)
  if not util.is_lf(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return
  end
  if vim.v.exiting ~= vim.NIL then
    return -- (e.g. a restart finishing while Neovim quits: nobody would stop it)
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

  if not exit_handler_set then
    exit_handler_set = true
    local _ = vim.lsp.get_clients -- (loads vim.lsp, whose exit handler must come first)
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = vim.api.nvim_create_augroup("lf.lsp.exit", { clear = true }),
      desc = "lf.nvim: stop the Lingua Franca language servers",
      callback = on_vim_leave,
    })
  end

  local cmd = {}
  if has_pdeathsig() then
    -- the kernel sends the server SIGTERM when this Neovim dies (a wrapper
    -- script as java_cmd must exec java for this to reach it)
    cmd = { "setpriv", "--pdeathsig", "TERM", "--" }
  end
  cmd[#cmd + 1] = config.lsp.java_cmd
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
    exit_timeout = EXIT_TIMEOUT_MS,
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
  restart_gen = restart_gen + 1 -- (cancels a restart waiting for old servers)
  restarting = nil
  local legacy = vim.fn.has("nvim-0.12") == 0
  for _, client in ipairs(all_clients()) do
    client:stop()
    if legacy then
      -- (Neovim 0.11 never escalates a "shutdown" that isn't answered)
      local id = client.id
      vim.defer_fn(function()
        local c = vim.lsp.get_client_by_id(id)
        if c and not c:is_stopped() then
          c:stop(true)
        end
      end, EXIT_TIMEOUT_MS)
    end
  end
end

local RESTART_POLL_MS = 50
local RESTART_TIMEOUT_MS = 10000

--- Stop the servers and start new ones for their buffers, each project once
--- its old server has exited (vim.lsp.start would attach to an exiting one).
function M.restart()
  restart_gen = restart_gen + 1
  local gen = restart_gen
  local groups = {}
  for _, client in ipairs(all_clients()) do
    local g = { id = client.id, root = client.root_dir, bufs = {} }
    for b in pairs(client.attached_buffers) do
      g.bufs[#g.bufs + 1] = b
    end
    groups[#groups + 1] = g
    client:stop(true)
  end
  M._warned = false
  if #groups == 0 then
    restarting = nil
    if util.is_lf(0) then
      M._start_now(vim.api.nvim_get_current_buf())
    end
    return
  end
  restarting = { groups = groups }
  local started, waited = {}, 0
  local function poll()
    if gen ~= restart_gen then
      return -- :LFStop or another :LFRestart since
    end
    local left = {}
    for _, g in ipairs(restarting.groups) do
      if vim.lsp.get_client_by_id(g.id) then
        left[#left + 1] = g
      else
        for _, b in ipairs(g.bufs) do
          if not started[b] and vim.api.nvim_buf_is_valid(b) then
            started[b] = true
            M._start_now(b)
          end
        end
      end
    end
    restarting.groups = left
    if #left == 0 then
      restarting = nil
      return
    end
    if waited >= RESTART_TIMEOUT_MS then
      restarting = nil
      local roots = vim.tbl_map(function(g)
        return vim.fn.fnamemodify(g.root or "?", ":~")
      end, left)
      return util.warn(
        ("The Lingua Franca language server of %s has not exited after %d s; run :LFRestart again."):format(
          table.concat(roots, ", "),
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
