<!-- page:
slug: agent-handoffs
title: Agent handoffs
nav: Agent handoffs
group: Projects & sessions
description: Continue work in Codex, Antigravity, or Claude Code from a local tab.
-->

# Agent handoffs

You can change coding agents even when the first agent reaches a usage limit.
The next agent starts a new conversation in the same folder.
The original tab stays open. Stop any edits in that tab before both agents change the same files.

1. Focus the agent pane if the tab has splits.
2. To send only part of the conversation, select that text in the terminal.
3. Right-click the tab in the sidebar.
4. Select **Continue With…**. You can also use this command in the palette.
5. Select the next agent. You can specify the next step.
6. Review the text. Remove private information and any instructions you do not want to send.
7. Select **Send to Codex**, **Send to Antigravity**, or **Send to Claude Code**.

Without a selection, Macterm looks for recent messages from the process in that pane.
If it cannot identify one transcript, it shows the visible terminal text.
This text can include command output. You can edit or clear the text before you send it.

The handoff includes only the text you review and the next step.
It does not transfer attachments, permissions, or the full conversation history.
Macterm asks the new agent to read a private temporary file. The agent can ask for permission to read it.
Macterm removes the file after an hour or at the next start after it expires.

The command works in local project tabs and scratch tabs. Install each agent on your shell's `PATH`.
The commands are `agy`, `codex`, and `claude`.

## Share skills and MCP servers

The handoff shows tools that the next agent lacks in its user settings.
You can share tools without a handoff. The changes also apply when you start an agent outside Macterm.

1. Open **Share Agent Tools…** in the handoff, the File menu, or the command palette.
2. Review the source and destination agents for each tool.
3. If two agents have different definitions, select the source for the third agent.
4. Select only commands and credentials that you trust the other agents to use.
5. Select **Apply**. Then select **Done**.
6. Restart agents that were open before the change. Check `/mcp` and sign in where necessary.

For example, select **slack** if you want to copy its authorization header.
The header goes to the other agents' config files. It stays out of the handoff.
For a server that uses OAuth, sign in from each agent. For example, run `codex mcp login linear` in a shell.

To share new tools automatically, turn on **Automatically share new skills and basic HTTPS servers** and select **Apply**.
Macterm checks for new names at startup, on activation, and when you open a handoff.
Local commands, custom headers, and URLs with extra parameters need your review.
Automatic sharing skips names that you already reviewed, even if you later remove a tool.
To stop automatic sharing, clear the checkbox and select **Apply**. Existing tools stay in place.

### What changes on disk

Macterm links a skill folder to its original location. All agents that use the link see edits to the original.
Macterm reads user skills from these folders.

- Claude Code uses `~/.claude/skills`.
- Codex uses `~/.agents/skills` and `~/.codex/skills`.
- Antigravity uses `~/.gemini/config/skills`, `~/.agents/skills`, `~/.gemini/antigravity-cli/skills`, and `~/.gemini/skills`.

Macterm copies compatible HTTP and local command settings between these user files.

- Antigravity uses `~/.gemini/config/mcp_config.json`.
- Claude Code uses `~/.claude.json`.
- Codex uses `~/.codex/config.toml`.

Macterm only adds missing entries. It does not replace a disabled server or update an existing definition.
If you change a server address or a token, update each copy.
To remove a shared tool, remove its link or server entry from the destination agent.

The review checks configuration only. It does not test a connection or copy sign-in sessions.
Project settings, access policies, built-in tools, plugins, and settings specific to one agent stay separate.
