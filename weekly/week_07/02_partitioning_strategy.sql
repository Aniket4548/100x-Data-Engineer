-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 2
-- File: 02_partitioning_strategy.sql
-- Topic: Declarative Partitioning (RANGE, LIST), Pruning & Online Archival
-- ============================================================================
-- Prerequisites: Run `00_production_db_init.sql` and `01_constraints_fk_and_check.sql`.
--
-- Key Concepts Covered:
--   1. RANGE partitioning (`prod_core.orders` & `prod_core.order_items` monthly).
--   2. LIST partitioning (`prod_core.regional_inventory` by `region_code`).
--   3. Partition key rules: PRIMARY KEY / UNIQUE must include partition key.
--   4. Partitioned-to-Partitioned composite Foreign Keys.
--   5. Automatic index propagation to existing & newly attached partitions.
--   6. Partition Pruning (`enable_partition_pruning = on`).
--   7. Zero-downtime lifecycle archival (`DETACH PARTITION CONCURRENTLY` -> archive).
-- ============================================================================

SET search_path TO prod_core, public;

-- ----------------------------------------------------------------------------
-- 1. RANGE-PARTITIONED ORDERS TABLE (Monthly Time-Series Partitioning)
-- ----------------------------------------------------------------------------
-- Why Partition `orders`?
--   - Enables instant O(1) monthly archival/retention (`DETACH PARTITION` vs
--     expensive `DELETE` + `VACUUM` bloat).
--   - Keeps hot recent-month indexes resident in `shared_buffers`.
--   - Enables static (plan-time) and dynamic (run-time) partition pruning.

CREATE TABLE prod_core.orders (
    order_id         BIGINT GENERATED ALWAYS AS IDENTITY,
    customer_id      BIGINT NOT NULL
                     REFERENCES prod_core.customers(customer_id)
                     ON DELETE RESTRICT,
    warehouse_id     INT NOT NULL
                     REFERENCES prod_core.warehouses(warehouse_id)
                     ON DELETE RESTRICT,
    currency_code    CHAR(3) NOT NULL
                     REFERENCES prod_core.currencies(currency_code)
                     ON DELETE RESTRICT,
    order_status     VARCHAR(20) NOT NULL DEFAULT 'PENDING'
                     CHECK (order_status IN ('PENDING', 'PAID', 'SHIPPED', 'DELIVERED', 'CANCELLED', 'REFUNDED')),
    total_cents      BIGINT NOT NULL CHECK (total_cents >= 0),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    -- CRITICAL RULE: Partition key (`created_at`) MUST be part of PK / UNIQUE!
    PRIMARY KEY (order_id, created_at)
) PARTITION BY RANGE (created_at);

-- Propagated indexes: automatically created on every child partition!
CREATE INDEX idx_orders_customer_created ON prod_core.orders (customer_id, created_at DESC);
CREATE INDEX idx_orders_pending_status   ON prod_core.orders (created_at) WHERE order_status = 'PENDING';

-- Create monthly child partitions (2026-10 through 2027-02) + safety DEFAULT partition
CREATE TABLE prod_core.orders_2026_10 PARTITION OF prod_core.orders
    FOR VALUES FROM ('2026-10-01 00:00:00+00') TO ('2026-11-01 00:00:00+00');

CREATE TABLE prod_core.orders_2026_11 PARTITION OF prod_core.orders
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE prod_core.orders_2026_12 PARTITION OF prod_core.orders
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE prod_core.orders_2027_01 PARTITION OF prod_core.orders
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE prod_core.orders_default PARTITION OF prod_core.orders DEFAULT;

-- ----------------------------------------------------------------------------
-- 2. PARTITIONED CHILD TABLE WITH COMPOSITE FOREIGN KEY (`order_items`)
-- ----------------------------------------------------------------------------
CREATE TABLE prod_core.order_items (
    order_item_id     BIGINT GENERATED ALWAYS AS IDENTITY,
    order_id          BIGINT NOT NULL,
    order_created_at  TIMESTAMPTZ NOT NULL,
    product_id        BIGINT NOT NULL
                      REFERENCES prod_core.products(product_id)
                      ON DELETE RESTRICT,
    quantity          INT NOT NULL CHECK (quantity > 0),
    unit_price_cents  BIGINT NOT NULL CHECK (unit_price_cents > 0),
    PRIMARY KEY (order_item_id, order_created_at),
    CONSTRAINT fk_order_items_order FOREIGN KEY (order_id, order_created_at)
        REFERENCES prod_core.orders (order_id, created_at)
        ON DELETE CASCADE
) PARTITION BY RANGE (order_created_at);

CREATE INDEX idx_order_items_order   ON prod_core.order_items (order_id, order_created_at);
CREATE INDEX idx_order_items_product ON prod_core.order_items (product_id);

CREATE TABLE prod_core.order_items_2026_10 PARTITION OF prod_core.order_items
    FOR VALUES FROM ('2026-10-01 00:00:00+00') TO ('2026-11-01 00:00:00+00');

CREATE TABLE prod_core.order_items_2026_11 PARTITION OF prod_core.order_items
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE prod_core.order_items_2026_12 PARTITION OF prod_core.order_items
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE prod_core.order_items_2027_01 PARTITION OF prod_core.order_items
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

CREATE TABLE prod_core.order_items_default PARTITION OF prod_core.order_items DEFAULT;

-- ----------------------------------------------------------------------------
-- 3. LIST-PARTITIONED REGIONAL INVENTORY (By Fulfillment Region)
-- ----------------------------------------------------------------------------
-- LIST partitioning isolates regional data (for regional compliance/locality
-- or region-scoped queries and maintenance).

CREATE TABLE prod_core.regional_inventory (
    region_code   VARCHAR(10) NOT NULL CHECK (region_code IN ('NA', 'EU', 'APAC', 'LATAM')),
    warehouse_id  INT NOT NULL REFERENCES prod_core.warehouses(warehouse_id) ON DELETE RESTRICT,
    product_id    BIGINT NOT NULL REFERENCES prod_core.products(product_id) ON DELETE RESTRICT,
    stock_qty     INT NOT NULL DEFAULT 0 CHECK (stock_qty >= 0),
    reserved_qty  INT NOT NULL DEFAULT 0 CHECK (reserved_qty >= 0),
    updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_reserved_lte_stock CHECK (reserved_qty <= stock_qty),
    PRIMARY KEY (region_code, warehouse_id, product_id)
) PARTITION BY LIST (region_code);

CREATE TABLE prod_core.regional_inventory_na    PARTITION OF prod_core.regional_inventory FOR VALUES IN ('NA');
CREATE TABLE prod_core.regional_inventory_eu    PARTITION OF prod_core.regional_inventory FOR VALUES IN ('EU');
CREATE TABLE prod_core.regional_inventory_apac  PARTITION OF prod_core.regional_inventory FOR VALUES IN ('APAC');
CREATE TABLE prod_core.regional_inventory_latam PARTITION OF prod_core.regional_inventory FOR VALUES IN ('LATAM');

-- ----------------------------------------------------------------------------
-- 4. PARTITIONED AUDIT LOG + ZERO-DOWNTIME `DETACH CONCURRENTLY` ARCHIVAL
-- ----------------------------------------------------------------------------
CREATE TABLE prod_audit.event_log (
    event_id     BIGINT GENERATED ALWAYS AS IDENTITY,
    event_type   VARCHAR(60) NOT NULL,
    entity_type  VARCHAR(40) NOT NULL,
    entity_id    BIGINT NOT NULL,
    actor        VARCHAR(80) NOT NULL DEFAULT CURRENT_USER,
    payload      JSONB NOT NULL DEFAULT '{}'::jsonb,
    occurred_at  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (event_id, occurred_at)
) PARTITION BY RANGE (occurred_at);

CREATE INDEX idx_event_log_entity ON prod_audit.event_log (entity_type, entity_id, occurred_at DESC);

-- Historical partition (September 2026) + current partitions
CREATE TABLE prod_audit.event_log_2026_09 PARTITION OF prod_audit.event_log
    FOR VALUES FROM ('2026-09-01 00:00:00+00') TO ('2026-10-01 00:00:00+00');

CREATE TABLE prod_audit.event_log_2026_10 PARTITION OF prod_audit.event_log
    FOR VALUES FROM ('2026-10-01 00:00:00+00') TO ('2026-11-01 00:00:00+00');

CREATE TABLE prod_audit.event_log_2026_11 PARTITION OF prod_audit.event_log
    FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');

CREATE TABLE prod_audit.event_log_2026_12 PARTITION OF prod_audit.event_log
    FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');

CREATE TABLE prod_audit.event_log_2027_01 PARTITION OF prod_audit.event_log
    FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');

-- Note: We intentionally omit a `DEFAULT` partition on `prod_audit.event_log`!
-- Why? PostgreSQL forbids `DETACH PARTITION ... CONCURRENTLY` when a DEFAULT
-- partition exists (`cannot detach partitions concurrently when a default
-- partition exists`), and attaching a new monthly partition forces a full scan
-- of the DEFAULT partition under an ACCESS EXCLUSIVE lock. Pre-creating future
-- partitions via a scheduled Stored Procedure is the production best practice.

-- Insert a sample historical audit event into 2026-09, then detach it ONLINE
-- without blocking concurrent writes to active partitions, and move to prod_archive!
-- (Note: DETACH PARTITION CONCURRENTLY must run outside an explicit transaction block.)
INSERT INTO prod_audit.event_log (event_type, entity_type, entity_id, payload, occurred_at)
VALUES ('SYSTEM_BOOTSTRAP', 'SYSTEM', 0, '{"note": "September 2026 historical event"}', '2026-09-15 10:00:00+00');

ALTER TABLE prod_audit.event_log
    DETACH PARTITION prod_audit.event_log_2026_09 CONCURRENTLY;

ALTER TABLE prod_audit.event_log_2026_09
    SET SCHEMA prod_archive;

-- Inspect partition hierarchy via pg_inherits
SELECT
    parent.relname AS partitioned_table,
    child.relname  AS partition_name,
    pg_get_expr(child.relpartbound, child.oid) AS partition_bounds
FROM pg_inherits i
JOIN pg_class parent ON parent.oid = i.inhparent
JOIN pg_class child  ON child.oid  = i.inhrelid
JOIN pg_namespace n  ON n.oid = parent.relnamespace
WHERE n.nspname IN ('prod_core', 'prod_audit')
ORDER BY parent.relname, child.relname;
