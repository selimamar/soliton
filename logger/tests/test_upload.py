from __future__ import annotations

import errno
import json
import socket
import subprocess
import sys
import textwrap
import threading
import time
from argparse import Namespace

import numpy as np
import pytest

from soliton import _upload
from soliton._upload import (
    CORE_TYPES, ApiClient, RetryLater, RunFiles, Uploader, UploadError, upload_pending,
)

from test_logger import offline, records


class OlderServer:
    """Refuses (422) any batch with record types it doesn't know, as a server
    from before training health and pictures would."""

    def __init__(self, knows=CORE_TYPES):
        self.server = "http://older.example"
        self.knows = knows
        self.received: list = []

    def put_run(self, run_id, body, run_key=None):
        pass

    def post_events(self, run_id, events, run_key=None):
        unknown = {e["type"] for e in events} - self.knows
        if unknown:
            raise UploadError(f"HTTP 422: unknown event type {sorted(unknown)}")
        self.received += events
        return {}


def logged_run(tmp_path):
    run = offline(tmp_path)
    run.log({"train/loss": 1.0}, step=0)
    run.log({"train/loss": float("nan")}, step=1)          # a health record
    run.log_image("picture", np.zeros((2, 2)), step=1)    # an image record
    run.log({"train/loss": 0.5}, step=2)
    run.finish()
    return RunFiles(run.directory)


def test_an_older_server_still_gets_the_metrics(tmp_path, monkeypatch):
    monkeypatch.setattr(_upload, "_warned_older", set())
    server, warnings = OlderServer(), []
    upload_pending(logged_run(tmp_path), server, warnings.append)
    types = [e["type"] for e in server.received]
    assert types.count("metrics") == 3 and "status" in types
    assert "health" not in types and "image" not in types
    assert len(warnings) == 1 and "older than this logger" in warnings[0]
    assert "health, image" in warnings[0]


def test_it_says_so_once_per_server(tmp_path, monkeypatch):
    monkeypatch.setattr(_upload, "_warned_older", set())
    warnings = []
    upload_pending(logged_run(tmp_path / "a"), OlderServer(), warnings.append)
    upload_pending(logged_run(tmp_path / "b"), OlderServer(), warnings.append)
    assert len(warnings) == 1


def test_a_batch_refused_for_another_reason_is_still_skipped(tmp_path, monkeypatch):
    monkeypatch.setattr(_upload, "_warned_older", set())
    server, warnings = OlderServer(knows=frozenset()), []  # Refuses everything.
    upload_pending(logged_run(tmp_path), server, warnings.append)
    assert server.received == []
    assert any(w.startswith("skipped") for w in warnings)


# What the server refuses -------------------------------------------------------


class Server:
    """Takes everything but the records [refuses] says yes to. [names]: its
    422 says which those are, as Soliton's does for an invalid value (not for
    one its database can't store)."""

    def __init__(self, refuses=lambda record: False, names=True):
        self.server = "http://server.example"
        self.refuses, self.names = refuses, names
        self.requests = 0
        self.received: list = []
        self.described: list = []

    def put_run(self, run_id, body, run_key=None):
        self.described.append((run_id, body))

    def post_events(self, run_id, events, run_key=None):
        self.requests += 1
        bad = frozenset(i for i, e in enumerate(events) if self.refuses(e))
        if bad:
            raise UploadError("HTTP 422: no", bad if self.names else frozenset())
        self.received += events
        return {}


def saved(tmp_path, records, name="r"):
    files = RunFiles(tmp_path / name)
    files.append({"type": "run", "id": name, "name": name})
    for record in records:
        files.append(record)
    return files


def metrics(steps):
    return [{"type": "metrics", "step": step, "values": {"loss": 1.0}} for step in steps]


END = {"type": "status", "status": "finished"}


@pytest.mark.parametrize("names, most_requests", [(True, 2), (False, 25)])
def test_only_the_records_the_server_refuses_are_skipped(tmp_path, names, most_requests):
    server, warnings = Server(lambda r: r.get("step") == 123, names), []
    sent = upload_pending(saved(tmp_path, [*metrics(range(400)), END]), server, warnings.append)
    assert [r["step"] for r in server.received[:-1]] == [s for s in range(400) if s != 123]
    assert server.received[-1] == END, "in order: how it ended comes last"
    assert server.requests <= most_requests
    assert sent == 1 + 400
    assert warnings == ["skipped 1 record the server rejected: HTTP 422: no"]


def test_a_batch_with_nothing_right_takes_few_requests_and_the_run_still_ends(tmp_path):
    server, warnings = Server(lambda r: "step" in r, names=False), []
    upload_pending(saved(tmp_path, [*metrics(range(499)), END]), server, warnings.append)
    assert server.received == [END]
    assert server.requests < 80
    assert warnings == ["skipped 499 records the server rejected: HTTP 422: no"]


def test_the_records_a_422_is_about_are_read_from_it():
    from soliton._upload import _refused

    answer = {"detail": [
        {"type": "greater_than_equal", "loc": ["body", "events", 3, "metrics", "epoch"]},
        {"type": "union_tag_invalid", "loc": ["body", "events", 7]},
        {"type": "missing", "loc": ["body", "other"]},
    ]}
    assert _refused(json.dumps(answer).encode()) == {3, 7}
    assert _refused(b'{"detail": "The database refused it"}') == frozenset()
    assert _refused(b"<html>") == _refused(b"[1]") == frozenset()


def test_a_negative_epoch_is_ignored_with_a_warning(tmp_path):
    run = offline(tmp_path)
    run.log({"loss": 1.0}, epoch=2)
    with pytest.warns(UserWarning, match="ignoring epoch -1"):
        run.log({"loss": 1.0}, epoch=-1)
    run.finish()
    assert [r["epoch"] for r in records(run) if r["type"] == "metrics"] == [2, 2]


def test_more_metrics_than_a_record_holds_go_in_several(tmp_path):
    run = offline(tmp_path)
    run.log({f"m{i}": i for i in range(2500)}, step=3)
    run.finish()
    parts = [r for r in records(run) if r["type"] == "metrics"]
    assert [len(p["values"]) for p in parts] == [1000, 1000, 500]
    assert {p["step"] for p in parts} == {3}
    assert parts[2]["values"]["m2499"] == 2499


# Uploading goes on whatever happens ------------------------------------------


def wait_for(condition, timeout=10):
    deadline = time.monotonic() + timeout
    while not condition():
        assert time.monotonic() < deadline, "it never happened"
        time.sleep(0.01)


@pytest.mark.parametrize("error", [RuntimeError("odd"), LookupError("Not Found")])
def test_the_upload_thread_survives_an_unexpected_error(tmp_path, error):
    class Flaky(Server):
        def post_events(self, *args):
            if self.requests < 2:
                self.requests += 1
                raise error
            return super().post_events(*args)

    files, server, said = saved(tmp_path, metrics(range(3))), Flaky(), []
    uploader = Uploader(files, server, said.append, interval=0.01)
    uploader.start()
    wait_for(lambda: len(server.received) == 3)
    assert uploader.flush(5) is True
    uploader.stop()
    assert type(error).__name__ in said[0] and "is back" in said[-1]
    assert len(said) == 2, "said once, not at each try"


def answering(answer: bytes):
    """A server that gives [answer] to one request, whatever it is."""
    listener = socket.create_server(("127.0.0.1", 0))

    def serve():
        connection, _ = listener.accept()
        with connection:
            connection.recv(65536)
            connection.sendall(answer)
        listener.close()

    threading.Thread(target=serve, daemon=True).start()
    return f"http://127.0.0.1:{listener.getsockname()[1]}"


@pytest.mark.parametrize("answer", [
    b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n{\"st",  # Cut short.
    b"garbage\r\n\r\n",
])
def test_a_broken_answer_is_tried_again(answer):
    with pytest.raises(RetryLater):
        ApiClient(answering(answer), "token", timeout=5).get_runs()


def test_an_address_without_https_is_said_to_be_wrong():
    with pytest.raises(UploadError, match="runs.example.com"):
        ApiClient("runs.example.com", "token").get_runs()


def test_a_line_cut_short_costs_only_itself(tmp_path):
    files = saved(tmp_path, metrics([0, 1]))
    files.close()
    with open(files.events, "ab") as file:
        file.write(b'{"type":"metrics","step":2,"val')  # Killed while it wrote.
    again = RunFiles(files.directory)  # The next job.
    for record in metrics([3, 4]):
        again.append(record)
    server, warnings = Server(), []
    upload_pending(again, server, warnings.append)
    assert [r["step"] for r in server.received] == [0, 1, 3, 4]
    assert len(warnings) == 1 and "1 damaged line " in warnings[0]
    assert upload_pending(again, server, warnings.append) == 0


def test_a_damaged_description_still_lets_the_rest_go(tmp_path):
    files = saved(tmp_path, metrics([0]), name="my-run")
    text = files.events.read_text()
    files.events.write_text(text[10:])

    class Unknown(Server):
        def post_events(self, run_id, *args):
            if not self.described:
                raise LookupError("No run")
            return super().post_events(run_id, *args)

    server = Unknown()
    upload_pending(RunFiles(files.directory), server, lambda _: None)
    assert server.described == [("my-run", {"name": "my-run"})], "its folder is named after it"
    assert len(server.received) == 1


def test_sync_goes_on_after_a_folder_it_cannot_read(tmp_path, monkeypatch, capsys):
    from soliton import cli

    (tmp_path / "a" / "events.jsonl" / "x").mkdir(parents=True)  # Not even a file.
    saved(tmp_path, metrics([0]), name="b")
    server = Server()
    monkeypatch.setattr(cli, "_client", lambda args: server)
    with pytest.raises(SystemExit) as end:
        cli.main(["sync", str(tmp_path)])
    assert end.value.code == 1
    assert "a: failed: " in capsys.readouterr().err
    assert len(server.received) == 1


def test_sync_all_sends_everything_again(tmp_path, monkeypatch):
    from soliton import cli

    saved(tmp_path, metrics([0, 1]))
    server = Server()
    monkeypatch.setattr(cli, "_client", lambda args: server)
    for arguments, received in ((["sync"], 2), (["sync"], 2), (["sync", "--all"], 4), (["sync"], 4)):
        with pytest.raises(SystemExit) as end:
            cli.main([*arguments, str(tmp_path)])
        assert end.value.code == 0
        assert len(server.received) == received, arguments
    assert len(server.described) == 2


def test_an_upload_reads_only_what_is_new(tmp_path, monkeypatch):
    """A run with a long history mustn't read it all every two seconds."""
    files = saved(tmp_path, metrics(range(300)))
    server = Server()
    upload_pending(files, server, print)
    files.append(metrics([300])[0])
    read = []
    loads = json.loads
    monkeypatch.setattr(_upload.json, "loads", lambda text: read.append(text) or loads(text))
    upload_pending(RunFiles(files.directory), server, print)  # As a job continuing it.
    assert server.received[-1]["step"] == 300
    assert len(read) <= 3, "the state, the description and the new record"


# A full disk -------------------------------------------------------------------


@pytest.fixture
def disk(monkeypatch):
    """A disk that can be full."""
    state = Namespace(full=False)
    write = RunFiles._write

    def writing(self, data):
        if state.full:
            raise OSError(errno.ENOSPC, "No space left on device")
        write(self, data)

    monkeypatch.setattr(RunFiles, "_write", writing)
    monkeypatch.setattr(_upload, "_RETRY_DISK_S", 0.0)
    return state


def test_a_full_disk_keeps_the_run_in_memory_until_there_is_room(tmp_path, disk, capsys):
    run = offline(tmp_path, capture_output=False)
    run.log({"loss": 1.0}, step=0)
    disk.full = True
    for step in range(1, 5):
        run.log({"loss": 1.0}, step=step)  # Training goes on.
    assert len(records(run)) == 2
    disk.full = False
    run.log({"loss": 1.0}, step=5)
    run.finish()
    assert [r["step"] for r in records(run)[1:-1]] == [0, 1, 2, 3, 4, 5]
    said = capsys.readouterr().err
    assert said.count("No space left on device") == 1 and "can be written again" in said
    assert "lost" not in said


def test_a_key_made_while_the_disk_was_full_is_saved_later(tmp_path, disk, monkeypatch):
    save, disk.full = RunFiles._save_key, True

    def saving(self, key):
        if disk.full:
            raise OSError(errno.ENOSPC, "No space left on device")
        save(self, key)

    monkeypatch.setattr(RunFiles, "_save_key", saving)
    files = saved(tmp_path, [])
    key = files.run_key()
    assert len(key) > 30 and key == files.run_key()
    with pytest.raises(OSError):  # `soliton sbatch --id`: the job must find it.
        RunFiles(files.directory).run_key(must_save=True)
    disk.full = False
    files.append(metrics([0])[0])
    assert RunFiles(files.directory).run_key() == key, "a job continuing the run has it"


def test_what_is_in_memory_is_uploaded_and_not_sent_twice(tmp_path, disk):
    files, server = saved(tmp_path, metrics([0])), Server()
    upload_pending(files, server, print)
    disk.full = True
    for step in (1, 2):
        files.append(metrics([step])[0])
    upload_pending(files, server, print)
    files.append(metrics([3])[0])
    upload_pending(files, server, print)
    disk.full = False
    files.append(metrics([4])[0])
    upload_pending(files, server, print)
    assert [r["step"] for r in server.received] == [0, 1, 2, 3, 4]
    assert files.close() == 0
    after = RunFiles(files.directory)  # What the next job, or a sync, finds.
    assert [r.get("step") for _, r in after.read_from(0)] == [None, 0, 1, 2, 3, 4]
    assert upload_pending(after, server, print) == 0


def test_memory_makes_room_for_new_records_as_they_are_uploaded(tmp_path, disk, monkeypatch):
    monkeypatch.setattr(_upload, "MEMORY_BYTES", 1000)
    files, server = saved(tmp_path, []), Server()
    disk.full = True
    for step in range(100):
        files.append(metrics([step])[0])
        if step % 5 == 0:
            upload_pending(files, server, print)
    disk.full = False
    files.append(END)
    upload_pending(files, server, print)
    assert [r["step"] for r in server.received[:-1]] == list(range(100))
    assert server.received[-1] == END and files.close() == 0
    after = RunFiles(files.directory)
    assert after.uploaded(server.server) == after.size(), "though the disk has not all of it"
    after.append(metrics([100])[0])
    upload_pending(after, server, print)
    assert server.received[-1]["step"] == 100


def test_memory_has_an_end_but_how_the_run_ended_is_kept(tmp_path, disk, monkeypatch, capsys):
    monkeypatch.setattr(_upload, "MEMORY_BYTES", 1000)
    run = offline(tmp_path, capture_output=False)
    disk.full = True
    for step in range(100):
        run.log({"loss": 1.0}, step=step)
    disk.full = False
    run.finish()
    kept = records(run)
    assert 2 < len(kept) < 20 and kept[-1]["type"] == "status"
    assert f"{100 - (len(kept) - 2)} records are lost" in capsys.readouterr().err


def test_a_folder_that_cannot_be_made_does_not_stop_the_script(tmp_path, capsys):
    (tmp_path / "runs").write_text("a file, not a folder")
    run = offline(tmp_path / "runs", capture_output=False)
    run.log({"loss": 1.0}, step=0)
    run.finish()
    said = capsys.readouterr().err
    assert "can't write to" in said and "3 records are lost" in said


def test_a_folder_that_cannot_be_made_does_not_stop_the_upload(tmp_path):
    (tmp_path / "runs").write_text("a file, not a folder")
    files, server = saved(tmp_path / "runs", metrics([0])), Server()
    upload_pending(files, server, print)
    files.append(END)
    upload_pending(files, server, print)
    assert [run_id for run_id, _ in server.described] == ["r"]
    assert [r["type"] for r in server.received] == ["metrics", "status"]
    assert files.close() == 0, "nothing is lost"


@pytest.mark.skipif(sys.platform == "win32", reason="no file size limits on Windows")
def test_a_line_the_disk_had_room_for_half_of_is_written_whole_later(tmp_path):
    """With a real limit, on the size of a file."""
    script = textwrap.dedent(f"""
        import resource, time, soliton
        run = soliton.init("p", id="r", mode="offline", dir={str(tmp_path)!r}, host="t",
                           system_metrics=False, capture_output=False, capture_code=False)
        _, most = resource.getrlimit(resource.RLIMIT_FSIZE)
        size = run._files.size()
        resource.setrlimit(resource.RLIMIT_FSIZE, (size + 1010, most))
        for step in range(50):
            run.log({{"loss": 1.0}}, step=step)
        assert size < run._files._on_disk() <= size + 1010
        assert run._files.events.read_bytes().endswith(b"\\n"), "whole lines only"
        resource.setrlimit(resource.RLIMIT_FSIZE, (most, most))
        time.sleep(1.1)
        run.log({{"loss": 1.0}}, step=50)
        run.finish()
    """)
    process = subprocess.run([sys.executable, "-c", script], capture_output=True, text=True,
                             timeout=60)
    assert process.returncode == 0, process.stderr
    lines = (tmp_path / "r" / "events.jsonl").read_text().splitlines()
    assert [json.loads(line)["step"] for line in lines[1:-1]] == list(range(51))
