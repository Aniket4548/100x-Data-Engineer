-- ============================================================================
-- 100x DATA ENGINEER: WEEK 6 — CHAPTER 7
-- File: 07_concurrency_lab_report.sql
-- Topic: Build: Transaction & Concurrency Lab Scorecard & Triage Matrix
-- ============================================================================
-- Prerequisites:
--   1. Run `00_setup_concurrency_lab.sql`
--   2. Run `06_concurrency_lab.py` to populate `concurrency_lab.lab_telemetry`
-- ============================================================================

SET search_path TO concurrency_lab, public;

-- ----------------------------------------------------------------------------
-- 1. LAB EXECUTION SUMMARY
-- ----------------------------------------------------------------------------
SELECT
    COUNT(*)                                        AS total_experiments,
    COUNT(*) FILTER (WHERE passed = TRUE)           AS experiments_passed,
    COUNT(*) FILTER (WHERE passed = FALSE)          AS experiments_failed,
    ROUND(SUM(duration_ms), 2)                      AS total_lab_duration_ms,
    ROUND(AVG(duration_ms), 2)                      AS avg_experiment_ms
FROM lab_telemetry;

-- ----------------------------------------------------------------------------
-- 2. EXPERIMENT-BY-EXPERIMENT CONCURRENCY SCORECARD
-- ----------------------------------------------------------------------------
SELECT
    experiment_id,
    experiment_name,
    category,
    isolation_level,
    CASE WHEN passed THEN 'PASS' ELSE 'FAIL' END AS status,
    COALESCE(sqlstate_code, '-') AS sqlstate,
    duration_ms,
    observed_outcome
FROM lab_telemetry
ORDER BY experiment_id ASC;

-- ----------------------------------------------------------------------------
-- 3. DATA INTEGRITY & CONSERVATION INVARIANTS CHECK
-- ----------------------------------------------------------------------------
SELECT
    (SELECT SUM(balance) FROM accounts) AS current_total_bank_balance,
    (SELECT COUNT(*) FROM job_queue WHERE status = 'DONE') AS completed_queue_jobs,
    (SELECT COUNT(*) FROM job_queue WHERE status = 'PENDING') AS remaining_queue_jobs,
    (SELECT COUNT(*) FROM on_call_schedule WHERE on_call = TRUE) AS active_on_call_doctors;

-- ----------------------------------------------------------------------------
-- 4. PRODUCTION CONCURRENCY & LOCKING TRIAGE MATRIX
-- ----------------------------------------------------------------------------
SELECT
    symptom       AS "Production Symptom",
    root_cause    AS "PostgreSQL Engine Root Cause",
    remediation   AS "Recommended Remediation"
FROM (
    VALUES
    (
        'All SELECT queries suddenly hang behind a single ALTER TABLE',
        'ALTER TABLE waits for ACCESS EXCLUSIVE and blocks all subsequent ACCESS SHARE requests in queue',
        'Always set `SET LOCAL lock_timeout = ''2s''` in DDL migrations and retry in a loop.'
    ),
    (
        'Connection pool exhausted; blockers show state = `idle in transaction`',
        'Application opened a transaction, wrote a row, and stalled in app logic without COMMIT/ROLLBACK',
        'Fix transaction scope in app code; set `idle_in_transaction_session_timeout` as a safety net.'
    ),
    (
        'SQLSTATE 40001: could not serialize access due to concurrent update',
        'Optimistic snapshot conflict (REPEATABLE READ) or SSI rw-antidependency cycle (SERIALIZABLE)',
        'Normal under higher isolation: implement idempotent bounded retry with exponential backoff + jitter.'
    ),
    (
        'SQLSTATE 40P01: deadlock detected during batch or transfer workload',
        'Transactions acquired row locks in inconsistent orders, forming a cycle in the wait-for graph',
        'Enforce canonical lock ordering (e.g., `ORDER BY id ASC FOR UPDATE`) across all code paths.'
    ),
    (
        'Worker pool throughput collapses on job queue table',
        'Workers use `FOR UPDATE` without `SKIP LOCKED`, serializing on the head row',
        'Use `FOR UPDATE SKIP LOCKED` with a partial index `WHERE status = ''PENDING''`.'
    ),
    (
        'Table size balloons and queries slow down despite small row count',
        'Long-running transactions hold back `RecentGlobalXmin`, preventing VACUUM from reclaiming dead MVCC tuples',
        'Shorten analytical transactions, set `statement_timeout`, and tune per-table autovacuum.'
    )
) AS triage(symptom, root_cause, remediation);
