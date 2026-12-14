-- What the desktop composer's footer chooses: the model and its effort, how much the agent may do on
-- its own, and Chat or Plan. The model catalog comes from the server; the labels match the desktop app.
local M = {}

local CATALOG_TTL_MS = 5 * 60 * 1000

---@type { id: string, label: string, description: string }[]
M.RUNTIME_MODES = {
  { id = "approval-required", label = "Supervised", description = "Ask before commands and file changes." },
  { id = "auto-accept-edits", label = "Auto-accept edits", description = "Auto-approve edits, ask before other actions." },
  { id = "auto", label = "Auto", description = "Supported providers approve routine actions; others still ask." },
  { id = "full-access", label = "Full access", description = "Allow commands and edits without prompts." },
}

--- The option ids providers use for reasoning effort, as the desktop app lists them.
local EFFORT_IDS = { "reasoningEffort", "effort", "reasoning", "variant", "reasoning_effort", "thinking_level", "thought_level" }

local LOCAL = "local"
local catalogs = {} ---@type table<string, table[]>  one per environment: each server has its own providers
local fetched_at = {}
local waiting = {} ---@type table<string, fun(providers: table[]|nil, err: table|nil)[]>

--- Providers with their models, fetched once and refreshed after a few minutes.
---@param cb fun(providers: table[]|nil, err: table|nil)
---@param env string|nil  default: this machine
function M.load(cb, env)
  env = env or LOCAL
  if catalogs[env] and vim.uv.now() - (fetched_at[env] or 0) < CATALOG_TTL_MS then
    return cb(catalogs[env])
  end
  if waiting[env] then
    waiting[env][#waiting[env] + 1] = cb
    return
  end
  waiting[env] = { cb }
  require("t3code").request("server.getConfig", vim.empty_dict(), function(err, config)
    local callbacks = waiting[env]
    waiting[env] = nil
    if not err then
      catalogs[env], fetched_at[env] = config.providers or {}, vim.uv.now()
    end
    for _, fn in ipairs(callbacks) do
      fn(catalogs[env], err)
    end
  end, env)
end

function M.reset()
  catalogs, fetched_at, waiting = {}, {}, {}
end

---@param instance_id string|nil
---@param env string|nil
function M.provider(instance_id, env)
  for _, provider in ipairs(catalogs[env or LOCAL] or {}) do
    if provider.instanceId == instance_id then
      return provider
    end
  end
end

--- The catalog's entry for a selection, nil before the catalog arrives.
---@param selection table|nil
---@param env string|nil
local function catalog_model(selection, env)
  local provider = selection and M.provider(selection.instanceId, env)
  for _, model in ipairs(provider and provider.models or {}) do
    if model.slug == selection.model then
      return model
    end
  end
end

--- The model's display name, or its slug before the catalog arrives.
---@param selection table|nil
---@param env string|nil
function M.model_label(selection, env)
  if not selection then
    return "no model"
  end
  local model = catalog_model(selection, env)
  return model and model.name or selection.model
end

---@param model table|nil a catalog entry
---@return table[] descriptors the options the model takes: effort, fast mode, context window…
local function option_descriptors(model)
  return model and model.capabilities and model.capabilities.optionDescriptors or {}
end

--- The model's effort control: the one its agent marks as reasoning, else a known effort id.
---@param model table|nil a catalog entry
---@return table|nil descriptor
local function effort_descriptor(model)
  local by_id = {}
  for _, descriptor in ipairs(option_descriptors(model)) do
    if descriptor.type == "select" then
      if descriptor.role == "reasoning" then
        return descriptor
      end
      by_id[descriptor.id] = descriptor
    end
  end
  for _, id in ipairs(EFFORT_IDS) do
    if by_id[id] then
      return by_id[id]
    end
  end
end

--- The levels a picker may offer. Some (Ultrathink) only work typed into the prompt.
---@param descriptor table
local function effort_choices(descriptor)
  return vim.tbl_filter(function(choice)
    return not vim.tbl_contains(descriptor.promptInjectedValues or {}, choice.id)
  end, descriptor.options)
end

---@param selection table
---@param id string
local function option_value(selection, id)
  for _, option in ipairs(selection.options or {}) do
    if option.id == id then
      return option.value
    end
  end
end

--- The effort a selection runs at: its own, else the model's default.
---@param selection table
---@param descriptor table
---@return string|nil choice id
local function effort_value(selection, descriptor)
  local value = option_value(selection, descriptor.id) or descriptor.currentValue
  if value then
    return value
  end
  for _, choice in ipairs(descriptor.options) do
    if choice.isDefault then
      return choice.id
    end
  end
end

--- "High", or nil for a model without effort levels and before the catalog arrives.
---@param selection table|nil
---@param env string|nil
function M.effort_label(selection, env)
  local descriptor = effort_descriptor(catalog_model(selection, env))
  if not descriptor then
    return nil
  end
  local value = effort_value(selection, descriptor)
  for _, choice in ipairs(descriptor.options) do
    if choice.id == value then
      return choice.label
    end
  end
  return value
end

--- The options of `current` that `model` also takes, so changing the model keeps effort, fast mode…
---@param current table|nil
---@param instance_id string
---@param model table a catalog entry
---@return table[]|nil
local function carried_options(current, instance_id, model)
  if not current or current.instanceId ~= instance_id then
    return nil
  end
  local kept = {}
  for _, descriptor in ipairs(option_descriptors(model)) do
    local value = option_value(current, descriptor.id)
    local valid
    if descriptor.type == "boolean" then
      valid = type(value) == "boolean"
    else
      valid = vim.iter(descriptor.options):any(function(choice)
        return choice.id == value
      end)
    end
    if valid then
      kept[#kept + 1] = { id = descriptor.id, value = value }
    end
  end
  return #kept > 0 and kept or nil
end

---@param id string|nil
function M.runtime_label(id)
  for _, mode in ipairs(M.RUNTIME_MODES) do
    if mode.id == id then
      return mode.label
    end
  end
  return id or "?"
end

--- The modes the selected provider supports (all of them when it reports none).
---@param selection table|nil
---@param env string|nil
function M.runtime_modes_for(selection, env)
  local provider = selection and M.provider(selection.instanceId, env)
  local supported = provider and provider.supportedRuntimeModes
  if not supported or #supported == 0 then
    return M.RUNTIME_MODES
  end
  return vim.tbl_filter(function(mode)
    return vim.tbl_contains(supported, mode.id)
  end, M.RUNTIME_MODES)
end

--- Picks a model, then its effort when it has levels. The model applies as soon as it is picked, so
--- leaving the effort picker keeps it; `cb` runs again with the effort.
---@param current table|nil the selection in use, marked in the list
---@param cb fun(selection: table)
---@param env string|nil
function M.pick_model(current, cb, env)
  M.load(function(providers, err)
    if err then
      return vim.notify("t3code: cannot read the model list: " .. err.message, vim.log.levels.ERROR)
    end
    local items = {}
    for _, provider in ipairs(providers or {}) do
      if provider.enabled and provider.installed and #provider.models > 0 then
        for _, model in ipairs(provider.models) do
          local selected = current and current.instanceId == provider.instanceId and current.model == model.slug
          if selected or not model.isLegacy then
            items[#items + 1] = {
              label = ("%s %s  ·  %s"):format(selected and "●" or " ", model.name, provider.displayName or provider.instanceId),
              current = selected,
              value = {
                instanceId = provider.instanceId,
                model = model.slug,
                options = carried_options(current, provider.instanceId, model),
              },
            }
          end
        end
      end
    end
    if #items == 0 then
      return vim.notify("t3code: no providers are ready on the server", vim.log.levels.WARN)
    end
    require("t3code.pickers").pick({
      title = "Model",
      items = items,
      on_select = function(selection)
        if not vim.deep_equal(selection, current) then
          cb(selection)
        end
        if effort_descriptor(catalog_model(selection, env)) then
          M.pick_effort(selection, cb, env)
        end
      end,
    })
  end, env)
end

---@param current table|nil the selection whose effort changes
---@param cb fun(selection: table) the same model with the chosen effort
---@param env string|nil
function M.pick_effort(current, cb, env)
  M.load(function(_, err)
    if err then
      return vim.notify("t3code: cannot read the model list: " .. err.message, vim.log.levels.ERROR)
    end
    local descriptor = effort_descriptor(catalog_model(current, env))
    if not current or not descriptor then
      return vim.notify(("t3code: %s has no effort levels"):format(M.model_label(current, env)), vim.log.levels.INFO)
    end
    local value = effort_value(current, descriptor)
    local items = {}
    for _, choice in ipairs(effort_choices(descriptor)) do
      local selected = choice.id == value
      items[#items + 1] = {
        label = ("%s %s%s%s"):format(
          selected and "●" or " ",
          choice.label,
          choice.isDefault and "  (default)" or "",
          choice.description and "  ·  " .. choice.description or ""
        ),
        current = selected,
        value = choice.id,
      }
    end
    require("t3code.pickers").pick({
      title = "Effort for " .. M.model_label(current, env),
      items = items,
      on_select = function(effort)
        local options = vim.tbl_filter(function(option)
          return option.id ~= descriptor.id
        end, current.options or {})
        options[#options + 1] = { id = descriptor.id, value = effort }
        cb(vim.tbl_extend("force", current, { options = options }))
      end,
    })
  end, env)
end

---@param current string|nil
---@param selection table|nil the model in use, which decides the modes offered
---@param cb fun(mode: string)
---@param env string|nil
function M.pick_runtime_mode(current, selection, cb, env)
  M.load(function()
    local items = {}
    for _, mode in ipairs(M.runtime_modes_for(selection, env)) do
      items[#items + 1] = {
        label = ("%s %s  ·  %s"):format(mode.id == current and "●" or " ", mode.label, mode.description),
        value = mode.id,
      }
    end
    require("t3code.pickers").pick({ title = "Access", items = items, on_select = cb })
  end, env)
end

---@class t3code.Settings
---@field model table|nil          { instanceId, model, options: { id, value }[]|nil }; effort is an option
---@field runtime_mode string
---@field interaction_mode "default"|"plan"

--- The summary's parts, each with the key (after the controls' prefix) that changes it.
---@param s t3code.Settings
---@param env string|nil
---@return { [1]: string, [2]: string }[]
function M.parts(s, env)
  local parts = { { M.model_label(s.model, env), "m" } }
  local effort = M.effort_label(s.model, env)
  if effort then
    parts[#parts + 1] = { effort, "E" }
  end
  parts[#parts + 1] = { M.runtime_label(s.runtime_mode), "M" }
  if s.interaction_mode == "plan" then
    parts[#parts + 1] = { "Plan", "P" }
  end
  return parts
end

--- "Opus 5.5 · High · Supervised · Plan", the composer footer of the desktop app in one line.
---@param s t3code.Settings
---@param escape boolean|nil double `%` for a statusline
---@param env string|nil
---@param prefix string|nil for a statusline: each part becomes a button pressing `prefix` and its key
function M.summary(s, escape, env, prefix)
  local out = {}
  for _, part in ipairs(M.parts(s, env)) do
    local text = (escape or prefix) and part[1]:gsub("%%", "%%%%") or part[1]
    out[#out + 1] = prefix and require("t3code.ui.mouse").button(prefix .. part[2], text) or text
  end
  return table.concat(out, " · ")
end

--- Binds the controls on `buf`: `<prefix>m` model, `<prefix>E` effort, `<prefix>M` access,
--- `<prefix>P` plan or chat.
---@param buf integer
---@param prefix string
---@param get fun(): t3code.Settings
---@param set fun(field: "model"|"runtime_mode"|"interaction_mode", value: any)
---@param env fun(): string|nil the environment whose providers are offered
function M.map_controls(buf, prefix, get, set, env)
  env = env or function() end
  local function map(lhs, fn, desc)
    vim.keymap.set("n", prefix .. lhs, fn, { buffer = buf, nowait = prefix == "", desc = "T3: " .. desc })
  end
  map("m", function()
    M.pick_model(get().model, function(selection)
      set("model", selection)
    end, env())
  end, "choose the model")
  map("E", function()
    M.pick_effort(get().model, function(selection)
      set("model", selection)
    end, env())
  end, "choose the model's effort")
  map("M", function()
    local current = get()
    M.pick_runtime_mode(current.runtime_mode, current.model, function(mode)
      set("runtime_mode", mode)
    end, env())
  end, "choose how much the agent may do unasked")
  map("P", function()
    set("interaction_mode", get().interaction_mode == "plan" and "default" or "plan")
  end, "toggle plan mode")
end

return M
