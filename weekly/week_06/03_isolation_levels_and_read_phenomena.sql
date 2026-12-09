-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 3
-- File: 03_isolation_levels_and_read_phenomena.sql
-- Topic: Isolation Levels & Read Phenomena (Two-Session Playbook)
-- ============================================================================
-- Prerequisites: Run `00_setup_concurrency_lab.sql` first.
--
-- HOW TO RUN THIS FILE:
--   This script is a SIDE-BY-SIDE TWO-SESSION PLAYBOOK.
--   Do NOT run the entire file in one connection!
--   Instead, open TWO concurrent PostgreSQL sessions (e.g., two `psql` tabs,
--   or two query tabs in DBeaver/pgAdmin with autocommit OFF or explicit BEGIN):
--     - Terminal 1 = [SESSION A]
--     - Terminal 2 = [SESSION B]
--   Execute each numbered step in exact chronological order (`Step 1`, `Step 2`...).
--
--   (For an automated single-command execution of all scenarios using real
--   concurrent connections, run: `python weekly/week_06/06_concurrency_lab.py`)
-- ============================================================================

-- ============================================================================
-- SCENARIO 1: DIRTY READ TEST (ANSI READ UNCOMMITTED vs POSTGRESQL MVCC)
-- ============================================================================
-- Goal: Attempt to reproduce a Dirty Read (reading another transaction's
-- uncommitted, later rolled-back write).
--
-- Expected Result in PostgreSQL:
--   Unlike MySQL InnoDB (which allows dirty reads under READ UNCOMMITTED),
--   PostgreSQL maps `READ UNCOMMITTED` internally to `READ COMMITTED`.
--   Thanks to MVCC, Dirty Reads are IMPOSSIBLE in PostgreSQL at ANY level!

-- [SESSION A] Step 1: Set search_path and begin a transaction updating Alice
SET search_path TO concurrency_lab, public;
BEGIN;
UPDATE accounts SET balance = 9999.00 WHERE account_id = 1;
-- Session A sees its own uncommitted write (9999.00), and holds a ROW EXCLUSIVE lock:
SELECT account_id, owner_name, balance, xmin, xmax FROM accounts WHERE account_id = 1;

-- [SESSION B] Step 2: Open a READ UNCOMMITTED transaction and try to read Alice!
SET search_path TO concurrency_lab, public;
BEGIN ISOLATION LEVEL READ UNCOMMITTED;
SHOW transaction_isolation; -- Shows: read uncommitted
-- Attempt dirty read:
SELECT account_id, owner_name, balance, xmin, xmax FROM accounts WHERE account_id = 1;
-- OBSERVATION: Session B still sees 1000.00 (NOT 9999.00)! PostgreSQL MVCC
-- reads the last committed version whose xmin is committed and visible.

-- [SESSION A] Step 3: Roll back the uncommitted balance change
ROLLBACK;

-- [SESSION B] Step 4: Read again and commit
SELECT account_id, owner_name, balance FROM accounts WHERE account_id = 1;
-- Still 1000.00! The dirty write never leaked.
COMMIT;


-- ============================================================================
-- SCENARIO 2: NON-REPEATABLE READ (FUZZY READ)
-- ============================================================================
-- Goal: Read the same row twice within a single transaction and get TWO
-- different values because another session committed an UPDATE in between.
--
-- Part A: Reproducing Non-Repeatable Read under READ COMMITTED

-- [SESSION B] Step 1: Start READ COMMITTED transaction and read Alice (Read #1)
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT account_id, owner_name, balance, xmin FROM accounts WHERE account_id = 1;
-- Returns: 1000.00

-- [SESSION A] Step 2: Update Alice and COMMIT!
BEGIN;
UPDATE accounts SET balance = 1250.00 WHERE account_id = 1;
COMMIT;

-- [SESSION B] Step 3: Read Alice AGAIN inside the SAME transaction (Read #2)
SELECT account_id, owner_name, balance, xmin FROM accounts WHERE account_id = 1;
-- OBSERVATION: Returns 1250.00! Same query, same transaction, DIFFERENT answer!
-- Why? Under READ COMMITTED, PostgreSQL acquires a fresh snapshot per statement.
COMMIT;

-- Part B: Preventing Non-Repeatable Read under REPEATABLE READ

-- [SESSION B] Step 4: Start REPEATABLE READ transaction and read Alice (Read #1)
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT account_id, owner_name, balance, pg_current_snapshot() FROM accounts WHERE account_id = 1;
-- Returns: 1250.00

-- [SESSION A] Step 5: Reset Alice back to 1000.00 and COMMIT!
BEGIN;
UPDATE accounts SET balance = 1000.00 WHERE account_id = 1;
COMMIT;

-- [SESSION B] Step 6: Read Alice AGAIN inside the SAME REPEATABLE READ tx (Read #2)
SELECT account_id, owner_name, balance, pg_current_snapshot() FROM accounts WHERE account_id = 1;
-- OBSERVATION: Still returns 1250.00! Snapshot was frozen at Read #1.
COMMIT;

-- Verify Session B now sees 1000.00 in a new transaction:
SELECT account_id, owner_name, balance FROM accounts WHERE account_id = 1;


-- ============================================================================
-- SCENARIO 3: PHANTOM READ (RANGE QUERY RE-EVALUATION)
-- ============================================================================
-- Goal: Run a range query twice in one transaction while a concurrent session
-- INSERTS and COMMITS a new matching row ("phantom").
--
-- Part A: Reproduced under READ COMMITTED

-- [SESSION B] Step 1: Count VIP accounts (balance >= 1000) under READ COMMITTED
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT COUNT(*) AS vip_count, SUM(balance) AS vip_sum
FROM accounts WHERE balance >= 1000.00;
-- Returns: vip_count = 4, vip_sum = 5500.00

-- [SESSION A] Step 2: Insert a new account matching `balance >= 1000.00` and COMMIT
BEGIN;
INSERT INTO accounts (account_id, owner_name, account_tier, balance)
VALUES (99, 'Phantom Frank', 'VIP', 2000.00);
COMMIT;

-- [SESSION B] Step 3: Re-run the exact same range query in Session B
SELECT COUNT(*) AS vip_count, SUM(balance) AS vip_sum
FROM accounts WHERE balance >= 1000.00;
-- OBSERVATION: Returns vip_count = 5, vip_sum = 7500.00! A phantom row appeared.
COMMIT;

-- Part B: PostgreSQL REPEATABLE READ ALSO prevents Phantom Reads!
-- (Note: ANSI SQL-92 allows phantoms at REPEATABLE READ, so MySQL Repeatable Read
-- uses gap locks to block them; PostgreSQL uses Snapshot Isolation, which
-- freezes the entire database snapshot and thus prevents phantoms too!)

-- [SESSION B] Step 4: Start REPEATABLE READ and run range query
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT COUNT(*) AS vip_count FROM accounts WHERE balance >= 1000.00;
-- Returns: 5

-- [SESSION A] Step 5: Delete the phantom row and COMMIT
BEGIN;
DELETE FROM accounts WHERE account_id = 99;
COMMIT;

-- [SESSION B] Step 6: Re-run range query — phantom stays frozen in snapshot!
SELECT COUNT(*) AS vip_count FROM accounts WHERE balance >= 1000.00;
-- OBSERVATION: Still returns 5!
COMMIT;


-- ============================================================================
-- SCENARIO 4: LOST UPDATE (READ COMMITTED vs REPEATABLE READ vs ATOMIC/LOCK)
-- ============================================================================
-- Goal: Two concurrent sessions read Alice's balance (1000.00) and each tries
-- to add +100.00 in application memory, then write `new_balance` back.
-- Expected total should be 1200.00, NOT 1100.00!

-- Part A: Lost Update bug under READ COMMITTED
-- [SESSION A] Step 1: Read Alice's balance (1000.00)
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT balance FROM accounts WHERE account_id = 1; -- App computes 1000 + 100 = 1100

-- [SESSION B] Step 2: Read Alice's balance (1000.00)
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT balance FROM accounts WHERE account_id = 1; -- App computes 1000 + 100 = 1100

-- [SESSION A] Step 3: Write 1100.00 and COMMIT
UPDATE accounts SET balance = 1100.00 WHERE account_id = 1;
COMMIT;

-- [SESSION B] Step 4: Write 1100.00 and COMMIT (OVERWRITES Session A's +100!)
UPDATE accounts SET balance = 1100.00 WHERE account_id = 1;
COMMIT;
-- RESULT: Balance is 1100.00 instead of 1200.00 — $100 deposit silently lost!

-- Reset Alice to 1000.00:
UPDATE accounts SET balance = 1000.00 WHERE account_id = 1;

-- Part B: Caught automatically by PostgreSQL REPEATABLE READ (`40001`)
-- [SESSION A] Step 5:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM accounts WHERE account_id = 1; -- 1000.00

-- [SESSION B] Step 6:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM accounts WHERE account_id = 1; -- 1000.00

-- [SESSION A] Step 7: Update and COMMIT
UPDATE accounts SET balance = 1100.00 WHERE account_id = 1;
COMMIT;

-- [SESSION B] Step 8: Attempt conflicting update under REPEATABLE READ
UPDATE accounts SET balance = 1100.00 WHERE account_id = 1;
-- OBSERVATION: ERROR: could not serialize access due to concurrent update (SQLSTATE 40001)!
-- Application catches 40001 and retries the transaction safely!
ROLLBACK;

-- Reset Alice to 1000.00:
UPDATE accounts SET balance = 1000.00 WHERE account_id = 1;


-- ============================================================================
-- SCENARIO 5: WRITE SKEW ANOMALY (REPEATABLE READ vs SERIALIZABLE)
-- ============================================================================
-- Business Invariant: At least 1 doctor MUST remain `on_call = TRUE` for
-- shift `2026-12-01`. Currently both Dr. Patel (1) and Dr. Chen (2) are ON CALL.
--
-- Both doctors simultaneously try to take the shift off:
--   1. Check COUNT(*) WHERE on_call = TRUE -> sees 2 (>= 2, safe to leave!)
--   2. UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = <my_id>
-- Because they update DISJOINT rows (doctor 1 vs doctor 2), REPEATABLE READ
-- detects NO row-level conflict and allows BOTH to commit -> 0 doctors on call!

-- Part A: Write Skew succeeds (corrupts invariant) under REPEATABLE READ
-- [SESSION A] Step 1:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT COUNT(*) AS active_doctors FROM on_call_schedule
WHERE shift_date = '2026-12-01' AND on_call = TRUE; -- Sees 2!

-- [SESSION B] Step 2:
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT COUNT(*) AS active_doctors FROM on_call_schedule
WHERE shift_date = '2026-12-01' AND on_call = TRUE; -- Sees 2!

-- [SESSION A] Step 3: Dr. Patel goes off-call and COMMITS
UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 1;
COMMIT;

-- [SESSION B] Step 4: Dr. Chen goes off-call and COMMITS
UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 2;
COMMIT;

-- Verify invariant broken: 0 doctors on call!
SELECT * FROM on_call_schedule ORDER BY doctor_id;

-- Reset both doctors back to TRUE:
UPDATE on_call_schedule SET on_call = TRUE;

-- Part B: Prevented by SERIALIZABLE (SSI - Serializable Snapshot Isolation)
-- [SESSION A] Step 5:
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT COUNT(*) AS active_doctors FROM on_call_schedule
WHERE shift_date = '2026-12-01' AND on_call = TRUE; -- Acquires SIRead predicate lock!

-- [SESSION B] Step 6:
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT COUNT(*) AS active_doctors FROM on_call_schedule
WHERE shift_date = '2026-12-01' AND on_call = TRUE; -- Acquires SIRead predicate lock!

-- [SESSION A] Step 7:
UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 1;
COMMIT; -- First committer wins!

-- [SESSION B] Step 8:
UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 2;
COMMIT;
-- OBSERVATION: At UPDATE or COMMIT, PostgreSQL SSI detects the rw-antidependency
-- cycle and aborts Session B with:
--   ERROR: could not serialize access due to read/write dependencies among transactions
--   SQLSTATE: 40001
ROLLBACK;

-- Verify invariant preserved (1 doctor remains on call), then reset:
SELECT * FROM on_call_schedule ORDER BY doctor_id;
UPDATE on_call_schedule SET on_call = TRUE;
