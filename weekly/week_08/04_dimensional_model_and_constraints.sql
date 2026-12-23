-- ============================================================================
-- 100x DATA ENGINEER: WEEK 8 — PROJECT 1: ANALYTICS WAREHOUSE
-- File: 04_dimensional_model_and_constraints.sql
-- Topic: Dimensional Model — Kimball Star Schema, SCD2, Partitioning & Constraints
-- ============================================================================
-- Prerequisites: Run `00` through `03` first.
--
-- Engineering Concepts Applied:
--   - Conformed Dimensions with BIGINT SKs & `-1` Unknown fallback (Week 3)
--   - Role-Playing Date Views (`dim_order_date`, `dim_shipment_date`, `dim_delivery_date`)
--   - Hybrid SCD Type 0 / Type 1 / Type 2 with `tstzrange`, `EXCLUDE USING gist`,
--     and partial unique `WHERE is_current = TRUE` guards (Weeks 2, 3, 7)
--   - All 4 Kimball Fact Archetypes:
--       1. Transaction (`fact_sales_order_lines`, partitioned `BY RANGE (order_date_fk)`)
--       2. Accumulating Snapshot (`fact_order_fulfillment`)
--       3. Periodic Snapshot (`fact_daily_category_snapshot`, semi-additive backlog)
--       4. Factless (`fact_customer_events`)
--   - Full Constraint Suite: PK, FK + child FK indexes, CHECK + NOT NULL,
--     `UNIQUE NULLS NOT DISTINCT`, `DEFERRABLE INITIALLY DEFERRED`, and zero-downtime
--     `NOT VALID` -> `VALIDATE CONSTRAINT` rollout (Week 7)
--   - Standard SQL `MERGE` + `ON CONFLICT` idempotent loads & executes Batch 1!
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. CONFORMED DATE DIMENSION + ROLE-PLAYING VIEWS
-- ----------------------------------------------------------------------------
CREATE TABLE dw_mart.dim_date (
    date_key        INT PRIMARY KEY,
    calendar_date   DATE NOT NULL UNIQUE,
    year            INT NOT NULL CHECK (year BETWEEN 1900 AND 2100),
    quarter         INT NOT NULL CHECK (quarter BETWEEN 0 AND 4),
    quarter_name    VARCHAR(10) NOT NULL,
    month           INT NOT NULL CHECK (month BETWEEN 0 AND 12),
    month_name      VARCHAR(20) NOT NULL,
    month_short     VARCHAR(3) NOT NULL,
    year_month      VARCHAR(7) NOT NULL,
    day_of_month    INT NOT NULL CHECK (day_of_month BETWEEN 0 AND 31),
    day_of_week     INT NOT NULL CHECK (day_of_week BETWEEN 0 AND 7),
    day_name        VARCHAR(15) NOT NULL,
    is_weekend      BOOLEAN NOT NULL,
    iso_week        INT NOT NULL CHECK (iso_week BETWEEN 0 AND 53),
    fiscal_year     INT NOT NULL,
    fiscal_quarter  VARCHAR(10) NOT NULL
);

INSERT INTO dw_mart.dim_date (
    date_key, calendar_date, year, quarter, quarter_name, month, month_name,
    month_short, year_month, day_of_month, day_of_week, day_name, is_weekend,
    iso_week, fiscal_year, fiscal_quarter
) VALUES (
    -1, '1900-01-01', 1900, 0, 'Unknown', 0, 'Unknown',
    'Unk', '1900-00', 0, 0, 'Unknown', FALSE,
    0, 1900, 'Unknown'
);

INSERT INTO dw_mart.dim_date (
    date_key, calendar_date, year, quarter, quarter_name, month, month_name,
    month_short, year_month, day_of_month, day_of_week, day_name, is_weekend,
    iso_week, fiscal_year, fiscal_quarter
)
SELECT
    TO_CHAR(d, 'YYYYMMDD')::INT AS date_key,
    d::DATE AS calendar_date,
    EXTRACT(YEAR FROM d)::INT AS year,
    EXTRACT(QUARTER FROM d)::INT AS quarter,
    'Q' || EXTRACT(QUARTER FROM d)::INT AS quarter_name,
    EXTRACT(MONTH FROM d)::INT AS month,
    TRIM(TO_CHAR(d, 'Month')) AS month_name,
    TO_CHAR(d, 'Mon') AS month_short,
    TO_CHAR(d, 'YYYY-MM') AS year_month,
    EXTRACT(DAY FROM d)::INT AS day_of_month,
    EXTRACT(ISODOW FROM d)::INT AS day_of_week,
    TRIM(TO_CHAR(d, 'Day')) AS day_name,
    (EXTRACT(ISODOW FROM d) IN (6, 7)) AS is_weekend,
    EXTRACT(WEEK FROM d)::INT AS iso_week,
    CASE WHEN EXTRACT(MONTH FROM d) >= 4 THEN EXTRACT(YEAR FROM d)::INT ELSE EXTRACT(YEAR FROM d)::INT - 1 END AS fiscal_year,
    'FY' || RIGHT((CASE WHEN EXTRACT(MONTH FROM d) >= 4 THEN EXTRACT(YEAR FROM d)::INT ELSE EXTRACT(YEAR FROM d)::INT - 1 END)::TEXT, 2)
         || '-Q' || CASE
                        WHEN EXTRACT(MONTH FROM d) BETWEEN 4 AND 6 THEN '1'
                        WHEN EXTRACT(MONTH FROM d) BETWEEN 7 AND 9 THEN '2'
                        WHEN EXTRACT(MONTH FROM d) BETWEEN 10 AND 12 THEN '3'
                        ELSE '4'
                    END AS fiscal_quarter
FROM generate_series('2024-01-01'::date, '2027-12-31'::date, '1 day'::interval) AS d;

CREATE OR REPLACE VIEW dw_mart.dim_order_date AS
SELECT
    date_key AS order_date_key,
    calendar_date AS order_date,
    year AS order_year,
    quarter_name AS order_quarter,
    month_name AS order_month,
    year_month AS order_year_month,
    is_weekend AS order_is_weekend
FROM dw_mart.dim_date;

CREATE OR REPLACE VIEW dw_mart.dim_shipment_date AS
SELECT
    date_key AS shipment_date_key,
    calendar_date AS shipment_date,
    year AS shipment_year,
    quarter_name AS shipment_quarter,
    month_name AS shipment_month,
    year_month AS shipment_year_month,
    is_weekend AS shipment_is_weekend
FROM dw_mart.dim_date;

CREATE OR REPLACE VIEW dw_mart.dim_delivery_date AS
SELECT
    date_key AS delivery_date_key,
    calendar_date AS delivery_date,
    year AS delivery_year,
    quarter_name AS delivery_quarter,
    month_name AS delivery_month,
    year_month AS delivery_year_month,
    is_weekend AS delivery_is_weekend
FROM dw_mart.dim_date;

-- ----------------------------------------------------------------------------
-- 2. WAREHOUSE DIMENSION (SCD1 + DEFERRABLE UNIQUE PRIORITY RANK)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_mart.dim_warehouse (
    warehouse_sk    BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    warehouse_id    UUID NOT NULL UNIQUE,
    warehouse_code  VARCHAR(30) NOT NULL UNIQUE,
    warehouse_name  VARCHAR(150) NOT NULL,
    city            VARCHAR(100) NOT NULL,
    state           VARCHAR(100) NOT NULL,
    country         VARCHAR(100) NOT NULL,
    capacity        INT NOT NULL CHECK (capacity >= 0),
    routing_rank    INT CHECK (routing_rank IS NULL OR routing_rank > 0),
    dw_created_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    dw_updated_at   TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_dim_warehouse_routing_rank UNIQUE (routing_rank) DEFERRABLE INITIALLY DEFERRED
);

INSERT INTO dw_mart.dim_warehouse (
    warehouse_sk, warehouse_id, warehouse_code, warehouse_name,
    city, state, country, capacity, routing_rank
) VALUES (
    -1, '00000000-0000-0000-0000-000000000000'::uuid, 'UNKNOWN', 'Unknown Warehouse',
    'N/A', 'N/A', 'N/A', 0, NULL
);

-- ----------------------------------------------------------------------------
-- 3. CATEGORY SLA & MARGIN TARGETS (`UNIQUE NULLS NOT DISTINCT` - PG 15+)
-- ----------------------------------------------------------------------------
-- Enforces at most ONE global fallback target (country IS NULL) per category.
CREATE TABLE dw_mart.dim_category_targets (
    target_id           INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    root_category_name  VARCHAR(100) NOT NULL,
    country             VARCHAR(100),
    target_margin_pct   NUMERIC(5, 2) NOT NULL CHECK (target_margin_pct > 0 AND target_margin_pct <= 95.00),
    max_ship_sla_days   NUMERIC(5, 2) NOT NULL CHECK (max_ship_sla_days > 0),
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_category_target_country UNIQUE NULLS NOT DISTINCT (root_category_name, country)
);

-- ----------------------------------------------------------------------------
-- 4. DIM_CUSTOMER_SCD2 (HYBRID TYPE 0 / 1 / 2 + GIST TEMPORAL EXCLUSION)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_mart.dim_customer_scd2 (
    customer_sk         BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    customer_id         UUID NOT NULL,
    customer_code       VARCHAR(20) NOT NULL,
    -- Type 0 (Immutable)
    date_of_birth       DATE,
    signup_date         DATE NOT NULL,
    -- Type 1 (Current overwrite)
    full_name           VARCHAR(205) NOT NULL,
    first_name          VARCHAR(100) NOT NULL,
    last_name           VARCHAR(100) NOT NULL,
    email_normalized    VARCHAR(255) NOT NULL,
    phone               VARCHAR(30),
    -- Type 2 (Tracked historical state)
    customer_status     VARCHAR(20) NOT NULL
                        CHECK (customer_status IN ('active', 'inactive', 'suspended', 'unknown')),
    address_line_1      VARCHAR(255) NOT NULL,
    city                VARCHAR(100) NOT NULL,
    state               VARCHAR(100) NOT NULL,
    postal_code         VARCHAR(30) NOT NULL,
    country             VARCHAR(100) NOT NULL,
    -- SCD2 Temporal Versioning & Integrity
    scd2_attr_hash      CHAR(32) NOT NULL,
    version_number      INT NOT NULL CHECK (version_number >= 1),
    effective_from      TIMESTAMPTZ NOT NULL,
    effective_to        TIMESTAMPTZ,
    is_current          BOOLEAN NOT NULL,
    valid_period        TSTZRANGE GENERATED ALWAYS AS (
                            tstzrange(effective_from, COALESCE(effective_to, 'infinity'::timestamptz), '[)')
                        ) STORED,
    dw_created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    dw_updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_cust_scd2_dates   CHECK (effective_to IS NULL OR effective_to > effective_from),
    CONSTRAINT chk_cust_scd2_current CHECK ((is_current = TRUE AND effective_to IS NULL) OR (is_current = FALSE AND effective_to IS NOT NULL)),
    CONSTRAINT uq_cust_scd2_version  UNIQUE (customer_id, version_number),
    CONSTRAINT excl_cust_scd2_no_overlap EXCLUDE USING gist (customer_id WITH =, valid_period WITH &&)
);

CREATE UNIQUE INDEX uq_dim_customer_scd2_current
    ON dw_mart.dim_customer_scd2 (customer_id)
    WHERE is_current = TRUE;

INSERT INTO dw_mart.dim_customer_scd2 (
    customer_sk, customer_id, customer_code, date_of_birth, signup_date,
    full_name, first_name, last_name, email_normalized, phone,
    customer_status, address_line_1, city, state, postal_code, country,
    scd2_attr_hash, version_number, effective_from, effective_to, is_current
) VALUES (
    -1, '00000000-0000-0000-0000-000000000000'::uuid, 'UNKNOWN', NULL, '1900-01-01',
    'Unknown Customer', 'Unknown', 'Customer', 'unknown@example.com', 'N/A',
    'unknown', 'N/A', 'N/A', 'N/A', 'N/A', 'N/A',
    MD5('UNKNOWN'), 1, '1900-01-01 00:00:00+00'::timestamptz, NULL, TRUE
);

-- ----------------------------------------------------------------------------
-- 5. DIM_PRODUCT_SCD2 (TRACKING STATUS, COST, PRICE & RECURSIVE CATEGORY)
-- ----------------------------------------------------------------------------
CREATE TABLE dw_mart.dim_product_scd2 (
    product_sk          BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    product_id          UUID NOT NULL,
    sku                 VARCHAR(50) NOT NULL,
    product_name        VARCHAR(255) NOT NULL,
    brand               VARCHAR(100) NOT NULL,
    launch_date         DATE NOT NULL,
    -- Type 2 tracked attributes
    category_name       VARCHAR(100) NOT NULL,
    root_category_name  VARCHAR(100) NOT NULL,
    category_path       TEXT NOT NULL,
    hierarchy_depth     INT NOT NULL CHECK (hierarchy_depth >= 1),
    cost_price          NUMERIC(12, 2) NOT NULL CHECK (cost_price >= 0),
    current_list_price  NUMERIC(12, 2) NOT NULL CHECK (current_list_price >= 0),
    product_status      VARCHAR(20) NOT NULL
                        CHECK (product_status IN ('active', 'inactive', 'discontinued', 'unknown')),
    -- SCD2 Temporal Versioning & Integrity
    scd2_attr_hash      CHAR(32) NOT NULL,
    version_number      INT NOT NULL CHECK (version_number >= 1),
    effective_from      TIMESTAMPTZ NOT NULL,
    effective_to        TIMESTAMPTZ,
    is_current          BOOLEAN NOT NULL,
    valid_period        TSTZRANGE GENERATED ALWAYS AS (
                            tstzrange(effective_from, COALESCE(effective_to, 'infinity'::timestamptz), '[)')
                        ) STORED,
    dw_created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    dw_updated_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_prod_scd2_dates   CHECK (effective_to IS NULL OR effective_to > effective_from),
    CONSTRAINT chk_prod_scd2_current CHECK ((is_current = TRUE AND effective_to IS NULL) OR (is_current = FALSE AND effective_to IS NOT NULL)),
    CONSTRAINT uq_prod_scd2_version  UNIQUE (product_id, version_number),
    CONSTRAINT excl_prod_scd2_no_overlap EXCLUDE USING gist (product_id WITH =, valid_period WITH &&)
);

CREATE UNIQUE INDEX uq_dim_product_scd2_current
    ON dw_mart.dim_product_scd2 (product_id)
    WHERE is_current = TRUE;

INSERT INTO dw_mart.dim_product_scd2 (
    product_sk, product_id, sku, product_name, brand, launch_date,
    category_name, root_category_name, category_path, hierarchy_depth,
    cost_price, current_list_price, product_status,
    scd2_attr_hash, version_number, effective_from, effective_to, is_current
) VALUES (
    -1, '00000000-0000-0000-0000-000000000000'::uuid, 'UNKNOWN', 'Unknown Product', 'Unknown Brand', '1900-01-01',
    'Uncategorized', 'Uncategorized', 'Uncategorized', 1,
    0.00, 0.00, 'unknown',
    MD5('UNKNOWN'), 1, '1900-01-01 00:00:00+00'::timestamptz, NULL, TRUE
);

-- ----------------------------------------------------------------------------
-- 6. FACT TABLES (ALL 4 KIMBALL ARCHETYPES)
-- ----------------------------------------------------------------------------

-- 6A. Transaction Fact (Declaratively Partitioned BY RANGE (order_date_fk))
CREATE TABLE dw_mart.fact_sales_order_lines (
    sales_order_line_sk         BIGINT GENERATED ALWAYS AS IDENTITY,
    order_date_fk               INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    customer_sk                 BIGINT NOT NULL REFERENCES dw_mart.dim_customer_scd2(customer_sk) ON DELETE RESTRICT,
    product_sk                  BIGINT NOT NULL REFERENCES dw_mart.dim_product_scd2(product_sk) ON DELETE RESTRICT,
    -- Degenerate dimensions
    order_id                    UUID NOT NULL,
    order_number                VARCHAR(30) NOT NULL,
    order_item_id               UUID NOT NULL,
    order_status                VARCHAR(30) NOT NULL,
    currency                    CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
    order_timestamp             TIMESTAMPTZ NOT NULL,
    -- Additive numeric measures
    quantity                    INT NOT NULL CHECK (quantity > 0),
    unit_price                  NUMERIC(12, 2) NOT NULL CHECK (unit_price >= 0),
    line_gross_amount           NUMERIC(14, 2) NOT NULL CHECK (line_gross_amount >= 0),
    line_discount_amount        NUMERIC(14, 2) NOT NULL CHECK (line_discount_amount >= 0),
    net_sales_amount            NUMERIC(14, 2) NOT NULL CHECK (net_sales_amount >= 0),
    cost_amount                 NUMERIC(14, 2) NOT NULL CHECK (cost_amount >= 0),
    gross_margin_amount         NUMERIC(14, 2) NOT NULL,
    allocated_tax_amount        NUMERIC(14, 2) NOT NULL CHECK (allocated_tax_amount >= 0),
    allocated_shipping_amount   NUMERIC(14, 2) NOT NULL CHECK (allocated_shipping_amount >= 0),
    dw_loaded_at                TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (sales_order_line_sk, order_date_fk),
    CONSTRAINT uq_fact_sales_item_date UNIQUE (order_item_id, order_date_fk)
) PARTITION BY RANGE (order_date_fk);

CREATE TABLE dw_mart.fact_sales_order_lines_2025_h1
    PARTITION OF dw_mart.fact_sales_order_lines FOR VALUES FROM (20250101) TO (20250701);

CREATE TABLE dw_mart.fact_sales_order_lines_2025_h2
    PARTITION OF dw_mart.fact_sales_order_lines FOR VALUES FROM (20250701) TO (20260101);

CREATE TABLE dw_mart.fact_sales_order_lines_2026_h1
    PARTITION OF dw_mart.fact_sales_order_lines FOR VALUES FROM (20260101) TO (20260701);

CREATE TABLE dw_mart.fact_sales_order_lines_2026_h2
    PARTITION OF dw_mart.fact_sales_order_lines FOR VALUES FROM (20260701) TO (20270101);

CREATE TABLE dw_mart.fact_sales_order_lines_default
    PARTITION OF dw_mart.fact_sales_order_lines DEFAULT;

-- 6B. Accumulating Snapshot Fact (1 row per order lifecycle)
CREATE TABLE dw_mart.fact_order_fulfillment (
    fulfillment_sk          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_id                UUID NOT NULL UNIQUE,
    order_number            VARCHAR(30) NOT NULL UNIQUE,
    customer_sk             BIGINT NOT NULL REFERENCES dw_mart.dim_customer_scd2(customer_sk) ON DELETE RESTRICT,
    warehouse_sk            BIGINT NOT NULL REFERENCES dw_mart.dim_warehouse(warehouse_sk) ON DELETE RESTRICT,
    order_date_fk           INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    payment_date_fk         INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    shipped_date_fk         INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    delivered_date_fk       INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    order_status            VARCHAR(30) NOT NULL,
    latest_payment_method   VARCHAR(30),
    latest_payment_status   VARCHAR(30),
    payment_attempts        INT NOT NULL DEFAULT 0 CHECK (payment_attempts >= 0),
    carrier                 VARCHAR(100),
    tracking_number         VARCHAR(100),
    shipment_status         VARCHAR(30),
    delivery_event_count    INT NOT NULL DEFAULT 0 CHECK (delivery_event_count >= 0),
    days_to_ship            NUMERIC(8, 2),
    days_in_transit         NUMERIC(8, 2),
    total_delivery_days     NUMERIC(8, 2),
    total_amount            NUMERIC(14, 2) NOT NULL CHECK (total_amount >= 0),
    shipping_amount         NUMERIC(14, 2) NOT NULL CHECK (shipping_amount >= 0),
    paid_amount             NUMERIC(14, 2) NOT NULL DEFAULT 0 CHECK (paid_amount >= 0),
    is_delivered            BOOLEAN NOT NULL DEFAULT FALSE,
    is_delayed              BOOLEAN NOT NULL DEFAULT FALSE,
    dw_updated_at           TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Zero-downtime constraint rollout demo (`NOT VALID` -> `VALIDATE CONSTRAINT`)
ALTER TABLE dw_mart.fact_order_fulfillment
    ADD CONSTRAINT chk_fulfillment_non_negative_lags
    CHECK (
        (days_to_ship IS NULL OR days_to_ship >= -1.0)
        AND (days_in_transit IS NULL OR days_in_transit >= 0)
    ) NOT VALID;

ALTER TABLE dw_mart.fact_order_fulfillment
    VALIDATE CONSTRAINT chk_fulfillment_non_negative_lags;

-- 6C. Periodic Snapshot Fact (Daily Category Revenue + Semi-Additive Backlog)
CREATE TABLE dw_mart.fact_daily_category_snapshot (
    snapshot_date_fk                INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    root_category_name              VARCHAR(100) NOT NULL,
    daily_order_count               INT NOT NULL DEFAULT 0 CHECK (daily_order_count >= 0),
    daily_units_sold                INT NOT NULL DEFAULT 0 CHECK (daily_units_sold >= 0),
    daily_net_sales_amount          NUMERIC(14, 2) NOT NULL DEFAULT 0 CHECK (daily_net_sales_amount >= 0),
    daily_gross_margin_amount       NUMERIC(14, 2) NOT NULL DEFAULT 0,
    -- Semi-additive: valid to SUM across categories on a day, NEVER across dates!
    open_orders_backlog_cnt         INT NOT NULL DEFAULT 0 CHECK (open_orders_backlog_cnt >= 0),
    open_orders_backlog_amount      NUMERIC(14, 2) NOT NULL DEFAULT 0 CHECK (open_orders_backlog_amount >= 0),
    dw_refreshed_at                 TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (snapshot_date_fk, root_category_name)
);

-- 6D. Factless Fact (Customer Interaction Events + JSONB Metadata)
CREATE TABLE dw_mart.fact_customer_events (
    customer_event_sk   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_id            UUID NOT NULL UNIQUE,
    event_date_fk       INT NOT NULL REFERENCES dw_mart.dim_date(date_key) ON DELETE RESTRICT,
    customer_sk         BIGINT NOT NULL REFERENCES dw_mart.dim_customer_scd2(customer_sk) ON DELETE RESTRICT,
    session_id          UUID NOT NULL,
    event_type          VARCHAR(50) NOT NULL,
    device_type         VARCHAR(30) NOT NULL,
    platform            VARCHAR(30) NOT NULL,
    traffic_source      VARCHAR(50) NOT NULL,
    event_timestamp     TIMESTAMPTZ NOT NULL,
    metadata_jsonb      JSONB NOT NULL DEFAULT '{}'::jsonb,
    event_cnt           SMALLINT NOT NULL DEFAULT 1 CHECK (event_cnt = 1)
);

-- ----------------------------------------------------------------------------
-- 7. SCD2 + DIMENSIONAL ETL PROCEDURES (SQL `MERGE` & POINT-IN-TIME LOAD)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE dw_tx.sp_merge_scd2_customers(p_batch_id INT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0        TIMESTAMPTZ := clock_timestamp();
    v_t1_cnt    BIGINT := 0;
    v_close_cnt BIGINT := 0;
    v_ins_cnt   BIGINT := 0;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('dw_tx.sp_merge_scd2_customers'));

    -- Step 1: Type 1 overwrite for unchanged Type 2 hash (email/phone/name typo fix)
    UPDATE dw_mart.dim_customer_scd2 d
    SET full_name        = s.full_name,
        first_name       = s.first_name,
        last_name        = s.last_name,
        email_normalized = s.email_normalized,
        phone            = s.phone,
        dw_updated_at    = NOW()
    FROM dw_tx.v_tx_customers_batch_prepared s
    WHERE s.batch_id = p_batch_id
      AND d.customer_id = s.customer_id
      AND d.is_current = TRUE
      AND d.scd2_attr_hash = s.scd2_attr_hash
      AND (
          d.email_normalized IS DISTINCT FROM s.email_normalized
          OR d.phone IS DISTINCT FROM s.phone
          OR d.full_name IS DISTINCT FROM s.full_name
      );
    GET DIAGNOSTICS v_t1_cnt = ROW_COUNT;

    -- Step 2: Close existing current version where tracked Type 2 attributes changed
    UPDATE dw_mart.dim_customer_scd2 d
    SET effective_to  = s.ingested_at,
        is_current    = FALSE,
        dw_updated_at = NOW()
    FROM dw_tx.v_tx_customers_batch_prepared s
    WHERE s.batch_id = p_batch_id
      AND d.customer_id = s.customer_id
      AND d.is_current = TRUE
      AND d.scd2_attr_hash <> s.scd2_attr_hash;
    GET DIAGNOSTICS v_close_cnt = ROW_COUNT;

    -- Step 3: Insert new entities (v1 from 1900-01-01) & newly closed entities (v2+)
    WITH max_versions AS (
        SELECT customer_id, MAX(version_number) AS max_ver
        FROM dw_mart.dim_customer_scd2
        GROUP BY customer_id
    )
    INSERT INTO dw_mart.dim_customer_scd2 (
        customer_id, customer_code, date_of_birth, signup_date,
        full_name, first_name, last_name, email_normalized, phone,
        customer_status, address_line_1, city, state, postal_code, country,
        scd2_attr_hash, version_number, effective_from, effective_to, is_current
    )
    SELECT
        s.customer_id, s.customer_code, s.date_of_birth, s.signup_date,
        s.full_name, s.first_name, s.last_name, s.email_normalized, s.phone,
        s.customer_status, s.address_line_1, s.city, s.state, s.postal_code, s.country,
        s.scd2_attr_hash,
        COALESCE(mv.max_ver, 0) + 1 AS new_version,
        CASE
            WHEN COALESCE(mv.max_ver, 0) = 0 THEN '1900-01-01 00:00:00+00'::timestamptz
            ELSE s.ingested_at
        END AS effective_from,
        NULL,
        TRUE
    FROM dw_tx.v_tx_customers_batch_prepared s
    LEFT JOIN max_versions mv ON s.customer_id = mv.customer_id
    WHERE s.batch_id = p_batch_id
      AND NOT EXISTS (
          SELECT 1 FROM dw_mart.dim_customer_scd2 d
          WHERE d.customer_id = s.customer_id AND d.is_current = TRUE
      );
    GET DIAGNOSTICS v_ins_cnt = ROW_COUNT;

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (
        p_batch_id, 'TRANSFORM', 'sp_merge_scd2_customers', 'SUCCEEDED', v_t1_cnt + v_close_cnt + v_ins_cnt,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        FORMAT('type1_updates=%s, scd2_closed=%s, scd2_inserted=%s', v_t1_cnt, v_close_cnt, v_ins_cnt),
        v_t0, clock_timestamp()
    );
END;
$$;

CREATE OR REPLACE PROCEDURE dw_tx.sp_merge_scd2_products(p_batch_id INT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0        TIMESTAMPTZ := clock_timestamp();
    v_close_cnt BIGINT := 0;
    v_ins_cnt   BIGINT := 0;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('dw_tx.sp_merge_scd2_products'));

    UPDATE dw_mart.dim_product_scd2 d
    SET effective_to  = s.ingested_at,
        is_current    = FALSE,
        dw_updated_at = NOW()
    FROM dw_tx.v_tx_products_batch_prepared s
    WHERE s.batch_id = p_batch_id
      AND d.product_id = s.product_id
      AND d.is_current = TRUE
      AND d.scd2_attr_hash <> s.scd2_attr_hash;
    GET DIAGNOSTICS v_close_cnt = ROW_COUNT;

    WITH max_versions AS (
        SELECT product_id, MAX(version_number) AS max_ver
        FROM dw_mart.dim_product_scd2
        GROUP BY product_id
    )
    INSERT INTO dw_mart.dim_product_scd2 (
        product_id, sku, product_name, brand, launch_date,
        category_name, root_category_name, category_path, hierarchy_depth,
        cost_price, current_list_price, product_status,
        scd2_attr_hash, version_number, effective_from, effective_to, is_current
    )
    SELECT
        s.product_id, s.sku, s.product_name, s.brand, s.launch_date,
        s.category_name, s.root_category_name, s.category_path, s.hierarchy_depth,
        s.cost_price, s.current_list_price, s.product_status,
        s.scd2_attr_hash,
        COALESCE(mv.max_ver, 0) + 1 AS new_version,
        CASE
            WHEN COALESCE(mv.max_ver, 0) = 0 THEN '1900-01-01 00:00:00+00'::timestamptz
            ELSE s.ingested_at
        END AS effective_from,
        NULL,
        TRUE
    FROM dw_tx.v_tx_products_batch_prepared s
    LEFT JOIN max_versions mv ON s.product_id = mv.product_id
    WHERE s.batch_id = p_batch_id
      AND NOT EXISTS (
          SELECT 1 FROM dw_mart.dim_product_scd2 d
          WHERE d.product_id = s.product_id AND d.is_current = TRUE
      );
    GET DIAGNOSTICS v_ins_cnt = ROW_COUNT;

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (
        p_batch_id, 'TRANSFORM', 'sp_merge_scd2_products', 'SUCCEEDED', v_close_cnt + v_ins_cnt,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        FORMAT('scd2_closed=%s, scd2_inserted=%s', v_close_cnt, v_ins_cnt),
        v_t0, clock_timestamp()
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. MASTER DIMENSIONAL BATCH LOADER (`MERGE` + SCD2 POINT-IN-TIME FACTS)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE dw_mart.sp_load_dimensional_batch(p_batch_id INT)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0        TIMESTAMPTZ := clock_timestamp();
    v_wh_cnt    BIGINT := 0;
    v_line_cnt  BIGINT := 0;
    v_ful_cnt   BIGINT := 0;
    v_snap_cnt  BIGINT := 0;
    v_evt_cnt   BIGINT := 0;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtext('dw_mart.sp_load_dimensional_batch'));

    -- A. Seed Category SLA Targets (demonstrating UNIQUE NULLS NOT DISTINCT)
    INSERT INTO dw_mart.dim_category_targets (root_category_name, country, target_margin_pct, max_ship_sla_days)
    SELECT DISTINCT root_category_name, NULL::VARCHAR(100), 25.00, 2.00
    FROM dw_tx.v_tx_category_hierarchy
    ON CONFLICT ON CONSTRAINT uq_category_target_country DO NOTHING;

    -- B. SCD Type 1 Warehouse MERGE (SQL Standard MERGE - PG 15+)
    WITH ranked_wh AS (
        SELECT
            w.*,
            ROW_NUMBER() OVER (ORDER BY w.warehouse_code) AS default_rank
        FROM dw_stg.v_stg_warehouses_latest w
    )
    MERGE INTO dw_mart.dim_warehouse AS tgt
    USING ranked_wh AS src
    ON tgt.warehouse_id = src.warehouse_id
    WHEN MATCHED THEN
        UPDATE SET
            warehouse_name = src.warehouse_name,
            city           = src.city,
            state          = src.state,
            country        = src.country,
            capacity       = src.capacity,
            dw_updated_at  = NOW()
    WHEN NOT MATCHED THEN
        INSERT (warehouse_id, warehouse_code, warehouse_name, city, state, country, capacity, routing_rank)
        VALUES (src.warehouse_id, src.warehouse_code, src.warehouse_name, src.city, src.state, src.country, src.capacity, src.default_rank);
    GET DIAGNOSTICS v_wh_cnt = ROW_COUNT;

    -- C. SCD Type 2 Customer & Product Dimensions
    CALL dw_tx.sp_merge_scd2_customers(p_batch_id);
    CALL dw_tx.sp_merge_scd2_products(p_batch_id);

    -- D. Transaction Fact (`fact_sales_order_lines`) with Point-in-Time SCD2 SK Joins
    INSERT INTO dw_mart.fact_sales_order_lines (
        order_date_fk, customer_sk, product_sk,
        order_id, order_number, order_item_id, order_status, currency, order_timestamp,
        quantity, unit_price, line_gross_amount, line_discount_amount,
        net_sales_amount, cost_amount, gross_margin_amount,
        allocated_tax_amount, allocated_shipping_amount
    )
    SELECT
        COALESCE(dd.date_key, -1)       AS order_date_fk,
        COALESCE(c.customer_sk, -1)     AS customer_sk,
        COALESCE(p.product_sk, -1)      AS product_sk,
        ol.order_id,
        ol.order_number,
        ol.order_item_id,
        ol.order_status,
        ol.currency,
        ol.order_timestamp,
        ol.quantity,
        ol.unit_price,
        ol.line_gross_amount,
        ol.line_discount_amount,
        ol.net_sales_amount,
        ROUND(ol.quantity * COALESCE(p.cost_price, 0.00), 2)                        AS cost_amount,
        ROUND(ol.net_sales_amount - (ol.quantity * COALESCE(p.cost_price, 0.00)), 2) AS gross_margin_amount,
        ol.allocated_tax_amount,
        ol.allocated_shipping_amount
    FROM dw_tx.v_tx_order_lines_batch ol
    LEFT JOIN dw_mart.dim_date dd
        ON ol.order_date_key = dd.date_key
    LEFT JOIN dw_mart.dim_customer_scd2 c
        ON ol.customer_id = c.customer_id
       AND ol.order_timestamp >= c.effective_from
       AND ol.order_timestamp < COALESCE(c.effective_to, 'infinity'::timestamptz)
    LEFT JOIN dw_mart.dim_product_scd2 p
        ON ol.product_id = p.product_id
       AND ol.order_timestamp >= p.effective_from
       AND ol.order_timestamp < COALESCE(p.effective_to, 'infinity'::timestamptz)
    WHERE ol.batch_id = p_batch_id
    ON CONFLICT (order_item_id, order_date_fk)
    DO UPDATE SET
        order_status              = EXCLUDED.order_status,
        net_sales_amount          = EXCLUDED.net_sales_amount,
        cost_amount               = EXCLUDED.cost_amount,
        gross_margin_amount       = EXCLUDED.gross_margin_amount,
        allocated_tax_amount      = EXCLUDED.allocated_tax_amount,
        allocated_shipping_amount = EXCLUDED.allocated_shipping_amount,
        dw_loaded_at              = NOW();
    GET DIAGNOSTICS v_line_cnt = ROW_COUNT;

    -- E. Accumulating Snapshot Fact (`fact_order_fulfillment`) via MERGE
    MERGE INTO dw_mart.fact_order_fulfillment AS tgt
    USING (
        SELECT
            f.*,
            COALESCE(c.customer_sk, -1) AS customer_sk,
            COALESCE(w.warehouse_sk, -1) AS warehouse_sk,
            COALESCE(od.date_key, -1) AS safe_order_date_fk,
            COALESCE(pd.date_key, -1) AS safe_payment_date_fk,
            COALESCE(sd.date_key, -1) AS safe_shipped_date_fk,
            COALESCE(dd.date_key, -1) AS safe_delivered_date_fk
        FROM dw_tx.v_tx_order_fulfillment_batch f
        LEFT JOIN dw_mart.dim_customer_scd2 c
            ON f.customer_id = c.customer_id
           AND f.order_timestamp >= c.effective_from
           AND f.order_timestamp < COALESCE(c.effective_to, 'infinity'::timestamptz)
        LEFT JOIN dw_mart.dim_warehouse w ON f.warehouse_id = w.warehouse_id
        LEFT JOIN dw_mart.dim_date od ON f.order_date_key = od.date_key
        LEFT JOIN dw_mart.dim_date pd ON f.payment_date_key = pd.date_key
        LEFT JOIN dw_mart.dim_date sd ON f.shipped_date_key = sd.date_key
        LEFT JOIN dw_mart.dim_date dd ON f.delivered_date_key = dd.date_key
        WHERE f.batch_id = p_batch_id
    ) AS src
    ON tgt.order_id = src.order_id
    WHEN MATCHED THEN
        UPDATE SET
            order_status          = src.order_status,
            latest_payment_method = src.latest_payment_method,
            latest_payment_status = src.latest_payment_status,
            payment_attempts      = src.payment_attempts,
            payment_date_fk       = src.safe_payment_date_fk,
            warehouse_sk          = src.warehouse_sk,
            carrier               = src.carrier,
            tracking_number       = src.tracking_number,
            shipment_status       = src.shipment_status,
            shipped_date_fk       = src.safe_shipped_date_fk,
            delivered_date_fk     = src.safe_delivered_date_fk,
            delivery_event_count  = src.delivery_event_count,
            days_to_ship          = src.days_to_ship,
            days_in_transit       = src.days_in_transit,
            total_delivery_days   = src.total_delivery_days,
            paid_amount           = src.paid_amount,
            is_delivered          = src.is_delivered,
            is_delayed            = src.is_delayed,
            dw_updated_at         = NOW()
    WHEN NOT MATCHED THEN
        INSERT (
            order_id, order_number, customer_sk, warehouse_sk,
            order_date_fk, payment_date_fk, shipped_date_fk, delivered_date_fk,
            order_status, latest_payment_method, latest_payment_status, payment_attempts,
            carrier, tracking_number, shipment_status, delivery_event_count,
            days_to_ship, days_in_transit, total_delivery_days,
            total_amount, shipping_amount, paid_amount, is_delivered, is_delayed
        ) VALUES (
            src.order_id, src.order_number, src.customer_sk, src.warehouse_sk,
            src.safe_order_date_fk, src.safe_payment_date_fk, src.safe_shipped_date_fk, src.safe_delivered_date_fk,
            src.order_status, src.latest_payment_method, src.latest_payment_status, src.payment_attempts,
            src.carrier, src.tracking_number, src.shipment_status, src.delivery_event_count,
            src.days_to_ship, src.days_in_transit, src.total_delivery_days,
            src.total_amount, src.shipping_amount, src.paid_amount, src.is_delivered, src.is_delayed
        );
    GET DIAGNOSTICS v_ful_cnt = ROW_COUNT;

    -- F. Factless Event Fact (`fact_customer_events`) with Point-in-Time Customer SK
    INSERT INTO dw_mart.fact_customer_events (
        event_id, event_date_fk, customer_sk, session_id, event_type,
        device_type, platform, traffic_source, event_timestamp, metadata_jsonb
    )
    SELECT
        e.event_id,
        COALESCE(dd.date_key, -1)   AS event_date_fk,
        COALESCE(c.customer_sk, -1) AS customer_sk,
        e.session_id,
        e.event_type,
        e.device_type,
        e.platform,
        e.traffic_source,
        e.event_timestamp,
        e.metadata_jsonb
    FROM dw_stg.stg_customer_events_batch e
    LEFT JOIN dw_mart.dim_date dd
        ON TO_CHAR(e.event_timestamp AT TIME ZONE 'Asia/Kolkata', 'YYYYMMDD')::INT = dd.date_key
    LEFT JOIN dw_mart.dim_customer_scd2 c
        ON e.customer_id = c.customer_id
       AND e.event_timestamp >= c.effective_from
       AND e.event_timestamp < COALESCE(c.effective_to, 'infinity'::timestamptz)
    WHERE e.batch_id = p_batch_id
    ON CONFLICT (event_id) DO NOTHING;
    GET DIAGNOSTICS v_evt_cnt = ROW_COUNT;

    -- G. Periodic Snapshot Fact (`fact_daily_category_snapshot`) Rebuild
    -- Computes daily additive sales alongside semi-additive open backlog via
    -- O(N log N) sweep-line running sums (+1 on order date, -1 on delivery date).
    WITH date_bounds AS (
        SELECT
            MIN(order_date_fk) AS min_dk,
            MAX(order_date_fk) AS max_dk
        FROM dw_mart.fact_sales_order_lines
    ),
    active_dates AS (
        SELECT d.date_key AS snapshot_date_fk
        FROM dw_mart.dim_date d
        CROSS JOIN date_bounds b
        WHERE d.date_key BETWEEN b.min_dk AND b.max_dk
    ),
    root_cats AS (
        SELECT DISTINCT root_category_name
        FROM dw_mart.dim_product_scd2
        WHERE product_sk > 0
    ),
    daily_sales AS (
        SELECT
            f.order_date_fk AS snapshot_date_fk,
            p.root_category_name,
            COUNT(DISTINCT f.order_id) AS daily_order_count,
            SUM(f.quantity)            AS daily_units_sold,
            SUM(f.net_sales_amount)    AS daily_net_sales_amount,
            SUM(f.gross_margin_amount) AS daily_gross_margin_amount
        FROM dw_mart.fact_sales_order_lines f
        JOIN dw_mart.dim_product_scd2 p ON f.product_sk = p.product_sk
        WHERE f.order_status NOT IN ('cancelled', 'refunded')
        GROUP BY f.order_date_fk, p.root_category_name
    ),
    order_cat_lines AS (
        SELECT
            f.order_id,
            p.root_category_name,
            f.order_date_fk,
            ful.delivered_date_fk,
            SUM(f.net_sales_amount) AS cat_order_net_amount
        FROM dw_mart.fact_sales_order_lines f
        JOIN dw_mart.dim_product_scd2 p ON f.product_sk = p.product_sk
        JOIN dw_mart.fact_order_fulfillment ful ON f.order_id = ful.order_id
        WHERE f.order_status NOT IN ('cancelled', 'refunded')
          AND (ful.delivered_date_fk = -1 OR ful.delivered_date_fk > f.order_date_fk)
        GROUP BY f.order_id, p.root_category_name, f.order_date_fk, ful.delivered_date_fk
    ),
    backlog_events AS (
        SELECT order_date_fk AS event_date_fk, root_category_name, 1 AS cnt_delta, cat_order_net_amount AS amt_delta
        FROM order_cat_lines
        UNION ALL
        SELECT delivered_date_fk AS event_date_fk, root_category_name, -1 AS cnt_delta, -cat_order_net_amount AS amt_delta
        FROM order_cat_lines
        WHERE delivered_date_fk <> -1
    ),
    backlog_daily_deltas AS (
        SELECT
            event_date_fk,
            root_category_name,
            SUM(cnt_delta) AS day_cnt_delta,
            SUM(amt_delta) AS day_amt_delta
        FROM backlog_events
        GROUP BY event_date_fk, root_category_name
    ),
    daily_backlog AS (
        SELECT
            ad.snapshot_date_fk,
            rc.root_category_name,
            SUM(COALESCE(bdd.day_cnt_delta, 0)) OVER (
                PARTITION BY rc.root_category_name
                ORDER BY ad.snapshot_date_fk
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS open_orders_backlog_cnt,
            SUM(COALESCE(bdd.day_amt_delta, 0.00)) OVER (
                PARTITION BY rc.root_category_name
                ORDER BY ad.snapshot_date_fk
                ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
            ) AS open_orders_backlog_amount
        FROM active_dates ad
        CROSS JOIN root_cats rc
        LEFT JOIN backlog_daily_deltas bdd
            ON ad.snapshot_date_fk = bdd.event_date_fk
           AND rc.root_category_name = bdd.root_category_name
    )
    INSERT INTO dw_mart.fact_daily_category_snapshot (
        snapshot_date_fk, root_category_name,
        daily_order_count, daily_units_sold, daily_net_sales_amount, daily_gross_margin_amount,
        open_orders_backlog_cnt, open_orders_backlog_amount
    )
    SELECT
        db.snapshot_date_fk,
        db.root_category_name,
        COALESCE(ds.daily_order_count, 0),
        COALESCE(ds.daily_units_sold, 0),
        COALESCE(ds.daily_net_sales_amount, 0.00),
        COALESCE(ds.daily_gross_margin_amount, 0.00),
        GREATEST(db.open_orders_backlog_cnt, 0),
        GREATEST(db.open_orders_backlog_amount, 0.00)
    FROM daily_backlog db
    LEFT JOIN daily_sales ds
        ON db.snapshot_date_fk = ds.snapshot_date_fk
       AND db.root_category_name = ds.root_category_name
    ON CONFLICT (snapshot_date_fk, root_category_name)
    DO UPDATE SET
        daily_order_count          = EXCLUDED.daily_order_count,
        daily_units_sold           = EXCLUDED.daily_units_sold,
        daily_net_sales_amount     = EXCLUDED.daily_net_sales_amount,
        daily_gross_margin_amount  = EXCLUDED.daily_gross_margin_amount,
        open_orders_backlog_cnt    = EXCLUDED.open_orders_backlog_cnt,
        open_orders_backlog_amount = EXCLUDED.open_orders_backlog_amount,
        dw_refreshed_at            = NOW();
    GET DIAGNOSTICS v_snap_cnt = ROW_COUNT;

    INSERT INTO dw_audit.pipeline_run_log (batch_id, layer_name, step_name, status, rows_affected, duration_ms, notes, started_at, completed_at)
    VALUES (
        p_batch_id, 'MART', 'sp_load_dimensional_batch', 'SUCCEEDED',
        v_wh_cnt + v_line_cnt + v_ful_cnt + v_evt_cnt + v_snap_cnt,
        ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2),
        FORMAT('warehouses=%s, sales_lines=%s, fulfillment=%s, events=%s, snapshots=%s', v_wh_cnt, v_line_cnt, v_ful_cnt, v_evt_cnt, v_snap_cnt),
        v_t0, clock_timestamp()
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 9. EXECUTE INITIAL BATCH 1 END-TO-END (RAW -> STAGING -> TX -> MART)
-- ----------------------------------------------------------------------------
CALL dw_raw.sp_extract_oltp_batch(1);
CALL dw_stg.sp_load_staging_batch(1);
CALL dw_mart.sp_load_dimensional_batch(1);
