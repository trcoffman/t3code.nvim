-- Mouse support for the T3 Code tab: a click acts on the row under it, winbar and composer hints
-- are buttons that press the key they name, and a right click offers the row's actions. It works
-- with Neovim's 'mouse' option, which includes Normal mode by default.
local M = {}

---@class t3code.MouseTarget
---@field line integer   the buffer line clicked
---@field col integer    the buffer column (1-based byte), as getmousepos() reports it
---@field wincol integer the display column within the window's text area (1-based)
---@field below integer  screen rows under the line's last row: >0 is on virtual lines or the filler past the end

--- Where the mouse last went down in the current window, or nil when that was somewhere else
--- (another window, the winbar, a separator).
---@return t3code.MouseTarget|nil
function M.target()
  local pos = vim.fn.getmousepos()
  local win = vim.api.nvim_get_current_win()
  if pos.winid ~= win or pos.line == 0 then
    return nil
  end
  local info = vim.fn.getwininfo(win)[1]
  local wincol = pos.wincol - info.textoff
  if wincol < 1 or pos.wincol > info.width then
    return nil
  end
  -- Virtual lines under a line, and the filler past the buffer's end, report that line; the screen
  -- row tells them apart.
  local text = vim.api.nvim_buf_get_lines(0, pos.line - 1, pos.line, false)[1] or ""
  local last = vim.fn.screenpos(win, pos.line, math.max(1, #text)).row
  return { line = pos.line, col = pos.column, wincol = wincol, below = last > 0 and math.max(0, pos.screenrow - last) or 0 }
end

--- Calls `fn` on a left click in `buf`. A double click acts once, as a single click does.
---@param buf integer
---@param fn fun(at: t3code.MouseTarget)
function M.on_click(buf, fn)
  vim.keymap.set("n", "<LeftRelease>", function()
    local at = M.target()
    if at then
      fn(at)
    end
  end, { buffer = buf, desc = "T3: act on the clicked row" })
  for _, lhs in ipairs({ "<2-LeftMouse>", "<3-LeftMouse>", "<4-LeftMouse>" }) do
    vim.keymap.set("n", lhs, "<LeftMouse>", { buffer = buf, desc = "T3: click" })
  end
end

--- Presses `lhs` in the current window as if typed, so the buffer's own mapping runs. A key the
--- buffer maps in the current mode (Insert, in the composer) is pressed there; anything else is
--- pressed from Normal mode.
---@param lhs string
function M.press(lhs)
  local mode = vim.api.nvim_get_mode().mode:sub(1, 1)
  local prefix = ""
  if mode ~= "n" then
    local mapped = vim.fn.maparg(lhs, mode, false, true)
    if not (mapped and mapped.buffer == 1) then
      prefix = "<C-\\><C-N>"
    end
  end
  vim.api.nvim_feedkeys(vim.keycode(prefix .. lhs), "m", false)
end

local buttons, button_ids = {}, {} ---@type string[], table<string, integer>

--- A statusline segment that presses `lhs` in the window it belongs to when clicked.
---@param lhs string
---@param label string already escaped for a statusline
function M.button(lhs, label)
  local id = button_ids[lhs]
  if not id then
    buttons[#buttons + 1] = lhs
    id = #buttons
    button_ids[lhs] = id
  end
  return ("%%%d@v:lua.__t3code_button@%s%%X"):format(id, label)
end

-- Statusline click handlers must be global functions.
function _G.__t3code_button(id, clicks, button)
  local lhs = buttons[id]
  local win = vim.fn.getmousepos().winid
  -- The second click of a double click would press the key again.
  if not lhs or button ~= "l" or clicks ~= 1 or win == 0 or not vim.api.nvim_win_is_valid(win) then
    return
  end
  vim.api.nvim_set_current_win(win)
  M.press(lhs)
end

--- Segments laid side by side, `sep` between them, as a line shows them.
---@param segments { [1]: string, [2]: string|nil }[] text, and the key a click on it presses
---@param sep string
function M.join(segments, sep)
  return table.concat(
    vim.tbl_map(function(segment)
      return segment[1]
    end, segments),
    sep
  )
end

--- The key of the segment at display column `col` (1-based) of `M.join(segments, sep)`, and
--- whether `col` is on a segment at all (one without a key, say) rather than between or past them.
---@param segments { [1]: string, [2]: string|nil }[]
---@param sep string
---@param col integer
---@return string|nil key, boolean on_segment
function M.key_at(segments, sep, col)
  local from = 1
  for _, segment in ipairs(segments) do
    local to = from + vim.fn.strdisplaywidth(segment[1])
    if col >= from and col < to then
      return segment[2], true
    end
    from = to + vim.fn.strdisplaywidth(sep)
  end
  return nil, false
end

---@alias t3code.MenuItem { [1]: string, [2]: fun() }

local menus = {} ---@type table<integer, fun(): t3code.MenuItem[]>
local shown = {} ---@type string[] menu names added to PopUp for the current right click
local actions = {} ---@type fun()[]

local function on_menu_popup()
  for _, name in ipairs(shown) do
    pcall(vim.cmd, "aunmenu PopUp." .. name)
  end
  shown, actions = {}, {}
  local items = menus[vim.api.nvim_get_current_buf()]
  items = items and items() or {}
  if #items == 0 then
    return
  end
  -- Ours come first, above the built-in Copy and Paste.
  for i, item in ipairs(items) do
    actions[i] = item[2]
    local name = vim.fn.escape(item[1], " .\\|"):gsub("&", "&&")
    vim.cmd(("anoremenu .%d PopUp.%s <Cmd>lua require('t3code.ui.mouse').run_menu(%d)<CR>"):format(i, name, i))
    shown[#shown + 1] = name
  end
  local sep = "-t3code-"
  vim.cmd(("anoremenu .%d PopUp.%s <Nop>"):format(#items + 1, sep))
  shown[#shown + 1] = sep
end

---@param i integer
function M.run_menu(i)
  local fn = actions[i]
  if fn then
    fn()
  end
end

--- Adds the items `fn` returns to the right-click menu while it opens over `buf`. Neovim has moved
--- the cursor to the click by then (with the default 'mousemodel'), so `fn` can read it.
---@param buf integer
---@param fn fun(): t3code.MenuItem[]
function M.menu(buf, fn)
  if next(menus) == nil then
    vim.api.nvim_create_autocmd("MenuPopup", {
      group = vim.api.nvim_create_augroup("t3code.mouse.menu", {}),
      callback = on_menu_popup,
    })
  end
  menus[buf] = fn
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      menus[buf] = nil
    end,
  })
end

return M
