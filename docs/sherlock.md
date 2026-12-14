# Using Soliton with Sherlock

Train on Sherlock, watch on your phone. The logger runs inside your Slurm
job; the server runs somewhere else, since Sherlock can't host it (see
below).

```
Sherlock job + soliton logger  ──►  your server (public, HTTPS)  ◄──  Soliton
```

## 1. Put the server somewhere public

Sherlock's nodes "are not directly accessible from the outside"
([Concepts](https://www.sherlock.stanford.edu/docs/concepts/)), so they
can't host a server your phone could reach. Run `soliton-server` on a
small cloud VM or hosting platform instead, with HTTPS: see
[Hosting the server](hosting.md) (Heroku, Oracle, Azure, AWS, Google Cloud,
or your own computer in Stanford housing).

To try it out first, the server can run as a job inside Sherlock, and the app
on your computer reaches it through an SSH tunnel: see
[A server on Sherlock, for testing](#a-server-on-sherlock-for-testing).

## 2. Install the logger on Sherlock

On a login node, in the Python environment you train with (a venv, conda,
...), from a copy of this repository:

```bash
pip install ./logger
```

It has no dependencies of its own and needs Python 3.9 or newer.

Keep the server address and token in a private file, not in your scripts.
On a login node, once (with the logger on `PYTHONPATH`):

```bash
python3 -m soliton setup --server https://runs.example.com
```

It asks for the token without showing it (paste it from the app), checks it
with the server, and writes `~/.soliton_env`, readable by you only. It
never follows a redirect, so the token goes only to the address you gave
(it says where a server redirects, if one does). By hand,
the file is just:

```bash
export SOLITON_SERVER=https://runs.example.com
export SOLITON_TOKEN=the-token
```

For more safety, turn on Settings → Advanced security → **Separate token for
jobs** in the app and paste that job token here instead: it can only add and
update runs and data, so if this file ever leaks, nobody can read or delete
what is on your server with it.

The app estimates what each run costs from typical cloud prices for its
GPUs: what the run would cost on a cloud, since Sherlock doesn't bill by
the hour. To hide the estimate for Sherlock runs, add
`export SOLITON_PRICE_PER_HOUR=0` to that file.

## 3. Jobs can reach the internet

Tested on 2026-11-12 from a compute node in the `normal` partition: outgoing
HTTPS (and HTTP) connections work directly, with no proxy, so the logger can
upload while the job runs. Sherlock's own notes say compute nodes "may have
limited outbound network access", so check once that your server answers
from a compute node:

```bash
sh_dev                                    # an interactive session on a compute node
source ~/.soliton_env
curl -sS "$SOLITON_SERVER/api/health"   # {"status":"ok",...} means it works
```

Serve the API on the standard HTTPS port (443): only ports 443 and 80 were
tested. If a node ever can't connect, use offline mode (step 5).

## 4. A job script

```bash
#!/bin/bash
#SBATCH --job-name=resnet50
#SBATCH --partition=gpu
#SBATCH -G 1
#SBATCH --time=12:00:00
#SBATCH --signal=B:TERM@60                  # warn the script 60 s before the time limit
#SBATCH --output=%x-%j.out

source ~/.soliton_env                        # server and token
export SOLITON_DIR=$SCRATCH/soliton-runs   # where runs are saved first

exec python train.py                           # calls soliton.init(...), run.log(...)
```

`soliton doctor job.sbatch train.py` checks a job script and its training
script before you submit (`exec`, `--signal`, `SOLITON_DIR`, `total_steps`,
`run.should_stop()`, ...). When a coding agent writes and submits the job
over SSH, it adds `export SOLITON_AGENT=claude SOLITON_AGENT_PROJECT=<its
repository>` (or `openai`, ...), so the run shows which agent started it.

Runs show "Sherlock" as their host (from Slurm's cluster name). The local
copy in `$SCRATCH` is only a buffer: the server keeps the run, and Sherlock
purges `$SCRATCH` files after 90 days without changes.

The run's System tab shows the node, its GPU, the job's cores and memory
limit, and GPU, memory and CPU use (of the whole job, DataLoader workers
included). Tested on 2026-11-12 and 2026-11-14 on CPU and RTX 2080 Ti
nodes: GPU use, memory, power and temperature matched `nvidia-smi`, and CPU
use matched what the process counted itself (and `seff`).

The memory shown is the job's cgroup memory, sampled every 15 seconds: what
Slurm's `--mem` limit applies to. It reads lower than `seff`'s "Memory
Utilized" (1.4 GB against 2.05 GB in the 2026-11-14 test), which adds up
each process's resident memory, shared pages counted again, and keeps the
highest value seen, so it also catches peaks between two samples.

**With Sherlock's PyTorch module** instead of your own environment:

```bash
ml math                        # the category first,
ml py-pytorch/2.10.0_py314     # then the module, in a separate command
export PYTHONPATH="$HOME/path/to/src${PYTHONPATH:+:$PYTHONPATH}"   # add to it, don't replace it
```

`ml math py-pytorch/...` in one command silently loads nothing, and
replacing `PYTHONPATH` hides the module's packages. PyTorch 2.10 doesn't
support the older GPUs in the `gpu` partition (TITAN Xp, P100), so ask for
a newer one with
`#SBATCH --constraint=GPU_CC:7.0|GPU_CC:7.5|GPU_CC:8.6|GPU_CC:8.9|GPU_CC:9.0`
(`sh_node_feat -p gpu` lists the features).

**Pictures drawn in the job** (`run.log_image`): Sherlock's matplotlib
module brings Python 3.12 and NumPy, and needs its category first. Draw
without a window:

```bash
ml viz
ml py-matplotlib/3.10.3_py312
```

```python
import matplotlib
matplotlib.use("Agg")
```

Tested on 2026-11-14: a CPU job drew a phase portrait every
500 steps and an error map every 1,500, and the app showed them on the run's
Fields tab as they arrived, about 45 KB each.

**To see it while it waits**, submit with `soliton sbatch` from a login node
(with `SOLITON_SERVER` and `SOLITON_TOKEN` set), the same options as sbatch:

```bash
soliton sbatch train.sbatch          # or: soliton sbatch -p gpu -G 1 train.sbatch
soliton queue                        # whenever you check: what Slurm says now
```

The app shows it as Queued: how long it has waited, why (Priority, Resources,
a QOS limit...), when Slurm expects to start it if it says, and what it asked
for. `soliton queue` is a single `squeue` call, not a service, so nothing
polls Slurm from the login node; each Soliton job also refreshes your other
queued jobs once, from its compute node, as it starts. A live run's Stop
button in the app stops it cleanly if the script checks `run.should_stop()`
(see the logger README), without `scancel`. A live run that, at its pace, won't finish
before its time limit sends an alert once (also through ntfy), so does a
job that waited in the queue when it starts (so you can watch its first
minutes), and when a
job ends its Overview compares what it used with what it asked for, with the
`--mem`, `-c`, `-G` and `--time` to ask for next time.

## 5. If a job can't reach your server

Run offline, then upload from a login node:

```bash
# in the job script
export SOLITON_MODE=offline
```

```bash
# on a login node, by hand, during or after the job
source ~/.soliton_env
soliton sync $SCRATCH/soliton-runs
```

`sync` sends only what's new, so running it again is harmless. Run it by hand:
Sherlock doesn't allow loops, `watch` or anything else that syncs
continuously on a login node. Between syncs more than 10 minutes apart, the
server shows the run as "lost contact"; the next sync brings it back to live.

## A server on Sherlock, for testing

Sherlock's public `service` partition is for lightweight servers
([Service jobs](https://www.sherlock.stanford.edu/docs/advanced-topics/service-jobs/)),
so `soliton-server` can run there as a job: training jobs send it data
live, and the app on your computer connects through an SSH tunnel while you
use it. Your phone can't reach it, and it stops at the job's time limit
(1 day in the script; the partition allows 2). Tested on 2026-11-12.

1. Copy the server over (from this repository, on your computer):

   ```bash
   rsync -a server/src server/deploy/requirements.txt server/deploy/sherlock-server.sbatch sherlock:soliton-server/
   ```

2. Start it (on a login node). The first job creates its Python environment
   in `$HOME/soliton-server/venv`, which takes a minute:

   ```bash
   mkdir -p $SCRATCH/soliton-server && cd $SCRATCH/soliton-server
   sbatch $HOME/soliton-server/sherlock-server.sbatch
   ```

   While it runs, `$HOME/soliton-server/env.sh` holds its address and token
   (readable by you only). The token itself is in `$HOME/soliton-server/token`
   and stays the same for every job.

3. In training job scripts, use it instead of `~/.soliton_env`. It gives
   jobs a job token, never the main one: the server job makes one in
   `$HOME/soliton-server/job-token` (readable by you only) when there is
   none the server accepts, so a job's token can add and update runs but
   not read, delete or rotate anything. A job continuing a run
   (`init(id=...)`) needs that run's key, kept in `soliton-runs/<id>/key`:
   run it from the same directory (Slurm's default is where you submitted),
   or set `SOLITON_RUN_KEY`:

   ```bash
   source $HOME/soliton-server/env.sh   # SOLITON_SERVER and SOLITON_TOKEN
   ```

4. Open a tunnel from your computer while you use the app, with the address
   from `env.sh` (e.g. `http://sh03-01n01.int:45678`), and close it (Ctrl-C)
   when you're done: Sherlock doesn't allow tunnels left running unattended.

   ```bash
   ssh -N -L 8100:NODE:PORT sherlock   # e.g. 8100:sh03-01n01.int:45678
   ```

5. In the app, Settings → Server: address `http://localhost:8100`, and the
   token (`ssh sherlock cat soliton-server/token`).

After **New main token** in the app (Settings → Advanced security), put the
new token in `$HOME/soliton-server/token` (readable by you only): the old one
in that file is no longer accepted, and the next server job would hand it to
jobs through `env.sh`.

The database lives on the node's local disk while the server runs (SQLite
doesn't belong on a network filesystem) and is copied to
`$SCRATCH/soliton-server` when the job ends, for the next job to pick up.
A node failure loses what changed since that job started. Stop the server
with `scancel <job id>` (it saves the database first).

`$SCRATCH` is never backed up, and Sherlock deletes files there that
haven't changed for 90 days, so the copy there must not be the only one.
Each time the server job stops, it also saves a backup in
`$HOME/soliton-server/backups` (backed up by Sherlock, never purged,
readable by you only), keeping the 10 latest. **Download a backup** in the
app (Settings → Storage), while the tunnel is open, saves one on your
computer too. To restore one, copy it to `$SCRATCH/soliton-server/soliton.db`
before the next server job starts. Tested on 2026-11-15.

Inside Sherlock the job token and the data travel over plain HTTP on the
cluster's network, and other Sherlock users can reach the server's port
(they still need a token). That is why jobs only get the job token, and the
app's main token only travels through your SSH tunnel. For https, give the
server a certificate (`SOLITON_TLS_CERT`, `SOLITON_TLS_KEY`; see
server/README.md) and point jobs at it with `SSL_CERT_FILE`.

## When a job ends

- **Finishes:** shown as finished.
- **Python error** (e.g. CUDA out of memory): crashed, with the error.
- **Time limit:** Slurm sends SIGTERM to the job script, then kills the
  job a moment later. Python started from the script with plain
  `python train.py` is a child of it: it never gets the signal and is
  killed without reporting (tested on 2026-11-14). Start it with
  `exec python train.py`, as in the example above, so that Python *is* the
  job script and gets SIGTERM: the logger then marks the run as crashed,
  "Stopped by its Slurm time limit". `#SBATCH --signal=B:TERM@60` sends
  that SIGTERM a minute early, so the upload isn't cut short (in the test,
  the job ended within a second of the signal at the limit). If a run still
  can't report, the server notices by itself: a minute after the time limit
  of a run that has gone quiet, it marks it "Stopped by its Slurm time limit
  (job ...)".
- **`scancel`:** Slurm sends SIGTERM. The logger marks the run as crashed
  ("Stopped by SIGTERM ...") and uploads for up to 15 seconds.
- **Killed outright** (out of memory, node failure): no chance to report. The
  server marks the run as crashed ("lost contact") after 10 minutes without
  data. If the run was offline, it shows whatever `sync` uploaded.
- **Stop in the app:** the script stops at its next `run.should_stop()` check,
  after saving a checkpoint, and the run ends "Stopped from the app"; a script
  that doesn't check is stopped as by `scancel`. No SSH needed.
- **Continued in a new job** (`init(id=...)`, `soliton sbatch --id`): the same
  run goes live again; its Overview lists each job (id, queue wait, run time,
  steps, how it ended) and its charts mark where each took over.

Commit your code before submitting a long job: the run records its git commit
(System tab → Reproduce), and warns when files had uncommitted changes, since
the commit alone then can't reproduce it.

## What leaves Sherlock

What you log: metric values, hyperparameters, the model's layer names
and parameter counts, and per-layer summary statistics. What the script
prints (its output and errors, the last 1,000 lines kept); turn that off with
`export SOLITON_CAPTURE_OUTPUT=0` if it prints anything sensitive. Plus, from
the logger itself: the node's name, its GPU and CPU models, software versions,
the Slurm job's id, name, partition, submit and start times and time limit
(and, from `soliton sbatch` and `soliton queue`, a queued job's state, pending
reason, expected start and the CPUs, memory, GPUs and time it asked for), and
GPU, memory and CPU use every 15 seconds, and what it takes to run it again (the
git commit and the names of files with uncommitted changes, the command line,
the job script and the Python packages, secret-looking values hidden; off with
`SOLITON_CAPTURE_CODE=0`) (turn the sampling off with `system_metrics=False`). No training data
or model weights. Run names and hyperparameters go to your server, so don't put
anything sensitive in them. Sherlock is approved for low- and moderate-risk
data only.
