"""The cards of the to-do board."""

from __future__ import annotations

from sqlalchemy import select

from ..db import BoardCardRow
from ..schemas import BoardCardIn
from .base import iso, StoreBase

class BoardPart(StoreBase):
    def list_board(self) -> list[dict]:
        """Every card on this server's part of the board."""
        with self._sessions() as session:
            rows = session.scalars(select(BoardCardRow).order_by(
                BoardCardRow.project, BoardCardRow.column, BoardCardRow.position,
                BoardCardRow.created_at))
            return [self._card_json(row) for row in rows]

    def put_board_card(self, card_id: str, body: BoardCardIn) -> dict:
        """Adds a card, or replaces it (the app sends it whole)."""
        now = self._clock()
        info = body.model_dump(include={"notes", "checklist", "links", "tag", "due", "assignee"})
        with self._sessions.begin() as session:
            row = session.get(BoardCardRow, card_id)
            if row is None:
                row = BoardCardRow(id=card_id, created_at=now)
                session.add(row)
            row.title, row.project, row.column = body.title, body.project, body.column
            row.position, row.info, row.updated_at = body.position, info, now
            session.flush()
            return self._card_json(row)

    def delete_board_card(self, card_id: str) -> None:
        """Removes a card. Already gone counts as done."""
        with self._sessions.begin() as session:
            row = session.get(BoardCardRow, card_id)
            if row is not None:
                session.delete(row)

    @staticmethod
    def _card_json(row: BoardCardRow) -> dict:
        info = row.info or {}
        return {
            "id": row.id, "title": row.title, "project": row.project, "column": row.column,
            "position": row.position, "notes": info.get("notes", ""),
            "checklist": info.get("checklist", []), "links": info.get("links", []),
            "tag": info.get("tag"), "due": info.get("due"),
            "createdAt": iso(row.created_at), "updatedAt": iso(row.updated_at),
        }
