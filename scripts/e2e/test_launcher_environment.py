"""An app that a coding agent opened gives its panes a clean environment.

`open` passes the environment of the caller to the app. Codex, for example,
runs its commands with NO_COLOR=1 and TERM=dumb, so each program in each pane
printed no color after Codex opened the app.
"""

import re
import uuid

from _harness import MactermHarness, wait_for


def test_panes_do_not_inherit_the_shell_of_an_agent(request):
    harness = MactermHarness(request.config.getoption("--app"), home_prefix="macterm-e2e-agent-env-")
    harness.env.update({"NO_COLOR": "1", "TERM": "dumb", "PAGER": "cat", "CODEX_CI": "1", "CODEX_THREAD_ID": "e2e"})
    try:
        harness.launch()
        harness.open_project()
        harness.wait_for_socket()
        pane = wait_for(lambda: harness.panes(), message="a pane in the initial project")[0]
        wait_for(lambda: (harness.pane_text(pane=pane["id"]) or "").strip(), timeout=60, message="the shell prompt")
        nonce = uuid.uuid4().hex[:8]
        harness.pane_run(
            f'/bin/sh -c "printf env-%s-%s. {nonce} no-color=$NO_COLOR,term=$TERM,pager=$PAGER,codex=$CODEX_CI"',
            pane=pane["id"],
        )
        found = wait_for(
            lambda: re.search(rf"env-{nonce}-(.*?)\.", (harness.pane_text(pane=pane["id"]) or "").replace("\n", "")),
            timeout=30,
            message="the environment of the pane",
        )
        assert found[1] == "no-color=,term=xterm-ghostty,pager=,codex="
    finally:
        harness.cleanup()
