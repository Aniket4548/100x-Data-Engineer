-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 01_raw_landing_and_cdc.sql
-- Topic: Raw Layer — Immutable OLTP Snapshots, CDC Deltas, BRIN & GIN Indexes
-- ============================================================================
-- Prerequisites: Run `00_warehouse_init_and_audit.sql` first.
--
-- Engineering Concepts Applied:
--   - Immutable append-only raw landing preserving source lineage (`batch_id`,
--     `record_seq`, `record_op`, `ingested_at`, `source_system`)
--   - Consistent multi-table extraction using `REPEATABLE READ` + advisory lock
--     `pg_advisory_xact_lock` (Week 6 concurrency safety)
--   - Specialized `BRIN` index on append-only timestamps & `GIN` index on JSONB
--     metadata (Week 4 indexing)
--   - Simulated CDC Batch #2 generator for verifying SCD2 & incremental merges
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. RAW BATCH WATERMARK REGISTRY
-- ----------------------------------------------------------------------------
CREATE TABLE dw_raw.raw_ingestion_batches (
    batch_id            INT PRIMARY KEY CHECK (batch_id > 0),
    batch_type          VARCHAR(20) NOT NULL CHECK (batch_type IN ('INITIAL', 'CDC')),
    source_system       VARCHAR(40) NOT NULL DEFAULT 'oltp_postgres_100x',
    source_snapshot_at  TIMESTAMPTZ NOT NULL,
    notes               TEXT,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 2. RAW SOURCE MIRROR TABLES (APPEND-ONLY CDC LANDING)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_raw.raw_categories (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    category_id         UUID NOT NULL,
    category_name       VARCHAR(100) NOT NULL,
    parent_category_id  UUID,
    created_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_products (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    product_id          UUID NOT NULL,
    sku                 VARCHAR(50) NOT NULL,
    product_name        VARCHAR(255) NOT NULL,
    category_id         UUID NOT NULL,
    brand               VARCHAR(100) NOT NULL,
    cost_price          NUMERIC(12, 2) NOT NULL,
    status              VARCHAR(20) NOT NULL,
    launch_date         DATE NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL,
    updated_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_product_prices (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    product_price_id    UUID NOT NULL,
    product_id          UUID NOT NULL,
    price               NUMERIC(12, 2) NOT NULL,
    currency            CHAR(3) NOT NULL,
    effective_from      TIMESTAMPTZ NOT NULL,
    effective_to        TIMESTAMPTZ
);

CREATE TABLE dw_raw.raw_customers (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    customer_id         UUID NOT NULL,
    customer_code       VARCHAR(20) NOT NULL,
    first_name          VARCHAR(100) NOT NULL,
    last_name           VARCHAR(100) NOT NULL,
    email               VARCHAR(255) NOT NULL,
    phone               VARCHAR(30),
    date_of_birth       DATE,
    signup_date         TIMESTAMPTZ NOT NULL,
    country             VARCHAR(100) NOT NULL,
    customer_status     VARCHAR(20) NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL,
    updated_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_addresses (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    address_id          UUID NOT NULL,
    customer_id         UUID NOT NULL,
    address_type        VARCHAR(20) NOT NULL,
    address_line_1      VARCHAR(255) NOT NULL,
    city                VARCHAR(100) NOT NULL,
    state               VARCHAR(100),
    postal_code         VARCHAR(20),
    country             VARCHAR(100) NOT NULL,
    is_default          BOOLEAN NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_warehouses (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    warehouse_id        UUID NOT NULL,
    warehouse_code      VARCHAR(30) NOT NULL,
    warehouse_name      VARCHAR(150) NOT NULL,
    city                VARCHAR(100) NOT NULL,
    state               VARCHAR(100),
    country             VARCHAR(100) NOT NULL,
    capacity            INT NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_orders (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    order_id            UUID NOT NULL,
    order_number        VARCHAR(30) NOT NULL,
    customer_id         UUID NOT NULL,
    order_timestamp     TIMESTAMPTZ NOT NULL,
    order_status        VARCHAR(30) NOT NULL,
    currency            CHAR(3) NOT NULL,
    subtotal            NUMERIC(14, 2) NOT NULL,
    discount_amount     NUMERIC(14, 2) NOT NULL,
    tax_amount          NUMERIC(14, 2) NOT NULL,
    shipping_amount     NUMERIC(14, 2) NOT NULL,
    total_amount        NUMERIC(14, 2) NOT NULL,
    created_at          TIMESTAMPTZ NOT NULL,
    updated_at          TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_order_items (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    order_item_id       UUID NOT NULL,
    order_id            UUID NOT NULL,
    product_id          UUID NOT NULL,
    quantity            INT NOT NULL,
    unit_price          NUMERIC(12, 2) NOT NULL,
    discount_amount     NUMERIC(12, 2) NOT NULL,
    line_total          NUMERIC(14, 2) NOT NULL
);

CREATE TABLE dw_raw.raw_payments (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    payment_id          UUID NOT NULL,
    order_id            UUID NOT NULL,
    payment_reference   VARCHAR(50) NOT NULL,
    payment_method      VARCHAR(30) NOT NULL,
    payment_status      VARCHAR(30) NOT NULL,
    amount              NUMERIC(14, 2) NOT NULL,
    payment_timestamp   TIMESTAMPTZ NOT NULL
);

CREATE TABLE dw_raw.raw_shipments (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    shipment_id         UUID NOT NULL,
    order_id            UUID NOT NULL,
    warehouse_id        UUID NOT NULL,
    tracking_number     VARCHAR(100) NOT NULL,
    carrier             VARCHAR(100) NOT NULL,
    shipment_status     VARCHAR(30) NOT NULL,
    shipped_at          TIMESTAMPTZ,
    estimated_delivery_at TIMESTAMPTZ,
    delivered_at        TIMESTAMPTZ
);

CREATE TABLE dw_raw.raw_delivery_events (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    delivery_event_id   UUID NOT NULL,
    shipment_id         UUID NOT NULL,
    event_type          VARCHAR(50) NOT NULL,
    event_timestamp     TIMESTAMPTZ NOT NULL,
    location            VARCHAR(150),
    remarks             TEXT
);

CREATE TABLE dw_raw.raw_customer_events (
    raw_id              BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    batch_id            INT NOT NULL REFERENCES dw_raw.raw_ingestion_batches(batch_id) ON DELETE RESTRICT,
    record_op           CHAR(1) NOT NULL DEFAULT 'I' CHECK (record_op IN ('I', 'U', 'D')),
    ingested_at         TIMESTAMPTZ NOT NULL,
    event_id            UUID NOT NULL,
    customer_id         UUID NOT NULL,
    event_type          VARCHAR(50) NOT NULL,
    event_timestamp     TIMESTAMPTZ NOT NULL,
    session_id          UUID NOT NULL,
    device_type         VARCHAR(30) NOT NULL,
    platform            VARCHAR(30) NOT NULL,
    metadata            JSONB
);

-- Raw layer mandatory batch/FK indexes + specialized BRIN/GIN indexes
CREATE INDEX idx_raw_orders_batch_ts        ON dw_raw.raw_orders (batch_id, order_timestamp);
CREATE INDEX idx_raw_order_items_batch      ON dw_raw.raw_order_items (batch_id, order_id);
CREATE INDEX idx_raw_customers_batch_id     ON dw_raw.raw_customers (batch_id, customer_id);
CREATE INDEX idx_raw_products_batch_id      ON dw_raw.raw_products (batch_id, product_id);
CREATE INDEX idx_raw_cust_events_brin_ts    ON dw_raw.raw_customer_events USING brin (ingested_at, event_timestamp);
CREATE INDEX idx_raw_cust_events_gin_meta   ON dw_raw.raw_customer_events USING gin (metadata);

-- ----------------------------------------------------------------------------
-- 3. PROCEDURE: EXTRACT FULL OLTP SNAPSHOT INTO DW_RAW (BATCH 1)
-- ----------------------------------------------------------------------------
-- Caller should execute inside `BEGIN ISOLATION LEVEL REPEATABLE READ;` so all
-- 12 tables share an identical point-in-time MVCC snapshot across Week 0 OLTP.
CREATE OR REPLACE PROCEDURE dw_raw.sp_extract_oltp_batch(
    p_batch_id INT DEFAULT 1,
    p_snapshot_ts TIMESTAMPTZ DEFAULT '2026-08-01 23:59:59+05:30'::timestamptz
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0            TIMESTAMPTZ := clock_timestamp();
    v_total_rows    BIGINT := 0;
    v_cnt           BIGINT;
BEGIN
    -- Prevent concurrent extraction of the same warehouse raw stream
    PERFORM pg_advisory_xact_lock(hashtext('dw_raw.sp_extract_oltp_batch'));

    IF EXISTS (SELECT 1 FROM dw_raw.raw_ingestion_batches WHERE batch_id = p_batch_id) THEN
        RAISE NOTICE 'Batch % already extracted into dw_raw; skipping idempotently.', p_batch_id;
        RETURN;
    END IF;

    INSERT INTO dw_raw.raw_ingestion_batches (batch_id, batch_type, source_snapshot_at, notes)
    VALUES (p_batch_id, 'INITIAL', p_snapshot_ts, 'Initial consistent snapshot from Week 0 OLTP schemas');

    INSERT INTO dw_raw.raw_categories (batch_id, record_op, ingested_at, category_id, category_name, parent_category_id, created_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, category_id, category_name, parent_category_id, created_at
    FROM catalog.categories;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_products (batch_id, record_op, ingested_at, product_id, sku, product_name, category_id, brand, cost_price, status, launch_date, created_at, updated_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, product_id, sku, product_name, category_id, brand, cost_price, status, launch_date, created_at, updated_at
    FROM catalog.products;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_product_prices (batch_id, record_op, ingested_at, product_price_id, product_id, price, currency, effective_from, effective_to)
    SELECT p_batch_id, 'I', p_snapshot_ts, product_price_id, product_id, price, currency, effective_from, effective_to
    FROM catalog.product_prices;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_customers (batch_id, record_op, ingested_at, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at
    FROM customer.customers;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_addresses (batch_id, record_op, ingested_at, address_id, customer_id, address_type, address_line_1, city, state, postal_code, country, is_default, created_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, address_id, customer_id, address_type, address_line_1, city, state, postal_code, country, is_default, created_at
    FROM customer.addresses;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_warehouses (batch_id, record_op, ingested_at, warehouse_id, warehouse_code, warehouse_name, city, state, country, capacity, created_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, warehouse_id, warehouse_code, warehouse_name, city, state, country, capacity, created_at
    FROM logistics.warehouses;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_orders (batch_id, record_op, ingested_at, order_id, order_number, customer_id, order_timestamp, order_status, currency, subtotal, discount_amount, tax_amount, shipping_amount, total_amount, created_at, updated_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, order_id, order_number, customer_id, order_timestamp, order_status, currency, subtotal, discount_amount, tax_amount, shipping_amount, total_amount, created_at, updated_at
    FROM orders.orders;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_order_items (batch_id, record_op, ingested_at, order_item_id, order_id, product_id, quantity, unit_price, discount_amount, line_total)
    SELECT p_batch_id, 'I', p_snapshot_ts, order_item_id, order_id, product_id, quantity, unit_price, discount_amount, line_total
    FROM orders.order_items;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_payments (batch_id, record_op, ingested_at, payment_id, order_id, payment_reference, payment_method, payment_status, amount, payment_timestamp)
    SELECT p_batch_id, 'I', p_snapshot_ts, payment_id, order_id, payment_reference, payment_method, payment_status, amount, payment_timestamp
    FROM orders.payments;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_shipments (batch_id, record_op, ingested_at, shipment_id, order_id, warehouse_id, tracking_number, carrier, shipment_status, shipped_at, estimated_delivery_at, delivered_at)
    SELECT p_batch_id, 'I', p_snapshot_ts, shipment_id, order_id, warehouse_id, tracking_number, carrier, shipment_status, shipped_at, estimated_delivery_at, delivered_at
    FROM logistics.shipments;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_delivery_events (batch_id, record_op, ingested_at, delivery_event_id, shipment_id, event_type, event_timestamp, location, remarks)
    SELECT p_batch_id, 'I', p_snapshot_ts, delivery_event_id, shipment_id, event_type, event_timestamp, location, remarks
    FROM logistics.delivery_events;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_raw.raw_customer_events (batch_id, record_op, ingested_at, event_id, customer_id, event_type, event_timestamp, session_id, device_type, platform, metadata)
    SELECT p_batch_id, 'I', p_snapshot_ts, event_id, customer_id, event_type, event_timestamp, session_id, device_type, platform, metadata
    FROM customer.customer_events;
    GET DIAGNOSTICS v_cnt = ROW_COUNT; v_total_rows := v_total_rows + v_cnt;

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (
        p_batch_id, 'RAW', 'sp_extract_oltp_batch', 'SUCCEEDED', v_total_rows,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        'Extracted 12 OLTP source tables into dw_raw', v_t0, clock_timestamp()
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. PROCEDURE: SIMULATE CDC BATCH #2 (FOR SCD2 & INCREMENTAL LOAD TESTING)
-- ----------------------------------------------------------------------------
-- Injects realistic source deltas on 2026-08-03 and 2026-08-05 without mutating
-- the baseline Week 0 OLTP tables:
--   1. CUST-000001: duplicate CDC retry + status/country change -> SCD2 v2
--   2. CUST-000002: city/country relocation -> SCD2 v2
--   3. CUST-000003: email typo fix ONLY -> SCD1 overwrite, NO SCD2 version bump!
--   4. SKU-000001 & SKU-000002: cost/status/price update -> SCD2 v2
--   5. 2 new orders on 2026-08-05 for CUST-000001 & CUST-000002 proving point-in-time SK joins
CREATE OR REPLACE PROCEDURE dw_raw.sp_simulate_cdc_batch_2()
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0            TIMESTAMPTZ := clock_timestamp();
    v_cdc_ts        TIMESTAMPTZ := '2026-08-03 09:00:00+05:30'::timestamptz;
    v_order_ts      TIMESTAMPTZ := '2026-08-05 14:30:00+05:30'::timestamptz;
    v_cust1         UUID;
    v_cust2         UUID;
    v_cust3         UUID;
    v_prod1         UUID;
    v_prod2         UUID;
    v_wh1           UUID;
    v_ord1          UUID := '88888888-8888-4888-8888-888888880001'::uuid;
    v_ord2          UUID := '88888888-8888-4888-8888-888888880002'::uuid;
    v_rows          BIGINT := 0;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('dw_raw.sp_simulate_cdc_batch_2'));

    IF EXISTS (SELECT 1 FROM dw_raw.raw_ingestion_batches WHERE batch_id = 2) THEN
        RAISE NOTICE 'CDC Batch 2 already simulated; skipping idempotently.';
        RETURN;
    END IF;

    INSERT INTO dw_raw.raw_ingestion_batches (batch_id, batch_type, source_snapshot_at, notes)
    VALUES (2, 'CDC', v_order_ts, 'Simulated CDC delta: duplicate events, SCD1/SCD2 transitions & new orders');

    SELECT customer_id INTO v_cust1 FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_code = 'CUST-000001';
    SELECT customer_id INTO v_cust2 FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_code = 'CUST-000002';
    SELECT customer_id INTO v_cust3 FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_code = 'CUST-000003';
    SELECT product_id  INTO v_prod1 FROM dw_raw.raw_products  WHERE batch_id = 1 AND sku = 'SKU-000001';
    SELECT product_id  INTO v_prod2 FROM dw_raw.raw_products  WHERE batch_id = 1 AND sku = 'SKU-000002';
    SELECT warehouse_id INTO v_wh1  FROM dw_raw.raw_warehouses WHERE batch_id = 1 AND warehouse_code = 'WH-001';

    -- Duplicate older CDC event for CUST-000001 (must be deduplicated by Staging ROW_NUMBER!)
    INSERT INTO dw_raw.raw_customers (batch_id, record_op, ingested_at, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts - INTERVAL '1 hour', customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, 'inactive', created_at, v_cdc_ts - INTERVAL '1 hour'
    FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_id = v_cust1;

    -- Final authoritative CDC event for CUST-000001 (country -> Germany, status -> suspended => SCD2)
    INSERT INTO dw_raw.raw_customers (batch_id, record_op, ingested_at, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts, customer_id, customer_code, first_name, last_name, '  ' || UPPER(email) || ' ', phone, date_of_birth, signup_date, 'Germany', 'suspended', created_at, v_cdc_ts
    FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_id = v_cust1;

    -- CUST-000002 relocates to Canada (SCD2) + new default address
    INSERT INTO dw_raw.raw_customers (batch_id, record_op, ingested_at, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, 'Canada', customer_status, created_at, v_cdc_ts
    FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_id = v_cust2;

    INSERT INTO dw_raw.raw_addresses (batch_id, record_op, ingested_at, address_id, customer_id, address_type, address_line_1, city, state, postal_code, country, is_default, created_at)
    VALUES (2, 'I', v_cdc_ts, '99999999-9999-4999-8999-999999990002'::uuid, v_cust2, 'shipping', '100 King St W', 'Toronto', 'Ontario', 'M5X 1A9', 'Canada', TRUE, v_cdc_ts);

    -- CUST-000003 changes email ONLY (Type 1 overwrite, NO SCD2 version increment!)
    INSERT INTO dw_raw.raw_customers (batch_id, record_op, ingested_at, customer_id, customer_code, first_name, last_name, email, phone, date_of_birth, signup_date, country, customer_status, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts, customer_id, customer_code, first_name, last_name, 'rachel.martinez.updated@example.net', phone, date_of_birth, signup_date, country, customer_status, created_at, v_cdc_ts
    FROM dw_raw.raw_customers WHERE batch_id = 1 AND customer_id = v_cust3;

    -- Product SKU-000001 cost increase & SKU-000002 status change + new list price
    INSERT INTO dw_raw.raw_products (batch_id, record_op, ingested_at, product_id, sku, product_name, category_id, brand, cost_price, status, launch_date, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts, product_id, sku, product_name, category_id, brand, cost_price + 50.00, status, launch_date, created_at, v_cdc_ts
    FROM dw_raw.raw_products WHERE batch_id = 1 AND product_id = v_prod1;

    INSERT INTO dw_raw.raw_products (batch_id, record_op, ingested_at, product_id, sku, product_name, category_id, brand, cost_price, status, launch_date, created_at, updated_at)
    SELECT 2, 'U', v_cdc_ts, product_id, sku, product_name, category_id, brand, cost_price, 'discontinued', launch_date, created_at, v_cdc_ts
    FROM dw_raw.raw_products WHERE batch_id = 1 AND product_id = v_prod2;

    INSERT INTO dw_raw.raw_product_prices (batch_id, record_op, ingested_at, product_price_id, product_id, price, currency, effective_from, effective_to)
    VALUES (2, 'I', v_cdc_ts, '77777777-7777-4777-8777-777777770001'::uuid, v_prod1, 1499.00, 'INR', v_cdc_ts, NULL);

    -- Two post-transition orders on 2026-08-05 (must resolve to SCD2 Version 2 customer & product SKs!)
    INSERT INTO dw_raw.raw_orders (batch_id, record_op, ingested_at, order_id, order_number, customer_id, order_timestamp, order_status, currency, subtotal, discount_amount, tax_amount, shipping_amount, total_amount, created_at, updated_at)
    VALUES
        (2, 'I', v_order_ts, v_ord1, 'ORD-2026-CDC-90001', v_cust1, v_order_ts, 'delivered', 'INR', 2000.00, 100.00, 190.00, 50.00, 2140.00, v_order_ts, v_order_ts),
        (2, 'I', v_order_ts, v_ord2, 'ORD-2026-CDC-90002', v_cust2, v_order_ts, 'processing', 'INR', 1500.00, 0.00, 150.00, 40.00, 1690.00, v_order_ts, v_order_ts);

    INSERT INTO dw_raw.raw_order_items (batch_id, record_op, ingested_at, order_item_id, order_id, product_id, quantity, unit_price, discount_amount, line_total)
    VALUES
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888881001'::uuid, v_ord1, v_prod1, 2, 1000.00, 100.00, 1900.00),
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888881002'::uuid, v_ord2, v_prod2, 1, 1500.00,   0.00, 1500.00);

    INSERT INTO dw_raw.raw_payments (batch_id, record_op, ingested_at, payment_id, order_id, payment_reference, payment_method, payment_status, amount, payment_timestamp)
    VALUES
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888882001'::uuid, v_ord1, 'PAY-CDC-90001', 'upi', 'successful', 2140.00, v_order_ts + INTERVAL '2 minutes'),
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888882002'::uuid, v_ord2, 'PAY-CDC-90002', 'credit_card', 'pending', 1690.00, v_order_ts + INTERVAL '1 minute');

    INSERT INTO dw_raw.raw_shipments (batch_id, record_op, ingested_at, shipment_id, order_id, warehouse_id, tracking_number, carrier, shipment_status, shipped_at, estimated_delivery_at, delivered_at)
    VALUES
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888883001'::uuid, v_ord1, v_wh1, 'TRK-CDC-90001', 'DHL', 'delivered', v_order_ts + INTERVAL '1 day', v_order_ts + INTERVAL '3 days', v_order_ts + INTERVAL '2 days');

    INSERT INTO dw_raw.raw_customer_events (batch_id, record_op, ingested_at, event_id, customer_id, event_type, event_timestamp, session_id, device_type, platform, metadata)
    VALUES
        (2, 'I', v_order_ts, '88888888-8888-4888-8888-888888884001'::uuid, v_cust1, 'purchase', v_order_ts, '88888888-8888-4888-8888-888888885001'::uuid, 'desktop', 'web', '{"source": "campaign_cdc", "coupon": "VIP10"}'::jsonb);

    v_rows := 16;
    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (2, 'RAW', 'sp_simulate_cdc_batch_2', 'SUCCEEDED', v_rows, ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2), 'Simulated Batch 2 CDC payloads', v_t0, clock_timestamp());
END;
$$;
