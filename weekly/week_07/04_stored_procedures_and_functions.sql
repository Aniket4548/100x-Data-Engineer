-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 4
-- File: 04_stored_procedures_and_functions.sql
-- Topic: Stored Procedures (CALL + Tx Control) vs Functions (IMMUTABLE/STABLE)
-- ============================================================================
-- Prerequisites: Run `00` through `03` first.
--
-- Key Concepts Covered:
--   1. `CREATE FUNCTION` (`IMMUTABLE` / `STABLE`) — composable in SQL SELECT/WHERE,
--      cannot execute COMMIT/ROLLBACK.
--   2. `CREATE PROCEDURE` (`CALL`) — supports explicit transaction control
--      (`COMMIT` / `ROLLBACK` per batch) for maintenance & batch workflows.
--   3. `SECURITY DEFINER` hardening (`SET search_path = pg_catalog, ...`) to
--      prevent search-path hijacking (`pg_temp` attack!).
--   4. Dynamic DDL with `format('%I', ...)` & `CREATE TABLE IF NOT EXISTS`.
-- ============================================================================

SET search_path TO prod_core, prod_analytics, prod_audit, public;

-- ----------------------------------------------------------------------------
-- 1. STABLE FUNCTION: EFFECTIVE PROMOTIONAL PRICE LOOKUP
-- ----------------------------------------------------------------------------
-- Why a FUNCTION (not a Procedure)?
--   We need to call `fn_effective_unit_price(product_id, now())` directly
--   inside `SELECT`, `INSERT`, or `VIEW` expressions and return a scalar BIGINT.
--   Marked `STABLE` because within a single statement it returns the same
--   result for the same arguments and performs read-only lookups.

CREATE OR REPLACE FUNCTION prod_core.fn_effective_unit_price(
    p_product_id BIGINT,
    p_at         TIMESTAMPTZ DEFAULT NOW()
)
RETURNS BIGINT
LANGUAGE SQL
STABLE
STRICT
AS $$
    SELECT COALESCE(
        (
            SELECT pw.promo_price_cents
            FROM prod_core.product_promo_windows pw
            WHERE pw.product_id = p_product_id
              AND pw.effective_period @> p_at
            LIMIT 1
        ),
        (
            SELECT p.base_price_cents
            FROM prod_core.products p
            WHERE p.product_id = p_product_id
        )
    );
$$;

-- ----------------------------------------------------------------------------
-- 2. SECURITY DEFINER PROCEDURE: ATOMIC ORDER PLACEMENT
-- ----------------------------------------------------------------------------
-- Security Hardening Rule:
--   Whenever using `SECURITY DEFINER`, ALWAYS pin `SET search_path` explicitly
--   (never include `pg_temp`!) so callers cannot shadow tables/functions.
--   Note: Procedures with `SET` / `SECURITY DEFINER` do not manage outer
--   transactions; the caller retains full atomic control.

CREATE OR REPLACE PROCEDURE prod_core.sp_place_order(
    IN    p_customer_id   BIGINT,
    IN    p_warehouse_id  INT,
    IN    p_product_id    BIGINT,
    IN    p_quantity      INT,
    INOUT p_order_id      BIGINT DEFAULT NULL,
    IN    p_created_at    TIMESTAMPTZ DEFAULT NOW()
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, prod_core, prod_audit
AS $$
DECLARE
    v_region_code     VARCHAR(10);
    v_currency_code   CHAR(3);
    v_unit_price      BIGINT;
    v_available_qty   INT;
    v_total_cents     BIGINT;
BEGIN
    IF p_quantity <= 0 THEN
        RAISE EXCEPTION 'Order quantity must be positive, got %', p_quantity
            USING ERRCODE = '22023';
    END IF;

    -- Resolve warehouse region
    SELECT region_code
    INTO STRICT v_region_code
    FROM prod_core.warehouses
    WHERE warehouse_id = p_warehouse_id AND is_active = TRUE;

    -- Resolve product currency & effective promotional price
    SELECT currency_code
    INTO STRICT v_currency_code
    FROM prod_core.products
    WHERE product_id = p_product_id AND discontinued_at IS NULL;

    v_unit_price := prod_core.fn_effective_unit_price(p_product_id, p_created_at);
    v_total_cents := v_unit_price * p_quantity;

    -- Lock inventory row deterministically to prevent overselling
    SELECT (stock_qty - reserved_qty)
    INTO v_available_qty
    FROM prod_core.regional_inventory
    WHERE region_code = v_region_code
      AND warehouse_id = p_warehouse_id
      AND product_id = p_product_id
    FOR UPDATE;

    IF v_available_qty IS NULL OR v_available_qty < p_quantity THEN
        RAISE EXCEPTION 'Insufficient inventory for product % in warehouse % (available=%, requested=%)',
            p_product_id, p_warehouse_id, COALESCE(v_available_qty, 0), p_quantity
            USING ERRCODE = 'P0001';
    END IF;

    -- Reserve inventory
    UPDATE prod_core.regional_inventory
    SET reserved_qty = reserved_qty + p_quantity,
        updated_at   = NOW()
    WHERE region_code = v_region_code
      AND warehouse_id = p_warehouse_id
      AND product_id = p_product_id;

    -- Insert partitioned order header & line item
    INSERT INTO prod_core.orders (
        customer_id, warehouse_id, currency_code, order_status, total_cents, created_at
    ) VALUES (
        p_customer_id, p_warehouse_id, v_currency_code, 'PENDING', v_total_cents, p_created_at
    )
    RETURNING order_id INTO p_order_id;

    INSERT INTO prod_core.order_items (
        order_id, order_created_at, product_id, quantity, unit_price_cents
    ) VALUES (
        p_order_id, p_created_at, p_product_id, p_quantity, v_unit_price
    );

    -- Emit structured audit event
    INSERT INTO prod_audit.event_log (event_type, entity_type, entity_id, payload, occurred_at)
    VALUES (
        'ORDER_CREATED',
        'ORDER',
        p_order_id,
        jsonb_build_object(
            'customer_id', p_customer_id,
            'warehouse_id', p_warehouse_id,
            'product_id', p_product_id,
            'quantity', p_quantity,
            'unit_price_cents', v_unit_price,
            'total_cents', v_total_cents
        ),
        p_created_at
    );
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. BATCH MAINTENANCE PROCEDURE WITH EXPLICIT `COMMIT` CONTROL
-- ----------------------------------------------------------------------------
-- Why a PROCEDURE (impossible in a Function)?
--   Only a PROCEDURE can execute `COMMIT` inside a loop!
--   Batching commits every N rows prevents giant single-transaction WAL spikes,
--   avoids holding locks on thousands of orders simultaneously, and lets
--   completed batches stay durable even if a later batch hits an error.

CREATE OR REPLACE PROCEDURE prod_core.sp_batch_settle_pending_orders(
    IN p_batch_size INT DEFAULT 25
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_settled_count INT;
    v_total_settled INT := 0;
BEGIN
    LOOP
        WITH batch AS (
            SELECT o.order_id, o.created_at
            FROM prod_core.orders o
            WHERE o.order_status = 'PENDING'
            ORDER BY o.created_at, o.order_id
            LIMIT p_batch_size
            FOR UPDATE SKIP LOCKED
        ),
        updated AS (
            UPDATE prod_core.orders o
            SET order_status = 'PAID'
            FROM batch b
            WHERE o.order_id = b.order_id
              AND o.created_at = b.created_at
            RETURNING o.order_id, o.created_at, o.total_cents
        )
        INSERT INTO prod_audit.event_log (event_type, entity_type, entity_id, payload, occurred_at)
        SELECT
            'ORDER_SETTLED',
            'ORDER',
            u.order_id,
            jsonb_build_object('total_cents', u.total_cents),
            NOW()
        FROM updated u;

        GET DIAGNOSTICS v_settled_count = ROW_COUNT;
        EXIT WHEN v_settled_count = 0;

        v_total_settled := v_total_settled + v_settled_count;
        -- Release batch locks & flush WAL incrementally!
        COMMIT;
    END LOOP;

    RAISE NOTICE 'Batch settlement complete: % orders transitioned PENDING -> PAID.', v_total_settled;
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. PARTITION MAINTENANCE PROCEDURE (PRE-CREATING MONTHLY PARTITIONS)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prod_core.sp_create_monthly_partitions(
    IN p_start_month DATE,
    IN p_num_months  INT DEFAULT 3
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_i          INT;
    v_m_start    TIMESTAMPTZ;
    v_m_end      TIMESTAMPTZ;
    v_suffix     TEXT;
BEGIN
    FOR v_i IN 0..(p_num_months - 1) LOOP
        v_m_start := (DATE_TRUNC('month', p_start_month)::date + (v_i || ' months')::interval)::timestamptz;
        v_m_end   := (DATE_TRUNC('month', p_start_month)::date + ((v_i + 1) || ' months')::interval)::timestamptz;
        v_suffix  := TO_CHAR(v_m_start AT TIME ZONE 'UTC', 'YYYY_MM');

        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS prod_core.%I PARTITION OF prod_core.orders FOR VALUES FROM (%L) TO (%L)',
            'orders_' || v_suffix, v_m_start, v_m_end
        );
        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS prod_core.%I PARTITION OF prod_core.order_items FOR VALUES FROM (%L) TO (%L)',
            'order_items_' || v_suffix, v_m_start, v_m_end
        );
        EXECUTE format(
            'CREATE TABLE IF NOT EXISTS prod_audit.%I PARTITION OF prod_audit.event_log FOR VALUES FROM (%L) TO (%L)',
            'event_log_' || v_suffix, v_m_start, v_m_end
        );
        COMMIT;
    END LOOP;
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. MATERIALIZED VIEW REFRESH & TELEMETRY PROCEDURE
-- ----------------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE prod_analytics.sp_refresh_analytics_matviews(
    IN p_concurrent BOOLEAN DEFAULT TRUE
)
LANGUAGE plpgsql
AS $$
DECLARE
    v_t0         TIMESTAMPTZ;
    v_duration   NUMERIC(10, 2);
    v_rows       BIGINT;
    v_mode       VARCHAR(20);
BEGIN
    v_mode := CASE WHEN p_concurrent THEN 'CONCURRENT' ELSE 'FULL' END;

    -- Commit any implicit snapshot before running CONCURRENTLY
    COMMIT;

    -- 1) Daily Revenue by Region
    v_t0 := clock_timestamp();
    IF p_concurrent THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY prod_analytics.mv_daily_revenue_by_region;
    ELSE
        REFRESH MATERIALIZED VIEW prod_analytics.mv_daily_revenue_by_region;
    END IF;
    v_duration := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    SELECT COUNT(*) INTO v_rows FROM prod_analytics.mv_daily_revenue_by_region;

    INSERT INTO prod_audit.matview_refresh_log (matview_name, refresh_mode, duration_ms, row_count)
    VALUES ('prod_analytics.mv_daily_revenue_by_region', v_mode, v_duration, v_rows);
    COMMIT;

    -- 2) Product Sales Leaderboard
    v_t0 := clock_timestamp();
    IF p_concurrent THEN
        REFRESH MATERIALIZED VIEW CONCURRENTLY prod_analytics.mv_product_sales_leaderboard;
    ELSE
        REFRESH MATERIALIZED VIEW prod_analytics.mv_product_sales_leaderboard;
    END IF;
    v_duration := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    SELECT COUNT(*) INTO v_rows FROM prod_analytics.mv_product_sales_leaderboard;

    INSERT INTO prod_audit.matview_refresh_log (matview_name, refresh_mode, duration_ms, row_count)
    VALUES ('prod_analytics.mv_product_sales_leaderboard', v_mode, v_duration, v_rows);
    COMMIT;
END;
$$;
