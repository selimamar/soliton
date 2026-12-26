# Soliton

**[Getting started](docs/getting-started.md)** ·
[What the numbers mean](docs/what-the-numbers-mean.md) ·
[On Sherlock](docs/sherlock.md) ·
[Hosting the server](docs/hosting.md) ·
[For coding agents](docs/for-agents.md) ·
[Logger](logger/README.md) ·
[Server](server/README.md) ·
[Agent skills](skills/README.md)

Watch your deep learning training runs from your phone: loss curves,
hyperparameters, architecture, gradient norms and per-layer activation
statistics, updating live, with an alert when a run finishes, crashes or
starts to go wrong.

![Soliton on a laptop, showing a neural operator's predicted and true
vorticity fields, and on a phone, showing the runs list](docs/showcase/soliton-laptop-phone-2800.webp)

It has three parts:

```
your training script                 your server                    your phone
  + soliton logger   --HTTPS-->   soliton-server   <--HTTPS--   Soliton (Flutter)
  (logger/, Python)                 (server/, FastAPI)   WebSocket  (lib/, iOS/Android/web)
```

- **Logger** (`logger/`): `pip install`-able, standard library only. Hooks into
  PyTorch for per-layer statistics, saves everything locally first and uploads
  in the background, so a network outage (or a cluster without internet)
  loses nothing. See [logger/README.md](logger/README.md).
- **Server** (`server/`): FastAPI with SQLite (local) or PostgreSQL. Stores
  runs, pushes changes over a WebSocket, marks silent runs as crashed and can
  send phone notifications through ntfy. See [server/README.md](server/README.md).
- **App** (`lib/`): shows your server's runs once you connect it. Made-up demo
  runs are off by default (**Settings → Demo data** turns them on while no
  server is connected).

New here: [docs/getting-started.md](docs/getting-started.md), the app and
how to use it in a few minutes. Training on Stanford's Sherlock cluster:
[docs/sherlock.md](docs/sherlock.md). Coding agents: [docs/for-agents.md](docs/for-agents.md)
explains how Soliton works and how to add monitoring to any computation;
the `soliton` skills for Claude Code and Codex in [skills/](skills/README.md)
make agents do it by themselves (install instructions there). Programs that
aren't Python (compiled solvers, MPI jobs) report through the skills'
`scripts/monitor_solver.py` without being changed.

## Setting up (everything stays in this folder)

The project keeps its own Python, packages and caches inside this folder;
nothing is installed system-wide. You need [uv](https://docs.astral.sh/uv/)
and the Flutter SDK (3.47 or newer).

```bash
source env.sh                 # in every new terminal
uv sync --all-packages        # Python 3.12 + logger + server + test tools, into .venv
flutter pub get               # Dart packages, into .cache/pub
```

`env.sh` points uv, pip, pub and temporary files at `.cache/` and puts `.venv`
and Flutter on the `PATH`. If your Flutter SDK isn't at
`~/Development/flutter`, set `SOLITON_FLUTTER` first. To remove everything,
delete `.venv`, `.cache` and `.data`.

## Trying it all on one computer

Three terminals, each after `source env.sh`:

```bash
soliton-server                          # 1. the server, at http://127.0.0.1:8000
```

```bash
export SOLITON_SERVER=http://127.0.0.1:8000
export SOLITON_TOKEN=$(soliton-server --show-token)
soliton demo                            # 2. a small real training run (PyTorch)
```

```bash
tool/run_web.sh                           # 3. the app, at http://localhost:8787
```

In the app: **Settings → Server** (or **Connect server** on the runs list), enter
`http://127.0.0.1:8000` and the token. The demo run appears and updates live.
`soliton demo --crash-at 500` shows what a crash looks like.

## The app

```bash
tool/run_web.sh           # in a browser (no Chrome needed; URLs like /runs/gpt-tiny)
flutter run               # on a connected phone or an open simulator
flutter run -d macos      # as a Mac app
flutter test              # unit and widget tests
flutter analyze           # lints
```

It runs on Android phones and tablets, iPhone and iPad (one iOS app for
both, in every orientation and in iPad Split View), macOS and the web.
Building for iOS, iPadOS and macOS needs Xcode only: plugins come in through
Swift Package Manager (set in `pubspec.yaml`), so CocoaPods isn't used and
`flutter doctor`'s note that it's missing can be ignored. For Android: Android
Studio (or the Android SDK and a JDK). `flutter doctor` says what's missing.

What it does:

- **Runs list** with status filters, live progress and a loss sparkline per run.
- **Organizing**: group the list by project, model, dataset, PDE, tag or
  host (folding groups away), order it by a metric such as validation loss,
  best first (within each group, a small leaderboard), tag runs (e.g.
  `baseline`, `best`) and leave a note on each. Tags and notes are saved on the server, so every device
  sees them; the logger can set the first ones. Compute and Data have the
  same "Group and order" button (top right): simulations by project, PDE,
  tag or host, newest, by name, longest running or furthest along first;
  datasets by the project that made or used them, host or format, newest,
  by name, largest or most used first. Each list remembers its choice.
- **Farm** (the egg button on the runs list): the runs as a cartoon farm
  seen from above. Each finished run is an animal as big as its model,
  walking about: a duck, or a moose, goose, beaver or bear for the model
  families set in the farm's own settings (the tune button at the top of
  the farm). Live runs are eggs in the nest that fill a ring as they train
  and hatch when they finish; a crashed run is a cracked egg. Tap one for
  its figures and the way to its full analysis. The farm keeps the clock:
  it fades to night after sunset (the animals sleep, the coop lamp comes
  on), and the season, from the date and hemisphere, brings rain, summer
  sun, falling leaves or snow. It can stay day or night instead (also in
  its settings), and stands still with reduced motion. When the pasture
  gets too full (around 25 animals on a phone), the biggest groups fold
  into herds: by what the runs list is grouped by, else by project, led
  by the group's best run (the list's metric, or validation loss) wearing
  a rosette, with a few faded animals behind it. Runs that finished in the
  last day stay out on their own, and the nest shows 8 eggs and a count
  for the rest. Tap a herd to see just that group, named at the top, best
  first; Back or Esc returns to the farm. The line above the farm keeps
  the totals; its palette button shows which colour or animal is which model.
- **Reproduce** (on the System tab): the git commit the run used (and which
  files had uncommitted changes), its command line and directory, the Slurm
  job script and the Python packages, with "Copy command to rerun". Compare
  shows the code version among the settings that differ.
- **Continued runs**: a run continued over several jobs from checkpoints
  shows each job (Slurm id, queue wait, run time, steps, how it ended) on its
  Overview, and its charts mark where each later job took over.
- **System**: each run's machine (GPUs, CPU, memory, software, Slurm job) and
  how busy it kept them: GPU use and memory per GPU, CPU, memory, GPU
  temperature and power, sampled by the logger every 15 seconds.
- **Job times** on a run's or simulation's Overview: how long its Slurm job
  waited in the queue, when it should finish at its current pace, and its
  time limit, with a warning when the limit comes first (and an alert, see
  Alerts).
- **Queued jobs**: submit with `soliton sbatch ...` (sbatch's own options)
  and the job shows as Queued while it waits: for how long, why (e.g.
  Priority, Resources, in plain words), when Slurm expects to start it, and
  what it asked for. When its script calls `soliton.init()`, the run takes
  its place. `soliton queue` updates what Slurm says of queued jobs, and ends
  those that left without starting (cancelled, failed); each starting
  Soliton job also refreshes them once.
- **Stop** on a live run's page: its script stops at its next
  `run.should_stop()` check, after saving a checkpoint, and the run ends
  "Stopped from the app" (a script that doesn't check is stopped as by
  scancel). No SSH or `scancel` needed.
- **Resources** on an ended Slurm job's Overview: memory, CPUs, GPUs, GPU
  memory and time it used against what it asked for, with the sbatch options
  to ask for next time (e.g. `--mem=16G -c 4 --time=03:00:00`, to copy) when
  it asked for far more than it needed, or a warning when it came close to a
  limit. Smaller requests usually start sooner.
- **Compute**: simulations (a PDE solve, or any computation stepping
  through time), monitored like runs from `soliton.simulate()`, in their
  own section (the bar at the bottom, or the side on a wide screen):
  progress in simulated time and the time left, an alert and a marked
  chart when one diverges (NaN or infinity), every logged value against
  simulated time (conservation drift, residuals on a log scale, the CFL
  number with its limit, the time step), results against a parameter
  (`sim.log_curve`), the same field views as runs (2D, 3D, rollouts), the
  setup, the machine and its cost. Steady solves go by iteration instead
  of simulated time.
- **Data**: the datasets you have, registered with
  `soliton.register_dataset(path)` or `soliton data scan FOLDER`: size,
  samples and splits, where they're stored, the arrays in them with their
  ranges, a few sample previews, what made them (a simulation, on which
  machine) and which runs trained on them. Only the description reaches
  the server, never the data.
- **Cost**: roughly what a run has cost and, while it runs, will cost in
  all: run time × the machine's price per hour, rounded (e.g. "≈ $38").
  The price is the run's own (`price_per_hour=`) or a typical cloud price
  for its GPUs. On the Overview, in Compare, and as a Sweep axis.
- **Run detail**: Overview (progress; tags and notes; hyperparameters, led
  by the number of training and validation samples and the loss; a network
  diagram and the module tree), Metrics (loss, accuracy, learning rate,
  gradient norms, any other metric), Layers (activation histograms, dead
  units, gradient norms per layer), Fields and System (below).
- **Fields**, for neural operators and other models that predict a field:
  the prediction, the true field and their difference as heatmaps or lines
  at any logged step; rollouts played over time with their error frame by
  frame; 3D fields (and 3D rollouts) in a 3D view you can turn, as a volume,
  a maximum projection or isosurfaces, or in slices; and the field through
  each layer of the model (in 3D too, for a 3D model). Also: the energy
  spectrum, conservation checks along a rollout, the error over the whole
  validation set with its worst samples, error against resolution or a PDE
  parameter, and the learned Fourier weights. Maps show the run's domain
  coordinates; charts and maps export as PNG images.
- **Pictures the job draws** (`run.log_image`): any plot of your own, a
  phase portrait, a confusion matrix, samples from a generative model, from
  a matplotlib figure, a PIL image, an array or a PNG/JPEG file. Shown on the
  Fields tab with a slider over the steps it was logged at; tap one to zoom.
- **Sweep**: a project's runs as a grid over two hyperparameters (e.g.
  Fourier modes × width) or a scatter of two metrics (error against cost).
- **Live updates**: charts and the list refresh as the server receives data.
- **Compare**: pick up to six runs on the runs list to overlay their curves,
  see only the settings that differ between them (the rest fold away), and
  see the fields they share side by side on one colour scale.

- **Output**: the end of what a run's script printed, on its Overview; for
  a crashed run, first thing, with the traceback, folded away until the
  arrow on the card shows it (for every crashed run, until hidden again).
  Open it to read or copy
  all of it (the server keeps the last 1,000 lines). Off with
  `SOLITON_CAPTURE_OUTPUT=0`.
- **Board**: to-do cards in a lane per project, across Ideas, To do,
  Running and Done, each with notes, a checklist, a due date and links to
  runs, simulations and datasets that show how they are doing; a card's tag
  gathers every run with that tag. A card can be assigned to a coding agent,
  which works through it (see Agents). One board for every server: each card
  is saved on one of them (`/api/board`), so every device sees it.
- **Overview**: all your work over the last 30 or 90 days, or since the
  first run: how many runs and simulations, compute hours (an hour per
  GPU, or per job on CPUs), the rough cost and
  crashes; a calendar of the runs you started, a week or a month as
  squares or a year as one heatmap, darker the more runs started (tap a
  day for its runs; a busy day shows its first dozen, and **Show all**
  lists the rest), and under a week or a month its recap, which taps
  open (compute hours, the best new result, the biggest spender, what
  crashes cost) and can be shared as an image. The lab clock: a 24-hour
  dial of when you start runs and how many crash, which points out hours
  whose runs crash unusually often. Then two boards that tap open:
  Compute by project, its compute hours as a bar split into finished,
  live and crashed (compute that came to nothing), with the rough cost
  and where it stands on the board; and How you got here, a project's
  runs as a family tree, each run under the earlier run with the closest
  settings, what changed on the way, and whether it beat its parent
  (`val/rel_l2`, else `val/loss`, else `train/loss`). Tap a project or a
  run to open it.
- **Agents**: coding agents (Claude Code, Codex, ...) add monitoring by
  themselves through the [skills](skills/README.md), and each run one
  starts carries a badge with the agent's provider and project ("Claude ·
  fno-experiments"). **Settings → Agents** has the skill for Claude and for
  ChatGPT (Codex) to download and install, makes a token per agent (Read
  only, or Agent: notes on runs, board cards, suggested runs; none can
  delete) and lists what agents did. With that token, `soliton mcp` gives
  an agent the server as tools: list and compare runs, debug a crash from
  one bundle (traceback, last values, settings, commit), find runs with
  nearly the same settings before launching one, work through the board
  cards assigned to it, write notes on runs and suggest runs to try (shown
  faded in How you got here, until you send one to an agent or dismiss
  it). A run's **Monitoring** card, and `soliton doctor` on a script or job
  script before it runs, say what its monitoring is missing, with the fix.
  Soliton calls no AI model itself: the agent you already use does the
  thinking. Agent tokens sit beside the main and job tokens: runs an agent
  starts still send with the job token.
  See [docs/for-agents.md](docs/for-agents.md).
- **Search** at the top of Runs, Compute and Data: every word typed must
  appear somewhere in the name, project, host, tags, notes, model, dataset
  or PDE (for datasets: name, source, host, format, path, description).
  The status counts and Data's totals follow the search.
- **Delete** what clutters a section: from a run's, simulation's or
  dataset's page, or several at once by picking them in the list (a long
  press, or the pick button). The app asks first. Deleting a run removes
  everything it logged from the server; a run that is still running comes
  back with what it logs next. Deleting a dataset only forgets its
  description: the files aren't touched.
- **Storage** (Settings → Storage): how much space the server's database
  takes and each run's share, largest first. **Thin out** an ended run, or
  every run that ended more than a week, a month or a year ago: each curve
  keeps 1,000 points (as many as its charts show, spikes and NaN included)
  and each field its latest snapshot, so it looks the same in the app but
  takes a fraction of the space. **Give back** the freed space to the disk:
  SQLite's file, or on PostgreSQL the room deleted rows leave inside the
  tables, which hosts like Heroku count against the plan (shown once it is
  a tenth of the database or more). The server can also thin runs by itself
  (`SOLITON_THIN_AFTER_DAYS`). A thinned run says so on its Overview.
  **Delete old runs** to free more: the oldest N (say 30), or every run
  that ended more than a month, three months, six months or a year ago,
  simulations only if you tick them. Running and queued runs never go.
  The app names how many and which (oldest and newest) before deleting
  them in one go; it can't be undone. With "All servers", each server has
  its own card and buttons.
  **Download a backup** of the whole database (to Downloads on a Mac, the
  share sheet on an iPhone, Android's "Save to…" screen), or make one on the server with
  `soliton-server --backup <folder>`, safe while it runs
  ([Backups](server/README.md#backups)).
- **Several servers**: Settings → Server keeps a list (a lab server, the
  Sherlock test server, a local one), each with its own token; tap one to
  show its runs, or **All servers** to see every server's runs together,
  live, each marked with its server's name.
- **Hosting**: the repository deploys to Heroku as it is (`Procfile`,
  PostgreSQL), and [docs/hosting.md](docs/hosting.md) sets the server up
  there, on a free or cheap VM (Oracle, Azure, AWS, Google Cloud) with
  HTTPS, or on your own computer.
- **`soliton setup`**: once per machine or cluster, saves the server's address
  and a token where jobs read them (`~/.soliton_env`), asking for the token
  without showing it and checking it with the server first. Agents run it
  for you and ask you to paste the token from the app.
- **Advanced security** (Settings, optional): a separate token for jobs on
  clusters that can only add runs and update its own (each run has a key
  only its jobs hold), so a leaked job script or env file can't read your
  runs, touch the ones it didn't start, or delete anything; the main token
  stays on your devices. And **New main token**, if
  the main token may have leaked: the old one stops working everywhere, and
  agents' tokens and the job token can go with it. See
  the server README. The app asks before sending a token over plain
  `http://` to an address that isn't on your own network. Always on: in a browser, only pages from your own
  computer (or the web app's address, `SOLITON_CORS_ORIGINS`) can read the
  server, and the logger never sends its token through a redirect.
- **Chart options**: log scale (loss, learning rate, gradient norm), and
  steps or epochs on the x-axis. Saved, like all settings.
- **Training health**: the logger watches what a run logs and says when
  training goes wrong: a loss turns NaN or infinite, a training loss climbs
  back up (diverges), or the gradient norm blows up. Each shows at the top of
  the run's Overview, with what usually helps, and sends an alert, once per
  job. `init(stop_on_divergence=True)` also ends a run whose loss turned NaN.
- **Reading runs back** for your own analysis and figures: in Python,
  `soliton.runs(project=..., tags=...)` gives the server's runs with their
  settings, every logged point of any metric (`run.metric("val/loss")`), and
  a table of each metric's final and best value per run (`runs.table(...)`,
  to CSV or pandas). Needs an agent token or the server's main token, not
  the job token.
- **Alerts** while the app is open when a run finishes or crashes, when a
  live run, at its pace, won't finish before its Slurm time limit (once per
  job, while there's still time to save a checkpoint), when training goes
  wrong (above), and when a queued Slurm job starts (one queued with
  `soliton sbatch`, or any that waited 10 minutes or more), so you can check
  its first minutes. Each can be turned off in Settings. For notifications
  when the app is closed, set up ntfy on the server: it sends all five.

Phones need `https://` for a server on the internet. Plain `http://` works for
a server on your own network (debug builds on Android, any build on iOS,
iPadOS and macOS). iOS, iPadOS and macOS ask once for permission to use the
local network.

### Code layout

```
lib/
  main.dart                     entry point; loads saved settings first
  app/
    app.dart                    MaterialApp, theme mode, router
    constants.dart              app name and version
    routes.dart                 AppRoutes: paths to navigate to
    router.dart                 the route tree (/, /runs/:id, /compare, /settings, ...)
    run_alert_listener.dart     in-app alerts; keeps live updates connected
    theme.dart                  Material 3 theme, chart colours, status colours
  models/                       immutable data classes with ==, fromJson, toJson
  data/
    run_repository.dart         interface the UI reads data through
    api_run_repository.dart     ... implemented with the server's API
    mock/                       ... implemented with generated demo data
    empty_run_repository.dart   ... with nothing (not connected, demo data off)
    providers.dart              Riverpod providers: the server login, which
                                repository to use, and the data itself
    agent_repository.dart       a server's agent tokens, activity and suggested runs
    agent_providers.dart        ... and their providers
    services/
      api_client.dart           HTTP to the server, with typed errors
      server_connection.dart    server address + token
      live_updates.dart         WebSocket: refreshes what changed, raises alerts
      last_runs.dart            the last runs list, shown until the server answers
      settings_store.dart       saved settings (SharedPreferences) + Setting<T>
      token_store.dart          the server token, in secure storage
  features/                     one folder per screen
    runs_list/                  home screen, run card, grouping and ordering, picking runs to compare
    farm/                       the farm: its world, sky and seasons, animals, settings;
                                drawn by farm_scene_painter, farm_creatures_painter,
                                farm_drawing and farm_labels
    run_detail/                 a training run: Overview, Metrics and Layers tabs + their widgets
    run_shared/                 what runs and simulations both show: System tab, status, jobs,
                                output, notes, Stop button
      fields/                   ... the Fields tab: maps, 3D volumes, curves, pictures
    compare/                    runs side by side
    compute/                    simulations: list, Overview, Diagnostics
    data/                       datasets: list and a dataset's page
    overview/                   all your work over a period: totals, calendar and recaps, lab clock, compute, family tree (with suggested runs)
    settings/                   settings screen, server login screen, Agents (tokens and activity)
    not_found/                  shown for unknown URLs
  shared/
    formatters.dart             23.5M, 3h 12m, 0.412, axis tick labels, ...
    axis_scale.dart             round axis ticks, linear and logarithmic
    chart_settings.dart         log scale, steps/epochs
    clock.dart                  clockProvider: keeps elapsed times moving
    widgets/                    cards, charts, chart options, sparkline, histogram, agent badge,
                                confirm_dialog (confirm(), say()), keep_alive_tab
test/                           unit, widget, accessibility and server tests
logger/                         the Python logger (package `soliton`)
server/                         the server (package `soliton-server`); its layout is in server/README.md
docs/README.md                  index of the guides below
docs/getting-started.md         the app and how to use it, for people
docs/sherlock.md                using the logger on Sherlock
docs/for-agents.md              how Soliton works, for coding agents
skills/                         skills that make coding agents add monitoring
  claude-code/soliton/          for Claude Code
  codex/soliton/                for OpenAI Codex
  */scripts/monitor_solver.py   reports any program (a compiled solver) unchanged
tool/make_skill_zips.py         builds assets/skills/, the skills the app offers
tool/sherlock_check/            small Sherlock jobs that check the app's numbers
env.sh, pyproject.toml, uv.lock the project environment
```

### How data flows

```
Screen --watch--> Riverpod provider --calls--> RunRepository --> ApiRunRepository --> server
                        ^                                    \-> MockRunRepository (not connected)
                        |
          live_updates.dart invalidates what the server says changed
```

Screens never create data themselves. `runRepositoryProvider` picks the
server when you're connected, otherwise demo data (or nothing, with the
**Demo data** setting off, the default); everything refetches
when that changes. NaN and infinity travel as the strings `"NaN"`,
`"Infinity"` and `"-Infinity"`, since JSON has no such numbers.

The app keeps the last runs list of the server shown in its cache folder (at
most once a minute; not on the web), and shows it at the next start until
the server answers. Disconnecting deletes it.

Live updates reload what a changed run shows, once its last request is
answered, and the runs list at most every 5 s; a hidden tab catches up when
it's opened again.

Data providers retry a failed request 3 times, then show an error with a
Retry button. An unknown run or a rejected token is never retried.

`test/server_contract_test.dart` checks the app against a real server:

```bash
SOLITON_TEST_SERVER=http://127.0.0.1:8000 \
SOLITON_TEST_TOKEN=$(soliton-server --show-token) \
flutter test test/server_contract_test.dart
```

GitHub runs all of this on every push and pull request
(`.github/workflows/tests.yml`): the analyzer, the app's tests, the server's
on SQLite and PostgreSQL, the logger's, and the app against a real server
holding a demo run. A release waits for the same tests.

### Common changes

- **Add a chart for a new metric:** add its name to `MetricKeys` in
  `models/metric_series.dart`, then add a `LineChartCard` in
  `features/run_detail/tabs/metrics_tab.dart`. Metrics without a dedicated
  chart already show up under "Other metrics".
- **Add a setting:** a `NotifierProvider` with `Setting.boolean(...)` or
  `Setting.choice(...)` (see `features/settings/settings_providers.dart`);
  it is saved automatically. Settings that choose where data comes from
  (the server login, demo data) live in `data/providers.dart` instead.
- **Change colours:** `app/theme.dart` (seed colour and `ChartColors`).
- **Add a screen:** create a folder under `features/`, register its route in
  `app/router.dart` and add its path to `app/routes.dart`.
- **Bump the version:** change `version:` in `pubspec.yaml` and `appVersion`
  in `app/constants.dart` (a test checks they match).

## Packages

| Package | Used for |
|---|---|
| `material_ui` | Material widgets (replaces the deprecated `package:flutter/material.dart`) |
| `fl_chart` | Line and bar charts with touch tooltips |
| `flutter_riverpod` | State management and data providers |
| `go_router` | Navigation |
| `http` | Requests to the server |
| `web_socket_channel` | Live updates |
| `path_provider` | The cache folder, for the last runs list |
| `shared_preferences` | Saved settings and the server address |
| `flutter_secure_storage` | The server token, in the Keychain or Keystore |

Small visuals (sparklines, histograms) use plain `CustomPainter`s instead of a
chart library, which keeps lists fast.

The run detail tabs switch by tapping the tab bar, not by swiping: a swipe
would otherwise win over dragging a chart to read its values.

The server token is kept apart from the other settings, in the platform's
secure storage (`lib/data/services/token_store.dart`):

- **iOS:** the Keychain, readable after the first unlock and on this device
  only: not synced to iCloud, not restored to another device.
- **Android:** encrypted with a key in the Android Keystore. Auto Backup
  leaves the encrypted file out (`android/app/src/main/res/xml/`).
- **macOS:** the login keychain. The app is ad-hoc signed without a team,
  so it can't use the newer data-protection keychain. After a rebuild the app
  has a new signature, and macOS may ask again to allow keychain access.
- **Web: not secure.** Browsers have no secure store: the token is encrypted
  with a key kept beside it in localStorage, so anything that can run script
  on the page, or read the browser profile, can read it. It also only works
  over HTTPS or on localhost; elsewhere the token isn't saved, and the app
  asks for it again after a reload. A server lets the web app in only from
  this computer (`http://localhost`) unless `SOLITON_CORS_ORIGINS` names
  the address it is served from ([CORS](server/README.md#cors)).

Older versions kept the token in the plain settings; the app moves it on the
first start and deletes the old copy. Disconnecting deletes it everywhere.

## Roadmap

1. ~~UI skeleton on demo data~~
2. ~~Python logger: PyTorch hooks for activations and gradients, batched uploads~~
3. ~~Server: FastAPI + Postgres, WebSocket for live updates~~
4. ~~`ApiRunRepository` in the app, live charts, login (server address + token)~~
5. ~~Notifications: in-app alerts, and push through ntfy~~
6. ~~Saved settings, log scale, step/epoch x-axis, compare runs~~
7. ~~The server token in the Keychain/Keystore~~
8. ~~Slurm: job times, queued jobs (`soliton sbatch`, `soliton queue`), the
   time-limit alert, Resources (right-sizing), continued runs over several jobs~~
9. ~~Control and safety: Stop from the app, a separate job token, rotating the
   main token, database migrations, deleting runs~~
10. ~~Several servers, and all of them in one list; the settings that differ
    in Compare; Reproduce (code version, command, job script)~~
11. ~~Training-health alerts (NaN or diverging loss, exploding gradients) and
    an alert when a queued job starts~~
12. ~~Reading runs back into Python for analysis and figures
    (`soliton.runs(...)`: settings, full-resolution metrics, summary tables)~~
13. ~~Storage: each run's share of the database, thinning or deleting old
    runs, giving the space back~~
14. ~~Logging pictures the job draws (`run.log_image`)~~
15. ~~Backing up the server's data (`soliton-server --backup`, Download a
    backup)~~
16. ~~Hosting: ready for Heroku, and a guide for VMs (Oracle, Azure, AWS,
    Google Cloud) and your own computer~~
17. ~~Overview: all your work over a period (totals, a calendar with week
    and month recaps, the lab clock, compute by project, a family tree of
    each project's runs)~~
18. ~~Agents: their own tokens, `soliton mcp`, badges on the runs they
    start, notes on runs, the board as a work queue, suggested runs,
    `soliton doctor`, the skills to download from Settings → Agents~~
19. Agents that react to runs instead of launching and forgetting:
    - `soliton wait <run> --until finished|crashed|diverged|started`, which
      blocks on the server's live updates and exits with a code per outcome
    - webhooks on the alerts the server already sends (finished, crashed,
      diverged, time limit, job started), e.g. to wake a scheduled agent
    - **Hand to agent** on a crashed run in the app: a card or a prompt with
      the crash bundle, so you can triage from your phone
20. You stay in control of autonomous work:
    - approving launches from the phone (`soliton sbatch --await-approval`
      shows the script, resources, estimated cost and the agent's reason)
    - budgets per project in GPU-hours or dollars; runs past the budget
      wait for approval
    - steering beyond Stop (`run.commands()`): checkpoint now, evaluate
      now, change the learning rate
21. Studies run by an agent, from **Scaling law** and **Sweep** buttons on a
    run or a family-tree node:
    - a setup sheet with defaults: what to scale (model size, data,
      compute) and how many sizes, or which hyperparameters and their
      ranges; the metric; a budget cap with the estimated cost; the agent
    - a study on the server (settings, budget, linked runs, result); runs
      join it through `SOLITON_STUDY`; MCP tools `get_study`,
      `update_study`, `list_studies`; a procedure for each in the skills
      (same recipe across sizes, learning rate retuned per size; coarse
      random search, then refine; stop clearly bad runs early)
    - a study page: progress and budget used; for a scaling law, the metric
      against parameters or compute on log axes with the fitted power law
      (computed by the app, not the agent), its exponent and an
      extrapolation; for a sweep, the Sweep views, which settings matter,
      the best settings and "Make this the baseline"
    - phases: (1) studies, tools and views, with the agent working its
      cards when asked or on a `/loop`; (2) `soliton agent watch`, which
      starts `claude -p` or `codex exec` on your machine when a study is
      assigned, for one-click studies; (3) early stopping and enforced
      budgets (with 20)
    - Soliton still calls no AI model: the button makes a card, and your
      agent does the work
22. Next ideas: accounts for several people,
    native push (APNs/FCM), signing the Apple apps with a developer team

## License

MIT: see [LICENSE](LICENSE). The bundled fonts keep their own licence, the
SIL Open Font License (`assets/fonts/OFL-*.txt`).
