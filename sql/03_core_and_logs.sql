/* 03  Core tables, load logs and the audit trail.
   Core holds one typed row per business key. Constraints enforce what must always be true,
   so a bug in a procedure fails loudly instead of landing bad data.
   period_start is a persisted computed column so reconciliation can seek on it (see 06_indexes.sql). */

IF OBJECT_ID('core.member') IS NULL
CREATE TABLE core.member (
    member_id           VARCHAR(20)   NOT NULL CONSTRAINT PK_member PRIMARY KEY,
    household_id        VARCHAR(20)   NOT NULL,
    first_name          NVARCHAR(100) NOT NULL,
    last_name           NVARCHAR(100) NOT NULL,
    email               NVARCHAR(320) NULL,
    home_branch         VARCHAR(12)   NOT NULL CONSTRAINT FK_member_branch REFERENCES core.branch (branch_code),
    status              VARCHAR(20)   NOT NULL,
    join_date           DATE          NOT NULL,
    last_load_batch_id  INT           NOT NULL,
    updated_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_member_updated DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('core.membership_dues') IS NULL
CREATE TABLE core.membership_dues (
    charge_id           VARCHAR(30)   NOT NULL CONSTRAINT PK_membership_dues PRIMARY KEY,
    household_id        VARCHAR(20)   NOT NULL,
    branch_code         VARCHAR(12)   NOT NULL CONSTRAINT FK_dues_branch REFERENCES core.branch (branch_code),
    membership_type     VARCHAR(20)   NOT NULL,
    charge_date         DATE          NOT NULL,
    amount              DECIMAL(12, 2) NOT NULL CONSTRAINT CK_dues_amount CHECK (amount >= 0),
    period_start        AS DATEFROMPARTS(YEAR(charge_date), MONTH(charge_date), 1) PERSISTED,
    last_load_batch_id  INT           NOT NULL,
    updated_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_dues_updated DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('core.donation_gift') IS NULL
CREATE TABLE core.donation_gift (
    gift_id             VARCHAR(20)   NOT NULL CONSTRAINT PK_donation_gift PRIMARY KEY,
    donor_household_id  VARCHAR(20)   NOT NULL,
    gift_date           DATE          NOT NULL,
    amount              DECIMAL(12, 2) NOT NULL CONSTRAINT CK_gift_amount CHECK (amount > 0),
    fund_code           VARCHAR(8)    NOT NULL CONSTRAINT FK_gift_fund REFERENCES core.fund (fund_code),
    payment_method      VARCHAR(20)   NOT NULL,
    deposit_batch       VARCHAR(30)   NOT NULL,
    period_start        AS DATEFROMPARTS(YEAR(gift_date), MONTH(gift_date), 1) PERSISTED,
    last_load_batch_id  INT           NOT NULL,
    updated_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_gift_updated DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('core.ledger_line') IS NULL
CREATE TABLE core.ledger_line (
    je_number           VARCHAR(20)   NOT NULL,
    line_no             SMALLINT      NOT NULL,
    posting_date        DATE          NOT NULL,
    account_number      VARCHAR(10)   NOT NULL,
    account_name        NVARCHAR(100) NOT NULL,
    branch_code         VARCHAR(12)   NULL CONSTRAINT FK_ledger_branch REFERENCES core.branch (branch_code),
    fund_code           VARCHAR(8)    NULL CONSTRAINT FK_ledger_fund REFERENCES core.fund (fund_code),
    memo                NVARCHAR(200) NULL,
    debit               DECIMAL(12, 2) NOT NULL CONSTRAINT DF_ledger_debit DEFAULT 0,
    credit              DECIMAL(12, 2) NOT NULL CONSTRAINT DF_ledger_credit DEFAULT 0,
    period_start        AS DATEFROMPARTS(YEAR(posting_date), MONTH(posting_date), 1) PERSISTED,
    last_load_batch_id  INT           NOT NULL,
    updated_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_ledger_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT PK_ledger_line PRIMARY KEY (je_number, line_no),
    CONSTRAINT CK_ledger_one_side CHECK (debit >= 0 AND credit >= 0 AND (debit = 0 OR credit = 0))
);
GO
IF OBJECT_ID('core.program_registration') IS NULL
CREATE TABLE core.program_registration (
    registration_id     VARCHAR(20)   NOT NULL CONSTRAINT PK_program_registration PRIMARY KEY,
    member_id           VARCHAR(20)   NOT NULL,  -- no foreign key on purpose: the fee is real even when the ID is not, see docs/decisions.md
    program_code        VARCHAR(12)   NOT NULL,
    program_name        NVARCHAR(100) NOT NULL,
    branch_code         VARCHAR(12)   NOT NULL CONSTRAINT FK_reg_branch REFERENCES core.branch (branch_code),
    start_date          DATE          NOT NULL,
    fee                 DECIMAL(12, 2) NOT NULL CONSTRAINT CK_reg_fee CHECK (fee >= 0),
    sessions_scheduled  TINYINT       NOT NULL,
    sessions_attended   TINYINT       NOT NULL,
    period_start        AS DATEFROMPARTS(YEAR(start_date), MONTH(start_date), 1) PERSISTED,
    last_load_batch_id  INT           NOT NULL,
    updated_at          DATETIME2(0)  NOT NULL CONSTRAINT DF_reg_updated DEFAULT SYSUTCDATETIME(),
    CONSTRAINT CK_reg_attendance CHECK (sessions_attended <= sessions_scheduled)
);
GO

/* Load logging. A run row is written before the work starts and closed after it ends,
   so a failed run is still on record after its transaction rolls back. */
IF OBJECT_ID('etl.load_run') IS NULL
CREATE TABLE etl.load_run (
    load_run_id     INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_load_run PRIMARY KEY,
    load_batch_id   INT          NOT NULL CONSTRAINT FK_load_run_batch REFERENCES etl.load_batch (load_batch_id),
    started_at      DATETIME2(3) NOT NULL CONSTRAINT DF_load_run_started DEFAULT SYSUTCDATETIME(),
    finished_at     DATETIME2(3) NULL,
    status          VARCHAR(10)  NOT NULL CONSTRAINT CK_load_run_status CHECK (status IN ('RUNNING', 'SUCCEEDED', 'FAILED')),
    rows_inserted   INT          NULL,
    rows_updated    INT          NULL,
    rows_rejected   INT          NULL,
    error_number    INT          NULL,
    error_procedure NVARCHAR(200) NULL,
    error_line      INT          NULL,
    error_message   NVARCHAR(4000) NULL
);
GO
IF OBJECT_ID('etl.load_step') IS NULL
CREATE TABLE etl.load_step (
    load_step_id   INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_load_step PRIMARY KEY,
    load_batch_id  INT          NOT NULL,
    load_run_id    INT          NULL,
    step_name      VARCHAR(60)  NOT NULL,
    rows_staged    INT          NOT NULL,
    rows_inserted  INT          NOT NULL,
    rows_updated   INT          NOT NULL,
    rows_rejected  INT          NOT NULL,
    logged_at      DATETIME2(3) NOT NULL CONSTRAINT DF_load_step_logged DEFAULT SYSUTCDATETIME()
);
GO
IF OBJECT_ID('etl.rejected_row') IS NULL
CREATE TABLE etl.rejected_row (
    rejected_row_id  BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_rejected_row PRIMARY KEY,
    load_batch_id    INT           NOT NULL,
    load_run_id      INT           NULL,
    source_table     VARCHAR(60)   NOT NULL,
    source_key       NVARCHAR(100) NULL,
    stg_row_id       BIGINT        NOT NULL,
    reason           VARCHAR(40)   NOT NULL,
    period_start     DATE          NULL,  -- the month the row would have counted in, when its date was readable
    raw_row          NVARCHAR(MAX) NOT NULL CONSTRAINT CK_rejected_row_json CHECK (ISJSON(raw_row) = 1),
    rejected_at      DATETIME2(3)  NOT NULL CONSTRAINT DF_rejected_row_at DEFAULT SYSUTCDATETIME()
);
GO
IF COL_LENGTH('etl.rejected_row', 'period_start') IS NULL
    ALTER TABLE etl.rejected_row ADD period_start DATE NULL;
GO

/* Audit trail. Money that changes after it first lands is exactly what a reviewer asks about.
   Every table that carries an amount (dues, gifts, ledger lines, program fees) has a trigger. */
IF OBJECT_ID('audit.change_log') IS NULL
CREATE TABLE audit.change_log (
    change_id      BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_change_log PRIMARY KEY,
    table_name     VARCHAR(60)   NOT NULL,
    business_key   NVARCHAR(100) NOT NULL,
    action         VARCHAR(6)    NOT NULL CONSTRAINT CK_change_log_action CHECK (action IN ('UPDATE', 'DELETE')),
    old_amount     DECIMAL(12, 2) NULL,
    new_amount     DECIMAL(12, 2) NULL,
    old_values     NVARCHAR(MAX) NULL,
    load_batch_id  INT           NULL,
    changed_at     DATETIME2(3)  NOT NULL CONSTRAINT DF_change_log_at DEFAULT SYSUTCDATETIME(),
    changed_by     NVARCHAR(128) NOT NULL CONSTRAINT DF_change_log_by DEFAULT SUSER_SNAME()
);
GO

CREATE OR ALTER TRIGGER core.trg_donation_gift_audit
ON core.donation_gift
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT audit.change_log (table_name, business_key, action, old_amount, new_amount, old_values, load_batch_id)
    SELECT 'core.donation_gift',
           d.gift_id,
           CASE WHEN i.gift_id IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           d.amount,
           i.amount,
           (SELECT d.gift_date, d.amount, d.fund_code, d.deposit_batch FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
           i.last_load_batch_id
    FROM deleted AS d
    LEFT JOIN inserted AS i ON i.gift_id = d.gift_id;
END;
GO

CREATE OR ALTER TRIGGER core.trg_ledger_line_audit
ON core.ledger_line
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT audit.change_log (table_name, business_key, action, old_amount, new_amount, old_values, load_batch_id)
    SELECT 'core.ledger_line',
           CONCAT(d.je_number, '/', d.line_no),
           CASE WHEN i.je_number IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           d.credit - d.debit,
           i.credit - i.debit,
           (SELECT d.posting_date, d.account_number, d.branch_code, d.fund_code, d.debit, d.credit FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
           i.last_load_batch_id
    FROM deleted AS d
    LEFT JOIN inserted AS i ON i.je_number = d.je_number AND i.line_no = d.line_no;
END;
GO

CREATE OR ALTER TRIGGER core.trg_membership_dues_audit
ON core.membership_dues
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT audit.change_log (table_name, business_key, action, old_amount, new_amount, old_values, load_batch_id)
    SELECT 'core.membership_dues',
           d.charge_id,
           CASE WHEN i.charge_id IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           d.amount,
           i.amount,
           (SELECT d.household_id, d.branch_code, d.membership_type, d.charge_date, d.amount FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
           i.last_load_batch_id
    FROM deleted AS d
    LEFT JOIN inserted AS i ON i.charge_id = d.charge_id;
END;
GO

CREATE OR ALTER TRIGGER core.trg_program_registration_audit
ON core.program_registration
AFTER UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    INSERT audit.change_log (table_name, business_key, action, old_amount, new_amount, old_values, load_batch_id)
    SELECT 'core.program_registration',
           d.registration_id,
           CASE WHEN i.registration_id IS NULL THEN 'DELETE' ELSE 'UPDATE' END,
           d.fee,
           i.fee,
           (SELECT d.member_id, d.program_code, d.branch_code, d.start_date, d.fee FOR JSON PATH, WITHOUT_ARRAY_WRAPPER),
           i.last_load_batch_id
    FROM deleted AS d
    LEFT JOIN inserted AS i ON i.registration_id = d.registration_id;
END;
GO
