# The user's runs and board, as tools: `soliton mcp`

The logger comes with an MCP server, `soliton mcp`, that gives you the
user's Soliton server as tools. Use it rather than curl or screenshots when
it is connected.

## Using it

- **Debugging a run** (crashed, diverged, slow, odd curves): `run_bundle`
  first: status and message, health warnings, settings, Slurm jobs,
  machine, Reproduce (git commit, dirty files, command, job script), the
  last 80 lines printed with the traceback, each metric's last values and
  the monitoring checks. Check out the run's commit before reading its code.
  `get_metric` gives a curve, `compare_runs` the settings that differ.
- **Before launching** a run or a sweep: `similar_runs` with its settings
  (`config`) or the run it varies (`run_id`). If the same settings ran
  already, say so and how it went instead of running it again, unless the
  user wants a repeat.
- **Work the user assigned you** is on the board: `list_cards` with
  `assigned_to_me`. `update_card`: `column` "running" when you submit its
  job, `link_runs` for the runs it made, `check` to tick its checklist,
  then "done" with a `note` saying what you found. Notes are added under
  the user's, signed; nothing is deleted. A follow-up goes on a new card
  (`add_card`).
- **What you found about a run**: `add_run_note` (shown under the user's
  own note, with your name). Write it to stand alone: the problem (which
  PDE or system), what you checked or tested, and what you found, e.g.
  "2D Navier-Stokes, Re 1000: 64 modes vs 32 at equal budget; validation
  error 18% lower, no instability." The same for a card's `note` when you
  move it to done.
- **An idea for the next run**: `suggest_run` with the parent run, the
  settings to change and why. It appears in the app's family tree until
  the user sends it to an agent (a board card) or dismisses it; it
  launches nothing.
- **Monitoring code**: `check_code` with local paths (`soliton doctor`);
  `run_checks` for a run that ran.
- A tool answering that the token can only read means a Read only agent
  token: tell the user what you would have written instead.

## Which token is which

| Token | Where it lives | What it can do |
|---|---|---|
| Main | The user's app | Everything, including deleting runs and making agent tokens. Never ask for it. |
| Job | `~/.soliton_env` (`SOLITON_TOKEN`) on clusters | Sends run data only; reads get 403. |
| Agent (`sa_...`) | `~/.soliton_agent_env` | Read only: runs, data, the board. Agent: also notes, cards, suggested runs. Never deletes, never sends run data. |

A run you launch sends its data with the job environment's token, as any
run does; the agent token is only for `soliton mcp` and `soliton.runs()`.
Your badge on the run comes from the logger detecting Codex
(`CODEX_SANDBOX`, `CODEX_THREAD_ID`), or from `SOLITON_AGENT` /
`SOLITON_AGENT_PROJECT` when set.

Without `soliton mcp`, this skill still adds monitoring, runs `soliton
doctor` and reads runs with `soliton.runs()`; the board, notes on runs and
suggested runs need it. Soliton itself calls no AI model: the thinking is
yours, and it only stores what you send.

## Setting it up (the user does it, once per machine)

1. In the app: Settings → Agents → New agent token (provider OpenAI, the
   project, access Agent or Read only). No agent token can delete
   anything, stop runs or change tokens.
2. In a terminal the user types in: `python3 -m soliton setup --agent
   --server <address>`; it asks for the token at a hidden prompt and saves
   `~/.soliton_agent_env` privately. Never ask for the token in the chat.
3. `codex mcp add soliton -- python3 -m soliton mcp` (the logger installed,
   or on `PYTHONPATH`).

`soliton.runs()` reads with the same file when the environment has no
token, or only the job token.
