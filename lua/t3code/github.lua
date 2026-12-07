-- GitHub is octo.nvim's job. This hands a thread's pull request to octo; with octo missing it opens
-- the URL in the browser. Finding a thread's links and telling GitHub from GitLab is t3code.forge.
local store = require("t3code.store")

local M = {}

--- Opens the pull request in a tab of its own, in the thread's checkout so octo's checkout and review
--- commands run against the right repository.
function M.open_link(link, thread)
  if not link.repository then
    -- The branch's own pull request, from the VCS status, carries only its number and URL.
    return vim.ui.open(link.url)
  end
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

-- Kept for configurations that call these directly; they cover GitLab merge requests too.
function M.links(thread)
  return require("t3code.forge").links(thread)
end

function M.open_pr(thread_id)
  return require("t3code.forge").open_pr(thread_id)
end

return M
