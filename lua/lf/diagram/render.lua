---@mod lf.diagram.render Diagrams drawn by the language server
---
--- lf.nvim's language server jar (lsp-render/ in this repository) can draw a
--- diagram itself, as a PNG, and tell what is at a point of it: the diagram in
--- Neovim needs no browser then. Jars from elsewhere (or older ones) cannot:
--- only the browser shows their diagrams.

local M = {}

-- The requests used here are those of this version (NvimRenderExtension.VERSION);
-- later versions only add to them.
local VERSION = 2
-- How long to wait for a server that is still starting.
local START_WAIT_MS = 120000

local known = {} ---@type table<integer, boolean>  client id → can draw

--- Call `cb` once the client is initialized (false if it stops first).
---@param client vim.lsp.Client
---@param cb fun(ok: boolean)
local function when_ready(client, cb)
  if client.initialized then
    return cb(true)
  end
  local start = vim.uv.now()
  local timer = assert(vim.uv.new_timer())
  timer:start(
    100,
    100,
    vim.schedule_wrap(function()
      local stopped = client:is_stopped()
      if client.initialized or stopped or vim.uv.now() - start > START_WAIT_MS then
        timer:stop()
        timer:close()
        cb(client.initialized and not stopped)
      end
    end)
  )
end

--- Whether the client's server draws diagrams (asked once per server).
---@param client vim.lsp.Client
---@param cb fun(yes: boolean)
function M.supported(client, cb)
  if known[client.id] ~= nil then
    return cb(known[client.id])
  end
  when_ready(client, function(ok)
    if not ok then
      return cb(false)
    end
    local sent = client:request("lfnvim/version", nil, function(err, version)
      known[client.id] = not err and type(version) == "number" and version >= VERSION
      cb(known[client.id])
    end, 0)
    if not sent then
      cb(false)
    end
  end)
end

---@class lf.RenderParams
---@field uri string
---@field width integer  pixels
---@field height integer
---@field zoom? number  pixels per diagram unit (nil: fit the diagram)
---@field cx? number  diagram point at the centre (with zoom)
---@field cy? number
---@field select? string  element to highlight (a key from locate or a render)
---@field selectAt? { uri: string, line: integer, character: integer }  or what shows this code

---@class lf.Rendered
---@field png string  base64
---@field width integer
---@field height integer
---@field zoom number
---@field cx number
---@field cy number
---@field selected? string  the highlighted element's key
---@field selectedBox? number[]  and its extent in the picture: x, y, width, height
---@field ms integer  server time

--- Draw the diagram of a document.
---@param client vim.lsp.Client
---@param params lf.RenderParams
---@param cb fun(err?: string, r?: lf.Rendered)
function M.render(client, params, cb)
  local sent = client:request("lfnvim/render", params, function(err, r)
    if err or type(r) ~= "table" then
      return cb(err and err.message or "no answer")
    end
    if r.error and r.error ~= vim.NIL then
      return cb(r.error)
    end
    cb(nil, r)
  end, 0)
  if not sent then
    cb("the language server is not running")
  end
end

---@class lf.Located
---@field uri string
---@field range lsp.Range
---@field kind string  e.g. Reactor, Instantiation, Connection
---@field key? string  the element, to highlight it
---@field expandable boolean  a reactor that can be expanded or collapsed

--- What is at a pixel of the last picture of a document (nil: nothing).
---@param client vim.lsp.Client
---@param uri string
---@param x number
---@param y number
---@param cb fun(r?: lf.Located)
function M.locate(client, uri, x, y, cb)
  local sent = client:request("lfnvim/locate", { uri = uri, x = x, y = y }, function(err, r)
    cb((not err and type(r) == "table" and type(r.uri) == "string") and r or nil)
  end, 0)
  if not sent then
    cb(nil)
  end
end

--- Expand or collapse the reactor at a pixel of the last picture; `cb(true)`
--- if done (draw again to see it).
---@param cb fun(done: boolean)
function M.toggle(client, uri, x, y, cb)
  local sent = client:request("lfnvim/toggle", { uri = uri, x = x, y = y }, function(err, r)
    cb(not err and type(r) == "table" and r.done == true)
  end, 0)
  if not sent then
    cb(false)
  end
end

---@class lf.DiagramElement
---@field box number[]  x, y, width, height in the last picture
---@field key string
---@field name? string

--- The reactors in the last picture of a document.
---@param cb fun(elements: lf.DiagramElement[])
function M.elements(client, uri, cb)
  local sent = client:request("lfnvim/elements", { uri = uri, x = 0, y = 0 }, function(err, r)
    cb((not err and type(r) == "table") and r or {})
  end, 0)
  if not sent then
    cb({})
  end
end

---@class lf.DiagramOption
---@field id string
---@field name string
---@field type "check"|"choice"|"range"|"text"|"separator"|"category"
---@field value any
---@field values? string[]
---@field min? number
---@field max? number
---@field step? number
---@field category? string  id of its category

--- The diagram's synthesis options (once a diagram was drawn).
---@param cb fun(options: lf.DiagramOption[])
function M.options(client, cb)
  local sent = client:request("lfnvim/options", nil, function(err, r)
    cb((not err and type(r) == "table") and r or {})
  end, 0)
  if not sent then
    cb({})
  end
end

--- Set a synthesis option (draw again to see it).
---@param cb fun(ok: boolean)
function M.set_option(client, id, value, cb)
  local sent = client:request("lfnvim/setOption", { id = id, value = value }, function(err, r)
    cb(not err and r == true)
  end, 0)
  if not sent then
    cb(false)
  end
end

function M._forget(client_id)
  known[client_id] = nil
end

return M
