import ArgumentParser

// The verbs that manage the app itself, so that a user can ask any coding
// agent to change it. See `ControlHandler+App`.

/// `macterm setting`: the settings of the app.
struct SettingCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setting",
        abstract: "List, read and change the settings of Macterm. A change applies at once.",
        subcommands: [List.self, Get.self, Change.self, Reset.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List each setting with its value and the values that it takes.")

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "setting.list", options: options)
        }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show one setting.")

        @Argument(help: "Setting name, from `macterm setting list`.")
        var name: String

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "setting.get", args: ControlArgs(name: name), options: options)
        }
    }

    struct Change: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "set", abstract: "Change one setting.")

        @Argument(help: "Setting name, from `macterm setting list`.")
        var name: String

        @Argument(help: "The new value.")
        var value: String

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            var args = ControlArgs(name: name)
            args.value = value
            try runControlCommand(command: "setting.set", args: args, options: options)
        }
    }

    struct Reset: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Give one setting its default value.")

        @Argument(help: "Setting name, from `macterm setting list`.")
        var name: String

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "setting.reset", args: ControlArgs(name: name), options: options)
        }
    }
}

/// `macterm command`: the commands of the palette and the menus.
struct AppCommandCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "command",
        abstract: "List the commands of the app, or run one.",
        subcommands: [List.self, Run.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the commands: which ones `command run` takes, and what to use for the others."
        )

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "command.list", options: options)
        }
    }

    struct Run: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a command in the front window, as the command palette does."
        )

        @Argument(help: "Command id or English title, from `macterm command list`.")
        var command: String

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "command.run", args: ControlArgs(name: command), options: options)
        }
    }
}

/// `macterm config`: the ghostty config. No verb writes it: the file belongs
/// to the user, and an agent edits it with its own tools.
struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Find the ghostty config (theme, colors, font), load it again, and list the themes.",
        subcommands: [Show.self, Reload.self, Themes.self],
        defaultSubcommand: Show.self
    )

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the config files and the one to change.")

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "config.show", options: options)
        }
    }

    struct Reload: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Load the config files again and print the problems in them.")

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "config.reload", options: options)
        }
    }

    struct Themes: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the names that `theme = ` takes.")

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "config.themes", options: options)
        }
    }
}

/// `macterm agent`: the coding agents in every project.
struct AgentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "agent",
        abstract: "List the coding agents in all projects, or restart one.",
        subcommands: [List.self, Restart.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List each coding agent with its project, tab, state and color."
        )

        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "agent.list", options: options)
        }
    }

    struct Restart: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart an agent when its turn ends, and resume the same conversation.",
            discussion: "The pane keeps its session name. Its scrollback and its background programs end."
        )

        @OptionGroup var target: PaneTarget
        @OptionGroup var options: ConnectionOptions

        func run() throws {
            try runControlCommand(command: "agent.restart", args: target.controlArgs(), options: options)
        }
    }
}

/// `macterm color`: agents that print no color.
struct ColorCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "color",
        abstract: "Give the color back to a coding agent that started without it.",
        subcommands: [Restore.self],
        defaultSubcommand: Restore.self
    )

    struct Restore: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart an agent that has no color when its turn ends, and resume the same conversation.",
            discussion: """
            An agent reads NO_COLOR and TERM only when it starts, so its color needs a restart. The pane keeps \
            its session name. Its scrollback and its background programs end. An agent with color stays as it is.
            """
        )

        @Flag(help: "Every agent that has no color, in all projects.")
        var all = false

        @OptionGroup var target: PaneTarget
        @OptionGroup var options: ConnectionOptions

        func validate() throws {
            if all, target.pane != nil || target.session != nil || target.tab != nil || target.project != nil {
                throw ValidationError("Use --all or a target, not both.")
            }
        }

        func run() throws {
            var args = all ? ControlArgs() : target.controlArgs()
            args.all = all ? true : nil
            try runControlCommand(command: "color.restore", args: args, options: options)
        }
    }
}
