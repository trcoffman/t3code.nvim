-- Jujutsu. A thread in a jj repository can carry a revset: the revisions that hold its work,
-- which T3 Code shows as one diff. The thread's server resolves it and reads what it selects, so a
-- thread on another machine works the same as one here; this module runs no jj of its own.
local store = require("t3code.store")

local M = {}

--- What the desktop's "Ask the agent" sends: the agent picks the revset and sets it with its tool.
M.AGENT_PROMPT =
  "Choose the jj revset that holds this thread's work and set it with the `t3_thread_revset` tool, so the Changes view shows that work as one diff. Use one connected stack of this thread's own changes, such as `trunk()..<its bookmark>`, never a megamerge or anything trunk already has. Reply with the revset you chose."

--- The thread's checkout on this machine, for what reads it directly (diffview, `gf`); nil when
--- the thread is on another machine.
---@param thread table a thread shell
function M.cwd(thread)
  return store.checkout(thread)
end

--- The thread's checkout as its own server names it, wherever that server is.
---@param thread table a thread shell
function M.server_cwd(thread)
  local project = store.projects[thread.projectId]
  return thread.worktreePath or (project and project.workspaceRoot)
end

---@class t3code.RevsetDiff
---@field base string|nil  the commit the revisions are diffed from; nil when the revset selects nothing
---@field head string|nil
---@field files { path: string, additions: integer, deletions: integer }[]
---@field diff string  the patch, empty when only the files were asked for

--- What `revset` selects in the thread's checkout, as one diff from its base to its head, read by
--- the server. jj's complaint about a revset it cannot read, or one diff cannot show, comes back as
--- the error.
---@param thread table
---@param revset string
---@param opts { patch: boolean|nil }|nil  patch: the patch too, not only the files
---@param cb fun(result: t3code.RevsetDiff|nil, err: string|nil)
function M.diff(thread, revset, opts, cb)
  require("t3code").request("review.getDiffPreview", {
    cwd = M.server_cwd(thread),
    revset = revset,
    metadataOnly = not (opts and opts.patch) or nil,
  }, function(err, result)
    if err then
      return cb(nil, err.message)
    end
    local source = result.sources and result.sources[1]
    if not source then
      return cb(nil, "the server cannot read revsets in this checkout")
    end
    cb({ base = source.baseRef ~= vim.NIL and source.baseRef or nil, head = source.headRef ~= vim.NIL and source.headRef or nil, files = source.files or {}, diff = source.diff or "" })
  end, thread._env)
end

--- Sets, or with nil clears, the thread's revset.
---@param thread_id string
---@param revset string|nil
function M.set_revset(thread_id, revset)
  revset = revset and vim.trim(revset) or nil
  if revset == "" then
    revset = nil
  end
  if revset and revset:sub(1, 1) == "-" then
    return vim.notify("t3code: a revset cannot start with a dash", vim.log.levels.ERROR)
  end
  require("t3code").dispatch({
    type = "thread.metadata.update",
    threadId = thread_id,
    -- vim.NIL encodes as JSON null, which clears the scope; absent would leave it alone.
    vcsScope = revset and { kind = "jj", revset = revset } or vim.NIL,
  }, function(err)
    if not err then
      vim.notify(revset and ("t3code: thread revset is now " .. revset) or "t3code: thread revset cleared")
    end
  end)
end

--- Markdown naming the files a revset changes, or why it cannot be shown.
---@param revset string
---@param result t3code.RevsetDiff|nil
---@param err string|nil
local function preview(revset, result, err)
  local lines = { "# " .. revset, "" }
  if not result then
    vim.list_extend(lines, { "```", err or "?", "```" })
  elseif #result.files == 0 then
    lines[#lines + 1] = "_no changes_"
  end
  for _, file in ipairs(result and result.files or {}) do
    lines[#lines + 1] = ("- `%s` +%d −%d"):format(file.path, file.additions, file.deletions)
  end
  return table.concat(lines, "\n")
end

---@param thread_id string
---@param thread table
local function pick_from_commit(thread_id, thread)
  local t3, cwd = require("t3code"), M.server_cwd(thread)
  -- The branch's commits are counted from the default branch, which the server names.
  t3.request("vcs.listRefs", { cwd = cwd, refKind = "local", limit = 100 }, function(_, refs)
    local base
    for _, ref in ipairs(refs and refs.refs or {}) do
      if ref.isDefault then
        base = ref.name
      end
    end
    t3.request("review.getBranchCommits", { cwd = cwd, baseRef = base }, function(err, result)
      if err then
        return vim.notify("t3code: " .. err.message, vim.log.levels.ERROR)
      end
      local items = {}
      for _, commit in ipairs(result.commits or {}) do
        items[#items + 1] = {
          label = ("%s  %s  %s"):format(commit.sha:sub(1, 8), commit.subject, require("t3code.util").ago(commit.committedAt)),
          value = commit.sha:sub(1, 12) .. "::@",
        }
      end
      if #items == 0 then
        return vim.notify("t3code: no commits on this branch yet", vim.log.levels.INFO)
      end
      require("t3code.pickers").pick({
        title = "Revset from commit … through @",
        items = items,
        on_select = function(revset)
          M.set_revset(thread_id, revset)
        end,
      })
    end, thread._env)
  end, thread._env)
end

--- Picks the revset of `thread_id`: ready-made ones with a preview of the files each changes, a
--- stack starting at a commit on the branch, the agent's choice, your own text, or none.
---@param thread_id string
---@param revset string|nil given on the command line: set it without asking
function M.choose_revset(thread_id, revset)
  if revset and revset ~= "" then
    return M.set_revset(thread_id, revset)
  end
  local thread = store.threads[thread_id]
  if not thread or not M.server_cwd(thread) then
    return
  end
  local current = thread.vcsScope and thread.vcsScope.revset
  local candidates = {}
  if current then
    candidates[#candidates + 1] = { "Current  " .. current, { keep = true }, current }
  end
  for _, candidate in ipairs({
    { "@", "Working copy change" },
    { "trunk()..@", "Everything since trunk" },
    { "mine() & ~::trunk()", "My changes not yet on trunk" },
  }) do
    if candidate[1] ~= current then
      candidates[#candidates + 1] = { ("%-24s %s"):format(candidate[1], candidate[2]), { revset = candidate[1] }, candidate[1] }
    end
  end
  -- Each candidate's preview is the server's reading of it; the picker opens once all are in.
  local previews, pending = {}, #candidates
  local function open()
    local items = {}
    for i, candidate in ipairs(candidates) do
      items[#items + 1] = { label = candidate[1], value = candidate[2], preview = previews[i] }
    end
    items[#items + 1] = { label = "From a commit on this branch…", value = { recent = true } }
    items[#items + 1] = { label = "Ask the agent to choose…", value = { ask = true } }
    items[#items + 1] = { label = "Type a revset…", value = { custom = true } }
    if current then
      items[#items + 1] = { label = "Clear the revset", value = { clear = true } }
    end
    require("t3code.pickers").pick({
      title = "Thread revset",
      items = items,
      on_select = function(choice)
        if choice.revset then
          M.set_revset(thread_id, choice.revset)
        elseif choice.ask then
          -- Queued, as the desktop does: a working agent finishes its turn first.
          require("t3code").send(thread_id, M.AGENT_PROMPT, function(err)
            if err then
              return vim.notify("t3code: " .. err.message, vim.log.levels.ERROR)
            end
            vim.notify("t3code: asked the agent to choose the thread's revset")
          end, nil, "queue")
        elseif choice.recent then
          pick_from_commit(thread_id, thread)
        elseif choice.custom then
          vim.ui.input({ prompt = "Thread revset: ", default = current or "" }, function(input)
            if input and vim.trim(input) ~= "" then
              M.set_revset(thread_id, input)
            end
          end)
        elseif choice.clear then
          M.set_revset(thread_id, nil)
        end
      end,
    })
  end
  for i, candidate in ipairs(candidates) do
    M.diff(thread, candidate[3], nil, function(result, err)
      previews[i] = preview(candidate[3], result, err)
      pending = pending - 1
      if pending == 0 then
        open()
      end
    end)
  end
end

return M
