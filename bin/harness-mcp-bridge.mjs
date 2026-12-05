#!/usr/bin/env node
// stdio MCP server that forwards to claudecode.nvim's WebSocket MCP server,
// so harnesses without Claude's /ide support (opencode, codex) get the same
// Neovim tools: selection, open editors, diagnostics, open file.
//
// NVIM_IDE_PORT picks the Neovim instance; its auth token is read from
// ~/.claude/ide/<port>.lock (or $CLAUDE_CONFIG_DIR/ide/<port>.lock).

import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";

// openDiff blocks until you accept in Neovim, and the rest are notebook or
// tab plumbing; leave those to Claude.
const ALLOWED = new Set([
  "openFile",
  "getCurrentSelection",
  "getLatestSelection",
  "getOpenEditors",
  "getWorkspaceFolders",
  "getDiagnostics",
  "checkDocumentDirty",
  "saveDocument",
]);

const fail = (msg) => {
  process.stderr.write(`harness-mcp-bridge: ${msg}\n`);
  process.exit(1);
};

const port = process.env.NVIM_IDE_PORT;
if (!port) fail("NVIM_IDE_PORT is not set");
const dir = process.env.CLAUDE_CONFIG_DIR || join(homedir(), ".claude");
let token;
try {
  token = JSON.parse(readFileSync(join(dir, "ide", `${port}.lock`), "utf8")).authToken;
} catch (e) {
  fail(`no lock file for port ${port}: ${e.message}`);
}

const ws = new WebSocket(`ws://127.0.0.1:${port}`, {
  headers: { "x-claude-code-ide-authorization": token },
});

const listIds = new Set(); // ids of tools/list requests, to filter replies
const queue = [];
const send = (line) => (ws.readyState === WebSocket.OPEN ? ws.send(line) : queue.push(line));

ws.addEventListener("open", () => queue.splice(0).forEach((l) => ws.send(l)));
ws.addEventListener("close", () => process.exit(0));
ws.addEventListener("error", (e) => fail(`websocket error: ${e.message ?? e}`));

ws.addEventListener("message", (ev) => {
  let msg;
  try {
    msg = JSON.parse(String(ev.data));
  } catch {
    return;
  }
  // Drop IDE notifications (selection_changed etc.); clients only need replies.
  if (msg.id === undefined) return;
  if (listIds.delete(msg.id) && msg.result?.tools) {
    msg.result.tools = msg.result.tools.filter((t) => ALLOWED.has(t.name));
  }
  process.stdout.write(JSON.stringify(msg) + "\n");
});

createInterface({ input: process.stdin }).on("line", (line) => {
  if (!line.trim()) return;
  try {
    const msg = JSON.parse(line);
    if (msg.method === "tools/list") listIds.add(msg.id);
    if (msg.method === "tools/call" && !ALLOWED.has(msg.params?.name)) {
      process.stdout.write(
        JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: "tool not available" } }) + "\n",
      );
      return;
    }
  } catch {}
  send(line);
});
process.stdin.on("end", () => ws.close());
