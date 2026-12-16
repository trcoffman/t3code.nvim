-- The issues a thread is linked to, as the desktop's thread panel lists them: GitHub and GitLab
-- issues, Linear and Jira tickets. The server reads every tracker the same way (`issues.*`), so one
-- buffer shows any of them, live: its state, labels, people, body, comments, and the pull requests
-- that close it. From there you comment, move it to another state, or unlink it from the thread.
local store = require("t3code.store")
local util = require("t3code.util")

local M = {}

M.ICON = "" -- nf-oct-issue_opened
M.CLOSED_ICON = "" -- nf-oct-issue_closed

local ns = vim.api.nvim_create_namespace("t3code-issue")

--- How a thread link names an issue, the way the server compares them: the same issue linked
--- through two projects is one issue.
---@param link table a ThreadIssueKey
---@return string
function M.key(link)
  return table.concat({
    link.tracker or "",
    (link.host or ""):lower(),
    vim.trim(link.scope or ""):lower(),
    vim.trim(link.key or ""),
  }, "\0")
end

--- The thread's linked issues, in the order they were linked.
---@param thread table|nil
---@return table[] links ThreadIssueLink { tracker, host, scope, key, projectId, url, displayKey, title, source, linkedAt }
function M.links(thread)
  local out, seen = {}, {}
  local issues = thread and thread.issues
  if type(issues) ~= "table" then
    return out
  end
  for _, link in ipairs(issues) do
    local key = type(link) == "table" and M.key(link)
    if key and not seen[key] then
      seen[key] = true
      out[#out + 1] = link
    end
  end
  return out
end

--- The IssueRef the `issues.*` reads take, from a link or a listing's entry.
---@param link table
---@param project_id string|nil default: the link's own
function M.ref(link, project_id)
  return { projectId = project_id or link.projectId, tracker = link.tracker, host = link.host, scope = link.scope, key = link.key }
end

---@param link table
---@return string
function M.label(link)
  return ("%s: %s"):format(link.displayKey or link.key or "?", ((link.title or ""):gsub("%s+", " ")))
end

---@param err table|nil
local function failed(what, err)
  vim.notify(("t3code: %s: %s"):format(what, err and err.message or "failed"), vim.log.levels.ERROR)
end

-- The detail buffer ---------------------------------------------------------------------------

---@class t3code.IssueView
---@field buf integer
---@field link table the thread link, or a listing entry, that names the issue
---@field thread_id string|nil the thread it was opened from, which `L` links it to or unlinks it from
---@field env string|nil
---@field detail table|nil the last IssueDetail
---@field older table[] older comments loaded with `o`, oldest first
---@field cursor string|nil where older comments carry on
---@field err string|nil
local views = {} ---@type table<integer, t3code.IssueView>

---@param view t3code.IssueView
---@return boolean
local function is_linked(view)
  local thread = view.thread_id and store.threads[view.thread_id]
  local key = M.key(view.link)
  return vim.iter(M.links(thread)):any(function(link) return M.key(link) == key end)
end

local EVENT = {
  closed = "closed this",
  reopened = "reopened this",
  labeled = "added the label %s",
  unlabeled = "removed the label %s",
  assigned = "assigned %s",
  unassigned = "unassigned %s",
  renamed = "renamed this to %s",
  referenced = "referenced this",
  ["state-changed"] = "moved this to %s",
}

local function actor(who)
  return who and who ~= vim.NIL and who.login and ("@" .. who.login) or "someone"
end

--- What a sentence says when there is something to put in it.
local function event_line(event)
  local detail = event.detail ~= vim.NIL and event.detail or nil
  local text = EVENT[event.kind] or event.kind
  if text:find("%s", 1, true) then
    text = detail and text:format(detail) or text:gsub(" %%s", "")
  end
  return ("_%s %s · %s ago_"):format(actor(event.actor), text, util.ago(event.createdAt))
end

---@param view t3code.IssueView
local function render(view)
  if not vim.api.nvim_buf_is_valid(view.buf) then
    return
  end
  local lines, marks = {}, {}
  local function add(text, hl)
    for _, line in ipairs(util.lines(text)) do
      lines[#lines + 1] = line
      if hl then
        marks[#marks + 1] = { #lines - 1, hl }
      end
    end
  end
  local link, d = view.link, view.detail
  if not d then
    add(("# %s"):format(M.label(link)))
    add("")
    add(view.err and ("Could not read the issue: " .. view.err) or "Reading the issue…", view.err and "WarningMsg" or "Comment")
  else
    local closed = d.state and d.state.category == "closed"
    add(("# %s %s"):format(d.displayKey, d.title))
    add("")
    local facts = {
      ("%s %s"):format(closed and M.CLOSED_ICON or M.ICON, d.state and d.state.name or "?"),
      ("%s %s"):format(d.tracker, d.scope),
      ("opened by %s %s ago"):format(actor(d.author), util.ago(d.createdAt)),
    }
    if (d.commentCount or 0) > 0 then
      facts[#facts + 1] = ("%d comment%s"):format(d.commentCount, d.commentCount == 1 and "" or "s")
    end
    add(table.concat(facts, " · "), closed and "Comment" or "DiagnosticOk")
    if #(d.assignees or {}) > 0 then
      add("Assignees: " .. table.concat(vim.tbl_map(actor, d.assignees), ", "))
    end
    if #(d.labels or {}) > 0 then
      add("Labels: " .. table.concat(vim.tbl_map(function(label) return label.name end, d.labels), ", "))
    end
    if view.thread_id then
      add(is_linked(view) and "Linked to this thread" or "Not linked to this thread", "Comment")
    end
    if #(d.linkedPullRequests or {}) > 0 then
      add("")
      add("Pull requests:")
      for _, pr in ipairs(d.linkedPullRequests) do
        local state = pr.isDraft and "draft" or pr.state
        add(("- %s#%d %s (%s%s)"):format(pr.repository, pr.number, pr.title, state, pr.closesIssue and ", closes this" or ""))
      end
    end
    add("")
    add("---")
    add("")
    add(vim.trim(d.body or "") ~= "" and d.body or "_No description._")

    -- The conversation: comments, older ones first, with what happened to the issue between them.
    local timeline = {}
    for _, comment in ipairs(view.older) do
      timeline[#timeline + 1] = { at = comment.createdAt, comment = comment }
    end
    for _, comment in ipairs(d.comments or {}) do
      timeline[#timeline + 1] = { at = comment.createdAt, comment = comment }
    end
    for _, event in ipairs(d.events or {}) do
      timeline[#timeline + 1] = { at = event.createdAt, event = event }
    end
    table.sort(timeline, function(a, b) return (a.at or "") < (b.at or "") end)
    if view.cursor or #timeline > 0 then
      add("")
      add("---")
    end
    if view.cursor then
      add("")
      add("_Older comments: `o` loads them._", "Comment")
    end
    for _, item in ipairs(timeline) do
      add("")
      if item.event then
        add(event_line(item.event), "Comment")
      else
        local c = item.comment
        add(("## %s · %s ago"):format(actor(c.author), util.ago(c.createdAt)))
        add("")
        add(c.body ~= "" and c.body or "_(empty)_")
      end
    end
  end
  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, lines)
  vim.bo[view.buf].modifiable = false
  vim.bo[view.buf].modified = false
  vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    vim.api.nvim_buf_set_extmark(view.buf, ns, mark[1], 0, { end_row = mark[1], end_col = #lines[mark[1] + 1], hl_group = mark[2] })
  end
end

---@param view t3code.IssueView
local function can(view, what)
  local d = view.detail
  if not d then
    return false
  end
  if what == "state" then
    return d.writable and #(d.states or {}) > 0 and d.viewerPermissions.setState
  end
  return d.writable and d.capabilities[what] and d.viewerPermissions[what]
end

---@param view t3code.IssueView
local function winbar(view)
  local keys = {}
  if can(view, "comment") then
    keys[#keys + 1] = "c comment"
  end
  if can(view, "state") then
    keys[#keys + 1] = "s state"
  end
  if view.thread_id then
    keys[#keys + 1] = is_linked(view) and "L unlink" or "L link"
  end
  vim.list_extend(keys, { "r refresh", "<C-b> browser", "q close" })
  local name = view.detail and view.detail.displayKey or view.link.displayKey or "Issue"
  return ("%%#Title# %s %%#Comment# %s"):format(name:gsub("%%", "%%%%"), table.concat(keys, " · "))
end

---@param view t3code.IssueView
local function set_winbar(view)
  for _, win in ipairs(vim.fn.win_findbuf(view.buf)) do
    vim.wo[win].winbar = winbar(view)
  end
end

---@param view t3code.IssueView
function M.refresh(view)
  local ref = M.ref(view.link)
  require("t3code").request("issues.detail", ref, function(err, detail)
    if not vim.api.nvim_buf_is_valid(view.buf) then
      return
    end
    if err then
      view.err = err.message
    else
      view.detail, view.err, view.older, view.cursor = detail, nil, {}, detail.commentsCursor ~= vim.NIL and detail.commentsCursor or nil
    end
    render(view)
    set_winbar(view)
  end, view.env)
end

---@param view t3code.IssueView
local function load_older(view)
  if not view.cursor then
    return vim.notify("t3code: every comment is shown", vim.log.levels.INFO)
  end
  local payload = vim.tbl_extend("force", M.ref(view.link), { cursor = view.cursor })
  require("t3code").request("issues.comments", payload, function(err, page)
    if err then
      return failed("older comments", err)
    end
    local older = vim.list_extend(vim.list_extend({}, page.comments or {}), view.older)
    view.older, view.cursor = older, page.nextCursor ~= vim.NIL and page.nextCursor or nil
    render(view)
  end, view.env)
end

--- A split under the issue to write a comment in; `<C-s>` or `:w` posts it, `:q` drops it.
---@param view t3code.IssueView
local function comment(view)
  if not can(view, "comment") then
    return vim.notify("t3code: you can't comment on this issue from here", vim.log.levels.INFO)
  end
  vim.cmd("botright 10split")
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, "t3code://issue-comment/" .. util.uuid():sub(1, 8))
  vim.wo.winbar = ("%%#Title# Comment on %s %%#Comment# <C-s> post · :q drop"):format((view.detail.displayKey:gsub("%%", "%%%%")))
  local sent = false
  local function post()
    local body = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    if vim.trim(body) == "" then
      return vim.notify("t3code: the comment is empty", vim.log.levels.INFO)
    end
    if sent then
      return
    end
    sent = true
    local payload = vim.tbl_extend("force", M.ref(view.link), { body = body })
    require("t3code").request("issues.comment", payload, function(err)
      if err then
        sent = false
        return failed("comment", err)
      end
      if vim.api.nvim_buf_is_valid(buf) then
        vim.bo[buf].modified = false
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      vim.notify("t3code: commented on " .. view.detail.displayKey, vim.log.levels.INFO)
      M.refresh(view)
    end, view.env)
  end
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = post })
  vim.keymap.set({ "n", "i" }, "<C-s>", function()
    vim.cmd("stopinsert")
    post()
  end, { buffer = buf, desc = "T3: post the comment" })
  vim.cmd("startinsert")
end

---@param view t3code.IssueView
local function set_state(view)
  if not can(view, "state") then
    return vim.notify("t3code: this issue's state can't be changed from here", vim.log.levels.INFO)
  end
  local d = view.detail
  local items = {}
  for _, state in ipairs(d.states) do
    local current = state.name == d.state.name
    items[#items + 1] = {
      label = ("%s %s%s"):format(state.category == "closed" and M.CLOSED_ICON or M.ICON, state.name, current and "  (now)" or ""),
      value = state,
      current = current,
    }
  end
  require("t3code.pickers").pick({
    title = "Move " .. d.displayKey .. " to",
    items = items,
    on_select = function(state)
      if state.name == d.state.name then
        return
      end
      local payload = vim.tbl_extend("force", M.ref(view.link), { state = state.name })
      require("t3code").request("issues.setState", payload, function(err)
        if err then
          return failed("state", err)
        end
        vim.notify(("t3code: %s is %s"):format(d.displayKey, state.name), vim.log.levels.INFO)
        M.refresh(view)
      end, view.env)
    end,
  })
end

---@param view t3code.IssueView
local function toggle_link(view)
  if not view.thread_id then
    return
  end
  local after = function()
    vim.defer_fn(function()
      render(view)
      set_winbar(view)
    end, 300)
  end
  if is_linked(view) then
    M.unlink(view.thread_id, view.link, after)
  else
    M.link_issue(view.thread_id, view.detail or view.link, after)
  end
end

---@param view t3code.IssueView
local function set_keymaps(view)
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = view.buf, nowait = true, desc = "T3: " .. desc })
  end
  map("q", function()
    if #vim.api.nvim_list_tabpages() > 1 and #vim.api.nvim_tabpage_list_wins(0) == 1 then
      vim.cmd("tabclose")
    else
      vim.api.nvim_buf_delete(view.buf, { force = true })
    end
  end, "close the issue")
  map("r", function() M.refresh(view) end, "refresh the issue")
  map("<C-b>", function() vim.ui.open(view.detail and view.detail.url or view.link.url) end, "open the issue in the browser")
  map("c", function() comment(view) end, "comment on the issue")
  map("s", function() set_state(view) end, "move the issue to another state")
  map("o", function() load_older(view) end, "load older comments")
  map("L", function() toggle_link(view) end, "link the issue to the thread, or unlink it")
end

--- Opens an issue in a tab of its own, read live from its tracker through the server.
---@param link table a ThreadIssueLink, or an issue list entry (which carries the same fields)
---@param thread_id string|nil the thread it belongs to, for `L`
function M.open(link, thread_id)
  local thread = thread_id and store.threads[thread_id]
  local env = (thread and thread._env) or (link.projectId and store.projects[link.projectId] and store.projects[link.projectId]._env) or nil
  local name = ("t3code://issue/%s/%s/%s/%s"):format(link.tracker, link.host or "", link.scope, link.key)
  local existing = vim.fn.bufnr(name)
  if existing ~= -1 and views[existing] then
    local win = vim.fn.win_findbuf(existing)[1]
    if win then
      vim.api.nvim_set_current_win(win)
    else
      vim.cmd.tabnew()
      vim.api.nvim_win_set_buf(0, existing)
    end
    views[existing].thread_id = thread_id or views[existing].thread_id
    set_winbar(views[existing])
    return M.refresh(views[existing])
  end
  vim.cmd.tabnew()
  local scratch = vim.api.nvim_get_current_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, name)
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_win_set_buf(0, buf)
  if scratch ~= buf and vim.api.nvim_buf_is_valid(scratch) then
    pcall(vim.api.nvim_buf_delete, scratch, {})
  end
  vim.wo.wrap = true
  vim.wo.linebreak = true
  vim.wo.conceallevel = 2
  local view = { buf = buf, link = link, thread_id = thread_id, env = env, older = {} }
  views[buf] = view
  vim.api.nvim_create_autocmd("BufWipeout", { buffer = buf, once = true, callback = function() views[buf] = nil end })
  set_keymaps(view)
  render(view)
  set_winbar(view)
  M.refresh(view)
end

-- Linking ---------------------------------------------------------------------------------------

--- Links an issue to the thread, as the desktop's link button does.
---@param thread_id string
---@param issue table an issue list entry or detail: tracker, host, scope, key, projectId, url, displayKey, title
---@param cb fun()|nil
function M.link_issue(thread_id, issue, cb)
  require("t3code").dispatch({
    type = "thread.issue.link",
    threadId = thread_id,
    tracker = issue.tracker,
    host = issue.host,
    scope = issue.scope,
    key = issue.key,
    projectId = issue.projectId,
    url = issue.url,
    displayKey = issue.displayKey,
    title = issue.title,
    source = "manual",
  }, function(err)
    if not err then
      vim.notify(("t3code: linked %s"):format(issue.displayKey), vim.log.levels.INFO)
      if cb then
        cb()
      end
    end
  end)
end

---@param thread_id string
---@param link table
---@param cb fun()|nil
function M.unlink(thread_id, link, cb)
  require("t3code").dispatch({
    type = "thread.issue.unlink",
    threadId = thread_id,
    tracker = link.tracker,
    host = link.host,
    scope = link.scope,
    key = link.key,
  }, function(err)
    if not err then
      vim.notify(("t3code: unlinked %s"):format(link.displayKey or link.key), vim.log.levels.INFO)
      if cb then
        cb()
      end
    end
  end)
end

--- The project's open issues, minus those already linked, to link one to the thread.
---@param thread_id string
function M.link(thread_id)
  local thread = store.threads[thread_id]
  if not thread then
    return
  end
  local linked = {}
  for _, link in ipairs(M.links(thread)) do
    linked[M.key(link)] = true
  end
  vim.notify("t3code: reading open issues…", vim.log.levels.INFO)
  require("t3code").request("issues.list", { state = "open", projectId = thread.projectId, limit = 100 }, function(err, result)
    if err then
      return failed("issues", err)
    end
    for _, problem in ipairs(result.errors or {}) do
      vim.notify(("t3code: %s: %s"):format(problem.projectTitle, problem.message), vim.log.levels.WARN)
    end
    for _, tracker in ipairs(result.trackers or {}) do
      if tracker.configured == false then
        vim.notify(("t3code: %s on %s: %s"):format(tracker.tracker, tracker.host, tracker.detail ~= vim.NIL and tracker.detail or "not set up"), vim.log.levels.WARN)
      end
    end
    local items = {}
    for _, entry in ipairs(result.entries or {}) do
      if not linked[M.key(entry)] then
        local people = #(entry.assignees or {}) > 0 and ("  " .. table.concat(vim.tbl_map(actor, entry.assignees), " ")) or ""
        items[#items + 1] = {
          label = ("%s %s  %s  [%s]%s"):format(M.ICON, entry.displayKey, (entry.title:gsub("%s+", " ")), entry.state.name, people),
          value = entry,
        }
      end
    end
    if #items == 0 then
      return vim.notify("t3code: no open issues to link", vim.log.levels.INFO)
    end
    require("t3code.pickers").pick({
      title = "Link an issue to " .. (thread.title or "the thread"),
      items = items,
      on_select = function(entry)
        M.link_issue(thread_id, entry)
      end,
    })
  end, thread._env)
end

--- Asks which of the thread's issues, when it has several, then calls `fn` with it.
---@param thread_id string
---@param title string
---@param fn fun(link: table)
local function choose(thread_id, title, fn)
  local found = M.links(store.threads[thread_id])
  if #found == 1 then
    return fn(found[1])
  end
  local items = {}
  for _, link in ipairs(found) do
    items[#items + 1] = { label = ("%s %s"):format(M.ICON, M.label(link)), value = link }
  end
  require("t3code.pickers").pick({ title = title, items = items, on_select = fn })
end

--- Opens the thread's issue, asking which when it has several; with none, offers to link one.
---@param thread_id string
function M.open_issue(thread_id)
  if #M.links(store.threads[thread_id]) == 0 then
    return M.link(thread_id)
  end
  choose(thread_id, "Issues", function(link)
    M.open(link, thread_id)
  end)
end

--- Unlinks one of the thread's issues, asking which when it has several.
---@param thread_id string
function M.choose_unlink(thread_id)
  if #M.links(store.threads[thread_id]) == 0 then
    return vim.notify("t3code: this thread has no linked issue", vim.log.levels.INFO)
  end
  choose(thread_id, "Unlink an issue", function(link)
    M.unlink(thread_id, link)
  end)
end

return M
