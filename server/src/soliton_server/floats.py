"""Non-finite numbers and downsampling.

Diverging runs log NaN and infinity, which JSON has no syntax for. On the
wire they travel as the strings "NaN", "Infinity" and "-Infinity" (the app
and the logger use the same convention). SQLite turns NaN into NULL, so in
the database a non-finite value is stored as NULL plus a code.
"""

from __future__ import annotations

import math
from collections.abc import Sequence
from typing import TypeVar, Union

JsonNumber = Union[float, str]

_SPECIAL = {"NaN": math.nan, "Infinity": math.inf, "-Infinity": -math.inf}

# Storage codes for non-finite values (see to_columns).
FINITE, NAN, POS_INF, NEG_INF = 0, 1, 2, 3


def decode_float(value: object) -> float:
    """A JSON number, or one of the strings above, as a float."""
    if isinstance(value, bool):
        raise ValueError(f"not a number: {value!r}")
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str) and value in _SPECIAL:
        return _SPECIAL[value]
    raise ValueError(f"not a number: {value!r}")


def encode_float(value: float) -> JsonNumber:
    """A float as JSON: finite values as numbers, the rest as strings."""
    if math.isnan(value):
        return "NaN"
    if math.isinf(value):
        return "Infinity" if value > 0 else "-Infinity"
    return value


def to_columns(value: float) -> tuple[float | None, int]:
    """(value, code) database columns for a float."""
    if math.isfinite(value):
        return value, FINITE
    if math.isnan(value):
        return None, NAN
    return None, POS_INF if value > 0 else NEG_INF


def from_columns(value: float | None, code: int) -> float:
    if code == FINITE and value is not None:
        return value
    if code == POS_INF:
        return math.inf
    if code == NEG_INF:
        return -math.inf
    return math.nan


T = TypeVar("T")


def downsample(points: Sequence[T], max_points: int, value_of) -> list[T]:
    """At most [max_points] of [points], chosen by [sample_indices]."""
    if len(points) <= max_points:
        return list(points)
    return [points[i] for i in sample_indices([value_of(p) for p in points], max_points)]


def sample_indices(values: Sequence[float], max_points: int) -> list[int]:
    """Where to find at most [max_points] values that keep a curve's shape.

    Same method as the app's `MetricSeries.downsampled`: the points between
    the first and the last are split into buckets, and each bucket keeps its
    lowest and highest value, so spikes survive. NaN counts as the highest
    value, so the step where a run blew up survives too.
    """
    count = len(values)
    if count <= max_points:
        return list(range(count))
    if max_points < 4:
        return ([0] if max_points >= 2 else []) + [count - 1]

    # The built-in min, max and index are many times faster than a loop, but
    # need values that compare: a sum is NaN if any value is.
    if math.isnan(sum(values)):
        values = [math.inf if math.isnan(v) else v for v in values]
    inner = count - 2
    buckets = (max_points - 2) // 2
    sampled = [0]
    for b in range(buckets):
        start = 1 + b * inner // buckets
        end = 1 + (b + 1) * inner // buckets
        if start >= end:
            continue
        bucket = values[start:end]
        low = start + bucket.index(min(bucket))
        high = start + bucket.index(max(bucket))
        if low != high:
            sampled.append(min(low, high))
        sampled.append(max(low, high))
    sampled.append(count - 1)
    return sampled
