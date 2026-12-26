"""The board: the app's to-do cards. The app pools every server's cards into
one board; each card lives on one server."""

from __future__ import annotations

from typing import Annotated, Optional

from fastapi import APIRouter, Depends, HTTPException, Query
from fastapi.responses import Response

from ..agents import Agent
from ..schemas import BoardCardIn, BoardCardPatch
from .api import Api, RunId


def routes(api: Api) -> APIRouter:
    router = APIRouter()
    store, agents, access = api.store, api.agents, api.access
    auth = [Depends(access.require_token)]

    @router.get("/api/board")
    def list_board(assignedTo: Annotated[Optional[str], Query(max_length=32)] = None,
                   who: Agent = Depends(access.require_reader)):
        """Every card on this server, by project, column and position.
        assignedTo: a token id, or "me" (an agent token's own cards)."""
        if assignedTo == "me":
            assignedTo = who.token_id or "-"
        return agents.list_board(assignedTo)

    @router.put("/api/board/{card_id}")
    def put_board_card(card_id: RunId, body: BoardCardIn, who: Agent = Depends(access.require_agent)):
        """Adds a card or replaces it whole (the app makes its id). An agent
        token can only add cards: it changes them with PATCH."""
        existed = agents.get_card(card_id) is not None
        if who.access != "main" and existed:
            raise HTTPException(status_code=409, detail=(
                "This card exists: agents change cards with PATCH /api/board/{id}, "
                "which keeps what the person wrote."))
        store.put_board_card(card_id, body)
        card = agents.get_card(card_id)
        api.card_changed(card_id, "updated")
        if who.is_agent:
            agents.record(who, "card-updated" if existed else "card-created", "card", card_id,
                          f"{'Saved' if existed else 'Added'} card {body.title}")
            api.agents_changed("activity")
        return card

    @router.patch("/api/board/{card_id}")
    def patch_board_card(card_id: RunId, body: BoardCardPatch,
                         who: Agent = Depends(access.require_agent)):
        """An agent's change to a card: move it, add a note, tick or add
        checklist items, link runs. What it doesn't name stays."""
        card = agents.patch_card(card_id, body, who)
        api.card_changed(card_id, "updated")
        api.agents_changed("activity")
        return card

    @router.delete("/api/board/{card_id}", dependencies=auth)
    def delete_board_card(card_id: RunId):
        store.delete_board_card(card_id)
        api.card_changed(card_id, "deleted")
        return Response(status_code=204)

    return router
