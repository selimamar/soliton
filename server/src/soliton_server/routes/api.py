"""What every group of endpoints shares."""

from __future__ import annotations

import logging
import pathlib
from collections.abc import Callable, Iterable
from dataclasses import dataclass
from typing import Annotated, Optional

from fastapi import Path, Query
from fastapi.responses import JSONResponse
from sqlalchemy import Engine

from ..agents import AgentStore
from ..auth import Access
from ..live import Broadcaster
from ..schemas import RUN_ID_PATTERN
from ..store import Change, Store

log = logging.getLogger(__name__)

RunId = Annotated[str, Path(pattern=RUN_ID_PATTERN)]
MaxPoints = Annotated[int, Query(ge=4, le=20_000)]


def plain(content: object) -> JSONResponse:
    """[content] as JSON, for the answers that can be large. The Store's are
    dicts, lists, strings and numbers already; FastAPI would walk through all
    of them first to convert anything else, which takes longer than the rest."""
    return JSONResponse(content)


@dataclass(frozen=True)
class Api:
    """The server's parts, as the endpoints use them, and what they tell the
    app of what changed."""

    store: Store
    agents: AgentStore
    access: Access
    broadcaster: Broadcaster
    engine: Engine
    backup_folder: pathlib.Path
    notifier: Optional[Callable[[Change], None]]

    def publish(self, changes: Iterable[Change]) -> None:
        for change in changes:
            self.broadcast(change.to_json())
            if self.notifier is not None:
                try:
                    self.notifier(change)
                except Exception:
                    log.exception("Notification failed")

    def broadcast(self, message: dict) -> None:
        """To every app following this server live."""
        self.broadcaster.publish(message)

    def agents_changed(self, event: str) -> None:
        """The app's agent views (activity, tokens, suggestions) reload."""
        self.broadcast({"type": "agent", "event": event})

    def card_changed(self, card_id: str, event: str) -> None:
        self.broadcast({"type": "board", "event": event, "cardId": card_id})
