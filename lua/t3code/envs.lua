-- The T3 Code environments this editor talks to: the server on this machine, and any remote ones.
-- A remote one comes from `setup({ environments = … })` or from `:T3EnvAdd`, which redeems a
-- pairing link for a bearer token and keeps it under Neovim's state directory, readable by this
-- user only.
local M = {}

M.LOCAL = "local"

local decode_opts = { luanil = { object = true, array = true } }

---@class t3code.Environment
---@field id string
---@field label string
---@field is_local boolean?
---@field origin string?       https://host[:port] or http://host:port, remote only
---@field token string?
---@field token_cmd string[]?  command that prints a bearer token; wins over `token`
---@field saved boolean?       added with :T3EnvAdd, so it can be removed there

local function state_file()
  local dir = vim.fs.joinpath(vim.fn.stdpath("state"), "t3code")
  vim.fn.mkdir(dir, "p", "0o700")
  return vim.fs.joinpath(dir, "environments.json")
end

---@param text string
local function slug(text)
  local id = text:lower():gsub("[^%w]+", "-"):gsub("^-+", ""):gsub("-+$", "")
  return id ~= "" and id or "remote"
end

--- Reads `scheme://host[:port]` out of an address. Any path, query or fragment is dropped.
---@param address string
---@return { origin: string, host: string, port: integer, secure: boolean }|nil, string|nil
function M.parse_origin(address)
  local scheme, rest = vim.trim(address):match("^(%a+)://(.+)$")
  scheme = scheme and scheme:lower()
  local secure = scheme == "https" or scheme == "wss"
  if not scheme or not (secure or scheme == "http" or scheme == "ws") then
    return nil, "expected an https:// or http:// address, got " .. address
  end
  local authority = rest:match("^[^/?#]+")
  local host, port = authority:match("^%[([^%]]+)%]:?(%d*)$")
  if not host then
    host, port = authority:match("^([^:]+):?(%d*)$")
  end
  if not host then
    return nil, "cannot read a host from " .. address
  end
  port = tonumber(port) or (secure and 443 or 80)
  local bracketed = host:find(":", 1, true) and "[" .. host .. "]" or host
  local default = secure and 443 or 80
  return {
    origin = ("%s://%s%s"):format(secure and "https" or "http", bracketed, port == default and "" or ":" .. port),
    host = host,
    port = port,
    secure = secure,
  }
end

--- A pairing link (`https://host/pair#token=…`) or an address followed by a pairing code.
---@param text string
---@return { origin: string, token: string }|nil, string|nil
function M.parse_link(text)
  text = vim.trim(text)
  local address, code = text:match("^(%S+)%s+(%S+)$")
  local token
  if address then
    token = code
  else
    address = text
    token = text:match("[#?&]token=([^&#%s]+)")
  end
  if not token or token == "" then
    return nil, "no pairing token found: paste the pairing link `t3 pair` prints, or `<address> <code>`"
  end
  local parsed, err = M.parse_origin(address)
  if not parsed then
    return nil, err
  end
  return { origin = parsed.origin, token = vim.uri_decode(token) }
end

---@return t3code.Environment[]
local function saved()
  local file = io.open(state_file(), "r")
  if not file then
    return {}
  end
  local ok, list = pcall(vim.json.decode, file:read("*a"), decode_opts)
  file:close()
  return ok and type(list) == "table" and list or {}
end

---@param list t3code.Environment[]
local function write_saved(list)
  local fd = assert(vim.uv.fs_open(state_file(), "w", tonumber("600", 8)))
  vim.uv.fs_write(fd, vim.json.encode(list))
  vim.uv.fs_close(fd)
end

---@return t3code.Environment
local function local_env()
  return { id = M.LOCAL, label = vim.uv.os_gethostname() or "this machine", is_local = true }
end

--- The local environment first, then the configured remote ones, then the ones added with
--- :T3EnvAdd.
---@return t3code.Environment[]
function M.list()
  local out, seen = { local_env() }, { [M.LOCAL] = true }
  local function add(entry, from_state)
    local origin = entry.origin and M.parse_origin(entry.origin)
    local id = entry.id or slug(entry.name or entry.label or entry.origin or "")
    if origin and not seen[id] and id ~= M.LOCAL then
      seen[id] = true
      out[#out + 1] = {
        id = id,
        label = entry.label or entry.name or id,
        origin = origin.origin,
        token = entry.token,
        token_cmd = entry.token_cmd,
        saved = from_state or nil,
      }
    end
  end
  for _, entry in ipairs(require("t3code").config.environments or {}) do
    add(entry, false)
  end
  for _, entry in ipairs(saved()) do
    add(entry, true)
  end
  return out
end

---@param id string|nil
---@return t3code.Environment|nil
function M.get(id)
  id = id or M.LOCAL
  for _, env in ipairs(M.list()) do
    if env.id == id then
      return env
    end
  end
end

function M.label(id)
  local env = M.get(id)
  return env and env.label or id
end

--- Calls `cb` with the bearer token for a remote environment, or nil and why not.
---@param env t3code.Environment
---@param cb fun(token: string|nil, err: string|nil)
function M.token(env, cb)
  if env.token_cmd then
    local ok, err = pcall(vim.system, env.token_cmd, { text = true }, function(result)
      vim.schedule(function()
        local token = vim.trim(result.stdout or "")
        if result.code ~= 0 or token == "" then
          return cb(nil, ("`%s` failed: %s"):format(table.concat(env.token_cmd, " "), vim.trim(result.stderr or "")))
        end
        cb(token)
      end)
    end)
    if not ok then
      cb(nil, ("cannot run `%s`: %s"):format(table.concat(env.token_cmd, " "), err))
    end
    return
  end
  if env.token and env.token ~= "" then
    return cb(env.token)
  end
  cb(nil, ("no token for %s; add it again with :T3EnvAdd"):format(env.label))
end

--- curl, with the request's URL and form on the command line and the answer's body decoded.
---@param args string[]
---@param cb fun(body: table|nil, err: string|nil)
local function curl(args, cb)
  local cmd = vim.list_extend({ "curl", "--silent", "--show-error", "--max-time", "20", "--write-out", "\n%{http_code}" }, args)
  local ok, err = pcall(vim.system, cmd, { text = true }, function(result)
    vim.schedule(function()
      if result.code ~= 0 then
        return cb(nil, vim.trim(result.stderr or "curl failed"))
      end
      local body, status = (result.stdout or ""):match("^(.*)\n(%d+)$")
      local decoded_ok, decoded = pcall(vim.json.decode, body or "", decode_opts)
      if status ~= "200" then
        local message = decoded_ok and type(decoded) == "table" and (decoded.message or decoded.error_description or decoded.error)
        return cb(nil, ("HTTP %s%s"):format(status or "?", message and ": " .. tostring(message) or ""))
      end
      if not decoded_ok then
        return cb(nil, "the server did not answer with JSON; is this a T3 Code address?")
      end
      cb(decoded)
    end)
  end)
  if not ok then
    cb(nil, "cannot run curl: " .. tostring(err))
  end
end

--- Redeems a pairing link and saves the environment it opens.
---@param link string
---@param label string|nil  default: the name the server gives itself
---@param cb fun(env: t3code.Environment|nil, err: string|nil)
function M.add(link, label, cb)
  local target, parse_err = M.parse_link(link)
  if not target then
    return cb(nil, parse_err)
  end
  -- Looked up before the one-time code is spent, so a wrong address does not burn it.
  curl({ target.origin .. "/.well-known/t3/environment" }, function(descriptor, err)
    if not descriptor then
      return cb(nil, ("cannot reach %s: %s"):format(target.origin, err))
    end
    curl({
      "--request", "POST",
      "--data-urlencode", "grant_type=urn:ietf:params:oauth:grant-type:token-exchange",
      "--data-urlencode", "subject_token=" .. target.token,
      "--data-urlencode", "subject_token_type=urn:t3:params:oauth:token-type:environment-bootstrap",
      "--data-urlencode", "requested_token_type=urn:ietf:params:oauth:token-type:access_token",
      "--data-urlencode", "client_label=neovim",
      "--data-urlencode", "client_device_type=desktop",
      target.origin .. "/oauth/token",
    }, function(access, exchange_err)
      if not access or not access.access_token then
        return cb(nil, "the server refused the pairing code (they work once): " .. (exchange_err or "no token returned"))
      end
      local name = (label and label ~= "" and label) or descriptor.label or target.origin
      local entry = {
        id = slug(name),
        label = name,
        origin = target.origin,
        token = access.access_token,
        expires_at = access.expires_in and os.time() + access.expires_in or nil,
      }
      local list = vim.tbl_filter(function(existing)
        return existing.id ~= entry.id and existing.origin ~= entry.origin
      end, saved())
      list[#list + 1] = entry
      write_saved(list)
      cb(M.get(entry.id))
    end)
  end)
end

--- Forgets an environment added with :T3EnvAdd. The server keeps the session until it is revoked
--- there.
---@param id string
---@return boolean removed
function M.remove(id)
  local list = saved()
  local kept = vim.tbl_filter(function(entry)
    return entry.id ~= id
  end, list)
  if #kept == #list then
    return false
  end
  write_saved(kept)
  return true
end

return M
