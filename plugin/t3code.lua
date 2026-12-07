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
  T3PR = {
    fn = function(args)
      local id = require("t3code.ui.thread").current_thread_id()
      if id then require("t3code.forge").open_pr(id, { review = args.bang }) end
    end,
    bang = true,
    desc = "Open the thread's pull request (octo.nvim) or merge request (gitlab.nvim; ! opens the reviewer)",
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
    fn = function(args) t3().new_thread(nil, { pick = args.bang }) end,
    bang = true,
    desc = "Start a thread in the current directory's project (!: pick the project)",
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
        return t3().send(id, args.args)
      end
      require("t3code.ui.thread").compose({ title = "Message", on_send = function(text, images) t3().with_attachments(images, function(a) t3().send(id, text, nil, a) end, (require("t3code.store").threads[id] or {})._env) end })
    end,
    nargs = "*",
    desc = "Send a message to the open thread",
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
  vim.api.nvim_create_user_command(name, spec.fn, { nargs = spec.nargs or 0, bang = spec.bang, desc = spec.desc })
end
