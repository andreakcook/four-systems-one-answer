![Four Systems, One Answer: our numbers live in four systems and never match. Which one is right?](docs/images/banner.png)

![License: All rights reserved](https://img.shields.io/badge/license-all%20rights%20reserved-lightgrey.svg)

**Our numbers live in four systems and never match. Which one is right?**

<!-- portfolio:glance -->
**At a glance**

**Try it live:** [Reconciliation results from a real run (static snapshot)](https://andreakcook.github.io/four-systems-one-answer/results/index.html)  
**Stack:** Azure SQL Database · T-SQL · Python  
**Tests:** 27 passing  
**More builds:** [andreakcook.github.io](https://andreakcook.github.io)
<!-- /portfolio:glance -->

## The problem and how we found it

**The pain.** Finance has one number, programs has another, and the board asks which one is right. Every month starts with an argument about the report instead of the work.

**The discovery question that surfaces it.** "Right now, when the board asks what you earned last month, whose number do you give, and how do you square it with the others?"

**The answer, in one line.** One Azure SQL database loads all four systems with T-SQL stored procedures, checks each revenue stream against the ledger, and writes a list of exactly where the systems disagree, each item with an owner.

The longer version:

Membership, donations, finance and programs each keep honest numbers in their own system, and each system does its job well. The trouble starts when a leader needs one figure. A family joins after finance posts dues, a check goes straight to the finance office, a swim lesson fee gets coded to the wrong branch, and the totals drift apart. Sorting it out by hand takes days, and the fix usually lands in a spreadsheet rather than in the system that caused it.

This repo answers the question for one fictional month (October 2026) at Riverbend Community Association, a three-branch organization with invented data. It lands four system exports in a staging layer, moves them into typed tables with stored procedures that run inside one transaction, and reconciles membership dues, gifts and program fees against the general ledger by branch and fund. The result is **one agreed number per stream, and a list of exactly where the systems disagree.**

**Where else this fits.** Anywhere revenue is recorded in one system and booked in another: clubs and gyms, camps, clinics, museums, franchises, or a growing business where sales, billing and accounting each keep their own totals.

## How it works

![How it works: land, load, check, fix the cause](docs/images/loop.png)

1. **Land.** A loader reads the four exports and inserts every row into `stg` tables as text, tagged with a batch number. A bad value never stops the landing; it gets judged in the next step. In a client build, the membership and donor systems are read from their APIs; only the reader changes.
2. **Load.** `etl.usp_run_batch` opens one transaction and calls five upsert procedures. Each one types and validates its rows with `TRY_CONVERT`, rejects bad rows with a reason and the raw record, flags keys that arrive twice with different values, updates only rows that changed and inserts new ones. Any error rolls back all four systems and is still written to the load log.
3. **Check.** `recon.usp_run_reconciliation` compares each stream with the ledger for one month, split the way finance books it. It pairs equal and opposite differences as a branch miscoding, and adds people the membership system has never seen and every rejected row.
4. **Fix the cause.** Each exception has a type, an owner and a next step. Nobody adjusts the report; the owner fixes the record, and next month's run proves it.

## What you'll see

| | |
| --- | --- |
| ![The agreed numbers for October 2026](docs/images/01-agreed-numbers.png) | ![Where each system stands, by branch and fund](docs/images/02-reconciliation.png) |
| **The agreed numbers.** The ledger is the book of record; each card shows how far the operating system is from it. Program fees agree in total but one entry sits in the wrong branch. | **Where each system stands.** Five of eleven segments match. The rest are the planted disagreements, each a different kind of problem. |
| ![The exception log, ten items with owners](docs/images/03-exception-log.png) | ![The load run: staged, inserted, updated, rejected](docs/images/04-load-run.png) |
| **The exception log.** Ten items, each with an owner and a next step. The two rejected dues rows show both amounts, which explains the North difference. | **The load run.** Row counts per step, from `etl.load_step`. Three rows rejected, nothing lost. |

These are screenshots of the [results page](https://andreakcook.github.io/four-systems-one-answer/results/), generated from a real run on Azure SQL Database. **There is no live database link.** Keeping a database online for visitors would cost money and expose a server, so the page is a static snapshot. Run it yourself with the steps below.

### What the check finds (all planted in the sample data)

| What happened | What the check reports |
| --- | --- |
| A Lakeside family joined Oct 30, after finance posted dues on Oct 29 | Dues, Lakeside: source higher by 120.00 |
| A North dues charge was exported twice with two amounts | Both rows rejected as a conflicting duplicate; Dues, North lower by 80.00 |
| A 1,000.00 gift dated Oct 31 was deposited Nov 2 | Gifts, Annual Campaign: source higher by 1,000.00 |
| A 500.00 check went straight to finance | Gifts, Family Assistance: in the ledger only |
| A 95.00 Downtown swim fee was booked to North | One "coded to the wrong branch" item; the stream total agrees |
| Two registrations name member IDs nobody has | Two "person not in membership" items for the program director |
| A gift row arrived with a blank amount | Rejected with reason `BAD_AMOUNT` |

## The T-SQL

| File | What it shows |
| --- | --- |
| [`sql/01_schemas_and_reference.sql`](sql/01_schemas_and_reference.sql) | Schemas by layer; reference data upserted with `MERGE`; the written-down revenue definitions |
| [`sql/02_staging.sql`](sql/02_staging.sql) | Staging tables: every column text, every row tagged with a batch |
| [`sql/03_core_and_logs.sql`](sql/03_core_and_logs.sql) | Typed core tables with keys, foreign keys and `CHECK` constraints; persisted computed `period_start`; load logs; two `AFTER UPDATE, DELETE` audit triggers |
| [`sql/04_etl_procedures.sql`](sql/04_etl_procedures.sql) | Upsert procedures: `TRY_CONVERT` validation, duplicate detection with `HASHBYTES`, change detection with `EXCEPT`, `UPDLOCK, HOLDLOCK` existence checks, `OUTPUT` counts, `TRY/CATCH` with `XACT_ABORT` and `THROW`; an orchestrator that owns one transaction |
| [`sql/05_reconciliation.sql`](sql/05_reconciliation.sql) | Views, an inline table-valued function, a `FULL OUTER JOIN` comparison, pairing of equal and opposite differences, the exception log |
| [`sql/06_indexes.sql`](sql/06_indexes.sql) | Covering nonclustered indexes led by `period_start`, and a filtered index for open exceptions |
| [`sql/dev/dev_helpers.sql`](sql/dev/dev_helpers.sql) | Sample databases only, never in the normal deploy: a reset (`TRUNCATE` vs `DELETE`) and set-based history generation for the plan comparison |
| [`sql/ops/index_and_stats_health.sql`](sql/ops/index_and_stats_health.sql) | Read-only fragmentation and statistics check |

## Execution plans and indexing

Measured on Azure SQL Database with **504,108 ledger lines**, from the actual plans (`SET STATISTICS XML ON`):

| One month of ledger totals | Plan | Logical reads | Rows read |
| --- | --- | ---: | ---: |
| With the covering index | Index Seek on `IX_ledger_line_period_account` | 11 | 66 |
| Index ignored (forced) | Clustered Index Scan on the whole table | 21,547 | 504,171 |

The index leads with `period_start` (a persisted computed column, so the filter is a plain equality the optimizer can seek on) and includes the amount columns, so there are no key lookups. The reconciliation function filters each side to the month before its full outer join, so every base table is read with a seek. The full write-up, the indexing decisions and the raw `.sqlplan` files are in [docs/execution-plans.md](docs/execution-plans.md). The tests also check the plans: `tests/test_indexes.py` fails if the optimizer stops seeking.

## Design decisions

- **The ledger is the book of record.** Leaders agree the definition first, and it lives in a table (`core.revenue_account`), not in someone's head. See [docs/decisions.md](docs/decisions.md).
- **All four systems land together or not at all.** One transaction around the batch means the reconciliation never sees half a load. A failure is logged outside the transaction, so it survives the rollback.
- **Rules live in the database.** Python only moves rows into staging. Typing, validation, upserts and the reconciliation are stored procedures, so any tool that feeds staging gets the same answer.
- **Bad rows are rejected, not fatal.** A blank amount becomes a logged reason and an exception, not a failed load at 2 a.m.
- **Nothing is deleted because a file was short.** Money leaves core only through a deliberate change, and every change to a dues charge, gift, ledger line or program fee is audited by a trigger.
- **Concurrent loads wait, they do not race.** Azure SQL reads row versions by default, so the existence checks take `UPDLOCK, HOLDLOCK`; a test runs two sessions against the same new key and proves the second one waits and then inserts nothing.

More in [docs/architecture.md](docs/architecture.md) and [docs/decisions.md](docs/decisions.md).

## Try it yourself

You need Python 3.11 or later and either an Azure SQL Database (set up in [docs/azure-setup.md](docs/azure-setup.md); sign-in is Microsoft Entra only, no password) or a local SQL Server 2022 container.

```bash
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env        # then set FSOA_SERVER (Azure) or the container settings
python -m fsoa.deploy       # creates every object; safe to run again
python -m fsoa.load         # loads the four exports and reconciles October 2026
python -m pytest            # 27 tests against the real engine (adds the dev helpers itself)
```

For a local container instead of Azure:

```bash
docker run -d --name fsoa-sql -e ACCEPT_EULA=Y -e MSSQL_SA_PASSWORD="$YOUR_LOCAL_PASSWORD" -p 1433:1433 mcr.microsoft.com/mssql/server:2022-latest
```

Then set `FSOA_AUTH=sql`, `FSOA_SERVER=localhost`, `FSOA_USER=sa`, `FSOA_PASSWORD` and `FSOA_CREATE_DB=yes` in `.env`. The CI workflow does exactly this with a password generated for each run.

Success looks like the load printing three agreed numbers and ten exceptions. To start over on a sample database: `python -m fsoa.deploy --with-dev-helpers`, then `EXEC dev.usp_reset_sample_data;`. The dev helpers are never part of the normal deploy, and the reset refuses to run where they were not deliberately installed. To refresh the evidence: `python scripts/plan_report.py`, `python scripts/export_results.py`, then `./scripts/screenshots.sh`.

## Taking it to production

Sample data modeled on how real membership and finance operations run. A rollout in an organization's own Microsoft environment would add:

- API readers for the membership and donor systems in place of CSV files, on a schedule (Azure Data Factory, a Function, or SQL Agent on SQL Server)
- The organization's own chart of accounts, branches and funds, and the definitions their leaders sign off on
- Sign-in through their Microsoft Entra groups, with read-only access for the people working the exception list
- Alerts when a load fails or the exception list grows, and a resolution workflow on `recon.exception_log`
- A privacy and retention review for member and donor records

## What's in this repo

| Path | What it holds |
| --- | --- |
| `sql/` | Every database object, numbered in deploy order, each script re-runnable |
| `fsoa/` | `db.py` (connection, Entra token or SQL login), `deploy.py`, `sources.py` (the four systems), `load.py` (stage, run, reconcile) |
| `data/sources/` | The five October 2026 exports from four systems |
| `data/seed/` | Riverbend households and members, shared with the other Riverbend demos (phones removed) |
| `scripts/` | Sample-data generator, execution-plan report, results-page export, screenshots |
| `results/` | The static results page and its JSON |
| `docs/` | Architecture, decisions, execution plans and raw `.sqlplan` files, Azure setup |
| `tests/` | Sample-data checks, load, reconciliation, transactions, rollback and two-session locking, indexes and plans |

---

Built by Andrea K. Cook. All rights reserved, see [LICENSE](LICENSE).
