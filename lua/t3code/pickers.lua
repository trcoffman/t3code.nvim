-- One small interface over the pickers people use. `pick` shows a fixed list; `live` asks the
-- server on every keystroke, since thread search runs there (SQLite over every message).
local store = require("t3code.store")
local util = require("t3code.util")

local M = {}

local MIN_QUERY = 2 -- the server rejects shorter searches

---@class t3code.PickItem
---@field label string  what the picker shows and matches
---@field value any     passed to on_select
---@field preview string|nil  markdown for the preview pane
---@field current boolean|nil  where the cursor starts, in a fixed list (snacks and fzf-lua)

---@class t3code.PickOpts
---@field title string
---@field on_select fun(value: any)

local STATUS_ICON = {
  idle = "○",
  queued = "◌",
  preparing = "◌",
  starting = "◌",
  running = "●",
  waiting = "?",
  completed = "✓",
  failed = "✗",
  interrupted = "■",
  cancelled = "■",
}
M.STATUS_ICON = STATUS_ICON

local function backend()
  local want = require("t3code").config.picker
  if want ~= "auto" then
    return want
  end
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.picker then
    return "snacks"
  end
  if pcall(require, "fzf-lua") then
    return "fzf-lua"
  end
  return "select"
end

--- fzf lines carry the index so a selection maps back to its item.
local function fzf_line(index, label)
  local clean = label:gsub("[\t\n]", " ")
  return ("%d\t%s"):format(index, clean)
end

local function snacks_item(index, item)
  return {
    idx = index,
    text = item.label,
    value = item.value,
    preview = item.preview and { text = item.preview, ft = "markdown" } or nil,
  }
end

--- Lists without previews (project, workspace) get snacks' compact select layout; with previews, its default.
local function snacks_layout(items)
  for _, item in ipairs(items) do
    if item.preview then
      return { preview = "preview" }
    end
  end
  return { layout = { preset = "select" } }
end

local function snacks_confirm(on_select)
  return function(picker, item)
    picker:close()
    if item then
      vim.schedule(function()
        on_select(item.value)
      end)
    end
  end
end

local function snacks_format(item)
  return { { item.text } }
end

local function fzf_actions(lookup, on_select)
  return {
    ["default"] = function(selected)
      local index = tonumber((selected[1] or ""):match("^(%d+)"))
      local item = index and lookup()[index]
      if item then
        on_select(item.value)
      end
    end,
  }
end

---@class t3code.PickToggle
---@field name string  snacks option name; snacks derives the `toggle_<name>` action and title badge from it
---@field key string   a letter: alt+key flips it, and the letter is the snacks title badge
---@field label string what the vim.ui.select fallback offers to show or hide
---@field on boolean|nil  the starting state

---@alias t3code.PickState table<string, boolean> toggle name -> on

local SHOW_TOGGLE = {} -- vim.ui.select values for the "show / hide" entries are { [SHOW_TOGGLE] = name }

--- A list, or a function of the toggles' state that returns one. The function may instead return
--- nil and hand the list to `done` later, when it has to ask a server first.
---@alias t3code.PickItems t3code.PickItem[]|fun(state: t3code.PickState, done: fun(items: t3code.PickItem[])): t3code.PickItem[]|nil

---@param opts t3code.PickOpts & { items: t3code.PickItems, toggles: t3code.PickToggle[]|nil }
function M.pick(opts)
  local which = backend()
  -- Pickers hand focus back wherever they like; a choice about this window's thread acts from it.
  local origin = vim.api.nvim_get_current_win()
  local select = opts.on_select
  local toggles = opts.toggles or {}
  local state = {} ---@type t3code.PickState
  for _, toggle in ipairs(toggles) do
    state[toggle.name] = toggle.on or false
  end
  --- Calls `cb` with the list for state `s`, at once when it is at hand.
  local function resolve(s, cb)
    if type(opts.items) ~= "function" then
      return cb(opts.items)
    end
    local later
    local now = opts.items(s, function(list)
      later = list
      vim.schedule(function()
        cb(list)
      end)
    end)
    if now and not later then
      cb(now)
    end
  end
  opts = vim.tbl_extend("force", opts, {
    on_select = function(value)
      if vim.api.nvim_win_is_valid(origin) then
        vim.api.nvim_set_current_win(origin)
      end
      select(value)
    end,
  })
  --- Reopens with one toggle flipped, for backends that cannot refresh a list in place.
  local function reopen(name)
    local flipped = {}
    for i, toggle in ipairs(toggles) do
      flipped[i] = vim.tbl_extend("force", toggle, { on = (toggle.name == name) ~= state[toggle.name] })
    end
    M.pick(vim.tbl_extend("force", opts, { on_select = select, toggles = flipped }))
  end
  if which == "snacks" then
    local spec = {
      title = opts.title,
      format = snacks_format,
      confirm = snacks_confirm(opts.on_select),
    }
    if type(opts.items) == "function" then
      spec.toggles = {}
      spec.win = { input = { keys = {} }, list = { keys = {} } }
      for _, toggle in ipairs(toggles) do
        local key, action = ("<a-%s>"):format(toggle.key), "toggle_" .. toggle.name
        spec[toggle.name] = state[toggle.name]
        spec.toggles[toggle.name] = toggle.key
        spec.win.input.keys[key] = { action, mode = { "i", "n" } }
        spec.win.list.keys[key] = action
      end
      spec.finder = function(picker_opts, ctx)
        local s = {}
        for _, toggle in ipairs(toggles) do
          s[toggle.name] = picker_opts[toggle.name] or false
        end
        return function(emit)
          -- Snacks runs this in a fast event, where building the list (or asking a server for
          -- it) cannot call Vimscript; it is built on the main loop while this waits.
          local list
          vim.schedule(function()
            local ok, now = pcall(opts.items, s, function(found)
              list = found
              ctx.async:resume()
            end)
            if not ok then
              list = {}
              vim.notify("t3code: " .. tostring(now), vim.log.levels.ERROR)
            elseif now then
              list = now
            else
              return -- `done` resumes
            end
            ctx.async:resume()
          end)
          ctx.async:suspend()
          for i, item in ipairs(list or {}) do
            emit(snacks_item(i, item))
          end
        end
      end
      -- The list is not known yet; computed lists are threads, which all carry previews.
      return require("snacks").picker.pick(vim.tbl_extend("force", spec, { preview = "preview" }))
    end
    spec.items = {}
    for i, item in ipairs(opts.items) do
      spec.items[i] = snacks_item(i, item)
      if item.current then
        spec.on_show = function(picker)
          picker.list:set_target(i)
        end
      end
    end
    return require("snacks").picker.pick(vim.tbl_extend("force", spec, snacks_layout(opts.items)))
  end
  resolve(state, function(items)
    if which == "fzf-lua" then
      local lines, keymap = {}, nil
      for i, item in ipairs(items) do
        lines[i] = fzf_line(i, item.label)
        if item.current then
          keymap = { fzf = { load = ("pos(%d)"):format(i) } }
        end
      end
      local actions = fzf_actions(function()
        return items
      end, opts.on_select)
      local fzf_opts = { ["--delimiter"] = "\t", ["--with-nth"] = "2.." }
      local hints = {}
      for _, toggle in ipairs(toggles) do
        actions["alt-" .. toggle.key] = function()
          reopen(toggle.name)
        end
        hints[#hints + 1] = ("alt-%s: %s %s"):format(toggle.key, state[toggle.name] and "hide" or "show", toggle.label)
      end
      if #hints > 0 then
        fzf_opts["--header"] = table.concat(hints, "  ")
      end
      return require("fzf-lua").fzf_exec(lines, {
        prompt = opts.title .. "> ",
        fzf_opts = fzf_opts,
        keymap = keymap,
        actions = actions,
      })
    end
    if #toggles > 0 then
      items = vim.list_extend({}, items)
      for _, toggle in ipairs(toggles) do
        items[#items + 1] = {
          label = ("%s %s…"):format(state[toggle.name] and "Hide" or "Show", toggle.label),
          value = { [SHOW_TOGGLE] = toggle.name },
        }
      end
    end
    vim.ui.select(items, {
      prompt = opts.title,
      format_item = function(item)
        return item.label
      end,
    }, function(item)
      local flip = item and type(item.value) == "table" and item.value[SHOW_TOGGLE]
      if flip then
        reopen(flip)
      elseif item then
        opts.on_select(item.value)
      end
    end)
  end)
end

---@param opts t3code.PickOpts & { fetch: fun(query: string, cb: fun(items: t3code.PickItem[])), query: string|nil }
function M.live(opts)
  local which = backend()
  if which == "snacks" then
    return require("snacks").picker.pick({
      title = opts.title,
      live = true,
      search = opts.query,
      format = snacks_format,
      preview = "preview",
      finder = function(_, ctx)
        local query = vim.trim(ctx.filter.search or "")
        return function(emit)
          if #query < MIN_QUERY then
            return
          end
          local found
          opts.fetch(query, function(items)
            found = items
            ctx.async:resume()
          end)
          ctx.async:suspend()
          for i, item in ipairs(found or {}) do
            emit(snacks_item(i, item))
          end
        end
      end,
      confirm = snacks_confirm(opts.on_select),
    })
  elseif which == "fzf-lua" then
    local shown = {}
    return require("fzf-lua").fzf_live(function(args)
      local query = vim.trim(type(args) == "table" and args[1] or args or "")
      return function(fzf_cb)
        if #query < MIN_QUERY then
          return fzf_cb()
        end
        opts.fetch(query, function(items)
          shown = items
          for i, item in ipairs(items) do
            fzf_cb(fzf_line(i, item.label))
          end
          fzf_cb()
        end)
      end
    end, {
      prompt = opts.title .. "> ",
      query = opts.query,
      fzf_opts = { ["--delimiter"] = "\t", ["--with-nth"] = "2.." },
      actions = fzf_actions(function()
        return shown
      end, opts.on_select),
    })
  end
  vim.ui.input({ prompt = opts.title .. ": ", default = opts.query }, function(query)
    query = vim.trim(query or "")
    if #query < MIN_QUERY then
      return
    end
    opts.fetch(query, function(items)
      if #items == 0 then
        return vim.notify("t3code: no matches", vim.log.levels.INFO)
      end
      M.pick({ title = opts.title, items = items, on_select = opts.on_select })
    end)
  end)
end

--- " @name" when the record lives on another environment than this machine.
---@param record table a project or thread shell
local function env_tag(record)
  return store.is_local(record) and "" or ("  @" .. require("t3code.envs").label(record._env))
end

---@param thread table a thread shell
local function thread_label(thread)
  local project = store.projects[thread.projectId]
  return ("%s %-12s %s%s%s%s  %s"):format(
    STATUS_ICON[thread.status] or "·",
    project and project.title:sub(1, 12) or "?",
    thread.title,
    thread.branch and ("  [" .. thread.branch .. "]") or "",
    thread.archived and "  (archived)" or "",
    env_tag(thread),
    util.ago(thread.updatedAt)
  )
end

local function thread_preview(thread)
  local lines = { "# " .. thread.title, "" }
  local project = store.projects[thread.projectId]
  lines[#lines + 1] = ("- **Status:** %s"):format(thread.status)
  if project then
    lines[#lines + 1] = ("- **Project:** %s (`%s`)"):format(project.title, project.workspaceRoot)
  end
  if not store.is_local(thread) then
    lines[#lines + 1] = ("- **Environment:** %s"):format(require("t3code.envs").label(thread._env))
  end
  if thread.branch then
    lines[#lines + 1] = ("- **Branch:** `%s`"):format(thread.branch)
  end
  local last = thread.latestVisibleMessage
  if last then
    vim.list_extend(lines, { "", ("**%s:**"):format(last.role), "" })
    vim.list_extend(lines, util.lines(last.text))
  end
  return table.concat(lines, "\n")
end

local function open(thread_id)
  require("t3code.ui.thread").open(thread_id)
end

--- Runs `fn` once the first shell snapshot has arrived, rather than showing an empty list.
function M.when_ready(fn)
  local t3 = require("t3code")
  local client, err = t3.connect()
  if not client then
    return vim.notify("t3code: " .. err, vim.log.levels.ERROR)
  end
  if t3.ready() then
    return fn()
  end
  local waited = 0
  local timer = assert(vim.uv.new_timer())
  timer:start(
    0,
    100,
    vim.schedule_wrap(function()
      waited = waited + 100
      if t3.ready() or waited > 8000 then
        timer:stop()
        timer:close()
        if store.synced then
          fn()
        else
          vim.notify("t3code: no data from the server yet (" .. client.status .. ")", vim.log.levels.WARN)
        end
      end
    end)
  )
end

---@param thread table
local function thread_item(thread)
  return { label = thread_label(thread), value = thread.id, preview = thread_preview(thread) }
end

---@param opts { archived: boolean? }?
function M.threads(opts)
  opts = opts or {}
  M.when_ready(function()
    if opts.archived then
      -- The archive is where you go looking for old threads, so it lists all of them, settled too.
      return store.load_archived(function()
        local items = vim.tbl_map(thread_item, store.list({ archived = true }))
        if #items == 0 then
          return vim.notify("t3code: no archived threads", vim.log.levels.INFO)
        end
        M.pick({ title = "T3 archived threads", items = items, on_select = open })
      end)
    end
    local archive_loaded = false
    -- Settled and archived threads stay out unless asked for, as the sidebar keeps them out of the
    -- way. An archived thread shows with the archive whether or not it was settled first.
    ---@param state t3code.PickState
    local function build(state)
      local threads = {}
      for _, thread in ipairs(store.list()) do
        if state.settled or thread.settledOverride ~= "settled" then
          threads[#threads + 1] = thread
        end
      end
      if state.archived then
        vim.list_extend(threads, store.list({ archived = true }))
        table.sort(threads, function(a, b)
          return (a.updatedAt or "") > (b.updatedAt or "")
        end)
      end
      return vim.tbl_map(thread_item, threads)
    end
    M.pick({
      title = "T3 threads",
      items = function(state, done)
        if not state.archived or archive_loaded then
          return build(state)
        end
        -- Read once per picker: turning the archive off and on again reuses what arrived.
        store.load_archived(function()
          archive_loaded = true
          done(build(state))
        end)
      end,
      toggles = {
        { name = "settled", key = "s", label = "settled threads" },
        { name = "archived", key = "a", label = "archived threads" },
      },
      on_select = open,
    })
  end)
end

---@param query string|nil
function M.search(query)
  M.when_ready(function()
    M.live({
      title = "T3 search",
      query = query,
      on_select = open,
      fetch = function(text, cb)
        -- Every environment searches its own threads; the answers are listed together.
        local environments = require("t3code.envs").list()
        local items, pending = {}, #environments
        for _, env in ipairs(environments) do
          require("t3code").request("orchestration.searchThreads", { query = text, limit = 30 }, function(err, result)
            if err then
              vim.notify(("t3code: search on %s failed: %s"):format(env.label, err.message), vim.log.levels.ERROR)
            end
            for _, match in ipairs(result and result.matches or {}) do
              local thread = store.threads[match.threadId]
              local title = thread and thread.title or match.threadId
              local snippet = (match.snippet or ""):gsub("%s+", " ")
              items[#items + 1] = {
                label = ("%s%s  %s: %s"):format(env.is_local and "" or env.label .. "/", title, match.source == "user" and "you" or "agent", snippet),
                value = match.threadId,
                preview = ("# %s\n\n_%s message_\n\n%s"):format(title, match.source, match.snippet or ""),
              }
            end
            pending = pending - 1
            if pending == 0 then
              cb(items)
            end
          end, env.id)
        end
      end,
    })
  end)
end

--- Projects, for choosing where a new thread goes. `suggested` is listed first, so <CR> takes it.
---@param on_select fun(project: table)
---@param suggested table|nil
function M.projects(on_select, suggested)
  M.when_ready(function()
    local items, first = {}, nil
    for _, project in pairs(store.projects) do
      if not project.archivedAt then
        local item = { label = ("%s%s  %s"):format(project.title, env_tag(project), project.workspaceRoot), value = project }
        if suggested and project.id == suggested.id and project._env == suggested._env then
          first = item
        else
          items[#items + 1] = item
        end
      end
    end
    table.sort(items, function(a, b)
      return a.label < b.label
    end)
    if first then
      table.insert(items, 1, first)
    end
    M.pick({ title = "T3 project", items = items, on_select = on_select })
  end)
end

return M
