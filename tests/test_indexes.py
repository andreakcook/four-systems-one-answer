"""Indexes exist and the optimizer uses them: the plan for a month's totals seeks, it does not scan."""

from __future__ import annotations

import xml.etree.ElementTree as ET

import pytest

from tests.conftest import load_folder, query, reset
from fsoa.load import DEFAULT_SOURCES

EXPECTED_INDEXES = {
    ("core.ledger_line", "IX_ledger_line_period_account"),
    ("core.donation_gift", "IX_donation_gift_period_fund"),
    ("core.membership_dues", "IX_membership_dues_period_branch"),
    ("core.program_registration", "IX_program_registration_period_branch"),
    ("recon.exception_log", "IX_exception_log_open"),
    ("etl.rejected_row", "IX_rejected_row_run"),
}


@pytest.fixture(scope="module")
def with_history(db):
    reset(db)
    load_folder(db, DEFAULT_SOURCES, "sample exports")
    with db.cursor() as cursor:
        cursor.execute("EXEC dev.usp_generate_history @months = 24, @lines_per_month = 5000;")
        while cursor.nextset():
            pass
    yield
    reset(db)  # leave the database small for the other modules


def estimated_plan(db, sql: str) -> str:
    with db.cursor() as cursor:
        cursor.execute("SET SHOWPLAN_XML ON;")
        try:
            cursor.execute(sql)
            return cursor.fetchone()[0]
        finally:
            cursor.execute("SET SHOWPLAN_XML OFF;")


SHOWPLAN = "{http://schemas.microsoft.com/sqlserver/2004/07/showplan}"


def access_operators(plan_xml: str) -> list[tuple[str, str, str]]:
    """(physical operator, table, index) for every operator that reads a table or index."""
    found = []
    for relop in ET.fromstring(plan_xml).iter(f"{SHOWPLAN}RelOp"):
        for child in relop:
            obj = child.find(f"{SHOWPLAN}Object")
            if obj is not None and obj.get("Table"):
                found.append((relop.get("PhysicalOp"), obj.get("Table").strip("[]"), (obj.get("Index") or "").strip("[]")))
    return found


def test_expected_indexes_exist(db) -> None:
    rows = query(db, "SELECT CONCAT(SCHEMA_NAME(o.schema_id), '.', o.name) AS tbl, i.name AS idx "
                     "FROM sys.indexes i JOIN sys.objects o ON o.object_id = i.object_id WHERE i.name LIKE 'IX[_]%'")
    assert EXPECTED_INDEXES <= {(r["tbl"], r["idx"]) for r in rows}


def test_open_exception_index_is_filtered(db) -> None:
    row = query(db, "SELECT has_filter, filter_definition FROM sys.indexes WHERE name = 'IX_exception_log_open'")[0]
    assert row["has_filter"] and "resolved_at" in row["filter_definition"]


def test_month_ledger_totals_seek_on_the_covering_index(db, with_history) -> None:
    assert query(db, "SELECT COUNT_BIG(*) n FROM core.ledger_line")[0]["n"] > 120_000
    plan = estimated_plan(db, "SELECT * FROM recon.v_ledger_totals WHERE period_start = '2026-10-01';")
    ledger_reads = [op for op in access_operators(plan) if op[1] == "ledger_line"]
    assert ledger_reads == [("Index Seek", "ledger_line", "IX_ledger_line_period_account")]


def test_reconciliation_function_seeks_every_base_table(db, with_history) -> None:
    plan = estimated_plan(db, "SELECT * FROM recon.tvf_reconciliation('2026-10-01');")
    reads = {(table, index): op for op, table, index in access_operators(plan)}
    for table, index in (("ledger_line", "IX_ledger_line_period_account"),
                         ("donation_gift", "IX_donation_gift_period_fund"),
                         ("membership_dues", "IX_membership_dues_period_branch"),
                         ("program_registration", "IX_program_registration_period_branch")):
        assert reads.get((table, index)) == "Index Seek", f"{table}: {reads}"
        assert not any(t == table and i.startswith("PK_") for t, i in reads), f"{table} base table read"
