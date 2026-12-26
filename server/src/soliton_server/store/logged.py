"""What a run logged, as the app reads it: metrics, layers, fields, images,
validation summaries, curves and printed output."""

from __future__ import annotations

import json
import math
from collections import defaultdict
from collections.abc import Sequence

from sqlalchemy import cast, func, select, Text
from sqlalchemy.orm import Session

from ..db import (
    FieldRow,
    ImageRow,
    LayerPointRow,
    LayerRow,
    MetricPointRow,
    RunItemRow,
    RunOutputRow,
    RunRow,
)
from ..floats import decode_float, encode_float, from_columns, sample_indices
from ..series import Series
from .base import FieldNotFound, ImageNotFound, StoreBase

NO_POINTS = Series.empty()


def _series(name: str, series: Series, max_points: int) -> dict:
    steps, values = series.steps, series.values
    finite = series.finite()
    return {
        "name": name,
        "points": [{"step": steps[i], "value": encode_float(values[i])}
                   for i in sample_indices(values, max_points)],
        # Over every point: downsampling keeps each bucket's extremes, so the
        # points' own mean leans toward (min + max) / 2.
        "mean": sum(finite) / len(finite) if finite else None,
    }


class LoggedPart(StoreBase):
    def metrics(self, run_id: str, max_points: int) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            names = self._curves.names(session, run_id)
            curves = self._curves.series(session, run_id, names)
        return [_series(name, curves[name], max_points) for name in names if len(curves[name])]

    def metric_points(self, run_id: str, name: str, after: int, limit: int) -> dict:
        """Every value of one metric, not downsampled: up to [limit] points
        with a step after [after]. "next" is where the next page starts
        (null on the last one)."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(MetricPointRow.step, MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id, MetricPointRow.name == name,
                       MetricPointRow.step > after)
                .order_by(MetricPointRow.step).limit(limit)
            ).all()
        steps = [step for step, _, _ in rows]
        return {
            "name": name,
            "steps": steps,
            "values": [encode_float(from_columns(value, code)) for _, value, code in rows],
            "next": steps[-1] if len(rows) == limit else None,
        }

    def metric_summary(self, run_id: str) -> dict:
        """For each metric the run logged: how many values, its first and
        final value (by step), and its lowest and highest finite values with
        their steps (null if it has none)."""
        summary: dict[str, dict] = {}
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(MetricPointRow.name, MetricPointRow.step,
                       MetricPointRow.value, MetricPointRow.code)
                .where(MetricPointRow.run_id == run_id)
                .order_by(MetricPointRow.name, MetricPointRow.step)
            )
            for name, step, value, code in rows:
                number = from_columns(value, code)
                entry = summary.get(name)
                if entry is None:
                    entry = summary[name] = {"count": 0, "first": number, "firstStep": step,
                                             "min": None, "minStep": None,
                                             "max": None, "maxStep": None}
                entry["count"] += 1
                entry["final"], entry["finalStep"] = number, step
                if math.isfinite(number):
                    if entry["min"] is None or number < entry["min"]:
                        entry["min"], entry["minStep"] = number, step
                    if entry["max"] is None or number > entry["max"]:
                        entry["max"], entry["maxStep"] = number, step
        return {
            name: {key: (encode_float(v) if key in ("first", "final", "min", "max") and v is not None
                         else v)
                   for key, v in entry.items()}
            for name, entry in summary.items()
        }

    def latest_metrics(self, names: Sequence[str]) -> dict:
        """For every run that logged them: each metric's latest value (by
        step) and its lowest finite value. For sweeps across runs."""
        with self._sessions() as session:
            runs = session.execute(select(RunRow.id, RunRow.status)).all()
            live = {run_id for run_id, status in runs if status == "live"}
            digests = self._curves.digests(
                session, [(run_id, name) for run_id, _ in runs for name in names], live=live)
        self._curves.save(self._sessions, live)
        result: dict[str, dict] = defaultdict(dict)
        for (run_id, name), digest in digests.items():
            result[run_id][name] = {
                "latest": encode_float(digest.latest),
                "min": None if digest.min is None else encode_float(digest.min)}
        return dict(result)

    HEADLINE_METRICS = ("val/rel_l2", "val/loss", "train/loss")

    @classmethod
    def _headline(cls, session: Session, run_id: str) -> tuple[str | None, float | None]:
        """The metric runs are judged by (val/rel_l2, else val/loss, else
        train/loss, as the app's family tree) and its lowest finite value."""
        for name in cls.HEADLINE_METRICS:
            best = session.scalar(select(func.min(MetricPointRow.value)).where(
                MetricPointRow.run_id == run_id, MetricPointRow.name == name,
                MetricPointRow.code == 0))
            if best is not None:
                return name, best
        return None, None

    def layers(self, run_id: str, max_points: int) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            layer_rows = session.scalars(
                select(LayerRow)
                .where(LayerRow.run_id == run_id)
                .order_by(LayerRow.position, LayerRow.name)
            ).all()
            history = self._layer_curves.curves(session, run_id, [row.name for row in layer_rows])
        result = []
        for row in layer_rows:
            series = history.get(row.name, {})
            result.append({
                "layerName": row.name,
                "activationMean": _series(
                    f"{row.name}/act_mean", series.get("activationMean", NO_POINTS), max_points
                ),
                "activationStd": _series(f"{row.name}/act_std", series.get("activationStd", NO_POINTS), max_points),
                "gradNorm": _series(f"{row.name}/grad_norm", series.get("gradNorm", NO_POINTS), max_points),
                "activationHistogram": row.histogram,
                "deadFraction": row.latest.get("deadFraction", 0),
            })
        return result

    def grad_norms(self, run_id: str) -> list[dict]:
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.scalars(
                select(LayerRow)
                .where(LayerRow.run_id == run_id)
                .order_by(LayerRow.position, LayerRow.name)
            ).all()
            return [
                {"layerName": row.name, "gradNorm": row.latest["gradNorm"]}
                for row in rows
                if row.latest.get("gradNorm") is not None
            ]

    def output(self, run_id: str) -> dict:
        """The latest lines the run's script printed, and how many it
        printed in all (older lines aren't kept)."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(RunOutputRow.number, RunOutputRow.line)
                .where(RunOutputRow.run_id == run_id)
                .order_by(RunOutputRow.number)
            ).all()
            return {
                "lines": [line for _, line in rows],
                # Lines of an earlier job count below zero (_set_output_aside).
                "total": max(rows[-1][0] + 1, len(rows)) if rows else 0,
            }

    def images(self, run_id: str) -> list[dict]:
        """Every image the run logged, by name, with the steps it was logged
        at (size and caption); without the pictures themselves."""
        with self._sessions() as session:
            self._find(session, run_id)
            rows = session.execute(
                select(ImageRow.name, ImageRow.step, ImageRow.width, ImageRow.height,
                       ImageRow.caption)
                .where(ImageRow.run_id == run_id).order_by(ImageRow.name, ImageRow.step)
            )
            images: dict[str, dict] = {}
            for name, step, width, height, caption in rows:
                images.setdefault(name, {"name": name, "steps": []})["steps"].append(
                    {"step": step, "width": width, "height": height, "caption": caption})
        return list(images.values())

    def image(self, run_id: str, name: str, step: int | None) -> dict:
        """One image, with its picture; the latest one if [step] is None.
        Raises ImageNotFound."""
        with self._sessions() as session:
            self._find(session, run_id)
            query = select(ImageRow).where(ImageRow.run_id == run_id, ImageRow.name == name)
            query = (query.order_by(ImageRow.step.desc()).limit(1) if step is None
                     else query.where(ImageRow.step == step))
            row = session.scalars(query).first()
            if row is None:
                raise ImageNotFound(name if step is None else f"{name} at step {step}")
            return {"name": row.name, "step": row.step, "format": row.format, "width": row.width,
                    "height": row.height, "caption": row.caption, "data": row.data}

    def fields(self, run_id: str) -> list[dict]:
        """Every logged field, with the steps it was logged at and their
        error statistics; without the data itself."""
        with self._sessions() as session:
            self._find(session, run_id)
            result = session.execute(
                select(FieldRow.name, FieldRow.step, FieldRow.meta)
                .where(FieldRow.run_id == run_id)
                .order_by(FieldRow.name, FieldRow.step)
            )
            fields: dict[str, dict] = {}
            for name, step, meta in result:
                field = fields.setdefault(name, {"name": name, "steps": []})
                # Shape, frames and the layer's place: the latest step's.
                field.update(
                    kind=meta.get("kind", "output"),
                    shape=meta["shape"],
                    frames=meta.get("frames", 1),
                    layer=meta.get("layer"),
                    position=meta.get("position"),
                )
                if meta.get("worstOf") is not None:
                    field["worstOf"] = meta["worstOf"]
                field["steps"].append({"step": step, "stats": meta.get("stats", {})})
        # Outputs by name, then layers in model order, worst samples by rank,
        # Fourier weights in model order.
        kinds = {"output": 0, "layer": 1, "worst": 2, "weights": 3}
        return sorted(fields.values(), key=lambda f: (
            kinds.get(f["kind"], 4),
            f.get("worstOf") or "",
            f["position"] if f["position"] is not None else 0,
            f["name"],
        ))

    def field_snapshot(self, run_id: str, name: str, step: int | None) -> dict:
        """One snapshot; the latest one if [step] is None."""
        with self._sessions() as session:
            self._find(session, run_id)
            query = select(FieldRow).where(FieldRow.run_id == run_id, FieldRow.name == name)
            query = (query.order_by(FieldRow.step.desc()).limit(1) if step is None
                     else query.where(FieldRow.step == step))
            row = session.scalars(query).first()
            if row is None:
                raise FieldNotFound(name if step is None else f"{name} at step {step}")
            return {"name": row.name, "step": row.step, **row.meta,
                    "prediction": row.prediction, "target": row.target}

    def items(self, run_id: str, kind: str) -> list[dict]:
        """A run's evals or curves: per name, every step logged, in order."""
        with self._sessions() as session:
            self._find(session, run_id)
            result = session.execute(
                select(RunItemRow.name, RunItemRow.step, RunItemRow.data)
                .where(RunItemRow.run_id == run_id, RunItemRow.type == kind)
                .order_by(RunItemRow.name, RunItemRow.step)
            )
            items: dict[str, dict] = {}
            for name, step, data in result:
                items.setdefault(name, {"name": name, "steps": []})["steps"].append(
                    {"step": step, **data}
                )
        return list(items.values())
