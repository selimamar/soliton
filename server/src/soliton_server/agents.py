"""What coding agents (Claude Code, Codex, ...) can do on the server, and
what they did.

- **Agent tokens**: one per agent, made in the app (Settings → Agents),
  each with a name, the agent's provider and the project it works in, and
  its access: "read" (runs, data, the board) or "agent" (also notes on
  runs, board cards, suggested runs). None can delete anything or change
  tokens. Only hashes are kept.
- **Activity**: what agents did (started a run, wrote a note, moved a card,
  suggested a run), the latest ACTIVITY_KEPT.
- **Agent notes** on runs, apart from the person's own note.
- **Suggested runs**: a parent run and the settings to change, shown in the
  app's family tree until the person sends one to an agent (a board card,
  assigned to it) or dismisses it.
- For agents reading runs: the closest runs to some settings (`similar`),
  what a run's monitoring is missing (`checks`), and everything about a
  run's end in one answer (`bundle`).
"""

from __future__ import annotations

import hashlib
import math
import re
import secrets
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from datetime import datetime, timedelta

from sqlalchemy import delete, func, select
from sqlalchemy.orm import Session, sessionmaker

from .db import (
    AgentActivityRow,
    AgentTokenRow,
    BoardCardRow,
    MetricPointRow,
    RunAgentNoteRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
    RunSuggestionRow,
    RunSystemRow,
)
from .floats import encode_float, from_columns
from .schemas import AgentNoteIn, AgentTokenIn, BoardCardPatch, SuggestionIn

ACTIVITY_KEPT = 1000  # Latest agent actions kept.
AGENT_NOTES_KEPT = 50  # Latest agent notes kept per run.
TOKEN_TOUCH = timedelta(minutes=5)  # How often "last used" is written.

# Providers by what agents and people call them: the key is what is stored.
_PROVIDERS = {
    "anthropic": ("anthropic", "claude", "claude-code", "claude code", "claudecode"),
    "openai": ("openai", "open ai", "codex", "chatgpt", "gpt"),
    "google": ("google", "gemini", "gemini-cli", "jules"),
    "cursor": ("cursor",),
    "github": ("github", "copilot", "github-copilot"),
    "mistral": ("mistral", "le chat"),
}
_ALIASES = {alias: key for key, aliases in _PROVIDERS.items() for alias in aliases}


def normalize_provider(text: str | None) -> str:
    """"Claude Code" → "anthropic", "codex" → "openai"; anything else as
    given, lower case (at most 40 characters); "" for none."""
    clean = (text or "").strip().lower()
    return _ALIASES.get(clean, clean[:40])


def _token_hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


@dataclass(frozen=True)
class Agent:
    """Who made a request: the main token ("main"), the job token ("job"),
    or an agent token ("read" or "agent" access). For the main token, the
    agent says who it is in headers (X-Soliton-Agent...): taken as given,
    for the activity list only."""

    access: str
    token_id: str | None = None
    name: str = ""
    provider: str = ""
    project: str = ""

    @property
    def is_agent(self) -> bool:
        return self.token_id is not None or bool(self.provider or self.name)

    def to_json(self) -> dict:
        return {"access": self.access, "tokenId": self.token_id, "name": self.name,
                "provider": self.provider, "project": self.project}


def iso(value: datetime | None) -> str | None:
    from .store import iso as _iso

    return _iso(value)


class AgentStore:
    def __init__(self, sessions: sessionmaker, clock: Callable[[], datetime]):
        self._sessions = sessions
        self._clock = clock

    # Tokens ---------------------------------------------------------------

    def create_token(self, body: AgentTokenIn) -> dict:
        """A new agent token, shown this once (in "token")."""
        token = "sa_" + secrets.token_urlsafe(32)
        with self._sessions.begin() as session:
            row = AgentTokenRow(id=secrets.token_hex(6), name=body.name,
                                provider=normalize_provider(body.provider), project=body.project,
                                access=body.access, token_hash=_token_hash(token),
                                created_at=self._clock())
            session.add(row)
            session.flush()
            return {**_token_json(row), "token": token}

    def list_tokens(self) -> list[dict]:
        with self._sessions() as session:
            rows = session.scalars(select(AgentTokenRow).order_by(AgentTokenRow.created_at))
            return [_token_json(row) for row in rows]

    def delete_token(self, token_id: str) -> bool:
        """Its agent can do nothing more. Cards assigned to it stay so (the
        app shows the agent as removed)."""
        with self._sessions.begin() as session:
            row = session.get(AgentTokenRow, token_id)
            if row is None:
                return False
            session.delete(row)
            return True

    def delete_all_tokens(self) -> int:
        """Revokes every agent token (a new main token, in case the old one
        made some). Returns how many there were."""
        with self._sessions.begin() as session:
            rows = session.scalars(select(AgentTokenRow)).all()
            for row in rows:
                session.delete(row)
            return len(rows)

    def agent_for(self, token: str) -> Agent | None:
        """The agent this token was made for, or None."""
        if not token.startswith("sa_"):
            return None
        hashed = _token_hash(token)
        now = self._clock()
        with self._sessions() as session:
            row = session.scalars(select(AgentTokenRow).where(
                AgentTokenRow.token_hash == hashed)).first()
            if row is None:
                return None
            agent = Agent(access=row.access, token_id=row.id, name=row.name,
                          provider=row.provider, project=row.project)
            last = row.last_used_at
        if last is None or _aware(now) - _aware(last) > TOKEN_TOUCH:
            with self._sessions.begin() as session:
                row = session.get(AgentTokenRow, agent.token_id)
                if row is not None:
                    row.last_used_at = now
        return agent

    def _assignees(self, session: Session) -> dict[str, dict]:
        return {row.id: _agent_ref(row) for row in session.scalars(select(AgentTokenRow))}

    # Activity -------------------------------------------------------------

    def record(self, agent: Agent, action: str, kind: str, target: str, summary: str,
               session: Session | None = None) -> None:
        """Adds to the activity list (an agent's requests only)."""
        if not agent.is_agent:
            return
        row = AgentActivityRow(at=self._clock(), token_id=agent.token_id, agent=agent.name,
                               provider=agent.provider, project=agent.project, action=action,
                               target_kind=kind, target_id=target, summary=summary[:500])
        if session is not None:
            session.add(row)
            return
        with self._sessions.begin() as own:
            own.add(row)
            own.flush()
            oldest = own.scalar(select(AgentActivityRow.id).order_by(
                AgentActivityRow.id.desc()).offset(ACTIVITY_KEPT).limit(1))
            if oldest is not None:
                own.execute(delete(AgentActivityRow).where(AgentActivityRow.id <= oldest))

    def activity(self, limit: int = 100, token_id: str | None = None,
                 project: str | None = None) -> list[dict]:
        """Newest first."""
        with self._sessions() as session:
            query = select(AgentActivityRow).order_by(AgentActivityRow.id.desc()).limit(limit)
            if token_id is not None:
                query = query.where(AgentActivityRow.token_id == token_id)
            if project is not None:
                query = query.where(AgentActivityRow.project == project)
            return [{
                "id": row.id, "at": iso(row.at), "tokenId": row.token_id, "agent": row.agent,
                "provider": row.provider, "project": row.project, "action": row.action,
                "targetKind": row.target_kind, "targetId": row.target_id, "summary": row.summary,
            } for row in session.scalars(query)]

    def run_started(self, run: dict) -> None:
        """A run whose logger says an agent started it (system.agent)."""
        agent_info = (run.get("system") or {}).get("agent")
        if not isinstance(agent_info, dict):
            return
        agent = Agent(access="job", name=str(agent_info.get("name") or "")[:100],
                      provider=normalize_provider(str(agent_info.get("provider") or "")),
                      project=str(agent_info.get("project") or "")[:200])
        what = "simulation" if run.get("simulation") else "run"
        where = f" in {run['project']}" if run.get("project") else ""
        self.record(agent, "run-started", "run", run["id"],
                    f"Started {what} {run['name']}{where}")

    # Agent notes ------------------------------------------------------------

    def add_note(self, run_id: str, body: AgentNoteIn, agent: Agent) -> dict:
        from .store import RunNotFound

        with self._sessions.begin() as session:
            run = session.get(RunRow, run_id)
            if run is None:
                raise RunNotFound(run_id)
            seq = (session.scalar(select(func.max(RunAgentNoteRow.seq)).where(
                RunAgentNoteRow.run_id == run_id)) or 0) + 1
            row = RunAgentNoteRow(run_id=run_id, seq=seq, at=self._clock(), agent=agent.name,
                                  provider=agent.provider, project=agent.project, text=body.text)
            session.add(row)
            if seq > AGENT_NOTES_KEPT:
                session.execute(delete(RunAgentNoteRow).where(
                    RunAgentNoteRow.run_id == run_id,
                    RunAgentNoteRow.seq <= seq - AGENT_NOTES_KEPT))
            session.flush()
            note = _note_json(row)
            name = run.name
        self.record(agent, "run-note", "run", run_id, f"Wrote on {name}: {_line(body.text)}")
        return note

    @staticmethod
    def notes_json(session: Session, run_id: str) -> list[dict]:
        """A run's agent notes, oldest first."""
        return [_note_json(row) for row in session.scalars(
            select(RunAgentNoteRow).where(RunAgentNoteRow.run_id == run_id)
            .order_by(RunAgentNoteRow.seq))]

    # The board --------------------------------------------------------------

    def card_json(self, session: Session, row: BoardCardRow,
                  assignees: Mapping[str, dict] | None = None) -> dict:
        from .store import Store

        card = Store._card_json(row)
        assignee = (row.info or {}).get("assignee")
        if assignee:
            known = (assignees if assignees is not None else self._assignees(session)).get(assignee)
            card["assignee"] = known or {"id": assignee, "name": "", "provider": "",
                                         "project": "", "removed": True}
        else:
            card["assignee"] = None
        return card

    def list_board(self, assigned_to: str | None = None) -> list[dict]:
        with self._sessions() as session:
            assignees = self._assignees(session)
            rows = session.scalars(select(BoardCardRow).order_by(
                BoardCardRow.project, BoardCardRow.column, BoardCardRow.position,
                BoardCardRow.created_at))
            return [self.card_json(session, row, assignees) for row in rows
                    if assigned_to is None or (row.info or {}).get("assignee") == assigned_to]

    def get_card(self, card_id: str) -> dict | None:
        with self._sessions() as session:
            row = session.get(BoardCardRow, card_id)
            return None if row is None else self.card_json(session, row)

    def patch_card(self, card_id: str, patch: BoardCardPatch, agent: Agent) -> dict:
        """An agent's change to a card (see BoardCardPatch)."""
        from .store import CardNotFound

        now = self._clock()
        with self._sessions.begin() as session:
            row = session.get(BoardCardRow, card_id)
            if row is None:
                raise CardNotFound(card_id)
            info = dict(row.info or {})
            done = []
            if patch.title is not None:
                row.title = patch.title
            if patch.column is not None and patch.column != row.column:
                done.append(f"moved to {_COLUMN_LABEL[patch.column]}")
                # Last in its new column.
                row.position = (session.scalar(select(func.max(BoardCardRow.position)).where(
                    BoardCardRow.project == row.project, BoardCardRow.column == patch.column))
                    or 0) + 1
                row.column = patch.column
            checklist = [dict(item) for item in info.get("checklist") or []]
            for text in patch.addChecklist:
                if not any(item.get("text") == text for item in checklist):
                    checklist.append({"text": text, "done": False})
            ticked = 0
            for item in checklist:
                if item.get("text") in patch.check and item.get("done") != patch.check[item["text"]]:
                    item["done"] = patch.check[item["text"]]
                    ticked += 1
            if ticked:
                done.append(f"ticked {ticked} item{'s' if ticked > 1 else ''}")
            info["checklist"] = checklist[:100]
            if patch.addLinks:
                links = list(info.get("links") or [])
                keys = {(l.get("kind"), l.get("id"), l.get("server", "")) for l in links}
                for link in patch.addLinks:
                    key = (link.kind, link.id, link.server)
                    if key not in keys:
                        links.append(link.model_dump())
                        keys.add(key)
                info["links"] = links[:50]
                done.append(f"linked {len(patch.addLinks)}")
            if patch.note:
                who = _who(agent)
                stamp = now.strftime("%Y-%m-%d %H:%M UTC")
                entry = f"[{who}, {stamp}] {patch.note}"
                notes = info.get("notes") or ""
                info["notes"] = (f"{notes}\n\n{entry}" if notes else entry)[-10_000:]
                done.append("added a note")
            row.info, row.updated_at = info, now
            session.flush()
            card = self.card_json(session, row)
        if done:
            summary = f"{row.title}: " + ", ".join(done)
            if patch.note:
                summary += f" ({_line(patch.note)})"
            self.record(agent, "card-updated", "card", card_id, summary)
        return card

    # Suggested runs -------------------------------------------------------------

    def suggest(self, body: SuggestionIn, agent: Agent) -> dict:
        from .store import RunNotFound

        with self._sessions.begin() as session:
            project = body.project
            if body.parent is not None:
                parent = session.get(RunRow, body.parent)
                if parent is None:
                    raise RunNotFound(body.parent)
                project = project or parent.project
            row = RunSuggestionRow(
                id=secrets.token_hex(6), project=project, parent_run_id=body.parent,
                changes=dict(body.changes), reason=body.reason, token_id=agent.token_id,
                agent=agent.name, provider=agent.provider, agent_project=agent.project,
                status="open", created_at=self._clock())
            session.add(row)
            session.flush()
            suggestion = _suggestion_json(row)
        changes = ", ".join(f"{k} {v}" if v else f"no {k}" for k, v in body.changes.items())
        self.record(agent, "suggested", "suggestion", suggestion["id"],
                    f"Suggested {changes}" + (f" in {project}" if project else ""))
        return suggestion

    def suggestions(self, project: str | None = None, status: str | None = "open") -> list[dict]:
        with self._sessions() as session:
            query = select(RunSuggestionRow).order_by(RunSuggestionRow.created_at)
            if project is not None:
                query = query.where(RunSuggestionRow.project == project)
            if status is not None:
                query = query.where(RunSuggestionRow.status == status)
            return [_suggestion_json(row) for row in session.scalars(query)]

    def answer_suggestion(self, suggestion_id: str, status: str,
                          assignee: str | None) -> tuple[dict, dict | None]:
        """Dismisses a suggestion, or sends it to an agent: a card in To do
        on its project's lane, assigned to [assignee] (default: the agent
        that suggested it), with the changes as its checklist. Returns the
        suggestion and the card (None when dismissed)."""
        from .store import SuggestionNotFound

        now = self._clock()
        with self._sessions.begin() as session:
            row = session.get(RunSuggestionRow, suggestion_id)
            if row is None:
                raise SuggestionNotFound(suggestion_id)
            card = None
            if status == "accepted" and row.card_id is None:
                parent = session.get(RunRow, row.parent_run_id) if row.parent_run_id else None
                changes = [f"{k} {v}" if v else f"no {k}" for k, v in row.changes.items()]
                title = "Try " + ", ".join(changes)
                if parent is not None:
                    title += f" (from {parent.name})"
                notes = row.reason
                if parent is not None:
                    notes = (notes + "\n\n" if notes else "") + (
                        f"Start from run {parent.name} ({parent.id}) and change: "
                        + "; ".join(changes) + ".")
                position = (session.scalar(select(func.max(BoardCardRow.position)).where(
                    BoardCardRow.project == row.project, BoardCardRow.column == "todo")) or 0) + 1
                card_row = BoardCardRow(
                    id="s-" + row.id, project=row.project, column="todo", position=position,
                    title=title[:200], created_at=now, updated_at=now,
                    info={"notes": notes[:10_000], "checklist": [],
                          "links": ([{"kind": "run", "id": parent.id, "server": ""}]
                                    if parent is not None else []),
                          "tag": None, "due": None,
                          "assignee": assignee or row.token_id, "suggestion": row.id})
                session.merge(card_row)
                session.flush()
                row.card_id = card_row.id
                card = self.card_json(session, session.get(BoardCardRow, card_row.id))
            row.status = status
            session.flush()
            return _suggestion_json(row), card

    # Reading runs, for agents -------------------------------------------------

    def similar(self, config: Mapping[str, str], project: str | None, limit: int,
                exclude: str | None = None) -> list[dict]:
        """The runs whose settings are closest to [config] (fewest settings
        that differ; ties: newest first), with what differs and how each
        ended, so an agent can see whether something was tried already."""
        from .store import Store

        with self._sessions() as session:
            query = select(RunRow).where(RunRow.status != "queued")
            if project is not None:
                query = query.where(RunRow.project == project)
            scored = []
            for row in session.scalars(query):
                if row.id == exclude:
                    continue
                settings = row.hyperparameters or {}
                distance = settings_distance(config, settings)
                scored.append((distance, -row.started_at.timestamp(), row))
            scored.sort(key=lambda item: (item[0], item[1]))
            found = []
            for distance, _, row in scored[:limit]:
                metric, best = Store._headline(session, row.id)
                found.append({
                    "id": row.id, "name": row.name, "project": row.project,
                    "status": row.status, "statusMessage": row.status_message,
                    "startedAt": iso(row.started_at), "differences": distance,
                    "changes": settings_changes(row.hyperparameters or {}, config),
                    "metric": metric, "best": encode_float(best) if best is not None else None,
                })
            return found

    def checks(self, run_id: str) -> list[dict]:
        """What the run's monitoring is missing or got wrong, worst first,
        each with what to do about it (`soliton doctor` and the app's
        Monitoring card show these)."""
        from .store import RunNotFound

        now = self._clock()
        with self._sessions() as session:
            row = session.get(RunRow, run_id)
            if row is None:
                raise RunNotFound(run_id)
            system = (session.get(RunSystemRow, run_id) or RunSystemRow(info={})).info or {}
            simulation = session.get(RunSimulationRow, run_id)
            stop = session.get(RunStopRow, run_id)
            counts = dict(session.execute(
                select(MetricPointRow.name, func.count()).where(MetricPointRow.run_id == run_id)
                .group_by(MetricPointRow.name)).all())
        return run_checks(row, system, simulation.info if simulation else None, stop, counts, now)

    def bundle(self, run_id: str, store) -> dict:
        """Everything about how a run is doing or how it ended, in one
        answer: its description (settings, status, health warnings, jobs,
        system and Reproduce), the end of its output, each metric's summary
        with its last values, its monitoring checks and agent notes."""
        run = store.get_run(run_id)
        output = store.output(run_id)
        summary = store.metric_summary(run_id)
        recent = {}
        with self._sessions() as session:
            for name in list(summary)[:40]:
                points = session.execute(
                    select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                    .where(MetricPointRow.run_id == run_id, MetricPointRow.name == name)
                    .order_by(MetricPointRow.step.desc()).limit(10)).all()
                recent[name] = [[step, encode_float(from_columns(value, code))]
                                for step, value, code in reversed(points)]
        system = run.get("system") or {}
        return {
            "run": {key: value for key, value in run.items()
                    if key not in ("architecture", "lossPreview", "system")},
            "parameters": _parameters(run.get("architecture")),
            "system": {key: value for key, value in system.items() if key != "repro"},
            "repro": system.get("repro"),
            "output": {"lines": output["lines"][-80:], "total": output["total"]},
            "metrics": {name: {**summary[name], "last": recent.get(name, [])}
                        for name in summary},
            "checks": self.checks(run_id),
        }


# Comparing settings ------------------------------------------------------------


def settings_distance(a: Mapping[str, str], b: Mapping[str, str]) -> int:
    """How many settings differ (or are in only one), as the app's family
    tree counts them."""
    return sum(1 for key in {*a, *b} if a.get(key) != b.get(key))


def settings_changes(before: Mapping[str, str], after: Mapping[str, str]) -> list[str]:
    """"width 32 → 64", "dropout 0.1" (added), "no dropout" (removed)."""
    changes = []
    for key, value in after.items():
        if key not in before:
            changes.append(f"{key} {value}")
        elif before[key] != value:
            changes.append(f"{key} {before[key]} → {value}")
    changes.extend(f"no {key}" for key in before if key not in after)
    return changes


# Monitoring checks ---------------------------------------------------------------

_LOST = re.compile(r"lost contact", re.IGNORECASE)
STOP_IGNORED = timedelta(minutes=3)
LONG_RUN = timedelta(minutes=20)


def run_checks(row: RunRow, system: dict, simulation: dict | None, stop: RunStopRow | None,
               counts: Mapping[str, int], now: datetime) -> list[dict]:
    """See AgentStore.checks: [counts] is the number of points per metric."""
    checks: list[dict] = []

    def add(check_id: str, level: str, title: str, detail: str, fix: str) -> None:
        checks.append({"id": check_id, "level": level, "title": title, "detail": detail,
                       "fix": fix})

    if row.status == "queued":
        return checks
    started, ended = _aware(row.started_at), _aware(row.ended_at or now)
    ran = ended - started
    slurm = system.get("slurm") if isinstance(system.get("slurm"), dict) else {}
    training = simulation is None
    names = set(counts)
    if stop is not None and row.status == "live" and _aware(now) - _aware(stop.requested_at) > STOP_IGNORED:
        add("stop-ignored", "warning", "Stop was asked for, and it keeps running",
            "The app's Stop button reaches the script through run.should_stop(), which "
            "this script doesn't seem to check.",
            "In the training loop: if run.should_stop(): save a checkpoint, then break.")
    if (row.status == "crashed" and slurm and row.status_message
            and _LOST.search(row.status_message)):
        add("sigterm", "warning", "The job ended without a word",
            "The server marked it crashed after it went silent: Python probably never got "
            "Slurm's SIGTERM (a time limit or scancel), so the logger couldn't say why it "
            "stopped.",
            "In the job script, start Python with `exec python ...` and add "
            "`#SBATCH --signal=B:TERM@60`.")
    if training and row.total_steps == 0 and row.total_epochs == 0:
        add("total-steps", "warning", "No total number of steps",
            "Without it the app can't show progress, the time left or whether it will "
            "finish before its time limit.",
            "Pass total_steps= (or total_epochs=) to soliton.init().")
    if not training and not (simulation or {}).get("tEnd") and row.total_steps == 0:
        add("t-end", "warning", "No end time",
            "Without t_end (or max_iterations for a steady solve) the app can't show "
            "progress or the time left.",
            "Pass t_end= (or max_iterations=) to soliton.simulate().")
    if training and names and "train/loss" not in names:
        add("train-loss", "info", "No train/loss",
            "The runs list's sparkline, the family tree and training-health warnings read "
            "train/loss.",
            'Log the training loss as "train/loss" in run.log().')
    if (training and "train/loss" in names and not any(n.startswith("val/") for n in names)
            and (ran > LONG_RUN or row.status != "live")):
        add("validation", "info", "No validation metric",
            "Runs are compared, ordered and judged in the family tree by val/rel_l2 or "
            "val/loss when they log one.",
            'Evaluate every few hundred steps and log "val/loss" (or "val/rel_l2").')
    points = counts.get("train/loss", 0)
    if points > 20_000 and row.current_step and points >= 0.9 * row.current_step:
        add("log-often", "info", "Logged at every step",
            f"{points:,} points of train/loss: logging a GPU tensor waits for the GPU, and "
            "the app shows 1,000 points per chart anyway.",
            "Log every 10–50 steps in fast loops.")
    if training and not _has_parameters(row.architecture):
        add("model", "info", "The model isn't described",
            "The Overview's network diagram, the parameter count and the farm's animal size "
            "need it.",
            "Call run.watch(model) or run.describe_model(model) (PyTorch), or pass "
            "parameters= to soliton.init().")
    repro = system.get("repro")
    if system and repro is None:
        add("repro", "info", "Nothing recorded to rerun it",
            "Reproduce (commit, command, job script, packages) is empty: an older logger, "
            "or SOLITON_CAPTURE_CODE=0.",
            "Update the logger, and leave SOLITON_CAPTURE_CODE unset.")
    elif isinstance(repro, dict) and (repro.get("dirty") or repro.get("dirtyCount")):
        count = repro.get("dirtyCount") or len(repro.get("dirty") or [])
        add("dirty", "info", "Uncommitted changes",
            f"It ran with {count} changed file{'s' if count != 1 else ''} not in its commit, "
            "so the commit alone won't rerun it.",
            "Commit before long jobs.")
    if training and row.status != "queued" and not _hyperparameter(row, "Training samples"):
        add("samples", "info", "No number of training samples",
            "Listed first among the settings, and used to compare runs on different data.",
            "Pass train_samples= (and val_samples=) to soliton.init().")
    order = {"warning": 0, "info": 1}
    return sorted(checks, key=lambda c: order[c["level"]])


def _has_parameters(architecture: object) -> bool:
    if not isinstance(architecture, dict):
        return False
    if architecture.get("children") or architecture.get("ownParameters"):
        return True
    return False


def _hyperparameter(row: RunRow, key: str) -> bool:
    return bool((row.hyperparameters or {}).get(key))


def _parameters(architecture: object) -> int | None:
    if not isinstance(architecture, dict):
        return None
    total = 0

    def walk(node: dict) -> None:
        nonlocal total
        own = node.get("ownParameters")
        if isinstance(own, (int, float)) and math.isfinite(own):
            total += int(own)
        for child in node.get("children") or []:
            if isinstance(child, dict):
                walk(child)

    walk(architecture)
    return total or None


# JSON -----------------------------------------------------------------------------


_COLUMN_LABEL = {"ideas": "Ideas", "todo": "To do", "running": "Running", "done": "Done"}


def _who(agent: Agent) -> str:
    provider = PROVIDER_NAMES.get(agent.provider, agent.provider.title())
    name = agent.name or provider or "Agent"
    return f"{name} · {agent.project}" if agent.project else name


PROVIDER_NAMES = {"anthropic": "Claude", "openai": "OpenAI", "google": "Gemini",
                  "cursor": "Cursor", "github": "Copilot", "mistral": "Mistral"}


def _line(text: str, limit: int = 120) -> str:
    first = " ".join(text.split())
    return first if len(first) <= limit else first[: limit - 1] + "…"


def _aware(moment: datetime) -> datetime:
    from .store import _aware as aware

    return aware(moment)


def _token_json(row: AgentTokenRow) -> dict:
    return {**_agent_ref(row), "access": row.access, "createdAt": iso(row.created_at),
            "lastUsedAt": iso(row.last_used_at)}


def _agent_ref(row: AgentTokenRow) -> dict:
    return {"id": row.id, "name": row.name, "provider": row.provider, "project": row.project}


def _note_json(row: RunAgentNoteRow) -> dict:
    return {"seq": row.seq, "at": iso(row.at), "agent": row.agent, "provider": row.provider,
            "project": row.project, "text": row.text}


def _suggestion_json(row: RunSuggestionRow) -> dict:
    return {
        "id": row.id, "project": row.project, "parent": row.parent_run_id,
        "changes": row.changes, "reason": row.reason, "status": row.status,
        "cardId": row.card_id, "createdAt": iso(row.created_at),
        "agent": {"tokenId": row.token_id, "name": row.agent, "provider": row.provider,
                  "project": row.agent_project},
    }
