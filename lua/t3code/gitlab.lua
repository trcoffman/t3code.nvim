-- GitLab is gitlab.nvim's job. This hands a thread's merge request to gitlab.nvim, which reviews it
-- against the thread's checkout (detached-HEAD jj checkouts included), so it needs that checkout on
-- this machine; without it, or without gitlab.nvim, the URL opens in the browser.
--
-- gitlab.nvim keeps one merge request loaded at a time. Once one is open, its own commands (the
-- `gl` keymaps by default: summary, discussions, approve, pipeline, merge…) act on it.
local store = require("t3code.store")

local M = {}

--- gitlab.nvim, when it is installed and can open a merge request by IID without checking it out.
---@return table|nil
local function gitlab()
  local ok, mod = pcall(require, "gitlab")
  if ok and type(mod) == "table" and type(mod.open_merge_request) == "function" then
    return mod
  end
end

--- Opens the merge request in a tab of its own rooted at the thread's checkout, and loads it into
--- gitlab.nvim: the summary first, or the reviewer with `opts.review`.
---@param link table
---@param thread table|nil
---@param opts? { review?: boolean }
function M.open_link(link, thread, opts)
  local plugin = gitlab()
  if not plugin then
    vim.notify("t3code: gitlab.nvim not available; opening in the browser", vim.log.levels.INFO)
    return vim.ui.open(link.url)
  end
  local dir = thread and store.checkout(thread)
  if not dir or vim.fn.isdirectory(dir) == 0 then
    vim.notify("t3code: the thread's checkout is not on this machine; opening in the browser", vim.log.levels.INFO)
    return vim.ui.open(link.url)
  end
  -- gitlab.nvim runs git and its server in the working directory: give the merge request a tab
  -- whose directory is the checkout, as octo's pull requests get.
  vim.cmd.tabnew()
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  pcall(vim.api.nvim_buf_set_name, buf, ("t3code://gitlab/%s!%d"):format(link.repository or "mr", link.number))
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
    ("%s  %s!%d"):format(require("t3code.forge").GITLAB_ICON, link.repository or "", link.number),
    link.snapshot and link.snapshot.title or "",
    "",
    "Loading the merge request in gitlab.nvim…",
    "",
    "Its commands act on it once loaded; `g?` in a gitlab.nvim window lists them.",
    link.url,
  })
  vim.bo[buf].modifiable = false
  vim.cmd("tcd " .. vim.fn.fnameescape(dir))
  plugin.open_merge_request({ iid = link.number, open_reviewer = opts and opts.review or false })
end

return M
