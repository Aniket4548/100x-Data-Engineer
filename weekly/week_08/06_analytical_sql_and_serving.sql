-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 06_analytical_sql_and_serving.sql
-- Topic: Analytical SQL Layer — Governed Views, Concurrent MatViews, DQ & KPIs
-- ============================================================================
-- Prerequisites: Run `00` through `05` first.
--
-- Engineering Concepts Applied:
--   - Pure `IMMUTABLE` SQL helper functions for consistent KPI ratios (Week 7)
--   - `security_invoker = true, security_barrier = true` views (Week 7)
--   - `CONCURRENTLY`-refreshable Materialized Views + telemetry logging (Week 7)
--   - Set-operator (`EXCEPT`) automated source-to-target reconciliation (Week 2)
--   - Complete Week 1–3 Analytical SQL Pack:
--       * `ROW_NUMBER`, `RANK`, `DENSE_RANK`, `NTILE`, `PERCENT_RANK`, `CUME_DIST`
--       * `LAG`, `LEAD`, `FIRST_VALUE`, `LAST_VALUE` (explicit `ROWS` frame), `NTH_VALUE`
--       * Gaps-and-Islands streaks, `ROLLUP`, semi-additive snapshot rules,
--         `JSONB` funnel attribution, and SCD2 point-in-time vs Type 1 comparison
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. PURE ANALYTICAL FUNCTIONS (`IMMUTABLE`)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION dw_analytics.fn_safe_margin_pct(
    p_gross_margin NUMERIC,
    p_net_revenue NUMERIC
)
RETURNS NUMERIC
LANGUAGE SQL
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT ROUND((p_gross_margin / NULLIF(p_net_revenue, 0)) * 100.0, 2);
$$;

CREATE OR REPLACE FUNCTION dw_analytics.fn_rfm_segment(
    p_recency_decile INT,
    p_frequency_decile INT,
    p_monetary_decile INT
)
RETURNS VARCHAR
LANGUAGE SQL
IMMUTABLE
PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN p_recency_decile >= 8 AND p_frequency_decile >= 8 AND p_monetary_decile >= 8 THEN 'CHAMPIONS'
        WHEN p_frequency_decile >= 7 AND p_monetary_decile >= 7 THEN 'LOYAL_HIGH_VALUE'
        WHEN p_recency_decile >= 7 AND p_frequency_decile <= 4 THEN 'RECENT_PROMISING'
        WHEN p_recency_decile <= 3 AND p_monetary_decile >= 7 THEN 'AT_RISK_WHALES'
        WHEN p_recency_decile <= 3 THEN 'DORMANT'
        ELSE 'CORE_REGULAR'
    END;
$$;

-- ----------------------------------------------------------------------------
-- 2. GOVERNED ANALYTICAL VIEWS (`security_invoker = true`, `security_barrier = true`)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW dw_analytics.v_exec_kpi_summary
WITH (security_invoker = true, security_barrier = true) AS
SELECT
    COUNT(DISTINCT f.order_id)                                           AS recognized_orders,
    COUNT(DISTINCT f.customer_sk)                                        AS ordering_customer_versions,
    SUM(f.quantity)                                                      AS total_units_sold,
    ROUND(SUM(f.line_gross_amount), 2)                                   AS gross_revenue,
    ROUND(SUM(f.line_discount_amount), 2)                                AS total_discounts,
    ROUND(SUM(f.net_sales_amount), 2)                                    AS net_revenue,
    ROUND(SUM(f.cost_amount), 2)                                         AS total_cogs,
    ROUND(SUM(f.gross_margin_amount), 2)                                 AS gross_margin,
    dw_analytics.fn_safe_margin_pct(
        SUM(f.gross_margin_amount),
        SUM(f.net_sales_amount)
    )                                                                    AS gross_margin_pct,
    ROUND(SUM(f.allocated_tax_amount + f.allocated_shipping_amount), 2)  AS tax_and_shipping_collected
FROM dw_mart.fact_sales_order_lines f
WHERE f.order_status NOT IN ('cancelled', 'refunded');

CREATE OR REPLACE VIEW dw_analytics.v_customer_360_scd2
WITH (security_invoker = true, security_barrier = true) AS
WITH customer_versions AS (
    SELECT
        customer_id,
        COUNT(*) AS scd2_version_count,
        MIN(effective_from) AS first_seen_at
    FROM dw_mart.dim_customer_scd2
    WHERE customer_sk > 0
    GROUP BY customer_id
),
order_stats AS (
    SELECT
        c.customer_id,
        COUNT(DISTINCT f.order_id) AS lifetime_orders,
        COALESCE(SUM(f.net_sales_amount) FILTER (WHERE f.order_status NOT IN ('cancelled', 'refunded')), 0.00) AS recognized_spend,
        COALESCE(SUM(f.gross_margin_amount) FILTER (WHERE f.order_status NOT IN ('cancelled', 'refunded')), 0.00) AS lifetime_margin,
        MAX(f.order_timestamp) AS latest_order_at,
        MIN(f.order_timestamp) AS first_order_at
    FROM dw_mart.fact_sales_order_lines f
    JOIN dw_mart.dim_customer_scd2 c ON f.customer_sk = c.customer_sk
    GROUP BY c.customer_id
)
SELECT
    cur.customer_sk AS current_customer_sk,
    cur.customer_id,
    cur.customer_code,
    cur.full_name,
    -- PII masking in analytical view
    REGEXP_REPLACE(cur.email_normalized, '(^.).*(@.*$)', '\1***\2') AS masked_email,
    cur.customer_status,
    cur.country,
    cur.city,
    cur.signup_date,
    cv.scd2_version_count,
    COALESCE(os.lifetime_orders, 0)         AS lifetime_orders,
    COALESCE(os.recognized_spend, 0.00)     AS recognized_spend,
    COALESCE(os.lifetime_margin, 0.00)      AS lifetime_margin,
    dw_analytics.fn_safe_margin_pct(
        COALESCE(os.lifetime_margin, 0.00),
        COALESCE(os.recognized_spend, 0.00)
    )                                       AS customer_margin_pct,
    os.first_order_at,
    os.latest_order_at
FROM dw_mart.dim_customer_scd2 cur
JOIN customer_versions cv ON cur.customer_id = cv.customer_id
LEFT JOIN order_stats os ON cur.customer_id = os.customer_id
WHERE cur.is_current = TRUE
  AND cur.customer_sk > 0;

CREATE OR REPLACE VIEW dw_analytics.v_category_hierarchy_rollup
WITH (security_invoker = true, security_barrier = true) AS
SELECT
    p.root_category_name,
    p.category_path,
    COUNT(DISTINCT f.order_id)                              AS total_orders,
    SUM(f.quantity)                                         AS total_units_sold,
    ROUND(SUM(f.net_sales_amount), 2)                       AS net_revenue,
    ROUND(SUM(f.gross_margin_amount), 2)                    AS gross_margin,
    dw_analytics.fn_safe_margin_pct(
        SUM(f.gross_margin_amount),
        SUM(f.net_sales_amount)
    )                                                       AS realized_margin_pct,
    COALESCE(MAX(t.target_margin_pct), 25.00)               AS target_margin_pct
FROM dw_mart.fact_sales_order_lines f
JOIN dw_mart.dim_product_scd2 p ON f.product_sk = p.product_sk
LEFT JOIN dw_mart.dim_category_targets t
    ON p.root_category_name = t.root_category_name
   AND t.country IS NULL
WHERE f.order_status NOT IN ('cancelled', 'refunded')
GROUP BY p.root_category_name, p.category_path;

-- ----------------------------------------------------------------------------
-- 3. CONCURRENTLY-REFRESHABLE MATERIALIZED VIEWS + REFRESH TELEMETRY
-- ----------------------------------------------------------------------------
CREATE MATERIALIZED VIEW dw_analytics.mv_monthly_category_performance AS
SELECT
    d.year_month,
    d.year,
    d.quarter_name,
    p.root_category_name,
    COUNT(DISTINCT f.order_id)                                  AS order_count,
    COUNT(DISTINCT f.customer_sk)                               AS active_customer_versions,
    SUM(f.quantity)                                             AS units_sold,
    ROUND(SUM(f.net_sales_amount), 2)                           AS net_revenue,
    ROUND(SUM(f.gross_margin_amount), 2)                        AS gross_margin,
    dw_analytics.fn_safe_margin_pct(
        SUM(f.gross_margin_amount),
        SUM(f.net_sales_amount)
    )                                                           AS margin_pct
FROM dw_mart.fact_sales_order_lines f
JOIN dw_mart.dim_date d         ON f.order_date_fk = d.date_key
JOIN dw_mart.dim_product_scd2 p ON f.product_sk = p.product_sk
WHERE f.order_status NOT IN ('cancelled', 'refunded')
GROUP BY d.year_month, d.year, d.quarter_name, p.root_category_name;

CREATE UNIQUE INDEX uq_mv_monthly_cat_perf
    ON dw_analytics.mv_monthly_category_performance (year_month, root_category_name);

CREATE MATERIALIZED VIEW dw_analytics.mv_customer_rfm_deciles AS
WITH customer_base AS (
    SELECT
        c.customer_id,
        MAX(c.customer_code) FILTER (WHERE c.is_current)        AS customer_code,
        MAX(c.country) FILTER (WHERE c.is_current)              AS current_country,
        COUNT(DISTINCT f.order_id)                              AS frequency_orders,
        COALESCE(SUM(f.net_sales_amount), 0.00)                 AS monetary_net_spend,
        EXTRACT(DAY FROM ('2026-08-10 00:00:00+05:30'::timestamptz - MAX(f.order_timestamp)))::INT AS recency_days
    FROM dw_mart.dim_customer_scd2 c
    JOIN dw_mart.fact_sales_order_lines f ON c.customer_sk = f.customer_sk
    WHERE c.customer_sk > 0
      AND f.order_status NOT IN ('cancelled', 'refunded')
    GROUP BY c.customer_id
),
scored AS (
    SELECT
        cb.*,
        NTILE(10) OVER (ORDER BY cb.recency_days DESC)        AS recency_decile,
        NTILE(10) OVER (ORDER BY cb.frequency_orders ASC)     AS frequency_decile,
        NTILE(10) OVER (ORDER BY cb.monetary_net_spend ASC)   AS monetary_decile,
        ROUND(PERCENT_RANK() OVER (ORDER BY cb.monetary_net_spend ASC)::NUMERIC, 4) AS spend_pct_rank,
        ROUND(CUME_DIST() OVER (ORDER BY cb.monetary_net_spend ASC)::NUMERIC, 4)    AS spend_cume_dist
    FROM customer_base cb
)
SELECT
    customer_id,
    customer_code,
    current_country,
    recency_days,
    frequency_orders,
    monetary_net_spend,
    recency_decile,
    frequency_decile,
    monetary_decile,
    spend_pct_rank,
    spend_cume_dist,
    dw_analytics.fn_rfm_segment(recency_decile, frequency_decile, monetary_decile) AS rfm_segment
FROM scored;

CREATE UNIQUE INDEX uq_mv_customer_rfm
    ON dw_analytics.mv_customer_rfm_deciles (customer_id);

CREATE OR REPLACE PROCEDURE dw_analytics.sp_refresh_dw_marts(p_concurrent BOOLEAN DEFAULT TRUE)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0    TIMESTAMPTZ;
    v_cnt   BIGINT;
BEGIN
    v_t0 := clock_timestamp();
    IF p_concurrent THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY dw_analytics.mv_monthly_category_performance;
    ELSE
        REFRESH MATERIALIZED VIEW dw_analytics.mv_monthly_category_performance;
    END IF;
    SELECT COUNT(*) INTO v_cnt FROM dw_analytics.mv_monthly_category_performance;
    INSERT INTO dw_audit.matview_refresh_log (matview_name, refresh_mode, duration_ms, row_count)
    VALUES (
        'dw_analytics.mv_monthly_category_performance',
        CASE WHEN p_concurrent THEN 'CONCURRENT' ELSE 'FULL' END,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        v_cnt
    );

    v_t0 := clock_timestamp();
    IF p_concurrent THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY dw_analytics.mv_customer_rfm_deciles;
    ELSE
        REFRESH MATERIALIZED VIEW dw_analytics.mv_customer_rfm_deciles;
    END IF;
    SELECT COUNT(*) INTO v_cnt FROM dw_analytics.mv_customer_rfm_deciles;
    INSERT INTO dw_audit.matview_refresh_log (matview_name, refresh_mode, duration_ms, row_count)
    VALUES (
        'dw_analytics.mv_customer_rfm_deciles',
        CASE WHEN p_concurrent THEN 'CONCURRENT' ELSE 'FULL' END,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        v_cnt
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. AUTOMATED SET-OPERATOR (`EXCEPT`) & INVARIANT RECONCILIATION
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE dw_audit.sp_run_dq_reconciliation(p_batch_id INT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0            TIMESTAMPTZ := clock_timestamp();
    v_diff_cnt      BIGINT;
    v_raw_sum       NUMERIC(18, 2);
    v_mart_sum      NUMERIC(18, 2);
    v_bad_scd2_cur  BIGINT;
    v_gap_scd2      BIGINT;
    v_orphan_sales  BIGINT;
    v_dup_grain     BIGINT;
BEGIN
    DELETE FROM dw_audit.dq_reconciliation_log WHERE batch_id = p_batch_id;

    -- Check 1: Symmetric EXCEPT reconciliation on order line items (raw vs mart)
    WITH sym_diff AS (
        (
            SELECT order_item_id, line_total
            FROM dw_stg.v_stg_order_items_latest
            EXCEPT
            SELECT order_item_id, net_sales_amount
            FROM dw_mart.fact_sales_order_lines
        )
        UNION ALL
        (
            SELECT order_item_id, net_sales_amount
            FROM dw_mart.fact_sales_order_lines
            EXCEPT
            SELECT order_item_id, line_total
            FROM dw_stg.v_stg_order_items_latest
        )
    )
    SELECT COUNT(*) INTO v_diff_cnt FROM sym_diff;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'except_order_items_parity', 'RECONCILIATION', '0', v_diff_cnt::TEXT, v_diff_cnt = 0, 'Symmetric EXCEPT between v_stg_order_items_latest and fact_sales_order_lines');

    -- Check 2: Symmetric EXCEPT reconciliation on order headers (raw vs fulfillment)
    WITH latest_raw_orders AS (
        SELECT order_id, total_amount
        FROM (
            SELECT order_id, total_amount, ROW_NUMBER() OVER (PARTITION BY order_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
            FROM dw_raw.raw_orders
        ) t
        WHERE rn = 1
    ),
    sym_diff AS (
        (SELECT order_id, total_amount FROM latest_raw_orders EXCEPT SELECT order_id, total_amount FROM dw_mart.fact_order_fulfillment)
        UNION ALL
        (SELECT order_id, total_amount FROM dw_mart.fact_order_fulfillment EXCEPT SELECT order_id, total_amount FROM latest_raw_orders)
    )
    SELECT COUNT(*) INTO v_diff_cnt FROM sym_diff;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'except_orders_fulfillment_parity', 'RECONCILIATION', '0', v_diff_cnt::TEXT, v_diff_cnt = 0, 'Symmetric EXCEPT between latest raw_orders and fact_order_fulfillment');

    -- Check 3: Net sales revenue sum parity
    SELECT ROUND(COALESCE(SUM(line_total), 0), 2) INTO v_raw_sum FROM dw_stg.v_stg_order_items_latest;
    SELECT ROUND(COALESCE(SUM(net_sales_amount), 0), 2) INTO v_mart_sum FROM dw_mart.fact_sales_order_lines;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'net_revenue_sum_parity', 'RECONCILIATION', v_raw_sum::TEXT, v_mart_sum::TEXT, v_raw_sum = v_mart_sum, 'Total net sales parity across Raw and Mart');

    -- Check 4: SCD2 single-current-row + timeline gap continuity check via LAG()
    SELECT COUNT(*) INTO v_bad_scd2_cur
    FROM (
        SELECT customer_id FROM dw_mart.dim_customer_scd2 WHERE customer_sk > 0 GROUP BY customer_id HAVING COUNT(*) FILTER (WHERE is_current) <> 1
        UNION ALL
        SELECT product_id  FROM dw_mart.dim_product_scd2  WHERE product_sk  > 0 GROUP BY product_id  HAVING COUNT(*) FILTER (WHERE is_current) <> 1
    ) bad;

    WITH scd2_gaps AS (
        SELECT customer_id, effective_from, LAG(effective_to) OVER (PARTITION BY customer_id ORDER BY version_number) AS prev_to
        FROM dw_mart.dim_customer_scd2 WHERE customer_sk > 0
        UNION ALL
        SELECT product_id, effective_from, LAG(effective_to) OVER (PARTITION BY product_id ORDER BY version_number) AS prev_to
        FROM dw_mart.dim_product_scd2 WHERE product_sk > 0
    )
    SELECT COUNT(*) INTO v_gap_scd2 FROM scd2_gaps WHERE prev_to IS NOT NULL AND effective_from <> prev_to;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'scd2_single_current_and_gapless_timeline', 'SCD2_INVARIANT', '0/0', v_bad_scd2_cur || '/' || v_gap_scd2, (v_bad_scd2_cur = 0 AND v_gap_scd2 = 0), 'Every entity has exactly 1 current row and continuous LAG(effective_to) transitions');

    -- Check 5: Zero unresolved customer/product/date SKs on valid sales lines
    SELECT COUNT(*) INTO v_orphan_sales
    FROM dw_mart.fact_sales_order_lines
    WHERE order_date_fk <= 0 OR customer_sk <= 0 OR product_sk <= 0;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'zero_orphan_fact_dimension_keys', 'REFERENTIAL', '0', v_orphan_sales::TEXT, v_orphan_sales = 0, 'Every order line resolved to valid date, SCD2 customer, and SCD2 product SK');

    -- Check 6: Fact table grain uniqueness check
    SELECT
        (SELECT COUNT(*) - COUNT(DISTINCT order_item_id) FROM dw_mart.fact_sales_order_lines)
      + (SELECT COUNT(*) - COUNT(DISTINCT order_id)      FROM dw_mart.fact_order_fulfillment)
    INTO v_dup_grain;

    INSERT INTO dw_audit.dq_reconciliation_log (batch_id, check_name, check_category, expected_value, actual_value, passed, details)
    VALUES (p_batch_id, 'fact_grain_uniqueness', 'GRAIN', '0', v_dup_grain::TEXT, v_dup_grain = 0, 'Strict 1 row per order_item_id and 1 row per order_id');

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (p_batch_id, 'DQ', 'sp_run_dq_reconciliation', 'SUCCEEDED', 6, ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2), 'Executed 6 automated DQ checks', v_t0, clock_timestamp());
END;
$$;

-- Run initial concurrent MatView refresh & DQ reconciliation for Batch 1
CALL dw_analytics.sp_refresh_dw_marts(TRUE);
CALL dw_audit.sp_run_dq_reconciliation(1);

-- ----------------------------------------------------------------------------
-- 5. ANALYTICAL SQL QUERY PACK (WEEK 1–3 COMPREHENSIVE SHOWCASE)
-- ----------------------------------------------------------------------------

-- A1: Monthly Revenue, Running Total, MoM Growth (LAG) & 3-Month Moving Avg
WITH monthly AS (
    SELECT
        year_month,
        SUM(order_count)  AS orders,
        SUM(net_revenue)  AS net_revenue,
        SUM(gross_margin) AS gross_margin
    FROM dw_analytics.mv_monthly_category_performance
    GROUP BY year_month
)
SELECT
    year_month,
    orders,
    net_revenue,
    gross_margin,
    SUM(net_revenue) OVER (ORDER BY year_month ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_cumulative_revenue,
    ROUND(AVG(net_revenue) OVER (ORDER BY year_month ROWS BETWEEN 2 PRECEDING AND CURRENT ROW), 2) AS moving_avg_3m_revenue,
    LAG(net_revenue) OVER (ORDER BY year_month) AS prev_month_revenue,
    ROUND(
        ((net_revenue - LAG(net_revenue) OVER (ORDER BY year_month))
         / NULLIF(LAG(net_revenue) OVER (ORDER BY year_month), 0)) * 100.0,
        2
    ) AS mom_growth_pct
FROM monthly
ORDER BY year_month;

-- A2: Top 3 Products per Root Category (`DENSE_RANK`) + Share of Category
WITH prod_agg AS (
    SELECT
        p.root_category_name,
        p.sku,
        p.product_name,
        SUM(f.quantity) AS units_sold,
        ROUND(SUM(f.net_sales_amount), 2) AS net_revenue
    FROM dw_mart.fact_sales_order_lines f
    JOIN dw_mart.dim_product_scd2 p ON f.product_sk = p.product_sk
    WHERE f.order_status NOT IN ('cancelled', 'refunded')
    GROUP BY p.root_category_name, p.sku, p.product_name
),
ranked AS (
    SELECT
        *,
        DENSE_RANK() OVER (PARTITION BY root_category_name ORDER BY net_revenue DESC) AS category_rank,
        ROUND(
            (net_revenue / NULLIF(SUM(net_revenue) OVER (PARTITION BY root_category_name), 0)) * 100.0,
            2
        ) AS pct_of_root_category
    FROM prod_agg
)
SELECT *
FROM ranked
WHERE category_rank <= 3
ORDER BY root_category_name, category_rank;

-- A3: Customer First, 2nd & Latest Order Attribution (`FIRST_VALUE`, `NTH_VALUE`, `LAST_VALUE`)
WITH order_seq AS (
    SELECT DISTINCT
        c.customer_code,
        f.order_number,
        f.order_timestamp,
        SUM(f.net_sales_amount) OVER (PARTITION BY f.order_id) AS order_net_value
    FROM dw_mart.fact_sales_order_lines f
    JOIN dw_mart.dim_customer_scd2 c ON f.customer_sk = c.customer_sk
    WHERE f.order_status NOT IN ('cancelled', 'refunded')
)
SELECT DISTINCT
    customer_code,
    FIRST_VALUE(order_number) OVER (PARTITION BY customer_code ORDER BY order_timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS first_order_num,
    NTH_VALUE(order_number, 2) OVER (PARTITION BY customer_code ORDER BY order_timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS second_order_num,
    LAST_VALUE(order_number) OVER (PARTITION BY customer_code ORDER BY order_timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS latest_order_num,
    LAST_VALUE(order_net_value) OVER (PARTITION BY customer_code ORDER BY order_timestamp ASC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS latest_order_amount
FROM order_seq
ORDER BY customer_code
LIMIT 15;

-- A4: Consecutive Active Purchase Month Streaks (Gaps-and-Islands)
WITH cust_months AS (
    SELECT DISTINCT
        c.customer_code,
        (d.year * 12 + d.month) AS month_idx,
        d.year_month
    FROM dw_mart.fact_sales_order_lines f
    JOIN dw_mart.dim_date d ON f.order_date_fk = d.date_key
    JOIN dw_mart.dim_customer_scd2 c ON f.customer_sk = c.customer_sk
    WHERE f.order_status NOT IN ('cancelled', 'refunded')
),
islands AS (
    SELECT
        customer_code,
        year_month,
        month_idx - ROW_NUMBER() OVER (PARTITION BY customer_code ORDER BY month_idx) AS grp
    FROM cust_months
),
streaks AS (
    SELECT
        customer_code,
        MIN(year_month) AS streak_start,
        MAX(year_month) AS streak_end,
        COUNT(*)        AS consecutive_months
    FROM islands
    GROUP BY customer_code, grp
)
SELECT customer_code, streak_start, streak_end, consecutive_months
FROM streaks
ORDER BY consecutive_months DESC, customer_code
LIMIT 15;

-- A5: Hierarchy Rollup (`ROLLUP`) across Root Category & Full Category Path
SELECT
    COALESCE(root_category_name, 'ALL_CATEGORIES') AS root_category,
    COALESCE(category_path, 'SUBTOTAL')            AS category_path,
    SUM(total_orders)                              AS total_orders,
    SUM(total_units_sold)                          AS total_units_sold,
    ROUND(SUM(net_revenue), 2)                     AS net_revenue,
    dw_analytics.fn_safe_margin_pct(SUM(gross_margin), SUM(net_revenue)) AS margin_pct
FROM dw_analytics.v_category_hierarchy_rollup
GROUP BY ROLLUP (root_category_name, category_path)
ORDER BY root_category_name NULLS LAST, category_path NULLS LAST;

-- A6: Semi-Additive Periodic Snapshot Hygiene (`fact_daily_category_snapshot`)
-- Demonstrates summing backlog across categories on month-end dates (valid),
-- rather than summing backlog across calendar days (invalid!).
WITH month_ends AS (
    SELECT
        d.year_month,
        MAX(s.snapshot_date_fk) AS month_end_date_fk
    FROM dw_mart.fact_daily_category_snapshot s
    JOIN dw_mart.dim_date d ON s.snapshot_date_fk = d.date_key
    GROUP BY d.year_month
)
SELECT
    me.year_month,
    me.month_end_date_fk,
    SUM(s.open_orders_backlog_cnt)    AS month_end_open_orders,
    SUM(s.open_orders_backlog_amount) AS month_end_open_backlog_amount
FROM month_ends me
JOIN dw_mart.fact_daily_category_snapshot s
    ON me.month_end_date_fk = s.snapshot_date_fk
GROUP BY me.year_month, me.month_end_date_fk
ORDER BY me.year_month;

-- A7: Factless Event Funnel & JSONB Source Attribution
SELECT
    traffic_source,
    COUNT(*) FILTER (WHERE event_type = 'product_view')     AS product_views,
    COUNT(*) FILTER (WHERE event_type = 'add_to_cart')      AS add_to_carts,
    COUNT(*) FILTER (WHERE event_type = 'checkout_started') AS checkouts,
    COUNT(*) FILTER (WHERE event_type = 'purchase')         AS purchases,
    ROUND(
        (COUNT(*) FILTER (WHERE event_type = 'purchase')::NUMERIC
         / NULLIF(COUNT(*) FILTER (WHERE event_type = 'product_view'), 0)) * 100.0,
        2
    ) AS view_to_purchase_pct
FROM dw_mart.fact_customer_events
GROUP BY traffic_source
ORDER BY purchases DESC;
