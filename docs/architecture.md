# Architecture

One Azure SQL database with five schemas, one per job. Data moves left to right; nothing moves back.

```
 Membership system ─┐
 Donor database ────┤   loader        etl procedures          recon procedure
 Finance system ────┼──► stg.* ─────► core.* ───────────────► recon.exception_log
 Program system ────┘   (text,        (typed, keyed,           recon.v_agreed_numbers
                         per batch)    constraints, audited)    recon.v_open_exceptions
                              │              │
                              └── etl.load_run, etl.load_step, etl.rejected_row, audit.change_log
```

## Layers

| Schema | Holds | Written by |
| --- | --- | --- |
| `stg` | Raw rows from each export, every column `NVARCHAR`, tagged with `load_batch_id`. Every batch is kept. | `fsoa/load.py` (parameterized multi-row inserts) |
| `core` | One typed row per business key: members, dues charges, gifts, ledger lines, program registrations; plus branches, funds and the revenue-account definitions. | `etl.usp_upsert_*` |
| `etl` | Batches, runs, steps, rejected rows (with the raw record as JSON), and the procedures. | `etl.usp_run_batch` and the upserts |
| `recon` | Exception types (owner, next step), reconciliation runs, the exception log, and the views leaders read. | `recon.usp_run_reconciliation` |
| `audit` | Old and new values whenever an amount-carrying row (dues, gift, ledger line, program fee) changes after it first lands. | Triggers on `core.membership_dues`, `core.donation_gift`, `core.ledger_line`, `core.program_registration` |
| `dev` | Reset and history-volume helpers for sample data only. Deployed only with `--with-dev-helpers`, which also sets the flag they check. | Tests and `scripts/plan_report.py` |

## One load, step by step

1. `etl.usp_create_batch` returns a batch number.
2. The loader inserts each export into its staging table under that batch.
3. `etl.usp_run_batch @load_batch_id`:
   - writes a `RUNNING` row to `etl.load_run` **outside** the transaction;
   - `BEGIN TRANSACTION`, then members, dues, gifts, ledger, registrations (no step reads another's rows; the member check happens in the reconciliation);
   - `COMMIT`, then marks the run `SUCCEEDED` with totals from `etl.load_step`;
   - on any error: `ROLLBACK`, record the error number, procedure, line and message on the run, then `THROW` so the caller sees the original error.
4. Each upsert procedure, inside that transaction:
   - types and validates staged rows into a temp table with `TRY_CONVERT`, assigning a reject reason where needed;
   - marks keys that arrive more than once with different values as `CONFLICTING_DUPLICATE`, and exact repeats as `EXACT_DUPLICATE`;
   - logs rejected rows with the raw record;
   - `UPDATE`s rows whose values changed (compared with `EXCEPT`, which treats NULLs as equal), then `INSERT`s new keys, both under `UPDLOCK, HOLDLOCK`;
   - counts inserts and updates with `OUTPUT ... INTO` and logs the step.

   Called on its own, an upsert opens and commits its own transaction; called by the orchestrator, it joins the open one and leaves the commit to it.

## One reconciliation

`recon.usp_run_reconciliation @period_start`:

1. `recon.tvf_reconciliation(@period_start)` totals each stream from its source table and from the ledger, each side filtered to the month, then `FULL OUTER JOIN`s them by stream and segment. Status is `MATCHED`, `VARIANCE`, `SOURCE_ONLY` or `LEDGER_ONLY`.
2. Equal and opposite differences inside one stream become a single `MISCODED_SEGMENT` item, when the pairing is unambiguous.
3. Other differences become `AMOUNT_VARIANCE`, `SOURCE_ONLY` or `LEDGER_ONLY` items.
4. Registrations for member IDs not in `core.member` become `UNKNOWN_MEMBER` items.
5. Rows rejected by the latest successful load, dated in that month (or with no readable date), become `REJECTED_ROW` items.
6. Everything is written under one `recon_run_id` in one transaction. `recon.v_open_exceptions` shows the latest run per month; earlier runs stay for history.

## Where the API fits

The brief this solution answers starts with a cloud API. Here the four systems are CSV exports so anyone can run the demo. `fsoa/sources.py` keeps the reader separate from everything else: swapping `read_rows` for an API client (paging, OAuth 2.0 client credentials, retry on 429) changes nothing downstream, because staging accepts text and the procedures do the judging.
