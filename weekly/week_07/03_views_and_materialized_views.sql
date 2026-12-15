-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 3
-- File: 03_views_and_materialized_views.sql
-- Topic: Views (security_invoker, security_barrier, CHECK OPTION) & Matviews
-- ============================================================================
-- Prerequisites: Run `00`, `01`, and `02` first.
--
-- Key Concepts Covered:
--   1. Standard Views with `security_invoker = true` & `security_barrier = true`
--      (PostgreSQL 15+ security hardening for PII-masking & RLS compliance).
--   2. Updatable Views with `WITH CASCADED CHECK OPTION` (prevents out-of-scope
--      writes through filtered operational views).
--   3. Materialized Views: `WITH DATA` vs `WITH NO DATA`.
--   4. `REFRESH MATERIALIZED VIEW CONCURRENTLY` + mandatory UNIQUE INDEX.
--   5. Refresh telemetry log (`prod_audit.matview_refresh_log`).
-- ============================================================================

SET search_path TO prod_core, prod_analytics, public;

-- Helper pure masking function used by the PII-safe customer view
CREATE OR REPLACE FUNCTION prod_core.fn_mask_email(p_email TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
STRICT
PARALLEL SAFE
AS $$
    SELECT
        LEFT(SPLIT_PART(p_email, '@', 1), 2)
        || '***@'
        || SPLIT_PART(p_email, '@', 2);
$$;

-- ----------------------------------------------------------------------------
-- 1. SECURITY-HARDENED STANDARD VIEW (PII Masking + `security_invoker`)
-- ----------------------------------------------------------------------------
-- Why `security_invoker = true` (PG 15+)?
--   Historically, PostgreSQL views checked permissions as the VIEW OWNER
--   (like SECURITY DEFINER), accidentally bypassing Row-Level Security (RLS)
--   or granting access to underlying tables! Setting `security_invoker = true`
--   enforces the CALLING USER's permissions and RLS policies.
-- Why `security_barrier = true`?
--   Prevents user-supplied leaky functions (e.g., `1/(id-5)`) in outer WHERE
--   clauses from being pushed before the view's own security filter!

CREATE OR REPLACE VIEW prod_core.v_customer_public_profile
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
    customer_id,
    external_uuid,
    prod_core.fn_mask_email(email) AS masked_email,
    CASE
        WHEN phone_e164 IS NULL THEN NULL
        ELSE LEFT(phone_e164, 4) || '****' || RIGHT(phone_e164, 2)
    END AS masked_phone,
    full_name,
    country_code,
    kyc_tier,
    created_at
FROM prod_core.customers
WHERE is_active = TRUE
  AND deleted_at IS NULL;

-- ----------------------------------------------------------------------------
-- 2. UPDATABLE VIEW WITH `WITH CASCADED CHECK OPTION`
-- ----------------------------------------------------------------------------
-- Single-table views without aggregates/joins/DISTINCT are automatically
-- updatable in PostgreSQL. Adding `WITH CASCADED CHECK OPTION` ensures any
-- INSERT or UPDATE via this view MUST still satisfy the view's WHERE clause!

CREATE OR REPLACE VIEW prod_core.v_active_eu_customers
WITH (security_invoker = true)
AS
SELECT
    customer_id,
    email,
    phone_e164,
    full_name,
    country_code,
    kyc_tier
FROM prod_core.customers
WHERE country_code IN ('DE', 'FR', 'NL', 'IE', 'ES')
  AND is_active = TRUE
  AND deleted_at IS NULL
WITH CASCADED CHECK OPTION;

-- ----------------------------------------------------------------------------
-- 3. LIVE OPERATIONAL VIEW (Orders + Customer + Line-Item Summary)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW prod_analytics.v_order_fulfillment_summary
WITH (security_invoker = true)
AS
SELECT
    o.order_id,
    o.created_at AS order_created_at,
    c.full_name  AS customer_name,
    c.kyc_tier,
    w.warehouse_code,
    w.region_code,
    o.order_status,
    o.currency_code,
    o.total_cents,
    COUNT(oi.order_item_id) AS line_item_count,
    COALESCE(SUM(oi.quantity), 0) AS total_units
FROM prod_core.orders o
JOIN prod_core.customers c   ON c.customer_id = o.customer_id
JOIN prod_core.warehouses w  ON w.warehouse_id = o.warehouse_id
LEFT JOIN prod_core.order_items oi
       ON oi.order_id = o.order_id
      AND oi.order_created_at = o.created_at
GROUP BY
    o.order_id, o.created_at, c.full_name, c.kyc_tier,
    w.warehouse_code, w.region_code, o.order_status, o.currency_code, o.total_cents;

-- ----------------------------------------------------------------------------
-- 4. MATERIALIZED VIEWS (Precomputed Snapshots + Concurrent Refresh Support)
-- ----------------------------------------------------------------------------
-- Materialized View A: `WITH DATA` — Daily Regional Revenue Rollup
CREATE MATERIALIZED VIEW prod_analytics.mv_daily_revenue_by_region AS
SELECT
    DATE_TRUNC('day', o.created_at)::date AS order_day,
    w.region_code,
    o.currency_code,
    COUNT(*)                              AS total_orders,
    COUNT(*) FILTER (WHERE o.order_status IN ('PAID', 'SHIPPED', 'DELIVERED')) AS settled_orders,
    COALESCE(SUM(o.total_cents) FILTER (WHERE o.order_status IN ('PAID', 'SHIPPED', 'DELIVERED')), 0) AS settled_revenue_cents,
    ROUND(AVG(o.total_cents), 2)          AS avg_order_cents
FROM prod_core.orders o
JOIN prod_core.warehouses w ON w.warehouse_id = o.warehouse_id
GROUP BY DATE_TRUNC('day', o.created_at)::date, w.region_code, o.currency_code
WITH DATA;

-- MANDATORY for `REFRESH MATERIALIZED VIEW CONCURRENTLY`:
-- Must have at least one UNIQUE index covering non-nullable/distinct key columns
-- with NO WHERE clause and NO expression-only uniqueness mismatch.
CREATE UNIQUE INDEX uq_mv_daily_revenue
    ON prod_analytics.mv_daily_revenue_by_region (order_day, region_code, currency_code);

-- Materialized View B: `WITH NO DATA` — Product Sales Leaderboard
-- Useful when deploying DDL fast in migrations and populating asynchronously later!
CREATE MATERIALIZED VIEW prod_analytics.mv_product_sales_leaderboard AS
SELECT
    p.product_id,
    p.sku,
    p.product_name,
    p.category_code,
    p.currency_code,
    COALESCE(SUM(oi.quantity), 0) AS units_sold,
    COALESCE(SUM(oi.quantity * oi.unit_price_cents), 0) AS gross_sales_cents
FROM prod_core.products p
LEFT JOIN prod_core.order_items oi ON oi.product_id = p.product_id
GROUP BY p.product_id, p.sku, p.product_name, p.category_code, p.currency_code
WITH NO DATA;

CREATE UNIQUE INDEX uq_mv_product_leaderboard
    ON prod_analytics.mv_product_sales_leaderboard (product_id);

-- Initial non-concurrent population required before first CONCURRENTLY refresh
REFRESH MATERIALIZED VIEW prod_analytics.mv_product_sales_leaderboard;

-- ----------------------------------------------------------------------------
-- 5. MATERIALIZED VIEW REFRESH AUDIT TELEMETRY TABLE
-- ----------------------------------------------------------------------------
CREATE TABLE prod_audit.matview_refresh_log (
    refresh_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    matview_name   TEXT NOT NULL,
    refresh_mode   VARCHAR(20) NOT NULL CHECK (refresh_mode IN ('FULL', 'CONCURRENT')),
    duration_ms    NUMERIC(10, 2) NOT NULL,
    row_count      BIGINT NOT NULL,
    refreshed_at   TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
