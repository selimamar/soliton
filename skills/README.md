# Skills: coding agents that add Soliton monitoring by themselves

Install one of these and your coding agent adds Soliton monitoring whenever
it writes, edits or submits a computation (a training script, a simulation,
a solver run, a job script for Sherlock, Modal or anywhere else), so you
can follow it in the app. Asked to analyse or plot those runs later, it reads
them back with `soliton.runs()`; asked to back them up, it uses
`soliton-server --backup`; it checks its monitoring with `soliton doctor`,
and with `soliton mcp` connected (below) it debugs runs and works through
board cards you assign it. Neither is active until you install it.

| Folder | For | Follows |
|---|---|---|
| [claude-code/soliton](claude-code/soliton/SKILL.md) | Claude Code | [Claude Code skills](https://docs.claude.com/en/docs/claude-code/skills): one `SKILL.md` |
| [codex/soliton](codex/soliton/SKILL.md) | OpenAI Codex (CLI, IDE extension, app) | [Codex skills](https://developers.openai.com/codex/skills): a short `SKILL.md`, details in `references/`, app metadata in `agents/openai.yaml` |

Both say the same thing and carry the same wrapper,
`scripts/monitor_solver.py`, which reports programs that aren't Python
(compiled solvers, MPI jobs) without changing them.

## Installing

**From the app**: Settings → Agents → Skills has both, as zips: **Claude**
(Claude Code) and **ChatGPT** (Codex). Download one and run the command
shown under it, e.g.

```bash
mkdir -p ~/.claude/skills && unzip -o ~/Downloads/soliton-skill-claude.zip -d ~/.claude/skills
```

```bash
mkdir -p ~/.agents/skills && unzip -o ~/Downloads/soliton-skill-chatgpt.zip -d ~/.agents/skills
```

then restart the agent. That copy doesn't change with the app; download it
again after updating the app.

**From this repository**, on the computer where you run the agent. A symbolic
link keeps the skill up to date when you `git pull`; copy the folder
instead (`cp -R`) for a version that doesn't change.

**Claude Code** (every project of yours):

```bash
mkdir -p ~/.claude/skills && ln -s "$PWD/skills/claude-code/soliton" ~/.claude/skills/soliton
```

**Codex** (every project of yours):

```bash
mkdir -p ~/.agents/skills && ln -s "$PWD/skills/codex/soliton" ~/.agents/skills/soliton
```

(`~/.agents/skills` is where current Codex versions look. If yours keeps
its skills in `~/.codex/skills`, as older versions did, link it there.)

For one project only, put the link (or a copy) in that project instead:
`.claude/skills/soliton` for Claude Code, `.agents/skills/soliton` for
Codex. Codex can also install it with its built-in installer: ask
`$skill-installer` to install `skills/codex/soliton` from this repository.

Restart the agent if the skill doesn't show up (Claude Code: in its list of
skills; Codex: `/skills`). Codex uses it by itself when a task matches; to
call it explicitly, type `$soliton`.

Then give the agent what it needs at run time, never in code: the server's
address and token in `SOLITON_SERVER` and `SOLITON_TOKEN` (in your shell,
or on Sherlock in `~/.soliton_env`, which `soliton setup` writes: the agent
runs it in your terminal and you paste the token at its hidden prompt).
For agents and job scripts, the job
token (the app's Settings → Advanced security) is the safer choice: it can
add runs but not read or delete them, and the skills know to expect that.
See [docs/getting-started.md](../docs/getting-started.md).

## Giving the agent your runs and board: `soliton mcp`

The skills add monitoring. To let the agent also read your runs (debug a
crash from one bundle, check whether settings ran already, compare runs),
work through board cards you assign it, write notes on runs and suggest
runs to try, connect the logger's MCP server once per computer:

1. In the app: **Settings → Agents → New agent token**: its name, the
   agent's provider, the project it works in, and **Read only** or
   **Agent** access. No agent token can delete anything, stop runs or change
   tokens; remove it there and it stops working at once.
2. In your terminal: `soliton setup --agent --server <address>` (or
   `python3 -m soliton setup --agent ...`), and paste the token at the
   hidden prompt. It is saved, readable by you only, in
   `~/.soliton_agent_env`.
3. `claude mcp add soliton -- python3 -m soliton mcp` (Claude Code) or
   `codex mcp add soliton -- python3 -m soliton mcp` (Codex).

Without step 3 the skills still add monitoring, check scripts with
`soliton doctor` and read runs back with `soliton.runs()`; the board,
notes on runs and suggested runs need `soliton mcp`. Neither Soliton nor
the MCP server calls an AI model or its API: the agent you already use
does the thinking, and talks only to your own Soliton server.

Which token is which:

| Token | Who uses it | What it can do | How many |
|---|---|---|---|
| Main | You, in the app | Everything, including deleting runs and making or revoking agent tokens | One, on the server |
| Job | Running jobs (`~/.soliton_env`) | Sends run data only | One, on the server |
| Agent | Each coding agent (`~/.soliton_agent_env`) | Read only, or Agent (also notes, cards, suggested runs); never deletes or sends run data | One per agent, revoked one by one |

A run an agent starts still sends its data with the job token; the badge
comes from the logger detecting the agent, not from its token.

The skills tell the agent when to use its tools; what it does shows in the
app under Settings → Agents → Activity, and each run it starts carries a
badge with the agent's provider and project. See
[docs/for-agents.md](../docs/for-agents.md#working-with-soliton-as-an-agent-soliton-mcp).

## Changing them

Keep the two in step: a change to one skill's instructions belongs in the
other too (the Codex skill splits them into `SKILL.md` and `references/`).
The wrapper lives in both `scripts/` folders; edit the Claude Code copy and
copy it over:

```bash
cp skills/claude-code/soliton/scripts/monitor_solver.py skills/codex/soliton/scripts/
```

A test (`logger/tests/test_monitor_solver.py`) fails if the copies differ.

The app carries both skills as zips (`assets/skills/`, for Settings →
Agents → Skills). After changing a skill, rebuild them:

```bash
.venv/bin/python tool/make_skill_zips.py
```

`logger/tests/test_skill_zips.py` fails while a zip differs from `skills/`.
