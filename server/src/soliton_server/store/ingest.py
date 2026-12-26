"""Storing the events a logger sends."""

from __future__ import annotations

from collections.abc import Sequence
from dataclasses import replace
from datetime import datetime, timedelta

from sqlalchemy import delete, func, select
from sqlalchemy.orm import Session

from ..db import (
    CurveDigestRow,
    FieldRow,
    ImageRow,
    LayerPointRow,
    LayerRow,
    MetricPointRow,
    RunHealthRow,
    RunItemRow,
    RunOutputRow,
    RunRow,
    RunSimulationRow,
    RunStopRow,
)
from ..floats import encode_float, to_columns
from ..schemas import (
    CurveEvent,
    EvalEvent,
    FieldEvent,
    HealthEvent,
    ImageEvent,
    LayersEvent,
    MetricsEvent,
    OUTPUT_KEPT,
    OutputEvent,
    StatusEvent,
)
from .base import (
    aware,
    _change,
    _encode_floats,
    _upsert,
    Change,
    NumberTooLarge,
    RECENT,
    StoreBase,
)

# At most one "health" alert per run and kind in this time: the logger sends
# each kind once per job, but a writer that sent one per step would push a
# notification per step.
HEALTH_ALERT_GAP = timedelta(hours=1)


def _field_row(run_id: str, event: FieldEvent) -> dict:
    return {
        "run_id": run_id,
        "name": event.name,
        "step": event.step,
        "meta": {
            "kind": event.kind,
            "shape": list(event.shape),
            "originalShape": list(event.originalShape or event.shape),
            "frames": event.frames,
            "times": None if event.times is None else [encode_float(t) for t in event.times],
            "min": encode_float(event.min),
            "max": encode_float(event.max),
            "stats": {k: encode_float(v) for k, v in event.stats.items()},
            "frameStats": {
                k: [encode_float(v) for v in values] for k, values in event.frameStats.items()
            },
            "layer": event.layer,
            "position": event.position,
            "reduction": event.reduction,
            "layerShape": event.layerShape,
            "sample": event.sample,
            "worstOf": event.worstOf,
            "extent": None if event.extent is None else [
                [encode_float(a), encode_float(b)] for a, b in event.extent
            ],
            "axes": event.axes,
            "spectrum": None if event.spectrum is None else {
                "k": [encode_float(v) for v in event.spectrum.k],
                "prediction": [encode_float(v) for v in event.spectrum.prediction],
                "target": None if event.spectrum.target is None
                else [encode_float(v) for v in event.spectrum.target],
            },
        },
        "prediction": event.prediction,
        "target": event.target,
    }


def _item_row(run_id: str, event) -> dict:
    """An eval or curve, as the app reads it (non-finite numbers as strings)."""
    data = event.model_dump(exclude={"type", "step", "epoch", "time", "name"})
    return {"run_id": run_id, "type": event.type, "name": event.name, "step": event.step,
            "data": _encode_floats(data)}


class IngestPart(StoreBase):
    def ingest(self, run_id: str, events: Sequence, writer: str = "main",
               run_key: str | None = None) -> list[Change]:
        """Stores a batch of events. Returns what changed. [writer] and
        [run_key]: see put_run."""
        first_steps: dict[str, int] = {}  # Per metric, the lowest step in [events].
        for event in events:
            for what in ("step", "epoch", "start"):
                number = getattr(event, what, None) or 0
                if number > self._largest - OUTPUT_KEPT:
                    raise NumberTooLarge(f"{what} {number:,} is more than this server's database "
                                         f"holds ({self._largest:,})")
            if isinstance(event, MetricsEvent):
                for name in event.values:
                    first_steps[name] = min(event.step, first_steps.get(name, event.step))
        layer_steps = [event.step for event in events if isinstance(event, LayersEvent)]
        with self._curves.writing([run_id] if first_steps else []):
            try:
                return self._ingest(run_id, events, writer, run_key, list(first_steps))
            finally:  # After the commit.
                self._curves.changed(run_id, first_steps)
                if layer_steps:
                    self._layer_curves.changed(run_id, min(layer_steps))

    def _ingest(self, run_id: str, events: Sequence, writer: str,
                run_key: str | None, metrics: Sequence[str]) -> list[Change]:
        now = self._clock()
        changes: list[Change] = []
        with self._sessions.begin() as session:
            row = self._find(session, run_id)
            # `soliton queue` ending a queued job that left the queue
            # (cancelled, failed): a placeholder from `soliton sbatch` has
            # no key (see _check_writer).
            refresh = row.status == "queued" and all(isinstance(e, StatusEvent) for e in events)
            self._check_writer(session, row, writer, run_key, queue_refresh=refresh)
            for names in self._in_chunks(metrics):  # Of those in [events].
                session.execute(delete(CurveDigestRow).where(
                    CurveDigestRow.run_id == run_id, CurveDigestRow.name.in_(names)))
            layers = {layer.name: layer for layer in session.scalars(
                select(LayerRow).where(LayerRow.run_id == run_id)
            )} if any(isinstance(event, LayersEvent) for event in events) else {}
            metric_rows: list[dict] = []
            layer_point_rows: list[dict] = []
            field_rows: list[dict] = []
            item_rows: list[dict] = []
            output_rows: list[dict] = []
            image_rows: list[dict] = []
            for event in events:
                # Clamp to now: a clock running ahead mustn't keep a dead run alive.
                time = min(event.time or now, now)
                if isinstance(event, StatusEvent):
                    if event.time is not None and aware(time) < aware(row.started_at):
                        continue  # An earlier process's: another has taken the run over since.
                    if row.status != event.status or row.lost_contact:
                        row.status = event.status
                        row.status_message = event.message
                        row.ended_at = time
                        row.lost_contact = False
                        session.execute(delete(RunStopRow).where(RunStopRow.run_id == run_id))
                        self._end_job(session, row, now)
                        change = _change(row, event.status)
                        changes.append(change if event.notify else replace(change, notify=False))
                    if event.diverged and event.status == "crashed":
                        simulation = session.get(RunSimulationRow, run_id)
                        if simulation is not None and not simulation.info.get("diverged"):
                            simulation.info = {**simulation.info, "diverged": True}
                    continue

                if row.lost_contact and time > (row.ended_at or row.started_at):
                    row.status, row.status_message, row.ended_at = "live", None, None
                    row.lost_contact = False
                    changes.append(_change(row, "revived"))
                row.last_seen_at = max(row.last_seen_at, time)

                if isinstance(event, HealthEvent):
                    change = self._store_health(session, row, event, time, now)
                    if change is not None:
                        changes.append(change)
                elif isinstance(event, MetricsEvent):
                    for name, value in event.values.items():
                        stored, code = to_columns(value)
                        metric_rows.append(
                            {"run_id": run_id, "name": name, "step": event.step,
                             "value": stored, "code": code}
                        )
                    if event.step >= row.current_step:
                        row.current_step = event.step
                        if event.epoch is not None:
                            row.current_epoch = event.epoch
                elif isinstance(event, LayersEvent):
                    for position, layer in enumerate(event.layers):
                        self._store_layer(
                            run_id, event.step, position, layer, layers, session, layer_point_rows
                        )
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, FieldEvent):
                    field_rows.append(_field_row(run_id, event))
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, (EvalEvent, CurveEvent)):
                    item_rows.append(_item_row(run_id, event))
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, ImageEvent):
                    image_rows.append({
                        "run_id": run_id, "name": event.name, "step": event.step,
                        "format": event.format, "width": event.width, "height": event.height,
                        "caption": event.caption, "data": event.data,
                    })
                    row.current_step = max(row.current_step, event.step)
                elif isinstance(event, OutputEvent):
                    output_rows.extend(
                        {"run_id": run_id, "number": event.start + i, "line": line}
                        for i, line in enumerate(event.lines)
                    )

            _upsert(session, MetricPointRow, metric_rows, ("run_id", "name", "step"))
            _upsert(session, LayerPointRow, layer_point_rows, ("run_id", "layer", "step"))
            _upsert(session, RunItemRow, item_rows, ("run_id", "type", "name", "step"))
            if output_rows:
                _upsert(session, RunOutputRow, output_rows, ("run_id", "number"))
                self._trim_output(session, run_id)
            # One at a time: each row is up to a megabyte or so.
            for image_row in image_rows:
                _upsert(session, ImageRow, [image_row], ("run_id", "name", "step"))
            for field_row in field_rows:
                _upsert(session, FieldRow, [field_row], ("run_id", "name", "step"))
            changes.append(_change(row, "updated"))
        return changes

    def _store_health(self, session: Session, row: RunRow, event: HealthEvent, time: datetime,
                      now: datetime) -> Change | None:
        """Keeps a training problem; a "health" alert the first time it
        arrives, while the run is live and it is recent."""
        if session.get(RunHealthRow, (row.id, event.kind, event.step)) is not None:
            return None  # Sent again (a retried upload, `soliton sync`).
        session.add(RunHealthRow(run_id=row.id, kind=event.kind, step=event.step,
                                 message=event.message, at=time))
        if row.status != "live" or aware(now) - aware(time) > RECENT:
            return None
        last = self._health_alerted.get((row.id, event.kind))
        if last is not None and aware(now) - last < HEALTH_ALERT_GAP:
            return None
        self._health_alerted[(row.id, event.kind)] = aware(now)
        return replace(_change(row, "health"), message=event.message)

    @staticmethod
    def _store_layer(run_id, step, position, layer, layers, session, point_rows) -> None:
        grad = None if layer.gradNorm is None else encode_float(layer.gradNorm)
        point_rows.append({
            "run_id": run_id,
            "layer": layer.layerName,
            "step": step,
            "values": {
                "activationMean": encode_float(layer.activationMean),
                "activationStd": encode_float(layer.activationStd),
                "gradNorm": grad,
            },
        })
        histogram = layer.activationHistogram
        latest = {"deadFraction": encode_float(layer.deadFraction), "gradNorm": grad}
        histogram_json = {
            "min": encode_float(histogram.min),
            "max": encode_float(histogram.max),
            "counts": list(histogram.counts),
            "zeroCount": histogram.zeroCount,
        }
        existing = layers.get(layer.layerName)
        if existing is None:
            existing = LayerRow(
                run_id=run_id,
                name=layer.layerName,
                position=position,
                latest_step=step,
                histogram=histogram_json,
                latest=latest,
            )
            session.add(existing)
            layers[layer.layerName] = existing
        elif step >= existing.latest_step:
            existing.position = position
            existing.latest_step = step
            existing.histogram = histogram_json
            existing.latest = latest

    @staticmethod
    def _trim_output(session: Session, run_id: str) -> None:
        last = session.scalar(
            select(func.max(RunOutputRow.number)).where(RunOutputRow.run_id == run_id)
        )
        if last is not None:
            session.execute(delete(RunOutputRow).where(
                RunOutputRow.run_id == run_id, RunOutputRow.number <= last - OUTPUT_KEPT
            ))
