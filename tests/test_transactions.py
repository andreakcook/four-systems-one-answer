"""Transactions: a changed record updates in place and leaves an audit row; a failure anywhere in
the batch rolls back all four systems and is still on record."""

from __future__ import annotations

from decimal import Decimal

import pytest
import pytds

from tests.conftest import append_csv, load_folder, query, rewrite_csv

FAULT_TRIGGER = """
CREATE OR ALTER TRIGGER core.trg_test_fault ON core.program_registration AFTER INSERT AS
BEGIN
    IF EXISTS (SELECT 1 FROM inserted WHERE registration_id = 'R-FAULT')
        THROW 50999, 'Injected fault: registrations step failed after gifts were written.', 1;
END;
"""

NEW_REGISTRATION = {
    "registration_id": "R-FAULT", "member_id": "M-0001", "program_code": "YOGA-F", "program_name": "Family Yoga",
    "branch": "DOWNTOWN", "start_date": "2026-10-05", "fee": "45.00", "sessions_scheduled": "4", "sessions_attended": "2",
}


def gift_amount(db, gift_id: str) -> Decimal:
    return query(db, "SELECT amount FROM core.donation_gift WHERE gift_id = %s", (gift_id,))[0]["amount"]


def change_gift(gift_id: str, amount: str):
    def change(row):
        if row["gift_id"] == gift_id:
            row["amount"] = amount
        return row
    return change


def test_changed_gift_updates_in_place_and_the_trigger_audits_it(db, loaded, sources_copy) -> None:
    original = gift_amount(db, "G-0001")
    rewrite_csv(sources_copy / "donations_gifts.csv", change_gift("G-0001", str(original + Decimal("10.00"))))
    batch_id, run_id = load_folder(db, sources_copy, "corrected gift")

    step = query(db, "SELECT rows_inserted, rows_updated FROM etl.load_step WHERE load_run_id = %s AND step_name = 'gifts'", (run_id,))[0]
    assert (step["rows_inserted"], step["rows_updated"]) == (0, 1)
    assert gift_amount(db, "G-0001") == original + Decimal("10.00")
    audit = query(db, "SELECT action, old_amount, new_amount, load_batch_id FROM audit.change_log "
                      "WHERE table_name = 'core.donation_gift' AND business_key = 'G-0001'")
    assert audit == [{"action": "UPDATE", "old_amount": original, "new_amount": original + Decimal("10.00"), "load_batch_id": batch_id}]


def test_failure_in_any_step_rolls_back_the_whole_batch_and_is_logged(db, loaded, sources_copy) -> None:
    before_amount = gift_amount(db, "G-0002")
    before_audit = query(db, "SELECT COUNT(*) n FROM audit.change_log")[0]["n"]
    rewrite_csv(sources_copy / "donations_gifts.csv", change_gift("G-0002", "999.00"))
    append_csv(sources_copy / "programs_registrations.csv", NEW_REGISTRATION)

    with db.cursor() as cursor:
        cursor.execute(FAULT_TRIGGER)
    try:
        with pytest.raises(pytds.Error, match="Injected fault"):
            load_folder(db, sources_copy, "batch that fails")
        run = query(db, "SELECT TOP (1) * FROM etl.load_run ORDER BY load_run_id DESC")[0]
        assert run["status"] == "FAILED"
        assert run["error_number"] == 50999
        assert "Injected fault" in run["error_message"]
        assert run["error_procedure"] == "trg_test_fault"  # ERROR_PROCEDURE() returns the name without its schema
        # Gifts ran before registrations, inside the same transaction: their update is gone too.
        assert gift_amount(db, "G-0002") == before_amount
        assert query(db, "SELECT COUNT(*) n FROM audit.change_log")[0]["n"] == before_audit
        assert query(db, "SELECT COUNT(*) n FROM etl.load_step WHERE load_run_id = %s", (run["load_run_id"],))[0]["n"] == 0
        assert query(db, "SELECT COUNT(*) n FROM core.program_registration WHERE registration_id = 'R-FAULT'")[0]["n"] == 0
        failed_batch = run["load_batch_id"]
    finally:
        with db.cursor() as cursor:
            cursor.execute("DROP TRIGGER IF EXISTS core.trg_test_fault;")

    # Staging kept the batch, so once the cause is fixed the same batch loads without re-extracting.
    with db.cursor() as cursor:
        cursor.execute("DECLARE @r INT; EXEC etl.usp_run_batch %s, @r OUTPUT; SELECT @r;", (failed_batch,))
        rerun_id = cursor.fetchone()[0]
    assert query(db, "SELECT status FROM etl.load_run WHERE load_run_id = %s", (rerun_id,))[0]["status"] == "SUCCEEDED"
    assert gift_amount(db, "G-0002") == Decimal("999.00")


def test_batch_refuses_to_run_inside_a_callers_transaction(db, loaded) -> None:
    with db.cursor() as cursor:
        cursor.execute("BEGIN TRANSACTION;")
        try:
            with pytest.raises(pytds.Error, match="owns its transaction"):
                cursor.execute("EXEC etl.usp_run_batch %s;", (loaded["batch_id"],))
        finally:
            cursor.execute("IF @@TRANCOUNT > 0 ROLLBACK;")


def test_an_upsert_procedure_commits_its_own_work_when_called_alone(db, loaded) -> None:
    """Called outside the orchestrator, a step opens and commits its own transaction."""
    with db.cursor() as cursor:
        cursor.execute("EXEC etl.usp_upsert_gifts %s;", (loaded["batch_id"],))
        cursor.execute("SELECT @@TRANCOUNT;")
        assert cursor.fetchone()[0] == 0
    step = query(db, "SELECT TOP (1) step_name, load_run_id FROM etl.load_step ORDER BY load_step_id DESC")[0]
    assert step == {"step_name": "gifts", "load_run_id": None}


def test_two_sessions_loading_the_same_new_key_serialize(db, loaded, sources_copy) -> None:
    """Azure SQL reads with row versioning by default, so a plain existence check would not block.
    UPDLOCK, HOLDLOCK makes the second session wait for the first instead of racing it to the insert."""
    from fsoa.db import connect
    from fsoa.load import stage_folder

    append_csv(sources_copy / "donations_gifts.csv", {
        "gift_id": "G-RACE", "donor_household_id": "HH-001", "gift_date": "2026-10-20", "amount": "60.00",
        "fund_code": "GEN", "payment_method": "Card", "deposit_batch": "DEP-20261020"})
    batch_id, _ = stage_folder(db, sources_copy, "race test")

    first, second = connect(), connect()
    try:
        with first.cursor() as a:
            a.execute("BEGIN TRANSACTION;")  # its own batch: parameterized calls run inside sp_executesql
            a.execute("EXEC etl.usp_upsert_gifts %s;", (batch_id,))  # joins the open transaction and keeps its locks
            with second.cursor() as b:
                with pytest.raises(pytds.Error, match="(?i)lock request time ?out"):
                    b.execute("SET LOCK_TIMEOUT 3000; EXEC etl.usp_upsert_gifts %s;", (batch_id,))
            a.execute("COMMIT TRANSACTION;")
        with second.cursor() as b:
            b.execute("SET LOCK_TIMEOUT -1; EXEC etl.usp_upsert_gifts %s;", (batch_id,))
    finally:
        first.close()
        second.close()

    assert query(db, "SELECT COUNT(*) n FROM core.donation_gift WHERE gift_id = 'G-RACE'")[0]["n"] == 1
    last = query(db, "SELECT TOP (1) rows_inserted FROM etl.load_step WHERE step_name = 'gifts' ORDER BY load_step_id DESC")[0]
    assert last["rows_inserted"] == 0  # the second session found the first one's row and inserted nothing


def test_changed_dues_charge_is_audited_too(db, loaded, sources_copy) -> None:
    def change(row):
        if row["charge_id"] == "DU-202610-HH-001":
            row["amount"] = "55.00"
        return row
    rewrite_csv(sources_copy / "membership_dues.csv", change)
    load_folder(db, sources_copy, "corrected dues")
    audit = query(db, "SELECT action, new_amount FROM audit.change_log "
                      "WHERE table_name = 'core.membership_dues' AND business_key = 'DU-202610-HH-001'")
    assert audit == [{"action": "UPDATE", "new_amount": Decimal("55.00")}]
