-- Headless test suite: nvim --headless -u NONE -i NONE -l tests/run.lua
-- Runs in throw-away XDG directories; needs a C compiler for the parser tests.

local root = vim.fs.dirname(vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p"))))
local tmp = vim.fn.tempname()
for _, x in ipairs({ "DATA", "CACHE", "STATE", "CONFIG" }) do
  vim.env["XDG_" .. x .. "_HOME"] = tmp .. "/" .. x:lower()
end
vim.env.LF_LSP_JAR = nil
-- Never touch the user's real data directory.
assert(vim.startswith(vim.fn.stdpath("data"), tmp), "stdpath('data') is not isolated: " .. vim.fn.stdpath("data"))
vim.opt.rtp:prepend(root)
vim.cmd("filetype plugin indent on")
vim.cmd("runtime plugin/lf.lua")
local fixtures = root .. "/tests/fixtures/src"

local messages = {}
vim.notify = function(msg)
  messages[#messages + 1] = msg
end

local failures, count = 0, 0
local function test(name, fn)
  count = count + 1
  local ok, err = xpcall(fn, debug.traceback)
  if ok then
    print("ok   " .. name)
  else
    failures = failures + 1
    print("FAIL " .. name .. "\n" .. tostring(err))
  end
end

local function eq(a, b, what)
  if not vim.deep_equal(a, b) then
    error(("%s: expected %s, got %s"):format(what or "value", vim.inspect(b), vim.inspect(a)), 2)
  end
end

---------------------------------------------------------------------------
-- Pure units
---------------------------------------------------------------------------

test("config migrates legacy options", function()
  local config = require("lf.config")
  config.setup({ enable_lsp = false, ui = { use_telescope = true }, build = { show_progress = false } })
  eq(config.lsp.enabled, false, "lsp.enabled")
  eq(config.build.progress, false, "build.progress")
  eq(config.options.ui, nil, "ui")
  config.setup({ ui = { progress_style = "notify" } })
  eq(config.build.progress, "notify", "ui.progress_style without a build table")
  config.setup({})
end)

test("config rejects invalid options", function()
  local config = require("lf.config")
  config.setup({ diagram = { port = "x" } })
  eq(config.diagram.port, 8765, "port kept")
  assert(messages[#messages]:find("invalid configuration"), "error reported")
end)

test("build args are encoded as target properties", function()
  local b = require("lf.build")
  eq(b.encode_args(nil), "")
  eq(vim.json.decode(b.encode_args({ "build-type=Release", "fast", "workers=4", "logging=debug" })), {
    properties = { ["build-type"] = "Release", fast = true, workers = 4, logging = "debug" },
  })
  eq(b.encode_args({ '{"properties":{"fast":true}}' }), '{"properties":{"fast":true}}')
  local json, err = b.encode_args({ "not valid" })
  eq(json, nil)
  assert(err)
  eq(b.complete("build-t"), { "build-type=" })
end)

test("AST pretty printer", function()
  local lines = require("lf.ast").format('(Model (target "C") (reactors (Reactor "Main" ("a b" 1) ())))')
  eq(lines, { '(Model (target "C") (reactors (Reactor "Main" ("a b" 1) ())))' })
  local long = "(Model " .. string.rep('(Reactor "SomeLongReactorName" (x 1)) ', 4) .. ")"
  local out = require("lf.ast").format(long)
  eq(out[1], "(Model")
  eq(#out, 5)
end)

test("lsp.jar_path: a pattern matching several jars picks the newest", function()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  for _, v in ipairs({ "0.12.1", "0.13.0", "0.9.0" }) do
    vim.fn.writefile({}, dir .. "/lsp-" .. v .. "-all.jar")
  end
  local config = require("lf.config")
  local saved = config.lsp.jar_path
  config.lsp.jar_path = dir .. "/lsp-*-all.jar"
  local jar, source = require("lf.lsp").find_jar()
  config.lsp.jar_path = saved
  vim.fn.delete(dir, "rf")
  eq(jar and vim.fs.basename(jar), "lsp-0.13.0-all.jar")
  eq(source, "lsp.jar_path")
end)

test("downloads are checked against their published checksum", function()
  if vim.fn.executable("curl") == 0 then
    return
  end
  local util = require("lf.util")
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, "p")
  local data = "\0\1binary\255" .. string.rep("x", 5000)
  local f = assert(io.open(dir .. "/a.bin", "wb"))
  f:write(data)
  f:close()
  local function get(sum)
    os.remove(dir .. "/a.bin.sha256")
    if sum then
      vim.fn.writefile({ sum }, dir .. "/a.bin.sha256")
    end
    local dest, done = dir .. "/out/a.bin", nil
    os.remove(dest)
    util.download("file://" .. dir .. "/a.bin", dest, function(err)
      done = err or false
    end)
    vim.wait(5000, function()
      return done ~= nil
    end)
    return done, util.read_file(dest)
  end
  local want = "37c9adc7b62c04b673b0877958db82ec8cd11b7b8581ee9927e205f1fb033da3" -- (Python's hashlib)
  local by_nvim
  util.sha256_file(dir .. "/a.bin", function(h)
    by_nvim = h or false
  end)
  vim.wait(5000, function()
    return by_nvim ~= nil
  end)
  eq(by_nvim, want, "hashed")
  -- the same with Neovim's sha256() unable to take binary data (0.11)
  local sha256 = vim.fn.sha256
  vim.fn.sha256 = function(s)
    assert(not s:find("\0", 1, true), "E976: Using a Blob as a String")
    return sha256(s)
  end
  local by_tool
  local ok_tool, tool_err = pcall(function()
    util.sha256_file(dir .. "/a.bin", function(h)
      by_tool = h or false
    end)
    vim.wait(5000, function()
      return by_tool ~= nil
    end)
  end)
  vim.fn.sha256 = sha256
  assert(ok_tool, tool_err)
  eq(by_tool, want, "an external tool hashes binary data")
  local err, got = get(want)
  eq(err, false, "verified download")
  eq(got, data)
  err, got = get(vim.fn.sha256("something else"))
  assert(err and err:find("checksum"), tostring(err))
  eq(got, nil, "a mismatching file is not kept")
  err, got = get(nil)
  assert(err and err:find("a%.bin%.sha256 failed"), "names the missing checksum: " .. tostring(err))
  eq(got, nil)
  err, got = get("not a checksum")
  assert(err and err:find("no valid checksum"), tostring(err))
  eq(got, nil)
  eq(#vim.fn.glob(dir .. "/out/*.part", true, true), 0, "no partial files left")
  vim.fn.delete(dir, "rf")
end)

test("util.jump stays in the current tab page", function()
  local util = require("lf.util")
  local file = fixtures .. "/Hello.lf"
  local first = vim.api.nvim_get_current_tabpage()
  -- (opening an LF file would start a parser download: the compile test
  -- below must compile, not find a download running)
  require("lf.config").setup({ syntax = { auto_install = false } })
  local ok, err = pcall(function()
    vim.cmd("tabnew " .. vim.fn.fnameescape(file)) -- shown in another tab page
    vim.cmd("tabnew")
    local here = vim.api.nvim_get_current_tabpage()
    util.jump(file, { line = 2, character = 0 })
    eq(vim.api.nvim_get_current_tabpage(), here, "no switch to the other tab page")
    eq(vim.api.nvim_buf_get_name(0), file)
    eq(vim.api.nvim_win_get_cursor(0)[1], 3)
  end)
  vim.api.nvim_set_current_tabpage(first)
  vim.cmd("silent! tabonly")
  require("lf.config").setup({})
  assert(ok, err)
end)

test("util helpers", function()
  local util = require("lf.util")
  eq(util.relative("/p/src", "/p/src/lib/A.lf"), "lib/A.lf")
  eq(util.relative("/p/src/sub", "/p/src/lib/A.lf"), "../lib/A.lf")
  eq(vim.fs.basename(util.newest_jar({ "/x/lsp-0.13.0-all.jar", "/x/lsp-0.9.0-all.jar", "/x/lsp-0.12.1-all.jar" })), "lsp-0.13.0-all.jar")
  -- :LFLspInstall! lists versions newest first, with many and equal names
  local jars = {}
  for _, v in ipairs({ "0.9.0", "0.10.0", "0.11.0", "0.12.0", "0.12.1", "0.13.0", "0.14.0", "0.13.0", "custom" }) do
    jars[#jars + 1] = "lsp-" .. v .. "-all.jar"
  end
  table.sort(jars, function(a, b)
    return util.jar_older(b, a)
  end)
  eq(table.concat(jars, " "), table.concat({ "lsp-0.14.0-all.jar", "lsp-0.13.0-all.jar", "lsp-0.13.0-all.jar",
    "lsp-0.12.1-all.jar", "lsp-0.12.0-all.jar", "lsp-0.11.0-all.jar", "lsp-0.10.0-all.jar", "lsp-0.9.0-all.jar",
    "lsp-custom-all.jar" }, " "))
  local bufnr = vim.fn.bufadd(fixtures .. "/lib/Lib.lf")
  eq(util.project_root(bufnr), vim.fs.dirname(fixtures), "root is the parent of src/")
end)

test("util.is_inside compares whole path components", function()
  local util = require("lf.util")
  local base = tmp .. "/inside"
  vim.fn.mkdir(base .. "/plugin/queries", "p")
  vim.fn.mkdir(base .. "/plugin-data", "p")
  eq(util.is_inside(base .. "/plugin/queries", base .. "/plugin"), true, "subdirectory")
  eq(util.is_inside(base .. "/plugin", base .. "/plugin"), true, "itself")
  eq(util.is_inside(base .. "/plugin-data", base .. "/plugin"), false, "a sibling with the same prefix")
  eq(util.is_inside(base .. "/missing", base .. "/plugin"), false, "a path that doesn't exist")
  if vim.fn.has("win32") == 0 then
    vim.uv.fs_symlink(base .. "/plugin", base .. "/link")
    eq(util.is_inside(base .. "/link/queries", base .. "/plugin"), true, "through a link")
  end
end)

test("websocket primitives", function()
  local S = require("lf.diagram.server")
  local function hex(s)
    return (s:gsub(".", function(c)
      return ("%02x"):format(c:byte())
    end))
  end
  eq(hex(S.sha1("abc")), "a9993e364706816aba3e25717850c26c9cd0d89d")
  eq(hex(S.sha1(string.rep("a", 1000))), "291e9a6c66994949b57ba5e650361e98fc36b1ba")
  eq(S.accept_key("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  for _, n in ipairs({ 0, 1, 125, 126, 65535, 65536, 200000 }) do
    local payload = string.rep("x", n)
    local frame, pos = S.decode_frame(S.frame_header(S.OP.text, n) .. payload .. "tail", 1)
    eq(frame and frame.payload == payload, true, "frame of " .. n)
    eq(pos, #S.frame_header(S.OP.text, n) + n + 1)
  end
  eq(S.decode_frame(S.frame_header(S.OP.text, 300) .. "short", 1), nil, "incomplete frame")
end)

---------------------------------------------------------------------------
-- Integration: HTTP + WebSocket server (with a tiny Lua client)
---------------------------------------------------------------------------

local function ws_client(port, headers, path)
  local S = require("lf.diagram.server")
  local c = { buf = "", frames = {}, status = nil }
  local sock = vim.uv.new_tcp()
  sock:connect("127.0.0.1", port, function()
    sock:read_start(function(_, data)
      if not data then
        c.closed = true
        return
      end
      c.buf = c.buf .. data
      if not c.status then
        local e = c.buf:find("\r\n\r\n", 1, true)
        if not e then
          return
        end
        c.status = c.buf:match("^HTTP/1.1 (%d+)")
        c.buf = c.buf:sub(e + 4)
      end
      while true do
        local f, nxt = S.decode_frame(c.buf, 1)
        if not f then
          break
        end
        c.frames[#c.frames + 1] = f.payload
        c.buf = c.buf:sub(nxt)
      end
    end)
    sock:write(
      "GET " .. (path or "/ws") .. " HTTP/1.1\r\nHost: "
        .. (headers.host or ("127.0.0.1:" .. port))
        .. "\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        .. (headers.origin and ("Origin: " .. headers.origin .. "\r\n") or "")
        .. "\r\n"
    )
  end)
  function c.send(text)
    local mask = { 1, 2, 3, 4 }
    local hdr = S.frame_header(S.OP.text, #text)
    hdr = hdr:sub(1, 1) .. string.char(hdr:byte(2) + 128) .. hdr:sub(3) .. string.char(unpack(mask))
    local out = {}
    for i = 1, #text do
      out[i] = string.char(bit.bxor(text:byte(i), mask[(i - 1) % 4 + 1]))
    end
    sock:write(hdr .. table.concat(out))
  end
  --- A masked frame; `fin = false` leaves the message open for more.
  local function frame(op, payload, fin)
    local hdr = S.frame_header(op, #payload)
    local b1 = fin == false and bit.band(hdr:byte(1), 0x7f) or hdr:byte(1)
    return string.char(b1, hdr:byte(2) + 128) .. hdr:sub(3) .. "\0\0\0\0" .. payload
  end
  function c.send_frame(op, payload, fin)
    sock:write(frame(op, payload, fin))
  end
  --- Several frames in one write, as the server may read them at once.
  ---@param frames { [1]: integer, [2]: string, [3]: boolean? }[]
  function c.send_frames(frames)
    sock:write(table.concat(vim.tbl_map(function(f)
      return frame(f[1], f[2], f[3])
    end, frames)))
  end
  function c.close()
    if not sock:is_closing() then
      sock:close()
    end
  end
  return c
end

test("diagram server: static files, websocket echo, origin checks", function()
  local S = require("lf.diagram.server")
  local dir = tmp .. "/www"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  local srv
  srv = assert(S.start({
    host = "127.0.0.1",
    port = 0,
    root = dir,
    token = "s3cr3t",
    on_message = function(conn, text)
      srv:send(conn, "echo:" .. text)
    end,
  }))

  local function http(path, host)
    local res
    vim.system(
      -- (--path-as-is: curl would resolve /../ itself; -i, not -w '%{http_code}':
      -- MSYS2's curl on Windows expands the braces)
      { "curl", "-s", "-i", "--path-as-is", "-H", "Host: " .. (host or "localhost"), ("http://127.0.0.1:%d%s"):format(srv.port, path) },
      { text = true },
      function(r)
        local out = (r.stdout or ""):gsub("\r\n", "\n")
        local code = out:match("^HTTP/%S+ (%d+)") or "?"
        res = (out:match("\n\n(.*)$") or "") .. "\n" .. code
      end
    )
    vim.wait(5000, function()
      return res ~= nil
    end)
    return res
  end
  if vim.fn.executable("curl") == 1 then
    assert(http("/s3cr3t/"):find("viewer"), "index served")
    assert(http("/s3cr3t"):find("301$"), "redirect to the directory")
    assert(http("/"):find("404$"), "nothing without the token")
    assert(http("/index.html"):find("404$"), "nothing without the token")
    assert(http("/wrong/"):find("404$"), "nothing with another token")
    assert(http("/s3cr3t/../../etc/passwd"):find("404$"), "no traversal")
    assert(http("/s3cr3t/", "attacker.example"):find("403$"), "DNS rebinding blocked")
    assert(http("/s3cr3t/", "LOCALHOST"):find("viewer"), "host names are case-insensitive")
    assert(http("/s3cr3t/", "[evil:host]"):find("403$"), "only real IPv6 literals")
    assert(http("/s3cr3t/", "[::1].evil.example"):find("403$"), "nothing after an IPv6 literal")
    assert(http("/s3cr3t/", "[::1]:8765"):find("viewer"), "IPv6 literal with a port")
    assert(http("/s3cr3t/", "localhost:x"):find("403$"), "a port is a number")
    srv:add_redirect("c0de", "/s3cr3t/")
    assert(http("/o/c0de"):find("302$"), "the one-time link redirects")
    assert(http("/o/c0de"):find("404$"), "once")
  end

  local function status(c)
    vim.wait(3000, function()
      return c.status ~= nil
    end)
    return c.status
  end
  local origin = { origin = "http://127.0.0.1:" .. srv.port }
  local tokenless = ws_client(srv.port, origin)
  eq(status(tokenless), "404", "no WebSocket without the token")
  tokenless.close()
  local good = ws_client(srv.port, origin, "/s3cr3t/ws")
  vim.wait(3000, function()
    return good.status ~= nil
  end)
  eq(good.status, "101")
  local big = string.rep("é", 40000)
  good.send("hi")
  good.send(big)
  vim.wait(3000, function()
    return #good.frames == 2
  end)
  eq(good.frames, { "echo:hi", "echo:" .. big })

  local evil = ws_client(srv.port, { origin = "http://evil.example" }, "/s3cr3t/ws")
  vim.wait(3000, function()
    return evil.status ~= nil
  end)
  eq(evil.status, "403")
  good.close()
  evil.close()
  srv:close()

  -- every fragment counts towards the size limit, the first one too
  local small = assert(S.start({
    host = "127.0.0.1",
    port = 0,
    root = dir,
    token = "s3cr3t",
    max_message = 1000,
    on_message = function(conn, text)
      srv:send(conn, "got " .. #text)
    end,
  }))
  srv = small
  local function client()
    local c = ws_client(small.port, { origin = "http://127.0.0.1:" .. small.port }, "/s3cr3t/ws")
    eq(status(c), "101")
    return c
  end
  local fits = client()
  fits.send_frames({ { S.OP.text, string.rep("a", 500), false }, { S.OP.cont, string.rep("b", 500), true } })
  vim.wait(3000, function()
    return #fits.frames == 1
  end)
  eq(fits.frames, { "got 1000" }, "a message of the limit, in two fragments")
  local over = client()
  over.send_frame(S.OP.text, string.rep("a", 600), false)
  over.send_frame(S.OP.cont, string.rep("b", 600), true)
  vim.wait(3000, function()
    return over.closed
  end)
  eq(over.closed, true, "dropped: 1200 bytes in two fragments")
  eq(over.frames, {})
  fits.close()
  over.close()
  small:close()
end)

---------------------------------------------------------------------------
-- Integration: tree-sitter parser, queries and injections
---------------------------------------------------------------------------

local ts = require("lf.treesitter")

test("parser compiles from the bundled sources; legacy queries are removed", function()
  local legacy = vim.fn.stdpath("data") .. "/site/queries/lf"
  vim.fn.mkdir(legacy, "p")
  vim.fn.writefile({ "; Lingua Franca highlights (old copy)" }, legacy .. "/highlights.scm")
  vim.fn.writefile({ "; Lingua Franca injections (old copy)" }, legacy .. "/injections.scm")
  vim.fn.writefile({ "; my own query" }, legacy .. "/mine.scm")
  eq(ts.busy(), false, "no other install running (it would answer for this one)")
  local done
  ts.install({ compile = true, force = true, on_done = function(ok)
    done = ok
  end })
  vim.wait(120000, function()
    return done ~= nil
  end, 100)
  eq(done, true, "install succeeded: " .. table.concat(messages, "\n"))
  eq(ts.is_current(), true)
  assert(vim.treesitter.language.add("lf", { path = ts.parser_path() }))
  eq(vim.fn.filereadable(legacy .. "/highlights.scm") + vim.fn.filereadable(legacy .. "/injections.scm"), 0, "legacy copy removed")
  eq(vim.fn.filereadable(legacy .. "/mine.scm"), 1, "a file of the user's is kept")
  vim.fn.delete(legacy, "rf")
  eq(vim.fn.filereadable(root .. "/queries/lf/highlights.scm"), 1, "bundled queries kept")
end)

test("grammar: code blocks, strings and char literals end where upstream's do", function()
  local function parse(src)
    return vim.treesitter.get_string_parser(src, "lf"):parse()[1]:root()
  end
  local states = vim.treesitter.query.parse("lf", "(state_var) @s")
  local function count(src)
    local root, n = parse(src), 0
    assert(not root:has_error(), "parses: " .. src)
    for _ in states:iter_captures(root, src) do
      n = n + 1
    end
    return n
  end
  -- a body ends at the first =}, whatever comes before it
  for _, body in ipairs({ "x++", "int*", "a /* note */", "x /= 2; ", "a =", "" }) do
    count(("target C\nmain reactor { reaction(startup) {=%s=} }"):format(body))
  end
  eq(count("target Cpp\nmain reactor { state v: {= std::vector<std::vector<int>>=} }"), 1)
  -- a """ string ends at the first """
  eq(count('target Python\nmain reactor { state a = """one"""\n state b = 1\n state c = """two""" }'), 3)
  -- char literals: one character or one escape
  for _, c in ipairs({ "'a'", "'\\n'", "'\\''" }) do
    eq(count(("target C\nmain reactor { state c: char = %s }"):format(c)), 1, c)
  end
end)

test("all queries are valid for the grammar", function()
  for _, f in ipairs(vim.fn.glob(root .. "/queries/lf/*.scm", false, true)) do
    local name = vim.fn.fnamemodify(f, ":t:r")
    local ok, err = pcall(vim.treesitter.query.parse, "lf", table.concat(vim.fn.readfile(f), "\n"))
    assert(ok, name .. ": " .. tostring(err))
  end
end)

local function open(file)
  vim.cmd("edit " .. vim.fn.fnameescape(file))
  local parser = vim.treesitter.get_parser(0, "lf")
  parser:parse(true)
  return parser
end

test("LF buffer: filetype, options, highlighting, C injection", function()
  local parser = open(fixtures .. "/Hello.lf")
  eq(vim.bo.filetype, "lf")
  eq(vim.bo.commentstring, "// %s")
  eq(vim.bo.shiftwidth, 4)
  assert(vim.treesitter.highlighter.active[vim.api.nvim_get_current_buf()], "highlighter active")
  eq(parser:trees()[1]:root():has_error(), false, "parses without errors")
  eq(ts.injection_language(0), "c")
  local child = parser:children().c
  assert(child, "c injection")
  -- The injected range excludes the {= =} delimiters.
  local _, col = child:trees()[1]:root():range()
  eq(vim.api.nvim_buf_get_lines(0, 10, 11, false)[1]:sub(col + 1, col + 6), "lf_set")
  local caps = vim.tbl_map(function(c)
    return c.capture
  end, vim.treesitter.get_captures_at_pos(0, 6, 0))
  assert(vim.tbl_contains(caps, "keyword.type"), "`reactor` keyword captured: " .. vim.inspect(caps))
end)

test(".ulf without target parses; no injection", function()
  local parser = open(fixtures .. "/Untargeted.ulf")
  eq(vim.bo.filetype, "lf")
  eq(parser:trees()[1]:root():has_error(), false)
  eq(ts.injection_language(0), nil)
  vim.b.lf_target_language = "Python"
  eq(ts.injection_language(0), "python", "buffer override")
  vim.b.lf_target_language = nil
  eq(ts.injection_language(0), nil, "removing the override takes effect without an edit")
end)

test("target detection follows the target declaration", function()
  open(fixtures .. "/Py.lf")
  eq(ts.declared_target(0), "Python")
  eq(ts.injection_language(0), "python")
end)

test("build: a server that stops mid-build doesn't block the next build", function()
  local b, lsp = require("lf.build"), require("lf.lsp")
  local saved = lsp.require_client
  local replies = {}
  local fake = { id = 4242, accept = true }
  function fake:request(_, _, cb)
    replies[#replies + 1] = cb
    return self.accept
  end
  lsp.require_client = function()
    return fake
  end
  local ok, err = pcall(function()
    open(fixtures .. "/Hello.lf")
    b.build()
    eq(b.active and b.active.client_id, 4242, "building")
    b.on_client_exit(4242) -- the server dies; its reply never comes
    eq(b.active, nil, "the build is over")
    b.build()
    eq(#replies, 2, "a new build starts")
    replies[1](nil, "late") -- a reply for the first build doesn't end the second
    eq(b.active and b.active.client_id, 4242)
    replies[2](nil, "done")
    eq(b.active, nil)
    fake.accept = false -- the client refuses the request (server stopping)
    b.build()
    eq(b.active, nil, "a refused request doesn't leave a build behind")
  end)
  lsp.require_client = saved
  b.active = nil
  assert(ok, err)
end)

test(":LFRestart: each project once its old server has exited; :LFStop cancels", function()
  local lsp = require("lf.lsp")
  local util = require("lf.util")
  local saved = {
    get_clients = vim.lsp.get_clients,
    by_id = vim.lsp.get_client_by_id,
    start_now = lsp._start_now,
    root = util.project_root,
  }
  -- two projects, A and B; A's server is still starting (get_clients only
  -- lists it when asked for starting ones too)
  local a, b, late = vim.api.nvim_create_buf(true, false), vim.api.nvim_create_buf(true, false), vim.api.nvim_create_buf(true, false)
  for buf, name in pairs({ [a] = "/a/src/A.lf", [b] = "/b/src/B.lf", [late] = "/a/src/Late.lf" }) do
    vim.api.nvim_buf_set_name(buf, name)
    vim.api.nvim_buf_call(buf, function()
      vim.cmd("noautocmd setlocal filetype=lf") -- (no real attach)
    end)
  end
  util.project_root = function(buf)
    return vim.api.nvim_buf_get_name(buf):match("^/(%a)/") == "a" and "/a" or "/b"
  end
  local alive = { [1] = true, [2] = true }
  local stopped = {}
  local function client(id, root, buf, starting)
    return {
      id = id,
      root_dir = root,
      starting = starting,
      attached_buffers = { [buf] = true },
      stop = function()
        stopped[#stopped + 1] = id
      end,
    }
  end
  local clients = { client(1, "/a", a, true), client(2, "/b", b) }
  vim.lsp.get_clients = function(filter)
    return vim.tbl_filter(function(c)
      return alive[c.id] and (filter._uninitialized or not c.starting)
    end, clients)
  end
  vim.lsp.get_client_by_id = function(id)
    return alive[id] and clients[id] or nil
  end
  local started = {}
  lsp._start_now = function(buf)
    started[#started + 1] = buf
  end
  local ok, err = pcall(function()
    lsp.restart()
    eq(#stopped, 2, "the starting server is stopped too")
    lsp.start(late) -- opened during the restart, in project A
    eq(started, {}, "queued, not attached to the exiting server")
    vim.defer_fn(function()
      alive[1] = nil
    end, 800) -- slower than the old fixed 500 ms
    vim.wait(700)
    eq(started, {}, "nothing started while the old servers exit")
    assert(vim.wait(1000, function()
      return #started == 2
    end), "project A started")
    eq(started, { a, late }, "A's buffers, the late one too, while B's server still exits")
    lsp.stop() -- cancels the rest of the restart
    alive[2] = nil
    vim.wait(300)
    eq(started, { a, late }, ":LFStop cancelled B's restart")
  end)
  vim.lsp.get_clients, vim.lsp.get_client_by_id = saved.get_clients, saved.by_id
  lsp._start_now, util.project_root = saved.start_now, saved.root
  for _, buf in ipairs({ a, b, late }) do
    vim.api.nvim_buf_delete(buf, { force = true })
  end
  assert(ok, err)
end)

test("language server command: stopped with its Neovim", function()
  local lsp, config = require("lf.lsp"), require("lf.config")
  local saved = vim.lsp.start
  local started
  vim.lsp.start = function(cfg)
    started = cfg
  end
  local jar = tmp .. "/lsp-9.9.9-all.jar"
  vim.fn.writefile({}, jar)
  local buf = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_buf_set_name(buf, tmp .. "/Command.lf")
  vim.api.nvim_buf_call(buf, function()
    vim.cmd("noautocmd setlocal filetype=lf")
  end)
  local ok, err = pcall(function()
    config.setup({ lsp = { jar_path = jar, java_cmd = "sh", java_args = { "-Xmx1G" } } })
    lsp._start_now(buf)
    assert(started, "server started")
    assert(type(started.exit_timeout) == "number" and started.exit_timeout > 0, "waits for the server on quit")
    local tail = { "sh", "-Xmx1G", "-jar", jar }
    if vim.uv.os_uname().sysname == "Linux" and vim.fn.executable("setpriv") == 1 then
      eq(started.cmd, vim.list_extend({ "setpriv", "--pdeathsig", "TERM", "--" }, tail), "cmd")
    else
      eq(vim.list_slice(started.cmd, #started.cmd - 3), tail, "cmd")
    end
  end)
  vim.lsp.start = saved
  vim.api.nvim_buf_delete(buf, { force = true })
  config.setup({})
  assert(ok, err)
end)

test("language servers: none left after Neovim quits or is killed", function()
  -- a child Neovim per scenario, with a fake server that (like the real
  -- one) keeps running when its input closes
  local base = tmp .. "/exit"
  local pids = {} ---@type integer[]
  local function alive(pid)
    local ok, _, name = vim.uv.kill(pid, 0)
    return ok == 0 or name ~= "ESRCH"
  end
  local function log(jar)
    local lines = vim.fn.filereadable(jar .. ".log") == 1 and vim.fn.readfile(jar .. ".log") or {}
    for _, l in ipairs(lines) do
      local pid = tonumber(l:match("^start (%d+)"))
      if pid and not vim.tbl_contains(pids, pid) then
        pids[#pids + 1] = pid
      end
    end
    return lines
  end
  local function gone(jar)
    local left = {}
    for _, l in ipairs(log(jar)) do
      local pid = tonumber(l:match("^start (%d+)"))
      if pid then
        left[#left + 1] = pid
      end
    end
    return vim.wait(3000, function()
      return not vim.iter(left):any(alive)
    end, 20)
  end
  local no_pdeathsig = false
  local function child(scenario)
    local dir = base .. "/" .. scenario .. (no_pdeathsig and "-no-pdeathsig" or "")
    vim.fn.mkdir(dir .. "/src", "p")
    vim.fn.writefile({ "target C", "main reactor {}" }, dir .. "/src/Main.lf")
    vim.fn.writefile({}, dir .. "/lsp-9.9.9-all.jar")
    local env = {
      LF_TEST_ROOT = root,
      LF_TEST_DIR = dir,
      LF_TEST_SCENARIO = scenario,
      LF_TEST_OTHER = dir .. "-other-deaf",
      LF_TEST_NO_PDEATHSIG = no_pdeathsig and "1" or nil,
    }
    vim.fn.mkdir(env.LF_TEST_OTHER, "p")
    local cmd = { vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE", "-n" }
    vim.list_extend(cmd, { "--cmd", "set rtp^=" .. root, "--cmd", "filetype plugin on" })
    vim.list_extend(cmd, { "-c", "luafile " .. root .. "/tests/fixtures/exit_child.lua" })
    return vim.system(cmd, { env = env, text = true }), dir .. "/lsp-9.9.9-all.jar"
  end
  local function run(scenario)
    local t0 = vim.uv.hrtime()
    local proc, jar = child(scenario)
    local res = proc:wait(20000)
    eq(res.code, 0, scenario .. ": child exit code (" .. (res.stderr or "") .. ")")
    local took = (vim.uv.hrtime() - t0) / 1e6
    return jar, took
  end

  local function quits(how)
    local jar, ms = run("quit")
    assert(gone(jar), how .. "quit: server still running")
    local lines = log(jar)
    assert(
      vim.tbl_contains(lines, "shutdown") and vim.tbl_contains(lines, "exit"),
      how .. "quit: not shut down: " .. table.concat(lines, ", ")
    )
    assert(ms < 2500, ("%squit: took %d ms"):format(how, ms))

    jar = run("starting-slow")
    assert(gone(jar), how .. "quit while starting: server still running")

    jar, ms = run("unanswered-deaf")
    assert(gone(jar), how .. "server not answering shutdown: still running")
    assert(ms < 8000, ("%sserver not answering shutdown: quit took %d ms"):format(how, ms))

    jar = run("restart")
    assert(gone(jar), how .. "quit right after a restart: server still running")
    eq(#vim.tbl_filter(function(l)
      return l:match("^start ")
    end, log(jar)), 1, how .. "quit right after a restart: servers started")
    assert(gone(vim.fs.dirname(jar) .. "-other-deaf/x.jar"), how .. "the other server still running")
  end

  local ok, err = pcall(function()
    quits("")
    no_pdeathsig = true
    quits("without setpriv: ")
    no_pdeathsig = false

    if vim.uv.os_uname().sysname == "Linux" and vim.fn.executable("setpriv") == 1 then
      local proc, jar = child("killed")
      assert(vim.wait(10000, function()
        return vim.fn.filereadable(base .. "/killed/ready") == 1
      end, 20), "killed: child not ready")
      vim.uv.kill(proc.pid, "sigkill")
      proc:wait(5000)
      assert(gone(jar), "Neovim killed: server still running")
    else
      print("     (skipped: Neovim killed, needs Linux with setpriv)")
    end
  end)
  for _, pid in ipairs(pids) do -- (only the fake servers this test started)
    if alive(pid) then
      vim.uv.kill(pid, "sigkill")
    end
  end
  assert(ok, err)
end)

test("library files are discovered", function()
  local files = require("lf.library").library_files(vim.fs.dirname(fixtures))
  eq(#files, 1)
  eq(vim.fs.basename(files[1].path), "Lib.lf")
end)

test("diagram: sync toggle and jump flash work without a viewer", function()
  local D = require("lf.diagram")
  vim.cmd("LFDiagramSync on")
  assert(messages[#messages]:find("on$"), messages[#messages])
  vim.cmd("LFDiagramSync")
  assert(messages[#messages]:find("off$"), messages[#messages])
  vim.cmd("LFDiagramSync")
  assert(messages[#messages]:find("on$"), "a bare :LFDiagramSync toggles: " .. messages[#messages])
  vim.cmd("LFDiagramSync off")
  open(fixtures .. "/Hello.lf")
  -- Line 15 is `reactor Sink {`; flash the word as an LSP (UTF-16) range.
  local line = vim.api.nvim_buf_get_lines(0, 14, 15, false)[1]
  local s = line:find("Sink", 1, true)
  assert(s, line)
  D.flash(0, { start = { line = 14, character = s - 1 }, ["end"] = { line = 14, character = s + 3 } })
  local ns = vim.api.nvim_get_namespaces()["lf.diagram"]
  local marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
  eq(#marks, 1)
  eq({ marks[1][3], marks[1][4].end_col }, { s - 1, s + 3 })
  -- a flash in another buffer right after doesn't keep this one lit
  local other = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(other, 0, -1, false, { "reactor Other {}" })
  D.flash(other, { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 7 } })
  vim.wait(1800)
  eq(#vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}), 0, "flash cleared")
  eq(#vim.api.nvim_buf_get_extmarks(other, ns, 0, -1, {}), 0, "the other flash cleared")
  vim.api.nvim_buf_delete(other, { force = true })
  vim.cmd("colorscheme default") -- clears all highlight groups
  eq(vim.api.nvim_get_hl(0, { name = "LfDiagramJump" }).link, "Visual", "flash highlight survives :colorscheme")
end)

test("diagram: a viewer from another plugin version is updated before it is used", function()
  local assets = require("lf.diagram.assets")
  local saved = { find = assets.find, download = assets.download, build = assets.build }
  local calls = {}
  assets.find = function()
    return "/old/viewer", false -- installed, but its stamp doesn't match
  end
  local function run()
    local got = "none"
    assets.ensure({}, function(dir)
      got = dir
    end)
    vim.wait(2000, function()
      return got ~= "none"
    end)
    return got
  end
  local ok, err = pcall(function()
    assets.download = function(cb)
      calls[#calls + 1] = "download"
      cb(nil, true)
    end
    eq(run(), assets.download_dir(), "the updated viewer, not the old one")
    eq(calls, { "download" }, "updated before use")
    -- no update possible: the old one, with a warning
    assets.download = function(cb)
      cb("offline")
    end
    assets.build = function(cb)
      cb("npm is not installed")
    end
    eq(run(), "/old/viewer")
    assert(messages[#messages]:find("Could not update the diagram viewer", 1, true), messages[#messages])
  end)
  assets.find, assets.download, assets.build = saved.find, saved.download, saved.build
  assert(ok, err)
end)

test("diagram: viewer URLs for IPv6 hosts", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, ensure = assets.ensure }
  local fake = { notify = function() end }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  local function url_for(host)
    config.setup({ diagram = { host = host, port = 0, no_browser = true } })
    open(fixtures .. "/Hello.lf")
    D.open("browser")
    local url = D.url()
    local page
    if url and vim.fn.executable("curl") == 1 then
      vim.system({ "curl", "-gs", url }, { text = true }, function(r)
        page = r.stdout or ""
      end)
      vim.wait(5000, function()
        return page ~= nil
      end)
    end
    D.close()
    return url, page
  end
  local ok, err = pcall(function()
    local probe = vim.uv.new_tcp()
    local v6 = probe:bind("::1", 0) -- (no IPv6 loopback: nothing to test)
    probe:close()
    if not v6 then
      return
    end
    local url, page = url_for("::1")
    assert(url and url:find("^http://%[::1%]:%d+/%x+/$"), "a bracketed ::1: " .. tostring(url))
    if page then
      assert(page:find("viewer"), "served at that URL")
    end
    url = url_for("::")
    assert(url and url:find("^http://%[::1%]:%d+/"), "all interfaces (IPv6): [::1]: " .. tostring(url))
  end)
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  config.setup({})
  assert(ok, err)
end)

test("diagram: the next free port when the configured one is taken", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, ensure = assets.ensure, notify = vim.notify }
  lsp.require_client = function()
    return { notify = function() end }
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  local messages = {}
  vim.notify = function(m)
    messages[#messages + 1] = m
  end
  -- (another Neovim's diagram server)
  local other = vim.uv.new_tcp()
  assert(other:bind("127.0.0.1", 0))
  assert(other:listen(1, function() end))
  local taken = other:getsockname().port
  local ok, err = pcall(function()
    config.setup({ diagram = { port = taken, no_browser = true } })
    open(fixtures .. "/Hello.lf")
    D.open("browser")
    local url = D.url()
    local port = tonumber(url and url:match(":(%d+)/"))
    assert(port and port > taken and port <= taken + 10, "served on one of the next ports: " .. tostring(url))
    assert(
      vim.iter(messages):any(function(m)
        return m:find(("port %d is in use, using %d"):format(taken, port), 1, true) ~= nil
      end),
      "the browser user is told: " .. table.concat(messages, " | ")
    )
    D.close()
  end)
  other:close()
  lsp.require_client, lsp.get_client, assets.ensure, vim.notify = saved.require_client, saved.get_client, saved.ensure, saved.notify
  config.setup({})
  assert(ok, err)
end)

test("diagram: the browser is opened with a one-time link, not the token", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = {
    require_client = lsp.require_client,
    get_client = lsp.get_client,
    ensure = assets.ensure,
    ui_open = vim.ui.open,
  }
  lsp.require_client = function()
    return { notify = function() end }
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  local opened = {}
  vim.ui.open = function(u)
    opened[#opened + 1] = u
    return {}, nil
  end
  local ok, err = pcall(function()
    config.setup({ diagram = { port = 0, no_browser = false } })
    open(fixtures .. "/Hello.lf")
    D.open("browser")
    local url = assert(D.url())
    local token = url:match("/(%x+)/$")
    eq(#opened, 1)
    assert(opened[1]:find("^http://127%.0%.0%.1:%d+/o/%x+$"), "a one-time link: " .. opened[1])
    assert(not opened[1]:find(token, 1, true), "without the token")
    if vim.fn.executable("curl") == 1 then
      local function head(u)
        local res
        vim.system({ "curl", "-sI", u }, { text = true }, function(r)
          res = r.stdout or ""
        end)
        vim.wait(5000, function()
          return res ~= nil
        end)
        return res
      end
      local first = head(opened[1])
      assert(first:find("^HTTP/1.1 302") and first:find("Location: /" .. token .. "/", 1, true), first)
      assert(head(opened[1]):find("^HTTP/1.1 404"), "used up")
    end
  end)
  D.close()
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  vim.ui.open = saved.ui_open
  config.setup({})
  assert(ok, err)
end)

test("diagram: after a jump the server forgets the selection, so a re-click jumps again", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, ensure = assets.ensure }
  local sent = {}
  local fake = {
    notify = function(_, method, params)
      sent[#sent + 1] = { method = method, params = params }
    end,
  }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  config.setup({ diagram = { port = 0 } })
  local ok, err = pcall(function()
    open(fixtures .. "/Hello.lf")
    D.open("browser")
    local port = tonumber(D.url():match(":(%d+)"))
    local tab = ws_client(port, { origin = "http://127.0.0.1:" .. port }, D.url():match("^http://[^/]+(/.*)$") .. "ws")
    -- the address listened on, not "localhost" (browsers try ::1 first)
    local token = D.url():match("^http://127%.0%.0%.1:%d+/(%x+)/$")
    assert(token and #token == 32, "the URL carries a 32-digit token: " .. D.url())
    eq(vim.uv.fs_stat(vim.fn.stdpath("state") .. "/lf-diagram-token"), nil, "the token is not stored")
    assert(D.new_token() ~= token, "a new one each time")
    vim.wait(3000, function()
      return tab.status ~= nil
    end)
    eq(tab.status, "101")
    local function deselects()
      return vim.tbl_filter(function(m)
        return m.method == "diagram/accept" and #m.params.action.selectedElementsIDs == 0
      end, vim.tbl_filter(function(m)
        return m.params and m.params.action and m.params.action.kind == "elementSelected"
      end, sent))
    end
    local function jump()
      D.on_open_in_editor({ location = { uri = vim.uri_from_bufnr(0), range = { start = { line = 14, character = 0 } } } })
    end

    -- the tab selects "a" (a click); the server answers with a jump
    tab.send(vim.json.encode({
      clientId = "c1",
      action = { kind = "elementSelected", selectedElementsIDs = { "a" }, deselectedElementsIDs = {} },
    }))
    vim.wait(2000, function()
      return #sent > 0 and sent[#sent].params and sent[#sent].params.clientId == "c1"
    end)
    jump()
    eq(vim.fn.line("."), 15, "jumped")
    assert(vim.wait(2000, function()
      return #deselects() == 1
    end), "server told about the deselection")
    eq(deselects()[1].params, {
      clientId = "c1",
      action = { kind = "elementSelected", selectedElementsIDs = {}, deselectedElementsIDs = { "a" } },
    })
    vim.wait(300)
    assert(not vim.iter(tab.frames):any(function(f)
      return f:find("Selected", 1, true) ~= nil
    end), "the tab keeps showing what was clicked")

    -- a selection made by the server (code → diagram) is cleared as well
    D.on_server_action({ clientId = "c1", action = { kind = "elementSelected", selectedElementsIDs = { "b" }, deselectedElementsIDs = {} } })
    jump()
    assert(vim.wait(2000, function()
      return #deselects() == 2
    end))
    eq(deselects()[2].params.action.deselectedElementsIDs, { "b" })
    -- nothing selected: nothing to clear
    jump()
    vim.wait(700)
    eq(#deselects(), 2)
    tab.close()
  end)
  D.close()
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  config.setup({})
  assert(ok, err)
end)

test("diagram: one refresh per file switch; a model of another file is asked again", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, ensure = assets.ensure }
  local fake = { id = 7, notify = function() end, request = function() end }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  config.setup({ diagram = { port = 0, no_browser = true } })
  local ok, err = pcall(function()
    open(fixtures .. "/Hello.lf")
    D.open("browser")
    local port = tonumber(D.url():match(":(%d+)"))
    local tab = ws_client(port, { origin = "http://127.0.0.1:" .. port }, D.url():match("^http://[^/]+(/.*)$") .. "ws")
    vim.wait(3000, function()
      return tab.status ~= nil
    end)
    tab.send(vim.json.encode({ clientId = "c1", action = { kind = "requestModel", options = {} } }))
    local function refreshes()
      return #vim.tbl_filter(function(f)
        return f:find('"lf/refresh"', 1, true) ~= nil
      end, tab.frames)
    end
    local function settle(n)
      vim.wait(300, function()
        return refreshes() > n
      end)
      return refreshes()
    end
    vim.wait(300)
    local n = refreshes()
    D.on_lsp_attach(fake) -- the same server, attaching to the next file opened
    eq(settle(n), n, "no second refresh when the server attaches to another buffer")
    D.on_lsp_attach({ id = 8, notify = function() end }) -- a restarted server
    eq(settle(n), n + 1, "a new server gets the diagram again")

    local other = { kind = "setModel", newRoot = { id = vim.uri_from_fname(fixtures .. "/Py.lf") } }
    for _ = 1, 5 do
      D.on_server_action({ clientId = "c1", action = other })
    end
    vim.wait(300)
    eq(refreshes(), n + 4, "a model of another file asks again, three times at most")
    tab.close()
  end)
  D.close()
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  config.setup({})
  assert(ok, err)
end)

test("diagram: a click that opens another file keeps the diagram (double-click expands)", function()
  local D, view = require("lf.diagram"), require("lf.diagram.view")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = {
    require_client = lsp.require_client,
    get_client = lsp.get_client,
    ensure = assets.ensure,
    clicked = view.clicked_recently,
    mousetime = vim.o.mousetime,
  }
  local fake = { notify = function() end }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  config.setup({ diagram = { port = 0 } })
  local function shown()
    local util, text = require("lf.util"), ""
    local notify = util.notify
    util.notify = function(msg)
      text = msg
    end
    D.status()
    util.notify = notify
    return text:match("File:[^\n]*")
  end
  local function jump(file, clicked)
    view.clicked_recently = function()
      return clicked
    end
    D.on_open_in_editor({ location = { uri = vim.uri_from_fname(file), range = { start = { line = 0, character = 0 } } } })
  end
  local ok, err = pcall(function()
    local hello, py, lib = fixtures .. "/Hello.lf", fixtures .. "/Py.lf", fixtures .. "/lib/Lib.lf"
    for _, f in ipairs({ py, lib }) do
      local b = vim.fn.bufnr(f)
      if b > 0 then
        vim.api.nvim_buf_delete(b, { force = true })
      end
    end
    open(hello)
    D.open("browser")
    local before = shown()
    assert(before:find("Hello.lf", 1, true), before)

    -- a mouse click opening a file that isn't loaded waits out a double-click
    vim.o.mousetime = 100
    jump(py, true)
    eq(vim.fn.bufloaded(py), 0, "not opened at once after a mouse click")
    assert(vim.wait(1000, function()
      return vim.api.nvim_buf_get_name(0) == py
    end), "opened after 'mousetime'")
    eq(shown(), before, "the diagram stays on its file")
    vim.cmd("buffer " .. vim.fn.fnameescape(hello))
    vim.cmd("buffer " .. vim.fn.fnameescape(py))
    eq(shown(), before, "entering the opened file again keeps it too")

    -- a newer jump drops one still waiting out a double-click
    vim.cmd("buffer " .. vim.fn.fnameescape(hello))
    jump(lib, true)
    jump(py, true)
    eq(vim.api.nvim_buf_get_name(0), py, "the newer jump (to a loaded file) is done at once")
    vim.wait(300)
    eq(vim.fn.bufloaded(lib), 0, "the waiting jump was dropped")
    eq(vim.api.nvim_buf_get_name(0), py)

    -- loaded files (and keyboard clicks) open at once
    vim.cmd("buffer " .. vim.fn.fnameescape(hello))
    jump(py, true)
    eq(vim.api.nvim_buf_get_name(0), py, "a loaded file opens at once")

    -- switching to another LF file yourself: the diagram follows
    open(lib)
    assert(shown():find("Lib.lf", 1, true), shown())
  end)
  D.close()
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  view.clicked_recently, vim.o.mousetime = saved.clicked, saved.mousetime
  config.setup({})
  assert(ok, err)
end)

test("diagram: :LFDiagram selects the element under the cursor once the model is there", function()
  local D = require("lf.diagram")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, ensure = assets.ensure }
  local sent = {}
  local fake = {
    offset_encoding = "utf-16",
    notify = function(_, method, params)
      sent[#sent + 1] = { method = method, params = vim.deepcopy(params) }
    end,
    request = function(_, method, params, cb)
      sent[#sent + 1] = { method = method, params = params }
      vim.schedule(function()
        cb(nil, {})
      end)
    end,
  }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  local dir = tmp .. "/viewer"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  config.setup({ diagram = { port = 0, no_browser = true } })
  local ok, err = pcall(function()
    open(fixtures .. "/Hello.lf")
    vim.api.nvim_win_set_cursor(0, { 15, 2 })
    D.open("browser")
    local function highlights()
      return vim.tbl_filter(function(m)
        return m.method == "textDocument/documentHighlight"
      end, sent)
    end
    vim.wait(200)
    eq(#highlights(), 0, "waits for the model")
    D.on_server_action({ clientId = "c1", action = { kind = "setModel" } })
    assert(vim.wait(1000, function()
      return #highlights() == 1
    end), "selects once the model arrives")
    eq(highlights()[1].params.position, { line = 14, character = 2 })
    local prefs = vim.tbl_filter(function(m)
      return m.method == "keith/preferences/setPreferences"
    end, sent)
    eq(prefs[#prefs - 1].params["diagram.shouldSelectDiagram"], true, "selection turned on for the request")
    assert(vim.wait(1000, function()
      local p = vim.tbl_filter(function(m)
        return m.method == "keith/preferences/setPreferences"
      end, sent)
      return p[#p].params["diagram.shouldSelectDiagram"] == false
    end), "and off again after it")
    D.on_server_action({ clientId = "c1", action = { kind = "updateModel" } })
    vim.wait(300)
    eq(#highlights(), 1, "only once")
  end)
  D.close()
  lsp.require_client, lsp.get_client, assets.ensure = saved.require_client, saved.get_client, saved.ensure
  config.setup({})
  assert(ok, err)
end)

---------------------------------------------------------------------------
-- Diagrams inside Neovim (kitty graphics, drawn by the language server)
---------------------------------------------------------------------------

test("kitty: placeholders and escape sequences", function()
  local kitty = require("lf.diagram.kitty")
  local lines = kitty.placeholder_lines(3, 5)
  eq(#lines, 3, "rows")
  local marks = { 0x305, 0x30D, 0x30E, 0x310, 0x312 }
  for r, line in ipairs(lines) do
    eq(vim.fn.strdisplaywidth(line), 5, "cells in row " .. r)
    local cps = vim.fn.str2list(line)
    eq(#cps, 3 * 5, "every cell has its row and column (row " .. r .. ")")
    for c = 1, 5 do
      local i = (c - 1) * 3
      eq({ cps[i + 1], cps[i + 2], cps[i + 3] }, { 0x10EEEE, marks[r], marks[c] }, ("cell %d,%d"):format(r, c))
    end
  end
  eq(#kitty.placeholder_lines(400, 2), kitty.MAX_ROWS, "rows are capped")
  local wide = kitty.placeholder_lines(1, 300)[1]
  eq(vim.fn.strdisplaywidth(wide), 300, "wide rows keep their width")
  eq(#vim.fn.str2list(wide), 3 * kitty.MAX_ROWS + 3, "columns past the diacritics are inferred")

  local data = string.rep("A", 9000)
  local seqs = kitty.encode(42, data, 10, 4)
  eq(#seqs, 3, "chunks")
  assert(seqs[1]:find("^\027_Ga=T,U=1,f=100,i=42,c=10,r=4,q=2,m=1;"), seqs[1]:sub(1, 60))
  assert(seqs[2]:find("^\027_Gq=2,m=1;"), seqs[2]:sub(1, 20))
  assert(seqs[3]:find("^\027_Gq=2,m=0;A+\027\\$"), seqs[3]:sub(1, 20))
  local payload = table.concat(vim.tbl_map(function(s)
    return s:match(";(.*)\027\\$")
  end, seqs))
  eq(payload, data, "payload")
  eq(kitty.tmux_wrap("\027_Gx\027\\"), "\027Ptmux;\027\027_Gx\027\027\\\027\\", "tmux passthrough")
  eq(kitty.highlight(0x123456), { fg = 0x123456, ctermfg = 0x56, nocombine = true })
end)

test("kitty: image ids differ between Neovim instances", function()
  -- (math.random is not seeded: every instance would pick the same ids)
  vim.fn.mkdir(tmp, "p")
  local script = tmp .. "/new_id.lua"
  vim.fn.writefile({
    ("vim.opt.rtp:prepend(%q)"):format(root),
    "vim.o.termguicolors = true",
    "io.write(require('lf.diagram.kitty').new_id())",
  }, script)
  local function id()
    return vim.system({ vim.v.progpath, "--clean", "--headless", "-l", script }, { text = true }):wait().stdout
  end
  local a, b = id(), id()
  assert(tonumber(a) and tonumber(b), ("ids: %q %q"):format(a, b))
  assert(a ~= b, "the same id twice: " .. a)
end)

test("kitty: frames swap without blanking; file transfer", function()
  -- a fresh module that sees kitty outside tmux, with a fake attached UI
  local env = {}
  for _, k in ipairs({ "TMUX", "KITTY_WINDOW_ID", "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY" }) do
    env[k] = vim.env[k] or vim.NIL
    vim.env[k] = nil
  end
  vim.env.KITTY_WINDOW_ID = "1"
  local api = { uis = vim.api.nvim_list_uis, send = vim.api.nvim_ui_send }
  local out = {}
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  vim.api.nvim_ui_send = function(data)
    out[#out + 1] = data
  end
  local original = package.loaded["lf.diagram.kitty"]
  package.loaded["lf.diagram.kitty"] = nil
  local kitty = require("lf.diagram.kitty")
  local config = require("lf.config")
  local ok, err = pcall(function()
    assert(kitty.detect())
    local function png(w, h)
      local function u32(n)
        return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
      end
      return vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR" .. u32(w) .. u32(h) .. string.rep("x", 40))
    end
    local function last()
      return out[#out]
    end
    config.setup({ diagram = { transfer = "stream" } })
    eq(kitty.transfer(), "stream")
    local a = png(100, 50)
    kitty.show(7, a, 10, 4)
    assert(last():find("^\027_Ga=T,U=1,f=100,i=7,c=10,r=4,q=2,m=0;"), last())
    kitty.show(7, a, 10, 4)
    assert(last():find("^\027_Ga=f,i=7,f=100,z=1,q=2,m=0;"), "new frame: " .. last())
    assert(last():find("\027_Ga=a,i=7,s=1,c=2,q=2\027\\$"), "flip to frame 2")
    kitty.show(7, a, 10, 4)
    assert(last():find("^\027_Ga=f,i=7,r=1,f=100,x=0,y=0,X=1,q=2,m=0;"), "redraw frame 1: " .. last())
    assert(last():find("c=1,q=2\027\\$"), "flip to frame 1")
    local big = vim.base64.encode(vim.base64.decode(png(100, 50)) .. string.rep("y", 9000))
    kitty.show(7, big, 10, 4)
    local chunks = vim.split(last(), "\027\\", { plain = true })
    assert(chunks[1]:find("^\027_Ga=f,i=7,r=2,"), chunks[1]:sub(1, 40))
    assert(chunks[2]:find("^\027_Ga=f,r=2,q=2,m=1;"), "every chunk of frame data says a=f: " .. chunks[2]:sub(1, 30))
    kitty.show(7, png(120, 50), 10, 4)
    assert(last():find("^\027_Ga=T,"), "new pixel size: new image")
    kitty.show(7, png(120, 50), 12, 4)
    assert(last():find("^\027_Ga=T,"), "new cell size: new image")
    kitty.delete(7)
    kitty.show(7, png(120, 50), 12, 4)
    assert(last():find("^\027_Ga=T,"), "after delete: new image")

    config.setup({ diagram = { transfer = "auto" } })
    eq(kitty.transfer(), "file", "local terminal")
    vim.env.SSH_CONNECTION = "1.2.3.4 1 5.6.7.8 22"
    eq(kitty.transfer(), "stream", "over SSH")
    vim.env.SSH_CONNECTION = nil
    kitty.delete(7)
    kitty.show(7, a, 10, 4)
    local path = vim.base64.decode(last():match("^\027_Ga=T,U=1,f=100,i=7,c=10,r=4,t=t,q=2;(.-)\027\\$"))
    assert(path:find("tty%-graphics%-protocol"), path)
    local f = assert(io.open(path, "rb"))
    eq(f:read("*a"), vim.base64.decode(a), "file holds the PNG")
    f:close()
    if vim.fn.has("win32") == 0 then
      eq(vim.uv.fs_stat(path).mode % 512, tonumber("600", 8), "only the user can read frames")
    end
    -- every frame gets a new random name; old unread ones don't pile up
    local paths = { [path] = true }
    for _ = 1, 12 do
      kitty.show(7, a, 10, 4)
      local p = vim.base64.decode(last():match("t=t,q=2;(.-)\027\\") or "")
      assert(p ~= "" and not paths[p], "a new name per frame: " .. p)
      paths[p] = true
    end
    local left = 0
    for p in pairs(paths) do
      left = left + (vim.uv.fs_stat(p) and 1 or 0)
    end
    assert(left <= 8, "at most 8 frames wait for the terminal, got " .. left)
    kitty.cleanup()
    for p in pairs(paths) do
      eq(vim.uv.fs_stat(p), nil, "cleanup removes unread frames")
    end
  end)
  vim.api.nvim_list_uis, vim.api.nvim_ui_send = api.uis, api.send
  for k, v in pairs(env) do
    vim.env[k] = v ~= vim.NIL and v or nil
  end
  package.loaded["lf.diagram.kitty"] = original -- modules holding it keep working
  config.setup({})
  assert(ok, err)
end)

test("config: diagram.display is validated; :LFDiagram completes displays", function()
  local config = require("lf.config")
  config.setup({ diagram = { display = "window" } })
  eq(config.diagram.display, "browser", "invalid display rejected")
  config.setup({ diagram = { display = "float" } })
  eq(config.diagram.display, "float")
  config.setup({ diagram = { float = { position = "middle" } } })
  eq(config.diagram.float.position, "center", "invalid float position rejected")

  -- Docked floats span the editor along their side.
  local view = require("lf.diagram.view")
  local lines = vim.o.lines - vim.o.cmdheight - 1
  config.setup({ diagram = { float = { position = "right", width = 0.5 } } })
  local c = view._float_config()
  eq({ c.row, c.height, c.col + c.width + 2 }, { 0, lines - 2, vim.o.columns }, "right: full height, at the right edge")
  config.setup({ diagram = { float = { position = "bottom", height = 0.4 } } })
  c = view._float_config()
  eq({ c.col, c.width, c.row + c.height + 2 }, { 0, vim.o.columns - 2, lines }, "bottom: full width, at the bottom")
  config.setup({})
  c = view._float_config()
  eq(c.col, math.floor((vim.o.columns - c.width - 2) / 2), "centred by default")
  eq(config.diagram.float.close_on_jump, false, "the float stays open on a click by default")
  eq(vim.fn.getcompletion("LFDiagram ", "cmdline"), { "browser", "split", "float" })
end)

test("view: the window: image cells, terminals, float placement, tab pages", function()
  local kitty, view = require("lf.diagram.kitty"), require("lf.diagram.view")
  local real = { detect = kitty.detect, show = kitty.show, cell_size = kitty.cell_size, delete = kitty.delete, placed = kitty.placed }
  real.tmux_clients, real.forget = kitty.tmux_clients, kitty.forget
  local by_id = vim.lsp.get_client_by_id
  local shown, placed, deleted = {}, {}, {}
  kitty.detect = function()
    return true, "test"
  end
  kitty.cell_size = function()
    return 10, 20
  end
  kitty.show = function(id, data, cols, rows)
    shown[#shown + 1] = { id = id, bytes = #data, cols = cols, rows = rows }
    placed[id] = { cols, rows }
  end
  kitty.placed = function(id, _, cols, rows)
    return placed[id] ~= nil and placed[id][1] == cols and placed[id][2] == rows
  end
  kitty.delete = function(id)
    deleted[#deleted + 1] = id
    placed[id] = nil
  end
  -- A language server that draws a new picture for each request.
  local pictures, delay = 0, 0
  local fake = {
    id = 4141,
    name = "lf_ls",
    initialized = true,
    offset_encoding = "utf-16",
    is_stopped = function()
      return false
    end,
    notify = function() end,
    request = function(_, method, params, cb)
      local res = method == "lfnvim/version" and 2 or nil
      if method == "lfnvim/render" then
        pictures = pictures + 1
        res = {
          png = vim.base64.encode("picture " .. pictures),
          width = params.width,
          height = params.height,
          zoom = 1,
          cx = 0,
          cy = 0,
          selected = vim.NIL,
          selectedBox = vim.NIL,
          ms = 1,
        }
      end
      vim.defer_fn(function()
        cb(nil, res)
      end, delay)
      return true, pictures
    end,
  }
  vim.lsp.get_client_by_id = function(id)
    return id == fake.id and fake or by_id(id)
  end
  local ok, e = pcall(function()
    open(fixtures .. "/Hello.lf")
    local code_win = vim.api.nvim_get_current_win()
    local uri = vim.uri_from_bufnr(0)
    local function show(mode)
      local err = false
      view.show(mode, fake.id, uri, nil, function(x)
        err = x
      end)
      eq(err, nil, "shown")
    end
    local function drawn(n, what)
      assert(vim.wait(2000, function()
        return #shown > n
      end, 10), what)
    end
    show("split")
    assert(view.is_visible(), "split opened")
    eq(vim.api.nvim_get_current_win(), code_win, "focus stays in the code window")
    drawn(0, "a picture is shown")
    local win = view.window()
    local cols, rows = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
    eq({ shown[#shown].cols, shown[#shown].rows }, { cols, rows }, "image covers the window")
    local first = shown[#shown].id
    eq(vim.api.nvim_get_hl(0, { name = "LfDiagramImage" }).fg, first, "placeholders carry the image id")
    local buf = vim.api.nvim_win_get_buf(win)
    eq(vim.api.nvim_buf_line_count(buf), rows, "one placeholder line per row")
    eq(vim.bo[buf].filetype, "lfdiagram")
    local dbl = vim.api.nvim_buf_call(buf, function()
      return vim.fn.maparg("<2-LeftMouse>", "n", false, true)
    end)
    eq(dbl.buffer, 1, "double-clicks are mapped in the diagram (other plugins' mappings do not apply)")
    vim.api.nvim_set_hl(0, "Normal", { fg = 0xdddddd, bg = 0x101010 })
    vim.api.nvim_set_hl(0, "NormalNC", { bg = 0x202020 })
    vim.api.nvim_exec_autocmds("ColorScheme", {})
    eq(vim.api.nvim_get_hl(0, { name = "LfDiagramImage" }).bg, 0x101010, "image cells keep the Normal background (no redraw on focus change)")

    -- In the split, l moves the cursor (in the float it docks)
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("3l", "x", false)
    eq(vim.fn.virtcol("."), 4, "3l moves the cursor in the split")
    vim.api.nvim_set_current_win(code_win)

    -- Hide and show again, as a float.
    view.hide()
    assert(not view.is_visible() and view.is_running(), "hidden, the diagram kept")
    local n = #shown
    show("float")
    assert(view.is_visible() and view.is_current(), "float focused")
    eq(vim.api.nvim_win_get_config(view.window()).relative, "editor")
    drawn(n, "float drawn")
    -- kitty leaves placeholders drawn before their image blank: a new
    -- transmission goes under a new id, so that they are drawn again.
    local id = shown[#shown].id
    assert(id ~= first, "a new transmission uses a new id")
    eq(vim.api.nvim_get_hl(0, { name = "LfDiagramImage" }).fg, id, "placeholders follow the new id")
    assert(vim.tbl_contains(deleted, first), "the old image is deleted")
    vim.wait(100) -- (the picture drawn for the float's size)

    -- A terminal attached since (a new tmux client, e.g. after reconnecting)
    -- has none of the images: the picture is sent again in full, under a new
    -- id. Running :LFDiagram again does the same (the way to repaint by hand).
    local clients = { ["100"] = true }
    kitty.tmux_clients = function(cb)
      cb(vim.deepcopy(clients))
    end
    kitty.forget = function()
      placed = {}
    end
    local function focus()
      vim.api.nvim_exec_autocmds("FocusGained", {})
      vim.wait(100) -- (the answer is handled on the main loop)
    end
    focus()
    id = shown[#shown].id
    focus()
    eq(shown[#shown].id, id, "the same terminals: no new transmission")
    clients["200"] = true
    focus()
    assert(shown[#shown].id ~= id, "a new terminal: the picture is sent again, under a new id")
    eq(vim.api.nvim_get_hl(0, { name = "LfDiagramImage" }).fg, shown[#shown].id, "placeholders follow it")
    clients["100"] = nil
    id = shown[#shown].id
    focus()
    eq(shown[#shown].id, id, "a terminal leaving: no new transmission")
    show("float")
    assert(shown[#shown].id ~= id, ":LFDiagram again sends the picture again, under a new id")

    -- A jump target hidden under the float is scrolled to just above it.
    local fwin = view.window()
    local code_buf = vim.api.nvim_win_get_buf(code_win)
    local scratch = vim.api.nvim_create_buf(false, true)
    local text = {}
    for i = 1, 200 do
      text[i] = ("    "):rep(5) .. "line " .. i
    end
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, text)
    vim.api.nvim_win_set_buf(code_win, scratch)
    vim.api.nvim_win_set_cursor(code_win, { 100, 20 }) -- at "line", under the float
    vim.api.nvim_win_call(code_win, function()
      vim.cmd("normal! zz")
    end)
    local ftop = vim.api.nvim_win_get_position(fwin)[1] -- 0-based row of the border
    local wtop = vim.api.nvim_win_get_position(code_win)[1] + 1
    local function row100()
      return wtop + 100 - vim.fn.line("w0", code_win)
    end
    assert(row100() > ftop + 1, "line 100 starts under the float")
    view.reveal(code_win)
    eq(row100(), ftop, "line 100 just above the float")
    -- docked at the top, with a status line of its own: just below it
    vim.api.nvim_set_current_win(fwin)
    vim.api.nvim_feedkeys("k", "x", false)
    vim.wo[fwin].statusline = "diagram"
    local status = vim.fn.getwininfo(fwin)[1].status_height or 0
    local below = vim.api.nvim_win_get_position(fwin)[1] + vim.api.nvim_win_get_config(fwin).height + 2 + status + 1
    vim.api.nvim_win_set_cursor(code_win, { 100, 20 })
    vim.api.nvim_win_call(code_win, function()
      vim.cmd("normal! zt")
    end)
    view.reveal(code_win)
    eq(row100(), below, "line 100 just below the top float, its status line counted")
    vim.wo[fwin].statusline = ""
    vim.api.nvim_feedkeys("m", "x", false)
    vim.api.nvim_win_set_buf(code_win, code_buf)
    vim.api.nvim_buf_delete(scratch, { force = true })

    -- Window keys move and resize the float, for the session.
    vim.api.nvim_set_current_win(fwin)
    local lines = vim.o.lines - vim.o.cmdheight - 1
    vim.api.nvim_feedkeys("j", "x", false)
    local fc = vim.api.nvim_win_get_config(fwin)
    eq({ fc.col, fc.row + fc.height + 2 }, { 0, lines }, "j docks the float at the bottom")
    eq(require("lf.config").diagram.float.position, "bottom", "and the next float opens there")
    vim.api.nvim_feedkeys(vim.keycode("3<C-w>-"), "x", false)
    eq(vim.api.nvim_win_get_config(fwin).height, fc.height - 3, "3<C-w>- makes it 3 lines shorter")
    vim.api.nvim_feedkeys("m", "x", false)
    fc = vim.api.nvim_win_get_config(fwin)
    eq(fc.col, math.floor((vim.o.columns - fc.width - 2) / 2), "m centres it")
    view.focus_code()
    eq(vim.api.nvim_get_current_win(), code_win, "focus_code returns to the code window")

    -- Tab pages: no drawing for a window in another tab page; :LFDiagram in
    -- another tab page moves the view there.
    vim.wait(100)
    local tab1 = vim.api.nvim_get_current_tabpage()
    delay = 200
    vim.api.nvim_set_current_win(fwin)
    vim.api.nvim_feedkeys("r", "x", false) -- (its picture comes once away)
    n = #shown
    vim.cmd("tabnew")
    assert(not view.is_visible(), "not visible from another tab page")
    vim.wait(500)
    eq(#shown, n, "nothing drawn for a window in another tab page")
    local asked = pictures
    vim.api.nvim_exec_autocmds("LspNotify", { data = { client_id = fake.id, method = "textDocument/didChange" } })
    vim.wait(300)
    eq(pictures, asked, "nor asked for, after a change")
    vim.api.nvim_set_current_tabpage(tab1)
    drawn(n, "drawn on returning to its tab page")
    assert(vim.wait(2000, function()
      return pictures > asked
    end, 10), "and drawn again for the change")
    vim.wait(300)
    delay = 0
    vim.cmd("tabnext")
    show("float")
    assert(view.is_visible() and view.is_current(), "moved to this tab page")
    assert(not vim.api.nvim_win_is_valid(fwin), "the window in the other tab page is closed")
    vim.cmd("tabclose")
    view.stop()
    assert(not view.is_visible() and not view.is_running(), "closed")
  end)
  view.stop()
  for k, v in pairs(real) do
    kitty[k] = v
  end
  vim.lsp.get_client_by_id = by_id
  require("lf.config").setup({})
  assert(ok, e)
end)

test("view: a diagram drawn by the language server", function()
  local D, view, kitty = require("lf.diagram"), require("lf.diagram.view"), require("lf.diagram.kitty")
  local lsp, config = require("lf.lsp"), require("lf.config")
  local real = { detect = kitty.detect, show = kitty.show, cell_size = kitty.cell_size, delete = kitty.delete, placed = kitty.placed }
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, by_id = vim.lsp.get_client_by_id }
  local shown, placed = {}, {}
  kitty.detect = function()
    return true, "test"
  end
  kitty.cell_size = function()
    return 10, 20
  end
  kitty.show = function(id, data, cols, rows)
    shown[#shown + 1] = { id = id, data = data, cols = cols, rows = rows }
    placed[id] = { cols, rows }
  end
  kitty.placed = function(id, _, cols, rows)
    return placed[id] ~= nil and placed[id][1] == cols and placed[id][2] == rows
  end
  kitty.delete = function(id)
    placed[id] = nil
  end

  local target = vim.uri_from_fname(fixtures .. "/Hello.lf")
  local calls, delay, fail, picture = {}, 0, nil, 0
  local slow, cancel = nil, 0 -- render delay; renders to answer "cancelled"
  local function of(method)
    return vim.tbl_filter(function(c)
      return c.method == method
    end, calls)
  end
  local fake = {
    id = 4242,
    name = "lf_ls",
    initialized = true,
    offset_encoding = "utf-16",
    is_stopped = function()
      return false
    end,
    notify = function() end,
    request = function(self, method, params, cb)
      calls[#calls + 1] = { method = method, params = vim.deepcopy(params), client = self.id }
      local res, err
      if method == "lfnvim/version" then
        res = 2
      elseif method == "lfnvim/render" and cancel > 0 then
        cancel = cancel - 1
        err = { code = -32800, message = "The request has been cancelled." }
      elseif method == "lfnvim/render" then
        picture = picture + 1
        local selected = params.select or (params.selectAt and "KNode:sel:" .. params.selectAt.line) or nil
        res = fail and { error = fail }
          or {
            png = vim.base64.encode("picture " .. picture),
            width = params.width,
            height = params.height,
            zoom = params.zoom or 2,
            cx = params.cx or 100,
            cy = params.cy or 50,
            selected = selected or vim.NIL,
            selectedBox = selected and { 10, 10, 20, 20 } or vim.NIL,
            ms = 1,
          }
      elseif method == "lfnvim/locate" then
        res = {
          uri = target,
          range = { start = { line = 14, character = 0 }, ["end"] = { line = 19, character = 1 } },
          kind = "Reactor",
          key = "KNode:sink",
          expandable = true,
        }
      elseif method == "lfnvim/toggle" then
        res = { done = true, expanded = true }
      elseif method == "lfnvim/elements" then
        -- two reactors: at cells (1, 2) and (4, 10) of 10x20-pixel cells
        res = { { box = { 20, 20, 40, 30 }, key = "a" }, { box = { 100, 80, 60, 40 }, key = "b" } }
      elseif method == "lfnvim/options" then
        res = {
          { id = "C1", name = "Appearance", type = "category", value = true },
          { id = "K1", name = "Reaction Names", type = "check", value = false, category = "C1" },
          { id = "H1", name = "Reactor Parameters", type = "choice", value = "None", values = { "None", "Table in Body" } },
        }
      elseif method == "lfnvim/setOption" then
        res = true
      else
        err = { message = "unknown " .. method }
      end
      vim.defer_fn(function()
        cb(err, res)
      end, (slow and method == "lfnvim/render") and slow or delay)
      return true, #calls
    end,
  }
  -- the server of another project
  local other = setmetatable({ id = 4244 }, { __index = fake })
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  vim.lsp.get_client_by_id = function(id)
    return (id == fake.id and fake) or (id == other.id and other) or saved.by_id(id)
  end
  config.setup({ diagram = { port = 0 } })
  local ok, e = pcall(function()
    open(fixtures .. "/Hello.lf")
    local code_win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_cursor(code_win, { 16, 2 })
    D.open("split")
    assert(vim.wait(2000, function()
      return #shown >= 1
    end, 20), "a picture is shown")
    eq(of("lfnvim/render")[1].params.selectAt, { uri = target, line = 15, character = 2 }, "what is under the cursor is highlighted")
    assert(view.is_running(), "shown")
    assert(not D.is_running(), "no diagram server (no port)")
    local win = view.window()
    local cols, rows = vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win)
    local r = of("lfnvim/render")[1].params
    eq({ r.uri, r.width, r.height, r.zoom }, { target, cols * 10, rows * 20, nil }, "drawn at the window's size, fitted")
    eq({ shown[#shown].cols, shown[#shown].rows, shown[#shown].data }, { cols, rows, vim.base64.encode("picture 1") })

    local function rendered(n)
      assert(vim.wait(2000, function()
        return #of("lfnvim/render") >= n
      end, 10), "drawn again")
      vim.wait(50)
      return of("lfnvim/render")[n].params
    end
    -- + zooms in at the cursor: the diagram point there stays
    vim.api.nvim_set_current_win(win)
    vim.api.nvim_win_set_cursor(win, { 3, 0 })
    vim.cmd("normal! 04l")
    vim.api.nvim_feedkeys("+", "x", false)
    r = rendered(2)
    eq(r.select, "KNode:sel:15", "and stays highlighted")
    local x, y = 45, 50 -- centre of cell (2, 4)
    local px, py = 100 + (x - cols * 5) / 2, 50 + (y - rows * 10) / 2
    eq(r.zoom, 2.5, "zoomed in by a step")
    assert(math.abs(r.cx + (x - cols * 5) / r.zoom - px) < 1e-6 and math.abs(r.cy + (y - rows * 10) / r.zoom - py) < 1e-6, "zoomed at the cursor")
    vim.api.nvim_feedkeys("L", "x", false)
    local after = rendered(3)
    assert(math.abs(after.cx - (r.cx + cols * 10 / 4 / 2.5)) < 1e-6 and after.cy == r.cy, "L pans right")
    vim.api.nvim_feedkeys("=", "x", false)
    eq(rendered(4).zoom, nil, "= fits again")

    -- <CR> jumps to the source of what is under the cursor
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    assert(vim.wait(2000, function()
      return #of("lfnvim/locate") == 1
    end, 10), "asked what is there")
    eq({ of("lfnvim/locate")[1].params.x, of("lfnvim/locate")[1].params.y }, { 45, 50 })
    assert(vim.wait(2000, function()
      return vim.api.nvim_win_get_cursor(code_win)[1] == 15
    end, 10), "the code window shows the reactor")
    eq(vim.api.nvim_get_current_win(), win, "and the split keeps the focus")
    assert(vim.wait(2000, function()
      return of("lfnvim/render")[#of("lfnvim/render")].params.select == "KNode:sink"
    end, 10), "the clicked element is highlighted")

    -- za expands/collapses the reactor under the cursor, and draws again
    local n0 = #of("lfnvim/render")
    vim.api.nvim_feedkeys("za", "x", false)
    assert(vim.wait(2000, function()
      return #of("lfnvim/toggle") == 1 and #of("lfnvim/render") > n0
    end, 10), "toggled and drawn")
    eq({ of("lfnvim/toggle")[1].params.x, of("lfnvim/toggle")[1].params.y }, { 45, 50 })

    -- <Tab> moves the cursor to the next reactor
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "x", false)
    assert(vim.wait(2000, function()
      return vim.api.nvim_win_get_cursor(win)[1] ~= 1 or vim.fn.col(".") > 1
    end, 10), "moved")
    eq({ vim.fn.winline() - 1, vim.fn.wincol() - 1 }, { 1, 4 }, "to the first reactor's title")
    vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "x", false)
    vim.wait(200)
    eq({ vim.fn.winline() - 1, vim.fn.wincol() - 1 }, { 4, 13 }, "then the next")

    -- o: the options, as a menu
    local select = vim.ui.select
    local menu
    vim.ui.select = function(items, opts, on_choice)
      menu = vim.tbl_map(function(it)
        return opts.format_item and opts.format_item(it) or it
      end, items)
      on_choice(items[1])
    end
    n0 = #of("lfnvim/render")
    vim.api.nvim_feedkeys("o", "x", false)
    assert(vim.wait(2000, function()
      return #of("lfnvim/setOption") == 1 and #of("lfnvim/render") > n0
    end, 10), "an option set, and drawn again")
    vim.ui.select = select
    eq(menu, { "[ ] Appearance › Reaction Names", "    Reactor Parameters: None" })
    eq(of("lfnvim/setOption")[1].params, { id = "K1", value = true })

    -- A right-click on the diagram lists them too, from any window, instead of
    -- opening Neovim's menu; one beside the diagram is left alone.
    local mousepos, popups = vim.fn.getmousepos, 0
    local popup_au = vim.api.nvim_create_autocmd("MenuPopup", {
      callback = function()
        popups = popups + 1
      end,
    })
    local mouse_win = win
    vim.fn.getmousepos = function()
      return { winid = mouse_win, winrow = 2, wincol = 3 }
    end
    local listed = 0
    vim.ui.select = function(items)
      listed = listed + #items
    end
    vim.api.nvim_set_current_win(code_win)
    vim.api.nvim_feedkeys(vim.keycode("<RightMouse><RightRelease>"), "x", false)
    assert(vim.wait(2000, function()
      return listed > 0
    end, 10), "a right-click lists the options")
    eq({ listed, popups }, { 2, 0 }, "once, without Neovim's menu")
    eq(vim.api.nvim_get_current_win(), code_win, "the focus stays")
    mouse_win = code_win
    vim.api.nvim_feedkeys(vim.keycode("<RightMouse><RightRelease>"), "x", false)
    vim.wait(100)
    eq(listed, 2, "not for a right-click in the code")
    -- Clicks on a list shown over the diagram are not for the diagram.
    mouse_win = win
    local located = #of("lfnvim/locate")
    vim.api.nvim_feedkeys(":" .. vim.keycode("<LeftMouse><LeftRelease><Esc>"), "x", false)
    vim.wait(100)
    eq(#of("lfnvim/locate"), located, "a click while a prompt is open")
    vim.fn.getmousepos, vim.ui.select = mousepos, select
    vim.api.nvim_del_autocmd(popup_au)
    vim.api.nvim_set_current_win(win)

    -- A click while a picture is being drawn: the click's selection wins
    vim.wait(300) -- (pictures still being drawn)
    view.select_at(target, { line = 3, character = 0 })
    assert(vim.wait(2000, function()
      return of("lfnvim/render")[#of("lfnvim/render")].params.selectAt ~= nil
    end, 10))
    vim.wait(100)
    slow = 200
    vim.api.nvim_feedkeys("=", "x", false) -- (drawn with select = "KNode:sel:3")
    vim.wait(20)
    eq(of("lfnvim/render")[#of("lfnvim/render")].params.select, "KNode:sel:3")
    n0 = #of("lfnvim/render")
    vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false)
    vim.api.nvim_set_current_win(win)
    assert(vim.wait(2000, function()
      return #of("lfnvim/render") > n0
    end, 10), "drawn again after the click")
    eq(of("lfnvim/render")[#of("lfnvim/render")].params.select, "KNode:sink", "with what was clicked")
    vim.wait(300)
    slow = nil

    -- With code → diagram on, moving the cursor in the code highlights what is there
    D.set_sync(true)
    D.close() -- (a view opened with it on follows the cursor from the start)
    vim.api.nvim_set_current_win(code_win)
    D.open("split")
    assert(vim.wait(2000, function()
      return view.window() ~= nil and #of("lfnvim/render") > n0 + 1
    end, 10), "opened again")
    win = view.window()
    vim.api.nvim_set_current_win(code_win)
    vim.api.nvim_win_set_cursor(code_win, { 8, 2 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = vim.api.nvim_get_current_buf() })
    assert(vim.wait(2000, function()
      local p = of("lfnvim/render")[#of("lfnvim/render")].params
      return p.selectAt and p.selectAt.line == 7
    end, 10), "the cursor is followed")
    D.set_sync(false)
    vim.api.nvim_set_current_win(win)

    -- Changes sent to the server draw it again; several at once draw once more.
    local n = #of("lfnvim/render")
    delay = 100
    for _ = 1, 3 do
      vim.api.nvim_exec_autocmds("LspNotify", { data = { client_id = fake.id, method = "textDocument/didChange" } })
    end
    vim.wait(400)
    eq(#of("lfnvim/render"), n + 1, "a change draws once")
    vim.cmd("vertical resize -3")
    vim.api.nvim_exec_autocmds("WinResized", {}) -- (headless Neovim does not)
    vim.wait(50)
    vim.cmd("vertical resize -3")
    vim.api.nvim_exec_autocmds("WinResized", {})
    vim.wait(400)
    local last = of("lfnvim/render")[#of("lfnvim/render")].params
    eq(last.width, vim.api.nvim_win_get_width(win) * 10, "the last picture has the window's new size")
    assert(#of("lfnvim/render") <= n + 3, "one request at a time")
    delay = 0

    -- A failing picture keeps the last one
    n = #shown
    fail = "syntax error"
    vim.api.nvim_feedkeys("=", "x", false)
    vim.wait(200)
    eq(#shown, n, "the last picture stays")
    fail = nil

    -- A picture cancelled by the server (a document changed) is asked again
    n = #of("lfnvim/render")
    cancel = 2
    messages = {}
    vim.api.nvim_feedkeys("=", "x", false)
    assert(vim.wait(2000, function()
      return #of("lfnvim/render") == n + 3
    end, 10), "asked again")
    vim.wait(50)
    eq({ cancel, #messages, view.info().error }, { 0, 0, nil }, "and drawn, with no message")

    -- Another file: the diagram follows
    vim.api.nvim_set_current_win(code_win)
    open(fixtures .. "/lib/Lib.lf")
    local lib = vim.uri_from_fname(fixtures .. "/lib/Lib.lf")
    assert(vim.wait(2000, function()
      return of("lfnvim/render")[#of("lfnvim/render")].params.uri == lib
    end, 10), "follows the current file")

    -- Another project's server attaching to its own file is not the shown file's
    vim.wait(100)
    n = #of("lfnvim/render")
    D.on_lsp_attach(other, vim.fn.bufnr(fixtures .. "/Hello.lf"))
    vim.wait(200)
    eq(#of("lfnvim/render"), n, "not drawn by it")
    D.on_lsp_attach(other, vim.fn.bufnr(fixtures .. "/lib/Lib.lf"))
    assert(vim.wait(2000, function()
      return #of("lfnvim/render") > n
    end, 10), "the shown file's new server draws it")
    eq(calls[#calls].client, other.id)

    -- q hides it; :LFDiagram shows it again
    vim.api.nvim_set_current_win(view.window())
    vim.api.nvim_feedkeys("q", "x", false)
    assert(not view.is_visible(), "hidden")
    n = #of("lfnvim/render")
    D.open("float")
    assert(view.is_visible() and view.is_running(), "shown again, as a float")
    assert(vim.wait(2000, function()
      return #of("lfnvim/render") > n
    end, 10), "drawn again")
    eq(#of("lfnvim/version"), 2, "asked once per server whether it draws")
  end)
  D.close()
  assert(not view.is_visible(), "closed")
  for k, v in pairs(real) do
    kitty[k] = v
  end
  lsp.require_client, lsp.get_client, vim.lsp.get_client_by_id = saved.require_client, saved.get_client, saved.by_id
  config.setup({})
  assert(ok, e)
end)

test("view: a language server that cannot draw diagrams: the browser instead", function()
  local D, view, kitty = require("lf.diagram"), require("lf.diagram.view"), require("lf.diagram.kitty")
  local lsp, assets, config = require("lf.lsp"), require("lf.diagram.assets"), require("lf.config")
  local saved = { require_client = lsp.require_client, get_client = lsp.get_client, detect = kitty.detect, ensure = assets.ensure, ui_open = vim.ui.open }
  local asked = 0
  local fake = {
    id = 4343,
    name = "lf_ls",
    initialized = true,
    is_stopped = function()
      return false
    end,
    notify = function() end,
    request = function(_, method, _, cb)
      asked = asked + 1
      vim.schedule(function()
        cb({ code = -32603, message = "The json request '" .. method .. "' is unknown." })
      end)
      return true, asked
    end,
  }
  lsp.require_client = function()
    return fake
  end
  lsp.get_client = lsp.require_client
  kitty.detect = function()
    return true, "test"
  end
  local dir = tmp .. "/viewer2"
  vim.fn.mkdir(dir, "p")
  vim.fn.writefile({ "<html>viewer</html>" }, dir .. "/index.html")
  assets.ensure = function(_, cb)
    cb(dir)
  end
  local opened = 0
  vim.ui.open = function()
    opened = opened + 1
    return {}, nil
  end
  local ok, e = pcall(function()
    config.setup({ diagram = { port = 0, no_browser = false } })
    open(fixtures .. "/Hello.lf")
    messages = {}
    D.open("split")
    assert(vim.wait(1000, function()
      return opened > 0
    end, 10), "the browser opened")
    assert(messages[1] and messages[1]:find("does not draw diagrams", 1, true), tostring(messages[1]))
    assert(not view.is_visible() and D.is_running(), "no window in Neovim")
    D.open() -- (the browser is what is shown from now on: no message again)
    vim.wait(100)
    eq({ #messages, asked }, { 1, 1 }, "no message again, the server asked once")
  end)
  D.close()
  lsp.require_client, lsp.get_client, kitty.detect, assets.ensure = saved.require_client, saved.get_client, saved.detect, saved.ensure
  vim.ui.open = saved.ui_open
  config.setup({})
  assert(ok, e)
end)

test("health check runs", function()
  vim.cmd("checkhealth lf")
  local text
  vim.wait(10000, function() -- asynchronous since Neovim 0.12
    text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
    return text:find("Tools") ~= nil
  end)
  assert(text:find("Parser installed and up to date"), text)
  assert(text:find("Queries: " .. root, 1, true), text)
end)

print(("\n%d tests, %d failed"):format(count, failures))
vim.fn.delete(tmp, "rf")
os.exit(failures > 0 and 1 or 0)
