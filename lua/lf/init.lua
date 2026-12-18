---@mod lf lf.nvim — Lingua Franca support for Neovim
---
--- Calling setup() is optional; it only changes the defaults (see lf.config).

local M = {}

--- Configure the plugin. Buffers that are already open are re-attached.
---@param opts? table
function M.setup(opts)
  require("lf.config").setup(opts)
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) and vim.bo[buf].filetype == "lf" then
      M.attach(buf)
    end
  end
end

---@return lf.Config
function M.get_config()
  return require("lf.config").options
end

local function set_keymaps(bufnr, keymaps)
  if type(keymaps) ~= "table" then
    return
  end
  local maps = {
    build = { "<cmd>LFBuild<cr>", "LF: build" },
    run = { "<cmd>LFRun<cr>", "LF: build and run" },
    validate = { "<cmd>LFValidate<cr>", "LF: validate" },
    diagram = { "<cmd>LFDiagram<cr>", "LF: show the diagram at the cursor" },
    library = { "<cmd>LFLibrary<cr>", "LF: reactor library" },
    show_ast = { "<cmd>LFShowAST<cr>", "LF: show AST" },
  }
  for name, lhs in pairs(keymaps) do
    local m = maps[name]
    if m and type(lhs) == "string" and lhs ~= "" then
      vim.keymap.set("n", lhs, m[1], { buffer = bufnr, silent = true, desc = m[2] })
    end
  end
end

--- Set up an LF buffer (called from ftplugin/lf.lua). Idempotent.
---@param bufnr? integer
function M.attach(bufnr)
  bufnr = (bufnr == nil or bufnr == 0) and vim.api.nvim_get_current_buf() or bufnr
  local cfg = require("lf.config").options
  local bo = vim.bo[bufnr]

  bo.commentstring = "// %s"
  bo.comments = "s1:/*,mb:*,ex:*/,://,:#"
  bo.formatoptions = bo.formatoptions:gsub("[tcroql]", "") .. "croql"
  bo.expandtab = not cfg.syntax.indent.use_tabs
  bo.shiftwidth = cfg.syntax.indent.size
  bo.softtabstop = cfg.syntax.indent.size
  bo.tabstop = cfg.syntax.indent.size
  bo.smartindent = true
  vim.b[bufnr].undo_ftplugin = "setl commentstring< comments< formatoptions< expandtab< shiftwidth< softtabstop< tabstop< smartindent<"

  require("lf.treesitter").attach(bufnr)
  set_keymaps(bufnr, cfg.keymaps)

  local group = vim.api.nvim_create_augroup("lf.buffer", { clear = false })
  vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
  if cfg.build.auto_validate then
    vim.api.nvim_create_autocmd("BufWritePost", {
      group = group,
      buffer = bufnr,
      callback = function(ev)
        require("lf.build").validate(ev.buf)
      end,
    })
  end

  if cfg.lsp.enabled and cfg.lsp.auto_start then
    require("lf.lsp").start(bufnr)
  end
end

return M
