"""Runs: what loggers send, and what the app and agents read back."""

from __future__ import annotations

from typing import Annotated, Literal, Optional

from fastapi import APIRouter, Depends, Header, HTTPException, Query, Request
from fastapi.responses import Response

from ..auth import JOB_TOKEN_REFUSED, Authorization
from ..schemas import EventsIn, RunIn, RunNotesIn
from ..store import RunNotEnded, RunNotLive
from .api import Api, MaxPoints, RunId, plain

# Full-resolution reads (`soliton.runs()`), a page at a time.
PageSize = Annotated[int, Query(ge=1, le=50_000)]
# The key a logger made for its run (see Store._check_writer).
RunKey = Annotated[Optional[str], Header(alias="X-Run-Key", max_length=200)]


def _job_reply(run: dict) -> dict:
    """What the job token gets back for a run it wrote: not what's in it
    (tags and notes written in the app, or carried over from a queued job
    it took the place of). The logger reads nothing more."""
    return {"id": run["id"], "status": run["status"]}


def _queued_for_job(run: dict) -> dict:
    """A queued run as the job token lists it (`soliton queue`)."""
    system = run.get("system") or {}
    return {
        "id": run["id"],
        "status": run["status"],
        "name": run.get("name"),
        "project": run.get("project"),
        "host": run.get("host"),
        "startedAt": run.get("startedAt"),
        "system": {key: system[key] for key in ("slurm", "agent") if key in system},
    }


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    store, agents, access = api.store, api.agents, api.access
    auth = [Depends(access.require_token)]
    readers = [Depends(access.require_reader)]

    @router.get("/api/runs")
    def list_runs(
        request: Request,
        status: Optional[Literal["queued", "live", "finished", "crashed"]] = None,
        scripts: bool = True,
        authorization: Authorization = None,
    ):
        """Every run, newest first; `scripts=false` (the app's list) leaves
        out their job scripts and packages. The job token: queued jobs only
        (`soliton queue`); agent tokens: all."""
        who = access.identify(request, authorization)
        if who.access == "job" and status != "queued":
            raise HTTPException(status_code=403, detail=JOB_TOKEN_REFUSED)
        runs = store.list_runs(status, scripts=scripts)
        if who.access == "job":
            # Only what `soliton queue` needs: which Slurm job each is.
            # Notes, tags, settings and the rest stay unread.
            return [_queued_for_job(run) for run in runs]
        return plain(runs)

    @router.get("/api/runs/{run_id}", dependencies=readers)
    def get_run(run_id: RunId):
        return plain(store.get_run(run_id))

    @router.put("/api/runs/{run_id}")
    def put_run(run_id: RunId, body: RunIn, role: str = Depends(access.require_writer),
                x_run_key: RunKey = None):
        """With the job token, an existing run only with its key (X-Run-Key)."""
        run, changes = store.put_run(run_id, body, role, x_run_key)
        api.publish(changes)
        reply = run if role != "job" else _job_reply(run)
        if changes and changes[0].event == "created" and not body.queued:
            agents.run_started(run)
            if (run.get("system") or {}).get("agent"):
                api.agents_changed("activity")
        if any(change.event == "deleted" for change in changes):
            # The run took the place of its queued job, whose board links
            # now point at it: have the app reload the board.
            api.broadcast({"type": "board", "event": "updated"})
        return reply

    @router.patch("/api/runs/{run_id}", dependencies=auth)
    def update_run_notes(run_id: RunId, body: RunNotesIn):
        """Tags and notes, edited in the app."""
        run, change = store.update_notes(run_id, body)
        api.publish([change])
        return run

    @router.post("/api/runs/{run_id}/stop", dependencies=auth)
    def stop_run(run_id: RunId):
        """Asks a live run to stop (the app's Stop button): its logger hears
        of it on its next upload, through run.should_stop()."""
        try:
            run, change = store.request_stop(run_id)
        except RunNotLive:
            raise HTTPException(status_code=409, detail="Only a live run can be stopped")
        api.publish([change])
        return run

    @router.post("/api/runs/{run_id}/thin", dependencies=auth)
    def thin_run(run_id: RunId, maxPoints: MaxPoints = 1000):
        """Thins out an ended run to save space (Store.thin_run)."""
        try:
            run, freed, change = store.thin_run(run_id, maxPoints)
        except RunNotEnded:
            raise HTTPException(status_code=409, detail="Only a run that has ended can be thinned")
        api.publish([change])
        return {"run": run, "freed": freed}

    @router.delete("/api/runs/{run_id}", dependencies=auth)
    def delete_run(run_id: RunId):
        api.publish([store.delete_run(run_id)])
        return Response(status_code=204)

    @router.post("/api/runs/{run_id}/events")
    def post_events(run_id: RunId, body: EventsIn, role: str = Depends(access.require_writer),
                    x_run_key: RunKey = None):
        api.publish(store.ingest(run_id, body.events, role, x_run_key))
        # The logger's cue for run.should_stop().
        stop = store.stop_requested(run_id)
        return {"accepted": len(body.events), **({"stop": True} if stop else {})}

    @router.get("/api/runs/{run_id}/metrics", dependencies=readers)
    def metrics(run_id: RunId, maxPoints: MaxPoints = 1000):
        return plain(store.metrics(run_id, maxPoints))

    @router.get("/api/runs/{run_id}/metrics/points", dependencies=readers)
    def metric_points(run_id: RunId, name: Annotated[str, Query(min_length=1, max_length=200)],
                      after: Annotated[int, Query(ge=-1)] = -1, limit: PageSize = 10_000):
        return plain(store.metric_points(run_id, name, after, limit))

    @router.get("/api/runs/{run_id}/metrics/summary", dependencies=readers)
    def metric_summary(run_id: RunId):
        return store.metric_summary(run_id)

    @router.get("/api/runs/{run_id}/layers", dependencies=readers)
    def layers(run_id: RunId, maxPoints: MaxPoints = 500):
        return plain(store.layers(run_id, maxPoints))

    @router.get("/api/runs/{run_id}/grad-norms", dependencies=readers)
    def grad_norms(run_id: RunId):
        return store.grad_norms(run_id)

    @router.get("/api/runs/{run_id}/images", dependencies=readers)
    def images(run_id: RunId):
        return store.images(run_id)

    @router.get("/api/runs/{run_id}/images/snapshot", dependencies=readers)
    def image(run_id: RunId, name: Annotated[str, Query(min_length=1, max_length=200)],
              step: Annotated[Optional[int], Query(ge=0)] = None):
        return plain(store.image(run_id, name, step))

    @router.get("/api/runs/{run_id}/fields", dependencies=readers)
    def fields(run_id: RunId):
        """The logged fields and their steps (no data)."""
        return plain(store.fields(run_id))

    @router.get("/api/runs/{run_id}/fields/snapshot", dependencies=readers)
    def field_snapshot(
        run_id: RunId,
        name: Annotated[str, Query(min_length=1, max_length=200)],
        step: Annotated[Optional[int], Query(ge=0)] = None,
    ):
        """One snapshot of a field (the latest without [step])."""
        return plain(store.field_snapshot(run_id, name, step))

    @router.get("/api/runs/{run_id}/evals", dependencies=readers)
    def evals(run_id: RunId):
        """Validation-set summaries (run.log_eval), per name and step."""
        return plain(store.items(run_id, "eval"))

    @router.get("/api/runs/{run_id}/output", dependencies=readers)
    def output(run_id: RunId):
        """The latest lines the run's script printed (its output and errors)."""
        return plain(store.output(run_id))

    @router.get("/api/runs/{run_id}/curves", dependencies=readers)
    def curves(run_id: RunId):
        """Curves (run.log_curve), per name and step."""
        return plain(store.items(run_id, "curve"))

    @router.get("/api/metrics/latest", dependencies=readers)
    def latest_metrics(names: Annotated[str, Query(min_length=1, max_length=2000)]):
        """For sweeps: {run id: {metric: {latest, min}}} for the
        comma-separated metric [names] (at most 20)."""
        wanted = [n.strip() for n in names.split(",") if n.strip()][:20]
        return plain(store.latest_metrics(wanted))

    return router
