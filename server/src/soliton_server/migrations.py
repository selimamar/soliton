"""Database migrations: numbered steps that bring an existing database up to
the current layout, so a server update keeps every run already stored.

How it works, on every start (`migrate`):

- New tables are created (`create_all` never changes a table that exists).
- A fresh database is marked as being at the latest version: it already
  has the current layout.
- An existing one runs, in order, each migration newer than the version it
  records (`schema_version`); a database from before migrations existed is
  version 0, the layout they started from.
- A database newer than this server (a later server ran on it) is refused,
  rather than used with a layout this code doesn't know.

To change an existing table: change its model in db.py, then append a
`Migration` with the next version that does the same to existing databases
(e.g. `add_column`). Never edit or reorder migrations already released.
New tables need no migration.

One change isn't a migration: how SQLite lays out the points' tables
(`store_by_key`). Every server reads and writes both layouts, so it can be
put off (a full disk), and an older server still opens the database after.
"""

from __future__ import annotations

import logging
import os
import shutil
from collections.abc import Callable, Sequence
from dataclasses import dataclass

from sqlalchemy import Column, Connection, Engine, Table, inspect, select, text
from sqlalchemy.exc import DBAPIError
from sqlalchemy.schema import CreateColumn, CreateTable

from .db import Base, LayerPointRow, MetricPointRow, SchemaVersionRow

log = logging.getLogger(__name__)


@dataclass(frozen=True)
class Migration:
    version: int
    description: str
    upgrade: Callable[[Connection], None]


def add_column(connection: Connection, table: str, column: Column) -> None:
    """ALTER TABLE ... ADD COLUMN, on SQLite and PostgreSQL. Give the column
    a default (server_default) or make it nullable: existing rows need a
    value."""
    if column.name in {c["name"] for c in inspect(connection).get_columns(table)}:
        return  # Already there (a half-finished earlier attempt).
    definition = CreateColumn(column).compile(dialect=connection.dialect)
    connection.execute(text(f"ALTER TABLE {table} ADD COLUMN {definition}"))


# The migrations, oldest first. None yet: version 0 is the layout of
# 2026-11-15 (every table in db.py then).
MIGRATIONS: Sequence[Migration] = ()


class DatabaseTooNew(Exception):
    """The database was upgraded by a newer server than this one."""


def latest(migrations: Sequence[Migration] = MIGRATIONS) -> int:
    return migrations[-1].version if migrations else 0


def migrate(engine: Engine, migrations: Sequence[Migration] = MIGRATIONS) -> int:
    """Brings the database up to date (see the module doc). Returns the
    version it is now at."""
    versions = [m.version for m in migrations]
    if versions != sorted(set(versions)) or (versions and versions[0] < 1):
        raise ValueError("migration versions must start at 1 and increase")
    fresh = not inspect(engine).has_table("runs")
    Base.metadata.create_all(engine)
    target = latest(migrations)
    with engine.begin() as connection:
        stored = connection.execute(select(SchemaVersionRow.version)).scalar()
        if stored is None:
            stored = target if fresh else 0
            connection.execute(SchemaVersionRow.__table__.insert().values(id=1, version=stored))
        if stored > target:
            raise DatabaseTooNew(
                f"The database is at version {stored}, newer than this server knows ({target}): "
                "update the server."
            )
        for migration in migrations:
            if migration.version > stored:
                migration.upgrade(connection)
                connection.execute(
                    SchemaVersionRow.__table__.update().values(version=migration.version)
                )
                stored = migration.version
    return stored


def store_by_key(engine: Engine) -> bool:
    """Rewrites the points' tables of an older SQLite database so that each
    keeps its rows inside its key's index (db.BY_KEY), about half the size,
    and gives the space back to the disk. Returns whether it did.

    Each table in one transaction: whatever goes wrong, it is as it was, and
    the next start tries again. Seconds for millions of points."""
    if engine.dialect.name != "sqlite":
        return False
    done = False
    try:
        for table in (MetricPointRow.__table__, LayerPointRow.__table__):
            if _by_key(engine, table):
                continue
            if not _has_room(engine):
                log.warning("Not enough free disk space to make %s smaller; kept as it is", table.name)
                break
            log.info("Making %s smaller (once)", table.name)
            _rewrite(engine, table)
            done = True
        if done and _has_room(engine):
            with engine.connect().execution_options(isolation_level="AUTOCOMMIT") as connection:
                connection.exec_driver_sql("VACUUM")
                connection.exec_driver_sql("PRAGMA wal_checkpoint(TRUNCATE)")
    except (DBAPIError, OSError, RuntimeError):
        log.warning("Couldn't make the database smaller; it works as it is", exc_info=True)
    return done


def _by_key(engine: Engine, table: Table) -> bool:
    with engine.connect() as connection:
        sql = connection.execute(text("SELECT sql FROM sqlite_master WHERE name = :name"),
                                 {"name": table.name}).scalar()
    return "WITHOUT ROWID" in (sql or "").upper()


def _has_room(engine: Engine) -> bool:
    """Whether a copy of the whole database fits on its disk twice (once in
    SQLite's log, once in the file)."""
    path = engine.url.database
    if not path or path == ":memory:":
        return True
    size = sum(os.path.getsize(p) for p in (path, path + "-wal") if os.path.exists(p))
    return shutil.disk_usage(os.path.dirname(os.path.abspath(path))).free > 2 * size


def _rewrite(engine: Engine, table: Table) -> None:
    name, copy = table.name, f"{table.name}_by_key"
    columns = ", ".join(f'"{column.name}"' for column in table.columns)
    create = str(CreateTable(table).compile(dialect=engine.dialect))
    with engine.connect() as connection:
        run = connection.exec_driver_sql
        run("BEGIN IMMEDIATE")  # Creating and dropping tables too: all or nothing.
        run(f"DROP TABLE IF EXISTS {copy}")
        run(create.replace(f"CREATE TABLE {name}", f"CREATE TABLE {copy}", 1))
        run(f"INSERT INTO {copy} ({columns}) SELECT {columns} FROM {name} "
            f"ORDER BY {', '.join(column.name for column in table.primary_key)}")
        if (run(f"SELECT count(*) FROM {copy}").scalar()
                != run(f"SELECT count(*) FROM {name}").scalar()):
            raise RuntimeError(f"the copy of {name} is incomplete")
        run(f"DROP TABLE {name}")
        run(f"ALTER TABLE {copy} RENAME TO {name}")
        connection.commit()
