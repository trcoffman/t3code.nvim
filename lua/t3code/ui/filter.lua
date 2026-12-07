-- The sidebar's filters: which projects and which environments it lists. Nothing chosen means
-- everything shows. Choices last until Neovim exits.
local store = require("t3code.store")
local envs = require("t3code.envs")

local M = {
  ---@type table<string, string>|nil project id -> its title when chosen; nil shows every project
  projects = nil,
  ---@type table<string, string>|nil environment id -> its label when chosen; nil shows every one
  envs = nil,
}

local DONE, CLEAR = {}, {}

local listeners = {}

--- `fn` runs whenever a filter changes.
function M.on_change(fn)
  listeners[#listeners + 1] = fn
end

local function changed()
  for _, fn in ipairs(listeners) do
    pcall(fn)
  end
end

---@param record table a thread or project shell
local function env_of(record)
  return record._env or envs.LOCAL
end

--- Whether the sidebar lists the thread under the current filters.
---@param thread table
function M.matches(thread)
  if M.envs and not M.envs[env_of(thread)] then
    return false
  end
  if M.projects and not M.projects[thread.projectId] then
    return false
  end
  return true
end

function M.active()
  return M.projects ~= nil or M.envs ~= nil
end

function M.clear()
  if M.active() then
    M.projects, M.envs = nil, nil
    changed()
  end
end

--- The one project the filter narrows to, when it narrows to exactly one that is still known.
---@return table|nil
function M.only_project()
  if not M.projects then
    return nil
  end
  local id = next(M.projects)
  return next(M.projects, id) == nil and store.projects[id] or nil
end

--- The one environment the filter narrows to, if it is exactly one.
---@return string|nil
function M.only_env()
  if not M.envs then
    return nil
  end
  local id = next(M.envs)
  return next(M.envs, id) == nil and id or nil
end

---@param set table<string, string>
---@param prefix string|nil
local function names(set, prefix)
  local out = {}
  for _, label in pairs(set) do
    out[#out + 1] = (prefix or "") .. label
  end
  table.sort(out)
  return table.concat(out, ", ")
end

--- What the sidebar's header says about the filters, or nil when there are none.
---@return string|nil
function M.summary()
  if not M.active() then
    return nil
  end
  local parts = {}
  if M.projects then
    parts[#parts + 1] = names(M.projects)
  end
  if M.envs then
    parts[#parts + 1] = names(M.envs, "@")
  end
  return table.concat(parts, " · ")
end

--- Listed, unarchived threads per key.
---@param key fun(thread: table): string
local function counts(key)
  local out = {}
  for _, thread in ipairs(store.list()) do
    local k = key(thread)
    out[k] = (out[k] or 0) + 1
  end
  return out
end

--- A checklist that applies each tick at once, so the sidebar behind it follows; Done closes it.
---@param opts { title: string, field: "projects"|"envs", options: fun(): { id: string, label: string, name: string }[] }
local function checklist(opts)
  local function step()
    local chosen = M[opts.field]
    local items = {}
    for _, option in ipairs(opts.options()) do
      items[#items + 1] = {
        label = ("%s %s"):format(chosen and chosen[option.id] and "[x]" or "[ ]", option.label),
        value = option,
      }
    end
    if chosen then
      items[#items + 1] = { label = "Show all", value = CLEAR }
    end
    local count = chosen and vim.tbl_count(chosen) or 0
    items[#items + 1] = { label = count > 0 and ("Done  (%d shown)"):format(count) or "Done  (all shown)", value = DONE }
    require("t3code.pickers").pick({
      title = opts.title .. "  (tick any, then Done)",
      items = items,
      on_select = function(value)
        if value == DONE then
          return
        end
        if value == CLEAR then
          M[opts.field] = nil
        else
          local set = M[opts.field] or {}
          if set[value.id] then
            set[value.id] = nil
          else
            set[value.id] = value.name
          end
          M[opts.field] = next(set) ~= nil and set or nil
        end
        changed()
        step()
      end,
    })
  end
  step()
end

--- Picks the projects the sidebar lists. Only projects in the environments it lists are offered.
function M.pick_projects()
  checklist({
    title = "Sidebar: projects",
    field = "projects",
    options = function()
      local per_project = counts(function(thread)
        return thread.projectId or ""
      end)
      local several_envs = #envs.list() > 1
      local out = {}
      for id, project in pairs(store.projects) do
        if not M.envs or M.envs[env_of(project)] then
          local title = project.title or id
          local tag = several_envs and not store.is_local(project) and ("  @" .. envs.label(project._env)) or ""
          out[#out + 1] = { id = id, name = title, label = ("%s%s  (%d)"):format(title, tag, per_project[id] or 0) }
        end
      end
      -- A chosen project whose environment has dropped stays listed, so it can be unticked.
      for id, title in pairs(M.projects or {}) do
        if not store.projects[id] then
          out[#out + 1] = { id = id, name = title, label = title .. "  (not connected)" }
        end
      end
      table.sort(out, function(a, b)
        return a.label:lower() < b.label:lower()
      end)
      return out
    end,
  })
end

--- Picks the environments the sidebar lists.
function M.pick_envs()
  checklist({
    title = "Sidebar: environments",
    field = "envs",
    options = function()
      local t3 = require("t3code")
      local per_env = counts(env_of)
      local out = {}
      for _, env in ipairs(envs.list()) do
        local status = t3.status(env.id)
        local note = status ~= "connected" and ("  " .. status) or ""
        out[#out + 1] = {
          id = env.id,
          name = env.label,
          label = ("%s%s%s  (%d)"):format(env.label, env.is_local and "  (this machine)" or "", note, per_env[env.id] or 0),
        }
      end
      return out
    end,
  })
end

return M
