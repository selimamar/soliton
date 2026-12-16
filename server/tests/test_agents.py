"""Agents: their tokens, what they may do, what they did, and the reads
made for them (similar runs, checks, bundles)."""

from __future__ import annotations

import pytest
from fastapi.testclient import TestClient

from conftest import TOKEN
from test_api import create_run, metrics, send
from soliton_server.agents import normalize_provider, settings_changes, settings_distance


def make_token(client, access="agent", name="Claude in fno", provider="Claude Code",
               project="fno-experiments"):
    response = client.post("/api/agent-tokens", json={
        "name": name, "provider": provider, "project": project, "access": access})
    assert response.status_code == 200, response.text
    return response.json()


def as_token(app, token):
    return TestClient(app, headers={"Authorization": f"Bearer {token}"})


def test_providers_are_known_by_their_usual_names():
    assert normalize_provider("Claude Code") == "anthropic"
    assert normalize_provider("codex") == "openai"
    assert normalize_provider("OpenAI") == "openai"
    assert normalize_provider("Gemini") == "google"
    assert normalize_provider("  Aider ") == "aider"
    assert normalize_provider(None) == ""


def test_agent_tokens_are_made_listed_and_removed(client):
    token = make_token(client)
    assert token["token"].startswith("sa_")
    assert (token["provider"], token["project"], token["access"]) == (
        "anthropic", "fno-experiments", "agent")
    listed = client.get("/api/agent-tokens").json()
    assert [t["id"] for t in listed] == [token["id"]]
    assert "token" not in listed[0] and "tokenHash" not in listed[0]
    assert client.delete(f"/api/agent-tokens/{token['id']}").status_code == 204
    assert client.get("/api/agent-tokens").json() == []
    assert client.delete(f"/api/agent-tokens/{token['id']}").status_code == 404


def test_a_read_token_reads_but_changes_nothing(app, client):
    create_run(client)
    send(client, [metrics(1, train__loss=1.0)])
    token = make_token(client, access="read")
    with as_token(app, token["token"]) as agent:
        assert [r["id"] for r in agent.get("/api/runs").json()] == ["tiny-1"]
        assert agent.get("/api/runs/tiny-1/metrics").status_code == 200
        assert agent.get("/api/board").status_code == 200
        me = agent.get("/api/agents/me").json()
        assert (me["access"], me["provider"], me["tokenId"]) == ("read", "anthropic", token["id"])
        assert agent.post("/api/runs/tiny-1/agent-notes", json={"text": "hi"}).status_code == 403
        assert agent.delete("/api/runs/tiny-1").status_code == 403
        assert agent.post("/api/storage/delete", json={"runIds": ["tiny-1"]}).status_code == 403
        assert agent.patch("/api/runs/tiny-1", json={"tags": ["x"]}).status_code == 403
        assert agent.post("/api/runs/tiny-1/stop").status_code == 403
        assert agent.post("/api/agent-tokens", json={"name": "me too"}).status_code == 403
        assert agent.post("/api/token/rotate").status_code == 403
        # Nor log runs: that is the job token's (or main token's) work.
        assert agent.put("/api/runs/new-1", json={"name": "x"}).status_code == 403
        assert agent.get("/api/agent-tokens").status_code == 403


def test_a_removed_token_stops_working(app, client):
    token = make_token(client, access="read")
    client.delete(f"/api/agent-tokens/{token['id']}")
    with as_token(app, token["token"]) as agent:
        assert agent.get("/api/runs").status_code == 401


def test_the_job_token_cant_read_as_an_agent(app, client):
    job = client.post("/api/job-token").json()["token"]
    with as_token(app, job) as job_client:
        assert job_client.get("/api/agents/me").status_code == 403
        assert job_client.get("/api/runs/tiny-1/bundle").status_code == 403


def test_agents_write_notes_that_keep_the_persons_own(app, client, clock):
    create_run(client, notes="Mine.")
    token = make_token(client)
    with as_token(app, token["token"]) as agent:
        response = agent.post("/api/runs/tiny-1/agent-notes",
                              json={"text": "Beat its parent by 4% on val/rel_l2."})
        assert response.status_code == 200, response.text
    run = client.get("/api/runs/tiny-1").json()
    assert run["notes"] == "Mine."
    [note] = run["agentNotes"]
    assert (note["agent"], note["provider"], note["project"]) == (
        "Claude in fno", "anthropic", "fno-experiments")
    assert note["text"].startswith("Beat its parent")
    [activity] = client.get("/api/agent-activity").json()
    assert (activity["action"], activity["targetId"]) == ("run-note", "tiny-1")
    assert client.delete("/api/runs/tiny-1").status_code == 204


def test_an_agent_using_the_main_token_says_who_it_is(client):
    create_run(client)
    response = client.post("/api/runs/tiny-1/agent-notes", json={"text": "Looks fine."},
                           headers={"X-Soliton-Agent": "codex",
                                    "X-Soliton-Agent-Project": "solver"})
    assert response.status_code == 200
    assert response.json()["provider"] == "openai"
    assert client.get("/api/agent-activity").json()[0]["project"] == "solver"


def test_runs_started_by_agents_show_in_the_activity(client):
    create_run(client, system={"hostname": "n1", "agent": {
        "provider": "anthropic", "name": "Claude Code", "project": "fno-experiments"}})
    create_run(client, run_id="by-hand")
    [activity] = client.get("/api/agent-activity").json()
    assert activity["action"] == "run-started"
    assert activity["targetId"] == "tiny-1"
    assert activity["summary"] == "Started run tiny in tests"
    assert client.get("/api/runs/tiny-1").json()["system"]["agent"]["project"] == "fno-experiments"


def test_cards_are_assigned_and_agents_work_through_them(app, client):
    token = make_token(client)
    other = make_token(client, name="Codex", provider="openai", project="solver")
    card = {"title": "Sweep modes", "project": "FNO", "column": "todo",
            "checklist": [{"text": "Submit sweep"}], "notes": "Mine.", "assignee": token["id"]}
    saved = client.put("/api/board/c1", json=card).json()
    assert saved["assignee"]["provider"] == "anthropic"
    client.put("/api/board/c2", json={**card, "title": "Other", "assignee": other["id"]})
    client.put("/api/board/c3", json={**card, "title": "Nobody's", "assignee": None})
    create_run(client)
    with as_token(app, token["token"]) as agent:
        mine = agent.get("/api/board", params={"assignedTo": "me"}).json()
        assert [c["id"] for c in mine] == ["c1"]
        response = agent.patch("/api/board/c1", json={
            "column": "running", "note": "Submitted job 123.", "check": {"Submit sweep": True},
            "addChecklist": ["Compare with baseline"],
            "addLinks": [{"kind": "run", "id": "tiny-1"}]})
        assert response.status_code == 200, response.text
        patched = response.json()
        # An agent can't replace a card whole (it would drop what the person
        # wrote), only add new ones.
        assert agent.put("/api/board/c1", json=card).status_code == 409
        assert agent.put("/api/board/c9", json={"title": "Follow-up", "project": "FNO"}).status_code == 200
        assert agent.delete("/api/board/c1").status_code == 403
    assert patched["column"] == "running"
    assert patched["notes"].startswith("Mine.\n\n[Claude in fno · fno-experiments, 2026-11-12")
    assert patched["checklist"] == [{"text": "Submit sweep", "done": True},
                                    {"text": "Compare with baseline", "done": False}]
    assert patched["links"] == [{"kind": "run", "id": "tiny-1", "server": ""}]
    actions = [a["action"] for a in client.get("/api/agent-activity").json()]
    assert actions == ["card-created", "card-updated"]
    # A removed agent's cards stay assigned, marked as removed.
    client.delete(f"/api/agent-tokens/{token['id']}")
    card = next(c for c in client.get("/api/board").json() if c["id"] == "c1")
    assert card["assignee"]["removed"] is True


def test_a_read_token_cant_touch_the_board(app, client):
    client.put("/api/board/c1", json={"title": "x"})
    token = make_token(client, access="read")
    with as_token(app, token["token"]) as agent:
        assert agent.patch("/api/board/c1", json={"column": "done"}).status_code == 403
        assert agent.put("/api/board/c2", json={"title": "y"}).status_code == 403


def test_suggested_runs_become_cards_when_accepted(app, client):
    create_run(client, run_id="parent-1", hyperparameters={"width": "32", "modes": "12"})
    token = make_token(client)
    with as_token(app, token["token"]) as agent:
        response = agent.post("/api/suggestions", json={
            "parent": "parent-1", "changes": {"width": "64"}, "reason": "Width helped twice."})
        assert response.status_code == 200, response.text
        suggestion = response.json()
        assert agent.post("/api/suggestions", json={"parent": "nope", "changes": {"a": "1"}}
                          ).status_code == 404
        # Only the person answers.
        assert agent.patch(f"/api/suggestions/{suggestion['id']}",
                           json={"status": "accepted"}).status_code == 403
    assert suggestion["project"] == "tests"
    assert [s["id"] for s in client.get("/api/suggestions").json()] == [suggestion["id"]]
    answer = client.patch(f"/api/suggestions/{suggestion['id']}", json={"status": "accepted"}).json()
    card = answer["card"]
    assert card["column"] == "todo" and card["project"] == "tests"
    assert card["title"] == "Try width 64 (from tiny)"
    assert card["assignee"]["id"] == token["id"]
    assert card["links"] == [{"kind": "run", "id": "parent-1", "server": ""}]
    assert "Width helped twice." in card["notes"]
    assert answer["suggestion"]["status"] == "accepted"
    assert client.get("/api/suggestions").json() == []
    assert len(client.get("/api/suggestions", params={"status": "all"}).json()) == 1


def test_dismissed_suggestions_make_no_card(client):
    suggestion = client.post("/api/suggestions", json={"changes": {"lr": "1e-4"}}).json()
    answer = client.patch(f"/api/suggestions/{suggestion['id']}", json={"status": "dismissed"}).json()
    assert answer["card"] is None
    assert client.get("/api/board").json() == []


def test_similar_runs_are_the_closest_settings(client, clock):
    create_run(client, run_id="a", hyperparameters={"width": "32", "modes": "12", "lr": "1e-3"})
    send(client, [metrics(1, val__loss=0.5), metrics(2, val__loss=0.3)], run_id="a")
    clock.advance(minutes=1)
    create_run(client, run_id="b", hyperparameters={"width": "64", "modes": "12", "lr": "1e-3"})
    clock.advance(minutes=1)
    create_run(client, run_id="c", hyperparameters={"width": "64", "modes": "24", "lr": "1e-4"})
    found = client.post("/api/similar", json={
        "config": {"width": "64", "modes": "12", "lr": "1e-3"}, "limit": 2}).json()
    assert [r["id"] for r in found] == ["b", "a"]
    assert found[0]["differences"] == 0 and found[0]["changes"] == []
    assert found[1]["changes"] == ["width 32 → 64"]
    assert (found[1]["metric"], found[1]["best"]) == ("val/loss", 0.3)
    near_a = client.get("/api/runs/a/similar").json()
    assert [r["id"] for r in near_a][0] == "b"
    assert "a" not in [r["id"] for r in near_a]


def test_settings_distance_and_changes():
    assert settings_distance({"a": "1", "b": "2"}, {"a": "1", "b": "3", "c": "4"}) == 2
    assert settings_changes({"a": "1", "d": "0"}, {"a": "2", "c": "4"}) == [
        "a 1 → 2", "c 4", "no d"]


def test_checks_say_what_monitoring_is_missing(client, clock):
    create_run(client, totalSteps=0, totalEpochs=0, architecture=None,
               hyperparameters={"width": "32"})
    send(client, [metrics(1, loss=1.0)])
    ids = [c["id"] for c in client.get("/api/runs/tiny-1/checks").json()]
    assert ids[0] == "total-steps"
    assert {"train-loss", "model", "samples"} <= set(ids)

    create_run(client, run_id="good")
    send(client, [metrics(1, train__loss=1.0, val__loss=1.0)], run_id="good")
    assert [c["id"] for c in client.get("/api/runs/good/checks").json()] == []


def test_checks_catch_a_stop_the_script_ignores(client, clock):
    create_run(client)
    send(client, [metrics(1, train__loss=1.0, val__loss=1.0)])
    client.post("/api/runs/tiny-1/stop")
    clock.advance(minutes=5)
    send(client, [metrics(2, train__loss=1.0)])
    assert client.get("/api/runs/tiny-1/checks").json()[0]["id"] == "stop-ignored"


def test_checks_catch_a_job_that_never_got_sigterm(client, clock):
    create_run(client, system={"slurm": {"jobId": "42"}})
    send(client, [metrics(1, train__loss=1.0, val__loss=1.0)])
    clock.advance(minutes=30)
    client.app.state.store.mark_stale(client.app.state.settings.stale_after)
    ids = [c["id"] for c in client.get("/api/runs/tiny-1/checks").json()]
    assert ids[0] == "sigterm"


def test_a_bundle_has_everything_about_a_crash(client):
    create_run(client, system={"hostname": "n1", "repro": {"commit": "abc", "dirty": ["a.py"]}})
    send(client, [metrics(s, train__loss=1.0 / s) for s in range(1, 15)]
         + [{"type": "output", "start": 0, "lines": ["step 1", "Traceback ...", "ValueError: x"]},
            {"type": "status", "status": "crashed", "message": "ValueError: x"}])
    bundle = client.get("/api/runs/tiny-1/bundle").json()
    assert bundle["run"]["status"] == "crashed"
    assert "architecture" not in bundle["run"]
    assert bundle["repro"]["commit"] == "abc"
    assert bundle["output"]["lines"][-1] == "ValueError: x"
    loss = bundle["metrics"]["train/loss"]
    assert loss["count"] == 14 and len(loss["last"]) == 10 and loss["last"][-1][0] == 14
    assert "dirty" in [c["id"] for c in bundle["checks"]]
    assert bundle["parameters"] > 0


@pytest.mark.parametrize("path", ["/api/agent-tokens", "/api/agent-activity"])
def test_agent_routes_need_a_token(app, path):
    with TestClient(app) as anonymous:
        assert anonymous.get(path).status_code == 401
