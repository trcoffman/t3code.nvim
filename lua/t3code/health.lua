local M = {}

function M.check()
  local health = vim.health
  health.start("t3code")
  local t3 = require("t3code")
  local discover = require("t3code.discover")

  if vim.fn.has("nvim-0.10") == 1 then
    health.ok("Neovim " .. tostring(vim.version()))
  else
    health.error("Neovim 0.10 or newer is required (vim.uv, vim.base64, vim.system)")
  end

  local server, err = discover.server(t3.config)
  if server then
    health.ok(("T3 Code server at %s:%d"):format(server.host, server.port))
  else
    health.error(err or "no server")
  end

  for _, dep in ipairs({
    { "diffview", "diffview.nvim", "required for :T3Diff" },
    { "snacks", "snacks.nvim", "picker (optional)" },
    { "octo", "octo.nvim", "GitHub pull requests (optional)" },
    { "gitlab", "gitlab.nvim", "GitLab merge requests (optional)" },
    { "fzf-lua", "fzf-lua", "picker (optional)" },
  }) do
    if pcall(require, dep[1]) then
      health.ok(dep[2])
    elseif dep[3]:find("required", 1, true) then
      health.warn(dep[2] .. " not found: " .. dep[3])
    else
      health.info(dep[2] .. " not found: " .. dep[3])
    end
  end

  if server then
    discover.token(t3.config, function(token, token_err)
      if token then
        health.ok("bearer token available")
      else
        health.error("no bearer token: " .. (token_err or ""))
      end
    end, false)
  end

  local remote = vim.tbl_filter(function(env)
    return not env.is_local
  end, require("t3code.envs").list())
  if #remote > 0 then
    health.start("t3code environments")
    for _, tool in ipairs({ { "curl", "pairing and image uploads" }, { "openssl", "https:// environments" } }) do
      if vim.fn.executable(tool[1]) == 1 then
        health.ok(tool[1] .. " (" .. tool[2] .. ")")
      else
        health.warn(tool[1] .. " not found: needed for " .. tool[2])
      end
    end
    for _, env in ipairs(remote) do
      require("t3code.envs").token(env, function(token, token_err)
        if token then
          health.ok(("%s: %s, token available"):format(env.label, env.origin))
        else
          health.error(("%s: %s"):format(env.label, token_err))
        end
      end)
    end
  end
end

return M
