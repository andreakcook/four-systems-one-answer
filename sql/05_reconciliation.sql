/* 05  Reconciliation: one agreed number per stream, and a list of exactly where the systems disagree.

   The definition leaders agree to (core.revenue_account): the ledger is the book of record,
   and each operating system must bridge to it, stream by stream, branch or fund by branch or fund.

   recon.tvf_reconciliation(@period_start)   inline function: both sides filtered to one month, then joined
   recon.v_reconciliation                     the same comparison across every month, for browsing
   recon.usp_run_reconciliation               writes one run and its exceptions, each with an owner and next step
   recon.v_open_exceptions                    the work list: latest run per month, unresolved items only
   recon.v_agreed_numbers                     the one number per stream, with how far each system is from it */

IF OBJECT_ID('recon.exception_type') IS NULL
CREATE TABLE recon.exception_type (
    exception_type  VARCHAR(30)   NOT NULL CONSTRAINT PK_exception_type PRIMARY KEY,
    owner_role      NVARCHAR(60)  NOT NULL,
    next_step       NVARCHAR(300) NOT NULL,
    sort_order      TINYINT       NOT NULL
);
GO
MERGE recon.exception_type AS t
USING (VALUES
    ('MISCODED_SEGMENT', N'Finance',                 N'Move the ledger entry to the branch or fund the source system shows. The totals already agree.', 1),
    ('AMOUNT_VARIANCE',  N'Finance and system owner', N'Find the records behind the difference and correct the system that is wrong. Do not adjust the report.', 2),
    ('SOURCE_ONLY',      N'Finance',                 N'Book the revenue the source system shows, or confirm it belongs to another month.', 3),
    ('LEDGER_ONLY',      N'System owner',            N'Enter the record the ledger shows in the source system, or confirm the posting with finance.', 4),
    ('UNKNOWN_MEMBER',   N'Program director',        N'Match the registration to an existing member, or add the person to the membership system.', 5),
    ('REJECTED_ROW',     N'System owner',            N'Fix the record in the source system. It loads on the next run.', 6))
    AS s (exception_type, owner_role, next_step, sort_order)
ON t.exception_type = s.exception_type
WHEN MATCHED THEN UPDATE SET owner_role = s.owner_role, next_step = s.next_step, sort_order = s.sort_order
WHEN NOT MATCHED THEN INSERT (exception_type, owner_role, next_step, sort_order)
                      VALUES (s.exception_type, s.owner_role, s.next_step, s.sort_order);
GO

IF OBJECT_ID('recon.recon_run') IS NULL
CREATE TABLE recon.recon_run (
    recon_run_id  INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_recon_run PRIMARY KEY,
    period_start  DATE         NOT NULL,
    load_run_id   INT          NULL CONSTRAINT FK_recon_run_load_run REFERENCES etl.load_run (load_run_id),
    run_at        DATETIME2(3) NOT NULL CONSTRAINT DF_recon_run_at DEFAULT SYSUTCDATETIME(),
    run_by        NVARCHAR(128) NOT NULL CONSTRAINT DF_recon_run_by DEFAULT SUSER_SNAME(),
    segments      INT          NULL,
    segments_matched INT       NULL,
    exceptions    INT          NULL
);
GO
IF OBJECT_ID('recon.exception_log') IS NULL
CREATE TABLE recon.exception_log (
    exception_id     BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_exception_log PRIMARY KEY,
    recon_run_id     INT            NOT NULL CONSTRAINT FK_exception_log_run REFERENCES recon.recon_run (recon_run_id),
    period_start     DATE           NOT NULL,
    exception_type   VARCHAR(30)    NOT NULL CONSTRAINT FK_exception_log_type REFERENCES recon.exception_type (exception_type),
    stream           VARCHAR(10)    NULL,
    segment          VARCHAR(12)    NULL,
    record_key       NVARCHAR(100)  NULL,
    source_amount    DECIMAL(14, 2) NULL,
    ledger_amount    DECIMAL(14, 2) NULL,
    variance         DECIMAL(14, 2) NULL,
    detail           NVARCHAR(400)  NOT NULL,
    resolved_at      DATETIME2(0)   NULL,
    resolved_by      NVARCHAR(128)  NULL,
    resolution_note  NVARCHAR(400)  NULL
);
GO

CREATE OR ALTER VIEW recon.v_source_totals
AS
SELECT d.period_start, stream = CAST('DUES' AS VARCHAR(10)), segment = d.branch_code,
       amount = SUM(d.amount), record_count = COUNT_BIG(*)
FROM core.membership_dues AS d
GROUP BY d.period_start, d.branch_code
UNION ALL
SELECT g.period_start, 'GIFTS', g.fund_code, SUM(g.amount), COUNT_BIG(*)
FROM core.donation_gift AS g
GROUP BY g.period_start, g.fund_code
UNION ALL
SELECT r.period_start, 'PROGRAMS', r.branch_code, SUM(r.fee), COUNT_BIG(*)
FROM core.program_registration AS r
GROUP BY r.period_start, r.branch_code;
GO

CREATE OR ALTER VIEW recon.v_ledger_totals
AS
SELECT l.period_start,
       ra.stream,
       segment = CAST(ISNULL(CASE ra.segment_basis WHEN 'BRANCH' THEN l.branch_code ELSE l.fund_code END, '(UNCODED)') AS VARCHAR(12)),
       amount = SUM(l.credit - l.debit),
       line_count = COUNT_BIG(*)
FROM core.ledger_line AS l
JOIN core.revenue_account AS ra ON ra.account_number = l.account_number
GROUP BY l.period_start, ra.stream,
         CAST(ISNULL(CASE ra.segment_basis WHEN 'BRANCH' THEN l.branch_code ELSE l.fund_code END, '(UNCODED)') AS VARCHAR(12));
GO

/* Filtering each side before the join lets the optimizer seek on period_start in every base table.
   A FULL OUTER JOIN over the unfiltered views cannot push a COALESCE(...) = @period predicate down. */
CREATE OR ALTER FUNCTION recon.tvf_reconciliation (@period_start DATE)
RETURNS TABLE
AS
RETURN
WITH s AS (SELECT stream, segment, amount, record_count FROM recon.v_source_totals WHERE period_start = @period_start),
     l AS (SELECT stream, segment, amount, line_count   FROM recon.v_ledger_totals WHERE period_start = @period_start)
SELECT period_start   = @period_start,
       stream         = COALESCE(s.stream, l.stream),
       segment        = COALESCE(s.segment, l.segment),
       source_amount  = CAST(ISNULL(s.amount, 0) AS DECIMAL(14, 2)),
       ledger_amount  = CAST(ISNULL(l.amount, 0) AS DECIMAL(14, 2)),
       variance       = CAST(ISNULL(s.amount, 0) - ISNULL(l.amount, 0) AS DECIMAL(14, 2)),
       source_records = ISNULL(s.record_count, 0),
       ledger_lines   = ISNULL(l.line_count, 0),
       status         = CAST(CASE WHEN s.stream IS NULL THEN 'LEDGER_ONLY'
                                  WHEN l.stream IS NULL THEN 'SOURCE_ONLY'
                                  WHEN s.amount = l.amount THEN 'MATCHED'
                                  ELSE 'VARIANCE' END AS VARCHAR(12))
FROM s
FULL OUTER JOIN l ON l.stream = s.stream AND l.segment = s.segment;
GO

CREATE OR ALTER VIEW recon.v_reconciliation
AS
SELECT r.*
FROM (SELECT period_start FROM recon.v_source_totals
      UNION
      SELECT period_start FROM recon.v_ledger_totals) AS p
CROSS APPLY recon.tvf_reconciliation(p.period_start) AS r;
GO

CREATE OR ALTER PROCEDURE recon.usp_run_reconciliation
    @period_start DATE,
    @recon_run_id INT = NULL OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    IF @period_start IS NULL OR DAY(@period_start) <> 1
        THROW 50010, 'recon.usp_run_reconciliation: pass the first day of the month to reconcile.', 1;

    DECLARE @load_run_id INT = (SELECT TOP (1) load_run_id FROM etl.load_run
                                WHERE status = 'SUCCEEDED' ORDER BY load_run_id DESC);
    IF @load_run_id IS NULL
        THROW 50011, 'recon.usp_run_reconciliation: no successful load to reconcile yet.', 1;

    BEGIN TRY
        SELECT * INTO #r FROM recon.tvf_reconciliation(@period_start);

        /* Equal and opposite differences inside one stream are almost always one entry coded to the
           wrong branch or fund. Pair them only when the match is unambiguous. */
        SELECT a.stream, source_segment = a.segment, ledger_segment = b.segment, amount = a.variance
        INTO #pairs
        FROM #r AS a
        JOIN #r AS b ON b.stream = a.stream AND b.variance = -a.variance AND b.segment <> a.segment
        WHERE a.variance > 0 AND a.status <> 'MATCHED' AND b.status <> 'MATCHED'
          AND (SELECT COUNT(*) FROM #r AS x WHERE x.stream = a.stream AND x.variance = a.variance) = 1
          AND (SELECT COUNT(*) FROM #r AS y WHERE y.stream = a.stream AND y.variance = -a.variance) = 1;

        BEGIN TRANSACTION;

        INSERT recon.recon_run (period_start, load_run_id) VALUES (@period_start, @load_run_id);
        SET @recon_run_id = CAST(SCOPE_IDENTITY() AS INT);

        INSERT recon.exception_log (recon_run_id, period_start, exception_type, stream, segment, source_amount, ledger_amount, variance, detail)
        SELECT @recon_run_id, @period_start, 'MISCODED_SEGMENT', p.stream, p.source_segment, s.source_amount, s.ledger_amount, p.amount,
               CONCAT(p.stream, N': ', FORMAT(p.amount, 'N2', 'en-US'), N' the source system records under ', p.source_segment,
                      N' is booked to ', p.ledger_segment, N' in the ledger. Stream total agrees.')
        FROM #pairs AS p
        JOIN #r AS s ON s.stream = p.stream AND s.segment = p.source_segment;

        INSERT recon.exception_log (recon_run_id, period_start, exception_type, stream, segment, source_amount, ledger_amount, variance, detail)
        SELECT @recon_run_id, @period_start,
               CASE r.status WHEN 'VARIANCE' THEN 'AMOUNT_VARIANCE' ELSE r.status END,
               r.stream, r.segment, r.source_amount, r.ledger_amount, r.variance,
               CASE r.status
                   WHEN 'SOURCE_ONLY' THEN CONCAT(r.stream, N' ', r.segment, N': ', FORMAT(r.source_amount, 'N2', 'en-US'),
                                                  N' in the source system, nothing in the ledger.')
                   WHEN 'LEDGER_ONLY' THEN CONCAT(r.stream, N' ', r.segment, N': ', FORMAT(r.ledger_amount, 'N2', 'en-US'),
                                                  N' in the ledger, nothing in the source system.')
                   ELSE CONCAT(r.stream, N' ', r.segment, N': source ', FORMAT(r.source_amount, 'N2', 'en-US'),
                               N', ledger ', FORMAT(r.ledger_amount, 'N2', 'en-US'),
                               N', source is ', CASE WHEN r.variance > 0 THEN N'higher' ELSE N'lower' END,
                               N' by ', FORMAT(ABS(r.variance), 'N2', 'en-US'), N'.')
               END
        FROM #r AS r
        WHERE r.status <> 'MATCHED'
          AND NOT EXISTS (SELECT 1 FROM #pairs AS p
                          WHERE p.stream = r.stream AND r.segment IN (p.source_segment, p.ledger_segment));

        INSERT recon.exception_log (recon_run_id, period_start, exception_type, stream, segment, record_key, source_amount, detail)
        SELECT @recon_run_id, @period_start, 'UNKNOWN_MEMBER', 'PROGRAMS', g.branch_code, g.registration_id, g.fee,
               CONCAT(N'Registration ', g.registration_id, N' (', g.program_name, N') is for member ', g.member_id,
                      N', who is not in the membership system. The fee counts; the person needs matching.')
        FROM core.program_registration AS g
        WHERE g.period_start = @period_start
          AND NOT EXISTS (SELECT 1 FROM core.member AS m WHERE m.member_id = g.member_id);

        INSERT recon.exception_log (recon_run_id, period_start, exception_type, record_key, detail)
        SELECT @recon_run_id, @period_start, 'REJECTED_ROW', x.source_key,
               CONCAT(x.source_table, N' row ', ISNULL(x.source_key, N'(no key)'), N' was not loaded: ', x.reason,
                      CASE WHEN amount_text.value <> N'' THEN CONCAT(N' (amount ', amount_text.value, N')')
                           WHEN amount_text.value = N'' THEN N' (amount blank)' END, N'.')
        FROM etl.rejected_row AS x
        CROSS APPLY (SELECT value = COALESCE(JSON_VALUE(x.raw_row, '$.amount'), JSON_VALUE(x.raw_row, '$.fee'),
                                             JSON_VALUE(x.raw_row, '$.credit'))) AS amount_text
        WHERE x.load_run_id = @load_run_id AND x.reason <> 'EXACT_DUPLICATE'
          AND (x.period_start = @period_start OR x.period_start IS NULL);  -- no readable date: show it in every month until fixed

        UPDATE recon.recon_run
        SET segments = (SELECT COUNT(*) FROM #r),
            segments_matched = (SELECT COUNT(*) FROM #r WHERE status = 'MATCHED'),
            exceptions = (SELECT COUNT(*) FROM recon.exception_log WHERE recon_run_id = @recon_run_id)
        WHERE recon_run_id = @recon_run_id;

        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;

    SELECT * FROM #r ORDER BY stream, segment;
    SELECT * FROM recon.v_open_exceptions WHERE recon_run_id = @recon_run_id ORDER BY sort_order, stream, segment, record_key;
END;
GO

CREATE OR ALTER VIEW recon.v_open_exceptions
AS
SELECT e.exception_id, e.recon_run_id, e.period_start, e.exception_type, t.owner_role, t.next_step, t.sort_order,
       e.stream, e.segment, e.record_key, e.source_amount, e.ledger_amount, e.variance, e.detail
FROM recon.exception_log AS e
JOIN recon.exception_type AS t ON t.exception_type = e.exception_type
WHERE e.resolved_at IS NULL
  AND e.recon_run_id = (SELECT MAX(r.recon_run_id) FROM recon.recon_run AS r WHERE r.period_start = e.period_start);
GO

CREATE OR ALTER VIEW recon.v_agreed_numbers
AS
SELECT r.period_start,
       r.stream,
       ra.source_system,
       agreed_amount     = SUM(r.ledger_amount),  -- the book of record, per the agreed definition
       source_amount     = SUM(r.source_amount),
       net_difference    = SUM(r.variance),
       segments          = COUNT(*),
       segments_matched  = SUM(CASE WHEN r.status = 'MATCHED' THEN 1 ELSE 0 END),
       definition        = ra.definition
FROM recon.v_reconciliation AS r
JOIN core.revenue_account AS ra ON ra.stream = r.stream
GROUP BY r.period_start, r.stream, ra.source_system, ra.definition;
GO
