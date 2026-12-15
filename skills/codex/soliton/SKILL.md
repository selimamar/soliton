---
name: soliton
description: Add Soliton monitoring to computations so they can be followed live in the Soliton app, read monitored runs back for analysis, debug monitored runs, and work through Soliton board cards assigned to you. Use when writing, editing, wrapping or submitting a training script, a simulation or solver run, or a job script (Slurm/Sherlock, Modal, cloud, local), even if Soliton isn't mentioned, and when analysing or plotting runs that are on a Soliton server. Not for unrelated code.
---

# Soliton monitoring

Soliton shows training runs and simulations live in its app (phone,
computer, browser). A computation appears only if it reports through the
`soliton` Python logger. When you write, change or submit a computation,
add that reporting in the way that fits it, without changing what it
computes.

## Rules

1. Never write the server token anywhere: not in code, job scripts,
   configs, logs or your replies. Server and token come from the
   environment (`SOLITON_SERVER`, `SOLITON_TOKEN`), set by the user. If
   they're missing, the logger saves the run locally (offline): that's
   fine, don't work around it. `SOLITON_TOKEN` may be a job token that can
   add runs but not read them (403 on reads): fine too; never ask for the
   main token to get around it. If a cluster has no `~/.soliton_env`, have
   the user run `python3 -m soliton setup --server <address>` in their own
   terminal and paste the token at its hidden prompt, never in the chat
   (see references/where-it-runs.md). A "redirects to" error means the
   logger refused to send the token elsewhere: use that address only if the
   user confirms it is their server. Three kinds of token: the **main** one
   is the user's (the app); the **job** one, in `~/.soliton_env`, only
   sends run data; an **agent** token, in `~/.soliton_agent_env`, is yours
   for reading runs and the board (and, with Agent access, notes, cards and
   suggested runs). An agent token can't send run data: never put it in
   `SOLITON_TOKEN` or a job script (references/agents.md). No secrets on
   the command line or in job scripts either: the logger records both (and
   the git commit) for rerunning
   from the app, hiding only values named like a token, password or key.
2. Don't change the science: same inputs, numerics and outputs. Don't catch
   exceptions to hide a crash. Don't replace NaN before logging it (the
   first NaN marks a simulation as diverged).
3. Keep logging cheap: scalars a few times per second at most, fields every
   few hundred steps; in fast GPU loops, log every 10–50 steps.
4. Don't log in to a cluster, submit jobs or contact a server unless the
   user asked for it. If the sandbox blocks network access (a check with
   `curl`, a copy with `rsync`), ask for approval; don't work around it.

## Steps

1. **Identify the kind of computation** and read the matching reference:

   | It is | Add | Reference |
   |---|---|---|
   | Training a model in Python | `soliton.init(...)`, `run.log(...)`, `run.watch(model)` | `references/recipes.md` |
   | A Python simulation or solver | `soliton.simulate(...)`, `sim.log(..., t=t)` | `references/recipes.md` |
   | Any other program (compiled solver, community code, MPI launch, shell pipeline) | launch it through `scripts/monitor_solver.py`, unchanged | `references/other-programs.md` |
   | Making or using a dataset | `soliton.register_dataset(path)` | `references/recipes.md` |
   | Analysing runs already monitored (figures, tables) | `soliton.runs(...)`, `run.metric(name)`, `runs.table(...)`, with the main token or an agent token | `references/recipes.md` |
   | Debugging a monitored run, checking whether settings ran already, board cards assigned to you | the `soliton` MCP tools (`run_bundle`, `similar_runs`, `list_cards`, ...) | `references/agents.md` |

   `run.watch(model)` also records the model's family (its class), which
   the app groups runs by and shows as an animal on its farm.
   `run.describe_model(model)` records the model (family, layers, parameter
   count) without hooks, when layer statistics aren't wanted; for a model
   that isn't PyTorch, pass `soliton.init(..., parameters=n_params)`.

   A sweep or job array is one run per task: parameters in the name and in
   `config`/`setup`, one `project`, a tag such as `sweep-<name>`. Across a
   project's runs, keep the `config` names the same and change the values:
   the app's Overview draws the runs as a family tree by which settings
   changed.

2. **Add the monitoring.** Name and describe every run so it can be found
   later. The name is its title in the app: the project first (or a short
   form of it, the same every time), then the main thing being tested and
   its value, such as `ns2d-gelu` against `ns2d-relu`, `ns2d-depth8`,
   `ns2d-modes64`, `kh-re1e4`. Never `test`, `run1` or a date alone; in a
   sweep, each name ends with the value that varies (the same for `soliton
   sbatch --name`). `project` is the study it belongs to, spelled the same
   every time, so related runs share a row and a family tree; `notes` says,
   in a sentence or two, the problem (for a neural operator, the PDE it
   learns and its setting; for a solver, the system and case) and the main
   thing being tested ("2D incompressible Navier-Stokes, Re 1000: does 64
   Fourier modes beat 32 at the same budget?"); `tags` mark what makes it
   special (`baseline`, `final`). Give the total (`total_steps`, `t_end`)
   when known, so the app shows progress and time left.
   Give each logged quantity a human-readable name that says what it
   measures, with units when they apply, such as "Validation velocity RMSE
   (m/s)" (the name is its title in the app). Keep the names the app knows
   as they are (`train/loss`, `val/loss`, `val/accuracy`, `optim/lr`,
   `optim/grad_norm`, `loss/<term>`, `val/rel_l2`, `perf/...`): they get
   their own charts and the training-health warnings. A curve's axes say
   theirs in `x_label` and `y_label`.

3. **Set up where it runs** (`references/where-it-runs.md`): the logger on
   `PYTHONPATH` or installed, `SOLITON_DIR` for the local copy, the
   server's environment. In Slurm job scripts: `#SBATCH --signal=B:TERM@60`
   and `exec python ...` when Python is the script's last command, so a
   time limit is reported, and `export SOLITON_AGENT=openai
   SOLITON_AGENT_PROJECT=<repository>` so the app shows which agent ran it
   (inside Codex's own shell it is recognised by itself). Submit with
   `soliton sbatch` (sbatch's options) so the job shows as Queued while it
   waits. Before launching, `similar_runs` (references/agents.md) shows
   whether the same settings ran already.

4. **Check it works**: `python3 -m soliton doctor <script> <job script>`
   reads them (runs nothing) and lists what the monitoring is missing, each
   with the fix; fix its warnings. Then a short version first (a few hundred steps, a
   coarse grid, a short time limit): the run is listed by the server
   (`curl -s -H "Authorization: Bearer $SOLITON_TOKEN" "$SOLITON_SERVER/api/runs"`;
   a 403 means a job token: check `$SOLITON_DIR/<run id>/upload.json`
   instead), or offline, `$SOLITON_DIR/<run id>/events.jsonl` grows and ends
   with a `"status"` record.

5. **Report back:** the run's name, where it reports (server or offline),
   and the app section it appears in (Runs, Compute or Data).

## Inputs and outputs

- Input: the computation (script, program or job) and where it will run.
- Output: the computation with monitoring added (or wrapped), its job
  script updated, a short test run, and a one-paragraph summary for the
  user.

## Resources

- `scripts/monitor_solver.py`: the wrapper for programs that aren't Python.
  `python3 scripts/monitor_solver.py --help` explains every option.
- `references/agents.md`: the `soliton mcp` tools (debugging runs, the
  board, notes, suggested runs) and setting them up.
- The Soliton repository has the full reference (`docs/for-agents.md`) and
  the logger's API (`logger/README.md`), for anything these files don't
  cover.
