"""The kept curves, and how many queries a list takes."""

from helpers import DATASET, _some_runs, create_run, metrics, send


def _queries(app, request) -> int:
    """How many SQL statements [request] costs."""
    from sqlalchemy import event

    engine = app.state.store._sessions.kw["bind"]
    count = 0

    def counted(*_):
        nonlocal count
        count += 1

    event.listen(engine, "before_cursor_execute", counted)
    try:
        request()
    finally:
        event.remove(engine, "before_cursor_execute", counted)
    return count


def test_the_runs_list_is_each_run_without_its_layers(client):
    _some_runs(client, 0, 3)
    listed = client.get("/api/runs").json()
    assert len(listed) == 6
    by_id = {run["id"]: run for run in listed}
    assert by_id["run-1"]["health"] and by_id["run-1"]["notes"] == "run 1"
    assert by_id["run-1"]["lossPreview"]
    assert by_id["sim-1"]["simulation"]["time"] == 34.5
    assert by_id["sim-1"]["simulation"]["preview"]
    for run in listed:
        alone = client.get(f"/api/runs/{run['id']}").json()
        assert alone["architecture"]["flow"], "a run's own page has its diagram"
        assert _parameters(alone["architecture"]) == _parameters(run["architecture"]) == 91
        assert run.pop("architecture")["type"] == alone.pop("architecture")["type"]
        assert run == alone


def _parameters(node: dict) -> int:
    return node.get("ownParameters", 0) + sum(map(_parameters, node.get("children", [])))


def test_a_model_without_layers_is_listed_as_it_is(client):
    for tree in ({"name": "m", "type": "Model", "ownParameters": 7, "children": []},
                 {"name": "m", "type": "Model", "ownParameters": 7}):
        create_run(client, architecture=tree)
        [run] = client.get("/api/runs").json()
        assert run["architecture"] == tree


def _agree(client, run_id="tiny-1", name="train/loss"):
    """The list, the comparison and the run's own page against its points."""
    points = client.get(f"/api/runs/{run_id}/metrics/points", params={"name": name}).json()
    values = points["values"]
    [curve] = [m for m in client.get(f"/api/runs/{run_id}/metrics").json() if m["name"] == name]
    assert [p["step"] for p in curve["points"]] == points["steps"]
    assert [p["value"] for p in curve["points"]] == values
    [run] = [r for r in client.get("/api/runs").json() if r["id"] == run_id]
    assert run["lossPreview"] == values == client.get(f"/api/runs/{run_id}").json()["lossPreview"]
    best = client.get("/api/metrics/latest", params={"names": name}).json()[run_id][name]
    finite = [v for v in values if not isinstance(v, str)]
    assert best == {"latest": values[-1], "min": min(finite, default=None)}


def test_kept_curves_follow_every_kind_of_write(client):
    """Curves stay in memory between requests; whatever changes them shows."""
    create_run(client)
    send(client, [metrics(s, train__loss=2.0 - s / 100) for s in range(10)])
    _agree(client)
    send(client, [metrics(s, train__loss=1.0 - s / 100) for s in range(10, 15)])  # More of it.
    _agree(client)
    send(client, [metrics(s, train__loss=5.0 + s) for s in (3, 14, 15)])  # Written over.
    _agree(client)
    send(client, [metrics(2, train__loss="NaN"), metrics(16, train__loss="Infinity")])
    _agree(client)
    send(client, [metrics(17, val__loss=0.5)])  # Another metric, never asked for before.
    assert {m["name"] for m in client.get("/api/runs/tiny-1/metrics").json()} == {
        "train/loss", "val/loss"}
    assert client.get("/api/metrics/latest", params={"names": "val/loss"}).json() == {
        "tiny-1": {"val/loss": {"latest": 0.5, "min": 0.5}}}
    # Gone, and made again under the same id.
    assert client.delete("/api/runs/tiny-1").status_code == 204
    assert client.get("/api/metrics/latest", params={"names": "train/loss"}).json() == {}
    create_run(client)
    [run] = client.get("/api/runs").json()
    assert run["lossPreview"] == []
    send(client, [metrics(0, train__loss=9.0)])
    _agree(client)


def test_a_kept_curve_follows_thinning(client):
    create_run(client)
    send(client, [metrics(s, train__loss=float(s % 7)) for s in range(1200)])
    before = client.get("/api/runs/tiny-1/metrics", params={"maxPoints": 5000}).json()
    assert len(before[0]["points"]) == 1200
    send(client, [{"type": "status", "status": "finished"}])
    thinned = client.post("/api/runs/tiny-1/thin").json()["run"]
    after = client.get("/api/runs/tiny-1/metrics", params={"maxPoints": 5000}).json()
    assert len(after[0]["points"]) == thinned["thinnedTo"] < 1200
    assert client.get("/api/runs/tiny-1").json()["lossPreview"] == thinned["lossPreview"]


def test_the_runs_list_costs_the_same_queries_for_more_live_runs(app, client):
    def cost(runs: int) -> int:
        client.get("/api/runs")
        for i in range(runs):
            send(client, [metrics(100, train__loss=0.1)], run_id=f"run-{i}")
        return _queries(app, lambda: client.get("/api/runs"))

    _some_runs(client, 0, 8)
    assert cost(8) == cost(2), "the points added since are read together"


def test_the_runs_list_costs_the_same_queries_for_more_runs(app, client):
    _some_runs(client, 0, 2)
    few = _queries(app, lambda: client.get("/api/runs"))
    _some_runs(client, 2, 8)
    many = _queries(app, lambda: client.get("/api/runs"))
    assert many == few, "one query per kind of detail, not per run"


def test_the_datasets_list_costs_the_same_queries_for_more_datasets_and_runs(app, client):
    def add(first: int, last: int) -> None:
        for i in range(first, last):
            create_run(client, f"gen-{i}", simulation={"tEnd": 1})
            client.put(f"/api/datasets/d{i}", json={**DATASET, "madeBy": f"gen-{i}"})
            create_run(client, f"fno-{i}", datasets=[f"d{j}" for j in range(i + 1)])

    add(0, 2)
    few = _queries(app, lambda: client.get("/api/datasets"))
    add(2, 6)
    many = _queries(app, lambda: client.get("/api/datasets"))
    assert many == few, "one query per kind of detail, not per dataset or run"
    listed = {d["id"]: d for d in client.get("/api/datasets").json()}
    assert [r["id"] for r in listed["d4"]["usedBy"]] == ["fno-4", "fno-5"]
    assert listed["d4"]["madeBy"]["id"] == "gen-4" and listed["d4"]["madeBy"]["simulation"]
    alone = client.get("/api/datasets/d4").json()
    del alone["previews"]
    assert alone == listed["d4"], "the same as on its own"


def test_the_apps_list_leaves_out_job_scripts_and_packages(client):
    repro = {"command": "python train.py", "git": {"commit": "abc"},
             "jobScript": "#!/bin/bash", "packages": ["numpy==2.1.0"]}
    create_run(client, system={"hostname": "n1", "repro": repro})
    create_run(client, "plain")
    # Scripts that read the list (soliton.runs()) get everything, as before.
    assert _by_id(client.get("/api/runs"))["tiny-1"]["system"]["repro"] == repro
    brief = _by_id(client.get("/api/runs", params={"scripts": "false"}))
    assert brief["tiny-1"]["system"] == {
        "hostname": "n1", "repro": {"command": "python train.py", "git": {"commit": "abc"}}}
    assert brief["plain"]["system"] is None
    assert client.get("/api/runs/tiny-1").json()["system"]["repro"] == repro


def _by_id(reply) -> dict:
    return {run["id"]: run for run in reply.json()}
