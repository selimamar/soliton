"""Request bodies, validated. Field names match the app's JSON (camelCase)."""

from __future__ import annotations

import base64
import binascii
import json
import math
from datetime import datetime, timezone
from typing import Annotated, Literal, Optional, Union

from pydantic import (
    AfterValidator,
    BaseModel,
    BeforeValidator,
    ConfigDict,
    Field,
    StringConstraints,
    model_validator,
)

from .floats import decode_float


def _aware(value: Optional[datetime]) -> Optional[datetime]:
    """Times without a timezone are taken as UTC."""
    if value is not None and value.tzinfo is None:
        return value.replace(tzinfo=timezone.utc)
    return value


def _without_nul(value: object) -> object:
    """[value] without NUL characters, however deep in dicts and lists:
    PostgreSQL's text can't hold them."""
    if isinstance(value, str):
        return value.replace("\0", "") if "\0" in value else value
    if isinstance(value, dict):
        return {_without_nul(k): _without_nul(v) for k, v in value.items()}
    if isinstance(value, list):
        return [_without_nul(v) for v in value]
    return value


NoNul = BeforeValidator(_without_nul)

# A number that may also be "NaN", "Infinity" or "-Infinity".
JsonFloat = Annotated[float, BeforeValidator(decode_float)]
Time = Annotated[Optional[datetime], AfterValidator(_aware)]
Name = Annotated[str, NoNul, Field(min_length=1, max_length=200)]

RUN_ID_PATTERN = r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"


def _distinct(tags: list[str]) -> list[str]:
    """Each tag once (ignoring case), in the order given."""
    seen: set[str] = set()
    kept = []
    for tag in tags:
        if tag.casefold() not in seen:
            seen.add(tag.casefold())
            kept.append(tag)
    return kept


Tag = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=40)]
Tags = Annotated[list[Tag], Field(max_length=20), AfterValidator(_distinct)]
Notes = Annotated[str, Field(max_length=10_000)]


def _small(value: Optional[dict]) -> Optional[dict]:
    if value is not None and len(json.dumps(value)) > 20_000:
        raise ValueError("at most 20,000 characters of JSON")
    return value


SystemInfo = Annotated[Optional[dict], AfterValidator(_small)]

HYPERPARAMETERS_KEPT = 1000
HYPERPARAMETER_KEY_MAX = 200
HYPERPARAMETER_VALUE_MAX = 10_000
ARCHITECTURE_MAX = 2_000_000  # Characters of JSON: a very large model's tree.


def _clip_hyperparameters(value: dict[str, str]) -> dict[str, str]:
    """At most HYPERPARAMETERS_KEPT entries, each cut to its limits: cut
    rather than refused, so a big config doesn't cost the run."""
    clipped = {}
    for key, text in value.items():
        if len(clipped) >= HYPERPARAMETERS_KEPT:
            break
        if len(text) > HYPERPARAMETER_VALUE_MAX:
            text = text[:HYPERPARAMETER_VALUE_MAX] + " …"
        clipped.setdefault(key[:HYPERPARAMETER_KEY_MAX], text)
    return clipped


def _bounded_architecture(value: Optional[dict]) -> Optional[dict]:
    """None (no diagram) for a tree too large to keep."""
    if value is not None and len(json.dumps(value)) > ARCHITECTURE_MAX:
        return None
    return value


Hyperparameters = Annotated[dict[str, str], AfterValidator(_clip_hyperparameters)]
Architecture = Annotated[Optional[dict], AfterValidator(_bounded_architecture)]


class _In(BaseModel):
    model_config = ConfigDict(extra="ignore")


class _Text(_In):
    """A body that is mostly text (a run's description, a note, a card):
    cleaned whole. Events, which come by the thousand, are cleaned where a
    script's own text goes ([NoNul])."""

    @model_validator(mode="before")
    @classmethod
    def _clean(cls, data: object) -> object:
        return _without_nul(data)


class SimulationIn(_In):
    """What makes a run a simulation (see the logger's _simulation.py)."""

    # The simulated time it runs to (progress, time left).
    tEnd: Optional[Annotated[float, Field(gt=0, allow_inf_nan=False)]] = None
    # Drawn on the chart of a value named "cfl".
    cflLimit: Optional[Annotated[float, Field(gt=0, allow_inf_nan=False)]] = None
    # The value drawn on its card in the list.
    monitor: Optional[Name] = None


DatasetId = Annotated[str, StringConstraints(pattern=RUN_ID_PATTERN)]


class RunIn(_Text):
    """A run's description, sent by the logger when the run starts."""

    name: Name
    project: str = Field(default="", max_length=200)
    host: str = Field(default="", max_length=200)
    startedAt: Time = None
    totalSteps: int = Field(default=0, ge=0)
    totalEpochs: int = Field(default=0, ge=0)
    hyperparameters: Hyperparameters = Field(default_factory=dict)
    architecture: Architecture = None
    # Only used when the run is created: after that, they're edited in the app.
    tags: Tags = Field(default_factory=list)
    notes: Notes = ""
    # The machine, GPUs, software and Slurm job (see the logger's _system.py).
    system: SystemInfo = None
    # Set for a simulation (e.g. a PDE solve) rather than a training run.
    simulation: Optional[SimulationIn] = None
    # The datasets it trains or is evaluated on (their ids); None leaves
    # them as they are (an older logger).
    datasets: Optional[list[DatasetId]] = Field(default=None, max_length=20)
    # A Slurm job still waiting in the queue (`soliton sbatch`): its system
    # describes the job (startedAt is when it was submitted).
    queued: bool = False
    # Only update the run if it exists (`soliton queue` refreshing a queued
    # job): a job that has started since may have replaced it.
    updateOnly: bool = False


class RunNotesIn(_Text):
    """An edit from the app: what is left out stays as it is."""

    tags: Optional[Tags] = None
    notes: Optional[Notes] = None


DELETE_RUNS_MAX = 10_000  # Runs one bulk delete may name.


class DeleteRunsIn(_In):
    """The app's "Delete old runs": the runs it showed, by id."""

    runIds: Annotated[list[DatasetId], Field(min_length=1, max_length=DELETE_RUNS_MAX)]


class MetricsEvent(_In):
    type: Literal["metrics"]
    step: int = Field(ge=0)
    epoch: Optional[int] = Field(default=None, ge=0)
    time: Time = None
    values: dict[Name, JsonFloat] = Field(max_length=1000)


class HistogramIn(_In):
    min: JsonFloat
    max: JsonFloat
    counts: list[int] = Field(max_length=1000)
    zeroCount: int = Field(default=0, ge=0)


class LayerIn(_In):
    layerName: Name
    activationMean: JsonFloat
    activationStd: JsonFloat
    # None for a layer without gradients (e.g. frozen).
    gradNorm: Optional[JsonFloat] = None
    deadFraction: JsonFloat
    activationHistogram: HistogramIn


class LayersEvent(_In):
    type: Literal["layers"]
    step: int = Field(ge=0)
    time: Time = None
    layers: list[LayerIn] = Field(max_length=1000)


FloatList = Annotated[list[JsonFloat], Field(max_length=1000)]


class SpectrumIn(_In):
    k: FloatList
    prediction: FloatList
    target: Optional[FloatList] = None


FIELD_MAX_SIZE = 512  # Points per axis.
FIELD_MAX_POINTS = 1 << 24  # Values per array, all frames together (~43 MB of JSON).
FIELD_MAX_FRAMES = 256
FieldStat = Annotated[str, StringConstraints(max_length=40)]
Axis = Annotated[int, Field(ge=1, le=FIELD_MAX_SIZE)]


class FieldEvent(_In):
    """A snapshot of a predicted field and its target (see the logger's
    _fields.py): base64 16-bit codes between [min] and [max], frame after
    frame, each frame row by row. [kind] "layer" is a layer's output inside
    the model (named "layers/<layer>"), with no target."""

    type: Literal["field"]
    step: int = Field(ge=0)
    epoch: Optional[int] = Field(default=None, ge=0)
    time: Time = None
    name: Name
    # "worst": one of a validation set's worst samples ("worst/<name>/<rank>");
    # "weights": a layer's learned Fourier weights ("weights/<param>").
    kind: Literal["output", "layer", "worst", "weights"] = "output"
    shape: list[Axis] = Field(min_length=1, max_length=3)
    originalShape: Optional[list[Annotated[int, Field(ge=1)]]] = Field(default=None, max_length=3)
    frames: int = Field(default=1, ge=1, le=FIELD_MAX_FRAMES)
    times: Optional[list[JsonFloat]] = Field(default=None, max_length=FIELD_MAX_FRAMES)
    min: JsonFloat
    max: JsonFloat
    prediction: str = Field(max_length=FIELD_MAX_POINTS * 3)
    target: Optional[str] = Field(default=None, max_length=FIELD_MAX_POINTS * 3)
    stats: dict[FieldStat, JsonFloat] = Field(default_factory=dict, max_length=20)
    # Per frame of a rollout, e.g. {"relL2": [0.01, 0.02, ...]}.
    frameStats: dict[FieldStat, list[JsonFloat]] = Field(default_factory=dict, max_length=10)
    layer: Optional[str] = Field(default=None, max_length=200)
    position: Optional[int] = Field(default=None, ge=0)  # The layer's order in the model.
    reduction: Optional[str] = Field(default=None, max_length=100)  # E.g. "mean of 32 channels".
    layerShape: Optional[list[Annotated[int, Field(ge=1)]]] = Field(default=None, max_length=8)
    # A worst sample: its index in the validation set, and which field it is of.
    sample: Optional[int] = Field(default=None, ge=0)
    worstOf: Optional[str] = Field(default=None, max_length=200)
    # The domain: (start, end) per axis, and the axes' names.
    extent: Optional[list[Annotated[list[JsonFloat], Field(min_length=2, max_length=2)]]] = Field(
        default=None, max_length=3
    )
    axes: Optional[list[Annotated[str, StringConstraints(max_length=20)]]] = Field(
        default=None, max_length=3
    )
    # Radial energy spectrum of the (last frame of the) prediction and target.
    spectrum: Optional[SpectrumIn] = None

    @model_validator(mode="after")
    def _sizes_match(self) -> "FieldEvent":
        points = self.frames * math.prod(self.shape)
        if points > FIELD_MAX_POINTS:
            raise ValueError(f"at most {FIELD_MAX_POINTS} values per snapshot, not {points}")
        if self.times is not None and len(self.times) != self.frames:
            raise ValueError(f"{len(self.times)} times for {self.frames} frames")
        for key, values in self.frameStats.items():
            if len(values) != self.frames:
                raise ValueError(f"frameStats.{key} has {len(values)} values for {self.frames} frames")
        if self.kind == "layer" and self.layer is None:
            raise ValueError("a layer snapshot needs its layer")
        for label, values in (("extent", self.extent), ("axes", self.axes)):
            if values is not None and len(values) != len(self.shape):
                raise ValueError(f"{label} needs one entry per axis ({len(self.shape)})")
        for label, data in (("prediction", self.prediction), ("target", self.target)):
            if data is None:
                continue
            try:
                size = len(base64.b64decode(data, validate=True))
            except (binascii.Error, ValueError):
                raise ValueError(f"{label} is not base64") from None
            if size != 2 * points:
                raise ValueError(
                    f"{label} has {size} bytes, but {self.frames} frame(s) of shape "
                    f"{self.shape} need {2 * points}"
                )
        return self


class HistogramOut(_In):
    edges: FloatList
    counts: list[Annotated[int, Field(ge=0)]] = Field(max_length=1000)


class WorstSample(_In):
    rank: int = Field(ge=1)
    sample: int = Field(ge=0)
    relL2: JsonFloat


class EvalEvent(_In):
    """A whole validation set: the error of every sample, summarized."""

    type: Literal["eval"]
    step: int = Field(ge=0)
    epoch: Optional[int] = Field(default=None, ge=0)
    time: Time = None
    name: Name
    count: int = Field(ge=1)
    stats: dict[FieldStat, JsonFloat] = Field(default_factory=dict, max_length=20)
    histogram: Optional[HistogramOut] = None
    worst: list[WorstSample] = Field(default_factory=list, max_length=20)


class CurveEvent(_In):
    """A curve measured at one step: e.g. error against resolution."""

    type: Literal["curve"]
    step: int = Field(ge=0)
    epoch: Optional[int] = Field(default=None, ge=0)
    time: Time = None
    name: Name
    x: FloatList
    y: FloatList
    xLabel: str = Field(default="", max_length=60)
    yLabel: str = Field(default="", max_length=60)
    trainRange: Optional[Annotated[list[JsonFloat], Field(min_length=2, max_length=2)]] = None

    @model_validator(mode="after")
    def _same_length(self) -> "CurveEvent":
        if len(self.x) != len(self.y) or not self.x:
            raise ValueError("x and y need the same, non-zero number of values")
        return self


PREVIEW_MAX_SIZE = 96  # Points per axis of a dataset's sample preview.
Label = Annotated[str, StringConstraints(max_length=200)]


class DatasetVariableIn(_In):
    """A variable in a dataset, e.g. the vorticity "w", with its range."""

    name: Name
    description: Label = ""
    unit: Annotated[str, StringConstraints(max_length=40)] = ""
    shape: Optional[list[Annotated[int, Field(ge=0)]]] = Field(default=None, max_length=8)
    dtype: Annotated[str, StringConstraints(max_length=40)] = ""
    min: Optional[JsonFloat] = None
    max: Optional[JsonFloat] = None
    mean: Optional[JsonFloat] = None
    std: Optional[JsonFloat] = None


class DatasetPreviewIn(_In):
    """One sample, small: a 1D or 2D array of 16-bit codes between [min]
    and [max], as field snapshots are sent (see FieldEvent)."""

    name: Name
    shape: list[Annotated[int, Field(ge=1, le=PREVIEW_MAX_SIZE)]] = Field(min_length=1, max_length=2)
    min: JsonFloat
    max: JsonFloat
    data: str = Field(max_length=PREVIEW_MAX_SIZE * PREVIEW_MAX_SIZE * 3)

    @model_validator(mode="after")
    def _size_matches(self) -> "DatasetPreviewIn":
        try:
            size = len(base64.b64decode(self.data, validate=True))
        except (binascii.Error, ValueError):
            raise ValueError("data is not base64") from None
        if size != 2 * math.prod(self.shape):
            raise ValueError(f"data has {size} bytes, but shape {self.shape} needs "
                             f"{2 * math.prod(self.shape)}")
        return self


class DatasetIn(_Text):
    """What a dataset is and where it lives (the data itself stays where
    it is): sent by the logger's register_dataset or `soliton data`."""

    name: Name
    version: Annotated[str, StringConstraints(max_length=60)] = ""
    description: Annotated[str, StringConstraints(max_length=2000)] = ""
    samples: Optional[int] = Field(default=None, ge=0)
    # E.g. {"train": 8000, "val": 1000, "test": 1000}.
    splits: dict[Annotated[str, StringConstraints(min_length=1, max_length=40)],
                 Annotated[int, Field(ge=0)]] = Field(default_factory=dict, max_length=10)
    sampleShape: Optional[list[Annotated[int, Field(ge=0)]]] = Field(default=None, max_length=8)
    sizeBytes: Optional[int] = Field(default=None, ge=0)
    files: Optional[int] = Field(default=None, ge=0)
    format: Annotated[str, StringConstraints(max_length=40)] = ""
    # Where it is, e.g. "/scratch/users/me/ns2d/v3.h5", on [host] ("Sherlock").
    location: Annotated[str, StringConstraints(max_length=1000)] = ""
    host: Label = ""
    # How it was obtained, e.g. "Simulated", "Experiment", "FNO benchmark".
    source: Label = ""
    # Changes when the files do (their names, sizes and dates).
    fingerprint: Annotated[str, StringConstraints(max_length=100)] = ""
    # The machine it was made on, as a run's system (see _system.py).
    system: SystemInfo = None
    # The run or simulation that made it.
    madeBy: Optional[DatasetId] = None
    variables: list[DatasetVariableIn] = Field(default_factory=list, max_length=50)
    previews: list[DatasetPreviewIn] = Field(default_factory=list, max_length=8)


class StatusEvent(_In):
    type: Literal["status"]
    status: Literal["finished", "crashed"]
    message: Annotated[Optional[str], NoNul] = Field(default=None, max_length=2000)
    time: Time = None
    # A simulation that crashed because a value turned NaN or infinite.
    diverged: bool = False
    # False: no alert or push (e.g. a queued job you cancelled yourself).
    notify: bool = True


IMAGE_MAX_BYTES = 8 * 1024 * 1024  # Per image, decoded.
IMAGE_MAX_SIDE = 8192
_IMAGE_MAGIC = {"png": b"\x89PNG\r\n\x1a\n", "jpeg": b"\xff\xd8\xff"}


class ImageEvent(_In):
    """A picture the script drew (`run.log_image`): a PNG or JPEG file,
    base64, shown as it is in the app."""

    type: Literal["image"]
    step: int = Field(ge=0)
    epoch: Optional[int] = Field(default=None, ge=0)
    time: Time = None
    name: Name
    format: Literal["png", "jpeg"]
    width: int = Field(ge=0, le=IMAGE_MAX_SIDE)
    height: int = Field(ge=0, le=IMAGE_MAX_SIDE)
    caption: Annotated[Optional[str], NoNul] = Field(default=None, max_length=500)
    data: str = Field(min_length=4, max_length=IMAGE_MAX_BYTES * 4 // 3 + 4)

    @model_validator(mode="after")
    def _is_that_image(self) -> "ImageEvent":
        try:
            data = base64.b64decode(self.data, validate=True)
        except (binascii.Error, ValueError):
            raise ValueError("data is not base64") from None
        if not data.startswith(_IMAGE_MAGIC[self.format]):
            raise ValueError(f"data is not a {self.format.upper()} file")
        # The size the file itself gives, which is what the app decodes: a
        # small, very compressible file can say 60000 x 60000, and the app
        # would run out of memory drawing it. The width and height sent with
        # it are only a claim.
        width, height = image_size(data, self.format)
        if width > IMAGE_MAX_SIDE or height > IMAGE_MAX_SIDE:
            raise ValueError(f"the image is {width} x {height}: at most {IMAGE_MAX_SIDE} "
                             "pixels a side")
        if not (width and height):
            # No size found (a JPEG without a frame header), or a zero one
            # (a JPEG may leave its height to later): the limit above can't
            # be checked, so it isn't taken.
            raise ValueError(f"data is not a {self.format.upper()} file with a size")
        self.width, self.height = width, height
        return self


_JPEG_FRAMES = frozenset({0xC0, 0xC1, 0xC2, 0xC3, 0xC5, 0xC6, 0xC7, 0xC9, 0xCA, 0xCB, 0xCD,
                          0xCE, 0xCF})


def image_size(data: bytes, format: str) -> tuple[int, int]:
    """(width, height) from a PNG's or JPEG's own header; (0, 0) if it has
    none (a JPEG without a frame header can't be drawn at all)."""
    if format == "png":
        if len(data) < 24 or data[12:16] != b"IHDR":
            return 0, 0
        return int.from_bytes(data[16:20], "big"), int.from_bytes(data[20:24], "big")
    i = 2
    while i + 9 < len(data):
        if data[i] != 0xFF:
            i += 1
            continue
        marker = data[i + 1]
        if marker in (0xD8, 0x01, 0xFF) or 0xD0 <= marker <= 0xD7:
            i += 1 if marker == 0xFF else 2
            continue
        if marker in _JPEG_FRAMES:
            return (int.from_bytes(data[i + 7:i + 9], "big"),
                    int.from_bytes(data[i + 5:i + 7], "big"))
        i += 2 + int.from_bytes(data[i + 2:i + 4], "big")
    return 0, 0


class HealthEvent(_In):
    """A problem the logger saw in training (once per kind and job): the
    loss turned NaN or infinite ("nan"), climbed back up ("divergence"), or
    the gradient norm blew up ("gradient")."""

    type: Literal["health"]
    kind: Literal["nan", "divergence", "gradient"]
    step: int = Field(ge=0)
    message: Annotated[str, NoNul] = Field(min_length=1, max_length=500)
    time: Time = None


OUTPUT_KEPT = 1000  # Lines of a run's output the server keeps (the latest).
OutputLine = Annotated[str, NoNul, StringConstraints(max_length=2000)]


class OutputEvent(_In):
    """Lines the script printed, numbered from [start] in the whole output,
    so a batch sent twice replaces itself."""

    type: Literal["output"]
    start: int = Field(ge=0)
    time: Time = None
    lines: list[OutputLine] = Field(max_length=OUTPUT_KEPT)


Event = Annotated[
    Union[MetricsEvent, LayersEvent, FieldEvent, EvalEvent, CurveEvent, StatusEvent, OutputEvent,
          HealthEvent, ImageEvent],
    Field(discriminator="type"),
]


class EventsIn(_In):
    events: list[Event] = Field(max_length=5000)


# The board ---------------------------------------------------------------

BoardColumn = Literal["ideas", "todo", "running", "done"]


class BoardChecklistItemIn(_In):
    text: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=300)]
    done: bool = False


class BoardLinkIn(_In):
    """Something a card points at: a run (or simulation) or a dataset, by
    its id on [server]: the address of the server it is on, or empty for
    the server the card is on."""

    kind: Literal["run", "dataset"]
    id: Annotated[str, StringConstraints(pattern=RUN_ID_PATTERN)]
    server: Annotated[str, StringConstraints(max_length=500)] = ""


class BoardCardIn(_Text):
    """A card on the app's to-do board, as the app saves it (whole)."""

    title: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=200)]
    project: Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)] = ""
    column: BoardColumn = "todo"
    position: float = Field(default=0, allow_inf_nan=False)
    notes: Notes = ""
    checklist: list[BoardChecklistItemIn] = Field(default_factory=list, max_length=100)
    links: list[BoardLinkIn] = Field(default_factory=list, max_length=50)
    # Runs with this tag belong to the card without being linked one by one.
    tag: Optional[Tag] = None
    # A day, "2026-11-18".
    due: Optional[Annotated[str, StringConstraints(pattern=r"^\d{4}-\d{2}-\d{2}$")]] = None
    # The agent token whose agent works on it (Settings → Agents), or None.
    assignee: Optional[Annotated[str, StringConstraints(pattern=r"^[A-Za-z0-9_-]{1,32}$")]] = None


class BoardCardPatch(_Text):
    """An agent's change to a card: only what is given changes. [note] is
    added to the card's notes (with who wrote it), never replacing them;
    [check] ticks (or unticks) checklist items by their text; [addLinks]
    links runs or datasets."""

    title: Optional[Annotated[str, StringConstraints(strip_whitespace=True, min_length=1,
                                                     max_length=200)]] = None
    column: Optional[BoardColumn] = None
    note: Optional[Annotated[str, StringConstraints(strip_whitespace=True, min_length=1,
                                                    max_length=2000)]] = None
    addChecklist: list[Annotated[str, StringConstraints(strip_whitespace=True, min_length=1,
                                                         max_length=300)]] = Field(
        default_factory=list, max_length=20)
    check: dict[Annotated[str, StringConstraints(max_length=300)], bool] = Field(
        default_factory=dict, max_length=100)
    addLinks: list[BoardLinkIn] = Field(default_factory=list, max_length=20)


# Agents ------------------------------------------------------------------

AgentProvider = Annotated[str, StringConstraints(strip_whitespace=True, max_length=40)]
AgentProject = Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)]


class RotateTokenIn(_In):
    """New main token (the app's Settings → Advanced security)."""

    # Also revoke every agent token and the job token: whoever had the old
    # main token could have made some of their own.
    revokeOthers: bool = False


class AgentTokenIn(_Text):
    """A token for one agent (the app's Settings → Agents)."""

    name: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=100)]
    provider: AgentProvider = ""
    project: AgentProject = ""
    # "read": read runs, data and the board. "agent": also write notes on
    # runs, update board cards and suggest runs (never delete anything).
    access: Literal["read", "agent"] = "read"


class AgentNoteIn(_Text):
    """A note an agent writes on a run, e.g. what it found."""

    text: Annotated[str, StringConstraints(strip_whitespace=True, min_length=1, max_length=4000)]


SettingName = Annotated[str, StringConstraints(min_length=1, max_length=200)]
SettingValue = Annotated[str, StringConstraints(max_length=1000)]


class SuggestionIn(_Text):
    """A run an agent suggests trying: [parent]'s settings with [changes]
    (setting → new value; "" removes it), and why."""

    project: Annotated[str, StringConstraints(strip_whitespace=True, max_length=200)] = ""
    parent: Optional[Annotated[str, StringConstraints(pattern=RUN_ID_PATTERN)]] = None
    changes: dict[SettingName, SettingValue] = Field(min_length=1, max_length=50)
    reason: Annotated[str, StringConstraints(strip_whitespace=True, max_length=2000)] = ""


class SuggestionUpdate(_In):
    """The person's answer from the app: send it to an agent (a card in To
    do, assigned to [assignee], default the agent that suggested it) or
    dismiss it."""

    status: Literal["accepted", "dismissed"]
    assignee: Optional[Annotated[str, StringConstraints(pattern=r"^[A-Za-z0-9_-]{1,32}$")]] = None


class SimilarIn(_In):
    """Settings to find the closest earlier runs to (before launching)."""

    config: dict[SettingName, SettingValue] = Field(max_length=HYPERPARAMETERS_KEPT)
    project: Optional[Annotated[str, StringConstraints(max_length=200)]] = None
    limit: int = Field(default=5, ge=1, le=50)
