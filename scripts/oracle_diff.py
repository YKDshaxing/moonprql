#!/usr/bin/env python3
"""Dual-oracle differential & bounded SQLite 3 execution equivalence suite for MoonPRQL vs prqlc 0.13.14."""

from __future__ import annotations

import argparse
import copy
from decimal import Decimal
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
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
    run_compiler,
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


# --- Release Gate 1: Oracle contract migration, strict guardrail kinds & integrity gates ---

MIGRATION_MANIFEST_PATH = REPO_ROOT / "testdata" / "rg1-contract-migration.json"

OPEN_OVERWRITE_DIAG_KIND = "open_overwrite_diagnostic_guardrail"
DOCUMENTED_DIVERGENCE_KIND = "documented_divergence"

ALL_NEG_GUARDRAIL_KINDS = (
    "shared_negative",
    "moonprql_guardrail",
    "identifier_sqlite_safety",
    "moonprql_sqlite_assert",
    OPEN_OVERWRITE_DIAG_KIND,
    DOCUMENTED_DIVERGENCE_KIND,
)

ORIGINAL_48_GUARDRAIL_IDS = (
    "guard_011_moonprql_strict_duplicate_column",
    "guard_012_moonprql_cli_input_too_large",
    "guard_013_moonprql_direct_recursion_detected",
    "guard_014_moonprql_mutual_recursion_detected",
    "guard_015_moonprql_expansion_steps_exceeded",
    "guard_016_moonprql_parse_depth_exceeded",
    "guard_017_moonprql_invalid_cast_type_injection_blocked",
    "guard_018_moonprql_identifier_sqlite_safety",
    "guard_051_moonprql_import_self_cycle",
    "guard_052_moonprql_import_mutual_cycle",
    "guard_053_moonprql_type_self_cycle",
    "guard_054_moonprql_type_mutual_cycle",
    "guard_055_moonprql_import_wildcard_rejected",
    "guard_056_moonprql_let_then_duplicate_import",
    "guard_057_moonprql_double_wildcard_partitioned_take",
    "guard_070_moonprql_b1_open_win_excl_append",
    "guard_071_moonprql_b1_open_ptake_right_append",
    "guard_072_moonprql_b1_open_ptake_remove_generic",
    "guard_073_moonprql_b1_open_ptake_intersect_right_postgres",
    "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col",
    "guard_075_moonprql_b2_sqlite_scalar_shadow_unreferenced_col",
    "guard_076_moonprql_case_c3_sqlite_open_post_window_filter",
    "guard_077_moonprql_b2_sqlite_sales_amount_shadow_window",
    "guard_078_moonprql_case_c_sqlite_g6_open_group_overwrite",
    "guard_079_moonprql_case_c_sqlite_g7_open_group_overwrite_take1",
    "guard_080_moonprql_case_c_sqlite_g7_closed_no_panic",
    "guard_087_moonprql_b2r1_sqlite_base_expr_cols_window_filter",
    "guard_088_moonprql_b2r1_sqlite_base_expr_cols_ptake",
    "guard_089_moonprql_case_c_sqlite_open_group_take1",
    "guard_090_moonprql_case_c_sqlite_open_group_take1_derive_filter",
    "guard_091_moonprql_case_c_sqlite_open_win_filter_excl",
    "guard_092_moonprql_case_c_sqlite_open_win_filter_rederive",
    "guard_096_moonprql_invalid_calendar_leap_year",
    "guard_097_moonprql_invalid_fractional_time_no_seconds",
    "guard_098_moonprql_invalid_tz_offset_25h",
    "guard_099_moonprql_sqlite_offset_15h_rejected",
    "guard_100_moonprql_read_csv_empty_path_rejected",
    "guard_101_moonprql_oracle_rank_time_validate_only_rejected",
    "guard_102_moonprql_sqlite_rank_tz_15h_validate_only_rejected",
    "guard_103_moonprql_read_csv_cyclic_var_recursion_detected",
    "guard_104_moonprql_flat_binary_chain_parse_depth_exceeded",
    "guard_105_moonprql_right_assoc_pow_chain_parse_depth_exceeded",
    "guard_106_moonprql_oracle_year_zero_date_rejected",
    "guard_107_moonprql_oracle_tz_2359_rejected",
    "guard_107b_moonprql_oracle_tz_neg_1300_rejected",
    "guard_107c_moonprql_oracle_tz_pos_1401_rejected",
    "guard_108_moonprql_oracle_fractional_10_digits_rejected",
    "guard_109_moonprql_oracle_interval_over_9_digits_rejected",
)

FROZEN_BASELINE_ORACLE_FILES = (
    "01_sqlite_core.json",
    "02_sqlite_join_agg.json",
    "03_sqlite_window_set_loop.json",
    "04_dialects_matrix.json",
    "05_negative_and_guardrails.json",
    "07_sqlite_math.json",
)
FROZEN_BASELINE_SUITES = ("sqlite_dual_execution", "dialect_matrix", "negative_and_guardrails")
FROZEN_BASELINE_DIALECTS = (
    "sql.generic", "sql.sqlite", "sql.postgres", "sql.mysql", "sql.duckdb", "sql.clickhouse",
    "sql.bigquery", "sql.ansi", "sql.mssql", "sql.snowflake", "sql.redshift", "sql.glaredb", "sql.oracle",
)

# Non-weakening floors: historical acceptance floors plus Release Gate 1 strengthened guardrail floor.
NON_WEAKENING_MIN_FLOORS = {
    "min_sqlite_dual": 328,
    "min_sqlite_math": 20,
    "min_dialect_matrix": 107,
    "min_shared_negatives": 63,
    "min_guardrails": 50,
    "min_duckdb_live": 60,
    "min_duckdb_dual": 52,
    "min_postgres_live": 60,
    "min_postgres_dual": 52,
}

RG1_SELF_TEST_RESULTS: list[dict[str, Any]] = []


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str | None:
    try:
        return sha256_bytes(path.read_bytes())
    except OSError:
        return None


def compile_moonprql_custom(
    moonprql_bin: Path,
    source: str,
    dialect: str,
    *,
    schema_json: dict[str, Any] | None = None,
    error_json: bool = False,
    strict_open_outputs: bool = False,
    subcommand: str = "compile",
) -> tuple[int, str, str]:
    cmd = [str(moonprql_bin), subcommand]
    if subcommand == "compile":
        cmd.extend(["--no-signature", "-t", dialect])
    if error_json:
        cmd.extend(["--error-format", "json"])
    if schema_json is not None:
        cmd.extend(["--schema-json", json.dumps(schema_json, ensure_ascii=False)])
    if strict_open_outputs:
        cmd.append("--strict-open-outputs")
    return run_compiler(cmd, source.encode("utf-8"))


def expected_rows_tuples(rows: list[list[Any]]) -> list[tuple[Any, ...]]:
    return [tuple(normalize_expected_value(v) for v in r) for r in rows]


def validate_baseline_integrity(oracle_cfg: dict[str, Any]) -> list[str]:
    errs: list[str] = []
    if not isinstance(oracle_cfg, dict):
        return ["oracle baseline section must be an object"]
    for key, floor in NON_WEAKENING_MIN_FLOORS.items():
        val = oracle_cfg.get(key)
        if type(val) is not int or val < floor:
            errs.append(f"baseline {key}={val!r} is below non-weakening floor {floor}")
    rg_ids = oracle_cfg.get("required_guardrail_ids")
    if not isinstance(rg_ids, list) or not all(isinstance(x, str) for x in rg_ids):
        errs.append("baseline required_guardrail_ids must be a list of strings")
    else:
        if len(rg_ids) != len(set(rg_ids)):
            errs.append("baseline required_guardrail_ids contains duplicate IDs")
        missing_orig = [gid for gid in ORIGINAL_48_GUARDRAIL_IDS if gid not in rg_ids]
        if missing_orig:
            errs.append(f"baseline removed original required guardrail IDs: {missing_orig}")
        if len(rg_ids) < 50:
            errs.append(f"baseline required_guardrail_ids count ({len(rg_ids)}) < 50")
    for field, frozen in (
        ("required_oracle_files", FROZEN_BASELINE_ORACLE_FILES),
        ("required_suites", FROZEN_BASELINE_SUITES),
        ("required_dialects", FROZEN_BASELINE_DIALECTS),
    ):
        cur = oracle_cfg.get(field)
        if not isinstance(cur, list) or any(x not in cur for x in frozen):
            errs.append(f"baseline {field} removed required entries from frozen baseline")
    if oracle_cfg.get("allowed_skip_reasons") != list(ALLOWED_SKIP_REASONS):
        errs.append("baseline allowed_skip_reasons modified (no new or removed skip reasons allowed)")
    return errs


def validate_effective_thresholds(thresholds: dict[str, int]) -> list[str]:
    errs: list[str] = []
    for key, floor in NON_WEAKENING_MIN_FLOORS.items():
        val = thresholds.get(key)
        if type(val) is not int or val < floor:
            errs.append(f"effective threshold {key}={val!r} is below non-weakening floor {floor}")
    return errs


def _check_str_list(val: Any, name: str, errs: list[str]) -> bool:
    if not isinstance(val, list) or not val or not all(isinstance(x, str) for x in val):
        errs.append(f"{name} must be a non-empty list of strings")
        return False
    return True


def _check_rows_match_cols(rows: Any, ncols: int, name: str, errs: list[str]) -> None:
    if not isinstance(rows, list) or not rows or not all(isinstance(r, list) and len(r) == ncols for r in rows):
        errs.append(f"{name} must be a non-empty list of rows each of width {ncols}")


def validate_guardrail_case_shape(case: dict[str, Any]) -> list[str]:
    cid = case.get("id", "?")
    kind = case.get("kind")
    errs: list[str] = []
    if kind not in ALL_NEG_GUARDRAIL_KINDS:
        return [f"[{cid}] unknown negative_and_guardrails kind: {kind!r}"]
    if kind == "moonprql_sqlite_assert":
        if case.get("check_column_names") is False:
            errs.append(f"[{cid}] moonprql_sqlite_assert forbids check_column_names=false")
        cols = case.get("expected_columns")
        if _check_str_list(cols, f"[{cid}] expected_columns", errs):
            _check_rows_match_cols(case.get("expected_rows"), len(cols), f"[{cid}] expected_rows", errs)
        try:
            validate_numeric_spec(case)
        except ValueError as exc:
            errs.append(f"[{cid}] {exc}")
        return errs

    if kind == OPEN_OVERWRITE_DIAG_KIND:
        required = (
            "id", "kind", "prql", "dialect", "expected_code", "expected_target", "expected_field",
            "schema_json", "schema_expected_columns", "schema_expected_rows", "schema_ordered",
            "projection_prql", "projection_expected_columns", "projection_expected_rows",
            "projection_ordered", "prqlc_projection_policy",
        )
        for k in required:
            if k not in case:
                errs.append(f"[{cid}] {OPEN_OVERWRITE_DIAG_KIND} missing required field {k!r}")
        if errs:
            return errs
        if not isinstance(case["prql"], str) or not case["prql"].strip():
            errs.append(f"[{cid}] prql must be a non-empty string")
        if not isinstance(case["projection_prql"], str) or not case["projection_prql"].strip():
            errs.append(f"[{cid}] projection_prql must be a non-empty string")
        if not isinstance(case["expected_field"], str) or not case["expected_field"]:
            errs.append(f"[{cid}] expected_field must be a non-empty string")
        if case["dialect"] != "sql.sqlite" or case["expected_target"] != "sql.sqlite":
            errs.append(f"[{cid}] dialect and expected_target must both be 'sql.sqlite'")
        if case["expected_code"] != "schema_required_for_overwrite":
            errs.append(f"[{cid}] expected_code must remain 'schema_required_for_overwrite'")
        sch = case["schema_json"]
        if not isinstance(sch, dict) or not isinstance(sch.get("tables"), list) or not sch["tables"]:
            errs.append(f"[{cid}] schema_json must contain a non-empty tables list")
        for nm in ("schema_expected_columns", "projection_expected_columns"):
            _check_str_list(case[nm], f"[{cid}] {nm}", errs)
        if isinstance(case["schema_expected_columns"], list):
            _check_rows_match_cols(case["schema_expected_rows"], len(case["schema_expected_columns"]), f"[{cid}] schema_expected_rows", errs)
        if isinstance(case["projection_expected_columns"], list):
            _check_rows_match_cols(case["projection_expected_rows"], len(case["projection_expected_columns"]), f"[{cid}] projection_expected_rows", errs)
        if type(case["schema_ordered"]) is not bool or type(case["projection_ordered"]) is not bool:
            errs.append(f"[{cid}] schema_ordered and projection_ordered must be booleans")
        if case["prqlc_projection_policy"] != "independent_assertion":
            errs.append(f"[{cid}] prqlc_projection_policy must be 'independent_assertion' (upstream crash is never a dual pass)")
        if "tie_break_prql" in case:
            if not isinstance(case["tie_break_prql"], str) or not case["tie_break_prql"].strip():
                errs.append(f"[{cid}] tie_break_prql must be a non-empty string")
            tcols = case.get("tie_break_expected_columns")
            if _check_str_list(tcols, f"[{cid}] tie_break_expected_columns", errs):
                _check_rows_match_cols(case.get("tie_break_expected_rows"), len(tcols), f"[{cid}] tie_break_expected_rows", errs)
            if case.get("tie_break_ordered") is not True:
                errs.append(f"[{cid}] tie_break_ordered must be true for deterministic tie-break variant")
        if "partition_source_check" in case:
            psc = case["partition_source_check"]
            if not isinstance(psc, dict) or not all(
                isinstance(psc.get(k), str) and psc.get(k) for k in ("table", "key_column", "id_column", "amount_column", "rank_column")
            ):
                errs.append(f"[{cid}] partition_source_check missing valid table/key/id/amount/rank columns")
        try:
            validate_numeric_spec(case)
        except ValueError as exc:
            errs.append(f"[{cid}] {exc}")
        return errs

    if kind == DOCUMENTED_DIVERGENCE_KIND:
        required = (
            "id", "kind", "prql", "dialect", "ordered", "prqlc_version_pin",
            "moonprql_expected_columns", "moonprql_expected_rows",
            "prqlc_expected_columns", "prqlc_reference_rows",
            "diverged_columns", "expected_lineage_sources",
            "constant_column", "constant_value", "divergence_reason",
        )
        for k in required:
            if k not in case:
                errs.append(f"[{cid}] {DOCUMENTED_DIVERGENCE_KIND} missing required field {k!r}")
        if errs:
            return errs
        if not isinstance(case["prql"], str) or not case["prql"].strip():
            errs.append(f"[{cid}] prql must be non-empty string")
        if case["dialect"] != "sql.sqlite":
            errs.append(f"[{cid}] documented_divergence dialect must be 'sql.sqlite'")
        if type(case["ordered"]) is not bool:
            errs.append(f"[{cid}] ordered must be boolean")
        if case["prqlc_version_pin"] != "prqlc 0.13.14":
            errs.append(f"[{cid}] prqlc_version_pin must be 'prqlc 0.13.14' (upstream version drift must be explicit)")
        mcols_ok = _check_str_list(case["moonprql_expected_columns"], f"[{cid}] moonprql_expected_columns", errs)
        pcols_ok = _check_str_list(case["prqlc_expected_columns"], f"[{cid}] prqlc_expected_columns", errs)
        if mcols_ok and pcols_ok:
            if case["moonprql_expected_columns"] != case["prqlc_expected_columns"]:
                errs.append(f"[{cid}] documented divergence expected column names/order must match between compilers")
            _check_rows_match_cols(case["moonprql_expected_rows"], len(case["moonprql_expected_columns"]), f"[{cid}] moonprql_expected_rows", errs)
            _check_rows_match_cols(case["prqlc_reference_rows"], len(case["prqlc_expected_columns"]), f"[{cid}] prqlc_reference_rows", errs)
            if isinstance(case["diverged_columns"], list):
                if not case["diverged_columns"] or any(c not in case["moonprql_expected_columns"] for c in case["diverged_columns"]):
                    errs.append(f"[{cid}] diverged_columns must be non-empty subset of output columns")
            else:
                errs.append(f"[{cid}] diverged_columns must be a list")
        if not isinstance(case["expected_lineage_sources"], dict):
            errs.append(f"[{cid}] expected_lineage_sources must be an object")
        if not isinstance(case["divergence_reason"], str) or not case["divergence_reason"].strip():
            errs.append(f"[{cid}] divergence_reason must be a non-empty string")
        try:
            validate_numeric_spec(case)
        except ValueError as exc:
            errs.append(f"[{cid}] {exc}")
        return errs
    return errs


def extract_diag_target_and_field(diag: dict[str, Any]) -> tuple[str | None, str | None]:
    target = diag.get("target") if isinstance(diag.get("target"), str) else None
    field = diag.get("field") if isinstance(diag.get("field"), str) else None
    msg = diag.get("message") if isinstance(diag.get("message"), str) else ""
    if target is None and msg:
        m = re.search(r"on target ([A-Za-z0-9_.]+)", msg)
        if m:
            target = m.group(1)
    if field is None and msg:
        m = re.search(r"cannot safely overwrite field '([^']+)' after an open wildcard", msg)
        if m:
            field = m.group(1)
    return target, field


def check_open_overwrite_diagnostic_outcome(
    case: dict[str, Any],
    rc: int,
    stdout: str,
    stderr: str,
) -> tuple[str | None, dict[str, Any]]:
    cid = case["id"]
    expected_field = case["expected_field"]
    expected_target = case["expected_target"]
    detail: dict[str, Any] = {"rc": rc}
    if rc != 1:
        return f"[{cid}] no-schema diagnostic expected exact rc=1, got rc={rc} (rc=2 usage error / crash / nonzero other are never accepted)", detail
    if stdout.strip() != "":
        return f"[{cid}] no-schema diagnostic emitted SQL/non-empty stdout: {stdout[:200]!r}", detail
    lines = stderr.strip().splitlines()
    if not lines:
        return f"[{cid}] no-schema diagnostic stderr is empty", detail
    try:
        diag = json.loads(lines[0])
    except Exception as exc:
        return f"[{cid}] no-schema diagnostic stderr is not valid JSON: {exc}", detail
    if not isinstance(diag, dict):
        return f"[{cid}] no-schema diagnostic JSON root is not an object", detail
    code = diag.get("code")
    detail["code"] = code
    if code != case["expected_code"]:
        return f"[{cid}] no-schema diagnostic code mismatch: got {code!r}, expected {case['expected_code']!r}", detail
    target, field = extract_diag_target_and_field(diag)
    detail["target"] = target
    detail["field"] = field
    if target != expected_target:
        return f"[{cid}] no-schema diagnostic target mismatch: got {target!r}, expected {expected_target!r}", detail
    if field != expected_field:
        return f"[{cid}] no-schema diagnostic conflict field mismatch: got {field!r}, expected {expected_field!r}", detail
    span = diag.get("span")
    if (
        not isinstance(span, dict)
        or type(span.get("start")) is not int
        or type(span.get("end")) is not int
    ):
        return f"[{cid}] no-schema diagnostic span missing or non-integer bounds: {span!r}", detail
    s, e = span["start"], span["end"]
    if not (0 <= s < e <= len(case["prql"])):
        return f"[{cid}] no-schema diagnostic span out of source bounds: {s}..{e} (source len {len(case['prql'])})", detail
    span_slice = case["prql"][s:e]
    detail["span"] = [s, e]
    detail["span_text"] = span_slice
    if expected_field not in span_slice:
        return f"[{cid}] no-schema diagnostic span {span_slice!r} does not point to source expression of field {expected_field!r}", detail
    hint = diag.get("hint")
    if not isinstance(hint, str) or not hint.strip():
        return f"[{cid}] no-schema diagnostic lacks non-empty hint", detail
    low_h = hint.lower()
    if not (("schema" in low_h) and ("projection" in low_h or "column" in low_h or "rename" in low_h)):
        return f"[{cid}] no-schema diagnostic hint is not actionable (needs schema or explicit projection/rename): {hint!r}", detail
    detail["hint"] = hint
    return None, detail


def compare_expected_observation(
    cid: str,
    cols: list[str],
    rows: list[tuple[Any, ...]],
    expected_cols: list[str],
    expected_rows: list[list[Any]],
    ordered: bool,
    numeric_mode: str,
    *,
    label: str,
) -> str | None:
    return compare_result_sets(
        cid,
        cols,
        rows,
        list(expected_cols),
        expected_rows_tuples(expected_rows),
        ordered,
        True,  # always strict ordered physical column names
        numeric_mode=numeric_mode,
        rhs_label=label,
    )


def compare_sqlite_assert_observation(
    case: dict[str, Any],
    cols_m: list[str],
    rows_m: list[tuple[Any, ...]],
) -> str | None:
    """Exact production comparator used by moonprql_sqlite_assert (never set-based or dict-collapsed)."""
    cid = case["id"]
    numeric_mode = validate_numeric_spec(case)
    if "expected_columns" in case and cols_m != case["expected_columns"]:
        return f"SQLite columns mismatch: got {cols_m!r}, expected {case['expected_columns']!r}"
    expected_rows = expected_rows_tuples(case["expected_rows"])
    ordered = bool(case.get("ordered", True))
    if ordered:
        row_ok = len(rows_m) == len(expected_rows) and all(
            rows_equal(rm, re, numeric_mode=numeric_mode) for rm, re in zip(rows_m, expected_rows)
        )
    else:
        row_ok = len(rows_m) == len(expected_rows) and (
            match_unordered_rows(rows_m, expected_rows, numeric_mode=numeric_mode) is None
        )
    if not row_ok:
        return f"SQLite rows mismatch:\n  got={rows_m!r}\n  expected={expected_rows!r}"
    return None


def run_moonprql_sqlite_assert_case(
    case: dict[str, Any],
    moonprql_bin: Path,
    schema_sql: str,
) -> str | None:
    cid = case["id"]
    shape_errs = validate_guardrail_case_shape(case)
    if shape_errs:
        return shape_errs[0]
    try:
        numeric_mode = validate_numeric_spec(case)
        _ = numeric_mode
    except ValueError as exc:
        return f"[{cid}] {exc}"
    setup_sql = case.get("setup_sql", schema_sql)
    rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, case["prql"], "sql.sqlite")
    if rc_m != 0:
        return f"[{cid}] moonprql compile failed (rc={rc_m}): {err_m.strip()}"
    try:
        cols_m, rows_m = execute_sqlite_bounded(setup_sql, sql_m, f"{cid}:moonprql")
    except Exception as exc:
        return f"[{cid}] moonprql SQLite exec failed: {exc}\nSQL:\n{sql_m}"
    err = compare_sqlite_assert_observation(case, cols_m, rows_m)
    if err is not None:
        return f"[{cid}] {err}\nSQL:\n{sql_m}"
    return None


def mandatory_open_diag_sub_obligations(case: dict[str, Any]) -> list[str]:
    names = [
        "no_schema_diagnostic",
        "full_schema_positive",
        "closed_projection_positive",
        "diagnostic_priority_in_strict_mode",
    ]
    if "tie_break_prql" in case:
        names.append("tie_break_variant")
    if "partition_source_check" in case:
        names.append("partition_source_invariants")
    return names


def evaluate_sub_obligation_completeness(
    case_id: str,
    mandatory: list[str],
    records: list[dict[str, Any]],
) -> str | None:
    by_name: dict[str, dict[str, Any]] = {}
    for r in records:
        nm = r.get("obligation")
        if nm in by_name:
            return f"[{case_id}] duplicate sub-obligation record {nm!r}"
        by_name[nm] = r
    for req in mandatory:
        rec = by_name.get(req)
        if rec is None:
            return f"[{case_id}] mandatory sub-obligation omitted: {req!r}"
        if rec.get("executed") is not True or rec.get("ok") is not True:
            return f"[{case_id}] mandatory sub-obligation did not pass: {req!r} -> {rec.get('error')}"
    # Also fail on any extra sub-obligation that ran and failed (never silently drop a failed check).
    for r in records:
        if r.get("executed") is not True or r.get("ok") is not True:
            return f"[{case_id}] sub-obligation failed: {r.get('obligation')!r} -> {r.get('error')}"
    return None


def _multiset_matches(a_rows: list[tuple[Any, ...]], b_rows: list[tuple[Any, ...]], numeric_mode: str) -> bool:
    if len(a_rows) != len(b_rows):
        return False
    if not a_rows:
        return True
    return match_unordered_rows(a_rows, b_rows, numeric_mode=numeric_mode) is None


def _exec_source_rows(setup_sql: str, table: str, cols: list[str]) -> list[tuple[Any, ...]]:
    conn = sqlite3.connect(":memory:")
    try:
        conn.executescript(setup_sql)
        safe_cols = ", ".join('"' + c.replace('"', '""') + '"' for c in cols)
        safe_tbl = '"' + table.replace('"', '""') + '"'
        cur = conn.execute(f"SELECT {safe_cols} FROM {safe_tbl}")
        return normalize_rows(cur.fetchall())
    finally:
        conn.close()


def run_open_overwrite_diagnostic_case(
    case: dict[str, Any],
    moonprql_bin: Path,
    schema_sql: str,
    prqlc_bin: Path | None = None,
    *,
    deps: dict[str, Any] | None = None,
) -> tuple[str | None, list[dict[str, Any]]]:
    deps = deps or {}
    shape_errs = validate_guardrail_case_shape(case)
    records: list[dict[str, Any]] = []
    if shape_errs:
        for nm in mandatory_open_diag_sub_obligations(case):
            records.append({"obligation": nm, "executed": False, "ok": False, "error": shape_errs[0]})
        return shape_errs[0], records

    cid = case["id"]
    dialect = case["dialect"]
    setup_sql = case.get("setup_sql", schema_sql)
    numeric_mode = validate_numeric_spec(case)
    cfn = deps.get("moonprql_compile", compile_moonprql_custom)
    exec_fn = deps.get("exec_sqlite", execute_sqlite_bounded)
    pexec_fn = deps.get("exec_source_rows", _exec_source_rows)

    def add_rec(name: str, err: str | None, extra: dict[str, Any] | None = None) -> None:
        rec: dict[str, Any] = {"obligation": name, "executed": True, "ok": err is None}
        if err is not None:
            rec["error"] = err
        if extra:
            rec.update(extra)
        records.append(rec)

    # 1. no-schema diagnostic
    try:
        rc, out, errout = cfn(moonprql_bin, case["prql"], dialect, schema_json=None, error_json=True, strict_open_outputs=False)
    except Exception as exc:
        rc, out, errout = -999, "", f"exception: {exc!r}"
    err, det = check_open_overwrite_diagnostic_outcome(case, rc, out, errout)
    add_rec("no_schema_diagnostic", err, det)

    # 2. diagnostic priority under --strict-open-outputs (must remain schema_required_for_overwrite, never masked)
    try:
        src_rc, src_out, src_errout = cfn(moonprql_bin, case["prql"], dialect, schema_json=None, error_json=True, strict_open_outputs=True)
    except Exception as exc:
        src_rc, src_out, src_errout = -999, "", f"exception: {exc!r}"
    s_err, s_det = check_open_overwrite_diagnostic_outcome(case, src_rc, src_out, src_errout)
    add_rec("diagnostic_priority_in_strict_mode", s_err, s_det)

    # 3. full-schema positive execution
    try:
        rc_s, sql_s, err_s = cfn(moonprql_bin, case["prql"], dialect, schema_json=case["schema_json"], error_json=True, strict_open_outputs=False)
    except Exception as exc:
        rc_s, sql_s, err_s = -999, "", f"exception: {exc!r}"
    if rc_s != 0 or not sql_s.strip():
        add_rec("full_schema_positive", f"[{cid}] full-schema compile must succeed (rc=0 with SQL), got rc={rc_s}, err={err_s[:300]!r}", {"compile_rc": rc_s})
    else:
        try:
            cols_s, rows_s = exec_fn(setup_sql, sql_s, f"{cid}:full_schema_positive")
        except Exception as exc:
            add_rec("full_schema_positive", f"[{cid}] full-schema SQLite execution failed: {exc}\nSQL:\n{sql_s}", {"compile_rc": rc_s})
        else:
            c_err = compare_expected_observation(
                cid, cols_s, rows_s, case["schema_expected_columns"], case["schema_expected_rows"],
                case["schema_ordered"], numeric_mode, label="full_schema_expected",
            )
            if c_err is not None:
                c_err = f"[{cid}] full-schema positive mismatch: {c_err}\nSQL:\n{sql_s}"
            add_rec("full_schema_positive", c_err, {"columns": cols_s, "rows": [list(r) for r in rows_s], "sql": sql_s})

    # 4. closed-projection positive execution (no schema)
    try:
        rc_p, sql_p, err_p = cfn(moonprql_bin, case["projection_prql"], dialect, schema_json=None, error_json=True, strict_open_outputs=False)
    except Exception as exc:
        rc_p, sql_p, err_p = -999, "", f"exception: {exc!r}"
    if rc_p != 0 or not sql_p.strip():
        add_rec("closed_projection_positive", f"[{cid}] closed projection without schema must compile (rc=0), got rc={rc_p}: {err_p[:300]!r}", {"compile_rc": rc_p})
    else:
        try:
            cols_p, rows_p = exec_fn(setup_sql, sql_p, f"{cid}:closed_projection_positive")
        except Exception as exc:
            add_rec("closed_projection_positive", f"[{cid}] closed projection SQLite execution failed: {exc}\nSQL:\n{sql_p}", {"compile_rc": rc_p})
        else:
            p_err = compare_expected_observation(
                cid, cols_p, rows_p, case["projection_expected_columns"], case["projection_expected_rows"],
                case["projection_ordered"], numeric_mode, label="closed_projection_expected",
            )
            if p_err is not None:
                p_err = f"[{cid}] closed projection wrong source/value mismatch: {p_err}\nSQL:\n{sql_p}"
            extra: dict[str, Any] = {"columns": cols_p, "rows": [list(r) for r in rows_p], "sql": sql_p, "prqlc_policy": case["prqlc_projection_policy"]}
            if prqlc_bin is not None:
                try:
                    rcp_c, sqlcp, errcp = compile_prqlc(prqlc_bin, case["projection_prql"], dialect)
                    extra["prqlc_observation"] = {
                        "compile_rc": rcp_c,
                        "stderr_first_line": (errcp.strip().splitlines()[0] if errcp.strip() else ""),
                        "counted_as_dual_equivalence": False,
                        "note": "prqlc outcome on closed projection is never counted as dual equivalence; guard_079 upstream rc=101 crash is an independent MoonPRQL assertion.",
                    }
                except Exception as exc:
                    extra["prqlc_observation"] = {"exception": repr(exc), "counted_as_dual_equivalence": False}
            add_rec("closed_projection_positive", p_err, extra)

    # 5. optional deterministic tie-break business variant (mandatory for guard_078 via manifest)
    if "tie_break_prql" in case:
        try:
            rc_t, sql_t, err_t = cfn(moonprql_bin, case["tie_break_prql"], dialect, schema_json=case["schema_json"], error_json=True, strict_open_outputs=False)
        except Exception as exc:
            rc_t, sql_t, err_t = -999, "", f"exception: {exc!r}"
        if rc_t != 0 or not sql_t.strip():
            add_rec("tie_break_variant", f"[{cid}] tie-break variant failed to compile with schema: rc={rc_t} {err_t[:200]!r}")
        else:
            try:
                cols_t, rows_t = exec_fn(setup_sql, sql_t, f"{cid}:tie_break_variant")
            except Exception as exc:
                add_rec("tie_break_variant", f"[{cid}] tie-break variant execution failed: {exc}")
            else:
                t_err = compare_expected_observation(
                    cid, cols_t, rows_t, case["tie_break_expected_columns"], case["tie_break_expected_rows"],
                    True, numeric_mode, label="tie_break_expected",
                )
                if t_err is not None:
                    t_err = f"[{cid}] tie-break deterministic mismatch: {t_err}"
                add_rec("tie_break_variant", t_err, {"columns": cols_t, "rows": [list(r) for r in rows_t]})

    # 6. optional partition / source membership invariants on full-schema observations
    if "partition_source_check" in case:
        psc = case["partition_source_check"]
        fs_rec = next((r for r in records if r["obligation"] == "full_schema_positive"), None)
        ps_err: str | None = None
        ps_extra: dict[str, Any] = {}
        if fs_rec is None or not fs_rec.get("ok") or "columns" not in fs_rec:
            ps_err = f"[{cid}] partition_source_invariants require passing full_schema_positive observation"
        else:
            cols_s = fs_rec["columns"]
            rows_s = [tuple(r) for r in fs_rec["rows"]]
            need_cols = [psc["key_column"], psc["id_column"], psc["amount_column"], psc["rank_column"]]
            missing_c = [c for c in need_cols if c not in cols_s]
            if missing_c:
                ps_err = f"[{cid}] partition_source_invariants missing columns in result: {missing_c}"
            else:
                idx_k = cols_s.index(psc["key_column"])
                idx_i = cols_s.index(psc["id_column"])
                idx_a = cols_s.index(psc["amount_column"])
                idx_r = cols_s.index(psc["rank_column"])
                src_rows = pexec_fn(setup_sql, psc["table"], [psc["key_column"], psc["id_column"], psc["amount_column"]])
                # Group source triples by key
                by_key: dict[Any, list[tuple[Any, ...]]] = {}
                for sr in src_rows:
                    by_key.setdefault(sr[0], []).append((sr[1], sr[2]))
                out_by_key: dict[Any, list[tuple[Any, ...]]] = {}
                for r in rows_s:
                    k_v = r[idx_k]
                    id_v = r[idx_i]
                    amt_v = r[idx_a]
                    rk_v = r[idx_r]
                    if not values_equal(rk_v, 1, numeric_mode="strict"):
                        ps_err = f"[{cid}] partition row has rank != 1: {r!r}"
                        break
                    out_by_key.setdefault(k_v, []).append((id_v, amt_v))
                if ps_err is None:
                    for k_v, members in out_by_key.items():
                        if len(members) != 1:
                            ps_err = f"[{cid}] partition {k_v!r} produced {len(members)} rows instead of exactly 1"
                            break
                        src_members = by_key.get(k_v, [])
                        if not any(
                            values_equal(members[0][0], s[0], numeric_mode=numeric_mode)
                            and values_equal(members[0][1], s[1], numeric_mode=numeric_mode)
                            for s in src_members
                        ):
                            ps_err = f"[{cid}] output (id, amount)={members[0]!r} for dept {k_v!r} does not come from real source rows {src_members!r}"
                            break
                    if ps_err is None:
                        src_keys = set(by_key.keys())
                        out_keys = set(out_by_key.keys())
                        if src_keys != out_keys:
                            ps_err = f"[{cid}] partition key set mismatch: output {sorted(out_keys)!r} vs source {sorted(src_keys)!r}"
                        ps_extra = {"source_partitions": len(by_key), "output_partitions": len(out_keys), "each_partition_count": 1, "all_ranks_one": True}
        add_rec("partition_source_invariants", ps_err, ps_extra)

    comp_err = evaluate_sub_obligation_completeness(cid, mandatory_open_diag_sub_obligations(case), records)
    return comp_err, records


def parse_lineage_text_sources(text: str) -> dict[str, list[str]]:
    out: dict[str, list[str]] = {}
    for line in text.splitlines():
        m = re.match(r"^\s*-\s+([^\s<-]+)\s+<-\s+\[([^\]]*)\]", line.strip())
        if m:
            col = m.group(1)
            inner = m.group(2).strip()
            srcs = [s.strip() for s in inner.split(",") if s.strip()] if inner else []
            out[col] = srcs
    return out


def run_documented_divergence_case(
    case: dict[str, Any],
    moonprql_bin: Path,
    prqlc_bin: Path,
    schema_sql: str,
    *,
    deps: dict[str, Any] | None = None,
) -> tuple[str | None, list[dict[str, Any]], dict[str, Any]]:
    deps = deps or {}
    records: list[dict[str, Any]] = []
    info: dict[str, Any] = {
        "counted_as_dual_equivalence": False,
        "category": "guardrail",
        "documented_divergence_only": True,
    }
    mandatory = [
        "prqlc_version_pin",
        "moonprql_compile_and_execute",
        "prqlc_compile_and_execute_reference",
        "exact_divergence_shape",
        "logical_source_proof",
    ]

    def add_rec(name: str, err: str | None, extra: dict[str, Any] | None = None) -> None:
        rec: dict[str, Any] = {"obligation": name, "executed": True, "ok": err is None}
        if err is not None:
            rec["error"] = err
        if extra:
            rec.update(extra)
        records.append(rec)

    shape_errs = validate_guardrail_case_shape(case)
    if shape_errs:
        for nm in mandatory:
            records.append({"obligation": nm, "executed": False, "ok": False, "error": shape_errs[0]})
        return shape_errs[0], records, info

    cid = case["id"]
    numeric_mode = validate_numeric_spec(case)
    mcompile = deps.get("moonprql_compile", lambda b, s, d: compile_moonprql(b, s, d))
    pcompile = deps.get("prqlc_compile", lambda b, s, d: compile_prqlc(b, s, d))
    exec_fn = deps.get("exec_sqlite", execute_sqlite_bounded)
    pexec_fn = deps.get("exec_source_rows", _exec_source_rows)
    lrun = deps.get("lineage_run", None)

    # 1. prqlc version pin
    try:
        ver_str = deps.get("prqlc_version_override") or verify_prqlc_version(prqlc_bin, expected_prefix=case["prqlc_version_pin"])
    except Exception as exc:
        add_rec("prqlc_version_pin", f"[{cid}] upstream prqlc version pin failed: {exc}")
        ver_str = ""
    else:
        add_rec("prqlc_version_pin", None, {"prqlc_version": ver_str})
    info["prqlc_version"] = ver_str

    # 2. MoonPRQL compile + real SQLite execution + frozen contract comparison
    try:
        rc_m, sql_m, err_m = mcompile(moonprql_bin, case["prql"], "sql.sqlite")
    except Exception as exc:
        rc_m, sql_m, err_m = -999, "", f"exception: {exc!r}"
    info["moonprql_sql"] = sql_m
    cols_m: list[str] = []
    rows_m: list[tuple[Any, ...]] = []
    m_exec_ok = False
    if rc_m != 0 or not sql_m.strip():
        m_err: str | None = f"[{cid}] MoonPRQL compile failed (rc={rc_m}): {err_m[:300]!r}"
        add_rec("moonprql_compile_and_execute", m_err, {"compile_rc": rc_m})
    else:
        try:
            cols_m, rows_m = exec_fn(schema_sql, sql_m, f"{cid}:moonprql")
            m_exec_ok = True
        except Exception as exc:
            add_rec("moonprql_compile_and_execute", f"[{cid}] MoonPRQL SQLite execution failed: {exc}\nSQL:\n{sql_m}")
        else:
            c_err = compare_expected_observation(
                cid, cols_m, rows_m, case["moonprql_expected_columns"], case["moonprql_expected_rows"],
                case["ordered"], numeric_mode, label="moonprql_frozen_contract",
            )
            if c_err is not None:
                c_err = f"[{cid}] MoonPRQL contract mismatch: {c_err}\nSQL:\n{sql_m}"
            info["moonprql_columns"] = cols_m
            info["moonprql_rows"] = [list(r) for r in rows_m]
            add_rec("moonprql_compile_and_execute", c_err, {"columns": cols_m, "rows": info["moonprql_rows"], "compile_rc": rc_m})

    # 3. prqlc compile + real SQLite execution + pinned upstream reference comparison
    try:
        rc_p, sql_p, err_p = pcompile(prqlc_bin, case["prql"], "sql.sqlite")
    except Exception as exc:
        rc_p, sql_p, err_p = -999, "", f"exception: {exc!r}"
    info["prqlc_sql"] = sql_p
    cols_p: list[str] = []
    rows_p: list[tuple[Any, ...]] = []
    if rc_p != 0 or not sql_p.strip():
        add_rec(
            "prqlc_compile_and_execute_reference",
            f"[{cid}] upstream prqlc did not produce compilable SQL (rc={rc_p}, err={err_p[:300]!r}); upstream non-execution/crash is NEVER accepted",
            {"compile_rc": rc_p},
        )
    else:
        try:
            cols_p, rows_p = exec_fn(schema_sql, sql_p, f"{cid}:prqlc")
        except Exception as exc:
            add_rec("prqlc_compile_and_execute_reference", f"[{cid}] prqlc SQLite execution failed: {exc}\nSQL:\n{sql_p}", {"compile_rc": rc_p})
        else:
            p_err = compare_expected_observation(
                cid, cols_p, rows_p, case["prqlc_expected_columns"], case["prqlc_reference_rows"],
                case["ordered"], numeric_mode, label="prqlc_pinned_reference",
            )
            if p_err is not None:
                p_err = f"[{cid}] upstream prqlc reference drift (must report, never auto-update expected): {p_err}\nSQL:\n{sql_p}"
            info["prqlc_columns"] = cols_p
            info["prqlc_rows"] = [list(r) for r in rows_p]
            add_rec("prqlc_compile_and_execute_reference", p_err, {"columns": cols_p, "rows": info["prqlc_rows"], "compile_rc": rc_p})

    # 4. exact divergence shape: non-diverged columns equal; every diverged column value multiset differs
    div_cols = list(case["diverged_columns"])
    shape_err: str | None = None
    rec_m_ok = next(r["ok"] for r in records if r["obligation"] == "moonprql_compile_and_execute")
    rec_p_ok = next(r["ok"] for r in records if r["obligation"] == "prqlc_compile_and_execute_reference")
    if not rec_m_ok or not rec_p_ok:
        shape_err = f"[{cid}] exact divergence shape requires both MoonPRQL and prqlc results matching their respective frozen references"
    else:
        if cols_m != cols_p:
            shape_err = f"[{cid}] column names/order differ between compilers: {cols_m} vs {cols_p}"
        else:
            div_idx = [cols_m.index(c) for c in div_cols]
            non_div_idx = [i for i in range(len(cols_m)) if i not in div_idx]
            if not non_div_idx:
                shape_err = f"[{cid}] all columns marked diverged is not an authorized narrow divergence"
            else:
                nd_m = [tuple(r[i] for i in non_div_idx) for r in rows_m]
                nd_p = [tuple(r[i] for i in non_div_idx) for r in rows_p]
                if not _multiset_matches(nd_m, nd_p, numeric_mode):
                    shape_err = f"[{cid}] non-diverged columns differ between MoonPRQL and prqlc (unauthorized extra divergence): cols={[cols_m[i] for i in non_div_idx]}"
                else:
                    for idx in div_idx:
                        a_col = [tuple([r[idx]]) for r in rows_m]
                        b_col = [tuple([r[idx]]) for r in rows_p]
                        if _multiset_matches(a_col, b_col, numeric_mode):
                            shape_err = f"[{cid}] column {cols_m[idx]!r} marked as diverged did not actually diverge in value multiset"
                            break
    add_rec("exact_divergence_shape", shape_err, {"diverged_columns": div_cols, "non_diverged_columns_equal": shape_err is None})

    # 5. logical source proof: lineage + data-driven value provenance
    l_err: str | None = None
    lineage_text = ""
    try:
        if lrun is not None:
            rc_l, lineage_text, err_l = lrun(moonprql_bin, case["prql"])
        else:
            rc_l, lineage_text, err_l = run_compiler([str(moonprql_bin), "lineage"], case["prql"].encode("utf-8"))
        if rc_l != 0:
            l_err = f"[{cid}] lineage command failed rc={rc_l}: {err_l[:200]}"
        else:
            src_map = parse_lineage_text_sources(lineage_text)
            info["lineage_text"] = lineage_text
            info["parsed_lineage_sources"] = src_map
            for col, exp_srcs in case["expected_lineage_sources"].items():
                if col not in src_map:
                    l_err = f"[{cid}] lineage output missing column {col!r}: {lineage_text!r}"
                    break
                got = src_map[col]
                if sorted(got) != sorted(exp_srcs) or len(got) != len(exp_srcs):
                    l_err = f"[{cid}] lineage source mismatch for {col}: got {got} expected {exp_srcs}"
                    break
            if l_err is None and m_exec_ok:
                x_col = case["constant_column"]
                const_v = case["constant_value"]
                idx_x = cols_m.index(x_col)
                idx_k = cols_m.index("k")
                idx_m = cols_m.index("m")
                if not all(values_equal(r[idx_x], const_v, numeric_mode=numeric_mode) for r in rows_m):
                    l_err = f"[{cid}] logical source: output {x_col} is not constant {const_v} in every row"
                else:
                    # k must equal input t.x multiset from actual source table t
                    src_x = pexec_fn(schema_sql, "t", ["x"])
                    k_vals = [tuple([r[idx_k]]) for r in rows_m]
                    m_vals = [tuple([r[idx_m]]) for r in rows_m]
                    const_vals = [tuple([const_v]) for _ in rows_m]
                    if not _multiset_matches(k_vals, src_x, numeric_mode):
                        l_err = f"[{cid}] logical source: k values {k_vals} do not match input t.x values {src_x}"
                    elif not _multiset_matches(m_vals, const_vals, numeric_mode):
                        l_err = f"[{cid}] logical source: m values {m_vals} do not match stage-entry derived x={const_v} values {const_vals}"
    except Exception as exc:
        l_err = f"[{cid}] lineage/source verification exception: {exc!r}"
    add_rec("logical_source_proof", l_err, {"lineage_sources": info.get("parsed_lineage_sources")})

    return evaluate_sub_obligation_completeness(cid, mandatory, records), records, info


def normalize_prql_for_duplicate_check(prql: str) -> str:
    return " ".join(prql.split())


def classify_main_case_category(suite_kind: str, case_kind: str | None) -> str | None:
    """Single source of truth for mapping main cases to summary categories."""
    if suite_kind == "sqlite_dual_execution":
        return "sqlite_dual"
    if suite_kind == "sqlite_math_execution":
        return "sqlite_math"
    if suite_kind == "dialect_matrix":
        return "dialect_matrix"
    if suite_kind == "negative_and_guardrails":
        if case_kind == "shared_negative":
            return "shared_negative"
        if case_kind in ALL_NEG_GUARDRAIL_KINDS:
            return "guardrail"
    return None


def validate_outcome_categories(outcomes: list[dict[str, Any]]) -> list[str]:
    errs: list[str] = []
    for o in outcomes:
        cid = o.get("id")
        kind = o.get("kind")
        cat = o.get("category")
        expected_cat = classify_main_case_category(o.get("suite_kind", ""), kind)
        if kind in (OPEN_OVERWRITE_DIAG_KIND, DOCUMENTED_DIVERGENCE_KIND) and cat in ("sqlite_dual", "sqlite_math"):
            errs.append(f"[{cid}] {kind} must never be counted as ordinary dual execution (category={cat!r})")
        if cat != expected_cat:
            errs.append(f"[{cid}] outcome category {cat!r} inconsistent with suite/kind ({o.get('suite_kind')}/{kind} -> {expected_cat})")
    return errs


def compute_counts_from_details(outcomes: list[dict[str, Any]]) -> dict[str, int]:
    cat_to_key = {
        "sqlite_dual": "sqlite_dual_passed",
        "sqlite_math": "sqlite_math_passed",
        "dialect_matrix": "dialect_matrix_passed",
        "shared_negative": "shared_negative_passed",
        "guardrail": "guardrail_passed",
    }
    counts = {v: 0 for v in cat_to_key.values()}
    counts["sqlite_math_skipped"] = 0
    guardrail_ids: list[str] = []
    for o in outcomes:
        cat = o.get("category")
        if o.get("skipped") is True:
            if cat == "sqlite_math":
                counts["sqlite_math_skipped"] += 1
            continue
        if o.get("ok") is True and cat in cat_to_key:
            counts[cat_to_key[cat]] += 1
            if cat == "guardrail":
                guardrail_ids.append(o["id"])
    counts["total_passed"] = (
        counts["sqlite_dual_passed"]
        + counts["sqlite_math_passed"]
        + counts["dialect_matrix_passed"]
        + counts["shared_negative_passed"]
        + counts["guardrail_passed"]
    )
    return counts


def verify_report_counts_match_details(report_counts: dict[str, Any], outcomes: list[dict[str, Any]]) -> str | None:
    recomputed = compute_counts_from_details(outcomes)
    for k, v in recomputed.items():
        if report_counts.get(k) != v:
            return f"report count {k}={report_counts.get(k)!r} disagrees with case detail recomputation {v}"
    passed_guardrail_ids = [o["id"] for o in outcomes if o.get("category") == "guardrail" and o.get("ok") is True and not o.get("skipped")]
    if report_counts.get("guardrail_passed") != len(set(passed_guardrail_ids)):
        return "guardrail_passed double counts guardrail IDs or differs from distinct passed guardrail IDs"
    cat_errs = validate_outcome_categories(outcomes)
    if cat_errs:
        return cat_errs[0]
    return None


def permute_expected_bijection(cols: list[Any], rows: list[list[Any]], perm: list[int]) -> tuple[list[Any], list[list[Any]]]:
    n = len(cols)
    if sorted(perm) != list(range(n)):
        raise ValueError(f"old_to_new is not a bijection of 0..{n - 1}: {perm!r}")
    nc: list[Any] = [None] * n
    nr: list[list[Any]] = [[None] * n for _ in rows]
    for j in range(n):
        nc[perm[j]] = cols[j]
        for ri, row in enumerate(rows):
            if len(row) != n:
                raise ValueError(f"row {ri} width {len(row)} != {n}")
            nr[ri][perm[j]] = row[j]
    return nc, nr


def verify_migration_integrity(
    suite_files: list[tuple[Path, dict[str, Any]]],
    oracle_cfg: dict[str, Any],
    schema_sql: str,
    *,
    manifest_path: Path = MIGRATION_MANIFEST_PATH,
    manifest: dict[str, Any] | None = None,
) -> list[str]:
    """Verify static migration contracts and fixture consistency from repo-tracked files only."""
    errs: list[str] = []
    if manifest is None:
        try:
            manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        except Exception as exc:
            return [f"migration manifest missing or unreadable at {manifest_path.name}: {exc}"]
    if manifest.get("kind") != "rg1_oracle_contract_migration_manifest" or manifest.get("schema_version") != 1:
        return ["migration manifest kind/schema_version invalid"]

    all_cases: list[tuple[str, dict[str, Any], str | None]] = []
    id_to_occurrences: dict[str, list[tuple[str, dict[str, Any], str | None]]] = {}
    for path, doc in suite_files:
        suite_kind = doc.get("suite")
        for c in doc.get("cases", []):
            cid = c.get("id")
            all_cases.append((cid, c, suite_kind))
            id_to_occurrences.setdefault(cid, []).append((path.name, c, suite_kind))

    # Baseline required IDs vs 05 guardrail cases consistency is checked via required_guardrail_ids membership below.
    required_gids = oracle_cfg.get("required_guardrail_ids", [])
    if len(required_gids) != len(set(required_gids)):
        errs.append("required_guardrail_ids contains duplicates")

    expected_kind_by_case = {e["case_id"]: e for e in manifest.get("original_cases", [])}
    if len(expected_kind_by_case) != 14:
        errs.append(f"manifest must list exactly 14 original migrated case IDs, got {len(expected_kind_by_case)}")

    for entry in manifest.get("original_cases", []):
        cid = entry["case_id"]
        occs = id_to_occurrences.get(cid, [])
        if not occs:
            errs.append(f"migrated original stable ID missing from suites: {cid}")
            continue
        if len(occs) != 1:
            errs.append(f"migrated original stable ID appears multiple times ({len(occs)}): {cid}")
            continue
        fname, case, suite_kind = occs[0]
        if entry.get("original_file") and fname != entry["original_file"] and entry["new_case_kind"] == entry["original_case_kind"]:
            # Helper cases stay in their original file (05); moved cases have new_file set.
            errs.append(f"[{cid}] moved unexpectedly to {fname} without manifest new_file")
        if "new_file" in entry and fname != entry["new_file"]:
            errs.append(f"[{cid}] in {fname} but manifest new_file is {entry['new_file']}")
        prql = case.get("prql")
        if prql != entry["original_prql"] or not isinstance(prql, str) or sha256_bytes(prql.encode("utf-8")) != entry["original_prql_sha256"]:
            errs.append(f"[{cid}] original PRQL changed (migration must preserve exact original PRQL)")
        if entry["original_setup_origin"] == "case_setup_sql":
            if "setup_sql" not in case or sha256_bytes(case["setup_sql"].encode("utf-8")) != entry["original_setup_sha256"]:
                errs.append(f"[{cid}] case-specific setup_sql changed")
        else:
            if "setup_sql" in case or sha256_bytes(schema_sql.encode("utf-8")) != entry["original_setup_sha256"]:
                errs.append(f"[{cid}] common dataset setup identity changed")
        if cid not in required_gids:
            errs.append(f"[{cid}] is not an enforced required_guardrail_ids entry")

        nk = entry["new_case_kind"]
        if case.get("kind") != nk:
            errs.append(f"[{cid}] kind={case.get('kind')!r} expected migrated kind {nk!r}")
            continue

        if nk == "moonprql_sqlite_assert":
            oe = entry["original_expected"]
            perm = entry["old_to_new"]
            try:
                nc, nr = permute_expected_bijection(oe["expected_columns"], oe["expected_rows"], perm)
            except ValueError as exc:
                errs.append(f"[{cid}] invalid bijection in manifest: {exc}")
                continue
            if case.get("expected_columns") != nc or case.get("expected_rows") != nr:
                errs.append(f"[{cid}] expected_columns/expected_rows are NOT the exact frozen bijection permutation of original expectations")
            if case.get("check_column_names") is False:
                errs.append(f"[{cid}] check_column_names must not be false")
            if case.get("numeric") != oe.get("numeric"):
                errs.append(f"[{cid}] original numeric mode altered")
            if case.get("ordered", True) != entry["original_ordered"]:
                errs.append(f"[{cid}] original row-order semantics (ordered={entry['original_ordered']}) altered")
        elif nk == OPEN_OVERWRITE_DIAG_KIND:
            sh_errs = validate_guardrail_case_shape(case)
            errs.extend(sh_errs)
            if case.get("expected_field") != entry.get("expected_field"):
                errs.append(f"[{cid}] expected_field differs from manifest {entry.get('expected_field')!r}")
            if cid == "guard_078_moonprql_case_c_sqlite_g6_open_group_overwrite":
                if not case.get("tie_break_prql"):
                    errs.append(f"[{cid}] mandatory deterministic tie_break_prql missing")
                if not case.get("partition_source_check"):
                    errs.append(f"[{cid}] mandatory partition_source_check missing")
        elif nk == DOCUMENTED_DIVERGENCE_KIND:
            sh_errs = validate_guardrail_case_shape(case)
            errs.extend(sh_errs)
            if case.get("moonprql_expected_columns") != ["x", "k", "m"] or case.get("moonprql_expected_rows") != [[100, 2, 100], [100, 4, 100], [100, 6, 100]]:
                errs.append(f"[{cid}] MoonPRQL frozen divergence contract columns/rows altered")
            if case.get("prqlc_expected_columns") != ["x", "k", "m"] or case.get("prqlc_reference_rows") != [[100, 2, 2], [100, 4, 4], [100, 6, 6]]:
                errs.append(f"[{cid}] prqlc pinned reference columns/rows altered")
            if case.get("diverged_columns") != ["m"]:
                errs.append(f"[{cid}] diverged_columns must be exactly ['m']")

    # Compensation dual cases: must exist in declared sqlite_dual_execution file, exact PRQL and expected values, no PRQL duplication.
    norm_prql_owners: dict[str, list[str]] = {}
    for cid, c, _sk in all_cases:
        p = c.get("prql")
        if isinstance(p, str):
            norm_prql_owners.setdefault(normalize_prql_for_duplicate_check(p), []).append(cid)

    comp_ids = set()
    for comp in manifest.get("compensation_dual_cases", []):
        cid = comp["id"]
        comp_ids.add(cid)
        occs = id_to_occurrences.get(cid, [])
        if len(occs) != 1:
            errs.append(f"compensation dual case {cid} must exist exactly once (found {len(occs)})")
            continue
        fname, c, sk = occs[0]
        if sk != "sqlite_dual_execution" or fname != comp["file"]:
            errs.append(f"[{cid}] compensation case in {fname}/{sk}, expected {comp['file']}/sqlite_dual_execution")
        if c.get("prql") != comp["prql"]:
            errs.append(f"[{cid}] compensation case PRQL differs from manifest")
        if c.get("ordered") is not comp["ordered"]:
            errs.append(f"[{cid}] compensation case ordered flag differs from manifest")
        if c.get("expected_columns") != comp["expected_columns"] or c.get("expected_rows") != comp["expected_rows"]:
            errs.append(f"[{cid}] compensation case independent static expected columns/rows differ from manifest")
        norm_p = normalize_prql_for_duplicate_check(c.get("prql", ""))
        owners = norm_prql_owners.get(norm_p, [])
        if len(owners) != 1:
            errs.append(f"[{cid}] compensation case duplicates an existing main case input (PRQL collision with IDs {owners}); ID-only copy is forbidden")

    return errs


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


def run_self_test(moonprql_arg: str | None = None, prqlc_arg: str | None = None) -> int:
    """Negative/fault-injection self-tests verifying comparator strictness, migration integrity and gate enforcement."""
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

    # 7. Release Gate 1 contract migration and coverage integrity fault injections FI01..FI27
    rg1_results = run_rg1_self_tests(moonprql_arg=moonprql_arg, prqlc_arg=prqlc_arg)
    RG1_SELF_TEST_RESULTS.clear()
    RG1_SELF_TEST_RESULTS.extend(rg1_results)
    bad = [r for r in rg1_results if not r["ok"]]
    for r in rg1_results:
        status = "PASS" if r["ok"] else "FAIL"
        print(f"  [{status}] {r['id']} {r['title']} (control_ok={r['control_ok']}, fault_detected={r['fault_detected']})")
    assert not bad, f"RG1 self-tests failed: {[(r['id'], r['control_ok'], r['fault_detected'], r['detail']) for r in bad]}"
    print(f"ALL ORACLE_DIFF SELF-TESTS PASSED (6 legacy fault-injection & strictness groups + {len(rg1_results)} RG1 fault-injection checks)!")
    return 0


def compute_missing_guardrail_ids(required_ids: tuple[str, ...] | list[str], passed_ids: set[str]) -> list[str]:
    return [gid for gid in required_ids if gid not in passed_ids]


def find_prqlc_for_selftest(prqlc_arg: str | None) -> Path | None:
    candidates: list[Path] = []
    if prqlc_arg:
        candidates.append(Path(prqlc_arg).resolve())
    env_p = os.environ.get("PRQLC_BIN")
    if env_p:
        candidates.append(Path(env_p).resolve())
    which = shutil.which("prqlc")
    if which:
        candidates.append(Path(which).resolve())
    ci_p = Path("/tmp/prqlc-bin/prqlc")
    if ci_p.is_file():
        candidates.append(ci_p)
    for c in candidates:
        if c.is_file() and os.access(str(c), os.X_OK):
            try:
                verify_prqlc_version(c)
                return c
            except Exception:
                continue
    return None


def find_moonprql_for_selftest(moonprql_arg: str | None) -> Path:
    if moonprql_arg:
        return Path(moonprql_arg).resolve()
    return resolve_moonprql(None)


# Pinned real prqlc 0.13.14 output for core_083 (captured from prqlc 0.13.14, SHA256 4ef31845... on audit);
# used ONLY as fallback when no prqlc binary is discoverable, still executed on real SQLite.
PINNED_CORE83_PRQLC_SQL_FALLBACK = "SELECT\n  100 AS x,\n  x AS k,\n  x AS m\nFROM\n  t\n"


def run_rg1_self_tests(moonprql_arg: str | None = None, prqlc_arg: str | None = None) -> list[dict[str, Any]]:
    """Release Gate 1 fault injections FI01..FI26 (plus FI27 integrity extra), each with positive control + negative observation.

    Every check calls the exact production comparator / runner / integrity gate used by main().
    Production compiler code is never modified; SQL/result perturbations are applied to test data flowing
    through real SQLite execution and real comparator functions.
    """
    moonprql_bin = find_moonprql_for_selftest(moonprql_arg)
    prqlc_bin = find_prqlc_for_selftest(prqlc_arg)
    schema_sql = SCHEMA_SQL_PATH.read_text(encoding="utf-8")
    baseline = load_baseline(BASELINE_PATH)
    oracle_cfg = baseline["oracle"]
    allowed = tuple(oracle_cfg["allowed_skip_reasons"])

    suite_files = load_oracle_files(ORACLE_DIR, tuple(oracle_cfg["required_oracle_files"]), require_standard_files=True)
    neg_doc = json.loads((ORACLE_DIR / "05_negative_and_guardrails.json").read_text(encoding="utf-8"))
    neg_by_id = {c["id"]: c for c in neg_doc["cases"]}
    core_by_id = {}
    for _p, d in suite_files:
        if d.get("suite") == "sqlite_dual_execution":
            for c in d["cases"]:
                core_by_id[c["id"]] = c

    p087 = neg_by_id["pipe_087_group_open_projection_keeps_inner_alias"]
    g078 = neg_by_id["guard_078_moonprql_case_c_sqlite_g6_open_group_overwrite"]
    core83 = neg_by_id["core_083_derive_new_tuple_qualified_read_restores_input"]

    results: list[dict[str, Any]] = []

    def record(fid: str, title: str, control_ok: bool, fault_detected: bool, detail: str) -> None:
        results.append({
            "id": fid,
            "title": title,
            "control_ok": bool(control_ok),
            "fault_detected": bool(fault_detected),
            "ok": bool(control_ok and fault_detected),
            "detail": detail,
        })

    # Precompute real SQLite observations for helper cases used in FI01..FI07
    real_obs: dict[str, tuple[list[str], list[tuple[Any, ...]], str]] = {}
    for cid in (
        "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col",
        "guard_075_moonprql_b2_sqlite_scalar_shadow_unreferenced_col",
        "guard_076_moonprql_case_c3_sqlite_open_post_window_filter",
        "guard_077_moonprql_b2_sqlite_sales_amount_shadow_window",
        "guard_087_moonprql_b2r1_sqlite_base_expr_cols_window_filter",
        "guard_089_moonprql_case_c_sqlite_open_group_take1",
    ):
        c = neg_by_id[cid]
        rc, sql, err = compile_moonprql(moonprql_bin, c["prql"], "sql.sqlite")
        if rc != 0:
            raise RuntimeError(f"self-test control compile failed for {cid}: {err}")
        cols, rows = execute_sqlite_bounded(c.get("setup_sql", schema_sql), sql, f"selftest:{cid}")
        real_obs[cid] = (cols, rows, sql)

    # FI01: restoring old helper position must fail
    if True:
        cid = "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col"
        case = neg_by_id[cid]
        cols, rows, _sql = real_obs[cid]
        manifest = json.loads(MIGRATION_MANIFEST_PATH.read_text(encoding="utf-8"))
        perm = next(e["old_to_new"] for e in manifest["original_cases"] if e["case_id"] == cid)
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        # Restoring old position from new position: old[j] = new[perm[j]]
        old_cols = [cols[perm[j]] for j in range(len(cols))]
        old_rows = [tuple(r[perm[j]] for j in range(len(r))) for r in rows]
        fault_err = compare_sqlite_assert_observation(case, old_cols, old_rows)
        record("FI01", "restore old helper position fails", ctrl_err is None and cols[0] == "_mp_expr_0", fault_err is not None and "columns mismatch" in fault_err, f"ctrl={ctrl_err}, fault={str(fault_err)[:140]}")

    # FI02: swap two business columns (id and dept) must fail
    if True:
        cid = "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        i1, i2 = cols.index("id"), cols.index("dept")
        b_cols = list(cols)
        b_cols[i1], b_cols[i2] = b_cols[i2], b_cols[i1]
        b_rows = []
        for r in rows:
            rl = list(r)
            rl[i1], rl[i2] = rl[i2], rl[i1]
            b_rows.append(tuple(rl))
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_err = compare_sqlite_assert_observation(case, b_cols, b_rows)
        record("FI02", "swap two business columns fails", ctrl_err is None, fault_err is not None, f"fault={str(fault_err)[:140]}")

    # FI03: swap values of same-name duplicate x / amount slots while keeping column names unchanged
    if True:
        cid = "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        xs = [i for i, n in enumerate(cols) if n == "x"]
        assert len(xs) == 2, f"expected two x slots, got {cols}"
        i, j = xs
        s_rows = []
        for r in rows:
            rl = list(r)
            rl[i], rl[j] = rl[j], rl[i]
            s_rows.append(tuple(rl))
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_x = compare_sqlite_assert_observation(case, list(cols), s_rows)

        cid2 = "guard_077_moonprql_b2_sqlite_sales_amount_shadow_window"
        case2 = neg_by_id[cid2]
        cols2, rows2, _ = real_obs[cid2]
        amts = [i for i, n in enumerate(cols2) if n == "amount"]
        assert len(amts) == 2, f"expected two amount slots, got {cols2}"
        ia, ib = amts
        a_rows = []
        for r in rows2:
            rl = list(r)
            rl[ia], rl[ib] = rl[ib], rl[ia]
            a_rows.append(tuple(rl))
        fault_a = compare_sqlite_assert_observation(case2, list(cols2), a_rows)
        record(
            "FI03", "swap values in duplicate x or amount slots fails",
            ctrl_err is None and compare_sqlite_assert_observation(case2, cols2, rows2) is None,
            fault_x is not None and "rows mismatch" in fault_x and fault_a is not None and "rows mismatch" in fault_a,
            f"x_fault={str(fault_x)[:120]} amount_fault={str(fault_a)[:120]}",
        )

    # FI04: delete one duplicate field slot must fail (observed and fixture level)
    if True:
        cid = "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        drop_idx = [i for i, n in enumerate(cols) if n == "x"][1]
        d_cols = [c for k, c in enumerate(cols) if k != drop_idx]
        d_rows = [tuple(v for k, v in enumerate(r) if k != drop_idx) for r in rows]
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_err = compare_sqlite_assert_observation(case, d_cols, d_rows)
        # Also manifest/fixture slot deletion gate
        import copy as _copy
        mut_suites = _copy.deepcopy(suite_files)
        for _p, d in mut_suites:
            if d.get("suite") == "negative_and_guardrails":
                for c in d["cases"]:
                    if c["id"] == cid:
                        c["expected_columns"].pop(drop_idx)
                        c["expected_rows"] = [r[:drop_idx] + r[drop_idx + 1:] for r in c["expected_rows"]]
        m_errs = verify_migration_integrity(mut_suites, oracle_cfg, schema_sql)
        record("FI04", "delete one duplicate slot fails comparator and manifest gate", ctrl_err is None, fault_err is not None and len(m_errs) > 0, f"obs_err={str(fault_err)[:120]} manifest_err={m_errs[:1]}")

    # FI05: correct column names but wrong value must fail
    if True:
        cid = "guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        id_idx = cols.index("id")
        w_rows = [list(r) for r in rows]
        w_rows[0][id_idx] += 100
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_err = compare_sqlite_assert_observation(case, list(cols), [tuple(r) for r in w_rows])
        record("FI05", "same column names with wrong values fails", ctrl_err is None, fault_err is not None and "rows mismatch" in fault_err, f"fault={str(fault_err)[:140]}")

    # FI06: NULL changed to 0 must fail
    if True:
        cid = "guard_089_moonprql_case_c_sqlite_open_group_take1"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        pos = [(ri, ci) for ri, r in enumerate(rows) for ci, v in enumerate(r) if v is None]
        assert pos, "guard_089 control dataset must contain a NULL"
        ri, ci = pos[0]
        n_rows = [list(r) for r in rows]
        n_rows[ri][ci] = 0
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_err = compare_sqlite_assert_observation(case, list(cols), [tuple(r) for r in n_rows])
        record("FI06", "NULL replaced by 0 fails", ctrl_err is None, fault_err is not None and "rows mismatch" in fault_err, f"pos=({ri},{ci}) fault={str(fault_err)[:120]}")

    # FI07: user _expr_0 confused with internal _mp_expr_0 must fail
    if True:
        cid = "guard_087_moonprql_b2r1_sqlite_base_expr_cols_window_filter"
        case = neg_by_id[cid]
        cols, rows, _ = real_obs[cid]
        iu, ii = cols.index("_expr_0"), cols.index("_mp_expr_0")
        c_rows = [list(r) for r in rows]
        for r in c_rows:
            r[ii] = r[iu]  # helper slot now holds user _expr_0 value (99)
        ctrl_err = compare_sqlite_assert_observation(case, cols, rows)
        fault_err = compare_sqlite_assert_observation(case, list(cols), [tuple(r) for r in c_rows])
        record("FI07", "user _expr_0 confused with internal _mp_expr_0 fails", ctrl_err is None and iu != ii, fault_err is not None and "rows mismatch" in fault_err, f"cols={cols}, fault={str(fault_err)[:120]}")

    # Real no-schema diagnostic outcome for FI08..FI12 controls
    rc_d, out_d, err_d = compile_moonprql(moonprql_bin, p087["prql"], "sql.sqlite", error_json=True)

    # FI08: correct rc but wrong diagnostic code
    if True:
        diag = json.loads(err_d.strip().splitlines()[0])
        diag["code"] = "undefined_ident"
        bad_stderr = json.dumps(diag) + "\n"
        ctrl_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, err_d)
        fault_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, bad_stderr)
        record("FI08", "correct rc with wrong diagnostic code fails", ctrl_err is None, fault_err is not None and "code mismatch" in fault_err, f"fault={str(fault_err)[:140]}")

    # FI09: correct code but wrong business field
    if True:
        diag = json.loads(err_d.strip().splitlines()[0])
        diag["message"] = diag["message"].replace("field 'a'", "field 'x'")
        bad_stderr = json.dumps(diag) + "\n"
        ctrl_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, err_d)
        fault_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, bad_stderr)
        record("FI09", "correct code with wrong business field fails", ctrl_err is None, fault_err is not None and "conflict field mismatch" in fault_err, f"fault={str(fault_err)[:140]}")

    # FI10: correct code but wrong target dialect
    if True:
        diag = json.loads(err_d.strip().splitlines()[0])
        diag["message"] = diag["message"].replace("on target sql.sqlite", "on target sql.postgres")
        bad_stderr = json.dumps(diag) + "\n"
        ctrl_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, err_d)
        fault_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, bad_stderr)
        record("FI10", "correct code with wrong target dialect fails", ctrl_err is None, fault_err is not None and "target mismatch" in fault_err, f"fault={str(fault_err)[:140]}")

    # FI11: correct diagnostic but SQL also emitted on stdout
    if True:
        ctrl_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, err_d)
        fault_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, "SELECT * FROM t\n", err_d)
        record("FI11", "diagnostic with non-empty stdout SQL fails", ctrl_err is None, fault_err is not None and "stdout" in fault_err, f"fault={str(fault_err)[:140]}")

    # FI12: real rc=2 CLI usage error and crash codes never accepted as guardrail success
    if True:
        rc2, out2, err2 = run_compiler([str(moonprql_bin), "compile", "--no-signature", "-t", "sql.sqlite", "--definitely-invalid-rg1-option"], b"from t\n")
        ctrl_err, _ = check_open_overwrite_diagnostic_outcome(p087, rc_d, out_d, err_d)
        f_rc2, _ = check_open_overwrite_diagnostic_outcome(p087, rc2, out2, err2)
        f_crash, _ = check_open_overwrite_diagnostic_outcome(p087, 101, "", "panicked")
        f_sig, _ = check_open_overwrite_diagnostic_outcome(p087, -11, "", "segfault")
        record("FI12", "rc=2 usage error or process crash not accepted as guardrail pass", ctrl_err is None and rc2 == 2, f_rc2 is not None and f_crash is not None and f_sig is not None, f"real_rc2={rc2}, errs={[bool(f_rc2), bool(f_crash), bool(f_sig)]}")

    # FI13: full schema must succeed; rejecting it fails
    if True:
        err_c, rec_c = run_open_overwrite_diagnostic_case(p087, moonprql_bin, schema_sql, prqlc_bin)

        def reject_schema(*args, **kwargs):
            if kwargs.get("schema_json") is not None:
                return (1, "", '{"code":"schema_required_for_overwrite","message":"simulated schema rejection"}\n')
            return compile_moonprql_custom(*args, **kwargs)

        err_f, rec_f = run_open_overwrite_diagnostic_case(p087, moonprql_bin, schema_sql, prqlc_bin, deps={"moonprql_compile": reject_schema})
        fs_rec = next(r for r in rec_f if r["obligation"] == "full_schema_positive")
        record("FI13", "full-schema rejection causes main case failure", err_c is None and all(r["ok"] for r in rec_c), err_f is not None and fs_rec["ok"] is False, f"ctrl={err_c}, fault_fs_ok={fs_rec['ok']}")

    # FI14: closed projection compiles and executes but reads wrong source (x instead of a) -> fails
    if True:
        err_c, rec_c = run_open_overwrite_diagnostic_case(p087, moonprql_bin, schema_sql, prqlc_bin)

        def wrong_source_closure(bin_p, source, dialect, **kwargs):
            if source == p087["projection_prql"] and kwargs.get("schema_json") is None:
                return compile_moonprql(bin_p, "from t\nselect {id, a = x}\nsort id\n", dialect, error_json=True)
            return compile_moonprql_custom(bin_p, source, dialect, **kwargs)

        err_f, rec_f = run_open_overwrite_diagnostic_case(p087, moonprql_bin, schema_sql, prqlc_bin, deps={"moonprql_compile": wrong_source_closure})
        cp_rec = next(r for r in rec_f if r["obligation"] == "closed_projection_positive")
        record("FI14", "closed projection reading wrong source fails real comparison", err_c is None, err_f is not None and cp_rec["ok"] is False and "mismatch" in cp_rec.get("error", ""), f"ctrl={err_c}, fault={cp_rec.get('error', '')[:160]}")

    # core_083 controls and fault injections FI15..FI19
    # Obtain pinned prqlc SQL once (real binary if available, else audited pinned SQL string)
    if prqlc_bin is not None:
        rp_rc, real_prqlc_sql, rp_err = compile_prqlc(prqlc_bin, core83["prql"], "sql.sqlite")
        assert rp_rc == 0, f"prqlc compile failed in self-test: {rp_err}"
        base_deps_div: dict[str, Any] = {}
        prqlc_arg_for_div = prqlc_bin
    else:
        real_prqlc_sql = PINNED_CORE83_PRQLC_SQL_FALLBACK
        base_deps_div = {
            "prqlc_compile": lambda b, s, d: (0, real_prqlc_sql, ""),
            "prqlc_version_override": "prqlc 0.13.14",
        }
        prqlc_arg_for_div = moonprql_bin  # placeholder unused because prqlc_compile injected
    div_ctrl_err, div_ctrl_recs, _div_info = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=base_deps_div)
    assert div_ctrl_err is None, f"core_083 positive control failed in self-test: {div_ctrl_err}"

    # FI15: MoonPRQL reverts m to raw input x (prqlc behavior)
    if True:
        f_deps = dict(base_deps_div)
        f_deps["moonprql_compile"] = lambda b, s, d: (0, real_prqlc_sql, "")
        f_err, f_recs, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=f_deps)
        m_rec = next(r for r in f_recs if r["obligation"] == "moonprql_compile_and_execute")
        l_rec = next(r for r in f_recs if r["obligation"] == "logical_source_proof")
        record("FI15", "MoonPRQL m reverted to raw input x fails project contract", div_ctrl_err is None, f_err is not None and m_rec["ok"] is False and l_rec["ok"] is False, f"fault={m_rec.get('error', '')[:120]}")

    # FI16: MoonPRQL k wrongly reads constant 100
    if True:
        rc_m0, sql_m0, _ = compile_moonprql(moonprql_bin, core83["prql"], "sql.sqlite")
        assert rc_m0 == 0 and "x AS k" in sql_m0, f"unexpected MoonPRQL core_083 SQL: {sql_m0}"
        bad_m_sql = sql_m0.replace("x AS k", "100 AS k")
        f_deps = dict(base_deps_div)
        f_deps["moonprql_compile"] = lambda b, s, d: (0, bad_m_sql, "")
        f_err, f_recs, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=f_deps)
        m_rec = next(r for r in f_recs if r["obligation"] == "moonprql_compile_and_execute")
        l_rec = next(r for r in f_recs if r["obligation"] == "logical_source_proof")
        record("FI16", "MoonPRQL k reading 100 instead of t.x fails", div_ctrl_err is None, f_err is not None and m_rec["ok"] is False and l_rec["ok"] is False, f"fault={m_rec.get('error', '')[:120]}")

    # FI17: upstream prqlc reference result drifts -> must fail without auto-updating
    if True:
        assert "x AS m" in real_prqlc_sql, f"unexpected prqlc SQL shape: {real_prqlc_sql}"
        drift_p_sql = real_prqlc_sql.replace("x AS m", "(x + 1) AS m")
        f_deps = dict(base_deps_div)
        f_deps["prqlc_compile"] = lambda b, s, d: (0, drift_p_sql, "")
        f_err, f_recs, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=f_deps)
        p_rec = next(r for r in f_recs if r["obligation"] == "prqlc_compile_and_execute_reference")
        record("FI17", "prqlc reference observation drift fails explicitly", div_ctrl_err is None, f_err is not None and p_rec["ok"] is False and "reference drift" in p_rec.get("error", ""), f"fault={p_rec.get('error', '')[:140]}")

    # FI18: unauthorized divergence on non-diverged column k (even with tampered reference) or arbitrary diff fails
    if True:
        import copy as _copy
        case_tampered_ref = _copy.deepcopy(core83)
        # Tamper reference to claim k=(12,14,16), m=(2,4,6) is the upstream reference: non-div column still must fail
        fake_p_sql = real_prqlc_sql.replace("x AS k", "(x + 10) AS k")
        case_tampered_ref["prqlc_reference_rows"] = [[100, 12, 2], [100, 14, 4], [100, 16, 6]]
        f_deps = dict(base_deps_div)
        f_deps["prqlc_compile"] = lambda b, s, d: (0, fake_p_sql, "")
        f_err1, f_recs1, _ = run_documented_divergence_case(case_tampered_ref, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=f_deps)
        shape_rec = next(r for r in f_recs1 if r["obligation"] == "exact_divergence_shape")
        # Also arbitrary extra difference without reference tamper must fail
        f_err2, _r2, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=f_deps)
        record("FI18", "arbitrary/unauthorized difference cannot pass as documented divergence", div_ctrl_err is None, f_err1 is not None and shape_rec["ok"] is False and f_err2 is not None, f"shape_fault={shape_rec.get('error', '')[:150]}")

    # FI19: upstream not executed, crashes, or returns empty SQL -> never passes
    if True:
        import subprocess as _sp
        crash_deps = dict(base_deps_div)
        crash_deps["prqlc_compile"] = lambda b, s, d: (101, "", "The application panicked (crashed).")
        e_crash, r_crash, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=crash_deps)

        def raise_timeout(b, s, d):
            raise _sp.TimeoutExpired(cmd="prqlc", timeout=15)

        tmo_deps = dict(base_deps_div)
        tmo_deps["prqlc_compile"] = raise_timeout
        e_tmo, _r_tmo, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=tmo_deps)

        empty_deps = dict(base_deps_div)
        empty_deps["prqlc_compile"] = lambda b, s, d: (0, "   \n", "")
        e_empty, _r_e, _ = run_documented_divergence_case(core83, moonprql_bin, prqlc_arg_for_div, schema_sql, deps=empty_deps)
        cr_rec = next(r for r in r_crash if r["obligation"] == "prqlc_compile_and_execute_reference")
        record("FI19", "prqlc crash/timeout/empty SQL never counted as pass", div_ctrl_err is None, e_crash is not None and cr_rec["ok"] is False and e_tmo is not None and e_empty is not None, f"crash_err={cr_rec.get('error', '')[:100]}")

    # FI20: remove an original guardrail ID from baseline or from passed IDs must fail
    if True:
        import copy as _copy
        ctrl_b_errs = validate_baseline_integrity(oracle_cfg)
        bad_oc = _copy.deepcopy(oracle_cfg)
        victim = ORIGINAL_48_GUARDRAIL_IDS[0]
        bad_oc["required_guardrail_ids"] = [x for x in bad_oc["required_guardrail_ids"] if x != victim]
        f_b_errs = validate_baseline_integrity(bad_oc)
        missing_runtime = compute_missing_guardrail_ids(oracle_cfg["required_guardrail_ids"], set(oracle_cfg["required_guardrail_ids"]) - {victim})
        record("FI20", "deleting original guardrail ID fails baseline and runtime gates", ctrl_b_errs == [], len(f_b_errs) > 0 and missing_runtime == [victim], f"baseline_err={f_b_errs[:1]}, runtime_missing={missing_runtime}")

    # FI21: remove a new compensation dual case -> integrity gate fails
    if True:
        import copy as _copy
        ctrl_m_errs = verify_migration_integrity(suite_files, oracle_cfg, schema_sql)
        detected_both = True
        msgs = []
        for comp_id in ("core_rg1_derive_stage_entry_alias_order", "pipe_rg1_group_overwrite_closed_projection"):
            mut = _copy.deepcopy(suite_files)
            for _p, d in mut:
                d["cases"] = [c for c in d.get("cases", []) if c.get("id") != comp_id]
            m_errs = verify_migration_integrity(mut, oracle_cfg, schema_sql)
            detected_both = detected_both and any(comp_id in e for e in m_errs)
            msgs.extend(m_errs[:1])
        record("FI21", "removing either compensation dual case fails integrity gate", ctrl_m_errs == [], detected_both, f"errors={msgs[:2]}")

    # FI22: copy existing PRQL under new ID as compensation -> duplicate-input detector fails (even if manifest PRQL also updated)
    if True:
        import copy as _copy
        ctrl_m_errs = verify_migration_integrity(suite_files, oracle_cfg, schema_sql)
        mut_s = _copy.deepcopy(suite_files)
        manifest_orig = json.loads(MIGRATION_MANIFEST_PATH.read_text(encoding="utf-8"))
        mut_m = _copy.deepcopy(manifest_orig)
        existing_prql = core_by_id["core_001_from_all_ordered"]["prql"]
        for _p, d in mut_s:
            for c in d.get("cases", []):
                if c.get("id") == "core_rg1_derive_stage_entry_alias_order":
                    c["prql"] = existing_prql
        for c in mut_m["compensation_dual_cases"]:
            if c["id"] == "core_rg1_derive_stage_entry_alias_order":
                c["prql"] = existing_prql
        f_m_errs = verify_migration_integrity(mut_s, oracle_cfg, schema_sql, manifest=mut_m)
        record("FI22", "ID-only copy of existing PRQL rejected as duplicate coverage", ctrl_m_errs == [], any("duplicates an existing main case" in e for e in f_m_errs), f"fault={f_m_errs[:2]}")

    # FI23: documented divergence counted as ordinary dual is rejected
    if True:
        real_outcome = {"id": core83["id"], "suite_kind": "negative_and_guardrails", "kind": DOCUMENTED_DIVERGENCE_KIND, "category": "guardrail", "ok": True}
        ctrl_cat_errs = validate_outcome_categories([real_outcome])
        ctrl_c = compute_counts_from_details([real_outcome])
        bad_outcome = dict(real_outcome, category="sqlite_dual")
        f_cat_errs = validate_outcome_categories([bad_outcome])
        bad_counts = compute_counts_from_details([bad_outcome])
        bad_counts["sqlite_dual_passed"] = 1
        f_verify = verify_report_counts_match_details(bad_counts, [bad_outcome])
        record(
            "FI23", "documented divergence cannot be counted in ordinary sqlite dual",
            ctrl_cat_errs == [] and ctrl_c["guardrail_passed"] == 1 and ctrl_c["sqlite_dual_passed"] == 0,
            len(f_cat_errs) > 0 and f_verify is not None,
            f"cat_err={f_cat_errs[:1]}, verify={f_verify}",
        )

    # FI24: omitting any mandatory positive sub-obligation fails completeness check
    if True:
        err_c, rec_c = run_open_overwrite_diagnostic_case(g078, moonprql_bin, schema_sql, prqlc_bin)
        mandatory = mandatory_open_diag_sub_obligations(g078)
        ctrl_comp = evaluate_sub_obligation_completeness(g078["id"], mandatory, rec_c)
        missed_names = []
        for nm in mandatory:
            subset = [r for r in rec_c if r["obligation"] != nm]
            e_miss = evaluate_sub_obligation_completeness(g078["id"], mandatory, subset)
            if e_miss is not None:
                missed_names.append(nm)
        record("FI24", "omitting any mandatory positive sub-obligation fails", err_c is None and ctrl_comp is None and len(mandatory) >= 6, len(missed_names) == len(mandatory), f"mandatory={mandatory}, caught={len(missed_names)}/{len(mandatory)}")

    # FI25: report counts inconsistent with case details -> self-consistency gate fails
    if True:
        sample_outcomes = [
            {"id": "a", "suite_kind": "sqlite_dual_execution", "kind": "sqlite_dual_execution", "category": "sqlite_dual", "ok": True},
            {"id": "b", "suite_kind": "sqlite_math_execution", "kind": "sqlite_math_execution", "category": "sqlite_math", "ok": True},
            {"id": "c", "suite_kind": "dialect_matrix", "kind": "dialect_matrix", "category": "dialect_matrix", "ok": True},
            {"id": "d", "suite_kind": "negative_and_guardrails", "kind": "shared_negative", "category": "shared_negative", "ok": True},
            {"id": "e", "suite_kind": "negative_and_guardrails", "kind": "moonprql_guardrail", "category": "guardrail", "ok": True},
        ]
        good_counts = compute_counts_from_details(sample_outcomes)
        ctrl_err = verify_report_counts_match_details(good_counts, sample_outcomes)
        bad1 = dict(good_counts, guardrail_passed=99)
        bad2 = dict(good_counts, total_passed=good_counts["total_passed"] + 1)
        f1 = verify_report_counts_match_details(bad1, sample_outcomes)
        f2 = verify_report_counts_match_details(bad2, sample_outcomes)
        record("FI25", "report counts must equal recomputation from case details", ctrl_err is None, f1 is not None and f2 is not None, f"f1={f1}, f2={f2}")

    # FI26: lowering 328 threshold to 326 in baseline or effective CLI thresholds must fail integrity check
    if True:
        import copy as _copy
        ctrl_b = validate_baseline_integrity(oracle_cfg)
        bad_oc = _copy.deepcopy(oracle_cfg)
        bad_oc["min_sqlite_dual"] = 326
        f_b = validate_baseline_integrity(bad_oc)
        eff_thresholds = {
            "min_sqlite_dual": int(oracle_cfg["min_sqlite_dual"]),
            "min_sqlite_math": int(oracle_cfg["min_sqlite_math"]),
            "min_dialect_matrix": int(oracle_cfg["min_dialect_matrix"]),
            "min_shared_negatives": int(oracle_cfg["min_shared_negatives"]),
            "min_guardrails": int(oracle_cfg["min_guardrails"]),
            "min_duckdb_live": int(oracle_cfg["min_duckdb_live"]),
            "min_duckdb_dual": int(oracle_cfg["min_duckdb_dual"]),
            "min_postgres_live": int(oracle_cfg["min_postgres_live"]),
            "min_postgres_dual": int(oracle_cfg["min_postgres_dual"]),
        }
        eff_bad = dict(eff_thresholds, min_sqlite_dual=326)
        f_eff = validate_effective_thresholds(eff_bad)
        record("FI26", "lowering 328 threshold to 326 fails integrity self-check", ctrl_b == [] and validate_effective_thresholds(eff_thresholds) == [], any("min_sqlite_dual" in e for e in f_b) and any("min_sqlite_dual" in e for e in f_eff), f"b_err={f_b[:1]}, eff_err={f_eff[:1]}")

    # FI27 (extra): unknown case kind and new skip reason rejected
    if True:
        kind_errs = validate_guardrail_case_shape({"id": "unknown_k", "kind": "made_up_kind", "prql": "from t\n"})
        import copy as _copy
        bad_oc = _copy.deepcopy(oracle_cfg)
        bad_oc["allowed_skip_reasons"] = list(allowed) + ["anything_goes"]
        skip_errs = validate_baseline_integrity(bad_oc)
        record("FI27", "unknown case kind and unauthorized skip reason fail closed", validate_guardrail_case_shape(p087) == [], len(kind_errs) > 0 and len(skip_errs) > 0, f"kind_err={kind_errs[:1]}, skip_err={skip_errs[:1]}")

    return results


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
    # Optional independent frozen static expected (used by RG1 compensation dual cases): three-way agreement.
    if "expected_columns" in case or "expected_rows" in case:
        exp_cols = case.get("expected_columns")
        exp_rows = case.get("expected_rows")
        if not isinstance(exp_cols, list) or not exp_cols or not isinstance(exp_rows, list) or not exp_rows:
            return f"[{cid}] static expected_columns/expected_rows must both be non-empty lists when specified"
        exp_err_m = compare_expected_observation(cid, cols_m, rows_m, exp_cols, exp_rows, ordered, numeric_mode, label="frozen_static_expected")
        if exp_err_m is not None:
            return f"[{cid}] moonprql disagrees with independent static expected: {exp_err_m}\nSQL:\n{sql_m}"
        exp_err_p = compare_expected_observation(cid, cols_p, rows_p, exp_cols, exp_rows, ordered, numeric_mode, label="frozen_static_expected")
        if exp_err_p is not None:
            return f"[{cid}] prqlc disagrees with independent static expected: {exp_err_p}\nSQL:\n{sql_p}"
    return None




def run_dialect_matrix_case(
    cid: str,
    case: dict[str, Any],
    moonprql_bin: Path,
    prqlc_bin: Path,
    allowed_skip_reasons: tuple[str, ...],
    seen_dialects: set[str],
    dialect_skip_reasons: dict[str, int],
) -> str | None:
    prql = case["prql"]
    dialect = case["dialect"]
    seen_dialects.add(dialect)
    m_exp = case.get("moonprql_expect", "ok")
    p_exp = case.get("prqlc_expect", "ok")
    if m_exp not in ("ok", "err"):
        return f"[{cid}] invalid moonprql_expect value: {m_exp!r}"
    if p_exp not in ("ok", "err", "skip"):
        return f"[{cid}] invalid prqlc_expect value: {p_exp!r}"
    skip_err = validate_skip_reason(case, allowed_skip_reasons)
    if skip_err is not None:
        return skip_err
    if p_exp == "skip":
        sr = case["skip_reason"]
        dialect_skip_reasons[sr] = dialect_skip_reasons.get(sr, 0) + 1

    case_ok = True
    rc_m, sql_m, err_m = compile_moonprql(
        moonprql_bin, prql, dialect, error_json=(m_exp != "ok")
    )
    if m_exp == "ok":
        if rc_m != 0:
            case_ok = False
        else:
            for sub in case.get("moonprql_contains", []):
                if sub not in sql_m:
                    case_ok = False
            for sub in case.get("moonprql_not_contains", []):
                if sub in sql_m:
                    case_ok = False
    else:
        if rc_m != 1:
            case_ok = False
        elif "moonprql_error_code" in case:
            try:
                diag = json.loads(err_m.strip().splitlines()[0])
            except Exception:
                case_ok = False
            else:
                if diag.get("code") != case["moonprql_error_code"]:
                    case_ok = False

    if p_exp != "skip":
        rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, dialect)
        if p_exp == "ok":
            if rc_p != 0:
                case_ok = False
            else:
                for sub in case.get("prqlc_contains", []):
                    if sub not in sql_p:
                        case_ok = False
        elif rc_p == 0:
            case_ok = False

    if case_ok:
        return None
    return f"[{cid}] dialect matrix check failed on {dialect} (moonprql_expect={m_exp}, prqlc_expect={p_exp}, rc_m={rc_m})"


def run_shared_negative_case(cid: str, case: dict[str, Any], moonprql_bin: Path, prqlc_bin: Path) -> str | None:
    dialect = case.get("dialect", "sql.sqlite")
    prql = case["prql"]
    rc_m, _, err_m = compile_moonprql(moonprql_bin, prql, dialect, error_json=True)
    rc_p, _, err_p = compile_prqlc(prqlc_bin, prql, dialect)
    if rc_m != 1:
        return f"[{cid}] moonprql expected compile diagnostic rc=1, got rc={rc_m}: {err_m.strip()}"
    try:
        diag = json.loads(err_m.strip().splitlines()[0])
    except Exception as exc:
        return f"[{cid}] moonprql did not emit valid JSON diagnostic: {exc} ({err_m!r})"
    code = diag.get("code")
    expected_code = case.get("expected_code")
    if expected_code is not None and code != expected_code:
        return f"[{cid}] moonprql error code mismatch: got {code!r}, expected {expected_code!r}"
    is_usage_error = code == "invalid_argument" and (
        expected_code is None or not diag.get("span")
    )
    if not code or is_usage_error:
        return f"[{cid}] moonprql emitted non-compile error code: {diag}"
    if rc_p != 1 or not err_p.strip():
        return f"[{cid}] prqlc expected compile diagnostic rc=1 with stderr, got rc={rc_p}: {err_p!r}"
    return None


def run_moonprql_guardrail_case(cid: str, case: dict[str, Any], moonprql_bin: Path) -> str | None:
    dialect = case.get("dialect", "sql.sqlite")
    if case.get("generate") == "oversized_1mib_plus_1":
        prql = "#" + ("a" * (1024 * 1024)) + "\nfrom employees\n"
    else:
        prql = case["prql"]
    subcmd = case.get("subcommand", "compile")
    rc_m, _, err_m = compile_moonprql(
        moonprql_bin, prql, dialect, error_json=True, subcommand=subcmd
    )
    if rc_m != 1:
        return f"[{cid}] expected guardrail rc=1, got rc={rc_m}"
    try:
        diag = json.loads(err_m.strip().splitlines()[0])
    except Exception as exc:
        return f"[{cid}] guardrail did not emit valid JSON diagnostic: {exc} ({err_m!r})"
    if diag.get("code") != case["expected_code"]:
        return f"[{cid}] guardrail code mismatch: got {diag.get('code')!r}, expected {case['expected_code']!r}"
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
        rc_st = run_self_test(moonprql_arg=args.moonprql, prqlc_arg=args.prqlc)
        if args.json_report is not None:
            rg1_list = list(RG1_SELF_TEST_RESULTS)
            st_doc = {
                "kind": "oracle_diff_self_test_report",
                "ok": rc_st == 0,
                "legacy_self_test_groups_passed": 6,
                "rg1_fault_injection_checks_total": len(rg1_list),
                "rg1_fault_injection_checks_passed": sum(1 for r in rg1_list if r["ok"]),
                "rg1_results": rg1_list,
            }
            args.json_report.parent.mkdir(parents=True, exist_ok=True)
            args.json_report.write_bytes((json.dumps(st_doc, indent=2, ensure_ascii=False) + "\n").encode("utf-8"))
        return rc_st

    if args.baseline != BASELINE_PATH:
        baseline = load_baseline(args.baseline)
        oracle_cfg = baseline["oracle"]

    # Fail-closed baseline and effective threshold floor checks (cannot be weakened via baseline or CLI override).
    baseline_errs = validate_baseline_integrity(oracle_cfg)
    if baseline_errs:
        raise RuntimeError("Acceptance baseline integrity check failed: " + "; ".join(baseline_errs))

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
    eff_thresholds_map = {
        "min_sqlite_dual": min_sqlite_dual,
        "min_sqlite_math": min_sqlite_math,
        "min_dialect_matrix": min_dialect_matrix,
        "min_shared_negatives": min_shared_negatives,
        "min_guardrails": min_guardrails,
        "min_duckdb_live": int(oracle_cfg["min_duckdb_live"]),
        "min_duckdb_dual": int(oracle_cfg["min_duckdb_dual"]),
        "min_postgres_live": int(oracle_cfg["min_postgres_live"]),
        "min_postgres_dual": int(oracle_cfg["min_postgres_dual"]),
    }
    eff_errs = validate_effective_thresholds(eff_thresholds_map)
    if eff_errs:
        raise RuntimeError("Effective non-weakening threshold check failed: " + "; ".join(eff_errs))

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
    dialect_skip_reasons: dict[str, int] = {}
    failures: list[str] = []
    main_outcomes: list[dict[str, Any]] = []
    guardrail_results: list[dict[str, Any]] = []

    # Static migration integrity check for repository formal Oracle runs (pure repo-tracked data, no _build dependency).
    run_manifest_check = args.oracle_dir.resolve() == ORACLE_DIR.resolve()
    migration_integrity_errors: list[str] = []
    if run_manifest_check:
        migration_integrity_errors = verify_migration_integrity(suite_files, oracle_cfg, schema_sql)
        for me in migration_integrity_errors:
            failures.append(f"[migration-integrity] {me}")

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

            case_kind = case.get("kind") if isinstance(case.get("kind"), str) else suite_kind

            if suite_kind == "sqlite_dual_execution":
                err = run_sqlite_dual_case(cid, case, moonprql_bin, prqlc_bin, schema_sql)
                if err is not None:
                    failures.append(err)
                main_outcomes.append({
                    "id": cid, "file": path.name, "suite_kind": suite_kind, "kind": case_kind,
                    "category": classify_main_case_category(suite_kind, case_kind), "ok": err is None, "skipped": False,
                })

            elif suite_kind == "sqlite_math_execution":
                if not sqlite_math_available:
                    main_outcomes.append({
                        "id": cid, "file": path.name, "suite_kind": suite_kind, "kind": case_kind,
                        "category": classify_main_case_category(suite_kind, case_kind), "ok": False, "skipped": True,
                    })
                    continue
                err = run_sqlite_dual_case(cid, case, moonprql_bin, prqlc_bin, schema_sql)
                if err is not None:
                    failures.append(err)
                main_outcomes.append({
                    "id": cid, "file": path.name, "suite_kind": suite_kind, "kind": case_kind,
                    "category": classify_main_case_category(suite_kind, case_kind), "ok": err is None, "skipped": False,
                })

            elif suite_kind == "dialect_matrix":
                err = run_dialect_matrix_case(
                    cid, case, moonprql_bin, prqlc_bin, allowed_skip_reasons, seen_dialects, dialect_skip_reasons
                )
                if err is not None:
                    failures.append(err)
                main_outcomes.append({
                    "id": cid, "file": path.name, "suite_kind": suite_kind, "kind": case_kind,
                    "category": classify_main_case_category(suite_kind, case_kind), "ok": err is None, "skipped": False,
                })

            elif suite_kind == "negative_and_guardrails":
                kind = case["kind"]
                err: str | None = None
                g_extra: dict[str, Any] = {}
                shape_errs = validate_guardrail_case_shape(case)
                if shape_errs:
                    err = shape_errs[0]
                elif kind == "shared_negative":
                    err = run_shared_negative_case(cid, case, moonprql_bin, prqlc_bin)
                elif kind == "moonprql_guardrail":
                    err = run_moonprql_guardrail_case(cid, case, moonprql_bin)
                elif kind == "identifier_sqlite_safety":
                    try:
                        verify_identifier_sqlite_safety(moonprql_bin)
                    except Exception as exc:
                        err = f"[{cid}] {exc}"
                elif kind == "moonprql_sqlite_assert":
                    err = run_moonprql_sqlite_assert_case(case, moonprql_bin, schema_sql)
                elif kind == OPEN_OVERWRITE_DIAG_KIND:
                    err, sub_recs = run_open_overwrite_diagnostic_case(case, moonprql_bin, schema_sql, prqlc_bin)
                    g_extra["sub_obligations"] = sub_recs
                    g_extra["mandatory_sub_obligations"] = mandatory_open_diag_sub_obligations(case)
                elif kind == DOCUMENTED_DIVERGENCE_KIND:
                    err, sub_recs, div_info = run_documented_divergence_case(case, moonprql_bin, prqlc_bin, schema_sql)
                    g_extra["sub_obligations"] = sub_recs
                    g_extra["documented_divergence_evidence"] = div_info
                    if div_info.get("counted_as_dual_equivalence") is not False:
                        err = f"[{cid}] documented divergence incorrectly flagged as dual equivalence"
                else:
                    err = f"[{cid}] unknown negative_and_guardrails kind: {kind!r}"

                if err is not None:
                    failures.append(err)
                cat = classify_main_case_category(suite_kind, kind)
                main_outcomes.append({
                    "id": cid, "file": path.name, "suite_kind": suite_kind, "kind": kind,
                    "category": cat, "ok": err is None, "skipped": False,
                })
                if cat == "guardrail":
                    g_rec: dict[str, Any] = {"id": cid, "kind": kind, "ok": err is None}
                    g_rec.update(g_extra)
                    guardrail_results.append(g_rec)
            else:
                failures.append(f"[{path.name}] unknown suite kind: {suite_kind!r}")

    # All summary counts are derived from main-case detail records, never hand-maintained tallies.
    category_integrity_errors = validate_outcome_categories(main_outcomes)
    for ce in category_integrity_errors:
        failures.append(ce)

    computed = compute_counts_from_details(main_outcomes)
    sqlite_dual_passed = computed["sqlite_dual_passed"]
    sqlite_math_passed = computed["sqlite_math_passed"]
    sqlite_math_skipped = computed["sqlite_math_skipped"]
    dialect_matrix_passed = computed["dialect_matrix_passed"]
    shared_negative_passed = computed["shared_negative_passed"]
    guardrail_passed = computed["guardrail_passed"]

    passed_guardrail_ids = {o["id"] for o in main_outcomes if o.get("category") == "guardrail" and o.get("ok") is True and not o.get("skipped")}
    if guardrail_passed != len(passed_guardrail_ids):
        failures.append(
            f"guardrail_passed ({guardrail_passed}) disagrees with distinct passed guardrail IDs ({len(passed_guardrail_ids)})"
        )

    missing_suites = [s for s in required_suites if s not in seen_suites]
    if missing_suites:
        failures.append(f"missing required oracle suite kinds: {missing_suites}")
    missing_dialects = [d for d in required_dialects if d not in seen_dialects]
    if missing_dialects:
        failures.append(f"dialect matrix missing required SQL dialects: {missing_dialects}")
    missing_guardrails = compute_missing_guardrail_ids(required_guardrail_ids, passed_guardrail_ids)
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

    sub_obligation_total = 0
    sub_obligation_passed = 0
    sub_obligation_failed = 0
    for gr in guardrail_results:
        for sr in gr.get("sub_obligations", []):
            sub_obligation_total += 1
            if sr.get("executed") is True and sr.get("ok") is True:
                sub_obligation_passed += 1
            else:
                sub_obligation_failed += 1

    # Self-consistency verification of counts vs main case details before emitting report.
    counts = {
        "sqlite_dual_passed": sqlite_dual_passed,
        "sqlite_math_passed": sqlite_math_passed,
        "sqlite_math_skipped": sqlite_math_skipped,
        "dialect_matrix_passed": dialect_matrix_passed,
        "shared_negative_passed": shared_negative_passed,
        "guardrail_passed": guardrail_passed,
        "total_passed": computed["total_passed"],
        "main_cases_attempted": len(main_outcomes),
        "guardrail_classic_passed": sum(1 for o in main_outcomes if o.get("category") == "guardrail" and o.get("ok") and o.get("kind") not in (OPEN_OVERWRITE_DIAG_KIND, DOCUMENTED_DIVERGENCE_KIND)),
        "open_overwrite_diagnostic_guardrail_passed": sum(1 for o in main_outcomes if o.get("category") == "guardrail" and o.get("ok") and o.get("kind") == OPEN_OVERWRITE_DIAG_KIND),
        "documented_divergence_passed": sum(1 for o in main_outcomes if o.get("category") == "guardrail" and o.get("ok") and o.get("kind") == DOCUMENTED_DIVERGENCE_KIND),
    }
    count_mismatch = verify_report_counts_match_details(counts, main_outcomes)
    if count_mismatch is not None:
        failures.append(count_mismatch)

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

    try:
        git_head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, capture_output=True, text=True, check=False).stdout.strip() or None
    except Exception:
        git_head = None

    oracle_file_hashes: dict[str, str | None] = {}
    for p, _doc in suite_files:
        oracle_file_hashes[p.name] = sha256_file(p)
    live_suite_p = Path(args.oracle_dir) / "06_live_engines.json"
    if live_suite_p.is_file():
        oracle_file_hashes["06_live_engines.json"] = sha256_file(live_suite_p)

    report = {
        "kind": "oracle_diff_report",
        "ok": len(failures) == 0,
        "sqlite_version": sqlite_ver,
        "sqlite_math_available": sqlite_math_available,
        "prqlc_version": prqlc_ver,
        "counts": counts,
        "dialect_skip_reasons": dialect_skip_reasons,
        "thresholds": {
            "min_sqlite_dual": min_sqlite_dual,
            "min_sqlite_math": min_sqlite_math,
            "min_dialect_matrix": min_dialect_matrix,
            "min_shared_negatives": min_shared_negatives,
            "min_guardrails": min_guardrails,
        },
        "execution_scope": {
            "sqlite_core_equivalent_dual_executions": sqlite_dual_passed,
            "sqlite_math_equivalent_dual_executions": sqlite_math_passed,
            "sqlite_equivalent_dual_executions_total": sqlite_dual_passed + sqlite_math_passed,
            "guardrail_main_cases_passed": guardrail_passed,
            "guardrail_main_cases_note": "guardrails contain classic assertions, 3 open-overwrite diagnostic guardrails and 1 documented divergence; they are never counted as live dual execution equivalence.",
            "documented_divergence_main_cases": counts["documented_divergence_passed"],
            "open_overwrite_diagnostic_guardrail_main_cases": counts["open_overwrite_diagnostic_guardrail_passed"],
            "sub_obligations_not_added_to_main_counts": True,
            "skipped_cases_in_scope": sqlite_math_skipped,
        },
        "sub_obligation_summary": {
            "total": sub_obligation_total,
            "passed": sub_obligation_passed,
            "failed": sub_obligation_failed,
        },
        "coverage_integrity": {
            "manifest_checked": run_manifest_check,
            "manifest_ok": run_manifest_check and not migration_integrity_errors,
            "manifest_errors": migration_integrity_errors,
            "baseline_integrity_ok": not baseline_errs,
            "effective_thresholds_floor_ok": not eff_errs,
            "original_48_guardrail_ids_preserved_in_baseline": all(g in required_guardrail_ids for g in ORIGINAL_48_GUARDRAIL_IDS),
            "main_case_ids_unique": len({o["id"] for o in main_outcomes}) == len(main_outcomes),
            "distinct_main_case_ids": len({o["id"] for o in main_outcomes}),
            "compensation_dual_case_ids": ["core_rg1_derive_stage_entry_alias_order", "pipe_rg1_group_overwrite_closed_projection"],
            "distinct_passed_guardrail_ids": len(passed_guardrail_ids),
        },
        "metadata": {
            "git_head": git_head,
            "moonprql_path": str(moonprql_bin),
            "moonprql_cli_sha256": sha256_file(moonprql_bin),
            "prqlc_path": str(prqlc_bin),
            "prqlc_sha256": sha256_file(prqlc_bin),
            "prqlc_version": prqlc_ver,
            "baseline_path_name": args.baseline.name,
            "baseline_sha256": sha256_file(args.baseline),
            "schema_sql_sha256": sha256_bytes(schema_sql.encode("utf-8")),
            "migration_manifest_sha256": sha256_file(MIGRATION_MANIFEST_PATH),
            "oracle_file_sha256": oracle_file_hashes,
            "script_sha256": sha256_file(Path(__file__).resolve()),
        },
        "guardrail_results": guardrail_results,
        "failures": failures,
    }
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2, ensure_ascii=False) + "\n").encode("utf-8"))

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
