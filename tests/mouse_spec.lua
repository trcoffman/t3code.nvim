-- Mouse support, with real mouse events: this script starts a headless Neovim server, loads the
-- plugin there with the client stubbed, and clicks at the screen positions rows are drawn at.
--   nvim --headless -u NONE -l tests/mouse_spec.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

local failures = 0
local function check(ok, msg) print((ok and "ok   " or "FAIL ") .. msg) if not ok then failures = failures + 1 end end

local sock = vim.fn.tempname()
-- No real server: an empty data directory, an unreachable origin, and `connect` stubbed below.
local job = vim.fn.jobstart({ "nvim", "--headless", "-u", "NONE", "-i", "NONE", "-n", "--listen", sock }, {
  env = { T3CODE_HOME = vim.fn.tempname(), T3CODE_ORIGIN = "http://127.0.0.1:9", T3CODE_TOKEN = "none" },
})
assert(vim.wait(5000, function() return vim.uv.fs_stat(sock) ~= nil end), "the server did not start")
local ch = vim.fn.sockconnect("pipe", sock, { rpc = true })

---@param code string Lua run in the server; `...` are `args`
local function lua(code, ...)
  return vim.rpcrequest(ch, "nvim_exec_lua", code, { ... })
end
local function settle(ms)
  vim.wait(ms or 150)
  vim.rpcrequest(ch, "nvim_eval", "1")
end

lua([[
  local root = ...
  vim.o.columns, vim.o.lines = 200, 40 -- wide enough to dock the thread panel beside the text
  vim.opt.rtp:prepend(root)
  dofile(root .. "/plugin/t3code.lua")
  local t3 = require("t3code")
  _G.calls = {}
  local function record(name) return function(...) _G.calls[#_G.calls + 1] = { name, ... } end end
  t3.client = function()
    return { status = "connected", stream = function(_, _, _, handlers) _G.on_item = handlers.on_item return { cancel = function() end } end }
  end
  t3.connect = function() return t3.client() end
  t3.request = function(_, _, cb) cb({ message = "stubbed" }) end
  t3.diff, t3.respond, t3.dispatch = record("diff"), record("respond"), record("dispatch")
  require("t3code.util").open_file = record("open_file")
  require("t3code.settings").pick_model = record("pick_model")
  local store = require("t3code.store")
  store.synced = true
  store.projects.p1 = { id = "p1", title = "one", workspaceRoot = root }
  store.threads.A = { id = "A", projectId = "p1", title = "Alpha", status = "idle", updatedAt = "2026-12-01T00:00:00Z" }
  store.threads.B = { id = "B", projectId = "p1", title = "Bravo", status = "idle", updatedAt = "2026-11-01T00:00:00Z" }
  store.threads.C = { id = "C", projectId = "p1", title = "Child", status = "idle", lineage = { parentThreadId = "A" } }
  vim.cmd("T3Sidebar")

  --- The 0-based grid position of byte `col` on line `lnum` of the window showing `buf`, else of
  --- the first line in it matching `pattern`.
  function _G.where(buf, pattern, col)
    local win = vim.fn.bufwinid(buf)
    for lnum, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
      local at = line:find(pattern)
      if at then
        local pos = vim.fn.screenpos(win, lnum, col or at)
        return { pos.row - 1, pos.col - 1 }
      end
    end
  end
  --- The grid position of `text` in the winbar of the window showing `buf`.
  function _G.winbar_at(buf, text)
    local win = vim.fn.bufwinid(buf)
    local bar = vim.api.nvim_eval_statusline(vim.wo[win].winbar, { winid = win, use_winbar = true }).str
    local at = assert(bar:find(text, 1, true), bar)
    local top = vim.fn.win_screenpos(win)
    return { top[1] - 1, top[2] - 1 + vim.fn.strdisplaywidth(bar:sub(1, at - 1)) }
  end
  function _G.sidebar() return require("t3code.ui.sidebar").buffer() end
  function _G.content_name()
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      local name = vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win))
      if name:find("t3code://thread/", 1, true) or name:find("%[%w%]$") then return name end
    end
  end
  function _G.called(name)
    for _, call in ipairs(_G.calls) do if call[1] == name then return call end end
  end
]], root)
settle(300)

local function click(pos, button, count, after)
  for _ = 1, count or 1 do
    vim.rpcrequest(ch, "nvim_input_mouse", button or "left", "press", "", 0, pos[1], pos[2])
    vim.rpcrequest(ch, "nvim_input_mouse", button or "left", "release", "", 0, pos[1], pos[2])
  end
  -- Typed before syncing: a right click's menu waits for a key, and holds requests until it gets one.
  if after then
    vim.rpcrequest(ch, "nvim_input", after)
  end
  settle()
end

-- Sidebar
local sidebar = lua("return _G.sidebar()")
click(lua("return _G.where(...)", sidebar, "Alpha"))
check((lua("return _G.content_name()") or ""):find("[A]", 1, true) ~= nil, "clicking a thread in the sidebar opens it")

click(lua("return _G.where(...)", sidebar, "Bravo"))
local meta = lua("local p = _G.where(...) return { p[1] + 1, p[2] }", sidebar, "Bravo")
click(lua("return _G.where(...)", sidebar, "Alpha"))
click(meta)
check((lua("return _G.content_name()") or ""):find("[B]", 1, true) ~= nil, "clicking a thread's second line opens it too")

click(lua("return _G.where(...)", sidebar, "Settled"))
check(lua("return _G.where(...) ~= nil", sidebar, "▾ Settled"), "clicking a folded section opens it")
settle(600) -- past 'mousetime', or this would count as the earlier click's second and third
click(lua("return _G.where(...)", sidebar, "Settled"), "left", 2)
check(lua("return _G.where(...) ~= nil", sidebar, "▸ Settled"), "a double click folds it once, not twice")

local last = lua("local p = _G.where(_G.sidebar(), 'Settled') return { p[1] + 3, p[2] }")
click(lua("return _G.where(...)", sidebar, "Alpha"))
click(last)
check((lua("return _G.content_name()") or ""):find("[A]", 1, true) ~= nil, "a click below the last row does nothing")

-- Right-click menu
lua("vim.api.nvim_set_current_win(vim.fn.bufwinid(_G.sidebar()))")
click(lua("return _G.where(...)", sidebar, "Bravo"), "right", 1, "<Esc>")
local menu = lua("return vim.fn.menu_info('PopUp').submenus")
check(menu[1] == "Open thread" and vim.tbl_contains(menu, "Pin") and vim.tbl_contains(menu, "Snooze…"), "right-clicking a thread offers its actions above the built-in ones")
lua("vim.cmd('emenu PopUp.Pin')")
settle()
local pinned = lua("return _G.called('dispatch') or false")
check(pinned and pinned[2].type == "thread.pin" and pinned[2].threadId == "B", "a menu item acts on the thread clicked")

-- Thread transcript
lua([[
  require("t3code").open("A")
  local readme = ...
  _G.on_item({ kind = "snapshot", snapshotSequence = 1, projection = { turnItems = {
    { id = "1", type = "command_execution", input = "ls", output = "a\nb\nc", status = "completed" },
    { id = "2", type = "file_change", fileName = readme, additions = 1, deletions = 0 },
    { id = "3", type = "checkpoint", files = { {} } },
    { id = "4", type = "approval_request", status = "waiting", prompt = "rm -rf build" },
  } } })
  require("t3code.store").threads.A.pendingRuntimeRequest = { kind = "command" }
]], root .. "/README.md")
settle(300)
local thread = lua("return vim.api.nvim_get_current_buf()")
local fold = lua("return _G.where(...)", thread, "^> %$ ls")
click(fold)
check(lua("return vim.fn.foldclosed(1)") == -1, "clicking a folded command opens it")
settle(600) -- a second click within 'mousetime' is a double click, which selects a word here
click(fold)
check(lua("return vim.fn.foldclosed(1)") == 1, "clicking its first line folds it again")
click(lua("return _G.where(...)", thread, "^✎"))
check((lua("return _G.called('open_file') or {}"))[2] == root .. "/README.md", "clicking a changed file opens it")
click(lua("return _G.where(...)", thread, "^◆ checkpoint"))
check(lua("return _G.called('diff') ~= nil"), "clicking a checkpoint opens the diff picker")
local hint = lua("local l = vim.fn.search('`d` decline', 'n') return l")
local decline = lua("local buf, l = ... local line = vim.api.nvim_buf_get_lines(buf, l - 1, l, false)[1] local pos = vim.fn.screenpos(0, l, (line:find('`d`'))) return { pos.row - 1, pos.col - 1 }", thread, hint)
click(decline)
local responded = lua("return _G.called('respond') or false")
check(responded and responded[3] == "decline", "clicking `d` decline in the approval declines")

-- The composer box under the transcript: top border, hint, chips, bottom border.
lua("local store = require('t3code.store') store.threads.A.pendingRuntimeRequest = nil for _, fn in ipairs(store.listeners) do fn() end")
settle(300)
local box = lua([[
  local buf = ...
  local count = vim.api.nvim_buf_line_count(buf)
  local pos = vim.fn.screenpos(vim.fn.bufwinid(buf), count, 1)
  return { pos.row - 1, pos.col - 1 }
]], thread)
click({ box[1] + 3, box[2] + 3 })
check(lua("return _G.called('pick_model') ~= nil"), "clicking the model chip under the transcript picks the model")
click({ box[1] + 2, box[2] + 5 })
check(lua("return vim.api.nvim_buf_get_name(0):find('t3code://compose/', 1, true) ~= nil"), "clicking the hint opens the composer")

-- Winbar buttons
local compose = lua("return vim.api.nvim_get_current_buf()")
click(lua("return _G.winbar_at(...)", compose, "q cancel"))
check(lua("return vim.api.nvim_get_current_buf()") == thread, "the composer's `q cancel` is a button")
-- Sending: `<C-s>` steers (the server's "auto"), `<M-s>` queues after the current turn.
local function sent_with(button)
  lua("_G.calls = {} require('t3code.ui.thread').compose(require('t3code.ui.thread').message_opts('A', { text = { 'hi' } }))")
  settle()
  click(lua("return _G.winbar_at(...)", lua("return vim.api.nvim_get_current_buf()"), button))
  settle()
  local call = lua("return _G.called('dispatch') or false")
  return call and call[2] or {}
end
local steer = sent_with("<C-s> send")
check(steer.type == "message.dispatch" and steer.deliveryIntent == "auto" and steer.dispatchMode.type == "start_immediately", "the composer's `<C-s> send` steers by default")
local queued = sent_with("<M-s> queue")
check(queued.text == "hi" and queued.deliveryIntent == nil and queued.dispatchMode.type == "queue_after_active", "the composer's `<M-s> queue` queues after the turn")
lua("_G.calls = {}")
click(lua("return _G.winbar_at(...)", thread, "D changes"))
check(lua("return _G.called('diff') ~= nil"), "the thread winbar's `D changes` is a button")

-- Renaming
local function renamed(code)
  lua("_G.calls, _G.prompt = {}, nil " .. code)
  -- Only the command: the callback beside it cannot cross the socket.
  return lua("return (_G.called('dispatch') or {})[2] or false")
end
lua([[
  vim.ui.input = function(opts, cb) _G.prompt = opts.default cb(_G.answer) end
  vim.notify = function() end
]])
local rename = renamed("_G.answer = '  Alpha two ' vim.api.nvim_feedkeys('gR', 'x', false)")
check(rename and rename.type == "thread.metadata.update" and rename.threadId == "A" and rename.title == "Alpha two", "`gR` in a thread renames it")
check(lua("return _G.prompt") == "Alpha", "the rename prompt starts from the current title")
rename = renamed("vim.cmd('T3Rename A new title')")
check(rename and rename.title == "A new title" and lua("return _G.prompt == nil"), "`:T3Rename <title>` renames without asking")
check(not renamed("_G.answer = nil vim.cmd('T3Rename')"), "cancelling the prompt renames nothing")
check(not renamed("_G.answer = '  ' vim.cmd('T3Rename')"), "an empty title renames nothing")
check(not renamed("_G.answer = 'Alpha' vim.cmd('T3Rename')"), "an unchanged title renames nothing")
rename = renamed([[
  _G.answer = "Bravo two"
  local buf = _G.sidebar()
  vim.api.nvim_win_call(vim.fn.bufwinid(buf), function()
    vim.fn.search("Bravo")
    vim.fn.maparg("gR", "n", false, true).callback()
  end)
]])
check(rename and rename.threadId == "B" and rename.title == "Bravo two", "`gR` in the sidebar renames the thread under the cursor")
-- The stream reports a change to an archived thread as its removal, on either side of the answer.
local archived = lua([[
  local t3, store, out = require("t3code"), require("t3code.store"), {}
  local dispatch = t3.dispatch
  local removed = { kind = "thread.removed", threadId = "Z" }
  for _, order in ipairs({ "before", "after", "failed" }) do
    store.threads.Z = { id = "Z", projectId = "p1", title = "Zulu", status = "idle", archived = true }
    t3.dispatch = function(_, cb)
      if order == "failed" then return cb({ message = "no" }) end
      if order == "before" then store.apply(removed) end
      cb(nil, {})
      if order == "after" then store.apply(removed) end
    end
    require("t3code.organize").rename("Z", "Zed")
    out[#out + 1] = (store.threads.Z or {}).title or "gone"
    store.apply(removed)
    out[#out + 1] = store.threads.Z and "kept" or "gone"
  end
  t3.dispatch = dispatch
  return table.concat(out, " ")
]])
check(archived == "Zed gone Zed gone Zulu gone", "renaming an archived thread keeps it, and a later removal still drops it: " .. archived)

-- Groups
lua([[
  local store = require("t3code.store")
  store.threads.A.group = { id = "g", name = "Ship it" }
  store.set_groups("local", true)
]])
settle(300)
lua("vim.api.nvim_set_current_win(vim.fn.bufwinid(_G.sidebar()))")
click(lua("return _G.where(...)", sidebar, "Ship it"), "right", 1, "<Esc>")
menu = lua("return vim.fn.menu_info('PopUp').submenus")
check(menu[1] == "New thread in group…" and vim.tbl_contains(menu, "Ungroup threads…"), "right-clicking a group's heading offers the group's actions: " .. vim.inspect(menu))
settle(600)
click(lua("return _G.where(...)", sidebar, "Ship it"))
check(lua("return _G.where(...) ~= nil", sidebar, "▸ Ship it"), "clicking the heading folds the group")
local grouped = renamed("require('t3code').open('B') vim.cmd('T3Group ship it')")
check(grouped and grouped.threadId == "B" and grouped.group.id == "g", "`:T3Group <name>` puts the open thread in the group named")
check(vim.deep_equal(lua("return vim.fn.getcompletion('T3Group Ship i', 'cmdline')"), { "it" }), "and completes the rest of a group's name")
grouped = renamed("require('t3code').open('A') vim.cmd('T3Group!')")
check(grouped and grouped.threadId == "A" and grouped.group == vim.NIL, "`:T3Group!` takes it out")

-- Thread panel
local context = lua("return require('t3code.ui.context').buffer()")
click(lua("return _G.where(...)", context, "Child"))
check((lua("return _G.content_name()") or ""):find("[C]", 1, true) ~= nil, "clicking a row in the thread panel does its action")

vim.fn.jobstop(job)
print(failures == 0 and "all passed" or (failures .. " failed"))
vim.cmd(failures == 0 and "qa!" or "cq!")
