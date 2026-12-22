"""How a run ends when its process ends, tested with real processes."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import textwrap
import time
from pathlib import Path

import pytest


def start(tmp_path: Path, body: str) -> subprocess.Popen:
    script = textwrap.dedent(f"""
        import time, soliton
        run = soliton.init("p", id="proc-run", mode="offline", dir={str(tmp_path)!r}, host="test")
        run.log({{"train/loss": 1.0}}, step=0)
        print("ready", flush=True)
    """) + textwrap.dedent(body)
    return subprocess.Popen(
        [sys.executable, "-c", script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
    )


def last_status(tmp_path: Path) -> dict:
    lines = (tmp_path / "proc-run" / "events.jsonl").read_text().splitlines()
    return json.loads(lines[-1])


def test_a_script_that_simply_ends_is_finished(tmp_path):
    process = start(tmp_path, "")
    assert process.wait(30) == 0
    status = last_status(tmp_path)
    assert (status["type"], status["status"]) == ("status", "finished")


def test_an_uncaught_exception_marks_the_run_crashed(tmp_path):
    process = start(tmp_path, "raise RuntimeError('CUDA out of memory')")
    assert process.wait(30) == 1
    assert "RuntimeError: CUDA out of memory" in process.stderr.read(), "traceback still printed"
    status = last_status(tmp_path)
    assert (status["status"], status["message"]) == ("crashed", "RuntimeError: CUDA out of memory")


@pytest.mark.skipif(sys.platform == "win32", reason="no SIGTERM on Windows")
def test_sigterm_marks_the_run_crashed_and_still_ends_the_process(tmp_path):
    """What Slurm does at a time limit, or on scancel."""
    process = start(tmp_path, "time.sleep(60)")
    assert process.stdout.readline().strip() == "ready"
    time.sleep(0.2)
    process.send_signal(signal.SIGTERM)
    assert process.wait(30) == -signal.SIGTERM, "the signal still ends the process"
    status = last_status(tmp_path)
    assert status["status"] == "crashed"
    assert status["message"].startswith("Stopped by SIGTERM")


def test_a_script_with_its_own_sigterm_handler_keeps_it(tmp_path):
    process = subprocess.Popen(
        [sys.executable, "-c", textwrap.dedent(f"""
            import signal, sys, time, soliton
            signal.signal(signal.SIGTERM, lambda *_: (print("mine", flush=True), sys.exit(3)))
            run = soliton.init("p", id="proc-run", mode="offline", dir={str(tmp_path)!r}, host="t")
            print("ready", flush=True)
            time.sleep(60)
        """)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
    )
    assert process.stdout.readline().strip() == "ready"
    process.send_signal(signal.SIGTERM)
    assert process.wait(30) == 3
    assert "mine" in process.stdout.read()


def test_sigterm_near_the_slurm_time_limit_is_reported_as_the_limit():
    from soliton._run import _sigterm_reason

    system = {"slurm": {"jobId": "1", "timeLimitAt": "2026-11-14T18:47:50Z"}}
    limit = 1_794_682_070.0  # 2026-11-14T18:47:50Z
    assert _sigterm_reason(system, now=limit - 60).startswith("Stopped by its Slurm time limit")
    assert _sigterm_reason(system, now=limit + 5).startswith("Stopped by its Slurm time limit")
    assert _sigterm_reason(system, now=limit - 3600).startswith("Stopped by SIGTERM (for example scancel")
    assert _sigterm_reason(None).startswith("Stopped by SIGTERM")


@pytest.mark.parametrize("held", ["run._files._lock", "run._output._lock"])
@pytest.mark.skipif(sys.platform == "win32", reason="no SIGTERM on Windows")
def test_sigterm_in_the_middle_of_a_log_does_not_hang(tmp_path, held):
    """The handler runs in the thread it interrupts, whatever that holds."""
    process = start(tmp_path, f"""
        import os, signal
        with {held}:
            os.kill(os.getpid(), signal.SIGTERM)
            time.sleep(60)
    """)
    try:
        assert process.wait(20) == -signal.SIGTERM
    finally:
        process.kill()
    assert last_status(tmp_path)["message"].startswith("Stopped by SIGTERM")


def test_a_message_that_cannot_be_printed_stops_nothing(monkeypatch):
    from soliton._run import _say

    class Broken:
        def write(self, text):
            raise RuntimeError("reentrant call")

        flush = None

    monkeypatch.setattr(sys, "stderr", Broken())
    _say("hello")


@pytest.mark.parametrize("code, status, message", [
    ("sys.exit()", "finished", None),
    ("sys.exit(0)", "finished", None),
    ("sys.exit(2)", "crashed", "SystemExit: 2"),
    ("sys.exit('no data')", "crashed", "SystemExit: no data"),
])
def test_leaving_the_with_block_by_sys_exit(tmp_path, code, status, message):
    process = start(tmp_path, f"""
        import sys
        with run:
            {code}
    """)
    process.wait(30)
    ended = last_status(tmp_path)
    assert (ended["status"], ended.get("message")) == (status, message)


# Forked children (a data loader's workers) ------------------------------------

forks = pytest.mark.skipif(not hasattr(os, "fork"), reason="no fork here")


def saved(tmp_path: Path) -> list:
    lines = (tmp_path / "proc-run" / "events.jsonl").read_text().splitlines()
    return [json.loads(line) for line in lines]


@forks
@pytest.mark.parametrize("child_ends", [
    "time.sleep(60)",  # Until its parent terminates it, as a data loader does.
    "sys.exit(0)",
    "raise RuntimeError('in the child')",
    "run.finish()",
])
def test_a_forked_child_does_not_end_the_run(tmp_path, child_ends):
    process = start(tmp_path, f"""
        import os, signal, sys
        read, write = os.pipe()
        child = os.fork()
        if child == 0:
            run.log({{"from/child": 1.0}}, step=1)
            print("printed by the child", flush=True)
            os.write(write, b"x")
            {child_ends}
            sys.exit(0)
        os.read(read, 1)
        if "sleep" in {child_ends!r}:
            os.kill(child, signal.SIGTERM)
        _, status = os.waitpid(child, 0)
        if "sleep" in {child_ends!r}:
            assert os.WIFSIGNALED(status), "the signal still ends the child"
        run.log({{"train/loss": 0.5}}, step=2)
    """)
    out, err = process.communicate(timeout=60)
    assert process.returncode == 0, err
    assert "printed by the child" in out
    records = saved(tmp_path)
    assert [r["step"] for r in records if r["type"] == "metrics" and "system/memory_gb" not in
            r["values"]] == [0, 1, 2], "what the child logged is there too"
    statuses = [r for r in records if r["type"] == "status"]
    assert [s["status"] for s in statuses] == ["finished"] and records[-1] == statuses[0]


@forks
def test_a_child_can_log_though_another_thread_held_the_lock(tmp_path):
    process = start(tmp_path, """
        import os, threading
        held = threading.Event()

        def hold():
            with run._lock, run._files._lock:
                held.set()
                time.sleep(3)

        threading.Thread(target=hold, daemon=True).start()
        held.wait()
        child = os.fork()
        if child == 0:
            run.log({"from/child": 1.0}, step=1)
            os._exit(0)
        deadline = time.monotonic() + 20
        while os.waitpid(child, os.WNOHANG)[0] == 0:
            if time.monotonic() > deadline:
                os.kill(child, 9)
                raise SystemExit("the child hung")
            time.sleep(0.05)
    """)
    _, err = process.communicate(timeout=60)
    assert process.returncode == 0, err
    assert any("from/child" in r.get("values", {}) for r in saved(tmp_path))
