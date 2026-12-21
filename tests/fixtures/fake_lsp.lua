-- A stand-in for the Lingua Franca language server, run as
--   nvim -l fake_lsp.lua -jar <name>.jar
-- Like the real one, it keeps running when its input closes: it exits on
-- "exit" or a signal. It logs to <name>.jar.log ("start <pid>", the methods
-- it gets, "eof", "exit"). A name containing "slow" answers "initialize"
-- after 10 s; one containing "deaf" never answers "shutdown".

local jar = _G.arg[#_G.arg]
local slow, deaf = jar:find("slow", 1, true) ~= nil, jar:find("deaf", 1, true) ~= nil
local log = assert(io.open(jar .. ".log", "a"))
local function note(s)
  log:write(s, "\n")
  log:flush()
end
note("start " .. vim.fn.getpid())

-- (not io.stdout: on Windows it turns \n into \r\n)
local stdout = assert(vim.uv.new_pipe(false))
stdout:open(1)
local function send(msg)
  local body = vim.json.encode(msg)
  stdout:write(("Content-Length: %d\r\n\r\n%s"):format(#body, body))
end

local function handle(msg)
  if msg.method then
    note(msg.method)
  end
  if msg.method == "initialize" then
    local function answer()
      send({ jsonrpc = "2.0", id = msg.id, result = { capabilities = vim.empty_dict() } })
    end
    if slow then
      vim.defer_fn(answer, 10000)
    else
      answer()
    end
  elseif msg.method == "shutdown" then
    if not deaf then
      send({ jsonrpc = "2.0", id = msg.id, result = vim.NIL })
    end
  elseif msg.method == "exit" then
    os.exit(0)
  elseif msg.id and msg.method then
    send({ jsonrpc = "2.0", id = msg.id, result = vim.NIL })
  end
end

-- (read asynchronously, so that signals are handled while waiting)
local buf = ""
local stdin = assert(vim.uv.new_pipe(false))
stdin:open(0)
stdin:read_start(function(err, data)
  if err or not data then
    note("eof")
    stdin:close()
    return
  end
  buf = buf .. data
  while true do
    local head_end = buf:find("\r\n\r\n", 1, true)
    local len = head_end and tonumber(buf:sub(1, head_end):match("Content%-Length: (%d+)"))
    local rest = head_end and head_end + 4
    if not len or #buf < rest + len - 1 then
      return
    end
    local body = buf:sub(rest, rest + len - 1)
    buf = buf:sub(rest + len)
    vim.schedule(function()
      handle(vim.json.decode(body))
    end)
  end
end)

while true do
  vim.wait(60000)
end
