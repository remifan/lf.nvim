-- Run by tests/run.lua in a child Neovim (-c "luafile ..."), with the fake
-- language server (fake_lsp.lua): opens $LF_TEST_DIR/src/Main.lf, then does
-- what $LF_TEST_SCENARIO says.

local root, dir, scenario = vim.env.LF_TEST_ROOT, vim.env.LF_TEST_DIR, vim.env.LF_TEST_SCENARIO
local fake = root .. "/tests/fixtures/fake_lsp.lua"
if vim.env.LF_TEST_NO_PDEATHSIG then
  require("lf.lsp")._pdeathsig = false -- (as where setpriv is missing)
end
vim.cmd("runtime! plugin/lf*.lua ftdetect/*.lua")
require("lf").setup({
  lsp = {
    enabled = true, -- (off by default on Windows)
    jar_path = dir .. "/lsp-9.9.9-all.jar",
    java_cmd = vim.v.progpath,
    java_args = { "-l", fake },
  },
})

local function lf_client()
  return vim.lsp.get_clients({ name = "lf_ls", _uninitialized = true })[1]
end
local function logged(jar, what)
  local f = io.open(jar .. ".log")
  local text = f and f:read("*a") or ""
  if f then
    f:close()
  end
  return text:find(what, 1, true) ~= nil
end
local function check(ok, what)
  if not ok then
    io.stderr:write("exit_child: " .. what .. "\n")
    vim.cmd("cquit 3")
  end
end

vim.cmd.edit(dir .. "/src/Main.lf")
check(vim.bo.filetype == "lf", "filetype not detected")

if scenario == "starting-slow" then
  -- quit while the server is still answering "initialize"
  check(vim.wait(10000, function()
    return logged(dir .. "/lsp-9.9.9-all.jar", "initialize")
  end, 10), "server got no initialize")
  check(not lf_client().initialized, "server already initialized")
  vim.cmd("qa!")
end

check(vim.wait(10000, function()
  local c = lf_client()
  return c ~= nil and c.initialized
end, 10), "server not initialized")

if scenario == "restart" then
  -- another server Neovim waits for on quit (it never answers "shutdown"):
  -- while it waits, the restart's pending start must not run
  local other = vim.env.LF_TEST_OTHER .. "/x.jar"
  local cmd = { vim.v.progpath, "-l", fake, "-jar", other }
  if require("lf.lsp")._pdeathsig then
    cmd = vim.list_extend({ "setpriv", "--pdeathsig", "TERM", "--" }, cmd)
  end
  local id = vim.lsp.start({
    name = "other",
    cmd = cmd,
    root_dir = dir,
    exit_timeout = 1500,
    flags = vim.fn.has("nvim-0.12") == 0 and { exit_timeout = 1500 } or nil,
  })
  check(vim.wait(10000, function()
    local c = vim.lsp.get_client_by_id(id)
    return c ~= nil and c.initialized
  end, 10), "other server not initialized")
  -- (Neovim 0.11 waits for it but never stops it: do that after the wait)
  vim.api.nvim_create_autocmd("VimLeave", {
    callback = function()
      local c = vim.lsp.get_client_by_id(id)
      if c then
        c:stop(true)
      end
    end,
  })
  require("lf.lsp").restart()
  vim.cmd("qa!")
elseif scenario == "killed" then
  local f = assert(io.open(dir .. "/ready", "w"))
  f:close()
  -- (waits to be killed)
else
  vim.cmd("qa!")
end
