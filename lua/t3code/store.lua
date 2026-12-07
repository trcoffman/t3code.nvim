-- The shell view of every connected environment: projects and thread summaries, kept current by
-- one stream per environment. Each record carries `_env`, the environment it lives in; ids are
-- unique across environments, so lookups need no environment.
local LOCAL = "local"

local M = {
  projects = {},
  threads = {},
  synced = false,
  synced_envs = {},
  listeners = {},
}

local function emit()
  for _, fn in ipairs(M.listeners) do
    pcall(fn)
  end
end

function M.on_change(fn)
  M.listeners[#M.listeners + 1] = fn
end

local function drop_env(records, env)
  for id, record in pairs(records) do
    if record._env == env then
      records[id] = nil
    end
  end
end

--- Forgets what an environment told us, or every environment's when none is named.
---@param env string|nil
function M.reset(env)
  if env then
    drop_env(M.projects, env)
    drop_env(M.threads, env)
    M.synced_envs[env] = nil
  else
    M.projects, M.threads, M.synced_envs = {}, {}, {}
  end
  M.synced = next(M.synced_envs) ~= nil
  emit()
end

---@param thread table|nil
function M.is_local(thread)
  return thread ~= nil and (thread._env or LOCAL) == LOCAL
end

--- Where a thread's files are on this machine, or nil: a remote thread's checkout is a path on
--- another machine, so nothing here can open, diff or `cd` into it.
---@param thread table
---@return string|nil
function M.checkout(thread)
  if not M.is_local(thread) then
    return nil
  end
  local project = M.projects[thread.projectId]
  return thread.worktreePath or (project and project.workspaceRoot)
end

---@param item table an OrchestrationV2ShellStreamItem
---@param env string|nil the environment it came from; default: this machine
function M.apply(item, env)
  env = env or LOCAL
  local kind = item.kind
  if kind == "snapshot" then
    local snapshot = item.snapshot
    -- A snapshot naming resolved repository roots only refreshes those projects; its threads are
    -- empty by design, so it must merge instead of replacing the environment's records.
    local partial = item.resolvedRepositoryIdentityRoots ~= nil
    if not partial then
      drop_env(M.projects, env)
      drop_env(M.threads, env)
    end
    for _, project in ipairs(snapshot.projects or {}) do
      project._env = env
      M.projects[project.id] = project
    end
    for _, thread in ipairs(snapshot.threads or {}) do
      thread._env = env
      M.threads[thread.id] = thread
    end
    for _, thread in ipairs(snapshot.archivedThreads or {}) do
      thread.archived = true
      thread._env = env
      M.threads[thread.id] = thread
    end
  elseif kind == "synchronized" then
    M.synced_envs[env] = true
    M.synced = true
  elseif kind == "project.updated" then
    item.project._env = env
    M.projects[item.project.id] = item.project
  elseif kind == "project.removed" then
    M.projects[item.projectId] = nil
  elseif kind == "thread.updated" then
    item.thread.archived = item.location == "archive" or nil
    item.thread._env = env
    M.threads[item.thread.id] = item.thread
  elseif kind == "thread.removed" then
    M.threads[item.threadId] = nil
  else
    return
  end
  emit()
end

--- Subagents, side chats and delegated tasks live in their parent's panel, not in thread lists.
---@param thread table
function M.is_listed(thread)
  local lineage = thread.lineage
  return not (lineage and (lineage.relationshipToParent == "subagent" or lineage.sideChat == true))
    and thread.delegatedFrom == nil
end

--- The threads the thread started: its subagents and forks, newest first.
---@param parent_id string
---@return table[]
function M.children(parent_id)
  local out = {}
  for _, thread in pairs(M.threads) do
    local lineage = thread.lineage
    if lineage and lineage.parentThreadId == parent_id and not thread.archived then
      out[#out + 1] = thread
    end
  end
  table.sort(out, function(a, b)
    return (a.createdAt or a.updatedAt or "") > (b.createdAt or b.updatedAt or "")
  end)
  return out
end

---@param opts { archived: boolean?, project_id: string?, all: boolean? }?
---@return table[] threads newest first
function M.list(opts)
  opts = opts or {}
  local out = {}
  for _, thread in pairs(M.threads) do
    if (thread.archived or false) == (opts.archived or false)
      and (opts.all or M.is_listed(thread))
      and (not opts.project_id or thread.projectId == opts.project_id) then
      out[#out + 1] = thread
    end
  end
  table.sort(out, function(a, b)
    return (a.updatedAt or "") > (b.updatedAt or "")
  end)
  return out
end

---@param workspace_root string
function M.project_for_path(path)
  local best, best_len
  for _, project in pairs(M.projects) do
    local root = project.workspaceRoot
    -- A remote project's root is a path on another machine.
    if M.is_local(project) and (path == root or vim.startswith(path, root .. "/")) then
      if not best or #root > best_len then
        best, best_len = project, #root
      end
    end
  end
  return best
end

return M
