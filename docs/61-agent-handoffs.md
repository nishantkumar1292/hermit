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
2. To send only part of the conversation, open **Agent Terminal** and select the text.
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

## Chat with an agent

Start Claude Code, Codex or Antigravity in a local tab.
When Macterm can match the process to one conversation, the pane shows the chat.
If the agent has not saved a message yet, use the terminal for the first prompt.

After a handoff, expand **Task instructions** to check what you sent.
While the agent works, the chat shows its latest tool request and the time since the last transcript update.
The tool can still need permission to run. Select **Agent Terminal** to check the output or answer a prompt.

- Enter a message and press Return or select **Send**. The message field puts pasted text on one line.
- Select **+** to add file paths to your message. Check the paths before you send the message.
- Select **Agent Terminal** to use the agent's own controls. Select **Back to Chat** to return.
  When the agent reports a request for input, Macterm shows the terminal.
- Select **Open Shell** to run commands beside the chat. The shell starts in the agent's working folder when available.
  **Hide Shell** zooms the chat pane. The other panes and their jobs stay open.
- Use **Toggle Agent Workspace** (⌘⇧I) for **Changes**, **History** and **Inbox**.
  Drag the divider to change the width.

### Start a task

1. Open a local project.
2. Select **New Agent Task…** (⌘⇧N).
3. Check the project, the folder and the agent. You can give the tab a name.
4. Enter the task. Use **Reference Files…** to include paths to files in the project.
5. To keep edits separate, select **Use a new Git worktree** at a repository root.
6. Check the branch name and the folder. Select **Start** for the agent.

The new worktree starts at the latest commit. It does not include uncommitted changes or new files.
Check that the files the agent needs are in that commit.
The branch and the worktree stay on disk when you close the tab.
Without a new worktree, other agents can change the same files.

Macterm puts the instructions and file paths in a private temporary file.
The agent can ask for permission to read it. The **Task instructions** section shows the text in the open tab.

### Read and review

- Scroll through up to 16 recent turns. Long replies can reduce this number.
  Select the chat title to open the turn menu. Select an earlier reply.
  Use **Follow Latest** to return to new replies.
- Select **Text Size** to change the text size in the open chat.
- Use **Contents** to go to a heading, table, or text or code block in the latest reply.
  The list appears beside the reply if there is room. In a narrow pane, use the **Contents** menu.
  The list appears only for two or more entries.
- Plain text blocks and blocks without a language label wrap to fit the pane.
  Select **Show Original** to see the original lines in a fixed-width font.
  Select **Wrap Lines** to wrap long lines. **Copy** keeps the original line breaks.
- Claude Code task updates show the event and its reply. The chat also shows completion times and recaps when available.
- Select **Activity** to read earlier steps in a turn. Select a tool group to see the tool names.
  **Copy Answer** copies the full reply, including earlier steps. It omits the tool names.
- Select an edit target to see the answer and the current Git changes together.
  An agent can request an edit that never runs. The checkout can also contain edits from other sources.
- In **Changes**, select a file and a line. Select **Comment on Line**, then **Add to Prompt**.
  You can collect comments from different files. Select **Refresh** to read the checkout again.
- **Insert** adds the draft to the chat message or the active terminal prompt.
  Check the text before you send it. You can also copy the draft.
- In the turn menu, select **Continue from This Turn…** to review one prompt and answer before a handoff.
  **Related Agents** switches between open tabs in the same handoff.
  **Task instructions** shows earlier handoffs in order. Use **Add Earlier Context** to include an earlier step in the editable preview.
  Earlier steps stay local unless you include them in the text you send.
  The links, drafts and task instructions in the panel last only for the open session.

### Find a message or a request

Use **Search Agent History** (⌘⇧F) to search local messages from the three supported agents.
The search reads up to the last 1 MiB of each of the 100 most recent conversation files.
It shows up to 50 results. If there is no exact phrase, the search can match letters across words. Select a result to read that turn. This action does not resume the agent.
Macterm does not save a search index.

To see pending requests, select **Agent Inbox** or the request count above the running tabs.
Select a request to open its pane. Answer the request in the terminal.
The details depend on the information that the program supplies.

If Macterm cannot identify one local conversation for a pane, use the terminal or **History**.
Remote panes use the terminal for output and code review.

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
