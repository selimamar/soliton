"""A run's description: its machine, tags and notes, and the runs list."""

from conftest import TOKEN
from helpers import create_run, metrics, queue_job, send


SYSTEM = {
    "hostname": "sh03-12n07.int", "os": "Rocky Linux 8.10 (Linux 4.18.0)", "python": "3.12.4",
    "cpu": "AMD EPYC 7543 32-Core Processor", "cpuCores": 8, "memoryGb": 64.0,
    "gpus": [{"name": "NVIDIA A100-SXM4-80GB", "memoryGb": 80.0}], "gpuDriver": "550.54.15",
    "torch": "2.5.1", "cuda": "12.4", "slurm": {"jobId": "12345678", "partition": "gpu"},
}


def test_the_system_a_run_trains_on_is_kept(client):
    assert create_run(client)["system"] is None, "an older logger sends none"
    assert create_run(client, system=SYSTEM)["system"] == SYSTEM
    # A description without it (e.g. from an older logger) keeps it.
    assert create_run(client)["system"] == SYSTEM
    newer = {**SYSTEM, "torch": "2.6.0"}
    assert create_run(client, system=newer)["system"]["torch"] == "2.6.0"
    assert client.get("/api/runs").json()[0]["system"] == newer


def test_system_metrics_are_ordinary_metrics(client):
    create_run(client)
    send(client, [metrics(0, **{"system/gpu.0.utilization": 97.0, "system/memory_gb": 12.5})])
    names = {s["name"] for s in client.get("/api/runs/tiny-1/metrics").json()}
    assert names == {"system/gpu.0.utilization", "system/memory_gb"}


def test_a_huge_system_description_is_rejected(client):
    body = {"name": "tiny", "system": {"cpu": "x" * 30_000}}
    assert client.put("/api/runs/tiny-1", json=body).status_code == 422


def test_a_new_run_has_no_tags_or_notes(client):
    run = create_run(client)
    assert (run["tags"], run["notes"]) == ([], "")


def test_the_app_edits_tags_and_notes(client):
    create_run(client)
    response = client.patch("/api/runs/tiny-1", json={
        "tags": [" baseline ", "cifar", "Baseline"], "notes": "LR too high?\nTry 1e-4.",
    })
    assert response.status_code == 200, response.text
    assert response.json()["tags"] == ["baseline", "cifar"], "trimmed, each once"
    assert response.json()["notes"] == "LR too high?\nTry 1e-4."

    # What's left out stays as it is.
    assert client.patch("/api/runs/tiny-1", json={"notes": ""}).json()["tags"] == ["baseline", "cifar"]
    run = client.get("/api/runs/tiny-1").json()
    assert (run["tags"], run["notes"]) == (["baseline", "cifar"], "")
    assert client.get("/api/runs").json()[0]["tags"] == ["baseline", "cifar"]


def test_tags_and_notes_from_the_logger_only_start_the_run(client):
    run = create_run(client, tags=["sweep-3"], notes="Started from a script")
    assert (run["tags"], run["notes"]) == (["sweep-3"], "Started from a script")
    client.patch("/api/runs/tiny-1", json={"tags": ["best"]})
    # The logger sends the description again (e.g. after run.watch()).
    run = create_run(client, tags=["sweep-3"], notes="Started from a script")
    assert run["tags"] == ["best"], "the app's edit wins"


def test_bad_tags_and_notes_are_rejected(client):
    create_run(client)
    for body in ({"tags": [""]}, {"tags": ["x" * 41]}, {"tags": [f"t{i}" for i in range(21)]},
                 {"notes": "x" * 10_001}):
        assert client.patch("/api/runs/tiny-1", json=body).status_code == 422, body
    assert client.patch("/api/runs/nope", json={"notes": "hi"}).status_code == 404


def test_editing_notes_is_announced_live(client):
    create_run(client)
    with client.websocket_connect("/api/live") as ws:
        ws.send_json({"type": "auth", "token": TOKEN})
        assert ws.receive_json()["type"] == "ready"
        client.patch("/api/runs/tiny-1", json={"notes": "hi"})
        message = ws.receive_json()
        assert (message["event"], message["runId"]) == ("updated", "tiny-1")


def test_deleting_a_run_deletes_its_notes(client):
    create_run(client)
    client.patch("/api/runs/tiny-1", json={"tags": ["old"], "notes": "old"})
    client.delete("/api/runs/tiny-1")
    run = create_run(client)
    assert (run["tags"], run["notes"]) == ([], "")


def test_runs_can_be_listed_by_status(client):
    create_run(client)
    queue_job(client)
    assert [r["id"] for r in client.get("/api/runs", params={"status": "queued"}).json()] == ["queued-555"]
    assert len(client.get("/api/runs").json()) == 2
    assert client.get("/api/runs", params={"status": "nope"}).status_code == 422
