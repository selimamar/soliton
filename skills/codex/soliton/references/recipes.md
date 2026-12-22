# Recipes: training, Python simulations, data

Code to add for each kind of Python computation. Read the part you need.

## Training (Python)

```python
import soliton

with soliton.init(
    "ns2d-modes64",                         # the project, then what this run tests
    project="ns2d",                         # the study; runs group by it
    config={"Optimizer": "AdamW", "Learning rate": 3e-4, "Batch size": 32, "Modes": 64},
    train_samples=train_set, val_samples=val_set,   # a number, a dataset or a DataLoader
    loss=criterion,                         # module, function or string
    total_steps=epochs * len(loader), total_epochs=epochs,   # progress and time left
    tags=["baseline"],
    notes="2D incompressible Navier-Stokes, Re 1000: does 64 Fourier modes beat 32 at the same budget?",
) as run:
    run.watch(model, every=100)             # PyTorch: layer statistics, network diagram
    # Or run.describe_model(model): the model and its parameter count only, no hooks.
    # Not PyTorch (JAX, ...): soliton.init(..., parameters=n_params) for the count.
    for epoch in range(epochs):
        for x, y in loader:
            loss = criterion(model(x), y)
            optimizer.zero_grad(); loss.backward()
            if step % 20 == 0:
                run.log({"train/loss": loss, "optim/lr": sched.get_last_lr()[0]},
                        step=step, epoch=epoch)
            optimizer.step(); step += 1
        run.log({"val/loss": val_loss, "val/accuracy": val_acc}, step=step)
        if run.should_stop():               # the app's Stop button
            save_checkpoint(model, optimizer, step, run.id)
            break
```

- **Names with their own charts:** `train/loss`, `val/loss`, `val/accuracy`,
  `optim/lr`, `optim/grad_norm` (what `clip_grad_norm_` returns); loss terms
  as `loss/<term>`; field errors as `val/rel_l2` and `val/rel_l2/<variable>`;
  `perf/inference_s`, `perf/solver_s`. Anything else shows under "Other
  metrics".
- **Training health** comes free from those names: the logger warns (in
  the app, with an alert) when a loss turns NaN, a training loss climbs back
  up, or `optim/grad_norm` blows up. So log the gradient norm when the
  script clips gradients. For long or costly runs, suggest
  `init(stop_on_divergence=True)`: a NaN loss then ends the run and raises
  `soliton.Diverged` (save nothing after it); don't add it unasked to a script
  that handles NaN itself (e.g. a gradient scaler).
- `step` is the global optimizer step: it never resets. Resuming from a
  checkpoint: save `run.id` in the checkpoint and pass `id=` to `init`.
  The app then shows the run's jobs (one per restart) and marks where each
  took over; submit the continuing job with `soliton sbatch --id <run id>`.
  Keep `SOLITON_DIR` the same for every job of a run: the run's key
  (`$SOLITON_DIR/<run id>/key`) is there, and with a job token a run only
  accepts updates carrying it (else set `SOLITON_RUN_KEY` to the file's
  contents).
- A script that ends itself on an error with `sys.exit(1)`: inside the
  `with` block the run is marked crashed; without `with`, the logger can't
  see the exit code and the run counts as finished, so call
  `run.finish("crashed", "why")` first.
- `run.should_stop()` turns `True` when the user presses Stop in the app:
  check it where the script can save a checkpoint (the end of an epoch, or
  every N steps) and leave the loop. Use the script's own checkpoint code;
  if it has none, just `break`. A script that never checks is ended as by
  scancel.
- Always give `total_steps` when it's known: without it there's no progress
  bar or time left.
- DDP: only rank 0 calls `init`, `watch` and `log`.
- Models that predict a field (neural operators, PDE surrogates): after each
  evaluation `run.log_field("u", pred[0, 0], target[0, 0], extent=..., axes=...)`,
  `run.log_eval("u", preds, targets)`, and `pde={...}` in `init`. See
  "Fields" and "Diagnostics" in `logger/README.md`.
- A plot the script already draws for itself (a phase portrait, a confusion
  matrix, generated samples): also `run.log_image("name", fig)` every few
  hundred steps (matplotlib figure, PIL image, array or PNG file), then
  `plt.close(fig)`. Use `matplotlib.use("Agg")` on a cluster. Not for
  curves over training: those are `run.log` metrics.

## A Python simulation

```python
sim = soliton.simulate(
    "kh-re1e4", project="kh", t_end=10.0,     # or max_iterations= for a steady solve
    setup={"equation": "Incompressible Navier-Stokes", "method": "Fourier spectral",
           "grid": "2048 x 2048", "Re": 1e4},
    monitor="enstrophy", cfl_limit=1.0)
with sim:
    while t < t_end:
        ...                                                   # the solver's own step
        if step % 50 == 0:
            sim.log({"energy": E, "enstrophy": Z, "cfl": cfl}, t=t, dt=dt)
        if step % 2000 == 0:
            sim.log_field("vorticity", w, extent=[(0, 1), (0, 1)], axes=["y", "x"])
```

Names containing "residual" or "error" are drawn on a log scale; a value
named `cfl` is drawn with `cfl_limit`. Conserved quantities (mass, energy)
show how far they drifted. Pass `stop_on_divergence=True` to stop the solver
at the first NaN (it raises `soliton.Diverged`).
`sim.should_stop()` is the app's Stop button, as for training: check it where
the solver can write a restart file, then leave the loop.

## Data

```python
ds = soliton.register_dataset(path, name="ns2d", version="v3", source="Simulated",
                              splits={"train": 8000, "val": 1000})
run = soliton.init(..., datasets=[ds])        # or a path
```

A run that writes data registers it with `run.register_dataset(path)` (or
`sim.`), so the app shows what made it. From a shell:
`python3 -m soliton data add PATH --version v1 --source Simulated`.

## Reading results back

Reading results back (analysis, figures, a results table, mean over seeds):
use `soliton.runs()` in Python on the user's machine, not the HTTP API by
hand and not screenshots of the app:

```python
import soliton                      # SOLITON_SERVER, and SOLITON_TOKEN = the main token

runs = soliton.runs(project="operator-learning", tags=["final"])   # newest first
for run in runs:
    curve = run.metric("val/rel_l2")                # every point logged, not thinned out
    plt.plot(curve.steps, curve.values, label=run.name)

table = runs.table(["val/rel_l2", "perf/inference_s"])   # one row per run
table.to_csv("results.csv")                              # or .to_pandas()
```

`run.config` holds the settings, `run.summary[name]` the first, final, min,
max and best of a metric, `soliton.get_run(id)` one run. A run with `thinned_at`
set was thinned out on the server (1,000 points per curve): say so if a
figure needs every point. It needs the main
token or an agent token (the job token alone raises a `PermissionError` that
says so): never put the main token in a job script or ask for any token in the chat. With nothing in
the environment, or the job token there, it reads with an agent token from
`~/.soliton_agent_env` (`soliton setup --agent`, see agents.md); without one,
ask the user to set it up or to run it where the main token is set.

Asked to back up the runs, use `soliton-server --backup <folder>` on the
server's machine (safe while the server runs, never overwrites a file), or
point the user to Settings → Storage → Download a backup; never `cp` the
live `soliton.db`, and keep the copy private (it holds everything logged).

Asked to free space on the server, point the user to Settings → Storage:
thin old runs (each curve keeps 1,000 points), or **Delete old runs** (the
oldest N, or those that ended before a date; simulations only if they
tick it; running and queued runs never go), then "Give back". Deleting
can't be undone: don't delete runs yourself (an agent token can't).
