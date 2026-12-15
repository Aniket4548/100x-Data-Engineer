-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 7
-- File: 07_production_db_build_and_seed.sql
-- Topic: Build — Populate, Operate & Inspect Production-Style PostgreSQL DB
-- ============================================================================
-- Prerequisites: Run `00` through `06` first.
-- Note: Must be executed outside an outer multi-statement transaction block
--       because Stored Procedures (`CALL`) invoke internal `COMMIT`.
-- ============================================================================

SET search_path TO prod_core, prod_analytics, prod_audit, public;

-- ----------------------------------------------------------------------------
-- 1. SEED REFERENCE DATA (CURRENCIES, WAREHOUSES, CUSTOMERS, PRODUCTS)
-- ----------------------------------------------------------------------------
INSERT INTO prod_core.currencies (currency_code, currency_name, minor_unit_decimals) VALUES
    ('USD', 'US Dollar', 2),
    ('EUR', 'Euro', 2),
    ('GBP', 'British Pound', 2),
    ('JPY', 'Japanese Yen', 0)
ON CONFLICT (currency_code) DO NOTHING;

INSERT INTO prod_core.warehouses (warehouse_code, region_code, city) VALUES
    ('WH-NA-EAST-01',   'NA',    'Newark'),
    ('WH-EU-CENTRAL-1', 'EU',    'Frankfurt'),
    ('WH-APAC-SG-01',   'APAC',  'Singapore'),
    ('WH-LATAM-SP-01',  'LATAM', 'Sao Paulo')
ON CONFLICT (warehouse_code) DO NOTHING;

INSERT INTO prod_core.customers (email, phone_e164, full_name, country_code, kyc_tier) VALUES
    ('alice.mercer@example.com',  '+14155550101', 'Alice Mercer',   'US', 'VIP'),
    ('lukas.weber@example.de',    '+493012345678', 'Lukas Weber',    'DE', 'VERIFIED'),
    ('claire.dubois@example.fr',  '+33142685500', 'Claire Dubois',  'FR', 'VIP'),
    ('kenji.sato@example.jp',     '+81312345678', 'Kenji Sato',     'JP', 'STANDARD'),
    ('sofia.silva@example.br',    NULL,           'Sofia Silva',    'BR', 'VERIFIED');

INSERT INTO prod_core.products (sku, product_name, category_code, base_price_cents, currency_code) VALUES
    ('SKU-GPU-5090',  'Compute GPU 32GB',       'HARDWARE',    199900, 'USD'),
    ('SKU-NVME-4TB',  'NVMe Gen5 4TB Enterprise','STORAGE',     44900, 'USD'),
    ('SKU-KBD-MECH',  'Ergonomic Mech Keyboard', 'PERIPHERALS', 17900, 'USD'),
    ('SKU-MON-4K32',  '32-inch 4K IPS Monitor',  'DISPLAY',     64900, 'USD');

-- Seed Discount Rules (global NULL country + country-specific override)
INSERT INTO prod_core.discount_rules (
    category_code, country_code, discount_pct, max_discount_cents, valid_from, valid_to, min_order_cents
) VALUES
    ('HARDWARE', NULL, 10.00, 25000, '2026-10-01 00:00:00+00', '2027-03-01 00:00:00+00', 50000),
    ('HARDWARE', 'DE', 12.50, 30000, '2026-10-01 00:00:00+00', '2027-03-01 00:00:00+00', 50000),
    ('STORAGE',  NULL, 15.00, 10000, '2026-10-01 00:00:00+00', '2027-03-01 00:00:00+00', 10000);

-- Seed Non-Overlapping Promotional Windows (protected by EXCLUDE USING gist)
INSERT INTO prod_core.product_promo_windows (product_id, promo_price_cents, effective_period, promo_label) VALUES
    (1, 179900, '[2026-11-20 00:00:00+00, 2026-12-02 00:00:00+00)', 'Black Friday Hardware Drop'),
    (1, 184900, '[2026-12-05 00:00:00+00, 2026-12-26 00:00:00+00)', 'Holiday Year-End Sale'),
    (2,  39900, '[2026-12-01 00:00:00+00, 2027-01-01 00:00:00+00)', 'December Storage Promo');

-- Seed Regional Inventory across LIST partitions
INSERT INTO prod_core.regional_inventory (region_code, warehouse_id, product_id, stock_qty, reserved_qty) VALUES
    ('NA',    1, 1, 100, 0),
    ('NA',    1, 2, 250, 0),
    ('EU',    2, 1,  80, 0),
    ('EU',    2, 3, 150, 0),
    ('APAC',  3, 2, 120, 0),
    ('APAC',  3, 4,  90, 0),
    ('LATAM', 4, 3,  60, 0);

-- ----------------------------------------------------------------------------
-- 2. OPERATE PROCEDURES: PARTITION PROVISIONING, ORDER PLACEMENT, SETTLEMENT
-- ----------------------------------------------------------------------------
-- Pre-create upcoming monthly partitions for 2027-02 .. 2027-04
CALL prod_core.sp_create_monthly_partitions('2027-02-01'::date, 3);

-- Place realistic orders across October, November, and December 2026 partitions
-- (Notice promo pricing automatically applies when order date falls in TSTZRANGE!)
CALL prod_core.sp_place_order(1, 1, 1, 2, NULL, '2026-10-15 14:20:00+00'); -- Base price 199900 * 2
CALL prod_core.sp_place_order(2, 2, 1, 1, NULL, '2026-11-25 09:00:00+00'); -- Black Friday promo 179900
CALL prod_core.sp_place_order(3, 2, 3, 3, NULL, '2026-12-08 11:30:00+00'); -- Peripherals 17900 * 3
CALL prod_core.sp_place_order(4, 3, 2, 4, NULL, '2026-12-09 10:15:00+00'); -- Dec Storage promo 39900 * 4
CALL prod_core.sp_place_order(1, 1, 2, 2, NULL, '2026-12-09 16:00:00+00'); -- Dec Storage promo 39900 * 2
CALL prod_core.sp_place_order(5, 4, 3, 2, NULL, '2027-01-05 18:45:00+00'); -- Jan partition

-- Batch settle all PENDING orders -> PAID in increments of 2 with intermediate COMMITs!
CALL prod_core.sp_batch_settle_pending_orders(2);

-- Refresh Materialized Views CONCURRENTLY and record telemetry
CALL prod_analytics.sp_refresh_analytics_matviews(TRUE);

-- ----------------------------------------------------------------------------
-- 3. INSPECT PRODUCTION VIEWS, MATERIALIZED VIEWS & AUDIT TELEMETRY
-- ----------------------------------------------------------------------------
SELECT * FROM prod_core.v_customer_public_profile ORDER BY customer_id;

SELECT * FROM prod_analytics.v_order_fulfillment_summary ORDER BY order_created_at, order_id;

SELECT * FROM prod_analytics.mv_daily_revenue_by_region ORDER BY order_day, region_code;

SELECT * FROM prod_analytics.mv_product_sales_leaderboard ORDER BY gross_sales_cents DESC;

SELECT * FROM prod_audit.matview_refresh_log ORDER BY refresh_id;

SELECT event_id, event_type, entity_type, entity_id, occurred_at
FROM prod_audit.event_log
ORDER BY occurred_at, event_id;
