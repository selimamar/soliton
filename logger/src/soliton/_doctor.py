"""`soliton doctor`: what a computation's Soliton monitoring is missing,
before it runs (or, with --run, after).

    soliton doctor train.py job.sbatch        # read the code, change nothing
    soliton doctor --run fno-ns-1a2b          # a run on the server
    soliton doctor --json train.py            # for agents

Python scripts are read (never run) for: soliton.init or simulate and what
they're given (total_steps, the samples, t_end), run.should_stop for the
app's Stop button, train/loss and a validation metric, run.watch, a token
written in the code, logging every step in a loop. Slurm job scripts: exec
python and --signal=B:TERM@60 (so Python hears a time limit or scancel),
SOLITON_DIR on scratch, tokens in the script. Exit code 1 when something
should be fixed ("warning"), 0 otherwise.
"""

from __future__ import annotations

import ast
import json
import re
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Set

_TOKEN_LITERAL = re.compile(r"""SOLITON_TOKEN\s*[=:]\s*["']?[A-Za-z0-9_\-]{16,}|["']sa_[A-Za-z0-9_\-]{20,}["']""")
_SBATCH = re.compile(r"^#SBATCH\b", re.MULTILINE)
_PYTHON = re.compile(r"^(?P<lead>\s*)(?P<prefix>(?:srun|mpirun|time|exec)\s+(?:\S+\s+)*?)?"
                     r"(?P<python>python3?|uv run python|torchrun)\b", re.MULTILINE)


def check_paths(paths: List[str]) -> Dict[str, Any]:
    """{"files": [{path, kind, checks}], "warnings": n} for each path (a
    folder: its .py and job scripts)."""
    files = []
    for raw in paths:
        path = Path(raw).expanduser()
        targets = ([p for p in sorted(path.rglob("*")) if _interesting(p, path)][:50]
                   if path.is_dir() else [path])
        for target in targets:
            files.append(check_file(target))
    warnings = sum(1 for f in files for c in f["checks"] if c["level"] == "warning")
    return {"files": files, "warnings": warnings}


def _interesting(path: Path, root: Path) -> bool:
    if any(part.startswith(".") or part in ("node_modules", "__pycache__", "soliton-runs")
           for part in path.relative_to(root).parts):
        return False
    return path.suffix in (".py", ".sbatch", ".slurm") or (
        path.suffix == ".sh" and path.is_file() and _is_job_script(_read(path)))


def _read(path: Path) -> str:
    try:
        return path.read_text(errors="replace")
    except OSError:
        return ""


def _is_job_script(text: str) -> bool:
    return bool(_SBATCH.search(text))


def check_file(path: Path) -> Dict[str, Any]:
    text = _read(path)
    if not path.is_file():
        return {"path": str(path), "kind": "missing",
                "checks": [_check("missing", "warning", "Not found", f"{path} isn't a file.", "")]}
    if path.suffix == ".py":
        return {"path": str(path), "kind": "python", "checks": check_python(text)}
    if _is_job_script(text) or path.suffix in (".sbatch", ".slurm"):
        return {"path": str(path), "kind": "job script", "checks": check_job_script(text)}
    return {"path": str(path), "kind": "other", "checks": []}


def _check(check_id: str, level: str, title: str, detail: str, fix: str,
           line: Optional[int] = None) -> Dict[str, Any]:
    found = {"id": check_id, "level": level, "title": title, "detail": detail, "fix": fix}
    if line is not None:
        found["line"] = line
    return found


# Python ---------------------------------------------------------------------------


def check_python(text: str) -> List[Dict[str, Any]]:
    try:
        tree = ast.parse(text)
    except SyntaxError as error:
        return [_check("syntax", "warning", "Can't read it", f"Syntax error: {error.msg}",
                       "Fix the syntax error first.", error.lineno)]
    checks: List[Dict[str, Any]] = []
    token = _TOKEN_LITERAL.search(text)
    if token:
        checks.append(_check(
            "token-in-code", "warning", "A token is written in the code",
            "Anyone who sees the code (or its run's Reproduce tab) can use it.",
            "Read it from the environment (SOLITON_TOKEN, set by `soliton setup`), never write it.",
            text.count("\n", 0, token.start()) + 1))
    imports = _imports(tree)
    if "soliton" not in imports:
        checks.append(_check("no-soliton", "info", "Not monitored",
                             "It doesn't import soliton, so it won't show in the app.",
                             "Add soliton.init (training) or soliton.simulate (a simulation)."))
        return checks
    calls = _calls(tree)
    init = calls.get("init")
    simulate = calls.get("simulate")
    strings = {node.value for node in ast.walk(tree)
               if isinstance(node, ast.Constant) and isinstance(node.value, str)}
    attributes = {node.attr for node in ast.walk(tree) if isinstance(node, ast.Attribute)}
    names = {node.id for node in ast.walk(tree) if isinstance(node, ast.Name)}
    torch = "torch" in imports
    if init is None and simulate is None:
        checks.append(_check("no-init", "warning", "No soliton.init or soliton.simulate",
                             "It imports soliton but never starts a run.",
                             "Call soliton.init(...) before training, or soliton.simulate(...)."))
        return checks
    if init is not None:
        keywords = init["keywords"]
        if not keywords & {"total_steps", "total_epochs"}:
            checks.append(_check(
                "total-steps", "warning", "No total_steps",
                "Without it the app shows no progress, no time left, and can't warn that the "
                "job won't finish before its Slurm time limit.",
                "soliton.init(..., total_steps=...)", init["line"]))
        if "train_samples" not in keywords:
            checks.append(_check("samples", "info", "No train_samples / val_samples",
                                 "Listed first among the settings; runs on different data "
                                 "are told apart by them.",
                                 "soliton.init(..., train_samples=train_set, val_samples=val_set)",
                                 init["line"]))
        if "project" not in keywords:
            checks.append(_check("project", "info", "No project",
                                 "Runs group by project in the app, the board and the Overview.",
                                 'soliton.init(..., project="...")', init["line"]))
        if "should_stop" not in attributes:
            checks.append(_check(
                "should-stop", "warning", "The app's Stop button can't stop it cleanly",
                "Stop reaches the script through run.should_stop(); without it the run is "
                "stopped as by scancel, without a checkpoint.",
                "In the loop: if run.should_stop(): save a checkpoint, then break."))
        if "train/loss" not in strings and not any(s.startswith("train/") for s in strings):
            checks.append(_check(
                "train-loss", "info", "No train/loss",
                "The runs list's sparkline, the family tree and the training-health warnings "
                "read train/loss.", 'run.log({"train/loss": loss.item()}, step=step)'))
        if not any(s.startswith("val/") for s in strings):
            checks.append(_check(
                "validation", "info", "No validation metric",
                "Runs are compared, ordered and judged by val/rel_l2 or val/loss.",
                'Evaluate every few hundred steps: run.log({"val/loss": ...}, step=step)'))
        if torch and not attributes & {"watch", "describe_model"} and "parameters" not in keywords:
            checks.append(_check(
                "model", "info", "The model isn't described",
                "The network diagram, parameter count and per-layer statistics need it.",
                "run.watch(model) (or run.describe_model(model) for just the count)."))
        if ("load" in attributes or "checkpoint" in text.lower()) and "id" not in keywords:
            checks.append(_check(
                "resume", "info", "A resumed job will start a new run",
                "It loads checkpoints, but init gets no id=, so a continued job shows as a new "
                "run instead of continuing its curves.",
                "Save run.id in the checkpoint and pass soliton.init(..., id=saved_id).",
                init["line"]))
        if ("torch.distributed" in text or "LOCAL_RANK" in text or "RANK" in names) and not re.search(
                r"rank\W*(==|!=)\s*0|is_main|main_process|global_rank", text, re.IGNORECASE):
            checks.append(_check(
                "ddp", "warning", "Every process may start a run",
                "With DDP or torchrun, only rank 0 should call soliton.init and log.",
                "if rank == 0: run = soliton.init(...)", init["line"]))
    if simulate is not None:
        keywords = simulate["keywords"]
        if not keywords & {"t_end", "max_iterations"}:
            checks.append(_check(
                "t-end", "warning", "No t_end",
                "Without t_end (or max_iterations for a steady solve) the app shows no "
                "progress or time left.", "soliton.simulate(..., t_end=...)", simulate["line"]))
    for line in _logs_every_step(tree):
        if torch:
            checks.append(_check(
                "log-every-step", "info", "Logs at every step",
                "Logging a GPU tensor waits for the GPU; in fast loops it slows training.",
                "Log every 10–50 steps: if step % 20 == 0: run.log(...)", line))
            break
    finish = "finish" in attributes or _uses_with(tree)
    if not finish:
        checks.append(_check("finish", "info", "The run isn't finished explicitly",
                             "It still ends as Finished when the script exits normally, but a "
                             "with block (or run.finish()) is clearer and ends it at once.",
                             "with soliton.init(...) as run: ..."))
    order = {"warning": 0, "info": 1}
    return sorted(checks, key=lambda c: order[c["level"]])


def _imports(tree: ast.AST) -> Set[str]:
    found: Set[str] = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            found.update(alias.name.split(".")[0] for alias in node.names)
        elif isinstance(node, ast.ImportFrom) and node.module:
            found.add(node.module.split(".")[0])
    return found


def _calls(tree: ast.AST) -> Dict[str, Dict[str, Any]]:
    """The first call of soliton.init / soliton.simulate (or init(...)
    imported from soliton): its keywords and line."""
    imported = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.ImportFrom) and (node.module or "").split(".")[0] == "soliton":
            imported.update(alias.asname or alias.name for alias in node.names)
    found: Dict[str, Dict[str, Any]] = {}
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        func = node.func
        name = None
        if isinstance(func, ast.Attribute) and isinstance(func.value, ast.Name) \
                and func.value.id == "soliton" and func.attr in ("init", "simulate"):
            name = func.attr
        elif isinstance(func, ast.Name) and func.id in imported and func.id in ("init", "simulate"):
            name = func.id
        if name and name not in found:
            keywords = {k.arg for k in node.keywords if k.arg}
            if any(k.arg is None for k in node.keywords):  # init(**config): can't tell.
                keywords |= {"total_steps", "train_samples", "project", "id", "t_end",
                             "parameters"}
            found[name] = {"keywords": keywords, "line": node.lineno}
    return found


def _logs_every_step(tree: ast.AST) -> List[int]:
    """Lines of run.log(...) calls directly in a for or while loop's body
    (not under an if)."""
    lines = []
    for loop in ast.walk(tree):
        if not isinstance(loop, (ast.For, ast.While)):
            continue
        for statement in loop.body:
            if isinstance(statement, ast.Expr) and isinstance(statement.value, ast.Call):
                func = statement.value.func
                if isinstance(func, ast.Attribute) and func.attr == "log" and not (
                        isinstance(func.value, ast.Name) and func.value.id in ("math", "np",
                                                                               "numpy", "torch",
                                                                               "logging")):
                    lines.append(statement.lineno)
    return lines


def _uses_with(tree: ast.AST) -> bool:
    for node in ast.walk(tree):
        if isinstance(node, ast.With):
            for item in node.items:
                call = item.context_expr
                if isinstance(call, ast.Call) and getattr(call.func, "attr", getattr(call.func, "id", "")) in (
                        "init", "simulate"):
                    return True
    return False


# Job scripts ------------------------------------------------------------------------


def check_job_script(text: str) -> List[Dict[str, Any]]:
    checks: List[Dict[str, Any]] = []
    token = _TOKEN_LITERAL.search(text)
    if token:
        checks.append(_check(
            "token-in-script", "warning", "A token is written in the job script",
            "The logger records job scripts for Reproduce (it hides values named like tokens, "
            "but the file itself stays readable).",
            "source ~/.soliton_env (written by `soliton setup`) instead.",
            text.count("\n", 0, token.start()) + 1))
    launches = [m for m in _PYTHON.finditer(text)
                if not text[text.rfind("\n", 0, m.start()) + 1:m.start()].lstrip().startswith("#")]
    for match in launches:
        prefix = (match.group("prefix") or "")
        if "exec" not in prefix.split() and "srun" not in prefix.split():
            line = text.count("\n", 0, match.start()) + 1
            checks.append(_check(
                "exec", "warning", "Python won't hear a time limit or scancel",
                "Slurm sends SIGTERM to the batch shell, not to Python started from it, so the "
                "run ends as \"Lost contact\" instead of saying why it stopped.",
                "Start it with exec: exec python train.py ...", line))
            break
    if launches and not re.search(r"^#SBATCH\s+--signal=(B:)?TERM@\d+", text, re.MULTILINE):
        checks.append(_check(
            "signal", "warning", "No warning before the time limit",
            "Without --signal, Slurm kills the job at its limit with no time to save a "
            "checkpoint.", "#SBATCH --signal=B:TERM@60"))
    if not re.search(r"soliton_env|SOLITON_SERVER", text):
        checks.append(_check(
            "env", "info", "Where does it upload?",
            "No `source ~/.soliton_env` and no SOLITON_SERVER: the run is only saved locally "
            "(`soliton sync` uploads it later) unless the job inherits them.",
            "source ~/.soliton_env"))
    if launches and "SOLITON_DIR" not in text:
        checks.append(_check(
            "soliton-dir", "info", "Runs are saved where the job starts",
            "The logger's local copy (and each run's key, needed to continue it with the job "
            "token) goes to ./soliton-runs.",
            "export SOLITON_DIR=$SCRATCH/soliton-runs"))
    if launches and not re.search(r"SOLITON_AGENT\b", text) and _agent_running():
        checks.append(_check(
            "agent", "info", "The run won't show which agent started it",
            "Jobs started over SSH don't inherit the agent's environment.",
            "export SOLITON_AGENT=<claude|openai|...> SOLITON_AGENT_PROJECT=<repository>"))
    order = {"warning": 0, "info": 1}
    return sorted(checks, key=lambda c: order[c["level"]])


def _agent_running() -> bool:
    from ._agent import agent_info

    try:
        return agent_info() is not None
    except Exception:
        return False


# The command ------------------------------------------------------------------------


def check_run(run_id: str) -> Dict[str, Any]:
    """The server's checks of a run (needs the main token or an agent token)."""
    from ._mcp import Api, ApiError, find_credentials, _id

    server, token, _ = find_credentials()
    if not server or not token:
        raise ApiError("set SOLITON_SERVER and SOLITON_TOKEN (the main token or an agent token)")
    api = Api(server, token)
    run = api.get(f"/api/runs/{_id(run_id)}")
    return {"path": f"run {run.get('name', run_id)} ({run_id})", "kind": "run",
            "checks": api.get(f"/api/runs/{_id(run_id)}/checks")}


def main(args) -> int:
    from ._mcp import ApiError

    result = check_paths(args.paths) if args.paths else {"files": [], "warnings": 0}
    if args.run:
        try:
            found = check_run(args.run)
        except ApiError as error:
            print(f"soliton doctor: {error}", file=sys.stderr)
            return 2
        result["files"].append(found)
        result["warnings"] += sum(1 for c in found["checks"] if c["level"] == "warning")
    if not result["files"]:
        print("soliton doctor: give files to check, or --run RUN_ID", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(result, indent=2, ensure_ascii=False))
    else:
        for file in result["files"]:
            print(f"{file['path']} ({file['kind']})")
            if not file["checks"]:
                print("  ok")
            for check in file["checks"]:
                where = f" (line {check['line']})" if "line" in check else ""
                mark = "!" if check["level"] == "warning" else "-"
                print(f"  {mark} {check['title']}{where}")
                print(f"    {check['detail']}")
                if check["fix"]:
                    print(f"    Fix: {check['fix']}")
    return 1 if result["warnings"] else 0
