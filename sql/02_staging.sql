/* 02  Staging layer.
   One table per source export. Every business column is NVARCHAR so a bad value never stops
   the landing step: typing and validation happen in the etl procedures, where a bad row is
   rejected with a reason instead of failing the whole load.
   Staging keeps every batch; core is rebuilt from the batch the procedures are told to load. */

IF OBJECT_ID('etl.load_batch') IS NULL
CREATE TABLE etl.load_batch (
    load_batch_id  INT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_load_batch PRIMARY KEY,
    source_label   NVARCHAR(200) NOT NULL,
    created_at     DATETIME2(0)  NOT NULL CONSTRAINT DF_load_batch_created DEFAULT SYSUTCDATETIME(),
    created_by     NVARCHAR(128) NOT NULL CONSTRAINT DF_load_batch_by DEFAULT SUSER_SNAME()
);
GO

IF OBJECT_ID('stg.membership_member') IS NULL
CREATE TABLE stg.membership_member (
    stg_row_id     BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_membership_member PRIMARY KEY,
    load_batch_id  INT NOT NULL CONSTRAINT FK_stg_member_batch REFERENCES etl.load_batch (load_batch_id),
    member_id      NVARCHAR(100) NULL,
    household_id   NVARCHAR(100) NULL,
    first_name     NVARCHAR(200) NULL,
    last_name      NVARCHAR(200) NULL,
    email          NVARCHAR(320) NULL,
    home_branch    NVARCHAR(100) NULL,
    status         NVARCHAR(100) NULL,
    join_date      NVARCHAR(100) NULL
);
GO
IF OBJECT_ID('stg.membership_dues') IS NULL
CREATE TABLE stg.membership_dues (
    stg_row_id       BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_membership_dues PRIMARY KEY,
    load_batch_id    INT NOT NULL CONSTRAINT FK_stg_dues_batch REFERENCES etl.load_batch (load_batch_id),
    charge_id        NVARCHAR(100) NULL,
    household_id     NVARCHAR(100) NULL,
    branch           NVARCHAR(100) NULL,
    membership_type  NVARCHAR(100) NULL,
    charge_date      NVARCHAR(100) NULL,
    amount           NVARCHAR(100) NULL
);
GO
IF OBJECT_ID('stg.donation_gift') IS NULL
CREATE TABLE stg.donation_gift (
    stg_row_id          BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_donation_gift PRIMARY KEY,
    load_batch_id       INT NOT NULL CONSTRAINT FK_stg_gift_batch REFERENCES etl.load_batch (load_batch_id),
    gift_id             NVARCHAR(100) NULL,
    donor_household_id  NVARCHAR(100) NULL,
    gift_date           NVARCHAR(100) NULL,
    amount              NVARCHAR(100) NULL,
    fund_code           NVARCHAR(100) NULL,
    payment_method      NVARCHAR(100) NULL,
    deposit_batch       NVARCHAR(100) NULL
);
GO
IF OBJECT_ID('stg.ledger_line') IS NULL
CREATE TABLE stg.ledger_line (
    stg_row_id      BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_ledger_line PRIMARY KEY,
    load_batch_id   INT NOT NULL CONSTRAINT FK_stg_ledger_batch REFERENCES etl.load_batch (load_batch_id),
    je_number       NVARCHAR(100) NULL,
    line_no         NVARCHAR(100) NULL,
    posting_date    NVARCHAR(100) NULL,
    account_number  NVARCHAR(100) NULL,
    account_name    NVARCHAR(200) NULL,
    branch_class    NVARCHAR(100) NULL,
    fund_code       NVARCHAR(100) NULL,
    memo            NVARCHAR(400) NULL,
    debit           NVARCHAR(100) NULL,
    credit          NVARCHAR(100) NULL
);
GO
IF OBJECT_ID('stg.program_registration') IS NULL
CREATE TABLE stg.program_registration (
    stg_row_id          BIGINT IDENTITY(1, 1) NOT NULL CONSTRAINT PK_stg_program_registration PRIMARY KEY,
    load_batch_id       INT NOT NULL CONSTRAINT FK_stg_reg_batch REFERENCES etl.load_batch (load_batch_id),
    registration_id     NVARCHAR(100) NULL,
    member_id           NVARCHAR(100) NULL,
    program_code        NVARCHAR(100) NULL,
    program_name        NVARCHAR(200) NULL,
    branch              NVARCHAR(100) NULL,
    start_date          NVARCHAR(100) NULL,
    fee                 NVARCHAR(100) NULL,
    sessions_scheduled  NVARCHAR(100) NULL,
    sessions_attended   NVARCHAR(100) NULL
);
GO
