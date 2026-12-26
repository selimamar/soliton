"""Space: sizes, thinning, deleting and compacting."""

from helpers import big_run, create_run, layer, output, queue_job, send


def test_storage_lists_runs_largest_first(client):
    big_run(client, "big")
    big_run(client, "small", steps=10, fields=1)
    report = client.get("/api/storage").json()
    assert [r["runId"] for r in report["runs"]] == ["big", "small"]
    big = report["runs"][0]
    assert (big["points"], big["snapshots"], big["thinnedAt"]) == (3000, 3, None)
    assert big["thinnable"] and not report["runs"][1]["thinnable"], "small: nothing to thin"
    assert big["bytes"] > report["runs"][1]["bytes"] > 0
    assert report["database"]["engine"] in ("sqlite", "postgresql")
    assert report["thinPoints"] == 1000


def test_thinning_keeps_the_shape_and_the_latest_snapshot(client, notifications):
    big_run(client, "big")
    reply = client.post("/api/runs/big/thin").json()
    assert reply["freed"] > 0 and reply["run"]["thinnedAt"] and reply["run"]["thinnedTo"] == 1000
    curve = client.get("/api/runs/big/metrics/points", params={"name": "train/loss", "limit": 5000}).json()
    assert len(curve["steps"]) <= 1000
    assert curve["steps"][0] == 0 and curve["steps"][-1] == 2999, "the ends survive"
    assert "NaN" in curve["values"], "so does the spike"
    fields = client.get("/api/runs/big/fields").json()
    assert [[st["step"] for st in f["steps"]] for f in fields] == [[2]]
    row = next(r for r in client.get("/api/storage").json()["runs"] if r["runId"] == "big")
    assert row["points"] == len(curve["steps"]) and row["snapshots"] == 1
    assert not row["thinnable"], "nothing left to thin"
    assert ("big", "updated") in [(c.run_id, c.event) for c in notifications]
    again = client.post("/api/runs/big/thin").json()
    assert again["freed"] == 0, "thinning twice changes nothing"


def test_only_an_ended_run_can_be_thinned(client):
    big_run(client, "live", steps=10, status=None)
    assert client.post("/api/runs/live/thin").status_code == 409
    assert client.post("/api/runs/missing/thin").status_code == 404


def test_thinning_runs_that_ended_long_ago(client, clock):
    big_run(client, "old")
    clock.advance(days=40)
    big_run(client, "recent")
    big_run(client, "running", status=None)
    reply = client.post("/api/storage/thin", params={"olderThanDays": 30}).json()
    assert reply["thinned"] == 1 and reply["freed"] > 0
    runs = {r["runId"]: r["thinnedAt"] for r in client.get("/api/storage").json()["runs"]}
    assert runs["old"] and not runs["recent"] and not runs["running"]
    assert client.post("/api/storage/thin", params={"olderThanDays": 30}).json()["thinned"] == 0


def test_compacting_gives_space_back(client, database_url):
    big_run(client, "big", steps=20_000)
    client.post("/api/runs/big/thin")
    reply = client.post("/api/storage/compact").json()
    if database_url.startswith("sqlite"):
        assert reply["after"]["free"] == 0
        assert reply["after"]["bytes"] < reply["before"]["bytes"]
    else:
        # PostgreSQL: the tables are rewritten (VACUUM FULL), and the space
        # left inside them is an estimate that a rewrite brings down.
        assert reply["before"]["engine"] == "postgresql"
        assert isinstance(reply["before"]["free"], int) and isinstance(reply["after"]["free"], int)
        assert reply["after"]["bytes"] <= reply["before"]["bytes"]
        assert reply["after"]["free"] <= reply["before"]["free"]


def test_deleting_old_runs_at_once(client, notifications):
    big_run(client, "old-1", steps=10)
    big_run(client, "old-2", steps=10, status="crashed")
    big_run(client, "kept", steps=10)
    big_run(client, "running", steps=10, status=None)
    queue_job(client)
    client.put("/api/datasets/ns2d", json={"name": "ns2d"})
    create_run(client, "fno-1", datasets=["ns2d"])
    send(client, [{"type": "status", "status": "finished"}], run_id="fno-1")
    before = {r["runId"]: r["bytes"] for r in client.get("/api/storage").json()["runs"]}
    reply = client.post("/api/storage/delete", json={
        "runIds": ["old-1", "old-2", "old-1", "fno-1", "running", "queued-555", "missing"]})
    assert reply.status_code == 200, reply.text
    body = reply.json()
    assert body["deleted"] == 3
    assert body["skipped"] == 3, "live, queued and unknown runs stay"
    assert body["freed"] == before["old-1"] + before["old-2"] + before["fno-1"]
    left = {r["id"] for r in client.get("/api/runs").json()}
    assert left == {"kept", "running", "queued-555"}
    assert client.get("/api/runs/old-1/metrics").status_code == 404
    assert client.get("/api/datasets/ns2d").json()["usedBy"] == [], "who used it goes too"
    deleted = {c.run_id for c in notifications if c.event == "deleted"}
    assert deleted == {"old-1", "old-2", "fno-1"}
    # The same id again: nothing left to delete.
    assert client.post("/api/storage/delete", json={"runIds": ["old-1"]}).json() == {
        "deleted": 0, "freed": 0, "skipped": 1}
    create_run(client, "old-1")
    assert client.get("/api/runs/old-1").json()["currentStep"] == 0, "starts afresh"


def test_deleting_old_runs_checks_what_it_is_given(client):
    for body in ({}, {"runIds": []}, {"runIds": ["../x"]},
                 {"runIds": [f"r{i}" for i in range(10_001)]}):
        assert client.post("/api/storage/delete", json=body).status_code == 422, body
    unauthorized = client.post("/api/storage/delete", json={"runIds": ["x"]},
                               headers={"Authorization": "Bearer wrong"})
    assert unauthorized.status_code == 401


def test_deleting_a_run_deletes_its_thinning(client):
    big_run(client, "big", steps=10)
    client.post("/api/runs/big/thin")
    client.delete("/api/runs/big")
    create_run(client, "big")
    assert client.get("/api/runs/big").json()["thinnedAt"] is None


def test_deleting_a_run_deletes_its_output(client):
    create_run(client)
    send(client, [output(0, "old")])
    client.delete("/api/runs/tiny-1")
    create_run(client)
    assert client.get("/api/runs/tiny-1/output").json()["lines"] == []


def test_thinning_layer_statistics_keeps_each_curves_spike(client):
    """All of a layer's numbers share a step: an even stride missed peaks."""
    create_run(client)
    for first in range(0, 3000, 500):
        send(client, [{"type": "layers", "step": step, "layers": [
            layer("fc1", grad=1000.0 if step == 1777 else 1.0)]}
            for step in range(first, first + 500)])
    send(client, [{"type": "status", "status": "finished"}])
    before = client.get("/api/runs/tiny-1/layers", params={"maxPoints": 5000}).json()
    assert client.post("/api/runs/tiny-1/thin").status_code == 200
    [thinned] = client.get("/api/runs/tiny-1/layers", params={"maxPoints": 5000}).json()
    norms = {p["step"]: p["value"] for p in thinned["gradNorm"]["points"]}
    assert len(norms) <= 1010 < len(before[0]["gradNorm"]["points"])
    assert norms[1777] == 1000.0 and max(norms) == 2999
