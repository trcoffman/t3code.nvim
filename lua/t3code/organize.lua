-- Renaming a thread, and moving it between the sidebar's sections: settle, snooze, pin. Each move
-- toggles, so the same key undoes it. Archiving is left to the desktop app (one stray key hid a
-- thread here); this side only brings a thread back.
local store = require("t3code.store")

local M = {}

---@param thread_id string
local function thread_of(thread_id)
  local thread = store.threads[thread_id]
  if not thread then
    vim.notify("t3code: no such thread", vim.log.levels.WARN)
  end
  return thread
end

---@param thread_id string
function M.settle(thread_id)
  local thread = thread_of(thread_id)
  if not thread then
    return
  end
  local t3 = require("t3code")
  if thread.settledOverride == "settled" then
    t3.dispatch({ type = "thread.unsettle", threadId = thread_id, reason = "user" })
  else
    t3.dispatch({ type = "thread.settle", threadId = thread_id })
  end
end

---@param thread_id string
function M.pin(thread_id)
  local thread = thread_of(thread_id)
  if not thread then
    return
  end
  require("t3code").dispatch({ type = thread.pinnedAt ~= nil and "thread.unpin" or "thread.pin", threadId = thread_id })
end

---@param thread_id string
function M.unarchive(thread_id)
  local thread = thread_of(thread_id)
  if thread and thread.archived then
    require("t3code").dispatch({ type = "thread.unarchive", threadId = thread_id })
  end
end

--- Renames a thread to `title`, or asks for the new title, starting from the current one.
---@param thread_id string
---@param title string|nil
function M.rename(thread_id, title)
  local thread = thread_of(thread_id)
  if not thread then
    return
  end
  local current = vim.trim((thread.title or ""):gsub("%s+", " "))
  local function rename(input)
    if not input then
      return -- cancelled
    end
    local new = vim.trim(input)
    if new == "" then
      return vim.notify("t3code: a thread's title cannot be empty", vim.log.levels.WARN)
    end
    if new == current then
      return
    end
    -- The shell stream brings a live thread's new title. An archived thread's change arrives there
    -- as `thread.removed`, before or after this answer: keep the record and title it here.
    thread = store.threads[thread_id] or thread -- the stream may have replaced it meanwhile
    thread._keep = thread.archived
    require("t3code").dispatch({ type = "thread.metadata.update", threadId = thread_id, title = new }, function(err)
      if err then
        thread._keep = nil
      elseif thread.archived and store.threads[thread_id] == thread then
        thread.title = new
        store.apply({ kind = "thread.updated", thread = thread, location = "archive" }, thread._env)
      end
    end)
  end
  if title then
    return rename(title)
  end
  vim.ui.input({ prompt = "Thread title: ", default = current }, rename)
end

local function utc(epoch)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", epoch)
end

--- The wake times offered, as epoch seconds, from `now`.
---@param now integer
---@return { label: string, at: integer }[]
function M.snooze_options(now)
  local t = os.date("*t", now)
  local function local_time(days_ahead, hour)
    return os.time({ year = t.year, month = t.month, day = t.day + days_ahead, hour = hour, min = 0, sec = 0 })
  end
  local options = {
    { label = "1 hour", at = now + 3600 },
    { label = "4 hours", at = now + 4 * 3600 },
  }
  if t.hour < 17 then
    options[#options + 1] = { label = "This evening (5pm)", at = local_time(0, 17) }
  end
  options[#options + 1] = { label = "Tomorrow morning (9am)", at = local_time(1, 9) }
  -- wday: Sunday is 1, so Monday is 2.
  local to_monday = (9 - t.wday) % 7
  options[#options + 1] = { label = "Next week (Monday 9am)", at = local_time(to_monday == 0 and 7 or to_monday, 9) }
  return options
end

--- Asks until when to snooze.
---@param cb fun(snoozed_until: string)
function M.pick_wake(cb)
  local items = {}
  for _, option in ipairs(M.snooze_options(os.time())) do
    items[#items + 1] = { label = ("%s  ·  %s"):format(option.label, os.date("%a %H:%M", option.at)), value = option.at }
  end
  require("t3code.pickers").pick({
    title = "Snooze until",
    items = items,
    on_select = function(at)
      cb(utc(at))
    end,
  })
end

--- Wakes a snoozed thread, or asks until when to snooze it.
---@param thread_id string
function M.snooze(thread_id)
  local thread = thread_of(thread_id)
  if not thread then
    return
  end
  local t3 = require("t3code")
  if require("t3code.ui.sidebar").section_of(thread, os.time()) == "snoozed" then
    return t3.dispatch({ type = "thread.unsnooze", threadId = thread_id, reason = "user" })
  end
  M.pick_wake(function(snoozed_until)
    t3.dispatch({ type = "thread.snooze", threadId = thread_id, snoozedUntil = snoozed_until })
  end)
end

--- Binds `gs` settle, `gz` snooze, `gk` keep (pin), `gR` rename, `gG` group on a buffer.
---@param buf integer
---@param thread_at fun(): string|nil the thread the keys act on
---@param heading_at (fun(): t3code.GroupHeading|nil)|nil the group they act on instead, when there is one
function M.map(buf, thread_at, heading_at)
  local groups = require("t3code.groups")
  local function map(lhs, fn, on_group, desc)
    vim.keymap.set("n", lhs, function()
      local heading = heading_at and heading_at()
      if heading then
        return on_group(heading)
      end
      local id = thread_at()
      if id then
        fn(id)
      end
    end, { buffer = buf, nowait = true, desc = "T3: " .. desc })
  end
  map("gs", M.settle, groups.settle, "settle or unsettle the thread or group")
  map("gz", M.snooze, groups.snooze, "snooze the thread or group, or wake it")
  map("gk", M.pin, groups.pin, "pin or unpin the thread or group")
  map("gR", M.rename, function(heading) groups.rename(heading.id) end, "rename the thread or group")
  map("gG", groups.choose, groups.menu, "put the thread in a group, or act on the group")
end

return M
