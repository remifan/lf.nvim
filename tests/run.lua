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

test("util helpers", function()
  local util = require("lf.util")
  eq(util.relative("/p/src", "/p/src/lib/A.lf"), "lib/A.lf")
  eq(util.relative("/p/src/sub", "/p/src/lib/A.lf"), "../lib/A.lf")
  eq(vim.fs.basename(util.newest_jar({ "/x/lsp-0.13.0-all.jar", "/x/lsp-0.9.0-all.jar", "/x/lsp-0.12.1-all.jar" })), "lsp-0.13.0-all.jar")
  local bufnr = vim.fn.bufadd(fixtures .. "/lib/Lib.lf")
  eq(util.project_root(bufnr), vim.fs.dirname(fixtures), "root is the parent of src/")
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

local function ws_client(port, headers)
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
      "GET /ws HTTP/1.1\r\nHost: "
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
  function c.close()
    sock:close()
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
    on_message = function(conn, text)
      srv:send(conn, "echo:" .. text)
    end,
  }))

  local function http(path, host)
    local res
    vim.system(
      { "curl", "-s", "-w", "\n%{http_code}", "-H", "Host: " .. (host or "localhost"), ("http://127.0.0.1:%d%s"):format(srv.port, path) },
      { text = true },
      function(r)
        res = r.stdout
      end
    )
    vim.wait(5000, function()
      return res ~= nil
    end)
    return res
  end
  if vim.fn.executable("curl") == 1 then
    assert(http("/"):find("viewer"), "index served")
    assert(http("/../../etc/passwd"):find("404$"), "no traversal")
    assert(http("/", "attacker.example"):find("403$"), "DNS rebinding blocked")
  end

  local good = ws_client(srv.port, { origin = "http://127.0.0.1:" .. srv.port })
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

  local evil = ws_client(srv.port, { origin = "http://evil.example" })
  vim.wait(3000, function()
    return evil.status ~= nil
  end)
  eq(evil.status, "403")
  good.close()
  evil.close()
  srv:close()
end)

---------------------------------------------------------------------------
-- Integration: tree-sitter parser, queries and injections
---------------------------------------------------------------------------

local ts = require("lf.treesitter")

test("parser compiles from the bundled sources; legacy queries are removed", function()
  local legacy = vim.fn.stdpath("data") .. "/site/queries/lf"
  vim.fn.mkdir(legacy, "p")
  vim.fn.writefile({ "; Lingua Franca highlights (old copy)" }, legacy .. "/highlights.scm")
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
  eq(vim.fn.isdirectory(legacy), 0, "legacy copy removed")
  eq(vim.fn.filereadable(root .. "/queries/lf/highlights.scm"), 1, "bundled queries kept")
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
end)

test("target detection follows the target declaration", function()
  open(fixtures .. "/Py.lf")
  eq(ts.declared_target(0), "Python")
  eq(ts.injection_language(0), "python")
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
  vim.wait(1200)
  eq(#vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}), 0, "flash cleared")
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
