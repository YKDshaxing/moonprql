#!/usr/bin/env python3
"""Dual-oracle differential & bounded SQLite 3 execution equivalence suite for MoonPRQL vs prqlc 0.13.14."""

from __future__ import annotations

import argparse
from decimal import Decimal
import json
import os
import sqlite3
import sys
import tempfile
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import (  # noqa: E402
    ALLOWED_SKIP_REASONS,
    BASELINE_PATH,
    ORACLE_DIR,
    REPO_ROOT,
    compare_result_sets,
    compile_moonprql,
    compile_prqlc,
    load_baseline,
    match_unordered_rows,
    normalize_expected_value,
    normalize_rows,
    resolve_moonprql,
    resolve_prqlc,
    rows_equal,
    validate_numeric_spec,
    values_equal,
    verify_prqlc_version,
)

SCHEMA_SQL_PATH = REPO_ROOT / "testdata" / "sqlite_datasets" / "schema.sql"

SQLITE_PROGRESS_INTERVAL = 1_000
DEFAULT_SQLITE_MAX_VM_STEPS = 500_000
RECURSIVE_SQLITE_MAX_VM_STEPS = 200_000
DEFAULT_SQLITE_MAX_ROWS = 1_000


def parse_sqlite_version(ver: str) -> tuple[int, ...]:
    return tuple(int(part) for part in ver.split(".")[:3])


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
        return cols, normalize_rows(rows)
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


def load_oracle_files(
    oracle_dir: Path,
    required_files: tuple[str, ...],
    *,
    require_standard_files: bool = True,
) -> list[tuple[Path, dict[str, Any]]]:
    files = sorted(oracle_dir.glob("*.json"))
    if not files:
        raise FileNotFoundError(f"No oracle JSON files found in {oracle_dir}")
    if require_standard_files:
        present = {f.name for f in files}
        missing = [name for name in required_files if name not in present]
        if missing:
            raise RuntimeError(f"Missing required oracle suite files in {oracle_dir}: {missing}")
    loaded: list[tuple[Path, dict[str, Any]]] = []
    for path in files:
        doc = json.loads(path.read_text(encoding="utf-8"))
        if not isinstance(doc, dict):
            raise RuntimeError(f"Oracle suite {path.name} root must be a JSON object")
        if doc.get("suite") == "live_engines":
            # Handled by scripts/oracle_engines.py
            continue
        cases = doc.get("cases")
        if not isinstance(cases, list) or not cases:
            raise RuntimeError(f"Oracle suite {path.name} must define a non-empty `cases` list")
        loaded.append((path, doc))
    return loaded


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


def validate_skip_reason(case: dict[str, Any], allowed_reasons: tuple[str, ...]) -> str | None:
    if case.get("prqlc_expect") != "skip":
        return None
    reason = case.get("skip_reason")
    if not isinstance(reason, str) or reason not in allowed_reasons:
        return (
            f"[{case.get('id', '?')}] prqlc_expect='skip' requires valid `skip_reason` in "
            f"{list(allowed_reasons)}, got {reason!r}"
        )
    return None


def run_self_test() -> int:
    """Negative/fault-injection self-tests verifying comparator strictness and gate enforcement."""
    # 1. Strict numeric mode rejects int vs float and bool vs int
    assert values_equal(1, 1, numeric_mode="strict")
    assert not values_equal(1, 1.0, numeric_mode="strict"), "strict mode MUST reject int == float"
    assert not values_equal(True, 1, numeric_mode="strict"), "strict mode MUST reject bool == int"
    assert not values_equal(False, 0, numeric_mode="compatible"), "compatible mode MUST still reject bool == int"
    assert values_equal(1, 1.0, numeric_mode="compatible"), "compatible mode should allow int == float"
    assert values_equal(1, Decimal("1"), numeric_mode="compatible")
    assert not values_equal(1, Decimal("1"), numeric_mode="strict"), "strict mode MUST reject int == Decimal"
    assert not values_equal(float("nan"), float("nan"), numeric_mode="compatible")
    assert not values_equal(float("inf"), float("inf"), numeric_mode="compatible")
    assert not values_equal(Decimal("NaN"), Decimal("NaN"), numeric_mode="compatible")
    # Large integer precision preserved without float64 rounding
    assert not values_equal(9007199254740993, 9007199254740992, numeric_mode="compatible")
    assert not values_equal(9007199254740993, float(9007199254740992), numeric_mode="compatible")
    # Strict Decimal exactness vs float tolerance and Decimal-vs-float rejection (ordered, unordered, nested)
    d_a = Decimal("1.0")
    d_b = Decimal("1.0000000001")
    assert not values_equal(d_a, d_b, numeric_mode="strict"), "strict mode MUST compare Decimal exactly"
    assert values_equal(d_a, d_b, numeric_mode="compatible"), "compatible mode allows 1e-10 Decimal tolerance"
    assert values_equal(1.0, 1.0 + 1e-10, numeric_mode="strict"), "strict mode preserves 1e-9 float tolerance"
    assert not values_equal(d_a, 1.0, numeric_mode="strict"), "strict mode MUST reject Decimal == float"
    assert values_equal(d_a, 1.0, numeric_mode="compatible"), "compatible mode allows Decimal == float"
    for ordered in (True, False):
        assert (
            compare_result_sets("st_dec_strict", ["v"], [(d_a,)], ["v"], [(d_b,)], ordered, True, numeric_mode="strict")
            is not None
        )
        assert (
            compare_result_sets(
                "st_dec_compat", ["v"], [(d_a,)], ["v"], [(d_b,)], ordered, True, numeric_mode="compatible"
            )
            is None
        )
        assert (
            compare_result_sets(
                "st_dec_nested_dict",
                ["m"],
                [({"k": (d_a,)},)],
                ["m"],
                [({"k": (d_b,)},)],
                ordered,
                True,
                numeric_mode="strict",
            )
            is not None
        )
        assert (
            compare_result_sets(
                "st_dec_flt_strict",
                ["m"],
                [({"k": (d_a,)},)],
                ["m"],
                [({"k": (1.0,)},)],
                ordered,
                True,
                numeric_mode="strict",
            )
            is not None
        )
        assert (
            compare_result_sets(
                "st_flt_tol_strict",
                ["m"],
                [({"k": (1.0,)},)],
                ["m"],
                [({"k": (1.0 + 1e-10,)},)],
                ordered,
                True,
                numeric_mode="strict",
            )
            is None
        )

    # 2. Unordered matching must reassign exact warm-start matches when needed for tolerance pairing
    rm = [(0.0,), (7.5e-10,)]
    rp = [(0.0,), (-7.5e-10,)]
    assert match_unordered_rows(rm, rp, numeric_mode="strict") is None
    # Mismatch in strict mode when int vs float differs
    diff = compare_result_sets("st_type", ["a"], [(1,)], ["a"], [(1.0,)], True, True, numeric_mode="strict")
    assert diff is not None and "numeric=strict" in diff
    # Structured mapping values MUST NOT treat bool == int (ordered AND unordered!)
    assert not values_equal({"flag": True}, {"flag": 1}, numeric_mode="strict")
    assert not values_equal({"flag": True}, {"flag": 1}, numeric_mode="compatible")
    assert not values_equal({True: "x"}, {1: "x"}, numeric_mode="strict")
    assert values_equal({"flag": True, "n": 1}, {"n": 1, "flag": True}, numeric_mode="strict")
    assert compare_result_sets("st_map_ord", ["m"], [({"flag": True},)], ["m"], [({"flag": 1},)], True, True) is not None
    assert compare_result_sets("st_map_unord", ["m"], [({"flag": True},)], ["m"], [({"flag": 1},)], False, True) is not None
    assert compare_result_sets("st_map_ok", ["m"], [({"flag": True},)], ["m"], [({"flag": True},)], False, True) is None
    # Tolerant dict key matching MUST be independent of right-hand dict insertion order (ordered AND unordered!)
    d_lhs = {0.0: "a", 7.5e-10: "b"}
    d_rhs_1 = {0.0: "b", -7.5e-10: "a"}
    d_rhs_2 = {-7.5e-10: "a", 0.0: "b"}
    assert values_equal(d_lhs, d_rhs_1, numeric_mode="strict")
    assert values_equal(d_lhs, d_rhs_2, numeric_mode="strict")
    assert compare_result_sets("st_map_tol_ord1", ["m"], [(d_lhs,)], ["m"], [(d_rhs_1,)], True, True) is None
    assert compare_result_sets("st_map_tol_ord2", ["m"], [(d_lhs,)], ["m"], [(d_rhs_2,)], True, True) is None
    assert compare_result_sets("st_map_tol_unord1", ["m"], [(d_lhs,)], ["m"], [(d_rhs_1,)], False, True) is None
    assert compare_result_sets("st_map_tol_unord2", ["m"], [(d_lhs,)], ["m"], [(d_rhs_2,)], False, True) is None
    # Missing reason for numeric=compatible must fail validation
    try:
        validate_numeric_spec({"id": "bad_compat", "numeric": "compatible"})
        raise AssertionError("expected ValueError when numeric='compatible' lacks reason")
    except ValueError:
        pass
    assert validate_numeric_spec({"id": "ok_compat", "numeric": "compatible", "reason": "documented"}) == "compatible"

    # 3. skip_reason gate rejects missing or invalid skip_reason
    err_missing = validate_skip_reason({"id": "s1", "prqlc_expect": "skip"}, ALLOWED_SKIP_REASONS)
    assert err_missing is not None
    err_bad = validate_skip_reason(
        {"id": "s2", "prqlc_expect": "skip", "skip_reason": "arbitrary"}, ALLOWED_SKIP_REASONS
    )
    assert err_bad is not None
    assert (
        validate_skip_reason(
            {"id": "s3", "prqlc_expect": "skip", "skip_reason": "moonprql_stricter_reject"},
            ALLOWED_SKIP_REASONS,
        )
        is None
    )

    # 4. Bounded SQLite execution catches VM budget exhaustion & max-row overflow
    try:
        execute_sqlite_bounded(
            "",
            "WITH RECURSIVE c(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM c WHERE n < 100000) SELECT n FROM c",
            "st_rows",
            max_rows=50,
        )
        raise AssertionError("expected max_rows overflow failure")
    except RuntimeError as exc:
        assert "max row limit" in str(exc)

    # 5. Baseline JSON integrity: every required guardrail ID in baseline exists in 05_negative_and_guardrails.json
    baseline = load_baseline(BASELINE_PATH)
    oracle_cfg = baseline["oracle"]
    neg_doc = json.loads((ORACLE_DIR / "05_negative_and_guardrails.json").read_text(encoding="utf-8"))
    neg_ids = {c["id"] for c in neg_doc["cases"] if c["kind"] != "shared_negative"}
    missing_base = [gid for gid in oracle_cfg["required_guardrail_ids"] if gid not in neg_ids]
    assert not missing_base, f"Baseline references non-existent guardrail IDs: {missing_base}"
    # Every skip in 04_dialects_matrix.json has a valid skip_reason
    dia_doc = json.loads((ORACLE_DIR / "04_dialects_matrix.json").read_text(encoding="utf-8"))
    allowed = tuple(oracle_cfg["allowed_skip_reasons"])
    for c in dia_doc["cases"]:
        serr = validate_skip_reason(c, allowed)
        assert serr is None, serr

    # 6. Isolated temp-dir check: missing required oracle file must fail loader
    with tempfile.TemporaryDirectory(prefix="moonprql_oracle_st_") as td:
        td_p = Path(td)
        (td_p / "01_sqlite_core.json").write_text('{"suite":"sqlite_dual_execution","cases":[{"id":"x"}]}', encoding="utf-8")
        try:
            load_oracle_files(td_p, tuple(oracle_cfg["required_oracle_files"]), require_standard_files=True)
            raise AssertionError("expected missing required oracle files error")
        except RuntimeError as exc:
            assert "Missing required oracle suite files" in str(exc)

    print("ALL ORACLE_DIFF SELF-TESTS PASSED (6 fault-injection & strictness checks)!")
    return 0


def run_sqlite_dual_case(
    cid: str,
    case: dict[str, Any],
    moonprql_bin: Path,
    prqlc_bin: Path,
    schema_sql: str,
) -> str | None:
    prql = case["prql"]
    ordered = bool(case["ordered"])
    check_names = bool(case.get("check_column_names", True))
    is_recursive = bool(case.get("recursive", False))
    expected_sqlite_error = case.get("expected_sqlite_error")
    try:
        numeric_mode = validate_numeric_spec(case)
    except ValueError as exc:
        return f"[{cid}] {exc}"

    rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, prql, "sql.sqlite")
    if rc_m != 0:
        return f"[{cid}] moonprql compile failed (rc={rc_m}): {err_m.strip()}"
    rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, "sql.sqlite")
    if rc_p != 0:
        return f"[{cid}] prqlc compile failed (rc={rc_p}): {err_p.strip()}"

    if expected_sqlite_error is not None:
        err_m_raw: str | None = None
        err_p_raw: str | None = None
        try:
            _, rows_m = execute_sqlite_bounded(
                schema_sql, sql_m, f"{cid}:moonprql", is_recursive=is_recursive
            )
            return (
                f"[{cid}] moonprql expected SQLite runtime error {expected_sqlite_error!r}, "
                f"but succeeded with {len(rows_m)} row(s)\nSQL:\n{sql_m}"
            )
        except SqliteRuntimeError as exc:
            err_m_raw = exc.raw_error
        except Exception as exc:
            return (
                f"[{cid}] moonprql raised non-runtime exception instead of "
                f"{expected_sqlite_error!r}: {exc}\nSQL:\n{sql_m}"
            )
        try:
            _, rows_p = execute_sqlite_bounded(
                schema_sql, sql_p, f"{cid}:prqlc", is_recursive=is_recursive
            )
            return (
                f"[{cid}] prqlc expected SQLite runtime error {expected_sqlite_error!r}, "
                f"but succeeded with {len(rows_p)} row(s)\nSQL:\n{sql_p}"
            )
        except SqliteRuntimeError as exc:
            err_p_raw = exc.raw_error
        except Exception as exc:
            return (
                f"[{cid}] prqlc raised non-runtime exception instead of "
                f"{expected_sqlite_error!r}: {exc}\nSQL:\n{sql_p}"
            )
        if not matches_expected_sqlite_error(expected_sqlite_error, err_m_raw):
            return (
                f"[{cid}] moonprql SQLite error {err_m_raw!r} did not match expected class "
                f"{expected_sqlite_error!r}\nSQL:\n{sql_m}"
            )
        if not matches_expected_sqlite_error(expected_sqlite_error, err_p_raw):
            return (
                f"[{cid}] prqlc SQLite error {err_p_raw!r} did not match expected class "
                f"{expected_sqlite_error!r}\nSQL:\n{sql_p}"
            )
        return None

    try:
        cols_m, rows_m = execute_sqlite_bounded(
            schema_sql, sql_m, f"{cid}:moonprql", is_recursive=is_recursive
        )
    except Exception as exc:
        return f"[{cid}] moonprql SQLite exec failed: {exc}\nSQL:\n{sql_m}"
    try:
        cols_p, rows_p = execute_sqlite_bounded(
            schema_sql, sql_p, f"{cid}:prqlc", is_recursive=is_recursive
        )
    except Exception as exc:
        return f"[{cid}] prqlc SQLite exec failed: {exc}\nSQL:\n{sql_p}"

    diff = compare_result_sets(
        cid, cols_m, rows_m, cols_p, rows_p, ordered, check_names, numeric_mode=numeric_mode
    )
    if diff is not None:
        return (
            f"[{cid}] SQLite result mismatch: {diff}\n"
            f"--- moonprql SQL ---\n{sql_m}\n--- prqlc SQL ---\n{sql_p}"
        )
    return None


def main() -> int:
    baseline = load_baseline(BASELINE_PATH)
    oracle_cfg = baseline["oracle"]

    parser = argparse.ArgumentParser(
        description="Run MoonPRQL vs prqlc 0.13.14 dual-oracle & SQLite 3 test suite."
    )
    parser.add_argument("--moonprql", default=None, help="Path to release moonprql CLI binary.")
    parser.add_argument("--prqlc", default=None, help="Path to official prqlc 0.13.14 binary.")
    parser.add_argument("--oracle-dir", type=Path, default=ORACLE_DIR)
    parser.add_argument("--schema", type=Path, default=SCHEMA_SQL_PATH)
    parser.add_argument("--baseline", type=Path, default=BASELINE_PATH)
    parser.add_argument("--min-sqlite-dual", type=int, default=None)
    parser.add_argument("--min-sqlite-math", type=int, default=None)
    parser.add_argument("--min-dialect-matrix", type=int, default=None)
    parser.add_argument("--min-shared-negatives", type=int, default=None)
    parser.add_argument("--min-guardrails", type=int, default=None)
    parser.add_argument(
        "--require-sqlite-math",
        action="store_true",
        help="Fail hard if SQLite lacks -DSQLITE_ENABLE_MATH_FUNCTIONS or math suite falls below threshold.",
    )
    parser.add_argument("--json-report", type=Path, default=None, help="Optional JSON evidence output path.")
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run negative/fault-injection self-tests on comparator and gate logic, then exit.",
    )
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    if args.baseline != BASELINE_PATH:
        baseline = load_baseline(args.baseline)
        oracle_cfg = baseline["oracle"]

    min_sqlite_dual = (
        args.min_sqlite_dual if args.min_sqlite_dual is not None else int(oracle_cfg["min_sqlite_dual"])
    )
    min_sqlite_math = (
        args.min_sqlite_math if args.min_sqlite_math is not None else int(oracle_cfg["min_sqlite_math"])
    )
    min_dialect_matrix = (
        args.min_dialect_matrix
        if args.min_dialect_matrix is not None
        else int(oracle_cfg["min_dialect_matrix"])
    )
    min_shared_negatives = (
        args.min_shared_negatives
        if args.min_shared_negatives is not None
        else int(oracle_cfg["min_shared_negatives"])
    )
    min_guardrails = (
        args.min_guardrails if args.min_guardrails is not None else int(oracle_cfg["min_guardrails"])
    )
    required_oracle_files = tuple(oracle_cfg["required_oracle_files"])
    required_suites = tuple(oracle_cfg["required_suites"])
    required_dialects = tuple(oracle_cfg["required_dialects"])
    required_guardrail_ids = tuple(oracle_cfg["required_guardrail_ids"])
    allowed_skip_reasons = tuple(oracle_cfg["allowed_skip_reasons"])

    try:
        prqlc_bin = resolve_prqlc(args.prqlc)
        prqlc_ver = verify_prqlc_version(prqlc_bin)
    except (OSError, RuntimeError) as exc:
        parser.error(str(exc))
    moonprql_bin = resolve_moonprql(args.moonprql)
    sqlite_ver = sqlite3.sqlite_version
    sqlite_ver_tuple = parse_sqlite_version(sqlite_ver)
    if sqlite_ver_tuple < (3, 39, 0):
        raise RuntimeError(
            f"SQLite >= 3.39.0 required for RIGHT/FULL JOIN oracle cases, found {sqlite_ver}"
        )

    schema_sql = args.schema.read_text(encoding="utf-8")
    suite_files = load_oracle_files(args.oracle_dir, required_oracle_files, require_standard_files=True)

    seen_ids: set[str] = set()
    seen_suites: set[str] = set()
    seen_dialects: set[str] = set()
    passed_guardrail_ids: set[str] = set()
    sqlite_dual_passed = 0
    sqlite_math_passed = 0
    sqlite_math_skipped = 0
    dialect_matrix_passed = 0
    dialect_skip_reasons: dict[str, int] = {}
    shared_negative_passed = 0
    guardrail_passed = 0
    failures: list[str] = []

    sqlite_math_available = probe_sqlite_math_functions()
    print(
        f"Oracle binaries: moonprql={moonprql_bin} | prqlc={prqlc_ver} ({prqlc_bin}) | "
        f"sqlite3={sqlite_ver} (math_funcs={'yes' if sqlite_math_available else 'no'})"
    )
    if args.require_sqlite_math and not sqlite_math_available:
        failures.append(
            "SQLite math extension functions (`FLOOR`/`SQRT`/`PI`) are NOT available in this "
            f"SQLite build ({sqlite_ver}), but `--require-sqlite-math` was requested."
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
                err = run_sqlite_dual_case(cid, case, moonprql_bin, prqlc_bin, schema_sql)
                if err is not None:
                    failures.append(err)
                else:
                    sqlite_dual_passed += 1

            elif suite_kind == "sqlite_math_execution":
                if not sqlite_math_available:
                    sqlite_math_skipped += 1
                    continue
                err = run_sqlite_dual_case(cid, case, moonprql_bin, prqlc_bin, schema_sql)
                if err is not None:
                    failures.append(err)
                else:
                    sqlite_math_passed += 1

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
                skip_err = validate_skip_reason(case, allowed_skip_reasons)
                if skip_err is not None:
                    failures.append(skip_err)
                    continue
                if p_exp == "skip":
                    sr = case["skip_reason"]
                    dialect_skip_reasons[sr] = dialect_skip_reasons.get(sr, 0) + 1

                case_ok = True
                rc_m, sql_m, err_m = compile_moonprql(
                    moonprql_bin, prql, dialect, error_json=(m_exp != "ok")
                )
                if m_exp == "ok":
                    if rc_m != 0:
                        failures.append(
                            f"[{cid}] moonprql expected ok on {dialect}, got rc={rc_m}: {err_m.strip()}"
                        )
                        case_ok = False
                    else:
                        for sub in case.get("moonprql_contains", []):
                            if sub not in sql_m:
                                failures.append(
                                    f"[{cid}] moonprql SQL on {dialect} missing {sub!r}:\n{sql_m}"
                                )
                                case_ok = False
                        for sub in case.get("moonprql_not_contains", []):
                            if sub in sql_m:
                                failures.append(
                                    f"[{cid}] moonprql SQL on {dialect} unexpectedly contains {sub!r}:\n{sql_m}"
                                )
                                case_ok = False
                else:
                    if rc_m != 1:
                        failures.append(
                            f"[{cid}] moonprql expected compile error rc=1 on {dialect}, got rc={rc_m}"
                        )
                        case_ok = False
                    elif "moonprql_error_code" in case:
                        try:
                            diag = json.loads(err_m.strip().splitlines()[0])
                        except Exception as exc:
                            failures.append(
                                f"[{cid}] moonprql did not emit valid JSON diagnostic on {dialect}: {exc}"
                            )
                            case_ok = False
                        else:
                            if diag.get("code") != case["moonprql_error_code"]:
                                failures.append(
                                    f"[{cid}] moonprql error code mismatch: got {diag.get('code')!r}, "
                                    f"expected {case['moonprql_error_code']!r}"
                                )
                                case_ok = False

                if p_exp != "skip":
                    rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, dialect)
                    if p_exp == "ok":
                        if rc_p != 0:
                            failures.append(
                                f"[{cid}] prqlc expected ok on {dialect}, got rc={rc_p}: {err_p.strip()}"
                            )
                            case_ok = False
                        else:
                            for sub in case.get("prqlc_contains", []):
                                if sub not in sql_p:
                                    failures.append(
                                        f"[{cid}] prqlc SQL on {dialect} missing {sub!r}:\n{sql_p}"
                                    )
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
                        failures.append(
                            f"[{cid}] moonprql expected compile diagnostic rc=1, got rc={rc_m}: {err_m.strip()}"
                        )
                        continue
                    try:
                        diag = json.loads(err_m.strip().splitlines()[0])
                    except Exception as exc:
                        failures.append(
                            f"[{cid}] moonprql did not emit valid JSON diagnostic: {exc} ({err_m!r})"
                        )
                        continue
                    code = diag.get("code")
                    expected_code = case.get("expected_code")
                    if expected_code is not None and code != expected_code:
                        failures.append(
                            f"[{cid}] moonprql error code mismatch: got {code!r}, expected {expected_code!r}"
                        )
                        continue
                    is_usage_error = code == "invalid_argument" and (
                        expected_code is None or not diag.get("span")
                    )
                    if not code or is_usage_error:
                        failures.append(f"[{cid}] moonprql emitted non-compile error code: {diag}")
                        continue
                    if rc_p != 1 or not err_p.strip():
                        failures.append(
                            f"[{cid}] prqlc expected compile diagnostic rc=1 with stderr, got rc={rc_p}: {err_p!r}"
                        )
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
                        failures.append(
                            f"[{cid}] guardrail did not emit valid JSON diagnostic: {exc} ({err_m!r})"
                        )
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
                    try:
                        numeric_mode = validate_numeric_spec(case)
                    except ValueError as exc:
                        failures.append(f"[{cid}] {exc}")
                        continue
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
                            f"[{cid}] SQLite columns mismatch: got {cols_m!r}, "
                            f"expected {case['expected_columns']!r}\nSQL:\n{sql_m}"
                        )
                        continue
                    expected_rows = [
                        tuple(normalize_expected_value(v) for v in r) for r in case["expected_rows"]
                    ]
                    ordered = bool(case.get("ordered", True))
                    if ordered:
                        row_ok = len(rows_m) == len(expected_rows) and all(
                            rows_equal(rm, re, numeric_mode=numeric_mode)
                            for rm, re in zip(rows_m, expected_rows)
                        )
                    else:
                        row_ok = len(rows_m) == len(expected_rows) and (
                            match_unordered_rows(rows_m, expected_rows, numeric_mode=numeric_mode) is None
                        )
                    if not row_ok:
                        failures.append(
                            f"[{cid}] SQLite rows mismatch:\n  got={rows_m!r}\n"
                            f"  expected={expected_rows!r}\nSQL:\n{sql_m}"
                        )
                        continue
                    guardrail_passed += 1
                    passed_guardrail_ids.add(cid)

                else:
                    failures.append(f"[{cid}] unknown negative_and_guardrails kind: {kind!r}")
            else:
                failures.append(f"[{path.name}] unknown suite kind: {suite_kind!r}")

    missing_suites = [s for s in required_suites if s not in seen_suites]
    if missing_suites:
        failures.append(f"missing required oracle suite kinds: {missing_suites}")
    missing_dialects = [d for d in required_dialects if d not in seen_dialects]
    if missing_dialects:
        failures.append(f"dialect matrix missing required SQL dialects: {missing_dialects}")
    missing_guardrails = [gid for gid in required_guardrail_ids if gid not in passed_guardrail_ids]
    if missing_guardrails:
        failures.append(f"required defensive guardrails did not pass: {missing_guardrails}")

    if sqlite_dual_passed < min_sqlite_dual:
        failures.append(
            f"SQLite dual-execution passed count ({sqlite_dual_passed}) < required minimum ({min_sqlite_dual})"
        )
    if (sqlite_math_available or args.require_sqlite_math) and sqlite_math_passed < min_sqlite_math:
        failures.append(
            f"SQLite math-extension passed count ({sqlite_math_passed}) < required minimum ({min_sqlite_math})"
        )
    if dialect_matrix_passed < min_dialect_matrix:
        failures.append(
            f"13-dialect matrix passed count ({dialect_matrix_passed}) < required minimum ({min_dialect_matrix})"
        )
    if shared_negative_passed < min_shared_negatives:
        failures.append(
            f"shared negative passed count ({shared_negative_passed}) < required minimum ({min_shared_negatives})"
        )
    if guardrail_passed < min_guardrails:
        failures.append(
            f"MoonPRQL guardrail passed count ({guardrail_passed}) < required minimum ({min_guardrails})"
        )

    math_status = (
        f"{sqlite_math_passed} passed (threshold >= {min_sqlite_math})"
        if sqlite_math_available
        else f"SKIPPED ({sqlite_math_skipped} cases; sqlite_math=no)"
    )
    print("=== Oracle Differential Summary ===")
    print(f"  SQLite 3 dual-execution equivalence : {sqlite_dual_passed} passed (threshold >= {min_sqlite_dual})")
    print(f"  SQLite 3 math extension equivalence : {math_status}")
    print(
        f"  13-Dialect compile matrix           : {dialect_matrix_passed} passed "
        f"(threshold >= {min_dialect_matrix}, skips={dialect_skip_reasons})"
    )
    print(f"  Shared compile-time negatives       : {shared_negative_passed} passed (threshold >= {min_shared_negatives})")
    print(f"  MoonPRQL defensive guardrails       : {guardrail_passed} passed (threshold >= {min_guardrails})")
    print(f"  Failures                            : {len(failures)}")

    report = {
        "kind": "oracle_diff_report",
        "ok": len(failures) == 0,
        "sqlite_version": sqlite_ver,
        "sqlite_math_available": sqlite_math_available,
        "prqlc_version": prqlc_ver,
        "counts": {
            "sqlite_dual_passed": sqlite_dual_passed,
            "sqlite_math_passed": sqlite_math_passed,
            "sqlite_math_skipped": sqlite_math_skipped,
            "dialect_matrix_passed": dialect_matrix_passed,
            "shared_negative_passed": shared_negative_passed,
            "guardrail_passed": guardrail_passed,
            "total_passed": (
                sqlite_dual_passed
                + sqlite_math_passed
                + dialect_matrix_passed
                + shared_negative_passed
                + guardrail_passed
            ),
        },
        "dialect_skip_reasons": dialect_skip_reasons,
        "thresholds": {
            "min_sqlite_dual": min_sqlite_dual,
            "min_sqlite_math": min_sqlite_math,
            "min_dialect_matrix": min_dialect_matrix,
            "min_shared_negatives": min_shared_negatives,
            "min_guardrails": min_guardrails,
        },
        "failures": failures,
    }
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))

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
