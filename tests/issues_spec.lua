-- A thread's linked issues: the panel's rows, the detail buffer, linking and unlinking. The server
-- is stubbed.
--   nvim --headless -u NONE -l tests/issues_spec.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:prepend(root)
dofile(root .. "/plugin/t3code.lua")

local failures = 0
local function check(ok, msg) print((ok and "ok   " or "FAIL ") .. msg) if not ok then failures = failures + 1 end end

local issues = require("t3code.issues")
local store = require("t3code.store")
local t3 = require("t3code")

local gh = {
  tracker = "github", host = "github.com", scope = "o/r", key = "12", projectId = "p1",
  url = "https://github.com/o/r/issues/12", source = "manual", linkedAt = "2026-12-01T00:00:00Z",
  displayKey = "#12", title = "Crash on   start",
}
local linear = {
  tracker = "linear", host = "linear.app", scope = "ENG", key = "ENG-4", projectId = "p1",
  url = "https://linear.app/x/issue/ENG-4", source = "agent", linkedAt = "2026-12-02T00:00:00Z",
  displayKey = "ENG-4", title = "Plan the thing",
}

check(issues.key(gh) == issues.key(vim.tbl_extend("force", gh, { host = "GitHub.com", scope = " O/R " })), "keys compare as the server's do: host and scope ignore case")
local links = issues.links({ issues = { gh, linear, vim.tbl_extend("force", gh, { projectId = "p2" }) } })
check(#links == 2 and links[1] == gh and links[2] == linear, "links drop the same issue linked through another project")
check(#issues.links({ issues = vim.NIL }) == 0 and #issues.links(nil) == 0, "no issues, or a server that predates them, is an empty list")
check(issues.label(gh) == "#12: Crash on start", "a label is the key and the title on one line")

-- Stub the server.
local requests, dispatched = {}, {}
local answers = {}
t3.request = function(tag, payload, cb)
  requests[#requests + 1] = { tag = tag, payload = payload }
  local answer = answers[tag]
  if type(answer) == "function" then
    answer = answer(payload)
  end
  cb(answer and answer.err, answer and answer.value)
end
t3.dispatch = function(command, cb)
  dispatched[#dispatched + 1] = command
  if cb then cb(nil) end
end
local picked
require("t3code.pickers").pick = function(opts) picked = opts end
local opened_url
vim.ui.open = function(url) opened_url = url end

store.projects.p1 = { id = "p1", title = "one", workspaceRoot = vim.fn.tempname() }
store.threads.t1 = { id = "t1", projectId = "p1", title = "a", issues = { gh, linear } }
store.threads.t2 = { id = "t2", projectId = "p1", title = "b" }

-- The thread panel lists them, and a row opens the issue.
local context = require("t3code.ui.context")
local buf = context.buffer()
context.set_thread("t1")
local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
check(text:find(issues.ICON .. "  #12", 1, true) ~= nil and text:find(issues.ICON .. "  ENG-4", 1, true) ~= nil, "the panel lists each linked issue by its key")
check(text:find("Crash on start", 1, true) ~= nil, "under its title")
context.set_thread("t2")
text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
check(text:find("Link an issue", 1, true) ~= nil, "a thread with none offers to link one")
store.threads.t2.issues = { gh }
context.on_store_change()
text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
check(text:find(issues.ICON .. "  #12", 1, true) ~= nil and not text:find("Link an issue", 1, true), "linking one redraws the panel")
store.threads.t2.issues = nil

-- Several issues: open asks which.
picked = nil
issues.open_issue("t1")
check(picked and #picked.items == 2, "a thread with two issues asks which to open")

-- The detail buffer.
answers["issues.detail"] = { value = {
  tracker = "github", host = "github.com", scope = "o/r", key = "12", displayKey = "#12", title = "Crash on start",
  url = gh.url, author = { login = "ann" }, state = { category = "open", name = "Open" },
  createdAt = "2026-12-01T00:00:00Z", updatedAt = "2026-12-02T00:00:00Z", closedAt = vim.NIL,
  assignees = { { login = "bob" } }, labels = { { name = "bug" } }, commentCount = 1,
  projectId = "p1", projectTitle = "one", writable = true,
  capabilities = { comment = true, edit = true },
  viewerPermissions = { setState = true, comment = true, edit = true, labels = true, assignees = true },
  states = { { category = "open", name = "Open" }, { category = "closed", name = "Closed", closeReason = "completed" } },
  viewer = "me", body = "It crashes.", comments = { { id = "c1", author = { login = "cat" }, body = "Me too", createdAt = "2026-12-02T00:00:00Z", url = vim.NIL } },
  commentsCursor = "older-1",
  events = { { id = "e1", kind = "labeled", actor = { login = "ann" }, createdAt = "2026-12-01T01:00:00Z", detail = "bug" } },
  linkedPullRequests = { { repository = "o/r", number = 3, title = "Fix crash", url = "u", state = "open", isDraft = false, closesIssue = true } },
} }
local tabs = #vim.api.nvim_list_tabpages()
issues.open(gh, "t1")
check(#vim.api.nvim_list_tabpages() == tabs + 1, "an issue opens in a tab of its own")
local ibuf = vim.api.nvim_get_current_buf()
local detail_req = requests[#requests]
check(detail_req.tag == "issues.detail" and detail_req.payload.projectId == "p1" and detail_req.payload.scope == "o/r" and detail_req.payload.key == "12", "it is read through the link's project")
text = table.concat(vim.api.nvim_buf_get_lines(ibuf, 0, -1, false), "\n")
check(text:find("# #12 Crash on start", 1, true) == 1, "the issue's key and title head the buffer")
check(text:find("Assignees: @bob", 1, true) and text:find("Labels: bug", 1, true), "with its people and labels")
check(text:find("Linked to this thread", 1, true) ~= nil, "and whether the thread links it")
check(text:find("o/r#3 Fix crash (open, closes this)", 1, true) ~= nil, "the pull requests that close it")
check(text:find("It crashes.", 1, true) and text:find("## @cat", 1, true), "its body and comments")
check(text:find("@ann added the label bug", 1, true) ~= nil, "what happened to it, between the comments")
check(text:find("`o` loads them", 1, true) ~= nil, "and that older comments are there to load")
local bar = vim.wo.winbar
check(bar:find("c comment", 1, true) and bar:find("s state", 1, true) and bar:find("L unlink", 1, true), "the winbar offers what the viewer may do")

answers["issues.comments"] = { value = { comments = { { id = "c0", author = { login = "dan" }, body = "First!", createdAt = "2026-12-01T02:00:00Z" } }, nextCursor = vim.NIL } }
vim.api.nvim_feedkeys("o", "x", false)
text = table.concat(vim.api.nvim_buf_get_lines(ibuf, 0, -1, false), "\n")
check(text:find("First!", 1, true) and not text:find("`o` loads them", 1, true), "o loads the older comments")
check(requests[#requests].payload.cursor == "older-1", "from the cursor the detail handed over")

vim.api.nvim_feedkeys(vim.keycode("<C-b>"), "x", false)
check(opened_url == gh.url, "<C-b> opens the issue in the browser")

picked = nil
vim.api.nvim_feedkeys("s", "x", false)
check(picked and #picked.items == 2 and picked.items[1].current, "s offers the issue's states, the current one marked")
answers["issues.setState"] = { value = vim.NIL }
picked.on_select({ category = "closed", name = "Closed" })
local set_req = vim.iter(requests):find(function(r) return r.tag == "issues.setState" end)
check(set_req and set_req.payload.state == "Closed" and set_req.payload.key == "12", "choosing one moves the issue there")

-- Comment: a split, posted with <C-s>.
answers["issues.comment"] = { value = vim.NIL }
vim.api.nvim_set_current_buf(ibuf)
vim.api.nvim_feedkeys("c", "x", false)
local cbuf = vim.api.nvim_get_current_buf()
check(cbuf ~= ibuf and vim.bo[cbuf].filetype == "markdown", "c opens a markdown buffer to write in")
vim.api.nvim_buf_set_lines(cbuf, 0, -1, false, { "Fixed in #3" })
vim.cmd("stopinsert")
vim.api.nvim_feedkeys(vim.keycode("<C-s>"), "x", false)
local comment_req = vim.iter(requests):find(function(r) return r.tag == "issues.comment" end)
check(comment_req and comment_req.payload.body == "Fixed in #3", "<C-s> posts it")
check(not vim.api.nvim_buf_is_valid(cbuf), "and puts the buffer away")

-- L unlinks the issue from the thread.
vim.api.nvim_set_current_buf(ibuf)
vim.api.nvim_feedkeys("L", "x", false)
local cmd = dispatched[#dispatched]
check(cmd and cmd.type == "thread.issue.unlink" and cmd.threadId == "t1" and cmd.key == "12" and cmd.host == "github.com", "L unlinks a linked issue")
vim.cmd("tabclose")

-- Linking: the project's open issues, minus those already linked.
answers["issues.list"] = { value = {
  viewers = {}, trackers = {}, errors = {}, nextCursors = {},
  entries = {
    vim.tbl_extend("force", gh, { state = { category = "open", name = "Open" }, assignees = {}, labels = {}, projectTitle = "one" }),
    { tracker = "github", host = "github.com", scope = "o/r", key = "13", displayKey = "#13", title = "New one", url = "https://github.com/o/r/issues/13",
      state = { category = "open", name = "Open" }, assignees = { { login = "bob" } }, labels = {}, projectId = "p1", projectTitle = "one" },
  },
} }
picked = nil
issues.link("t1")
local list_req = requests[#requests]
check(list_req.tag == "issues.list" and list_req.payload.projectId == "p1" and list_req.payload.state == "open", "linking lists the project's open issues")
check(picked and #picked.items == 1 and picked.items[1].value.key == "13", "leaving out the ones already linked")
picked.on_select(picked.items[1].value)
cmd = dispatched[#dispatched]
check(cmd.type == "thread.issue.link" and cmd.key == "13" and cmd.displayKey == "#13" and cmd.title == "New one" and cmd.source == "manual" and cmd.projectId == "p1", "choosing one links it, as the desktop does")

picked = nil
issues.open_issue("t2")
check(requests[#requests].tag == "issues.list", "opening the issue of a thread with none offers to link one")

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all passed")
os.exit(0)
