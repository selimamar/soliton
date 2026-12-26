"""What is kept in memory between requests: curves (series.py) and the runs
list's descriptions (store/briefs.py)."""

from __future__ import annotations

import math
import random

import pytest
from sqlalchemy.orm import sessionmaker

from soliton_server.db import make_engine, make_sessionmaker
from soliton_server.schemas import EventsIn, RunIn
from soliton_server.series import LayerCache, Series, SeriesCache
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


def log_layers(store: Store, run_id: str, steps, names, value=float) -> None:
    def layer(name, step):
        return {"layerName": name, "activationMean": value(step), "activationStd": 1.0,
                "gradNorm": None if step % 3 == 0 else value(step), "deadFraction": 0.0,
                "activationHistogram": {"min": 0, "max": 1, "counts": [1], "zeroCount": 0}}
    store.ingest(run_id, EventsIn(events=[
        {"type": "layers", "step": s, "layers": [layer(n, s) for n in names]} for s in steps]).events)


def test_only_the_layer_steps_added_since_are_read(store, sessions):
    log_layers(store, "a", range(5), ["fc1", "fc2"])
    cache = LayerCache()
    with sessions() as session:
        first = cache.curves(session, "a", ["fc1", "fc2"])
        assert cache.curves(session, "a", ["fc1", "fc2"]) is first, "nothing new: nothing read"
        log_layers(store, "a", range(5, 8), ["fc1", "fc2", "fc3"])  # And a new layer.
        cache.changed("a", 5)
        grown = cache.curves(session, "a", ["fc1", "fc2", "fc3"])
    assert list(grown["fc1"]["activationMean"].steps) == list(range(8))
    assert list(grown["fc1"]["gradNorm"].steps) == [1, 2, 4, 5, 7], "missing where it wasn't logged"
    assert list(grown["fc3"]["activationMean"].steps) == [5, 6, 7]
    assert len(first["fc1"]["activationMean"]) == 5, "one another request holds doesn't change"


def test_layer_curves_read_during_a_write_are_not_kept_and_the_limit_holds(store, sessions):
    log_layers(store, "a", range(4), ["fc1"])  # 4 + 4 + 2 values.
    log_layers(store, "b", range(4), ["fc1"])
    cache = LayerCache(kept_values=15)
    with sessions() as session:
        curves = cache.curves(session, "a", ["fc1"])
        cache.changed("a", 2)
        cache._keep("a", 0, 3, curves)  # Read before that write.
        assert not cache._runs and cache._values == 0
        cache.curves(session, "a", ["fc1"])
        cache.curves(session, "b", ["fc1"])
        assert list(cache._runs) == ["b"] and cache._values == 10


def test_the_layers_agree_with_the_database_after_many_random_writes(store, sessions):
    random.seed(7)
    end = {"a": 0, "b": 0}
    for i in range(60):
        run_id = random.choice("ab")
        # Mostly the next steps; now and then over earlier ones.
        start = end[run_id] if random.random() < 0.8 else random.randrange(0, end[run_id] + 1)
        steps = range(start, start + random.randrange(1, 6))
        end[run_id] = max(end[run_id], steps[-1] + 1)
        log_layers(store, run_id, steps, random.sample(["fc1", "fc2", "fc3"], random.randrange(1, 4)),
                   value=lambda s: random.choice([random.random(), math.nan, math.inf]))
        if i == 40:
            store.ingest("a", EventsIn(events=[{"type": "status", "status": "finished"}]).events)
            store.thin_run("a", 8)
        assert store.layers(run_id, 20) == Store(sessions).layers(run_id, 20)
    store.delete_run("b")
    store.put_run("b", RunIn(name="b"))
    assert store.layers("b", 20) == []


def test_the_list_follows_every_change_to_a_runs_description(store, sessions):
    def agree() -> dict:
        assert store.list_runs() == Store(sessions).list_runs()
        listed = store.list_runs(scripts=False)
        assert listed == Store(sessions).list_runs(scripts=False)
        return {run["id"]: run for run in listed}

    def model(size: int) -> dict:
        return {"name": "net", "type": "Net", "ownParameters": 0, "children": [
            {"name": "fc", "type": "Linear", "ownParameters": size, "children": []}]}

    slurm = {"slurm": {"jobId": "7", "reason": "Priority"}, "repro": {"jobScript": "x", "git": "abc"}}
    agree()
    store.put_run("a", RunIn(name="a", architecture=model(5), system=slurm))
    listed = agree()["a"]
    assert listed["architecture"]["children"][0]["ownParameters"] == 5
    assert listed["system"] == {**slurm, "repro": {"git": "abc"}}
    store.put_run("a", RunIn(name="a", architecture=model(9)))
    assert agree()["a"]["architecture"]["children"][0]["ownParameters"] == 9
    store.put_run("q", RunIn(name="q", queued=True, system=slurm))
    agree()
    store.put_run("q", RunIn(name="q", queued=True, system={"slurm": {"jobId": "7", "reason": "Resources"}}))
    assert agree()["q"]["system"]["slurm"]["reason"] == "Resources"
    store.put_run("c", RunIn(name="c", system=slurm))  # Takes the queued job's place.
    assert set(agree()) == {"a", "b", "c"}
    store.delete_run("a")
    store.put_run("a", RunIn(name="a"))
    assert agree()["a"]["system"] is None
    store.ingest("c", EventsIn(events=[{"type": "status", "status": "finished"}]).events)
    store.delete_runs(["c"])
    assert set(agree()) == {"a", "b"}


def test_a_description_read_during_a_write_is_not_kept(store, sessions, monkeypatch):
    cache = store._briefs
    read = cache._read

    def read_then_changed(session, run_ids):
        rows = list(read(session, run_ids))
        cache.changed("a")
        return rows

    cache.changed("a")
    cache.changed("b")
    monkeypatch.setattr(cache, "_read", read_then_changed)
    store.list_runs()
    assert set(cache._kept) == {"b"}
