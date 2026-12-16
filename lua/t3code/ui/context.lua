-- The right-hand panel of the desktop thread view: where the thread runs, how to open it, its
-- branch, the pull request, its issues, and what it changed. Each row is a key press away.
local store = require("t3code.store")

local M = {}

M.WIDTH = 38
local MAX_FILES = 12
local REFRESH_MS = 400

local ns = vim.api.nvim_create_namespace("t3code-context")
local buf ---@type integer|nil
local thread_id ---@type string|nil
local status ---@type table|nil  the last vcs.refreshStatus result for the thread's checkout
local status_err ---@type string|nil
local rows = {} ---@type table<integer, fun()>
local urls = {} ---@type table<integer, string>  the pull or merge request, or issue, on each of its rows
local refresh_timer ---@type uv.uv_timer_t|nil
local last_thread_status ---@type string|nil
local last_issues ---@type string|nil  the linked issues the panel last showed

---@return integer
function M.buffer()
  if buf and vim.api.nvim_buf_is_valid(buf) then
    return buf
  end
  buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "t3code-context"
  vim.api.nvim_buf_set_name(buf, "t3code://context")
  M.set_keymaps()
  return buf
end

---@param win integer
function M.attach(win)
  vim.wo[win].winfixbuf = false
  vim.api.nvim_win_set_buf(win, M.buffer())
  for opt, value in pairs({
    winfixbuf = true,
    winfixwidth = true,
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    statuscolumn = "", -- the layout pads the docked panel; a float, or a split off the thread, starts bare
    cursorline = true,
    wrap = false,
    list = false,
    spell = false,
    winbar = "%#Title# Thread",
  }) do
    vim.wo[win][opt] = value
  end
end

--- The thread's checkout as its own server knows it: for a remote thread, a path on that machine.
---@return string|nil
local function server_cwd()
  local thread = thread_id and store.threads[thread_id]
  local project = thread and store.projects[thread.projectId]
  return thread and (thread.worktreePath or (project and project.workspaceRoot)) or nil
end

---@return string|nil cwd the checkout the thread works in, on this machine
local function checkout()
  local thread = thread_id and store.threads[thread_id]
  if not thread then
    return nil
  end
  return store.checkout(thread)
end

local function width(text)
  return vim.fn.strdisplaywidth(text)
end

--- "left        right" within the panel.
local function spread(left, right)
  return left .. (" "):rep(math.max(1, M.WIDTH - 2 - width(left) - width(right))) .. right
end

local function needs_local_checkout()
  vim.notify("t3code: this thread's checkout is on another machine", vim.log.levels.INFO)
end

local function run_script(script)
  local cwd = checkout()
  if not cwd then
    return needs_local_checkout()
  end
  vim.cmd("tabnew")
  vim.cmd("tcd " .. vim.fn.fnameescape(cwd))
  vim.fn.jobstart({ vim.o.shell, "-c", script.command }, { term = true, cwd = cwd })
  vim.cmd("file " .. vim.fn.fnameescape("t3code://" .. script.name))
end

local function edit_checkout()
  local cwd = checkout()
  if not cwd then
    return needs_local_checkout()
  end
  vim.cmd("tabnew")
  vim.cmd("tcd " .. vim.fn.fnameescape(cwd))
  local ok, snacks = pcall(require, "snacks")
  if ok and snacks.picker then
    return snacks.picker.files({ cwd = cwd })
  end
  vim.cmd("edit .")
end

local function pick_script()
  local thread = thread_id and store.threads[thread_id]
  local project = thread and store.projects[thread.projectId]
  local items = {}
  for _, script in ipairs(project and project.scripts or {}) do
    items[#items + 1] = { label = ("%s  ·  %s"):format(script.name, script.command), value = script }
  end
  if #items == 0 then
    return vim.notify("t3code: this project has no actions", vim.log.levels.INFO)
  end
  require("t3code.pickers").pick({ title = "Actions", items = items, on_select = run_script })
end

--- Commit, push, and open a pull (or merge) request, as the desktop button does. Outward-facing, so it asks.
local function push_and_create_pr()
  local cwd = server_cwd()
  local thread = thread_id and store.threads[thread_id]
  if not cwd or not thread then
    return
  end
  local branch = status and status.refName or "this checkout"
  local noun = require("t3code.forge").status_kind(status) == "gitlab" and "merge request" or "pull request"
  if vim.fn.confirm(("Commit, push %s, and create a %s?"):format(branch, noun), "&Yes\n&No", 2) ~= 1 then
    return
  end
  local util = require("t3code.util")
  vim.notify("t3code: pushing…", vim.log.levels.INFO)
  local t3 = require("t3code")
  local client = t3.client(thread._env)
  if not client then
    return
  end
  return client:stream("git.runStackedAction", function()
    return {
      actionId = util.uuid(),
      cwd = cwd,
      action = "commit_push_pr",
      threadId = thread.id,
      projectId = thread.projectId,
    }
  end, {
    on_item = function(event)
      if event.kind == "phase_started" then
        vim.notify("t3code: " .. event.label, vim.log.levels.INFO)
      elseif event.kind == "action_failed" then
        vim.notify("t3code: " .. event.message, vim.log.levels.ERROR)
      elseif event.kind == "action_finished" then
        local url = event.result and event.result.pr and event.result.pr.url
        vim.notify("t3code: done" .. (url and (" — " .. url) or ""), vim.log.levels.INFO)
        vim.schedule(M.refresh)
      end
    end,
    on_end = function(err)
      if err then
        vim.notify("t3code: " .. err.message, vim.log.levels.ERROR)
      end
    end,
    once = true,
  })
end

--- Opens one of the thread's pull or merge requests: in octo.nvim or gitlab.nvim, else the browser.
local function open_pr(link)
  require("t3code.forge").open_link(link, store.threads[thread_id])
end

--- Names the checkout the way the desktop does: its branch; else, in jj, the thread's revset (in a
--- megamerge the working copy's bookmark is the merge, not this thread's stack); else the bookmark.
---@param st table|nil vcs status
---@param revset string|nil
---@return string|nil
local function ref_label(st, revset)
  if not st then
    return revset
  end
  if type(st.refName) == "string" then
    return st.refName
  end
  local jj = st.vcs and st.vcs.kind == "jj" and st.vcs or nil
  if not jj then
    return nil
  end
  if revset then
    return revset
  end
  local bookmark = type(jj.bookmarks) == "table" and jj.bookmarks[1] or nil
  local change = type(jj.changeId) == "string" and jj.changeId or nil
  if bookmark and change then
    return ("%s (%s)"):format(bookmark, change)
  end
  return bookmark or change
end

local render

local summaries = {} ---@type table<string, table|false>  by URL; false while asking or after a failure

--- Title and state of a link that came without a snapshot (a branch's request), read once from the host.
---@return table|nil snapshot { title, state, isDraft }
local function summary(link, thread)
  local cached = summaries[link.url]
  if cached ~= nil then
    return cached or nil
  end
  local project_id = link.projectId or thread.projectId
  if not (link.repository and link.number and project_id) then
    return nil
  end
  summaries[link.url] = false
  require("t3code").request("pullRequests.summary", {
    projectId = project_id,
    repository = link.repository,
    number = link.number,
    host = link.host,
    allowStale = true,
  }, function(err, result)
    if not err and type(result) == "table" then
      summaries[link.url] = { title = result.title, state = result.state, isDraft = result.isDraft }
      render()
    end
  end, thread._env)
  return nil
end

render = function()
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local lines, marks = {}, {}
  rows, urls = {}, {}
  local function add(text, hl, action)
    lines[#lines + 1] = text
    if hl then
      marks[#marks + 1] = { #lines - 1, 0, -1, hl }
    end
    if action then
      rows[#lines] = action
    end
  end
  local rule = (" "):rep(1) .. ("─"):rep(M.WIDTH - 3)

  local thread = thread_id and store.threads[thread_id]
  if not thread then
    add("")
    add("  Open a thread to see where it", "Comment")
    add("  runs and what it changed.", "Comment")
  else
    local project = store.projects[thread.projectId]
    add("")
    add(spread("  󰌢  " .. vim.uv.os_gethostname():gsub("%.local.*$", ""), ""), "Title")
    add("")
    add(spread("  󰏬  Edit checkout", "e "), nil, edit_checkout)
    if project and #(project.scripts or {}) > 0 then
      add(spread("  󰒓  Actions", ("%d  "):format(#project.scripts)), nil, pick_script)
    end
    add(rule, "Comment")

    -- Subagents and forks the thread started, and the thread that started this one.
    local related = store.children(thread.id)
    local parent_id = thread.lineage and thread.lineage.parentThreadId
    local parent = parent_id and store.threads[parent_id]
    if parent then
      table.insert(related, 1, parent)
    end
    if #related > 0 then
      local sidebar = require("t3code.ui.sidebar")
      local running = #vim.tbl_filter(sidebar.is_working, related)
      add("")
      add(("  Lineage%s"):format(running > 0 and (" · %d running"):format(running) or ""), "Comment")
      add("")
      for _, other in ipairs(related) do
        local working = sidebar.is_working(other)
        local icon = working and "●" or other.status == "failed" and "✗" or "○"
        local title = (other.title or "Thread"):gsub("%s+", " ")
        if other == parent then
          title = "↑ " .. title
        end
        local age = require("t3code.util").ago(other.updatedAt)
        local room = M.WIDTH - 8 - width(age)
        if width(title) > room then
          title = vim.fn.strcharpart(title, 0, room - 1) .. "…"
        end
        local row = #lines
        add(spread(("  %s %s"):format(icon, title), age .. " "), nil, function()
          require("t3code").open(other.id)
        end)
        marks[#marks + 1] = { row, 0, -1, working and "DiagnosticInfo" or "Normal" }
      end
      add("")
      add(rule, "Comment")
    end

    local branch = ref_label(status, thread.vcsScope and thread.vcsScope.revset)
    branch = branch or thread.branch or (status_err and "unavailable") or "…"
    add("  󰘬  " .. branch, "Special")
    if status and status.aheadCount and status.aheadCount > 0 then
      add(("     ↑%d ahead"):format(status.aheadCount), "Comment")
    end
    -- The thread's linked pull and merge requests, plus the branch's own when it is not among them.
    local forge = require("t3code.forge")
    local prs = forge.links(thread)
    local branch_pr = status and status.pr
    if branch_pr and not vim.iter(prs):any(function(link) return link.number == branch_pr.number end) then
      prs[#prs + 1] = { number = branch_pr.number, url = branch_pr.url, snapshot = { state = branch_pr.state } }
    end
    for _, link in ipairs(prs) do
      local snapshot = link.snapshot ~= vim.NIL and link.snapshot or summary(link, thread)
      local state = snapshot and (snapshot.isDraft and "draft" or snapshot.state) or ""
      local kind = forge.kind(link)
      add(spread(("  %s  %s %s"):format(forge.icon(kind), forge.noun(kind), forge.ref(link)), state), "Function", function()
        open_pr(link)
      end)
      urls[#lines] = link.url
      if snapshot and snapshot.title then
        local title = snapshot.title:gsub("%s+", " ")
        local room = M.WIDTH - 7
        if width(title) > room then
          title = vim.fn.strcharpart(title, 0, room - 1) .. "…"
        end
        add("     " .. title, "Comment", function()
          open_pr(link)
        end)
        urls[#lines] = link.url
      end
    end
    if #prs == 0 then
      local kind = forge.status_kind(status)
      add(("  %s  Push & create %s"):format(forge.icon(kind), forge.noun(kind)), nil, push_and_create_pr)
    end

    -- The issues linked to the thread, beside its pull requests, as the desktop lists them.
    local issues = require("t3code.issues")
    local linked = issues.links(thread)
    for _, link in ipairs(linked) do
      local open_issue = function()
        issues.open(link, thread.id)
      end
      add(("  %s  %s"):format(issues.ICON, link.displayKey or link.key), "Function", open_issue)
      urls[#lines] = link.url
      local title = (link.title or ""):gsub("%s+", " ")
      if title ~= "" then
        local room = M.WIDTH - 7
        if width(title) > room then
          title = vim.fn.strcharpart(title, 0, room - 1) .. "…"
        end
        add("     " .. title, "Comment", open_issue)
        urls[#lines] = link.url
      end
    end
    if #linked == 0 then
      add(("  %s  Link an issue"):format(issues.ICON), nil, function()
        issues.link(thread.id)
      end)
    end

    local tree = status and status.workingTree
    local files = tree and tree.files or {}
    local total = tree and ("+%d −%d"):format(tree.insertions, tree.deletions) or ""
    local changes_row = #lines + 1
    add(spread("  󰈙  Changes", total), nil, function()
      require("t3code").diff(thread_id)
    end)
    if tree then
      marks[#marks + 1] = { changes_row - 1, #"  󰈙  Changes" + 1, -1, "Comment" }
    end
    for i, file in ipairs(files) do
      if i > MAX_FILES then
        add(("     … %d more"):format(#files - MAX_FILES), "Comment", function()
          require("t3code").diff(thread_id)
        end)
        break
      end
      local name = file.path
      local stats = ("+%d −%d"):format(file.insertions, file.deletions)
      local room = M.WIDTH - 8 - width(stats)
      if width(name) > room then
        name = "…" .. name:sub(-(room - 1))
      end
      add(spread("     " .. name, stats .. " "), nil, function()
        local cwd = checkout()
        if cwd then
          require("t3code.util").open_file(cwd .. "/" .. file.path)
        end
      end)
    end
    if status_err then
      add("")
      add("  " .. status_err, "WarningMsg")
    end
  end

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    local row, col = mark[1], mark[2]
    vim.api.nvim_buf_set_extmark(buf, ns, row, math.min(col, #lines[row + 1]), { end_row = row, end_col = #lines[row + 1], hl_group = mark[4] })
  end
  -- Added and removed counts keep the diff colors the desktop panel uses.
  for lnum, line in ipairs(lines) do
    for _, pat in ipairs({ { "%+%d+", "Added" }, { "−%d+", "Removed" } }) do
      local from = 1
      while true do
        local s, e = line:find(pat[1], from)
        if not s then
          break
        end
        vim.api.nvim_buf_set_extmark(buf, ns, lnum - 1, s - 1, { end_col = e, hl_group = pat[2] })
        from = e + 1
      end
    end
  end
end

--- Reads the checkout's status; many changes in a row (a streaming turn) collapse into one read.
function M.refresh()
  if refresh_timer then
    return
  end
  local cwd = server_cwd()
  if not cwd then
    return render()
  end
  local env = store.threads[thread_id] and store.threads[thread_id]._env
  local timer = assert(vim.uv.new_timer())
  refresh_timer = timer
  timer:start(
    REFRESH_MS,
    0,
    vim.schedule_wrap(function()
      timer:close()
      refresh_timer = nil
      local asked = thread_id
      require("t3code").request("vcs.refreshStatus", { cwd = cwd }, function(err, result)
        if asked ~= thread_id then
          return
        end
        status, status_err = (not err) and result or status, err and err.message or nil
        render()
      end, env)
    end)
  )
end

--- Points the panel at a thread.
---@param id string|nil
function M.set_thread(id)
  if id ~= thread_id then
    thread_id, status, status_err, last_thread_status, last_issues = id, nil, nil, nil, nil
  end
  render()
  M.refresh()
end

--- Re-read the checkout when the thread finishes a run: that is when its files have changed.
function M.on_store_change()
  local thread = thread_id and store.threads[thread_id]
  if not thread then
    return
  end
  if thread.status ~= last_thread_status then
    last_thread_status = thread.status
    M.refresh()
  end
  -- Linking or unlinking an issue changes the thread, not its checkout: redraw, no re-read.
  local issues = require("t3code.issues")
  local seen = table.concat(vim.tbl_map(issues.key, issues.links(thread)), "\1")
  if seen ~= last_issues then
    last_issues = seen
    render()
  end
end

function M.set_keymaps()
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, desc = "T3: " .. desc })
  end
  map("<CR>", function()
    local action = rows[vim.api.nvim_win_get_cursor(0)[1]]
    if action then
      action()
    end
  end, "do the row's action")
  map("<C-b>", function()
    local url = urls[vim.api.nvim_win_get_cursor(0)[1]]
    if url then
      vim.ui.open(url)
    end
  end, "open the pull/merge request or issue under the cursor in the browser")
  map("e", edit_checkout, "edit the checkout")
  map("r", M.refresh, "refresh")
  map("q", function()
    local layout = require("t3code.ui.layout")
    if layout.is_context_float(vim.api.nvim_get_current_win()) then
      layout.close_context_float()
    elseif not layout.focus_sidebar() then
      vim.cmd("close")
    end
  end, "back to the sidebar, or put the floating panel away")
  -- In the floating panel a narrow screen gets, these put it away too; the docked panel keeps them.
  for _, lhs in ipairs({ "<Esc>", "gc" }) do
    vim.keymap.set("n", lhs, function()
      local layout = require("t3code.ui.layout")
      if layout.is_context_float(vim.api.nvim_get_current_win()) then
        layout.close_context_float()
      else
        vim.api.nvim_feedkeys(vim.keycode(lhs), "n", false)
      end
    end, { buffer = buf, nowait = true, desc = "T3: put the floating panel away" })
  end
  require("t3code.ui.mouse").on_click(buf, function(at)
    local action = at.below == 0 and rows[at.line]
    if action then
      action()
    end
  end)
end

return M
