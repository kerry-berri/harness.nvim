-- agents.nvim: agent harnesses in one Ghostty split to the right of Neovim.
--
-- The split runs a private tmux session with one window per harness, so all
-- of them keep running but only one is visible. The thin tab bar at the top
-- of the pane is tmux's status line: click a tab to switch.
--
-- Editor awareness: claudecode.nvim runs Claude Code's IDE server inside
-- Neovim. claude connects to it natively (selection, diagnostics, diffs);
-- opencode and codex reach the same tools through bin/agents-mcp-bridge.mjs
-- as an MCP server named "nvim". Files the agents edit reload automatically.

local M = {}

local defaults = {
  -- Harnesses, in tab order. Ones that are not installed are skipped.
  harnesses = { "opencode", "claude", "codex" },
  -- Extra arguments per harness, e.g. { opencode = { "--auto" } }.
  args = {},
  -- Fraction of the window the agent split takes.
  width = 0.33,
  -- Open the split and start the harnesses when Neovim starts. When false
  -- they start on first use (<C-.>, <leader>cc or :Agent).
  auto_open = false,
  -- Reload buffers that the agents change on disk.
  autoread = true,
  -- Set a key to false to skip that mapping.
  keys = {
    pick = "<C-.>",
    send = "<leader>cc",
  },
}

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h:h:h")
local bridge = root .. "/bin/agents-mcp-bridge.mjs"

local config = vim.deepcopy(defaults)
local tmux_bin = ""
local socket = "nvim-agents-" .. vim.fn.getpid()
local session = "agents"
local pane_id = nil -- Ghostty terminal id of the split

local tmux_conf = [[
set -g status on
set -g status-position top
set -g status-justify left
set -g status-left ""
set -g status-right ""
set -g status-style "bg=default,fg=colour244"
set -g window-status-format "  #W  "
set -g window-status-current-format "  #[bold,fg=default]● #W  "
set -g window-status-separator ""
set -g mouse on
set -g allow-rename off
set -g automatic-rename off
set -g base-index 1
set -s escape-time 0
set -g focus-events on
set -g history-limit 50000
set -g default-terminal "tmux-256color"
set -as terminal-features ",xterm-ghostty:RGB:extkeys:clipboard"
set -s extended-keys on
set -g allow-passthrough on
set -g set-clipboard on
]]

local function notify(msg, level)
  vim.notify("agents: " .. msg, level or vim.log.levels.INFO)
end

local function tmux(...)
  local out = vim.fn.system(vim.list_extend({ tmux_bin, "-L", socket }, { ... }))
  return vim.v.shell_error == 0, vim.trim(out)
end

local function applescript_string(s)
  return '"' .. s:gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function ghostty(lines)
  local out = vim.fn.system({ "osascript", "-e", table.concat(lines, "\n") })
  return vim.v.shell_error == 0, vim.trim(out)
end

local function installed()
  local names = {}
  for _, name in ipairs(config.harnesses) do
    if vim.fn.exepath(name) ~= "" then
      names[#names + 1] = name
    end
  end
  return names
end

-- Port of claudecode.nvim's IDE server, if it is running.
local function ide_port()
  local ok, cc = pcall(require, "claudecode")
  local port = ok and cc.state and cc.state.port
  return port and tostring(port) or nil
end

-- Command line and environment that point a harness at this Neovim.
local function launch(name)
  local cmd = vim.list_extend({ vim.fn.exepath(name) }, vim.deepcopy(config.args[name] or {}))
  local env = {}
  local port = ide_port()
  local node = vim.fn.exepath("node")
  if port then
    if name == "claude" then
      env.CLAUDE_CODE_SSE_PORT = port
      env.ENABLE_IDE_INTEGRATION = "true"
    elseif node ~= "" and name == "opencode" then
      -- The shared background service would ignore our config, so run a
      -- private server that layers this file on top of the global config.
      local conf = vim.fn.tempname() .. ".json"
      vim.fn.writefile({
        vim.json.encode({
          mcp = { servers = { nvim = {
            type = "local",
            command = { node, bridge },
            environment = { NVIM_IDE_PORT = port },
          } } },
        }),
      }, conf)
      env.OPENCODE_CONFIG = conf
      table.insert(cmd, "--standalone")
    elseif node ~= "" and name == "codex" then
      vim.list_extend(cmd, {
        "-c", ("mcp_servers.nvim.command=%q"):format(node),
        "-c", ("mcp_servers.nvim.args=[%q]"):format(bridge),
        "-c", ("mcp_servers.nvim.env={NVIM_IDE_PORT=%q}"):format(port),
      })
    end
  end
  local flags = {}
  for k, v in pairs(env) do
    vim.list_extend(flags, { "-e", k .. "=" .. v })
  end
  return table.concat(vim.tbl_map(vim.fn.shellescape, cmd), " "), flags
end

local function session_alive()
  return (tmux("has-session", "-t", session))
end

local function windows()
  local ok, out = tmux("list-windows", "-t", session, "-F", "#{window_name}")
  return ok and vim.split(out, "\n", { trimempty = true }) or {}
end

local function active_window()
  local ok, out = tmux("display-message", "-p", "-t", session, "#{window_name}")
  return ok and out or nil
end

-- Start the tmux session, adding any harness whose window is missing.
local function ensure_session()
  local names = installed()
  if #names == 0 then
    notify("none of " .. table.concat(config.harnesses, ", ") .. " is installed", vim.log.levels.ERROR)
    return false
  end
  local cwd = vim.fn.getcwd()
  if not session_alive() then
    local conf = vim.fn.tempname()
    vim.fn.writefile(vim.split(tmux_conf, "\n"), conf)
    local cmd, env = launch(names[1])
    local ok, err = tmux("-f", conf, "new-session", "-d", "-s", session, "-n", names[1], "-c", cwd,
      unpack(vim.list_extend(env, { cmd })))
    if not ok then
      notify("could not start tmux: " .. err, vim.log.levels.ERROR)
      return false
    end
  end
  local have = {}
  for _, w in ipairs(windows()) do
    have[w] = true
  end
  for _, name in ipairs(names) do
    if not have[name] then
      local cmd, env = launch(name)
      tmux("new-window", "-d", "-t", session, "-n", name, "-c", cwd, unpack(vim.list_extend(env, { cmd })))
    end
  end
  return true
end

local function pane_alive()
  if not pane_id then
    return false
  end
  return (ghostty({
    'tell application "Ghostty" to get id of first terminal whose id is ' .. applescript_string(pane_id),
  }))
end

local function focus_pane()
  ghostty({
    'tell application "Ghostty" to focus (first terminal whose id is ' .. applescript_string(pane_id) .. ")",
  })
end

local function ghostty_font_size()
  local out = vim.fn.system({ "/Applications/Ghostty.app/Contents/MacOS/ghostty", "+show-config", "--default" })
  return tonumber(out:match("\nfont%-size = ([%d.]+)")) or 13
end

-- Open the Ghostty split attached to the tmux session (or focus it).
local function open_pane(focus)
  if not ensure_session() then
    return false
  end
  if pane_alive() then
    if focus ~= false then
      focus_pane()
    end
    return true
  end
  if vim.env.TERM_PROGRAM ~= "ghostty" then
    notify("run Neovim inside Ghostty to open the agent split", vim.log.levels.ERROR)
    return false
  end

  local attach = table.concat(vim.tbl_map(vim.fn.shellescape, { tmux_bin, "-L", socket, "attach", "-t", session }), " ")
  local amount = (0.5 - config.width) * vim.o.columns * 0.6 * ghostty_font_size()
  local ok, id = ghostty({
    'tell application "Ghostty"',
    "  set cfg to new surface configuration",
    "  set command of cfg to " .. applescript_string(attach),
    "  set initial working directory of cfg to " .. applescript_string(vim.fn.getcwd()),
    "  set cur to focused terminal of selected tab of front window",
    "  set t to split cur direction right with configuration cfg",
    "  try",
    "    set amount to (" .. amount .. ") as integer",
    '    if amount > 0 then perform action ("resize_split:right," & amount) on cur',
    '    if amount < 0 then perform action ("resize_split:left," & (-amount)) on cur',
    "  end try",
    focus == false and "  focus cur" or "",
    "  return id of t",
    "end tell",
  })
  if not ok then
    notify("could not open Ghostty split: " .. id, vim.log.levels.ERROR)
    return false
  end
  pane_id = id
  return true
end

--- Open the split (if needed), switch to `name` (optional) and focus it.
function M.open(name)
  if not open_pane(false) then
    return
  end
  if name and name ~= "" then
    tmux("select-window", "-t", session .. ":=" .. name)
  end
  focus_pane()
end

--- Pick a harness with vim.ui.select.
function M.pick()
  if not ensure_session() then
    return
  end
  local active = active_window()
  vim.ui.select(windows(), {
    prompt = "Agent",
    format_item = function(name)
      return (name == active and "● " or "  ") .. name
    end,
  }, function(choice)
    if choice then
      M.open(choice)
    end
  end)
end

--- Send lines to the visible harness, then focus it. claude gets them as an
--- IDE at-mention; the others get a bracketed paste.
function M.send(first, last)
  if not open_pane(false) then
    return
  end
  if active_window() == "claude" and ide_port() and vim.fn.exists(":ClaudeCodeSend") == 2 then
    vim.cmd(("%d,%dClaudeCodeSend"):format(first, last))
    return focus_pane()
  end
  local path = vim.fn.expand("%:.")
  local text = table.concat({
    ("%s:L%d-%d"):format(path ~= "" and path or "[No Name]", first, last),
    "```" .. vim.bo.filetype,
    table.concat(vim.api.nvim_buf_get_lines(0, first - 1, last, false), "\n"),
    "```",
    "",
  }, "\n")
  local buf = vim.fn.tempname()
  vim.fn.writefile(vim.split(text, "\n"), buf)
  local ok, err = tmux("load-buffer", "-b", "nvim-send", buf)
  if ok then
    ok, err = tmux("paste-buffer", "-p", "-d", "-b", "nvim-send", "-t", session)
  end
  vim.fn.delete(buf)
  if not ok then
    return notify("could not paste: " .. err, vim.log.levels.ERROR)
  end
  focus_pane()
end

function M.setup(opts)
  config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  if opts and opts.harnesses then
    config.harnesses = opts.harnesses -- lists replace, not merge
  end

  tmux_bin = vim.fn.exepath("tmux")
  if tmux_bin == "" then
    return notify("tmux is not installed (brew install tmux)", vim.log.levels.ERROR)
  end
  if vim.fn.has("mac") ~= 1 then
    return notify("only macOS with Ghostty is supported", vim.log.levels.ERROR)
  end

  vim.api.nvim_create_user_command("Agent", function(cmd)
    M.open(cmd.args)
  end, {
    nargs = "?",
    complete = function()
      return config.harnesses
    end,
    desc = "Open the agent split, optionally switching to a harness",
  })
  vim.api.nvim_create_user_command("AgentSend", function(cmd)
    M.send(cmd.line1, cmd.line2)
  end, { range = true, desc = "Send the range to the visible harness" })

  if config.keys.pick then
    vim.keymap.set({ "n", "i" }, config.keys.pick, M.pick, { desc = "Pick agent harness" })
  end
  if config.keys.send then
    vim.keymap.set("x", config.keys.send, ":AgentSend<cr>", { silent = true, desc = "Send selection to agent" })
  end

  local group = vim.api.nvim_create_augroup("Agents", { clear = true })

  if config.autoread then
    vim.o.autoread = true
    vim.api.nvim_create_autocmd({ "FocusGained", "BufEnter", "CursorHold", "CursorHoldI" }, {
      group = group,
      callback = function()
        if vim.fn.getcmdwintype() == "" then
          vim.cmd("silent! checktime")
        end
      end,
    })
  end

  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      -- Killing the server ends the attach, which closes the Ghostty split.
      tmux("kill-server")
    end,
  })

  if config.auto_open and #vim.api.nvim_list_uis() > 0 and vim.env.TERM_PROGRAM == "ghostty" then
    open_pane(false)
  end
end

return M
