---@mod lf.diagram.view The diagram inside Neovim (split or float)
---
--- The picture is shown in a window with the kitty graphics protocol. It is
--- drawn by one of:
---
--- - the language server (lf.nvim's jar, see lf.diagram.render): it draws the
---   diagram at the window's size, zoomed and moved as asked, and tells what
---   is at a clicked point;
--- - a headless Chrome, with the regular viewer page (one more viewer tab for
---   lf.diagram): its screencast frames are shown, and mouse/keyboard input
---   is replayed as browser input events, so clicking an element behaves
---   exactly as in the browser (selection, jump to code, expand/collapse).

local config = require("lf.config")
local kitty = require("lf.diagram.kitty")
local util = require("lf.util")

local M = {}

--- Appended to the browser's user agent so lf.diagram can recognise the tab.
M.UA_TAG = "lf.nvim-embedded"

local FRAME_INTERVAL_MS = 50 -- at most ~20 images per second
-- Inline images (over SSH) are paced to about this many bytes per ms, so tmux
-- and the link keep up instead of dropping data.
local STREAM_BYTES_PER_MS = 1000
-- A page being built shows it half-done (empty, then the diagram before it is
-- fitted): after the page loads, and after each model, the frames are held
-- until one drawn since the model is followed by a pause this long, or for
-- FIRST_WAIT_MS at most (from the load, or from the model). Over a slow link
-- each picture sent takes long to arrive, and delays the ones after it.
local FIRST_QUIET_MS = 200
local FIRST_WAIT_MS = 3000
M._first_wait_ms = FIRST_WAIT_MS -- (tests)
-- In tmux: how soon after an image update to check that tmux did not drop it
-- (it does when the terminal falls behind), and the longest wait between
-- attempts while it keeps doing so.
local DISCARD_CHECK_MS = 300
local DISCARD_CHECK_MAX_MS = 5000
-- After a jump from the float: how much of the line, from where the jump
-- landed, must show beside the float to count as visible.
local REVEAL_COLS = 20
-- After a resize: when to grab the page at its new size.
local RESIZE_SNAPSHOT_MS = 150
-- Chrome does not always send a frame of the end result (the diagram fitted):
-- this long after the frames of a model pause, the screencast starts again,
-- which sends the page as it is (to the terminal only if it changed).
local SETTLE_MS = 1000
M._settle_ms = SETTLE_MS -- (tests)
-- A closed view keeps its page, so that it opens again at once; but headless
-- Chrome takes ~370 MB, in every Neovim that showed a diagram: it is stopped
-- once the view has been closed this long (the next one starts it again).
local IDLE_MS = 10 * 60 * 1000
M._idle_ms = IDLE_MS -- (tests)
-- A load that fails shows Chrome's error page instead of the viewer; it is
-- loaded again this many times, waiting a little longer each time.
local LOAD_RETRIES = 5
local LOAD_RETRY_MS = 500
local DEFAULT_CELL = { 8, 16 }

-- Runs in the page before its own scripts: settings for the viewer (read by
-- html/src/main.ts), and no page header (the window shows the diagram only).
local function inject()
  return ("window.lfNvim = %s;\n"):format(vim.json.encode({ animate = config.diagram.animate == true }))
    .. [[
document.addEventListener('DOMContentLoaded', () => {
  const style = document.createElement('style');
  style.textContent = '#header{display:none!important}#diagram-container{height:100vh!important}';
  document.head.appendChild(style);
});
]]
end

local KEYS = {
  { "<CR>", "click the element under the cursor" },
  { "<Tab>", "next element" },
  { "<S-Tab>", "previous element" },
  { "+ / -", "zoom in / out at the cursor" },
  { "H J K L", "pan" },
  { "=", "fit the diagram to the window" },
  { "r", "reload the diagram (and send the picture again)" },
  { "h j k l", "float: dock it left/bottom/top/right (arrows move)" },
  { "m", "float: back to the middle" },
  { "<C-w>+ -", "taller / shorter (<C-w>< >: narrower / wider)" },
  { "q", "close the window" },
  { "mouse", "click, double-click, drag to pan, wheel to zoom" },
}

local state = {
  native = nil, ---@type lf.NativeView?  drawn by the language server (no Chrome)
  chrome = nil, ---@type lf.Chrome?
  ready = false, -- page loaded
  load_retries = 0, -- loads that ended on Chrome's error page, in a row
  url = nil, ---@type string?
  buf = nil, ---@type integer?
  win = nil, ---@type integer?
  mode = nil, ---@type "split"|"float"|nil
  origin = nil, ---@type integer?  window the view was opened from
  id = nil, ---@type integer?  kitty image id
  grid = nil, ---@type { cols: integer, rows: integer, width: integer, height: integer }?
  frame = nil, ---@type string?  last screencast frame (base64 PNG)
  sent = nil, ---@type string?  frame and grid last sent to the terminal
  drawn = 0, -- time of the last image update
  cost = 0, -- bytes written for the last image update
  timer = nil, ---@type uv.uv_timer_t?
  filled = nil, ---@type string?  what the buffer holds: "<cols>x<rows>" placeholders or "blank ..."
  page_model = false, -- the viewer in the page (loading or loaded) got a model
  first = nil, ---@type { model: boolean, timer: uv.uv_timer_t }?  first picture of a page, pending
  check = nil, ---@type uv.uv_timer_t?
  discarded = nil, ---@type integer?  bytes tmux had dropped when last checked
  check_ms = DISCARD_CHECK_MS,
  clients = nil, ---@type table<string, true>?  tmux clients last seen
  pressed = nil, ---@type { count: integer, moved: boolean }?
  clicked_at = nil, ---@type integer?  time of the last mouse click (ns)
  double_at = nil, ---@type integer?  time of the last double-click (ns)
  dragged_at = nil, ---@type integer?  time of the last mouse drag (ns)
  closing = false,
}

local augroup = vim.api.nvim_create_augroup("lf.diagram.view", { clear = true })
local HL = "LfDiagramImage"

local function valid_win()
  return state.win ~= nil and vim.api.nvim_win_is_valid(state.win)
end

--- The window exists and is in the current tab page (a window in another
--- tab page is not on screen).
local function on_this_tab()
  return valid_win() and vim.api.nvim_win_get_tabpage(state.win) == vim.api.nvim_get_current_tabpage()
end

function M.is_visible()
  return on_this_tab()
end

function M.is_running()
  return state.chrome ~= nil
end

---@return integer? win
function M.window()
  return valid_win() and state.win or nil
end

function M.mode()
  return state.mode
end

--- Whether the current window is the diagram view.
function M.is_current()
  return valid_win() and vim.api.nvim_get_current_win() == state.win
end

---------------------------------------------------------------------------
-- Image
---------------------------------------------------------------------------

local draw, watch_discards, check_clients, native_render, to_page
local ns = vim.api.nvim_create_namespace("lf.diagram.view")

local function set_highlight()
  local hl = kitty.highlight(state.id)
  -- An explicit background, the same whether the window is focused or not
  -- (NormalNC): otherwise every focus change redraws all the cells, which is
  -- slow through tmux and over SSH.
  local normal = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
  hl.bg, hl.ctermbg = normal.bg, normal.ctermbg
  vim.api.nvim_set_hl(0, HL, hl)
end

--- After an image update in tmux, check whether tmux dropped it, and send the
--- picture again if so (backing off while that keeps happening).
function watch_discards()
  if not state.discarded then
    return
  end
  state.check = state.check or vim.uv.new_timer()
  if state.check:is_active() then
    return
  end
  state.check:start(state.check_ms, 0, function()
    check_clients()
    kitty.tmux_discarded(vim.schedule_wrap(function(bytes)
      if not (bytes and state.discarded) then
        return
      end
      local lost = bytes > state.discarded
      state.discarded = bytes
      if not lost then
        state.check_ms = DISCARD_CHECK_MS
      elseif valid_win() and state.frame then
        state.check_ms = math.min(state.check_ms * 2, DISCARD_CHECK_MAX_MS)
        kitty.delete(state.id)
        state.sent = nil
        draw(true)
      end
    end))
  end)
end

--- Fill the window with the placeholder cells of the image, or (`blank`)
--- with empty lines while there is no image yet. Each placeholder cell costs
--- the terminal stream ~17 bytes (Neovim moves the cursor after each one, as
--- its width is ambiguous): drawing them only once there is a picture, in the
--- same redraw as the new image id, saves a full window of them over SSH.
---@param blank? boolean
local function fill(blank)
  local g, buf = state.grid, state.buf
  if not (g and buf and vim.api.nvim_buf_is_valid(buf)) then
    return
  end
  local key = (blank and "blank " or "") .. g.cols .. "x" .. g.rows
  if state.filled == key then
    return
  end
  state.filled = key
  local lines = {}
  if blank then
    for i = 1, g.rows do
      lines[i] = ""
    end
  else
    lines = kitty.placeholder_lines(g.rows, g.cols)
  end
  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  if not blank then
    vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_row = g.rows, hl_group = HL, hl_eol = false, priority = 10000 })
  end
end

---@param force? boolean send even if the terminal already has this frame
function draw(force)
  -- (not while the window is in another tab page: TabEnter draws on return)
  if not (state.frame and state.grid and on_this_tab()) then
    return
  end
  local g = state.grid
  local key = g.cols .. "x" .. g.rows .. ":" .. state.frame
  if key == state.sent and not force then
    return
  end
  state.sent = key
  state.drawn = vim.uv.now()
  local old = state.id
  if not kitty.placed(old, state.frame, g.cols, g.rows) then
    -- A new transmission. Under a new id: the placeholders carry the id as
    -- their colour, so changing it makes Neovim draw them again once the
    -- image is there. kitty does not go back to cells drawn before their
    -- image arrived (or under the image this one replaces): they stay blank.
    repeat
      state.id = kitty.new_id()
    until state.id ~= old
  end
  state.cost = kitty.show(state.id, state.frame, g.cols, g.rows) or 0
  if state.id ~= old then
    set_highlight()
    kitty.delete(old)
  end
  fill()
  watch_discards()
end

--- Send the picture again in full, under a new id: the terminal may not have
--- it (a new terminal attached to tmux or to Neovim).
local function resend()
  kitty.forget()
  state.sent = nil
  draw(true)
end

--- In tmux: send the picture again if a terminal attached since the last look.
--- A new terminal has none of the images, and tmux redraws only the text, so
--- the view stays blank there until the picture is sent in full.
function check_clients()
  kitty.tmux_clients(vim.schedule_wrap(function(clients)
    if not clients then
      return
    end
    local known = state.clients
    state.clients = clients
    if known and valid_win() then
      for pid in pairs(clients) do
        if not known[pid] then
          return resend()
        end
      end
    end
  end))
end

local function schedule_draw()
  local interval = math.max(FRAME_INTERVAL_MS, state.cost / STREAM_BYTES_PER_MS)
  local wait = interval - (vim.uv.now() - state.drawn)
  if wait <= 0 then
    return draw()
  end
  state.timer = state.timer or vim.uv.new_timer()
  if not state.timer:is_active() then
    state.timer:start(
      math.ceil(wait),
      0,
      vim.schedule_wrap(function()
        draw()
      end)
    )
  end
end

local snapshot

--- Have Chrome send the page again once its frames pause (see SETTLE_MS).
local function settle()
  state.settle = state.settle or assert(vim.uv.new_timer())
  state.settle:start(
    M._settle_ms,
    0,
    vim.schedule_wrap(function()
      if valid_win() and state.chrome and state.ready then
        -- (a new screencast starts with a frame of the page; a screenshot
        -- is encoded differently, so the terminal would get it again)
        state.chrome:send("Page.stopScreencast")
        state.chrome:send("Page.startScreencast", { format = "png" })
      end
    end)
  )
end

--- Stop holding the frames and draw the page: the last frame, or a fresh
--- screenshot if none came since the model (Chrome does not always send one).
local function first_done()
  local f = state.first
  if not f then
    return
  end
  state.first = nil
  f.timer:stop()
  f.timer:close()
  if f.model then
    settle()
    if not f.fresh then
      return snapshot()
    end
  end
  schedule_draw()
end

--- Once the model is there: draw when the frames pause.
local function first_quiet()
  local f = state.first
  if f and f.model then
    f.timer:start(FIRST_QUIET_MS, 0, vim.schedule_wrap(first_done))
  end
end

--- Hold the frames of a page being built (see FIRST_QUIET_MS).
---@param model boolean the viewer has its model
local function hold(model)
  local old = state.first
  if old then
    old.timer:stop()
    old.timer:close()
  end
  local f = { model = model, fresh = false, timer = assert(vim.uv.new_timer()) }
  state.first = f
  first_quiet()
  vim.defer_fn(function()
    if state.first == f then
      first_done()
    end
  end, M._first_wait_ms)
end

local function new_frame(data)
  state.frame = data
  if state.settle and state.settle:is_active() then
    settle() -- (still changing: wait for the pause)
  end
  local f = state.first
  if f then
    if f.model then -- (a frame drawn since the model came: wait for a pause)
      f.fresh = true
      first_quiet()
    end
    return
  end
  schedule_draw()
end

--- The viewer in the page got a model (called by lf.diagram): a new page, or
--- one that comes late (the language server was still starting), or a change.
function M.on_model()
  state.page_model = true
  if state.first or (state.ready and valid_win()) then
    hold(true)
  end
end

--- Grab the current page immediately (screencast only sends frames on changes).
function snapshot()
  if state.chrome and state.ready then
    state.chrome:send("Page.captureScreenshot", { format = "png" }, function(_, res)
      if res and res.data then
        new_frame(res.data)
      end
    end)
  end
end

local function on_event(method, params)
  if method == "Page.screencastFrame" then
    if state.chrome then
      state.chrome:send("Page.screencastFrameAck", { sessionId = params.sessionId })
    end
    -- frames of the half-loaded page (header, "Loading…") are not worth sending
    if state.ready then
      new_frame(params.data)
    end
  elseif method == "Page.loadEventFired" then
    -- Chrome aborts a load when network interfaces come and go (containers,
    -- VPNs: ERR_NETWORK_CHANGED), even from 127.0.0.1, and shows its error
    -- page: load the viewer again.
    local chrome = state.chrome
    if not chrome then
      return
    end
    chrome:send("Runtime.evaluate", { expression = "location.protocol", returnByValue = true }, function(_, res)
      if chrome ~= state.chrome then
        return
      end
      if res and res.result and res.result.value == "chrome-error:" then
        state.ready = false
        state.load_retries = (state.load_retries or 0) + 1
        if state.load_retries <= LOAD_RETRIES and state.url then
          vim.defer_fn(function()
            if chrome == state.chrome then
              state.page_model = false
              chrome:send("Page.navigate", { url = state.url })
            end
          end, LOAD_RETRY_MS * state.load_retries)
        end
        return
      end
      state.load_retries = 0
      state.ready = true
      hold(state.page_model) -- (the model can come before the load is handled here)
      snapshot()
    end)
  end
end

---------------------------------------------------------------------------
-- Drawn by the language server
---------------------------------------------------------------------------

---@class lf.NativeView
---@field client_id integer
---@field uri string  the file whose diagram is shown
---@field fit boolean  fit the diagram to the window (else zoom, cx, cy)
---@field zoom? number  pixels per diagram unit
---@field cx? number  diagram point at the centre of the window
---@field cy? number
---@field busy boolean  a picture is being drawn
---@field again boolean  draw again once it is done
---@field shown? { width: integer, height: integer }  size of the picture shown
---@field error? string  why the last picture failed
---@field drag? { x: number, y: number, cx: number, cy: number }  pan by dragging, from

-- Each zoom step (wheel, + and -) scales by this much; and the limits.
local ZOOM_STEP = 1.25
local ZOOM_MIN, ZOOM_MAX = 0.05, 20
-- After a change sent to the server: wait this long for more before drawing.
local NATIVE_EDIT_MS = 100

local native_request

local function native_client()
  local n = state.native
  return n and vim.lsp.get_client_by_id(n.client_id)
end

--- Have the language server draw the diagram at the window's size. One
--- request at a time: what changes meanwhile is drawn once it answers.
function native_render()
  local n, g = state.native, state.grid
  if not (n and g and valid_win()) then
    return
  end
  if n.busy then
    n.again = true
    return
  end
  local client = native_client()
  if not client then
    return
  end
  n.busy, n.again = true, false
  local params = { uri = n.uri, width = g.width, height = g.height }
  if not n.fit and n.zoom then
    params.zoom, params.cx, params.cy = n.zoom, n.cx, n.cy
  end
  -- (not at once: this can run inside vim.on_key, where LSP autocommands cannot)
  vim.schedule(function()
    native_request(n, client, params)
  end)
end

---@param n lf.NativeView
function native_request(n, client, params)
  require("lf.diagram.render").render(client, params, function(err, r)
    if state.native ~= n then -- (stopped, or another server meanwhile)
      return
    end
    n.busy = false
    if err or not r then
      -- (the last picture stays: a file being edited often has none for a while)
      if not state.frame and err ~= n.error then
        util.warn("Diagram: " .. tostring(err))
      end
      n.error = err
    else
      n.error = nil
      if n.fit then -- (else the view asked for is newer than this answer's)
        n.zoom, n.cx, n.cy = r.zoom, r.cx, r.cy
      end
      n.shown = { width = r.width, height = r.height }
      new_frame(r.png)
    end
    if n.again then
      native_render()
    end
  end)
end

local function native_later()
  state.native_timer = state.native_timer or assert(vim.uv.new_timer())
  state.native_timer:start(NATIVE_EDIT_MS, 0, vim.schedule_wrap(native_render))
end

--- The diagram point at the centre of a window cell.
local function native_point(row, col)
  local n, g = state.native, state.grid
  local x, y = to_page(row, col)
  return n.cx + (x - g.width / 2) / n.zoom, n.cy + (y - g.height / 2) / n.zoom, x, y
end

--- Zoom by `factor`, keeping what is at the cell where it is.
local function native_zoom(row, col, factor)
  local n, g = state.native, state.grid
  if not (n and n.zoom and g) then
    return
  end
  local px, py, x, y = native_point(row, col)
  local z = math.max(ZOOM_MIN, math.min(ZOOM_MAX, n.zoom * factor))
  n.fit, n.zoom = false, z
  n.cx, n.cy = px - (x - g.width / 2) / z, py - (y - g.height / 2) / z
  native_render()
end

--- Move the view by a fraction of the window.
local function native_pan(fx, fy)
  local n, g = state.native, state.grid
  if not (n and n.zoom and g) then
    return
  end
  n.fit = false
  n.cx, n.cy = n.cx + fx * g.width / 4 / n.zoom, n.cy + fy * g.height / 4 / n.zoom
  native_render()
end

local function native_fit()
  if state.native then
    state.native.fit = true
    native_render()
  end
end

--- Jump to the source of what is at a cell.
local function native_click(row, col)
  local n, g, client = state.native, state.grid, native_client()
  if not (n and g and n.shown and client) then
    return
  end
  local x, y = to_page(row, col)
  -- (the picture may not have the window's size yet, just after a resize)
  x, y = x * n.shown.width / g.width, y * n.shown.height / g.height
  vim.schedule(function() -- (see native_render)
    require("lf.diagram.render").locate(client, n.uri, x, y, function(r)
      if r and state.native == n then
        require("lf.diagram").on_open_in_editor({ location = { uri = r.uri, range = r.range } })
      end
    end)
  end)
end

---------------------------------------------------------------------------
-- Layout
---------------------------------------------------------------------------

local function cell_size()
  local w, h = kitty.cell_size()
  if w and h and w > 0 and h > 0 then
    return w, h
  end
  local c = config.diagram.cell_size or DEFAULT_CELL
  return c[1], c[2]
end

--- Fit the placeholders and the page to the window size.
---@param force? boolean
local function layout(force)
  if not valid_win() then
    return
  end
  local cols = vim.api.nvim_win_get_width(state.win)
  local rows = math.min(vim.api.nvim_win_get_height(state.win), kitty.MAX_ROWS)
  local g = state.grid
  if not force and g and g.cols == cols and g.rows == rows then
    return
  end
  local cw, ch = cell_size()
  if not g or g.cols ~= cols or g.rows ~= rows then
    state.filled = nil
  end
  state.grid = { cols = cols, rows = rows, width = cols * cw, height = rows * ch }
  draw() -- the old frame, scaled, until the page repaints
  if not state.filled then
    fill(true) -- (no picture yet)
  end
  vim.api.nvim_win_call(state.win, function()
    vim.fn.winrestview({ topline = 1, leftcol = 0 })
  end)
  if state.native then
    native_render()
  elseif state.chrome then
    -- The screencast does not always send a frame for a new size alone: take
    -- one once the page has had a moment to lay itself out again.
    state.chrome:resize({ width = state.grid.width, height = state.grid.height }, function()
      vim.defer_fn(snapshot, RESIZE_SNAPSHOT_MS)
    end)
  end
end

local function float_config()
  local f = config.diagram.float or {}
  local pos = f.position or "center"
  local lines = vim.o.lines - vim.o.cmdheight - 1
  local border = f.border or "rounded"
  local pad = border == "none" and 0 or 2
  -- docked to a side, the float spans the editor along that side
  local full_w, full_h = pos == "top" or pos == "bottom", pos == "right" or pos == "left"
  local width = full_w and vim.o.columns or math.max(20, math.floor(vim.o.columns * (f.width or 0.8)))
  local height = full_h and lines or math.max(5, math.floor(lines * (f.height or 0.8)))
  width, height = math.min(width, vim.o.columns - pad), math.min(height, lines - pad)
  local col = ({ left = 0, right = vim.o.columns - width - pad })[pos] or math.floor((vim.o.columns - width - pad) / 2)
  local row = ({ top = 0, bottom = lines - height - pad })[pos] or math.floor((lines - height - pad) / 2)
  return {
    relative = "editor",
    width = width,
    height = height,
    col = col,
    row = row,
    border = border,
    title = " Lingua Franca diagram ",
    title_pos = "center",
    footer = border ~= "none" and " g? help " or nil,
    footer_pos = border ~= "none" and "right" or nil,
    style = "minimal",
  }
end

--- Change the float's placement for the rest of the session (the next float
--- opens the same way) and apply it at once.
---@param changes table  fields of diagram.float
local function refloat(changes)
  config.diagram.float = vim.tbl_extend("force", config.diagram.float or {}, changes)
  if valid_win() and state.mode == "float" then
    vim.api.nvim_win_set_config(state.win, float_config())
    layout()
  end
end

--- Grow (sign 1) or shrink (-1) the float: by [count] lines/columns, or by a
--- twentieth of the screen.
---@param dim "height"|"width"
---@param sign integer
local function refloat_size(dim, sign)
  local total = dim == "height" and (vim.o.lines - vim.o.cmdheight - 1) or vim.o.columns
  local cur = vim.api.nvim_win_get_config(state.win)[dim]
  local step = vim.v.count > 0 and vim.v.count or math.max(1, math.floor(total / 20 + 0.5))
  local size = math.max(dim == "height" and 5 or 20, math.min(total, cur + sign * step))
  -- + 0.5: float_config floors the share back to the same size
  refloat({ [dim] = (size + 0.5) / total })
end

local WIN_OPTS = {
  number = false,
  relativenumber = false,
  signcolumn = "no",
  foldcolumn = "0",
  statuscolumn = "",
  colorcolumn = "",
  cursorline = false,
  cursorcolumn = false,
  list = false,
  wrap = false,
  spell = false,
  scrolloff = 0,
  sidescrolloff = 0,
  winfixbuf = true,
  winhighlight = "NormalFloat:Normal",
}

local function create_buffer()
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    return state.buf
  end
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undolevels = -1
  vim.bo[buf].filetype = "lfdiagram"
  pcall(vim.api.nvim_buf_set_name, buf, "lf://diagram")
  state.buf = buf
  M._set_keymaps(buf)
  return buf
end

---------------------------------------------------------------------------
-- Input
---------------------------------------------------------------------------

--- Page coordinates of the centre of a window cell (0-based).
function to_page(row, col)
  local g = state.grid
  return (col + 0.5) * g.width / g.cols, (row + 0.5) * g.height / g.rows
end

local function cursor_cell()
  return vim.fn.winline() - 1, vim.fn.wincol() - 1
end

---@return integer? row, integer? col  0-based cell under the mouse, if in the view
local function mouse_cell()
  local p = vim.fn.getmousepos()
  if p.winid ~= state.win or p.winrow < 1 then
    return
  end
  local row, col = p.winrow - 1, p.wincol - 1
  local cfg = vim.api.nvim_win_get_config(state.win)
  if cfg.relative ~= "" and cfg.border and cfg.border ~= "none" and not vim.tbl_isempty(cfg.border) then
    row, col = row - 1, col - 1 -- getmousepos() counts the border of floats
  end
  if row < 0 or col < 0 or row >= state.grid.rows or col >= state.grid.cols then
    return
  end
  return row, col
end

local function mouse_event(kind, row, col, extra)
  if not (state.chrome and state.ready and state.grid) then
    return
  end
  local x, y = to_page(row, col)
  state.chrome:send("Input.dispatchMouseEvent", vim.tbl_extend("force", { type = kind, x = x, y = y }, extra or {}))
end

local function press(row, col, count)
  state.pressed = { count = count, moved = false, row = row, col = col }
  local n = state.native
  if n then
    if n.zoom then
      local x, y = to_page(row, col)
      n.drag = { x = x, y = y, cx = n.cx, cy = n.cy }
    end
    return
  end
  mouse_event("mouseMoved", row, col)
  mouse_event("mousePressed", row, col, { button = "left", buttons = 1, clickCount = count })
end

local function release(row, col)
  local p = state.pressed
  state.pressed = nil
  if state.native then
    state.native.drag = nil
    if p and not p.moved and p.count == 1 then
      native_click(row, col)
    end
    return
  end
  mouse_event("mouseReleased", row, col, { button = "left", buttons = 0, clickCount = p and p.count or 1 })
end

local function click(row, col)
  press(row, col, 1)
  release(row, col)
end

local function wheel(row, col, dy, dx, alt)
  if state.native then
    return native_zoom(row, col, dy < 0 and ZOOM_STEP or 1 / ZOOM_STEP)
  end
  mouse_event("mouseWheel", row, col, { deltaX = dx or 0, deltaY = dy, modifiers = alt and 1 or 0 })
end

--- Evaluate JavaScript in the page; `cb` gets the value.
local function evaluate(expr, cb)
  if not (state.chrome and state.ready) then
    return
  end
  state.chrome:send("Runtime.evaluate", { expression = expr, returnByValue = true }, function(_, res)
    cb(res and res.result and res.result.value)
  end)
end

--- Pan by a fraction of the window (Alt+wheel scrolls the Sprotty viewport,
--- in diagram units, so divide by the zoom level).
local function pan(fx, fy)
  if state.native then
    return native_pan(fx, fy)
  end
  evaluate(
    [[(() => { const g = document.querySelector('#diagram-container svg > g');
      const m = /scale\(([-\d.e]+)/.exec(g && g.getAttribute('transform') || ''); return m ? +m[1] : 1; })()]],
    function(zoom)
      zoom = (type(zoom) == "number" and zoom > 0) and zoom or 1
      local g = state.grid
      if not g then -- stopped meanwhile
        return
      end
      local row, col = math.floor(g.rows / 2), math.floor(g.cols / 2)
      wheel(row, col, fy * g.height / 4 / zoom, fx * g.width / 4 / zoom, true)
    end
  )
end

--- Visible diagram nodes in reading order, as window cells.
local NODES_JS = [[
(() => {
  const out = [];
  for (const g of document.querySelectorAll('#diagram-container svg g[id^="diagram-container_"]')) {
    const id = g.id.slice('diagram-container_'.length);
    const last = id.split('$').pop();
    if (!/^N/.test(last) || id.split('$N').length < 3) continue;
    const r = g.getBoundingClientRect();
    if (r.width < 2 || r.height < 2 || r.right < 0 || r.bottom < 0 || r.left > innerWidth || r.top > innerHeight) continue;
    out.push([r.left, r.top, r.width, r.height]);
  }
  return out;
})()]]

--- Move the cursor to the next/previous diagram node.
---@param dir 1|-1
local function cycle(dir)
  if state.native then
    return util.notify("Moving between elements needs the Chrome view (diagram.renderer = \"chrome\").")
  end
  evaluate(NODES_JS, function(rects)
    if type(rects) ~= "table" or #rects == 0 or not M.is_current() then
      return
    end
    local g = state.grid
    local cells, seen = {}, {}
    for _, r in ipairs(rects) do
      -- top-left area of the node: its title, outside nested children
      local x, y = r[1] + math.min(r[3] / 2, 40), r[2] + math.min(r[4] / 2, 12)
      local row = math.max(0, math.min(g.rows - 1, math.floor(y * g.rows / g.height)))
      local col = math.max(0, math.min(g.cols - 1, math.floor(x * g.cols / g.width)))
      local key = row * 100000 + col
      if not seen[key] then
        seen[key] = true
        cells[#cells + 1] = { row, col, key }
      end
    end
    table.sort(cells, function(a, b)
      return a[3] < b[3]
    end)
    local cr, cc = cursor_cell()
    local cur = cr * 100000 + cc
    local target = cells[dir > 0 and 1 or #cells]
    for i = (dir > 0 and 1 or #cells), (dir > 0 and #cells or 1), dir do
      if (dir > 0 and cells[i][3] > cur) or (dir < 0 and cells[i][3] < cur) then
        target = cells[i]
        break
      end
    end
    vim.api.nvim_win_set_cursor(state.win, { target[1] + 1, 0 })
    vim.cmd("normal! 0" .. (target[2] > 0 and (target[2] .. "l") or ""))
  end)
end

--- Send a Sprotty action to the page (through the viewer WebSocket).
local function page_action(action)
  require("lf.diagram").send_to_embedded(action)
end

local on_key

function M._set_keymaps(buf)
  local function map(lhs, fn, opts)
    vim.keymap.set("n", lhs, fn, vim.tbl_extend("force", { buffer = buf, nowait = true, silent = true }, opts or {}))
  end
  local function at_cursor(fn)
    return function()
      if M.is_current() then
        fn(cursor_cell())
      end
    end
  end

  -- The mouse goes to the page (see on_key). Multi-clicks are mapped here so
  -- that global mappings of other plugins (vim-matchup maps <2-LeftMouse>)
  -- do not act on this buffer; a mapped key no longer reaches on_key on its
  -- own, so the mapping hands it over.
  for n = 2, 4 do
    local lhs = ("<%d-LeftMouse>"):format(n)
    map(lhs, function()
      on_key(nil, vim.keycode(lhs))
    end)
  end

  -- Keyboard: the cursor is the pointer.
  map("<CR>", at_cursor(click))
  map("<Tab>", function()
    cycle(1)
  end)
  map("<S-Tab>", function()
    cycle(-1)
  end)
  map(
    "+",
    at_cursor(function(r, c)
      wheel(r, c, -60)
    end)
  )
  map(
    "-",
    at_cursor(function(r, c)
      wheel(r, c, 60)
    end)
  )
  map("H", function()
    pan(-1, 0)
  end)
  map("L", function()
    pan(1, 0)
  end)
  map("K", function()
    pan(0, -1)
  end)
  map("J", function()
    pan(0, 1)
  end)
  map("=", function()
    if state.native then
      return native_fit()
    end
    -- "$root" is KLighD's top node (empty ids would fit the selection only)
    page_action({ kind = "fit", elementIds = { "$root" }, animate = true, padding = 20 })
  end)
  map("r", function()
    resend() -- (also what to do if the terminal lost the picture)
    if state.native then
      return native_render()
    end
    page_action({ kind = "lf/refresh" })
  end)
  -- In the float, h j k l dock it to that side and m centres it (the arrow
  -- keys move the cursor); in the split they move the cursor as usual.
  for key, pos in pairs({ h = "left", j = "bottom", k = "top", l = "right", m = "center" }) do
    map(key, function()
      if state.mode == "float" then
        refloat({ position = pos })
      elseif key ~= "m" then
        vim.cmd("normal! " .. vim.v.count1 .. key)
      end
    end)
  end
  -- resizing: Vim's own keys in the split, the same for the float
  for key, how in pairs({ ["+"] = { "height", 1 }, ["-"] = { "height", -1 }, [">"] = { "width", 1 }, ["<lt>"] = { "width", -1 } }) do
    map("<C-w>" .. key, function()
      if state.mode == "float" then
        refloat_size(how[1], how[2])
      else
        vim.cmd(("%dwincmd %s"):format(vim.v.count1, key == "<lt>" and "<" or key))
      end
    end)
  end
  map("q", M.hide)
  -- The key that shows the diagram from the code hides it again.
  local toggle = type(config.keymaps) == "table" and config.keymaps.diagram
  if type(toggle) == "string" and toggle ~= "" then
    map(toggle, M.hide, { desc = "LF: hide the diagram" })
  end
  map("<Esc>", function()
    if state.mode == "float" then
      M.hide()
    end
  end)
  map("g?", function()
    local lines = { "Lingua Franca diagram" }
    for _, k in ipairs(KEYS) do
      lines[#lines + 1] = ("  %-8s %s"):format(k[1], k[2])
    end
    util.notify(table.concat(lines, "\n"))
  end)
end

local on_key_ns = vim.api.nvim_create_namespace("lf.diagram.view.mouse")
local MOUSE ---@type table<string, string>

--- Mouse events over the view (whichever window is current) are replayed in
--- the page. Clicks still reach Neovim (focus, cursor); drags, wheel and
--- double-clicks are consumed so they don't select or scroll in the buffer.
---@param key string
---@param typed string
function on_key(key, typed)
  if not MOUSE then
    MOUSE = {}
    for k, v in pairs({
      ["<LeftMouse>"] = "press",
      ["<LeftDrag>"] = "drag",
      ["<LeftRelease>"] = "release",
      ["<ScrollWheelUp>"] = "zoom_in",
      ["<ScrollWheelDown>"] = "zoom_out",
    }) do
      MOUSE[vim.keycode(k)] = v
    end
    -- After a double-click Neovim reports <2-LeftRelease>, <2-LeftDrag>, ...
    for n = 2, 4 do
      MOUSE[vim.keycode(("<%d-LeftMouse>"):format(n))] = "press2"
      MOUSE[vim.keycode(("<%d-LeftDrag>"):format(n))] = "drag"
      MOUSE[vim.keycode(("<%d-LeftRelease>"):format(n))] = "release"
    end
  end
  -- `typed` can hold more than one key (a mapped key is reported with the next)
  local kind = MOUSE[typed] or MOUSE[key]
  if not kind or not valid_win() then
    return
  end
  local row, col = mouse_cell()
  local p = state.pressed
  if kind == "release" or kind == "drag" then
    if not p then
      return
    end
    row, col = row or p.row, col or p.col
  elseif not row then
    return
  end
  -- A release after a drag is consumed too: Neovim would start Visual mode.
  local consume = kind ~= "press" and not (kind == "release" and not p.moved)
  -- (only writes to the browser pipe: fine inside on_key; requests to the
  -- language server are sent after it)
  if kind == "press" then
    state.clicked_at = vim.uv.hrtime()
    press(row, col, 1)
  elseif kind == "press2" then
    state.double_at = vim.uv.hrtime()
    press(row, col, 2)
  elseif kind == "drag" then
    p.moved, p.row, p.col = true, row, col
    state.dragged_at = vim.uv.hrtime()
    local n = state.native
    if n and n.drag then
      local x, y = to_page(row, col)
      n.fit = false
      n.cx, n.cy = n.drag.cx - (x - n.drag.x) / n.zoom, n.drag.cy - (y - n.drag.y) / n.zoom
      native_render()
    else
      mouse_event("mouseMoved", row, col, { button = "left", buttons = 1 })
    end
  elseif kind == "release" then
    release(row, col)
  else
    wheel(row, col, kind == "zoom_in" and -60 or 60)
  end
  if consume then
    return ""
  end
end

---------------------------------------------------------------------------
-- Window
---------------------------------------------------------------------------

local function setup_autocmds()
  vim.api.nvim_clear_autocmds({ group = augroup })
  vim.on_key(on_key, on_key_ns)
  vim.api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = augroup,
    callback = function(ev)
      if not valid_win() then
        return
      end
      if ev.event == "VimResized" and state.mode == "float" then
        vim.api.nvim_win_set_config(state.win, float_config())
      end
      layout(ev.event == "VimResized") -- the cell size may have changed too
      if ev.event == "VimResized" then
        check_clients() -- (attaching another terminal to tmux can resize)
      end
    end,
  })
  -- A terminal attached to tmux gains focus (with tmux's focus-events on).
  vim.api.nvim_create_autocmd("FocusGained", {
    group = augroup,
    callback = function()
      check_clients()
    end,
  })
  -- A UI attached to Neovim (a new terminal, e.g. `nvim --remote-ui`).
  vim.api.nvim_create_autocmd("UIEnter", {
    group = augroup,
    callback = function()
      if on_this_tab() then
        resend()
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinScrolled", {
    group = augroup,
    callback = function()
      if valid_win() then
        vim.api.nvim_win_call(state.win, function()
          local v = vim.fn.winsaveview()
          if v.topline ~= 1 or v.leftcol ~= 0 then
            vim.fn.winrestview({ topline = 1, leftcol = 0 })
          end
        end)
      end
    end,
  })
  vim.api.nvim_create_autocmd("CursorMoved", {
    group = augroup,
    buffer = state.buf,
    callback = function()
      if M.is_current() and not state.pressed then
        mouse_event("mouseMoved", cursor_cell()) -- hover feedback
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function(ev)
      if tonumber(ev.match) == state.win and not state.closing then
        vim.schedule(M.hide)
      end
    end,
  })
  -- A server that draws the diagram draws it again after changes (of any
  -- file: an imported reactor changes the diagram too).
  vim.api.nvim_create_autocmd("LspNotify", {
    group = augroup,
    callback = function(ev)
      local n, d = state.native, ev.data
      if
        n
        and d
        and d.client_id == n.client_id
        and (d.method == "textDocument/didChange" or d.method == "textDocument/didSave")
        and on_this_tab()
      then
        native_later()
      end
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", { group = augroup, callback = set_highlight })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      if on_this_tab() then
        draw(true) -- frames that came while away; the screen was redrawn
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
      if state.chrome then
        state.chrome:kill()
      end
      kitty.cleanup()
    end,
  })
end

local function open_window(mode)
  local buf = create_buffer()
  state.origin = vim.api.nvim_get_current_win()
  if mode == "float" then
    state.win = vim.api.nvim_open_win(buf, true, float_config())
  else
    vim.cmd(config.diagram.split or "botright vsplit")
    state.win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(state.win, buf)
  end
  for k, v in pairs(WIN_OPTS) do
    pcall(vim.api.nvim_set_option_value, k, v, { win = state.win })
  end
  state.mode = mode
  layout(true)
  if mode ~= "float" and vim.api.nvim_win_is_valid(state.origin) then
    vim.api.nvim_set_current_win(state.origin)
  end
end

local function start_chrome(url, cb)
  -- A browser that was replaced (or stopped) may still be exiting or
  -- answering: only the current one changes the state.
  local chrome, err
  chrome, err = require("lf.diagram.chrome").launch({
    on_event = function(method, params)
      if state.chrome == chrome then
        on_event(method, params)
      end
    end,
    on_exit = function()
      if state.chrome == chrome then
        state.chrome, state.ready = nil, false
      end
    end,
  })
  if not chrome then
    return cb(err)
  end
  state.chrome, state.url, state.ready = chrome, url, false
  chrome:send("Browser.getVersion", nil, function(_, ver)
    if state.chrome ~= chrome or not state.grid then
      return cb()
    end
    state.page_model = false
    chrome:open(url, {
      size = { width = state.grid.width, height = state.grid.height },
      inject = inject(),
      user_agent = (ver and ver.userAgent or "Mozilla/5.0") .. " " .. M.UA_TAG,
    }, function(open_err)
      if state.chrome ~= chrome then
        return cb()
      end
      if open_err then
        return cb(open_err)
      end
      if valid_win() then -- (not if hidden meanwhile)
        chrome:send("Page.startScreencast", { format = "png" })
      end
      cb()
    end)
  end, true)
end

--- Show the diagram served at `url` in a split or float.
---@param mode "split"|"float"
---@param url string
---@param cb? fun(err?: string)
function M.show(mode, url, cb)
  cb = cb or function(err)
    if err then
      util.error("Diagram view: " .. err)
    end
  end
  local ok, why = kitty.detect()
  if not ok then
    return cb(why)
  end
  if valid_win() then
    if state.mode == mode and on_this_tab() then
      if mode == "float" then
        vim.api.nvim_set_current_win(state.win)
      end
      resend() -- (in case the terminal lost it: opening again repaints)
      return cb()
    end
    M.hide() -- another display, or in another tab page: reopen here
  end
  if state.idle then
    state.idle:stop()
  end
  state.id = state.id or kitty.new_id()
  state.discarded = kitty.tmux_discarded()
  state.check_ms = DISCARD_CHECK_MS
  check_clients() -- (the terminals that will have the picture)
  if state.native then -- (drawn by the server until now)
    state.native, state.frame = nil, nil
  end
  -- (no set_highlight() yet: draw() sets it with the first picture, and
  -- changing a highlight before makes Neovim redraw the whole screen)
  open_window(mode)
  setup_autocmds()
  if state.chrome and state.url == url then
    state.chrome:send("Page.startScreencast", { format = "png" })
    snapshot()
    return cb()
  end
  if state.chrome then
    state.chrome:close()
    state.chrome = nil
  end
  start_chrome(url, cb)
end

--- Show the diagram of `uri`, drawn by the language server, in a split or
--- float (see lf.diagram.render).
---@param mode "split"|"float"
---@param client_id integer
---@param uri string
---@param cb? fun(err?: string)
function M.show_native(mode, client_id, uri, cb)
  cb = cb or function(err)
    if err then
      util.error("Diagram view: " .. err)
    end
  end
  local ok, why = kitty.detect()
  if not ok then
    return cb(why)
  end
  local n = state.native
  if not n or n.client_id ~= client_id then
    if n then
      state.frame = nil
    end
    n = { client_id = client_id, uri = uri, fit = true, busy = false, again = false }
    state.native = n
  elseif n.uri ~= uri then
    n.uri, n.fit = uri, true
  end
  if state.chrome then -- (drawn by Chrome until now: not needed any more)
    state.chrome:close()
    state.chrome, state.ready, state.frame = nil, false, nil
  end
  if valid_win() then
    if state.mode == mode and on_this_tab() then
      if mode == "float" then
        vim.api.nvim_set_current_win(state.win)
      end
      resend()
      native_render()
      return cb()
    end
    M.hide()
  end
  if state.idle then
    state.idle:stop()
  end
  state.id = state.id or kitty.new_id()
  state.discarded = kitty.tmux_discarded()
  state.check_ms = DISCARD_CHECK_MS
  check_clients()
  open_window(mode) -- (draws: see layout)
  setup_autocmds()
  draw(true) -- the last picture until the new one comes
  cb()
end

--- Whether the view is drawn by the language server.
function M.is_native()
  return state.native ~= nil
end

--- Show the diagram of another file (it follows the current LF buffer).
---@param uri string
function M.set_uri(uri)
  local n = state.native
  if n and n.uri ~= uri then
    n.uri, n.fit, n.error = uri, true, nil
    native_render()
  end
end

--- A language server attached (e.g. after :LFRestart): draw with it.
---@param client vim.lsp.Client
function M.on_lsp_attach(client)
  local n = state.native
  if not n or n.client_id == client.id then
    return
  end
  require("lf.diagram.render").supported(client, function(yes)
    if state.native ~= n then
      return
    end
    if yes then
      n.client_id, n.busy, n.again = client.id, false, false
      return native_render()
    end
    M.stop()
    util.warn("This language server does not draw diagrams: run :LFDiagram again to use Chrome.")
  end)
end

--- Close the window, keeping the page alive for the next :LFDiagram.
function M.hide()
  if state.pressed and not state.native then
    -- e.g. the float closed on mouse-down (Sprotty selects on press)
    release(state.pressed.row, state.pressed.col)
  end
  state.pressed = nil
  if state.chrome then
    state.chrome:send("Page.stopScreencast")
  end
  if valid_win() then
    state.closing = true
    local win = state.win
    pcall(vim.api.nvim_win_close, win, true)
    state.closing = false
  end
  state.win = nil
  if state.timer then
    state.timer:stop()
  end
  if state.settle then
    state.settle:stop()
  end
  if state.native_timer then
    state.native_timer:stop()
  end
  if state.native then
    state.native.drag = nil
  end
  if state.first then
    first_done() -- (nothing is drawn in a closed window)
  end
  if state.check then
    state.check:stop()
  end
  if state.id then
    kitty.delete(state.id)
  end
  state.sent = nil -- the terminal no longer has the image
  state.filled = nil -- (nor are its placeholders on screen)
  if state.chrome then
    state.idle = state.idle or assert(vim.uv.new_timer())
    state.idle:start(
      M._idle_ms,
      0,
      vim.schedule_wrap(function()
        if state.chrome and not valid_win() then
          state.chrome:close()
          state.chrome, state.ready, state.frame = nil, false, nil
        end
      end)
    )
  end
end

--- Close the window and the browser.
function M.stop()
  M.hide()
  if state.idle then
    state.idle:stop()
  end
  vim.api.nvim_clear_autocmds({ group = augroup })
  vim.on_key(nil, on_key_ns)
  if state.chrome then
    state.chrome:close()
    state.chrome = nil
  end
  kitty.cleanup()
  state.ready, state.frame, state.grid, state.native = false, nil, nil, nil
end

--- Move to the window where code should open (the one the view was opened from,
--- else any other normal window).
function M.focus_code()
  local candidates = { state.origin, vim.fn.win_getid(vim.fn.winnr("#")) }
  vim.list_extend(candidates, vim.api.nvim_tabpage_list_wins(0))
  for _, win in ipairs(candidates) do
    if
      win
      and win ~= 0
      and win ~= state.win
      and vim.api.nvim_win_is_valid(win)
      and vim.api.nvim_win_get_config(win).relative == ""
      and vim.api.nvim_win_get_tabpage(win) == vim.api.nvim_get_current_tabpage()
    then
      vim.api.nvim_set_current_win(win)
      return
    end
  end
  vim.cmd("aboveleft vsplit")
end

--- After jumping to code from the view: close the float (unless configured
--- otherwise), else return to the view to keep exploring.
M._chrome = function()
  return state.chrome, state.url
end

M._float_config = function()
  return float_config()
end

--- Scroll `win` so that its cursor line is not hidden under the float: just
--- above or below it, whichever has room (nothing to do if it is visible).
---@param win integer
function M.reveal(win)
  if
    not (on_this_tab() and state.mode == "float" and vim.api.nvim_win_is_valid(win))
    or vim.api.nvim_win_get_tabpage(win) ~= vim.api.nvim_get_current_tabpage()
  then
    return
  end
  -- the float's extent on screen, border included (1-based rows/columns;
  -- its position is that of the border's corner)
  local fpos = vim.api.nvim_win_get_position(state.win)
  local fcfg = vim.api.nvim_win_get_config(state.win)
  local bd = (fcfg.border and fcfg.border ~= "none") and 2 or 0
  -- a float can have a window bar and (Neovim 0.12+) a status line of its own
  local info = vim.fn.getwininfo(state.win)[1] or {}
  local bars = (info.winbar or 0) + (info.status_height or 0)
  local top, bottom = fpos[1] + 1, fpos[1] + fcfg.height + bars + bd
  local left, right = fpos[2] + 1, fpos[2] + fcfg.width + bd
  local lnum = vim.api.nvim_win_get_cursor(win)[1]
  local wpos = vim.api.nvim_win_get_position(win)
  local wtop = wpos[1] + 1
  local wbottom = wtop + vim.api.nvim_win_get_height(win) - 1
  -- Screen row of the line's first row (computed: screenpos() may be stale
  -- until the next redraw); wrapped lines and folds count as they show.
  local function row_of()
    local topline = vim.fn.line("w0", win)
    if lnum < topline then
      return nil
    end
    local above = lnum > topline
        and vim.api.nvim_win_text_height(win, { start_row = topline - 1, end_row = lnum - 2 }).all
      or 0
    local row = wtop + above
    return row <= wbottom and row or nil
  end
  -- screen column of the cursor (where the jump landed), first row of the line
  local col = vim.api.nvim_win_call(win, function()
    return vim.fn.virtcol(".") - vim.fn.winsaveview().leftcol
  end) + wpos[2] + vim.fn.getwininfo(win)[1].textoff
  local row = row_of()
  -- visible: on another row, or enough of it shows beside the float
  if row and (row < top or row > bottom or col + REVEAL_COLS - 1 < left or col > right) then
    return
  end
  local target -- screen row for the line
  if top - 1 >= wtop then
    target = top - 1
  elseif bottom + 1 <= wbottom then
    target = bottom + 1
  else
    return -- the float covers the whole window height: dock it to a side
  end
  vim.api.nvim_win_call(win, function()
    local view = vim.fn.winsaveview()
    view.topline = math.max(1, lnum - (target - wtop))
    vim.fn.winrestview(view)
    -- wrapped lines above it take more than one row: correct for them
    for _ = 1, 3 do
      local now = row_of()
      if not now or now == target or view.topline <= 1 then
        break
      end
      view.topline = math.max(1, view.topline + (now - target))
      vim.fn.winrestview(view)
    end
  end)
end

function M.after_jump()
  if not valid_win() then
    return
  end
  if state.mode ~= "float" or (config.diagram.float or {}).close_on_jump ~= true then
    M.reveal(vim.api.nvim_get_current_win())
    vim.api.nvim_set_current_win(state.win)
    return
  end
  -- The jump answers a press (the page selects on mouse-down): it may be the
  -- first click of a double-click (expand/collapse) or the start of a drag
  -- (pan). Wait out the double-click time and the release, and keep the
  -- float in those cases.
  if not M.clicked_recently(2) then
    return M.hide() -- clicked with the keyboard
  end
  vim.api.nvim_set_current_win(state.win)
  local function decide()
    if not (valid_win() and state.mode == "float") then
      return
    end
    if state.pressed then
      return vim.defer_fn(decide, 50)
    end
    local since = state.clicked_at or 0
    if (state.double_at or 0) < since and (state.dragged_at or 0) < since then
      M.hide()
    end
  end
  vim.defer_fn(decide, vim.o.mousetime)
end

--- Whether the view was clicked with the mouse within `n` × 'mousetime'.
---@param n? number
function M.clicked_recently(n)
  return state.clicked_at ~= nil and vim.uv.hrtime() - state.clicked_at < (n or 1) * vim.o.mousetime * 1e6
end

--- Information for :LFDiagramStatus / :checkhealth.
function M.info()
  local cw, ch = kitty.cell_size()
  return {
    visible = on_this_tab(),
    mode = state.mode,
    browser = state.chrome ~= nil,
    native = state.native ~= nil,
    error = state.native and state.native.error,
    cell = cw and ("%dx%d px"):format(cw, ch) or nil,
  }
end

return M
