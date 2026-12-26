"""Reading and writing runs. Every response matches the app's `fromJson`.

All writes are idempotent: the logger may resend a batch (after a timeout,
or when `soliton sync` uploads a saved run), and points are keyed by
(run, metric, step), so a resent point replaces itself.

`Store` is one class in parts, a file for each: they share the database, the
clock and the cache of curves (base.py), and call each other's methods.

  lifecycle.py  a run created, queued, taken over, stopped, lost, found again
  ingest.py     the events a logger sends
  runs.py       runs as the app reads them
  logged.py     what a run logged: metrics, layers, fields, images, output
  storage.py    sizes, deleting, thinning, compacting
  datasets.py   datasets and the runs that use them
  board.py      the to-do board
"""

from ..schemas import OUTPUT_KEPT
from .base import (
    RUN_KEY_REFUSED,
    CardNotFound,
    Change,
    DatasetNotFound,
    FieldNotFound,
    ImageNotFound,
    NumberTooLarge,
    RunKeyRefused,
    RunNotEnded,
    RunNotFound,
    RunNotLive,
    SuggestionNotFound,
    aware,
    iso,
    utcnow,
)
from .board import BoardPart
from .datasets import DatasetsPart
from .ingest import IngestPart
from .lifecycle import LifecyclePart
from .logged import LoggedPart
from .runs import RunsPart
from .storage import StoragePart


class Store(LifecyclePart, IngestPart, RunsPart, LoggedPart, StoragePart, DatasetsPart, BoardPart):
    """Everything the server keeps (see the module's doc)."""


__all__ = [
    "OUTPUT_KEPT", "RUN_KEY_REFUSED", "CardNotFound", "Change", "DatasetNotFound",
    "FieldNotFound", "ImageNotFound", "NumberTooLarge", "RunKeyRefused", "RunNotEnded",
    "RunNotFound", "RunNotLive", "Store", "SuggestionNotFound", "aware", "iso", "utcnow",
]
