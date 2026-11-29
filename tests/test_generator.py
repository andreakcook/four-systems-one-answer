"""Offline checks on the sample exports. No database needed."""

from __future__ import annotations

import csv
import filecmp
import sys
from collections import defaultdict
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "data" / "sources"
sys.path.insert(0, str(ROOT / "scripts"))

import generate_sources as gen  # noqa: E402


def rows(name: str) -> list[dict[str, str]]:
    with open(SOURCES / name, newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def test_generator_is_deterministic_and_matches_committed_files(tmp_path: Path) -> None:
    gen.generate(tmp_path)
    for path in SOURCES.glob("*.csv"):
        assert filecmp.cmp(path, tmp_path / path.name, shallow=False), f"{path.name} differs from a fresh generate"


def test_every_journal_entry_balances() -> None:
    totals: dict[str, list[Decimal]] = defaultdict(lambda: [Decimal(0), Decimal(0)])
    for line in rows("finance_ledger.csv"):
        totals[line["je_number"]][0] += Decimal(line["debit"] or 0)
        totals[line["je_number"]][1] += Decimal(line["credit"] or 0)
    assert totals
    assert all(debit == credit for debit, credit in totals.values())


def test_planted_moments_are_in_the_exports() -> None:
    dues = rows("membership_dues.csv")
    gifts = rows("donations_gifts.csv")
    registrations = rows("programs_registrations.csv")
    ledger = rows("finance_ledger.csv")
    member_ids = {m["member_id"] for m in rows("membership_members.csv")}

    late = [d for d in dues if d["charge_date"] == "2026-10-30"]
    assert [(d["branch"], d["amount"]) for d in late] == [("LAKESIDE", "120.00")]

    charge_ids = [d["charge_id"] for d in dues]
    duplicated = {c for c in charge_ids if charge_ids.count(c) > 1}
    assert len(duplicated) == 1
    assert {d["amount"] for d in dues if d["charge_id"] in duplicated} == {"80.00", "120.00"}

    late_gift = next(g for g in gifts if g["gift_id"] == gen.LATE_GIFT_ID)
    assert late_gift["gift_date"] == "2026-10-31" and late_gift["deposit_batch"] == "DEP-20261102"
    assert any(line["posting_date"] == "2026-11-02" for line in ledger), "late gift is booked in November"

    assert [g["gift_id"] for g in gifts if not g["amount"]] == ["G-0BAD"]
    assert not any(g["fund_code"] == "FAM" for g in gifts)
    assert any(line["fund_code"] == "FAM" and line["credit"] == "500.00" for line in ledger)

    unknown = sorted(r["member_id"] for r in registrations if r["member_id"] not in member_ids)
    assert unknown == sorted(gen.UNKNOWN_MEMBER_IDS)


def test_sample_data_is_fictional() -> None:
    members = rows("membership_members.csv")
    assert all(m["email"].endswith("@example.org") for m in members if m["email"])  # children have no email
    text = "".join(path.read_text(encoding="utf-8") for path in SOURCES.glob("*.csv")).lower()
    assert "ymca" not in text
