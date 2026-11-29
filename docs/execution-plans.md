# Execution plans and indexing

Measured 2026-11-14 on Azure SQL Database (serverless, free offer) with 504,108 ledger lines, 106 of them in October 2026. Every figure below is from the ACTUAL plan (`SET STATISTICS XML ON`), not an estimate. Regenerate with `python scripts/plan_report.py`.

| Query | Operators reading tables | Logical reads | Rows read (all tables) | CPU ms | Elapsed ms | Est. cost |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| One month of ledger totals, covering index (what the build uses) | Clustered Index Scan on `revenue_account` (`PK_revenue_account`)<br>Index Seek on `ledger_line` (`IX_ledger_line_period_account`) | 11 | 66 | 0 | 0 | 0.0196 |
| Same query, index ignored (forced to read the clustered table) | Clustered Index Scan on `ledger_line` (`PK_ledger_line`)<br>Clustered Index Seek on `revenue_account` (`PK_revenue_account`) | 21,547 | 504,171 | 82 | 82 | 16.1692 |
| The full reconciliation for one month: recon.tvf_reconciliation | Clustered Index Scan on `revenue_account` (`PK_revenue_account`)<br>Index Seek on `ledger_line` (`IX_ledger_line_period_account`)<br>Index Seek on `membership_dues` (`IX_membership_dues_period_branch`)<br>Index Seek on `donation_gift` (`IX_donation_gift_period_fund`)<br>Index Seek on `program_registration` (`IX_program_registration_period_branch`) | 23 | 416 | 0 | 0 | 0.0510 |

## What the plans show

- **The covering index turns a table read into a range read.** With `IX_ledger_line_period_account` the optimizer seeks straight to October and reads 11 pages. Forced onto the clustered table it reads every page (21,547), about 1,959 times as many, to find the same 63 October revenue lines. That gap grows with every month of history; the seek does not.
- **Covering means no lookups.** The index carries `branch_code`, `fund_code`, `debit` and `credit` as included columns, so there is no Key Lookup back to the table for each row. (The scan on `revenue_account` is a three-row lookup table; scanning it is the cheapest way to read it.)
- **The month filter reaches every base table.** `recon.tvf_reconciliation` filters each side before the full outer join, so every source table is read with an Index Seek on its `period_start` index. A version that joined the unfiltered views and filtered on `COALESCE(...)` afterwards cannot push the month down.
- **`period_start` is a persisted computed column.** `DATEFROMPARTS(YEAR(d), MONTH(d), 1)` is deterministic, so it can be indexed; queries filter on an equality instead of wrapping the date column in a function, which would prevent a seek.
- **Statistics are refreshed after bulk loads.** `dev.usp_generate_history` ends with `UPDATE STATISTICS ... WITH FULLSCAN`, so row estimates match reality and the optimizer picks the seek on its own (no hints in production code).

## Indexing decisions

| Index | Serves | Why this shape |
| --- | --- | --- |
| `PK_ledger_line (je_number, line_no)` clustered | Upsert existence checks | The business key; every upsert probes it once per row. |
| `IX_ledger_line_period_account (period_start, account_number)` + INCLUDE | Ledger totals by month | Month first (equality), account second; covering. |
| `IX_donation_gift_period_fund`, `IX_membership_dues_period_branch`, `IX_program_registration_period_branch` | Source totals by month | Same pattern on each source. |
| `IX_exception_log_open` filtered `WHERE resolved_at IS NULL` | The work list | Only unresolved items are ever read; the index shrinks as items are closed. |
| `IX_stg_*_batch (load_batch_id)` | Each upsert reads one batch | Staging keeps every batch, so this stays a seek as history grows. |

## Keeping it healthy

`sql/ops/index_and_stats_health.sql` is a read-only check for fragmentation and stale statistics. Azure SQL Database takes automated backups with point-in-time restore, so backup jobs are not part of this build; on SQL Server on a VM or on-premises, a maintenance plan or Ola Hallengren's scripts would cover backups, index and statistics maintenance.

Raw plans: [`docs/plans/`](plans/). Open a `.sqlplan` file in SSMS or Azure Data Studio for the graphical view.
