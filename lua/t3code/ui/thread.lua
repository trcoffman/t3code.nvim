-- A thread as a markdown buffer (so render-markdown.nvim and friends apply) fed by the thread
-- stream. The buffer is read-only; messages go through the composer split.
local store = require("t3code.store")
local util = require("t3code.util")
local mouse = require("t3code.ui.mouse")
local work = require("t3code.ui.work")

local M = {}

local ns = vim.api.nvim_create_namespace("t3code")
local RENDER_MS = 50 -- streaming deltas arrive faster than anyone reads
local REFETCH_MS = 300
local OUTPUT_TAIL = 15

---@class t3code.ThreadView
---@field thread_id string
---@field buf integer
---@field items table[]            turn items in display order
---@field index table<string, integer>
---@field stream { cancel: fun() }|nil
---@field render_timer uv.uv_timer_t|nil
---@field refetch_timer uv.uv_timer_t|nil
---@field projection table|nil
---@field folds { [1]: integer, [2]: integer }[]  line ranges of the folds: finished turns' work, and the steps in it
---@field fold_levels table<integer, string>  each line's 'foldexpr' level
---@field fold_text table<integer, string>  what a closed fold shows, by its first line, when its line does not say it
---@field targets table<integer, table>  line -> what a click on it does
---@field box { pending: boolean, [integer]: { segments: table[], sep: string } }|nil  the composer box's rows, by row under the last line
---@field chosen table<string, any>  settings picked here that the shell has not caught up with

---@type table<string, t3code.ThreadView>
local views = {}
local last_shown ---@type string|nil the thread most recently put in the content window
local schedule_render ---@type fun(view: t3code.ThreadView) defined below; renderers ask for a redraw

local function quote(text, max)
  local lines = util.lines(text)
  local out = {}
  for i = 1, math.min(#lines, max or #lines) do
    out[#out + 1] = "> " .. lines[i]
  end
  if max and #lines > max then
    out[#out + 1] = ("> … (%d more lines)"):format(#lines - max)
  end
  return out
end

local function tail(text, count)
  local lines = util.lines((text or ""):gsub("\n+$", ""))
  if #lines <= count then
    return lines
  end
  local out = { ("… (%d earlier lines)"):format(#lines - count) }
  vim.list_extend(out, vim.list_slice(lines, #lines - count + 1))
  return out
end

--- Inline code that holds any text: fenced by more backticks than the text's longest run of them.
local function code(text)
  local longest = 0
  for run in text:gmatch("`+") do
    longest = math.max(longest, #run)
  end
  local pad = (text:find("^`") or text:find("`$")) and " " or ""
  local fence = ("`"):rep(longest + 1)
  return fence .. pad .. text .. pad .. fence
end

--- A tool's input or output as text: a string as it is, anything else as JSON on one line.
---@return string|nil
local function detail(value)
  if value == nil or value == vim.NIL then
    return nil
  end
  if type(value) ~= "string" then
    local ok, json = pcall(vim.json.encode, value)
    value = ok and json or vim.inspect(value)
    if value == "{}" or value == "[]" then
      return nil
    end
    -- One line, which wraps; cut short, since the step's name says what it was.
    if vim.fn.strchars(value) > 400 then
      value = vim.fn.strcharpart(value, 0, 399) .. "…"
    end
  end
  value = vim.trim((value:gsub("\r\n?", "\n")))
  return value ~= "" and value or nil
end

local root ---@type string|nil the open thread's checkout, so paths read relative to it

local function relative(text)
  if not root or not text then
    return text
  end
  return (text:gsub(vim.pesc(root) .. "/", ""))
end

--- Each renderer returns the item's lines. Types without one still show up, as a single line.
local renderers = {
  user_message = function(item, view)
    local lines = { "## You", "" }
    -- A message sent while the agent works: a steer is read between its steps, so it can still be
    -- waiting; a queued one starts its own turn after the current one.
    local intent = item.inputIntent
    if intent == "steer" or intent == "promoted_queued_to_steer" then
      lines[#lines + 1] = item.status == "pending" and "*↪ Steer · waiting to be read*"
        or intent == "steer" and "*↪ Steer*"
        or "*↪ Steer · promoted from the queue*"
      lines[#lines + 1] = ""
    elseif intent == "queued_turn" and item.status == "pending" then
      lines[#lines + 1] = "*◌ Queued · starts after the current turn*"
      lines[#lines + 1] = ""
    end
    -- The composer's `[Image #1]` markers would read as links; show them as the code they are.
    vim.list_extend(lines, util.lines((item.text or ""):gsub("%[Image #(%d+)%]", "`[Image #%1]`")))
    local images = require("t3code.attachments")
    local draw = images.can_display()
    local thread = store.threads[view.thread_id]
    for i, attachment in ipairs(item.attachments or {}) do
      lines[#lines + 1] = i == 1 and "" or nil
      -- snacks.image draws a markdown image in place; without it, or until a remote environment's
      -- image has been fetched, name the file.
      local path = draw
        and attachment.type == "image"
        and images.image_path(attachment, thread and thread._env, function()
          schedule_render(view)
        end)
      lines[#lines + 1] = path and ("![%s](%s)"):format(attachment.name, path) or ("󰋩 `%s`"):format(attachment.name or attachment.type)
    end
    return lines
  end,
  assistant_message = function(item, view)
    local lines = { "## Assistant" .. (item.streaming and " ▍" or ""), "" }
    local text = item.text or ""
    local images = require("t3code.attachments")
    if not item.streaming and images.can_display() then
      -- An agent's image is a Markdown image whose path the server resolves, not always a file here:
      -- a remote environment's, or one a bridge made up for an agent's reply. Point each
      -- at a copy snacks.image can draw; until it arrives, name the file.
      local thread = store.threads[view.thread_id]
      text = text:gsub("!%[([^%]\n]*)%]%((<?)([^)>\n]+)>?%)", function(alt, bracket, target)
        local path = bracket == "<" and target or target:match("^%S+") -- drop a `"title"`
        if not path or path:match("^%a[%w+.-]*:") then
          return nil -- a URL (https:, data:): snacks.image fetches it, or it isn't ours to resolve
        end
        local file = images.media_path(path, view.thread_id, thread and thread._env, function()
          schedule_render(view)
        end)
        local name = alt ~= "" and alt or vim.fs.basename(path)
        return file and ("![%s](%s)"):format(name, file) or ("󰋩 `%s`"):format(name)
      end)
    end
    -- Trailing blank lines would stack on the one between items.
    vim.list_extend(lines, util.lines((text:gsub("%s+$", ""))))
    return lines
  end,
  reasoning = function(item)
    if item.streaming then
      -- A fixed height while it streams; the reasoning's own length would move everything below.
      local last = util.lines(item.text or "")
      local text = vim.trim(last[#last] or "")
      return { "> *thinking* ▍ " .. (#text > 90 and text:sub(1, 90) .. "…" or text) }
    end
    -- Folded to its gist, so it can be whole.
    local lines = { "> *thinking*" }
    vim.list_extend(lines, quote(item.text))
    return lines
  end,
  dynamic_tool = function(item)
    -- Folded to its name, over what it was given and what it gave back.
    local lines = { "· " .. relative(work.label(item)) }
    local input = detail(item.input)
    if input then
      lines[#lines + 1] = "> " .. relative(input)
    end
    local output = not item.outputOmitted and detail(item.output)
    if output then
      lines[#lines + 1] = input and ">" or nil
      for _, line in ipairs(tail(output, OUTPUT_TAIL)) do
        lines[#lines + 1] = "> " .. relative(line)
      end
    end
    return lines
  end,
  command_execution = function(item)
    if item.title == "Workspace ready" then
      return { "· Workspace ready" }
    end
    -- A quote, not a fence: a closed fold over a fenced block shows the renderer's code bar, not the command.
    -- Every line of it: a heredoc's fences, tables and headings would otherwise be the transcript's
    -- own Markdown, and a fence they leave open runs to the end of the thread.
    local lines = {}
    for i, line in ipairs(util.lines(((item.input or ""):gsub("\r\n?", "\n")))) do
      lines[i] = (i == 1 and "> $ " or "> ") .. line
    end
    if item.status == "running" then
      lines[#lines] = lines[#lines] .. "  ▍"
    end
    -- The server can leave a finished command's output off the stream.
    if item.output and item.output:find("%S") then
      for _, line in ipairs(tail(item.output, OUTPUT_TAIL)) do
        lines[#lines + 1] = "> " .. line
      end
    end
    if item.exitCode and item.exitCode ~= 0 then
      lines[#lines + 1] = ("> *exit %d*"):format(item.exitCode)
    end
    return lines
  end,
  file_change = function(item)
    local stats = (item.additions or item.deletions) and ("  (+%d −%d)"):format(item.additions or 0, item.deletions or 0) or ""
    return { ("✎ `%s`%s"):format(relative(item.fileName), stats) }
  end,
  approval_request = function(item)
    -- Often a command, so it can run to many lines: the first names it, a quote holds it whole.
    local what = util.lines((relative(item.prompt or item.reason or item.requestKind or ""):gsub("\r\n?", "\n")))
    local first = code(what[1] .. (#what > 1 and " …" or ""))
    if item.status == "waiting" then
      local lines = { ("### ⚠ Approval needed: %s"):format(first), "" }
      if #what > 1 then
        vim.list_extend(lines, quote(table.concat(what, "\n")))
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = "*`a` accept · `A` accept for session · `d` decline*"
      return lines
    end
    return { ("✓ Answered: %s"):format(first) }
  end,
  user_input_request = function(item)
    local waiting = item.status == "waiting" or (item.questionAnswer == nil and item.status ~= "completed" and item.status ~= "cancelled")
    local lines = { waiting and "### ❓ The agent is asking" or "### ❓ Question" }
    local given = item.questionAnswer and item.questionAnswer.answers or {}
    for _, question in ipairs(item.questions or {}) do
      vim.list_extend(lines, { "", ("**%s** · %s"):format(question.header, question.question) })
      local answer = given[question.id]
      if type(answer) == "table" and answer.answers then
        answer = answer.answers
      end
      if waiting then
        for i, option in ipairs(question.options or {}) do
          local detail = option.description ~= "" and (" · " .. option.description) or ""
          lines[#lines + 1] = ("%d. %s%s"):format(i, option.label, detail)
        end
        if question.multiSelect then
          lines[#lines + 1] = "*choose any number*"
        end
      elseif answer ~= nil then
        lines[#lines + 1] = "> " .. (type(answer) == "table" and table.concat(answer, ", ") or tostring(answer))
      end
    end
    if waiting then
      vim.list_extend(lines, { "", "*`a` answer · `d` dismiss*" })
    elseif item.status == "cancelled" then
      lines[#lines + 1] = "*dismissed*"
    end
    return lines
  end,
  proposed_plan = function(item)
    local lines = { "### Proposed plan" .. (item.streaming and " ▍" or ""), "" }
    vim.list_extend(lines, util.lines((item.markdown or ""):gsub("%s+$", "")))
    return lines
  end,
  todo_list = function(item, view)
    local steps = item.steps or {}
    if #steps == 0 then
      return {}
    end
    -- The server leaves a step "running" when its run stops early, so only a working thread has one.
    local thread = store.threads[view.thread_id]
    local working = thread ~= nil and thread.activeRunId ~= nil
    local done, current, next_up = 0, nil, nil
    local list = {}
    for _, step in ipairs(steps) do
      local text = step.text:gsub("%s+", " ")
      local running = working and step.status == "running"
      if step.status == "completed" then
        done = done + 1
      elseif running then
        current = current or text
      else
        next_up = next_up or text
      end
      list[#list + 1] = ("- [%s] %s%s"):format(step.status == "completed" and "x" or " ", text, running and " · *in progress*" or "")
    end
    local at = current or next_up
    local lines = { ("· Tasks %d/%d%s"):format(done, #steps, at and (" · " .. at) or "") }
    if item.explanation and vim.trim(item.explanation) ~= "" then
      vim.list_extend(lines, quote(vim.trim(item.explanation)))
      lines[#lines + 1] = ""
    end
    vim.list_extend(lines, list)
    return lines
  end,
  error = function(item)
    return { "### ✗ Error", "", item.message or item.text or "" }
  end,
  system_notice = function(item)
    return { "*" .. (item.text or item.message or "notice") .. "*" }
  end,
  checkpoint = function(item)
    local count = #(item.files or {})
    if count == 0 then
      return {}
    end
    return { ("◆ checkpoint (%d file%s)  — `D` to diff"):format(count, count == 1 and "" or "s") }
  end,
}

--- A buffer line cannot hold a newline; renderers pass through text the server wrote.
---@param lines string[]
local function flatten(lines)
  local flat = {}
  for _, line in ipairs(lines) do
    if line:find("[\r\n]") then
      vim.list_extend(flat, vim.split((line:gsub("\r\n?", "\n")), "\n", { plain = true }))
    else
      flat[#flat + 1] = line
    end
  end
  return flat
end

-- Steps folded on their own: their first line names them.
local FOLDED = { command_execution = true, todo_list = true, reasoning = true, dynamic_tool = true }

-- What a finished turn's work fold leaves out, as the desktop's does: the prompt, the answer, and
-- what is there to be read or answered.
local SHOWN = {
  user_message = true, proposed_plan = true, user_input_request = true, error = true, checkpoint = true,
  notification = true, compaction = true, handoff = true, fork = true, run_interrupt_request = true, run_interrupt_result = true,
}

-- A run in one of these is still under way.
local UNDER_WAY = { preparing = true, queued = true, starting = true, running = true, waiting = true }

--- What a closed fold over one step shows, when its first line does not say it well.
---@param item table
---@return string|nil
local function step_text(item)
  if item.type == "reasoning" then
    local gist = work.gist(item.text)
    return "Thought" .. (gist ~= "" and (" · " .. gist) or "")
  elseif item.type == "assistant_message" then
    return work.gist(item.text)
  elseif item.type == "dynamic_tool" then
    return relative(work.label(item))
  end
end

---@param view t3code.ThreadView
---@return string[] lines
---@return { lines: table<integer, string>, folds: { [1]: integer, [2]: integer }[], text: table<integer, string>, headers: integer[] } folds
---  each line's fold level for 'foldexpr', each fold's range, what a closed one shows, and the work folds' first lines
---@return table<integer, { key: string|nil, keys: boolean|nil, file: string|nil }> targets  what a click on a line does
local function render_lines(view)
  local thread = store.threads[view.thread_id]
  local lines, targets = {}, {}
  local folds = { lines = {}, folds = {}, text = {}, headers = {} }
  if #view.items == 0 then
    lines[1] = "*Loading…*"
  end
  root = thread and store.checkout(thread) or nil
  if view.thread_id == last_shown then
    require("t3code.ui.layout").set_cwd(root)
  end

  local runs = {}
  for _, run in ipairs(view.projection and view.projection.runs or {}) do
    runs[run.id] = run
  end
  -- A finished run's answer is the last thing it said; what it said before is part of its work.
  -- A run under way shows only its latest step: everything before it is work.
  local answer, latest = {}, {}
  for _, item in ipairs(view.items) do
    if item.runId and not SHOWN[item.type] then
      latest[item.runId] = item.id
      if item.type == "assistant_message" then
        answer[item.runId] = item.id
      end
    end
  end
  local function under_way(run_id)
    if thread and thread.activeRunId == run_id then
      return true
    end
    local run = runs[run_id]
    return run ~= nil and UNDER_WAY[run.status] == true
  end
  local function is_work(item)
    if not item.runId or SHOWN[item.type] or item.streaming then
      return false
    end
    if item.type == "approval_request" and item.status == "waiting" then
      return false
    end
    local run = runs[item.runId]
    if run and run.status == "interrupted" then
      return false -- stopped partway, as the desktop leaves it: what it got to is all there is
    end
    if under_way(item.runId) then
      -- What the agent says as it goes stays in view, as the desktop's does: it is what it is doing.
      return item.type ~= "assistant_message" and item.id ~= latest[item.runId] and item.status ~= "running" and item.status ~= "pending"
    end
    return answer[item.runId] ~= item.id
  end

  local function fold(first, last, level, text)
    folds.lines[first] = ">" .. level
    for lnum = first + 1, last do
      folds.lines[lnum] = tostring(level)
    end
    folds.folds[#folds.folds + 1] = { first, last }
    folds.text[first] = text
  end

  --- Adds an item's lines; inside a work fold, `level` is 1 and `blank` ends a step that needs one.
  local function add(item, level, blank)
    local render = renderers[item.type]
    local item_lines
    if level and item.type == "assistant_message" then
      -- Said along the way: a quote, which no Markdown in it can leak out of.
      item_lines = quote(table.concat(vim.list_slice(render(item, view), 3), "\n"))
    else
      item_lines = flatten(render and render(item, view) or { ("· %s"):format(item.type:gsub("_", " ")) })
    end
    if #item_lines == 0 then
      return
    end
    local start = #lines + 1
    if item.type == "file_change" and item.fileName then
      targets[start] = { file = item.fileName }
    elseif item.type == "checkpoint" then
      targets[start] = { key = "D" }
    elseif item.type == "approval_request" or item.type == "user_input_request" then
      for i, line in ipairs(item_lines) do
        if line:match("^%*`%a`") then
          targets[start + i - 1] = { keys = true } -- "*`a` accept · `d` decline*": each names its key
        elseif item.type == "user_input_request" and line:match("^%d+%. ") then
          targets[start + i - 1] = { key = "a" } -- an option: answering starts with the picker
        end
      end
    end
    vim.list_extend(lines, item_lines)
    if level then
      -- One step to a row: only a quote needs a blank line after it, or the next row would join it.
      local block = #item_lines > 1 or item_lines[1]:match("^>") ~= nil
      if block and blank then
        lines[#lines + 1] = ""
      end
      if #lines > start then
        fold(start, #lines, 2, step_text(item))
      else
        folds.lines[start] = "1"
      end
    else
      if FOLDED[item.type] and #item_lines > 1 then
        fold(start, #lines, 1, step_text(item))
      end
      lines[#lines + 1] = ""
    end
  end

  local seen_run = {}
  local i = 1
  while i <= #view.items do
    local item = view.items[i]
    if not is_work(item) then
      add(item)
      i = i + 1
    else
      -- The steps of one run up to the next thing that is shown, under a line that stands for them.
      local group, j = {}, i
      while j <= #view.items and is_work(view.items[j]) and view.items[j].runId == item.runId do
        group[#group + 1] = view.items[j]
        j = j + 1
      end
      local run = runs[item.runId]
      local label, thought
      if under_way(item.runId) then
        -- The steps since the agent last said something are what it is working on now: their line
        -- says so, with its latest thought. No time: it would stand still between steps.
        local trailing, live = true, nil
        for k = j, #view.items do
          local later = view.items[k]
          if later.runId == item.runId and later.type == "assistant_message" then
            trailing = false
          end
          if later.id == latest[item.runId] then
            live = later
          end
        end
        if trailing then
          label = "Working"
          if not (live and live.type == "reasoning") then
            for k = #group, 1, -1 do
              if group[k].type == "reasoning" and work.gist(group[k].text) ~= "" then
                thought = work.gist(group[k].text)
                break
              end
            end
          end
        end
      elseif not seen_run[item.runId] then
        -- The run's whole time, its answer included, as the desktop counts it.
        local from = work.seconds(run and (run.startedAt or run.requestedAt)) or work.seconds(group[1].startedAt or group[1].updatedAt)
        local to = work.seconds(run and run.completedAt)
        if not to then
          for _, other in ipairs(view.items) do
            if other.runId == item.runId then
              to = math.max(to or 0, work.seconds(other.completedAt or other.updatedAt) or 0)
            end
          end
        end
        label = (from and to and to >= from) and ("Worked for " .. work.duration(to - from)) or "Worked"
      else
        -- After a steer: the time since it.
        local from = work.seconds(group[1].startedAt or group[1].updatedAt)
        local to = work.seconds(group[#group].completedAt or group[#group].updatedAt)
        label = (from and to and to >= from) and ("Continued for " .. work.duration(to - from)) or "Continued"
      end
      seen_run[item.runId] = true
      local parts = {}
      for _, part in ipairs({ label or false, thought or false, work.summary(group) }) do
        if part and part ~= "" then
          parts[#parts + 1] = part
        end
      end
      local header = #parts > 0 and table.concat(parts, " · ") or "Steps"

      local start = #lines + 1
      lines[start] = "▾ " .. header
      folds.headers[#folds.headers + 1] = start
      for k, step in ipairs(group) do
        add(step, 1, k < #group)
      end
      -- Its steps have set their own levels, inside this one.
      folds.lines[start] = ">1"
      folds.folds[#folds.folds + 1] = { start, #lines }
      folds.text[start] = header
      lines[#lines + 1] = ""
      i = j
    end
  end
  return lines, folds, targets
end

local HINT_SEP, CHIP_SEP = "  ·  ", " · "

--- The desktop composer, as a placeholder under the transcript: what it would send with, and the key.
---@param view t3code.ThreadView
---@param last integer the transcript's last line
---@param win integer|nil
local function composer_hint(view, last, win)
  vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
  local thread = store.threads[view.thread_id]
  if not thread or last < 1 then
    return
  end
  -- The text's width: the layout pads the window on the left.
  local cols = win and (vim.api.nvim_win_get_width(win) - require("t3code.ui.layout").padding(win)) or 80
  local width = math.max(30, cols - 4)
  local function row(text, hl)
    local pad = math.max(0, width - 2 - vim.fn.strdisplaywidth(text))
    return { { "│ ", "FloatBorder" }, { text .. (" "):rep(pad), hl }, { " │", "FloatBorder" } }
  end
  -- Each segment carries the key a click on it presses.
  local hint
  if thread.pendingRuntimeRequest and thread.pendingRuntimeRequest.kind == "user_input" then
    hint = { { "Question" }, { "a answer", "a" }, { "d dismiss", "d" } }
  elseif thread.pendingRuntimeRequest then
    hint = { { "Approval needed" }, { "a accept", "a" }, { "A for session", "A" }, { "d decline", "d" } }
  elseif thread.activeRunId then
    hint = { { "Working…", "i" }, { "i to steer or queue", "i" }, { "<C-c> to stop", "<C-c>" } }
  else
    hint = { { "Ask for follow-up changes", "i" }, { "i to write", "i" } }
  end
  local chips = require("t3code.settings").parts(require("t3code").thread_settings(view.thread_id, view.chosen), thread._env)
  -- Rows of the box under the transcript's last line: the border, these two, the border.
  view.box = {
    pending = thread.pendingRuntimeRequest ~= nil,
    [2] = { segments = hint, sep = HINT_SEP },
    [3] = { segments = chips, sep = CHIP_SEP },
  }
  vim.api.nvim_buf_set_extmark(view.buf, ns, last - 1, 0, {
    virt_lines = {
      { { "╭" .. ("─"):rep(width) .. "╮", "FloatBorder" } },
      row(mouse.join(hint, HINT_SEP), thread.pendingRuntimeRequest and "WarningMsg" or "Comment"),
      row(mouse.join(chips, CHIP_SEP), "Special"),
      { { "╰" .. ("─"):rep(width) .. "╯", "FloatBorder" } },
    },
  })
end

--- What a click on the composer box presses: `below` rows under the last line, at window column `col`.
---@param view t3code.ThreadView
---@param below integer
---@param col integer
---@return string|nil
local function box_key(view, below, col)
  local box = view.box
  if not box or below < 1 or below > 4 then
    return nil
  end
  local row = box[below]
  -- The row starts with "│ ".
  local key, on_segment = nil, false
  if row then
    key, on_segment = mouse.key_at(row.segments, row.sep, col - 2)
  end
  -- Anywhere else in the box opens the composer, as clicking the desktop's does, unless a request
  -- is waiting on an answer.
  if not on_segment and not box.pending then
    return "i"
  end
  return key
end

---@param view t3code.ThreadView
local function render(view)
  if not vim.api.nvim_buf_is_valid(view.buf) then
    return
  end
  local lines, folds, targets = render_lines(view)
  view.folds, view.fold_levels, view.fold_text, view.targets = folds.folds, folds.lines, folds.text, targets
  local thread = store.threads[view.thread_id]
  local name = ("t3code://%s [%s]"):format(((thread and thread.title) or "thread"):gsub("[/\n]", " "), view.thread_id:sub(-6))
  if vim.api.nvim_buf_get_name(view.buf) ~= name then
    pcall(vim.api.nvim_buf_set_name, view.buf, name)
  end
  local wins = vim.fn.win_findbuf(view.buf)
  -- Follow the stream only for windows already at the end.
  local following = {}
  local count = vim.api.nvim_buf_line_count(view.buf)
  for _, win in ipairs(wins) do
    following[win] = vim.api.nvim_win_get_cursor(win)[1] >= count - 1
  end
  -- Replace only the lines that changed: rewriting the whole buffer on every streamed delta makes
  -- the viewport jump, even for the text above the change.
  local old = vim.api.nvim_buf_get_lines(view.buf, 0, -1, false)
  local first = 0
  while first < #old and first < #lines and old[first + 1] == lines[first + 1] do
    first = first + 1
  end
  local old_end, new_end = #old, #lines
  while old_end > first and new_end > first and old[old_end] == lines[new_end] do
    old_end, new_end = old_end - 1, new_end - 1
  end
  vim.bo[view.buf].modifiable = true
  if old_end > first or new_end > first then
    vim.api.nvim_buf_set_lines(view.buf, first, old_end, false, vim.list_slice(lines, first + 1, new_end))
  end
  -- Neovim works fold levels out again only around lines that change, so a line whose text stays
  -- while its level moves (a step going into a work fold) keeps the old one. Rewrite those.
  for _, win in ipairs(wins) do
    -- nvim_win_call hands back one value.
    local stale = vim.api.nvim_win_call(win, function()
      local lo, hi
      for lnum = 1, #lines do
        local want = tonumber(((folds.lines[lnum] or "0"):gsub("^>", "")))
        if vim.fn.foldlevel(lnum) ~= want then
          lo, hi = lo or lnum, lnum
        end
      end
      return lo and { lo, hi } or nil
    end)
    if stale then
      vim.api.nvim_buf_set_lines(view.buf, stale[1] - 1, stale[2], false, vim.list_slice(lines, stale[1], stale[2]))
    end
  end
  vim.bo[view.buf].modifiable = false
  vim.bo[view.buf].modified = false
  composer_hint(view, #lines, wins[1])
  -- An open work fold's first line is a heading for its steps, not something the agent said.
  for _, lnum in ipairs(folds.headers) do
    vim.api.nvim_buf_set_extmark(view.buf, ns, lnum - 1, 0, { end_col = #lines[lnum], hl_group = "Comment" })
  end
  for _, win in ipairs(wins) do
    if following[win] then
      vim.api.nvim_win_set_cursor(win, { #lines, 0 })
    end
  end
end

---@param view t3code.ThreadView
function schedule_render(view)
  if view.render_timer then
    return
  end
  local timer = assert(vim.uv.new_timer())
  view.render_timer = timer
  timer:start(
    RENDER_MS,
    0,
    vim.schedule_wrap(function()
      timer:close()
      view.render_timer = nil
      render(view)
    end)
  )
end

---@param view t3code.ThreadView
local function set_projection(view, projection)
  view.projection = projection
  view.items, view.index = {}, {}
  local visible = vim.deepcopy(projection.visibleTurnItems or {})
  table.sort(visible, function(a, b)
    return a.position < b.position
  end)
  local source = #visible > 0 and vim.tbl_map(function(entry)
    return entry.item
  end, visible) or projection.turnItems or {}
  for _, item in ipairs(source) do
    view.items[#view.items + 1] = item
    view.index[item.id] = #view.items
  end
end

---@param view t3code.ThreadView
local function refetch(view)
  if view.refetch_timer then
    return
  end
  local timer = assert(vim.uv.new_timer())
  view.refetch_timer = timer
  timer:start(
    REFETCH_MS,
    0,
    vim.schedule_wrap(function()
      timer:close()
      view.refetch_timer = nil
      require("t3code").request("orchestration.getThreadProjection", { threadId = view.thread_id }, function(err, projection)
        if not err and views[view.thread_id] == view then
          set_projection(view, projection)
          schedule_render(view)
        end
      end)
    end)
  )
end

---@param view t3code.ThreadView
---@param item table OrchestrationV2ThreadStreamItem
local function on_stream_item(view, item)
  if item.kind == "snapshot" then
    set_projection(view, item.projection)
    view.sequence = item.snapshotSequence
  elseif item.kind == "event" then
    view.sequence = item.sequence
    local event = item.event
    if event.type == "turn-item.updated" and event.payload then
      local at = view.index[event.payload.id]
      if at then
        view.items[at] = event.payload
      else
        view.items[#view.items + 1] = event.payload
        view.index[event.payload.id] = #view.items
      end
    else
      -- Runs, checkpoints, and requests change what the projection shows; ask for it whole.
      refetch(view)
    end
  elseif item.kind == "unknown-event" then
    view.sequence = item.sequence
    return
  end
  schedule_render(view)
end

local function current_view(buf)
  buf = buf or vim.api.nvim_get_current_buf()
  for _, view in pairs(views) do
    if view.buf == buf then
      return view
    end
  end
end

--- A scratch split for writing a message; `<C-s>` or `:w` sends it. With `queue`, `<M-s>` sends it
--- as "queue" instead: after the agent's current turn rather than into it. With `settings`, the
--- winbar shows the model, effort, access, and plan state, and `gm` `gE` `gM` `gP` change them.
---@param opts { title: string, on_send: fun(text: string, images: t3code.Attachment[], delivery: "steer"|"queue"), queue: boolean|nil, settings: { get: fun(): t3code.Settings, set: fun(field: string, value: any) }|nil, text: string[]|nil, cwd: string|nil, env: string|nil }
function M.compose(opts)
  -- What `@` searches and whose commands `/` offers: this thread's, unless the caller says otherwise.
  local for_thread = store.threads[M.current_thread_id() or ""]
  local for_project = for_thread and store.projects[for_thread.projectId]
  local function env_id()
    return opts.env or (for_thread and for_thread._env) or nil
  end
  -- Opened from the sidebar this splits a window whose buffer is fixed; the composer needs its own.
  local origin = vim.api.nvim_get_current_win()
  vim.cmd("botright 8split")
  vim.wo.winfixbuf = false
  vim.wo.winfixwidth = false
  vim.wo.cursorline = false
  vim.wo.wrap = true
  vim.wo.statuscolumn = "" -- split off the thread, it would keep the thread's padding
  vim.cmd("enew")
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].filetype = "markdown"
  vim.api.nvim_buf_set_name(buf, "t3code://compose/" .. util.uuid():sub(1, 8))
  local win = vim.api.nvim_get_current_win()
  local images = {} ---@type t3code.Attachment[]
  local function winbar()
    if not vim.api.nvim_win_is_valid(win) then
      return
    end
    local chips = opts.settings and ("%%#Comment#  ·  %%#Special#%s"):format(require("t3code.settings").summary(opts.settings.get(), true, env_id(), "g")) or ""
    local count = #images > 0 and ("%%#DiagnosticInfo#  󰋩 %d"):format(#images) or ""
    local keys = { { "<C-s>", "send" } }
    if opts.queue then
      keys[#keys + 1] = { "<M-s>", "queue" }
    end
    keys[#keys + 1] = { "<C-v>", "image" }
    if opts.settings then
      keys[#keys + 1] = { { "gm", "gE", "gM", "gP" }, "settings" }
    end
    keys[#keys + 1] = { "q", "cancel" }
    vim.wo[win].winbar = ("%%#Title# %s%s%s%%=%%#Comment#%s "):format(
      (opts.title:gsub("%%", "%%%%")),
      chips,
      count,
      M.key_hints(keys)
    )
  end
  winbar()
  if opts.settings then
    local settings = require("t3code.settings")
    settings.load(winbar, env_id())
    settings.map_controls(buf, "g", opts.settings.get, function(field, value)
      opts.settings.set(field, value)
      winbar()
    end, env_id)
  end
  require("t3code.lsp").attach(buf, {
    env = env_id,
    cwd = function()
      return opts.cwd or (for_thread and (for_thread.worktreePath or (for_project and for_project.workspaceRoot))) or vim.fn.getcwd()
    end,
    instance_id = function()
      local model = opts.settings and opts.settings.get().model
      return (model and model.instanceId) or (for_thread and for_thread.providerInstanceId) or nil
    end,
    model = opts.settings and function()
      local settings = require("t3code.settings")
      settings.pick_model(opts.settings.get().model, function(selection)
        opts.settings.set("model", selection)
        winbar()
      end, env_id())
    end or nil,
  })
  local function attach(attachment, err)
    if not attachment then
      return vim.notify("t3code: " .. err, vim.log.levels.WARN)
    end
    images[#images + 1] = attachment
    -- As Claude Code does: the prompt names the image, and the order ties it to the attachment.
    vim.api.nvim_put({ ("[Image #%d]"):format(#images) }, "c", false, true)
    winbar()
  end
  local function dismiss()
    vim.cmd("stopinsert")
    vim.cmd("close")
    if vim.api.nvim_win_is_valid(origin) then
      vim.api.nvim_set_current_win(origin)
    end
  end
  local function send(delivery)
    local text = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if text == "" then
      return vim.notify("t3code: nothing to send", vim.log.levels.INFO)
    end
    vim.bo[buf].modified = false
    dismiss()
    opts.on_send(text, images, delivery == "queue" and "queue" or "steer")
  end
  -- Moving away from an empty composer closes it; one with text or an image stays. A picker opened
  -- from the composer is a floating window and does not count as leaving.
  vim.api.nvim_create_autocmd("WinLeave", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        if not vim.api.nvim_win_is_valid(win) or vim.api.nvim_win_get_buf(win) ~= buf then
          return
        end
        local into = vim.api.nvim_get_current_win()
        if into == win or vim.api.nvim_win_get_config(into).relative ~= "" then
          return
        end
        local blank = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")) == ""
        if blank and #images == 0 and #vim.api.nvim_tabpage_list_wins(0) > 1 then
          vim.api.nvim_win_close(win, true)
        end
      end)
    end,
  })
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = function() send("steer") end })
  vim.keymap.set({ "n", "i" }, "<C-s>", function() send("steer") end, { buffer = buf, desc = "Send to T3 Code" })
  if opts.queue then
    vim.keymap.set({ "n", "i" }, "<M-s>", function() send("queue") end, { buffer = buf, desc = "Queue after the current turn" })
  end
  vim.keymap.set("n", "q", function()
    vim.bo[buf].modified = false
    require("t3code.attachments").discard(images)
    dismiss()
  end, { buffer = buf, desc = "Cancel" })
  vim.keymap.set({ "n", "i" }, "<C-v>", function()
    attach(require("t3code.attachments").from_clipboard())
  end, { buffer = buf, desc = "Attach the clipboard's image" })
  vim.keymap.set("n", "ga", function()
    vim.ui.input({ prompt = "Image file: ", completion = "file" }, function(path)
      if path and path ~= "" then
        attach(require("t3code.attachments").from_file(path))
      end
    end)
  end, { buffer = buf, desc = "Attach an image file" })
  if opts.text then
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, opts.text)
    vim.api.nvim_win_set_cursor(win, { #opts.text, 0 })
  end
  vim.cmd("startinsert")
end

--- Composer options for a message to an existing thread: its title, settings, and both ways to send.
---@param thread_id string
---@param extra table|nil more `compose` options, e.g. `text`
function M.message_opts(thread_id, extra)
  local t3 = require("t3code")
  return vim.tbl_extend("force", {
    title = (store.threads[thread_id] or {}).title or "Message",
    settings = M.controls(thread_id),
    queue = true,
    on_send = function(text, images, delivery)
      t3.with_attachments(images, function(attachments)
        t3.send(thread_id, text, nil, attachments, delivery)
      end, (store.threads[thread_id] or {})._env)
    end,
  }, extra or {})
end

--- Opens a file the transcript names. A relative path is relative to the checkout the thread works in.
---@param view t3code.ThreadView
---@param name string
local function open_path(view, name)
  local thread = store.threads[view.thread_id]
  local base = thread and require("t3code.jj").cwd(thread)
  local path = name ~= "" and (name:sub(1, 1) == "/" and name or (base and vim.fs.joinpath(base, name)))
  if path and vim.uv.fs_stat(path) then
    require("t3code.util").open_file(path)
  else
    vim.notify("t3code: no file " .. name .. " in this thread's checkout", vim.log.levels.INFO)
  end
end

---@param view t3code.ThreadView
local function set_keymaps(view)
  local t3 = require("t3code")
  local function map(lhs, fn, desc)
    vim.keymap.set("n", lhs, fn, { buffer = view.buf, nowait = true, desc = "T3: " .. desc })
  end
  local function thread_settings()
    return M.controls(view.thread_id)
  end
  local function compose()
    M.compose(M.message_opts(view.thread_id))
  end
  local controls = thread_settings()
  require("t3code.settings").map_controls(view.buf, "", controls.get, controls.set, function()
    return (store.threads[view.thread_id] or {})._env
  end)
  map("i", compose, "write a message")
  map("<CR>", compose, "write a message")
  map("q", function()
    if not require("t3code.ui.layout").focus_sidebar() then
      vim.cmd("close")
    end
  end, "back to the sidebar")
  map("<C-c>", function()
    t3.interrupt(view.thread_id)
  end, "interrupt the run")
  map("a", function()
    if require("t3code.questions").pending(view.thread_id) then
      require("t3code.questions").answer(view.thread_id)
    else
      t3.respond(view.thread_id, "accept")
    end
  end, "answer the question / accept the pending request")
  map("A", function()
    t3.respond(view.thread_id, "acceptForSession")
  end, "accept for the session")
  map("d", function()
    if require("t3code.questions").pending(view.thread_id) then
      t3.dismiss_question(view.thread_id)
    else
      t3.respond(view.thread_id, "decline")
    end
  end, "dismiss the question / decline the pending request")
  map("D", function()
    t3.diff(view.thread_id)
  end, "pick which changes to review in diffview")
  map("gD", function()
    t3.diff(view.thread_id, { whole = true })
  end, "review everything the thread changed in diffview")
  map("gH", function()
    require("t3code.diff").history(view.thread_id)
  end, "file history in diffview")
  require("t3code.organize").map(view.buf, function()
    return view.thread_id
  end)
  map("gp", function()
    require("t3code.forge").open_pr(view.thread_id)
  end, "open the linked pull/merge request (octo.nvim / gitlab.nvim)")
  map("gi", function()
    require("t3code.issues").open_issue(view.thread_id)
  end, "open the linked issue, or link one")
  map("gu", function()
    local thread = store.threads[view.thread_id]
    local parent = thread and thread.lineage and thread.lineage.parentThreadId
    if parent and store.threads[parent] then
      require("t3code").open(parent)
    else
      vim.notify("t3code: this thread has no parent", vim.log.levels.INFO)
    end
  end, "go to the parent thread")
  map("gr", function()
    require("t3code.jj").choose_revset(view.thread_id)
  end, "set the thread's jj revset")
  map("r", function()
    refetch(view)
    require("t3code.ui.context").refresh()
  end, "refresh")
  map("gf", function()
    open_path(view, vim.fn.expand("<cfile>"))
  end, "open the file under the cursor in its repository")
  map("gc", function()
    require("t3code.ui.layout").toggle_context()
  end, "show or hide the thread panel")
  map("<Tab>", function()
    require("t3code.ui.layout").focus_context()
  end, "focus the thread panel")

  mouse.on_click(view.buf, function(at)
    if at.below > 0 then
      local key = at.line == vim.api.nvim_buf_line_count(view.buf) and box_key(view, at.below, at.wincol)
      return key and mouse.press(key)
    end
    -- A command block or task list opens and closes from its first line, as the desktop's rows do.
    if vim.fn.foldclosed(at.line) ~= -1 then
      return vim.cmd(at.line .. "foldopen")
    end
    for _, fold in ipairs(view.folds or {}) do
      if fold[1] == at.line then
        return vim.cmd(at.line .. "foldclose")
      end
    end
    local target = (view.targets or {})[at.line]
    if not target then
      return
    elseif target.file then
      open_path(view, target.file)
    elseif target.key then
      mouse.press(target.key)
    elseif target.keys then
      -- "*`a` accept · `A` accept for session · `d` decline*": the key named by the part clicked.
      local line = vim.api.nvim_buf_get_lines(view.buf, at.line - 1, at.line, false)[1] or ""
      for from, key, to in line:gmatch("()`([^`]+)`[^·*]*()") do
        if at.col >= from and at.col < to then
          return mouse.press(key)
        end
      end
    end
  end)
  mouse.menu(view.buf, function()
    local thread = store.threads[view.thread_id]
    if not thread then
      return {}
    end
    local function key(lhs)
      return function()
        mouse.press(lhs)
      end
    end
    local items = {}
    local request = thread.pendingRuntimeRequest
    if request and request.kind == "user_input" then
      vim.list_extend(items, { { "Answer the question", key("a") }, { "Dismiss the question", key("d") } })
    elseif request then
      vim.list_extend(items, { { "Accept", key("a") }, { "Accept for the session", key("A") }, { "Decline", key("d") } })
    end
    items[#items + 1] = { thread.activeRunId and "Steer or queue a message" or "Write a message", key("i") }
    if thread.activeRunId then
      items[#items + 1] = { "Stop the run", key("<C-c>") }
    end
    vim.list_extend(items, {
      { "Review changes…", key("D") },
      { "Model…", key("m") },
      { "Effort…", key("E") },
      { "Access…", key("M") },
      { thread_settings().get().interaction_mode == "plan" and "Leave Plan mode" or "Plan mode", key("P") },
      { "Rename…", key("gR") },
    })
    local groups = require("t3code.groups")
    if groups.enabled(thread._env) and store.is_listed(thread) and not thread.archived then
      items[#items + 1] = { groups.of(thread) and "Move to group…" or "Add to group…", key("gG") }
    end
    if #require("t3code.forge").links(thread) > 0 then
      items[#items + 1] = { "Open pull/merge request", key("gp") }
    end
    items[#items + 1] = { #require("t3code.issues").links(thread) > 0 and "Open issue" or "Link an issue…", key("gi") }
    if thread.lineage and thread.lineage.parentThreadId then
      items[#items + 1] = { "Go to the parent thread", key("gu") }
    end
    items[#items + 1] = { "Show/hide the thread panel", key("gc") }
    return items
  end)
end

--- A finished turn's work folds to one line, and each step in it to its own (`za` opens one level,
--- `zO` all of them); outside one, command blocks, task lists, thoughts and tool calls fold on
--- their own. The agent does a great deal on the way to its answer, and the answer is what you read.
---@param lnum integer
function M.foldexpr(lnum)
  local view = current_view(vim.api.nvim_get_current_buf())
  return view and view.fold_levels and view.fold_levels[lnum] or "0"
end

function M.foldtext()
  local view = current_view(vim.api.nvim_get_current_buf())
  local text = view and view.fold_text and view.fold_text[vim.v.foldstart]
  if text then
    return "▸ " .. text
  end
  local command = vim.fn.getline(vim.v.foldstart):gsub("^> ", ""):gsub("^· ", ""):gsub("%s*▍$", "")
  local last = vim.v.foldend
  -- A step inside a work fold ends with the blank line that keeps it apart from the next.
  while last > vim.v.foldstart and vim.fn.getline(last) == "" do
    last = last - 1
  end
  local hidden = last - vim.v.foldstart
  if hidden == 0 then
    return "▸ " .. command
  end
  local exit = vim.fn.getline(last):match("^> %*exit (%d+)%*$")
  return ("▸ %s  (%d line%s%s)"):format(command, hidden, hidden == 1 and "" or "s", exit and (", exit " .. exit) or "")
end

--- The content window's winbar: which thread this is, how it is doing, and the keys that apply.
function M.winbar()
  -- A %{} item runs with the window being drawn as the current one.
  local view = current_view(vim.api.nvim_get_current_buf())
  if not view then
    return "%#Title# T3 Code"
  end
  local thread = store.threads[view.thread_id]
  local title = ((thread and thread.title) or view.thread_id):gsub("%%", "%%%%")
  local status = thread and thread.status or "loading"
  local icon = require("t3code.pickers").STATUS_ICON[status] or "·"
  local request = thread and thread.pendingRuntimeRequest
  local keys = (request and request.kind == "user_input") and { { "a", "answer" }, { "d", "dismiss" }, { "<C-c>", "stop" } }
    or request and { { "a", "accept" }, { "A", "session" }, { "d", "decline" }, { "<C-c>", "stop" } }
    or { { "i", "write" }, { { "m", "E", "M", "P" }, "settings" }, { "D", "changes" }, { "q", "back" } }
  -- The model, effort, access, and Plan chips, and each key named on the right, are buttons.
  local chips = thread and require("t3code.settings").summary(require("t3code").thread_settings(view.thread_id, view.chosen), true, thread._env, "") or ""
  local win = vim.api.nvim_get_current_win()
  -- In line with the text, past the padding the layout puts beside it.
  local pad = (" "):rep(require("t3code.ui.layout").padding(win))
  local branch = thread and thread.branch and ("  " .. thread.branch:gsub("%%", "%%%%")) or ""
  local hints = "  " .. M.key_hints(keys) .. " "
  local function left(name, with_branch)
    return pad .. "%#Title# " .. icon .. " " .. name .. " %#Comment#· " .. status .. (with_branch and branch or "") .. "  %#Special#" .. chips
  end
  -- Measured here, not with nvim_eval_statusline: this runs while Neovim builds the winbar, and
  -- building another from inside it corrupts the one being built.
  local function width(text)
    local plain = text:gsub("%%#[^#]*#", ""):gsub("%%%d*@[^@]*@", ""):gsub("%%%d*[XT]", ""):gsub("%%%%", "%%")
    return vim.fn.strdisplaywidth(plain)
  end
  -- Too long for the window, Neovim would cut the title from its start. Drop the branch, then
  -- shorten the title, then drop the keys, which the box under the transcript also names.
  local room = vim.api.nvim_win_get_width(win)
  local title_width = vim.fn.strdisplaywidth(title)
  local with_branch = width(left("", true)) + title_width + width(hints) <= room
  local fixed = width(left("", with_branch))
  if fixed + math.min(title_width, 24) + width(hints) > room then
    hints = ""
  end
  local fit = math.max(8, room - fixed - width(hints))
  if title_width > fit then
    local plain = ((thread and thread.title) or view.thread_id)
    while vim.fn.strdisplaywidth(plain) > fit - 1 do
      plain = vim.fn.strcharpart(plain, 0, vim.fn.strchars(plain) - 1)
    end
    title = (vim.trim(plain) .. "…"):gsub("%%", "%%%%")
  end
  return left(title, with_branch) .. "%#Comment#%=" .. hints
end

--- "i write · m E M P settings" for a statusline, each key a button that presses it.
---@param hints { [1]: string|string[], [2]: string }[] the key (or keys) and what it does
function M.key_hints(hints)
  local out = {}
  for _, hint in ipairs(hints) do
    local keys, label = hint[1], hint[2]
    if type(keys) == "string" then
      out[#out + 1] = mouse.button(keys, keys .. " " .. label)
    else
      out[#out + 1] = table.concat(vim.tbl_map(function(key)
        return mouse.button(key, key)
      end, keys), " ") .. " " .. label
    end
  end
  return table.concat(out, " · ")
end

---@param thread_id string
function M.open(thread_id)
  local t3 = require("t3code")
  local layout = require("t3code.ui.layout")
  local function show(buf)
    local _, previous = layout.show(buf)
    last_shown = thread_id
    require("t3code.ui.sidebar").refresh()
    local thread = store.threads[thread_id]
    local project = thread and store.projects[thread.projectId]
    layout.set_cwd(thread and (thread.worktreePath or (project and project.workspaceRoot)) or nil)
    require("t3code.ui.context").set_thread(thread_id)
    vim.wo.wrap = true
    vim.wo.linebreak = true
    vim.wo.conceallevel = 2
    vim.wo.foldmethod = "expr"
    vim.wo.foldexpr = "v:lua.require('t3code.ui.thread').foldexpr(v:lnum)"
    vim.wo.foldtext = "v:lua.require('t3code.ui.thread').foldtext()"
    vim.wo.foldlevel = 0
    vim.wo.foldenable = true
    -- One thread stream at a time: the thread this replaced no longer needs its subscription.
    if previous ~= buf and current_view(previous) then
      vim.api.nvim_buf_delete(previous, { force = true })
    end
  end

  local existing = views[thread_id]
  if existing and vim.api.nvim_buf_is_valid(existing.buf) then
    return show(existing.buf)
  end
  local client, err = t3.client((store.threads[thread_id] or {})._env)
  if not client then
    return vim.notify("t3code: " .. err, vim.log.levels.ERROR)
  end
  require("t3code.settings").load(function()
    vim.cmd("redrawstatus!")
    -- The box under the transcript names the model and its effort too.
    if views[thread_id] then
      render(views[thread_id])
    end
  end, (store.threads[thread_id] or {})._env)

  local buf = vim.api.nvim_create_buf(true, true)
  show(buf)
  vim.api.nvim_buf_set_name(buf, "t3code://thread/" .. thread_id)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].modifiable = false
  if require("t3code.attachments").can_display() then
    require("t3code.attachments").attach(buf, t3.config.image_size or { width = 40, height = 12 })
  end

  ---@type t3code.ThreadView
  local view = { thread_id = thread_id, buf = buf, items = {}, index = {}, chosen = {} }
  views[thread_id] = view
  require("t3code.ui.sidebar").refresh() -- `show` ran before the view was known
  set_keymaps(view)
  render(view)

  view.stream = client:stream("orchestration.subscribeThread", function()
    -- Resume from the cursor after a reconnect; the first call has none and gets a snapshot.
    return { threadId = thread_id, afterSequence = view.sequence }
  end, {
    on_item = function(item)
      on_stream_item(view, item)
    end,
    on_reset = function()
      view.items, view.index, view.sequence = {}, {}, nil
    end,
    on_end = function(stream_err)
      if stream_err then
        vim.notify("t3code: thread stream ended: " .. stream_err.message, vim.log.levels.WARN)
      end
    end,
  })
  store.on_change(function()
    if views[thread_id] == view then
      schedule_render(view)
      require("t3code.ui.context").on_store_change()
    end
  end)
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      if view.stream then
        view.stream.cancel()
      end
      views[thread_id] = nil
      if last_shown == thread_id then
        require("t3code.ui.sidebar").refresh_soon()
      end
    end,
  })
end

--- Redraws the open threads, for the box under the transcript to fit a window that changed width.
function M.redraw()
  for _, view in pairs(views) do
    schedule_render(view)
  end
end

--- A thread's turn items in display order, as the stream last reported them.
---@param thread_id string
---@return table[]
function M.items(thread_id)
  local view = views[thread_id]
  return view and view.items or {}
end

--- The thread most recently put in the content window, while its buffer lives: the one the sidebar
--- marks as open.
---@return string|nil
function M.shown_thread_id()
  return last_shown and views[last_shown] and last_shown or nil
end

function M.current_thread_id()
  local view = current_view()
  if view then
    return view.thread_id
  end
  -- From the sidebar or a picker, the thread beside it is the one meant.
  return last_shown and views[last_shown] and last_shown or nil
end

--- Reads and changes a thread's model (with its effort), access, and Plan state. A choice shows at once and clears
--- when the thread shell catches up.
---@param thread_id string
---@return { get: fun(): t3code.Settings, set: fun(field: string, value: any) }
function M.controls(thread_id)
  local t3 = require("t3code")
  local function chosen()
    local view = views[thread_id]
    return view and view.chosen or {}
  end
  return {
    get = function()
      return t3.thread_settings(thread_id, chosen())
    end,
    set = function(field, value)
      local pending = chosen()
      pending[field] = value
      t3.set_thread_setting(thread_id, field, value, function(err)
        if err then
          pending[field] = nil
        end
        vim.cmd("redrawstatus!")
      end)
    end,
  }
end

--- The thread's checkpoints, newest last, as the stream last reported them.
---@param thread_id string
function M.projection(thread_id)
  local view = views[thread_id]
  return view and view.projection
end

--- Starts a thread in stages: pick the project, then where it runs, then write the prompt.
---@param project table|nil listed first in the project picker; default: the one containing the cwd
---@param group t3code.ThreadGroup|nil start it in this group; only the group's projects are offered
function M.new(project, group)
  local pickers = require("t3code.pickers")
  local function start(chosen)
    local t3 = require("t3code")
    local draft = t3.draft_settings(chosen)
    require("t3code.workspace").choose(chosen, function(strategy)
      M.compose({
        title = "New thread in " .. chosen.title .. (group and " · " .. group.name or ""),
        cwd = chosen.workspaceRoot,
        env = chosen._env,
        settings = {
          get = function()
            return draft
          end,
          set = function(field, value)
            draft[field] = value
          end,
        },
        on_send = function(text, images)
          t3.with_attachments(images, function(attachments)
            t3.launch(chosen, text, M.open, strategy, draft, attachments, group and require("t3code.groups").current(group))
          end, chosen._env)
        end,
      })
    end)
  end
  pickers.when_ready(function()
    if group then
      return require("t3code.groups").pick_project(group, start)
    end
    pickers.projects(start, project or store.project_for_path(vim.fn.getcwd()))
  end)
end

return M
