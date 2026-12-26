# What the numbers mean

Every number Soliton shows, what it means and how it is worked out. Most
values are what your script logged; this page is about the ones the logger,
the server or the app compute for you. It is also an illustrated PDF,
[What the numbers mean](numbers-guide/what-the-numbers-mean.pdf), and
[Reading the numbers](numbers-guide/reading-the-numbers.pdf) is a longer
guide that says what to do about each value.

Three things hold everywhere:

- **No smoothing.** Curves show the logged values as they are. To keep
  charts light, long curves are thinned to a fixed number of points (1,000
  from the server, 300 per line on a chart, 60 for sparklines) by keeping
  the lowest and highest value of each stretch. So a spike or a NaN never
  disappears, and a best or peak value read from a chart is exact.
- **"Elapsed" is the current job.** When a run continues in a new job (from
  a checkpoint), its clock starts again. Elapsed, time left and cost count
  that job only, never the time spent in the queue. The Jobs card has the
  earlier jobs.
- **Times on screen move every 10 seconds.**

## Runs list

| You see | What it is |
|---|---|
| Big number on a card | The latest `train/loss`. When the list is ordered by a metric, that metric's value instead |
| ↓ 0.012 / ↑ 0.012 | How much the loss changed over the last 10% of the run (green falling, red rising). Hidden when the change is under 0.1% |
| Sparkline | The whole `train/loss` curve, in 60 points |
| Progress bar | Step ÷ total steps (for a simulation, t ÷ t_end). Only for live runs with a known end |
| "Epoch 42/100 · 3h 12m" | Latest epoch (or step) and elapsed time |
| Rank (when ordered by a metric) | Losses and errors rank by each run's lowest value, accuracy by its latest value. Crashed runs go last |

## A run's Overview

**Progress strip**

- **Progress**: step ÷ total steps, as a percentage.
- **Elapsed**: now (or the end) minus when the current job started.
- **Remaining**: elapsed × steps left ÷ steps done in this job. The pace is
  the average over the whole job so far, not a recent window, so it's
  pessimistic early on, while start-up time still weighs in.
- **Finishes**: now + Remaining. **Time limit**: when Slurm will stop the
  job. A warning appears when Finishes falls after the time limit.
- **Queue wait**: when the job started minus when it was submitted.

**Cost**

- **Price per hour**: what you passed as `price_per_hour`; otherwise a
  rough cloud price for the GPUs (e.g. H100 $4, A100 $2.50, L40S $1.50,
  T4 $0.40 per GPU-hour), or $0.05 per CPU core-hour without a GPU. An
  unknown GPU gives no estimate.
- **Cost so far** = price per hour × elapsed. **Expected total** = price per
  hour × (elapsed + remaining). Shown to 2 significant figures, with "≈".

**Training health** (the warning at the top). The logger checks each value
as it's logged and warns once per job:

- **Loss is NaN**: a metric whose name contains "loss" is NaN or infinite.
- **Loss diverging**: training losses only (not val/test/eval). After 30
  values, the loss smoothed over its last 9 values is either 10 times its
  lowest so far (and at least 5% of where it started), or back at its
  starting value after having halved.
- **Gradients blew up**: a metric ending in `grad_norm` is NaN, infinite, or
  more than 10 times its usual size (the median of its last 50 normal
  values) for 5 logs in a row.

**Resources** (ended Slurm jobs: what the job used against what it asked
for). Usage is sampled every 15 seconds, so very short spikes can slip
between two samples.

| Line | Measured as | Suggests |
|---|---|---|
| Memory: peak of asked | Highest memory sample of the whole job (all its processes) | Over 90% used: ask for more. Under 50% (and 4 GB or more to spare): `--mem` = 1.25 × peak + 1 GB, rounded up |
| CPUs: busy on average (at most) | Average and highest CPU use, in cores | `-c` = 1.25 × the busiest, when that's half the cores or fewer |
| GPUs: % busy | Average utilization of each GPU | Drop GPUs that sat under 5%. Under 30% overall: data loading is probably the bottleneck |
| GPU memory | The fullest GPU's peak | A smaller GPU, if it used under 30% of a 40 GB+ card |
| Time: took of limit | Run time against the time limit | `--time` = 1.3 × run time + 15 min, in 15-minute steps, when that's under 60% of the limit |

**Speed** (if you log `perf/inference_s` and `perf/solver_s`): Speed-up =
solver time ÷ model time per sample.

**Jobs** (continued runs): per job, its queue wait, run time and the steps
it covered.

## Metrics

Each chart shows what you logged. The number next to a chart's title is the
latest value of its first line. On the Epochs axis, epoch = step ÷ (total
steps ÷ total epochs), assuming every epoch has as many steps. A dashed
line marks where each later job took over. NaN and infinite values leave a
gap.

**Gradient norm (global)** is your own `optim/grad_norm`. **Gradient norm
by layer** is the logger's per-layer norm (below), latest value, one bar
per layer; a NaN or infinite one is a full-height red bar.

## Layers (with `run.watch(model)`)

Every 100th training forward pass (`every=`), the logger looks at one whole
batch going through each layer that holds parameters (up to 64 layers,
spread over the model). At the next `run.log` it also reads the gradients.

- **Grad norm**: the L2 norm of all the layer's own parameter gradients
  together (weights and bias). It's read when you call `run.log`, so it's
  after clipping if you clipped before logging.
- **Activation mean and std**: over every value of the layer's output for
  that batch. A NaN in the output makes them NaN, on purpose.
- **Activation histogram**: 32 bins between the smallest and largest
  non-zero value. Exact zeros are counted apart ("X% zero").
- **X% dead**: the share of the layer's units (channels for conv layers,
  features otherwise) that output exactly zero for every sample in that
  batch. Red above 20%. It's the latest batch, not all of training.

**Architecture**: each module's parameter count (its own plus its
children's) and its share of the model. "N params" is the whole model.
Shared weights are counted in each module that holds them.

## System

Sampled every 15 seconds while the run trains, and plotted against the
step training was at (not against time).

- **CPU**: share of the cores the job is allowed. 100% means all of them
  busy.
- **Memory**: what the whole job uses (on Slurm, all its processes, data
  loader workers included), against its limit (`--mem`, or the machine's
  memory).
- **GPU use, memory, temperature, power**: from `nvidia-smi`, for the job's
  GPUs only. GPU use is the share of time a kernel was running, not how
  hard it worked. "GPU use" in the tiles is the average over GPUs.
- Memory figures are in GB of 1,024³ bytes.

## Simulations

- **t** and **Time step**: the latest `t` and `dt` you logged.
- **Progress**: t ÷ t_end (or iteration ÷ maximum for a steady solve).
- **Remaining**: elapsed × (t_end − t) ÷ simulated time covered in this
  job: the same constant-pace guess as for training.
- **"per hour"**: t ÷ elapsed hours.
- **Drift ("±x% since the start")**, on every Diagnostics chart: (latest
  value − first value) ÷ |first value|. For a conserved quantity it's the
  error that crept in; for other values it's just how much they changed.
- **CFL limit**: a reference line at the `cfl_limit` you gave, on the chart
  named `cfl`. It's drawn, not checked.
- **Diverged at t = …**: the first time any logged value (t and dt
  included) or field is NaN or infinite. t is the last finite time. There
  is no growth threshold.
- Diagnostics charts are plotted against t, found for each point from the
  step it was logged at.

## Fields

- **Downsampling**: a field is averaged down in blocks to at most 128
  points per side (`max_size`) and stored with 16-bit precision between
  its min and max. A rollout keeps at most 64 frames, first and last
  included.
- **Colour scale**: from the lowest to the highest value of the prediction
  and truth together, over all frames, so frames and maps compare directly.
  The **Error** map (prediction − truth) is centred on zero, ± its largest
  error.
- **Relative L2** = ‖prediction − truth‖ ÷ ‖truth‖. **RMSE** = √mean((prediction
  − truth)²). **Max error** = largest |prediction − truth|. All three on
  the full arrays before downsampling, ignoring NaN, so Max error can be a
  little larger than the Error map's scale.
- **Energy spectrum**: on the last frame, full grid, mean removed. Power
  |FFT|² summed over shells of equal wavenumber |k|, merged into log-spaced
  bins past 64 shells.
- **Physics along the rollout**: mean, mean square and minimum of each
  frame, full grid.
- **Validation set**: relative L2 of each sample; Median, 90% under (the
  90th percentile) and Worst.

## Data

- **Samples** and **shape**: the first dimension, and the rest, of the
  largest array in the largest file (or the sum of the splits you gave).
- **Size**: the file, or everything in the folder.
- **Range** of each variable: min to max over its first 64 samples (fewer if they are
  large).
- **Fingerprint**: a hash of each file's path, size and modification time,
  so it changes when the files do.

## Statuses

- **Live** turns **Crashed** with "Lost contact" after 10 minutes without
  any data (system samples count, so a stuck script still sending them
  stays Live). Past the Slurm time limit it says "Stopped by its Slurm time
  limit" instead. Any new data makes it Live again.
- **Queued**: "Waiting" counts from submission. Expected start and the
  reason are what Slurm said at the last `soliton sbatch` or `soliton
  queue`; they don't refresh by themselves.
- **Time-limit alert**: sent once the job has run 10 minutes and covered
  2% of its steps, if at its pace it would miss the limit by more than 5
  minutes.

## Elsewhere

- **Compare**: best val loss is the lowest, best accuracy the highest.
  Fields share one colour scale across runs. "Settings that differ" lists
  hyperparameters that aren't the same in every run.
- **Sweep**: each run's metric is its lowest value (latest for `perf/*`);
  each grid cell shows the best run with those two settings.
- **Board**: a card's runs show their progress while live; a tag line
  counts all runs with that tag, and how many are live and crashed.
- **Overview**: a run counts in the period if it was going at some point
  in it (queued jobs don't count). Compute hours and cost only count the
  part of each run inside the period. A compute hour is one GPU for an
  hour, or one hour of a job without GPUs (whatever its core count: the
  cost is where its cores count): its hours there × its GPUs, or × 1 on
  CPUs. Cost is its hours there × its price per hour (see Cost above: per
  GPU, or per CPU core; runs without one add nothing, and with none at
  all the cost shows "—"). "Started this week" is the last 7 days.
  The calendar isn't limited to the period: it shows every run on the
  local day it started, with darker days relative to the busiest day in
  view (the week, month or year); weeks start on Monday.
  A week's or a month's recap counts the part of each run inside it (to
  now for the current one), runs started in it, and runs that crashed in
  it with the compute hours they took there ("lost to crashes"). Its new
  best is the project whose lowest `val/rel_l2` (else `val/loss`, else
  `train/loss`) from runs started in it beat its runs started before by
  the largest share; a project with nothing before has nothing to beat.
  A project's compute is its compute hours in the period (GPU and CPU
  jobs together; runs going at once add up), split by how each run stands
  now (finished, live, crashed); bars are drawn against the project with
  the most. "On CPUs" says all of it ran without GPUs, "9.0 compute-h on
  CPUs" how much did.
  Its best result is the lowest `val/rel_l2` its runs logged, or
  `val/loss` if none logged that, or `train/loss`.
  The family tree is a guess from the settings, since runs don't record
  which run they came from: each run hangs under the earlier run (in the
  period, same project) whose hyperparameters differ in the fewest
  settings (a setting only one has counts), the latest of equals; if
  more than half the settings differ from every earlier run, it starts a
  tree of its own ("new setup"). A run is better than its parent when its
  best result is lower; the percentage is against the parent's. A run's
  only child continues its line; several children each fork one column
  right (six columns at most).
  The lab clock counts runs by the local hour they started; its middle
  is the share of ended runs (finished or crashed, not live) that
  crashed. Crash-prone hours are the 2 to 6 hours in a row, starting and
  ending on hours with ended runs, whose crash rate is the highest
  compared with the rest's, shown only with at least 3 ended runs inside
  and outside, 2 crashes inside, and twice the rest's rate (or the rest
  never crashed); "5×" is whole from 3× up, one decimal below. The board
  column shows the furthest along column with cards ("2 running", "1 to
  do", "3 ideas"), or "Done" when every card is done.
- **Storage**: each run's size is an estimate (about 50 bytes per
  curve point, 100 on PostgreSQL, plus what fields, pictures and output
  take). Thinning an ended run keeps 1,000 points per curve and the latest
  field and picture.
- **Farm**: an animal grows with its model's parameter count, on a log
  scale: everything up to about 400k parameters is smallest, 400M and up
  biggest. The pasture holds about one animal per 70 × 70 points (at least
  6); past that, the biggest groups fold into herds, except runs that
  finished in the last 24 hours. A herd's leader is its best run by the
  runs list's metric (validation loss when the list is ordered by newest);
  opened, a herd's title counts every run in the group. The nest shows 8
  eggs at most.
