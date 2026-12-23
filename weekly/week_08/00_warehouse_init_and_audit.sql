-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 00_warehouse_init_and_audit.sql
-- Topic: Layered Warehouse Schemas, Audit/DQ Observability & ETL Work Queue
-- ============================================================================
-- Description:
-- Initializes the isolated six-schema Analytics Warehouse architecture:
--   - `dw_raw`       : Immutable raw snapshot & CDC landing layer
--   - `dw_stg`       : UNLOGGED fast staging tables & deduplication/cleaning views
--   - `dw_tx`        : Recursive hierarchies, window allocations, SCD2 & queue logic
--   - `dw_mart`      : Kimball Star Schema (SCD2 dims + partitioned/archetype facts)
--   - `dw_analytics` : Governed views, concurrent matviews, functions, procedures
--   - `dw_audit`     : Pipeline telemetry, EXCEPT reconciliation & perf scorecard
--
-- Safe to re-run: drops and recreates ONLY the six `dw_*` schemas, leaving
-- all baseline Week 0-7 schemas (`catalog`, `customer`, `orders`, `logistics`,
-- `dwh`, `tuning_bench`, `concurrency_lab`, `prod_*`) completely untouched.
-- ============================================================================

DROP SCHEMA IF EXISTS dw_analytics CASCADE;
DROP SCHEMA IF EXISTS dw_mart CASCADE;
DROP SCHEMA IF EXISTS dw_tx CASCADE;
DROP SCHEMA IF EXISTS dw_stg CASCADE;
DROP SCHEMA IF EXISTS dw_raw CASCADE;
DROP SCHEMA IF EXISTS dw_audit CASCADE;

CREATE SCHEMA dw_audit;
CREATE SCHEMA dw_raw;
CREATE SCHEMA dw_stg;
CREATE SCHEMA dw_tx;
CREATE SCHEMA dw_mart;
CREATE SCHEMA dw_analytics;

COMMENT ON SCHEMA dw_raw       IS 'Project 1 Raw Layer: Immutable OLTP snapshot & CDC landing tables.';
COMMENT ON SCHEMA dw_stg       IS 'Project 1 Staging Layer: UNLOGGED batch tables & ROW_NUMBER cleaned views.';
COMMENT ON SCHEMA dw_tx        IS 'Project 1 Transformation Layer: Recursive hierarchies, allocations & SCD2 merges.';
COMMENT ON SCHEMA dw_mart      IS 'Project 1 Dimensional Model: Kimball Star Schema with SCD2 & partitioned facts.';
COMMENT ON SCHEMA dw_analytics IS 'Project 1 Analytical SQL: Governed views, MatViews, functions & KPI procedures.';
COMMENT ON SCHEMA dw_audit     IS 'Project 1 Observability: Pipeline run logs, DQ reconciliation & query scorecards.';

-- Required for GiST EXCLUDE constraints preventing overlapping SCD2 windows
CREATE EXTENSION IF NOT EXISTS btree_gist;

-- ----------------------------------------------------------------------------
-- 1. DW_AUDIT: PIPELINE EXECUTION & TELEMETRY LOG
-- ----------------------------------------------------------------------------
CREATE TABLE dw_audit.pipeline_run_log (
    run_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id        INT NOT NULL CHECK (batch_id > 0),
    layer_name      VARCHAR(30) NOT NULL
                    CHECK (layer_name IN ('RAW', 'STAGING', 'TRANSFORM', 'MART', 'ANALYTICS', 'DQ')),
    step_name       VARCHAR(80) NOT NULL,
    status          VARCHAR(20) NOT NULL
                    CHECK (status IN ('RUNNING', 'SUCCEEDED', 'FAILED')),
    rows_affected   BIGINT NOT NULL DEFAULT 0 CHECK (rows_affected >= 0),
    duration_ms     NUMERIC(12, 2) NOT NULL DEFAULT 0 CHECK (duration_ms >= 0),
    notes           TEXT,
    started_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    completed_at    TIMESTAMPTZ
);

CREATE INDEX idx_pipeline_run_log_batch
    ON dw_audit.pipeline_run_log (batch_id, layer_name, started_at DESC);

-- ----------------------------------------------------------------------------
-- 2. DW_AUDIT: DATA QUALITY & SET-OPERATOR RECONCILIATION LOG
-- ----------------------------------------------------------------------------
CREATE TABLE dw_audit.dq_reconciliation_log (
    dq_id           BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id        INT NOT NULL CHECK (batch_id > 0),
    check_name      VARCHAR(100) NOT NULL,
    check_category  VARCHAR(40) NOT NULL
                    CHECK (check_category IN ('RECONCILIATION', 'GRAIN', 'SCD2_INVARIANT', 'COMPLETENESS', 'REFERENTIAL')),
    expected_value  TEXT NOT NULL,
    actual_value    TEXT NOT NULL,
    passed          BOOLEAN NOT NULL,
    details         TEXT,
    checked_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_dq_log_batch_status
    ON dw_audit.dq_reconciliation_log (batch_id, passed);

-- ----------------------------------------------------------------------------
-- 3. DW_AUDIT: MATERIALIZED VIEW REFRESH TELEMETRY
-- ----------------------------------------------------------------------------
CREATE TABLE dw_audit.matview_refresh_log (
    refresh_id      BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    matview_name    TEXT NOT NULL,
    refresh_mode    VARCHAR(20) NOT NULL CHECK (refresh_mode IN ('FULL', 'CONCURRENT')),
    duration_ms     NUMERIC(10, 2) NOT NULL CHECK (duration_ms >= 0),
    row_count       BIGINT NOT NULL CHECK (row_count >= 0),
    refreshed_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 4. DW_AUDIT: BEFORE/AFTER QUERY OPTIMIZATION SCORECARD (WEEK 5 PATTERN)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_audit.optimization_scorecard (
    query_id                INT PRIMARY KEY CHECK (query_id > 0),
    query_name              VARCHAR(100) NOT NULL,
    anti_pattern_category   VARCHAR(80) NOT NULL,
    baseline_latency_ms     NUMERIC(10, 3) NOT NULL CHECK (baseline_latency_ms >= 0),
    optimized_latency_ms    NUMERIC(10, 3) NOT NULL CHECK (optimized_latency_ms >= 0),
    speedup_factor          NUMERIC(10, 2) GENERATED ALWAYS AS (
                                ROUND(baseline_latency_ms / NULLIF(optimized_latency_ms, 0), 2)
                            ) STORED,
    baseline_buffers        BIGINT NOT NULL CHECK (baseline_buffers >= 0),
    optimized_buffers       BIGINT NOT NULL CHECK (optimized_buffers >= 0),
    buffer_reduction_pct    NUMERIC(6, 2) GENERATED ALWAYS AS (
                                ROUND(((baseline_buffers - optimized_buffers)::NUMERIC / NULLIF(baseline_buffers, 0)) * 100, 2)
                            ) STORED,
    baseline_plan_summary   TEXT NOT NULL,
    optimized_plan_summary  TEXT NOT NULL,
    recorded_at             TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 5. DW_TX: CONCURRENT ETL JOB QUEUE (WEEK 6 `FOR UPDATE SKIP LOCKED` PATTERN)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_tx.tx_etl_queue (
    task_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id        INT NOT NULL CHECK (batch_id > 0),
    task_name       VARCHAR(80) NOT NULL,
    payload         JSONB NOT NULL DEFAULT '{}'::jsonb,
    status          VARCHAR(20) NOT NULL DEFAULT 'PENDING'
                    CHECK (status IN ('PENDING', 'PROCESSING', 'DONE', 'FAILED')),
    worker_id       VARCHAR(60),
    attempts        INT NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    claimed_at      TIMESTAMPTZ,
    completed_at    TIMESTAMPTZ
);

CREATE INDEX idx_tx_etl_queue_pending
    ON dw_tx.tx_etl_queue (batch_id, task_id)
    WHERE status = 'PENDING';
