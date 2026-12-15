-- Images for a message: read from the clipboard (as Claude Code's CLI does) or from a file, uploaded
-- to the server the way the desktop app does, then sent as attachments with the message.
local M = {}

local MIME = { png = "image/png", jpg = "image/jpeg", jpeg = "image/jpeg", gif = "image/gif", webp = "image/webp" }
local MAX_BYTES = 10 * 1024 * 1024 -- the server's per-image limit

---@class t3code.Attachment
---@field path string  local file holding the bytes
---@field name string
---@field mimeType string
---@field sizeBytes integer
---@field temporary boolean|nil  `path` is ours to delete

local function read_size(path)
  local stat = vim.uv.fs_stat(path)
  return stat and stat.size or 0
end

--- Writes the clipboard's image to a temp file. Returns nil and a reason when there is none.
---@return string|nil path, string|nil err
local function clipboard_png()
  local path = vim.fn.tempname() .. ".png"
  local result
  if vim.fn.has("mac") == 1 then
    result = vim
      .system({
        "osascript",
        "-e", "set d to the clipboard as «class PNGf»",
        "-e", ('set f to open for access POSIX file "%s" with write permission'):format(path),
        "-e", "set eof f to 0",
        "-e", "write d to f",
        "-e", "close access f",
      })
      :wait()
  elseif vim.env.WAYLAND_DISPLAY and vim.fn.executable("wl-paste") == 1 then
    result = vim.system({ "sh", "-c", ("wl-paste --type image/png > %s"):format(vim.fn.shellescape(path)) }):wait()
  elseif vim.fn.executable("xclip") == 1 then
    result = vim.system({ "sh", "-c", ("xclip -selection clipboard -t image/png -o > %s"):format(vim.fn.shellescape(path)) }):wait()
  else
    return nil, "no way to read the clipboard (needs osascript, wl-paste, or xclip)"
  end
  if result.code ~= 0 or read_size(path) == 0 then
    vim.uv.fs_unlink(path)
    return nil, "no image on the clipboard"
  end
  return path
end

---@param path string
---@param name string|nil
---@param temporary boolean|nil
---@return t3code.Attachment|nil, string|nil
local function describe(path, name, temporary)
  name = name or vim.fn.fnamemodify(path, ":t")
  local mime = MIME[(name:match("%.(%w+)$") or ""):lower()]
  if not mime then
    return nil, "only png, jpeg, gif, and webp images can be attached"
  end
  local size = read_size(path)
  if size == 0 then
    return nil, "cannot read " .. path
  end
  if size > MAX_BYTES then
    return nil, ("%s is %.1f MiB; the limit is 10 MiB"):format(name, size / 1024 / 1024)
  end
  return { path = path, name = name, mimeType = mime, sizeBytes = size, temporary = temporary }
end

--- The clipboard's image as an attachment.
---@return t3code.Attachment|nil, string|nil
function M.from_clipboard()
  local path, err = clipboard_png()
  if not path then
    return nil, err
  end
  local attachment, why = describe(path, ("pasted-%s.png"):format(os.date("%H%M%S")), true)
  if not attachment then
    vim.uv.fs_unlink(path)
  end
  return attachment, why
end

---@param path string
---@return t3code.Attachment|nil, string|nil
function M.from_file(path)
  path = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  return describe(path)
end

--- The file the server stored for a sent attachment. The server is on this machine, so it is readable.
---@param attachment { id: string }
---@return string|nil
function M.stored_path(attachment)
  local dir = vim.fs.joinpath(require("t3code.discover").home(require("t3code").config), "userdata", "attachments")
  local found = vim.fn.glob(vim.fs.joinpath(dir, attachment.id) .. ".*", false, true)
  return found[1]
end

local EXT = { ["image/png"] = "png", ["image/jpeg"] = "jpg", ["image/gif"] = "gif", ["image/webp"] = "webp" }
local RETRY_S = 60 -- a failed fetch is tried again after this long, not on every render
local fetching = {} ---@type table<string, true>
local failed_at = {} ---@type table<string, integer>
local warned = {} ---@type table<string, true> environments already reported as failing

local function cache_dir()
  local dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "t3code", "attachments")
  vim.fn.mkdir(dir, "p", "0o700")
  return dir
end

--- Fetches a sent image from the environment that holds it, as the desktop app does: an
--- `assets.createUrl` link, then a GET with no token (the link's secret authorizes it). This is the
--- only way to reach a remote environment's files, a bridge's among them, whose images
--- live with its backing service rather than on disk.
---@param resource table an AssetResource: an `attachment`, or a `media-file` a reply's Markdown names
---@param env_id string
---@param file string where the copy goes
---@param key string
---@param on_ready fun()
local function fetch(resource, env_id, file, key, on_ready)
  local t3 = require("t3code")
  local function fail(why)
    fetching[key], failed_at[key] = nil, os.time()
    if not warned[env_id] then
      warned[env_id] = true
      vim.notify(("t3code: cannot show images from %s: %s"):format(require("t3code.envs").label(env_id), why), vim.log.levels.WARN)
    end
  end
  fetching[key] = true
  t3.request("assets.createUrl", { resource = resource }, function(err, link)
    if err or not (link and link.relativeUrl) then
      return fail(err and err.message or "no link returned")
    end
    local client, client_err = t3.client(env_id)
    if not client then
      return fail(client_err or "not connected")
    end
    local partial = file .. ".part"
    vim.system({
      "curl", "--silent", "--show-error", "--fail", "--max-time", "60",
      "--output", partial,
      ("%s://%s:%d%s"):format(client.opts.secure and "https" or "http", client.opts.host, client.opts.port, link.relativeUrl),
    }, { text = true }, vim.schedule_wrap(function(result)
      if result.code ~= 0 or read_size(partial) == 0 then
        vim.uv.fs_unlink(partial)
        return fail(vim.trim(result.stderr or "") ~= "" and vim.trim(result.stderr) or "empty download")
      end
      vim.uv.fs_rename(partial, file)
      fetching[key], failed_at[key], warned[env_id] = nil, nil, nil
      on_ready()
    end))
  end, env_id)
end

--- A file holding a sent image's bytes: the local server's own copy, else one fetched from the
--- environment into Neovim's cache. Returns nil while that fetch runs, and calls `on_ready` once
--- the file is there.
---@param attachment { id: string, name: string|nil, mimeType: string|nil }
---@param env_id string|nil  default: this machine
---@param on_ready fun()
---@return string|nil
function M.image_path(attachment, env_id, on_ready)
  local envs = require("t3code.envs")
  env_id = env_id or envs.LOCAL
  if env_id == envs.LOCAL then
    local stored = M.stored_path(attachment)
    if stored then
      return stored
    end
  end
  local key = env_id .. "-" .. attachment.id
  local ext = EXT[attachment.mimeType or ""] or ((attachment.name or ""):match("%.(%w+)$") or "png"):lower()
  local file = vim.fs.joinpath(cache_dir(), key:gsub("[^%w._-]", "_") .. "." .. ext)
  if read_size(file) > 0 then
    return file
  end
  if not fetching[key] and os.time() - (failed_at[key] or 0) >= RETRY_S then
    fetch({
      _tag = "attachment",
      attachmentId = attachment.id,
      fileName = attachment.name,
      mimeType = attachment.mimeType,
      disposition = "inline",
    }, env_id, file, key, on_ready)
  end
end

--- A file holding an image a reply's Markdown points at. On this machine a path that is already on
--- disk is drawn as it is; any other path (a remote environment's file, or one a bridge
--- made up for an agent's image) is fetched as the desktop app does, an `assets.createUrl` link for
--- a `media-file`, into Neovim's cache. Returns nil while that fetch runs, and calls `on_ready` once
--- the file is there.
---@param path string
---@param thread_id string
---@param env_id string|nil  default: this machine
---@param on_ready fun()
---@return string|nil
function M.media_path(path, thread_id, env_id, on_ready)
  local envs = require("t3code.envs")
  env_id = env_id or envs.LOCAL
  if env_id == envs.LOCAL and read_size(vim.fs.normalize(path)) > 0 then
    return path
  end
  local key = env_id .. "-" .. vim.fn.sha256(thread_id .. "\0" .. path):sub(1, 32)
  local ext = (path:match("%.(%w+)$") or "png"):lower()
  local file = vim.fs.joinpath(cache_dir(), key:gsub("[^%w._-]", "_") .. "." .. ext)
  if read_size(file) > 0 then
    return file
  end
  if not fetching[key] and os.time() - (failed_at[key] or 0) >= RETRY_S then
    fetch({ _tag = "media-file", threadId = thread_id, path = path }, env_id, file, key, on_ready)
  end
end

--- Whether images can be drawn in the buffer: snacks.image on a terminal that speaks kitty's protocol.
---@return boolean
function M.can_display()
  local ok, snacks = pcall(require, "snacks")
  return ok and snacks.image ~= nil and snacks.image.config.enabled ~= false and snacks.image.supports_terminal()
end

local scaling_installed = false

--- Draws images inside the thread buffer smaller than snacks' own limit (80x40 cells), which suits a
--- document but not a transcript. snacks reads that limit from its config when it creates each
--- image, with no per-buffer setting, so the config is lowered just for the buffers asked for.
---@param buf integer
---@param size { width: integer, height: integer }
function M.attach(buf, size)
  local snacks = require("snacks")
  local doc = snacks.image.doc
  if not scaling_installed and doc.find_visible then
    scaling_installed = true
    local find_visible = doc.find_visible
    doc.find_visible = function(b, cb)
      -- snacks schedules its redraws, so one can come for a thread buffer that opening another
      -- thread has since deleted: nothing to draw there.
      if not vim.api.nvim_buf_is_valid(b) then
        return
      end
      local sized = vim.b[b].t3code_image_size
      if not sized then
        return find_visible(b, cb)
      end
      return find_visible(b, function(...)
        local config = snacks.image.config.doc
        local width, height = config.max_width, config.max_height
        config.max_width, config.max_height = sized.width, sized.height
        local ok, err = pcall(cb, ...)
        config.max_width, config.max_height = width, height
        if not ok then
          error(err, 0)
        end
      end)
    end
  end
  vim.b[buf].t3code_image_size = size
  doc.attach(buf)
end

---@param list t3code.Attachment[]
function M.discard(list)
  for _, attachment in ipairs(list) do
    if attachment.temporary then
      vim.uv.fs_unlink(attachment.path)
    end
  end
end

--- Uploads each attachment and calls back with the descriptors a message carries.
---@param list t3code.Attachment[]
---@param cb fun(err: string|nil, attachments: table[]|nil)
---@param env_id string|nil
function M.upload(list, cb, env_id)
  local t3 = require("t3code")
  local client, err = t3.client(env_id)
  if not client then
    return cb(err or "no T3 Code server")
  end
  local done = {}
  local function step(i)
    local attachment = list[i]
    if not attachment then
      M.discard(list)
      return cb(nil, done)
    end
    t3.request("attachments.createUploadUrl", {
      type = "image",
      name = attachment.name,
      mimeType = attachment.mimeType,
      sizeBytes = attachment.sizeBytes,
    }, function(rpc_err, upload)
      if rpc_err then
        return cb(("cannot upload %s: %s"):format(attachment.name, rpc_err.message))
      end
      vim.system({
        "curl", "--silent", "--show-error", "--fail",
        "--request", "POST",
        "--header", "Content-Type: " .. attachment.mimeType,
        "--data-binary", "@" .. attachment.path,
        ("%s://%s:%d%s"):format(client.opts.secure and "https" or "http", client.opts.host, client.opts.port, upload.relativeUrl),
      }, { text = true }, vim.schedule_wrap(function(result)
        if result.code ~= 0 then
          return cb(("cannot upload %s: %s"):format(attachment.name, vim.trim(result.stderr or "")))
        end
        done[#done + 1] = {
          type = "image",
          id = upload.attachmentId,
          name = attachment.name,
          mimeType = attachment.mimeType,
          sizeBytes = attachment.sizeBytes,
        }
        step(i + 1)
      end))
    end, env_id)
  end
  step(1)
end

return M
