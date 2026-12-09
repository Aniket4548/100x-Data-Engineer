-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 4
-- File: 04_locks_blocking_and_diagnostics.sql
-- Topic: PostgreSQL Locks, Blocking Queues, SKIP LOCKED & Live Diagnostics
-- ============================================================================
-- Prerequisites: Run `00_setup_concurrency_lab.sql` first.
--
-- HOW TO RUN THIS FILE:
--   Open TWO or THREE concurrent PostgreSQL sessions:
--     - [SESSION A]: Lock holder
--     - [SESSION B]: Blocked waiter / DDL requester
--     - [SESSION C]: Live Observer / DBA diagnostics
-- ============================================================================

-- ============================================================================
-- SCENARIO 1: ROW-LEVEL BLOCKING & LIVE DIAGNOSTICS (`pg_blocking_pids`)
-- ============================================================================

-- [SESSION A] Step 1: Lock Alice's row (account_id = 1) with an uncommitted UPDATE
SET search_path TO concurrency_lab, public;
BEGIN;
UPDATE accounts SET balance = balance - 50.00 WHERE account_id = 1;
-- Session A now holds:
--   1. Table-level: ROW EXCLUSIVE lock on `accounts`
--   2. Transaction-level: EXCLUSIVE lock on Session A's XID
--   3. Row-level: Tuple lock (xmax = Session A's XID) on account_id = 1

-- [SESSION B] Step 2: Attempt to update the SAME row (account_id = 1)
SET search_path TO concurrency_lab, public;
BEGIN;
UPDATE accounts SET balance = balance - 25.00 WHERE account_id = 1;
-- Session B HANGS (blocks waiting on Session A's transactionid ShareLock)!

-- [SESSION C] Step 3: Diagnose the blocking chain in real time!
SET search_path TO concurrency_lab, public;
SELECT * FROM v_blocking_tree;
SELECT * FROM v_active_locks;

-- Notice in `v_blocking_tree`:
--   - `wait_event_type` = 'Lock'
--   - `wait_event` = 'transactionid' (because row locks in Postgres are stored
--     in tuple `xmax`, so Session B waits on Session A's XID to finish!)
--   - `blocker_state` = 'idle in transaction' (a classic production anti-pattern!)

-- [SESSION A] Step 4: Commit (or Rollback) to release the lock
ROLLBACK;
-- Immediately, Session B unblocks, completes its UPDATE, and we clean up:
-- [SESSION B] Step 5:
ROLLBACK;


-- ============================================================================
-- SCENARIO 2: DDL LOCK QUEUE STARVATION & `lock_timeout` PROTECTION
-- ============================================================================
-- CRITICAL PRODUCTION LESSON:
--   `ALTER TABLE` requests an `ACCESS EXCLUSIVE` lock, which conflicts with
--   even a simple `SELECT` (`ACCESS SHARE`).
--   Even if the `ALTER TABLE` is waiting for one slow query to finish, ALL NEW
--   `SELECT` queries queue BEHIND the `ALTER TABLE` — causing a total outage!

-- [SESSION A] Step 1: Simulate a slow analytical SELECT holding `ACCESS SHARE`
SET search_path TO concurrency_lab, public;
BEGIN;
SELECT COUNT(*) FROM accounts;
-- Keep this transaction OPEN (do NOT commit yet)!

-- [SESSION B] Step 2: Run an ALTER TABLE without lock_timeout (requests ACCESS EXCLUSIVE)
SET search_path TO concurrency_lab, public;
ALTER TABLE accounts ADD COLUMN IF NOT EXISTS risk_score INT DEFAULT 0;
-- Session B BLOCKS waiting for Session A's ACCESS SHARE lock to release!

-- [SESSION C] Step 3: Run a trivial SELECT — IT ALSO BLOCKS behind Session B!
SET search_path TO concurrency_lab, public;
SELECT account_id, balance FROM accounts WHERE account_id = 1;
-- TOTAL READ OUTAGE! Session C cannot acquire ACCESS SHARE because Session B
-- is ahead of it in the wait queue requesting ACCESS EXCLUSIVE!

-- (Optional [SESSION D]): Inspect the pileup using `v_blocking_tree`!

-- [SESSION A] Step 4: Release Session A
COMMIT;
-- Now Session B finishes ALTER TABLE, then Session C finishes SELECT.

-- CLEANUP & SAFE PATTERN: ALWAYS set `lock_timeout` before DDL migrations!
SET search_path TO concurrency_lab, public;
BEGIN;
    SET LOCAL lock_timeout = '2s';
    ALTER TABLE accounts DROP COLUMN IF EXISTS risk_score;
COMMIT;
-- If the lock isn't acquired within 2 seconds, DDL fails fast (`55P03`)
-- instead of starving application traffic!


-- ============================================================================
-- SCENARIO 3: `FOR UPDATE` vs `FOR NO KEY UPDATE` (FOREIGN KEY LOCKING)
-- ============================================================================
-- Why does PostgreSQL distinguish `FOR UPDATE` from `FOR NO KEY UPDATE`?
--   - Plain `UPDATE` on non-key columns (like `balance`) acquires `FOR NO KEY UPDATE`.
--   - A concurrent child table `INSERT` referencing `accounts(account_id)` only
--     needs `FOR KEY SHARE` on the parent row.
--   - `FOR NO KEY UPDATE` DOES NOT CONFLICT with `FOR KEY SHARE`!
--   - Explicit `SELECT ... FOR UPDATE` DOES conflict with `FOR KEY SHARE`!

-- Test A: Explicit `FOR UPDATE` blocks child FK insert
-- [SESSION A] Step 1:
BEGIN;
SELECT * FROM accounts WHERE account_id = 1 FOR UPDATE;

-- [SESSION B] Step 2: Insert a ledger entry referencing account_id = 1
BEGIN;
INSERT INTO ledger_entries (from_account_id, to_account_id, amount, tx_note)
VALUES (1, 2, 10.00, 'Blocked by FOR UPDATE');
-- OBSERVATION: Session B BLOCKS because `FOR UPDATE` conflicts with `FOR KEY SHARE`!

-- [SESSION A] Step 3:
ROLLBACK;
-- [SESSION B] Step 4: Unblocks! Rollback to keep ledger clean:
ROLLBACK;

-- Test B: `FOR NO KEY UPDATE` allows child FK insert concurrently!
-- [SESSION A] Step 5:
BEGIN;
SELECT * FROM accounts WHERE account_id = 1 FOR NO KEY UPDATE;

-- [SESSION B] Step 6:
BEGIN;
INSERT INTO ledger_entries (from_account_id, to_account_id, amount, tx_note)
VALUES (1, 2, 10.00, 'Allowed with FOR NO KEY UPDATE');
-- OBSERVATION: SUCCEEDS IMMEDIATELY without blocking!
ROLLBACK;
-- [SESSION A] Step 7:
ROLLBACK;


-- ============================================================================
-- SCENARIO 4: `NOWAIT` AND `SKIP LOCKED` (CONCURRENT JOB QUEUE WORKERS)
-- ============================================================================
-- Problem: Multiple workers polling `job_queue` with `FOR UPDATE` serialize
-- behind each other on the first pending row.
-- Solution: `FOR UPDATE SKIP LOCKED` lets every worker skip locked rows and
-- immediately claim the next available job!

-- [SESSION A] Step 1: Worker 1 claims 1 pending job and holds it uncommitted
BEGIN;
WITH next_job AS (
    SELECT job_id
    FROM job_queue
    WHERE status = 'PENDING'
    ORDER BY job_id
    LIMIT 1
    FOR UPDATE SKIP LOCKED
)
UPDATE job_queue q
SET status = 'PROCESSING', worker_id = 'worker-A', claimed_at = NOW()
FROM next_job nj
WHERE q.job_id = nj.job_id
RETURNING q.job_id, q.job_type, q.worker_id;
-- Worker A claims job_id = 1!

-- [SESSION B] Step 2: Worker 2 claims its own job simultaneously!
BEGIN;
WITH next_job AS (
    SELECT job_id
    FROM job_queue
    WHERE status = 'PENDING'
    ORDER BY job_id
    LIMIT 1
    FOR UPDATE SKIP LOCKED
)
UPDATE job_queue q
SET status = 'PROCESSING', worker_id = 'worker-B', claimed_at = NOW()
FROM next_job nj
WHERE q.job_id = nj.job_id
RETURNING q.job_id, q.job_type, q.worker_id;
-- OBSERVATION: Worker B does NOT block! It skips job_id = 1 and claims job_id = 2!

-- Contrast with `NOWAIT` (fails immediately with `55P03: lock_not_available`):
-- [SESSION B] Step 3:
SELECT * FROM job_queue WHERE job_id = 1 FOR UPDATE NOWAIT;
-- Raises: ERROR: could not obtain lock on row in relation "job_queue" (55P03)

-- Cleanup both sessions:
-- [SESSION B]:
ROLLBACK;
-- [SESSION A]:
ROLLBACK;


-- ============================================================================
-- SCENARIO 5: ADVISORY LOCKS (APPLICATION-LEVEL DISTRIBUTED MUTEXES)
-- ============================================================================
-- Advisory locks let you lock arbitrary integer keys (e.g., hash of an ETL
-- pipeline run or customer ID) without locking any table row.
-- Prefer `pg_try_advisory_xact_lock(key)` (auto-released on COMMIT/ROLLBACK)
-- over session-level locks to avoid leaked locks on pooled connections!

-- [SESSION A] Step 1: Acquire transaction-scoped advisory lock for job key 42001
BEGIN;
SELECT pg_try_advisory_xact_lock(42001) AS worker_a_acquired; -- Returns TRUE

-- [SESSION B] Step 2: Competing worker tries to acquire the same lock key
BEGIN;
SELECT pg_try_advisory_xact_lock(42001) AS worker_b_acquired; -- Returns FALSE immediately!
ROLLBACK;

-- [SESSION A] Step 3: Release on COMMIT
COMMIT;
