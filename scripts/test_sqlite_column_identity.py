#!/usr/bin/env python3
"""Permanent semantic-contract and differential regression baseline (Batch 1A).

This script verifies MoonPRQL's generated SQL against *independent* SQLite SQL
and hand-computed expectations.  It does NOT modify the compiler and never uses
MoonPRQL output as its own correctness oracle.

Coverage:
  * 640-case differential matrix:
      2 datasets x 2 input states (OPEN / CLOSED) x 8 compute ops (T01-T08)
      x 5 consumers (C01-C05) x 4 organizations (INLINE / LET / VIEW / CTAS).
  * 64 independently checked materialized intermediate relations
      (2 datasets x 2 input states x 8 ops x VIEW / CTAS), including the
      8 downstream cases whose empty results coincidentally match.
  * Minimal reproductions B03 (amount overwrite / stale rows) and B04
      (SQLite case-insensitive identifier collisions).
  * R01 wildcard/alias visibility evidence (OPEN vs CLOSED, lineage, and an
      optional upstream prqlc 0.13.14 comparison when a matching binary exists).
  * INV-02/INV-05 protective controls (qualified source references, derive
      tuple vs staged scoping, explicit select diagnostics, self-join, colon
      fields, NULL preservation).
  * 13 SQL targets x 2 compile-shape probes (26 real CLI compilations).
  * Test-tool negative self-tests (fault injection into checkers/comparators).

Modes:
  strict    Real semantic acceptance.  Exits non-zero while confirmed semantic
            errors remain, and prints unresolved (OPEN_QUESTION) cases separately.
  baseline  Compares the current execution against the frozen known-failure
            baseline.  Exits 0 only when there is no drift; prints
            "BASELINE MATCHED" and "SEMANTIC FAILURES REMAIN", never claiming the
            compiler is correct.

Exit codes:
  0  selected mode's requirement is satisfied (strict: no confirmed failures;
     baseline: exact frozen-baseline match with known failures still present)
  1  semantic failures (strict) or baseline drift (baseline)
  2  argument / environment / harness / baseline-format / self-test failure

Usage:
  python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode strict
  python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode baseline
  python -B scripts/test_sqlite_column_identity.py --self-test
  python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode strict --case B03A-VIEW
  python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode baseline --report /tmp/batch1a-report.json
  python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode strict --prqlc /path/to/prqlc --require-prqlc

Only the Python standard library is used in addition to the repository's
read-only `oracle_common` invocation helpers.
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
from collections import Counter
import copy
from dataclasses import dataclass, field
from enum import Enum
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import (  # noqa: E402  (read-only reuse)
    compile_moonprql,
    compile_prqlc,
    resolve_prqlc,
    verify_prqlc_version,
)

DEFAULT_BASELINE = REPO_ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"
EXPECTED_PRQLC_PREFIX = "prqlc 0.13.14"
SQLITE_MEMORY = ":memory:"
ORIGINAL_TABLE_SQL = "CREATE TABLE t (id INTEGER, amount INTEGER, dept TEXT)"
COMPILE_TIMEOUT = 30
BASELINE_FORMAT_VERSION = 2
FAILURE_SIGNATURE_SCHEMA = 1


# ---------------------------------------------------------------------------
# Status model and case records
# ---------------------------------------------------------------------------


class Status(str, Enum):
    MATCH = "MATCH"
    VALUE_MISMATCH = "VALUE_MISMATCH"
    SHAPE_MISMATCH = "SHAPE_MISMATCH"
    COLUMN_IDENTITY_MISMATCH = "COLUMN_IDENTITY_MISMATCH"
    COMPILE_REJECTED = "COMPILE_REJECTED"
    SQL_EXECUTION_ERROR = "SQL_EXECUTION_ERROR"
    TIMEOUT = "TIMEOUT"
    HARNESS_ERROR = "HARNESS_ERROR"
    OPEN_QUESTION = "OPEN_QUESTION"
    NOT_RUN = "NOT_RUN"


CONFIRMED_FAILURE_STATUSES = frozenset(
    {
        Status.VALUE_MISMATCH,
        Status.SHAPE_MISMATCH,
        Status.COLUMN_IDENTITY_MISMATCH,
        Status.COMPILE_REJECTED,
        Status.SQL_EXECUTION_ERROR,
        Status.TIMEOUT,
    }
)
UNRESOLVED_STATUSES = frozenset({Status.OPEN_QUESTION, Status.NOT_RUN})
CONFIRMED_FAILURE_KINDS = frozenset(s.value for s in CONFIRMED_FAILURE_STATUSES)

# Case execution obligations are static properties of the case definition and
# are decided before execution.  They are independent of whether a case is a
# frozen known failure.
OBLIGATION_REQUIRED = "REQUIRED"
OBLIGATION_ADJUDICATION_PENDING = "ADJUDICATION_PENDING"
OBLIGATION_OPTIONAL_UPSTREAM = "OPTIONAL_UPSTREAM"
VALID_OBLIGATIONS = frozenset(
    {OBLIGATION_REQUIRED, OBLIGATION_ADJUDICATION_PENDING, OBLIGATION_OPTIONAL_UPSTREAM}
)
UPSTREAM_TOOL_STATUSES = frozenset(
    {"NOT_CONFIGURED", "NOT_FOUND", "VERSION_MISMATCH", "AVAILABLE"}
)


@dataclass
class CaseResult:
    case_id: str
    group: str
    status: Status
    contract: str
    defect: str | None = None
    detail: str = ""
    expected: Any = None
    observed: Any = None
    notes: dict[str, Any] = field(default_factory=dict)

    def to_json(self) -> dict[str, Any]:
        return {
            "case_id": self.case_id,
            "group": self.group,
            "status": self.status.value,
            "contract": self.contract,
            "defect": self.defect,
            "detail": self.detail,
            "expected": self.expected,
            "observed": self.observed,
            "notes": self.notes,
        }


def make_result(
    case_id: str,
    group: str,
    status: Status,
    contract: str,
    *,
    defect: str | None = None,
    detail: str = "",
    expected: Any = None,
    observed: Any = None,
    notes: dict[str, Any] | None = None,
) -> CaseResult:
    return CaseResult(
        case_id=case_id,
        group=group,
        status=status,
        contract=contract,
        defect=defect,
        detail=detail,
        expected=expected,
        observed=observed,
        notes=notes or {},
    )


# ---------------------------------------------------------------------------
# Datasets, operators, consumers, organizations (the 640-case matrix)
# ---------------------------------------------------------------------------

DATA_D0: list[tuple[Any, ...]] = [
    (1, 9, "A"),
    (2, 2, "A"),
    (3, 13, "B"),
    (4, 6, "B"),
]
DATA_D1: list[tuple[Any, ...]] = [
    (1, None, "A"),
    (2, 3, None),
    (3, 3, None),
    (4, -5, "B"),
]
DATASETS: dict[str, list[tuple[Any, ...]]] = {"D0": DATA_D0, "D1": DATA_D1}
INPUT_STATES = ("OPEN", "CLOSED")
METHODS = ("INLINE", "LET", "VIEW", "CTAS")


@dataclass(frozen=True)
class TOp:
    code: str
    prql: str
    ref_expr: str
    ref_filter: str | None = None


T_OPS: list[TOp] = [
    TOp("T01", "derive {amount = amount * 2}\n", "amount * 2"),
    TOp("T02", "derive {amount = 100}\n", "100"),
    TOp(
        "T03",
        "derive {amount = amount + 2}\nderive {amount = amount * 2}\n",
        "(amount + 2) * 2",
    ),
    TOp("T04", "derive {amount = -amount}\n", "-amount"),
    TOp(
        "T05",
        "derive {\n  amount = case [\n    amount > 5 => 8,\n    true => 2\n  ]\n}\n",
        "CASE WHEN amount > 5 THEN 8 ELSE 2 END",
    ),
    TOp("T06", "select {*, amount = id}\n", "id"),
    TOp(
        "T07",
        "sort id\nderive {amount = row_number this}\nfilter amount > 0\n",
        "ROW_NUMBER() OVER (ORDER BY id)",
        "amount > 0",
    ),
    TOp(
        "T08",
        "sort id\nderive {amount = lag 1 amount}\nfilter id > 0\n",
        "LAG(amount) OVER (ORDER BY id)",
        "id > 0",
    ),
]
T_BY_CODE = {t.code: t for t in T_OPS}


@dataclass(frozen=True)
class Consumer:
    code: str
    prql: str
    expected_names: tuple[str, ...]
    ordered: bool


CONSUMERS: list[Consumer] = [
    Consumer("C01", "select {id, amount}\n", ("id", "amount"), False),
    Consumer(
        "C02",
        "filter amount > 4\nselect {id, amount}\n",
        ("id", "amount"),
        False,
    ),
    Consumer("C03", "aggregate {s = sum amount}\n", ("s",), False),
    Consumer(
        "C04",
        "sort {amount, id}\ntake 2\nselect {id, amount}\n",
        ("id", "amount"),
        True,
    ),
    Consumer(
        "C05",
        "group dept (\n  aggregate {s = sum amount}\n)\n",
        ("dept", "s"),
        False,
    ),
]
C_BY_CODE = {c.code: c for c in CONSUMERS}


def input_prql(state: str) -> str:
    if state == "OPEN":
        return "from t\n"
    if state == "CLOSED":
        return "from t\nselect {id, amount, dept}\n"
    raise ValueError(f"unknown input state: {state}")


def matrix_case_id(ds: str, state: str, tcode: str, ccode: str, method: str) -> str:
    return f"{ds}-{state}-{tcode}-{ccode}-{method}"


def mid_case_id(ds: str, state: str, tcode: str, method: str) -> str:
    return f"MID-{ds}-{state}-{tcode}-{method}"


def reference_sql(t: TOp, c: Consumer) -> str:
    """Independent hand-written SQLite reference for one T x C combination.

    The reference never consumes MoonPRQL output: `a` computes the expected new
    `amount` directly from the raw input table `t`; an optional `b` applies the
    operator's own filter over the newly computed alias.
    """
    ctes = [f"a AS (SELECT id, dept, {t.ref_expr} AS amount FROM t)"]
    src = "a"
    if t.ref_filter is not None:
        ctes.append(f"b AS (SELECT * FROM a WHERE {t.ref_filter})")
        src = "b"
    prefix = "WITH " + ", ".join(ctes) + " "
    if c.code == "C01":
        body = f"SELECT id, amount FROM {src}"
    elif c.code == "C02":
        body = f"SELECT id, amount FROM {src} WHERE amount > 4"
    elif c.code == "C03":
        body = f"SELECT COALESCE(SUM(amount), 0) AS s FROM {src}"
    elif c.code == "C04":
        body = f"SELECT id, amount FROM {src} ORDER BY amount, id LIMIT 2"
    elif c.code == "C05":
        body = f"SELECT dept, COALESCE(SUM(amount), 0) AS s FROM {src} GROUP BY dept"
    else:
        raise ValueError(f"unknown consumer {c.code}")
    return prefix + body


# ---------------------------------------------------------------------------
# Special-case inventory (stable IDs)
# ---------------------------------------------------------------------------

DIALECT_TARGETS = (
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

SPECIAL_CASES: list[tuple[str, str]] = [
    ("B03A-INLINE", "b03"),
    ("B03A-VIEW", "b03"),
    ("B03A-CTAS", "b03"),
    ("B03B-STAGE1-VIEW", "b03"),
    ("B03B-STAGE1-CTAS", "b03"),
    ("B03B-STAGE2-MID-VIEW", "b03"),
    ("B03B-STAGE2-MID-CTAS", "b03"),
    ("B03B-STAGE3-VIEW", "b03"),
    ("B03B-STAGE3-CTAS", "b03"),
    ("B03C-INLINE", "b03"),
    ("B03C-MID-VIEW", "b03"),
    ("B03C-MID-CTAS", "b03"),
    ("B03C-VIEW", "b03"),
    ("B03C-CTAS", "b03"),
    ("B03D-INNER-INLINE", "b03"),
    ("B03D-INNER-MID-VIEW", "b03"),
    ("B03D-INNER-MID-CTAS", "b03"),
    ("B03D-INNER-VIEW", "b03"),
    ("B03D-INNER-CTAS", "b03"),
    ("B03D-LEFT-INLINE", "b03"),
    ("B03D-LEFT-MID-VIEW", "b03"),
    ("B03D-LEFT-MID-CTAS", "b03"),
    ("B03D-LEFT-VIEW", "b03"),
    ("B03D-LEFT-CTAS", "b03"),
    ("B03D-CONTROL-VIEW", "b03"),
    ("B04-01-INLINE", "b04"),
    ("B04-01-MID-VIEW", "b04"),
    ("B04-01-MID-CTAS", "b04"),
    ("B04-01-VIEW", "b04"),
    ("B04-01-CTAS", "b04"),
    ("B04-02-INLINE", "b04"),
    ("B04-02-MID-VIEW", "b04"),
    ("B04-02-MID-CTAS", "b04"),
    ("B04-02-VIEW", "b04"),
    ("B04-02-CTAS", "b04"),
    ("B04-03-INLINE", "b04"),
    ("B04-03-MID-VIEW", "b04"),
    ("B04-03-MID-CTAS", "b04"),
    ("B04-03-VIEW", "b04"),
    ("B04-03-CTAS", "b04"),
    ("B04-03-SELECT-VIEW", "b04"),
    ("B04-03-SELECT-CTAS", "b04"),
    ("B04-04-MID-VIEW", "b04"),
    ("B04-04-MID-CTAS", "b04"),
    ("B04-04-VIEW", "b04"),
    ("B04-04-CTAS", "b04"),
    ("R01-OPEN-ALIAS-FIRST", "r01"),
    ("R01-CLOSED-ALIAS-FIRST", "r01"),
    ("R01-OPEN-ALIAS-LAST", "r01"),
    ("R01-CLOSED-ALIAS-LAST", "r01"),
    ("R01-OPEN-ID-ALIAS-FIRST", "r01"),
    ("R01-CLOSED-ID-ALIAS-FIRST", "r01"),
    ("R01-OPEN-ID-ALIAS-LAST", "r01"),
    ("R01-CLOSED-ID-ALIAS-LAST", "r01"),
    ("R01-OPEN-QUALIFIED-WILDCARD", "r01"),
    ("R01-OPEN-LET", "r01"),
    ("R01-INLINE-LITERAL", "r01"),
    ("R01-OPEN-PRE-REFERENCED", "r01"),
    ("R01-UPSTREAM-PRQLC", "r01"),
    ("LINEAGE-T01", "lineage"),
    ("LINEAGE-JOIN", "lineage"),
    ("LINEAGE-AGREE-T01", "lineage"),
    ("LINEAGE-AGREE-JOIN", "lineage"),
    ("CTRL-OLD-NEW-QUALIFIED", "control"),
    ("CTRL-TUPLE-DERIVE", "control"),
    ("CTRL-SEPARATE-DERIVE", "control"),
    ("CTRL-EXPLICIT-SELECT-DIAG", "control"),
    ("CTRL-SELFJOIN", "control"),
    ("CTRL-COLON-FIELD", "control"),
    ("CTRL-CLOSED-SELECT", "control"),
    ("CTRL-NULL-PRESERVE", "control"),
]
SPECIAL_CASES.extend(
    (f"DIALECT-{target}-{key}", "dialect")
    for target in DIALECT_TARGETS
    for key in ("A", "B")
)
SPECIAL_CASE_MAP = {cid: grp for cid, grp in SPECIAL_CASES}


def build_inventory(entries: list[tuple[str, str]]) -> dict[str, str]:
    """Build an inventory mapping after checking raw IDs for duplicates.

    Duplicate detection happens on the raw definition list, *before* any dict
    insertion can silently overwrite an earlier definition.
    """
    ids = [cid for cid, _ in entries]
    dup = sorted(cid for cid, n in Counter(ids).items() if n > 1)
    if dup:
        raise RuntimeError(f"duplicate case IDs in static inventory: {dup[:10]}")
    return {cid: grp for cid, grp in entries}


def static_inventory_entries() -> list[tuple[str, str]]:
    """Raw deterministic case-definition list (IDs not yet placed in a dict)."""
    entries: list[tuple[str, str]] = []
    for ds in DATASETS:
        for state in INPUT_STATES:
            for t in T_OPS:
                for c in CONSUMERS:
                    for method in METHODS:
                        entries.append(
                            (matrix_case_id(ds, state, t.code, c.code, method), "matrix")
                        )
    for ds in DATASETS:
        for state in INPUT_STATES:
            for t in T_OPS:
                for method in ("VIEW", "CTAS"):
                    entries.append((mid_case_id(ds, state, t.code, method), "mid"))
    entries.extend(SPECIAL_CASES)
    return entries


def static_inventory() -> dict[str, str]:
    """Every required case ID mapped to its group; deterministic order."""
    return build_inventory(static_inventory_entries())


def static_obligations(inventory_map: dict[str, str]) -> dict[str, str]:
    """Static execution obligations, decided before any case runs.

    788 cases are REQUIRED, the 12 R01 project-observation variants are
    ADJUDICATION_PENDING, and R01-UPSTREAM-PRQLC is OPTIONAL_UPSTREAM.
    """
    pending_ids = {cid for cid, _ in R01_VARIANTS}
    optional_ids = {"R01-UPSTREAM-PRQLC"}
    if pending_ids & optional_ids:
        raise RuntimeError("R01_variants overlaps OPTIONAL_UPSTREAM case")
    unknown = (pending_ids | optional_ids) - set(inventory_map)
    if unknown:
        raise RuntimeError(f"obligation references unknown cases: {sorted(unknown)}")
    bad_group = [
        cid
        for cid in pending_ids | optional_ids
        if inventory_map.get(cid) != "r01"
    ]
    if bad_group:
        raise RuntimeError(f"obligation outside r01 group: {sorted(bad_group)}")
    obligations: dict[str, str] = {}
    for cid in inventory_map:
        if cid in optional_ids:
            obligations[cid] = OBLIGATION_OPTIONAL_UPSTREAM
        elif cid in pending_ids:
            obligations[cid] = OBLIGATION_ADJUDICATION_PENDING
        else:
            obligations[cid] = OBLIGATION_REQUIRED
    return obligations


def inventory_sha256(ids: list[str]) -> str:
    return hashlib.sha256("\n".join(sorted(ids)).encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# Independent expectation helpers
# ---------------------------------------------------------------------------


def expected_transform(rows: list[tuple[Any, ...]], tcode: str) -> dict[int, dict[str, Any]]:
    """Hand-computed expected relation values keyed by unique `id`."""
    ordered = sorted(rows, key=lambda r: r[0])
    lag_by_id: dict[int, Any] = {}
    prev: Any = None
    for row in ordered:
        lag_by_id[row[0]] = prev
        prev = row[1]
    out: dict[int, dict[str, Any]] = {}
    for index, (idv, amount, dept) in enumerate(ordered, start=1):
        if tcode == "T01":
            new_amount: Any = None if amount is None else amount * 2
        elif tcode == "T02":
            new_amount = 100
        elif tcode == "T03":
            new_amount = None if amount is None else (amount + 2) * 2
        elif tcode == "T04":
            new_amount = None if amount is None else -amount
        elif tcode == "T05":
            # SQL `NULL > 5` is NULL (not true) -> ELSE branch.
            new_amount = 8 if (amount is not None and amount > 5) else 2
        elif tcode == "T06":
            new_amount = idv
        elif tcode == "T07":
            new_amount = index
        elif tcode == "T08":
            new_amount = lag_by_id[idv]
        else:
            raise ValueError(f"unknown T code {tcode}")
        out[idv] = {"id": idv, "amount": new_amount, "dept": dept}
    return out


def expected_mid_tuples(rows: list[tuple[Any, ...]], tcode: str) -> list[tuple[Any, ...]]:
    exp = expected_transform(rows, tcode)
    return [(v["id"], v["amount"], v["dept"]) for _, v in sorted(exp.items())]


# ---------------------------------------------------------------------------
# Compiler wrapper (compile-result cache only; never caches executions)
# ---------------------------------------------------------------------------


@dataclass
class CompileOutcome:
    rc: int
    sql: str
    stderr: str
    timed_out: bool = False

    @property
    def ok(self) -> bool:
        return (not self.timed_out) and self.rc == 0 and bool(self.sql.strip())


class Compiler:
    def __init__(self, bin_path: Path) -> None:
        self.bin_path = bin_path
        self.cache: dict[tuple[str, str], CompileOutcome] = {}
        self.requests = 0
        self.subprocess_calls = 0

    def compile(self, source: str, dialect: str = "sql.sqlite") -> CompileOutcome:
        self.requests += 1
        key = (dialect, source)
        cached = self.cache.get(key)
        if cached is not None:
            return cached
        self.subprocess_calls += 1
        try:
            rc, out, err = compile_moonprql(self.bin_path, source, dialect)
        except subprocess.TimeoutExpired:
            outcome = CompileOutcome(124, "", f"compile timed out after {COMPILE_TIMEOUT}s", True)
        except OSError as exc:
            outcome = CompileOutcome(127, "", f"failed to launch compiler: {exc}", False)
        else:
            outcome = CompileOutcome(rc, out, err, False)
        self.cache[key] = outcome
        return outcome


def default_bin_path() -> Path:
    name = "moonprql.exe" if os.name == "nt" else "moonprql"
    candidates = [
        REPO_ROOT / "_build" / "cli-stage" / name,
        REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonprql" / name,
    ]
    for path in candidates:
        if path.is_file():
            return path
    return candidates[0]


def resolve_bin(explicit: str | None) -> Path:
    if explicit is not None:
        path = Path(explicit).resolve()
    else:
        env = os.environ.get("MOONPRQL_BIN")
        path = Path(env).resolve() if env else default_bin_path()
    if not path.is_file():
        raise FileNotFoundError(
            f"MoonPRQL CLI binary not found at {path}; run `python scripts/build_cli.py` "
            "or pass --bin <path>"
        )
    return path


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------------------
# SQLite execution and strict comparison helpers
# ---------------------------------------------------------------------------


class CheckFailure(AssertionError):
    """Raised by checker logic when an expectation is violated."""


def require(cond: bool, message: str) -> None:
    if not cond:
        raise CheckFailure(message)


def fresh_sqlite(rows: list[tuple[Any, ...]], extra_sql: str = "") -> sqlite3.Connection:
    con = sqlite3.connect(SQLITE_MEMORY)
    con.execute(ORIGINAL_TABLE_SQL)
    if rows:
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", rows)
    if extra_sql:
        con.executescript(extra_sql)
    return con


def execute_query(con: sqlite3.Connection, sql: str) -> tuple[list[str], list[tuple[Any, ...]]]:
    cur = con.execute(sql.strip().rstrip(";"))
    names = [d[0] for d in cur.description or []]
    rows = [tuple(r) for r in cur.fetchall()]
    return names, rows


def evaluate_scalar_result(
    columns: list[str],
    rows: list[tuple[Any, ...] | list[Any]],
    *,
    expected_name: str | None = "s",
    require_single_row: bool = True,
    allow_null: bool = True,
    expected_types: tuple[type, ...] | None = None,
) -> dict[str, Any]:
    """Unified single-row/single-column scalar result protocol.

    Only when the complete structure is valid is a scalar value exposed.  A
    zero-row result is never silently equated with one row containing NULL; both
    are recorded with full structural evidence (columns/rows/row_count/
    column_count/value type).
    """
    columns_list = [str(c) for c in columns]
    rows_list = [list(r) for r in rows]
    col_count = len(columns_list)
    row_count = len(rows_list)
    findings: list[str] = []
    if col_count != 1:
        findings.append(f"scalar_column_count_mismatch:expected=1,got={col_count}")
    elif expected_name is not None and columns_list[0] != expected_name:
        findings.append(
            f"scalar_column_name_mismatch:expected={expected_name},got={columns_list[0]}"
        )
    if any(len(r) != col_count for r in rows_list):
        findings.append(
            "scalar_row_width_mismatch:expected="
            f"{col_count},got={sorted({len(r) for r in rows_list})}"
        )
    if require_single_row and row_count != 1:
        findings.append(f"scalar_row_count_mismatch:expected=1,got={row_count}")
    has_value = row_count == 1 and col_count == 1 and len(rows_list[0]) == 1
    value = rows_list[0][0] if has_value else None
    null_ok = has_value and value is None and allow_null
    if has_value and value is None and not allow_null:
        findings.append("scalar_unexpected_null")
    if (
        has_value
        and value is not None
        and expected_types is not None
        and type(value) not in expected_types
    ):
        findings.append(
            "scalar_type_mismatch:expected="
            + "/".join(t.__name__ for t in expected_types)
            + f",got={type(value).__name__}"
        )
    return {
        "columns": columns_list,
        "rows": rows_list,
        "row_count": row_count,
        "column_count": col_count,
        "row_widths": sorted({len(r) for r in rows_list}),
        "has_value": has_value,
        "value": value if has_value else None,
        "value_type": type(value).__name__ if has_value else None,
        "null_ok": null_ok,
        "structure_ok": not findings,
        "findings": findings,
    }


def execute_scalar_query(
    con: sqlite3.Connection,
    sql: str,
    *,
    expected_name: str | None = "s",
    allow_null: bool = True,
    expected_types: tuple[type, ...] | None = None,
) -> dict[str, Any]:
    names, rows = execute_query(con, sql)
    return evaluate_scalar_result(
        names,
        rows,
        expected_name=expected_name,
        allow_null=allow_null,
        expected_types=expected_types,
    )


def typed_value(value: Any) -> tuple[str, Any]:
    return (type(value).__name__, value)


def typed_row(row: tuple[Any, ...] | list[Any]) -> tuple[tuple[str, Any], ...]:
    return tuple(typed_value(v) for v in row)


def rows_equal(
    expected: list[tuple[Any, ...]],
    observed: list[tuple[Any, ...]],
    ordered: bool,
) -> bool:
    if ordered:
        if len(expected) != len(observed):
            return False
        return all(typed_row(e) == typed_row(o) for e, o in zip(expected, observed))
    return Counter(typed_row(r) for r in expected) == Counter(typed_row(r) for r in observed)


def classify_relation(
    expected_names: tuple[str, ...] | list[str],
    expected_rows: list[tuple[Any, ...]],
    observed_names: list[str],
    observed_rows: list[tuple[Any, ...]],
    ordered: bool,
) -> tuple[Status, str]:
    if list(observed_names) != list(expected_names):
        return (
            Status.SHAPE_MISMATCH,
            f"expected columns {list(expected_names)}, got {list(observed_names)}",
        )
    if not rows_equal(expected_rows, observed_rows, ordered):
        mode = "ordered rows" if ordered else "row multiset"
        return (
            Status.VALUE_MISMATCH,
            f"expected {mode} {expected_rows}, got {observed_rows}",
        )
    return Status.MATCH, ""


_HELPER_SHAPE_RE = re.compile(r"(?:_mp_expr|_expr)_[0-9]+(?::[0-9]+)?")


def is_helper_shape(name: str) -> bool:
    """Diagnostic-only helper shape check (never used as a blanket allow-list).

    Complete compiler-internal shapes only; arbitrary colon-containing user
    columns (`price:usd`) and lookalikes (`_mp_expr_x:1`) do not match.
    """
    return _HELPER_SHAPE_RE.fullmatch(name) is not None


_ASCII_LOWER_TABLE = str.maketrans("ABCDEFGHIJKLMNOPQRSTUVWXYZ", "abcdefghijklmnopqrstuvwxyz")


def sqlite_fold_identifier(name: str) -> str:
    """ASCII-only case folding, matching SQLite's identifier comparison.

    SQLite folds identifiers with its ASCII upper/lower table only; Python's
    Unicode `lower()`/`casefold()` is *not* equivalent (e.g. `É` vs `é`).
    """
    return name.translate(_ASCII_LOWER_TABLE)


def sqlite_bind_index(names: list[str], requested: str) -> int | None:
    """Pure-Python fallback mirroring SQLite's ASCII-insensitive first match.

    On real materialized relations prefer `sqlite_engine_bind_indices`, which
    asks SQLite itself to resolve each quoted identifier.
    """
    low = sqlite_fold_identifier(requested)
    for index, name in enumerate(names):
        if sqlite_fold_identifier(name) == low:
            return index
    return None


def sqlite_quote_ident(name: str) -> str:
    return '"' + name.replace('"', '""') + '"'


def sqlite_engine_bind_index(
    con: sqlite3.Connection,
    relation: str,
    names: list[str],
    requested: str,
) -> int | None:
    """Resolve one identifier using the real SQLite parser.

    `SELECT "col" FROM rel LIMIT 0` reports the resolved source column's
    declared name in `cursor.description[0][0]`.  If the identifier does not
    exist, SQLite's double-quoted-string compatibility path reports a quoted
    literal instead, which is not in `names` and is treated as unresolved.
    """
    query = (
        f"SELECT {sqlite_quote_ident(requested)} "
        f"FROM {sqlite_quote_ident(relation)} LIMIT 0"
    )
    try:
        cur = con.execute(query)
    except sqlite3.Error:
        return None
    desc = cur.description
    if not desc:
        return None
    resolved_name = desc[0][0]
    for index, name in enumerate(names):
        if name == resolved_name:
            return index
    return None


def sqlite_engine_bind_indices(
    con: sqlite3.Connection,
    relation: str,
    names: list[str],
    requested_cols: list[str],
) -> list[int | None]:
    return [sqlite_engine_bind_index(con, relation, names, col) for col in requested_cols]


def assess_binding(
    names: list[str],
    rows: list[tuple[Any, ...]],
    requested_cols: list[str],
    expected_tuples: list[tuple[Any, ...]],
    *,
    resolved_indices: list[int | None] | None = None,
    allowed_columns: tuple[str, ...] | list[str] = (),
    allowed_anonymous_patterns: tuple[str, ...] = (),
) -> dict[str, Any]:
    """Assess name-based binding on a materialized SQLite relation.

    Uses real SQLite resolution when `resolved_indices` is supplied by the
    caller that owns the live connection; otherwise uses the ASCII-fold
    fallback.  Rows are raw tuples (never dicts).  Extra columns are accepted
    only when explicitly listed in `allowed_columns` or explicitly permitted as
    a declared anonymous-column family; there is no global `_mp_expr_*`
    allow-list.  Shadow-suffix columns are always violations.
    """
    allowed = list(allowed_columns)
    allowed_set = set(allowed)
    if resolved_indices is not None:
        indices = list(resolved_indices)
    else:
        indices = [sqlite_bind_index(names, col) for col in requested_cols]
    missing = [col for col, idx in zip(requested_cols, indices) if idx is None]
    resolved = [idx for idx in indices if idx is not None]
    order_changed = (len(resolved) == len(indices)) and resolved != sorted(resolved)
    exact_dupes = [col for col in requested_cols if names.count(col) > 1]
    shadow_suffix = [
        name
        for name in names
        if any(re.fullmatch(re.escape(col) + r":[0-9]+", name) for col in requested_cols)
    ]
    extras = [name for name in names if name not in requested_cols]
    helper_cols = [name for name in extras if name in allowed_set]
    anonymous_cols = [
        name
        for name in extras
        if name not in allowed_set
        and any(re.fullmatch(pattern, name) for pattern in allowed_anonymous_patterns)
    ]
    anonymous_set = set(anonymous_cols)
    unexpected = [
        name
        for name in extras
        if (name not in shadow_suffix)
        and (name not in allowed_set)
        and (name not in anonymous_set)
    ]
    if missing:
        observed_tuples: list[tuple[Any, ...]] | None = None
        values_ok = False
    else:
        observed_tuples = [tuple(row[idx] for idx in indices) for row in rows]
        values_ok = Counter(typed_row(t) for t in expected_tuples) == Counter(
            typed_row(t) for t in observed_tuples
        )
    identity_ok = (
        (not missing)
        and (not exact_dupes)
        and (not shadow_suffix)
        and values_ok
    )
    findings: list[str] = []
    if missing:
        findings.append("missing_columns:" + ",".join(missing))
    if exact_dupes:
        findings.append("duplicate_exact_columns:" + ",".join(sorted(set(exact_dupes))))
    if shadow_suffix:
        findings.append("shadow_suffix_columns:" + ",".join(sorted(shadow_suffix)))
    if unexpected:
        findings.append("unexpected_columns:" + ",".join(sorted(unexpected)))
    if (not missing) and not values_ok:
        findings.append("bound_values_mismatch")
    return {
        "identity_ok": identity_ok,
        "missing_columns": missing,
        "duplicate_exact_columns": exact_dupes,
        "shadow_suffix_columns": shadow_suffix,
        "helper_columns": helper_cols,
        "anonymous_columns": anonymous_cols,
        "allowed_columns": allowed,
        "unexpected_columns": unexpected,
        "order_changed": order_changed,
        "resolved_indices": indices,
        "values_ok": values_ok,
        "findings": findings,
        "expected_tuples": [list(t) for t in expected_tuples],
        "observed_tuples": None if observed_tuples is None else [list(t) for t in observed_tuples],
    }


def create_materialized(con: sqlite3.Connection, method: str, name: str, sql: str) -> None:
    keyword = "VIEW" if method == "VIEW" else "TABLE"
    con.execute(f"CREATE {keyword} {name} AS {sql.strip().rstrip(';')}")


# ---------------------------------------------------------------------------
# Matrix execution (640 query cases)
# ---------------------------------------------------------------------------


def run_matrix_case(
    compiler: Compiler,
    ds: str,
    rows: list[tuple[Any, ...]],
    state: str,
    t: TOp,
    c: Consumer,
    method: str,
) -> CaseResult:
    case_id = matrix_case_id(ds, state, t.code, c.code, method)
    src_a = input_prql(state) + t.prql
    src_b = c.prql
    contract = "INV-04" if method in ("VIEW", "CTAS") else "INV-01"
    defect = "B03" if method in ("VIEW", "CTAS") and state == "OPEN" else None

    con = fresh_sqlite(rows)
    ref_con = fresh_sqlite(rows)
    try:
        # Independent expected result (computed on a separate connection).
        try:
            ref_names, ref_rows = execute_query(ref_con, reference_sql(t, c))
        except sqlite3.Error as exc:
            return make_result(
                case_id, "matrix", Status.HARNESS_ERROR, contract,
                detail=f"reference SQL failed: {exc}",
            )

        if method == "INLINE":
            outcome = compiler.compile(src_a + src_b)
            if outcome.timed_out:
                return make_result(case_id, "matrix", Status.TIMEOUT, contract, detail="compile timeout")
            if not outcome.ok:
                return make_result(
                    case_id, "matrix", Status.COMPILE_REJECTED, contract,
                    detail=f"rc={outcome.rc} stderr={outcome.stderr[:400]}",
                )
            target_sql = outcome.sql
        elif method == "LET":
            source = f"let q = (\n{src_a})\n\nfrom q\n{src_b}"
            outcome = compiler.compile(source)
            if outcome.timed_out:
                return make_result(case_id, "matrix", Status.TIMEOUT, contract, detail="compile timeout")
            if not outcome.ok:
                return make_result(
                    case_id, "matrix", Status.COMPILE_REJECTED, contract,
                    detail=f"rc={outcome.rc} stderr={outcome.stderr[:400]}",
                )
            target_sql = outcome.sql
        else:
            outcome_a = compiler.compile(src_a)
            if outcome_a.timed_out:
                return make_result(case_id, "matrix", Status.TIMEOUT, contract, detail="compile A timeout")
            if not outcome_a.ok:
                return make_result(
                    case_id, "matrix", Status.COMPILE_REJECTED, contract,
                    detail=f"compile A rc={outcome_a.rc} stderr={outcome_a.stderr[:400]}",
                )
            try:
                create_materialized(con, method, "mid", outcome_a.sql)
            except sqlite3.Error as exc:
                return make_result(
                    case_id, "matrix", Status.SQL_EXECUTION_ERROR, contract,
                    detail=f"materialize {method} failed: {exc}",
                    notes={"sql_a": outcome_a.sql},
                )
            outcome_b = compiler.compile("from mid\n" + src_b)
            if outcome_b.timed_out:
                return make_result(case_id, "matrix", Status.TIMEOUT, contract, detail="compile B timeout")
            if not outcome_b.ok:
                return make_result(
                    case_id, "matrix", Status.COMPILE_REJECTED, contract,
                    detail=f"compile B rc={outcome_b.rc} stderr={outcome_b.stderr[:400]}",
                )
            target_sql = outcome_b.sql

        try:
            obs_names, obs_rows = execute_query(con, target_sql)
        except sqlite3.Error as exc:
            return make_result(
                case_id, "matrix", Status.SQL_EXECUTION_ERROR, contract,
                detail=f"SQLite error: {exc}", notes={"sql": target_sql},
            )

        status, detail = classify_relation(
            ref_names, ref_rows, obs_names, obs_rows, c.ordered
        )
        if status is not Status.MATCH and defect is None:
            defect = "B03"
        return make_result(
            case_id,
            "matrix",
            status,
            contract,
            defect=defect if status is not Status.MATCH else None,
            detail=detail,
            expected={"columns": ref_names, "rows": [list(r) for r in ref_rows]},
            observed={"columns": obs_names, "rows": [list(r) for r in obs_rows]},
            notes={"method": method, "input_state": state, "t": t.code, "c": c.code,
                   "sql": target_sql, "ordered": c.ordered,
                   "findings": [status.value] if status is not Status.MATCH else []},
        )
    finally:
        con.close()
        ref_con.close()


def run_matrix(
    compiler: Compiler,
    selected: set[str] | None,
    verbose: bool,
) -> list[CaseResult]:
    results: list[CaseResult] = []
    for ds, rows in DATASETS.items():
        for state in INPUT_STATES:
            for t in T_OPS:
                for c in CONSUMERS:
                    for method in METHODS:
                        cid = matrix_case_id(ds, state, t.code, c.code, method)
                        if selected is not None and cid not in selected:
                            continue
                        try:
                            results.append(run_matrix_case(compiler, ds, rows, state, t, c, method))
                        except Exception as exc:  # unexpected harness failure, recorded explicitly
                            results.append(
                                make_result(
                                    cid, "matrix", Status.HARNESS_ERROR, "INV-07",
                                    detail=f"unexpected harness exception: {type(exc).__name__}: {exc}",
                                )
                            )
                        if verbose:
                            print(f"  {cid}: {results[-1].status.value}")
    return results


# ---------------------------------------------------------------------------
# Intermediate materialized-relation checks (64 distinct relations)
# ---------------------------------------------------------------------------


MID_BUSINESS_COLUMNS = ("id", "amount", "dept")
_T06_ANON_RE = re.compile(r"_expr_[0-9]+")
_WINDOW_HELPER_RE = re.compile(r"_mp_expr_[0-9]+")


def mid_semantic_contract(
    rows: list[tuple[Any, ...]], state: str, tcode: str
) -> dict[str, Any]:
    """Independent semantic contract for a materialized intermediate relation.

    The contract describes the *logical* result (business field names, values
    and, for T06, the required preserved anonymous old-amount column).  It never
    derives expectations from the current erroneous compiler's physical layout
    (`amount:1` shadow columns belong strictly to the execution-evidence and
    regression-baseline layers).
    """
    if state not in ("OPEN", "CLOSED"):
        raise ValueError(f"unknown input state: {state}")
    exp = expected_transform(rows, tcode)
    orig = {row[0]: row[1] for row in rows}
    ordered_ids = sorted(exp)
    logical_rows = [
        (idv, exp[idv]["amount"], exp[idv]["dept"]) for idv in ordered_ids
    ]
    if tcode == "T06":
        expected_columns = ["id", "_expr_0", "dept", "amount"]
        expected_rows = [
            (idv, orig[idv], exp[idv]["dept"], exp[idv]["amount"])
            for idv in ordered_ids
        ]
    else:
        expected_columns = ["id", "amount", "dept"]
        expected_rows = [list(r) for r in logical_rows]
    return {
        "state": state,
        "tcode": tcode,
        "logical_columns": list(MID_BUSINESS_COLUMNS),
        "logical_rows": logical_rows,
        "expected_columns": expected_columns,
        "expected_rows": expected_rows,
        "old_amounts": orig,
    }


def classify_mid_layout(names: list[str], state: str, tcode: str) -> dict[str, Any]:
    """Recognize the finite, declared physical output layouts for one scenario.

    A canonical (repaired) layout and the historical erroneous OPEN shadow
    layout are both *recognized* physical observations; recognition only decides
    whether the output is a permitted physical variant.  Semantic correctness is
    decided separately by real identifier binding and value checks.
    """
    n = list(names)
    if tcode == "T06":
        if (
            len(n) == 4
            and n[0] == "id"
            and _T06_ANON_RE.fullmatch(n[1]) is not None
            and n[2] == "dept"
            and n[3] == "amount"
        ):
            return {
                "recognized": True,
                "variant": "t06_anonymous",
                "semantic_layout": "canonical_t06",
                "anonymous_index": 1,
            }
        if state == "OPEN" and n == ["id", "amount", "dept", "amount:1"]:
            return {
                "recognized": True,
                "variant": "legacy_open_shadow",
                "semantic_layout": "legacy_shadow",
                "anonymous_index": None,
            }
        return {"recognized": False, "variant": "unrecognized", "semantic_layout": None}
    if n == ["id", "amount", "dept"]:
        return {
            "recognized": True,
            "variant": "canonical",
            "semantic_layout": "canonical",
            "anonymous_index": None,
        }
    if state == "OPEN":
        if tcode in ("T07", "T08"):
            if (
                len(n) == 5
                and _WINDOW_HELPER_RE.fullmatch(n[0]) is not None
                and n[1:] == ["id", "amount", "dept", "amount:1"]
            ):
                return {
                    "recognized": True,
                    "variant": "legacy_open_window_shadow",
                    "semantic_layout": "legacy_shadow",
                    "anonymous_index": None,
                }
        elif n == ["id", "amount", "dept", "amount:1"]:
            return {
                "recognized": True,
                "variant": "legacy_open_shadow",
                "semantic_layout": "legacy_shadow",
                "anonymous_index": None,
            }
    return {"recognized": False, "variant": "unrecognized", "semantic_layout": None}


def mid_layout_expected_rows(
    contract: dict[str, Any], variant: str
) -> list[tuple[Any, ...]] | None:
    """Physical rows expected for a *permitted* physical layout variant."""
    state = contract["state"]
    tcode = contract["tcode"]
    rows = contract["_source_rows"]
    exp_map = expected_transform(rows, tcode)
    orig = contract["old_amounts"]
    ordered_ids = sorted(exp_map)
    if variant == "canonical":
        return [(idv, exp_map[idv]["amount"], exp_map[idv]["dept"]) for idv in ordered_ids]
    if variant == "t06_anonymous":
        return [
            (idv, orig[idv], exp_map[idv]["dept"], exp_map[idv]["amount"])
            for idv in ordered_ids
        ]
    if variant == "legacy_open_shadow":
        return [
            (idv, orig[idv], exp_map[idv]["dept"], exp_map[idv]["amount"])
            for idv in ordered_ids
        ]
    if variant == "legacy_open_window_shadow":
        return [
            (
                exp_map[idv]["amount"],
                idv,
                orig[idv],
                exp_map[idv]["dept"],
                exp_map[idv]["amount"],
            )
            for idv in ordered_ids
        ]
    if state not in ("OPEN", "CLOSED"):
        return None
    return None


def _multiset_diff(actual: list[str], expected: list[str] | tuple[str, ...]) -> tuple[list[str], list[str]]:
    ca = Counter(actual)
    ce = Counter(expected)
    extra = sorted((ca - ce).elements())
    missing = sorted((ce - ca).elements())
    return extra, missing


def run_mid_case(
    compiler: Compiler,
    ds: str,
    rows: list[tuple[Any, ...]],
    state: str,
    t: TOp,
    method: str,
) -> CaseResult:
    case_id = mid_case_id(ds, state, t.code, method)
    src_a = input_prql(state) + t.prql
    outcome = compiler.compile(src_a)
    if outcome.timed_out:
        return make_result(
            case_id, "mid", Status.TIMEOUT, "INV-01", detail="compile timeout",
            notes={"ordered": False, "findings": ["compile_timeout"]},
        )
    if not outcome.ok:
        return make_result(
            case_id, "mid", Status.COMPILE_REJECTED, "INV-01",
            detail=f"rc={outcome.rc} stderr={outcome.stderr[:400]}",
            notes={"ordered": False, "findings": ["compile_rejected"]},
        )
    con = fresh_sqlite(rows)
    try:
        try:
            create_materialized(con, method, "mid", outcome.sql)
            names, raw_rows = execute_query(con, "SELECT * FROM mid")
            bind_indices = sqlite_engine_bind_indices(
                con, "mid", names, list(MID_BUSINESS_COLUMNS)
            )
        except sqlite3.Error as exc:
            return make_result(
                case_id, "mid", Status.SQL_EXECUTION_ERROR, "INV-01",
                detail=f"materialization/read failed: {exc}", notes={"sql_a": outcome.sql,
                "ordered": False, "findings": ["sql_execution_error"]},
            )
    finally:
        con.close()

    contract = mid_semantic_contract(rows, state, t.code)
    contract["_source_rows"] = rows
    expected_columns = contract["expected_columns"]
    expected_logical = contract["logical_rows"]
    layout = classify_mid_layout(names, state, t.code)
    recognized = layout["recognized"]

    findings: list[str] = []
    if not recognized:
        extra_names, missing_names = _multiset_diff(list(names), list(expected_columns))
        if not extra_names and not missing_names:
            findings.append("physical_order_changed")
        if extra_names:
            findings.append("unexpected_physical_columns:" + ",".join(extra_names))
        if missing_names:
            findings.append("missing_physical_columns:" + ",".join(missing_names))
        physical_values_ok: bool | None = None
    else:
        variant_rows = mid_layout_expected_rows(contract, layout["variant"])
        assert variant_rows is not None
        physical_values_ok = Counter(typed_row(r) for r in variant_rows) == Counter(
            typed_row(r) for r in raw_rows
        ) and len(variant_rows) == len(raw_rows)
        if not physical_values_ok:
            findings.append("physical_values_mismatch")

    requested = list(MID_BUSINESS_COLUMNS)
    allowed = [name for name in names if name not in requested] if recognized else []
    assessment = assess_binding(
        names, raw_rows, requested, expected_logical,
        resolved_indices=bind_indices,
        allowed_columns=allowed,
    )
    for f in assessment["findings"]:
        if f not in findings:
            findings.append(f)

    anon_ok: bool | None = None
    if recognized and layout["variant"] == "t06_anonymous":
        anon_index = layout["anonymous_index"]
        id_index = bind_indices[0]
        old_amounts = contract["old_amounts"]
        anon_ok = True
        if id_index is None:
            anon_ok = False
        else:
            for row in raw_rows:
                idv = row[id_index]
                expected_anon = old_amounts.get(idv)
                observed_anon = row[anon_index]
                if typed_value(observed_anon) != typed_value(expected_anon):
                    anon_ok = False
                    break
        if not anon_ok:
            findings.append("anonymous_preserved_value_mismatch")

    if not recognized:
        status = Status.SHAPE_MISMATCH
        detail = (
            f"physical output contract violated: expected columns {list(expected_columns)}, "
            f"got {names}"
        )
    elif not assessment["identity_ok"]:
        status = Status.COLUMN_IDENTITY_MISMATCH
        detail = (
            "logical field binding mismatch after materialization: "
            f"missing={assessment['missing_columns']} "
            f"shadow={assessment['shadow_suffix_columns']} "
            f"exact_dups={assessment['duplicate_exact_columns']} "
            f"values_ok={assessment['values_ok']}"
        )
    elif anon_ok is False:
        status = Status.VALUE_MISMATCH
        detail = "preserved anonymous old-amount column does not carry the original value"
    elif not physical_values_ok:
        status = Status.COLUMN_IDENTITY_MISMATCH
        detail = "physical column values do not match the permitted layout values"
    else:
        status = Status.MATCH
        detail = ""
    return make_result(
        case_id,
        "mid",
        status,
        "INV-03",
        defect="B03" if status is not Status.MATCH else None,
        detail=detail,
        expected={"columns": list(expected_columns), "rows": [list(r) for r in contract["expected_rows"]]},
        observed={"columns": names, "rows": [list(r) for r in raw_rows]},
        notes={
            "method": method,
            "input_state": state,
            "t": t.code,
            "sql_a": outcome.sql,
            "contract_columns": list(expected_columns),
            "permitted_layout": layout["variant"],
            "layout_recognized": recognized,
            "physical_layout_ok": recognized,
            "physical_values_ok": physical_values_ok,
            "findings": findings,
            "ordered": False,
            "assessment": assessment,
        },
    )


def run_mid(
    compiler: Compiler,
    selected: set[str] | None,
    verbose: bool,
) -> list[CaseResult]:
    results: list[CaseResult] = []
    for ds, rows in DATASETS.items():
        for state in INPUT_STATES:
            for t in T_OPS:
                for method in ("VIEW", "CTAS"):
                    cid = mid_case_id(ds, state, t.code, method)
                    if selected is not None and cid not in selected:
                        continue
                    try:
                        results.append(run_mid_case(compiler, ds, rows, state, t, method))
                    except Exception as exc:
                        results.append(
                            make_result(
                                cid, "mid", Status.HARNESS_ERROR, "INV-07",
                                detail=f"unexpected harness exception: {type(exc).__name__}: {exc}",
                            )
                        )
                    if verbose:
                        print(f"  {cid}: {results[-1].status.value} {results[-1].notes.get('assessment', {}).get('helper_columns', [])}")
    return results


# ---------------------------------------------------------------------------
# Generic query / materialized-query helpers for special cases
# ---------------------------------------------------------------------------


def run_simple_query(
    compiler: Compiler,
    case_id: str,
    group: str,
    source: str,
    rows: list[tuple[Any, ...]],
    expected_names: tuple[str, ...] | list[str],
    expected_rows: list[tuple[Any, ...]],
    ordered: bool,
    contract: str,
    *,
    defect: str = "B03",
    extra_sql: str = "",
) -> CaseResult:
    outcome = compiler.compile(source)
    if outcome.timed_out:
        return make_result(case_id, group, Status.TIMEOUT, contract, detail="compile timeout")
    if not outcome.ok:
        return make_result(
            case_id, group, Status.COMPILE_REJECTED, contract,
            detail=f"rc={outcome.rc} stderr={outcome.stderr[:400]}",
        )
    con = fresh_sqlite(rows, extra_sql)
    try:
        obs_names, obs_rows = execute_query(con, outcome.sql)
    except sqlite3.Error as exc:
        return make_result(
            case_id, group, Status.SQL_EXECUTION_ERROR, contract,
            detail=str(exc), notes={"sql": outcome.sql},
        )
    finally:
        con.close()
    status, detail = classify_relation(expected_names, expected_rows, obs_names, obs_rows, ordered)
    return make_result(
        case_id,
        group,
        status,
        contract,
        defect=defect if status is not Status.MATCH else None,
        detail=detail,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={"columns": obs_names, "rows": [list(r) for r in obs_rows]},
        notes={"sql": outcome.sql, "ordered": ordered,
               "findings": [status.value] if status is not Status.MATCH else []},
    )


def run_materialized_query(
    compiler: Compiler,
    case_id: str,
    group: str,
    rows: list[tuple[Any, ...]],
    source_a: str,
    source_b: str,
    method: str,
    expected_names: tuple[str, ...] | list[str],
    expected_rows: list[tuple[Any, ...]],
    ordered: bool,
    contract: str,
    *,
    defect: str = "B03",
    extra_sql: str = "",
) -> CaseResult:
    outcome_a = compiler.compile(source_a)
    if outcome_a.timed_out:
        return make_result(case_id, group, Status.TIMEOUT, contract, detail="compile A timeout")
    if not outcome_a.ok:
        return make_result(
            case_id, group, Status.COMPILE_REJECTED, contract,
            detail=f"compile A rc={outcome_a.rc} stderr={outcome_a.stderr[:400]}",
        )
    con = fresh_sqlite(rows, extra_sql)
    try:
        try:
            create_materialized(con, method, "mid", outcome_a.sql)
        except sqlite3.Error as exc:
            return make_result(
                case_id, group, Status.SQL_EXECUTION_ERROR, contract,
                detail=f"materialize failed: {exc}", notes={"sql_a": outcome_a.sql},
            )
        outcome_b = compiler.compile(source_b)
        if outcome_b.timed_out:
            return make_result(case_id, group, Status.TIMEOUT, contract, detail="compile B timeout")
        if not outcome_b.ok:
            return make_result(
                case_id, group, Status.COMPILE_REJECTED, contract,
                detail=f"compile B rc={outcome_b.rc} stderr={outcome_b.stderr[:400]}",
                notes={"sql_a": outcome_a.sql},
            )
        try:
            obs_names, obs_rows = execute_query(con, outcome_b.sql)
        except sqlite3.Error as exc:
            return make_result(
                case_id, group, Status.SQL_EXECUTION_ERROR, contract,
                detail=str(exc), notes={"sql_a": outcome_a.sql, "sql_b": outcome_b.sql},
            )
    finally:
        con.close()
    status, detail = classify_relation(expected_names, expected_rows, obs_names, obs_rows, ordered)
    return make_result(
        case_id,
        group,
        status,
        contract,
        defect=defect if status is not Status.MATCH else None,
        detail=detail,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={"columns": obs_names, "rows": [list(r) for r in obs_rows]},
        notes={"sql_a": outcome_a.sql, "sql_b": outcome_b.sql, "method": method,
               "ordered": ordered,
               "findings": [status.value] if status is not Status.MATCH else []},
    )


def run_mid_identity(
    compiler: Compiler,
    case_id: str,
    group: str,
    rows: list[tuple[Any, ...]],
    source_a: str,
    method: str,
    requested_cols: list[str],
    expected_tuples: list[tuple[Any, ...]],
    contract: str,
    *,
    defect: str = "B03",
    extra_sql: str = "",
    allowed_columns: tuple[str, ...] = (),
    allowed_anonymous_patterns: tuple[str, ...] = (),
) -> CaseResult:
    outcome = compiler.compile(source_a)
    if outcome.timed_out:
        return make_result(
            case_id, group, Status.TIMEOUT, contract, detail="compile timeout",
            notes={"ordered": False, "findings": ["compile_timeout"]},
        )
    if not outcome.ok:
        return make_result(
            case_id, group, Status.COMPILE_REJECTED, contract,
            detail=f"rc={outcome.rc} stderr={outcome.stderr[:400]}",
            notes={"ordered": False, "findings": ["compile_rejected"]},
        )
    con = fresh_sqlite(rows, extra_sql)
    try:
        try:
            create_materialized(con, method, "mid", outcome.sql)
            names, raw_rows = execute_query(con, "SELECT * FROM mid")
            bind_indices = sqlite_engine_bind_indices(con, "mid", names, requested_cols)
        except sqlite3.Error as exc:
            return make_result(
                case_id, group, Status.SQL_EXECUTION_ERROR, contract,
                detail=f"materialization/read failed: {exc}",
                notes={"sql_a": outcome.sql, "ordered": False,
                       "findings": ["sql_execution_error"]},
            )
    finally:
        con.close()
    assessment = assess_binding(
        names, raw_rows, requested_cols, expected_tuples,
        resolved_indices=bind_indices,
        allowed_columns=allowed_columns,
        allowed_anonymous_patterns=allowed_anonymous_patterns,
    )
    if not assessment["identity_ok"]:
        status = Status.COLUMN_IDENTITY_MISMATCH
        detail = (
            f"logical binding mismatch: missing={assessment['missing_columns']} "
            f"shadow={assessment['shadow_suffix_columns']} "
            f"exact_dups={assessment['duplicate_exact_columns']} "
            f"values_ok={assessment['values_ok']}"
        )
    elif assessment["unexpected_columns"]:
        status = Status.SHAPE_MISMATCH
        detail = f"unexpected columns: {assessment['unexpected_columns']}"
    else:
        status = Status.MATCH
        detail = ""
    return make_result(
        case_id,
        group,
        status,
        contract,
        defect=defect if status is not Status.MATCH else None,
        detail=detail,
        expected={"columns": requested_cols, "rows": [list(t) for t in expected_tuples]},
        observed={"columns": names, "rows": [list(r) for r in raw_rows]},
        notes={"sql_a": outcome.sql, "method": method, "assessment": assessment,
               "ordered": False, "findings": assessment["findings"]},
    )


# ---------------------------------------------------------------------------
# B03: ordinary-field overwrite / stale physical binding
# ---------------------------------------------------------------------------

JOIN_INNER_EXTRA = (
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20), (3, 130), (4, 60);\n"
)
JOIN_LEFT_EXTRA = (
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20), (3, 130);\n"
)
JOIN_INNER_SQL = "SELECT COALESCE(SUM(u.amount), 0) FROM t JOIN u ON t.id = u.k"
JOIN_LEFT_SQL = "SELECT COALESCE(SUM(u.amount), 0) FROM t LEFT JOIN u ON t.id = u.k"


def independent_scalar(rows: list[tuple[Any, ...]], sql: str, extra_sql: str = "") -> Any:
    con = fresh_sqlite(rows, extra_sql)
    try:
        result = execute_scalar_query(con, sql, expected_name=None, allow_null=True)
    finally:
        con.close()
    if not result["structure_ok"]:
        raise CheckFailure(
            f"reference scalar SQL is not a single row/column: {sql!r}: "
            f"{result['findings']} columns={result['columns']} rows={result['rows']}"
        )
    return result["value"]


def run_b03(compiler: Compiler) -> list[CaseResult]:
    results: list[CaseResult] = []
    rows = DATA_D0

    # B03-A: minimal amount overwrite.
    q_a = "from t\nderive {amount = amount * 2}\n"
    expected_sum = independent_scalar(rows, "SELECT COALESCE(SUM(amount * 2), 0) FROM t")
    results.append(
        run_simple_query(
            compiler, "B03A-INLINE", "b03", q_a + "aggregate {s = sum amount}\n",
            rows, ("s",), [(expected_sum,)], False, "INV-02",
        )
    )
    for method in ("VIEW", "CTAS"):
        results.append(
            run_materialized_query(
                compiler, f"B03A-{method}", "b03", rows, q_a,
                "from mid\naggregate {s = sum amount}\n", method,
                ("s",), [(expected_sum,)], False, "INV-02",
            )
        )

    # B03-B: user-visible `r` recomputed across materialized stages (5 rows).
    rows5 = [(1, 10, "A"), (2, 20, "A"), (3, 30, "A"), (4, 40, "A"), (5, 50, "A")]
    q1 = "from t\nsort id\nderive {r = row_number this}\nselect {id, r}\n"
    expected_stage1 = [(i, i) for i in range(1, 6)]
    for method in ("VIEW", "CTAS"):
        results.append(
            run_simple_query(
                compiler, f"B03B-STAGE1-{method}", "b03", q1, rows5,
                ("id", "r"), expected_stage1, True, "INV-02",
            )
        )
        con = fresh_sqlite(rows5)
        try:
            out1 = compiler.compile(q1)
            if out1.ok:
                try:
                    create_materialized(con, method, "a", out1.sql)
                    # Stage 2 consumes `a`; expected logical rows after its own filter.
                    q2 = (
                        "from a\nfilter r > 0\nsort {-id}\n"
                        "derive {r = row_number this}\nfilter r == 1\n"
                    )
                    out2 = compiler.compile(q2)
                    if out2.ok:
                        try:
                            create_materialized(con, method, "b", out2.sql)
                            # Intermediate identity of stage-2 materialization `b`.
                            names_b, raw_b = execute_query(con, "SELECT * FROM b")
                            bind_b = sqlite_engine_bind_indices(
                                con, "b", names_b, ["id", "r"]
                            )
                            assessment = assess_binding(
                                names_b, raw_b, ["id", "r"], [(5, 1)],
                                resolved_indices=bind_b,
                                allowed_columns=("_mp_expr_0",),
                            )
                            if not assessment["identity_ok"]:
                                st2 = Status.COLUMN_IDENTITY_MISMATCH
                                detail2 = (
                                    f"stage-2 materialization exposes stale `r`: "
                                    f"shadow={assessment['shadow_suffix_columns']} "
                                    f"values_ok={assessment['values_ok']}"
                                )
                            else:
                                st2 = Status.MATCH
                                detail2 = ""
                            results.append(
                                make_result(
                                    f"B03B-STAGE2-MID-{method}", "b03", st2, "INV-03",
                                    defect="B03" if st2 is not Status.MATCH else None,
                                    detail=detail2,
                                    expected={"columns": ["id", "r"], "rows": [[5, 1]]},
                                    observed={"columns": names_b, "rows": [list(r) for r in raw_b]},
                                    notes={"sql_a": out1.sql, "sql_b": out2.sql,
                                           "ordered": False,
                                           "findings": assessment["findings"],
                                           "assessment": assessment},
                                )
                            )
                            # Stage 3 independent compilation from materialized `b`.
                            q3 = "from b\nfilter r == 1\nselect {id, r}\n"
                            out3 = compiler.compile(q3)
                            if not out3.ok:
                                results.append(
                                    make_result(
                                        f"B03B-STAGE3-{method}", "b03", Status.COMPILE_REJECTED,
                                        "INV-02", detail=f"rc={out3.rc} {out3.stderr[:300]}",
                                    )
                                )
                            else:
                                try:
                                    n3, r3 = execute_query(con, out3.sql)
                                    st3, d3 = classify_relation(
                                        ("id", "r"), [(5, 1)], n3, r3, False
                                    )
                                    results.append(
                                        make_result(
                                            f"B03B-STAGE3-{method}", "b03", st3, "INV-02",
                                            defect="B03" if st3 is not Status.MATCH else None,
                                            detail=d3,
                                            expected={"columns": ["id", "r"], "rows": [[5, 1]]},
                                            observed={"columns": n3, "rows": [list(r) for r in r3]},
                                            notes={"sql": out3.sql, "ordered": False,
                                                   "findings": [st3.value] if st3 is not Status.MATCH else []},
                                        )
                                    )
                                except sqlite3.Error as exc:
                                    results.append(
                                        make_result(
                                            f"B03B-STAGE3-{method}", "b03",
                                            Status.SQL_EXECUTION_ERROR, "INV-02", detail=str(exc),
                                        )
                                    )
                        except sqlite3.Error as exc:
                            results.append(
                                make_result(
                                    f"B03B-STAGE2-MID-{method}", "b03",
                                    Status.SQL_EXECUTION_ERROR, "INV-03", detail=str(exc),
                                )
                            )
                            results.append(
                                make_result(
                                    f"B03B-STAGE3-{method}", "b03",
                                    Status.SQL_EXECUTION_ERROR, "INV-02",
                                    detail="stage-2 materialization failed",
                                )
                            )
                    else:
                        for suffix in ("STAGE2-MID", "STAGE3"):
                            results.append(
                                make_result(
                                    f"B03B-{suffix}-{method}", "b03",
                                    Status.COMPILE_REJECTED, "INV-02",
                                    detail=f"stage2 rc={out2.rc} {out2.stderr[:300]}",
                                )
                            )
                except sqlite3.Error as exc:
                    for suffix in ("STAGE2-MID", "STAGE3"):
                        results.append(
                            make_result(
                                f"B03B-{suffix}-{method}", "b03",
                                Status.SQL_EXECUTION_ERROR, "INV-02", detail=str(exc),
                            )
                        )
            else:
                for suffix in ("STAGE2-MID", "STAGE3"):
                    results.append(
                        make_result(
                            f"B03B-{suffix}-{method}", "b03",
                            Status.COMPILE_REJECTED, "INV-02",
                            detail=f"stage1 rc={out1.rc} {out1.stderr[:300]}",
                        )
                    )
        finally:
            con.close()

    # B03-C: explicit alias with wildcard `select {*, amount = id}`.
    q_c = "from t\nselect {*, amount = id}\n"
    expected_c = 10  # sum(id) = 1 + 2 + 3 + 4
    results.append(
        run_simple_query(
            compiler, "B03C-INLINE", "b03", q_c + "aggregate {s = sum amount}\n",
            rows, ("s",), [(expected_c,)], False, "INV-02",
        )
    )
    c_tuples = [(1, 1, "A"), (2, 2, "A"), (3, 3, "B"), (4, 4, "B")]
    for method in ("VIEW", "CTAS"):
        results.append(
            run_mid_identity(
                compiler, f"B03C-MID-{method}", "b03", rows, q_c, method,
                ["id", "amount", "dept"], c_tuples, "INV-01",
                allowed_anonymous_patterns=(r"_expr_[0-9]+",),
            )
        )
        results.append(
            run_materialized_query(
                compiler, f"B03C-{method}", "b03", rows, q_c,
                "from mid\naggregate {s = sum amount}\n", method,
                ("s",), [(expected_c,)], False, "INV-02",
            )
        )

    # B03-D: JOIN amount source overwrite.
    q_d = (
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    expected_join = independent_scalar(rows, JOIN_INNER_SQL, JOIN_INNER_EXTRA)
    results.append(
        run_simple_query(
            compiler, "B03D-INNER-INLINE", "b03", q_d + "aggregate {s = sum amount}\n",
            rows, ("s",), [(expected_join,)], False, "INV-02", extra_sql=JOIN_INNER_EXTRA,
        )
    )
    inner_tuples = [(1, 90, "A"), (2, 20, "A"), (3, 130, "B"), (4, 60, "B")]
    for method in ("VIEW", "CTAS"):
        results.append(
            run_mid_identity(
                compiler, f"B03D-INNER-MID-{method}", "b03", rows, q_d, method,
                ["id", "amount", "dept"], inner_tuples, "INV-02", extra_sql=JOIN_INNER_EXTRA,
            )
        )
        results.append(
            run_materialized_query(
                compiler, f"B03D-INNER-{method}", "b03", rows, q_d,
                "from mid\naggregate {s = sum amount}\n", method,
                ("s",), [(expected_join,)], False, "INV-02", extra_sql=JOIN_INNER_EXTRA,
            )
        )

    q_left = "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    expected_left = independent_scalar(rows, JOIN_LEFT_SQL, JOIN_LEFT_EXTRA)
    results.append(
        run_simple_query(
            compiler, "B03D-LEFT-INLINE", "b03", q_left + "aggregate {s = sum amount}\n",
            rows, ("s",), [(expected_left,)], False, "INV-02", extra_sql=JOIN_LEFT_EXTRA,
        )
    )
    left_tuples = [(1, 90, "A"), (2, 20, "A"), (3, 130, "B"), (4, None, "B")]
    for method in ("VIEW", "CTAS"):
        results.append(
            run_mid_identity(
                compiler, f"B03D-LEFT-MID-{method}", "b03", rows, q_left, method,
                ["id", "amount", "dept"], left_tuples, "INV-02", extra_sql=JOIN_LEFT_EXTRA,
            )
        )
        results.append(
            run_materialized_query(
                compiler, f"B03D-LEFT-{method}", "b03", rows, q_left,
                "from mid\naggregate {s = sum amount}\n", method,
                ("s",), [(expected_left,)], False, "INV-02", extra_sql=JOIN_LEFT_EXTRA,
            )
        )

    # Explicit distinct alias control group.
    q_control = (
        "from t\njoin u (t.id == u.k)\n"
        "select {t.id, t.amount, t.dept, new_amount = u.amount}\n"
    )
    results.append(
        run_materialized_query(
            compiler, "B03D-CONTROL-VIEW", "b03", rows, q_control,
            "from mid\naggregate {s = sum new_amount}\n", "VIEW",
            ("s",), [(expected_join,)], False, "INV-02", extra_sql=JOIN_INNER_EXTRA,
        )
    )
    return results


# ---------------------------------------------------------------------------
# B04: SQLite case-insensitive identifier collisions
# ---------------------------------------------------------------------------


def run_b04(compiler: Compiler) -> list[CaseResult]:
    results: list[CaseResult] = []
    rows = DATA_D0

    def add_group(
        prefix: str,
        source_a: str,
        binding_cols: list[str],
        binding_expected: list[tuple[Any, ...]],
        inline_consumer: str,
        inline_expected: int,
        downstream_expected: int,
        contract: str = "INV-06",
        extra_downstream: tuple[str, str] | None = None,
    ) -> None:
        results.append(
            run_simple_query(
                compiler, f"{prefix}-INLINE", "b04", source_a + inline_consumer,
                rows, ("s",), [(inline_expected,)], False, contract, defect="B04",
            )
        )
        for method in ("VIEW", "CTAS"):
            results.append(
                run_mid_identity(
                    compiler, f"{prefix}-MID-{method}", "b04", rows, source_a, method,
                    binding_cols, binding_expected, contract, defect="B04",
                )
            )
            results.append(
                run_materialized_query(
                    compiler, f"{prefix}-{method}", "b04", rows, source_a,
                    f"from mid\n{inline_consumer}", method,
                    ("s",), [(downstream_expected,)], False, contract, defect="B04",
                )
            )
            if extra_downstream is not None:
                suffix, query = extra_downstream
                results.append(
                    run_materialized_query(
                        compiler, f"{prefix}-{suffix}-{method}", "b04", rows, source_a,
                        query, method, ("id", "AMOUNT"),
                        [(1, 18), (2, 4), (3, 26), (4, 12)], False, contract, defect="B04",
                    )
                )

    add_group(
        "B04-01",
        "from t\nselect {x = id, X = amount}\n",
        ["x", "X"],
        [(1, 9), (2, 2), (3, 13), (4, 6)],
        "aggregate {s = sum X}\n",
        30,
        30,
    )
    add_group(
        "B04-02",
        "from t\nselect {X = amount, x = id}\n",
        ["X", "x"],
        [(9, 1), (2, 2), (13, 3), (6, 4)],
        "aggregate {s = sum x}\n",
        10,
        10,
    )
    add_group(
        "B04-03",
        "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\n",
        ["id", "amount", "dept", "AMOUNT"],
        [(1, 9, "A", 18), (2, 2, "A", 4), (3, 13, "B", 26), (4, 6, "B", 12)],
        "aggregate {s = sum AMOUNT}\n",
        60,
        60,
        extra_downstream=("SELECT", "from mid\nselect {id, AMOUNT}\n"),
    )
    # B04-04 control group (no case-collision).
    control_source = "from t\nselect {x = id, xx = amount}\n"
    for method in ("VIEW", "CTAS"):
        results.append(
            run_mid_identity(
                compiler, f"B04-04-MID-{method}", "b04", rows, control_source, method,
                ["x", "xx"], [(1, 9), (2, 2), (3, 13), (4, 6)], "INV-06", defect="B04",
            )
        )
        results.append(
            run_materialized_query(
                compiler, f"B04-04-{method}", "b04", rows, control_source,
                "from mid\naggregate {s = sum xx}\n", method,
                ("s",), [(30,)], False, "INV-06", defect="B04",
            )
        )
    return results


# ---------------------------------------------------------------------------
# R01: wildcard/alias visibility evidence
# ---------------------------------------------------------------------------

R01_VARIANTS: list[tuple[str, str]] = [
    ("R01-OPEN-ALIAS-FIRST", "from t\nselect {amount = id, *}\naggregate {s = sum amount}\n"),
    (
        "R01-CLOSED-ALIAS-FIRST",
        "from t\nselect {id, amount, dept}\nselect {amount = id, *}\n"
        "aggregate {s = sum amount}\n",
    ),
    ("R01-OPEN-ALIAS-LAST", "from t\nselect {*, amount = id}\naggregate {s = sum amount}\n"),
    (
        "R01-CLOSED-ALIAS-LAST",
        "from t\nselect {id, amount, dept}\nselect {*, amount = id}\n"
        "aggregate {s = sum amount}\n",
    ),
    ("R01-OPEN-ID-ALIAS-FIRST", "from t\nselect {id = amount, *}\naggregate {s = sum id}\n"),
    (
        "R01-CLOSED-ID-ALIAS-FIRST",
        "from t\nselect {id, amount, dept}\nselect {id = amount, *}\naggregate {s = sum id}\n",
    ),
    ("R01-OPEN-ID-ALIAS-LAST", "from t\nselect {*, id = amount}\naggregate {s = sum id}\n"),
    (
        "R01-CLOSED-ID-ALIAS-LAST",
        "from t\nselect {id, amount, dept}\nselect {*, id = amount}\naggregate {s = sum id}\n",
    ),
    (
        "R01-OPEN-QUALIFIED-WILDCARD",
        "from t\nselect {amount = id, t.*}\naggregate {s = sum amount}\n",
    ),
    (
        "R01-OPEN-LET",
        "let a = (from t | select {amount = id, *})\n"
        "from a | aggregate {s = sum amount}\n",
    ),
    (
        "R01-INLINE-LITERAL",
        "from [{id = 1, amount = 9}, {id = 2, amount = 2}]\n"
        "select {amount = id, *}\naggregate {s = sum amount}\n",
    ),
    (
        "R01-OPEN-PRE-REFERENCED",
        "from t\nfilter amount > 0\nselect {amount = id, *}\naggregate {s = sum amount}\n",
    ),
]


def run_lineage_doc(
    bin_path: Path, source: str
) -> tuple[dict[str, Any] | None, str, str]:
    """Run the real `moonprql lineage --json` and keep the structured document.

    Returns (doc, error_detail, error_kind); error_kind is one of "", "TIMEOUT",
    "CLI_ERROR", "PARSE_ERROR", "STRUCTURE_ERROR".
    """
    try:
        res = subprocess.run(
            [str(bin_path), "lineage", "--json"],
            input=source.encode("utf-8"),
            capture_output=True,
            timeout=COMPILE_TIMEOUT,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return None, "lineage command timed out", "TIMEOUT"
    except OSError as exc:
        return None, f"failed to launch lineage command: {exc}", "CLI_ERROR"
    if res.returncode != 0:
        return (
            None,
            f"lineage rc={res.returncode}: {res.stderr.decode('utf-8', 'replace')[:300]}",
            "CLI_ERROR",
        )
    try:
        doc = json.loads(res.stdout.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        return None, f"lineage JSON parse error: {exc}", "PARSE_ERROR"
    if not isinstance(doc, dict):
        return None, "lineage JSON root is not an object", "STRUCTURE_ERROR"
    if doc.get("kind") != "query_lineage":
        return None, f"unexpected lineage kind: {doc.get('kind')!r}", "STRUCTURE_ERROR"
    if not isinstance(doc.get("columns"), list):
        return None, "lineage JSON missing columns array", "STRUCTURE_ERROR"
    return doc, "", ""


def lineage_source_lists(doc: dict[str, Any] | None) -> list[list[Any]] | None:
    if not isinstance(doc, dict):
        return None
    cols = doc.get("columns")
    if not isinstance(cols, list):
        return None
    out: list[list[Any]] = []
    for col in cols:
        if not isinstance(col, dict):
            out.append([])
            continue
        srcs = col.get("sources")
        if not isinstance(srcs, list):
            out.append([])
            continue
        out.append(
            [
                src.get("qualified_name")
                for src in srcs
                if isinstance(src, dict)
            ]
        )
    return out


def lineage_summary(doc: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(doc, dict):
        return None
    cols = doc.get("columns")
    summary_cols: list[dict[str, Any]] = []
    if isinstance(cols, list):
        for col in cols:
            if not isinstance(col, dict):
                summary_cols.append({"malformed": True})
                continue
            srcs = col.get("sources")
            src_summary = []
            if isinstance(srcs, list):
                for src in srcs:
                    if isinstance(src, dict):
                        src_summary.append(
                            {
                                "qualified_name": src.get("qualified_name"),
                                "role": src.get("role"),
                            }
                        )
                    else:
                        src_summary.append({"malformed": True})
            summary_cols.append(
                {
                    "index": col.get("index"),
                    "name": col.get("name"),
                    "is_wildcard": col.get("is_wildcard"),
                    "sources": src_summary,
                    "transforms": col.get("transforms"),
                    "is_opaque": col.get("is_opaque"),
                    "is_incomplete": col.get("is_incomplete"),
                }
            )
    preds = doc.get("predicate_sources")
    pred_summary = []
    if isinstance(preds, list):
        for src in preds:
            if isinstance(src, dict):
                pred_summary.append(
                    {"qualified_name": src.get("qualified_name"), "role": src.get("role")}
                )
    return {
        "kind": doc.get("kind"),
        "is_incomplete": doc.get("is_incomplete"),
        "has_opaque_predicate": doc.get("has_opaque_predicate"),
        "columns": summary_cols,
        "predicate_sources": pred_summary,
    }


def _lineage_source_identity_summary(src: Any) -> dict[str, Any] | None:
    if not isinstance(src, dict):
        return None
    return {
        "kind": src.get("kind"),
        "table_id": src.get("table_id"),
        "table_ref_id": src.get("table_ref_id"),
        "table_path": src.get("table_path"),
        "table_alias": src.get("table_alias"),
        "column": src.get("column"),
        "is_wildcard": src.get("is_wildcard"),
        "role": src.get("role"),
        "qualified_name": src.get("qualified_name"),
    }


def lineage_identity_summary(doc: dict[str, Any] | None) -> dict[str, Any] | None:
    if not isinstance(doc, dict):
        return None
    tables = []
    raw_tables = doc.get("source_tables")
    if isinstance(raw_tables, list):
        for entry in raw_tables:
            if isinstance(entry, dict):
                tables.append(
                    {
                        "kind": entry.get("kind"),
                        "table_id": entry.get("table_id"),
                        "path": entry.get("path"),
                        "name": entry.get("name"),
                    }
                )
    cols = []
    raw_cols = doc.get("columns")
    if isinstance(raw_cols, list):
        for col in raw_cols:
            if not isinstance(col, dict):
                cols.append({"malformed": True})
                continue
            srcs = col.get("sources")
            cols.append(
                {
                    "index": col.get("index"),
                    "name": col.get("name"),
                    "is_wildcard": col.get("is_wildcard"),
                    "sources": (
                        [
                            _lineage_source_identity_summary(src)
                            for src in srcs
                        ]
                        if isinstance(srcs, list)
                        else None
                    ),
                }
            )
    preds = doc.get("predicate_sources")
    return {
        "source_tables": tables,
        "columns": cols,
        "predicate_sources": (
            [
                _lineage_source_identity_summary(src)
                for src in preds
            ]
            if isinstance(preds, list)
            else None
        ),
    }


LINEAGE_SOURCE_KINDS = frozenset({"extern_table"})


def _normalize_relation_definition(defn: Any) -> dict[str, Any]:
    if isinstance(defn, dict):
        path = tuple(defn["table_path"])
        alias = defn["alias"]
    else:
        path = tuple(defn[0])
        alias = defn[1]
    if not path or not all(isinstance(part, str) and part for part in path):
        raise ValueError(f"invalid relation table_path: {path!r}")
    if not isinstance(alias, str) or not alias:
        raise ValueError(f"invalid relation alias: {alias!r}")
    return {"table_path": path, "alias": alias}


def _normalize_expected_source(
    raw: dict[str, Any], relations: dict[str, dict[str, Any]], default_role: str
) -> dict[str, Any]:
    relation_key = raw["relation"]
    rel = relations[relation_key]
    is_wildcard = bool(raw.get("is_wildcard", False))
    column = raw.get("column")
    if is_wildcard:
        if column is None:
            column = "*"
    elif not isinstance(column, str) or not column:
        raise ValueError(f"expected source needs column: {raw!r}")
    qualified = raw.get("qualified_name")
    if qualified is None:
        col_label = "*" if is_wildcard else column
        qualified = ".".join(rel["table_path"]) + "." + col_label
    return {
        "relation": relation_key,
        "column": column,
        "role": raw.get("role", default_role),
        "kind": raw.get("kind", "extern_table"),
        "is_wildcard": is_wildcard,
        "qualified_name": qualified,
    }


def build_lineage_spec(
    query: str,
    relations: dict[str, Any],
    outputs: list[dict[str, Any]],
    predicate_sources: list[dict[str, Any]] | tuple[()] = (),
    *,
    require_table_ref_id: bool = True,
) -> dict[str, Any]:
    """Build an independent expected lineage spec from explicit relations.

    Expected aliases, paths, columns, roles and qualified names are written by
    the test author, never derived from the JSON under validation.
    """
    rels = {key: _normalize_relation_definition(defn) for key, defn in relations.items()}
    norm_outputs: list[dict[str, Any]] = []
    for out in outputs:
        norm_outputs.append(
            {
                "index": out["index"],
                "name": out["name"],
                "required_transforms": tuple(out.get("required_transforms", ())),
                "is_wildcard": bool(out.get("is_wildcard", False)),
                "is_opaque": False,
                "is_incomplete": False,
                "sources": [
                    _normalize_expected_source(src, rels, "direct")
                    for src in out.get("sources", [])
                ],
            }
        )
    norm_preds = [
        _normalize_expected_source(src, rels, "predicate")
        for src in predicate_sources
    ]
    paths: list[tuple[str, ...]] = []
    for rel in rels.values():
        if rel["table_path"] not in paths:
            paths.append(rel["table_path"])
    return {
        "query": query,
        "relations": rels,
        "source_tables": sorted(paths),
        "outputs": norm_outputs,
        "predicate_sources": norm_preds,
        "require_table_ref_id": require_table_ref_id,
        "column_count": len(norm_outputs),
        "target": norm_outputs[0]["name"] if len(norm_outputs) == 1 else None,
        "index": 0,
    }


def _normalize_lineage_spec(spec: dict[str, Any]) -> dict[str, Any]:
    """Normalize a spec; legacy single-target triple-based specs stay readable."""
    if "outputs" in spec and "relations" in spec:
        return spec
    legacy_sources = set(spec.get("sources", set()))
    legacy_preds = set(spec.get("predicate_sources", set()))
    paths: list[tuple[str, ...]] = []
    for path, _column, _role in sorted(legacy_sources | legacy_preds):
        if tuple(path) not in paths:
            paths.append(tuple(path))
    for path in spec.get("source_tables", set()):
        if tuple(path) not in paths:
            paths.append(tuple(path))
    relations: dict[str, Any] = {}
    for path in paths:
        relations[".".join(path)] = (tuple(path), path[-1])
    outputs = [
        {
            "index": spec.get("index", 0),
            "name": spec.get("target"),
            "sources": [
                {
                    "relation": ".".join(path),
                    "column": column,
                    "role": role,
                }
                for path, column, role in sorted(legacy_sources)
            ],
            "required_transforms": tuple(spec.get("required_transforms", ())),
            "is_wildcard": False,
            "is_opaque": False,
            "is_incomplete": False,
        }
    ]
    preds = [
        {
            "relation": ".".join(path),
            "column": column,
            "role": role,
        }
        for path, column, role in sorted(legacy_preds)
    ]
    normalized = build_lineage_spec(
        spec.get("query", ""),
        relations,
        outputs,
        preds,
        require_table_ref_id=spec.get("require_table_ref_id", True),
    )
    normalized["column_count"] = spec.get("column_count", normalized["column_count"])
    normalized["target"] = spec.get("target")
    normalized["index"] = spec.get("index", 0)
    return normalized


LINEAGE_SPECS: dict[str, dict[str, Any]] = {
    "LINEAGE-T01": build_lineage_spec(
        "from t\nderive {amount = amount * 2}\naggregate {s = sum amount}\n",
        {"t_ref": (["t"], "t")},
        [
            {
                "index": 0,
                "name": "s",
                "sources": [
                    {"relation": "t_ref", "column": "amount", "role": "direct"}
                ],
                "required_transforms": ("derived", "aggregated"),
            }
        ],
    ),
    "LINEAGE-JOIN": build_lineage_spec(
        (
            "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            "aggregate {s = sum amount}\n"
        ),
        {"left_t": (["t"], "t"), "right_u": (["u"], "u")},
        [
            {
                "index": 0,
                "name": "s",
                "sources": [
                    {"relation": "right_u", "column": "amount", "role": "direct"}
                ],
                "required_transforms": ("aggregated", "joined"),
            }
        ],
        [
            {"relation": "left_t", "column": "id", "role": "predicate"},
            {"relation": "right_u", "column": "k", "role": "predicate"},
        ],
    ),
}


def _lineage_expected_qualified(
    path: tuple[str, ...], column: Any, is_wildcard: bool
) -> str:
    col_label = "*" if is_wildcard else str(column or "")
    return ".".join(path) + "." + col_label


def _lineage_source_display(path: tuple[str, ...], column: str, role: str) -> str:
    return f"{'.'.join(path)}.{column}({role})"


def _validate_lineage_source_entry(
    src: Any,
    table_map: dict[int, dict[str, Any]],
    findings: list[str],
    prefix: str,
    *,
    require_ref_id: bool = True,
) -> dict[str, Any] | None:
    """Validate one source reference structurally and return a normalized entry."""
    if not isinstance(src, dict):
        findings.append(f"{prefix}_malformed_source_entry")
        return None
    required_fields = (
        "kind", "table_id", "table_path", "column", "role",
        "table_alias", "qualified_name", "is_wildcard",
    )
    if require_ref_id:
        required_fields = required_fields + ("table_ref_id",)
    for key in required_fields:
        if key not in src:
            findings.append(f"{prefix}_missing_field:{key}")
    kind = src.get("kind")
    if not isinstance(kind, str) or kind not in LINEAGE_SOURCE_KINDS:
        findings.append(f"{prefix}_invalid_source_kind:{kind!r}")
    tid = src.get("table_id")
    tid_valid = False
    if not isinstance(tid, int) or isinstance(tid, bool):
        findings.append(f"{prefix}_invalid_table_id:{tid!r}")
    elif tid < 0:
        findings.append(f"{prefix}_invalid_table_id_range:{tid}")
    elif tid not in table_map:
        findings.append(f"{prefix}_unknown_table_id:{tid}")
    else:
        tid_valid = True
    ref_id: int | None = None
    raw_ref = src.get("table_ref_id")
    if raw_ref is not None or require_ref_id:
        if not isinstance(raw_ref, int) or isinstance(raw_ref, bool):
            findings.append(f"{prefix}_invalid_table_ref_id:{raw_ref!r}")
        elif raw_ref < 0:
            findings.append(f"{prefix}_invalid_table_ref_id_range:{raw_ref}")
        else:
            ref_id = raw_ref
    raw_path = src.get("table_path")
    path_t: tuple[str, ...] | None = None
    if (
        not isinstance(raw_path, list)
        or not raw_path
        or not all(isinstance(part, str) and part for part in raw_path)
    ):
        findings.append(f"{prefix}_invalid_table_path:{raw_path!r}")
    else:
        path_t = tuple(raw_path)
    if tid_valid and path_t is not None:
        referenced = table_map[tid]["path"]
        if referenced != path_t:
            findings.append(
                f"{prefix}_table_id_path_mismatch:table_id={tid},"
                f"referenced={list(referenced)},declared={list(path_t)}"
            )
    alias = src.get("table_alias")
    if not isinstance(alias, str) or not alias:
        findings.append(f"{prefix}_invalid_table_alias:{alias!r}")
    is_wild = src.get("is_wildcard")
    if not isinstance(is_wild, bool):
        findings.append(f"{prefix}_invalid_is_wildcard:{is_wild!r}")
        is_wild = False
    column = src.get("column")
    if is_wild:
        if column is not None and not isinstance(column, str):
            findings.append(f"{prefix}_invalid_column:{column!r}")
    elif not isinstance(column, str) or not column:
        findings.append(f"{prefix}_invalid_column:{column!r}")
    qualified = src.get("qualified_name")
    if not isinstance(qualified, str) or not qualified:
        findings.append(f"{prefix}_invalid_qualified_name:{qualified!r}")
    if path_t is not None and isinstance(qualified, str):
        expected_q = _lineage_expected_qualified(path_t, column, is_wild)
        if qualified != expected_q:
            findings.append(
                f"{prefix}_qualified_name_inconsistent:"
                f"qualified={qualified!r},expected={expected_q!r}"
            )
    role = src.get("role")
    if not isinstance(role, str) or not role:
        findings.append(f"{prefix}_invalid_role:{role!r}")
    if path_t is None or not isinstance(role, str) or not role:
        return None
    if not isinstance(alias, str):
        alias = None
    return {
        "kind": kind if isinstance(kind, str) else None,
        "table_id": tid if isinstance(tid, int) and not isinstance(tid, bool) else None,
        "table_ref_id": ref_id,
        "path": path_t,
        "table_alias": alias,
        "column": column if isinstance(column, str) else None,
        "is_wildcard": is_wild,
        "role": role,
        "qualified_name": qualified if isinstance(qualified, str) else None,
    }


def _lineage_table_catalog(
    doc: dict[str, Any], findings: list[str]
) -> dict[int, dict[str, Any]]:
    raw_tables = doc.get("source_tables")
    if not isinstance(raw_tables, list):
        findings.append("lineage_missing_source_tables_array")
        return {}
    table_map: dict[int, dict[str, Any]] = {}
    seen_paths: dict[tuple[str, ...], int] = {}
    for entry in raw_tables:
        if not isinstance(entry, dict):
            findings.append("lineage_malformed_source_table_entry")
            continue
        tid = entry.get("table_id")
        if not isinstance(tid, int) or isinstance(tid, bool):
            findings.append(f"lineage_invalid_source_table_id:{tid!r}")
            continue
        if tid < 0:
            findings.append(f"lineage_invalid_source_table_id_range:{tid}")
            continue
        if tid in table_map:
            findings.append(f"lineage_duplicate_source_table_id:{tid}")
            continue
        raw_path = entry.get("path")
        if (
            not isinstance(raw_path, list)
            or not raw_path
            or not all(isinstance(part, str) and part for part in raw_path)
        ):
            findings.append(f"lineage_invalid_source_table_path:{raw_path!r}")
            continue
        path_t = tuple(raw_path)
        kind = entry.get("kind")
        if not isinstance(kind, str) or kind not in LINEAGE_SOURCE_KINDS:
            findings.append(f"lineage_invalid_source_table_kind:{kind!r}")
        name = entry.get("name")
        if not isinstance(name, str) or not name:
            findings.append(f"lineage_invalid_source_table_name:{name!r}")
        if path_t in seen_paths:
            findings.append(
                f"lineage_duplicate_source_table_path:{'.'.join(path_t)}:"
                f"table_ids={seen_paths[path_t]},{tid}"
            )
        else:
            seen_paths[path_t] = tid
        table_map[tid] = {"path": path_t, "kind": kind, "name": name}
    return table_map


def _actual_source_signature(entry: dict[str, Any], relation_key: str) -> tuple[Any, ...]:
    return (
        relation_key,
        entry["column"],
        entry["role"],
        entry["kind"],
        entry["is_wildcard"],
        entry["qualified_name"],
    )


def _expected_source_signature(src: dict[str, Any]) -> tuple[Any, ...]:
    return (
        src["relation"],
        src["column"],
        src["role"],
        src["kind"],
        src["is_wildcard"],
        src["qualified_name"],
    )


def _expected_source_display(
    src: dict[str, Any], relations: dict[str, dict[str, Any]]
) -> str:
    rel = relations[src["relation"]]
    col = "*" if src["is_wildcard"] else str(src["column"])
    return _lineage_source_display(rel["table_path"], col, src["role"])


def _actual_source_display(entry: dict[str, Any], relation_key: str) -> str:
    return _lineage_source_display(entry["path"], entry["column"] or "*", entry["role"])


def _classify_actual_relations(
    entry: dict[str, Any],
    expected_rel_by_pair: dict[tuple[tuple[str, ...], str], str],
    findings: list[str],
    prefix: str,
    *,
    record_refs: dict[str, set[int]],
    ref_identity: dict[int, set[tuple[Any, ...]]],
    ref_relations: dict[int, set[str]],
) -> str:
    pair = (entry["path"], entry["table_alias"])
    relation_key = expected_rel_by_pair.get(pair)
    if relation_key is None:
        findings.append(
            f"{prefix}_unexpected_source_relation:"
            f"path={'.'.join(entry['path'])},alias={entry['table_alias']!r}"
        )
        relation_key = f"<unexpected:{'.'.join(entry['path'])}:{entry['table_alias']}>"
    ref_id = entry["table_ref_id"]
    if isinstance(ref_id, int) and not isinstance(ref_id, bool):
        record_refs.setdefault(relation_key, set()).add(ref_id)
        ref_identity.setdefault(ref_id, set()).add(
            (entry["table_id"], entry["path"], entry["table_alias"])
        )
        ref_relations.setdefault(ref_id, set()).add(relation_key)
    return relation_key


def validate_lineage_doc(doc: dict[str, Any], spec: dict[str, Any]) -> tuple[bool, list[str]]:
    """Validate lineage against an independently defined expected spec.

    The validator separates physical table identity (`table_id` -> source_tables
    path), relation reference instance (`table_ref_id` + alias), column source
    identity and the public `qualified_name` (physical path + "." + column for
    extern_table).  `table_id` and `table_ref_id` are independent ID spaces;
    each may be consistently renumbered.  Expected relation paths, aliases,
    columns, roles, transforms and qualified names come from the spec, never
    from the document under validation.
    """
    normalized = _normalize_lineage_spec(spec)
    relations: dict[str, dict[str, Any]] = normalized["relations"]
    expected_outputs: list[dict[str, Any]] = normalized["outputs"]
    expected_preds: list[dict[str, Any]] = normalized["predicate_sources"]
    findings: list[str] = []
    if doc.get("kind") != "query_lineage":
        findings.append(f"lineage_unsupported_kind:{doc.get('kind')!r}")
    table_map = _lineage_table_catalog(doc, findings)
    expected_paths = list(normalized["source_tables"])
    actual_paths = [entry["path"] for entry in table_map.values()]
    missing_tables = sorted(set(expected_paths) - set(actual_paths))
    extra_tables = sorted(set(actual_paths) - set(expected_paths))
    if missing_tables:
        findings.append(
            "lineage_missing_source_tables:" + ",".join(".".join(p) for p in missing_tables)
        )
    if extra_tables:
        findings.append(
            "lineage_unexpected_source_tables:" + ",".join(".".join(p) for p in extra_tables)
        )
    expected_path_counts = Counter(expected_paths)
    actual_path_counts = Counter(actual_paths)
    if not missing_tables and not extra_tables and expected_path_counts != actual_path_counts:
        findings.append("lineage_source_table_count_mismatch")

    cols = doc.get("columns")
    if not isinstance(cols, list):
        return False, ["lineage:missing_columns_array"]
    expected_column_count = normalized.get("column_count", len(expected_outputs))
    if len(cols) != len(expected_outputs) or len(cols) != expected_column_count:
        findings.append(
            f"lineage_column_count:expected={len(expected_outputs)},got={len(cols)}"
        )

    expected_rel_by_pair = {
        (rel["table_path"], rel["alias"]): key for key, rel in relations.items()
    }
    record_refs: dict[str, set[int]] = {}
    ref_identity: dict[int, set[tuple[Any, ...]]] = {}
    ref_relations: dict[int, set[str]] = {}
    require_ref_id = bool(normalized.get("require_table_ref_id", True))

    for idx, expected_out in enumerate(expected_outputs):
        target_name = expected_out["name"]
        if idx >= len(cols):
            findings.append(f"lineage_missing_target:{target_name}")
            continue
        col = cols[idx]
        if not isinstance(col, dict):
            findings.append(f"lineage_malformed_column:{idx}")
            continue
        if col.get("name") != target_name:
            findings.append(
                f"lineage_missing_target:{target_name}:got={col.get('name')!r}"
            )
        if col.get("index") != idx:
            findings.append(
                f"lineage_target_index:expected={idx},"
                f"got_index={col.get('index')!r},got_position={idx}"
            )
        expected_wild = bool(expected_out.get("is_wildcard", False))
        if col.get("is_wildcard") is not expected_wild:
            findings.append(
                f"lineage_output_is_wildcard:column={target_name},"
                f"expected={expected_wild},got={col.get('is_wildcard')!r}"
            )
        transforms = col.get("transforms")
        required = set(expected_out.get("required_transforms", ()))
        if not isinstance(transforms, list) or not all(isinstance(x, str) for x in transforms):
            findings.append("lineage_invalid_transforms")
        else:
            missing_t = sorted(required - set(transforms))
            if missing_t:
                findings.append("lineage_missing_transforms:" + ",".join(missing_t))
        if expected_out.get("is_opaque", False) or col.get("is_opaque") is not False:
            findings.append("lineage_target_marked_opaque")
        if expected_out.get("is_incomplete", False) or col.get("is_incomplete") is not False:
            findings.append("lineage_target_marked_incomplete")

        raw_sources = col.get("sources")
        actual_sigs: list[tuple[Any, ...]] = []
        actual_display: list[str] = []
        if not isinstance(raw_sources, list):
            findings.append("lineage_invalid_sources_field")
        else:
            for src in raw_sources:
                entry = _validate_lineage_source_entry(
                    src, table_map, findings, "lineage_source",
                    require_ref_id=require_ref_id,
                )
                if entry is None:
                    continue
                relation_key = _classify_actual_relations(
                    entry, expected_rel_by_pair, findings, "lineage_source",
                    record_refs=record_refs, ref_identity=ref_identity,
                    ref_relations=ref_relations,
                )
                actual_sigs.append(_actual_source_signature(entry, relation_key))
                actual_display.append(_actual_source_display(entry, relation_key))
        expected_sigs = [
            _expected_source_signature(src) for src in expected_out.get("sources", [])
        ]
        if len(actual_sigs) != len(set(actual_sigs)):
            findings.append("lineage_duplicate_source_entries")
        expected_counter = Counter(expected_sigs)
        actual_counter = Counter(actual_sigs)
        for sig, count in sorted(
            (expected_counter - actual_counter).items(), key=lambda item: str(item[0])
        ):
            src = expected_out["sources"][expected_sigs.index(sig)]
            disp = _expected_source_display(src, relations)
            for _ in range(count):
                findings.append(f"lineage_missing_sources:{disp}")
        for sig, count in sorted(
            (actual_counter - expected_counter).items(), key=lambda item: str(item[0])
        ):
            disp = actual_display[actual_sigs.index(sig)] if sig in actual_sigs else str(sig)
            for _ in range(count):
                findings.append(f"lineage_unexpected_sources:{disp}")

    raw_preds = doc.get("predicate_sources")
    actual_pred_sigs: list[tuple[Any, ...]] = []
    actual_pred_display: list[str] = []
    if not isinstance(raw_preds, list):
        findings.append("lineage_invalid_predicate_sources_field")
    else:
        for src in raw_preds:
            entry = _validate_lineage_source_entry(
                src, table_map, findings, "lineage_predicate_source",
                require_ref_id=require_ref_id,
            )
            if entry is None:
                continue
            relation_key = _classify_actual_relations(
                entry, expected_rel_by_pair, findings, "lineage_predicate_source",
                record_refs=record_refs, ref_identity=ref_identity,
                ref_relations=ref_relations,
            )
            actual_pred_sigs.append(_actual_source_signature(entry, relation_key))
            actual_pred_display.append(_actual_source_display(entry, relation_key))
    expected_pred_sigs = [_expected_source_signature(src) for src in expected_preds]
    if len(actual_pred_sigs) != len(set(actual_pred_sigs)):
        findings.append("lineage_duplicate_predicate_source_entries")
    expected_pred_counter = Counter(expected_pred_sigs)
    actual_pred_counter = Counter(actual_pred_sigs)
    for sig, count in sorted(
        (expected_pred_counter - actual_pred_counter).items(), key=lambda item: str(item[0])
    ):
        src = expected_preds[expected_pred_sigs.index(sig)]
        disp = _expected_source_display(src, relations)
        for _ in range(count):
            findings.append(f"lineage_missing_predicate_sources:{disp}")
    for sig, count in sorted(
        (actual_pred_counter - expected_pred_counter).items(), key=lambda item: str(item[0])
    ):
        disp = (
            actual_pred_display[actual_pred_sigs.index(sig)]
            if sig in actual_pred_sigs
            else str(sig)
        )
        for _ in range(count):
            findings.append(f"lineage_unexpected_predicate_sources:{disp}")

    # Reference-instance consistency across all outputs and predicate sources.
    for ref_id in sorted(ref_identity):
        identities = ref_identity[ref_id]
        if len(identities) > 1:
            detail = ";".join(
                f"table_id={tid}:path={'.'.join(path)}:alias={alias!r}"
                for tid, path, alias in sorted(identities, key=lambda x: str(x))
            )
            findings.append(f"lineage_table_ref_conflict:ref_id={ref_id}:{detail}")
    for relation_key, ref_ids in sorted(record_refs.items()):
        if len(ref_ids) > 1:
            findings.append(
                f"lineage_split_reference_instance:relation={relation_key}:"
                f"ref_ids={sorted(ref_ids)}"
            )
    for ref_id, rels in sorted(ref_relations.items()):
        if len(rels) > 1:
            findings.append(
                f"lineage_shared_reference_instance:ref_id={ref_id}:"
                f"relations={sorted(rels)}"
            )

    if doc.get("has_opaque_predicate") is not False:
        findings.append("lineage_opaque_predicate_flag")
    if doc.get("is_incomplete") is not False:
        findings.append("lineage_document_marked_incomplete")
    findings = list(dict.fromkeys(findings))
    return not findings, findings


def evaluate_lineage(
    bin_path: Path,
    spec: dict[str, Any],
    lineage_runner: Callable[[str], tuple[dict[str, Any] | None, str, str]] | None = None,
) -> tuple[bool, dict[str, Any] | None, str, str, list[str]]:
    runner = lineage_runner or (lambda source: run_lineage_doc(bin_path, source))
    doc, err, err_kind = runner(spec["query"])
    if err_kind:
        return False, doc, err, err_kind, [f"lineage_{err_kind.lower()}"]
    assert doc is not None
    ok, findings = validate_lineage_doc(doc, spec)
    return ok, doc, "", "", findings


TOOL_FAILURE_MARKERS = (
    "unexpected argument",
    "unrecognized option",
    "unknown argument",
    "invalid value",
    "permission denied",
    "access is denied",
    "operation not permitted",
    "failed to read",
    "failed to open",
    "failed to launch",
    "failed to execute",
    "cannot find",
    "could not find",
    "no such file",
    "not found",
    "os error",
    "usage:",
    "panicked",
    "panic:",
    "traceback",
    "segmentation fault",
    "broken pipe",
    "the system cannot find",
)

_ARIADNE_SOURCE_LINE_RE = re.compile(r"^\s*\d+\s*[│|]\s?(.*)$")


def classify_tool_failure(stderr: str) -> str:
    """Categorize a non-language upstream failure conservatively."""
    lower = (stderr or "").lower()
    if "unexpected argument" in lower or "unrecognized option" in lower or "unknown argument" in lower:
        return "TOOL_ARGUMENT_ERROR"
    if "permission denied" in lower or "access is denied" in lower or "operation not permitted" in lower:
        return "TOOL_PERMISSION_ERROR"
    if "failed to read" in lower or "failed to open" in lower or "no such file" in lower or "cannot find" in lower:
        return "TOOL_IO_ERROR"
    if "panicked" in lower or "panic:" in lower or "segmentation fault" in lower:
        return "TOOL_CRASH"
    if "traceback" in lower:
        return "TOOL_TRACEBACK"
    if "usage:" in lower:
        return "TOOL_USAGE_ERROR"
    return "UNCONFIRMED_NON_LANGUAGE_FAILURE"


def is_explicit_language_diagnostic(stderr: str, source: str = "") -> bool:
    """Positive-evidence check for an upstream PRQL language diagnostic.

    A non-zero exit plus a generic `error:` prefix is *not* sufficient: CLI
    argument errors and stdin/IO failures also use that prefix.  Acceptance
    requires (a) a diagnostic header, (b) no tool/process failure marker,
    (c) a quoted source line that actually comes from the input PRQL, (d) a
    source-span marker, and (e) a source-location anchor.  When these cannot be
    confirmed the caller conservatively records COMPILE_ERROR.
    """
    if not stderr or not source:
        return False
    lower = stderr.lower()
    if any(marker in lower for marker in TOOL_FAILURE_MARKERS):
        return False
    if re.search(r"(?im)^\s*error(?:\[[^\]]+\])?:", stderr) is None:
        return False
    if not re.search(r"╭─\[|-->|:\d+:\d+|\bline\s+\d+\b", stderr):
        return False
    if not re.search(r"[\^~]|─|┬|╰|╯", stderr):
        return False
    source_lines = [line.strip() for line in source.splitlines() if len(line.strip()) >= 3]
    if not source_lines:
        return False
    quoted = False
    for raw in stderr.splitlines():
        match = _ARIADNE_SOURCE_LINE_RE.match(raw)
        candidate = match.group(1).strip() if match else raw.strip()
        if any(src_line in candidate for src_line in source_lines):
            quoted = True
            break
    return quoted


def classify_upstream_compile_failure(
    rc: int, stderr: str, source: str
) -> dict[str, Any]:
    """Classify a non-zero upstream compile result with separated evidence."""
    if is_explicit_language_diagnostic(stderr, source):
        return {
            "execution_status": "UPSTREAM_REJECTED",
            "compile_rc": rc,
            "stderr": stderr[:400],
            "diagnostic_evidence": "LANGUAGE_DIAGNOSTIC_WITH_SOURCE_SPAN",
        }
    return {
        "execution_status": "COMPILE_ERROR",
        "compile_rc": rc,
        "stderr": stderr[:400],
        "failure_category": classify_tool_failure(stderr),
    }


def collect_upstream_evidence(
    prqlc_path: Path,
    compile_fn: Callable[[Path, str, str], tuple[int, str, str]] = compile_prqlc,
) -> dict[str, dict[str, Any]]:
    """Execute every R01 variant through upstream and record per-case evidence.

    Execution status values are deliberately separate from any adjudication
    label: COMPILE_TIMEOUT, COMPILE_ERROR, EMPTY_SQL, UPSTREAM_REJECTED,
    ENGINE_EXECUTION_ERROR, EXECUTED.
    """
    evidence: dict[str, dict[str, Any]] = {}
    for case_id, source in R01_VARIANTS:
        try:
            rc, out, err = compile_fn(prqlc_path, source, "sql.sqlite")
        except subprocess.TimeoutExpired:
            evidence[case_id] = {"execution_status": "COMPILE_TIMEOUT"}
            continue
        except OSError as exc:
            evidence[case_id] = {
                "execution_status": "COMPILE_ERROR",
                "failure_category": "TOOL_LAUNCH_ERROR",
                "detail": f"launch failed: {exc}",
            }
            continue
        except Exception as exc:  # injected/stub failure is recorded, never hidden
            evidence[case_id] = {
                "execution_status": "COMPILE_ERROR",
                "failure_category": "TOOL_EXCEPTION",
                "detail": f"{type(exc).__name__}: {exc}",
            }
            continue
        if rc != 0:
            evidence[case_id] = classify_upstream_compile_failure(rc, err, source)
            continue
        if not out.strip():
            evidence[case_id] = {
                "execution_status": "EMPTY_SQL",
                "compile_rc": rc,
            }
            continue
        con = fresh_sqlite(DATA_D0)
        try:
            names, rows = execute_query(con, out)
            evidence[case_id] = {
                "execution_status": "EXECUTED",
                "sql": out,
                "result_columns": names,
                "result_rows": [list(r) for r in rows],
            }
        except sqlite3.Error as exc:
            evidence[case_id] = {
                "execution_status": "ENGINE_EXECUTION_ERROR",
                "sql": out,
                "detail": str(exc),
            }
        finally:
            con.close()
    return evidence


def run_r01(
    compiler: Compiler,
    prqlc_path: Path | None,
    upstream_reason: str,
    *,
    tool_status: str = "NOT_CONFIGURED",
    compile_fn: Callable[[Path, str, str], tuple[int, str, str]] | None = None,
    simulated: bool = False,
) -> list[CaseResult]:
    results: list[CaseResult] = []
    for case_id, source in R01_VARIANTS:
        outcome = compiler.compile(source)
        notes: dict[str, Any] = {
            "evidence": ["PROJECT_CONTRACT"],
            "project_checks_executed": False,
            "ordered": False,
            "findings": [],
        }
        if outcome.timed_out:
            notes["findings"] = ["compile_timeout"]
            results.append(
                make_result(case_id, "r01", Status.TIMEOUT, "INV-07", detail="compile timeout",
                            notes=notes)
            )
            continue
        if not outcome.ok:
            notes["findings"] = ["compile_rejected"]
            results.append(
                make_result(
                    case_id, "r01", Status.COMPILE_REJECTED, "INV-07",
                    detail=f"rc={outcome.rc} stderr={outcome.stderr[:300]}", notes=notes,
                )
            )
            continue
        con = fresh_sqlite(DATA_D0)
        scalar: dict[str, Any] | None = None
        try:
            names, rows = execute_query(con, outcome.sql)
            scalar = evaluate_scalar_result(
                names, rows, expected_name="s", allow_null=True
            )
        except sqlite3.Error as exc:
            notes["findings"] = ["sql_execution_error"]
            results.append(
                make_result(
                    case_id, "r01", Status.SQL_EXECUTION_ERROR, "INV-07",
                    detail=str(exc), notes={**notes, "sql": outcome.sql},
                )
            )
            continue
        finally:
            con.close()
        if scalar is None or not scalar["structure_ok"]:
            notes.update(
                {
                    "sql": outcome.sql,
                    "result_columns": names,
                    "result_rows": [list(r) for r in rows],
                    "result_row_count": len(rows),
                    "result_column_count": len(names),
                    "scalar_structure": scalar,
                    "ordered": False,
                    "findings": ["scalar_shape_mismatch"]
                    + (scalar["findings"] if scalar else []),
                }
            )
            results.append(
                make_result(
                    case_id,
                    "r01",
                    Status.SHAPE_MISMATCH,
                    "INV-07",
                    detail="R01 scalar observation is not a single row/column: "
                    + (scalar["findings"][0] if scalar and scalar["findings"] else "invalid"),
                    observed={
                        "columns": names,
                        "rows": [list(r) for r in rows],
                        "row_count": len(rows),
                        "column_count": len(names),
                    },
                    notes=notes,
                )
            )
            continue
        observed_value = scalar["value"]
        lineage_doc, lineage_err, lineage_kind = run_lineage_doc(compiler.bin_path, source)
        notes.update(
            {
                "sql": outcome.sql,
                "result_columns": names,
                "result_rows": [list(r) for r in rows],
                "lineage_sources": lineage_source_lists(lineage_doc),
                "lineage_summary": lineage_summary(lineage_doc),
                "lineage_error": lineage_err,
            }
        )
        if lineage_kind == "TIMEOUT":
            notes["findings"] = ["lineage_timeout"]
            results.append(
                make_result(case_id, "r01", Status.TIMEOUT, "INV-07",
                            detail="lineage timeout", notes=notes)
            )
            continue
        if lineage_kind:
            notes["findings"] = [f"lineage_{lineage_kind.lower()}"]
            results.append(
                make_result(
                    case_id, "r01", Status.HARNESS_ERROR, "INV-07",
                    detail=f"lineage command failed: {lineage_err}", notes=notes,
                )
            )
            continue
        notes["project_checks_executed"] = True
        notes["evidence"] = ["PROJECT_CONTRACT", "ENGINE_OBSERVED"]
        results.append(
            make_result(
                case_id,
                "r01",
                Status.OPEN_QUESTION,
                "INV-07",
                detail="OPEN vs CLOSED wildcard/alias visibility difference requires architecture adjudication",
                expected={"note": "no asserted expected value (OPEN_QUESTION)"},
                observed={"s": observed_value},
                notes=notes,
            )
        )

    # Optional upstream prqlc 0.13.14 evidence (never fabricates a verdict).
    if prqlc_path is None:
        results.append(
            make_result(
                "R01-UPSTREAM-PRQLC",
                "r01",
                Status.NOT_RUN,
                "INV-07",
                detail=upstream_reason or "prqlc 0.13.14 not available",
                notes={
                    "tool_status": tool_status,
                    "evidence": ["UPSTREAM_UNAVAILABLE"],
                    "upstream_evidence_complete": False,
                    "adjudication": "PENDING",
                    "ordered": False,
                    "findings": [],
                },
            )
        )
        return results

    effective_compile_fn = compile_fn if compile_fn is not None else compile_prqlc
    simulated_effective = simulated or (effective_compile_fn is not compile_prqlc)
    upstream = collect_upstream_evidence(prqlc_path, effective_compile_fn)
    statuses = [entry.get("execution_status") for entry in upstream.values()]
    status_counts = dict(sorted(Counter(statuses).items()))
    complete = all(s in ("EXECUTED", "UPSTREAM_REJECTED") for s in statuses)
    evidence_labels: list[str] = []
    if complete:
        if "EXECUTED" in statuses:
            evidence_labels.append("UPSTREAM_EXECUTED")
        if "UPSTREAM_REJECTED" in statuses:
            evidence_labels.append("UPSTREAM_REJECTED")
        result_status = Status.OPEN_QUESTION
        detail = "upstream observations collected; architecture adjudication pending"
        findings: list[str] = []
    elif "COMPILE_TIMEOUT" in statuses:
        result_status = Status.TIMEOUT
        detail = "upstream execution incomplete: timeout observed"
        evidence_labels.append("UPSTREAM_TIMEOUT")
        findings = ["upstream_evidence_incomplete"]
    elif "ENGINE_EXECUTION_ERROR" in statuses:
        result_status = Status.SQL_EXECUTION_ERROR
        detail = "upstream SQL could not be executed on SQLite"
        evidence_labels.append("ENGINE_EXECUTION_ERROR")
        findings = ["upstream_evidence_incomplete"]
    else:
        result_status = Status.COMPILE_REJECTED
        detail = "upstream compile did not produce executable observations"
        evidence_labels.append("UPSTREAM_COMPILE_ERROR")
        findings = ["upstream_evidence_incomplete"]

    notes = {
        "tool_status": "AVAILABLE",
        "evidence": evidence_labels,
        "upstream_cases": upstream,
        "upstream_execution_status_counts": status_counts,
        "upstream_evidence_complete": complete,
        "adjudication": "PENDING",
        "simulated": simulated_effective,
        "ordered": False,
        "findings": findings,
    }
    if simulated_effective:
        notes["evidence"] = sorted(list(evidence_labels) + ["SIMULATED"])
    results.append(
        make_result(
            "R01-UPSTREAM-PRQLC",
            "r01",
            result_status,
            "INV-07",
            detail=detail,
            expected={"terminal_observations": len(R01_VARIANTS)} if not complete else None,
            observed={"execution_status_counts": status_counts} if not complete else None,
            notes=notes,
        )
    )
    return results


# ---------------------------------------------------------------------------
# INV-05 lineage checks and agreement cases
# ---------------------------------------------------------------------------


def run_compiled_scalar_stage(
    compiler: Compiler,
    source: str,
    rows: list[tuple[Any, ...]],
    extra_sql: str = "",
    *,
    expected_name: str | None = "s",
    allow_null: bool = False,
    expected_types: tuple[type, ...] | None = None,
) -> dict[str, Any]:
    outcome = compiler.compile(source)
    if outcome.timed_out:
        return {"status": "TIMEOUT", "detail": "compile timeout", "sql": ""}
    if not outcome.ok:
        return {
            "status": "COMPILE_REJECTED",
            "detail": f"rc={outcome.rc} {outcome.stderr[:300]}",
            "sql": outcome.sql,
        }
    con = fresh_sqlite(rows, extra_sql)
    try:
        names, result_rows = execute_query(con, outcome.sql)
        scalar = evaluate_scalar_result(
            names,
            result_rows,
            expected_name=expected_name,
            allow_null=allow_null,
            expected_types=expected_types,
        )
        if not scalar["structure_ok"]:
            return {
                "status": "SHAPE_MISMATCH",
                "detail": "; ".join(scalar["findings"]),
                "columns": names,
                "rows": [list(r) for r in result_rows],
                "row_count": scalar["row_count"],
                "column_count": scalar["column_count"],
                "scalar_structure": scalar,
                "findings": scalar["findings"],
                "sql": outcome.sql,
            }
        return {
            "status": "OK",
            "value": scalar["value"],
            "columns": names,
            "rows": [list(r) for r in result_rows],
            "row_count": scalar["row_count"],
            "column_count": scalar["column_count"],
            "scalar_structure": scalar,
            "sql": outcome.sql,
        }
    except sqlite3.Error as exc:
        return {
            "status": "SQL_EXECUTION_ERROR",
            "detail": str(exc),
            "sql": outcome.sql,
        }
    finally:
        con.close()


def run_materialized_scalar_stage(
    compiler: Compiler,
    source_a: str,
    source_b: str,
    rows: list[tuple[Any, ...]],
    extra_sql: str = "",
    method: str = "VIEW",
    *,
    expected_name: str | None = "s",
    allow_null: bool = False,
    expected_types: tuple[type, ...] | None = None,
) -> dict[str, Any]:
    outcome_a = compiler.compile(source_a)
    if outcome_a.timed_out:
        return {"status": "TIMEOUT", "detail": "compile A timeout", "sql_a": ""}
    if not outcome_a.ok:
        return {
            "status": "COMPILE_REJECTED",
            "detail": f"compile A rc={outcome_a.rc} {outcome_a.stderr[:300]}",
            "sql_a": outcome_a.sql,
        }
    outcome_b = compiler.compile(source_b)
    if outcome_b.timed_out:
        return {"status": "TIMEOUT", "detail": "compile B timeout", "sql_a": outcome_a.sql}
    if not outcome_b.ok:
        return {
            "status": "COMPILE_REJECTED",
            "detail": f"compile B rc={outcome_b.rc} {outcome_b.stderr[:300]}",
            "sql_a": outcome_a.sql,
        }
    con = fresh_sqlite(rows, extra_sql)
    try:
        create_materialized(con, method, "mid", outcome_a.sql)
        names, result_rows = execute_query(con, outcome_b.sql)
        scalar = evaluate_scalar_result(
            names,
            result_rows,
            expected_name=expected_name,
            allow_null=allow_null,
            expected_types=expected_types,
        )
        if not scalar["structure_ok"]:
            return {
                "status": "SHAPE_MISMATCH",
                "detail": "; ".join(scalar["findings"]),
                "columns": names,
                "rows": [list(r) for r in result_rows],
                "row_count": scalar["row_count"],
                "column_count": scalar["column_count"],
                "scalar_structure": scalar,
                "findings": scalar["findings"],
                "sql_a": outcome_a.sql,
                "sql_b": outcome_b.sql,
            }
        return {
            "status": "OK",
            "value": scalar["value"],
            "columns": names,
            "rows": [list(r) for r in result_rows],
            "row_count": scalar["row_count"],
            "column_count": scalar["column_count"],
            "scalar_structure": scalar,
            "sql_a": outcome_a.sql,
            "sql_b": outcome_b.sql,
        }
    except sqlite3.Error as exc:
        return {
            "status": "SQL_EXECUTION_ERROR",
            "detail": str(exc),
            "sql_a": outcome_a.sql,
            "sql_b": outcome_b.sql,
        }
    finally:
        con.close()


def run_agreement_case(
    compiler: Compiler,
    case_id: str,
    *,
    expected: Any,
    inline_source: str,
    source_a: str,
    source_b: str,
    extra_sql: str,
    lineage_spec: dict[str, Any],
    lineage_runner: Callable[[str], tuple[dict[str, Any] | None, str, str]] | None,
) -> CaseResult:
    """Agreement of independent expected, real MoonPRQL inline/materialized
    execution, and static lineage.  Stage failures keep their own status and
    are never rewritten into a business value or an old identity failure."""
    expected_types = None if expected is None else (type(expected),)
    inline = run_compiled_scalar_stage(
        compiler, inline_source, DATA_D0, extra_sql,
        allow_null=expected is None, expected_types=expected_types,
    )
    materialized = run_materialized_scalar_stage(
        compiler, source_a, source_b, DATA_D0, extra_sql, "VIEW",
        allow_null=expected is None, expected_types=expected_types,
    )
    lin_ok, lin_doc, lin_err, lin_kind, lin_findings = evaluate_lineage(
        compiler.bin_path, lineage_spec, lineage_runner
    )
    stage_statuses = [inline["status"], materialized["status"]]
    if lin_kind:
        stage_statuses.append(lin_kind)
    notes: dict[str, Any] = {
        "ordered": False,
        "lineage_summary": lineage_summary(lin_doc),
        "lineage_sources": lineage_source_lists(lin_doc),
        "lineage_identity": lineage_identity_summary(lin_doc),
        "lineage_error": lin_err,
        "sql_inline": inline.get("sql", ""),
        "sql_a": materialized.get("sql_a", ""),
        "sql_b": materialized.get("sql_b", ""),
        "scalar_inline": inline.get("scalar_structure"),
        "scalar_materialized": materialized.get("scalar_structure"),
        "findings": list(lin_findings),
    }
    failure_status = ""
    if "TIMEOUT" in stage_statuses:
        failure_status = Status.TIMEOUT.value
    elif any(k in ("CLI_ERROR", "PARSE_ERROR", "STRUCTURE_ERROR") for k in stage_statuses):
        failure_status = Status.HARNESS_ERROR.value
    elif "COMPILE_REJECTED" in stage_statuses:
        failure_status = Status.COMPILE_REJECTED.value
    elif "SQL_EXECUTION_ERROR" in stage_statuses:
        failure_status = Status.SQL_EXECUTION_ERROR.value
    elif "SHAPE_MISMATCH" in stage_statuses:
        failure_status = Status.SHAPE_MISMATCH.value
    if failure_status:
        detail_parts = []
        for name, stage in (("inline", inline), ("materialized", materialized)):
            if stage["status"] != "OK":
                detail_parts.append(f"{name}={stage['status']}({stage.get('detail', '')})")
        if lin_kind:
            detail_parts.append(f"lineage={lin_kind}({lin_err})")
        detail = "; ".join(detail_parts)
        notes["findings"] = sorted(set(notes["findings"] + [f"stage_failure:{failure_status}"]))
        return make_result(
            case_id,
            "lineage",
            Status(failure_status),
            "INV-05",
            detail=detail,
            expected=expected,
            observed={
                "inline": inline.get("value") if inline["status"] == "OK" else inline["status"],
                "materialized_view": (
                    materialized.get("value")
                    if materialized["status"] == "OK"
                    else materialized["status"]
                ),
            },
            notes=notes,
        )

    inline_ok = typed_value(inline["value"]) == typed_value(expected)
    mat_ok = typed_value(materialized["value"]) == typed_value(expected)
    findings = list(lin_findings)
    if not inline_ok:
        findings.append(
            f"inline_value_mismatch:expected={expected!r},got={inline['value']!r}"
        )
    if not mat_ok:
        findings.append(
            "materialized_value_mismatch:"
            f"expected={expected!r},got={materialized['value']!r}"
        )
    notes["findings"] = findings
    if lin_ok and inline_ok and mat_ok:
        status = Status.MATCH
        detail = ""
    elif not lin_ok:
        status = Status.COLUMN_IDENTITY_MISMATCH
        detail = (
            f"static lineage mismatch: {findings}; inline={inline['value']}, "
            f"materialized VIEW={materialized['value']}, expected={expected}"
        )
    elif inline_ok and not mat_ok:
        status = Status.COLUMN_IDENTITY_MISMATCH
        detail = (
            f"lineage source(s)={lineage_source_lists(lin_doc)}; inline={inline['value']}, "
            f"materialized VIEW={materialized['value']}, expected={expected}"
        )
    else:
        status = Status.VALUE_MISMATCH
        detail = (
            f"lineage source(s)={lineage_source_lists(lin_doc)}; inline={inline['value']}, "
            f"materialized VIEW={materialized['value']}, expected={expected}"
        )
    return make_result(
        case_id,
        "lineage",
        status,
        "INV-05",
        defect="B03" if status is not Status.MATCH else None,
        detail=detail,
        expected=expected,
        observed={
            "inline": inline["value"],
            "materialized_view": materialized["value"],
        },
        notes=notes,
    )


def run_lineage_cases(
    bin_path: Path,
    compiler: Compiler,
    *,
    lineage_runner: Callable[[str], tuple[dict[str, Any] | None, str, str]] | None = None,
) -> list[CaseResult]:
    results: list[CaseResult] = []
    for case_id in ("LINEAGE-T01", "LINEAGE-JOIN"):
        spec = LINEAGE_SPECS[case_id]
        ok, doc, err, err_kind, findings = evaluate_lineage(
            bin_path, spec, lineage_runner
        )
        notes: dict[str, Any] = {
            "ordered": False,
            "lineage_summary": lineage_summary(doc),
            "lineage_sources": lineage_source_lists(doc),
            "lineage_identity": lineage_identity_summary(doc),
            "lineage_error": err,
            "findings": findings,
        }
        if err_kind:
            if err_kind == "TIMEOUT":
                status = Status.TIMEOUT
            elif err_kind in ("PARSE_ERROR", "STRUCTURE_ERROR"):
                status = Status.HARNESS_ERROR
            else:
                status = Status.COMPILE_REJECTED
            results.append(
                make_result(case_id, "lineage", status, "INV-05", detail=err, notes=notes)
            )
            continue
        results.append(
            make_result(
                case_id,
                "lineage",
                Status.MATCH if ok else Status.COLUMN_IDENTITY_MISMATCH,
                "INV-05",
                defect=None if ok else "B03",
                detail="" if ok else f"static lineage does not match contract: {findings}",
                notes=notes,
            )
        )

    t01_expected = independent_scalar(DATA_D0, "SELECT SUM(amount * 2) FROM t")
    results.append(
        run_agreement_case(
            compiler,
            "LINEAGE-AGREE-T01",
            expected=t01_expected,
            inline_source=LINEAGE_SPECS["LINEAGE-T01"]["query"],
            source_a="from t\nderive {amount = amount * 2}\n",
            source_b="from mid\naggregate {s = sum amount}\n",
            extra_sql="",
            lineage_spec=LINEAGE_SPECS["LINEAGE-T01"],
            lineage_runner=lineage_runner,
        )
    )
    join_expected = independent_scalar(DATA_D0, JOIN_INNER_SQL, JOIN_INNER_EXTRA)
    results.append(
        run_agreement_case(
            compiler,
            "LINEAGE-AGREE-JOIN",
            expected=join_expected,
            inline_source=LINEAGE_SPECS["LINEAGE-JOIN"]["query"],
            source_a="from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
            source_b="from mid\naggregate {s = sum amount}\n",
            extra_sql=JOIN_INNER_EXTRA,
            lineage_spec=LINEAGE_SPECS["LINEAGE-JOIN"],
            lineage_runner=lineage_runner,
        )
    )
    return results


# ---------------------------------------------------------------------------
# Protective semantics / control group
# ---------------------------------------------------------------------------


def run_controls(compiler: Compiler) -> list[CaseResult]:
    results: list[CaseResult] = []
    rows = DATA_D0

    # 14.1 qualified source reference vs derived value.
    results.append(
        run_simple_query(
            compiler,
            "CTRL-OLD-NEW-QUALIFIED",
            "control",
            "from t\nderive {amount = amount * 2}\nselect {\n  old = t.amount,\n  new = amount\n}\n",
            rows,
            ("old", "new"),
            [(9, 18), (2, 4), (13, 26), (6, 12)],
            False,
            "INV-02",
            defect="CTRL",
        )
    )

    # 14.2 same derive tuple: RHS evaluated against pre-derive frame.
    results.append(
        run_simple_query(
            compiler,
            "CTRL-TUPLE-DERIVE",
            "control",
            "from t\nderive {\n  amount = amount * 2,\n  other = amount + 1\n}\n"
            "select {amount, other}\n",
            rows,
            ("amount", "other"),
            [(18, 10), (4, 3), (26, 14), (12, 7)],
            False,
            "INV-02",
            defect="CTRL",
        )
    )

    # 14.3 separate derive statements: second sees replaced `amount`.
    results.append(
        run_simple_query(
            compiler,
            "CTRL-SEPARATE-DERIVE",
            "control",
            "from t\nderive {amount = amount * 2}\nderive {other = amount + 1}\n"
            "select {amount, other}\n",
            rows,
            ("amount", "other"),
            [(18, 19), (4, 5), (26, 27), (12, 13)],
            False,
            "INV-02",
            defect="CTRL",
        )
    )

    # 14.4 explicit select changes scope: t.amount must be undefined_ident.
    diag_source = (
        "from t\nselect {id, amount}\nderive {amount = amount * 2}\n"
        "select {old = t.amount, new = amount}\n"
    )
    out = compiler.compile(diag_source)
    if out.timed_out:
        results.append(
            make_result("CTRL-EXPLICIT-SELECT-DIAG", "control", Status.TIMEOUT, "INV-02",
                        detail="compile timeout")
        )
    elif out.rc != 0 and "undefined_ident" in out.stderr:
        results.append(
            make_result(
                "CTRL-EXPLICIT-SELECT-DIAG", "control", Status.MATCH, "INV-02",
                detail="undefined_ident diagnostic preserved",
                expected={"diagnostic": "undefined_ident"}, observed={"rc": out.rc},
                notes={"stderr": out.stderr[:500]},
            )
        )
    elif out.rc != 0:
        results.append(
            make_result(
                "CTRL-EXPLICIT-SELECT-DIAG", "control", Status.COMPILE_REJECTED, "INV-02",
                detail=f"rejected with unexpected diagnostic: {out.stderr[:300]}",
            )
        )
    else:
        results.append(
            make_result(
                "CTRL-EXPLICIT-SELECT-DIAG", "control", Status.VALUE_MISMATCH, "INV-02",
                detail="expected undefined_ident diagnostic but compilation succeeded",
                notes={"sql": out.sql},
            )
        )

    # 14.5 self-join with duplicate output names (qualified selection).
    results.append(
        run_simple_query(
            compiler,
            "CTRL-SELFJOIN",
            "control",
            "from a=t\njoin b=t (a.id == b.id)\nselect {a.amount, b.amount}\n",
            rows,
            ("amount", "amount"),
            [(9, 9), (2, 2), (13, 13), (6, 6)],
            False,
            "INV-02",
            defect="CTRL",
        )
    )

    # Colon-bearing ordinary business field (must not be treated as a helper).
    business_extra = (
        'CREATE TABLE business_data (id INTEGER, "price:usd" INTEGER);\n'
        "INSERT INTO business_data VALUES (1, 42), (2, 7);\n"
    )
    results.append(
        run_simple_query(
            compiler,
            "CTRL-COLON-FIELD",
            "control",
            "from business_data\nselect {`price:usd`, id}\n",
            [],
            ("price:usd", "id"),
            [(42, 1), (7, 2)],
            False,
            "INV-03",
            defect="CTRL",
            extra_sql=business_extra,
        )
    )

    # Closed select and NULL preservation.
    results.append(
        run_simple_query(
            compiler,
            "CTRL-CLOSED-SELECT",
            "control",
            "from t\nselect {id, amount}\n",
            rows,
            ("id", "amount"),
            [(1, 9), (2, 2), (3, 13), (4, 6)],
            False,
            "INV-03",
            defect="CTRL",
        )
    )
    results.append(
        run_simple_query(
            compiler,
            "CTRL-NULL-PRESERVE",
            "control",
            "from t\nselect {id, amount}\n",
            DATA_D1,
            ("id", "amount"),
            [(1, None), (2, 3), (3, 3), (4, -5)],
            False,
            "INV-03",
            defect="CTRL",
        )
    )
    return results


# ---------------------------------------------------------------------------
# 13 SQL targets x 2 compile-shape probes
# ---------------------------------------------------------------------------


DIALECT_SOURCES = {
    "A": "from t\nderive {amount = amount * 2}\n",
    "B": "from t\nselect {x = id, X = amount}\n",
}


@dataclass(frozen=True)
class DialectLexicalPolicy:
    """Minimal, immutable lexical/identifier policy for one SQL target.

    This is intentionally a finite contract for the fixed dialect probes, not
    a general SQL grammar.  Only rules backed by the target's documented
    behaviour (or the existing probe contract) are encoded; anything else is
    reported as uncertain instead of being silently accepted.
    """

    target: str | None
    allowed_quotes: frozenset[str]
    ambiguous_quotes: frozenset[str]
    binding_mode: str
    executable_comment_policy: str  # "reject" | "ignore"
    line_comment_mode: str  # "standard" | "mysql" | "conservative"
    hash_comments: bool = False
    nested_block_comments: bool = False
    reject_zero_length_delimited_identifiers: bool = False


_ALL_QUOTE_STYLES = frozenset({"double_quote", "backtick", "bracket"})
_QUOTE_STYLE_BY_TOKEN_KIND = {
    "IDENT_DQ": "double_quote",
    "IDENT_BT": "backtick",
    "IDENT_BR": "bracket",
}
_IDENT_TOKEN_KINDS = frozenset({"WORD", "IDENT_DQ", "IDENT_BT", "IDENT_BR"})
_STANDARD_DOUBLE_QUOTE_TARGETS = frozenset(
    {
        "sql.postgres",
        "sql.oracle",
        "sql.snowflake",
        "sql.duckdb",
        "sql.ansi",
        "sql.redshift",
        "sql.glaredb",
    }
)


def dialect_lexical_policy(target: str | None) -> DialectLexicalPolicy:
    """Return the finite lexical policy for one explicit SQL target.

    ``target=None`` is the compatibility entry used by low-level self-tests and
    non-dialect helpers.  It is conservative (executable comments rejected,
    ambiguous ``--`` rejected, no target-specific quote rejection) and is never
    used by the formal dialect run, which always passes its concrete target.
    """
    if target is None or not str(target).strip():
        return DialectLexicalPolicy(
            target=None,
            allowed_quotes=_ALL_QUOTE_STYLES,
            ambiguous_quotes=frozenset(),
            binding_mode="legacy_effective",
            executable_comment_policy="reject",
            line_comment_mode="conservative",
            hash_comments=False,
        )
    key = str(target).strip()
    low = key.lower()
    if low == "sql.postgres":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"double_quote"}),
            ambiguous_quotes=frozenset(),
            binding_mode="postgres_effective",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
            nested_block_comments=True,
            reject_zero_length_delimited_identifiers=True,
        )
    if low == "sql.sqlite":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=_ALL_QUOTE_STYLES,
            ambiguous_quotes=frozenset(),
            binding_mode="sqlite_fold",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
        )
    if low == "sql.mysql":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"backtick"}),
            ambiguous_quotes=frozenset({"double_quote"}),
            binding_mode="conservative",
            executable_comment_policy="reject",
            line_comment_mode="mysql",
            hash_comments=True,
        )
    if low == "sql.mssql":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"double_quote", "bracket"}),
            ambiguous_quotes=frozenset(),
            binding_mode="conservative",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
        )
    if low == "sql.bigquery":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"backtick"}),
            ambiguous_quotes=frozenset({"double_quote"}),
            binding_mode="conservative",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
        )
    if low == "sql.clickhouse":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"double_quote", "backtick"}),
            ambiguous_quotes=frozenset(),
            binding_mode="conservative",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
        )
    if low in _STANDARD_DOUBLE_QUOTE_TARGETS:
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=frozenset({"double_quote"}),
            ambiguous_quotes=frozenset(),
            binding_mode="conservative",
            executable_comment_policy="ignore",
            line_comment_mode="standard",
            hash_comments=False,
        )
    if low == "sql.generic":
        return DialectLexicalPolicy(
            target=key,
            allowed_quotes=_ALL_QUOTE_STYLES,
            ambiguous_quotes=frozenset(),
            binding_mode="legacy_effective",
            executable_comment_policy="reject",
            line_comment_mode="standard",
            hash_comments=False,
        )
    # Unknown target: no quote form is silently trusted.
    return DialectLexicalPolicy(
        target=key,
        allowed_quotes=frozenset(),
        ambiguous_quotes=_ALL_QUOTE_STYLES,
        binding_mode="conservative",
        executable_comment_policy="reject",
        line_comment_mode="conservative",
        hash_comments=False,
    )


@dataclass
class _SqlLexResult:
    tokens: list[tuple[str, str]]
    findings: list[str]
    unsupported_reason: str | None = None
    fatal: bool = False


def _scan_quoted_sql(sql: str, start: int, quote: str, close: str | None = None) -> tuple[str, int] | None:
    """Scan a quoted SQL token with doubled-delimiter escape support."""
    close = quote if close is None else close
    n = len(sql)
    j = start + 1
    buf: list[str] = []
    while j < n:
        if sql[j] == close:
            if j + 1 < n and sql[j + 1] == close:
                buf.append(close)
                j += 2
                continue
            return "".join(buf), j + 1
        buf.append(sql[j])
        j += 1
    return None


def _scan_block_comment(sql: str, start: int, *, nested: bool) -> int | None:
    """Return the index just past a block comment opened at ``start``.

    Non-nested targets keep the single-terminator scan.  Nested targets
    (PostgreSQL) use an iterative delimiter-depth count over the whole comment
    body: a single forward cursor, O(n) time, O(1) extra state, no recursion.
    Inside the comment body only the contiguous ``/*`` and ``*/`` pairs change
    depth; quotes, ``--`` and ``#`` have no lexical meaning there and newlines
    do not end the comment.  Returns None when EOF is reached with depth > 0.
    """
    n = len(sql)
    if not nested:
        end = sql.find("*/", start + 2)
        return None if end == -1 else end + 2
    depth = 1
    cursor = start + 2
    while cursor < n:
        if sql.startswith("/*", cursor):
            depth += 1
            cursor += 2
        elif sql.startswith("*/", cursor):
            depth -= 1
            cursor += 2
            if depth == 0:
                return cursor
        else:
            cursor += 1
    return None


def _line_comment_starts(sql: str, i: int, policy: DialectLexicalPolicy) -> tuple[bool, str | None]:
    """Decide whether ``--`` at i starts a line comment.

    Returns (starts, uncertainty_finding).  MySQL requires whitespace/control
    after ``--``; standard targets always treat ``--`` as a comment; the
    compatibility entry rejects the ambiguous non-whitespace form.
    """
    if not sql.startswith("--", i):
        return False, None
    nxt = sql[i + 2] if i + 2 < len(sql) else None
    if policy.line_comment_mode == "mysql":
        if nxt is None:
            return False, None
        if nxt.isspace() or ord(nxt) < 0x20:
            return True, None
        return False, None
    if policy.line_comment_mode == "conservative":
        if nxt is None or nxt.isspace() or ord(nxt) < 0x20:
            return True, None
        return False, f"line_comment_semantics_uncertain:{policy.target or 'default'}"
    return True, None


def _lex_sql(sql: str, policy: DialectLexicalPolicy) -> _SqlLexResult:
    """Lex one SQL statement under the finite target dialect policy.

    Comments are processed in lexical context only: quoted strings/identifiers
    are consumed atomically before comment recognition, and an ordinary block
    comment is skipped as one unit so text inside it is never re-parsed.
    """
    tokens: list[tuple[str, str]] = []
    i = 0
    n = len(sql)
    while i < n:
        c = sql[i]
        if c.isspace():
            i += 1
            continue
        if sql.startswith("--", i):
            starts, uncertain = _line_comment_starts(sql, i, policy)
            if uncertain is not None:
                return _SqlLexResult([], [uncertain], "line_comment_semantics_uncertain")
            if starts:
                j = i + 2
                while j < n and sql[j] not in "\r\n":
                    j += 1
                i = j
                continue
        if c == "#" and policy.hash_comments:
            j = i + 1
            while j < n and sql[j] not in "\r\n":
                j += 1
            i = j
            continue
        if sql.startswith("/*", i):
            if policy.executable_comment_policy == "reject" and (
                sql.startswith("/*!", i) or sql.startswith("/*M!", i)
            ):
                return _SqlLexResult(
                    [],
                    [f"executable_comment_unsupported:{policy.target or 'default'}"],
                    "executable_comment_unsupported",
                )
            end = _scan_block_comment(
                sql, i, nested=policy.nested_block_comments
            )
            if end is None:
                if policy.nested_block_comments:
                    return _SqlLexResult(
                        [],
                        ["unterminated_block_comment", "sql_lex_failed"],
                        "unterminated_block_comment",
                        True,
                    )
                return _SqlLexResult(
                    [], ["sql_lex_failed"], "unterminated_token_or_identifier", True
                )
            i = end
            continue
        if c == "'":
            scanned = _scan_quoted_sql(sql, i, "'")
            if scanned is None:
                return _SqlLexResult(
                    [], ["sql_lex_failed"], "unterminated_token_or_identifier", True
                )
            text, j = scanned
            tokens.append(("STRING", sql[i:j]))
            i = j
            continue
        if c in ('"', "`"):
            kind = "IDENT_DQ" if c == '"' else "IDENT_BT"
            scanned = _scan_quoted_sql(sql, i, c)
            if scanned is None:
                return _SqlLexResult(
                    [], ["sql_lex_failed"], "unterminated_token_or_identifier", True
                )
            text, j = scanned
            if (
                kind == "IDENT_DQ"
                and policy.reject_zero_length_delimited_identifiers
                and len(text) == 0
            ):
                return _SqlLexResult(
                    [],
                    ["zero_length_delimited_identifier", "sql_lex_failed"],
                    "zero_length_delimited_identifier",
                    True,
                )
            tokens.append((kind, text))
            i = j
            continue
        if c == "[":
            scanned = _scan_quoted_sql(sql, i, "[", "]")
            if scanned is None:
                return _SqlLexResult(
                    [], ["sql_lex_failed"], "unterminated_token_or_identifier", True
                )
            text, j = scanned
            tokens.append(("IDENT_BR", text))
            i = j
            continue
        if c in "(),.;*":
            tokens.append(("PUNCT", c))
            i += 1
            continue
        if c.isalpha() or c == "_":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] in "_$"):
                j += 1
            tokens.append(("WORD", sql[i:j]))
            i = j
            continue
        if c in "0123456789":
            j = i + 1
            while j < n and (sql[j].isalnum() or sql[j] == "."):
                j += 1
            tokens.append(("NUMBER", sql[i:j]))
            i = j
            continue
        tokens.append(("OP", c))
        i += 1
    return _SqlLexResult(tokens, [])


def _tokenize_sql(
    sql: str, target: str | None = None
) -> list[tuple[str, str]] | None:
    """Lightweight SQL lexer sufficient for projection-shape checks.

    Returns None on unterminated tokens or lexically unsupported constructs so
    callers can report UNKNOWN/UNSUPPORTED instead of asserting a shape.
    Token kinds keep quote provenance: WORD, IDENT_DQ, IDENT_BT, IDENT_BR.
    """
    res = _lex_sql(sql, dialect_lexical_policy(target))
    if res.fatal or res.unsupported_reason is not None:
        return None
    return res.tokens


def _is_kw(token: tuple[str, str], word: str) -> bool:
    return token[0] == "WORD" and token[1].upper() == word


_PROJECTION_TERMINATORS = frozenset(
    {"FROM", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "UNION", "INTERSECT", "EXCEPT", "QUALIFY"}
)


def _projection_item_is_wildcard(item: list[tuple[str, str]]) -> bool:
    return _wildcard_qualifier(item) is not False


def _wildcard_qualifier(item: list[tuple[str, str]]) -> str | None | bool:
    """Return None for `*`, qualifier text for `t.*`, False if not a wildcard."""
    if item == [("PUNCT", "*")]:
        return None
    if len(item) >= 3 and item[-1] == ("PUNCT", "*"):
        prefix = item[:-1]
        if prefix[-1] != ("PUNCT", ".") or len(prefix) % 2 != 0:
            return False
        parts: list[str] = []
        for idx, tok in enumerate(prefix):
            if idx % 2 == 0:
                if not _is_ident_token(tok):
                    return False
                parts.append(tok[1])
            elif tok != ("PUNCT", "."):
                return False
        return ".".join(parts)
    return False


def _strip_outer_parens(tokens: list[tuple[str, str]]) -> list[tuple[str, str]]:
    while len(tokens) >= 2 and tokens[0] == ("PUNCT", "(") and tokens[-1] == ("PUNCT", ")"):
        depth = 0
        closes_at_end = True
        for idx, tok in enumerate(tokens):
            if tok == ("PUNCT", "("):
                depth += 1
            elif tok == ("PUNCT", ")"):
                depth -= 1
                if depth == 0 and idx != len(tokens) - 1:
                    closes_at_end = False
                    break
        if not closes_at_end or depth != 0:
            break
        tokens = tokens[1:-1]
    return tokens


def _sql_column_ref(tokens: list[tuple[str, str]]) -> str | None:
    tokens = _strip_outer_parens(tokens)
    if not tokens:
        return None
    parts: list[str] = []
    for idx, tok in enumerate(tokens):
        if idx % 2 == 0:
            if not _is_ident_token(tok):
                return None
            parts.append(tok[1])
        elif tok != ("PUNCT", "."):
            return None
    if len(tokens) % 2 == 0:
        return None
    return parts[-1] if parts else None


def _fold(name: str) -> str:
    return sqlite_fold_identifier(name)


def _column_ref_matches(tokens: list[tuple[str, str]], expected: str) -> bool:
    ref = _sql_column_ref(tokens)
    return ref is not None and _fold(ref) == _fold(expected)


def _is_numeric_two(tokens: list[tuple[str, str]]) -> bool:
    """Prove the token is exactly the decimal integer literal ``2``.

    No float conversion, epsilon or Decimal numeric comparison is allowed:
    SQL literal typing/precision matters, and ``float("2.0000000000000001")``
    would collapse distinct literals to 2.0.  Only the raw ASCII spelling "2"
    (optionally wrapped in parentheses) is proven to be the fixed multiplier.
    """
    tokens = _strip_outer_parens(tokens)
    return len(tokens) == 1 and tokens[0] == ("NUMBER", "2")


def _is_multiply_by_two(tokens: list[tuple[str, str]]) -> bool:
    """Match `amount * 2` (either operand order, optional parens/qualifier)."""
    expr = _strip_outer_parens(tokens)
    depth = 0
    star_idx: int | None = None
    for idx, tok in enumerate(expr):
        if tok == ("PUNCT", "("):
            depth += 1
        elif tok == ("PUNCT", ")"):
            depth -= 1
        elif depth == 0 and tok == ("PUNCT", "*"):
            if star_idx is not None:
                return False
            star_idx = idx
    if star_idx is None:
        return False
    left = expr[:star_idx]
    right = expr[star_idx + 1 :]
    return (
        _column_ref_matches(left, "amount") and _is_numeric_two(right)
    ) or (
        _column_ref_matches(right, "amount") and _is_numeric_two(left)
    )


def _is_ident_token(tok: tuple[str, str]) -> bool:
    return tok[0] in _IDENT_TOKEN_KINDS


@dataclass(frozen=True)
class SQLColumnReference:
    parts: tuple[tuple[str, str], ...]
    column: tuple[str, str] | None
    qualifier_parts: tuple[tuple[str, str], ...] = ()
    is_wildcard: bool = False

    def to_json(self) -> dict[str, Any]:
        return {
            "qualifier": ".".join(t[1] for t in self.qualifier_parts) or None,
            "column": self.column[1] if self.column is not None else None,
            "parts": [t[1] for t in self.parts],
            "is_wildcard": self.is_wildcard,
        }


@dataclass
class QueryShape:
    status: str  # OK | UNSUPPORTED | DISALLOWED
    projection_items: list[dict[str, Any]]
    source_relation_path: list[tuple[str, str]] | None
    source_alias: tuple[str, str] | None
    visible_qualifiers: list[tuple[str, str]]
    select_modifiers: list[str]
    trailing_clauses: list[str]
    consumed_all_tokens: bool
    findings: list[str]
    unsupported_reason: str | None = None
    raw_tokens: list[tuple[str, str]] = field(default_factory=list)

    def to_json(self) -> dict[str, Any]:
        return {
            "status": self.status,
            "findings": list(self.findings),
            "unsupported_reason": self.unsupported_reason,
            "projection_items": [_serialize_projection_item(it) for it in self.projection_items],
            "source_relation_path": (
                [t[1] for t in self.source_relation_path]
                if self.source_relation_path is not None
                else None
            ),
            "source_alias": self.source_alias[1] if self.source_alias is not None else None,
            "visible_qualifiers": [t[1] for t in self.visible_qualifiers],
            "select_modifiers": list(self.select_modifiers),
            "trailing_clauses": list(self.trailing_clauses),
            "consumed_all_tokens": self.consumed_all_tokens,
        }


def _parse_identifier_path(
    tokens: list[tuple[str, str]]
) -> tuple[tuple[str, str], ...] | None:
    if not tokens or not _is_ident_token(tokens[0]):
        return None
    parts: list[tuple[str, str]] = [tokens[0]]
    idx = 1
    while idx < len(tokens):
        if tokens[idx] != ("PUNCT", "."):
            return None
        if idx + 1 >= len(tokens) or not _is_ident_token(tokens[idx + 1]):
            return None
        parts.append(tokens[idx + 1])
        idx += 2
    return tuple(parts)


def _parse_column_reference(tokens: list[tuple[str, str]]) -> SQLColumnReference | None:
    stripped = _strip_outer_parens(tokens)
    parts = _parse_identifier_path(stripped)
    if parts is None or len(parts) < 1:
        return None
    return SQLColumnReference(
        parts=parts,
        column=parts[-1],
        qualifier_parts=parts[:-1],
        is_wildcard=False,
    )


def _parse_wildcard_reference(tokens: list[tuple[str, str]]) -> SQLColumnReference | None:
    if tokens == [("PUNCT", "*")]:
        return SQLColumnReference(parts=(), column=None, qualifier_parts=(), is_wildcard=True)
    if (
        len(tokens) >= 3
        and tokens[-1] == ("PUNCT", "*")
        and tokens[-2] == ("PUNCT", ".")
    ):
        qualifier = _parse_identifier_path(tokens[:-2])
        if qualifier is None:
            return None
        return SQLColumnReference(
            parts=qualifier,
            column=None,
            qualifier_parts=qualifier,
            is_wildcard=True,
        )
    return None


def _parse_double_expression(
    tokens: list[tuple[str, str]]
) -> SQLColumnReference | None:
    """Return the referenced column for `col * 2` / `2 * col` (optional parens)."""
    expr = _strip_outer_parens(tokens)
    if not expr:
        return None
    depth = 0
    star_idx: int | None = None
    for idx, tok in enumerate(expr):
        if tok == ("PUNCT", "("):
            depth += 1
        elif tok == ("PUNCT", ")"):
            depth -= 1
            if depth < 0:
                return None
        elif depth == 0 and tok == ("PUNCT", "*"):
            if star_idx is not None:
                return None
            star_idx = idx
    if star_idx is None or depth != 0:
        return None
    left = expr[:star_idx]
    right = expr[star_idx + 1 :]
    left_ref = _parse_column_reference(left)
    right_ref = _parse_column_reference(right)
    if left_ref is not None and _is_numeric_two(right):
        return left_ref
    if right_ref is not None and _is_numeric_two(left):
        return right_ref
    return None


def _collect_qualifier_references(
    tokens: list[tuple[str, str]]
) -> list[SQLColumnReference]:
    refs: list[SQLColumnReference] = []
    idx = 0
    n = len(tokens)
    while idx < n:
        if not _is_ident_token(tokens[idx]):
            idx += 1
            continue
        chain: list[tuple[str, str]] = [tokens[idx]]
        j = idx + 1
        while j + 1 < n and tokens[j] == ("PUNCT", ".") and _is_ident_token(tokens[j + 1]):
            chain.append(tokens[j + 1])
            j += 2
        if len(chain) >= 2:
            refs.append(
                SQLColumnReference(
                    parts=tuple(chain),
                    column=chain[-1],
                    qualifier_parts=tuple(chain[:-1]),
                )
            )
        idx = j
    return refs


def _parse_simple_expression(
    tokens: list[tuple[str, str]]
) -> tuple[str, SQLColumnReference | None, list[SQLColumnReference]]:
    ref = _parse_column_reference(tokens)
    if ref is not None:
        return "column", ref, [ref]
    dbl = _parse_double_expression(tokens)
    if dbl is not None:
        return "double_column", dbl, [dbl]
    return "other", None, _collect_qualifier_references(tokens)


def _parse_projection_item(item: list[tuple[str, str]]) -> dict[str, Any]:
    raw = "".join(text for _, text in item)
    wildcard_ref = _parse_wildcard_reference(item)
    if wildcard_ref is not None:
        qualifier_text = (
            ".".join(t[1] for t in wildcard_ref.qualifier_parts)
            if wildcard_ref.qualifier_parts
            else None
        )
        return {
            "kind": "wildcard",
            "alias": None,
            "alias_token": None,
            "qualifier": qualifier_text,
            "expr": [],
            "output_name": None,
            "raw": raw,
            "expression_kind": "wildcard",
            "references": [wildcard_ref],
            "wildcard_reference": wildcard_ref,
        }
    depth = 0
    as_idx: int | None = None
    for idx, tok in enumerate(item):
        if tok == ("PUNCT", "("):
            depth += 1
        elif tok == ("PUNCT", ")"):
            depth -= 1
        elif depth == 0 and tok[0] == "WORD" and tok[1].upper() == "AS":
            as_idx = idx
    if as_idx is not None:
        alias_tokens = item[as_idx + 1 :]
        if len(alias_tokens) != 1 or not _is_ident_token(alias_tokens[0]):
            return {"kind": "malformed", "alias": None, "alias_token": None, "raw": raw,
                    "expr": item, "output_name": None, "expression_kind": "malformed",
                    "references": _collect_qualifier_references(item)}
        expr = item[:as_idx]
        if not expr:
            return {"kind": "malformed", "alias": None, "alias_token": None, "raw": raw,
                    "expr": item, "output_name": None, "expression_kind": "malformed",
                    "references": _collect_qualifier_references(item)}
        alias_tok = alias_tokens[0]
        alias = alias_tok[1]
        ekind, ref, refs = _parse_simple_expression(expr)
        return {
            "kind": "aliased",
            "alias": alias,
            "alias_token": alias_tok,
            "expr": expr,
            "output_name": alias,
            "raw": raw,
            "expression_kind": ekind,
            "references": refs,
            "column_reference": ref,
        }
    ref = _parse_column_reference(item)
    if ref is not None:
        return {
            "kind": "column",
            "alias": None,
            "alias_token": None,
            "expr": item,
            "output_name": ref.column[1] if ref.column is not None else None,
            "raw": raw,
            "expression_kind": "column",
            "references": [ref],
            "column_reference": ref,
        }
    ekind, ref2, refs = _parse_simple_expression(item)
    return {
        "kind": "expression",
        "alias": None,
        "alias_token": None,
        "expr": item,
        "output_name": None,
        "raw": raw,
        "expression_kind": ekind,
        "references": refs,
        "column_reference": ref2,
    }


def _serialize_projection_item(it: dict[str, Any]) -> dict[str, Any]:
    expr = it.get("expr") or []
    refs = it.get("references") or []
    return {
        "kind": it.get("kind"),
        "alias": it.get("alias"),
        "output_name": it.get("output_name"),
        "qualifier": it.get("qualifier"),
        "expr": "".join(text for _, text in expr),
        "raw": it.get("raw"),
        "expression_kind": it.get("expression_kind"),
        "references": [r.to_json() if isinstance(r, SQLColumnReference) else r for r in refs],
    }


_CLAUSE_KEYWORDS = frozenset(
    {
        "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET", "FETCH",
        "UNION", "INTERSECT", "EXCEPT", "QUALIFY", "WINDOW", "FOR",
        "JOIN", "LEFT", "RIGHT", "FULL", "INNER", "OUTER", "CROSS", "NATURAL",
    }
)
_FROM_BARE_ALIAS_STOPWORDS = _CLAUSE_KEYWORDS | frozenset({"ON", "USING", "AS"})


def parse_query_shape(
    sql: str, target: str | None = None
) -> QueryShape:
    """Parse the complete SQL statement for the fixed single-relation probes.

    The parser consumes every token, requires a top-level SELECT, one simple
    external relation source named by a path, and rejects any trailing clause
    that could change row multiplicity, filtering or binding.  Lexical or
    unsupported constructs are reported as UNSUPPORTED (uncertain, never a
    silent pass); recognizable contract violations are DISALLOWED.  ``target``
    selects the finite lexical policy; formal dialect runs always pass it.
    """
    policy = dialect_lexical_policy(target)
    lex = _lex_sql(sql, policy)
    if lex.fatal:
        fatal_findings = list(dict.fromkeys(list(lex.findings) + ["sql_lex_failed"]))
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], [], [], False,
            fatal_findings,
            lex.unsupported_reason or "unterminated_token_or_identifier",
        )
    if lex.unsupported_reason is not None:
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], [], [], False,
            list(lex.findings), lex.unsupported_reason, list(lex.tokens),
        )
    tokens = lex.tokens
    if not tokens:
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], [], [], False,
            ["sql_empty"], "empty_sql",
        )
    # Global parenthesis balance and nested top-level statement checks.
    depth = 0
    for tok in tokens:
        if tok == ("PUNCT", "("):
            depth += 1
        elif tok == ("PUNCT", ")"):
            depth -= 1
            if depth < 0:
                return QueryShape(
                    "UNSUPPORTED", [], None, None, [], [], [], False,
                    ["sql_unbalanced_parens"], "unbalanced_parens", tokens,
                )
    if depth != 0:
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], [], [], False,
            ["sql_unbalanced_parens"], "unbalanced_parens", tokens,
        )

    if not _is_kw(tokens[0], "SELECT"):
        if _is_kw(tokens[0], "WITH"):
            return QueryShape(
                "UNSUPPORTED", [], None, None, [], [], [], False,
                ["sql_cte_not_supported"], "cte_not_supported", tokens,
            )
        return QueryShape(
            "DISALLOWED", [], None, None, [], [], [], False,
            ["sql_top_level_statement_not_select"], "not_select", tokens,
        )

    idx = 1
    select_modifiers: list[str] = []
    findings: list[str] = []
    while idx < len(tokens) and tokens[idx][0] == "WORD" and tokens[idx][1].upper() in (
        "DISTINCT", "ALL", "TOP", "UNIQUE",
    ):
        mod = tokens[idx][1].upper()
        select_modifiers.append(mod)
        if mod != "ALL":
            return QueryShape(
                "DISALLOWED", [], None, None, [], select_modifiers, [], False,
                [f"sql_forbidden_select_modifier:{mod}"], None, tokens,
            )
        idx += 1

    items_tokens: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    item_depth = 0
    from_idx: int | None = None
    clause_before_from: str | None = None
    while idx < len(tokens):
        tok = tokens[idx]
        if tok == ("PUNCT", "("):
            item_depth += 1
            cur.append(tok)
        elif tok == ("PUNCT", ")"):
            if item_depth == 0:
                return QueryShape(
                    "UNSUPPORTED", [], None, None, [], select_modifiers, [], False,
                    ["sql_unbalanced_projection_parens"], "unbalanced_parens", tokens,
                )
            item_depth -= 1
            cur.append(tok)
        elif item_depth == 0 and tok == ("PUNCT", ","):
            if not cur:
                return QueryShape(
                    "UNSUPPORTED", [], None, None, [], select_modifiers, [], False,
                    ["sql_empty_projection_item"], "empty_projection_item", tokens,
                )
            items_tokens.append(cur)
            cur = []
        elif item_depth == 0 and _is_kw(tok, "FROM"):
            if cur:
                items_tokens.append(cur)
                cur = []
            from_idx = idx
            break
        elif item_depth == 0 and (
            tok == ("PUNCT", ";")
            or (tok[0] == "WORD" and tok[1].upper() in _CLAUSE_KEYWORDS)
        ):
            if cur:
                items_tokens.append(cur)
                cur = []
            if tok == ("PUNCT", ";"):
                clause_before_from = "SEMICOLON"
            else:
                clause_before_from = tok[1].upper()
            break
        else:
            cur.append(tok)
        idx += 1
    if item_depth != 0:
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], select_modifiers, [], False,
            ["sql_unbalanced_projection_parens"], "unbalanced_parens", tokens,
        )
    if from_idx is None and clause_before_from is None:
        if cur:
            items_tokens.append(cur)
            cur = []
    if not items_tokens or any(not item for item in items_tokens):
        return QueryShape(
            "UNSUPPORTED", [], None, None, [], select_modifiers, [], False,
            ["sql_empty_projection_item"], "empty_projection_item", tokens,
        )
    parsed_items = [_parse_projection_item(item) for item in items_tokens]
    for item in parsed_items:
        if item["kind"] == "malformed":
            return QueryShape(
                "DISALLOWED", parsed_items, None, None, [], select_modifiers, [], False,
                ["sql_malformed_projection_item"], None, tokens,
            )
        expr_text = " ".join(t[1].upper() for t in (item.get("expr") or []) if t[0] == "WORD")
        if "SELECT" in expr_text.split():
            return QueryShape(
                "UNSUPPORTED", parsed_items, None, None, [], select_modifiers, [], False,
                ["sql_subquery_in_projection"], "subquery_in_projection", tokens,
            )

    if from_idx is None:
        reason = "missing_from_clause"
        fnd = ["sql_missing_from_clause"]
        if clause_before_from and clause_before_from not in ("SEMICOLON",):
            fnd.append(f"sql_trailing_clause:{clause_before_from}")
        return QueryShape(
            "DISALLOWED", parsed_items, None, None, [], select_modifiers, [], False,
            fnd, reason, tokens,
        )

    idx = from_idx + 1
    if idx < len(tokens) and tokens[idx] == ("PUNCT", "("):
        return QueryShape(
            "DISALLOWED", parsed_items, None, None, [], select_modifiers, [], False,
            ["sql_source_subquery_or_join"], None, tokens,
        )
    if idx >= len(tokens) or not _is_ident_token(tokens[idx]):
        return QueryShape(
            "UNSUPPORTED", parsed_items, None, None, [], select_modifiers, [], False,
            ["sql_unsupported_from_clause"], "unsupported_from_clause", tokens,
        )
    path: list[tuple[str, str]] = [tokens[idx]]
    idx += 1
    while (
        idx + 1 < len(tokens)
        and tokens[idx] == ("PUNCT", ".")
        and _is_ident_token(tokens[idx + 1])
    ):
        path.append(tokens[idx + 1])
        idx += 2
    if idx < len(tokens) and tokens[idx] == ("PUNCT", "."):
        return QueryShape(
            "UNSUPPORTED", parsed_items, path, None, [], select_modifiers, [], False,
            ["sql_dangling_qualifier"], "dangling_qualifier", tokens,
        )
    alias: tuple[str, str] | None = None
    if idx < len(tokens) and _is_kw(tokens[idx], "AS"):
        idx += 1
        if idx >= len(tokens) or not _is_ident_token(tokens[idx]):
            return QueryShape(
                "UNSUPPORTED", parsed_items, path, None, [], select_modifiers, [], False,
                ["sql_invalid_source_alias"], "invalid_source_alias", tokens,
            )
        alias = tokens[idx]
        idx += 1
    elif idx < len(tokens) and _is_ident_token(tokens[idx]):
        nxt = tokens[idx]
        if not (nxt[0] == "WORD" and nxt[1].upper() in _FROM_BARE_ALIAS_STOPWORDS):
            alias = nxt
            idx += 1
    visible = [alias] if alias is not None else [path[-1]]

    # Consume the remaining tokens after the single relation source.
    trailing_clauses: list[str] = []
    consumed_all = False
    if idx == len(tokens):
        consumed_all = True
    elif idx == len(tokens) - 1 and tokens[idx] == ("PUNCT", ";"):
        consumed_all = True
    else:
        rest = tokens[idx:]
        trailing_clauses = [t[1] for t in rest]
        first = rest[0]
        if first == ("PUNCT", ","):
            findings.append("sql_multiple_source_relations:comma")
        elif first == ("PUNCT", ";"):
            findings.append("sql_multiple_statements")
        elif first[0] == "WORD":
            word = first[1].upper()
            if word in ("JOIN", "LEFT", "RIGHT", "FULL", "INNER", "OUTER", "CROSS", "NATURAL"):
                findings.append(f"sql_join_clause:{word}")
            elif word in ("UNION", "INTERSECT", "EXCEPT"):
                findings.append(f"sql_set_operation:{word}")
            elif word in _CLAUSE_KEYWORDS:
                findings.append(f"sql_trailing_clause:{word}")
            else:
                findings.append("sql_unconsumed_trailing_tokens")
        else:
            findings.append("sql_unconsumed_trailing_tokens")
    status = "OK" if not findings else "DISALLOWED"
    return QueryShape(
        status,
        parsed_items,
        path,
        alias,
        visible,
        select_modifiers,
        trailing_clauses,
        consumed_all,
        findings,
        None,
        tokens,
    )


def _identifier_quote_style(tok: tuple[str, str]) -> str | None:
    return _QUOTE_STYLE_BY_TOKEN_KIND.get(tok[0])


def _effective_identifier(
    tok: tuple[str, str], policy: DialectLexicalPolicy | None
) -> str:
    """Effective name of a token before target comparison.

    Unquoted words are ASCII-folded (lower-case, the existing finite contract
    normalization); quoted identifiers preserve their decoded spelling.  The
    PostgreSQL policy compares these effective names exactly.
    """
    if tok[0] == "WORD":
        return _fold(tok[1])
    return tok[1]


def _token_matches_expected_ident(
    tok: tuple[str, str], expected: str, policy: DialectLexicalPolicy | None = None
) -> bool:
    """Compare one SQL identifier token with an expected lower-case name."""
    if policy is not None and policy.binding_mode == "postgres_effective":
        return _effective_identifier(tok, policy) == expected
    if tok[0] == "WORD":
        return _fold(tok[1]) == _fold(expected)
    return tok[1] == expected


def _qualifier_binding_status(
    ref_tok: tuple[str, str],
    vis: tuple[str, str],
    policy: DialectLexicalPolicy | None,
) -> str:
    """Return match | mismatch | uncertain for one qualifier comparison."""
    mode = policy.binding_mode if policy is not None else "legacy_effective"
    if mode in ("postgres_effective", "legacy_effective"):
        return (
            "match"
            if _effective_identifier(ref_tok, policy) == _effective_identifier(vis, policy)
            else "mismatch"
        )
    if mode == "sqlite_fold":
        return "match" if _fold(ref_tok[1]) == _fold(vis[1]) else "mismatch"
    # Conservative mode: only same-form comparisons are proven.  A mixed
    # quoted/unquoted pair differing only by case depends on target name
    # folding rules we intentionally do not generalize, so it is uncertain.
    ref_style = _identifier_quote_style(ref_tok)
    vis_style = _identifier_quote_style(vis)
    if ref_style is None and vis_style is None:
        return "match" if _fold(ref_tok[1]) == _fold(vis[1]) else "mismatch"
    if ref_style is not None and vis_style is not None:
        if ref_tok[1] != vis[1]:
            return "mismatch"
        return "match" if ref_style == vis_style else "uncertain"
    quoted, word = (ref_tok, vis) if ref_style is not None else (vis, ref_tok)
    if quoted[1] == word[1]:
        return "match"
    if _fold(quoted[1]) == _fold(word[1]):
        return "uncertain"
    return "mismatch"


def _token_matches_visible_qualifier(
    ref_qualifier: tuple[tuple[str, str], ...],
    visible: list[tuple[str, str]],
    policy: DialectLexicalPolicy | None = None,
) -> bool:
    if len(ref_qualifier) != 1:
        return False
    ref_tok = ref_qualifier[0]
    return any(
        _qualifier_binding_status(ref_tok, vis, policy) == "match" for vis in visible
    )


def _reference_column_matches(
    ref: SQLColumnReference,
    expected: str,
    policy: DialectLexicalPolicy | None = None,
) -> bool:
    return ref.column is not None and _token_matches_expected_ident(
        ref.column, expected, policy
    )


def analyze_sql_projection(sql: str, target: str | None = None) -> dict[str, Any]:
    """Lightweight, conservative projection analysis for the fixed probe shapes.

    Tokenizes comments/strings/quoted identifiers and isolates the top-level
    SELECT projection, its items, aliases and single FROM relation.  Returns
    status UNKNOWN whenever the shape cannot be determined reliably.  ``target``
    applies the same lexical comment policy as formal verification.
    """
    lex = _lex_sql(sql, dialect_lexical_policy(target))
    if lex.fatal or lex.unsupported_reason is not None:
        return {"status": "UNKNOWN", "reason": lex.unsupported_reason or "unterminated token"}
    tokens = lex.tokens
    depth = 0
    sel_idx: int | None = None
    for idx, tok in enumerate(tokens):
        if tok == ("PUNCT", "("):
            depth += 1
        elif tok == ("PUNCT", ")"):
            depth -= 1
            if depth < 0:
                return {"status": "UNKNOWN", "reason": "unbalanced parens"}
        elif depth == 0 and _is_kw(tok, "SELECT"):
            sel_idx = idx
            break
    if sel_idx is None:
        return {"status": "UNKNOWN", "reason": "no top-level SELECT"}
    i = sel_idx + 1
    if i < len(tokens) and _is_kw(tokens[i], "DISTINCT"):
        i += 1
        if i < len(tokens) and _is_kw(tokens[i], "ON"):
            i += 1
            if i >= len(tokens) or tokens[i] != ("PUNCT", "("):
                return {"status": "UNKNOWN", "reason": "bad DISTINCT ON"}
            balance = 0
            while i < len(tokens):
                if tokens[i] == ("PUNCT", "("):
                    balance += 1
                elif tokens[i] == ("PUNCT", ")"):
                    balance -= 1
                    if balance == 0:
                        i += 1
                        break
                i += 1
            else:
                return {"status": "UNKNOWN", "reason": "unclosed DISTINCT ON"}
    elif i < len(tokens) and _is_kw(tokens[i], "ALL"):
        i += 1
    items_tokens: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] = []
    depth = 0
    from_idx: int | None = None
    while i < len(tokens):
        tok = tokens[i]
        if tok == ("PUNCT", "("):
            depth += 1
            cur.append(tok)
        elif tok == ("PUNCT", ")"):
            if depth == 0:
                return {"status": "UNKNOWN", "reason": "unbalanced projection parens"}
            depth -= 1
            cur.append(tok)
        elif depth == 0 and (
            tok == ("PUNCT", ";")
            or (tok[0] == "WORD" and tok[1].upper() in _PROJECTION_TERMINATORS)
        ):
            if _is_kw(tok, "FROM"):
                from_idx = i
            break
        elif depth == 0 and tok == ("PUNCT", ","):
            items_tokens.append(cur)
            cur = []
        else:
            cur.append(tok)
        i += 1
    if depth != 0:
        return {"status": "UNKNOWN", "reason": "unbalanced projection parens"}
    if cur:
        items_tokens.append(cur)
    if not items_tokens or any(not item for item in items_tokens):
        return {"status": "UNKNOWN", "reason": "empty projection item"}
    parsed_items = [_parse_projection_item(item) for item in items_tokens]

    from_info: dict[str, Any] | None = None
    if from_idx is not None:
        j = from_idx + 1
        if j >= len(tokens) or not _is_ident_token(tokens[j]):
            return {"status": "UNKNOWN", "reason": "unsupported FROM clause"}
        parts = [tokens[j][1]]
        j += 1
        while (
            j + 1 < len(tokens)
            and tokens[j] == ("PUNCT", ".")
            and _is_ident_token(tokens[j + 1])
        ):
            parts.append(tokens[j + 1][1])
            j += 2
        alias: str | None = None
        if j < len(tokens) and _is_kw(tokens[j], "AS"):
            j += 1
            if j >= len(tokens) or not _is_ident_token(tokens[j]):
                return {"status": "UNKNOWN", "reason": "invalid FROM alias"}
            alias = tokens[j][1]
            j += 1
        elif j < len(tokens) and _is_ident_token(tokens[j]) and not (
            tokens[j][0] == "WORD" and tokens[j][1].upper() in _PROJECTION_TERMINATORS
        ):
            alias = tokens[j][1]
            j += 1
        multiple = False
        if j < len(tokens):
            if tokens[j] == ("PUNCT", ","):
                multiple = True
            elif tokens[j][0] == "WORD" and tokens[j][1].upper() in (
                "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "CROSS", "FULL",
            ):
                multiple = True
            elif not (tokens[j] == ("PUNCT", ";") or (tokens[j][0] == "WORD" and tokens[j][1].upper() in _PROJECTION_TERMINATORS)):
                return {"status": "UNKNOWN", "reason": "unsupported FROM continuation"}
        from_info = {
            "relation": parts[-1],
            "path": parts,
            "alias": alias if alias is not None else parts[-1],
            "multiple": multiple,
        }
    return {
        "status": "KNOWN",
        "items": parsed_items,
        "from": from_info,
        "projection_item_count": len(parsed_items),
        "has_output_wildcard": any(it["kind"] == "wildcard" for it in parsed_items),
    }


def analyze_sql_shape(sql: str, target: str | None = None) -> dict[str, Any]:
    """Backward-compatible projection wildcard summary used by self-tests."""
    proj = analyze_sql_projection(sql, target)
    if proj["status"] != "KNOWN":
        return {
            "status": "UNKNOWN",
            "has_output_wildcard": None,
            "reason": proj.get("reason", "unknown"),
        }
    items = proj["items"]
    flags = [it["kind"] == "wildcard" for it in items]
    return {
        "status": "KNOWN",
        "has_output_wildcard": any(flags),
        "projection_item_count": len(items),
        "wildcard_item_count": sum(1 for x in flags if x),
        "projection_items": [it["raw"] for it in items],
        "projection": {
            "items": [_serialize_projection_item(it) for it in items],
            "from": proj["from"],
        },
    }


def _alias_output_name(
    item: dict[str, Any], policy: DialectLexicalPolicy | None
) -> str | None:
    """Effective output name of an explicit alias for target-aware checks."""
    alias_tok = item.get("alias_token")
    if (
        policy is not None
        and policy.binding_mode == "postgres_effective"
        and isinstance(alias_tok, tuple)
        and _is_ident_token(alias_tok)
    ):
        return _effective_identifier(alias_tok, policy)
    return item.get("alias")


def _probe_alias_matches(
    item: dict[str, Any],
    expected: str,
    policy: DialectLexicalPolicy | None,
    *,
    exact_non_postgres: bool,
) -> bool:
    if policy is not None and policy.binding_mode == "postgres_effective":
        return _alias_output_name(item, policy) == expected
    if exact_non_postgres:
        return item.get("alias") == expected
    return _fold(item.get("alias") or "") == _fold(expected)


def _probe_item_matches_column(
    item: dict[str, Any],
    output_name: str,
    source_column: str,
    policy: DialectLexicalPolicy | None = None,
) -> bool:
    if item.get("expression_kind") != "column":
        return False
    ref = item.get("column_reference")
    if not isinstance(ref, SQLColumnReference) or not _reference_column_matches(
        ref, source_column, policy
    ):
        return False
    if item["kind"] == "column":
        return ref.column is not None and _token_matches_expected_ident(
            ref.column, output_name, policy
        )
    if item["kind"] == "aliased":
        return _probe_alias_matches(
            item, output_name, policy, exact_non_postgres=False
        )
    return False


def _amount_numeric_literal_findings(item: dict[str, Any]) -> list[str]:
    out: list[str] = []
    for tok in item.get("expr") or []:
        kind, text = tok[0], tok[1]
        if kind == "NUMBER" and text != "2":
            out.append(f"probe_amount_numeric_literal_not_proven:{text}")
        elif kind == "STRING":
            out.append(f"probe_amount_string_literal_not_number:{text[:40]}")
    return out


def _probe_qualifier_findings(
    shape: QueryShape,
    findings: list[str],
    uncertain_findings: list[str],
    policy: DialectLexicalPolicy | None,
) -> None:
    visible = shape.visible_qualifiers
    for item in shape.projection_items:
        for ref in item.get("references") or []:
            if not isinstance(ref, SQLColumnReference):
                continue
            if not ref.qualifier_parts:
                continue
            if len(ref.qualifier_parts) == 1:
                states = [
                    _qualifier_binding_status(ref.qualifier_parts[0], vis, policy)
                    for vis in visible
                ]
            else:
                states = []
            qualifier = ".".join(t[1] for t in ref.qualifier_parts)
            kind = "wildcard" if ref.is_wildcard else "column"
            if "match" in states:
                continue
            if "uncertain" in states:
                uncertain_findings.append(f"probe_ambiguous_{kind}_qualifier:{qualifier}")
            else:
                findings.append(f"probe_unbound_{kind}_qualifier:{qualifier}")


def _quote_style_findings(
    shape: QueryShape, policy: DialectLexicalPolicy
) -> tuple[list[str], list[str]]:
    hard: list[str] = []
    uncertain: list[str] = []
    label = policy.target or "default"
    for tok in shape.raw_tokens:
        style = _identifier_quote_style(tok)
        if style is None:
            continue
        if style in policy.allowed_quotes:
            continue
        if style in policy.ambiguous_quotes:
            uncertain.append(f"identifier_quote_style_uncertain:{style}@{label}")
        else:
            hard.append(f"unsupported_identifier_quote_style:{style}@{label}")
    return list(dict.fromkeys(hard)), list(dict.fromkeys(uncertain))


def verify_dialect_probe_shape(
    sql: str, probe: str, target: str | None = None
) -> dict[str, Any]:
    """Verify the complete fixed query contract of one dialect probe.

    The validator parses the entire statement under the finite lexical policy
    for ``target``: executable comments and ambiguous line comments are
    rejected as UNSUPPORTED, quote styles are checked against the target,
    identifiers use target-specific effective-name binding (PostgreSQL quoted
    identifiers preserve spelling while unquoted names fold to lower-case),
    only the raw integer literal 2 proves the double multiplier, relation path,
    alias visibility, every column/qualifier reference, full token consumption,
    and forbidden clauses/modifiers are all checked.  The fixed expected source
    is the single external relation `t`.  Probe A accepts the historical
    `*, amount * 2 AS amount` wildcard projection or the repaired explicit
    `id, amount * 2 AS amount, dept` projection.  Probe B requires exactly the
    two ordered aliases `x <- id`, `X <- amount` with case-preserved output
    names.
    """
    policy = dialect_lexical_policy(target)
    shape = parse_query_shape(sql, target)
    if shape.status == "UNSUPPORTED":
        return {
            "status": "STRUCTURE_UNCERTAIN",
            "findings": ["structure_uncertain:" + str(shape.unsupported_reason)]
            + list(shape.findings),
            "projection": None,
            "query_shape": shape.to_json(),
        }
    if shape.status == "DISALLOWED":
        return {
            "status": "STRUCTURE_MISMATCH",
            "findings": list(shape.findings),
            "projection": {
                "items": [_serialize_projection_item(it) for it in shape.projection_items],
                "from": None,
            },
            "query_shape": shape.to_json(),
        }
    findings: list[str] = []
    uncertain_findings: list[str] = []
    quote_hard, quote_uncertain = _quote_style_findings(shape, policy)
    findings.extend(quote_hard)
    uncertain_findings.extend(quote_uncertain)
    if shape.source_relation_path is None:
        findings.append("probe_source_relation_missing")
    else:
        path = shape.source_relation_path
        actual_path = ".".join(t[1] for t in path)
        if len(path) != 1 or not _token_matches_expected_ident(path[0], "t", policy):
            findings.append(
                f"probe_source_relation_mismatch:expected=t,got={actual_path}"
            )
    _probe_qualifier_findings(shape, findings, uncertain_findings, policy)
    items = shape.projection_items
    serialized = [_serialize_projection_item(it) for it in items]
    if probe == "A":
        wildcards = [it for it in items if it["kind"] == "wildcard"]
        if wildcards:
            if len(wildcards) != 1 or len(items) != 2:
                findings.append(
                    f"probe_projection_items:expected=2[wildcard,amount],got={len(items)}"
                )
            if items[0]["kind"] != "wildcard":
                findings.append("probe_wildcard_not_first")
            if len(items) >= 2:
                second = items[1]
                if second["kind"] != "aliased":
                    findings.append("probe_missing_computed_amount_item")
                else:
                    if not _probe_alias_matches(
                        second, "amount", policy, exact_non_postgres=False
                    ):
                        findings.append(
                            f"probe_amount_alias_mismatch:got={second.get('alias')}"
                        )
                    ref = second.get("column_reference")
                    if (
                        second.get("expression_kind") != "double_column"
                        or not isinstance(ref, SQLColumnReference)
                        or not _reference_column_matches(ref, "amount", policy)
                    ):
                        findings.append("probe_amount_expression_not_double")
                        findings.extend(_amount_numeric_literal_findings(second))
        else:
            if len(items) != 3:
                findings.append(
                    f"probe_projection_items:expected=3[id,amount,dept],got={len(items)}"
                )
            else:
                if not _probe_item_matches_column(items[0], "id", "id", policy):
                    findings.append("probe_item0_not_id")
                second = items[1]
                if second["kind"] != "aliased":
                    findings.append("probe_missing_computed_amount_item")
                else:
                    if not _probe_alias_matches(
                        second, "amount", policy, exact_non_postgres=False
                    ):
                        findings.append(
                            f"probe_amount_alias_mismatch:got={second.get('alias')}"
                        )
                    ref = second.get("column_reference")
                    if (
                        second.get("expression_kind") != "double_column"
                        or not isinstance(ref, SQLColumnReference)
                        or not _reference_column_matches(ref, "amount", policy)
                    ):
                        findings.append("probe_amount_expression_not_double")
                        findings.extend(_amount_numeric_literal_findings(second))
                if not _probe_item_matches_column(items[2], "dept", "dept", policy):
                    findings.append("probe_item2_not_dept")
    elif probe == "B":
        if len(items) != 2:
            findings.append(f"probe_projection_items:expected=2,got={len(items)}")
        if any(it["kind"] == "wildcard" for it in items):
            findings.append("probe_unexpected_wildcard")
        expected = [("x", "id"), ("X", "amount")]
        for idx, (exp_alias, exp_col) in enumerate(expected):
            if idx >= len(items):
                continue
            item = items[idx]
            if item["kind"] != "aliased":
                findings.append(f"probe_item{idx}_not_aliased")
                continue
            if not _probe_alias_matches(
                item, exp_alias, policy, exact_non_postgres=True
            ):
                findings.append(
                    f"probe_item{idx}_alias_mismatch:expected={exp_alias},"
                    f"got={item.get('alias')}"
                )
            ref = item.get("column_reference")
            if (
                item.get("expression_kind") != "column"
                or not isinstance(ref, SQLColumnReference)
                or not _reference_column_matches(ref, exp_col, policy)
            ):
                findings.append(
                    f"probe_item{idx}_source_mismatch:expected={exp_col}"
                )
    else:
        return {
            "status": "STRUCTURE_UNCERTAIN",
            "findings": [f"unknown probe {probe!r}"],
            "projection": None,
            "query_shape": shape.to_json(),
        }
    from_info = None
    if shape.source_relation_path is not None:
        path = shape.source_relation_path
        from_info = {
            "relation": path[-1][1],
            "path": [t[1] for t in path],
            "alias": (
                shape.source_alias[1] if shape.source_alias is not None else path[-1][1]
            ),
            "visible_qualifiers": [t[1] for t in shape.visible_qualifiers],
            "multiple": False,
        }
    findings = list(dict.fromkeys(findings))
    uncertain_findings = list(dict.fromkeys(uncertain_findings))
    if findings:
        status = "STRUCTURE_MISMATCH"
        all_findings = list(dict.fromkeys(findings + uncertain_findings))
    elif uncertain_findings:
        status = "STRUCTURE_UNCERTAIN"
        all_findings = uncertain_findings
    else:
        status = "STRUCTURE_VERIFIED"
        all_findings = []
    return {
        "status": status,
        "findings": all_findings,
        "projection": {"items": serialized, "from": from_info},
        "query_shape": shape.to_json(),
    }


def verify_sqlite_dialect_engine(
    probe: str, columns: list[str], rows: list[tuple[Any, ...]]
) -> dict[str, Any]:
    """Validate real SQLite execution evidence for one dialect probe."""
    findings: list[str] = []
    if len(rows) != len(DATA_D0):
        findings.append(f"engine_row_count_mismatch:expected={len(DATA_D0)},got={len(rows)}")
    if probe == "A":
        logical = expected_mid_tuples(DATA_D0, "T01")
        orig = [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")]
        legacy = [
            (row[0], row[1], row[2], exp_row[1])
            for row, exp_row in zip(orig, logical)
        ]
        if list(columns) == ["id", "amount", "dept"]:
            binding = "CLEAN"
            conflict = False
            recorded_by = None
            if not rows_equal(logical, rows, False):
                findings.append("engine_values_mismatch:expected=derived_amount")
                status = "VALUE_MISMATCH"
            else:
                status = "OK" if not findings else "VALUE_MISMATCH"
        elif list(columns) == ["id", "amount", "dept", "amount"]:
            binding = "LEGACY_AMOUNT_SHADOW"
            conflict = True
            recorded_by = "B03"
            if rows_equal(legacy, rows, False):
                status = "OK" if not findings else "VALUE_MISMATCH"
            else:
                findings.append("engine_values_mismatch:expected=legacy_shadow_layout_values")
                status = "VALUE_MISMATCH"
        elif list(columns) == ["id", "amount", "dept", "_mp_expr_0"] or len(columns) == 4:
            binding = "UNEXPECTED"
            conflict = True
            recorded_by = "UNKNOWN"
            findings.append("engine_unexpected_output_layout:" + ",".join(columns))
            status = "SHAPE_MISMATCH"
        else:
            binding = "UNEXPECTED"
            conflict = True
            recorded_by = "UNKNOWN"
            findings.append("engine_unexpected_output_layout:" + ",".join(columns))
            status = "SHAPE_MISMATCH"
        return {
            "status": status,
            "findings": findings,
            "engine_binding": binding,
            "engine_conflict": conflict,
            "conflict_recorded_by": recorded_by,
            "expected_columns": ["id", "amount", "dept"],
            "expected_rows": [list(r) for r in logical],
        }
    if probe == "B":
        expected_columns = ["x", "X"]
        expected_rows = [(1, 9), (2, 2), (3, 13), (4, 6)]
        if list(columns) != expected_columns:
            findings.append(
                f"engine_column_mismatch:expected={expected_columns},got={list(columns)}"
            )
            status = "SHAPE_MISMATCH"
        elif not rows_equal(expected_rows, rows, False):
            findings.append("engine_values_mismatch:expected=x_from_id_X_from_amount")
            status = "VALUE_MISMATCH"
        else:
            status = "OK"
        return {
            "status": status,
            "findings": findings,
            "engine_binding": "CLEAN_QUERY_OUTPUT",
            "engine_conflict": False,
            "conflict_recorded_by": "B04",
            "note": "probe B validates direct query projection; SQLite materialized "
            "case-collision remains recorded by B04",
        }
    return {
        "status": "SHAPE_MISMATCH",
        "findings": [f"unknown probe {probe!r}"],
        "engine_binding": "UNEXPECTED",
        "engine_conflict": False,
        "conflict_recorded_by": None,
    }


def run_dialects(compiler: Compiler) -> list[CaseResult]:
    results: list[CaseResult] = []
    for target in DIALECT_TARGETS:
        for key, source in DIALECT_SOURCES.items():
            case_id = f"DIALECT-{target}-{key}"
            outcome = compiler.compile(source, target)
            if outcome.timed_out:
                results.append(
                    make_result(
                        case_id, "dialect", Status.TIMEOUT, "INV-06",
                        detail=f"compile timeout on {target}",
                        notes={"target": target, "probe": key, "ordered": False,
                               "findings": ["compile_timeout"], "evidence": ["COMPILE_TIMEOUT"]},
                    )
                )
                continue
            if not outcome.ok:
                results.append(
                    make_result(
                        case_id, "dialect", Status.COMPILE_REJECTED, "INV-06",
                        detail=f"rc={outcome.rc} stderr={outcome.stderr[:300]}",
                        notes={"target": target, "probe": key, "ordered": False,
                               "findings": ["compile_rejected"],
                               "evidence": ["COMPILE_REJECTED"]},
                    )
                )
                continue
            sql = outcome.sql
            shape = analyze_sql_shape(sql, target)
            wild = shape.get("has_output_wildcard")
            probe_check = verify_dialect_probe_shape(sql, key, target)
            structure_status = probe_check["status"]
            structure_findings = list(probe_check["findings"])

            engine_executed = False
            engine_status = "NOT_EXECUTED"
            engine_error = ""
            engine_columns: list[str] = []
            engine_rows: list[list[Any]] = []
            engine_row_count_ok: bool | None = None
            engine_check: dict[str, Any] | None = None
            if target == "sql.sqlite":
                con = fresh_sqlite(DATA_D0)
                try:
                    engine_columns, rows = execute_query(con, sql)
                    engine_rows = [list(r) for r in rows]
                    engine_executed = True
                    engine_status = "ENGINE_EXECUTED"
                    engine_row_count_ok = len(rows) == len(DATA_D0)
                    engine_check = verify_sqlite_dialect_engine(key, engine_columns, rows)
                except sqlite3.Error as exc:
                    engine_status = "ENGINE_EXECUTION_ERROR"
                    engine_error = str(exc)
                finally:
                    con.close()

            evidence = ["COMPILE_SUCCESS", structure_status]
            if engine_executed:
                evidence.append("ENGINE_EXECUTED")
                if engine_check and engine_check.get("engine_conflict"):
                    evidence.append("ENGINE_CONFLICT_" + str(engine_check.get("engine_binding")))

            findings = list(structure_findings)
            engine_detail = ""
            if engine_check is not None:
                for finding in engine_check["findings"]:
                    if finding not in findings:
                        findings.append(finding)
                engine_detail = "; ".join(engine_check["findings"])
            if engine_status == "ENGINE_EXECUTION_ERROR":
                findings.append("engine_execution_error")
                status = Status.SQL_EXECUTION_ERROR
                detail = f"SQLite execution failed for {target}: {engine_error}"
            elif structure_status == "STRUCTURE_MISMATCH":
                status = Status.SHAPE_MISMATCH
                detail = f"unexpected SQL projection shape for {target}/{key}: {structure_findings}"
            elif structure_status == "STRUCTURE_UNCERTAIN":
                status = Status.OPEN_QUESTION
                detail = f"SQL projection shape could not be verified for {target}/{key}: {structure_findings}"
            elif target == "sql.sqlite" and engine_check is not None and engine_check["status"] != "OK":
                if engine_check["status"] == "SHAPE_MISMATCH":
                    status = Status.SHAPE_MISMATCH
                else:
                    status = Status.VALUE_MISMATCH
                detail = f"SQLite probe semantic check failed for {target}/{key}: {engine_detail}"
            elif target == "sql.sqlite" and engine_row_count_ok is False:
                findings.append("engine_row_count_mismatch")
                status = Status.VALUE_MISMATCH
                detail = (
                    f"SQLite execution returned {len(engine_rows)} rows, "
                    f"expected {len(DATA_D0)}"
                )
            else:
                status = Status.MATCH
                detail = f"compiled for {target}; structure {structure_status}"
            notes = {
                "target": target,
                "probe": key,
                "sql": sql,
                "compile_ok": True,
                "compile_status": "COMPILE_SUCCESS",
                "structure_status": structure_status,
                "structure_findings": structure_findings,
                "structure": shape,
                "probe_contract": probe_check.get("projection"),
                "has_output_wildcard": wild,
                "has_star_raw": "*" in sql,
                "has_lower_alias": bool(re.search(r"\bAS\s+[\"`]?x[\"`]?\b", sql)),
                "has_upper_alias": bool(re.search(r"\bAS\s+[\"`]?X[\"`]?\b", sql)),
                "quoted_identifiers": ('"' in sql) or ("`" in sql),
                "engine_status": engine_status,
                "engine_executed": engine_executed,
                "engine_columns": engine_columns,
                "engine_rows": engine_rows,
                "engine_error": engine_error,
                "engine_check": engine_check,
                "engine_binding": engine_check.get("engine_binding") if engine_check else None,
                "engine_conflict": engine_check.get("engine_conflict") if engine_check else None,
                "conflict_recorded_by": (
                    engine_check.get("conflict_recorded_by") if engine_check else None
                ),
                "engine_row_count_ok": engine_row_count_ok,
                "evidence": evidence,
                "ordered": False,
                "findings": findings,
            }
            results.append(
                make_result(
                    case_id,
                    "dialect",
                    status,
                    "INV-06",
                    detail=detail,
                    notes=notes,
                )
            )
    return results


# ---------------------------------------------------------------------------
# Checker / comparator negative self-tests
# ---------------------------------------------------------------------------


def expect_check_failure(fn, needle: str, label: str) -> None:
    try:
        fn()
    except CheckFailure as exc:
        require(
            needle in str(exc),
            f"[{label}] CheckFailure message {str(exc)!r} missing {needle!r}",
        )
        return
    raise CheckFailure(f"[{label}] invalid input was accepted")


def expect_relation_status(
    expected_names: list[str],
    expected_rows: list[tuple[Any, ...]],
    observed_names: list[str],
    observed_rows: list[tuple[Any, ...]],
    ordered: bool,
    expected_status: Status,
    label: str,
) -> None:
    status, _ = classify_relation(
        expected_names, expected_rows, observed_names, observed_rows, ordered
    )
    require(
        status is expected_status,
        f"[{label}] expected {expected_status.value}, got {status.value}",
    )


def expect_binding_rejected(
    names: list[str],
    rows: list[tuple[Any, ...]],
    requested: list[str],
    expected_tuples: list[tuple[Any, ...]],
    needle: str,
    label: str,
) -> None:
    assessment = assess_binding(names, rows, requested, expected_tuples)
    require(
        not assessment["identity_ok"] or assessment["unexpected_columns"],
        f"[{label}] invalid relation was accepted: {assessment}",
    )
    haystack = json.dumps(assessment, default=str)
    require(needle in haystack, f"[{label}] assessment {haystack} missing {needle!r}")


def run_self_tests() -> list[str]:
    passed: list[str] = []

    # 20.1 business value checks.
    expect_relation_status(["s"], [(60,)], ["s"], [(30,)], False, Status.VALUE_MISMATCH, "val-60-30")
    expect_relation_status(
        ["id", "amount"], [(1, 2), (2, 1)], ["id", "amount"], [(1, 1), (2, 2)],
        False, Status.VALUE_MISMATCH, "val-swapped-ids",
    )
    expect_relation_status(
        ["id", "amount"], [(1, 2), (2, 1)], ["id", "amount"], [(2, 1), (1, 2)],
        False, Status.MATCH, "val-unordered-reorder-ok",
    )
    expect_relation_status(
        ["amount"], [(None,)], ["amount"], [(0,)], False, Status.VALUE_MISMATCH, "val-null-0",
    )
    expect_relation_status(
        ["amount"], [(1,), (1,)], ["amount"], [(1,)], False, Status.VALUE_MISMATCH,
        "val-dup-count",
    )
    expect_relation_status(
        ["amount"], [(1,), (2,)], ["amount"], [(1,)], False, Status.VALUE_MISMATCH,
        "val-missing-row",
    )
    expect_relation_status(
        ["amount"], [(1,)], ["amount"], [(1,), (2,)], False, Status.VALUE_MISMATCH,
        "val-extra-row",
    )
    passed.append("business-value-negative")

    # 20.2 field structure checks.
    expect_relation_status(
        ["id", "amount"], [(1, 10)], ["id"], [(1,)], False, Status.SHAPE_MISMATCH,
        "shape-missing-column",
    )
    expect_relation_status(
        ["id", "amount"], [(1, 10)], ["id", "amount", "unexpected:column"],
        [(1, 10, 7)], False, Status.SHAPE_MISMATCH, "shape-unexpected-colon",
    )
    expect_relation_status(
        ["id", "dept"], [(1, "A")], ["dept", "id"], [("A", 1)], False,
        Status.SHAPE_MISMATCH, "shape-order",
    )
    expect_relation_status(
        ["id", "amount"], [(1, 10)], ["id", "amount", "_mp_expr_99"],
        [(1, 10, 3)], False, Status.SHAPE_MISMATCH, "shape-extra-helper",
    )
    require(not is_helper_shape("price:usd"), "price:usd must not be a helper shape")
    require(not is_helper_shape("unexpected:column"), "unexpected:column must not be a helper shape")
    require(not is_helper_shape("business:1"), "business:1 must not be a helper shape")
    require(not is_helper_shape("_mp_expr_x:1"), "_mp_expr_x:1 must not be a helper shape")
    require(is_helper_shape("_mp_expr_0:1"), "_mp_expr_0:1 is a helper shape")
    expect_binding_rejected(
        ["id", "amount", "amount:1"], [(1, 18)], ["id", "amount"], [(1, 18)],
        "shadow_suffix_columns", "bind-amount-shadow",
    )
    expect_binding_rejected(
        ["x", "X:1"], [(1, 1)], ["x", "X"], [(1, 9)], "shadow_suffix_columns", "bind-x-X",
    )
    expect_binding_rejected(
        ["id", "id"], [(1, 1)], ["id"], [(1,)], "duplicate_exact_columns", "bind-dup",
    )
    expect_binding_rejected(
        ["id"], [(1,)], ["id", "amount"], [(1, 9)], "missing_columns", "bind-missing",
    )
    expect_binding_rejected(
        ["id", "amount", "unexpected:column"], [(1, 9, 5)], ["id", "amount"], [(1, 9)],
        "unexpected_columns", "bind-unexpected",
    )
    # amount / amount:1 identity swap: requested `amount` binds stale value.
    expect_binding_rejected(
        ["id", "amount", "amount:1"], [(1, 9, 18)], ["id", "amount"], [(1, 18)],
        "values_ok", "bind-identity-swap",
    )
    passed.append("field-structure-negative")

    # 20.3 ordering and type checks.
    expect_relation_status(
        ["id", "amount"], [(1, 10), (2, 20)], ["id", "amount"], [(2, 20), (1, 10)],
        True, Status.VALUE_MISMATCH, "sort-ordered-swap",
    )
    expect_relation_status(
        ["id", "amount"], [(1, 10), (2, 20)], ["id", "amount"], [(2, 20), (1, 10)],
        False, Status.MATCH, "sort-unordered-reorder-ok",
    )
    require(not rows_equal([(True,)], [(1,)], False), "bool True must not equal int 1")
    require(not rows_equal([(1,)], [(1.0,)], False), "int 1 must not equal float 1.0")
    require(not rows_equal([(1,)], [("1",)], False), "int 1 must not equal str '1'")
    require(not rows_equal([(None,)], [(0,)], False), "NULL must not equal 0")
    require(rows_equal([(None,)], [(None,)], False), "NULL must equal NULL")
    passed.append("ordering-type-negative")

    # 20.4 baseline comparator checks (format v2, recomputed signatures,
    # static obligations).
    inv = {
        "T-MATRIX-1": "matrix",
        "T-MATRIX-2": "matrix",
        "MID-1": "mid",
    }
    obligations = {cid: OBLIGATION_REQUIRED for cid in inv}

    def baseline_doc(failures: list[dict[str, Any]]) -> dict[str, Any]:
        return {
            "format_version": BASELINE_FORMAT_VERSION,
            "baseline_revision": "test",
            "working_tree_state": "test",
            "sqlite_reference_version": "test",
            "inventory": {
                "total_cases": len(inv),
                "mid_cases": 1,
                "group_counts": {"matrix": 2, "mid": 1},
                "sha256": inventory_sha256(list(inv)),
            },
            "known_failures": failures,
        }

    def fail_res(cid: str, got: int = 30) -> CaseResult:
        return make_result(
            cid,
            inv.get(cid, "matrix"),
            Status.VALUE_MISMATCH,
            "INV-02",
            defect="B03",
            detail=f"expected row multiset [(60,)], got [({got},)]",
            expected={"columns": ["s"], "rows": [[60]]},
            observed={"columns": ["s"], "rows": [[got]]},
            notes={"ordered": False, "findings": ["VALUE_MISMATCH"]},
        )

    def failure_entry(cid: str, got: int = 30, kind: str = "VALUE_MISMATCH") -> dict[str, Any]:
        base = fail_res(cid, got)
        base.status = Status(kind)
        return {
            "case_id": cid,
            "defect": "B03",
            "contract": "INV-02",
            "failure_kind": kind,
            "summary": "synthetic",
            "failure_signature": compute_failure_signature(base),
        }

    def res(cid: str, status: Status) -> CaseResult:
        return make_result(
            cid, inv.get(cid, "matrix"), status, "INV-02",
            notes={"ordered": False, "findings": [], "ordered_relation": False},
        )

    doc = baseline_doc([failure_entry("T-MATRIX-1")])

    # clean known-failure match
    diff = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(diff["matched"] and diff["known_failure_count"] == 1, "baseline clean match failed")
    require(diff["classifications"]["T-MATRIX-1"] == "KNOWN_FAILURE", "clean classification wrong")
    require(diff["classifications"]["MID-1"] == "EXPECTED_MATCH", "clean mid classification wrong")

    # same case ID + same failure kind, worse value: must drift
    diff_worse = compare_baseline(
        [fail_res("T-MATRIX-1", -999999), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_worse["matched"], "same-kind value worsening must drift")
    require(
        diff_worse["classifications"]["T-MATRIX-1"] == "CHANGED_FAILURE",
        "worsened failure not classified CHANGED_FAILURE",
    )

    # observed tamper with stale pre-stored signature in notes must drift
    tampered = fail_res("T-MATRIX-1")
    stale_sig = compute_failure_signature(tampered)
    tampered.observed = {"columns": ["s"], "rows": [[-999999]]}
    tampered.detail = "expected row multiset [(60,)], got [(30,)]"  # stale detail
    tampered.notes["failure_signature"] = stale_sig
    diff_tamper = compare_baseline(
        [tampered, res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_tamper["matched"], "observed tamper with stale signature must drift")

    # expected tamper, contract tamper, defect tamper
    for field_name in ("expected", "contract", "defect"):
        t = fail_res("T-MATRIX-1")
        if field_name == "expected":
            t.expected = {"columns": ["s"], "rows": [[61]]}
        elif field_name == "contract":
            t.contract = "INV-03"
        else:
            t.defect = "B04"
        d = compare_baseline(
            [t, res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
            doc, inv, obligations,
        )
        require(not d["matched"], f"{field_name} tamper must drift")

    # new failure
    diff_new = compare_baseline(
        [fail_res("T-MATRIX-1"), fail_res("T-MATRIX-2"), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_new["matched"], "new failure must drift")
    require(diff_new["classifications"]["T-MATRIX-2"] == "NEW_FAILURE", "new failure not classified")

    # old failure passes unexpectedly
    diff_pass = compare_baseline(
        [res("T-MATRIX-1", Status.MATCH), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_pass["matched"], "unexpected pass must drift")
    require(diff_pass["classifications"]["T-MATRIX-1"] == "UNEXPECTED_PASS", "unexpected pass not classified")

    # swap one good/one bad keeps failure count but must drift
    diff_swap = compare_baseline(
        [res("T-MATRIX-1", Status.MATCH), fail_res("T-MATRIX-2"), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_swap["matched"], "swap must drift")
    require(diff_swap["classifications"]["T-MATRIX-1"] == "UNEXPECTED_PASS", "swap pass missing")
    require(diff_swap["classifications"]["T-MATRIX-2"] == "NEW_FAILURE", "swap new missing")

    # changed failure kind
    diff_kind = compare_baseline(
        [res("T-MATRIX-1", Status.SQL_EXECUTION_ERROR), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_kind["matched"], "changed kind must drift")
    require(diff_kind["classifications"]["T-MATRIX-1"] == "CHANGED_FAILURE", "changed failure kind not classified")

    # known failure degraded to NOT_RUN / OPEN_QUESTION must drift
    for deg in (Status.NOT_RUN, Status.OPEN_QUESTION):
        d_deg = compare_baseline(
            [res("T-MATRIX-1", deg), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
            doc, inv, obligations,
        )
        require(not d_deg["matched"], f"known failure {deg.value} must drift")

    # REQUIRED case degrading to NOT_RUN / OPEN_QUESTION / TIMEOUT must drift
    for deg in (Status.NOT_RUN, Status.OPEN_QUESTION, Status.TIMEOUT):
        d_req = compare_baseline(
            [fail_res("T-MATRIX-1"), res("T-MATRIX-2", deg), res("MID-1", Status.MATCH)],
            doc, inv, obligations,
        )
        require(not d_req["matched"], f"REQUIRED {deg.value} must drift")
        require(d_req["classifications"]["T-MATRIX-2"] == "NEW_FAILURE", "required degradation not NEW_FAILURE")

    # ADJUDICATION_PENDING: only executed OPEN_QUESTION allowed
    pending_obl = dict(obligations)
    pending_obl["MID-1"] = OBLIGATION_ADJUDICATION_PENDING
    pending_r = make_result(
        "MID-1", "mid", Status.OPEN_QUESTION, "INV-02",
        notes={"ordered": False, "findings": [], "project_checks_executed": True},
    )
    d_pending = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), pending_r],
        doc, inv, pending_obl,
    )
    require(d_pending["matched"], "executed pending OPEN_QUESTION must be allowed")
    pending_not_executed = make_result(
        "MID-1", "mid", Status.OPEN_QUESTION, "INV-02",
        notes={"ordered": False, "findings": [], "project_checks_executed": False},
    )
    d_pending_bad = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), pending_not_executed],
        doc, inv, pending_obl,
    )
    require(not d_pending_bad["matched"], "pending case without project checks must drift")

    # OPTIONAL_UPSTREAM: NOT_RUN allowed only when unavailable
    opt_obl = dict(obligations)
    opt_obl["MID-1"] = OBLIGATION_OPTIONAL_UPSTREAM
    opt_not_run = make_result(
        "MID-1", "mid", Status.NOT_RUN, "INV-02",
        notes={"ordered": False, "findings": [], "tool_status": "NOT_CONFIGURED"},
    )
    d_opt = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), opt_not_run],
        doc, inv, opt_obl, upstream_available=False,
    )
    require(d_opt["matched"], "optional upstream NOT_RUN when unavailable must be allowed")
    d_opt_avail = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), opt_not_run],
        doc, inv, opt_obl, upstream_available=True,
    )
    require(not d_opt_avail["matched"], "optional upstream NOT_RUN when tool available must drift")

    # missing case
    diff_missing = compare_baseline(
        [res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_missing["matched"], "missing case must drift")
    require(any("missing case IDs" in e for e in diff_missing["drift_errors"]), "missing case error not reported")

    # baseline references unknown case
    doc_unknown = baseline_doc([failure_entry("UNKNOWN-CASE")])
    diff_unknown = compare_baseline(
        [res("T-MATRIX-1", Status.MATCH), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc_unknown, inv, obligations,
    )
    require(not diff_unknown["matched"], "unknown baseline id must drift")
    require(
        any("baseline references unknown case" in e for e in diff_unknown["drift_errors"]),
        "unknown baseline id error not reported",
    )

    # duplicate result id
    diff_dup = compare_baseline(
        [res("T-MATRIX-1", Status.MATCH), res("T-MATRIX-1", Status.MATCH),
         res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_dup["matched"], "duplicate result id must drift")

    # duplicate baseline entry
    doc_dup = baseline_doc([failure_entry("T-MATRIX-1"), failure_entry("T-MATRIX-1")])
    diff_bdup = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc_dup, inv, obligations,
    )
    require(not diff_bdup["matched"], "duplicate baseline entry must drift")

    # inventory mismatch
    doc_inv = baseline_doc([failure_entry("T-MATRIX-1")])
    doc_inv["inventory"]["total_cases"] = 999
    diff_inv = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
        doc_inv, inv, obligations,
    )
    require(not diff_inv["matched"], "inventory mismatch must drift")

    # harness error must be flagged separately and never accepted
    diff_h = compare_baseline(
        [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.HARNESS_ERROR), res("MID-1", Status.MATCH)],
        doc, inv, obligations,
    )
    require(not diff_h["matched"] and diff_h["harness_failed"], "harness error not flagged")

    # baseline declaration errors: missing signature, illegal kind, unknown version
    bad_missing_sig = baseline_doc([failure_entry("T-MATRIX-1")])
    bad_missing_sig["known_failures"][0].pop("failure_signature")
    require(
        not compare_baseline(
            [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
            bad_missing_sig, inv, obligations,
        )["matched"],
        "baseline missing failure_signature must be rejected",
    )
    bad_kind = baseline_doc([failure_entry("T-MATRIX-1")])
    bad_kind["known_failures"][0]["failure_kind"] = "NOT_A_KIND"
    require(
        not compare_baseline(
            [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
            bad_kind, inv, obligations,
        )["matched"],
        "baseline illegal failure kind must be rejected",
    )
    bad_version = baseline_doc([failure_entry("T-MATRIX-1")])
    bad_version["format_version"] = 99
    require(
        not compare_baseline(
            [fail_res("T-MATRIX-1"), res("T-MATRIX-2", Status.MATCH), res("MID-1", Status.MATCH)],
            bad_version, inv, obligations,
        )["matched"],
        "unknown baseline format_version must be rejected",
    )
    passed.append("baseline-comparator-negative")

    # 20.4b SQLite identifier binding: ASCII fold + real engine resolution.
    con = sqlite3.connect(SQLITE_MEMORY)
    try:
        con.execute('CREATE TABLE z_unicode AS SELECT 7 AS "É", 9 AS "é"')
        names_u, rows_u = execute_query(con, "SELECT * FROM z_unicode")
        require(names_u == ["É", "é"], f"unexpected unicode columns {names_u}")
        require(
            sqlite_bind_index(names_u, "é") == 1,
            "ASCII-fold fallback must resolve lowercase é to index 1",
        )
        require(
            sqlite_engine_bind_index(con, "z_unicode", names_u, "é") == 1,
            "SQLite engine binding must resolve é to index 1",
        )
        _, actual_u = execute_query(con, 'SELECT "é" FROM z_unicode')
        require(actual_u == [(9,)], f"expected SQLite to return 9, got {actual_u}")

        con.execute("CREATE TABLE z_ci AS SELECT 1 AS x, 2 AS X")
        names_ci, _ = execute_query(con, "SELECT * FROM z_ci")
        require(names_ci == ["x", "X:1"], f"unexpected SQLite renamed columns {names_ci}")
        require(sqlite_bind_index(names_ci, "X") == 0, "x/X ASCII fold must bind first column")
        require(
            sqlite_engine_bind_index(con, "z_ci", names_ci, "X") == 0,
            "SQLite engine binding must bind x for requested X",
        )
        _, actual_ci = execute_query(con, 'SELECT "X" FROM z_ci')
        require(actual_ci == [(1,)], f"expected SQLite to return 1, got {actual_ci}")

        con.execute('CREATE TABLE z_special (id INTEGER, "price:usd" INTEGER, "a""b" INTEGER, "中文" INTEGER, r INTEGER, "r:1" INTEGER)')
        names_s, _ = execute_query(con, "SELECT * FROM z_special")
        require(
            sqlite_bind_index(names_s, "price:usd") == 1,
            "colon business field must bind exactly",
        )
        require(sqlite_engine_bind_index(con, "z_special", names_s, 'a"b') == 2,
                "quoted identifier with embedded quote must bind")
        require(sqlite_engine_bind_index(con, "z_special", names_s, "中文") == 3,
                "non-ASCII identifier must bind")
        require(sqlite_bind_index(names_s, "R") == 4, "ASCII fold r must bind column r, not r:1")
        require(sqlite_engine_bind_index(con, "z_special", names_s, "R") == 4,
                "SQLite engine must bind R to r")
        require(sqlite_engine_bind_index(con, "z_special", names_s, "no_such_col") is None,
                "missing quoted identifier must not resolve to a string literal")
    finally:
        con.close()
    passed.append("sqlite-binding-engine")

    # 20.4c projection-shape analysis (multiplication vs wildcard).
    shape_cases = [
        ("SELECT * FROM t", True),
        ("SELECT t.* FROM t", True),
        ('SELECT "t".* FROM "t"', True),
        ("SELECT DISTINCT ON (id) * FROM t", True),
        ("SELECT id, amount * 2 AS amount FROM t", False),
        ("SELECT COUNT(*) FROM t", False),
        ("SELECT '*' AS marker FROM t", False),
        ("SELECT id /* * */ FROM t", False),
        ("SELECT id, amount*2 AS amount FROM t", False),
        ("SELECT (SELECT * FROM x) AS n FROM t", False),
    ]
    for sql_text, expected_wild in shape_cases:
        shp = analyze_sql_shape(sql_text)
        require(
            shp.get("has_output_wildcard") is expected_wild,
            f"shape analysis wrong for {sql_text!r}: {shp}",
        )
    require(
        analyze_sql_shape("SELECT id /* unterminated")["has_output_wildcard"] is None,
        "unterminated comment must yield UNKNOWN",
    )
    passed.append("projection-shape-analysis")
    # 20.5 coincidental-match detector.
    matrix_res = [
        make_result("D1-OPEN-T05-C02-VIEW", "matrix", Status.MATCH, "INV-04"),
        make_result("D1-OPEN-T06-C02-VIEW", "matrix", Status.VALUE_MISMATCH, "INV-04"),
    ]
    mid_res = [
        make_result("MID-D1-OPEN-T05-VIEW", "mid", Status.COLUMN_IDENTITY_MISMATCH, "INV-03"),
        make_result("MID-D1-OPEN-T06-VIEW", "mid", Status.MATCH, "INV-03"),
    ]
    coincidental = find_coincidental_matches(matrix_res, mid_res)
    require(
        coincidental == ["D1-OPEN-T05-C02-VIEW"],
        f"coincidental detector failed: {coincidental}",
    )
    mid_res[0] = make_result("MID-D1-OPEN-T05-VIEW", "mid", Status.MATCH, "INV-03")
    require(
        find_coincidental_matches(matrix_res, mid_res) == [],
        "coincidental detector reported a clean case",
    )
    passed.append("coincidental-match-detector")

    # 20.6 scalar single-row/single-column result protocol.
    scalar_ok = evaluate_scalar_result(["s"], [(60,)], expected_name="s", allow_null=False)
    require(scalar_ok["structure_ok"] and scalar_ok["value"] == 60, f"valid scalar rejected: {scalar_ok}")
    require(scalar_ok["row_count"] == 1 and scalar_ok["column_count"] == 1, "scalar evidence incomplete")
    for label, cols, rows, kwargs in (
        ("scalar-extra-col", ["s", "extra"], [(30, 23)], {}),
        ("scalar-extra-col-row", ["s", "extra"], [(30, 23), (1000, 42)], {}),
        ("scalar-multi-row", ["s"], [(60,), (1000,)], {}),
        ("scalar-wrong-name", ["wrong"], [(60,)], {}),
        ("scalar-zero-rows", ["s"], [], {}),
        ("scalar-wrong-type", ["s"], [("60",)], {"expected_types": (int,)}),
        ("scalar-null-disallowed", ["s"], [(None,)], {"allow_null": False}),
    ):
        res = evaluate_scalar_result(
            cols, rows, expected_name="s", allow_null=kwargs.get("allow_null", True),
            expected_types=kwargs.get("expected_types"),
        )
        require(not res["structure_ok"], f"[{label}] invalid scalar accepted: {res}")
    null_row = evaluate_scalar_result(["s"], [(None,)], expected_name="s", allow_null=True)
    zero_rows = evaluate_scalar_result(["s"], [], expected_name="s", allow_null=True)
    require(null_row["structure_ok"] and null_row["row_count"] == 1, "one-row NULL must be valid")
    require(not zero_rows["structure_ok"] and zero_rows["row_count"] == 0, "zero rows must be distinct from NULL")
    passed.append("scalar-protocol")

    # 20.7 structured lineage source consistency.
    def _lsrc(tid, path, alias, col, role, *, qualified=None, kind="extern_table", ref=21):
        return {
            "kind": kind,
            "table_id": tid,
            "table_ref_id": ref,
            "table_path": list(path),
            "table_alias": alias,
            "column": col,
            "is_wildcard": False,
            "role": role,
            "qualified_name": (
                qualified if qualified is not None else ".".join(path) + "." + col
            ),
        }

    def _ldoc(tid, path, alias, col, role, *, transforms=("derived", "aggregated")):
        return {
            "kind": "query_lineage",
            "source_tables": [{"kind": "extern_table", "table_id": tid, "path": list(path), "name": path[-1]}],
            "columns": [{
                "index": 0, "name": "s", "is_wildcard": False,
                "sources": [_lsrc(tid, path, alias, col, role)],
                "transforms": list(transforms),
                "is_opaque": False, "is_incomplete": False,
            }],
            "predicate_sources": [],
            "has_opaque_predicate": False,
            "is_incomplete": False,
        }
    alias_spec = build_lineage_spec(
        "",
        {"r": (["t"], "tt")},
        [{
            "index": 0, "name": "s",
            "sources": [{"relation": "r", "column": "amount", "role": "direct"}],
            "required_transforms": ("derived", "aggregated"),
        }],
    )
    base_doc = _ldoc(7, ["t"], "tt", "amount", "direct")
    ok, findings = validate_lineage_doc(base_doc, alias_spec)
    require(ok, f"consistent renumbered/ref/aliased lineage rejected: {findings}")
    for label, mutate, needle in (
        ("lin-col", lambda d: d["columns"][0]["sources"][0].update({"column": "wrong"}), "qualified_name_inconsistent"),
        ("lin-path", lambda d: d["columns"][0]["sources"][0].update({"table_path": ["wrong"]}), "table_id_path_mismatch"),
        ("lin-tid-unknown", lambda d: d["columns"][0]["sources"][0].update({"table_id": 999}), "unknown_table_id"),
        ("lin-tid-wrong-table", lambda d: d["columns"][0]["sources"][0].update({"table_id": 8}), "table_id_path_mismatch"),
        ("lin-kind", lambda d: d["columns"][0]["sources"][0].update({"kind": "cte"}), "invalid_source_kind"),
        ("lin-role", lambda d: d["columns"][0]["sources"][0].update({"role": "derived"}), "missing_sources"),
        ("lin-missing-field", lambda d: d["columns"][0]["sources"][0].pop("column"), "missing_field:column"),
        ("lin-alias-forged", lambda d: d["columns"][0]["sources"][0].update({"table_alias": "bogus"}), "unexpected_source_relation"),
        ("lin-qualified-forged", lambda d: d["columns"][0]["sources"][0].update({"qualified_name": "bogus.amount"}), "qualified_name_inconsistent"),
        ("lin-both-forged", lambda d: d["columns"][0]["sources"][0].update({"table_alias": "bogus", "qualified_name": "bogus.amount"}), "unexpected_source_relation"),
        ("lin-ref-bool", lambda d: d["columns"][0]["sources"][0].update({"table_ref_id": True}), "invalid_table_ref_id"),
        ("lin-tid-bool", lambda d: d["columns"][0]["sources"][0].update({"table_id": True}), "invalid_table_id"),
        ("lin-missing-ref", lambda d: d["columns"][0]["sources"][0].pop("table_ref_id"), "missing_field:table_ref_id"),
        ("lin-ref-none", lambda d: d["columns"][0]["sources"][0].update({"table_ref_id": None}), "invalid_table_ref_id"),
        ("lin-wildcard", lambda d: d["columns"][0]["sources"][0].update({"is_wildcard": True}), "missing_sources"),
        ("lin-source-table-conflict", lambda d: d["source_tables"].append({"kind": "extern_table", "table_id": 8, "path": ["t"], "name": "t"}), "duplicate_source_table_path"),
    ):
        doc = copy.deepcopy(base_doc)
        if label == "lin-tid-wrong-table":
            doc["source_tables"].append({"kind": "extern_table", "table_id": 8, "path": ["u"], "name": "u"})
        mutate(doc)
        ok_bad, findings_bad = validate_lineage_doc(doc, alias_spec)
        require(not ok_bad, f"[{label}] tampered lineage accepted")
        require(any(needle in f for f in findings_bad), f"[{label}] findings={findings_bad}")
    passed.append("lineage-structure-consistency")

    # 20.8 upstream language diagnostic vs tool/environment failure.
    diag_source = "from t\n"
    structured = (
        "Error: \n   ╭─[<unknown>:1:1]\n   │\n 1 │ from t\n"
        "   │ ┬\n   │ ╰── Unknown name `x`\n───╯\n"
    )
    require(is_explicit_language_diagnostic(structured, diag_source), "structured diagnostic rejected")
    for label, err in (
        ("up-arg", "error: unexpected argument '--hide-signature-comment' found\n"),
        ("up-stdin", "error: failed to read stdin: permission denied\n"),
        ("up-bare", "Error: unknown identifier `foo`\n"),
        ("up-mixed", structured + "error: unexpected argument '--x' found\n"),
        ("up-panic", structured + "\nthread 'main' panicked at src/main.rs\n"),
    ):
        require(
            not is_explicit_language_diagnostic(err, diag_source),
            f"[{label}] tool failure accepted as language diagnostic",
        )
    passed.append("upstream-diagnostic-classification")

    # 20.9 dialect probe structural contracts.
    probe_negatives = [
        ("A", "SELECT 0 AS wrong FROM t"),
        ("A", "SELECT * FROM t"),
        ("A", "SELECT *, 0 AS amount FROM t"),
        ("A", "SELECT *, amount * 3 AS amount FROM t"),
        ("A", "SELECT *, amount * 2 AS wrong FROM t"),
        ("A", "SELECT 0 AS wrong FROM t /* amount * 2 AS amount */"),
        ("B", "SELECT 0 AS wrong FROM t"),
        ("B", "SELECT id AS x FROM t"),
        ("B", "SELECT id AS x, id AS \"X\" FROM t"),
        ("B", "SELECT amount AS x, id AS \"X\" FROM t"),
        ("B", "SELECT id AS x, amount AS \"X\", dept FROM t"),
        ("B", "SELECT *, 0 AS amount FROM t"),
        ("B", "SELECT 'id AS x, amount AS \"X\"' AS wrong FROM t"),
    ]
    for probe, sql_text in probe_negatives:
        res = verify_dialect_probe_shape(sql_text, probe)
        require(res["status"] == "STRUCTURE_MISMATCH", f"probe {probe} accepted {sql_text!r}: {res}")
    probe_positives = [
        ("A", "SELECT *, amount * 2 AS amount FROM t"),
        ("A", "SELECT id, amount * 2 AS amount, dept FROM t"),
        ("A", "SELECT t.id, 2 * t.amount AS amount, t.dept FROM t AS t"),
        ("A", "SELECT\n  id,\n  (amount * 2) AS amount,\n  dept\nFROM t"),
        ("B", "SELECT id AS x, amount AS \"X\" FROM t"),
        ("B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'),
    ]
    for probe, sql_text in probe_positives:
        res = verify_dialect_probe_shape(sql_text, probe)
        require(res["status"] == "STRUCTURE_VERIFIED", f"probe {probe} rejected {sql_text!r}: {res}")
    require(
        verify_dialect_probe_shape("SELECT id /* unterminated", "A")["status"] == "STRUCTURE_UNCERTAIN",
        "unterminated SQL must be STRUCTURE_UNCERTAIN",
    )
    lexical_checks = [
        ("mysql-exec", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */",
         "STRUCTURE_UNCERTAIN", "executable_comment_unsupported"),
        ("mysql-exec-version", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*!80000 LIMIT 1 */",
         "STRUCTURE_UNCERTAIN", "executable_comment_unsupported"),
        ("mysql-dashdash-no-space", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t --x\n",
         "STRUCTURE_MISMATCH", "unconsumed"),
        ("pg-float-two", "sql.postgres", "A",
         "SELECT id, amount * 2.0 AS amount, dept FROM t",
         "STRUCTURE_MISMATCH", "numeric_literal_not_proven:2.0"),
        ("pg-long-two", "sql.postgres", "A",
         "SELECT id, amount * 2.0000000000000001 AS amount, dept FROM t",
         "STRUCTURE_MISMATCH", "numeric_literal_not_proven:2.0000000000000001"),
        ("pg-quoted-A-unquoted-ref", "sql.postgres", "A",
         'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "A"',
         "STRUCTURE_MISMATCH", "probe_unbound_column_qualifier:A"),
        ("pg-B-unquoted-X", "sql.postgres", "B",
         "SELECT id AS x, amount AS X FROM t",
         "STRUCTURE_MISMATCH", "probe_item1_alias_mismatch"),
        ("pg-B-quoted-X", "sql.postgres", "B",
         'SELECT id AS x, amount AS "X" FROM t',
         "STRUCTURE_VERIFIED", None),
        ("mysql-backtick-B", "sql.mysql", "B",
         "SELECT id AS x, amount AS `X` FROM t",
         "STRUCTURE_VERIFIED", None),
        ("mysql-double-quote-B", "sql.mysql", "B",
         'SELECT id AS x, amount AS "X" FROM t',
         "STRUCTURE_UNCERTAIN", "identifier_quote_style_uncertain:double_quote@sql.mysql"),
        ("pg-backtick", "sql.postgres", "A",
         "SELECT `t`.id, `t`.amount * 2 AS amount, `t`.dept FROM `t`",
         "STRUCTURE_MISMATCH", "unsupported_identifier_quote_style:backtick@sql.postgres"),
        ("pg-nested-comment-where", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ WHERE 1=0",
         "STRUCTURE_MISMATCH", "sql_trailing_clause:WHERE"),
        ("pg-nested-comment-legal", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ */",
         "STRUCTURE_VERIFIED", None),
        ("pg-nested-comment-unclosed", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */",
         "STRUCTURE_UNCERTAIN", "unterminated_block_comment"),
        ("pg-empty-identifier", "sql.postgres", "A",
         'SELECT id, amount * 2 AS amount, dept FROM t AS ""',
         "STRUCTURE_UNCERTAIN", "zero_length_delimited_identifier"),
        ("pg-space-identifier", "sql.postgres", "A",
         'SELECT " ".id, " ".amount * 2 AS amount, " ".dept FROM t AS " "',
         "STRUCTURE_VERIFIED", None),
        ("pg-escaped-quote-identifier", "sql.postgres", "B",
         'SELECT """".id AS x, """".amount AS "X" FROM t AS """"',
         "STRUCTURE_VERIFIED", None),
    ]
    for label, target, probe, sql_text, exp_status, needle in lexical_checks:
        res = verify_dialect_probe_shape(sql_text, probe, target)
        require(
            res["status"] == exp_status,
            f"lexical check {label}: expected {exp_status}, got {res['status']} {res['findings']}",
        )
        if needle is not None:
            require(
                any(needle in f for f in res["findings"]),
                f"lexical check {label}: missing {needle!r} in {res['findings']}",
            )
    passed.append("dialect-probe-contracts")

    # 20.10 mid semantic contract separation (R2-B05).
    class _StubCompiler:
        def __init__(self, sql: str) -> None:
            self.sql = sql

        def compile(self, source: str, dialect: str = "sql.sqlite") -> CompileOutcome:
            return CompileOutcome(0, self.sql, "", False)

    repaired = "SELECT id, amount * 2 AS amount, dept FROM t"
    for state in ("OPEN", "CLOSED"):
        res = run_mid_case(
            _StubCompiler(repaired), "D0", DATA_D0, state, T_BY_CODE["T01"], "VIEW"
        )
        require(res.status is Status.MATCH, f"repaired T01 {state} rejected: {res.status} {res.detail}")
    t06_fixed = run_mid_case(
        _StubCompiler("SELECT id, amount AS _expr_7, dept, id AS amount FROM t"),
        "D0", DATA_D0, "OPEN", T_BY_CODE["T06"], "VIEW",
    )
    require(t06_fixed.status is Status.MATCH, f"repaired T06 OPEN rejected: {t06_fixed.status} {t06_fixed.detail}")
    t06_no_anon = run_mid_case(
        _StubCompiler("SELECT id, id AS amount, dept FROM t"),
        "D0", DATA_D0, "CLOSED", T_BY_CODE["T06"], "VIEW",
    )
    require(t06_no_anon.status is Status.SHAPE_MISMATCH, "T06 without anonymous old amount must be rejected")
    legacy_open = run_mid_case(
        _StubCompiler("SELECT *, amount * 2 AS amount FROM t"),
        "D0", DATA_D0, "OPEN", T_BY_CODE["T01"], "VIEW",
    )
    require(
        legacy_open.status is Status.COLUMN_IDENTITY_MISMATCH,
        f"legacy OPEN shadow layout must still be a semantic identity failure: {legacy_open.status}",
    )
    passed.append("mid-semantic-contract-separation")

    return passed


# ---------------------------------------------------------------------------
# Baseline loading / comparison
# ---------------------------------------------------------------------------


def _typed_scalar_canonical(value: Any) -> dict[str, Any]:
    if isinstance(value, bool):
        type_name = "bool"
        safe = value
    elif type(value) in (str, int, float) or value is None:
        type_name = type(value).__name__
        safe = value
    elif isinstance(value, (bytes, bytearray)):
        type_name = "bytes"
        safe = {"hex": bytes(value).hex()}
    else:
        type_name = type(value).__name__
        safe = repr(value)
    return {"t": type_name, "v": safe}


def _canonicalize_any(value: Any, *, ordered: bool = False) -> Any:
    if isinstance(value, dict):
        if (
            "columns" in value
            and "rows" in value
            and isinstance(value.get("columns"), list)
            and isinstance(value.get("rows"), list)
        ):
            columns = [str(c) for c in value["columns"]]
            rows = [
                [_typed_scalar_canonical(cell) for cell in row]
                for row in value["rows"]
            ]
            if not ordered:
                rows = sorted(
                    rows,
                    key=lambda r: json.dumps(
                        r, sort_keys=True, ensure_ascii=False, separators=(",", ":")
                    ),
                )
            return {"columns": columns, "rows": rows}
        return {
            str(k): _canonicalize_any(value[k], ordered=False)
            for k in sorted(value, key=str)
        }
    if isinstance(value, (list, tuple)):
        return [_canonicalize_any(v, ordered=False) for v in value]
    return _typed_scalar_canonical(value)


def _normalize_error_detail(text: str) -> str:
    detail = str(text or "")
    detail = re.sub(r"[A-Za-z]:[\\/][^\s'\"]+", "<path>", detail)
    detail = re.sub(r"\s+", " ", detail).strip()
    return detail[:400]


def canonical_json(value: Any) -> str:
    return json.dumps(value, sort_keys=True, ensure_ascii=False, separators=(",", ":"))


def compute_failure_signature(result: CaseResult) -> dict[str, Any]:
    """Recompute a stable, human-readable failure signature from live evidence.

    Always derived from the structured CaseResult fields (status, contract,
    defect, expected, observed, findings/ordered); any pre-stored signature is
    deliberately ignored so observed-vs-signature desynchronization cannot pass.
    """
    ordered = bool(result.notes.get("ordered", False))
    raw_findings = result.notes.get("findings") or []
    findings = sorted(str(x) for x in raw_findings)
    signature: dict[str, Any] = {
        "schema": FAILURE_SIGNATURE_SCHEMA,
        "failure_kind": result.status.value,
        "contract": result.contract,
        "defect": result.defect,
        "ordered": ordered,
        "expected": _canonicalize_any(result.expected, ordered=ordered),
        "observed": _canonicalize_any(result.observed, ordered=ordered),
        "findings": findings,
    }
    if result.status in (
        Status.SQL_EXECUTION_ERROR,
        Status.TIMEOUT,
        Status.COMPILE_REJECTED,
        Status.HARNESS_ERROR,
    ):
        signature["detail"] = _normalize_error_detail(result.detail)
    return signature


def _signature_validation_errors(sig: Any, prefix: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(sig, dict):
        return [f"{prefix}: failure_signature must be an object"]
    required = {
        "schema",
        "failure_kind",
        "contract",
        "defect",
        "ordered",
        "expected",
        "observed",
        "findings",
    }
    missing = sorted(required - set(sig))
    if missing:
        errors.append(f"{prefix}: failure_signature missing fields {missing}")
    if sig.get("schema") != FAILURE_SIGNATURE_SCHEMA:
        errors.append(
            f"{prefix}: unsupported failure_signature schema {sig.get('schema')!r}"
        )
    if sig.get("failure_kind") not in CONFIRMED_FAILURE_KINDS:
        errors.append(f"{prefix}: illegal failure_signature kind {sig.get('failure_kind')!r}")
    for key in ("contract", "defect"):
        if not isinstance(sig.get(key), str) or not sig.get(key):
            errors.append(f"{prefix}: failure_signature.{key} must be a non-empty string")
    if not isinstance(sig.get("ordered"), bool):
        errors.append(f"{prefix}: failure_signature.ordered must be a bool")
    findings = sig.get("findings")
    if not isinstance(findings, list) or not all(isinstance(x, str) for x in findings):
        errors.append(f"{prefix}: failure_signature.findings must be a list of strings")
    if "expected" not in sig or "observed" not in sig:
        errors.append(f"{prefix}: failure_signature requires expected and observed")
    return errors


def validate_baseline_document(doc: Any) -> list[str]:
    """Validate baseline format v2 structure. Raises ValueError for root/version."""
    if not isinstance(doc, dict):
        raise ValueError("baseline JSON root must be an object")
    if doc.get("format_version") != BASELINE_FORMAT_VERSION:
        raise ValueError(
            f"unsupported baseline format_version: {doc.get('format_version')!r} "
            f"(expected {BASELINE_FORMAT_VERSION})"
        )
    if not isinstance(doc.get("known_failures"), list):
        raise ValueError("baseline known_failures must be a list")
    inv = doc.get("inventory")
    if not isinstance(inv, dict):
        raise ValueError("baseline inventory must be an object")
    errors: list[str] = []
    for key in ("total_cases", "mid_cases", "group_counts", "sha256"):
        if key not in inv:
            errors.append(f"baseline inventory missing field {key!r}")
    if "group_counts" in inv and not isinstance(inv.get("group_counts"), dict):
        errors.append("baseline inventory.group_counts must be an object")
    seen: set[str] = set()
    for i, entry in enumerate(doc["known_failures"]):
        prefix = f"baseline entry #{i}"
        if not isinstance(entry, dict):
            errors.append(f"{prefix} is not an object")
            continue
        for key in ("case_id", "defect", "contract", "failure_kind", "summary"):
            if key not in entry or not isinstance(entry.get(key), str) or not entry.get(key):
                errors.append(f"{prefix} missing/invalid field {key!r}")
        cid = entry.get("case_id")
        if isinstance(cid, str) and cid:
            prefix = f"baseline entry {cid}"
            if cid in seen:
                errors.append(f"duplicate baseline entry for {cid}")
            seen.add(cid)
        kind = entry.get("failure_kind")
        if isinstance(kind, str) and kind not in CONFIRMED_FAILURE_KINDS:
            errors.append(f"{prefix}: illegal failure_kind {kind!r}")
        sig = entry.get("failure_signature")
        sig_errors = _signature_validation_errors(sig, prefix)
        errors.extend(sig_errors)
        if isinstance(sig, dict):
            if sig.get("failure_kind") != kind:
                errors.append(f"{prefix}: failure_signature.failure_kind conflicts with failure_kind")
            if sig.get("contract") != entry.get("contract"):
                errors.append(f"{prefix}: failure_signature.contract conflicts with contract")
            if sig.get("defect") != entry.get("defect"):
                errors.append(f"{prefix}: failure_signature.defect conflicts with defect")
    return errors


def load_baseline(path: Path) -> dict[str, Any]:
    if not path.is_file():
        raise FileNotFoundError(f"known-failure baseline not found: {path}")
    try:
        doc = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        raise ValueError(f"baseline JSON parse error: {exc}") from exc
    errors = validate_baseline_document(doc)
    if errors:
        raise ValueError("baseline validation failed: " + "; ".join(errors[:10]))
    return doc


def known_failure_problems(result: CaseResult, entry: dict[str, Any]) -> list[str]:
    """All reasons a frozen known-failure entry no longer matches `result`."""
    problems: list[str] = []
    if result.status is Status.MATCH:
        return ["unexpected_pass"]
    if result.status.value != entry.get("failure_kind"):
        problems.append(
            f"failure_kind changed: baseline={entry.get('failure_kind')!r}, "
            f"got={result.status.value}"
        )
    if result.contract != entry.get("contract"):
        problems.append(
            f"contract changed: baseline={entry.get('contract')!r}, got={result.contract!r}"
        )
    if result.defect != entry.get("defect"):
        problems.append(
            f"defect changed: baseline={entry.get('defect')!r}, got={result.defect!r}"
        )
    recomputed = compute_failure_signature(result)
    baseline_sig = entry.get("failure_signature")
    if canonical_json(recomputed) != canonical_json(baseline_sig):
        if isinstance(baseline_sig, dict):
            diff_fields = sorted(
                k
                for k in set(recomputed) | set(baseline_sig)
                if canonical_json(recomputed.get(k)) != canonical_json(baseline_sig.get(k))
            )
            problems.append("failure_signature changed: fields=" + ",".join(diff_fields))
        else:
            problems.append("failure_signature changed: baseline signature missing/invalid")
    return problems


def _invalid_baseline_diff(errors: list[str]) -> dict[str, Any]:
    return {
        "matched": False,
        "baseline_invalid": True,
        "harness_failed": False,
        "classifications": {},
        "drift_errors": errors,
        "known_failure_count": 0,
        "unresolved_count": 0,
        "expected_match_count": 0,
    }


def compare_baseline(
    results: list[CaseResult],
    baseline: dict[str, Any],
    inventory_map: dict[str, str],
    obligations: dict[str, str],
    *,
    check_inventory: bool = True,
    upstream_available: bool = False,
) -> dict[str, Any]:
    """Compare executed results to frozen baseline v2 with case obligations.

    Requires an exact failure signature recomputed from structured evidence;
    an equal case ID + failure kind is not sufficient.  REQUIRED cases cannot
    degrade to NOT_RUN/OPEN_QUESTION, pending cases require executed project
    checks, and optional upstream NOT_RUN is accepted only when the tool is
    unavailable.
    """
    try:
        struct_errors = validate_baseline_document(baseline)
    except ValueError as exc:
        return _invalid_baseline_diff([str(exc)])
    if struct_errors:
        return _invalid_baseline_diff(struct_errors)

    drift_errors: list[str] = []
    classifications: dict[str, str] = {}
    harness_failed = False
    expected_ids = list(inventory_map)
    expected_set = set(expected_ids)

    # Validate obligations against the selected inventory subset.
    if set(obligations) != expected_set:
        missing_obl = sorted(expected_set - set(obligations))
        extra_obl = sorted(set(obligations) - expected_set)
        drift_errors.append(
            f"obligation map coverage mismatch: missing={missing_obl[:10]} extra={extra_obl[:10]}"
        )
    for cid, obl in sorted(obligations.items()):
        if obl not in VALID_OBLIGATIONS:
            drift_errors.append(f"unknown obligation for {cid}: {obl!r}")

    baseline_entries: dict[str, dict[str, Any]] = {}
    for entry in baseline.get("known_failures", []):
        cid = entry["case_id"]
        baseline_entries[cid] = entry

    if check_inventory:
        inv = baseline.get("inventory", {})
        actual_total = len(expected_ids)
        actual_sha = inventory_sha256(expected_ids)
        actual_groups = dict(sorted(Counter(inventory_map.values()).items()))
        if inv.get("total_cases") != actual_total:
            drift_errors.append(
                f"inventory total mismatch: baseline {inv.get('total_cases')!r}, actual {actual_total}"
            )
        if inv.get("sha256") != actual_sha:
            drift_errors.append(
                f"inventory sha256 mismatch: baseline {inv.get('sha256')!r}, actual {actual_sha}"
            )
        if inv.get("group_counts") != actual_groups:
            drift_errors.append(
                f"inventory group_counts mismatch: baseline {inv.get('group_counts')!r}, "
                f"actual {actual_groups}"
            )
        mid_actual = sum(1 for g in inventory_map.values() if g == "mid")
        if inv.get("mid_cases") != mid_actual:
            drift_errors.append(
                f"inventory mid_cases mismatch: baseline {inv.get('mid_cases')!r}, actual {mid_actual}"
            )
        for cid in sorted(baseline_entries):
            if cid not in expected_set:
                drift_errors.append(f"baseline references unknown case {cid}")
            elif obligations.get(cid) != OBLIGATION_REQUIRED:
                drift_errors.append(
                    f"baseline known failure must be REQUIRED: {cid} is {obligations.get(cid)!r}"
                )
    else:
        for cid in sorted(baseline_entries):
            if cid in obligations and obligations[cid] != OBLIGATION_REQUIRED:
                drift_errors.append(
                    f"baseline known failure must be REQUIRED: {cid} is {obligations[cid]!r}"
                )

    result_ids = [r.case_id for r in results]
    counts = Counter(result_ids)
    dup_ids = sorted(cid for cid, n in counts.items() if n > 1)
    if dup_ids:
        drift_errors.append(f"duplicate result case IDs: {dup_ids[:10]}")
    unknown_ids = sorted(set(result_ids) - expected_set)
    if unknown_ids:
        drift_errors.append(f"unexpected result case IDs not in inventory: {unknown_ids[:10]}")
    missing_ids = sorted(expected_set - set(result_ids))
    if missing_ids:
        drift_errors.append(
            f"missing case IDs ({len(missing_ids)}): {missing_ids[:10]}"
        )

    known_failure_count = 0
    unresolved_count = 0
    expected_match_count = 0
    by_id = {r.case_id: r for r in results}
    for cid in sorted(by_id):
        result = by_id[cid]
        if cid not in obligations:
            drift_errors.append(f"result case missing obligation: {cid}")
            continue
        obl = obligations[cid]
        if result.status is Status.HARNESS_ERROR:
            classifications[cid] = "HARNESS_ERROR"
            harness_failed = True
            continue
        if cid in baseline_entries:
            entry = baseline_entries[cid]
            if result.status is Status.MATCH:
                classifications[cid] = "UNEXPECTED_PASS"
                drift_errors.append(f"UNEXPECTED_PASS: {cid}")
            else:
                problems = known_failure_problems(result, entry)
                if problems:
                    classifications[cid] = "CHANGED_FAILURE"
                    drift_errors.append(
                        f"CHANGED_FAILURE: {cid}: " + "; ".join(problems)
                    )
                else:
                    classifications[cid] = "KNOWN_FAILURE"
                    known_failure_count += 1
            continue
        if obl == OBLIGATION_REQUIRED:
            if result.status is Status.MATCH:
                classifications[cid] = "EXPECTED_MATCH"
                expected_match_count += 1
            else:
                classifications[cid] = "NEW_FAILURE"
                drift_errors.append(
                    f"NEW_FAILURE: {cid} -> {result.status.value} (REQUIRED case did not match)"
                )
        elif obl == OBLIGATION_ADJUDICATION_PENDING:
            if (
                result.status is Status.OPEN_QUESTION
                and result.notes.get("project_checks_executed") is True
            ):
                classifications[cid] = "UNRESOLVED"
                unresolved_count += 1
            else:
                classifications[cid] = "NEW_FAILURE"
                drift_errors.append(
                    f"NEW_FAILURE: {cid} -> {result.status.value} "
                    "(ADJUDICATION_PENDING requires executed OPEN_QUESTION with project checks)"
                )
        elif obl == OBLIGATION_OPTIONAL_UPSTREAM:
            tool_status = result.notes.get("tool_status")
            if (
                result.status is Status.NOT_RUN
                and not upstream_available
                and tool_status in ("NOT_CONFIGURED", "NOT_FOUND", "VERSION_MISMATCH")
            ):
                classifications[cid] = "UNRESOLVED"
                unresolved_count += 1
            elif (
                result.status is Status.OPEN_QUESTION
                and result.notes.get("upstream_evidence_complete") is True
            ):
                classifications[cid] = "UNRESOLVED"
                unresolved_count += 1
            else:
                classifications[cid] = "NEW_FAILURE"
                drift_errors.append(
                    f"NEW_FAILURE: {cid} -> {result.status.value} "
                    f"(OPTIONAL_UPSTREAM; tool={tool_status!r}, "
                    f"upstream_available={upstream_available})"
                )
        else:
            classifications[cid] = "HARNESS_ERROR"
            drift_errors.append(f"unknown obligation {obl!r} for {cid}")

    matched = not drift_errors and not harness_failed
    return {
        "matched": matched,
        "baseline_invalid": False,
        "harness_failed": harness_failed,
        "classifications": classifications,
        "drift_errors": drift_errors,
        "known_failure_count": known_failure_count,
        "unresolved_count": unresolved_count,
        "expected_match_count": expected_match_count,
    }


def find_coincidental_matches(
    matrix_results: list[CaseResult],
    mid_results: list[CaseResult],
) -> list[str]:
    """Matrix cases that match downstream only because both sides are empty
    (or otherwise coincide) while the materialized intermediate relation has a
    column-identity failure."""
    mid_by_id = {r.case_id: r for r in mid_results}
    flagged: list[str] = []
    for res in matrix_results:
        if res.group != "matrix":
            continue
        parts = res.case_id.split("-")
        if len(parts) != 5:
            continue
        ds, state, tcode, _ccode, method = parts
        if method not in ("VIEW", "CTAS"):
            continue
        if res.status is not Status.MATCH:
            continue
        mid = mid_by_id.get(mid_case_id(ds, state, tcode, method))
        if mid is not None and mid.status is Status.COLUMN_IDENTITY_MISMATCH:
            flagged.append(res.case_id)
    return sorted(flagged)


def current_defect_status_counts(
    results: list[CaseResult],
) -> tuple[dict[str, dict[str, int]], dict[str, int]]:
    """Current execution distribution of *confirmed semantic failures*.

    Only CONFIRMED_FAILURE_STATUSES enter the defect x status table.  MATCH,
    OPEN_QUESTION, NOT_RUN and HARNESS_ERROR are reported in ``by_status`` but
    are never counted as known compiler defects.  A confirmed failure without
    a defect value is counted under ``UNSPECIFIED`` instead of being dropped.
    """
    by_defect: dict[str, Counter] = {}
    for res in results:
        if res.status not in CONFIRMED_FAILURE_STATUSES:
            continue
        defect = res.defect or "UNSPECIFIED"
        by_defect.setdefault(defect, Counter())[res.status.value] += 1
    normalized = {
        defect: dict(sorted(counts.items()))
        for defect, counts in sorted(by_defect.items())
    }
    totals = {defect: sum(counts.values()) for defect, counts in normalized.items()}
    return normalized, totals


def frozen_baseline_failure_counts(
    baseline: dict[str, Any] | None,
) -> tuple[dict[str, dict[str, int]], dict[str, int], dict[str, int]]:
    """Frozen baseline distribution: defect x failure_kind, totals, kinds."""
    by_defect: dict[str, Counter] = {}
    by_kind: Counter = Counter()
    entries = (baseline or {}).get("known_failures", [])
    total = 0
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        total += 1
        defect = entry.get("defect") or "UNSPECIFIED"
        kind = entry.get("failure_kind") or "UNKNOWN"
        by_defect.setdefault(defect, Counter())[kind] += 1
        by_kind[kind] += 1
    normalized = {
        defect: dict(sorted(counts.items()))
        for defect, counts in sorted(by_defect.items())
    }
    totals = {
        defect: sum(counts.values()) for defect, counts in normalized.items()
    }
    return normalized, totals, dict(sorted(by_kind.items()))


def build_run_statistics(
    results: list[CaseResult],
    *,
    baseline: dict[str, Any] | None,
    inventory_map: dict[str, str],
    obligations: dict[str, str],
    evaluation: "RunEvaluation",
    partial: bool,
    upstream_available: bool = False,
    upstream_info: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Single structured source for all run statistics.

    Current execution, frozen baseline, strict violations, allowed unresolved
    cases, baseline drift and harness/coverage failures are separate counters;
    they are never conflated.  Values are computed dynamically from the
    executed results and baseline entries (no hard-coded totals).
    """
    status_counts = Counter(r.status.value for r in results)
    simulated = [r for r in results if r.notes.get("simulated") is True]
    simulated_ids = [r.case_id for r in simulated]
    simulated_id_set = set(simulated_ids)
    real_results = [r for r in results if r.case_id not in simulated_id_set]
    by_defect_status, defect_totals = current_defect_status_counts(results)
    real_by_defect_status, real_defect_totals = current_defect_status_counts(real_results)
    frozen_by_defect, frozen_totals, frozen_by_kind = frozen_baseline_failure_counts(baseline)

    result_ids = [r.case_id for r in results]
    id_counts = Counter(result_ids)
    expected_ids = set(inventory_map)
    duplicate_ids = sorted(cid for cid, n in id_counts.items() if n > 1)
    missing_ids = sorted(expected_ids - set(result_ids))
    extra_ids = sorted(set(result_ids) - expected_ids)
    strict_violations, strict_unresolved = evaluate_strict(
        results, obligations, upstream_available
    )
    violations_by_status = Counter(r.status.value for r in strict_violations)
    harness_results = [r for r in results if r.status is Status.HARNESS_ERROR]

    baseline_diff = evaluation.baseline_diff
    classification_values = (
        baseline_diff.get("classifications", {}) if isinstance(baseline_diff, dict) else {}
    )
    new_failures = sorted(
        cid for cid, cls in classification_values.items() if cls == "NEW_FAILURE"
    )
    unexpected_passes = sorted(
        cid for cid, cls in classification_values.items() if cls == "UNEXPECTED_PASS"
    )
    changed_failures = sorted(
        cid for cid, cls in classification_values.items() if cls == "CHANGED_FAILURE"
    )
    drift_errors = (
        list(baseline_diff.get("drift_errors", [])) if isinstance(baseline_diff, dict) else []
    )
    coverage_errors = list(evaluation.coverage_errors)
    if duplicate_ids:
        coverage_errors.append(f"duplicate result case IDs: {duplicate_ids[:10]}")
    if extra_ids:
        coverage_errors.append(f"unexpected result case IDs: {extra_ids[:10]}")
    if missing_ids:
        coverage_errors.append(f"missing result case IDs: {missing_ids[:10]}")

    return {
        "partial": partial,
        "current_results": {
            "total": len(results),
            "by_status": dict(sorted(status_counts.items())),
            "by_defect_and_status": by_defect_status,
            "by_defect_total": defect_totals,
            "simulated_count": len(simulated),
            "simulated_case_ids": sorted(simulated_ids),
            "real_total": len(real_results),
            "real_by_status": dict(sorted(Counter(r.status.value for r in real_results).items())),
            "real_by_defect_and_status": real_by_defect_status,
            "real_by_defect_total": real_defect_totals,
        },
        "frozen_baseline": {
            "available": baseline is not None,
            "total": sum(frozen_totals.values()),
            "by_defect_and_failure_kind": frozen_by_defect,
            "by_defect_total": frozen_totals,
            "by_failure_kind": frozen_by_kind,
        },
        "evaluation": {
            "mode": "baseline" if baseline_diff is not None else "strict",
            "exit_code": evaluation.exit_code,
            "strict_violation_count": len(strict_violations),
            "strict_violation_ids": sorted(r.case_id for r in strict_violations),
            "strict_violations_by_status": dict(sorted(violations_by_status.items())),
            "allowed_unresolved_count": len(strict_unresolved),
            "allowed_unresolved_ids": sorted(r.case_id for r in strict_unresolved),
            "allowed_unresolved_by_status": dict(
                sorted(Counter(r.status.value for r in strict_unresolved).items())
            ),
            "known_failure_count": (
                baseline_diff.get("known_failure_count") if isinstance(baseline_diff, dict) else None
            ),
            "expected_match_count": (
                baseline_diff.get("expected_match_count") if isinstance(baseline_diff, dict) else None
            ),
            "unresolved_count": (
                baseline_diff.get("unresolved_count") if isinstance(baseline_diff, dict) else None
            ),
            "new_failures": new_failures,
            "unexpected_passes": unexpected_passes,
            "changed_failures": changed_failures,
            "signature_drifts": changed_failures,
            "baseline_drift_count": len(drift_errors),
            "baseline_drift_errors": drift_errors,
            "baseline_matched": (
                bool(baseline_diff.get("matched")) if isinstance(baseline_diff, dict) else None
            ),
            "baseline_invalid": (
                bool(baseline_diff.get("baseline_invalid")) if isinstance(baseline_diff, dict) else None
            ),
            "coverage_errors": coverage_errors,
            "coverage_error_count": len(coverage_errors),
            "harness_error_count": len(harness_results),
            "harness_error_ids": sorted(r.case_id for r in harness_results),
            "required_upstream_error": evaluation.required_upstream_error,
        },
        "coverage": {
            "expected": len(expected_ids),
            "result_total": len(results),
            "unique_result_ids": len(id_counts),
            "missing_ids": missing_ids,
            "extra_ids": extra_ids,
            "duplicate_ids": duplicate_ids,
            "complete": not (missing_ids or extra_ids or duplicate_ids),
            "partial": partial,
        },
        "upstream": {
            "available": upstream_available,
            "info": upstream_info or {},
        },
    }


def print_run_statistics(statistics: dict[str, Any]) -> None:
    current = statistics["current_results"]
    frozen = statistics["frozen_baseline"]
    print("\nSemantic failure statistics (current execution):")
    if current["by_defect_and_status"]:
        for defect, counts in current["by_defect_and_status"].items():
            parts = ", ".join(f"{k}={v}" for k, v in counts.items())
            print(f"  {defect:<8} {parts} TOTAL={current['by_defect_total'][defect]}")
    else:
        print("  (none)")
    if frozen.get("available"):
        print("Frozen baseline failure statistics:")
        for defect, counts in frozen["by_defect_and_failure_kind"].items():
            parts = ", ".join(f"{k}={v}" for k, v in counts.items())
            print(f"  {defect:<8} {parts} TOTAL={frozen['by_defect_total'][defect]}")
    ev = statistics["evaluation"]
    print(
        "Evaluation: "
        f"mode={ev['mode']} strict_violations={ev['strict_violation_count']} "
        f"allowed_unresolved={ev['allowed_unresolved_count']} "
        f"new_failures={len(ev['new_failures'])} "
        f"unexpected_passes={len(ev['unexpected_passes'])} "
        f"signature_drifts={len(ev['signature_drifts'])} "
        f"coverage_errors={ev['coverage_error_count']} "
        f"harness_errors={ev['harness_error_count']} partial={statistics['partial']}"
    )


def assemble_full_injection(
    control_results: list[CaseResult],
    replacements: list[CaseResult],
    inventory_map: dict[str, str],
    *,
    expected_affected_ids: set[str],
) -> list[CaseResult]:
    """Assemble a complete injected run from an untouched real control group.

    Verifies coverage, target existence, uniqueness, actual payload changes and
    that no unaffected case was altered.  Does not pre-compute any status.
    """
    control_ids = [r.case_id for r in control_results]
    require(len(control_results) == len(inventory_map), "control length != inventory")
    require(len(set(control_ids)) == len(control_ids), "control has duplicate IDs")
    require(set(control_ids) == set(inventory_map), "control IDs != inventory")
    require(
        not any(r.status is Status.HARNESS_ERROR for r in control_results),
        "control contains HARNESS_ERROR",
    )
    repl_ids = [r.case_id for r in replacements]
    require(len(set(repl_ids)) == len(repl_ids), "duplicate replacement IDs")
    require(set(repl_ids) <= set(inventory_map), "replacement ID not in inventory")
    require(
        set(repl_ids) == set(expected_affected_ids),
        f"replacement IDs {sorted(repl_ids)} != expected affected {sorted(expected_affected_ids)}",
    )
    control_by_id = {r.case_id: r for r in control_results}
    for res in replacements:
        before = canonical_json(control_by_id[res.case_id].to_json())
        after = canonical_json(res.to_json())
        require(before != after, f"injection did not change actual result: {res.case_id}")
    repl = {r.case_id: r for r in replacements}
    full = [copy.deepcopy(repl.get(r.case_id, r)) for r in control_results]
    full_ids = [r.case_id for r in full]
    require(len(full) == len(inventory_map), "injected run length != inventory")
    require(len(set(full_ids)) == len(full_ids), "injected run has duplicate IDs")
    require(set(full_ids) == set(inventory_map), "injected run IDs != inventory")
    for res in full:
        if res.case_id not in repl:
            require(
                canonical_json(res.to_json())
                == canonical_json(control_by_id[res.case_id].to_json()),
                f"unaffected case changed: {res.case_id}",
            )
    return full


def validate_full_injection(
    control_results: list[CaseResult],
    replacements: list[CaseResult],
    inventory_map: dict[str, str],
    obligations: dict[str, str],
    baseline: dict[str, Any],
    *,
    expected_status: dict[str, Any],
    expected_classification: dict[str, str],
    expected_affected_ids: set[str] | None = None,
    injection_count: int = 1,
    expected_injection_count: int = 1,
    upstream_available: bool = False,
) -> dict[str, Any]:
    """End-to-end guard for an injection into the complete 801-case run.

    Uses the real evaluate_run / evaluate_strict / compare_baseline path with
    partial=False and verifies: control integrity, injection hit count, target
    semantics, unchanged unrelated results, expected baseline classifications
    and drift, expected strict violation delta, and restoration of the control.
    """
    if expected_affected_ids is None:
        expected_affected_ids = set(expected_status)
    require(
        set(expected_status) == expected_affected_ids
        and set(expected_classification) == expected_affected_ids,
        "expected status/classification/affected ID sets must agree",
    )
    require(
        injection_count == expected_injection_count,
        f"injection count {injection_count} != expected {expected_injection_count}",
    )
    control_snapshot = [canonical_json(r.to_json()) for r in control_results]
    control_ids = [r.case_id for r in control_results]
    require(len(control_results) == len(inventory_map), "control length != 801 inventory")
    require(len(set(control_ids)) == len(control_ids), "control duplicate IDs")
    require(set(control_ids) == set(inventory_map), "control IDs != inventory")
    for res in replacements:
        require(res.case_id in inventory_map, f"unknown injection target {res.case_id}")
        require(
            obligations.get(res.case_id) == OBLIGATION_REQUIRED,
            f"injection target must be REQUIRED: {res.case_id}",
        )
        expected = expected_status[res.case_id]
        allowed = expected if isinstance(expected, tuple) else (expected,)
        require(
            res.status in allowed,
            f"{res.case_id} status {res.status} not in expected {allowed}",
        )
    full = assemble_full_injection(
        control_results, replacements, inventory_map,
        expected_affected_ids=expected_affected_ids,
    )

    control_base = evaluate_run(
        control_results, mode="baseline", inventory_map=inventory_map,
        obligations=obligations, baseline=baseline, partial=False,
        upstream_available=upstream_available,
    )
    require(
        control_base.exit_code == 0
        and control_base.baseline_diff is not None
        and control_base.baseline_diff["matched"],
        "control baseline is not green before injection",
    )
    control_cls = dict(control_base.baseline_diff["classifications"])
    control_strict_v, control_strict_u = evaluate_strict(
        control_results, obligations, upstream_available
    )
    control_violation_ids = {r.case_id for r in control_strict_v}
    control_unresolved_ids = {r.case_id for r in control_strict_u}

    base_ev = evaluate_run(
        full, mode="baseline", inventory_map=inventory_map, obligations=obligations,
        baseline=baseline, partial=False, upstream_available=upstream_available,
    )
    require(
        not base_ev.coverage_errors and not base_ev.harness_errors
        and base_ev.required_upstream_error is None,
        "injected baseline run has infrastructure/coverage/harness/upstream error",
    )
    require(
        base_ev.baseline_diff is not None
        and not base_ev.baseline_diff.get("baseline_invalid")
        and not base_ev.baseline_diff.get("harness_failed"),
        "injected baseline document/harness invalid",
    )
    expected_cls = dict(control_cls)
    expected_cls.update(expected_classification)
    actual_cls = base_ev.baseline_diff["classifications"]
    require(
        actual_cls == expected_cls,
        f"baseline classifications differ: "
        f"got={ {k: actual_cls.get(k) for k in expected_affected_ids} }",
    )
    drift_errors = base_ev.baseline_diff["drift_errors"]
    changed = {
        cid for cid, cls in expected_classification.items()
        if cls in ("NEW_FAILURE", "UNEXPECTED_PASS", "CHANGED_FAILURE")
    }
    require(
        len(drift_errors) == len(changed),
        f"drift error count {len(drift_errors)} != expected changed changes {len(changed)}: "
        f"{drift_errors[:5]}",
    )
    for err in drift_errors:
        require(
            any(cid in err for cid in changed),
            f"unrelated baseline drift error: {err}",
        )
    expected_base_matched = not changed
    require(
        base_ev.baseline_diff["matched"] is expected_base_matched,
        f"baseline matched={base_ev.baseline_diff['matched']} expected={expected_base_matched}",
    )
    require(
        base_ev.exit_code == (0 if expected_base_matched else 1),
        f"baseline exit {base_ev.exit_code} unexpected",
    )

    strict_ev = evaluate_run(
        full, mode="strict", inventory_map=inventory_map, obligations=obligations,
        baseline=None, partial=False, upstream_available=upstream_available,
    )
    require(
        not strict_ev.coverage_errors and not strict_ev.harness_errors
        and strict_ev.required_upstream_error is None,
        "injected strict run has infrastructure error",
    )
    expected_violation_ids = set(control_violation_ids)
    for cid, wanted in expected_status.items():
        statuses = wanted if isinstance(wanted, tuple) else (wanted,)
        if all(s is Status.MATCH for s in statuses) and Status.MATCH in statuses:
            expected_violation_ids.discard(cid)
        else:
            expected_violation_ids.add(cid)
    actual_violation_ids = {r.case_id for r in strict_ev.strict_violations}
    require(
        actual_violation_ids == expected_violation_ids,
        f"strict violation delta mismatch: added="
        f"{sorted(actual_violation_ids - expected_violation_ids)[:10]} "
        f"removed={sorted(expected_violation_ids - actual_violation_ids)[:10]}",
    )
    actual_unresolved_ids = {r.case_id for r in strict_ev.strict_unresolved}
    require(
        actual_unresolved_ids == control_unresolved_ids,
        "allowed unresolved set changed by injection",
    )
    require(
        strict_ev.exit_code == (1 if actual_violation_ids else 0),
        f"strict exit {strict_ev.exit_code} unexpected",
    )

    # Control group and baseline remain pristine after the injected run.
    require(
        [canonical_json(r.to_json()) for r in control_results] == control_snapshot,
        "control results were mutated by injection",
    )
    control_again = evaluate_run(
        control_results, mode="baseline", inventory_map=inventory_map,
        obligations=obligations, baseline=baseline, partial=False,
        upstream_available=upstream_available,
    )
    require(
        control_again.exit_code == 0
        and control_again.baseline_diff is not None
        and control_again.baseline_diff["matched"],
        "control baseline not green after injection",
    )
    return {
        "injected_ids": sorted(expected_affected_ids),
        "baseline_exit": base_ev.exit_code,
        "baseline_matched": base_ev.baseline_diff["matched"],
        "classifications": {cid: actual_cls[cid] for cid in sorted(expected_affected_ids)},
        "strict_added": sorted(actual_violation_ids - control_violation_ids),
        "strict_removed": sorted(control_violation_ids - actual_violation_ids),
        "strict_violation_count": len(actual_violation_ids),
        "known_failure_count": base_ev.baseline_diff["known_failure_count"],
    }


# ---------------------------------------------------------------------------
# Summaries / reporting
# ---------------------------------------------------------------------------


def summarize_matrix(results: list[CaseResult]) -> dict[str, dict[str, int]]:
    table: dict[str, dict[str, int]] = {}
    for res in results:
        if res.group != "matrix":
            continue
        parts = res.case_id.split("-")
        if len(parts) != 5:
            continue
        key = f"{parts[1]}/{parts[4]}"
        bucket = table.setdefault(key, {})
        bucket[res.status.value] = bucket.get(res.status.value, 0) + 1
    return {k: dict(sorted(v.items())) for k, v in sorted(table.items())}


def summarize_mid(results: list[CaseResult]) -> dict[str, dict[str, int]]:
    table: dict[str, dict[str, int]] = {}
    for res in results:
        if res.group != "mid":
            continue
        parts = res.case_id.split("-")
        if len(parts) != 5:
            continue
        key = f"{parts[2]}/{parts[4]}"
        bucket = table.setdefault(key, {})
        bucket[res.status.value] = bucket.get(res.status.value, 0) + 1
    return {k: dict(sorted(v.items())) for k, v in sorted(table.items())}


def print_matrix_table(results: list[CaseResult]) -> None:
    table = summarize_matrix(results)
    if not table:
        return
    print("\nMatrix query results (640 cases):")
    print(f"  {'input/method':<16} {'total':>5} {'MATCH':>6} {'VALUE':>6} {'SHAPE':>6} {'other':>6}")
    for key, counts in table.items():
        total = sum(counts.values())
        match = counts.get("MATCH", 0)
        value = counts.get("VALUE_MISMATCH", 0)
        shape = counts.get("SHAPE_MISMATCH", 0)
        other = total - match - value - shape
        print(f"  {key:<16} {total:>5} {match:>6} {value:>6} {shape:>6} {other:>6}")


def print_mid_table(results: list[CaseResult]) -> None:
    table = summarize_mid(results)
    if not table:
        return
    print("\nIntermediate materialization identity (64 relations):")
    for key, counts in table.items():
        total = sum(counts.values())
        parts = ", ".join(f"{k}={v}" for k, v in counts.items())
        print(f"  {key:<14} total={total:<3} {parts}")
    shape_notes = 0
    for res in results:
        if res.group != "mid":
            continue
        assessment = res.notes.get("assessment", {})
        if res.status is Status.MATCH and (
            assessment.get("helper_columns") or assessment.get("order_changed")
        ):
            shape_notes += 1
    if shape_notes:
        print(f"  shape notes on otherwise-identity-OK relations: {shape_notes} "
              "(anonymous/helper exposure or replaced-column order)")


def print_failure_overview(results: list[CaseResult], verbose: bool) -> None:
    failures = [r for r in results if r.status in CONFIRMED_FAILURE_STATUSES]
    counts = Counter(f"{r.group}:{r.status.value}" for r in failures)
    if counts:
        print("\nConfirmed semantic failures by group/status:")
        for key, n in sorted(counts.items()):
            print(f"  {key:<38} {n}")
    unresolved = [r for r in results if r.status in UNRESOLVED_STATUSES]
    if unresolved:
        uc = Counter(f"{r.group}:{r.status.value}" for r in unresolved)
        print("\nUnresolved (not asserted) cases:")
        for key, n in sorted(uc.items()):
            print(f"  {key:<38} {n}")
    if verbose:
        print("\nDetailed non-MATCH cases:")
        for res in results:
            if res.status is not Status.MATCH:
                print(f"  [{res.case_id}] {res.status.value} ({res.defect or '-'}) {res.detail}")
    else:
        shown = 0
        for res in results:
            if res.status in CONFIRMED_FAILURE_STATUSES and res.group != "matrix":
                print(f"  FAIL {res.case_id}: {res.status.value} {res.detail[:180]}")
                shown += 1
                if shown >= 20:
                    break


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def parse_args(argv: list[str]) -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Batch 1A semantic-contract and differential regression baseline",
    )
    p.add_argument("--bin", default=None, help="Path to built moonprql CLI binary")
    p.add_argument("--mode", choices=("strict", "baseline"), default="strict")
    p.add_argument("--baseline", default=str(DEFAULT_BASELINE), help="Known-failure baseline JSON")
    p.add_argument("--report", default=None, help="Optional JSON report output path")
    p.add_argument("--case", action="append", default=[], help="Run only this case ID (repeatable; partial)")
    p.add_argument("--verbose", action="store_true")
    p.add_argument("--self-test", action="store_true", help="Run checker negative self-tests only")
    p.add_argument("--prqlc", default=None, help="Path to prqlc 0.13.14 binary for optional upstream evidence")
    p.add_argument("--require-prqlc", action="store_true", help="Fail (exit 2) if matching prqlc is unavailable")
    return p.parse_args(argv)


def resolve_upstream_prqlc(explicit: str | None) -> tuple[Path | None, str, str]:
    """Resolve optional upstream prqlc, separating tool statuses."""
    configured = explicit is not None or bool(os.environ.get("PRQLC_BIN"))
    if not configured and shutil.which("prqlc") is None:
        return (
            None,
            "NOT_CONFIGURED",
            "prqlc 0.13.14 not configured (no --prqlc / PRQLC_BIN / PATH entry)",
        )
    try:
        candidate = resolve_prqlc(explicit)
    except FileNotFoundError as exc:
        return None, "NOT_FOUND", str(exc)
    try:
        version = verify_prqlc_version(candidate, EXPECTED_PRQLC_PREFIX)
    except (RuntimeError, OSError, subprocess.TimeoutExpired) as exc:
        return None, "VERSION_MISMATCH", str(exc)
    return candidate, "AVAILABLE", version


@dataclass
class RunEvaluation:
    exit_code: int
    coverage_errors: list[str]
    harness_errors: list[CaseResult]
    required_upstream_error: str | None
    strict_violations: list[CaseResult]
    strict_unresolved: list[CaseResult]
    baseline_diff: dict[str, Any] | None


def evaluate_strict(
    results: list[CaseResult],
    obligations: dict[str, str],
    upstream_available: bool,
) -> tuple[list[CaseResult], list[CaseResult]]:
    """Return (violations, allowed_unresolved) under static obligations."""
    violations: list[CaseResult] = []
    allowed_unresolved: list[CaseResult] = []
    for res in results:
        obl = obligations.get(res.case_id)
        if obl == OBLIGATION_REQUIRED:
            if res.status is not Status.MATCH:
                violations.append(res)
        elif obl == OBLIGATION_ADJUDICATION_PENDING:
            if (
                res.status is Status.OPEN_QUESTION
                and res.notes.get("project_checks_executed") is True
            ):
                allowed_unresolved.append(res)
            else:
                violations.append(res)
        elif obl == OBLIGATION_OPTIONAL_UPSTREAM:
            tool_status = res.notes.get("tool_status")
            if (
                res.status is Status.NOT_RUN
                and not upstream_available
                and tool_status in ("NOT_CONFIGURED", "NOT_FOUND", "VERSION_MISMATCH")
            ):
                allowed_unresolved.append(res)
            elif (
                res.status is Status.OPEN_QUESTION
                and res.notes.get("upstream_evidence_complete") is True
            ):
                allowed_unresolved.append(res)
            else:
                violations.append(res)
        else:
            violations.append(res)
    return violations, allowed_unresolved


def evaluate_run(
    results: list[CaseResult],
    *,
    mode: str,
    inventory_map: dict[str, str],
    obligations: dict[str, str],
    baseline: dict[str, Any] | None = None,
    partial: bool = False,
    require_prqlc: bool = False,
    upstream_available: bool = False,
) -> RunEvaluation:
    """Single run-level verdict path shared by the CLI and fault-injection tests."""
    coverage_errors: list[str] = []
    expected_set = set(inventory_map)
    result_ids = [r.case_id for r in results]
    dup_ids = sorted(cid for cid, n in Counter(result_ids).items() if n > 1)
    if dup_ids:
        coverage_errors.append(f"duplicate result case IDs: {dup_ids[:10]}")
    unknown_ids = sorted(set(result_ids) - expected_set)
    if unknown_ids:
        coverage_errors.append(f"unexpected result case IDs: {unknown_ids[:10]}")
    missing_ids = sorted(expected_set - set(result_ids))
    if missing_ids:
        coverage_errors.append(f"missing result case IDs: {missing_ids[:10]}")
    harness_errors = [r for r in results if r.status is Status.HARNESS_ERROR]
    required_upstream_error: str | None = None
    if require_prqlc:
        up = next((r for r in results if r.case_id == "R01-UPSTREAM-PRQLC"), None)
        if up is None:
            required_upstream_error = "required upstream result R01-UPSTREAM-PRQLC missing"
        elif not up.notes.get("upstream_evidence_complete"):
            required_upstream_error = (
                f"required prqlc 0.13.14 evidence incomplete: status={up.status.value}; "
                f"{up.detail}"
            )
    if coverage_errors or harness_errors or required_upstream_error:
        return RunEvaluation(
            exit_code=2,
            coverage_errors=coverage_errors,
            harness_errors=harness_errors,
            required_upstream_error=required_upstream_error,
            strict_violations=[],
            strict_unresolved=[],
            baseline_diff=None,
        )
    if mode == "strict":
        violations, unresolved = evaluate_strict(results, obligations, upstream_available)
        return RunEvaluation(
            exit_code=1 if violations else 0,
            coverage_errors=[],
            harness_errors=[],
            required_upstream_error=None,
            strict_violations=violations,
            strict_unresolved=unresolved,
            baseline_diff=None,
        )
    if baseline is None:
        raise ValueError("baseline document is required in baseline mode")
    diff = compare_baseline(
        results,
        baseline,
        inventory_map,
        obligations,
        check_inventory=not partial,
        upstream_available=upstream_available,
    )
    if diff.get("baseline_invalid"):
        exit_code = 2
    elif not diff["matched"]:
        exit_code = 1
    else:
        exit_code = 0
    return RunEvaluation(
        exit_code=exit_code,
        coverage_errors=[],
        harness_errors=[],
        required_upstream_error=None,
        strict_violations=[],
        strict_unresolved=[],
        baseline_diff=diff,
    )


def collect_all_cases(
    compiler: Compiler,
    selected: set[str] | None,
    prqlc_path: Path | None,
    upstream_reason: str,
    verbose: bool,
    *,
    tool_status: str = "NOT_CONFIGURED",
) -> list[CaseResult]:
    results: list[CaseResult] = []
    results.extend(run_matrix(compiler, selected, verbose))
    results.extend(run_mid(compiler, selected, verbose))
    # Special groups are small; always evaluate then filter to selected below.
    results.extend(run_b03(compiler))
    results.extend(run_b04(compiler))
    results.extend(run_r01(compiler, prqlc_path, upstream_reason, tool_status=tool_status))
    results.extend(run_lineage_cases(compiler.bin_path, compiler))
    results.extend(run_controls(compiler))
    results.extend(run_dialects(compiler))
    if selected is not None:
        results = [r for r in results if r.case_id in selected]
    return results


def main(argv: list[str]) -> int:
    args = parse_args(argv)

    # Self-tests run first; they are pure in-memory and do not need the CLI.
    try:
        passed = run_self_tests()
    except CheckFailure as exc:
        print(f"SELF-TEST FAILED: {exc}", file=sys.stderr)
        return 2
    if args.self_test:
        for name in passed:
            print(f"PASS self-test: {name}")
        print(f"SELF-TESTS PASSED ({len(passed)} groups)")
        return 0

    try:
        bin_path = resolve_bin(args.bin)
    except FileNotFoundError as exc:
        print(f"ENVIRONMENT ERROR: {exc}", file=sys.stderr)
        return 2

    prqlc_path, tool_status, upstream_reason = resolve_upstream_prqlc(args.prqlc)
    if args.require_prqlc and prqlc_path is None:
        print(
            f"ENVIRONMENT ERROR: {EXPECTED_PRQLC_PREFIX} required but unavailable "
            f"({tool_status}): {upstream_reason}",
            file=sys.stderr,
        )
        return 2

    try:
        inventory_map = static_inventory()
        obligations_all = static_obligations(inventory_map)
    except RuntimeError as exc:
        print(f"HARNESS ERROR: {exc}", file=sys.stderr)
        return 2

    selected_set: set[str] | None = None
    if args.case:
        selected_list = [cid.strip() for cid in args.case if cid.strip()]
        if not selected_list:
            print("ARGUMENT ERROR: --case requires at least one non-empty case ID", file=sys.stderr)
            return 2
        unknown = [cid for cid in selected_list if cid not in inventory_map]
        if unknown:
            print(f"ARGUMENT ERROR: unknown case ID(s): {unknown}", file=sys.stderr)
            return 2
        selected_set = set(selected_list)

    compiler = Compiler(bin_path)
    try:
        results = collect_all_cases(
            compiler, selected_set, prqlc_path, upstream_reason, args.verbose,
            tool_status=tool_status,
        )
    except Exception as exc:  # top-level harness failure
        print(f"HARNESS ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2

    partial = selected_set is not None
    active_ids = set(inventory_map) if selected_set is None else set(selected_set)
    active_inventory = {cid: inventory_map[cid] for cid in inventory_map if cid in active_ids}
    active_obligations = {cid: obligations_all[cid] for cid in active_ids}

    print(f"MoonPRQL CLI: {bin_path}")
    print(f"CLI SHA256: {sha256_file(bin_path)}")
    print(f"SQLite version: {sqlite3.sqlite_version}")
    print(f"Compiler invocations: requests={compiler.requests}, "
          f"subprocess_calls={compiler.subprocess_calls}")
    print(
        f"Upstream prqlc 0.13.14: {tool_status}"
        + (f" ({upstream_reason})" if upstream_reason else "")
    )
    print(f"Case count: {len(results)}"
          + (f" (PARTIAL run; selected {len(selected_set)} of {len(inventory_map)})" if partial else ""))

    if not partial:
        print_matrix_table(results)
        print_mid_table(results)
        coincidental = find_coincidental_matches(results, results)
        if coincidental:
            print(f"\nCoincidental downstream matches with intermediate identity failure: "
                  f"{len(coincidental)}")
            for cid in coincidental:
                print(f"  {cid}")
    else:
        print("PARTIAL RUN: results apply only to the selected cases and are not a full baseline.")

    print_failure_overview(results, args.verbose)

    baseline_doc: dict[str, Any] | None = None
    if args.mode == "baseline":
        baseline_path = Path(args.baseline)
        try:
            baseline_doc = load_baseline(baseline_path)
        except (FileNotFoundError, ValueError) as exc:
            print(f"BASELINE ERROR: {exc}", file=sys.stderr)
            return 2
    # Statistics always report the frozen baseline distribution separately, even
    # in strict mode where it never participates in the verdict.
    stats_baseline_doc = baseline_doc
    if stats_baseline_doc is None:
        try:
            stats_baseline_doc = load_baseline(Path(args.baseline))
        except (FileNotFoundError, ValueError):
            stats_baseline_doc = None

    try:
        evaluation = evaluate_run(
            results,
            mode=args.mode,
            inventory_map=active_inventory,
            obligations=active_obligations,
            baseline=baseline_doc,
            partial=partial,
            require_prqlc=args.require_prqlc,
            upstream_available=prqlc_path is not None,
        )
    except Exception as exc:  # run-level harness failure
        print(f"HARNESS ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2

    if evaluation.coverage_errors or evaluation.harness_errors:
        print("\nHARNESS ERROR: case coverage or execution harness failure", file=sys.stderr)
        for err in evaluation.coverage_errors:
            print(f"  {err}", file=sys.stderr)
        for res in evaluation.harness_errors[:10]:
            print(f"  {res.case_id}: {res.detail}", file=sys.stderr)
        return 2
    if evaluation.harness_errors:
        print(f"\nHARNESS ERRORS: {len(evaluation.harness_errors)}", file=sys.stderr)
        for res in evaluation.harness_errors[:10]:
            print(f"  {res.case_id}: {res.detail}", file=sys.stderr)
        return 2
    if evaluation.required_upstream_error:
        print(f"\nREQUIRED UPSTREAM EVIDENCE ERROR: {evaluation.required_upstream_error}",
              file=sys.stderr)
        return 2

    run_statistics = build_run_statistics(
        results,
        baseline=stats_baseline_doc,
        inventory_map=active_inventory,
        obligations=active_obligations,
        evaluation=evaluation,
        partial=partial,
        upstream_available=prqlc_path is not None,
        upstream_info={
            "tool_status": tool_status,
            "detail": upstream_reason,
        },
    )
    print_run_statistics(run_statistics)

    baseline_diff = evaluation.baseline_diff
    if args.mode == "strict":
        violations = evaluation.strict_violations
        unresolved = evaluation.strict_unresolved
        if partial:
            if violations:
                confirmed = sum(
                    1 for r in violations if r.status in CONFIRMED_FAILURE_STATUSES
                )
                other = len(violations) - confirmed
                print(
                    f"\nPARTIAL STRICT CHECK FAILED: {confirmed} confirmed failure(s), "
                    f"{other} obligation violation(s) in selected cases"
                )
            else:
                print("\nPARTIAL STRICT CHECK PASSED: 0 confirmed failures/obligation violations in selected cases")
        elif violations:
            confirmed = sum(
                1 for r in violations if r.status in CONFIRMED_FAILURE_STATUSES
            )
            other = len(violations) - confirmed
            print(
                f"\nSTRICT SEMANTIC CHECK FAILED: {confirmed} confirmed failure(s), "
                f"{other} obligation violation(s)"
            )
        else:
            print("\nSTRICT SEMANTIC CHECK PASSED: 0 confirmed semantic failures")
        if unresolved:
            print(f"UNRESOLVED: {len(unresolved)} allowed pending/optional case(s) not asserted")
    else:
        assert baseline_diff is not None
        cls_counts = Counter(baseline_diff["classifications"].values())
        print("\nBaseline classifications:")
        for key, n in sorted(cls_counts.items()):
            print(f"  {key:<20} {n}")
        if baseline_diff["drift_errors"]:
            print("\nBASELINE DRIFT:")
            for err in baseline_diff["drift_errors"][:50]:
                print(f"  {err}")
            print(f"BASELINE NOT MATCHED ({len(baseline_diff['drift_errors'])} drift item(s))")
        elif partial:
            print(f"PARTIAL BASELINE COMPARISON OK: {len(results)} selected case(s) match "
                  "frozen expectations (not a full baseline pass)")
        else:
            print("BASELINE MATCHED")
            print(f"SEMANTIC FAILURES REMAIN: {baseline_diff['known_failure_count']} "
                  f"frozen known failure(s)")
            if baseline_diff["unresolved_count"]:
                print(f"UNRESOLVED CASES: {baseline_diff['unresolved_count']} "
                      "(allowed pending/optional, not asserted)")

    exit_code = evaluation.exit_code
    if args.report:
        report_path = Path(args.report)
        try:
            report_path.parent.mkdir(parents=True, exist_ok=True)
            report = {
                "mode": args.mode,
                "partial": partial,
                "cli_path": str(bin_path),
                "cli_sha256": sha256_file(bin_path),
                "sqlite_version": sqlite3.sqlite_version,
                "compiler_calls": {
                    "requests": compiler.requests,
                    "subprocess_calls": compiler.subprocess_calls,
                },
                "upstream_prqlc": {
                    "tool_status": tool_status,
                    "available": prqlc_path is not None,
                    "detail": upstream_reason,
                },
                "self_tests": "PASSED",
                "baseline_format_version": (
                    baseline_doc.get("format_version") if baseline_doc else None
                ),
                "obligations_summary": dict(sorted(Counter(active_obligations.values()).items())),
                "case_count": len(results),
                "status_counts": dict(sorted(Counter(r.status.value for r in results).items())),
                "matrix_summary": summarize_matrix(results),
                "mid_summary": summarize_mid(results),
                "coincidental_matches": find_coincidental_matches(results, results),
                "baseline_diff": baseline_diff,
                "statistics": run_statistics,
                "current_results": run_statistics["current_results"],
                "frozen_baseline": run_statistics["frozen_baseline"],
                "evaluation": run_statistics["evaluation"],
                "run_evaluation": {
                    "exit_code": exit_code,
                    "strict_violation_count": len(evaluation.strict_violations),
                    "strict_unresolved_count": len(evaluation.strict_unresolved),
                    "required_upstream_error": evaluation.required_upstream_error,
                },
                "results": [r.to_json() for r in results],
            }
            report_path.write_text(
                json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            print(f"Report written: {report_path}")
        except OSError as exc:
            print(f"REPORT ERROR: {exc}", file=sys.stderr)
            return 2

    return exit_code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
