-- A finished turn's work, as the desktop app folds it: what each step is called, and the one line
-- ("Worked for 24s · Ran 3 commands and changed 2 files") that stands for all of it.
local M = {}

local T3_SERVERS = { ["t3-code"] = true, t3_code = true, t3code = true, ["t3-code-direct"] = true, t3_code_direct = true }

-- T3 Code's own tools, as the desktop names them. `count` names what a summary counts; without
-- it, a summary counts times.
local T3_TOOLS = {
  t3_project_list = { label = "Listed projects", action = "project-list" },
  t3_project_read = { label = "Read a project", action = "project-read" },
  t3_project_create = { label = "Created a project", action = "project-create", count = { "project", "projects" }, verb = "Created" },
  t3_thread_list = { label = "Listed T3 threads", action = "thread-list" },
  t3_thread_read = { label = "Read a T3 thread", action = "thread-read", count = { "T3 thread", "T3 threads" }, verb = "Read" },
  t3_thread_search = { label = "Searched T3 threads", action = "thread-search" },
  t3_thread_launch = { label = "Launched a project thread", action = "thread-create", count = { "thread", "threads" }, verb = "Created" },
  t3_thread_start = { label = "Started a T3 thread", action = "thread-create", count = { "thread", "threads" }, verb = "Created" },
  create_threads = { label = "Created T3 threads", action = "thread-create", count = { "thread", "threads" }, verb = "Created" },
  t3_thread_send = { label = "Sent to a T3 thread", action = "thread-send", count = { "message", "messages" }, verb = "Sent" },
  t3_thread_wait = { label = "Waited for a T3 thread", action = "thread-wait" },
  t3_thread_interrupt = { label = "Interrupted a T3 thread", action = "thread-interrupt" },
  t3_thread_update = { label = "Updated a T3 thread", action = "thread-update" },
  t3_thread_organize = { label = "Organized T3 threads", action = "thread-organize" },
  t3_background_wait = { label = "Updated background waits", action = "background-wait" },
  delegate_task = { label = "Delegated a child task", action = "delegate", count = { "task", "tasks" }, verb = "Delegated" },
  task_status = { label = "Got delegated task status", action = "task-status" },
  task_cancel = { label = "Cancelled a delegated task", action = "task-cancel" },
  orchestrator_capabilities = { label = "Got orchestration capabilities", action = "capabilities" },
  link_pull_request = { label = "Linked a pull request", action = "link-pr", count = { "pull request", "pull requests" }, verb = "Linked" },
  link_pull_requests = { label = "Linked pull requests", action = "link-pr", count = { "pull request", "pull requests" }, verb = "Linked" },
  watch_pull_request = { label = "Watching a pull request", action = "watch-pr", count = { "pull request", "pull requests" }, verb = "Watching" },
  unwatch_pull_request = { label = "Stopped watching a pull request", action = "unwatch-pr" },
  schedule_task = { label = "Scheduled a task", action = "schedule-create", count = { "task", "tasks" }, verb = "Scheduled" },
  request_secret = { label = "Asked for a secret", action = "secret-request" },
  send_to_user = { label = "Showed you a message", action = "send-to-user", count = { "message", "messages" }, verb = "Showed you" },
  html_preview = { label = "Previewed HTML", action = "html-preview" },
  html_render = { label = "Rendered HTML", action = "html-render" },
}

-- Provider tools, by name, and what the desktop counts them as.
local TOOL_ACTIONS = {
  Read = "read", NotebookRead = "read", read_file = "read", view = "read",
  Edit = "edit", MultiEdit = "edit", Write = "edit", NotebookEdit = "edit", apply_patch = "edit",
  Bash = "command", shell = "command",
  Grep = "code-search", Glob = "code-search", LS = "code-search",
  WebSearch = "search", WebFetch = "search",
  Agent = "delegate", Task = "delegate",
}

-- Changing things outranks looking at them, and anything is named before "other".
local PRIORITY = { command = 0, edit = 0, delegate = 0, ["thread-create"] = 0, ["thread-send"] = 0, ["thread-interrupt"] = 0,
  ["project-create"] = 0, ["schedule-create"] = 0, ["task-cancel"] = 0, ["link-pr"] = 0, other = 2 }

local function plural(count, one, many)
  return ("%d %s"):format(count, count == 1 and one or many)
end

--- `mcp__server__tool` as its server and tool.
local function mcp(name)
  if type(name) ~= "string" then
    return nil
  end
  return name:match("^mcp__(.-)__(.+)$")
end

---@param item table a dynamic_tool turn item
---@return table|nil
local function t3_tool(item)
  local server, tool = mcp(item.toolName or item.title)
  if server and T3_SERVERS[server] then
    return T3_TOOLS[tool] or { label = tool:gsub("^t3_", ""):gsub("_", " "), action = "t3:" .. tool }
  end
end

--- What a step is called on its row: the desktop's name for T3 Code's tools, `server: tool` for
--- another MCP server's, else the provider's own title.
---@param item table
---@return string
function M.label(item)
  local t3 = t3_tool(item)
  if t3 then
    return t3.label
  end
  local title = item.title or item.toolName or "tool"
  local server, tool = mcp(title)
  if server then
    return ("%s: %s"):format(server:gsub("^claude_ai_", ""), tool)
  end
  return title
end

--- The action a step counts toward in a summary, and its file for edits. nil: not counted.
---@param item table
---@return string|nil action, string|nil file
local function action(item)
  local kind = item.type
  if kind == "command_execution" then
    if item.title == "Workspace ready" then
      return nil
    end
    return "command"
  elseif kind == "file_change" then
    return "edit", item.fileName
  elseif kind == "file_search" then
    return "code-search"
  elseif kind == "web_search" then
    return (item.title or ""):lower():find("grep", 1, true) and "code-search" or "search"
  elseif kind == "thread_created" then
    return "thread-create"
  elseif kind == "subagent" then
    return "delegate"
  elseif kind == "dynamic_tool" then
    local t3 = t3_tool(item)
    if t3 then
      return t3.action
    end
    return TOOL_ACTIONS[item.toolName or ""] or "other"
  elseif kind == "reasoning" or kind == "assistant_message" or kind == "todo_list" or kind == "approval_request"
    or kind == "system_notice" or kind == "user_input_request" then
    return nil
  end
  return "other"
end

local LABELS = {
  read = function(n) return "Read " .. plural(n, "file", "files") end,
  edit = function(n) return "Changed " .. plural(n, "file", "files") end,
  command = function(n) return "Ran " .. plural(n, "command", "commands") end,
  ["code-search"] = function(n) return ("Searched code %s"):format(plural(n, "time", "times")) end,
  search = function(n) return ("Searched the web %s"):format(plural(n, "time", "times")) end,
  ["thread-create"] = function(n) return "Created " .. plural(n, "thread", "threads") end,
  delegate = function(n) return "Delegated " .. plural(n, "task", "tasks") end,
  other = function(n) return "Used " .. plural(n, "tool", "tools") end,
}

---@param key string
---@param group { count: integer, files: table<string, true>, unnamed: integer, t3: table|nil }
local function action_label(key, group)
  if key == "edit" then
    return LABELS.edit(vim.tbl_count(group.files) + group.unnamed)
  elseif LABELS[key] then
    return LABELS[key](group.count)
  end
  local t3 = group.t3 or {}
  if t3.count then
    return ("%s %s"):format(t3.verb, plural(group.count, t3.count[1], t3.count[2]))
  end
  return ("%s %s"):format(t3.label or key, plural(group.count, "time", "times"))
end

--- What a turn's work did, in a sentence: its two most telling actions, and how many others.
--- "Listed projects 1 time, created 1 thread, and performed 2 other actions".
---@param items table[]
---@return string
function M.summary(items)
  local groups, order, counted, thought = {}, {}, 0, false
  for _, item in ipairs(items) do
    local key, file = action(item)
    thought = thought or item.type == "reasoning"
    if key then
      counted = counted + 1
      local group = groups[key]
      if not group then
        group = { key = key, index = #order + 1, count = 0, files = {}, unnamed = 0, t3 = item.type == "dynamic_tool" and t3_tool(item) or nil }
        groups[key], order[#order + 1] = group, group
      end
      group.count = group.count + 1
      if key == "edit" then
        if file then
          group.files[file] = true
        else
          group.unnamed = group.unnamed + 1
        end
      end
    end
  end
  if counted == 0 then
    return thought and "Thought" or ""
  end
  local ranked = vim.list_slice(order)
  table.sort(ranked, function(a, b)
    local pa, pb = PRIORITY[a.key] or 1, PRIORITY[b.key] or 1
    if pa ~= pb then
      return pa < pb
    end
    return a.index < b.index
  end)
  local selected = vim.list_slice(ranked, 1, 2)
  table.sort(selected, function(a, b)
    return a.index < b.index
  end)
  local labels, shown = {}, 0
  for _, group in ipairs(selected) do
    labels[#labels + 1] = action_label(group.key, group)
    shown = shown + group.count
  end
  if counted > shown then
    labels[#labels + 1] = ("Performed %d other %s"):format(counted - shown, counted - shown == 1 and "action" or "actions")
  end
  for i = 2, #labels do
    labels[i] = labels[i]:sub(1, 1):lower() .. labels[i]:sub(2)
  end
  if #labels < 3 then
    return table.concat(labels, " and ")
  end
  return table.concat(labels, ", ", 1, #labels - 1) .. ", and " .. labels[#labels]
end

--- Seconds since an arbitrary epoch, for differences between two of the server's ISO times.
---@param iso any
---@return number|nil
function M.seconds(iso)
  if type(iso) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):([%d.]+)")
  if not y then
    return nil
  end
  local whole = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = 0, isdst = false })
  return whole + tonumber(s)
end

--- As the desktop writes an elapsed time: 840ms, 4.2s, 24s, 3m 5s, 1h 2m 0s.
---@param seconds number
---@return string
function M.duration(seconds)
  local ms = seconds * 1000
  if ms < 0 then
    return "0ms"
  elseif ms < 1000 then
    return ("%dms"):format(math.max(1, math.floor(ms + 0.5)))
  elseif ms < 10000 then
    local tenths = math.floor(ms / 100 + 0.5) / 10
    return (tenths == math.floor(tenths) and "%ds" or "%.1fs"):format(tenths)
  end
  local total = math.floor(seconds + 0.5)
  if total < 60 then
    return total .. "s"
  end
  local hours, minutes, secs = math.floor(total / 3600), math.floor(total % 3600 / 60), total % 60
  local parts = {}
  if hours > 0 then
    parts[#parts + 1] = hours .. "h"
  end
  if minutes > 0 then
    parts[#parts + 1] = minutes .. "m"
  end
  if secs > 0 or minutes > 0 then
    parts[#parts + 1] = secs .. "s"
  end
  return table.concat(parts, " ")
end

--- The gist of a piece of Markdown on one line: its leading bold heading, else its first sentence.
---@param markdown string|nil
---@param max integer|nil
---@return string
function M.gist(markdown, max)
  markdown = markdown or ""
  local heading = markdown:match("^%s*%*%*([^*\r\n]+)%*%*[ \t]*\r?\n") or markdown:match("^%s*%*%*([^*\r\n]+)%*%*%s*$")
  local text = (heading or markdown)
    :gsub("!?%[([^%]]*)%]%([^)]*%)", "%1")
    :gsub("\n[ \t]*[#*+-]+[ \t]+", "\n")
    :gsub("^[ \t]*[#*+-]+[ \t]+", "")
    :gsub("`+", "")
    :gsub("%*%*", "")
    :gsub("~~", "")
    :gsub("%s+", " ")
  text = vim.trim(text)
  if not heading then
    local stop = text:find("[.?!][\"')]?%s")
    text = stop and text:sub(1, (text:find("%s", stop)) - 1) or text
  end
  max = max or 100
  if vim.fn.strchars(text) > max then
    text = vim.trim(vim.fn.strcharpart(text, 0, max - 1)) .. "…"
  end
  return text
end

return M
