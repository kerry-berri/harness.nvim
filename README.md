# harness.nvim

Run coding agents (Claude Code, Codex, OpenCode) in a Ghostty split next to
Neovim, Cursor-style. Click **+** in the pane's thin tab bar to add an agent
from a dropdown; each one keeps running in its own tab, one visible at a time.

```
┌──────────── nvim ────────────┬─ ● claude   codex   +  ────┐
│                              │                            │
│  your code                   │  the active agent's TUI    │
│                              │                            │
└──────────────────────────────┴────────────────────────────┘
```

The agents run in their own native TUIs inside a real Ghostty terminal.
There's no Neovim terminal buffer and no insert mode.

## Editor awareness

Every agent can see what you're doing in Neovim:

- **Claude Code** connects through its own IDE protocol (via
  [claudecode.nvim](https://github.com/coder/claudecode.nvim)): selection,
  open files, diagnostics, and proposed edits shown as diffs in Neovim.
- **opencode** and **codex** get the same Neovim tools through a bundled MCP
  server (`nvim`): `getCurrentSelection`, `getLatestSelection`,
  `getOpenEditors`, `getDiagnostics`, `getWorkspaceFolders`, `openFile`,
  `checkDocumentDirty`, `saveDocument`.
- Files an agent edits reload in Neovim automatically.

## Requirements

- macOS and [Ghostty](https://ghostty.org) (run Neovim inside Ghostty)
- `tmux` (`brew install tmux`)
- `node` 22+ (for opencode/codex editor awareness)
- [claudecode.nvim](https://github.com/coder/claudecode.nvim)
- Any of `opencode`, `claude`, `codex` on your `PATH`

## Install (lazy.nvim)

```lua
{
  "kerry-berri/harness.nvim",
  event = "VimEnter",
  dependencies = {
    {
      "coder/claudecode.nvim",
      opts = { auto_start = true, terminal = { provider = "none" } },
    },
  },
  opts = {
    args = { opencode = { "--auto" } },
  },
}
```

## Usage

| Key / command    | What it does                                           |
| ---------------- | ------------------------------------------------------ |
| click a tab      | switch agent                                           |
| click `×`        | close an agent tab (middle-click also works)           |
| click `+`        | add an agent (Claude Code / Codex / OpenCode)          |
| `<C-.>`          | pick an agent to add or switch to, and focus the pane  |
| `<leader>cc`     | send the visual selection to the visible agent         |
| `:Harness [name]` | open the split, optionally switching to an agent       |
| `:HarnessSend`   | send a range to the visible agent                      |

The split stays open with 0 tabs when you close the last agent so you can
click `+` to start another, and closes when Neovim quits. Set `auto_open = true`
to open the empty split with Neovim, or `auto_open = "claude"` to start an
agent in it.

## Options

```lua
{
  harnesses = { "claude", "codex", "opencode" }, -- offered in the + menu, in order
  labels = { claude = "Claude Code", codex = "Codex", opencode = "OpenCode", pi = "Pi" },
  commands = {},         -- command per harness, e.g. { claude = { "lite", "claude" } }
  args = {},             -- extra arguments per harness
  width = 0.33,          -- fraction of the window for the split
  auto_open = false,     -- open the empty split on startup, or a harness name to start it
  autoread = true,       -- reload buffers the agents change
  keys = { pick = "<C-.>", send = "<leader>cc" }, -- false to disable
}
```

opencode is started with `--standalone` so it can load the editor MCP server
for this Neovim instance.
