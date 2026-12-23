-- lf.nvim: Lingua Franca support. Everything here is cheap; modules load on demand.
if vim.g.loaded_lf_nvim then
  return
end
vim.g.loaded_lf_nvim = true

if vim.fn.has("nvim-0.11") == 0 then
  vim.notify("lf.nvim requires Neovim >= 0.11", vim.log.levels.ERROR)
  return
end

-- `.ulf` files (LF >= 0.13) are Lingua Franca files without a mandatory target.
vim.filetype.add({ extension = { lf = "lf", ulf = "lf" } })

require("lf.commands").register()

-- Injection directive used by queries/lf/injections.scm. Registered eagerly so
-- that LF trees parsed outside LF buffers (e.g. picker previews) work too.
vim.treesitter.query.add_directive("lf-target-language!", function(_, _, source, _, metadata)
  if type(source) == "number" then
    metadata["injection.language"] = require("lf.treesitter").injection_language(source)
  end
end, { force = true, all = true })

local group = vim.api.nvim_create_augroup("lf", { clear = true })

vim.api.nvim_create_autocmd("LspProgress", {
  group = group,
  callback = function(ev)
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    if client and client.name == "lf_ls" then
      require("lf.build").on_progress(ev)
    end
  end,
})

vim.api.nvim_create_autocmd("LspAttach", {
  group = group,
  callback = function(ev)
    local client = vim.lsp.get_client_by_id(ev.data.client_id)
    if client and client.name == "lf_ls" and package.loaded["lf.diagram"] then
      require("lf.diagram").on_lsp_attach(client, ev.buf)
    end
  end,
})
