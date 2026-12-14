-- The shell view of every connected environment: projects and thread summaries, kept current by
-- one stream per environment. Each record carries `_env`, the environment it lives in; ids are
-- unique across environments, so lookups need no environment.
local LOCAL = "local"
local ARCHIVE_WAIT_MS = 5000

--- Read by `load_archived`, not sent by the stream, so a fresh snapshot says nothing about it.
local function from_archive(thread)
  return thread._from_archive == true
end

local M = {
  projects = {},
  threads = {},
  synced = false,
  synced_envs = {},
  group_envs = {}, ---@type table<string, boolean> environments with thread groups turned on
  archive_silent = {}, ---@type table<string, true> environments `load_archived` stopped asking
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

---@param keep (fun(record: table): boolean)|nil records to leave in place
local function drop_env(records, env, keep)
  for id, record in pairs(records) do
    if record._env == env and not (keep and keep(record)) then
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
    M.projects, M.threads, M.synced_envs, M.group_envs = {}, {}, {}, {}
  end
  M.synced = next(M.synced_envs) ~= nil
  emit()
end

--- Records whether an environment has thread groups turned on (see `t3code.groups`).
---@param env string
---@param enabled boolean
function M.set_groups(env, enabled)
  if (M.group_envs[env] or false) ~= enabled then
    M.group_envs[env] = enabled
    emit()
  end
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
      drop_env(M.threads, env, from_archive)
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
    local known = M.threads[item.threadId]
    if known and known._keep then
      known._keep = nil -- an archived thread that was renamed, not removed (see `organize.rename`)
      return
    end
    M.threads[item.threadId] = nil
  else
    return
  end
  emit()
end

--- Fetches every environment's archived threads into the store. The shell stream never sends
--- them: its snapshot's `archivedThreads` is always empty, and archiving a thread arrives as
--- `thread.removed`. So, like the desktop app, the archive is read when someone asks for it.
---@param cb fun() called once every environment has answered, or after ARCHIVE_WAIT_MS
function M.load_archived(cb)
  local t3 = require("t3code")
  local environments = vim.tbl_filter(function(env)
    return not M.archive_silent[env.id]
  end, require("t3code.envs").list())
  local waiting, finished = {}, false
  local function finish()
    if finished then
      return
    end
    finished = true
    -- Not asked again this session: an environment that never answers (a bridge may have
    -- no such method; its shell snapshot carries its archive instead) would hold every load.
    local silent = {}
    for id, label in pairs(waiting) do
      M.archive_silent[id] = true
      silent[#silent + 1] = label
    end
    if #silent > 0 then
      table.sort(silent)
      vim.notify(
        ("t3code: %s did not send its archive in %ds; not asking again this session"):format(table.concat(silent, ", "), ARCHIVE_WAIT_MS / 1000),
        vim.log.levels.INFO
      )
    end
    emit()
    cb()
  end
  for _, env in ipairs(environments) do
    waiting[env.id] = env.label
  end
  -- A request to an unreachable environment waits for it to reconnect; the rest should not.
  vim.defer_fn(finish, ARCHIVE_WAIT_MS)
  for _, env in ipairs(environments) do
    t3.request("orchestration.getArchivedShellSnapshot", {}, function(err, snapshot)
      waiting[env.id] = nil
      M.archive_silent[env.id] = nil -- late is not never
      if err then
        vim.notify(("t3code: archived threads on %s: %s"):format(env.label, err.message), vim.log.levels.WARN)
      else
        -- Only fills gaps: a live project's record is fresher, and an archived project would
        -- otherwise claim paths in `project_for_path`.
        for _, project in ipairs(snapshot.projects or {}) do
          if not M.projects[project.id] and not project.archivedAt then
            project._env = env.id
            M.projects[project.id] = project
          end
        end
        for _, thread in ipairs(snapshot.threads or {}) do
          local known = M.threads[thread.id]
          -- An unarchive that raced this read has already put the live thread back.
          if not (known and not known.archived) then
            thread.archived = true
            thread._from_archive = true
            thread._env = env.id
            M.threads[thread.id] = thread
          end
        end
      end
      if finished then
        emit() -- arrived after the picker opened: the next one has it
      elseif next(waiting) == nil then
        finish()
      end
    end, env.id)
  end
  if next(waiting) == nil then
    finish()
  end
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
