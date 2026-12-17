-- The layout on screens of different widths. A headless nvim never lays its windows out for a new
-- 'columns', so this drives a child nvim with a UI attached, which a resize really resizes.
--   nvim --headless -u NONE -l tests/wide_spec.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")

local failures = 0
local function check(ok, msg) print((ok and "ok   " or "FAIL ") .. msg) if not ok then failures = failures + 1 end end

-- A msgpack-rpc client of our own: with jobstart's `rpc`, the child's redraw notifications would
-- be taken for calls to this nvim, and the channel closed.
local stdin, stdout = assert(vim.uv.new_pipe()), assert(vim.uv.new_pipe())
local child = vim.uv.spawn(vim.v.progpath, { args = { "--embed", "-u", "NONE", "-i", "NONE", "-n" }, stdio = { stdin, stdout, nil } }, function() end)
assert(child, "could not start nvim")
local unpack = vim.mpack.Unpacker()
local replies, next_id = {}, 0
stdout:read_start(function(_, data)
  local pos = 1
  while data and pos <= #data do
    local msg
    msg, pos = unpack(data, pos)
    if msg == nil then
      break -- the rest of a message comes with the next read
    elseif msg[1] == 1 then
      replies[msg[2]] = msg
    end
  end
end)
local function request(method, ...)
  next_id = next_id + 1
  local id = next_id
  stdin:write(vim.mpack.encode({ 0, id, method, { ... } }))
  assert(vim.wait(10000, function() return replies[id] ~= nil end, 5), "no reply to " .. method)
  local reply = replies[id]
  replies[id] = nil
  if reply[3] ~= vim.NIL then
    error(method .. ": " .. vim.inspect(reply[3]))
  end
  return reply[4]
end
local function lua(code, ...)
  return request("nvim_exec_lua", code, { ... })
end
local function settle()
  vim.wait(150, function() return false end) -- the layout re-fits on the child's next tick
  lua("vim.cmd('redraw')")
end

request("nvim_ui_attach", 320, 40, { ext_linegrid = true })
lua([[
  local root = ...
  -- An empty data directory, so no server on this machine is found and connected to.
  vim.env.T3CODE_HOME, vim.env.T3CODE_ORIGIN, vim.env.T3CODE_TOKEN = vim.fn.tempname(), nil, nil
  vim.opt.rtp:prepend(root)
  dofile(root .. "/plugin/t3code.lua")
  local t3 = require("t3code")
  t3.client = function() return { status = "connected", stream = function() return { cancel = function() end } end } end
  t3.connect = t3.client
  t3.request = function(_, _, cb) cb({ message = "stubbed" }) end
  local store = require("t3code.store")
  store.synced = true
  store.projects.p1 = { id = "p1", title = "one", workspaceRoot = root }
  store.threads.A = { id = "A", projectId = "p1", title = "A", status = "idle" }
  vim.cmd("T3Sidebar")
  t3.open("A")
]], root)
settle()

--- The tab's windows left to right, as "kind width/padding".
local function row()
  return lua([[
    local layout = require("t3code.ui.layout")
    local out = {}
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.api.nvim_win_get_config(w).relative == "" then
        local ft = vim.bo[vim.api.nvim_win_get_buf(w)].filetype
        local kind = layout.is_spacer(w) and "spacer" or ft == "t3code-sidebar" and "sidebar" or ft == "t3code-context" and "panel" or "thread"
        out[#out + 1] = { kind = kind, width = vim.api.nvim_win_get_width(w), pad = vim.fn.getwininfo(w)[1].textoff }
      end
    end
    return out
  ]])
end
local function describe(r)
  return table.concat(vim.tbl_map(function(w) return ("%s %d/%d"):format(w.kind, w.width, w.pad) end, r), " | ")
end
local function find(r, kind)
  for _, w in ipairs(r) do
    if w.kind == kind then return w end
  end
end
local function span(r)
  local total = -1
  for _, w in ipairs(r) do total = total + w.width + 1 end
  return total
end
local function resize(columns)
  request("nvim_ui_try_resize", columns, 40)
  settle()
  return row()
end

--- Where the text starts (0-based screen column), and how wide it is.
local function text_at(r)
  local col = 0
  for _, w in ipairs(r) do
    if w.kind == "thread" then
      return col + w.pad, w.width - w.pad
    end
    col = col + w.width + 1
  end
end
local function right_of(r)
  local at, width = text_at(r)
  return span(r) - at - width
end

local r = resize(320)
local at, width = text_at(r)
check(#r == 5 and r[1].kind == "spacer" and r[5].kind == "spacer" and span(r) == 320, "a wide screen opens a spacer at each edge: " .. describe(r))
check(width == 100 and find(r, "thread").pad == 8 and find(r, "panel").pad == 8, "the text is 100 wide, padded 8 on both sides: " .. describe(r))
check(at == right_of(r), ("and centered on the screen: %d left of it, %d right"):format(at, right_of(r)))
local before = describe(r)

for _, columns in ipairs({ 260, 230, 200, 192 }) do
  r = resize(columns)
  local a, w = text_at(r)
  check(span(r) == columns and w == 100, ("at %d columns the text is still 100 wide: %s"):format(columns, describe(r)))
end
r = resize(182)
check(#r == 3 and find(r, "panel") and find(r, "thread").pad == 0, "just room for the text: the panel stays, with no padding: " .. describe(r))
r = resize(181)
local _, alone = text_at(r)
check(not find(r, "panel") and alone >= 100 and span(r) == 181, "a column less and the panel steps aside, leaving the text its width: " .. describe(r))
r = resize(150)
_, alone = text_at(r)
check(#r == 2 and not find(r, "panel") and alone >= 100, "and stays aside on a narrower screen: " .. describe(r))
r = resize(320)
check(describe(r) == before, "widening again puts it all back: " .. describe(r))

-- Long titles widen the sidebar into the left spacer; the text, the panel and the right spacer stay put.
lua([[
  local store = require("t3code.store")
  store.threads.L = { id = "L", projectId = "p1", title = ("a long title that would be cut "):rep(2), status = "idle" }
  for _, fn in ipairs(store.listeners) do fn() end
]])
settle()
settle()
r = row()
local full = lua([[
  for _, line in ipairs(vim.api.nvim_buf_get_lines(require("t3code.ui.sidebar").buffer(), 0, -1, false)) do
    if line:find("a long title") then return not line:find("…", 1, true) end
  end
]])
local grown_at, grown_width = text_at(r)
check(find(r, "sidebar").width > 42 and full, "a long title widens the sidebar so it shows in full: " .. describe(r))
check(grown_at == at and grown_width == 100 and r[#r].width == 62 and find(r, "panel").width == 46,
  "and the text, the panel and the right spacer do not move: " .. describe(r) .. " (was " .. before .. ")")
r = resize(200)
check(find(r, "sidebar").width == 42, "without a left share to spare, the sidebar keeps its width: " .. describe(r))
r = resize(320)

-- A move never stops on a spacer.
local function ft() return lua("return vim.bo.filetype") end
lua([[vim.api.nvim_set_current_win(vim.fn.bufwinid(require("t3code.ui.sidebar").buffer()))]])
lua("vim.cmd('wincmd h')")
check(ft() == "t3code-sidebar", "moving left off the sidebar stays on it")
lua("vim.cmd('wincmd l')")
check(ft() == "markdown", "moving right reaches the thread in one move")
lua("vim.cmd('wincmd l') vim.cmd('wincmd l')")
check(ft() == "t3code-context", "moving right off the panel stays on it")
request("nvim_input", "<C-w>w")
settle()
check(ft() == "t3code-sidebar", "<C-w>w from the panel cycles on to the sidebar: " .. ft())
request("nvim_input", "<C-w>W")
settle()
check(ft() == "t3code-context", "<C-w>W from the sidebar cycles back to the panel: " .. ft())

-- Dragging the sidebar is a choice: the layout keeps it rather than growing it to fit.
lua([[vim.api.nvim_win_set_width(vim.fn.bufwinid(require("t3code.ui.sidebar").buffer()), 50)]])
settle()
settle()
r = row()
local dragged_at, dragged_width = text_at(r)
check(find(r, "sidebar").width == 50 and dragged_width == 100 and dragged_at == at and span(r) == 320, "a sidebar dragged to 50 stays 50, and the text stays put: " .. describe(r))

-- The padding is the layout's windows' own: a tab opened from the thread or the panel, as
-- diffview opens one, starts without it.
for _, kind in ipairs({ "markdown", "t3code-context" }) do
  local leaked = lua([[
    local kind = ...
    for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
      if vim.bo[vim.api.nvim_win_get_buf(w)].filetype == kind then vim.api.nvim_set_current_win(w) end
    end
    local padded = vim.wo.statuscolumn ~= ""
    vim.cmd("tabnew")
    local out = { padded = padded, statuscolumn = vim.wo.statuscolumn, winbar = vim.wo.winbar }
    vim.cmd("tabclose")
    return out
  ]], kind)
  check(leaked.padded and leaked.statuscolumn == "" and leaked.winbar == "",
    ("a tab opened from the %s window starts without its padding: %s"):format(kind, vim.inspect(leaked)))
end

stdin:write(vim.mpack.encode({ 2, "nvim_command", { "qa!" } }))
vim.wait(2000, function() return child:is_closing() end)
vim.cmd(failures == 0 and "qa!" or "cq!")
