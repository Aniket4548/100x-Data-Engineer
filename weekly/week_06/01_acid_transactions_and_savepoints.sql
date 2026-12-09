-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 1
-- File: 01_acid_transactions_and_savepoints.sql
-- Topic: ACID, Transaction Lifecycle, XIDs, Commit/Rollback & Savepoints
-- ============================================================================
-- Prerequisites: Run `00_setup_concurrency_lab.sql` first.
--
-- Key Concepts Covered:
--   1. WAL & Durability settings (fsync, synchronous_commit, wal_level).
--   2. Virtual Transaction IDs (vxid) vs Real Transaction IDs (xid8).
--      Read-only transactions do NOT consume an XID!
--   3. Atomicity: All-or-nothing COMMIT vs ROLLBACK.
--   4. Consistency: Deferred vs Immediate constraints (`DEFERRABLE`).
--   5. Subtransactions & SAVEPOINT / ROLLBACK TO SAVEPOINT / RELEASE SAVEPOINT.
--   6. The Aborted Transaction State (`25P02`) and PL/pgSQL EXCEPTION blocks.
-- ============================================================================

SET search_path TO concurrency_lab, public;

-- ----------------------------------------------------------------------------
-- 1. INSPECT DURABILITY & WAL CONFIGURATION
-- ----------------------------------------------------------------------------
-- ACID's 'D' (Durability) relies on Write-Ahead Logging (WAL).
-- Before a COMMIT returns success to the client, WAL records must be flushed
-- to non-volatile storage when `synchronous_commit = on` and `fsync = on`.

SELECT
    name,
    setting,
    unit,
    short_desc
FROM pg_settings
WHERE name IN (
    'fsync',
    'synchronous_commit',
    'wal_level',
    'full_page_writes',
    'wal_sync_method',
    'max_prepared_transactions'
)
ORDER BY name;

-- ----------------------------------------------------------------------------
-- 2. VIRTUAL XID VS REAL XID ALLOCATION (WHY READS ARE FREE)
-- ----------------------------------------------------------------------------
-- PostgreSQL assigns a lightweight Virtual XID (backend_id/local_xid) to every
-- transaction, but only allocates a permanent 64-bit XID (`xid8`) when the
-- transaction performs its FIRST write (INSERT/UPDATE/DELETE/DDL).

BEGIN;
    -- Read-only phase: NO real XID assigned yet! Returns NULL.
    SELECT pg_current_xact_id_if_assigned() AS xid_before_write;

    SELECT account_id, owner_name, balance
    FROM accounts
    WHERE account_id = 1;

    -- Still NULL after a SELECT!
    SELECT pg_current_xact_id_if_assigned() AS xid_after_select;

    -- Calling pg_current_xact_id() FORCES XID allocation (or performing a write):
    UPDATE accounts
    SET updated_at = NOW()
    WHERE account_id = 1;

    -- Now a real XID is assigned and stamped into the new tuple's `xmin`!
    SELECT
        pg_current_xact_id_if_assigned() AS xid_after_write,
        xmin AS row_xmin,
        ctid AS row_ctid
    FROM accounts
    WHERE account_id = 1;
ROLLBACK;

-- Note: Even though we executed ROLLBACK, the allocated XID is never reused!

-- ----------------------------------------------------------------------------
-- 3. ATOMICITY: ALL-OR-NOTHING TRANSFER (COMMIT VS ROLLBACK)
-- ----------------------------------------------------------------------------
-- Verify baseline total balance across all accounts:
SELECT SUM(balance) AS total_before FROM accounts;

-- Scenario A: Explicit ROLLBACK undoes partial transfer cleanly
BEGIN;
    UPDATE accounts SET balance = balance - 200.00 WHERE account_id = 1; -- Alice: 800
    UPDATE accounts SET balance = balance + 200.00 WHERE account_id = 2; -- Bob: 1200

    INSERT INTO ledger_entries (from_account_id, to_account_id, amount, tx_note)
    VALUES (1, 2, 200.00, 'Aborted transfer demo');

    -- Inside this uncommitted transaction, THIS session sees the updated state:
    SELECT account_id, owner_name, balance
    FROM accounts
    WHERE account_id IN (1, 2)
    ORDER BY account_id;
ROLLBACK;

-- After ROLLBACK, both accounts and ledger_entries are completely unchanged:
SELECT account_id, owner_name, balance
FROM accounts
WHERE account_id IN (1, 2)
ORDER BY account_id;

-- Scenario B: Committed atomic transfer
BEGIN;
    UPDATE accounts SET balance = balance - 150.00, version = version + 1 WHERE account_id = 1;
    UPDATE accounts SET balance = balance + 150.00, version = version + 1 WHERE account_id = 2;

    INSERT INTO ledger_entries (from_account_id, to_account_id, amount, tx_note)
    VALUES (1, 2, 150.00, 'Committed atomic transfer');
COMMIT;

-- Conservation of money invariant still holds!
SELECT SUM(balance) AS total_after_commit FROM accounts;

-- Restore Alice and Bob back to 1000.00 each for subsequent labs:
BEGIN;
    UPDATE accounts SET balance = 1000.00, version = 1 WHERE account_id IN (1, 2);
COMMIT;

-- ----------------------------------------------------------------------------
-- 4. SAVEPOINTS: PARTIAL ROLLBACK WITHIN A TRANSACTION
-- ----------------------------------------------------------------------------
-- A SAVEPOINT creates a named rollback marker inside an active transaction,
-- allocating a subtransaction XID.
-- CAUTION: Avoid creating >64 active subtransactions per transaction in
-- high-concurrency OLTP (overflows SubtransSLRU cache!).

BEGIN;
    -- Step 1: Valid deposit to Charlie (+500 -> 1500)
    UPDATE accounts SET balance = balance + 500.00 WHERE account_id = 3;
    SAVEPOINT sp_after_deposit;

    -- Step 2: Apply a promotional bonus (+250 -> 1750)
    UPDATE accounts SET balance = balance + 250.00 WHERE account_id = 3;
    SELECT account_id, balance AS balance_with_bonus FROM accounts WHERE account_id = 3;

    -- Step 3: Business rule decides to cancel the bonus, but keep the deposit!
    ROLLBACK TO SAVEPOINT sp_after_deposit;
    SELECT account_id, balance AS balance_after_savepoint_rollback FROM accounts WHERE account_id = 3;

    -- Release the savepoint when no longer needed
    RELEASE SAVEPOINT sp_after_deposit;
COMMIT;

-- Verify Charlie has 1500.00 (deposit kept, bonus rolled back), then restore 1000.00
SELECT account_id, owner_name, balance FROM accounts WHERE account_id = 3;
UPDATE accounts SET balance = 1000.00 WHERE account_id = 3;

-- ----------------------------------------------------------------------------
-- 5. ERROR HANDLING & ABORTED TRANSACTION STATE (25P02)
-- ----------------------------------------------------------------------------
-- In PostgreSQL, ANY error inside an open transaction puts the entire
-- transaction into an ABORTED state (`25P02: current transaction is aborted,
-- commands ignored until end of transaction block`), UNLESS caught by a
-- SAVEPOINT or a PL/pgSQL EXCEPTION block (which creates an implicit savepoint).
--
-- Interactive psql demonstration (try manually in psql):
--   BEGIN;
--   SAVEPOINT sp_try_debit;
--   UPDATE accounts SET balance = balance - 99999 WHERE account_id = 5; -- ERROR: check_violation!
--   ROLLBACK TO SAVEPOINT sp_try_debit;                                -- Recovers transaction!
--   UPDATE accounts SET balance = balance - 50 WHERE account_id = 5;    -- Succeeds!
--   COMMIT;
--
-- Automated PL/pgSQL equivalent using implicit subtransaction (EXCEPTION):
DO $$
DECLARE
    v_eve_balance NUMERIC(12, 2);
BEGIN
    -- Outer work: credit Diana +100
    UPDATE accounts SET balance = balance + 100.00 WHERE account_id = 4;

    BEGIN
        -- Implicit subtransaction: attempt overdraft on Eve (violates CHECK balance >= 0)
        UPDATE accounts SET balance = balance - 99999.00 WHERE account_id = 5;
    EXCEPTION
        WHEN check_violation THEN
            RAISE NOTICE 'Caught overdraft check_violation (23514)! Subtransaction rolled back; outer tx stays healthy.';
    END;

    SELECT balance INTO v_eve_balance FROM accounts WHERE account_id = 5;
    RAISE NOTICE 'Eve balance remains safely at: %', v_eve_balance;
END $$;

-- Restore Diana's balance to 2500.00
UPDATE accounts SET balance = 2500.00 WHERE account_id = 4;

-- ----------------------------------------------------------------------------
-- 6. CONSISTENCY: IMMEDIATE VS DEFERRABLE CONSTRAINTS
-- ----------------------------------------------------------------------------
-- By default, constraints are checked per-statement (IMMEDIATE).
-- Sometimes an atomic multi-row swap (e.g., swapping unique codes or temporarily
-- violating a rule mid-transaction) requires `DEFERRABLE INITIALLY DEFERRED`.

DROP TABLE IF EXISTS swap_demo;
CREATE TEMP TABLE swap_demo (
    id   INT PRIMARY KEY,
    code VARCHAR(10) UNIQUE DEFERRABLE INITIALLY DEFERRED
);

INSERT INTO swap_demo VALUES (1, 'ALPHA'), (2, 'BETA');

-- Even though row 1 briefly shares 'BETA' with row 2 mid-transaction,
-- PostgreSQL defers uniqueness validation until COMMIT!
BEGIN;
    UPDATE swap_demo SET code = 'BETA'  WHERE id = 1;
    UPDATE swap_demo SET code = 'ALPHA' WHERE id = 2;
COMMIT;

SELECT * FROM swap_demo ORDER BY id;
