"""Space: how much each run takes, deleting, thinning and compacting."""

from __future__ import annotations

import logging
import os
from collections import defaultdict
from collections.abc import Sequence
from datetime import timedelta

from sqlalchemy import cast, delete, func, select, Text, text
from sqlalchemy.exc import DBAPIError
from sqlalchemy.orm import Session

from ..db import (
    Base,
    CurveDigestRow,
    DatasetUseRow,
    FieldRow,
    ImageRow,
    LayerPointRow,
    LayerRow,
    MetricPointRow,
    RunAgentNoteRow,
    RunHealthRow,
    RunItemRow,
    RunJobRow,
    RunKeyRow,
    RunNotesRow,
    RunOutputRow,
    RunResumeRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
    RunSystemRow,
    RunThinRow,
)
from ..floats import decode_float, downsample, from_columns
from .base import _change, _upsert, Change, iso, RunNotEnded, RunNotFound, StoreBase

# How long a compact waits to lock each PostgreSQL table before skipping it.
COMPACT_LOCK_WAIT = "15s"
# Thinning (Store.thin_run): points kept per curve, as many as the app's
# charts show, so a thinned run looks the same in the app.
THIN_POINTS = 1000
# Rough bytes per stored row, index included, for the storage report's
# estimates. SQLite keeps a point inside its index (db.BY_KEY).
METRIC_POINT_BYTES = {"sqlite": 50, "postgresql": 100}
ROW_BYTES = 60
log = logging.getLogger(__name__)
# About how much space PostgreSQL holds on to inside Soliton's tables
# (deleted and thinned rows leave room it reuses but doesn't give back,
# which hosts like Heroku still count): each table, index and TOAST table's
# size against what its rows need, from the planner's statistics (row
# counts, column widths) so nothing is scanned. Leans low: an index or a
# table that was just rewritten counts as full.
_POSTGRES_FREE = """
WITH tbl AS (
  SELECT c.oid, c.relname, c.reltuples, c.reltoastrelid, pg_relation_size(c.oid) AS bytes
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind = 'r' AND n.nspname = current_schema() AND c.reltuples >= 0
    AND c.relname = ANY (:tables)
),
heap AS (
  SELECT t.bytes, t.reltuples * (ceil((24 + sum(coalesce(s.avg_width, 8))) / 8.0) * 8 + 4)
                  / 0.9 AS needed
  FROM tbl t
  JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum > 0 AND NOT a.attisdropped
  LEFT JOIN pg_stats s ON s.schemaname = current_schema() AND s.tablename = t.relname
                      AND s.attname = a.attname
  GROUP BY t.oid, t.bytes, t.reltuples
),
idx AS (
  SELECT pg_relation_size(ic.oid) AS bytes,
         ic.reltuples * (ceil((8 + sum(coalesce(s.avg_width, 8))) / 8.0) * 8 + 4) / 0.7 AS needed
  FROM tbl t
  JOIN pg_index i ON i.indrelid = t.oid AND NOT (0 = ANY (i.indkey))
  JOIN pg_class ic ON ic.oid = i.indexrelid AND ic.reltuples >= 0
  JOIN pg_attribute a ON a.attrelid = t.oid AND a.attnum = ANY (i.indkey)
  LEFT JOIN pg_stats s ON s.schemaname = current_schema() AND s.tablename = t.relname
                      AND s.attname = a.attname
  GROUP BY ic.oid, ic.reltuples
),
toast AS (
  -- Large values (field snapshots, pictures) go in chunks, four to a page.
  SELECT pg_relation_size(tc.oid) AS bytes, tc.reltuples / 4 * 8192 / 0.95 AS needed
  FROM tbl t JOIN pg_class tc ON tc.oid = t.reltoastrelid AND tc.reltuples >= 0
)
SELECT coalesce(sum(greatest(bytes - needed, 0)), 0)::bigint
FROM (SELECT bytes, needed FROM heap UNION ALL SELECT bytes, needed FROM idx
      UNION ALL SELECT bytes, needed FROM toast) parts
"""


class StoragePart(StoreBase):
    # Everything kept per run, deleted with it.
    _RUN_TABLES = (CurveDigestRow, MetricPointRow, LayerPointRow, LayerRow, FieldRow, RunItemRow,
                   RunNotesRow, RunSystemRow, RunSimulationRow, DatasetUseRow,
                   RunOutputRow, RunResumeRow, RunStopRow, RunJobRow, RunKeyRow,
                   RunHealthRow, RunThinRow, ImageRow, RunAgentNoteRow)

    def delete_run(self, run_id: str) -> Change:
        with self._writing_points([run_id]), self._sessions.begin() as session:
            row = self._find(session, run_id)
            change = _change(row, "deleted")
            for table in self._RUN_TABLES:
                session.execute(delete(table).where(table.run_id == run_id))
            session.delete(row)
            return change

    def delete_runs(self, run_ids: Sequence[str]) -> tuple[int, int, int, list[Change]]:
        """Deletes the runs that ended among [run_ids], all in one
        transaction. Live and queued runs are kept (one may have been
        continued since the app asked), and unknown ids passed over.
        Returns how many went, about how many bytes that freed, how many
        were skipped, and the changes."""
        wanted = list(dict.fromkeys(run_ids))
        with self._writing_points(wanted), self._sessions.begin() as session:
            rows = [row for chunk in self._in_chunks(wanted)
                    for row in session.scalars(select(RunRow).where(RunRow.id.in_(chunk)))]
            ended = [row for row in rows if row.status in ("finished", "crashed")]
            ids = [row.id for row in ended]
            sizes = self._run_sizes(session) if ids else {}
            freed = sum(sizes.get(run_id, {}).get("bytes", 0) for run_id in ids)
            changes = [_change(row, "deleted") for row in ended]
            for chunk in self._in_chunks(ids):
                for table in self._RUN_TABLES:
                    session.execute(delete(table).where(table.run_id.in_(chunk)))
                session.execute(delete(RunRow).where(RunRow.id.in_(chunk)))
        return len(ids), freed, len(wanted) - len(ids), changes

    def storage(self) -> dict:
        """How much space the database takes, and each run's share (an
        estimate from what it stores), largest first."""
        with self._sessions() as session:
            sizes = self._run_sizes(session)
            thinnable = self._thinnable(session, THIN_POINTS)
            thinned = {row.run_id: row for row in session.scalars(select(RunThinRow))}
            simulations = set(session.scalars(select(RunSimulationRow.run_id)))
            runs = []
            for row in session.scalars(select(RunRow)):
                size = sizes.get(row.id, {})
                thin = thinned.get(row.id)
                runs.append({
                    "runId": row.id, "name": row.name, "project": row.project,
                    "simulation": row.id in simulations,
                    "status": row.status, "startedAt": iso(row.started_at),
                    "endedAt": iso(row.ended_at), "bytes": size.get("bytes", 0),
                    "points": size.get("points", 0), "layerPoints": size.get("layerPoints", 0),
                    "snapshots": size.get("snapshots", 0),
                    "images": size.get("images", 0),
                    "thinnedAt": iso(thin.at) if thin else None,
                    # Whether thinning would free anything (see thin_run).
                    "thinnable": row.status in ("finished", "crashed") and row.id in thinnable,
                })
        runs.sort(key=lambda r: r["bytes"], reverse=True)
        return {"database": self._database_size(), "runs": runs,
                "thinPoints": THIN_POINTS}

    def _database_size(self) -> dict:
        """{engine, bytes, free}: free is about how much space a compact
        would give back (an estimate on PostgreSQL, see _POSTGRES_FREE)."""
        engine = self._sessions.kw["bind"]
        if engine.dialect.name == "sqlite":
            path = engine.url.database
            size = None
            if path and path != ":memory:":
                size = sum(os.path.getsize(p) for p in (path, path + "-wal") if os.path.exists(p))
            with engine.connect() as connection:
                free = (connection.exec_driver_sql("PRAGMA freelist_count").scalar()
                        * connection.exec_driver_sql("PRAGMA page_size").scalar())
            return {"engine": "sqlite", "bytes": size, "free": free}
        with engine.connect() as connection:
            size = connection.exec_driver_sql("SELECT pg_database_size(current_database())").scalar()
            free = None
            if engine.dialect.name == "postgresql":
                try:
                    free = connection.execute(text(_POSTGRES_FREE),
                                              {"tables": sorted(Base.metadata.tables)}).scalar()
                except DBAPIError:
                    log.warning("Couldn't estimate the free space in the database", exc_info=True)
        return {"engine": engine.dialect.name, "bytes": size, "free": free}

    @staticmethod
    def _run_sizes(session: Session, run_id: str | None = None) -> dict[str, dict]:
        """Each run's estimated bytes, and how many points, layer points and
        field snapshots it keeps."""
        sizes: dict[str, dict] = defaultdict(lambda: {"bytes": 0, "points": 0, "layerPoints": 0,
                                                      "snapshots": 0, "images": 0})

        def rows(table, *columns):
            query = select(table.run_id, func.count(), *columns).group_by(table.run_id)
            if run_id is not None:
                query = query.where(table.run_id == run_id)
            return session.execute(query)

        for rid, count in rows(MetricPointRow):
            sizes[rid]["points"] = count
            sizes[rid]["bytes"] += count * METRIC_POINT_BYTES[session.get_bind().dialect.name]
        for rid, count, length in rows(LayerPointRow,
                                       func.sum(func.length(cast(LayerPointRow.values, Text)))):
            sizes[rid]["layerPoints"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(FieldRow, func.sum(
                func.length(FieldRow.prediction) + func.coalesce(func.length(FieldRow.target), 0)
                + func.length(cast(FieldRow.meta, Text)))):
            sizes[rid]["snapshots"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(ImageRow, func.sum(func.length(ImageRow.data))):
            sizes[rid]["images"] = count
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(RunItemRow, func.sum(func.length(cast(RunItemRow.data, Text)))):
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        for rid, count, length in rows(RunOutputRow, func.sum(func.length(RunOutputRow.line))):
            sizes[rid]["bytes"] += count * ROW_BYTES + int(length or 0)
        return dict(sizes)

    @staticmethod
    def _thinnable(session: Session, max_points: int) -> set[str]:
        """Runs that keep more than [max_points] points of some curve, or more
        than the latest step of some field or summary."""
        found: set[str] = set()
        for table, key in ((MetricPointRow, MetricPointRow.name), (LayerPointRow, LayerPointRow.layer)):
            found.update(session.scalars(
                select(table.run_id).group_by(table.run_id, key).having(func.count() > max_points)))
        for table, keys in ((FieldRow, (FieldRow.name,)), (ImageRow, (ImageRow.name,)),
                            (RunItemRow, (RunItemRow.type, RunItemRow.name))):
            found.update(session.scalars(
                select(table.run_id).group_by(table.run_id, *keys).having(func.count() > 1)))
        return found

    def thin_run(self, run_id: str, max_points: int = THIN_POINTS) -> tuple[dict, int, Change]:
        """Thins out an ended run to save space: each curve (metrics, layer
        statistics) keeps at most [max_points] points, chosen as the app's
        charts choose them (spikes and NaN survive), and each field, curve
        and validation summary only its latest step. Returns the run, about
        how many bytes it freed, and the change. Raises RunNotEnded."""
        now = self._clock()
        with self._writing_points([run_id]), self._sessions.begin() as session:
            row = self._find(session, run_id)
            if row.status not in ("finished", "crashed"):
                raise RunNotEnded(run_id)
            before = self._run_sizes(session, run_id).get(run_id, {}).get("bytes", 0)
            session.execute(delete(CurveDigestRow).where(CurveDigestRow.run_id == run_id))
            self._thin_points(session, run_id, max_points)
            for table, keys in ((FieldRow, ("name",)), (ImageRow, ("name",)),
                                (RunItemRow, ("type", "name"))):
                latest = (select(*[getattr(table, k) for k in keys], func.max(table.step))
                          .where(table.run_id == run_id)
                          .group_by(*[getattr(table, k) for k in keys]))
                for *key, step in session.execute(latest).all():
                    session.execute(delete(table).where(
                        table.run_id == run_id, table.step < step,
                        *[getattr(table, k) == v for k, v in zip(keys, key)]))
            thin = session.get(RunThinRow, run_id)
            if thin is None:
                session.add(RunThinRow(run_id=run_id, at=now, max_points=max_points))
            else:
                thin.at, thin.max_points = now, min(thin.max_points, max_points)
            session.flush()
            self._curves.changed(run_id)  # For the answer below.
            after = self._run_sizes(session, run_id).get(run_id, {}).get("bytes", 0)
            return self._run_json(session, row), max(before - after, 0), _change(row, "updated")

    @staticmethod
    def _thin_points(session: Session, run_id: str, max_points: int) -> None:
        names = session.execute(
            select(MetricPointRow.name).where(MetricPointRow.run_id == run_id)
            .group_by(MetricPointRow.name).having(func.count() > max_points)
        ).scalars().all()
        for name in names:
            points = session.execute(
                select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id, MetricPointRow.name == name)
                .order_by(MetricPointRow.step)
            ).all()
            kept = downsample(points, max_points, lambda p: from_columns(p[1], p[2]))
            session.execute(delete(MetricPointRow).where(
                MetricPointRow.run_id == run_id, MetricPointRow.name == name))
            _upsert(session, MetricPointRow,
                    [{"run_id": run_id, "name": name, "step": s, "value": v, "code": c}
                     for s, v, c in kept], ("run_id", "name", "step"))
        layers = session.execute(
            select(LayerPointRow.layer).where(LayerPointRow.run_id == run_id)
            .group_by(LayerPointRow.layer).having(func.count() > max_points)
        ).scalars().all()
        for layer in layers:
            points = session.execute(
                select(LayerPointRow.step, LayerPointRow.values)
                .where(LayerPointRow.run_id == run_id, LayerPointRow.layer == layer)
                .order_by(LayerPointRow.step)
            ).all()
            # Each step has a value of several curves: a share of the points
            # for each, chosen as for a metric.
            curves: dict[str, list[tuple[int, float]]] = defaultdict(list)
            for step, values in points:
                for key, value in values.items():
                    if value is not None:
                        curves[key].append((step, decode_float(value)))
            kept = {step for curve in curves.values()
                    for step, _ in downsample(curve, max(max_points // len(curves), 2), lambda p: p[1])}
            session.execute(delete(LayerPointRow).where(
                LayerPointRow.run_id == run_id, LayerPointRow.layer == layer,
                LayerPointRow.step.not_in(kept)))

    def thin_older(self, older_than: timedelta, max_points: int = THIN_POINTS) -> tuple[int, int, list[Change]]:
        """Thins every run that ended more than [older_than] ago and isn't
        thinned yet. Returns how many, the bytes freed and the changes."""
        cutoff = self._clock() - older_than
        with self._sessions() as session:
            thinnable = self._thinnable(session, max_points)
            ids = [run_id for run_id in session.scalars(
                select(RunRow.id).where(RunRow.status.in_(("finished", "crashed")),
                                        RunRow.ended_at.is_not(None), RunRow.ended_at < cutoff)
            ) if run_id in thinnable]
        freed, changes = 0, []
        for run_id in ids:
            try:
                _, saved, change = self.thin_run(run_id, max_points)
            except (RunNotFound, RunNotEnded):
                continue  # Deleted or continued in the meantime.
            freed += saved
            changes.append(change)
        return len(changes), freed, changes

    def compact(self) -> dict:
        """Gives the space freed by deletions and thinning back to the disk
        by rewriting the database: SQLite's VACUUM, or VACUUM FULL of each
        of Soliton's tables on PostgreSQL (which otherwise keeps that space
        for new data, and hosts like Heroku count it). Uploads to a table
        wait while it is rewritten: seconds for most, a minute or so for a
        big database. A table it can't lock within a while (a long
        transaction holds it) is left for next time."""
        engine = self._sessions.kw["bind"]
        if engine.dialect.name == "postgresql":
            # The estimate leaves out tables never analysed (no statistics
            # yet), which the rewrite then analyses: "before" would read low,
            # even below "after". A sampled ANALYZE first is quick.
            with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
                for table in Base.metadata.sorted_tables:
                    try:
                        connection.exec_driver_sql(
                            f"ANALYZE {connection.dialect.identifier_preparer.quote(table.name)}")
                    except DBAPIError:
                        log.warning("Couldn't analyse %s", table.name, exc_info=True)
        before = self._database_size()
        with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
            if engine.dialect.name == "sqlite":
                connection.exec_driver_sql("VACUUM")
                connection.exec_driver_sql("PRAGMA wal_checkpoint(TRUNCATE)")
            elif engine.dialect.name == "postgresql":
                connection.exec_driver_sql(f"SET lock_timeout = '{COMPACT_LOCK_WAIT}'")
                for table in Base.metadata.sorted_tables:
                    try:
                        connection.exec_driver_sql(
                            f"VACUUM (FULL, ANALYZE) {connection.dialect.identifier_preparer.quote(table.name)}")
                    except DBAPIError:
                        log.warning("Couldn't rewrite %s; skipped", table.name, exc_info=True)
                connection.exec_driver_sql("RESET lock_timeout")
        after = self._database_size()
        return {"before": before, "after": after}
