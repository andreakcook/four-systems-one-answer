"""The four source systems and how each export lands in staging.

Each source reads raw rows. Here every source is a CSV export; in a client build the membership
and donor systems are usually read from their REST APIs instead. Only `read_rows` changes: the
staging table, the column list and everything downstream stay the same.
"""

from __future__ import annotations

import csv
from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Source:
    system: str
    file_name: str
    staging_table: str
    columns: tuple[str, ...]

    def read_rows(self, folder: Path) -> list[tuple[str | None, ...]]:
        path = folder / self.file_name
        with open(path, newline="", encoding="utf-8") as handle:
            reader = csv.DictReader(handle)
            missing = [column for column in self.columns if column not in (reader.fieldnames or [])]
            if missing:
                raise ValueError(f"{path.name} is missing columns: {', '.join(missing)}")
            # Blank cells stay as empty strings: the procedures decide what blank means, per column.
            return [tuple(row[column] for column in self.columns) for row in reader]


SOURCES: tuple[Source, ...] = (
    Source("Membership system", "membership_members.csv", "stg.membership_member",
           ("member_id", "household_id", "first_name", "last_name", "email", "home_branch", "status", "join_date")),
    Source("Membership system", "membership_dues.csv", "stg.membership_dues",
           ("charge_id", "household_id", "branch", "membership_type", "charge_date", "amount")),
    Source("Donor database", "donations_gifts.csv", "stg.donation_gift",
           ("gift_id", "donor_household_id", "gift_date", "amount", "fund_code", "payment_method", "deposit_batch")),
    Source("Finance system", "finance_ledger.csv", "stg.ledger_line",
           ("je_number", "line_no", "posting_date", "account_number", "account_name", "branch_class", "fund_code",
            "memo", "debit", "credit")),
    Source("Program system", "programs_registrations.csv", "stg.program_registration",
           ("registration_id", "member_id", "program_code", "program_name", "branch", "start_date", "fee",
            "sessions_scheduled", "sessions_attended")),
)
