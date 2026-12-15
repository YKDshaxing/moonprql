#!/usr/bin/env python3
"""Dual-oracle differential & bounded SQLite 3 execution equivalence suite for MoonPRQL vs prqlc 0.13.14."""

from __future__ import annotations

import argparse
from collections import deque
from decimal import Decimal
import json
import math
import os
import shutil
import sqlite3
import subprocess
import sys
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
ORACLE_DIR = REPO_ROOT / "testdata" / "oracle"
SCHEMA_SQL_PATH = REPO_ROOT / "testdata" / "sqlite_datasets" / "schema.sql"

DEFAULT_MIN_SQLITE_DUAL = 200
DEFAULT_MIN_DIALECT_MATRIX = 35
DEFAULT_MIN_SHARED_NEGATIVES = 10
DEFAULT_MIN_GUARDRAILS = 8

FLOAT_ABS_TOL = Decimal("1e-9")
SQLITE_PROGRESS_INTERVAL = 1_000
DEFAULT_SQLITE_MAX_VM_STEPS = 500_000
RECURSIVE_SQLITE_MAX_VM_STEPS = 200_000
DEFAULT_SQLITE_MAX_ROWS = 1_000
COMPILE_TIMEOUT_SECS = 15

REQUIRED_ORACLE_FILES = (
    "01_sqlite_core.json",
    "02_sqlite_join_agg.json",
    "03_sqlite_window_set_loop.json",
    "04_dialects_matrix.json",
    "05_negative_and_guardrails.json",
)
REQUIRED_SUITES = (
    "sqlite_dual_execution",
    "dialect_matrix",
    "negative_and_guardrails",
)
REQUIRED_DIALECTS = (
    "sql.generic",
    "sql.sqlite",
    "sql.postgres",
    "sql.mysql",
    "sql.duckdb",
    "sql.clickhouse",
    "sql.bigquery",
    "sql.ansi",
    "sql.mssql",
    "sql.snowflake",
    "sql.redshift",
    "sql.glaredb",
    "sql.oracle",
)
REQUIRED_GUARDRAIL_IDS = (
    "guard_011_moonprql_strict_duplicate_column",
    "guard_012_moonprql_cli_input_too_large",
    "guard_013_moonprql_direct_recursion_detected",
    "guard_014_moonprql_mutual_recursion_detected",
    "guard_015_moonprql_expansion_steps_exceeded",
    "guard_016_moonprql_parse_depth_exceeded",
    "guard_017_moonprql_invalid_cast_type_injection_blocked",
    "guard_018_moonprql_identifier_sqlite_safety",
)


def parse_sqlite_version(ver: str) -> tuple[int, ...]:
    return tuple(int(part) for part in ver.split(".")[:3])


def resolve_prqlc(explicit: str | None) -> Path:
    source = "--prqlc" if explicit is not None else "PRQLC_BIN"
    configured = explicit if explicit is not None else os.environ.get("PRQLC_BIN")
    if configured is not None:
        path = Path(configured).resolve()
        if not path.is_file() or not os.access(path, os.X_OK):
            raise FileNotFoundError(f"{source} does not point to an executable prqlc file: {configured!r}")
        return path
    which = shutil.which("prqlc")
    if which:
        return Path(which).resolve()
    raise FileNotFoundError(
        "Could not locate prqlc on PATH. Pass --prqlc <path> or set PRQLC_BIN."
    )


def resolve_moonprql(explicit: str | None) -> Path:
    if explicit:
        p = Path(explicit).resolve()
        if not p.is_file():
            raise FileNotFoundError(f"moonprql binary not found: {p}")
        return p
    stage_name = "moonprql.exe" if os.name == "nt" else "moonprql"
    for cand in [
        REPO_ROOT / "_build" / "cli-stage" / stage_name,
        REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonprql" / "moonprql.exe",
        REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonprql" / "moonprql",
    ]:
        if cand.is_file():
            return cand.resolve()
    raise FileNotFoundError(
        "moonprql release binary not found. Run `python scripts/build_cli.py` first or pass --moonprql."
    )


def run_compiler(
    cmd: list[str],
    prql_bytes: bytes,
    timeout: int = COMPILE_TIMEOUT_SECS,
) -> tuple[int, str, str]:
    res = subprocess.run(
        cmd,
        input=prql_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        timeout=timeout,
        check=False,
    )
    return (
        res.returncode,
        res.stdout.decode("utf-8", errors="replace"),
        res.stderr.decode("utf-8", errors="replace"),
    )


def compile_moonprql(
    bin_path: Path,
    source: str,
    dialect: str,
    error_json: bool = False,
    subcommand: str = "compile",
) -> tuple[int, str, str]:
    if subcommand == "compile":
        cmd = [str(bin_path), "compile", "--no-signature", "-t", dialect]
    else:
        cmd = [str(bin_path), subcommand]
    if error_json:
        cmd.extend(["--error-format", "json"])
    return run_compiler(cmd, source.encode("utf-8"))


def compile_prqlc(bin_path: Path, source: str, dialect: str) -> tuple[int, str, str]:
    cmd = [str(bin_path), "compile", "--hide-signature-comment", "-t", dialect]
    return run_compiler(cmd, source.encode("utf-8"))


def values_exact_equal(a: Any, b: Any) -> bool:
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, int) and isinstance(b, int):
        return a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if (isinstance(a, float) and (math.isnan(a) or math.isinf(a))) or (
            isinstance(b, float) and (math.isnan(b) or math.isinf(b))
        ):
            return False
        # Exact mathematical equality preserving large integer precision without float rounding.
        return Decimal(a) == Decimal(b)
    if isinstance(a, bytes) and isinstance(b, bytes):
        return a == b
    return type(a) is type(b) and a == b


def values_equal(a: Any, b: Any) -> bool:
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    if isinstance(a, int) and isinstance(b, int):
        return a == b
    if isinstance(a, (int, float)) and isinstance(b, (int, float)):
        if (isinstance(a, float) and (math.isnan(a) or math.isinf(a))) or (
            isinstance(b, float) and (math.isnan(b) or math.isinf(b))
        ):
            return False
        # Use Decimal(a) / Decimal(b) so large ints like 2**53+1 are NEVER rounded to float before diffing.
        return abs(Decimal(a) - Decimal(b)) <= FLOAT_ABS_TOL
    if isinstance(a, bytes) and isinstance(b, bytes):
        return a == b
    return type(a) is type(b) and a == b


def rows_exact_equal(r1: tuple[Any, ...], r2: tuple[Any, ...]) -> bool:
    return len(r1) == len(r2) and all(values_exact_equal(x, y) for x, y in zip(r1, r2))


def rows_equal(r1: tuple[Any, ...], r2: tuple[Any, ...]) -> bool:
    return len(r1) == len(r2) and all(values_equal(x, y) for x, y in zip(r1, r2))


def match_unordered_rows(
    rows_m: list[tuple[Any, ...]],
    rows_p: list[tuple[Any, ...]],
) -> int | None:
    """Order-independent, non-recursive maximum bipartite matching (iterative BFS augmenting paths).
    Warm-starts with exact matches for speed while allowing augmenting paths to reassign any
    exact match when tolerance-based cross-pairing is required (e.g. [0, 7.5e-10] vs [0, -7.5e-10]).
    Handles up to MAX_ROWS (1000+) without recursion. Returns `None` if a perfect 1-to-1 matching
    exists, or the index of an unmatched row in `rows_m`."""
    n = len(rows_m)
    if n == 0:
        return None

    pair_m = [-1] * n
    pair_p = [-1] * n

    # Fast exact-match warm start (never locked — BFS augmenting paths may freely reassign!)
    exact_buckets: dict[tuple[Any, ...], deque[int]] = {}
    for j, rp in enumerate(rows_p):
        try:
            key = tuple((type(v), v) for v in rp)
            exact_buckets.setdefault(key, deque()).append(j)
        except TypeError:
            pass
    for i, rm in enumerate(rows_m):
        try:
            key = tuple((type(v), v) for v in rm)
            q = exact_buckets.get(key)
            if q:
                j = q.popleft()
                if rows_exact_equal(rm, rows_p[j]):
                    pair_m[i] = j
                    pair_p[j] = i
        except TypeError:
            pass

    if all(p != -1 for p in pair_m):
        return None

    # Build adjacency list only when exact warm start did not match every row
    adj: list[list[int]] = [
        [j for j in range(n) if rows_equal(rows_m[i], rows_p[j])]
        for i in range(n)
    ]

    # Iterative BFS augmenting path (Edmonds-Karp / unit-capacity Dinic style, zero recursion)
    for start in range(n):
        if pair_m[start] != -1:
            continue
        parent_m = [-1] * n  # parent_m[v_right] = u_left that reached v_right
        visited_p = [False] * n
        queue: deque[int] = deque([start])
        found_p = -1
        while queue and found_p == -1:
            u = queue.popleft()
            for v in adj[u]:
                if visited_p[v]:
                    continue
                visited_p[v] = True
                parent_m[v] = u
                if pair_p[v] == -1:
                    found_p = v
                    break
                queue.append(pair_p[v])
        if found_p == -1:
            return start
        # Flip edges along the augmenting path iteratively
        cur_p = found_p
        while cur_p != -1:
            u = parent_m[cur_p]
            prev_p = pair_m[u]
            pair_m[u] = cur_p
            pair_p[cur_p] = u
            cur_p = prev_p

    return None


def compare_result_sets(
    case_id: str,
    cols_m: list[str],
    rows_m: list[tuple[Any, ...]],
    cols_p: list[str],
    rows_p: list[tuple[Any, ...]],
    ordered: bool,
    check_column_names: bool,
) -> str | None:
    if len(cols_m) != len(cols_p):
        return f"column count mismatch: moonprql={len(cols_m)} ({cols_m}) vs prqlc={len(cols_p)} ({cols_p})"
    if check_column_names and cols_m != cols_p:
        return f"column names mismatch: moonprql={cols_m} vs prqlc={cols_p}"
    if len(rows_m) != len(rows_p):
        return f"row count mismatch: moonprql={len(rows_m)} vs prqlc={len(rows_p)}\n  moonprql={rows_m[:5]}\n  prqlc={rows_p[:5]}"

    if ordered:
        for idx, (rm, rp) in enumerate(zip(rows_m, rows_p)):
            if not rows_equal(rm, rp):
                return f"ordered row #{idx} mismatch: moonprql={rm!r} vs prqlc={rp!r}"
        return None

    bad_idx = match_unordered_rows(rows_m, rows_p)
    if bad_idx is not None:
        return (
            f"unordered row #{bad_idx} from moonprql has no valid 1-to-1 match in prqlc: "
            f"row={rows_m[bad_idx]!r}\n  moonprql={rows_m[:8]}\n  prqlc={rows_p[:8]}"
        )
    return None


class SqliteRuntimeError(Exception):
    """Structured SQLite runtime execution error (excluding budget/syntax/missing-func bugs)."""

    def __init__(self, message: str, raw_error: str) -> None:
        super().__init__(message)
        self.raw_error = raw_error


FORBIDDEN_EXPECTED_ERROR_MARKERS = (
    "interrupted",
    "no such function",
    "syntax error",
    "no such column",
    "no such table",
    "exceeded max row limit",
    "exceeded vm instruction budget",
)


def probe_sqlite_math_functions() -> bool:
    conn = sqlite3.connect(":memory:")
    try:
        conn.execute("SELECT FLOOR(1.5), SQRT(4.0), PI()")
        return True
    except sqlite3.OperationalError:
        return False
    finally:
        conn.close()


def matches_expected_sqlite_error(expected_kind: str, raw_error: str) -> bool:
    low = raw_error.lower()
    if any(marker in low for marker in FORBIDDEN_EXPECTED_ERROR_MARKERS):
        return False
    if expected_kind == "integer_overflow":
        return "integer overflow" in low
    return False


def execute_sqlite_bounded(
    schema_sql: str,
    query_sql: str,
    case_id: str,
    *,
    is_recursive: bool = False,
    max_vm_steps: int | None = None,
    max_rows: int = DEFAULT_SQLITE_MAX_ROWS,
) -> tuple[list[str], list[tuple[Any, ...]]]:
    """Execute a SQLite 3 query under strict VM instruction step and result-row limits."""
    step_budget = (
        max_vm_steps
        if max_vm_steps is not None
        else (RECURSIVE_SQLITE_MAX_VM_STEPS if is_recursive else DEFAULT_SQLITE_MAX_VM_STEPS)
    )
    if step_budget < SQLITE_PROGRESS_INTERVAL:
        interval = max(1, step_budget)
        max_callbacks = 1
    else:
        interval = SQLITE_PROGRESS_INTERVAL
        max_callbacks = max(1, step_budget // interval)

    conn = sqlite3.connect(":memory:")
    try:
        conn.executescript(schema_sql)
        callbacks = 0

        def progress_cb() -> int:
            nonlocal callbacks
            callbacks += 1
            if callbacks > max_callbacks:
                return 1
            return 0

        conn.set_progress_handler(progress_cb, interval)
        cur = conn.execute(query_sql)
        cols = [d[0] for d in (cur.description or [])]
        rows = cur.fetchmany(max_rows + 1)
        if len(rows) > max_rows:
            raise RuntimeError(
                f"[{case_id}] SQLite result exceeded max row limit ({max_rows} rows)"
            )
        return cols, rows
    except sqlite3.OperationalError as exc:
        raw_msg = str(exc)
        if "interrupted" in raw_msg.lower():
            raise RuntimeError(
                f"[{case_id}] SQLite execution exceeded VM instruction budget (~{step_budget} steps)"
            ) from exc
        raise SqliteRuntimeError(f"[{case_id}] SQLite OperationalError: {raw_msg}", raw_msg) from exc
    except (sqlite3.DataError, sqlite3.IntegrityError) as exc:
        raw_msg = str(exc)
        raise SqliteRuntimeError(f"[{case_id}] SQLite {type(exc).__name__}: {raw_msg}", raw_msg) from exc
    finally:
        conn.set_progress_handler(None, 0)
        conn.close()


def load_oracle_files(oracle_dir: Path, *, require_standard_files: bool = True) -> list[tuple[Path, dict[str, Any]]]:
    files = sorted(oracle_dir.glob("*.json"))
    if not files:
        raise FileNotFoundError(f"No oracle JSON files found in {oracle_dir}")
    if require_standard_files:
        present = {f.name for f in files}
        missing = [name for name in REQUIRED_ORACLE_FILES if name not in present]
        if missing:
            raise RuntimeError(f"Missing required oracle suite files in {oracle_dir}: {missing}")
    loaded: list[tuple[Path, dict[str, Any]]] = []
    for path in files:
        doc = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(doc, dict):
            raise RuntimeError(f"Oracle suite {path.name} root must be a JSON object")
        cases = doc.get("cases")
        if not isinstance(cases, list) or not cases:
            raise RuntimeError(f"Oracle suite {path.name} must define a non-empty `cases` list")
        loaded.append((path, doc))
    return loaded


def verify_prqlc_version(prqlc_path: Path, expected_prefix: str = "prqlc 0.13.14") -> str:
    res = subprocess.run([str(prqlc_path), "--version"], capture_output=True, text=True, check=False)
    ver_out = (res.stdout or res.stderr).strip()
    if res.returncode != 0 or not ver_out.startswith(expected_prefix):
        raise RuntimeError(
            f"Unexpected prqlc version at {prqlc_path}: rc={res.returncode} output={ver_out!r} (expected {expected_prefix!r})"
        )
    return ver_out


def verify_identifier_sqlite_safety(moonprql_bin: Path) -> None:
    prql = (
        "from `audit; DROP TABLE users;--`\n"
        "derive {\n"
        '  `select` = `"quoted" col` + 1,\n'
        '  `o\'clock "group"` = `user\'s name`,\n'
        "}\n"
        "sort { `select` }\n"
        "select { `select`, `o'clock \"group\"` }\n"
    )
    rc, sql, err = compile_moonprql(moonprql_bin, prql, "sql.sqlite")
    if rc != 0:
        raise RuntimeError(f"identifier safety sqlite compile failed: {err}")
    conn = sqlite3.connect(":memory:")
    try:
        conn.execute("CREATE TABLE users (id INTEGER, username TEXT)")
        conn.execute("INSERT INTO users VALUES (1, 'admin'), (2, 'alice')")
        conn.execute('CREATE TABLE "audit; DROP TABLE users;--" ("""quoted"" col" INTEGER, "user\'s name" TEXT)')
        conn.execute('INSERT INTO "audit; DROP TABLE users;--" VALUES (41, \'ok\'), (9, NULL)')
        cur = conn.execute(sql)
        cols = [d[0] for d in (cur.description or [])]
        rows = cur.fetchmany(DEFAULT_SQLITE_MAX_ROWS + 1)
        expected_cols = ["select", 'o\'clock "group"']
        if cols != expected_cols:
            raise RuntimeError(f"identifier safety unexpected cols: {cols!r} != {expected_cols!r}")
        expected_rows = [(10, None), (42, "ok")]
        if rows != expected_rows:
            raise RuntimeError(f"identifier safety unexpected rows: {rows!r} != {expected_rows!r}")
        users_rows = conn.execute("SELECT id, username FROM users ORDER BY id").fetchall()
        if users_rows != [(1, "admin"), (2, "alice")]:
            raise RuntimeError(f"users table was unexpectedly altered: {users_rows!r}")
    finally:
        conn.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="Run MoonPRQL vs prqlc 0.13.14 dual-oracle & SQLite 3 test suite.")
    parser.add_argument("--moonprql", default=None, help="Path to release moonprql CLI binary.")
    parser.add_argument("--prqlc", default=None, help="Path to official prqlc 0.13.14 binary.")
    parser.add_argument("--oracle-dir", type=Path, default=ORACLE_DIR)
    parser.add_argument("--schema", type=Path, default=SCHEMA_SQL_PATH)
    parser.add_argument("--min-sqlite-dual", type=int, default=DEFAULT_MIN_SQLITE_DUAL)
    parser.add_argument("--min-dialect-matrix", type=int, default=DEFAULT_MIN_DIALECT_MATRIX)
    parser.add_argument("--min-shared-negatives", type=int, default=DEFAULT_MIN_SHARED_NEGATIVES)
    parser.add_argument("--min-guardrails", type=int, default=DEFAULT_MIN_GUARDRAILS)
    args = parser.parse_args()

    try:
        prqlc_bin = resolve_prqlc(args.prqlc)
        prqlc_ver = verify_prqlc_version(prqlc_bin)
    except (OSError, RuntimeError) as exc:
        parser.error(str(exc))
    moonprql_bin = resolve_moonprql(args.moonprql)
    sqlite_ver = sqlite3.sqlite_version
    sqlite_ver_tuple = parse_sqlite_version(sqlite_ver)
    if sqlite_ver_tuple < (3, 39, 0):
        raise RuntimeError(f"SQLite >= 3.39.0 required for RIGHT/FULL JOIN oracle cases, found {sqlite_ver}")

    schema_sql = args.schema.read_text(encoding="utf-8")
    suite_files = load_oracle_files(args.oracle_dir, require_standard_files=True)

    seen_ids: set[str] = set()
    seen_suites: set[str] = set()
    seen_dialects: set[str] = set()
    passed_guardrail_ids: set[str] = set()
    sqlite_dual_passed = 0
    dialect_matrix_passed = 0
    shared_negative_passed = 0
    guardrail_passed = 0
    failures: list[str] = []

    sqlite_math_available = probe_sqlite_math_functions()
    print(
        f"Oracle binaries: moonprql={moonprql_bin} | prqlc={prqlc_ver} ({prqlc_bin}) | "
        f"sqlite3={sqlite_ver} (math_funcs={'yes' if sqlite_math_available else 'no'})"
    )

    for path, doc in suite_files:
        suite_kind = doc.get("suite")
        if isinstance(suite_kind, str):
            seen_suites.add(suite_kind)
        cases = doc["cases"]
        for case in cases:
            cid = case["id"]
            if cid in seen_ids:
                failures.append(f"[{cid}] duplicate case id in {path.name}")
                continue
            seen_ids.add(cid)

            if suite_kind == "sqlite_dual_execution":
                prql = case["prql"]
                ordered = bool(case["ordered"])
                check_names = bool(case.get("check_column_names", True))
                is_recursive = bool(case.get("recursive", False))
                expected_sqlite_error = case.get("expected_sqlite_error")

                rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, prql, "sql.sqlite")
                if rc_m != 0:
                    failures.append(f"[{cid}] moonprql compile failed (rc={rc_m}): {err_m.strip()}")
                    continue
                rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, "sql.sqlite")
                if rc_p != 0:
                    failures.append(f"[{cid}] prqlc compile failed (rc={rc_p}): {err_p.strip()}")
                    continue

                if expected_sqlite_error is not None:
                    err_m_raw: str | None = None
                    err_p_raw: str | None = None
                    try:
                        cols_m, rows_m = execute_sqlite_bounded(
                            schema_sql, sql_m, f"{cid}:moonprql", is_recursive=is_recursive
                        )
                        failures.append(
                            f"[{cid}] moonprql expected SQLite runtime error {expected_sqlite_error!r}, "
                            f"but succeeded with {len(rows_m)} row(s)\nSQL:\n{sql_m}"
                        )
                        continue
                    except SqliteRuntimeError as exc:
                        err_m_raw = exc.raw_error
                    except Exception as exc:
                        failures.append(
                            f"[{cid}] moonprql raised non-runtime exception instead of {expected_sqlite_error!r}: {exc}\nSQL:\n{sql_m}"
                        )
                        continue
                    try:
                        cols_p, rows_p = execute_sqlite_bounded(
                            schema_sql, sql_p, f"{cid}:prqlc", is_recursive=is_recursive
                        )
                        failures.append(
                            f"[{cid}] prqlc expected SQLite runtime error {expected_sqlite_error!r}, "
                            f"but succeeded with {len(rows_p)} row(s)\nSQL:\n{sql_p}"
                        )
                        continue
                    except SqliteRuntimeError as exc:
                        err_p_raw = exc.raw_error
                    except Exception as exc:
                        failures.append(
                            f"[{cid}] prqlc raised non-runtime exception instead of {expected_sqlite_error!r}: {exc}\nSQL:\n{sql_p}"
                        )
                        continue
                    if not matches_expected_sqlite_error(expected_sqlite_error, err_m_raw):
                        failures.append(
                            f"[{cid}] moonprql SQLite error {err_m_raw!r} did not match expected class {expected_sqlite_error!r}\nSQL:\n{sql_m}"
                        )
                        continue
                    if not matches_expected_sqlite_error(expected_sqlite_error, err_p_raw):
                        failures.append(
                            f"[{cid}] prqlc SQLite error {err_p_raw!r} did not match expected class {expected_sqlite_error!r}\nSQL:\n{sql_p}"
                        )
                        continue
                    sqlite_dual_passed += 1
                    continue

                try:
                    cols_m, rows_m = execute_sqlite_bounded(
                        schema_sql, sql_m, f"{cid}:moonprql", is_recursive=is_recursive
                    )
                except Exception as exc:
                    failures.append(f"[{cid}] moonprql SQLite exec failed: {exc}\nSQL:\n{sql_m}")
                    continue
                try:
                    cols_p, rows_p = execute_sqlite_bounded(
                        schema_sql, sql_p, f"{cid}:prqlc", is_recursive=is_recursive
                    )
                except Exception as exc:
                    failures.append(f"[{cid}] prqlc SQLite exec failed: {exc}\nSQL:\n{sql_p}")
                    continue

                diff = compare_result_sets(cid, cols_m, rows_m, cols_p, rows_p, ordered, check_names)
                if diff is not None:
                    failures.append(f"[{cid}] SQLite result mismatch: {diff}\n--- moonprql SQL ---\n{sql_m}\n--- prqlc SQL ---\n{sql_p}")
                    continue
                sqlite_dual_passed += 1

            elif suite_kind == "dialect_matrix":
                prql = case["prql"]
                dialect = case["dialect"]
                seen_dialects.add(dialect)
                m_exp = case.get("moonprql_expect", "ok")
                p_exp = case.get("prqlc_expect", "ok")
                if m_exp not in ("ok", "err"):
                    failures.append(f"[{cid}] invalid moonprql_expect value: {m_exp!r}")
                    continue
                if p_exp not in ("ok", "err", "skip"):
                    failures.append(f"[{cid}] invalid prqlc_expect value: {p_exp!r}")
                    continue
                case_ok = True

                rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, prql, dialect, error_json=(m_exp != "ok"))
                if m_exp == "ok":
                    if rc_m != 0:
                        failures.append(f"[{cid}] moonprql expected ok on {dialect}, got rc={rc_m}: {err_m.strip()}")
                        case_ok = False
                    else:
                        for sub in case.get("moonprql_contains", []):
                            if sub not in sql_m:
                                failures.append(f"[{cid}] moonprql SQL on {dialect} missing {sub!r}:\n{sql_m}")
                                case_ok = False
                        for sub in case.get("moonprql_not_contains", []):
                            if sub in sql_m:
                                failures.append(f"[{cid}] moonprql SQL on {dialect} unexpectedly contains {sub!r}:\n{sql_m}")
                                case_ok = False
                else:
                    if rc_m != 1:
                        failures.append(f"[{cid}] moonprql expected compile error rc=1 on {dialect}, got rc={rc_m}")
                        case_ok = False
                    elif "moonprql_error_code" in case:
                        try:
                            diag = json.loads(err_m.strip().splitlines()[0])
                        except Exception as exc:
                            failures.append(f"[{cid}] moonprql did not emit valid JSON diagnostic on {dialect}: {exc}")
                            case_ok = False
                        else:
                            if diag.get("code") != case["moonprql_error_code"]:
                                failures.append(
                                    f"[{cid}] moonprql error code mismatch: got {diag.get('code')!r}, expected {case['moonprql_error_code']!r}"
                                )
                                case_ok = False

                if p_exp != "skip":
                    rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, dialect)
                    if p_exp == "ok":
                        if rc_p != 0:
                            failures.append(f"[{cid}] prqlc expected ok on {dialect}, got rc={rc_p}: {err_p.strip()}")
                            case_ok = False
                        else:
                            for sub in case.get("prqlc_contains", []):
                                if sub not in sql_p:
                                    failures.append(f"[{cid}] prqlc SQL on {dialect} missing {sub!r}:\n{sql_p}")
                                    case_ok = False
                    elif rc_p == 0:
                        failures.append(f"[{cid}] prqlc expected error on {dialect}, got rc=0")
                        case_ok = False

                if case_ok:
                    dialect_matrix_passed += 1

            elif suite_kind == "negative_and_guardrails":
                kind = case["kind"]
                dialect = case.get("dialect", "sql.sqlite")
                if kind == "shared_negative":
                    prql = case["prql"]
                    rc_m, _, err_m = compile_moonprql(moonprql_bin, prql, dialect, error_json=True)
                    rc_p, _, err_p = compile_prqlc(prqlc_bin, prql, dialect)
                    if rc_m != 1:
                        failures.append(f"[{cid}] moonprql expected compile diagnostic rc=1, got rc={rc_m}: {err_m.strip()}")
                        continue
                    try:
                        diag = json.loads(err_m.strip().splitlines()[0])
                    except Exception as exc:
                        failures.append(f"[{cid}] moonprql did not emit valid JSON diagnostic: {exc} ({err_m!r})")
                        continue
                    code = diag.get("code")
                    expected_code = case.get("expected_code")
                    if expected_code is not None and code != expected_code:
                        failures.append(f"[{cid}] moonprql error code mismatch: got {code!r}, expected {expected_code!r}")
                        continue
                    # The CLI also uses invalid_argument for usage errors.
                    is_usage_error = code == "invalid_argument" and (expected_code is None or not diag.get("span"))
                    if not code or is_usage_error:
                        failures.append(f"[{cid}] moonprql emitted non-compile error code: {diag}")
                        continue
                    if rc_p != 1 or not err_p.strip():
                        failures.append(f"[{cid}] prqlc expected compile diagnostic rc=1 with stderr, got rc={rc_p}: {err_p!r}")
                        continue
                    shared_negative_passed += 1

                elif kind == "moonprql_guardrail":
                    if case.get("generate") == "oversized_1mib_plus_1":
                        prql = "#" + ("a" * (1024 * 1024)) + "\nfrom employees\n"
                    else:
                        prql = case["prql"]
                    subcmd = case.get("subcommand", "compile")
                    rc_m, _, err_m = compile_moonprql(
                        moonprql_bin, prql, dialect, error_json=True, subcommand=subcmd
                    )
                    if rc_m != 1:
                        failures.append(f"[{cid}] expected guardrail rc=1, got rc={rc_m}")
                        continue
                    try:
                        diag = json.loads(err_m.strip().splitlines()[0])
                    except Exception as exc:
                        failures.append(f"[{cid}] guardrail did not emit valid JSON diagnostic: {exc} ({err_m!r})")
                        continue
                    if diag.get("code") != case["expected_code"]:
                        failures.append(
                            f"[{cid}] guardrail code mismatch: got {diag.get('code')!r}, expected {case['expected_code']!r}"
                        )
                        continue
                    guardrail_passed += 1
                    passed_guardrail_ids.add(cid)

                elif kind == "identifier_sqlite_safety":
                    try:
                        verify_identifier_sqlite_safety(moonprql_bin)
                    except Exception as exc:
                        failures.append(f"[{cid}] {exc}")
                        continue
                    guardrail_passed += 1
                    passed_guardrail_ids.add(cid)

                elif kind == "moonprql_sqlite_assert":
                    prql = case["prql"]
                    setup_sql = case.get("setup_sql", schema_sql)
                    rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, prql, "sql.sqlite")
                    if rc_m != 0:
                        failures.append(f"[{cid}] moonprql compile failed (rc={rc_m}): {err_m.strip()}")
                        continue
                    try:
                        cols_m, rows_m = execute_sqlite_bounded(setup_sql, sql_m, f"{cid}:moonprql")
                    except Exception as exc:
                        failures.append(f"[{cid}] moonprql SQLite exec failed: {exc}\nSQL:\n{sql_m}")
                        continue
                    if "expected_columns" in case and cols_m != case["expected_columns"]:
                        failures.append(
                            f"[{cid}] SQLite columns mismatch: got {cols_m!r}, expected {case['expected_columns']!r}\nSQL:\n{sql_m}"
                        )
                        continue
                    expected_rows = [tuple(r) for r in case["expected_rows"]]
                    ordered = bool(case.get("ordered", True))
                    if ordered:
                        row_ok = len(rows_m) == len(expected_rows) and all(
                            rows_equal(rm, re) for rm, re in zip(rows_m, expected_rows)
                        )
                    else:
                        row_ok = len(rows_m) == len(expected_rows) and (
                            match_unordered_rows(rows_m, expected_rows) is None
                        )
                    if not row_ok:
                        failures.append(
                            f"[{cid}] SQLite rows mismatch:\n  got={rows_m!r}\n  expected={expected_rows!r}\nSQL:\n{sql_m}"
                        )
                        continue
                    guardrail_passed += 1
                    passed_guardrail_ids.add(cid)

                else:
                    failures.append(f"[{cid}] unknown negative_and_guardrails kind: {kind!r}")
            else:
                failures.append(f"[{path.name}] unknown suite kind: {suite_kind!r}")

    # Mandatory suite, dialect, and guardrail coverage invariants (never allow silently skipped suites)
    missing_suites = [s for s in REQUIRED_SUITES if s not in seen_suites]
    if missing_suites:
        failures.append(f"missing required oracle suite kinds: {missing_suites}")
    missing_dialects = [d for d in REQUIRED_DIALECTS if d not in seen_dialects]
    if missing_dialects:
        failures.append(f"dialect matrix missing required SQL dialects: {missing_dialects}")
    missing_guardrails = [gid for gid in REQUIRED_GUARDRAIL_IDS if gid not in passed_guardrail_ids]
    if missing_guardrails:
        failures.append(f"required defensive guardrails did not pass: {missing_guardrails}")

    if sqlite_dual_passed < args.min_sqlite_dual:
        failures.append(
            f"SQLite dual-execution passed count ({sqlite_dual_passed}) < required minimum ({args.min_sqlite_dual})"
        )
    if dialect_matrix_passed < args.min_dialect_matrix:
        failures.append(
            f"13-dialect matrix passed count ({dialect_matrix_passed}) < required minimum ({args.min_dialect_matrix})"
        )
    if shared_negative_passed < args.min_shared_negatives:
        failures.append(
            f"shared negative passed count ({shared_negative_passed}) < required minimum ({args.min_shared_negatives})"
        )
    if guardrail_passed < args.min_guardrails:
        failures.append(
            f"MoonPRQL guardrail passed count ({guardrail_passed}) < required minimum ({args.min_guardrails})"
        )

    print("=== Oracle Differential Summary ===")
    print(f"  SQLite 3 dual-execution equivalence : {sqlite_dual_passed} passed (threshold >= {args.min_sqlite_dual})")
    print(f"  13-Dialect compile matrix           : {dialect_matrix_passed} passed (threshold >= {args.min_dialect_matrix})")
    print(f"  Shared compile-time negatives       : {shared_negative_passed} passed (threshold >= {args.min_shared_negatives})")
    print(f"  MoonPRQL defensive guardrails       : {guardrail_passed} passed (threshold >= {args.min_guardrails})")
    print(f"  Failures                            : {len(failures)}")

    if failures:
        print("\nFAILURES:", file=sys.stderr)
        for item in failures[:25]:
            print(f"  - {item}", file=sys.stderr)
        if len(failures) > 25:
            print(f"  ... and {len(failures) - 25} more failures", file=sys.stderr)
        return 1

    print("ALL ORACLE DIFFERENTIAL & SQLITE 3 EXECUTION TESTS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
