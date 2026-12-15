"""End-to-end OSC 7501 program status tracking against the real Debug app.

Exercises the exact wire sequence Antigravity (`agy`) emits:
- raw tty + alternate screen (`CSI ? 1049 h`)
- OSC 7501 capability probe (`OSC 7501 ; ? BEL`) answered by the v2 session
- `state=working` held across a silent window longer than the 3 s quiet-settle
- `state=blocked` paired with OSC 9;4 PAUSE, then resuming `state=working` paired
  with OSC 9;4 REMOVE (which must not cancel or quiesce the run)
- `state=done` in a background tab surfacing as `state == "done"`
"""

import time

from _harness import wait_for


HELPER_SCRIPT = r"""
import os, select, sys, termios, time, tty

ctrl = sys.argv[1]
fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)

def wait_file(name):
    path = os.path.join(ctrl, name)
    deadline = time.time() + 60
    while not os.path.exists(path):
        if time.time() > deadline:
            sys.exit(2)
        time.sleep(0.05)

try:
    tty.setraw(fd)
    os.write(1, b"\x1b[?1049h\x1b]7501;?\x07")
    reply = b""
    deadline = time.time() + 10
    while time.time() < deadline and not reply.endswith(b"\x07") and not reply.endswith(b"\x1b\\"):
        r, _, _ = select.select([fd], [], [], 0.1)
        if r:
            reply += os.read(fd, 256)
    with open(os.path.join(ctrl, "reply.txt"), "wb") as f:
        f.write(reply)

    os.write(1, b"\x1b]7501;state=idle:app=antigravity\x07")
    wait_file("step_working")

    os.write(1, b"\x1b]7501;state=working:app=antigravity\x07")
    wait_file("step_blocked")

    os.write(1, b"\x1b]7501;state=blocked:kind=permission:app=antigravity\x07\x1b]9;4;4;100\x07")
    wait_file("step_resume")

    os.write(1, b"\x1b]7501;state=working:app=antigravity\x07\x1b]9;4;0\x07")
    wait_file("step_done")

    os.write(1, b"\x1b]7501;state=done:app=antigravity\x07")
    wait_file("step_exit")

    os.write(1, b"\x1b]7501;state=clear\x07\x1b[?1049l")
finally:
    termios.tcsetattr(fd, termios.TCSANOW, old)
"""


def _pane_state(app, pane_id):
    panes = app.cli_json("pane", "list")["panes"]
    for pane in panes:
        if pane["id"] == pane_id:
            return pane["state"]
    raise AssertionError(f"pane {pane_id} not found in pane list")


def test_osc7501_tracks_silent_alt_screen_working_blocked_resume_and_done(app, live_pane, tmp_path):
    pane_id = live_pane["id"]
    script = tmp_path / "agent_sim.py"
    script.write_text(HELPER_SCRIPT)
    reply_file = tmp_path / "reply.txt"

    app.pane_run(f'/bin/sh -c "python3 {script} {tmp_path}"', pane=pane_id)

    # 1. Prove the real v2 session answered the OSC 7501 support query.
    wait_for(
        lambda: reply_file.exists() and reply_file.stat().st_size > 0,
        timeout=30,
        message="the v2 session to reply to the OSC 7501 probe",
    )
    reply = reply_file.read_text(errors="replace")
    assert "7501;?:states=" in reply and "working" in reply and "blocked" in reply, f"unexpected 7501 reply: {reply!r}"

    # 2. Explicit `idle` clears the startup foreground spinner cleanly.
    wait_for(lambda: _pane_state(app, pane_id) == "idle", timeout=15, message="pane to settle to idle")

    # 3. `working` in alt screen with zero output must become `running` and stay
    #    `running` past the 3 s activity quiet-settle interval.
    (tmp_path / "step_working").write_text("1")
    wait_for(lambda: _pane_state(app, pane_id) == "running", timeout=15, message="pane to report running")
    time.sleep(3.8)
    assert _pane_state(app, pane_id) == "running", "OSC 7501 working run quiet-settled after 3.8 s of silence"

    # 4. `blocked` + OSC 9;4 PAUSE leaves `running`.
    (tmp_path / "step_blocked").write_text("1")
    wait_for(lambda: _pane_state(app, pane_id) == "idle", timeout=15, message="pane to leave running when blocked")

    # 5. Resuming `working` + OSC 9;4 REMOVE returns to `running` and stays
    #    `running` (REMOVE must not cancel or quiesce the run).
    (tmp_path / "step_resume").write_text("1")
    wait_for(lambda: _pane_state(app, pane_id) == "running", timeout=15, message="pane to resume running after blocked")
    time.sleep(1.0)
    assert _pane_state(app, pane_id) == "running", "OSC 9;4 REMOVE cancelled the resumed OSC 7501 working run"

    # 6. Switch focus to another tab, then emit `done`: the background tab must
    #    report `done` (unacknowledged completion dot).
    app.cli("tab", "new")
    (tmp_path / "step_done").write_text("1")
    wait_for(lambda: _pane_state(app, pane_id) == "done", timeout=15, message="background pane to report done")

    (tmp_path / "step_exit").write_text("1")
