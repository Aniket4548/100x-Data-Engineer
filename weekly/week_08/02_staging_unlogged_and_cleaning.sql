-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 02_staging_unlogged_and_cleaning.sql
-- Topic: Staging Layer — UNLOGGED Batch Tables & ROW_NUMBER Cleaning Views
-- ============================================================================
-- Prerequisites: Run `00` and `01` first.
--
-- Engineering Concepts Applied:
--   - `UNLOGGED` tables (Week 7) for transient high-throughput staging without WAL
--   - `ROW_NUMBER() OVER (PARTITION BY ... ORDER BY ...)` (Week 1) for CDC dedup
--   - `CASE` / `TRIM` / `LOWER` / `COALESCE` normalization & `JSONB` extraction
--   - 1:1 staging rule: cleaning, typing, deduplication only (no fact joins)
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. UNLOGGED TRANSIENT STAGING TABLES (WAL-FREE BATCH WORKSPACE)
-- ----------------------------------------------------------------------------
CREATE UNLOGGED TABLE dw_stg.stg_customers_batch (
    batch_id        INT NOT NULL,
    record_op       CHAR(1) NOT NULL,
    ingested_at     TIMESTAMPTZ NOT NULL,
    customer_id     UUID NOT NULL,
    customer_code   VARCHAR(20) NOT NULL,
    first_name      VARCHAR(100) NOT NULL,
    last_name       VARCHAR(100) NOT NULL,
    email_clean     VARCHAR(255) NOT NULL,
    phone_clean     VARCHAR(30),
    date_of_birth   DATE,
    signup_date     TIMESTAMPTZ NOT NULL,
    country_clean   VARCHAR(100) NOT NULL,
    customer_status VARCHAR(20) NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL
);

CREATE UNLOGGED TABLE dw_stg.stg_products_batch (
    batch_id        INT NOT NULL,
    record_op       CHAR(1) NOT NULL,
    ingested_at     TIMESTAMPTZ NOT NULL,
    product_id      UUID NOT NULL,
    sku             VARCHAR(50) NOT NULL,
    product_name    VARCHAR(255) NOT NULL,
    category_id     UUID NOT NULL,
    brand           VARCHAR(100) NOT NULL,
    cost_price      NUMERIC(12, 2) NOT NULL,
    status_clean    VARCHAR(20) NOT NULL,
    launch_date     DATE NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL
);

CREATE UNLOGGED TABLE dw_stg.stg_orders_batch (
    batch_id        INT NOT NULL,
    record_op       CHAR(1) NOT NULL,
    ingested_at     TIMESTAMPTZ NOT NULL,
    order_id        UUID NOT NULL,
    order_number    VARCHAR(30) NOT NULL,
    customer_id     UUID NOT NULL,
    order_timestamp TIMESTAMPTZ NOT NULL,
    order_status    VARCHAR(30) NOT NULL,
    currency_clean  CHAR(3) NOT NULL,
    subtotal        NUMERIC(14, 2) NOT NULL,
    discount_amount NUMERIC(14, 2) NOT NULL,
    tax_amount      NUMERIC(14, 2) NOT NULL,
    shipping_amount NUMERIC(14, 2) NOT NULL,
    total_amount    NUMERIC(14, 2) NOT NULL,
    updated_at      TIMESTAMPTZ NOT NULL
);

CREATE UNLOGGED TABLE dw_stg.stg_customer_events_batch (
    batch_id        INT NOT NULL,
    ingested_at     TIMESTAMPTZ NOT NULL,
    event_id        UUID NOT NULL,
    customer_id     UUID NOT NULL,
    event_type      VARCHAR(50) NOT NULL,
    event_timestamp TIMESTAMPTZ NOT NULL,
    session_id      UUID NOT NULL,
    device_type     VARCHAR(30) NOT NULL,
    platform        VARCHAR(30) NOT NULL,
    traffic_source  VARCHAR(50) NOT NULL,
    metadata_jsonb  JSONB NOT NULL
);

-- ----------------------------------------------------------------------------
-- 2. PROCEDURE: POPULATE UNLOGGED STAGING FOR A TARGET BATCH (DEDUPLICATED)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE dw_stg.sp_load_staging_batch(p_batch_id INT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0    TIMESTAMPTZ := clock_timestamp();
    v_total BIGINT := 0;
    v_cnt   BIGINT;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('dw_stg.sp_load_staging_batch'));

    TRUNCATE TABLE
        dw_stg.stg_customers_batch,
        dw_stg.stg_products_batch,
        dw_stg.stg_orders_batch,
        dw_stg.stg_customer_events_batch;

    -- Deduplicate multiple CDC versions within the same batch using ROW_NUMBER()
    WITH dedup_customers AS (
        SELECT
            batch_id, record_op, ingested_at, customer_id, customer_code,
            TRIM(first_name) AS first_name,
            TRIM(last_name)  AS last_name,
            LOWER(TRIM(email)) AS email_clean,
            NULLIF(TRIM(phone), '') AS phone_clean,
            date_of_birth, signup_date,
            TRIM(country) AS country_clean,
            LOWER(TRIM(customer_status)) AS customer_status,
            updated_at,
            ROW_NUMBER() OVER (
                PARTITION BY customer_id
                ORDER BY ingested_at DESC, raw_id DESC
            ) AS rn
        FROM dw_raw.raw_customers
        WHERE batch_id = p_batch_id
    )
    INSERT INTO dw_stg.stg_customers_batch
    SELECT
        batch_id, record_op, ingested_at, customer_id, customer_code,
        first_name, last_name, email_clean, phone_clean, date_of_birth,
        signup_date, country_clean, customer_status, updated_at
    FROM dedup_customers
    WHERE rn = 1;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total := v_total + v_cnt;

    WITH dedup_products AS (
        SELECT
            batch_id, record_op, ingested_at, product_id, UPPER(TRIM(sku)) AS sku,
            TRIM(product_name) AS product_name, category_id, TRIM(brand) AS brand,
            cost_price, LOWER(TRIM(status)) AS status_clean, launch_date, updated_at,
            ROW_NUMBER() OVER (
                PARTITION BY product_id
                ORDER BY ingested_at DESC, raw_id DESC
            ) AS rn
        FROM dw_raw.raw_products
        WHERE batch_id = p_batch_id
    )
    INSERT INTO dw_stg.stg_products_batch
    SELECT
        batch_id, record_op, ingested_at, product_id, sku,
        product_name, category_id, brand, cost_price, status_clean,
        launch_date, updated_at
    FROM dedup_products
    WHERE rn = 1;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total := v_total + v_cnt;

    WITH dedup_orders AS (
        SELECT
            batch_id, record_op, ingested_at, order_id, UPPER(TRIM(order_number)) AS order_number,
            customer_id, order_timestamp, LOWER(TRIM(order_status)) AS order_status,
            UPPER(TRIM(currency)) AS currency_clean,
            subtotal, discount_amount, tax_amount, shipping_amount, total_amount, updated_at,
            ROW_NUMBER() OVER (
                PARTITION BY order_id
                ORDER BY ingested_at DESC, raw_id DESC
            ) AS rn
        FROM dw_raw.raw_orders
        WHERE batch_id = p_batch_id
    )
    INSERT INTO dw_stg.stg_orders_batch
    SELECT
        batch_id, record_op, ingested_at, order_id, order_number,
        customer_id, order_timestamp, order_status, currency_clean,
        subtotal, discount_amount, tax_amount, shipping_amount, total_amount, updated_at
    FROM dedup_orders
    WHERE rn = 1;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total := v_total + v_cnt;

    WITH dedup_events AS (
        SELECT
            batch_id, ingested_at, event_id, customer_id,
            LOWER(TRIM(event_type)) AS event_type,
            event_timestamp, session_id,
            LOWER(TRIM(device_type)) AS device_type,
            LOWER(TRIM(platform)) AS platform,
            COALESCE(NULLIF(TRIM(metadata ->> 'source'), ''), 'unknown') AS traffic_source,
            COALESCE(metadata, '{}'::jsonb) AS metadata_jsonb,
            ROW_NUMBER() OVER (
                PARTITION BY event_id
                ORDER BY ingested_at DESC, raw_id DESC
            ) AS rn
        FROM dw_raw.raw_customer_events
        WHERE batch_id = p_batch_id
    )
    INSERT INTO dw_stg.stg_customer_events_batch
    SELECT
        batch_id, ingested_at, event_id, customer_id, event_type,
        event_timestamp, session_id, device_type, platform, traffic_source, metadata_jsonb
    FROM dedup_events
    WHERE rn = 1;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total := v_total + v_cnt;

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (
        p_batch_id, 'STAGING', 'sp_load_staging_batch', 'SUCCEEDED', v_total,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        'Loaded deduplicated UNLOGGED staging batch', v_t0, clock_timestamp()
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. THIN TYPED & DEDUPLICATED STAGING VIEWS (OVER CUMULATIVE RAW HISTORY)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE VIEW dw_stg.v_stg_categories_latest AS
WITH ranked AS (
    SELECT
        category_id,
        TRIM(category_name) AS category_name,
        parent_category_id,
        created_at,
        ROW_NUMBER() OVER (PARTITION BY category_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_categories
)
SELECT category_id, category_name, parent_category_id, created_at
FROM ranked
WHERE rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_addresses_latest AS
WITH ranked AS (
    SELECT
        address_id,
        customer_id,
        LOWER(TRIM(address_type)) AS address_type,
        TRIM(address_line_1) AS address_line_1,
        COALESCE(NULLIF(TRIM(city), ''), 'Unknown City') AS city,
        COALESCE(NULLIF(TRIM(state), ''), 'Unknown State') AS state,
        COALESCE(NULLIF(TRIM(postal_code), ''), 'N/A') AS postal_code,
        TRIM(country) AS country,
        is_default,
        ingested_at,
        created_at,
        ROW_NUMBER() OVER (
            PARTITION BY customer_id
            ORDER BY is_default DESC, ingested_at DESC, created_at DESC, raw_id DESC
        ) AS customer_primary_rn
    FROM dw_raw.raw_addresses
)
SELECT
    address_id, customer_id, address_type, address_line_1,
    city, state, postal_code, country, is_default, ingested_at, created_at
FROM ranked
WHERE customer_primary_rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_order_items_latest AS
WITH ranked AS (
    SELECT
        batch_id, ingested_at, order_item_id, order_id, product_id,
        quantity, unit_price, discount_amount, line_total,
        ROW_NUMBER() OVER (PARTITION BY order_item_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_order_items
)
SELECT batch_id, ingested_at, order_item_id, order_id, product_id, quantity, unit_price, discount_amount, line_total
FROM ranked
WHERE rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_payments_latest AS
WITH ranked AS (
    SELECT
        batch_id, ingested_at, payment_id, order_id, payment_reference,
        LOWER(TRIM(payment_method)) AS payment_method,
        LOWER(TRIM(payment_status)) AS payment_status,
        amount, payment_timestamp,
        ROW_NUMBER() OVER (PARTITION BY payment_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_payments
)
SELECT batch_id, ingested_at, payment_id, order_id, payment_reference, payment_method, payment_status, amount, payment_timestamp
FROM ranked
WHERE rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_shipments_latest AS
WITH ranked AS (
    SELECT
        batch_id, ingested_at, shipment_id, order_id, warehouse_id,
        tracking_number, TRIM(carrier) AS carrier,
        LOWER(TRIM(shipment_status)) AS shipment_status,
        shipped_at, estimated_delivery_at, delivered_at,
        ROW_NUMBER() OVER (PARTITION BY shipment_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_shipments
)
SELECT batch_id, ingested_at, shipment_id, order_id, warehouse_id, tracking_number, carrier, shipment_status, shipped_at, estimated_delivery_at, delivered_at
FROM ranked
WHERE rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_delivery_events_latest AS
WITH ranked AS (
    SELECT
        delivery_event_id, shipment_id,
        LOWER(TRIM(event_type)) AS event_type,
        event_timestamp,
        COALESCE(NULLIF(TRIM(location), ''), 'Unknown') AS location,
        remarks,
        ROW_NUMBER() OVER (PARTITION BY delivery_event_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_delivery_events
)
SELECT delivery_event_id, shipment_id, event_type, event_timestamp, location, remarks
FROM ranked
WHERE rn = 1;

CREATE OR REPLACE VIEW dw_stg.v_stg_warehouses_latest AS
WITH ranked AS (
    SELECT
        warehouse_id, UPPER(TRIM(warehouse_code)) AS warehouse_code,
        TRIM(warehouse_name) AS warehouse_name,
        TRIM(city) AS city,
        COALESCE(NULLIF(TRIM(state), ''), 'Unknown State') AS state,
        TRIM(country) AS country,
        capacity, created_at,
        ROW_NUMBER() OVER (PARTITION BY warehouse_id ORDER BY ingested_at DESC, raw_id DESC) AS rn
    FROM dw_raw.raw_warehouses
)
SELECT warehouse_id, warehouse_code, warehouse_name, city, state, country, capacity, created_at
FROM ranked
WHERE rn = 1;
