"""Land the four source exports in staging, run the T-SQL load, then reconcile one month.

    python -m fsoa.load                              # data/sources, October 2026
    python -m fsoa.load --sources path --period 2026-10-01

Python only moves rows into staging. Every rule (typing, validation, upserts, the reconciliation)
lives in the stored procedures, so the database gives the same answer whatever tool feeds it.
"""

from __future__ import annotations

import argparse
import sys
from dataclasses import dataclass
from datetime import date
from pathlib import Path
from typing import Any

import pytds

from fsoa.db import ROOT, connect, query
from fsoa.sources import SOURCES, Source

DEFAULT_SOURCES = ROOT / "data" / "sources"
DEFAULT_PERIOD = date(2026, 10, 1)
MAX_PARAMETERS = 2000  # SQL Server allows 2,100 parameters per request


@dataclass
class LoadResult:
    load_batch_id: int
    load_run_id: int
    staged: dict[str, int]
    recon_run_id: int | None = None


def create_batch(connection: pytds.Connection, label: str) -> int:
    with connection.cursor() as cursor:
        cursor.execute(
            "DECLARE @id INT; EXEC etl.usp_create_batch @source_label = %s, @load_batch_id = @id OUTPUT; SELECT @id;",
            (label,),
        )
        return int(cursor.fetchone()[0])


def stage_rows(connection: pytds.Connection, source: Source, rows: list[tuple[Any, ...]], batch_id: int) -> int:
    """Insert rows in multi-row VALUES chunks, all parameterized."""
    if not rows:
        return 0
    columns = ("load_batch_id",) + source.columns
    per_row = len(columns)
    chunk_size = max(1, MAX_PARAMETERS // per_row)
    column_list = ", ".join(columns)
    row_placeholder = "(" + ", ".join(["%s"] * per_row) + ")"
    with connection.cursor() as cursor:
        for start in range(0, len(rows), chunk_size):
            chunk = rows[start : start + chunk_size]
            sql = f"INSERT {source.staging_table} ({column_list}) VALUES " + ", ".join([row_placeholder] * len(chunk))
            params: list[Any] = []
            for row in chunk:
                params.append(batch_id)
                params.extend(row)
            cursor.execute(sql, tuple(params))
    return len(rows)


def run_batch(connection: pytds.Connection, batch_id: int) -> int:
    with connection.cursor() as cursor:
        cursor.execute(
            "DECLARE @run INT; EXEC etl.usp_run_batch @load_batch_id = %s, @load_run_id = @run OUTPUT; SELECT @run;",
            (batch_id,),
        )
        return int(cursor.fetchone()[0])


def reconcile(connection: pytds.Connection, period_start: date) -> int:
    with connection.cursor() as cursor:
        cursor.execute(
            "DECLARE @run INT; EXEC recon.usp_run_reconciliation @period_start = %s, @recon_run_id = @run OUTPUT; SELECT @run;",
            (period_start,),
        )
        last_rows: list[Any] = []
        while True:
            if cursor.description:
                last_rows = cursor.fetchall()
            if not cursor.nextset():
                break
        recon_run_id = int(last_rows[-1][0]) if last_rows else None
    if recon_run_id is None:
        raise RuntimeError("recon.usp_run_reconciliation did not return a run id")
    return recon_run_id


def stage_folder(connection: pytds.Connection, folder: Path, label: str) -> tuple[int, dict[str, int]]:
    """Stage every source in one batch. Rows only become visible to core when the batch is run."""
    batch_id = create_batch(connection, label)
    staged = {}
    for source in SOURCES:
        staged[source.staging_table] = stage_rows(connection, source, source.read_rows(folder), batch_id)
    return batch_id, staged


def load(folder: Path = DEFAULT_SOURCES, period_start: date | None = DEFAULT_PERIOD, label: str | None = None) -> LoadResult:
    with connect() as connection:
        batch_id, staged = stage_folder(connection, folder, label or f"exports from {folder.name}")
        result = LoadResult(batch_id, run_batch(connection, batch_id), staged)
        if period_start is not None:
            result.recon_run_id = reconcile(connection, period_start)
        return result


def print_summary(result: LoadResult, period_start: date) -> None:
    with connect() as connection:
        steps = query(connection, "SELECT step_name, rows_staged, rows_inserted, rows_updated, rows_rejected "
                                  "FROM etl.load_step WHERE load_run_id = %s ORDER BY load_step_id", (result.load_run_id,))
        agreed = query(connection, "SELECT stream, agreed_amount, source_amount, net_difference, segments, segments_matched "
                                   "FROM recon.v_agreed_numbers WHERE period_start = %s ORDER BY stream", (period_start,))
        exceptions = query(connection, "SELECT exception_type, owner_role, detail FROM recon.v_open_exceptions "
                                       "WHERE recon_run_id = %s ORDER BY sort_order, stream, segment, record_key",
                           (result.recon_run_id,))
    print(f"Batch {result.load_batch_id}, load run {result.load_run_id}, reconciliation run {result.recon_run_id}")
    for step in steps:
        print(f"  {step['step_name']:<14} staged {step['rows_staged']:>4}  inserted {step['rows_inserted']:>4}  "
              f"updated {step['rows_updated']:>3}  rejected {step['rows_rejected']:>2}")
    print(f"\nAgreed numbers for {period_start:%B %Y} (ledger is the book of record):")
    for row in agreed:
        print(f"  {row['stream']:<9} agreed {row['agreed_amount']:>11,.2f}  source {row['source_amount']:>11,.2f}  "
              f"difference {row['net_difference']:>9,.2f}  matched {row['segments_matched']}/{row['segments']}")
    print(f"\n{len(exceptions)} exceptions, each with an owner:")
    for row in exceptions:
        print(f"  [{row['exception_type']}] {row['owner_role']}: {row['detail']}")


def main() -> int:
    parser = argparse.ArgumentParser(description="Load the four source exports and reconcile one month.")
    parser.add_argument("--sources", type=Path, default=DEFAULT_SOURCES)
    parser.add_argument("--period", type=date.fromisoformat, default=DEFAULT_PERIOD,
                        help="first day of the month to reconcile, e.g. 2026-10-01")
    args = parser.parse_args()
    result = load(args.sources, args.period)
    print_summary(result, args.period)
    return 0


if __name__ == "__main__":
    sys.exit(main())
