-- Adding, listing and forgetting the remote environments the editor talks to.
local envs = require("t3code.envs")

local M = {}

local function notify(message, level)
  vim.notify("t3code: " .. message, level or vim.log.levels.INFO)
end

--- Redeems a pairing link and connects to the environment it opens.
---@param link string|nil  asked for when absent
---@param label string|nil
function M.add(link, label)
  if not link or vim.trim(link) == "" then
    return vim.ui.input({ prompt = "Pairing link from `t3 pair` (or: <address> <code>)\n> " }, function(text)
      if text and vim.trim(text) ~= "" then
        M.add(text, label)
      end
    end)
  end
  notify("pairing…")
  envs.add(link, label, function(env, err)
    if not env then
      return notify(err, vim.log.levels.ERROR)
    end
    local _, connect_err = require("t3code").client(env.id)
    if connect_err then
      return notify(("added %s, but cannot connect: %s"):format(env.label, connect_err), vim.log.levels.WARN)
    end
    notify(("added %s (%s)"):format(env.label, env.origin))
  end)
end

---@param env t3code.Environment
local function act_on(env)
  if env.is_local then
    return notify("this is the T3 Code server on this machine; it is found automatically")
  end
  local t3 = require("t3code")
  local items = { { label = "Reconnect", value = "reconnect" } }
  if env.saved then
    items[#items + 1] = { label = "Forget this environment", value = "forget" }
  end
  require("t3code.pickers").pick({
    title = env.label,
    items = items,
    on_select = function(action)
      if action == "reconnect" then
        t3.stop(env.id)
        local _, err = t3.client(env.id)
        return notify(err and ("cannot connect to " .. env.label .. ": " .. err) or ("reconnecting to " .. env.label), err and vim.log.levels.ERROR)
      end
      if vim.fn.confirm(("Forget %s? Its session stays valid on the server until revoked there."):format(env.label), "&Forget\n&Keep", 2) == 1 then
        t3.stop(env.id)
        envs.remove(env.id)
        notify("forgot " .. env.label)
      end
    end,
  })
end

--- Lists the environments with how each is doing.
function M.manage()
  local t3 = require("t3code")
  local items = {}
  for _, env in ipairs(envs.list()) do
    local status = t3.status(env.id)
    items[#items + 1] = {
      label = ("%s %-16s  %s  (%s)"):format(status == "connected" and "●" or "○", env.label, env.origin or "this machine", status),
      value = env,
    }
  end
  items[#items + 1] = { label = "+ Add an environment…", value = false }
  require("t3code.pickers").pick({
    title = "T3 environments",
    items = items,
    on_select = function(env)
      if env then
        act_on(env)
      else
        M.add()
      end
    end,
  })
end

return M
