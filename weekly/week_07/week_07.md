# 🚀 100x Data Engineer — Week 7

# Database Engineering: Views, Materialized Views, Stored Procedures, Functions, Temp Tables, Partitioning & Constraints

> **Target Audience:** Data Engineers and Backend Engineers who already understand SQL queries, indexes, query execution plans, and MVCC/concurrency, and now need to **architect and operate a production-grade PostgreSQL database** — understanding what each database object actually is, how developers use it in everyday engineering, and how to enforce rock-solid data integrity with zero-downtime DDL.

---

## 📑 Table of Contents

1. [Constraints: Enforcing Invariants Inside the Engine](#1-constraints-enforcing-invariants-inside-the-engine)
   * 1.1 [`CHECK` Constraints & The 3-Valued `NULL` Trap](#11-check-constraints--the-3-valued-null-trap)
   * 1.2 [Foreign Keys: `ON DELETE` Policies, `RESTRICT` (`23001`) vs `NO ACTION` (`23503`) & Mandatory FK Indexes](#12-foreign-keys-on-delete-policies-restrict-23001-vs-no-action-23503--mandatory-fk-indexes)
   * 1.3 [`UNIQUE` Indexes, `UNIQUE NULLS NOT DISTINCT` (PG 15+) & Partial Unique Indexes](#13-unique-indexes-unique-nulls-not-distinct-pg-15--partial-unique-indexes)
   * 1.4 [Exclusion Constraints (`EXCLUDE USING gist`) for Temporal & Spatial Integrity](#14-exclusion-constraints-exclude-using-gist-for-temporal--spatial-integrity)
   * 1.5 [Zero-Downtime Constraint Rollouts (`NOT VALID` -> `VALIDATE CONSTRAINT` & `lock_timeout`)](#15-zero-downtime-constraint-rollouts-not-valid---validate-constraint--lock_timeout)
2. [Views vs Materialized Views](#2-views-vs-materialized-views)
   * 2.1 [What Is a Standard View? (Definition, Everyday Uses & Query Rewriting)](#21-what-is-a-standard-view-definition-everyday-uses--query-rewriting)
   * 2.2 [Updatable Views, `CHECK OPTION` & `INSTEAD OF` Triggers](#22-updatable-views-check-option--instead-of-triggers)
   * 2.3 [What Is a Materialized View? (Definition, Disk Persistence & Indexing)](#23-what-is-a-materialized-view-definition-disk-persistence--indexing)
   * 2.4 [Views vs Materialized Views: Comparison, Refresh Locks & Alternatives](#24-views-vs-materialized-views-comparison-refresh-locks--alternatives)
3. [Stored Procedures vs Functions](#3-stored-procedures-vs-functions)
   * 3.1 [What Is a Function? (`CREATE FUNCTION`, Inlining & Planner Volatility)](#31-what-is-a-function-create-function-inlining--planner-volatility)
   * 3.2 [What Is a Stored Procedure? (`CREATE PROCEDURE`, `CALL` & Orchestration)](#32-what-is-a-stored-procedure-create-procedure-call--orchestration)
   * 3.3 [Functions vs Stored Procedures: Comparison & DB vs App-Code Trade-Offs](#33-functions-vs-stored-procedures-comparison--db-vs-app-code-trade-offs)
   * 3.4 [Transaction Control (`COMMIT` / `ROLLBACK`) Inside Batch Procedures](#34-transaction-control-commit--rollback-inside-batch-procedures)
   * 3.5 [`SECURITY DEFINER` Hardening, `search_path` Hijacking & `PUBLIC` Execute Trap](#35-security-definer-hardening-search_path-hijacking--public-execute-trap)
4. [Temporary Tables vs UNLOGGED Tables vs CTEs](#4-temporary-tables-vs-unlogged-tables-vs-ctes)
   * 4.1 [What Is a CTE (`WITH`)? (Single-Query Scope & PG 12+ Materialization)](#41-what-is-a-cte-with-single-query-scope--pg-12-materialization)
   * 4.2 [What Is a Temporary Table? (`CREATE TEMP TABLE`, `ON COMMIT` Modes & `PgBouncer`)](#42-what-is-a-temporary-table-create-temp-table-on-commit-modes--pgbouncer)
   * 4.3 [What Is an `UNLOGGED` Table? (WAL-Free Shared Staging & Crash Trade-Offs)](#43-what-is-an-unlogged-table-wal-free-shared-staging--crash-trade-offs)
   * 4.4 [CTEs vs Temporary Tables vs `UNLOGGED` Tables vs Permanent Tables](#44-ctes-vs-temporary-tables-vs-unlogged-tables-vs-permanent-tables)
5. [Declarative Partitioning in PostgreSQL](#5-declarative-partitioning-in-postgresql)
   * 5.1 [`RANGE`, `LIST`, `HASH` & Sub-Partitioning Strategies](#51-range-list-hash--sub-partitioning-strategies)
   * 5.2 [Primary Key, Foreign Key & Index Propagation Rules](#52-primary-key-foreign-key--index-propagation-rules)
   * 5.3 [Static & Dynamic Partition Pruning (+ Non-Sargable Traps)](#53-static--dynamic-partition-pruning--non-sargable-traps)
   * 5.4 [Online Lifecycle Archival (`DETACH PARTITION CONCURRENTLY` & The `DEFAULT` Partition Trap)](#54-online-lifecycle-archival-detach-partition-concurrently--the-default-partition-trap)
6. [Practice: When Should Each Object Be Used?](#6-practice-when-should-each-object-be-used)
7. [Build: Production-Style PostgreSQL Database (`prod_core`)](#7-build-production-style-postgresql-database-prod_core)
8. [Master Database Engineering Cheat Sheet](#8-master-database-engineering-cheat-sheet)

---

# 1. Constraints: Enforcing Invariants Inside the Engine

A **database constraint** is a hard rule stored in PostgreSQL's system catalog (`pg_constraint`) that **no `INSERT`, `UPDATE`, `MERGE`, or `COPY` can violate** — regardless of where the write comes from.

Developers often ask: *"If my backend API already validates inputs with Pydantic / Zod / Hibernate, why duplicate rules in the database?"*

Because application validation alone **always leaks bad data over time**:
1. **Multiple writers:** Background workers, ETL jobs, dbt runs, hotfix SQL scripts, and admin panels bypass your API code.
2. **Race conditions:** Two concurrent requests can both pass an app-level `SELECT COUNT(*) = 0` check and both insert duplicate or overlapping rows milliseconds later.
3. **Version drift:** A microservice rollout updates validation in one service while an older worker still writes stale assumptions.

Application validation gives **friendly UX errors**; database constraints guarantee **system-wide data integrity**.

---

## 1.1 `CHECK` Constraints & The 3-Valued `NULL` Trap

A **`CHECK` constraint** validates any boolean expression referencing columns within a **single row** (e.g., `price_cents > 0`, `reserved_qty <= stock_qty`, `shipped_at >= ordered_at`). It cannot query other rows or other tables.

```sql
CREATE TABLE prod_core.products (
    product_id        BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    base_price_cents  BIGINT NOT NULL,
    sale_price_cents  BIGINT,
    CONSTRAINT chk_base_price_positive CHECK (base_price_cents > 0),
    CONSTRAINT chk_sale_below_base     CHECK (sale_price_cents IS NULL OR sale_price_cents < base_price_cents)
);
```

> [!WARNING]
> **The SQL 3-Valued `NULL` Trap:**
> SQL logic has three states: `TRUE`, `FALSE`, and `UNKNOWN` (`NULL`).
> PostgreSQL `CHECK` constraints reject a row **only when the expression evaluates to `FALSE`** — **rows evaluating to `UNKNOWN` succeed silently!**
> ```sql
> CREATE TABLE bad_items (id INT, price INT CHECK (price > 0));
> INSERT INTO bad_items VALUES (1, NULL); -- SUCCEEDS! (NULL > 0) evaluates to UNKNOWN!
> ```
> **Production rule:** Always pair `CHECK` constraints with **`NOT NULL`** on the constrained columns unless `NULL` is genuinely allowed (in which case handle `IS NULL OR ...` explicitly).

**Everyday tip — `CHECK` vs `ENUM` vs Lookup Table:**
- Small fixed set that almost never changes (e.g., `'USD'`, `'EUR'` or order statuses in a small app): `TEXT CHECK (status IN ('pending', 'paid', 'shipped'))` is much easier to modify later than a Postgres `CREATE TYPE ... AS ENUM` (removing an `ENUM` value requires rebuilding the type!).
- Mutable business catalog with attributes (`currencies`, `countries`, `warehouses`): use a **Foreign Key lookup table**.

---

## 1.2 Foreign Keys: `ON DELETE` Policies, `RESTRICT` (`23001`) vs `NO ACTION` (`23503`) & Mandatory FK Indexes

A **Foreign Key (FK)** enforces referential integrity across tables: every non-`NULL` value in a child column must match an existing `PRIMARY KEY` or `UNIQUE` key in the parent table. Under the hood, inserting or updating a child row acquires a lightweight `FOR KEY SHARE` row lock on the referenced parent row so a concurrent transaction cannot delete that parent mid-flight.

| Aspect | Production Rule & Everyday Behavior |
| :--- | :--- |
| **`ON DELETE` Policy** | **`RESTRICT` / `NO ACTION`:** Safe default for financial, order, and ledger tables — blocks accidental deletion of a customer who still has invoices.<br>**`CASCADE`:** Use *only* on tightly owned child value objects (`customer_addresses`, `order_items` in a non-ledger app) — **never** on audit/financial history.<br>**`SET NULL`:** Good for optional attributions (`assigned_agent_id`, `promo_id` when a campaign is purged). |
| **`ON UPDATE CASCADE`** | Rarely needed when using immutable surrogate PKs (`BIGINT IDENTITY` / `UUID`), but essential if referencing mutable natural keys like `country_code` or `sku`. |
| **`RESTRICT` (`23001`) vs `NO ACTION` (`23503`)** | Both reject deleting a referenced parent, with a subtle difference:<br>• **`NO ACTION`** *(the default)* checks referential integrity at the **end of the statement** — or at `COMMIT` if declared **`DEFERRABLE INITIALLY DEFERRED`** (essential for circular references or batch parent-child swaps). Raises `SQLSTATE 23503` (`foreign_key_violation`).<br>• **`RESTRICT`** checks **immediately** row-by-row and **cannot be deferred**, raising `SQLSTATE 23001` (`restrict_violation`). |
| **Mandatory FK Indexes** | PostgreSQL automatically creates an index on the **parent's `PRIMARY KEY` / `UNIQUE`** column, **NOT on the child's Foreign Key column**! Deleting or updating a parent PK forces PostgreSQL to scan the entire child table to verify no orphans exist — causing a **full sequential scan** and lock contention on high-traffic child tables. **Always add an explicit B-Tree index on child FK columns!** |

---

## 1.3 `UNIQUE` Indexes, `UNIQUE NULLS NOT DISTINCT` (PG 15+) & Partial Unique Indexes

Under the hood, every `UNIQUE` constraint creates a **Unique B-Tree Index**. Two everyday patterns catch developers off guard:

1. **`UNIQUE NULLS NOT DISTINCT` (PostgreSQL 15+):**
   In standard SQL, `NULL != NULL`, meaning `UNIQUE (category_code, country_code)` permits **unlimited** rows with `('HARDWARE', NULL)`. In PostgreSQL 15+, adding `NULLS NOT DISTINCT` treats `NULL` as equal so you can enforce **at most one** global fallback rule (`country_code IS NULL`) per category:
   ```sql
   CONSTRAINT uq_discount_category_country
       UNIQUE NULLS NOT DISTINCT (category_code, country_code)
   ```

2. **Partial Unique Indexes (The Soft-Delete & Single-Default Superpower):**
   A table constraint (`UNIQUE`) applies to every row unconditionally. A **Partial Unique Index** enforces uniqueness only on rows matching a `WHERE` filter — solving two classic everyday requirements cleanly:
   ```sql
   -- Rule 1: Soft-deleted users can re-register with the same email later
   CREATE UNIQUE INDEX uq_customers_active_email
       ON prod_core.customers (LOWER(email))
       WHERE deleted_at IS NULL;

   -- Rule 2: A customer can have many addresses, but AT MOST ONE default shipping address
   CREATE UNIQUE INDEX uq_customer_single_default_address
       ON prod_core.customer_addresses (customer_id)
       WHERE is_default = TRUE;
   ```

---

## 1.4 Exclusion Constraints (`EXCLUDE USING gist`) for Temporal & Spatial Integrity

A standard `UNIQUE` constraint checks **equality (`=`)** across columns. What if your invariant isn't equality, such as:
* *"No two promotional pricing windows for the same product may overlap in time"*
* *"No two bookings for the same conference room / hotel room may overlap"*
* *"No two SCD Type 2 validity intervals `[valid_from, valid_to)` for a customer may overlap"*

Application-level checks (`SELECT ... WHERE range && new_range`) fail under concurrency due to snapshot isolation (two transactions both read "no overlap" and both insert!). An **Exclusion Constraint** backed by a GiST index (`btree_gist` extension) enforces non-overlap atomically inside the index:

```sql
CREATE EXTENSION IF NOT EXISTS btree_gist;

ALTER TABLE prod_core.product_promo_windows
    ADD CONSTRAINT excl_no_overlapping_promo_per_product
    EXCLUDE USING gist (
        product_id WITH =,
        effective_period WITH &&   -- TSTZRANGE overlap operator
    );
```

Any concurrent `INSERT` or `UPDATE` whose `effective_period` overlaps an existing row for the same `product_id` fails immediately with **`SQLSTATE 23P01`** (`exclusion_violation`).

---

## 1.5 Zero-Downtime Constraint Rollouts (`NOT VALID` -> `VALIDATE CONSTRAINT` & `lock_timeout`)

Running a naive migration on a busy production table:
```sql
-- DANGEROUS IN PRODUCTION:
ALTER TABLE prod_core.orders ADD CONSTRAINT chk_positive CHECK (total_cents >= 0);
```
acquires an **`ACCESS EXCLUSIVE` lock** while scanning **every row on disk**. While that scan runs, **all `SELECT`, `INSERT`, `UPDATE`, and `DELETE` queries queue behind it** — and worse, if a single slow analytics query is already holding an `ACCESS SHARE` lock, your `ALTER TABLE` waits behind it while blocking every new query behind itself (a **lock-queue outage**!).

Always use the **Two-Phase Online Rollout** with a short `lock_timeout`:

```sql
-- Phase 1: Instant metadata-only change (new writes are checked immediately!)
SET lock_timeout = '2s';
ALTER TABLE prod_core.discount_rules
    ADD CONSTRAINT chk_min_order_non_negative
    CHECK (min_order_cents >= 0) NOT VALID;

-- Phase 2: Validates existing rows using ONLY SHARE UPDATE EXCLUSIVE
-- (Concurrent SELECT, INSERT, UPDATE, and DELETE continue running!)
RESET lock_timeout;
ALTER TABLE prod_core.discount_rules
    VALIDATE CONSTRAINT chk_min_order_non_negative;
```

The exact same `NOT VALID` → `VALIDATE CONSTRAINT` pattern works for **Foreign Keys**!

---

# 2. Views vs Materialized Views

Developers often confuse **Views** and **Materialized Views** because both wrap a `SELECT` query behind a table-like name. Physically, however, they sit on opposite ends of the storage/compute spectrum: one is **zero-storage query macro expansion**, and the other is a **persisted physical table snapshot**.

---

## 2.1 What Is a Standard View? (Definition, Everyday Uses & Query Rewriting)

A **Standard View** (`CREATE VIEW`) is simply a **named, saved SQL `SELECT` query stored in PostgreSQL's metadata catalog** (`pg_views` / `pg_rewrite`). It stores **zero rows on disk** and takes virtually zero storage space. Every time you `SELECT` from a view, PostgreSQL's **Query Rewriter** substitutes the view's parsed SQL AST directly into your outer query *before* the query planner builds an execution plan.

Because it is rewritten into the caller's query, outer `WHERE`, `LIMIT`, and `ORDER BY` clauses push straight down onto the underlying base tables and **still use their B-Tree/GIN/BRIN indexes**!

### Why Developers Use Views Every Day
1. **Column hiding & PII masking:** Expose `v_customer_public_profile` with masked emails/phones to analytics or support dashboards while keeping raw PII locked down in `prod_core.customers`.
2. **Schema evolution / API stability:** Rename or split an underlying column while keeping a view with the old contract alive so legacy services don't break during rollout.
3. **DRY multi-table joins:** Wrap a clean 4-table order-fulfillment join (`v_order_fulfillment_summary`) so analysts don't re-write (and mis-join) the same foreign keys repeatedly.

> [!NOTE]
> **Everyday Migration Gotcha (`CREATE OR REPLACE VIEW`):**
> `CREATE OR REPLACE VIEW` lets you add **new columns at the end** of the `SELECT` list, or change the underlying `FROM`/`WHERE` logic — **but it forbids dropping, renaming, reordering, or changing the data type of existing output columns!** Doing any of those requires `DROP VIEW ... CASCADE` (or a versioned `v2` view + swap).

> [!IMPORTANT]
> **PostgreSQL 15+ Security Hardening (`security_invoker` + `security_barrier`):**
> * **The Classic Privilege Escalation Trap:** Prior to PostgreSQL 15, views always checked table permissions and Row-Level Security (RLS) as the **view owner**, not the querying user — meaning a view created by an admin silently bypassed RLS! Always set **`WITH (security_invoker = true)`** on new views so permissions and RLS enforce the **calling user's** identity.
> * **The Error-Oracle Leak (`security_barrier`):** Without `security_barrier = true`, the planner may push a cheap user-supplied filter (like `WHERE 1 / (salary - 100000) = 1`) *ahead* of the view's security `WHERE` filter — leaking hidden rows via division-by-zero errors! Set **`WITH (security_invoker = true, security_barrier = true)`** on security/PII-filtering views.

---

## 2.2 Updatable Views, `CHECK OPTION` & `INSTEAD OF` Triggers

In PostgreSQL, **simple views** (selecting from a single table with no `JOIN`, `GROUP BY`, `HAVING`, `DISTINCT`, `UNION`, window functions, or `LIMIT`) are **automatically updatable**: an `INSERT`, `UPDATE`, or `DELETE` against the view translates directly into DML on the base table.

**The Disappearing-Row Problem & `CHECK OPTION`:**
Imagine `v_active_eu_customers` filters `WHERE country_code IN ('DE', 'FR', 'NL', 'IE', 'ES') AND is_active = TRUE`. Without a check option, a user could `UPDATE v_active_eu_customers SET country_code = 'US'` and silently make a row vanish from their own view!
- Adding **`WITH LOCAL CHECK OPTION`** validates only the current view's `WHERE` clause.
- Adding **`WITH CASCADED CHECK OPTION`** validates the current view's `WHERE` clause **plus all underlying views** it builds on — raising **`SQLSTATE 44000`** (`with_check_option_violation`) if a write would escape the view's filter.

**Complex multi-table views:** Views with `JOIN` or aggregations are read-only by default, unless you attach an **`INSTEAD OF INSERT / UPDATE / DELETE` trigger** that manually routes writes to each underlying base table.

---

## 2.3 What Is a Materialized View? (Definition, Disk Persistence & Indexing)

A **Materialized View** (`CREATE MATERIALIZED VIEW`) runs a query **once**, writes the resulting rows **physically onto disk as heap pages** (just like a read-only table), and stops updating automatically. Subsequent `SELECT`s read the precomputed snapshot directly in sub-millisecond time without re-running expensive multi-million-row joins or aggregations.

### Why Developers Use Materialized Views Every Day
1. **Heavy BI dashboards & leaderboards:** Precompute `mv_daily_revenue_by_region` or `mv_product_sales_leaderboard` once every 15 minutes instead of hammering OLTP tables on every dashboard page refresh.
2. **Custom indexes on computed results:** Because a materialized view has real heap pages on disk, you can build **B-Tree, GIN, or BRIN indexes** directly on aggregated or JSON-flattened columns!
3. **Slow cross-schema reporting:** Isolate heavy `GROUP BY` / window aggregations from live customer traffic.

### Lifecycle Options: `WITH DATA` vs `WITH NO DATA`
- **`WITH DATA` *(default)*:** Executes the query immediately during `CREATE MATERIALIZED VIEW` and populates disk pages (can hold locks / take minutes during migrations!).
- **`WITH NO DATA`:** Creates the metadata shell instantaneously during a deploy, leaving it unreadable (`ERROR: materialized view has not been populated`) until an out-of-band `REFRESH MATERIALIZED VIEW` runs.

---

## 2.4 Views vs Materialized Views: Comparison, Refresh Locks & Alternatives

| Dimension | Standard View (`CREATE VIEW`) | Materialized View (`CREATE MATERIALIZED VIEW`) |
| :--- | :--- | :--- |
| **What it actually is** | Saved SQL query (`pg_rewrite` AST rule); **virtual table** | **Physically persisted table snapshot** on disk |
| **Storage footprint** | Zero data pages (catalog metadata only) | Heap pages + TOAST + any indexes you create |
| **Data freshness** | **100% real-time** (always reflects latest committed rows) | **Stale** as of the last `REFRESH MATERIALIZED VIEW` |
| **Read latency** | Same as running the underlying query (scales with base-table cost) | Fast sequential/index scan over pre-aggregated rows |
| **Write overhead on base tables** | Zero | Zero during normal `INSERT`/`UPDATE`; burst I/O + WAL during `REFRESH` |
| **Can have its own indexes?** | ❌ No (relies on base table indexes via query pushdown) | ✅ **Yes** (B-Tree, GIN, BRIN, Unique) |
| **Directly updatable?** | ✅ Yes (simple single-table views or `INSTEAD OF` triggers) | ❌ Read-only (`INSERT`/`UPDATE`/`DELETE` forbidden) |
| **Best everyday use case** | PII masking, column abstraction, live operational joins | Dashboards, leaderboards, heavy aggregations tolerating 5–60 min lag |

### Refresh Locking Behavior: Standard vs `CONCURRENTLY`

| Refresh Command | Lock Held | Readers (`SELECT`) Blocked? | Requirements & Trade-Offs |
| :--- | :--- | :--- | :--- |
| `REFRESH MATERIALIZED VIEW mv` | **`ACCESS EXCLUSIVE`** | **YES** (every `SELECT` queues!) | Truncates and rewrites the whole heap cleanly; fastest total write time, zero diff overhead, **causes read downtime**. |
| `REFRESH MATERIALIZED VIEW CONCURRENTLY mv` | **`EXCLUSIVE`** (allows `ACCESS SHARE`) | **NO** (readers see old snapshot via MVCC!) | 1. Must already be populated (`WITH DATA`).<br>2. Must have at least one **non-partial `UNIQUE INDEX`** covering all rows.<br>3. Runs slower & generates more WAL/dead tuples because PG builds a temp snapshot, diffs old vs new by the unique key, and issues `INSERT`/`UPDATE`/`DELETE` + relies on `VACUUM`. |

> [!TIP]
> **When Developers Outgrow Materialized Views:**
> PostgreSQL does **not** support incremental materialized view maintenance natively: `REFRESH` always re-executes the *entire* underlying query from scratch. Once your base table reaches hundreds of millions of rows and a full `REFRESH` takes 10+ minutes, replace the Materialized View with an **incremental summary table** maintained via **scheduled batch procedures / dbt incremental models** (`WHERE updated_at >= last_watermark`) or trigger-driven counters.

---

# 3. Stored Procedures vs Functions

Both **Functions** and **Stored Procedures** store reusable database-side logic inside PostgreSQL (`pg_proc`), written in SQL, `PL/pgSQL`, or external languages. Yet developers frequently choose the wrong one because they have very different **call contracts, planner rules, and transaction powers**.

---

## 3.1 What Is a Function? (`CREATE FUNCTION`, Inlining & Planner Volatility)

A **Function** is a reusable computation block that **must return a result** (a single scalar like `BIGINT`/`TEXT`, a composite `RECORD`, a `TRIGGER`, or a multi-row table via `RETURNS TABLE(...)` / `SETOF`). Crucially, functions are **expressions** — you embed them directly inside SQL statements (`SELECT`, `WHERE`, `JOIN`, `ORDER BY`, `VIEW`, `CHECK`, generated columns, and expression indexes).

```sql
-- Pure SQL function: PostgreSQL can inline this directly into the caller's query plan!
CREATE OR REPLACE FUNCTION prod_core.fn_mask_email(p_email TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
STRICT
PARALLEL SAFE
AS $$
    SELECT LEFT(SPLIT_PART(p_email, '@', 1), 2) || '***@' || SPLIT_PART(p_email, '@', 2);
$$;
```

### Four Crucial Function Mechanics Developers Hit Every Day
1. **SQL Function Inlining (`LANGUAGE SQL` vs `LANGUAGE plpgsql`):**
   - A simple single-expression `LANGUAGE SQL` function (without `SECURITY DEFINER`, `SET` configs, or `STRICT` blocking null-preserving rewrites) can be **inlined by the planner** — meaning zero function-call overhead and full index usage on the underlying expression!
   - A `LANGUAGE plpgsql` function is an **opaque black box** to the SQL planner: it enters a procedural interpreter per call and acts as an optimization fence. Prefer `LANGUAGE SQL` for pure reusable expressions and small lookups; use `PL/pgSQL` when you need variables, `IF`/`LOOP`, `INTO STRICT`, or `EXCEPTION` handling.
2. **Planner Volatility (`IMMUTABLE` vs `STABLE` vs `VOLATILE`):**
   Marking volatility correctly isn't optional decoration — the query planner uses it to decide **index usability, caching, and parallel execution**:
   * **`IMMUTABLE`:** Output depends *solely* on arguments, forever (never reads tables or `NOW()`). **Required** for expression indexes (`CREATE INDEX ... ON t (fn(col))`) and generated columns. *Trap:* Marking a table-reading or time-dependent function `IMMUTABLE` causes stale index entries and silently wrong query results!
   * **`STABLE`:** Returns the same result for identical arguments **within a single SQL statement** (can read tables via snapshot or call `NOW()`, **cannot** modify the database). Allows index scans (`WHERE created_at >= fn_cutoff()`) because the planner evaluates it once per scan!
   * **`VOLATILE` *(the default)*:** Can change on every single row (e.g., `random()`, `clock_timestamp()`, `nextval()`, or functions performing `INSERT`/`UPDATE`/`DELETE`). Forces **per-row re-evaluation** and **blocks index scans** when placed on the right side of `WHERE col = fn()`.
3. **`STRICT` (`RETURNS NULL ON NULL INPUT`):** Skips executing the function body and returns `NULL` automatically if *any* input parameter is `NULL` (preventing bugs or wasted work, though watch out if you intentionally want `COALESCE`-like handling on `NULL` inputs).
4. **`PARALLEL SAFE`:** Signals PostgreSQL's parallel query workers can safely execute the function; functions are **`PARALLEL UNSAFE` by default**, meaning a missing `PARALLEL SAFE` on a tiny helper function in `SELECT` or `WHERE` silently disables parallel scans on a 50M-row table!

---

## 3.2 What Is a Stored Procedure? (`CREATE PROCEDURE`, `CALL` & Orchestration)

A **Stored Procedure** (added in **PostgreSQL 11**) is a **standalone imperative workflow** invoked via the top-level **`CALL sp_name(...)`** command rather than `SELECT`. It has **no direct return value** (it communicates output via `INOUT` / `OUT` parameters or table side effects) and **cannot** appear inside a `SELECT`, `WHERE`, `VIEW`, or expression index.

Why did PostgreSQL add Procedures when Functions already existed? Because **Functions run strictly inside the caller's single transaction and cannot `COMMIT` or `ROLLBACK` mid-execution**. Stored Procedures exist specifically for:
1. **Multi-step transactional domain workflows** (e.g., `sp_place_order`: validate stock with `FOR UPDATE`, reserve inventory, insert `orders` + `order_items`, emit `event_log`).
2. **Chunked batch ETL / backfill / settlement jobs** that `COMMIT` every N rows so locks release and WAL stays bounded.
3. **DDL & operational maintenance automation** (e.g., `sp_create_monthly_partitions`, `sp_refresh_analytics_matviews`).

---

## 3.3 Functions vs Stored Procedures: Comparison & DB vs App-Code Trade-Offs

| Dimension | `CREATE FUNCTION` | `CREATE PROCEDURE` (PG 11+) |
| :--- | :--- | :--- |
| **What it actually is** | Reusable SQL/procedural expression returning a value or table | Standalone imperative command / workflow unit |
| **How you invoke it** | `SELECT fn(...)`, `FROM fn(...)`, `WHERE`, `VIEW`, Triggers, Expression Indexes | `CALL sp(...)` (standalone statement only) |
| **Return value** | Scalar, `RECORD`, `SETOF`, or `RETURNS TABLE (...)` | No direct return type (uses `INOUT` / `OUT` params) |
| **Transaction control (`COMMIT`/`ROLLBACK`)** | ❌ **Forbidden** (always bound to caller's transaction) | ✅ **Allowed** inside body (with specific caveats below!) |
| **Volatility & Parallelism** | `IMMUTABLE` / `STABLE` / `VOLATILE` + `PARALLEL SAFE` | Not applicable (never inside query plans) |
| **Can contain DDL (`CREATE TABLE`, `ANALYZE`)?** | Restricted (e.g., `VACUUM` forbidden; cannot switch transactions) | ✅ Yes (including multi-step DDL + `COMMIT` between steps) |
| **Everyday use case** | Formatting, price/tax lookup, table-valued queries, trigger functions | Atomic write commands, batch backfills, partition/matview maintenance |

### Everyday Engineering Question: *Should Logic Live in Postgres (`PROCEDURE`/`FUNCTION`) or Application Code?*

| Keep It in Application Code (Python/Go/TS) When... | Put It in a Postgres Function / Procedure When... |
| :--- | :--- |
| Logic needs external HTTP calls, queues, complex domain objects, unit test suites, or horizontal stateless CPU scaling. | You need **1 round-trip instead of 10** over high-volume data (data-locality: move compute to the data, not 5M rows over the network). |
| You deploy frequently via CI/CD and want a single Git codebase without database migration coupling. | Multiple independent clients (API + ETL + BI scripts) must share identical atomic write invariants or batch `COMMIT` loops inside the DB. |
| **Rule of thumb:** Avoid putting sprawling 2,000-line business orchestration in `PL/pgSQL` where debugging, code review, and dependency testing are painful; use SQL/functions for **set-based data logic** and procedures for **chunked DB maintenance or strict multi-step atomic DB commands**. | |

---

## 3.4 Transaction Control (`COMMIT` / `ROLLBACK`) Inside Batch Procedures

Imagine backfilling or settling 5,000,000 rows inside a single `FUNCTION` or single transaction:
- Every updated row holds row locks until the very end.
- One giant transaction pins MVCC `xmin` for the entire duration, blocking `VACUUM` across the whole database!
- If row #4,999,999 fails, all 4,999,998 rows roll back and waste minutes of work.

A `PROCEDURE` solves this by committing in small batches:
```sql
LOOP
    UPDATE prod_core.orders SET order_status = 'SETTLED'
    WHERE order_id IN (
        SELECT order_id FROM prod_core.orders
        WHERE order_status = 'DELIVERED'
        LIMIT 1000
        FOR UPDATE SKIP LOCKED
    );
    EXIT WHEN NOT FOUND;
    COMMIT; -- Releases row locks, flushes WAL, lets VACUUM advance xmin!
END LOOP;
```

> [!WARNING]
> **Three PostgreSQL Restrictions Where `COMMIT` Inside a `PROCEDURE` Fails (`invalid_transaction_termination`):**
> 1. **Called inside an explicit `BEGIN ... COMMIT` block:** The caller owns the outer transaction, so the procedure cannot commit mid-flight.
> 2. **Inside a `BEGIN ... EXCEPTION` block:** An exception handler creates a **subtransaction (savepoint)**; PostgreSQL forbids `COMMIT`/`ROLLBACK` while a subtransaction is active.
> 3. **Declared with `SECURITY DEFINER` or a procedure-level `SET search_path = ...` header:** PostgreSQL forbids transaction control inside procedures that push a `SET` config or security context on entry! *(If a procedure needs `COMMIT` loops, keep it `SECURITY INVOKER` without a header `SET` clause and schema-qualify all table names explicitly inside the body!)*

---

## 3.5 `SECURITY DEFINER` Hardening, `search_path` Hijacking & `PUBLIC` Execute Trap

By default, functions and procedures execute as **`SECURITY INVOKER`** (with the calling user's permissions). Sometimes you intentionally grant **`SECURITY DEFINER`** so a low-privilege app role can call `CALL prod_core.sp_place_order(...)` without granting that role raw `UPDATE` permission on `regional_inventory`.

1. **Always pin `search_path` (excluding `pg_temp`) on `SECURITY DEFINER`:**
   ```sql
   CREATE OR REPLACE PROCEDURE prod_core.sp_place_order(...)
   LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = pg_catalog, prod_core, prod_audit
   AS $$ ... $$;
   ```
   Without pinning `search_path`, a caller can create a `pg_temp` table or operator with the same name as a referenced object, causing the elevated owner session to execute attacker-controlled objects!
2. **Watch the Default `PUBLIC` Execute Grant:**
   In PostgreSQL, **any newly created function or procedure grants `EXECUTE` to `PUBLIC` (every DB user!) automatically**. For privileged `SECURITY DEFINER` routines, immediately revoke `PUBLIC`:
   ```sql
   REVOKE ALL ON PROCEDURE prod_core.sp_place_order FROM PUBLIC;
   GRANT EXECUTE ON PROCEDURE prod_core.sp_place_order TO app_writer_role;
   ```

---

# 4. Temporary Tables vs UNLOGGED Tables vs CTEs

Developers constantly ask: *"I need to break a multi-step query or ETL pipeline into intermediate stages — should I use a **CTE (`WITH`)**, a **Temporary Table**, or an **`UNLOGGED` Table**?"*

Each lives at a completely different layer of PostgreSQL's storage and execution model. Let's look at what each actually is before comparing them.

---

## 4.1 What Is a CTE (`WITH`)? (Single-Query Scope & PG 12+ Materialization)

A **Common Table Expression (`WITH ...`)** is a **named temporary subquery whose lifetime is strictly a single SQL statement**. It is not an object stored in `pg_class`, other queries or sessions cannot reference it, you cannot build indexes on it, and you cannot run `ANALYZE` on it.

### Everyday Use Cases
1. **Readable step-by-step SQL:** Break complex filtering, deduplication (`ROW_NUMBER() OVER (...)`), and aggregation into clean top-to-bottom stages.
2. **Hierarchies & graphs (`WITH RECURSIVE`):** Traverse org charts, category trees, or bill-of-materials in one query.
3. **Writable CTE Pipelines (Atomically Move Rows in One Statement):**
   ```sql
   WITH moved_rows AS (
       DELETE FROM prod_core.pending_queue
       WHERE processed_at < NOW() - INTERVAL '7 days'
       RETURNING *
   )
   INSERT INTO prod_archive.processed_queue
   SELECT * FROM moved_rows;
   ```

### Crucial Internal: PostgreSQL 12+ Materialization Change (`MATERIALIZED` vs `NOT MATERIALIZED`)
- **Before PG 12:** Every CTE was an **optimization fence** — PostgreSQL executed the CTE completely into a memory/disk tuplestore *first*, blocking outer `WHERE` filters and indexes from pushing down into the CTE!
- **PostgreSQL 12+:** Non-recursive CTEs referenced **only once** (and without side-effecting `INSERT`/`UPDATE`/`DELETE`) are automatically **inlined (`NOT MATERIALIZED`)** like a regular subquery so predicates push down to indexes!
- If a CTE is referenced **multiple times**, PostgreSQL **materializes** it once into an internal tuplestore by default. You can override either behavior explicitly: `WITH expensive_calc AS MATERIALIZED (...)` or `AS NOT MATERIALIZED (...)`.

---

## 4.2 What Is a Temporary Table? (`CREATE TEMP TABLE`, `ON COMMIT` Modes & `PgBouncer`)

A **Temporary Table (`CREATE TEMP TABLE ...`)** is a **real, physical heap table created inside a session-private schema (`pg_temp_N`)** that is **completely invisible to all other database connections**. It:
- Lives in per-backend memory (**`temp_buffers`**, spilling to temporary disk files under `base/pgsql_tmp` if it exceeds `temp_buffers`).
- **Bypasses WAL (`pg_wal`)** and **streaming replication**, making inserts/updates dramatically faster than regular tables.
- Supports **full B-Tree/GIN/Hash indexes**, constraints, and manual `ANALYZE`.
- **Automatically drops itself** when your database connection closes.

### Lifecycle Options (`ON COMMIT`)
* **`ON COMMIT PRESERVE ROWS` *(default)*:** Rows stay alive across multiple `COMMIT`s until the session disconnects.
* **`ON COMMIT DELETE ROWS`:** The empty table structure persists across transactions, while rows truncate automatically on every `COMMIT` (ideal inside multi-batch loops).
* **`ON COMMIT DROP`:** Both rows and the table itself vanish immediately at `COMMIT` (cleanest for multi-step SQL inside one explicit `BEGIN ... COMMIT` block).

### Three Everyday Temporary-Table Traps
1. **Autovacuum NEVER touches `TEMP` tables:** After bulk-loading a temp table, PostgreSQL has **zero statistics** for it and assumes a tiny default row estimate — often picking catastrophic Nested Loop joins! Always run **`ANALYZE tmp_table;`** right after loading it.
2. **The `pg_temp` Schema Shadowing Hazard:** PostgreSQL **always searches `pg_temp` first** before `public` or any schema in `search_path` (even if `pg_temp` isn't listed!). Never name a temp table identically to a permanent table (`orders`) without schema-qualifying permanent references (`prod_core.orders`).
3. **The Connection Pooler (`PgBouncer` Transaction Pooling) Trap:** Most production apps sit behind `PgBouncer` in **transaction pooling** mode, where consecutive queries from your app may land on *different* backend PostgreSQL sessions (or reuse a backend session from another request!). Session-scoped temp tables (`PRESERVE ROWS`) will either randomly fail with *"relation does not exist"* or leak *"already exists"* errors. **With transaction pooling, wrap temp tables in an explicit `BEGIN ... COMMIT` transaction using `ON COMMIT DROP`** (or use CTEs / `UNLOGGED` tables keyed by `job_id`).

---

## 4.3 What Is an `UNLOGGED` Table? (WAL-Free Shared Staging & Crash Trade-Offs)

An **`UNLOGGED` Table** (`CREATE UNLOGGED TABLE ...`) is a **normal, persistent, multi-session table** inside a regular schema (`prod_audit.etl_staging_imports`) that **skips writing to the Write-Ahead Log (`pg_wal`)**.

Because it skips WAL `fsync` overhead, bulk writes and updates run **2x–5x faster** than permanent tables while still supporting:
- Visibility across **all concurrent sessions and workers** (unlike `TEMP` tables!).
- Full **indexes**, **Autovacuum**, **`ANALYZE` statistics**, and survival across clean server restarts / `pg_ctl stop`.

**The Two Hard Trade-Offs:**
1. **Zero crash recovery:** After any unclean crash, OOM kill, or failover, PostgreSQL automatically **truncates every `UNLOGGED` table completely empty** (`0` rows) during startup recovery (only the table schema survives).
2. **Zero streaming replication:** Because `UNLOGGED` changes aren't in WAL, **streaming read replicas cannot query `UNLOGGED` tables** (`ERROR: cannot access temporary or unlogged relations during recovery`).

**Everyday use cases:** High-speed ETL/ELT landing zones where raw files can be re-loaded from S3/Kafka on failure, ephemeral job queues/scratch caches, or intermediate staging before transforming into permanent logged marts (`INSERT INTO prod_core... SELECT ... FROM prod_audit.etl_staging_imports`). You can even convert an unlogged table to logged later (`ALTER TABLE ... SET LOGGED`, which writes the whole table to WAL once!).

---

## 4.4 CTEs vs Temporary Tables vs `UNLOGGED` Tables vs Permanent Tables

| Dimension | CTE (`WITH`) | `TEMP` Table | `UNLOGGED` Table | Permanent (`LOGGED`) Table |
| :--- | :--- | :--- | :--- | :--- |
| **Scope & Visibility** | Single SQL statement | **One session only** (`pg_temp_N`) | **All sessions** (standard schema) | **All sessions** (standard schema) |
| **Lifetime** | Duration of 1 query | Session (or `ON COMMIT DROP`) | Persistent across clean restarts | Persistent forever |
| **WAL Logged?** | No (tuplestore / inlined) | **No** (temp buffers / local tmp disk) | **No** (skips `pg_wal` → 2x–5x faster writes) | **Yes** (full WAL durability) |
| **Survives Crash?** | N/A | ❌ Destroyed | ❌ **Truncated to 0 rows** on crash | ✅ Full ACID crash recovery |
| **Readable on Read Replicas?** | ✅ Yes | ❌ (Only on primary or local replica session) | ❌ **Forbidden on replicas** | ✅ Yes |
| **Supports Indexes & `ANALYZE`?** | ❌ No | ✅ Yes (must run **manual `ANALYZE`**) | ✅ Yes (Autovacuum runs normally) | ✅ Yes (Autovacuum runs normally) |
| **Safe with PgBouncer Transaction Pooling?** | ✅ Yes | ⚠️ Only inside `BEGIN ... ON COMMIT DROP` | ✅ Yes (key rows by `batch_id`) | ✅ Yes |
| **Best Everyday Use Case** | Readable multi-step SQL, hierarchies, `DELETE...RETURNING` | Multi-step session-private transforms needing indexes | High-speed shared ETL staging reloadable from S3/Kafka | System-of-record OLTP & analytics tables |

---

# 5. Declarative Partitioning in PostgreSQL

**Declarative Partitioning** lets you split one huge logical parent table (which itself holds **zero rows** — only metadata) into multiple smaller physical child tables (**partitions**) based on a partition key (`created_at`, `region_code`, `customer_id`). To SQL callers, it looks like a single table; to PostgreSQL's storage and vacuum engines, each partition is an independent heap + index set.

> [!IMPORTANT]
> **The Partitioning Golden Rule:**
> Partitioning is **NOT** a silver bullet to speed up single-row lookups on a 5 GB table! In fact, querying a partitioned table *without* filtering on the partition key scans **more** B-Trees (one per partition) and takes **longer** to plan.
> Partitioning shines when tables reach **tens to hundreds of GB+**, because it gives you:
> 1. **Instant $O(1)$ data retention / archival** (`DETACH PARTITION` / `DROP TABLE` instead of catastrophic `DELETE` bloat).
> 2. **Hot working-set isolation:** Keep the current month's B-Tree indexes pinned in `shared_buffers` RAM while cold historical partitions sit untouched on disk.
> 3. **Bounded `VACUUM` & maintenance:** Autovacuum and `REINDEX` operate on manageable 5–20 GB child tables instead of locking or thrashing a monolithic 2 TB heap.

---

## 5.1 `RANGE`, `LIST`, `HASH` & Sub-Partitioning Strategies

```mermaid
flowchart TD
    Part["Declarative Partitioning<br/>(Partitioned Parent = Metadata Only)"] --> Range["RANGE<br/>Time-series (created_at monthly/daily)<br/>Fast O(1) retention via DETACH"]
    Part --> List["LIST<br/>Discrete categories (region_code: NA, EU, APAC)<br/>Regional locality & tenant isolation"]
    Part --> Hash["HASH<br/>Even distribution by UUID / customer_id<br/>Parallel I/O & smaller B-Trees per shard"]

    classDef p fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#f8fafc;
    classDef c fill:#0f766e,stroke:#14b8a6,stroke-width:2px,color:#f8fafc;
    class Part p;
    class Range,List,Hash c;
```

- **`RANGE` (Most Common):** Contiguous non-overlapping `[from, to)` bounds — ideal for append-only timestamps (`orders`, `event_log`) or numeric IDs.
- **`LIST`:** Explicit discrete values (`region_code IN ('NA', 'EU', 'APAC')`) — ideal when partitions map to business units, regions, or data residency rules.
- **`HASH`:** Distributes rows evenly across $N$ modulus buckets (`MODULUS 8, REMAINDER 0..7`) — ideal when no natural time/region filter exists and you want smaller B-Tree indexes across high-cardinality IDs.
- **Composite (Sub-Partitioning):** Partition first by `RANGE (created_at)` (for retention) and sub-partition each month by `HASH (tenant_id)` or `LIST (region_code)` when individual monthly partitions still exceed ~50–100 GB.

**Sizing Heuristic:** Aim for **dozens to a few hundred partitions** (roughly 5–50 GB per partition), **not thousands of tiny 5 MB daily partitions**. Query planning time and lock acquisition scale with the number of unpruned partitions!

---

## 5.2 Primary Key, Foreign Key & Index Propagation Rules

1. **The Global Uniqueness Rule:**
   Any `PRIMARY KEY` or `UNIQUE` constraint on a partitioned table **must include all partition key columns** (e.g., `PRIMARY KEY (order_id, created_at)`). PostgreSQL maintains B-Tree unique indexes **locally per partition** — it has no global cross-partition unique index, so uniqueness can only be guaranteed if the partition key prevents the same key from landing in two different partitions!
2. **Automatic Index Propagation:**
   Running `CREATE INDEX idx_orders_cust ON prod_core.orders (customer_id)` on the parent automatically creates matching child indexes on every existing and future attached partition.
   *Zero-downtime indexing tip on huge partitioned tables:* Run `CREATE INDEX ON ONLY prod_core.orders (...)` (metadata-only shell), build `CREATE INDEX CONCURRENTLY` on each child partition one by one, and attach them with `ALTER INDEX ... ATTACH PARTITION`!
3. **Partitioned Foreign Keys (PG 12+):**
   Partitioned tables can both reference other tables AND be referenced by composite FKs (`order_items(order_id, order_created_at) REFERENCES orders(order_id, created_at)`).

---

## 5.3 Static & Dynamic Partition Pruning (+ Non-Sargable Traps)

With `enable_partition_pruning = on` (default), PostgreSQL skips reading irrelevant partitions in two ways:
- **Static Pruning (Plan Time):** Literal filters (`WHERE created_at >= '2026-12-01' AND created_at < '2027-01-01'`) allow the planner to eliminate 11 of 12 monthly partitions before execution even starts (`Subplans Removed` isn't even needed — unneeded partitions don't appear in `EXPLAIN`!).
- **Dynamic Pruning (Execution Time):** Parameterized queries (`$1`), `STABLE` functions (`NOW() - INTERVAL '7 days'`), or nested-loop/hash joins evaluate bounds at runtime (`Subplans Removed: 11` in `EXPLAIN ANALYZE`).

> [!WARNING]
> **Everyday Pruning Killers (Non-Sargable Predicates):**
> Wrapping the partition column in a function or casting types **disables partition pruning completely**, forcing PostgreSQL to scan **every partition**:
> * ❌ `WHERE DATE_TRUNC('month', created_at) = '2026-12-01'` → scans all partitions!
> * ❌ `WHERE created_at::date = '2026-12-01'` (when `created_at` is `TIMESTAMPTZ`) → scans all partitions!
> * ✅ `WHERE created_at >= '2026-12-01 00:00:00+00' AND created_at < '2027-01-01 00:00:00+00'` → **prunes cleanly!**

---

## 5.4 Online Lifecycle Archival (`DETACH PARTITION CONCURRENTLY` & The `DEFAULT` Partition Trap)

Deleting 50 million expired log rows with `DELETE FROM prod_audit.event_log WHERE created_at < ...` generates gigabytes of WAL, millions of dead tuples, replication lag, and hours of `VACUUM` I/O. With monthly `RANGE` partitioning, archiving or purging an entire month is an instant metadata operation:

```sql
-- PostgreSQL 14+: Detach online without blocking concurrent SELECT/INSERT/UPDATE!
ALTER TABLE prod_audit.event_log
    DETACH PARTITION prod_audit.event_log_2026_09 CONCURRENTLY;

-- Move to cold archive schema (or pg_dump to S3 Parquet and DROP TABLE!)
ALTER TABLE prod_audit.event_log_2026_09
    SET SCHEMA prod_archive;
```

> [!CAUTION]
> **The `DEFAULT` Partition Trap:**
> 1. PostgreSQL **forbids `DETACH PARTITION ... CONCURRENTLY`** if the parent table has a `DEFAULT` partition (`cannot detach partitions concurrently when a default partition exists`).
> 2. Adding a new monthly partition (`2027_01`) while a `DEFAULT` partition exists forces an **`ACCESS EXCLUSIVE` full scan of the `DEFAULT` partition** to confirm no rows belong in `2027_01`!
> **Production rule:** On time-series tables designed for rolling `DETACH CONCURRENTLY` retention, **omit the `DEFAULT` partition** and pre-create future partitions ahead of time via a scheduled procedure (`sp_create_monthly_partitions`).

---

# 6. Practice: When Should Each Object Be Used?

### Architectural Decision Matrix

| Decision Pair | Choose Option A When... | Choose Option B When... |
| :--- | :--- | :--- |
| **View vs Materialized View** | **View:** Data must be 100% live (`v_customer_public_profile`), or base-table indexes already answer fast. | **Matview:** Heavy aggregations tolerate lag (`mv_daily_revenue_by_region`) and need sub-ms reads + `CONCURRENTLY` refresh. |
| **Function vs Stored Procedure** | **Function:** Read-only/pure calculation composable inside `SELECT`/`WHERE`/`VIEW`/expression index (`fn_effective_unit_price`). | **Procedure:** Multi-step atomic write commands (`sp_place_order`), chunked `COMMIT` loops (`sp_batch_settle_pending_orders`), or partition DDL. |
| **CTE vs Temp Table vs Unlogged Table** | **CTE:** Single-query readability or atomic `DELETE...RETURNING`. **Temp Table:** Session-private pipeline needing indexes & `ANALYZE`. | **Unlogged Table:** Multi-session shared staging reloadable from S3/Kafka where crash-truncation is acceptable. |
| **Partitioning vs Composite Index** | **Partitioning:** Table is large (>50–100 GB) OR needs O(1) `DETACH` retention / hot-cold RAM isolation. | **Composite/BRIN Index:** Table is <50 GB and you only need fast point/range lookups without rolling drops. |
| **`CHECK` vs FK Lookup vs `EXCLUDE`** | **`CHECK`:** Static row-local rule (`stock_qty >= 0`). **FK Table:** Mutable catalog (`currencies`). | **`EXCLUDE USING gist`:** Cross-row interval non-overlap (`product_promo_windows`). |

### Six Real-World Developer Scenarios (Everyday Triage)
1. ***"Our analytics dashboard spins for 12 seconds on every page load."*** → Start with indexing + `EXPLAIN ANALYZE`; if the query genuinely aggregates millions of rows across joins and 5–15 min lag is fine, create a **Materialized View** with a `UNIQUE INDEX` and refresh it `CONCURRENTLY` on a cron/Airflow schedule.
2. ***"PgBouncer in production started throwing `ERROR: relation tmp_ids already exists`!"*** → Never leave session-scoped `TEMP` tables lying around under transaction pooling. Switch to a **CTE**, use `BEGIN; CREATE TEMP TABLE ... ON COMMIT DROP; ... COMMIT;`, or key rows by `job_id` in a shared **`UNLOGGED` table**.
3. ***"My temp-table join query ran in 20 ms locally and 45 seconds in staging!"*** → Autovacuum skips `TEMP` tables. Run **`ANALYZE tmp_table;`** right after bulk-loading rows so the planner stops assuming default row counts and picking Nested Loops.
4. ***"We need to backfill 30M rows without blocking live API writes or blowing up locks."*** → Write a **`PROCEDURE`** (without `SECURITY DEFINER` or header `SET`) that processes 1,000–5,000 rows per batch with `FOR UPDATE SKIP LOCKED` and issues **`COMMIT`** after each iteration.
5. ***"We have a 400 GB `events` table and `DELETE WHERE created_at < ...` kills database I/O every Sunday."*** → Switch to monthly **`RANGE` partitioning** without a `DEFAULT` partition, pre-create future partitions, and run **`DETACH PARTITION ... CONCURRENTLY`** + export/drop.
6. ***"We added `CHECK (discount_pct <= 50)` and somehow `NULL` discounts slipped past, or `ALTER TABLE` caused a 504 outage."*** → Pair `CHECK` with **`NOT NULL`**, and deploy constraints to live tables using **`NOT VALID` → `VALIDATE CONSTRAINT`** with `SET lock_timeout = '2s'`.

---

# 7. Build: Production-Style PostgreSQL Database (`prod_core`)

In `weekly/week_07/`, we built and verified a layered production e-commerce & financial ledger database across four schemas (`prod_core`, `prod_analytics`, `prod_audit`, `prod_archive`):

```mermaid
flowchart LR
    subgraph Core["prod_core (OLTP)"]
        C["customers & customer_addresses"]
        P["products & product_promo_windows (GiST EXCLUDE)"]
        O["orders (RANGE by month)"]
        OI["order_items (RANGE, composite FK)"]
        RI["regional_inventory (LIST by region)"]
    end

    subgraph Analytics["prod_analytics"]
        V["v_order_fulfillment_summary (security_invoker)"]
        MV1["mv_daily_revenue_by_region (UNIQUE IDX)"]
        MV2["mv_product_sales_leaderboard (UNIQUE IDX)"]
    end

    subgraph Audit["prod_audit & prod_archive"]
        EL["event_log (RANGE by month)"]
        AR["prod_archive.event_log_2026_09 (DETACH CONCURRENTLY)"]
        RL["matview_refresh_log & etl_staging_imports (UNLOGGED)"]
    end

    O --> V
    O --> MV1
    OI --> MV2
    EL -.->|"Online Detach"| AR
```

### Files Built in `weekly/week_07/`

| File | Purpose |
| :--- | :--- |
| 00_production_db_init.sql | Schemas (`prod_core`, `prod_analytics`, `prod_audit`, `prod_archive`), `btree_gist`, core domain tables (`currencies`, `customers`, `warehouses`, `products`). |
| 01_constraints_fk_and_check.sql | `UNIQUE NULLS NOT DISTINCT`, `NOT VALID` -> `VALIDATE CONSTRAINT`, `EXCLUDE USING gist`, FK `ON DELETE` policies + indexes, `DEFERRABLE`, 3-valued NULL trap. |
| 02_partitioning_strategy.sql | `RANGE` partitioned `orders`, `order_items`, `event_log`; `LIST` partitioned `regional_inventory`; online `DETACH CONCURRENTLY` archival. |
| 03_views_and_materialized_views.sql | `security_invoker`/`security_barrier` PII view, `WITH CASCADED CHECK OPTION` view, concurrently refreshable materialized views (`WITH DATA` & `WITH NO DATA`). |
| 04_stored_procedures_and_functions.sql | `STABLE` promo pricing function + `SECURITY DEFINER` `sp_place_order` + batch-committing `sp_batch_settle_pending_orders`, `sp_create_monthly_partitions`, `sp_refresh_analytics_matviews`. |
| 05_temporary_and_unlogged_tables.sql | `ON COMMIT DELETE ROWS` / `DROP`, manual `ANALYZE`, `pg_temp` resolution, `UNLOGGED` staging table. |
| 06_when_to_use_each_object_practice.sql | Executable object-selection decision matrix, `EXPLAIN` partition pruning checks, catalog constraint audit. |
| 07_production_db_build_and_seed.sql | End-to-end seed, procedure execution, batch settlement, and concurrent matview refresh. |
| 08_verify_production_db.py | Automated Python deployer & 12-point verification harness against live PostgreSQL. |

---

# 8. Master Database Engineering Cheat Sheet

| Engineering Rule | Why It Matters in Production |
| :--- | :--- |
| **`CHECK (x > 0)` + `NOT NULL`** | `CHECK` alone accepts `NULL` because `UNKNOWN` does not trigger a failure. |
| **`NOT VALID` -> `VALIDATE CONSTRAINT`** | Adds `CHECK` / `FK` constraints to large live tables without `ACCESS EXCLUSIVE` outages (pair with `lock_timeout`). |
| **Always index child Foreign Key columns** | Prevents full sequential scans and lock stalls on child tables during parent `DELETE` / `UPDATE`. |
| **`UNIQUE NULLS NOT DISTINCT` & Partial Indexes** | Enforces unique nullable fallbacks (`NULLS NOT DISTINCT`) and soft-delete / single-default invariants (`WHERE ...`). |
| **`EXCLUDE USING gist`** | Enforces non-overlapping date/time intervals atomically inside the index (`23P01`). |
| **`WITH (security_invoker = true, security_barrier = true)`** | Ensures views respect caller permissions, RLS, and prevent leaky-predicate side-channel attacks (PG 15+). |
| **Non-partial `UNIQUE INDEX` on Materialized Views** | Mandatory prerequisite for non-blocking `REFRESH MATERIALIZED VIEW CONCURRENTLY`. |
| **Volatility & `PARALLEL SAFE` on Functions** | Wrong volatility (`IMMUTABLE` vs `STABLE` vs `VOLATILE`) causes stale indexes or kills index/parallel scans. |
| **Pin `search_path` & `REVOKE ... FROM PUBLIC`** | Mandatory on `SECURITY DEFINER` routines to block `pg_temp` hijacking and unintended `PUBLIC` execution. |
| **Manual `ANALYZE` on `TEMP` Tables (+ `ON COMMIT DROP`)** | Autovacuum skips `pg_temp`; without `ANALYZE`, joins degrade, and without `ON COMMIT DROP`, `PgBouncer` breaks. |
| **Use `UNLOGGED` Only for Re-Loadable Staging** | 2x–5x faster writes by skipping WAL, but truncated to `0` rows on crash and unreadable on replicas. |
| **Avoid Non-Sargable Predicates & `DEFAULT` Partitions** | Wrapping partition keys in `DATE_TRUNC`/casts disables pruning; `DEFAULT` partitions block `DETACH CONCURRENTLY`. |
