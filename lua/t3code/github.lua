-- GitHub is octo.nvim's job. This only finds the pull requests a thread is linked to and hands
-- one to octo; with octo missing it opens the URL in the browser.
local store = require("t3code.store")

local M = {}

--- The thread's pull requests, newest link last. A thread can have several: one it opened, one an
--- agent linked, the layers of a stack.
---@param thread table
---@return table[] links { repository, number, url, snapshot? }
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
  if legacy and not seen[legacy.url] then
    out[#out + 1] = legacy
  end
  return out
end

--- Opens the pull request in a tab of its own, in the thread's checkout so octo's checkout and review
--- commands run against the right repository.
function M.open_link(link, thread)
  local ok, uri = pcall(function()
    return require("octo.uri").get_pull_request_uri(link.number, link.repository)
  end)
  if ok then
    vim.cmd.tabedit(vim.fn.fnameescape(uri))
    local dir = thread and store.checkout(thread)
    if dir and vim.fn.isdirectory(dir) == 1 then
      vim.cmd("tcd " .. vim.fn.fnameescape(dir))
    end
    return
  end
  vim.notify("t3code: octo.nvim not available; opening in the browser", vim.log.levels.INFO)
  vim.ui.open(link.url)
end

---@param thread_id string
function M.open_pr(thread_id)
  local thread = store.threads[thread_id]
  local found = thread and M.links(thread) or {}
  if #found == 0 then
    return vim.notify("t3code: this thread has no linked pull request", vim.log.levels.INFO)
  end
  if #found == 1 then
    return M.open_link(found[1], thread)
  end
  local items = {}
  for _, link in ipairs(found) do
    items[#items + 1] = { label = ("%s#%d"):format(link.repository, link.number), value = link }
  end
  require("t3code.pickers").pick({ title = "Pull requests", items = items, on_select = function(link) M.open_link(link, thread) end })
end

return M
