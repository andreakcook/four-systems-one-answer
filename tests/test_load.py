"""The load: staging to core through the stored procedures, checked against the raw files."""

from __future__ import annotations

import csv
from collections import defaultdict
from decimal import Decimal

from fsoa.load import DEFAULT_SOURCES
from tests.conftest import load_folder, query


def csv_rows(name: str) -> list[dict[str, str]]:
    with open(DEFAULT_SOURCES / name, newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def test_load_run_succeeds_with_step_counts_matching_the_files(db, loaded) -> None:
    run = query(db, "SELECT status, rows_inserted, rows_updated, rows_rejected FROM etl.load_run WHERE load_run_id = %s",
                (loaded["load_run_id"],))[0]
    assert run["status"] == "SUCCEEDED"
    steps = {s["step_name"]: s for s in query(db, "SELECT * FROM etl.load_step WHERE load_run_id = %s", (loaded["load_run_id"],))}
    expected_staged = {
        "members": len(csv_rows("membership_members.csv")),
        "dues": len(csv_rows("membership_dues.csv")),
        "gifts": len(csv_rows("donations_gifts.csv")),
        "ledger": len(csv_rows("finance_ledger.csv")),
        "registrations": len(csv_rows("programs_registrations.csv")),
    }
    assert {name: step["rows_staged"] for name, step in steps.items()} == expected_staged
    for step in steps.values():
        assert step["rows_inserted"] + step["rows_rejected"] == step["rows_staged"]
        assert step["rows_updated"] == 0
    assert run["rows_rejected"] == 3


def test_rejected_rows_have_reasons_and_the_raw_row(db, loaded) -> None:
    rejected = query(db, "SELECT source_table, source_key, reason, raw_row FROM etl.rejected_row "
                         "WHERE load_run_id = %s ORDER BY rejected_row_id", (loaded["load_run_id"],))
    assert [(r["source_table"], r["source_key"], r["reason"]) for r in rejected] == [
        ("stg.membership_dues", "DU-202610-HH-003", "CONFLICTING_DUPLICATE"),
        ("stg.membership_dues", "DU-202610-HH-003", "CONFLICTING_DUPLICATE"),
        ("stg.donation_gift", "G-0BAD", "BAD_AMOUNT"),
    ]
    assert all('"stg_row_id"' in r["raw_row"] for r in rejected)


def test_core_source_totals_match_an_independent_count_of_the_files(db, loaded) -> None:
    """Python adds up the raw CSVs its own way; the database must agree to the cent."""
    expected: dict[tuple[str, str], Decimal] = defaultdict(Decimal)
    dues = csv_rows("membership_dues.csv")
    duplicated = {d["charge_id"] for d in dues if sum(x["charge_id"] == d["charge_id"] for x in dues) > 1}
    for d in dues:
        if d["charge_id"] not in duplicated and d["charge_date"].startswith("2026-10"):
            expected[("DUES", d["branch"])] += Decimal(d["amount"])
    for g in csv_rows("donations_gifts.csv"):
        if g["amount"] and g["gift_date"].startswith("2026-10"):
            expected[("GIFTS", g["fund_code"])] += Decimal(g["amount"])
    for r in csv_rows("programs_registrations.csv"):
        if r["start_date"].startswith("2026-10"):
            expected[("PROGRAMS", r["branch"])] += Decimal(r["fee"])

    actual = {(r["stream"], r["segment"]): r["amount"]
              for r in query(db, "SELECT stream, segment, amount FROM recon.v_source_totals WHERE period_start = '2026-10-01'")}
    assert actual == dict(expected)


def test_ledger_totals_match_an_independent_count_of_the_file(db, loaded) -> None:
    stream_for = {"4100": "DUES", "4200": "GIFTS", "4300": "PROGRAMS"}
    expected: dict[tuple[str, str], Decimal] = defaultdict(Decimal)
    for line in csv_rows("finance_ledger.csv"):
        stream = stream_for.get(line["account_number"])
        if stream and line["posting_date"].startswith("2026-10"):
            segment = line["fund_code"] if stream == "GIFTS" else line["branch_class"]
            expected[(stream, segment)] += Decimal(line["credit"] or 0) - Decimal(line["debit"] or 0)
    actual = {(r["stream"], r["segment"]): r["amount"]
              for r in query(db, "SELECT stream, segment, amount FROM recon.v_ledger_totals WHERE period_start = '2026-10-01'")}
    assert actual == dict(expected)


def test_loading_the_same_files_again_changes_nothing(db, loaded) -> None:
    before = query(db, "SELECT stream, segment, amount FROM recon.v_source_totals ORDER BY stream, segment")
    counts_before = query(db, "SELECT (SELECT COUNT(*) FROM core.donation_gift) g, (SELECT COUNT(*) FROM core.ledger_line) l, "
                              "(SELECT COUNT(*) FROM audit.change_log) a")
    _, run_id = load_folder(db, DEFAULT_SOURCES, "same files again")
    steps = query(db, "SELECT SUM(rows_inserted) ins, SUM(rows_updated) upd FROM etl.load_step WHERE load_run_id = %s", (run_id,))[0]
    assert (steps["ins"], steps["upd"]) == (0, 0)
    assert query(db, "SELECT stream, segment, amount FROM recon.v_source_totals ORDER BY stream, segment") == before
    assert query(db, "SELECT (SELECT COUNT(*) FROM core.donation_gift) g, (SELECT COUNT(*) FROM core.ledger_line) l, "
                     "(SELECT COUNT(*) FROM audit.change_log) a") == counts_before
