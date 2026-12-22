"""Reading and writing runs. Every response matches the app's `fromJson`.

All writes are idempotent: the logger may resend a batch (after a timeout,
or when `soliton sync` uploads a saved run), and points are keyed by
(run, metric, step), so a resent point replaces itself.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import logging
import math
import os
from collections import defaultdict
from collections.abc import Callable, Iterator, Sequence
from contextlib import contextmanager
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone

from sqlalchemy import Text, cast, delete, func, select, text, update
from sqlalchemy.exc import DBAPIError
from sqlalchemy.orm import Session, sessionmaker

from .db import (
    Base,
    BoardCardRow,
    RunAgentNoteRow,
    DatasetRow,
    DatasetUseRow,
    FieldRow,
    ImageRow,
    LayerPointRow,
    LayerRow,
    MetricPointRow,
    RunHealthRow,
    RunItemRow,
    RunJobRow,
    RunKeyRow,
    RunNotesRow,
    RunOutputRow,
    RunResumeRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
    RunSystemRow,
    RunThinRow,
    ServerSettingRow,
)
from .floats import decode_float, downsample, encode_float, from_columns, sample_indices, to_columns
from .schemas import (
    BoardCardIn,
    CurveEvent,
    DatasetIn,
    EvalEvent,
    FieldEvent,
    HealthEvent,
    ImageEvent,
    LayersEvent,
    MetricsEvent,
    OUTPUT_KEPT,
    OutputEvent,
    RunIn,
    RunNotesIn,
    StatusEvent,
)
from .series import Series, SeriesCache

TRAIN_LOSS = "train/loss"
SIM_TIME = "sim/t"  # A simulation's simulated time, logged as a metric.
_CHUNK = 500  # Rows per INSERT statement.
# How long a compact waits to lock each PostgreSQL table before skipping it.
COMPACT_LOCK_WAIT = "15s"
# A job that waited at least this long in the queue gets a "job-started"
# alert (one queued with `soliton sbatch` always does).
QUEUE_WAIT_ALERT = timedelta(minutes=10)
# Alerts only for what just happened, not for a run uploaded later
# (`soliton sync`).
RECENT = timedelta(minutes=15)
# At most one "health" alert per run and kind in this time: the logger sends
# each kind once per job, but a writer that sent one per step would push a
# notification per step.
HEALTH_ALERT_GAP = timedelta(hours=1)
HEALTH_SHOWN = 10  # The latest problems in a run's description.
# Thinning (Store.thin_run): points kept per curve, as many as the app's
# charts show, so a thinned run looks the same in the app.
THIN_POINTS = 1000
# Rough bytes per stored row, index included (measured on SQLite), for the
# storage report's estimates.
METRIC_POINT_BYTES = 100
ROW_BYTES = 60


class RunNotFound(Exception):
    pass


class RunNotLive(Exception):
    """Only a live run can be asked to stop."""


class RunNotEnded(Exception):
    """Only a run that has ended (finished or crashed) can be thinned."""


class NumberTooLarge(Exception):
    """A step or the like that the database has no room for."""


class RunKeyRefused(Exception):
    """A job-token request without the run's key."""


RUN_KEY_REFUSED = (
    "This run belongs to the process that started it: with the job token, a "
    "request must carry its run key (the logger keeps it in the run's folder, "
    "soliton-runs/<id>/key, or reads SOLITON_RUN_KEY). Continue it from that "
    "folder, or with the main token."
)


def run_key_hash(key: str) -> str:
    """SHA-256 of a long random key."""
    return hashlib.sha256(key.encode()).hexdigest()


class DatasetNotFound(Exception):
    pass


class CardNotFound(Exception):
    pass


class SuggestionNotFound(Exception):
    pass


class ImageNotFound(Exception):
    """The run exists, but has no such image (at that step)."""


class FieldNotFound(Exception):
    """The run exists, but has no such field (at that step)."""


@dataclass(frozen=True)
class Change:
    """Something that happened to a run, for live updates and notifications.

    [event] is "created", "updated", "finished", "crashed", "revived" (data
    arrived again after a lost contact) or "deleted"; for alerts only,
    "time-limit", "health" (a training problem, see HealthEvent) and
    "job-started" (its Slurm job left the queue).
    """

    run_id: str
    name: str
    event: str
    status: str
    message: str | None = None
    current_step: int = 0
    total_steps: int = 0
    # False: nothing to alert about (e.g. a queued job you cancelled yourself).
    notify: bool = True

    def to_json(self) -> dict:
        return {
            **({} if self.notify else {"notify": False}),
            "type": "run",
            "event": self.event,
            "runId": self.run_id,
            "name": self.name,
            "status": self.status,
            "statusMessage": self.message,
            "currentStep": self.current_step,
            "totalSteps": self.total_steps,
        }


def utcnow() -> datetime:
    return datetime.now(timezone.utc)


def iso(value: datetime | None) -> str | None:
    if value is None:
        return None
    return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


log = logging.getLogger(__name__)

# About how much space PostgreSQL holds on to inside Soliton's tables
# (deleted and thinned rows leave room it reuses but doesn't give back,
# which hosts like Heroku still count): each table, index and TOAST table's
# size against what its rows need, from the planner's statistics (row
# counts, column widths) so nothing is scanned. Leans low: an index or a
# table that was just rewritten counts as full.
_POSTGRES_FREE = """
WITH tbl AS (
  SELECT c.oid, c.relname, c.reltuples, c.reltoastrelid, pg_relation_size(c.oid) AS bytes
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind = 'r' AND n.nspname = current_schema() AND c.reltuples >= 0
    AND c.relname = ANY (:tables)
),
heap AS (
  SELECT t.bytes, t.reltuples * (ceil((24 + sum(coalesce(s.avg_width, 8))) / 8.0) * 8 + 4)
                  / 0.9 AS needed
  FROM tbl t
  JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum > 0 AND NOT a.attisdropped
  LEFT JOIN pg_stats s ON s.schemaname = current_schema() AND s.tablename = t.relname
                      AND s.attname = a.attname
  GROUP BY t.oid, t.bytes, t.reltuples
),
idx AS (
  SELECT pg_relation_size(ic.oid) AS bytes,
         ic.reltuples * (ceil((8 + sum(coalesce(s.avg_width, 8))) / 8.0) * 8 + 4) / 0.7 AS needed
  FROM tbl t
  JOIN pg_index i ON i.indrelid = t.oid AND NOT (0 = ANY (i.indkey))
  JOIN pg_class ic ON ic.oid = i.indexrelid AND ic.reltuples >= 0
  JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = ANY (i.indkey)
  LEFT JOIN pg_stats s ON s.schemaname = current_schema() AND s.tablename = t.relname
                      AND s.attname = a.attname
  GROUP BY ic.oid, ic.reltuples
),
toast AS (
  -- Large values (field snapshots, pictures) go in chunks, four to a page.
  SELECT pg_relation_size(tc.oid) AS bytes, tc.reltuples / 4 * 8192 / 0.95 AS needed
  FROM tbl t JOIN pg_class tc ON tc.oid = t.reltoastrelid AND tc.reltuples >= 0
)
SELECT coalesce(sum(greatest(bytes - needed, 0)), 0)::bigint
FROM (SELECT bytes, needed FROM heap UNION ALL SELECT bytes, needed FROM idx
      UNION ALL SELECT bytes, needed FROM toast) parts
"""


def _change(row: RunRow, event: str) -> Change:
    return Change(
        run_id=row.id,
        name=row.name,
        event=event,
        status=row.status,
        message=row.status_message,
        current_step=row.current_step,
        total_steps=row.total_steps,
    )


def _upsert(session: Session, table, rows: list[dict], keys: Sequence[str]) -> None:
    """INSERT ... ON CONFLICT (keys) DO UPDATE, on SQLite or PostgreSQL. Of
    rows with the same keys, the last one counts: PostgreSQL refuses to update
    a row twice in one statement."""
    if not rows:
        return
    rows = list({tuple(row[key] for key in keys): row for row in rows}.values())
    dialect = session.get_bind().dialect.name
    if dialect == "postgresql":
        from sqlalchemy.dialects.postgresql import insert
    else:
        from sqlalchemy.dialects.sqlite import insert
    for start in range(0, len(rows), _CHUNK):
        stmt = insert(table).values(rows[start : start + _CHUNK])
        updates = {c: stmt.excluded[c] for c in rows[0] if c not in keys}
        session.execute(stmt.on_conflict_do_update(index_elements=list(keys), set_=updates))


def _series(name: str, series: Series, max_points: int) -> dict:
    steps, values = series.steps, series.values
    finite = series.finite()
    return {
        "name": name,
        "points": [{"step": steps[i], "value": encode_float(values[i])}
                   for i in sample_indices(values, max_points)],
        # Over every point: downsampling keeps each bucket's extremes, so the
        # points' own mean leans toward (min + max) / 2.
        "mean": sum(finite) / len(finite) if finite else None,
    }


def _field_row(run_id: str, event: FieldEvent) -> dict:
    return {
        "run_id": run_id,
        "name": event.name,
        "step": event.step,
        "meta": {
            "kind": event.kind,
            "shape": list(event.shape),
            "originalShape": list(event.originalShape or event.shape),
            "frames": event.frames,
            "times": None if event.times is None else [encode_float(t) for t in event.times],
            "min": encode_float(event.min),
            "max": encode_float(event.max),
            "stats": {k: encode_float(v) for k, v in event.stats.items()},
            "frameStats": {
                k: [encode_float(v) for v in values] for k, values in event.frameStats.items()
            },
            "layer": event.layer,
            "position": event.position,
            "reduction": event.reduction,
            "layerShape": event.layerShape,
            "sample": event.sample,
            "worstOf": event.worstOf,
            "extent": None if event.extent is None else [
                [encode_float(a), encode_float(b)] for a, b in event.extent
            ],
            "axes": event.axes,
            "spectrum": None if event.spectrum is None else {
                "k": [encode_float(v) for v in event.spectrum.k],
                "prediction": [encode_float(v) for v in event.spectrum.prediction],
                "target": None if event.spectrum.target is None
                else [encode_float(v) for v in event.spectrum.target],
            },
        },
        "prediction": event.prediction,
        "target": event.target,
    }


def _item_row(run_id: str, event) -> dict:
    """An eval or curve, as the app reads it (non-finite numbers as strings)."""
    data = event.model_dump(exclude={"type", "step", "epoch", "time", "name"})
    return {"run_id": run_id, "type": event.type, "name": event.name, "step": event.step,
            "data": _encode_floats(data)}


def _encode_floats(value):
    if isinstance(value, float):
        return encode_float(value)
    if isinstance(value, dict):
        return {k: _encode_floats(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_encode_floats(v) for v in value]
    return value


def _default_architecture(name: str) -> dict:
    return {"name": name, "type": "Model", "ownParameters": 0, "children": []}


def _set_output_aside(session: Session, run_id: str) -> None:
    """Numbers the lines kept of a run's output below zero, as a new process
    takes the run over: its logger may count from 0 again (one that starts in
    another folder), and its lines come after these, not in their place."""
    kept = session.execute(
        select(RunOutputRow.number, RunOutputRow.line)
        .where(RunOutputRow.run_id == run_id).order_by(RunOutputRow.number)).all()
    if not kept:
        return
    session.execute(delete(RunOutputRow).where(RunOutputRow.run_id == run_id))
    _upsert(session, RunOutputRow,
            [{"run_id": run_id, "number": i - len(kept), "line": line}
             for i, (_, line) in enumerate(kept)], ("run_id", "number"))


def _brief_model(tree: object) -> object:
    """A model for the runs list: its class and parameters, without its
    network diagram and with all its layers as one. The list is every run, so
    it would be mostly layers, which only a run's own page shows. (One layer
    is left to tell it from a model whose layers weren't recorded.)"""
    if not isinstance(tree, dict):
        return tree
    brief = {key: value for key, value in tree.items() if key not in ("flow", "input")}
    if tree.get("children"):
        inside, layers = 0, list(tree["children"])
        while layers:
            layer = layers.pop()
            if isinstance(layer, dict):
                own = layer.get("ownParameters")
                inside += int(own) if isinstance(own, (int, float)) and math.isfinite(own) else 0
                layers.extend(layer.get("children") or [])
        brief["children"] = [{"name": "", "type": "", "ownParameters": inside, "children": []}]
    return brief


def _aware(moment: datetime) -> datetime:
    """[moment] in UTC: SQLite hands back stored times without a time zone."""
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


# A run quiet for this long after its Slurm job's time limit was stopped by it.
TIME_LIMIT_GRACE = timedelta(minutes=1)

# Warn that a run won't finish before its time limit only once its pace is
# worth trusting (past start-up: data loading, compiling), and only when
# it misses the limit by more than a rounding error.
PACE_AFTER = timedelta(minutes=10)
PACE_AFTER_PROGRESS = 0.02
TIME_LIMIT_MARGIN = timedelta(minutes=5)


def format_span(span: timedelta) -> str:
    """"3h 40m", "45m", "2d 4h": for messages."""
    minutes = max(0, round(span.total_seconds() / 60))
    days, minutes = divmod(minutes, 24 * 60)
    hours, minutes = divmod(minutes, 60)
    if days:
        return f"{days}d {hours}h" if hours else f"{days}d"
    if hours:
        return f"{hours}h {minutes}m" if minutes else f"{hours}h"
    return f"{minutes}m"


def _slurm(system: RunSystemRow | None) -> dict:
    """The Slurm job the logger described (`system.slurm`), or {}."""
    return _slurm_of(system.info if system is not None else None)


# Which Slurm job a run is: `soliton queue` may not change these without the
# run's key.
_SLURM_IDENTITY = frozenset({"jobId", "arrayJobId", "arrayTaskId", "cluster"})


def _slurm_of(system: object) -> dict:
    """`slurm` of a system description, or {}."""
    slurm = system.get("slurm") if isinstance(system, dict) else None
    return slurm if isinstance(slurm, dict) else {}


def _links_to(link: object, run_id: str) -> bool:
    """Whether a board card's link points at [run_id] on this server."""
    return (isinstance(link, dict) and link.get("kind") == "run" and link.get("id") == run_id
            and not link.get("server"))


def _parse_time(text: object) -> datetime | None:
    """"2026-11-14T18:32:22Z" as an aware datetime, or None."""
    if not isinstance(text, str):
        return None
    try:
        moment = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


class Store:
    def __init__(self, sessions: sessionmaker, clock: Callable[[], datetime] = utcnow):
        self._sessions = sessions
        self._clock = clock
        # The largest number an INTEGER column holds.
        sqlite = sessions.kw["bind"].dialect.name == "sqlite"
        self._largest = 2**63 - 1 if sqlite else 2**31 - 1
        # run id -> the start its logger gave, where that was after the time
        # here (a fast clock): the same start again isn't a new process.
        self._fast_starts: dict[str, datetime] = {}
        # (run id, time limit) already warned about, so each job warns once.
        # Kept in memory: after a restart a run may warn once more.
        self._time_limit_warned: set[tuple[str, str]] = set()
        # (run id, kind) -> when its last "health" alert went (HEALTH_ALERT_GAP).
        self._health_alerted: dict[tuple[str, str], datetime] = {}
        # Every write of metric points must be announced to it (`changed`),
        # after its commit.
        self._curves = SeriesCache()

    # Runs -----------------------------------------------------------------

    def put_run(self, run_id: str, body: RunIn, writer: str = "main",
                run_key: str | None = None) -> tuple[dict, list[Change]]:
        """Creates the run, or updates its description if it exists.

        [writer] is "main" or "job" (the token used); [run_key] the key the
        logger made for the run (see _check_writer): kept, hashed, when the
        run is created. Raises RunKeyRefused.

        With `queued` (from `soliton sbatch` and `soliton queue`), a Slurm job
        still waiting to start. When it starts, its logger's description
        turns it live: the same run (`soliton sbatch --id`), or a new one
        that takes over from it (matched by Slurm job id)."""
        now = self._clock()
        changes: list[Change] = []
        with self._sessions.begin() as session:
            row = session.get(RunRow, run_id)
            new_job = False
            if row is None and body.updateOnly:
                raise RunNotFound(run_id)
            keyless = False
            if row is not None:
                # `soliton queue` refreshing what Slurm says of a waiting job
                # knows no run keys; that is all it can change.
                refresh = body.queued and row.status == "queued"
                keyless = self._check_writer(session, row, writer, run_key, queue_refresh=refresh)
            if row is not None and body.queued:
                return self._requeue(session, row, body, now, slurm_only=keyless)
            event = "updated"
            if row is None:
                started = min(body.startedAt or now, now)
                row = RunRow(
                    id=run_id,
                    status="queued" if body.queued else "live",
                    lost_contact=False,
                    started_at=started,
                    last_seen_at=now,
                    current_step=0,
                    current_epoch=0,
                )
                session.add(row)
                event = "created"
            elif row.status == "queued":
                # Its job has started.
                row.status, row.status_message, row.ended_at = "live", None, None
                row.started_at = min(body.startedAt or now, now)
                row.last_seen_at = now
                event = "started"
                self._mark_resume(session, row)
            else:
                if body.startedAt is not None:
                    # A new process continuing a run that had ended (a job
                    # restarted from a checkpoint, `init(id=...)`): live again.
                    # Re-sending the run as it was (`soliton sync`) carries its
                    # original start, from before it ended, and changes nothing.
                    restarted = min(body.startedAt, now)
                    ended = row.ended_at
                    if self._fast_starts.get(run_id) == body.startedAt:
                        restarted = row.started_at  # The same process, its clock ahead of ours.
                    if row.status != "live" and ended is not None and _aware(restarted) > _aware(ended):
                        row.status, row.status_message, row.ended_at = "live", None, None
                        row.lost_contact = False
                        row.last_seen_at = now
                        event = "revived"
                        self._mark_resume(session, row)
                    elif row.status == "live" and _aware(restarted) > _aware(row.started_at):
                        # A new process took over a run that never said it
                        # ended (killed outright, before the server noticed).
                        self._end_job(session, row, now, "Ended without a word: a new job took over")
                        self._mark_resume(session, row)
                        new_job = True
                    # Never back: an earlier process's description sent again
                    # (`soliton sync`) isn't the one that runs now.
                    row.started_at = max(_aware(restarted), _aware(row.started_at))
            if body.startedAt is not None and body.startedAt > now:
                self._fast_starts[run_id] = body.startedAt
            row.name = body.name
            row.project = body.project
            row.host = body.host
            row.total_steps = min(body.totalSteps, self._largest)
            row.total_epochs = min(body.totalEpochs, self._largest)
            row.hyperparameters = dict(body.hyperparameters)
            row.architecture = body.architecture or _default_architecture(body.name)
            if body.system is not None:
                system = session.get(RunSystemRow, run_id)
                if system is None:
                    session.add(RunSystemRow(run_id=run_id, info=body.system))
                else:
                    system.info = body.system
            if body.simulation is not None:
                info = body.simulation.model_dump(exclude_none=True)
                simulation = session.get(RunSimulationRow, run_id)
                if simulation is None:
                    session.add(RunSimulationRow(run_id=run_id, info=info))
                else:  # Resent: keep whether it diverged.
                    simulation.info = {**info, **{k: v for k, v in simulation.info.items()
                                                  if k == "diverged"}}
            if body.datasets is not None:
                session.execute(delete(DatasetUseRow).where(DatasetUseRow.run_id == run_id))
                session.flush()
                for dataset_id in dict.fromkeys(body.datasets):
                    session.add(DatasetUseRow(run_id=run_id, dataset_id=dataset_id))
            if (body.tags or body.notes) and session.get(RunNotesRow, run_id) is None:
                session.add(RunNotesRow(run_id=run_id, tags=list(body.tags), notes=body.notes,
                                        updated_at=now))
            session.flush()
            if event == "created" and run_key:
                session.add(RunKeyRow(run_id=run_id, key_hash=run_key_hash(run_key)))
            started_job = (event in ("created", "started", "revived") and not body.queued) or new_job
            if started_job:
                self._start_job(session, row, body.system)
            if started_job:
                changes = self._take_over_queued(session, run_id, body.system, writer)
                was_queued = event == "started" or any(c.event == "deleted" for c in changes)
                alert = self._job_started(session, row, was_queued, now)
                if alert is not None:
                    changes.append(alert)
            return self._run_json(session, row), [_change(row, event), *changes]

    @staticmethod
    def _job_started(session: Session, row: RunRow, was_queued: bool,
                     now: datetime) -> Change | None:
        """A "job-started" alert when [row]'s new job had waited in the queue:
        queued with `soliton sbatch` ([was_queued]), or for at least
        QUEUE_WAIT_ALERT by Slurm's submit time. Not for a job that started
        long ago (a run uploaded later)."""
        job = session.scalars(
            select(RunJobRow).where(RunJobRow.run_id == row.id).order_by(RunJobRow.seq.desc())
        ).first()
        if job is None or _aware(now) - _aware(job.started_at) > RECENT:
            return None
        wait = (_aware(job.started_at) - _aware(job.submitted_at)
                if job.submitted_at is not None else None)
        if not was_queued and (wait is None or wait < QUEUE_WAIT_ALERT):
            return None
        message = (f"Started after {_duration(wait)} in the queue."
                   if wait is not None and wait >= timedelta(minutes=1) else "Its job started.")
        return replace(_change(row, "job-started"), message=message)

    def request_stop(self, run_id: str) -> tuple[dict, Change]:
        """Asks a live run to stop (from the app): its logger hears of it on
        its next upload. Raises RunNotLive for a run that isn't live."""
        with self._sessions.begin() as session:
            row = self._find(session, run_id)
            if row.status != "live":
                raise RunNotLive(run_id)
            if session.get(RunStopRow, run_id) is None:
                session.add(RunStopRow(run_id=run_id, requested_at=self._clock()))
            session.flush()
            return self._run_json(session, row), _change(row, "updated")

    def stop_requested(self, run_id: str) -> bool:
        with self._sessions() as session:
            return session.get(RunStopRow, run_id) is not None

    @staticmethod
    def _check_writer(session: Session, row: RunRow, writer: str, run_key: str | None,
                      queue_refresh: bool = False) -> bool:
        """With the job token, a run may only be changed with its key.

        A run without a stored key (logged before keys, or by an older
        logger) may be, while it is queued or live (its process still
        running), and the first key sent becomes its key. The main token
        may change any run; a key it sends is kept for a run without one.

        [queue_refresh]: `soliton queue` updating or ending a queued run. A
        placeholder from `soliton sbatch` has no key, so the job token may
        do that without one; a queued run that has a key (`sbatch --id`)
        still needs it. Returns True for such a refresh of a run without a
        key (one sent with it isn't kept: anyone could send one), which may
        only change what Slurm says of the job (see _requeue).
        Raises RunKeyRefused."""
        stored = session.get(RunKeyRow, row.id)
        if writer != "job":
            if stored is None and run_key:
                session.add(RunKeyRow(run_id=row.id, key_hash=run_key_hash(run_key)))
            return False
        if stored is not None:
            if not run_key or not hmac.compare_digest(run_key_hash(run_key), stored.key_hash):
                raise RunKeyRefused(row.id)
            return False
        if queue_refresh:
            return True
        # One that lost contact may be back (an older logger, which has no
        # keys, after a while without network).
        if row.status not in ("queued", "live") and not row.lost_contact:
            raise RunKeyRefused(row.id)
        if run_key:
            session.add(RunKeyRow(run_id=row.id, key_hash=run_key_hash(run_key)))
        return False

    @staticmethod
    def _start_job(session: Session, row: RunRow, system: dict | None) -> None:
        """Records the process (Slurm job) that just started [row]."""
        last = session.scalars(
            select(RunJobRow).where(RunJobRow.run_id == row.id).order_by(RunJobRow.seq.desc())
        ).first()
        if last is not None:
            _set_output_aside(session, row.id)
        slurm = _slurm_of(system)
        session.add(RunJobRow(
            run_id=row.id,
            seq=(last.seq + 1) if last is not None else 1,
            job_id=str(slurm["jobId"])[:64] if slurm.get("jobId") else None,
            submitted_at=_parse_time(slurm.get("submitTime")),
            started_at=_aware(row.started_at),
            start_step=row.current_step,
        ))

    @staticmethod
    def _end_job(session: Session, row: RunRow, now: datetime, message: str | None = None) -> None:
        """Closes [row]'s current job as the run ends (or is taken over)."""
        job = session.scalars(
            select(RunJobRow).where(RunJobRow.run_id == row.id, RunJobRow.ended_at.is_(None))
            .order_by(RunJobRow.seq.desc())
        ).first()
        if job is None:
            return
        job.ended_at = _aware(row.ended_at or row.last_seen_at or now)
        job.status = row.status if message is None else "crashed"
        job.message = message if message is not None else row.status_message
        job.end_step = row.current_step

    @classmethod
    def _mark_resume(cls, session: Session, row: RunRow) -> None:
        """Notes where [row] stands as a new process takes it over (and
        forgets a stop asked of an earlier one)."""
        session.execute(delete(RunStopRow).where(RunStopRow.run_id == row.id))
        resume = session.get(RunResumeRow, row.id)
        if resume is None:
            resume = RunResumeRow(run_id=row.id)
            session.add(resume)
        resume.step = row.current_step
        resume.sim_time = cls._sim_time(session, row.id)

    @staticmethod
    def _sim_time(session: Session, run_id: str) -> float | None:
        """A simulation's latest simulated time (finite), or None."""
        values = session.execute(
            select(MetricPointRow.value, MetricPointRow.code)
            .where(MetricPointRow.run_id == run_id, MetricPointRow.name == SIM_TIME)
            .order_by(MetricPointRow.step.desc())
            .limit(1)
        ).first()
        time = None if values is None else from_columns(*values)
        return time if time is not None and math.isfinite(time) else None

    def _requeue(self, session: Session, row: RunRow, body: RunIn,
                 now: datetime, slurm_only: bool = False) -> tuple[dict, list[Change]]:
        """A queued description for a run that exists: what Slurm now says of
        a waiting job (`soliton queue`), or a job continuing an ended run
        (`soliton sbatch --id`). Only its job changes: the description it
        logged stays. A run that has started stays as it is.

        [slurm_only] (the job token refreshing a placeholder without a key):
        only the job's state changes (reason, expected start...), not which
        job it is, its host or anything else, so a leaked job token can't
        point a placeholder at another job."""
        if row.status == "live":
            return self._run_json(session, row), []
        if slurm_only:
            system = session.get(RunSystemRow, row.id)
            if system is not None:
                old = _slurm(system)
                fresh = {key: value for key, value in _slurm_of(body.system).items()
                         if key not in _SLURM_IDENTITY}
                system.info = {**system.info, "slurm": {**old, **fresh}}
            session.flush()
            return self._run_json(session, row), [_change(row, "updated")]
        if row.status != "queued":
            row.status, row.status_message, row.ended_at = "queued", None, None
            row.lost_contact = False
            row.started_at = min(body.startedAt or now, now)
            row.last_seen_at = now
        if body.system is not None:
            system = session.get(RunSystemRow, row.id)
            if system is None:
                session.add(RunSystemRow(run_id=row.id, info=body.system))
            elif row.current_step == 0:
                system.info = body.system
            else:  # Keep the machine it last ran on; the job is the new one.
                system.info = {**system.info, "slurm": _slurm_of(body.system)}
        session.flush()
        return self._run_json(session, row), [_change(row, "updated")]

    def _take_over_queued(self, session: Session, run_id: str,
                          system: dict | None, writer: str = "main") -> list[Change]:
        """Deletes the queued placeholders (`soliton sbatch`) of the Slurm job
        a new run started in: the run takes their place, with the tags and
        note written on them while the job waited, and the board cards that
        linked to them. Never a queued run that ran before (one that
        `soliton sbatch --id` continues): it holds what it logged. With the
        job token, neither one that has a key of its own."""
        slurm = _slurm_of(system)
        jobs = {str(slurm[key]) for key in ("jobId", "arrayJobId") if slurm.get(key)}
        if not jobs:
            return []
        changes = []
        for queued in session.scalars(select(RunRow).where(RunRow.status == "queued")).all():
            theirs = _slurm(session.get(RunSystemRow, queued.id))
            if queued.id == run_id or str(theirs.get("jobId")) not in jobs:
                continue
            if theirs.get("cluster") and slurm.get("cluster") and theirs["cluster"] != slurm["cluster"]:
                continue
            if writer == "job" and session.get(RunKeyRow, queued.id) is not None:
                continue
            if queued.current_step > 0 or session.scalars(select(RunJobRow.seq).where(
                    RunJobRow.run_id == queued.id).limit(1)).first() is not None:
                continue
            changes.append(_change(queued, "deleted"))
            self._carry_notes(session, queued.id, run_id)
            self._relink_board(session, queued.id, run_id)
            for table in (RunNotesRow, RunSystemRow, RunSimulationRow, DatasetUseRow, RunKeyRow):
                session.execute(delete(table).where(table.run_id == queued.id))
            session.delete(queued)
        return changes

    @staticmethod
    def _carry_notes(session: Session, old_id: str, new_id: str) -> None:
        """Moves the tags and note of [old_id] (a queued placeholder) to
        [new_id], the run taking its place. If the run brought tags or a note
        of its own (from its logger), the tags are pooled and the notes kept
        both, the one written while it waited first."""
        old = session.get(RunNotesRow, old_id)
        if old is None or (not old.tags and not old.notes):
            return
        new = session.get(RunNotesRow, new_id)
        if new is None:
            session.add(RunNotesRow(run_id=new_id, tags=list(old.tags), notes=old.notes,
                                    updated_at=old.updated_at))
            return
        new.tags = list(dict.fromkeys([*old.tags, *new.tags]))
        new.notes = "\n\n".join(note for note in (old.notes, new.notes) if note)
        new.updated_at = max(_aware(old.updated_at), _aware(new.updated_at))

    @staticmethod
    def _relink_board(session: Session, old_id: str, new_id: str) -> None:
        """Points this server's board cards that link to [old_id] at
        [new_id] instead."""
        for card in session.scalars(select(BoardCardRow)).all():
            links = (card.info or {}).get("links") or []
            if not any(_links_to(link, old_id) for link in links):
                continue
            moved = [{**link, "id": new_id} if _links_to(link, old_id) else link for link in links]
            # A new dict, so SQLAlchemy sees the JSON column change.
            card.info = {**card.info, "links": list({(l["kind"], l["id"], l.get("server", "")): l
                                                     for l in moved}.values())}

    def update_notes(self, run_id: str, body: RunNotesIn) -> tuple[dict, Change]:
        """Sets a run's tags and/or note (from the app)."""
        with self._sessions.begin() as session:
            row = self._find(session, run_id)
            notes = session.get(RunNotesRow, run_id)
            if notes is None:
                notes = RunNotesRow(run_id=run_id, tags=[], notes="")
                session.add(notes)
            if body.tags is not None:
                notes.tags = list(body.tags)
            if body.notes is not None:
                notes.notes = body.notes
            notes.updated_at = self._clock()
            session.flush()
            return self._run_json(session, row), _change(row, "updated")

    def list_runs(self, status: str | None = None) -> list[dict]:
        """Every run, newest first; only those with [status] if given."""
        with self._sessions() as session:
            query = select(RunRow).order_by(RunRow.started_at.desc())
            if status is not None:
                query = query.where(RunRow.status == status)
            return self._runs_json(session, session.scalars(query).all(), brief=True)

    # Server settings -------------------------------------------------------

    def setting(self, key: str) -> str | None:
        with self._sessions() as session:
            row = session.get(ServerSettingRow, key)
            return None if row is None else row.value

    def set_setting(self, key: str, value: str | None) -> None:
        """Saves [value] under [key]; None removes it."""
        with self._sessions.begin() as session:
            row = session.get(ServerSettingRow, key)
            if value is None:
                if row is not None:
                    session.delete(row)
            elif row is None:
                session.add(ServerSettingRow(key=key, value=value))
            else:
                row.value = value

    def get_run(self, run_id: str) -> dict:
        with self._sessions() as session:
            return self._run_json(session, self._find(session, run_id))

    def output(self, run_id: str) -> dict:
        """The latest lines the run's script printed, and how many it
        printed in all (older lines aren't kept)."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(RunOutputRow.number, RunOutputRow.line)
                .where(RunOutputRow.run_id == run_id)
                .order_by(RunOutputRow.number)
            ).all()
            return {
                "lines": [line for _, line in rows],
                # Lines of an earlier job count below zero (_set_output_aside).
                "total": max(rows[-1][0] + 1, len(rows)) if rows else 0,
            }

    @staticmethod
    def _trim_output(session: Session, run_id: str) -> None:
        last = session.scalar(
            select(func.max(RunOutputRow.number)).where(RunOutputRow.run_id == run_id)
        )
        if last is not None:
            session.execute(delete(RunOutputRow).where(
                RunOutputRow.run_id == run_id, RunOutputRow.number <= last - OUTPUT_KEPT
            ))

    # Everything kept per run, deleted with it.
    _RUN_TABLES = (MetricPointRow, LayerPointRow, LayerRow, FieldRow, RunItemRow,
                   RunNotesRow, RunSystemRow, RunSimulationRow, DatasetUseRow,
                   RunOutputRow, RunResumeRow, RunStopRow, RunJobRow, RunKeyRow,
                   RunHealthRow, RunThinRow, ImageRow, RunAgentNoteRow)

    def delete_run(self, run_id: str) -> Change:
        with self._writing_points([run_id]), self._sessions.begin() as session:
            row = self._find(session, run_id)
            change = _change(row, "deleted")
            for table in self._RUN_TABLES:
                session.execute(delete(table).where(table.run_id == run_id))
            session.delete(row)
            return change

    @contextmanager
    def _writing_points(self, run_ids: Sequence[str]) -> Iterator[None]:
        """Around a transaction that deletes or rewrites metric points of
        [run_ids]: whatever became of it, their curves are read again."""
        try:
            yield
        finally:
            for run_id in run_ids:
                self._curves.changed(run_id)

    def delete_runs(self, run_ids: Sequence[str]) -> tuple[int, int, int, list[Change]]:
        """Deletes the runs that ended among [run_ids], all in one
        transaction. Live and queued runs are kept (one may have been
        continued since the app asked), and unknown ids passed over.
        Returns how many went, about how many bytes that freed, how many
        were skipped, and the changes."""
        wanted = list(dict.fromkeys(run_ids))
        with self._writing_points(wanted), self._sessions.begin() as session:
            rows = [row for chunk in self._in_chunks(wanted)
                    for row in session.scalars(select(RunRow).where(RunRow.id.in_(chunk)))]
            ended = [row for row in rows if row.status in ("finished", "crashed")]
            ids = [row.id for row in ended]
            sizes = self._run_sizes(session) if ids else {}
            freed = sum(sizes.get(run_id, {}).get("bytes", 0) for run_id in ids)
            changes = [_change(row, "deleted") for row in ended]
            for chunk in self._in_chunks(ids):
                for table in self._RUN_TABLES:
                    session.execute(delete(table).where(table.run_id.in_(chunk)))
                session.execute(delete(RunRow).where(RunRow.id.in_(chunk)))
        return len(ids), freed, len(wanted) - len(ids), changes

    # Storage --------------------------------------------------------------

    def storage(self) -> dict:
        """How much space the database takes, and each run's share (an
        estimate from what it stores), largest first."""
        with self._sessions() as session:
            sizes = self._run_sizes(session)
            thinnable = self._thinnable(session, THIN_POINTS)
            thinned = {row.run_id: row for row in session.scalars(select(RunThinRow))}
            simulations = set(session.scalars(select(RunSimulationRow.run_id)))
            runs = []
            for row in session.scalars(select(RunRow)):
                size = sizes.get(row.id, {})
                thin = thinned.get(row.id)
                runs.append({
                    "runId": row.id, "name": row.name, "project": row.project,
                    "simulation": row.id in simulations,
                    "status": row.status, "startedAt": iso(row.started_at),
                    "endedAt": iso(row.ended_at), "bytes": size.get("bytes", 0),
                    "points": size.get("points", 0), "layerPoints": size.get("layerPoints", 0),
                    "snapshots": size.get("snapshots", 0),
                    "images": size.get("images", 0),
                    "thinnedAt": iso(thin.at) if thin else None,
                    # Whether thinning would free anything (see thin_run).
                    "thinnable": row.status in ("finished", "crashed") and row.id in thinnable,
                })
        runs.sort(key=lambda r: r["bytes"], reverse=True)
        return {"database": self._database_size(), "runs": runs,
                "thinPoints": THIN_POINTS}

    def _database_size(self) -> dict:
        """{engine, bytes, free}: free is about how much space a compact
        would give back (an estimate on PostgreSQL, see _POSTGRES_FREE)."""
        engine = self._sessions.kw["bind"]
        if engine.dialect.name == "sqlite":
            path = engine.url.database
            size = None
            if path and path != ":memory:":
                size = sum(os.path.getsize(p) for p in (path, path + "-wal") if os.path.exists(p))
            with engine.connect() as connection:
                free = (connection.exec_driver_sql("PRAGMA freelist_count").scalar()
                        * connection.exec_driver_sql("PRAGMA page_size").scalar())
            return {"engine": "sqlite", "bytes": size, "free": free}
        with engine.connect() as connection:
            size = connection.exec_driver_sql("SELECT pg_database_size(current_database())").scalar()
            free = None
            if engine.dialect.name == "postgresql":
                try:
                    free = connection.execute(text(_POSTGRES_FREE),
                                              {"tables": sorted(Base.metadata.tables)}).scalar()
                except DBAPIError:
                    log.warning("Couldn't estimate the free space in the database", exc_info=True)
        return {"engine": engine.dialect.name, "bytes": size, "free": free}

    @staticmethod
    def _run_sizes(session: Session, run_id: str | None = None) -> dict[str, dict]:
        """Each run's estimated bytes, and how many points, layer points and
        field snapshots it keeps."""
        sizes: dict[str, dict] = defaultdict(lambda: {"bytes": 0, "points": 0, "layerPoints": 0,
                                                      "snapshots": 0, "images": 0})

        def rows(table, *columns):
            query = select(table.run_id, func.count(), *columns).group_by(table.run_id)
            if run_id is not None:
                query = query.where(table.run_id == run_id)
            return session.execute(query)

        for rid, count in rows(MetricPointRow):
            sizes[rid]["points"] = count
            sizes[rid]["bytes"] += count * METRIC_POINT_BYTES
        for rid, count, length in rows(LayerPointRow,
                                       func.sum(func.length(cast(LayerPointRow.values, Text)))):
            sizes[rid]["layerPoints"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(FieldRow, func.sum(
                func.length(FieldRow.prediction) + func.coalesce(func.length(FieldRow.target), 0)
                + func.length(cast(FieldRow.meta, Text)))):
            sizes[rid]["snapshots"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(ImageRow, func.sum(func.length(ImageRow.data))):
            sizes[rid]["images"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(RunItemRow, func.sum(func.length(cast(RunItemRow.data, Text)))):
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(RunOutputRow, func.sum(func.length(RunOutputRow.line))):
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        return dict(sizes)

    @staticmethod
    def _thinnable(session: Session, max_points: int) -> set[str]:
        """Runs that keep more than [max_points] points of some curve, or more
        than the latest step of some field or summary."""
        found: set[str] = set()
        for table, key in ((MetricPointRow, MetricPointRow.name), (LayerPointRow, LayerPointRow.layer)):
            found.update(session.scalars(
                select(table.run_id).group_by(table.run_id, key).having(func.count() > max_points)))
        for table, keys in ((FieldRow, (FieldRow.name,)), (ImageRow, (ImageRow.name,)),
                            (RunItemRow, (RunItemRow.type, RunItemRow.name))):
            found.update(session.scalars(
                select(table.run_id).group_by(table.run_id, *keys).having(func.count() > 1)))
        return found

    def thin_run(self, run_id: str, max_points: int = THIN_POINTS) -> tuple[dict, int, Change]:
        """Thins out an ended run to save space: each curve (metrics, layer
        statistics) keeps at most [max_points] points, chosen as the app's
        charts choose them (spikes and NaN survive), and each field, curve
        and validation summary only its latest step. Returns the run, about
        how many bytes it freed, and the change. Raises RunNotEnded."""
        now = self._clock()
        with self._writing_points([run_id]), self._sessions.begin() as session:
            row = self._find(session, run_id)
            if row.status not in ("finished", "crashed"):
                raise RunNotEnded(run_id)
            before = self._run_sizes(session, run_id).get(run_id, {}).get("bytes", 0)
            self._thin_points(session, run_id, max_points)
            for table, keys in ((FieldRow, ("name",)), (ImageRow, ("name",)),
                                (RunItemRow, ("type", "name"))):
                latest = (select(*[getattr(table, k) for k in keys], func.max(table.step))
                          .where(table.run_id == run_id)
                          .group_by(*[getattr(table, k) for k in keys]))
                for *key, step in session.execute(latest).all():
                    session.execute(delete(table).where(
                        table.run_id == run_id, table.step < step,
                        *[getattr(table, k) == v for k, v in zip(keys, key)]))
            thin = session.get(RunThinRow, run_id)
            if thin is None:
                session.add(RunThinRow(run_id=run_id, at=now, max_points=max_points))
            else:
                thin.at, thin.max_points = now, min(thin.max_points, max_points)
            session.flush()
            self._curves.changed(run_id)  # For the answer below.
            after = self._run_sizes(session, run_id).get(run_id, {}).get("bytes", 0)
            return self._run_json(session, row), max(before - after, 0), _change(row, "updated")

    @staticmethod
    def _thin_points(session: Session, run_id: str, max_points: int) -> None:
        names = session.execute(
            select(MetricPointRow.name).where(MetricPointRow.run_id == run_id)
            .group_by(MetricPointRow.name).having(func.count() > max_points)
        ).scalars().all()
        for name in names:
            points = session.execute(
                select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id, MetricPointRow.name == name)
                .order_by(MetricPointRow.step)
            ).all()
            kept = downsample(points, max_points, lambda p: from_columns(p[1], p[2]))
            session.execute(delete(MetricPointRow).where(
                MetricPointRow.run_id == run_id, MetricPointRow.name == name))
            _upsert(session, MetricPointRow,
                    [{"run_id": run_id, "name": name, "step": s, "value": v, "code": c}
                     for s, v, c in kept], ("run_id", "name", "step"))
        layers = session.execute(
            select(LayerPointRow.layer).where(LayerPointRow.run_id == run_id)
            .group_by(LayerPointRow.layer).having(func.count() > max_points)
        ).scalars().all()
        for layer in layers:
            points = session.execute(
                select(LayerPointRow.step, LayerPointRow.values)
                .where(LayerPointRow.run_id == run_id, LayerPointRow.layer == layer)
                .order_by(LayerPointRow.step)
            ).all()
            # Each step has a value of several curves: a share of the points
            # for each, chosen as for a metric.
            curves: dict[str, list[tuple[int, float]]] = defaultdict(list)
            for step, values in points:
                for key, value in values.items():
                    if value is not None:
                        curves[key].append((step, decode_float(value)))
            kept = {step for curve in curves.values()
                    for step, _ in downsample(curve, max(max_points // len(curves), 2), lambda p: p[1])}
            session.execute(delete(LayerPointRow).where(
                LayerPointRow.run_id == run_id, LayerPointRow.layer == layer,
                LayerPointRow.step.not_in(kept)))

    def thin_older(self, older_than: timedelta, max_points: int = THIN_POINTS) -> tuple[int, int, list[Change]]:
        """Thins every run that ended more than [older_than] ago and isn't
        thinned yet. Returns how many, the bytes freed and the changes."""
        cutoff = self._clock() - older_than
        with self._sessions() as session:
            thinnable = self._thinnable(session, max_points)
            ids = [run_id for run_id in session.scalars(
                select(RunRow.id).where(RunRow.status.in_(("finished", "crashed")),
                                        RunRow.ended_at.is_not(None), RunRow.ended_at < cutoff)
            ) if run_id in thinnable]
        freed, changes = 0, []
        for run_id in ids:
            try:
                _, saved, change = self.thin_run(run_id, max_points)
            except (RunNotFound, RunNotEnded):
                continue  # Deleted or continued in the meantime.
            freed += saved
            changes.append(change)
        return len(changes), freed, changes

    def compact(self) -> dict:
        """Gives the space freed by deletions and thinning back to the disk
        by rewriting the database: SQLite's VACUUM, or VACUUM FULL of each
        of Soliton's tables on PostgreSQL (which otherwise keeps that space
        for new data, and hosts like Heroku count it). Uploads to a table
        wait while it is rewritten: seconds for most, a minute or so for a
        big database. A table it can't lock within a while (a long
        transaction holds it) is left for next time."""
        engine = self._sessions.kw["bind"]
        if engine.dialect.name == "postgresql":
            # The estimate leaves out tables never analysed (no statistics
            # yet), which the rewrite then analyses: "before" would read low,
            # even below "after". A sampled ANALYZE first is quick.
            with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
                for table in Base.metadata.sorted_tables:
                    try:
                        connection.exec_driver_sql(
                            f"ANALYZE {connection.dialect.identifier_preparer.quote(table.name)}")
                    except DBAPIError:
                        log.warning("Couldn't analyse %s", table.name, exc_info=True)
        before = self._database_size()
        with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
            if engine.dialect.name == "sqlite":
                connection.exec_driver_sql("VACUUM")
                connection.exec_driver_sql("PRAGMA wal_checkpoint(TRUNCATE)")
            elif engine.dialect.name == "postgresql":
                connection.exec_driver_sql(f"SET lock_timeout = '{COMPACT_LOCK_WAIT}'")
                for table in Base.metadata.sorted_tables:
                    try:
                        connection.exec_driver_sql(
                            f"VACUUM (FULL, ANALYZE) {connection.dialect.identifier_preparer.quote(table.name)}")
                    except DBAPIError:
                        log.warning("Couldn't rewrite %s; skipped", table.name, exc_info=True)
                connection.exec_driver_sql("RESET lock_timeout")
        after = self._database_size()
        return {"before": before, "after": after}

    # Ingest ---------------------------------------------------------------

    def ingest(self, run_id: str, events: Sequence, writer: str = "main",
               run_key: str | None = None) -> list[Change]:
        """Stores a batch of events. Returns what changed. [writer] and
        [run_key]: see put_run."""
        first_steps: dict[str, int] = {}  # Per metric, the lowest step in [events].
        for event in events:
            for what in ("step", "epoch", "start"):
                number = getattr(event, what, None) or 0
                if number > self._largest - OUTPUT_KEPT:
                    raise NumberTooLarge(f"{what} {number:,} is more than this server's database "
                                         f"holds ({self._largest:,})")
            if isinstance(event, MetricsEvent):
                for name in event.values:
                    first_steps[name] = min(event.step, first_steps.get(name, event.step))
        try:
            return self._ingest(run_id, events, writer, run_key)
        finally:  # After the commit.
            self._curves.changed(run_id, first_steps)

    def _ingest(self, run_id: str, events: Sequence, writer: str,
                run_key: str | None) -> list[Change]:
        now = self._clock()
        changes: list[Change] = []
        with self._sessions.begin() as session:
            row = self._find(session, run_id)
            # `soliton queue` ending a queued job that left the queue
            # (cancelled, failed): a placeholder from `soliton sbatch` has
            # no key (see _check_writer).
            refresh = row.status == "queued" and all(isinstance(e, StatusEvent) for e in events)
            self._check_writer(session, row, writer, run_key, queue_refresh=refresh)
            layers = {layer.name: layer for layer in session.scalars(
                select(LayerRow).where(LayerRow.run_id == run_id)
            )} if any(isinstance(event, LayersEvent) for event in events) else {}
            metric_rows: list[dict] = []
            layer_point_rows: list[dict] = []
            field_rows: list[dict] = []
            item_rows: list[dict] = []
            output_rows: list[dict] = []
            image_rows: list[dict] = []
            for event in events:
                # Clamp to now: a clock running ahead mustn't keep a dead run alive.
                time = min(event.time or now, now)
                if isinstance(event, StatusEvent):
                    if event.time is not None and _aware(time) < _aware(row.started_at):
                        continue  # An earlier process's: another has taken the run over since.
                    if row.status != event.status or row.lost_contact:
                        row.status = event.status
                        row.status_message = event.message
                        row.ended_at = time
                        row.lost_contact = False
                        session.execute(delete(RunStopRow).where(RunStopRow.run_id == run_id))
                        self._end_job(session, row, now)
                        change = _change(row, event.status)
                        changes.append(change if event.notify else replace(change, notify=False))
                    if event.diverged and event.status == "crashed":
                        simulation = session.get(RunSimulationRow, run_id)
                        if simulation is not None and not simulation.info.get("diverged"):
                            simulation.info = {**simulation.info, "diverged": True}
                    continue

                if row.lost_contact and time > (row.ended_at or row.started_at):
                    row.status, row.status_message, row.ended_at = "live", None, None
                    row.lost_contact = False
                    changes.append(_change(row, "revived"))
                row.last_seen_at = max(row.last_seen_at, time)

                if isinstance(event, HealthEvent):
                    change = self._store_health(session, row, event, time, now)
                    if change is not None:
                        changes.append(change)
                elif isinstance(event, MetricsEvent):
                    for name, value in event.values.items():
                        stored, code = to_columns(value)
                        metric_rows.append(
                            {"run_id": run_id, "name": name, "step": event.step,
                             "value": stored, "code": code}
                        )
                    if event.step >= row.current_step:
                        row.current_step = event.step
                        if event.epoch is not None:
                            row.current_epoch = event.epoch
                elif isinstance(event, LayersEvent):
                    for position, layer in enumerate(event.layers):
                        self._store_layer(
                            run_id, event.step, position, layer, layers, session, layer_point_rows
                        )
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, FieldEvent):
                    field_rows.append(_field_row(run_id, event))
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, (EvalEvent, CurveEvent)):
                    item_rows.append(_item_row(run_id, event))
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, ImageEvent):
                    image_rows.append({
                        "run_id": run_id, "name": event.name, "step": event.step,
                        "format": event.format, "width": event.width, "height": event.height,
                        "caption": event.caption, "data": event.data,
                    })
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, OutputEvent):
                    output_rows.extend(
                        {"run_id": run_id, "number": event.start + i, "line": line}
                        for i, line in enumerate(event.lines)
                    )

            _upsert(session, MetricPointRow, metric_rows, ("run_id", "name", "step"))
            _upsert(session, LayerPointRow, layer_point_rows, ("run_id", "layer", "step"))
            _upsert(session, RunItemRow, item_rows, ("run_id", "type", "name", "step"))
            if output_rows:
                _upsert(session, RunOutputRow, output_rows, ("run_id", "number"))
                self._trim_output(session, run_id)
            # One at a time: each row is up to a megabyte or so.
            for image_row in image_rows:
                _upsert(session, ImageRow, [image_row], ("run_id", "name", "step"))
            for field_row in field_rows:
                _upsert(session, FieldRow, [field_row], ("run_id", "name", "step"))
            changes.append(_change(row, "updated"))
        return changes

    def _store_health(self, session: Session, row: RunRow, event: HealthEvent, time: datetime,
                      now: datetime) -> Change | None:
        """Keeps a training problem; a "health" alert the first time it
        arrives, while the run is live and it is recent."""
        if session.get(RunHealthRow, (row.id, event.kind, event.step)) is not None:
            return None  # Sent again (a retried upload, `soliton sync`).
        session.add(RunHealthRow(run_id=row.id, kind=event.kind, step=event.step,
                                 message=event.message, at=time))
        if row.status != "live" or _aware(now) - _aware(time) > RECENT:
            return None
        last = self._health_alerted.get((row.id, event.kind))
        if last is not None and _aware(now) - last < HEALTH_ALERT_GAP:
            return None
        self._health_alerted[(row.id, event.kind)] = _aware(now)
        return replace(_change(row, "health"), message=event.message)

    @staticmethod
    def _store_layer(run_id, step, position, layer, layers, session, point_rows) -> None:
        grad = None if layer.gradNorm is None else encode_float(layer.gradNorm)
        point_rows.append({
            "run_id": run_id,
            "layer": layer.layerName,
            "step": step,
            "values": {
                "activationMean": encode_float(layer.activationMean),
                "activationStd": encode_float(layer.activationStd),
                "gradNorm": grad,
            },
        })
        histogram = layer.activationHistogram
        latest = {"deadFraction": encode_float(layer.deadFraction), "gradNorm": grad}
        histogram_json = {
            "min": encode_float(histogram.min),
            "max": encode_float(histogram.max),
            "counts": list(histogram.counts),
            "zeroCount": histogram.zeroCount,
        }
        existing = layers.get(layer.layerName)
        if existing is None:
            existing = LayerRow(
                run_id=run_id,
                name=layer.layerName,
                position=position,
                latest_step=step,
                histogram=histogram_json,
                latest=latest,
            )
            session.add(existing)
            layers[layer.layerName] = existing
        elif step >= existing.latest_step:
            existing.position = position
            existing.latest_step = step
            existing.histogram = histogram_json
            existing.latest = latest

    def mark_stale(self, stale_after: timedelta) -> list[Change]:
        """Marks live runs that went quiet as crashed: a minute after their
        Slurm job's time limit if they stopped there ("Stopped by its Slurm
        time limit"), otherwise after `stale_after` ("Lost contact").

        A run can't always say so itself: Slurm signals only the job script,
        so a Python started as its child is killed without reporting."""
        now = self._clock()
        cutoff = now - stale_after
        minutes = stale_after.total_seconds() / 60
        changes = []
        with self._sessions.begin() as session:
            quiet = select(RunRow).where(RunRow.status == "live")
            lost = {row.id for row in session.scalars(quiet.where(RunRow.last_seen_at < cutoff))}
            for row in session.scalars(quiet.where(RunRow.last_seen_at < now - TIME_LIMIT_GRACE)).all():
                slurm = _slurm(session.get(RunSystemRow, row.id))
                limit = _parse_time(slurm.get("timeLimitAt"))
                if limit is not None and now > limit + TIME_LIMIT_GRACE:
                    job = f" (job {slurm['jobId']})" if slurm.get("jobId") else ""
                    message = (
                        f"Stopped by its Slurm time limit{job}: no data since. Ask for more "
                        "time (--time), or save checkpoints and continue the run in a new job. "
                        "It shows as live again if data arrives."
                    )
                elif row.id in lost:
                    message = (
                        f"Lost contact: no data for over {minutes:g} minutes. The job may have "
                        "been stopped (for example by a time limit) or lost its network "
                        "connection. It shows as live again if data arrives."
                    )
                else:
                    continue
                # Unless it sent something since it was read above.
                marked = session.execute(
                    update(RunRow)
                    .where(RunRow.id == row.id, RunRow.status == "live",
                           RunRow.last_seen_at == row.last_seen_at)
                    .values(status="crashed", lost_contact=True, ended_at=row.last_seen_at,
                            status_message=message)
                    .execution_options(synchronize_session=False))
                if marked.rowcount == 0:
                    continue
                session.refresh(row)
                self._end_job(session, row, now)
                changes.append(_change(row, "crashed"))
        return changes

    def warn_time_limits(self) -> list[Change]:
        """A "time-limit" change, once per job, for each live run that at
        its pace so far won't finish before its Slurm job's time limit:
        while there is still time to save a checkpoint."""
        now = self._clock()
        changes = []
        with self._sessions() as session:
            live = session.execute(
                select(RunRow, RunSystemRow)
                .join(RunSystemRow, RunSystemRow.run_id == RunRow.id)
                .where(RunRow.status == "live")
            ).all()
            for row, system in live:
                slurm = _slurm(system)
                limit = _parse_time(slurm.get("timeLimitAt"))
                if limit is None or now >= limit:
                    continue
                key = (row.id, slurm["timeLimitAt"])
                if key in self._time_limit_warned:
                    continue
                remaining = self._remaining(session, row, now)
                if remaining is None or now + remaining <= limit + TIME_LIMIT_MARGIN:
                    continue
                self._time_limit_warned.add(key)
                job = f" (job {slurm['jobId']})" if slurm.get("jobId") else ""
                message = (
                    f"At this pace it needs about {format_span(remaining)} more, but its Slurm "
                    f"time limit{job} is in {format_span(limit - now)}. Save a checkpoint "
                    "before then and continue in a new job, or it will be stopped."
                )
                changes.append(Change(
                    run_id=row.id, name=row.name, event="time-limit", status=row.status,
                    message=message, current_step=row.current_step, total_steps=row.total_steps,
                ))
        return changes

    @classmethod
    def _remaining(cls, session: Session, row: RunRow, now: datetime) -> timedelta | None:
        """Time left at the pace of its latest process (steps, or a
        simulation's simulated time, since it started or resumed), like the
        app's estimate; None until the pace can be trusted."""
        elapsed = now - _aware(row.started_at)
        if elapsed < PACE_AFTER:
            return None
        resume = session.get(RunResumeRow, row.id)
        simulation = session.get(RunSimulationRow, row.id)
        t_end = simulation.info.get("tEnd") if simulation is not None else None
        if t_end:
            time = cls._sim_time(session, row.id)
            start = (resume.sim_time if resume is not None else None) or 0.0
            if time is None or time <= start:
                return None
            done, left, whole = time - start, t_end - time, t_end - start
        elif row.total_steps > 0:
            start = resume.step if resume is not None else 0
            done = row.current_step - start
            left, whole = row.total_steps - row.current_step, row.total_steps - start
            if done <= 0:
                return None
        else:
            return None
        if whole <= 0 or done / whole < PACE_AFTER_PROGRESS:
            return None
        if left <= 0:
            return timedelta(0)
        return elapsed * (left / done)

    # Time series ----------------------------------------------------------

    def metrics(self, run_id: str, max_points: int) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            names = self._curves.names(session, run_id)
            curves = self._curves.series(session, run_id, names)
        return [_series(name, curves[name], max_points) for name in names if len(curves[name])]

    def metric_points(self, run_id: str, name: str, after: int, limit: int) -> dict:
        """Every value of one metric, not downsampled: up to [limit] points
        with a step after [after]. "next" is where the next page starts
        (null on the last one)."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id, MetricPointRow.name == name,
                       MetricPointRow.step > after)
                .order_by(MetricPointRow.step).limit(limit)
            ).all()
        steps = [step for step, _, _ in rows]
        return {
            "name": name,
            "steps": steps,
            "values": [encode_float(from_columns(value, code)) for _, value, code in rows],
            "next": steps[-1] if len(rows) == limit else None,
        }

    def metric_summary(self, run_id: str) -> dict:
        """For each metric the run logged: how many values, its first and
        final value (by step), and its lowest and highest finite values with
        their steps (null if it has none)."""
        summary: dict[str, dict] = {}
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(MetricPointRow.name, MetricPointRow.step,
                       MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id)
                .order_by(MetricPointRow.name, MetricPointRow.step)
            )
            for name, step, value, code in rows:
                number = from_columns(value, code)
                entry = summary.get(name)
                if entry is None:
                    entry = summary[name] = {"count": 0, "first": number, "firstStep": step,
                                             "min": None, "minStep": None,
                                             "max": None, "maxStep": None}
                entry["count"] += 1
                entry["final"], entry["finalStep"] = number, step
                if math.isfinite(number):
                    if entry["min"] is None or number < entry["min"]:
                        entry["min"], entry["minStep"] = number, step
                    if entry["max"] is None or number > entry["max"]:
                        entry["max"], entry["maxStep"] = number, step
        return {
            name: {key: (encode_float(v) if key in ("first", "final", "min", "max") and v is not None
                         else v)
                   for key, v in entry.items()}
            for name, entry in summary.items()
        }

    def layers(self, run_id: str, max_points: int) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            layer_rows = session.scalars(
                select(LayerRow)
                .where(LayerRow.run_id == run_id)
                .order_by(LayerRow.position, LayerRow.name)
            ).all()
            points = session.execute(
                select(LayerPointRow.layer, LayerPointRow.step, cast(LayerPointRow.values, Text))
                .where(LayerPointRow.run_id == run_id)
                .order_by(LayerPointRow.layer, LayerPointRow.step)
            ).all()
        history: dict[str, dict[str, Series]] = defaultdict(lambda: defaultdict(Series.empty))
        # As one JSON text: decoding each point's own takes twice as long.
        decoded = json.loads(f"[{','.join(values for _, _, values in points)}]")
        for (layer, step, _), values in zip(points, decoded):
            curves = history[layer]
            for key, value in values.items():
                if value is not None:
                    curves[key].steps.append(step)
                    curves[key].values.append(decode_float(value))
        result = []
        for row in layer_rows:
            series = history[row.name]
            result.append({
                "layerName": row.name,
                "activationMean": _series(
                    f"{row.name}/act_mean", series["activationMean"], max_points
                ),
                "activationStd": _series(f"{row.name}/act_std", series["activationStd"], max_points),
                "gradNorm": _series(f"{row.name}/grad_norm", series["gradNorm"], max_points),
                "activationHistogram": row.histogram,
                "deadFraction": row.latest.get("deadFraction", 0),
            })
        return result

    def grad_norms(self, run_id: str) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.scalars(
                select(LayerRow)
                .where(LayerRow.run_id == run_id)
                .order_by(LayerRow.position, LayerRow.name)
            ).all()
            return [
                {"layerName": row.name, "gradNorm": row.latest["gradNorm"]}
                for row in rows
                if row.latest.get("gradNorm") is not None
            ]

    # Field snapshots ------------------------------------------------------

    def images(self, run_id: str) -> list[dict]:
        """Every image the run logged, by name, with the steps it was logged
        at (size and caption); without the pictures themselves."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(ImageRow.name, ImageRow.step, ImageRow.width, ImageRow.height,
                       ImageRow.caption)
                .where(ImageRow.run_id == run_id).order_by(ImageRow.name, ImageRow.step)
            )
            images: dict[str, dict] = {}
            for name, step, width, height, caption in rows:
                images.setdefault(name, {"name": name, "steps": []})["steps"].append(
                    {"step": step, "width": width, "height": height, "caption": caption})
        return list(images.values())

    def image(self, run_id: str, name: str, step: int | None) -> dict:
        """One image, with its picture; the latest one if [step] is None.
        Raises ImageNotFound."""
        with self._sessions() as session:
            self._find(session, run_id)
            query = select(ImageRow).where(ImageRow.run_id == run_id, ImageRow.name == name)
            query = (query.order_by(ImageRow.step.desc()).limit(1) if step is None
                     else query.where(ImageRow.step == step))
            row = session.scalars(query).first()
            if row is None:
                raise ImageNotFound(name if step is None else f"{name} at step {step}")
            return {"name": row.name, "step": row.step, "format": row.format, "width": row.width,
                    "height": row.height, "caption": row.caption, "data": row.data}

    def fields(self, run_id: str) -> list[dict]:
        """Every logged field, with the steps it was logged at and their
        error statistics; without the data itself."""
        with self._sessions() as session:
            self._find(session, run_id)
            result = session.execute(
                select(FieldRow.name, FieldRow.step, FieldRow.meta)
                .where(FieldRow.run_id == run_id)
                .order_by(FieldRow.name, FieldRow.step)
            )
            fields: dict[str, dict] = {}
            for name, step, meta in result:
                field = fields.setdefault(name, {"name": name, "steps": []})
                # Shape, frames and the layer's place: the latest step's.
                field.update(
                    kind=meta.get("kind", "output"),
                    shape=meta["shape"],
                    frames=meta.get("frames", 1),
                    layer=meta.get("layer"),
                    position=meta.get("position"),
                )
                if meta.get("worstOf") is not None:
                    field["worstOf"] = meta["worstOf"]
                field["steps"].append({"step": step, "stats": meta.get("stats", {})})
        # Outputs by name, then layers in model order, worst samples by rank,
        # Fourier weights in model order.
        kinds = {"output": 0, "layer": 1, "worst": 2, "weights": 3}
        return sorted(fields.values(), key=lambda f: (
            kinds.get(f["kind"], 4),
            f.get("worstOf") or "",
            f["position"] if f["position"] is not None else 0,
            f["name"],
        ))

    def items(self, run_id: str, kind: str) -> list[dict]:
        """A run's evals or curves: per name, every step logged, in order."""
        with self._sessions() as session:
            self._find(session, run_id)
            result = session.execute(
                select(RunItemRow.name, RunItemRow.step, RunItemRow.data)
                .where(RunItemRow.run_id == run_id, RunItemRow.type == kind)
                .order_by(RunItemRow.name, RunItemRow.step)
            )
            items: dict[str, dict] = {}
            for name, step, data in result:
                items.setdefault(name, {"name": name, "steps": []})["steps"].append(
                    {"step": step, **data}
                )
        return list(items.values())

    def latest_metrics(self, names: Sequence[str]) -> dict:
        """For every run that logged them: each metric's latest value (by
        step) and its lowest finite value. For sweeps across runs."""
        with self._sessions() as session:
            runs = session.execute(select(RunRow.id, RunRow.status)).all()
            digests = self._curves.digests(
                session, [(run_id, name) for run_id, _ in runs for name in names],
                live={run_id for run_id, status in runs if status == "live"})
        result: dict[str, dict] = defaultdict(dict)
        for (run_id, name), digest in digests.items():
            result[run_id][name] = {
                "latest": encode_float(digest.latest),
                "min": None if digest.min is None else encode_float(digest.min)}
        return dict(result)

    def field_snapshot(self, run_id: str, name: str, step: int | None) -> dict:
        """One snapshot; the latest one if [step] is None."""
        with self._sessions() as session:
            self._find(session, run_id)
            query = select(FieldRow).where(FieldRow.run_id == run_id, FieldRow.name == name)
            query = (query.order_by(FieldRow.step.desc()).limit(1) if step is None
                     else query.where(FieldRow.step == step))
            row = session.scalars(query).first()
            if row is None:
                raise FieldNotFound(name if step is None else f"{name} at step {step}")
            return {"name": row.name, "step": row.step, **row.meta,
                    "prediction": row.prediction, "target": row.target}

    # Helpers --------------------------------------------------------------

    @staticmethod
    def _find(session: Session, run_id: str) -> RunRow:
        row = session.get(RunRow, run_id)
        if row is None:
            raise RunNotFound(run_id)
        return row

    @staticmethod
    def _in_chunks(ids: Sequence[str]):
        """[ids] in slices small enough for one IN (...) list."""
        for start in range(0, len(ids), _CHUNK):
            yield ids[start:start + _CHUNK]

    @classmethod
    def _by_id(cls, session: Session, table, ids: Sequence[str]) -> dict:
        """The rows of a table keyed by run id (one row per run at most)."""
        found = {}
        for chunk in cls._in_chunks(ids):
            for row in session.scalars(select(table).where(table.run_id.in_(chunk))):
                found[row.run_id] = row
        return found

    @classmethod
    def _rows_by_run(cls, session: Session, table, ids: Sequence[str], *order) -> dict:
        """The rows of a table grouped by run id, each group in [order]."""
        found: dict[str, list] = defaultdict(list)
        for chunk in cls._in_chunks(ids):
            query = select(table).where(table.run_id.in_(chunk)).order_by(table.run_id, *order)
            for row in session.scalars(query):
                found[row.run_id].append(row)
        return found

    def _run_json(self, session: Session, row: RunRow) -> dict:
        """A run as the app shows it on its own page."""
        return self._runs_json(session, [row])[0]

    def _runs_json(self, session: Session, rows: Sequence[RunRow], *,
                   brief: bool = False) -> list[dict]:
        """[rows] as the app shows them, with few queries however many runs
        there are (the runs list has hundreds). [brief]: each model as
        [_brief_model] has it, for the list."""
        ids = [row.id for row in rows]
        notes = self._by_id(session, RunNotesRow, ids)
        systems = self._by_id(session, RunSystemRow, ids)
        resumes = self._by_id(session, RunResumeRow, ids)
        stops = self._by_id(session, RunStopRow, ids)
        thins = self._by_id(session, RunThinRow, ids)
        simulations = self._by_id(session, RunSimulationRow, ids)
        jobs = self._rows_by_run(session, RunJobRow, ids, RunJobRow.seq)
        healths = self._rows_by_run(session, RunHealthRow, ids,
                                   RunHealthRow.at.desc(), RunHealthRow.step.desc())
        agent_notes = self._rows_by_run(session, RunAgentNoteRow, ids, RunAgentNoteRow.seq)
        datasets: dict[str, list[str]] = defaultdict(list)
        for chunk in self._in_chunks(ids):
            for run_id, dataset_id in session.execute(
                    select(DatasetUseRow.run_id, DatasetUseRow.dataset_id)
                    .where(DatasetUseRow.run_id.in_(chunk))
                    .order_by(DatasetUseRow.run_id, DatasetUseRow.dataset_id)):
                datasets[run_id].append(dataset_id)
        monitors = {run_id: sim.info["monitor"] for run_id, sim in simulations.items()
                    if sim.info.get("monitor")}
        curves = self._curves.digests(
            session,
            [*((run_id, TRAIN_LOSS) for run_id in ids), *monitors.items(),
             *((run_id, SIM_TIME) for run_id in simulations)],
            live={row.id for row in rows if row.status == "live"})

        def preview(run_id: str, name: str | None) -> list:
            digest = None if name is None else curves.get((run_id, name))
            return [] if digest is None else [encode_float(v) for v in digest.preview]

        def simulation_json(run_id: str) -> dict | None:
            """A simulation's settings, with its latest simulated time and a
            preview of its monitored value; None for a training run."""
            sim = simulations.get(run_id)
            if sim is None:
                return None
            resume = resumes.get(run_id)
            time = curves.get((run_id, SIM_TIME))
            return {
                **sim.info,
                "time": None if time is None else encode_float(time.latest),
                # Its simulated time when its latest process took over, for its pace.
                **({"resumedAtTime": resume.sim_time}
                   if resume is not None and resume.sim_time is not None else {}),
                "preview": preview(run_id, monitors.get(run_id)),
            }

        result = []
        for row in rows:
            run_notes = notes.get(row.id)
            system = systems.get(row.id)
            resume = resumes.get(row.id)
            stop = stops.get(row.id)
            thin = thins.get(row.id)
            result.append({
                "id": row.id,
                "name": row.name,
                "project": row.project,
                "host": row.host,
                "status": row.status,
                "startedAt": iso(row.started_at),
                "endedAt": iso(row.ended_at),
                "currentStep": row.current_step,
                # Where its latest process took over (a continued run), for its pace.
                "resumedAtStep": resume.step if resume else 0,
                "totalSteps": row.total_steps,
                "currentEpoch": row.current_epoch,
                "totalEpochs": row.total_epochs,
                "hyperparameters": row.hyperparameters,
                "architecture": _brief_model(row.architecture) if brief else row.architecture,
                "lossPreview": preview(row.id, TRAIN_LOSS),
                "statusMessage": row.status_message,
                # Asked from the app to stop (until it ends).
                "stopRequestedAt": iso(stop.requested_at) if stop else None,
                # Each process (Slurm job) that ran it, in order.
                "jobs": [
                    {"jobId": j.job_id, "submittedAt": iso(j.submitted_at),
                     "startedAt": iso(j.started_at), "endedAt": iso(j.ended_at),
                     "status": j.status, "message": j.message,
                     "startStep": j.start_step, "endStep": j.end_step}
                    for j in jobs.get(row.id, [])
                ],
                # Thinned out to save space (Store.thin_run), and how far.
                "thinnedAt": iso(thin.at) if thin else None,
                "thinnedTo": thin.max_points if thin else None,
                # Training problems the logger saw, newest first.
                "health": [
                    {"kind": h.kind, "step": h.step, "message": h.message, "at": iso(h.at)}
                    for h in healths.get(row.id, [])[:HEALTH_SHOWN]
                ],
                "tags": list(run_notes.tags) if run_notes else [],
                "notes": run_notes.notes if run_notes else "",
                "system": system.info if system else None,
                "simulation": simulation_json(row.id),
                "datasets": datasets.get(row.id, []),
                # Notes agents wrote on it (apart from the person's), oldest first.
                "agentNotes": [
                    {"seq": n.seq, "at": iso(n.at), "agent": n.agent, "provider": n.provider,
                     "project": n.project, "text": n.text}
                    for n in agent_notes.get(row.id, [])
                ],
            })
        return result

    HEADLINE_METRICS = ("val/rel_l2", "val/loss", "train/loss")

    @classmethod
    def _headline(cls, session: Session, run_id: str) -> tuple[str | None, float | None]:
        """The metric runs are judged by (val/rel_l2, else val/loss, else
        train/loss, as the app's family tree) and its lowest finite value."""
        for name in cls.HEADLINE_METRICS:
            best = session.scalar(select(func.min(MetricPointRow.value)).where(
                MetricPointRow.run_id == run_id, MetricPointRow.name == name,
                MetricPointRow.code == 0))
            if best is not None:
                return name, best
        return None, None

    # The board ------------------------------------------------------------

    def list_board(self) -> list[dict]:
        """Every card on this server's part of the board."""
        with self._sessions() as session:
            rows = session.scalars(select(BoardCardRow).order_by(
                BoardCardRow.project, BoardCardRow.column, BoardCardRow.position,
                BoardCardRow.created_at))
            return [self._card_json(row) for row in rows]

    def put_board_card(self, card_id: str, body: BoardCardIn) -> dict:
        """Adds a card, or replaces it (the app sends it whole)."""
        now = self._clock()
        info = body.model_dump(include={"notes", "checklist", "links", "tag", "due", "assignee"})
        with self._sessions.begin() as session:
            row = session.get(BoardCardRow, card_id)
            if row is None:
                row = BoardCardRow(id=card_id, created_at=now)
                session.add(row)
            row.title, row.project, row.column = body.title, body.project, body.column
            row.position, row.info, row.updated_at = body.position, info, now
            session.flush()
            return self._card_json(row)

    def delete_board_card(self, card_id: str) -> None:
        """Removes a card. Already gone counts as done."""
        with self._sessions.begin() as session:
            row = session.get(BoardCardRow, card_id)
            if row is not None:
                session.delete(row)

    @staticmethod
    def _card_json(row: BoardCardRow) -> dict:
        info = row.info or {}
        return {
            "id": row.id, "title": row.title, "project": row.project, "column": row.column,
            "position": row.position, "notes": info.get("notes", ""),
            "checklist": info.get("checklist", []), "links": info.get("links", []),
            "tag": info.get("tag"), "due": info.get("due"),
            "createdAt": iso(row.created_at), "updatedAt": iso(row.updated_at),
        }

    # Datasets -------------------------------------------------------------

    def put_dataset(self, dataset_id: str, body: DatasetIn) -> dict:
        """Registers a dataset, or updates its description."""
        now = self._clock()
        # NaN and infinity (a variable's range) as strings, as JSON allows.
        info = _encode_floats(body.model_dump(exclude={"previews"}, exclude_none=True))
        previews = [_encode_floats(p.model_dump()) for p in body.previews]
        with self._sessions.begin() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                row = DatasetRow(id=dataset_id, created_at=now)
                session.add(row)
            row.name, row.info, row.previews, row.updated_at = body.name, info, previews, now
            session.flush()
            return self._dataset_json(session, row, full=True)

    def list_datasets(self) -> list[dict]:
        with self._sessions() as session:
            rows = session.scalars(select(DatasetRow).order_by(DatasetRow.updated_at.desc()))
            return [self._dataset_json(session, row, full=False) for row in rows]

    def get_dataset(self, dataset_id: str) -> dict:
        with self._sessions() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                raise DatasetNotFound(dataset_id)
            return self._dataset_json(session, row, full=True)

    def delete_dataset(self, dataset_id: str) -> None:
        """Forgets a dataset (the files aren't touched); runs keep naming it."""
        with self._sessions.begin() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                raise DatasetNotFound(dataset_id)
            session.delete(row)

    @staticmethod
    def _run_summary(session: Session, run_id: str) -> dict | None:
        row = session.get(RunRow, run_id)
        if row is None:
            return None
        return {
            "id": row.id, "name": row.name, "project": row.project, "status": row.status,
            "simulation": session.get(RunSimulationRow, row.id) is not None,
        }

    @classmethod
    def _dataset_json(cls, session: Session, row: DatasetRow, *, full: bool) -> dict:
        """As the app reads it: the description, who made it, who used it;
        [full] adds the previews."""
        users = [
            summary for run_id in session.scalars(
                select(DatasetUseRow.run_id).where(DatasetUseRow.dataset_id == row.id)
            )
            if (summary := cls._run_summary(session, run_id)) is not None
        ]
        users.sort(key=lambda r: r["name"])
        made_by = row.info.get("madeBy")
        result = {
            **row.info,
            "id": row.id,
            "createdAt": iso(row.created_at),
            "updatedAt": iso(row.updated_at),
            "madeBy": None if made_by is None else (
                cls._run_summary(session, made_by) or {"id": made_by, "name": made_by}
            ),
            "usedBy": users,
        }
        if full:
            result["previews"] = row.previews
        return result


def _duration(value: timedelta) -> str:
    """E.g. "25 min", "2 h 14 min", "3 d 4 h"."""
    minutes = max(int(value.total_seconds() // 60), 0)
    days, minutes = divmod(minutes, 24 * 60)
    hours, minutes = divmod(minutes, 60)
    if days:
        return f"{days} d {hours} h" if hours else f"{days} d"
    if hours:
        return f"{hours} h {minutes} min" if minutes else f"{hours} h"
    return f"{minutes} min"
