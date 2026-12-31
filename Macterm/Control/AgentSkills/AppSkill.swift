extension AgentSkills {
    /// Changing the app itself for the user: settings, commands, theme, the
    /// agents in its panes, and an agent that has no color.
    static let app = AgentSkill(
        name: "macterm-app",
        description: """
        Change and manage the Macterm app itself (also named Hermit) for the user with the macterm CLI, so that \
        the user does not open its settings. Restore the color of a coding agent that shows no color, change \
        settings, the theme, the font and the window look, show or hide the sidebar and the toolbar, run any \
        app command, and list, open, rename, restart or close agent threads and tabs. Use when the user asks \
        for something like restore color, add colors, make the window transparent, hide the sidebar, change \
        the theme, show my threads, or switch to another thread, in Macterm or Hermit.
        """,
        body: #"""
        # Managing the Macterm app

        The user asks in plain words. Find the verb, run it, check the result, and say what changed. Hermit is
        a build of Macterm: the CLI is `macterm` in both.

        \#(groundRules)

        ## Which verb

        | The user asks for | Use |
        | --- | --- |
        | color in an agent | `macterm color restore` |
        | a look or a behavior of the app | `macterm setting list`, then `macterm setting set` |
        | a theme, a color, a font, the cursor | the config file, then `macterm config reload` |
        | an action from the menus or the palette | `macterm command list`, then `macterm command run` |
        | the agent threads | `macterm agent list`, then the verbs below |

        ## Restore color

        An agent has no color when it started with `NO_COLOR` or `TERM=dumb`. It reads them only at its start,
        so only a restart gives the color back:

        ```sh
        macterm agent list
        macterm color restore
        macterm color restore --session macterm-api-8f327ce4a3f8
        macterm color restore --all
        ```

        `agent list` shows `color:off` for each agent that needs it. With no target, `color restore` acts on
        the pane that it runs in, which is you. Macterm waits until your turn ends. Then it starts you again in
        the same pane, with the same conversation. The scrollback of the pane goes, and so do the programs that
        you run in the background. If any of them matters, ask the user first. Compare `conversation` in
        `macterm agent list --json` with your own session ID, if you know it. Then end your turn: tell the user
        that the color comes back in a few seconds. Do not start more work.

        If a restart did not bring the color back, the command says so and does not restart the agent again. A
        shell startup file such as `~/.zshrc` then sets `NO_COLOR` or `TERM`. Show the line to the user, and
        ask before you remove it. Then run `macterm agent restart`.

        `--all` restarts every agent with no color. Ask the user before you use it, unless the user asked for
        all of them. In a shell with no agent, type `unset NO_COLOR` or open a new tab.

        ## Settings

        ```sh
        macterm setting list
        macterm setting set window.opacity 0.9
        macterm setting set sidebar.iconSize large
        macterm setting reset window.opacity
        ```

        The list shows each value and what it takes. A change shows at once and stays after a restart. Tell
        the user the old value, so that they can go back. Saved passwords, updates, extensions and Project
        Insights answer `denied`. Only the user changes them, in Settings.

        ## Theme, colors and font

        These are keys of the ghostty config. Macterm does not write that file, so you edit it:

        ```sh
        macterm config show
        macterm config themes
        macterm config reload
        ```

        Change the file on the `edit:` line with your own tools. Keep the other lines. A theme is one line, for
        example `theme = Catppuccin Mocha`. The name comes from `config themes`. Then reload. The reload prints
        the problems that it found. Correct them, or put your change back.

        ## App commands

        ```sh
        macterm window list --json
        macterm command run toggleSidebar
        macterm command run "Toggle Sidebar"
        ```

        A command acts on the front window, as the command palette does. A toggle has two directions. Read
        `sidebarVisible` and `agentWorkspace` in `window list --json` first, and run it only if the state is
        wrong. `command list` names another verb for some commands. Use that verb: it takes a target. Commands
        that open a sheet, such as `newAgentTask`, only open it. The user completes it.

        ## Agent threads

        ```sh
        macterm agent list
        macterm pane focus --session macterm-api-8f327ce4a3f8
        macterm tab rename tab:3 "Fix login" --project api
        macterm tab new --project api --run "claude"
        macterm agent restart --session macterm-api-8f327ce4a3f8
        macterm tab close tab:3 --project api
        ```

        `pane focus` opens the thread also when it is in another project. `needs-you` means that the agent waits
        for an answer from the user. `paused` means that it resumes when the user opens its tab. A project that
        was not opened since the start of the app has no rows, and its `tab` verbs fail. Run
        `macterm project select api` first. It also shows that project to the user.
        `agent restart` waits for the end of the turn and keeps the conversation.

        \#(currencyNote(for: "macterm-app"))
        """#
    )
}
