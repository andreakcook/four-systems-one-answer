/* 06  Indexes. Every one answers a query this build actually runs; docs/execution-plans.md shows
   the plans with and without them on 500,000+ ledger lines.

   Clustered keys are the business keys (see 03). The nonclustered indexes below lead with
   period_start because every reconciliation question is "for this month", and INCLUDE the
   columns the totals need so the query never goes back to the base table (covering index). */

-- Ledger totals for one month: seek on period, then account, read amounts from the index.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_ledger_line_period_account' AND object_id = OBJECT_ID('core.ledger_line'))
    CREATE NONCLUSTERED INDEX IX_ledger_line_period_account
        ON core.ledger_line (period_start, account_number)
        INCLUDE (branch_code, fund_code, debit, credit);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_donation_gift_period_fund' AND object_id = OBJECT_ID('core.donation_gift'))
    CREATE NONCLUSTERED INDEX IX_donation_gift_period_fund
        ON core.donation_gift (period_start, fund_code)
        INCLUDE (amount);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_membership_dues_period_branch' AND object_id = OBJECT_ID('core.membership_dues'))
    CREATE NONCLUSTERED INDEX IX_membership_dues_period_branch
        ON core.membership_dues (period_start, branch_code)
        INCLUDE (amount);

-- Also serves the unknown-member check, which reads member_id for the month.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_program_registration_period_branch' AND object_id = OBJECT_ID('core.program_registration'))
    CREATE NONCLUSTERED INDEX IX_program_registration_period_branch
        ON core.program_registration (period_start, branch_code)
        INCLUDE (fee, member_id, registration_id, program_name);

-- Each upsert reads one batch out of staging, which keeps every batch.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_membership_member_batch' AND object_id = OBJECT_ID('stg.membership_member'))
    CREATE NONCLUSTERED INDEX IX_stg_membership_member_batch ON stg.membership_member (load_batch_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_membership_dues_batch' AND object_id = OBJECT_ID('stg.membership_dues'))
    CREATE NONCLUSTERED INDEX IX_stg_membership_dues_batch ON stg.membership_dues (load_batch_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_donation_gift_batch' AND object_id = OBJECT_ID('stg.donation_gift'))
    CREATE NONCLUSTERED INDEX IX_stg_donation_gift_batch ON stg.donation_gift (load_batch_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_ledger_line_batch' AND object_id = OBJECT_ID('stg.ledger_line'))
    CREATE NONCLUSTERED INDEX IX_stg_ledger_line_batch ON stg.ledger_line (load_batch_id);
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_stg_program_registration_batch' AND object_id = OBJECT_ID('stg.program_registration'))
    CREATE NONCLUSTERED INDEX IX_stg_program_registration_batch ON stg.program_registration (load_batch_id);

-- Rejected rows are read per load run by the reconciliation.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_rejected_row_run' AND object_id = OBJECT_ID('etl.rejected_row'))
    CREATE NONCLUSTERED INDEX IX_rejected_row_run ON etl.rejected_row (load_run_id) INCLUDE (source_table, source_key, reason);

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_load_step_run' AND object_id = OBJECT_ID('etl.load_step'))
    CREATE NONCLUSTERED INDEX IX_load_step_run ON etl.load_step (load_run_id) INCLUDE (rows_inserted, rows_updated, rows_rejected);

-- The work list only ever reads unresolved items. A filtered index stays small as items are resolved.
IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = 'IX_exception_log_open' AND object_id = OBJECT_ID('recon.exception_log'))
    CREATE NONCLUSTERED INDEX IX_exception_log_open
        ON recon.exception_log (period_start, recon_run_id)
        INCLUDE (exception_type, stream, segment, record_key, source_amount, ledger_amount, variance)
        WHERE resolved_at IS NULL;
GO
