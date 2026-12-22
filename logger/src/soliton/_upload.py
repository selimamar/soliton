"""Saving a run to disk and uploading it.

Every record is first appended to the run's events.jsonl, then uploaded from
there. So nothing is lost when the network is down (or a cluster's compute
nodes have no internet): `soliton sync` uploads the rest later. The server
ignores duplicates, so uploading a record twice is harmless. While the disk
is full, records wait in memory instead (see RunFiles).
"""

from __future__ import annotations

import http.client
import io
import json
import os
import secrets
import threading
import time
import urllib.error
import urllib.request
from collections import deque
from pathlib import Path
from typing import Callable, Deque, FrozenSet, Iterator, List, Optional, Tuple

from ._util import dumps, open_private, private_dir, urlopen

EVENTS_FILE = "events.jsonl"
STATE_FILE = "upload.json"
# The run's own key (see RunFiles.run_key): readable by you only.
KEY_FILE = "key"
_BATCH_EVENTS = 500
_BATCH_BYTES = 2_000_000
# How often a refused batch may be cut in two to find what is wrong with it.
_SPLITS = 30
# Kept in memory while the disk is full (or can't be written).
MEMORY_BYTES = 64_000_000
_RETRY_DISK_S = 1.0
# How far back a continued run's last output is looked for.
_OUTPUT_SEARCH_BYTES = 256_000_000
# Record types every server takes. One that refuses others may only be older
# than this logger (training health and pictures came later).
CORE_TYPES = frozenset({"metrics", "layers", "field", "eval", "curve", "status", "output"})
# Servers already told about (once each, not at every batch).
_warned_older: set = set()


class UploadError(Exception):
    """The server rejected a request for good (e.g. a wrong token).
    [records]: which of the events sent it is about, where it says so."""

    def __init__(self, message: str, records: FrozenSet[int] = frozenset()) -> None:
        super().__init__(message)
        self.records = records

    @property
    def about_records(self) -> bool:
        """Whether it refused what was sent, not who sent it: invalid
        values (422) or too much at once (413)."""
        return str(self).startswith(("HTTP 422", "HTTP 413"))


class RetryLater(Exception):
    """The server is unreachable or busy."""


class ApiClient:
    def __init__(self, server: str, token: str, timeout: float = 30) -> None:
        self.server = server.rstrip("/")
        self._token = token
        self._timeout = timeout

    def put_run(self, run_id: str, body: dict, run_key: Optional[str] = None) -> None:
        """[run_key]: the run's key, which the server asks for when a job
        token changes a run that exists."""
        self._request("PUT", f"/api/runs/{run_id}", body, run_key)

    def put_dataset(self, dataset_id: str, body: dict) -> None:
        self._request("PUT", f"/api/datasets/{dataset_id}", body)

    def post_events(self, run_id: str, events: List[dict],
                    run_key: Optional[str] = None) -> Optional[dict]:
        """Sends events; returns the server's reply (e.g. {"stop": true}
        when the run was asked from the app to stop)."""
        reply = self._request("POST", f"/api/runs/{run_id}/events", {"events": events}, run_key)
        return reply if isinstance(reply, dict) else None

    def get_runs(self, status: Optional[str] = None) -> list:
        """The server's runs; with [status], only those (a job token may only
        list queued ones)."""
        return self._request("GET", "/api/runs" + (f"?status={status}" if status else ""))

    def _request(self, method: str, path: str, body: Optional[dict] = None,
                 run_key: Optional[str] = None):
        headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {self._token}",
            "User-Agent": "soliton-logger",
        }
        if run_key:
            headers["X-Run-Key"] = run_key
        try:
            request = urllib.request.Request(
                self.server + path,
                data=None if body is None else dumps(body).encode("utf-8", "replace"),
                method=method,
                headers=headers,
            )
            with urlopen(request, timeout=self._timeout) as response:
                data = response.read()
            if not data:
                return None
            try:
                return json.loads(data)
            except ValueError:
                return None
        except urllib.error.HTTPError as error:
            if error.code in (408, 425, 429) or error.code >= 500:
                raise RetryLater(f"HTTP {error.code}") from error
            try:
                answer = error.read()
            except (OSError, http.client.HTTPException):
                answer = b""
            detail = answer.decode(errors="replace")[:300]
            if error.code == 404:
                raise LookupError(detail) from error
            raise UploadError(f"HTTP {error.code}: {detail}", _refused(answer)) from error
        except (urllib.error.URLError, OSError) as error:  # No network, refused, timeout
            raise RetryLater(str(getattr(error, "reason", error))) from error
        except (http.client.InvalidURL, ValueError) as error:  # E.g. without https://
            raise UploadError(f"can't send to {self.server!r}: {error}") from error
        except http.client.HTTPException as error:  # An answer cut short, or not HTTP.
            raise RetryLater(f"{type(error).__name__}: {error}") from error


def _refused(answer: bytes) -> FrozenSet[int]:
    """The events a 422 answer is about, by their number: it names the place
    of each wrong value, e.g. ["body", "events", 3, "epoch"]."""
    try:
        places = [error["loc"] for error in json.loads(answer)["detail"]]
        return frozenset(place[2] for place in places
                         if place[:2] == ["body", "events"] and isinstance(place[2], int))
    except (ValueError, TypeError, LookupError):
        return frozenset()


class RunFiles:
    """A run's folder: events.jsonl, plus how much of it a server has.

    A disk that is full (or a folder that can't be written) must not stop the
    training: what can't be written is kept in memory, up to MEMORY_BYTES,
    uploaded from there, and written once there is room.

    Places in what was logged are counted in bytes, as if all of it were in
    the file: what is in memory follows the file's end.
    """

    def __init__(self, directory: Path, warn: Callable[[str], None] = lambda _: None) -> None:
        self.directory = directory
        self.events = directory / EVENTS_FILE
        self._state = directory / STATE_FILE
        self._warn = warn
        # Reentrant: a signal's handler may log while its thread is in here.
        self._lock = threading.RLock()
        self._file: Optional[io.FileIO] = None
        self._key: Optional[str] = None
        self._unsaved_key: Optional[str] = None
        self._sent: Optional[Tuple[str, int]] = None  # A server, and what it has.
        # The latest description of the run read for uploading.
        self.described: Optional[dict] = None
        self._tail: Deque[bytes] = deque()  # Not on the disk yet.
        self._tail_bytes = 0
        # Bytes the server had before the disk had room for them: dropped.
        self._ahead = 0
        self._lost = 0  # Records there was no room for in memory either.
        self._retry_at = 0.0
        self._disk_failed = False

    def after_fork(self) -> None:
        """In a forked child: a thread of the parent's may have held the lock,
        and the parent writes what it has in memory."""
        self._lock = threading.RLock()
        self._tail, self._tail_bytes = deque(), 0

    def run_key(self, must_save: bool = False) -> str:
        """The run's key: SOLITON_RUN_KEY if set, else the one kept in its
        folder, else a new one, kept there. With a job token, the server
        lets only requests carrying it change the run, so a leaked job token
        can't touch it; a job continuing the run from this folder has it.
        One that can't be saved is used all the same, unless [must_save]."""
        if self._key is None:
            with self._lock:
                self._key = ((os.environ.get("SOLITON_RUN_KEY") or "").strip()
                             or self._saved_key(must_save))
        return self._key

    def _saved_key(self, must_save: bool) -> str:
        key = secrets.token_urlsafe(32)
        try:
            try:
                saved = (self.directory / KEY_FILE).read_text().strip()
                if saved:
                    return saved
            except FileNotFoundError:
                pass
            self._save_key(key)
        except (OSError, ValueError):
            if must_save:
                raise
            self._unsaved_key = key
        return key

    def _save_key(self, key: str) -> None:
        private_dir(self.directory)
        with open_private(self.directory / KEY_FILE, "w") as file:
            file.write(key + "\n")

    # Writing --------------------------------------------------------------

    def append(self, record: dict) -> None:
        data = (dumps(record) + "\n").encode("utf-8", "replace")
        with self._lock:
            if self._file is not None and not self._tail:
                try:
                    return self._write(data)
                except OSError as error:
                    self._disk_problem(error)
            # The first record, or the disk is full.
            if self._tail_bytes + len(data) > MEMORY_BYTES:
                self._drop_uploaded()
            if (self._tail_bytes + len(data) <= MEMORY_BYTES
                    or record.get("type") == "status"):  # How it ended: always.
                self._tail.append(data)
                self._tail_bytes += len(data)
            else:
                self._lost += 1
            if time.monotonic() >= self._retry_at:
                self._save_tail()

    def _write(self, data: bytes) -> None:
        """All of [data] or, on an error, nothing of it: the file keeps whole
        lines."""
        written = self._file.write(data) or 0
        if written == len(data):
            return
        try:
            while written < len(data):
                written += self._file.write(data[written:]) or 0
        except OSError:
            self._file.truncate(os.fstat(self._file.fileno()).st_size - written)
            raise

    def _save_tail(self) -> None:
        """Writes what is in memory, as far as there is room."""
        try:
            if self._file is None:
                self._open()
            while self._tail:
                self._write(self._tail[0])
                self._tail_bytes -= len(self._tail.popleft())
        except OSError as error:
            self._disk_problem(error)
        else:
            if self._disk_failed:
                self._disk_failed = False
                self._warn(f"{self.directory} can be written again")
                if self._unsaved_key and not (self.directory / KEY_FILE).exists():
                    try:
                        self._save_key(self._unsaved_key)
                    except OSError:
                        pass

    def _open(self) -> None:
        private_dir(self.directory)
        file = open_private(self.events, "ab")
        try:
            size = os.fstat(file.fileno()).st_size
            if size > 0:
                with open(self.events, "rb") as written:
                    written.seek(size - 1)
                    # A job killed while it wrote: don't add to its last line.
                    if written.read(1) != b"\n":
                        file.write(b"\n")
        except OSError:
            file.close()
            raise
        self._file = file

    def _disk_problem(self, error: OSError) -> None:
        self._retry_at = time.monotonic() + _RETRY_DISK_S
        try:
            if self._file is not None:
                self._file.close()
        except OSError:
            pass
        self._file = None  # Opened anew: it may be stale (a network disk).
        if not self._disk_failed:
            self._disk_failed = True
            self._warn(f"can't write to {self.directory} ({error.strerror or error}); keeping "
                       f"new records in memory (up to {MEMORY_BYTES // 1_000_000} MB) until it "
                       "can be written")

    def _drop_uploaded(self) -> None:
        """Makes room in memory: what the server has can go."""
        if self._sent is None:
            return
        sent = self._sent[1] - self._ahead - self._on_disk()
        while self._tail and len(self._tail[0]) <= sent:
            size = len(self._tail.popleft())
            sent -= size
            self._tail_bytes -= size
            self._ahead += size

    def close(self) -> int:
        """Returns how many records are lost: neither saved nor uploaded."""
        with self._lock:
            if self._tail:
                self._save_tail()
            if self._tail:
                self._drop_uploaded()
            if self._file is not None:
                try:
                    self._file.close()
                except OSError:
                    pass
                self._file = None
            return self._lost + len(self._tail)

    # Reading --------------------------------------------------------------

    def _on_disk(self) -> int:
        try:
            return self.events.stat().st_size
        except OSError:
            return 0

    def size(self) -> int:
        """Bytes logged so far."""
        if not self._tail:
            return self._on_disk() + self._ahead
        with self._lock:
            return self._on_disk() + self._ahead + self._tail_bytes

    def uploaded(self, server: str) -> int:
        """Bytes of what was logged that [server] already has."""
        if self._sent is not None and self._sent[0] == server:
            return self._sent[1]
        try:
            state = json.loads(self._state.read_text())
            offset = int(state["offset"]) if state.get("server") == server else 0
        except (OSError, ValueError, TypeError, LookupError, AttributeError):
            return 0
        # Beyond the end: of another file (e.g. an older copy put back).
        return offset if offset <= self._on_disk() else 0

    def set_uploaded(self, server: str, offset: int) -> None:
        self._sent = (server, offset)
        on_disk = offset - self._ahead
        if self._tail:
            on_disk = min(on_disk, self._on_disk())
        temporary = self._state.with_suffix(".tmp")
        try:
            with open_private(temporary, "w") as file:
                file.write(json.dumps({"server": server, "offset": on_disk}))
            os.replace(temporary, self._state)
        except OSError:
            pass  # At worst, `soliton sync` sends some of it again.

    def read_from(self, offset: int) -> Iterator[Tuple[int, Optional[dict]]]:
        """The records after [offset], each with the offset after it; None for
        a line that isn't one (cut short as the job was killed)."""
        for line in self._lines(offset):
            if not line.endswith(b"\n"):
                return  # Still being written.
            offset += len(line)
            try:
                record = json.loads(line)
            except ValueError:
                record = None
            yield offset, record if isinstance(record, dict) else None

    def _lines(self, offset: int) -> Iterator[bytes]:
        ahead, end, tail = self._ahead, None, b""
        if self._tail:
            with self._lock:
                ahead, end, tail = self._ahead, self._on_disk(), b"".join(self._tail)
        place = max(offset - ahead, 0)
        if end is None or place < end:
            with open(self.events, "rb") as file:
                file.seek(place)
                for line in file:
                    yield line
                    place += len(line)
                    if end is not None and place >= end:
                        break  # What is written since is in [tail] too.
        if tail:
            yield from io.BytesIO(tail[max(place - end, 0):])

    def next_output_line(self) -> int:
        """The number after the last line of output saved here: a job that
        continues the run numbers its own from there."""
        start = b'{"type":"output",'
        try:
            with open(self.events, "rb") as file:
                size = end = file.seek(0, os.SEEK_END)
                while end > 0 and size - end < _OUTPUT_SEARCH_BYTES:
                    begin = max(end - 1_000_000, 0)
                    file.seek(begin)
                    # A little more: one may start in this block and end in the next.
                    block = file.read(end - begin + len(start) - 1)
                    found = block.rfind(start)
                    while found >= 0:
                        file.seek(begin + found)
                        try:
                            record = json.loads(file.readline())
                            return int(record["start"]) + len(record["lines"])
                        except (ValueError, TypeError, LookupError):  # Cut short.
                            found = block.rfind(start, 0, found)
                    end = begin
        except OSError:
            pass
        return 0


def upload_pending(files: RunFiles, client: ApiClient, warn: Callable[[str], None],
                   on_reply: Optional[Callable[[dict], None]] = None) -> int:
    """Uploads what the server doesn't have yet. Returns the records sent.
    [on_reply] gets the server's reply to each batch of events.

    Raises RetryLater (try again later) or UploadError (give up).
    """
    offset = files.uploaded(client.server)
    if files.size() <= offset:
        return 0
    # What describes the run: needed to recreate it if the server lost it,
    # even when resuming halfway through the file (whose first record it is).
    run = files.described or next(files.read_from(0), (0, None))[1] or {}
    if run.get("type") != "run":  # Damaged: its folder is named after it.
        run = {"id": files.directory.name, "name": files.directory.name}
    run_id = run["id"]
    key = files.run_key()
    sent = damaged = 0
    batch: List[dict] = []
    batch_bytes = 0
    batch_end = end = offset

    def send_batch() -> None:
        nonlocal batch, batch_bytes, sent
        if not batch:
            return
        try:
            replies, skipped = _post(client, run_id, batch, key)
        except LookupError:
            # The server doesn't know the run (e.g. it was deleted): recreate it.
            client.put_run(run_id, _run_body(run), key)
            replies, skipped = _post(client, run_id, batch, key)
        if skipped:
            _report_skipped(client.server, skipped, warn)
        if on_reply is not None:
            for reply in replies:
                if reply:
                    on_reply(reply)
        sent += len(batch) - sum(len(records) for records, _ in skipped)
        files.set_uploaded(client.server, batch_end)
        batch, batch_bytes = [], 0

    for after, record in files.read_from(offset):
        size, end = after - end, after
        if record is None:
            damaged += 1
        elif record.get("type") == "run":  # First record, or a resumed run.
            send_batch()
            run = files.described = record
            try:
                client.put_run(run_id, _run_body(run), key)
            except UploadError as error:
                if not error.about_records:
                    raise
                warn(f"the server rejected the run's description: {error}")
                client.put_run(run_id, {"name": run.get("name") or run_id}, key)
            sent += 1
            files.set_uploaded(client.server, end)
        else:
            batch.append(record)
            batch_bytes += size
            batch_end = end
            if len(batch) >= _BATCH_EVENTS or batch_bytes >= _BATCH_BYTES:
                send_batch()
    send_batch()
    if damaged:
        warn(f"skipped {damaged:,} damaged line{'s' if damaged > 1 else ''} in {files.events} "
             "(cut short, e.g. by a job killed while it wrote)")
        files.set_uploaded(client.server, end)
    return sent


# Records the server refused, and why.
_Skipped = List[Tuple[List[dict], UploadError]]


def _post(client: ApiClient, run_id: str, batch: List[dict],
          key: str) -> Tuple[List[Optional[dict]], _Skipped]:
    """Sends [batch], in order. What the server refuses doesn't cost the
    rest: it goes again without the records the server names or, if it names
    none, in halves, until those it refuses are alone. Returns the server's
    replies, and what was skipped."""
    replies: List[Optional[dict]] = []
    skipped: _Skipped = []

    def send(events: List[dict], splits: int) -> int:
        """Returns how many more [splits] are allowed."""
        try:
            replies.append(client.post_events(run_id, events, key))
            return splits
        except UploadError as error:
            if not error.about_records:
                raise
            refusal = error
        named = refusal.records
        if named and splits > 0:
            skipped.append(([e for i, e in enumerate(events) if i in named], refusal))
            rest = [e for i, e in enumerate(events) if i not in named]
            return send(rest, splits - 1) if rest else splits
        if len(events) > 1 and splits > 0:
            middle = len(events) // 2
            return send(events[middle:], send(events[:middle], splits - 1))
        if len(events) > 1 and events[-1].get("type") == "status":
            events, last = events[:-1], events[-1:]  # How the run ended: always tried.
            send(last, 0)
        skipped.append((events, refusal))
        return splits

    send(batch, _SPLITS)
    return replies, skipped


def _report_skipped(server: str, skipped: _Skipped, warn: Callable[[str], None]) -> None:
    newer: set = set()
    refused, why = 0, None
    for records, error in skipped:
        types = {str(r.get("type")) for r in records}
        # A server that names records says when it is their type.
        if types.isdisjoint(CORE_TYPES) and (not error.records or "union_tag" in str(error)):
            newer |= types
        else:
            refused, why = refused + len(records), why or error
    if refused:
        warn(f"skipped {refused:,} record{'s' if refused > 1 else ''} the server rejected: {why}")
    if newer and server not in _warned_older:
        _warned_older.add(server)
        warn(f"the server is older than this logger: it doesn't take {', '.join(sorted(newer))} "
             "records, so those are skipped (the run's metrics still go). Update the server to "
             "keep them.")


def _run_body(record: dict) -> dict:
    return {k: v for k, v in record.items() if k not in ("type", "id")}


class Uploader(threading.Thread):
    """Uploads a run's new records every few seconds, in the background."""

    def __init__(
        self,
        files: RunFiles,
        client: ApiClient,
        warn: Callable[[str], None],
        interval: float = 2.0,
        on_reply: Optional[Callable[[dict], None]] = None,
    ) -> None:
        super().__init__(name="soliton-uploader", daemon=True)
        self._files = files
        self._client = client
        self._warn = warn
        self._on_reply = on_reply
        self._interval = interval
        self._wake = threading.Event()
        self._stopping = threading.Event()
        self._idle = threading.Condition()
        self._failed: Optional[str] = None
        self._reported_offline = False

    @property
    def gave_up(self) -> Optional[str]:
        return self._failed

    def pending_bytes(self) -> int:
        return max(0, self._files.size() - self._files.uploaded(self._client.server))

    def run(self) -> None:
        delay = self._interval
        while not self._stopping.is_set():
            self._wake.wait(delay)
            self._wake.clear()
            try:
                upload_pending(self._files, self._client, self._warn, self._on_reply)
                delay = self._interval
                if self._reported_offline:
                    self._warn("connection to the server is back; uploading")
                    self._reported_offline = False
            except UploadError as error:
                self._failed = str(error)
                self._warn(f"upload stopped: {error}. The run is saved locally; upload it "
                           "later with `soliton sync`.")
                return
            except Exception as error:  # Whatever it is, uploading goes on after it.
                if not self._reported_offline:
                    self._warn(f"server unreachable ({error}); saving locally and retrying"
                               if isinstance(error, RetryLater) else
                               f"upload failed ({type(error).__name__}: {error}); saving locally "
                               "and retrying")
                    self._reported_offline = True
                delay = min(max(delay * 2, self._interval), 60)
            finally:
                with self._idle:
                    self._idle.notify_all()

    def flush(self, timeout: float) -> bool:
        """Uploads everything now. False if that didn't finish in time."""
        deadline = time.monotonic() + timeout
        while self.pending_bytes() > 0 and self._failed is None and self.is_alive():
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return False
            self._wake.set()
            with self._idle:
                self._idle.wait(min(remaining, 1.0))
        return self.pending_bytes() == 0

    def stop(self) -> None:
        self._stopping.set()
        self._wake.set()
