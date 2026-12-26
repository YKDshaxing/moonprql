#!/usr/bin/env python3
"""Batch 1B schema-aware acceptance suite (Channel C).

Independent from the frozen Batch 1A baseline script but reuses its datasets,
operators, consumers, reference SQL, SQLite helpers, and case runners via
read-only import.  Every compilation goes through the real candidate CLI with an
explicit `--schema-json` catalog; no Python-side SQL rewriting is performed.

Coverage:
  * 640 schema-aware differential matrix cases (2 datasets x 2 input states x
    8 compute ops x 5 consumers x 4 organizations).
  * 64 schema-aware materialized intermediate relations (layout + identity).
  * 204 Item clearing of every Batch 1A B03 known failure, each classified as
    FIXED_WITH_SCHEMA / STILL_FAILING / CONTRACT_REVIEW_REQUIRED /
    NOT_EXECUTED, with VIEW/CTAS using independent two-stage compilation: stage
    A compiled with schema -> materialized -> physical intermediate schema read
    from SQLite -> stage B recompiled against that verified schema; a second
    schema-unaware compilation of the downstream query verifies that schema-aware
    stage-A products are readable by schema-unaware consumers.
  * Additional root-cause tests: schema column order/renaming, multi-column and
    same-group overwrites, qualified old/new sources, window/sort/take splits,
    JOIN variants (INNER/LEFT/unmatched/NULL/self-join/partial schemas), special
    user identifiers, edge datasets, metamorphic relations, and the CLI schema
    input diagnostic matrix.
  * Batch 1B Round 2 permanent regressions: the staged-entry derive binding
    matrix (6 stage transforms x 5 same-group overwrites x 2 datasets x
    INLINE/LET/VIEW/CTAS = 240 executable combinations with independent SQL
    oracles), MR-D01..D08 and lineage/RQ stage-entry dependency checks; the JOIN
    candidate adjudication matrix (S0..S7 partial-schema states, consumer forms
    select/aggregate/filter/sort/derive/group/window/JOIN ON/function/this-that,
    qualified access, LEFT/alias/self-join/third-relation, MR-J01..J08 and
    pre-JOIN field vs post-JOIN alias scope); the strict schema JSON duplicate
    key matrix J01..J12 with real CLI/JSON diagnostics and positive J-R01..R08;
    the formal B03-D alias-last contract (`approved_b03d_alias_last`, frozen raw
    status preserved) plus 12 negative mutations and 2 positive controls.

Usage:
  python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b/moonprql.exe
  python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b/moonprql.exe --report _build/batch1b-schema-report.json

Exit codes:
  0  all schema-aware expectations satisfied (does NOT declare a release)
  1  one or more schema-aware expectations failed
  2  argument / environment / harness / baseline-read failure
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
from collections import Counter
from dataclasses import dataclass, field
import json
import os
import platform
from pathlib import Path
import re
import sqlite3
import subprocess
from typing import Any, Callable, Sequence

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import test_sqlite_column_identity as base  # noqa: E402
from oracle_common import run_compiler  # noqa: E402
import semantic_source_scope_model as source_scope_model  # noqa: E402
import semantic_r5a_r2_suite as r5a_r2_suite  # noqa: E402
import semantic_r5a_r3_suite as r5a_r3_suite  # noqa: E402
import semantic_r5b_suite as r5b_suite  # noqa: E402
import semantic_batch1b_closure as closure_suite  # noqa: E402

BATCH1B_BIN_NAME = "moonprql.exe" if os.name == "nt" else "moonprql"
DEFAULT_BIN = REPO_ROOT / "_build" / "cli-batch1b" / BATCH1B_BIN_NAME
FROZEN_BASELINE = REPO_ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"

T_COLS = ("id", "amount", "dept")
U_COLS = ("k", "amount")
MATERIALIZED_NAMES = ("mid", "a", "b")

# Schema table representation: list[(path_segments, ordered_columns)]
SchemaTables = list[tuple[list[str], list[str]]]


def t_catalog() -> SchemaTables:
    return [(["t"], list(T_COLS))]


def tu_catalog() -> SchemaTables:
    return [(["t"], list(T_COLS)), (["u"], list(U_COLS))]


def table_catalog(name: str, columns: Sequence[str]) -> SchemaTables:
    return [([name], list(columns))]


def to_schema_json(tables: SchemaTables) -> str:
    doc = {
        "tables": [
            {"path": [str(seg) for seg in path], "columns": [str(col) for col in cols]}
            for path, cols in tables
        ]
    }
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":"))


def resolve_bin(explicit: str | None) -> Path:
    if explicit is not None:
        return Path(explicit).resolve()
    env = os.environ.get("MOONPRQL_BATCH1B_BIN")
    if env:
        return Path(env).resolve()
    return DEFAULT_BIN.resolve()


def json_safe(value: Any) -> Any:
    if isinstance(value, dict):
        return {str(k): json_safe(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_safe(v) for v in value]
    if isinstance(value, set):
        return sorted(json_safe(v) for v in value)
    return value


# ---------------------------------------------------------------------------
# Schema-aware compiler adapter (real candidate CLI, real process boundary)
# ---------------------------------------------------------------------------

_FROM_JOIN_RE = re.compile(
    r"(?m)^\s*(?:from|join(?:\s+side:\s*[A-Za-z_]+)?)\s+"
    r"([A-Za-z_][A-Za-z0-9_.]*(?:\s*=\s*[A-Za-z_][A-Za-z0-9_.]*)?)"
)


def referenced_tables(source: str) -> list[str]:
    names: list[str] = []
    for match in _FROM_JOIN_RE.finditer(source):
        token = match.group(1)
        name = token.split("=")[-1].strip()
        if name and name not in names:
            names.append(name)
    return names


class SchemaCompiler(base.Compiler):
    """Compiler adapter that adds explicit closed schema catalogs.

    The adapter is deterministic and caches by (dialect, schema JSON, source).
    Unknown tables stay absent from the catalog (OPEN wildcard).  For a
    materialized handoff source (`from mid` / `from a` / `from b`), the adapter
    discovers the physical intermediate columns by materializing the preceding
    stage-A SQL into an isolated empty SQLite database and reading the real
    engine's `cursor.description`; that observed layout is then passed as the
    stage-B closed schema.  The script independently verifies the observed
    layout against the semantic contract in the audit/clearing layers.
    """

    def __init__(
        self,
        bin_path: Path,
        base_tables: dict[str, list[str]],
    ) -> None:
        super().__init__(bin_path)
        self.base_tables = {k: list(v) for k, v in base_tables.items()}
        self._last_ok_sql: str | None = None
        self._known_materialized: dict[str, list[str]] = {}
        self.trace: list[dict[str, Any]] = []
        self.adapter_errors: list[str] = []
        self.derived_schemas: list[dict[str, Any]] = []

    # -- cache / process invocation --------------------------------------
    def _compile_raw(
        self,
        source: str,
        dialect: str,
        schema_text: str | None,
        catalog_repr: SchemaTables,
        *,
        record: bool,
        kind: str,
    ) -> base.CompileOutcome:
        self.requests += 1
        key = (dialect, schema_text or "", source)
        cached = self.cache.get(key)
        if cached is not None:
            if cached.ok and record:
                self._last_ok_sql = cached.sql
            if record:
                self.trace.append(
                    {
                        "kind": kind,
                        "source": source,
                        "dialect": dialect,
                        "catalog": json_safe(catalog_repr),
                        "cached": True,
                        "rc": cached.rc,
                        "sql": cached.sql,
                        "stderr": cached.stderr[:400],
                    }
                )
            return cached
        self.subprocess_calls += 1
        cmd = [str(self.bin_path), "compile", "--no-signature", "-t", dialect]
        if schema_text is not None:
            cmd.extend(["--schema-json", schema_text])
        try:
            rc, out, err = run_compiler(cmd, source.encode("utf-8"))
            outcome = base.CompileOutcome(rc, out, err, False)
        except subprocess.TimeoutExpired:
            outcome = base.CompileOutcome(
                124, "", f"compile timed out after {base.COMPILE_TIMEOUT}s", True
            )
        except OSError as exc:
            outcome = base.CompileOutcome(127, "", f"failed to launch compiler: {exc}", False)
        self.cache[key] = outcome
        if outcome.ok and record:
            self._last_ok_sql = outcome.sql
        if record:
            self.trace.append(
                {
                    "kind": kind,
                    "source": source,
                    "dialect": dialect,
                    "catalog": json_safe(catalog_repr),
                    "cached": False,
                    "rc": outcome.rc,
                    "sql": outcome.sql,
                    "stderr": outcome.stderr[:400],
                }
            )
        return outcome

    # -- empty-SQLite intermediate schema discovery ----------------------
    @staticmethod
    def _create_empty_table(con: sqlite3.Connection, name: str, columns: Sequence[str]) -> None:
        cols = ", ".join(base.sqlite_quote_ident(c) for c in columns)
        con.execute(f"CREATE TABLE {base.sqlite_quote_ident(name)} ({cols})")

    def _derive_materialized_schema(self, sql: str, target_name: str) -> list[str]:
        con = sqlite3.connect(":memory:")
        try:
            for name, cols in self.base_tables.items():
                self._create_empty_table(con, name, cols)
            for name, cols in self._known_materialized.items():
                if name != target_name:
                    self._create_empty_table(con, name, cols)
            con.execute("CREATE TABLE __mp_mid AS " + sql.strip().rstrip(";"))
            cur = con.execute("SELECT * FROM __mp_mid LIMIT 0")
            names = [d[0] for d in cur.description or []]
            if not names:
                raise RuntimeError("materialized intermediate relation exposes no columns")
            return names
        finally:
            con.close()

    # -- public adapter API ----------------------------------------------
    def compile(self, source: str, dialect: str = "sql.sqlite") -> base.CompileOutcome:
        refs = referenced_tables(source)
        catalog: SchemaTables = []
        for name in refs:
            if name in self.base_tables:
                catalog.append(([name], list(self.base_tables[name])))
        for name in refs:
            if any(path == [name] for path, _ in catalog):
                continue
            if name in MATERIALIZED_NAMES:
                if self._last_ok_sql is None:
                    message = f"cannot derive schema for `{name}`: no preceding stage SQL"
                    self.adapter_errors.append(message)
                    continue
                try:
                    cols = self._derive_materialized_schema(self._last_ok_sql, name)
                except sqlite3.Error as exc:
                    message = f"cannot derive schema for `{name}` from preceding SQL: {exc}"
                    self.adapter_errors.append(message)
                    continue
                catalog.append(([name], cols))
                self._known_materialized[name] = list(cols)
                self.derived_schemas.append(
                    {
                        "table": name,
                        "columns": list(cols),
                        "from_sql": self._last_ok_sql,
                    }
                )
        schema_text = to_schema_json(catalog) if catalog else None
        return self._compile_raw(
            source, dialect, schema_text, catalog, record=True, kind="schema_auto"
        )

    def compile_catalog(
        self,
        source: str,
        tables: SchemaTables,
        dialect: str = "sql.sqlite",
    ) -> base.CompileOutcome:
        schema_text = to_schema_json(tables) if tables else to_schema_json([])
        return self._compile_raw(
            source, dialect, schema_text, tables, record=True, kind="schema_explicit"
        )

    def compile_no_schema(
        self, source: str, dialect: str = "sql.sqlite"
    ) -> base.CompileOutcome:
        return self._compile_raw(
            source, dialect, None, [], record=False, kind="no_schema"
        )

    def compile_raw_schema_text(
        self, source: str, schema_text: str | None, dialect: str = "sql.sqlite"
    ) -> base.CompileOutcome:
        return self._compile_raw(
            source, dialect, schema_text, [], record=False, kind="raw_cli"
        )


# ---------------------------------------------------------------------------
# Check records
# ---------------------------------------------------------------------------


@dataclass
class CheckResult:
    case_id: str
    section: str
    passed: bool
    detail: str = ""
    sql: str = ""
    expected: Any = None
    observed: Any = None
    notes: dict[str, Any] = field(default_factory=dict)

    def to_json(self) -> dict[str, Any]:
        return json_safe(
            {
                "case_id": self.case_id,
                "section": self.section,
                "passed": self.passed,
                "detail": self.detail,
                "sql": self.sql,
                "expected": self.expected,
                "observed": self.observed,
                "notes": self.notes,
            }
        )


_WILDCARD_PROJECTION_RE = re.compile(
    r"(?is)\bselect\s+(?:distinct\s+)?\*|,\s*\*|[A-Za-z_][A-Za-z0-9_]*\.\*"
)


def has_wildcard_projection(sql: str) -> bool:
    return _WILDCARD_PROJECTION_RE.search(sql) is not None


def canonical_projection(sql: str) -> str:
    return " ".join(sql.split())


def mid_layout_ok(names: Sequence[str], state: str, tcode: str) -> tuple[bool, str]:
    layout = base.classify_mid_layout(list(names), state, tcode)
    ok = bool(layout.get("recognized")) and layout.get("semantic_layout") in (
        "canonical",
        "canonical_t06",
    )
    return ok, str(layout.get("variant"))


def expected_table_rows(rows: Sequence[tuple[Any, ...]]) -> list[tuple[Any, ...]]:
    return [tuple(r) for r in rows]


# ---------------------------------------------------------------------------
# Schema-aware matrix / mid / B03 audit helpers
# ---------------------------------------------------------------------------


def audit_matrix_case(
    compiler: SchemaCompiler,
    rows: list[tuple[Any, ...]],
    state: str,
    t: base.TOp,
    c: base.Consumer,
    method: str,
    trace: list[dict[str, Any]],
) -> dict[str, Any]:
    src_a = base.input_prql(state) + t.prql
    src_b = "from mid\n" + c.prql
    audit: dict[str, Any] = {
        "ok": False,
        "issues": [],
        "method": method,
        "schema_t_used": False,
        "b_schema_used": False,
        "plain_consumer_ok": None,
        "mid_columns": None,
        "mid_layout": None,
    }
    has_t = any(
        any(list(path) == ["t"] and list(cols) == list(T_COLS) for path, cols in entry["catalog"])
        for entry in trace
    )
    audit["schema_t_used"] = has_t
    if not has_t:
        audit["issues"].append("schema t was not supplied to any compile in this case")
    if method in ("INLINE", "LET"):
        audit["ok"] = has_t
        return audit

    a_entries = [e for e in trace if e["source"] == src_a]
    b_entries = [e for e in trace if e["source"] == src_b]
    if not a_entries:
        audit["issues"].append("stage A compile missing from adapter trace")
    if not b_entries:
        audit["issues"].append("stage B compile missing from adapter trace")
    if not a_entries or not b_entries:
        return audit
    sql_a = a_entries[-1]["sql"]
    if not sql_a.strip():
        audit["issues"].append("stage A produced empty SQL")
        return audit

    con = base.fresh_sqlite(rows)
    ref_con = base.fresh_sqlite(rows)
    try:
        try:
            base.create_materialized(con, method, "mid", sql_a)
            cur = con.execute("SELECT * FROM mid LIMIT 0")
            names = [d[0] for d in cur.description or []]
        except sqlite3.Error as exc:
            audit["issues"].append(f"stage A materialization failed: {exc}")
            return audit
        audit["mid_columns"] = names
        layout_ok, variant = mid_layout_ok(names, state, t.code)
        audit["mid_layout"] = variant
        if not layout_ok:
            audit["issues"].append(
                f"intermediate layout `{names}` not canonical (variant={variant})"
            )
        mid_cols_used = None
        for path, cols in b_entries[-1]["catalog"]:
            if list(path) == ["mid"]:
                mid_cols_used = list(cols)
        b_schema_used = mid_cols_used == names
        audit["b_schema_used"] = b_schema_used
        if not b_schema_used:
            audit["issues"].append(
                f"stage B schema {mid_cols_used!r} does not match observed mid layout {names!r}"
            )
        # Schema-unaware downstream consumer against the schema-aware stage-A product.
        plain = compiler.compile_no_schema(src_b)
        if not plain.ok:
            audit["issues"].append(
                f"schema-unaware stage B compile failed rc={plain.rc} {plain.stderr[:160]}"
            )
            audit["plain_consumer_ok"] = False
        else:
            try:
                ref_names, ref_rows = base.execute_query(ref_con, base.reference_sql(t, c))
                plain_names, plain_rows = base.execute_query(con, plain.sql)
                status, detail = base.classify_relation(
                    ref_names, ref_rows, plain_names, plain_rows, c.ordered
                )
                plain_ok = status is base.Status.MATCH
                audit["plain_consumer_ok"] = plain_ok
                if not plain_ok:
                    audit["issues"].append(
                        f"schema-unaware downstream consumer mismatch: {status.value}: {detail}"
                    )
            except sqlite3.Error as exc:
                audit["plain_consumer_ok"] = False
                audit["issues"].append(f"schema-unaware downstream execute failed: {exc}")
        audit["ok"] = not audit["issues"]
        return audit
    finally:
        con.close()
        ref_con.close()


def audit_mid_case(
    state: str,
    t: base.TOp,
    method: str,
    trace: list[dict[str, Any]],
) -> dict[str, Any]:
    issue_list: list[str] = []
    has_t = any(
        any(list(path) == ["t"] and list(cols) == list(T_COLS) for path, cols in entry["catalog"])
        for entry in trace
    )
    if not has_t:
        issue_list.append("schema t was not supplied to stage A compile")
    return {"ok": has_t, "issues": issue_list, "method": method}


# ---------------------------------------------------------------------------
# Optionally reuse frozen helper behavior for B03-D shape review
# ---------------------------------------------------------------------------


B03D_APPROVED_IDS = {
    "B03D-INNER-MID-VIEW",
    "B03D-INNER-MID-CTAS",
    "B03D-LEFT-MID-VIEW",
    "B03D-LEFT-MID-CTAS",
}
B03D_CONTRACT_BASIS = "approved_b03d_alias_last"

_B03D_EXPECTED_ROWS = {
    "INNER": [
        (1, 9, "A", 90),
        (2, 2, "A", 20),
        (3, 13, "B", 130),
        (4, 6, "B", 60),
    ],
    "LEFT": [
        (1, 9, "A", 90),
        (2, 2, "A", 20),
        (3, 13, "B", 130),
        (4, 6, "B", None),
    ],
}
_B03D_EXPECTED_SUM = {"INNER": 300, "LEFT": 240}


def evaluate_b03d_contract(
    side: str,
    names: Sequence[str],
    rows: Sequence[Sequence[Any]],
    sum_value: Any,
) -> tuple[bool, str, dict[str, Any]]:
    """Formal independent contract for the four approved B03-D alias-last cases.

    Approved neutral physical layout: id, _expr_N, dept, amount where
    _expr_N keeps the old physical t.amount and business amount is u.amount.
    The comparison is type-sensitive and multiset-based so duplicate rows are
    never hidden by dict/set keyed by id.
    """
    names_list = [str(n) for n in names]
    typed_rows = [base.typed_row(r) for r in rows]
    expected_rows = _B03D_EXPECTED_ROWS[side]
    expected_typed = Counter(base.typed_row(r) for r in expected_rows)
    observed_typed = Counter(typed_rows)
    issues: list[str] = []

    if len(names_list) != 4:
        issues.append(f"physical column count {len(names_list)} != 4")
    if len(set(names_list)) != len(names_list):
        issues.append(f"duplicate physical column names: {names_list}")
    if len(names_list) >= 4:
        if names_list[0] != "id":
            issues.append(f"column 0 must be id, got {names_list[0]!r}")
        if re.fullmatch(r"_expr_[0-9]+", names_list[1]) is None:
            issues.append(f"column 1 must match _expr_N, got {names_list[1]!r}")
        if names_list[2] != "dept":
            issues.append(f"column 2 must be dept, got {names_list[2]!r}")
        if names_list[3] != "amount":
            issues.append(f"column 3 must be amount, got {names_list[3]!r}")
    if any(n == "amount:1" or n.startswith("amount:") for n in names_list):
        issues.append(f"forbidden shadow identity column in {names_list}")
    anon_cols = [n for n in names_list if re.fullmatch(r"_expr_[0-9]+", n)]
    if len(anon_cols) > 1:
        issues.append(f"extra anonymous helper columns: {anon_cols}")
    if len(names_list) > 4:
        issues.append(f"extra helper columns present: {names_list[4:]}")

    if len(rows) != len(expected_rows):
        issues.append(f"row count {len(rows)} != {len(expected_rows)}")
    if observed_typed != expected_typed:
        issues.append(
            f"typed row multiset mismatch: got {[list(r) for r in rows]} "
            f"expected {[list(r) for r in expected_rows]}"
        )
    if side == "LEFT":
        unmatched = [r for r in rows if len(r) >= 4 and r[0] == 4]
        if not unmatched:
            issues.append("LEFT unmatched id=4 row missing")
        elif any(r[3] is not None for r in unmatched):
            issues.append("LEFT unmatched row must preserve NULL business amount")
    else:
        if any(len(r) >= 4 and r[3] is None for r in rows):
            issues.append("INNER matched rows must not contain NULL business amount")

    expected_sum_typed = base.typed_value(_B03D_EXPECTED_SUM[side])
    if base.typed_value(sum_value) != expected_sum_typed:
        issues.append(
            f"SUM(amount) typed value {base.typed_value(sum_value)} "
            f"!= {expected_sum_typed}"
        )
    summary = {
        "physical_columns": names_list,
        "row_count": len(rows),
        "sum_amount": sum_value,
        "expected_sum": _B03D_EXPECTED_SUM[side],
        "typed_rows": [[list(tv) for tv in tr] for tr in typed_rows],
    }
    if issues:
        return False, "; ".join(issues), summary
    return True, "", summary


def verify_b03d_mid_semantics(
    compiler: SchemaCompiler, side: str, method: str
) -> tuple[bool, str, Any]:
    rows = base.DATA_D0
    if side == "INNER":
        q_d = "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
        extra_sql = base.JOIN_INNER_EXTRA
    else:
        q_d = "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
        extra_sql = base.JOIN_LEFT_EXTRA
    outcome = compiler.compile_catalog(q_d, tu_catalog())
    if not outcome.ok:
        return False, f"stage A compile failed rc={outcome.rc} {outcome.stderr[:160]}", None
    con = base.fresh_sqlite(rows, extra_sql)
    try:
        try:
            base.create_materialized(con, method, "mid", outcome.sql)
            names, raw_rows = base.execute_query(con, "SELECT * FROM mid")
            sum_row = con.execute("SELECT SUM(amount) FROM mid").fetchone()
            sum_value = sum_row[0] if sum_row is not None else None
        except sqlite3.Error as exc:
            return False, f"materialization failed: {exc}", None
        ok, reason, summary = evaluate_b03d_contract(side, names, raw_rows, sum_value)
        if summary is not None:
            summary["method"] = method
            summary["stage_a_sql"] = outcome.sql
        return ok, reason, summary
    finally:
        con.close()


def b03d_negative_mutation_checks() -> list[CheckResult]:
    """Prove the formal contract rejects every required mutation class."""
    base_rows = _B03D_EXPECTED_ROWS["INNER"]
    base_names = ["id", "_expr_0", "dept", "amount"]
    base_sum = 300
    mutations: list[tuple[str, str, list[str], list[tuple[Any, ...]], Any]] = []

    # 1. anonymous old value replaced by u.amount
    m_rows = [(r[0], r[3], r[2], r[3]) for r in base_rows]
    mutations.append(("M01-anon-uses-u-amount", "INNER", base_names, m_rows, base_sum))
    # 2. business amount uses t.amount
    m_rows = [(r[0], r[1], r[2], r[1]) for r in base_rows]
    mutations.append(("M02-business-uses-t-amount", "INNER", base_names, m_rows, 30))
    # 3. anonymous and business values swapped
    m_rows = [(r[0], r[3], r[2], r[1]) for r in base_rows]
    mutations.append(("M03-swap-anon-business", "INNER", base_names, m_rows, base_sum))
    # 4. missing anonymous slot
    mutations.append(
        (
            "M04-missing-anon-slot",
            "INNER",
            ["id", "dept", "amount"],
            [(r[0], r[2], r[3]) for r in base_rows],
            base_sum,
        )
    )
    # 5. extra anonymous column
    mutations.append(
        (
            "M05-extra-anon-column",
            "INNER",
            ["id", "_expr_0", "dept", "amount", "_expr_1"],
            [tuple(r) + (r[1],) for r in base_rows],
            base_sum,
        )
    )
    # 6. anonymous column at wrong position
    mutations.append(
        (
            "M06-anon-wrong-position",
            "INNER",
            ["id", "dept", "_expr_0", "amount"],
            [(r[0], r[2], r[1], r[3]) for r in base_rows],
            base_sum,
        )
    )
    # 7. amount:1 replaces anonymous slot
    mutations.append(
        (
            "M07-amount-shadow-identity",
            "INNER",
            ["id", "amount:1", "dept", "amount"],
            base_rows,
            base_sum,
        )
    )
    # 8. LEFT unmatched NULL changed to 0
    left = _B03D_EXPECTED_ROWS["LEFT"]
    m_left = [(r[0], r[1], r[2], 0 if r[3] is None else r[3]) for r in left]
    mutations.append(
        (
            "M08-left-null-to-zero",
            "LEFT",
            ["id", "_expr_0", "dept", "amount"],
            m_left,
            240,
        )
    )
    # 9. delete unmatched row
    mutations.append(
        (
            "M09-left-drop-unmatched-row",
            "LEFT",
            ["id", "_expr_0", "dept", "amount"],
            left[:-1],
            240,
        )
    )
    # 10. duplicate a row (must not be hidden by dict/set)
    dup_left = list(left) + [left[0]]
    mutations.append(
        (
            "M10-duplicate-row",
            "LEFT",
            ["id", "_expr_0", "dept", "amount"],
            dup_left,
            330,
        )
    )
    # 11. numeric type change (int -> float)
    m_rows = [(r[0], r[1], r[2], float(r[3]) if r[3] is not None else None) for r in left]
    mutations.append(
        (
            "M11-numeric-type-change",
            "LEFT",
            ["id", "_expr_0", "dept", "amount"],
            m_rows,
            240,
        )
    )
    # 12. swapped row order with duplicated/不同 typed identity? (extra guard)
    mutations.append(
        (
            "M12-extra-helper-columns",
            "INNER",
            ["id", "_expr_0", "dept", "amount", "_mp_expr_0"],
            [tuple(r) + (r[1],) for r in base_rows],
            base_sum,
        )
    )

    results: list[CheckResult] = []
    for case_id, side, names, rows, sum_value in mutations:
        ok, reason, _ = evaluate_b03d_contract(side, names, rows, sum_value)
        results.append(
            CheckResult(
                case_id,
                "b03d-negative-mutation",
                passed=not ok,
                detail="" if not ok else f"mutation unexpectedly accepted: {reason}",
                expected={"contract": "reject"},
                observed={"accepted": ok, "reason": reason},
            )
        )
    # Positive control: the approved layout must pass.
    ok, reason, _ = evaluate_b03d_contract(
        "INNER", base_names, base_rows, base_sum
    )
    results.append(
        CheckResult(
            "B03D-CONTRACT-POSITIVE-INNER",
            "b03d-negative-mutation",
            passed=ok,
            detail=reason,
        )
    )
    ok_l, reason_l, _ = evaluate_b03d_contract(
        "LEFT", ["id", "_expr_3", "dept", "amount"], left, 240
    )
    results.append(
        CheckResult(
            "B03D-CONTRACT-POSITIVE-LEFT",
            "b03d-negative-mutation",
            passed=ok_l,
            detail=reason_l,
        )
    )
    return results


def categorize_b03_id(case_id: str) -> str:
    if re.match(r"^D[01]-(OPEN|CLOSED)-T\d\d-C\d\d-(VIEW|CTAS)$", case_id):
        return "matrix"
    if case_id.startswith("MID-"):
        return "mid"
    if case_id.startswith("B03A-"):
        return "B03A"
    if case_id.startswith("B03B-"):
        return "B03B"
    if case_id.startswith("B03C-"):
        return "B03C"
    if case_id.startswith("B03D-"):
        return "B03D"
    if case_id.startswith("LINEAGE-AGREE-"):
        return "LINEAGE-AGREE"
    return "unknown"




# ---------------------------------------------------------------------------
# Schema-aware lineage for LINEAGE-AGREE cases
# ---------------------------------------------------------------------------


def run_lineage_doc_with_schema(
    bin_path: Path, source: str, tables: SchemaTables
) -> tuple[dict[str, Any] | None, str, str]:
    schema_text = to_schema_json(tables)
    try:
        res = subprocess.run(
            [str(bin_path), "lineage", "--json", "--schema-json", schema_text],
            input=source.encode("utf-8"),
            capture_output=True,
            timeout=base.COMPILE_TIMEOUT,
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


def run_lineage_agreement(
    compiler: SchemaCompiler,
    case_id: str,
    *,
    expected: Any,
    inline_source: str,
    source_a: str,
    source_b: str,
    extra_sql: str,
    lineage_spec: dict[str, Any],
    lineage_tables: SchemaTables,
) -> base.CaseResult:
    def lineage_runner(source: str) -> tuple[dict[str, Any] | None, str, str]:
        return run_lineage_doc_with_schema(compiler.bin_path, source, lineage_tables)

    return base.run_agreement_case(
        compiler,
        case_id,
        expected=expected,
        inline_source=inline_source,
        source_a=source_a,
        source_b=source_b,
        extra_sql=extra_sql,
        lineage_spec=lineage_spec,
        lineage_runner=lineage_runner,
    )


# ---------------------------------------------------------------------------
# Extra root-cause suite (§19)
# ---------------------------------------------------------------------------


class ExtraSuite:
    def __init__(self, compiler: SchemaCompiler, bin_path: Path) -> None:
        self.compiler = compiler
        self.bin_path = bin_path
        self.results: list[CheckResult] = []

    def add(self, result: CheckResult) -> CheckResult:
        self.results.append(result)
        return result

    def query(
        self,
        case_id: str,
        section: str,
        source: str,
        tables: SchemaTables,
        expected_names: Sequence[str],
        expected_rows: Sequence[Sequence[Any]],
        *,
        rows: list[tuple[Any, ...]] | None = None,
        ordered: bool = False,
        extra_sql: str = "",
        must_contain: Sequence[str] = (),
        forbid_contains: Sequence[str] = (),
        forbid_wildcard: bool = False,
        check: Callable[[base.CompileOutcome, list[str], list[tuple[Any, ...]]], str | None] | None = None,
    ) -> CheckResult:
        actual_rows = base.DATA_D0 if rows is None else rows
        outcome = self.compiler.compile_catalog(source, tables)
        notes: dict[str, Any] = {"tables": tables}
        if not outcome.ok:
            return self.add(
                CheckResult(
                    case_id,
                    section,
                    False,
                    f"compile failed rc={outcome.rc}: {outcome.stderr[:400]}",
                    outcome.sql,
                    notes=notes,
                )
            )
        obs_names: list[str] = []
        obs_rows: list[tuple[Any, ...]] = []
        con = base.fresh_sqlite(actual_rows, extra_sql)
        try:
            try:
                obs_names, obs_rows = base.execute_query(con, outcome.sql)
            except sqlite3.Error as exc:
                return self.add(
                    CheckResult(
                        case_id,
                        section,
                        False,
                        f"SQLite execute error: {exc}",
                        outcome.sql,
                        expected={"columns": list(expected_names), "rows": expected_rows},
                        observed={"rows": [list(r) for r in obs_rows]},
                        notes=notes,
                    )
                )
        finally:
            con.close()
        problems: list[str] = []
        status, detail = base.classify_relation(
            expected_names, expected_rows, obs_names, obs_rows, ordered
        )
        if status is not base.Status.MATCH:
            problems.append(f"{status.value}: {detail}")
        for needle in must_contain:
            if needle not in outcome.sql:
                problems.append(f"SQL missing `{needle}`")
        for needle in forbid_contains:
            if needle in outcome.sql:
                problems.append(f"SQL unexpectedly contains `{needle}`")
        if forbid_wildcard and has_wildcard_projection(outcome.sql):
            problems.append("SQL contains a wildcard projection")
        if check is not None:
            custom = check(outcome, obs_names, obs_rows)
            if custom:
                problems.append(custom)
        passed = not problems
        return self.add(
            CheckResult(
                case_id,
                section,
                passed,
                "; ".join(problems) if problems else "",
                outcome.sql,
                expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
                observed={"columns": obs_names, "rows": [list(r) for r in obs_rows]},
                notes=notes,
            )
        )

    def error(
        self,
        case_id: str,
        section: str,
        source: str,
        tables: SchemaTables,
        expected_code: str,
        *,
        rows: list[tuple[Any, ...]] | None = None,
        extra_sql: str = "",
    ) -> CheckResult:
        actual_rows = base.DATA_D0 if rows is None else rows
        outcome = self.compiler.compile_catalog(source, tables)
        passed = (
            not outcome.ok
            and outcome.rc != 0
            and f"error[{expected_code}]" in outcome.stderr
        )
        detail = ""
        if not passed:
            if outcome.ok:
                detail = "expected compile error but succeeded"
            elif outcome.rc == 0:
                detail = "expected non-zero exit"
            else:
                detail = f"expected error[{expected_code}], stderr={outcome.stderr[:300]}"
        return self.add(
            CheckResult(
                case_id,
                section,
                passed,
                detail,
                outcome.sql,
                expected={"error_code": expected_code},
                observed={"rc": outcome.rc, "stderr": outcome.stderr[:400]},
                notes={"tables": tables},
            )
        )

    def staged(
        self,
        case_id: str,
        section: str,
        source_a: str,
        source_b: str,
        tables: SchemaTables,
        mid_predicate: Callable[[list[str]], bool],
        expected_names: Sequence[str],
        expected_rows: Sequence[Sequence[Any]],
        *,
        rows: list[tuple[Any, ...]] | None = None,
        ordered: bool = False,
        extra_sql: str = "",
        methods: Sequence[str] = ("VIEW", "CTAS"),
        mid_name: str = "mid",
    ) -> CheckResult:
        actual_rows = base.DATA_D0 if rows is None else rows
        outcome_a = self.compiler.compile_catalog(source_a, tables)
        if not outcome_a.ok:
            return self.add(
                CheckResult(
                    case_id,
                    section,
                    False,
                    f"stage A compile failed rc={outcome_a.rc}: {outcome_a.stderr[:300]}",
                )
            )
        problems: list[str] = []
        notes: dict[str, Any] = {"tables": tables}
        last_obs: Any = None
        for method in methods:
            con = base.fresh_sqlite(actual_rows, extra_sql)
            try:
                try:
                    base.create_materialized(con, method, mid_name, outcome_a.sql)
                    cur = con.execute(f"SELECT * FROM {base.sqlite_quote_ident(mid_name)} LIMIT 0")
                    mid_names = [d[0] for d in cur.description or []]
                except sqlite3.Error as exc:
                    problems.append(f"{method}: materialize {mid_name} failed: {exc}")
                    continue
                notes[f"{method}_mid_columns"] = mid_names
                if not mid_predicate(mid_names):
                    problems.append(f"{method}: unexpected mid layout {mid_names}")
                mid_tables: SchemaTables = [([mid_name], mid_names)]
                out_b_schema = self.compiler.compile_catalog(source_b, mid_tables)
                if not out_b_schema.ok:
                    problems.append(
                        f"{method}: schema-aware stage B compile failed rc={out_b_schema.rc}: {out_b_schema.stderr[:240]}"
                    )
                    continue
                try:
                    s_names, s_rows = base.execute_query(con, out_b_schema.sql)
                    status, detail = base.classify_relation(
                        expected_names, expected_rows, s_names, s_rows, ordered
                    )
                    last_obs = {"columns": s_names, "rows": [list(r) for r in s_rows]}
                    notes[f"{method}_sql_b"] = out_b_schema.sql
                    notes[f"{method}_sql_a"] = outcome_a.sql
                    if status is not base.Status.MATCH:
                        problems.append(f"{method}: schema-aware stage B {status.value}: {detail}")
                except sqlite3.Error as exc:
                    problems.append(f"{method}: schema-aware stage B execute failed: {exc}")
                    continue
                # Cross-check: schema-unaware consumer over the schema-aware product.
                plain_b = self.compiler.compile_no_schema(source_b)
                if not plain_b.ok:
                    problems.append(
                        f"{method}: schema-unaware stage B compile failed rc={plain_b.rc}: {plain_b.stderr[:200]}"
                    )
                    continue
                try:
                    p_names, p_rows = base.execute_query(con, plain_b.sql)
                    p_status, p_detail = base.classify_relation(
                        expected_names, expected_rows, p_names, p_rows, ordered
                    )
                    notes[f"{method}_plain_sql_b"] = plain_b.sql
                    if p_status is not base.Status.MATCH:
                        problems.append(
                            f"{method}: schema-unaware stage B {p_status.value}: {p_detail}"
                        )
                except sqlite3.Error as exc:
                    problems.append(f"{method}: schema-unaware stage B execute failed: {exc}")
            finally:
                con.close()
        return self.add(
            CheckResult(
                case_id,
                section,
                not problems,
                "; ".join(problems),
                outcome_a.sql,
                expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
                observed=last_obs,
                notes=notes,
            )
        )

    def pair(
        self,
        case_id: str,
        section: str,
        source_a: str,
        source_b: str,
        tables_a: SchemaTables,
        tables_b: SchemaTables,
        *,
        rows: list[tuple[Any, ...]] | None = None,
        extra_sql: str = "",
        expect_same_sql: bool = False,
        compare_by_name: bool = False,
    ) -> CheckResult:
        actual_rows = base.DATA_D0 if rows is None else rows
        out_a = self.compiler.compile_catalog(source_a, tables_a)
        out_b = self.compiler.compile_catalog(source_b, tables_b)
        problems: list[str] = []
        if not out_a.ok:
            problems.append(f"source A compile failed rc={out_a.rc}: {out_a.stderr[:200]}")
        if not out_b.ok:
            problems.append(f"source B compile failed rc={out_b.rc}: {out_b.stderr[:200]}")
        if problems:
            return self.add(CheckResult(case_id, section, False, "; ".join(problems)))
        res: dict[str, Any] = {}
        for key, outcome in (("A", out_a), ("B", out_b)):
            con = base.fresh_sqlite(actual_rows, extra_sql)
            try:
                try:
                    names, table_rows = base.execute_query(con, outcome.sql)
                except sqlite3.Error as exc:
                    problems.append(f"{key} SQLite error: {exc}")
                    continue
                res[key] = {"columns": names, "rows": table_rows}
            finally:
                con.close()
        if len(res) == 2:
            if compare_by_name:
                cols_a = res["A"]["columns"]
                cols_b = res["B"]["columns"]
                if sorted(cols_a) != sorted(cols_b):
                    problems.append(f"column name sets differ: {cols_a} vs {cols_b}")
                else:
                    order = [cols_b.index(c) for c in cols_a]
                    rows_b = [
                        tuple(row[i] for i in order) for row in res["B"]["rows"]
                    ]
                    if Counter(base.typed_row(r) for r in res["A"]["rows"]) != Counter(
                        base.typed_row(r) for r in rows_b
                    ):
                        problems.append(
                            "row multisets differ after name alignment: "
                            f"{res['A']['rows']} vs {res['B']['rows']}"
                        )
            elif res["A"]["columns"] != res["B"]["columns"]:
                problems.append(
                    f"column names differ: {res['A']['columns']} vs {res['B']['columns']}"
                )
            elif Counter(base.typed_row(r) for r in res["A"]["rows"]) != Counter(
                base.typed_row(r) for r in res["B"]["rows"]
            ):
                problems.append(
                    f"row multisets differ: {res['A']['rows']} vs {res['B']['rows']}"
                )
            if expect_same_sql and canonical_projection(out_a.sql) != canonical_projection(out_b.sql):
                problems.append(
                    "normalized SQL differs: "
                    f"{canonical_projection(out_a.sql)!r} vs {canonical_projection(out_b.sql)!r}"
                )
        return self.add(
            CheckResult(
                case_id,
                section,
                not problems,
                "; ".join(problems),
                out_a.sql,
                observed=json_safe(res),
                notes={"sql_a": out_a.sql, "sql_b": out_b.sql},
            )
        )


def reference_relation(
    rows: list[tuple[Any, ...]],
    t: base.TOp,
    c: base.Consumer,
    extra_sql: str = "",
) -> tuple[list[str], list[tuple[Any, ...]]]:
    con = base.fresh_sqlite(rows, extra_sql)
    try:
        return base.execute_query(con, base.reference_sql(t, c))
    finally:
        con.close()


def run_extra_suite(compiler: SchemaCompiler, bin_path: Path) -> list[CheckResult]:
    suite = ExtraSuite(compiler, bin_path)
    D0 = base.DATA_D0
    D1 = base.DATA_D1

    # ---- 1. Schema column order / renamed fields -----------------------
    suite.query(
        "EXTRA-ORDER-01",
        "schema-order",
        "from t\nselect {*}\n",
        [(["t"], ["dept", "amount", "id"])],
        ("dept", "amount", "id"),
        [("A", 9, 1), ("A", 2, 2), ("B", 13, 3), ("B", 6, 4)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-ORDER-02",
        "schema-order",
        "from t\nderive {amount = amount * 2}\n",
        [(["t"], ["dept", "amount", "id"])],
        ("dept", "amount", "id"),
        [("A", 18, 1), ("A", 4, 2), ("B", 26, 3), ("B", 12, 4)],
        must_contain=("amount * 2 AS amount",),
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-ORDER-03",
        "schema-order",
        "from t\nselect {x = id, y = dept}\n",
        t_catalog(),
        ("x", "y"),
        [(1, "A"), (2, "A"), (3, "B"), (4, "B")],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-ORDER-04",
        "schema-order",
        "from t\nselect {id, amount}\n",
        [(["t"], ["dept", "amount", "id"])],
        ("id", "amount"),
        [(1, 9), (2, 2), (3, 13), (4, 6)],
        forbid_wildcard=True,
    )

    # ---- 2. Multi-column overwrite / same-group derive scoping --------
    suite.query(
        "EXTRA-OVERWRITE-MULTI",
        "overwrite",
        "from t\nderive {amount = amount * 2, id = id + 1}\n",
        t_catalog(),
        ("id", "amount", "dept"),
        [(2, 18, "A"), (3, 4, "A"), (4, 26, "B"), (5, 12, "B")],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-MIXED",
        "overwrite",
        "from t\nderive {amount = amount * 2, bonus = amount + 1}\n",
        t_catalog(),
        ("id", "amount", "dept", "bonus"),
        [(1, 18, "A", 10), (2, 4, "A", 3), (3, 26, "B", 14), (4, 12, "B", 7)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-MIXED-SWAPPED",
        "overwrite",
        "from t\nderive {bonus = amount + 1, amount = amount * 2}\n",
        t_catalog(),
        ("id", "amount", "dept", "bonus"),
        [(1, 18, "A", 10), (2, 4, "A", 3), (3, 26, "B", 14), (4, 12, "B", 7)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-TUPLE",
        "overwrite",
        "from t\nderive {amount = amount * 2, other = amount + 1}\nselect {amount, other}\n",
        t_catalog(),
        ("amount", "other"),
        [(18, 10), (4, 3), (26, 14), (12, 7)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-SEPARATE",
        "overwrite",
        "from t\nderive {amount = amount * 2}\nderive {other = amount + 1}\nselect {amount, other}\n",
        t_catalog(),
        ("amount", "other"),
        [(18, 19), (4, 5), (26, 27), (12, 13)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-NOCHAIN",
        "overwrite",
        "from t\nderive {amount = amount + 100, other = amount + 1}\nselect {amount, other}\n",
        t_catalog(),
        ("amount", "other"),
        [(109, 10), (102, 3), (113, 14), (106, 7)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-NEW-ALIAS-CHAIN",
        "overwrite",
        "from employees\nderive {a = salary + 100, b = a * 2}\nselect {a, b}\n",
        table_catalog("employees", ["id", "salary", "name"]),
        ("a", "b"),
        [(110, 220), (120, 240)],
        rows=[],
        extra_sql=(
            "CREATE TABLE employees (id INTEGER, salary INTEGER, name TEXT);\n"
            "INSERT INTO employees VALUES (1, 10, 'a'), (2, 20, 'b');\n"
        ),
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-OVERWRITE-WILDCARD-EXPR",
        "overwrite",
        "from t\nselect {*, amount = amount * 2}\n",
        t_catalog(),
        ("id", "_expr_0", "dept", "amount"),
        [(1, 9, "A", 18), (2, 2, "A", 4), (3, 13, "B", 26), (4, 6, "B", 12)],
        forbid_wildcard=True,
        check=lambda outcome, names, rows: None
        if (
            len(names) == 4
            and names[0] == "id"
            and re.fullmatch(r"_expr_[0-9]+", names[1]) is not None
            and names[2] == "dept"
            and names[3] == "amount"
        )
        else f"unexpected T06 layout {names}",
    )

    # ---- 3. Qualified old/new sources and explicit select diagnostics --
    suite.query(
        "EXTRA-QUALIFIED-OLD-NEW",
        "qualified-source",
        "from t\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n",
        t_catalog(),
        ("old", "new"),
        [(9, 18), (2, 4), (13, 26), (6, 12)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-QUALIFIED-OLD-NEW-ID",
        "qualified-source",
        "from t\nderive {amount = amount * 2}\nselect {id, old = t.amount, new = amount}\n",
        t_catalog(),
        ("id", "old", "new"),
        [(1, 9, 18), (2, 2, 4), (3, 13, 26), (4, 6, 12)],
        forbid_wildcard=True,
    )
    suite.error(
        "EXTRA-EXPLICIT-SELECT-DIAG",
        "qualified-source",
        "from t\nselect {id, amount}\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n",
        t_catalog(),
        "undefined_ident",
    )
    suite.error(
        "EXTRA-EXPLICIT-SELECT-DIAG-CLOSED",
        "qualified-source",
        "from t\nselect {id, amount, dept}\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n",
        t_catalog(),
        "undefined_ident",
    )
    suite.query(
        "EXTRA-EXPLICIT-SELECT-OVERWRITE-OK",
        "qualified-source",
        "from t\nselect {id, amount, dept}\nderive {amount = amount * 2}\n",
        t_catalog(),
        ("id", "amount", "dept"),
        [(1, 18, "A"), (2, 4, "A"), (3, 26, "B"), (4, 12, "B")],
        forbid_wildcard=True,
    )

    # ---- 4. Window splitting and sort/take ----------------------------
    t07 = base.T_BY_CODE["T07"]
    t08 = base.T_BY_CODE["T08"]
    c01 = base.C_BY_CODE["C01"]
    c02 = base.C_BY_CODE["C02"]
    ref_names_07, ref_rows_07 = reference_relation(D0, t07, c01)
    suite.query(
        "EXTRA-WINDOW-T07-INLINE",
        "window-sort-take",
        "from t\n" + t07.prql + c01.prql,
        t_catalog(),
        ref_names_07,
        ref_rows_07,
        extra_sql="",
        forbid_wildcard=True,
    )
    ref_names_08, ref_rows_08 = reference_relation(D1, t08, c02)
    suite.query(
        "EXTRA-WINDOW-T08-INLINE",
        "window-sort-take",
        "from t\n" + t08.prql + c02.prql,
        t_catalog(),
        ref_names_08,
        ref_rows_08,
        rows=D1,
        forbid_wildcard=True,
    )
    window_split_source = "from t\n" + t07.prql
    window_split_ref_sql = (
        "WITH a AS (SELECT id, dept, ROW_NUMBER() OVER (ORDER BY id) AS amount FROM t) "
        "SELECT id, amount FROM a WHERE amount > 0 ORDER BY amount DESC LIMIT 2"
    )
    ref_con = base.fresh_sqlite(D0)
    try:
        ws_names, ws_rows = base.execute_query(ref_con, window_split_ref_sql)
    finally:
        ref_con.close()
    suite.staged(
        "EXTRA-WINDOW-SPLIT",
        "window-sort-take",
        window_split_source,
        "from mid\nsort {-amount}\ntake 2\nselect {id, amount}\n",
        t_catalog(),
        lambda names: names == ["id", "amount", "dept"],
        ws_names,
        ws_rows,
        ordered=True,
    )
    suite.query(
        "EXTRA-WINDOW-FILTER-OLD-NEW",
        "window-sort-take",
        "from t\nsort id\nderive {r = row_number this}\nfilter amount > 5\nselect {id, r}\n",
        t_catalog(),
        ("id", "r"),
        [(1, 1), (3, 3), (4, 4)],
        forbid_wildcard=True,
        forbid_contains=("_mp_expr_",),
    )
    suite.query(
        "EXTRA-WINDOW-LAG-OLD",
        "window-sort-take",
        "from t\nsort id\nderive {amount = lag 1 amount}\n",
        t_catalog(),
        ("id", "amount", "dept"),
        [(1, None, "A"), (2, 9, "A"), (3, 2, "B"), (4, 13, "B")],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-SORT-TAKE-DERIVE",
        "window-sort-take",
        "from t\nsort {-amount}\ntake 3\nderive {amount = amount * 2}\n",
        t_catalog(),
        ("id", "amount", "dept"),
        [(3, 26, "B"), (1, 18, "A"), (4, 12, "B")],
        ordered=True,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-TAKE-FILTER",
        "window-sort-take",
        "from t\nsort id\ntake 2\nfilter amount > 5\n",
        t_catalog(),
        ("id", "amount", "dept"),
        [(1, 9, "A")],
        ordered=True,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-SORT-TAKE-CLOSED",
        "window-sort-take",
        "from t\nselect {id, amount, dept}\nsort amount\ntake 2\nselect {id, amount}\n",
        t_catalog(),
        ("id", "amount"),
        [(2, 2), (4, 6)],
        ordered=True,
        forbid_wildcard=True,
    )

    # ---- 5. JOIN variants --------------------------------------------
    suite.query(
        "EXTRA-JOIN-INNER-MATCHED",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.id, amt = u.amount}\n",
        tu_catalog(),
        ("id", "amt"),
        [(1, 90), (2, 20), (3, 130), (4, 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-LEFT-ALL-MATCHED",
        "join",
        "from t\njoin side:left u (t.id == u.k)\nselect {t.id, amt = u.amount}\n",
        tu_catalog(),
        ("id", "amt"),
        [(1, 90), (2, 20), (3, 130), (4, 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-LEFT-UNMATCHED-NULL",
        "join",
        "from t\njoin side:left u (t.id == u.k)\nselect {t.id, amt = u.amount}\n",
        tu_catalog(),
        ("id", "amt"),
        [(1, 90), (2, 20), (3, 130), (4, None)],
        extra_sql=base.JOIN_LEFT_EXTRA,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-LEFT-NULL-RIGHT-VALUE",
        "join",
        "from t\njoin side:left u (t.id == u.k)\nselect {t.id, amt = u.amount}\n",
        tu_catalog(),
        ("id", "amt"),
        [(1, 90), (2, None), (3, 130), (4, None)],
        extra_sql=(
            "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
            "INSERT INTO u VALUES (1, 90), (2, NULL), (3, 130);\n"
        ),
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-DUPLICATE-RIGHT",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.id, amt = u.amount}\n",
        tu_catalog(),
        ("id", "amt"),
        [(1, 90), (1, 91), (2, 20), (4, 60)],
        extra_sql=(
            "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
            "INSERT INTO u VALUES (1, 90), (1, 91), (2, 20), (4, 60);\n"
        ),
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-SELF-QUALIFIED",
        "join",
        "from a=t\njoin b=t (a.id == b.id)\nselect {a.id, old = a.amount, new = b.amount}\n",
        t_catalog(),
        ("id", "old", "new"),
        [(1, 9, 9), (2, 2, 2), (3, 13, 13), (4, 6, 6)],
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-SELF-OVERWRITE-AGG",
        "join",
        "from a=t\njoin b=t (a.id == b.id)\nselect {a.id, amount = b.amount}\naggregate {s = sum amount}\n",
        t_catalog(),
        ("s",),
        [(30,)],
        forbid_wildcard=True,
    )

    def join_mid_shape_expected(side: str, old_amount_col: int = 1) -> Callable:
        def check(outcome, names, rows):
            if not (
                len(names) == 4
                and names[0] == "id"
                and re.fullmatch(r"_expr_[0-9]+", names[1]) is not None
                and names[2] == "dept"
                and names[3] == "amount"
            ):
                return f"unexpected layout {names}"
            return None

        return check

    suite.query(
        "EXTRA-JOIN-PARTIAL-LEFT-SCHEMA",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
        t_catalog(),
        ("id", "_expr_0", "dept", "amount"),
        [(1, 9, "A", 90), (2, 2, "A", 20), (3, 13, "B", 130), (4, 6, "B", 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        forbid_wildcard=True,
        check=join_mid_shape_expected("INNER"),
    )

    def check_right_schema_only(outcome, names, rows):
        if names != ["id", "amount", "dept", "amount"]:
            return f"unexpected positions {names}"
        expected = sorted([(1, 9, "A", 90), (2, 2, "A", 20), (3, 13, "B", 130), (4, 6, "B", 60)])
        if sorted([tuple(r) for r in rows]) != expected:
            return f"unexpected rows {rows}"
        return None

    suite.query(
        "EXTRA-JOIN-PARTIAL-RIGHT-SCHEMA",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
        [(["u"], list(U_COLS))],
        ("id", "amount", "dept", "amount"),
        [(1, 9, "A", 90), (2, 2, "A", 20), (3, 13, "B", 130), (4, 6, "B", 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        check=check_right_schema_only,
    )
    suite.query(
        "EXTRA-JOIN-BOTH-SCHEMA-EXPANDED",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
        tu_catalog(),
        ("id", "_expr_0", "dept", "amount"),
        [(1, 9, "A", 90), (2, 2, "A", 20), (3, 13, "B", 130), (4, 6, "B", 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        forbid_wildcard=True,
        check=join_mid_shape_expected("INNER"),
    )
    suite.query(
        "EXTRA-JOIN-BOTH-SCHEMA-WHERE-BINDING",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\nfilter amount > 100\nselect {id, amount}\n",
        tu_catalog(),
        ("id", "amount"),
        [(3, 130)],
        extra_sql=base.JOIN_INNER_EXTRA,
        forbid_wildcard=True,
    )
    suite.query(
        "EXTRA-JOIN-NO-SCHEMA",
        "join",
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
        [],
        ("id", "amount", "dept", "amount"),
        [(1, 9, "A", 90), (2, 2, "A", 20), (3, 13, "B", 130), (4, 6, "B", 60)],
        extra_sql=base.JOIN_INNER_EXTRA,
        check=check_right_schema_only,
    )

    # ---- 6. Special user identifiers (never inferred as helpers) ------
    special_extra = (
        'CREATE TABLE special (id INTEGER, amount INTEGER, "_expr_0" INTEGER, '
        '"_mp_expr_0" INTEGER, "price:usd" INTEGER, "amount:1" INTEGER, '
        '"_mp_expr_0:1" INTEGER);\n'
        "INSERT INTO special VALUES (1, 9, 111, 222, 333, 444, 555), "
        "(2, 20, 112, 223, 334, 445, 556);\n"
    )
    special_cols = [
        "id",
        "amount",
        "_expr_0",
        "_mp_expr_0",
        "price:usd",
        "amount:1",
        "_mp_expr_0:1",
    ]
    special_tables = table_catalog("special", special_cols)
    suite.query(
        "EXTRA-SPECIAL-SELECT",
        "special-names",
        "from special\nselect {`_expr_0`, `_mp_expr_0`, `price:usd`, `amount:1`, `_mp_expr_0:1`, id}\n",
        special_tables,
        ("_expr_0", "_mp_expr_0", "price:usd", "amount:1", "_mp_expr_0:1", "id"),
        [(111, 222, 333, 444, 555, 1), (112, 223, 334, 445, 556, 2)],
        rows=[],
        extra_sql=special_extra,
        forbid_wildcard=True,
    )

    def check_special_wildcard(outcome, names, rows):
        if len(names) != 8:
            return f"expected 8 columns, got {names}"
        if not (
            names[0] == "id"
            and re.fullmatch(r"_expr_[0-9]+", names[1]) is not None
            and names[1] not in special_cols
            and names[2:] == ["_expr_0", "_mp_expr_0", "price:usd", "amount:1", "_mp_expr_0:1", "amount"]
        ):
            return f"unexpected layout {names}"
        expected = sorted(
            [
                (1, 9, 111, 222, 333, 444, 555, 1),
                (2, 20, 112, 223, 334, 445, 556, 2),
            ]
        )
        if sorted([tuple(r) for r in rows]) != expected:
            return f"unexpected rows {rows}"
        return None

    suite.query(
        "EXTRA-SPECIAL-WILDCARD-OVERWRITE",
        "special-names",
        "from special\nselect {*, amount = id}\n",
        special_tables,
        ("id", "_expr_1", "_expr_0", "_mp_expr_0", "price:usd", "amount:1", "_mp_expr_0:1", "amount"),
        [(1, 9, 111, 222, 333, 444, 555, 1), (2, 20, 112, 223, 334, 445, 556, 2)],
        rows=[],
        extra_sql=special_extra,
        forbid_wildcard=True,
        check=check_special_wildcard,
    )
    suite.query(
        "EXTRA-SPECIAL-WINDOW-OVERWRITE",
        "special-names",
        "from special\nsort id\nderive {amount = row_number this}\n",
        special_tables,
        tuple(special_cols),
        [(1, 1, 111, 222, 333, 444, 555), (2, 2, 112, 223, 334, 445, 556)],
        rows=[],
        extra_sql=special_extra,
        forbid_wildcard=True,
    )
    suite.error(
        "EXTRA-SPECIAL-UNKNOWN-LOOKALIKE-1",
        "special-names",
        "from special\nselect {`_expr_1`}\n",
        special_tables,
        "undefined_ident",
        rows=[],
        extra_sql=special_extra,
    )
    suite.error(
        "EXTRA-SPECIAL-UNKNOWN-LOOKALIKE-2",
        "special-names",
        "from special\nselect {`_mp_expr_9`}\n",
        special_tables,
        "undefined_ident",
        rows=[],
        extra_sql=special_extra,
    )
    suite.error(
        "EXTRA-SPECIAL-UNKNOWN-LOOKALIKE-3",
        "special-names",
        "from special\nselect {`_expr_0:1`}\n",
        special_tables,
        "undefined_ident",
        rows=[],
        extra_sql=special_extra,
    )
    suite.query(
        "EXTRA-SPECIAL-WHITESPACE-NAME",
        "special-names",
        "from w\nselect {` `}\n",
        table_catalog("w", [" "]),
        (" ",),
        [("z",)],
        rows=[],
        extra_sql='CREATE TABLE w (" " TEXT);\nINSERT INTO w VALUES (\'z\');\n',
        forbid_wildcard=True,
    )

    # ---- 7. Edge datasets --------------------------------------------
    edge_datasets: dict[str, list[tuple[Any, ...]]] = {
        "EMPTY": [],
        "SINGLE-ZERO": [(7, 0, "A")],
        "NULLS": [(1, None, None), (2, 3, "B"), (3, None, "A")],
        "DUPLICATES": [(1, 5, "A"), (1, 5, "A"), (2, -3, "B")],
        "NEG-ZERO": [(1, -5, "A"), (2, 0, "B"), (3, 0, "B")],
        "BIG-INTS": [(1, 10**12, "A"), (2, -(10**12), "B"), (3, 2**53 + 1, "C")],
    }
    for name, edge_rows in edge_datasets.items():
        exp_mul = [
            (r[0], None if r[1] is None else r[1] * 2) for r in edge_rows
        ]
        suite.query(
            f"EXTRA-EDGE-{name}-DERIVE",
            "edge-datasets",
            "from t\nderive {amount = amount * 2}\nselect {id, amount}\n",
            t_catalog(),
            ("id", "amount"),
            exp_mul,
            rows=edge_rows,
            forbid_wildcard=True,
        )
        exp_sel = [(r[0], r[0], r[2]) for r in edge_rows]
        suite.query(
            f"EXTRA-EDGE-{name}-OVERWRITE-BINDING",
            "edge-datasets",
            "from t\nselect {*, amount = id}\nselect {id, amount, dept}\n",
            t_catalog(),
            ("id", "amount", "dept"),
            exp_sel,
            rows=edge_rows,
            forbid_wildcard=True,
        )
        vals = [
            None if r[1] is None else r[1] * 2 for r in edge_rows if r[1] is not None
        ]
        total = sum(vals) if vals else 0
        suite.query(
            f"EXTRA-EDGE-{name}-AGG",
            "edge-datasets",
            "from t\nderive {amount = amount * 2}\naggregate {s = sum amount}\n",
            t_catalog(),
            ("s",),
            [(total,)],
            rows=edge_rows,
            forbid_wildcard=True,
        )
        exp_filter = [
            (r[0], r[1]) for r in edge_rows if r[1] is not None and r[1] > 0
        ]
        suite.query(
            f"EXTRA-EDGE-{name}-FILTER",
            "edge-datasets",
            "from t\nfilter amount > 0\nselect {id, amount}\n",
            t_catalog(),
            ("id", "amount"),
            exp_filter,
            rows=edge_rows,
            forbid_wildcard=True,
        )

    # ---- 8. Metamorphic relations ------------------------------------
    suite.pair(
        "EXTRA-META-DERIVE-EXPLICIT-EQUIV",
        "metamorphic",
        "from t\nderive {amount = amount * 2}\n",
        "from t\nselect {id, amount = amount * 2, dept}\n",
        t_catalog(),
        t_catalog(),
        expect_same_sql=True,
    )
    suite.pair(
        "EXTRA-META-PROJECTION-EQUIV",
        "metamorphic",
        "from t\nselect {*, amount = id}\nselect {id, amount, dept}\n",
        "from t\nselect {id, amount = id, dept}\n",
        t_catalog(),
        t_catalog(),
    )
    suite.pair(
        "EXTRA-META-LET-INLINE-EQUIV",
        "metamorphic",
        "let q = (\nfrom t\nderive {amount = amount * 2}\n)\nfrom q\naggregate {s = sum amount}\n",
        "from t\nderive {amount = amount * 2}\naggregate {s = sum amount}\n",
        t_catalog(),
        t_catalog(),
    )
    suite.pair(
        "EXTRA-META-SCHEMA-ORDER-INVARIANCE",
        "metamorphic",
        "from t\nselect {id, amount}\n",
        "from t\nselect {id, amount}\n",
        t_catalog(),
        [(["t"], ["dept", "amount", "id"])],
    )
    suite.pair(
        "EXTRA-META-SCHEMA-ORDER-WILDCARD-SAME-ROWS",
        "metamorphic",
        "from t\nselect {*}\n",
        "from t\nselect {*}\n",
        t_catalog(),
        [(["t"], ["dept", "amount", "id"])],
        expect_same_sql=False,
        compare_by_name=True,
    )

    # ---- 9. B03-specific staged handoff and anonymous preservation ----
    b03d_q = "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    suite.staged(
        "EXTRA-B03D-INNER-MID-ANON",
        "b03-extras",
        b03d_q,
        "from mid\naggregate {s = sum amount}\n",
        tu_catalog(),
        lambda names: len(names) == 4
        and names[0] == "id"
        and re.fullmatch(r"_expr_[0-9]+", names[1]) is not None
        and names[2] == "dept"
        and names[3] == "amount",
        ("s",),
        [(300,)],
        extra_sql=base.JOIN_INNER_EXTRA,
    )
    suite.staged(
        "EXTRA-B03D-LEFT-MID-ANON",
        "b03-extras",
        "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
        "from mid\naggregate {s = sum amount}\n",
        tu_catalog(),
        lambda names: len(names) == 4
        and names[0] == "id"
        and re.fullmatch(r"_expr_[0-9]+", names[1]) is not None
        and names[2] == "dept"
        and names[3] == "amount",
        ("s",),
        [(240,)],
        extra_sql=base.JOIN_LEFT_EXTRA,
    )

    # B03-B complete three-stage handoff with verified intermediate schemas.
    rows5 = [(1, 10, "A"), (2, 20, "A"), (3, 30, "A"), (4, 40, "A"), (5, 50, "A")]
    q1 = "from t\nsort id\nderive {r = row_number this}\nselect {id, r}\n"
    q2 = "from a\nfilter r > 0\nsort {-id}\nderive {r = row_number this}\nfilter r == 1\n"
    q3 = "from b\nfilter r == 1\nselect {id, r}\n"
    problems: list[str] = []
    notes: dict[str, Any] = {}
    con = base.fresh_sqlite(rows5)
    try:
        out1 = compiler.compile_catalog(q1, t_catalog())
        if not out1.ok:
            problems.append(f"q1 compile failed rc={out1.rc}")
        else:
            base.create_materialized(con, "VIEW", "a", out1.sql)
            cur_a = con.execute("SELECT * FROM a LIMIT 0")
            names_a = [d[0] for d in cur_a.description or []]
            notes["a_columns"] = names_a
            if names_a != ["id", "r"]:
                problems.append(f"a layout {names_a}")
            out2 = compiler.compile_catalog(q2, [(["a"], names_a)])
            if not out2.ok:
                problems.append(f"q2 compile failed rc={out2.rc}: {out2.stderr[:200]}")
            else:
                base.create_materialized(con, "VIEW", "b", out2.sql)
                cur_b = con.execute("SELECT * FROM b LIMIT 0")
                names_b = [d[0] for d in cur_b.description or []]
                notes["b_columns"] = names_b
                if names_b != ["id", "r"]:
                    problems.append(f"b layout {names_b}")
                out3 = compiler.compile_catalog(q3, [(["b"], names_b)])
                if not out3.ok:
                    problems.append(f"q3 compile failed rc={out3.rc}: {out3.stderr[:200]}")
                else:
                    names3, rows3 = base.execute_query(con, out3.sql)
                    notes["stage3"] = {"columns": names3, "rows": [list(r) for r in rows3]}
                    if names3 != ["id", "r"] or [tuple(r) for r in rows3] != [(5, 1)]:
                        problems.append(f"stage3 result {names3} {rows3}")
                # Schema-unaware pure consumer over stage-2 mid b (b layout is canonical).
                plain_q3 = compiler.compile_no_schema(q3)
                if not plain_q3.ok:
                    problems.append(f"plain q3 compile rc={plain_q3.rc}")
                else:
                    pn, pr = base.execute_query(con, plain_q3.sql)
                    if pn != ["id", "r"] or [tuple(r) for r in pr] != [(5, 1)]:
                        problems.append(f"plain q3 result {pn} {pr}")
    finally:
        con.close()
    suite.add(
        CheckResult(
            "EXTRA-B03B-STAGED-HANDOFF",
            "b03-extras",
            not problems,
            "; ".join(problems),
            notes=notes,
        )
    )
    con = base.fresh_sqlite(rows5)
    try:
        plain_problems: list[str] = []
        out1 = compiler.compile_catalog(q1, t_catalog())
        if out1.ok:
            base.create_materialized(con, "VIEW", "a", out1.sql)
            cur = con.execute("SELECT * FROM a LIMIT 0")
            names_a = [d[0] for d in cur.description or []]
        else:
            names_a = []
            plain_problems.append("q1 recompile failed")
        plain_select = compiler.compile_no_schema("from a\nselect {id, r}\n")
        if not plain_select.ok:
            plain_problems.append(f"plain stage1 consumer compile rc={plain_select.rc}")
        else:
            pn, pr = base.execute_query(con, plain_select.sql)
            expected_pr = [(i, i) for i in range(1, 6)]
            if pn != ["id", "r"] or sorted(pr) != expected_pr:
                plain_problems.append(f"plain stage1 consumer result {pn} {pr}")
        suite.add(
            CheckResult(
                "EXTRA-B03B-PLAIN-CONSUMER-OVER-A",
                "b03-extras",
                not plain_problems,
                "; ".join(plain_problems),
                notes={"a_columns": names_a},
            )
        )
    finally:
        con.close()

    return suite.results


# ---------------------------------------------------------------------------
# CLI schema input diagnostic matrix
# ---------------------------------------------------------------------------


def run_cli(bin_path: Path, args: Sequence[str], stdin_text: str = "") -> tuple[int, str, str]:
    try:
        res = subprocess.run(
            [str(bin_path), *args],
            input=stdin_text.encode("utf-8"),
            capture_output=True,
            timeout=base.COMPILE_TIMEOUT,
            check=False,
        )
        return (
            res.returncode,
            res.stdout.decode("utf-8", "replace"),
            res.stderr.decode("utf-8", "replace"),
        )
    except subprocess.TimeoutExpired:
        return 124, "", "command timed out"
    except OSError as exc:
        return 127, "", f"failed to launch: {exc}"


def run_cli_diagnostics(bin_path: Path) -> list[CheckResult]:
    results: list[CheckResult] = []
    valid_t_json = to_schema_json(t_catalog())

    def record(
        case_id: str,
        args: Sequence[str],
        stdin_text: str,
        expected_rc: int,
        *,
        stderr_has: Sequence[str] = (),
        stderr_lacks: Sequence[str] = (),
        stdout_has: Sequence[str] = (),
        stdout_lacks: Sequence[str] = (),
        desc: str = "",
    ) -> None:
        rc, out, err = run_cli(bin_path, args, stdin_text)
        problems: list[str] = []
        if rc != expected_rc:
            problems.append(f"rc={rc}, expected {expected_rc}")
        for needle in stderr_has:
            if needle not in err:
                problems.append(f"stderr missing `{needle}`")
        for needle in stderr_lacks:
            if needle in err:
                problems.append(f"stderr unexpectedly contains `{needle}`")
        for needle in stdout_has:
            if needle not in out:
                problems.append(f"stdout missing `{needle}`")
        for needle in stdout_lacks:
            if needle in out:
                problems.append(f"stdout unexpectedly contains `{needle}`")
        results.append(
            CheckResult(
                case_id,
                "cli-diagnostics",
                not problems,
                "; ".join(problems) if problems else desc,
                out if len(out) < 400 else out[:400] + "...",
                expected={"rc": expected_rc},
                observed={"rc": rc, "stderr": err[:500], "stdout": out[:500]},
                notes={"argv": list(args)},
            )
        )

    compile_base = ["compile", "--target", "sql.sqlite", "--no-signature"]

    # Option-level failures
    record(
        "DIAG-MISSING-VALUE",
        [*compile_base, "--schema-json"],
        "from t\nselect {id}\n",
        2,
        stderr_has=("missing value for `--schema-json`",),
    )
    record(
        "DIAG-EMPTY-VALUE",
        [*compile_base, "--schema-json="],
        "from t\nselect {id}\n",
        2,
        stderr_has=("invalid `--schema-json`", "invalid_schema"),
    )
    record(
        "DIAG-DUPLICATE-SEPARATE",
        [*compile_base, "--schema-json", valid_t_json, "--schema-json", valid_t_json],
        "from t\nselect {id}\n",
        2,
        stderr_has=("duplicate option `--schema-json`",),
    )
    record(
        "DIAG-DUPLICATE-EQUALS",
        [*compile_base, "--schema-json=" + valid_t_json, "--schema-json", valid_t_json],
        "from t\nselect {id}\n",
        2,
        stderr_has=("duplicate option `--schema-json`",),
    )

    # Structural validation failures through the real CLI
    invalid_schema_cases: list[tuple[str, str, str]] = [
        ("DIAG-MALFORMED-JSON", "{", "invalid schema JSON"),
        ("DIAG-ROOT-NOT-OBJECT", "[]", "root must be an object"),
        ("DIAG-MISSING-TABLES", "{}", "must contain `tables`"),
        ("DIAG-UNKNOWN-ROOT-KEY", '{"tables":[],"x":1}', "unknown key `x`"),
        ("DIAG-TABLES-WRONG-TYPE", '{"tables":{}}', "`tables` in schema JSON must be an array"),
        ("DIAG-ENTRY-NOT-OBJECT", '{"tables":[[]]}', "must be an object"),
        (
            "DIAG-ENTRY-EXTRA-KEY",
            '{"tables":[{"path":["t"],"columns":["id"],"x":1}]}',
            "unknown key `x`",
        ),
        ("DIAG-MISSING-PATH", '{"tables":[{"columns":["id"]}]}', "missing `path`"),
        ("DIAG-MISSING-COLUMNS", '{"tables":[{"path":["t"]}]}', "missing `columns`"),
        (
            "DIAG-PATH-WRONG-TYPE",
            '{"tables":[{"path":"t","columns":["id"]}]}',
            "must be an array of strings",
        ),
        (
            "DIAG-PATH-ITEM-WRONG-TYPE",
            '{"tables":[{"path":[1],"columns":["id"]}]}',
            "must be a string",
        ),
        (
            "DIAG-COLUMNS-WRONG-TYPE",
            '{"tables":[{"path":["t"],"columns":"id"}]}',
            "must be an array of strings",
        ),
        (
            "DIAG-COLUMNS-ITEM-WRONG-TYPE",
            '{"tables":[{"path":["t"],"columns":[1]}]}',
            "must be a string",
        ),
        (
            "DIAG-EMPTY-PATH",
            '{"tables":[{"path":[],"columns":["id"]}]}',
            "path must not be empty",
        ),
        (
            "DIAG-EMPTY-PATH-SEGMENT",
            '{"tables":[{"path":["a",""],"columns":["id"]}]}',
            "must not be empty",
        ),
        (
            "DIAG-EMPTY-COLUMNS",
            '{"tables":[{"path":["t"],"columns":[]}]}',
            "must declare at least one column",
        ),
        (
            "DIAG-EMPTY-COLUMN-NAME",
            '{"tables":[{"path":["t"],"columns":[""]}]}',
            "must not be empty",
        ),
        (
            "DIAG-CONTROL-CHAR-COLUMN",
            json.dumps({"tables": [{"path": ["t"], "columns": ["a\tb"]}]}),
            "illegal control character",
        ),
        (
            "DIAG-CONTROL-CHAR-PATH",
            json.dumps({"tables": [{"path": ["a\nb"], "columns": ["id"]}]}),
            "illegal control character",
        ),
        (
            "DIAG-DUPLICATE-COLUMN",
            json.dumps({"tables": [{"path": ["t"], "columns": ["id", "id"]}]}),
            "duplicate schema column name",
        ),
        (
            "DIAG-DUPLICATE-PATH",
            json.dumps(
                {
                    "tables": [
                        {"path": ["t"], "columns": ["id"]},
                        {"path": ["t"], "columns": ["id"]},
                    ]
                }
            ),
            "duplicate schema table path",
        ),
        (
            "DIAG-DUPLICATE-PATH-DIFFERENT-COLS",
            json.dumps(
                {
                    "tables": [
                        {"path": ["t"], "columns": ["id"]},
                        {"path": ["t"], "columns": ["amount"]},
                    ]
                }
            ),
            "duplicate schema table path",
        ),
        (
            "DIAG-IDENTIFIER-BYTE-LIMIT",
            json.dumps({"tables": [{"path": ["t"], "columns": ["x" * 257]}]}),
            "identifier byte limit",
        ),
        (
            "DIAG-TOO-MANY-TABLES",
            json.dumps(
                {
                    "tables": [
                        {"path": [f"t{i}"], "columns": ["id"]} for i in range(257)
                    ]
                }
            ),
            "too many tables",
        ),
        (
            "DIAG-TOO-MANY-COLUMNS",
            json.dumps(
                {
                    "tables": [
                        {"path": ["t"], "columns": [f"c{i}" for i in range(1025)]}
                    ]
                }
            ),
            "too many columns",
        ),
    ]
    for case_id, raw, expected_fragment in invalid_schema_cases:
        record(
            case_id,
            [*compile_base, "--schema-json", raw],
            "from t\nselect {id}\n",
            2,
            stderr_has=("invalid `--schema-json`", "invalid_schema", expected_fragment),
        )

    # Unsupported commands must fail clearly, never silently ignore the option
    for subcommand in ("parse", "fmt", "targets", "version", "help"):
        record(
            f"DIAG-UNSUPPORTED-{subcommand.upper()}",
            [subcommand, "--schema-json", valid_t_json],
            "from t\n",
            2,
            stderr_has=("--schema-json",),
        )

    # Closed-schema compilation diagnostics and valid schema-aware modes
    record(
        "DIAG-UNKNOWN-COLUMN",
        [*compile_base, "--schema-json", valid_t_json],
        "from t\nselect {ghost}\n",
        1,
        stderr_has=("error[undefined_ident]", "ghost"),
        stdout_lacks=("SELECT",),
    )
    record(
        "DIAG-UNKNOWN-QUALIFIED-COLUMN",
        [*compile_base, "--schema-json", valid_t_json],
        "from t\nselect {t.ghost}\n",
        1,
        stderr_has=("error[undefined_ident]",),
    )
    record(
        "DIAG-WHITESPACE-COLUMN-VALID",
        [
            *compile_base,
            "--schema-json",
            json.dumps({"tables": [{"path": ["t"], "columns": [" "]}]}),
        ],
        "from t\nselect {` `}\n",
        0,
        stdout_has=('" "',),
    )
    record(
        "DIAG-WHITESPACE-NOT-TRIMMED",
        [
            *compile_base,
            "--schema-json",
            json.dumps({"tables": [{"path": ["t"], "columns": [" "]}]}),
        ],
        "from t\nselect {id}\n",
        1,
        stderr_has=("error[undefined_ident]",),
    )
    record(
        "DIAG-EMPTY-CATALOG-VALID",
        [*compile_base, "--schema-json", '{"tables":[]}'],
        "from t\nderive {amount = amount * 2}\n",
        0,
        stdout_has=("SELECT\n  *,\n  amount * 2 AS amount",),
    )
    record(
        "DIAG-SCHEMA-ONLY-ONE-TABLE-OTHER-OPEN",
        [
            *compile_base,
            "--schema-json",
            to_schema_json(t_catalog()),
        ],
        "from u\nselect {anything}\n",
        0,
        stdout_has=("SELECT", "anything"),
    )
    record(
        "DIAG-SCHEMA-VALID-OVERWRITE",
        [*compile_base, "--schema-json", valid_t_json],
        "from t\nderive {amount = amount * 2}\n",
        0,
        stdout_has=("amount * 2 AS amount",),
        stdout_lacks=("SELECT\n  *",),
    )

    # Distinct structured paths must not collide
    path_schema = json.dumps(
        {
            "tables": [
                {"path": ["shop", "orders"], "columns": ["id", "qty"]},
                {"path": ["shop.orders"], "columns": ["id", "price"]},
            ]
        }
    )
    record(
        "DIAG-PATH-DOTTED-MULTI-SEGMENT",
        [*compile_base, "--schema-json", path_schema],
        "from shop.orders\nselect {qty}\n",
        0,
        stdout_has=("qty",),
    )
    record(
        "DIAG-PATH-DOTTED-CLOSED-REJECT",
        [*compile_base, "--schema-json", path_schema],
        "from shop.orders\nselect {price}\n",
        1,
        stderr_has=("error[undefined_ident]",),
    )
    record(
        "DIAG-PATH-BACKTICK-SINGLE-SEGMENT",
        [*compile_base, "--schema-json", path_schema],
        "from `shop.orders`\nselect {price}\n",
        0,
        stdout_has=("price",),
    )
    record(
        "DIAG-PATH-BACKTICK-CLOSED-REJECT",
        [*compile_base, "--schema-json", path_schema],
        "from `shop.orders`\nselect {qty}\n",
        1,
        stderr_has=("error[undefined_ident]",),
    )

    # Schema text must never be interpolated into generated SQL
    marker_schema = json.dumps(
        {
            "tables": [
                {"path": ["marker_x"], "columns": ["marker_y"]},
                {"path": ["t"], "columns": ["id", "amount"]},
            ]
        }
    )
    record(
        "DIAG-SCHEMA-NOT-IN-SQL",
        [*compile_base, "--schema-json", marker_schema],
        "from t\nselect {id}\n",
        0,
        stdout_has=("SELECT\n  id\nFROM\n  t",),
        stdout_lacks=("marker_x", "marker_y", "tables"),
    )

    # Empty catalog != schema-aware behavior comparison (exact text)
    rc_plain, out_plain, _ = run_cli(
        bin_path, compile_base, "from t\nderive {amount = amount * 2}\n"
    )
    rc_empty, out_empty, _ = run_cli(
        bin_path,
        [*compile_base, "--schema-json", '{"tables":[]}'],
        "from t\nderive {amount = amount * 2}\n",
    )
    results.append(
        CheckResult(
            "DIAG-EMPTY-CATALOG-EQUIVALENT",
            "cli-diagnostics",
            rc_plain == 0 and rc_empty == 0 and out_plain == out_empty,
            "" if rc_plain == rc_empty == 0 and out_plain == out_empty else "empty catalog differs from no schema",
            out_empty[:300],
            observed={"plain": out_plain[:300], "empty": out_empty[:300]},
        )
    )

    # Other schema-aware commands
    record(
        "DIAG-PLAN-WITH-SCHEMA",
        ["plan", "--target", "sql.sqlite", "--schema-json", valid_t_json],
        "from t\nselect {id, amount}\n",
        0,
        stdout_has=("main_sql:", "SELECT", "amount"),
        stdout_lacks=("SELECT\n  *",),
    )
    record(
        "DIAG-RESOLVE-WITH-SCHEMA-REJECT",
        ["resolve", "--json", "--schema-json", valid_t_json],
        "from t\nselect {ghost}\n",
        1,
        stderr_has=("error[undefined_ident]",),
    )
    record(
        "DIAG-RESOLVE-WITH-SCHEMA-OK",
        ["resolve", "--json", "--schema-json", valid_t_json],
        "from t\nselect {id, amount}\n",
        0,
        stdout_has=('"kind":"query"', '"name":"amount"'),
    )
    record(
        "DIAG-LINEAGE-WITH-SCHEMA",
        ["lineage", "--json", "--schema-json", valid_t_json],
        "from t\nderive {amount = amount * 2}\n",
        0,
        stdout_has=('"kind":"query_lineage"', '"name":"amount"'),
    )
    record(
        "DIAG-LINEAGE-DETAILED-WITH-SCHEMA",
        ["lineage", "--detailed", "--json", "--schema-json", valid_t_json],
        "from t\nselect {id}\n",
        0,
        stdout_has=('"kind":"detailed_lineage"',),
    )
    record(
        "DIAG-ERROR-FORMAT-JSON-SCHEMA",
        ["compile", "--error-format", "json", "--schema-json", "{"],
        "from t\n",
        2,
        stderr_has=('"code":"invalid_argument"', "invalid_schema"),
        stderr_lacks=("traceback", "panicked"),
    )
    # Help text advertises the new option without changing existing help exit code.
    rc_help, out_help, _ = run_cli(bin_path, ["help", "compile"])
    results.append(
        CheckResult(
            "DIAG-HELP-ADVERTISES-SCHEMA",
            "cli-diagnostics",
            rc_help == 0 and "--schema-json" in out_help,
            "" if rc_help == 0 and "--schema-json" in out_help else "help compile missing --schema-json",
        )
    )

    return results



# ---------------------------------------------------------------------------
# Batch 1B Round 2 permanent regressions
# ---------------------------------------------------------------------------


def _r2_sql_query_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    tables: SchemaTables,
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    *,
    rows: list[tuple[Any, ...]] | None = None,
    extra_sql: str = "",
    ordered: bool = False,
) -> CheckResult:
    actual_rows = base.DATA_D0 if rows is None else rows
    outcome = compiler.compile_catalog(source, tables)
    if not outcome.ok:
        return CheckResult(
            case_id,
            section,
            False,
            f"compile failed rc={outcome.rc}: {outcome.stderr[:300]}",
            outcome.sql,
            expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
            observed={"rc": outcome.rc, "stderr": outcome.stderr[:400]},
        )
    con = base.fresh_sqlite(actual_rows, extra_sql)
    try:
        try:
            names, got_rows = base.execute_query(con, outcome.sql)
        except sqlite3.Error as exc:
            return CheckResult(
                case_id, section, False, f"SQLite execute error: {exc}", outcome.sql
            )
    finally:
        con.close()
    status, detail = base.classify_relation(
        expected_names, expected_rows, names, got_rows, ordered
    )
    passed = status is base.Status.MATCH
    return CheckResult(
        case_id,
        section,
        passed,
        "" if passed else f"{status.value}: {detail}",
        outcome.sql,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={"columns": names, "rows": [list(r) for r in got_rows]},
    )


def _r2_staged_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    stage_a: str,
    stage_b: str,
    tables: SchemaTables,
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    *,
    rows: list[tuple[Any, ...]] | None = None,
    extra_sql: str = "",
    ordered: bool = False,
) -> CheckResult:
    actual_rows = base.DATA_D0 if rows is None else rows
    problems: list[str] = []
    last_obs: Any = None
    last_sql = ""
    for method in ("INLINE", "VIEW", "CTAS"):
        if method == "INLINE":
            out = compiler.compile_catalog(stage_a + "\n" + stage_b, tables)
            if not out.ok:
                problems.append(f"INLINE compile failed rc={out.rc}: {out.stderr[:200]}")
                continue
            sql_for_exec = out.sql
            con = base.fresh_sqlite(actual_rows, extra_sql)
            try:
                try:
                    names, got = base.execute_query(con, sql_for_exec)
                except sqlite3.Error as exc:
                    problems.append(f"INLINE SQLite error: {exc}")
                    continue
            finally:
                con.close()
            last_sql = out.sql
        else:
            out_a = compiler.compile_catalog(stage_a, tables)
            if not out_a.ok:
                problems.append(f"{method} stage A compile failed rc={out_a.rc}: {out_a.stderr[:200]}")
                continue
            con = base.fresh_sqlite(actual_rows, extra_sql)
            try:
                try:
                    base.create_materialized(con, method, "mid", out_a.sql)
                    cur = con.execute("SELECT * FROM mid LIMIT 0")
                    mid_names = [d[0] for d in cur.description or []]
                    out_b = compiler.compile_catalog(stage_b.replace("__MID__", "mid"), [(["mid"], mid_names)])
                    if not out_b.ok:
                        problems.append(f"{method} stage B compile failed rc={out_b.rc}: {out_b.stderr[:200]}")
                        continue
                    names, got = base.execute_query(con, out_b.sql)
                except sqlite3.Error as exc:
                    problems.append(f"{method} SQLite error: {exc}")
                    continue
            finally:
                con.close()
            last_sql = out_a.sql
        status, detail = base.classify_relation(
            expected_names, expected_rows, names, got, ordered
        )
        last_obs = {"columns": names, "rows": [list(r) for r in got]}
        if status is not base.Status.MATCH:
            problems.append(f"{method} {status.value}: {detail}")
    return CheckResult(
        case_id,
        section,
        not problems,
        "; ".join(problems),
        last_sql,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed=last_obs,
    )


def _r2_oracle_t(tcode: str, rows: Sequence[tuple[Any, ...]]) -> list[dict[str, Any]]:
    data = [{"id": r[0], "amount": r[1], "dept": r[2]} for r in rows]
    if tcode == "T1":
        return data
    if tcode == "T2":
        for r in data:
            r["amount"] = None if r["amount"] is None else r["amount"] * 2
    elif tcode == "T3":
        for r in data:
            r["amount"] = None if r["amount"] is None else r["amount"] + 2
    elif tcode == "T4":
        for r in data:
            r["amount"] = 50
    elif tcode == "T5":
        for idx, r in enumerate(sorted(data, key=lambda x: x["id"]), start=1):
            r["amount"] = idx
        data = sorted(data, key=lambda x: x["id"])
    elif tcode == "T6":
        ordered_data = sorted(data, key=lambda x: x["id"])
        prev = None
        for r in ordered_data:
            cur = r["amount"]
            r["amount"] = prev
            prev = cur
        data = ordered_data
    else:
        raise ValueError(tcode)
    return data


def _r2_oracle_c(ccode: str, data: Sequence[dict[str, Any]]) -> tuple[list[str], list[tuple[Any, ...]]]:
    out: list[tuple[Any, ...]] = []
    for r in data:
        old = r["amount"]
        inc = None if old is None else old + 1
        if ccode == "C1":
            out.append((r["id"], 100, inc))
        elif ccode == "C2":
            out.append((r["id"], 100, inc))
        elif ccode == "C3":
            out.append((r["id"], inc, inc))
        elif ccode == "C4":
            out.append((r["id"], 0, old))
        elif ccode == "C5":
            third = None if inc is None else inc * 2
            out.append((r["id"], 100, inc, third))
        else:
            raise ValueError(ccode)
    if ccode == "C5":
        return ["id", "amount", "other", "third"], out
    return ["id", "amount", "other"], out


R2_T_SPECS = [
    ("T1", "", ""),
    ("T2", "derive {amount = amount * 2}", "derive {amount = amount * 2}"),
    ("T3", "derive {amount = amount + 2}", "derive {amount = amount + 2}"),
    ("T4", "derive {amount = 50}", "derive {amount = 50}"),
    (
        "T5",
        "sort id\nderive {amount = row_number this}",
        "sort id | derive {amount = row_number this}",
    ),
    (
        "T6",
        "sort id\nderive {amount = lag 1 amount}",
        "sort id | derive {amount = lag 1 amount}",
    ),
]

R2_C_SPECS = [
    (
        "C1",
        "derive {amount = 100, other = amount + 1}",
        "select {id, amount, other}",
    ),
    (
        "C2",
        "derive {other = amount + 1, amount = 100}",
        "select {id, amount, other}",
    ),
    (
        "C3",
        "derive {amount = amount + 1, other = amount + 1}",
        "select {id, amount, other}",
    ),
    (
        "C4",
        "derive {amount = 0, other = amount}",
        "select {id, amount, other}",
    ),
    (
        "C5",
        "derive {amount = 100, other = amount + 1, third = other * 2}",
        "select {id, amount, other, third}",
    ),
]


def run_round2_derive_suite(compiler: SchemaCompiler) -> tuple[list[CheckResult], dict[str, Any]]:
    results: list[CheckResult] = []
    stats = {
        "attempted": 0,
        "passed": 0,
        "failed": 0,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": 0,
    }
    obs_matrix: dict[tuple[str, str, str, str, str], tuple[tuple[str, ...], tuple[tuple[Any, ...], ...]]] = {}
    cases_meta: list[dict[str, Any]] = []
    for ds in ("D0", "D1"):
        rows = base.DATASETS[ds]
        for tcode, t_body, t_pipe in R2_T_SPECS:
            oracle_t = _r2_oracle_t(tcode, rows)
            for ccode, c_prql, c_select in R2_C_SPECS:
                exp_names, exp_rows = _r2_oracle_c(ccode, oracle_t)
                for method in ("INLINE", "LET", "VIEW", "CTAS"):
                    cid = f"R2D-{ds}-{tcode}-{ccode}-{method}"
                    stats["attempted"] += 1
                    try:
                        if method == "INLINE":
                            src = f"from t\n{t_body}\n{c_prql}\n{c_select}\n"
                            out = compiler.compile_catalog(src, t_catalog())
                            if not out.ok:
                                stats["failed"] += 1
                                results.append(
                                    CheckResult(cid, "r2-derive-matrix", False, f"compile failed rc={out.rc}: {out.stderr[:200]}")
                                )
                                continue
                            con = base.fresh_sqlite(rows)
                            try:
                                got_names, got_rows = base.execute_query(con, out.sql)
                            finally:
                                con.close()
                        elif method == "LET":
                            pipe = "from t" + (f" | {t_pipe}" if t_pipe else "")
                            src = f"let q = ({pipe})\nfrom q\n{c_prql}\n{c_select}\n"
                            out = compiler.compile_catalog(src, t_catalog())
                            if not out.ok:
                                stats["failed"] += 1
                                results.append(
                                    CheckResult(cid, "r2-derive-matrix", False, f"compile failed rc={out.rc}: {out.stderr[:200]}")
                                )
                                continue
                            con = base.fresh_sqlite(rows)
                            try:
                                got_names, got_rows = base.execute_query(con, out.sql)
                            finally:
                                con.close()
                        else:
                            src_a = f"from t\n{t_body}\n" if t_body else "from t\n"
                            out_a = compiler.compile_catalog(src_a, t_catalog())
                            if not out_a.ok:
                                stats["failed"] += 1
                                results.append(
                                    CheckResult(cid, "r2-derive-matrix", False, f"stage A compile failed rc={out_a.rc}: {out_a.stderr[:200]}")
                                )
                                continue
                            con = base.fresh_sqlite(rows)
                            try:
                                base.create_materialized(con, method, "mid", out_a.sql)
                                cur = con.execute("SELECT * FROM mid LIMIT 0")
                                mid_names = [d[0] for d in cur.description or []]
                                src_b = f"from mid\n{c_prql}\n{c_select}\n"
                                out_b = compiler.compile_catalog(src_b, [(["mid"], mid_names)])
                                if not out_b.ok:
                                    stats["failed"] += 1
                                    results.append(
                                        CheckResult(cid, "r2-derive-matrix", False, f"{method} stage B compile failed rc={out_b.rc}: {out_b.stderr[:200]}")
                                    )
                                    continue
                                got_names, got_rows = base.execute_query(con, out_b.sql)
                            finally:
                                con.close()
                        status, detail = base.classify_relation(
                            exp_names, exp_rows, got_names, got_rows, False
                        )
                        passed = status is base.Status.MATCH
                        if passed:
                            stats["passed"] += 1
                        else:
                            stats["failed"] += 1
                        obs_matrix[(ds, tcode, ccode, method)] = (
                            tuple(got_names),
                            tuple(tuple(r) for r in got_rows),
                        )
                        cases_meta.append(
                            {"case_id": cid, "ds": ds, "t": tcode, "c": ccode, "method": method, "passed": passed, "status": status.value, "detail": detail}
                        )
                        results.append(
                            CheckResult(
                                cid,
                                "r2-derive-matrix",
                                passed,
                                "" if passed else f"{status.value}: {detail}",
                                expected={"columns": exp_names, "rows": [list(r) for r in exp_rows]},
                                observed={"columns": got_names, "rows": [list(r) for r in got_rows]},
                                notes={"ds": ds, "t": tcode, "c": ccode, "method": method},
                            )
                        )
                    except sqlite3.Error as exc:
                        stats["failed"] += 1
                        results.append(CheckResult(cid, "r2-derive-matrix", False, f"SQLite error: {exc}"))
                    except Exception as exc:  # harness guard
                        stats["harness_errors"] += 1
                        stats["failed"] += 1
                        results.append(CheckResult(cid, "r2-derive-matrix", False, f"harness error: {type(exc).__name__}: {exc}"))

    # Metamorphic relations D01/D02/D03 from the full matrix.
    inline_vs_let_problems: list[str] = []
    inline_vs_staged_problems: list[str] = []
    c1_vs_c2_problems: list[str] = []
    for ds in ("D0", "D1"):
        for tcode, _, _ in R2_T_SPECS:
            a = obs_matrix.get((ds, tcode, "C1", "INLINE"))
            b = obs_matrix.get((ds, tcode, "C1", "LET"))
            if a is None or b is None or Counter(base.typed_row(r) for r in a[1]) != Counter(base.typed_row(r) for r in b[1]):
                inline_vs_let_problems.append(f"{ds}-{tcode}-C1")
            for ccode, _, _ in R2_C_SPECS:
                base_pair = obs_matrix.get((ds, tcode, ccode, "INLINE"))
                if base_pair is None:
                    continue
                for m in ("LET", "VIEW", "CTAS"):
                    other = obs_matrix.get((ds, tcode, ccode, m))
                    if other is None or Counter(base.typed_row(r) for r in base_pair[1]) != Counter(base.typed_row(r) for r in other[1]):
                        inline_vs_staged_problems.append(f"{ds}-{tcode}-{ccode}-{m}")
    for ds in ("D0", "D1"):
        for tcode, _, _ in R2_T_SPECS:
            for method in ("INLINE", "LET", "VIEW", "CTAS"):
                c1 = obs_matrix.get((ds, tcode, "C1", method))
                c2 = obs_matrix.get((ds, tcode, "C2", method))
                if c1 is None or c2 is None or Counter(base.typed_row(r) for r in c1[1]) != Counter(base.typed_row(r) for r in c2[1]):
                    c1_vs_c2_problems.append(f"{ds}-{tcode}-{method}")
    results.append(
        CheckResult(
            "MR-D01-INLINE-EQ-LET",
            "r2-derive-metamorphic",
            not inline_vs_let_problems and stats["attempted"] == 240,
            "; ".join(inline_vs_let_problems[:10]) if inline_vs_let_problems else "" if stats["attempted"] == 240 else f"attempted={stats['attempted']}",
        )
    )
    results.append(
        CheckResult(
            "MR-D02-INLINE-EQ-VIEW-EQ-CTAS",
            "r2-derive-metamorphic",
            not inline_vs_staged_problems and stats["attempted"] == 240,
            "; ".join(inline_vs_staged_problems[:10]) if inline_vs_staged_problems else "",
        )
    )
    results.append(
        CheckResult(
            "MR-D03-C1-C2-RHS-ORDER",
            "r2-derive-metamorphic",
            not c1_vs_c2_problems and stats["attempted"] == 240,
            "; ".join(c1_vs_c2_problems[:10]) if c1_vs_c2_problems else "",
        )
    )

    # MR-D04: same-tuple local alias chain.
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-D04-LOCAL-ALIAS-CHAIN",
            "r2-derive-metamorphic",
            "from t\nderive {a = amount + 1, b = a * 2}\nselect {id, a, b}\n",
            t_catalog(),
            ("id", "a", "b"),
            [(1, 10, 20), (2, 3, 6), (3, 14, 28), (4, 7, 14)],
        )
    )

    # MR-D05: renamed business fields.
    rename_sql = (
        "CREATE TABLE t_r (id INTEGER, gross INTEGER, balance INTEGER, qty INTEGER, score INTEGER);\n"
        "INSERT INTO t_r VALUES (1, 9, 100, 2, 0), (2, 2, 200, 3, 0), (3, 13, 300, 4, 0), (4, 6, 400, 5, 0);\n"
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-D05-RENAMED-FIELDS",
            "r2-derive-metamorphic",
            "from t_r\nderive {gross = gross * 2}\nderive {balance = gross + 1, qty = qty}\n"
            "derive {score = balance + qty}\nselect {id, gross, balance, qty, score}\n",
            [(["t_r"], ["id", "gross", "balance", "qty", "score"])],
            ("id", "gross", "balance", "qty", "score"),
            [(1, 18, 19, 2, 21), (2, 4, 5, 3, 8), (3, 26, 27, 4, 31), (4, 12, 13, 5, 18)],
            extra_sql=rename_sql,
        )
    )
    # MR-D06: unrelated extra field must not change stage-entry binding.
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-D06-EXTRA-UNRELATED-FIELD",
            "r2-derive-metamorphic",
            "from t\nderive {amount = amount * 2}\n"
            "derive {amount = 100, other = amount + 1, unused = dept}\n"
            "select {id, amount, other}\n",
            t_catalog(),
            ("id", "amount", "other"),
            [(1, 100, 19), (2, 100, 5), (3, 100, 27), (4, 100, 13)],
        )
    )
    # T7: add a computed field first, then overwrite in a later stage.
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2D-T7-PRE-ADD-THEN-OVERWRITE",
            "r2-derive-matrix",
            "from t\nderive {prior = amount * 2}\n"
            "derive {amount = 100, prior_check = prior + 1, other = amount + 1}\n"
            "select {id, amount, prior_check, other}\n",
            t_catalog(),
            ("id", "amount", "prior_check", "other"),
            [(1, 100, 19, 10), (2, 100, 5, 3), (3, 100, 27, 14), (4, 100, 13, 7)],
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2D-T7B-MULTISTAGE-OVERWRITE",
            "r2-derive-matrix",
            "from t\nderive {amount = amount * 2}\nderive {prior = amount + 1}\n"
            "derive {amount = 100, old_stage = prior, old_amount = amount}\n"
            "select {id, amount, old_stage, old_amount}\n",
            t_catalog(),
            ("id", "amount", "old_stage", "old_amount"),
            [(1, 100, 19, 18), (2, 100, 5, 4), (3, 100, 27, 26), (4, 100, 13, 12)],
        )
    )
    # MR-D07: old physical source vs stage old value vs new value with WINDOW split.
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-D07-TRIPLE-DISTINCTION-WINDOW",
            "r2-derive-metamorphic",
            "from t\nsort id\nderive {amount = row_number this}\n"
            "derive {amount = 50, stage_old = amount, source_old = t.amount}\n"
            "select {id, amount, stage_old, source_old}\n",
            t_catalog(),
            ("id", "amount", "stage_old", "source_old"),
            [(1, 50, 1, 9), (2, 50, 2, 2), (3, 50, 3, 13), (4, 50, 4, 6)],
        )
    )
    # MR-D08: empty / unrelated catalog behavior identical to schema-free compile.
    for mr_id, src in (
        ("MR-D08-EMPTY-UNRELATED-QUERY", "from t\nderive {amount = amount * 2}\nselect {id, amount}\n"),
        ("MR-D08-EMPTY-UNRELATED-FILTER", "from t\nfilter amount > 4\nselect {id, amount}\n"),
    ):
        plain = compiler.compile_no_schema(src)
        empty = compiler.compile_catalog(src, [])
        unrelated = compiler.compile_catalog(src, [(["unrelated"], ["x", "y"])])
        problems: list[str] = []
        if not (plain.ok and empty.ok and unrelated.ok):
            problems.append("compile failure in one variant")
        else:
            norm = lambda sql: canonical_projection(sql)
            if not (norm(plain.sql) == norm(empty.sql) == norm(unrelated.sql)):
                problems.append("normalized SQL differs across no-schema/empty/unrelated")
            con = base.fresh_sqlite(base.DATA_D0)
            try:
                r1 = base.execute_query(con, plain.sql)
                r2 = base.execute_query(con, empty.sql)
                r3 = base.execute_query(con, unrelated.sql)
            finally:
                con.close()
            if not (
                Counter(base.typed_row(r) for r in r1[1])
                == Counter(base.typed_row(r) for r in r2[1])
                == Counter(base.typed_row(r) for r in r3[1])
            ):
                problems.append("rows differ across no-schema/empty/unrelated")
        results.append(
            CheckResult(mr_id, "r2-derive-metamorphic", not problems, "; ".join(problems))
        )

    # Blocking-01 lineage and RQ dependency checks on the real CLI.
    lineage_src = (
        "from t\nderive {amount = amount * 2}\n"
        "derive {amount = 100, other = amount + 1}\nselect {id, amount, other}\n"
    )
    lin_doc, lin_err, _ = run_lineage_doc_with_schema(
        compiler.bin_path, lineage_src, t_catalog()
    )
    lin_problems: list[str] = []
    if lin_doc is None:
        lin_problems.append(f"lineage failed: {lin_err}")
    else:
        cols = {c.get("name"): c for c in lin_doc.get("columns", []) if isinstance(c, dict)}
        other_col = cols.get("other")
        amount_col = cols.get("amount")
        if other_col is None or amount_col is None:
            lin_problems.append("missing output columns in lineage")
        else:
            other_sources = other_col.get("sources") or []
            has_t_amount = any(
                s.get("kind") == "extern_table"
                and list(s.get("table_path") or []) == ["t"]
                and s.get("column") == "amount"
                for s in other_sources
            )
            if not has_t_amount:
                lin_problems.append(f"other sources do not include t.amount: {other_sources}")
            if amount_col.get("sources"):
                lin_problems.append(
                    f"new constant amount must not inherit old sources: {amount_col.get('sources')}"
                )
    results.append(
        CheckResult(
            "R2D-LINEAGE-STAGE-ENTRY",
            "r2-lineage",
            not lin_problems,
            "; ".join(lin_problems),
            observed={"lineage_columns": (lin_doc or {}).get("columns")},
        )
    )
    rq_res = subprocess.run(
        [
            str(compiler.bin_path),
            "resolve",
            "--json",
            "--schema-json",
            to_schema_json(t_catalog()),
        ],
        input=lineage_src.encode("utf-8"),
        capture_output=True,
        timeout=base.COMPILE_TIMEOUT,
        check=False,
    )
    rq_problems: list[str] = []
    try:
        rq_doc = json.loads(rq_res.stdout.decode("utf-8")) if rq_res.returncode == 0 else None
    except Exception:
        rq_doc = None
    if rq_doc is None:
        rq_problems.append(f"resolve --json failed rc={rq_res.returncode}: {rq_res.stderr[:200]}")
    else:
        qcols = rq_doc.get("columns") or []
        by_name: dict[str, list[dict[str, Any]]] = {}
        for c in qcols:
            if isinstance(c, dict) and isinstance(c.get("name"), str):
                by_name.setdefault(c["name"], []).append(c)
        # Find stage-1 computed amount (binary *) and stage-2 constant amount (literal 100).
        stage_amount = None
        const_amount = None
        for c in by_name.get("amount", []):
            origin = c.get("origin") or {}
            expr = origin.get("expr") if isinstance(origin, dict) else None
            if isinstance(expr, dict):
                if expr.get("kind") == "binary" and expr.get("op") == "*":
                    stage_amount = c
                elif expr.get("kind") == "literal":
                    const_amount = c
        other = (by_name.get("other") or [None])[0]
        if stage_amount is None or const_amount is None or other is None:
            rq_problems.append("missing stage amount / constant amount / other columns in RQ")
        else:
            def refs(expr: Any) -> list[int]:
                out: list[int] = []
                if isinstance(expr, dict):
                    if expr.get("kind") == "column_ref" and isinstance(expr.get("id"), int):
                        out.append(expr["id"])
                    for v in expr.values():
                        out.extend(refs(v))
                elif isinstance(expr, list):
                    for v in expr:
                        out.extend(refs(v))
                return out
            other_origin = other.get("origin") or {}
            ref_ids = refs(other_origin.get("expr"))
            stage_id = stage_amount.get("id")
            const_id = const_amount.get("id")
            if stage_id not in ref_ids:
                rq_problems.append(f"other does not reference stage-entry amount cid={stage_id}; refs={ref_ids}")
            if const_id in ref_ids:
                rq_problems.append(f"other incorrectly references new constant amount cid={const_id}; refs={ref_ids}")
    results.append(
        CheckResult(
            "R2D-RQ-STAGE-ENTRY-DEPENDENCY",
            "r2-lineage",
            not rq_problems,
            "; ".join(rq_problems),
            observed={"rc": rq_res.returncode, "stderr": rq_res.stderr.decode("utf-8", "replace")[:300]},
        )
    )
    return results, stats


def _r2_error_check(
    compiler: SchemaCompiler,
    case_id: str,
    source: str,
    tables: SchemaTables | None,
    expected_code: str,
) -> CheckResult:
    if tables is None:
        outcome = compiler.compile_no_schema(source)
    else:
        outcome = compiler.compile_catalog(source, tables)
    passed = (
        (not outcome.ok)
        and outcome.rc != 0
        and f"error[{expected_code}]" in outcome.stderr
    )
    detail = ""
    if not passed:
        if outcome.ok:
            detail = f"expected error[{expected_code}] but compiled: {outcome.sql[:160]}"
        else:
            detail = f"expected error[{expected_code}], stderr={outcome.stderr[:240]}"
    return CheckResult(
        case_id,
        "r2-join",
        passed,
        detail,
        outcome.sql,
        expected={"error_code": expected_code},
        observed={"rc": outcome.rc, "stderr": outcome.stderr[:300]},
    )


def run_round2_join_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    S0 = None  # no schema supplied
    S1 = t_catalog()
    S2 = [(["u"], list(U_COLS))]
    S3 = tu_catalog()
    S4 = [(["t"], list(T_COLS)), (["u"], ["k"])]
    S5 = [(["t"], ["id", "dept"]), (["u"], list(U_COLS))]
    S6 = [(["t"], ["id", "dept"])]
    S7 = [(["unrelated"], ["id", "amount"])]
    agg_q = "from t\njoin u (t.id == u.k)\naggregate {s = sum amount}\n"

    # S0..S7 aggregate/sum classification.
    for sid, tables, expect_code, expect_sum in (
        ("S0", S0, "ambiguous_column", None),
        ("S1", S1, "ambiguous_column", None),
        ("S2", S2, "ambiguous_column", None),
        ("S3", S3, "ambiguous_column", None),
        ("S4", S4, None, 30),
        ("S5", S5, None, 300),
        ("S6", S6, None, 300),
        ("S7", S7, "ambiguous_column", None),
    ):
        if expect_code is not None:
            results.append(
                _r2_error_check(
                    compiler, f"R2J-SCHEMA-{sid}-AGG", agg_q, tables, expect_code
                )
            )
        else:
            results.append(
                _r2_sql_query_check(
                    compiler,
                    f"R2J-SCHEMA-{sid}-AGG",
                    "r2-join",
                    agg_q,
                    tables or [],
                    ("s",),
                    [(expect_sum,)],
                    extra_sql=base.JOIN_INNER_EXTRA,
                )
            )

    # Consumer forms under partial schema S1/S2/S3: all must be ambiguous_column.
    consumer_negative = {
        "SELECT": "from t\njoin u (t.id == u.k)\nselect {id, amount}\n",
        "FILTER": "from t\njoin u (t.id == u.k)\nfilter amount > 0\nselect {id}\n",
        "SORT": "from t\njoin u (t.id == u.k)\nsort amount\nselect {id}\n",
        "DERIVE": "from t\njoin u (t.id == u.k)\nderive {result = amount + 1}\nselect {id, result}\n",
        "GROUP": "from t\njoin u (t.id == u.k)\ngroup amount (aggregate {n = count this})\n",
        "WINDOW": "from t\njoin u (t.id == u.k)\nwindow sort:amount (derive {rn = row_number this})\nselect {id, rn}\n",
        "JOIN_ON": "from t\njoin u (t.id == u.k && amount > 0)\nselect {id}\n",
        "FUNC_ARG": "let plus_one = x -> x + 1\nfrom t\njoin u (t.id == u.k)\nderive {result = plus_one amount}\nselect {id, result}\n",
        "THIS_THAT": "from t\njoin u (this.id == that.k)\nselect {id, amount}\n",
    }
    for cname, q in consumer_negative.items():
        for sid, tables in (("S1", S1), ("S2", S2), ("S3", S3)):
            results.append(
                _r2_error_check(
                    compiler, f"R2J-CONSUMER-{cname}-{sid}", q, tables, "ambiguous_column"
                )
            )

    # Consumer forms positive under S5 (u known amount only).
    positive_consumers: list[tuple[str, str, tuple[str, ...], list[tuple[Any, ...]], bool]] = [
        ("SELECT", "from t\njoin u (t.id == u.k)\nselect {amount}\n", ("amount",), [(90,), (20,), (130,), (60,)], False),
        ("AGGREGATE", "from t\njoin u (t.id == u.k)\naggregate {s = sum amount}\n", ("s",), [(300,)], False),
        ("FILTER", "from t\njoin u (t.id == u.k)\nfilter amount > 50\nselect {amount}\n", ("amount",), [(90,), (130,), (60,)], False),
        ("SORT", "from t\njoin u (t.id == u.k)\nsort amount\nselect {amount}\n", ("amount",), [(20,), (60,), (90,), (130,)], True),
        ("DERIVE", "from t\njoin u (t.id == u.k)\nderive {result = amount + 1}\nselect {result}\n", ("result",), [(91,), (21,), (131,), (61,)], False),
        ("GROUP", "from t\njoin u (t.id == u.k)\ngroup amount (aggregate {n = count this})\n", ("amount", "n"), [(90, 1), (20, 1), (130, 1), (60, 1)], False),
        ("WINDOW", "from t\njoin u (t.id == u.k)\nwindow sort:amount (derive {rn = row_number this})\nselect {amount, rn}\n", ("amount", "rn"), [(20, 1), (60, 2), (90, 3), (130, 4)], False),
        ("JOIN_ON", "from t\njoin u (t.id == u.k && amount > 0)\naggregate {s = sum amount}\n", ("s",), [(300,)], False),
        ("FUNC_ARG", "let plus_one = x -> x + 1\nfrom t\njoin u (t.id == u.k)\nderive {result = plus_one amount}\nselect {result}\n", ("result",), [(91,), (21,), (131,), (61,)], False),
        ("THIS_THAT", "from t\njoin u (this.id == that.k)\naggregate {s = sum amount}\n", ("s",), [(300,)], False),
    ]
    for cname, q, names, rows, ordered in positive_consumers:
        results.append(
            _r2_sql_query_check(
                compiler,
                f"R2J-CONSUMER-{cname}-S5",
                "r2-join",
                q,
                S5,
                names,
                rows,
                extra_sql=base.JOIN_INNER_EXTRA,
                ordered=ordered,
            )
        )

    # Explicit qualified references must remain legal under partial schemas.
    for sid, tables in (("S1", S1), ("S2", S2), ("S3", S3)):
        results.append(
            _r2_sql_query_check(
                compiler,
                f"R2J-QUALIFIED-T-{sid}",
                "r2-join",
                "from t\njoin u (t.id == u.k)\naggregate {s = sum t.amount}\n",
                tables,
                ("s",),
                [(30,)],
                extra_sql=base.JOIN_INNER_EXTRA,
            )
        )
        results.append(
            _r2_sql_query_check(
                compiler,
                f"R2J-QUALIFIED-U-{sid}",
                "r2-join",
                "from t\njoin u (t.id == u.k)\naggregate {s = sum u.amount}\n",
                tables,
                ("s",),
                [(300,)],
                extra_sql=base.JOIN_INNER_EXTRA,
            )
        )

    # LEFT JOIN with matched + unmatched rows under S5 (only u has amount).
    results.append(
        _r2_error_check(
            compiler,
            "R2J-LEFT-PARTIAL-S1-AMBIGUOUS",
            "from t\njoin side:left u (t.id == u.k)\naggregate {s = sum amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-LEFT-PARTIAL-S5",
            "r2-join",
            "from t\njoin side:left u (t.id == u.k)\naggregate {s = sum amount}\n",
            S5,
            ("s",),
            [(240,)],
            extra_sql=base.JOIN_LEFT_EXTRA,
        )
    )

    # Aliases and explicit alias-qualified sources.
    results.append(
        _r2_error_check(
            compiler,
            "R2J-ALIAS-UNQUALIFIED-S1",
            "from a=t\njoin b=u (a.id == b.k)\naggregate {s = sum amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-ALIAS-QUALIFIED-S1",
            "r2-join",
            "from a=t\njoin b=u (a.id == b.k)\nselect {a_amt = a.amount, b_amt = b.amount}\n",
            S1,
            ("a_amt", "b_amt"),
            [(9, 90), (2, 20), (13, 130), (6, 60)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )

    # Self join: explicit instances are distinct; unqualified amount is ambiguous.
    results.append(
        _r2_error_check(
            compiler,
            "R2J-SELF-UNQUALIFIED-AMBIGUOUS",
            "from a=t\njoin b=t (a.id == b.id)\nselect {amount}\n",
            t_catalog(),
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J08-SELF-QUALIFIED",
            "r2-join",
            "from a=t\njoin b=t (a.id == b.id)\nselect {a_amt = a.amount, b_amt = b.amount}\n",
            t_catalog(),
            ("a_amt", "b_amt"),
            [(9, 9), (2, 2), (13, 13), (6, 6)],
        )
    )

    # Third relation: t schema known, u/v open -> ambiguous; explicit t.amount legal.
    v_extra = base.JOIN_INNER_EXTRA + (
        "CREATE TABLE v (tid INTEGER, amount INTEGER);\n"
        "INSERT INTO v VALUES (1, 7), (2, 8), (3, 9), (4, 10);\n"
    )
    results.append(
        _r2_error_check(
            compiler,
            "R2J-THIRD-RELATION-AMBIGUOUS",
            "from t\njoin u (t.id == u.k)\njoin v (t.id == v.tid)\naggregate {s = sum amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-THIRD-RELATION-QUALIFIED",
            "r2-join",
            "from t\njoin u (t.id == u.k)\njoin v (t.id == v.tid)\naggregate {s = sum t.amount}\n",
            S1,
            ("s",),
            [(30,)],
            extra_sql=v_extra,
        )
    )

    # Pre-JOIN computed field vs post-JOIN explicit alias (MR-J07).
    results.append(
        _r2_error_check(
            compiler,
            "MR-J07-PRE-JOIN-FIELD-S1-AMBIGUOUS",
            "from t\nderive {pre = t.amount + 0}\njoin u (t.id == u.k)\nselect {pre}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J07-PRE-JOIN-FIELD-S3-LEGAL",
            "r2-join",
            "from t\nderive {pre = t.amount + 0}\njoin u (t.id == u.k)\nselect {pre}\n",
            S3,
            ("pre",),
            [(9,), (2,), (13,), (6,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J07-POST-JOIN-ALIAS-S1",
            "r2-join",
            "from t\njoin u (t.id == u.k)\nderive {chosen = t.amount + 0}\nselect {chosen}\n",
            S1,
            ("chosen",),
            [(9,), (2,), (13,), (6,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-EXPLICIT-SELECT-AFTER-JOIN",
            "r2-join",
            "from t\njoin u (t.id == u.k)\nselect {chosen = t.amount}\n",
            S1,
            ("chosen",),
            [(9,), (2,), (13,), (6,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-EXPLICIT-DERIVE-OVERRIDE-AFTER-JOIN",
            "r2-join",
            "from t\njoin u (t.id == u.k)\nderive {amount = 7}\nselect {amount}\n",
            S1,
            ("amount",),
            [(7,), (7,), (7,), (7,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    # Pre-JOIN explicit select narrows the projected relation; then joining an
    # independent OPEN relation must not silently bind the pre-existing field.
    results.append(
        _r2_error_check(
            compiler,
            "R2J-PRE-JOIN-SELECT-S1-AMBIGUOUS",
            "from t\nselect {id, amount}\njoin u (t.id == u.k)\nselect {amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    # LET relation re-instantiation preserves schema-aware ambiguity.
    results.append(
        _r2_error_check(
            compiler,
            "R2J-LET-REINSTANTIATE-S1-AMBIGUOUS",
            "let q = (from t)\nfrom q\njoin u (q.id == u.k)\naggregate {s = sum amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "R2J-LET-REINSTANTIATE-S5",
            "r2-join",
            "let q = (from t)\nfrom q\njoin u (q.id == u.k)\naggregate {s = sum amount}\n",
            S5,
            ("s",),
            [(300,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )

    # MR-J01: swapping which side's schema is supplied never silently picks 30/300.
    variants = [
        ("T-ONLY", "from t\njoin u (t.id == u.k)\naggregate {s = sum amount}\n", S1),
        ("U-ONLY", "from t\njoin u (t.id == u.k)\naggregate {s = sum amount}\n", S2),
        ("SWAPPED-T-ONLY", "from u\njoin t (u.k == t.id)\naggregate {s = sum amount}\n", S1),
        ("SWAPPED-U-ONLY", "from u\njoin t (u.k == t.id)\naggregate {s = sum amount}\n", S2),
    ]
    for name, q, tables in variants:
        results.append(
            _r2_error_check(compiler, f"MR-J01-{name}", q, tables, "ambiguous_column")
        )
    # MR-J02 / MR-J03 across schema availability.
    for sid, tables in (("S0", S0), ("S1", S1), ("S2", S2), ("S3", S3)):
        results.append(
            _r2_sql_query_check(
                compiler,
                f"MR-J02-T-QUALIFIED-{sid}",
                "r2-join",
                "from t\njoin u (t.id == u.k)\naggregate {s = sum t.amount}\n",
                tables if tables is not None else [],
                ("s",),
                [(30,)],
                extra_sql=base.JOIN_INNER_EXTRA,
            )
        )
        results.append(
            _r2_sql_query_check(
                compiler,
                f"MR-J03-U-QUALIFIED-{sid}",
                "r2-join",
                "from t\njoin u (t.id == u.k)\naggregate {s = sum u.amount}\n",
                tables if tables is not None else [],
                ("s",),
                [(300,)],
                extra_sql=base.JOIN_INNER_EXTRA,
            )
        )
    # MR-J04: completing second schema proves absence and resolves ambiguity.
    results.append(_r2_error_check(compiler, "MR-J04-BEFORE-S1", agg_q, S1, "ambiguous_column"))
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J04-AFTER-S4",
            "r2-join",
            agg_q,
            S4,
            ("s",),
            [(30,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    results.append(_r2_error_check(compiler, "MR-J04-BEFORE-S2", agg_q, S2, "ambiguous_column"))
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J04-AFTER-S5",
            "r2-join",
            agg_q,
            S5,
            ("s",),
            [(300,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    # MR-J05: reorder catalog.tables leaves behavior unchanged.
    for sid, tables, expect_code, expect_sum in (
        ("REORDER-S3", [(["u"], list(U_COLS)), (["t"], list(T_COLS))], "ambiguous_column", None),
        ("REORDER-S4", [(["u"], ["k"]), (["t"], list(T_COLS))], None, 30),
        ("REORDER-S5", [(["u"], list(U_COLS)), (["t"], ["id", "dept"])], None, 300),
    ):
        if expect_code:
            results.append(_r2_error_check(compiler, f"MR-J05-{sid}", agg_q, tables, expect_code))
        else:
            results.append(
                _r2_sql_query_check(
                    compiler,
                    f"MR-J05-{sid}",
                    "r2-join",
                    agg_q,
                    tables,
                    ("s",),
                    [(expect_sum,)],
                    extra_sql=base.JOIN_INNER_EXTRA,
                )
            )
    # MR-J06: consistent alias renaming preserves source/value mapping.
    results.append(
        _r2_error_check(
            compiler,
            "MR-J06-ALIAS-AMBIGUOUS",
            "from lhs=t\njoin rhs=u (lhs.id == rhs.k)\naggregate {s = sum amount}\n",
            S1,
            "ambiguous_column",
        )
    )
    results.append(
        _r2_sql_query_check(
            compiler,
            "MR-J06-ALIAS-QUALIFIED",
            "r2-join",
            "from lhs=t\njoin rhs=u (lhs.id == rhs.k)\nselect {l = lhs.amount, r = rhs.amount}\n",
            S1,
            ("l", "r"),
            [(9, 90), (2, 20), (13, 130), (6, 60)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )
    return results


def _r2_cli(
    bin_path: Path, argv: Sequence[str], stdin_text: str = ""
) -> tuple[int, str, str]:
    return run_cli(bin_path, argv, stdin_text)


def run_round2_json_suite(bin_path: Path) -> list[CheckResult]:
    results: list[CheckResult] = []
    compile_base = ["compile", "--target", "sql.sqlite", "--no-signature"]
    valid_t = '{"tables":[{"path":["t"],"columns":["id","amount"]}]}'

    def expect_invalid(case_id: str, raw: str, needle: str = "invalid_schema", commands: Sequence[Sequence[str]] | None = None) -> None:
        if commands is None:
            command_list: list[Sequence[str]] = [compile_base]
        else:
            command_list = list(commands)
        problems: list[str] = []
        for cmd in command_list:
            rc, out, err = _r2_cli(
                bin_path, [*cmd, "--schema-json", raw], "from t\nselect {id}\n"
            )
            label = " ".join(cmd)
            if rc != 2:
                problems.append(f"{label}: rc={rc} expected 2")
            if needle not in err:
                problems.append(f"{label}: stderr missing {needle!r}: {err[:160]}")
            if out.strip():
                problems.append(f"{label}: unexpected stdout on invalid schema")
        results.append(
            CheckResult(case_id, "r2-json", not problems, "; ".join(problems))
        )

    dup_cases = [
        ("J01-DUP-ROOT-TABLES", f'{{"tables":[],"tables":[]}}', "duplicate key `tables`"),
        (
            "J02-TWO-IDENTICAL-TABLES",
            '{"tables":[{"path":["t"],"columns":["id"]}],"tables":[{"path":["t"],"columns":["id"]}]}',
            "duplicate key `tables`",
        ),
        (
            "J03-LAST-TABLES-EMPTY",
            '{"tables":[{"path":["t"],"columns":["id","amount"]}],"tables":[]}',
            "duplicate key `tables`",
        ),
        (
            "J04-DUP-PATH",
            '{"tables":[{"path":["t"],"path":["u"],"columns":["id"]}]}',
            "duplicate key `path`",
        ),
        (
            "J05-DUP-COLUMNS",
            '{"tables":[{"path":["t"],"columns":["id"],"columns":["amount"]}]}',
            "duplicate key `columns`",
        ),
        (
            "J06-UNICODE-DUP-TABLES",
            '{"tables":[],"\\u0074ables":[]}',
            "duplicate key `tables`",
        ),
        (
            "J07-UNICODE-DUP-COLUMNS",
            '{"tables":[{"path":["t"],"columns":["id"],"col\\u0075mns":["amount"]}]}',
            "duplicate key `columns`",
        ),
        (
            "J08-DUP-KEYS-WITH-VALID-FIELD-BETWEEN",
            '{"tables":[{"columns":["id"],"path":["t"],"columns":["amount"]}]}',
            "duplicate key `columns`",
        ),
        (
            "J09-DUP-WITH-ESCAPED-QUOTE-IN-VALUE",
            '{"tables":[{"path":["t"],"columns":["a\\"b"]}],"tables":[]}',
            "duplicate key `tables`",
        ),
    ]
    for cid, raw, needle in dup_cases:
        expect_invalid(cid, raw, needle)

    # J10: exceeds applicable raw JSON nesting limit (bounded scanner resource guard).
    deep = "[" * 70 + "]" * 70
    raw_deep = '{"tables":' + deep + "}"
    expect_invalid("J10-DEPTH-RESOURCE-LIMIT", raw_deep, "nesting depth")

    # J11: invalid schema never falls back to schema-free compile.
    rc, out, err = _r2_cli(
        bin_path,
        [*compile_base, "--schema-json", dup_cases[2][1]],
        "from t\nselect {ghost}\n",
    )
    results.append(
        CheckResult(
            "J11-INVALID-NOT-FALLBACK",
            "r2-json",
            rc == 2 and not out.strip() and "invalid_schema" in err,
            "" if (rc == 2 and not out.strip() and "invalid_schema" in err) else f"rc={rc} out={out[:80]!r} err={err[:160]}",
        )
    )

    # J12: duplicate keys rejected consistently across compile/resolve/lineage/plan + JSON diagnostics.
    dup_raw = dup_cases[2][1]
    commands = [
        ["compile", "--target", "sql.sqlite", "--no-signature"],
        ["resolve"],
        ["lineage"],
        ["lineage", "--detailed"],
        ["plan", "--target", "sql.sqlite"],
    ]
    expect_invalid(
        "J12-CONSISTENT-REJECTION",
        dup_raw,
        "duplicate key `tables`",
        commands,
    )
    json_cmds = [
        ["compile", "--target", "sql.sqlite", "--no-signature", "--error-format", "json"],
        ["resolve", "--error-format", "json"],
        ["lineage", "--error-format", "json"],
        ["plan", "--target", "sql.sqlite", "--error-format", "json"],
    ]
    problems: list[str] = []
    for cmd in json_cmds:
        rc, out, err = _r2_cli(bin_path, [*cmd, "--schema-json", dup_raw], "from t\nselect {id}\n")
        if rc != 2:
            problems.append(f"{cmd[0]}: rc={rc}")
            continue
        try:
            doc = json.loads(err.strip().splitlines()[0])
        except Exception as exc:
            problems.append(f"{cmd[0]}: invalid JSON diagnostic {exc}: {err[:120]}")
            continue
        if doc.get("code") != "invalid_argument":
            problems.append(f"{cmd[0]}: unexpected code {doc.get('code')!r}")
        msg = str(doc.get("message") or "")
        if "invalid_schema" not in msg or "duplicate key" not in msg:
            problems.append(f"{cmd[0]}: message missing schema classification: {msg[:120]}")
    results.append(
        CheckResult(
            "J12-JSON-DIAGNOSTIC-ERROR-FORMAT",
            "r2-json",
            not problems,
            "; ".join(problems),
        )
    )

    # Positive cases J-R01..J-R08.
    def expect_valid(case_id: str, raw: str, source: str, expected_sql_contains: Sequence[str] = ()) -> None:
        rc, out, err = _r2_cli(bin_path, [*compile_base, "--schema-json", raw], source)
        problems: list[str] = []
        if rc != 0:
            problems.append(f"rc={rc} stderr={err[:200]}")
        for needle in expected_sql_contains:
            if needle not in out:
                problems.append(f"stdout missing {needle!r}")
        results.append(CheckResult(case_id, "r2-json", not problems, "; ".join(problems), out[:400]))

    jr01 = json.dumps(
        {
            "tables": [
                {"path": ["t"], "columns": ["id", "amount"]},
                {"path": ["u"], "columns": ["k", "amount"]},
            ]
        }
    )
    expect_valid("J-R01-MULTI-TABLES", jr01, "from t\nselect {amount}\n", ("amount",))
    jr02 = json.dumps(
        {
            "tables": [
                {"path": ["t"], "columns": ["tables", "columns", "path"]},
            ]
        }
    )
    expect_valid(
        "J-R02-KEYWORD-LIKE-COLUMNS",
        jr02,
        "from t\nselect {tables, columns, path}\n",
        ("tables", "columns", "path"),
    )
    jr03 = '{"tables":[{"columns":["id","amount"],"path":["t"]}]}'
    expect_valid("J-R03-KEY-ORDER", jr03, "from t\nselect {id}\n", ("id",))
    jr04 = r'{"tables":[{"path":["t"],"columns":["a\"b","c\\d"]}]}'
    expect_valid("J-R04-QUOTE-BACKSLASH-COLUMNS", jr04, "from t\nselect {*}\n", ("SELECT",))
    jr05 = r'{"tables":[{"path":["\u0074"],"columns":["id","\u0061mount"]}]}'
    expect_valid("J-R05-UNICODE-ESCAPES", jr05, "from t\nselect {amount}\n", ("amount",))
    expect_valid("J-R06-EMPTY-CATALOG", '{"tables":[]}', "from t\nderive {amount = amount * 2}\n", ("SELECT",))
    jr07 = json.dumps({"tables": [{"path": ["t"], "columns": [" "]}]})
    expect_valid("J-R07-SINGLE-SPACE", jr07, "from t\nselect {` `}\n", ('" "',))
    jr08 = json.dumps(
        {
            "tables": [
                {"path": ["a"], "columns": ["tables", "columns", "path"]},
                {"path": ["b"], "columns": ["path", "tables", "columns"]},
            ]
        }
    )
    expect_valid("J-R08-MULTI-SCOPE-REPEAT-KEYS", jr08, "from a\nselect {tables}\n", ("tables",))
    return results


# ---------------------------------------------------------------------------
# Main evaluation
# ---------------------------------------------------------------------------


def build_clearing(
    compiler: SchemaCompiler,
    baseline_doc: dict[str, Any],
    result_by_id: dict[str, base.CaseResult],
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    known = baseline_doc.get("known_failures")
    if not isinstance(known, list):
        raise RuntimeError("baseline JSON missing known_failures array")
    b03_ids = [entry["case_id"] for entry in known if entry.get("defect") == "B03"]
    items: list[dict[str, Any]] = []
    for case_id in b03_ids:
        category = categorize_b03_id(case_id)
        result = result_by_id.get(case_id)
        classification = "NOT_EXECUTED"
        detail = "no schema-aware execution produced for this baseline failure ID"
        result_status = ""
        extra_fields: dict[str, Any] = {}
        if result is not None:
            result_status = result.status.value
            if result.status is base.Status.MATCH:
                classification = "FIXED_WITH_SCHEMA"
                detail = ""
            elif case_id in B03D_APPROVED_IDS and result.status is base.Status.SHAPE_MISMATCH:
                side = "INNER" if "-INNER-" in case_id else "LEFT"
                method = "VIEW" if case_id.endswith("-VIEW") else "CTAS"
                ok, reason, summary = verify_b03d_mid_semantics(compiler, side, method)
                extra_fields = {
                    "frozen_result_status": result.status.value,
                    "contract_basis": B03D_CONTRACT_BASIS,
                    "schema_contract_status": "MATCH" if ok else "FAIL",
                    "contract_summary": summary,
                }
                if ok:
                    classification = "FIXED_WITH_SCHEMA"
                    detail = (
                        "frozen Batch 1A raw status preserved as SHAPE_MISMATCH; "
                        "formal schema-aware B03-D alias-last contract verified "
                        f"(layout={summary['physical_columns'] if summary else None}, "
                        f"sum={summary['sum_amount'] if summary else None})"
                    )
                else:
                    classification = "STILL_FAILING"
                    detail = (
                        f"{result.status.value}: {result.detail}; "
                        f"independent B03-D contract failed: {reason}"
                    )
            else:
                classification = "STILL_FAILING"
                detail = f"{result.status.value}: {result.detail}"
        item = {
            "case_id": case_id,
            "category": category,
            "classification": classification,
            "result_status": result_status,
            "frozen_result_status": result_status,
            "detail": detail,
        }
        item.update(extra_fields)
        items.append(item)
    by_class = Counter(item["classification"] for item in items)
    by_cat = Counter(item["category"] for item in items)
    by_cat_class: dict[str, dict[str, int]] = {}
    for category in sorted(by_cat):
        counts = Counter(
            item["classification"] for item in items if item["category"] == category
        )
        by_cat_class[category] = dict(sorted(counts.items()))
    contract_basis_counts = Counter(
        item.get("contract_basis")
        for item in items
        if item.get("contract_basis") is not None
    )
    return items, {
        "total": len(items),
        "by_classification": dict(sorted(by_class.items())),
        "by_category": dict(sorted(by_cat.items())),
        "by_category_classification": by_cat_class,
        "contract_basis": dict(sorted(contract_basis_counts.items())),
    }


# ---------------------------------------------------------------------------
# Batch 1B Round 3 permanent regressions: field binding provenance and
# deterministic propagation (JOIN syntax forms, mixed-frame derive stages,
# metamorphic relations, multi-entry consistency, checker self-proof, stress)
# ---------------------------------------------------------------------------


def _r3_schemas() -> list[tuple[str, SchemaTables | None]]:
    """Round 3 schema availability matrix S0..S5.

    S0: no schema option supplied at all (schema-unaware path)
    S1: closed schema for t only (u stays OPEN wildcard)
    S2: closed schema for u only (t stays OPEN wildcard)
    S3: closed schema for both t and u
    S4: unrelated catalog table only (t/u stay OPEN; must not pollute)
    S5: explicit empty catalog `{"tables":[]}`
    """
    return [
        ("S0", None),
        ("S1", t_catalog()),
        ("S2", [(["u"], list(U_COLS))]),
        ("S3", tu_catalog()),
        ("S4", [(["unrelated"], ["id", "amount"])]),
        ("S5", []),
    ]


def _r3_compile_ambiguous_ok(outcome: base.CompileOutcome) -> bool:
    """Pure validator used both by checks and by negative self-proof injection."""
    return (
        (not outcome.ok)
        and outcome.rc != 0
        and "error[ambiguous_column]" in outcome.stderr
    )


def _r3_relation_matches(
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    got_names: Sequence[str],
    got_rows: Sequence[Sequence[Any]],
    ordered: bool = False,
) -> tuple[bool, str]:
    status, detail = base.classify_relation(
        list(expected_names),
        [tuple(r) for r in expected_rows],
        list(got_names),
        [tuple(r) for r in got_rows],
        ordered,
    )
    if status is base.Status.MATCH:
        return True, ""
    return False, f"{status.value}: {detail}"


def _r3_lineage_has_source(
    sources: Any,
    table_path: Sequence[str],
    column: str,
) -> bool:
    if not isinstance(sources, list):
        return False
    want_path = [str(p) for p in table_path]
    for src in sources:
        if not isinstance(src, dict):
            continue
        if (
            src.get("kind") == "extern_table"
            and list(src.get("table_path") or []) == want_path
            and src.get("column") == column
        ):
            return True
    return False


def _r3_canonical_rows(rows: Sequence[Sequence[Any]]) -> tuple[Any, ...]:
    return tuple(sorted(base.typed_row(tuple(r)) for r in rows))


def _r3_exec_outcome(
    compiler: SchemaCompiler,
    source: str,
    tables: SchemaTables | None,
    *,
    rows: list[tuple[Any, ...]] | None = None,
    extra_sql: str = "",
    ordered: bool = False,
) -> base.CompileOutcome:
    if tables is None:
        return compiler.compile_no_schema(source)
    return compiler.compile_catalog(source, tables)


def _r3_ambiguous_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    tables: SchemaTables | None,
    *,
    expected_detail: str = "ambiguous_column",
) -> CheckResult:
    outcome = _r3_exec_outcome(compiler, source, tables)
    passed = _r3_compile_ambiguous_ok(outcome)
    detail = ""
    if not passed:
        if outcome.ok:
            detail = f"expected error[ambiguous_column] but compiled: {outcome.sql[:180]}"
        else:
            detail = f"expected error[ambiguous_column], rc={outcome.rc}, stderr={outcome.stderr[:260]}"
    return CheckResult(
        case_id,
        section,
        passed,
        detail,
        outcome.sql,
        expected={"error_code": expected_detail},
        observed={"rc": outcome.rc, "stderr": outcome.stderr[:320]},
    )


def _r3_sql_query_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    tables: SchemaTables | None,
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    *,
    rows: list[tuple[Any, ...]] | None = None,
    extra_sql: str = base.JOIN_INNER_EXTRA,
    ordered: bool = False,
) -> CheckResult:
    actual_rows = base.DATA_D0 if rows is None else rows
    outcome = _r3_exec_outcome(compiler, source, tables)
    if not outcome.ok:
        return CheckResult(
            case_id,
            section,
            False,
            f"compile failed rc={outcome.rc}: {outcome.stderr[:300]}",
            outcome.sql,
            expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
            observed={"rc": outcome.rc, "stderr": outcome.stderr[:400]},
        )
    con = base.fresh_sqlite(actual_rows, extra_sql)
    try:
        try:
            names, got_rows = base.execute_query(con, outcome.sql)
        except sqlite3.Error as exc:
            return CheckResult(
                case_id, section, False, f"SQLite execute error: {exc}", outcome.sql
            )
    finally:
        con.close()
    passed, detail = _r3_relation_matches(
        expected_names, expected_rows, names, got_rows, ordered
    )
    return CheckResult(
        case_id,
        section,
        passed,
        detail,
        outcome.sql,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={"columns": names, "rows": [list(r) for r in got_rows]},
    )


def _r3_exec_signature(
    compiler: SchemaCompiler,
    source: str,
    tables: SchemaTables | None,
    *,
    rows: list[tuple[Any, ...]] | None = None,
    extra_sql: str = base.JOIN_INNER_EXTRA,
) -> tuple[Any, ...]:
    """Comparable semantic signature: error code or canonical typed rows."""
    outcome = _r3_exec_outcome(compiler, source, tables)
    if not outcome.ok:
        if "error[ambiguous_column]" in outcome.stderr:
            return ("ERROR", "ambiguous_column")
        first = outcome.stderr.strip().splitlines()[0] if outcome.stderr.strip() else ""
        return ("ERROR", first[:160])
    actual_rows = base.DATA_D0 if rows is None else rows
    con = base.fresh_sqlite(actual_rows, extra_sql)
    try:
        names, got_rows = base.execute_query(con, outcome.sql)
    except sqlite3.Error as exc:
        return ("SQL_ERROR", str(exc))
    finally:
        con.close()
    return (
        "OK",
        tuple(names),
        tuple(sorted(base.typed_row(r) for r in got_rows)),
    )


def _r3_join_forms() -> dict[str, str]:
    direct = "from t\njoin u (t.id == u.k)"
    return {
        "J01": direct,
        "J02": direct + "\nselect {*}",
        "J03": direct + "\nselect {*}\nselect {*}",
        "J04": "let q = (\n" + direct + "\n)\nfrom q",
        "J05": "let q = (\n" + direct + "\nselect {*}\n)\nfrom q",
        "J06": "let q = (\n" + direct + "\n)\nfrom q\nselect {*}",
        "J07": "let q = (\n" + direct + "\n)\nlet r = (\nfrom q\nselect {*}\n)\nfrom r",
        "J08": "from a=t\njoin b=u (a.id == b.k)",
        "J09": "from t\njoin side:left u (t.id == u.k)",
        "J10": "let q = (\n" + direct + "\n)\nlet r = (\nfrom q\n)\nfrom r",
    }


def run_round3_join_provenance_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    section = "r3-join-provenance"
    schemas = _r3_schemas()
    schema_map = {sid: tables for sid, tables in schemas}
    forms = _r3_join_forms()
    direct = forms["J01"]

    # J01..J10 x S0..S5: every supported pass-through organization keeps the
    # unqualified `amount` ambiguity.
    for jid, body in forms.items():
        q = body + "\naggregate {s = sum amount}\n"
        for sid, tables in schemas:
            results.append(
                _r3_ambiguous_check(
                    compiler,
                    f"R3J-FORM-{jid}-{sid}-AGG",
                    section,
                    q,
                    tables,
                )
            )

    # Consumer forms on direct / select-star / LET bodies under partial and full schemas.
    consumer_templates: dict[str, str] = {
        "SELECT": "{rel}\nselect {amount}\n",
        "FILTER": "{rel}\nfilter amount > 0\nselect {amount}\n",
        "DERIVE": "{rel}\nderive {result = amount + 1}\nselect {result}\n",
        "SORT": "{rel}\nsort amount\ntake 1\nselect {amount}\n",
        "GROUP": "{rel}\ngroup amount (aggregate {n = count this})\n",
        "WINDOW": "{rel}\nwindow sort:amount (derive {rn = row_number this})\nselect {amount, rn}\n",
        "FUNC_ARG": "let plus_one = x -> x + 1\n{rel}\nderive {result = plus_one amount}\nselect {result}\n",
        "THIS": "{rel}\nderive {result = this.amount + 1}\nselect {result}\n",
    }
    for jid in ("J01", "J02", "J04"):
        body = forms[jid]
        for sid in ("S1", "S2", "S3"):
            tables = schema_map[sid]
            for cname, tpl in consumer_templates.items():
                q = tpl.replace("{rel}", body)
                results.append(
                    _r3_ambiguous_check(
                        compiler,
                        f"R3J-CONSUMER-{cname}-{jid}-{sid}",
                        section,
                        q,
                        tables,
                    )
                )

    # Outer LET alias-qualified ambiguity (`q.amount`) across S0..S5.
    for sid, tables in schemas:
        q = "let q = (\n" + direct + "\n)\nfrom q\nselect {q.amount}\n"
        results.append(
            _r3_ambiguous_check(
                compiler,
                f"R3J-LET-ALIAS-QUALIFIED-{sid}",
                section,
                q,
                tables,
            )
        )

    # Explicit disambiguation positives under all schema states.
    positive_queries: list[tuple[str, str, tuple[str, ...], list[tuple[Any, ...]], str]] = [
        ("SUM-T", direct + "\naggregate {s = sum t.amount}\n", ("s",), [(30,)], base.JOIN_INNER_EXTRA),
        ("SUM-U", direct + "\naggregate {s = sum u.amount}\n", ("s",), [(300,)], base.JOIN_INNER_EXTRA),
        ("CHOSEN-T", direct + "\nselect {chosen = t.amount}\naggregate {s = sum chosen}\n", ("s",), [(30,)], base.JOIN_INNER_EXTRA),
        ("CHOSEN-U", direct + "\nselect {chosen = u.amount}\naggregate {s = sum chosen}\n", ("s",), [(300,)], base.JOIN_INNER_EXTRA),
        ("SELECT-T-AMOUNT", direct + "\nselect {t.amount}\n", ("amount",), [(9,), (2,), (13,), (6,)], base.JOIN_INNER_EXTRA),
        ("SELECT-U-AMOUNT", direct + "\nselect {u.amount}\n", ("amount",), [(90,), (20,), (130,), (60,)], base.JOIN_INNER_EXTRA),
        ("SELECT-T-STAR", direct + "\nselect {t.*}\naggregate {s = sum amount}\n", ("s",), [(30,)], base.JOIN_INNER_EXTRA),
        ("SELECT-U-STAR", direct + "\nselect {u.*}\naggregate {s = sum amount}\n", ("s",), [(300,)], base.JOIN_INNER_EXTRA),
        ("STAR-CHOSEN-T", direct + "\nselect {*, chosen = t.amount}\naggregate {s = sum chosen}\n", ("s",), [(30,)], base.JOIN_INNER_EXTRA),
        (
            "LEFT-CHOSEN-U",
            "from t\njoin side:left u (t.id == u.k)\nselect {chosen = u.amount}\naggregate {s = sum chosen}\n",
            ("s",),
            [(240,)],
            base.JOIN_LEFT_EXTRA,
        ),
        (
            "LEFT-CHOSEN-T",
            "from t\njoin side:left u (t.id == u.k)\nselect {chosen = t.amount}\naggregate {s = sum chosen}\n",
            ("s",),
            [(30,)],
            base.JOIN_LEFT_EXTRA,
        ),
    ]
    for qname, q, names, rows, extra in positive_queries:
        for sid, tables in schemas:
            results.append(
                _r3_sql_query_check(
                    compiler,
                    f"R3J-POS-{qname}-{sid}",
                    section,
                    q,
                    tables,
                    names,
                    rows,
                    extra_sql=extra,
                )
            )

    # Elimination then re-introduction of an independent OPEN relation.
    v_extra = (
        "CREATE TABLE v (k INTEGER, amount INTEGER);\n"
        "INSERT INTO v VALUES (1, 7), (2, 8), (3, 9), (4, 10);\n"
    )
    elim_star = (
        direct
        + "\nselect {t.*}\njoin v (t.id == v.k)\naggregate {s = sum amount}\n"
    )
    for sid, tables in schemas:
        results.append(
            _r3_ambiguous_check(
                compiler,
                f"R3J-ELIM-REINTRO-STAR-{sid}",
                section,
                elim_star,
                tables,
            )
        )
    elim_selected = (
        direct
        + "\nselect {t.id, t.amount}\njoin v (t.id == v.k)\naggregate {s = sum amount}\n"
    )
    for sid in ("S1", "S3"):
        results.append(
            _r3_ambiguous_check(
                compiler,
                f"R3J-ELIM-REINTRO-SELECTED-{sid}",
                section,
                elim_selected,
                schema_map[sid],
            )
        )
    elim_chosen = (
        direct
        + "\nselect {t.id, chosen = t.amount}\njoin v (t.id == v.k)\naggregate {s = sum chosen}\n"
    )
    for sid in ("S1", "S3"):
        results.append(
            _r3_ambiguous_check(
                compiler,
                f"R3J-ELIM-REINTRO-CHOSEN-{sid}",
                section,
                elim_chosen,
                schema_map[sid],
            )
        )

    # Self-join and multiple LET instantiations: separate instances, no shared binding state.
    self_q = "let q = (\nfrom t\nselect {id, amount}\n)\nfrom a=q\njoin b=q (a.id == b.id)\nselect {x = a.amount, y = b.amount}\n"
    for sid in ("S0", "S1"):
        results.append(
            _r3_sql_query_check(
                compiler,
                f"R3J-SELFJOIN-LET-{sid}",
                section,
                self_q,
                schema_map[sid],
                ("x", "y"),
                [(9, 9), (2, 2), (13, 13), (6, 6)],
            )
        )
    self_amb = "let q = (\nfrom t\nselect {id, amount}\n)\nfrom a=q\njoin b=q (a.id == b.id)\nselect {amount}\n"
    for sid in ("S0", "S1"):
        results.append(
            _r3_ambiguous_check(
                compiler,
                f"R3J-SELFJOIN-LET-AMBIGUOUS-{sid}",
                section,
                self_amb,
                schema_map[sid],
            )
        )
    two_let = (
        "let q = (\nfrom t\nselect {id, amount}\n)\n"
        "let r = (\nfrom q\nselect {id, amount}\n)\n"
        "from q\njoin r (q.id == r.id)\nselect {x = q.amount, y = r.amount}\n"
    )
    results.append(
        _r3_sql_query_check(
            compiler,
            "R3J-MULTI-LET-INSTANCES-S0",
            section,
            two_let,
            None,
            ("x", "y"),
            [(9, 9), (2, 2), (13, 13), (6, 6)],
        )
    )
    return results


_R3_T_SPECS = [
    ("T1", "derive {own = t.amount * 2}"),
    ("T2", "derive {own = t.amount + 2}"),
    ("T3", "derive {own = 50}"),
    ("T4", "derive {own = -t.amount}"),
    ("T5", "sort t.id\nderive {own = row_number this}"),
    ("T6", "sort t.id\nderive {own = lag 1 t.amount}"),
]

_R3_C_SPECS = [
    ("C1", "derive {own = 100, other = own + 1}", "select {own, other}"),
    ("C2", "derive {other = own + 1, own = 100}", "select {own, other}"),
    ("C3", "derive {own = own + 1, other = own + 1}", "select {own, other}"),
    ("C4", "derive {own = 0, other = own}", "select {own, other}"),
    (
        "C5",
        "derive {own = 100, other = own + 1, third = other * 2}",
        "select {own, other, third}",
    ),
]

_R3_ORG_FORMS = [
    "DIRECT",
    "SELECT_STAR",
    "DOUBLE_STAR",
    "LET_INNER",
    "LET_INNER_STAR",
    "LET_WHOLE",
]


def _r3_mixed_source(org: str, t_body: str, c_body: str, final_select: str) -> str:
    direct = "from t\njoin u (t.id == u.k)"
    if org == "DIRECT":
        return f"{direct}\n{t_body}\n{c_body}\n{final_select}\n"
    if org == "SELECT_STAR":
        return f"{direct}\n{t_body}\nselect {{*}}\n{c_body}\n{final_select}\n"
    if org == "DOUBLE_STAR":
        return (
            f"{direct}\n{t_body}\nselect {{*}}\nselect {{*}}\n{c_body}\n{final_select}\n"
        )
    if org == "LET_INNER":
        return f"let q = (\n{direct}\n{t_body}\n)\nfrom q\n{c_body}\n{final_select}\n"
    if org == "LET_INNER_STAR":
        return (
            f"let q = (\n{direct}\n{t_body}\nselect {{*}}\n)\n"
            f"from q\nselect {{*}}\n{c_body}\n{final_select}\n"
        )
    if org == "LET_WHOLE":
        return (
            f"let q = (\n{direct}\n{t_body}\n{c_body}\n{final_select}\n)\nfrom q\n"
        )
    raise ValueError(org)


def _r3_oracle_t(tcode: str, rows: Sequence[tuple[Any, ...]]) -> list[dict[str, Any]]:
    data = [{"id": r[0], "amount": r[1], "dept": r[2]} for r in rows]
    if tcode == "T1":
        for r in data:
            r["own"] = None if r["amount"] is None else r["amount"] * 2
    elif tcode == "T2":
        for r in data:
            r["own"] = None if r["amount"] is None else r["amount"] + 2
    elif tcode == "T3":
        for r in data:
            r["own"] = 50
    elif tcode == "T4":
        for r in data:
            r["own"] = None if r["amount"] is None else -r["amount"]
    elif tcode == "T5":
        data = sorted(data, key=lambda x: x["id"])
        for idx, r in enumerate(data, start=1):
            r["own"] = idx
    elif tcode == "T6":
        data = sorted(data, key=lambda x: x["id"])
        prev = None
        for r in data:
            cur = r["amount"]
            r["own"] = prev
            prev = cur
    else:
        raise ValueError(tcode)
    return data


def _r3_oracle_c(
    ccode: str,
    data: Sequence[dict[str, Any]],
) -> tuple[list[str], list[tuple[Any, ...]]]:
    out: list[tuple[Any, ...]] = []
    for r in data:
        old = r["own"]
        inc = None if old is None else old + 1
        if ccode in ("C1", "C2"):
            out.append((100, inc))
        elif ccode == "C3":
            out.append((inc, inc))
        elif ccode == "C4":
            out.append((0, old))
        elif ccode == "C5":
            third = None if inc is None else inc * 2
            out.append((100, inc, third))
        else:
            raise ValueError(ccode)
    if ccode == "C5":
        return ["own", "other", "third"], out
    return ["own", "other"], out


def run_round3_mixed_frame_derive_suite(
    compiler: SchemaCompiler,
) -> tuple[list[CheckResult], dict[str, Any], dict[str, Any]]:
    """2 datasets x 6 stage ops x 5 same-group overwrites x 6 organizations = 360.

    Main matrix runs under S1 (only t schema supplied; u remains open wildcard).
    Representative cross-schema validation repeats D0 across all 6x5x6 under S2
    (u-only) and S3 (both schemas): 360 extra executions.
    """
    results: list[CheckResult] = []
    main_stats = {
        "attempted": 0,
        "passed": 0,
        "failed": 0,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": 0,
    }
    cross_stats = {
        "attempted": 0,
        "passed": 0,
        "failed": 0,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": 0,
    }
    section = "r3-mixed-matrix"
    cross_section = "r3-mixed-schema-cross"

    def run_one(
        ds: str,
        tcode: str,
        t_body: str,
        ccode: str,
        c_body: str,
        final_select: str,
        org: str,
        sid: str,
        tables: SchemaTables | None,
        stats: dict[str, int],
        sect: str,
    ) -> CheckResult:
        cid = f"R3M-{sid}-{ds}-{tcode}-{ccode}-{org}"
        stats["attempted"] += 1
        try:
            rows = base.DATASETS[ds]
            oracle_t = _r3_oracle_t(tcode, rows)
            exp_names, exp_rows = _r3_oracle_c(ccode, oracle_t)
            source = _r3_mixed_source(org, t_body, c_body, final_select)
            check = _r3_sql_query_check(
                compiler,
                cid,
                sect,
                source,
                tables,
                exp_names,
                exp_rows,
                rows=rows,
                extra_sql=base.JOIN_INNER_EXTRA,
            )
            if check.passed:
                stats["passed"] += 1
            else:
                stats["failed"] += 1
            return check
        except Exception as exc:
            stats["harness_errors"] += 1
            stats["failed"] += 1
            return CheckResult(
                cid,
                sect,
                False,
                f"HARNESS_ERROR: {type(exc).__name__}: {exc}",
                notes={"harness_error": True},
            )

    for ds in ("D0", "D1"):
        rows = base.DATASETS[ds]
        for tcode, t_body in _R3_T_SPECS:
            base_data = _r3_oracle_t(tcode, rows)
            for ccode, c_body, final_select in _R3_C_SPECS:
                for org in _R3_ORG_FORMS:
                    results.append(
                        run_one(
                            ds,
                            tcode,
                            t_body,
                            ccode,
                            c_body,
                            final_select,
                            org,
                            "S1",
                            t_catalog(),
                            main_stats,
                            section,
                        )
                    )

    for sid, tables in (
        ("S2", [(["u"], list(U_COLS))]),
        ("S3", tu_catalog()),
    ):
        for tcode, t_body in _R3_T_SPECS:
            for ccode, c_body, final_select in _R3_C_SPECS:
                for org in _R3_ORG_FORMS:
                    results.append(
                        run_one(
                            "D0",
                            tcode,
                            t_body,
                            ccode,
                            c_body,
                            final_select,
                            org,
                            sid,
                            tables,
                            cross_stats,
                            cross_section,
                        )
                    )
    return results, main_stats, cross_stats


def run_round3_metamorphic_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    section = "r3-metamorphic"
    schemas = dict(_r3_schemas())
    direct = "from t\njoin u (t.id == u.k)"
    amb_base = direct + "\naggregate {s = sum amount}\n"
    pos_base = direct + "\naggregate {s = sum t.amount}\n"
    pos_u = direct + "\naggregate {s = sum u.amount}\n"

    # MR-P01: pass-through select {*} identity for ambiguity and positive queries.
    p01_problems: list[str] = []
    for sid in ("S0", "S1", "S2", "S3"):
        tables = schemas[sid]
        variants = [
            ("AMB", amb_base, direct + "\nselect {*}\naggregate {s = sum amount}\n"),
            ("POS-T", pos_base, direct + "\nselect {*}\naggregate {s = sum t.amount}\n"),
            ("POS-U", pos_u, direct + "\nselect {*}\naggregate {s = sum u.amount}\n"),
        ]
        for name, left, right in variants:
            a = _r3_exec_signature(compiler, left, tables)
            b = _r3_exec_signature(compiler, right, tables)
            if a != b:
                p01_problems.append(f"{sid}-{name}: {a} != {b}")
    results.append(
        CheckResult(
            "MR-P01-PASS-THROUGH-IDENTITY",
            section,
            not p01_problems,
            "; ".join(p01_problems[:12]),
        )
    )

    # MR-P02: repeated select {*} idempotence.
    p02_problems: list[str] = []
    for sid in ("S0", "S1", "S2", "S3"):
        tables = schemas[sid]
        q1 = direct + "\nselect {*}\naggregate {s = sum amount}\n"
        q2 = direct + "\nselect {*}\nselect {*}\naggregate {s = sum amount}\n"
        q3 = direct + "\nselect {*}\nselect {*}\nselect {*}\naggregate {s = sum amount}\n"
        sigs = [_r3_exec_signature(compiler, q, tables) for q in (q1, q2, q3)]
        if not (sigs[0] == sigs[1] == sigs[2] and sigs[0] == ("ERROR", "ambiguous_column")):
            p02_problems.append(f"{sid}: {sigs}")
        p1 = direct + "\naggregate {s = sum t.amount}\n"
        p2 = direct + "\nselect {*}\nselect {*}\naggregate {s = sum t.amount}\n"
        if _r3_exec_signature(compiler, p1, tables) != _r3_exec_signature(compiler, p2, tables):
            p02_problems.append(f"{sid}: positive repeated select* differs")
    results.append(
        CheckResult(
            "MR-P02-REPEATED-STAR-IDEMPOTENT",
            section,
            not p02_problems,
            "; ".join(p02_problems[:12]),
        )
    )

    # MR-P03: LET wrapper equivalence (consumers not requiring outer alias qualifier).
    # The wrapped relation is exported from a LET; consumers use unqualified names or
    # name the chosen column inside the wrapped body where the original alias still exists.
    p03_problems: list[str] = []
    for sid in ("S0", "S1", "S2", "S3"):
        tables = schemas[sid]
        pairs = (
            (
                "AMB",
                amb_base,
                "let q = (\n" + direct + "\n)\nfrom q\naggregate {s = sum amount}\n",
            ),
            (
                "AMB-STAR",
                direct + "\nselect {*}\naggregate {s = sum amount}\n",
                "let q = (\n"
                + direct
                + "\nselect {*}\n)\nfrom q\naggregate {s = sum amount}\n",
            ),
            (
                "POS-T",
                direct + "\nselect {chosen = t.amount}\naggregate {s = sum chosen}\n",
                "let q = (\n"
                + direct
                + "\nselect {chosen = t.amount}\n)\nfrom q\naggregate {s = sum chosen}\n",
            ),
            (
                "POS-U",
                direct + "\nselect {chosen = u.amount}\naggregate {s = sum chosen}\n",
                "let q = (\n"
                + direct
                + "\nselect {chosen = u.amount}\n)\nfrom q\naggregate {s = sum chosen}\n",
            ),
        )
        for name, body, wrapped in pairs:
            a = _r3_exec_signature(compiler, body, tables)
            b = _r3_exec_signature(compiler, wrapped, tables)
            if a != b:
                p03_problems.append(f"{sid}-{name}: {a} != {b}")
        if _r3_exec_signature(compiler, pairs[0][1], tables) != (
            "ERROR",
            "ambiguous_column",
        ):
            p03_problems.append(f"{sid}-AMB: expected ambiguous baseline")
        if _r3_exec_signature(compiler, pairs[2][1], tables) != (
            "OK",
            ("s",),
            ((("int", 30),),),
        ):
            p03_problems.append(f"{sid}-POS-T: expected 30 baseline")
    results.append(
        CheckResult(
            "MR-P03-LET-WRAPPER-EQUIVALENCE",
            section,
            not p03_problems,
            "; ".join(p03_problems[:12]),
        )
    )

    # MR-P04: nested LET wrappers preserve error/value semantics.
    p04_problems: list[str] = []
    for sid in ("S0", "S1", "S2", "S3"):
        tables = schemas[sid]
        cases = (
            ("AMB", direct, "aggregate {s = sum amount}"),
            (
                "POS-T",
                direct + "\nselect {chosen = t.amount}",
                "aggregate {s = sum chosen}",
            ),
        )
        for name, inner, consumer in cases:
            q0 = "let q0 = (\n" + inner + "\n)\nfrom q0\n" + consumer + "\n"
            q1 = (
                "let q0 = (\n"
                + inner
                + "\n)\n"
                + "let q1 = (\nfrom q0\n)\n"
                + "from q1\n"
                + consumer
                + "\n"
            )
            q2 = (
                "let q0 = (\n"
                + inner
                + "\n)\n"
                + "let q1 = (\nfrom q0\n)\n"
                + "let q2 = (\nfrom q1\n)\n"
                + "from q2\n"
                + consumer
                + "\n"
            )
            sigs = [_r3_exec_signature(compiler, q, tables) for q in (q0, q1, q2)]
            if not (sigs[0] == sigs[1] == sigs[2]):
                p04_problems.append(f"{sid}-{name}: {sigs}")
            if name == "AMB" and sigs[0] != ("ERROR", "ambiguous_column"):
                p04_problems.append(f"{sid}-AMB: expected ambiguous, got {sigs[0]}")
            if name == "POS-T" and sigs[0] != (
                "OK",
                ("s",),
                ((("int", 30),),),
            ):
                p04_problems.append(f"{sid}-POS-T: expected 30, got {sigs[0]}")
    results.append(
        CheckResult(
            "MR-P04-NESTED-LET-EQUIVALENCE",
            section,
            not p04_problems,
            "; ".join(p04_problems[:12]),
        )
    )

    # MR-P05: explicit disambiguation with/without alias stays equivalent.
    p05_problems: list[str] = []
    for sid in ("S1", "S2", "S3"):
        tables = schemas[sid]
        pairs = [
            (
                direct + "\nselect {t.amount}\naggregate {s = sum amount}\n",
                direct + "\nselect {chosen = t.amount}\naggregate {s = sum chosen}\n",
                30,
            ),
            (
                direct + "\nselect {u.amount}\naggregate {s = sum amount}\n",
                direct + "\nselect {chosen = u.amount}\naggregate {s = sum chosen}\n",
                300,
            ),
        ]
        for left, right, want in pairs:
            a = _r3_exec_signature(compiler, left, tables)
            b = _r3_exec_signature(compiler, right, tables)
            if a != b or a[0] != "OK" or a[2] != _r3_canonical_rows([(want,)]):
                p05_problems.append(f"{sid}: {a} / {b} want {want}")
    results.append(
        CheckResult(
            "MR-P05-EXPLICIT-DISAMBIGUATION-EQUIVALENT",
            section,
            not p05_problems,
            "; ".join(p05_problems[:12]),
        )
    )

    # MR-P06: swapping which side supplies schema never picks 30/300.
    p06_problems: list[str] = []
    for name, q in (
        ("STANDARD", direct + "\naggregate {s = sum amount}\n"),
        ("SWAPPED", "from u\njoin t (u.k == t.id)\naggregate {s = sum amount}\n"),
        ("SELECT-STAR", direct + "\nselect {*}\naggregate {s = sum amount}\n"),
    ):
        for sid in ("S1", "S2"):
            sig = _r3_exec_signature(compiler, q, schemas[sid])
            if sig != ("ERROR", "ambiguous_column"):
                p06_problems.append(f"{name}-{sid}: {sig}")
    results.append(
        CheckResult(
            "MR-P06-SCHEMA-SWAP-NO-LEAK",
            section,
            not p06_problems,
            "; ".join(p06_problems[:12]),
        )
    )

    # MR-P07: compute then pass-through select* identity.
    p07_problems: list[str] = []
    base_compute = (
        direct
        + "\nderive {own = t.amount * 2}\n"
        + "derive {own = 100, other = own + 1}\n"
        + "select {own, other}\n"
    )
    pass_compute = (
        direct
        + "\nderive {own = t.amount * 2}\n"
        + "select {*}\n"
        + "derive {own = 100, other = own + 1}\n"
        + "select {own, other}\n"
    )
    let_compute = (
        "let q = (\n"
        + direct
        + "\nderive {own = t.amount * 2}\n"
        + "derive {own = 100, other = own + 1}\n"
        + ")\nfrom q\nselect {own, other}\n"
    )
    for sid in ("S1", "S2", "S3"):
        tables = schemas[sid]
        sigs = [
            _r3_exec_signature(compiler, q, tables, extra_sql=base.JOIN_INNER_EXTRA)
            for q in (base_compute, pass_compute, let_compute)
        ]
        if not (sigs[0] == sigs[1] == sigs[2]):
            p07_problems.append(f"{sid}: {sigs}")
    results.append(
        CheckResult(
            "MR-P07-COMPUTE-PASS-THROUGH-IDENTITY",
            section,
            not p07_problems,
            "; ".join(p07_problems[:12]),
        )
    )

    # MR-P08: eliminate wildcard via select {own} then overwrite; compare direct mixed frame.
    p08_problems: list[str] = []
    eliminated_compute = (
        direct
        + "\nderive {own = t.amount * 2}\n"
        + "select {own}\n"
        + "derive {own = 100, other = own + 1}\n"
        + "select {other}\n"
    )
    direct_other = (
        direct
        + "\nderive {own = t.amount * 2}\n"
        + "derive {own = 100, other = own + 1}\n"
        + "select {other}\n"
    )
    expected_other = _r3_canonical_rows([(19,), (5,), (27,), (13,)])
    for sid in ("S1", "S2", "S3"):
        tables = schemas[sid]
        a = _r3_exec_signature(compiler, direct_other, tables, extra_sql=base.JOIN_INNER_EXTRA)
        b = _r3_exec_signature(compiler, eliminated_compute, tables, extra_sql=base.JOIN_INNER_EXTRA)
        if a != b or a[0] != "OK":
            p08_problems.append(f"{sid}: {a} != {b}")
        elif a[2] != expected_other:
            p08_problems.append(f"{sid}: unexpected values {a[2]}")
    results.append(
        CheckResult(
            "MR-P08-ELIMINATE-THEN-OVERWRITE",
            section,
            not p08_problems,
            "; ".join(p08_problems[:12]),
        )
    )

    # MR-P09: RHS order swap (C1 vs C2) across datasets under S1/S2/S3.
    p09_problems: list[str] = []
    for sid in ("S1", "S2", "S3"):
        tables = schemas[sid]
        for ds in ("D0", "D1"):
            rows = base.DATASETS[ds]
            q_c1 = (
                direct
                + "\nderive {own = t.amount * 2}\n"
                + "derive {own = 100, other = own + 1}\n"
                + "select {own, other}\n"
            )
            q_c2 = (
                direct
                + "\nderive {own = t.amount * 2}\n"
                + "derive {other = own + 1, own = 100}\n"
                + "select {own, other}\n"
            )
            a = _r3_exec_signature(compiler, q_c1, tables, rows=rows, extra_sql=base.JOIN_INNER_EXTRA)
            b = _r3_exec_signature(compiler, q_c2, tables, rows=rows, extra_sql=base.JOIN_INNER_EXTRA)
            if a != b or a[0] != "OK":
                p09_problems.append(f"{sid}-{ds}: {a} != {b}")
    results.append(
        CheckResult(
            "MR-P09-RHS-ORDER-SWAP",
            section,
            not p09_problems,
            "; ".join(p09_problems[:12]),
        )
    )

    # MR-P10: unrelated declarations / schema tables must not pollute a relation.
    p10_problems: list[str] = []
    z_only_schema: SchemaTables = [(["z"], ["id", "amount"])]
    unrelated_prefix = "let unused = (\nfrom z\nselect {id, amount}\n)\n"
    base_amb = direct + "\naggregate {s = sum amount}\n"
    base_amb_star = direct + "\nselect {*}\naggregate {s = sum amount}\n"
    base_pos = direct + "\naggregate {s = sum t.amount}\n"
    for name, q in (("AMB", base_amb), ("AMB-STAR", base_amb_star), ("POS", base_pos)):
        plain = _r3_exec_signature(compiler, q, z_only_schema)
        with_unused = _r3_exec_signature(
            compiler, unrelated_prefix + q, z_only_schema, extra_sql=base.JOIN_INNER_EXTRA
        )
        if plain != with_unused:
            p10_problems.append(f"unrelated-z-{name}: {plain} != {with_unused}")
    s1 = t_catalog()
    helper_prefix = "let helper = (\nfrom t\nselect {id, amount}\n)\n"
    a = _r3_exec_signature(compiler, base_amb_star, s1)
    b = _r3_exec_signature(compiler, helper_prefix + base_amb_star, s1)
    if a != b or a != ("ERROR", "ambiguous_column"):
        p10_problems.append(f"unused-t-helper: {a} != {b}")
    # Declaration order swap between independent LETs.
    two_helpers_a = (
        "let helper1 = (\nfrom t\nselect {id, amount}\n)\n"
        "let helper2 = (\nfrom t\nselect {id, dept}\n)\n"
        + base_amb_star
    )
    two_helpers_b = (
        "let helper2 = (\nfrom t\nselect {id, dept}\n)\n"
        "let helper1 = (\nfrom t\nselect {id, amount}\n)\n"
        + base_amb_star
    )
    if _r3_exec_signature(compiler, two_helpers_a, s1) != _r3_exec_signature(
        compiler, two_helpers_b, s1
    ):
        p10_problems.append("let declaration order changed behavior")
    results.append(
        CheckResult(
            "MR-P10-UNRELATED-DECLARATION-ISOLATION",
            section,
            not p10_problems,
            "; ".join(p10_problems[:12]),
        )
    )

    # MR-P11: multiple references / instantiations of the same LET relation.
    p11_problems: list[str] = []
    q_self = (
        "let q = (\nfrom t\nselect {id, amount}\n)\n"
        "from a=q\njoin b=q (a.id == b.id)\nselect {x = a.amount, y = b.amount}\n"
    )
    q_chain = (
        "let q = (\nfrom t\nselect {id, amount}\n)\n"
        "let r = (\nfrom q\nselect {id, amount}\n)\n"
        "from q\njoin r (q.id == r.id)\nselect {x = q.amount, y = r.amount}\n"
    )
    s0 = _r3_exec_signature(compiler, q_self, None)
    s1 = _r3_exec_signature(compiler, q_chain, None)
    if s0 != s1 or s0[0] != "OK":
        p11_problems.append(f"self/chain mismatch: {s0} != {s1}")
    q_amb = (
        "let q = (\nfrom t\nselect {id, amount}\n)\n"
        "from a=q\njoin b=q (a.id == b.id)\nselect {amount}\n"
    )
    if _r3_exec_signature(compiler, q_amb, None) != ("ERROR", "ambiguous_column"):
        p11_problems.append("self-join unqualified amount not ambiguous")
    results.append(
        CheckResult(
            "MR-P11-MULTI-REFERENCE-INSTANTIATION",
            section,
            not p11_problems,
            "; ".join(p11_problems[:12]),
        )
    )

    # MR-P12: renamed business fields (no fixed-name assumptions).
    p12_problems: list[str] = []
    rename_sql = (
        "CREATE TABLE r (id INTEGER, gross INTEGER, balance INTEGER);\n"
        "INSERT INTO r VALUES (1, 9, 100), (2, 2, 200), (3, 13, 300), (4, 6, 400);\n"
        + base.JOIN_INNER_EXTRA
    )
    rename_catalog: SchemaTables = [(["r"], ["id", "gross", "balance"])]
    rename_q = (
        "from r\njoin u (r.id == u.k)\n"
        "derive {own = r.gross * 2}\n"
        "derive {own = 100, other = own + 1}\n"
        "select {other}\n"
    )
    rename_q_star = (
        "from r\njoin u (r.id == u.k)\n"
        "derive {own = r.gross * 2}\n"
        "select {*}\n"
        "derive {own = 100, other = own + 1}\n"
        "select {other}\n"
    )
    for label, q in (("DIRECT", rename_q), ("STAR", rename_q_star)):
        sig = _r3_exec_signature(
            compiler,
            q,
            rename_catalog,
            extra_sql=rename_sql,
        )
        if sig[0] != "OK":
            p12_problems.append(f"{label}: {sig}")
        else:
            got_vals = sig[2]
            want_vals = _r3_canonical_rows([(19,), (5,), (27,), (13,)])
            if got_vals != want_vals:
                p12_problems.append(f"{label}: values {got_vals}")
    results.append(
        CheckResult(
            "MR-P12-RENAMED-FIELDS",
            section,
            not p12_problems,
            "; ".join(p12_problems[:12]),
        )
    )
    return results


def run_round3_checker_selfproof() -> list[CheckResult]:
    """Negative self-proofs: wrong/success/empty injections must be rejected."""
    results: list[CheckResult] = []
    # 1. A successful or wrong-code compilation cannot satisfy the ambiguity checker.
    fake_ok = base.CompileOutcome(0, "SELECT 1", "", False)
    fake_wrong_code = base.CompileOutcome(
        1, "", "error[invalid_argument]: nope\n", False
    )
    fake_right = base.CompileOutcome(
        1, "", "error[ambiguous_column]: column `amount` is ambiguous\n", False
    )
    passed = (
        (not _r3_compile_ambiguous_ok(fake_ok))
        and (not _r3_compile_ambiguous_ok(fake_wrong_code))
        and _r3_compile_ambiguous_ok(fake_right)
    )
    results.append(
        CheckResult(
            "R3-SELFPROOF-INJECT-SUCCESS-REJECTED",
            "r3-selfproof",
            passed,
            "" if passed else "ambiguity validator accepted a wrong/successful outcome",
        )
    )

    # 2. Injecting the old wrong value 101 must fail the 19/5/27/13 expectation.
    want = [(19,), (5,), (27,), (13,)]
    injected_wrong = [(101,), (101,), (101,), (101,)]
    ok_wrong, detail_wrong = _r3_relation_matches(("other",), want, ["other"], injected_wrong)
    ok_right, detail_right = _r3_relation_matches(("other",), want, ["other"], want)
    passed = (not ok_wrong) and ok_right
    results.append(
        CheckResult(
            "R3-SELFPROOF-INJECT-101-REJECTED",
            "r3-selfproof",
            passed,
            "" if passed else f"wrong value accepted or right value rejected: {detail_wrong} {detail_right}",
        )
    )

    # 3. Empty or wrong lineage sources must fail source presence checks.
    empty_lineage_has = _r3_lineage_has_source([], ["t"], "amount")
    wrong_lineage_has = _r3_lineage_has_source(
        [{"kind": "extern_table", "table_path": ["u"], "column": "amount"}],
        ["t"],
        "amount",
    )
    right_lineage_has = _r3_lineage_has_source(
        [{"kind": "extern_table", "table_path": ["t"], "column": "amount"}],
        ["t"],
        "amount",
    )
    passed = (not empty_lineage_has) and (not wrong_lineage_has) and right_lineage_has
    results.append(
        CheckResult(
            "R3-SELFPROOF-EMPTY-LINEAGE-REJECTED",
            "r3-selfproof",
            passed,
            "" if passed else "lineage source validator failed injected negative control",
        )
    )
    return results


def run_round3_stress_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    section = "r3-stress"
    schemas = dict(_r3_schemas())
    s1 = schemas["S1"]
    direct = "from t\njoin u (t.id == u.k)"

    # 12 nested LET wrappers around ambiguous select-star relation.
    lines = ["let q0 = (\n" + direct + "\nselect {*}\n)"]
    for i in range(1, 13):
        lines.append(f"let q{i} = (\nfrom q{i-1}\n)")
    src_amb = "\n".join(lines) + "\nfrom q12\naggregate {s = sum amount}\n"
    results.append(
        _r3_ambiguous_check(
            compiler,
            "R3-STRESS-NESTED-LET-JOIN-AMBIGUOUS",
            section,
            src_amb,
            s1,
        )
    )

    # 12 nested LET wrappers around definite stage-entry derive query.
    lines = [
        "let q0 = (\n"
        + direct
        + "\nderive {own = t.amount * 2}\n"
        + "derive {own = 100, other = own + 1}\n"
        + ")"
    ]
    for i in range(1, 13):
        lines.append(f"let q{i} = (\nfrom q{i-1}\n)")
    src_b2 = "\n".join(lines) + "\nfrom q12\nselect {other}\n"
    results.append(
        _r3_sql_query_check(
            compiler,
            "R3-STRESS-NESTED-LET-DERIVE-STAGE-ENTRY",
            section,
            src_b2,
            s1,
            ("other",),
            [(19,), (5,), (27,), (13,)],
            extra_sql=base.JOIN_INNER_EXTRA,
        )
    )

    # Wide schema (24 columns) bounded stress regression.
    cols = [f"c{i}" for i in range(24)]
    rows = []
    for i in range(4):
        row = [(i * 7 + j) % 13 for j in range(24)]
        row[0] = i + 1
        row[17] = [9, 2, 13, 6][i]
        rows.append("(" + ", ".join(str(v) for v in row) + ")")
    wide_extra = (
        "CREATE TABLE w (" + ", ".join(f"{c} INTEGER" for c in cols) + ");\n"
        "INSERT INTO w VALUES " + ", ".join(rows) + ";\n"
        "CREATE TABLE z (k INTEGER, amount INTEGER);\n"
        "INSERT INTO z VALUES (1, 1), (2, 2), (3, 3), (4, 4);\n"
    )
    wide_catalog: SchemaTables = [(["w"], cols)]
    results.append(
        _r3_ambiguous_check(
            compiler,
            "R3-STRESS-WIDE-SCHEMA-AMBIGUOUS",
            section,
            "from w\njoin z (w.c0 == z.k)\nselect {*}\naggregate {s = sum c17}\n",
            wide_catalog,
        )
    )
    # Positive explicit qualified wide schema value check.
    out = compiler.compile_catalog(
        "from w\njoin z (w.c0 == z.k)\naggregate {s = sum w.c17}\n",
        wide_catalog,
    )
    passed = False
    detail = ""
    if not out.ok:
        detail = f"compile failed rc={out.rc}: {out.stderr[:240]}"
    else:
        con = sqlite3.connect(":memory:")
        try:
            con.executescript(wide_extra)
            names, got = base.execute_query(con, out.sql)
            passed, detail = _r3_relation_matches(("s",), [(30,)], names, got)
        except sqlite3.Error as exc:
            detail = f"SQLite error: {exc}"
        finally:
            con.close()
    results.append(
        CheckResult(
            "R3-STRESS-WIDE-SCHEMA-QUALIFIED-POSITIVE",
            section,
            passed,
            detail,
            out.sql,
        )
    )
    return results


def run_round3_multientry_suite(bin_path: Path) -> list[CheckResult]:
    results: list[CheckResult] = []
    section = "r3-multientry"
    s1 = to_schema_json(t_catalog())
    s2 = to_schema_json([(["u"], list(U_COLS))])
    s3 = to_schema_json(tu_catalog())
    direct = "from t\njoin u (t.id == u.k)"

    entry_commands = [
        ("COMPILE", ["compile", "--target", "sql.sqlite", "--no-signature", "--error-format", "json"]),
        ("RESOLVE", ["resolve", "--json", "--error-format", "json"]),
        ("LINEAGE", ["lineage", "--json", "--error-format", "json"]),
        ("LINEAGE-DETAILED", ["lineage", "--detailed", "--json", "--error-format", "json"]),
        ("PLAN", ["plan", "--target", "sql.sqlite", "--error-format", "json"]),
    ]

    # Ambiguous B1 query across all entries and schema states S1/S2/S3.
    amb_forms = {
        "DIRECT-STAR": direct + "\nselect {*}\naggregate {s = sum amount}\n",
        "LET": "let q = (\n" + direct + "\n)\nfrom q\naggregate {s = sum amount}\n",
        "LET-STAR": "let q = (\n" + direct + "\nselect {*}\n)\nfrom q\naggregate {s = sum amount}\n",
    }
    for fname, source in amb_forms.items():
        for sid, schema in (("S1", s1), ("S2", s2), ("S3", s3)):
            for ename, cmd in entry_commands:
                cid = f"R3-E-MULTIENTRY-AMB-{ename}-{fname}-{sid}"
                rc, out, err = run_cli(
                    bin_path, [*cmd, "--schema-json", schema], source
                )
                problems: list[str] = []
                if rc != 1:
                    problems.append(f"rc={rc} expected 1")
                if out.strip():
                    problems.append(f"unexpected stdout: {out[:120]!r}")
                doc = None
                first_line = err.strip().splitlines()[0] if err.strip() else ""
                try:
                    doc = json.loads(first_line)
                except json.JSONDecodeError as exc:
                    problems.append(f"stderr not JSON error: {exc}: {err[:160]}")
                if isinstance(doc, dict):
                    if doc.get("code") != "ambiguous_column":
                        problems.append(f"code={doc.get('code')!r}")
                    msg = str(doc.get("message") or "")
                    if "amount" not in msg:
                        problems.append(f"message missing amount: {msg!r}")
                    if not isinstance(doc.get("span"), dict):
                        problems.append("missing span object")
                else:
                    problems.append("error JSON not an object")
                results.append(
                    CheckResult(
                        cid,
                        section,
                        not problems,
                        "; ".join(problems),
                        observed={"rc": rc, "stderr": err[:300]},
                    )
                )

    # B2 definite stage-entry query across entries, for direct / select-star / LET.
    b2_forms = {
        "DIRECT": (
            direct
            + "\nderive {own = t.amount * 2}\n"
            + "derive {own = 100, other = own + 1}\n"
            + "select {own, other}\n"
        ),
        "STAR": (
            direct
            + "\nderive {own = t.amount * 2}\n"
            + "select {*}\n"
            + "derive {own = 100, other = own + 1}\n"
            + "select {own, other}\n"
        ),
        "LET": (
            "let q = (\n"
            + direct
            + "\nderive {own = t.amount * 2}\n"
            + "derive {own = 100, other = own + 1}\n"
            + ")\nfrom q\nselect {own, other}\n"
        ),
    }
    expected_rows = [(100, 19), (100, 5), (100, 27), (100, 13)]
    for fname, source in b2_forms.items():
        # compile: real rows through SQLite.
        cid_c = f"R3-E-TARGET-COMPILE-{fname}"
        rc, out, err = run_cli(
            bin_path,
            [
                "compile",
                "--target",
                "sql.sqlite",
                "--no-signature",
                "--error-format",
                "json",
                "--schema-json",
                s1,
            ],
            source,
        )
        problems: list[str] = []
        if rc != 0:
            problems.append(f"rc={rc} stderr={err[:200]}")
        else:
            con = base.fresh_sqlite(base.DATA_D0, base.JOIN_INNER_EXTRA)
            try:
                try:
                    names, got = base.execute_query(con, out)
                except sqlite3.Error as exc:
                    problems.append(f"SQLite error: {exc}")
                else:
                    ok, detail = _r3_relation_matches(
                        ("own", "other"), expected_rows, names, got
                    )
                    if not ok:
                        problems.append(detail)
            finally:
                con.close()
        results.append(
            CheckResult(
                cid_c,
                section,
                not problems,
                "; ".join(problems),
                observed={"rc": rc, "stderr": err[:200]},
            )
        )

        # lineage --json and --detailed --json.
        for detailed in (False, True):
            cid_l = f"R3-E-TARGET-LINEAGE{'-DETAILED' if detailed else ''}-{fname}"
            cmd = ["lineage", "--json", "--error-format", "json", "--schema-json", s1]
            if detailed:
                cmd = [
                    "lineage",
                    "--detailed",
                    "--json",
                    "--error-format",
                    "json",
                    "--schema-json",
                    s1,
                ]
            rc, out, err = run_cli(bin_path, cmd, source)
            lproblems: list[str] = []
            if rc != 0:
                lproblems.append(f"rc={rc} stderr={err[:200]}")
            else:
                try:
                    doc = json.loads(out)
                except json.JSONDecodeError as exc:
                    doc = None
                    lproblems.append(f"lineage JSON parse error: {exc}")
                if isinstance(doc, dict):
                    lin = doc.get("lineage") if detailed else doc
                    if not isinstance(lin, dict):
                        lproblems.append("missing lineage object")
                    else:
                        expected_kind = "query_lineage"
                        if lin.get("kind") != expected_kind:
                            lproblems.append(f"kind={lin.get('kind')!r}")
                        cols = {
                            c.get("name"): c
                            for c in lin.get("columns", [])
                            if isinstance(c, dict)
                        }
                        own_col = cols.get("own")
                        other_col = cols.get("other")
                        if own_col is None or other_col is None:
                            lproblems.append("missing own/other columns")
                        else:
                            own_sources = own_col.get("sources") or []
                            if own_sources:
                                lproblems.append(f"own sources not empty: {own_sources[:3]}")
                            if not _r3_lineage_has_source(
                                other_col.get("sources") or [], ["t"], "amount"
                            ):
                                lproblems.append(
                                    f"other sources missing t.amount: {other_col.get('sources')}"
                                )
                        preds = lin.get("predicate_sources") or []
                        if not _r3_lineage_has_source(preds, ["t"], "id"):
                            lproblems.append("predicate sources missing t.id")
                        if not _r3_lineage_has_source(preds, ["u"], "k"):
                            lproblems.append("predicate sources missing u.k")
                elif doc is not None:
                    lproblems.append("lineage root not object")
            results.append(
                CheckResult(
                    cid_l,
                    section,
                    not lproblems,
                    "; ".join(lproblems),
                    observed={"rc": rc, "stderr": err[:200]},
                )
            )

        # resolve --json: other must reference stage-entry own cid, not new constant own cid.
        cid_r = f"R3-E-TARGET-RESOLVE-{fname}"
        rc, out, err = run_cli(
            bin_path,
            ["resolve", "--json", "--error-format", "json", "--schema-json", s1],
            source,
        )
        rproblems: list[str] = []
        if rc != 0:
            rproblems.append(f"rc={rc} stderr={err[:200]}")
        else:
            try:
                doc = json.loads(out)
            except json.JSONDecodeError as exc:
                doc = None
                rproblems.append(f"resolve JSON parse error: {exc}")
            if isinstance(doc, dict):
                rqcols = doc.get("columns") or []
                stage_own = None
                const_own = None
                other_col = None
                for c in rqcols:
                    if not isinstance(c, dict):
                        continue
                    origin = c.get("origin") or {}
                    expr = origin.get("expr") if isinstance(origin, dict) else None
                    if c.get("name") == "own" and isinstance(expr, dict):
                        if expr.get("kind") == "binary" and expr.get("op") == "*":
                            stage_own = c
                        elif expr.get("kind") == "literal" and str(expr.get("value")) == "100":
                            const_own = c
                    if c.get("name") == "other" and other_col is None:
                        other_col = c

                def refs(expr: Any) -> list[int]:
                    out_refs: list[int] = []
                    if isinstance(expr, dict):
                        if expr.get("kind") == "column_ref" and isinstance(expr.get("id"), int):
                            out_refs.append(expr["id"])
                        for v in expr.values():
                            out_refs.extend(refs(v))
                    elif isinstance(expr, list):
                        for v in expr:
                            out_refs.extend(refs(v))
                    return out_refs

                if stage_own is None or const_own is None or other_col is None:
                    # LET wrapper may export computed columns with different column ids;
                    # inspect every computed own-like literal/stage pair.
                    rproblems.append(
                        f"missing stage own / const own / other columns in RQ"
                    )
                else:
                    other_origin = other_col.get("origin") or {}
                    ref_ids = refs(other_origin.get("expr"))
                    stage_id = stage_own.get("id")
                    const_id = const_own.get("id")
                    if stage_id not in ref_ids:
                        rproblems.append(
                            f"other does not reference stage-entry own cid={stage_id}; refs={ref_ids}"
                        )
                    if const_id in ref_ids:
                        rproblems.append(
                            f"other references new constant own cid={const_id}; refs={ref_ids}"
                        )
            elif doc is not None:
                rproblems.append("resolve root not object")
        results.append(
            CheckResult(
                cid_r,
                section,
                not rproblems,
                "; ".join(rproblems),
                observed={"rc": rc, "stderr": err[:200]},
            )
        )

        # plan --target sql.sqlite --json: successful plan keeps stage old own in CTE.
        cid_p = f"R3-E-TARGET-PLAN-{fname}"
        rc, out, err = run_cli(
            bin_path,
            ["plan", "--target", "sql.sqlite", "--json", "--schema-json", s1],
            source,
        )
        pproblems: list[str] = []
        if rc != 0:
            pproblems.append(f"rc={rc} stderr={err[:200]}")
        else:
            try:
                doc = json.loads(out)
            except json.JSONDecodeError as exc:
                doc = None
                pproblems.append(f"plan JSON parse error: {exc}")
            if isinstance(doc, dict):
                main_sql = str(doc.get("main_sql") or "")
                ctes = doc.get("ctes") or []
                cte_sql = "\n".join(
                    str(ct.get("sql") or "") for ct in ctes if isinstance(ct, dict)
                )
                if "SELECT" not in main_sql.upper() and "select" not in main_sql.lower():
                    pproblems.append("plan main_sql missing SELECT")
                if not ctes:
                    pproblems.append("plan missing ctes")
                if not ctes:
                    cte_sql = main_sql
                if "t.amount" not in cte_sql and "t.amount" not in main_sql:
                    pproblems.append("plan missing t.amount lineage")
                if "100 + 1" in main_sql or "100 + 1" in cte_sql:
                    pproblems.append("plan incorrectly folds other to 100 + 1")
            elif doc is not None:
                pproblems.append("plan root not object")
        results.append(
            CheckResult(
                cid_p,
                section,
                not pproblems,
                "; ".join(pproblems),
                observed={"rc": rc, "stderr": err[:200]},
            )
        )
    return results


def run_round3_no_schema_compat_checks(compiler: SchemaCompiler) -> list[CheckResult]:
    """Compatibility-01 permanent regressions: explicit projection + derive stages."""
    section = "r3-compat-no-schema"
    direct = (
        "from t\n"
        "select {id, amount}\n"
        "derive {amount = amount * 2}\n"
        "derive {amount = 100, other = amount + 1}\n"
        "select {amount, other}\n"
    )
    let_form = (
        "let q = (\n"
        "from t\n"
        "select {id, amount}\n"
        "derive {amount = amount * 2}\n"
        ")\n"
        "from q\n"
        "derive {amount = 100, other = amount + 1}\n"
        "select {amount, other}\n"
    )
    results: list[CheckResult] = []
    for case_id, query in (
        ("R3-COMPAT01-NO-SCHEMA-STAGE-ENTRY", direct),
        ("R3-COMPAT01-NO-SCHEMA-STAGE-ENTRY-LET", let_form),
    ):
        check = _r3_sql_query_check(
            compiler,
            case_id,
            section,
            query,
            None,
            ("amount", "other"),
            [(100, 19), (100, 5), (100, 27), (100, 13)],
            rows=base.DATA_D0,
            extra_sql="",
        )
        problems = [] if check.passed else [check.detail]
        if check.passed:
            sql_compact = " ".join(check.sql.split())
            if "amount * 2" not in sql_compact:
                problems.append("SQL lost the stage-entry expression amount * 2")
            if "100 AS amount" not in sql_compact:
                problems.append("SQL lost the constant overwrite 100 AS amount")
        check.passed = not problems
        check.detail = "; ".join(problems)
        results.append(check)
    return results


def run_round3_all(
    compiler: SchemaCompiler,
    bin_path: Path,
) -> tuple[list[CheckResult], dict[str, Any]]:
    harness_errors = 0
    mixed_results: list[CheckResult] = []
    main_stats = {
        "attempted": 0,
        "passed": 0,
        "failed": 0,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": 0,
    }
    cross_stats = dict(main_stats)

    join_results: list[CheckResult] = []
    try:
        join_results = run_round3_join_provenance_suite(compiler)
    except Exception as exc:
        harness_errors += 1
        join_results = [
            CheckResult(
                "R3J-HARNESS-ERROR",
                "r3-join-provenance",
                False,
                f"join provenance suite harness error: {type(exc).__name__}: {exc}",
            )
        ]
    try:
        mixed_results, main_stats, cross_stats = run_round3_mixed_frame_derive_suite(
            compiler
        )
    except Exception as exc:
        harness_errors += 1
        mixed_results = [
            CheckResult(
                "R3M-HARNESS-ERROR",
                "r3-mixed-matrix",
                False,
                f"mixed derive suite harness error: {type(exc).__name__}: {exc}",
            )
        ]
    meta_results: list[CheckResult] = []
    try:
        meta_results = run_round3_metamorphic_suite(compiler)
    except Exception as exc:
        harness_errors += 1
        meta_results = [
            CheckResult(
                "MR-P-HARNESS-ERROR",
                "r3-metamorphic",
                False,
                f"metamorphic suite harness error: {type(exc).__name__}: {exc}",
            )
        ]
    stress_results: list[CheckResult] = []
    try:
        stress_results = run_round3_stress_suite(compiler)
    except Exception as exc:
        harness_errors += 1
        stress_results = [
            CheckResult(
                "R3-STRESS-HARNESS-ERROR",
                "r3-stress",
                False,
                f"stress suite harness error: {type(exc).__name__}: {exc}",
            )
        ]
    entry_results: list[CheckResult] = []
    try:
        entry_results = run_round3_multientry_suite(bin_path)
    except Exception as exc:
        harness_errors += 1
        entry_results = [
            CheckResult(
                "R3-E-HARNESS-ERROR",
                "r3-multientry",
                False,
                f"multi-entry suite harness error: {type(exc).__name__}: {exc}",
            )
        ]
    compat_results = run_round3_no_schema_compat_checks(compiler)
    proof_results = run_round3_checker_selfproof()

    all_results = (
        join_results
        + mixed_results
        + meta_results
        + stress_results
        + entry_results
        + compat_results
        + proof_results
    )

    # Structural integrity checks: unique ids, mandatory coverage, accounting.
    ids = [r.case_id for r in all_results]
    id_counts = Counter(ids)
    duplicates = sorted([cid for cid, n in id_counts.items() if n > 1])
    all_results.append(
        CheckResult(
            "R3-INTEGRITY-UNIQUE-IDS",
            "r3-integrity",
            not duplicates,
            f"duplicate case ids: {duplicates[:12]}" if duplicates else "",
        )
    )

    mandatory_ids: list[str] = []
    for jid in _r3_join_forms().keys():
        for sid, _ in _r3_schemas():
            mandatory_ids.append(f"R3J-FORM-{jid}-{sid}-AGG")
    for ds in ("D0", "D1"):
        for tcode, _ in _R3_T_SPECS:
            for ccode, _, _ in _R3_C_SPECS:
                for org in _R3_ORG_FORMS:
                    mandatory_ids.append(f"R3M-S1-{ds}-{tcode}-{ccode}-{org}")
    missing_mr_prefixes: list[str] = []
    for i in range(1, 13):
        prefix = f"MR-P{i:02d}-"
        if not any(r.case_id.startswith(prefix) for r in all_results):
            missing_mr_prefixes.append(prefix)
    mandatory_ids.extend(
        [
            "R3-SELFPROOF-INJECT-SUCCESS-REJECTED",
            "R3-SELFPROOF-INJECT-101-REJECTED",
            "R3-SELFPROOF-EMPTY-LINEAGE-REJECTED",
            "R3-STRESS-NESTED-LET-JOIN-AMBIGUOUS",
            "R3-STRESS-NESTED-LET-DERIVE-STAGE-ENTRY",
            "R3-STRESS-WIDE-SCHEMA-AMBIGUOUS",
            "R3-STRESS-WIDE-SCHEMA-QUALIFIED-POSITIVE",
            "R3-COMPAT01-NO-SCHEMA-STAGE-ENTRY",
            "R3-COMPAT01-NO-SCHEMA-STAGE-ENTRY-LET",
        ]
    )
    ids_now = {r.case_id for r in all_results}
    missing = [cid for cid in mandatory_ids if cid not in ids_now] + missing_mr_prefixes
    all_results.append(
        CheckResult(
            "R3-INTEGRITY-MANDATORY-COVERAGE",
            "r3-integrity",
            not missing,
            f"missing mandatory ids: {missing[:12]} (total {len(missing)})"
            if missing
            else "",
            notes={"mandatory_count": len(mandatory_ids) + 12},
        )
    )
    # Accounting self-check: every attempted case has exactly one result and
    # unsupported/not_run/harness errors are never counted as passed.
    accounting_problems: list[str] = []
    if main_stats["attempted"] != 360:
        accounting_problems.append(f"main matrix attempted={main_stats['attempted']} != 360")
    if main_stats["passed"] + main_stats["failed"] != main_stats["attempted"]:
        accounting_problems.append("main matrix accounting mismatch")
    if main_stats["unsupported"] or main_stats["not_run"]:
        accounting_problems.append("main matrix has unsupported/not_run")
    if cross_stats["attempted"] != 360:
        accounting_problems.append(f"cross matrix attempted={cross_stats['attempted']} != 360")
    if cross_stats["passed"] + cross_stats["failed"] != cross_stats["attempted"]:
        accounting_problems.append("cross matrix accounting mismatch")
    if any(r.case_id == "R3M-HARNESS-ERROR" for r in all_results):
        accounting_problems.append("mixed suite harness error present")
    if harness_errors:
        accounting_problems.append(f"suite-level harness_errors={harness_errors}")
    for stats_name, stats in (("main", main_stats), ("cross", cross_stats)):
        if stats["harness_errors"]:
            accounting_problems.append(
                f"{stats_name} matrix harness_errors={stats['harness_errors']}"
            )
    all_results.append(
        CheckResult(
            "R3-INTEGRITY-ACCOUNTING-NO-DOUBLE-COUNT",
            "r3-integrity",
            not accounting_problems,
            "; ".join(accounting_problems),
        )
    )

    # Final totals after integrity results appended.
    section_counts = Counter(r.section for r in all_results)
    passed_count = sum(1 for r in all_results if r.passed)
    failed_count = len(all_results) - passed_count
    total_matrix_harness = main_stats["harness_errors"] + cross_stats["harness_errors"]
    stats = {
        "attempted": len(all_results),
        "passed": passed_count,
        "failed": failed_count,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": harness_errors + total_matrix_harness,
        "sections": dict(sorted(section_counts.items())),
        "mixed_matrix_stats": main_stats,
        "mixed_cross_schema_stats": cross_stats,
        "mandatory_case_count": len(mandatory_ids),
    }
    return all_results, stats




# ---------------------------------------------------------------------------
# Batch 1B Round 4 permanent regressions
# Stage-entry authority, qualified source lifetime and metamorphic contracts.
# ---------------------------------------------------------------------------

R4_T2_COLS = ("id", "amount")
R4_U2_COLS = ("k", "amount")
R4_T3_COLS = ("id", "amount", "dept")

R4_DATASETS: dict[str, dict[str, Any]] = {
    "D0": {
        "t_cols": ["id", "amount", "dept"],
        "t_rows": [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20), (3, 130), (4, 60)],
    },
    "D1": {
        "t_cols": ["id", "amount", "dept"],
        "t_rows": [(1, None, "A"), (2, 3, None), (3, 3, None), (4, -5, "B")],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20), (3, 130), (4, 60)],
    },
    "D2": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 9), (2, 2)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20)],
    },
    "D3": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 0), (2, -5), (3, None), (4, 7)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 100), (2, -20), (3, None), (4, 40)],
    },
    "D2DUP": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 9), (2, 2)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (1, 95), (2, 20)],
    },
    "D2LEFT": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 9), (2, 2), (3, 7)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20)],
    },
    "EMPTY": {
        "t_cols": ["id", "amount"],
        "t_rows": [],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20)],
    },
    "D2U": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 9), (2, 2)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 50), (2, 30)],
    },
    "D2T": {
        "t_cols": ["id", "amount"],
        "t_rows": [(1, 20), (2, 5)],
        "u_cols": ["k", "amount"],
        "u_rows": [(1, 90), (2, 20)],
    },
    "D2R": {
        "t_cols": ["id", "gross"],
        "t_rows": [(1, 9), (2, 2)],
        "u_cols": ["k", "gross"],
        "u_rows": [(1, 90), (2, 20)],
    },
    "ORD": {
        "t_cols": ["amount", "id", "dept"],
        "t_rows": [(9, 1, "A"), (2, 2, "A")],
        "u_cols": ["k", "amount"],
        "u_rows": [],
    },
}

_R4_S1_2 = [(["t"], ["id", "amount"])]
_R4_S2_2 = [(["u"], ["k", "amount"])]
_R4_S3_2 = [(["t"], ["id", "amount"]), (["u"], ["k", "amount"])]
_R4_S1_3 = [(["t"], ["id", "amount", "dept"])]
_R4_S3_3 = [(["t"], ["id", "amount", "dept"]), (["u"], ["k", "amount"])]
_R4_S4 = [(["z"], ["x", "y"])]
_R4_S5: SchemaTables = []


def _r4_quote(name: str) -> str:
    return '"' + str(name).replace('"', '""') + '"'


def _r4_open_dataset(db_name: str) -> sqlite3.Connection:
    spec = R4_DATASETS[db_name]
    con = sqlite3.connect(":memory:")
    t_cols = spec["t_cols"]
    u_cols = spec["u_cols"]
    con.execute(
        "CREATE TABLE t (" + ", ".join(_r4_quote(c) for c in t_cols) + ")"
    )
    con.execute(
        "CREATE TABLE u (" + ", ".join(_r4_quote(c) for c in u_cols) + ")"
    )
    if spec["t_rows"]:
        con.executemany(
            "INSERT INTO t VALUES (" + ",".join("?" for _ in t_cols) + ")",
            spec["t_rows"],
        )
    if spec["u_rows"]:
        con.executemany(
            "INSERT INTO u VALUES (" + ",".join("?" for _ in u_cols) + ")",
            spec["u_rows"],
        )
    return con


def _r4_compile(compiler: SchemaCompiler, source: str, schema: SchemaTables | None) -> base.CompileOutcome:
    if schema is None:
        return compiler.compile_no_schema(source)
    return compiler.compile_catalog(source, schema)


def _r4_execute_compiled_sql(sql: str, db_name: str) -> tuple[list[str], list[tuple[Any, ...]]]:
    con = _r4_open_dataset(db_name)
    try:
        cur = con.execute(sql)
        names = [str(d[0]) for d in (cur.description or [])]
        rows = [tuple(r) for r in cur.fetchall()]
        return names, rows
    finally:
        con.close()


def _r4_typed_row(row: Sequence[Any]) -> tuple[tuple[str, str], ...]:
    return tuple((type(v).__name__, repr(v)) for v in row)


def _r4_relation_compare(
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    observed_names: Sequence[str],
    observed_rows: Sequence[Sequence[Any]],
    *,
    ordered: bool = False,
) -> tuple[bool, str]:
    en = [str(x) for x in expected_names]
    on = [str(x) for x in observed_names]
    if en != on:
        return False, f"columns mismatch: expected {en}, observed {on}"
    erows = [tuple(r) for r in expected_rows]
    orows = [tuple(r) for r in observed_rows]
    for i, r in enumerate(erows + orows):
        if len(r) != len(en):
            return (
                False,
                f"row width mismatch: expected columns={len(en)}, row[{i}] has width {len(r)}",
            )
    etyped = [_r4_typed_row(r) for r in erows]
    otyped = [_r4_typed_row(r) for r in orows]
    if ordered:
        if etyped == otyped:
            return True, ""
        for i in range(max(len(etyped), len(otyped))):
            ev = erows[i] if i < len(erows) else None
            ov = orows[i] if i < len(orows) else None
            if i >= len(etyped):
                return False, f"ordered rows extra at index {i}: observed={ov!r}"
            if i >= len(otyped):
                return False, f"ordered rows missing at index {i}: expected={ev!r}"
            if etyped[i] != otyped[i]:
                return (
                    False,
                    f"ordered row mismatch at index {i}: expected={ev!r} observed={ov!r}",
                )
    ec = Counter(etyped)
    oc = Counter(otyped)
    if ec == oc:
        return True, ""
    missing = ec - oc
    extra = oc - ec
    def _show(c: Counter[Any]) -> list[Any]:
        out: list[Any] = []
        for key, count in list(c.items())[:4]:
            vals: list[Any] = []
            for idx, r in enumerate(erows):
                if _r4_typed_row(r) == key:
                    vals.append(r)
            out.append({"row": vals[0] if vals else key, "count": count})
        return out
    return (
        False,
        f"multiset rows mismatch (expected_rows={len(erows)}, observed_rows={len(orows)}): "
        f"missing={_show(missing)} extra={_show(extra)}",
    )


def _r4_eval_relation(
    compiler: SchemaCompiler,
    source: str,
    schema: SchemaTables | None,
    db_name: str,
) -> tuple[bool, list[str], list[tuple[Any, ...]], str, str]:
    outcome = _r4_compile(compiler, source, schema)
    if not outcome.ok:
        code = _r4_extract_error_code(outcome.rc, outcome.stderr)
        return False, [], [], outcome.sql, f"compile failed rc={outcome.rc} code={code}: {outcome.stderr.strip()[:320]}"
    try:
        names, rows = _r4_execute_compiled_sql(outcome.sql, db_name)
    except sqlite3.Error as exc:
        return False, [], [], outcome.sql, f"SQLite execution failed: {exc}"
    return True, names, rows, outcome.sql, ""


_R4_ERROR_CODE_RE = re.compile(r"error\[([a-zA-Z0-9_]+)\]")


def _r4_extract_error_code(rc: int, stderr: str) -> str | None:
    if rc == 0:
        return None
    m = _R4_ERROR_CODE_RE.search(stderr or "")
    return m.group(1) if m else None


def _r4_error_code_compare(
    expected_code: str,
    observed_rc: int,
    observed_stderr: str,
) -> tuple[bool, str]:
    if observed_rc == 0:
        return False, f"expected error[{expected_code}] but compile succeeded"
    if observed_rc != 1:
        return False, f"expected semantic error exit code 1, observed rc={observed_rc}"
    code = _r4_extract_error_code(observed_rc, observed_stderr)
    if code is None:
        return False, f"missing structured error code; stderr={observed_stderr.strip()[:200]}"
    if code != expected_code:
        return False, f"error code mismatch: expected {expected_code}, observed {code}"
    return True, ""


def _r4_schema_label(schema: SchemaTables | None) -> str:
    if schema is None:
        return "S0(no --schema-json)"
    if len(schema) == 0:
        return "S5(empty catalog)"
    return to_schema_json(schema)


def _r4_sql_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    schema: SchemaTables | None,
    db_name: str,
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    *,
    ordered: bool = False,
    schema_label: str | None = None,
) -> CheckResult:
    outcome = _r4_compile(compiler, source, schema)
    notes = {
        "prql": source,
        "schema": schema_label if schema_label is not None else _r4_schema_label(schema),
        "dataset": db_name,
        "real_db": True,
        "expected_category": "rows" if expected_rows else "rows_empty",
    }
    if not outcome.ok:
        return CheckResult(
            case_id,
            section,
            False,
            f"compile failed rc={outcome.rc}: {outcome.stderr.strip()[:320]}",
            outcome.sql,
            expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
            observed={"rc": outcome.rc, "stderr": outcome.stderr[:400]},
            notes=notes,
        )
    try:
        names, rows = _r4_execute_compiled_sql(outcome.sql, db_name)
    except sqlite3.Error as exc:
        return CheckResult(
            case_id,
            section,
            False,
            f"SQLite execution failed: {exc}",
            outcome.sql,
            expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
            observed={"sqlite_error": str(exc)},
            notes=notes,
        )
    ok, detail = _r4_relation_compare(
        expected_names, expected_rows, names, rows, ordered=ordered
    )
    return CheckResult(
        case_id,
        section,
        ok,
        detail,
        outcome.sql,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={"columns": names, "rows": [list(r) for r in rows]},
        notes=notes,
    )


def _r4_error_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    schema: SchemaTables | None,
    expected_code: str,
    db_name: str = "D2",
) -> CheckResult:
    outcome = _r4_compile(compiler, source, schema)
    ok, detail = _r4_error_code_compare(expected_code, outcome.rc, outcome.stderr)
    notes = {
        "prql": source,
        "schema": _r4_schema_label(schema),
        "dataset": db_name,
        "real_db": False,
        "cli_diagnostic": True,
        "expected_category": f"error[{expected_code}]",
    }
    return CheckResult(
        case_id,
        section,
        ok,
        detail,
        outcome.sql,
        expected={"error_code": expected_code},
        observed={
            "rc": outcome.rc,
            "code": _r4_extract_error_code(outcome.rc, outcome.stderr),
            "stderr": outcome.stderr[:320],
        },
        notes=notes,
    )


_R4_CLI_ERROR_ENTRIES: list[tuple[str, list[str]]] = [
    ("COMPILE", ["compile", "--target", "sql.sqlite", "--no-signature", "--error-format", "json"]),
    ("RESOLVE", ["resolve", "--json", "--error-format", "json"]),
    ("LINEAGE", ["lineage", "--json", "--error-format", "json"]),
    ("LINEAGE-DETAILED", ["lineage", "--detailed", "--json", "--error-format", "json"]),
    ("PLAN", ["plan", "--target", "sql.sqlite", "--error-format", "json"]),
]


def _r4_cli_json_check(
    case_id: str,
    section: str,
    source: str,
    schema_label: str | None,
    expected_error: str | None,
    expected_names: Sequence[str] | None = None,
    expected_rows: Sequence[Sequence[Any]] | None = None,
    db_name: str = "D2",
) -> list[CheckResult]:
    return []


def _r4_lineage_sources(entry: dict[str, Any]) -> set[str]:
    out: set[str] = set()
    for src in entry.get("sources") or []:
        if not isinstance(src, dict):
            continue
        qname = src.get("qualified_name")
        if isinstance(qname, str) and qname:
            out.add(qname)
            continue
        parts = list(src.get("table_path") or [])
        alias = src.get("table_alias")
        if isinstance(alias, str) and alias:
            parts = [alias]
        col = src.get("column")
        if parts and isinstance(col, str) and col:
            out.add(".".join([str(p) for p in parts] + [col]))
    return out


def _r4_lineage_validate(
    doc: Any,
    expected: dict[str, set[str]],
    *,
    expected_predicates: set[str] | None = None,
) -> tuple[bool, str]:
    if not isinstance(doc, dict):
        return False, "lineage root is not an object"
    if doc.get("kind") != "query_lineage":
        return False, f"unexpected lineage kind: {doc.get('kind')!r}"
    cols = doc.get("columns")
    if not isinstance(cols, list):
        return False, "lineage columns is not an array"
    if not cols:
        return False, "lineage columns is empty"
    by_name: dict[str, list[dict[str, Any]]] = {}
    for entry in cols:
        if not isinstance(entry, dict):
            return False, "lineage column entry is not an object"
        name = entry.get("name")
        if not isinstance(name, str):
            return False, "lineage column entry has no name"
        by_name.setdefault(name, []).append(entry)
    for target, want in expected.items():
        entries = by_name.get(target, [])
        if len(entries) == 0:
            return False, f"lineage missing target column `{target}`"
        if len(entries) > 1:
            return False, f"lineage has duplicate target column `{target}` ({len(entries)} entries)"
        got = _r4_lineage_sources(entries[0])
        if got != set(want):
            return False, f"lineage `{target}` direct sources mismatch: expected {sorted(set(want))}, observed {sorted(got)}"
    if expected_predicates is not None:
        preds = doc.get("predicate_sources") or []
        got_pred: set[str] = set()
        for src in preds:
            if not isinstance(src, dict):
                continue
            qname = src.get("qualified_name")
            if isinstance(qname, str) and qname:
                got_pred.add(qname)
            else:
                col = src.get("column")
                parts = list(src.get("table_path") or [])
                if parts and isinstance(col, str):
                    got_pred.add(".".join([str(p) for p in parts] + [col]))
        if got_pred != expected_predicates:
            return False, f"predicate lineage mismatch: expected {sorted(expected_predicates)}, observed {sorted(got_pred)}"
    return True, ""


def _r4_expr_refs(expr: Any) -> list[int]:
    refs: list[int] = []
    if isinstance(expr, dict):
        if expr.get("kind") == "column_ref" and isinstance(expr.get("id"), int):
            refs.append(expr["id"])
        for key, value in expr.items():
            if key == "span":
                continue
            refs.extend(_r4_expr_refs(value))
    elif isinstance(expr, list):
        for value in expr:
            refs.extend(_r4_expr_refs(value))
    return refs


def _r4_rq_columns(doc: Any) -> tuple[dict[int, dict[str, Any]], list[int], str]:
    if not isinstance(doc, dict):
        return {}, [], "RQ root is not an object"
    cols = doc.get("columns")
    if not isinstance(cols, list):
        return {}, [], "RQ columns is not an array"
    by_id: dict[int, dict[str, Any]] = {}
    for c in cols:
        if isinstance(c, dict) and isinstance(c.get("id"), int):
            by_id[c["id"]] = c
    relation = doc.get("relation") or {}
    cids: list[int] = []
    if isinstance(relation, dict) and relation.get("kind") == "pipeline":
        for tr in relation.get("transforms") or []:
            if isinstance(tr, dict) and tr.get("kind") == "select":
                cids = [int(x) for x in (tr.get("columns") or []) if isinstance(x, int)]
    if not cids:
        return by_id, [], "RQ missing final select column ids"
    return by_id, cids, ""


def _r4_rq_closure(by_id: dict[int, dict[str, Any]], cid: int) -> set[int]:
    seen: set[int] = set()
    stack = [cid]
    while stack:
        cur = stack.pop()
        if cur in seen:
            continue
        seen.add(cur)
        col = by_id.get(cur)
        if not isinstance(col, dict):
            continue
        origin = col.get("origin") or {}
        expr = origin.get("expr") if isinstance(origin, dict) else None
        for ref in _r4_expr_refs(expr):
            if ref not in seen:
                stack.append(ref)
    return seen


def _r4_rq_output_items(doc: Any) -> tuple[set[str], dict[str, dict[str, Any]], str]:
    by_id, cids, err = _r4_rq_columns(doc)
    if err:
        return set(), {}, err
    out: dict[str, dict[str, Any]] = {}
    names: list[str] = []
    for cid in cids:
        col = by_id.get(cid)
        if not isinstance(col, dict):
            return set(), {}, f"RQ final select references missing column id {cid}"
        name = col.get("name")
        if not isinstance(name, str):
            return set(), {}, f"RQ final output column id {cid} has no name"
        if name in out:
            return set(), {}, f"RQ final output has duplicate column `{name}`"
        out[name] = col
        names.append(name)
    return set(names), out, ""


def _r4_rq_validate_b01(doc: Any) -> tuple[bool, str]:
    by_id, cids, err = _r4_rq_columns(doc)
    if err:
        return False, err
    names, out, err = _r4_rq_output_items(doc)
    if err:
        return False, err
    if names != {"amount", "p", "b"}:
        return False, f"B01 RQ output columns mismatch: expected ['amount', 'p', 'b'], observed {sorted(names)}"
    tables = doc.get("tables") if isinstance(doc, dict) else None
    t_id = u_id = None
    if isinstance(tables, list):
        for tbl in tables:
            if not isinstance(tbl, dict):
                continue
            name = str(tbl.get("name") or "")
            rel = tbl.get("relation") or {}
            path = rel.get("path") if isinstance(rel, dict) else None
            if path and isinstance(path, list):
                name = str(path[-1])
            if name == "t":
                t_id = tbl.get("id")
            elif name == "u":
                u_id = tbl.get("id")
    t_amount_ids = [
        cid
        for cid, c in by_id.items()
        if (c.get("origin") or {}).get("kind") == "table_column"
        and (c.get("origin") or {}).get("column") == "amount"
        and (t_id is None or (c.get("origin") or {}).get("table_id") == t_id)
    ]
    u_amount_ids = [
        cid
        for cid, c in by_id.items()
        if (c.get("origin") or {}).get("kind") == "table_column"
        and (c.get("origin") or {}).get("column") == "amount"
        and u_id is not None
        and (c.get("origin") or {}).get("table_id") == u_id
    ]
    if not t_amount_ids or not u_amount_ids:
        return False, "B01 RQ missing t.amount or u.amount table_column identity"
    t_amount_id = t_amount_ids[0]
    u_amount_id = u_amount_ids[0]
    amount_col = out["amount"]
    p_col = out["p"]
    b_col = out["b"]
    amount_origin = amount_col.get("origin") or {}
    amount_expr = amount_origin.get("expr") if isinstance(amount_origin, dict) else None
    if not (isinstance(amount_expr, dict) and amount_expr.get("kind") == "literal" and str(amount_expr.get("value")) == "100"):
        return False, f"final amount must be constant literal 100, observed origin={amount_origin!r}"
    const_cid = int(amount_col["id"])
    stage_candidates: list[int] = []
    for cid, col in by_id.items():
        if cid == const_cid:
            continue
        origin = col.get("origin") or {}
        if not isinstance(origin, dict) or origin.get("kind") != "computed":
            continue
        expr = origin.get("expr")
        if not isinstance(expr, dict):
            continue
        if expr.get("kind") == "binary" and expr.get("op") == "*":
            refs = set(_r4_expr_refs(expr))
            if t_amount_id in refs and u_amount_id not in refs:
                stage_candidates.append(cid)
    if len(stage_candidates) != 1:
        return False, f"expected one first-stage computed amount cid bound to t.amount, found {stage_candidates}"
    stage_cid = stage_candidates[0]
    p_origin = p_col.get("origin") or {}
    p_refs = _r4_expr_refs(p_origin.get("expr") if isinstance(p_origin, dict) else None)
    if p_refs != [u_amount_id]:
        return False, f"p RQ dependency must directly reference u.amount cid={u_amount_id}, observed refs={p_refs}"
    b_origin = b_col.get("origin") or {}
    b_expr = b_origin.get("expr") if isinstance(b_origin, dict) else None
    b_direct = _r4_expr_refs(b_expr)
    if stage_cid not in b_direct:
        return False, f"b RQ direct dependency must reference stage-entry amount cid={stage_cid}, observed refs={b_direct}"
    closure = _r4_rq_closure(by_id, int(b_col["id"]))
    if u_amount_id in closure:
        return False, f"b RQ dependency closure incorrectly includes u.amount cid={u_amount_id}"
    if const_cid in closure:
        return False, f"b RQ dependency closure incorrectly includes new constant amount cid={const_cid}"
    if stage_cid not in closure:
        return False, f"b RQ dependency closure missing stage-entry amount cid={stage_cid}"
    return True, ""


def _r4_expr_has_literal(expr: Any, value: str) -> bool:
    if isinstance(expr, dict):
        if expr.get("kind") == "literal" and str(expr.get("value")) == value:
            return True
        for key, item in expr.items():
            if key == "span":
                continue
            if _r4_expr_has_literal(item, value):
                return True
    elif isinstance(expr, list):
        return any(_r4_expr_has_literal(item, value) for item in expr)
    return False


def _r4_rq_table_plus3_check(
    doc: Any,
    by_id: dict[int, dict[str, Any]],
    col: dict[str, Any],
) -> tuple[bool, str]:
    origin = col.get("origin") or {}
    if not isinstance(origin, dict) or origin.get("kind") != "table_column":
        return False, f"exported amount column origin is not table_column: {origin!r}"
    table_id = origin.get("table_id")
    tables = doc.get("tables") if isinstance(doc, dict) else None
    table = None
    if isinstance(tables, list):
        for tbl in tables:
            if isinstance(tbl, dict) and tbl.get("id") == table_id:
                table = tbl
                break
    if not isinstance(table, dict):
        return False, f"RQ missing table id {table_id} for exported amount"
    rel = table.get("relation") or {}
    if not isinstance(rel, dict) or rel.get("kind") != "pipeline":
        return False, f"RQ table id {table_id} relation is not pipeline"
    rel_cols = rel.get("columns") or []
    rel_names = [c.get("name") for c in rel_cols if isinstance(c, dict)]
    if rel_names != ["id", "amount"]:
        return False, f"RQ exported table columns mismatch: {rel_names}"
    computed_id = None
    selected_ids: list[int] | None = None
    for tr in rel.get("transforms") or []:
        if not isinstance(tr, dict):
            continue
        if tr.get("kind") == "compute":
            comp = tr.get("compute") or {}
            if not isinstance(comp, dict):
                continue
            expr = comp.get("expr") or {}
            if (
                comp.get("name") == "amount"
                and isinstance(expr, dict)
                and expr.get("kind") == "binary"
                and expr.get("op") == "+"
                and _r4_expr_has_literal(expr, "3")
                and len(set(_r4_expr_refs(expr))) >= 1
            ):
                computed_id = comp.get("id")
        elif tr.get("kind") == "select":
            selected_ids = [x for x in (tr.get("columns") or []) if isinstance(x, int)]
    if computed_id is None:
        return False, "RQ exported q relation lacks amount + 3 computed transform"
    if not selected_ids or computed_id not in selected_ids:
        return False, f"RQ exported q relation select {selected_ids} does not retain computed amount id {computed_id}"
    return True, ""


def _r4_rq_validate_l03(doc: Any) -> tuple[bool, str]:
    by_id, cids, err = _r4_rq_columns(doc)
    if err:
        return False, err
    names, out, err = _r4_rq_output_items(doc)
    if err:
        return False, err
    if names != {"old", "current"}:
        return False, f"L03 RQ output columns mismatch: expected old/current, observed {sorted(names)}"
    old_col = out["old"]
    cur_col = out["current"]
    old_refs = _r4_expr_refs((old_col.get("origin") or {}).get("expr"))
    cur_refs = _r4_expr_refs((cur_col.get("origin") or {}).get("expr"))
    const_ids = [
        cid
        for cid, col in by_id.items()
        if (col.get("origin") or {}).get("kind") == "computed"
        and isinstance((col.get("origin") or {}).get("expr"), dict)
        and (col.get("origin") or {}).get("expr", {}).get("kind") == "literal"
        and str((col.get("origin") or {}).get("expr", {}).get("value")) == "100"
    ]
    if len(const_ids) != 1:
        return False, f"expected one constant amount cid (100) in L03 RQ, found {const_ids}"
    const_cid = const_ids[0]
    if const_cid not in cur_refs:
        return False, f"current RQ dependency must reference new constant cid={const_cid}, observed refs={cur_refs}"
    if const_cid in old_refs:
        return False, f"old RQ dependency incorrectly references new constant cid={const_cid}"
    # Old must reference the q export/calculation value, not the outer overwrite or raw t amount directly.
    old_closure = _r4_rq_closure(by_id, int(old_col["id"]))
    if const_cid in old_closure:
        return False, "old RQ dependency closure includes new constant overwrite cid"
    ref_cols = []
    for cid in old_refs:
        col = by_id.get(cid)
        if isinstance(col, dict):
            ref_cols.append(col)
    if len(ref_cols) != 1:
        return False, f"old RQ must directly reference one exported q amount/table column, observed refs={old_refs}"
    ok_tbl, detail_tbl = _r4_rq_table_plus3_check(doc, by_id, ref_cols[0])
    if not ok_tbl:
        return False, "old RQ dependency does not reach the LET computed `amount + 3` expression: " + detail_tbl
    return True, ""


def _r4_rq_validate_l02(doc: Any) -> tuple[bool, str]:
    by_id, cids, err = _r4_rq_columns(doc)
    if err:
        return False, err
    names, out, err = _r4_rq_output_items(doc)
    if err:
        return False, err
    if names != {"id", "amount"}:
        return False, f"L02 RQ output columns mismatch: expected ['id', 'amount'], observed {sorted(names)}"
    const_ids = [
        cid
        for cid, col in by_id.items()
        if (col.get("origin") or {}).get("kind") == "computed"
        and isinstance((col.get("origin") or {}).get("expr"), dict)
        and (col.get("origin") or {}).get("expr", {}).get("kind") == "literal"
        and str((col.get("origin") or {}).get("expr", {}).get("value")) == "100"
    ]
    if not const_ids:
        return False, "L02 RQ missing outer overwrite constant 100"
    const_cid = const_ids[0]
    amount_col = out["amount"]
    if int(amount_col["id"]) == const_cid:
        return False, "L02 q.* amount incorrectly selects the outer overwrite constant cid"
    closure = _r4_rq_closure(by_id, int(amount_col["id"]))
    if const_cid in closure:
        return False, "L02 q.* amount dependency closure includes outer overwrite constant cid"
    ok_tbl, detail_tbl = _r4_rq_table_plus3_check(doc, by_id, amount_col)
    if not ok_tbl:
        return False, "L02 q.* amount dependency does not preserve the exported `amount + 3` computation: " + detail_tbl
    return True, ""


# T01..T04 core stage transforms; T05..T10 extra beyond core matrix.
_R4_T_BODIES: dict[str, str] = {
    "T01": "derive {amount = t.amount * 2}",
    "T02": "derive {amount = t.amount + 7}",
    "T03": "derive {amount = -t.amount}",
    "T04": "derive {amount = 50}",
    "T05": "derive {amount = u.amount * 2}",
    "T06": "derive {amount = t.amount + u.amount}",
    "T07": "sort t.id\nderive {amount = row_number this}",
    "T08": "sort t.id\nderive {amount = lag 1 t.amount}",
}

_R4_T_CODES_CORE = ["T01", "T02", "T03", "T04"]
_R4_T_CODES_EXTRA = ["T05", "T06", "T07", "T08"]
_R4_C_CODES_CORE = ["C01", "C02", "C03", "C04", "C05", "C06", "C07", "C08"]

_R4_C_LINES: dict[str, str] = {
    "C01": "derive {amount = 100, p = u.amount, b = amount + 1}",
    "C02": "derive {amount = 100, b = amount + 1, p = u.amount}",
    "C03": "derive {p = u.amount, b = amount + 1}",
    "C04": "derive {b = amount + 1, p = u.amount}",
    "C05": "derive {p = u.amount, amount = 100, b = amount + 1}",
    "C06": "derive {p = u.amount, b = amount + 1, amount = 100}",
    "C07": "derive {amount = amount + 1, p = u.amount, b = amount + 1}",
    "C08": "derive {p = u.amount, b = amount + 1, c = b * 2}",
}


def _r4_null_binary(a: Any, b: Any, op: Callable[[Any, Any], Any]) -> Any:
    if a is None or b is None:
        return None
    return op(a, b)


def _r4_stage_value(tcode: str, ta: Any, ua: Any, rn: int | None, lag_prev: Any) -> Any:
    if tcode == "T01":
        return None if ta is None else ta * 2
    if tcode == "T02":
        return None if ta is None else ta + 7
    if tcode == "T03":
        return None if ta is None else -ta
    if tcode == "T04":
        return 50
    if tcode == "T05":
        return None if ua is None else ua * 2
    if tcode == "T06":
        return _r4_null_binary(ta, ua, lambda x, y: x + y)
    if tcode == "T07":
        return rn
    if tcode == "T08":
        return lag_prev
    raise ValueError(f"unknown T code {tcode}")


def _r4_c_value(ccode: str, stage: Any, ua: Any) -> tuple[list[str], list[Any]]:
    add1 = lambda v: None if v is None else v + 1
    mul2 = lambda v: None if v is None else v * 2
    if ccode in ("C01", "C02", "C05", "C06"):
        return ["amount", "p", "b"], [100, ua, add1(stage)]
    if ccode in ("C03", "C04"):
        return ["amount", "p", "b"], [stage, ua, add1(stage)]
    if ccode == "C07":
        return ["amount", "p", "b"], [add1(stage), ua, add1(stage)]
    if ccode == "C08":
        return ["amount", "p", "b", "c"], [stage, ua, add1(stage), mul2(add1(stage))]
    raise ValueError(f"unknown C code {ccode}")


def _r4_join_rows_oracle(db_name: str, tcode: str) -> tuple[list[str], list[tuple[Any, ...]]]:
    spec = R4_DATASETS[db_name]
    joined: list[tuple[int, Any, int, Any]] = []
    for tr in spec["t_rows"]:
        for ur in spec["u_rows"]:
            if tr[0] == ur[0]:
                joined.append((tr[0], tr[1], ur[0], ur[1]))
    joined.sort(key=lambda x: x[0])
    expected: list[tuple[Any, ...]] = []
    prev_ta: Any = None
    first = True
    for idx, (_, ta, _, ua) in enumerate(joined, start=1):
        rn = idx if tcode == "T07" else None
        lag_prev = None if first else prev_ta
        stage = _r4_stage_value(tcode, ta, ua, rn, lag_prev)
        # pick columns/values for all C variants would differ; handled caller
        expected.append((stage, ua))
        prev_ta = ta
        first = False
    return [], expected


def _r4_core_case(
    compiler: SchemaCompiler,
    db_name: str,
    tcode: str,
    ccode: str,
    schema: SchemaTables,
    sid: str,
    org: str,
) -> CheckResult:
    source = (
        "from t\n"
        "join u (t.id == u.k)\n"
        f"{_R4_T_BODIES[tcode]}\n"
        + ("select {*}\n" if org == "STAR" else "")
        + f"{_R4_C_LINES[ccode]}\n"
        + ("select {amount, p, b, c}\n" if ccode == "C08" else "select {amount, p, b}\n")
    )
    spec = R4_DATASETS[db_name]
    joined: list[tuple[int, Any, Any]] = []
    for tr in spec["t_rows"]:
        for ur in spec["u_rows"]:
            if tr[0] == ur[0]:
                joined.append((tr[0], tr[1], ur[1]))
    joined.sort(key=lambda x: x[0])
    rows: list[tuple[Any, ...]] = []
    expected_names: list[str] = ["amount", "p", "b"]
    prev_ta: Any = None
    first = True
    for idx, (_, ta, ua) in enumerate(joined, start=1):
        rn = idx if tcode == "T07" else None
        lag_prev = None if first else prev_ta
        stage = _r4_stage_value(tcode, ta, ua, rn, lag_prev)
        names, vals = _r4_c_value(ccode, stage, ua)
        expected_names = names
        rows.append(tuple(vals))
        prev_ta = ta
        first = False
    cid = f"R4-CORE-{db_name}-{tcode}-{ccode}-{sid}-{org}"
    check = _r4_sql_check(
        compiler,
        cid,
        "r4-stage-authority",
        source,
        schema,
        db_name,
        expected_names,
        rows,
        schema_label=sid,
    )
    check.notes.update(
        {
            "dataset": db_name,
            "tcode": tcode,
            "ccode": ccode,
            "schema_id": sid,
            "organization": org,
            "matrix": "core",
        }
    )
    return check


def _r4_expected_core_ids() -> set[str]:
    # Deliberately independent literal dimension list for integrity verification.
    datasets = ("D2", "D3")
    ts = ("T01", "T02", "T03", "T04")
    cs = ("C01", "C02", "C03", "C04", "C05", "C06", "C07", "C08")
    sids = ("S1", "S3")
    orgs = ("DIRECT", "STAR")
    return {
        f"R4-CORE-{ds}-{tc}-{cc}-{sid}-{org}"
        for ds in datasets
        for tc in ts
        for cc in cs
        for sid in sids
        for org in orgs
    }


def run_round4_stage_authority_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    sec = "r4-stage-authority"
    # 256 mandatory core cases: D2/D3 x T01..T04 x C01..C08 x S1/S3 x DIRECT/STAR.
    for db_name in ("D2", "D3"):
        for tcode in _R4_T_CODES_CORE:
            for ccode in _R4_C_CODES_CORE:
                for sid, schema in (("S1", _R4_S1_2), ("S3", _R4_S3_2)):
                    for org in ("DIRECT", "STAR"):
                        results.append(
                            _r4_core_case(compiler, db_name, tcode, ccode, schema, sid, org)
                        )

    # T05..T08 x C01..C08 x S1/S3 (extra matrix, independent oracle).
    for tcode in _R4_T_CODES_EXTRA:
        for ccode in _R4_C_CODES_CORE:
            for sid, schema in (("S1", _R4_S1_2), ("S3", _R4_S3_2)):
                source = (
                    "from t\njoin u (t.id == u.k)\n"
                    f"{_R4_T_BODIES[tcode]}\n{_R4_C_LINES[ccode]}\n"
                    + ("select {amount, p, b, c}\n" if ccode == "C08" else "select {amount, p, b}\n")
                )
                spec = R4_DATASETS["D2"]
                joined = sorted(
                    [(tr[0], tr[1], ur[1]) for tr in spec["t_rows"] for ur in spec["u_rows"] if tr[0] == ur[0]],
                    key=lambda x: x[0],
                )
                rows: list[tuple[Any, ...]] = []
                names: list[str] = ["amount", "p", "b"]
                prev_ta: Any = None
                first = True
                for idx, (_, ta, ua) in enumerate(joined, start=1):
                    rn = idx if tcode == "T07" else None
                    lag_prev = None if first else prev_ta
                    stage = _r4_stage_value(tcode, ta, ua, rn, lag_prev)
                    names, vals = _r4_c_value(ccode, stage, ua)
                    rows.append(tuple(vals))
                    prev_ta = ta
                    first = False
                check = _r4_sql_check(
                    compiler,
                    f"R4-EXTRA-{tcode}-{ccode}-{sid}",
                    sec,
                    source,
                    schema,
                    "D2",
                    names,
                    rows,
                    schema_label=sid,
                )
                check.notes.update({"tcode": tcode, "ccode": ccode, "schema_id": sid, "matrix": "extra"})
                results.append(check)

    # T09 explicit SELECT alias stage-entry cases.
    t09a = (
        "from t\n"
        "select {id, amount = t.amount * 5}\n"
        "derive {amount = 100, b = amount + 1}\n"
        "select {amount, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-T09-SELECT-ALIAS-S1", sec, t09a, _R4_S1_2, "D2",
            ["amount", "b"], [(100, 46), (100, 11)], schema_label="S1",
        )
    )
    t09b = (
        "from t\njoin u (t.id == u.k)\n"
        "select {id = t.id, t.amount, chosen = t.amount * 5}\n"
        "derive {chosen = 100, b = chosen + 1}\n"
        "select {chosen, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-T09-SELECT-ALIAS-S3", sec, t09b, _R4_S3_2, "D2",
            ["chosen", "b"], [(100, 46), (100, 11)], schema_label="S3",
        )
    )

    # T10 multi-overwrite spanning stages.
    t10 = (
        "from t\n"
        "derive {amount = t.amount + 1}\n"
        "derive {amount = amount * 2}\n"
        "derive {amount = 100, p = t.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-T10-MULTI-OVERWRITE-S1", sec, t10, _R4_S1_2, "D2",
            ["amount", "p", "b"], [(100, 9, 21), (100, 2, 7)], schema_label="S1",
        )
    )
    t10_join = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount + 1}\n"
        "derive {amount = amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-T10-MULTI-OVERWRITE-S3", sec, t10_join, _R4_S3_2, "D2",
            ["amount", "p", "b"], [(100, 90, 21), (100, 20, 7)], schema_label="S3",
        )
    )

    # C09..C12 extra second-stage combinations.
    c09 = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, q = amount + u.amount, b = amount + 1}\n"
        "select {amount, p, q, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-C09-SAME-RHS-TWO-ENTRIES", sec, c09, _R4_S1_2, "D2",
            ["amount", "p", "q", "b"], [(100, 90, 108, 19), (100, 20, 24, 5)],
            schema_label="S1",
        )
    )
    c10 = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, q = u.amount + 1, r = u.amount * 2, b = amount + 1}\n"
        "select {amount, p, q, r, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-C10-REPEATED-QUALIFIED-READS", sec, c10, _R4_S1_2, "D2",
            ["amount", "p", "q", "r", "b"],
            [(100, 90, 91, 180, 19), (100, 20, 21, 40, 5)],
            schema_label="S1",
        )
    )
    c11 = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = this.amount + 1}\n"
        "select {amount, p, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-C11-THIS-ENTRY-READ", sec, c11, _R4_S1_2, "D2",
            ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], schema_label="S1",
        )
    )
    c12 = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = math.abs (amount - 20)}\n"
        "select {amount, p, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-C12-FUNCTION-EXPRESSION", sec, c12, _R4_S1_2, "D2",
            ["amount", "p", "b"], [(100, 90, 2), (100, 20, 16)], schema_label="S1",
        )
    )

    # Exact Blocking-01 sample, swapped RHS order, no second amount overwrite,
    # explicit source-retaining projection, all schema states S0..S5, D0/D1.
    b01_exact = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    b01_swap = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, b = amount + 1, p = u.amount}\n"
        "select {amount, p, b}\n"
    )
    b01_no_overwrite = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {p = u.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    for cid, src, schema, lbl, expected in (
        ("R4-B01-ORIGINAL-S1", b01_exact, _R4_S1_2, "S1", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-ORIGINAL-S3", b01_exact, _R4_S3_2, "S3", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-SWAP-S1", b01_swap, _R4_S1_2, "S1", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-SWAP-S3", b01_swap, _R4_S3_2, "S3", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-NO-SECOND-AMOUNT-S1", b01_no_overwrite, _R4_S1_2, "S1", [(18, 90, 19), (4, 20, 5)]),
        ("R4-B01-PROJECTION-S3", "from t\njoin u (t.id == u.k)\nselect {t.id, t.amount, u.k, u.amount}\nderive {amount = t.amount * 2}\nderive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n", _R4_S3_2, "S3", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-S0", b01_exact, None, "S0", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-S2", b01_exact, _R4_S2_2, "S2", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-S4", b01_exact, _R4_S4, "S4", [(100, 90, 19), (100, 20, 5)]),
        ("R4-B01-S5", b01_exact, _R4_S5, "S5", [(100, 90, 19), (100, 20, 5)]),
    ):
        results.append(
            _r4_sql_check(
                compiler, cid, sec, src, schema, "D2", ["amount", "p", "b"], expected,
                schema_label=lbl,
            )
        )
    # Existing datasets D0 / D1 with full and NULL values.
    for db_name, schema, expected in (
        ("D0", _R4_S1_3, [(100, 90, 19), (100, 20, 5), (100, 130, 27), (100, 60, 13)]),
        ("D1", _R4_S1_3, [(100, 90, None), (100, 20, 7), (100, 130, 7), (100, 60, -9)]),
    ):
        results.append(
            _r4_sql_check(
                compiler,
                f"R4-B01-{db_name}-S1",
                sec,
                b01_exact,
                schema,
                db_name,
                ["amount", "p", "b"],
                expected,
                schema_label="S1-3COL",
            )
        )
    # Duplicate right matches, LEFT unmatched, empty input.
    results.append(
        _r4_sql_check(
            compiler, "R4-B01-DUP-JOIN", sec, b01_exact, _R4_S3_2, "D2DUP",
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 95, 19), (100, 20, 5)],
            schema_label="S3",
        )
    )
    b01_left = (
        "from t\njoin side:left u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-B01-LEFT-UNMATCHED", sec, b01_left, _R4_S3_2, "D2LEFT",
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5), (100, None, 15)],
            schema_label="S3",
        )
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-B01-EMPTY-INPUT", sec, b01_exact, _R4_S3_2, "EMPTY",
            ["amount", "p", "b"], [], schema_label="S3",
        )
    )
    # Mirrored left/right sources and partial/full schema on the mirror.
    b01_mirror = (
        "from u\njoin t (u.k == t.id)\n"
        "derive {amount = u.amount * 2}\n"
        "derive {amount = 100, p = t.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    b01_mirror_swap = (
        "from u\njoin t (u.k == t.id)\n"
        "derive {amount = u.amount * 2}\n"
        "derive {amount = 100, b = amount + 1, p = t.amount}\n"
        "select {amount, p, b}\n"
    )
    for cid, src, schema, lbl in (
        ("R4-B01-MIRROR-S3", b01_mirror, _R4_S3_2, "S3-mirror"),
        ("R4-B01-MIRROR-SWAP-S3", b01_mirror_swap, _R4_S3_2, "S3-mirror"),
        ("R4-B01-MIRROR-S2", b01_mirror, _R4_S2_2, "S2-mirror"),
    ):
        results.append(
            _r4_sql_check(
                compiler, cid, sec, src, schema, "D2",
                ["amount", "p", "b"], [(100, 9, 181), (100, 2, 41)],
                schema_label=lbl,
            )
        )
    # Stage-entry authority with prior computed/overwrite history still queries original t.
    three_values = (
        "from t\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, previous = amount, original = t.amount}\n"
        "select {amount, previous, original}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-THREE-VALUE-IDENTITIES", sec, three_values, _R4_S1_2, "D2",
            ["amount", "previous", "original"],
            [(100, 18, 9), (100, 4, 2)],
            schema_label="S1",
        )
    )
    # Unrelated protein schema and no-schema compatibility open mixed regression.
    open_mixed = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {own = t.amount * 2}\n"
        "derive {own = 100, other = own + 1}\n"
        "select {own, other}\n"
    )
    open_mixed_let = (
        "let q = (\nfrom t\njoin u (t.id == u.k)\nderive {own = t.amount * 2}\n)\n"
        "from q\nderive {own = 100, other = own + 1}\nselect {own, other}\n"
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-COMPAT-NO-SCHEMA-OPEN-MIXED", sec, open_mixed, None, "D2",
            ["own", "other"], [(100, 19), (100, 5)], schema_label="S0",
        )
    )
    results.append(
        _r4_sql_check(
            compiler, "R4-COMPAT-NO-SCHEMA-OPEN-MIXED-LET", sec, open_mixed_let, None, "D2",
            ["own", "other"], [(100, 19), (100, 5)], schema_label="S0",
        )
    )
    return results


R4_DATASETS["D2P"] = {
    "t_cols": ["id", "price"],
    "t_rows": [(1, 9), (2,2)],
    "u_cols": ["k", "price"],
    "u_rows": [(1, 90), (2, 20)],
}


def _r4_lineage_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    schema: SchemaTables | None,
    expected: dict[str, set[str]],
    expected_predicates: set[str] | None = None,
    db_name: str = "D2",
) -> CheckResult:
    args = ["lineage", "--json"]
    if schema is not None:
        args.extend(["--schema-json", to_schema_json(schema)])
    rc, out, err = run_cli(compiler.bin_path, args, source)
    notes = {
        "prql": source,
        "schema": _r4_schema_label(schema),
        "dataset": db_name,
        "real_db": False,
        "lineage": True,
    }
    if rc != 0:
        return CheckResult(
            case_id,
            section,
            False,
            f"lineage CLI failed rc={rc}: {err.strip()[:240]}",
            expected=expected,
            observed={"rc": rc, "stderr": err[:320]},
            notes=notes,
        )
    try:
        doc = json.loads(out)
    except json.JSONDecodeError as exc:
        return CheckResult(
            case_id,
            section,
            False,
            f"lineage JSON parse error: {exc}",
            expected=expected,
            observed={"stdout": out[:320]},
            notes=notes,
        )
    ok, detail = _r4_lineage_validate(
        doc, expected, expected_predicates=expected_predicates
    )
    observed_cols = {}
    if isinstance(doc, dict):
        for entry in doc.get("columns") or []:
            if isinstance(entry, dict) and isinstance(entry.get("name"), str):
                observed_cols[entry["name"]] = sorted(_r4_lineage_sources(entry))
    return CheckResult(
        case_id,
        section,
        ok,
        detail,
        expected={k: sorted(v) for k, v in expected.items()},
        observed={"columns": observed_cols},
        notes=notes,
    )


def _r4_rq_check(
    compiler: SchemaCompiler,
    case_id: str,
    section: str,
    source: str,
    schema: SchemaTables,
    validator: Callable[[Any], tuple[bool, str]],
    validator_name: str,
    db_name: str = "D2",
) -> CheckResult:
    args = ["resolve", "--json", "--schema-json", to_schema_json(schema)]
    rc, out, err = run_cli(compiler.bin_path, args, source)
    notes = {
        "prql": source,
        "schema": _r4_schema_label(schema),
        "dataset": db_name,
        "real_db": False,
        "resolve_rq": True,
        "validator": validator_name,
    }
    if rc != 0:
        return CheckResult(
            case_id,
            section,
            False,
            f"resolve CLI failed rc={rc}: {err.strip()[:240]}",
            observed={"rc": rc, "stderr": err[:320]},
            notes=notes,
        )
    try:
        doc = json.loads(out)
    except json.JSONDecodeError as exc:
        return CheckResult(
            case_id,
            section,
            False,
            f"resolve JSON parse error: {exc}",
            observed={"stdout": out[:320]},
            notes=notes,
        )
    ok, detail = validator(doc)
    return CheckResult(
        case_id,
        section,
        ok,
        detail,
        observed={"kind": doc.get("kind") if isinstance(doc, dict) else None},
        notes=notes,
    )


def run_round4_qualified_lifecycle_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    sec = "r4-qualified-lifecycle"

    def add(
        cid: str,
        source: str,
        schema: SchemaTables | None,
        names: Sequence[str],
        rows: Sequence[Sequence[Any]],
        *,
        db_name: str = "D2",
        label: str | None = None,
    ) -> None:
        results.append(
            _r4_sql_check(
                compiler,
                cid,
                sec,
                source,
                schema,
                db_name,
                names,
                rows,
                schema_label=label,
            )
        )

    def add_err(
        cid: str,
        source: str,
        schema: SchemaTables | None,
        code: str,
        *,
        db_name: str = "D2",
        label: str | None = None,
    ) -> None:
        check = _r4_error_check(compiler, cid, sec, source, schema, code, db_name)
        if label is not None:
            check.notes["schema_id"] = label
        results.append(check)

    # L01..L04 direct closed sources.
    add(
        "R4-L01-DIRECT-OVERWRITE-T-STAR",
        "from t\nderive {amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-L02-DIRECT-T-AMOUNT-AND-AMOUNT",
        "from t\nderive {amount = 100}\nselect {old = t.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(9, 100), (2, 100)],
        label="S1",
    )
    add(
        "R4-L03-DIRECT-DOUBLE-OVERWRITE-T-STAR",
        "from t\nderive {amount = t.amount * 2}\nderive {amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    ord_schema: SchemaTables = [(["t"], ["amount", "id", "dept"]), (["u"], ["k", "amount"])]
    add(
        "R4-L04-DIRECT-SCHEMA-ORDER-T-STAR",
        "from t\nderive {amount = 100}\nselect {t.*}\n",
        ord_schema,
        ["amount", "id", "dept"],
        [(9, 1, "A"), (2, 2, "A")],
        db_name="ORD",
        label="ORD",
    )

    # L05..L15 LET exports.
    add(
        "R4-L05-LET-RAW-OVERWRITE-Q-STAR",
        "let q = (\nfrom t\n)\nfrom q\nderive {amount = 100}\nselect {q.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-L06-LET-RAW-OVERWRITE-Q-AMOUNT",
        "let q = (\nfrom t\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(9, 100), (2, 100)],
        label="S1",
    )
    add(
        "R4-L07-LET-COMPUTED-PLUS3-Q-STAR",
        "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {q.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 12), (2, 5)],
        label="S1",
    )
    add(
        "R4-L08-LET-COMPUTED-PLUS3-Q-AMOUNT",
        "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(12, 100), (5, 100)],
        label="S1",
    )
    add(
        "R4-L08S3-LET-COMPUTED-PLUS3-Q-AMOUNT",
        "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S3_2,
        ["old", "current"],
        [(12, 100), (5, 100)],
        label="S3",
    )
    add(
        "R4-L09-LET-RENAMED-EXPORTED-AMOUNT",
        "let q = (\nfrom t\nselect {id, exported_amount = amount + 2}\n)\nfrom q\nderive {exported_amount = 100}\nselect {old = q.exported_amount, current = exported_amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(11, 100), (4, 100)],
        label="S1",
    )
    add_err(
        "R4-L10-LET-REMOVED-AMOUNT-NO-REVIVE",
        "let q = (\nfrom t\nselect !{amount}\n)\nfrom q\nderive {amount = 100}\nselect {q.amount}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add(
        "R4-L11-LET-WINDOW-EXPORT-KEPT",
        "let q = (\nfrom t\nsort id\nderive {rn = row_number this}\n)\nfrom q\nderive {rn = 100}\nselect {old = q.rn, current = rn}\n",
        _R4_S1_2,
        ["old", "current"],
        [(1, 100), (2, 100)],
        label="S1",
    )
    add(
        "R4-L12-LET-AGGREGATE-EXPORT-KEPT",
        "let q = (\nfrom t\naggregate {total = sum amount}\n)\nfrom q\nderive {total = 100}\nselect {old = q.total, current = total}\n",
        _R4_S1_2,
        ["old", "current"],
        [(11, 100)],
        label="S1",
    )
    add(
        "R4-L13-LET-SORT-TAKE-ROW-IDENTITY",
        "let q = (\nfrom t\nsort {-id}\ntake 1\n)\nfrom q\nderive {amount = 100}\nselect {id, amount}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(2, 100)],
        label="S1",
    )
    add(
        "R4-L14-NESTED-TWO-LET",
        "let q = (\nfrom t\nderive {amount = amount + 1}\n)\nlet r = (\nfrom q\nderive {amount = amount + 2}\n)\nfrom r\nderive {amount = 100}\nselect {old = r.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(12, 100), (5, 100)],
        label="S1",
    )
    add(
        "R4-L15-NESTED-FIVE-LET",
        "let q = (from t)\n"
        "let r = (\nfrom q\nderive {amount = amount + 1}\n)\n"
        "let s = (\nfrom r\nderive {amount = amount + 1}\n)\n"
        "let p = (\nfrom s\nderive {amount = amount + 1}\n)\n"
        "let x = (\nfrom p\nderive {amount = amount + 1}\n)\n"
        "from x\nderive {amount = 100}\nselect {old = x.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(13, 100), (6, 100)],
        label="S1",
    )

    # L16..L18 multi-instance LET.
    add(
        "R4-L16-SAME-LET-TWO-ALIASES",
        "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\n"
        "select {aid = a.id, aamt = a.amount, bid = b.id, bamt = b.amount}\n",
        _R4_S3_2,
        ["aid", "aamt", "bid", "bamt"],
        [(1, 9, 1, 9), (2, 2, 2, 2)],
        label="S3",
    )
    add(
        "R4-L17-SELF-JOIN-ONE-SIDE-OVERWRITE",
        "let q = (from t)\nlet a = (\nfrom q\nderive {amount = 100}\n)\n"
        "let b = (\nfrom q\n)\nfrom a\njoin b (a.id == b.id)\n"
        "select {aid = a.id, aamt = a.amount, bid = b.id, bamt = b.amount}\n",
        _R4_S3_2,
        ["aid", "aamt", "bid", "bamt"],
        [(1, 100, 1, 9), (2, 100, 2, 2)],
        label="S3",
    )
    add(
        "R4-L18-SAME-LET-MULTIPLE-RELATIONS",
        "let q = (from t)\nlet r = (\nfrom q\nderive {amount = 100}\n)\n"
        "let s = (\nfrom q\nderive {amount = 200}\n)\nfrom r\njoin s (r.id == s.id)\n"
        "select {rid = r.id, ramt = r.amount, samt = s.amount}\n",
        _R4_S3_2,
        ["rid", "ramt", "samt"],
        [(1, 100, 200), (2, 100, 200)],
        label="S3",
    )

    # P01..P12 transparent vs narrowing projections.
    add(
        "R4-P01-SELECT-STAR-OVERWRITE-T-STAR",
        "from t\nselect {*}\nderive {amount = amount * 2}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-P01D3-SELECT-STAR-OVERWRITE-T-STAR",
        "from t\nselect {*}\nderive {amount = amount * 2}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 0), (2, -5), (3, None), (4, 7)],
        db_name="D3",
        label="D3-S1",
    )
    add(
        "R4-P02-SELECT-T-STAR-OVERWRITE-T-STAR",
        "from t\nselect {t.*}\nderive {amount = amount * 2}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-P03-MULTI-TRANSPARENT-SELECT-OVERWRITE",
        "from t\nselect {*}\nselect {t.*}\nselect {*}\nderive {amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-P04-LET-TRANSPARENT-SELECT-OVERWRITE-Q-STAR",
        "let q = (from t)\nfrom q\nselect {*}\nderive {amount = 100}\nselect {q.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add_err(
        "R4-P05-EXCLUDE-THEN-RECREATE-OLD-QUALIFIER",
        "from t\nselect !{amount}\nderive {amount = 100}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add_err(
        "R4-P06-OVERWRITE-SELECT-NEW-OLD-NOT-REVIVED",
        "from t\nderive {amount = 100}\nselect {amount}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add(
        "R4-P07-PARTIAL-LET-Q-STAR-SHAPE",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nderive {amount = 100}\nselect {q.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add_err(
        "R4-P08-RENAME-LET-OLD-QUALIFIER",
        "let q = (\nfrom t\nselect {ident = id, amount}\n)\nfrom q\nselect {q.id}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add_err(
        "R4-P08B-RENAME-DIRECT-OLD-QUALIFIER",
        "from t\nselect {ident = id, amount}\nselect {t.id}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add(
        "R4-P09-TWO-SOURCES-T-STAR-ONLY-T",
        "from t\njoin u (t.id == u.k)\nselect {t.*}\n",
        _R4_S3_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S3",
    )
    add(
        "R4-P09B-TWO-SOURCES-QUALIFIED-AFTER-OVERWRITE",
        "from t\njoin u (t.id == u.k)\nselect {t.*}\nderive {amount = 100}\nselect {t.amount}\n",
        _R4_S3_2,
        ["amount"],
        [(9,), (2,)],
        label="S3",
    )
    add(
        "R4-P10-EXCLUDE-AMOUNT-T-STAR-NO-REVIVE",
        "from t\nselect !{amount}\nderive {amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id"],
        [(1,), (2,)],
        label="S1",
    )
    add_err(
        "R4-P10B-EXCLUDE-AMOUNT-T-AMOUNT-NO-REVIVE",
        "from t\nselect !{amount}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add(
        "R4-P11-UNRELATED-DERIVE-AROUND-TRANSPARENT",
        "from t\nderive {extra = 5}\nselect {*}\nderive {amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-P11B-UNRELATED-DERIVE-AFTER-TRANSPARENT",
        "from t\nselect {*}\nderive {amount = 100}\nderive {extra = 1}\nselect {t.amount}\n",
        _R4_S1_2,
        ["amount"],
        [(9,), (2,)],
        label="S1",
    )
    add_err(
        "R4-P12-STAR-WITH-OVERWRITE-NOT-TRANSPARENT",
        "from t\nselect {*, amount = 100}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
        label="S1",
    )
    add(
        "R4-P12B-STAR-WITH-OVERWRITE-T-STAR-NO-AMOUNT",
        "from t\nselect {*, amount = 100}\nselect {t.*}\n",
        _R4_S1_2,
        ["id"],
        [(1,), (2,)],
        label="S1",
    )

    # Q01..Q08 partial open relations and ambiguity.
    add(
        "R4-Q01-CLOSED-T-OPEN-U-QUALIFIED-T",
        "from t\njoin u (t.id == u.k)\nselect {t.id, t.amount}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add_err(
        "R4-Q02-LET-AMBIGUOUS-Q-AMOUNT",
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\nselect {q.amount}\n",
        _R4_S3_2,
        "ambiguous_column",
        label="S3",
    )
    add_err(
        "R4-Q02B-LET-AMBIGUOUS-SUM-AMOUNT",
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\naggregate {s = sum amount}\n",
        _R4_S3_2,
        "ambiguous_column",
        label="S3",
    )
    add(
        "R4-Q03-LET-MULTI-WILDCARD-UNIQUE-K",
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\nselect {q.k}\n",
        _R4_S3_2,
        ["k"],
        [(1,), (2,)],
        label="S3",
    )
    add_err(
        "R4-Q03B-LET-MULTI-WILDCARD-AMBIG-K-PARTIAL-OPEN",
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\nselect {q.k}\n",
        _R4_S2_2,
        "ambiguous_column",
        label="S2",
    )
    add(
        "R4-Q03C-LET-MULTI-WILDCARD-UNIQUE-ID-PARTIAL-OPEN",
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\nselect {q.id}\n",
        _R4_S2_2,
        ["id"],
        [(1,), (2,)],
        label="S2",
    )
    add(
        "R4-Q03D-TWO-LET-WILDCARD-INDEPENDENT-S0",
        "let a = (from t)\nlet b = (from u)\nfrom a\njoin b (a.id == b.k)\n"
        "select {aid = a.id, aamt = a.amount, bamt = b.amount}\n",
        None,
        ["aid", "aamt", "bamt"],
        [(1, 9, 90), (2, 2, 20)],
        label="S0",
    )
    add(
        "R4-Q04-DISAMBIGUATED-EXPORT-BUSINESS-ALIAS",
        "let q = (\nfrom t\njoin u (t.id == u.k)\nselect {id = t.id, amt = t.amount}\n)\n"
        "from q\naggregate {s = sum amt}\n",
        _R4_S3_2,
        ["s"],
        [(11,)],
        label="S3",
    )
    add_err(
        "R4-Q05-LET-REINSTANTIATE-NEW-JOIN-AMBIGUITY",
        "let q = (\nfrom t\njoin u (t.id == u.k)\nselect {t.id, t.amount}\n)\n"
        "from q\njoin u (id == u.k)\nselect {amount}\n",
        _R4_S3_2,
        "ambiguous_column",
        label="S3",
    )
    add(
        "R4-Q06-PARTIAL-OPEN-Q-AMOUNT-OVERWRITE-S0",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nderive {amount = 100}\n"
        "select {old = q.amount, current = amount}\n",
        None,
        ["old", "current"],
        [(9, 100), (2, 100)],
        label="S0",
    )
    add(
        "R4-Q06B-PARTIAL-OPEN-T-CLOSED-U-OPEN-Q-AMOUNT",
        "let q = (\nfrom t\njoin u (t.id == u.k)\nselect {t.id, t.amount}\n)\n"
        "from q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(9, 100), (2, 100)],
        label="S1",
    )
    add(
        "R4-Q07-DUPLICATE-EXPORT-NAMES-NOT-COMPRESSED",
        "let q = (\nfrom t\njoin u (t.id == u.k)\nselect {t.amount, u.amount}\n)\n"
        "from q\nselect {q.*}\n",
        _R4_S3_2,
        ["amount", "amount"],
        [(9, 90), (2, 20)],
        label="S3",
    )
    add(
        "R4-Q08-INSTANCE-WILDCARD-UNIQUE-S1",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.*}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-Q08B-INSTANCE-EXPLICIT-UNIQUE-S1",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.id, q.amount}\n",
        _R4_S1_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S1",
    )
    add(
        "R4-Q08C-INSTANCE-WILDCARD-PARTIAL-OPEN-S2",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.*}\n",
        _R4_S2_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S2",
    )
    add(
        "R4-Q08D-INSTANCE-EXPLICIT-PARTIAL-OPEN-S2",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.id, q.amount}\n",
        _R4_S2_2,
        ["id", "amount"],
        [(1, 9), (2, 2)],
        label="S2",
    )
    return results


def run_round4_metamorphic_suite(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    sec = "r4-metamorphic"
    b01 = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\n"
        "select {amount, p, b}\n"
    )
    b01_swap = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {amount = t.amount * 2}\n"
        "derive {amount = 100, b = amount + 1, p = u.amount}\n"
        "select {amount, p, b}\n"
    )
    lin_b01 = {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}
    pred_b01 = {"t.id", "u.k"}

    def sql(cid, src, schema, names, rows, db="D2", label=None):
        results.append(
            _r4_sql_check(compiler, cid, sec, src, schema, db, names, rows, schema_label=label)
        )

    # MR-A01 independent RHS order swap.
    sql("R4-MR-A01-BASE-RHS-ORDER", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A01-SWAPPED-RHS-ORDER", b01_swap, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    results.append(_r4_lineage_check(compiler, "R4-MR-A01-LINEAGE-BASE", sec, b01, _R4_S3_2, lin_b01, pred_b01))
    results.append(_r4_lineage_check(compiler, "R4-MR-A01-LINEAGE-SWAPPED", sec, b01_swap, _R4_S3_2, lin_b01, pred_b01))

    # MR-A02 unrelated qualified read.
    a02_base = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, b = amount + 1}\nselect {amount, b}\n"
    )
    sql("R4-MR-A02-WITHOUT-P-READ", a02_base, _R4_S3_2, ["amount", "b"], [(100, 19), (100, 5)], label="S3")
    sql("R4-MR-A02-WITH-P-READ", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    results.append(_r4_lineage_check(compiler, "R4-MR-A02-LINEAGE-B", sec, b01, _R4_S3_2, {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}))

    # MR-A03 repeated qualified reads.
    a03_one = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    a03_multi = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p1 = u.amount, p2 = u.amount, b = amount + 1, d = u.amount + u.amount}\n"
        "select {amount, p1, p2, b, d}\n"
    )
    sql("R4-MR-A03-SINGLE-READ", a03_one, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A03-MULTI-READ", a03_multi, _R4_S3_2, ["amount", "p1", "p2", "b", "d"], [(100, 90, 90, 19, 180), (100, 20, 20, 5, 40)], label="S3")
    results.append(_r4_lineage_check(compiler, "R4-MR-A03-LINEAGE-B", sec, a03_multi, _R4_S3_2, {"amount": set(), "p1": {"u.amount"}, "p2": {"u.amount"}, "b": {"t.amount"}, "d": {"u.amount"}}))

    # MR-A04 full vs partial schema when binding disambiguated.
    a04 = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = t.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    sql("R4-MR-A04-PARTIAL-S1", a04, _R4_S1_2, ["amount", "p", "b"], [(100, 9, 19), (100, 2, 5)], label="S1")
    sql("R4-MR-A04-FULL-S3", a04, _R4_S3_2, ["amount", "p", "b"], [(100, 9, 19), (100, 2, 5)], label="S3")

    # MR-A05 left/right mirror.
    mirror = (
        "from u\njoin t (u.k == t.id)\nderive {amount = u.amount * 2}\n"
        "derive {amount = 100, p = t.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    sql("R4-MR-A05-DIRECT", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A05-MIRROR", mirror, _R4_S3_2, ["amount", "p", "b"], [(100, 9, 181), (100, 2, 41)], label="S3")
    results.append(_r4_lineage_check(compiler, "R4-MR-A05-LINEAGE-MIRROR", sec, mirror, _R4_S3_2, {"amount": set(), "p": {"t.amount"}, "b": {"u.amount"}}, {"u.k", "t.id"}))

    # MR-A06 rename business field.
    schema_r: SchemaTables = [(["t"], ["id", "gross"]), (["u"], ["k", "gross"])]
    gross = (
        "from t\njoin u (t.id == u.k)\nderive {gross = t.gross * 2}\n"
        "derive {gross = 100, p = u.gross, b = gross + 1}\nselect {gross, p, b}\n"
    )
    sql("R4-MR-A06-RENAME-GROSS", gross, schema_r, ["gross", "p", "b"], [(100, 90, 19), (100, 20, 5)], db="D2R", label="D2R")
    schema_p: SchemaTables = [(["t"], ["id", "price"]), (["u"], ["k", "price"])]
    price = (
        "from t\njoin u (t.id == u.k)\nderive {price = t.price * 2}\n"
        "derive {price = 100, p = u.price, b = price + 1}\nselect {price, p, b}\n"
    )
    sql("R4-MR-A06-RENAME-PRICE", price, schema_p, ["price", "p", "b"], [(100, 90, 19), (100, 20, 5)], db="D2P", label="D2P")

    # MR-A07 constant change.
    b777 = b01.replace("amount = 100,", "amount = 777,")
    sql("R4-MR-A07-CONSTANT-100", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A07-CONSTANT-777", b777, _R4_S3_2, ["amount", "p", "b"], [(777, 90, 19), (777, 20, 5)], label="S3")
    results.append(_r4_lineage_check(compiler, "R4-MR-A07-LINEAGE-777", sec, b777, _R4_S3_2, lin_b01, pred_b01))

    # MR-A08 physical source perturbation both directions.
    sql("R4-MR-A08-ORIGINAL", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], db="D2", label="D2")
    sql("R4-MR-A08-PERTURB-U-ONLY", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 50, 19), (100, 30, 5)], db="D2U", label="D2U")
    sql("R4-MR-A08-PERTURB-T-ONLY", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 41), (100, 20, 11)], db="D2T", label="D2T")
    results.append(_r4_lineage_check(compiler, "R4-MR-A08-LINEAGE-PERTURB-U", sec, b01, _R4_S3_2, {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}, pred_b01))
    results.append(_r4_lineage_check(compiler, "R4-MR-A08-LINEAGE-PERTURB-T", sec, b01, _R4_S3_2, {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}, pred_b01))

    # MR-A09 transparent SELECT insertion.
    a09_after_join = (
        "from t\njoin u (t.id == u.k)\nselect {*}\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    a09_between = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\nselect {*}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    sql("R4-MR-A09-BASE", b01, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A09-STAR-AFTER-JOIN", a09_after_join, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")
    sql("R4-MR-A09-STAR-BETWEEN-DERIVES", a09_between, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)], label="S3")

    # MR-A10 LET wrapping vs inline.
    inline = (
        "from t\nderive {amount = amount + 1}\n"
        "derive {amount = 100, other = amount + 1}\nselect {amount, other}\n"
    )
    wrapped = (
        "let q = (\nfrom t\nderive {amount = amount + 1}\n)\n"
        "from q\nderive {amount = 100, other = amount + 1}\nselect {amount, other}\n"
    )
    sql("R4-MR-A10-INLINE", inline, _R4_S1_2, ["amount", "other"], [(100, 11), (100, 4)], label="S1")
    sql("R4-MR-A10-LET-WRAPPED", wrapped, _R4_S1_2, ["amount", "other"], [(100, 11), (100, 4)], label="S1")
    join_wrapped = (
        "let q = (\nfrom t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n)\n"
        "from q\nderive {amount = 100, other = amount + 1}\nselect {amount, other}\n"
    )
    join_inline = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, other = amount + 1}\nselect {amount, other}\n"
    )
    sql("R4-MR-A10-JOIN-INLINE", join_inline, _R4_S3_2, ["amount", "other"], [(100, 19), (100, 5)], label="S3")
    sql("R4-MR-A10-JOIN-LET-WRAPPED", join_wrapped, _R4_S3_2, ["amount", "other"], [(100, 19), (100, 5)], label="S3")

    # MR-A11 wildcard vs explicit columns.
    a11_star = "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.*}\n"
    a11_explicit = "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nselect {q.id, q.amount}\n"
    sql("R4-MR-A11-WILDCARD-EXPANSION", a11_star, _R4_S1_2, ["id", "amount"], [(1, 9), (2, 2)], label="S1")
    sql("R4-MR-A11-EXPLICIT-COLUMNS", a11_explicit, _R4_S1_2, ["id", "amount"], [(1, 9), (2, 2)], label="S1")

    # MR-A12 overwrite expression change does not change qualified old value.
    a12_100 = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n"
    a12_500 = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 500}\nselect {old = q.amount, current = amount}\n"
    sql("R4-MR-A12-OVERWRITE-100", a12_100, _R4_S1_2, ["old", "current"], [(12, 100), (5, 100)], label="S1")
    sql("R4-MR-A12-OVERWRITE-500", a12_500, _R4_S1_2, ["old", "current"], [(12, 500), (5, 500)], label="S1")
    results.append(_r4_lineage_check(compiler, "R4-MR-A12-LINEAGE-OLD-CURRENT", sec, a12_100, _R4_S1_2, {"old": {"t.amount"}, "current": set()}))

    # MR-A13 narrowing is irreversible.
    results.append(_r4_error_check(compiler, "R4-MR-A13-NARROW-ID-OLD-NOT-REVIVED", sec, "from t\nselect {id}\nderive {amount = 100}\nselect {t.amount}\n", _R4_S1_2, "undefined_ident"))
    results.append(_r4_error_check(compiler, "R4-MR-A13-EXCLUDE-OLD-NOT-REVIVED", sec, "from t\nselect !{amount}\nderive {amount = 100}\nselect {t.amount}\n", _R4_S1_2, "undefined_ident"))
    sql("R4-MR-A13-RECREATED-NAME-UNQUALIFIED", "from t\nselect {id}\nderive {amount = 100}\nselect {id, amount}\n", _R4_S1_2, ["id", "amount"], [(1, 100), (2, 100)], label="S1")

    # MR-A14 multi-instance isolation.
    a14_base = "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\nselect {aid = a.id, aamt = a.amount, bid = b.id, bamt = b.amount}\n"
    a14_one = "let q = (from t)\nlet a = (\nfrom q\nderive {amount = 100}\n)\nlet b = (\nfrom q\n)\nfrom a\njoin b (a.id == b.id)\nselect {aid = a.id, aamt = a.amount, bid = b.id, bamt = b.amount}\n"
    sql("R4-MR-A14-UNMODIFIED-INSTANCES", a14_base, _R4_S3_2, ["aid", "aamt", "bid", "bamt"], [(1, 9, 1, 9), (2, 2, 2, 2)], label="S3")
    sql("R4-MR-A14-ONE-SIDE-OVERWRITE", a14_one, _R4_S3_2, ["aid", "aamt", "bid", "bamt"], [(1, 100, 1, 9), (2, 100, 2, 2)], label="S3")

    # MR-A15 exported computed value changes with inner expression.
    a15_3 = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n"
    a15_7 = "let q = (\nfrom t\nderive {amount = amount + 7}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n"
    sql("R4-MR-A15-INNER-PLUS3", a15_3, _R4_S1_2, ["old", "current"], [(12, 100), (5, 100)], label="S1")
    sql("R4-MR-A15-INNER-PLUS7", a15_7, _R4_S1_2, ["old", "current"], [(16, 100), (9, 100)], label="S1")
    results.append(_r4_lineage_check(compiler, "R4-MR-A15-LINEAGE-PLUS7", sec, a15_7, _R4_S1_2, {"old": {"t.amount"}, "current": set()}))

    # MR-A16 multi-stage boundary and no old-entry leakage.
    a16_join = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount + 1}\n"
        "derive {amount = amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
    )
    sql("R4-MR-A16-MULTI-STAGE-JOIN", a16_join, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 21), (100, 20, 7)], label="S3")
    a16_tlet = (
        "let q = (\nfrom t\nderive {amount = amount + 1}\nderive {amount = amount * 2}\n)\n"
        "from q\nderive {amount = 100, b = amount + 1}\nselect {amount, b}\n"
    )
    sql("R4-MR-A16-MULTI-STAGE-LET", a16_tlet, _R4_S1_2, ["amount", "b"], [(100, 21), (100, 7)], label="S1")
    a16_select_sort = (
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount + 1}\nderive {amount = amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {*}\nsort p\nselect {amount, p, b}\n"
    )
    sql("R4-MR-A16-SELECT-SORT-AFTER-STAGES", a16_select_sort, _R4_S3_2, ["amount", "p", "b"], [(100, 20, 7), (100, 90, 21)], label="S3")
    return results


def _r4_multientry_query_source(kind: str) -> tuple[str, SchemaTables | None, Sequence[str], Sequence[Sequence[Any]]]:
    if kind == "B01S3":
        src = (
            "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
            "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
        )
        return src, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)]
    if kind == "B01S1":
        src = (
            "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
            "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
        )
        return src, _R4_S1_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)]
    if kind == "B01STAR":
        src = (
            "from t\njoin u (t.id == u.k)\nselect {*}\nderive {amount = t.amount * 2}\n"
            "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n"
        )
        return src, _R4_S3_2, ["amount", "p", "b"], [(100, 90, 19), (100, 20, 5)]
    if kind == "L02S1":
        src = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {q.*}\n"
        return src, _R4_S1_2, ["id", "amount"], [(1, 12), (2, 5)]
    if kind == "L02S3":
        src = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {q.*}\n"
        return src, _R4_S3_2, ["id", "amount"], [(1, 12), (2, 5)]
    if kind == "L03S1":
        src = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n"
        return src, _R4_S1_2, ["old", "current"], [(12, 100), (5, 100)]
    if kind == "L03S3":
        src = "let q = (\nfrom t\nderive {amount = amount + 3}\n)\nfrom q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n"
        return src, _R4_S3_2, ["old", "current"], [(12, 100), (5, 100)]
    raise ValueError(kind)


R4_ME_SUCCESS_CASES = ("B01S3", "B01S1", "B01STAR", "L02S1", "L02S3", "L03S1", "L03S3")
R4_ME_ERROR_CASES = ("P05", "P12", "Q02", "L10")
R4_ME_ENTRIES = ("COMPILE", "RESOLVE", "LINEAGE", "LINEAGE-DETAILED", "PLAN")

_R4_ME_ERROR_SPECS = {
    "P05": (
        "from t\nselect !{amount}\nderive {amount = 100}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
    ),
    "P12": (
        "from t\nselect {*, amount = 100}\nselect {t.amount}\n",
        _R4_S1_2,
        "undefined_ident",
    ),
    "Q02": (
        "let q = (\nfrom t\njoin u (t.id == u.k)\n)\nfrom q\nselect {q.amount}\n",
        _R4_S3_2,
        "ambiguous_column",
    ),
    "L10": (
        "let q = (\nfrom t\nselect !{amount}\n)\nfrom q\nderive {amount = 100}\nselect {q.amount}\n",
        _R4_S1_2,
        "undefined_ident",
    ),
}


def _r4_multientry_success_check(
    bin_path: Path,
    case_kind: str,
    entry: str,
) -> CheckResult:
    section = "r4-multientry"
    source, schema, expected_names, expected_rows = _r4_multientry_query_source(case_kind)
    schema_json = to_schema_json(schema) if schema is not None else None
    cid = f"R4-ME-{case_kind}-{entry}"
    notes = {
        "prql": source,
        "schema": _r4_schema_label(schema),
        "dataset": "D2",
        "real_db": True,
        "entry": entry,
        "query_kind": case_kind,
    }
    if entry == "COMPILE":
        args = ["compile", "--target", "sql.sqlite", "--no-signature"]
        if schema_json is not None:
            args.extend(["--schema-json", schema_json])
        rc, out, err = run_cli(bin_path, args, source)
        if rc != 0:
            return CheckResult(cid, section, False, f"compile rc={rc}: {err.strip()[:220]}", expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]}, observed={"rc": rc, "stderr": err[:320]}, notes=notes)
        try:
            names, rows = _r4_execute_compiled_sql(out, "D2")
        except sqlite3.Error as exc:
            return CheckResult(cid, section, False, f"compile SQL execution failed: {exc}", out, observed={"sqlite_error": str(exc)}, notes=notes)
        ok, detail = _r4_relation_compare(expected_names, expected_rows, names, rows)
        return CheckResult(cid, section, ok, detail, out, expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]}, observed={"columns": names, "rows": [list(r) for r in rows]}, notes=notes)
    if entry == "RESOLVE":
        args = ["resolve", "--json", "--error-format", "json"]
        if schema_json is not None:
            args.extend(["--schema-json", schema_json])
        rc, out, err = run_cli(bin_path, args, source)
        if rc != 0:
            return CheckResult(cid, section, False, f"resolve rc={rc}: {err.strip()[:220]}", observed={"rc": rc, "stderr": err[:320]}, notes=notes)
        try:
            doc = json.loads(out)
        except json.JSONDecodeError as exc:
            return CheckResult(cid, section, False, f"resolve JSON parse error: {exc}", observed={"stdout": out[:300]}, notes=notes)
        if case_kind.startswith("B01"):
            ok, detail = _r4_rq_validate_b01(doc)
        elif case_kind.startswith("L02"):
            ok, detail = _r4_rq_validate_l02(doc)
        else:
            ok, detail = _r4_rq_validate_l03(doc)
        return CheckResult(cid, section, ok, detail, observed={"kind": doc.get("kind") if isinstance(doc, dict) else None}, notes=notes)
    if entry in ("LINEAGE", "LINEAGE-DETAILED"):
        args = ["lineage", "--json", "--error-format", "json"] if entry == "LINEAGE" else ["lineage", "--detailed", "--json", "--error-format", "json"]
        if schema_json is not None:
            args.extend(["--schema-json", schema_json])
        rc, out, err = run_cli(bin_path, args, source)
        if rc != 0:
            return CheckResult(cid, section, False, f"lineage rc={rc}: {err.strip()[:220]}", observed={"rc": rc, "stderr": err[:320]}, notes=notes)
        try:
            outer = json.loads(out)
        except json.JSONDecodeError as exc:
            return CheckResult(cid, section, False, f"lineage JSON parse error: {exc}", observed={"stdout": out[:300]}, notes=notes)
        if entry == "LINEAGE-DETAILED":
            if not isinstance(outer, dict) or outer.get("kind") != "detailed_lineage" or not isinstance(outer.get("lineage"), dict):
                return CheckResult(cid, section, False, "detailed lineage wrapper missing detailed_lineage.kind/lineage", observed={"keys": list(outer.keys()) if isinstance(outer, dict) else None}, notes=notes)
            doc = outer["lineage"]
        else:
            doc = outer
        if case_kind.startswith("B01"):
            expected = {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}
            preds = {"t.id", "u.k"}
        elif case_kind.startswith("L02"):
            expected = {"id": {"t.id"}, "amount": {"t.amount"}}
            preds = None
        else:
            expected = {"old": {"t.amount"}, "current": set()}
            preds = None
        ok, detail = _r4_lineage_validate(doc, expected, expected_predicates=preds)
        return CheckResult(cid, section, ok, detail, expected={k: sorted(v) for k, v in expected.items()}, observed={"columns": [c.get("name") for c in (doc.get("columns") or [])] if isinstance(doc, dict) else None}, notes=notes)
    if entry == "PLAN":
        args = ["plan", "--target", "sql.sqlite", "--json", "--error-format", "json"]
        if schema_json is not None:
            args.extend(["--schema-json", schema_json])
        rc, out, err = run_cli(bin_path, args, source)
        if rc != 0:
            return CheckResult(cid, section, False, f"plan rc={rc}: {err.strip()[:220]}", observed={"rc": rc, "stderr": err[:320]}, notes=notes)
        try:
            doc = json.loads(out)
        except json.JSONDecodeError as exc:
            return CheckResult(cid, section, False, f"plan JSON parse error: {exc}", observed={"stdout": out[:300]}, notes=notes)
        if not isinstance(doc, dict):
            return CheckResult(cid, section, False, "plan JSON root not object", notes=notes)
        full_sql = doc.get("full_sql")
        main_sql = doc.get("main_sql")
        sql_to_run = full_sql if isinstance(full_sql, str) and full_sql.strip() else main_sql
        if not isinstance(sql_to_run, str) or not sql_to_run.strip():
            return CheckResult(cid, section, False, "plan missing full_sql/main_sql", observed={"keys": list(doc.keys())}, notes=notes)
        if not isinstance(doc.get("ctes"), list):
            return CheckResult(cid, section, False, "plan missing ctes array", observed={"keys": list(doc.keys())}, notes=notes)
        try:
            names, rows = _r4_execute_compiled_sql(sql_to_run, "D2")
        except sqlite3.Error as exc:
            return CheckResult(cid, section, False, f"plan SQL execution failed: {exc}", sql_to_run, observed={"sqlite_error": str(exc)}, notes=notes)
        ok, detail = _r4_relation_compare(expected_names, expected_rows, names, rows)
        return CheckResult(cid, section, ok, detail, sql_to_run, expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]}, observed={"columns": names, "rows": [list(r) for r in rows], "cte_count": len(doc.get("ctes") or [])}, notes=notes)
    return CheckResult(cid, section, False, f"unknown entry {entry}", notes=notes)


def _r4_multientry_error_check(
    bin_path: Path,
    case_kind: str,
    entry: str,
) -> CheckResult:
    section = "r4-multientry"
    source, schema, expected_code = _R4_ME_ERROR_SPECS[case_kind]
    schema_json = to_schema_json(schema) if schema is not None else None
    cid = f"R4-ME-ERR-{case_kind}-{entry}"
    notes = {
        "prql": source,
        "schema": _r4_schema_label(schema),
        "dataset": "D2",
        "real_db": False,
        "cli_diagnostic": True,
        "entry": entry,
        "expected_category": f"error[{expected_code}]",
    }
    args_map = {
        "COMPILE": ["compile", "--target", "sql.sqlite", "--no-signature", "--error-format", "json"],
        "RESOLVE": ["resolve", "--json", "--error-format", "json"],
        "LINEAGE": ["lineage", "--json", "--error-format", "json"],
        "LINEAGE-DETAILED": ["lineage", "--detailed", "--json", "--error-format", "json"],
        "PLAN": ["plan", "--target", "sql.sqlite", "--json", "--error-format", "json"],
    }
    args = list(args_map[entry])
    if schema_json is not None:
        args.extend(["--schema-json", schema_json])
    rc, out, err = run_cli(bin_path, args, source)
    problems: list[str] = []
    code = None
    if rc != 1:
        problems.append(f"rc={rc} expected 1")
    if out.strip():
        problems.append(f"unexpected stdout on error: {out[:100]!r}")
    first = err.strip().splitlines()[0] if err.strip() else ""
    doc = None
    try:
        doc = json.loads(first)
    except json.JSONDecodeError as exc:
        problems.append(f"stderr first line not JSON error: {exc}: {first[:120]}")
    if isinstance(doc, dict):
        code = doc.get("code")
        if code != expected_code:
            problems.append(f"error code {code!r} expected {expected_code!r}")
        if not isinstance(doc.get("span"), dict):
            problems.append("missing span object")
    elif doc is not None:
        problems.append("error JSON not object")
    return CheckResult(
        cid,
        section,
        not problems,
        "; ".join(problems),
        expected={"error_code": expected_code, "rc": 1},
        observed={"rc": rc, "code": code, "stderr": err[:320]},
        notes=notes,
    )


def run_round4_multientry_suite(bin_path: Path) -> list[CheckResult]:
    results: list[CheckResult] = []
    for case_kind in R4_ME_SUCCESS_CASES:
        for entry in R4_ME_ENTRIES:
            results.append(_r4_multientry_success_check(bin_path, case_kind, entry))
    for case_kind in R4_ME_ERROR_CASES:
        for entry in R4_ME_ENTRIES:
            results.append(_r4_multientry_error_check(bin_path, case_kind, entry))
    return results


def _r4_selfproof_relation(
    cid: str,
    label: str,
    expected_names: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    observed_names: Sequence[str],
    observed_rows: Sequence[Sequence[Any]],
    negative_names: Sequence[str],
    negative_rows: Sequence[Sequence[Any]],
) -> CheckResult:
    pos_ok, pos_detail = _r4_relation_compare(
        expected_names, expected_rows, observed_names, observed_rows
    )
    neg_ok, neg_detail = _r4_relation_compare(
        expected_names, expected_rows, negative_names, negative_rows
    )
    passed = pos_ok and (not neg_ok)
    detail = ""
    if not pos_ok:
        detail = f"positive control rejected: {pos_detail}"
    elif neg_ok:
        detail = f"negative injection unexpectedly accepted: {label}"
    return CheckResult(
        cid,
        "r4-selfproof",
        passed,
        detail,
        expected={"columns": list(expected_names), "rows": [list(r) for r in expected_rows]},
        observed={
            "positive_ok": pos_ok,
            "positive_detail": pos_detail,
            "negative_rejected": not neg_ok,
            "negative_detail": neg_detail,
        },
        notes={
            "real_db": False,
            "simulated_injection": True,
            "positive_control": pos_ok,
            "negative_rejected": not neg_ok,
            "injection_label": label,
        },
    )


def _r4_make_lineage_doc(mapping: dict[str, list[str]], duplicate: str | None = None, *, missing_cols: bool = False, extra_entry: tuple[str, str] | None = None) -> dict[str, Any]:
    cols: list[dict[str, Any]] = []
    for idx, (name, sources) in enumerate(mapping.items()):
        entry = {
            "name": name,
            "sources": [{"kind": "extern_table", "qualified_name": q} for q in sources],
        }
        cols.append(entry)
        if duplicate == name:
            cols.append(
                {
                    "name": name,
                    "sources": [{"kind": "extern_table", "qualified_name": q} for q in sources],
                }
            )
    if extra_entry is not None:
        cols.append({"name": extra_entry[0], "sources": [{"kind": "extern_table", "qualified_name": extra_entry[1]}]})
    doc: dict[str, Any] = {"kind": "query_lineage", "columns": [] if missing_cols else cols}
    return doc


def _r4_make_b01_rq_doc(b_ref: int = 3) -> dict[str, Any]:
    cols = [
        {"id": 0, "name": "id", "origin": {"kind": "table_column", "table_id": 0, "column": "id"}},
        {"id": 1, "name": "amount", "origin": {"kind": "table_column", "table_id": 0, "column": "amount"}},
        {"id": 2, "name": "amount", "origin": {"kind": "table_column", "table_id": 1, "column": "amount"}},
        {
            "id": 3,
            "name": "amount",
            "origin": {
                "kind": "computed",
                "expr": {
                    "kind": "binary",
                    "op": "*",
                    "left": {"kind": "column_ref", "id": 1},
                    "right": {"kind": "literal", "value": 2},
                },
            },
        },
        {"id": 4, "name": "p", "origin": {"kind": "computed", "expr": {"kind": "column_ref", "id": 2}}},
        {"id": 5, "name": "amount", "origin": {"kind": "computed", "expr": {"kind": "literal", "value": 100}}},
        {
            "id": 6,
            "name": "b",
            "origin": {
                "kind": "computed",
                "expr": {
                    "kind": "binary",
                    "op": "+",
                    "left": {"kind": "column_ref", "id": b_ref},
                    "right": {"kind": "literal", "value": 1},
                },
            },
        },
    ]
    return {
        "kind": "query",
        "tables": [
            {"id": 0, "name": "t", "relation": {"path": ["t"]}},
            {"id": 1, "name": "u", "relation": {"path": ["u"]}},
        ],
        "columns": cols,
        "relation": {
            "kind": "pipeline",
            "transforms": [{"kind": "select", "columns": [5, 4, 6]}],
        },
    }


def run_round4_checker_selfproof() -> list[CheckResult]:
    results: list[CheckResult] = []
    # FI-R4-01: correct B01 values mutated to R3 wrong values 91/21.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-01",
            "B01 values 19/5 vs wrong 91/21",
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5)],
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5)],
            ["amount", "p", "b"],
            [(100, 90, 91), (100, 20, 21)],
        )
    )
    # FI-R4-02: b.sources mutated to u.amount while numeric results stay correct.
    lin_expected = {"amount": set(), "p": {"u.amount"}, "b": {"t.amount"}}
    lin_good = _r4_make_lineage_doc({"amount": [], "p": ["u.amount"], "b": ["t.amount"]})
    lin_bad = _r4_make_lineage_doc({"amount": [], "p": ["u.amount"], "b": ["u.amount"]})
    pos_ok, pos_detail = _r4_lineage_validate(lin_good, lin_expected)
    neg_ok, neg_detail = _r4_lineage_validate(lin_bad, lin_expected)
    results.append(
        CheckResult(
            "R4-FI-R4-02",
            "r4-selfproof",
            pos_ok and not neg_ok,
            "" if (pos_ok and not neg_ok) else f"positive_ok={pos_ok} ({pos_detail}); negative_rejected={not neg_ok} ({neg_detail})",
            expected={k: sorted(v) for k, v in lin_expected.items()},
            observed={"positive_ok": pos_ok, "positive_detail": pos_detail, "negative_rejected": not neg_ok, "negative_detail": neg_detail},
            notes={"real_db": False, "simulated_injection": True, "positive_control": pos_ok, "negative_rejected": not neg_ok, "injection_label": "b.sources mutated to u.amount"},
        )
    )
    # FI-R4-03: delete a column / break shape.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-03",
            "deleted p column shape break",
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5)],
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5)],
            ["amount", "b"],
            [(100, 19), (100, 5)],
        )
    )
    # FI-R4-04: q.* only returning id.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-04",
            "q.* drops amount and leaves id only",
            ["id", "amount"],
            [(1, 12), (2, 5)],
            ["id", "amount"],
            [(1, 12), (2, 5)],
            ["id"],
            [(1,), (2,)],
        )
    )
    # FI-R4-05: q.amount computed exported value replaced by raw uncomputed t amount.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-05",
            "computed export value replaced by raw underlying amount",
            ["old", "current"],
            [(12, 100), (5, 100)],
            ["old", "current"],
            [(12, 100), (5, 100)],
            ["old", "current"],
            [(9, 100), (2, 100)],
        )
    )
    # FI-R4-06: qualified old value replaced by new constant.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-06",
            "qualified old value replaced by overwrite constant",
            ["old", "current"],
            [(12, 100), (5, 100)],
            ["old", "current"],
            [(12, 100), (5, 100)],
            ["old", "current"],
            [(100, 100), (100, 100)],
        )
    )
    # FI-R4-07: swapped q.* column order.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-07",
            "q.* column order swapped",
            ["id", "amount"],
            [(1, 12), (2, 5)],
            ["id", "amount"],
            [(1, 12), (2, 5)],
            ["amount", "id"],
            [(12, 1), (5, 2)],
        )
    )
    # FI-R4-08: one duplicate JOIN row deleted.
    results.append(
        _r4_selfproof_relation(
            "R4-FI-R4-08",
            "duplicate JOIN row deleted (multiset)",
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 95, 19), (100, 20, 5)],
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 95, 19), (100, 20, 5)],
            ["amount", "p", "b"],
            [(100, 90, 19), (100, 20, 5)],
        )
    )
    # FI-R4-09: expected ambiguous_column changed to other code or success.
    pos_ok, pos_detail = _r4_error_code_compare("ambiguous_column", 1, "error[ambiguous_column]: column amount is ambiguous")
    neg1_ok, neg1_detail = _r4_error_code_compare("ambiguous_column", 1, "error[undefined_ident]: undefined")
    neg2_ok, neg2_detail = _r4_error_code_compare("ambiguous_column", 0, "")
    results.append(
        CheckResult(
            "R4-FI-R4-09",
            "r4-selfproof",
            pos_ok and not neg1_ok and not neg2_ok,
            "" if (pos_ok and not neg1_ok and not neg2_ok) else f"pos={pos_ok}; wrong_code_rejected={not neg1_ok}; success_rejected={not neg2_ok}",
            expected="ambiguous_column diagnostic at rc=1",
            observed={"positive_ok": pos_ok, "wrong_code_rejected": not neg1_ok, "success_rejected": not neg2_ok},
            notes={"real_db": False, "simulated_injection": True, "positive_control": pos_ok, "negative_rejected": (not neg1_ok and not neg2_ok), "injection_label": "error code substitution/success"},
        )
    )
    # FI-R4-10: expected undefined_ident replaced by other code or success.
    pos_ok, pos_detail = _r4_error_code_compare("undefined_ident", 1, "error[undefined_ident]: missing t.amount")
    neg1_ok, neg1_detail = _r4_error_code_compare("undefined_ident", 1, "error[ambiguous_column]: ambiguous")
    neg2_ok, neg2_detail = _r4_error_code_compare("undefined_ident", 0, "")
    results.append(
        CheckResult(
            "R4-FI-R4-10",
            "r4-selfproof",
            pos_ok and not neg1_ok and not neg2_ok,
            "" if (pos_ok and not neg1_ok and not neg2_ok) else f"pos={pos_ok}; wrong_code_rejected={not neg1_ok}; success_rejected={not neg2_ok}",
            expected="undefined_ident diagnostic at rc=1",
            observed={"positive_ok": pos_ok, "wrong_code_rejected": not neg1_ok, "success_rejected": not neg2_ok},
            notes={"real_db": False, "simulated_injection": True, "positive_control": pos_ok, "negative_rejected": (not neg1_ok and not neg2_ok), "injection_label": "error code substitution/success"},
        )
    )
    # FI-R4-11: RQ binds another legal but wrong ColumnId.
    rq_good = _r4_make_b01_rq_doc(3)
    rq_bad_constant = _r4_make_b01_rq_doc(5)
    rq_bad_u = _r4_make_b01_rq_doc(2)
    pos_ok, pos_detail = _r4_rq_validate_b01(rq_good)
    neg1_ok, neg1_detail = _r4_rq_validate_b01(rq_bad_constant)
    neg2_ok, neg2_detail = _r4_rq_validate_b01(rq_bad_u)
    results.append(
        CheckResult(
            "R4-FI-R4-11",
            "r4-selfproof",
            pos_ok and not neg1_ok and not neg2_ok,
            "" if (pos_ok and not neg1_ok and not neg2_ok) else f"pos={pos_ok} ({pos_detail}); bad_const_rejected={not neg1_ok} ({neg1_detail}); bad_u_rejected={not neg2_ok} ({neg2_detail})",
            expected="b depends on stage-entry amount cid=3",
            observed={"positive_ok": pos_ok, "bad_const_rejected": not neg1_ok, "bad_u_rejected": not neg2_ok},
            notes={"real_db": False, "simulated_injection": True, "positive_control": pos_ok, "negative_rejected": (not neg1_ok and not neg2_ok), "injection_label": "RQ b ColumnId rebound to const/u amount"},
        )
    )
    # FI-R4-12: forged empty/missing/duplicate lineage or extra direct source.
    empty_doc = _r4_make_lineage_doc({}, missing_cols=True)
    missing_doc = _r4_make_lineage_doc({"amount": [], "p": ["u.amount"]})
    dup_doc = _r4_make_lineage_doc({"amount": [], "p": ["u.amount"], "b": ["t.amount"]}, duplicate="b")
    extra_doc = _r4_make_lineage_doc({"amount": [], "p": ["u.amount"], "b": ["t.amount", "u.amount"]})
    checks = [
        _r4_lineage_validate(lin_good, lin_expected),
        _r4_lineage_validate(empty_doc, lin_expected),
        _r4_lineage_validate(missing_doc, lin_expected),
        _r4_lineage_validate(dup_doc, lin_expected),
        _r4_lineage_validate(extra_doc, lin_expected),
    ]
    pos_ok = checks[0][0]
    negs = [not ok for ok, _ in checks[1:]]
    results.append(
        CheckResult(
            "R4-FI-R4-12",
            "r4-selfproof",
            pos_ok and all(negs),
            "" if (pos_ok and all(negs)) else f"pos={checks[0]}; negatives={[c for c in checks[1:]]}",
            expected="forged empty/missing/duplicate/extra lineage rejected",
            observed={"positive_ok": pos_ok, "negative_rejected": negs},
            notes={"real_db": False, "simulated_injection": True, "positive_control": pos_ok, "negative_rejected": all(negs), "injection_label": "empty/missing/duplicate/extra lineage"},
        )
    )
    return results


def _r4_selfproof_ids() -> set[str]:
    return {f"R4-FI-R4-{i:02d}" for i in range(1, 13)}


def run_round4_extra_probes(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    sec = "r4-extra-probes"

    def add(cid, src, schema, names, rows, db="D2", label=None):
        results.append(_r4_sql_check(compiler, cid, sec, src, schema, db, names, rows, schema_label=label))

    # Extra probe 01: original + prior computed + new overwrite + new alias in one stage.
    add(
        "R4-XP01-FOUR-VALUE-IDENTITIES",
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount + 2}\n"
        "derive {amount = 100, prev = amount, orig = t.amount, next = amount + 5}\n"
        "select {amount, prev, orig, next}\n",
        _R4_S3_2,
        ["amount", "prev", "orig", "next"],
        [(100, 11, 9, 16), (100, 4, 2, 9)],
        label="S3",
    )
    # Extra probe 02: no-schema open mixed with new alias chain and added SUCCESS alias.
    add(
        "R4-XP02-NO-SCHEMA-OPEN-MIXED-COMPUTED",
        "from t\njoin u (t.id == u.k)\nderive {own = t.amount * 2}\n"
        "derive {own = 100, other = own + 1, third = other + 2}\nselect {own, other, third}\n",
        None,
        ["own", "other", "third"],
        [(100, 19, 21), (100, 5, 7)],
        label="S0",
    )
    # Extra probe 03: multiple qualified read orders in one RHS group.
    add(
        "R4-XP03-QUALIFIED-READ-ORDER",
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1, q = t.amount}\n"
        "select {amount, p, b, q}\n",
        _R4_S3_2,
        ["amount", "p", "b", "q"],
        [(100, 90, 19, 9), (100, 20, 5, 2)],
        label="S3",
    )
    # Extra probe 04: LET already overwritten multiple times.
    add(
        "R4-XP04-LET-MULTI-OVERWRITE-EXPORT",
        "let q = (\nfrom t\nderive {amount = amount + 1}\nderive {amount = amount * 2}\n)\n"
        "from q\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(20, 100), (6, 100)],
        label="S1",
    )
    # Extra probe 05: transparent SELECT + LET + overwrite + qualified wildcard source.
    add(
        "R4-XP05-TRANSPARENT-LET-OVERWRITE-QUALIFIED",
        "let q = (\nfrom t\nselect {*}\nderive {amount = amount + 1}\n)\n"
        "from q\nselect {*}\nderive {amount = 100}\nselect {old = q.amount, current = amount}\n",
        _R4_S1_2,
        ["old", "current"],
        [(10, 100), (3, 100)],
        label="S1",
    )
    # Extra probe 06: LET then new JOIN then overwrite.
    add(
        "R4-XP06-LET-THEN-JOIN-OVERWRITE",
        "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\njoin u (id == u.k)\n"
        "derive {amount = 100}\nselect {amount, p = u.amount}\n",
        _R4_S3_2,
        ["amount", "p"],
        [(100, 90), (100, 20)],
        label="S3",
    )
    # Extra probe 07: LEFT unmatched with computed columns and NULL propagation.
    add(
        "R4-XP07-LEFT-UNMATCHED-COMPUTED-NULL",
        "from t\njoin side:left u (t.id == u.k)\nderive {amount = t.amount * 2}\n"
        "derive {amount = 100, p = u.amount + 1, b = amount + 1}\nselect {amount, p, b}\n",
        _R4_S3_2,
        ["amount", "p", "b"],
        [(100, 91, 19), (100, 21, 5), (100, None, 15)],
        db="D2LEFT",
        label="S3-LEFT",
    )
    # Extra probe 08: multi-instance + duplicate export names.
    add(
        "R4-XP08-MULTI-INSTANCE-DUP-EXPORT-NAMES",
        "let q = (\nfrom t\njoin u (t.id == u.k)\nselect {id = t.id, t.amount, u.amount}\n)\n"
        "from a = q\njoin b = q (a.id == b.id)\nselect {aid = a.id, b.*}\n",
        _R4_S3_2,
        ["aid", "id", "amount", "amount"],
        [(1, 1, 9, 90), (2, 2, 2, 20)],
        label="S3",
    )
    # Extra probe 09: delete then recreate same name.
    add(
        "R4-XP09-DELETE-THEN-RECREATE-SAME-NAME",
        "from t\nselect !{amount}\nderive {amount = 100}\nselect {id, amount, id2 = t.id}\n",
        _R4_S1_2,
        ["id", "amount", "id2"],
        [(1, 100, 1), (2, 100, 2)],
        label="S1",
    )
    # Extra probe 10: business helper name collides with anonymous slot naming.
    add(
        "R4-XP10-HELPER-NAME-COEXISTENCE",
        "from t\nderive {_expr_0 = amount + 1}\n"
        "derive {amount = 100, p = _expr_0 + 3, b = amount + 1}\n"
        "select {amount, p, b}\n",
        _R4_S1_2,
        ["amount", "p", "b"],
        [(100, 13, 10), (100, 6, 3)],
        label="S1",
    )
    # Extra probe 11: three-valued NULL stage transforms.
    add(
        "R4-XP11-NULL-THREE-VALUED-STAGE",
        "from t\njoin u (t.id == u.k)\nderive {amount = t.amount + 7}\n"
        "derive {amount = 100, p = u.amount, b = amount + 1}\nselect {amount, p, b}\n",
        _R4_S3_2,
        ["amount", "p", "b"],
        [(100, 100, 8), (100, -20, 3), (100, None, None), (100, 40, 15)],
        db="D3",
        label="S3-D3",
    )
    # Extra probe 12: quoted identifier and Unicode business column.
    uni_schema: SchemaTables = [(["t"], ["id", "金额"]), (["u"], ["k", "amount"])]
    uni_src = (
        "from t\njoin u (t.id == u.k)\nderive {gross = `金额` * 2}\n"
        "derive {gross = 100, p = u.amount, b = gross + 1}\nselect {gross, p, b}\n"
    )
    # Dedicated DDL for quoted/unicode probe via a temporary dataset entry.
    if "D2UNI" not in R4_DATASETS:
        R4_DATASETS["D2UNI"] = {
            "t_cols": ["id", "金额"],
            "t_rows": [(1, 9), (2, 2)],
            "u_cols": ["k", "amount"],
            "u_rows": [(1, 90), (2, 20)],
        }
    add(
        "R4-XP12-QUOTED-UNICODE-BUSINESS-COLUMN",
        uni_src,
        uni_schema,
        ["gross", "p", "b"],
        [(100, 90, 19), (100, 20, 5)],
        db="D2UNI",
        label="UNI",
    )
    return results


def run_round4_seeded_differential(compiler: SchemaCompiler) -> list[CheckResult]:
    import random

    results: list[CheckResult] = []
    sec = "r4-extra-probes"
    seed = 20261126
    rng = random.Random(seed)
    datasets = ("D2", "D3")
    ts = ("T01", "T02", "T03")
    cs = ("C01", "C02", "C03", "C04")
    sids = (("S1", _R4_S1_2), ("S3", _R4_S3_2))
    orgs = ("DIRECT", "STAR")
    combos: list[tuple[str, str, str, str, str]] = []
    attempts = 0
    while len(combos) < 8 and attempts < 200:
        attempts += 1
        combo = (
            rng.choice(datasets),
            rng.choice(ts),
            rng.choice(cs),
            rng.choice(sids)[0],
            rng.choice(orgs),
        )
        if combo not in combos:
            combos.append(combo)
    skipped: list[str] = []
    executed = 0
    for idx, (db_name, tcode, ccode, sid, org) in enumerate(combos):
        schema = _R4_S1_2 if sid == "S1" else _R4_S3_2
        try:
            check = _r4_core_case(compiler, db_name, tcode, ccode, schema, sid, org)
        except Exception as exc:
            skipped.append(f"combo{idx}: {type(exc).__name__}: {exc}")
            continue
        check.case_id = f"R4-SEED-{idx:02d}-{db_name}-{tcode}-{ccode}-{sid}-{org}"
        check.notes.update({"seed": seed, "seeded_differential": True, "generated": len(combos)})
        check.section = sec
        results.append(check)
        executed += 1
    results.append(
        CheckResult(
            "R4-SEED-SUMMARY",
            sec,
            executed == len(combos) and not skipped,
            f"seed={seed} generated={len(combos)} executed={executed} skipped={len(skipped)}",
            expected={"seed": seed, "generated": 8, "executed": 8, "skipped": 0},
            observed={"generated": len(combos), "executed": executed, "skipped": skipped, "attempts": attempts},
            notes={"real_db": False, "seeded_differential": True, "seed": seed, "generated": len(combos), "executed": executed, "skipped": skipped},
        )
    )
    return results


def run_round4_no_schema_compat_checks(compiler: SchemaCompiler) -> list[CheckResult]:
    results: list[CheckResult] = []
    sec = "r4-compat"
    open_mixed = (
        "from t\njoin u (t.id == u.k)\n"
        "derive {own = t.amount * 2}\n"
        "derive {own = 100, other = own + 1}\nselect {own, other}\n"
    )
    results.append(
        _r4_sql_check(
            compiler,
            "R4-COMPAT-NO-SCHEMA-OPEN-MIXED-EMPTY-CATALOG",
            sec,
            open_mixed,
            _R4_S5,
            "D2",
            ["own", "other"],
            [(100, 19), (100, 5)],
            schema_label="S5",
        )
    )
    results.append(
        _r4_sql_check(
            compiler,
            "R4-COMPAT-NO-SCHEMA-OPEN-MIXED-S0-REPLICA",
            sec,
            open_mixed,
            None,
            "D2",
            ["own", "other"],
            [(100, 19), (100, 5)],
            schema_label="S0",
        )
    )
    return results


def _r4_required_lifecycle_tokens() -> list[str]:
    return [f"L{i:02d}" for i in range(1, 19)] + [f"P{i:02d}" for i in range(1, 13)] + [f"Q{i:02d}" for i in range(1, 9)]


def _r4_required_mr_tokens() -> list[str]:
    return [f"MR-A{i:02d}" for i in range(1, 17)]


def _r4_required_multientry_ids() -> set[str]:
    ids: set[str] = set()
    for kind in R4_ME_SUCCESS_CASES:
        for entry in R4_ME_ENTRIES:
            ids.add(f"R4-ME-{kind}-{entry}")
    for kind in R4_ME_ERROR_CASES:
        for entry in R4_ME_ENTRIES:
            ids.add(f"R4-ME-ERR-{kind}-{entry}")
    return ids


def _r4_negative_test_ids() -> set[str]:
    ids = {f"R4-INTEGRITY-NEG-{i:02d}" for i in range(1, 10)}
    ids.add("R4-INTEGRITY-NEG-POSITIVE-CONTROL")
    return ids


def _r4_make_stats(results: Sequence[CheckResult], harness_errors: int = 0) -> dict[str, Any]:
    sections = Counter(r.section for r in results)
    passed = 0
    failed = 0
    unsupported = 0
    not_run = 0
    harness = harness_errors
    real_db_attempted = 0
    real_db_passed = 0
    selfproof_count = 0
    for r in results:
        status = (r.notes or {}).get("execution_status")
        if status == "unsupported":
            unsupported += 1
        elif status == "not_run":
            not_run += 1
        elif status == "harness_error":
            harness += 1
        elif r.passed:
            passed += 1
        else:
            failed += 1
        if (r.notes or {}).get("real_db") is True:
            real_db_attempted += 1
            if r.passed:
                real_db_passed += 1
        if r.section == "r4-selfproof":
            selfproof_count += 1
    core_results = [r for r in results if r.case_id.startswith("R4-CORE-")]
    return {
        "attempted": len(results),
        "passed": passed,
        "failed": failed,
        "unsupported": unsupported,
        "not_run": not_run,
        "harness_errors": harness,
        "sections": dict(sorted(sections.items())),
        "core_matrix": {
            "attempted": len(core_results),
            "passed": sum(1 for r in core_results if r.passed),
            "failed": sum(1 for r in core_results if not r.passed),
            "required": len(_r4_expected_core_ids()),
        },
        "real_db_sql_execution": {
            "attempted": real_db_attempted,
            "passed": real_db_passed,
            "failed": real_db_attempted - real_db_passed,
        },
        "selfproof_count": selfproof_count,
    }


def _r4_integrity_audit(
    results: Sequence[CheckResult],
    stats: dict[str, Any],
    *,
    require_integrity_results: bool = False,
) -> tuple[bool, list[str]]:
    issues: list[str] = []
    ids = [r.case_id for r in results]
    id_counts = Counter(ids)
    dups = sorted(k for k, v in id_counts.items() if v > 1)
    if dups:
        issues.append(f"duplicate case ids: {dups[:10]}")
    if stats.get("attempted") != len(results):
        issues.append(f"stats attempted={stats.get('attempted')} != results {len(results)}")
    if stats.get("passed", -1) + stats.get("failed", -1) + stats.get("unsupported", -1) + stats.get("not_run", -1) + stats.get("harness_errors", -1) != len(results):
        issues.append("stats accounting components do not sum to attempted")
    if stats.get("unsupported", 0) != 0:
        issues.append(f"unsupported count {stats.get('unsupported')} != 0")
    if stats.get("not_run", 0) != 0:
        issues.append(f"not_run count {stats.get('not_run')} != 0")
    if stats.get("harness_errors", 0) != 0:
        issues.append(f"harness_errors {stats.get('harness_errors')} != 0")
    sections = Counter(r.section for r in results)
    if dict(sorted(sections.items())) != stats.get("sections"):
        issues.append("stats sections mismatch actual result sections")
    for r in results:
        st = (r.notes or {}).get("execution_status")
        if st in ("unsupported", "not_run", "harness_error"):
            issues.append(f"result {r.case_id} has non-executed status {st}")
    core_ids = {r.case_id for r in results if r.case_id.startswith("R4-CORE-")}
    expected_core = _r4_expected_core_ids()
    if core_ids != expected_core:
        missing_core = sorted(expected_core - core_ids)
        extra_core = sorted(core_ids - expected_core)
        issues.append(f"core matrix ids mismatch: missing={len(missing_core)} {missing_core[:4]} extra={len(extra_core)} {extra_core[:4]}")
    core_results = [r for r in results if r.case_id.startswith("R4-CORE-")]
    if len(core_results) != 256:
        issues.append(f"core matrix results count {len(core_results)} != 256")
    core_datasets = {r.notes.get("dataset") for r in core_results}
    if core_datasets != {"D2", "D3"}:
        issues.append(f"core datasets coverage mismatch: {sorted(str(x) for x in core_datasets)}")
    core_ts = {r.notes.get("tcode") for r in core_results}
    if core_ts != {"T01", "T02", "T03", "T04"}:
        issues.append(f"core T coverage mismatch: {sorted(core_ts)}")
    core_cs = {r.notes.get("ccode") for r in core_results}
    if core_cs != {f"C{i:02d}" for i in range(1, 9)}:
        issues.append(f"core C coverage mismatch: {sorted(core_cs)}")
    core_sids = {r.notes.get("schema_id") for r in core_results}
    if core_sids != {"S1", "S3"}:
        issues.append(f"core schema coverage mismatch: {core_sids}")
    core_orgs = {r.notes.get("organization") for r in core_results}
    if core_orgs != {"DIRECT", "STAR"}:
        issues.append(f"core organization coverage mismatch: {core_orgs}")
    stage_results = [r for r in results if r.section == "r4-stage-authority"]
    stage_datasets = {r.notes.get("dataset") for r in stage_results}
    required_datasets = {"D0", "D1", "D2", "D3", "D2DUP", "D2LEFT", "EMPTY"}
    if not required_datasets.issubset(stage_datasets):
        issues.append(f"stage datasets missing: {sorted(required_datasets - stage_datasets)}")
    mandatory_explicit = {
        "R4-B01-ORIGINAL-S1",
        "R4-B01-SWAP-S1",
        "R4-B01-MIRROR-S3",
        "R4-B01-DUP-JOIN",
        "R4-B01-LEFT-UNMATCHED",
        "R4-B01-EMPTY-INPUT",
        "R4-COMPAT-NO-SCHEMA-OPEN-MIXED",
    }
    missing_explicit = sorted(cid for cid in mandatory_explicit if cid not in set(ids))
    if missing_explicit:
        issues.append(f"missing mandatory Blocking-01/compat ids: {missing_explicit}")
    for token in _r4_required_lifecycle_tokens():
        prefix = f"R4-{token}-"
        if not any(cid.startswith(prefix) for cid in ids):
            issues.append(f"missing mandatory lifecycle token case {token}")
    for token in _r4_required_mr_tokens():
        prefix = f"R4-{token}-"
        if not any(cid.startswith(prefix) for cid in ids):
            issues.append(f"missing mandatory metamorphic group {token}")
    missing_sp = sorted(cid for cid in _r4_selfproof_ids() if cid not in set(ids))
    if missing_sp:
        issues.append(f"missing selfproof checks: {missing_sp}")
    missing_me = sorted(cid for cid in _r4_required_multientry_ids() if cid not in set(ids))
    if missing_me:
        issues.append(f"missing mandatory multientry checks: {len(missing_me)} {missing_me[:4]}")
    if require_integrity_results:
        missing_neg = sorted(cid for cid in _r4_negative_test_ids() if not any(x.startswith(cid) for x in ids))
        if missing_neg:
            issues.append(f"missing integrity negative/positive checks: {missing_neg}")
    for r in results:
        if r.case_id == "R4-B01-EMPTY-INPUT" and r.passed:
            exp = r.expected if isinstance(r.expected, dict) else {}
            obs = r.observed if isinstance(r.observed, dict) else {}
            if list(exp.get("rows") or []) != [] or list(obs.get("rows") or []) != []:
                issues.append("empty-dataset case passed with non-empty expected/observed rows")
            if "rows" not in obs:
                issues.append("empty-dataset case observed payload missing rows")
    return (not issues, issues)


def run_round4_integrity_negative_tests(
    base_results: Sequence[CheckResult],
    base_stats: dict[str, Any],
) -> list[CheckResult]:
    import copy

    results: list[CheckResult] = []

    def recount(res: list[CheckResult], st: dict[str, Any]) -> None:
        fresh = _r4_make_stats(res, 0)
        st.clear()
        st.update(fresh)

    def mk(n: int, label: str, mutate: Callable[[list[CheckResult], dict[str, Any]], None]) -> None:
        res = copy.deepcopy(list(base_results))
        st = copy.deepcopy(base_stats)
        mutate(res, st)
        ok, issues = _r4_integrity_audit(res, st, require_integrity_results=False)
        detected = not ok
        results.append(
            CheckResult(
                f"R4-INTEGRITY-NEG-{n:02d}",
                "r4-integrity",
                detected,
                f"{label}: " + ("detected" if detected else "NOT detected")
                + (f" ({'; '.join(issues[:2])})" if issues else ""),
                expected="integrity audit must reject mutated suite",
                observed={"detected": detected, "issues": issues[:5]},
                notes={
                    "real_db": False,
                    "simulated_injection": True,
                    "mutation": label,
                    "detected": detected,
                },
            )
        )

    mk(1, "delete specified Blocking sample R4-B01-ORIGINAL-S1", lambda res, st: (res.__setitem__(slice(None), [r for r in res if r.case_id != "R4-B01-ORIGINAL-S1"]), recount(res, st)))
    mk(2, "delete required core matrix dimension T04", lambda res, st: (res.__setitem__(slice(None), [r for r in res if not (r.case_id.startswith("R4-CORE-") and "-T04-" in r.case_id)]), recount(res, st)))
    mk(3, "delete required MR group MR-A08", lambda res, st: (res.__setitem__(slice(None), [r for r in res if not r.case_id.startswith("R4-MR-A08-")]), recount(res, st)))
    mk(4, "duplicate case id", lambda res, st: (res.append(copy.deepcopy(res[0])), recount(res, st)))
    mk(5, "corrupt attempted statistic", lambda res, st: st.__setitem__("attempted", int(st.get("attempted", 0)) + 1))
    def m6(res, st):
        for r in res:
            if r.case_id == "R4-B01-ORIGINAL-S1":
                r.passed = False
                r.notes = dict(r.notes or {})
                r.notes["execution_status"] = "unsupported"
        recount(res, st)
    mk(6, "mark required case unsupported", m6)
    def m7(res, st):
        res[0].passed = False
        res[0].notes = dict(res[0].notes or {})
        res[0].notes["execution_status"] = "harness_error"
        recount(res, st)
    mk(7, "simulate harness error", m7)
    mk(8, "remove required positive selfproof check", lambda res, st: (res.__setitem__(slice(None), [r for r in res if r.case_id != "R4-FI-R4-01"]), recount(res, st)))
    def m9(res, st):
        for r in res:
            if r.case_id == "R4-B01-EMPTY-INPUT":
                r.passed = True
                r.observed = {"columns": ["amount", "p", "b"], "rows": [[1, 2, 3]]}
        recount(res, st)
    mk(9, "empty dataset passed hides non-empty rows", m9)
    # Positive control: unmutated base must pass the same audit.
    pos_res = copy.deepcopy(list(base_results))
    pos_st = copy.deepcopy(base_stats)
    ok, issues = _r4_integrity_audit(pos_res, pos_st, require_integrity_results=False)
    results.append(
        CheckResult(
            "R4-INTEGRITY-NEG-POSITIVE-CONTROL",
            "r4-integrity",
            ok,
            "" if ok else "; ".join(issues[:5]),
            expected="unmutated base suite audit passes",
            observed={"ok": ok, "issues": issues[:5]},
            notes={"real_db": False, "simulated_injection": True, "positive_control": True},
        )
    )
    return results


def run_round4_all(
    compiler: SchemaCompiler,
    bin_path: Path,
) -> tuple[list[CheckResult], dict[str, Any]]:
    all_results: list[CheckResult] = []
    harness_errors = 0
    suites: list[tuple[str, str, Callable[[], list[CheckResult]]]] = [
        ("stage-authority", "r4-stage-authority", lambda: run_round4_stage_authority_suite(compiler)),
        ("qualified-lifecycle", "r4-qualified-lifecycle", lambda: run_round4_qualified_lifecycle_suite(compiler)),
        ("metamorphic", "r4-metamorphic", lambda: run_round4_metamorphic_suite(compiler)),
        ("multientry", "r4-multientry", lambda: run_round4_multientry_suite(bin_path)),
        ("selfproof", "r4-selfproof", lambda: run_round4_checker_selfproof()),
        ("extra-probes", "r4-extra-probes", lambda: run_round4_extra_probes(compiler) + run_round4_seeded_differential(compiler)),
        ("no-schema-compat", "r4-compat", lambda: run_round4_no_schema_compat_checks(compiler)),
    ]
    for key, sec, fn in suites:
        try:
            res = fn()
            all_results.extend(res)
        except Exception as exc:
            harness_errors += 1
            all_results.append(
                CheckResult(
                    f"R4-{key.upper()}-HARNESS-ERROR",
                    f"r4-{key}",
                    False,
                    f"suite {key} harness error: {type(exc).__name__}: {exc}",
                    notes={"real_db": False, "execution_status": "harness_error"},
                )
            )
    base_stats = _r4_make_stats(all_results, harness_errors)
    try:
        neg_results = run_round4_integrity_negative_tests(all_results, base_stats)
    except Exception as exc:
        harness_errors += 1
        neg_results = [
            CheckResult(
                "R4-INTEGRITY-HARNESS-ERROR",
                "r4-integrity",
                False,
                f"integrity negative tests harness error: {type(exc).__name__}: {exc}",
                notes={"real_db": False, "execution_status": "harness_error"},
            )
        ]
    all_results.extend(neg_results)
    stats_pre_final = _r4_make_stats(all_results, harness_errors)
    audit_ok, audit_issues = _r4_integrity_audit(
        all_results, stats_pre_final, require_integrity_results=True
    )
    all_results.append(
        CheckResult(
            "R4-INTEGRITY-FINAL-AUDIT",
            "r4-integrity",
            audit_ok,
            "; ".join(audit_issues[:8]),
            expected="unique ids, mandatory coverage, accounting, executed statuses",
            observed={"ok": audit_ok, "issues": audit_issues[:8]},
            notes={"real_db": False, "integrity_audit": True},
        )
    )
    stats = _r4_make_stats(all_results, harness_errors)
    stats["mandatory_core_case_count"] = len(_r4_expected_core_ids())
    stats["mandatory_lifecycle_tokens"] = len(_r4_required_lifecycle_tokens())
    stats["mandatory_metamorphic_groups"] = len(_r4_required_mr_tokens())
    stats["mandatory_selfproof_ids"] = len(_r4_selfproof_ids())
    stats["mandatory_multientry_ids"] = len(_r4_required_multientry_ids())
    stats["integrity_ok"] = audit_ok
    stats["mandatory_case_count"] = (
        len(_r4_expected_core_ids())
        + len(_r4_required_lifecycle_tokens())
        + len(_r4_required_mr_tokens())
        + len(_r4_selfproof_ids())
        + len(_r4_required_multientry_ids())
        + len(_r4_negative_test_ids())
    )
    return all_results, stats


def _run_round5a_r2_suite(
    compiler: Any, bin_path: Path
) -> tuple[list[Any], dict[str, Any], list[dict[str, Any]], bool]:
    try:
        results = r5a_r2_suite.run_round5a_r2_all(compiler, str(bin_path))
        stats = r5a_r2_suite.summarize_round5a_r2(results)
    except Exception as exc:
        harness = r5a_r2_suite.R5Result(
            "R5A2-MAIN-HARNESS-ERROR", "r5a2-harness", False,
            f"round5a-r2 suite raised {type(exc).__name__}: {exc}",
            notes={"real_db": False, "execution_status": "harness_error"},
        )
        results = [harness]
        stats = {
            "attempted": 1,
            "passed": 0,
            "failed": 1,
            "unsupported": 0,
            "not_run": 0,
            "harness_errors": ["R5A2-MAIN-HARNESS-ERROR"],
            "failed_cases": [{
                "case_id": "R5A2-MAIN-HARNESS-ERROR",
                "section": "r5a2-harness",
                "detail": harness.detail,
            }],
            "sections": {
                "r5a2-harness": {
                    "total": 1, "passed": 0, "failed": 1,
                    "failed_case_ids": ["R5A2-MAIN-HARNESS-ERROR"],
                },
            },
            "integrity_ok": False,
            "counts_ok": False,
            "ok": False,
            "total_including_characterization": 1,
            "characterization_5b": {
                "included_in_main_stats": False,
                "total_query_cases": 0,
                "status_counts": {},
                "queries": {},
                "not_counted_note": "characterization not run due to harness error",
            },
        }
    main_results = [r for r in results if r.section != "r5b-characterization"]
    failures = [r.to_json() for r in main_results if not r.passed]
    ok = (
        not failures
        and not stats.get("harness_errors")
        and bool(stats.get("integrity_ok"))
        and bool(stats.get("counts_ok"))
        and bool(stats.get("ok"))
    )
    return results, stats, failures, ok


def _compute_round5a_r3_overall(component_ok: dict[str, bool]) -> dict[str, Any]:
    """Shared top-level overall aggregation used by default, --round5a-r3-only and probe mode.

    Computes ``all_ok`` strictly from all component flags and ``exit_code`` from
    ``all_ok`` (0 on pass, 1 on failure).  Never bypassed by callers.
    """
    overall = {k: bool(v) for k, v in component_ok.items()}
    all_ok = all(overall.values()) and len(overall) > 0
    overall["all_ok"] = all_ok
    overall["exit_code"] = 0 if all_ok else 1
    return overall


_R5B_PROTECTED_5A_REPORTS = (
    "_build/batch1b-r5a-r2-schema-report.json",
    "_build/batch1b-r5a-r2-r2-only-report.json",
    "_build/batch1b-r5a-r3-schema-report.json",
    "_build/batch1b-r5a-r3-only-report.json",
    "_build/batch1b-r5a-r3-injection-report.json",
    "_build/batch1b-r5a-r3-historical-cli-report.json",
    "_build/batch1b-r5a-r3-case-replay-report.json",
)


_R5B_R1_PROTECTED_REPORTS = (
    "_build/batch1b-r5b-only-report.json",
    "_build/batch1b-r5b-injection-report.json",
    "_build/batch1b-r5b-schema-report.json",
    "_build/batch1b-r5b-schema-report-r5b-injection-report.json",
    "_build/batch1b-r5b-schema-report-r3-injection-report.json",
    "_build/batch1b-r5b-schema-report-r3-historical-cli-report.json",
    "_build/batch1b-r5b-historical-report.json",
    "_build/batch1b-r5b-historical-report-injection-report.json",
    "_build/batch1b-r5b-b1a-baseline-report.json",
    "_build/batch1b-r5b-b1a-strict-report.json",
)


_R5B_R2_PROTECTED_REPORTS = (
    "_build/batch1b-r5b-r2-only-report.json",
    "_build/batch1b-r5b-r2-only-report-injection-report.json",
    "_build/batch1b-r5b-r2-historical-report.json",
    "_build/batch1b-r5b-r2-historical-report-injection-report.json",
    "_build/batch1b-r5b-r2-schema-report.json",
    "_build/batch1b-r5b-r2-schema-report-r5b-injection-report.json",
    "_build/batch1b-r5b-r2-schema-report-r3-injection-report.json",
    "_build/batch1b-r5b-r2-schema-report-r3-historical-cli-report.json",
    "_build/batch1b-r5b-r2-b1a-baseline-report.json",
    "_build/batch1b-r5b-r2-b1a-strict-report.json",
)


def _protected_report_role(report_path: Path) -> str | None:
    """Return the protection category of ``report_path`` or None if writable."""
    resolved = report_path.resolve()
    if any(resolved == (REPO_ROOT / rel).resolve() for rel in r5a_r3_suite.PROTECTED_R2_REPORTS):
        return "frozen R2"
    if any(resolved == (REPO_ROOT / rel).resolve() for rel in _R5B_PROTECTED_5A_REPORTS):
        return "5A"
    if any(
        resolved == (REPO_ROOT / rel).resolve()
        for rel in _R5B_R1_PROTECTED_REPORTS + _R5B_R2_PROTECTED_REPORTS
    ):
        return "historical R5B"
    return None


def _refuse_r5b_forbidden_report(report_path: Path) -> bool:
    """Refuse overwriting frozen 5A or historical Round-5B reports from 5B entry points."""
    return _protected_report_role(report_path) in ("5A", "historical R5B")


def _protected_report_message(report_path: Path, role: str | None = None) -> str:
    role = role if role is not None else _protected_report_role(report_path)
    if role == "5A":
        return f"protected 5A report {report_path}"
    if role == "historical R5B":
        return (
            f"protected historical R5B report {report_path} "
            "(Round 5B historical report, not a 5A report)"
        )
    if role == "frozen R2":
        return f"protected frozen R2 report {report_path}"
    return f"protected report {report_path}"


def _plan_round5b_report_targets(report_arg: str | Path | None) -> dict[str, Any]:
    """Plan ``--round5b-only`` report writes without touching the filesystem.

    - No ``--report``: returns None targets (no JSON, no injection side report).
    - Explicit ``--report``: validates BOTH the main report path and its derived
      injection side report path against every frozen protection list before any
      write is attempted, and returns an explicit error naming the protected
      category (5A vs historical R5B vs frozen R2 vs side report).
    """
    if report_arg is None or str(report_arg).strip() == "":
        return {
            "mode": "no-report",
            "main_path": None,
            "side_path": None,
            "side_exists_in_protection": False,
            "error": None,
            "write": False,
        }
    main_path = Path(report_arg)
    side_path = main_path.parent / f"{main_path.stem}-injection-report.json"
    main_role = _protected_report_role(main_path)
    if main_role is not None:
        return {
            "mode": "report",
            "main_path": str(main_path),
            "side_path": str(side_path),
            "side_exists_in_protection": _protected_report_role(side_path) is not None,
            "error": (
                "refusing to overwrite " + _protected_report_message(main_path, main_role)
                + " (main report)"
            ),
            "write": False,
        }
    side_role = _protected_report_role(side_path)
    if side_role is not None:
        return {
            "mode": "report",
            "main_path": str(main_path),
            "side_path": str(side_path),
            "side_exists_in_protection": True,
            "error": (
                "refusing to overwrite " + _protected_report_message(side_path, side_role)
                + " (derived injection side report; refusing whole report group before any write)"
            ),
            "write": False,
        }
    return {
        "mode": "report",
        "main_path": str(main_path),
        "side_path": str(side_path),
        "side_exists_in_protection": False,
        "error": None,
        "write": True,
    }


def _run_round5b_suite(
    compiler: Any, bin_path: Path
) -> tuple[list[Any], dict[str, Any], list[dict[str, Any]], bool]:
    try:
        results = r5b_suite.run_round5b_all(str(bin_path), compiler)
        stats = r5b_suite.summarize_round5b(results)
    except Exception as exc:
        harness = r5b_suite.R5BResult(
            "R5B-MAIN-HARNESS-ERROR", "original_14", "RI-06", False,
            f"round5b suite raised {type(exc).__name__}: {exc}",
            {"harness_ok": False}, {}, {"harness_error": True},
        )
        results = [harness]
        stats = {
            "attempted": 1, "passed": 0, "failed": 1,
            "sections": {}, "failed_cases": [harness.to_json()],
            "integrity_ok": False, "counts_ok": False,
            "ok": False, "all_ok": False, "exit_code": 1,
            "harness_error": f"{type(exc).__name__}: {exc}",
        }
    failures = [r.to_json() for r in results if not r.passed]
    ok = bool(
        not failures
        and bool(stats.get("integrity_ok"))
        and bool(stats.get("counts_ok"))
        and bool(stats.get("ok"))
    )
    return results, stats, failures, ok


def _emit_round5b_stdout(
    stats: dict[str, Any], failures: list[dict[str, Any]], ok: bool
) -> None:
    print("Batch 1B Round 5B formal semantic acceptance suite")
    for sec, rec in sorted((stats.get("sections") or {}).items()):
        if isinstance(rec, dict) and "total" in rec:
            print(
                f"  {sec}: {rec.get('passed')}/{rec.get('total')} "
                f"(expected {rec.get('expected_total', rec.get('total'))})"
            )
    print(
        f"  5B formal cases: {stats.get('passed')}/{stats.get('attempted')} "
        f"(counts_ok={stats.get('counts_ok')} integrity_ok={stats.get('integrity_ok')} ok={stats.get('ok')})"
    )
    ob = (stats.get("by_ri_group") or {})
    r1s = stats.get("round1_99_summary") or {}
    r2s = stats.get("r2_added_summary") or {}
    if r1s:
        print(
            f"  5B round-1 preserved: {r1s.get('passed')}/{r1s.get('attempted')} "
            f"(expected 99, ok={r1s.get('ok')})"
        )
    if r2s:
        print(
            f"  5B round-2 added: {r2s.get('passed')}/{r2s.get('attempted')} "
            f"(expected 36, ok={r2s.get('ok')})"
        )
    oc = stats.get("outcome_counts") or {}
    if oc:
        print(
            "  5B outcomes: "
            + ", ".join(f"{k}={oc.get(k, 0)}" for k in ("pass", "fail", "unavailable", "harness_error"))
        )
    hstats = stats.get("r5b_injection_stats") or {}
    if hstats:
        print(
            "  5B injections: real_historical_passed={} real_historical_failed={} "
            "historical_unavailable={} historical_harness_errors={} "
            "historical_real_executions={} portable_injections_passed={}/{}".format(
                hstats.get("real_historical_passed"),
                hstats.get("real_historical_failed"),
                hstats.get("historical_unavailable"),
                hstats.get("historical_harness_errors"),
                hstats.get("historical_real_executions"),
                hstats.get("portable_injections_passed"),
                hstats.get("portable_injections_total"),
            )
        )
    print("  RI groups (case primary tag): " + ", ".join(
        f"{k}={v.get('passed')}/{v.get('total')}" for k, v in sorted(ob.items())
    ))
    for item in failures[:20]:
        print(f"  5B FAIL {item.get('case_id')} [{item.get('section')}]: {str(item.get('detail'))[:180]}")


def _emit_batch1b_closure_stdout(payload: dict[str, Any], ok: bool) -> None:
    sections = payload.get("sections") or {}
    stats = payload.get("stats") or {}
    print("Batch 1B final closure suite (B01 wildcard identity / NB01 / NB02)")
    for name in ("fixed_regressions", "metamorphic", "fault_injections", "nb01_historical", "nb02_report_paths"):
        rec = sections.get(name) or {}
        print(
            f"  {name}: {rec.get('passed')}/{rec.get('total')} "
            f"(failed={rec.get('failed')})"
        )
    print(
        f"  closure rows: fixed={stats.get('fixed_case_passed')}/{stats.get('fixed_case_total')} "
        f"probes={stats.get('fixed_probe_passed')}/{stats.get('fixed_probe_total')} "
        f"mt={stats.get('metamorphic_passed')}/{stats.get('metamorphic_total')} "
        f"fi={stats.get('fault_injection_passed')}/{stats.get('fault_injection_total')} "
        f"nb01={stats.get('nb01_checks_passed')}/{stats.get('nb01_checks_total')} "
        f"nb02={stats.get('nb02_checks_passed')}/{stats.get('nb02_checks_total')}"
    )
    for item in (payload.get("failures") or [])[:20]:
        print(
            f"  CLOSURE FAIL {item.get('case_id')} [{item.get('section')}]: "
            f"{str(item.get('detail'))[:200]}"
        )
    print(f"  closure ok={ok} counts_ok={payload.get('counts_ok')}")
    hist = (stats.get("historical_comparisons") or {})
    if hist:
        print(
            "  historical source kinds: real="
            f"{len(hist.get('real_historical_cases') or [])} "
            f"portable={len(hist.get('portable_cases') or [])}"
        )


def _refuse_frozen_r2_report(report_path: Path) -> bool:
    """Return True if path targets a frozen R2 report that must never be overwritten."""
    resolved = report_path.resolve()
    for rel in r5a_r3_suite.PROTECTED_R2_REPORTS:
        if resolved == (REPO_ROOT / rel).resolve():
            return True
    return False


def _write_json_utf8(report_path: Path, payload: dict[str, Any]) -> None:
    report_path.parent.mkdir(parents=True, exist_ok=True)
    report_path.write_text(
        json.dumps(json_safe(payload), ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


def _run_round5a_r3_suite(
    compiler: Any, bin_path: Path
) -> tuple[list[Any], dict[str, Any], list[dict[str, Any]], bool]:
    try:
        results = r5a_r3_suite.run_round5a_r3_all(compiler, str(bin_path))
        stats = r5a_r3_suite.summarize_round5a_r3(results)
    except Exception as exc:
        harness = r5a_r3_suite.R5Result(
            "R5A3-MAIN-HARNESS-ERROR", "r5a3-harness", False,
            f"round5a-r3 suite raised {type(exc).__name__}: {exc}",
            "", None, None,
            {"real_db": False, "execution_status": "harness_error", "kind": "harness_error"},
        )
        results = [harness]
        stats = {
            "attempted": 1, "passed": 0, "failed": 1,
            "failed_cases": [{"case_id": harness.case_id, "section": harness.section, "detail": harness.detail}],
            "failed_case_ids": [harness.case_id],
            "sections": {"r5a3-harness": {"total": 1, "passed": 0, "failed": 1, "failed_case_ids": [harness.case_id]}},
            "expected_section_counts": dict(r5a_r3_suite.EXPECTED_R3_SECTION_COUNTS),
            "integrity_ok": False, "counts_ok": False, "ok": False,
            "harness_errors": [harness.case_id],
            "obligation_summary": {},
        }
    main_results = [r for r in results if r.section != "r5b-characterization"]
    failures = [r.to_json() for r in main_results if not r.passed]
    ok = (
        not failures
        and bool(stats.get("counts_ok"))
        and bool(stats.get("integrity_ok"))
        and bool(stats.get("ok"))
    )
    return results, stats, failures, ok


def _build_round5a_r3_payload(
    results: list[Any],
    stats: dict[str, Any],
    failures: list[dict[str, Any]],
    ok: bool,
    bin_path: Path,
    bin_sha: str,
) -> dict[str, Any]:
    meta = r5a_r3_suite.base_r3_report_meta(str(bin_path))
    payload = {
        "meta": meta,
        "python_version": platform.python_version(),
        "verifier_files_sha256": r5a_r3_suite.verifier_sha_map(),
        "expected_section_counts": dict(r5a_r3_suite.EXPECTED_R3_SECTION_COUNTS),
        "stats": stats,
        "sections": stats.get("sections", {}),
        "integrity_ok": stats.get("integrity_ok", False),
        "counts_ok": stats.get("counts_ok", False),
        "ok": ok,
        "passed": stats.get("passed"),
        "attempted": stats.get("attempted"),
        "failed": stats.get("failed"),
        "positive_controls": stats.get("positive_controls"),
        "negative_fault_injection": stats.get("negative_fault_injection"),
        "real_wrong_query_replacements": stats.get("real_wrong_query_replacements"),
        "suite_level_injections": stats.get("suite_level_injections"),
        "wildcard_regressions": stats.get("wildcard_regressions"),
        "historical_candidate_controls": stats.get("historical_candidate_controls"),
        "coverage_obligations": stats.get("coverage_obligations"),
        "obligation_summary": stats.get("obligation_summary"),
        "applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_applicable_obligation_cells"),
        "not_applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_not_applicable_obligation_cells"),
        "failures": failures,
        "results": [r.to_json() for r in results],
    }
    return payload


def _emit_round5a_r3_stdout(stats: dict[str, Any], failures: list[dict[str, Any]], ok: bool) -> None:
    print("Batch 1B Round 5A Round 3 independent acceptance hardening suite")
    for sec, rec in sorted((stats.get("sections") or {}).items()):
        if isinstance(rec, dict) and "passed" in rec:
            print(f"  {sec}: {rec.get('passed')}/{rec.get('total')} (expected {rec.get('expected_total', rec.get('total'))})")
    print(
        f"  R3 main checks: {stats.get('passed')}/{stats.get('attempted')} "
        f"(counts_ok={stats.get('counts_ok')} integrity_ok={stats.get('integrity_ok')} ok={stats.get('ok')})"
    )
    neg = stats.get("negative_fault_injection") or {}
    pos = stats.get("positive_controls") or {}
    print(f"  positive controls: {pos.get('passed')}/{pos.get('total')}; local negative injections: {neg.get('passed')}/{neg.get('total')} (rejected={neg.get('negative_rejected_true')})")
    ob = stats.get("obligation_summary") or {}
    print(f"  obligation cells: applicable={ob.get('total_applicable_obligation_cells')} not_applicable={ob.get('total_not_applicable_obligation_cells')}")
    for item in failures[:20]:
        print(f"  FAIL {item.get('case_id')} [{item.get('section')}]: {str(item.get('detail'))[:180]}")


def _write_r3_side_reports(
    results: list[Any],
    stats: dict[str, Any],
    ok: bool,
    bin_path: Path,
    report_path: Path | None = None,
) -> list[str]:
    canonical_main = (REPO_ROOT / "_build" / "batch1b-r5a-r3-schema-report.json").resolve()
    if report_path is None or report_path.resolve() == canonical_main:
        inj_p = REPO_ROOT / "_build" / "batch1b-r5a-r3-injection-report.json"
        hist_p = REPO_ROOT / "_build" / "batch1b-r5a-r3-historical-cli-report.json"
    else:
        # Minimal 5B integration: when the default full suite writes a non-R3
        # main report, place R3 side reports beside that main report so frozen
        # R5A-R3 reports are never overwritten.
        inj_p = report_path.parent / f"{report_path.stem}-r3-injection-report.json"
        hist_p = report_path.parent / f"{report_path.stem}-r3-historical-cli-report.json"
    for p in (inj_p, hist_p):
        if _refuse_r5b_forbidden_report(p) and (
            report_path is not None and report_path.resolve() != canonical_main
        ):
            raise OSError(f"refusing to overwrite frozen 5A report {p}")
    _write_json_utf8(inj_p, r5a_r3_suite.build_r3_injection_report_payload(results, stats, ok, str(bin_path)))
    _write_json_utf8(hist_p, r5a_r3_suite.build_r3_historical_cli_report_payload(results, str(bin_path)))
    return [str(inj_p), str(hist_p)]


def _build_round5a_r2_payload(
    results: list[Any],
    stats: dict[str, Any],
    failures: list[dict[str, Any]],
    ok: bool,
    bin_path: Path,
    bin_sha: str,
) -> dict[str, Any]:
    def sec_results(sec: str) -> list[dict[str, Any]]:
        return [r.to_json() for r in results if r.section == sec]

    char_5b = dict(stats.get("characterization_5b") or {})
    char_5b["results"] = sec_results("r5b-characterization")
    char_5b["results_main_counted"] = False
    char_5b["scope_note_5b"] = (
        "Observation-only legacy 5B characterization kept for historical traceability "
        "(status reflects whether candidate meets legacy expected/expected_rejection fields). "
        "Formal Round 5B adjudicated contracts and verdicts are in round5b.original_14_table; "
        "round5b formal suite governs 5B pass/fail."
    )
    char_5b["formal_5b_report_ref"] = "round5b.original_14_table"
    categories = {
        key: stats.get(key) for key in (
            "fixed_permanent_regressions",
            "multi_instance_independent_model",
            "metamorphic",
            "rq_real_origin_checks",
            "lineage_real_origin_checks",
            "detailed_lineage_graph_checks",
            "sqlite_real_execution",
            "positive_controls",
            "negative_fault_injection",
            "coverage_integrity",
        )
    }
    return {
        "suite": "batch1b-round5a-r2",
        "cli_path": str(bin_path),
        "cli_sha256": bin_sha,
        "sqlite_version": sqlite3.sqlite_version,
        "ok": ok,
        "integrity_ok": stats.get("integrity_ok"),
        "counts_ok": stats.get("counts_ok"),
        "main_attempted": stats.get("attempted"),
        "main_passed": stats.get("passed"),
        "main_failed": stats.get("failed"),
        "unsupported": stats.get("unsupported", 0),
        "not_run": stats.get("not_run", 0),
        "harness_errors": stats.get("harness_errors", []),
        "total_including_characterization": stats.get(
            "total_including_characterization", len(results)
        ),
        "stats": stats,
        "sections": stats.get("sections", {}),
        "categories": categories,
        "failed_cases": stats.get("failed_cases", []),
        "failures": failures,
        "fixed_permanent_regressions": categories["fixed_permanent_regressions"],
        "multi_instance_independent_model": categories["multi_instance_independent_model"],
        "metamorphic": categories["metamorphic"],
        "rq_real_origin_checks": categories["rq_real_origin_checks"],
        "lineage_real_origin_checks": categories["lineage_real_origin_checks"],
        "detailed_lineage_graph_checks": categories["detailed_lineage_graph_checks"],
        "sqlite_real_execution": categories["sqlite_real_execution"],
        "positive_controls": categories["positive_controls"],
        "negative_fault_injection": categories["negative_fault_injection"],
        "coverage_integrity": categories["coverage_integrity"],
        "characterization_5b": char_5b,
        "characterization_5b_note": (
            "Round 5B characterization is reported separately and excluded "
            "from main pass/fail totals"
        ),
        "permanent_regression_results": sec_results("r5a2-permanent-regression"),
        "metamorphic_results": sec_results("r5a2-metamorphic"),
        "model_results": sec_results("r5a2-multi-instance-model"),
        "positive_control_results": sec_results("r5a2-positive-controls"),
        "rq_negative_injection_results": sec_results("r5a2-rq-negative"),
        "lineage_negative_injection_results": sec_results("r5a2-lineage-negative"),
        "sqlite_injection_results": sec_results("r5a2-sqlite-injection"),
        "false_pass_30_results": sec_results("r5a2-false-pass-30"),
        "suite_injection_results": sec_results("r5a2-suite-injection"),
        "coverage_integrity_results": sec_results("r5a2-coverage-integrity"),
        "coverage_stats": (stats.get("coverage_integrity") or {}).get("coverage_stats"),
        "results": [r.to_json() for r in results],
    }


def _emit_round5a_r2_stdout(
    stats: dict[str, Any], failures: list[dict[str, Any]], ok: bool
) -> None:
    print(
        "  main stats: "
        f"attempted={stats.get('attempted')} passed={stats.get('passed')} "
        f"failed={stats.get('failed')} unsupported={stats.get('unsupported', 0)} "
        f"not_run={stats.get('not_run', 0)} "
        f"harness_errors={len(stats.get('harness_errors') or [])} "
        f"integrity_ok={stats.get('integrity_ok')} counts_ok={stats.get('counts_ok')}"
    )
    print(f"  sections: {json.dumps(stats.get('sections', {}), ensure_ascii=False, sort_keys=True)}")
    for key in (
        "fixed_permanent_regressions",
        "multi_instance_independent_model",
        "metamorphic",
        "rq_real_origin_checks",
        "lineage_real_origin_checks",
        "detailed_lineage_graph_checks",
        "sqlite_real_execution",
        "positive_controls",
        "negative_fault_injection",
        "coverage_integrity",
    ):
        val = stats.get(key)
        if key in ("rq_real_origin_checks", "lineage_real_origin_checks", "detailed_lineage_graph_checks"):
            slim = {k: v for k, v in (val or {}).items() if k != "negative_injections"}
            print(f"  {key}: {json.dumps(slim, ensure_ascii=False, sort_keys=True)}")
        elif key == "coverage_integrity":
            slim = {k: v for k, v in (val or {}).items() if k != "coverage_stats"}
            print(f"  {key}: {json.dumps(slim, ensure_ascii=False, sort_keys=True)}")
        else:
            print(f"  {key}: {json.dumps(val, ensure_ascii=False, sort_keys=True)}")
    char = stats.get("characterization_5b") or {}
    print("  5B characterization (reported separately; excluded from main totals):")
    print(
        "    status_counts="
        f"{json.dumps(char.get('status_counts', {}), ensure_ascii=False, sort_keys=True)} "
        "status_counts_zh="
        f"{json.dumps(char.get('status_counts_zh', {}), ensure_ascii=False, sort_keys=True)}"
    )
    for qname, st in (char.get("queries") or {}).items():
        print(f"    CHAR {qname}: {st}")
    for item in (failures or [])[:60]:
        print(
            f"  R5A2 FAIL {item.get('case_id')} [{item.get('section')}]: "
            f"{item.get('detail')}"
        )
        notes = item.get("notes") or {}
        replay = ""
        if isinstance(notes.get("source"), str):
            replay = notes["source"]
        else:
            cm = notes.get("case_meta") or {}
            if isinstance(cm.get("prql"), str):
                replay = cm["prql"]
        if replay:
            print("    replay PRQL: " + " | ".join(replay.splitlines())[:400])
        ops = notes.get("operation_sequence")
        if isinstance(ops, list) and ops:
            print(f"    replay ops: {ops}")
    print(
        "ROUND 5A ROUND 2: "
        + ("PASS" if ok else "FAIL")
        + " (suite result only; not a final release declaration)"
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Batch 1B schema-aware acceptance suite (Channel C)"
    )
    parser.add_argument("--bin", default=None, help="candidate CLI path")
    parser.add_argument("--report", default=None, help="optional JSON report path")
    parser.add_argument("--verbose", action="store_true")
    parser.add_argument(
        "--round3-only",
        action="store_true",
        help="run only the Round 3 permanent-regression suites (control mode)",
    )
    parser.add_argument(
        "--round4-only",
        action="store_true",
        help="run only the Round 4 permanent-regression suites (stage authority / qualified lifecycle / metamorphic)",
    )
    parser.add_argument(
        "--round5a-only",
        action="store_true",
        help="run only the Round 5A relation-scope and per-slot source-lifetime suites",
    )
    parser.add_argument(
        "--round5a-r2-only",
        action="store_true",
        help=(
            "run only the Round 5A Round 2 permanent regressions, independent "
            "multi-instance state model, metamorphic checks, real RQ/lineage "
            "verification, fault injections, coverage integrity and separated "
            "5B characterization"
        ),
    )
    parser.add_argument(
        "--round5a-r3-only",
        action="store_true",
        help=(
            "run only the Round 5A Round 3 independent instance/predicate/graph/execution "
            "dependency verification, NB02 wildcard regression, B01 real query replacement, "
            "historical CLI control, coverage obligations and suite-level injections"
        ),
    )
    parser.add_argument(
        "--round5a-r3-case",
        default=None,
        help=(
            "deterministic single-case replay (used together with --round5a-r3-only): "
            "runs the owning section runner and extracts the single stable case ID; "
            "defaults to _build/batch1b-r5a-r3-case-replay-report.json unless --report given"
        ),
    )
    parser.add_argument(
        "--round5a-r3-suite-probe",
        default=None,
        choices=["clean"] + r5a_r3_suite.SUITE_INJECTION_IDS,
        help=argparse.SUPPRESS,
    )
    parser.add_argument(
        "--round5b-characterization",
        action="store_true",
        help="observation-only Round 5B characterization for the selected CLI",
    )
    parser.add_argument(
        "--round5b-only",
        action="store_true",
        help=(
            "run only the formal Round 5B suite (original 14 formal contracts, "
            "L/F/G/S permanent regressions, MT-01..14, positive controls and "
            "FI-5B-01..12); with --report writes main JSON report and injection "
            "side report, without --report runs normally and writes nothing"
        ),
    )
    parser.add_argument(
        "--batch1b-closure-only",
        action="store_true",
        help=(
            "run only the Batch 1B final closure suite (B01 wildcard identity "
            "fixed regressions C01..C20, metamorphic MT-C01..C10, fault injections "
            "FI-C01..C08, NB01 historical dependency states, NB02 report path plans)"
        ),
    )
    args = parser.parse_args(argv)

    try:
        bin_path = resolve_bin(args.bin)
    except Exception as exc:
        print(f"error: cannot resolve CLI: {exc}", file=sys.stderr)
        return 2
    if not bin_path.is_file():
        print(f"error: candidate CLI not found at {bin_path}", file=sys.stderr)
        return 2
    try:
        baseline_doc = json.loads(FROZEN_BASELINE.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        print(f"error: cannot read frozen baseline: {exc}", file=sys.stderr)
        return 2

    bin_sha = base.sha256_file(bin_path)
    compiler = SchemaCompiler(bin_path, {"t": list(T_COLS), "u": list(U_COLS)})

    if args.round5b_characterization:
        obs = source_scope_model.characterize_5b(str(bin_path))
        print("Round 5B characterization observations (not a Round 5A pass/fail obligation)")
        print(json.dumps(obs, ensure_ascii=False, indent=2))
        if args.report:
            try:
                rp = Path(args.report)
                rp.parent.mkdir(parents=True, exist_ok=True)
                rp.write_text(json.dumps({"mode": "round5b-characterization", "cli_sha256": bin_sha, "observations": obs}, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                print(f"Report written: {rp}")
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
        return 0

    if args.batch1b_closure_only:
        report_path = Path(args.report) if args.report else None
        if report_path is not None:
            role = _protected_report_role(report_path)
            if role is not None:
                print(
                    "error: refusing to overwrite "
                    + _protected_report_message(report_path, role)
                    + " (closure report)",
                    file=sys.stderr,
                )
                return 2
        try:
            closure_payload = closure_suite.run_closure_all(str(bin_path))
        except Exception as exc:
            closure_payload = {
                "suite": closure_suite.SUITE_NAME,
                "cli_path": str(bin_path),
                "cli_sha256": bin_sha,
                "ok": False,
                "all_ok": False,
                "exit_code": 1,
                "harness_error": f"{type(exc).__name__}: {exc}",
                "failures": [{
                    "case_id": "CLOSURE-MAIN-HARNESS-ERROR",
                    "section": "harness",
                    "detail": f"{type(exc).__name__}: {exc}",
                }],
            }
        closure_ok = bool(closure_payload.get("ok"))
        overall = _compute_round5a_r3_overall({"batch1b_closure_ok": closure_ok})
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        _emit_batch1b_closure_stdout(closure_payload, closure_ok)
        if report_path is None:
            print(
                "  report mode: none (--report not provided; no closure JSON report written)"
            )
            print(
                f"  closure overall: {'PASS' if overall['all_ok'] else 'FAIL'} "
                f"(exit_code={overall['exit_code']})"
            )
            return int(overall["exit_code"])
        payload = dict(closure_payload)
        payload["mode"] = "batch1b-closure-only"
        payload["cli_path"] = str(bin_path)
        payload["cli_sha256"] = bin_sha
        payload["overall"] = overall
        try:
            _write_json_utf8(report_path, payload)
            print(f"Closure report written: {report_path}")
        except OSError as exc:
            print(f"REPORT ERROR: {exc}", file=sys.stderr)
            return 2
        return int(overall["exit_code"])

    if args.round5b_only:
        plan = _plan_round5b_report_targets(args.report)
        if plan["error"]:
            print(f"error: {plan['error']}", file=sys.stderr)
            return 2
        r5b_results, r5b_stats, r5b_failures, r5b_ok = _run_round5b_suite(compiler, bin_path)
        overall = _compute_round5a_r3_overall({"round5b_ok": r5b_ok})
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        _emit_round5b_stdout(r5b_stats, r5b_failures, r5b_ok)
        if not plan["write"]:
            # Formal adjudication: no --report => run normally, print summary, write
            # no JSON main report and no injection side report.
            print(
                "  report mode: none (--report not provided; no main JSON and no "
                "injection side report written)"
            )
            print(
                f"  5B overall: {'PASS' if overall['all_ok'] else 'FAIL'} "
                f"(exit_code={overall['exit_code']})"
            )
            return int(overall["exit_code"])
        report_path = Path(plan["main_path"])
        inj_path = Path(plan["side_path"])
        payload = r5b_suite.build_round5b_report_payload(
            r5b_results, r5b_stats, str(bin_path)
        )
        payload["mode"] = "round5b-only"
        payload["overall"] = overall
        payload["injection_report_file"] = str(inj_path)
        is_hist_r5a_r2 = bin_sha == r5b_suite.FROZEN_R5A_R2_SHA256
        failed_ids = [f["case_id"] for f in r5b_failures]
        harness_fail_ids = [
            f["case_id"] for f in r5b_failures
            if "harness_error" in str(f.get("detail", "")).lower()
            or "harness_" in str(f.get("detail", "")).lower()
        ]
        is_hist_r5b_r1 = bin_sha == r5b_suite.FROZEN_R5B_R1_SHA256
        r1_99 = r5b_stats.get("round1_99_summary") or {}
        r2_sections = {"r2_regressions", "r2_metamorphic"}
        r2_semantic_failures = [
            {
                "case_id": f["case_id"],
                "section": f.get("section"),
                "detail": f.get("detail", "")[:500],
            }
            for f in r5b_failures
            if f.get("section") in r2_sections
            and "ambiguous_column" in str(f.get("detail", ""))
            and "compile=None" in str(f.get("detail", ""))
        ]
        payload["historical_candidate_diagnosis"] = {
            "is_frozen_r5a_r2_cli": is_hist_r5a_r2,
            "is_frozen_r5b_r1_cli": is_hist_r5b_r1,
            "round1_99_summary": {
                "attempted": r1_99.get("attempted"),
                "passed": r1_99.get("passed"),
                "expected_total": 99,
                "ok": r1_99.get("ok"),
            },
            "r2_added_summary": r5b_stats.get("r2_added_summary") or {},
            "r2_failed_case_ids": [
                f["case_id"] for f in r5b_failures
                if f.get("section") in ("r2_regressions", "r2_metamorphic", "r2_injections")
            ],
            "r2_target_semantic_failures": r2_semantic_failures,
            "ri_06_loop_case_id": "R5B-ORIG-07",
            "ri_06_loop_orig_query_name": "RI-06-loop",
            "ri_06_loop_failed": "R5B-ORIG-07" in failed_ids,
            "failed_case_ids": failed_ids,
            "harness_style_failures": harness_fail_ids,
            "semantic_failure_evidence": [
                {
                    "case_id": f["case_id"],
                    "detail": f["detail"][:400],
                }
                for f in r5b_failures[:20]
            ],
            "note": (
                "Failure detail records real compile rc/diagnostic vs formal expected code "
                "(e.g. rc=0 accepted where ambiguous_column required), not import/encoding/"
                "parameter/JSON crash failures."
            ),
        }
        try:
            report_path.parent.mkdir(parents=True, exist_ok=True)
            inj_payload = r5b_suite.build_round5b_injection_report_payload(
                r5b_results, r5b_stats, str(bin_path)
            )
            inj_payload["main_5b_overall"] = overall
            inj_payload["ri_06_loop_formal_case_failed"] = "R5B-ORIG-07" in failed_ids
            _write_json_utf8(inj_path, inj_payload)
            _write_json_utf8(report_path, payload)
            print(f"Report written: {report_path}")
            print(f"Injection report written: {inj_path}")
        except OSError as exc:
            print(f"REPORT ERROR: {exc}", file=sys.stderr)
            return 2
        return int(overall["exit_code"])

    if args.round5a_r3_suite_probe is not None:
        probe_arg = args.round5a_r3_suite_probe
        if not args.report:
            print("error: --round5a-r3-suite-probe requires an explicit --report path", file=sys.stderr)
            return 2
        report_path = Path(args.report)
        if _refuse_frozen_r2_report(report_path):
            print(f"error: refusing to overwrite frozen R2 report {report_path}", file=sys.stderr)
            return 2
        try:
            probe_payload, probe_ok = r5a_r3_suite.run_r3_suite_probe_mode(str(bin_path), probe_arg)
        except Exception as exc:
            probe_payload = {"probe_arg": probe_arg, "probe_all_ok": False, "harness_exception": f"{type(exc).__name__}: {exc}"}
            probe_ok = False
        overall = _compute_round5a_r3_overall({"round5a_r3_ok": bool(probe_ok)})
        report = {
            "suite": "batch1b-round5a-r3-suite-probe",
            "mode": "round5a-r3-suite-probe",
            "cli_path": str(bin_path),
            "cli_sha256": bin_sha,
            "python_version": platform.python_version(),
            "sqlite_version": sqlite3.sqlite_version,
            "round5a_r3_suite_probe": {**probe_payload, "ok": probe_ok},
            "overall": overall,
        }
        try:
            _write_json_utf8(report_path, report)
        except OSError as exc:
            print(f"REPORT ERROR: {exc}", file=sys.stderr)
            return 2
        return int(overall["exit_code"])

    if args.round5a_r3_only or args.round5a_r3_case:
        if args.round5a_r3_case:
            case_id = args.round5a_r3_case
            try:
                matched, sec_prefix = r5a_r3_suite.run_r3_single_case(case_id, str(bin_path))
            except Exception as exc:
                matched, sec_prefix = [], f"exception:{type(exc).__name__}"
            replay_ok = len(matched) == 1 and all(r.passed for r in matched)
            overall = _compute_round5a_r3_overall({"round5a_r3_case_replay_ok": replay_ok})
            default_rp = REPO_ROOT / "_build" / "batch1b-r5a-r3-case-replay-report.json"
            report_path = Path(args.report) if args.report else default_rp
            if _refuse_frozen_r2_report(report_path):
                print(f"error: refusing to overwrite frozen R2 report {report_path}", file=sys.stderr)
                return 2
            report = {
                **r5a_r3_suite.base_r3_report_meta(str(bin_path)),
                "suite": "batch1b-round5a-r3-case-replay",
                "mode": "round5a-r3-case-replay",
                "full_r3_suite_executed": False,
                "requested_case_id": case_id,
                "matched_count": len(matched),
                "section_prefix": sec_prefix,
                "results": [r.to_json() for r in matched],
                "overall": {
                    **overall,
                    "scope_note": (
                        "overall.all_ok 在此单例重放模式下仅表示目标单例重放结果；"
                        "完整 R3 套件未在本模式重跑（full_r3_suite_executed=False）"
                    ),
                },
                "deterministic_replay_command": (
                    f"python -B scripts/test_sqlite_schema_identity.py --bin {bin_path} "
                    f"--round5a-r3-only --round5a-r3-case {case_id}"
                ),
            }
            try:
                _write_json_utf8(report_path, report)
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
            print(f"Single-case replay {case_id}: matched={len(matched)} passed={sum(1 for r in matched if r.passed)} ok={replay_ok}")
            print(f"Report written: {report_path}")
            return int(overall["exit_code"])

        report_path = Path(args.report) if args.report else (REPO_ROOT / "_build" / "batch1b-r5a-r3-only-report.json")
        if _refuse_frozen_r2_report(report_path):
            print(f"error: refusing to overwrite frozen R2 report {report_path}", file=sys.stderr)
            return 2
        r5a3_results, r5a3_stats, r5a3_failures, r5a3_ok = _run_round5a_r3_suite(compiler, bin_path)
        overall = _compute_round5a_r3_overall({"round5a_r3_ok": r5a3_ok})
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        _emit_round5a_r3_stdout(r5a3_stats, r5a3_failures, r5a3_ok)
        payload = _build_round5a_r3_payload(
            r5a3_results, r5a3_stats, r5a3_failures, r5a3_ok, bin_path, bin_sha,
        )
        report = {
            **r5a_r3_suite.base_r3_report_meta(str(bin_path)),
            "suite": "batch1b-round5a-r3",
            "mode": "round5a-r3-only",
            "full_r3_suite_executed": True,
            "round5a_r3": payload,
            "round5a_r3_permanent_regressions": {
                "total": r5a3_stats.get("attempted"),
                "passed": r5a3_stats.get("passed"),
                "failed": r5a3_stats.get("failed"),
                "stats": r5a3_stats,
                "sections": r5a3_stats.get("sections", {}),
                "failures": r5a3_failures,
            },
            "deterministic_replay_example": (
                f"python -B scripts/test_sqlite_schema_identity.py --bin {bin_path} "
                "--round5a-r3-only --round5a-r3-case INST-02"
            ),
            "overall": {
                **overall,
                "positive_controls_ok": (r5a3_stats.get("positive_controls") or {}).get("failed", 1) == 0,
                "negative_injections_ok": (r5a3_stats.get("negative_fault_injection") or {}).get("failed", 1) == 0,
            },
        }
        try:
            _write_json_utf8(report_path, report)
            side_paths = _write_r3_side_reports(r5a3_results, r5a3_stats, r5a3_ok, bin_path)
        except OSError as exc:
            print(f"REPORT ERROR: {exc}", file=sys.stderr)
            return 2
        print(f"Report written: {report_path}")
        for sp in side_paths:
            print(f"Report written: {sp}")
        return int(overall["exit_code"])

    if args.round5a_r2_only:
        r5a2_results, r5a2_stats, r5a2_failures, r5a2_ok = _run_round5a_r2_suite(
            compiler, bin_path
        )
        print(
            "Batch 1B Round 5A Round 2 permanent regressions, independent "
            "multi-instance model, real RQ/lineage verification, injections, "
            "coverage integrity and 5B characterization"
        )
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        _emit_round5a_r2_stdout(r5a2_stats, r5a2_failures, r5a2_ok)
        if args.round5a_r2_only and args.verbose:
            for item in r5a2_failures:
                print(json.dumps(item, ensure_ascii=False, sort_keys=True))
        if args.report:
            try:
                report_path = Path(args.report)
                report_path.parent.mkdir(parents=True, exist_ok=True)
                payload = _build_round5a_r2_payload(
                    r5a2_results, r5a2_stats, r5a2_failures, r5a2_ok,
                    bin_path, bin_sha,
                )
                report = {
                    "suite": "batch1b-round5a-r2",
                    "mode": "round5a-r2-only",
                    "cli_path": str(bin_path),
                    "cli_sha256": bin_sha,
                    "sqlite_version": sqlite3.sqlite_version,
                    "round5a_r2": payload,
                    "round5a_r2_permanent_regressions": {
                        "total": r5a2_stats.get("attempted"),
                        "passed": r5a2_stats.get("passed"),
                        "failed": r5a2_stats.get("failed"),
                        "stats": r5a2_stats,
                        "sections": r5a2_stats.get("sections", {}),
                        "integrity_ok": r5a2_stats.get("integrity_ok", False),
                        "counts_ok": r5a2_stats.get("counts_ok", False),
                        "characterization_5b": r5a2_stats.get(
                            "characterization_5b", {}
                        ),
                        "failures": r5a2_failures,
                    },
                    "overall": {"round5a_r2_ok": r5a2_ok, "all_ok": r5a2_ok},
                }
                report_path.write_text(
                    json.dumps(json_safe(report), ensure_ascii=False, indent=2) + "\n",
                    encoding="utf-8",
                )
                print(f"Report written: {report_path}")
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
        return 0 if r5a2_ok else 1

    if args.round5a_only:
        try:
            r5_results = source_scope_model.run_round5a_all(compiler, str(bin_path))
            r5_stats = source_scope_model.summarize_round5a(r5_results)
        except Exception as exc:
            r5_results = [
                source_scope_model.R5Result(
                    "R5A-MAIN-HARNESS-ERROR", "r5a-harness", False,
                    f"round5a suite raised {type(exc).__name__}: {exc}",
                    notes={"real_db": False, "execution_status": "harness_error"},
                )
            ]
            r5_stats = {"attempted": 1, "passed": 0, "failed": 1, "unsupported": 0, "not_run": 0,
                        "harness_errors": 1, "sections": {"r5a-harness": 1}, "integrity_ok": False}
        r5_failures = [r.to_json() for r in r5_results if not r.passed]
        r5_ok = not r5_failures and r5_stats.get("harness_errors", 0) == 0 and r5_stats.get("integrity_ok", False)
        print("Batch 1B Round 5A relation-scope and per-slot source lifetime regressions")
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        print(f"  stats: {r5_stats}")
        print(f"  total: {len(r5_results) - len(r5_failures)}/{len(r5_results)} passed")
        for item in r5_failures[:40]:
            print(f"  R5A FAIL {item['case_id']}: {item['detail']}")
        if args.report:
            try:
                report_path = Path(args.report)
                report_path.parent.mkdir(parents=True, exist_ok=True)
                report = {
                    "suite": "batch1b-round5a-source-scope",
                    "mode": "round5a-only",
                    "cli_path": str(bin_path),
                    "cli_sha256": bin_sha,
                    "sqlite_version": sqlite3.sqlite_version,
                    "round5a_permanent_regressions": {
                        "total": len(r5_results),
                        "passed": len(r5_results) - len(r5_failures),
                        "failed": len(r5_failures),
                        "stats": r5_stats,
                        "sections": r5_stats.get("sections", {}),
                        "integrity_ok": r5_stats.get("integrity_ok", False),
                        "core_mandatory": r5_stats.get("core_mandatory", 70),
                        "composed_model_required": r5_stats.get("composed_model_required", 256),
                        "failures": r5_failures,
                        "results": [r.to_json() for r in r5_results],
                    },
                    "overall": {"round5a_ok": r5_ok, "all_ok": r5_ok},
                }
                report_path.write_text(json.dumps(json_safe(report), ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                print(f"Report written: {report_path}")
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
        print("ROUND 5A PERMANENT REGRESSIONS: " + ("PASS" if r5_ok else "FAIL") + " (suite result only; not a final release declaration)")
        return 0 if r5_ok else 1

    if args.round4_only:
        try:
            r4_results, r4_stats = run_round4_all(compiler, bin_path)
        except Exception as exc:
            r4_results = [
                CheckResult(
                    "R4-MAIN-HARNESS-ERROR",
                    "r4-harness",
                    False,
                    f"round4 suite raised {type(exc).__name__}: {exc}",
                    notes={"real_db": False, "execution_status": "harness_error"},
                )
            ]
            r4_stats = {
                "attempted": 1,
                "passed": 0,
                "failed": 0,
                "unsupported": 0,
                "not_run": 0,
                "harness_errors": 1,
                "sections": {"r4-harness": 1},
                "integrity_ok": False,
            }
        r4_failures = [r.to_json() for r in r4_results if not r.passed]
        r4_ok = (
            not r4_failures
            and r4_stats.get("harness_errors", 0) == 0
            and r4_stats.get("integrity_ok", False)
        )
        r4_sections = r4_stats.get("sections", {})
        print("Batch 1B Round 4 stage-entry authority and qualified source lifetime regressions")
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        print(f"  sqlite: {sqlite3.sqlite_version}")
        print(f"  stats: {r4_stats}")
        print(f"  sections: {dict(sorted(r4_sections.items()))}")
        print(
            f"  total: {len(r4_results) - len(r4_failures)}/{len(r4_results)} passed"
        )
        if r4_failures:
            for item in r4_failures[:40]:
                print(f"  R4 FAIL {item['case_id']}: {item['detail']}")
        if args.report:
            report_path = Path(args.report)
            try:
                report_path.parent.mkdir(parents=True, exist_ok=True)
                report = {
                    "suite": "batch1b-round4-stage-entry-qualified-lifecycle",
                    "mode": "round4-only",
                    "cli_path": str(bin_path),
                    "cli_sha256": bin_sha,
                    "sqlite_version": sqlite3.sqlite_version,
                    "compiler_calls": {
                        "requests": compiler.requests,
                        "subprocess_calls": compiler.subprocess_calls,
                        "cache_entries": len(compiler.cache),
                    },
                    "round4_permanent_regressions": {
                        "total": len(r4_results),
                        "passed": len(r4_results) - len(r4_failures),
                        "failed": len(r4_failures),
                        "stats": r4_stats,
                        "sections": r4_sections,
                        "core_matrix": r4_stats.get("core_matrix", {}),
                        "real_db_sql_execution": r4_stats.get(
                            "real_db_sql_execution", {}
                        ),
                        "mandatory_case_count": r4_stats.get(
                            "mandatory_case_count", 0
                        ),
                        "integrity_ok": r4_stats.get("integrity_ok", False),
                        "failures": r4_failures,
                        "results": [r.to_json() for r in r4_results],
                    },
                    "adapter_errors": compiler.adapter_errors,
                    "overall": {"round4_ok": r4_ok, "all_ok": r4_ok},
                }
                report_path.write_text(
                    json.dumps(json_safe(report), ensure_ascii=False, indent=2) + "\n",
                    encoding="utf-8",
                )
                print(f"Report written: {report_path}")
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
        print(
            "ROUND 4 PERMANENT REGRESSIONS: "
            + ("PASS" if r4_ok else "FAIL")
            + " (suite result only; not a final release declaration)"
        )
        return 0 if r4_ok else 1

    if args.round3_only:
        try:
            r3_results, r3_stats = run_round3_all(compiler, bin_path)
        except Exception as exc:
            r3_results = [
                CheckResult(
                    "R3-MAIN-HARNESS-ERROR",
                    "r3-harness",
                    False,
                    f"round3 suite raised {type(exc).__name__}: {exc}",
                )
            ]
            r3_stats = {
                "attempted": 0,
                "passed": 0,
                "failed": 1,
                "unsupported": 0,
                "not_run": 0,
                "harness_errors": 1,
            }
        r3_failures = [r.to_json() for r in r3_results if not r.passed]
        r3_ok = not r3_failures and r3_stats.get("harness_errors", 0) == 0
        print("Batch 1B Round 3 field-binding provenance permanent regressions")
        print(f"  candidate CLI: {bin_path}")
        print(f"  CLI sha256: {bin_sha}")
        print(f"  stats: {r3_stats}")
        print(
            f"  total: {len(r3_results) - len(r3_failures)}/{len(r3_results)} passed"
        )
        if r3_failures:
            for item in r3_failures[:30]:
                print(f"  R3 FAIL {item['case_id']}: {item['detail']}")
        if args.report:
            report_path = Path(args.report)
            try:
                report_path.parent.mkdir(parents=True, exist_ok=True)
                report = {
                    "suite": "batch1b-round3-field-binding-provenance",
                    "mode": "round3-only",
                    "cli_path": str(bin_path),
                    "cli_sha256": bin_sha,
                    "sqlite_version": sqlite3.sqlite_version,
                    "compiler_calls": {
                        "requests": compiler.requests,
                        "subprocess_calls": compiler.subprocess_calls,
                        "cache_entries": len(compiler.cache),
                    },
                    "round3_permanent_regressions": {
                        "total": len(r3_results),
                        "passed": len(r3_results) - len(r3_failures),
                        "failed": len(r3_failures),
                        "stats": r3_stats,
                        "sections": r3_stats.get("sections", {}),
                        "mixed_matrix_stats": r3_stats.get("mixed_matrix_stats", {}),
                        "mixed_cross_schema_stats": r3_stats.get(
                            "mixed_cross_schema_stats", {}
                        ),
                        "mandatory_case_count": r3_stats.get(
                            "mandatory_case_count", 0
                        ),
                        "failures": r3_failures,
                        "results": [r.to_json() for r in r3_results],
                    },
                    "adapter_errors": compiler.adapter_errors,
                    "overall": {"round3_ok": r3_ok, "all_ok": r3_ok},
                }
                report_path.write_text(
                    json.dumps(json_safe(report), ensure_ascii=False, indent=2) + "\n",
                    encoding="utf-8",
                )
                print(f"Report written: {report_path}")
            except OSError as exc:
                print(f"REPORT ERROR: {exc}", file=sys.stderr)
                return 2
        print(
            "ROUND 3 PERMANENT REGRESSIONS: "
            + ("PASS" if r3_ok else "FAIL")
            + " (suite result only; not a final release declaration)"
        )
        return 0 if r3_ok else 1

    # 640 schema-aware matrix
    matrix_results: list[base.CaseResult] = []
    matrix_audits: dict[str, dict[str, Any]] = {}
    for ds, rows in base.DATASETS.items():
        for state in base.INPUT_STATES:
            for t in base.T_OPS:
                for c in base.CONSUMERS:
                    for method in base.METHODS:
                        cid = base.matrix_case_id(ds, state, t.code, c.code, method)
                        mark = len(compiler.trace)
                        try:
                            result = base.run_matrix_case(
                                compiler, ds, rows, state, t, c, method
                            )
                        except Exception as exc:  # harness guard
                            result = base.make_result(
                                cid,
                                "matrix",
                                base.Status.HARNESS_ERROR,
                                "INV-07",
                                detail=f"unexpected harness exception: {type(exc).__name__}: {exc}",
                            )
                        trace = compiler.trace[mark:]
                        if result.status is base.Status.MATCH or result.status in (
                            base.Status.VALUE_MISMATCH,
                            base.Status.COLUMN_IDENTITY_MISMATCH,
                            base.Status.SHAPE_MISMATCH,
                        ):
                            matrix_audits[cid] = audit_matrix_case(
                                compiler, rows, state, t, c, method, trace
                            )
                        else:
                            matrix_audits[cid] = {
                                "ok": False,
                                "issues": [f"result status {result.status.value}"],
                                "method": method,
                            }
                        matrix_results.append(result)

    # 64 schema-aware mid relations
    mid_results: list[base.CaseResult] = []
    mid_audits: dict[str, dict[str, Any]] = {}
    for ds, rows in base.DATASETS.items():
        for state in base.INPUT_STATES:
            for t in base.T_OPS:
                for method in ("VIEW", "CTAS"):
                    cid = base.mid_case_id(ds, state, t.code, method)
                    mark = len(compiler.trace)
                    try:
                        result = base.run_mid_case(compiler, ds, rows, state, t, method)
                    except Exception as exc:
                        result = base.make_result(
                            cid,
                            "mid",
                            base.Status.HARNESS_ERROR,
                            "INV-07",
                            detail=f"unexpected harness exception: {type(exc).__name__}: {exc}",
                        )
                    trace = compiler.trace[mark:]
                    mid_audits[cid] = audit_mid_case(state, t, method, trace)
                    mid_results.append(result)

    # B03 special cases via frozen run_b03
    b03_results: list[base.CaseResult] = []
    try:
        b03_results = base.run_b03(compiler)
    except Exception as exc:
        compiler.adapter_errors.append(
            f"frozen run_b03 raised {type(exc).__name__}: {exc}"
        )

    # LINEAGE-AGREE cases with schema-aware lineage runner
    agreement_results: list[base.CaseResult] = []
    try:
        t01_expected = base.independent_scalar(base.DATA_D0, "SELECT SUM(amount * 2) FROM t")
        agreement_results.append(
            run_lineage_agreement(
                compiler,
                "LINEAGE-AGREE-T01",
                expected=t01_expected,
                inline_source=base.LINEAGE_SPECS["LINEAGE-T01"]["query"],
                source_a="from t\nderive {amount = amount * 2}\n",
                source_b="from mid\naggregate {s = sum amount}\n",
                extra_sql="",
                lineage_spec=base.LINEAGE_SPECS["LINEAGE-T01"],
                lineage_tables=t_catalog(),
            )
        )
        join_expected = base.independent_scalar(
            base.DATA_D0, base.JOIN_INNER_SQL, base.JOIN_INNER_EXTRA
        )
        agreement_results.append(
            run_lineage_agreement(
                compiler,
                "LINEAGE-AGREE-JOIN",
                expected=join_expected,
                inline_source=base.LINEAGE_SPECS["LINEAGE-JOIN"]["query"],
                source_a="from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
                source_b="from mid\naggregate {s = sum amount}\n",
                extra_sql=base.JOIN_INNER_EXTRA,
                lineage_spec=base.LINEAGE_SPECS["LINEAGE-JOIN"],
                lineage_tables=tu_catalog(),
            )
        )
    except Exception as exc:
        compiler.adapter_errors.append(
            f"LINEAGE-AGREE execution raised {type(exc).__name__}: {exc}"
        )

    extra_results = run_extra_suite(compiler, bin_path)
    cli_results = run_cli_diagnostics(bin_path)
    all_extra = extra_results + cli_results

    # Batch 1B Round 2 permanent regressions (derive / JOIN / JSON / B03-D mutations).
    try:
        round2_derive_results, round2_derive_stats = run_round2_derive_suite(compiler)
    except Exception as exc:
        round2_derive_results = [
            CheckResult(
                "R2-DERIVE-HARNESS-ERROR",
                "r2-derive-matrix",
                False,
                f"derive suite raised {type(exc).__name__}: {exc}",
            )
        ]
        round2_derive_stats = {
            "attempted": 0,
            "passed": 0,
            "failed": 0,
            "unsupported": 0,
            "not_run": 0,
            "harness_errors": 1,
            "error": str(exc),
        }
    try:
        round2_join_results = run_round2_join_suite(compiler)
    except Exception as exc:
        round2_join_results = [
            CheckResult(
                "R2-JOIN-HARNESS-ERROR",
                "r2-join",
                False,
                f"join suite raised {type(exc).__name__}: {exc}",
            )
        ]
    try:
        round2_json_results = run_round2_json_suite(bin_path)
    except Exception as exc:
        round2_json_results = [
            CheckResult(
                "R2-JSON-HARNESS-ERROR",
                "r2-json",
                False,
                f"json suite raised {type(exc).__name__}: {exc}",
            )
        ]
    round2_derive_metamorphic = [
        r for r in round2_derive_results if r.section in ("r2-derive-matrix", "r2-derive-metamorphic", "r2-lineage")
    ]
    round2_b03d_mutations = b03d_negative_mutation_checks()
    round2_results = (
        round2_derive_results
        + round2_join_results
        + round2_json_results
        + round2_b03d_mutations
    )
    round2_failures = [r.to_json() for r in round2_results if not r.passed]

    # Batch 1B Round 3 permanent regressions (field binding provenance).
    try:
        round3_results, round3_stats = run_round3_all(compiler, bin_path)
    except Exception as exc:
        round3_results = [
            CheckResult(
                "R3-MAIN-HARNESS-ERROR",
                "r3-harness",
                False,
                f"round3 suite raised {type(exc).__name__}: {exc}",
            )
        ]
        round3_stats = {
            "attempted": 0,
            "passed": 0,
            "failed": 1,
            "unsupported": 0,
            "not_run": 0,
            "harness_errors": 1,
        }
    round3_failures = [r.to_json() for r in round3_results if not r.passed]
    round3_section_counts = Counter(r.section for r in round3_results)
    round3_ok = not round3_failures and round3_stats.get("harness_errors", 0) == 0

    # Batch 1B Round 4 permanent regressions (stage-entry authority and qualified lifecycle).
    try:
        round4_results, round4_stats = run_round4_all(compiler, bin_path)
    except Exception as exc:
        round4_results = [
            CheckResult(
                "R4-MAIN-HARNESS-ERROR",
                "r4-harness",
                False,
                f"round4 suite raised {type(exc).__name__}: {exc}",
                notes={"real_db": False, "execution_status": "harness_error"},
            )
        ]
        round4_stats = {
            "attempted": 1,
            "passed": 0,
            "failed": 0,
            "unsupported": 0,
            "not_run": 0,
            "harness_errors": 1,
            "sections": {"r4-harness": 1},
            "integrity_ok": False,
        }
    round4_failures = [r.to_json() for r in round4_results if not r.passed]
    round4_section_counts = Counter(r.section for r in round4_results)
    round4_ok = (
        not round4_failures
        and round4_stats.get("harness_errors", 0) == 0
        and round4_stats.get("integrity_ok", False)
    )

    # Batch 1B Round 5A relation-scope / per-slot source lifetime regressions.
    try:
        round5a_results = source_scope_model.run_round5a_all(compiler, str(bin_path))
        round5a_stats = source_scope_model.summarize_round5a(round5a_results)
    except Exception as exc:
        round5a_results = [
            source_scope_model.R5Result(
                "R5A-MAIN-HARNESS-ERROR", "r5a-harness", False,
                f"round5a suite raised {type(exc).__name__}: {exc}",
                notes={"real_db": False, "execution_status": "harness_error"},
            )
        ]
        round5a_stats = {"attempted": 1, "passed": 0, "failed": 1, "unsupported": 0, "not_run": 0,
                         "harness_errors": 1, "sections": {"r5a-harness": 1}, "integrity_ok": False}
    round5a_failures = [r.to_json() for r in round5a_results if not r.passed]
    round5a_ok = (
        not round5a_failures
        and round5a_stats.get("harness_errors", 0) == 0
        and round5a_stats.get("integrity_ok", False)
    )

    # Batch 1B Round 5A Round 2 permanent / multi-instance / RQ / lineage / injection suites.
    (
        round5a_r2_results,
        round5a_r2_stats,
        round5a_r2_failures,
        round5a_r2_ok,
    ) = _run_round5a_r2_suite(compiler, bin_path)
    round5a_r3_results, round5a_r3_stats, round5a_r3_failures, round5a_r3_ok = _run_round5a_r3_suite(
        compiler, bin_path
    )
    round5b_results, round5b_stats, round5b_failures, round5b_ok = _run_round5b_suite(
        compiler, bin_path
    )
    try:
        batch1b_closure_payload = closure_suite.run_closure_all(str(bin_path))
    except Exception as exc:
        batch1b_closure_payload = {
            "suite": closure_suite.SUITE_NAME,
            "cli_path": str(bin_path),
            "cli_sha256": bin_sha,
            "ok": False,
            "all_ok": False,
            "exit_code": 1,
            "harness_error": f"{type(exc).__name__}: {exc}",
            "failures": [{
                "case_id": "CLOSURE-MAIN-HARNESS-ERROR",
                "section": "harness",
                "detail": f"{type(exc).__name__}: {exc}",
            }],
        }
    batch1b_closure_ok = bool(batch1b_closure_payload.get("ok"))

    result_by_id: dict[str, base.CaseResult] = {}
    for result in matrix_results + mid_results + b03_results + agreement_results:
        result_by_id[result.case_id] = result

    clearing, clearing_summary = build_clearing(compiler, baseline_doc, result_by_id)

    matrix_status = Counter(r.status.value for r in matrix_results)
    mid_status = Counter(r.status.value for r in mid_results)
    matrix_failures = [
        {
            "case_id": cid,
            "status": next(r.status.value for r in matrix_results if r.case_id == cid),
            "audit": matrix_audits.get(cid),
        }
        for cid in [r.case_id for r in matrix_results]
        if not (
            next(r.status for r in matrix_results if r.case_id == cid) is base.Status.MATCH
            and matrix_audits.get(cid, {}).get("ok", False)
        )
    ]
    mid_failures = [
        {
            "case_id": r.case_id,
            "status": r.status.value,
            "detail": r.detail,
            "audit": mid_audits.get(r.case_id),
        }
        for r in mid_results
        if not (r.status is base.Status.MATCH and mid_audits.get(r.case_id, {}).get("ok", False))
    ]
    matrix_audit_fail_count = sum(
        1 for a in matrix_audits.values() if not a.get("ok", False)
    )
    plain_consumer_checked = sum(
        1
        for cid, a in matrix_audits.items()
        if cid.split("-")[-1] in ("VIEW", "CTAS")
        and a.get("method") in ("VIEW", "CTAS")
    )
    plain_consumer_fail = sum(
        1
        for cid, a in matrix_audits.items()
        if cid.split("-")[-1] in ("VIEW", "CTAS")
        and a.get("method") in ("VIEW", "CTAS")
        and a.get("plain_consumer_ok") is False
    )

    extra_failures = [r.to_json() for r in all_extra if not r.passed]

    clearing_fatal = [
        item
        for item in clearing
        if item["classification"] in ("STILL_FAILING", "NOT_EXECUTED")
    ]
    clearing_review = [
        item for item in clearing if item["classification"] == "CONTRACT_REVIEW_REQUIRED"
    ]
    clearing_fixed = [
        item for item in clearing if item["classification"] == "FIXED_WITH_SCHEMA"
    ]
    b03d_contract_items = [
        item for item in clearing if item["case_id"] in B03D_APPROVED_IDS
    ]
    b03d_contract_ok = len(b03d_contract_items) == 4 and all(
        item["classification"] == "FIXED_WITH_SCHEMA"
        and item.get("frozen_result_status") == "SHAPE_MISMATCH"
        and item.get("contract_basis") == B03D_CONTRACT_BASIS
        and item.get("schema_contract_status") == "MATCH"
        for item in b03d_contract_items
    )
    category_counts = clearing_summary["by_category"]
    expected_category_counts = {
        "B03A": 2,
        "B03B": 4,
        "B03C": 4,
        "B03D": 8,
        "LINEAGE-AGREE": 2,
        "matrix": 152,
        "mid": 32,
    }
    category_counts_ok = category_counts == expected_category_counts
    clearing_ok = (
        clearing_summary["total"] == 204
        and not clearing_fatal
        and not clearing_review
        and len(clearing_fixed) == 204
        and category_counts_ok
        and b03d_contract_ok
    )
    matrix_ok = (
        len(matrix_results) == 640
        and matrix_status.get("MATCH", 0) == 640
        and matrix_audit_fail_count == 0
    )
    mid_ok = (
        len(mid_results) == 64
        and mid_status.get("MATCH", 0) == 64
        and not mid_failures
    )
    extra_ok = not extra_failures
    round2_ok = not round2_failures
    adapter_ok = not compiler.adapter_errors
    default_overall = _compute_round5a_r3_overall({
        "matrix_ok": matrix_ok,
        "mid_ok": mid_ok,
        "clearing_ok": clearing_ok,
        "extra_ok": extra_ok,
        "round2_ok": round2_ok,
        "round3_ok": round3_ok,
        "round4_ok": round4_ok,
        "round5a_ok": round5a_ok,
        "round5a_r2_ok": round5a_r2_ok,
        "round5a_r3_ok": round5a_r3_ok,
        "round5b_ok": round5b_ok,
        "batch1b_closure_ok": batch1b_closure_ok,
        "adapter_ok": adapter_ok,
    })
    all_ok = bool(default_overall["all_ok"])
    _emit_round5a_r3_stdout(round5a_r3_stats, round5a_r3_failures, round5a_r3_ok)
    _emit_round5b_stdout(round5b_stats, round5b_failures, round5b_ok)
    _emit_batch1b_closure_stdout(batch1b_closure_payload, batch1b_closure_ok)

    print("Batch 1B schema-aware acceptance (Channel C)")
    print(f"  candidate CLI: {bin_path}")
    print(f"  CLI sha256: {bin_sha}")
    print(f"  sqlite: {sqlite3.sqlite_version}")
    print(f"  compiler calls: requests={compiler.requests} subprocess={compiler.subprocess_calls} cache_entries={len(compiler.cache)}")
    print(f"Schema-aware matrix (640): status={dict(sorted(matrix_status.items()))}")
    print(f"  matrix audits ok: {len(matrix_audits) - matrix_audit_fail_count}/{len(matrix_audits)}")
    print(f"  schema-unaware downstream consumer checks (VIEW/CTAS): {plain_consumer_checked - plain_consumer_fail}/{plain_consumer_checked} ok")
    if matrix_failures:
        for item in matrix_failures[:10]:
            print(f"  MATRIX FAIL {item['case_id']}: {item['status']} {item['audit']}")
    print(f"Schema-aware mid (64): status={dict(sorted(mid_status.items()))}")
    if mid_failures:
        for item in mid_failures[:10]:
            print(f"  MID FAIL {item['case_id']}: {item['status']} {item['detail']}")
    print("B03 204-item clearing:")
    print(f"  total={clearing_summary['total']} by_classification={clearing_summary['by_classification']}")
    print(f"  by_category={clearing_summary['by_category']}")
    print(f"  by_category_classification={clearing_summary['by_category_classification']}")
    if clearing_review:
        for item in clearing_review:
            print(f"  CONTRACT_REVIEW_REQUIRED {item['case_id']}: {item['detail']}")
    if clearing_fatal:
        for item in clearing_fatal[:20]:
            print(f"  NON-FIXED {item['case_id']} [{item['category']}] {item['classification']}: {item['detail']}")
    print(f"Extra root-cause + diagnostic checks: {len(all_extra) - len(extra_failures)}/{len(all_extra)} passed")
    if extra_failures:
        for item in extra_failures[:20]:
            print(f"  EXTRA FAIL {item['case_id']}: {item['detail']}")
    print("Round 2 permanent regressions:")
    print(f"  derive matrix stats: {round2_derive_stats}")
    section_counts = Counter(r.section for r in round2_results)
    print(f"  sections: {dict(sorted(section_counts.items()))}")
    print(f"  total: {len(round2_results) - len(round2_failures)}/{len(round2_results)} passed")
    if round2_failures:
        for item in round2_failures[:30]:
            print(f"  R2 FAIL {item['case_id']}: {item['detail']}")
    print("Round 3 field-binding provenance permanent regressions:")
    print(f"  stats: {round3_stats}")
    print(f"  sections: {dict(sorted(round3_section_counts.items()))}")
    print(
        f"  total: {len(round3_results) - len(round3_failures)}/{len(round3_results)} passed"
    )
    if round3_failures:
        for item in round3_failures[:30]:
            print(f"  R3 FAIL {item['case_id']}: {item['detail']}")
    print("Round 4 stage-entry authority and qualified source lifetime regressions:")
    print(f"  stats: {round4_stats}")
    print(f"  sections: {dict(sorted(round4_section_counts.items()))}")
    print(
        f"  total: {len(round4_results) - len(round4_failures)}/{len(round4_results)} passed"
    )
    if round4_failures:
        for item in round4_failures[:30]:
            print(f"  R4 FAIL {item['case_id']}: {item['detail']}")
    print("Round 5A relation-scope and per-slot source-lifetime regressions:")
    print(f"  stats: {round5a_stats}")
    print(f"  total: {len(round5a_results) - len(round5a_failures)}/{len(round5a_results)} passed")
    if round5a_failures:
        for item in round5a_failures[:30]:
            print(f"  R5A FAIL {item['case_id']}: {item['detail']}")
    print(
        "Round 5A Round 2 permanent / multi-instance / RQ / lineage / "
        "injection / coverage regressions:"
    )
    _emit_round5a_r2_stdout(round5a_r2_stats, round5a_r2_failures, round5a_r2_ok)
    if compiler.adapter_errors:
        print(f"Adapter errors: {len(compiler.adapter_errors)}")
        for msg in compiler.adapter_errors[:10]:
            print(f"  {msg}")
    print(
        "SCHEMA-AWARE ACCEPTANCE: "
        + ("PASS" if all_ok else "FAIL")
        + " (suite result only; not a final release declaration)"
    )

    report_path = Path(args.report) if args.report else (REPO_ROOT / "_build" / "batch1b-r5b-schema-report.json")
    _main_role = _protected_report_role(report_path)
    if _main_role is not None:
        print(
            "error: refusing to overwrite "
            + _protected_report_message(report_path, _main_role),
            file=sys.stderr,
        )
        return 2
    char5b_for_default = dict(round5a_r2_stats.get("characterization_5b", {}) or {})
    char5b_for_default["scope_note_5b"] = (
        "Legacy observation-only characterization (historical traceability only). "
        "Formal Round 5B adjudicated verdicts are in round5b.original_14_table."
    )
    char5b_for_default["formal_5b_report_ref"] = "round5b.original_14_table"
    r5b_full_payload = r5b_suite.build_round5b_report_payload(
        round5b_results, round5b_stats, str(bin_path)
    )
    try:
        report_path.parent.mkdir(parents=True, exist_ok=True)
        side_paths = _write_r3_side_reports(
            round5a_r3_results, round5a_r3_stats, round5a_r3_ok, bin_path,
            report_path=report_path,
        )
        r5b_inj_path = report_path.parent / f"{report_path.stem}-r5b-injection-report.json"
        _r5b_side_role = _protected_report_role(r5b_inj_path)
        if _r5b_side_role is not None:
            print(
                "error: refusing to overwrite "
                + _protected_report_message(r5b_inj_path, _r5b_side_role)
                + " (derived R5B injection side report)",
                file=sys.stderr,
            )
            return 2
        _write_json_utf8(
            r5b_inj_path,
            r5b_suite.build_round5b_injection_report_payload(
                round5b_results, round5b_stats, str(bin_path)
            ),
        )
        side_paths = list(side_paths) + [str(r5b_inj_path)]
        report = {
            "suite": "batch1b-sqlite-schema-identity",
            "mode": "default-full",
            "python_version": platform.python_version(),
            "verifier_files_sha256": r5a_r3_suite.verifier_sha_map(),
            "cli_path": str(bin_path),
            "cli_sha256": bin_sha,
            "sqlite_version": sqlite3.sqlite_version,
            "compiler_calls": {
                "requests": compiler.requests,
                "subprocess_calls": compiler.subprocess_calls,
                "cache_entries": len(compiler.cache),
            },
            "matrix": {
                "count": len(matrix_results),
                "status_counts": dict(sorted(matrix_status.items())),
                "audit_failures": matrix_audit_fail_count,
                "plain_consumer_checked": plain_consumer_checked,
                "plain_consumer_failures": plain_consumer_fail,
                "failures": matrix_failures,
                "results": [r.to_json() for r in matrix_results],
                "audits": matrix_audits,
            },
            "mid": {
                "count": len(mid_results),
                "status_counts": dict(sorted(mid_status.items())),
                "failures": mid_failures,
                "results": [r.to_json() for r in mid_results],
                "audits": mid_audits,
            },
            "b03_clearing": {
                "summary": clearing_summary,
                "items": clearing,
                "special_results": [r.to_json() for r in b03_results],
                "lineage_agreement_results": [r.to_json() for r in agreement_results],
            },
            "extra_root_cause": {
                "count": len(all_extra),
                "passed": len(all_extra) - len(extra_failures),
                "failures": extra_failures,
                "results": [r.to_json() for r in all_extra],
            },
            "round2_permanent_regressions": {
                "total": len(round2_results),
                "passed": len(round2_results) - len(round2_failures),
                "failures": round2_failures,
                "sections": dict(sorted(section_counts.items())),
                "derive_matrix_stats": round2_derive_stats,
                "b03d_contract_basis": B03D_CONTRACT_BASIS,
                "b03d_contract_items": b03d_contract_items,
                "b03d_negative_mutations": [
                    r.to_json() for r in round2_results if r.section == "b03d-negative-mutation"
                ],
                "results": [r.to_json() for r in round2_results],
            },
            "round3_permanent_regressions": {
                "total": len(round3_results),
                "passed": len(round3_results) - len(round3_failures),
                "failed": len(round3_failures),
                "stats": round3_stats,
                "sections": dict(sorted(round3_section_counts.items())),
                "mixed_matrix_stats": round3_stats.get("mixed_matrix_stats", {}),
                "mixed_cross_schema_stats": round3_stats.get("mixed_cross_schema_stats", {}),
                "mandatory_case_count": round3_stats.get("mandatory_case_count", 0),
                "failures": round3_failures,
                "results": [r.to_json() for r in round3_results],
            },
            "round4_permanent_regressions": {
                "total": len(round4_results),
                "passed": len(round4_results) - len(round4_failures),
                "failed": len(round4_failures),
                "stats": round4_stats,
                "sections": dict(sorted(round4_section_counts.items())),
                "core_matrix": round4_stats.get("core_matrix", {}),
                "real_db_sql_execution": round4_stats.get("real_db_sql_execution", {}),
                "mandatory_case_count": round4_stats.get("mandatory_case_count", 0),
                "integrity_ok": round4_stats.get("integrity_ok", False),
                "failures": round4_failures,
                "results": [r.to_json() for r in round4_results],
            },
            "round5a_permanent_regressions": {
                "total": len(round5a_results),
                "passed": len(round5a_results) - len(round5a_failures),
                "failed": len(round5a_failures),
                "stats": round5a_stats,
                "sections": round5a_stats.get("sections", {}),
                "integrity_ok": round5a_stats.get("integrity_ok", False),
                "failures": round5a_failures,
                "results": [r.to_json() for r in round5a_results],
            },
            "round5a_r2": _build_round5a_r2_payload(
                round5a_r2_results,
                round5a_r2_stats,
                round5a_r2_failures,
                round5a_r2_ok,
                bin_path,
                bin_sha,
            ),
            "round5a_r2_permanent_regressions": {
                "total": round5a_r2_stats.get("attempted"),
                "passed": round5a_r2_stats.get("passed"),
                "failed": round5a_r2_stats.get("failed"),
                "stats": round5a_r2_stats,
                "sections": round5a_r2_stats.get("sections", {}),
                "integrity_ok": round5a_r2_stats.get("integrity_ok", False),
                "counts_ok": round5a_r2_stats.get("counts_ok", False),
                "characterization_5b": char5b_for_default,
                "failures": round5a_r2_failures,
            },
            "round5a_r3": _build_round5a_r3_payload(
                round5a_r3_results,
                round5a_r3_stats,
                round5a_r3_failures,
                round5a_r3_ok,
                bin_path,
                bin_sha,
            ),
            "round5a_r3_permanent_regressions": {
                "total": round5a_r3_stats.get("attempted"),
                "passed": round5a_r3_stats.get("passed"),
                "failed": round5a_r3_stats.get("failed"),
                "stats": round5a_r3_stats,
                "sections": round5a_r3_stats.get("sections", {}),
                "integrity_ok": round5a_r3_stats.get("integrity_ok", False),
                "counts_ok": round5a_r3_stats.get("counts_ok", False),
                "failures": round5a_r3_failures,
            },
            "round5b": r5b_full_payload,
            "round5b_permanent_regressions": {
                "total": round5b_stats.get("attempted"),
                "passed": round5b_stats.get("passed"),
                "failed": round5b_stats.get("failed"),
                "sections": round5b_stats.get("sections", {}),
                "integrity_ok": round5b_stats.get("integrity_ok", False),
                "counts_ok": round5b_stats.get("counts_ok", False),
                "ok": round5b_ok,
                "original_14_table": r5b_full_payload.get("original_14_table", []),
                "failures": round5b_failures,
            },
            "batch1b_closure": batch1b_closure_payload,
            "injection_and_historical_report_files": side_paths,
            "adapter_errors": compiler.adapter_errors,
            "derived_schemas": compiler.derived_schemas[:200],
            "overall": default_overall,
        }
        report_path.write_text(
            json.dumps(json_safe(report), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        print(f"Report written: {report_path}")
    except OSError as exc:
        print(f"REPORT ERROR: {exc}", file=sys.stderr)
        return 2

    return int(default_overall["exit_code"])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
