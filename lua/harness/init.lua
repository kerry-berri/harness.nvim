-- harness.nvim: agent harnesses in one Ghostty split to the right of Neovim.
--
-- The split runs a private tmux session with one window per harness, so all
-- of them keep running but only one is visible. The thin tab bar at the top
-- of the pane is tmux's status line: click a tab to switch, click × to close,
-- click + to add an agent from a dropdown. The split stays open with 0 tabs
-- when the last agent closes, and closes when Neovim quits.
--
-- Editor awareness: claudecode.nvim runs Claude Code's IDE server inside
-- Neovim. claude connects to it natively (selection, diagnostics, diffs);
-- opencode and codex reach the same tools through bin/harness-mcp-bridge.mjs
-- as an MCP server named "nvim". Files the agents edit reload automatically.

local M = {}

local defaults = {
  -- Harnesses offered in the + menu and the picker, in order.
  harnesses = { "claude", "codex", "opencode" },
  -- Display names in the menu.
  labels = { claude = "Claude Code", codex = "Codex", opencode = "OpenCode", pi = "Pi" },
  -- Command that starts a harness, when it is not just its name, e.g.
  -- { claude = { "lite", "claude" } }.
  commands = {},
  -- Extra arguments per harness, e.g. { opencode = { "--auto" } }.
  args = {},
  -- Fraction of the window the agent split takes.
  width = 0.33,
  -- Open the empty split (with just +) when Neovim starts, or set a harness
  -- name, e.g. "claude", to open the split with it running. When false
  -- nothing opens until you pick one (<C-.>, <leader>cc or :Harness).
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
local bridge = root .. "/bin/harness-mcp-bridge.mjs"

local config = vim.deepcopy(defaults)
local tmux_bin = ""
local socket = "nvim-harness-" .. vim.fn.getpid()
local session = "harness"
local empty_window = "_empty"
local empty_cmd = [[printf '\033[?25l\n  \033[2mClick + above or press Ctrl-. in Neovim to add an agent\033[0m'; exec tail -f /dev/null]]
local pane_id = nil -- Ghostty terminal id of the split

local tmux_conf = [[
set -g status on
set -g status-position top
set -g status-justify left
set -g status-left ""
set -g status-right ""
set -g status-format[0] "#[align=left]#{W:#{?#{==:#{window_name},_empty},,#[range=window|#{window_index}]#{T:window-status-format}#[norange default]#[range=user|close_#{window_index} fg=colour244]× #[norange default] },#{?#{==:#{window_name},_empty},,#[range=window|#{window_index}]#{T:window-status-current-format}#[norange default]#[range=user|close_#{window_index} fg=colour244]× #[norange default] }}#[range=user|plus fg=default]  +  #[norange default]"
set -g status-style "bg=default,fg=colour244"
set -g window-status-format "  #W "
set -g window-status-current-format "  #[bold fg=default]● #W "
set -g window-status-separator ""
set -g mouse on
set -g allow-rename off
set -g automatic-rename off
set -g base-index 1
set -g renumber-windows on
set -g remain-on-exit on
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
  vim.notify("harness: " .. msg, level or vim.log.levels.INFO)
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

local function is_terminal(name)
  return name == "terminal"
end

local function command(name)
  if is_terminal(name) then
    local shell = vim.env.SHELL ~= "" and vim.env.SHELL or "/bin/zsh"
    return { shell, "-l" }
  end
  return vim.deepcopy(config.commands[name] or { name })
end

local function installed(name)
  if is_terminal(name) then
    return true
  end
  return vim.fn.exepath(command(name)[1]) ~= ""
end

local function label(name)
  return config.labels[name] or name
end

-- tmux double-quoted string.
local function tq(str)
  return '"' .. str:gsub('[\\"$]', "\\%0") .. '"'
end

-- Port of claudecode.nvim's IDE server, if it is running.
local function ide_port()
  local ok, cc = pcall(require, "claudecode")
  local port = ok and cc.state and cc.state.port
  return port and tostring(port) or nil
end

-- Command line and environment that point a harness at this Neovim.
local function launch(name)
  local cmd = command(name)
  cmd[1] = vim.fn.exepath(cmd[1])
  vim.list_extend(cmd, config.args[name] or {})
  if is_terminal(name) then
    local parts = vim.tbl_map(vim.fn.shellescape, cmd)
    return "exec " .. table.concat(parts, " ")
  end
  local env = {}
  local unset = {}
  local port = ide_port()
  local node = vim.fn.exepath("node")
  if name ~= "claude" then
    table.insert(unset, "CLAUDE_CODE_SSE_PORT")
  end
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
  local parts = {}
  local keys = vim.tbl_keys(env)
  table.sort(keys)
  if #keys > 0 or #unset > 0 then
    table.insert(parts, "/usr/bin/env")
    for _, k in ipairs(unset) do
      vim.list_extend(parts, { "-u", k })
    end
    for _, k in ipairs(keys) do
      table.insert(parts, k .. "=" .. env[k])
    end
  end
  vim.list_extend(parts, cmd)
  return table.concat(vim.tbl_map(vim.fn.shellescape, parts), " ")
end

local function session_alive()
  return (tmux("has-session", "-t", session))
end

local function windows()
  local ok, out = tmux("list-windows", "-t", session, "-F", "#{window_name}")
  if not ok then
    return {}
  end
  return vim.tbl_filter(function(w)
    return w ~= empty_window
  end, vim.split(out, "\n", { trimempty = true }))
end

local function active_window()
  local ok, out = tmux("display-message", "-p", "-t", session, "#{window_name}")
  if not ok or out == empty_window then
    return nil
  end
  return out
end

-- tmux arguments that start `name` in a window of that name.
local function window_args(name)
  return { "-n", name, "-c", vim.fn.getcwd(), launch(name) }
end

local function empty_window_args()
  return { "-n", empty_window, "-c", vim.fn.getcwd(), empty_cmd }
end

-- Mouse bindings and lifecycle hooks: click a tab to switch, click × (or
-- middle-click) to close, click + to add. Closing or exiting the last agent
-- falls back to a hidden placeholder window so the split stays open with 0 tabs.
local function tmux_bindings()
  local items = {}
  for i, name in ipairs(config.harnesses) do
    if installed(name) then
      local cmd = { "new-window", "-S", "-t", session }
      vim.list_extend(cmd, window_args(name))
      local str = table.concat(vim.tbl_map(tq, cmd), " ")
      vim.list_extend(items, { tq(label(name)), tostring(i), "{ " .. str .. " }" })
    else
      vim.list_extend(items, { tq("-" .. label(name) .. " (not installed)"), '""', '""' })
    end
  end
  local new_empty = "new-window -d -t " .. session .. " -n " .. empty_window .. " " .. tq(empty_cmd)
  local kill_win = table.concat(vim.tbl_map(vim.fn.shellescape, { tmux_bin, "-L", socket, "kill-window", "-t" }), " ")
    .. " " .. vim.fn.shellescape(session .. ":") .. "#{s/^close_//:mouse_status_range}"
  return {
    "set-hook -g after-new-window {",
    '  if -F "#{&&:#{!=:#{window_name},' .. empty_window .. '},#{m:*|' .. empty_window .. '|*,|#{W:#{window_name}|,#{window_name}|}}}" {',
    "    kill-window -t " .. session .. ":" .. empty_window,
    "  }",
    "}",
    "set-hook -g pane-died {",
    '  if -F "#{!=:#{window_name},' .. empty_window .. '}" {',
    '    if -F "#{<=:#{session_windows},1}" {',
    "      " .. new_empty,
    "    }",
    "    kill-window",
    "  }",
    "}",
    "bind -n MouseDown1Status if -F '#{==:#{mouse_status_range},plus}' {",
    '  display-menu -O -T "#[align=centre] Add agent " -x M -y S ' .. table.concat(items, " "),
    "} {",
    "  if -F '#{m:close_*,#{mouse_status_range}}' {",
    '    if -F "#{<=:#{session_windows},1}" {',
    "      " .. new_empty,
    "    }",
    "    run-shell -b " .. tq(kill_win),
    "  } {",
    "    select-window -t =",
    "  }",
    "}",
    "bind -n MouseDown2Status if -F '#{==:#{mouse_status_range},window}' {",
    '  if -F "#{<=:#{session_windows},1}" {',
    "    " .. new_empty,
    "  }",
    "  kill-window -t =",
    "}",
  }
end

local function create_session(name)
  local conf = vim.fn.tempname()
  vim.fn.writefile(vim.list_extend(vim.split(tmux_conf, "\n"), tmux_bindings()), conf)
  local args = name and window_args(name) or empty_window_args()
  local ok, err = tmux("-f", conf, "new-session", "-d", "-s", session, unpack(args))
  if not ok then
    notify("could not start tmux: " .. err, vim.log.levels.ERROR)
  end
  return ok
end

-- Make sure `name` runs in the session, selecting its tab.
local function ensure(name)
  if not installed(name) then
    notify(label(name) .. " is not installed", vim.log.levels.ERROR)
    return false
  end
  if not session_alive() then
    return create_session(name)
  end
  return (tmux("new-window", "-S", "-t", session, unpack(window_args(name))))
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

local function close_pane()
  if not pane_id then
    return
  end
  ghostty({
    'tell application "Ghostty"',
    "  try",
    "    close (first terminal whose id is " .. applescript_string(pane_id) .. ")",
    "  end try",
    "end tell",
  })
  pane_id = nil
end

local function ghostty_font_size()
  local out = vim.fn.system({ "/Applications/Ghostty.app/Contents/MacOS/ghostty", "+show-config", "--default" })
  return tonumber(out:match("\nfont%-size = ([%d.]+)")) or 13
end

-- Open the Ghostty split attached to the tmux session (or focus it).
local function open_pane(focus)
  if not session_alive() then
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

--- Start `name` if needed, show it in the split and focus it. Without a
--- name, focus the split, or offer the picker if nothing is running.
function M.open(name)
  if name and name ~= "" then
    if not ensure(name) then
      return
    end
  elseif #windows() == 0 then
    if not session_alive() then
      create_session()
      open_pane(false)
    end
    return M.pick()
  end
  if open_pane(false) then
    focus_pane()
  end
end

--- Pick a harness to start or switch to. Calls `on_done(name)` once it runs.
function M.pick(on_done)
  local running = {}
  for _, w in ipairs(session_alive() and windows() or {}) do
    running[w] = true
  end
  local active = session_alive() and active_window() or nil
  vim.ui.select(config.harnesses, {
    prompt = "Agent",
    format_item = function(name)
      local mark = name == active and "● " or running[name] and "○ " or "+ "
      local suffix = (not is_terminal(name) and not installed(name)) and "  (not installed)" or ""
      return mark .. label(name) .. suffix
    end,
  }, function(choice)
    if choice then
      M.open(choice)
      if on_done and #windows() > 0 then
        on_done(choice)
      end
    end
  end)
end

--- Send lines to the visible harness, then focus it. claude gets them as an
--- IDE at-mention; the others get a bracketed paste.
function M.send(first, last)
  if #windows() == 0 then
    -- Nothing running yet: pick an agent, then send once it has started.
    local buf = vim.api.nvim_get_current_buf()
    return M.pick(function()
      vim.defer_fn(function()
        vim.api.nvim_buf_call(buf, function()
          M.send(first, last)
        end)
      end, 2500)
    end)
  end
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
  local ok, err = tmux("load-buffer", "-b", "harness-send", buf)
  if ok then
    ok, err = tmux("paste-buffer", "-p", "-d", "-b", "harness-send", "-t", session)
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

  vim.api.nvim_create_user_command("Harness", function(cmd)
    M.open(cmd.args)
  end, {
    nargs = "?",
    complete = function()
      return config.harnesses
    end,
    desc = "Open the agent split, optionally switching to a harness",
  })
  vim.api.nvim_create_user_command("HarnessSend", function(cmd)
    M.send(cmd.line1, cmd.line2)
  end, { range = true, desc = "Send the range to the visible harness" })

  if config.keys.pick then
    vim.keymap.set({ "n", "i" }, config.keys.pick, M.pick, { desc = "Pick agent harness" })
  end
  if config.keys.send then
    vim.keymap.set("x", config.keys.send, ":HarnessSend<cr>", { silent = true, desc = "Send selection to agent" })
  end

  local group = vim.api.nvim_create_augroup("Harness", { clear = true })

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
      -- Kill the session cleanly so `tmux attach` exits 0 (unlike kill-server,
      -- which exits 1 and can leave the Ghostty split open), then close the split.
      tmux("kill-session", "-t", session)
      close_pane()
    end,
  })

  if config.auto_open and #vim.api.nvim_list_uis() > 0 and vim.env.TERM_PROGRAM == "ghostty" then
    local name = type(config.auto_open) == "string" and config.auto_open or nil
    if name and not installed(name) then
      notify(label(name) .. " is not installed", vim.log.levels.ERROR)
      name = nil
    end
    if create_session(name) then
      open_pane(false)
    end
  end
end

return M
