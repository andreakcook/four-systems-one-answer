/* 01  Schemas and reference data.
   Re-runnable: every object is created only if missing, reference rows are upserted with MERGE.

   Schemas
     stg    raw landing tables, one per source export, every column text
     core   typed, validated, deduplicated records with keys and constraints
     etl    load runs, steps, rejected rows, and the procedures that move stg to core
     recon  reconciliation views, runs and the exception log
     audit  change history written by triggers
     dev    empty unless sample-data helpers are installed with --with-dev-helpers (sql/dev/)
*/
IF SCHEMA_ID('stg')   IS NULL EXEC ('CREATE SCHEMA stg');
IF SCHEMA_ID('core')  IS NULL EXEC ('CREATE SCHEMA core');
IF SCHEMA_ID('etl')   IS NULL EXEC ('CREATE SCHEMA etl');
IF SCHEMA_ID('recon') IS NULL EXEC ('CREATE SCHEMA recon');
IF SCHEMA_ID('audit') IS NULL EXEC ('CREATE SCHEMA audit');
IF SCHEMA_ID('dev')   IS NULL EXEC ('CREATE SCHEMA dev');
GO

IF OBJECT_ID('core.branch') IS NULL
CREATE TABLE core.branch (
    branch_code  VARCHAR(12)  NOT NULL CONSTRAINT PK_branch PRIMARY KEY,
    branch_name  NVARCHAR(60) NOT NULL
);
GO
IF OBJECT_ID('core.fund') IS NULL
CREATE TABLE core.fund (
    fund_code    VARCHAR(8)   NOT NULL CONSTRAINT PK_fund PRIMARY KEY,
    fund_name    NVARCHAR(60) NOT NULL,
    restriction  VARCHAR(12)  NOT NULL CONSTRAINT CK_fund_restriction CHECK (restriction IN ('Unrestricted', 'Restricted'))
);
GO
/* Which ledger accounts carry which revenue stream, and how each stream is split.
   This table is the written-down definition leaders agree to before anything is built. */
IF OBJECT_ID('core.revenue_account') IS NULL
CREATE TABLE core.revenue_account (
    account_number  VARCHAR(10)  NOT NULL CONSTRAINT PK_revenue_account PRIMARY KEY,
    stream          VARCHAR(10)  NOT NULL CONSTRAINT UQ_revenue_account_stream UNIQUE,
    segment_basis   VARCHAR(6)   NOT NULL CONSTRAINT CK_revenue_account_basis CHECK (segment_basis IN ('BRANCH', 'FUND')),
    source_system   NVARCHAR(40) NOT NULL,
    definition      NVARCHAR(300) NOT NULL
);
GO

MERGE core.branch AS t
USING (VALUES ('NORTH', N'Riverbend North'), ('LAKESIDE', N'Riverbend Lakeside'), ('DOWNTOWN', N'Riverbend Downtown'))
      AS s (branch_code, branch_name)
ON t.branch_code = s.branch_code
WHEN MATCHED AND t.branch_name <> s.branch_name THEN UPDATE SET branch_name = s.branch_name
WHEN NOT MATCHED THEN INSERT (branch_code, branch_name) VALUES (s.branch_code, s.branch_name);

MERGE core.fund AS t
USING (VALUES ('GEN', N'Annual Campaign', 'Unrestricted'),
              ('EVT', N'Fall Gala', 'Unrestricted'),
              ('YTH', N'Youth Scholarship Fund', 'Restricted'),
              ('FAM', N'Family Assistance Fund', 'Restricted'),
              ('AQU', N'Lakeside Pool Renewal', 'Restricted'))
      AS s (fund_code, fund_name, restriction)
ON t.fund_code = s.fund_code
WHEN MATCHED AND (t.fund_name <> s.fund_name OR t.restriction <> s.restriction)
    THEN UPDATE SET fund_name = s.fund_name, restriction = s.restriction
WHEN NOT MATCHED THEN INSERT (fund_code, fund_name, restriction) VALUES (s.fund_code, s.fund_name, s.restriction);

MERGE core.revenue_account AS t
USING (VALUES
    ('4100', 'DUES',     'BRANCH', N'Membership system',
     N'Dues earned in the month: every charge dated in the month, by the member''s home branch.'),
    ('4200', 'GIFTS',    'FUND',   N'Donor database',
     N'Gifts received in the month: every gift dated in the month, by the fund the donor chose.'),
    ('4300', 'PROGRAMS', 'BRANCH', N'Program system',
     N'Program fees for sessions starting in the month, by the branch that runs the program.'))
    AS s (account_number, stream, segment_basis, source_system, definition)
ON t.account_number = s.account_number
WHEN MATCHED THEN UPDATE SET stream = s.stream, segment_basis = s.segment_basis,
                             source_system = s.source_system, definition = s.definition
WHEN NOT MATCHED THEN INSERT (account_number, stream, segment_basis, source_system, definition)
                      VALUES (s.account_number, s.stream, s.segment_basis, s.source_system, s.definition);
GO
