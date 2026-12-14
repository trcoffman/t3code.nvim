-- Live check of thread groups against a dev server with at least one project registered:
--   T3_TEST_ORIGIN=http://127.0.0.1:PORT T3_TEST_TOKEN=... nvim --headless -u NONE -l tests/live_groups.lua
-- It turns the server's thread groups setting off and on, and creates threads without running them.
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h"))
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h") .. "/plugin/t3code.lua")
local t3 = require("t3code")
local store = require("t3code.store")
local groups = require("t3code.groups")
local util = require("t3code.util")
t3.setup({ origin = vim.env.T3_TEST_ORIGIN, token = vim.env.T3_TEST_TOKEN })

local failed = false
local function check(ok, msg)
  print((ok and "ok   " or "FAIL ") .. msg)
  failed = failed or not ok
end
local function wait(fn)
  return vim.wait(10000, fn, 50)
end
local function name_of(id)
  local group = store.threads[id] and groups.of(store.threads[id])
  return group and group.name
end
local function setting(on)
  t3.request("server.updateSettings", { patch = { threadGroupsEnabled = on } }, function(err)
    if err then check(false, "server.updateSettings: " .. err.message) end
  end)
  return wait(function() return groups.enabled() == on end)
end

assert(t3.client())
assert(wait(function() return store.synced and next(store.projects) ~= nil end), "no project in the shell stream")
check(setting(true), "turning the setting on reaches the plugin")

local project = store.projects[next(store.projects)]
local ids = {}
for i = 1, 3 do
  ids[i] = util.uuid()
  t3.dispatch({
    type = "thread.create", threadId = ids[i], projectId = project.id, title = "Group test " .. i,
    createdBy = "user", creationSource = "web", modelSelection = { instanceId = "codex", model = "none" },
    runtimeMode = "approval-required", interactionMode = "default", branch = vim.NIL, worktreePath = vim.NIL,
  })
  assert(wait(function() return store.threads[ids[i]] ~= nil end), "thread.create")
end

groups.join(ids[1], "Ship it")
check(wait(function() return name_of(ids[1]) == "Ship it" end), "a thread joins a new group")
groups.join(ids[2], "ship IT")
check(wait(function() return name_of(ids[2]) == "Ship it" end) and #groups.members(groups.of(store.threads[ids[1]]).id) == 2, "another joins it by name")

vim.cmd("T3Sidebar")
local function sidebar()
  vim.wait(200)
  return table.concat(vim.api.nvim_buf_get_lines(require("t3code.ui.sidebar").buffer(), 0, -1, false), "\n")
end
local text = sidebar()
check(text:find("▾ Ship it  2\n    %S+ Group test 1\n[^\n]*\n    %S+ Group test 2\n") ~= nil, "the sidebar lists them under a heading\n" .. text)

vim.ui.input = function(_, cb) cb("Shipped 🚀") end
groups.rename(groups.of(store.threads[ids[1]]).id)
check(wait(function() return name_of(ids[1]) == "Shipped 🚀" and name_of(ids[2]) == "Shipped 🚀" end), "a rename reaches every member")

local heading = { id = groups.of(store.threads[ids[1]]).id, section = "active", members = { ids[1], ids[2] } }
groups.pin(heading)
check(wait(function() return store.threads[ids[1]].pinnedAt and store.threads[ids[2]].pinnedAt end), "pinning the group pins its threads")
heading.section = "pinned"
groups.pin(heading)
check(wait(function() return not store.threads[ids[1]].pinnedAt and not store.threads[ids[2]].pinnedAt end), "and unpinning unpins them")

heading.section = "active"
require("t3code.organize").pick_wake = function(cb) cb(os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() + 3600)) end
groups.snooze(heading)
check(wait(function() return store.threads[ids[1]].snoozedUntil and store.threads[ids[2]].snoozedUntil end), "snoozing the group snoozes its threads")
heading.section = "snoozed"
groups.snooze(heading)
check(wait(function() return not store.threads[ids[1]].snoozedUntil and not store.threads[ids[2]].snoozedUntil end), "and waking wakes them")

check(setting(false) and name_of(ids[1]) == nil, "with the setting off its threads read as ungrouped")
check(not sidebar():find("Shipped"), "and the heading goes")
check(setting(true) and name_of(ids[1]) == "Shipped 🚀", "turning it on again brings the group back")

groups.leave(ids[1])
check(wait(function() return name_of(ids[1]) == nil end) and name_of(ids[2]) ~= nil, "a thread leaves")
vim.fn.confirm = function() return 1 end
groups.dissolve(heading.id)
check(wait(function() return name_of(ids[2]) == nil end), "ungrouping empties the group")

-- A launch carries its group; the model does not exist, so no agent runs.
local launched
t3.launch(project, "Launched in a group", function(id) launched = id end, nil,
  { model = { instanceId = "codex", model = "none" }, runtime_mode = "approval-required", interaction_mode = "default" },
  nil, { id = util.uuid(), name = "Launched" })
check(wait(function() return launched and name_of(launched) == "Launched" end), "a thread can start in a group")

vim.cmd(failed and "cq!" or "qa!")
