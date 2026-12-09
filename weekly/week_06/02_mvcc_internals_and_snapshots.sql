-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 2
-- File: 02_mvcc_internals_and_snapshots.sql
-- Topic: MVCC Internals, Tuple Headers (xmin/xmax/ctid), Snapshots & Vacuum
-- ============================================================================
-- Prerequisites: Run `00_setup_concurrency_lab.sql` first.
--
-- Key Concepts Covered:
--   1. Hidden Tuple Header System Columns: `xmin`, `xmax`, `ctid`, `tableoid`.
--   2. How PostgreSQL implements UPDATE as DELETE + INSERT (new physical ctid).
--   3. What happens to `xmin`/`xmax` on COMMIT vs ROLLBACK (dead tuples!).
--   4. Transaction Snapshots: `pg_current_snapshot()` (`xmin:xmax:xip_list`).
--   5. HOT (Heap-Only Tuple) updates vs Non-HOT updates.
--   6. Dead tuple bloat, VACUUM, and Transaction ID Wraparound (`age(relfrozenxid)`).
-- ============================================================================

SET search_path TO concurrency_lab, public;

-- ----------------------------------------------------------------------------
-- 1. INSPECTING TUPLE HEADERS (ctid, xmin, xmax)
-- ----------------------------------------------------------------------------
-- Every row version (tuple) in a PostgreSQL heap page carries:
--   - `ctid`: Physical location (page_number, slot_offset)
--   - `xmin`: Transaction ID that INSERTED this tuple version
--   - `xmax`: Transaction ID that DELETED or UPDATED this tuple (0 if live)
--
-- Let's create a clean scratch table inside concurrency_lab to watch every
-- physical tuple transition without cluttering our seeded accounts.

DROP TABLE IF EXISTS mvcc_sandbox;
CREATE TABLE mvcc_sandbox (
    id      INT PRIMARY KEY,
    label   TEXT NOT NULL,
    amount  NUMERIC(10, 2) NOT NULL
);

INSERT INTO mvcc_sandbox VALUES
    (1, 'Initial Row A', 100.00),
    (2, 'Initial Row B', 200.00);

SELECT
    ctid,
    xmin,
    xmax,
    id,
    label,
    amount
FROM mvcc_sandbox
ORDER BY ctid;

-- Notice:
--   - Both rows have identical `xmin` (inserted in the same transaction).
--   - Both rows have `xmax = 0` (not deleted or updated).
--   - `ctid` is `(0,1)` and `(0,2)`.

-- ----------------------------------------------------------------------------
-- 2. ANATOMY OF AN UPDATE IN MVCC (NO IN-PLACE OVERWRITE!)
-- ----------------------------------------------------------------------------
-- Update Row 1's non-indexed column (`amount`).
-- Because `amount` is NOT indexed and there is free space on page 0,
-- PostgreSQL can perform a HOT (Heap-Only Tuple) update — still creating a
-- brand new tuple version at `(0,3)` while leaving `(0,1)` as a dead version!

UPDATE mvcc_sandbox SET amount = 150.00 WHERE id = 1;

SELECT
    ctid,
    xmin,
    xmax,
    id,
    label,
    amount
FROM mvcc_sandbox
ORDER BY id;

-- Notice Row 1's `ctid` moved from `(0,1)` to `(0,3)` and `xmin` incremented!
-- The old tuple at `(0,1)` STILL EXISTS physically on page 0 until VACUUM!

-- ----------------------------------------------------------------------------
-- 3. WATCHING A ROLLED-BACK UPDATE LEAVE BEHIND A DEAD TUPLE
-- ----------------------------------------------------------------------------
-- Even if a transaction rolls back, its written tuple remains in the heap page
-- (tagged with an aborted `xmin`). Concurrent readers ignore aborted XIDs via
-- `pg_xact` (CLOG) / hint bits, and VACUUM reclaims the dead space later.

BEGIN;
    UPDATE mvcc_sandbox SET amount = 999.00 WHERE id = 2;
    SELECT
        'Inside uncommitted tx' AS phase,
        ctid, xmin, xmax, id, amount
    FROM mvcc_sandbox
    WHERE id = 2;
ROLLBACK;

-- Notice Row 2 is still at `(0,2)` with `amount = 200.00`,
-- BUT if you run an INSERT next, watch what `ctid` it gets:
INSERT INTO mvcc_sandbox VALUES (3, 'Row C after rollback', 300.00);

SELECT
    ctid,
    xmin,
    xmax,
    id,
    label,
    amount
FROM mvcc_sandbox
ORDER BY ctid;
-- Row 3 gets `(0,5)` — because slot `(0,4)` holds the rolled-back dead tuple!

-- ----------------------------------------------------------------------------
-- 4. DECODING POSTGRESQL SNAPSHOTS (`pg_current_snapshot()`)
-- ----------------------------------------------------------------------------
-- A snapshot has format: `xmin:xmax:xip_list`
--   - `xmin`: Lowest active XID when snapshot was taken (all XIDs < xmin are finished).
--   - `xmax`: First unassigned XID (all XIDs >= xmax were NOT started when snapshot was taken).
--   - `xip_list`: Comma-separated list of XIDs >= xmin and < xmax that were still
--                 in-progress when the snapshot was taken (invisible to this snapshot!).

SELECT
    pg_current_snapshot()                   AS raw_snapshot,
    pg_snapshot_xmin(pg_current_snapshot()) AS snap_xmin,
    pg_snapshot_xmax(pg_current_snapshot()) AS snap_xmax,
    pg_snapshot_xip(pg_current_snapshot())  AS in_progress_xids;

-- Under READ COMMITTED, `pg_current_snapshot()` advances on EVERY statement!
-- Under REPEATABLE READ / SERIALIZABLE, `pg_current_snapshot()` is frozen at
-- the first query of the transaction and reused for the entire transaction.

BEGIN ISOLATION LEVEL REPEATABLE READ;
    SELECT pg_current_snapshot() AS rr_snap_stmt_1;
    SELECT pg_current_snapshot() AS rr_snap_stmt_2; -- Identical snapshot!
COMMIT;

-- ----------------------------------------------------------------------------
-- 5. HOT UPDATES VS NON-HOT UPDATES & DEAD TUPLE TELEMETRY
-- ----------------------------------------------------------------------------
-- Perform 500 updates on an unindexed column (`amount`) vs an indexed PK (`id`).
-- Wait briefly or check `pg_stat_user_tables` to inspect live vs dead tuples
-- and HOT update counts.

DO $$
BEGIN
    FOR i IN 1..500 LOOP
        UPDATE mvcc_sandbox SET amount = amount + 1 WHERE id = 1;
    END LOOP;
END $$;

-- Force stats collector flush for current session visibility
SELECT pg_stat_force_next_flush();

SELECT
    relname,
    n_live_tup,
    n_dead_tup,
    n_tup_upd,
    n_tup_hot_upd,
    ROUND(
        CASE WHEN n_tup_upd > 0
             THEN (n_tup_hot_upd::numeric / n_tup_upd) * 100
             ELSE 0
        END, 2
    ) AS hot_update_pct,
    pg_size_pretty(pg_relation_size(relid)) AS heap_size
FROM pg_stat_user_tables
WHERE schemaname = 'concurrency_lab'
  AND relname = 'mvcc_sandbox';

-- Now run VACUUM ANALYZE to mark dead tuple line pointers reusable and update stats
VACUUM (VERBOSE, ANALYZE) concurrency_lab.mvcc_sandbox;

SELECT pg_stat_force_next_flush();

SELECT
    relname,
    n_live_tup,
    n_dead_tup,
    last_vacuum,
    pg_size_pretty(pg_relation_size(relid)) AS heap_size_after_vacuum
FROM pg_stat_user_tables
WHERE schemaname = 'concurrency_lab'
  AND relname = 'mvcc_sandbox';

-- ----------------------------------------------------------------------------
-- 6. TRANSACTION ID WRAPAROUND MONITORING (`age(relfrozenxid)`)
-- ----------------------------------------------------------------------------
-- PostgreSQL uses 32-bit XIDs internally on tuple headers (~4.29B total, ~2.14B
-- horizon in each direction). VACUUM freezes old XIDs so they never wrap around.
-- Monitor `age(relfrozenxid)` against `autovacuum_freeze_max_age` (default 200M).

SELECT
    n.nspname AS schema_name,
    c.relname AS table_name,
    c.relfrozenxid,
    age(c.relfrozenxid) AS xid_age,
    current_setting('autovacuum_freeze_max_age')::bigint AS freeze_max_age,
    ROUND(
        (age(c.relfrozenxid)::numeric / current_setting('autovacuum_freeze_max_age')::numeric) * 100,
        4
    ) AS pct_to_forced_freeze_vacuum
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'concurrency_lab'
  AND c.relkind = 'r'
ORDER BY xid_age DESC;

-- Cleanup scratch table
DROP TABLE IF EXISTS mvcc_sandbox;
