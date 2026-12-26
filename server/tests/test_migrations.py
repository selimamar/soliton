"""Migrations bring existing databases up to date and keep their runs."""

from __future__ import annotations

import pytest
from sqlalchemy import Column, String, inspect, select, text

from soliton_server import migrations
from soliton_server.db import RunRow, SchemaVersionRow, make_engine, make_sessionmaker
from soliton_server.migrations import (
    DatabaseTooNew, Migration, add_column, latest, migrate, store_by_key,
)

ADD_COLOR = Migration(
    1, "runs.color", lambda c: add_column(c, "runs", Column("color", String(16), server_default="none")),
)


def columns(engine, table):
    return {c["name"] for c in inspect(engine).get_columns(table)}


def version(engine):
    with engine.connect() as c:
        return c.execute(select(SchemaVersionRow.version)).scalar()


def test_a_fresh_database_starts_at_the_latest_version(database_url):
    engine = make_engine(database_url)
    assert migrate(engine, [ADD_COLOR]) == 1
    assert version(engine) == 1, "already the latest layout: nothing run"


def test_an_existing_database_is_upgraded_and_keeps_its_runs(database_url):
    engine = make_engine(database_url)
    migrate(engine)  # Today's layout, as an older server left it...
    with engine.begin() as c:
        c.execute(text("DROP TABLE schema_version"))  # ...from before migrations.
        c.execute(text(
            "INSERT INTO runs (id, name, project, host, status, lost_contact, started_at, "
            "last_seen_at, current_step, total_steps, current_epoch, total_epochs, "
            "hyperparameters, architecture) VALUES ('old', 'old', '', '', 'finished', false, "
            "CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 5, 5, 0, 0, '{}', '{}')"
        ))
    assert migrate(engine, [ADD_COLOR]) == 1
    assert "color" in columns(engine, "runs")
    with engine.connect() as c:
        assert c.execute(text("SELECT id, color FROM runs")).all() == [("old", "none")]
    assert migrate(engine, [ADD_COLOR]) == 1, "nothing left to do"


def test_a_database_from_a_newer_server_is_refused(database_url):
    engine = make_engine(database_url)
    migrate(engine, [ADD_COLOR])
    with pytest.raises(DatabaseTooNew):
        migrate(engine, [])


def test_versions_must_start_at_1_and_increase(database_url):
    engine = make_engine(database_url)
    with pytest.raises(ValueError):
        migrate(engine, [ADD_COLOR, ADD_COLOR])
    with pytest.raises(ValueError):
        migrate(engine, [Migration(0, "zero", lambda c: None)])


def test_the_server_starts_on_a_database_from_before_migrations(app, client, database_url):
    """What every existing installation goes through once."""
    from soliton_server.app import create_app

    client.put("/api/runs/kept", json={"name": "kept"})
    engine = make_engine(database_url)
    with engine.begin() as c:
        c.execute(text("DROP TABLE schema_version"))
    create_app(app.state.settings, stale_check_seconds=0)
    assert version(engine) == latest()
    with engine.connect() as c:
        assert c.execute(select(RunRow.id)).scalars().all() == ["kept"]


POINTS = [("kept", "loss", 1, 0.5, 0), ("kept", "loss", 2, None, 1), ("kept", "lr", 1, 0.1, 0)]


def older_layout(path):
    """A database whose points' tables are as servers up to 0.4.8 made them."""
    engine = make_engine(f"sqlite:///{path}")
    migrate(engine)
    with engine.begin() as c:
        for table in ("metric_points", "layer_points"):
            sql = c.execute(text("SELECT sql FROM sqlite_master WHERE name = :t"), {"t": table}).scalar()
            assert "WITHOUT ROWID" in sql
            c.execute(text(f"DROP TABLE {table}"))
            c.execute(text(sql.replace("WITHOUT ROWID", "")))
        c.execute(text(
            "INSERT INTO runs (id, name, project, host, status, lost_contact, started_at, "
            "last_seen_at, current_step, total_steps, current_epoch, total_epochs, "
            "hyperparameters, architecture) VALUES ('kept', 'kept', '', '', 'finished', false, "
            "CURRENT_TIMESTAMP, CURRENT_TIMESTAMP, 5, 5, 0, 0, '{}', '{}')"))
        for point in POINTS:
            c.exec_driver_sql("INSERT INTO metric_points VALUES (?, ?, ?, ?, ?)", point)
        c.exec_driver_sql("INSERT INTO layer_points VALUES ('kept', 'fc1', 1, '{\"gradNorm\": 2}')")
    return engine


def layouts(engine):
    with engine.connect() as c:
        return [("WITHOUT ROWID" in sql) for sql in c.execute(text(
            "SELECT sql FROM sqlite_master WHERE type = 'table' AND name LIKE '%points%' ORDER BY name"
        )).scalars()]


def stored(engine):
    with engine.connect() as c:
        assert c.execute(text("PRAGMA integrity_check")).scalar() == "ok"
        return ([tuple(row) for row in c.execute(text("SELECT * FROM metric_points ORDER BY name, step"))],
                [tuple(row) for row in c.execute(text("SELECT * FROM layer_points"))])


LAYERS = [("kept", "fc1", 1, '{"gradNorm": 2}')]


def test_an_older_databases_points_are_made_smaller_and_kept(tmp_path):
    engine = older_layout(tmp_path / "runs.db")
    assert layouts(engine) == [False, False]
    make_sessionmaker(engine)  # As the server starts.
    assert layouts(engine) == [True, True]
    assert stored(engine) == (POINTS, LAYERS)
    assert version(engine) == latest(), "an older server still opens it"
    assert not store_by_key(engine), "only once"
    with engine.begin() as c:  # Still deleted with their run.
        c.execute(text("DELETE FROM runs"))
    assert stored(engine) == ([], [])


def test_without_room_the_points_stay_as_they_are(tmp_path, monkeypatch, caplog):
    engine = older_layout(tmp_path / "runs.db")
    monkeypatch.setattr(migrations, "_has_room", lambda _: False)
    make_sessionmaker(engine)
    assert layouts(engine) == [False, False] and stored(engine) == (POINTS, LAYERS)
    assert "Not enough free disk space" in caplog.text


def test_a_rewrite_that_fails_halfway_changes_nothing(tmp_path, monkeypatch, caplog):
    engine = older_layout(tmp_path / "runs.db")
    create = migrations.CreateTable

    class Broken(create):  # Its copy refuses the rows with a NaN.
        def compile(self, **kwargs):
            return str(super().compile(**kwargs)).replace("value DOUBLE", "value DOUBLE NOT NULL")

    monkeypatch.setattr(migrations, "CreateTable", Broken)
    make_sessionmaker(engine)
    assert "Couldn't make the database smaller" in caplog.text
    assert layouts(engine) == [False, False] and stored(engine) == (POINTS, LAYERS)
    with engine.connect() as c:
        assert not c.execute(text("SELECT name FROM sqlite_master WHERE name LIKE '%by_key%'")).all()
    monkeypatch.undo()
    make_sessionmaker(engine)  # The next start.
    assert layouts(engine) == [True, True] and stored(engine) == (POINTS, LAYERS)
