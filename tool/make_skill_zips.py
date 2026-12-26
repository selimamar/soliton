"""Builds the skills the app offers for download (Settings → Agents) from
skills/: one zip for Claude (Claude Code) and one for ChatGPT (Codex), each
holding a `soliton/` folder to unzip into the agent's skills folder. Copies
scripts/monitor_solver.py from the Claude skill to the other one first.

Run it after changing a skill:

    .venv/bin/python tool/make_skill_zips.py

logger/tests/test_skill_zips.py fails while a zip differs from skills/.
"""

import shutil
import sys
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "assets" / "skills"

# Asset name → the skill folder it holds.
ZIPS = {
    "soliton-skill-claude.zip": ROOT / "skills" / "claude-code" / "soliton",
    "soliton-skill-chatgpt.zip": ROOT / "skills" / "codex" / "soliton",
}

# Both skills carry the same wrapper: it is edited here, and copied from here.
WRAPPER = ZIPS["soliton-skill-claude.zip"] / "scripts" / "monitor_solver.py"
WRAPPER_COPIES = [ZIPS["soliton-skill-chatgpt.zip"] / "scripts" / "monitor_solver.py"]


def skill_files(folder):
    """(name in the zip, path) for each file of a skill, sorted; hidden files
    (.DS_Store) and caches left out."""
    files = []
    for path in sorted(folder.rglob("*")):
        relative = path.relative_to(folder)
        if not path.is_file() or any(
            part.startswith(".") or part == "__pycache__" for part in relative.parts
        ):
            continue
        files.append(("soliton/" + relative.as_posix(), path))
    return files


def build(folder, target):
    """Writes the zip with fixed dates and modes, so building it again from the
    same files changes nothing a reader sees."""
    with zipfile.ZipFile(target, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for name, path in skill_files(folder):
            info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            executable = path.suffix in (".py", ".sh")
            info.external_attr = (0o100755 if executable else 0o100644) << 16
            info.create_system = 3  # Unix, so unzip keeps the modes.
            zf.writestr(info, path.read_bytes())


def main():
    for copy in WRAPPER_COPIES:
        shutil.copyfile(WRAPPER, copy)
    OUT.mkdir(parents=True, exist_ok=True)
    for name, folder in ZIPS.items():
        build(folder, OUT / name)
        print(f"{OUT / name}: {len(skill_files(folder))} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
