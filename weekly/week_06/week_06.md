# 🚀 100x Data Engineer — Week 6

# Transactions, MVCC, Isolation Levels, Locking & Deadlocks in PostgreSQL

> **Target Audience:** Data Engineers, Backend Engineers, and Database Practitioners who understand schemas, indexes, and query execution plans, and now need to master **how PostgreSQL guarantees ACID correctness under heavy concurrency** — from physical MVCC tuple headers and WAL durability to isolation anomalies, lock queues, `SKIP LOCKED`, and deadlock resolution.

---

## 📑 Table of Contents

1. [ACID & The PostgreSQL Transaction Lifecycle](#1-acid--the-postgresql-transaction-lifecycle)
   * 1.1 [ACID Deep Dive: What Each Letter Means Physically in PostgreSQL](#11-acid-deep-dive)
   * 1.2 [Transaction State Machine: Implicit, Explicit, Commit, Rollback & Aborted (`25P02`)](#12-transaction-state-machine)
   * 1.3 [Virtual XIDs (`vxid`) vs Real 64-Bit XIDs (`xid8`)](#13-virtual-xids-vs-real-xids)
   * 1.4 [Savepoints, Subtransactions & The 64-Subtransaction `SubtransSLRU` Hazard](#14-savepoints-and-subtransactions)
2. [MVCC (Multi-Version Concurrency Control) Internals](#2-mvcc-internals)
   * 2.1 [Why Readers Don't Block Writers (and Writers Don't Block Readers)](#21-why-readers-dont-block-writers)
   * 2.2 [Physical Tuple Header Anatomy (`xmin`, `xmax`, `ctid`, `t_infomask`)](#22-physical-tuple-header-anatomy)
   * 2.3 [Snapshots Decoded: `pg_current_snapshot()` (`xmin:xmax:xip_list`)](#23-snapshots-decoded)
   * 2.4 [HOT Updates, Dead Tuples, `VACUUM` & Long-Transaction Bloat](#24-hot-updates-vacuum-and-bloat)
   * 2.5 [Transaction ID Wraparound & `age(relfrozenxid)`](#25-xid-wraparound)
3. [Isolation Levels & Concurrency Anomalies](#3-isolation-levels--concurrency-anomalies)
   * 3.1 [ANSI SQL-92 vs Actual PostgreSQL Guarantees](#31-ansi-vs-postgresql-guarantees)
   * 3.2 [Dirty Read — Theory vs PostgreSQL MVCC Reality](#32-dirty-read)
   * 3.3 [Non-Repeatable Read (Fuzzy Read)](#33-non-repeatable-read)
   * 3.4 [Phantom Read — Why PostgreSQL `REPEATABLE READ` Prevents It](#34-phantom-read)
   * 3.5 [Lost Update (`READ COMMITTED` Bug vs `40001` Snapshot Conflict)](#35-lost-update)
   * 3.6 [Write Skew & Serializable Snapshot Isolation (SSI)](#36-write-skew-and-ssi)
4. [PostgreSQL Lock Architecture & Blocking Diagnostics](#4-postgresql-lock-architecture--blocking-diagnostics)
   * 4.1 [Table-Level Lock Modes & Compatibility Matrix](#41-table-level-lock-matrix)
   * 4.2 [The DDL Lock Queue Starvation Outage (`ACCESS EXCLUSIVE` + `lock_timeout`)](#42-ddl-lock-queue-starvation)
   * 4.3 [Row-Level Lock Modes: `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE`, `FOR KEY SHARE`](#43-row-level-lock-modes)
   * 4.4 [Non-Blocking Patterns: `NOWAIT` & `FOR UPDATE SKIP LOCKED`](#44-nowait-and-skip-locked)
   * 4.5 [Advisory Locks (`pg_advisory_xact_lock`)](#45-advisory-locks)
   * 4.6 [Live Blocking Diagnostics (`pg_locks`, `pg_stat_activity`, `pg_blocking_pids`)](#46-live-blocking-diagnostics)
5. [Deadlocks: Detection, Anatomy & Prevention](#5-deadlocks-detection-anatomy--prevention)
   * 5.1 [Wait-For Graphs & `deadlock_timeout`](#51-wait-for-graphs-and-deadlock-timeout)
   * 5.2 [Common Deadlock Patterns (AB-BA Transfers, Batch Updates, FK Inversion)](#52-common-deadlock-patterns)
   * 5.3 [Canonical Lock Ordering & Retry Loops](#53-canonical-lock-ordering-and-retries)
6. [Practice: Reproducing Scenarios Across Concurrent Sessions](#6-practice-reproducing-scenarios)
7. [Build: Automated Transaction & Concurrency Lab](#7-build-automated-concurrency-lab)
8. [Production Concurrency Triage Flowchart & Master Cheat Sheet](#8-production-triage-and-cheat-sheet)

---

# 1. ACID & The PostgreSQL Transaction Lifecycle

A **transaction** is the fundamental unit of work in a relational database: a sequence of one or more SQL operations that transitions the database from one valid state to another, treated as a single indivisible logical boundary.

## 1.1 ACID Deep Dive

| Property | Formal Guarantee | How PostgreSQL Implements It Physically |
| :--- | :--- | :--- |
| **A — Atomicity** | All operations in a transaction succeed together, or none take effect (*all-or-nothing*). | **MVCC Tuple Visibility + `pg_xact` (CLOG):** Uncommitted or rolled-back tuples remain tagged with an uncommitted/aborted `xmin`, making them invisible to all readers. Nothing is overwritten in-place. |
| **C — Consistency** | Every committed transaction leaves the database satisfying all declared invariants. | **Constraints & Triggers:** `PRIMARY KEY`, `FOREIGN KEY`, `UNIQUE`, `CHECK`, `NOT NULL`, `EXCLUDE`, and `DEFERRABLE INITIALLY DEFERRED` checks enforced before `COMMIT` completes. |
| **I — Isolation** | Concurrent transactions do not corrupt each other's view or intermediate state. | **MVCC Snapshots + Two-Phase/Row Locks + SSI:** Readers inspect MVCC snapshots without blocking writers; conflicting writers coordinate via tuple `xmax` locks (`transactionid` wait) or `40001` aborts. |
| **D — Durability** | Once `COMMIT` returns success, data survives power loss or OS crash. | **Write-Ahead Logging (WAL):** WAL records (`XLogInsert` + `fsync`) are flushed sequentially to `pg_wal/` *before* `COMMIT` acknowledges the client (`synchronous_commit = on`, `fsync = on`). |

> [!IMPORTANT]
> **Why PostgreSQL Doesn't Need an "Undo Log":**
> In MySQL InnoDB, `UPDATE` modifies pages in-place and copies the old version to an **Undo Log**; a `ROLLBACK` must actively replay the Undo Log to revert changes.
> In PostgreSQL, `UPDATE` writes a **brand new tuple version** directly into the heap and leaves the old tuple untouched. A `ROLLBACK` in PostgreSQL is nearly **$O(1)$ instant**: PostgreSQL simply marks the transaction bit as `ABORTED` in `pg_xact`!

---

## 1.2 Transaction State Machine

Every PostgreSQL connection (`backend` process) runs a single state machine for transactions:

```mermaid
stateDiagram-v2
    [*] --> Idle: Connection Ready
    Idle --> Active: BEGIN / Start Implicit Statement
    Active --> Idle: COMMIT (WAL flushed + locks released)
    Active --> Idle: ROLLBACK (XID marked aborted + locks released)
    Active --> Aborted: Any SQL Error (e.g., 23514 check_violation)
    Aborted --> Idle: ROLLBACK
    Aborted --> Active: ROLLBACK TO SAVEPOINT sp_name
```

Key operational rules in PostgreSQL:
1. **Autocommit Mode (Implicit Transactions):** Outside an explicit `BEGIN ... COMMIT` block, every single SQL statement runs in its own implicit transaction.
2. **The `25P02` Aborted State:** Unlike some databases where a failed statement inside a transaction leaves earlier statements intact and lets you keep running queries, **PostgreSQL immediately enters the `aborted` state on any error**. Every subsequent query returns `ERROR: current transaction is aborted, commands ignored until end of transaction block (25P02)` until you run `ROLLBACK` or `ROLLBACK TO SAVEPOINT`.
3. **`idle in transaction` Hazard:** If an application issues `BEGIN`, performs a write, and then pauses (e.g., calls an external HTTP API or waits for user input) without calling `COMMIT` or `ROLLBACK`, it holds row/table locks AND pins `RecentGlobalXmin`! Always configure `idle_in_transaction_session_timeout` in production.

---

## 1.3 Virtual XIDs vs Real XIDs

Allocating a permanent 32-bit/64-bit Transaction ID (`xid8`) consumes global XID space and advances `pg_xact`. Therefore, PostgreSQL is lazy:

* **Read-Only Transactions:** Only receive a lightweight **Virtual XID** (`vxid`, e.g., `4/1829`), composed of `(BackendProcNumber / LocalTransactionId)`. Calling `pg_current_xact_id_if_assigned()` returns `NULL`!
* **First Write (DML/DDL) or `pg_current_xact_id()`:** PostgreSQL assigns a permanent monotonically increasing **Real XID** (`xid8`) and stamps it into tuple headers (`xmin`/`xmax`).

```sql
BEGIN;
SELECT pg_current_xact_id_if_assigned(); -- NULL (read-only uses only Virtual XID)
SELECT * FROM concurrency_lab.accounts WHERE account_id = 1;
SELECT pg_current_xact_id_if_assigned(); -- Still NULL!
UPDATE concurrency_lab.accounts SET updated_at = NOW() WHERE account_id = 1;
SELECT pg_current_xact_id_if_assigned(); -- Now assigned (e.g. 14528)!
ROLLBACK;
```

---

## 1.4 Savepoints & Subtransactions

A `SAVEPOINT` creates a partial rollback point inside an outer transaction:

```sql
BEGIN;
    UPDATE accounts SET balance = balance + 500 WHERE account_id = 3;
    SAVEPOINT sp_deposit_done;

    UPDATE accounts SET balance = balance - 99999 WHERE account_id = 3; -- Fails CHECK!
    ROLLBACK TO SAVEPOINT sp_deposit_done; -- Recovers outer tx, keeps +500!

    RELEASE SAVEPOINT sp_deposit_done;
COMMIT;
```

> [!WARNING]
> **The 64-Subtransaction `SubtransSLRU` Cliff:**
> Every `SAVEPOINT` (and every PL/pgSQL `BEGIN ... EXCEPTION ... END` block!) allocates a subtransaction XID. PostgreSQL caches up to **64 subtransactions per backend** in fast local memory (`PGPROC`). Exceeding 64 active subtransactions in high-concurrency workloads forces backends to contend on global `SubtransSLRU` LWLocks — a notorious production latency cliff! Never put `SAVEPOINT` or `EXCEPTION` blocks inside large batch loops.

---

# 2. MVCC (Multi-Version Concurrency Control) Internals

## 2.1 Why Readers Don't Block Writers

Traditional lock-based databases force `SELECT` queries to acquire shared read locks that block concurrent `UPDATE`s, or force `UPDATE`s to block `SELECT`s. PostgreSQL uses **MVCC**: instead of mutating rows in place, PostgreSQL keeps multiple physical versions (*tuples*) of a row in the heap pages so every reader sees a **consistent point-in-time snapshot** while writers create new versions concurrently.

* **Readers NEVER block writers.**
* **Writers NEVER block readers.**
* **Writers ONLY block other writers modifying the exact same row.**

## 2.2 Physical Tuple Header Anatomy

Every row stored in a PostgreSQL 8 KB heap page has a 23-byte header containing hidden system columns you can query directly:

```text
┌────────────────────────────────────────────────────────────────────────────┐
│                   POSTGRESQL HEAP TUPLE HEADER (23 BYTES)                  │
├──────────────┬──────────────┬──────────────┬───────────────────────────────┤
│ xmin (4B)    │ xmax (4B)    │ t_ctid (6B)  │ t_infomask (2B) + flags       │
├──────────────┼──────────────┼──────────────┼───────────────────────────────┤
│ XID that     │ XID that     │ (Page, Slot) │ Hint bits:                    │
│ INSERTED     │ DELETED or   │ pointer to   │ • HEAP_XMIN_COMMITTED         │
│ this version │ UPDATED/LOCK │ newer tuple  │ • HEAP_XMIN_INVALID (aborted) │
│              │ (0 if live)  │ (chain link) │ • HEAP_XMAX_LOCK_ONLY (FOR UPD│
└──────────────┴──────────────┴──────────────┴───────────────────────────────┘
```

What happens physically during `INSERT`, `UPDATE`, and `DELETE`?

1. **`INSERT` (by XID 100):** Creates Tuple $V_1$ at `ctid = (0,1)` with `xmin = 100`, `xmax = 0`.
2. **`UPDATE` (by XID 105):** Does **NOT** overwrite `(0,1)`!
   * Sets `xmax = 105` on old Tuple $V_1$ at `(0,1)`.
   * Inserts new Tuple $V_2$ at `ctid = (0,2)` with `xmin = 105`, `xmax = 0`.
   * Links $V_1$'s `t_ctid` pointer to `(0,2)`.
3. **`DELETE` (by XID 110):** Sets `xmax = 110` on $V_2$ at `(0,2)`.
4. **Row Lock (`SELECT ... FOR UPDATE` by XID 112):** Sets `xmax = 112` on the tuple AND sets the `HEAP_XMAX_LOCK_ONLY` bit in `t_infomask` — meaning the row is *locked*, not deleted!

> [!TIP]
> **Why `wait_event = 'transactionid'` Appears During Row Blocking:**
> PostgreSQL stores row-level locks directly inside the tuple's `xmax` field on disk/shared buffers rather than in a giant RAM lock table (so locking 10 million rows consumes **0 bytes** of extra shared lock RAM!). When Session B tries to update a row whose `xmax` belongs to active Session A, Session B waits for a `ShareLock` on Session A's **`transactionid`** until Session A commits or rolls back.

---

## 2.3 Snapshots Decoded: `pg_current_snapshot()`

When a query needs a consistent view of the database, PostgreSQL captures a **Snapshot** (`xmin:xmax:xip_list`):

```text
Example Snapshot:  "100:106:101,104"
                    │   │   └── xip_list: XIDs in [100, 106) still IN PROGRESS
                    │   └────── xmax: First NOT-YET-ASSIGNED XID (all >= 106 are future!)
                    └────────── xmin: Lowest active XID (all < 100 have already finished)
```

A tuple with `(tuple.xmin, tuple.xmax)` is **VISIBLE** to snapshot `S` if and only if:
1. **`tuple.xmin` is committed** AND `tuple.xmin < S.xmax` AND `tuple.xmin NOT IN S.xip_list` (unless `tuple.xmin == my_xid`, so a transaction sees its own writes).
2. **AND `tuple.xmax` is NOT committed before snapshot `S`** (i.e., `tuple.xmax == 0`, OR `tuple.xmax` aborted, OR `tuple.xmax >= S.xmax`, OR `tuple.xmax IN S.xip_list`).

---

## 2.4 HOT Updates, Dead Tuples, `VACUUM` & Bloat

* **Non-HOT Update:** If an `UPDATE` modifies an **indexed column**, PostgreSQL must insert a new index entry in every index pointing to the new `ctid`.
* **HOT (Heap-Only Tuple) Update:** If an `UPDATE` touches **no indexed columns** AND there is free space on the **same 8 KB page**, PostgreSQL inserts the new tuple on the same page and links it from the old tuple without touching any B-Tree index!
* **Dead Tuples & `RecentGlobalXmin`:** Dead tuple versions cannot be removed by `VACUUM` until *no active transaction anywhere in the cluster* has a snapshot older than the dead tuple's `xmax` (`RecentGlobalXmin`). **One forgotten `idle in transaction` session or multi-hour analytical query stalls `VACUUM` cleanup across hot OLTP tables, causing severe table bloat!**

---

## 2.5 Transaction ID Wraparound

Because tuple headers store 32-bit XIDs ($2^{32} \approx 4.29 \times 10^9$ IDs), PostgreSQL uses modular arithmetic ($2^{31} \approx 2.14$ billion IDs in the past vs future). Before a table's oldest unfrozen XID (`relfrozenxid`) approaches 2 billion transactions old, `VACUUM` must **freeze** old tuples (`HEAP_XMIN_FROZEN`), making them unconditionally visible to all future transactions. Monitor `age(relfrozenxid)` against `autovacuum_freeze_max_age` (default `200,000,000`).

---

# 3. Isolation Levels & Concurrency Anomalies

## 3.1 ANSI SQL-92 vs Actual PostgreSQL Guarantees

The SQL standard defines 4 isolation levels based on 3 classic anomalies. **PostgreSQL's MVCC implementation is actually stricter than the SQL standard at two levels!**

| Isolation Level | Dirty Read | Non-Repeatable Read | Phantom Read | Lost Update | Write Skew | Snapshot Frequency |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **`READ UNCOMMITTED`** (PG maps to Read Committed) | ❌ **Prevented** *(ANSI allows)* | ⚠️ Possible | ⚠️ Possible | ⚠️ Possible | ⚠️ Possible | Per Statement |
| **`READ COMMITTED`** *(PostgreSQL Default)* | ❌ Prevented | ⚠️ Possible | ⚠️ Possible | ⚠️ Possible | ⚠️ Possible | Per Statement |
| **`REPEATABLE READ`** *(Snapshot Isolation)* | ❌ Prevented | ❌ Prevented | ❌ **Prevented** *(ANSI allows)* | ❌ **Prevented** (`40001`) | ⚠️ Possible | Once per Transaction |
| **`SERIALIZABLE`** *(SSI)* | ❌ Prevented | ❌ Prevented | ❌ Prevented | ❌ Prevented (`40001`) | ❌ **Prevented** (`40001`) | Once per Tx + `SIRead` Locks |

```mermaid
flowchart LR
    RC["READ COMMITTED<br/>(Default: New snapshot per SQL statement)"] -->|"Freeze snapshot per tx"| RR["REPEATABLE READ<br/>(Snapshot Isolation: Prevents Phantoms & Lost Updates)"]
    RR -->|"Add SIRead predicate locks (SSI)"| SER["SERIALIZABLE<br/>(Prevents Write Skew & all serialization cycles)"]

    classDef lvl fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#f8fafc;
    class RC,RR,SER lvl;
```

---

## 3.2 Dirty Read

A **Dirty Read** occurs when Transaction B reads data modified by Transaction A that has **not yet committed** (and might later `ROLLBACK`).

```text
Time   Session A (Writer)                        Session B (READ UNCOMMITTED)
────   ───────────────────────────────────────   ───────────────────────────────────────
t1     BEGIN;
t2     UPDATE accounts SET balance = 9999        
       WHERE account_id = 1;  (uncommitted!)
t3                                               BEGIN ISOLATION LEVEL READ UNCOMMITTED;
t4                                               SELECT balance FROM accounts WHERE id=1;
                                                 -> PG MVCC returns 1000.00 (NO DIRTY READ!)
t5     ROLLBACK;
```

> [!NOTE]
> **Why PostgreSQL Can't Dirty Read:** Even when you explicitly request `BEGIN ISOLATION LEVEL READ UNCOMMITTED`, PostgreSQL internally executes `READ COMMITTED`. Tuple visibility strictly checks `pg_xact` commit status — uncommitted `xmin` values are invisible to all other sessions.

---

## 3.3 Non-Repeatable Read (Fuzzy Read)

Under `READ COMMITTED`, PostgreSQL acquires a **brand-new MVCC snapshot for every individual SQL statement**:

```text
Time   Session B (READ COMMITTED)                Session A (Writer)
────   ───────────────────────────────────────   ───────────────────────────────────────
t1     BEGIN ISOLATION LEVEL READ COMMITTED;
t2     SELECT balance FROM accounts WHERE id=1;  --> Returns 1000.00
t3                                               BEGIN; UPDATE accounts SET balance=1250 WHERE id=1; COMMIT;
t4     SELECT balance FROM accounts WHERE id=1;  --> Returns 1250.00! (Different answer in same tx!)
t5     COMMIT;
```

**Fix:** Use `BEGIN ISOLATION LEVEL REPEATABLE READ` — the snapshot is pinned at `t2` and reused for the entire transaction.

---

## 3.4 Phantom Read

A **Phantom Read** occurs when a range query (`WHERE balance >= 1000`) executed twice inside a transaction returns newly inserted matching rows on the second execution:

* Under **`READ COMMITTED`**: Re-running `SELECT COUNT(*) FROM accounts WHERE balance >= 1000` sees newly committed inserts from concurrent sessions.
* Under **`REPEATABLE READ` in PostgreSQL**: Because Snapshot Isolation freezes the entire cluster snapshot at the first query, newly committed `INSERT`s are invisible until `COMMIT` — **eliminating Phantom Reads too**!

---

## 3.5 Lost Update

Classic application read-modify-write bug under `READ COMMITTED`:
1. Session A reads `balance = 1000`, computes `1000 + 100 = 1100` in Python/app code.
2. Session B reads `balance = 1000`, computes `1000 + 100 = 1100` in Python/app code.
3. Session A writes `1100` and commits.
4. Session B writes `1100` and commits — **silently overwriting Session A's +100 deposit!**

**Three Production Fixes:**
1. **Atomic SQL Update:** `UPDATE accounts SET balance = balance + 100 WHERE account_id = 1;` (PostgreSQL's `READ COMMITTED` `EvalPlanQual` re-fetches the latest committed row after Session A commits and adds +100 to `1100` -> `1200`!).
2. **Pessimistic Row Lock:** `SELECT balance FROM accounts WHERE account_id = 1 FOR UPDATE;`
3. **Optimistic Snapshot (`REPEATABLE READ`) or Version Column:** Under `REPEATABLE READ`, Session B fails with **`SQLSTATE 40001: could not serialize access due to concurrent update`** and retries.

---

## 3.6 Write Skew & Serializable Snapshot Isolation (SSI)

**Write Skew** is the famous anomaly that **defeats `REPEATABLE READ` (Snapshot Isolation)**:
Suppose at least **1 doctor** must remain on call (`on_call = TRUE`). Currently Dr. Patel (`id=1`) and Dr. Chen (`id=2`) are both on call:

```text
Time   Session A (Dr. Patel)                     Session B (Dr. Chen)
────   ───────────────────────────────────────   ───────────────────────────────────────
t1     BEGIN ISOLATION LEVEL REPEATABLE READ;    BEGIN ISOLATION LEVEL REPEATABLE READ;
t2     SELECT COUNT(*) ... WHERE on_call=TRUE;   SELECT COUNT(*) ... WHERE on_call=TRUE;
       --> Sees 2 (safe to leave!)               --> Sees 2 (safe to leave!)
t3     UPDATE on_call_schedule                   UPDATE on_call_schedule
       SET on_call = FALSE WHERE doctor_id = 1;  SET on_call = FALSE WHERE doctor_id = 2;
t4     COMMIT; (succeeds!)                       COMMIT; (SUCCEEDS! Disjoint rows!)
       ══> RESULT: 0 DOCTORS ON CALL! Invariant silently corrupted!
```

**Why `SERIALIZABLE` (SSI) Catches It:**
PostgreSQL's `SERIALIZABLE` mode does **not** use slow global 2-Phase Locking! It uses **Serializable Snapshot Isolation (SSI)**:
- Both transactions still read without blocking using MVCC snapshots.
- PostgreSQL tracks lightweight **`SIRead` predicate locks** (visible in `pg_locks` with `mode = 'SIReadLock'`) on pages/tuples read by `SERIALIZABLE` transactions.
- When Session A commits after modifying a row that Session B's predicate read, and Session B modifies a row that Session A's predicate read, SSI detects the **rw-antidependency cycle** and aborts Session B with **`SQLSTATE 40001`**!

---

# 4. PostgreSQL Lock Architecture & Blocking Diagnostics

## 4.1 Table-Level Lock Modes & Compatibility Matrix

Every SQL command acquires a table-level lock before touching rows:

| Lock Mode | Acquired By | Conflicts With (Blocks) |
| :--- | :--- | :--- |
| **`ACCESS SHARE`** | `SELECT` | `ACCESS EXCLUSIVE` only |
| **`ROW SHARE`** | `SELECT ... FOR UPDATE / FOR SHARE` | `EXCLUSIVE`, `ACCESS EXCLUSIVE` |
| **`ROW EXCLUSIVE`** | `INSERT`, `UPDATE`, `DELETE`, `MERGE` | `SHARE`, `SHARE ROW EXCLUSIVE`, `EXCLUSIVE`, `ACCESS EXCLUSIVE` |
| **`SHARE UPDATE EXCLUSIVE`** | `VACUUM`, `ANALYZE`, `CREATE INDEX CONCURRENTLY`, `VALIDATE CONSTRAINT` | `SHARE UPDATE EXCLUSIVE` and above |
| **`SHARE`** | `CREATE INDEX` (non-concurrent!) | `ROW EXCLUSIVE` and above (blocks writes!) |
| **`SHARE ROW EXCLUSIVE`** | `CREATE TRIGGER`, some `ALTER TABLE` | `ROW EXCLUSIVE` and above |
| **`EXCLUSIVE`** | `REFRESH MATERIALIZED VIEW CONCURRENTLY` | Everything except `ACCESS SHARE` |
| **`ACCESS EXCLUSIVE`** | `ALTER TABLE`, `DROP TABLE`, `TRUNCATE`, `VACUUM FULL`, `REINDEX` | **ALL LOCKS** (blocks even `SELECT`!) |

---

## 4.2 The DDL Lock Queue Starvation Outage

One of the #1 causes of production PostgreSQL outages during deployments:

```text
Lock Wait Queue on `accounts`:
┌─────────────────────┐      ┌──────────────────────┐      ┌─────────────────────────┐
│ Session A (Active)  │◀─── │ Session B (Waiting)  │ ◀─── │ Session C, D, E...      │
│ Long SELECT (30s)   │      │ ALTER TABLE ADD COL  │      │ Fast SELECT (1ms)       │
│ Holds: ACCESS SHARE │      │ Wants: ACCESS EXCL.  │      │ Wants: ACCESS SHARE     │
└─────────────────────┘      └──────────────────────┘      └─────────────────────────┘
                                      ▲
                      Queued behind A, BLOCKS ALL NEW SELECTS behind it!
```

Even though Session C's `ACCESS SHARE` is compatible with Session A's `ACCESS SHARE`, **Session C queues behind Session B's pending `ACCESS EXCLUSIVE`** to prevent writer starvation! Every web request stalls within seconds.

**Mandatory Production Mitigation:**
```sql
BEGIN;
SET LOCAL lock_timeout = '2s'; -- Fail fast if lock isn't granted in 2s!
ALTER TABLE accounts ADD COLUMN risk_score INT DEFAULT 0;
COMMIT;
```

---

## 4.3 Row-Level Lock Modes

| Row Lock Mode | Acquired By | Conflicts With | Key Use Case |
| :--- | :--- | :--- | :--- |
| **`FOR UPDATE`** | `SELECT ... FOR UPDATE`, `DELETE`, PK `UPDATE` | All 4 row locks (even `FOR KEY SHARE`) | Exclusive row mutation or deletion |
| **`FOR NO KEY UPDATE`** | `UPDATE` touching only non-key columns, `SELECT ... FOR NO KEY UPDATE` | `FOR UPDATE`, `FOR NO KEY UPDATE`, `FOR SHARE` (**Allows `FOR KEY SHARE`!**) | Updating balances/attributes without blocking child FK `INSERT`s |
| **`FOR SHARE`** | `SELECT ... FOR SHARE` | `FOR UPDATE`, `FOR NO KEY UPDATE` | Read row and prevent updates while computing |
| **`FOR KEY SHARE`** | `INSERT`/`UPDATE` on child FK table, `SELECT ... FOR KEY SHARE` | `FOR UPDATE` only | Internal FK parent-row existence protection |

---

## 4.4 Non-Blocking Patterns: `NOWAIT` & `FOR UPDATE SKIP LOCKED`

* **`NOWAIT`:** Immediately throws `55P03: could not obtain lock on row` instead of waiting. Ideal for UI/checkout flows where failing fast is better than hanging threads.
* **`SKIP LOCKED`:** Skips any row currently locked by another transaction and locks the next available row! The gold-standard pattern for PostgreSQL-backed **concurrent job queues**:

```sql
WITH next_job AS (
    SELECT job_id
    FROM concurrency_lab.job_queue
    WHERE status = 'PENDING'
    ORDER BY job_id
    LIMIT 1
    FOR UPDATE SKIP LOCKED
)
UPDATE concurrency_lab.job_queue q
SET status = 'PROCESSING', worker_id = 'worker-1', claimed_at = NOW()
FROM next_job nj
WHERE q.job_id = nj.job_id
RETURNING q.*;
```

---

## 4.5 Advisory Locks

Application-defined integer mutexes (`pg_advisory_xact_lock(bigint)` / `pg_try_advisory_xact_lock(bigint)`) stored in shared memory without locking any table row. **Always prefer `_xact_` variants** with connection poolers (PgBouncer) because they automatically release on `COMMIT`/`ROLLBACK`.

---

## 4.6 Live Blocking Diagnostics

Query PostgreSQL's built-in `pg_blocking_pids(pid)` alongside `pg_stat_activity` and `pg_locks` (pre-built as `concurrency_lab.v_blocking_tree` and `concurrency_lab.v_active_locks`):

```sql
SELECT
    blocked.pid AS blocked_pid,
    blocked.wait_event_type,
    blocked.wait_event,
    pg_blocking_pids(blocked.pid) AS blocker_pids,
    blocker.state AS blocker_state,
    LEFT(blocker.query, 80) AS blocker_query
FROM pg_stat_activity blocked
CROSS JOIN LATERAL unnest(pg_blocking_pids(blocked.pid)) AS b_pid
JOIN pg_stat_activity blocker ON blocker.pid = b_pid;
```

---

# 5. Deadlocks: Detection, Anatomy & Prevention

## 5.1 Wait-For Graphs & `deadlock_timeout`

A **deadlock** occurs when two or more transactions form a **cycle** in the lock wait-for graph:

```text
   Session A (Holds Row 1) ──── waits for Row 2 ───▶ Session B (Holds Row 2)
            ▲                                                  │
            └───────────────── waits for Row 1 ────────────────┘
```

PostgreSQL does **not** run cycle detection on every lock request (too expensive under high concurrency). Instead:
1. A waiting backend sets a timer for `deadlock_timeout` (default **`1s`**).
2. If the lock is still blocked after `1s`, the backend traverses the wait-for graph.
3. If a cycle is found, PostgreSQL aborts the **detecting transaction** (victim) with **`SQLSTATE 40P01: deadlock detected`**, releasing its locks so the survivor immediately unblocks!

---

## 5.2 Common Deadlock Patterns

1. **AB-BA Row Lock Inversion:** Transfer `1 -> 2` runs concurrently with Transfer `2 -> 1`.
2. **Unordered Multi-Row Batch `UPDATE`s:** Batch job A updates rows `(1, 3)` while Batch job B updates `(3, 1)` depending on scan order or input array order.
3. **Parent-Child FK Lock Inversion:** Session A locks Child -> updates Parent; Session B locks Parent (`FOR UPDATE`) -> inserts Child (`FOR KEY SHARE`).

---

## 5.3 Canonical Lock Ordering & Retry Loops

**Deterministic Prevention Rule:** If every transaction acquires locks in a **strict global order** (e.g., `ORDER BY account_id ASC FOR UPDATE`), wait-for edges always point strictly from lower IDs to higher IDs — forming a **DAG** where cycles are mathematically impossible!

```sql
-- Safe Transfer Pattern: Lock BOTH accounts in ascending order first!
BEGIN;
SELECT account_id
FROM concurrency_lab.accounts
WHERE account_id IN (LEAST(:src, :dst), GREATEST(:src, :dst))
ORDER BY account_id ASC
FOR UPDATE;

UPDATE concurrency_lab.accounts SET balance = balance - :amt WHERE account_id = :src;
UPDATE concurrency_lab.accounts SET balance = balance + :amt WHERE account_id = :dst;
COMMIT;
```

For transient `40001` (serialization failure) or `40P01` (deadlock) errors in production, wrap transactions in a **bounded idempotent retry loop with exponential backoff + jitter**.

---

# 6. Practice: Reproducing Scenarios Across Concurrent Sessions

All interactive multi-session playbooks and single-session internals scripts are in `weekly/week_06/`:

| File | Mode | What You Practice |
| :--- | :--- | :--- |
| 00_setup_concurrency_lab.sql | Single-session | Creates `concurrency_lab` schema, OLTP tables, `lab_telemetry`, and `v_blocking_tree` / `v_active_locks` / `v_tuple_inspector` views. |
| 01_acid_transactions_and_savepoints.sql| Single-session | WAL/durability settings, virtual vs real XIDs, `COMMIT`/`ROLLBACK`, `SAVEPOINT`, `25P02` recovery, `DEFERRABLE` constraints. |
| 02_mvcc_internals_and_snapshots.sql | Single-session | Inspecting `ctid`, `xmin`, `xmax`, `pg_current_snapshot()`, dead tuples from rollbacks, HOT updates, `VACUUM`, `age(relfrozenxid)`. |
| 03_isolation_levels_and_read_phenomena.sql | 2-Session Playbook | Step-by-step Dirty Read test, Non-Repeatable Read, Phantom Read, Lost Update, and Write Skew (`REPEATABLE READ` vs `SERIALIZABLE`). |
| 04_locks_blocking_and_diagnostics.sql | 2–3 Session Playbook | Row blocking, DDL `ACCESS EXCLUSIVE` queue starvation, `lock_timeout`, `FOR NO KEY UPDATE`, `NOWAIT`, `SKIP LOCKED`, advisory locks. |
| 05_deadlocks_and_prevention.sql | 2-Session Playbook | Reproducing AB-BA & batch deadlocks (`40P01`) and fixing them with canonical `ORDER BY account_id ASC FOR UPDATE`. |

---

# 7. Build: Automated Transaction & Concurrency Lab

Instead of relying solely on manual copy-pasting across terminal tabs, [06_concurrency_lab.py](file:///c:/100x/100x-Data-Engineer/weekly/week_06/06_concurrency_lab.py) opens **real concurrent PostgreSQL connections** synchronized with `threading.Barrier` and `threading.Event` to deterministically execute and verify 13 concurrency checks across 8 experiments, saving telemetry into `concurrency_lab.lab_telemetry`.

Run the lab and inspect the scorecard:

```powershell
.venv\Scripts\python.exe weekly\week_06\06_concurrency_lab.py
```

Then review the persisted scorecard and production triage matrix via 07_concurrency_lab_report.sql

---

# 8. Production Concurrency Triage & Master Cheat Sheet

## Production Concurrency Triage Flowchart

```mermaid
flowchart TD
    Start["Production Latency Spike / Hanging Queries"] --> CheckAct["Query pg_stat_activity + pg_blocking_pids()"]
    CheckAct -->|"wait_event_type = Lock"| CheckBlocker{"Inspect Blocker State & Lock Mode"}
    CheckBlocker -->|"blocker state = idle in transaction"| FixIdle["App forgot COMMIT/ROLLBACK!<br/>Terminate PID + set idle_in_transaction_session_timeout"]
    CheckBlocker -->|"blocker waiting for ACCESS EXCLUSIVE"| FixDDL["DDL Lock Queue Starvation!<br/>Kill/cancel DDL + enforce SET LOCAL lock_timeout = '2s'"]
    CheckBlocker -->|"wait_event = transactionid across workers"| FixQueue["Hot-row serialization!<br/>Switch to FOR UPDATE SKIP LOCKED or canonical lock ordering"]
    CheckAct -->|"SQLSTATE 40P01 in logs"| FixDeadlock["Deadlock Cycle!<br/>Sort locked IDs ascending (ORDER BY id ASC FOR UPDATE)"]
    CheckAct -->|"SQLSTATE 40001 in logs"| FixRetry["Serialization / Snapshot Conflict!<br/>Add bounded exponential-backoff retry loop in app"]
    CheckAct -->|"No Lock waits, high heap bloat"| FixVac["Long tx pinning RecentGlobalXmin!<br/>Shorten long queries + tune autovacuum"]

    classDef node fill:#1e293b,stroke:#38bdf8,stroke-width:2px,color:#f8fafc;
    classDef fix fill:#0f766e,stroke:#14b8a6,stroke-width:2px,color:#f8fafc;
    class Start,CheckAct,CheckBlocker node;
    class FixIdle,FixDDL,FixQueue,FixDeadlock,FixRetry,FixVac fix;
```

## Master Concurrency & Isolation Cheat Sheet

| Concept / SQLSTATE | PostgreSQL Mechanism | Production Rule of Thumb |
| :--- | :--- | :--- |
| **Dirty Read** | Impossible in PostgreSQL; `READ UNCOMMITTED` maps to `READ COMMITTED`. | MVCC only exposes committed `xmin` values to other sessions. |
| **Non-Repeatable & Phantom Read** | Prevented by `REPEATABLE READ` (Snapshot Isolation). | Use `REPEATABLE READ` for multi-query consistent reporting/exports. |
| **Lost Update (`40001`)** | Caught by `REPEATABLE READ` first-committer-wins check. | Never do read-modify-write in app code under `READ COMMITTED` without `FOR UPDATE` or atomic `SET col = col + x`. |
| **Write Skew (`40001`)** | Caught only by `SERIALIZABLE` via SSI `SIRead` predicate locks. | Use `SERIALIZABLE` + retry loop when invariants span multiple rows/tables. |
| **Deadlock (`40P01`)** | Detected after `deadlock_timeout` (`1s`); victim rolled back. | Always acquire multi-row locks in deterministic ascending ID order. |
| **Lock Timeout (`55P03`)** | Triggered by `NOWAIT` or `SET LOCAL lock_timeout`. | Mandatory on every `ALTER TABLE` / DDL migration in production. |
| **Queue Contention** | `FOR UPDATE` serializes workers on head row. | Use `FOR UPDATE SKIP LOCKED` + partial index on pending status. |
| **XID Wraparound** | 32-bit tuple `xmin`/`xmax` modular horizon ($2^{31}$). | Monitor `age(relfrozenxid)` and keep `autovacuum` healthy. |
