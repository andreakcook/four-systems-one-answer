"""Measure the execution plans behind the reconciliation, with and without the covering index.

    python scripts/plan_report.py            # 72 months x 7,000 history lines, then measure
    python scripts/plan_report.py --keep     # leave the history volume in place afterwards

Loads the sample month, adds six years of synthetic ledger history in one set-based T-SQL statement,
then runs each query with SET STATISTICS XML ON to capture the ACTUAL plan: operators, logical reads,
CPU and elapsed time. Writes docs/execution-plans.md and the raw .sqlplan files (open them in SSMS
or Azure Data Studio to see the graphical plan).
"""

from __future__ import annotations

import argparse
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from fsoa.db import connect, query  # noqa: E402
from fsoa.deploy import deploy  # noqa: E402
from fsoa.load import DEFAULT_PERIOD, DEFAULT_SOURCES, reconcile, run_batch, stage_folder  # noqa: E402

NS = "{http://schemas.microsoft.com/sqlserver/2004/07/showplan}"
PLANS_DIR = ROOT / "docs" / "plans"
REPORT = ROOT / "docs" / "execution-plans.md"

LEDGER_MONTH = """
SELECT ra.stream,
       segment = CASE ra.segment_basis WHEN 'BRANCH' THEN l.branch_code ELSE l.fund_code END,
       amount  = SUM(l.credit - l.debit)
FROM core.ledger_line AS l {hint}
JOIN core.revenue_account AS ra ON ra.account_number = l.account_number
WHERE l.period_start = '2026-10-01'
GROUP BY ra.stream, CASE ra.segment_basis WHEN 'BRANCH' THEN l.branch_code ELSE l.fund_code END
OPTION (RECOMPILE);"""

QUERIES = [
    ("ledger-month-with-index", "One month of ledger totals, covering index (what the build uses)",
     LEDGER_MONTH.format(hint="")),
    ("ledger-month-forced-scan", "Same query, index ignored (forced to read the clustered table)",
     LEDGER_MONTH.format(hint="WITH (INDEX(PK_ledger_line))")),
    ("reconciliation-month", "The full reconciliation for one month: recon.tvf_reconciliation",
     "SELECT * FROM recon.tvf_reconciliation('2026-10-01') OPTION (RECOMPILE);"),
]


@dataclass
class Measured:
    slug: str
    title: str
    operators: list[tuple[str, str, str]]
    logical_reads: int
    rows_read: int
    ledger_rows_read: int
    cpu_ms: int
    elapsed_ms: int
    subtree_cost: float
    plan_xml: str


def measure(connection, slug: str, title: str, sql: str) -> Measured:
    with connection.cursor() as cursor:
        cursor.execute("SET STATISTICS XML ON;")
        try:
            cursor.execute(sql)
            plan_xml = ""
            while True:
                if cursor.description:
                    rows = cursor.fetchall()
                    if cursor.description[0][0] == "Microsoft SQL Server 2005 XML Showplan":
                        plan_xml = rows[0][0]
                if not cursor.nextset():
                    break
        finally:
            cursor.execute("SET STATISTICS XML OFF;")
    if not plan_xml:
        raise RuntimeError(f"No actual plan returned for {slug}")

    root = ET.fromstring(plan_xml)
    operators, reads, rows_read, ledger_rows = [], 0, 0, 0
    for relop in root.iter(f"{NS}RelOp"):
        for child in relop:
            obj = child.find(f"{NS}Object")
            if obj is not None and obj.get("Table"):
                operators.append((relop.get("PhysicalOp"), obj.get("Table").strip("[]"), (obj.get("Index") or "").strip("[]")))
                for counter in relop.iter(f"{NS}RunTimeCountersPerThread"):
                    reads += int(counter.get("ActualLogicalReads", 0))
                    rows = int(counter.get("ActualRowsRead", counter.get("ActualRows", 0)))
                    rows_read += rows
                    if obj.get("Table") == "[ledger_line]":
                        ledger_rows += rows
                break
    stats = root.find(f".//{NS}QueryTimeStats")
    statement = root.find(f".//{NS}StmtSimple")
    return Measured(slug, title, operators, reads, rows_read, ledger_rows,
                    int(stats.get("CpuTime", 0)) if stats is not None else 0,
                    int(stats.get("ElapsedTime", 0)) if stats is not None else 0,
                    float(statement.get("StatementSubTreeCost", 0)) if statement is not None else 0.0,
                    plan_xml)


def write_report(results: list[Measured], ledger_lines: int, month_lines: int) -> None:
    PLANS_DIR.mkdir(parents=True, exist_ok=True)
    for result in results:
        # The plan names the database by its internal ID; replace it so nothing environment-specific is published.
        public_xml = re.sub(r'Database="\[[^\]]*\]"', 'Database="[fsoa]"', result.plan_xml)
        (PLANS_DIR / f"{result.slug}.sqlplan").write_text(public_xml, encoding="utf-8")

    by_slug = {r.slug: r for r in results}
    seek, scan = by_slug["ledger-month-with-index"], by_slug["ledger-month-forced-scan"]
    lines = [
        "# Execution plans and indexing",
        "",
        f"Measured {datetime.now(timezone.utc):%Y-%m-%d} on Azure SQL Database (serverless, free offer) with "
        f"{ledger_lines:,} ledger lines, {month_lines:,} of them in October 2026. "
        "Every figure below is from the ACTUAL plan (`SET STATISTICS XML ON`), not an estimate. "
        "Regenerate with `python scripts/plan_report.py`.",
        "",
        "| Query | Operators reading tables | Logical reads | Rows read (all tables) | CPU ms | Elapsed ms | Est. cost |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        ops = "<br>".join(f"{op} on `{table}` (`{index}`)" for op, table, index in r.operators)
        lines.append(f"| {r.title} | {ops} | {r.logical_reads:,} | {r.rows_read:,} | {r.cpu_ms:,} | {r.elapsed_ms:,} | {r.subtree_cost:.4f} |")
    ratio = scan.logical_reads / seek.logical_reads if seek.logical_reads else 0
    lines += [
        "",
        "## What the plans show",
        "",
        f"- **The covering index turns a table read into a range read.** With `IX_ledger_line_period_account` the optimizer seeks "
        f"straight to October and reads {seek.logical_reads:,} pages. Forced onto the clustered table it reads every page "
        f"({scan.logical_reads:,}), about {ratio:,.0f} times as many, to find the same {seek.ledger_rows_read:,} October revenue lines. "
        "That gap grows with every month of history; the seek does not.",
        "- **Covering means no lookups.** The index carries `branch_code`, `fund_code`, `debit` and `credit` as included columns, "
        "so there is no Key Lookup back to the table for each row. (The scan on `revenue_account` is a three-row lookup table; "
        "scanning it is the cheapest way to read it.)",
        "- **The month filter reaches every base table.** `recon.tvf_reconciliation` filters each side before the full outer join, "
        "so every source table is read with an Index Seek on its `period_start` index. "
        "A version that joined the unfiltered views and filtered on `COALESCE(...)` afterwards cannot push the month down.",
        "- **`period_start` is a persisted computed column.** `DATEFROMPARTS(YEAR(d), MONTH(d), 1)` is deterministic, so it can be "
        "indexed; queries filter on an equality instead of wrapping the date column in a function, which would prevent a seek.",
        "- **Statistics are refreshed after bulk loads.** `dev.usp_generate_history` ends with `UPDATE STATISTICS ... WITH FULLSCAN`, "
        "so row estimates match reality and the optimizer picks the seek on its own (no hints in production code).",
        "",
        "## Indexing decisions",
        "",
        "| Index | Serves | Why this shape |",
        "| --- | --- | --- |",
        "| `PK_ledger_line (je_number, line_no)` clustered | Upsert existence checks | The business key; every upsert probes it once per row. |",
        "| `IX_ledger_line_period_account (period_start, account_number)` + INCLUDE | Ledger totals by month | Month first (equality), account second; covering. |",
        "| `IX_donation_gift_period_fund`, `IX_membership_dues_period_branch`, `IX_program_registration_period_branch` | Source totals by month | Same pattern on each source. |",
        "| `IX_exception_log_open` filtered `WHERE resolved_at IS NULL` | The work list | Only unresolved items are ever read; the index shrinks as items are closed. |",
        "| `IX_stg_*_batch (load_batch_id)` | Each upsert reads one batch | Staging keeps every batch, so this stays a seek as history grows. |",
        "",
        "## Keeping it healthy",
        "",
        "`sql/ops/index_and_stats_health.sql` is a read-only check for fragmentation and stale statistics. "
        "Azure SQL Database takes automated backups with point-in-time restore, so backup jobs are not part of this build; "
        "on SQL Server on a VM or on-premises, a maintenance plan or Ola Hallengren's scripts would cover backups, index and statistics maintenance.",
        "",
        "Raw plans: [`docs/plans/`](plans/). Open a `.sqlplan` file in SSMS or Azure Data Studio for the graphical view.",
        "",
    ]
    REPORT.write_text("\n".join(lines), encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--months", type=int, default=72)
    parser.add_argument("--lines-per-month", type=int, default=7000)
    parser.add_argument("--keep", action="store_true", help="keep the history volume afterwards")
    args = parser.parse_args()

    deploy(with_dev_helpers=True)  # this script needs the dev reset and history procedures
    with connect() as connection:
        with connection.cursor() as cursor:
            cursor.execute("EXEC dev.usp_reset_sample_data;")
        batch_id, _ = stage_folder(connection, DEFAULT_SOURCES, "sample exports for plan report")
        run_batch(connection, batch_id)
        with connection.cursor() as cursor:
            cursor.execute("EXEC dev.usp_generate_history @months = %s, @lines_per_month = %s;", (args.months, args.lines_per_month))
            while cursor.nextset():
                pass
        reconcile(connection, DEFAULT_PERIOD)
        ledger_lines = query(connection, "SELECT COUNT_BIG(*) n FROM core.ledger_line")[0]["n"]
        month_lines = query(connection, "SELECT COUNT_BIG(*) n FROM core.ledger_line WHERE period_start = '2026-10-01'")[0]["n"]
        for slug, title, sql in QUERIES:  # warm the buffer pool so timings compare like with like
            measure(connection, slug, title, sql)
        results = [measure(connection, slug, title, sql) for slug, title, sql in QUERIES]
        if not args.keep:
            with connection.cursor() as cursor:
                cursor.execute("EXEC dev.usp_reset_sample_data;")
            batch_id, _ = stage_folder(connection, DEFAULT_SOURCES, "sample exports")
            run_batch(connection, batch_id)
            reconcile(connection, DEFAULT_PERIOD)

    write_report(results, ledger_lines, month_lines)
    for r in results:
        print(f"{r.slug:<28} reads {r.logical_reads:>6,}  rows read {r.rows_read:>8,}  cpu {r.cpu_ms:>4} ms  elapsed {r.elapsed_ms:>4} ms")
    print(f"Wrote {REPORT.relative_to(ROOT)} and {len(results)} plans in {PLANS_DIR.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
