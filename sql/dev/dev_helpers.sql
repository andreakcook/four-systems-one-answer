/* Sample-data helpers. NOT part of the numbered deploy: `python -m fsoa.deploy` never runs this file.
   It is applied only with `python -m fsoa.deploy --with-dev-helpers`, to a database that holds sample data.
   Running it is the opt-in: it creates the dev procedures and sets the database flag they check.

   dev.usp_reset_sample_data     empties every table so tests start clean. Refuses to run unless the
                                 database carries the sample-data flag this file sets.
   dev.usp_generate_history      set-based history volume for the execution-plan comparison: one
                                 statement, no loops, hundreds of thousands of ledger lines in seconds. */

IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = 'fsoa_sample_data')
    EXEC sys.sp_addextendedproperty @name = N'fsoa_sample_data', @value = N'1';
GO

CREATE OR ALTER PROCEDURE dev.usp_reset_sample_data
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = 'fsoa_sample_data' AND CAST(value AS NVARCHAR(10)) = N'1')
        THROW 50090, 'dev.usp_reset_sample_data only runs on a database flagged as sample data.', 1;

    /* TRUNCATE where nothing references the table: it is logged per page, not per row, and does not
       fire the audit triggers (a reset is not a business change). DELETE where a foreign key points in. */
    BEGIN TRANSACTION;
        TRUNCATE TABLE recon.exception_log;
        DELETE FROM recon.recon_run;
        TRUNCATE TABLE audit.change_log;
        TRUNCATE TABLE etl.rejected_row;
        TRUNCATE TABLE etl.load_step;
        DELETE FROM etl.load_run;
        TRUNCATE TABLE core.program_registration;
        TRUNCATE TABLE core.ledger_line;
        TRUNCATE TABLE core.donation_gift;
        TRUNCATE TABLE core.membership_dues;
        TRUNCATE TABLE core.member;
        TRUNCATE TABLE stg.program_registration;
        TRUNCATE TABLE stg.ledger_line;
        TRUNCATE TABLE stg.donation_gift;
        TRUNCATE TABLE stg.membership_dues;
        TRUNCATE TABLE stg.membership_member;
        DELETE FROM etl.load_batch;
    COMMIT TRANSACTION;
END;
GO

CREATE OR ALTER PROCEDURE dev.usp_generate_history
    @months         INT = 72,      -- six years before the demo month
    @lines_per_month INT = 7000
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF NOT EXISTS (SELECT 1 FROM sys.extended_properties WHERE class = 0 AND name = 'fsoa_sample_data' AND CAST(value AS NVARCHAR(10)) = N'1')
        THROW 50091, 'dev.usp_generate_history only runs on a database flagged as sample data.', 1;
    IF @months NOT BETWEEN 1 AND 120 OR @lines_per_month NOT BETWEEN 1 AND 50000
        THROW 50092, 'dev.usp_generate_history: @months must be 1 to 120 and @lines_per_month 1 to 50,000.', 1;

    IF (SELECT COUNT_BIG(*) FROM core.ledger_line WHERE je_number LIKE 'HIST-%') = CAST(@months AS BIGINT) * @lines_per_month
    BEGIN
        SELECT history_lines = CAST(@months AS BIGINT) * @lines_per_month;  -- already in place
        RETURN;
    END;

    DECLARE @batch INT;
    EXEC etl.usp_create_batch N'dev history volume', @batch OUTPUT;

    IF EXISTS (SELECT 1 FROM core.ledger_line WHERE je_number LIKE 'HIST-%')
        THROW 50093, 'History of a different size is already loaded. Run dev.usp_reset_sample_data first.', 1;

    BEGIN TRANSACTION;
        WITH digits AS (SELECT d FROM (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) AS v (d)),
             numbers AS (SELECT n = a.d + 10 * b.d + 100 * c.d + 1000 * e.d + 10000 * f.d
                         FROM digits a CROSS JOIN digits b CROSS JOIN digits c CROSS JOIN digits e CROSS JOIN digits f),
             months AS (SELECT m = n + 1 FROM numbers WHERE n < @months),
             lines AS (SELECT n FROM numbers WHERE n < @lines_per_month)
        INSERT core.ledger_line (je_number, line_no, posting_date, account_number, account_name, branch_code, fund_code,
                                 memo, debit, credit, last_load_batch_id)
        SELECT CONCAT('HIST-', FORMAT(DATEADD(MONTH, -mo.m, '20261001'), 'yyyyMM'), '-', l.n),
               1,
               DATEADD(DAY, l.n % 28, DATEADD(MONTH, -mo.m, '20261001')),
               acct.account_number,
               acct.account_name,
               CASE WHEN acct.account_number = '4200' THEN NULL ELSE br.branch_code END,
               CASE WHEN acct.account_number = '4200' THEN fd.fund_code END,
               N'History volume for the execution-plan comparison',
               CASE WHEN acct.account_number = '6100' THEN CAST(25 + l.n % 400 AS DECIMAL(12, 2)) ELSE 0 END,
               CASE WHEN acct.account_number = '6100' THEN 0 ELSE CAST(25 + l.n % 400 AS DECIMAL(12, 2)) END,
               @batch
        FROM months AS mo
        CROSS JOIN lines AS l
        CROSS APPLY (SELECT account_number = CHOOSE(l.n % 4 + 1, '4100', '4200', '4300', '6100'),
                            account_name   = CHOOSE(l.n % 4 + 1, N'Membership Dues Revenue', N'Contributions',
                                                    N'Program Fee Revenue', N'Facility Lease')) AS acct
        CROSS APPLY (SELECT branch_code = CHOOSE(l.n % 3 + 1, 'NORTH', 'LAKESIDE', 'DOWNTOWN')) AS br
        CROSS APPLY (SELECT fund_code = CHOOSE(l.n % 5 + 1, 'GEN', 'EVT', 'YTH', 'FAM', 'AQU')) AS fd;
    COMMIT TRANSACTION;

    UPDATE STATISTICS core.ledger_line WITH FULLSCAN;
    SELECT history_lines = COUNT_BIG(*) FROM core.ledger_line WHERE je_number LIKE 'HIST-%';
END;
GO
