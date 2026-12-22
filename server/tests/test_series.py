"""The curves kept in memory between requests (series.py)."""

from __future__ import annotations

import math
import random

import pytest
from sqlalchemy.orm import sessionmaker

from soliton_server.db import make_engine, make_sessionmaker
from soliton_server.schemas import EventsIn, RunIn
from soliton_server.series import Series, SeriesCache
from soliton_server.store import Store


@pytest.fixture()
def sessions(tmp_path) -> sessionmaker:
    return make_sessionmaker(make_engine(f"sqlite:///{tmp_path / 'runs.db'}"))


@pytest.fixture()
def store(sessions) -> Store:
    store = Store(sessions)
    for run_id in ("a", "b"):
        store.put_run(run_id, RunIn(name=run_id))
    return store


def log(store: Store, run_id: str, steps, value=float, name="loss") -> None:
    events = [{"type": "metrics", "step": s, "values": {name: value(s)}} for s in steps]
    store.ingest(run_id, EventsIn(events=events).events)


def test_a_digest_has_the_latest_the_lowest_finite_value_and_a_preview():
    rows = [(0, 3.0, 0), (1, None, 1), (2, 1.0, 0), (3, None, 2)]
    digest = Series.of(rows).digest()
    assert digest.latest == math.inf and digest.min == 1.0
    assert digest.preview[0] == 3.0 and math.isnan(digest.preview[1])
    assert Series.of([(0, None, 1)]).digest().min is None
    assert Series.empty().digest() is None


def test_what_was_read_while_a_write_was_under_way_is_not_kept(store, sessions):
    log(store, "a", range(5))
    cache = SeriesCache()
    with sessions() as session:
        # The write is announced between the read and its use.
        loading = cache._load(session, [("a", "loss")], keep={"a"})
        _, version, series = next(loading)
        log(store, "a", [2], value=lambda s: -1.0)
        cache.changed("a", {"loss": 2})
        cache._keep(("a", "loss"), version, series)
        assert cache.series(session, "a", ["loss"])["loss"].values[2] == -1.0
        assert cache.digests(session, [("a", "loss")])[("a", "loss")].min == -1.0


def test_only_the_points_added_since_are_read(store, sessions):
    log(store, "a", range(5))
    cache = SeriesCache()
    with sessions() as session:
        first = cache.series(session, "a", ["loss"])["loss"]
        log(store, "a", range(5, 8))
        cache.changed("a", {"loss": 5})
        grown = cache.series(session, "a", ["loss"])["loss"]
    assert list(grown.steps) == list(range(8)) and list(grown.values) == [float(s) for s in range(8)]
    assert len(first) == 5, "a curve another request holds doesn't change"


def test_whole_curves_are_kept_up_to_a_limit_digests_always(store, sessions):
    log(store, "a", range(6))
    log(store, "b", range(6))
    cache = SeriesCache(kept_points=8)
    wanted = [("a", "loss"), ("b", "loss"), ("b", "never")]
    with sessions() as session:
        found = cache.digests(session, wanted, live={"a", "b"})
        assert set(found) == set(wanted[:2])
        assert list(cache._series) == [("b", "loss")] and cache._points == 6
        assert cache.digests(session, wanted) == found
        cache.changed("b")
        assert cache._points == 0


def test_the_cache_agrees_with_the_database_after_many_random_writes(store, sessions):
    random.seed(5)
    names = ["loss", "lr", "val"]
    for _ in range(60):
        run_id, name = random.choice("ab"), random.choice(names)
        start = random.randrange(0, 60)
        log(store, run_id, range(start, start + random.randrange(1, 9)),
            value=lambda s: random.choice([random.random(), math.nan, -math.inf]), name=name)
        if random.random() < 0.5:
            continue  # Several writes between two reads.
        latest, fresh = store.latest_metrics(names), Store(sessions)
        assert latest == fresh.latest_metrics(names)
        assert store.metrics("a", 20) == fresh.metrics("a", 20)
        assert store.list_runs() == fresh.list_runs()
