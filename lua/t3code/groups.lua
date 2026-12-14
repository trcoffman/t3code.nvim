-- Thread groups: threads with a shared goal listed together under one heading, whichever project or
-- machine they are in. The server keeps each thread's group (`{ id, name }`); a group is its members,
-- so renaming or dissolving one writes every member. It is a beta that each machine turns on in its
-- Settings → Labs; while it is off there, that machine's threads read as having no group.
local store = require("t3code.store")

local M = {}

local NAME_MAX = 80 -- UTF-16 units, as the contract counts them

---@class t3code.ThreadGroup
---@field id string
---@field name string

---@class t3code.GroupHeading a group's heading in one of the sidebar's sections
---@field id string
---@field section string
---@field members string[] ids of the threads listed under it

---@param env string|nil
function M.enabled(env)
  return store.group_envs[env or "local"] == true
end

--- The thread's group, or nil: none, or its machine has groups off.
---@param thread table
---@return t3code.ThreadGroup|nil
function M.of(thread)
  local group = thread.group
  return group and group ~= vim.NIL and M.enabled(thread._env) and group or nil
end

local function created(thread)
  return thread.createdAt or thread.updatedAt or ""
end

--- The first thread of a group lists first, and later ones join below it.
local function oldest_first(a, b)
  if created(a) ~= created(b) then
    return created(a) < created(b)
  end
  return a.id < b.id
end

--- The groups among `threads` in the order they first appear, and each one's members.
---@param threads table[]
---@return string[] ids, table<string, table[]> members
local function by_group(threads)
  local ids, members = {}, {}
  for _, thread in ipairs(threads) do
    local group = M.of(thread)
    if group then
      if not members[group.id] then
        ids[#ids + 1], members[group.id] = group.id, {}
      end
      table.insert(members[group.id], thread)
    end
  end
  return ids, members
end

--- Puts each group's members together: at the place of the first one, or with `groups_first` above
--- every ungrouped thread.
---@param threads table[]
---@param groups_first boolean|nil
---@return table[]
local function adjacent(threads, groups_first)
  local ids, members = by_group(threads)
  if #ids == 0 then
    return threads
  end
  local out = {}
  if groups_first then
    for _, id in ipairs(ids) do
      vim.list_extend(out, members[id])
    end
  end
  for _, thread in ipairs(threads) do
    local group = M.of(thread)
    if not group then
      out[#out + 1] = thread
    elseif not groups_first and members[group.id] then
      vim.list_extend(out, members[group.id])
      members[group.id] = nil
    end
  end
  return out
end

--- Arranges the sidebar's sorted sections around groups. A pinned member brings its group's other
--- open threads into Pinned; snoozed and settled ones stay where they are. In the main list groups
--- come first and hold their place, newest group on top, while their threads run.
---@param sections table<string, table[]>
---@param threads table[] every thread in them
function M.arrange(sections, threads)
  local ids, all = by_group(threads)
  if #ids == 0 then
    return
  end
  local _, pinned = by_group(sections.pinned)
  local active, joined = {}, {}
  for _, thread in ipairs(sections.active) do
    local group = M.of(thread)
    table.insert(group and pinned[group.id] and joined or active, thread)
  end
  table.sort(joined, oldest_first)
  sections.pinned = adjacent(vim.list_extend(sections.pinned, joined))

  local active_ids, active_members = by_group(active)
  local first = {} -- counts members in other sections, so one that settles does not move the group
  for _, id in ipairs(active_ids) do
    table.sort(all[id], oldest_first)
    table.sort(active_members[id], oldest_first)
    first[id] = created(all[id][1])
  end
  table.sort(active_ids, function(a, b)
    if first[a] ~= first[b] then
      return first[a] > first[b]
    end
    return a < b
  end)
  sections.active = {}
  for _, id in ipairs(active_ids) do
    vim.list_extend(sections.active, active_members[id])
  end
  for _, thread in ipairs(active) do
    if not M.of(thread) then
      table.insert(sections.active, thread)
    end
  end

  sections.snoozed = adjacent(sections.snoozed, true)
  sections.settled = adjacent(sections.settled)
end

--- What a folded heading says about the threads it hides: the most urgent of their states.
---@param threads table[]
---@return string|nil text, string|nil hl
function M.urgent(threads)
  local is_working = require("t3code.ui.sidebar").is_working
  local failed, working = false, false
  for _, thread in ipairs(threads) do
    if thread.pendingRuntimeRequest ~= nil then
      return "needs you", "DiagnosticWarn"
    end
    failed = failed or thread.status == "failed"
    working = working or is_working(thread)
  end
  if failed then
    return "failed", "DiagnosticError"
  elseif working then
    return "working", "DiagnosticInfo"
  end
end

--- Every unarchived thread in the group, also those a sidebar filter hides, the first one first.
---@param group_id string
---@return table[]
function M.members(group_id)
  local out = {}
  for _, thread in pairs(store.threads) do
    local group = M.of(thread)
    if group and group.id == group_id and not thread.archived then
      out[#out + 1] = thread
    end
  end
  table.sort(out, oldest_first)
  return out
end

--- The groups a thread can join, by name. One whose threads have all settled is left out, as in the
--- desktop app: reopen it to add to it again.
---@return t3code.ThreadGroup[]
function M.listed()
  local ids, members = by_group(store.list())
  local out = {}
  for _, id in ipairs(ids) do
    if vim.iter(members[id]):any(function(thread) return thread.settledOverride ~= "settled" end) then
      out[#out + 1] = M.of(members[id][1])
    end
  end
  table.sort(out, function(a, b)
    local x, y = vim.fn.tolower(a.name), vim.fn.tolower(b.name)
    if x ~= y then
      return x < y
    end
    return a.id < b.id
  end)
  return out
end

--- A typed name the server accepts, or nil when nothing is left of it.
---@param raw string
---@return string|nil
function M.clean_name(raw)
  local name = vim.trim((raw:gsub("%c", " ")))
  while vim.fn.strutf16len(name) > NAME_MAX do
    name = vim.trim(vim.fn.strcharpart(name, 0, vim.fn.strchars(name) - 1))
  end
  return name ~= "" and name or nil
end

--- Moves threads into a group, or with nil out of theirs. A thread that changed group since this
--- side last heard keeps its newer one: the server refuses the change.
---@param threads table[]
---@param group t3code.ThreadGroup|nil
local function set(threads, group)
  for _, thread in ipairs(threads) do
    local current = M.of(thread)
    if not vim.deep_equal(current, group) then
      require("t3code").dispatch({
        type = "thread.group.set",
        threadId = thread.id,
        -- vim.NIL encodes as JSON null, which is no group.
        group = group or vim.NIL,
        expectedGroup = current or vim.NIL,
      })
    end
  end
end

---@param prompt string
---@param default string|nil
---@param cb fun(name: string)
local function ask_name(prompt, default, cb)
  vim.ui.input({ prompt = prompt, default = default }, function(input)
    if not input then
      return -- cancelled
    end
    local name = M.clean_name(input)
    if not name then
      return vim.notify("t3code: a group's name cannot be empty", vim.log.levels.WARN)
    end
    cb(name)
  end)
end

--- The thread, if it can be in a group; else says why not.
---@param thread_id string
---@return table|nil
local function groupable(thread_id)
  local thread = store.threads[thread_id]
  local why
  if not thread then
    why = "no such thread"
  elseif not M.enabled(thread._env) then
    why = ("thread groups are off on %s; turn them on in its Settings → Labs"):format(require("t3code.envs").label(thread._env))
  elseif thread.archived then
    why = "unarchive the thread to change its group"
  elseif not store.is_listed(thread) then
    why = "subagents and side chats do not join groups"
  end
  if why then
    vim.notify("t3code: " .. why, vim.log.levels.WARN)
    return nil
  end
  return thread
end

--- Puts a thread in the group called `name`: a listed one, else a new one.
---@param thread_id string
---@param name string
function M.join(thread_id, name)
  local thread = groupable(thread_id)
  local clean = thread and M.clean_name(name)
  if not clean then
    return
  end
  local wanted = vim.fn.tolower(clean)
  local group = vim.iter(M.listed()):find(function(listed)
    return vim.fn.tolower(listed.name) == wanted
  end)
  set({ thread }, group or { id = require("t3code.util").uuid(), name = clean })
end

--- Takes a thread out of its group.
---@param thread_id string
function M.leave(thread_id)
  local thread = groupable(thread_id)
  if not thread then
    return
  end
  if not M.of(thread) then
    return vim.notify("t3code: this thread is not in a group", vim.log.levels.INFO)
  end
  set({ thread }, nil)
end

local NEW, LEAVE = {}, {}

--- Asks which group a thread goes in: a listed one, a new one, or none.
---@param thread_id string
function M.choose(thread_id)
  local thread = groupable(thread_id)
  if not thread then
    return
  end
  local current = M.of(thread)
  local function new()
    ask_name("New group: ", nil, function(name)
      M.join(thread_id, name)
    end)
  end
  local items = {}
  for _, group in ipairs(M.listed()) do
    if not (current and current.id == group.id) then
      items[#items + 1] = { label = ("%s  (%d)"):format(group.name, #M.members(group.id)), value = group }
    end
  end
  if #items == 0 and not current then
    return new()
  end
  items[#items + 1] = { label = "New group…", value = NEW }
  if current then
    items[#items + 1] = { label = ("Remove from %s"):format(current.name), value = LEAVE }
  end
  require("t3code.pickers").pick({
    title = current and "Move to group" or "Add to group",
    items = items,
    on_select = function(choice)
      if choice == NEW then
        return new()
      end
      -- The stream may have replaced the record while the picker was open.
      set({ store.threads[thread_id] or thread }, choice ~= LEAVE and choice or nil)
    end,
  })
end

--- The group as its members now have it: renamed, say, since `group` was read.
---@param group t3code.ThreadGroup
---@return t3code.ThreadGroup
function M.current(group)
  local first = M.members(group.id)[1]
  return first and M.of(first) or group
end

--- Picks the project for a new thread in the group: one of those its threads are in. A single one is
--- taken without asking.
---@param group t3code.ThreadGroup
---@param cb fun(project: table)
function M.pick_project(group, cb)
  local items, seen = {}, {}
  for _, thread in ipairs(M.members(group.id)) do
    local project = store.projects[thread.projectId]
    if project and not project.archivedAt and not seen[project.id] then
      seen[project.id] = true
      local tag = store.is_local(project) and "" or "  @" .. require("t3code.envs").label(project._env)
      items[#items + 1] = { label = ("%s%s  %s"):format(project.title, tag, project.workspaceRoot or ""), value = project }
    end
  end
  if #items == 0 then
    return vim.notify("t3code: none of this group's projects can start a thread", vim.log.levels.WARN)
  elseif #items == 1 then
    return cb(items[1].value)
  end
  require("t3code.pickers").pick({ title = "New thread in " .. group.name, items = items, on_select = cb })
end

--- Renames the group, asking for the name.
---@param group_id string
function M.rename(group_id)
  local members = M.members(group_id)
  if not members[1] then
    return
  end
  ask_name("Group name: ", M.of(members[1]).name, function(name)
    set(M.members(group_id), { id = group_id, name = name })
  end)
end

--- Takes every thread out of the group, which ends it. Asks first: nothing puts them back.
---@param group_id string
function M.dissolve(group_id)
  local members = M.members(group_id)
  if not members[1] then
    return
  end
  local question = ("Ungroup the %d thread%s in %s? The threads stay."):format(#members, #members == 1 and "" or "s", M.of(members[1]).name)
  if vim.fn.confirm(question, "&Yes\n&No", 2) == 1 then
    set(M.members(group_id), nil)
  end
end

--- The threads a heading lists, as they are now.
---@param heading t3code.GroupHeading
---@return table[]
local function under(heading)
  local out = {}
  for _, id in ipairs(heading.members) do
    local thread = store.threads[id]
    local group = thread and M.of(thread)
    if group and group.id == heading.id then
      out[#out + 1] = thread
    end
  end
  return out
end

---@param threads table[]
---@param command table the command, without its thread
local function each(threads, command)
  for _, thread in ipairs(threads) do
    require("t3code").dispatch(vim.tbl_extend("force", command, { threadId = thread.id }))
  end
end

--- Settles the threads under a heading, or under one in Settled reopens them.
---@param heading t3code.GroupHeading
function M.settle(heading)
  if heading.section == "settled" then
    each(under(heading), { type = "thread.unsettle", reason = "user" })
  else
    each(under(heading), { type = "thread.settle" })
  end
end

--- Pins the threads under a heading. In Pinned, unpins every pinned thread of the group instead, a
--- snoozed or filtered one too, since any of them would bring the group back.
---@param heading t3code.GroupHeading
function M.pin(heading)
  if heading.section == "pinned" then
    each(vim.tbl_filter(function(thread) return thread.pinnedAt ~= nil end, M.members(heading.id)), { type = "thread.unpin" })
  elseif heading.section == "active" then
    -- Each pin goes to the top of Pinned, so the last thread goes first.
    each(vim.iter(under(heading)):rev():totable(), { type = "thread.pin" })
  else
    vim.notify("t3code: wake or reopen the group to pin it", vim.log.levels.INFO)
  end
end

--- Snoozes the threads under a heading until a time it asks for, or under one in Snoozed wakes them.
---@param heading t3code.GroupHeading
function M.snooze(heading)
  local threads = under(heading)
  if heading.section == "snoozed" then
    return each(threads, { type = "thread.unsnooze", reason = "user" })
  end
  if vim.iter(threads):any(function(thread) return thread.pendingRuntimeRequest ~= nil end) then
    return vim.notify("t3code: a thread in this group is waiting on you; answer it first", vim.log.levels.INFO)
  end
  require("t3code.organize").pick_wake(function(until_)
    each(under(heading), { type = "thread.snooze", snoozedUntil = until_ })
  end)
end

--- What can be done with a group from its heading, for the right-click menu and the picker.
---@param heading t3code.GroupHeading
---@return { [1]: string, [2]: fun() }[]
function M.actions(heading)
  local section = heading.section
  local items = {
    { "New thread in group…", function() M.new_thread(heading.id) end },
    { "Rename group…", function() M.rename(heading.id) end },
  }
  if section == "pinned" or section == "active" then
    items[#items + 1] = { section == "pinned" and "Unpin group" or "Pin group", function() M.pin(heading) end }
  end
  items[#items + 1] = { section == "snoozed" and "Wake group" or "Snooze group…", function() M.snooze(heading) end }
  items[#items + 1] = { section == "settled" and "Reopen group" or "Settle group", function() M.settle(heading) end }
  items[#items + 1] = { "Ungroup threads…", function() M.dissolve(heading.id) end }
  return items
end

--- Offers the group's actions in a picker.
---@param heading t3code.GroupHeading
function M.menu(heading)
  local first = M.members(heading.id)[1]
  if not first then
    return
  end
  require("t3code.pickers").pick({
    title = "Group · " .. M.of(first).name,
    items = vim.tbl_map(function(item) return { label = item[1], value = item[2] } end, M.actions(heading)),
    on_select = function(run)
      run()
    end,
  })
end

--- Starts a thread in the group, in one of its projects.
---@param group_id string
function M.new_thread(group_id)
  local first = M.members(group_id)[1]
  if first then
    require("t3code").new_thread(nil, M.of(first))
  end
end

return M
