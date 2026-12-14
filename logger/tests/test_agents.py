"""For coding agents: which agent started a run, `soliton mcp` (against the
real server) and `soliton doctor`."""

from __future__ import annotations

import io
import json
import textwrap

import pytest

from soliton._agent import agent_headers, agent_info, normalize_provider
from soliton._doctor import check_job_script, check_paths, check_python
from soliton._mcp import TOOLS, Api, Server, Tools, find_credentials, read_env_file, serve, _thin
from soliton._setup import AGENT, JOB, run_setup
from test_with_server import TOKEN, LiveServer


def no_repo(_):
    return "folder"


# Which agent ------------------------------------------------------------------------


def test_no_agent_by_default():
    assert agent_info({}, project_of=no_repo) is None


def test_agents_are_recognised_from_their_environment():
    assert agent_info({"CLAUDECODE": "1"}, project_of=no_repo) == {
        "provider": "anthropic", "name": "Claude Code", "project": "folder"}
    assert agent_info({"CODEX_SANDBOX": "seatbelt"}, project_of=no_repo)["provider"] == "openai"
    assert agent_info({"GEMINI_CLI": "1"}, project_of=no_repo)["name"] == "Gemini CLI"


def test_the_agent_can_be_named_and_turned_off():
    env = {"SOLITON_AGENT": "codex", "SOLITON_AGENT_PROJECT": "solver", "CLAUDECODE": "1"}
    assert agent_info(env, project_of=no_repo) == {
        "provider": "openai", "name": "OpenAI", "project": "solver"}
    assert agent_info({"SOLITON_AGENT": "none", "CLAUDECODE": "1"}) is None
    assert agent_info({"SOLITON_AGENT": "aider", "SOLITON_AGENT_NAME": "Aider"},
                      project_of=no_repo)["name"] == "Aider"


def test_the_project_is_the_git_repository(tmp_path):
    import subprocess

    repo = tmp_path / "fno-experiments"
    (repo / "src").mkdir(parents=True)
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    info = agent_info({"CLAUDECODE": "1"}, cwd=str(repo / "src"))
    assert info["project"] == "fno-experiments"


def test_providers_and_headers():
    assert normalize_provider("Claude") == "anthropic"
    assert agent_headers(None) == {}
    assert agent_headers({"provider": "openai", "name": "Codex", "project": "p"}) == {
        "X-Soliton-Agent": "openai", "X-Soliton-Agent-Name": "Codex",
        "X-Soliton-Agent-Project": "p"}


def test_runs_record_the_agent_that_started_them(tmp_path, monkeypatch):
    import soliton

    monkeypatch.setenv("SOLITON_AGENT", "claude")
    monkeypatch.setenv("SOLITON_AGENT_PROJECT", "fno-experiments")
    monkeypatch.setenv("SOLITON_MODE", "offline")
    monkeypatch.setenv("SOLITON_DIR", str(tmp_path))
    with soliton.init("agent-run", total_steps=1) as run:
        run.log({"train/loss": 1.0}, step=1)
    first = json.loads((tmp_path / run.id / "events.jsonl").read_text().splitlines()[0])
    system = first.get("system") or first.get("run", {}).get("system")
    assert system["agent"] == {"provider": "anthropic", "name": "Claude",
                               "project": "fno-experiments"}


# soliton setup --agent ----------------------------------------------------------------


def test_setup_saves_an_agent_token_to_its_own_file(tmp_path):
    said = []
    file = tmp_path / "agent_env"
    code = run_setup("https://runs.example.com", file=str(file), ask=lambda _: "",
                     ask_secret=lambda _: "sa_abc", say=said.append,
                     checker=lambda s, t: (AGENT, "Claude in fno"), agent=True)
    assert code == 0
    assert read_env_file(file) == {"SOLITON_SERVER": "https://runs.example.com",
                                   "SOLITON_TOKEN": "sa_abc"}
    assert "claude mcp add soliton" in "\n".join(said)


def test_setup_refuses_the_job_token_for_an_agent(tmp_path):
    said = []
    code = run_setup("https://runs.example.com", file=str(tmp_path / "e"), ask=lambda _: "",
                     ask_secret=lambda _: "job", say=said.append,
                     checker=lambda s, t: (JOB, ""), agent=True)
    assert code == 1 and not (tmp_path / "e").exists()
    assert "agent token" in said[-1]


def test_credentials_come_from_the_agent_file_first(tmp_path, monkeypatch):
    file = tmp_path / "agent_env"
    file.write_text("export SOLITON_SERVER='https://a.example'\nexport SOLITON_TOKEN=sa_1\n")
    env = {"SOLITON_SERVER": "https://b.example", "SOLITON_TOKEN": "t"}
    assert find_credentials(env, str(file)) == ("https://a.example", "sa_1", str(file))
    monkeypatch.setenv("HOME", str(tmp_path))
    assert find_credentials(env, str(tmp_path / "none"))[:2] == ("https://b.example", "t")


# soliton mcp ------------------------------------------------------------------------------


def rpc(server, method, params=None, ident=1):
    return server.handle({"jsonrpc": "2.0", "id": ident, "method": method,
                          "params": params or {}})


def call(server, tool, **arguments):
    result = rpc(server, "tools/call", {"name": tool, "arguments": arguments})["result"]
    text = result["content"][0]["text"]
    return (text if result["isError"] else json.loads(text)), result["isError"]


def test_the_protocol_handshake_and_tool_list():
    server = Server(None)
    hello = rpc(server, "initialize", {"protocolVersion": "2025-03-26", "capabilities": {},
                                       "clientInfo": {"name": "test", "version": "1"}})
    assert hello["result"]["protocolVersion"] == "2025-03-26"
    assert hello["result"]["serverInfo"]["name"] == "soliton"
    assert "run_bundle" in hello["result"]["instructions"]
    assert server.handle({"jsonrpc": "2.0", "method": "notifications/initialized"}) is None
    assert rpc(server, "ping")["result"] == {}
    tools = rpc(server, "tools/list")["result"]["tools"]
    assert {t["name"] for t in tools} >= {"list_runs", "run_bundle", "similar_runs", "list_cards",
                                          "update_card", "add_run_note", "suggest_run"}
    assert all(t["inputSchema"]["type"] == "object" for t in tools)
    assert rpc(server, "nope")["error"]["code"] == -32601
    # Without credentials, tools say how to set up, without asking for the token.
    text, error = call(server, "list_runs")
    assert error and "soliton setup --agent" in text and "Never ask" in text


def test_serve_reads_and_writes_one_message_per_line():
    stdin = io.StringIO('{"jsonrpc":"2.0","id":7,"method":"ping"}\n\nnot json\n')
    stdout = io.StringIO()
    serve(Server(None), stdin, stdout)
    replies = [json.loads(line) for line in stdout.getvalue().splitlines()]
    assert replies[0] == {"jsonrpc": "2.0", "id": 7, "result": {}}
    assert replies[1]["error"]["code"] == -32700


def test_thinning_keeps_spikes_and_nan():
    points = [(i, 1.0) for i in range(1000)]
    points[500] = (500, 50.0)
    points[700] = (700, "NaN")
    kept = _thin(points, 60)
    assert len(kept) < 150
    assert (500, 50.0) in kept and (700, "NaN") in kept and kept[-1] == (999, 1.0)


@pytest.fixture
def live(tmp_path):
    with LiveServer(f"sqlite:///{tmp_path / 'mcp.db'}") as server:
        yield server


def make_agent_token(live, access="agent"):
    import httpx2 as httpx

    response = httpx.post(live.url + "/api/agent-tokens", headers={"Authorization": f"Bearer {TOKEN}"},
                          json={"name": "Claude in fno", "provider": "claude",
                                "project": "fno-experiments", "access": access})
    response.raise_for_status()
    return response.json()


def seed(live):
    api = Api(live.url, TOKEN)
    for run_id, width, loss in (("a", "32", 0.5), ("b", "64", 0.3)):
        api.request("PUT", f"/api/runs/{run_id}", body={
            "name": f"fno-{width}", "project": "fno", "totalSteps": 10,
            "hyperparameters": {"width": width, "modes": "12"}})
        api.request("POST", f"/api/runs/{run_id}/events", body={"events": [
            {"type": "metrics", "step": s, "values": {"train/loss": loss * 2 / s,
                                                     "val/loss": loss + 0.1 / s}}
            for s in range(1, 11)]})
    api.request("POST", "/api/runs/b/events", body={"events": [
        {"type": "output", "start": 0, "lines": ["Traceback", "ValueError: boom"]},
        {"type": "status", "status": "crashed", "message": "ValueError: boom"}]})
    api.request("PUT", "/api/board/c1", body={"title": "Sweep width", "project": "fno",
                                              "checklist": [{"text": "Submit"}]})


def test_an_agent_works_through_the_tools(live):
    seed(live)
    token = make_agent_token(live)
    api = Api(live.url, TOKEN)
    api.request("PUT", "/api/board/c1", body={"title": "Sweep width", "project": "fno",
                                              "checklist": [{"text": "Submit"}],
                                              "assignee": token["id"]})
    server = Server(Tools(Api(live.url, token["token"])))

    me, _ = call(server, "whoami")
    assert (me["access"], me["provider"], me["project"]) == ("agent", "anthropic", "fno-experiments")

    listed, _ = call(server, "list_runs", project="fno")
    assert [r["id"] for r in listed["runs"]] == ["b", "a"]
    assert listed["projects"] == {"fno": 2}
    crashed, _ = call(server, "list_runs", status="crashed")
    assert [r["id"] for r in crashed["runs"]] == ["b"]
    found, _ = call(server, "list_runs", search="width 32")
    assert [r["id"] for r in found["runs"]] == ["a"]

    bundle, _ = call(server, "run_bundle", run_id="b")
    assert bundle["output"]["lines"][-1] == "ValueError: boom"
    assert bundle["metrics"]["val/loss"]["count"] == 10

    run, _ = call(server, "get_run", run_id="a")
    assert run["metrics"]["val/loss"]["min"] == pytest.approx(0.51)
    curve, _ = call(server, "get_metric", run_id="a", name="train/loss", max_points=10)
    assert curve["count"] == 10 and curve["points"][0] == [1, 1.0]

    compared, _ = call(server, "compare_runs", run_ids=["a", "b"])
    assert compared["settingsThatDiffer"] == {"width": {"a": "32", "b": "64"}}

    similar, _ = call(server, "similar_runs", config={"width": 64, "modes": 12})
    assert similar[0]["id"] == "b" and similar[0]["differences"] == 0

    checks, _ = call(server, "run_checks", run_id="a")
    assert "model" in [c["id"] for c in checks["checks"]]

    cards, _ = call(server, "list_cards", assigned_to_me=True)
    assert [c["id"] for c in cards["cards"]] == ["c1"]
    card, error = call(server, "update_card", card_id="c1", column="running",
                       note="Submitted job 1.", check={"Submit": True}, link_runs=["a"])
    assert not error, card
    assert card["column"] == "running" and card["checklist"][0]["done"] is True

    new, error = call(server, "add_card", title="Follow up", project="fno")
    assert not error and new["assignee"]["id"] == token["id"]

    note, error = call(server, "add_run_note", run_id="b", text="Crashed on a NaN in the data.")
    assert not error and note["provider"] == "anthropic"

    suggestion, error = call(server, "suggest_run", parent_run_id="b", changes={"width": 128},
                             reason="Wider was better.")
    assert not error and suggestion["changes"] == {"width": "128"}

    activity, _ = call(server, "agent_activity", mine=True)
    assert [a["action"] for a in activity] == ["suggested", "run-note", "card-created",
                                               "card-updated"]

    message, error = call(server, "get_run", run_id="nope")
    assert error and "404" in message
    message, error = call(server, "get_run", run_id="../etc")
    assert error and "isn't an id" in message


def test_a_read_only_agent_is_told_it_cant_write(live):
    seed(live)
    token = make_agent_token(live, access="read")
    server = Server(Tools(Api(live.url, token["token"])))
    message, error = call(server, "add_run_note", run_id="a", text="hi")
    assert error and "can only read" in message
    listed, error = call(server, "list_runs")
    assert not error and listed["matching"] == 2


def test_check_code_runs_doctor(tmp_path, live):
    script = tmp_path / "train.py"
    script.write_text("import soliton\nrun = soliton.init('x')\n")
    server = Server(Tools(Api(live.url, TOKEN)))
    result, error = call(server, "check_code", paths=[str(script)])
    assert not error and "total-steps" in [c["id"] for c in result["files"][0]["checks"]]


# soliton doctor --------------------------------------------------------------------------------


GOOD_SCRIPT = textwrap.dedent("""
    import soliton, torch

    with soliton.init("fno", project="p", total_steps=100, train_samples=10,
                      val_samples=2, id=saved_id) as run:
        run.watch(model)
        for step in range(100):
            if step % 20 == 0:
                run.log({"train/loss": 1.0}, step=step)
            if step % 50 == 0:
                run.log({"val/loss": 1.0}, step=step)
            if run.should_stop():
                torch.save({}, "checkpoint.pt")
                break
""")


def ids(checks):
    return [c["id"] for c in checks]


def test_doctor_is_happy_with_a_complete_script():
    assert check_python(GOOD_SCRIPT) == []


def test_doctor_finds_what_a_script_is_missing():
    script = textwrap.dedent("""
        import soliton, torch
        run = soliton.init("fno")
        for step in range(10):
            run.log({"loss": 1.0}, step=step)
        torch.load("checkpoint.pt")
        SOLITON_TOKEN = "abcdefghijklmnopqrstuvwx"
    """)
    found = check_python(script)
    assert ids(found)[:3] == ["token-in-code", "total-steps", "should-stop"]
    assert {"samples", "project", "train-loss", "validation", "model", "resume",
            "log-every-step", "finish"} <= set(ids(found))
    assert next(c for c in found if c["id"] == "total-steps")["line"] == 3


def test_doctor_on_unmonitored_and_broken_scripts():
    assert ids(check_python("import torch\n")) == ["no-soliton"]
    assert ids(check_python("import soliton\n")) == ["no-init"]
    assert ids(check_python("def (:\n")) == ["syntax"]
    sim = check_python("import soliton\nwith soliton.simulate('heat') as sim:\n    pass\n")
    assert ids(sim) == ["t-end"]


def test_doctor_checks_job_scripts(monkeypatch):
    monkeypatch.setenv("SOLITON_AGENT", "none")
    bad = "#!/bin/bash\n#SBATCH -p gpu\nexport SOLITON_TOKEN=abcdefghijklmnopqrstuvwxyz\npython train.py\n"
    assert ids(check_job_script(bad)) == ["token-in-script", "exec", "signal", "env",
                                          "soliton-dir"]
    good = ("#!/bin/bash\n#SBATCH --signal=B:TERM@60\nsource ~/.soliton_env\n"
            "export SOLITON_DIR=$SCRATCH/soliton-runs\nexec python train.py\n")
    assert check_job_script(good) == []
    assert check_job_script(good.replace("exec python", "srun python")) == []


def test_doctor_reads_folders_and_counts_warnings(tmp_path, monkeypatch):
    monkeypatch.setenv("SOLITON_AGENT", "none")
    (tmp_path / "train.py").write_text(GOOD_SCRIPT)
    (tmp_path / "job.sbatch").write_text("#SBATCH -p gpu\npython train.py\n")
    (tmp_path / "notes.txt").write_text("hi")
    result = check_paths([str(tmp_path)])
    assert [f["kind"] for f in result["files"]] == ["job script", "python"]
    assert result["warnings"] == 2
