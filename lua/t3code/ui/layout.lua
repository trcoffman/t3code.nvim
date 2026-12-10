-- The T3 Code tab: the sidebar on the left and one content window beside it. The plugin owns every
-- window in this tab, so a thread never lands in some other split and no empty window is left over.
local M = {}

local tab ---@type integer|nil
local home_buf ---@type integer|nil

local function sidebar()
  return require("t3code.ui.sidebar")
end

function M.valid()
  return tab ~= nil and vim.api.nvim_tabpage_is_valid(tab)
end

--- Whether the current tab is the T3 Code tab.
function M.is_current()
  return M.valid() and vim.api.nvim_get_current_tabpage() == tab
end

local function sidebar_win()
  if not M.valid() then
    return nil
  end
  local buf = sidebar().buffer()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
end

local function context_win()
  if not M.valid() then
    return nil
  end
  local buf = require("t3code.ui.context").buffer()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    -- The docked panel only: the floating one a narrow screen gets shows the same buffer.
    if vim.api.nvim_win_get_buf(win) == buf and vim.api.nvim_win_get_config(win).relative == "" then
      return win
    end
  end
end

local function content_win()
  if not M.valid() then
    return nil
  end
  local side, context = sidebar_win(), context_win()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if win ~= side and win ~= context and vim.api.nvim_win_get_config(win).relative == "" then
      return win
    end
  end
end

local wanted_cwd ---@type string|nil

--- The tab's directory follows the open thread's checkout, so a terminal opened from this tab
--- (a kitty tab with the same cwd, say) starts in that project. A tab-local directory moves only
--- when the tab is current, so a change made from elsewhere waits for the next visit.
local function apply_cwd()
  if wanted_cwd and M.is_current() and vim.fn.isdirectory(wanted_cwd) == 1 and vim.fn.getcwd(-1, 0) ~= wanted_cwd then
    vim.cmd("tcd " .. vim.fn.fnameescape(wanted_cwd))
  end
end

---@param dir string|nil
function M.set_cwd(dir)
  wanted_cwd = dir or wanted_cwd
  apply_cwd()
end

vim.api.nvim_create_autocmd("TabEnter", { group = vim.api.nvim_create_augroup("t3code.layout.cwd", {}), callback = apply_cwd })

local context_hidden = false ---@type boolean set by `toggle_context`; the panel stays away until asked back

--- Whether the screen is wide enough to dock the thread panel beside a thread.
local function fits()
  return vim.o.columns >= 120
end

--- The thread panel at the right edge, when there is room for it beside a thread.
local function ensure_context()
  local want = require("t3code").config.context ~= false and not context_hidden and fits()
  local win = context_win()
  if win and not want then
    pcall(vim.api.nvim_win_close, win, true)
  elseif want and not win then
    local content = assert(content_win())
    vim.api.nvim_set_current_win(content)
    vim.cmd(("botright vertical %dsplit"):format(require("t3code.ui.context").WIDTH))
    require("t3code.ui.context").attach(vim.api.nvim_get_current_win())
    vim.api.nvim_set_current_win(content)
  end
end

local float_win ---@type integer|nil the thread panel floating over a thread too narrow to dock it beside

local function float_open()
  return float_win ~= nil and vim.api.nvim_win_is_valid(float_win)
end

--- Where the floating panel sits: down the right edge of the thread's window.
---@param content integer
local function float_config(content)
  local width = math.min(require("t3code.ui.context").WIDTH, vim.api.nvim_win_get_width(content) - 2)
  return {
    relative = "win",
    win = content,
    anchor = "NE",
    row = 0,
    col = vim.api.nvim_win_get_width(content),
    width = math.max(1, width),
    height = math.max(1, vim.api.nvim_win_get_height(content) - 2),
    border = "rounded",
    title = " Thread ",
    title_pos = "left",
  }
end

local function close_float()
  local win = float_win
  float_win = nil
  if win and vim.api.nvim_win_is_valid(win) then
    pcall(vim.api.nvim_win_close, win, true)
  end
end

--- Floats the thread panel over the thread and focuses it, for a screen too narrow to dock it.
local function open_float()
  local content = content_win()
  if not content then
    return
  end
  local context = require("t3code.ui.context")
  float_win = vim.api.nvim_open_win(context.buffer(), true, float_config(content))
  context.attach(float_win)
  vim.wo[float_win].winbar = ""
  vim.wo[float_win].winfixwidth = false
  -- The float is a quick look: leaving it for any other window puts it away.
  vim.api.nvim_create_autocmd("WinLeave", {
    group = vim.api.nvim_create_augroup("t3code.layout.float", {}),
    callback = function()
      if vim.api.nvim_get_current_win() == float_win then
        vim.schedule(close_float)
        return true
      end
    end,
  })
end

--- Whether `win` is the floating thread panel.
---@param win integer
function M.is_context_float(win)
  return float_open() and win == float_win
end

--- Puts the floating thread panel away and returns to the thread.
function M.close_context_float()
  close_float()
  local content = content_win()
  if content then
    vim.api.nvim_set_current_win(content)
  end
end

--- Shows or hides the thread panel to fit the screen's current width. A kitty split beside nvim
--- narrows it after the tab is laid out, and the panel would leave the thread a sliver.
local function refit()
  if not M.is_current() or not content_win() then
    return
  end
  local current = vim.api.nvim_get_current_win()
  if float_open() then
    if fits() then
      -- Room again: the docked panel takes the float's place.
      M.close_context_float()
      current = vim.api.nvim_get_current_win()
    else
      vim.api.nvim_win_set_config(float_win, float_config(assert(content_win())))
    end
  end
  ensure_context()
  if vim.api.nvim_win_is_valid(current) then
    vim.api.nvim_set_current_win(current)
  end
end

vim.api.nvim_create_autocmd({ "VimResized", "TabEnter" }, {
  group = vim.api.nvim_create_augroup("t3code.layout.fit", {}),
  callback = function()
    -- After the resize settles, so the windows report their new widths.
    vim.schedule(refit)
  end,
})

--- What the content window shows before a thread is chosen.
local function home()
  if home_buf and vim.api.nvim_buf_is_valid(home_buf) then
    return home_buf
  end
  home_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[home_buf].buftype = "nofile"
  vim.bo[home_buf].bufhidden = "hide"
  vim.bo[home_buf].swapfile = false
  vim.api.nvim_buf_set_lines(home_buf, 0, -1, false, {
    "",
    "  <CR> or l open · h close · n new thread",
    "  / search · q close this tab",
    "  Click a thread to open it; right-click for more.",
  })
  vim.bo[home_buf].modifiable = false
  return home_buf
end

--- The content window shows only plugin buffers, so it drops the editing chrome. A window split
--- off the sidebar also inherits its fixed buffer and width, which this undoes.
local function style_content(win)
  for opt, value in pairs({
    winfixbuf = false,
    winfixwidth = false,
    number = false,
    relativenumber = false,
    signcolumn = "no",
    foldcolumn = "0",
    cursorline = false,
    list = false,
    spell = false,
    winbar = "%{%v:lua.require('t3code.ui.thread').winbar()%}",
  }) do
    vim.wo[win][opt] = value
  end
end

local function ensure_content()
  local win = content_win()
  if win then
    return win
  end
  local context = context_win()
  if context then
    vim.api.nvim_set_current_win(context)
    vim.cmd("leftabove vertical split")
  else
    vim.api.nvim_set_current_win(assert(sidebar_win()))
    vim.cmd("botright vertical split")
  end
  win = vim.api.nvim_get_current_win()
  style_content(win)
  vim.api.nvim_win_set_buf(win, home())
  style_content(win)
  vim.api.nvim_win_set_width(assert(sidebar_win()), sidebar().width())
  if context then
    vim.api.nvim_win_set_width(context, require("t3code.ui.context").WIDTH)
  end
  return win
end

--- Shows the T3 Code tab, creating it on first use, and leaves the sidebar focused.
function M.open()
  if M.valid() then
    vim.api.nvim_set_current_tabpage(tab)
  else
    vim.cmd("tabnew")
    tab = vim.api.nvim_get_current_tabpage()
    require("t3code.ui.tabline").attach(tab)
    vim.api.nvim_win_set_buf(0, home())
    style_content(0)
  end
  if not sidebar_win() then
    vim.cmd(("topleft vertical %dsplit"):format(sidebar().width()))
    sidebar().attach(vim.api.nvim_get_current_win())
  end
  ensure_content()
  ensure_context()
  vim.api.nvim_set_current_win(assert(sidebar_win()))
end

--- Shows or hides the thread panel on the right.
function M.toggle_context()
  if not M.valid() then
    return
  end
  if float_open() then
    return M.close_context_float()
  end
  if require("t3code").config.context ~= false and not fits() then
    return open_float()
  end
  context_hidden = context_win() ~= nil
  local current = vim.api.nvim_get_current_win()
  ensure_context()
  if vim.api.nvim_win_is_valid(current) then
    vim.api.nvim_set_current_win(current)
  end
end

--- Puts `buf` in the content window and focuses it. Returns the window and the buffer it replaced.
---@param buf integer
---@return integer win, integer previous
function M.show(buf)
  M.open()
  local win = assert(content_win())
  local previous = vim.api.nvim_win_get_buf(win)
  vim.api.nvim_win_set_buf(win, buf)
  -- Window options set locally belong to the buffer on show; a different buffer gets the globals.
  style_content(win)
  vim.api.nvim_set_current_win(win)
  return win, previous
end

function M.focus_context()
  local win = context_win()
  if win then
    vim.api.nvim_set_current_win(win)
  elseif float_open() then
    vim.api.nvim_set_current_win(float_win)
  elseif M.valid() and require("t3code").config.context ~= false and not fits() then
    open_float()
  end
end

---@return boolean focused
function M.focus_sidebar()
  local win = sidebar_win()
  if not win then
    return false
  end
  vim.api.nvim_set_current_tabpage(tab)
  vim.api.nvim_set_current_win(win)
  return true
end

function M.close()
  if not M.valid() or #vim.api.nvim_list_tabpages() == 1 then
    return
  end
  if pcall(vim.cmd, ("tabclose %d"):format(vim.api.nvim_tabpage_get_number(tab))) then
    tab = nil
  end
end

function M.toggle()
  if M.is_current() then
    M.close()
  else
    sidebar().open()
  end
end

return M
