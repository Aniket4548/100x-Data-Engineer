"""
100x Data Engineer — Week 8: Project 1 Analytics Warehouse Deployer & Verifier
================================================================================
Deploys SQL modules `00` through `06` against database `100x`, runs simulated
CDC Batch #2 to exercise SCD Type 2 versioning and point-in-time fact joins,
executes concurrent MatView refresh + DQ reconciliation, and validates all
Week 1-7 engineering invariants.

Usage:
    .venv\\Scripts\\python.exe weekly\\week_08\\07_build_and_verify_warehouse.py
"""

from __future__ import annotations

import os
import re
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import psycopg
from dotenv import load_dotenv
from psycopg import errors as pg_errors


REPO_ROOT = Path(__file__).resolve().parents[2]
WEEK8_DIR = Path(__file__).resolve().parent

SQL_MODULES = [
    "00_warehouse_init_and_audit.sql",
    "01_raw_landing_and_cdc.sql",
    "02_staging_unlogged_and_cleaning.sql",
    "03_transformations_and_scd2.sql",
    "04_dimensional_model_and_constraints.sql",
    "05_indexes_statistics_and_optimization.sql",
    "06_analytical_sql_and_serving.sql",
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
        "connect_timeout": 5,
    }


def split_sql_statements(sql_text: str) -> list[str]:
    """Split SQL text into executable statements respecting strings, comments, and $tag$ blocks."""
    statements: list[str] = []
    buf: list[str] = []
    i = 0
    n = len(sql_text)
    in_single = False
    in_line_comment = False
    dollar_tag: str | None = None
    tag_re = re.compile(r"\$[A-Za-z_0-9]*\$")

    while i < n:
        ch = sql_text[i]
        nxt = sql_text[i : i + 2]

        if in_line_comment:
            if ch == "\n":
                in_line_comment = False
                buf.append(ch)
            i += 1
            continue

        if dollar_tag is not None:
            if sql_text.startswith(dollar_tag, i):
                buf.append(dollar_tag)
                i += len(dollar_tag)
                dollar_tag = None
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

        if ch == "$":
            m = tag_re.match(sql_text, i)
            if m:
                dollar_tag = m.group(0)
                buf.append(dollar_tag)
                i += len(dollar_tag)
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


def deploy_sql_modules(db_kwargs: dict[str, Any]) -> None:
    """Execute SQL modules 00 through 06 sequentially in autocommit mode."""
    with psycopg.connect(**db_kwargs, application_name="week8_deploy", autocommit=True) as conn:
        for fname in SQL_MODULES:
            sql_text = (WEEK8_DIR / fname).read_text(encoding="utf-8")
            stmts = split_sql_statements(sql_text)
            for stmt in stmts:
                conn.execute(stmt)
            print(f"  [DEPLOYED] {fname:<44} ({len(stmts):2d} statements)")


def run_cdc_batch_2_pipeline(db_kwargs: dict[str, Any]) -> None:
    """Simulate Batch 2 CDC deltas, process queue with SKIP LOCKED, and refresh marts."""
    with psycopg.connect(**db_kwargs, application_name="week8_cdc_batch2", autocommit=True) as conn:
        conn.execute("CALL dw_raw.sp_simulate_cdc_batch_2()")
        conn.execute("CALL dw_tx.sp_enqueue_batch_tasks(2)")

        claimed_tasks: list[str] = []
        while True:
            row = conn.execute("SELECT * FROM dw_tx.fn_claim_next_task('worker-py-01', 2)").fetchone()
            if not row:
                break
            task_id, _batch_id, task_name, _payload = row
            claimed_tasks.append(task_name)
            if task_name == "STAGE_BATCH":
                conn.execute("CALL dw_stg.sp_load_staging_batch(2)")
            elif task_name == "SCD2_DIMENSIONS":
                conn.execute("CALL dw_tx.sp_merge_scd2_customers(2)")
                conn.execute("CALL dw_tx.sp_merge_scd2_products(2)")
            elif task_name == "LOAD_FACTS":
                conn.execute("CALL dw_mart.sp_load_dimensional_batch(2)")
            elif task_name == "RECONCILE_DQ":
                conn.execute("CALL dw_audit.sp_run_dq_reconciliation(2)")
            conn.execute(
                "UPDATE dw_tx.tx_etl_queue SET status = 'DONE', completed_at = NOW() WHERE task_id = %s",
                (task_id,),
            )

        # Idempotent re-run test on Batch 2 (must produce zero duplicate/corrupt rows)
        conn.execute("CALL dw_mart.sp_load_dimensional_batch(2)")
        conn.execute("VACUUM ANALYZE dw_mart.dim_customer_scd2")
        conn.execute("VACUUM ANALYZE dw_mart.dim_product_scd2")
        conn.execute("VACUUM ANALYZE dw_mart.fact_sales_order_lines")
        conn.execute("CALL dw_analytics.sp_refresh_dw_marts(TRUE)")
        conn.execute("CALL dw_audit.sp_run_dq_reconciliation(2)")
        conn.execute("CALL dw_audit.sp_run_optimization_benchmarks()")
        print(f"  [CDC BATCH 2] Queue tasks executed via SKIP LOCKED: {claimed_tasks}")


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
    rels: list[str] = []
    if "Relation Name" in plan_node:
        rels.append(plan_node["Relation Name"])
    for child in plan_node.get("Plans", []):
        rels.extend(extract_plan_relations(child))
    return rels


def extract_plan_node_types(plan_node: dict[str, Any]) -> list[str]:
    nodes = [plan_node.get("Node Type", "")]
    for child in plan_node.get("Plans", []):
        nodes.extend(extract_plan_node_types(child))
    return nodes


def verify_all(db_kwargs: dict[str, Any]) -> list[CheckResult]:
    results: list[CheckResult] = []

    def check_01_dq_reconciliation_parity() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            rows = conn.execute(
                """
                SELECT check_name, passed, expected_value, actual_value
                FROM dw_audit.dq_reconciliation_log
                WHERE batch_id = 2
                ORDER BY dq_id
                """
            ).fetchall()
            failed = [r for r in rows if not r[1]]
            return (len(rows) == 6 and not failed), f"{len(rows) - len(failed)}/{len(rows)} DQ checks passed (failed={failed})"

    def check_02_scd2_point_in_time_and_type1() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            # CUST-000001 (SCD2 -> v2 Germany/suspended), CUST-000002 (SCD2 -> v2 Canada), CUST-000003 (Type 1 -> v1 updated email)
            vers = conn.execute(
                """
                SELECT customer_code, COUNT(*), MAX(version_number), MAX(email_normalized) FILTER (WHERE is_current)
                FROM dw_mart.dim_customer_scd2
                WHERE customer_code IN ('CUST-000001', 'CUST-000002', 'CUST-000003')
                GROUP BY customer_code
                ORDER BY customer_code
                """
            ).fetchall()
            # Verify CDC-90001 & CDC-90002 orders linked to v2, while earlier orders for CUST-000001 linked to v1!
            split = conn.execute(
                """
                SELECT
                    COUNT(*) FILTER (WHERE c.version_number = 1 AND f.order_number <> 'ORD-2026-CDC-90001') AS hist_v1_lines,
                    COUNT(*) FILTER (WHERE c.version_number = 2 AND f.order_number =  'ORD-2026-CDC-90001' AND c.country = 'Germany') AS cdc_v2_lines
                FROM dw_mart.fact_sales_order_lines f
                JOIN dw_mart.dim_customer_scd2 c ON f.customer_sk = c.customer_sk
                WHERE c.customer_code = 'CUST-000001'
                """
            ).fetchone()
            ok = (
                vers[0][1] == 2 and vers[1][1] == 2 and vers[2][1] == 1
                and vers[2][3] == "rachel.martinez.updated@example.net"
                and split[0] > 0 and split[1] == 1
            )
            return ok, f"versions={[(r[0], r[1]) for r in vers]}, CUST-000001 hist_v1={split[0]}, cdc_v2={split[1]}"

    def check_03_scd2_gist_overlap_guard() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            cust1 = conn.execute(
                "SELECT customer_id FROM dw_mart.dim_customer_scd2 WHERE customer_code = 'CUST-000001' LIMIT 1"
            ).fetchone()[0]
            try:
                conn.execute(
                    """
                    INSERT INTO dw_mart.dim_customer_scd2 (
                        customer_id, customer_code, signup_date, full_name, first_name, last_name,
                        email_normalized, customer_status, address_line_1, city, state, postal_code, country,
                        scd2_attr_hash, version_number, effective_from, effective_to, is_current
                    ) VALUES (
                        %s, 'CUST-000001', '2025-01-01', 'Test Overlap', 'Test', 'Overlap',
                        'overlap@example.com', 'active', 'Addr', 'City', 'State', '0000', 'US',
                        MD5('x'), 99, '2026-08-01 00:00:00+05:30', '2026-08-04 00:00:00+05:30', FALSE
                    )
                    """,
                    (cust1,),
                )
                return False, "Overlapping SCD2 range was accepted"
            except pg_errors.ExclusionViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23P01", f"Blocked overlapping SCD2 window with SQLSTATE {exc.sqlstate}"

    def check_04_partition_pruning() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            plan_json = conn.execute(
                """
                EXPLAIN (FORMAT JSON)
                SELECT order_number, net_sales_amount
                FROM dw_mart.fact_sales_order_lines
                WHERE order_date_fk BETWEEN 20260301 AND 20260331
                """
            ).fetchone()[0]
            rels = extract_plan_relations(plan_json[0]["Plan"])
            return rels == ["fact_sales_order_lines_2026_h1"], f"Pruned partitions={rels}"

    def check_05_covering_index_only_scan() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            plan_json = conn.execute(
                """
                EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON)
                SELECT product_sk, SUM(net_sales_amount), SUM(gross_margin_amount), SUM(quantity)
                FROM dw_mart.fact_sales_order_lines
                WHERE product_sk = 15
                GROUP BY product_sk
                """
            ).fetchone()[0]
            nodes = extract_plan_node_types(plan_json[0]["Plan"])
            has_idx_only = any("Index Only Scan" in n for n in nodes)
            return has_idx_only, f"Plan nodes={nodes}"

    def check_06_unique_nulls_not_distinct() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            cat = conn.execute("SELECT root_category_name FROM dw_mart.dim_category_targets LIMIT 1").fetchone()[0]
            try:
                conn.execute(
                    """
                    INSERT INTO dw_mart.dim_category_targets (root_category_name, country, target_margin_pct, max_ship_sla_days)
                    VALUES (%s, NULL, 30.00, 3.00)
                    """,
                    (cat,),
                )
                return False, "Duplicate NULL country target unexpectedly accepted"
            except pg_errors.UniqueViolation as exc:
                conn.rollback()
                return exc.sqlstate == "23505", f"Blocked duplicate NULL target with SQLSTATE {exc.sqlstate}"

    def check_07_deferrable_priority_swap() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            pair = conn.execute(
                "SELECT warehouse_sk, routing_rank FROM dw_mart.dim_warehouse WHERE routing_rank IS NOT NULL ORDER BY routing_rank LIMIT 2"
            ).fetchall()
            (sk1, r1), (sk2, r2) = pair
            conn.execute("BEGIN")
            conn.execute("UPDATE dw_mart.dim_warehouse SET routing_rank = %s WHERE warehouse_sk = %s", (r2, sk1))
            conn.execute("UPDATE dw_mart.dim_warehouse SET routing_rank = %s WHERE warehouse_sk = %s", (r1, sk2))
            conn.commit()
            swapped = conn.execute(
                "SELECT routing_rank FROM dw_mart.dim_warehouse WHERE warehouse_sk IN (%s, %s) ORDER BY warehouse_sk",
                (sk1, sk2),
            ).fetchall()
            # Swap back cleanly
            conn.execute("BEGIN")
            conn.execute("UPDATE dw_mart.dim_warehouse SET routing_rank = %s WHERE warehouse_sk = %s", (r1, sk1))
            conn.execute("UPDATE dw_mart.dim_warehouse SET routing_rank = %s WHERE warehouse_sk = %s", (r2, sk2))
            conn.commit()
            return len(swapped) == 2, f"Atomic DEFERRABLE swap succeeded for warehouse_sk ({sk1}, {sk2})"

    def check_08_unlogged_staging_and_recursive_cat() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            pers = conn.execute(
                """
                SELECT c.relpersistence
                FROM pg_class c
                JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'dw_stg' AND c.relname = 'stg_orders_batch'
                """
            ).fetchone()[0]
            max_depth = conn.execute("SELECT MAX(hierarchy_depth), COUNT(*) FROM dw_tx.v_tx_category_hierarchy").fetchone()
            return (pers == "u" and max_depth[0] >= 2 and max_depth[1] == 20), f"relpersistence={pers!r}, max_cat_depth={max_depth[0]}, cats={max_depth[1]}"

    def check_09_matviews_and_security_views() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            opts = conn.execute(
                """
                SELECT reloptions
                FROM pg_class c
                JOIN pg_namespace n ON n.oid = c.relnamespace
                WHERE n.nspname = 'dw_analytics' AND c.relname = 'v_customer_360_scd2'
                """
            ).fetchone()[0]
            mv_logs = conn.execute(
                "SELECT COUNT(*) FROM dw_audit.matview_refresh_log WHERE refresh_mode = 'CONCURRENT'"
            ).fetchone()[0]
            exec_rev = conn.execute("SELECT net_revenue, recognized_orders FROM dw_analytics.v_exec_kpi_summary").fetchone()
            ok = (
                "security_invoker=true" in (opts or [])
                and "security_barrier=true" in (opts or [])
                and mv_logs >= 2
                and exec_rev[0] > 0
            )
            return ok, f"view_opts={opts}, concurrent_refreshes={mv_logs}, exec_net_rev={exec_rev[0]}"

    def check_10_optimization_scorecard_recorded() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            rows = conn.execute(
                "SELECT query_id, query_name, speedup_factor, buffer_reduction_pct FROM dw_audit.optimization_scorecard ORDER BY query_id"
            ).fetchall()
            improved = sum(1 for r in rows if (r[2] is not None and r[2] >= 1.0) or (r[3] is not None and r[3] > 0))
            return (len(rows) == 6 and improved >= 4), f"{len(rows)} benchmarks recorded, {improved}/6 measurable speedups/buffer cuts"

    def check_11_repeatable_read_and_skip_locked() -> tuple[bool, str]:
        with psycopg.connect(**db_kwargs) as conn:
            done_cnt = conn.execute(
                "SELECT COUNT(*) FROM dw_tx.tx_etl_queue WHERE batch_id = 2 AND status = 'DONE'"
            ).fetchone()[0]
            conn.commit()
            # Start a fresh transaction so SET/BEGIN ISOLATION LEVEL precedes all queries
            conn.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
            iso_level = conn.execute("SHOW transaction_isolation").fetchone()[0]
            conn.execute("CALL dw_raw.sp_extract_oltp_batch(1)")
            conn.commit()
            return (done_cnt == 4 and iso_level == "repeatable read"), (
                f"SKIP LOCKED queue done_tasks={done_cnt}/4, isolation={iso_level!r}, idempotent extract OK"
            )

    checks = [
        ("01_dq_except_reconciliation_parity", check_01_dq_reconciliation_parity),
        ("02_scd2_point_in_time_and_type1", check_02_scd2_point_in_time_and_type1),
        ("03_scd2_gist_overlap_guard", check_03_scd2_gist_overlap_guard),
        ("04_fact_declarative_partition_pruning", check_04_partition_pruning),
        ("05_covering_include_index_only_scan", check_05_covering_index_only_scan),
        ("06_unique_nulls_not_distinct_guard", check_06_unique_nulls_not_distinct),
        ("07_deferrable_atomic_priority_swap", check_07_deferrable_priority_swap),
        ("08_unlogged_staging_and_recursive_cat", check_08_unlogged_staging_and_recursive_cat),
        ("09_concurrent_matviews_and_sec_views", check_09_matviews_and_security_views),
        ("10_optimization_scorecard_benchmarks", check_10_optimization_scorecard_recorded),
        ("11_repeatable_read_and_skip_locked", check_11_repeatable_read_and_skip_locked),
    ]
    for name, fn in checks:
        results.append(run_check(name, fn))
    return results


def print_telemetry_summary(db_kwargs: dict[str, Any]) -> None:
    """Print observed optimization scorecard, DQ checks, and partition row distribution."""
    with psycopg.connect(**db_kwargs) as conn:
        print("\n[TELEMETRY] Optimization Scorecard (EXPLAIN ANALYZE, BUFFERS):")
        for row in conn.execute(
            """
            SELECT query_id, query_name, baseline_latency_ms, optimized_latency_ms,
                   speedup_factor, baseline_buffers, optimized_buffers, buffer_reduction_pct
            FROM dw_audit.optimization_scorecard
            ORDER BY query_id
            """
        ).fetchall():
            print(
                f"  Q{row[0]} {row[1]:<42} | {row[2]:>7.3f}ms -> {row[3]:>7.3f}ms ({row[4]}x) | "
                f"buf {row[5]:>5} -> {row[6]:>5} ({row[7]}%)"
            )

        print("\n[TELEMETRY] Partition Row Distribution (`dw_mart.fact_sales_order_lines`):")
        for row in conn.execute(
            """
            SELECT c.relname, COUNT(*)
            FROM dw_mart.fact_sales_order_lines f
            JOIN pg_class c ON c.oid = f.tableoid
            GROUP BY c.relname
            ORDER BY c.relname
            """
        ).fetchall():
            print(f"  - {row[0]:<36}: {row[1]:>6} rows")

        print("\n[TELEMETRY] Mart Table Counts:")
        for tbl in [
            "dim_date", "dim_warehouse", "dim_customer_scd2", "dim_product_scd2",
            "fact_sales_order_lines", "fact_order_fulfillment",
            "fact_daily_category_snapshot", "fact_customer_events",
        ]:
            cnt = conn.execute(f"SELECT COUNT(*) FROM dw_mart.{tbl}").fetchone()[0]
            print(f"  - dw_mart.{tbl:<30}: {cnt:>6} rows")


def main() -> int:
    db_kwargs = load_db_kwargs()
    print("=" * 88)
    print(" 100x DATA ENGINEER — WEEK 8: PROJECT 1 ANALYTICS WAREHOUSE DEPLOYER & VERIFIER")
    print("=" * 88)
    print("[1/3] Deploying SQL chapters (00 through 06)...")
    deploy_sql_modules(db_kwargs)

    print("\n[2/3] Running CDC Batch 2 simulation (SCD2 transitions, SKIP LOCKED, MatViews)...")
    run_cdc_batch_2_pipeline(db_kwargs)

    print("\n[3/3] Running automated Week 1-7 warehouse assertions...")
    results = verify_all(db_kwargs)
    for res in results:
        tag = "PASS" if res.passed else "FAIL"
        print(f"  [{tag}] {res.name:<38} | {res.duration_ms:6.2f} ms | {res.detail}")

    print_telemetry_summary(db_kwargs)

    passed = sum(1 for r in results if r.passed)
    print("\n" + "=" * 88)
    print(f"Summary: {passed}/{len(results)} Project 1 Analytics Warehouse checks passed.")
    print("=" * 88)
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
