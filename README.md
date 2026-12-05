# agents.nvim

Run coding agents (opencode, Claude Code, codex) in a Ghostty split next to
Neovim, Cursor-style. All of them keep running in the background; one is
visible at a time, with a thin clickable tab bar at the top of the pane.

```
┌──────────── nvim ────────────┬─ ● opencode  claude  codex ┐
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
  "kerry-berri/agents.nvim",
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
| `<C-.>`          | pick an agent and focus the pane                       |
| `<leader>cc`     | send the visual selection to the visible agent         |
| `:Agent [name]`  | open the split, optionally switching to an agent       |
| `:AgentSend`     | send a range to the visible agent                      |

Nothing starts until you first use it (`<C-.>`, `<leader>cc` or `:Agent`);
set `auto_open = true` to open the split when Neovim starts. It closes
when Neovim quits.

## Options

```lua
{
  harnesses = { "opencode", "claude", "codex" }, -- tab order; missing ones are skipped
  args = {},             -- extra arguments per harness
  width = 0.33,          -- fraction of the window for the split
  auto_open = false,     -- open the split on startup
  autoread = true,       -- reload buffers the agents change
  keys = { pick = "<C-.>", send = "<leader>cc" }, -- false to disable
}
```

opencode is started with `--standalone` so it can load the editor MCP server
for this Neovim instance.
