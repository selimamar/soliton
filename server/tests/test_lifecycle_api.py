"""Runs that go quiet, are stopped, or go on in another process."""

import pytest

from helpers import create_run, health, job_client, metrics, output, send


def test_a_quiet_run_is_marked_crashed_and_comes_back(app, client, clock, notifications):
    create_run(client)
    send(client, [metrics(0, train__loss=1.0)])
    store = app.state.store

    clock.advance(minutes=9)
    assert store.mark_stale(app.state.settings.stale_after) == []

    clock.advance(minutes=2)
    [change] = store.mark_stale(app.state.settings.stale_after)
    assert change.event == "crashed"
    run = client.get("/api/runs/tiny-1").json()
    assert run["status"] == "crashed"
    assert run["statusMessage"].startswith("Lost contact")
    assert run["endedAt"] == "2026-11-12T09:00:00Z"

    send(client, [metrics(1, train__loss=0.9)])
    run = client.get("/api/runs/tiny-1").json()
    assert run["status"] == "live"
    assert run["endedAt"] is None and run["statusMessage"] is None
    assert "revived" in [c.event for c in notifications]


def test_a_run_quiet_after_its_slurm_time_limit_is_marked_stopped_by_it(app, client, clock):
    """Slurm can kill a job at its limit before the logger says so."""
    slurm = {"jobId": "12345679", "timeLimitAt": "2026-11-12T09:05:00Z"}
    create_run(client, system={"slurm": slurm})
    create_run(client, "no-limit")
    store = app.state.store

    clock.advance(minutes=5, seconds=30)   # Past the limit, but not by a minute yet.
    assert store.mark_stale(app.state.settings.stale_after) == []

    clock.advance(minutes=1)
    [change] = store.mark_stale(app.state.settings.stale_after)
    assert change.run_id == "tiny-1" and change.event == "crashed"
    run = client.get("/api/runs/tiny-1").json()
    assert run["statusMessage"].startswith("Stopped by its Slurm time limit (job 12345679)")
    assert run["endedAt"] == "2026-11-12T09:00:00Z"
    # Without a time limit: still the 10 minutes, as "lost contact".
    assert client.get("/api/runs/no-limit").json()["status"] == "live"


def test_a_run_that_wont_finish_before_its_time_limit_warns_once(app, client, clock):
    """While there's still time to save a checkpoint (see warn_time_limits)."""
    slurm = {"jobId": "12345680", "timeLimitAt": "2026-11-12T11:00:00Z"}
    create_run(client, system={"slurm": slurm})  # 1,000 steps, from 09:00.
    store = app.state.store

    clock.advance(minutes=5)
    send(client, [metrics(100, train__loss=1.0)])
    assert store.warn_time_limits() == [], "too early to trust its pace"

    clock.advance(minutes=15)
    send(client, [metrics(100, train__loss=0.9)])  # 10% in 20 minutes: 3 hours to go.
    [change] = store.warn_time_limits()
    assert (change.run_id, change.event, change.status) == ("tiny-1", "time-limit", "live")
    assert change.message.startswith(
        "At this pace it needs about 3h more, but its Slurm time limit (job 12345680) is in 1h 40m."
    )
    assert store.warn_time_limits() == [], "once per job"


def test_a_run_on_pace_for_its_time_limit_doesnt_warn(app, client, clock):
    create_run(client, system={"slurm": {"timeLimitAt": "2026-11-12T11:00:00Z"}})
    create_run(client, "no-limit")
    clock.advance(minutes=20)
    send(client, [metrics(300, train__loss=0.9)])
    send(client, [metrics(10, train__loss=0.9)], run_id="no-limit")
    assert app.state.store.warn_time_limits() == []


def test_a_run_still_logging_past_its_time_limit_stays_live(app, client, clock):
    """E.g. a limit extended with scontrol: data keeps arriving."""
    create_run(client, system={"slurm": {"timeLimitAt": "2026-11-12T09:05:00Z"}})
    clock.advance(minutes=8)
    send(client, [metrics(1, train__loss=0.5)])
    assert app.state.store.mark_stale(app.state.settings.stale_after) == []


def test_a_new_process_continuing_an_ended_run_makes_it_live_again(client, clock, notifications):
    """A job restarted from a checkpoint calls init(id=...) again."""
    create_run(client)
    send(client, [{"type": "status", "status": "crashed", "message": "Stopped by SIGTERM"}])
    clock.advance(minutes=30)
    run = create_run(client, startedAt="2026-11-12T09:30:00Z")
    assert (run["status"], run["statusMessage"], run["endedAt"]) == ("live", None, None)
    assert "revived" in [c.event for c in notifications]


def test_re_sending_an_ended_run_as_it_was_does_not_revive_it(client, clock):
    """`soliton sync` sends the run again with its original start."""
    create_run(client, startedAt="2026-11-12T08:00:00Z")
    send(client, [{"type": "status", "status": "finished", "time": "2026-11-12T09:00:00Z"}])
    clock.advance(minutes=30)
    run = create_run(client, startedAt="2026-11-12T08:00:00Z")
    assert run["status"] == "finished"


def test_late_upload_of_an_old_run_does_not_revive_it(app, client, clock):
    """`soliton sync` may upload old data after the run was marked lost."""
    create_run(client)
    clock.advance(minutes=30)
    app.state.store.mark_stale(app.state.settings.stale_after)
    old = metrics(5, train__loss=1.0)
    old["time"] = "2026-11-12T08:59:00Z"
    send(client, [old])
    assert client.get("/api/runs/tiny-1").json()["status"] == "crashed"

    # The run's own final status replaces "lost contact".
    send(client, [{"type": "status", "status": "finished", "time": "2026-11-12T09:01:00Z"}])
    run = client.get("/api/runs/tiny-1").json()
    assert run["status"] == "finished" and run["statusMessage"] is None


def test_a_training_problem_alerts_once_and_shows_on_the_run(client, notifications):
    create_run(client)
    send(client, [metrics(120, train__loss="NaN"), health()])
    send(client, [health()])  # Sent again (a retried upload): no second alert.
    send(client, [health("gradient", 300, "optim/grad_norm blew up")])
    alerts = [(c.run_id, c.message) for c in notifications if c.event == "health"]
    assert alerts == [("tiny-1", "train/loss is NaN at step 120"), ("tiny-1", "optim/grad_norm blew up")]
    shown = client.get("/api/runs/tiny-1").json()["health"]
    assert [(h["kind"], h["step"]) for h in shown] == [("gradient", 300), ("nan", 120)]
    assert shown[1]["message"] == "train/loss is NaN at step 120"


def test_training_problems_sent_step_after_step_alert_once(client, notifications):
    """A writer sending one per step (the logger sends each kind once per
    job) doesn't push a notification per step."""
    create_run(client)
    send(client, [health(step=step, message=f"NaN at {step}") for step in range(100)])
    send(client, [health(step=500, message="NaN at 500")])
    assert [c.message for c in notifications if c.event == "health"] == ["NaN at 0"]
    assert len(client.get("/api/runs/tiny-1").json()["health"]) > 1, "all kept, though"


def test_a_training_problem_of_an_ended_run_is_kept_without_an_alert(client, notifications):
    create_run(client)
    send(client, [{"type": "status", "status": "finished"}])
    send(client, [health()])
    assert [c for c in notifications if c.event == "health"] == []
    assert len(client.get("/api/runs/tiny-1").json()["health"]) == 1


def test_an_unknown_kind_of_training_problem_is_refused(client):
    create_run(client)
    response = client.post("/api/runs/tiny-1/events", json={"events": [health("bored")]})
    assert response.status_code == 422


def test_deleting_a_run_deletes_its_training_problems(client):
    create_run(client)
    send(client, [health()])
    client.delete("/api/runs/tiny-1")
    create_run(client)
    assert client.get("/api/runs/tiny-1").json()["health"] == []


def test_a_continued_run_is_paced_from_where_it_resumed(app, client, clock):
    """Steps from an earlier job don't make the new one look fast."""
    create_run(client)  # 1,000 steps.
    send(client, [metrics(500, train__loss=0.5),
                  {"type": "status", "status": "crashed", "message": "Time limit"}])
    clock.advance(hours=2)
    restart = "2026-11-12T11:00:00Z"
    run = create_run(client, startedAt=restart,
                     system={"slurm": {"jobId": "9", "timeLimitAt": "2026-11-12T11:30:00Z"}})
    assert (run["status"], run["resumedAtStep"]) == ("live", 500)
    clock.advance(minutes=20)
    send(client, [metrics(600, train__loss=0.4)])  # 100 steps in 20 minutes: 400 left, 80 minutes.
    [change] = app.state.store.warn_time_limits()
    assert change.message.startswith("At this pace it needs about 1h 20m more")


def test_a_stop_from_the_app_reaches_the_logger_until_the_run_ends(app, client, clock):
    create_run(client)
    assert "stop" not in send(client, [metrics(1, train__loss=1.0)])
    run = client.post("/api/runs/tiny-1/stop").json()
    assert run["stopRequestedAt"] == "2026-11-12T09:00:00Z"
    assert send(client, [metrics(2, train__loss=0.9)])["stop"] is True
    send(client, [{"type": "status", "status": "finished", "message": "Stopped from the app"}])
    assert client.get("/api/runs/tiny-1").json()["stopRequestedAt"] is None
    assert client.post("/api/runs/tiny-1/stop").status_code == 409, "only a live run"
    # A later job continuing it starts without the old request.
    clock.advance(minutes=5)
    run = create_run(client, startedAt="2026-11-12T09:05:00Z")
    assert run["status"] == "live" and run["stopRequestedAt"] is None


def test_only_the_main_token_can_stop_a_run(app, client):
    create_run(client)
    job = client.post("/api/job-token").json()["token"]
    with job_client(app, job) as c:
        assert c.post("/api/runs/tiny-1/stop").status_code == 403


def test_a_run_continued_over_jobs_keeps_each_jobs_history(client, clock):
    create_run(client, system={"slurm": {"jobId": "101", "submitTime": "2026-11-12T08:40:00Z"}})
    send(client, [metrics(500, train__loss=0.5),
                  {"type": "status", "status": "crashed", "message": "Stopped by its Slurm time limit"}])
    clock.advance(hours=2)
    create_run(client, startedAt="2026-11-12T11:00:00Z",
               system={"slurm": {"jobId": "102", "submitTime": "2026-11-12T10:30:00Z"}})
    send(client, [metrics(800, train__loss=0.3), {"type": "status", "status": "finished"}])
    jobs = client.get("/api/runs/tiny-1").json()["jobs"]
    assert [(j["jobId"], j["startStep"], j["endStep"], j["status"]) for j in jobs] == [
        ("101", 0, 500, "crashed"), ("102", 500, 800, "finished"),
    ]
    assert jobs[0]["message"] == "Stopped by its Slurm time limit"
    assert (jobs[1]["submittedAt"], jobs[1]["startedAt"]) == ("2026-11-12T10:30:00Z", "2026-11-12T11:00:00Z")


def test_a_job_that_died_without_a_word_is_closed_when_the_next_takes_over(client, clock):
    create_run(client, system={"slurm": {"jobId": "201"}})
    send(client, [metrics(100, train__loss=0.5)])
    clock.advance(minutes=3)  # Killed, and continued before the server noticed.
    create_run(client, startedAt="2026-11-12T09:03:00Z", system={"slurm": {"jobId": "202"}})
    first, second = client.get("/api/runs/tiny-1").json()["jobs"]
    assert (first["jobId"], first["status"], first["endStep"]) == ("201", "crashed", 100)
    assert first["message"].startswith("Ended without a word")
    assert (second["jobId"], second["startStep"], second["endedAt"]) == ("202", 100, None)
    # The same process sending its description again isn't a new job.
    create_run(client, startedAt="2026-11-12T09:03:00Z", system={"slurm": {"jobId": "202"}})
    assert len(client.get("/api/runs/tiny-1").json()["jobs"]) == 2


def test_a_run_gone_quiet_ends_its_job(app, client, clock):
    create_run(client, system={"slurm": {"jobId": "301"}})
    send(client, [metrics(10, train__loss=0.5)])
    clock.advance(minutes=11)
    app.state.store.mark_stale(app.state.settings.stale_after)
    [job] = client.get("/api/runs/tiny-1").json()["jobs"]
    assert (job["status"], job["endStep"]) == ("crashed", 10)
    assert job["message"].startswith("Lost contact")


def test_a_continued_run_keeps_the_output_of_its_earlier_jobs(client, clock):
    """A process in another folder counts its lines from 0 again."""
    create_run(client)
    send(client, [output(0, "job 1, a", "job 1, b"), {"type": "status", "status": "crashed"}])
    clock.advance(minutes=30)
    create_run(client, startedAt="2026-11-12T09:30:00Z")
    send(client, [output(0, "job 2, a")])
    got = client.get("/api/runs/tiny-1/output").json()
    assert got == {"lines": ["job 1, a", "job 1, b", "job 2, a"], "total": 3}
    clock.advance(minutes=30)
    send(client, [{"type": "status", "status": "finished"}])
    clock.advance(minutes=30)
    create_run(client, startedAt="2026-11-12T10:30:00Z")  # And one that counts on.
    send(client, [output(1, "job 3, a")])
    got = client.get("/api/runs/tiny-1/output").json()
    assert got["lines"] == ["job 1, a", "job 1, b", "job 2, a", "job 3, a"]


def test_a_continued_runs_output_stays_within_the_limit(client, clock):
    from soliton_server.store import OUTPUT_KEPT

    create_run(client)
    for start in range(0, OUTPUT_KEPT, 500):
        send(client, [output(start, *[f"1:{i}" for i in range(start, start + 500)])])
    send(client, [{"type": "status", "status": "crashed"}])
    clock.advance(minutes=30)
    create_run(client, startedAt="2026-11-12T09:30:00Z")
    send(client, [output(0, *[f"2:{i}" for i in range(100)])])
    lines = client.get("/api/runs/tiny-1/output", params={"limit": OUTPUT_KEPT}).json()["lines"]
    assert len(lines) == OUTPUT_KEPT
    assert (lines[0], lines[-1]) == ("1:100", "2:99")


def test_a_takeover_before_the_server_noticed_notes_where_it_resumed(client, clock):
    """Killed outright and continued within minutes: the pace and the time
    left count from the new process's first step."""
    create_run(client)
    send(client, [metrics(400, train__loss=0.5)])
    client.post("/api/runs/tiny-1/stop")
    clock.advance(minutes=3)
    run = create_run(client, startedAt="2026-11-12T09:03:00Z")
    assert run["resumedAtStep"] == 400
    assert run["stopRequestedAt"] is None, "asked of the earlier process"


def test_an_earlier_processs_late_end_doesnt_end_the_run(client, clock):
    create_run(client)
    clock.advance(minutes=5)
    create_run(client, startedAt="2026-11-12T09:05:00Z")
    send(client, [{"type": "status", "status": "crashed", "message": "Stopped by SIGTERM",
                   "time": "2026-11-12T09:04:00Z"}])
    assert client.get("/api/runs/tiny-1").json()["status"] == "live"
    send(client, [{"type": "status", "status": "finished", "time": "2026-11-12T09:05:00Z"}])
    assert client.get("/api/runs/tiny-1").json()["status"] == "finished"


def test_an_earlier_processs_description_sent_again_changes_no_start(client, clock):
    create_run(client)
    clock.advance(minutes=5)
    create_run(client, startedAt="2026-11-12T09:05:00Z")
    run = create_run(client, startedAt="2026-11-12T09:00:00Z")
    assert run["startedAt"] == "2026-11-12T09:05:00Z"
    assert len(run["jobs"]) == 2


def test_a_logger_whose_clock_is_ahead_is_one_process(client, clock):
    """It sends its description again now and then, each time with a start
    that the server's clock hasn't reached or only just passed."""
    ahead = "2026-11-12T09:20:00Z"
    create_run(client, startedAt=ahead)
    for minutes in (5, 10, 15):
        clock.advance(minutes=minutes)
        send(client, [metrics(minutes, train__loss=1.0)])
        run = create_run(client, startedAt=ahead)
        assert run["startedAt"] == "2026-11-12T09:00:00Z"
        assert len(run["jobs"]) == 1 and run["status"] == "live"


def test_a_run_heard_from_while_it_is_checked_is_not_marked_lost(app, client, clock):
    """Data that arrives between the check's read and its write."""
    from sqlalchemy import event as sql_event

    create_run(client)
    clock.advance(minutes=11)
    store, sent = app.state.store, []
    engine = store._sessions.kw["bind"]
    if engine.dialect.name == "sqlite":
        pytest.skip("SQLite's check holds the only connection that writes")

    def data_arrives(_conn, _cursor, statement, *_):
        if statement.startswith("UPDATE runs") and not sent:
            sent.append(True)
            send(client, [metrics(1, train__loss=1.0)])

    sql_event.listen(engine, "before_cursor_execute", data_arrives)
    try:
        assert store.mark_stale(app.state.settings.stale_after) == []
    finally:
        sql_event.remove(engine, "before_cursor_execute", data_arrives)
    assert sent and client.get("/api/runs/tiny-1").json()["status"] == "live"


def test_an_older_logger_comes_back_after_lost_contact(app, client, clock):
    """It has no key to show; its data must still get in."""
    token = client.post("/api/job-token").json()["token"]
    create_run(client)
    clock.advance(minutes=11)
    app.state.store.mark_stale(app.state.settings.stale_after)
    with job_client(app, token) as job:
        reply = job.post("/api/runs/tiny-1/events", json={"events": [metrics(5, train__loss=1.0)]})
        assert reply.status_code == 200
    assert client.get("/api/runs/tiny-1").json()["status"] == "live"
