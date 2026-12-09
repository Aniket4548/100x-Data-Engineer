-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 0
-- File: 00_setup_concurrency_lab.sql
-- Topic: Setup Transaction & Concurrency Lab Schema, Tables & Diagnostic Views
-- ============================================================================
-- Description:
-- Creates an isolated `concurrency_lab` schema for all Week 6 experiments
-- (MVCC inspection, isolation anomalies, blocking, lock queues, deadlocks,
-- SKIP LOCKED queues, and telemetry recording).
--
-- Safe to re-run: drops and recreates objects only inside `concurrency_lab`.
-- ============================================================================

CREATE SCHEMA IF NOT EXISTS concurrency_lab;
SET search_path TO concurrency_lab, public;

DROP VIEW IF EXISTS v_tuple_inspector CASCADE;
DROP VIEW IF EXISTS v_blocking_tree CASCADE;
DROP VIEW IF EXISTS v_active_locks CASCADE;

DROP TABLE IF EXISTS lab_telemetry CASCADE;
DROP TABLE IF EXISTS on_call_schedule CASCADE;
DROP TABLE IF EXISTS job_queue CASCADE;
DROP TABLE IF EXISTS inventory CASCADE;
DROP TABLE IF EXISTS ledger_entries CASCADE;
DROP TABLE IF EXISTS accounts CASCADE;

-- ----------------------------------------------------------------------------
-- 1. BANKING / LEDGER TABLES (ACID, Dirty Read, Lost Update, Deadlocks)
-- ----------------------------------------------------------------------------
CREATE TABLE accounts (
    account_id   INT PRIMARY KEY,
    owner_name   VARCHAR(80) NOT NULL,
    account_tier VARCHAR(20) NOT NULL DEFAULT 'STANDARD',
    balance      NUMERIC(12, 2) NOT NULL CHECK (balance >= 0),
    version      INT NOT NULL DEFAULT 1,
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE ledger_entries (
    entry_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    from_account_id INT REFERENCES accounts(account_id),
    to_account_id   INT REFERENCES accounts(account_id),
    amount          NUMERIC(12, 2) NOT NULL CHECK (amount > 0),
    tx_note         VARCHAR(150) NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 2. INVENTORY TABLE (Row Locks, NOWAIT, Isolation Anomalies)
-- ----------------------------------------------------------------------------
CREATE TABLE inventory (
    sku          VARCHAR(40) PRIMARY KEY,
    product_name VARCHAR(100) NOT NULL,
    stock_qty    INT NOT NULL CHECK (stock_qty >= 0),
    reserved_qty INT NOT NULL DEFAULT 0 CHECK (reserved_qty >= 0),
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 3. JOB QUEUE TABLE (FOR UPDATE SKIP LOCKED Pattern)
-- ----------------------------------------------------------------------------
CREATE TABLE job_queue (
    job_id      INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    job_type    VARCHAR(40) NOT NULL,
    payload     JSONB NOT NULL,
    status      VARCHAR(20) NOT NULL DEFAULT 'PENDING'
                CHECK (status IN ('PENDING', 'PROCESSING', 'DONE', 'FAILED')),
    worker_id   VARCHAR(50),
    attempts    INT NOT NULL DEFAULT 0,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    claimed_at  TIMESTAMPTZ
);

CREATE INDEX idx_job_queue_pending
    ON job_queue (job_id)
    WHERE status = 'PENDING';

-- ----------------------------------------------------------------------------
-- 4. ON-CALL SCHEDULE TABLE (Classic Write Skew Anomaly under REPEATABLE READ)
-- ----------------------------------------------------------------------------
CREATE TABLE on_call_schedule (
    doctor_id   INT PRIMARY KEY,
    doctor_name VARCHAR(80) NOT NULL,
    shift_date  DATE NOT NULL,
    on_call     BOOLEAN NOT NULL DEFAULT TRUE
);

-- ----------------------------------------------------------------------------
-- 5. CONCURRENCY LAB TELEMETRY TABLE (Used by 06_concurrency_lab.py & 07)
-- ----------------------------------------------------------------------------
CREATE TABLE lab_telemetry (
    experiment_id       INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    experiment_name     VARCHAR(80) NOT NULL,
    category            VARCHAR(40) NOT NULL,
    isolation_level     VARCHAR(30) NOT NULL,
    expected_behavior   TEXT NOT NULL,
    observed_outcome    TEXT NOT NULL,
    sqlstate_code       VARCHAR(10),
    passed              BOOLEAN NOT NULL,
    duration_ms         NUMERIC(10, 2) NOT NULL,
    details             TEXT,
    recorded_at         TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 6. SEED DETERMINISTIC BASELINE DATA
-- ----------------------------------------------------------------------------
INSERT INTO accounts (account_id, owner_name, account_tier, balance) VALUES
    (1, 'Alice',   'VIP',      1000.00),
    (2, 'Bob',     'STANDARD', 1000.00),
    (3, 'Charlie', 'STANDARD', 1000.00),
    (4, 'Diana',   'VIP',      2500.00),
    (5, 'Eve',     'STANDARD',  500.00);

INSERT INTO inventory (sku, product_name, stock_qty, reserved_qty) VALUES
    ('SKU-GPU-4090', 'RTX Workstation GPU', 10, 0),
    ('SKU-NVME-2TB', 'Enterprise NVMe 2TB', 50, 0),
    ('SKU-RAM-64G',  'ECC DDR5 64GB Kit',   25, 0);

INSERT INTO job_queue (job_type, payload)
SELECT
    CASE WHEN i % 2 = 0 THEN 'EMAIL_RECEIPT' ELSE 'WAREHOUSE_SYNC' END,
    jsonb_build_object('order_id', 1000 + i, 'priority', (i % 3) + 1)
FROM generate_series(1, 20) AS i;

INSERT INTO on_call_schedule (doctor_id, doctor_name, shift_date, on_call) VALUES
    (1, 'Dr. Patel', '2026-12-01', TRUE),
    (2, 'Dr. Chen',  '2026-12-01', TRUE);

-- ----------------------------------------------------------------------------
-- 7. LIVE DIAGNOSTIC VIEWS FOR CONCURRENCY OBSERVABILITY
-- ----------------------------------------------------------------------------

-- View 1: Inspect physical MVCC tuple headers (xmin, xmax, ctid) on accounts
CREATE VIEW v_tuple_inspector AS
SELECT
    ctid,
    xmin,
    xmax,
    account_id,
    owner_name,
    account_tier,
    balance,
    version,
    pg_current_xact_id_if_assigned() AS current_session_xid
FROM concurrency_lab.accounts
ORDER BY account_id;

-- View 2: Active non-trivial locks held or awaited in the current database
CREATE VIEW v_active_locks AS
SELECT
    l.pid,
    a.usename,
    a.application_name,
    a.state,
    l.locktype,
    COALESCE(c.relname, l.locktype) AS target_object,
    l.mode,
    l.granted,
    l.virtualtransaction,
    l.transactionid,
    LEFT(a.query, 120) AS query_snippet,
    ROUND(EXTRACT(EPOCH FROM (NOW() - a.query_start))::numeric, 2) AS query_age_sec
FROM pg_locks l
JOIN pg_stat_activity a ON l.pid = a.pid
LEFT JOIN pg_class c ON l.relation = c.oid
WHERE a.datname = current_database()
  AND l.pid <> pg_backend_pid()
ORDER BY l.granted ASC, query_age_sec DESC NULLS LAST;

-- View 3: Who is blocking whom (using PostgreSQL built-in pg_blocking_pids)
CREATE VIEW v_blocking_tree AS
SELECT
    blocked.pid                          AS blocked_pid,
    blocked.usename                      AS blocked_user,
    blocked.state                        AS blocked_state,
    blocked.wait_event_type              AS wait_event_type,
    blocked.wait_event                   AS wait_event,
    LEFT(blocked.query, 100)             AS blocked_query,
    pg_blocking_pids(blocked.pid)        AS blocking_pids,
    blocker.pid                          AS blocker_pid,
    blocker.state                        AS blocker_state,
    LEFT(blocker.query, 100)             AS blocker_query,
    ROUND(EXTRACT(EPOCH FROM (NOW() - blocked.state_change))::numeric, 2) AS blocked_for_sec
FROM pg_stat_activity blocked
CROSS JOIN LATERAL unnest(pg_blocking_pids(blocked.pid)) AS blocker_pid_num
JOIN pg_stat_activity blocker ON blocker.pid = blocker_pid_num
WHERE blocked.datname = current_database();

-- Verify setup
SELECT
    (SELECT COUNT(*) FROM accounts)          AS accounts_count,
    (SELECT SUM(balance) FROM accounts)      AS total_bank_balance,
    (SELECT COUNT(*) FROM inventory)         AS inventory_skus,
    (SELECT COUNT(*) FROM job_queue)         AS pending_jobs,
    (SELECT COUNT(*) FROM on_call_schedule)  AS on_call_doctors;
