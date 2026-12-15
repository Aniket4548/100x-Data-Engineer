"""
100x Data Engineer — Week 7: Production-Style PostgreSQL Database Verifier
=========================================================================
Deploys all Week 7 SQL chapters (`00` through `07`) onto PostgreSQL and runs
automated assertions across constraints, partitioning, views, materialized
views, stored procedures, temp/unlogged tables, and data integrity.

Usage:
    .venv\\Scripts\\python.exe weekly\\week_07\\08_verify_production_db.py
"""

from __future__ import annotations

import os
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import psycopg
from dotenv import load_dotenv
from psycopg import errors as pg_errors


REPO_ROOT = Path(__file__).resolve().parents[2]
WEEK7_DIR = Path(__file__).resolve().parent

SQL_CHAPTERS = [
    "00_production_db_init.sql",
    "01_constraints_fk_and_check.sql",
    "02_partitioning_strategy.sql",
    "03_views_and_materialized_views.sql",
    "04_stored_procedures_and_functions.sql",
    "05_temporary_and_unlogged_tables.sql",
    "06_when_to_use_each_object_practice.sql",
    "07_production_db_build_and_seed.sql",
]


def load_db_kwargs() -> dict[str, Any]:
    """Load PostgreSQL connection settings from repository .env."""
    load_dotenv(REPO_ROOT / ".env")
    required = ["DB_HOST", "DB_PORT", "DB_NAME", "DB_USER", "DB_PASSWORD"]
    missing = [k for k in required if not os.getenv(k)]
    if missing:
        raise RuntimeError(f"Missing required environment variables in .env: {missing}")
    return {
        "host": os.getenv("DB_HOST"),
        "port": int(os.getenv("DB_PORT", "5432")),
        "dbname": os.getenv("DB_NAME"),
        "user": os.getenv("DB_USER"),
        "password": os.getenv("DB_PASSWORD"),
    }


def split_sql_statements(sql_text: str) -> list[str]:
    """Split SQL file into individual statements, respecting strings, comments, and $$ blocks."""
    statements: list[str] = []
    buf: list[str] = []
    i = 0
    n = len(sql_text)
    in_single = False
    in_line_comment = False
    in_dollar = False

    while i < n:
        ch = sql_text[i]
        nxt = sql_text[i : i + 2]

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                buf.append(ch)
            i += 1
            continue

        if in_dollar:
            if nxt == "$$":
                in_dollar = False
                buf.append("$$")
                i += 2
                continue
            buf.append(ch)
            i += 1
            continue

        if in_single:
            buf.append(ch)
            if ch == "'" and i + 1 < n and sql_text[i + 1] == "'":
                buf.append("'")
                i += 2
                continue
            if ch == "'":
                in_single = False
            i += 1
            continue

        if nxt == "--":
            in_line_comment = True
            i += 2
            continue
        if nxt == "$$":
            in_dollar = True
            buf.append("$$")
            i += 2
            continue
        if ch == "'":
            in_single = True
            buf.append(ch)
            i += 1
            continue
        if ch == ";":
            stmt = "".join(buf).strip()
            if stmt:
                statements.append(stmt)
            buf = []
            i += 1
            continue

        buf.append(ch)
        i += 1

    tail = "".join(buf).strip()
    if tail:
        statements.append(tail)
    return statements


def deploy_sql_chapters(db_kwargs: dict[str, Any]) -> None:
    """Execute SQL chapters 00 through 07 sequentially in autocommit mode."""
    with psycopg.connect(**db_kwargs, application_name="week7_deploy", autocommit=True) as conn:
        for fname in SQL_CHAPTERS:
            sql_text = (WEEK7_DIR / fname).read_text(encoding="utf-8")
            stmts = split_sql_statements(sql_text)
            for stmt in stmts:
                conn.execute(stmt)
            print(f"  [DEPLOYED] {fname:<42} ({len(stmts):2d} statements)")


@dataclass
class CheckResult:
    name: str
    passed: bool
    detail: str
    duration_ms: float


def run_check(name: str, fn) -> CheckResult:
    t0 = time.perf_counter()
    try:
        passed, detail = fn()
    except Exception as exc:  # pragma: no cover
        passed, detail = False, f"Unexpected exception: {exc}"
    return CheckResult(name, passed, detail, (time.perf_counter() - t0) * 1000)


def extract_plan_relations(plan_node: dict[str, Any]) -> list[str]:
    """Recursively collect Relation Name entries from an EXPLAIN (FORMAT JSON) tree."""
    relations: list[str] = []
    if "Relation Name" in plan_node:
        relations.append(plan_node["Relation Name"])
    for child in plan_node.get("Plans", []):
        relations.extend(extract_plan_relations(child))
    return relations


def verify_all(db_kwargs: dict[str, Any]) -> list[CheckResult]:
    results: list[CheckResult] = []

    def check_01_check_violation() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            try:
                conn.execute(
                    "INSERT INTO prod_core.products (sku, product_name, category_code, base_price_cents, currency_code) "
                    "VALUES ('BAD-SKU', 'Invalid Negative', 'HARDWARE', -100, 'USD')"
                )
                return False, "Negative price was unexpectedly accepted"
            except pg_errors.CheckViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23514", f"Rejected with SQLSTATE {exc.sqlstate}"

    def check_02_nulls_not_distinct() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            try:
                conn.execute(
                    "INSERT INTO prod_core.discount_rules "
                    "(category_code, country_code, discount_pct, valid_from, valid_to) "
                    "VALUES ('HARDWARE', NULL, 5.00, '2026-10-01+00', '2027-01-01+00')"
                )
                return False, "Duplicate NULL country_code rule was accepted"
            except pg_errors.UniqueViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23505", f"Rejected duplicate NULL key with SQLSTATE {exc.sqlstate}"

    def check_03_exclusion_overlap() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            try:
                conn.execute(
                    "INSERT INTO prod_core.product_promo_windows "
                    "(product_id, promo_price_cents, effective_period, promo_label) "
                    "VALUES (1, 150000, '[2026-11-28 00:00:00+00, 2026-12-10 00:00:00+00)', 'Overlap Promo')"
                )
                return False, "Overlapping promo window was unexpectedly accepted"
            except pg_errors.ExclusionViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23P01", f"Rejected overlap with SQLSTATE {exc.sqlstate}"

    def check_04_fk_restrict() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            try:
                conn.execute("DELETE FROM prod_core.currencies WHERE currency_code = 'USD'")
                return False, "Referenced USD currency delete succeeded unexpectedly"
            except pg_errors.RestrictViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23001", f"Protected parent delete with SQLSTATE {exc.sqlstate}"

    def check_05_deferrable_swap() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            conn.execute(
                "INSERT INTO prod_core.warehouse_routing_priority VALUES (1, 1), (2, 2) "
                "ON CONFLICT (warehouse_id) DO NOTHING"
            )
            conn.commit()
            conn.execute("BEGIN")
            conn.execute("UPDATE prod_core.warehouse_routing_priority SET priority_rank = 2 WHERE warehouse_id = 1")
            conn.execute("UPDATE prod_core.warehouse_routing_priority SET priority_rank = 1 WHERE warehouse_id = 2")
            conn.commit()
            rows = conn.execute(
                "SELECT warehouse_id, priority_rank FROM prod_core.warehouse_routing_priority ORDER BY warehouse_id"
            ).fetchall()
            return rows == [(1, 2), (2, 1)], f"Swapped ranks atomically: {rows}"

    def check_06_partition_pruning() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            plan_json = conn.execute(
                """
                EXPLAIN (FORMAT JSON)
                SELECT order_id, total_cents
                FROM prod_core.orders
                WHERE created_at >= '2026-12-01 00:00:00+00'
                  AND created_at <  '2027-01-01 00:00:00+00'
                """
            ).fetchone()[0]
            rels = extract_plan_relations(plan_json[0]["Plan"])
            return rels == ["orders_2026_12"], f"Scanned partitions={rels}"

    def check_07_detached_archive() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            cnt = conn.execute("SELECT COUNT(*) FROM prod_archive.event_log_2026_09").fetchone()[0]
            in_parent = conn.execute(
                """
                SELECT COUNT(*)
                FROM pg_inherits i
                JOIN pg_class c ON c.oid = i.inhrelid
                WHERE c.relname = 'event_log_2026_09'
                """
            ).fetchone()[0]
            return (cnt == 1 and in_parent == 0), f"archive rows={cnt}, attached_to_parent={in_parent}"

    def check_08_view_check_option() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            try:
                conn.execute(
                    "UPDATE prod_core.v_active_eu_customers SET country_code = 'US' WHERE country_code = 'DE'"
                )
                return False, "Out-of-scope update through CHECK OPTION view succeeded"
            except pg_errors.WithCheckOptionViolation as exc:
                conn.rollback()
                return exc.sqlstate == "44000", f"Rejected with SQLSTATE {exc.sqlstate}"

    def check_09_view_security_options() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            opts = conn.execute(
                """
                SELECT reloptions
                FROM pg_class c
                JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'prod_core' AND c.relname = 'v_customer_public_profile'
                """
            ).fetchone()[0]
            has_invoker = "security_invoker=true" in (opts or [])
            has_barrier = "security_barrier=true" in (opts or [])
            return (has_invoker and has_barrier), f"reloptions={opts}"

    def check_10_promo_procedure_and_settlement() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            promo_order = conn.execute(
                """
                SELECT total_cents, order_status
                FROM prod_core.orders
                WHERE created_at = '2026-11-25 09:00:00+00'
                """
            ).fetchone()
            pending_left = conn.execute(
                "SELECT COUNT(*) FROM prod_core.orders WHERE order_status = 'PENDING'"
            ).fetchone()[0]
            paid_count = conn.execute(
                "SELECT COUNT(*) FROM prod_core.orders WHERE order_status = 'PAID'"
            ).fetchone()[0]
            ok = (promo_order == (179900, "PAID") and pending_left == 0 and paid_count == 6)
            return ok, f"Nov-25 promo order={promo_order}, paid={paid_count}, pending={pending_left}"

    def check_11_matview_refresh_telemetry() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            logs = conn.execute(
                "SELECT matview_name, refresh_mode, row_count FROM prod_audit.matview_refresh_log ORDER BY refresh_id"
            ).fetchall()
            rev_sum = conn.execute(
                "SELECT SUM(settled_revenue_cents) FROM prod_analytics.mv_daily_revenue_by_region"
            ).fetchone()[0]
            orders_sum = conn.execute(
                "SELECT SUM(total_cents) FROM prod_core.orders WHERE order_status = 'PAID'"
            ).fetchone()[0]
            ok = (len(logs) == 2 and all(r[1] == "CONCURRENT" for r in logs) and rev_sum == orders_sum)
            return ok, f"logs={len(logs)} CONCURRENT, matview_rev={rev_sum} == orders_sum={orders_sum}"

    def check_12_unlogged_and_temp() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            pers = conn.execute(
                """
                SELECT relpersistence
                FROM pg_class c
                JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'prod_audit' AND c.relname = 'etl_staging_imports'
                """
            ).fetchone()[0]
            conn.execute("BEGIN")
            conn.execute("CREATE TEMP TABLE tmp_verify_drop (x INT) ON COMMIT DROP")
            conn.execute("INSERT INTO tmp_verify_drop VALUES (42)")
            conn.execute("ANALYZE tmp_verify_drop")
            conn.commit()
            after = conn.execute("SELECT to_regclass('pg_temp.tmp_verify_drop')").fetchone()[0]
            return (pers == "u" and after is None), f"etl_staging relpersistence={pers!r}, temp_after_commit={after}"

    checks = [
        ("01_check_constraint_rejection", check_01_check_violation),
        ("02_unique_nulls_not_distinct", check_02_nulls_not_distinct),
        ("03_exclude_gist_overlap_guard", check_03_exclusion_overlap),
        ("04_fk_on_delete_restrict", check_04_fk_restrict),
        ("05_deferrable_atomic_rank_swap", check_05_deferrable_swap),
        ("06_declarative_partition_pruning", check_06_partition_pruning),
        ("07_detach_concurrently_archive", check_07_detached_archive),
        ("08_view_with_check_option", check_08_view_check_option),
        ("09_view_security_invoker_barrier", check_09_view_security_options),
        ("10_proc_promo_and_batch_settle", check_10_promo_procedure_and_settlement),
        ("11_matview_concurrent_refresh", check_11_matview_refresh_telemetry),
        ("12_unlogged_and_temp_lifecycle", check_12_unlogged_and_temp),
    ]
    for name, fn in checks:
        results.append(run_check(name, fn))
    return results


def main() -> int:
    db_kwargs = load_db_kwargs()
    print("=" * 84)
    print(" 100x DATA ENGINEER — WEEK 7: PRODUCTION-STYLE POSTGRESQL DATABASE VERIFIER")
    print("=" * 84)
    print("[1/2] Deploying SQL chapters (00 through 07)...")
    deploy_sql_chapters(db_kwargs)

    print("\n[2/2] Running automated production engineering assertions...")
    results = verify_all(db_kwargs)
    for res in results:
        tag = "PASS" if res.passed else "FAIL"
        print(f"  [{tag}] {res.name:<34} | {res.duration_ms:6.2f} ms | {res.detail}")

    passed = sum(1 for r in results if r.passed)
    print("\n" + "=" * 84)
    print(f"Summary: {passed}/{len(results)} production database checks passed.")
    print("=" * 84)
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
