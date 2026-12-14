"""`soliton mcp`: Soliton as tools for coding agents, over the Model Context
Protocol (MCP), on stdin and stdout.

    soliton setup --agent --server https://runs.example.com   # once: paste an agent token
    claude mcp add soliton -- python3 -m soliton mcp            # Claude Code
    codex mcp add soliton -- python3 -m soliton mcp             # Codex

The agent then lists and reads runs, debugs crashes from one bundle, checks
what a run's monitoring is missing, finds runs with nearly the same
settings before launching one, works through the board cards assigned to
it, writes notes on runs and suggests runs to try, all through the
server's API with the token in ~/.soliton_agent_env (or SOLITON_SERVER and
SOLITON_TOKEN), which never reaches the agent. What a tool may do is what
the token may: an agent token made with "Read only" access only reads.

Standard library only, like the rest of the logger: JSON-RPC 2.0, one
message per line (MCP's stdio transport).
"""

from __future__ import annotations

import json
import math
import os
import re
import secrets
import shlex
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Dict, List, Mapping, Optional, TextIO, Tuple

from ._agent import agent_headers, agent_info, provider_name
from ._util import urlopen

PROTOCOL_VERSIONS = ("2025-06-18", "2025-03-26", "2024-11-05")  # Newest first.
AGENT_FILE = "~/.soliton_agent_env"
JOB_ENV_FILE = "~/.soliton_env"

INSTRUCTIONS = """Soliton monitors the user's training runs and simulations (loss curves,
settings, health warnings, Slurm jobs, crashes). Use these tools to read runs
instead of scraping the app or calling the API by hand.
- Debugging a crashed or misbehaving run: run_bundle (traceback, last metric
  values, settings, job, Reproduce: commit and command) before guessing.
- Before launching a run: similar_runs with its settings, to see whether it,
  or nearly, was tried already and how it went.
- After adding monitoring or when a run looks wrong: run_checks.
- Work assigned to you is on the board: list_cards with assigned_to_me, then
  update_card as you go (move it to Running when you submit, to Done with a
  note on what you found). Write findings on runs with add_run_note.
- Ideas for the next run go to suggest_run; the person decides in the app.
Never ask the user for tokens: this server already has one."""


NOT_SET_UP = ("Soliton isn't set up for agents on this machine. Ask the person to make an agent "
              "token in the app (Settings → Agents) and run `soliton setup --agent --server "
              "<address>` in a terminal they type in (it asks for the token without showing "
              "it). Never ask for the token in the chat.")


class ApiError(Exception):
    """A request the server refused or couldn't answer: shown to the agent."""


def read_env_file(path: Path) -> Dict[str, str]:
    """NAME=value lines (with or without `export`) of a shell env file."""
    values: Dict[str, str] = {}
    try:
        text = path.read_text()
    except OSError:
        return values
    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):].strip()
        name, sep, raw = line.partition("=")
        if not sep or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name):
            continue
        try:
            parts = shlex.split(raw)
        except ValueError:
            continue
        values[name] = parts[0] if parts else ""
    return values


def find_credentials(env: Mapping[str, str] = os.environ,
                     env_file: Optional[str] = None) -> Tuple[Optional[str], Optional[str], str]:
    """(server, token, where they came from): [env_file] or
    ~/.soliton_agent_env first, then SOLITON_SERVER/SOLITON_TOKEN, then
    ~/.soliton_env (usually a job token, which can't read: whoami says so)."""
    candidates = [env_file or AGENT_FILE]
    for candidate in candidates:
        path = Path(os.path.expanduser(candidate))
        values = read_env_file(path)
        if values.get("SOLITON_SERVER") and values.get("SOLITON_TOKEN"):
            return values["SOLITON_SERVER"], values["SOLITON_TOKEN"], candidate
    if env.get("SOLITON_SERVER") and env.get("SOLITON_TOKEN"):
        return env["SOLITON_SERVER"], env["SOLITON_TOKEN"], "the environment"
    values = read_env_file(Path(os.path.expanduser(JOB_ENV_FILE)))
    if values.get("SOLITON_SERVER") and values.get("SOLITON_TOKEN"):
        return values["SOLITON_SERVER"], values["SOLITON_TOKEN"], JOB_ENV_FILE
    return None, None, ""


class Api:
    """The server's HTTP API, with the token and, for the main token, who
    the agent is (X-Soliton-Agent headers)."""

    def __init__(self, server: str, token: str, headers: Optional[Dict[str, str]] = None,
                 timeout: float = 30) -> None:
        self.server = server.rstrip("/")
        self._token = token
        self._headers = headers or {}
        self._timeout = timeout

    def request(self, method: str, path: str, params: Optional[Dict[str, Any]] = None,
                body: Any = None) -> Any:
        query = {k: v for k, v in (params or {}).items() if v is not None}
        url = self.server + path + ("?" + urllib.parse.urlencode(query) if query else "")
        data = None if body is None else json.dumps(body).encode()
        request = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": f"Bearer {self._token}", "User-Agent": "soliton-mcp",
            "Accept": "application/json",
            **({"Content-Type": "application/json"} if data is not None else {}),
            **self._headers,
        })
        try:
            with urlopen(request, timeout=self._timeout) as response:
                raw = response.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            raise ApiError(_explain(error, self.server)) from None
        except (urllib.error.URLError, OSError) as error:
            reason = getattr(error, "reason", error)
            raise ApiError(f"Can't reach the Soliton server at {self.server}: {reason}") from None

    def get(self, path: str, **params: Any) -> Any:
        return self.request("GET", path, params)


def _explain(error: urllib.error.HTTPError, server: str) -> str:
    try:
        body = json.loads(error.read() or b"{}")
        detail = body.get("detail") if isinstance(body, dict) else ""
    except (ValueError, OSError):
        detail = ""
    if isinstance(detail, list):  # FastAPI's validation errors.
        detail = "; ".join(f"{'.'.join(str(p) for p in d.get('loc', [])[1:])}: {d.get('msg')}"
                           for d in detail if isinstance(d, dict))
    if 300 <= error.code < 400:
        return (f"{server} redirects elsewhere; the token wasn't sent. Fix the address in "
                f"{AGENT_FILE}.")
    if error.code == 401:
        return ("The server rejected the token (removed, or a new main token was made). Ask "
                "the person for a new agent token: Settings → Agents, then `soliton setup "
                "--agent` in a terminal they type in.")
    if error.code == 404 and detail == "Not Found":
        return f"{server} is older than this tool (no such route): ask the person to update it."
    return f"HTTP {error.code}: {detail or error.reason}"


# Tools --------------------------------------------------------------------------

Tool = Tuple[Dict[str, Any], Callable[["Tools", Dict[str, Any]], Any]]


def _schema(properties: Dict[str, Any], required: Tuple[str, ...] = ()) -> Dict[str, Any]:
    return {"type": "object", "properties": properties, "required": list(required),
            "additionalProperties": False}


STRING = {"type": "string"}
RUN_ID = {"type": "string", "description": "The run's id (list_runs gives it)."}


class Tools:
    """The tools, each a JSON Schema and a function of its arguments."""

    def __init__(self, api: Api, local: Optional[Dict[str, str]] = None) -> None:
        self.api = api
        self.local = local  # Who runs this, as detected here (_agent.py).
        self._me: Optional[Dict[str, Any]] = None

    def me(self) -> Dict[str, Any]:
        if self._me is None:
            self._me = self.api.get("/api/agents/me")
        return self._me

    # Reading runs

    def whoami(self, _: Dict[str, Any]) -> Any:
        me = dict(self.me())
        me["server"] = self.api.server
        me["can"] = {
            "main": "everything the app can (it's the server's main token)",
            "agent": "read runs, data and the board; write notes on runs, update board cards, "
                     "suggest runs",
            "read": "read runs, data and the board only",
        }.get(me.get("access"), "")
        if me.get("access") == "main" and self.local:
            me.update({k: v for k, v in self.local.items() if not me.get(k)})
        return me

    def list_runs(self, args: Dict[str, Any]) -> Any:
        status = args.get("status")
        runs = self.api.get("/api/runs", status=status if status and status != "all" else None)
        project, tag = args.get("project"), args.get("tag")
        words = (args.get("search") or "").lower().split()
        rows, projects = [], {}
        for run in runs:
            projects[run.get("project") or ""] = projects.get(run.get("project") or "", 0) + 1
            if project is not None and run.get("project") != project:
                continue
            if tag and tag not in (run.get("tags") or []):
                continue
            if words:
                agent = ((run.get("system") or {}).get("agent") or {})
                text = " ".join(str(x) for x in (
                    run.get("id"), run.get("name"), run.get("project"), run.get("host"),
                    " ".join(run.get("tags") or []), run.get("notes"), agent.get("provider"),
                    agent.get("project"), agent.get("name"),
                    " ".join(f"{k} {v}" for k, v in (run.get("hyperparameters") or {}).items()),
                )).lower()
                if not all(word in text for word in words):
                    continue
            rows.append(_run_row(run))
        limit = int(args.get("limit") or 25)
        return {"runs": rows[:limit], "matching": len(rows), "allRuns": len(runs),
                "projects": projects}

    def get_run(self, args: Dict[str, Any]) -> Any:
        run_id = _id(args["run_id"])
        run = self.api.get(f"/api/runs/{run_id}")
        summary = self.api.get(f"/api/runs/{run_id}/metrics/summary")
        return {**_run_full(run), "metrics": summary}

    def get_metric(self, args: Dict[str, Any]) -> Any:
        run_id, name = _id(args["run_id"]), args["name"]
        max_points = max(10, min(int(args.get("max_points") or 200), 2000))
        steps: List[int] = []
        values: List[Any] = []
        after = -1
        while True:
            page = self.api.get(f"/api/runs/{run_id}/metrics/points", name=name, after=after,
                                limit=50_000)
            steps.extend(page["steps"])
            values.extend(page["values"])
            if page.get("next") is None:
                break
            after = page["next"]
        if not steps:
            return {"name": name, "points": [], "note": "No such metric on this run: get_run "
                                                        "lists its metrics."}
        kept = _thin(list(zip(steps, values)), max_points)
        return {"name": name, "count": len(steps), "shown": len(kept),
                "points": [[s, v] for s, v in kept]}

    def compare_runs(self, args: Dict[str, Any]) -> Any:
        ids = [_id(i) for i in args["run_ids"]][:6]
        runs = [self.api.get(f"/api/runs/{i}") for i in ids]
        summaries = {i: self.api.get(f"/api/runs/{i}/metrics/summary") for i in ids}
        keys = sorted({k for r in runs for k in (r.get("hyperparameters") or {})})
        differ = {k: {r["id"]: (r.get("hyperparameters") or {}).get(k) for r in runs}
                  for k in keys if len({(r.get("hyperparameters") or {}).get(k) for r in runs}) > 1}
        wanted = args.get("metrics") or [m for m in ("val/rel_l2", "val/loss", "train/loss")
                                         if any(m in s for s in summaries.values())]
        metrics = {m: {i: {k: summaries[i][m].get(k) for k in ("final", "min", "minStep")}
                       if m in summaries[i] else None for i in ids} for m in wanted}
        return {"runs": [_run_row(r) for r in runs], "settingsThatDiffer": differ,
                "sameSettings": len(keys) - len(differ), "metrics": metrics}

    def run_bundle(self, args: Dict[str, Any]) -> Any:
        return self.api.get(f"/api/runs/{_id(args['run_id'])}/bundle")

    def run_output(self, args: Dict[str, Any]) -> Any:
        output = self.api.get(f"/api/runs/{_id(args['run_id'])}/output")
        lines = max(1, min(int(args.get("lines") or 100), 1000))
        return {"lines": output["lines"][-lines:], "printedInAll": output["total"],
                "keptOnServer": len(output["lines"])}

    def run_checks(self, args: Dict[str, Any]) -> Any:
        checks = self.api.get(f"/api/runs/{_id(args['run_id'])}/checks")
        return {"checks": checks} if checks else {"checks": [], "note": "Nothing missing."}

    def similar_runs(self, args: Dict[str, Any]) -> Any:
        limit = int(args.get("limit") or 5)
        if args.get("run_id"):
            return self.api.get(f"/api/runs/{_id(args['run_id'])}/similar", limit=limit,
                                sameProject=str(args.get("same_project", True)).lower())
        config = args.get("config")
        if not isinstance(config, dict) or not config:
            raise ApiError("Give run_id, or config: the settings (name → value) to compare.")
        return self.api.request("POST", "/api/similar", body={
            "config": {str(k): _text(v) for k, v in config.items()},
            "project": args.get("project"), "limit": limit})

    def list_datasets(self, args: Dict[str, Any]) -> Any:
        words = (args.get("search") or "").lower().split()
        found = []
        for d in self.api.get("/api/datasets"):
            text = " ".join(str(d.get(k) or "") for k in
                            ("name", "source", "host", "format", "location", "description")).lower()
            if all(w in text for w in words):
                found.append({k: d.get(k) for k in ("id", "name", "version", "samples", "splits",
                                                     "sizeBytes", "format", "location", "host",
                                                     "source", "description")})
        return {"datasets": found}

    # The board

    def list_cards(self, args: Dict[str, Any]) -> Any:
        mine = bool(args.get("assigned_to_me"))
        cards = self.api.get("/api/board", assignedTo="me" if mine else None)
        project, column = args.get("project"), args.get("column")
        shown = [c for c in cards if (project is None or c.get("project") == project)
                 and (column is None or c.get("column") == column)]
        result: Dict[str, Any] = {"cards": shown}
        if mine and not shown and self.me().get("access") == "main":
            result["note"] = ("This is the main token: cards are assigned to agent tokens. "
                              "Leave out assigned_to_me to see every card.")
        return result

    def update_card(self, args: Dict[str, Any]) -> Any:
        body: Dict[str, Any] = {}
        for key, field in (("title", "title"), ("column", "column"), ("note", "note")):
            if args.get(key):
                body[field] = args[key]
        if args.get("check"):
            body["check"] = {str(k): bool(v) for k, v in args["check"].items()}
        if args.get("add_checklist"):
            body["addChecklist"] = list(args["add_checklist"])
        links = [{"kind": "run", "id": _id(i)} for i in args.get("link_runs") or []]
        links += [{"kind": "dataset", "id": _id(i)} for i in args.get("link_datasets") or []]
        if links:
            body["addLinks"] = links
        if not body:
            raise ApiError("Nothing to change: give column, note, check, add_checklist, "
                           "link_runs, link_datasets or title.")
        return self.api.request("PATCH", f"/api/board/{_id(args['card_id'])}", body=body)

    def add_card(self, args: Dict[str, Any]) -> Any:
        me = self.me()
        card_id = "a-" + secrets.token_hex(6)
        body = {
            "title": args["title"], "project": args.get("project") or "",
            "column": args.get("column") or "todo", "notes": args.get("notes") or "",
            "checklist": [{"text": t} for t in args.get("checklist") or []],
            "links": [{"kind": "run", "id": _id(i)} for i in args.get("link_runs") or []],
            "position": 1e9,
            "assignee": me.get("tokenId") if args.get("assign_to_me", True) else None,
        }
        return self.api.request("PUT", f"/api/board/{card_id}", body=body)

    # Writing

    def add_run_note(self, args: Dict[str, Any]) -> Any:
        return self.api.request("POST", f"/api/runs/{_id(args['run_id'])}/agent-notes",
                                body={"text": args["text"]})

    def suggest_run(self, args: Dict[str, Any]) -> Any:
        changes = args.get("changes")
        if not isinstance(changes, dict) or not changes:
            raise ApiError("changes: the settings to change, name → new value (\"\" removes one).")
        suggestion = self.api.request("POST", "/api/suggestions", body={
            "parent": _id(args["parent_run_id"]) if args.get("parent_run_id") else None,
            "project": args.get("project") or "",
            "changes": {str(k): _text(v) for k, v in changes.items()},
            "reason": args.get("reason") or ""})
        return {**suggestion, "note": "Shown in the app's family tree (Overview → How you got "
                                      "here) until the person sends it to an agent or dismisses it."}

    def list_suggestions(self, args: Dict[str, Any]) -> Any:
        return self.api.get("/api/suggestions", project=args.get("project"),
                            status=args.get("status") or "open")

    def agent_activity(self, args: Dict[str, Any]) -> Any:
        token_id = self.me().get("tokenId") if args.get("mine") else None
        return self.api.get("/api/agent-activity", limit=int(args.get("limit") or 30),
                            tokenId=token_id, project=args.get("project"))

    def check_code(self, args: Dict[str, Any]) -> Any:
        from ._doctor import check_paths

        return check_paths([str(p) for p in args["paths"]])


READ = {"readOnlyHint": True, "openWorldHint": False}
WRITE = {"readOnlyHint": False, "destructiveHint": False, "openWorldHint": False}

TOOLS: List[Tool] = [
    ({"name": "whoami", "title": "Who am I on Soliton",
      "description": "Which Soliton server this is, who the token is (agent name, provider, "
                     "project) and what it may do.",
      "inputSchema": _schema({}), "annotations": READ}, Tools.whoami),
    ({"name": "list_runs", "title": "List runs",
      "description": "The user's training runs and simulations, newest first: status, progress, "
                     "project, tags, the agent that started each, and the latest train/loss. "
                     "Also how many runs each project has.",
      "inputSchema": _schema({
          "project": {"type": "string", "description": "Exact project name."},
          "status": {"type": "string", "enum": ["live", "finished", "crashed", "queued", "all"]},
          "tag": STRING,
          "search": {"type": "string",
                     "description": "Words that must all appear (name, settings, notes, ...)."},
          "limit": {"type": "integer", "minimum": 1, "maximum": 500, "default": 25}}),
      "annotations": READ}, Tools.list_runs),
    ({"name": "get_run", "title": "Get a run",
      "description": "One run in full: settings, status and message, health warnings, Slurm "
                     "jobs, machine, Reproduce (commit, command), notes and agent notes, and "
                     "each metric's count, first, final, min and max.",
      "inputSchema": _schema({"run_id": RUN_ID}, ("run_id",)), "annotations": READ}, Tools.get_run),
    ({"name": "get_metric", "title": "Get a metric's curve",
      "description": "One metric of one run as [step, value] points, thinned to max_points "
                     "(keeping spikes and NaN). NaN and infinity come as strings.",
      "inputSchema": _schema({"run_id": RUN_ID, "name": {"type": "string",
                                                         "description": "e.g. val/loss"},
                              "max_points": {"type": "integer", "minimum": 10, "maximum": 2000,
                                             "default": 200}}, ("run_id", "name")),
      "annotations": READ}, Tools.get_metric),
    ({"name": "compare_runs", "title": "Compare runs",
      "description": "2 to 6 runs side by side: only the settings that differ, and each "
                     "metric's final and lowest value per run.",
      "inputSchema": _schema({"run_ids": {"type": "array", "items": STRING, "minItems": 2,
                                          "maxItems": 6},
                              "metrics": {"type": "array", "items": STRING}}, ("run_ids",)),
      "annotations": READ}, Tools.compare_runs),
    ({"name": "run_bundle", "title": "Everything about a run's end",
      "description": "For debugging a crashed, stopped or misbehaving run in one call: its "
                     "status and message, health warnings, settings, jobs, machine, Reproduce "
                     "(git commit, dirty files, command, job script), the last 80 lines it "
                     "printed (traceback included), each metric's summary with its last 10 "
                     "values, and monitoring checks.",
      "inputSchema": _schema({"run_id": RUN_ID}, ("run_id",)), "annotations": READ},
     Tools.run_bundle),
    ({"name": "run_output", "title": "What a run printed",
      "description": "The last lines a run's script printed (the server keeps 1,000).",
      "inputSchema": _schema({"run_id": RUN_ID, "lines": {"type": "integer", "minimum": 1,
                                                          "maximum": 1000, "default": 100}},
                             ("run_id",)), "annotations": READ}, Tools.run_output),
    ({"name": "run_checks", "title": "Check a run's monitoring",
      "description": "What a run's Soliton monitoring is missing or got wrong (no total_steps, "
                     "Stop ignored, the job never got SIGTERM, no validation metric, ...), each "
                     "with the fix.",
      "inputSchema": _schema({"run_id": RUN_ID}, ("run_id",)), "annotations": READ},
     Tools.run_checks),
    ({"name": "similar_runs", "title": "Find runs with nearly the same settings",
      "description": "Before launching: the runs whose settings are closest to these (or to a "
                     "run's), with what differs, how each ended and its best val/rel_l2, "
                     "val/loss or train/loss. Shows whether something was tried already.",
      "inputSchema": _schema({
          "run_id": {"type": "string", "description": "Compare to this run's settings..."},
          "config": {"type": "object", "description": "...or to these settings (name → value, "
                                                      "as the runs log them)."},
          "project": STRING, "same_project": {"type": "boolean", "default": True},
          "limit": {"type": "integer", "minimum": 1, "maximum": 50, "default": 5}}),
      "annotations": READ}, Tools.similar_runs),
    ({"name": "list_datasets", "title": "List datasets",
      "description": "Registered datasets: size, samples, splits, where they are stored.",
      "inputSchema": _schema({"search": STRING}), "annotations": READ}, Tools.list_datasets),
    ({"name": "list_cards", "title": "List board cards",
      "description": "The to-do board's cards (Ideas, To do, Running, Done per project), with "
                     "notes, checklist, linked runs and the agent assigned. assigned_to_me: "
                     "the work assigned to you.",
      "inputSchema": _schema({"assigned_to_me": {"type": "boolean", "default": False},
                              "project": STRING,
                              "column": {"type": "string",
                                         "enum": ["ideas", "todo", "running", "done"]}}),
      "annotations": READ}, Tools.list_cards),
    ({"name": "update_card", "title": "Update a board card",
      "description": "Move a card (e.g. to running when you submit, done when finished), add a "
                     "note (added below the person's, signed), tick or add checklist items, "
                     "link runs or datasets. Never deletes anything.",
      "inputSchema": _schema({
          "card_id": STRING,
          "column": {"type": "string", "enum": ["ideas", "todo", "running", "done"]},
          "note": STRING, "title": STRING,
          "check": {"type": "object", "description": "Checklist item text → done (true/false).",
                    "additionalProperties": {"type": "boolean"}},
          "add_checklist": {"type": "array", "items": STRING},
          "link_runs": {"type": "array", "items": STRING},
          "link_datasets": {"type": "array", "items": STRING}}, ("card_id",)),
      "annotations": WRITE}, Tools.update_card),
    ({"name": "add_card", "title": "Add a board card",
      "description": "A new card on the board (e.g. a follow-up you found), assigned to you "
                     "unless assign_to_me is false.",
      "inputSchema": _schema({
          "title": STRING, "project": STRING, "notes": STRING,
          "column": {"type": "string", "enum": ["ideas", "todo", "running", "done"],
                     "default": "todo"},
          "checklist": {"type": "array", "items": STRING},
          "link_runs": {"type": "array", "items": STRING},
          "assign_to_me": {"type": "boolean", "default": True}}, ("title",)),
      "annotations": WRITE}, Tools.add_card),
    ({"name": "add_run_note", "title": "Write a note on a run",
      "description": "A note on a run, shown under the person's own note with your name: what "
                     "you found, why it crashed, how it compares. Doesn't change their note.",
      "inputSchema": _schema({"run_id": RUN_ID, "text": {"type": "string", "maxLength": 4000}},
                             ("run_id", "text")), "annotations": WRITE}, Tools.add_run_note),
    ({"name": "suggest_run", "title": "Suggest a run to try",
      "description": "Suggest a next run: a parent run's settings with some changed, and why. "
                     "Shown in the app's family tree; the person sends it to an agent (as a "
                     "board card) or dismisses it. Doesn't launch anything.",
      "inputSchema": _schema({
          "parent_run_id": STRING,
          "changes": {"type": "object", "description": "Setting → new value (\"\" removes it), "
                                                       "using the names the runs log."},
          "reason": STRING, "project": STRING}, ("changes",)),
      "annotations": WRITE}, Tools.suggest_run),
    ({"name": "list_suggestions", "title": "List suggested runs",
      "description": "Runs agents suggested, and whether the person sent them on or dismissed "
                     "them.",
      "inputSchema": _schema({"project": STRING, "status": {
          "type": "string", "enum": ["open", "accepted", "dismissed", "all"], "default": "open"}}),
      "annotations": READ}, Tools.list_suggestions),
    ({"name": "agent_activity", "title": "What agents did",
      "description": "Recent actions of agents on this server: runs they started, notes, card "
                     "changes, suggestions. mine: only yours.",
      "inputSchema": _schema({"limit": {"type": "integer", "minimum": 1, "maximum": 1000,
                                        "default": 30},
                              "mine": {"type": "boolean", "default": False}, "project": STRING}),
      "annotations": READ}, Tools.agent_activity),
    ({"name": "check_code", "title": "Check monitoring code",
      "description": "`soliton doctor` on local files: a training or simulation script (.py) "
                     "or a Slurm job script, for what its Soliton monitoring is missing "
                     "(total_steps, should_stop, exec python and --signal for SIGTERM, tokens "
                     "in code, ...). Paths are on this machine.",
      "inputSchema": _schema({"paths": {"type": "array", "items": STRING, "minItems": 1}},
                             ("paths",)), "annotations": READ}, Tools.check_code),
]


# Helpers ------------------------------------------------------------------------


def _id(value: Any) -> str:
    text = str(value).strip()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}", text):
        raise ApiError(f"{text!r} isn't an id: letters, digits, '.', '_' and '-' only")
    return urllib.parse.quote(text, safe="")


def _text(value: Any) -> str:
    if isinstance(value, bool):
        return str(value)
    if isinstance(value, float) and value.is_integer() and abs(value) < 1e15:
        return str(int(value))
    return "" if value is None else str(value)


def _number(value: Any) -> float:
    if isinstance(value, str):
        return {"NaN": math.nan, "Infinity": math.inf, "-Infinity": -math.inf}.get(value, math.nan)
    return math.nan if value is None else float(value)


def _thin(points: List[Tuple[int, Any]], limit: int) -> List[Tuple[int, Any]]:
    """At most about [limit] points: each bucket's first, lowest and highest
    (and any non-finite), so spikes and NaN stay visible."""
    if len(points) <= limit:
        return points
    size = max(1, math.ceil(len(points) * 3 / limit))
    kept: List[Tuple[int, Any]] = []
    for start in range(0, len(points), size):
        bucket = points[start:start + size]
        chosen = {0}
        finite = [(i, _number(v)) for i, (_, v) in enumerate(bucket) if math.isfinite(_number(v))]
        if finite:
            chosen.add(min(finite, key=lambda p: p[1])[0])
            chosen.add(max(finite, key=lambda p: p[1])[0])
        chosen.update(i for i, (_, v) in enumerate(bucket) if not math.isfinite(_number(v)))
        kept.extend(bucket[i] for i in sorted(chosen))
    if kept[-1] != points[-1]:
        kept.append(points[-1])
    return kept


def _agent_label(run: Dict[str, Any]) -> Optional[str]:
    agent = (run.get("system") or {}).get("agent")
    if not isinstance(agent, dict):
        return None
    label = provider_name(str(agent.get("provider") or ""))
    return f"{label} · {agent['project']}" if agent.get("project") else label


def _run_row(run: Dict[str, Any]) -> Dict[str, Any]:
    preview = run.get("lossPreview") or []
    total = run.get("totalSteps") or 0
    row = {
        "id": run.get("id"), "name": run.get("name"), "project": run.get("project"),
        "status": run.get("status"), "statusMessage": run.get("statusMessage"),
        "kind": "simulation" if run.get("simulation") else "training",
        "startedAt": run.get("startedAt"), "endedAt": run.get("endedAt"),
        "progress": f"{run.get('currentStep', 0)}/{total}" if total else run.get("currentStep"),
        "host": run.get("host"), "tags": run.get("tags") or [],
        "latestTrainLoss": preview[-1] if preview else None,
        "startedBy": _agent_label(run),
    }
    if run.get("health"):
        row["health"] = [h.get("message") for h in run["health"][:3]]
    return {k: v for k, v in row.items() if v not in (None, [], "")}


def _run_full(run: Dict[str, Any]) -> Dict[str, Any]:
    system = dict(run.get("system") or {})
    repro = system.pop("repro", None)
    full = {k: v for k, v in run.items() if k not in ("architecture", "lossPreview", "system")}
    full["system"] = system
    if repro:
        full["repro"] = repro
    full["startedBy"] = _agent_label(run)
    return full


# The protocol --------------------------------------------------------------------


class Server:
    """Answers MCP messages (initialize, tools/list, tools/call, ping)."""

    def __init__(self, tools: Optional[Tools], problem: str = NOT_SET_UP) -> None:
        self.tools = tools
        self.problem = problem  # Why there are no tools (no credentials).
        self._by_name = {schema["name"]: (schema, handler) for schema, handler in TOOLS}

    def handle(self, message: Any) -> Optional[Dict[str, Any]]:
        if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
            return _error(None, -32600, "Invalid request")
        method, ident = message.get("method"), message.get("id")
        if not isinstance(method, str):  # A response to us: we send no requests.
            return None
        params = message.get("params") or {}
        notification = "id" not in message
        try:
            result = self._dispatch(method, params)
        except _RpcError as error:
            return None if notification else _error(ident, error.code, str(error))
        if notification:
            return None
        return {"jsonrpc": "2.0", "id": ident, "result": result}

    def _dispatch(self, method: str, params: Dict[str, Any]) -> Any:
        if method == "initialize":
            asked = params.get("protocolVersion")
            version = asked if asked in PROTOCOL_VERSIONS else PROTOCOL_VERSIONS[0]
            from . import __version__

            return {"protocolVersion": version,
                    "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": {"name": "soliton", "title": "Soliton", "version": __version__},
                    "instructions": INSTRUCTIONS}
        if method == "ping":
            return {}
        if method.startswith("notifications/"):
            return None
        if method == "tools/list":
            return {"tools": [schema for schema, _ in TOOLS]}
        if method == "tools/call":
            return self._call(params.get("name"), params.get("arguments") or {})
        if method in ("resources/list", "prompts/list"):
            return {method.split("/")[0]: []}
        raise _RpcError(-32601, f"Method not found: {method}")

    def _call(self, name: Any, arguments: Any) -> Dict[str, Any]:
        if name not in self._by_name:
            raise _RpcError(-32602, f"Unknown tool: {name}")
        if not isinstance(arguments, dict):
            raise _RpcError(-32602, "arguments must be an object")
        if self.tools is None:
            return _content(self.problem, error=True)
        schema, handler = self._by_name[name]
        missing = [key for key in schema["inputSchema"]["required"] if key not in arguments]
        if missing:
            return _content(f"Missing: {', '.join(missing)}", error=True)
        try:
            result = handler(self.tools, arguments)
        except ApiError as error:
            return _content(str(error), error=True)
        except (KeyError, TypeError, ValueError) as error:
            return _content(f"Bad arguments: {error}", error=True)
        return _content(json.dumps(result, ensure_ascii=False, separators=(",", ":")))


class _RpcError(Exception):
    def __init__(self, code: int, message: str) -> None:
        super().__init__(message)
        self.code = code


def _content(text: str, error: bool = False) -> Dict[str, Any]:
    return {"content": [{"type": "text", "text": text}], "isError": error}


def _error(ident: Any, code: int, message: str) -> Dict[str, Any]:
    return {"jsonrpc": "2.0", "id": ident, "error": {"code": code, "message": message}}


def serve(server: Server, stdin: TextIO = sys.stdin, stdout: TextIO = sys.stdout) -> None:
    """Reads one JSON-RPC message per line until stdin closes."""
    for line in stdin:
        line = line.strip()
        if not line:
            continue
        try:
            message = json.loads(line)
        except ValueError:
            reply: Any = _error(None, -32700, "Parse error")
        else:
            if isinstance(message, list):  # A batch (older protocol versions).
                reply = [r for r in (server.handle(m) for m in message) if r is not None] or None
            else:
                reply = server.handle(message)
        if reply is not None:
            stdout.write(json.dumps(reply, ensure_ascii=False) + "\n")
            stdout.flush()


def main(args) -> int:
    server_url, token, where = find_credentials(env_file=getattr(args, "env_file", None))
    if args.server:
        server_url = args.server
    local = agent_info() or None
    if not server_url or not token:
        print(f"soliton mcp: no server and token ({AGENT_FILE} or SOLITON_SERVER/SOLITON_TOKEN)",
              file=sys.stderr)
        serve(Server(None))
        return 0
    print(f"soliton mcp: {server_url} (token from {where})", file=sys.stderr)
    api = Api(server_url, token, agent_headers(local))
    serve(Server(Tools(api, local)))
    return 0
