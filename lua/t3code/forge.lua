-- The pull requests (GitHub) and merge requests (GitLab) a thread is linked to. Each host has a
-- plugin that does the real work: octo.nvim for GitHub (t3code.github) and gitlab.nvim for GitLab
-- (t3code.gitlab). This finds the links, tells the hosts apart, and hands a link to its plugin.
local store = require("t3code.store")

local M = {}

M.GITHUB_ICON = "󰊤"
M.GITLAB_ICON = "󰮠"

--- The thread's pull and merge requests, newest link last. A thread can have several: one it
--- opened, one an agent linked, the layers of a stack.
---@param thread table
---@return table[] links { host?, repository, number, url, snapshot? }
function M.links(thread)
  local out, seen = {}, {}
  for _, link in ipairs(thread.pullRequests or {}) do
    -- A dismissed stack member stays in the list only so a sync does not add it back.
    if not seen[link.url] and link.source ~= "stack-dismissed" then
      seen[link.url] = true
      out[#out + 1] = link
    end
  end
  local legacy = thread.linkedPullRequest
  if legacy and legacy ~= vim.NIL and not seen[legacy.url] then
    seen[legacy.url] = true
    out[#out + 1] = legacy
  end
  -- The open request the server found for the thread's branch, which no one linked by hand.
  local branch = thread.branchPullRequest
  if branch and branch ~= vim.NIL and not seen[branch.url] then
    out[#out + 1] = branch
  end
  return out
end

--- Which host a link is on. Self-hosted GitLab is told apart by its `/-/merge_requests/` URLs.
---@param link table
---@return "github"|"gitlab"
function M.kind(link)
  local url = link.url or ""
  local host = link.host or url:match("^%a[%w+.-]*://([^/]+)") or ""
  if host:lower():find("gitlab", 1, true) or url:find("/-/merge_requests/", 1, true) then
    return "gitlab"
  end
  return "github"
end

--- The host of a checkout's remote, from the VCS status's sourceControlProvider.
---@param status table|nil
---@return "github"|"gitlab"
function M.status_kind(status)
  local provider = status and status.sourceControlProvider
  return (provider and provider.kind == "gitlab") and "gitlab" or "github"
end

---@param kind "github"|"gitlab"
function M.icon(kind)
  return kind == "gitlab" and M.GITLAB_ICON or M.GITHUB_ICON
end

--- "MR" or "PR".
---@param kind "github"|"gitlab"
function M.noun(kind)
  return kind == "gitlab" and "MR" or "PR"
end

--- How the host writes a reference: `!12` for a merge request, `#12` for a pull request.
---@param link table
---@param repository string|nil prefix, e.g. "group/project"
function M.ref(link, repository)
  return ("%s%s%d"):format(repository or "", M.kind(link) == "gitlab" and "!" or "#", link.number)
end

--- Opens one link with its host's plugin.
---@param link table
---@param thread table|nil
---@param opts? { review?: boolean } review: open a merge request in gitlab.nvim's reviewer
function M.open_link(link, thread, opts)
  if M.kind(link) == "gitlab" then
    return require("t3code.gitlab").open_link(link, thread, opts)
  end
  return require("t3code.github").open_link(link, thread)
end

--- Opens the thread's pull or merge request, asking which when it has several.
---@param thread_id string
---@param opts? { review?: boolean }
function M.open_pr(thread_id, opts)
  local thread = store.threads[thread_id]
  local found = thread and M.links(thread) or {}
  if #found == 0 then
    return vim.notify("t3code: this thread has no linked pull or merge request", vim.log.levels.INFO)
  end
  if #found == 1 then
    return M.open_link(found[1], thread, opts)
  end
  local items = {}
  for _, link in ipairs(found) do
    local kind = M.kind(link)
    local title = link.snapshot and link.snapshot.title
    items[#items + 1] = {
      label = ("%s %s%s"):format(M.icon(kind), M.ref(link, link.repository), title and ("  " .. title) or ""),
      value = link,
    }
  end
  require("t3code.pickers").pick({
    title = "Pull & merge requests",
    items = items,
    on_select = function(link)
      M.open_link(link, thread, opts)
    end,
  })
end

return M
