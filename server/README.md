# soliton-server

Stores the training runs that the `soliton` logger sends, and serves them
to the Soliton app, with live updates over a WebSocket.

FastAPI, SQLAlchemy, and SQLite or PostgreSQL. One process; no other services.

## Running it locally

From the project root (see the main README for `env.sh`):

```bash
source env.sh
soliton-server                  # http://127.0.0.1:8000, this computer only
soliton-server --show-token     # the token for the logger and the app
soliton-server --backup ~/soliton-backups/   # a copy of the database (see Backups)
```

Paste that token into the app (Settings → Server). On each machine that runs
jobs, `soliton setup --server <address>` (from the logger) asks for a token,
checks it with this server and saves it in `~/.soliton_env`; for clusters,
give it the app's job token (Settings → Advanced security) rather than this
one.

Without `SOLITON_TOKEN`, the server makes a random token on first start and
keeps it in `$SOLITON_DATA_DIR/token` (an empty one is replaced). A token
shorter than 16 characters is refused. The database is
`$SOLITON_DATA_DIR/soliton.db` (SQLite). The folder and everything the
server writes there are readable by you only. With `env.sh`, that folder is
`.data/` in the project.

To use the app on a phone on the same network, listen on all addresses and
use your computer's local IP in the app, e.g. `http://192.168.1.20:8000`:

```bash
soliton-server --host 0.0.0.0
```

## Settings

All from environment variables:

| Variable | Default | Meaning |
|---|---|---|
| `SOLITON_TOKEN` | generated, in `token` | The API token (send as `Authorization: Bearer ...`) |
| `DATABASE_URL` or `SOLITON_DATABASE_URL` | SQLite in the data folder | e.g. `postgresql://user:pass@host/db` |
| `SOLITON_DATA_DIR` | `./soliton-data` | Where the SQLite database and token live |
| `SOLITON_LISTEN_HOST`, `PORT` | `127.0.0.1`, `8000` | Address and port (also `--host`, `--port`) |
| `SOLITON_STALE_MINUTES` | `10` | A live run silent this long is marked crashed ("lost contact"); one silent past its Slurm job's time limit is marked a minute after it ("Stopped by its Slurm time limit"). After the server itself was away (restarted, or its computer slept), runs get 3 minutes to report back first |
| `SOLITON_CORS_ORIGINS` | pages from this computer | Web pages allowed to read the API's answers in a browser (comma-separated), e.g. the web app's address; see [CORS](#cors) |
| `SOLITON_NTFY_URL` | off | Push notifications, e.g. `https://ntfy.sh/<long-random-topic>` |
| `SOLITON_NTFY_TOKEN` | none | Access token for a protected ntfy topic |
| `SOLITON_NTFY_DETAILS` | `1` | `0`: notifications don't name the run or quote its error ("A run crashed"), for a topic others may read |
| `SOLITON_TLS_CERT`, `SOLITON_TLS_KEY` | off | Serve https with this certificate and key (PEM; also `--tls-cert`, `--tls-key`) |
| `SOLITON_MAX_BODY_MB` | `128` | Larger requests are refused (413); without a good token, anything over 64 KB is (401) |
| `SOLITON_THIN_AFTER_DAYS` | off | Thin out runs this many days after they end (checked hourly; see Storage below) |
| `SOLITON_NOTIFY_ON` | `finished,crashed,time-limit,health,job-started` | Which events send a push notification (`time-limit`: a live run that, at its pace, won't finish before its Slurm time limit, once per job; `health`: the logger saw training go wrong; `job-started`: a job queued with `soliton sbatch`, or one that waited 10 minutes or more, started) |

## Storage

The server keeps everything a run logged: about 50 bytes per logged value
(100 on PostgreSQL), more for layer statistics, and the size of each field snapshot (a 2D one is
50 to 100 KB). Raw data never comes here, so it stays small next to what a
computation writes, but long runs logging every step, or many field
snapshots, add up. The app's **Settings → Storage** shows the database's
size and each run's share (`GET /api/storage`), and keeps it in check:

- **Thin out** an ended run (`POST /api/runs/{id}/thin`), or every run that
  ended more than N days ago (`POST /api/storage/thin?olderThanDays=N`, or
  by itself with `SOLITON_THIN_AFTER_DAYS`): each curve, metrics and layer
  statistics, keeps 1,000 points chosen as the app's charts choose them
  (spikes and NaN survive; a layer's four curves share its 1,000 steps), and each field, picture, curve and validation
  summary its latest step only. It looks the same in the app; `soliton.runs()` gets
  those 1,000 points instead of every one. It can't be undone. A live or
  queued run is refused (409).
- **Delete** old runs at once (`POST /api/storage/delete` with
  `{"runIds": [...]}`, the app's "Delete old runs"): the given runs and
  everything they logged go in one transaction. A run that is live or
  queued by then is kept, and an unknown id passed over; both count as
  `skipped`. The app picks the runs (the oldest N, or those that ended
  before a date) and names them before asking. An older server answers
  404, and the app then deletes the runs one at a time
  (`DELETE /api/runs/{id}`).
- **Give back** the space (`POST /api/storage/compact`): deleted and thinned
  data leaves free space inside the database file, which new data reuses,
  but the file only shrinks when SQLite rewrites it (VACUUM). Uploads wait
  while it runs, a minute or so on a large database. PostgreSQL reuses freed
  space for new data but keeps it, and hosts like Heroku count it against
  the plan: there it runs `VACUUM (FULL, ANALYZE)` on each of Soliton's
  tables (uploads to a table wait while it is rewritten, seconds for most; a
  table it can't lock within 15 seconds is left for next time). The free
  space `GET /api/storage` reports is then an estimate from PostgreSQL's
  statistics (nothing is scanned), leaning low; the app offers Give back
  once it is a tenth of the database or more.

## Backups

Every run the server knows lives in its database, and nothing copies it by
itself: back it up, more so once results are read straight from the server
(`soliton.runs()`). A backup holds everything the runs logged, plus the
hashes of the main and job tokens (not the tokens): keep it as private as
the database.

- **`soliton-server --backup PATH`** copies the SQLite database to PATH: a
  folder (the copy is named like `soliton-2026-11-15-093012.db`) or the
  path of a new file. It is safe while the server runs (SQLite's online
  backup: a consistent snapshot of one moment, while uploads carry on),
  checks the copy, makes it readable by you only, and never overwrites a
  file. It finds the database as the server does (`SOLITON_DATA_DIR` or
  `SOLITON_DATABASE_URL`) and creates nothing else.
- **From the app**: Settings → Storage → **Download a backup**
  (`GET /api/storage/backup`, main token only) sends the same copy: to the
  Downloads folder on a Mac, the share sheet on an iPhone (Save to Files,
  AirDrop), Android's "Save to…" screen (Downloads, Drive), a download in
  a browser. On a Mac or Linux the saved file is readable by you only. The
  app's own temporary copy is removed once it is saved. The server makes it next to the
  database, refuses if the disk hasn't room for it, and removes it from the
  disk as it sends it, so nothing is left behind even if the download stops.

Keep at least one copy off the machine the server runs on (another disk,
your laptop, a cloud folder), so one failure can't take both. For a copy
every day, add a line to `crontab -e` on the server's machine, then copy
that folder elsewhere:

```bash
0 3 * * * cd /path/to/ModelsAPP && SOLITON_DATA_DIR=.data .venv/bin/soliton-server --backup "$HOME/soliton-backups/"
```

Old copies stay until you remove them, e.g.
`find ~/soliton-backups -name 'soliton-*.db' -mtime +30 -delete`.

**Restoring**: stop the server, move its `soliton.db` (and any
`soliton.db-wal`, `soliton.db-shm`) aside, put the backup in its place as
`soliton.db`, and start it. To move the server, start one elsewhere with
`SOLITON_DATA_DIR` set to a folder holding the backup as `soliton.db`. Runs
logged after the backup aren't in it: `soliton sync --all` on the jobs' run
folders sends them again, whole (plain `sync` sends only what a run hasn't
sent before, and these were). That also brings back runs you deleted whose
folders are still there. A restored server uses its own token (its token
file or `SOLITON_TOKEN`; `--show-token`), so devices connect with that; a
job token from before still works.

**PostgreSQL**: `--backup` and the app's button point you to `pg_dump`:

```bash
pg_dump --format=custom "$DATABASE_URL" > soliton.dump          # back up
pg_restore --clean --dbname "$DATABASE_URL" soliton.dump        # restore
```

A hosted PostgreSQL usually keeps its own backups as well.

## Push notifications (ntfy)

[ntfy](https://ntfy.sh) delivers real push notifications to its free iOS and
Android apps, without an Apple or Google developer account:

1. Install the ntfy app on your phone and subscribe to a topic with a long,
   random name (anyone who knows a topic on the public server can read it).
2. Start the server with `SOLITON_NTFY_URL=https://ntfy.sh/<that-topic>`.

You get "resnet50 finished" or "resnet50 crashed: CUDA out of memory" with
the app closed. For privacy, run your own ntfy server and set
`SOLITON_NTFY_TOKEN`.

## Putting it on the internet

The logger on a cluster and the app on your phone both need to reach the
server, so it has to run somewhere public, with HTTPS.
[docs/hosting.md](../docs/hosting.md) walks through each option step by
step (Heroku, Oracle, Azure, AWS, Google Cloud, your own computer) and
compares their costs. In short:

- **A small cloud VM** (any provider):
  `uv tool install "git+https://github.com/selimamar/soliton#subdirectory=server"`
  (for PostgreSQL rather than SQLite:
  `uv tool install "soliton-server[postgres] @ git+https://github.com/selimamar/soliton#subdirectory=server"`), set
  `SOLITON_TOKEN` to a long random string, run
  `soliton-server --host 127.0.0.1` as a service, and put
  [Caddy](https://caddyserver.com) in front for automatic HTTPS
  (`reverse_proxy 127.0.0.1:8000`; it forwards WebSockets as is).
- **A hosting platform** that runs Python apps: start command
  `soliton-server --host 0.0.0.0` (it reads `PORT`), and a managed
  PostgreSQL in `DATABASE_URL` (`postgres://` URLs are accepted). Set
  `SOLITON_TOKEN`; don't rely on the generated one, as the disk may not
  persist. **Heroku** works with the repository as it is: the root
  `Procfile` has the start command, and Heroku installs the server and its
  PostgreSQL driver from the root `pyproject.toml` and `uv.lock` (the
  `soliton-workspace` project there exists for this), with the Python
  version in `.python-version` and the app's files left out by
  `.slugignore`.

Run a single process: live updates are pushed from memory, and recently read
curves are kept in it (up to about 115 MB), so several workers wouldn't see
each other's changes. What the lists show of long curves that ended (their
preview, latest and lowest value) is also saved in the database, so the
first runs list after a restart needn't read every point again. Nothing else should write to the database while the
server runs. Tables are created, and existing
databases upgraded, on startup ([Database migrations](#database-migrations)).

### CORS

`SOLITON_CORS_ORIGINS` says which web pages may read the API's answers in
a browser. Only the web build of the app needs it; the phone and desktop
apps, the logger and `curl` ignore it, and nothing changes in your browser.

- **Unset (the default):** pages served from this computer only
  (`http://localhost`, `127.0.0.1` or `[::1]`, any port), such as
  `tool/run_web.sh` at `http://localhost:8787`. No website on the internet
  can read the server's answers in your browser, nor see that it is there.
- **The web app's address**, exactly as in the address bar, when it is
  served from elsewhere: `SOLITON_CORS_ORIGINS=https://soliton.example.com`.
  The list replaces the default: add `http://localhost:8787` too to keep
  that one.
- **`*`:** any website. Not a hole on its own (every answer but
  `/api/health` needs the token, which a browser never sends by itself),
  but it would turn a later mistake (trusting local requests, or a cookie)
  into one any website could use. The server warns about it at startup.

The startup lines say which pages are allowed. A web app the server
doesn't allow can't tell that from a server that is down (the browser hides
why), so its "Can't reach the server" names this variable and the page's
address.

## A separate token for jobs (optional)

By default one token does everything, and it ends up in job scripts and env
files on clusters. Turn on **Settings → Advanced security → Separate token
for jobs** in the app and the server makes a second token, shown once in
the app, for jobs: it can create and update runs, send their events,
describe datasets and list queued jobs (`soliton queue`), and nothing else.
It can't read what was logged, change tags and notes, delete anything or
follow live updates. What it can do is what a logger does, so someone with a
leaked cluster file could still add runs, but not read, change or delete
the ones there. Its answers carry nothing back either: `PUT /api/runs/{id}`
gives it only `{"id", "status"}`, `PUT /api/datasets/{id}` only `{"id"}`, and
its list of queued runs only which Slurm job each is (id, name, project,
host, start, `system.slurm` and `system.agent`), not notes, tags or
settings.

With the job token, a run that exists can only be changed with its **run
key** (`X-Run-Key` on `PUT /api/runs/{id}` and its events): a random key the
logger makes when the run starts, keeps in the run's folder
(`soliton-runs/<id>/key`, readable by you only) and sends with every
request. The server keeps its SHA-256 hash. A job continuing the run from
the same folder (`init(id=...)`) finds it; from elsewhere, copy that file or
set `SOLITON_RUN_KEY`. `soliton sbatch --id` makes it where the job will
look. Without the key, a job token gets 403. Exceptions: `soliton queue` may
update what Slurm says of a queued placeholder from `soliton sbatch` (which
has no key), but not which job it is (`jobId`, `arrayJobId`, `cluster`), its
host or anything else, and end one that left the queue; a queued run that
has a key (`soliton sbatch --id`) needs it here too, and `soliton queue`
sends it when run from the folder that holds it. A run logged before keys
(no key stored) may be changed while it is queued, live or only out of
contact, and the first key its logger sends becomes its key; a run that
starts in a queued placeholder's Slurm job takes its place (and its tags,
note and board-card links), never that of a run that ran before or has a key
of its own. What a leaked job token can still do to
keyless placeholders: end them, or have a run of its own take one's place.
The main token may change any run. Put it in
place of `SOLITON_TOKEN` on your clusters and keep the main token on your
own devices. The server keeps only its SHA-256 hash (in the database, so
it survives restarts); "New job token" replaces it, and turning the setting
off makes jobs need the main token again.

## Tokens for coding agents (optional)

**Settings → Agents → New agent token** in the app (or `POST
/api/agent-tokens` with the main token) makes a token for one coding agent,
shown once, starting with `sa_`: with a name, the agent's provider
(`anthropic`, `openai`, `google`, ...; "Claude Code" and "codex" are
understood), the project it works in, and its access:

- **read**: everything the app reads (runs, metrics, output, fields,
  datasets, the board, suggestions, agent activity), plus the reads made for
  agents: `/bundle`, `/checks`, `/similar`.
- **agent**: also writes notes on runs (kept apart from the person's own),
  adds board cards and changes them with `PATCH` (notes are appended,
  signed; nothing is replaced or removed), and suggests runs.

No agent token can delete anything, stop runs, edit tags, log runs (that is
the job token's or main token's work), follow live updates or touch tokens:
those answer 403 with what it can do instead. Deleting it (`DELETE
/api/agent-tokens/{id}`, or in the app) stops it at once; cards assigned to
it stay, marked as a removed agent. The server keeps its SHA-256 hash and
when it was last used. Everything agents do (runs started by an agent, as
the logger says; notes; card changes; suggestions) goes in the activity list
(`/api/agent-activity`, the latest 1,000).

An agent using the main token may say who it is with `X-Soliton-Agent`
(provider), `X-Soliton-Agent-Name` and `X-Soliton-Agent-Project` headers
(`soliton mcp` does): taken as given, for the activity list only.

## Rotating the main token

If the main token may have leaked, **Settings → Advanced security → New main
token** in the app (or `POST /api/token/rotate`) makes a new one, shown once:
the old one stops working at once, live connections made with it are
closed, and the app you did it from switches over. The server keeps the new
token's hash in its database, with the hashes of every token rotated away,
which are never accepted again. If the token came from the data folder's
`token` file, the file is rewritten (so `--show-token` stays right). If it
came from `SOLITON_TOKEN`, that variable is now stale: set it to the new
token (a different value you set on purpose replaces the rotated one).

Agent tokens and the job token are separate, and keep working after a new
main token, unless you also tick **Also revoke agents' tokens and the job
token** in the app (`{"revokeOthers": true}` in the request's body):
whoever had the old main token could have made tokens of their own. The
answer says what went: `"revoked": {"agentTokens": n, "jobToken": true}`.

## API

After 20 wrong tokens in a minute from one address, wrong tokens from it
get 429 for the rest of that minute (a request without a token doesn't
count). A right token still gets in: many clients can share an address (a
cluster's NAT, a host's router), and one job still using a rotated-away
token mustn't lock out the rest. A request over 64 KB must have a good token
before the server reads it.

Every endpoint except `/api/health` needs `Authorization: Bearer <token>`:
the main token, or, where marked, the job token (refused with 403
elsewhere).
Field names and shapes are exactly what the app's models read (`fromJson` in
`lib/models/`). Non-finite numbers travel as the strings `"NaN"`,
`"Infinity"` and `"-Infinity"`. Answers over 1 KB come gzip-compressed to
clients that accept it (backup downloads excepted).

| Method and path | What it does |
|---|---|
| `GET /api/health` | `{"status": "ok", "version": ...}`, public |
| `GET /api/session` | Checks the token; `jobToken`: whether a job token is set |
| `POST /api/token/rotate` | A new main token, `{"token": ..., "revoked": {...}}`, shown this once; the old one stops working. Body `{"revokeOthers": true}` (optional): every agent token and the job token too |
| `POST /api/job-token` | Makes a new job token (replacing any), `{"token": ...}`, shown this once |
| `DELETE /api/job-token` | Removes the job token |
| `GET /api/runs?status=&scripts=true` | All runs (or those with that status), newest first, each with a 60-point loss preview and only its model's class and parameters (`architecture` with all layers as one; `GET /api/runs/{id}` has its layers and network diagram). `scripts=false`, as the app asks, leaves out each run's job script and packages. Job token: `status=queued` only |
| `GET /api/runs/{id}` | One run (404 if unknown) |
| `PUT /api/runs/{id}` | Creates or updates a run's description (the logger does this). `queued: true` for a job still waiting (`soliton sbatch`); with `updateOnly: true`, 404 instead of creating it. Job token too |
| `POST /api/runs/{id}/stop` | Asks a live run to stop (the app's Stop button); 409 if it isn't live. Its logger's next upload hears `{"stop": true}` |
| `PATCH /api/runs/{id}` | Sets its `tags` and/or `notes` (the app does this; below) |
| `DELETE /api/runs/{id}` | Deletes a run and its data |
| `POST /api/runs/{id}/events` | A batch of events from the logger (below); answers `{"accepted": n}`, plus `"stop": true` once the run was asked to stop. Job token too |
| `GET /api/runs/{id}/metrics?maxPoints=1000` | Every metric, downsampled keeping spikes and NaN |
| `GET /api/runs/{id}/layers?maxPoints=500` | Per-layer statistics, in model order |
| `GET /api/runs/{id}/grad-norms` | Each layer's latest gradient norm |
| `GET /api/runs/{id}/fields` | The logged fields: each one's shape and steps, with error statistics |
| `GET /api/runs/{id}/fields/snapshot?name=u&step=1200` | One field snapshot (the latest without `step`) |
| `GET /api/runs/{id}/evals` | Validation-set summaries (`run.log_eval`), per name and step |
| `GET /api/runs/{id}/curves` | Curves (`run.log_curve`), per name and step |
| `GET /api/runs/{id}/images` | Pictures (`run.log_image`), per name: each step's `width`, `height` and `caption`, without the pictures |
| `GET /api/runs/{id}/images/snapshot?name=...&step=...` | One picture: `format`, `width`, `height`, `caption` and `data` (base64); the latest without `step` |
| `GET /api/runs/{id}/output` | The last 1,000 lines the script printed: `{"lines": [...], "total": 52341}`. A run continued by another process keeps the earlier one's lines before the new ones |
| `GET /api/datasets` | Every dataset, most recently updated first, without previews |
| `GET /api/datasets/{id}` | One dataset, with its previews, `madeBy` and `usedBy` |
| `PUT /api/datasets/{id}` | Registers or updates a dataset (the logger does this). Job token too |
| `DELETE /api/datasets/{id}` | Forgets a dataset (the files are not touched) |
| `GET /api/board?assignedTo=me` | The app's to-do cards kept on this server, by project, column and position (below), each with its `assignee` (`{id, name, provider, project}` of an agent token, `removed: true` once deleted, or null). `assignedTo`: a token id, or `me` (an agent token's own). Agent tokens too |
| `PUT /api/board/{id}` | Adds a card or replaces it whole (the app makes its id; `assignee`: an agent token's id). An agent token (agent access) may only add cards: 409 for one that exists |
| `PATCH /api/board/{id}` | An agent's change to a card: `column`, `title`, `note` (appended to the notes, signed and dated), `check` (`{item text: done}`), `addChecklist`, `addLinks`. Main token or agent access |
| `DELETE /api/board/{id}` | Removes a card (already gone counts as done) |
| `GET /api/metrics/latest?names=val/rel_l2,perf/inference_s` | For sweeps: `{run id: {metric: {latest, min}}}`, up to 20 names |
| `GET /api/runs/{id}/metrics/points?name=train/loss&after=-1&limit=10000` | Every value of one metric, not downsampled, a page at a time (up to 50,000): `{name, steps, values, next}`; pass `next` as `after` for the next page (`null` on the last). For `soliton.runs()` |
| `GET /api/runs/{id}/metrics/summary` | Each metric the run logged: `count`, `first`, `final` (with steps) and its finite `min` and `max` with their steps |
| `GET /api/storage` | The database's size (`engine`, `bytes`, `free`: about what a compact would give back, estimated on PostgreSQL) and each run's estimated `bytes`, `points`, `layerPoints`, `snapshots` and `thinnedAt`, largest first |
| `POST /api/runs/{id}/thin?maxPoints=1000` | Thins out an ended run (see Storage): `{run, freed}`; 409 for a live or queued run |
| `POST /api/storage/thin?olderThanDays=30` | Thins every run that ended longer ago: `{thinned, freed}` |
| `POST /api/storage/delete` | Deletes the runs in `{"runIds": [...]}` (1 to 10,000) in one transaction (see Storage): `{deleted, freed, skipped}`; live and queued runs and unknown ids are skipped. Main token only |
| `POST /api/storage/compact` | Gives freed space back to the disk (SQLite's VACUUM, or VACUUM FULL of each table on PostgreSQL): the database's size `before` and `after` |
| `GET /api/storage/backup` | A consistent copy of the whole SQLite database, as a file (`application/vnd.sqlite3`, see Backups); main token only. 409 with the reason for PostgreSQL, a full disk, or while another backup is being made |
| `GET /api/agent-tokens`, `POST /api/agent-tokens`, `DELETE /api/agent-tokens/{id}` | Agent tokens (above): list them (`id`, `name`, `provider`, `project`, `access`, `createdAt`, `lastUsedAt`), make one (`{name, provider, project, access}`; the answer has `token`, shown once), delete one. Main token only |
| `GET /api/agents/me` | Who the token is: `access` (`main`, `read` or `agent`), `tokenId`, `name`, `provider`, `project` |
| `GET /api/agent-activity?limit=100&tokenId=&project=` | What agents did, newest first: `at`, `agent`, `provider`, `project`, `action` (`run-started`, `run-note`, `card-created`, `card-updated`, `suggested`), `targetKind`, `targetId`, `summary` |
| `POST /api/runs/{id}/agent-notes` | An agent's note on a run, `{text}` (up to 4,000 characters; the latest 50 per run are kept). The run's JSON lists them in `agentNotes`. Main token or agent access |
| `GET /api/runs/{id}/bundle` | Everything about how a run is doing or how it ended, in one answer: `run` (its JSON without the architecture), `parameters`, `system`, `repro`, `output` (the last 80 lines), `metrics` (each one's summary and its last 10 `[step, value]`), `checks` |
| `GET /api/runs/{id}/checks` | What its monitoring is missing, worst first: `id`, `level` (`warning` or `info`), `title`, `detail`, `fix` (no total steps, Stop ignored, a job that never got SIGTERM, no validation metric, logging at every step, the model not described, uncommitted changes, ...) |
| `GET /api/runs/{id}/similar?limit=5&sameProject=true`, `POST /api/similar` | The runs with the closest settings (fewest that differ, newest first on ties) to this run's, or to `{config, project, limit}`: `id`, `name`, `status`, `differences`, `changes` (`"width 32 → 64"`), and its best `metric` (`val/rel_l2`, else `val/loss`, else `train/loss`) |
| `GET /api/suggestions?project=&status=open` | Runs agents suggested: `parent`, `changes` (setting → new value, `""` removes it), `reason`, `status` (`open`, `accepted`, `dismissed`), `cardId`, `agent` |
| `POST /api/suggestions` | An agent suggests a run, `{parent, changes, reason, project}`. Main token or agent access |
| `PATCH /api/suggestions/{id}` | The person's answer, `{status: "accepted" or "dismissed", assignee}`: accepting adds a card in To do on its project's lane, assigned to `assignee` (default: the agent that suggested it), linked to the parent run: `{suggestion, card}`. Main token only |
| `WS /api/live` | Live updates (below) |

**Events** (`POST .../events` with `{"events": [...]}`, up to 5000 per batch):

```json
{"type": "metrics", "step": 1200, "epoch": 3, "time": "2026-11-12T09:00:00Z",
 "values": {"train/loss": 0.41, "val/accuracy": "NaN"}}
{"type": "layers", "step": 1200, "layers": [{"layerName": "conv1",
 "activationMean": 0.1, "activationStd": 0.9, "gradNorm": 0.02, "deadFraction": 0.1,
 "activationHistogram": {"min": -2, "max": 3, "counts": [1, 5, 9], "zeroCount": 40}}]}
{"type": "field", "step": 1200, "name": "vorticity", "shape": [128, 128],
 "originalShape": [256, 256], "min": -3.1, "max": 2.8, "prediction": "<base64>",
 "target": "<base64>", "stats": {"relL2": 0.031, "rmse": 0.02, "maxError": 0.4}}
{"type": "field", "step": 1200, "name": "u", "shape": [64, 64], "frames": 20,
 "times": [0.1, 0.2, ...], "frameStats": {"relL2": [0.01, 0.012, ...]}, ...}
{"type": "field", "step": 1200, "name": "layers/blocks.0", "kind": "layer",
 "layer": "blocks.0", "position": 1, "reduction": "mean of 32 channels",
 "layerShape": [32, 64, 64], "shape": [64, 64], "target": null, ...}
{"type": "output", "start": 120, "lines": ["epoch 3: loss 0.41", "Traceback ..."]}
{"type": "status", "status": "crashed", "message": "RuntimeError: CUDA out of memory"}
{"type": "status", "status": "crashed", "diverged": true,
 "message": "Diverged at t = 0.83: energy is NaN"}
{"type": "health", "kind": "nan", "step": 1234,
 "message": "train/loss is NaN at step 1,234"}
{"type": "image", "step": 1200, "name": "phase portrait", "format": "png",
 "width": 800, "height": 600, "caption": "epoch 3", "data": "<base64 PNG>"}
```

`image` is a picture the script drew (`run.log_image`): a PNG or JPEG file,
base64, up to 8 MB and 8192 pixels a side; anything else is refused (422).
The size is read from the file's own header (what the app decodes), not
taken from `width` and `height`, so a small, very compressible file can't
pass off a huge picture that would run the app out of memory.

`health` is a training problem the logger saw: `kind` is `nan` (a loss
turned NaN or infinite), `divergence` (a training loss climbed back up) or
`gradient` (the gradient norm blew up). Kept once per kind and step; the
first time, while the run is live, it raises a `health` alert: at most one
per run and kind an hour, so a writer sending one per step can't push a
notification per step.

**Simulations** (`soliton.simulate`) are runs whose description has a
`simulation` entry: `{"tEnd": 10, "cflLimit": 1, "monitor": "energy"}`
(all optional). Their values are ordinary metrics, the simulated time the
metric `sim/t`. A run reads back with `simulation` set to that entry plus
`time` (the latest `sim/t`), `preview` (the monitored value, downsampled)
and `diverged`; training runs have `"simulation": null`. They're kept in
their own table, so older databases get them without a migration.

**Datasets** are described, not uploaded: `PUT /api/datasets/{id}` takes
`name`, `version`, `description`, `samples`, `splits`, `sampleShape`,
`sizeBytes`, `files`, `format`, `location`, `host`, `source`,
`fingerprint`, `system`, `madeBy` (a run id), `variables` (name,
description, unit, shape, dtype, min, max, mean, std) and up to 8
`previews` (1D or 2D, at most 96 points per axis, encoded like field
snapshots: `{"name", "shape", "min", "max", "data"}`). A run's description
may list `datasets` (ids) it trains on; they read back on the run, and on
each dataset as `usedBy`. A run may name a dataset before it is registered.
Dataset changes are pushed live as `{"type": "dataset", "event":
"updated", "datasetId": ...}`.

**The board** (the app's Board section): to-do cards, main token only.
The app pools the cards of every server it knows into one board, so each
server keeps only the cards saved on it. A card is `{"title", "project",
"column", "position", "notes", "checklist", "links", "tag", "due"}`:
`column` is `ideas`, `todo`, `running` or `done`; `position` orders cards
within a project and column; `checklist` is up to 100 `{"text", "done"}`;
`links` up to 50 `{"kind": "run" | "dataset", "id", "server"}`, where
`server` is the address of the server the run or dataset is on, empty for
this one; runs with the card's `tag` belong to it without being linked;
`due` is a day, `"2026-11-18"`. Answers add `id`, `createdAt` and
`updatedAt`. Changes are pushed live as `{"type": "board", "event":
"updated" | "deleted", "cardId": ...}`. The table is new, so existing
databases get it on start without a migration.

**Field snapshots** (`run.log_field`, `run.log_rollout` and
`run.capture_layers` in the logger): each frame a 1D, 2D or 3D array of at
most 512 points per axis, row by row (the last axis fastest), frames one
after the other; at most 16,777,216 values in all (about 43 MB of JSON). Each value is a
little-endian unsigned 16-bit code: 0 is `min`, 65534 is `max`, 65535 is
NaN. `target` (the true field, same shape and scale) may be `null`. `stats`
are computed by the logger on the full-resolution arrays. A rollout has
`frames` > 1, `times` (one per frame) and `frameStats` (e.g. `relL2` per
frame). A layer snapshot has `kind: "layer"`, is named `layers/<layer>`, and
has `layer`, `position` (its order in the model), `reduction` (e.g. "mean of
32 channels") and `layerShape` (the layer's output for one sample). A
snapshot is keyed by run, field name and step, like a metric point.
`GET .../fields` lists output fields by name, then layers in model order,
then worst samples (`kind: "worst"`, named `worst/<field>/<rank>`, with
`sample` and `worstOf`) and Fourier weights (`kind: "weights"`, named
`weights/<parameter>`). Optional: `extent` (`[[start, end], ...]` per axis),
`axes` (names) and `spectrum` (`{"k": [...], "prediction": [...], "target":
[...]}`).

**Validation sets and curves**:

```json
{"type": "eval", "step": 1200, "name": "u", "count": 200,
 "stats": {"median": 0.03, "p90": 0.07, "max": 0.21, "nonFinite": 0},
 "histogram": {"edges": [0.005, ...], "counts": [3, ...]},
 "worst": [{"rank": 1, "sample": 17, "relL2": 0.21}]}
{"type": "curve", "step": 1200, "name": "error vs resolution", "x": [64, 128, 256],
 "y": [0.03, 0.033, 0.036], "xLabel": "Resolution", "yLabel": "Relative L2",
 "trainRange": [64, 64]}
```

Both are keyed by run, name and step, so a resent one replaces itself.

**Tags and notes** (`PATCH /api/runs/{id}` with `{"tags": ["baseline"], "notes": "..."}`;
leave a field out to keep it): up to 20 tags of 1–40 characters (trimmed,
each once ignoring case) and a note of up to 10,000 characters. Every run
response includes `tags` and `notes`. The logger's `tags=` and `notes=` only
set them when the run is created, so it never overwrites edits made in the
app.

**System**: the logger's run description includes `system`, what the run
trains on (machine, GPUs, CPU, memory, software versions, Slurm job; up to
20,000 characters of JSON). It is returned with every run (`null` from an
older logger) and replaced whenever the logger sends a newer one. GPU,
memory and CPU use are ordinary metrics named `system/...`.

A point is keyed by run, metric and step, so a resent batch replaces itself:
the logger can retry freely. A run marked "lost contact" comes back to life
when newer data arrives. The end of an earlier process, arriving after
another has taken the run over, doesn't end it.

What can never be stored is refused with 422, so a logger doesn't send it for
ever: on PostgreSQL a step, epoch or line number has to stay below
2,147,483,647 (on SQLite the limit is 2^63). NUL characters are left out of texts.

**Live updates**: connect to `/api/live`, send `{"type": "auth", "token": "..."}`
first (browsers can't set WebSocket headers, and a token in the URL would end
up in logs), get `{"type": "ready"}`, then one message per change:

```json
{"type": "run", "event": "updated", "runId": "...", "name": "...", "status": "live",
 "statusMessage": null, "currentStep": 1200, "totalSteps": 50000}
```

`event` is `created`, `updated`, `started` (a queued job's run began),
`finished`, `crashed`, `revived`, `time-limit` (won't finish before its Slurm
time limit), `health` (a training problem, the message says which),
`job-started` (its job left the queue: queued with `soliton sbatch`, or after
waiting 10 minutes or more; the message says how long) or `deleted`;
`"notify": false` marks one not to alert about (a queued job you cancelled).
Alerts are only raised for what just happened, not for a run uploaded later
(`soliton sync`).

Agent views get `{"type": "agent", "event": "tokens" | "activity" |
"suggestions"}` when those change (a note an agent writes on a run also
comes as that run's `updated`).

Besides what the logger sent, a run's JSON has `jobs` (each process that ran
it: `jobId`, `submittedAt`, `startedAt`, `endedAt`, `status`, `message`,
`startStep`, `endStep`), `resumedAtStep` (where its latest process took over),
`stopRequestedAt` (the app's Stop button, until it ends), `health` (the
latest 10 training problems, newest first: `kind`, `step`, `message`, `at`)
`thinnedAt` / `thinnedTo` (when it was thinned out, and to how many points
per curve; null if it keeps everything) and `agentNotes` (notes agents wrote
on it, oldest first: `seq`, `at`, `agent`, `provider`, `project`, `text`).
`system.agent` (`provider`, `name`, `project`), when the logger sends it, is
the coding agent that started the run.
The server sends `{"type": "ping"}` when idle (every 25 s), to keep proxies
from closing the connection. The app takes 60 s without any message as a
dead connection (one that never closed: the computer slept, the network
changed), as it does 30 s when it comes back on screen, then reconnects and
refreshes everything it shows. Interactive API docs are at `/docs` while the server runs.

## Code layout

```
src/soliton_server/
  app.py          creates the app: settings, startup, background checks
  auth.py         who may do what: main, job and agent tokens, failed attempts
  middleware.py   compression, the request size limit
  routes/         the API's addresses, a file per subject (runs, storage, datasets, board, ...)
  store/          what those do to the database: class Store, a file per subject
    briefs.py     what the runs list says of each run, kept in memory
  agents.py       agent tokens, activity and suggested runs
  series.py       curves kept in memory, and choosing which points to show
  db.py           the tables
  migrations.py   bringing older databases up to date
  schemas.py      what requests and answers look like
  live.py, notify.py, backup.py, config.py, cli.py
```

## Database migrations

Updating the server keeps everything already stored. On every start it
creates any new tables and runs the migrations (`src/soliton_server/migrations.py`)
that the database hasn't had yet, in order; the database records its version
in a `schema_version` table. A database from before migrations existed counts
as version 0. A database a newer server already upgraded is refused, with a
message to update the server, rather than used with a layout this one doesn't
know.

SQLite databases made before metric and layer points were stored by their key
are also rewritten once, on the first start after the update: about half the
size, in seconds for millions of points. The server answers once it is done.
It needs free disk space of twice the database's size; without it, or if
anything goes wrong, the database stays as it was, works as before, and the
next start tries again. Older servers can still open the rewritten file.
PostgreSQL is left alone.

To change an existing table: change its model in `db.py`, and append a
`Migration` with the next version doing the same to existing databases (for
example `add_column(connection, "runs", Column("color", String(16), server_default="none"))`).
Never edit or reorder released migrations. A new table needs none.

## Tests

```bash
source env.sh && pytest server/tests
```

(`pytest` alone, in the repository's root, runs the logger's tests too.)
The API's tests are in a file per subject (`test_runs_api.py`,
`test_storage_api.py`, ...) and share `helpers.py`.

Each API test runs on SQLite and on PostgreSQL. PostgreSQL comes from the
`pgserver` package in `.venv`; if it can't start (on macOS this happens when
other apps hold all System V shared memory segments), those runs are skipped.
To use another PostgreSQL, set `SOLITON_TEST_POSTGRES_URL` (its tables are
dropped).
