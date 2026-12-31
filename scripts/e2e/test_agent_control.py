"""A coding agent manages the app through the CLI: `color restore`, `setting`,
`command` and `config`.

The agent is a stand-in: a program with the name `claude` that prints its
arguments and whether it got NO_COLOR, then waits. It must be compiled, because
macOS hides the environment of its own binaries, `sh` among them.
"""

import json
import os
import subprocess
import uuid

from _harness import MactermHarness, wait_for

SOURCE = r"""
#include <stdio.h>
#include <stdlib.h>
#include <termios.h>
#include <unistd.h>
int main(int argc, char **argv) {
    char cwd[1024];
    const char *no_color = getenv("NO_COLOR");
    printf("agent-%s args=", no_color && *no_color ? "plain" : "color");
    for (int i = 1; i < argc; i++) printf("%s,", argv[i]);
    printf(" cwd=%s.\n", getcwd(cwd, sizeof cwd));
    fflush(stdout);
    /* Raw input, as each agent has: only then does quiet output end a turn. */
    struct termios raw;
    tcgetattr(0, &raw);
    cfmakeraw(&raw);
    tcsetattr(0, TCSANOW, &raw);
    for (;;) pause();
}
"""


def agents(app):
    return {agent["session"]: agent for agent in app.cli_json("agent", "list")["agents"]}


def test_color_restore_restarts_the_agent_in_its_pane(request, tmp_path):
    # An instance of its own, because the shell must find the stand-in and not
    # a real `claude`: the startup files of the user come from the user record,
    # not from the throwaway $HOME, so $ZDOTDIR replaces them.
    (tmp_path / "claude.c").write_text(SOURCE)
    subprocess.run(["cc", "-o", str(tmp_path / "claude"), str(tmp_path / "claude.c")], check=True)
    (tmp_path / ".zshrc").write_text(f'PATH="{tmp_path}:$PATH"\n')
    # `--resume` works only in the folder of the conversation.
    folder = tmp_path / "work"
    folder.mkdir()
    conversation = str(uuid.uuid4())

    app = MactermHarness(request.config.getoption("--app"), home_prefix="macterm-e2e-agent-")
    app.env["ZDOTDIR"] = str(tmp_path)
    try:
        app.launch()
        app.open_project()
        app.wait_for_socket()
        pane = wait_for(app.panes, message="a pane in the initial project")[0]
        session = pane["session"]
        wait_for(lambda: app.pane_text(pane=pane["id"]), timeout=60, message="the shell prompt")
        app.pane_run(f"cd {folder} && NO_COLOR=1 claude --session-id {conversation}", session=session)
        agent = wait_for(
            lambda: (found := agents(app).get(session)) and found.get("conversation") == conversation and found,
            timeout=60,
            message="the agent in `agent list`",
        )
        assert agent["color"] == "off"
        assert app.cli_json("color", "restore", "--session", session)["agents"][0]["restartQueued"]

        want = f"agent-color args=--resume,{conversation}, cwd={os.path.realpath(folder)}."
        wait_for(
            lambda: want in (app.pane_text(pane=pane["id"]) or "").replace("\n", ""),
            timeout=60,
            message="the agent with color, in the same pane, folder and conversation",
        )
        agent = wait_for(
            lambda: (found := agents(app).get(session)) and found["color"] == "on" and found,
            message="color:on in `agent list`",
        )
        assert not agent["restartQueued"]
        assert [p["id"] for p in app.panes()] == [pane["id"]]

        # An agent with color stays as it is.
        pid = app.pane_inspect(session=session)["foregroundPID"]
        assert not app.cli_json("color", "restore", "--session", session)["agents"][0]["restartQueued"]
        assert app.pane_inspect(session=session)["foregroundPID"] == pid
    finally:
        app.cleanup()


def test_a_setting_applies_and_goes_back(app):
    # The test app writes the settings of the debug app: a throwaway $HOME does
    # not move them. So the test puts the old value back.
    def value():
        return app.cli_json("setting", "get", "projects.autoAssignColors")["settings"][0]["value"]

    old = value()
    new = "off" if old == "on" else "on"
    try:
        app.cli("setting", "set", "projects.autoAssignColors", new)
        assert value() == new
    finally:
        app.cli("setting", "set", "projects.autoAssignColors", old)
    assert value() == old
    refused = app.cli("setting", "set", "passwords.enabled", "on", check=False)
    assert refused.returncode == 1 and "only the user" in refused.stderr


def test_a_command_changes_the_window(app):
    def visible():
        return next(w for w in app.cli_json("window", "list")["windows"] if w["focused"])["sidebarVisible"]

    old = visible()
    app.cli("command", "run", "toggleSidebar")
    wait_for(lambda: visible() != old, message="the sidebar to change")
    app.cli("command", "run", "Toggle Sidebar")
    wait_for(lambda: visible() == old, message="the sidebar to change back")


def test_config_reloads_and_lists_themes(app):
    themes = app.cli_json("config", "themes")["config"]["themes"]
    assert "Catppuccin Mocha" in themes
    assert app.cli_json("config", "reload")["config"]["problems"] == []
    assert json.loads(app.cli("config", "show", "--json").stdout)["config"]["files"] == []
