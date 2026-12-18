-- Headless checks for the parts that need no server: `nvim -l tests/protocol_spec.lua`
vim.opt.rtp:prepend(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h"))
local ws = require("t3code.ws")
local util = require("t3code.util")
local store = require("t3code.store")

local failures = 0
local function check(name, ok, detail)
  if not ok then
    failures = failures + 1
    print(("FAIL %s %s"):format(name, detail or ""))
  else
    print("ok   " .. name)
  end
end

-- Frames the client writes are masked; decoding them must give the payload back.
for _, size in ipairs({ 0, 5, 125, 126, 300, 65535, 65536, 70000 }) do
  local payload = string.rep("x", size)
  local frame, rest = ws.decode_frame(ws.encode_frame(1, payload))
  check("frame round trip " .. size, frame and frame.payload == payload and frame.opcode == 1 and rest == "")
end

-- A frame split across reads waits for the rest; two frames in one read come out one at a time.
local whole = ws.encode_frame(1, "hello") .. ws.encode_frame(1, "world")
local half = whole:sub(1, 4)
check("partial frame waits", ws.decode_frame(half) == nil)
local first, rest = ws.decode_frame(whole)
local second = ws.decode_frame(rest)
check("two frames in one read", first.payload == "hello" and second.payload == "world")

-- Unmasked server frames (what the server sends) decode too.
local server = string.char(0x81, 0x02) .. "hi"
check("server frame", ws.decode_frame(server).payload == "hi")

check("loopback only", ws.is_loopback("127.0.0.1") and ws.is_loopback("localhost") and not ws.is_loopback("192.168.1.2") and not ws.is_loopback("100.64.0.1"))
check("empty payload encodes as an object", vim.json.encode(vim.empty_dict()) == "{}")
check("uuid shape", util.uuid():match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-4%x%x%x%-[89ab]%x%x%x%-%x+$") ~= nil)

store.apply({ kind = "snapshot", snapshot = {
  snapshotSequence = 3,
  projects = { { id = "p1", title = "T3", workspaceRoot = "/work/t3" } },
  threads = { { id = "a", projectId = "p1", title = "A", updatedAt = "2026-01-01T00:00:00Z" }, { id = "b", projectId = "p1", title = "B", updatedAt = "2026-02-01T00:00:00Z" } },
  archivedThreads = { { id = "c", projectId = "p1", title = "C", updatedAt = "2026-03-01T00:00:00Z" } },
} })
check("store sorts newest first and hides archived", #store.list() == 2 and store.list()[1].id == "b")
store.apply({ kind = "thread.updated", sequence = 4, location = "archive", thread = { id = "b", projectId = "p1", title = "B", updatedAt = "x" } })
check("thread.updated moves to archive", #store.list() == 1 and #store.list({ archived = true }) == 2)
check("project for path", store.project_for_path("/work/t3/apps").id == "p1" and store.project_for_path("/work/t3x") == nil)
store.apply({ kind = "snapshot", resolvedRepositoryIdentityRoots = { "/work/t3" }, snapshot = {
  snapshotSequence = 3,
  projects = { { id = "p1", title = "T3 renamed", workspaceRoot = "/work/t3" } },
  threads = {},
  archivedThreads = {},
} })
check("enrichment snapshot merges projects and keeps threads", store.projects.p1.title == "T3 renamed" and #store.list() == 1 and #store.list({ archived = true }) == 2)
store.apply({ kind = "thread.updated", sequence = 5, location = "active", thread = { id = "sub", projectId = "p1", title = "Sub", updatedAt = "2026-04-01T00:00:00Z", lineage = { parentThreadId = "a", relationshipToParent = "subagent", rootThreadId = "a" } } })
store.apply({ kind = "thread.updated", sequence = 6, location = "active", thread = { id = "fork", projectId = "p1", title = "Fork", updatedAt = "2026-04-02T00:00:00Z", lineage = { parentThreadId = "a", relationshipToParent = "fork", rootThreadId = "a" } } })
check("subagents stay out of thread lists", #store.list() == 2 and #store.list({ all = true }) == 3 and not store.is_listed(store.threads.sub) and store.is_listed(store.threads.fork))
check("a thread's lineage lists its subagents and forks", #store.children("a") == 2)

-- A picked setting shows at once and drops away when the shell reports it.
local t3 = require("t3code")
local thread_model = { instanceId = "claude", model = "haiku" }
store.apply({ kind = "thread.updated", sequence = 5, location = "active", thread = {
  id = "m", projectId = "p1", title = "M", updatedAt = "x", modelSelection = thread_model, runtimeMode = "approval-required",
} })
local chosen = { runtime_mode = "full-access" }
check("a chosen setting overlays the shell", t3.thread_settings("m", chosen).runtime_mode == "full-access" and chosen.runtime_mode ~= nil)
store.apply({ kind = "thread.updated", sequence = 6, location = "active", thread = {
  id = "m", projectId = "p1", title = "M", updatedAt = "x", modelSelection = thread_model, runtimeMode = "full-access",
} })
check("the overlay clears once the shell agrees", t3.thread_settings("m", chosen).runtime_mode == "full-access" and chosen.runtime_mode == nil)
check("interaction mode defaults to chat", t3.thread_settings("m").interaction_mode == "default")

local settings = require("t3code.settings")
check("summary uses the desktop labels", settings.summary({ model = thread_model, runtime_mode = "auto-accept-edits", interaction_mode = "plan" }) == "haiku · Auto-accept edits · Plan")
check("summary escapes % for a winbar", settings.summary({ model = { instanceId = "x", model = "100%" }, runtime_mode = "auto", interaction_mode = "default" }, true) == "100%% · Auto")

-- Effort: shown beside the model, changed on its own, and asked for after picking a model.
do
  local request, pickers = t3.request, require("t3code.pickers")
  local pick, notify = pickers.pick, vim.notify
  local function effort(id, default, extra)
    local options = {}
    for _, level in ipairs({ "low", "medium", "high" }) do
      options[#options + 1] = { id = level, label = level:sub(1, 1):upper() .. level:sub(2), isDefault = level == default or nil }
    end
    vim.list_extend(options, extra or {})
    return { id = id, type = "select", label = "Reasoning", options = options, promptInjectedValues = { "ultrathink" } }
  end
  local fast = { id = "fastMode", type = "boolean", label = "Fast Mode" }
  local function model(slug, descriptors) return { slug = slug, name = slug:upper(), capabilities = { optionDescriptors = descriptors } } end
  t3.request = function(_, _, cb)
    cb(nil, { providers = {
      { instanceId = "claude", enabled = true, installed = true, models = {
        model("opus", { effort("effort", "medium", { { id = "ultrathink", label = "Ultrathink" }, { id = "max", label = "Max" } }), fast }),
        model("sonnet", { effort("effort", "high") }),
        model("haiku", {}),
        model("bare", { effort("effort", nil) }),
      } },
      { instanceId = "codex", enabled = true, installed = true, models = { model("sol", { effort("reasoningEffort", "low") }) } },
    } })
  end
  settings.reset()
  settings.load(function() end)

  --- Answers each picker in turn with the item whose label has `answers[n]`; nil leaves it.
  local function drive(answers, start)
    local shown, got = {}, {}
    pickers.pick = function(opts)
      shown[#shown + 1] = opts
      for _, item in ipairs(opts.items) do
        if answers[#shown] and item.label:find(answers[#shown], 1, true) then return opts.on_select(item.value) end
      end
    end
    start(function(selection) got[#got + 1] = selection end)
    return shown, got
  end
  local opus = { instanceId = "claude", model = "opus", options = { { id = "effort", value = "max" }, { id = "fastMode", value = true } } }
  local function summary(selection) return settings.summary({ model = selection, runtime_mode = "auto", interaction_mode = "default" }) end

  check("the summary shows the chosen effort", summary(opus) == "OPUS · Max · Auto", summary(opus))
  check("the summary shows the model's default effort", summary({ instanceId = "claude", model = "sonnet" }) == "SONNET · High · Auto")
  check("a model without effort shows none", summary({ instanceId = "claude", model = "haiku" }) == "HAIKU · Auto")

  local shown, got = drive({ "High" }, function(cb) settings.pick_effort(opus, cb) end)
  local labels = vim.tbl_map(function(item) return item.label end, shown[1].items)
  check("the effort picker marks the current and default levels, without prompt-only ones",
    vim.deep_equal(labels, { "  Low", "  Medium  (default)", "  High", "● Max" }) and shown[1].items[4].current, vim.inspect(labels))
  check("changing the effort keeps the model and its other options", #got == 1 and vim.deep_equal(got[1], {
    instanceId = "claude", model = "opus", options = { { id = "fastMode", value = true }, { id = "effort", value = "high" } },
  }), vim.inspect(got))
  check("the selection it started from is left alone", opus.options[1].value == "max")

  shown, got = drive({ "SOL", "Medium" }, function(cb) settings.pick_model(opus, cb) end)
  check("picking a model asks for its effort", #shown == 2 and shown[2].title == "Effort for SOL")
  check("another provider's options are not carried over, and the effort follows the model", vim.deep_equal(got, {
    { instanceId = "codex", model = "sol" },
    { instanceId = "codex", model = "sol", options = { { id = "reasoningEffort", value = "medium" } } },
  }), vim.inspect(got))

  shown, got = drive({ "SONNET" }, function(cb)
    settings.pick_model({ instanceId = "claude", model = "opus", options = { { id = "effort", value = "low" }, { id = "fastMode", value = true } } }, cb)
  end)
  check("leaving the effort picker keeps the model, with the options it takes", #shown == 2 and vim.deep_equal(got, {
    { instanceId = "claude", model = "sonnet", options = { { id = "effort", value = "low" } } },
  }), vim.inspect(got))
  shown, got = drive({ "SONNET" }, function(cb) settings.pick_model(opus, cb) end)
  check("an effort the new model lacks falls back to its default", vim.deep_equal(got, { { instanceId = "claude", model = "sonnet" } }))
  shown, got = drive({ "OPUS", "Low" }, function(cb) settings.pick_model(opus, cb) end)
  check("picking the same model only changes the effort", #shown == 2 and #got == 1 and got[1].model == "opus")
  shown, got = drive({ "HAIKU" }, function(cb) settings.pick_model(opus, cb) end)
  check("a model without effort asks nothing more", #shown == 1 and #got == 1)
  shown = drive({ "BARE" }, function(cb) settings.pick_model(opus, cb) end)
  check("a model that reports no default still asks", #shown == 2)

  local told
  vim.notify = function(text) told = text end
  shown = drive({}, function(cb) settings.pick_effort({ instanceId = "claude", model = "haiku" }, cb) end)
  check("changing the effort of a model without levels says so", #shown == 0 and told == "t3code: HAIKU has no effort levels", told)
  t3.request, pickers.pick, vim.notify = request, pick, notify
  settings.reset()
end

-- Revsets: the thread's own server reads them, on this machine or another; the plugin runs no jj.
do
  local request, pickers = t3.request, require("t3code.pickers")
  local pick = pickers.pick
  local jj = require("t3code.jj")
  store.projects.rp = { id = "rp", title = "R", workspaceRoot = "/srv/r", _env = "vps" }
  local thread = { id = "rt", projectId = "rp", title = "R", _env = "vps", worktreePath = "/srv/r-ws" }
  store.threads.rt = thread
  local calls = {}
  t3.request = function(method, params, cb, env)
    calls[#calls + 1] = { method = method, params = params, env = env }
    if method == "review.getDiffPreview" then
      if params.revset == "bad(" then
        return cb({ message = "Error: Failed to parse revset", tag = "VcsRevsetError" })
      elseif params.revset == "none()" then
        return cb(nil, { sources = { { baseRef = vim.NIL, headRef = vim.NIL, files = {}, diff = "" } } })
      end
      return cb(nil, { sources = { { baseRef = "b1", headRef = "h1", files = { { path = "a.lua", additions = 2, deletions = 1 } }, diff = params.metadataOnly and "" or "PATCH" } } })
    elseif method == "vcs.listRefs" then
      return cb(nil, { isRepo = true, refs = { { name = "feat" }, { name = "main", isDefault = true } } })
    elseif method == "review.getBranchCommits" then
      return cb(nil, { commits = { { sha = "0123456789abcdef", subject = "Do it", committedAt = "2026-12-01T00:00:00Z" } } })
    end
    cb({ message = "unexpected " .. method })
  end

  local got
  jj.diff(thread, "trunk()..@", nil, function(result) got = result end)
  check("a revset is read by the thread's server, in its checkout there, files only",
    calls[1].method == "review.getDiffPreview" and calls[1].env == "vps"
      and vim.deep_equal(calls[1].params, { cwd = "/srv/r-ws", revset = "trunk()..@", metadataOnly = true })
      and got.base == "b1" and got.head == "h1" and got.files[1].path == "a.lua", vim.inspect(calls[1]))
  jj.diff(thread, "@", { patch = true }, function(result) got = result end)
  check("and with its patch when asked", calls[2].params.metadataOnly == nil and got.diff == "PATCH")
  jj.diff(thread, "none()", nil, function(result) got = result end)
  check("a revset that selects nothing has no base", got and got.base == nil and #got.files == 0)
  local err
  jj.diff(thread, "bad(", nil, function(result, e) got, err = result, e end)
  check("jj's complaint comes back as the error", got == nil and err == "Error: Failed to parse revset")

  local shown = {}
  pickers.pick = function(opts) shown[#shown + 1] = opts end
  calls = {}
  thread.vcsScope = { kind = "jj", revset = "bad(" }
  jj.choose_revset("rt")
  local labels = vim.tbl_map(function(item) return vim.trim(item.label:gsub("%s+", " ")) end, shown[1].items)
  check("the revset picker offers the current one, ready-made ones, a commit, text, or none", vim.deep_equal(labels, {
    "Current bad(", "@ Working copy change", "trunk()..@ Everything since trunk", "mine() & ~::trunk() My changes not yet on trunk",
    "From a commit on this branch…", "Ask the agent to choose…", "Type a revset…", "Clear the revset",
  }), vim.inspect(labels))
  check("each previewed with the files it changes, or why it cannot be shown",
    shown[1].items[2].preview:find("- `a.lua` +2 −1", 1, true) and shown[1].items[1].preview:find("Failed to parse revset", 1, true), shown[1].items[1].preview)
  check("every preview came from the server", #calls == 4 and vim.iter(calls):all(function(c) return c.method == "review.getDiffPreview" and c.env == "vps" end))
  calls = {}
  shown[1].on_select({ recent = true })
  check("a stack starts at a commit on the branch, counted from the default branch", calls[2] and calls[2].method == "review.getBranchCommits"
    and calls[2].params.baseRef == "main" and shown[2] and shown[2].items[1].value == "0123456789ab::@", vim.inspect(calls))
  local dispatch, sent = t3.dispatch, nil
  t3.dispatch = function(command, cb) sent = command cb(nil, {}) end
  shown[1].on_select({ ask = true })
  check("asking the agent queues the desktop's prompt in the thread", sent and sent.type == "message.dispatch" and sent.threadId == "rt"
    and sent.text == jj.AGENT_PROMPT and sent.dispatchMode.type == "queue_after_active" and sent.text:find("t3_thread_revset", 1, true), vim.inspect(sent))
  t3.request, pickers.pick, t3.dispatch = request, pick, dispatch
  store.threads.rt, store.projects.rp = nil, nil
end

-- A file opened from T3 Code gets its own repository's root as the tab's directory.
local repo = vim.fn.tempname()
vim.fn.mkdir(repo .. "/.git", "p")
vim.fn.mkdir(repo .. "/src/deep", "p")
vim.fn.writefile({ "x" }, repo .. "/src/deep/f.lua")
check("repo root of a nested file", util.repo_root(repo .. "/src/deep/f.lua") == repo)
local start_tab = vim.api.nvim_get_current_tabpage()
util.open_file(repo .. "/src/deep/f.lua")
check("open_file sets the new tab's directory", vim.fn.getcwd(-1, 0) == vim.uv.fs_realpath(repo) and vim.api.nvim_get_current_tabpage() ~= start_tab)
vim.cmd("tabclose")
check("the tab it was opened from keeps its directory", vim.fn.getcwd(-1, 0) ~= vim.uv.fs_realpath(repo))

-- The sidebar places each thread in one section, in the desktop's precedence order.
local sidebar = require("t3code.ui.sidebar")
local now = 1780315200 -- 2026-06-01T12:00:00Z
local function iso(offset_seconds)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", now + offset_seconds)
end
local function thread(id, fields)
  return vim.tbl_extend("force", { id = id, status = "idle", settledOverride = vim.NIL }, fields or {})
end
local placed = sidebar.sections({
  thread("snoozed", { snoozedUntil = iso(3600), pinnedAt = "2026-01-01T00:00:00Z" }),
  thread("woke", { snoozedUntil = iso(-60) }),
  thread("raised-hand", { snoozedUntil = iso(3600), pendingRuntimeRequest = { kind = "approval" } }),
  thread("settled", { settledOverride = "settled", activeRunId = "r" }),
  thread("pinned", { pinnedAt = "2026-01-01T00:00:00Z", activeRunId = "r" }),
  thread("working", { activeRunId = "r" }),
  thread("asking", { activeRunId = "r", pendingRuntimeRequest = { kind = "approval" } }),
  thread("idle"),
}, now)
local function ids(list)
  return table.concat(vim.tbl_map(function(t) return t.id end, list), ",")
end
check("snoozed wins over pinned", ids(placed.snoozed) == "snoozed")
check("settled and pinned hold running threads", ids(placed.settled) == "settled" and ids(placed.pinned) == "pinned")
check("working excludes threads waiting on you", ids(placed.working) == "working")
check("woke, raised-hand, asking and idle stay in the main list", ids(placed.active) == "woke,raised-hand,asking,idle")

-- Working is ordered by the last send, so a thread's streaming updates never move it.
do
  local working = sidebar.sections({
    thread("streaming", { activeRunId = "r", createdAt = "2026-05-01T00:00:00Z", updatedAt = "2026-05-01T00:59:00Z",
      latestUserAuthoredMessageAt = "2026-05-01T00:10:00Z" }),
    thread("sent-later", { activeRunId = "r", createdAt = "2026-05-01T00:00:00Z", updatedAt = "2026-05-01T00:30:00Z",
      latestUserAuthoredMessageAt = "2026-05-01T00:20:00Z", latestRunRequestedAt = "2026-05-01T00:05:00Z" }),
    thread("run-only", { activeRunId = "r", createdAt = "2026-05-01T00:00:00Z", latestRunRequestedAt = "2026-05-01T00:15:00Z" }),
    thread("b-tie", { activeRunId = "r", createdAt = "2026-05-01T00:01:00Z" }),
    thread("a-tie", { activeRunId = "r", createdAt = "2026-05-01T00:01:00Z" }),
  }, now).working
  check("working lists the last sent first, ties by id", ids(working) == "sent-later,run-only,streaming,a-tie,b-tie", ids(working))
end

-- Thread groups: one heading's worth of threads stays together, and reads as none while the setting is off.
do
  local groups = require("t3code.groups")
  local ship, other = { id = "g1", name = "Ship" }, { id = "g2", name = "other" }
  local function at(minute) return ("2026-05-01T00:%02d:00Z"):format(minute) end
  local list = {
    thread("loose", { createdAt = at(50) }),
    thread("ship2", { createdAt = at(20), group = ship, activeRunId = "r" }),
    thread("other1", { createdAt = at(10), group = other }),
    thread("ship1", { createdAt = at(5), group = ship }),
    thread("other-old", { createdAt = at(1), group = other, settledOverride = "settled", settledAt = at(30) }),
    thread("old", { createdAt = at(2), settledOverride = "settled", settledAt = at(20) }),
    thread("other-older", { createdAt = at(3), group = other, settledOverride = "settled", settledAt = at(10) }),
  }
  local off = sidebar.sections(list, now)
  check("with the setting off groups change nothing", ids(off.active) == "loose,other1,ship1" and ids(off.working) == "ship2")
  store.set_groups("local", true)
  local on = sidebar.sections(list, now)
  check("groups list first, the newest on top, members oldest first, running ones too", ids(on.active) == "ship1,ship2,other1,loose" and #on.working == 0, ids(on.active))
  check("a settled group gathers at its latest member", ids(on.settled) == "other-old,other-older,old", ids(on.settled))
  list[2].pinnedAt = at(40)
  on = sidebar.sections(list, now)
  check("a pinned member brings its group's open threads into Pinned", ids(on.pinned) == "ship2,ship1" and ids(on.active) == "other1,loose", ids(on.pinned))

  check("a typed name is trimmed and loses control characters", groups.clean_name("  a\tb ") == "a b" and groups.clean_name(" \n ") == nil)
  check("a long name is cut to 80 UTF-16 units between characters", groups.clean_name(("🚀"):rep(50)) == ("🚀"):rep(40) and #groups.clean_name(("x"):rep(99)) == 80)

  local sent, dispatch = {}, t3.dispatch
  t3.dispatch = function(command) sent[#sent + 1] = command end
  for _, t in ipairs(list) do store.threads[t.id] = t end
  store.threads.loose._env, store.threads.sub._env = "local", "local"
  check("the groups to join are listed by name", vim.deep_equal(groups.listed(), { other, ship }))
  groups.join("loose", "SHIP")
  check("a listed group's name joins it", #sent == 1 and sent[1].type == "thread.group.set" and sent[1].group.id == "g1" and sent[1].expectedGroup == vim.NIL, vim.inspect(sent))
  groups.join("ship1", "Ship")
  check("joining the group a thread is in sends nothing", #sent == 1)
  store.threads.other1.settledOverride = "settled"
  groups.join("loose", "other")
  check("a settled group's name makes a new group", #groups.listed() == 1 and sent[2].group.name == "other" and sent[2].group.id ~= "g2")
  groups.leave("ship1")
  check("leaving sends null and the group it expects", vim.json.encode(sent[3].group) == "null" and sent[3].expectedGroup.id == "g1")
  local notify = vim.notify
  vim.notify = function() end
  groups.join("sub", "Ship")
  store.set_groups("local", false)
  groups.join("loose", "Ship")
  vim.notify = notify
  check("a subagent, or a machine with groups off, is refused", #sent == 3)
  t3.dispatch = dispatch
end

-- Remote environments: addresses, pairing links, and records that remember where they came from.
local envs = require("t3code.envs")
local parsed = envs.parse_origin("https://box.tailnet.ts.net/pair#token=abc")
check("https defaults to 443 and drops the path", parsed and parsed.origin == "https://box.tailnet.ts.net" and parsed.port == 443 and parsed.secure)
parsed = envs.parse_origin("http://192.168.1.20:3773")
check("http keeps its port and is not secure", parsed and parsed.origin == "http://192.168.1.20:3773" and not parsed.secure)
parsed = envs.parse_origin("http://[::1]:4000/x")
check("a bracketed IPv6 host parses", parsed and parsed.host == "::1" and parsed.port == 4000 and parsed.origin == "http://[::1]:4000")
check("a bare host is refused", envs.parse_origin("box.local:3773") == nil)
local link = envs.parse_link("https://box.example.com/pair#token=a%2Fb")
check("a pairing link yields origin and decoded token", link and link.origin == "https://box.example.com" and link.token == "a/b")
link = envs.parse_link("http://10.0.0.5:3773 CODE123")
check("an address and a code work too", link and link.origin == "http://10.0.0.5:3773" and link.token == "CODE123")
check("a link with no token is refused", select(2, envs.parse_link("https://box.example.com/pair")) ~= nil)

store.reset()
store.apply({ kind = "snapshot", snapshot = { projects = { { id = "lp", title = "L", workspaceRoot = "/work/app" } }, threads = { { id = "lt", projectId = "lp", title = "Local", updatedAt = "2026-05-01T00:00:00Z" } } } })
store.apply({ kind = "snapshot", snapshot = { projects = { { id = "rp", title = "R", workspaceRoot = "/work/app/sub" } }, threads = { { id = "rt", projectId = "rp", title = "Remote", updatedAt = "2026-05-02T00:00:00Z" } } } }, "box")
check("records are tagged with their environment", store.threads.lt._env == "local" and store.threads.rt._env == "box" and store.projects.rp._env == "box")
check("a remote thread has no checkout here", store.checkout(store.threads.rt) == nil and store.checkout(store.threads.lt) == "/work/app")
check("a path belongs to a local project only", store.project_for_path("/work/app/sub/x.lua").id == "lp")
store.apply({ kind = "snapshot", snapshot = { projects = {}, threads = {} } }, "box")
check("a new snapshot replaces only its own environment", store.threads.rt == nil and store.threads.lt ~= nil and store.projects.lp ~= nil)
store.apply({ kind = "thread.updated", thread = { id = "rt2", projectId = "rp", title = "Again" } }, "box")
store.reset("box")
check("resetting an environment leaves the others", store.threads.rt2 == nil and store.threads.lt ~= nil)
store.reset()

-- The archive: the stream only removes a thread you archive; `load_archived` reads it back.
do
  local t3 = require("t3code")
  local request, list = t3.request, envs.list
  envs.list = function() return { { id = "local", label = "here" } } end
  t3.request = function(method, _, cb)
    assert(method == "orchestration.getArchivedShellSnapshot")
    cb(nil, { projects = {}, threads = { { id = "gone", projectId = "lp", title = "Archived", updatedAt = "2026-05-03T00:00:00Z" } } })
  end
  store.apply({ kind = "snapshot", snapshot = { projects = {}, archivedThreads = {}, threads = { { id = "gone", projectId = "lp", title = "Archived" } } } })
  store.apply({ kind = "thread.removed", location = "active", threadId = "gone" }) -- what archiving sends
  check("archiving drops the thread from the live list", store.threads.gone == nil)
  local loaded = false
  store.load_archived(function() loaded = true end)
  check("load_archived reads the archive", loaded and store.threads.gone and store.threads.gone.archived == true and #store.list({ archived = true }) == 1)
  store.apply({ kind = "snapshot", snapshot = { projects = {}, archivedThreads = {}, threads = {} } })
  check("a fresh snapshot keeps what the archive call loaded", store.threads.gone ~= nil)
  store.apply({ kind = "thread.updated", location = "active", thread = { id = "gone", projectId = "lp", title = "Archived" } })
  check("unarchiving makes it a live thread again", not store.threads.gone.archived and #store.list() == 1)
  t3.request, envs.list = request, list
  store.reset()
end

vim.cmd(failures == 0 and "qa!" or "cq!")
