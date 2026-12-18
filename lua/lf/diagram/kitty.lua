---@mod lf.diagram.kitty Images in the terminal with the kitty graphics protocol
---
--- Images are shown through Unicode placeholders (U+10EEEE): the buffer holds
--- placeholder cells whose foreground colour encodes the image id and whose
--- combining diacritics encode the row. The terminal draws the image there,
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

--- Placeholder text for an image of `rows`×`cols` cells: each line starts with
--- an explicit row/column; the following columns are inferred by the terminal.
---@param rows integer
---@param cols integer
---@return string[]
function M.placeholder_lines(rows, cols)
  local lines = {}
  local rest = M.PLACEHOLDER:rep(cols - 1)
  for r = 0, math.min(rows, M.MAX_ROWS) - 1 do
    lines[#lines + 1] = M.PLACEHOLDER .. diacritic(r) .. diacritic(0) .. rest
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

local detected ---@type { ok: boolean, terminal?: string, reason?: string }?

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
      detected = { ok = true, terminal = name .. " (through tmux)" }
    end
  else
    detected = { ok = true, terminal = name }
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
  if not ok then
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
    return fd and fd >= 0 and ffi.C.ioctl(fd, request, ws) == 0 and ws.ws_col > 0 and ws.ws_xpixel > 0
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

--- Write raw escape sequences to the terminal(s) of the attached UIs.
---@param seqs string[]
local function send(seqs)
  if #vim.api.nvim_list_uis() == 0 then
    return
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
end

local CHUNK = 4096

--- Escape sequences that transmit a PNG (base64) as image `id` and place it
--- virtually over `cols`×`rows` cells, replacing the previous image with that id.
---@param id integer
---@param png_b64 string
---@param cols integer
---@param rows integer
---@return string[]
function M.encode(id, png_b64, cols, rows)
  local seqs = {}
  local n = #png_b64
  for i = 1, math.max(n, 1), CHUNK do
    local more = (i + CHUNK <= n) and 1 or 0
    local keys = i == 1 and ("a=T,U=1,f=100,q=2,i=%d,c=%d,r=%d,m=%d"):format(id, cols, rows, more)
      or ("q=2,m=%d"):format(more)
    seqs[#seqs + 1] = "\027_G" .. keys .. ";" .. png_b64:sub(i, i + CHUNK - 1) .. "\027\\"
  end
  return seqs
end

--- Show a PNG (base64) as image `id` over `cols`×`rows` placeholder cells.
function M.show(id, png_b64, cols, rows)
  send(M.encode(id, png_b64, cols, rows))
end

--- Free image `id` in the terminal.
---@param id integer
function M.delete(id)
  send({ ("\027_Ga=d,d=I,q=2,i=%d\027\\"):format(id) })
end

--- Highlight attributes that make placeholder cells refer to image `id`.
---@param id integer
---@return vim.api.keyset.highlight
function M.highlight(id)
  return { fg = id, ctermfg = id % 256 }
end

--- A fresh image id: 24-bit with true colours, else 8-bit (the 256-colour index).
---@return integer
function M.new_id()
  if vim.o.termguicolors then
    return math.random(0x100, 0xFFFFFF)
  end
  return math.random(16, 255)
end

return M
