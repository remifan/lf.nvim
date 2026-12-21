---@mod lf.diagram.server Minimal HTTP + WebSocket server (RFC 6455) on vim.uv
---
--- Serves the static diagram viewer and exchanges JSON text messages with it.
--- Callbacks run in the main loop (safe to call the Neovim API).

local bit = require("bit")
local band, bor, bxor, bnot, lshift, rshift, rol, tobit =
  bit.band, bit.bor, bit.bxor, bit.bnot, bit.lshift, bit.rshift, bit.rol, bit.tobit

local M = {}

---------------------------------------------------------------------------
-- SHA-1 (only used for the WebSocket handshake)
---------------------------------------------------------------------------

local function be32(n)
  return string.char(band(rshift(n, 24), 255), band(rshift(n, 16), 255), band(rshift(n, 8), 255), band(n, 255))
end

---@param msg string
---@return string digest 20 raw bytes
function M.sha1(msg)
  local h0, h1, h2, h3, h4 = tobit(0x67452301), tobit(0xEFCDAB89), tobit(0x98BADCFE), tobit(0x10325476), tobit(0xC3D2E1F0)
  local bits = #msg * 8
  msg = msg .. "\128" .. string.rep("\0", (55 - #msg) % 64) .. be32(math.floor(bits / 2 ^ 32)) .. be32(bits % 2 ^ 32)
  local w = {}
  for chunk = 1, #msg, 64 do
    for i = 0, 15 do
      local b1, b2, b3, b4 = msg:byte(chunk + i * 4, chunk + i * 4 + 3)
      w[i] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
    end
    for i = 16, 79 do
      w[i] = rol(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
    end
    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 0, 79 do
      local f, k
      if i < 20 then
        f, k = bor(band(b, c), band(bnot(b), d)), 0x5A827999
      elseif i < 40 then
        f, k = bxor(b, c, d), 0x6ED9EBA1
      elseif i < 60 then
        f, k = bor(band(b, c), band(b, d), band(c, d)), 0x8F1BBCDC
      else
        f, k = bxor(b, c, d), 0xCA62C1D6
      end
      a, b, c, d, e = tobit(rol(a, 5) + f + e + k + w[i]), a, rol(b, 30), c, d
    end
    h0, h1, h2, h3, h4 = tobit(h0 + a), tobit(h1 + b), tobit(h2 + c), tobit(h3 + d), tobit(h4 + e)
  end
  return be32(h0) .. be32(h1) .. be32(h2) .. be32(h3) .. be32(h4)
end

local WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

function M.accept_key(key)
  return vim.base64.encode(M.sha1(key .. WS_GUID))
end

---------------------------------------------------------------------------
-- Frames
---------------------------------------------------------------------------

local OP = { cont = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10 }
M.OP = OP

--- Encode a (server → client, unmasked) frame header for a payload of `len` bytes.
function M.frame_header(opcode, len)
  if len < 126 then
    return string.char(0x80 + opcode, len)
  elseif len < 65536 then
    return string.char(0x80 + opcode, 126, rshift(len, 8), band(len, 255))
  end
  return string.char(0x80 + opcode, 127, 0, 0, 0, 0) .. be32(len)
end

local CHUNK = 4096
local MAX_MESSAGE = 32 * 1024 * 1024 -- bytes buffered for one message
local MAX_FRAGMENTS = 4096

local function unmask(data, m1, m2, m3, m4)
  local mask = { m1, m2, m3, m4 }
  local out = {}
  for i = 1, #data, CHUNK do
    local bytes = { data:byte(i, math.min(i + CHUNK - 1, #data)) }
    for k = 1, #bytes do
      bytes[k] = bxor(bytes[k], mask[(i + k - 2) % 4 + 1])
    end
    out[#out + 1] = string.char(unpack(bytes))
  end
  return table.concat(out)
end

--- Try to decode one frame from `buf` at `pos`.
---@return { fin: boolean, op: integer, payload: string }?, integer next_pos
function M.decode_frame(buf, pos)
  local avail = #buf - pos + 1
  if avail < 2 then
    return nil, pos
  end
  local b1, b2 = buf:byte(pos, pos + 1)
  local len, p = band(b2, 0x7f), pos + 2
  if len == 126 then
    if avail < 4 then
      return nil, pos
    end
    local x, y = buf:byte(p, p + 1)
    len, p = x * 256 + y, p + 2
  elseif len == 127 then
    if avail < 10 then
      return nil, pos
    end
    len = 0
    for i = 0, 7 do
      len = len * 256 + buf:byte(p + i)
    end
    p = p + 8
  end
  local masked = band(b2, 0x80) ~= 0
  local need = (p - pos) + (masked and 4 or 0) + len
  if avail < need then
    return nil, pos
  end
  local m1, m2, m3, m4
  if masked then
    m1, m2, m3, m4 = buf:byte(p, p + 3)
    p = p + 4
  end
  local payload = buf:sub(p, p + len - 1)
  if masked and len > 0 then
    payload = unmask(payload, m1, m2, m3, m4)
  end
  return { fin = band(b1, 0x80) ~= 0, op = band(b1, 0x0f), payload = payload }, p + len
end

---------------------------------------------------------------------------
-- HTTP
---------------------------------------------------------------------------

local MIME = {
  html = "text/html; charset=utf-8",
  js = "text/javascript; charset=utf-8",
  css = "text/css; charset=utf-8",
  svg = "image/svg+xml",
  png = "image/png",
  json = "application/json",
  ttf = "font/ttf",
  woff = "font/woff",
  woff2 = "font/woff2",
}

local function parse_request(head)
  local lines = vim.split(head, "\r\n", { plain = true })
  local method, target = (lines[1] or ""):match("^(%u+)%s+(%S+)%s+HTTP/1%.%d$")
  local headers = {}
  for i = 2, #lines do
    local k, v = lines[i]:match("^([^:]+):%s*(.-)%s*$")
    if k then
      headers[k:lower()] = v
    end
  end
  return method, target, headers
end

--- Only accept requests addressed to a loopback name or an IP literal (protects
--- against DNS rebinding), and WebSocket upgrades coming from our own page.
local function host_allowed(headers, extra_host)
  local host = headers.host
  if not host then
    return false
  end
  host = host:lower()
  -- [IPv6 literal] or name, then an optional port, and nothing else
  local v6 = host:match("^%[([%x:%.]+)%]:%d+$") or host:match("^%[([%x:%.]+)%]$")
  if v6 then
    return v6:find(":", 1, true) ~= nil and not v6:find(":::", 1, true)
  end
  local name = host:match("^([^:%[%]]+):%d+$") or host:match("^([^:%[%]]+)$")
  if not name then
    return false
  end
  return name == "localhost"
    or name == (extra_host and extra_host:lower())
    or name:match("^%d+%.%d+%.%d+%.%d+$") ~= nil
end

local function http_response(status, ctype, body)
  return {
    ("HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nCache-Control: no-cache\r\n"):format(
      status,
      ctype,
      #body
    ) .. "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n",
    body,
  }
end

---------------------------------------------------------------------------
-- Server
---------------------------------------------------------------------------

---@class lf.ws.Conn
---@field id integer
---@field sock uv.uv_tcp_t
---@field buf string
---@field ws boolean
---@field frag? { op: integer, parts: string[] }
---@field closed? boolean
---@field headers? table<string, string>  request headers of the WebSocket handshake (lower-case names)
---@field data table  free slot for the application

---@class lf.ws.Opts
---@field host string
---@field port integer
---@field root string            directory with the static files
---@field token? string          secret path prefix: only /<token>/... is served
---@field max_message? integer   bytes one message may take (default 32 MiB)
---@field on_open? fun(conn: lf.ws.Conn)
---@field on_message fun(conn: lf.ws.Conn, text: string)
---@field on_close? fun(conn: lf.ws.Conn)

---@class lf.ws.Server
---@field port integer
---@field conns table<integer, lf.ws.Conn>
local Server = {}
Server.__index = Server

local next_id = 0

---@param opts lf.ws.Opts
---@return lf.ws.Server? server, string? err
function M.start(opts)
  local self = setmetatable({ opts = opts, conns = {}, cache = {}, redirects = {} }, Server)
  self.max_message = opts.max_message or MAX_MESSAGE
  local tcp = assert(vim.uv.new_tcp())
  local ok, err = tcp:bind(opts.host, opts.port)
  if not ok then
    tcp:close()
    return nil, err
  end
  ok, err = tcp:listen(64, function(lerr)
    if lerr then
      return
    end
    local sock = vim.uv.new_tcp()
    if not sock or not tcp:accept(sock) then
      return sock and sock:close()
    end
    next_id = next_id + 1
    local conn = { id = next_id, sock = sock, buf = "", ws = false, data = {} }
    self.conns[conn.id] = conn
    sock:read_start(function(rerr, chunk)
      if rerr or not chunk then
        return self:_drop(conn)
      end
      conn.buf = conn.buf .. chunk
      self:_process(conn)
    end)
  end)
  if not ok then
    tcp:close()
    return nil, err
  end
  self.tcp = tcp
  self.port = tcp:getsockname().port
  return self
end

---@param conn lf.ws.Conn
function Server:_drop(conn)
  if conn.closed then
    return
  end
  conn.closed = true
  self.conns[conn.id] = nil
  if not conn.sock:is_closing() then
    conn.sock:read_stop()
    conn.sock:close()
  end
  if conn.ws and self.opts.on_close then
    vim.schedule(function()
      self.opts.on_close(conn)
    end)
  end
end

function Server:_write(conn, data, then_close)
  if conn.closed or conn.sock:is_closing() then
    return
  end
  if then_close then
    conn.sock:read_stop() -- nothing more to process from this one
    conn.done = true
  end
  conn.sock:write(data, function()
    if then_close then
      self:_drop(conn)
    end
  end)
end

--- The path of `target` below the token prefix, or nil if it lacks the token.
---@return string? path, boolean? bare  `bare`: /<token> without the slash
function Server:_strip_token(target)
  local path = target:gsub("[?#].*$", "")
  local token = self.opts.token
  if not token then
    return path
  end
  local prefix = "/" .. token
  if path == prefix then
    return nil, true
  end
  if path:sub(1, #prefix + 1) ~= prefix .. "/" then
    return nil
  end
  return path:sub(#prefix + 1)
end

function Server:_serve_static(conn, method, target, headers)
  if not host_allowed(headers, self.opts.host) then
    return self:_write(conn, http_response("403 Forbidden", "text/plain", "forbidden"), true)
  end
  if method ~= "GET" and method ~= "HEAD" then
    return self:_write(conn, http_response("405 Method Not Allowed", "text/plain", "method not allowed"), true)
  end
  local code = target:match("^/o/(%x+)$")
  local redirect = code and self.redirects[code]
  if redirect then
    self.redirects[code] = nil -- one use
    if vim.uv.now() <= redirect.expires then
      local resp = http_response("302 Found", "text/plain", "")
      resp[1] = resp[1]:gsub("\r\n\r\n$", ("\r\nLocation: %s\r\n\r\n"):format(redirect.location))
      return self:_write(conn, resp, true)
    end
  end
  local path, bare = self:_strip_token(target)
  if bare then
    local resp = http_response("301 Moved Permanently", "text/plain", "")
    resp[1] = resp[1]:gsub("\r\n\r\n$", ("\r\nLocation: /%s/\r\n\r\n"):format(self.opts.token))
    return self:_write(conn, resp, true)
  end
  if not path then
    return self:_write(conn, http_response("404 Not Found", "text/plain", "not found"), true)
  end
  if path == "/" or path == "" then
    path = "/index.html"
  end
  if path:find("..", 1, true) or not path:match("^/[%w%._%-/]+$") then
    return self:_write(conn, http_response("404 Not Found", "text/plain", "not found"), true)
  end
  local body = self.cache[path]
  if not body then
    local f = io.open(self.opts.root .. path, "rb")
    body = f and f:read("*a")
    if f then
      f:close()
    end
    self.cache[path] = body
  end
  if not body then
    return self:_write(conn, http_response("404 Not Found", "text/plain", "not found"), true)
  end
  local ctype = MIME[path:match("%.(%w+)$") or ""] or "application/octet-stream"
  local resp = http_response("200 OK", ctype, body)
  if method == "HEAD" then
    resp[2] = ""
  end
  self:_write(conn, resp, true)
end

function Server:_handshake(conn, method, target, headers)
  local host = (headers.host or ""):lower()
  local origin = headers.origin and headers.origin:lower()
  if not host_allowed(headers, self.opts.host) or (origin and origin ~= "http://" .. host and origin ~= "https://" .. host) then
    return self:_write(conn, http_response("403 Forbidden", "text/plain", "forbidden"), true)
  end
  if method ~= "GET" or self:_strip_token(target) ~= "/ws" then
    return self:_write(conn, http_response("404 Not Found", "text/plain", "not found"), true)
  end
  local key = headers["sec-websocket-key"]
  if not key then
    return self:_write(conn, http_response("400 Bad Request", "text/plain", "missing key"), true)
  end
  self:_write(
    conn,
    "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
      .. M.accept_key(key)
      .. "\r\n\r\n"
  )
  conn.ws = true
  conn.headers = headers
  if self.opts.on_open then
    vim.schedule(function()
      self.opts.on_open(conn)
    end)
  end
end

function Server:_process(conn)
  if conn.done then
    return
  end
  if not conn.ws then
    local s, e = conn.buf:find("\r\n\r\n", 1, true)
    if not s then
      if #conn.buf > 16384 then
        self:_drop(conn)
      end
      return
    end
    local head = conn.buf:sub(1, s - 1)
    conn.buf = conn.buf:sub(e + 1)
    local method, target, headers = parse_request(head)
    if not method then
      return self:_write(conn, http_response("400 Bad Request", "text/plain", "bad request"), true)
    end
    if (headers.upgrade or ""):lower() == "websocket" then
      self:_handshake(conn, method, target, headers)
    else
      return self:_serve_static(conn, method, target, headers)
    end
  end

  local pos = 1
  while conn.ws and not conn.closed and not conn.done do
    local frame, nextpos = M.decode_frame(conn.buf, pos)
    if not frame then
      break
    end
    pos = nextpos
    self:_on_frame(conn, frame)
  end
  conn.buf = conn.buf:sub(pos)
  -- what is left is one incomplete frame: no frame may exceed the limit
  -- (checked after the complete frames: one read can hold several)
  if #conn.buf > self.max_message + 14 and not conn.closed then
    return self:_drop(conn)
  end
end

function Server:_on_frame(conn, f)
  if f.op == OP.ping then
    return self:_write(conn, { M.frame_header(OP.pong, #f.payload), f.payload })
  elseif f.op == OP.pong then
    return
  elseif f.op == OP.close then
    return self:_write(conn, { M.frame_header(OP.close, #f.payload), f.payload }, true)
  end
  if f.op == OP.text or f.op == OP.binary then
    conn.frag = { op = f.op, parts = {}, size = 0 }
  elseif not (f.op == OP.cont and conn.frag) then
    return self:_drop(conn) -- protocol error
  end
  -- every fragment counts, the first one too; and not endless empty ones
  conn.frag.size = conn.frag.size + #f.payload
  table.insert(conn.frag.parts, f.payload)
  if conn.frag.size > self.max_message or #conn.frag.parts > MAX_FRAGMENTS then
    return self:_drop(conn)
  end
  if f.fin then
    local text = table.concat(conn.frag.parts)
    conn.frag = nil
    vim.schedule(function()
      if not conn.closed then
        self.opts.on_message(conn, text)
      end
    end)
  end
end

--- Make /o/<code> redirect once to `location`, within a minute: a link that
--- is worthless once the browser has followed it.
---@param code string
---@param location string
---@return boolean
function Server:add_redirect(code, location)
  self.redirects[code] = { location = location, expires = vim.uv.now() + 60000 }
  return true
end

--- Send a text message.
---@param conn lf.ws.Conn
---@param text string
function Server:send(conn, text)
  if conn.ws then
    self:_write(conn, { M.frame_header(OP.text, #text), text })
  end
end

---@param text string
function Server:broadcast(text)
  for _, conn in pairs(self.conns) do
    self:send(conn, text)
  end
end

function Server:close()
  for _, conn in pairs(self.conns) do
    if conn.ws then
      self:_write(conn, { M.frame_header(OP.close, 2), string.char(0x03, 0xE9) }, true) -- 1001 going away
    else
      self:_drop(conn)
    end
  end
  if self.tcp and not self.tcp:is_closing() then
    self.tcp:close()
  end
end

return M
