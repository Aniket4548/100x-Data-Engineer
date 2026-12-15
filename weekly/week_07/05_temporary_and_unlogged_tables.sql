-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 5
-- File: 05_temporary_and_unlogged_tables.sql
-- Topic: Temporary Tables (ON COMMIT behaviors, pg_temp, ANALYZE) vs UNLOGGED
-- ============================================================================
-- Prerequisites: Run `00` through `04` first.
--
-- Key Concepts Covered:
--   1. `ON COMMIT PRESERVE ROWS` (session-lived scratch data).
--   2. `ON COMMIT DELETE ROWS` (per-transaction staging buffer, schema kept).
--   3. `ON COMMIT DROP` (single-transaction scratch table).
--   4. Why manual `ANALYZE` is MANDATORY on populated Temp Tables (autovacuum
--      NEVER visits `pg_temp` tables!).
--   5. The `pg_temp` schema resolution hazard.
--   6. `UNLOGGED` tables for high-speed crash-expendable ETL staging.
-- ============================================================================

SET search_path TO prod_core, prod_audit, public;

-- ----------------------------------------------------------------------------
-- 1. TEMP TABLE LIFECYCLE MODES (`ON COMMIT PRESERVE / DELETE / DROP`)
-- ----------------------------------------------------------------------------

-- Mode A: ON COMMIT DELETE ROWS (Ideal for reusable per-tx staging inside loops)
CREATE TEMP TABLE tmp_tx_batch_buffer (
    batch_seq   INT PRIMARY KEY,
    customer_id BIGINT NOT NULL,
    delta_cents BIGINT NOT NULL
) ON COMMIT DELETE ROWS;

BEGIN;
    INSERT INTO tmp_tx_batch_buffer VALUES (1, 100, 5000), (2, 101, 2500);
    SELECT COUNT(*) AS rows_inside_tx FROM tmp_tx_batch_buffer; -- 2
COMMIT;

-- After COMMIT, the table STILL EXISTS, but rows were automatically cleared!
SELECT COUNT(*) AS rows_after_commit FROM tmp_tx_batch_buffer; -- 0

-- Mode B: ON COMMIT DROP (Cleanest for single-transaction multi-step SQL)
BEGIN;
    CREATE TEMP TABLE tmp_single_tx_calc (
        id      INT PRIMARY KEY,
        payload TEXT NOT NULL
    ) ON COMMIT DROP;

    INSERT INTO tmp_single_tx_calc SELECT i, 'item_' || i FROM generate_series(1, 500) AS i;

    -- CRITICAL ENGINEERING RULE:
    -- Autovacuum NEVER runs on TEMP tables! Without manual `ANALYZE`, the
    -- planner assumes default row estimates and can pick bad Nested Loops!
    ANALYZE tmp_single_tx_calc;

    SELECT COUNT(*) AS analyzed_temp_rows FROM tmp_single_tx_calc;
COMMIT;

-- Verify `tmp_single_tx_calc` no longer exists in `pg_temp` after COMMIT:
SELECT to_regclass('pg_temp.tmp_single_tx_calc') AS should_be_null;

-- ----------------------------------------------------------------------------
-- 2. THE `pg_temp` SCHEMA SHADOWING HAZARD
-- ----------------------------------------------------------------------------
-- PostgreSQL ALWAYS searches `pg_temp` BEFORE `public` or your `search_path`,
-- even if `pg_temp` is not explicitly listed!
-- Inspect where temporary tables actually live (`pg_temp_N`):
SELECT
    n.nspname AS temp_schema_name,
    c.relname AS temp_table_name,
    c.relpersistence -- 't' = temporary, 'u' = unlogged, 'p' = permanent
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relname = 'tmp_tx_batch_buffer';

DROP TABLE IF EXISTS tmp_tx_batch_buffer;

-- ----------------------------------------------------------------------------
-- 3. UNLOGGED TABLES FOR HIGH-THROUGHPUT SHARED ETL STAGING
-- ----------------------------------------------------------------------------
-- When you need a table shared across multiple connections (unlike TEMP tables,
-- which are strictly private to ONE session) for fast raw ingestion/staging
-- that can be safely re-loaded from S3/Kafka if the server crashes:
--   - `UNLOGGED` skips WAL writes (~2x-5x faster bulk INSERT/UPDATE).
--   - Trade-off: Truncated automatically on crash recovery, and NOT replicated
--     to streaming read replicas!

CREATE UNLOGGED TABLE IF NOT EXISTS prod_audit.etl_staging_imports (
    staging_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_file  VARCHAR(120) NOT NULL,
    raw_payload  JSONB NOT NULL,
    loaded_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Inspect persistence flags (`p` = permanent, `u` = unlogged):
SELECT
    n.nspname AS schema_name,
    c.relname AS table_name,
    CASE c.relpersistence
        WHEN 'p' THEN 'PERMANENT (WAL-logged)'
        WHEN 'u' THEN 'UNLOGGED (No WAL, crash-truncated)'
        WHEN 't' THEN 'TEMPORARY (Session-private)'
    END AS persistence_mode
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname IN ('prod_core', 'prod_audit')
  AND c.relkind IN ('r', 'p')
ORDER BY persistence_mode, c.relname;
