-- Where a new thread runs: the project's own checkout, a worktree that already exists, or a new
-- one. In a jj repository the server makes the new one a jj workspace, so there is nothing
-- jj-specific to ask for here beyond the wording.
local M = {}

---@param root string
function M.is_jj(root)
  return vim.uv.fs_stat(vim.fs.joinpath(root, ".jj")) ~= nil
end

M.CHOOSE_BASE = {}

--- A new workspace based on a bookmark or branch from the list, or on any commit id typed in.
---@param refs table[]
---@param cb fun(strategy: table)
function M.choose_base(refs, cb)
  local items = {}
  for _, ref in ipairs(refs) do
    items[#items + 1] = {
      label = ref.name .. (ref.isDefault and "  (default)" or ref.current and "  (current)" or ""),
      value = ref.name,
    }
  end
  items[#items + 1] = { label = "Type a commit id or revision…", value = M.CHOOSE_BASE }
  require("t3code.pickers").pick({
    title = "Base the new workspace on",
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

---@param project table
---@param cb fun(strategy: table)
---@param opts { ask: boolean? }?
function M.choose(project, cb, opts)
  local mode = opts and opts.ask and "ask" or require("t3code").config.workspace
  if mode == "project" then
    mode = project.defaultThreadEnvMode == "worktree" and "worktree" or "root"
  end
  local root_strategy = { type = "root" }
  if mode == "root" then
    return cb(root_strategy)
  end

  require("t3code").request("vcs.listRefs", { cwd = project.workspaceRoot, refKind = "local", limit = 100 }, function(err, result)
    -- Not a repository, or the server cannot read it: the checkout is the only place to run.
    if err or not result.isRepo then
      return cb(root_strategy)
    end
    -- The repository is on the project's own machine: only a local one can be looked at here.
    local jj = require("t3code.store").is_local(project) and M.is_jj(project.workspaceRoot)
    local refs = result.refs
    local default_ref, items = nil, {
      { label = "This checkout  (" .. project.workspaceRoot .. ")", value = root_strategy },
    }
    for _, ref in ipairs(result.refs) do
      if ref.isDefault or (not default_ref and ref.current) then
        default_ref = ref
      end
      if ref.worktreePath and ref.worktreePath ~= project.workspaceRoot then
        items[#items + 1] = {
          label = ("Existing %s  %s  (%s)"):format(jj and "workspace" or "worktree", ref.name, ref.worktreePath),
          value = { type = "existing_worktree", worktreePath = ref.worktreePath, branch = ref.name },
        }
      end
    end
    local noun = jj and "jj workspace" or "git worktree"
    if default_ref then
      table.insert(items, 2, {
        label = ("New %s from %s"):format(noun, default_ref.name),
        value = { type = "worktree", baseRef = default_ref.name },
      })
    end
    if mode == "ask" then
      -- Which base is only asked when the user asked where the thread runs.
      table.insert(items, default_ref and 3 or 2, {
        label = ("New %s from another bookmark or commit…"):format(noun),
        value = M.CHOOSE_BASE,
      })
    end
    if mode == "worktree" and default_ref then
      return cb(items[2].value)
    end
    if #items == 1 then
      return cb(root_strategy)
    end
    require("t3code.pickers").pick({
      title = "Run the thread in",
      items = items,
      on_select = function(strategy)
        if strategy ~= M.CHOOSE_BASE then
          return cb(strategy)
        end
        M.choose_base(refs, cb)
      end,
    })
  end, project._env)
end

return M
