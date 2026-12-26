"""What every part of the store shares: its errors, the changes it reports,
and helpers for times, floats and queries."""

from __future__ import annotations

import math
from collections import defaultdict
from collections.abc import Callable, Iterator, Sequence
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone

from sqlalchemy import select
from sqlalchemy.orm import Session, sessionmaker

from ..db import MetricPointRow, RunRow, RunSystemRow, ServerSettingRow
from ..floats import encode_float, from_columns
from ..series import LayerCache, SeriesCache
from .briefs import BriefCache

TRAIN_LOSS = "train/loss"
SIM_TIME = "sim/t"  # A simulation's simulated time, logged as a metric.
_CHUNK = 500  # Ids per query.
# Alerts only for what just happened, not for a run uploaded later
# (`soliton sync`).
RECENT = timedelta(minutes=15)
RUN_KEY_REFUSED = (
    "This run belongs to the process that started it: with the job token, a "
    "request must carry its run key (the logger keeps it in the run's folder, "
    "soliton-runs/<id>/key, or reads SOLITON_RUN_KEY). Continue it from that "
    "folder, or with the main token."
)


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
    # One row's statement, run for each: a statement holding every row's
    # values would be compiled afresh each time, which takes far longer than
    # the inserts themselves.
    stmt = insert(table.__table__)
    updates = {c: stmt.excluded[c] for c in rows[0] if c not in keys}
    session.execute(stmt.on_conflict_do_update(index_elements=list(keys), set_=updates), rows)


def _encode_floats(value):
    if isinstance(value, float):
        return encode_float(value)
    if isinstance(value, dict):
        return {k: _encode_floats(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_encode_floats(v) for v in value]
    return value


def aware(moment: datetime) -> datetime:
    """[moment] in UTC: SQLite hands back stored times without a time zone."""
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


def _slurm(system: RunSystemRow | None) -> dict:
    """The Slurm job the logger described (`system.slurm`), or {}."""
    return _slurm_of(system.info if system is not None else None)


def _slurm_of(system: object) -> dict:
    """`slurm` of a system description, or {}."""
    slurm = system.get("slurm") if isinstance(system, dict) else None
    return slurm if isinstance(slurm, dict) else {}


def _parse_time(text: object) -> datetime | None:
    """"2026-11-14T18:32:22Z" as an aware datetime, or None."""
    if not isinstance(text, str):
        return None
    try:
        moment = datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        return None
    return moment if moment.tzinfo else moment.replace(tzinfo=timezone.utc)


class StoreBase:
    """The database, the clock and the queries the parts have in common."""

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
        self._layer_curves = LayerCache()  # The same, for layer points.
        self._briefs = BriefCache()  # The same, for runs' descriptions.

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

    @contextmanager
    def _writing_points(self, run_ids: Sequence[str]) -> Iterator[None]:
        """Around a transaction that deletes runs, or deletes or rewrites
        their points: whatever became of it, what is kept of [run_ids] is read
        again."""
        with self._curves.writing(run_ids):
            try:
                yield
            finally:
                for run_id in run_ids:
                    self._curves.changed(run_id)
                    self._layer_curves.changed(run_id)
                    self._briefs.changed(run_id)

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
