"""Runs as the app reads them: the list, a run's own page, its tags and
notes."""

from __future__ import annotations

from collections import defaultdict
from collections.abc import Sequence

from sqlalchemy import select
from sqlalchemy.orm import Session, defer

from ..db import (
    DatasetUseRow,
    RunAgentNoteRow,
    RunHealthRow,
    RunJobRow,
    RunNotesRow,
    RunResumeRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
    RunSystemRow,
    RunThinRow,
)
from ..floats import encode_float
from ..schemas import RunNotesIn
from .base import _change, Change, iso, SIM_TIME, StoreBase, TRAIN_LOSS

HEALTH_SHOWN = 10  # The latest problems in a run's description.


class RunsPart(StoreBase):
    def list_runs(self, status: str | None = None, *, scripts: bool = True) -> list[dict]:
        """Every run, newest first; only those with [status] if given.
        Without [scripts], each leaves out its job script and packages."""
        with self._sessions() as session:
            query = (select(RunRow).options(defer(RunRow.architecture))  # Large: see briefs.py.
                     .order_by(RunRow.started_at.desc()))
            if status is not None:
                query = query.where(RunRow.status == status)
            rows = session.scalars(query).all()
            live = {row.id for row in rows if row.status == "live"}
            result = self._runs_json(session, rows, brief=True, scripts=scripts)
        self._curves.save(self._sessions, live)
        return result

    def get_run(self, run_id: str) -> dict:
        with self._sessions() as session:
            return self._run_json(session, self._find(session, run_id))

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

    def _run_json(self, session: Session, row: RunRow) -> dict:
        """A run as the app shows it on its own page."""
        return self._runs_json(session, [row])[0]

    def _runs_json(self, session: Session, rows: Sequence[RunRow], *,
                   brief: bool = False, scripts: bool = True) -> list[dict]:
        """[rows] as the app shows them, with few queries however many runs
        there are (the runs list has hundreds). [brief]: each model as
        [brief_model] has it, for the list, which may also leave out the
        [scripts] (see [without_scripts])."""
        ids = [row.id for row in rows]
        notes = self._by_id(session, RunNotesRow, ids)
        briefs = self._briefs.of(session, ids) if brief else {}
        systems = ({row.run_id: row.info for row in self._by_id(session, RunSystemRow, ids).values()}
                   if scripts else {run_id: brief.system for run_id, brief in briefs.items()})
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
            if brief and row.id not in briefs:
                continue  # Deleted since [rows] were read.
            run_notes = notes.get(row.id)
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
                "architecture": briefs[row.id].architecture if brief else row.architecture,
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
                "system": systems.get(row.id),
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
