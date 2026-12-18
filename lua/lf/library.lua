---@mod lf.library Browse and import reactors from project and Lingo libraries

local lsp = require("lf.lsp")
local util = require("lf.util")

local M = {}

---@class lf.LibraryReactor
---@field name string
---@field path string  absolute path of the defining file
---@field line integer 1-based start line
---@field package? string  Lingo package name (nil for local libraries)

--- Library files of the project: `src/lib/**` and Lingo packages in `build/lfc_include`.
---@param root string
---@return { path: string, package?: string }[]
function M.library_files(root)
  local files = {}
  local function is_lf(name)
    return name:match("%.u?lf$") ~= nil
  end
  local lib = vim.fs.joinpath(root, "src", "lib")
  for _, p in ipairs(vim.fs.find(is_lf, { path = lib, type = "file", limit = math.huge })) do
    files[#files + 1] = { path = p }
  end
  local include = vim.fs.joinpath(root, "build", "lfc_include")
  for name, kind in vim.fs.dir(include) do
    if kind == "directory" then
      local pkg_lib = vim.fs.joinpath(include, name, "src", "lib")
      for _, p in ipairs(vim.fs.find(is_lf, { path = pkg_lib, type = "file", limit = math.huge })) do
        files[#files + 1] = { path = p, package = name }
      end
    end
  end
  return files
end

--- Ask the server for the reactors defined in each library file.
---@param cb fun(reactors: lf.LibraryReactor[])
function M.collect(cb)
  local bufnr = vim.api.nvim_get_current_buf()
  local client = lsp.require_client(bufnr)
  if not client then
    return
  end
  local root = util.project_root(bufnr) or vim.fn.getcwd()
  local files = M.library_files(root)
  if #files == 0 then
    return util.warn("No library files found in " .. vim.fn.fnamemodify(root, ":~") .. "/src/lib or build/lfc_include.")
  end
  local reactors, pending = {}, #files
  for _, f in ipairs(files) do
    client:request("generator/getLibraryReactors", vim.uri_from_fname(f.path), function(err, result)
      if not err and type(result) == "table" then
        for _, r in ipairs(result.children or {}) do
          reactors[#reactors + 1] = {
            name = r.label,
            path = f.path,
            line = r.position and r.position.start or 1,
            package = f.package,
          }
        end
      end
      pending = pending - 1
      if pending == 0 then
        table.sort(reactors, function(a, b)
          return a.name < b.name
        end)
        cb(reactors)
      end
    end, bufnr)
  end
end

---@param prompt string
---@param on_choice fun(r: lf.LibraryReactor)
local function pick(prompt, on_choice)
  M.collect(function(reactors)
    if #reactors == 0 then
      return util.warn("No reactors found in the libraries.")
    end
    vim.ui.select(reactors, {
      prompt = prompt,
      kind = "lf_reactor",
      format_item = function(r)
        local where = r.package and ("<" .. r.package .. "/" .. vim.fs.basename(r.path) .. ">")
          or vim.fn.fnamemodify(r.path, ":~:.")
        return ("%s  %s"):format(r.name, where)
      end,
    }, function(choice)
      if choice then
        on_choice(choice)
      end
    end)
  end)
end

--- Line (0-based) after the last import, or after the target declaration.
---@param bufnr integer
local function import_line(bufnr)
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr, "lf")
  if ok and parser then
    local root = parser:parse()[1]:root()
    local line = 0
    for child in root:iter_children() do
      local t = child:type()
      if t == "target_declaration" or t == "import_statement" then
        line = child:end_() + 1
      elseif child:named() and t ~= "line_comment" and t ~= "block_comment" then
        break
      end
    end
    return line
  end
  local last = 0
  for i, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if l:match("^%s*import%s") or l:match("^%s*target%s") then
      last = i
    elseif l:match("^%s*[%w@]") and not l:match("^%s*//") then
      break
    end
  end
  return last
end

---@param r lf.LibraryReactor
---@param bufnr? integer
function M.insert_import(r, bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local from
  if r.package then
    from = ("<%s/%s>"):format(r.package, vim.fs.basename(r.path))
  else
    local dir = vim.fs.dirname(vim.api.nvim_buf_get_name(bufnr))
    from = ('"%s"'):format(util.relative(dir, r.path))
  end
  local stmt = ("import %s from %s"):format(r.name, from)
  for _, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    if vim.trim(l) == stmt then
      return util.notify("Already imported: " .. r.name)
    end
  end
  local line = import_line(bufnr)
  vim.api.nvim_buf_set_lines(bufnr, line, line, false, { stmt })
  util.notify("Added: " .. stmt)
end

--- Pick a library reactor and jump to its definition.
function M.browse()
  pick("Reactor library", function(r)
    util.jump(r.path, { line = r.line - 1, character = 0 })
  end)
end

--- Pick a library reactor and add an import statement for it.
function M.import()
  local bufnr = vim.api.nvim_get_current_buf()
  pick("Import reactor", function(r)
    M.insert_import(r, bufnr)
  end)
end

--- Jump to the target declaration of the current file.
function M.goto_target()
  local bufnr = vim.api.nvim_get_current_buf()
  for i, l in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
    local col = l:find("target%s")
    if col and l:match("^%s*target%s") then
      vim.api.nvim_win_set_cursor(0, { i, col - 1 })
      return
    end
  end
  util.warn("No target declaration in this file.")
end

return M
