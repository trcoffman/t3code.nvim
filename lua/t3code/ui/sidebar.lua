-- The T3 Code sidebar: projects, each with its threads, kept current by the shell stream.
local store = require("t3code.store")
local util = require("t3code.util")
local pickers = require("t3code.pickers")
local filter = require("t3code.ui.filter")
local groups = require("t3code.groups")

local M = {}

local ns = vim.api.nvim_create_namespace("t3code.sidebar")
local BAR = "▌"

--- The open thread's rows: a background across the sidebar, an accent bar at the left edge, and a
--- bold title, all taken from the colorscheme and set as defaults, so a `:highlight` of your own wins.
local function define_highlights()
  local function attr(names, key)
    for _, name in ipairs(names) do
      local hl = vim.api.nvim_get_hl(0, { name = name, link = false })
      if hl[key] then
        return hl[key]
      end
    end
  end
  local bg = attr({ "Visual", "PmenuSel", "CursorLine" }, "bg")
  local accent = attr({ "Special", "Function", "DiagnosticInfo" }, "fg")
  local title = attr({ "Title", "Normal" }, "fg")
  if bg then
    vim.api.nvim_set_hl(0, "T3SidebarCurrent", { default = true, bg = bg })
  else
    vim.api.nvim_set_hl(0, "T3SidebarCurrent", { default = true, link = "Visual" })
  end
  vim.api.nvim_set_hl(0, "T3SidebarCurrentBar", { default = true, fg = accent, bg = bg, bold = true })
  vim.api.nvim_set_hl(0, "T3SidebarCurrentTitle", { default = true, fg = title, bg = bg, bold = true })
end
define_highlights()
vim.api.nvim_create_autocmd("ColorScheme", {
  group = vim.api.nvim_create_augroup("t3code.sidebar.highlights", {}),
  callback = define_highlights,
})
local WIDTH = 42
local THREADS_PER_SECTION = 15
local RENDER_MS = 80

local PR_HL = {
  open = "DiagnosticOk",
  merged = "Special",
  closed = "DiagnosticError",
  draft = "Comment",
}

local STATUS_HL = {
  running = "DiagnosticInfo",
  starting = "DiagnosticInfo",
  preparing = "DiagnosticInfo",
  queued = "Comment",
  waiting = "DiagnosticWarn",
  failed = "DiagnosticError",
  completed = "DiagnosticOk",
  interrupted = "Comment",
  cancelled = "Comment",
  idle = "Comment",
}

--- The desktop sidebar's order: Pinned, the main list, then Working, Snoozed, and Settled shelves.
local SECTIONS = {
  { id = "pinned", title = "Pinned", hl = "Special" },
  { id = "active", title = "Threads", hl = "Directory", always = true },
  { id = "working", title = "Working", hl = "DiagnosticInfo" },
  { id = "snoozed", title = "Snoozed", hl = "Comment", collapsed = true },
  { id = "settled", title = "Settled", hl = "Comment", collapsed = true, always = true },
}

local function parse_time(value)
  if type(value) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, sec = value:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return nil
  end
  -- Days since the epoch from the civil date, so no timezone or DST is involved.
  y, mo = tonumber(y), tonumber(mo)
  if mo <= 2 then
    y = y - 1
  end
  local era = math.floor(y / 400)
  local yoe = y - era * 400
  local doy = math.floor((153 * (mo + (mo > 2 and -3 or 9)) + 2) / 5) + tonumber(d) - 1
  local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
  local days = era * 146097 + doe - 719468
  return days * 86400 + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(sec)
end

--- Whether the server counts the thread as working: a run is under way and nothing is waiting on you.
---@param thread table
local function is_working(thread)
  if thread.pendingRuntimeRequest ~= nil then
    return false
  end
  return thread.activeRunId ~= nil
    or thread.activityRunStatus ~= nil
    or thread.status == "running"
    or thread.status == "starting"
    or thread.status == "preparing"
end

--- Which section a thread belongs to: snoozed, then settled, then pinned, then working, else main.
--- A grouped thread stays with its group while it works, so it never waits in Working.
---@param thread table
---@param now integer
local function section_of(thread, now)
  local wake = parse_time(thread.snoozedUntil)
  -- A snoozed thread that needs you (an approval or question) wakes early.
  if wake and wake > now and thread.pendingRuntimeRequest == nil then
    return "snoozed"
  end
  if thread.settledOverride == "settled" then
    return "settled"
  end
  if thread.pinnedAt ~= nil then
    return "pinned"
  end
  return is_working(thread) and not groups.of(thread) and "working" or "active"
end

M.section_of = section_of
M.is_working = is_working

--- Sorts live threads into the sidebar's sections.
---@param threads table[] newest first
---@param now integer
---@return table<string, table[]>
function M.sections(threads, now)
  local out = { pinned = {}, active = {}, working = {}, snoozed = {}, settled = {} }
  for _, thread in ipairs(threads) do
    local list = out[section_of(thread, now)]
    list[#list + 1] = thread
  end
  table.sort(out.pinned, function(a, b)
    local ka, kb = a.pinOrderKey, b.pinOrderKey
    if ka and kb and ka ~= kb then
      return ka < kb
    end
    return (a.pinnedAt or "") > (b.pinnedAt or "")
  end)
  -- Working holds still while its threads stream: the desktop orders it by when you last sent, newest
  -- first, not by the last update, which every event of a run moves.
  local sent = {}
  for _, thread in ipairs(out.working) do
    local authored = thread.latestUserAuthoredMessageAt
    if authored == nil then
      authored = thread.latestRunRequestedAt
    end
    sent[thread] = math.max(parse_time(thread.createdAt) or 0, parse_time(authored) or 0)
  end
  table.sort(out.working, function(a, b)
    if sent[a] ~= sent[b] then
      return sent[a] > sent[b]
    end
    if a.id ~= b.id then
      return a.id < b.id
    end
    return (a._env or "") < (b._env or "")
  end)
  table.sort(out.snoozed, function(a, b)
    return (a.snoozedUntil or "") < (b.snoozedUntil or "")
  end)
  table.sort(out.settled, function(a, b)
    return (a.settledAt or a.updatedAt or "") > (b.settledAt or b.updatedAt or "")
  end)
  groups.arrange(out, threads)
  return out
end

---@class t3code.SidebarState
---@field buf integer|nil
---@field nodes table[]  line index -> { kind, id }
---@field collapsed table<string, boolean>
---@field expanded_all table<string, boolean>
---@field toggled_groups table<string, boolean> groups not as their section starts them, by `group_key`
---@field timer uv.uv_timer_t|nil
---@field width integer|nil the sidebar window's width at the last render
local state = { nodes = {}, collapsed = {}, expanded_all = {}, toggled_groups = {} }
-- The width the user last resized the sidebar to; WIDTH until they do.
local chosen_width = WIDTH
local user_sized = false -- once dragged, the sidebar keeps that width instead of growing to fit
local fitted ---@type integer|nil the width the layout last gave it, which is no one's choice
local wanted = WIDTH ---@type integer the width its lines need to show in full, at the last render
local subscribed = false

--- Snoozed and Settled hold threads set aside, so their groups start folded.
local function groups_start_folded(section)
  return section == "snoozed" or section == "settled"
end

--- A group is never in both Pinned and Threads, so one key keeps its fold as it is pinned; folding it
--- in Snoozed or Settled says nothing about the same group above.
local function group_key(section, id)
  return groups_start_folded(section) and section .. ":" .. id or id
end

local function group_collapsed(section, id)
  return (state.toggled_groups[group_key(section, id)] or false) ~= groups_start_folded(section)
end

local function valid()
  return state.buf and vim.api.nvim_buf_is_valid(state.buf)
end

local function render()
  if not valid() then
    return
  end
  -- Lines fill the window the sidebar is shown in, so widening it shows more of each title.
  local win = vim.fn.bufwinid(state.buf)
  state.width = win ~= -1 and vim.api.nvim_win_get_width(win) or nil
  local cols = win ~= -1 and state.width - vim.fn.getwininfo(win)[1].textoff or chosen_width
  local lines, marks, nodes = {}, {}, {}
  local open_id = require("t3code.ui.thread").shown_thread_id()
  local current_rows = {} ---@type table<integer, "row"|"bar"|"end"> 0-based: the open thread's rows, or a fold hiding it
  -- The widest a line would be uncut: the layout widens the sidebar to it when the screen has room.
  local need = WIDTH
  local function needs(columns)
    need = math.max(need, columns)
  end
  local function add(text, node, hls)
    lines[#lines + 1] = text
    nodes[#lines] = node
    for _, hl in ipairs(hls or {}) do
      marks[#marks + 1] = { #lines - 1, hl[1], hl[2], hl[3] }
    end
  end

  -- Only an environment that is not simply connected is worth a word in the header.
  local t3 = require("t3code")
  local notes = {}
  for _, env in ipairs(require("t3code.envs").list()) do
    local status = t3.status(env.id)
    if status ~= "connected" and (env.is_local or status ~= "idle") then
      notes[#notes + 1] = env.is_local and status or ("%s: %s"):format(env.label, status)
    end
  end
  add(("T3 Code  %s"):format(#notes > 0 and "(" .. table.concat(notes, ", ") .. ")" or ""), { kind = "header" }, { { 0, -1, "Title" } })
  local summary = filter.summary()
  if summary then
    local text = "Showing " .. summary
    needs(vim.fn.strdisplaywidth(text) + 1)
    if vim.fn.strdisplaywidth(text) > cols - 1 then
      text = vim.fn.strcharpart(text, 0, cols - 2) .. "…"
    end
    add(text, { kind = "filter" }, { { 0, #"Showing", "Comment" }, { #"Showing", -1, "WarningMsg" } })
  end
  add("", { kind = "none" })

  local listed = vim.tbl_filter(filter.matches, store.list())
  local sections = M.sections(listed, os.time())
  -- A tag that every row would share says nothing.
  local multiple_projects = vim.tbl_count(store.projects) > 1 and not filter.only_project()
  local only_env = filter.only_env()
  --- A thread's two lines, set in under its group's heading when it has one.
  ---@param thread table
  ---@param group_id string|nil
  local function add_thread(thread, group_id)
    local indent = group_id and "  " or ""
    local icon = pickers.STATUS_ICON[thread.status] or "·"
    local title = thread.title:gsub("%s+", " ")
    local room = cols - 5 - #indent
    needs(vim.fn.strdisplaywidth(title) + 5 + #indent)
    if vim.fn.strdisplaywidth(title) > room then
      title = vim.fn.strcharpart(title, 0, room - 1) .. "…"
    end
    local node = { kind = "thread", id = thread.id, group = group_id }
    local is_open = thread.id == open_id
    local first_hls = { { 0, #indent + 2 + #icon, STATUS_HL[thread.status] or "Comment" } }
    if is_open then
      first_hls[2] = { #indent + 2 + #icon + 1, -1, "T3SidebarCurrentTitle" }
    end
    add(("%s  %s %s"):format(indent, icon, title), node, first_hls)
    if is_open then
      current_rows[#lines - 1] = "row"
    end
    -- The second line: what it needs from you, its pull requests, its project, and its age.
    local segments = {}
    if thread.pendingRuntimeRequest ~= nil then
      segments[#segments + 1] = { "needs you", "DiagnosticWarn" }
    end
    local forge = require("t3code.forge")
    local prs = forge.links(thread)
    if #prs > 0 then
      -- GitHub pull requests read " #12", GitLab merge requests "󰮠 !12".
      local text = {}
      for i = 1, math.min(#prs, 2) do
        text[#text + 1] = forge.ref(prs[i])
      end
      if #prs > 2 then
        text[#text + 1] = ("+%d"):format(#prs - 2)
      end
      local icon = forge.kind(prs[1]) == "gitlab" and forge.GITLAB_ICON or ""
      local snapshot = prs[1].snapshot
      local state = snapshot and (snapshot.isDraft and "draft" or snapshot.state)
      segments[#segments + 1] = { icon .. " " .. table.concat(text, " "), PR_HL[state] or "Comment" }
    end
    if not store.is_local(thread) and thread._env ~= only_env then
      segments[#segments + 1] = { require("t3code.envs").label(thread._env), "Special" }
    end
    if multiple_projects then
      segments[#segments + 1] = { (store.projects[thread.projectId] or {}).title or "No project", "Comment" }
    end
    segments[#segments + 1] = { util.ago(thread.updatedAt), "Comment" }
    local meta, hls = indent .. "    ", { { 0, -1, "Comment" } }
    for i, segment in ipairs(segments) do
      if i > 1 then
        meta = meta .. " · "
      end
      hls[#hls + 1] = { #meta, #meta + #segment[1], segment[2] }
      meta = meta .. segment[1]
    end
    needs(vim.fn.strdisplaywidth(meta) + 1)
    if vim.fn.strdisplaywidth(meta) > cols - 1 then
      meta = vim.fn.strcharpart(meta, 0, cols - 2) .. "…"
    end
    add(meta, vim.tbl_extend("force", node, { meta = true }), hls)
    if is_open then
      current_rows[#lines - 1] = "row"
    end
  end

  --- A group's heading: how many threads it lists here and, folded, what the most urgent one needs.
  ---@param group t3code.ThreadGroup
  ---@param section string
  ---@param members table[]
  ---@param folded boolean
  local function add_heading(group, section, members, folded)
    local count = ("  %d"):format(#members)
    local urgent, urgent_hl
    if folded then
      urgent, urgent_hl = groups.urgent(members)
    end
    local note = urgent and " · " .. urgent or ""
    local name = group.name
    local room = cols - 5 - vim.fn.strdisplaywidth(count .. note)
    needs(vim.fn.strdisplaywidth(name .. count .. note) + 5)
    if vim.fn.strdisplaywidth(name) > room then
      name = vim.fn.strcharpart(name, 0, math.max(0, room - 1)) .. "…"
    end
    local text = ("  %s %s"):format(folded and "▸" or "▾", name)
    add(text .. count .. note, {
      kind = "group",
      id = group.id,
      section = section,
      members = vim.tbl_map(function(thread) return thread.id end, members),
    }, {
      { 0, #text, "Identifier" },
      { #text, -1, "Comment" },
      urgent and { #text + #count + #" · ", -1, urgent_hl } or nil,
    })
    -- Folded, the group hides the open thread: its heading carries the mark instead.
    if folded and vim.iter(members):any(function(thread) return thread.id == open_id end) then
      current_rows[#lines - 1] = "bar"
    end
  end

  local any = false
  for _, section in ipairs(SECTIONS) do
    local threads = sections[section.id]
    -- Pinned and Working appear only when they have something; the rest always show.
    if #threads > 0 or section.always then
      any = any or #threads > 0
      local collapsed = state.collapsed[section.id]
      if collapsed == nil then
        collapsed = section.collapsed or false
      end
      add(
        ("%s %s  %d"):format(collapsed and "▸" or "▾", section.title, #threads),
        { kind = "section", id = section.id },
        { { 0, -1, section.hl } }
      )
      if collapsed and vim.iter(threads):any(function(thread) return thread.id == open_id end) then
        current_rows[#lines - 1] = "end"
      end
      if not collapsed then
        -- What a page counts is rows: a thread, or a folded group with all it holds.
        local limit = state.expanded_all[section.id] and math.huge or THREADS_PER_SECTION
        local rows_shown, hidden, rows_total = 0, 0, 0
        local i = 1
        while i <= #threads do
          local group = groups.of(threads[i])
          local members = { threads[i] }
          -- `sections` put a group's threads side by side.
          while group and threads[i + #members] and (groups.of(threads[i + #members]) or {}).id == group.id do
            members[#members + 1] = threads[i + #members]
          end
          i = i + #members
          local folded = group ~= nil and group_collapsed(section.id, group.id)
          local room = limit - rows_shown
          if group and room > 0 then
            add_heading(group, section.id, members, folded)
          end
          local take = math.min(folded and 1 or #members, room)
          if not folded then
            for n = 1, take do
              add_thread(members[n], group and group.id)
            end
          end
          rows_shown = rows_shown + take
          rows_total = rows_total + (folded and 1 or #members)
          hidden = hidden + (folded and (take == 0 and #members or 0) or #members - take)
        end
        if hidden > 0 then
          add(("    … %d more"):format(hidden), { kind = "more", id = section.id }, { { 0, -1, "Comment" } })
        elseif rows_total > THREADS_PER_SECTION then
          add("    ▴ show fewer", { kind = "fewer", id = section.id }, { { 0, -1, "Comment" } })
        end
      end
    end
  end

  if not any then
    local empty = not store.synced and "Connecting…"
      or filter.active() and #store.list() > 0 and "No threads match. F shows all."
      or "No threads yet."
    add(empty, { kind = "none" }, { { 0, -1, "Comment" } })
  end

  vim.bo[state.buf].modifiable = true
  vim.api.nvim_buf_set_lines(state.buf, 0, -1, false, lines)
  vim.bo[state.buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(state.buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    local row, from, to, group = mark[1], mark[2], mark[3], mark[4]
    -- A line may have been truncated after its ranges were worked out.
    local width = #lines[row + 1]
    to = to == -1 and width or math.min(to, width)
    if from <= to then
      vim.api.nvim_buf_set_extmark(state.buf, ns, row, from, { end_col = to, hl_group = group })
    end
  end
  for row, how in pairs(current_rows) do
    vim.api.nvim_buf_set_extmark(state.buf, ns, row, 0, {
      line_hl_group = how == "row" and "T3SidebarCurrent" or nil,
      -- A thread's rows and a group's heading start with a space, so the bar covers nothing; a
      -- section's heading starts with its arrow, so it says so at the end instead.
      virt_text = how == "end" and { { " " .. BAR .. "open", "T3SidebarCurrentBar" } } or { { BAR, "T3SidebarCurrentBar" } },
      virt_text_pos = how == "end" and "eol" or "overlay",
      priority = 200,
    })
  end
  state.nodes = nodes
  if need ~= wanted then
    wanted = need
    require("t3code.ui.layout").refit_soon()
  end
end

--- Redraws now: the open thread changed, and the mark should move with it.
function M.refresh()
  render()
end

local function schedule_render()
  if state.timer or not valid() then
    return
  end
  local timer = assert(vim.uv.new_timer())
  state.timer = timer
  timer:start(
    RENDER_MS,
    0,
    vim.schedule_wrap(function()
      timer:close()
      state.timer = nil
      render()
    end)
  )
end

--- Keymaps run in the sidebar window, so the cursor is the current window's.
local function node_at_cursor()
  return state.nodes[vim.api.nvim_win_get_cursor(0)[1]]
end

local function set_keymaps(buf)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "T3: " .. desc })
  end
  local function section_collapsed(id)
    local collapsed = state.collapsed[id]
    if collapsed == nil then
      local section = vim.iter(SECTIONS):find(function(x) return x.id == id end)
      collapsed = section and section.collapsed or false
    end
    return collapsed
  end
  local function set_collapsed(id, collapsed)
    state.collapsed[id] = collapsed
    if collapsed then
      state.expanded_all[id] = nil -- reopening shows the first page again
    end
    render()
  end
  local function toggle_group(node)
    local key = group_key(node.section, node.id)
    state.toggled_groups[key] = not state.toggled_groups[key] or nil
    render()
  end
  local function activate()
    local node = node_at_cursor()
    if not node then
      return
    end
    if node.kind == "thread" then
      require("t3code").open(node.id)
    elseif node.kind == "filter" then
      filter.pick_projects()
    elseif node.kind == "section" then
      set_collapsed(node.id, not section_collapsed(node.id))
    elseif node.kind == "group" then
      toggle_group(node)
    elseif node.kind == "more" then
      state.expanded_all[node.id] = true
      render()
    elseif node.kind == "fewer" then
      state.expanded_all[node.id] = nil
      render()
      -- The row it was on is gone; land on the "… more" that replaced it.
      for line, other in pairs(state.nodes) do
        if other.kind == "more" and other.id == node.id then
          vim.api.nvim_win_set_cursor(0, { line, 0 })
          break
        end
      end
    end
  end
  -- As in a file tree: `l` opens a closed section or group (then steps into it) or a thread, `h`
  -- closes it or, from a row inside one, goes up to its header.
  local function expand()
    local node = node_at_cursor()
    if node and node.kind == "section" and section_collapsed(node.id) then
      set_collapsed(node.id, false)
    elseif node and (node.kind == "section" or node.kind == "group" and not group_collapsed(node.section, node.id)) then
      vim.cmd("normal! j")
    else
      activate()
    end
  end
  local function collapse()
    local node = node_at_cursor()
    if not node then
      return
    end
    if node.kind == "section" then
      if not section_collapsed(node.id) then
        set_collapsed(node.id, true)
      end
      return
    end
    if node.kind == "group" and not group_collapsed(node.section, node.id) then
      return toggle_group(node)
    end
    local row = vim.api.nvim_win_get_cursor(0)[1]
    local parent = node.group and "group" or "section"
    for line = row - 1, 1, -1 do
      if state.nodes[line] and state.nodes[line].kind == parent then
        return vim.api.nvim_win_set_cursor(0, { line, 0 })
      end
    end
  end
  -- A thread takes two lines; j and k move between threads, not lines.
  local function step(direction)
    return function()
      for _ = 1, vim.v.count1 do
        local row = vim.api.nvim_win_get_cursor(0)[1]
        local target = row + direction
        while state.nodes[target] and state.nodes[target].meta do
          target = target + direction
        end
        if not state.nodes[target] then
          break
        end
        vim.api.nvim_win_set_cursor(0, { target, 0 })
      end
    end
  end
  map("j", step(1), "next row")
  map("k", step(-1), "previous row")
  map("l", expand, "open section, group or thread")
  map("h", collapse, "close section or group / go to its header")
  map("<CR>", activate, "open thread / fold section or group")
  map("o", activate, "open thread / fold section or group")
  local function heading_at_cursor()
    local node = node_at_cursor()
    return node and node.kind == "group" and node or nil
  end
  -- The thread's project under the cursor, else the one project the sidebar is filtered to.
  local function project_at_cursor()
    local node = node_at_cursor()
    if node and node.kind == "thread" then
      return store.projects[store.threads[node.id].projectId]
    end
    return filter.only_project()
  end
  map("n", function()
    local heading = heading_at_cursor()
    if heading then
      return groups.new_thread(heading.id)
    end
    require("t3code").new_thread(project_at_cursor())
  end, "new thread (this project first; on a group, in it)")
  map("/", function()
    require("t3code").search()
  end, "search threads")
  map("fp", filter.pick_projects, "filter by project")
  map("fe", filter.pick_envs, "filter by environment")
  map("F", filter.clear, "clear the filters")
  map("R", render, "redraw")
  map("gp", function()
    local node = node_at_cursor()
    if node and node.kind == "thread" then
      require("t3code.forge").open_pr(node.id)
    end
  end, "open the thread's pull/merge request (octo.nvim / gitlab.nvim)")
  require("t3code.organize").map(buf, function()
    local node = node_at_cursor()
    return node and node.kind == "thread" and node.id or nil
  end, heading_at_cursor)
  map("q", function()
    require("t3code.ui.layout").close()
  end, "close the T3 Code tab")

  -- A click acts as <CR> on the row; the click has already put the cursor there.
  local mouse = require("t3code.ui.mouse")
  mouse.on_click(buf, function(at)
    if at.below == 0 and state.nodes[at.line] then
      activate()
    end
  end)
  mouse.menu(buf, function()
    local at = mouse.target()
    local node = at and at.below == 0 and state.nodes[at.line]
    local thread = node and node.kind == "thread" and store.threads[node.id]
    local items = {}
    if thread then
      local organize = require("t3code.organize")
      local project = store.projects[thread.projectId]
      local snoozed = section_of(thread, os.time()) == "snoozed"
      items = {
        { "Open thread", function() require("t3code").open(thread.id) end },
        { project and ("New thread in " .. project.title) or "New thread…", function() require("t3code").new_thread(project) end },
        { "Rename…", function() organize.rename(thread.id) end },
        { thread.pinnedAt ~= nil and "Unpin" or "Pin", function() organize.pin(thread.id) end },
        { snoozed and "Wake" or "Snooze…", function() organize.snooze(thread.id) end },
        { thread.settledOverride == "settled" and "Unsettle" or "Settle", function() organize.settle(thread.id) end },
      }
      if #require("t3code.forge").links(thread) > 0 then
        items[#items + 1] = { "Open pull/merge request", function() require("t3code.forge").open_pr(thread.id) end }
      end
      if groups.enabled(thread._env) then
        items[#items + 1] = { groups.of(thread) and "Move to group…" or "Add to group…", function() groups.choose(thread.id) end }
        if groups.of(thread) then
          items[#items + 1] = { "Remove from group", function() groups.leave(thread.id) end }
        end
      end
    elseif node and node.kind == "group" then
      items = groups.actions(node)
    else
      items[#items + 1] = { "New thread…", function() require("t3code").new_thread(filter.only_project()) end }
    end
    items[#items + 1] = { "Search threads…", function() require("t3code").search() end }
    items[#items + 1] = { "Filter by project…", filter.pick_projects }
    items[#items + 1] = { "Filter by environment…", filter.pick_envs }
    if filter.active() then
      items[#items + 1] = { "Clear the filters", filter.clear }
    end
    return items
  end)
end

M.WIDTH = WIDTH

--- Redraws after the current batch of changes, as a store change does.
function M.refresh_soon()
  schedule_render()
end

--- The width the sidebar should open at: the default until the user resizes it.
function M.width()
  return chosen_width
end

--- The width the sidebar's lines need to show in full, or nil once the user has sized it: then
--- the width they chose is the one it keeps.
---@return integer|nil
function M.wanted_width()
  return not user_sized and wanted or nil
end

--- The layout is about to give the sidebar `width`: no one's choice, so not one to remember.
---@param width integer
function M.fitted(width)
  fitted = width
end

--- The sidebar buffer, created on first use.
function M.buffer()
  if not valid() then
    state.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[state.buf].buftype = "nofile"
    vim.bo[state.buf].bufhidden = "hide"
    vim.bo[state.buf].swapfile = false
    vim.bo[state.buf].filetype = "t3code-sidebar"
    vim.api.nvim_buf_set_name(state.buf, "t3code://sidebar")
    set_keymaps(state.buf)
  end
  return state.buf
end

--- Shows the sidebar in `w`, which the layout has just split off.
---@param w integer
function M.attach(w)
  vim.api.nvim_win_set_buf(w, M.buffer())
  for opt, value in pairs({
    winfixwidth = true,
    winfixbuf = true,
    winbar = "",
    statuscolumn = "",
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    wrap = false,
    cursorline = true,
    list = false,
    spell = false,
  }) do
    vim.wo[w][opt] = value
  end
  if not subscribed then
    subscribed = true
    store.on_change(schedule_render)
    filter.on_change(render)
    vim.api.nvim_create_autocmd("WinResized", {
      group = vim.api.nvim_create_augroup("t3code.sidebar.resize", {}),
      callback = function()
        local win = valid() and vim.fn.bufwinid(state.buf) or -1
        if win == -1 or vim.api.nvim_win_get_width(win) == state.width then
          return
        end
        -- Left alone in its tab, the sidebar fills the screen: worth re-fitting, not remembering.
        local width = vim.api.nvim_win_get_width(win)
        if #vim.api.nvim_tabpage_list_wins(vim.api.nvim_win_get_tabpage(win)) > 1 and width ~= fitted then
          chosen_width, user_sized = width, true
        end
        render()
      end,
    })
  end
  render()
end

--- Opens the T3 Code tab with the sidebar focused.
function M.open()
  local client, err = require("t3code").connect()
  if not client then
    return vim.notify("t3code: " .. err, vim.log.levels.ERROR)
  end
  require("t3code.ui.layout").open()
end

function M.close()
  require("t3code.ui.layout").close()
end

function M.toggle()
  require("t3code.ui.layout").toggle()
end

return M
