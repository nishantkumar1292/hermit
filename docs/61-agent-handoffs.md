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
