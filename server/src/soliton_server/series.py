"""Metric curves, and layers' curves, kept in memory between requests.

The runs list draws every run's loss, and sweeps and the overview compare
every run's best value. Read from the database each time, that is every
point of every run, every few seconds, though only live runs have anything
new. So what those need of a curve ([Digest]) is kept once worked out, and
the curves of live runs and open run pages are kept whole ([Series], up to
a limit), so that only the points added since are read.

Every write goes through this process (the server runs one worker). After
each commit, the Store says what it wrote ([SeriesCache.changed]); anything
read before that is then read again.

The digests of long curves that have stopped growing are also saved in the
database (CurveDigestRow), for the next start of the server.
"""

from __future__ import annotations

import json
import logging
import math
import threading
from array import array
from collections import Counter, OrderedDict, defaultdict
from collections.abc import Collection, Iterable, Iterator, Mapping, Sequence
from contextlib import contextmanager
from itertools import groupby
from typing import NamedTuple, Optional

from sqlalchemy import Text, and_, bindparam, cast, func, or_, select, text
from sqlalchemy.exc import SQLAlchemyError
from sqlalchemy.orm import Session, sessionmaker

from .db import CurveDigestRow, LayerPointRow, MetricPointRow
from .floats import decode_float, encode_float, from_columns, sample_indices

log = logging.getLogger(__name__)

PREVIEW_POINTS = 60
KEPT_POINTS = 4_000_000  # In whole curves, 16 bytes each: 64 MB.
KEPT_LAYER_VALUES = 3_000_000  # In layers' curves, 16 bytes each: 48 MB.
_RUNS_PER_QUERY = 25  # Whole curves read at once.
_CURVES_PER_QUERY = 50  # Curves whose new points are read at once.
_DIGESTS_PER_QUERY = 500
SAVED_FROM = 500  # Points: a shorter curve's digest is as quick to work out.

Key = tuple[str, str]  # (run id, metric name)

_points = MetricPointRow.__table__.c
_saved = CurveDigestRow.__table__

# Each name once, by jumping from one to the next in the primary key's index:
# DISTINCT would read every point.
_NAMES = text("""
WITH RECURSIVE names(name) AS (
  SELECT min(name) FROM metric_points WHERE run_id = :run_id
  UNION ALL
  SELECT (SELECT min(p.name) FROM metric_points p WHERE p.run_id = :run_id AND p.name > names.name)
  FROM names WHERE names.name IS NOT NULL
)
SELECT name FROM names WHERE name IS NOT NULL
""")


class Digest(NamedTuple):
    """What lists need to know of a curve."""

    latest: float  # At its last step.
    min: Optional[float]  # Its lowest finite value.
    preview: tuple[float, ...]  # At most PREVIEW_POINTS values, keeping its shape.

    def to_json(self) -> dict:
        return {"latest": encode_float(self.latest),
                "min": None if self.min is None else encode_float(self.min),
                "preview": [encode_float(value) for value in self.preview]}

    @classmethod
    def from_json(cls, json: Mapping) -> Digest:
        return cls(latest=decode_float(json["latest"]),
                   min=None if json["min"] is None else decode_float(json["min"]),
                   preview=tuple(decode_float(value) for value in json["preview"]))


class _Known(NamedTuple):
    """A digest in memory."""

    version: int  # Of its curve, when it was read.
    digest: Optional[Digest]
    save_at: Optional[int]  # Its last step, if it is to be saved; None: saved, or short.


class Series:
    """Every value of one metric of one run, in step order. Not changed any
    more once it is in the cache, so threads can share it."""

    __slots__ = ("steps", "values")

    def __init__(self, steps: array, values: array) -> None:
        self.steps, self.values = steps, values

    @classmethod
    def of(cls, rows: Sequence[tuple]) -> Series:
        """From (step, value, code) rows (see floats.py)."""
        if not rows:
            return cls.empty()
        steps, values, codes = zip(*rows)
        if any(codes) or None in values:
            values = [from_columns(value, code) for value, code in zip(values, codes)]
        return cls(array("q", steps), array("d", values))

    @classmethod
    def empty(cls) -> Series:
        return cls(array("q"), array("d"))

    def __len__(self) -> int:
        return len(self.steps)

    def followed_by(self, more: Series) -> Series:
        return Series(self.steps + more.steps, self.values + more.values) if len(more) else self

    def finite(self) -> Sequence[float]:
        # A sum is finite only if every value is (or it overflows, which the
        # slower way handles too).
        if math.isfinite(sum(self.values)):
            return self.values
        return [value for value in self.values if math.isfinite(value)]

    def digest(self) -> Optional[Digest]:
        """None without any points."""
        if not self.values:
            return None
        return Digest(
            latest=self.values[-1],
            min=min(self.finite(), default=None),
            preview=tuple(self.values[i] for i in sample_indices(self.values, PREVIEW_POINTS)),
        )


class SeriesCache:
    """Curves and their digests, each good until its run logs more of it.

    A reader notes a curve's version before it reads the database, and what
    it read is kept only if no write was announced meanwhile."""

    def __init__(self, kept_points: int = KEPT_POINTS) -> None:
        self._kept_points = kept_points
        self._lock = threading.Lock()
        self._writes = 0
        # run id -> metric name -> its last write; None: the run's last write
        # that may have touched any of its metrics.
        self._versions: dict[str, dict[Optional[str], int]] = {}
        self._digests: dict[str, dict[str, _Known]] = {}
        # Held while digests are saved, and to begin a write: see [writing].
        self._saving = threading.Lock()
        self._under_way: Counter[str] = Counter()  # Writes, per run.
        # Whole curves, the least recently used first.
        self._series: OrderedDict[Key, tuple[int, Series]] = OrderedDict()
        self._points = 0

    def changed(self, run_id: str, first_steps: Optional[Mapping[str, int]] = None) -> None:
        """Call after committing points of [run_id]: the lowest step written
        per metric, or None when anything may have changed or gone."""
        with self._lock:
            self._writes += 1
            versions = self._versions.setdefault(run_id, {})
            if first_steps is None:
                versions.clear()
                versions[None] = self._writes
                self._digests.pop(run_id, None)
                for key in [key for key in self._series if key[0] == run_id]:
                    self._forget(key)
                return
            for name, step in first_steps.items():
                versions[name] = self._writes
                kept = self._series.get((run_id, name))
                # Written over (a run continued from a checkpoint, a batch
                # sent again): read it all again, not just what follows.
                if kept is not None and step <= kept[1].steps[-1]:
                    self._forget((run_id, name))

    @contextmanager
    def writing(self, run_ids: Collection[str]) -> Iterator[None]:
        """Around a transaction that writes points of [run_ids], and its
        [changed]. The transaction deletes their saved digests; none is saved
        meanwhile, or it could miss one saved from the points before."""
        with self._saving, self._lock:
            self._under_way.update(run_ids)
        try:
            yield
        finally:
            with self._lock:
                self._under_way.subtract(run_ids)
                self._under_way += Counter()  # Drops the zeros.

    def save(self, sessions: sessionmaker, live: Collection[str] = ()) -> None:
        """Saves the digests worked out since the last time, but those of
        [live] runs, which will change. Call without a session open. Failing
        only means working them out again after the next start."""
        with self._lock:
            new = {(run_id, name): known for run_id, digests in self._digests.items()
                   if run_id not in live
                   for name, known in digests.items() if known.save_at is not None}
        if not new:
            return
        try:
            with self._saving:
                with self._lock:
                    new = {key: known for key, known in new.items()
                           if key[0] not in self._under_way and self._version(key) == known.version}
                if not new:
                    return
                with sessions.begin() as session:
                    session.execute(
                        _saved.delete().where(_saved.c.run_id == bindparam("run"),
                                              _saved.c.name == bindparam("curve")),
                        [{"run": run_id, "curve": name} for run_id, name in new])
                    session.execute(_saved.insert(), [
                        {"run_id": run_id, "name": name, "step": known.save_at,
                         "digest": known.digest.to_json()}
                        for (run_id, name), known in new.items()])
        except SQLAlchemyError:
            log.warning("Couldn't save the curves' previews", exc_info=True)
            return
        with self._lock:
            for (run_id, name), known in new.items():
                if self._digests.get(run_id, {}).get(name) is known:
                    self._digests[run_id][name] = known._replace(save_at=None)

    def names(self, session: Session, run_id: str) -> list[str]:
        """The metrics [run_id] logged, in order."""
        return list(session.execute(_NAMES, {"run_id": run_id}).scalars())

    def series(self, session: Session, run_id: str, names: Iterable[str]) -> dict[str, Series]:
        """Whole curves of one run, which are kept for the next time."""
        return {name: series for (_, name), _, series
                in self._load(session, [(run_id, name) for name in names], keep={run_id})}

    def digests(self, session: Session, wanted: Iterable[Key],
                live: Collection[str] = ()) -> dict[Key, Digest]:
        """The digests of the curves [wanted]; those without points are left
        out. The curves of [live] runs are kept whole: they will grow."""
        found: dict[Key, Digest] = {}
        missing = []
        with self._lock:
            for key in dict.fromkeys(wanted):
                run_id, name = key
                known = self._digests.get(run_id, {}).get(name)
                if known is None or known.version != self._version(key):
                    missing.append(key)
                elif known.digest is not None:
                    found[key] = known.digest
        for key, version, digest in self._load_saved(
                session, [key for key in missing if key[0] not in live]):
            found[key] = digest
            self._know(key, _Known(version, digest, save_at=None))
        missing = [key for key in missing if key not in found]
        for key, version, series in self._load(session, missing, keep=live):
            digest = series.digest()
            if digest is not None:
                found[key] = digest
            self._know(key, _Known(version, digest,
                                   save_at=series.steps[-1] if len(series) >= SAVED_FROM else None))
        return found

    def _know(self, key: Key, known: _Known) -> None:
        with self._lock:
            if self._version(key) == known.version:
                self._digests.setdefault(key[0], {})[key[1]] = known

    def _load_saved(self, session: Session, keys: Iterable[Key]) -> Iterator[tuple[Key, int, Digest]]:
        """The saved digests among [keys], with the versions they were read at."""
        by_name: dict[str, dict[str, int]] = defaultdict(dict)
        with self._lock:
            for key in keys:
                by_name[key[1]][key[0]] = self._version(key)
        last_step = (select(func.max(_points.step))
                     .where(_points.run_id == _saved.c.run_id, _points.name == _saved.c.name)
                     .scalar_subquery())
        for name, versions in by_name.items():
            run_ids = list(versions)
            for start in range(0, len(run_ids), _DIGESTS_PER_QUERY):
                rows = session.execute(
                    select(_saved.c.run_id, _saved.c.digest)
                    .where(_saved.c.run_id.in_(run_ids[start:start + _DIGESTS_PER_QUERY]),
                           _saved.c.name == name, _saved.c.step == last_step)).all()
                for run_id, digest in rows:
                    yield (run_id, name), versions[run_id], Digest.from_json(digest)

    def _version(self, key: Key) -> int:
        versions = self._versions.get(key[0])
        if versions is None:
            return 0
        return max(versions.get(key[1], 0), versions.get(None, 0))

    def _load(self, session: Session, keys: Iterable[Key],
              keep: Collection[str]) -> Iterator[tuple[Key, int, Series]]:
        """Each curve with the version it was read at, one after the other,
        so a list of a thousand runs doesn't hold all their points at once."""
        ready, grown = [], []
        whole: dict[str, list[tuple[str, int]]] = defaultdict(list)
        with self._lock:
            for key in keys:
                version = self._version(key)
                kept = self._series.get(key)
                if kept is None:
                    whole[key[1]].append((key[0], version))
                    continue
                self._series.move_to_end(key)
                (ready if kept[0] == version else grown).append((key, version, kept[1]))
        yield from ready
        for start in range(0, len(grown), _CURVES_PER_QUERY):
            chunk = grown[start:start + _CURVES_PER_QUERY]
            rows = session.execute(
                select(_points.run_id, _points.name, _points.step, _points.value, _points.code)
                .where(or_(*(and_(_points.run_id == run_id, _points.name == name,
                                  _points.step > series.steps[-1])
                             for (run_id, name), _, series in chunk)))
                .order_by(_points.run_id, _points.name, _points.step)).all()
            added = {key: Series.of([row[2:] for row in group])
                     for key, group in groupby(rows, key=lambda row: (row[0], row[1]))}
            for key, version, series in chunk:
                if key in added:
                    series = series.followed_by(added[key])
                self._keep(key, version, series)
                yield key, version, series
        for name, runs in whole.items():
            for start in range(0, len(runs), _RUNS_PER_QUERY):
                chunk = runs[start:start + _RUNS_PER_QUERY]
                rows = session.execute(
                    select(_points.run_id, _points.step, _points.value, _points.code)
                    .where(_points.run_id.in_([run_id for run_id, _ in chunk]), _points.name == name)
                    .order_by(_points.run_id, _points.step)).all()
                by_run = {run_id: Series.of([row[1:] for row in group])
                          for run_id, group in groupby(rows, key=lambda row: row[0])}
                for run_id, version in chunk:
                    series = by_run.get(run_id) or Series.empty()
                    if run_id in keep:
                        self._keep((run_id, name), version, series)
                    yield (run_id, name), version, series

    def _keep(self, key: Key, version: int, series: Series) -> None:
        if not len(series) or len(series) > self._kept_points:
            return
        with self._lock:
            if self._version(key) != version:
                return
            self._forget(key)
            self._series[key] = (version, series)
            self._points += len(series)
            while self._points > self._kept_points:
                self._forget(next(iter(self._series)))

    def _forget(self, key: Key) -> None:
        kept = self._series.pop(key, None)
        if kept is not None:
            self._points -= len(kept[1])


LayerCurves = Mapping[str, Mapping[str, Series]]  # layer -> statistic -> curve


class LayerCache:
    """The layers' curves of the runs last looked at. A live run's Layers tab
    asks again every few seconds: only the steps added since are read.

    Used as [SeriesCache]: writes are announced after their commit, and what
    was read before an announcement isn't kept."""

    def __init__(self, kept_values: int = KEPT_LAYER_VALUES) -> None:
        self._kept_values = kept_values
        self._lock = threading.Lock()
        self._writes = 0
        self._versions: dict[str, int] = {}
        # run id -> (version, its last step, curves, how many values), the
        # least recently used first.
        self._runs: OrderedDict[str, tuple[int, int, LayerCurves, int]] = OrderedDict()
        self._values = 0

    def changed(self, run_id: str, first_step: Optional[int] = None) -> None:
        """Call after committing layer points of [run_id]: the lowest step
        written, or None when anything may have changed or gone."""
        with self._lock:
            self._writes += 1
            self._versions[run_id] = self._writes
            kept = self._runs.get(run_id)
            # Written over: read it all again, not just what follows.
            if kept is not None and (first_step is None or first_step <= kept[1]):
                self._forget(run_id)

    def curves(self, session: Session, run_id: str, layers: Sequence[str]) -> LayerCurves:
        """Every curve of [layers], all the run has."""
        with self._lock:
            version = self._versions.get(run_id, 0)
            kept = self._runs.get(run_id)
            if kept is not None:
                self._runs.move_to_end(run_id)
                if kept[0] == version:
                    return kept[2]
        last, known = (kept[1], kept[2]) if kept is not None else (None, {})
        query = select(LayerPointRow.layer, LayerPointRow.step, cast(LayerPointRow.values, Text)).where(
            LayerPointRow.run_id == run_id)
        if last is not None:
            # By layer: the key is (run, layer, step).
            query = query.where(LayerPointRow.layer.in_(layers), LayerPointRow.step > last)
        rows = session.execute(query.order_by(LayerPointRow.layer, LayerPointRow.step)).all()
        # As one JSON text: decoding each point's own takes twice as long.
        decoded = json.loads(f"[{','.join(values for _, _, values in rows)}]")
        added: dict[str, dict[str, Series]] = defaultdict(lambda: defaultdict(Series.empty))
        for (layer, step, _), values in zip(rows, decoded):
            curves = added[layer]
            for key, value in values.items():
                if value is not None:
                    curves[key].steps.append(step)
                    curves[key].values.append(decode_float(value))
        # New ones, never the kept changed: another request may hold them.
        merged = {layer: dict(curves) for layer, curves in known.items()}
        for layer, curves in added.items():
            before = merged.setdefault(layer, {})
            for key, series in curves.items():
                before[key] = before[key].followed_by(series) if key in before else series
        steps = [step for _, step, _ in rows]
        self._keep(run_id, version, max(steps, default=last), merged)
        return merged

    def _keep(self, run_id: str, version: int, last: Optional[int], curves: LayerCurves) -> None:
        size = sum(len(series) for layer in curves.values() for series in layer.values())
        if last is None or size > self._kept_values:
            return
        with self._lock:
            if self._versions.get(run_id, 0) != version:
                return
            self._forget(run_id)
            self._runs[run_id] = (version, last, curves, size)
            self._values += size
            while self._values > self._kept_values:
                self._forget(next(iter(self._runs)))

    def _forget(self, run_id: str) -> None:
        kept = self._runs.pop(run_id, None)
        if kept is not None:
            self._values -= kept[3]
