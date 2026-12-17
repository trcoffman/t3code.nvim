-- The T3 Code tab: the sidebar on the left and one content window beside it. The plugin owns every
-- window in this tab, so a thread never lands in some other split and no empty window is left over.
local M = {}

local tab ---@type integer|nil
local home_buf ---@type integer|nil

-- The thread's text is kept to a readable column, centered on the screen. A wide screen's spare
-- width pads the text first, up to PADDING columns each side; then the sidebar widens to show its
-- titles in full; then blank windows at the screen's edges take the rest, so the panels stay next
-- to the text instead of a wide gap away. See `M.plan`.
local MAX_WIDTH, PADDING = 100, 8
local MAX_GUTTER = 30 -- Neovim draws a 'statuscolumn' at most 47 columns wide, and a sliver adds to it
local SIDEBAR_MAX = 80 -- the widest the sidebar grows to show its titles in full

local text_width ---@type integer|nil the thread's, at the last fit
local SPACER = "t3code-spacer" -- the filetype that marks a spacer, so one outlives a :T3Reload
local spacer_buf ---@type integer|nil

local function sidebar()
  return require("t3code.ui.sidebar")
end

---@param win integer
local function is_spacer(win)
  return vim.api.nvim_win_is_valid(win) and vim.bo[vim.api.nvim_win_get_buf(win)].filetype == SPACER
end
M.is_spacer = is_spacer

function M.valid()
  return tab ~= nil and vim.api.nvim_tabpage_is_valid(tab)
end

--- Whether the current tab is the T3 Code tab.
function M.is_current()
  return M.valid() and vim.api.nvim_get_current_tabpage() == tab
end

--- Windows are told apart by filetype, so finding one never creates its buffer: the layout is
--- fitted on every resize, after a `:T3Reload` too.
---@param win integer
---@param filetype string
local function shows(win, filetype)
  return vim.bo[vim.api.nvim_win_get_buf(win)].filetype == filetype
end

local function sidebar_win()
  if not M.valid() then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if shows(win, "t3code-sidebar") then
      return win
    end
  end
end

local function context_win()
  if not M.valid() then
    return nil
  end
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    -- The docked panel only: the floating one a narrow screen gets shows the same buffer.
    if shows(win, "t3code-context") and vim.api.nvim_win_get_config(win).relative == "" then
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
    if win ~= side and win ~= context and not is_spacer(win) and vim.api.nvim_win_get_config(win).relative == "" then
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

--- Whether the screen is wide enough to dock the thread panel beside a thread: with room for the
--- text at its full `max_width` between the sidebar and the panel, else 120 columns.
local function fits()
  local config = require("t3code").config
  local max_width = config.max_width == nil and MAX_WIDTH or config.max_width
  if not max_width then
    return vim.o.columns >= 120
  end
  return vim.o.columns >= sidebar().width() + require("t3code.ui.context").WIDTH + 2 + max_width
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

--- A blank gutter `width` columns wide, in the background of the window it is drawn in.
---@param width integer
function M.gutter(width)
  -- While a 'statuscolumn' is drawn, the window drawn is the current one; `actual_curwin` is the real one.
  local active = vim.api.nvim_get_current_win() == tonumber(vim.g.actual_curwin)
  local hl = (active or vim.tbl_isempty(vim.api.nvim_get_hl(0, { name = "NormalNC" }))) and "Normal" or "NormalNC"
  return "%#" .. hl .. "#" .. (" "):rep(width)
end

local gutters = {} ---@type table<integer, integer> each window's padding, by window

---@param win integer
---@param width integer
local function set_gutter(win, width)
  gutters[win] = width > 0 and width or nil
  -- Local to the window, as :setlocal is: set as :set does, every tab or window opened from it
  -- (diffview's, say) would start with the padding and no line numbers.
  local value = width > 0 and ("%%{%%v:lua.require't3code.ui.layout'.gutter(%d)%%}"):format(width) or ""
  vim.api.nvim_set_option_value("statuscolumn", value, { win = win, scope = "local" })
end

--- The padding the layout gives `win`. Neovim reports a new 'statuscolumn' width only once it has
--- drawn the window, and the thread draws its box under the transcript to fit before then.
---@param win integer
---@return integer
function M.padding(win)
  return vim.wo[win].statuscolumn ~= "" and gutters[win] or 0
end

local function spacer_buffer()
  if spacer_buf and vim.api.nvim_buf_is_valid(spacer_buf) then
    return spacer_buf
  end
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.bo[buf].filetype == SPACER then
      spacer_buf = buf
      return buf
    end
  end
  spacer_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[spacer_buf].buftype = "nofile"
  vim.bo[spacer_buf].bufhidden = "hide"
  vim.bo[spacer_buf].swapfile = false
  vim.bo[spacer_buf].filetype = SPACER
  vim.bo[spacer_buf].modifiable = false
  return spacer_buf
end

--- The spacer at the `side` edge of the tab, running its full height, if there is one.
---@param side "left"|"right"
---@return integer|nil
local function edge_spacer(side)
  local layout = vim.fn.winlayout(vim.api.nvim_tabpage_get_number(tab))
  if layout[1] ~= "row" then
    return nil
  end
  local edge = layout[2][side == "left" and 1 or #layout[2]]
  return edge[1] == "leaf" and is_spacer(edge[2]) and edge[2] or nil
end

--- Opens the blank windows at the tab's edges `left` and `right` columns wide (0 for none), and
--- closes any other: one a split has since put a window outside of is opened again at the edge.
---@param left integer
---@param right integer
local function set_spacers(left, right)
  local keep = { left = left > 0 and edge_spacer("left") or nil, right = right > 0 and edge_spacer("right") or nil }
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if is_spacer(win) and win ~= keep.left and win ~= keep.right then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end
  for side, width in pairs({ left = left, right = right }) do
    local win = keep[side]
    if width > 0 and not win then
      win = vim.api.nvim_open_win(spacer_buffer(), false, { split = side, win = -1, width = width })
      local fill = vim.go.fillchars
      for opt, value in pairs({
        winfixwidth = true,
        winfixbuf = true,
        number = false,
        relativenumber = false,
        signcolumn = "no",
        foldcolumn = "0",
        statuscolumn = "",
        cursorline = false,
        cursorcolumn = false,
        colorcolumn = "",
        list = false,
        spell = false,
        wrap = false,
        winbar = "",
        statusline = " ",
        fillchars = (fill ~= "" and fill .. "," or "") .. "eob: ",
      }) do
        vim.wo[win][opt] = value
      end
    end
    if win then
      vim.api.nvim_win_set_width(win, width)
    end
  end
end

--- How the width around the thread's text is shared out on a screen `columns` wide. Padding
--- beside the text comes first. The rest centers the text on the screen, so that there is as much
--- to its left, sidebar and all, as to its right. Of the left side's share the sidebar takes what it
--- needs to show its titles in full, and a blank spacer at each edge takes what remains. Nothing
--- right of the sidebar moves as it grows.
---@param columns integer
---@param side integer the sidebar's width, 0 for none
---@param panel integer|nil the docked panel's width, nil for none
---@param max_width integer|false
---@param cap integer the padding each side before the rest is shared out
---@param wanted integer|nil the width the sidebar's lines need in full; nil keeps it as it is
---@return { side: integer, pad_left: integer, pad_right: integer, outer_left: integer, outer_right: integer }
function M.plan(columns, side, panel, max_width, cap, wanted)
  local plan = { side = side, pad_left = 0, pad_right = 0, outer_left = 0, outer_right = 0 }
  local separators = (side > 0 and 1 or 0) + (panel and 1 or 0)
  local slack = max_width and (columns - side - (panel or 0) - separators - max_width) or 0
  if slack <= 0 then
    return plan
  end
  -- Without a panel, the right side's padding is the text running that much wider.
  plan.pad_left = math.min(cap, math.floor(slack / 2))
  plan.pad_right = math.min(cap, slack - plan.pad_left)
  local rest = slack - plan.pad_left - plan.pad_right
  local left = math.max(0, math.min(rest, math.floor((rest + (panel or 0) - side) / 2)))
  local right = rest - left
  local grow = side > 0 and math.min(left, math.max(0, math.min(wanted or side, SIDEBAR_MAX) - side)) or 0
  left = left - grow
  -- A sliver of a spacer would come and go with every resize, and costs a separator column too:
  -- until one would be as wide as the padding, those columns pad the text instead.
  local least = math.max(2, cap)
  if left < least then
    plan.pad_left, left = plan.pad_left + left, 0
  end
  if right < least then
    plan.pad_right, right = plan.pad_right + right, 0
  end
  plan.side = side + grow
  plan.outer_left = left > 0 and left - 1 or 0
  plan.outer_right = right > 0 and right - 1 or 0
  return plan
end

--- The width the tab's windows span: 'columns' once Neovim has laid them out for it. Fitted to
--- this, the layout never asks for windows wider than the screen they are drawn on.
local function span()
  local function width(node)
    if node[1] == "leaf" then
      return vim.api.nvim_win_get_width(node[2])
    elseif node[1] == "col" then
      return width(node[2][1])
    end
    local total = -1
    for _, child in ipairs(node[2]) do
      total = total + width(child) + 1
    end
    return total
  end
  return width(vim.fn.winlayout(vim.api.nvim_tabpage_get_number(tab)))
end

--- Lays the tab out by `M.plan`: the text at `max_width` columns, or what is left on a narrower screen.
local function fit()
  if not M.is_current() then
    return
  end
  local content = content_win()
  if not content then
    return set_spacers(0, 0)
  end
  local config = require("t3code").config
  local max_width = config.max_width == nil and MAX_WIDTH or config.max_width
  local cap = math.max(0, math.min(config.padding or PADDING, MAX_GUTTER))
  local side, panel = sidebar_win(), context_win()
  local side_width = side and sidebar().width() or 0
  local panel_width = panel and require("t3code.ui.context").WIDTH or 0
  local plan = M.plan(span(), side_width, panel and panel_width or nil, max_width, cap, side and sidebar().wanted_width())
  local pad_left, pad_right = plan.pad_left, plan.pad_right

  set_spacers(plan.outer_left, plan.outer_right)
  set_gutter(content, pad_left)
  if side then
    sidebar().fitted(plan.side)
    vim.api.nvim_win_set_width(side, plan.side)
  end
  if panel then
    set_gutter(panel, pad_right)
    vim.api.nvim_set_option_value("winbar", (" "):rep(pad_right) .. "%#Title# Thread", { win = panel, scope = "local" })
    vim.api.nvim_win_set_width(panel, panel_width + pad_right)
  end
  local width = vim.api.nvim_win_get_width(content) - pad_left
  if width ~= text_width then
    text_width = width
    require("t3code.ui.thread").redraw()
  end
end

--- Fits the layout again once the current event is done: the sidebar's titles changed width.
function M.refit_soon()
  vim.schedule(fit)
end

-- A spacer is never somewhere to be: a move into one carries on to the window past it, or back.
local last_key = ""
vim.on_key(function(_, typed)
  if typed and typed ~= "" then
    last_key = typed
  end
end, vim.api.nvim_create_namespace("t3code.layout.keys"))

local closing = false -- a window is being closed, and Neovim is entering the one it leaves the cursor in
local spacer_group = vim.api.nvim_create_augroup("t3code.layout.spacer", {})
vim.api.nvim_create_autocmd("WinClosed", {
  group = spacer_group,
  callback = function(args)
    gutters[tonumber(args.match)] = nil
    closing = true
    vim.schedule(function()
      closing = false
    end)
  end,
})

---@param win integer
local function pass_through(win)
  if vim.api.nvim_get_current_win() ~= win or not is_spacer(win) then
    return
  end
  local wins = vim.tbl_filter(function(w)
    return vim.api.nvim_win_get_config(w).relative == ""
  end, vim.api.nvim_tabpage_list_wins(0))
  local step = (last_key == "w" or last_key == "\23") and 1 or last_key == "W" and -1 or 0
  local to
  if step ~= 0 then
    -- <C-w>w and <C-w>W cycle through the windows: on to the next one that is not a spacer.
    local at = 1
    for i, w in ipairs(wins) do
      at = w == win and i or at
    end
    for i = 1, #wins - 1 do
      local next_win = wins[(at - 1 + i * step) % #wins + 1]
      if not is_spacer(next_win) then
        to = next_win
        break
      end
    end
  else
    -- A move left or right off the edge, or a click: stay where it came from.
    local from = vim.fn.win_getid(vim.fn.winnr("#"))
    to = (from ~= 0 and not is_spacer(from)) and from or content_win()
  end
  if to and vim.api.nvim_win_is_valid(to) then
    vim.api.nvim_set_current_win(to)
  end
end

vim.api.nvim_create_autocmd("WinEnter", {
  group = spacer_group,
  callback = function()
    local win = vim.api.nvim_get_current_win()
    if not is_spacer(win) then
      return
    end
    -- Entered as another window closes: move on once the close is done, not in the middle of it.
    if closing then
      vim.schedule(function()
        pass_through(win)
      end)
    else
      pass_through(win)
    end
  end,
})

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
  fit()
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

-- A sidebar dragged wider, or the composer opening, moves the space around the text.
vim.api.nvim_create_autocmd("WinResized", {
  group = vim.api.nvim_create_augroup("t3code.layout.refit", {}),
  callback = function()
    vim.schedule(fit)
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
  fit()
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
  fit()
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
  fit()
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
