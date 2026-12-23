-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 05_indexes_statistics_and_optimization.sql
-- Topic: Storage, Specialized Indexing, Extended Statistics & Query Benchmarks
-- ============================================================================
-- Prerequisites: Run `00` through `04` first.
-- Note: Must run outside an outer multi-statement transaction block because
--       `VACUUM ANALYZE` cannot execute inside a transaction block.
--
-- Engineering Concepts Applied:
--   - Mandatory child Foreign Key B-Tree indexes (Week 4 & Week 7)
--   - Composite B-Tree (Equality before Range) & Covering (`INCLUDE`) indexes
--     enabling Index-Only Scans (Week 4)
--   - Hash index (`USING hash`) for high-cardinality equality lookups (Week 4)
--   - Partial indexes (`WHERE is_delivered = FALSE`, `WHERE is_current = TRUE`)
--   - Expression / Functional index (`LOWER(email_normalized)`)
--   - `BRIN` on chronological event timestamps & `GIN` on JSONB metadata
--   - `CREATE STATISTICS` multivariate extended statistics (Week 5)
--   - Real `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` benchmark helper + 6
--     Before/After optimization comparisons recorded in `dw_audit.optimization_scorecard`
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. SPECIALIZED WAREHOUSE INDEXES (`dw_mart`)
-- ----------------------------------------------------------------------------

-- Mandatory FK indexes on partitioned Transaction Fact (`fact_sales_order_lines`)
-- (PostgreSQL automatically propagates indexes to all existing & future partitions!)
CREATE INDEX IF NOT EXISTS idx_fact_sales_customer_sk
    ON dw_mart.fact_sales_order_lines (customer_sk);

-- Composite Equality-before-Range B-Tree for filtered status/time reporting
CREATE INDEX IF NOT EXISTS idx_fact_sales_status_date
    ON dw_mart.fact_sales_order_lines (order_status, order_date_fk);

-- Covering (`INCLUDE`) Index enabling Index-Only Scans on product revenue rollups
CREATE INDEX IF NOT EXISTS idx_fact_sales_product_covering
    ON dw_mart.fact_sales_order_lines (product_sk, order_date_fk)
    INCLUDE (net_sales_amount, gross_margin_amount, quantity);

-- Hash index for high-cardinality equality-only lookup on order_number (on non-partitioned fulfillment table)
CREATE INDEX IF NOT EXISTS idx_fact_fulfillment_order_num_hash
    ON dw_mart.fact_order_fulfillment USING hash (order_number);

-- Child FK indexes on Accumulating Snapshot (`fact_order_fulfillment`)
CREATE INDEX IF NOT EXISTS idx_fact_fulfillment_customer_sk
    ON dw_mart.fact_order_fulfillment (customer_sk);
CREATE INDEX IF NOT EXISTS idx_fact_fulfillment_warehouse_sk
    ON dw_mart.fact_order_fulfillment (warehouse_sk);

-- Partial Index targeting only open/undelivered fulfillment pipelines
CREATE INDEX IF NOT EXISTS idx_fact_fulfillment_open_sla
    ON dw_mart.fact_order_fulfillment (order_date_fk, warehouse_sk)
    WHERE is_delivered = FALSE;

-- Expression + Partial Indexes on SCD2 Dimensions
CREATE INDEX IF NOT EXISTS idx_dim_cust_email_lower
    ON dw_mart.dim_customer_scd2 (LOWER(email_normalized))
    WHERE is_current = TRUE;

CREATE INDEX IF NOT EXISTS idx_dim_cust_country_status_active
    ON dw_mart.dim_customer_scd2 (country, customer_status)
    WHERE is_current = TRUE;

CREATE INDEX IF NOT EXISTS idx_dim_prod_root_cat_active
    ON dw_mart.dim_product_scd2 (root_category_name, product_status)
    WHERE is_current = TRUE;

-- Factless Event Fact: FK, BRIN timestamp & GIN JSONB indexes
CREATE INDEX IF NOT EXISTS idx_fact_events_customer_sk
    ON dw_mart.fact_customer_events (customer_sk, event_date_fk);

CREATE INDEX IF NOT EXISTS idx_fact_events_brin_ts
    ON dw_mart.fact_customer_events USING brin (event_timestamp);

CREATE INDEX IF NOT EXISTS idx_fact_events_gin_meta
    ON dw_mart.fact_customer_events USING gin (metadata_jsonb);

-- ----------------------------------------------------------------------------
-- 2. MULTIVARIATE EXTENDED STATISTICS (`CREATE STATISTICS` - WEEK 5)
-- ----------------------------------------------------------------------------
-- Fixes optimizer independence assumptions across correlated columns
CREATE STATISTICS IF NOT EXISTS dw_mart.stat_cust_country_status (dependencies, ndistinct, mcv)
    ON country, customer_status FROM dw_mart.dim_customer_scd2;

CREATE STATISTICS IF NOT EXISTS dw_mart.stat_fulfillment_delivery_delay (dependencies, ndistinct, mcv)
    ON is_delivered, is_delayed FROM dw_mart.fact_order_fulfillment;

CREATE STATISTICS IF NOT EXISTS dw_mart.stat_events_platform_device (dependencies, ndistinct, mcv)
    ON platform, device_type FROM dw_mart.fact_customer_events;

-- ----------------------------------------------------------------------------
-- 3. VACUUM ANALYZE (REFRESH PG_STATS + VISIBILITY MAP FOR INDEX-ONLY SCANS)
-- ----------------------------------------------------------------------------
VACUUM ANALYZE dw_mart.dim_date;
VACUUM ANALYZE dw_mart.dim_warehouse;
VACUUM ANALYZE dw_mart.dim_customer_scd2;
VACUUM ANALYZE dw_mart.dim_product_scd2;
VACUUM ANALYZE dw_mart.fact_sales_order_lines;
VACUUM ANALYZE dw_mart.fact_order_fulfillment;
VACUUM ANALYZE dw_mart.fact_daily_category_snapshot;
VACUUM ANALYZE dw_mart.fact_customer_events;

-- ----------------------------------------------------------------------------
-- 4. LIVE `EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)` BENCHMARK ENGINE
-- ----------------------------------------------------------------------------
-- Measures real execution time and buffer touches (shared hit + shared read)
-- directly from PostgreSQL's planner/executor and saves results to `dw_audit`.
CREATE OR REPLACE FUNCTION dw_audit.fn_measure_query_explain(p_sql TEXT)
RETURNS TABLE (
    exec_time_ms NUMERIC,
    total_buffers BIGINT,
    top_node_type TEXT
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_plan JSON;
BEGIN
    EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) ' || p_sql INTO v_plan;
    RETURN QUERY
    SELECT
        ROUND(((v_plan -> 0 ->> 'Execution Time')::NUMERIC), 3),
        COALESCE((v_plan -> 0 -> 'Plan' ->> 'Shared Hit Blocks')::BIGINT, 0)
            + COALESCE((v_plan -> 0 -> 'Plan' ->> 'Shared Read Blocks')::BIGINT, 0),
        (v_plan -> 0 -> 'Plan' ->> 'Node Type')::TEXT;
END;
$$;

CREATE OR REPLACE PROCEDURE dw_audit.sp_run_optimization_benchmarks()
LANGUAGE plpgsql
AS $$
DECLARE
    v_b_ms  NUMERIC; v_b_buf BIGINT; v_b_node TEXT;
    v_o_ms  NUMERIC; v_o_buf BIGINT; v_o_node TEXT;
BEGIN
    -- Q1: Non-Sargable Timestamp Function vs Partition-Pruning Sargable Range
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT COUNT(*), SUM(net_sales_amount)
        FROM dw_mart.fact_sales_order_lines
        WHERE TO_CHAR(order_timestamp AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM') = '2026-03'
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT COUNT(*), SUM(net_sales_amount)
        FROM dw_mart.fact_sales_order_lines
        WHERE order_date_fk BETWEEN 20260301 AND 20260331
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        1, 'Partitioned Date Slicing (March 2026)', 'Non-Sargable Predicate Preventing Partition Pruning',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        'Scanned all partitions (' || v_b_node || ')',
        'Pruned to single 2026_h1 partition (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();

    -- Q2: Heap Fetch Scan vs Covering Index-Only Scan on Product Sales Slice
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT product_sk, SUM(net_sales_amount), SUM(gross_margin_amount), SUM(quantity)
        FROM dw_mart.fact_sales_order_lines
        WHERE product_sk + 0 = 15
        GROUP BY product_sk
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT product_sk, SUM(net_sales_amount), SUM(gross_margin_amount), SUM(quantity)
        FROM dw_mart.fact_sales_order_lines
        WHERE product_sk = 15
        GROUP BY product_sk
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        2, 'Product Margin Aggregation (Index-Only Scan)', 'Arithmetic Wrap Defeating Covering Index',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        'Full partition scan (' || v_b_node || ')',
        'Covering INCLUDE Index-Only Scan (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();

    -- Q3: Correlated Scalar Subquery (N+1) vs Pre-Aggregated Hash Join
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT
            c.customer_sk,
            c.customer_code,
            (SELECT COALESCE(SUM(f.net_sales_amount), 0)
             FROM dw_mart.fact_sales_order_lines f
             WHERE f.customer_sk = c.customer_sk
               AND f.order_status NOT IN ('cancelled', 'refunded')) AS total_spend
        FROM dw_mart.dim_customer_scd2 c
        WHERE c.is_current = TRUE AND c.customer_sk > 0
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        WITH spend AS (
            SELECT customer_sk, SUM(net_sales_amount) AS total_spend
            FROM dw_mart.fact_sales_order_lines
            WHERE order_status NOT IN ('cancelled', 'refunded')
            GROUP BY customer_sk
        )
        SELECT c.customer_sk, c.customer_code, COALESCE(s.total_spend, 0) AS total_spend
        FROM dw_mart.dim_customer_scd2 c
        LEFT JOIN spend s ON c.customer_sk = s.customer_sk
        WHERE c.is_current = TRUE AND c.customer_sk > 0
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        3, 'Customer Lifetime Spend Rollup', 'Correlated Scalar Subquery (N+1 SubPlan)',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        '500 repeated SubPlan probes (' || v_b_node || ')',
        'Single-pass Hash Aggregate + Hash Left Join (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();

    -- Q4: NOT IN Anti-Pattern vs NULL-Safe NOT EXISTS Hash Anti-Join
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT c.customer_sk, c.customer_code
        FROM dw_mart.dim_customer_scd2 c
        WHERE c.is_current = TRUE
          AND c.customer_sk > 0
          AND c.customer_sk NOT IN (
              SELECT f.customer_sk
              FROM dw_mart.fact_sales_order_lines f
              WHERE f.order_date_fk >= 20260701
          )
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT c.customer_sk, c.customer_code
        FROM dw_mart.dim_customer_scd2 c
        WHERE c.is_current = TRUE
          AND c.customer_sk > 0
          AND NOT EXISTS (
              SELECT 1
              FROM dw_mart.fact_sales_order_lines f
              WHERE f.customer_sk = c.customer_sk
                AND f.order_date_fk >= 20260701
          )
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        4, 'Inactive Customer Cohort Identification', 'NOT IN Anti-Pattern vs Hash Anti Join',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        'Hashed SubPlan NOT IN (' || v_b_node || ')',
        'NULL-safe Anti-Join with partition pruning (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();

    -- Q5: Deep OFFSET Pagination vs Keyset Seek Pagination
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT sales_order_line_sk, order_date_fk, net_sales_amount
        FROM dw_mart.fact_sales_order_lines
        ORDER BY order_date_fk DESC, sales_order_line_sk DESC
        OFFSET 25000 LIMIT 25
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT sales_order_line_sk, order_date_fk, net_sales_amount
        FROM dw_mart.fact_sales_order_lines
        WHERE order_date_fk < 20250401
        ORDER BY order_date_fk DESC, sales_order_line_sk DESC
        LIMIT 25
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        5, 'Deep Fact Line Pagination (Page 1000)', 'OFFSET Discard Sort vs Keyset Partition Seek',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        'Sorted & discarded 25,000 rows (' || v_b_node || ')',
        'Keyset range pruned to early partition + Top-N (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();

    -- Q6: JSONB Text Extraction Scan vs GIN Containment Index (`@>`)
    SELECT exec_time_ms, total_buffers, top_node_type INTO v_b_ms, v_b_buf, v_b_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT COUNT(*)
        FROM dw_mart.fact_customer_events
        WHERE metadata_jsonb ->> 'source' = 'campaign_cdc'
    $q$);

    SELECT exec_time_ms, total_buffers, top_node_type INTO v_o_ms, v_o_buf, v_o_node
    FROM dw_audit.fn_measure_query_explain($q$
        SELECT COUNT(*)
        FROM dw_mart.fact_customer_events
        WHERE metadata_jsonb @> '{"source": "campaign_cdc"}'::jsonb
    $q$);

    INSERT INTO dw_audit.optimization_scorecard (
        query_id, query_name, anti_pattern_category,
        baseline_latency_ms, optimized_latency_ms,
        baseline_buffers, optimized_buffers,
        baseline_plan_summary, optimized_plan_summary
    ) VALUES (
        6, 'JSONB Event Source Attribution Filter', 'Text Operator (->>) Defeating GIN Index',
        v_b_ms, v_o_ms, v_b_buf, v_o_buf,
        'Seq Scan extracting ->> across 20k rows (' || v_b_node || ')',
        'GIN @> containment index probe (' || v_o_node || ')'
    )
    ON CONFLICT (query_id) DO UPDATE SET
        baseline_latency_ms = EXCLUDED.baseline_latency_ms,
        optimized_latency_ms = EXCLUDED.optimized_latency_ms,
        baseline_buffers = EXCLUDED.baseline_buffers,
        optimized_buffers = EXCLUDED.optimized_buffers,
        baseline_plan_summary = EXCLUDED.baseline_plan_summary,
        optimized_plan_summary = EXCLUDED.optimized_plan_summary,
        recorded_at = NOW();
END;
$$;

CALL dw_audit.sp_run_optimization_benchmarks();

SELECT
    query_id,
    query_name,
    baseline_latency_ms,
    optimized_latency_ms,
    speedup_factor,
    baseline_buffers,
    optimized_buffers,
    buffer_reduction_pct
FROM dw_audit.optimization_scorecard
ORDER BY query_id;
