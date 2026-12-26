"""The curves' previews saved in the database (CurveDigestRow), so that a
server that just started needn't read every point for the runs list."""

from __future__ import annotations

import math
import random

import pytest
from sqlalchemy import event, func, select, text
from sqlalchemy.orm import sessionmaker

from soliton_server.db import CurveDigestRow, MetricPointRow, make_engine, make_sessionmaker
from soliton_server.schemas import EventsIn, RunIn
from soliton_server.series import Series
from soliton_server.store import RunNotEnded, Store


@pytest.fixture()
def sessions(database_url) -> sessionmaker:
    sessions = make_sessionmaker(make_engine(database_url))
    yield sessions
    sessions.kw["bind"].dispose()


@pytest.fixture()
def store(sessions) -> Store:
    return Store(sessions)


def log(store: Store, run_id: str, steps, value=float, name="train/loss") -> None:
    if run_id not in {run["id"] for run in store.list_runs()}:
        store.put_run(run_id, RunIn(name=run_id))
    events = [{"type": "metrics", "step": s, "values": {name: value(s)}} for s in steps]
    store.ingest(run_id, EventsIn(events=events).events)


def reads(sessions):
    """What is read of the points' table from here on: the statements."""
    seen = []

    @event.listens_for(sessions.kw["bind"], "before_cursor_execute")
    def _(connection, cursor, statement, *_):
        if "metric_points.value" in statement:
            seen.append(statement)
    return seen


def finish(store: Store, run_id: str) -> None:
    store.ingest(run_id, EventsIn(events=[{"type": "status", "status": "finished"}]).events)


def previews(store: Store) -> dict:
    return {run["id"]: (run["lossPreview"], run["status"]) for run in store.list_runs()}


def test_a_new_start_reads_no_points_of_ended_runs(store, sessions):
    log(store, "a", range(2000))
    log(store, "b", range(2000))
    log(store, "b", [2000], lambda _: math.nan)
    log(store, "short", range(10))
    for run_id in ("a", "b", "short"):
        finish(store, run_id)
    before = previews(store)
    best = store.latest_metrics(["train/loss"])

    again = Store(sessions)
    seen = reads(sessions)
    assert previews(again) == before
    assert again.latest_metrics(["train/loss"]) == best
    assert best["b"]["train/loss"]["latest"] == "NaN"
    assert len(seen) == 1  # The short one: as quick to work out.


def test_a_live_runs_digest_is_saved_once_it_ends(store, sessions):
    log(store, "a", range(2000))
    previews(store)
    with sessions() as session:
        assert session.scalars(select(CurveDigestRow)).all() == []
    finish(store, "a")
    previews(store)
    with sessions() as session:
        assert session.scalars(select(CurveDigestRow.step)).all() == [1999]


def test_a_saved_digest_an_older_server_left_behind_is_not_used(store, sessions):
    log(store, "a", range(2000))
    finish(store, "a")
    previews(store)
    with sessions.begin() as session:  # As a server that knows nothing of digests.
        session.execute(MetricPointRow.__table__.insert(), [
            {"run_id": "a", "name": "train/loss", "step": 2000, "value": -5.0, "code": 0}])
    assert Store(sessions).latest_metrics(["train/loss"])["a"]["train/loss"]["min"] == -5
    previews(Store(sessions))  # Saves it anew, in the old one's place.
    assert Store(sessions).latest_metrics(["train/loss"])["a"]["train/loss"]["min"] == -5


def test_no_digest_is_saved_while_its_run_is_written_to(store, sessions):
    log(store, "a", range(2000))
    finish(store, "a")
    curves = store._curves
    with sessions() as session:
        curves.digests(session, [("a", "train/loss")])
    with curves.writing(["a"]):
        curves.save(sessions)
    with sessions() as session:
        assert session.scalars(select(CurveDigestRow)).all() == []
    curves.save(sessions)
    with sessions() as session:
        assert len(session.scalars(select(CurveDigestRow)).all()) == 1


def test_the_list_works_when_digests_cannot_be_saved(store, sessions):
    log(store, "a", range(2000))
    finish(store, "a")
    with sessions.begin() as session:
        session.execute(text("DROP TABLE curve_digests"))
        session.execute(text("CREATE TABLE curve_digests (run_id TEXT, name TEXT, step INTEGER, digest TEXT, "
                             "CHECK (step < 0))"))
    assert len(previews(store)["a"][0]) == 60


def test_saved_digests_agree_with_the_points_after_random_changes(store, sessions):
    """Runs that end, go on (from an earlier step too), are thinned or
    deleted, with a new start of the server at any time."""
    rng = random.Random(5)
    last: dict[str, int] = {}
    for turn in range(120):
        run_id = f"r{rng.randrange(4)}"
        what = rng.choice(["log", "log", "log", "back", "finish", "finish", "thin", "delete", "restart"])
        if what in ("log", "back"):
            start = last.get(run_id, 0)
            if what == "back":
                start = max(0, start - rng.randrange(1, 400))
            log(store, run_id, range(start, start + rng.choice([1, 300, 900])),
                lambda _: rng.gauss(0, 1))
            with sessions() as session:
                last[run_id] = session.scalar(select(func.max(MetricPointRow.step))
                                              .where(MetricPointRow.run_id == run_id)) + 1
        elif what == "restart":
            store = Store(sessions)
        elif run_id in last:
            if what == "finish":
                finish(store, run_id)
            elif what == "delete":
                store.delete_run(run_id)
                del last[run_id]
            else:
                try:
                    store.thin_run(run_id, 600)
                except RunNotEnded:
                    pass
        if turn % 2:
            continue
        shown = previews(store)
        with sessions() as session:
            for run_id in last:
                rows = session.execute(
                    select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                    .where(MetricPointRow.run_id == run_id, MetricPointRow.name == "train/loss")
                    .order_by(MetricPointRow.step)).all()
                assert shown[run_id][0] == list(Series.of(rows).digest().preview), (turn, run_id)
