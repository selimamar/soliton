"""A run's life: created, queued, taken over by its Slurm job, stopped,
continued by another process, lost and found again."""

from __future__ import annotations

import hashlib
import hmac
from dataclasses import replace
from datetime import datetime, timedelta

from sqlalchemy import delete, select, update
from sqlalchemy.orm import Session

from ..db import (
    BoardCardRow,
    DatasetUseRow,
    RunJobRow,
    RunKeyRow,
    RunNotesRow,
    RunOutputRow,
    RunResumeRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
    RunSystemRow,
)
from ..schemas import RunIn
from .base import (
    aware,
    _change,
    _parse_time,
    _slurm,
    _slurm_of,
    _upsert,
    Change,
    RECENT,
    RunKeyRefused,
    RunNotFound,
    RunNotLive,
    StoreBase,
)

# A job that waited at least this long in the queue gets a "job-started"
# alert (one queued with `soliton sbatch` always does).
QUEUE_WAIT_ALERT = timedelta(minutes=10)
# A run quiet for this long after its Slurm job's time limit was stopped by it.
TIME_LIMIT_GRACE = timedelta(minutes=1)
# Warn that a run won't finish before its time limit only once its pace is
# worth trusting (past start-up: data loading, compiling), and only when
# it misses the limit by more than a rounding error.
PACE_AFTER = timedelta(minutes=10)
PACE_AFTER_PROGRESS = 0.02
TIME_LIMIT_MARGIN = timedelta(minutes=5)
# Which Slurm job a run is: `soliton queue` may not change these without the
# run's key.
_SLURM_IDENTITY = frozenset({"jobId", "arrayJobId", "arrayTaskId", "cluster"})


def run_key_hash(key: str) -> str:
    """SHA-256 of a long random key."""
    return hashlib.sha256(key.encode()).hexdigest()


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


def _links_to(link: object, run_id: str) -> bool:
    """Whether a board card's link points at [run_id] on this server."""
    return (isinstance(link, dict) and link.get("kind") == "run" and link.get("id") == run_id
            and not link.get("server"))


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


class LifecyclePart(StoreBase):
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
        try:
            return self._put_run(run_id, body, writer, run_key)
        finally:  # After the commit.
            self._briefs.changed(run_id)

    def _put_run(self, run_id: str, body: RunIn, writer: str,
                 run_key: str | None) -> tuple[dict, list[Change]]:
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
                    if row.status != "live" and ended is not None and aware(restarted) > aware(ended):
                        row.status, row.status_message, row.ended_at = "live", None, None
                        row.lost_contact = False
                        row.last_seen_at = now
                        event = "revived"
                        self._mark_resume(session, row)
                    elif row.status == "live" and aware(restarted) > aware(row.started_at):
                        # A new process took over a run that never said it
                        # ended (killed outright, before the server noticed).
                        self._end_job(session, row, now, "Ended without a word: a new job took over")
                        self._mark_resume(session, row)
                        new_job = True
                    # Never back: an earlier process's description sent again
                    # (`soliton sync`) isn't the one that runs now.
                    row.started_at = max(aware(restarted), aware(row.started_at))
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
        if job is None or aware(now) - aware(job.started_at) > RECENT:
            return None
        wait = (aware(job.started_at) - aware(job.submitted_at)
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
            started_at=aware(row.started_at),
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
        job.ended_at = aware(row.ended_at or row.last_seen_at or now)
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
        new.updated_at = max(aware(old.updated_at), aware(new.updated_at))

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
        elapsed = now - aware(row.started_at)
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
