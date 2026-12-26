"""Datasets: their descriptions, and which runs made and used them."""

from __future__ import annotations

from collections import defaultdict
from collections.abc import Sequence

from sqlalchemy import select
from sqlalchemy.orm import defer, Session

from ..db import DatasetRow, DatasetUseRow, RunRow, RunSimulationRow
from ..schemas import DatasetIn
from .base import _encode_floats, DatasetNotFound, iso, StoreBase

# What a dataset says of the runs that made or used it.
_RUN_SUMMARY = (
    RunRow.id, RunRow.name, RunRow.project, RunRow.status,
    select(RunSimulationRow.run_id).where(RunSimulationRow.run_id == RunRow.id).exists(),
)


def _run_summary(row: Sequence) -> dict:
    run_id, name, project, status, simulation = row
    return {"id": run_id, "name": name, "project": project, "status": status,
            "simulation": bool(simulation)}


class DatasetsPart(StoreBase):
    def put_dataset(self, dataset_id: str, body: DatasetIn) -> dict:
        """Registers a dataset, or updates its description."""
        now = self._clock()
        # NaN and infinity (a variable's range) as strings, as JSON allows.
        info = _encode_floats(body.model_dump(exclude={"previews"}, exclude_none=True))
        previews = [_encode_floats(p.model_dump()) for p in body.previews]
        with self._sessions.begin() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                row = DatasetRow(id=dataset_id, created_at=now)
                session.add(row)
            row.name, row.info, row.previews, row.updated_at = body.name, info, previews, now
            session.flush()
            return self._datasets_json(session, [row], full=True)[0]

    def list_datasets(self) -> list[dict]:
        with self._sessions() as session:
            rows = session.scalars(
                select(DatasetRow).options(defer(DatasetRow.previews))  # Large, and not listed.
                .order_by(DatasetRow.updated_at.desc())
            ).all()
            return self._datasets_json(session, rows, full=False)

    def get_dataset(self, dataset_id: str) -> dict:
        with self._sessions() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                raise DatasetNotFound(dataset_id)
            return self._datasets_json(session, [row], full=True)[0]

    def delete_dataset(self, dataset_id: str) -> None:
        """Forgets a dataset (the files aren't touched); runs keep naming it."""
        with self._sessions.begin() as session:
            row = session.get(DatasetRow, dataset_id)
            if row is None:
                raise DatasetNotFound(dataset_id)
            session.delete(row)

    def _datasets_json(self, session: Session, rows: Sequence, *, full: bool) -> list[dict]:
        """[rows] as the app reads them: the description, who made each, who
        used it; [full] adds the previews. The same few queries however many
        datasets and runs there are."""
        ids = {row.id for row in rows}
        uses = select(DatasetUseRow.dataset_id, *_RUN_SUMMARY).join(
            RunRow, RunRow.id == DatasetUseRow.run_id)
        if len(rows) == 1:
            uses = uses.where(DatasetUseRow.dataset_id == rows[0].id)
        used_by: dict[str, list[dict]] = defaultdict(list)
        for dataset_id, *run in session.execute(uses):
            if dataset_id in ids:  # A run may name one that was never registered.
                used_by[dataset_id].append(_run_summary(run))
        makers = {}
        for chunk in self._in_chunks(sorted({m for r in rows if (m := r.info.get("madeBy"))})):
            for run in session.execute(select(*_RUN_SUMMARY).where(RunRow.id.in_(chunk))):
                makers[run.id] = _run_summary(run)
        result = []
        for row in rows:
            made_by = row.info.get("madeBy")
            result.append({
                **row.info,
                "id": row.id,
                "createdAt": iso(row.created_at),
                "updatedAt": iso(row.updated_at),
                "madeBy": None if made_by is None else (
                    makers.get(made_by) or {"id": made_by, "name": made_by}
                ),
                "usedBy": sorted(used_by[row.id], key=lambda r: (r["name"], r["id"])),
                **({"previews": row.previews} if full else {}),
            })
        return result
