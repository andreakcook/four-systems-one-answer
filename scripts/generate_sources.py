"""Generate the four sample source-system exports for October 2026.

Fictional organization: Riverbend Community Association (three branches).
Households and members come from data/seed/ (copied from riverbend-demo-data).
Everything is synthetic. Random seeds are fixed, so every run writes identical files.

Four systems, five files:
    membership_members.csv      membership system, member roster
    membership_dues.csv         membership system, October dues charges
    donations_gifts.csv         donor database, gifts
    finance_ledger.csv          finance system, general ledger lines (all accounts)
    programs_registrations.csv  program system, registrations, fees and attendance

Planted story moments (the reconciliation must find every one):
    1. DUES, Lakeside: one family charge added on Oct 30 after finance posted dues on Oct 29.
       Membership is 120.00 higher than the ledger.
    2. PROGRAMS: one 95.00 swim lesson fee from Downtown was booked to the North class.
       Downtown is 95.00 short, North is 95.00 over (equal and opposite).
    3. GIFTS, GEN: a 1,000.00 gift dated Oct 31 was deposited Nov 2, so the ledger books it in November.
    4. GIFTS, FAM: a 500.00 check went straight to finance and was never entered in the donor database.
    5. Data quality: a dues charge exported twice with two different amounts, a gift with a blank
       amount, and two program registrations for member IDs the membership system has never seen.
"""

from __future__ import annotations

import argparse
import csv
import random
from collections import defaultdict
from datetime import date, timedelta
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SEED_DIR = ROOT / "data" / "seed"
OUT_DIR = ROOT / "data" / "sources"

PERIOD_START = date(2026, 10, 1)
BRANCH_CODE = {"FAC-NORTH": "NORTH", "FAC-LAKESIDE": "LAKESIDE", "FAC-DOWNTOWN": "DOWNTOWN"}
CENT = Decimal("0.01")

# Story constants, also asserted by tests/test_generator.py
LATE_DUES_HOUSEHOLD_BRANCH = "LAKESIDE"
LATE_DUES_AMOUNT = Decimal("120.00")
MISCODED_FEE = Decimal("95.00")
LATE_GIFT_ID = "G-1031"
LATE_GIFT_AMOUNT = Decimal("1000.00")
FAM_CHECK_AMOUNT = Decimal("500.00")
UNKNOWN_MEMBER_IDS = ("M-0999", "M-1004")

PROGRAMS = [
    # code, name, fee, sessions, branches
    ("SWIM-Y", "Youth Swim Lessons", Decimal("95.00"), 8, ["LAKESIDE", "DOWNTOWN"]),
    ("PKBL-A", "Adult Pickleball League", Decimal("40.00"), 4, ["NORTH", "DOWNTOWN"]),
    ("STR-S", "Senior Strength", Decimal("30.00"), 8, ["NORTH", "LAKESIDE"]),
    ("LEAD-T", "Teen Leadership Club", Decimal("60.00"), 4, ["NORTH", "LAKESIDE", "DOWNTOWN"]),
    ("YOGA-F", "Family Yoga", Decimal("45.00"), 4, ["DOWNTOWN", "LAKESIDE"]),
]
FUNDS = ["GEN", "EVT", "YTH", "AQU"]  # FAM gets no donor-database gifts in October on purpose


def money(value: Decimal) -> str:
    return str(value.quantize(CENT))


def read_seed(name: str) -> list[dict[str, str]]:
    with open(SEED_DIR / f"riverbend_{name}.csv", newline="", encoding="utf-8") as handle:
        return list(csv.DictReader(handle))


def write_csv(path: Path, fields: list[str], rows: list[dict[str, str]]) -> None:
    with open(path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fields, lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def build_members(members: list[dict[str, str]]) -> list[dict[str, str]]:
    return [
        {
            "member_id": m["member_id"],
            "household_id": m["household_id"],
            "first_name": m["first_name"],
            "last_name": m["last_name"],
            "email": m["email"],
            "home_branch": BRANCH_CODE[m["home_branch_id"]],
            "status": m["status"],
            "join_date": m["join_date"],
        }
        for m in members
    ]


def build_dues(households: list[dict[str, str]]) -> tuple[list[dict[str, str]], dict[str, str]]:
    """One October dues charge per household. Returns rows plus the story keys used."""
    rows = []
    for h in households:
        rows.append(
            {
                "charge_id": f"DU-202610-{h['household_id']}",
                "household_id": h["household_id"],
                "branch": BRANCH_CODE[h["home_branch_id"]],
                "membership_type": h["membership_type"],
                "charge_date": "2026-10-01",
                "amount": money(Decimal(h["monthly_dues"])),
            }
        )
    # Moment 1: a new Lakeside family joins Oct 30, after finance posted dues on Oct 29.
    late_household = next(
        h for h in households if BRANCH_CODE[h["home_branch_id"]] == LATE_DUES_HOUSEHOLD_BRANCH and h["membership_type"] == "Family"
    )
    rows.append(
        {
            "charge_id": "DU-202610-NEW-0001",
            "household_id": late_household["household_id"],
            "branch": LATE_DUES_HOUSEHOLD_BRANCH,
            "membership_type": "Family",
            "charge_date": "2026-10-30",
            "amount": money(LATE_DUES_AMOUNT),
        }
    )
    # Moment 5a: one North couple's charge exported twice with two different amounts.
    dup_household = next(h for h in households if BRANCH_CODE[h["home_branch_id"]] == "NORTH" and h["membership_type"] == "Couple")
    dup_charge_id = f"DU-202610-{dup_household['household_id']}"
    original = next(r for r in rows if r["charge_id"] == dup_charge_id)
    rows.append({**original, "membership_type": "Family", "amount": "120.00"})
    return rows, {"late_charge_id": "DU-202610-NEW-0001", "duplicate_charge_id": dup_charge_id}


def build_gifts(households: list[dict[str, str]], rng: random.Random) -> list[dict[str, str]]:
    amounts = [Decimal(a) for a in ("25", "35", "50", "75", "100", "150", "250", "500")]
    rows = []
    gift_number = 1
    for day in range(1, 31):
        gift_date = PERIOD_START + timedelta(days=day - 1)
        for _ in range(rng.choice((2, 3, 4))):
            household = rng.choice(households)
            rows.append(
                {
                    "gift_id": f"G-{gift_number:04d}",
                    "donor_household_id": household["household_id"],
                    "gift_date": gift_date.isoformat(),
                    "amount": money(rng.choice(amounts)),
                    "fund_code": rng.choices(FUNDS, weights=(6, 2, 2, 1))[0],
                    "payment_method": rng.choice(("Card", "Card", "Check", "ACH")),
                    "deposit_batch": f"DEP-{gift_date:%Y%m%d}",
                }
            )
            gift_number += 1
    # Moment 3: Oct 31 gift deposited Nov 2.
    rows.append(
        {
            "gift_id": LATE_GIFT_ID,
            "donor_household_id": households[15]["household_id"],
            "gift_date": "2026-10-31",
            "amount": money(LATE_GIFT_AMOUNT),
            "fund_code": "GEN",
            "payment_method": "Check",
            "deposit_batch": "DEP-20261102",
        }
    )
    # Moment 5b: a gift row exported with a blank amount.
    rows.append(
        {
            "gift_id": "G-0BAD",
            "donor_household_id": households[40]["household_id"],
            "gift_date": "2026-10-14",
            "amount": "",
            "fund_code": "YTH",
            "payment_method": "Card",
            "deposit_batch": "DEP-20261014",
        }
    )
    return rows


def build_registrations(members: list[dict[str, str]], rng: random.Random) -> tuple[list[dict[str, str]], str]:
    rows = []
    number = 1
    for code, name, fee, sessions, branches in PROGRAMS:
        for branch in branches:
            pool = [m for m in members if BRANCH_CODE[m["home_branch_id"]] == branch]
            for member in rng.sample(pool, 9):
                rows.append(
                    {
                        "registration_id": f"R-{number:04d}",
                        "member_id": member["member_id"],
                        "program_code": code,
                        "program_name": name,
                        "branch": branch,
                        "start_date": "2026-10-05",
                        "fee": money(fee),
                        "sessions_scheduled": str(sessions),
                        "sessions_attended": str(rng.randint(max(0, sessions - 3), sessions)),
                    }
                )
                number += 1
    # Moment 5c: two registrations for member IDs the membership system has never seen.
    for member_id, branch in zip(UNKNOWN_MEMBER_IDS, ("NORTH", "DOWNTOWN")):
        rows.append(
            {
                "registration_id": f"R-{number:04d}",
                "member_id": member_id,
                "program_code": "PKBL-A",
                "program_name": "Adult Pickleball League",
                "branch": branch,
                "start_date": "2026-10-05",
                "fee": "40.00",
                "sessions_scheduled": "4",
                "sessions_attended": "4",
            }
        )
        number += 1
    miscoded = next(r for r in rows if r["program_code"] == "SWIM-Y" and r["branch"] == "DOWNTOWN")
    return rows, miscoded["registration_id"]


class Ledger:
    """Builds balanced journal entries. Revenue is a credit; cash or receivable is the debit."""

    def __init__(self) -> None:
        self.rows: list[dict[str, str]] = []
        self.count = 0

    def entry(self, when: date, memo: str, lines: list[tuple[str, str, str, str, Decimal, Decimal]]) -> None:
        self.count += 1
        je = f"JE-{when:%Y%m}-{self.count:03d}"
        total_debit = sum(line[4] for line in lines)
        total_credit = sum(line[5] for line in lines)
        if total_debit != total_credit:
            raise ValueError(f"{je} does not balance: {total_debit} vs {total_credit}")
        for number, (account, name, branch, fund, debit, credit) in enumerate(lines, start=1):
            self.rows.append(
                {
                    "je_number": je,
                    "line_no": str(number),
                    "posting_date": when.isoformat(),
                    "account_number": account,
                    "account_name": name,
                    "branch_class": branch,
                    "fund_code": fund,
                    "memo": memo,
                    "debit": money(debit) if debit else "",
                    "credit": money(credit) if credit else "",
                }
            )


def build_ledger(dues, dues_keys, gifts, registrations, miscoded_registration_id) -> list[dict[str, str]]:
    ledger = Ledger()
    zero = Decimal("0")

    # Dues: posted by branch on Oct 29 from the membership billing report run that morning.
    # The duplicate charge was posted once at its original amount (finance saw it once).
    seen = set()
    by_branch: dict[str, Decimal] = defaultdict(Decimal)
    for row in dues:
        if row["charge_id"] in seen or row["charge_date"] > "2026-10-29":
            continue
        seen.add(row["charge_id"])
        by_branch[row["branch"]] += Decimal(row["amount"])
    for branch in ("NORTH", "LAKESIDE", "DOWNTOWN"):
        amount = by_branch[branch]
        ledger.entry(
            date(2026, 10, 29),
            f"October membership dues, {branch.title()}",
            [
                ("1200", "Dues Receivable", branch, "", amount, zero),
                ("4100", "Membership Dues Revenue", branch, "", zero, amount),
            ],
        )

    # Gifts: one entry per deposit batch, a revenue line per fund. Blank amounts never reach the bank.
    batches: dict[str, dict[str, Decimal]] = defaultdict(lambda: defaultdict(Decimal))
    for gift in gifts:
        if gift["amount"]:
            batches[gift["deposit_batch"]][gift["fund_code"]] += Decimal(gift["amount"])
    for batch in sorted(batches):
        when = date(int(batch[4:8]), int(batch[8:10]), int(batch[10:12]))
        funds = batches[batch]
        lines = [("1010", "Operating Checking", "", "", sum(funds.values()), zero)]
        lines += [("4200", "Contributions", "", fund, zero, funds[fund]) for fund in sorted(funds)]
        ledger.entry(when, f"Gift deposit {batch}", lines)

    # Moment 4: a check mailed to finance for the Family Assistance Fund, never entered as a gift.
    ledger.entry(
        date(2026, 10, 20),
        "Check received by mail, Family Assistance",
        [
            ("1010", "Operating Checking", "", "", FAM_CHECK_AMOUNT, zero),
            ("4200", "Contributions", "", "FAM", zero, FAM_CHECK_AMOUNT),
        ],
    )

    # Program fees: posted by branch at month end. One Downtown swim fee is coded to North (moment 2).
    fees: dict[str, Decimal] = defaultdict(Decimal)
    for reg in registrations:
        branch = "NORTH" if reg["registration_id"] == miscoded_registration_id else reg["branch"]
        fees[branch] += Decimal(reg["fee"])
    for branch in ("NORTH", "LAKESIDE", "DOWNTOWN"):
        ledger.entry(
            date(2026, 10, 31),
            f"October program fees, {branch.title()}",
            [
                ("1010", "Operating Checking", "", "", fees[branch], zero),
                ("4300", "Program Fee Revenue", branch, "", zero, fees[branch]),
            ],
        )

    # Ordinary expense activity, so the reconciliation has to pick revenue accounts out of a real ledger.
    for branch, rent in (("NORTH", "4200.00"), ("LAKESIDE", "3900.00"), ("DOWNTOWN", "4600.00")):
        ledger.entry(
            date(2026, 10, 1),
            f"October facility lease, {branch.title()}",
            [
                ("6100", "Facility Lease", branch, "", Decimal(rent), zero),
                ("1010", "Operating Checking", "", "", zero, Decimal(rent)),
            ],
        )
    return ledger.rows


def generate(out_dir: Path) -> dict[str, str]:
    households = read_seed("households")
    members = read_seed("members")
    rng = random.Random(20261031)

    member_rows = build_members(members)
    dues, dues_keys = build_dues(households)
    gifts = build_gifts(households, rng)
    registrations, miscoded_id = build_registrations(members, rng)
    ledger = build_ledger(dues, dues_keys, gifts, registrations, miscoded_id)

    out_dir.mkdir(parents=True, exist_ok=True)
    write_csv(out_dir / "membership_members.csv", list(member_rows[0]), member_rows)
    write_csv(out_dir / "membership_dues.csv", list(dues[0]), dues)
    write_csv(out_dir / "donations_gifts.csv", list(gifts[0]), gifts)
    write_csv(out_dir / "programs_registrations.csv", list(registrations[0]), registrations)
    write_csv(out_dir / "finance_ledger.csv", list(ledger[0]), ledger)
    return {**dues_keys, "miscoded_registration_id": miscoded_id}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--out", type=Path, default=OUT_DIR)
    args = parser.parse_args()
    keys = generate(args.out)
    print(f"Wrote five exports to {args.out}")
    for key, value in keys.items():
        print(f"  {key}: {value}")


if __name__ == "__main__":
    main()
