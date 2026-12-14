"""The skills the app offers for download (assets/skills/*.zip) hold exactly
what skills/ has: rebuild them with tool/make_skill_zips.py."""

import importlib.util
import zipfile
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("make_skill_zips", ROOT / "tool" / "make_skill_zips.py")
make_skill_zips = importlib.util.module_from_spec(spec)
spec.loader.exec_module(make_skill_zips)


@pytest.mark.parametrize("name", sorted(make_skill_zips.ZIPS))
def test_the_app_offers_the_skills_as_they_are(name):
    folder = make_skill_zips.ZIPS[name]
    with zipfile.ZipFile(make_skill_zips.OUT / name) as zf:
        inside = {info.filename: zf.read(info) for info in zf.infolist()}
    expected = {zipped: path.read_bytes() for zipped, path in make_skill_zips.skill_files(folder)}
    assert sorted(inside) == sorted(expected), "run: .venv/bin/python tool/make_skill_zips.py"
    for zipped, data in expected.items():
        assert inside[zipped] == data, f"{zipped} changed: run tool/make_skill_zips.py"
    assert "soliton/SKILL.md" in inside


def test_the_wrapper_stays_runnable_once_unzipped(tmp_path):
    target = tmp_path / "skill.zip"
    make_skill_zips.build(make_skill_zips.ZIPS["soliton-skill-claude.zip"], target)
    with zipfile.ZipFile(target) as zf:
        modes = {info.filename: info.external_attr >> 16 for info in zf.infolist()}
    assert modes["soliton/scripts/monitor_solver.py"] & 0o111
    assert not modes["soliton/SKILL.md"] & 0o111
