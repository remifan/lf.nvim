---@mod lf.ast Show the LF AST (S-expression) produced by the language server

local lsp = require("lf.lsp")
local util = require("lf.util")

local M = {}

--- Tokenize an S-expression into "(", ")" and atoms (strings kept intact).
local function tokenize(s)
  local tokens, i, n = {}, 1, #s
  while i <= n do
    local c = s:sub(i, i)
    if c == "(" or c == ")" then
      tokens[#tokens + 1] = c
      i = i + 1
    elseif c:match("%s") then
      i = i + 1
    elseif c == '"' then
      local j = i + 1
      while j <= n do
        local cj = s:sub(j, j)
        if cj == "\\" then
          j = j + 2
        elseif cj == '"' then
          break
        else
          j = j + 1
        end
      end
      tokens[#tokens + 1] = s:sub(i, j)
      i = j + 1
    else
      local j = s:find("[%s()]", i) or n + 1
      tokens[#tokens + 1] = s:sub(i, j - 1)
      i = j
    end
  end
  return tokens
end

local function parse(tokens)
  local pos = 1
  local function expr()
    local t = tokens[pos]
    pos = pos + 1
    if t ~= "(" then
      return t
    end
    local list = {}
    while tokens[pos] and tokens[pos] ~= ")" do
      list[#list + 1] = expr()
    end
    pos = pos + 1
    return list
  end
  local out = {}
  while pos <= #tokens do
    out[#out + 1] = expr()
  end
  return out
end

local WIDTH = 80

local function flat(node)
  if type(node) ~= "table" then
    return node
  end
  local parts = {}
  for i, c in ipairs(node) do
    parts[i] = flat(c)
  end
  return "(" .. table.concat(parts, " ") .. ")"
end

local function render(node, indent, lines)
  local one = flat(node)
  if type(node) ~= "table" or #one + #indent <= WIDTH then
    lines[#lines + 1] = indent .. one
    return
  end
  lines[#lines + 1] = indent .. "(" .. flat(node[1])
  for i = 2, #node do
    render(node[i], indent .. "  ", lines)
  end
  lines[#lines] = lines[#lines] .. ")"
end

--- Pretty-print an S-expression string into lines.
---@param sexp string
---@return string[]
function M.format(sexp)
  local lines = {}
  for _, node in ipairs(parse(tokenize(sexp))) do
    render(node, "", lines)
  end
  return lines
end

---@param cb fun(ast: string)
local function request(cb)
  local bufnr = vim.api.nvim_get_current_buf()
  local client = lsp.require_client(bufnr)
  if not client then
    return
  end
  client:request("parser/ast", vim.uri_from_bufnr(bufnr), function(err, result)
    if err then
      return util.error("Failed to get AST: " .. err.message)
    end
    if type(result) ~= "string" or result == "" then
      return util.warn("The server returned no AST.")
    end
    cb(result)
  end, bufnr)
end

function M.show()
  local name = vim.fn.expand("%:t")
  request(function(ast)
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, M.format(ast))
    vim.bo[buf].filetype = "lisp" -- S-expression highlighting
    vim.bo[buf].modifiable = false
    vim.bo[buf].bufhidden = "wipe"
    pcall(vim.api.nvim_buf_set_name, buf, "lf-ast://" .. name)
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, buf)
    vim.wo.foldmethod = "indent"
    vim.wo.foldlevel = 2
    vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, desc = "Close AST" })
  end)
end

---@param path? string
function M.export(path)
  path = (path and path ~= "") and path or (vim.fn.expand("%:p:r") .. ".sexp")
  request(function(ast)
    if util.write_file(path, ast) then
      util.notify("AST written to " .. vim.fn.fnamemodify(path, ":~:."))
    else
      util.error("Could not write " .. path)
    end
  end)
end

return M
