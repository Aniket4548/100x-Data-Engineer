-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 6
-- File: 06_when_to_use_each_object_practice.sql
-- Topic: Practice — When Should Each Database Object Be Used?
-- ============================================================================
-- Prerequisites: Run `00` through `05` first.
--
-- Covers the core Week 7 PRACTICE question:
--   "When should each object be used — and when should it NOT be used?"
-- Provides an executable SQL Decision Matrix + practical comparison demos.
-- ============================================================================

SET search_path TO prod_core, prod_analytics, prod_audit, public;

-- ----------------------------------------------------------------------------
-- 1. MASTER OBJECT SELECTION DECISION MATRIX (EXECUTABLE REFERENCE)
-- ----------------------------------------------------------------------------
SELECT
    object_type   AS "Database Object",
    use_when      AS "Use When",
    avoid_when    AS "Avoid / Anti-Pattern When",
    prod_example  AS "Production Example in Week 7 DB"
FROM (
    VALUES
    (
        'Standard View',
        'Need live, always-fresh data, column/PII masking (`security_invoker=true`), or stable logical API over joins.',
        'Query involves heavy multi-million-row aggregations called on every page load (causes repeated full scans).',
        'prod_core.v_customer_public_profile'
    ),
    (
        'Materialized View',
        'Expensive aggregations/joins tolerate staleness (minutes/hours) and need sub-millisecond reads + indexes.',
        'Consumers require real-time read-after-write consistency, or table has no unique key for `CONCURRENTLY` refresh.',
        'prod_analytics.mv_daily_revenue_by_region'
    ),
    (
        'Function (CREATE FUNCTION)',
        'Pure/reusable expression logic (`IMMUTABLE`/`STABLE`) used inside SELECT, WHERE, indexes, or views.',
        'You need mid-loop `COMMIT`/`ROLLBACK` transaction control or multi-step batch orchestration.',
        'prod_core.fn_effective_unit_price()'
    ),
    (
        'Stored Procedure (CALL)',
        'Multi-step atomic workflows (`SECURITY DEFINER`), batch jobs needing periodic `COMMIT`, or partition DDL ops.',
        'Complex external API orchestration, branching business logic better tested/versioned in app services.',
        'prod_core.sp_batch_settle_pending_orders'
    ),
    (
        'Temporary Table',
        'Multi-step session-private ETL/analytics needing indexes + `ANALYZE` stats before subsequent joins.',
        'Simple single-query substeps (use CTE), or data must be shared across multiple concurrent workers.',
        'tmp_single_tx_calc (ON COMMIT DROP)'
    ),
    (
        'UNLOGGED Table',
        'High-speed shared staging/cache across sessions where raw data can be re-ingested if a crash occurs.',
        'Financial/transactional source-of-truth data, or data that MUST replicate to streaming read replicas.',
        'prod_audit.etl_staging_imports'
    ),
    (
        'Declarative Partitioning',
        'Tables >50-100 GB with time-series retention (`DETACH CONCURRENTLY`), or hot/cold working-set separation.',
        'Small tables (<10M rows) where a composite/BRIN/partial index solves latency without partition overhead.',
        'prod_core.orders (RANGE), regional_inventory (LIST)'
    ),
    (
        'CHECK Constraint',
        'Row-local domain or cross-column invariants (`valid_to > valid_from`, `balance >= 0`). Always pair with `NOT NULL`!',
        'Allowed values change frequently via admin UI (use FK lookup table), or validation spans multiple rows.',
        'chk_discount_window, chk_reserved_lte_stock'
    ),
    (
        'Foreign Key',
        'Enforcing referential integrity between entities (`ON DELETE RESTRICT/CASCADE`). Always index FK column!',
        'High-velocity append-only telemetry/logs ingesting out-of-order streams across decoupled microservices.',
        'fk_order_items_order, ledger_accounts.customer_id'
    ),
    (
        'Exclusion Constraint (EXCLUDE)',
        'Preventing overlapping intervals/ranges across rows (`&&`) atomically under concurrency.',
        'Simple scalar uniqueness (use cheaper B-Tree `UNIQUE` index instead of GiST).',
        'excl_no_overlapping_promo_per_product'
    )
) AS decision_matrix(object_type, use_when, avoid_when, prod_example);

-- ----------------------------------------------------------------------------
-- 2. PRACTICAL COMPARISON DEMO A: PARTITION PRUNING IN ACTION
-- ----------------------------------------------------------------------------
-- Observe in EXPLAIN how querying a single month on `prod_core.orders` prunes
-- away all non-matching partitions at plan time!
EXPLAIN (COSTS OFF)
SELECT order_id, customer_id, total_cents
FROM prod_core.orders
WHERE created_at >= '2026-12-01 00:00:00+00'
  AND created_at <  '2027-01-01 00:00:00+00';

-- And on LIST-partitioned `regional_inventory`, filtering `region_code = 'EU'`
-- touches ONLY `regional_inventory_eu`!
EXPLAIN (COSTS OFF)
SELECT warehouse_id, product_id, stock_qty
FROM prod_core.regional_inventory
WHERE region_code = 'EU';

-- ----------------------------------------------------------------------------
-- 3. PRACTICAL COMPARISON DEMO B: CHECK vs FK LOOKUP vs TRIGGER
-- ----------------------------------------------------------------------------
-- Rule of Thumb:
--   1. Static small enum that rarely changes & needs zero extra join -> CHECK
--      (e.g. `order_status IN ('PENDING','PAID','SHIPPED',...)`)
--   2. Dynamic catalog with attributes (decimals, active flags) -> FK Table
--      (e.g. `currencies` table referenced by `products.currency_code`)
--   3. Cross-row / temporal overlap invariant -> EXCLUDE USING gist
--      (e.g. `product_promo_windows` non-overlapping `TSTZRANGE`)
--   4. Multi-table stateful side-effect or complex cross-row invariant ->
--      Prefer explicit Stored Procedure (`sp_place_order`) or `SERIALIZABLE` tx
--      over hidden Triggers whenever possible (explicit > implicit magic!).
SELECT
    conname AS constraint_name,
    CASE contype
        WHEN 'c' THEN 'CHECK'
        WHEN 'f' THEN 'FOREIGN KEY'
        WHEN 'p' THEN 'PRIMARY KEY'
        WHEN 'u' THEN 'UNIQUE'
        WHEN 'x' THEN 'EXCLUDE (GiST)'
    END AS constraint_kind,
    conrelid::regclass AS table_name,
    convalidated AS is_validated,
    pg_get_constraintdef(oid) AS definition
FROM pg_constraint
WHERE connamespace = 'prod_core'::regnamespace
ORDER BY conrelid::regclass::text, constraint_kind, constraint_name;
