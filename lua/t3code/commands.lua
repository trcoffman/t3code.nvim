-- The command palette: every action the plugin has in one picker. Actions on a thread appear only
-- when there is one open beside the sidebar or in the current window.
local store = require("t3code.store")

local M = {}

---@class t3code.Command
---@field id? string
---@field label string
---@field run fun()
---@field when? fun(thread_id: string|nil, thread: table|nil): boolean

local function thread_ui()
  return require("t3code.ui.thread")
end

---@return t3code.Command[]
local function commands()
  local t3 = require("t3code")
  local settings = require("t3code.settings")
  local function controls(id)
    return thread_ui().controls(id)
  end
  --- The open thread's environment, whose providers the pickers offer.
  local function thread_env()
    return (store.threads[thread_ui().current_thread_id()] or {})._env
  end
  local function approval_pending(_, thread)
    local request = thread and thread.pendingRuntimeRequest
    return request ~= nil and request.kind ~= "user_input"
  end
  local function question_pending(_, thread)
    local request = thread and thread.pendingRuntimeRequest
    return request ~= nil and request.kind == "user_input"
  end
  local function has_thread(id)
    return id ~= nil
  end
  local function jj_capable(id, thread)
    return id ~= nil and thread ~= nil
  end
  local function has_issue(id, thread)
    return id ~= nil and #require("t3code.issues").links(thread) > 0
  end
  local function has_gitlab_mr(id, thread)
    local forge = require("t3code.forge")
    return id ~= nil and thread ~= nil and vim.iter(forge.links(thread)):any(function(link) return forge.kind(link) == "gitlab" end)
  end

  return {
    { id = "threads", label = "Threads: open…", run = function() t3.threads() end },
    { id = "search", label = "Threads: search messages…", run = function() t3.search() end },
    { id = "archived", label = "Threads: archived…", run = function() require("t3code.pickers").threads({ archived = true }) end },
    { id = "new", label = "New thread…", run = function() t3.new_thread() end },
    { id = "envs", label = "Environments: list, reconnect, forget…", run = function() require("t3code.env_ui").manage() end },
    { id = "env-add", label = "Environments: add a remote one…", run = function() require("t3code.env_ui").add() end },
    { id = "sidebar", label = "Sidebar: show or hide the T3 Code tab", run = function() t3.sidebar() end },
    { id = "filter-projects", label = "Sidebar: filter by project…", run = function() require("t3code.ui.filter").pick_projects() end },
    { id = "filter-envs", label = "Sidebar: filter by environment…", run = function() require("t3code.ui.filter").pick_envs() end },
    { id = "filter-clear", label = "Sidebar: show every project and environment", run = function() require("t3code.ui.filter").clear() end },

    { id = "write", label = "Message: write…", when = has_thread, run = function()
      thread_ui().compose(thread_ui().message_opts(thread_ui().current_thread_id()))
    end },
    { id = "stop", label = "Run: stop", when = function(_, thread) return thread ~= nil and thread.activeRunId ~= nil end, run = function()
      t3.interrupt(thread_ui().current_thread_id())
    end },
    { id = "rename", label = "Thread: rename…", when = has_thread, run = function() require("t3code.organize").rename(thread_ui().current_thread_id()) end },
    { id = "settle", label = "Thread: settle or unsettle", when = has_thread, run = function() require("t3code.organize").settle(thread_ui().current_thread_id()) end },
    { id = "snooze", label = "Thread: snooze or wake", when = has_thread, run = function() require("t3code.organize").snooze(thread_ui().current_thread_id()) end },
    { id = "pin", label = "Thread: pin or unpin", when = has_thread, run = function() require("t3code.organize").pin(thread_ui().current_thread_id()) end },
    { id = "group", label = "Thread: add to, move between or leave groups…", when = has_thread, run = function() require("t3code.groups").choose(thread_ui().current_thread_id()) end },
    { id = "unarchive", label = "Thread: unarchive", when = function(_, thread) return thread ~= nil and thread.archived == true end, run = function() require("t3code.organize").unarchive(thread_ui().current_thread_id()) end },
    { id = "answer", label = "Question: answer…", when = question_pending, run = function()
      require("t3code.questions").answer(thread_ui().current_thread_id())
    end },
    { label = "Question: dismiss", when = question_pending, run = function()
      t3.dismiss_question(thread_ui().current_thread_id())
    end },
    { label = "Approval: accept", when = approval_pending, run = function()
      t3.respond(thread_ui().current_thread_id(), "accept")
    end },
    { label = "Approval: accept for the session", when = approval_pending, run = function()
      t3.respond(thread_ui().current_thread_id(), "acceptForSession")
    end },
    { label = "Approval: decline", when = approval_pending, run = function()
      t3.respond(thread_ui().current_thread_id(), "decline")
    end },

    { id = "model", label = "Model: change…", when = has_thread, run = function()
      local c = controls(thread_ui().current_thread_id())
      settings.pick_model(c.get().model, function(selection) c.set("model", selection) end, thread_env())
    end },
    { id = "effort", label = "Effort: change…", when = has_thread, run = function()
      local c = controls(thread_ui().current_thread_id())
      settings.pick_effort(c.get().model, function(selection) c.set("model", selection) end, thread_env())
    end },
    { id = "access", label = "Access: change…", when = has_thread, run = function()
      local c = controls(thread_ui().current_thread_id())
      settings.pick_runtime_mode(c.get().runtime_mode, c.get().model, function(mode) c.set("runtime_mode", mode) end, thread_env())
    end },
    { id = "plan", label = "Plan mode: toggle", when = has_thread, run = function()
      local c = controls(thread_ui().current_thread_id())
      c.set("interaction_mode", c.get().interaction_mode == "plan" and "default" or "plan")
    end },

    { id = "diff", label = "Changes: review…", when = has_thread, run = function() t3.diff(thread_ui().current_thread_id()) end },
    { id = "diff-all", label = "Changes: review everything the thread changed", when = has_thread, run = function()
      t3.diff(thread_ui().current_thread_id(), { whole = true })
    end },
    { id = "history", label = "Changes: file history", when = has_thread, run = function() require("t3code.diff").history(thread_ui().current_thread_id()) end },
    { id = "revset", label = "Revset: choose…", when = jj_capable, run = function() require("t3code.jj").choose_revset(thread_ui().current_thread_id()) end },
    { id = "pr", label = "Pull/merge request: open (octo.nvim / gitlab.nvim)", when = has_thread, run = function() require("t3code.forge").open_pr(thread_ui().current_thread_id()) end },
    { id = "mr-review", label = "Merge request: review in gitlab.nvim", when = has_gitlab_mr, run = function()
      require("t3code.forge").open_pr(thread_ui().current_thread_id(), { review = true })
    end },
    { id = "issue", label = "Issue: open…", when = has_issue, run = function() require("t3code.issues").open_issue(thread_ui().current_thread_id()) end },
    { id = "issue-link", label = "Issue: link one to the thread…", when = has_thread, run = function() require("t3code.issues").link(thread_ui().current_thread_id()) end },
    { id = "issue-unlink", label = "Issue: unlink from the thread…", when = has_issue, run = function() require("t3code.issues").choose_unlink(thread_ui().current_thread_id()) end },
    { id = "panel", label = "Thread panel: show or hide", when = has_thread, run = function() require("t3code.ui.layout").toggle_context() end },

    { id = "restart", label = "Connection: restart", run = function() t3.stop() end },
  }
end

--- Runs one palette action by id, for keymaps. Thread actions say so when no thread is open.
---@param id string
function M.run(id)
  if id == "palette" then
    return M.open()
  end
  require("t3code.pickers").when_ready(function()
    local thread_id = thread_ui().current_thread_id()
    local thread = thread_id and store.threads[thread_id]
    for _, command in ipairs(commands()) do
      if command.id == id then
        if command.when and not command.when(thread_id, thread) then
          return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
        end
        return command.run()
      end
    end
  end)
end

--- Starts a message in the open thread containing the visual selection (or the current line) with
--- its file and line range, for `<leader>as`.
---@param visual boolean
function M.send_context(visual)
  local id = thread_ui().current_thread_id()
  if not id then
    return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
  end
  local buf = vim.api.nvim_get_current_buf()
  local first, last
  if visual then
    first, last = vim.fn.line("v"), vim.fn.line(".")
    if first > last then
      first, last = last, first
    end
    vim.cmd("normal! \27")
  else
    first, last = vim.fn.line("."), vim.fn.line(".")
  end
  local name = vim.api.nvim_buf_get_name(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, first - 1, last, false)
  local root = require("t3code.util").repo_root(name)
  local path = name ~= "" and (root and vim.fs.relpath and vim.fs.relpath(root, name) or vim.fn.fnamemodify(name, ":~")) or "buffer"
  local range = first == last and tostring(first) or ("%d-%d"):format(first, last)
  local text = { ("%s:%s"):format(path, range), "", "```" .. vim.bo[buf].filetype }
  vim.list_extend(text, lines)
  vim.list_extend(text, { "```", "", "" })
  thread_ui().compose(thread_ui().message_opts(id, { text = text }))
end

function M.open()
  require("t3code.pickers").when_ready(function()
    local id = thread_ui().current_thread_id()
    local thread = id and store.threads[id]
    local items = {}
    for _, command in ipairs(commands()) do
      if not command.when or command.when(id, thread) then
        items[#items + 1] = { label = command.label, value = command.run }
      end
    end
    local title = thread and ("T3 commands · " .. thread.title) or "T3 commands"
    require("t3code.pickers").pick({
      title = title,
      items = items,
      on_select = function(run)
        run()
      end,
    })
  end)
end

return M
