---@mod lf.diagram Interactive KLighD diagrams in the browser or in Neovim
---
---   browser (KLighD/Sprotty) ⇄ WebSocket ⇄ Neovim (this module) ⇄ LSP (diagram/accept)
---
--- In Neovim ("split"/"float", lf.diagram.view) the browser is a headless
--- Chrome whose page is drawn in a window with the kitty graphics protocol.
---
--- Navigation is resolved by the language server itself, as in VS Code:
---   diagram → code: with the KLighD preference `diagram.shouldSelectText` it
---     answers element selections with `diagram/openInTextEditor`;
---   code → diagram: with `diagram.shouldSelectDiagram` it selects (and zooms
---     to) the element under the cursor on `textDocument/documentHighlight`.
--- Both preferences are shown as checkboxes in the viewer's sidebar ("Diagram
--- Selects Text", "Text Selects Diagram"); Neovim keeps them in sync between
--- the sidebar, the language server and `:LFDiagramSync`.

local config = require("lf.config")
local util = require("lf.util")

local M = {}

---@class lf.diagram.Viewer
---@field conn lf.ws.Conn
---@field client_id? string   Sprotty clientId of the browser tab
---@field uri? string         document shown in the tab
---@field prefs_synced? boolean  the tab shows our navigation preferences
---@field embedded? boolean    the tab is the headless page of lf.diagram.view
---@field selected? table<string, true>  ids selected in the tab, as the server sees them
---@field stale? integer       models of another file received since asking for `uri`

local state = {
  server = nil, ---@type lf.ws.Server?
  viewers = {}, ---@type table<integer, lf.diagram.Viewer>  by connection id
  uri = nil, ---@type string?  document followed by the diagrams
  token = nil, ---@type string?  secret path prefix of the viewer URL (new per server)
  lsp_client_id = nil, ---@type integer?  server the diagrams were last set up with
  jumped_to = nil, ---@type { buf: integer, row: integer, col: integer }?  last openInTextEditor target
  jumping = false, -- inside a jump from the diagram
  pending_jump = nil, ---@type uv.uv_timer_t?  jump to a file not loaded yet, after a click
  last_display = nil, ---@type string?  display used last (:LFDiagram without argument reuses it)
  reveal = nil, ---@type { bufnr: integer, params: table, at: integer }?  to select once a model arrives
  opened = nil, ---@type string?  file opened by a diagram click: entering it keeps the diagram
  augroup = nil, ---@type integer?
  prefs = nil, ---@type table<string, boolean>?  navigation preferences (see prefs())
  cursor_timer = nil, ---@type uv.uv_timer_t?
  last_sync = nil, ---@type string?  last position sent for code → diagram
}

local PREF_TEXT = "diagram.shouldSelectText" -- diagram → code
local PREF_DIAGRAM = "diagram.shouldSelectDiagram" -- code → diagram
local CURSOR_DEBOUNCE_MS = 200

local ns = vim.api.nvim_create_namespace("lf.diagram")
local FLASH_MS = 1500 -- how long the code of a clicked element stays highlighted

-- The code of a clicked element: a selection-like background that shows in
-- any colour scheme (re-linked after :colorscheme, which clears it).
local function define_highlights()
  vim.api.nvim_set_hl(0, "LfDiagramJump", { default = true, link = "Visual" })
end
define_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("lf.diagram.highlights", { clear = true }),
  callback = define_highlights,
})

--- Append a message to stdpath("log")/lf-diagram.log when vim.g.lf_diagram_debug is set.
local function trace(direction, payload)
  if not vim.g.lf_diagram_debug then
    return
  end
  local text = type(payload) == "string" and payload or vim.json.encode(payload)
  local f = io.open(vim.fs.joinpath(vim.fn.stdpath("log"), "lf-diagram.log"), "a")
  if f then
    f:write(os.date("%H:%M:%S "), direction, " ", #text > 2000 and (text:sub(1, 2000) .. "…") or text, "\n")
    f:close()
  end
end

function M.is_running()
  return state.server ~= nil
end

function M.url()
  if not state.server then
    return nil
  end
  -- The address the server listens on, not "localhost": browsers resolve
  -- that to ::1 first, and where IPv6 loopback connections are dropped
  -- rather than refused (some firewall setups), the page's WebSocket hangs
  -- there instead of falling back to 127.0.0.1.
  local host = config.diagram.host
  if host == "localhost" or host == "0.0.0.0" then
    host = "127.0.0.1"
  elseif host == "::" then
    host = "[::1]"
  elseif host:find(":", 1, true) then
    host = "[" .. host .. "]" -- IPv6 literal
  end
  return ("http://%s:%d/%s/"):format(host, state.server.port, state.token)
end

--- Secret path prefix of the viewer's URL, new for every server: anyone
--- else on this machine can reach the port, but not guess the path (the page
--- can send the language server requests). Not kept anywhere: a tab left
--- open after Neovim exits retries with it, and whoever takes the port then
--- would learn it; this way it is worthless by then.
---@return string?
function M.new_token()
  return util.random_hex(16)
end

--- The server the diagrams talk to: the one they were set up with, else the
--- one of the diagram's file (not any LF server: with two projects open that
--- could be the other project's).
local function lsp_client()
  local client = state.lsp_client_id and vim.lsp.get_client_by_id(state.lsp_client_id)
  if client and not client:is_stopped() then
    return client
  end
  local bufnr = state.uri and vim.fn.bufnr(vim.uri_to_fname(state.uri)) or -1
  return require("lf.lsp").get_client(bufnr > 0 and bufnr or nil)
end

--- Current navigation preferences; code → diagram starts from `diagram.sync_cursor`.
local function prefs()
  if not state.prefs then
    state.prefs = { [PREF_TEXT] = true, [PREF_DIAGRAM] = config.diagram.sync_cursor == true }
  end
  return state.prefs
end

---@param extra? table other KLighD preferences to send along
local function send_preferences(client, extra)
  local params = vim.tbl_extend("force", type(extra) == "table" and extra or {}, prefs())
  trace("→server preferences", params)
  client:notify("keith/preferences/setPreferences", params)
end

---@param viewer lf.diagram.Viewer
---@param action table
local function send_to_viewer(viewer, action)
  state.server:send(viewer.conn, vim.json.encode({ clientId = viewer.client_id, action = action }))
end

--- Keep `viewer.selected` in step with `elementSelected` actions either way.
---@param viewer lf.diagram.Viewer
---@param action table
local function track_selection(viewer, action)
  if action.kind ~= "elementSelected" then
    return
  end
  viewer.selected = viewer.selected or {}
  for _, id in ipairs(type(action.deselectedElementsIDs) == "table" and action.deselectedElementsIDs or {}) do
    viewer.selected[id] = nil
  end
  for _, id in ipairs(type(action.selectedElementsIDs) == "table" and action.selectedElementsIDs or {}) do
    viewer.selected[id] = true
  end
end

--- Forget the selection on the server (the tabs keep showing it). The server
--- answers only selection *changes* with a jump to code, so without this
--- clicking the element that was clicked last would do nothing.
local function clear_selections()
  local client = lsp_client()
  for _, v in pairs(state.viewers) do
    local ids = vim.tbl_keys(v.selected or {})
    if v.client_id and #ids > 0 then
      v.selected = {}
      if client then
        local msg = {
          clientId = v.client_id,
          action = { kind = "elementSelected", selectedElementsIDs = {}, deselectedElementsIDs = ids },
        }
        trace("→server (deselect)", msg)
        client:notify("diagram/accept", msg)
      end
    end
  end
end

--- Show our navigation preferences in the tab's sidebar.
---@param viewer lf.diagram.Viewer
local function push_preferences(viewer)
  if viewer.client_id then
    local p = prefs()
    send_to_viewer(viewer, {
      kind = "setPreferences",
      options = { { id = PREF_TEXT, value = p[PREF_TEXT] }, { id = PREF_DIAGRAM, value = p[PREF_DIAGRAM] } },
    })
  end
end

local setup_cursor_sync -- defined below

--- Navigation preferences changed (sidebar or :LFDiagramSync): update everything else.
---@param origin? lf.diagram.Viewer  tab the change came from
local function preferences_changed(origin)
  setup_cursor_sync()
  for _, v in pairs(state.viewers) do
    if v ~= origin then
      push_preferences(v)
    end
  end
end

--- A tab reported its preferences (on load, and whenever a sidebar checkbox changes).
--- Until a tab shows our values, its reports are its own stale defaults and are ignored.
---@param viewer lf.diagram.Viewer
---@param params table
local function on_viewer_preferences(viewer, params)
  local p = prefs()
  if viewer.prefs_synced then
    local changed = false
    for _, key in ipairs({ PREF_TEXT, PREF_DIAGRAM }) do
      if type(params[key]) == "boolean" and params[key] ~= p[key] then
        p[key] = params[key]
        changed = true
      end
    end
    if changed then
      preferences_changed(viewer)
    end
  elseif params[PREF_TEXT] == p[PREF_TEXT] and params[PREF_DIAGRAM] == p[PREF_DIAGRAM] then
    viewer.prefs_synced = true
  end
end

--- Send a Sprotty action to the page shown inside Neovim.
---@param action table
function M.send_to_embedded(action)
  for _, v in pairs(state.viewers) do
    if v.embedded and v.client_id then
      send_to_viewer(v, action)
    end
  end
end

--- Ask every open tab to request its model again (it will get `state.uri`).
local function refresh_all()
  for _, v in pairs(state.viewers) do
    if v.client_id then
      send_to_viewer(v, { kind = "lf/refresh" })
    end
  end
end

---------------------------------------------------------------------------
-- Browser → server
---------------------------------------------------------------------------

---@param conn lf.ws.Conn
---@param text string
local function on_browser_message(conn, text)
  trace("browser→", text)
  local ok, msg = pcall(vim.json.decode, text)
  local viewer = state.viewers[conn.id]
  if not ok or type(msg) ~= "table" or not viewer then
    return
  end

  -- KLighD sidebar: synthesis/layout options, actions and preferences are LSP notifications.
  if type(msg.method) == "string" then
    local client = lsp_client()
    if client and vim.startswith(msg.method, "keith/") then
      if msg.method == "keith/preferences/setPreferences" and type(msg.params) == "table" then
        on_viewer_preferences(viewer, msg.params)
        send_preferences(client, msg.params)
      else
        trace("→server " .. msg.method, msg.params)
        client:notify(msg.method, msg.params)
      end
    end
    return
  end
  if type(msg.action) ~= "table" then
    return
  end
  if type(msg.clientId) == "string" and msg.clientId ~= viewer.client_id then
    viewer.client_id = msg.clientId
    push_preferences(viewer)
  end

  local client = lsp_client()
  if not client then
    return send_to_viewer(viewer, { kind = "lf/status", level = "error", message = "Language server not running" })
  end

  local action = msg.action
  track_selection(viewer, action)
  if action.kind == "requestModel" then
    if not state.uri then
      return send_to_viewer(viewer, { kind = "lf/status", level = "error", message = "No Lingua Franca file open" })
    end
    action.options = vim.tbl_extend("force", type(action.options) == "table" and action.options or {}, {
      sourceUri = state.uri,
      needsClientLayout = false,
      needsServerLayout = true,
    })
    if viewer.uri ~= state.uri then
      viewer.stale = 0
    end
    viewer.uri = state.uri
    send_to_viewer(viewer, { kind = "lf/status", level = "info", message = vim.fs.basename(vim.uri_to_fname(state.uri)) })
  end
  client:notify("diagram/accept", msg)
end

---------------------------------------------------------------------------
-- Server → browser / editor (called from lf.lsp handlers)
---------------------------------------------------------------------------

--- `diagram/accept` notification from the language server.
--- Select (and zoom to) the diagram element at a code position, once: the
--- server does this for document highlights while "text selects diagram" is
--- on, so it is turned on for this request only.
---@param r { bufnr: integer, params: table }
local function reveal(r)
  local client = lsp_client()
  if not client or not vim.api.nvim_buf_is_valid(r.bufnr) then
    return
  end
  local on = vim.tbl_extend("force", prefs(), { [PREF_DIAGRAM] = true })
  trace("→server reveal", r.params)
  client:notify("keith/preferences/setPreferences", on)
  client:request("textDocument/documentHighlight", r.params, function()
    if not prefs()[PREF_DIAGRAM] then
      send_preferences(client)
    end
  end, r.bufnr)
end

local REVEAL_WAIT_MS = 10000 -- give up on a pending reveal after this long
local STALE_RETRIES = 3 -- requests again after a model of another file

function M.on_server_action(message)
  trace("←server", message)
  if not state.server or type(message) ~= "table" then
    return
  end
  local text = vim.json.encode(message)
  local kind = type(message.action) == "table" and message.action.kind
  -- The root of a model is its file: one for another file than the viewer
  -- asked for answers an earlier request (files switched quickly), and the
  -- answer to the last one may never come. Ask again, a few times.
  local root = (kind == "setModel" or kind == "updateModel") and message.action.newRoot
  local file = type(root) == "table" and type(root.id) == "string" and root.id:match("^file:") and vim.uri_to_fname(root.id)
  for _, v in pairs(state.viewers) do
    if v.client_id == message.clientId then
      if type(message.action) == "table" then
        track_selection(v, message.action) -- code → diagram selects too
      end
      state.server:send(v.conn, text)
      if v.embedded and root then
        require("lf.diagram.view").on_model() -- (its first picture waits for this)
      end
      if file and v.uri then
        if file ~= vim.uri_to_fname(v.uri) then
          v.stale = (v.stale or 0) + 1
          if v.stale <= STALE_RETRIES then
            trace("stale model", { got = root.id, want = v.uri })
            send_to_viewer(v, { kind = "lf/refresh" })
          end
        else
          v.stale = 0
        end
      end
    end
  end
  local r = state.reveal
  if r and (kind == "setModel" or kind == "updateModel") then
    state.reveal = nil
    if (vim.uv.hrtime() - r.at) / 1e6 < REVEAL_WAIT_MS then
      vim.defer_fn(function()
        reveal(r)
      end, 100)
    end
  end
end

--- Drop a jump still waiting for a possible double-click.
function M.cancel_pending_jump()
  local timer = state.pending_jump
  state.pending_jump = nil
  if timer and not timer:is_closing() then
    timer:stop()
    timer:close()
  end
end

--- `diagram/openInTextEditor`: the user clicked an element in the diagram.
---@param now? boolean don't wait for a double-click
function M.on_open_in_editor(message, now)
  trace("←server openInTextEditor", message)
  local loc = type(message) == "table" and message.location
  if not loc or not loc.uri then
    return
  end
  local view = require("lf.diagram.view")
  -- Opening a file makes the server rebuild the diagram, which swallows the
  -- second click of a double-click (expand/collapse): after a mouse click,
  -- open a file that isn't loaded yet once a double-click is ruled out.
  local fname = vim.uri_to_fname(loc.uri)
  M.cancel_pending_jump()
  if not now and vim.fn.bufloaded(fname) == 0 and view.clicked_recently() then
    local timer = assert(vim.uv.new_timer())
    state.pending_jump = timer
    timer:start(vim.o.mousetime, 0, vim.schedule_wrap(function()
      if state.pending_jump == timer then
        M.cancel_pending_jump()
        M.on_open_in_editor(message, true)
      end
    end))
    return
  end
  local from_view = view.is_current()
  state.jumping = true
  local ok, bufnr = pcall(function()
    if from_view then
      view.focus_code()
    end
    return util.jump(fname, loc.range and loc.range.start)
  end)
  state.jumping = false
  if not ok then
    error(bufnr)
  end
  local opened = vim.uri_from_bufnr(bufnr)
  if opened ~= state.uri then
    state.opened = opened
  end
  vim.cmd("normal! zz")
  local pos = vim.api.nvim_win_get_cursor(0)
  state.jumped_to = { buf = bufnr, row = pos[1], col = pos[2] }
  if loc.range then
    M.flash(bufnr, loc.range)
  end
  if from_view then
    view.after_jump()
  end
  clear_selections()
end

--- Briefly highlight an LSP range (the definition of a clicked element).
---@param bufnr integer
---@param range { start: { line: integer, character: integer }, ["end"]: { line: integer, character: integer } }
local flashes = {} ---@type table<integer, integer> latest flash per buffer

function M.flash(bufnr, range)
  bufnr = bufnr == 0 and vim.api.nvim_get_current_buf() or bufnr
  flashes[bufnr] = (flashes[bufnr] or 0) + 1
  local this = flashes[bufnr]
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  local s, e = range.start, range["end"] or range.start
  local last = vim.api.nvim_buf_line_count(bufnr) - 1
  for line = s.line, math.min(e.line, last) do
    local text = vim.api.nvim_buf_get_lines(bufnr, line, line + 1, false)[1] or ""
    local from = line == s.line and util.byte_col(text, s.character) or 0
    local to = line == e.line and util.byte_col(text, e.character) or #text
    if to > from then
      vim.api.nvim_buf_set_extmark(bufnr, ns, line, from, { end_col = to, hl_group = "LfDiagramJump", priority = 200 })
    end
  end
  vim.defer_fn(function()
    if this == flashes[bufnr] and vim.api.nvim_buf_is_valid(bufnr) then -- not if a newer flash took over
      vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    end
  end, FLASH_MS)
end

---@param client_id integer
function M.on_client_exit(client_id)
  if state.server and (state.lsp_client_id == nil or state.lsp_client_id == client_id) then
    for _, v in pairs(state.viewers) do
      send_to_viewer(v, { kind = "lf/status", level = "error", message = "Language server stopped" })
    end
  end
end

--- A language server attached to a buffer. A new (restarted) one gets the
--- diagram state again; the same server attaching to the next file opened
--- does not: the diagram follows that file already (BufEnter), and a second
--- refresh at the same moment makes the server's replies interleave (the
--- model can be lost, or replaced by one without layout).
---@param client vim.lsp.Client
function M.on_lsp_attach(client)
  if package.loaded["lf.diagram.view"] then
    require("lf.diagram.view").on_lsp_attach(client)
  end
  if state.server and client.id ~= state.lsp_client_id then
    state.lsp_client_id = client.id
    send_preferences(client)
    refresh_all()
  end
end

---------------------------------------------------------------------------
-- Editor → browser
---------------------------------------------------------------------------

local function follow(bufnr)
  if not util.is_lf(bufnr) or vim.api.nvim_buf_get_name(bufnr) == "" then
    return
  end
  local uri = vim.uri_from_bufnr(bufnr)
  -- A click in the diagram that opens another file (the definition of an
  -- instance, say) leaves the diagram where it is, as in VS Code: the second
  -- click of a double-click (expand) must land on the same diagram.
  if uri == state.uri or state.jumping or uri == state.opened then
    return
  end
  state.opened = nil
  state.uri = uri
  refresh_all()
  if package.loaded["lf.diagram.view"] then
    require("lf.diagram.view").set_uri(uri)
  end
end

--- Code → diagram: the server selects the element under the cursor when asked
--- for document highlights (like VS Code does on every cursor move).
local function sync_cursor(bufnr)
  if vim.tbl_isempty(state.viewers) or not util.is_lf(bufnr) or vim.api.nvim_get_current_buf() ~= bufnr then
    return
  end
  local pos, j = vim.api.nvim_win_get_cursor(0), state.jumped_to
  -- Don't echo a selection that came from the diagram back to it.
  if j and j.buf == bufnr and j.row == pos[1] and j.col == pos[2] then
    return
  end
  state.jumped_to = nil
  local key = ("%d:%d:%d:%d"):format(bufnr, vim.b[bufnr].changedtick, pos[1], pos[2])
  if key == state.last_sync then
    return
  end
  state.last_sync = key
  local client = require("lf.lsp").get_client(bufnr)
  if client then
    local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
    client:request("textDocument/documentHighlight", params, function() end, bufnr)
  end
end

local cursor_group = vim.api.nvim_create_augroup("lf.diagram.cursor", { clear = true })

--- (Un)register cursor tracking according to the preferences.
function setup_cursor_sync()
  vim.api.nvim_clear_autocmds({ group = cursor_group })
  if state.cursor_timer then
    state.cursor_timer:stop()
  end
  state.last_sync = nil
  if not (state.server and prefs()[PREF_DIAGRAM]) then
    return
  end
  state.cursor_timer = state.cursor_timer or vim.uv.new_timer()
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = cursor_group,
    callback = function(ev)
      state.cursor_timer:stop()
      state.cursor_timer:start(
        CURSOR_DEBOUNCE_MS,
        0,
        vim.schedule_wrap(function()
          sync_cursor(ev.buf)
        end)
      )
    end,
  })
end

local function setup_autocmds()
  state.augroup = vim.api.nvim_create_augroup("lf.diagram", { clear = true })
  if config.diagram.auto_update then
    vim.api.nvim_create_autocmd("BufEnter", {
      group = state.augroup,
      callback = function(ev)
        follow(ev.buf)
      end,
    })
  end
  setup_cursor_sync()
end

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------

-- Ports tried from diagram.port up, before any free port.
local PORT_TRIES = 10

---@param root string
---@param quiet? boolean  say nothing if the port is taken (the URL is not shown)
---@return boolean
local function start_server(root, quiet)
  local host = config.diagram.host == "localhost" and "127.0.0.1" or config.diagram.host
  -- (versions before this kept the token in a file: not used any more)
  os.remove(vim.fs.joinpath(vim.fn.stdpath("state"), "lf-diagram-token"))
  state.token = M.new_token()
  if not state.token then
    util.error("Cannot start the diagram server: no random source for its access token.")
    return false
  end
  local opts = {
    host = host,
    port = config.diagram.port,
    root = root,
    token = state.token,
    on_open = function(conn)
      local ua = conn.headers and conn.headers["user-agent"] or ""
      trace("viewer user-agent", ua)
      state.viewers[conn.id] = { conn = conn, embedded = ua:find(require("lf.diagram.view").UA_TAG, 1, true) ~= nil }
    end,
    on_message = on_browser_message,
    on_close = function(conn)
      local v = state.viewers[conn.id]
      state.viewers[conn.id] = nil
      local client = lsp_client()
      if v and v.client_id and client then
        client:notify("diagram/didClose", v.client_id)
      end
    end,
  }
  -- Each Neovim has its own server: the port taken (another Neovim has it),
  -- the next ones are tried, then any free port. A small range of ports to
  -- forward over SSH.
  local ws = require("lf.diagram.server")
  local base = config.diagram.port
  local server, err
  for i = 0, base == 0 and 0 or PORT_TRIES do
    opts.port = (base == 0 or i == PORT_TRIES or base + i > 65535) and 0 or base + i
    server, err = ws.start(opts)
    if server or not tostring(err):find("EADDRINUSE", 1, true) then
      break
    end
  end
  if server and server.port ~= base and base ~= 0 and not quiet then
    util.notify(("Diagram server: port %d is in use, using %d."):format(base, server.port))
  end
  if not server then
    util.error(
      ("Cannot start the diagram server on %s:%d: %s\nSet `diagram.port = 0` to use any free port."):format(
        host,
        config.diagram.port,
        err
      )
    )
    return false
  end
  state.server = server
  setup_autocmds()
  return true
end

local DISPLAYS = { browser = true, split = true, float = true }

--- Where to show the diagram: `mode`, else `diagram.display`; falls back to the
--- browser when the terminal cannot show images.
---@param mode? string
---@return "browser"|"split"|"float"?
local function display(mode)
  mode = (mode and mode ~= "") and mode or config.diagram.display or "browser"
  if not DISPLAYS[mode] then
    util.error(("Unknown diagram display %q (browser, split or float)"):format(mode))
    return nil
  end
  if mode ~= "browser" then
    local ok, why = require("lf.diagram.kitty").detect()
    if not ok then
      util.warn(("Cannot show the diagram in Neovim (%s); using the browser."):format(why))
      return "browser"
    end
  end
  return mode
end

--- For a diagram in Neovim drawn by Chrome: the browser instead if there is
--- no Chrome.
local function with_chrome(where)
  if where ~= "browser" and not require("lf.diagram.chrome").find() then
    util.warn("Chrome/Chromium not found (set `diagram.chrome`); using the browser.")
    return "browser"
  end
  return where
end

local hinted = false -- told that a newer language server draws without Chrome

--- Decide who draws a diagram in Neovim: `cb(true)` the language server,
--- `cb(false)` Chrome (see `diagram.renderer`).
---@param client vim.lsp.Client
---@param cb fun(native: boolean)
local function choose_renderer(client, cb)
  local renderer = config.diagram.renderer or "auto"
  if renderer == "chrome" then
    return cb(false)
  end
  require("lf.diagram.render").supported(client, function(yes)
    if yes then
      return cb(true)
    end
    local custom = require("lf.lsp").find_jar() ~= require("lf.lsp_install").installed()
    if renderer == "server" then
      return util.error(
        "This language server does not draw diagrams"
          .. (custom and " (only lf.nvim's jar does)." or ": update it with :LFLspInstall.")
      )
    end
    if not hinted and not custom then
      hinted = true
      util.notify("A newer language server draws diagrams without Chrome: :LFLspInstall updates it.")
    end
    cb(false)
  end)
end

--- Open the diagram of the current file (starting the viewer if needed) and
--- select the element under the cursor.
---@param mode? "browser"|"split"|"float"  default: the display used last, else `diagram.display`
function M.open(mode)
  local bufnr = vim.api.nvim_get_current_buf()
  local from_code = util.is_lf(bufnr)
  if not from_code and state.uri and vim.bo[bufnr].filetype == "lfdiagram" then
    bufnr = vim.uri_to_bufnr(state.uri) -- from the diagram window: keep its file
  end
  if not util.is_lf(bufnr) then
    return util.warn("Diagrams are available for Lingua Franca buffers only.")
  end
  local client = require("lf.lsp").require_client(bufnr)
  if not client then
    return
  end
  state.lsp_client_id = client.id
  local where = display((mode and mode ~= "") and mode or state.last_display)
  if not where then
    return
  end
  state.last_display = where
  if where ~= "browser" then
    return choose_renderer(client, function(native)
      if not native then
        return M._open_with(client, bufnr, from_code, with_chrome(where))
      end
      if not vim.api.nvim_buf_is_valid(bufnr) then
        return
      end
      state.lsp_client_id = client.id
      state.uri, state.opened = vim.uri_from_bufnr(bufnr), nil
      if not state.augroup then
        setup_autocmds() -- (follow the current file)
      end
      require("lf.diagram.view").show_native(where, client.id, state.uri)
    end)
  end
  M._open_with(client, bufnr, from_code, where)
end

--- Open the diagram (served to a browser tab, or to Chrome for the view).
---@param client vim.lsp.Client
---@param bufnr integer
---@param from_code boolean
---@param where "browser"|"split"|"float"
function M._open_with(client, bufnr, from_code, where)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    return
  end
  local uri_changed = state.uri ~= vim.uri_from_bufnr(bufnr)
  state.uri = vim.uri_from_bufnr(bufnr)
  state.opened = nil
  local target = from_code
    and { bufnr = bufnr, params = vim.lsp.util.make_position_params(0, client.offset_encoding or "utf-16"), at = vim.uv.hrtime() }
  --- Select the element under the cursor now, or once the model arrives.
  local function select_target(later)
    if target then
      if later then
        state.reveal = target
      else
        reveal(target)
      end
    end
  end

  local function show()
    send_preferences(client)
    local url = M.url()
    if where ~= "browser" then
      local view = require("lf.diagram.view")
      local loaded = view.is_running()
        and vim.iter(vim.tbl_values(state.viewers)):any(function(v)
          return v.uri == state.uri and v.client_id ~= nil
        end)
      view.show(where, url)
      if uri_changed then
        refresh_all()
      end
      return select_target(uri_changed or not loaded)
    end
    select_target(true)
    -- (the headless page of an in-Neovim diagram is not a browser tab)
    local in_browser = vim.iter(vim.tbl_values(state.viewers)):any(function(v)
      return not v.embedded
    end)
    if not in_browser then
      if config.diagram.no_browser then
        util.notify("Diagram viewer: " .. url)
      else
        -- The opener's command line is visible to other users (ps): give it a
        -- one-time link that redirects to the secret URL, not the URL itself.
        local code = util.random_hex(16)
        local link = code and state.server:add_redirect(code, ("/%s/"):format(state.token))
        local _, err = vim.ui.open(link and (url:gsub("/%x+/$", "/o/" .. code)) or url)
        if err then
          util.notify("Diagram viewer: " .. url)
        end
      end
    else
      refresh_all()
    end
  end

  if state.server then
    return show()
  end
  require("lf.diagram.assets").ensure({}, function(root)
    if root and (state.server or start_server(root, where ~= "browser")) then
      show()
    end
  end)
end

function M.close()
  M.cancel_pending_jump()
  require("lf.diagram.view").stop()
  if not state.server then
    if state.augroup then
      vim.api.nvim_del_augroup_by_id(state.augroup)
      state.augroup = nil
      setup_cursor_sync()
    end
    return
  end
  local client = lsp_client()
  for _, v in pairs(state.viewers) do
    if v.client_id and client then
      client:notify("diagram/didClose", v.client_id)
    end
  end
  state.server:close()
  state.server = nil
  state.viewers = {}
  if state.augroup then
    vim.api.nvim_del_augroup_by_id(state.augroup)
    state.augroup = nil
  end
  setup_cursor_sync()
end

--- Turn code → diagram selection on or off (toggle when `on` is nil).
---@param on? boolean
function M.set_sync(on)
  local p = prefs()
  if on == nil then
    on = not p[PREF_DIAGRAM]
  end
  if p[PREF_DIAGRAM] ~= on then
    p[PREF_DIAGRAM] = on
    preferences_changed()
    local client = state.server and lsp_client()
    if client then
      send_preferences(client)
    end
  end
  util.notify("Text selects diagram: " .. (on and "on" or "off"))
end

--- Show/hide the diagram: the window in Neovim (the page stays loaded), or the
--- whole viewer for the browser.
function M.toggle()
  local view = require("lf.diagram.view")
  if view.is_visible() then
    view.hide()
  elseif M.is_running() and (state.last_display or config.diagram.display or "browser") == "browser" and not view.is_running() then
    M.close()
  else
    M.open()
  end
end

--- Re-download (or rebuild) the browser viewer.
function M.install()
  require("lf.diagram.assets").ensure({ force = true }, function(dir)
    if dir then
      util.notify("Diagram viewer ready: " .. vim.fn.fnamemodify(dir, ":~"))
      if state.server then
        util.notify("Run :LFDiagramClose and :LFDiagram to use it.")
      end
    end
  end)
end

--- Render an SVG of the current file with `lfd` (Lingua Franca CLI tools).
---@param out? string
function M.export(out)
  local file = vim.api.nvim_buf_get_name(0)
  if not util.is_lf(0) or file == "" then
    return util.warn("Not a Lingua Franca file.")
  end
  if vim.fn.executable("lfd") == 0 then
    return util.error("`lfd` not found; install the Lingua Franca CLI tools (https://www.lf-lang.org/).")
  end
  out = vim.fn.fnamemodify((out and out ~= "") and out or vim.fn.fnamemodify(file, ":r") .. ".svg", ":p")
  local tmp = vim.fn.tempname()
  vim.fn.mkdir(tmp, "p")
  util.notify("Rendering diagram with lfd ...")
  util.run({ "lfd", file }, { cwd = tmp }, function(res)
    local svg = vim.fs.joinpath(tmp, vim.fn.fnamemodify(file, ":t:r") .. ".svg")
    if res.code ~= 0 or not util.exists(svg) then
      vim.fn.delete(tmp, "rf")
      return util.error("lfd failed:\n" .. (res.stderr ~= "" and res.stderr or res.stdout or ""))
    end
    local data = util.read_file(svg)
    vim.fn.delete(tmp, "rf")
    if data and util.write_file(out, data) then
      util.notify("Diagram written to " .. vim.fn.fnamemodify(out, ":~:."))
    else
      util.error("Could not write " .. out)
    end
  end)
end

function M.status()
  local lines = {}
  local info = package.loaded["lf.diagram.view"] and require("lf.diagram.view").info() or {}
  if info.native then
    lines[#lines + 1] = ("In Neovim: %s (%s), drawn by the language server%s"):format(
      info.mode or "-",
      info.visible and "visible" or "hidden",
      info.error and (" (last error: " .. info.error .. ")") or ""
    )
    lines[#lines + 1] = "File:   " .. (state.uri and vim.fn.fnamemodify(vim.uri_to_fname(state.uri), ":~:.") or "-")
  end
  if state.server then
    lines[#lines + 1] = "Viewer: " .. M.url()
    lines[#lines + 1] = "Tabs:   " .. vim.tbl_count(state.viewers)
    local view = require("lf.diagram.view").info()
    if view.browser then
      lines[#lines + 1] = ("In Neovim: %s (%s)"):format(view.mode or "-", view.visible and "visible" or "hidden")
    end
    lines[#lines + 1] = "File:   " .. (state.uri and vim.fn.fnamemodify(vim.uri_to_fname(state.uri), ":~:.") or "-")
    lines[#lines + 1] = ("Sync:   diagram → text %s, text → diagram %s"):format(
      prefs()[PREF_TEXT] and "on" or "off",
      prefs()[PREF_DIAGRAM] and "on" or "off"
    )
  else
    lines[#lines + 1] = "Viewer: not running"
  end
  local dir, current = require("lf.diagram.assets").find()
  lines[#lines + 1] = "Assets: "
    .. (dir and (vim.fn.fnamemodify(dir, ":~") .. (current and "" or " (outdated)")) or "not installed")
  util.notify(table.concat(lines, "\n"))
end

return M
