---@mod lf.diagram.kitty Images in the terminal with the kitty graphics protocol
---
--- Images are shown through Unicode placeholders (U+10EEEE): the buffer holds
--- placeholder cells whose foreground colour encodes the image id and whose
--- combining diacritics encode the row and column. The terminal draws the image there,
--- so it moves, scrolls, layers and hides exactly like text — in splits,
--- floats and through tmux (with `allow-passthrough on`).
--- See https://sw.kovidgoyal.net/kitty/graphics-protocol/#unicode-placeholders

local M = {}

M.PLACEHOLDER = "\u{10EEEE}"
M.MAX_ROWS = 297 -- number of row diacritics

-- Row/column diacritics (kitty's rowcolumn-diacritics.txt), as hex ranges.
local DIACRITIC_RANGES = [[
305 30D-30E 310 312 33D-33F 346 34A-34C 350-352 357 35B 363-36F 483-487 592-595
597-599 59C-5A1 5A8-5A9 5AB-5AC 5AF 5C4 610-617 657-65B 65D-65E 6D6-6DC 6DF-6E2
6E4 6E7-6E8 6EB-6EC 730 732-733 735-736 73A 73D 73F-741 743 745 747 749-74A 7EB-7F1
7F3 816-819 81B-823 825-827 829-82D 951 953-954 F82-F83 F86-F87 135D-135F 17DD 193A
1A17 1A75-1A7C 1B6B 1B6D-1B73 1CD0-1CD2 1CDA-1CDB 1CE0 1DC0-1DC1 1DC3-1DC9
1DCB-1DCC 1DD1-1DE6 1DFE 20D0-20D1 20D4-20D7 20DB-20DC 20E1 20E7 20E9 20F0
2CEF-2CF1 2DE0-2DFF A66F A67C-A67D A6F0-A6F1 A8E0-A8F1 AAB0 AAB2-AAB3 AAB7-AAB8
AABE-AABF AAC1 FE20-FE26 10A0F 10A38 1D185-1D189 1D1AA-1D1AD 1D242-1D244
]]

local diacritics ---@type string[]

local function diacritic(n)
  if not diacritics then
    diacritics = {}
    for item in DIACRITIC_RANGES:gmatch("%S+") do
      local a, b = item:match("^(%x+)%-(%x+)$")
      a, b = tonumber(a or item, 16), tonumber(b or item, 16)
      for cp = a, b do
        diacritics[#diacritics + 1] = vim.fn.nr2char(cp)
      end
    end
  end
  return diacritics[n + 1]
end

--- Placeholder text for an image of `rows`×`cols` cells. Every cell carries
--- its row and column: the terminal can only infer a bare cell from the cell
--- drawn just before it, so part of a line redrawn on its own (from the cursor
--- on, say) would otherwise show the wrong slice of the image or nothing.
--- Columns past the last diacritic are left to inference.
---@param rows integer
---@param cols integer
---@return string[]
function M.placeholder_lines(rows, cols)
  diacritic(0) -- build the table
  local explicit = math.min(cols, #diacritics)
  local lines = {}
  local cells = {}
  for r = 0, math.min(rows, M.MAX_ROWS) - 1 do
    local row = M.PLACEHOLDER .. diacritics[r + 1]
    for c = 1, explicit do
      cells[c] = row .. diacritics[c]
    end
    lines[#lines + 1] = table.concat(cells, "", 1, explicit) .. M.PLACEHOLDER:rep(cols - explicit)
  end
  return lines
end

---------------------------------------------------------------------------
-- Terminal detection
---------------------------------------------------------------------------

local function tmux(args)
  local ok, res = pcall(function()
    return vim.system(vim.list_extend({ "tmux" }, args), { text = true }):wait(1000)
  end)
  return ok and res.code == 0 and vim.trim(res.stdout or "") or nil
end

local detected ---@type { ok: boolean, name?: string, terminal?: string, reason?: string }?

--- Whether the terminal can show images through Unicode placeholders
--- (kitty ≥ 0.28, Ghostty), directly or through tmux.
---@return boolean ok, string description
function M.detect()
  if detected then
    return detected.ok, detected.reason or detected.terminal
  end
  local term
  if vim.env.TMUX then
    term = tmux({ "display-message", "-p", "#{client_termname}" }) or ""
  else
    term = vim.env.TERM or ""
    if vim.env.KITTY_WINDOW_ID then
      term = "xterm-kitty"
    elseif (vim.env.TERM_PROGRAM or ""):lower() == "ghostty" then
      term = "xterm-ghostty"
    end
  end
  local name = term:match("kitty") and "kitty" or term:match("ghostty") and "Ghostty"
  if not name then
    detected =
      { ok = false, reason = ("terminal %q has no kitty graphics placeholders (kitty or Ghostty needed)"):format(term) }
  elseif vim.env.TMUX then
    local pass = tmux({ "show-options", "-gv", "allow-passthrough" })
    if pass ~= "on" and pass ~= "all" then
      detected = { ok = false, reason = "tmux needs `set -g allow-passthrough on`" }
    else
      detected = { ok = true, name = name, terminal = name .. " (through tmux)" }
    end
  else
    detected = { ok = true, name = name, terminal = name }
  end
  return detected.ok, detected.reason or detected.terminal
end

---------------------------------------------------------------------------
-- Cell size
---------------------------------------------------------------------------

--- Size of a terminal cell in pixels (from the tty's TIOCGWINSZ).
---@return integer? width, integer? height
function M.cell_size()
  local ok, ffi = pcall(require, "ffi")
  if not ok or jit.os == "Windows" then -- (no ioctl there: callers fall back)
    return
  end
  pcall(
    ffi.cdef,
    [[
    struct lf_winsize { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; };
    int ioctl(int fd, unsigned long request, ...);
  ]]
  )
  local request = jit.os == "OSX" and 0x40087468 or 0x5413
  local ws = ffi.new("struct lf_winsize")
  local function query(fd)
    if not (fd and fd >= 0) then
      return false
    end
    local called, rc = pcall(ffi.C.ioctl, fd, request, ws)
    return called
      and rc == 0
      and ws.ws_col > 0
      and ws.ws_row > 0
      and ws.ws_xpixel > 0
      and ws.ws_ypixel > 0
  end
  local tty = vim.uv.fs_open("/dev/tty", "r", 0)
  local got = query(tty) or query(2) or query(1)
  if tty then
    vim.uv.fs_close(tty)
  end
  if got then
    return math.floor(ws.ws_xpixel / ws.ws_col), math.floor(ws.ws_ypixel / ws.ws_row)
  end
end

---------------------------------------------------------------------------
-- Output
---------------------------------------------------------------------------

--- Wrap an escape sequence for tmux passthrough.
---@param seq string
---@return string
function M.tmux_wrap(seq)
  return "\027Ptmux;" .. seq:gsub("\027", "\027\027") .. "\027\\"
end

--- Bytes tmux has thrown away so far because the terminal could not keep up
--- (nil outside tmux). tmux then redraws the panes from their text, but the
--- images in those bytes are lost.
---@param cb? fun(bytes: integer?) asynchronous if given
---@return integer? bytes
function M.tmux_discarded(cb)
  if not vim.env.TMUX then
    return cb and cb(nil) or nil
  end
  local cmd = { "tmux", "display-message", "-p", "#{client_discarded}" }
  local function parse(r)
    return r.code == 0 and tonumber(vim.trim(r.stdout or "")) or nil
  end
  if cb then
    local ok = pcall(vim.system, cmd, { text = true }, function(r)
      cb(parse(r))
    end)
    if not ok then -- (not `ok and nil or cb(nil)`: that calls cb every time)
      cb(nil)
    end
    return
  end
  local ok, r = pcall(function()
    return vim.system(cmd, { text = true }):wait(1000)
  end)
  return ok and parse(r) or nil
end

--- The tmux clients showing this pane, as a set of client process ids (nil
--- outside tmux or if tmux does not answer). A new one is a terminal that
--- has none of the images sent so far.
---@param cb fun(clients: table<string, true>?)
function M.tmux_clients(cb)
  if not vim.env.TMUX then
    return cb(nil)
  end
  local cmd = { "tmux", "list-clients", "-F", "#{client_pid}" }
  if vim.env.TMUX_PANE then
    vim.list_extend(cmd, { "-t", vim.env.TMUX_PANE }) -- (the session of this pane)
  end
  local ok = pcall(vim.system, cmd, { text = true }, function(r)
    if r.code ~= 0 then
      return cb(nil)
    end
    local set = {}
    for pid in (r.stdout or ""):gmatch("%d+") do
      set[pid] = true
    end
    cb(set)
  end)
  if not ok then
    cb(nil)
  end
end

--- Write raw escape sequences to the terminal(s) of the attached UIs.
---@param seqs string[]
---@return integer bytes
local function send(seqs)
  if #vim.api.nvim_list_uis() == 0 then
    return 0
  end
  if vim.env.TMUX then
    seqs = vim.tbl_map(M.tmux_wrap, seqs)
  end
  local data = table.concat(seqs)
  if vim.api.nvim_ui_send then
    vim.api.nvim_ui_send(data)
  else
    vim.fn.chansend(vim.v.stderr, data)
  end
  return #data
end

local CHUNK = 4096

--- Escape sequences carrying a graphics command with `keys` and an inline PNG
--- (base64), split into chunks; `more_keys` go into every further chunk.
---@param keys string
---@param png_b64 string
---@param more_keys? string
---@return string[]
local function inline(keys, png_b64, more_keys)
  local seqs = {}
  local n = #png_b64
  local cont = more_keys and (more_keys .. ",") or ""
  for i = 1, math.max(n, 1), CHUNK do
    local more = (i + CHUNK <= n) and 1 or 0
    local k = i == 1 and ("%s,q=2,m=%d"):format(keys, more) or ("%sq=2,m=%d"):format(cont, more)
    seqs[#seqs + 1] = "\027_G" .. k .. ";" .. png_b64:sub(i, i + CHUNK - 1) .. "\027\\"
  end
  return seqs
end

--- Escape sequences that transmit a PNG (base64) inline as image `id` and
--- place it virtually over `cols`×`rows` cells, replacing the previous image
--- with that id.
---@param id integer
---@param png_b64 string
---@param cols integer
---@param rows integer
---@return string[]
function M.encode(id, png_b64, cols, rows)
  return inline(("a=T,U=1,f=100,i=%d,c=%d,r=%d"):format(id, cols, rows), png_b64)
end

---------------------------------------------------------------------------
-- Transfer: temporary files when the terminal runs on this machine (one tiny
-- escape sequence per frame), inline data otherwise (e.g. over SSH).
---------------------------------------------------------------------------

-- Frame files the terminal may not have read yet (it deletes each one it
-- reads); older ones than this are removed as new frames are written.
local IN_FLIGHT = 8
local written = {} ---@type string[]
local file_dir ---@type string|false?

--- Directory for frame files: memory-backed /dev/shm if available. The
--- terminal only accepts temporary files from such directories.
local function frame_dir()
  if file_dir == nil then
    file_dir = false
    for _, dir in ipairs({ "/dev/shm", vim.uv.os_tmpdir(), "/tmp" }) do
      if dir and vim.uv.fs_access(dir, "W") then
        file_dir = dir
        break
      end
    end
  end
  return file_dir
end

--- Write a frame to a new file only this user can read, under a random name
--- (the directory is shared: no predictable name to read or plant a link at).
---@param data string
---@return string? path
local function write_frame(data)
  for _ = 1, 3 do
    local rnd = require("lf.util").random_hex(8)
    if not rnd then
      return nil
    end
    -- the name must contain "tty-graphics-protocol" for the terminal to delete it
    local path = ("%s/lf-nvim-tty-graphics-protocol-%s.png"):format(frame_dir(), rnd)
    local fd = vim.uv.fs_open(path, "wx", tonumber("600", 8)) -- O_CREAT|O_EXCL: never an existing file or link
    if fd then
      local wrote = vim.uv.fs_write(fd, data, 0)
      vim.uv.fs_close(fd)
      if wrote ~= #data then
        os.remove(path)
        return nil
      end
      written[#written + 1] = path
      while #written > IN_FLIGHT do
        os.remove(table.remove(written, 1)) -- (gone already if the terminal read it)
      end
      return path
    end
  end
end

--- How frames reach the terminal: "file" or "stream" (`diagram.transfer`;
--- "auto" streams over SSH, where the terminal cannot see our files).
---@return "file"|"stream"
function M.transfer()
  local mode = require("lf.config").diagram.transfer or "auto"
  if mode == "auto" then
    local ssh = vim.env.SSH_CONNECTION or vim.env.SSH_CLIENT or vim.env.SSH_TTY
    mode = (ssh or not frame_dir()) and "stream" or "file"
  end
  return mode == "file" and frame_dir() and "file" or "stream"
end

--- Escape sequences for a graphics command with `keys` carrying a PNG, as a
--- temporary file or inline depending on |M.transfer()|.
---@param keys string
---@param png_b64 string
---@param more_keys? string keys repeated in every chunk of inline data
---@return string[]
local function transmit(keys, png_b64, more_keys)
  if M.transfer() == "file" then
    local path = write_frame(vim.base64.decode(png_b64))
    if path then
      return { ("\027_G%s,t=t,q=2;%s\027\\"):format(keys, vim.base64.encode(path)) }
    end
  end
  return inline(keys, png_b64, more_keys)
end

--- Pixel size of a PNG (base64) from its IHDR chunk.
---@param png_b64 string
---@return integer? width, integer? height
local function png_size(png_b64)
  local ok, head = pcall(vim.base64.decode, png_b64:sub(1, 32))
  if not ok or #head < 24 or head:sub(2, 4) ~= "PNG" then
    return
  end
  local function u32(i)
    local a, b, c, d = head:byte(i, i + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

-- Images shown so far, by id: their placement and which animation frame is
-- on screen. kitty keeps two frames per image and swaps them, so the old
-- picture stays up until the new one has fully arrived — no flicker, and a
-- frame cut short on the way (tmux drops output to slow clients) is never
-- shown. Other terminals get the whole image replaced each time.
local images = {} ---@type table<integer, { cols: integer, rows: integer, w: integer, h: integer, frames: integer, current: integer }>

--- Show a PNG (base64) as image `id` over `cols`×`rows` placeholder cells.
---@param id integer
---@param png_b64 string
---@param cols integer
---@param rows integer
---@return integer bytes written to the terminal
--- Whether the terminal already shows image `id` at this size, so that a
--- frame of this size replaces its pixels without a new transmission.
---@param id integer
---@param png_b64 string
---@param cols integer
---@param rows integer
---@return boolean
function M.placed(id, png_b64, cols, rows)
  local img = images[id]
  if not img or img.cols ~= cols or img.rows ~= rows then
    return false
  end
  local w, h = png_size(png_b64)
  return img.w == w and img.h == h
end

function M.show(id, png_b64, cols, rows)
  if #vim.api.nvim_list_uis() == 0 then
    return 0
  end
  local w, h = png_size(png_b64)
  local img = images[id]
  local seqs
  if detected and detected.name == "kitty" and M.placed(id, png_b64, cols, rows) then
    -- draw into the frame not on screen, then flip to it
    local target = img.current == 1 and 2 or 1
    local new = target > img.frames
    local keys = new and ("a=f,i=%d,f=100,z=1"):format(id) or ("a=f,i=%d,r=%d,f=100,x=0,y=0,X=1"):format(id, target)
    -- kitty treats chunks without a=f as a plain transmission: the frame would be lost
    seqs = transmit(keys, png_b64, new and "a=f" or ("a=f,r=%d"):format(target))
    seqs[#seqs + 1] = ("\027_Ga=a,i=%d,s=1,c=%d,q=2\027\\"):format(id, target)
    img.frames, img.current = math.max(img.frames, target), target
  else
    seqs = transmit(("a=T,U=1,f=100,i=%d,c=%d,r=%d"):format(id, cols, rows), png_b64)
    images[id] = { cols = cols, rows = rows, w = w, h = h, frames = 1, current = 1 }
  end
  return send(seqs)
end

--- Forget what the terminal was sent: the next |M.show()| of each image is a
--- full transmission (for a terminal that may not have the images, e.g. a new
--- one attached to tmux).
function M.forget()
  images = {}
end

--- Remove frame files the terminal has not picked up.
function M.cleanup()
  for _, path in ipairs(written) do
    os.remove(path)
  end
  written = {}
end

--- Free image `id` in the terminal.
---@param id integer
function M.delete(id)
  images[id] = nil
  send({ ("\027_Ga=d,d=I,q=2,i=%d\027\\"):format(id) })
end

--- Highlight attributes that make placeholder cells refer to image `id`.
---@param id integer
---@return vim.api.keyset.highlight
function M.highlight(id)
  -- nocombine: other highlights on these cells (the cursor line, a plugin
  -- underlining the "word" under the cursor, ...) must not draw over the image
  return { fg = id, ctermfg = id % 256, nocombine = true }
end

--- A random integer in [lo, hi]. Not from math.random: Neovim does not seed
--- it, so every instance would pick the same ids, and two of them showing
--- images in one terminal (tmux windows, say) would replace and delete each
--- other's.
local function random(lo, hi)
  local ok, bytes = pcall(vim.uv.random, 4)
  if not ok or type(bytes) ~= "string" or #bytes ~= 4 then
    return math.random(lo, hi)
  end
  local a, b, c, d = bytes:byte(1, 4)
  return lo + (((a * 256 + b) * 256 + c) * 256 + d) % (hi - lo + 1)
end

--- A fresh image id: 24-bit with true colours, else 8-bit (the 256-colour index).
---@return integer
function M.new_id()
  if vim.o.termguicolors then
    return random(0x100, 0xFFFFFF)
  end
  return random(16, 255)
end

return M
