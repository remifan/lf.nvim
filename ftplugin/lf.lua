-- Lingua Franca filetype plugin (all logic lives in lua/lf/init.lua)
if vim.b.did_ftplugin then
  return
end
vim.b.did_ftplugin = 1

require("lf").attach(0)
