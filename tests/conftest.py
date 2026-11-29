"""Shared fixtures. Database tests run against a real SQL engine (Azure SQL or a SQL Server
container), configured by .env. Without one they are skipped with the reason, never faked."""

from __future__ import annotations

import csv
import shutil
from pathlib import Path

import pytest

from fsoa.db import ConfigError, connect, query
from fsoa.deploy import deploy
from fsoa.load import DEFAULT_PERIOD, DEFAULT_SOURCES, reconcile, run_batch, stage_folder

PERIOD = DEFAULT_PERIOD


@pytest.fixture(scope="session")
def db():
    try:
        connection = connect()
    except (ConfigError, ConnectionError) as error:
        pytest.skip(f"No SQL engine available: {error}")
    deploy(with_dev_helpers=True)  # every session proves the scripts are re-runnable; tests need the reset helper
    yield connection
    connection.close()


def reset(connection) -> None:
    with connection.cursor() as cursor:
        cursor.execute("EXEC dev.usp_reset_sample_data;")


def load_folder(connection, folder: Path, label: str = "test") -> tuple[int, int]:
    batch_id, _ = stage_folder(connection, folder, label)
    return batch_id, run_batch(connection, batch_id)


@pytest.fixture(scope="module")
def loaded(db):
    """A clean database with the sample exports loaded and October reconciled once."""
    reset(db)
    batch_id, load_run_id = load_folder(db, DEFAULT_SOURCES, "sample exports")
    recon_run_id = reconcile(db, PERIOD)
    return {"batch_id": batch_id, "load_run_id": load_run_id, "recon_run_id": recon_run_id}


@pytest.fixture
def sources_copy(tmp_path: Path) -> Path:
    """A writable copy of the sample exports, for tests that change a record."""
    target = tmp_path / "sources"
    shutil.copytree(DEFAULT_SOURCES, target)
    return target


def rewrite_csv(path: Path, change) -> None:
    with open(path, newline="", encoding="utf-8") as handle:
        reader = csv.DictReader(handle)
        fields = reader.fieldnames
        rows = [change(dict(row)) for row in reader]
    with open(path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        writer.writerows(row for row in rows if row is not None)


def append_csv(path: Path, row: dict[str, str]) -> None:
    with open(path, newline="", encoding="utf-8") as handle:
        fields = csv.DictReader(handle).fieldnames
    with open(path, "a", newline="", encoding="utf-8") as handle:
        csv.DictWriter(handle, fieldnames=fields, lineterminator="\n").writerow(row)


__all__ = ["PERIOD", "append_csv", "load_folder", "query", "reset", "rewrite_csv"]
