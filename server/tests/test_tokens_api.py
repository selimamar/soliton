"""The main and job tokens, run keys, and strangers."""

import pytest
from fastapi.testclient import TestClient

from conftest import AUTH, TOKEN
from helpers import create_run, job_client, metrics, output, queue_job, send


def test_a_job_token_can_only_add_runs_and_data(app, client):
    assert client.get("/api/session").json()["jobToken"] is False
    token = client.post("/api/job-token").json()["token"]
    assert client.get("/api/session").json()["jobToken"] is True
    create_run(client, "other")
    with job_client(app, token) as job:
        # What a job's logger does, and `soliton queue`:
        create_run(job)
        send(job, [metrics(1, train__loss=1.0)])
        assert job.put("/api/datasets/ns2d", json={"name": "ns2d"}).status_code == 200
        assert job.get("/api/runs", params={"status": "queued"}).status_code == 200
        # Everything else is refused, with why.
        for method, path in [
            ("GET", "/api/runs"), ("GET", "/api/runs/other"), ("GET", "/api/runs/other/metrics"),
            ("GET", "/api/runs/other/output"), ("GET", "/api/datasets"),
            ("GET", "/api/runs/other/metrics/points?name=train/loss"),
            ("GET", "/api/runs/other/metrics/summary"),
            ("GET", "/api/runs/other/images"),
            ("GET", "/api/runs/other/images/snapshot?name=x"),
            ("PATCH", "/api/runs/other"), ("DELETE", "/api/runs/other"),
            ("DELETE", "/api/datasets/ns2d"), ("GET", "/api/session"),
            ("POST", "/api/job-token"), ("DELETE", "/api/job-token"),
            ("POST", "/api/storage/delete"),
        ]:
            response = job.request(method, path, json={"notes": "x"} if method == "PATCH" else None)
            assert response.status_code == 403, (method, path, response.status_code)
            assert "job token" in response.json()["detail"]
        with pytest.raises(Exception):
            with job.websocket_connect("/api/live") as ws:
                ws.send_json({"type": "auth", "token": token})
                assert ws.receive_json()["type"] == "error"
                ws.receive_json()
    assert client.get("/api/runs/tiny-1").json()["currentStep"] == 1


def test_a_new_job_token_replaces_the_old_and_turning_it_off_refuses_it(app, client):
    old = client.post("/api/job-token").json()["token"]
    new = client.post("/api/job-token").json()["token"]
    with job_client(app, old) as job:
        assert job.put("/api/runs/x", json={"name": "x"}).status_code == 401
    with job_client(app, new) as job:
        assert job.put("/api/runs/x", json={"name": "x"}).status_code == 200
    assert client.delete("/api/job-token").status_code == 204
    assert client.get("/api/session").json()["jobToken"] is False
    with job_client(app, new) as job:
        assert job.put("/api/runs/y", json={"name": "y"}).status_code == 401


def test_the_job_token_survives_a_restart_and_only_its_hash_is_kept(app, client):
    from soliton_server.app import create_app

    token = client.post("/api/job-token").json()["token"]
    assert token not in str(app.state.store.setting("jobTokenHash"))
    restarted = create_app(app.state.settings, stale_check_seconds=0)
    with job_client(restarted, token) as job:
        assert job.put("/api/runs/z", json={"name": "z"}).status_code == 200


def test_rotating_the_main_token_retires_the_old_one(app, client):
    new = client.post("/api/token/rotate").json()["token"]
    assert client.get("/api/runs").status_code == 401, "the old token stops working at once"
    with job_client(app, new) as fresh:
        assert fresh.get("/api/runs").status_code == 200


def test_a_rotated_token_survives_a_restart_even_with_the_old_one_still_configured(app, client):
    from soliton_server.app import create_app

    new = client.post("/api/token/rotate").json()["token"]
    restarted = create_app(app.state.settings, stale_check_seconds=0)  # Still configured: the old one.
    with job_client(restarted, TOKEN) as old, job_client(restarted, new) as fresh:
        assert old.get("/api/runs").status_code == 401
        assert fresh.get("/api/runs").status_code == 200


def test_a_token_the_admin_sets_on_purpose_replaces_a_rotated_one(app, client):
    from dataclasses import replace as with_fields

    from soliton_server.app import create_app

    rotated = client.post("/api/token/rotate").json()["token"]
    chosen = create_app(with_fields(app.state.settings, token="set-by-hand-0123456789"), stale_check_seconds=0)
    with job_client(chosen, "set-by-hand-0123456789") as by_hand, job_client(chosen, rotated) as old:
        assert by_hand.get("/api/runs").status_code == 200
        assert old.get("/api/runs").status_code == 401


def test_rotating_rewrites_the_token_file_privately(app, client, tmp_path):
    import os
    import stat
    from dataclasses import replace as with_fields

    from soliton_server.app import create_app

    token_file = tmp_path / "token"
    token_file.write_text(TOKEN + "\n")
    served = create_app(with_fields(app.state.settings, token_file=token_file), stale_check_seconds=0)
    with TestClient(served, headers=AUTH) as c:
        new = c.post("/api/token/rotate").json()["token"]
    assert token_file.read_text().strip() == new
    assert stat.S_IMODE(os.stat(token_file).st_mode) == 0o600


def test_live_connections_made_with_the_old_token_are_closed(client):
    with client.websocket_connect("/api/live") as ws:
        ws.send_json({"type": "auth", "token": TOKEN})
        assert ws.receive_json()["type"] == "ready"
        client.post("/api/token/rotate")
        assert ws.receive_json() == {"type": "error", "message": "The token changed"}


def test_the_job_token_cannot_rotate_the_main_token(app, client):
    job = client.post("/api/job-token").json()["token"]
    with job_client(app, job) as c:
        assert c.post("/api/token/rotate").status_code == 403


def test_wrong_tokens_from_one_address_are_throttled(app):
    from soliton_server.auth import AUTH_FAILURES_ALLOWED

    with TestClient(app) as anonymous:
        assert anonymous.get("/api/runs").status_code == 401  # No token: not counted.
        for _ in range(AUTH_FAILURES_ALLOWED):
            wrong = anonymous.get("/api/runs", headers={"Authorization": "Bearer guess-0123456789"})
            assert wrong.status_code == 401
        # Then wrong tokens get 429...
        throttled = anonymous.get("/api/runs", headers={"Authorization": "Bearer guess-9876543210"})
        assert throttled.status_code == 429
        assert throttled.headers["Retry-After"] == "60"
        assert anonymous.get("/api/health").status_code == 200
        # ...but the right one still gets in: a cluster's jobs share one
        # address, and one job with an old token mustn't lock out the rest.
        assert anonymous.get("/api/runs", headers=AUTH).status_code == 200
        with anonymous.websocket_connect("/api/live") as ws:
            ws.send_json({"type": "auth", "token": TOKEN})
            assert ws.receive_json()["type"] == "ready"


def test_an_empty_bearer_token_is_never_accepted(client):
    assert client.get("/api/runs", headers={"Authorization": "Bearer "}).status_code == 401
    assert client.get("/api/runs", headers={"Authorization": ""}).status_code == 401


def test_oversized_bodies_are_refused(app):
    from dataclasses import replace as with_fields

    from soliton_server.app import create_app

    small = create_app(with_fields(app.state.settings, max_body_bytes=1000), stale_check_seconds=0)
    with TestClient(small, headers=AUTH) as c:
        body = {"name": "x", "notes": "n" * 2000}
        assert c.put("/api/runs/big", json=body).status_code == 413

        def chunks():  # No Content-Length: cut off as it arrives.
            yield b'{"name": "x", "notes": "'
            for _ in range(10):
                yield b"n" * 500
            yield b'"}'

        assert c.put("/api/runs/big", content=chunks(),
                     headers={"Content-Type": "application/json"}).status_code == 413
        assert c.put("/api/runs/small", json={"name": "x"}).status_code == 200


def test_with_the_job_token_a_run_changes_only_with_its_key(app, client):
    token = client.post("/api/job-token").json()["token"]
    mine, theirs = {"X-Run-Key": "key-of-mine-0123456789"}, {"X-Run-Key": "someone-else-0123456789"}
    body = {"name": "tiny"}
    events = {"events": [metrics(1, train__loss=1.0)]}
    with job_client(app, token) as job:
        assert job.put("/api/runs/keyed", json=body, headers=mine).status_code == 200
        assert job.post("/api/runs/keyed/events", json=events, headers=mine).status_code == 200
        # A leaked job token, without the key or with another: refused, with why.
        for headers in ({}, theirs):
            refused = job.put("/api/runs/keyed", json={"name": "hijacked"}, headers=headers)
            assert refused.status_code == 403 and "run key" in refused.json()["detail"]
            assert job.post("/api/runs/keyed/events", json=events, headers=headers).status_code == 403
    assert client.get("/api/runs/keyed").json()["name"] == "tiny"
    # The main token may change any run.
    assert client.put("/api/runs/keyed", json={"name": "renamed"}).status_code == 200


def test_runs_from_before_keys_stay_writable_only_while_running(app, client):
    token = client.post("/api/job-token").json()["token"]
    create_run(client, "old-live")  # No key: an older logger.
    create_run(client, "old-done")
    send(client, [{"type": "status", "status": "finished"}], run_id="old-done")
    key = {"X-Run-Key": "first-key-sent-0123456789"}
    with job_client(app, token) as job:
        # Still running: its (older) logger keeps going; a first key claims it.
        assert job.post("/api/runs/old-live/events", json={"events": [metrics(1, train__loss=1.0)]}).status_code == 200
        assert job.put("/api/runs/old-live", json={"name": "tiny"}, headers=key).status_code == 200
        assert job.put("/api/runs/old-live", json={"name": "tiny"}).status_code == 403
        # Ended: only the main token can change it.
        assert job.put("/api/runs/old-done", json={"name": "x"}, headers=key).status_code == 403


def test_soliton_queue_updates_queued_jobs_without_their_keys(app, client):
    token = client.post("/api/job-token").json()["token"]
    queued = {"name": "waiting", "host": "Sherlock", "queued": True,
              "system": {"slurm": {"jobId": "42"}}}
    with job_client(app, token) as job:
        # `soliton sbatch` makes a placeholder without a key.
        assert job.put("/api/runs/q", json=queued).status_code == 200
        refresh = {**queued, "updateOnly": True, "host": "elsewhere",
                   "system": {"slurm": {"jobId": "999", "reason": "Priority"}, "gpu": "x"}}
        assert job.put("/api/runs/q", json=refresh).status_code == 200
        run = client.get("/api/runs/q").json()
        # Only what Slurm says of the job changes: not which job it is.
        assert run["system"]["slurm"] == {"jobId": "42", "reason": "Priority"}
        assert run["host"] == "Sherlock" and "gpu" not in run["system"]
        cancelled = {"events": [{"type": "status", "status": "crashed", "message": "Cancelled"}]}
        assert job.post("/api/runs/q/events", json=cancelled).status_code == 200
        # But not the description itself, nor once it ended.
        assert job.put("/api/runs/q", json={"name": "x"}).status_code == 403


def test_a_queued_run_with_a_key_needs_it_even_for_soliton_queue(app, client):
    token = client.post("/api/job-token").json()["token"]
    queued = {"name": "continued", "queued": True, "system": {"slurm": {"jobId": "42"}}}
    key = {"X-Run-Key": "sbatch-id-made-this-0123456789"}
    cancelled = {"events": [{"type": "status", "status": "crashed", "message": "Cancelled"}]}
    with job_client(app, token) as job:
        assert job.put("/api/runs/q", json=queued, headers=key).status_code == 200
        refresh = {**queued, "updateOnly": True, "system": {"slurm": {"jobId": "7"}}}
        assert job.put("/api/runs/q", json=refresh).status_code == 403
        assert job.post("/api/runs/q/events", json=cancelled).status_code == 403
        assert client.get("/api/runs/q").json()["status"] == "queued"
        assert job.put("/api/runs/q", json=refresh, headers=key).status_code == 200
        assert job.post("/api/runs/q/events", json=cancelled, headers=key).status_code == 200


def test_a_job_token_cant_take_over_a_queued_run_with_a_key(app, client):
    token = client.post("/api/job-token").json()["token"]
    slurm = {"slurm": {"jobId": "77"}}
    key = {"X-Run-Key": "the-owners-key-0123456789"}
    with job_client(app, token) as job:
        assert job.put("/api/runs/mine", json={"name": "mine", "queued": True, "system": slurm},
                       headers=key).status_code == 200
    client.patch("/api/runs/mine", json={"tags": ["secret"], "notes": "private note"})
    with job_client(app, token) as job:
        reply = job.put("/api/runs/thief", json={"name": "thief", "system": slurm},
                        headers={"X-Run-Key": "thiefs-key-0123456789"})
        assert reply.status_code == 200
        assert "private note" not in reply.text and "secret" not in reply.text
    mine = client.get("/api/runs/mine").json()
    assert mine["status"] == "queued" and mine["notes"] == "private note"


def test_a_job_token_reads_nothing_back_from_what_it_writes(app, client):
    token = client.post("/api/job-token").json()["token"]
    create_run(client, "user-run", datasets=["ns2d"])
    client.put("/api/datasets/ns2d", json={"name": "ns2d"})
    queue_job(client)
    client.patch("/api/runs/queued-555", json={"tags": ["secret"], "notes": "private note"})
    with job_client(app, token) as job:
        listed = job.get("/api/runs", params={"status": "queued"})
        assert listed.status_code == 200
        [queued] = listed.json()
        assert queued["system"]["slurm"]["jobId"]
        assert "notes" not in queued and "tags" not in queued and "hyperparameters" not in queued
        dataset = job.put("/api/datasets/ns2d", json={"name": "ns2d", "madeBy": "user-run"})
        assert dataset.status_code == 200 and dataset.json() == {"id": "ns2d"}
        run = job.put("/api/runs/job-run", json={"name": "job"},
                      headers={"X-Run-Key": "a-key-0123456789abcdef"})
        assert run.json() == {"id": "job-run", "status": "live"}


def test_a_new_main_token_can_revoke_agent_tokens_and_the_job_token(app, client):
    job = client.post("/api/job-token").json()["token"]
    agent = client.post("/api/agent-tokens", json={"name": "minted"}).json()["token"]
    kept = client.post("/api/token/rotate").json()
    assert kept["revoked"] == {"agentTokens": 0, "jobToken": False}
    with job_client(app, kept["token"]) as fresh:
        reply = fresh.post("/api/token/rotate", json={"revokeOthers": True}).json()
    assert reply["revoked"] == {"agentTokens": 1, "jobToken": True}
    with job_client(app, agent) as a, job_client(app, job) as j:
        assert a.get("/api/runs").status_code == 401
        assert j.put("/api/runs/x", json={"name": "x"}).status_code == 401


def test_a_made_up_key_doesnt_widen_what_a_queue_refresh_may_change(app, client):
    token = client.post("/api/job-token").json()["token"]
    queue_job(client)
    with job_client(app, token) as job:
        reply = job.put("/api/runs/queued-555", headers={"X-Run-Key": "made-up-0123456789"}, json={
            "name": "hijacked", "host": "elsewhere", "queued": True,
            "system": {"slurm": {"jobId": "555", "reason": "Resources"}}})
        assert reply.status_code == 200
    run = client.get("/api/runs/queued-555").json()
    assert (run["name"], run["host"]) == ("tiny", "Sherlock")
    assert run["system"]["slurm"]["reason"] == "Resources"


def test_a_large_body_needs_a_good_token_before_it_is_read(app, client):
    from soliton_server.auth import AUTH_FAILURES_ALLOWED
    from soliton_server.middleware import STRANGER_BYTES

    large = {"name": "x", "hyperparameters": {"note": "n" * STRANGER_BYTES}}
    job = client.post("/api/job-token").json()["token"]
    with TestClient(app) as anyone:
        reply = anyone.put("/api/runs/big", json=large)
        assert (reply.status_code, reply.json()) == (401, {"detail": "Missing or wrong token"})
        assert anyone.put("/api/runs/big", json=large, headers=AUTH).status_code == 200

        def chunks():
            yield b'{"name": "x", "notes": "'
            for _ in range(20):
                yield b"n" * 5000
            yield b'"}'

        assert anyone.put("/api/runs/big", content=chunks()).status_code == 401
        # A guess counts as one, whatever the size of its request.
        wrong = {"Authorization": "Bearer guess-0123456789"}
        for _ in range(AUTH_FAILURES_ALLOWED):
            assert anyone.put("/api/runs/big", json=large, headers=wrong).status_code == 401
        assert anyone.put("/api/runs/big", json=large, headers=wrong).status_code == 429
        assert anyone.get("/api/runs", headers=wrong).status_code == 429
    with job_client(app, job) as c:
        many = {"events": [output(0, *["x" * 1000] * 100)]}
        c.put("/api/runs/mine", json={"name": "m"}, headers={"X-Run-Key": "k" * 20})
        assert c.post("/api/runs/mine/events", json=many,
                      headers={"X-Run-Key": "k" * 20}).status_code == 200


def test_a_token_made_while_the_main_one_is_rotated_away_is_refused(app, client):
    """The request passed the first check with the old token, then waited."""
    import threading

    store = app.state.store
    keep, waiting, go = store.set_setting, threading.Event(), threading.Event()

    def slowly(key, value):
        keep(key, value)
        if key == "retiredTokenHashes":  # Halfway through the rotation.
            waiting.set()
            go.wait(5)

    store.set_setting = slowly
    replies = {}
    rotate = threading.Thread(target=lambda: replies.update(
        rotate=client.post("/api/token/rotate", json={"revokeOthers": True})))
    make = threading.Thread(target=lambda: replies.update(
        make=client.post("/api/job-token")))
    rotate.start()
    assert waiting.wait(5)
    make.start()
    make.join(0.3)
    go.set()
    rotate.join(5)
    make.join(5)
    assert replies["rotate"].status_code == 200
    assert replies["make"].status_code == 401
    with job_client(app, replies["rotate"].json()["token"]) as fresh:
        assert fresh.get("/api/session").json()["jobToken"] is False
