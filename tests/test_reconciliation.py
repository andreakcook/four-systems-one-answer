"""The reconciliation: one agreed number per stream, and every disagreement on the list with an owner."""

from __future__ import annotations

from decimal import Decimal

import pytest
import pytds

from tests.conftest import PERIOD, query

EXPECTED_STATUS = {
    ("DUES", "DOWNTOWN"): ("MATCHED", Decimal("0.00")),
    ("DUES", "LAKESIDE"): ("VARIANCE", Decimal("120.00")),     # family added after finance posted
    ("DUES", "NORTH"): ("VARIANCE", Decimal("-80.00")),        # conflicting duplicate rejected at load
    ("GIFTS", "AQU"): ("MATCHED", Decimal("0.00")),
    ("GIFTS", "EVT"): ("MATCHED", Decimal("0.00")),
    ("GIFTS", "FAM"): ("LEDGER_ONLY", Decimal("-500.00")),     # check went straight to finance
    ("GIFTS", "GEN"): ("VARIANCE", Decimal("1000.00")),        # Oct 31 gift deposited Nov 2
    ("GIFTS", "YTH"): ("MATCHED", Decimal("0.00")),
    ("PROGRAMS", "DOWNTOWN"): ("VARIANCE", Decimal("95.00")),  # swim fee booked to North
    ("PROGRAMS", "LAKESIDE"): ("MATCHED", Decimal("0.00")),
    ("PROGRAMS", "NORTH"): ("VARIANCE", Decimal("-95.00")),
}

EXPECTED_EXCEPTIONS = sorted([
    ("MISCODED_SEGMENT", "PROGRAMS", "DOWNTOWN", None),
    ("AMOUNT_VARIANCE", "DUES", "LAKESIDE", None),
    ("AMOUNT_VARIANCE", "DUES", "NORTH", None),
    ("AMOUNT_VARIANCE", "GIFTS", "GEN", None),
    ("LEDGER_ONLY", "GIFTS", "FAM", None),
    ("UNKNOWN_MEMBER", "PROGRAMS", "NORTH", "R-0100"),
    ("UNKNOWN_MEMBER", "PROGRAMS", "DOWNTOWN", "R-0101"),
    ("REJECTED_ROW", None, None, "DU-202610-HH-003"),
    ("REJECTED_ROW", None, None, "DU-202610-HH-003"),
    ("REJECTED_ROW", None, None, "G-0BAD"),
], key=str)


def test_every_segment_has_the_expected_status_and_variance(db, loaded) -> None:
    rows = query(db, "SELECT stream, segment, status, variance FROM recon.tvf_reconciliation(%s)", (PERIOD,))
    assert {(r["stream"], r["segment"]): (r["status"], r["variance"]) for r in rows} == EXPECTED_STATUS


def test_exception_log_holds_exactly_the_planted_disagreements(db, loaded) -> None:
    rows = query(db, "SELECT exception_type, stream, segment, record_key FROM recon.v_open_exceptions WHERE recon_run_id = %s",
                 (loaded["recon_run_id"],))
    assert sorted(((r["exception_type"], r["stream"], r["segment"], r["record_key"]) for r in rows), key=str) == EXPECTED_EXCEPTIONS


def test_every_segment_that_disagrees_is_on_the_list_once(db, loaded) -> None:
    unmatched = {(r["stream"], r["segment"]) for r in
                 query(db, "SELECT stream, segment FROM recon.tvf_reconciliation(%s) WHERE status <> 'MATCHED'", (PERIOD,))}
    listed = query(db, "SELECT exception_type, stream, segment, detail FROM recon.v_open_exceptions "
                       "WHERE recon_run_id = %s AND exception_type IN ('MISCODED_SEGMENT','AMOUNT_VARIANCE','SOURCE_ONLY','LEDGER_ONLY')",
                   (loaded["recon_run_id"],))
    covered = []
    for row in listed:
        covered.append((row["stream"], row["segment"]))
        if row["exception_type"] == "MISCODED_SEGMENT":
            covered.append(("PROGRAMS", "NORTH"))  # the pair's other side, named in the detail
            assert "booked to NORTH" in row["detail"]
    assert sorted(covered) == sorted(unmatched)


def test_agreed_numbers_are_the_ledger_and_differences_add_up(db, loaded) -> None:
    rows = {r["stream"]: r for r in query(db, "SELECT * FROM recon.v_agreed_numbers WHERE period_start = %s", (PERIOD,))}
    assert {s: r["agreed_amount"] for s, r in rows.items()} == {
        "DUES": Decimal("11950.00"), "GIFTS": Decimal("11790.00"), "PROGRAMS": Decimal("5480.00")}
    assert {s: r["net_difference"] for s, r in rows.items()} == {
        "DUES": Decimal("40.00"), "GIFTS": Decimal("500.00"), "PROGRAMS": Decimal("0.00")}
    for row in rows.values():
        assert row["source_amount"] - row["agreed_amount"] == row["net_difference"]


def test_every_exception_has_an_owner_and_a_next_step(db, loaded) -> None:
    rows = query(db, "SELECT owner_role, next_step, detail FROM recon.v_open_exceptions WHERE recon_run_id = %s",
                 (loaded["recon_run_id"],))
    assert rows and all(r["owner_role"] and r["next_step"] and r["detail"] for r in rows)
    details = " ".join(r["detail"] for r in rows)
    assert "(amount 80.00)" in details and "(amount 120.00)" in details and "(amount blank)" in details


def test_a_new_run_replaces_the_open_list_and_keeps_history(db, loaded) -> None:
    with db.cursor() as cursor:
        cursor.execute("EXEC recon.usp_run_reconciliation %s;", (PERIOD,))
        while cursor.nextset():
            pass
    runs = query(db, "SELECT recon_run_id, exceptions FROM recon.recon_run WHERE period_start = %s ORDER BY recon_run_id", (PERIOD,))
    assert len(runs) >= 2 and runs[-1]["exceptions"] == runs[0]["exceptions"] == len(EXPECTED_EXCEPTIONS)
    open_runs = query(db, "SELECT DISTINCT recon_run_id FROM recon.v_open_exceptions WHERE period_start = %s", (PERIOD,))
    assert [r["recon_run_id"] for r in open_runs] == [runs[-1]["recon_run_id"]]


def test_reconciliation_refuses_a_date_that_is_not_a_month_start(db, loaded) -> None:
    with pytest.raises(pytds.Error, match="first day of the month"):
        with db.cursor() as cursor:
            cursor.execute("EXEC recon.usp_run_reconciliation '2026-10-15';")


def test_rejected_rows_appear_only_in_their_own_month(db, loaded) -> None:
    with db.cursor() as cursor:
        cursor.execute("DECLARE @r INT; EXEC recon.usp_run_reconciliation '2026-11-01', @r OUTPUT; SELECT @r;")
        last = None
        while True:
            if cursor.description:
                last = cursor.fetchall()
            if not cursor.nextset():
                break
    november_run = last[-1][0]
    types = [r["exception_type"] for r in query(db, "SELECT exception_type FROM recon.v_open_exceptions WHERE recon_run_id = %s",
                                                (november_run,))]
    assert "REJECTED_ROW" not in types          # October's rejects stay in October
    assert types == ["LEDGER_ONLY"]             # the Oct 31 gift, deposited and booked Nov 2
