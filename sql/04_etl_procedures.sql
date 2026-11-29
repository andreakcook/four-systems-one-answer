/* 04  ETL procedures: staging to core.

   Every upsert procedure follows the same shape:
     1. Type and validate the batch's staged rows into a temp table, with a reject reason per row.
        TRY_CONVERT means a bad value becomes a reason, never a crash.
     2. Mark business keys that arrive twice with different values as CONFLICTING_DUPLICATE
        (both rows rejected: nobody should guess which one is right). Exact repeats keep one row.
     3. Inside a transaction: log rejected rows, UPDATE rows whose values changed, INSERT new keys,
        log the step. UPDLOCK + HOLDLOCK on the existence checks stop two loads from inserting
        the same key at once.
     4. CATCH: roll back only a transaction this procedure started, then THROW so the caller
        sees the original error number, message and line.

   etl.usp_run_batch owns one transaction around all five steps, so the four systems land
   together or not at all, and a failure is still recorded in etl.load_run after the rollback.
   Rows missing from a later export are never deleted: money is not removed because a file was short. */

CREATE OR ALTER PROCEDURE etl.usp_create_batch
    @source_label  NVARCHAR(200),
    @load_batch_id INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    IF NULLIF(LTRIM(RTRIM(@source_label)), N'') IS NULL
        THROW 50000, 'etl.usp_create_batch: @source_label is required.', 1;
    INSERT etl.load_batch (source_label) VALUES (@source_label);
    SET @load_batch_id = CAST(SCOPE_IDENTITY() AS INT);
END;
GO

CREATE OR ALTER PROCEDURE etl.usp_log_step
    @load_batch_id INT, @load_run_id INT, @step_name VARCHAR(60),
    @rows_staged INT, @rows_inserted INT, @rows_updated INT, @rows_rejected INT
AS
BEGIN
    SET NOCOUNT ON;
    INSERT etl.load_step (load_batch_id, load_run_id, step_name, rows_staged, rows_inserted, rows_updated, rows_rejected)
    VALUES (@load_batch_id, @load_run_id, @step_name, @rows_staged, @rows_inserted, @rows_updated, @rows_rejected);
END;
GO

/* ---------------------------------------------------------------- members */
CREATE OR ALTER PROCEDURE etl.usp_upsert_members
    @load_batch_id INT,
    @load_run_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.member_id IS NULL OR v.household_id IS NULL THEN 'MISSING_KEY'
                    WHEN v.first_name IS NULL OR v.last_name IS NULL THEN 'MISSING_NAME'
                    WHEN v.join_date IS NULL THEN 'BAD_DATE'
                    WHEN NOT EXISTS (SELECT 1 FROM core.branch b WHERE b.branch_code = v.home_branch) THEN 'UNKNOWN_BRANCH'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.membership_member AS s
        CROSS APPLY (SELECT stg_row_id   = s.stg_row_id,
                            member_id    = CAST(NULLIF(LTRIM(RTRIM(s.member_id)), N'') AS VARCHAR(20)),
                            household_id = CAST(NULLIF(LTRIM(RTRIM(s.household_id)), N'') AS VARCHAR(20)),
                            first_name   = CAST(NULLIF(LTRIM(RTRIM(s.first_name)), N'') AS NVARCHAR(100)),
                            last_name    = CAST(NULLIF(LTRIM(RTRIM(s.last_name)), N'') AS NVARCHAR(100)),
                            email        = CAST(NULLIF(LOWER(LTRIM(RTRIM(s.email))), N'') AS NVARCHAR(320)),
                            home_branch  = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.home_branch)), N'')) AS VARCHAR(12)),
                            status       = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.status)), N''), N'Unknown') AS VARCHAR(20)),
                            join_date    = TRY_CONVERT(DATE, s.join_date, 23)) AS v
        WHERE s.load_batch_id = @load_batch_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT member_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', household_id, first_name, last_name, email, home_branch, status, join_date)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY member_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.member_id = t.member_id
        WHERE d.distinct_versions > 1;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY member_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (load_batch_id, load_run_id, source_table, source_key, stg_row_id, reason, period_start, raw_row)
        SELECT @load_batch_id, @load_run_id, 'stg.membership_member', t.member_id, t.stg_row_id, t.reject_reason, NULL,
               (SELECT x.* FROM stg.membership_member AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL;
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET household_id = t.household_id, first_name = t.first_name, last_name = t.last_name, email = t.email,
            home_branch = t.home_branch, status = t.status, join_date = t.join_date,
            last_load_batch_id = @load_batch_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.member AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.member_id = c.member_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.household_id, t.first_name, t.last_name, t.email, t.home_branch, t.status, t.join_date
                      EXCEPT
                      SELECT c.household_id, c.first_name, c.last_name, c.email, c.home_branch, c.status, c.join_date);

        INSERT core.member (member_id, household_id, first_name, last_name, email, home_branch, status, join_date, last_load_batch_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.member_id, t.household_id, t.first_name, t.last_name, t.email, t.home_branch, t.status, t.join_date, @load_batch_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.member AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.member_id = t.member_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @load_batch_id, @load_run_id, 'members', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- dues */
CREATE OR ALTER PROCEDURE etl.usp_upsert_dues
    @load_batch_id INT,
    @load_run_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.charge_id IS NULL OR v.household_id IS NULL THEN 'MISSING_KEY'
                    WHEN v.amount IS NULL OR v.amount < 0 THEN 'BAD_AMOUNT'
                    WHEN v.charge_date IS NULL THEN 'BAD_DATE'
                    WHEN NOT EXISTS (SELECT 1 FROM core.branch b WHERE b.branch_code = v.branch_code) THEN 'UNKNOWN_BRANCH'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.membership_dues AS s
        CROSS APPLY (SELECT stg_row_id      = s.stg_row_id,
                            charge_id       = CAST(NULLIF(LTRIM(RTRIM(s.charge_id)), N'') AS VARCHAR(30)),
                            household_id    = CAST(NULLIF(LTRIM(RTRIM(s.household_id)), N'') AS VARCHAR(20)),
                            branch_code     = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.branch)), N'')) AS VARCHAR(12)),
                            membership_type = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.membership_type)), N''), N'Unknown') AS VARCHAR(20)),
                            charge_date     = TRY_CONVERT(DATE, s.charge_date, 23),
                            amount          = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.amount)), N''))) AS v
        WHERE s.load_batch_id = @load_batch_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT charge_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', household_id, branch_code, membership_type, charge_date, amount)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY charge_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.charge_id = t.charge_id
        WHERE d.distinct_versions > 1;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY charge_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (load_batch_id, load_run_id, source_table, source_key, stg_row_id, reason, period_start, raw_row)
        SELECT @load_batch_id, @load_run_id, 'stg.membership_dues', t.charge_id, t.stg_row_id, t.reject_reason,
               DATEFROMPARTS(YEAR(t.charge_date), MONTH(t.charge_date), 1),
               (SELECT x.* FROM stg.membership_dues AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL;
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET household_id = t.household_id, branch_code = t.branch_code, membership_type = t.membership_type,
            charge_date = t.charge_date, amount = t.amount,
            last_load_batch_id = @load_batch_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.membership_dues AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.charge_id = c.charge_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.household_id, t.branch_code, t.membership_type, t.charge_date, t.amount
                      EXCEPT
                      SELECT c.household_id, c.branch_code, c.membership_type, c.charge_date, c.amount);

        INSERT core.membership_dues (charge_id, household_id, branch_code, membership_type, charge_date, amount, last_load_batch_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.charge_id, t.household_id, t.branch_code, t.membership_type, t.charge_date, t.amount, @load_batch_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.membership_dues AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.charge_id = t.charge_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @load_batch_id, @load_run_id, 'dues', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- gifts */
CREATE OR ALTER PROCEDURE etl.usp_upsert_gifts
    @load_batch_id INT,
    @load_run_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.gift_id IS NULL OR v.donor_household_id IS NULL THEN 'MISSING_KEY'
                    WHEN v.amount IS NULL OR v.amount <= 0 THEN 'BAD_AMOUNT'
                    WHEN v.gift_date IS NULL THEN 'BAD_DATE'
                    WHEN NOT EXISTS (SELECT 1 FROM core.fund f WHERE f.fund_code = v.fund_code) THEN 'UNKNOWN_FUND'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.donation_gift AS s
        CROSS APPLY (SELECT stg_row_id         = s.stg_row_id,
                            gift_id            = CAST(NULLIF(LTRIM(RTRIM(s.gift_id)), N'') AS VARCHAR(20)),
                            donor_household_id = CAST(NULLIF(LTRIM(RTRIM(s.donor_household_id)), N'') AS VARCHAR(20)),
                            gift_date          = TRY_CONVERT(DATE, s.gift_date, 23),
                            amount             = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.amount)), N'')),
                            fund_code          = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.fund_code)), N'')) AS VARCHAR(8)),
                            payment_method     = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.payment_method)), N''), N'Unknown') AS VARCHAR(20)),
                            deposit_batch      = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.deposit_batch)), N''), N'Unbatched') AS VARCHAR(30))) AS v
        WHERE s.load_batch_id = @load_batch_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT gift_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', donor_household_id, gift_date, amount, fund_code, payment_method, deposit_batch)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY gift_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.gift_id = t.gift_id
        WHERE d.distinct_versions > 1;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY gift_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (load_batch_id, load_run_id, source_table, source_key, stg_row_id, reason, period_start, raw_row)
        SELECT @load_batch_id, @load_run_id, 'stg.donation_gift', t.gift_id, t.stg_row_id, t.reject_reason,
               DATEFROMPARTS(YEAR(t.gift_date), MONTH(t.gift_date), 1),
               (SELECT x.* FROM stg.donation_gift AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL;
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET donor_household_id = t.donor_household_id, gift_date = t.gift_date, amount = t.amount, fund_code = t.fund_code,
            payment_method = t.payment_method, deposit_batch = t.deposit_batch,
            last_load_batch_id = @load_batch_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.donation_gift AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.gift_id = c.gift_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.donor_household_id, t.gift_date, t.amount, t.fund_code, t.payment_method, t.deposit_batch
                      EXCEPT
                      SELECT c.donor_household_id, c.gift_date, c.amount, c.fund_code, c.payment_method, c.deposit_batch);

        INSERT core.donation_gift (gift_id, donor_household_id, gift_date, amount, fund_code, payment_method, deposit_batch, last_load_batch_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.gift_id, t.donor_household_id, t.gift_date, t.amount, t.fund_code, t.payment_method, t.deposit_batch, @load_batch_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.donation_gift AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.gift_id = t.gift_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @load_batch_id, @load_run_id, 'gifts', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- ledger */
CREATE OR ALTER PROCEDURE etl.usp_upsert_ledger
    @load_batch_id INT,
    @load_run_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.stg_row_id, v.je_number, v.line_no, v.posting_date, v.account_number, v.account_name,
               v.branch_code, v.fund_code, v.memo,
               debit  = ISNULL(v.debit, 0),
               credit = ISNULL(v.credit, 0),
               reject_reason = CAST(CASE
                    WHEN v.je_number IS NULL OR v.line_no IS NULL THEN 'MISSING_KEY'
                    WHEN v.posting_date IS NULL THEN 'BAD_DATE'
                    WHEN v.account_number IS NULL THEN 'MISSING_ACCOUNT'
                    WHEN v.debit_text IS NOT NULL AND v.debit IS NULL THEN 'BAD_AMOUNT'
                    WHEN v.credit_text IS NOT NULL AND v.credit IS NULL THEN 'BAD_AMOUNT'
                    WHEN ISNULL(v.debit, 0) < 0 OR ISNULL(v.credit, 0) < 0 THEN 'BAD_AMOUNT'
                    WHEN ISNULL(v.debit, 0) <> 0 AND ISNULL(v.credit, 0) <> 0 THEN 'BAD_AMOUNT'
                    WHEN v.branch_code IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.branch b WHERE b.branch_code = v.branch_code) THEN 'UNKNOWN_BRANCH'
                    WHEN v.fund_code IS NOT NULL AND NOT EXISTS (SELECT 1 FROM core.fund f WHERE f.fund_code = v.fund_code) THEN 'UNKNOWN_FUND'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.ledger_line AS s
        CROSS APPLY (SELECT debit_text = NULLIF(LTRIM(RTRIM(s.debit)), N''),
                            credit_text = NULLIF(LTRIM(RTRIM(s.credit)), N'')) AS raw
        CROSS APPLY (SELECT stg_row_id     = s.stg_row_id,
                            je_number      = CAST(NULLIF(LTRIM(RTRIM(s.je_number)), N'') AS VARCHAR(20)),
                            line_no        = TRY_CONVERT(SMALLINT, s.line_no),
                            posting_date   = TRY_CONVERT(DATE, s.posting_date, 23),
                            account_number = CAST(NULLIF(LTRIM(RTRIM(s.account_number)), N'') AS VARCHAR(10)),
                            account_name   = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.account_name)), N''), N'(unnamed)') AS NVARCHAR(100)),
                            branch_code    = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.branch_class)), N'')) AS VARCHAR(12)),
                            fund_code      = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.fund_code)), N'')) AS VARCHAR(8)),
                            memo           = CAST(NULLIF(LTRIM(RTRIM(s.memo)), N'') AS NVARCHAR(200)),
                            debit_text     = raw.debit_text,
                            credit_text    = raw.credit_text,
                            debit          = TRY_CONVERT(DECIMAL(12, 2), raw.debit_text),
                            credit         = TRY_CONVERT(DECIMAL(12, 2), raw.credit_text)) AS v
        WHERE s.load_batch_id = @load_batch_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT je_number, line_no,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', posting_date, account_number, account_name, branch_code, fund_code, memo, debit, credit)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY je_number, line_no)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.je_number = t.je_number AND d.line_no = t.line_no
        WHERE d.distinct_versions > 1;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY je_number, line_no ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (load_batch_id, load_run_id, source_table, source_key, stg_row_id, reason, period_start, raw_row)
        SELECT @load_batch_id, @load_run_id, 'stg.ledger_line', CONCAT(t.je_number, '/', t.line_no), t.stg_row_id, t.reject_reason,
               DATEFROMPARTS(YEAR(t.posting_date), MONTH(t.posting_date), 1),
               (SELECT x.* FROM stg.ledger_line AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL;
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET posting_date = t.posting_date, account_number = t.account_number, account_name = t.account_name,
            branch_code = t.branch_code, fund_code = t.fund_code, memo = t.memo, debit = t.debit, credit = t.credit,
            last_load_batch_id = @load_batch_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.ledger_line AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.je_number = c.je_number AND t.line_no = c.line_no AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.posting_date, t.account_number, t.account_name, t.branch_code, t.fund_code, t.memo, t.debit, t.credit
                      EXCEPT
                      SELECT c.posting_date, c.account_number, c.account_name, c.branch_code, c.fund_code, c.memo, c.debit, c.credit);

        INSERT core.ledger_line (je_number, line_no, posting_date, account_number, account_name, branch_code, fund_code, memo, debit, credit, last_load_batch_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.je_number, t.line_no, t.posting_date, t.account_number, t.account_name, t.branch_code, t.fund_code, t.memo, t.debit, t.credit, @load_batch_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.ledger_line AS c WITH (UPDLOCK, HOLDLOCK)
                          WHERE c.je_number = t.je_number AND c.line_no = t.line_no);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @load_batch_id, @load_run_id, 'ledger', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- program registrations */
CREATE OR ALTER PROCEDURE etl.usp_upsert_registrations
    @load_batch_id INT,
    @load_run_id   INT = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    DECLARE @own_tran BIT = CASE WHEN @@TRANCOUNT = 0 THEN 1 ELSE 0 END;
    DECLARE @staged INT, @inserted INT, @updated INT, @rejected INT;
    DECLARE @changes TABLE (action NVARCHAR(10) NOT NULL);

    BEGIN TRY
        SELECT v.*,
               reject_reason = CAST(CASE
                    WHEN v.registration_id IS NULL OR v.member_id IS NULL THEN 'MISSING_KEY'
                    WHEN v.fee IS NULL OR v.fee < 0 THEN 'BAD_AMOUNT'
                    WHEN v.start_date IS NULL THEN 'BAD_DATE'
                    WHEN v.sessions_scheduled IS NULL OR v.sessions_attended IS NULL
                         OR v.sessions_attended > v.sessions_scheduled THEN 'BAD_ATTENDANCE'
                    WHEN NOT EXISTS (SELECT 1 FROM core.branch b WHERE b.branch_code = v.branch_code) THEN 'UNKNOWN_BRANCH'
               END AS VARCHAR(40))
        INTO #typed
        FROM stg.program_registration AS s
        CROSS APPLY (SELECT stg_row_id         = s.stg_row_id,
                            registration_id    = CAST(NULLIF(LTRIM(RTRIM(s.registration_id)), N'') AS VARCHAR(20)),
                            member_id          = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.member_id)), N'')) AS VARCHAR(20)),
                            program_code       = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.program_code)), N''), N'UNKNOWN') AS VARCHAR(12)),
                            program_name       = CAST(ISNULL(NULLIF(LTRIM(RTRIM(s.program_name)), N''), N'(unnamed)') AS NVARCHAR(100)),
                            branch_code        = CAST(UPPER(NULLIF(LTRIM(RTRIM(s.branch)), N'')) AS VARCHAR(12)),
                            start_date         = TRY_CONVERT(DATE, s.start_date, 23),
                            fee                = TRY_CONVERT(DECIMAL(12, 2), NULLIF(LTRIM(RTRIM(s.fee)), N'')),
                            sessions_scheduled = TRY_CONVERT(TINYINT, s.sessions_scheduled),
                            sessions_attended  = TRY_CONVERT(TINYINT, s.sessions_attended)) AS v
        WHERE s.load_batch_id = @load_batch_id;
        SET @staged = @@ROWCOUNT;

        WITH versions AS (
            SELECT registration_id,
                   distinct_versions = COUNT(DISTINCT HASHBYTES('SHA2_256', CONCAT_WS(N'|', member_id, program_code, program_name, branch_code, start_date, fee, sessions_scheduled, sessions_attended)))
            FROM #typed WHERE reject_reason IS NULL GROUP BY registration_id)
        UPDATE t SET reject_reason = 'CONFLICTING_DUPLICATE'
        FROM #typed AS t JOIN versions AS d ON d.registration_id = t.registration_id
        WHERE d.distinct_versions > 1;

        WITH ranked AS (SELECT reject_reason, rn = ROW_NUMBER() OVER (PARTITION BY registration_id ORDER BY stg_row_id)
                        FROM #typed WHERE reject_reason IS NULL)
        UPDATE ranked SET reject_reason = 'EXACT_DUPLICATE' WHERE rn > 1;

        IF @own_tran = 1 BEGIN TRANSACTION;

        INSERT etl.rejected_row (load_batch_id, load_run_id, source_table, source_key, stg_row_id, reason, period_start, raw_row)
        SELECT @load_batch_id, @load_run_id, 'stg.program_registration', t.registration_id, t.stg_row_id, t.reject_reason,
               DATEFROMPARTS(YEAR(t.start_date), MONTH(t.start_date), 1),
               (SELECT x.* FROM stg.program_registration AS x WHERE x.stg_row_id = t.stg_row_id FOR JSON PATH, WITHOUT_ARRAY_WRAPPER, INCLUDE_NULL_VALUES)
        FROM #typed AS t WHERE t.reject_reason IS NOT NULL;
        SET @rejected = @@ROWCOUNT;

        UPDATE c
        SET member_id = t.member_id, program_code = t.program_code, program_name = t.program_name, branch_code = t.branch_code,
            start_date = t.start_date, fee = t.fee, sessions_scheduled = t.sessions_scheduled, sessions_attended = t.sessions_attended,
            last_load_batch_id = @load_batch_id, updated_at = SYSUTCDATETIME()
        OUTPUT N'UPDATE' INTO @changes (action)
        FROM core.program_registration AS c WITH (UPDLOCK, HOLDLOCK)
        JOIN #typed AS t ON t.registration_id = c.registration_id AND t.reject_reason IS NULL
        WHERE EXISTS (SELECT t.member_id, t.program_code, t.program_name, t.branch_code, t.start_date, t.fee, t.sessions_scheduled, t.sessions_attended
                      EXCEPT
                      SELECT c.member_id, c.program_code, c.program_name, c.branch_code, c.start_date, c.fee, c.sessions_scheduled, c.sessions_attended);

        INSERT core.program_registration (registration_id, member_id, program_code, program_name, branch_code, start_date, fee,
                                          sessions_scheduled, sessions_attended, last_load_batch_id)
        OUTPUT N'INSERT' INTO @changes (action)
        SELECT t.registration_id, t.member_id, t.program_code, t.program_name, t.branch_code, t.start_date, t.fee,
               t.sessions_scheduled, t.sessions_attended, @load_batch_id
        FROM #typed AS t
        WHERE t.reject_reason IS NULL
          AND NOT EXISTS (SELECT 1 FROM core.program_registration AS c WITH (UPDLOCK, HOLDLOCK) WHERE c.registration_id = t.registration_id);

        SELECT @inserted = COUNT(CASE WHEN action = N'INSERT' THEN 1 END),
               @updated  = COUNT(CASE WHEN action = N'UPDATE' THEN 1 END)
        FROM @changes;
        EXEC etl.usp_log_step @load_batch_id, @load_run_id, 'registrations', @staged, @inserted, @updated, @rejected;

        IF @own_tran = 1 COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @own_tran = 1 AND @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;
GO

/* ---------------------------------------------------------------- orchestrator */
CREATE OR ALTER PROCEDURE etl.usp_run_batch
    @load_batch_id INT,
    @load_run_id   INT = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @@TRANCOUNT > 0
        THROW 50001, 'etl.usp_run_batch owns its transaction. Call it outside an open transaction.', 1;
    IF NOT EXISTS (SELECT 1 FROM etl.load_batch WHERE load_batch_id = @load_batch_id)
        THROW 50002, 'etl.usp_run_batch: that load batch does not exist.', 1;

    -- Written outside the transaction so the record survives a rollback.
    INSERT etl.load_run (load_batch_id, status) VALUES (@load_batch_id, 'RUNNING');
    SET @load_run_id = CAST(SCOPE_IDENTITY() AS INT);

    BEGIN TRY
        BEGIN TRANSACTION;
            EXEC etl.usp_upsert_members       @load_batch_id, @load_run_id;  -- the order does not matter: no step reads another step's rows
            EXEC etl.usp_upsert_dues          @load_batch_id, @load_run_id;
            EXEC etl.usp_upsert_gifts         @load_batch_id, @load_run_id;
            EXEC etl.usp_upsert_ledger        @load_batch_id, @load_run_id;
            EXEC etl.usp_upsert_registrations @load_batch_id, @load_run_id;
        COMMIT TRANSACTION;

        UPDATE r
        SET status = 'SUCCEEDED', finished_at = SYSUTCDATETIME(),
            rows_inserted = s.inserted, rows_updated = s.updated, rows_rejected = s.rejected
        FROM etl.load_run AS r
        CROSS APPLY (SELECT inserted = SUM(rows_inserted), updated = SUM(rows_updated), rejected = SUM(rows_rejected)
                     FROM etl.load_step WHERE load_run_id = @load_run_id) AS s
        WHERE r.load_run_id = @load_run_id;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        UPDATE etl.load_run
        SET status = 'FAILED', finished_at = SYSUTCDATETIME(),
            error_number = ERROR_NUMBER(), error_procedure = ERROR_PROCEDURE(),
            error_line = ERROR_LINE(), error_message = ERROR_MESSAGE()
        WHERE load_run_id = @load_run_id;
        THROW;
    END CATCH;
END;
GO
