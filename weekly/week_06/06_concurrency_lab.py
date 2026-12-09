"""
100x Data Engineer — Week 6: Transaction & Concurrency Lab
=========================================================
Automated, barrier-synchronized multi-session PostgreSQL concurrency lab.

Opens real concurrent PostgreSQL connections via psycopg (v3) to deterministically
reproduce, observe, verify, and record:
  1. Dirty Read prevention (READ UNCOMMITTED vs PostgreSQL MVCC)
  2. Non-Repeatable Read (READ COMMITTED vs REPEATABLE READ)
  3. Phantom Read (READ COMMITTED vs REPEATABLE READ Snapshot Isolation)
  4. Lost Update (READ COMMITTED bug vs REPEATABLE READ 40001 catch)
  5. Write Skew Anomaly (REPEATABLE READ failure vs SERIALIZABLE SSI 40001 catch)
  6. Row-Level Blocking, Live `pg_blocking_pids()` Diagnostics & `lock_timeout`
  7. Concurrent Worker Queue with `FOR UPDATE SKIP LOCKED`
  8. Deadlock Reproduction (`40P01`) & Canonical Lock-Ordering Prevention

Usage:
    .venv\\Scripts\\python.exe weekly\\week_06\\06_concurrency_lab.py
"""

from __future__ import annotations

import os
import re
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import psycopg
from dotenv import load_dotenv
from psycopg import errors as pg_errors


REPO_ROOT = Path(__file__).resolve().parents[2]
SETUP_SQL_PATH = Path(__file__).resolve().parent / "00_setup_concurrency_lab.sql"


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


def connect_session(db_kwargs: dict[str, Any], app_name: str, autocommit: bool = False) -> psycopg.Connection:
    """Open an isolated PostgreSQL session with concurrency_lab on search_path."""
    conn = psycopg.connect(
        **db_kwargs,
        application_name=app_name,
        autocommit=autocommit,
    )
    conn.execute("SET search_path TO concurrency_lab, public")
    if not autocommit:
        conn.commit()
    return conn


def split_sql_statements(sql_text: str) -> list[str]:
    """Split a plain SQL script into executable statements, stripping line comments."""
    cleaned_lines = []
    for line in sql_text.splitlines():
        stripped = line.strip()
        if stripped.startswith("--"):
            continue
        cleaned_lines.append(line)
    cleaned = "\n".join(cleaned_lines)
    return [stmt.strip() for stmt in re.split(r";\s*(?=\n|$)", cleaned) if stmt.strip()]


def setup_lab_schema(db_kwargs: dict[str, Any]) -> None:
    """Execute 00_setup_concurrency_lab.sql to reset schema and baseline data."""
    sql_text = SETUP_SQL_PATH.read_text(encoding="utf-8")
    statements = split_sql_statements(sql_text)
    with connect_session(db_kwargs, app_name="week6_setup", autocommit=True) as conn:
        for stmt in statements:
            conn.execute(stmt)


@dataclass
class ExperimentResult:
    experiment_name: str
    category: str
    isolation_level: str
    expected_behavior: str
    observed_outcome: str
    sqlstate_code: str | None
    passed: bool
    duration_ms: float
    details: str


def record_result(db_kwargs: dict[str, Any], res: ExperimentResult) -> None:
    """Persist experiment telemetry into concurrency_lab.lab_telemetry."""
    with connect_session(db_kwargs, app_name="week6_telemetry", autocommit=True) as conn:
        conn.execute(
            """
            INSERT INTO concurrency_lab.lab_telemetry (
                experiment_name, category, isolation_level, expected_behavior,
                observed_outcome, sqlstate_code, passed, duration_ms, details
            ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
            """,
            (
                res.experiment_name,
                res.category,
                res.isolation_level,
                res.expected_behavior,
                res.observed_outcome,
                res.sqlstate_code,
                res.passed,
                round(res.duration_ms, 2),
                res.details,
            ),
        )


# ----------------------------------------------------------------------------
# EXPERIMENT 1: DIRTY READ PREVENTION
# ----------------------------------------------------------------------------
def exp_01_dirty_read_prevention(db_kwargs: dict[str, Any]) -> ExperimentResult:
    t0 = time.perf_counter()
    conn_a = connect_session(db_kwargs, "exp01_session_a")
    conn_b = connect_session(db_kwargs, "exp01_session_b")
    try:
        # Session A writes uncommitted 9999.00
        conn_a.execute("BEGIN")
        conn_a.execute("UPDATE accounts SET balance = 9999.00 WHERE account_id = 1")
        uncommitted_a = conn_a.execute(
            "SELECT balance, xmin::text FROM accounts WHERE account_id = 1"
        ).fetchone()

        # Session B opens READ UNCOMMITTED and tries to read dirty write
        conn_b.execute("BEGIN ISOLATION LEVEL READ UNCOMMITTED")
        read_during_a = conn_b.execute(
            "SELECT balance, xmin::text FROM accounts WHERE account_id = 1"
        ).fetchone()

        # Session A rolls back
        conn_a.rollback()

        read_after_rollback = conn_b.execute(
            "SELECT balance, xmin::text FROM accounts WHERE account_id = 1"
        ).fetchone()
        conn_b.commit()

        passed = (
            float(uncommitted_a[0]) == 9999.00
            and float(read_during_a[0]) == 1000.00
            and float(read_after_rollback[0]) == 1000.00
        )
        return ExperimentResult(
            experiment_name="01_dirty_read_prevention",
            category="Isolation Anomaly",
            isolation_level="READ UNCOMMITTED",
            expected_behavior="PostgreSQL MVCC prevents dirty reads even under READ UNCOMMITTED",
            observed_outcome=(
                f"Session A uncommitted={uncommitted_a[0]}; "
                f"Session B read during={read_during_a[0]}, after rollback={read_after_rollback[0]}"
            ),
            sqlstate_code="00000",
            passed=passed,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details=f"Session A xmin={uncommitted_a[1]} (aborted) vs Session B visible xmin={read_during_a[1]}",
        )
    finally:
        conn_a.close()
        conn_b.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 2: NON-REPEATABLE READ (READ COMMITTED vs REPEATABLE READ)
# ----------------------------------------------------------------------------
def exp_02_non_repeatable_read(db_kwargs: dict[str, Any]) -> list[ExperimentResult]:
    results: list[ExperimentResult] = []
    conn_a = connect_session(db_kwargs, "exp02_session_a")
    conn_b = connect_session(db_kwargs, "exp02_session_b")
    try:
        # Part A: READ COMMITTED reproduces Non-Repeatable Read
        t0 = time.perf_counter()
        conn_b.execute("BEGIN ISOLATION LEVEL READ COMMITTED")
        r1 = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_a.execute("BEGIN")
        conn_a.execute("UPDATE accounts SET balance = 1250.00 WHERE account_id = 1")
        conn_a.commit()

        r2 = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]
        conn_b.commit()

        results.append(
            ExperimentResult(
                experiment_name="02a_non_repeatable_read_repro",
                category="Isolation Anomaly",
                isolation_level="READ COMMITTED",
                expected_behavior="Same SELECT inside one tx sees two different values after peer commit",
                observed_outcome=f"Read #1={r1}, Read #2={r2} (non-repeatable read reproduced)",
                sqlstate_code="00000",
                passed=(float(r1) == 1000.00 and float(r2) == 1250.00),
                duration_ms=(time.perf_counter() - t0) * 1000,
                details="READ COMMITTED takes a fresh MVCC snapshot per statement",
            )
        )

        # Part B: REPEATABLE READ prevents Non-Repeatable Read
        t1 = time.perf_counter()
        conn_b.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        rr1 = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_a.execute("BEGIN")
        conn_a.execute("UPDATE accounts SET balance = 1000.00 WHERE account_id = 1")
        conn_a.commit()

        rr2 = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]
        conn_b.commit()

        results.append(
            ExperimentResult(
                experiment_name="02b_non_repeatable_read_prevented",
                category="Isolation Anomaly",
                isolation_level="REPEATABLE READ",
                expected_behavior="Snapshot freezes at Read #1; Read #2 returns identical value",
                observed_outcome=f"Read #1={rr1}, Read #2={rr2} (snapshot isolated)",
                sqlstate_code="00000",
                passed=(float(rr1) == 1250.00 and float(rr2) == 1250.00),
                duration_ms=(time.perf_counter() - t1) * 1000,
                details="REPEATABLE READ pins snapshot across entire transaction",
            )
        )
        return results
    finally:
        conn_a.close()
        conn_b.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 3: PHANTOM READ (READ COMMITTED vs REPEATABLE READ)
# ----------------------------------------------------------------------------
def exp_03_phantom_read(db_kwargs: dict[str, Any]) -> list[ExperimentResult]:
    results: list[ExperimentResult] = []
    conn_a = connect_session(db_kwargs, "exp03_session_a")
    conn_b = connect_session(db_kwargs, "exp03_session_b")
    try:
        # Part A: READ COMMITTED reproduces Phantom Read
        t0 = time.perf_counter()
        conn_b.execute("BEGIN ISOLATION LEVEL READ COMMITTED")
        c1 = conn_b.execute("SELECT COUNT(*) FROM accounts WHERE balance >= 1000.00").fetchone()[0]

        conn_a.execute("BEGIN")
        conn_a.execute(
            "INSERT INTO accounts (account_id, owner_name, account_tier, balance) "
            "VALUES (99, 'Phantom Frank', 'VIP', 2000.00)"
        )
        conn_a.commit()

        c2 = conn_b.execute("SELECT COUNT(*) FROM accounts WHERE balance >= 1000.00").fetchone()[0]
        conn_b.commit()

        results.append(
            ExperimentResult(
                experiment_name="03a_phantom_read_repro",
                category="Isolation Anomaly",
                isolation_level="READ COMMITTED",
                expected_behavior="Range query count increases mid-transaction due to committed INSERT",
                observed_outcome=f"Count #1={c1}, Count #2={c2} (phantom row observed)",
                sqlstate_code="00000",
                passed=(c1 == 4 and c2 == 5),
                duration_ms=(time.perf_counter() - t0) * 1000,
                details="Inserted account_id=99 matched range predicate balance >= 1000.00",
            )
        )

        # Part B: PostgreSQL REPEATABLE READ prevents Phantom Read via Snapshot Isolation
        t1 = time.perf_counter()
        conn_b.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        rc1 = conn_b.execute("SELECT COUNT(*) FROM accounts WHERE balance >= 1000.00").fetchone()[0]

        conn_a.execute("BEGIN")
        conn_a.execute("DELETE FROM accounts WHERE account_id = 99")
        conn_a.commit()

        rc2 = conn_b.execute("SELECT COUNT(*) FROM accounts WHERE balance >= 1000.00").fetchone()[0]
        conn_b.commit()

        results.append(
            ExperimentResult(
                experiment_name="03b_phantom_read_prevented",
                category="Isolation Anomaly",
                isolation_level="REPEATABLE READ",
                expected_behavior="PostgreSQL Snapshot Isolation prevents phantom rows even at REPEATABLE READ",
                observed_outcome=f"Count #1={rc1}, Count #2={rc2} (no phantom change)",
                sqlstate_code="00000",
                passed=(rc1 == 5 and rc2 == 5),
                duration_ms=(time.perf_counter() - t1) * 1000,
                details="Stricter than ANSI SQL-92 minimum; phantom delete stayed invisible until commit",
            )
        )
        return results
    finally:
        conn_a.close()
        conn_b.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 4: LOST UPDATE (READ COMMITTED BUG vs REPEATABLE READ 40001)
# ----------------------------------------------------------------------------
def exp_04_lost_update(db_kwargs: dict[str, Any]) -> list[ExperimentResult]:
    results: list[ExperimentResult] = []
    conn_a = connect_session(db_kwargs, "exp04_session_a")
    conn_b = connect_session(db_kwargs, "exp04_session_b")
    try:
        # Part A: READ COMMITTED naive read-modify-write loses an update
        t0 = time.perf_counter()
        conn_a.execute("BEGIN ISOLATION LEVEL READ COMMITTED")
        bal_a = conn_a.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_b.execute("BEGIN ISOLATION LEVEL READ COMMITTED")
        bal_b = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_a.execute("UPDATE accounts SET balance = %s WHERE account_id = 1", (bal_a + 100,))
        conn_a.commit()

        conn_b.execute("UPDATE accounts SET balance = %s WHERE account_id = 1", (bal_b + 100,))
        conn_b.commit()

        final_rc = conn_a.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]
        conn_a.commit()

        results.append(
            ExperimentResult(
                experiment_name="04a_lost_update_repro",
                category="Concurrency Anomaly",
                isolation_level="READ COMMITTED",
                expected_behavior="Concurrent read-modify-write overwrites peer deposit (1100 instead of 1200)",
                observed_outcome=f"Final balance={final_rc} (expected 1200.00; $100 lost)",
                sqlstate_code="00000",
                passed=(float(final_rc) == 1100.00),
                duration_ms=(time.perf_counter() - t0) * 1000,
                details="Fix with atomic `balance = balance + 100`, `FOR UPDATE`, or REPEATABLE READ",
            )
        )

        # Reset Alice to 1000.00
        conn_a.execute("UPDATE accounts SET balance = 1000.00 WHERE account_id = 1")
        conn_a.commit()

        # Part B: REPEATABLE READ detects concurrent update and raises 40001
        t1 = time.perf_counter()
        conn_a.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        bal_a = conn_a.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_b.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        bal_b = conn_b.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]

        conn_a.execute("UPDATE accounts SET balance = %s WHERE account_id = 1", (bal_a + 100,))
        conn_a.commit()

        sqlstate = None
        try:
            conn_b.execute("UPDATE accounts SET balance = %s WHERE account_id = 1", (bal_b + 100,))
            conn_b.commit()
        except pg_errors.SerializationFailure as exc:
            sqlstate = exc.sqlstate
            conn_b.rollback()

        final_rr = conn_a.execute("SELECT balance FROM accounts WHERE account_id = 1").fetchone()[0]
        conn_a.commit()

        # Reset Alice to 1000.00
        conn_a.execute("UPDATE accounts SET balance = 1000.00 WHERE account_id = 1")
        conn_a.commit()

        results.append(
            ExperimentResult(
                experiment_name="04b_lost_update_prevented_rr",
                category="Concurrency Anomaly",
                isolation_level="REPEATABLE READ",
                expected_behavior="Second updater fails with SQLSTATE 40001 (SerializationFailure)",
                observed_outcome=f"Caught SQLSTATE={sqlstate}; balance intact at {final_rr}",
                sqlstate_code=sqlstate,
                passed=(sqlstate == "40001" and float(final_rr) == 1100.00),
                duration_ms=(time.perf_counter() - t1) * 1000,
                details="First-committer-wins rule blocks stale-snapshot overwrite",
            )
        )
        return results
    finally:
        conn_a.close()
        conn_b.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 5: WRITE SKEW (REPEATABLE READ FAILURE vs SERIALIZABLE SSI)
# ----------------------------------------------------------------------------
def exp_05_write_skew_ssi(db_kwargs: dict[str, Any]) -> list[ExperimentResult]:
    results: list[ExperimentResult] = []
    conn_a = connect_session(db_kwargs, "exp05_doctor_1")
    conn_b = connect_session(db_kwargs, "exp05_doctor_2")
    try:
        # Part A: REPEATABLE READ allows Write Skew (both doctors go off-call!)
        t0 = time.perf_counter()
        conn_a.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        c_a = conn_a.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]

        conn_b.execute("BEGIN ISOLATION LEVEL REPEATABLE READ")
        c_b = conn_b.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]

        if c_a >= 2:
            conn_a.execute("UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 1")
        if c_b >= 2:
            conn_b.execute("UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 2")

        conn_a.commit()
        conn_b.commit()

        remaining_rr = conn_a.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]
        conn_a.commit()

        # Reset
        conn_a.execute("UPDATE on_call_schedule SET on_call = TRUE")
        conn_a.commit()

        results.append(
            ExperimentResult(
                experiment_name="05a_write_skew_under_rr",
                category="Isolation Anomaly",
                isolation_level="REPEATABLE READ",
                expected_behavior="Disjoint row updates bypass REPEATABLE READ check -> 0 doctors left on call",
                observed_outcome=f"Remaining on-call doctors={remaining_rr} (invariant violated!)",
                sqlstate_code="00000",
                passed=(remaining_rr == 0),
                duration_ms=(time.perf_counter() - t0) * 1000,
                details="Snapshot Isolation cannot detect rw-antidependency cycles across different rows",
            )
        )

        # Part B: SERIALIZABLE (SSI) catches Write Skew with 40001
        t1 = time.perf_counter()
        conn_a.execute("BEGIN ISOLATION LEVEL SERIALIZABLE")
        c_a = conn_a.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]

        conn_b.execute("BEGIN ISOLATION LEVEL SERIALIZABLE")
        c_b = conn_b.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]

        if c_a >= 2:
            conn_a.execute("UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 1")
        if c_b >= 2:
            conn_b.execute("UPDATE on_call_schedule SET on_call = FALSE WHERE doctor_id = 2")

        conn_a.commit()

        sqlstate = None
        try:
            conn_b.commit()
        except pg_errors.SerializationFailure as exc:
            sqlstate = exc.sqlstate
            conn_b.rollback()

        remaining_ser = conn_a.execute(
            "SELECT COUNT(*) FROM on_call_schedule WHERE shift_date = '2026-12-01' AND on_call = TRUE"
        ).fetchone()[0]
        conn_a.commit()

        # Reset
        conn_a.execute("UPDATE on_call_schedule SET on_call = TRUE")
        conn_a.commit()

        results.append(
            ExperimentResult(
                experiment_name="05b_write_skew_prevented_ssi",
                category="Isolation Anomaly",
                isolation_level="SERIALIZABLE",
                expected_behavior="SSI SIRead predicate locks detect rw-cycle and abort with 40001",
                observed_outcome=f"Caught SQLSTATE={sqlstate}; remaining on-call doctors={remaining_ser}",
                sqlstate_code=sqlstate,
                passed=(sqlstate == "40001" and remaining_ser == 1),
                duration_ms=(time.perf_counter() - t1) * 1000,
                details="PostgreSQL Serializable Snapshot Isolation preserved business invariant",
            )
        )
        return results
    finally:
        conn_a.close()
        conn_b.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 6: BLOCKING, LIVE DIAGNOSTICS & lock_timeout
# ----------------------------------------------------------------------------
def exp_06_blocking_and_diagnostics(db_kwargs: dict[str, Any]) -> ExperimentResult:
    t0 = time.perf_counter()
    conn_a = connect_session(db_kwargs, "exp06_blocker")
    conn_obs = connect_session(db_kwargs, "exp06_observer", autocommit=True)
    b_state: dict[str, Any] = {"pid": None, "sqlstate": None, "error": None}
    b_started = threading.Event()

    def session_b_worker() -> None:
        conn_b = connect_session(db_kwargs, "exp06_waiter")
        try:
            b_state["pid"] = conn_b.info.backend_pid
            conn_b.execute("BEGIN")
            conn_b.execute("SET LOCAL lock_timeout = '400ms'")
            b_started.set()
            conn_b.execute("UPDATE accounts SET balance = balance - 10 WHERE account_id = 1")
            conn_b.commit()
        except pg_errors.LockNotAvailable as exc:
            b_state["sqlstate"] = exc.sqlstate
            b_state["error"] = str(exc).splitlines()[0]
            conn_b.rollback()
        finally:
            conn_b.close()

    try:
        pid_a = conn_a.info.backend_pid
        conn_a.execute("BEGIN")
        conn_a.execute("UPDATE accounts SET balance = balance - 50 WHERE account_id = 1")

        thread_b = threading.Thread(target=session_b_worker, daemon=True)
        thread_b.start()
        b_started.wait(timeout=5.0)

        # Poll observer briefly until PostgreSQL marks Session B as blocked by Session A
        blocking_row = None
        for _ in range(15):
            blocking_row = conn_obs.execute(
                """
                SELECT blocked_pid, blocker_pid, wait_event_type, wait_event, blocker_state
                FROM concurrency_lab.v_blocking_tree
                WHERE blocked_pid = %s AND blocker_pid = %s
                """,
                (b_state["pid"], pid_a),
            ).fetchone()
            if blocking_row:
                break
            time.sleep(0.03)

        thread_b.join(timeout=5.0)
        conn_a.rollback()

        passed = (
            blocking_row is not None
            and blocking_row[2] == "Lock"
            and blocking_row[3] == "transactionid"
            and b_state["sqlstate"] == "55P03"
        )
        return ExperimentResult(
            experiment_name="06_blocking_diagnostics_and_timeout",
            category="Locks & Blocking",
            isolation_level="READ COMMITTED",
            expected_behavior="Observer sees Lock/transactionid in v_blocking_tree; waiter fails fast with 55P03",
            observed_outcome=(
                f"v_blocking_tree={blocking_row}; lock_timeout SQLSTATE={b_state['sqlstate']}"
            ),
            sqlstate_code=b_state["sqlstate"],
            passed=passed,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details=f"Blocker PID={pid_a} ('idle in transaction'), Waiter PID={b_state['pid']}",
        )
    finally:
        conn_a.close()
        conn_obs.close()


# ----------------------------------------------------------------------------
# EXPERIMENT 7: CONCURRENT WORKER QUEUE WITH FOR UPDATE SKIP LOCKED
# ----------------------------------------------------------------------------
def exp_07_skip_locked_queue(db_kwargs: dict[str, Any]) -> ExperimentResult:
    t0 = time.perf_counter()
    num_workers = 4
    barrier = threading.Barrier(num_workers)
    claimed_by_worker: dict[str, list[int]] = {f"worker-{i}": [] for i in range(num_workers)}
    errors_seen: list[str] = []

    def queue_worker(idx: int) -> None:
        worker_name = f"worker-{idx}"
        conn = connect_session(db_kwargs, f"exp07_{worker_name}")
        try:
            barrier.wait(timeout=5.0)
            while True:
                conn.execute("BEGIN")
                row = conn.execute(
                    """
                    WITH next_job AS (
                        SELECT job_id
                        FROM job_queue
                        WHERE status = 'PENDING'
                        ORDER BY job_id
                        LIMIT 1
                        FOR UPDATE SKIP LOCKED
                    )
                    UPDATE job_queue q
                    SET status = 'DONE',
                        worker_id = %s,
                        attempts = attempts + 1,
                        claimed_at = NOW()
                    FROM next_job nj
                    WHERE q.job_id = nj.job_id
                    RETURNING q.job_id
                    """,
                    (worker_name,),
                ).fetchone()
                conn.commit()
                if row is None:
                    break
                claimed_by_worker[worker_name].append(row[0])
        except Exception as exc:  # pragma: no cover
            errors_seen.append(f"{worker_name}: {exc}")
            conn.rollback()
        finally:
            conn.close()

    threads = [threading.Thread(target=queue_worker, args=(i,)) for i in range(num_workers)]
    for th in threads:
        th.start()
    for th in threads:
        th.join(timeout=15.0)

    all_claimed = [jid for jobs in claimed_by_worker.values() for jid in jobs]
    unique_claimed = set(all_claimed)
    passed = (
        not errors_seen
        and len(all_claimed) == 20
        and len(unique_claimed) == 20
        and unique_claimed == set(range(1, 21))
    )
    dist = {w: len(j) for w, j in claimed_by_worker.items()}
    return ExperimentResult(
        experiment_name="07_skip_locked_worker_queue",
        category="Locks & Throughput",
        isolation_level="READ COMMITTED",
        expected_behavior="4 concurrent workers drain 20 jobs with zero duplicates and zero lock waits",
        observed_outcome=f"Claimed={len(all_claimed)} unique={len(unique_claimed)} distribution={dist}",
        sqlstate_code="00000",
        passed=passed,
        duration_ms=(time.perf_counter() - t0) * 1000,
        details=f"Errors={errors_seen or 'none'}",
    )


# ----------------------------------------------------------------------------
# EXPERIMENT 8: DEADLOCK REPRODUCTION (40P01) & CANONICAL ORDERING FIX
# ----------------------------------------------------------------------------
def exp_08_deadlock_and_fix(db_kwargs: dict[str, Any]) -> list[ExperimentResult]:
    results: list[ExperimentResult] = []

    # Part A: Reproduce AB-BA Deadlock
    t0 = time.perf_counter()
    barrier = threading.Barrier(2)
    outcome: dict[str, Any] = {"deadlocks": [], "survivors": 0}
    lock = threading.Lock()

    def ab_ba_worker(first_id: int, second_id: int, label: str) -> None:
        conn = connect_session(db_kwargs, f"exp08_{label}")
        try:
            conn.execute("BEGIN")
            conn.execute("UPDATE accounts SET balance = balance - 10 WHERE account_id = %s", (first_id,))
            # Synchronize so BOTH sessions hold their first lock before requesting the second
            barrier.wait(timeout=5.0)
            conn.execute("UPDATE accounts SET balance = balance + 10 WHERE account_id = %s", (second_id,))
            conn.commit()
            with lock:
                outcome["survivors"] += 1
        except pg_errors.DeadlockDetected as exc:
            with lock:
                outcome["deadlocks"].append((label, exc.sqlstate, str(exc).splitlines()[0]))
            conn.rollback()
        finally:
            conn.close()

    t_a = threading.Thread(target=ab_ba_worker, args=(1, 2, "A_1_then_2"))
    t_b = threading.Thread(target=ab_ba_worker, args=(2, 1, "B_2_then_1"))
    t_a.start()
    t_b.start()
    t_a.join(timeout=15.0)
    t_b.join(timeout=15.0)

    # Restore accounts 1 and 2 to 1000.00
    with connect_session(db_kwargs, "exp08_reset", autocommit=True) as conn_r:
        conn_r.execute("UPDATE accounts SET balance = 1000.00 WHERE account_id IN (1, 2)")

    dl_list = outcome["deadlocks"]
    sqlstate_dl = dl_list[0][1] if dl_list else None
    results.append(
        ExperimentResult(
            experiment_name="08a_deadlock_reproduction",
            category="Deadlocks",
            isolation_level="READ COMMITTED",
            expected_behavior="AB-BA lock cycle triggers PostgreSQL deadlock detector (SQLSTATE 40P01)",
            observed_outcome=f"Deadlocks={len(dl_list)} ({dl_list}), Survivors={outcome['survivors']}",
            sqlstate_code=sqlstate_dl,
            passed=(len(dl_list) == 1 and sqlstate_dl == "40P01" and outcome["survivors"] == 1),
            duration_ms=(time.perf_counter() - t0) * 1000,
            details="Detected after ~deadlock_timeout (default 1000 ms); victim aborted, survivor committed",
        )
    )

    # Part B: Canonical Ascending-Order Lock Prevention across 10 concurrent threads x 10 transfers
    t1 = time.perf_counter()
    num_threads = 10
    transfers_per_thread = 10
    start_barrier = threading.Barrier(num_threads)
    fix_deadlocks: list[str] = []
    fix_lock = threading.Lock()

    def safe_transfer_worker(worker_idx: int) -> None:
        conn = connect_session(db_kwargs, f"exp08_safe_{worker_idx}")
        try:
            start_barrier.wait(timeout=5.0)
            for step in range(transfers_per_thread):
                # Alternate directions (1 -> 2 and 2 -> 1) aggressively!
                if (worker_idx + step) % 2 == 0:
                    src, dst = 1, 2
                else:
                    src, dst = 2, 1

                low, high = min(src, dst), max(src, dst)
                conn.execute("BEGIN")
                # Canonical lock ordering: ALWAYS lock lowest account_id first!
                conn.execute(
                    """
                    SELECT account_id
                    FROM accounts
                    WHERE account_id IN (%s, %s)
                    ORDER BY account_id ASC
                    FOR UPDATE
                    """,
                    (low, high),
                )
                conn.execute("UPDATE accounts SET balance = balance - 10 WHERE account_id = %s", (src,))
                conn.execute("UPDATE accounts SET balance = balance + 10 WHERE account_id = %s", (dst,))
                conn.commit()
        except Exception as exc:  # pragma: no cover
            with fix_lock:
                fix_deadlocks.append(str(exc))
            conn.rollback()
        finally:
            conn.close()

    workers = [threading.Thread(target=safe_transfer_worker, args=(i,)) for i in range(num_threads)]
    for w in workers:
        w.start()
    for w in workers:
        w.join(timeout=30.0)

    with connect_session(db_kwargs, "exp08_verify", autocommit=True) as conn_v:
        sum_ab = conn_v.execute(
            "SELECT SUM(balance) FROM accounts WHERE account_id IN (1, 2)"
        ).fetchone()[0]
        conn_v.execute("UPDATE accounts SET balance = 1000.00 WHERE account_id IN (1, 2)")

    results.append(
        ExperimentResult(
            experiment_name="08b_deadlock_canonical_order_fix",
            category="Deadlocks",
            isolation_level="READ COMMITTED",
            expected_behavior="100 bidirectional concurrent transfers complete with 0 deadlocks and exact sum=2000",
            observed_outcome=f"Deadlocks={len(fix_deadlocks)}, Alice+Bob sum={sum_ab}",
            sqlstate_code="00000",
            passed=(len(fix_deadlocks) == 0 and float(sum_ab) == 2000.00),
            duration_ms=(time.perf_counter() - t1) * 1000,
            details="Canonical ascending ORDER BY account_id FOR UPDATE prevents wait-for cycles",
        )
    )
    return results


def main() -> int:
    db_kwargs = load_db_kwargs()
    print("=" * 84)
    print(" 100x DATA ENGINEER — WEEK 6: TRANSACTION & CONCURRENCY LAB")
    print("=" * 84)
    print("[1/3] Resetting `concurrency_lab` schema from 00_setup_concurrency_lab.sql...")
    setup_lab_schema(db_kwargs)

    print("[2/3] Executing concurrent PostgreSQL multi-session experiments...\n")
    all_results: list[ExperimentResult] = []
    all_results.append(exp_01_dirty_read_prevention(db_kwargs))
    all_results.extend(exp_02_non_repeatable_read(db_kwargs))
    all_results.extend(exp_03_phantom_read(db_kwargs))
    all_results.extend(exp_04_lost_update(db_kwargs))
    all_results.extend(exp_05_write_skew_ssi(db_kwargs))
    all_results.append(exp_06_blocking_and_diagnostics(db_kwargs))
    all_results.append(exp_07_skip_locked_queue(db_kwargs))
    all_results.extend(exp_08_deadlock_and_fix(db_kwargs))

    for res in all_results:
        record_result(db_kwargs, res)
        status = "PASS" if res.passed else "FAIL"
        print(
            f"  [{status}] {res.experiment_name:<36} | {res.isolation_level:<16} | "
            f"{res.duration_ms:7.2f} ms | {res.observed_outcome}"
        )

    passed_count = sum(1 for r in all_results if r.passed)
    total_count = len(all_results)
    print("\n" + "=" * 84)
    print(f"[3/3] Summary: {passed_count}/{total_count} concurrency experiments passed.")
    print("      Telemetry saved to `concurrency_lab.lab_telemetry`.")
    print("=" * 84)
    return 0 if passed_count == total_count else 1


if __name__ == "__main__":
    raise SystemExit(main())
