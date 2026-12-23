# 🚀 100x Data Engineer — Week 8

# Project 1: Analytics Warehouse (`Raw → Staging → Transformation → Dimensional Model → Analytical SQL`)

> **Target Audience:** Data Engineers consolidating Phase 1 (Weeks 0–7) into a production-grade, end-to-end PostgreSQL **Analytics Warehouse** — uniting Window Functions, Advanced SQL, SCD Type 2, Kimball Dimensional Modeling, Storage/Indexing Internals, Query Optimization, MVCC/Concurrency Safety, Partitioning, Constraints, Views, Materialized Views, and Stored Procedures.

---

## 📑 Table of Contents

1. [Project Charter & End-to-End Architecture](#1-project-charter--end-to-end-architecture)
   * 1.1 [Layered Pipeline Flow (`dw_raw` → `dw_stg` → `dw_tx` → `dw_mart` → `dw_analytics`)](#11-layered-pipeline-flow)
   * 1.2 [Schema Isolation & Source Data Profile (`100x` Database)](#12-schema-isolation--source-data-profile-100x-database)
2. [Week 1–7 Mastery Mapping Matrix](#2-week-17-mastery-mapping-matrix)
3. [Detailed Implementation Plan & Module Blueprint](#3-detailed-implementation-plan--module-blueprint)
   * 3.1 [Module 0: Warehouse Init & Audit Observability (`dw_audit`, `dw_tx.tx_etl_queue`)](#31-module-0-warehouse-init--audit-observability)
   * 3.2 [Module 1: Raw Landing & Incremental CDC (`dw_raw`)](#32-module-1-raw-landing--incremental-cdc)
   * 3.3 [Module 2: WAL-Free Staging & Normalization (`dw_stg`)](#33-module-2-wal-free-staging--normalization)
   * 3.4 [Module 3: Transformations & SCD Type 2 Pipelines (`dw_tx`)](#34-module-3-transformations--scd-type-2-pipelines)
   * 3.5 [Module 4: Kimball Star Schema, Partitioning & Constraints (`dw_mart`)](#35-module-4-kimball-star-schema-partitioning--constraints)
   * 3.6 [Module 5: Indexing Internals, Extended Stats & Query Optimization](#36-module-5-indexing-internals-extended-stats--query-optimization)
   * 3.7 [Module 6: Analytical SQL Pack, Serving Objects & Data Reconciliation (`dw_analytics`)](#37-module-6-analytical-sql-pack-serving-objects--data-reconciliation)
   * 3.8 [Module 7: Automated Build, CDC Simulation & Verification Suite](#38-module-7-automated-build-cdc-simulation--verification-suite)
4. [Grain, Additivity & Integrity Contracts](#4-grain-additivity--integrity-contracts)
5. [SCD Type 2 Design & Point-in-Time (`AS OF`) Guarantees](#5-scd-type-2-design--point-in-time-as-of-guarantees)
6. [Storage, Indexing & Optimization Benchmark Plan](#6-storage-indexing--optimization-benchmark-plan)
7. [Verification Runbook & Acceptance Criteria](#7-verification-runbook--acceptance-criteria)
8. [Observed Build, Benchmark & Verification Results](#8-observed-build-benchmark--verification-results)

---

# 1. Project Charter & End-to-End Architecture

In Weeks 1 through 7, every database engineering capability was studied in isolation. **Week 8** integrates all seven weeks into a single, repeatable, idempotent **Analytics Warehouse** inside the live `100x` PostgreSQL database, ingesting the operational 3NF e-commerce system (`catalog`, `customer`, `orders`, `logistics`) built in Week 0.

## 1.1 Layered Pipeline Flow

```mermaid
flowchart LR
    OLTP["Week 0 OLTP Source<br/>(catalog, customer, orders, logistics)"]
    RAW["dw_raw (Raw Layer)<br/>Immutable Batch Snapshots + CDC Feed<br/>REPEATABLE READ Extract + BRIN"]
    STG["dw_stg (Staging Layer)<br/>UNLOGGED Bulk Tables +<br/>ROW_NUMBER Dedup & JSONB Cleaning Views"]
    TX["dw_tx (Transformation Layer)<br/>Recursive Categories, Header-to-Line Allocation,<br/>LEAD Price Windows, SCD2 Hash-Diff & MERGE"]
    MART["dw_mart (Dimensional Model)<br/>SCD2 Dims (-1 Unknown) + Partitioned Facts<br/>(Transaction, Accumulating, Periodic, Factless)"]
    ANALYTICS["dw_analytics (Analytical SQL)<br/>security_invoker Views, CONCURRENT MatViews,<br/>Window KPI Pack, Functions & Procedures"]
    AUDIT["dw_audit (Observability)<br/>pipeline_run_log, dq_reconciliation_log,<br/>optimization_scorecard"]

    OLTP -->|"sp_extract_oltp_to_raw"| RAW
    RAW -->|"Batch Load"| STG
    STG -->|"Clean Views"| TX
    TX -->|"SCD2 + Fact Upsert"| MART
    MART -->|"Serving + KPIs"| ANALYTICS
    RAW -.->|"EXCEPT Reconciliation"| AUDIT
    MART -.->|"DQ & Benchmarks"| AUDIT
```

### Architectural Rules
1. **Non-Destructive Isolation:** Existing `catalog`, `customer`, `orders`, `logistics`, `dwh`, `tuning_bench`, `concurrency_lab`, and `prod_*` schemas remain completely untouched. All Week 8 objects live strictly under `dw_raw`, `dw_stg`, `dw_tx`, `dw_mart`, `dw_analytics`, and `dw_audit`.
2. **Idempotent Re-Runnability:** Every DDL script resets cleanly (`DROP SCHEMA IF EXISTS ... CASCADE` in initialization), and every incremental pipeline batch supports safe re-execution without duplicating fact rows or corrupting SCD2 timelines.
3. **Grain & Additivity Discipline:** Every fact and dimension table documents a single unambiguous grain, prevents `1:N` join fan-outs via pre-aggregation, and separates additive, semi-additive, and non-additive metrics.

---

## 1.2 Schema Isolation & Source Data Profile (`100x` Database)

Before planning transformations, the source OLTP schemas in `100x` were profiled:

| Source Schema | Source Tables | Row Count | Key Source Characteristics Guiding Week 8 Design |
| :--- | :--- | ---: | :--- |
| `catalog` | `categories`, `products`, `product_prices` | 20 / 100 / 300 | **15 of 20 categories** have `parent_category_id` (requires `WITH RECURSIVE`); `product_prices` has 300 `effective_from` records across 94 products with `effective_to IS NULL` (requires `LEAD()` window interval resolution). |
| `customer` | `customers`, `addresses`, `customer_events` | 500 / 750 / 20,000 | `customer_status` spans `active`, `inactive`, `suspended` across 217 countries; `customer_events` spans `2025-01-01`–`2026-08-01` with `JSONB` `metadata` (`source`). |
| `orders` | `orders`, `order_items`, `payments` | 10,000 / 29,983 / 10,000 | Orders span `2025-01-01`–`2026-08-01` (`INR`), 7 order statuses (`pending`..`refunded`, `cancelled`); header `tax_amount` & `shipping_amount` require proportional line allocation. |
| `logistics` | `warehouses`, `shipments`, `delivery_events` | 10 / 8,000 / 30,000 | **2,000 orders lack shipments** and **2,826 shipments lack `delivered_at`** (`5,174` delivered) — exercising `-1` Unknown warehouse/date surrogate keys and accumulating snapshot lags. |

---

# 2. Week 1–7 Mastery Mapping Matrix

Every core engineering concept from Weeks 1 through 7 is mapped directly to concrete modules and database objects in Week 8:

| Week | Curriculum Focus | Concepts Applied in Week 8 (`weekly/week_08/`) | Implementing File(s) |
| :--- | :--- | :--- | :--- |
| **Week 1** | Window Functions | `ROW_NUMBER()` deduplication; `RANK()` & `DENSE_RANK()` leaderboards; `NTILE(10)`/`PERCENT_RANK()`/`CUME_DIST()` customer RFM deciles; `LAG()`/`LEAD()` MoM growth, inter-order gaps, SCD2 timeline gap verification & price window construction; `FIRST_VALUE()`/`LAST_VALUE()` with explicit `ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING`; `NTH_VALUE()`; rolling 7-day/30-day `SUM()/AVG() OVER` & header-to-line allocation. | `02_staging_...sql`<br>`03_transformations_...sql`<br>`06_analytical_...sql` |
| **Week 2** | Advanced SQL & SCDs | Modular CTEs (`MATERIALIZED` vs `NOT MATERIALIZED`); `WITH RECURSIVE` category tree flattening; `EXISTS`/`NOT EXISTS` NULL-safe semi/anti-joins; `EXCEPT`/`INTERSECT`/`UNION ALL` source-to-target reconciliation; `COUNT(*) FILTER (WHERE ...)` conditional pivoting; SQL standard **`MERGE`** (PostgreSQL 15+) & `ON CONFLICT` idempotent upserts; **SCD Types 0, 1, and 2** (hybrid SCD2 dimensions). | `03_transformations_...sql`<br>`04_dimensional_...sql`<br>`06_analytical_...sql` |
| **Week 3** | Dimensional Modeling | Explicit `Raw → Staging → Transformation → Dimensional Model → Analytical SQL` layering; stated grain per table; surrogate `BIGINT` SKs + natural keys + **`-1` Unknown members**; **Role-Playing Dimensions** (`dim_order_date`, `dim_shipment_date`, `dim_delivery_date`); **Degenerate Dimensions** (`order_number`, `order_item_id`, `tracking_number`); all 4 Fact Archetypes (**Transaction**, **Accumulating Snapshot**, **Periodic Snapshot**, **Factless**); star denormalization; metric additivity taxonomy. | `04_dimensional_...sql`<br>`06_analytical_...sql` |
| **Week 4** | Storage & Indexes | Heap/index storage telemetry (`pg_total_relation_size`, `ctid`); composite B-Tree (**Equality before Range**); **Covering (`INCLUDE`) Indexes** for Index-Only Scans; **Hash** index (`USING hash`) for high-cardinality equality lookup; **Partial** indexes (`WHERE is_current = TRUE`, active pending/non-cancelled slices); **Expression** index (`LOWER(email)`); **BRIN** index on append-only timestamps; **GIN** index on `JSONB` `metadata`; **GiST** index backing `EXCLUDE` constraints. | `01_raw_landing_...sql`<br>`04_dimensional_...sql`<br>`05_indexes_...sql` |
| **Week 5** | Query Execution & Optimization | `EXPLAIN (ANALYZE, BUFFERS)` plan verification; Seq Scan vs Index Scan vs Bitmap Heap Scan vs Index-Only Scan; Hash/Merge/Nested-Loop join tuning; `work_mem` spill elimination; `CREATE STATISTICS` multivariate extended stats on correlated columns; `VACUUM ANALYZE` Visibility Map updates; **6 Before/After optimization benchmarks** logged in `dw_audit.optimization_scorecard`. | `05_indexes_...sql`<br>`07_build_and_verify_...py` |
| **Week 6** | Transactions, MVCC & Locking | `REPEATABLE READ` consistent multi-table OLTP snapshot extraction; **`pg_advisory_xact_lock`** preventing concurrent ETL overlap; **`FOR UPDATE SKIP LOCKED`** ETL task queue (`dw_tx.tx_etl_queue`); `SAVEPOINT` error isolation; `lock_timeout` + safe DDL/SCD2 lock ordering; post-load `VACUUM ANALYZE` for MVCC dead-tuple cleanup & Visibility Map population. | `00_warehouse_init_...sql`<br>`01_raw_landing_...sql`<br>`03_transformations_...sql`<br>`07_build_and_verify_...py` |
| **Week 7** | Database Engineering | Schema isolation; **`UNLOGGED`** staging tables; **Declarative `RANGE` Partitioning** on `fact_sales_order_lines` (`2025_h1`..`2026_h2` + `default`) with partition pruning verification; full constraints (`PK`, `FK` + child FK indexes, `CHECK` + `NOT NULL`, `UNIQUE NULLS NOT DISTINCT`, `EXCLUDE USING gist`, `DEFERRABLE INITIALLY DEFERRED`, `NOT VALID` -> `VALIDATE CONSTRAINT` rollout); **`security_invoker`/`security_barrier`** views; **`CONCURRENTLY`**-refreshable MatViews; `IMMUTABLE`/`STABLE` functions; `SECURITY DEFINER` + batch-commit procedures (`CALL`). | `00_warehouse_init_...sql`<br>`02_staging_...sql`<br>`04_dimensional_...sql`<br>`06_analytical_...sql` |

---

# 3. Detailed Implementation Plan & Module Blueprint

The implementation is organized into 7 sequential SQL chapters plus 1 automated Python deployer/verifier inside `weekly/week_08/`:

## 3.1 Module 0: Warehouse Init & Audit Observability
* **File:** `00_warehouse_init_and_audit.sql`
* **Scope:**
  * Resets and creates `dw_raw`, `dw_stg`, `dw_tx`, `dw_mart`, `dw_analytics`, `dw_audit` schemas.
  * Enables `btree_gist` (`CREATE EXTENSION IF NOT EXISTS btree_gist`).
  * Creates operational control tables in `dw_audit`:
    * `pipeline_run_log` (batch execution telemetry, duration, rows processed, `CHECK` + `NOT NULL`).
    * `dq_reconciliation_log` (source-vs-target check name, expected vs actual counts/sums, `status`, `details`).
    * `matview_refresh_log` (`FULL` vs `CONCURRENT` refresh duration & row counts).
    * `optimization_scorecard` (before/after query latency, buffer hits, speedup factor, disk spill flags).
  * Creates `dw_tx.tx_etl_queue` (work queue for `FOR UPDATE SKIP LOCKED` concurrent batch processing).

## 3.2 Module 1: Raw Landing & Incremental CDC
* **File:** `01_raw_landing_and_cdc.sql`
* **Scope:**
  * Creates immutable append-only landing tables in `dw_raw`:
    * `raw_ingestion_batches` (batch watermark registry with `batch_id`, `source_snapshot_at`, `batch_type` `'INITIAL' | 'CDC'`, `status`).
    * `raw_categories`, `raw_products`, `raw_product_prices`, `raw_customers`, `raw_addresses`, `raw_orders`, `raw_order_items`, `raw_payments`, `raw_shipments`, `raw_delivery_events`, `raw_customer_events`.
  * Adds a `BRIN` index on `raw_customer_events (ingested_at, event_timestamp)` and `GIN` index on `raw_customer_events (metadata)` to showcase Week 4 index specialization right at ingestion.
  * Implements `dw_raw.sp_extract_oltp_batch(p_batch_id INT)` extracting a consistent snapshot from `catalog`, `customer`, `orders`, `logistics` inside a `REPEATABLE READ` block (or via Python runner under `REPEATABLE READ` + `pg_advisory_xact_lock`) AND provides `dw_raw.sp_simulate_cdc_batch_2()` to inject Batch #2 realistic source mutations (customer country/status upgrades, product cost/status updates, and new orders on `2026-08-05`) so **SCD Type 2 versioning** and incremental loads are demonstrably exercised end-to-end.

## 3.3 Module 2: WAL-Free Staging & Normalization
* **File:** `02_staging_unlogged_and_cleaning.sql`
* **Scope:**
  * Creates `UNLOGGED` staging tables (`dw_stg.stg_customers_batch`, `dw_stg.stg_products_batch`, `dw_stg.stg_orders_batch`, `dw_stg.stg_customer_events_batch`) avoiding WAL overhead during transient reloads, populated by `dw_stg.sp_load_staging_batch(p_batch_id INT)`.
  * Creates typed, cleaned, deduplicated views (`dw_stg.v_stg_*`):
    * Uses `ROW_NUMBER() OVER (PARTITION BY entity_id ORDER BY ingested_at DESC, record_seq DESC)` to collapse duplicate CDC payloads deterministically.
    * Normalizes case (`LOWER(TRIM(email))`, `UPPER(TRIM(currency))`), replaces null strings cleanly, and extracts `JSONB` attributes (`metadata->>'source'`).

## 3.4 Module 3: Transformations & SCD Type 2 Pipelines
* **File:** `03_transformations_and_scd2.sql`
* **Scope:**
  * **`dw_tx.v_tx_category_hierarchy` (`WITH RECURSIVE`):** Recursively resolves `parent_category_id` into `root_category_id`, `root_category_name`, `category_path` (`'Electronics > Computers > ...'`), and `depth_level`.
  * **`dw_tx.v_tx_product_price_windows` (`LEAD` / `FIRST_VALUE` / `LAST_VALUE`):** Converts 300 open-ended `product_prices` rows into gapless `[effective_from, effective_to)` price intervals and derives current vs initial price using `ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING`.
  * **`dw_tx.v_tx_order_lines_allocated` (CTE Materialization + Window Proration):** Allocates order-level `tax_amount` and `shipping_amount` down to line items proportionally without rounding drift.
  * **`dw_tx.v_tx_order_fulfillment_enriched` (Fan-Out-Safe Pre-Aggregation):** Pre-aggregates `payments` (latest payment status, successful amount, attempt count) and `delivery_events` (event count, latest tracking event) at `order_id` / `shipment_id` grain *before* joining, preventing `1:N` chasm traps.
  * **`dw_tx.sp_merge_scd2_customers(p_batch_id INT)` & `sp_merge_scd2_products(p_batch_id INT)`:** Computes `md5` change-detection hashes across tracked SCD2 attributes, uses `pg_advisory_xact_lock`, closes modified active rows (`effective_to = change_ts`, `is_current = FALSE`), and inserts new version rows (`version_number + 1`, `is_current = TRUE`) cleanly.

## 3.5 Module 4: Kimball Star Schema, Partitioning & Constraints
* **File:** `04_dimensional_model_and_constraints.sql`
* **Scope:**
  * Builds `dw_mart`:
    * `dim_date` (`2024-01-01`..`2027-12-31` + `-1` Unknown) + `dim_order_date`, `dim_shipment_date`, `dim_delivery_date` views.
    * `dim_warehouse` (`-1` Unknown + SCD Type 1 `MERGE`).
    * `dim_customer_scd2` (Type 0: `signup_date`, `date_of_birth`; Type 1: `email_normalized`, `phone`; Type 2: `customer_status`, `country`, `city`, `state`, `address_line_1`; `valid_period tstzrange GENERATED ALWAYS AS (tstzrange(effective_from, COALESCE(effective_to, 'infinity'::timestamptz), '[)')) STORED`; `EXCLUDE USING gist (customer_id WITH =, valid_period WITH &&)`; partial unique index `WHERE is_current = TRUE`).
    * `dim_product_scd2` (tracks `product_status`, `cost_price`, `current_list_price`, `category_path`, `root_category_name`; `valid_period tstzrange`; `EXCLUDE USING gist`; partial unique index `WHERE is_current = TRUE`).
    * `fact_sales_order_lines`: **Declaratively partitioned `BY RANGE (order_date_fk)`** (`p2025_h1`, `p2025_h2`, `p2026_h1`, `p2026_h2`, `p_default`), joined to `dim_customer_scd2` and `dim_product_scd2` **point-in-time** (`order_timestamp >= effective_from AND order_timestamp < COALESCE(effective_to, 'infinity')` with `-1` fallback).
    * `fact_order_fulfillment`: Accumulating snapshot at `order_id` grain.
    * `fact_daily_category_snapshot`: Periodic snapshot (`snapshot_date_fk × root_category_name`) storing additive daily metrics + semi-additive `open_backlog_order_count` / `open_backlog_amount`.
    * `fact_customer_events`: Factless event tracking (`event_id`, `event_date_fk`, `customer_sk`, `event_type`, `metadata_jsonb`).
  * Demonstrates **all PostgreSQL constraint types**, including `UNIQUE NULLS NOT DISTINCT` on `(snapshot_date_fk, root_category_name)` or promo/routing rules, `DEFERRABLE INITIALLY DEFERRED`, child FK B-Tree indexes, and a zero-downtime `ALTER TABLE ... ADD CONSTRAINT ... NOT VALID` → `VALIDATE CONSTRAINT` rollout.
  * Loads initial Batch #1 into `dw_mart` using `MERGE` and `ON CONFLICT` idempotent upserts.

## 3.6 Module 5: Indexing Internals, Extended Stats & Query Optimization
* **File:** `05_indexes_statistics_and_optimization.sql`
* **Scope:**
  * Creates purpose-built indexes covering every Week 4 family:
    * Composite Equality-before-Range B-Tree on `fact_sales_order_lines (order_status, order_date_fk)`
    * Covering `INCLUDE` index on `fact_sales_order_lines (product_sk, order_date_fk) INCLUDE (net_sales_amount, gross_margin_amount, quantity)` enabling **Index-Only Scans**
    * `USING hash` index on `fact_sales_order_lines (order_item_id)` / `dim_warehouse (warehouse_code)` or lookup key (Note: partitioned unique/PK constraints must include partition key, whereas non-partitioned or local partition indexes support Hash/Expression/Covering cleanly!)
    * Partial indexes (`WHERE is_current = TRUE` on SCD2 dims; `WHERE is_delivered = FALSE` on `fact_order_fulfillment`)
    * Expression index (`LOWER(email_normalized)` on `dim_customer_scd2`)
    * `USING brin` on `fact_customer_events (event_timestamp)` and `USING gin` on `fact_customer_events (metadata_jsonb)`
  * Creates `CREATE STATISTICS` multivariate extended statistics (e.g., `(dependencies, ndistinct, mcv)` on `dim_customer_scd2 (country, state)` and `fact_order_fulfillment (is_delivered, is_delayed)`).
  * Runs `VACUUM ANALYZE` across `dw_*` tables to populate `pg_stats` and the Visibility Map.
  * Executes and benchmarks **6 Before/After optimization rewrites** (non-sargable date filter, covering Index-Only Scan, `NOT IN` NULL trap → `NOT EXISTS`, correlated N+1 subquery → lateral/window join, offset → keyset pagination, and `work_mem` spill / hash-vs-nested-loop tuning), recording measured timings & buffer reductions into `dw_audit.optimization_scorecard`.

## 3.7 Module 6: Analytical SQL Pack, Serving Objects & Data Reconciliation
* **File:** `06_analytical_sql_and_serving.sql`
* **Scope:**
  * Functions (`dw_analytics.fn_safe_margin_pct`, `dw_analytics.fn_rfm_tier`), governed views (`security_invoker = true, security_barrier = true`), `CONCURRENTLY`-refreshable MatViews (`mv_monthly_category_performance`, `mv_customer_rfm_segments`), and `dw_analytics.sp_refresh_dw_marts(p_concurrent BOOLEAN)`.
  * **Analytical SQL Pack** demonstrating:
    1. Executive KPI Scorecard & Margin Hygiene (non-additive margin % computed from summed numerators/denominators).
    2. Recursive Category Rollup (`ROLLUP` / `GROUPING SETS`) with `RANK()` and `DENSE_RANK()`.
    3. Customer RFM Segmentation (`NTILE(10)`, `PERCENT_RANK()`, `CUME_DIST()`).
    4. MoM Revenue Growth, Running Totals, & 30-Day Moving Averages (`LAG()`, `SUM() OVER`, `AVG() OVER (ROWS BETWEEN 29 PRECEDING AND CURRENT ROW)`).
    5. First vs Latest Purchase Attribution (`FIRST_VALUE()`, `LAST_VALUE()` with explicit `ROWS` frame, `NTH_VALUE()`).
    6. Consecutive Active Month Streaks (Gaps-and-Islands via `ROW_NUMBER()` difference).
    7. **SCD Type 2 Point-in-Time vs Type 1 Audit** — proving historical revenue by customer country/status differs accurately when Batch #2 customer attributes evolve!
    8. Semi-Additive Periodic Snapshot Handling (`LAST_VALUE` / `AVG` across time instead of invalid `SUM`).
    9. Funnel Conversion & `JSONB` Channel Attribution over `fact_customer_events` (`EXISTS` / conditional aggregation).
  * **Automated Data Quality & Set-Operator Reconciliation:** `EXCEPT` parity checks comparing `dw_raw` vs `dw_mart` row counts, net revenue totals, orphan `-1` rates, and SCD2 gap/overlap invariants (`LAG(effective_to)` continuity check), persisting results to `dw_audit.dq_reconciliation_log`.

## 3.8 Module 7: Automated Build, CDC Simulation & Verification Suite
* **File:** `07_build_and_verify_warehouse.py`
* **Scope:**
  * Deploys `00`–`06` sequentially against `100x`.
  * Runs **CDC Batch #2 simulation** (mutating sample customers/products + adding new orders in `dw_raw`), executes `dw_stg` → `dw_tx` → `dw_mart` incremental merge/SCD2 load, refreshes materialized views `CONCURRENTLY`, and runs a comprehensive automated assertion suite verifying:
    1. End-to-end `EXCEPT` source-to-target reconciliation parity (`0` discrepancies).
    2. SCD2 historical versioning & zero timeline overlaps/gaps (`EXCLUDE USING gist` violation test + multi-version customer check + point-in-time fact attribution).
    3. All constraint guards (`CHECK`, `NOT NULL`, `FK ON DELETE RESTRICT`, `UNIQUE NULLS NOT DISTINCT`, `DEFERRABLE` swap, `NOT VALID` -> `VALIDATE`).
    4. Declarative partition pruning on `fact_sales_order_lines` (`EXPLAIN (FORMAT JSON)` touching only the target half-year partition).
    5. Index-Only Scan (`Heap Fetches: 0` or reduced buffers) & optimization scorecard speedups.
    6. Concurrency safety (`REPEATABLE READ` snapshot isolation, `pg_advisory_xact_lock`, `FOR UPDATE SKIP LOCKED` queue).
    7. Security-invoker/barrier view options & concurrent MatView refresh telemetry.

---

# 4. Grain, Additivity & Integrity Contracts

| Table (`dw_mart`) | Archetype | Exact Grain (1 Row Represents...) | Metric Additivity Rules |
| :--- | :--- | :--- | :--- |
| `dim_date` | Conformed Dimension | 1 calendar day (`2024-01-01`..`2027-12-31`) + `-1` Unknown | Attributes only (calendar/fiscal flags) |
| `dim_warehouse` | Dimension (SCD1) | 1 current physical fulfillment center + `-1` Unknown | `capacity` (semi-additive/static attribute) |
| `dim_customer_scd2` | Dimension (SCD2) | 1 versioned state of 1 customer over `[effective_from, effective_to)` | Attributes only (`version_number`, `is_current`) |
| `dim_product_scd2` | Dimension (SCD2) | 1 versioned state of 1 product (status/cost/price/category) over `[effective_from, effective_to)` | `cost_price`, `current_list_price` (attribute values) |
| `fact_sales_order_lines` | Transaction Fact | 1 line item (`order_item_id`) within 1 customer order | **Additive:** `quantity`, `line_gross_amount`, `line_discount_amount`, `net_sales_amount`, `cost_amount`, `gross_margin_amount`, `allocated_tax_amount`, `allocated_shipping_amount`. **Non-Additive:** margin %, unit price. |
| `fact_order_fulfillment` | Accumulating Snapshot | 1 customer order (`order_id`) across order → payment → shipment → delivery milestones | **Additive:** `total_amount`, `shipping_amount`. **Non-Additive:** `days_to_ship`, `days_in_transit`, `total_delivery_days` (average, never sum). |
| `fact_daily_category_snapshot` | Periodic Snapshot | 1 `root_category_name` on 1 `snapshot_date_fk` | **Additive:** `daily_units_sold`, `daily_net_revenue`. **Semi-Additive:** `open_orders_backlog_cnt`, `open_orders_backlog_amount` (sum across categories on a day, NEVER across days!). |
| `fact_customer_events` | Factless Fact | 1 customer interaction event (`event_id`) | **Additive:** `event_cnt` (`1`). **Non-Additive:** distinct active sessions/customers. |

---

# 5. SCD Type 2 Design & Point-in-Time (`AS OF`) Guarantees

Every SCD2 dimension uses **both** logical flags and physical engine-level temporal guards:

```text
customer_id = UUID-A
  ├── Version 1: customer_sk = 101 | country = 'Germany' | effective_from = '2025-01-01+05:30' | effective_to = '2026-08-03+05:30' | is_current = FALSE
  └── Version 2: customer_sk = 512 | country = 'France'  | effective_from = '2026-08-03+05:30' | effective_to = NULL               | is_current = TRUE
```

* **Engine-Enforced Invariants:**
  1. `valid_period TSTZRANGE GENERATED ALWAYS AS (tstzrange(effective_from, COALESCE(effective_to, 'infinity'::timestamptz), '[)')) STORED`
  2. `EXCLUDE USING gist (customer_id WITH =, valid_period WITH &&)` — physically impossible to insert overlapping time ranges for the same natural key.
  3. `CREATE UNIQUE INDEX uq_dim_customer_current ON dw_mart.dim_customer_scd2 (customer_id) WHERE is_current = TRUE` — physically impossible to have two active `is_current = TRUE` rows for the same customer.
  4. **Hybrid Type 0 / 1 / 2:** `signup_date` and `date_of_birth` remain Type 0 (immutable), `email_normalized` updates via Type 1, and `customer_status`, `country`, `city`, `state`, `address_line_1` trigger Type 2 versioning via `md5` attribute hashing.
  5. **Point-in-Time Fact Lookup:** Historical orders placed before `2026-08-03` link to `customer_sk = 101` (`Germany`), while orders placed on/after `2026-08-03` link to `customer_sk = 512` (`France`).

---

# 6. Storage, Indexing & Optimization Benchmark Plan

| Optimization Target | Deliberate Anti-Pattern (Before) | Engineered Fix (After) | Verified Signal |
| :--- | :--- | :--- | :--- |
| **Q1: Partitioned Date Slicing** | Non-sargable `TO_CHAR(order_timestamp, 'YYYY-MM') = '2026-03'` on unindexed/partitioned table | Sargable integer key range `order_date_fk BETWEEN 20260301 AND 20260331` | Partition pruning (`Subplans Removed` / 1 partition scanned) |
| **Q2: Covering Index-Only Scan** | Heap fetch across 29,983 rows aggregating revenue & margin per product | Composite `INCLUDE` index `(product_sk, order_date_fk) INCLUDE (net_sales_amount, gross_margin_amount, quantity)` + `VACUUM` | `Index Only Scan` with reduced shared buffers |
| **Q3: Anti-Join Safety & Speed** | `WHERE customer_sk NOT IN (SELECT ...)` (NULL trap + repeated subplan) | `WHERE NOT EXISTS (SELECT 1 FROM ...)` | Hash Anti Join, NULL-safe correctness |
| **Q4: Correlated Scalar N+1** | Correlated `SELECT (SELECT SUM(...) FROM fact f WHERE f.customer_sk = d.customer_sk)` | Pre-aggregated CTE / Hash Join | Single scan instead of per-row loop |
| **Q5: Deep Keyset Pagination** | `ORDER BY order_date_fk DESC, sales_order_line_sk DESC OFFSET 25000 LIMIT 25` | Seek predicate `(order_date_fk, sales_order_line_sk) < (...) LIMIT 25` | Drops discarded row sorts |
| **Q6: JSONB & Timestamp Event Search** | Sequential scan parsing `metadata_jsonb` + timestamp range | `GIN` (`metadata_jsonb`) + `BRIN` (`event_timestamp`) | Bitmap Heap Scan / BRIN block range skip |

---

# 7. Verification Runbook & Acceptance Criteria

Execution sequence (standalone SQL or automated Python runner):
1. Run `weekly/week_08/00_warehouse_init_and_audit.sql` through `06_analytical_sql_and_serving.sql` (outside outer tx blocks for `VACUUM` and `CALL` commits), **or** run:
   ```powershell
   .venv\Scripts\python.exe weekly\week_08\07_build_and_verify_warehouse.py
   ```
2. Acceptance Criteria:
   * All SQL chapters deploy cleanly without warnings/errors.
   * Automated `EXCEPT` reconciliation shows `0` missing/mismatched rows or revenue discrepancies between `dw_raw` and `dw_mart`.
   * CDC Batch #2 creates true multi-version SCD2 rows and proves historical vs current attribution split.
   * All constraint, partition-pruning, optimization speedup, concurrency, and view security assertions pass (`100% PASS`).

---

# 8. Observed Build, Benchmark & Verification Results

Executed cleanly end-to-end against PostgreSQL `18.4` (`100x` database) via:

```powershell
.venv\Scripts\python.exe weekly\week_08\07_build_and_verify_warehouse.py
```

### 8.1 Populated Dimensional Warehouse Counts (`dw_mart`)

| Table | Archetype | Verified Row Count | Notes |
| :--- | :--- | ---: | :--- |
| `dw_mart.dim_date` | Conformed Dimension | 1,462 | `2024-01-01`..`2027-12-31` + `-1` Unknown |
| `dw_mart.dim_warehouse` | Dimension (SCD1) | 11 | 10 warehouses + `-1` Unknown |
| `dw_mart.dim_customer_scd2` | Dimension (SCD2) | 503 | `-1` + 500 v1 + 2 CDC v2 (`CUST-000001`, `CUST-000002`) |
| `dw_mart.dim_product_scd2` | Dimension (SCD2) | 103 | `-1` + 100 v1 + 2 CDC v2 (`SKU-000001`, `SKU-000002`) |
| `dw_mart.fact_sales_order_lines` | Partitioned Transaction Fact | 29,985 | `2025_h1`: 9,596 / `2025_h2`: 9,528 / `2026_h1`: 9,240 / `2026_h2`: 1,621 |
| `dw_mart.fact_order_fulfillment` | Accumulating Snapshot | 10,002 | 10,000 Batch 1 + 2 CDC Batch 2 orders |
| `dw_mart.fact_daily_category_snapshot` | Periodic Snapshot | 2,910 | Daily sales + semi-additive open backlog |
| `dw_mart.fact_customer_events` | Factless Fact | 20,001 | 20,000 Batch 1 + 1 CDC Batch 2 event |

### 8.2 Observed Query Optimization Scorecard (`EXPLAIN (ANALYZE, BUFFERS)`)

| ID | Benchmark | Before (ms) | After (ms) | Speedup | Buffers Before → After | Buffer Cut |
| :---: | :--- | ---: | ---: | ---: | ---: | ---: |
| **Q1** | Partitioned Date Slicing (March 2026) | 48.593 | 2.080 | **23.36x** | 763 → 240 | 68.55% |
| **Q2** | Product Margin Aggregation (`Index-Only Scan`) | 5.963 | 0.546 | **10.92x** | 763 → 17 | 97.77% |
| **Q3** | Customer Lifetime Spend Rollup (N+1 → Hash Join) | 88.799 | 34.272 | **2.59x** | 14,368 → 783 | 94.55% |
| **Q4** | Inactive Customer Cohort (`NOT IN` → `NOT EXISTS`) | 2.189 | 1.756 | **1.25x** | 62 → 62 | 0.00% |
| **Q5** | Deep Fact Line Pagination (`OFFSET` → Keyset Seek) | 44.098 | 4.685 | **9.41x** | 763 → 244 | 68.02% |
| **Q6** | `JSONB` Event Source Filter (`->>` → `GIN @>`) | 9.396 | 0.200 | **46.98x** | 391 → 7 | 98.21% |

### 8.3 Automated Verification Suite (`11/11 PASS`)

1. **`01_dq_except_reconciliation_parity` (`PASS`):** 6/6 DQ & symmetric `EXCEPT` checks passed (`0` mismatches, net revenue parity verified).
2. **`02_scd2_point_in_time_and_type1` (`PASS`):** `CUST-000001` (`2` versions: 76 historical lines on v1, 1 CDC line on v2 in `Germany`), `CUST-000002` (`2` versions), `CUST-000003` (`1` version, Type 1 email overwrite `rachel.martinez.updated@example.net`).
3. **`03_scd2_gist_overlap_guard` (`PASS`):** Overlapping SCD2 temporal window rejected with `SQLSTATE 23P01`.
4. **`04_fact_declarative_partition_pruning` (`PASS`):** March 2026 range query pruned exclusively to `fact_sales_order_lines_2026_h1`.
5. **`05_covering_include_index_only_scan` (`PASS`):** Plan confirmed `Index Only Scan` across populated partitions.
6. **`06_unique_nulls_not_distinct_guard` (`PASS`):** Duplicate `NULL` country target rejected with `SQLSTATE 23505`.
7. **`07_deferrable_atomic_priority_swap` (`PASS`):** `DEFERRABLE INITIALLY DEFERRED` routing-rank swap committed atomically.
8. **`08_unlogged_staging_and_recursive_cat` (`PASS`):** Confirmed `relpersistence='u'` on `dw_stg.stg_orders_batch` and recursive category tree (`max_cat_depth=4`, `20` categories).
9. **`09_concurrent_matviews_and_sec_views` (`PASS`):** Confirmed `security_invoker=true, security_barrier=true`, `4` concurrent MatView refreshes, and `v_exec_kpi_summary` recognized net revenue `55,626,898.39`.
10. **`10_optimization_scorecard_benchmarks` (`PASS`):** 6/6 measured optimization benchmarks recorded with speedups/buffer cuts.
11. **`11_repeatable_read_and_skip_locked` (`PASS`):** `4/4` queue tasks claimed via `FOR UPDATE SKIP LOCKED` and verified idempotent extraction under `transaction_isolation = 'repeatable read'`.

