"""A coding agent manages the app through the CLI: `color restore`, `setting`,
`command` and `config`.

The agent is a stand-in: a program with the name `claude` that prints its
arguments and whether it got NO_COLOR, then waits. With $ASK it first runs
`macterm color restore`, as a real agent does when the user asks for color. It must be compiled, because
macOS hides the environment of its own binaries, `sh` among them.
"""

import json
import os
import pathlib
import subprocess
import uuid

import pytest
from _harness import HarnessError, MactermHarness, wait_for

SOURCE = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
    /* Macterm needs a moment to see a new agent. */
    if (getenv("ASK") && argc > 1 && strcmp(argv[1], "--resume"))
        for (int i = 0; i < 20 && system("macterm color restore >/dev/null 2>&1"); i++) sleep(1);
    for (;;) pause();
}
"""


def agents(app):
    return {agent["session"]: agent for agent in app.cli_json("agent", "list")["agents"]}


@pytest.fixture(scope="module")
def agent_app(request, tmp_path_factory):
    """An instance of its own, because the shell must find the stand-in and not
    a real `claude`: the startup files of the user come from the user record,
    not from the throwaway $HOME, so $ZDOTDIR replaces them."""
    bin_dir = tmp_path_factory.mktemp("agent")
    (bin_dir / "claude.c").write_text(SOURCE)
    subprocess.run(["cc", "-o", str(bin_dir / "claude"), str(bin_dir / "claude.c")], check=True)
    (bin_dir / ".zshrc").write_text(f'PATH="{bin_dir}:$PATH"\n')
    app = MactermHarness(request.config.getoption("--app"), home_prefix="macterm-e2e-agent-")
    app.env["ZDOTDIR"] = str(bin_dir)
    try:
        app.launch()
        app.open_project()
        app.wait_for_socket()
        pane = wait_for(app.panes, message="a pane in the initial project")[0]
        wait_for(lambda: app.pane_text(pane=pane["id"]), timeout=60, message="the shell prompt")
        yield app
    finally:
        app.cleanup()


def wait_for_agent(app, conversation):
    """The row of the agent, once Macterm knows its conversation."""
    return wait_for(
        lambda: next((a for a in agents(app).values() if a.get("conversation") == conversation), None),
        timeout=60,
        message=f"conversation {conversation} in `agent list`",
    )


def wait_for_line(app, session, want):
    def text():
        pane = next(p for tab in app.cli_json("tab", "list")["tabs"] for p in app.panes(tab=tab["id"]) if p["session"] == session)
        return (app.pane_text(pane=pane["id"]) or "").replace("\n", "")

    try:
        wait_for(lambda: want in text(), timeout=30, message=f"{want} in the pane")
    except HarnessError as error:
        # The diagnostics of the suite show the shared instance, not this one.
        raise AssertionError(f"{error}\n{text()}\n{agents(app)}") from None


def test_an_agent_restores_its_own_color(agent_app, tmp_path):
    app, conversation = agent_app, str(uuid.uuid4())
    pane = app.panes()[0]
    # `--resume` works only in the folder of the conversation.
    app.pane_run(f"cd {tmp_path} && ASK=1 NO_COLOR=1 claude --session-id {conversation}", session=pane["session"])
    wait_for_line(app, pane["session"], f"agent-color args=--resume,{conversation}, cwd={os.path.realpath(tmp_path)}.")
    agent = wait_for_agent(app, conversation)
    assert (agent["session"], agent["color"], agent["restartQueued"]) == (pane["session"], "on", False)
    assert [p["id"] for p in app.panes()] == [pane["id"]]

    # An agent with color stays as it is.
    pid = app.pane_inspect(session=pane["session"])["foregroundPID"]
    assert not app.cli_json("color", "restore", "--session", pane["session"])["agents"][0]["restartQueued"]
    assert app.pane_inspect(session=pane["session"])["foregroundPID"] == pid


def test_an_agent_of_a_tab_command_restarts_one_time(agent_app):
    """The command that started the tab must not run again next to the resume."""
    app, conversation = agent_app, str(uuid.uuid4())
    app.cli("tab", "new", "--run", f"claude --session-id {conversation}")
    session = wait_for_agent(app, conversation)["session"]
    assert app.cli_json("agent", "restart", "--session", session)["agents"][0]["restartQueued"]
    wait_for_line(app, session, f"agent-color args=--resume,{conversation},")
    pane = next(p for p in app.panes() if p["session"] == session)
    assert "--session-id" not in app.pane_text(pane=pane["id"], scrollback=True)


def test_restore_all_takes_only_the_agents_with_no_color(agent_app):
    app, conversation = agent_app, str(uuid.uuid4())
    app.cli("tab", "new", "--run", f"NO_COLOR=1 claude --session-id {conversation}")
    session = wait_for_agent(app, conversation)["session"]
    queued = app.cli_json("color", "restore", "--all")["agents"]
    assert [(a["session"], a["restartQueued"]) for a in queued] == [(session, True)]
    wait_for_line(app, session, f"agent-color args=--resume,{conversation},")


def test_color_that_the_shell_removes_is_not_restored_twice(agent_app):
    """Each restart ends the scrollback, so a second one for nothing is a loss."""
    app, conversation = agent_app, str(uuid.uuid4())
    startup = pathlib.Path(app.env["ZDOTDIR"]) / ".zshrc"
    clean = startup.read_text()
    startup.write_text(clean + "export NO_COLOR=1\n")
    try:
        app.cli("tab", "new", "--run", f"claude --session-id {conversation}")
        session = wait_for_agent(app, conversation)["session"]
        assert app.cli_json("color", "restore", "--session", session)["agents"][0]["restartQueued"]
        wait_for_line(app, session, f"agent-plain args=--resume,{conversation},")
        with pytest.raises(HarnessError, match="did not bring the color back"):
            app.cli("color", "restore", "--session", session)
        row = next(a for a in app.cli_json("color", "restore", "--all")["agents"] if a["session"] == session)
        assert not row["restartQueued"] and "startup file" in row["restartProblem"]
    finally:
        startup.write_text(clean)
    app.cli("agent", "restart", "--session", session)
    wait_for_line(app, session, f"agent-color args=--resume,{conversation},")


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
    reset = app.cli_json("setting", "reset", "projects.autoAssignColors")["settings"][0]
    assert reset["value"] == reset["defaultValue"]
    app.cli("setting", "set", "projects.autoAssignColors", old)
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
