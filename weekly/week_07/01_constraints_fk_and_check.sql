-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 1
-- File: 01_constraints_fk_and_check.sql
-- Topic: Constraints, Foreign Keys, Check Constraints & Exclusion Constraints
-- ============================================================================
-- Prerequisites: Run `00_production_db_init.sql` first.
--
-- Key Concepts Covered:
--   1. CHECK constraints: row-level invariants + 3-valued NULL trap.
--   2. UNIQUE NULLS NOT DISTINCT (PostgreSQL 15+) for nullable composite keys.
--   3. EXCLUDE USING gist for non-overlapping temporal promotional pricing.
--   4. Foreign Keys: ON DELETE RESTRICT vs CASCADE vs SET NULL + mandatory
--      indexes on FK columns + DEFERRABLE INITIALLY DEFERRED constraints.
--   5. Zero-downtime constraint rollout: `NOT VALID` -> `VALIDATE CONSTRAINT`.
-- ============================================================================

SET search_path TO prod_core, public;

-- ----------------------------------------------------------------------------
-- 1. CHECK CONSTRAINTS & `UNIQUE NULLS NOT DISTINCT` (PG 15+)
-- ----------------------------------------------------------------------------
-- Business Rule:
--   A discount rule can target a specific `(category_code, country_code)` OR act
--   as a global category fallback where `country_code IS NULL`.
--   Standard `UNIQUE (category_code, country_code)` treats NULLs as distinct,
--   allowing infinite duplicate global rules!
--   `UNIQUE NULLS NOT DISTINCT` enforces AT MOST ONE global rule per category.

CREATE TABLE prod_core.discount_rules (
    rule_id            INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    category_code      VARCHAR(40) NOT NULL,
    country_code       CHAR(2), -- NULL means global fallback rule for the category
    discount_pct       NUMERIC(5, 2) NOT NULL
                       CHECK (discount_pct > 0 AND discount_pct <= 80.00),
    max_discount_cents BIGINT
                       CHECK (max_discount_cents IS NULL OR max_discount_cents > 0),
    valid_from         TIMESTAMPTZ NOT NULL,
    valid_to           TIMESTAMPTZ NOT NULL,
    created_at         TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_discount_window CHECK (valid_to > valid_from),
    CONSTRAINT uq_discount_category_country UNIQUE NULLS NOT DISTINCT (category_code, country_code)
);

-- ----------------------------------------------------------------------------
-- 2. ZERO-DOWNTIME CONSTRAINT MIGRATION (`NOT VALID` -> `VALIDATE CONSTRAINT`)
-- ----------------------------------------------------------------------------
-- Anti-Pattern in Production:
--   `ALTER TABLE big_table ADD CONSTRAINT chk_x CHECK (...);`
--   Acquires `ACCESS EXCLUSIVE` lock for the ENTIRE full-table validation scan,
--   blocking all reads and writes!
--
-- Production Pattern:
--   Step A: Add column + `CHECK (...) NOT VALID` (instant metadata-only lock).
--   Step B: `VALIDATE CONSTRAINT` acquires only `SHARE UPDATE EXCLUSIVE`,
--           allowing concurrent SELECT/INSERT/UPDATE/DELETE during the scan!

ALTER TABLE prod_core.discount_rules
    ADD COLUMN min_order_cents BIGINT NOT NULL DEFAULT 0;

ALTER TABLE prod_core.discount_rules
    ADD CONSTRAINT chk_min_order_non_negative
    CHECK (min_order_cents >= 0) NOT VALID;

ALTER TABLE prod_core.discount_rules
    VALIDATE CONSTRAINT chk_min_order_non_negative;

-- ----------------------------------------------------------------------------
-- 3. EXCLUSION CONSTRAINT (`EXCLUDE USING gist`) FOR TEMPORAL INTEGRITY
-- ----------------------------------------------------------------------------
-- Business Rule:
--   A product can have multiple scheduled promotional prices over time, but
--   two promotional windows for the SAME `product_id` must NEVER overlap!
--   A UNIQUE constraint cannot express "no overlapping time ranges" — `EXCLUDE`
--   with `btree_gist` enforces it atomically under concurrent writes!

CREATE TABLE prod_core.product_promo_windows (
    promo_id          BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id        BIGINT NOT NULL
                      REFERENCES prod_core.products(product_id)
                      ON DELETE CASCADE,
    promo_price_cents BIGINT NOT NULL CHECK (promo_price_cents > 0),
    effective_period  TSTZRANGE NOT NULL CHECK (NOT isempty(effective_period)),
    promo_label       VARCHAR(80) NOT NULL,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT excl_no_overlapping_promo_per_product
        EXCLUDE USING gist (
            product_id WITH =,
            effective_period WITH &&
        )
);

CREATE INDEX idx_promo_windows_product ON prod_core.product_promo_windows (product_id);

-- ----------------------------------------------------------------------------
-- 4. FOREIGN KEYS: `ON DELETE` POLICIES & MANDATORY INDEXING
-- ----------------------------------------------------------------------------
-- Rule 1: Choose `ON DELETE` intentionally:
--   - `CASCADE`  for owned child value objects (addresses)
--   - `RESTRICT` for financial/audit history (ledger accounts, orders)
--   - `SET NULL` for optional attribution (referral / campaign)
-- Rule 2: PostgreSQL automatically indexes PK/UNIQUE targets, NOT FK columns!
--   Always index FK columns to prevent full table scans on parent DELETE/UPDATE.

CREATE TABLE prod_core.customer_addresses (
    address_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id   BIGINT NOT NULL
                  REFERENCES prod_core.customers(customer_id)
                  ON DELETE CASCADE,
    address_type  VARCHAR(20) NOT NULL CHECK (address_type IN ('BILLING', 'SHIPPING')),
    street_line   VARCHAR(160) NOT NULL,
    city          VARCHAR(80) NOT NULL,
    postal_code   VARCHAR(20) NOT NULL,
    country_code  CHAR(2) NOT NULL CHECK (country_code ~ '^[A-Z]{2}$'),
    is_default    BOOLEAN NOT NULL DEFAULT FALSE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- Essential FK index + partial unique index ensuring at most 1 default shipping address
CREATE INDEX idx_customer_addresses_customer ON prod_core.customer_addresses (customer_id);
CREATE UNIQUE INDEX uq_one_default_shipping_per_customer
    ON prod_core.customer_addresses (customer_id)
    WHERE address_type = 'SHIPPING' AND is_default = TRUE;

CREATE TABLE prod_core.ledger_accounts (
    ledger_account_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id       BIGINT NOT NULL
                      REFERENCES prod_core.customers(customer_id)
                      ON DELETE RESTRICT,
    currency_code     CHAR(3) NOT NULL
                      REFERENCES prod_core.currencies(currency_code)
                      ON DELETE RESTRICT,
    balance_cents     BIGINT NOT NULL DEFAULT 0 CHECK (balance_cents >= 0),
    updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT uq_ledger_customer_currency UNIQUE (customer_id, currency_code)
);

CREATE INDEX idx_ledger_accounts_customer ON prod_core.ledger_accounts (customer_id);

-- ----------------------------------------------------------------------------
-- 5. DEFERRABLE CONSTRAINTS & THE CHECK-NULL 3-VALUED LOGIC DEMO
-- ----------------------------------------------------------------------------
-- A) DEFERRABLE UNIQUE constraint allows atomic priority swapping inside 1 tx:
CREATE TABLE prod_core.warehouse_routing_priority (
    warehouse_id   INT PRIMARY KEY REFERENCES prod_core.warehouses(warehouse_id) ON DELETE CASCADE,
    priority_rank  INT NOT NULL CHECK (priority_rank > 0),
    CONSTRAINT uq_warehouse_priority_rank UNIQUE (priority_rank) DEFERRABLE INITIALLY DEFERRED
);

-- B) Demonstration of the 3-Valued NULL Trap on CHECK constraints:
--    `CHECK (amount > 0)` allows NULL because `(NULL > 0)` evaluates to UNKNOWN,
--    and CHECK only rejects rows where the expression evaluates to FALSE!
DO $$
DECLARE
    v_null_accepted BOOLEAN := FALSE;
BEGIN
    CREATE TEMP TABLE tmp_null_check_trap (
        id     INT PRIMARY KEY,
        amount INT CHECK (amount > 0) -- Missing NOT NULL!
    ) ON COMMIT DROP;

    INSERT INTO tmp_null_check_trap VALUES (1, NULL);
    v_null_accepted := TRUE;
    RAISE NOTICE 'CHECK NULL Trap Verified: CHECK (amount > 0) WITHOUT NOT NULL accepted NULL = %', v_null_accepted;
END $$;
