-- The T3 Code tab owns its windows. No server needed: the client is stubbed.
--   nvim --headless -u NONE -l tests/layout_spec.lua
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h"))
dofile(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h") .. "/plugin/t3code.lua")

local failures = 0
local function check(ok, msg) print((ok and "ok   " or "FAIL ") .. msg) if not ok then failures = failures + 1 end end

local t3 = require("t3code")
t3.client = function() return { status = "connected", stream = function() return { cancel = function() end } end } end

t3.request = function(_, _, cb) cb({ message = "stubbed" }) end

local function names()
  local out = {}
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do out[#out + 1] = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)) end
  table.sort(out)
  return out
end

vim.cmd("edit scratch.txt")
vim.cmd("T3Sidebar")
check(#vim.api.nvim_list_tabpages() == 2, "T3Sidebar opens its own tab")
check(#vim.api.nvim_tabpage_list_wins(0) == 2, "the tab holds only the sidebar and one content window")
check(vim.bo.filetype == "t3code-sidebar" and vim.wo.winfixbuf, "the sidebar is focused and its buffer is fixed")
check(vim.t.tabname == "T3 Code", "the tab is named T3 Code")
local tabline = vim.api.nvim_eval_statusline(vim.o.tabline, { use_tabline = true }).str
check(tabline:find("T3 Code", 1, true) ~= nil and tabline:find("scratch.txt", 1, true) ~= nil, "the tabline shows T3 Code beside the other tab's file")

local store = require("t3code.store")
local dir_a = vim.uv.fs_realpath(vim.fn.getcwd())
local dir_b = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))
store.projects.p1 = { id = "p1", title = "one", workspaceRoot = dir_a }
store.projects.p2 = { id = "p2", title = "two", workspaceRoot = dir_b }
store.threads.A = { id = "A", projectId = "p1", title = "A", status = "idle" }
store.threads.B = { id = "B", projectId = "p2", title = "B", status = "idle" }

t3.open("A")
check(vim.fn.getcwd(-1, 0) == dir_a, "the tab's directory is the open thread's project")
local a = vim.api.nvim_get_current_buf()
check(vim.api.nvim_buf_get_name(a):find("[A]", 1, true) ~= nil and #vim.api.nvim_tabpage_list_wins(0) == 2, "a thread opens in the content window")

t3.open("B")
check(not vim.api.nvim_buf_is_valid(a), "opening another thread wipes the previous one")
check(vim.fn.getcwd(-1, 0) == dir_b, "switching threads switches the tab's directory")
check(#vim.api.nvim_tabpage_list_wins(0) == 2, "still two windows")

vim.cmd("close")
check(#vim.api.nvim_tabpage_list_wins(0) == 1, "closing the content window leaves the sidebar")
t3.open("C")
check(#vim.api.nvim_tabpage_list_wins(0) == 2 and vim.api.nvim_buf_get_name(0):find("[C]", 1, true) ~= nil, "the content window comes back for the next thread")
check(vim.api.nvim_win_get_width(vim.api.nvim_tabpage_list_wins(0)[1]) == require("t3code.ui.sidebar").WIDTH, "the sidebar keeps its width")

vim.cmd("normal q")
check(vim.bo.filetype == "t3code-sidebar", "q in a thread returns to the sidebar")

vim.cmd("1tabnext")
t3.open("C")
check(vim.api.nvim_get_current_tabpage() == vim.api.nvim_list_tabpages()[2], "opening a thread from another tab switches to the T3 tab")

vim.cmd("T3Sidebar")
check(#vim.api.nvim_list_tabpages() == 1, "T3Sidebar inside the T3 tab closes it")
vim.cmd("T3Sidebar")
check(#vim.api.nvim_list_tabpages() == 2, "and opens it again")

-- Filters: a project checklist and an environment checklist, applied as each tick lands.
local filter = require("t3code.ui.filter")
local pickers = require("t3code.pickers")
store.synced = true
t3.config.environments = { { name = "vps", origin = "https://vps.example.com" } }
store.projects.p3 = { id = "p3", title = "three", workspaceRoot = "/srv/three", _env = "vps" }
store.threads.D = { id = "D", projectId = "p3", title = "D", status = "idle", _env = "vps" }
local function sidebar_text()
  local buf = require("t3code.ui.sidebar").buffer()
  require("t3code").sidebar() -- reopen so the tab renders now, not on the debounce timer
  require("t3code").sidebar()
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end
-- A picker stub that ticks what `choose` says, in order, then Done.
local function choose(...)
  local queue = { ... }
  local pick = pickers.pick
  pickers.pick = function(opts)
    local want = table.remove(queue, 1) or "^Done"
    for _, item in ipairs(opts.items) do
      if item.label:find(want) then
        if want == "^Done" then pickers.pick = pick end
        return opts.on_select(item.value)
      end
    end
    pickers.pick = pick
    error("no picker item matching " .. want)
  end
end

local before = sidebar_text()
check(before:find("\n  ○ A") and before:find("\n  ○ B") and before:find("\n  ○ D"), "unfiltered, every thread is listed")
choose("%] one ", "%] two ")
filter.pick_projects()
local text = sidebar_text()
check(text:find("Showing one, two") ~= nil, "the header names the chosen projects")
check(text:find("○ A") and text:find("○ B") and not text:find("○ D"), "only the chosen projects' threads are listed")

choose("%[x%] two ")
filter.pick_projects()
text = sidebar_text()
check(text:find("○ A") and not text:find("○ B"), "unticking a project hides its threads")
check(filter.only_project() and filter.only_project().id == "p1", "one project ticked is the sidebar's project")

filter.clear()
choose("^%[ %] vps")
filter.pick_envs()
text = sidebar_text()
check(text:find("Showing @vps") and text:find("○ D") and not text:find("○ A"), "an environment filter lists only its threads")
local offered = {}
do
  local pick = pickers.pick
  pickers.pick = function(opts)
    pickers.pick = pick
    for _, item in ipairs(opts.items) do offered[#offered + 1] = item.label end
  end
end
filter.pick_projects()
offered = table.concat(offered, "\n")
check(offered:find("three  @vps") and not offered:find("%] one ") and not offered:find("%] two "), "the project list offers only the chosen environments' projects")

choose("^Show all")
filter.pick_envs()
check(not filter.active(), "Show all clears the filter")
check(not sidebar_text():find("Showing"), "and the header line goes")

-- Resizing the sidebar re-fits its lines to the new width, and the layout keeps that width.
local sidebar = require("t3code.ui.sidebar")
store.threads.E = { id = "E", projectId = "p1", title = ("long title "):rep(10), status = "idle" }
local function sidebar_win()
  return vim.fn.bufwinid(sidebar.buffer())
end
local function title_line()
  for _, line in ipairs(vim.api.nvim_buf_get_lines(sidebar.buffer(), 0, -1, false)) do
    if line:find("long title") then return line end
  end
end
sidebar_text()
check(vim.fn.strdisplaywidth(title_line()) <= sidebar.WIDTH, "a long title is cut to the default width")
vim.api.nvim_win_set_width(sidebar_win(), 50)
vim.api.nvim_exec_autocmds("WinResized", {}) -- a headless nvim never redraws, so never fires it
local wide = title_line()
check(vim.fn.strdisplaywidth(wide) > sidebar.WIDTH and vim.fn.strdisplaywidth(wide) <= 50, "widening the sidebar shows more of the title")
t3.open("A")
vim.cmd("close") -- the sidebar alone fills the screen, which is not a width anyone chose
vim.api.nvim_exec_autocmds("WinResized", {})
t3.open("A")
check(vim.api.nvim_win_get_width(sidebar_win()) == 50, "the layout keeps the width the user chose")

-- The open thread's rows are marked in the sidebar, and the mark follows the thread shown.
do
  local ns = vim.api.nvim_get_namespaces()["t3code.sidebar"]
  local function marked()
    local out = {}
    for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sidebar.buffer(), ns, 0, -1, { details = true })) do
      if m[4].virt_text then
        out[#out + 1] = { line = vim.api.nvim_buf_get_lines(sidebar.buffer(), m[2], m[2] + 1, false)[1], row = m[4].line_hl_group ~= nil }
      end
    end
    return out
  end
  local rows = marked()
  check(#rows == 2 and rows[1].row and rows[2].row and rows[1].line:find("A", 1, true) ~= nil, "the open thread's two rows are marked")
  t3.open("B")
  rows = marked()
  check(#rows == 2 and rows[1].line:find("B", 1, true) ~= nil, "opening another thread moves the mark")
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_delete(buf, { force = true })
  sidebar.refresh()
  check(#marked() == 0, "with no thread open, nothing is marked")
  t3.open("A") -- back to this directory: the runtimepath above is relative to it
end

-- New threads: pick the project (the suggested one first), then where it runs (the project's
-- default first), then what it starts on, then the composer opens.
do
  local thread_ui = require("t3code.ui.thread")
  local workspace = require("t3code.workspace")
  local request, compose, pick, when_ready, move = t3.request, thread_ui.compose, pickers.pick, pickers.when_ready, workspace.move
  pickers.when_ready = function(fn) fn() end -- the stubbed client never syncs
  local seen, composed = {}, nil
  local vcs_kind = "git"
  t3.request = function(method, _, cb)
    if method == "vcs.refreshStatus" then
      return cb(nil, { vcs = vcs_kind == "jj" and { kind = "jj", changeId = "ztsspxwm", bookmarks = { "megamerge" } } or { kind = "git" } })
    end
    if method ~= "vcs.listRefs" then return request(method, _, cb) end
    cb(nil, { isRepo = true, refs = {
      { name = "feat", worktreePath = "/elsewhere/feat" },
      { name = "main", isDefault = true, current = true, worktreePath = dir_b },
      { name = "fix" },
    } })
  end
  thread_ui.compose = function(opts) composed = opts end
  local answers = {}
  pickers.pick = function(opts)
    seen[#seen + 1] = { title = opts.title, first = opts.items[1].label, labels = vim.tbl_map(function(i) return i.label end, opts.items) }
    return opts.on_select(opts.items[table.remove(answers, 1) or 1].value)
  end
  local launched, moved
  local launch = t3.launch
  t3.launch = function(project, _, _, strategy) launched = { project = project, strategy = strategy } end
  workspace.move = function(project, path, ref, cb) moved = { path = path, ref = ref } cb(true) end
  local function start(...)
    seen, composed, launched, moved, answers = {}, nil, nil, nil, { ... }
    thread_ui.new(store.projects.p2)
    if composed then composed.on_send("hi", {}) end
    return seen
  end

  store.projects.p2.defaultThreadEnvMode = nil
  start()
  check(seen[1] and seen[1].title == "T3 project" and seen[1].first:find("^two") ~= nil, "the suggested project is listed first: " .. vim.inspect(seen[1]))
  check(seen[2] and seen[2].title == "Run the thread in" and vim.deep_equal(seen[2].labels, {
    "This checkout  (" .. dir_b .. ")", "New git worktree", "Existing worktree  feat  (/elsewhere/feat)",
  }), "then where it runs, the checkout first by default: " .. vim.inspect(seen[2]))
  check(seen[3] and seen[3].title == "Start the thread on top of" and vim.deep_equal(seen[3].labels, {
    "What it has checked out now  (main)", "main  (default)", "fix",
  }), "then what it starts on, what is checked out first; a branch another worktree has is left out: " .. vim.inspect(seen[3]))
  check(composed and composed.title == "New thread in two", "then the composer opens")
  check(launched and launched.project.id == "p2" and launched.strategy.type == "root" and not moved, "and sending starts it on the checkout as it is")

  start(1, 1, 3)
  check(moved and moved.path == dir_b and moved.ref == "fix", "picking a branch moves the checkout onto it")
  check(launched and launched.strategy.type == "root", "and starts there once it has moved")

  start(1, 3, 3)
  check(seen[3] and seen[3].first == "What it has checked out now  (feat)", "an existing worktree offers what it has checked out")
  check(moved and moved.path == "/elsewhere/feat" and moved.ref == "fix", "and moves that worktree, not the project's")
  check(launched and launched.strategy.type == "existing_worktree" and launched.strategy.worktreePath == "/elsewhere/feat" and launched.strategy.branch == nil,
    "the thread runs there, and the server records the branch it moved to: " .. vim.inspect(launched and launched.strategy))

  start(1, 2, 2)
  check(seen[3] and seen[3].title == "Start the new git worktree on top of" and vim.deep_equal(seen[3].labels, {
    "main  (default)", "feat", "fix", "Type a commit id or revision…",
  }), "a new worktree asks for its base, the default first: " .. vim.inspect(seen[3]))
  check(launched and launched.strategy.type == "worktree" and launched.strategy.baseRef == "feat" and not moved, "and starts from the one picked")

  store.projects.p2.defaultThreadEnvMode = "worktree"
  start(1, 1, 1)
  check(seen[2] and seen[2].first == "New git worktree", "a project that defaults to worktrees lists a new one first")
  check(launched and launched.strategy.type == "worktree" and launched.strategy.baseRef == "main", "and <CR> <CR> takes it from the default branch")
  store.projects.p2.defaultThreadEnvMode = nil

  -- The server says whether the repository is a jj one; the wording follows it.
  vcs_kind = "jj"
  start(1, 1, 1)
  check(seen[3] and seen[3].first == "What it has checked out now  (ztsspxwm megamerge)", "the checkout names the change the server says it has: " .. vim.inspect(seen[3]))
  start(1, 2, 1)
  check(seen[2] and seen[2].labels[2] == "New jj workspace" and seen[3] and seen[3].title == "Start the new jj workspace on top of",
    "a jj repository makes jj workspaces: " .. vim.inspect(seen[2]))

  -- Moving goes through the server, which turns a thread running in that checkout away first.
  workspace.move = move
  local calls, told = {}, nil
  t3.request = function(method, params, cb, env) calls[#calls + 1] = { method, params, env } cb(nil, { refName = params.refName }) end
  local notify = vim.notify
  vim.notify = function(text) told = text end
  local ok
  workspace.move({ id = "p9", workspaceRoot = "/r", _env = "vps" }, "/r/", "main", function(result) ok = result end)
  check(ok and #calls == 1 and calls[1][1] == "vcs.switchRef" and vim.deep_equal(calls[1][2], { cwd = "/r/", refName = "main" }) and calls[1][3] == "vps",
    "moving asks the project's server to switch the checkout: " .. vim.inspect(calls))
  store.threads.busy = { id = "busy", title = "Busy", projectId = "p9", _env = "vps", activeRunId = "r1" }
  calls, ok = {}, nil
  workspace.move({ id = "p9", workspaceRoot = "/r", _env = "vps" }, "/r/", "main", function(result) ok = result end)
  check(ok == false and #calls == 0 and told and told:find("Busy is running in", 1, true), "but not while a thread runs there: " .. tostring(told))
  store.threads.busy, vim.notify = nil, notify

  t3.request, thread_ui.compose, pickers.pick, t3.launch, pickers.when_ready, workspace.move = request, compose, pick, launch, when_ready, move
end

do -- the thread panel comes and goes with the screen's width, as when a kitty split opens beside nvim
  local context_buf = require("t3code.ui.context").buffer()
  local function panel() -- docked: the floating panel shows the same buffer
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_buf(w) == context_buf and vim.api.nvim_win_get_config(w).relative == "" then return true end
    end
    return false
  end
  local function resize(columns)
    vim.o.columns = columns
    vim.api.nvim_exec_autocmds("VimResized", {})
    vim.wait(50)
  end
  local wide = vim.o.columns
  -- Docked, the panel leaves the text its full 100 columns: the sidebar (50 here) and two separators.
  local room = vim.api.nvim_win_get_width(vim.fn.bufwinid(require("t3code.ui.sidebar").buffer())) + require("t3code.ui.context").WIDTH + 2 + 100
  resize(room)
  t3.open("A")
  check(panel(), "a wide screen shows the thread panel")
  local focused = vim.api.nvim_get_current_win()
  resize(room - 1)
  check(not panel(), "a screen too narrow for the text beside it hides it")
  check(vim.api.nvim_get_current_win() == focused, "and the thread keeps the focus")
  resize(room)
  check(panel(), "widening it again brings the panel back")
  check(vim.api.nvim_get_current_win() == focused, "still without moving the focus")

  -- Too narrow to dock it, the panel floats over the thread when asked for.
  local layout = require("t3code.ui.layout")
  local function float()
    local win = vim.api.nvim_get_current_win()
    return vim.api.nvim_win_get_config(win).relative ~= "" and vim.api.nvim_win_get_buf(win) == context_buf
  end
  local function floats()
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(w).relative ~= "" then return true end
    end
    return false
  end
  resize(100)
  vim.cmd("normal gc")
  check(float() and not panel(), "gc on a narrow screen floats the panel and focuses it")
  vim.api.nvim_set_current_win(focused)
  vim.wait(50)
  check(not floats(), "leaving the float puts it away")
  vim.api.nvim_feedkeys(vim.keycode("<Tab>"), "mx", false)
  check(float(), "<Tab> floats it too")
  vim.cmd("normal q")
  check(not floats() and vim.api.nvim_get_current_win() == focused, "q in the float puts it away and returns to the thread")
  vim.cmd("normal gc")
  vim.cmd("normal gc")
  check(not floats() and vim.api.nvim_get_current_win() == focused, "and so does gc")
  vim.cmd("normal gc")
  resize(room)
  check(not floats() and panel() and vim.api.nvim_get_current_win() == focused, "widening the screen docks the panel in the float's place")
  check(not layout.is_context_float(vim.api.nvim_get_current_win()), "with nothing left floating")
  resize(wide)
end

do -- <C-b> on a pull request in the thread panel opens it in the browser
  local url = "https://github.com/o/r/pull/12"
  store.threads.A.pullRequests = { { number = 12, url = url, repository = "o/r", snapshot = { state = "open", title = "Fix it" } } }
  local context = require("t3code.ui.context")
  context.set_thread("A")
  local win = vim.api.nvim_open_win(context.buffer(), true, { split = "right" })
  local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
  local opened = {}
  local ui_open = vim.ui.open
  vim.ui.open = function(u) opened[#opened + 1] = u end
  for lnum, line in ipairs(lines) do
    if line:find("PR #12", 1, true) or line:find("Fix it", 1, true) or line:find("Changes", 1, true) then
      vim.api.nvim_win_set_cursor(win, { lnum, 0 })
      vim.api.nvim_feedkeys(vim.keycode("<C-b>"), "mx", false)
    end
  end
  vim.ui.open = ui_open
  check(#opened == 2 and opened[1] == url and opened[2] == url, "<C-b> on the PR's rows opens its URL, and on other rows does nothing")
  vim.api.nvim_win_close(win, true)
  store.threads.A.pullRequests = nil
end

do -- thread groups in the sidebar: folding, keys on a heading, paging, and new threads
  local thread_ui = require("t3code.ui.thread")
  local dispatch, request, compose, pick, when_ready, launch, confirm, input =
    t3.dispatch, t3.request, thread_ui.compose, pickers.pick, pickers.when_ready, t3.launch, vim.fn.confirm, vim.ui.input
  store.threads = {}
  store.projects = { p1 = store.projects.p1, p2 = store.projects.p2 }
  store.set_groups("local", true)
  local group = { id = "g", name = "Ship it" }
  local function put(id, fields)
    store.threads[id] = vim.tbl_extend("force", { id = id, projectId = "p1", title = id, status = "idle", createdAt = "2026-01-01T00:00:0" .. #id, updatedAt = "2026-01-01T00:00:00Z" }, fields or {})
  end
  put("G1", { group = group })
  put("G22", { group = group, projectId = "p2" })
  put("loose")
  sidebar_text()
  vim.api.nvim_set_current_win(sidebar_win())
  local function lines() return table.concat(vim.api.nvim_buf_get_lines(sidebar.buffer(), 0, -1, false), "\n") end
  local function on(pattern, key)
    vim.fn.cursor(1, 1)
    assert(vim.fn.search(pattern) > 0, pattern .. "\n" .. lines())
    vim.fn.maparg(key, "n", false, true).callback()
  end
  check(lines():find("▾ Ship it  2\n    ○ G1\n[^\n]*\n    ○ G22\n[^\n]*\n  ○ loose") ~= nil, "a group's threads are set in under its heading:\n" .. lines())

  store.threads.G22.pendingRuntimeRequest = { kind = "command" }
  on("G22", "h")
  check(vim.fn.getline("."):find("Ship it") ~= nil, "h on a grouped thread goes to the group's heading")
  on("Ship it", "h")
  check(lines():find("▸ Ship it  2 · needs you\n  ○ loose") ~= nil, "h on the heading folds it, and it says what its threads need:\n" .. lines())
  on("Ship it", "h")
  check(vim.fn.getline("."):find("Threads") ~= nil, "h on a folded one goes to the section's header")
  on("Ship it", "<CR>")
  check(lines():find("▾ Ship it  2\n    ○ G1") ~= nil, "<CR> opens it again")
  store.threads.G22.pendingRuntimeRequest = nil

  local sent = {}
  t3.dispatch = function(command) sent[#sent + 1] = command end
  local function commands()
    local out = {}
    for _, command in ipairs(sent) do out[#out + 1] = command.type .. " " .. command.threadId end
    sent = {}
    return table.concat(out, ", ")
  end
  on("Ship it", "gs")
  check(commands() == "thread.settle G1, thread.settle G22", "gs on a heading settles its threads")
  on("Ship it", "gk")
  check(commands() == "thread.pin G22, thread.pin G1", "gk pins them, the last first so they keep their order")
  vim.ui.input = function(opts, cb) cb(opts.default .. " now") end
  on("Ship it", "gR")
  check(sent[2] and sent[2].group.id == "g" and sent[2].group.name == "Ship it now", "gR renames the group for every member")
  check(commands() == "thread.group.set G1, thread.group.set G22", "and only for them")
  vim.ui.input = input

  local picked
  local function answer(label)
    pickers.pick = function(opts)
      picked = opts
      for _, item in ipairs(opts.items) do
        if item.label:find(label, 1, true) then return opts.on_select(item.value) end
      end
      error("no " .. label .. " in " .. opts.title)
    end
  end
  vim.fn.confirm = function() return 2 end
  answer("Ungroup threads")
  on("Ship it", "gG")
  check(commands() == "", "ungrouping asks first")
  vim.fn.confirm = function() return 1 end
  on("Ship it", "gG")
  check(commands() == "thread.group.set G1, thread.group.set G22", "gG on a heading offers the group's actions, ungrouping among them")
  answer("Ship it")
  on("loose", "gG")
  check(picked.title == "Add to group" and sent[1].threadId == "loose" and sent[1].group.id == "g", "gG on a thread puts it in a group")
  sent = {}
  answer("Remove from Ship it")
  on("G1$", "gG")
  check(picked.title == "Move to group" and sent[1].group == vim.NIL, "or takes it out of its group")
  sent = {}

  pickers.when_ready = function(fn) fn() end
  t3.request = function(_, _, cb) cb(nil, { isRepo = false }) end
  local composed, launched
  thread_ui.compose = function(opts) composed = opts end
  t3.launch = function(project, _, _, _, _, _, in_group) launched = { project = project.id, group = in_group } end
  answer("two")
  on("Ship it", "n")
  check(picked.title == "New thread in Ship it" and #picked.items == 2, "n on a heading offers the group's projects")
  store.threads.G1.group = { id = "g", name = "Renamed" }
  check(composed and composed.title == "New thread in two · Ship it", "then the composer names the group: " .. tostring(composed and composed.title))
  if composed then composed.on_send("hi", {}) end
  check(launched and launched.project == "p2" and launched.group.name == "Renamed", "and the thread starts in it, under its current name")

  -- A page holds 15 rows; a folded group is one, whatever it holds.
  store.threads = {}
  for i = 1, 20 do put(("t%02d"):format(i), { group = group }) end
  for i = 1, 3 do put(("u%02d"):format(i)) end
  sidebar_text()
  check(lines():find("▾ Ship it  20\n") ~= nil and lines():find("… 8 more", 1, true) ~= nil, "a long open group is cut at the page")
  vim.api.nvim_set_current_win(sidebar_win())
  on("Ship it", "<CR>")
  check(not lines():find(" more", 1, true) and not lines():find("show fewer", 1, true) and lines():find("u03") ~= nil, "folding it leaves room for the rest")

  t3.dispatch, t3.request, thread_ui.compose, pickers.pick, pickers.when_ready, t3.launch, vim.fn.confirm, vim.ui.input =
    dispatch, request, compose, pick, when_ready, launch, confirm, input
end

do -- the plan an agent proposes, and the task list it keeps while it works
  local client = t3.client
  local on_item
  t3.client = function()
    return { status = "connected", stream = function(_, _, _, handlers) on_item = handlers.on_item return { cancel = function() end } end }
  end
  store.projects.p1 = { id = "p1", title = "one", workspaceRoot = dir_a }
  store.threads.P = { id = "P", projectId = "p1", title = "P", status = "running", activeRunId = "r" }
  t3.open("P")
  local function show(...)
    on_item({ kind = "snapshot", snapshotSequence = 1, projection = { turnItems = { ... } } })
    vim.wait(150)
    return table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
  end

  local plan = { id = "1", type = "proposed_plan", planId = "x", streaming = true, markdown = "# Add plans\n\n1. Read" }
  check(show(plan) == "### Proposed plan ▍\n\n# Add plans\n\n1. Read\n", "a plan shows as it is written")
  plan.streaming, plan.markdown = false, "# Add plans\n\n1. Read\n2. Write\n"
  check(show(plan) == "### Proposed plan\n\n# Add plans\n\n1. Read\n2. Write\n", "and in full once it is done")
  check(vim.fn.foldclosed(3) == -1, "unfolded, since it is there to be read")

  local tasks = { id = "2", type = "todo_list", planId = "y", explanation = "Two parts.", steps = {
    { id = "a", text = "Read it", status = "completed" },
    { id = "b", text = "Write it", status = "running" },
    { id = "c", text = "Test it", status = "pending" },
  } }
  check(show(tasks) == "· Tasks 1/3 · Write it\n> Two parts.\n\n- [x] Read it\n- [ ] Write it · *in progress*\n- [ ] Test it\n", "a task list shows every step")
  check(vim.fn.foldclosed(1) == 1 and vim.fn.foldclosedend(1) == 6, "folded")
  check(vim.fn.foldtextresult(1) == "▸ Tasks 1/3 · Write it  (5 lines)", "to its progress and current step: " .. vim.fn.foldtextresult(1))
  store.threads.P.activeRunId = nil
  check(not show(tasks):find("in progress", 1, true), "a step left running by a run that ended is not in progress")
  for _, step in ipairs(tasks.steps) do step.status = "completed" end
  check(show(tasks):match("^[^\n]*") == "· Tasks 3/3", "a finished list names no step")

  -- A heredoc that writes Markdown: its fence closes on a line that is not a closing fence.
  local heredoc = { id = "3", type = "command_execution", status = "completed", output = "done",
    input = "python3 - <<'PY'\ns = \"\"\"## Usage\n\n| a | b |\n|---|---|\n\n```bash\nrun \\\n  it\n```\"\"\"\nPY" }
  local reply = { id = "4", type = "assistant_message", text = "**Done:**\n- [README.md](/abs/README.md:3)\n  - nested\n\n" }
  local text = show(heredoc, reply)
  local block = text:match("^(.-)\n\n## Assistant")
  check(block and not block:find("\n[^>]") , "every line of a command stays in its quote:\n" .. text)
  check(text:find("> $ python3 - <<'PY'\n> s = \"\"\"## Usage\n", 1, true) ~= nil, "with the prompt on its first line")
  check(text:sub(-#"  - nested\n") == "  - nested\n", "a message's trailing blank lines are dropped")
  local tree = vim.treesitter.get_parser(0, "markdown"):parse()[1]
  local reply_row = #vim.split(block, "\n") + 2
  local node = tree:root():named_descendant_for_range(reply_row, 0, reply_row, 0)
  local inside = false
  while node do
    inside = inside or node:type() == "fenced_code_block"
    node = node:parent()
  end
  check(not inside, "and the fence it leaves open does not swallow the reply after it")
  check(vim.fn.foldtextresult(1) == "▸ $ python3 - <<'PY'  (11 lines)", "folded to the command's first line: " .. vim.fn.foldtextresult(1))

  local approval = { id = "5", type = "approval_request", status = "waiting", prompt = "git log `--oneline`\n  | head" }
  text = show(approval)
  check(text:find("### ⚠ Approval needed: ``git log `--oneline` …``\n\n> git log `--oneline`\n>   | head\n\n*`a`", 1, true) ~= nil,
    "an approval of a long command names its first line and quotes it whole:\n" .. text)
  approval.status = "completed"
  check(show(approval) == "✓ Answered: ``git log `--oneline` …``\n", "and once answered, names it")
  t3.client = client
end

do -- a finished turn's work folds to one line, and each step in it to its own
  local client = t3.client
  local on_item
  t3.client = function()
    return { status = "connected", stream = function(_, _, _, handlers) on_item = handlers.on_item return { cancel = function() end } end }
  end
  store.threads.W = { id = "W", projectId = "p1", title = "W", status = "running", activeRunId = "r1" }
  t3.open("W")
  local runs = { { id = "r1", status = "running", startedAt = "2026-12-15T22:21:10.000Z", completedAt = vim.NIL } }
  local items = {
    { id = "u", runId = "r1", type = "user_message", text = "start a thread" },
    { id = "t", runId = "r1", type = "reasoning", text = "I need the launch tool. Then the project.\nMore of it." },
    { id = "c", runId = "r1", type = "command_execution", status = "completed", input = "ls", output = "a\nb" },
    { id = "p", runId = "r1", type = "dynamic_tool", toolName = "mcp__t3-code__t3_project_list", title = "mcp__t3-code__t3_project_list",
      input = { limit = 5 }, output = "one\ntwo" },
    { id = "m", runId = "r1", type = "assistant_message", text = "Looking at it.\n\n```lua\nunclosed" },
    { id = "f", runId = "r1", type = "file_change", fileName = "lua/x.lua", additions = 1, deletions = 0 },
    { id = "a", runId = "r1", type = "assistant_message", text = "I started it." },
    { id = "k", runId = "r1", type = "checkpoint", files = { {} } },
  }
  local function show()
    on_item({ kind = "snapshot", snapshotSequence = 1, projection = { runs = runs, turnItems = items } })
    vim.wait(150)
    return vim.api.nvim_buf_get_lines(0, 0, -1, false)
  end
  local function find(lines, pattern)
    for i, line in ipairs(lines) do
      if line:find(pattern) then return i end
    end
  end

  -- Under way: the steps fold, the latest one stays in view, and so does what the agent says.
  local answer_item = table.remove(items, 7)
  local checkpoint = table.remove(items, 7)
  local message = table.remove(items, 5)
  local lines = show()
  local working = find(lines, "^▾ Working")
  check(working and lines[working] == "▾ Working · I need the launch tool. · Ran 1 command and listed projects 1 time" and vim.fn.foldclosed(working) == working,
    "a run under way folds its steps to its latest thought and what they did, without a time that would stand still: " .. tostring(working and lines[working]))
  check(lines[#lines - 1] == "✎ `lua/x.lua`  (+1 −0)" and vim.fn.foldlevel(#lines - 1) == 0, "and leaves its latest step showing")
  check(lines[find(lines, "Listed projects")] == "· Listed projects", "a T3 Code tool goes by the desktop's name for it")
  vim.cmd(working .. "foldopen")
  check(vim.fn.foldtextresult(find(lines, "^> %*thinking%*")) == "▸ Thought · I need the launch tool.", "a thought folds to its gist: " .. vim.fn.foldtextresult(find(lines, "^> %*thinking%*")))
  vim.cmd(working .. "foldclose")

  table.insert(items, 5, message)
  lines = show()
  local said = find(lines, "^Looking at it%.")
  check(said and lines[said - 2] == "## Assistant" and vim.fn.foldlevel(said) == 0, "what the agent says as it goes stays in view")
  check(lines[working] == "▾ Ran 1 command and listed projects 1 time" and vim.fn.foldclosed(working) == working,
    "and the steps before it are no longer what it is working on: " .. lines[working])
  table.insert(items, answer_item)
  lines = show()
  local last = find(lines, "^▾ Changed")
  check(last and vim.fn.foldclosed(last) == last and lines[vim.fn.foldclosedend(last) + 2] == "## Assistant",
    "a new step pushes the one before it into a fold of its own: " .. tostring(last and lines[last]))
  table.insert(items, checkpoint)

  store.threads.W.activeRunId, runs[1].status, runs[1].completedAt = nil, "completed", "2026-12-15T22:21:34.182Z"
  lines = show()
  local header = find(lines, "^▾ ")
  check(lines[header] == "▾ Worked for 24s · Ran 1 command, changed 1 file, and performed 1 other action",
    "once it ends, its work is one line saying how long and what it did: " .. tostring(lines[header]))
  check(header == 5 and lines[3] == "start a thread", "under the prompt")
  check(vim.fn.foldclosed(header) == header and vim.fn.foldtextresult(header) == "▸ " .. lines[header]:sub(#"▾ " + 1), "folded: " .. vim.fn.foldtextresult(header))
  local answer = find(lines, "^## Assistant")
  check(answer and lines[answer + 2] == "I started it." and vim.fn.foldlevel(answer) == 0, "the answer stays out of it")
  check(vim.fn.foldclosedend(header) == answer - 2, "which holds everything between: " .. vim.fn.foldclosedend(header))
  check(find(lines, "^◆ checkpoint") > answer, "and the checkpoint after it")

  vim.cmd(header .. "foldopen")
  local function closed_as(pattern)
    local lnum = find(lines, pattern)
    return lnum and vim.fn.foldclosed(lnum) == lnum and vim.fn.foldtextresult(lnum)
  end
  check(closed_as("^> %*thinking%*") == "▸ Thought · I need the launch tool.", "opened, each step is a row of its own")
  check(closed_as("^> %$ ls") == "▸ $ ls  (2 lines)", "a command, to its command: " .. tostring(closed_as("^> %$ ls")))
  check(closed_as("^· Listed projects") == "▸ Listed projects", "a tool, to its name")
  local tool = find(lines, "^· Listed projects")
  check(lines[tool + 1] == '> {"limit":5}' and lines[tool + 3] == "> one", "over what it was given and gave back")
  check(closed_as("^> Looking at it") == "▸ Looking at it.", "what the agent said on the way, to its first sentence")
  check(lines[find(lines, "^✎")] == "✎ `lua/x.lua`  (+1 −0)" and vim.fn.foldlevel(find(lines, "^✎")) == 1, "a changed file is a row that does not fold")
  local tree = vim.treesitter.get_parser(0, "markdown"):parse()[1]
  local node = tree:root():named_descendant_for_range(answer - 1, 0, answer - 1, 0)
  local inside = false
  while node do
    inside = inside or node:type() == "fenced_code_block" or node:type() == "block_quote"
    node = node:parent()
  end
  check(not inside, "a fence it left open does not reach the answer")

  -- A steer splits the work, and what follows it says how long it went on.
  table.insert(items, 7, { id = "s", runId = "r1", type = "user_message", inputIntent = "steer", text = "also this" })
  table.insert(items, 8, { id = "c2", runId = "r1", type = "command_execution", status = "completed", input = "pwd",
    startedAt = "2026-12-15T22:21:20.000Z", completedAt = "2026-12-15T22:21:23.500Z" })
  lines = show()
  local second = find(lines, "^▾ Continued")
  check(second and lines[second] == "▾ Continued for 3.5s · Ran 1 command", "after a steer: " .. tostring(second and lines[second]))
  t3.client = client
end

-- How a wide screen's spare width is shared out (tests/wide_spec.lua checks it on a real screen).
do
  local layout = require("t3code.ui.layout")
  -- The sidebar 42 wide, the panel 38, two separators: 182 columns leave the text exactly 100.
  local function plan(columns, wanted, panel)
    local p = layout.plan(columns, 42, panel ~= false and 38 or nil, 100, 8, wanted)
    local right = p.pad_right + (panel ~= false and 39 or 0) + (p.outer_right > 0 and p.outer_right + 1 or 0)
    local left = (p.outer_left > 0 and p.outer_left + 1 or 0) + p.side + 1 + p.pad_left
    return p, ("side %d, pad %d/%d, spacers %d/%d, text %d at %d"):format(p.side, p.pad_left, p.pad_right, p.outer_left, p.outer_right, columns - left - right, left)
  end
  local function check_plan(columns, wanted, panel, expect, msg)
    local _, got = plan(columns, wanted, panel)
    check(got == expect, msg .. ": " .. got)
  end
  check_plan(182, nil, nil, "side 42, pad 0/0, spacers 0/0, text 100 at 43", "no room to spare: no padding, no spacers")
  check_plan(192, nil, nil, "side 42, pad 5/5, spacers 0/0, text 100 at 48", "a little room pads both sides of the text")
  check_plan(200, nil, nil, "side 42, pad 8/10, spacers 0/0, text 100 at 51", "past the padding, a sliver too narrow for a spacer pads instead")
  check_plan(320, nil, nil, "side 42, pad 8/8, spacers 58/62, text 100 at 110", "a wide screen opens a spacer at each edge and centers the text")
  check_plan(320, 70, nil, "side 70, pad 8/8, spacers 30/62, text 100 at 110", "a sidebar with long titles grows into the left spacer, and nothing else moves")
  check_plan(320, 200, nil, "side 80, pad 8/8, spacers 20/62, text 100 at 110", "up to 80 columns")
  check_plan(230, 200, nil, "side 56, pad 8/8, spacers 0/17, text 100 at 65", "or as far as the left side's share goes, without moving the text")
  check_plan(200, 70, nil, "side 42, pad 8/10, spacers 0/0, text 100 at 51", "with no share to spare it keeps its width")
  local p = plan(320, nil, false)
  check(p.outer_left > 0 and p.outer_right > 0 and p.pad_right == 8, "with the panel hidden the text runs 8 wider before the right spacer")
  check(layout.plan(320, 42, 38, false, 8).outer_left == 0, "max_width = false turns it all off")
end

do -- snacks.image redraws a thread buffer on a timer, so a redraw can come after the buffer is gone
  local seen = {}
  local config = { doc = { max_width = 80, max_height = 40 } }
  local doc = {
    attach = function() end,
    find_visible = function(b, cb)
      seen[#seen + 1] = b
      cb({})
    end,
  }
  local saved = package.loaded.snacks
  package.loaded.snacks = { image = { doc = doc, config = config } }
  local attachments = require("t3code.attachments")
  local live, gone = vim.api.nvim_create_buf(false, true), vim.api.nvim_create_buf(false, true)
  attachments.attach(live, { width = 40, height = 12 })
  attachments.attach(gone, { width = 40, height = 12 })
  vim.api.nvim_buf_delete(gone, { force = true })
  local ok, err = pcall(doc.find_visible, gone, function() end)
  check(ok and #seen == 0, "a redraw for a deleted thread buffer does nothing: " .. tostring(err))
  local width
  doc.find_visible(live, function()
    width = config.doc.max_width
  end)
  check(width == 40 and config.doc.max_width == 80, "and a live one still draws its images at the thread's size")
  package.loaded.snacks = saved
  vim.api.nvim_buf_delete(live, { force = true })
end

vim.cmd(failures == 0 and "qa!" or "cq!")
