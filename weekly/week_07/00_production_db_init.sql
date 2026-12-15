-- ============================================================================
-- 100x DATA ENGINEER: WEEK 7 — CHAPTER 0
-- File: 00_production_db_init.sql
-- Topic: Production-Style PostgreSQL Database Initialization & Layered Schemas
-- ============================================================================
-- Description:
-- Initializes a layered, production-style E-Commerce & Financial Ledger
-- database across four isolated schemas:
--   - `prod_core`      : Operational OLTP entities, constraints, partitions
--   - `prod_analytics` : Reporting views and concurrently-refreshable matviews
--   - `prod_audit`     : Append-only partitioned event logs & refresh telemetry
--   - `prod_archive`   : Detached historical partitions retained for compliance
--
-- Safe to re-run: drops and recreates ONLY the four `prod_*` schemas.
-- ============================================================================

DROP SCHEMA IF EXISTS prod_archive CASCADE;
DROP SCHEMA IF EXISTS prod_analytics CASCADE;
DROP SCHEMA IF EXISTS prod_audit CASCADE;
DROP SCHEMA IF EXISTS prod_core CASCADE;

CREATE SCHEMA prod_core;
CREATE SCHEMA prod_analytics;
CREATE SCHEMA prod_audit;
CREATE SCHEMA prod_archive;

-- Required for EXCLUDE USING gist combining scalar equality (`=`) with ranges (`&&`)
CREATE EXTENSION IF NOT EXISTS btree_gist;

SET search_path TO prod_core, public;

-- ----------------------------------------------------------------------------
-- 1. REFERENCE / DOMAIN TABLE: CURRENCIES
-- ----------------------------------------------------------------------------
CREATE TABLE prod_core.currencies (
    currency_code       CHAR(3) PRIMARY KEY
                        CHECK (currency_code ~ '^[A-Z]{3}$'),
    currency_name       VARCHAR(60) NOT NULL,
    minor_unit_decimals SMALLINT NOT NULL DEFAULT 2
                        CHECK (minor_unit_decimals BETWEEN 0 AND 4),
    is_active           BOOLEAN NOT NULL DEFAULT TRUE,
    created_at          TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 2. CUSTOMERS (Identity PK, Email Format Check, Soft-Delete Metadata)
-- ----------------------------------------------------------------------------
CREATE TABLE prod_core.customers (
    customer_id   BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    external_uuid UUID NOT NULL DEFAULT gen_random_uuid() UNIQUE,
    email         VARCHAR(160) NOT NULL
                  CHECK (email ~* '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'),
    phone_e164    VARCHAR(20)
                  CHECK (phone_e164 IS NULL OR phone_e164 ~ '^\+[1-9][0-9]{6,14}$'),
    full_name     VARCHAR(120) NOT NULL CHECK (LENGTH(TRIM(full_name)) >= 2),
    country_code  CHAR(2) NOT NULL CHECK (country_code ~ '^[A-Z]{2}$'),
    kyc_tier      VARCHAR(20) NOT NULL DEFAULT 'STANDARD'
                  CHECK (kyc_tier IN ('STANDARD', 'VERIFIED', 'VIP', 'SUSPENDED')),
    is_active     BOOLEAN NOT NULL DEFAULT TRUE,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    deleted_at    TIMESTAMPTZ,
    CONSTRAINT chk_customer_soft_delete CHECK (
        (is_active = TRUE AND deleted_at IS NULL)
        OR (is_active = FALSE)
    )
);

-- Case-insensitive email uniqueness for active accounts (partial functional index)
CREATE UNIQUE INDEX uq_customers_active_email
    ON prod_core.customers (LOWER(email))
    WHERE deleted_at IS NULL;

-- ----------------------------------------------------------------------------
-- 3. WAREHOUSES (Regional Fulfillment Hubs)
-- ----------------------------------------------------------------------------
CREATE TABLE prod_core.warehouses (
    warehouse_id   INT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    warehouse_code VARCHAR(20) NOT NULL UNIQUE
                   CHECK (warehouse_code ~ '^WH-[A-Z0-9-]+$'),
    region_code    VARCHAR(10) NOT NULL
                   CHECK (region_code IN ('NA', 'EU', 'APAC', 'LATAM')),
    city           VARCHAR(80) NOT NULL,
    is_active      BOOLEAN NOT NULL DEFAULT TRUE,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- ----------------------------------------------------------------------------
-- 4. PRODUCTS (Catalog with Currency FK & Positive Integer Cents Pricing)
-- ----------------------------------------------------------------------------
CREATE TABLE prod_core.products (
    product_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku               VARCHAR(50) NOT NULL UNIQUE,
    product_name      VARCHAR(150) NOT NULL,
    category_code     VARCHAR(40) NOT NULL,
    base_price_cents  BIGINT NOT NULL CHECK (base_price_cents > 0),
    currency_code     CHAR(3) NOT NULL
                      REFERENCES prod_core.currencies(currency_code)
                      ON DELETE RESTRICT
                      ON UPDATE CASCADE,
    discontinued_at   TIMESTAMPTZ,
    created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_products_currency ON prod_core.products (currency_code);
CREATE INDEX idx_products_category ON prod_core.products (category_code) WHERE discontinued_at IS NULL;
