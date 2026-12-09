-- Names the T3 Code tab. The tab carries `t:tabname`, which lualine's tabs component and similar
-- tabline plugins already show. Neovim's built-in tabline has no tab names, so when the user has not
-- set 'tabline' the plugin supplies one that looks like the built-in one but honours `t:tabname`.
local M = {}

M.NAME = "T3 Code"

local function label(tab)
  local ok, name = pcall(vim.api.nvim_tabpage_get_var, tab, "tabname")
  local wins = vim.tbl_filter(function(win)
    return vim.api.nvim_win_get_config(win).relative == ""
  end, vim.api.nvim_tabpage_list_wins(tab))
  local modified = false
  for _, win in ipairs(wins) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].modified and vim.bo[buf].buftype == "" then
      modified = true
    end
  end
  if not (ok and type(name) == "string" and name ~= "") then
    local buf = vim.api.nvim_win_get_buf(vim.api.nvim_tabpage_get_win(tab))
    name = vim.api.nvim_buf_get_name(buf)
    name = name == "" and "[No Name]" or vim.fn.pathshorten(vim.fn.fnamemodify(name, ":~:."))
  end
  local prefix = (#wins > 1 and tostring(#wins) or "") .. (modified and "+" or "")
  return (prefix ~= "" and prefix .. " " or "") .. name:gsub("%%", "%%%%")
end

--- The 'tabline' expression: the built-in layout, with `t:tabname` in place of the buffer name.
function M.render()
  local current = vim.api.nvim_get_current_tabpage()
  local parts = {}
  for i, tab in ipairs(vim.api.nvim_list_tabpages()) do
    parts[#parts + 1] = ("%%#%s#%%%dT %s "):format(tab == current and "TabLineSel" or "TabLine", i, label(tab))
  end
  parts[#parts + 1] = "%#TabLineFill#%T%="
  if #parts > 2 then
    parts[#parts + 1] = "%#TabLine#%999XX"
  end
  return table.concat(parts)
end

local EXPR = "%!v:lua.require't3code.ui.tabline'.render()"

--- Names `tab` and, if the user has no tabline of their own, installs this one.
---@param tab integer
function M.attach(tab)
  vim.t[tab].tabname = M.NAME
  if vim.o.tabline == "" then
    vim.o.tabline = EXPR
  end
end

return M
