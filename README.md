# t3code.nvim

A Neovim frontend for T3 Code. It speaks the server's WebSocket RPC, so it sees the same
projects, threads, and runs as the desktop app.

The server on this machine is found on its own, over loopback; a build that refuses remote clients
still accepts it. Other machines are added as [remote environments](#remote-environments), and
their threads appear beside the local ones.

> **Built for a fork.** This plugin is tailored to [trcoffman/t3code](https://github.com/trcoffman/t3code),
> a fork of T3 Code that adds Jujutsu (jj) support: threads that follow a jj revset, and worktrees that
> become jj workspaces. The [Jujutsu](#jujutsu) features depend on it. It has not been tested against an
> unmodified T3 Code server.

## Requirements

- Neovim 0.10 or newer
- A running T3 Code server (the desktop app, or `t3`), from the fork above for the jj features
- `t3` on your `PATH`, or a `token` or `token_cmd` in `setup`, to sign in

Optional:

| Plugin | Used for |
| ------ | -------- |
| [diffview.nvim](https://github.com/sindrets/diffview.nvim) | `:T3Diff`, a thread's changes by checkpoint |
| [snacks.nvim](https://github.com/folke/snacks.nvim) or [fzf-lua](https://github.com/ibhagwan/fzf-lua) | Thread, project, and search pickers. Falls back to `vim.ui.select` |
| [octo.nvim](https://github.com/pwntester/octo.nvim) | `:T3PR`, a thread's GitHub pull request |
| [gitlab.nvim](https://github.com/harrisoncramer/gitlab.nvim) | `:T3PR`, a thread's GitLab merge request. Needs a build with `open_merge_request` (see below) |

## Install

lazy.nvim, from a checkout of this repository:

```lua
{
  dir = "~/github/t3code.nvim",
  name = "t3code.nvim",
  dependencies = { "sindrets/diffview.nvim" },
  cmd = { "T3Sidebar", "T3Threads", "T3Search", "T3New" },
  opts = {},
}
```

Run `:checkhealth t3code` to see what it found.

## Setup

All options are optional.

```lua
require("t3code").setup({
  origin = nil,               -- http://127.0.0.1:<port>; default: read from the server's runtime state
  home = nil,                 -- T3 Code data directory; default $T3CODE_HOME or ~/.t3
  token = nil,                -- bearer token; default: cached, else minted by token_cmd
  token_cmd = nil,            -- command that prints a token; default: t3 auth session issue --token-only
  picker = "auto",            -- "auto" | "snacks" | "fzf-lua" | "select"
  environments = nil,         -- remote servers, see "Remote environments"
  model = nil,                -- { instanceId = "claudeAgent", model = "claude-opus-5-5",
                              --   options = { { id = "effort", value = "high" } } } for new threads;
                              -- default: the project's, else what its latest thread used
  image_size = { width = 40, height = 12 }, -- how large sent images are drawn, in cells
  context = true,             -- the thread panel at the right edge (docked when the text fits beside it, floats on gc below)
  max_width = 100,            -- the thread's text column, at most; false lets it fill its window
  padding = 8,                -- columns beside the text, at most, before a wide screen's spare width is shared out
  runtime_mode = "approval-required", -- "approval-required" | "auto-accept-edits" | "auto" | "full-access"
})
```

`T3CODE_ORIGIN`, `T3CODE_HOME`, and `T3CODE_TOKEN` work as environment variables too. A token the
plugin mints is cached under `stdpath("state")/t3code`, readable only by you.

New threads default to `approval-required`, not the server's own default, so an agent started
from your editor asks before it acts.

### Wide screens

A thread's text keeps to `max_width` columns, as the desktop app's does, however wide the screen.
The spare width goes first to padding of up to `padding` columns on each side of the text. Then
the sidebar widens to show its titles in full, using only the space left of the text. Blank
windows at the screen's edges take the rest, so the sidebar and the thread panel stay next to the
text and it stays centered. Moving between windows never stops on one of the blank ones. Drag
the sidebar to a width and it keeps that width instead of growing.

With lualine, the blank windows show a statusline of their own unless their filetype is turned off:

```lua
require("lualine").setup({ options = { disabled_filetypes = { statusline = { "t3code-spacer" } } } })
```

## Remote environments

Add another machine's T3 Code server with a pairing link, the way the desktop app's **Add
environment** does. On that machine, run `t3 pair` (add `--tailscale` for an HTTPS address on your
tailnet), then here:

```vim
:T3EnvAdd https://machine.tailnet.ts.net/pair#token=…
```

The plugin redeems the one-time code, keeps the bearer token it gets back under
`stdpath("state")/t3code` (readable only by you), and connects. `:T3Envs` lists the environments and
reconnects or forgets one; forgetting does not revoke the session, which you do on the server under
**Settings → Sharing & access**. A session eventually expires; pair again with a new link.

To keep the token in a secrets manager instead, declare the environment in `setup`:

```lua
environments = {
  { name = "vps", origin = "https://vps.example.com", token_cmd = { "op", "read", "op://Private/t3-vps/token" } },
},
```

Threads and projects from every environment share the sidebar, pickers, and search; a remote one is
tagged with the environment's name. Starting a thread in a remote project, messaging, approvals,
questions, the thread panel's status, and image attachments all run on that machine, and the model
list is that machine's own.

`https://` is carried by `openssl s_client`, which checks the certificate against the host name, so
`openssl` must be on your `PATH`; Neovim has no TLS of its own. `http://` is accepted for a trusted
LAN or tailnet address. A remote thread's files are not on this machine, so what needs them is
unavailable for it: opening files and `gf`, diffview, and running project actions. `:T3Diff`
shows a run's patch, or the thread's jj revset, from the server instead.

## Pull and merge requests

A thread's links to GitHub pull requests show as ` #12` in the sidebar and `󰊤  PR #12` in the
thread panel; GitLab merge requests (a host with `gitlab` in its name, or a `/-/merge_requests/`
URL) as `󰮠 !12` and `󰮠  MR !12`. `gp`, `:T3PR`, and the panel's rows open them: a pull request in
octo.nvim, a merge request in gitlab.nvim.

gitlab.nvim reviews the merge request against the thread's checkout without checking out its
branch, so the checkout must be on this machine; a jj checkout's detached HEAD is fine. That needs
`require("gitlab").open_merge_request({ iid = … })`, which the
[trcoffman/gitlab.nvim](https://github.com/trcoffman/gitlab.nvim) fork adds; without it, or for a
remote thread, the merge request opens in the browser. gitlab.nvim holds one merge request at a
time, and once it is loaded its own commands (summary, discussions, approve, pipeline, merge) act on
it. `:T3PR!` or the palette's "Merge request: review" opens it straight in gitlab.nvim's reviewer.

## Issues

The issues linked to a thread (GitHub and GitLab issues, Linear and Jira tickets, whatever the
server's trackers read) show in the thread panel under its pull requests, by key and title.
`gi`, `:T3Issue`, or a panel row opens one in a tab of its own, read live through the server, so
any tracker looks the same: its state, people, labels, the pull requests that close it, its body,
and its comments with what happened between them. There:

| Key | Does |
| --- | ---- |
| `c` | Write a comment in a split below; `<C-s>` or `:w` posts it, `:q` drops it |
| `s` | Move the issue to another of its tracker's states |
| `L` | Link the issue to the thread, or unlink it |
| `o` | Load older comments |
| `r` / `<C-b>` / `q` | Refresh / open in the browser / close |

The winbar lists only what the tracker and your account allow. A thread with no issue offers to
link one: `gi`, `:T3Issue!`, the panel's `Link an issue`, or the palette pick from the project's open
issues. Linking needs a server with issue tracking; an older one says so when asked.

## Commands

| Command | Does |
| ------- | ---- |
| `:T3Commands` | Command palette: every action below in one picker; thread actions appear when a thread is open |
| `:T3Sidebar` | Open the T3 Code tab (sidebar plus one content window); again from inside it closes it |
| `:T3Threads` / `:T3Archived` | Pick a thread. Settled and archived threads are hidden; `alt-s` and `alt-a` show them (`s` and `a` badges in the snacks title). `:T3Archived` lists only archived threads. The archive is read from each environment when asked for (the live stream doesn't carry it); one that doesn't answer in 5s is skipped for the session |
| `:T3Search [text]` | Search every thread's messages, live, on the server |
| `:T3New` | Start a thread: pick the project (the current directory's is listed first), then where it runs (see [New threads](#new-threads)), then write the prompt |
| `:T3Send[!] [text]` | Message the open thread; no text opens a compose buffer. While the agent works the message steers its turn; `!` queues it for after the turn instead |
| `:T3Rename [title]` | Rename the open thread; no title asks for one, starting from the current one |
| `:T3Group[!] [name]` | Put the open thread in the [group](#thread-groups) named, making it if there is none; no name picks one. `!` takes the thread out of its group |
| `:T3Interrupt` | Interrupt the open thread's run |
| `:T3Diff` | Pick which of the thread's changes to review in diffview |
| `:T3Revset [revset]` | Pick the thread's jj revset, or set the one given |
| `:T3PR[!]` | Open the thread's pull request in octo.nvim, or its merge request in gitlab.nvim (`!`: in gitlab.nvim's reviewer), in a new tab rooted at the thread's checkout |
| `:T3Issue[!]` | Open the thread's linked issue, asking which when it has several, or link one when it has none (`!`: link another) |
| `:T3EnvAdd <link> [name]` | Add a remote environment from a pairing link |
| `:T3Envs` | List the environments; reconnect or forget one |
| `:T3Restart` | Drop the connection; the next command reconnects |

Thread buffer: `i` or `<CR>` write a message (`<C-s>` sends; while the agent works it steers the
current turn, and `<M-s>` queues the message for after it instead), `<C-c>` interrupt, `a` / `A` / `d`
accept, accept for the session, or decline a pending request, `gp` pull or merge request, `gi` issue, `gr` jj revset, `gu` up to the parent thread (a subagent's, or the one a fork came from),
`r` refresh, `q` back to the sidebar.

Like the desktop composer, the winbar and the box under the transcript show the model, its
effort (for models that have levels), the access level (Supervised, Auto-accept edits, Auto, Full
access), and Plan mode. `m` picks the model and then its effort, `E` the effort alone, `M` the access
level, `P` toggles Plan; these change the thread itself. Leaving the effort picker keeps the model you
picked, at the effort you had if the model takes it and its default if not. In the compose window the
same choices are `gm`, `gE`, `gM`, `gP`, and for a new thread they apply to the thread it starts. The
model list and effort levels come from the server, so they match the providers you have set up.

Images: in the compose window `<C-v>` attaches the image on your clipboard (it types `[Image #1]`
where the cursor is, as Claude Code does) and `ga` attaches an image file. Terminals do not pass
pasted images through, so this reads the clipboard itself: `osascript` on macOS, `wl-paste` or
`xclip` on Linux. PNG, JPEG, GIF, and WebP up to 10 MiB each; they are uploaded when you send.

Sent images are drawn under your message when snacks.image is set up and the terminal speaks kitty's
graphics protocol (kitty, Ghostty, WezTerm). They are scaled to `image_size` (default 40 columns by
12 rows) so a transcript stays readable; `gx` on the image opens it at full size.

Files opened from T3 Code (`gf` on a path in a thread, a file in the thread panel, `Edit
checkout`, Actions) open in a new tab whose directory is that file's repository, so pickers, LSP,
and `:terminal` work in the repository the thread belongs to, not the one nvim started in. Diffview
tabs get the same.

Once a turn finishes, the work before its answer folds to one line, as the desktop's does: how
long it took and what it did, as `▸ Worked for 24s · Ran 3 commands and changed 2 files`. After a
steer, the work that follows folds under its own `▸ Continued for …`. `za` (or a click) opens it to
one row per step, each folded in turn: a thought to its gist (`▸ Thought · …`), a command to its
command (`▸ $ cmd (N lines)`), a tool to its name (T3 Code's own by the desktop's names, such as
`Listed projects`) over what it was given and gave back, and what the agent said on the way to its
first sentence. `zO` opens every level at once.

A turn under way keeps what the agent says in view, as the desktop does, and folds only the steps
between: the ones since it last said something as `▸ Working · <its latest thought> · Ran 2 commands`,
the ones before as `▸ Ran 5 commands`. Its latest step stays in view, so you can watch it work.
Once the turn ends, it folds as above.

Plans: the plan an agent proposes in Plan mode shows in full in the transcript, under `Proposed
plan`. `i` replies to it; to have it carried out, leave Plan mode with `P` first. The task list an
agent keeps while it works is folded to how far along it is and the step it is on, as
`▸ Tasks 2/5 · Write the tests`; `za` or a click opens every step.

Thread panel: the right edge shows where the thread runs, as the desktop app does: the machine,
`Edit checkout`, the project's actions, the branch, the pull request (or `Push & create PR`), its
issues (or `Link an issue`), and the changed files with their line counts. `<Tab>` in a thread moves into it, `<CR>` acts on a row,
`<C-b>` on a pull or merge request, or an issue, opens it in the browser (as octo.nvim's does), `gc` hides or
shows it. Once the screen is too narrow for the thread's text at `max_width` beside it (182 columns
with the default widths; 120 with `max_width = false`), the panel steps aside for the thread; `gc`
or `<Tab>` then floats it over the thread's right edge, and leaving it, `q` or `<Esc>` puts it
away. `Push & create PR` asks before it commits and pushes.

Lineage: subagents are not listed in the sidebar or pickers. The thread panel lists the open
thread's subagents and forks (and its parent, marked `↑`) under `Lineage`, with how many are
running and how long ago each last changed; `<CR>` opens one.

Diffs: `D` opens a picker of the same views as the desktop Changes menu: the branch against its
base (`Changes vs main`), the uncommitted work (`Working copy` in a jj checkout), the thread's
revset, the latest turn, everything the thread changed, any single turn (with its files in the
preview), and any commit on the branch. Each opens in diffview. `Compare against another ref…`
changes the base. `gD` skips the picker and opens everything the thread changed, against the
working tree so the files stay editable; `gH` opens diffview's file history for the checkout.

Revsets (jj): `gr` or `:T3Revset` picks the thread's revset: `@`, `trunk()..@`, your unmerged
changes, a stack from any commit on the branch through `@`, or text you type, each previewed with the
files it changes. "Ask the agent to choose…" does what the desktop's "Ask the agent" does: it queues a
message asking the thread's agent to pick its own stack and set it. The thread's server reads every revset, so this works the same for a thread on
another machine. `:T3Revset <revset>` sets one directly; the picker also clears it.

The plugin owns that tab: threads open in its content window, one at a time, and `q` in a thread
returns to the sidebar. Opening a thread from a picker switches to the tab.

The sidebar lists threads in the desktop app's sections: Pinned, Threads, Working (a run is under
way and nothing waits on you; the thread you last sent to comes first), Snoozed, and Settled. `<CR>` or `l` on a section header opens it, `h` closes it (or, on a thread, jumps to its header); Snoozed and
Settled start folded. A section lists 15 threads; `<CR>` on "… N more" shows the rest, and "▴ show fewer" (or folding the section) goes back to 15. Each thread takes two lines: the full title, then (when it needs an approval or answer) "needs you", its pull requests (`#123 #124`, coloured by open, merged, closed or draft, with `+N` past two), its project if you have more than one, and its age. `j` and `k` move between threads.

The thread open beside the sidebar is marked: both its lines get a background (`T3SidebarCurrent`), a bar
at the left edge (`T3SidebarCurrentBar`), and a bold title (`T3SidebarCurrentTitle`). When it is in a folded group,
the group's heading carries the bar; in a folded section, the section's header ends in `▌open`. The colours come from
your colorscheme (`Visual`'s background, `Special`'s foreground), and a `:highlight` of your own for these groups wins.

Sidebar: `<CR>` open or fold, `n` new thread (the project of the thread under the cursor is listed first), `/` search, `fp` filter by project, `fe` filter by environment,
`F` clear the filters, `R` redraw, `q` close the tab. On a thread, here or opened: `gR` rename, `gk` pin, `gz` snooze, `gs` settle (these
three undo themselves), `gG` [group](#thread-groups).

Filters: `fp` and `fe` open a checklist of projects or environments, each with its thread count. Every tick applies at
once, so the sidebar behind the picker follows; "Done" closes it, "Show all" clears that filter. Nothing ticked lists
everything. The project list offers only projects in the environments you've ticked. While a filter is on, the header
reads "Showing one, two · @vps" (`<CR>` on it reopens the project checklist), section counts cover only what's shown,
and a project or environment tag that every row would share is dropped. Filtered to one project, `n` lists that project
first from any row. Filters last until Neovim exits.

## Thread groups

T3 Code's thread groups (a beta) keep threads with a shared goal together, whichever project or machine they are in. Turn
them on for each machine in the desktop app under **Settings → Labs → Thread groups**; while a machine has them off, its
threads list as usual here too.

A group is a heading in the sidebar with its threads set in under it. Groups list first under Threads, the newest on top,
each with its first thread first, and hold that place while their threads run: a grouped thread never moves to Working. One pinned
thread brings the group into Pinned. Snoozed and settled threads go to their own sections, under a heading there.
`<CR>`, `h` and `l` fold a heading as they do a section; folded, it says when a thread in it needs you, failed, or is working.
Groups in Snoozed and Settled start folded.

`gG` on a thread, here or opened, puts it in a group you pick or name, or takes it out of the one it is in. On a heading, `gG` lists what
you can do with the group, and the thread keys act on the threads under it: `gR` renames the group, `gk` pins, `gz` snoozes and
`gs` settles them (or undoes it, under a heading in that section), and `n` starts a thread in the group, in one of its projects. Ungrouping asks
first. A group whose threads have all settled is not offered; reopen one of them to add to it again.

The order you drag threads or groups into on the desktop is not followed here.

## Mouse

With Neovim's `'mouse'` option on for Normal mode (the default), the tab works with a mouse:

- **Sidebar.** Clicking a thread (either of its lines) opens it; clicking a section or group header folds or
  unfolds it, and "… N more", "▴ show fewer" and the "Showing …" filter line do what `<CR>` does. A
  double click acts once. Right-click a thread to open it, start a thread in its project, rename, pin,
  snooze, settle or group it, or open its pull request; a group's heading for the group's actions;
  anywhere else for new thread, search, and filters.
- **Thread.** Clicking a folded turn, step, command or task list opens it and clicking its first line folds it again. Clicking
  a changed file (`✎`) opens it, a checkpoint opens the diff picker, and in an approval or question
  each `` `a` accept ``-style key, and each numbered option, is a button. Double click still selects
  a word, for copying.
- **The box under the transcript.** Clicking it opens the composer; while a request waits on you, its
  `a`, `A`, and `d` are buttons instead. The model, effort, and access chips open their pickers, and
  Plan toggles.
- **Winbars.** Every key named on the right of a thread's or the composer's winbar (`i write`,
  `D changes`, `<C-s> send`, `<M-s> queue`, `q cancel`, …) is a button, and so are the model, effort,
  access, and Plan chips. Right-click a thread for the same actions as a menu.
- **Thread panel.** Clicking a row does what `<CR>` on it does.

## New threads

`:T3New`, the palette's "New thread…" and the sidebar's `n` all go through the same four steps:

1. **Project.** The project you're in (the current directory's, or in the sidebar the one under the
   cursor) is listed first, so `<CR>` takes it.
2. **Where it runs.** This checkout, a new jj workspace or git worktree, or one that already exists.
   The project's own default (the desktop app's "new threads run in" setting) is listed first.
3. **What it starts on.** For a new one, its base: the default branch first, then the other bookmarks
   or branches, or a commit or revision you type. For one that exists, what it has checked out now is
   first, so `<CR>` starts the thread there as it is; or pick a bookmark or branch to move it onto
   first, as the desktop's branch picker does (in jj a new change on top of it, in git a switch to the
   branch). Moving happens when you pick, and not while a thread is running in that checkout.
4. **The prompt.** The composer opens; sending it starts the thread.

A project that isn't a repository skips steps 2 and 3.

## Questions and the tab's directory

When the agent asks a question, the thread shows it with its options and the sidebar marks the
thread "needs you". `a` answers: one picker per question (multiple-choice ones reopen with ticks
until Done, and "Other…" takes free text), then the answers are sent together. `d` dismisses the
question. The palette has the same two actions. Approvals keep `a` accept, `A` for the session,
`d` decline.

The T3 Code tab's directory follows the open thread (its worktree, else its project root), so a
terminal opened from that tab, such as a kitty tab with the same cwd, starts in that project.

## Completion in the composer

The composer is served by a small language server that runs inside Neovim, so blink.cmp, nvim-cmp,
or `vim.lsp.completion` all offer it:

- `/` the provider's slash commands (at the start of the prompt), `/model`, and skills
- `$` the provider's skills
- `@` files and directories of the thread's checkout, inserted as a markdown link like the desktop

With blink.cmp the plugin turns off blink's `path` source in composer buffers, which would
otherwise answer `/` with the filesystem root.

## Keymaps

The plugin sets no global keys. Every palette action can be run by id, so a lazy.nvim spec can bind
them under one prefix (`<leader>a` here):

```lua
local function run(id)
  return function() require('t3code.commands').run(id) end
end
keys = {
  { '<leader>aa', run 'palette', desc = 'T3: command palette' },
  { '<leader>am', run 'model', desc = 'T3: model' },
  { '<leader>as', function() require('t3code.commands').send_context(false) end, desc = 'T3: send this line' },
  { '<leader>as', function() require('t3code.commands').send_context(true) end, mode = 'x', desc = 'T3: send selection' },
}
```

Ids: `palette threads search archived new sidebar filter-projects filter-envs filter-clear write stop group model effort access plan diff diff-all history
revset pr panel restart`. Thread actions need an open thread. `send_context` opens the composer with the
selection (or current line) quoted with its file and line range.

## Jujutsu

This needs the jj support in the [fork](https://github.com/trcoffman/t3code) of T3 Code. A thread can follow a jj revset instead of a git branch. `:T3Revset` sets it and the server
resolves it for `:T3Diff`; the plugin runs no `jj` itself. In a colocated jj repository, jj commit ids are git ids, so
the diff reads the same checkpoints the desktop app does. New threads that ask for a worktree
become jj workspaces on the server.

## Tests

From this directory:

```sh
nvim --headless -u NONE -l tests/protocol_spec.lua   # no server needed
nvim --headless -u NONE -l tests/layout_spec.lua     # the tab and its windows, client stubbed
nvim --headless -u NONE -l tests/wide_spec.lua       # the layout on screens of different widths
nvim --headless -u NONE -l tests/mouse_spec.lua      # real mouse events against a headless server
```

The `tests/live_*.lua` files need a dev server and a token; each file's header lists its
environment variables. Never point them at your real `~/.t3`; use a worktree's `vp run dev:server`.
