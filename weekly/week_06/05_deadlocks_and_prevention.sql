-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 5
-- File: 05_deadlocks_and_prevention.sql
-- Topic: Deadlock Reproduction, Wait-For Graphs & Canonical Lock Ordering
-- ============================================================================
-- Prerequisites: Run `00_setup_concurrency_lab.sql` first.
--
-- HOW TO RUN THIS FILE:
--   Open TWO concurrent PostgreSQL sessions ([SESSION A] and [SESSION B])
--   and execute the numbered steps in order.
--
--   (To reproduce and assert deadlock detection automatically via Python,
--   run: `python weekly/week_06/06_concurrency_lab.py`)
-- ============================================================================

-- Check PostgreSQL's deadlock detector settings first (can run in either session):
SHOW deadlock_timeout;  -- Default: 1s (detector runs only after 1s of waiting!)
SHOW log_lock_waits;    -- Recommended ON in production for diagnosing lock stalls

ALTER SYSTEM SET log_lock_waits = 'on';  -- If Off then set it to 'On'
SELECT pg_reload_conf();  -- Reload the PostgreSQL configuration to apply the change

-- Inspect cumulative deadlock counter for the current database:
SELECT datname, deadlocks, conflicts
FROM pg_stat_database
WHERE datname = current_database();

-- ============================================================================
-- SCENARIO 1: CLASSIC AB-BA TWO-ACCOUNT DEADLOCK (`SQLSTATE 40P01`)
-- ============================================================================
-- Session A transfers: Account 1 -> Account 2 (locks 1 first, then wants 2)
-- Session B transfers: Account 2 -> Account 1 (locks 2 first, then wants 1)
-- Wait-for cycle: A waits for B, B waits for A -> DEADLOCK!

-- [SESSION A] Step 1: Lock Account 1 (Alice)
SET search_path TO concurrency_lab, public;
BEGIN;
UPDATE accounts SET balance = balance - 100.00 WHERE account_id = 1;

-- [SESSION B] Step 2: Lock Account 2 (Bob)
SET search_path TO concurrency_lab, public;
BEGIN;
UPDATE accounts SET balance = balance - 50.00 WHERE account_id = 2;

-- [SESSION A] Step 3: Now try to lock Account 2 (Alice -> Bob)
UPDATE accounts SET balance = balance + 100.00 WHERE account_id = 2;
-- Session A BLOCKS waiting for Session B!

-- [SESSION B] Step 4: Now try to lock Account 1 (Bob -> Alice)
UPDATE accounts SET balance = balance + 50.00 WHERE account_id = 1;
-- OBSERVATION:
--   After `deadlock_timeout` (1 second), PostgreSQL's deadlock detector wakes
--   up, detects the cycle in the wait-for graph, and ABORTS ONE VICTIM with:
--     ERROR:  deadlock detected
--     DETAIL: Process <PID_B> waits for ShareLock on transaction <XID_A>; blocked by process <PID_A>.
--             Process <PID_A> waits for ShareLock on transaction <XID_B>; blocked by process <PID_B>.
--     HINT:   See server log for query details.
--     SQLSTATE: 40P01

-- [VICTIM SESSION] Step 5: Clean up aborted transaction
ROLLBACK;

-- [SURVIVOR SESSION] Step 6: Survivor unblocks immediately! Rollback to keep baseline clean:
ROLLBACK;


-- ============================================================================
-- SCENARIO 2: MULTI-ROW BATCH UPDATE DEADLOCK (MISSING `ORDER BY`)
-- ============================================================================
-- Subtle production bug: Two concurrent batch jobs update overlapping sets
-- of rows in DIFFERENT physical or query orders!
--   Session A updates rows in ascending order:  (1, 2, 3)
--   Session B updates rows in descending order: (3, 2, 1)

-- [SESSION A] Step 1: Lock account 1 first
BEGIN;
UPDATE accounts SET updated_at = NOW() WHERE account_id = 1;

-- [SESSION B] Step 2: Lock account 3 first
BEGIN;
UPDATE accounts SET updated_at = NOW() WHERE account_id = 3;

-- [SESSION A] Step 3: Next, try to lock account 3
UPDATE accounts SET updated_at = NOW() WHERE account_id = 3;
-- Blocks on Session B!

-- [SESSION B] Step 4: Next, try to lock account 1
UPDATE accounts SET updated_at = NOW() WHERE account_id = 1;
-- DEADLOCK (`40P01`) after 1 second!

-- Cleanup both sessions:
-- [SESSION A]:
ROLLBACK;
-- [SESSION B]:
ROLLBACK;


-- ============================================================================
-- SCENARIO 3: DEADLOCK PREVENTION — CANONICAL LOCK ORDERING
-- ============================================================================
-- Rule of Lock Ordering:
--   If EVERY transaction acquires locks on shared resources in a strict,
--   globally consistent order (e.g., ascending `account_id`), a cycle in the
--   wait-for graph is MATHEMATICALLY IMPOSSIBLE!
--
--   Proof: If A waits for B, then B holds a resource `r_high` > `r_low` held
--   by A, or A holds nothing and wants `r_1` held by B. Wait edges only point
--   from lower-ordered acquisitions to higher-ordered acquisitions — a DAG,
--   never a cycle!

-- Safe Transfer Pattern (lock `LEAST(from, to)` first, then `GREATEST(from, to)`):

-- [SESSION A] Step 1: Transfer 1 -> 2, locking in ascending order (1, then 2)
BEGIN;
SELECT account_id, balance
FROM accounts
WHERE account_id IN (LEAST(1, 2), GREATEST(1, 2))
ORDER BY account_id ASC
FOR UPDATE;
-- Session A acquires locks on BOTH 1 and 2 in ascending order!

-- [SESSION B] Step 2: Transfer 2 -> 1, ALSO locking in ascending order (1, then 2)!
BEGIN;
SELECT account_id, balance
FROM accounts
WHERE account_id IN (LEAST(2, 1), GREATEST(2, 1))
ORDER BY account_id ASC
FOR UPDATE;
-- OBSERVATION: Session B simply WAITS cleanly at row 1 until Session A commits!
-- Zero cycle, ZERO deadlock!

-- [SESSION A] Step 3: Complete transfer 1 -> 2 and COMMIT
UPDATE accounts SET balance = balance - 100.00 WHERE account_id = 1;
UPDATE accounts SET balance = balance + 100.00 WHERE account_id = 2;
COMMIT;

-- [SESSION B] Step 4: Immediately unblocks! Complete transfer 2 -> 1 and COMMIT
UPDATE accounts SET balance = balance - 50.00 WHERE account_id = 2;
UPDATE accounts SET balance = balance + 50.00 WHERE account_id = 1;
COMMIT;

-- Verify conservation of money (Alice=950, Bob=1050, sum=2000):
SELECT account_id, owner_name, balance
FROM accounts
WHERE account_id IN (1, 2)
ORDER BY account_id;

-- Restore Alice and Bob to 1000.00 each:
UPDATE accounts SET balance = 1000.00 WHERE account_id IN (1, 2);
