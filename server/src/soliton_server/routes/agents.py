"""What coding agents do and read (see ../agents.py)."""

from __future__ import annotations

from typing import Annotated, Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Path, Query
from fastapi.responses import Response

from .. import __version__
from ..agents import Agent
from ..auth import Authorization
from ..schemas import AgentNoteIn, AgentTokenIn, SimilarIn, SuggestionIn, SuggestionUpdate
from ..store import Change
from .api import Api, RunId

AgentId = Annotated[str, Path(pattern=r"^[A-Za-z0-9_-]{1,32}$")]


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    store, agents, access = api.store, api.agents, api.access
    auth = [Depends(access.require_token)]
    readers = [Depends(access.require_reader)]

    @router.get("/api/agent-tokens", dependencies=auth)
    def list_agent_tokens():
        return agents.list_tokens()

    @router.post("/api/agent-tokens", dependencies=auth)
    def create_agent_token(body: AgentTokenIn, authorization: Authorization = None):
        """A new agent token, shown this once."""
        with access.changing_tokens(authorization):
            token = agents.create_token(body)
        api.agents_changed("tokens")
        return token

    @router.delete("/api/agent-tokens/{token_id}", dependencies=auth)
    def delete_agent_token(token_id: AgentId):
        if not agents.delete_token(token_id):
            raise HTTPException(status_code=404, detail=f"No agent token '{token_id}'")
        api.agents_changed("tokens")
        return Response(status_code=204)

    @router.get("/api/agents/me")
    def whoami(who: Agent = Depends(access.require_reader)):
        """Who this token is and what it may do (`soliton mcp` asks first)."""
        return {**who.to_json(), "version": __version__}

    @router.get("/api/agent-activity", dependencies=readers)
    def agent_activity(limit: Annotated[int, Query(ge=1, le=1000)] = 100,
                       tokenId: Annotated[Optional[str], Query(max_length=32)] = None,
                       project: Annotated[Optional[str], Query(max_length=200)] = None):
        """What agents did, newest first."""
        return agents.activity(limit, tokenId, project)

    @router.post("/api/runs/{run_id}/agent-notes")
    def add_agent_note(run_id: RunId, body: AgentNoteIn, who: Agent = Depends(access.require_agent)):
        """A note from an agent on a run (the person's own note stays)."""
        note = agents.add_note(run_id, body, who)
        run = store.get_run(run_id)
        api.broadcast(Change(run_id=run_id, name=run["name"], event="updated",
                                   status=run["status"], notify=False).to_json())
        api.agents_changed("activity")
        return note

    @router.get("/api/runs/{run_id}/bundle", dependencies=readers)
    def run_bundle(run_id: RunId):
        """Everything about how a run is doing or how it ended, in one answer
        (for agents debugging it)."""
        return agents.bundle(run_id, store)

    @router.get("/api/runs/{run_id}/checks", dependencies=readers)
    def run_checks(run_id: RunId):
        """What the run's monitoring is missing, with what to do."""
        return agents.checks(run_id)

    @router.get("/api/runs/{run_id}/similar", dependencies=readers)
    def similar_to_run(run_id: RunId, limit: Annotated[int, Query(ge=1, le=50)] = 5,
                       sameProject: bool = True):
        """The runs with the closest settings to this one's."""
        run = store.get_run(run_id)
        return agents.similar(run["hyperparameters"], run["project"] if sameProject else None,
                              limit, exclude=run_id)

    @router.post("/api/similar", dependencies=readers)
    def similar_runs(body: SimilarIn):
        """The runs with the closest settings to [config]: before launching,
        whether it (or nearly) was tried already."""
        return agents.similar(body.config, body.project, body.limit)

    @router.get("/api/suggestions", dependencies=readers)
    def list_suggestions(project: Annotated[Optional[str], Query(max_length=200)] = None,
                         status: Literal["open", "accepted", "dismissed", "all"] = "open"):
        return agents.suggestions(project, None if status == "all" else status)

    @router.post("/api/suggestions")
    def suggest_run(body: SuggestionIn, who: Agent = Depends(access.require_agent)):
        """An agent suggests a run to try next (shown in the app's family
        tree until the person answers)."""
        suggestion = agents.suggest(body, who)
        api.agents_changed("suggestions")
        api.agents_changed("activity")
        return suggestion

    @router.patch("/api/suggestions/{suggestion_id}", dependencies=auth)
    def answer_suggestion(suggestion_id: AgentId, body: SuggestionUpdate):
        """The person sends a suggestion to an agent (a card in To do,
        assigned to it) or dismisses it."""
        suggestion, card = agents.answer_suggestion(suggestion_id, body.status, body.assignee)
        api.agents_changed("suggestions")
        if card is not None:
            api.card_changed(card["id"], "updated")
        return {"suggestion": suggestion, "card": card}

    return router
