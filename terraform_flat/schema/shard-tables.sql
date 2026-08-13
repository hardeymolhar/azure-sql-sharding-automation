-- ============================================================================
-- tbl_transactions and dependencies — Azure SQL, sharded on customer_id
--
-- Deploy identically to every shard (demo-db-shard-00 .. 04).
--
-- Shard key : customer_id (int)
-- Rules     : shard key on every sharded table, leading every clustered key
--             and every index; all foreign keys resolve inside one shard.
-- ============================================================================

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

-- ---------------------------------------------------------------------------
-- REFERENCE TABLE — replicated whole to every shard, not sharded.
-- Small and static, joined by most queries, so a local copy keeps joins local.
-- ---------------------------------------------------------------------------
IF OBJECT_ID('dbo.tbl_currencies') IS NULL
CREATE TABLE dbo.tbl_currencies (
    currency_code   NCHAR(3)        NOT NULL,
    currency_name   NVARCHAR(100)   NOT NULL,
    minor_units     TINYINT         NOT NULL CONSTRAINT DF_currencies_minor DEFAULT 2,
    is_active       BIT             NOT NULL CONSTRAINT DF_currencies_active DEFAULT 1,
    CONSTRAINT PK_tbl_currencies PRIMARY KEY CLUSTERED (currency_code)
);
GO

-- ---------------------------------------------------------------------------
-- tbl_users — FK parent. Sharded, so it carries customer_id.
--
-- The original PK was username alone. Under sharding the key becomes
-- (customer_id, username): usernames are unique within a customer, and
-- global uniqueness would need cross-shard coordination the platform
-- cannot provide. Enforce global uniqueness upstream if the business
-- requires it.
-- ---------------------------------------------------------------------------
IF OBJECT_ID('dbo.tbl_users') IS NULL
CREATE TABLE dbo.tbl_users (
    customer_id     INT             NOT NULL,          -- SHARD KEY
    username        NVARCHAR(50)    NOT NULL,
    full_name       NVARCHAR(255)   NULL,
    email           NVARCHAR(255)   NULL,
    user_status     NVARCHAR(30)    NOT NULL CONSTRAINT DF_users_status DEFAULT 'Active',
    created_by      NVARCHAR(255)   NULL,
    created_on      DATETIME2(3)    NOT NULL CONSTRAINT DF_users_created DEFAULT SYSUTCDATETIME(),
    modified_by     NVARCHAR(255)   NULL,
    modified_on     DATETIME2(3)    NULL,
    CONSTRAINT PK_tbl_users PRIMARY KEY CLUSTERED (customer_id, username)
);
GO

-- ---------------------------------------------------------------------------
-- tbl_bulk_transactions — FK parent. Sharded, so it carries customer_id.
-- Original PK batch_id becomes (customer_id, batch_id) for the same reason.
-- ---------------------------------------------------------------------------
IF OBJECT_ID('dbo.tbl_bulk_transactions') IS NULL
CREATE TABLE dbo.tbl_bulk_transactions (
    customer_id         INT             NOT NULL,      -- SHARD KEY
    batch_id            NVARCHAR(64)    NOT NULL,
    batch_reference     NVARCHAR(64)    NULL,
    batch_status        NVARCHAR(30)    NOT NULL CONSTRAINT DF_bulk_status DEFAULT 'Pending',
    total_records       INT             NOT NULL CONSTRAINT DF_bulk_total DEFAULT 0,
    processed_records   INT             NOT NULL CONSTRAINT DF_bulk_processed DEFAULT 0,
    total_amount        DECIMAL(19,4)   NULL,
    created_by          NVARCHAR(255)   NULL,
    created_on          DATETIME2(3)    NOT NULL CONSTRAINT DF_bulk_created DEFAULT SYSUTCDATETIME(),
    modified_by         NVARCHAR(255)   NULL,
    modified_on         DATETIME2(3)    NULL,
    CONSTRAINT PK_tbl_bulk_transactions PRIMARY KEY CLUSTERED (customer_id, batch_id)
);
GO

-- ---------------------------------------------------------------------------
-- tbl_transactions
--
-- Changes from the on-premises definition:
--   * customer_id added as the shard key and leading clustered key column
--   * NOT FOR REPLICATION removed (no replication in Azure SQL)
--   * ON [PRIMARY] removed (no filegroup control in Azure SQL)
--   * charged_fee: float to DECIMAL(19,4). Binary floating point cannot
--     represent currency exactly; this is a correctness fix, not a style one
--   * both foreign keys made composite so they resolve inside one shard
--   * duplicate FK on user_name (…097qb and …097qv) collapsed into one
--   * WITH NOCHECK replaced by WITH CHECK — untrusted constraints are
--     ignored by the optimiser and hide bad data
--   * currency_code narrowed to NCHAR(3), status/type columns narrowed;
--     NVARCHAR(255) on high-cardinality index columns wastes index space
--   * id IDENTITY seed reset to 1; uniqueness is scoped per shard by the
--     composite key, so shards may safely issue the same id values
--   * every index leads with customer_id, per Microsoft sharding guidance
-- ---------------------------------------------------------------------------
IF OBJECT_ID('dbo.tbl_transactions') IS NULL
CREATE TABLE dbo.tbl_transactions (
    customer_id                     INT             NOT NULL,   -- SHARD KEY
    id                              BIGINT          NOT NULL IDENTITY(1, 1),

    transaction_type                NVARCHAR(50)    NULL,
    transaction_sub_type            NVARCHAR(31)    NOT NULL,
    amount                          DECIMAL(19,4)   NULL,
    charged_fee                     DECIMAL(19,4)   NULL,
    vat_inclusive                   BIT             NULL,
    currency_code                   NCHAR(3)        NULL,

    user_name                       NVARCHAR(50)    NOT NULL,
    source_account_number           NVARCHAR(20)    NULL,
    destination_account_number      NVARCHAR(20)    NULL,
    destination_account_name        NVARCHAR(255)   NULL,
    destination_bank_code           NVARCHAR(10)    NULL,
    destination_bank_name           NVARCHAR(255)   NULL,
    sort_code                       NVARCHAR(20)    NULL,

    transaction_reference           NVARCHAR(64)    NULL,
    transaction_custom_reference    NVARCHAR(64)    NULL,
    transaction_external_reference  NVARCHAR(64)    NULL,
    transaction_posting_reference   NVARCHAR(64)    NULL,
    request_transaction_id          NVARCHAR(64)    NULL,
    session_key                     NVARCHAR(64)    NULL,
    batch_id                        NVARCHAR(64)    NULL,

    transaction_request_date        DATETIME2(3)    NULL,
    transaction_request_status      NVARCHAR(30)    NULL,
    transaction_request_status_code NVARCHAR(10)    NULL,
    transaction_response_date       DATETIME2(3)    NULL,
    transaction_final_status        NVARCHAR(30)    NULL,
    current_workflow_step           INT             NULL,
    any_authorizer_accepted         NVARCHAR(10)    NULL,
    notification_status             NVARCHAR(30)    NULL,

    reversed                        BIT             NULL,
    reversal_status                 NVARCHAR(30)    NULL,
    reversal_date                   DATETIME2(3)    NULL,

    narration                       NVARCHAR(255)   NULL,
    narration_extended              NVARCHAR(255)   NULL,
    purpose                         NVARCHAR(255)   NULL,
    misc_data                       NVARCHAR(2000)  NULL,

    is_salary                       BIT             NULL,
    bill_payments_type              NVARCHAR(50)    NULL,
    electricity_token               NVARCHAR(255)   NULL,
    recharge_pin                    NVARCHAR(255)   NULL,
    isw_client_reference            NVARCHAR(64)    NULL,
    isw_transaction_reference       NVARCHAR(64)    NULL,

    OldId                           BIGINT          NULL,

    created_by                      NVARCHAR(255)   NULL,
    created_on                      DATETIME2(3)    NULL,
    modified_by                     NVARCHAR(255)   NULL,
    modified_on                     DATETIME2(3)    NULL,

    CONSTRAINT PK_tbl_transactions PRIMARY KEY CLUSTERED (customer_id ASC, id ASC)
        WITH (PAD_INDEX = OFF, STATISTICS_NORECOMPUTE = OFF,
              ALLOW_ROW_LOCKS = ON, ALLOW_PAGE_LOCKS = ON, FILLFACTOR = 90)
);
GO

-- --- Foreign keys ----------------------------------------------------------
-- Both are composite on customer_id, guaranteeing the referenced row lives on
-- the same shard. A single-column FK to username or batch_id could reference a
-- row on another shard, which Azure SQL has no way to enforce.

IF OBJECT_ID('dbo.FK_tbl_transactions_users') IS NULL
ALTER TABLE dbo.tbl_transactions WITH CHECK
    ADD CONSTRAINT FK_tbl_transactions_users
    FOREIGN KEY (customer_id, user_name)
    REFERENCES dbo.tbl_users (customer_id, username);
GO

IF OBJECT_ID('dbo.FK_tbl_transactions_bulk') IS NULL
ALTER TABLE dbo.tbl_transactions WITH CHECK
    ADD CONSTRAINT FK_tbl_transactions_bulk
    FOREIGN KEY (customer_id, batch_id)
    REFERENCES dbo.tbl_bulk_transactions (customer_id, batch_id);
GO

-- Reference-table FK is safe: tbl_currencies exists in full on every shard.
IF OBJECT_ID('dbo.FK_tbl_transactions_currency') IS NULL
ALTER TABLE dbo.tbl_transactions WITH CHECK
    ADD CONSTRAINT FK_tbl_transactions_currency
    FOREIGN KEY (currency_code) REFERENCES dbo.tbl_currencies (currency_code);
GO

-- --- Indexes ---------------------------------------------------------------
-- Every index leads with customer_id. This keeps each seek inside one shard
-- and lets the optimiser narrow to the customer before any other predicate.
-- An index that omits the shard key invites scans that ignore the tenant
-- boundary the design depends on.

-- Statement view: a customer's transactions, newest first.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'IX_transactions_statement', 'IndexId') IS NULL
CREATE INDEX IX_transactions_statement
    ON dbo.tbl_transactions (customer_id, transaction_request_date DESC)
    INCLUDE (amount, transaction_type, transaction_final_status, narration);
GO

-- Reference lookup. Unique within the customer, which is the only scope
-- a sharded design can enforce.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'UX_transactions_reference', 'IndexId') IS NULL
CREATE UNIQUE INDEX UX_transactions_reference
    ON dbo.tbl_transactions (customer_id, transaction_reference)
    WHERE transaction_reference IS NOT NULL;
GO

-- Per-user activity within a customer.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'IX_transactions_user', 'IndexId') IS NULL
CREATE INDEX IX_transactions_user
    ON dbo.tbl_transactions (customer_id, user_name, transaction_request_date DESC);
GO

-- Batch reconciliation. Filtered: most rows are not part of a batch.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'IX_transactions_batch', 'IndexId') IS NULL
CREATE INDEX IX_transactions_batch
    ON dbo.tbl_transactions (customer_id, batch_id)
    WHERE batch_id IS NOT NULL;
GO

-- Pending/failed monitoring. Filtered to keep the index small and hot.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'IX_transactions_status', 'IndexId') IS NULL
CREATE INDEX IX_transactions_status
    ON dbo.tbl_transactions (customer_id, transaction_final_status, transaction_request_date DESC)
    WHERE transaction_final_status IS NOT NULL;
GO

-- External reconciliation against the switch.
IF IndexProperty(OBJECT_ID('dbo.tbl_transactions'), 'IX_transactions_external', 'IndexId') IS NULL
CREATE INDEX IX_transactions_external
    ON dbo.tbl_transactions (customer_id, transaction_external_reference)
    WHERE transaction_external_reference IS NOT NULL;
GO

-- --- Seed the reference table ----------------------------------------------
MERGE dbo.tbl_currencies AS t
USING (VALUES
    ('NGN', N'Nigerian Naira',        2),
    ('USD', N'US Dollar',             2),
    ('GBP', N'Pound Sterling',        2),
    ('EUR', N'Euro',                  2),
    ('ZAR', N'South African Rand',    2),
    ('KES', N'Kenyan Shilling',       2),
    ('GHS', N'Ghanaian Cedi',         2)
) AS s (currency_code, currency_name, minor_units)
ON t.currency_code = s.currency_code
WHEN NOT MATCHED THEN
    INSERT (currency_code, currency_name, minor_units)
    VALUES (s.currency_code, s.currency_name, s.minor_units);
GO

-- ---------------------------------------------------------------------------
-- Query Store — per-shard workload telemetry.
-- ALTER DATABASE CURRENT spares this file from knowing which shard it is
-- running on. Re-running merely reapplies the same settings, so the file
-- stays safe to re-run. MAX_STORAGE_SIZE_MB is 100 (the Azure default),
-- NOT larger: Query Store storage counts against the shard's 2 GB Basic
-- cap — the same budget ShardSeeder's calibrate command plans against.
-- ---------------------------------------------------------------------------
ALTER DATABASE CURRENT
SET QUERY_STORE (
    OPERATION_MODE = READ_WRITE,
    CLEANUP_POLICY = (STALE_QUERY_THRESHOLD_DAYS = 30),
    DATA_FLUSH_INTERVAL_SECONDS = 900,
    INTERVAL_LENGTH_MINUTES = 60,
    MAX_STORAGE_SIZE_MB = 100,
    QUERY_CAPTURE_MODE = AUTO
);
GO
