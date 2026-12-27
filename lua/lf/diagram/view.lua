---@mod lf.diagram.view The diagram inside Neovim (split or float)
---
--- The language server (lf.nvim's jar, see lf.diagram.render) draws the
--- diagram as a picture at the window's size, zoomed and moved as asked, with
--- the selected element highlighted; the window shows it with the kitty
--- graphics protocol. Mouse and keyboard input in the window become requests
--- to the server: what is at a point (to jump to its code), expand/collapse,
--- where the reactors are (<Tab>), the synthesis options.

local config = require("lf.config")
local kitty = require("lf.diagram.kitty")
local util = require("lf.util")

local M = {}

local FRAME_INTERVAL_MS = 50 -- at most ~20 images per second
-- Inline images (over SSH) are paced to about this many bytes per ms, so tmux
-- and the link keep up instead of dropping data.
local STREAM_BYTES_PER_MS = 1000
-- In tmux: how soon after an image update to check that tmux did not drop it
-- (it does when the terminal falls behind), and the longest wait between
-- attempts while it keeps doing so.
local DISCARD_CHECK_MS = 300
local DISCARD_CHECK_MAX_MS = 5000
-- After a jump from the float: how much of the line, from where the jump
-- landed, must show beside the float to count as visible.
local REVEAL_COLS = 20
-- Each zoom step (wheel, + and -) scales by this much; and the limits.
local ZOOM_STEP = 1.25
local ZOOM_MIN, ZOOM_MAX = 0.05, 20
-- After a change sent to the server: wait this long for more before drawing.
local EDIT_DRAW_MS = 100
local DEFAULT_CELL = { 8, 16 }

local KEYS = {
  { "<CR>", "select the element under the cursor, jump to its code" },
  { "za", "expand/collapse the reactor under the cursor" },
  { "o", "diagram options" },
  { "<Tab>", "next element" },
  { "<S-Tab>", "previous element" },
  { "+ / -", "zoom in / out at the cursor" },
  { "H J K L", "pan" },
  { "=", "fit the diagram to the window" },
  { "r", "draw the diagram again (and send the picture again)" },
  { "h j k l", "float: dock it left/bottom/top/right (arrows move)" },
  { "m", "float: back to the middle" },
  { "<C-w>+ -", "taller / shorter (<C-w>< >: narrower / wider)" },
  { "q", "close the window" },
  { "mouse", "click, double-click (expand), drag to pan, wheel to zoom," },
  { "", "right-click for the options" },
}

---@class lf.ViewDiagram  what is shown, and how
---@field client_id integer  the language server that draws it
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
---@field select? string  the highlighted element (its key)
---@field select_at? { uri: string, line: integer, character: integer }  highlight what shows this code
---@field reveal? boolean  bring the highlighted element into view
---@field stale? boolean  changed while the window was in another tab page

local state = {
  diagram = nil, ---@type lf.ViewDiagram?
  buf = nil, ---@type integer?
  win = nil, ---@type integer?
  mode = nil, ---@type "split"|"float"|nil
  origin = nil, ---@type integer?  window the view was opened from
  id = nil, ---@type integer?  kitty image id
  grid = nil, ---@type { cols: integer, rows: integer, width: integer, height: integer }?
  frame = nil, ---@type string?  last picture (base64 PNG)
  sent = nil, ---@type string?  frame and grid last sent to the terminal
  drawn = 0, -- time of the last image update
  cost = 0, -- bytes written for the last image update
  timer = nil, ---@type uv.uv_timer_t?
  edit_timer = nil, ---@type uv.uv_timer_t?
  filled = nil, ---@type string?  what the buffer holds: "<cols>x<rows>" placeholders or "blank ..."
  check = nil, ---@type uv.uv_timer_t?
  discarded = nil, ---@type integer?  bytes tmux had dropped when last checked
  check_ms = DISCARD_CHECK_MS,
  clients = nil, ---@type table<string, true>?  tmux clients last seen
  pressed = nil, ---@type { count: integer, moved: boolean, row: integer, col: integer }?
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

--- Whether a diagram is shown, or hidden and ready to show again.
function M.is_running()
  return state.diagram ~= nil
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

local draw, watch_discards, check_clients, redraw, to_page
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

---------------------------------------------------------------------------
-- Drawing (by the language server)
---------------------------------------------------------------------------

local request_picture

local function lsp_client()
  local d = state.diagram
  return d and vim.lsp.get_client_by_id(d.client_id)
end

--- Have the language server draw the diagram at the window's size. One
--- request at a time: what changes meanwhile is drawn once it answers.
function redraw()
  local d, g = state.diagram, state.grid
  if not (d and g and valid_win()) then
    return
  end
  if d.busy then
    d.again = true
    return
  end
  local client = lsp_client()
  if not client then
    return
  end
  d.busy, d.again, d.stale = true, false, false
  local params = { uri = d.uri, width = g.width, height = g.height }
  if not d.fit and d.zoom then
    params.zoom, params.cx, params.cy = d.zoom, d.cx, d.cy
  end
  params.select, params.selectAt = d.select, d.select_at
  -- (not at once: this can run inside vim.on_key, where LSP autocommands cannot)
  vim.schedule(function()
    request_picture(d, client, params)
  end)
end

---@param d lf.ViewDiagram
function request_picture(d, client, params)
  require("lf.diagram.render").render(client, params, function(err, r)
    if state.diagram ~= d then -- (stopped, or another server meanwhile)
      return
    end
    d.busy = false
    if err or not r then
      -- (the last picture stays: a file being edited often has none for a while)
      if not state.frame and err ~= d.error then
        util.warn("Diagram: " .. tostring(err))
      end
      d.error = err
    else
      d.error = nil
      if d.fit then -- (else the view asked for is newer than this answer's)
        d.zoom, d.cx, d.cy = r.zoom, r.cx, r.cy
      end
      d.shown = { width = r.width, height = r.height }
      -- (a selection asked for since, by a click or the code cursor, wins)
      local current = d.select == params.select and d.select_at == params.selectAt
      if current then
        d.select, d.select_at = r.selected ~= vim.NIL and r.selected or nil, nil
      end
      local box = r.selectedBox ~= vim.NIL and r.selectedBox or nil
      local outside = box
        and (box[1] < 0 or box[2] < 0 or box[1] + box[3] > r.width or box[2] + box[4] > r.height)
      if current and d.reveal and params.selectAt then
        d.reveal = nil
        -- (fitted, the whole diagram shows; else move to the element if it is not in view)
        if outside and not d.fit then
          d.cx = r.cx + (box[1] + box[3] / 2 - r.width / 2) / r.zoom
          d.cy = r.cy + (box[2] + box[4] / 2 - r.height / 2) / r.zoom
          d.again = true -- (and skip this picture)
        else
          state.frame = r.png
          schedule_draw()
        end
      else
        state.frame = r.png
        schedule_draw()
      end
    end
    if d.again then
      redraw()
    end
  end)
end

local function redraw_later()
  state.edit_timer = state.edit_timer or assert(vim.uv.new_timer())
  state.edit_timer:start(EDIT_DRAW_MS, 0, vim.schedule_wrap(redraw))
end

--- The diagram point at the centre of a window cell, and its pixel.
local function diagram_point(row, col)
  local d, g = state.diagram, state.grid
  local x, y = to_page(row, col)
  return d.cx + (x - g.width / 2) / d.zoom, d.cy + (y - g.height / 2) / d.zoom, x, y
end

--- The pixel of the picture shown at the centre of a cell.
local function picture_pixel(row, col)
  local d, g = state.diagram, state.grid
  local x, y = to_page(row, col)
  -- (the picture may not have the window's size yet, just after a resize)
  return x * d.shown.width / g.width, y * d.shown.height / g.height
end

--- Zoom by `factor`, keeping what is at the cell where it is.
local function zoom_at(row, col, factor)
  local d, g = state.diagram, state.grid
  if not (d and d.zoom and g) then
    return
  end
  local px, py, x, y = diagram_point(row, col)
  local z = math.max(ZOOM_MIN, math.min(ZOOM_MAX, d.zoom * factor))
  d.fit, d.zoom, d.reveal = false, z, nil
  d.cx, d.cy = px - (x - g.width / 2) / z, py - (y - g.height / 2) / z
  redraw()
end

--- Move the view by a fraction of the window.
local function pan(fx, fy)
  local d, g = state.diagram, state.grid
  if not (d and d.zoom and g) then
    return
  end
  d.fit, d.reveal = false, nil
  d.cx, d.cy = d.cx + fx * g.width / 4 / d.zoom, d.cy + fy * g.height / 4 / d.zoom
  redraw()
end

local function fit()
  if state.diagram then
    state.diagram.fit = true
    redraw()
  end
end

--- Select what is at a cell and jump to its source.
local function click_at(row, col)
  local d, client = state.diagram, lsp_client()
  if not (d and state.grid and d.shown and client) then
    return
  end
  local x, y = picture_pixel(row, col)
  vim.schedule(function() -- (see redraw)
    require("lf.diagram.render").locate(client, d.uri, x, y, function(r)
      if state.diagram ~= d then
        return
      end
      -- (what was clicked stays where it is: no reveal of the code cursor's)
      d.reveal = nil
      if (r and r.key) ~= d.select or d.select_at then
        d.select, d.select_at = r and r.key or nil, nil
        redraw()
      end
      if r then
        require("lf.diagram").on_open_in_editor({ location = { uri = r.uri, range = r.range } })
      end
    end)
  end)
end

--- Expand or collapse the reactor at a cell.
local function toggle_at(row, col)
  local d, client = state.diagram, lsp_client()
  if not (d and state.grid and d.shown and client) then
    return
  end
  local x, y = picture_pixel(row, col)
  vim.schedule(function()
    require("lf.diagram.render").toggle(client, d.uri, x, y, function(done)
      if done and state.diagram == d then
        redraw()
      end
    end)
  end)
end

--- The reactors shown, as rectangles of the window (left, top, width, height in pixels).
---@param cb fun(rects: number[][])
local function reactor_rects(cb)
  local d, g, client = state.diagram, state.grid, lsp_client()
  if not (d and g and d.shown and client) then
    return cb({})
  end
  require("lf.diagram.render").elements(client, d.uri, function(els)
    local sx, sy = g.width / d.shown.width, g.height / d.shown.height
    cb(vim.tbl_map(function(e)
      return { e.box[1] * sx, e.box[2] * sy, e.box[3] * sx, e.box[4] * sy }
    end, els))
  end)
end

--- Pick a synthesis option to change (as in the browser viewer's sidebar).
local function options_menu()
  local d, client = state.diagram, lsp_client()
  if not (d and client) then
    return
  end
  local R = require("lf.diagram.render")
  R.options(client, function(opts)
    local names, items = {}, {}
    for _, o in ipairs(opts) do
      names[o.id] = o.name
    end
    for _, o in ipairs(opts) do
      if o.type == "check" or o.type == "choice" or o.type == "range" then
        local where = o.category and o.category ~= vim.NIL and names[o.category]
        local label = (where and (where .. " › ") or "") .. o.name
        if o.type == "check" then
          label = (o.value == true and "[x] " or "[ ] ") .. label
        else
          label = "    " .. label .. ": " .. tostring(o.value)
        end
        items[#items + 1] = { label = label, option = o }
      end
    end
    if #items == 0 then
      return util.notify("No diagram options yet (draw a diagram first).")
    end
    local function set(o, value)
      R.set_option(client, o.id, value, function(ok)
        if not ok then
          return util.warn(("Diagram option %q: %s is not a valid value."):format(o.name, tostring(value)))
        end
        if state.diagram == d then
          redraw()
        end
      end)
    end
    vim.ui.select(items, {
      prompt = "Diagram options",
      format_item = function(it)
        return it.label
      end,
    }, function(it)
      if not it then
        return
      end
      local o = it.option
      if o.type == "check" then
        set(o, not o.value)
      elseif o.type == "choice" then
        vim.ui.select(o.values, { prompt = o.name }, function(v)
          if v then
            set(o, v)
          end
        end)
      else
        local range = (o.min and o.max) and (" (%s to %s)"):format(o.min, o.max) or ""
        vim.ui.input({ prompt = o.name .. range .. ": ", default = tostring(o.value) }, function(text)
          local v = tonumber(text or "")
          if v and (not o.min or v >= o.min) and (not o.max or v <= o.max) then
            set(o, v)
          elseif text and text ~= "" then
            util.warn(("Diagram option %q: a number%s, please."):format(o.name, range))
          end
        end)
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

--- Fit the placeholders and the picture to the window size.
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
  draw() -- the old picture, scaled, until the new one comes
  if not state.filled then
    fill(true) -- (no picture yet)
  end
  vim.api.nvim_win_call(state.win, function()
    vim.fn.winrestview({ topline = 1, leftcol = 0 })
  end)
  redraw()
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

--- Picture coordinates of the centre of a window cell (0-based).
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

local function press(row, col, count)
  state.pressed = { count = count, moved = false, row = row, col = col }
  local d = state.diagram
  if d and d.zoom then
    local x, y = to_page(row, col)
    d.drag = { x = x, y = y, cx = d.cx, cy = d.cy }
  end
end

--- A click selects (and jumps to the code), a double-click expands or
--- collapses, as in the browser viewer; the end of a drag does nothing.
local function release(row, col)
  local p = state.pressed
  state.pressed = nil
  if state.diagram then
    state.diagram.drag = nil
  end
  if p and not p.moved then
    if p.count == 1 then
      click_at(row, col)
    else
      toggle_at(row, col)
    end
  end
end

local function drag(row, col)
  local d = state.diagram
  if d and d.drag then
    local x, y = to_page(row, col)
    d.fit, d.reveal = false, nil
    d.cx, d.cy = d.drag.cx - (x - d.drag.x) / d.zoom, d.drag.cy - (y - d.drag.y) / d.zoom
    redraw()
  end
end

local function click(row, col)
  press(row, col, 1)
  release(row, col)
end

--- Move the cursor to the next/previous node shown (reactor, reaction, ...).
---@param dir 1|-1
local function cycle(dir)
  reactor_rects(function(rects)
    if #rects == 0 or not M.is_current() then
      return
    end
    local g = state.grid
    local cells, seen = {}, {}
    for _, r in ipairs(rects) do
      -- top-left area of the node: its title, outside nested children
      local x, y = r[1] + math.min(r[3] / 2, 40), r[2] + math.min(r[4] / 2, 12)
      local row, col = math.floor(y * g.rows / g.height), math.floor(x * g.cols / g.width)
      local key = row * 100000 + col
      -- (only what is in the window)
      if row >= 0 and col >= 0 and row < g.rows and col < g.cols and not seen[key] then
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

  -- The mouse is handled in on_key. Multi-clicks are mapped here so that
  -- global mappings of other plugins (vim-matchup maps <2-LeftMouse>) do not
  -- act on this buffer; a mapped key no longer reaches on_key on its own, so
  -- the mapping hands it over.
  for n = 2, 4 do
    local lhs = ("<%d-LeftMouse>"):format(n)
    map(lhs, function()
      on_key(nil, vim.keycode(lhs))
    end)
  end

  -- Keyboard: the cursor is the pointer.
  map("<CR>", at_cursor(click))
  map("za", at_cursor(toggle_at))
  map("o", options_menu)
  map("<Tab>", function()
    cycle(1)
  end)
  map("<S-Tab>", function()
    cycle(-1)
  end)
  map(
    "+",
    at_cursor(function(r, c)
      zoom_at(r, c, ZOOM_STEP)
    end)
  )
  map(
    "-",
    at_cursor(function(r, c)
      zoom_at(r, c, 1 / ZOOM_STEP)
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
  map("=", fit)
  map("r", function()
    resend() -- (also what to do if the terminal lost the picture)
    redraw()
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

--- Mouse events over the view (whichever window is current). Clicks still
--- reach Neovim (focus, cursor); drags, wheel, double-clicks and right-clicks
--- are consumed so they don't select, scroll or open Neovim's menu for text.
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
      ["<RightMouse>"] = "menu",
      ["<RightDrag>"] = "none",
      ["<RightRelease>"] = "none",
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
  if vim.fn.mode():find("^[cr]") then
    return -- for a prompt or a list (the options, ...) shown over the view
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
  -- (requests to the language server are sent after on_key returns)
  if kind == "press" then
    state.clicked_at = vim.uv.hrtime()
    press(row, col, 1)
  elseif kind == "press2" then
    state.double_at = vim.uv.hrtime()
    press(row, col, 2)
  elseif kind == "drag" then
    p.moved, p.row, p.col = true, row, col
    state.dragged_at = vim.uv.hrtime()
    drag(row, col)
  elseif kind == "release" then
    release(row, col)
  elseif kind == "menu" then
    vim.schedule(options_menu)
  elseif kind ~= "none" then
    zoom_at(row, col, kind == "zoom_in" and ZOOM_STEP or 1 / ZOOM_STEP)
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
  vim.api.nvim_create_autocmd("WinClosed", {
    group = augroup,
    callback = function(ev)
      if tonumber(ev.match) == state.win and not state.closing then
        vim.schedule(M.hide)
      end
    end,
  })
  -- After changes the diagram is drawn again (changes of any file: an
  -- imported reactor changes the diagram too).
  vim.api.nvim_create_autocmd("LspNotify", {
    group = augroup,
    callback = function(ev)
      local d, data = state.diagram, ev.data
      if
        d
        and data
        and data.client_id == d.client_id
        and (data.method == "textDocument/didChange" or data.method == "textDocument/didSave")
      then
        if on_this_tab() then
          redraw_later()
        elseif valid_win() then
          d.stale = true -- (drawn on returning to its tab page)
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("ColorScheme", { group = augroup, callback = set_highlight })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = augroup,
    callback = function()
      if on_this_tab() then
        draw(true) -- a picture that came while away; the screen was redrawn
        local d = state.diagram
        if d and d.stale then
          d.stale = false
          redraw()
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = augroup,
    callback = function()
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

--- Show the diagram of `uri`, drawn by the language server, in a split or
--- float (see lf.diagram.render).
---@param mode "split"|"float"
---@param client_id integer
---@param uri string
---@param select_at? { line: integer, character: integer }  highlight what shows this code
---@param cb? fun(err?: string)
function M.show(mode, client_id, uri, select_at, cb)
  cb = cb or function(err)
    if err then
      util.error("Diagram view: " .. err)
    end
  end
  local ok, why = kitty.detect()
  if not ok then
    return cb(why)
  end
  local d = state.diagram
  if not d or d.client_id ~= client_id then
    if d then
      state.frame = nil
    end
    d = { client_id = client_id, uri = uri, fit = true, busy = false, again = false }
    state.diagram = d
  elseif d.uri ~= uri then
    d.uri, d.fit, d.select = uri, true, nil
  end
  if select_at then
    d.select_at = { uri = uri, line = select_at.line, character = select_at.character }
    d.select, d.reveal = nil, true
  end
  if valid_win() then
    if state.mode == mode and on_this_tab() then
      if mode == "float" then
        vim.api.nvim_set_current_win(state.win)
      end
      resend() -- (in case the terminal lost it: opening again repaints)
      redraw()
      return cb()
    end
    M.hide() -- another display, or in another tab page: reopen here
  end
  state.id = state.id or kitty.new_id()
  state.discarded = kitty.tmux_discarded()
  state.check_ms = DISCARD_CHECK_MS
  check_clients() -- (the terminals that will have the picture)
  -- (no set_highlight() yet: draw() sets it with the first picture, and
  -- changing a highlight before makes Neovim redraw the whole screen)
  open_window(mode) -- (draws: see layout)
  setup_autocmds()
  draw(true) -- the last picture until the new one comes
  cb()
end

--- Draw with `client` from now on, if it draws diagrams.
---@param d lf.ViewDiagram
---@param client vim.lsp.Client
local function use_client(d, client)
  require("lf.diagram.render").supported(client, function(yes)
    if state.diagram ~= d or d.client_id == client.id then
      return
    end
    if yes then
      d.client_id, d.busy, d.again = client.id, false, false
      return redraw()
    end
    M.stop()
    util.warn("This language server does not draw diagrams (only lf.nvim's jar does: :LFLspInstall).")
  end)
end

--- The language server of a file's buffer (each project has its own).
---@param uri string
---@return vim.lsp.Client?
local function client_of(uri)
  local buf = vim.fn.bufnr(vim.uri_to_fname(uri))
  return buf > 0 and vim.lsp.get_clients({ bufnr = buf, name = require("lf.lsp").NAME })[1] or nil
end

--- Show the diagram of another file (it follows the current LF buffer).
---@param uri string
function M.set_uri(uri)
  local d = state.diagram
  if d and d.uri ~= uri then
    d.uri, d.fit, d.error, d.select, d.select_at, d.reveal = uri, true, nil, nil, nil, nil
    local client = client_of(uri)
    if client and client.id ~= d.client_id then
      return use_client(d, client) -- (a file of another project)
    end
    redraw()
  end
end

--- Highlight what shows the code at a position (the code cursor).
---@param uri string  the file of the code
---@param pos { line: integer, character: integer }
function M.select_at(uri, pos)
  local d = state.diagram
  if d and on_this_tab() then
    d.select_at = { uri = uri, line = pos.line, character = pos.character }
    d.select, d.reveal = nil, true
    redraw()
  end
end

--- A language server attached to a buffer (e.g. after :LFRestart): draw
--- with it if the buffer is the file shown (a server attaching to another
--- project's file is that project's).
---@param client vim.lsp.Client
---@param bufnr? integer
function M.on_lsp_attach(client, bufnr)
  local d = state.diagram
  if not d or d.client_id == client.id or (bufnr and vim.uri_from_bufnr(bufnr) ~= d.uri) then
    return
  end
  use_client(d, client)
end

--- Close the window, keeping what it showed for the next :LFDiagram.
function M.hide()
  state.pressed = nil
  if valid_win() then
    state.closing = true
    local win = state.win
    pcall(vim.api.nvim_win_close, win, true)
    state.closing = false
  end
  state.win = nil
  for _, name in ipairs({ "timer", "edit_timer", "check" }) do
    if state[name] then
      state[name]:stop()
    end
  end
  if state.diagram then
    state.diagram.drag = nil
  end
  if state.id then
    kitty.delete(state.id)
  end
  state.sent = nil -- the terminal no longer has the image
  state.filled = nil -- (nor are its placeholders on screen)
end

--- Close the window and forget the diagram.
function M.stop()
  M.hide()
  vim.api.nvim_clear_autocmds({ group = augroup })
  vim.on_key(nil, on_key_ns)
  kitty.cleanup()
  state.frame, state.grid, state.diagram = nil, nil, nil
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

--- After jumping to code from the view: close the float (unless configured
--- otherwise), else return to the view to keep exploring.
function M.after_jump()
  if not valid_win() then
    return
  end
  if state.mode ~= "float" or (config.diagram.float or {}).close_on_jump ~= true then
    M.reveal(vim.api.nvim_get_current_win())
    vim.api.nvim_set_current_win(state.win)
    return
  end
  -- The jump answers a click: it may be the first click of a double-click
  -- (expand/collapse). Wait out the double-click time, and keep the float
  -- if it was one (or a drag followed).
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
  local d = state.diagram
  return {
    visible = on_this_tab(),
    mode = state.mode,
    uri = d and d.uri,
    error = d and d.error,
    cell = cw and ("%dx%d px"):format(cw, ch) or nil,
  }
end

return M
