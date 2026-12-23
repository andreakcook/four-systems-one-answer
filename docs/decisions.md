# Decisions

Each entry: what was decided, why, and what it cost.

## 1. The ledger is the book of record

**Decision.** For each revenue stream, the agreed number is the general ledger total. Operating systems bridge to it.
**Why.** Leaders, auditors and the board already read the ledger. Picking it as the anchor turns "which number is right?" into "why is this system different?", which has an owner.
**Trade-off.** A stream where the operating system is more current (a family that joined yesterday) shows as a difference until finance posts. That is the point: the exception says so, with a next step. The definition sits in `core.revenue_account`; a different organization can choose differently and change one table.

## 2. One transaction around the whole batch

**Decision.** `etl.usp_run_batch` wraps all five upserts in one transaction. Each upsert only commits when it opened the transaction itself.
**Why.** A reconciliation over three loaded systems and one stale one produces false exceptions. All or nothing keeps the comparison honest.
**Trade-off.** A large batch holds locks for longer. At this size it is milliseconds. At client volume, the fallback is a per-system transaction plus a "batch complete" flag the reconciliation waits for.

## 3. Failures are logged outside the transaction

**Decision.** The `RUNNING` row is inserted before `BEGIN TRANSACTION`; the `CATCH` block rolls back first, then records the error, then rethrows.
**Why.** If the log were written inside the transaction, the rollback would erase the evidence of the failure.
**Trade-off.** A run row can exist with no steps. That is correct: it records that the run started and why it stopped.

## 4. UPDATE then INSERT, not MERGE

**Decision.** Upserts use an `UPDATE` of changed rows followed by an `INSERT` of new keys, with `UPDLOCK, HOLDLOCK` on both existence checks.
**Why.** `MERGE` needs extra care under concurrency and alongside triggers, and its single statement makes the row counts harder to read. Two plain statements are easier to review and to test. `MERGE` is still used for small reference tables, where those issues do not apply.
**Trade-off.** Two statements instead of one, and the locking hints have to be remembered. They are, in every procedure, and a test checks that re-loading the same files changes nothing.

## 5. Validate in T-SQL, reject with a reason

**Decision.** Staging is all text. Procedures use `TRY_CONVERT` and write a reject reason instead of failing.
**Why.** One blank amount should not stop a month-end load. The reject goes to `etl.rejected_row` with the raw record and shows up on the exception list for the system owner.
**Trade-off.** Staging tables are wide and untyped. They are a landing zone, never queried by reports.

## 6. Conflicting duplicates are rejected, both rows

**Decision.** When the same key arrives twice with different values, both rows are rejected.
**Why.** Picking "the last one" is a guess, and guesses with money end up in the board packet. The exception shows both amounts so the owner can decide.
**Trade-off.** That record's money is missing from the source total until fixed, which is what makes the North dues difference visible.

## 7. No foreign key from registrations to members

**Decision.** `core.program_registration.member_id` is not a foreign key.
**Why.** The fee is real money even when the member ID is wrong. A foreign key would reject the row and understate program revenue. The reconciliation lists it as `UNKNOWN_MEMBER` for the program director instead.
**Trade-off.** Referential integrity for that one column is checked by the reconciliation, not the engine. It is documented here and tested.

## 8. Nothing is deleted because a file was short

**Decision.** Upserts never delete core rows that are missing from a later export.
**Why.** A truncated export would otherwise erase revenue silently. Removing money should be a deliberate act with an audit trail.
**Trade-off.** A record genuinely voided at the source needs an explicit void (a status or a negative adjustment) in a client rollout.

## 9. Indexes lead with the month

**Decision.** Every source table and the ledger have a nonclustered index on `(period_start, ...)` that includes the amount columns. `period_start` is a persisted computed column.
**Why.** Every question is "for this month". A deterministic computed column lets the filter be a plain equality the optimizer can seek on. Measured: 11 logical reads instead of 21,547 on 504,000 ledger lines ([execution-plans.md](execution-plans.md)).
**Trade-off.** Extra storage and slightly slower writes. On month-end batch loads that is the right side of the trade.

## 10. Azure SQL free offer, Entra sign-in only

**Decision.** The demo database runs on Azure SQL Database serverless with the free offer, set to pause when the monthly free allowance runs out (so it can never bill), and the server allows Microsoft Entra sign-in only.
**Why.** No password exists to leak, and no cost can build up. The server firewall allows one IP address at a time.
**Trade-off.** The first query after an idle hour waits up to a minute while the database resumes; the connection code retries. There is no public live link, on purpose.

## 11. Sample-data helpers stay out of the deploy

**Decision.** The reset and history procedures live in `sql/dev/dev_helpers.sql`, which the normal deploy never runs. `--with-dev-helpers` installs them and sets the database flag they check.
**Why.** A reset that empties every table, `TRUNCATE` included, must never be one typo away in a client database. Installing it is a deliberate act on a sample database.
**Trade-off.** The tests and the plan report install the helpers themselves, so the test database is always a sample database. The reset does not write audit rows: emptying sample data is not a business change.
