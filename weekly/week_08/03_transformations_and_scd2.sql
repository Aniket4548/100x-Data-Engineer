-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 03_transformations_and_scd2.sql
-- Topic: Transformation Layer — Recursive CTEs, Window Framing, Fan-Out Safety
-- ============================================================================
-- Prerequisites: Run `00`, `01`, and `02` first.
--
-- Engineering Concepts Applied:
--   - `WITH RECURSIVE` CTE (Week 2) resolving multi-level `catalog.categories`
--   - `LEAD()` + `FIRST_VALUE()` + `LAST_VALUE(... ROWS BETWEEN ...)` (Week 1)
--     converting open-ended price rows into gapless `[from, to)` intervals
--   - `MATERIALIZED` CTE optimization control (Week 2)
--   - Header-to-line proportional allocation with `SUM() OVER` + `NULLIF` guard
--   - Pre-aggregation of 1:N payments/delivery_events preventing chasm fan-out
--   - MD5 attribute hashing for Type 2 change detection vs Type 1 overwrites
--   - `FOR UPDATE SKIP LOCKED` concurrent task queue claiming (Week 6)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. RECURSIVE CATEGORY HIERARCHY (`WITH RECURSIVE`)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW dw_tx.v_tx_category_hierarchy AS
WITH RECURSIVE cat_tree AS (
    -- Anchor: top-level root categories
    SELECT
        c.category_id,
        c.category_name,
        c.parent_category_id,
        c.category_id         AS root_category_id,
        c.category_name       AS root_category_name,
        c.category_name::TEXT AS category_path,
        1                     AS hierarchy_depth
    FROM dw_stg.v_stg_categories_latest c
    WHERE c.parent_category_id IS NULL

    UNION ALL

    -- Recursive step: attach child subcategories and extend path
    SELECT
        child.category_id,
        child.category_name,
        child.parent_category_id,
        parent.root_category_id,
        parent.root_category_name,
        parent.category_path || ' > ' || child.category_name AS category_path,
        parent.hierarchy_depth + 1                           AS hierarchy_depth
    FROM dw_stg.v_stg_categories_latest child
    JOIN cat_tree parent
        ON child.parent_category_id = parent.category_id
)
SELECT
    category_id,
    category_name,
    parent_category_id,
    root_category_id,
    root_category_name,
    category_path,
    hierarchy_depth
FROM cat_tree;

-- ----------------------------------------------------------------------------
-- 2. TEMPORAL PRICE INTERVALS (`LEAD` + `FIRST_VALUE` / `LAST_VALUE` FRAME)
-- ----------------------------------------------------------------------------
-- Converts open-ended `product_prices` rows (`effective_to IS NULL`) into
-- clean half-open intervals `[effective_from, resolved_effective_to)`.
CREATE OR REPLACE VIEW dw_tx.v_tx_product_price_windows AS
WITH dedup_prices AS (
    SELECT
        product_price_id,
        product_id,
        price,
        currency,
        effective_from,
        ingested_at,
        ROW_NUMBER() OVER (
            PARTITION BY product_id, effective_from
            ORDER BY ingested_at DESC, raw_id DESC
        ) AS ts_rn
    FROM dw_raw.raw_product_prices
),
ordered_prices AS (
    SELECT
        product_price_id,
        product_id,
        price,
        currency,
        effective_from,
        LEAD(effective_from) OVER (
            PARTITION BY product_id
            ORDER BY effective_from ASC
        ) AS resolved_effective_to,
        FIRST_VALUE(price) OVER (
            PARTITION BY product_id
            ORDER BY effective_from ASC
            ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
        ) AS initial_list_price,
        -- Explicit ROWS frame avoids the Week 1 RANGE CURRENT ROW LAST_VALUE trap!
        LAST_VALUE(price) OVER (
            PARTITION BY product_id
            ORDER BY effective_from ASC
            ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
        ) AS latest_list_price,
        ROW_NUMBER() OVER (
            PARTITION BY product_id
            ORDER BY effective_from DESC
        ) AS latest_rn,
        COUNT(*) OVER (
            PARTITION BY product_id
        ) AS price_revision_count
    FROM dedup_prices
    WHERE ts_rn = 1
)
SELECT
    product_price_id,
    product_id,
    price AS list_price,
    currency,
    effective_from,
    resolved_effective_to,
    initial_list_price,
    latest_list_price,
    price_revision_count,
    (latest_rn = 1) AS is_latest_price
FROM ordered_prices;

-- ----------------------------------------------------------------------------
-- 3. PREPARED CUSTOMER & PRODUCT BATCH TRANSFORMS (SCD2 HASH DIFF INPUTS)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW dw_tx.v_tx_customers_batch_prepared AS
SELECT
    c.batch_id,
    c.ingested_at,
    c.customer_id,
    c.customer_code,
    (c.first_name || ' ' || c.last_name)                        AS full_name,
    c.first_name,
    c.last_name,
    c.email_clean                                               AS email_normalized,
    c.phone_clean                                               AS phone,
    c.date_of_birth,
    c.signup_date::DATE                                         AS signup_date,
    c.customer_status,
    COALESCE(a.address_line_1, 'No Address Provided')           AS address_line_1,
    COALESCE(a.city, 'Unknown City')                            AS city,
    COALESCE(a.state, 'Unknown State')                          AS state,
    COALESCE(a.postal_code, 'N/A')                              AS postal_code,
    c.country_clean                                             AS country,
    -- Tracked Type 2 attributes only (email/phone excluded => handled via Type 1!)
    MD5(
        CONCAT_WS('|',
            c.customer_status,
            c.country_clean,
            COALESCE(a.city, 'Unknown City'),
            COALESCE(a.state, 'Unknown State'),
            COALESCE(a.address_line_1, 'No Address Provided')
        )
    ) AS scd2_attr_hash
FROM dw_stg.stg_customers_batch c
LEFT JOIN dw_stg.v_stg_addresses_latest a
    ON c.customer_id = a.customer_id;

CREATE OR REPLACE VIEW dw_tx.v_tx_products_batch_prepared AS
SELECT
    p.batch_id,
    p.ingested_at,
    p.product_id,
    p.sku,
    p.product_name,
    p.brand,
    COALESCE(ch.category_name, 'Uncategorized')                 AS category_name,
    COALESCE(ch.root_category_name, 'Uncategorized')            AS root_category_name,
    COALESCE(ch.category_path, 'Uncategorized')                 AS category_path,
    COALESCE(ch.hierarchy_depth, 1)                             AS hierarchy_depth,
    p.cost_price,
    COALESCE(pw.latest_list_price, p.cost_price)                AS current_list_price,
    p.status_clean                                              AS product_status,
    p.launch_date,
    MD5(
        CONCAT_WS('|',
            p.status_clean,
            p.cost_price::TEXT,
            COALESCE(pw.latest_list_price, p.cost_price)::TEXT,
            COALESCE(ch.category_path, 'Uncategorized')
        )
    ) AS scd2_attr_hash
FROM dw_stg.stg_products_batch p
LEFT JOIN dw_tx.v_tx_category_hierarchy ch
    ON p.category_id = ch.category_id
LEFT JOIN dw_tx.v_tx_product_price_windows pw
    ON p.product_id = pw.product_id
   AND pw.is_latest_price = TRUE;

-- ----------------------------------------------------------------------------
-- 4. INCREMENTAL ORDER LINE TRANSFORM & HEADER-TO-LINE PRORATION
-- ----------------------------------------------------------------------------
-- Uses MATERIALIZED CTE to compute order header subtotals once across lines.
CREATE OR REPLACE VIEW dw_tx.v_tx_order_lines_batch AS
WITH batch_orders AS MATERIALIZED (
    SELECT
        o.batch_id,
        o.order_id,
        o.order_number,
        o.customer_id,
        o.order_timestamp,
        o.order_status,
        o.currency_clean AS currency,
        o.tax_amount     AS order_tax,
        o.shipping_amount AS order_shipping
    FROM dw_stg.stg_orders_batch o
),
joined_lines AS (
    SELECT
        bo.batch_id,
        bo.order_id,
        bo.order_number,
        bo.customer_id,
        bo.order_timestamp,
        TO_CHAR(bo.order_timestamp AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT AS order_date_key,
        bo.order_status,
        bo.currency,
        bo.order_tax,
        bo.order_shipping,
        oi.order_item_id,
        oi.product_id,
        oi.quantity,
        oi.unit_price,
        ROUND(oi.quantity * oi.unit_price, 2) AS line_gross_amount,
        oi.discount_amount                    AS line_discount_amount,
        oi.line_total                         AS net_sales_amount,
        SUM(oi.line_total) OVER (PARTITION BY bo.order_id) AS computed_order_subtotal
    FROM batch_orders bo
    JOIN dw_stg.v_stg_order_items_latest oi
        ON bo.order_id = oi.order_id
)
SELECT
    batch_id,
    order_id,
    order_number,
    customer_id,
    order_timestamp,
    order_date_key,
    order_status,
    currency,
    order_item_id,
    product_id,
    quantity,
    unit_price,
    line_gross_amount,
    line_discount_amount,
    net_sales_amount,
    ROUND(
        COALESCE((net_sales_amount / NULLIF(computed_order_subtotal, 0)) * order_tax, 0),
        2
    ) AS allocated_tax_amount,
    ROUND(
        COALESCE((net_sales_amount / NULLIF(computed_order_subtotal, 0)) * order_shipping, 0),
        2
    ) AS allocated_shipping_amount
FROM joined_lines;

-- ----------------------------------------------------------------------------
-- 5. FAN-OUT-SAFE ORDER FULFILLMENT ENRICHMENT (PRE-AGGREGATED CHILDREN)
-- ----------------------------------------------------------------------------
-- Pre-aggregates 1:N payments and delivery_events BEFORE joining to orders,
-- guaranteeing strict 1-row-per-order grain (zero Cartesian inflation!).
CREATE OR REPLACE VIEW dw_tx.v_tx_order_fulfillment_batch AS
WITH agg_payments AS (
    SELECT
        p.order_id,
        COUNT(*) AS payment_attempts,
        COALESCE(SUM(p.amount) FILTER (WHERE p.payment_status = 'successful'), 0) AS paid_amount,
        MAX(p.payment_timestamp) FILTER (WHERE p.payment_status = 'successful')   AS settled_payment_at,
        (ARRAY_AGG(p.payment_method ORDER BY p.payment_timestamp DESC))[1]        AS latest_payment_method,
        (ARRAY_AGG(p.payment_status ORDER BY p.payment_timestamp DESC))[1]        AS latest_payment_status
    FROM dw_stg.v_stg_payments_latest p
    GROUP BY p.order_id
),
agg_delivery_events AS (
    SELECT
        de.shipment_id,
        COUNT(*) AS delivery_event_count,
        MIN(de.event_timestamp) AS first_logistics_event_at,
        MAX(de.event_timestamp) AS latest_logistics_event_at
    FROM dw_stg.v_stg_delivery_events_latest de
    GROUP BY de.shipment_id
)
SELECT
    o.batch_id,
    o.order_id,
    o.order_number,
    o.customer_id,
    o.order_timestamp,
    TO_CHAR(o.order_timestamp AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT AS order_date_key,
    o.order_status,
    o.total_amount,
    o.shipping_amount,
    ap.latest_payment_method,
    ap.latest_payment_status,
    COALESCE(ap.payment_attempts, 0) AS payment_attempts,
    COALESCE(ap.paid_amount, 0.00)   AS paid_amount,
    ap.settled_payment_at,
    COALESCE(TO_CHAR(ap.settled_payment_at AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT, -1) AS payment_date_key,
    s.warehouse_id,
    s.carrier,
    s.tracking_number,
    s.shipment_status,
    s.shipped_at,
    s.estimated_delivery_at,
    s.delivered_at,
    COALESCE(TO_CHAR(s.shipped_at   AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT, -1) AS shipped_date_key,
    COALESCE(TO_CHAR(s.delivered_at AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT, -1) AS delivered_date_key,
    COALESCE(ade.delivery_event_count, 0) AS delivery_event_count,
    CASE
        WHEN s.shipped_at IS NOT NULL THEN
            ROUND(EXTRACT(EPOCH FROM (s.shipped_at - o.order_timestamp)) / 86400.0, 2)
        ELSE NULL
    END AS days_to_ship,
    CASE
        WHEN s.delivered_at IS NOT NULL AND s.shipped_at IS NOT NULL THEN
            ROUND(EXTRACT(EPOCH FROM (s.delivered_at - s.shipped_at)) / 86400.0, 2)
        ELSE NULL
    END AS days_in_transit,
    CASE
        WHEN s.delivered_at IS NOT NULL THEN
            ROUND(EXTRACT(EPOCH FROM (s.delivered_at - o.order_timestamp)) / 86400.0, 2)
        ELSE NULL
    END AS total_delivery_days,
    (s.delivered_at IS NOT NULL) AS is_delivered,
    CASE
        WHEN s.delivered_at IS NOT NULL AND s.estimated_delivery_at IS NOT NULL
             AND s.delivered_at > s.estimated_delivery_at THEN TRUE
        WHEN s.delivered_at IS NULL AND s.estimated_delivery_at IS NOT NULL
             AND o.order_status NOT IN ('cancelled', 'refunded')
             AND s.estimated_delivery_at < '2026-08-05'::timestamptz THEN TRUE
        ELSE FALSE
    END AS is_delayed
FROM dw_stg.stg_orders_batch o
LEFT JOIN agg_payments ap
    ON o.order_id = ap.order_id
LEFT JOIN dw_stg.v_stg_shipments_latest s
    ON o.order_id = s.order_id
LEFT JOIN agg_delivery_events ade
    ON s.shipment_id = ade.shipment_id;

-- ----------------------------------------------------------------------------
-- 6. CONCURRENT WORK QUEUE PROCEDURES (`FOR UPDATE SKIP LOCKED` - WEEK 6)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE dw_tx.sp_enqueue_batch_tasks(p_batch_id INT)
LANGUAGE plpgsql
AS $$
BEGIN
    IF EXISTS (SELECT 1 FROM dw_tx.tx_etl_queue WHERE batch_id = p_batch_id) THEN
        RETURN;
    END IF;

    INSERT INTO dw_tx.tx_etl_queue (batch_id, task_name, payload) VALUES
        (p_batch_id, 'STAGE_BATCH',     jsonb_build_object('batch_id', p_batch_id, 'step', 1)),
        (p_batch_id, 'SCD2_DIMENSIONS', jsonb_build_object('batch_id', p_batch_id, 'step', 2)),
        (p_batch_id, 'LOAD_FACTS',      jsonb_build_object('batch_id', p_batch_id, 'step', 3)),
        (p_batch_id, 'RECONCILE_DQ',    jsonb_build_object('batch_id', p_batch_id, 'step', 4));
END;
$$;

-- Non-blocking worker claim using `FOR UPDATE SKIP LOCKED` so parallel workers
-- never double-claim or block on locked queue rows.
CREATE OR REPLACE FUNCTION dw_tx.fn_claim_next_task(
    p_worker_id VARCHAR,
    p_batch_id INT DEFAULT NULL
)
RETURNS TABLE (
    claimed_task_id BIGINT,
    claimed_batch_id INT,
    claimed_task_name VARCHAR,
    claimed_payload JSONB
)
LANGUAGE plpgsql
AS $$
BEGIN
    RETURN QUERY
    WITH next_job AS (
        SELECT q.task_id
        FROM dw_tx.tx_etl_queue q
        WHERE q.status = 'PENDING'
          AND (p_batch_id IS NULL OR q.batch_id = p_batch_id)
        ORDER BY q.batch_id, q.task_id
        FOR UPDATE SKIP LOCKED
        LIMIT 1
    )
    UPDATE dw_tx.tx_etl_queue q
    SET status = 'PROCESSING',
        worker_id = p_worker_id,
        attempts = q.attempts + 1,
        claimed_at = NOW()
    FROM next_job nj
    WHERE q.task_id = nj.task_id
    RETURNING q.task_id, q.batch_id, q.task_name, q.payload;
END;
$$;
