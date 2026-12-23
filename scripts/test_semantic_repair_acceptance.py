#!/usr/bin/env python3
"""Batch 1A Round 3 positive repair-injection (RI) and end-to-end scenarios.

Injects independently constructed *correct* SQL through in-memory compiler
adapters, then executes it on real SQLite, the real case runners, the real
semantic evaluators, the real baseline comparator and the real run-level
verdict.  Production compiler sources and the frozen baseline are never
modified.  Every injected result is marked SIMULATED and is kept strictly
separate from the real 801-case production statistics.
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
import copy
import json
import os
import sqlite3
import subprocess
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import test_sqlite_column_identity as T  # noqa: E402


# ---------------------------------------------------------------------------
# Independent repaired SQL (constructed from tested table schemas and the
# semantic contract, never from current compiler output)
# ---------------------------------------------------------------------------


MID_REPAIR_SQL = {
    "T01": "SELECT id, amount * 2 AS amount, dept FROM t",
    "T02": "SELECT id, 100 AS amount, dept FROM t",
    "T03": "SELECT id, (amount + 2) * 2 AS amount, dept FROM t",
    "T04": "SELECT id, -amount AS amount, dept FROM t",
    "T05": (
        "SELECT id, CASE WHEN amount > 5 THEN 8 ELSE 2 END AS amount, dept FROM t"
    ),
    "T06": "SELECT id, amount AS _expr_0, dept, id AS amount FROM t",
    "T07": (
        "WITH ranked AS ("
        "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS amount, dept FROM t"
        ") SELECT id, amount, dept FROM ranked WHERE amount > 0"
    ),
    "T08": (
        "WITH calc AS ("
        "SELECT id, LAG(amount) OVER (ORDER BY id) AS amount, dept FROM t"
        ") SELECT id, amount, dept FROM calc WHERE id > 0"
    ),
}

BASE_CTE_BODY = {
    "T01": "SELECT id, dept, amount * 2 AS amount FROM t",
    "T02": "SELECT id, dept, 100 AS amount FROM t",
    "T03": "SELECT id, dept, (amount + 2) * 2 AS amount FROM t",
    "T04": "SELECT id, dept, -amount AS amount FROM t",
    "T05": "SELECT id, dept, CASE WHEN amount > 5 THEN 8 ELSE 2 END AS amount FROM t",
    "T06": "SELECT id, dept, id AS amount FROM t",
    "T07": (
        "SELECT id, dept, amount FROM ("
        "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS amount, dept FROM t"
        ") WHERE amount > 0"
    ),
    "T08": (
        "SELECT id, dept, amount FROM ("
        "SELECT id, LAG(amount) OVER (ORDER BY id) AS amount, dept FROM t"
        ") WHERE id > 0"
    ),
}

CONSUMER_MID_SQL = {
    "C01": "SELECT id, amount FROM mid",
    "C02": "SELECT id, amount FROM mid WHERE amount > 4",
    "C03": "SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
    "C04": "SELECT id, amount FROM mid ORDER BY amount, id LIMIT 2",
    "C05": "SELECT dept, COALESCE(SUM(amount), 0) AS s FROM mid GROUP BY dept",
}

INNER_JOIN_MID = (
    "SELECT t.id AS id, u.amount AS amount, t.dept AS dept "
    "FROM t JOIN u ON t.id = u.k"
)
LEFT_JOIN_MID = (
    "SELECT t.id AS id, u.amount AS amount, t.dept AS dept "
    "FROM t LEFT JOIN u ON t.id = u.k"
)
CONTROL_JOIN_MID = (
    "SELECT t.id AS id, t.amount AS amount, t.dept AS dept, u.amount AS new_amount "
    "FROM t JOIN u ON t.id = u.k"
)
B03_Q1_SQL = "SELECT id, ROW_NUMBER() OVER (ORDER BY id) AS r FROM t"
B03_Q2_SQL = (
    "WITH s AS ("
    "SELECT id, ROW_NUMBER() OVER (ORDER BY id DESC) AS r FROM a WHERE r > 0"
    ") SELECT id, r FROM s WHERE r = 1"
)
B03_Q3_SQL = "SELECT id, r FROM b WHERE r = 1"


def _consumer_suffix(source: str) -> str | None:
    matches = [
        c.code
        for c in T.CONSUMERS
        if source.rstrip().endswith(c.prql.rstrip())
    ]
    if not matches:
        return None
    return max(matches, key=lambda code: len(T.C_BY_CODE[code].prql))


def _tcode_in(source: str) -> str | None:
    matches = [t.code for t in T.T_OPS if t.prql in source]
    if not matches:
        return None
    return max(matches, key=lambda code: len(T.T_BY_CODE[code].prql))


def inline_repair_sql(tcode: str, ccode: str) -> str:
    body = BASE_CTE_BODY[tcode]
    if ccode == "C01":
        return f"WITH base AS ({body}) SELECT id, amount FROM base"
    if ccode == "C02":
        return f"WITH base AS ({body}) SELECT id, amount FROM base WHERE amount > 4"
    if ccode == "C03":
        return f"WITH base AS ({body}) SELECT COALESCE(SUM(amount), 0) AS s FROM base"
    if ccode == "C04":
        return (
            f"WITH base AS ({body}) "
            "SELECT id, amount FROM base ORDER BY amount, id LIMIT 2"
        )
    if ccode == "C05":
        return (
            f"WITH base AS ({body}) "
            "SELECT dept, COALESCE(SUM(amount), 0) AS s FROM base GROUP BY dept"
        )
    raise KeyError(ccode)


def dispatch_repair_sql(source: str, dialect: str = "sql.sqlite") -> str:
    """Map a known case's PRQL compilation request to independent correct SQL."""
    if source.startswith("from mid\n"):
        if "new_amount" in source:
            return "SELECT COALESCE(SUM(new_amount), 0) AS s FROM mid"
        if "group dept" in source:
            return "SELECT dept, COALESCE(SUM(amount), 0) AS s FROM mid GROUP BY dept"
        if "aggregate {s = sum amount}" in source:
            return "SELECT COALESCE(SUM(amount), 0) AS s FROM mid"
        if "filter amount > 4" in source:
            return "SELECT id, amount FROM mid WHERE amount > 4"
        if "sort {amount, id}" in source and "take 2" in source:
            return "SELECT id, amount FROM mid ORDER BY amount, id LIMIT 2"
        if "select {id, amount}" in source:
            return "SELECT id, amount FROM mid"
        raise KeyError(f"repair dispatch has no mid SQL for source: {source!r}")
    if source.startswith("from a\n") and "row_number" in source:
        return B03_Q2_SQL
    if source.startswith("from b\n"):
        return B03_Q3_SQL
    if "derive {r = row_number this}" in source and "select {id, r}" in source and "sort {-id}" not in source:
        return B03_Q1_SQL
    if "join side:left" in source:
        if "aggregate" in source:
            return f"WITH base AS ({LEFT_JOIN_MID}) SELECT COALESCE(SUM(amount), 0) AS s FROM base"
        return LEFT_JOIN_MID
    if "select {t.id, t.amount" in source:
        return CONTROL_JOIN_MID
    if "join u (t.id == u.k)" in source:
        if "aggregate" in source:
            return f"WITH base AS ({INNER_JOIN_MID}) SELECT COALESCE(SUM(amount), 0) AS s FROM base"
        return INNER_JOIN_MID
    tcode = _tcode_in(source)
    if tcode is not None:
        stripped = source.rstrip()
        ends_with_mid_sql = stripped.endswith(T.T_BY_CODE[tcode].prql.rstrip())
        ccode = None if ends_with_mid_sql else _consumer_suffix(source)
        if ccode is not None:
            return inline_repair_sql(tcode, ccode)
        return MID_REPAIR_SQL[tcode]
    raise KeyError(f"repair dispatch has no SQL for source: {source!r}")


class RepairCompiler:
    """In-memory compiler adapter returning independent repaired SQL."""

    def __init__(self, bin_path: Path) -> None:
        self.bin_path = bin_path
        self.calls = 0

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        self.calls += 1
        try:
            sql = dispatch_repair_sql(source, dialect)
        except KeyError:
            return T.CompileOutcome(1, "", "repair dispatch: unsupported source", False)
        return T.CompileOutcome(0, sql, "", False)


class FixedSQLCompiler:
    def __init__(self, sql: str, bin_path: Path) -> None:
        self.sql = sql
        self.bin_path = bin_path

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        return T.CompileOutcome(0, self.sql, "", False)


class State:
    bin_path: Path
    compiler: T.Compiler
    repair: RepairCompiler
    inventory: dict[str, str]
    obligations: dict[str, str]
    baseline: dict
    baseline_sha: str
    seed_results: list[T.CaseResult]
    open_matrix_results: list[T.CaseResult]
    open_mid_results: list[T.CaseResult]
    b03_results: list[T.CaseResult]


STATE = State()


def check(cond: bool, message: str) -> None:
    if not cond:
        raise AssertionError(message)


def by_id(results: list[T.CaseResult], case_id: str) -> T.CaseResult:
    for res in results:
        if res.case_id == case_id:
            return res
    raise AssertionError(f"case not found: {case_id}")


def replace_results(
    results: list[T.CaseResult], replacements: list[T.CaseResult]
) -> list[T.CaseResult]:
    repl = {r.case_id: r for r in replacements}
    out = [repl.get(r.case_id, r) for r in results]
    known = {r.case_id for r in results}
    for r in replacements:
        check(r.case_id in known, f"cannot replace unknown case {r.case_id}")
    return out


def eval_full(
    results: list[T.CaseResult],
    *,
    mode: str = "baseline",
    baseline: dict | None = None,
    require_prqlc: bool = False,
):
    base = STATE.baseline if baseline is None else baseline
    return T.evaluate_run(
        results,
        mode=mode,
        inventory_map=STATE.inventory,
        obligations=STATE.obligations,
        baseline=base if mode == "baseline" else None,
        partial=False,
        require_prqlc=require_prqlc,
        upstream_available=False,
    )


def eval_partial(
    results: list[T.CaseResult],
    ids: list[str],
    *,
    mode: str = "strict",
    baseline: dict | None = None,
):
    inv = {cid: STATE.inventory[cid] for cid in ids}
    obl = {cid: STATE.obligations[cid] for cid in ids}
    base = STATE.baseline if baseline is None else baseline
    return T.evaluate_run(
        results,
        mode=mode,
        inventory_map=inv,
        obligations=obl,
        baseline=base if mode == "baseline" else None,
        partial=True,
        upstream_available=False,
    )


def repair_matrix_case(
    ds: str, state: str, tcode: str, ccode: str, method: str
) -> T.CaseResult:
    return T.run_matrix_case(
        STATE.repair,
        ds,
        T.DATASETS[ds],
        state,
        T.T_BY_CODE[tcode],
        T.C_BY_CODE[ccode],
        method,
    )


def repair_mid_case(ds: str, state: str, tcode: str, method: str) -> T.CaseResult:
    return T.run_mid_case(
        STATE.repair, ds, T.DATASETS[ds], state, T.T_BY_CODE[tcode], method
    )


def fixed_mid_case(sql: str, state: str, tcode: str, method: str = "VIEW") -> T.CaseResult:
    return T.run_mid_case(
        FixedSQLCompiler(sql, STATE.bin_path),
        "D0",
        T.DATA_D0,
        state,
        T.T_BY_CODE[tcode],
        method,
    )


def mark_simulated(results: list[T.CaseResult]) -> list[T.CaseResult]:
    out = []
    for res in results:
        clone = copy.deepcopy(res)
        clone.notes = dict(clone.notes)
        clone.notes["simulated"] = True
        clone.notes["repair_injection"] = "SIMULATED_INDEPENDENT_SQL"
        out.append(clone)
    return out


TESTS: list[tuple[str, str, str, object]] = []


def ri(code: str, title: str, category: str):
    def deco(fn):
        TESTS.append((code, title, category, fn))
        return fn

    return deco


# ---------------------------------------------------------------------------
# RI-01 .. RI-15
# ---------------------------------------------------------------------------


@ri("RI-01", "ordinary multiplication coverage (D0/D1, OPEN/CLOSED, VIEW/CTAS)", "real SQLite repair injection")
def ri01():
    checked = []
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            for method in ("VIEW", "CTAS"):
                res = repair_mid_case(ds, state, "T01", method)
                check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
                check(res.notes["assessment"]["identity_ok"] is True, f"{res.case_id} identity not ok")
                checked.append(res.case_id)
    for method in ("VIEW", "CTAS", "INLINE", "LET"):
        res = repair_matrix_case("D0", "OPEN", "T01", "C03", method)
        check(res.status is T.Status.MATCH, f"D0 OPEN T01 C03 {method} got {res.status}: {res.detail}")
        check(res.observed["rows"] == [[60]], f"expected 60, got {res.observed}")
        checked.append(res.case_id)
    return f"{len(checked)} repaired mid/matrix cases MATCH (60 verified)"


@ri("RI-02", "constant overwrite (amount = 100)", "real SQLite repair injection")
def ri02():
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            res = repair_mid_case(ds, state, "T02", "VIEW")
            check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
    return "T02 D0/D1 OPEN/CLOSED repaired mid MATCH"


@ri("RI-03", "chained arithmetic overwrite ((amount + 2) * 2)", "real SQLite repair injection")
def ri03():
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            res = repair_mid_case(ds, state, "T03", "VIEW")
            check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
    return "T03 D0/D1 OPEN/CLOSED repaired mid MATCH"


@ri("RI-04", "unary negation overwrite (-amount)", "real SQLite repair injection")
def ri04():
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            res = repair_mid_case(ds, state, "T04", "VIEW")
            check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
    return "T04 D0/D1 OPEN/CLOSED repaired mid MATCH"


@ri("RI-05", "conditional CASE overwrite with NULL condition behavior", "real SQLite repair injection")
def ri05():
    d1 = repair_mid_case("D1", "OPEN", "T05", "VIEW")
    check(d1.status is T.Status.MATCH, f"D1 T05 got {d1.status}: {d1.detail}")
    check(
        d1.observed["rows"] == [[1, 2, "A"], [2, 2, None], [3, 2, None], [4, 2, "B"]],
        f"NULL condition expected ELSE 2, got {d1.observed['rows']}",
    )
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            res = repair_mid_case(ds, state, "T05", "VIEW")
            check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
    return "T05 NULL condition -> ELSE 2; D0/D1 OPEN/CLOSED MATCH"


@ri("RI-06", "explicit alias + preserved legal anonymous field (T06)", "real SQLite repair injection")
def ri06():
    checked = []
    for ds in ("D0", "D1"):
        for state in ("OPEN", "CLOSED"):
            for method in ("VIEW", "CTAS"):
                res = repair_mid_case(ds, state, "T06", method)
                check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
                check(
                    res.observed["columns"] == ["id", "_expr_0", "dept", "amount"],
                    f"{res.case_id} columns={res.observed['columns']}",
                )
                checked.append(res.case_id)
    no_anon = fixed_mid_case("SELECT id, id AS amount, dept FROM t", "CLOSED", "T06")
    check(no_anon.status is T.Status.SHAPE_MISMATCH, f"T06 without anonymous got {no_anon.status}")
    return (
        f"{len(checked)} T06 cases MATCH with preserved anonymous old amount; "
        "OPEN anonymous details remain linked to R01 adjudication"
    )


@ri("RI-07", "window ranking coverage without exposed helper columns", "real SQLite repair injection")
def ri07():
    res = repair_mid_case("D0", "OPEN", "T07", "VIEW")
    check(res.status is T.Status.MATCH, f"T07 got {res.status}: {res.detail}")
    check(
        res.observed["columns"] == ["id", "amount", "dept"],
        f"unexpected exposed helper columns: {res.observed['columns']}",
    )
    check(
        res.observed["rows"] == [[1, 1, "A"], [2, 2, "A"], [3, 3, "B"], [4, 4, "B"]],
        f"row_number values wrong: {res.observed['rows']}",
    )
    ctas = repair_mid_case("D0", "OPEN", "T07", "CTAS")
    check(ctas.status is T.Status.MATCH, f"T07 CTAS got {ctas.status}")
    return "T07 VIEW/CTAS MATCH with row_number values and no exposed old amount/helper"


@ri("RI-08", "LAG window coverage with first-row NULL preserved", "real SQLite repair injection")
def ri08():
    res = repair_mid_case("D0", "OPEN", "T08", "VIEW")
    check(res.status is T.Status.MATCH, f"T08 got {res.status}: {res.detail}")
    check(
        res.observed["columns"] == ["id", "amount", "dept"],
        f"unexpected exposed columns: {res.observed['columns']}",
    )
    check(res.observed["rows"][0][:2] == [1, None], f"first-row NULL lost: {res.observed['rows']}")
    check(
        [row[1] for row in res.observed["rows"]] == [None, 9, 2, 13],
        f"lag values wrong: {res.observed['rows']}",
    )
    d1 = repair_mid_case("D1", "OPEN", "T08", "VIEW")
    check(d1.status is T.Status.MATCH, f"D1 T08 got {d1.status}: {d1.detail}")
    return "T08 VIEW MATCH; first row NULL preserved, old amount not exposed"


@ri("RI-09", "ordinary field r re-ranked across materialized stages (B03-B)", "real SQLite repair injection")
def ri09():
    results = STATE.b03_results
    b_stage2 = by_id(results, "B03B-STAGE2-MID-VIEW")
    check(b_stage2.status is T.Status.MATCH, f"stage2 got {b_stage2.status}: {b_stage2.detail}")
    check(b_stage2.observed["columns"] == ["id", "r"], f"columns={b_stage2.observed['columns']}")
    check(b_stage2.observed["rows"] == [[5, 1]], f"stage2 rows={b_stage2.observed['rows']}")
    stage3 = by_id(results, "B03B-STAGE3-VIEW")
    check(stage3.status is T.Status.MATCH, f"stage3 got {stage3.status}: {stage3.detail}")
    check(stage3.observed["rows"] == [[5, 1]], f"stage3 rows={stage3.observed['rows']}")
    return "stage2 materialized (5,1); stage3 reads [(5,1)] and does not expose stale r"


@ri("RI-10", "JOIN amount source overwrite (inner join)", "real SQLite repair injection")
def ri10():
    mid = by_id(STATE.b03_results, "B03D-INNER-MID-VIEW")
    check(mid.status is T.Status.MATCH, f"inner join mid got {mid.status}: {mid.detail}")
    check(
        mid.observed["rows"] == [[1, 90, "A"], [2, 20, "A"], [3, 130, "B"], [4, 60, "B"]],
        f"inner join rows={mid.observed['rows']}",
    )
    inline = by_id(STATE.b03_results, "B03D-INNER-INLINE")
    check(inline.status is T.Status.MATCH, f"inner join inline got {inline.status}: {inline.detail}")
    check(inline.observed["rows"] == [[300]], f"expected aggregate 300, got {inline.observed}")
    return "amount bound to u.amount; independent aggregate 300"


@ri("RI-11", "LEFT JOIN NULL preservation", "real SQLite repair injection")
def ri11():
    mid = by_id(STATE.b03_results, "B03D-LEFT-MID-VIEW")
    check(mid.status is T.Status.MATCH, f"left join mid got {mid.status}: {mid.detail}")
    check(
        mid.observed["rows"] == [[1, 90, "A"], [2, 20, "A"], [3, 130, "B"], [4, None, "B"]],
        f"left join rows={mid.observed['rows']}",
    )
    inline = by_id(STATE.b03_results, "B03D-LEFT-INLINE")
    check(inline.status is T.Status.MATCH, f"left join inline got {inline.status}: {inline.detail}")
    check(inline.observed["rows"] == [[240]], f"left join NULL must not become 0: {inline.observed}")
    return "left row retained with NULL right amount; aggregate 240 (NULL ignored, not 0)"


@ri("RI-12", "correct single-row scalar aggregates accepted", "real SQLite repair injection")
def ri12():
    from_fixed = FixedSQLCompiler("SELECT 60 AS s", STATE.bin_path)
    st60 = T.run_compiled_scalar_stage(
        from_fixed, "ignored", T.DATA_D0, expected_name="s",
        allow_null=False, expected_types=(int,),
    )
    check(st60["status"] == "OK" and st60["value"] == 60, f"60 scalar: {st60}")
    st300 = T.run_compiled_scalar_stage(
        FixedSQLCompiler("SELECT 300 AS s", STATE.bin_path), "ignored", T.DATA_D0,
        expected_name="s", allow_null=False, expected_types=(int,),
    )
    check(st300["status"] == "OK" and st300["value"] == 300, f"300 scalar: {st300}")
    st_sum = T.run_compiled_scalar_stage(
        FixedSQLCompiler("SELECT SUM(amount * 2) AS s FROM t", STATE.bin_path),
        "ignored", T.DATA_D0, expected_name="s", allow_null=False, expected_types=(int,),
    )
    check(st_sum["status"] == "OK" and st_sum["value"] == 60, f"SUM scalar: {st_sum}")
    agreement = T.run_agreement_case(
        FixedSQLCompiler(
            "SELECT (SELECT SUM(amount * 2) FROM t) AS s", STATE.bin_path
        ),
        "LINEAGE-AGREE-T01",
        expected=60,
        inline_source="from t\nderive {amount = amount * 2}\naggregate {s = sum amount}\n",
        source_a="from t\nderive {amount = amount * 2}\n",
        source_b="from mid\naggregate {s = sum amount}\n",
        extra_sql="",
        lineage_spec=T.LINEAGE_SPECS["LINEAGE-T01"],
        lineage_runner=lambda source: (_valid_t01_doc(), "", ""),
    )
    check(agreement.status is T.Status.MATCH, f"agreement scalar got {agreement.status}: {agreement.detail}")
    return "SELECT 60 AS s / 300 AS s / computed SUM 60 accepted; agreement MATCH"


def _lsrc(tid, path, alias, column, role, ref_id):
    return {
        "kind": "extern_table",
        "table_id": tid,
        "table_ref_id": ref_id,
        "table_path": list(path),
        "table_alias": alias,
        "column": column,
        "is_wildcard": False,
        "role": role,
        "qualified_name": ".".join(path) + "." + column,
    }


def _valid_t01_doc() -> dict:
    return {
        "kind": "query_lineage",
        "source_tables": [
            {"kind": "extern_table", "table_id": 0, "path": ["t"], "name": "t"}
        ],
        "columns": [
            {
                "index": 0,
                "name": "s",
                "is_wildcard": False,
                "sources": [_lsrc(0, ["t"], "t", "amount", "direct", 0)],
                "transforms": ["derived", "aggregated"],
                "is_opaque": False,
                "is_incomplete": False,
            }
        ],
        "predicate_sources": [],
        "has_opaque_predicate": False,
        "is_incomplete": False,
    }


@ri("RI-13", "legitimate structured lineage accepted", "real CLI lineage + structure check")
def ri13():
    results = T.run_lineage_cases(
        STATE.bin_path, STATE.compiler
    )
    got = {r.case_id: r for r in results}
    for cid in ("LINEAGE-T01", "LINEAGE-JOIN"):
        check(got[cid].status is T.Status.MATCH, f"{cid} got {got[cid].status}: {got[cid].detail}")
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, T.LINEAGE_SPECS["LINEAGE-JOIN"]["query"])
    check(kind == "" and doc is not None, f"real join lineage failed: {err}")
    ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok, f"real join lineage contract rejected: {findings}")
    renum = copy.deepcopy(doc)
    swap = {0: 1, 1: 0}
    for table in renum["source_tables"]:
        table["table_id"] = swap[table["table_id"]]
    for col in renum["columns"]:
        for src in col["sources"]:
            src["table_id"] = swap[src["table_id"]]
            src["table_ref_id"] = swap[src["table_ref_id"]]
    for src in renum["predicate_sources"]:
        src["table_id"] = swap[src["table_id"]]
        src["table_ref_id"] = swap[src["table_ref_id"]]
    ok_renum, findings_renum = T.validate_lineage_doc(renum, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok_renum, f"consistent renumbering rejected: {findings_renum}")
    return "real T01/JOIN MATCH; consistent table-ID renumbering accepted"


@ri("RI-14", "distinct field names control group (x/xx)", "real CLI control + real SQLite")
def ri14():
    for cid in ("B04-04-MID-VIEW", "B04-04-MID-CTAS", "B04-04-VIEW", "B04-04-CTAS"):
        res = by_id(STATE.seed_results, cid)
        check(res.status is T.Status.MATCH, f"real control {cid} got {res.status}: {res.detail}")
    res = T.run_simple_query(
        FixedSQLCompiler("SELECT id AS x, amount AS xx FROM t", STATE.bin_path),
        "RI14-DISTINCT-NAMES", "repair", "ignored", T.DATA_D0,
        ("x", "xx"), [(1, 9), (2, 2), (3, 13), (4, 6)], False, "INV-06",
    )
    check(res.status is T.Status.MATCH, f"distinct-name query got {res.status}: {res.detail}")
    b04 = by_id(STATE.seed_results, "B04-01-MID-VIEW")
    check(
        b04.status is T.Status.COLUMN_IDENTITY_MISMATCH,
        f"real B04-01 must remain a known failure, got {b04.status}",
    )
    return "x/xx control MATCH; real B04-01 unchanged (not faked)"


@ri("RI-15", "semantically equivalent SQL forms accepted", "real SQLite repair injection")
def ri15():
    variants = [
        "SELECT id, amount * 2 AS amount, dept FROM t",
        "SELECT\n  id,\n  amount * 2 AS amount,\n  dept\nFROM t",
        "SELECT t.id, t.amount * 2 AS amount, t.dept FROM t",
        "SELECT x.id, x.amount * 2 AS amount, x.dept FROM t AS x",
        "WITH src AS (SELECT * FROM t) SELECT id, amount * 2 AS amount, dept FROM src",
        "SELECT id, (amount * 2) AS amount, dept FROM t",
        "SELECT id, /* doubled */ amount * 2 AS amount, dept FROM t",
    ]
    for sql in variants:
        res = fixed_mid_case(sql, "OPEN", "T01")
        check(res.status is T.Status.MATCH, f"equivalent SQL rejected: {sql!r} -> {res.status}: {res.detail}")
    probe_ok = T.verify_dialect_probe_shape(
        "SELECT t.id, 2 * t.amount AS amount, t.dept FROM t AS t", "A"
    )
    check(probe_ok["status"] == "STRUCTURE_VERIFIED", f"probe positive rejected: {probe_ok}")
    return f"{len(variants)} equivalent SQL forms MATCH (no text matching)"


# ---------------------------------------------------------------------------
# End-to-end scenarios B .. H
# ---------------------------------------------------------------------------


@ri("SCENARIO-B", "infix repair of D0-OPEN-T01-C03-VIEW: MATCH + UNEXPECTED_PASS", "real SQLite repair injection")
def scenario_b():
    cid = "D0-OPEN-T01-C03-VIEW"
    original = by_id(STATE.seed_results, cid)
    check(original.status is T.Status.VALUE_MISMATCH, f"precondition failed: {original.status}")
    check(original.observed["rows"] == [[30]], f"precondition observed: {original.observed}")
    repaired = repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")
    check(repaired.case_id == cid, f"unexpected id {repaired.case_id}")
    check(repaired.status is T.Status.MATCH, f"repaired got {repaired.status}: {repaired.detail}")
    check(repaired.observed["rows"] == [[60]], f"repaired observed={repaired.observed}")
    strict = eval_partial([repaired], [cid], mode="strict")
    check(strict.exit_code == 0, f"partial strict expected exit 0, got {strict.exit_code}")
    full = eval_full(replace_results(copy.deepcopy(STATE.seed_results), [repaired]))
    check(full.exit_code == 1, f"full baseline expected exit 1, got {full.exit_code}")
    cls = full.baseline_diff["classifications"][cid]
    check(cls == "UNEXPECTED_PASS", f"expected UNEXPECTED_PASS, got {cls}")
    check(cls not in ("CHANGED_FAILURE", "SHAPE_MISMATCH", "UNKNOWN"), "repair misclassified")
    return "60 observed; partial strict exit 0; full baseline exit 1 UNEXPECTED_PASS"


@ri("SCENARIO-C", "repair OPEN intermediate relation MID-D0-OPEN-T01 (VIEW/CTAS)", "real SQLite repair injection")
def scenario_c():
    results = []
    for method in ("VIEW", "CTAS"):
        res = repair_mid_case("D0", "OPEN", "T01", method)
        check(res.case_id == f"MID-D0-OPEN-T01-{method}", f"id={res.case_id}")
        check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
        check(res.notes["assessment"]["identity_ok"] is True, "identity_ok must be True")
        check(res.observed["columns"] == ["id", "amount", "dept"], f"columns={res.observed['columns']}")
        results.append(res)
    full = eval_full(replace_results(copy.deepcopy(STATE.seed_results), results))
    check(full.exit_code == 1, f"full baseline expected exit 1, got {full.exit_code}")
    for res in results:
        check(
            full.baseline_diff["classifications"][res.case_id] == "UNEXPECTED_PASS",
            f"{res.case_id} classification={full.baseline_diff['classifications'].get(res.case_id)}",
        )
    partial = eval_partial(results, [r.case_id for r in results], mode="strict")
    check(partial.exit_code == 0, f"partial strict expected exit 0, got {partial.exit_code}")
    return "VIEW+CTAS MATCH/identity_ok; baseline UNEXPECTED_PASS; partial strict exit 0"


@ri("SCENARIO-D", "known error worsens 30 -> -999999", "real SQLite fault injection")
def scenario_d():
    cid = "D0-OPEN-T01-C03-VIEW"
    bad2 = T.run_matrix_case(
        FixedSQLCompiler("SELECT -999999 AS s", STATE.bin_path),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    check(bad2.status is T.Status.VALUE_MISMATCH, f"expected VALUE_MISMATCH, got {bad2.status}")
    check(bad2.observed["rows"] == [[-999999]], f"observed={bad2.observed}")
    ev = eval_full(replace_results(copy.deepcopy(STATE.seed_results), [bad2]))
    check(ev.exit_code == 1, f"baseline expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get(cid)}",
    )
    return "VALUE_MISMATCH -> CHANGED_FAILURE"


@ri("SCENARIO-E", "same first value 30 with extra row/column", "real SQLite fault injection")
def scenario_e():
    cid = "D0-OPEN-T01-C03-VIEW"
    bad = T.run_matrix_case(
        FixedSQLCompiler(
            "SELECT 30 AS s, 23 AS extra UNION ALL SELECT 1000, 42", STATE.bin_path
        ),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    check(bad.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {bad.status}: {bad.detail}")
    ev = eval_full(replace_results(copy.deepcopy(STATE.seed_results), [bad]))
    check(ev.exit_code == 1, f"baseline expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get(cid)}",
    )
    return "first cell 30 + extra rows/cols -> SHAPE_MISMATCH -> CHANGED_FAILURE"


@ri("SCENARIO-F", "repaired known failure + newly degraded good case simultaneously", "real SQLite repair + fault injection")
def scenario_f():
    repaired = repair_mid_case("D0", "OPEN", "T01", "VIEW")
    check(repaired.status is T.Status.MATCH, f"repair got {repaired.status}")
    good_cid = "D0-CLOSED-T01-C03-VIEW"
    degraded = T.run_matrix_case(
        FixedSQLCompiler("SELECT 31 AS s", STATE.bin_path),
        "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    check(degraded.case_id == good_cid, f"unexpected id {degraded.case_id}")
    check(degraded.status is T.Status.VALUE_MISMATCH, f"degraded got {degraded.status}")
    mutated = replace_results(copy.deepcopy(STATE.seed_results), [repaired, degraded])
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    cls = ev.baseline_diff["classifications"]
    check(cls[repaired.case_id] == "UNEXPECTED_PASS", f"repaired={cls.get(repaired.case_id)}")
    check(cls[good_cid] == "NEW_FAILURE", f"degraded={cls.get(good_cid)}")
    counts = {k: list(cls.values()).count(k) for k in set(cls.values())}
    check(counts.get("UNEXPECTED_PASS") == 1 and counts.get("NEW_FAILURE") == 1,
          f"unexpected classification counts {counts}")
    return f"UNEXPECTED_PASS=1 NEW_FAILURE=1; failures total still {sum(1 for v in cls.values() if v not in ('EXPECTED_MATCH','UNRESOLVED'))}"


@ri("SCENARIO-G", "semantic verdict isolated from baseline content/presence", "comparator-layer isolation (real runner evidence)")
def scenario_g():
    repaired = repair_mid_case("D0", "OPEN", "T01", "VIEW")
    cid = repaired.case_id
    check(repaired.status is T.Status.MATCH, f"repair got {repaired.status}")
    strict = eval_partial([repaired], [cid], mode="strict")
    check(strict.exit_code == 0, f"strict partial expected 0, got {strict.exit_code}")
    frozen = eval_partial([repaired], [cid], mode="baseline")
    check(frozen.exit_code == 1, "frozen baseline expected exit 1")
    check(frozen.baseline_diff["classifications"][cid] == "UNEXPECTED_PASS", "expected UNEXPECTED_PASS")
    no_entry = copy.deepcopy(STATE.baseline)
    no_entry["known_failures"] = [
        e for e in no_entry["known_failures"] if e["case_id"] != cid
    ]
    without = eval_partial([repaired], [cid], mode="baseline", baseline=no_entry)
    check(without.exit_code == 0, f"baseline without entry expected exit 0, got {without.exit_code}")
    check(without.baseline_diff["classifications"][cid] == "EXPECTED_MATCH", "expected EXPECTED_MATCH")
    poisoned = copy.deepcopy(STATE.baseline)
    for entry in poisoned["known_failures"]:
        if entry["case_id"] == cid:
            entry["failure_signature"]["observed"] = {"columns": ["bogus"], "rows": [[999]]}
    poisoned_ev = eval_partial([repaired], [cid], mode="baseline", baseline=poisoned)
    check(poisoned_ev.exit_code == 1, "poisoned baseline expected drift exit 1")
    check(poisoned_ev.baseline_diff["classifications"][cid] == "UNEXPECTED_PASS", "repair remains UNEXPECTED_PASS")
    check(repaired.status is T.Status.MATCH, "semantic status changed by baseline comparison")
    check(T.sha256_file(T.DEFAULT_BASELINE) == STATE.baseline_sha, "frozen baseline file changed")
    return "strict MATCH; frozen UNEXPECTED_PASS; no-entry EXPECTED_MATCH; poisoned baseline no semantic effect"


@ri("SCENARIO-H", "full determinable OPEN positive repair set (160 matrix + 32 mid)", "real SQLite repair injection")
def scenario_h():
    matrix_results = STATE.open_matrix_results
    mid_results = STATE.open_mid_results
    check(len(matrix_results) == 160, f"expected 160 OPEN matrix results, got {len(matrix_results)}")
    check(len(mid_results) == 32, f"expected 32 OPEN mid results, got {len(mid_results)}")
    for res in matrix_results + mid_results:
        check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
    simulated = mark_simulated(matrix_results + mid_results)
    ids = [r.case_id for r in simulated]
    partial = eval_partial(simulated, ids, mode="strict")
    check(partial.exit_code == 0, f"strict partial expected exit 0, got {partial.exit_code}")
    check(not partial.strict_violations, f"violations={[r.case_id for r in partial.strict_violations][:5]}")
    check(all(r.notes.get("simulated") is True for r in simulated), "SIMULATED marker missing")
    check(T.sha256_file(T.DEFAULT_BASELINE) == STATE.baseline_sha, "frozen baseline modified")
    return "160 matrix + 32 mid repaired cases MATCH; strict run-level exit 0; SIMULATED marked"


# ---------------------------------------------------------------------------
# Round 4: shared helpers for positive dialect / lineage injection and
# complete 801-case end-to-end validation
# ---------------------------------------------------------------------------


def canonical(value) -> str:
    return T.canonical_json(value)


def real_lineage_doc(case_id: str) -> dict:
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, T.LINEAGE_SPECS[case_id]["query"])
    check(kind == "" and doc is not None, f"real {case_id} lineage failed: {kind} {err}")
    return doc


def renumber_lineage(
    doc: dict,
    *,
    table_map: dict[int, int] | None = None,
    ref_map: dict[int, int] | None = None,
) -> dict:
    """Relabel physical table IDs and/or reference-instance IDs consistently.

    Simulated internal renumbering only; never derived from the production
    compiler and never counted as a compiler repair.
    """
    out = copy.deepcopy(doc)
    tm = table_map or {}
    rm = ref_map or {}

    def mapped(value, mapping: dict[int, int]):
        if isinstance(value, bool) or not isinstance(value, int):
            return value
        return mapping.get(value, value)

    for table in out.get("source_tables", []):
        if isinstance(table, dict) and "table_id" in table:
            table["table_id"] = mapped(table["table_id"], tm)
    for col in out.get("columns", []):
        for src in col.get("sources") or []:
            if isinstance(src, dict):
                if "table_id" in src:
                    src["table_id"] = mapped(src["table_id"], tm)
                if "table_ref_id" in src:
                    src["table_ref_id"] = mapped(src["table_ref_id"], rm)
    for src in out.get("predicate_sources") or []:
        if isinstance(src, dict):
            if "table_id" in src:
                src["table_id"] = mapped(src["table_id"], tm)
            if "table_ref_id" in src:
                src["table_ref_id"] = mapped(src["table_ref_id"], rm)
    return out


def lineage_identity_rows(doc: dict) -> list[tuple]:
    rows: list[tuple] = []
    for col in doc.get("columns", []):
        for src in col.get("sources") or []:
            rows.append(
                (
                    f"output:{col.get('name')}",
                    src.get("table_id"),
                    src.get("table_ref_id"),
                    tuple(src.get("table_path") or []),
                    src.get("table_alias"),
                    src.get("column"),
                    src.get("role"),
                    src.get("qualified_name"),
                )
            )
    for src in doc.get("predicate_sources") or []:
        rows.append(
            (
                "predicate",
                src.get("table_id"),
                src.get("table_ref_id"),
                tuple(src.get("table_path") or []),
                src.get("table_alias"),
                src.get("column"),
                src.get("role"),
                src.get("qualified_name"),
            )
        )
    return rows


def verify_probe(
    sql: str, probe: str, label: str, *, target: str | None = None
) -> dict:
    res = T.verify_dialect_probe_shape(sql, probe, target)
    check(
        res["status"] == "STRUCTURE_VERIFIED",
        f"[{label}] expected STRUCTURE_VERIFIED, got {res['status']} {res['findings']}",
    )
    return res


def sqlite_exec_probe(sql: str, probe: str) -> tuple[list[str], list[list], dict]:
    con = T.fresh_sqlite(T.DATA_D0)
    try:
        cols, rows = T.execute_query(con, sql)
    finally:
        con.close()
    materialized = [list(r) for r in rows]
    engine = T.verify_sqlite_dialect_engine(probe, cols, materialized)
    return cols, materialized, engine


class Round4DialectInjectCompiler:
    """Inject one (target, probe) compile result at the Compiler boundary."""

    def __init__(self, real: T.Compiler, target: str, probe: str, sql: str) -> None:
        self.real = real
        self.target = target
        self.probe = probe
        self.sql = sql
        self.injected = 0

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        if dialect == self.target and source == T.DIALECT_SOURCES[self.probe]:
            self.injected += 1
            return T.CompileOutcome(0, self.sql, "", False)
        return self.real.compile(source, dialect)


def assert_full_positive_injection(
    replacements: list[T.CaseResult],
    *,
    expected_status: dict[str, object],
    expected_classification: dict[str, str] | None = None,
    expected_affected_ids: set[str] | None = None,
    injection_count: int = 1,
    expected_injection_count: int = 1,
    label: str = "",
) -> dict:
    """Complete 801-case positive injection guard (partial=False, real evaluator)."""
    affected = (
        set(expected_status) if expected_affected_ids is None else set(expected_affected_ids)
    )
    check(
        affected == set(expected_status),
        f"[{label}] expected_status/affected ids mismatch",
    )
    if expected_classification is None:
        expected_classification = {cid: "EXPECTED_MATCH" for cid in affected}
    check(
        set(expected_classification) == affected,
        f"[{label}] expected_classification ids mismatch",
    )
    summary = T.validate_full_injection(
        STATE.seed_results,
        replacements,
        STATE.inventory,
        STATE.obligations,
        STATE.baseline,
        expected_status=expected_status,
        expected_classification=expected_classification,
        expected_affected_ids=affected,
        injection_count=injection_count,
        expected_injection_count=expected_injection_count,
        upstream_available=False,
    )
    check(
        summary["baseline_exit"] == 0 and summary["baseline_matched"] is True,
        f"[{label}] positive injection baseline not green: {summary}",
    )
    check(
        summary["strict_added"] == [] and summary["strict_removed"] == [],
        f"[{label}] positive injection changed strict violations: {summary}",
    )
    bad = {"NEW_FAILURE", "CHANGED_FAILURE", "UNEXPECTED_PASS"}
    check(
        all(summary["classifications"][cid] not in bad for cid in affected),
        f"[{label}] positive injection produced negative classification: "
        f"{summary['classifications']}",
    )
    check(
        T.sha256_file(T.DEFAULT_BASELINE) == STATE.baseline_sha,
        f"[{label}] frozen baseline file changed",
    )
    return summary


def run_dialect_positive_injection(
    target: str,
    probe: str,
    sql: str,
    *,
    label: str,
    expected_engine: str | None = None,
) -> tuple[T.CaseResult, dict]:
    control_by_id = {
        r.case_id: r for r in STATE.seed_results if r.group == "dialect"
    }
    check(len(control_by_id) == 26, f"control dialect results={len(control_by_id)}")
    verify_probe(sql, probe, label, target=target)
    injector = Round4DialectInjectCompiler(STATE.compiler, target, probe, sql)
    results = T.run_dialects(injector)
    check(injector.injected == 1, f"[{label}] injection count {injector.injected} != 1")
    check(
        {r.case_id for r in results} == set(control_by_id),
        f"[{label}] dialect result ID set changed",
    )
    cid = f"DIALECT-{target}-{probe}"
    for res in results:
        if res.case_id == cid:
            continue
        check(
            canonical(res.to_json()) == canonical(control_by_id[res.case_id].to_json()),
            f"[{label}] unrelated dialect result changed: {res.case_id}",
        )
    target_res = by_id(results, cid)
    check(
        canonical(target_res.to_json()) != canonical(control_by_id[cid].to_json()),
        f"[{label}] injection did not change actual result: {cid}",
    )
    check(
        target_res.status is T.Status.MATCH,
        f"[{label}] {cid} got {target_res.status}: {target_res.detail}",
    )
    check(
        target_res.notes.get("structure_status") == "STRUCTURE_VERIFIED",
        f"[{label}] {cid} structure_status={target_res.notes.get('structure_status')}",
    )
    if target == "sql.sqlite":
        check(
            target_res.notes.get("engine_status") == "ENGINE_EXECUTED"
            and (target_res.notes.get("engine_check") or {}).get("status") == "OK",
            f"[{label}] sqlite execution evidence missing: {target_res.notes.get('engine_check')}",
        )
    else:
        check(
            target_res.notes.get("engine_status") == "NOT_EXECUTED"
            and target_res.notes.get("engine_executed") is False,
            f"[{label}] non-sqlite engine_status must be NOT_EXECUTED",
        )
    if expected_engine is not None:
        check(
            target_res.notes.get("engine_binding") == expected_engine,
            f"[{label}] engine binding {target_res.notes.get('engine_binding')} "
            f"!= {expected_engine}",
        )
    summary = assert_full_positive_injection(
        [target_res],
        expected_status={cid: T.Status.MATCH},
        expected_classification={cid: "EXPECTED_MATCH"},
        expected_affected_ids={cid},
        injection_count=injector.injected,
        expected_injection_count=1,
        label=label,
    )
    return target_res, summary


def run_lineage_positive_injection(
    case_id: str, mutated_doc: dict, *, label: str
) -> dict:
    """Inject a validated internal-ID renumbering through the lineage boundary."""
    real_docs = {cid: real_lineage_doc(cid) for cid in T.LINEAGE_SPECS}
    ok, findings = T.validate_lineage_doc(mutated_doc, T.LINEAGE_SPECS[case_id])
    check(ok, f"[{label}] mutated lineage rejected: {findings}")
    check(
        canonical(mutated_doc) != canonical(real_docs[case_id]),
        f"[{label}] mutated lineage equals real document",
    )
    calls = {"n": 0}

    def runner(source: str):
        for cid, spec in T.LINEAGE_SPECS.items():
            if source == spec["query"]:
                if cid == case_id:
                    calls["n"] += 1
                    return copy.deepcopy(mutated_doc), "", ""
                return copy.deepcopy(real_docs[cid]), "", ""
        raise AssertionError(f"unexpected lineage source: {source!r}")

    results = T.run_lineage_cases(
        STATE.bin_path, STATE.compiler, lineage_runner=runner
    )
    check(calls["n"] == 2, f"[{label}] lineage runner calls {calls['n']} != 2")
    agree_id = (
        "LINEAGE-AGREE-T01" if case_id == "LINEAGE-T01" else "LINEAGE-AGREE-JOIN"
    )
    control_by_id = {r.case_id: r for r in STATE.seed_results}
    affected = [case_id, agree_id]
    replacements = []
    for cid in affected:
        res = by_id(results, cid)
        check(
            res.status is not T.Status.HARNESS_ERROR,
            f"[{label}] {cid} became HARNESS_ERROR: {res.detail}",
        )
        check(
            canonical(res.to_json()) != canonical(control_by_id[cid].to_json()),
            f"[{label}] {cid} actual result unchanged after lineage injection",
        )
        replacements.append(res)
    target_res = by_id(results, case_id)
    check(
        target_res.status is T.Status.MATCH,
        f"[{label}] {case_id} got {target_res.status}: {target_res.detail}",
    )
    agree_res = by_id(results, agree_id)
    check(
        agree_res.status is control_by_id[agree_id].status,
        f"[{label}] {agree_id} status changed to {agree_res.status}",
    )
    summary = assert_full_positive_injection(
        replacements,
        expected_status={
            case_id: T.Status.MATCH,
            agree_id: control_by_id[agree_id].status,
        },
        expected_classification={
            case_id: "EXPECTED_MATCH",
            agree_id: "KNOWN_FAILURE",
        },
        expected_affected_ids=set(affected),
        injection_count=calls["n"],
        expected_injection_count=2,
        label=label,
    )
    return summary


def assert_known_failure_repair(replacement: T.CaseResult, *, label: str) -> dict:
    """Complete 801-case guard for a real known-failure repair (UNEXPECTED_PASS)."""
    cid = replacement.case_id
    control = by_id(STATE.seed_results, cid)
    entry = next(
        (
            e
            for e in STATE.baseline.get("known_failures", [])
            if isinstance(e, dict) and e.get("case_id") == cid
        ),
        None,
    )
    check(entry is not None, f"[{label}] {cid} is not a frozen known failure")
    check(
        control.status is not T.Status.MATCH,
        f"[{label}] control {cid} is already MATCH",
    )
    check(
        replacement.status is T.Status.MATCH,
        f"[{label}] repair {cid} got {replacement.status}: {replacement.detail}",
    )
    check(
        replacement.notes.get("simulated") is True,
        f"[{label}] repair {cid} must be marked SIMULATED",
    )
    summary = T.validate_full_injection(
        STATE.seed_results,
        [replacement],
        STATE.inventory,
        STATE.obligations,
        STATE.baseline,
        expected_status={cid: T.Status.MATCH},
        expected_classification={cid: "UNEXPECTED_PASS"},
        expected_affected_ids={cid},
        injection_count=1,
        expected_injection_count=1,
        upstream_available=False,
    )
    check(
        summary["baseline_exit"] == 1 and summary["baseline_matched"] is False,
        f"[{label}] expected baseline exit 1 UNEXPECTED_PASS, got {summary}",
    )
    check(
        summary["classifications"][cid] == "UNEXPECTED_PASS",
        f"[{label}] classification={summary['classifications']}",
    )
    check(
        summary["strict_added"] == [] and summary["strict_removed"] == [cid],
        f"[{label}] strict delta expected removed=[{cid}], got {summary}",
    )
    check(
        summary["known_failure_count"] == STATE.baseline["inventory"]["total_known_failures"] - 1
        if "total_known_failures" in STATE.baseline["inventory"]
        else summary["known_failure_count"] == 217,
        f"[{label}] known_failure_count={summary['known_failure_count']}",
    )
    check(
        T.sha256_file(T.DEFAULT_BASELINE) == STATE.baseline_sha,
        f"[{label}] frozen baseline was auto-updated",
    )
    return summary


def stats_for(
    results: list[T.CaseResult],
    *,
    mode: str = "baseline",
    baseline: dict | None = None,
    partial: bool = False,
    inv: dict[str, str] | None = None,
    obl: dict[str, str] | None = None,
) -> tuple[object, dict]:
    use_base = STATE.baseline if baseline is None else baseline
    inventory_map = STATE.inventory if inv is None else inv
    obligations = STATE.obligations if obl is None else obl
    ev = T.evaluate_run(
        results,
        mode=mode,
        inventory_map=inventory_map,
        obligations=obligations,
        baseline=use_base if mode == "baseline" else None,
        partial=partial,
        upstream_available=False,
    )
    st = T.build_run_statistics(
        results,
        baseline=use_base,
        inventory_map=inventory_map,
        obligations=obligations,
        evaluation=ev,
        partial=partial,
        upstream_available=False,
    )
    return ev, st


def expect_guard_error(label: str, fn, needle: str) -> None:
    try:
        fn()
    except AssertionError as exc:
        check(needle in str(exc), f"[{label}] wrong guard error: {exc}")
    else:
        raise AssertionError(f"[{label}] guard accepted an invalid injection")


# ---------------------------------------------------------------------------
# RI-23 .. RI-42 (Round 4 positive / full-baseline / statistics)
# ---------------------------------------------------------------------------


@ri("RI-23", "D-R01..D-R05 positive wildcard/explicit projection and aliases", "real structure + real SQLite execution")
def ri23():
    variants = [
        ("D-R01", "A", "SELECT * , amount * 2 AS amount FROM t", "LEGACY_AMOUNT_SHADOW",
         ["id", "amount", "dept", "amount"],
         [[1, 9, "A", 18], [2, 2, "A", 4], [3, 13, "B", 26], [4, 6, "B", 12]]),
        ("D-R02", "A", "SELECT t.*, t.amount * 2 AS amount FROM t", "LEGACY_AMOUNT_SHADOW",
         ["id", "amount", "dept", "amount"],
         [[1, 9, "A", 18], [2, 2, "A", 4], [3, 13, "B", 26], [4, 6, "B", 12]]),
        ("D-R03", "A", "SELECT a.*, a.amount * 2 AS amount FROM t AS a", "LEGACY_AMOUNT_SHADOW",
         ["id", "amount", "dept", "amount"],
         [[1, 9, "A", 18], [2, 2, "A", 4], [3, 13, "B", 26], [4, 6, "B", 12]]),
        ("D-R04", "A", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t a", "CLEAN",
         ["id", "amount", "dept"],
         [[1, 18, "A"], [2, 4, "A"], [3, 26, "B"], [4, 12, "B"]]),
        ("D-R05", "A", "SELECT id, amount * 2 AS amount, dept FROM t", "CLEAN",
         ["id", "amount", "dept"],
         [[1, 18, "A"], [2, 4, "A"], [3, 26, "B"], [4, 12, "B"]]),
    ]
    for label, probe, sql, binding, exp_cols, exp_rows in variants:
        verify_probe(sql, probe, label)
        cols, rows, engine = sqlite_exec_probe(sql, probe)
        check(
            engine["status"] == "OK",
            f"[{label}] sqlite contract {engine['status']}: {engine['findings']}",
        )
        check(
            engine["engine_binding"] == binding,
            f"[{label}] binding {engine['engine_binding']} != {binding}",
        )
        check(cols == exp_cols, f"[{label}] columns {cols} != {exp_cols}")
        check(rows == exp_rows, f"[{label}] rows {rows} != {exp_rows}")
        mid = fixed_mid_case(sql, "OPEN", "T01")
        if binding == "CLEAN":
            check(
                mid.status is T.Status.MATCH,
                f"[{label}] clean SQLite mid got {mid.status}: {mid.detail}",
            )
            check(
                mid.observed["columns"] == ["id", "amount", "dept"],
                f"[{label}] mid columns={mid.observed['columns']}",
            )
        else:
            # Historical wildcard layout is structurally recognized but is NOT
            # claimed to have fixed the OPEN shadow-column semantic failure.
            check(
                mid.status is T.Status.COLUMN_IDENTITY_MISMATCH,
                f"[{label}] legacy wildcard mid must keep known identity failure, "
                f"got {mid.status}",
            )
    return f"{len(variants)} legal probe variants STRUCTURE_VERIFIED; SQLite columns/rows match existing contract"


@ri("RI-24", "D-R06..D-R09 explicit alias, parens, whitespace/comments/semicolon", "real structure + real SQLite execution")
def ri24():
    variants = [
        ("D-R06", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a"),
        ("D-R07-parens", "SELECT id, (amount * 2) AS amount, dept FROM t"),
        ("D-R07-nested", "SELECT id, ((amount) * (2)) AS amount, dept FROM t"),
        ("D-R08-multiline", "\n  SELECT\n    id,\n    amount * 2 AS amount,\n    dept\n  FROM t\n"),
        ("D-R08-semicolon", "SELECT id, amount * 2 AS amount, dept FROM t;"),
        ("D-R08-comments", "-- leading comment\nSELECT id, /* doubled */ amount * 2 AS amount, dept FROM t; -- end"),
        ("D-R09-keywords", "-- WHERE 1=0 LIMIT 1 UNION ALL SELECT 1\nSELECT id, amount * 2 AS amount, dept FROM t /* LIMIT 1 GROUP BY dept; */;"),
    ]
    for label, sql in variants:
        verify_probe(sql, "A", label)
        cols, rows, engine = sqlite_exec_probe(sql, "A")
        check(
            engine["status"] == "OK" and engine["engine_binding"] == "CLEAN",
            f"[{label}] sqlite {engine['status']} {engine.get('engine_binding')} {engine['findings']}",
        )
        check(cols == ["id", "amount", "dept"], f"[{label}] columns={cols}")
        check(
            rows == [[1, 18, "A"], [2, 4, "A"], [3, 26, "B"], [4, 12, "B"]],
            f"[{label}] rows={rows}",
        )
        mid = fixed_mid_case(sql, "OPEN", "T01")
        check(mid.status is T.Status.MATCH, f"[{label}] mid got {mid.status}: {mid.detail}")
    return f"{len(variants)} explicit/format/comment variants verified and executed clean"


@ri("RI-25", "D-R10..D-R12 Probe B qualifiers/aliases and quoted identifier forms", "real structure + real SQLite execution + tokenizer escapes")
def ri25():
    variants = [
        ("D-R10-plain", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t', False),
        ("D-R10-double-quoted", "B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"', True),
        ("D-R10-backtick", "B", "SELECT `t`.`id` AS `x`, `t`.`amount` AS `X` FROM `t`", True),
        ("D-R10-bracket", "B", "SELECT [t].[id] AS [x], [t].[amount] AS [X] FROM [t]", True),
        ("D-R11-alias", "B", 'SELECT a.id AS x, a.amount AS "X" FROM t AS a', False),
        ("D-R11-bare-alias", "B", 'SELECT a.id AS x, a.amount AS "X" FROM t a', False),
        ("D-R11-quoted-alias", "B", 'SELECT "a"."id" AS "x", "a"."amount" AS "X" FROM "t" AS "a"', True),
        ("D-R12-quoted-A", "A", 'SELECT "t".*, "t"."amount" * 2 AS "amount" FROM "t"', True),
        ("D-R12-backtick-A", "A", "SELECT `t`.*, `t`.`amount` * 2 AS `amount` FROM `t`", True),
        ("D-R12-bracket-A", "A", "SELECT [t].*, [t].[amount] * 2 AS [amount] FROM [t]", True),
    ]
    for label, probe, sql, run_sqlite in variants:
        verify_probe(sql, probe, label)
        if run_sqlite:
            cols, rows, engine = sqlite_exec_probe(sql, probe)
            if probe == "B":
                check(
                    engine["status"] == "OK" and cols == ["x", "X"],
                    f"[{label}] sqlite B {engine['status']} cols={cols} {engine['findings']}",
                )
                check(
                    rows == [[1, 9], [2, 2], [3, 13], [4, 6]],
                    f"[{label}] sqlite B rows={rows}",
                )
            else:
                check(engine["status"] == "OK", f"[{label}] sqlite A {engine}")
    # Identifier escape handling used by real dialect quoting.
    check(
        T._tokenize_sql("SELECT [a]]b] FROM [t]")
        == [("WORD", "SELECT"), ("IDENT_BR", "a]b"), ("WORD", "FROM"), ("IDENT_BR", "t")],
        "bracket escape ]] not tokenized as identifier text",
    )
    check(
        T._tokenize_sql('SELECT "a""b" FROM "t"')
        == [("WORD", "SELECT"), ("IDENT_DQ", 'a"b'), ("WORD", "FROM"), ("IDENT_DQ", "t")],
        "double-quote escape not tokenized as identifier text",
    )
    check(
        T._tokenize_sql("SELECT `a``b` FROM `t`")
        == [("WORD", "SELECT"), ("IDENT_BT", "a`b"), ("WORD", "FROM"), ("IDENT_BT", "t")],
        "backtick escape not tokenized as identifier text",
    )
    return f"{len(variants)} Probe B/A qualified and quoted forms verified; identifier escapes ok"


@ri("RI-26", "D-R13 all 13 dialects x 2 probes real CLI output (26)", "real CLI compile + real structure + engine separation")
def ri26():
    verified = 0
    for target in T.DIALECT_TARGETS:
        for probe in ("A", "B"):
            outcome = STATE.compiler.compile(T.DIALECT_SOURCES[probe], target)
            check(outcome.ok and not outcome.timed_out, f"{target}/{probe} compile failed rc={outcome.rc}")
            res = T.verify_dialect_probe_shape(outcome.sql, probe, target)
            check(
                res["status"] == "STRUCTURE_VERIFIED",
                f"{target}/{probe} {res['status']} {res['findings']} sql={outcome.sql!r}",
            )
            verified += 1
    dialect_results = [r for r in STATE.seed_results if r.group == "dialect"]
    check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
    sqlite_engine = 0
    for res in dialect_results:
        check(res.status is T.Status.MATCH, f"{res.case_id} got {res.status}: {res.detail}")
        check(
            res.notes.get("structure_status") == "STRUCTURE_VERIFIED",
            f"{res.case_id} structure={res.notes.get('structure_status')}",
        )
        if res.case_id.startswith("DIALECT-sql.sqlite-"):
            check(
                res.notes.get("engine_status") == "ENGINE_EXECUTED"
                and res.notes.get("engine_check", {}).get("status") == "OK",
                f"{res.case_id} sqlite engine evidence missing",
            )
            sqlite_engine += 1
        else:
            check(
                res.notes.get("engine_status") == "NOT_EXECUTED"
                and res.notes.get("engine_executed") is False,
                f"{res.case_id} non-sqlite executor evidence must be NOT_EXECUTED",
            )
    check(sqlite_engine == 2, f"sqlite dialect engine runs={sqlite_engine}")
    return f"{verified} real outputs STRUCTURE_VERIFIED; 26 MATCH; 2 sqlite executed, 24 NOT_EXECUTED"


@ri("RI-27", "D-R14 self-chosen legal equivalent variants", "real structure + real SQLite execution")
def ri27():
    variants = [
        ("D-R14-semicolon-wild", "A", "SELECT * , amount * 2 AS amount FROM t;", "LEGACY_AMOUNT_SHADOW"),
        ("D-R14-paren-qualified", "A", "SELECT t.*, (t.amount) * (2) AS amount FROM t", "LEGACY_AMOUNT_SHADOW"),
        ("D-R14-alias-paren", "A", 'SELECT a.id, (a.amount * 2) AS "amount", a.dept FROM t a;', "CLEAN"),
        ("D-R14-multiline-alias-wild", "A", "-- header\nSELECT\n  a.*,\n  a.amount * 2 AS amount\nFROM t AS a\n;", "LEGACY_AMOUNT_SHADOW"),
        ("D-R14-bare-multiline-B", "B", "\nSELECT\n  a.id AS x,\n  a.amount AS \"X\"\nFROM t a\n-- tail\n", "CLEAN_QUERY_OUTPUT"),
    ]
    for label, probe, sql, binding in variants:
        verify_probe(sql, probe, label)
        cols, rows, engine = sqlite_exec_probe(sql, probe)
        check(
            engine["status"] == "OK" and engine["engine_binding"] == binding,
            f"[{label}] sqlite {engine['status']} {engine.get('engine_binding')} {engine['findings']}",
        )
        if probe == "A" and binding == "CLEAN":
            mid = fixed_mid_case(sql, "OPEN", "T01")
            check(mid.status is T.Status.MATCH, f"[{label}] mid got {mid.status}: {mid.detail}")
    return f"{len(variants)} self-chosen legal equivalents verified (including wrapper semicolon/comments)"


@ri("RI-28", "L-R01..L-R03 real LINEAGE-T01, LINEAGE-JOIN, single-table alias", "real CLI lineage + independent specs")
def ri28():
    t01 = real_lineage_doc("LINEAGE-T01")
    ok, findings = T.validate_lineage_doc(t01, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok, f"real T01 rejected: {findings}")
    check(
        lineage_identity_rows(t01)
        == [("output:s", 0, 0, ("t",), "t", "amount", "direct", "t.amount")],
        f"T01 identity={lineage_identity_rows(t01)}",
    )
    join = real_lineage_doc("LINEAGE-JOIN")
    ok, findings = T.validate_lineage_doc(join, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok, f"real JOIN rejected: {findings}")
    check(
        lineage_identity_rows(join)
        == [
            ("output:s", 1, 1, ("u",), "u", "amount", "direct", "u.amount"),
            ("predicate", 0, 0, ("t",), "t", "id", "predicate", "t.id"),
            ("predicate", 1, 1, ("u",), "u", "k", "predicate", "u.k"),
        ],
        f"JOIN identity={lineage_identity_rows(join)}",
    )
    query = "from a=t\nselect {x=a.amount}\n"
    spec = T.build_lineage_spec(
        query,
        {"a_ref": (["t"], "a")},
        [
            {
                "index": 0,
                "name": "x",
                "sources": [{"relation": "a_ref", "column": "amount", "role": "direct"}],
            }
        ],
    )
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, query)
    check(kind == "" and doc is not None, f"real single alias failed: {kind} {err}")
    ok, findings = T.validate_lineage_doc(doc, spec)
    check(ok, f"real single alias rejected: {findings}")
    check(
        lineage_identity_rows(doc)
        == [("output:x", 0, 0, ("t",), "a", "amount", "direct", "t.amount")],
        f"single-alias identity={lineage_identity_rows(doc)}",
    )
    for cid, d in (("LINEAGE-T01", t01), ("LINEAGE-JOIN", join)):
        ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
            STATE.bin_path,
            T.LINEAGE_SPECS[cid],
            lineage_runner=lambda s, payload=d: (copy.deepcopy(payload), "", ""),
        )
        check(ok_ev and not err_kind, f"{cid} evaluate_lineage failed: {err_kind} {eval_findings}")
    return "real T01/JOIN/single-alias validated; qualified_name uses table path (t.amount for alias a)"


@ri("RI-29", "L-R04 real double-table alias join", "real CLI lineage + independent spec")
def ri29():
    query = (
        "from a=t\njoin b=u (a.id == b.k)\n"
        "select {amount = b.amount}\naggregate {s = sum amount}\n"
    )
    spec = T.build_lineage_spec(
        query,
        {"a_ref": (["t"], "a"), "b_ref": (["u"], "b")},
        [
            {
                "index": 0,
                "name": "s",
                "sources": [{"relation": "b_ref", "column": "amount", "role": "direct"}],
                "required_transforms": ("aggregated", "joined"),
            }
        ],
        [
            {"relation": "a_ref", "column": "id", "role": "predicate"},
            {"relation": "b_ref", "column": "k", "role": "predicate"},
        ],
    )
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, query)
    check(kind == "" and doc is not None, f"real double alias join failed: {kind} {err}")
    ok, findings = T.validate_lineage_doc(doc, spec)
    check(ok, f"real double alias join rejected: {findings}")
    check(
        lineage_identity_rows(doc)
        == [
            ("output:s", 1, 1, ("u",), "b", "amount", "direct", "u.amount"),
            ("predicate", 0, 0, ("t",), "a", "id", "predicate", "t.id"),
            ("predicate", 1, 1, ("u",), "b", "k", "predicate", "u.k"),
        ],
        f"double-alias identity={lineage_identity_rows(doc)}",
    )
    ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
        STATE.bin_path, spec, lineage_runner=lambda s: (copy.deepcopy(doc), "", "")
    )
    check(ok_ev and not err_kind, f"evaluate_lineage failed: {err_kind} {eval_findings}")
    return "real double alias join validated; b output and b.k predicate share reference instance"


@ri("RI-30", "L-R05 real self-join (same physical table, distinct reference instances)", "real CLI lineage + independent spec")
def ri30():
    query = "from a=t\njoin b=t (a.id == b.id)\nselect {x=a.amount,y=b.amount}\n"
    spec = T.build_lineage_spec(
        query,
        {"a_ref": (["t"], "a"), "b_ref": (["t"], "b")},
        [
            {
                "index": 0,
                "name": "x",
                "sources": [{"relation": "a_ref", "column": "amount", "role": "direct"}],
                "required_transforms": ("joined",),
            },
            {
                "index": 1,
                "name": "y",
                "sources": [{"relation": "b_ref", "column": "amount", "role": "direct"}],
                "required_transforms": ("joined",),
            },
        ],
        [
            {"relation": "a_ref", "column": "id", "role": "predicate"},
            {"relation": "b_ref", "column": "id", "role": "predicate"},
        ],
    )
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, query)
    check(kind == "" and doc is not None, f"real self-join failed: {kind} {err}")
    ok, findings = T.validate_lineage_doc(doc, spec)
    check(ok, f"real self-join rejected: {findings}")
    check(
        lineage_identity_rows(doc)
        == [
            ("output:x", 0, 0, ("t",), "a", "amount", "direct", "t.amount"),
            ("output:y", 0, 1, ("t",), "b", "amount", "direct", "t.amount"),
            ("predicate", 0, 0, ("t",), "a", "id", "predicate", "t.id"),
            ("predicate", 0, 1, ("t",), "b", "id", "predicate", "t.id"),
        ],
        f"self-join identity={lineage_identity_rows(doc)}",
    )
    ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
        STATE.bin_path, spec, lineage_runner=lambda s: (copy.deepcopy(doc), "", "")
    )
    check(ok_ev and not err_kind, f"evaluate_lineage failed: {err_kind} {eval_findings}")
    return "real self-join validated: table_id=0 both sides, ref ids 0/1, aliases a/b, qualified t.amount"


@ri("RI-31", "L-R06/L-R10 same physical table different instances; instance consistency", "real CLI lineage + identity grouping")
def ri31():
    self_doc = real_lineage_doc_safe()
    join_doc = real_lineage_doc("LINEAGE-JOIN")
    sx = self_doc["columns"][0]["sources"][0]
    sy = self_doc["columns"][1]["sources"][0]
    preds = self_doc["predicate_sources"]
    check(
        sx["table_id"] == sy["table_id"] == 0
        and sx["table_path"] == sy["table_path"] == ["t"]
        and (sx["table_alias"], sy["table_alias"]) == ("a", "b")
        and sx["qualified_name"] == sy["qualified_name"] == "t.amount",
        f"self-join physical/reference fields x={sx} y={sy}",
    )
    check(
        sx["table_ref_id"] != sy["table_ref_id"]
        and (sx["table_ref_id"], sy["table_ref_id"]) == (0, 1),
        f"self-join instances collapsed: x={sx.get('table_ref_id')} y={sy.get('table_ref_id')}",
    )
    by_ref: dict[int, set[tuple]] = {}
    for row in lineage_identity_rows(self_doc):
        _label, tid, ref, path, alias, _col, _role, _qual = row
        by_ref.setdefault(ref, set()).add((tid, path, alias))
    check(
        by_ref == {0: {(0, ("t",), "a")}, 1: {(0, ("t",), "b")}},
        f"self-join reference grouping={by_ref}",
    )
    pred_a = [p for p in preds if p["table_alias"] == "a"][0]
    pred_b = [p for p in preds if p["table_alias"] == "b"][0]
    check(
        (pred_a["table_id"], pred_a["table_ref_id"], pred_a["qualified_name"])
        == (sx["table_id"], sx["table_ref_id"], "t.id"),
        f"a predicate instance {pred_a} not consistent with output x",
    )
    check(
        (pred_b["table_id"], pred_b["table_ref_id"], pred_b["qualified_name"])
        == (sy["table_id"], sy["table_ref_id"], "t.id"),
        f"b predicate instance {pred_b} not consistent with output y",
    )
    out_s = join_doc["columns"][0]["sources"][0]
    jpred_t = [p for p in join_doc["predicate_sources"] if p["table_alias"] == "t"][0]
    jpred_u = [p for p in join_doc["predicate_sources"] if p["table_alias"] == "u"][0]
    check(
        (out_s["table_id"], out_s["table_ref_id"], tuple(out_s["table_path"]),
         out_s["table_alias"], out_s["qualified_name"]) == (1, 1, ("u",), "u", "u.amount"),
        f"JOIN output instance={out_s}",
    )
    check(
        (jpred_u["table_id"], jpred_u["table_ref_id"], tuple(jpred_u["table_path"]),
         jpred_u["table_alias"], jpred_u["qualified_name"]) == (1, 1, ("u",), "u", "u.k"),
        f"JOIN u predicate instance={jpred_u}",
    )
    check(
        (jpred_t["table_id"], jpred_t["table_ref_id"], tuple(jpred_t["table_path"]),
         jpred_t["table_alias"], jpred_t["qualified_name"]) == (0, 0, ("t",), "t", "t.id"),
        f"JOIN t predicate instance={jpred_t}",
    )
    return "self-join refs 0/1 distinct; output/predicate instance consistency verified for self + double alias"


def real_lineage_doc_safe() -> dict:
    query = "from a=t\njoin b=t (a.id == b.id)\nselect {x=a.amount,y=b.amount}\n"
    doc, err, kind = T.run_lineage_doc(STATE.bin_path, query)
    check(kind == "" and doc is not None, f"real self-join failed: {kind} {err}")
    return doc


@ri("RI-32", "L-R07 physical table ID independent renumbering (reference IDs unchanged)", "real CLI doc + simulated renumbering")
def ri32():
    base = real_lineage_doc("LINEAGE-T01")
    mutated = renumber_lineage(base, table_map={0: 7})
    ok, findings = T.validate_lineage_doc(mutated, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok, f"physical renumbering rejected: {findings}")
    check(
        lineage_identity_rows(mutated)
        == [("output:s", 7, 0, ("t",), "t", "amount", "direct", "t.amount")],
        f"renumbered identity={lineage_identity_rows(mutated)}",
    )
    ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
        STATE.bin_path,
        T.LINEAGE_SPECS["LINEAGE-T01"],
        lineage_runner=lambda s: (copy.deepcopy(mutated), "", ""),
    )
    check(ok_ev and not err_kind, f"evaluate_lineage failed: {err_kind} {eval_findings}")
    real = real_lineage_doc("LINEAGE-T01")
    ok_real, findings_real = T.validate_lineage_doc(real, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok_real, f"real T01 no longer passes: {findings_real}")
    return "SIMULATED_RENUMBERING physical ids 0->7, ref ids unchanged; real CLI doc independently still passes"


@ri("RI-33", "L-R08 reference instance ID independent renumbering (physical IDs unchanged)", "real CLI doc + simulated renumbering")
def ri33():
    base = real_lineage_doc("LINEAGE-T01")
    mutated = renumber_lineage(base, ref_map={0: 21})
    ok, findings = T.validate_lineage_doc(mutated, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok, f"reference renumbering rejected: {findings}")
    check(
        lineage_identity_rows(mutated)
        == [("output:s", 0, 21, ("t",), "t", "amount", "direct", "t.amount")],
        f"renumbered identity={lineage_identity_rows(mutated)}",
    )
    ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
        STATE.bin_path,
        T.LINEAGE_SPECS["LINEAGE-T01"],
        lineage_runner=lambda s: (copy.deepcopy(mutated), "", ""),
    )
    check(ok_ev and not err_kind, f"evaluate_lineage failed: {err_kind} {eval_findings}")
    return "SIMULATED_RENUMBERING reference ids 0->21, table_id unchanged 0"


@ri("RI-34", "L-R09 both ID spaces independently renumbered (T01 and JOIN)", "real CLI doc + simulated renumbering")
def ri34():
    t01 = renumber_lineage(real_lineage_doc("LINEAGE-T01"), table_map={0: 7}, ref_map={0: 21})
    ok, findings = T.validate_lineage_doc(t01, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok, f"T01 dual renumbering rejected: {findings}")
    check(
        lineage_identity_rows(t01)
        == [("output:s", 7, 21, ("t",), "t", "amount", "direct", "t.amount")],
        f"T01 dual identity={lineage_identity_rows(t01)}",
    )
    join = renumber_lineage(
        real_lineage_doc("LINEAGE-JOIN"),
        table_map={0: 7, 1: 9},
        ref_map={0: 21, 1: 34},
    )
    ok, findings = T.validate_lineage_doc(join, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok, f"JOIN dual renumbering rejected: {findings}")
    check(
        lineage_identity_rows(join)
        == [
            ("output:s", 9, 34, ("u",), "u", "amount", "direct", "u.amount"),
            ("predicate", 7, 21, ("t",), "t", "id", "predicate", "t.id"),
            ("predicate", 9, 34, ("u",), "u", "k", "predicate", "u.k"),
        ],
        f"JOIN dual identity={lineage_identity_rows(join)}",
    )
    for cid, doc in (("LINEAGE-T01", t01), ("LINEAGE-JOIN", join)):
        ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
            STATE.bin_path,
            T.LINEAGE_SPECS[cid],
            lineage_runner=lambda s, payload=doc: (copy.deepcopy(payload), "", ""),
        )
        check(ok_ev and not err_kind, f"{cid} evaluate_lineage failed: {err_kind} {eval_findings}")
    return "SIMULATED dual-space renumbering (physical 7/9, reference 21/34) accepted for T01 and JOIN"


@ri("RI-35", "L-R11/L-R12 non-semantic order changes and self-chosen legal combinations", "real CLI doc + simulated equivalent changes")
def ri35():
    join = real_lineage_doc("LINEAGE-JOIN")
    t01 = real_lineage_doc("LINEAGE-T01")
    self_doc = real_lineage_doc_safe()
    variants: list[tuple[str, str, dict]] = []

    rev_pred = copy.deepcopy(join)
    rev_pred["predicate_sources"] = list(reversed(rev_pred["predicate_sources"]))
    variants.append(("L-R11-predicate-order", "LINEAGE-JOIN", rev_pred))

    rev_tables = copy.deepcopy(join)
    rev_tables["source_tables"] = list(reversed(rev_tables["source_tables"]))
    variants.append(("L-R11-source-table-order", "LINEAGE-JOIN", rev_tables))

    perm_ref = renumber_lineage(self_doc, ref_map={0: 1, 1: 0})
    variants.append(("L-R12-selfjoin-ref-permutation", "SELF-JOIN", perm_ref))

    t01_far = renumber_lineage(t01, table_map={0: 42}, ref_map={0: 99})
    variants.append(("L-R12-t01-far-ids", "LINEAGE-T01", t01_far))

    combo = renumber_lineage(
        join, table_map={0: 3, 1: 8}, ref_map={0: 12, 1: 45}
    )
    combo["predicate_sources"] = list(reversed(combo["predicate_sources"]))
    variants.append(("L-R12-join-renumber-reverse", "LINEAGE-JOIN", combo))

    self_spec = T.build_lineage_spec(
        "from a=t\njoin b=t (a.id == b.id)\nselect {x=a.amount,y=b.amount}\n",
        {"a_ref": (["t"], "a"), "b_ref": (["t"], "b")},
        [
            {
                "index": 0,
                "name": "x",
                "sources": [{"relation": "a_ref", "column": "amount", "role": "direct"}],
                "required_transforms": ("joined",),
            },
            {
                "index": 1,
                "name": "y",
                "sources": [{"relation": "b_ref", "column": "amount", "role": "direct"}],
                "required_transforms": ("joined",),
            },
        ],
        [
            {"relation": "a_ref", "column": "id", "role": "predicate"},
            {"relation": "b_ref", "column": "id", "role": "predicate"},
        ],
    )
    for label, cid, doc in variants:
        spec = self_spec if cid == "SELF-JOIN" else T.LINEAGE_SPECS[cid]
        ok, findings = T.validate_lineage_doc(doc, spec)
        check(ok, f"[{label}] rejected: {findings}")
        ok_ev, _, _, err_kind, eval_findings = T.evaluate_lineage(
            STATE.bin_path,
            spec,
            lineage_runner=lambda s, payload=doc: (copy.deepcopy(payload), "", ""),
        )
        check(ok_ev and not err_kind, f"[{label}] evaluate_lineage failed: {err_kind} {eval_findings}")
    # Permutation keeps per-instance consistency for self-join.
    check(
        lineage_identity_rows(perm_ref)
        == [
            ("output:x", 0, 1, ("t",), "a", "amount", "direct", "t.amount"),
            ("output:y", 0, 0, ("t",), "b", "amount", "direct", "t.amount"),
            ("predicate", 0, 1, ("t",), "a", "id", "predicate", "t.id"),
            ("predicate", 0, 0, ("t",), "b", "id", "predicate", "t.id"),
        ],
        f"permuted self-join identity={lineage_identity_rows(perm_ref)}",
    )
    return f"{len(variants)} non-semantic order / self-chosen legal combinations accepted (SIMULATED where renumbered)"


@ri("RI-36", "full 801 positive: Probe A legal wildcard table alias (sql.postgres-A)", "real structure + complete 801 run")
def ri36():
    sql = "SELECT a.*, a.amount * 2 AS amount FROM t AS a"
    target_res, summary = run_dialect_positive_injection(
        "sql.postgres", "A", sql, label="full-positive-probeA-wildcard-alias"
    )
    check(target_res.notes.get("engine_status") == "NOT_EXECUTED", "non-sqlite must not claim execution")
    return (
        f"DIALECT-sql.postgres-A MATCH (STRUCTURE_VERIFIED); baseline exit {summary['baseline_exit']}, "
        f"strict delta +0/-0, classifications={summary['classifications']}"
    )


@ri("RI-37", "full 801 positive: Probe A explicit alias + Probe B qualifier/alias", "real structure + real SQLite engine + complete 801 run")
def ri37():
    details = []
    for target, probe, sql, engine in (
        ("sql.sqlite", "A", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a", "CLEAN"),
        ("sql.postgres", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t', None),
        ("sql.sqlite", "B", 'SELECT a.id AS x, a.amount AS "X" FROM t AS a', "CLEAN_QUERY_OUTPUT"),
        ("sql.mysql", "B", "SELECT `a`.`id` AS `x`, `a`.`amount` AS `X` FROM `t` AS `a`", None),
    ):
        res, summary = run_dialect_positive_injection(
            target, probe, sql, label=f"full-positive-{target}-{probe}-{engine}", expected_engine=engine
        )
        details.append(
            f"{res.case_id}={res.status.value}/{summary['classifications'][res.case_id]}"
        )
    return "; ".join(details) + "; baseline exit 0, strict delta +0/-0 for all"


@ri("RI-38", "full 801 positive: LINEAGE-T01 and LINEAGE-JOIN legal internal ID renumbering", "real CLI lineage + simulated renumbering + complete 801 run")
def ri38():
    t01_mut = renumber_lineage(
        real_lineage_doc("LINEAGE-T01"), table_map={0: 7}, ref_map={0: 21}
    )
    s1 = run_lineage_positive_injection(
        "LINEAGE-T01", t01_mut, label="full-positive-lineage-t01-renumber"
    )
    join_mut = renumber_lineage(
        real_lineage_doc("LINEAGE-JOIN"),
        table_map={0: 7, 1: 9},
        ref_map={0: 21, 1: 34},
    )
    s2 = run_lineage_positive_injection(
        "LINEAGE-JOIN", join_mut, label="full-positive-lineage-join-renumber"
    )
    return (
        "T01 renumber: LINEAGE-T01=" + s1["classifications"]["LINEAGE-T01"]
        + ", LINEAGE-AGREE-T01=" + s1["classifications"]["LINEAGE-AGREE-T01"]
        + "; JOIN renumber: LINEAGE-JOIN=" + s2["classifications"]["LINEAGE-JOIN"]
        + ", LINEAGE-AGREE-JOIN=" + s2["classifications"]["LINEAGE-AGREE-JOIN"]
        + "; baseline exit 0, strict delta +0/-0 (SIMULATED_RENUMBERING, not compiler repairs)"
    )


@ri("RI-39", "known-failure repair full 801: UNEXPECTED_PASS, strict removes target, baseline unchanged", "real SQLite repair + complete 801 run")
def ri39():
    count = 0
    details = []
    for label, repaired in (
        ("matrix D0-OPEN-T01-C03-VIEW", repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")),
        ("mid MID-D0-OPEN-T01-VIEW", repair_mid_case("D0", "OPEN", "T01", "VIEW")),
        ("mid MID-D0-OPEN-T02-VIEW", repair_mid_case("D0", "OPEN", "T02", "VIEW")),
    ):
        marked = mark_simulated([repaired])[0]
        summary = assert_known_failure_repair(marked, label=label)
        check(
            summary["baseline_exit"] == 1
            and summary["classifications"][marked.case_id] == "UNEXPECTED_PASS"
            and summary["strict_removed"] == [marked.case_id],
            f"[{label}] unexpected repair summary {summary}",
        )
        count += 1
        details.append(
            f"{marked.case_id}: UNEXPECTED_PASS, strict removed 1, known_failure_count="
            f"{summary['known_failure_count']}"
        )
    return f"{count} known-failure repairs -> " + "; ".join(details) + "; frozen baseline untouched"


@ri("RI-40", "positive/full-run guards self-invalidation", "complete-run helper negative self-tests")
def ri40():
    control_id = "DIALECT-sql.postgres-A"
    control_result = by_id(STATE.seed_results, control_id)

    # 1) Injection has no effect (replacement identical to control).
    expect_guard_error(
        "unchanged-replacement",
        lambda: assert_full_positive_injection(
            [copy.deepcopy(control_result)],
            expected_status={control_id: T.Status.MATCH},
            label="noop",
        ),
        "injection did not change actual result",
    )
    # 2) Unknown target ID.
    unknown = copy.deepcopy(control_result)
    unknown.case_id = "NOPE-UNKNOWN"
    expect_guard_error(
        "unknown-target",
        lambda: assert_full_positive_injection(
            [unknown],
            expected_status={"NOPE-UNKNOWN": T.Status.MATCH},
            label="unknown",
        ),
        "unknown injection target",
    )
    # 3) Duplicate replacement IDs.
    dup1 = copy.deepcopy(control_result)
    dup1.notes = dict(dup1.notes)
    dup1.notes["debug_marker"] = "dup1"
    dup2 = copy.deepcopy(control_result)
    dup2.notes = dict(dup2.notes)
    dup2.notes["debug_marker"] = "dup2"
    expect_guard_error(
        "duplicate-ids",
        lambda: assert_full_positive_injection(
            [dup1, dup2],
            expected_status={control_id: T.Status.MATCH},
            label="duplicate",
        ),
        "duplicate replacement IDs",
    )
    # 4) Injection count mismatch (target not actually hit).
    changed = copy.deepcopy(control_result)
    changed.notes = dict(changed.notes)
    changed.notes["debug_marker"] = "changed"
    expect_guard_error(
        "injection-count-miss",
        lambda: assert_full_positive_injection(
            [changed],
            expected_status={control_id: T.Status.MATCH},
            injection_count=0,
            expected_injection_count=1,
            label="miss",
        ),
        "injection count 0 != expected 1",
    )
    # 5) Error placed on an unrelated case ID rather than the expected target.
    other = by_id(STATE.seed_results, "DIALECT-sql.postgres-B")
    other_changed = copy.deepcopy(other)
    other_changed.notes = dict(other_changed.notes)
    other_changed.notes["debug_marker"] = "other"
    expect_guard_error(
        "unrelated-case",
        lambda: T.assemble_full_injection(
            STATE.seed_results,
            [other_changed],
            STATE.inventory,
            expected_affected_ids={control_id},
        ),
        "!= expected affected",
    )
    # 6) Polluted control group is detected before positive injection.
    degraded = T.run_matrix_case(
        FixedSQLCompiler("SELECT 31 AS s", STATE.bin_path),
        "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    polluted_control = replace_results(copy.deepcopy(STATE.seed_results), [degraded])
    expect_guard_error(
        "polluted-control",
        lambda: T.validate_full_injection(
            polluted_control,
            [changed],
            STATE.inventory,
            STATE.obligations,
            STATE.baseline,
            expected_status={control_id: T.Status.MATCH},
            expected_classification={control_id: "EXPECTED_MATCH"},
            expected_affected_ids={control_id},
        ),
        "control baseline is not green before injection",
    )
    # 7) Known-failure repair cannot masquerade as a category-A positive pass.
    repaired = mark_simulated([repair_matrix_case("D0", "OPEN", "T01", "C03", "VIEW")])[0]
    expect_guard_error(
        "repair-misclassified-as-positive",
        lambda: assert_full_positive_injection(
            [repaired],
            expected_status={repaired.case_id: T.Status.MATCH},
            expected_classification={repaired.case_id: "EXPECTED_MATCH"},
            label="repair-as-positive",
        ),
        "baseline classifications differ",
    )
    # 8) Infrastructure baseline failure is not accepted as a green control.
    broken_baseline = copy.deepcopy(STATE.baseline)
    broken_baseline["known_failures"] = []
    expect_guard_error(
        "baseline-infrastructure",
        lambda: T.validate_full_injection(
            STATE.seed_results,
            [changed],
            STATE.inventory,
            STATE.obligations,
            broken_baseline,
            expected_status={control_id: T.Status.MATCH},
            expected_classification={control_id: "EXPECTED_MATCH"},
            expected_affected_ids={control_id},
        ),
        "control baseline is not green before injection",
    )
    # 9) Missing result coverage is rejected as incomplete control.
    missing_control = [r for r in STATE.seed_results if r.case_id != control_id]
    expect_guard_error(
        "coverage-missing",
        lambda: T.validate_full_injection(
            missing_control,
            [changed],
            STATE.inventory,
            STATE.obligations,
            STATE.baseline,
            expected_status={control_id: T.Status.MATCH},
            expected_classification={control_id: "EXPECTED_MATCH"},
            expected_affected_ids={control_id},
        ),
        "control length != 801 inventory",
    )
    return "9 guard self-invalidations rejected (no-op, unknown, duplicate, count miss, unrelated, polluted control, repair-as-positive, infra baseline, coverage)"


@ri("RI-41", "statistics control group: separate current/frozen/strict/drift/coverage counters", "real 801 control group + structured statistics")
def ri41():
    ev, st = stats_for(STATE.seed_results, mode="baseline")
    cur = st["current_results"]
    frozen = st["frozen_baseline"]
    evs = st["evaluation"]
    check(st["partial"] is False, "control must not be partial")
    check(cur["total"] == 801, f"total={cur['total']}")
    check(
        cur["by_status"]
        == {
            "MATCH": 570,
            "VALUE_MISMATCH": 168,
            "COLUMN_IDENTITY_MISMATCH": 48,
            "SHAPE_MISMATCH": 2,
            "OPEN_QUESTION": 12,
            "NOT_RUN": 1,
        },
        f"by_status={cur['by_status']}",
    )
    check(
        cur["by_defect_and_status"]
        == {
            "B03": {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162},
            "B04": {"COLUMN_IDENTITY_MISMATCH": 6, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 6},
        },
        f"current defect x status={cur['by_defect_and_status']}",
    )
    check(cur["by_defect_total"] == {"B03": 204, "B04": 14}, f"current totals={cur['by_defect_total']}")
    check(
        frozen["available"] is True and frozen["total"] == 218,
        f"frozen baseline total={frozen['total']}",
    )
    check(
        frozen["by_defect_and_failure_kind"]
        == {
            "B03": {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162},
            "B04": {"COLUMN_IDENTITY_MISMATCH": 6, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 6},
        },
        f"frozen defect x kind={frozen['by_defect_and_failure_kind']}",
    )
    check(
        frozen["by_failure_kind"]
        == {"COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168},
        f"frozen by_failure_kind={frozen['by_failure_kind']}",
    )
    check(
        frozen["by_defect_total"] == {"B03": 204, "B04": 14},
        f"frozen totals={frozen['by_defect_total']}",
    )
    # Arithmetic consistency derived from the actual buckets (not hard-coded in
    # the statistics function):
    check(sum(cur["by_status"].values()) == 801, "by_status sum != 801")
    check(sum(cur["by_defect_total"].values()) == 218, "defect totals sum != 218")
    check(sum(frozen["by_failure_kind"].values()) == 218, "frozen kinds sum != 218")
    check(570 + 218 + 13 == 801, "MATCH + failures + unresolved != 801")
    check(168 + 48 + 2 == 218 and 204 + 14 == 218, "failure cross-sums inconsistent")
    check(
        cur["real_total"] == 801
        and cur["simulated_count"] == 0
        and cur["real_by_status"] == cur["by_status"]
        and cur["real_by_defect_and_status"] == cur["by_defect_and_status"],
        "control real/simulated separation failed",
    )
    check(
        evs["mode"] == "baseline"
        and evs["exit_code"] == 0
        and evs["baseline_matched"] is True
        and evs["baseline_invalid"] is False
        and evs["baseline_drift_count"] == 0
        and evs["new_failures"] == []
        and evs["unexpected_passes"] == []
        and evs["signature_drifts"] == []
        and evs["coverage_error_count"] == 0
        and evs["harness_error_count"] == 0
        and evs["required_upstream_error"] is None,
        f"control evaluation stats={evs}",
    )
    check(
        evs["strict_violation_count"] == 218
        and evs["strict_violations_by_status"]
        == {"COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168},
        f"strict violation stats={evs['strict_violation_count']} {evs['strict_violations_by_status']}",
    )
    check(
        evs["allowed_unresolved_count"] == 13
        and evs["allowed_unresolved_by_status"] == {"NOT_RUN": 1, "OPEN_QUESTION": 12},
        f"allowed unresolved stats={evs['allowed_unresolved_count']} {evs['allowed_unresolved_by_status']}",
    )
    check(
        evs["known_failure_count"] == 218
        and evs["expected_match_count"] == 570
        and evs["unresolved_count"] == 13,
        f"baseline counts={evs['known_failure_count']}/{evs['expected_match_count']}/{evs['unresolved_count']}",
    )
    check(
        st["coverage"]["expected"] == 801
        and st["coverage"]["result_total"] == 801
        and st["coverage"]["unique_result_ids"] == 801
        and st["coverage"]["complete"] is True
        and st["coverage"]["missing_ids"] == []
        and st["coverage"]["extra_ids"] == []
        and st["coverage"]["duplicate_ids"] == []
        and st["coverage"]["partial"] is False,
        f"coverage={st['coverage']}",
    )
    check(st["upstream"]["available"] is False, "upstream must be reported unavailable")
    check(ev.exit_code == 0, f"control baseline exit={ev.exit_code}")
    return (
        "control 801: B03 VALUE=162 COLUMN=42 T=204; B04 VALUE=6 COLUMN=6 SHAPE=2 T=14; "
        "total=218; 570+218+13=801; strict=218; unresolved=13; drift=0; harness=0; partial=False"
    )


@ri("RI-42", "statistics mutation tests (8 required mutations + exclusions)", "real results + structured statistics")
def ri42():
    base = STATE.seed_results
    ev0, st0 = stats_for(base, mode="baseline")
    check(st0["current_results"]["total"] == 801, "base stats not 801")

    # (1) A previously MATCH case gains a real semantic failure.
    degraded = T.run_matrix_case(
        FixedSQLCompiler("SELECT 31 AS s", STATE.bin_path),
        "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    cid_new = degraded.case_id
    check(by_id(base, cid_new).status is T.Status.MATCH, "mutation target not MATCH")
    check(degraded.status is T.Status.VALUE_MISMATCH, f"degraded got {degraded.status}")
    mut = replace_results(copy.deepcopy(base), [degraded])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(cur["by_status"]["VALUE_MISMATCH"] == 169, f"new failure by_status={cur['by_status']}")
    check(cur["by_status"]["MATCH"] == 569, f"new failure MATCH={cur['by_status']['MATCH']}")
    check(
        cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 163
        and cur["by_defect_total"]["B03"] == 205
        and sum(cur["by_defect_total"].values()) == 219,
        f"new failure defect stats={cur['by_defect_and_status']}",
    )
    check(evs["new_failures"] == [cid_new], f"new_failures={evs['new_failures']}")
    check(cid_new in evs["strict_violation_ids"] and evs["strict_violation_count"] == 219,
          "new failure missing from strict violations")
    check(
        evs["baseline_drift_count"] == 1 and cid_new in evs["baseline_drift_errors"][0],
        f"drift={evs['baseline_drift_errors'][:2]}",
    )
    check(st["frozen_baseline"]["total"] == 218, "frozen baseline count changed by current mutation")

    # (2) A frozen known failure is genuinely repaired -> UNEXPECTED_PASS.
    repaired = mark_simulated([repair_mid_case("D0", "OPEN", "T01", "VIEW")])[0]
    cid_fix = repaired.case_id
    check(
        by_id(base, cid_fix).status is T.Status.COLUMN_IDENTITY_MISMATCH,
        "repair target not a known failure",
    )
    mut = replace_results(copy.deepcopy(base), [repaired])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(
        cur["by_status"]["MATCH"] == 571
        and cur["by_status"]["COLUMN_IDENTITY_MISMATCH"] == 47,
        f"repair by_status={cur['by_status']}",
    )
    check(
        cur["by_defect_and_status"]["B03"]["COLUMN_IDENTITY_MISMATCH"] == 41
        and cur["by_defect_total"]["B03"] == 203
        and sum(cur["by_defect_total"].values()) == 217,
        f"repair current defects={cur['by_defect_and_status']}",
    )
    check(
        evs["unexpected_passes"] == [cid_fix]
        and evs["new_failures"] == []
        and evs["strict_violation_count"] == 217
        and cid_fix not in evs["strict_violation_ids"]
        and evs["baseline_drift_count"] == 1,
        f"repair evaluation={evs}",
    )
    check(
        st["frozen_baseline"]["by_defect_total"] == {"B03": 204, "B04": 14}
        and st["frozen_baseline"]["total"] == 218,
        "frozen baseline distribution overwritten by repair",
    )
    check(repaired.notes.get("simulated") is True, "repair not marked simulated")

    # (3) A known failure changes failure category (VALUE -> SHAPE).
    bad_shape = T.run_matrix_case(
        FixedSQLCompiler(
            "SELECT 30 AS s, 23 AS extra UNION ALL SELECT 1000, 42", STATE.bin_path
        ),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], T.C_BY_CODE["C03"], "VIEW",
    )
    cid_shape = bad_shape.case_id
    check(
        bad_shape.status is T.Status.SHAPE_MISMATCH,
        f"category-change target got {bad_shape.status}",
    )
    mut = replace_results(copy.deepcopy(base), [bad_shape])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(
        cur["by_status"]["VALUE_MISMATCH"] == 167 and cur["by_status"]["SHAPE_MISMATCH"] == 3,
        f"category change by_status={cur['by_status']}",
    )
    check(
        cur["by_defect_and_status"]["B03"]
        == {"COLUMN_IDENTITY_MISMATCH": 42, "SHAPE_MISMATCH": 1, "VALUE_MISMATCH": 161}
        and cur["by_defect_total"]["B03"] == 204
        and sum(cur["by_defect_total"].values()) == 218,
        f"category change defects={cur['by_defect_and_status']}",
    )
    check(
        evs["changed_failures"] == [cid_shape]
        and evs["signature_drifts"] == [cid_shape]
        and evs["new_failures"] == []
        and evs["baseline_drift_count"] == 1
        and evs["strict_violation_count"] == 218,
        f"category change evaluation={evs}",
    )
    check(
        st["frozen_baseline"]["by_failure_kind"]
        == {"COLUMN_IDENTITY_MISMATCH": 48, "SHAPE_MISMATCH": 2, "VALUE_MISMATCH": 168},
        "frozen baseline distribution changed by current category drift",
    )

    # (4) Partial run is explicitly marked partial and never looks full.
    ids = ["DIALECT-sql.postgres-A", "LINEAGE-T01"]
    inv = {cid: STATE.inventory[cid] for cid in ids}
    obl = {cid: STATE.obligations[cid] for cid in ids}
    partial_results = [copy.deepcopy(by_id(base, cid)) for cid in ids]
    evp = eval_partial(partial_results, ids, mode="strict")
    stp = T.build_run_statistics(
        partial_results,
        baseline=STATE.baseline,
        inventory_map=inv,
        obligations=obl,
        evaluation=evp,
        partial=True,
        upstream_available=False,
    )
    check(stp["partial"] is True and stp["coverage"]["partial"] is True, "partial flag missing")
    check(
        stp["current_results"]["total"] == 2
        and stp["coverage"]["expected"] == 2
        and stp["coverage"]["result_total"] == 2
        and stp["coverage"]["complete"] is True,
        f"partial coverage={stp['coverage']}",
    )
    check(
        stp["coverage"]["expected"] != len(STATE.inventory)
        and stp["current_results"]["total"] != 801,
        "partial run must not present 801 totals",
    )
    check(
        stp["evaluation"]["mode"] == "strict"
        and stp["evaluation"]["baseline_matched"] is None,
        f"partial evaluation={stp['evaluation']}",
    )
    check(stp["frozen_baseline"]["total"] == 218, "frozen baseline missing in partial report")

    # (5a) A REQUIRED MATCH case turns into an unresolved OPEN_QUESTION.
    cid_req = "DIALECT-sql.postgres-A"
    unres = copy.deepcopy(by_id(base, cid_req))
    unres.status = T.Status.OPEN_QUESTION
    unres.detail = "injected unresolved"
    unres.notes = dict(unres.notes)
    unres.notes["project_checks_executed"] = True
    mut = replace_results(copy.deepcopy(base), [unres])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(cur["by_status"]["OPEN_QUESTION"] == 13, f"new unresolved by_status={cur['by_status']}")
    check(
        cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"]
        and sum(cur["by_defect_total"].values()) == 218,
        "OPEN_QUESTION was counted as a real SQL defect",
    )
    check(
        evs["new_failures"] == [cid_req]
        and cid_req in evs["strict_violation_ids"]
        and evs["strict_violation_count"] == 219
        and evs["allowed_unresolved_count"] == 13,
        f"required unresolved evaluation={evs}",
    )

    # (5b) An ADJUDICATION_PENDING case loses its evidence -> illegal unresolved.
    pending_id = "R01-OPEN-ALIAS-FIRST"
    pending_base = by_id(base, pending_id)
    check(
        pending_base.status is T.Status.OPEN_QUESTION
        and STATE.obligations[pending_id] == T.OBLIGATION_ADJUDICATION_PENDING,
        "pending fixture precondition failed",
    )
    illegal = copy.deepcopy(pending_base)
    illegal.notes = dict(illegal.notes)
    illegal.notes["project_checks_executed"] = False
    mut = replace_results(copy.deepcopy(base), [illegal])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(
        cur["by_status"]["OPEN_QUESTION"] == 12
        and cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"],
        "illegal unresolved polluted defect counts",
    )
    check(
        pending_id in evs["new_failures"]
        and pending_id in evs["strict_violation_ids"]
        and evs["allowed_unresolved_count"] == 12
        and evs["strict_violation_count"] == 219,
        f"illegal unresolved evaluation={evs}",
    )

    # (6) Coverage missing and duplicate results.
    cid_cov = "DIALECT-sql.postgres-A"
    missing = [copy.deepcopy(r) for r in base if r.case_id != cid_cov]
    evm = eval_full(missing)
    stm = T.build_run_statistics(
        missing,
        baseline=STATE.baseline,
        inventory_map=STATE.inventory,
        obligations=STATE.obligations,
        evaluation=evm,
        partial=False,
        upstream_available=False,
    )
    check(
        stm["coverage"]["missing_ids"] == [cid_cov]
        and stm["coverage"]["complete"] is False
        and stm["current_results"]["total"] == 800
        and stm["evaluation"]["coverage_error_count"] >= 1
        and any(cid_cov in e for e in stm["evaluation"]["coverage_errors"]),
        f"missing coverage stats={stm['coverage']} errors={stm['evaluation']['coverage_errors']}",
    )
    duplicate = [copy.deepcopy(r) for r in base] + [copy.deepcopy(by_id(base, cid_cov))]
    evd = eval_full(duplicate)
    std = T.build_run_statistics(
        duplicate,
        baseline=STATE.baseline,
        inventory_map=STATE.inventory,
        obligations=STATE.obligations,
        evaluation=evd,
        partial=False,
        upstream_available=False,
    )
    check(
        std["coverage"]["duplicate_ids"] == [cid_cov]
        and std["coverage"]["complete"] is False
        and std["coverage"]["unique_result_ids"] == 801
        and std["current_results"]["total"] == 802
        and std["current_results"]["by_status"]["MATCH"] == 571
        and std["evaluation"]["coverage_error_count"] >= 1,
        f"duplicate coverage stats={std['coverage']}",
    )

    # (7) Confirmed failure without defect value -> UNSPECIFIED, not dropped.
    cid_nod = "D0-OPEN-T01-C03-VIEW"
    nod = copy.deepcopy(by_id(base, cid_nod))
    nod.defect = None
    mut = replace_results(copy.deepcopy(base), [nod])
    ev, st = stats_for(mut, mode="baseline")
    cur = st["current_results"]
    check(
        cur["by_defect_and_status"].get("UNSPECIFIED") == {"VALUE_MISMATCH": 1},
        f"unspecified bucket missing: {cur['by_defect_and_status']}",
    )
    check(
        cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 161
        and sum(cur["by_defect_total"].values()) == 218
        and cur["by_defect_total"].get("UNSPECIFIED") == 1,
        f"unspecified total={cur['by_defect_total']}",
    )
    check(nod.status is T.Status.VALUE_MISMATCH and nod.defect is None, "fixture not defect-free")

    # (8) Frozen baseline distribution differs from current execution.
    base_copy = copy.deepcopy(STATE.baseline)
    base_copy["known_failures"] = [
        e for e in base_copy["known_failures"] if e.get("case_id") != cid_nod
    ]
    ev, st = stats_for(base, mode="baseline", baseline=base_copy)
    cur, evs = st["current_results"], st["evaluation"]
    check(
        st["frozen_baseline"]["total"] == 217
        and st["frozen_baseline"]["by_defect_total"] == {"B03": 203, "B04": 14},
        f"frozen baseline mutation stats={st['frozen_baseline']}",
    )
    check(
        cur["by_defect_total"] == {"B03": 204, "B04": 14}
        and cur["by_defect_and_status"]["B03"]["VALUE_MISMATCH"] == 162,
        "current execution distribution should be unaffected by baseline copy",
    )
    check(
        cid_nod in evs["new_failures"] and evs["baseline_drift_count"] == 1,
        f"frozen/current divergence not classified: {evs}",
    )

    # Exclusions: OPEN_QUESTION / HARNESS_ERROR are never real defects, even if
    # a defect label is attached; simulated results are separated from real.
    open_with_defect = copy.deepcopy(pending_base)
    open_with_defect.defect = "B03"
    mut = replace_results(copy.deepcopy(base), [open_with_defect])
    ev, st = stats_for(mut, mode="baseline")
    cur = st["current_results"]
    check(
        cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"]
        and sum(cur["by_defect_total"].values()) == 218,
        "OPEN_QUESTION with defect label was counted as real defect",
    )
    harness_bad = copy.deepcopy(by_id(base, cid_req))
    harness_bad.status = T.Status.HARNESS_ERROR
    harness_bad.defect = "B03"
    harness_bad.detail = "injected harness failure"
    mut = replace_results(copy.deepcopy(base), [harness_bad])
    ev, st = stats_for(mut, mode="baseline")
    cur, evs = st["current_results"], st["evaluation"]
    check(
        evs["harness_error_count"] == 1
        and evs["harness_error_ids"] == [cid_req]
        and cur["by_status"].get("HARNESS_ERROR") == 1,
        f"harness error not reported separately: {evs}",
    )
    check(
        cur["by_defect_and_status"] == st0["current_results"]["by_defect_and_status"]
        and sum(cur["by_defect_total"].values()) == 218,
        "HARNESS_ERROR was counted as a compiler defect",
    )
    # Simulated repaired result: current view contains it, real view excludes it.
    sim_repair = repaired  # MID-D0-OPEN-T01-VIEW, simulated MATCH
    mut = replace_results(copy.deepcopy(base), [sim_repair])
    ev, st = stats_for(mut, mode="baseline")
    cur = st["current_results"]
    check(
        cur["simulated_count"] == 1
        and cur["simulated_case_ids"] == [sim_repair.case_id]
        and cur["real_total"] == 800
        and cur["total"] == 801,
        f"simulated separation totals={cur['simulated_count']}/{cur['real_total']}",
    )
    check(
        cur["real_by_status"]["MATCH"] == 570
        and cur["real_by_status"]["COLUMN_IDENTITY_MISMATCH"] == 47
        and cur["by_status"]["MATCH"] == 571,
        f"simulated real status={cur['real_by_status']} vs {cur['by_status']}",
    )
    check(
        cur["real_by_defect_total"] == {"B03": 203, "B04": 14}
        and cur["by_defect_total"] == {"B03": 203, "B04": 14}
        and cur["real_by_defect_and_status"]["B03"]["COLUMN_IDENTITY_MISMATCH"] == 41,
        f"simulated defect separation={cur['real_by_defect_and_status']} vs {cur['by_defect_and_status']}",
    )
    check(
        ev.baseline_diff["classifications"][sim_repair.case_id] == "UNEXPECTED_PASS",
        "simulated repair not classified UNEXPECTED_PASS",
    )
    # Simulated failure must also be excluded from the real defect counters.
    sim_fail = copy.deepcopy(by_id(base, "D0-OPEN-T01-C03-VIEW"))
    sim_fail.notes = dict(sim_fail.notes)
    sim_fail.notes["simulated"] = True
    sim_fail.notes["repair_injection"] = "SIMULATED_INDEPENDENT_SQL"
    mut = replace_results(copy.deepcopy(base), [sim_fail])
    ev, st = stats_for(mut, mode="baseline")
    cur = st["current_results"]
    check(
        cur["simulated_count"] == 1
        and cur["simulated_case_ids"] == [sim_fail.case_id]
        and cur["real_total"] == 800,
        f"simulated failure separation totals={cur['simulated_count']}/{cur['real_total']}",
    )
    check(
        cur["by_defect_and_status"]["B03"]
        == {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 162}
        and cur["real_by_defect_and_status"]["B03"]
        == {"COLUMN_IDENTITY_MISMATCH": 42, "VALUE_MISMATCH": 161}
        and cur["real_by_defect_total"] == {"B03": 203, "B04": 14},
        f"simulated failure leaked into real defects: "
        f"current={cur['by_defect_and_status']} real={cur['real_by_defect_and_status']}",
    )
    check(T.sha256_file(T.DEFAULT_BASELINE) == STATE.baseline_sha, "frozen baseline modified")
    return (
        "8 mutations + exclusions checked: new failure, UNEXPECTED_PASS, category drift, partial, "
        "required+illegal unresolved, coverage missing/duplicate, UNSPECIFIED defect, frozen/current divergence; "
        "OPEN_QUESTION/HARNESS_ERROR excluded from defects; simulated separated from real"
    )


@ri("RI-43", "legal comments, line endings and keyword-bearing comment text", "real structure + real SQLite where applicable")
def ri43():
    variants = [
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* ordinary WHERE LIMIT UNION text */"),
        ("sql.mysql", "A", "SELECT id, /* c */ amount * 2 AS amount, dept FROM t"),
        ("sql.mysql", "A", "-- WHERE 1=0 LIMIT 1\nSELECT id, amount * 2 AS amount, dept FROM t"),
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t -- WHERE 1=0"),
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t\r\n-- end"),
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t\r"),
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t\n\n-- Generated by MoonPRQL 0.3.1"),
        ("sql.mysql", "A", "  SELECT id, amount * 2 AS amount, dept FROM t ;  "),
        ("sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t /* legal LIMIT UNION */"),
        ("sql.postgres", "A", "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */"),
        ("sql.postgres", "A", "SELECT id, /* note */ amount * 2 AS amount, dept FROM t -- WHERE 1=0"),
        ("sql.sqlite", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* ordinary WHERE 1=0 */"),
        ("sql.sqlite", "A", "SELECT id, amount * 2 AS amount, dept FROM t -- legal LIMIT UNION\n"),
    ]
    sqlite_exec = 0
    for target, probe, sql in variants:
        verify_probe(sql, probe, f"RI-43-{target}-{probe}", target=target)
        if target == "sql.sqlite":
            cols, rows, engine = sqlite_exec_probe(sql, "A")
            check(
                engine["status"] == "OK" and engine["engine_binding"] == "CLEAN"
                and cols == ["id", "amount", "dept"]
                and rows == [[1, 18, "A"], [2, 4, "A"], [3, 26, "B"], [4, 12, "B"]],
                f"sqlite comment variant execution mismatch: {engine} cols={cols} rows={rows}",
            )
            sqlite_exec += 1
    return f"{len(variants)} legal comment/line-ending/whitespace forms verified; {sqlite_exec} executed on real SQLite"


@ri("RI-44", "legal integer-two expressions in both orders and paren forms", "real structure + real SQLite execution")
def ri44():
    postgres_cases = [
        "SELECT id, amount * 2 AS amount, dept FROM t",
        "SELECT id, 2 * amount AS amount, dept FROM t",
        "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a",
        "SELECT a.id, 2 * a.amount AS amount, a.dept FROM t AS a",
        "SELECT id, amount * (2) AS amount, dept FROM t",
        "SELECT id, (amount) * 2 AS amount, dept FROM t",
        "SELECT id, ((amount)) * ((2)) AS amount, dept FROM t",
        "SELECT *, amount * 2 AS amount FROM t",
        "SELECT id, amount * 2 AS amount, dept FROM t; -- legal",
    ]
    for sql in postgres_cases:
        verify_probe(sql, "A", "RI-44-pg", target="sql.postgres")
    sqlite_cases = [
        "SELECT id, amount * 2 AS amount, dept FROM t",
        "SELECT id, 2 * amount AS amount, dept FROM t",
        "SELECT id, (amount) * (2) AS amount, dept FROM t",
        "SELECT id, ((2 * amount)) AS amount, dept FROM t",
        "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a",
    ]
    for sql in sqlite_cases:
        verify_probe(sql, "A", "RI-44-sqlite", target="sql.sqlite")
        cols, rows, engine = sqlite_exec_probe(sql, "A")
        check(
            engine["status"] == "OK" and engine["engine_binding"] == "CLEAN"
            and cols == ["id", "amount", "dept"]
            and rows == [[1, 18, "A"], [2, 4, "A"], [3, 26, "B"], [4, 12, "B"]],
            f"sqlite integer expression rejected/mis-bound: {sql!r} {engine} cols={cols} rows={rows}",
        )
    return (
        f"{len(postgres_cases)} PostgreSQL integer forms verified; "
        f"{len(sqlite_cases)} SQLite forms verified and executed with clean binding"
    )


@ri("RI-45", "PostgreSQL legal quoted/unquoted identifier binding matrix", "real structure (PostgreSQL lexical policy)")
def ri45():
    cases = [
        ("a-alias-ref-a", "A", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS a"),
        ("A-alias-ref-a", "A", "SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS A"),
        ("A-alias-ref-A", "A", "SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS A"),
        ("A-alias-ref-q-a", "A", 'SELECT "a".id, "a".amount * 2 AS amount, "a".dept FROM t AS A'),
        ("q-a-alias-ref-A", "A", 'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "a"'),
        ("q-a-alias-ref-q-a", "A", 'SELECT "a".id, "a".amount * 2 AS amount, "a".dept FROM t AS "a"'),
        ("q-A-alias-ref-q-A", "A", 'SELECT "A".id, "A".amount * 2 AS amount, "A".dept FROM t AS "A"'),
        ("q-A-wildcard", "A", 'SELECT "A".*, "A".amount * 2 AS amount FROM t AS "A"'),
        ("q-A-wildcard-computed-quoted", "A", 'SELECT "A".*, "A"."amount" * 2 AS "amount" FROM t AS "A"'),
        ("escaped-double-quote", "A", 'SELECT "Ab""Cd".id, "Ab""Cd".amount * 2 AS amount, "Ab""Cd".dept FROM t AS "Ab""Cd"'),
        ("probe-B-real-output", "B", 'SELECT id AS x, amount AS "X" FROM t'),
        ("probe-B-all-quoted", "B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'),
        ("mixed-case-quoted-Ab", "A", 'SELECT "Ab".id, "Ab".amount * 2 AS amount, "Ab".dept FROM t AS "Ab"'),
    ]
    for label, probe, sql in cases:
        verify_probe(sql, probe, f"RI-45-{label}", target="sql.postgres")
    # Cross-check the target-specific contract table directly.
    table = [
        ("t AS a", "a", True),
        ("t AS A", "a", True),
        ("t AS A", "A", True),
        ("t AS A", '"a"', True),
        ('t AS "a"', "A", True),
        ('t AS "a"', '"a"', True),
        ('t AS "A"', '"A"', True),
        ('t AS "A"', "A", False),
        ('t AS "A"', "a", False),
        ("t AS a", '"A"', False),
        ('t AS "Ab"', '"Ab"', True),
        ('t AS "Ab"', "Ab", False),
    ]
    for decl, ref, expected_ok in table:
        sql = f"SELECT {ref}.id, {ref}.amount * 2 AS amount, {ref}.dept FROM {decl}"
        res = T.verify_dialect_probe_shape(sql, "A", "sql.postgres")
        ok = res["status"] == "STRUCTURE_VERIFIED"
        check(
            ok is expected_ok,
            f"PostgreSQL binding table {decl!r} <- {ref!r}: expected {expected_ok}, "
            f"got {res['status']} {res['findings']}",
        )
    return f"{len(cases)} legal cases verified; {len(table)} binding-table rows matched"


@ri("RI-46", "other dialect regressions and 26 real CLI outputs", "real CLI + real structure + real SQLite")
def ri46():
    dialect_forms = [
        ("sql.mysql", "B", "SELECT id AS x, amount AS `X` FROM t"),
        ("sql.mssql", "B", 'SELECT id AS x, amount AS "X" FROM t'),
        ("sql.snowflake", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
        ("sql.oracle", "B", 'SELECT "id" AS "x", "amount" AS "X" FROM "t"'),
        ("sql.sqlite", "B", 'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"'),
        ("sql.sqlite", "A", "SELECT id, amount * 2 AS amount, dept FROM t"),
        ("sql.mysql", "A", "SELECT id, amount * 2 AS amount, dept FROM t /* plain */"),
    ]
    for target, probe, sql in dialect_forms:
        verify_probe(sql, probe, f"RI-46-{target}-{probe}", target=target)
    # SQLite real execution of the quoted form.
    cols, rows, engine = sqlite_exec_probe(
        'SELECT "t"."id" AS "x", "t"."amount" AS "X" FROM "t"', "B"
    )
    check(
        engine["status"] == "OK" and cols == ["x", "X"]
        and rows == [[1, 9], [2, 2], [3, 13], [4, 6]],
        f"sqlite quoted B execution mismatch: {engine} cols={cols} rows={rows}",
    )
    real_count = 0
    for target in T.DIALECT_TARGETS:
        for probe in ("A", "B"):
            outcome = STATE.compiler.compile(T.DIALECT_SOURCES[probe], target)
            check(outcome.ok, f"{target}/{probe} compile failed rc={outcome.rc}")
            res = T.verify_dialect_probe_shape(outcome.sql, probe, target)
            check(
                res["status"] == "STRUCTURE_VERIFIED",
                f"real output {target}/{probe} rejected under its target: {res['findings']} sql={outcome.sql!r}",
            )
            real_count += 1
    dialect_results = [r for r in STATE.seed_results if r.group == "dialect"]
    check(len(dialect_results) == 26, f"dialect results={len(dialect_results)}")
    check(
        all(r.status is T.Status.MATCH for r in dialect_results),
        "real dialect control group changed status",
    )
    return (
        f"{len(dialect_forms)} dialect-specific forms verified; SQLite quoted B executed; "
        f"{real_count} real CLI outputs verified with their own targets"
    )


@ri("RI-47", "Windows console encoding compatibility (default/UTF-8/GBK/ASCII child processes)", "real subprocess stdout/stderr byte capture")
def ri47():
    code = (
        "import sys\n"
        f"sys.path.insert(0, {str(SCRIPT_DIR)!r})\n"
        "import test_semantic_contract_harness as H\n"
        "H._configure_console_output()\n"
        "fn = next(fn for code, title, fn in H.TESTS if code == 'FI-14')\n"
        "detail = fn()\n"
        "print('PASS FI-14: ' + detail)\n"
        "print('child-ok')\n"
    )
    modes = [
        ("default", {}),
        ("utf8", {"PYTHONIOENCODING": "utf-8:strict"}),
        ("gbk", {"PYTHONIOENCODING": "gbk:strict"}),
        ("ascii", {"PYTHONIOENCODING": "ascii:strict"}),
    ]
    checked = []
    for label, overrides in modes:
        env = dict(os.environ)
        env.pop("PYTHONIOENCODING", None)
        env.update(overrides)
        proc = subprocess.run(
            [sys.executable, "-B", "-c", code],
            capture_output=True,
            env=env,
            cwd=str(SCRIPT_DIR.parent),
        )
        out = proc.stdout
        err = proc.stderr
        check(
            proc.returncode == 0,
            f"[{label}] child rc={proc.returncode} stderr={err.decode('latin1', 'replace')[-600:]}",
        )
        check(b"PASS FI-14" in out and b"child-ok" in out,
              f"[{label}] missing completion marker in stdout: {out[:400]!r}")
        check(b"UnicodeEncodeError" not in err and b"Traceback" not in err,
              f"[{label}] child had encoding failure: {err.decode('latin1', 'replace')[-600:]}")
        if label == "gbk":
            check(b"\\xc9" in out,
                  f"[gbk] expected backslashreplace for unencodable U+00C9: {out[:400]!r}")
        if label == "ascii":
            check(b"\\xc9" in out and b"\\xe9" in out,
                  f"[ascii] expected backslashreplace escapes in stdout: {out[:400]!r}")
        if label == "utf8":
            check("É/é".encode("utf-8") in out,
                  f"[utf8] expected real Unicode bytes in stdout: {out[:400]!r}")
        checked.append(f"{label}:rc0")
    return (
        f"Unicode FI-14 fixture preserved; child-process output safe in "
        f"{', '.join(checked)}; byte capture shows no truncation"
    )


@ri("RI-48", "complete-801 positive lexical matrix P01..P10", "real structure + real SQLite + complete 801 run")
def ri48():
    cases = [
        ("P01", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* WHERE 1=0 LIMIT 1 UNION ALL */"),
        ("P02", "sql.mysql", "B",
         "SELECT id AS x, amount AS `X` FROM t /* legal comment */"),
        ("P03", "sql.postgres", "A",
         'SELECT "A".*, "A".amount * 2 AS amount FROM t AS "A"'),
        ("P04", "sql.postgres", "A",
         'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "a"'),
        ("P05", "sql.postgres", "A",
         'SELECT "a".id, "a".amount * 2 AS amount, "a".dept FROM t AS A'),
        ("P06", "sql.postgres", "B",
         'SELECT id AS x, amount AS "X" FROM t /* legal */'),
        ("P07", "sql.postgres", "A",
         "SELECT id, (amount * (2)) AS amount, dept FROM t"),
        ("P08", "sql.sqlite", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- legal"),
        ("P09", "sql.sqlite", "A",
         "SELECT id, 2 * amount AS amount, dept FROM t"),
        ("P10", "sql.postgres", "A",
         'SELECT "a".id, ("a".amount) * ((2)) AS amount, "a".dept FROM t AS "a" /* legal UNION LIMIT */'),
    ]
    for label, target, probe, sql in cases:
        res, summary = run_dialect_positive_injection(
            target, probe, sql, label=label
        )
        check(res.status is T.Status.MATCH, f"[{label}] status={res.status}")
        check(summary["baseline_exit"] == 0 and summary["strict_added"] == []
              and summary["strict_removed"] == [],
              f"[{label}] summary={summary}")
    return (
        f"{len(cases)} complete-801 positive lexical injections -> MATCH/EXPECTED_MATCH; "
        "baseline exit 0, no strict delta, other 800 cases untouched"
    )


@ri("RI-49", "SQLite integer vs real precision boundary evidence", "real SQLite execution evidence")
def ri49():
    values = [0, 1, -1, 9007199254740991, 9007199254740992, 9007199254740993]
    con = sqlite3.connect(":memory:")
    try:
        con.execute("CREATE TABLE p(amount INTEGER)")
        con.executemany("INSERT INTO p VALUES (?)", [(v,) for v in values])
        rows = con.execute(
            "SELECT amount, amount * 2, typeof(amount * 2), amount * 2.0, typeof(amount * 2.0) "
            "FROM p ORDER BY rowid"
        ).fetchall()
        literal = con.execute(
            "SELECT 9007199254740993 * 2, typeof(9007199254740993 * 2), "
            "9007199254740993 * 2.0, typeof(9007199254740993 * 2.0)"
        ).fetchone()
    finally:
        con.close()
    by_amount = {}
    for amount, int_val, int_type, real_val, real_type in rows:
        check(isinstance(int_val, int) and not isinstance(int_val, bool),
              f"integer product type wrong for {amount}: {int_val!r} ({int_type})")
        check(int_type == "integer", f"typeof(amount*2) mismatch for {amount}: {int_type}")
        check(int_val == amount * 2, f"integer product wrong for {amount}: {int_val}")
        check(isinstance(real_val, float) and real_type == "real",
              f"real product type wrong for {amount}: {real_val!r} ({real_type})")
        check(real_val == float(amount) * 2.0,
              f"real product wrong for {amount}: {real_val!r}")
        by_amount[amount] = (int_val, real_val)
    edge = by_amount[9007199254740993]
    check(
        edge == (18014398509481986, 18014398509481984.0)
        and edge[0] - int(edge[1]) == 2,
        f"2^53+1 precision gap mismatch: {edge}",
    )
    check(
        literal[0] == 18014398509481986 and literal[1] == "integer"
        and literal[2] == 18014398509481984.0 and literal[3] == "real",
        f"SQL literal precision mismatch: {literal}",
    )
    check(
        T.verify_dialect_probe_shape(
            "SELECT id, amount * 2 AS amount, dept FROM t", "A", "sql.sqlite"
        )["status"] == "STRUCTURE_VERIFIED",
        "SQLite integer-two structure must verify",
    )
    check(
        T.verify_dialect_probe_shape(
            "SELECT id, amount * 2.0 AS amount, dept FROM t", "A", "sql.sqlite"
        )["status"] == "STRUCTURE_MISMATCH",
        "SQLite float-two structure must be rejected",
    )
    return (
        f"{len(values)} values executed: amount*2 integer/exact vs amount*2.0 real; "
        "9007199254740993 gap=2 (18014398509481986 vs 18014398509481984); "
        "structure accepts integer and rejects 2.0"
    )


@ri("RI-50", "PostgreSQL legal nested block comments", "real structure + complete 801 run")
def ri50():
    variants = [
        ("P-N01-two-level", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* inner */ */"),
        ("P-N02-three-level", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b /* c */ */ */"),
        ("P-N03-inner-dashdash", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* inner */ -- */"),
        ("P-N04-fake-keywords", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* outer /* WHERE 1=0 */ LIMIT 1 */"),
        ("P-N05-between-items", "A",
         "SELECT\n  id,\n  amount /* outer /* inner */ */ * 2 AS amount,\n  dept\nFROM t"),
        ("P-N06-probe-B", "B",
         'SELECT\n  id AS x,\n  amount AS "X"\nFROM t /* a /* b */ */'),
        ("P-N07-ordinary-comments", "A",
         "SELECT id, /* ordinary */ amount * 2 AS amount, dept FROM t -- line\n/* plain */"),
        ("P-N07-line-comment", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- WHERE 1=0"),
        ("P-N07-multiline", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* line1\nline2\nline3 */"),
    ]
    for label, probe, sql in variants:
        verify_probe(sql, probe, f"RI-50-{label}", target="sql.postgres")
    depth = 128
    deep = (
        "SELECT id, amount * 2 AS amount, dept FROM t "
        + "/* " * depth
        + "nested text -- WHERE 1=0"
        + " */" * depth
    )
    started = time.perf_counter()
    deep_res = T.verify_dialect_probe_shape(deep, "A", "sql.postgres")
    elapsed = time.perf_counter() - started
    check(
        deep_res["status"] == "STRUCTURE_VERIFIED",
        f"[P-N08] depth-{depth} nested comment rejected: {deep_res['findings']}",
    )
    check(elapsed < 5.0, f"[P-N08] depth-{depth} nested comment took {elapsed:.3f}s")

    full_cases = [
        ("P01", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ */"),
        ("P02", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* a /* b /* c */ */ */"),
        ("P03", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- WHERE 1=0 */"),
        ("P04", "B",
         'SELECT id AS x, amount AS "X"\nFROM t /* a /* b */ */'),
    ]
    for label, probe, sql in full_cases:
        res, summary = run_dialect_positive_injection(
            "sql.postgres", probe, sql, label=f"RI-50-{label}"
        )
        check(res.status is T.Status.MATCH, f"[{label}] status={res.status}")
        check(
            summary["baseline_exit"] == 0 and summary["strict_added"] == []
            and summary["strict_removed"] == [],
            f"[{label}] summary={summary}",
        )
    return (
        f"{len(variants)} legal nested/ordinary comment forms verified; "
        f"depth-{depth} iterative scan verified in {elapsed:.4f}s; "
        f"{len(full_cases)} complete-801 positive injections -> MATCH"
    )


@ri("RI-51", "PostgreSQL legal non-empty quoted identifiers", "real structure + lexer token kinds + complete 801 run")
def ri51():
    variants = [
        ("P-I01-single-space", "A",
         'SELECT\n  " ".id,\n  " ".amount * 2 AS amount,\n  " ".dept\nFROM t AS " "'),
        ("P-I02-one-double-quote", "B",
         'SELECT\n  """".id AS x,\n  """".amount AS "X"\nFROM t AS """"'),
        ("P-I03-escaped-inner", "A",
         'SELECT\n  "a""b".id,\n  "a""b".amount * 2 AS amount,\n  "a""b".dept\nFROM t AS "a""b"'),
        ("P-I04-mixed-case", "A",
         'SELECT\n  "Ab".id,\n  "Ab".amount * 2 AS amount,\n  "Ab".dept\nFROM t AS "Ab"'),
        ("P-I05-comment-name", "A",
         'SELECT\n  "/*name*/".id,\n  "/*name*/".amount * 2 AS amount,\n  "/*name*/".dept\nFROM t AS "/*name*/"'),
        ("P-I05-comment-name-B", "B",
         'SELECT "/*name*/".id AS x, "/*name*/".amount AS "X" FROM t AS "/*name*/"'),
    ]
    for label, probe, sql in variants:
        verify_probe(sql, probe, f"RI-51-{label}", target="sql.postgres")

    # Lexical kind separation: empty string is a valid STRING token, while an
    # empty delimited identifier fails, and non-empty decoded names survive.
    str_tokens = T._tokenize_sql("SELECT '' FROM t", "sql.postgres")
    check(str_tokens is not None and ("STRING", "''") in str_tokens,
          f"[P-I06] empty string literal mis-lexed: {str_tokens}")
    check(T._tokenize_sql('SELECT "" FROM t', "sql.postgres") is None,
          "[P-I06] empty identifier must fail lexing")
    check(T._tokenize_sql('SELECT "" FROM t', "sql.sqlite") is not None,
          "[P-I06] sqlite identifier rule must stay unchanged")
    for literal, decoded in (
        ('" "', " "),
        ('""""', '"'),
        ('"a""b"', 'a"b'),
        ('"/*name*/"', "/*name*/"),
        ('"/*"', "/*"),
    ):
        tokens = T._tokenize_sql(f"SELECT {literal} FROM t", "sql.postgres")
        check(tokens is not None and ("IDENT_DQ", decoded) in tokens,
              f"[P-I06] literal {literal} not decoded to {decoded!r}: {tokens}")

    full_cases = [
        ("P05", "A",
         'SELECT " ".id, " ".amount * 2 AS amount, " ".dept FROM t AS " "'),
        ("P06", "B",
         'SELECT """".id AS x, """".amount AS "X" FROM t AS """"'),
        ("P07", "A",
         'SELECT "/*name*/".id, "/*name*/".amount * 2 AS amount, "/*name*/".dept FROM t AS "/*name*/"'),
        ("P08", "A",
         'SELECT "a""b".id, "a""b".amount * 2 AS amount, "a""b".dept FROM t AS "a""b" /* outer /* inner */ */'),
    ]
    for label, probe, sql in full_cases:
        res, summary = run_dialect_positive_injection(
            "sql.postgres", probe, sql, label=f"RI-51-{label}"
        )
        check(res.status is T.Status.MATCH, f"[{label}] status={res.status}")
        check(
            summary["baseline_exit"] == 0 and summary["strict_added"] == []
            and summary["strict_removed"] == [],
            f"[{label}] summary={summary}",
        )
    return (
        f"{len(variants)} legal non-empty quoted identifier forms verified; "
        f"empty STRING vs empty IDENT token separation confirmed; "
        f"{len(full_cases)} complete-801 positive injections -> MATCH"
    )


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description="Batch 1A Round 3 repair injection")
    p.add_argument("--bin", default=None, help="Path to built moonprql CLI binary")
    args = p.parse_args(argv)

    try:
        bin_path = T.resolve_bin(args.bin)
    except FileNotFoundError as exc:
        print(f"ENVIRONMENT ERROR: {exc}", file=sys.stderr)
        return 2

    STATE.bin_path = bin_path
    STATE.baseline_sha = T.sha256_file(T.DEFAULT_BASELINE)
    STATE.inventory = T.static_inventory()
    STATE.obligations = T.static_obligations(STATE.inventory)
    STATE.baseline = T.load_baseline(T.DEFAULT_BASELINE)
    STATE.compiler = T.Compiler(bin_path)
    STATE.repair = RepairCompiler(bin_path)

    print("Running one real complete baseline execution to seed scenarios...", flush=True)
    STATE.seed_results = T.collect_all_cases(
        STATE.compiler, None, None, "", False, tool_status="NOT_CONFIGURED"
    )
    sanity = eval_full(STATE.seed_results)
    if sanity.exit_code != 0 or not sanity.baseline_diff["matched"]:
        print("SETUP ERROR: real baseline does not match frozen baseline", file=sys.stderr)
        for err in (sanity.baseline_diff or {}).get("drift_errors", [])[:10]:
            print(f"  {err}", file=sys.stderr)
        return 2
    print(f"Seed run: {len(STATE.seed_results)} real cases, baseline matched (exit 0)")

    open_matrix_ids = {
        T.matrix_case_id(ds, "OPEN", t.code, c.code, method)
        for ds in T.DATASETS
        for t in T.T_OPS
        for c in T.CONSUMERS
        for method in ("VIEW", "CTAS")
    }
    STATE.open_matrix_results = T.run_matrix(STATE.repair, open_matrix_ids, False)
    open_mid_ids = {
        T.mid_case_id(ds, "OPEN", t.code, method)
        for ds in T.DATASETS
        for t in T.T_OPS
        for method in ("VIEW", "CTAS")
    }
    STATE.open_mid_results = T.run_mid(STATE.repair, open_mid_ids, False)
    STATE.b03_results = T.run_b03(STATE.repair)

    failures = 0
    for code, title, category, fn in TESTS:
        try:
            detail = fn()
        except Exception as exc:
            failures += 1
            print(f"FAIL {code} [{category}]: {title} -> {type(exc).__name__}: {exc}")
        else:
            print(f"PASS {code} [{category}]: {title} -> {detail}")

    # Boundary notes: what this repair set does NOT claim.
    b04_mid = by_id(STATE.seed_results, "B04-01-MID-VIEW")
    print(
        "BOUNDARY: B04-01-MID-VIEW real status="
        f"{b04_mid.status.value} (SQLite case-insensitive collision not faked or repaired)"
    )
    print(
        "BOUNDARY: 192 repaired results are SIMULATED and are not included in the real 801-case baseline"
    )
    print(
        "BOUNDARY: OPEN T06 business binding + preserved anonymous old amount are verified; "
        "R01 OPEN/CLOSED wildcard/alias adjudication remains PENDING"
    )

    after_sha = T.sha256_file(T.DEFAULT_BASELINE)
    if after_sha != STATE.baseline_sha:
        failures += 1
        print("FAIL BASELINE-INTEGRITY: frozen baseline file was modified")
    else:
        print(f"PASS BASELINE-INTEGRITY: sha256={after_sha}")

    if failures:
        print(f"REPAIR INJECTION FAILED: {failures} failure(s)")
        return 1
    print(f"REPAIR INJECTION PASSED ({len(TESTS)} groups; 160+32 simulated repaired cases accepted)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
