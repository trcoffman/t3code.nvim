if vim.g.loaded_t3code or vim.fn.has("nvim-0.10") == 0 then
  return
end
vim.g.loaded_t3code = true

local function t3()
  return require("t3code")
end

local commands = {
  T3Sidebar = { fn = function() t3().sidebar() end, desc = "Toggle the T3 Code sidebar" },
  T3Revset = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if not id then
        return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
      end
      require("t3code.jj").choose_revset(id, args.args)
    end,
    nargs = "*",
    desc = "Pick the open thread's jj revset, or set the one given",
  },
  T3Rename = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if not id then
        return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
      end
      require("t3code.organize").rename(id, args.args ~= "" and args.args or nil)
    end,
    nargs = "*",
    desc = "Rename the open thread: to the title given, or asking for one",
  },
  T3Group = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if not id then
        return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
      end
      local groups = require("t3code.groups")
      if args.bang then
        groups.leave(id)
      elseif vim.trim(args.args) ~= "" then
        groups.join(id, args.args)
      else
        groups.choose(id)
      end
    end,
    nargs = "*",
    bang = true,
    complete = function(lead, line, pos)
      -- `lead` is only the last word typed: match the whole name, and complete from that word on.
      local typed = line:sub(1, pos):match("T3Group!?%s+(.*)$") or lead
      local out = {}
      for _, group in ipairs(require("t3code.groups").listed()) do
        if vim.startswith(group.name:lower(), typed:lower()) then
          out[#out + 1] = group.name:sub(#typed - #lead + 1)
        end
      end
      return out
    end,
    desc = "Put the open thread in the group named, or pick one (!: take it out of its group)",
  },
  T3PR = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if id then require("t3code.forge").open_pr(id, { review = args.bang }) end
    end,
    bang = true,
    desc = "Open the thread's pull request (octo.nvim) or merge request (gitlab.nvim; ! opens the reviewer)",
  },
  T3Issue = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if not id then
        return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
      end
      local issues = require("t3code.issues")
      if args.bang then issues.link(id) else issues.open_issue(id) end
    end,
    bang = true,
    desc = "Open the thread's linked issue, or link one (!: link another)",
  },
  T3Commands = { fn = function() require("t3code.commands").open() end, desc = "Command palette for T3 Code" },
  T3Threads = { fn = function() t3().threads() end, desc = "Pick a T3 Code thread" },
  T3Archived = { fn = function() require("t3code.pickers").threads({ archived = true }) end, desc = "Pick an archived thread" },
  T3Search = {
    fn = function(args) t3().search(args.args ~= "" and args.args or nil) end,
    nargs = "*",
    desc = "Search every thread's messages",
  },
  T3New = {
    fn = function() t3().new_thread() end,
    desc = "Start a thread: pick the project, then where it runs",
  },
  T3Diff = { fn = function() t3().diff() end, desc = "Diff the open thread's changes in diffview" },
  T3Interrupt = {
    fn = function()
      local id = require("t3code.ui.thread").current_thread_id()
      if id then t3().interrupt(id) end
    end,
    desc = "Interrupt the open thread's run",
  },
  T3Send = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if not id then
        return vim.notify("t3code: open a thread first", vim.log.levels.INFO)
      end
      if args.args ~= "" then
        return t3().send(id, args.args, nil, nil, args.bang and "queue" or "steer")
      end
      require("t3code.ui.thread").compose(require("t3code.ui.thread").message_opts(id))
    end,
    nargs = "*",
    bang = true,
    desc = "Send a message to the open thread (!: queue it after the current turn)",
  },
  T3EnvAdd = {
    fn = function(args)
      local link, label = args.args:match("^(%S+)%s*(.*)$")
      require("t3code.env_ui").add(link, label)
    end,
    nargs = "*",
    desc = "Add a remote T3 Code environment from a pairing link",
  },
  T3Envs = { fn = function() require("t3code.env_ui").manage() end, desc = "List, reconnect or forget T3 Code environments" },
  T3Restart = { fn = function() t3().stop() end, desc = "Drop the connection; the next command reconnects" },
}

for name, spec in pairs(commands) do
  vim.api.nvim_create_user_command(name, spec.fn, { nargs = spec.nargs or 0, bang = spec.bang, complete = spec.complete, desc = spec.desc })
end
