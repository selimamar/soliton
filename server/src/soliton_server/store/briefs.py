"""What the runs list says of a run's model and machine, kept in memory.

The list is every run, asked for every few seconds, and most of what the
database holds of a run is its model (each layer) and its job script and
packages, which the list leaves out. So what it does show is kept once
worked out, until the run's description changes."""

from __future__ import annotations

import math
import threading
from collections.abc import Iterable, Mapping, Sequence
from typing import NamedTuple, Optional

from sqlalchemy import select
from sqlalchemy.orm import Session

from ..db import RunRow, RunSystemRow

_RUNS_PER_QUERY = 100  # Descriptions read at once.


class Brief(NamedTuple):
    architecture: object  # As [brief_model].
    system: Optional[dict]  # As [without_scripts].


def without_scripts(system: dict | None) -> dict | None:
    """[system] without the job script and the package list: most of a run's
    description, and only its own page shows them."""
    repro = (system or {}).get("repro")
    if not isinstance(repro, dict):
        return system
    return {**system, "repro": {key: value for key, value in repro.items()
                                if key not in ("jobScript", "packages")}}


def brief_model(tree: object) -> object:
    """A model for the runs list: its class and parameters, without its
    network diagram and with all its layers as one. The list is every run, so
    it would be mostly layers, which only a run's own page shows. (One layer
    is left to tell it from a model whose layers weren't recorded.)"""
    if not isinstance(tree, dict):
        return tree
    brief = {key: value for key, value in tree.items() if key not in ("flow", "input")}
    if tree.get("children"):
        inside, layers = 0, list(tree["children"])
        while layers:
            layer = layers.pop()
            if isinstance(layer, dict):
                own = layer.get("ownParameters")
                inside += int(own) if isinstance(own, (int, float)) and math.isfinite(own) else 0
                layers.extend(layer.get("children") or [])
        brief["children"] = [{"name": "", "type": "", "ownParameters": inside, "children": []}]
    return brief


class BriefCache:
    """Every description is written by this process, and announced here after
    its commit ([changed]); one read before that isn't kept."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        self._writes = 0
        self._versions: dict[str, int] = {}
        self._kept: dict[str, Brief] = {}

    def changed(self, run_id: str) -> None:
        """Call after committing a change to (or deleting) [run_id]."""
        with self._lock:
            self._writes += 1
            self._versions[run_id] = self._writes
            self._kept.pop(run_id, None)

    def of(self, session: Session, run_ids: Sequence[str]) -> Mapping[str, Brief]:
        with self._lock:
            found = {run_id: self._kept[run_id] for run_id in run_ids if run_id in self._kept}
            versions = {run_id: self._versions.get(run_id, 0)
                        for run_id in run_ids if run_id not in found}
        missing = list(versions)
        for start in range(0, len(missing), _RUNS_PER_QUERY):
            chunk = missing[start:start + _RUNS_PER_QUERY]
            read = {run_id: Brief(brief_model(architecture), without_scripts(info))
                    for run_id, architecture, info in self._read(session, chunk)}
            found.update(read)
            with self._lock:
                for run_id, brief in read.items():
                    if self._versions.get(run_id, 0) == versions[run_id]:
                        self._kept[run_id] = brief
        return found

    @staticmethod
    def _read(session: Session, run_ids: Sequence[str]) -> Iterable:
        return session.execute(
            select(RunRow.id, RunRow.architecture, RunSystemRow.info)
            .outerjoin(RunSystemRow, RunSystemRow.run_id == RunRow.id)
            .where(RunRow.id.in_(run_ids)))
