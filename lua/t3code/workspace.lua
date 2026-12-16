-- Where a new thread runs and what it starts on: the project's own checkout, a workspace that
-- already exists, or a new one, and then the bookmark or commit underneath. Everything here is the
-- server's to answer and do, so a remote environment works the same as this machine. In a jj
-- repository the server makes a new one a jj workspace, and moving a checkout onto a bookmark makes
-- a new change on top of it.
local store = require("t3code.store")

local M = {}

M.CHOOSE_BASE = {}
local KEEP = {} -- start on what the workspace has checked out

---@param path string
local function normalize(path)
  return (vim.fs.normalize(path):gsub("(.)/$", "%1"))
end

--- A thread running in `path` now, which moving its checkout would pull the files out from under.
---@param project table
---@param path string
local function running_in(project, path)
  path = normalize(path)
  for _, thread in pairs(store.threads) do
    if thread.activeRunId and thread.projectId == project.id and thread._env == project._env
      and normalize(thread.worktreePath or project.workspaceRoot) == path then
      return thread
    end
  end
end

--- Moves the checkout at `path` onto the bookmark or branch `ref`, as the desktop's branch picker
--- does: git switches to it, jj starts a new change on top of it.
---@param project table
---@param path string
---@param ref string
---@param cb fun(ok: boolean)
function M.move(project, path, ref, cb)
  local busy = running_in(project, path)
  if busy then
    vim.notify(("t3code: %s is running in %s; stop it or keep what is checked out"):format(busy.title, path), vim.log.levels.WARN)
    return cb(false)
  end
  require("t3code").request("vcs.switchRef", { cwd = path, refName = ref }, function(err)
    if err then
      vim.notify("t3code: cannot move " .. path .. " onto " .. ref .. ": " .. err.message, vim.log.levels.ERROR)
      return cb(false)
    end
    cb(true)
  end, project._env)
end

---@param refs table[]
---@param skip fun(ref: table): boolean|nil
local function ref_items(refs, skip)
  local first, rest = {}, {}
  for _, ref in ipairs(refs) do
    if not (skip and skip(ref)) then
      local item = {
        label = ref.name .. (ref.isDefault and "  (default)" or ref.current and "  (current)" or ""),
        value = ref.name,
      }
      table.insert(ref.isDefault and first or rest, item)
    end
  end
  return vim.list_extend(first, rest)
end

--- A new workspace based on a bookmark or branch from the list (the default first), or on any
--- commit id typed in.
---@param refs table[]
---@param cb fun(strategy: table)
---@param noun string|nil "jj workspace" or "git worktree"
function M.choose_base(refs, cb, noun)
  local items = ref_items(refs)
  items[#items + 1] = { label = "Type a commit id or revision…", value = M.CHOOSE_BASE }
  require("t3code.pickers").pick({
    title = ("Start the new %s on top of"):format(noun or "workspace"),
    items = items,
    on_select = function(base)
      if base ~= M.CHOOSE_BASE then
        return cb({ type = "worktree", baseRef = base })
      end
      vim.ui.input({ prompt = "Base commit id, bookmark or branch\n> " }, function(text)
        text = text and vim.trim(text)
        if text and text ~= "" then
          cb({ type = "worktree", baseRef = text })
        end
      end)
    end,
  })
end

--- What a thread in a workspace that exists starts on: what it has checked out (listed first, so
--- <CR> takes it), or a bookmark or branch it moves onto first.
---@param project table
---@param place { strategy: table, path: string, checkout: string|nil }
---@param refs table[]
---@param cb fun(strategy: table)
function M.choose_start(project, place, refs, cb)
  local path = normalize(place.path)
  local items = {
    { label = "What it has checked out now" .. (place.checkout and ("  (%s)"):format(place.checkout) or ""), value = KEEP },
  }
  -- A branch is checked out in one worktree at a time.
  vim.list_extend(items, ref_items(refs, function(ref)
    return ref.worktreePath ~= nil and normalize(ref.worktreePath) ~= path
  end))
  require("t3code.pickers").pick({
    title = "Start the thread on top of",
    items = items,
    on_select = function(choice)
      if choice == KEEP then
        return cb(place.strategy)
      end
      M.move(project, place.path, choice, function(ok)
        if ok then
          -- The branch it had is gone; the server records the one it is on now.
          local strategy = vim.deepcopy(place.strategy)
          strategy.branch = nil
          cb(strategy)
        end
      end)
    end,
  })
end

--- The second and third stages of starting a thread: where it runs, then what it starts on. The
--- project's own default (`defaultThreadEnvMode`) comes first, so <CR> takes it.
---@param project table
---@param cb fun(strategy: table)
function M.choose(project, cb)
  local root_strategy = { type = "root" }
  local t3 = require("t3code")
  local refs_result, status, pending = nil, nil, 2
  local function offer()
    -- Not a repository, or the server cannot read it: the checkout is the only place to run.
    if not refs_result or not refs_result.isRepo then
      return cb(root_strategy)
    end
    local noun = status and status.vcs and status.vcs.kind == "jj" and "jj workspace" or "git worktree"
    local refs = refs_result.refs
    local root = normalize(project.workspaceRoot)
    local root_place = { strategy = root_strategy, path = project.workspaceRoot }
    local vcs = status and status.vcs
    if vcs and vcs.changeId then
      -- In jj the server names the change the checkout has, and the bookmarks on it.
      root_place.checkout = table.concat(vim.list_extend({ vcs.changeId }, vcs.bookmarks or {}), " ")
    end
    local existing = {}
    for _, ref in ipairs(refs) do
      if ref.worktreePath and normalize(ref.worktreePath) == root then
        root_place.checkout = root_place.checkout or ref.name
      elseif ref.worktreePath then
        existing[#existing + 1] = {
          label = ("Existing worktree  %s  (%s)"):format(ref.name, ref.worktreePath),
          value = {
            strategy = { type = "existing_worktree", worktreePath = ref.worktreePath, branch = ref.name },
            path = ref.worktreePath,
            checkout = ref.name,
          },
        }
      end
    end
    local checkout = { label = "This checkout  (" .. project.workspaceRoot .. ")", value = root_place }
    local fresh = { label = "New " .. noun, value = M.CHOOSE_BASE }
    local items = project.defaultThreadEnvMode == "worktree" and { fresh, checkout } or { checkout, fresh }
    vim.list_extend(items, existing)
    require("t3code.pickers").pick({
      title = "Run the thread in",
      items = items,
      on_select = function(place)
        if place == M.CHOOSE_BASE then
          return M.choose_base(refs, cb, noun)
        end
        M.choose_start(project, place, refs, cb)
      end,
    })
  end
  local function done()
    pending = pending - 1
    if pending == 0 then
      offer()
    end
  end
  t3.request("vcs.listRefs", { cwd = project.workspaceRoot, refKind = "local", limit = 100 }, function(err, result)
    refs_result = not err and result or nil
    done()
  end, project._env)
  t3.request("vcs.refreshStatus", { cwd = project.workspaceRoot, localOnly = true }, function(err, result)
    status = not err and result or nil
    done()
  end, project._env)
end

return M
