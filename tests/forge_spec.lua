-- Pull and merge requests: telling GitHub from GitLab and handing each to its plugin. octo.nvim and
-- gitlab.nvim are stubbed.
--   nvim --headless -u NONE -l tests/forge_spec.lua
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h")
vim.opt.rtp:prepend(root)
dofile(root .. "/plugin/t3code.lua")

local failures = 0
local function check(ok, msg) print((ok and "ok   " or "FAIL ") .. msg) if not ok then failures = failures + 1 end end

local forge = require("t3code.forge")
local store = require("t3code.store")

local gh = { host = "github.com", repository = "o/r", number = 12, url = "https://github.com/o/r/pull/12", source = "manual" }
local gl = { host = "gitlab.com", repository = "g/sub/p", number = 7, url = "https://gitlab.com/g/sub/p/-/merge_requests/7", source = "created", snapshot = { title = "Fix it", state = "open" } }
local self_hosted = { host = "code.example.com", repository = "g/p", number = 3, url = "https://code.example.com/g/p/-/merge_requests/3", source = "agent" }

check(forge.kind(gh) == "github", "github.com links are GitHub pull requests")
check(forge.kind(gl) == "gitlab", "gitlab.com links are GitLab merge requests")
check(forge.kind(self_hosted) == "gitlab", "a self-hosted GitLab is known by its /-/merge_requests/ URL")
check(forge.kind({ number = 4, url = "https://gitlab.example.org/a/b/-/merge_requests/4" }) == "gitlab", "a branch MR with only a URL is GitLab")
check(forge.ref(gh) == "#12" and forge.ref(gl) == "!7", "PRs read #n, MRs read !n")
check(forge.ref(gl, "g/sub/p") == "g/sub/p!7", "a reference can name its repository")
check(forge.icon("gitlab") ~= forge.icon("github"), "GitLab and GitHub have different icons")
check(forge.status_kind({ sourceControlProvider = { kind = "gitlab" } }) == "gitlab" and forge.status_kind(nil) == "github", "a checkout's host comes from its VCS status")

local links = forge.links({ pullRequests = { gh, gl, gh, { url = "x", number = 1, source = "stack-dismissed" } } })
check(#links == 2, "links drop duplicates and dismissed stack members")
local branch_mr = { number = 841, repository = "g/p", url = "https://gitlab.com/g/p/-/merge_requests/841" }
check(forge.links({ pullRequests = {}, branchPullRequest = branch_mr })[1] == branch_mr, "a branch's own request counts as a link")
check(#forge.links({ pullRequests = { branch_mr }, branchPullRequest = branch_mr }) == 1, "a branch request already linked is not listed twice")
check(#forge.links({ branchPullRequest = vim.NIL, linkedPullRequest = vim.NIL }) == 0, "null links are skipped")

-- Stub the plugins.
local octo_opened, gitlab_opened
package.loaded["octo.uri"] = { get_pull_request_uri = function(n, repo) octo_opened = { n, repo } return "octo://" .. repo .. "/pull/" .. n end }
package.loaded["gitlab"] = { open_merge_request = function(opts) gitlab_opened = vim.deepcopy(opts) end }
local opened_url
vim.ui.open = function(url) opened_url = url end

local dir = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h"))
store.projects.p1 = { id = "p1", title = "one", workspaceRoot = dir }
store.threads.t1 = { id = "t1", projectId = "p1", title = "a", pullRequests = { gl } }
store.threads.t2 = { id = "t2", projectId = "p1", title = "b", pullRequests = { gh } }
store.threads.t3 = { id = "t3", projectId = "p1", title = "c", pullRequests = { gl }, _env = "elsewhere" }

local tabs = #vim.api.nvim_list_tabpages()
forge.open_pr("t1")
check(gitlab_opened and gitlab_opened.iid == 7 and gitlab_opened.open_reviewer == false, "a GitLab MR is loaded into gitlab.nvim by IID")
check(#vim.api.nvim_list_tabpages() == tabs + 1, "the MR gets a tab of its own")
check(vim.uv.fs_realpath(vim.fn.getcwd(-1, 0)) == dir, "the MR's tab is rooted at the thread's checkout")

gitlab_opened = nil
vim.cmd("tabclose")
forge.open_pr("t1", { review = true })
check(gitlab_opened and gitlab_opened.open_reviewer == true, "review opens the MR in gitlab.nvim's reviewer")
vim.cmd("tabclose")

forge.open_pr("t2")
check(octo_opened and octo_opened[1] == 12 and octo_opened[2] == "o/r", "a GitHub PR still opens in octo.nvim")
check(vim.api.nvim_buf_get_name(0):find("octo://o/r/pull/12", 1, true) ~= nil, "octo's buffer is opened")
vim.cmd("tabclose")

gitlab_opened, opened_url = nil, nil
forge.open_pr("t3")
check(gitlab_opened == nil and opened_url == gl.url, "a remote thread's MR opens in the browser")

package.loaded["gitlab"] = {}
opened_url = nil
forge.open_pr("t1")
check(opened_url == gl.url, "a gitlab.nvim without open_merge_request falls back to the browser")

opened_url = nil
forge.open_link({ number = 5, url = "https://github.com/o/r/pull/5" }, store.threads.t2)
check(opened_url == "https://github.com/o/r/pull/5", "a PR without a repository opens in the browser")

check(require("t3code.github").links(store.threads.t1)[1] == gl, "t3code.github.links still works")

-- The sidebar's second line shows each host's icon and reference.
vim.cmd("T3Sidebar")
local text = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
check(text:find(forge.GITLAB_ICON .. " !7", 1, true) ~= nil, "the sidebar marks a GitLab MR with the GitLab icon and !n")
check(text:find("\u{f407} #12", 1, true) ~= nil, "the sidebar marks a GitHub PR with the pull request icon and #n")

if failures > 0 then
  print(failures .. " failure(s)")
  os.exit(1)
end
print("all passed")
os.exit(0)
