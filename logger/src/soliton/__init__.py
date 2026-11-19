"""Soliton training logger.

    import soliton

    run = soliton.init("resnet50-cifar", project="image-classification",
                         config=vars(args), train_samples=train_set,
                         val_samples=val_set, loss=criterion,
                         total_steps=50_000, total_epochs=100)
    run.watch(model, every=100)          # per-layer statistics, network diagram
    for step, (x, y) in enumerate(batches):
        loss = criterion(model(x), y)
        loss.backward()
        run.log({"train/loss": loss}, step=step, epoch=epoch)
        optimizer.step(); optimizer.zero_grad()
    run.finish()

Simulations (a PDE solve, any computation stepping through time) are
monitored the same way:

    sim = soliton.simulate("kelvin-helmholtz", t_end=10,
                             setup={"equation": "Navier-Stokes 2D", "Re": 1e4})
    while t < 10:
        ...
        sim.log({"energy": E, "cfl": cfl}, t=t, dt=dt)
    sim.finish()

The server and token come from SOLITON_SERVER and SOLITON_TOKEN. Without
a server, runs are saved locally (offline) and uploaded later with
`soliton sync`.

Afterwards, read runs back for your own analysis and figures (with the
server's main token):

    runs = soliton.runs(project="image-classification", tags=["final"])
    curve = runs[0].metric("val/accuracy")       # every point
    runs.table(["val/accuracy"]).to_pandas()      # one row per run

See logger/README.md.
"""

from __future__ import annotations

from typing import Any, Iterable, Mapping, Optional

import os

from ._datasets import Dataset
from ._datasets import describe as _describe_dataset
from ._datasets import upload as _upload_dataset
from ._read import Curve, Runs, StoredRun, Summary, Table, get_run, runs
from ._run import Run
from ._simulation import Diverged, Simulation

__all__ = ["Curve", "Dataset", "Diverged", "Run", "Runs", "Simulation", "StoredRun", "Summary",
           "Table", "get_run", "init", "register_dataset", "runs", "simulate"]
__version__ = "0.1.0"


def init(
    name: str,
    *,
    project: str = "",
    config: Optional[Mapping[str, Any]] = None,
    train_samples: Any = None,
    val_samples: Any = None,
    loss: Any = None,
    pde: Optional[Mapping[str, Any]] = None,
    parameters: Optional[int] = None,
    datasets: Optional[Iterable[Any]] = None,
    tags: Optional[Iterable[str]] = None,
    notes: str = "",
    system_metrics: bool = True,
    system_interval: float = 15,
    capture_output: Optional[bool] = None,
    capture_code: Optional[bool] = None,
    price_per_hour: Optional[float] = None,
    stop_on_divergence: bool = False,
    total_steps: int = 0,
    total_epochs: int = 0,
    host: Optional[str] = None,
    id: Optional[str] = None,
    server: Optional[str] = None,
    token: Optional[str] = None,
    mode: Optional[str] = None,
    dir: Optional[str] = None,
) -> Run:
    """Starts a run.

    name, project: shown in the app. config: hyperparameters (a dict, nested
    dicts and argparse namespaces work). train_samples, val_samples: how many
    samples are trained and validated on: a number, a dataset or a DataLoader
    (its dataset is counted). loss: the loss, e.g. the criterion module
    ("CrossEntropyLoss(label_smoothing=0.1)"), a function or a string.
    These three are listed first among the hyperparameters, then pde: what
    is solved, e.g. {"equation": "Navier-Stokes 2D", "viscosity": 1e-3,
    "resolution": "64 x 64"} (the app can group runs by PDE). parameters:
    how many parameters the model has, for a model the logger can't read
    (JAX, a solver's own code); a PyTorch model is read with
    run.watch(model) or run.describe_model(model) instead. datasets:
    what it trains on, so the app lists it under each dataset: Datasets from
    register_dataset(), dataset ids, or paths (registered on the way). tags, notes:
    to organise runs in the app (e.g. tags=["baseline"]); they only set the
    starting values, which are then edited in the app. system_metrics:
    sample GPU, memory and CPU usage every system_interval seconds (the
    machine, GPUs and Slurm job are recorded either way). capture_output:
    send the last lines the script prints (its output and errors, with the
    traceback if it crashes) to show with the run; default on, off with
    SOLITON_CAPTURE_OUTPUT=0. capture_code: record what it takes to run it
    again (the git commit and uncommitted files, the command line, the Slurm
    job script, the Python packages), shown on the run's System tab; secrets
    are hidden, and diffs never sent; default on, off with
    SOLITON_CAPTURE_CODE=0. price_per_hour:
    what the machine costs in US dollars per hour, for the app's cost
    estimate (default SOLITON_PRICE_PER_HOUR, else the app assumes a
    typical cloud price for the GPUs; 0 hides the estimate).
    Training health: the run is watched for a loss turning NaN or infinite,
    a training loss climbing back up, and a gradient norm (a metric named
    like "optim/grad_norm") blowing up; each is printed, shown on the run
    and sent as an alert, once (off with SOLITON_HEALTH=0).
    stop_on_divergence: when a loss turns NaN or infinite, also end the run
    as crashed and raise `soliton.Diverged`, to stop the script (save
    nothing more); default False: only warn. total_steps,
    total_epochs: for the progress bar and time estimate. host: where it runs (default: detected,
    e.g. "Sherlock"). id: reuse an id to continue a run (default: new).
    server, token: default SOLITON_SERVER, SOLITON_TOKEN. mode: "online"
    (upload while training), "offline" (save only) or "disabled"; default
    SOLITON_MODE, else online if a server is set. dir: where runs are saved
    (default SOLITON_DIR, else ./soliton-runs).
    """
    return Run(
        name,
        project=project,
        config=config,
        train_samples=train_samples,
        val_samples=val_samples,
        loss=loss,
        pde=pde,
        parameters=parameters,
        datasets=datasets,
        tags=tags,
        notes=notes,
        system_metrics=system_metrics,
        system_interval=system_interval,
        capture_output=capture_output,
        capture_code=capture_code,
        price_per_hour=price_per_hour,
        stop_on_divergence=stop_on_divergence,
        total_steps=total_steps,
        total_epochs=total_epochs,
        host=host,
        id=id,
        server=server,
        token=token,
        mode=mode,
        dir=dir,
    )


def simulate(
    name: str,
    *,
    project: str = "",
    setup: Optional[Mapping[str, Any]] = None,
    t_end: Optional[float] = None,
    max_iterations: int = 0,
    monitor: Optional[str] = None,
    cfl_limit: Optional[float] = None,
    stop_on_divergence: bool = False,
    tags: Optional[Iterable[str]] = None,
    notes: str = "",
    system_metrics: bool = True,
    system_interval: float = 15,
    capture_output: Optional[bool] = None,
    capture_code: Optional[bool] = None,
    price_per_hour: Optional[float] = None,
    host: Optional[str] = None,
    id: Optional[str] = None,
    server: Optional[str] = None,
    token: Optional[str] = None,
    mode: Optional[str] = None,
    dir: Optional[str] = None,
) -> Simulation:
    """Starts monitoring a simulation, e.g. a PDE solve. It shows in the
    app's Compute section.

    setup: how it is set up, shown like hyperparameters: equation, method,
    grid, parameters, boundary and initial conditions (a dict, nested is
    fine). t_end: the simulated time it runs to, for the progress bar and
    the time left; for a steady solve, max_iterations instead. monitor: the
    logged value drawn on its card in the list, e.g. "energy". cfl_limit:
    drawn on the chart of a value named "cfl". The first NaN or infinity
    logged (a value or a field) ends it as diverged; stop_on_divergence
    also raises `soliton.Diverged` then, to stop the simulation itself.
    The other options are as for `init()`.
    """
    return Simulation(
        name,
        project=project,
        setup=setup,
        t_end=t_end,
        max_iterations=max_iterations,
        monitor=monitor,
        cfl_limit=cfl_limit,
        stop_on_divergence=stop_on_divergence,
        tags=tags,
        notes=notes,
        system_metrics=system_metrics,
        system_interval=system_interval,
        capture_output=capture_output,
        capture_code=capture_code,
        price_per_hour=price_per_hour,
        host=host,
        id=id,
        server=server,
        token=token,
        mode=mode,
        dir=dir,
    )


def register_dataset(
    path: Optional[Any] = None,
    *,
    name: Optional[str] = None,
    version: str = "",
    description: str = "",
    source: str = "",
    samples: Optional[int] = None,
    splits: Optional[Mapping[str, int]] = None,
    sample_shape: Optional[Iterable[int]] = None,
    variables: Optional[Iterable[Mapping[str, Any]]] = None,
    previews: Optional[Iterable[Any]] = None,
    made_by: Optional[str] = None,
    host: Optional[str] = None,
    server: Optional[str] = None,
    token: Optional[str] = None,
    dir: Optional[str] = None,
) -> Dataset:
    """Tells the server about a dataset, so the app's Data section lists it:
    its size, where it is, what is in it, and (as runs name it in
    `init(datasets=...)`) which models were trained on it. The data itself
    is not uploaded.

    path: a file or folder to describe (its size, files, format, a
    fingerprint, and for NumPy, HDF5, NetCDF, MAT or Zarr files its arrays,
    their ranges over the first samples, and a few sample previews). name
    (default: the file's name) and version make its id, e.g.
    "ns2d-vorticity-v3". source: how it was obtained, e.g. "Simulated",
    "Experiment", "FNO benchmark". splits: e.g. {"train": 8000, "val":
    1000}. samples, sample_shape, variables ([{"name": "w", "description":
    "vorticity", "unit": "1/s"}]) and previews (arrays, one per sample) add
    to or replace what is read. made_by: the id of the run or simulation that
    made it (or use `run.register_dataset`). Without a server (or if it's
    unreachable), it is saved to dir/datasets for `soliton sync`.
    """
    dataset = _describe_dataset(
        path, name=name, version=version, description=description, source=source,
        samples=samples, splits=splits, sample_shape=sample_shape, variables=variables,
        previews=previews, made_by=made_by, host=host,
    )
    _upload_dataset(dataset, server or os.environ.get("SOLITON_SERVER"),
                    token or os.environ.get("SOLITON_TOKEN"), dir)
    return dataset
