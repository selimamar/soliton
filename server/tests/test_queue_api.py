"""Queued Slurm jobs (`soliton sbatch`, `soliton queue`)."""

from helpers import HYPERPARAMETERS, create_run, metrics, queue_job, send


def test_a_queued_job_waits_without_going_stale(app, client, clock):
    run = queue_job(client)
    assert (run["status"], run["startedAt"], run["endedAt"]) == ("queued", "2026-11-12T08:30:00Z", None)
    assert run["system"]["slurm"]["reason"] == "Priority"
    clock.advance(hours=3)
    assert app.state.store.mark_stale(app.state.settings.stale_after) == []
    assert app.state.store.warn_time_limits() == []
    assert client.get("/api/runs/queued-555").json()["status"] == "queued"


def test_soliton_queue_updates_what_slurm_says_of_a_waiting_job(client):
    queue_job(client)
    run = queue_job(client, reason="Resources", expectedStart="2026-11-12T10:00:00Z")
    assert run["status"] == "queued"
    assert run["system"]["slurm"]["reason"] == "Resources"
    assert run["system"]["slurm"]["expectedStart"] == "2026-11-12T10:00:00Z"


def test_a_run_starting_in_a_queued_job_takes_its_place(client, notifications):
    queue_job(client)
    queue_job(client, "queued-556", jobId="556")
    create_run(client, system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T08:30:00Z"}})
    assert client.get("/api/runs/queued-555").status_code == 404
    assert client.get("/api/runs/queued-556").json()["status"] == "queued", "another job"
    assert ("queued-555", "deleted") in [(c.run_id, c.event) for c in notifications]
    assert client.get("/api/runs/tiny-1").json()["status"] == "live"


def test_tags_and_a_note_written_while_a_job_waits_move_to_its_run(client):
    queue_job(client)
    client.patch("/api/runs/queued-555", json={"tags": ["baseline"], "notes": "Try lr 3e-4 next"})
    create_run(client, system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T08:30:00Z"}})
    run = client.get("/api/runs/tiny-1").json()
    assert (run["tags"], run["notes"]) == (["baseline"], "Try lr 3e-4 next")


def test_a_run_with_its_own_tags_keeps_them_and_the_waiting_ones(client):
    queue_job(client)
    client.patch("/api/runs/queued-555", json={"tags": ["baseline", "fast"], "notes": "Waiting"})
    create_run(client, system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T08:30:00Z"}},
               tags=["fast", "sweep"], notes="From the script")
    run = client.get("/api/runs/tiny-1").json()
    assert run["tags"] == ["baseline", "fast", "sweep"]
    assert run["notes"] == "Waiting\n\nFrom the script"


def test_board_cards_linked_to_a_waiting_job_follow_it_to_its_run(client):
    queue_job(client)
    card = {"title": "Baseline", "links": [{"kind": "run", "id": "queued-555"},
                                           {"kind": "run", "id": "queued-555", "server": "https://other"}]}
    assert client.put("/api/board/c1", json=card).status_code == 200
    create_run(client, system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T08:30:00Z"}})
    links = client.get("/api/board").json()[0]["links"]
    assert {"kind": "run", "id": "tiny-1", "server": ""} in links
    assert {"kind": "run", "id": "queued-555", "server": "https://other"} in links, "another server's"


def test_a_queued_job_with_the_runs_own_id_becomes_the_run(client, notifications):
    """`soliton sbatch --id tiny-1` for a script that calls init(id="tiny-1")."""
    queue_job(client, "tiny-1")
    run = create_run(client, startedAt="2026-11-12T09:00:00Z", system={"slurm": {"jobId": "555"}})
    assert (run["status"], run["startedAt"]) == ("live", "2026-11-12T09:00:00Z")
    assert run["hyperparameters"] == HYPERPARAMETERS
    assert "started" in [c.event for c in notifications]
    assert queue_job(client, "tiny-1")["status"] == "live", "a late `soliton queue` changes nothing"


def started_alerts(notifications):
    return [(c.run_id, c.message) for c in notifications if c.event == "job-started"]


def test_a_queued_job_that_starts_alerts_with_its_wait(client, notifications):
    queue_job(client)
    create_run(client, system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T06:45:00Z"}})
    assert started_alerts(notifications) == [("tiny-1", "Started after 2 h 15 min in the queue.")]


def test_a_queued_job_with_the_runs_own_id_alerts_when_it_starts(client, notifications):
    queue_job(client, "tiny-1")
    create_run(client, startedAt="2026-11-12T09:00:00Z", system={"slurm": {"jobId": "555"}})
    assert started_alerts(notifications) == [("tiny-1", "Its job started.")]


def test_any_slurm_job_that_waited_long_alerts_when_it_starts(client, notifications):
    create_run(client, "waited", system={"slurm": {"jobId": "7", "submitTime": "2026-11-12T08:20:00Z"}})
    create_run(client, "quick", system={"slurm": {"jobId": "8", "submitTime": "2026-11-12T08:58:00Z"}})
    create_run(client, "laptop")
    assert started_alerts(notifications) == [("waited", "Started after 40 min in the queue.")]


def test_a_run_uploaded_long_after_its_job_started_doesnt_alert(client, notifications):
    create_run(client, startedAt="2026-11-10T09:00:00Z",
               system={"slurm": {"jobId": "7", "submitTime": "2026-11-10T06:00:00Z"}})
    assert started_alerts(notifications) == []


def test_a_job_continuing_an_ended_run_queues_it_and_keeps_what_it_logged(client):
    create_run(client)
    send(client, [metrics(500, train__loss=0.5),
                  {"type": "status", "status": "crashed", "message": "Time limit"}])
    run = queue_job(client, "tiny-1", jobId="557")
    assert (run["status"], run["statusMessage"], run["endedAt"]) == ("queued", None, None)
    assert run["hyperparameters"] == HYPERPARAMETERS and run["currentStep"] == 500
    assert run["system"]["slurm"]["jobId"] == "557"


def test_a_job_that_leaves_the_queue_without_starting_ends(client):
    queue_job(client)
    send(client, [{"type": "status", "status": "crashed", "message": "Cancelled before it started"}],
         run_id="queued-555")
    run = client.get("/api/runs/queued-555").json()
    assert (run["status"], run["statusMessage"]) == ("crashed", "Cancelled before it started")


def test_a_queued_job_you_cancelled_ends_without_an_alert(client, notifications):
    queue_job(client)
    send(client, [{"type": "status", "status": "crashed", "message": "Cancelled before it started.",
                   "notify": False}], run_id="queued-555")
    [change] = [c for c in notifications if c.event == "crashed"]
    assert change.notify is False and change.to_json()["notify"] is False
    from soliton_server.notify import NtfyNotifier
    assert NtfyNotifier("https://ntfy.sh/topic").message_for(change) is None


def test_a_refresh_doesnt_bring_back_a_queued_job_that_started(client):
    """`soliton queue` (or a job refreshing the queue) only updates."""
    response = client.put("/api/runs/queued-999", json={
        "name": "x", "queued": True, "updateOnly": True, "system": {"slurm": {"jobId": "999"}},
    })
    assert response.status_code == 404


def test_a_waiting_run_that_ran_before_is_not_taken_over(client):
    """`soliton sbatch --id tiny-1`, whose script then starts a run of
    another name: tiny-1 is no placeholder, it holds what it logged."""
    create_run(client)
    send(client, [metrics(500, train__loss=0.5), {"type": "status", "status": "crashed"}])
    queue_job(client, "tiny-1")
    create_run(client, "other", system={"slurm": {"jobId": "555"}})
    assert client.get("/api/runs/tiny-1").json()["currentStep"] == 500


def test_a_run_continued_by_a_queued_job_takes_its_placeholders_place(client, clock):
    """Plain `soliton sbatch` of a script that calls init(id="tiny-1") again."""
    create_run(client)
    send(client, [{"type": "status", "status": "crashed"}])
    queue_job(client)
    clock.advance(minutes=30)
    run = create_run(client, startedAt="2026-11-12T09:30:00Z",
                     system={"slurm": {"jobId": "555", "submitTime": "2026-11-12T08:30:00Z"}})
    assert run["status"] == "live"
    assert client.get("/api/runs/queued-555").status_code == 404
