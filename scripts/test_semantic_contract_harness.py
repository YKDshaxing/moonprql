#!/usr/bin/env python3
"""Batch 1A Round 2 end-to-end fault injection for the semantic-contract harness.

Runs the real case runners (including real SQLite execution), the real baseline
comparator, and the real run-level verdict/exit-code evaluator.  Production
compiler sources and the frozen baseline are never modified.
"""

from __future__ import annotations

import sys

sys.dont_write_bytecode = True

import argparse
import copy
from dataclasses import dataclass
import json
import os
from pathlib import Path
import subprocess

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import test_sqlite_column_identity as T  # noqa: E402


@dataclass
class Ctx:
    bin_path: Path
    compiler: T.Compiler
    inventory: dict[str, str]
    obligations: dict[str, str]
    baseline: dict
    results: list[T.CaseResult]


CTX: Ctx | None = None


def check(cond: bool, message: str) -> None:
    if not cond:
        raise AssertionError(message)


class FixedSQLCompiler:
    """Compiler stub: returns one fixed SQL string for any source."""

    def __init__(self, sql: str) -> None:
        self.sql = sql
        self.compile_calls = 0

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        self.compile_calls += 1
        return T.CompileOutcome(0, self.sql, "", False)


class FaultDownstreamCompiler:
    """Real compiler except the downstream `from mid` query returns bad SQL."""

    def __init__(self, real: T.Compiler, fault_sql: str = "SELECT * FROM no_such_table") -> None:
        self.real = real
        self.fault_sql = fault_sql
        self.bin_path = real.bin_path

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        if source.startswith("from mid"):
            return T.CompileOutcome(0, self.fault_sql, "", False)
        return self.real.compile(source, dialect)


def by_id(results: list[T.CaseResult], case_id: str) -> T.CaseResult:
    for res in results:
        if res.case_id == case_id:
            return res
    raise AssertionError(f"case not found: {case_id}")


def replace_results(
    results: list[T.CaseResult], replacements: list[T.CaseResult]
) -> list[T.CaseResult]:
    repl = {r.case_id: r for r in replacements}
    out: list[T.CaseResult] = []
    for res in results:
        out.append(repl.get(res.case_id, res))
    known = {r.case_id for r in results}
    for r in replacements:
        if r.case_id not in known:
            raise AssertionError(f"cannot replace unknown case {r.case_id}")
    return out


def eval_full(results: list[T.CaseResult], *, mode: str = "baseline", require_prqlc: bool = False):
    assert CTX is not None
    return T.evaluate_run(
        results,
        mode=mode,
        inventory_map=CTX.inventory,
        obligations=CTX.obligations,
        baseline=CTX.baseline if mode == "baseline" else None,
        partial=False,
        require_prqlc=require_prqlc,
        upstream_available=False,
    )


def eval_partial(results: list[T.CaseResult], ids: list[str], *, require_prqlc: bool = False):
    assert CTX is not None
    inv = {cid: CTX.inventory[cid] for cid in ids}
    obl = {cid: CTX.obligations[cid] for cid in ids}
    return T.evaluate_run(
        results,
        mode="baseline",
        inventory_map=inv,
        obligations=obl,
        baseline=CTX.baseline,
        partial=True,
        require_prqlc=require_prqlc,
        upstream_available=False,
    )


FIXTURE_RELATIONS: dict[str, dict] = {
    "t": {"table_id": 0, "table_ref_id": 0, "path": ["t"]},
    "u": {"table_id": 1, "table_ref_id": 1, "path": ["u"]},
}


def lineage_source(
    table_id: int,
    path: list[str],
    alias: str,
    column: str,
    role: str,
    *,
    table_ref_id: int,
    kind: str = "extern_table",
    qualified_name: str | None = None,
    is_wildcard: bool = False,
) -> dict:
    col_label = "*" if is_wildcard else column
    return {
        "kind": kind,
        "table_id": table_id,
        "table_ref_id": table_ref_id,
        "table_path": list(path),
        "table_alias": alias,
        "column": None if is_wildcard else column,
        "is_wildcard": is_wildcard,
        "role": role,
        "qualified_name": (
            qualified_name
            if qualified_name is not None
            else ".".join(path) + "." + col_label
        ),
    }


def _lineage_catalog(columns: list[dict], predicate_sources: list[dict]) -> list[dict]:
    seen: dict[int, dict] = {}
    for col in columns:
        for src in col.get("sources", []):
            if not isinstance(src, dict):
                continue
            tid = src.get("table_id")
            path = src.get("table_path")
            if isinstance(tid, int) and isinstance(path, list) and tid not in seen:
                seen[tid] = {
                    "kind": src.get("kind", "extern_table"),
                    "table_id": tid,
                    "path": list(path),
                    "name": path[-1],
                }
    for src in predicate_sources:
        tid = src.get("table_id")
        path = src.get("table_path")
        if isinstance(tid, int) and isinstance(path, list) and tid not in seen:
            seen[tid] = {
                "kind": src.get("kind", "extern_table"),
                "table_id": tid,
                "path": list(path),
                "name": path[-1],
            }
    return [seen[k] for k in sorted(seen)]


def lineage_doc(
    columns: list[dict],
    *,
    is_incomplete: bool = False,
    source_tables: list[dict] | None = None,
    predicate_sources: list[dict] | None = None,
    has_opaque_predicate: bool = False,
) -> dict:
    preds = list(predicate_sources or [])
    tables = (
        list(source_tables)
        if source_tables is not None
        else _lineage_catalog(columns, preds)
    )
    return {
        "kind": "query_lineage",
        "target": None,
        "source_tables": tables,
        "columns": columns,
        "predicate_sources": preds,
        "predicate_params": [],
        "has_opaque_predicate": has_opaque_predicate,
        "is_incomplete": is_incomplete,
        "nodes": [],
        "edges": [],
    }


def lineage_col(
    index: int,
    name: str,
    sources: list,
    transforms: list[str],
    *,
    is_opaque: bool = False,
    is_incomplete: bool = False,
) -> dict:
    full_sources: list[dict] = []
    for src in sources:
        if isinstance(src, dict):
            full_sources.append(copy.deepcopy(src))
            continue
        qual, role = src
        if "." in qual:
            alias, column = qual.split(".", 1)
        else:
            alias, column = "t", qual
        if alias not in FIXTURE_RELATIONS:
            raise AssertionError(
                f"fixture relation alias {alias!r} needs an explicit source dict; "
                "implicit alias defaults are not allowed"
            )
        info = FIXTURE_RELATIONS[alias]
        full_sources.append(
            lineage_source(
                info["table_id"], info["path"], alias, column, role,
                table_ref_id=info["table_ref_id"],
            )
        )
    return {
        "index": index,
        "node_id": index,
        "cid": index,
        "name": name,
        "is_wildcard": False,
        "sources": full_sources,
        "transforms": transforms,
        "params": [],
        "is_opaque": is_opaque,
        "is_incomplete": is_incomplete,
    }


def join_predicate_sources() -> list[dict]:
    return [
        lineage_source(0, ["t"], "t", "id", "predicate", table_ref_id=0),
        lineage_source(1, ["u"], "u", "k", "predicate", table_ref_id=1),
    ]


def valid_t01_lineage_doc() -> dict:
    return lineage_doc(
        [
            lineage_col(
                0, "s", [("t.amount", "direct")], ["derived", "aggregated"]
            )
        ]
    )


TESTS: list[tuple[str, str, object]] = []


def fi(code: str, title: str):
    def deco(fn):
        TESTS.append((code, title, fn))
        return fn

    return deco


# ---------------------------------------------------------------------------
# FI-01..FI-03: baseline signature drift and obligation violations
# ---------------------------------------------------------------------------


@fi("FI-01", "same-kind known failure worsens 60->30 to 60->-999999")
def fi01():
    cid = "D0-OPEN-T01-C03-VIEW"
    original = by_id(CTX.results, cid)
    check(original.status is T.Status.VALUE_MISMATCH, "precondition: known VALUE_MISMATCH")
    check(original.observed["rows"] == [[30]], f"precondition: observed 30, got {original.observed}")
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.observed["rows"] = [[-999999]]
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(ev.baseline_diff is not None and not ev.baseline_diff["matched"], "baseline must drift")
    check(
        ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
        f"expected CHANGED_FAILURE, got {ev.baseline_diff['classifications'][cid]}",
    )
    check(
        any("failure_signature" in e for e in ev.baseline_diff["drift_errors"]),
        "drift should mention failure_signature",
    )
    return "CHANGED_FAILURE + exit 1"


@fi("FI-02", "REQUIRED case degrades to NOT_RUN")
def fi02():
    cid = "D0-CLOSED-T01-C03-VIEW"
    original = by_id(CTX.results, cid)
    check(original.status is T.Status.MATCH, "precondition: case MATCH")
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.status = T.Status.NOT_RUN
    res.detail = "injected missing execution"
    res.expected = None
    res.observed = None
    res.notes = {"ordered": False, "findings": ["injected_not_run"]}
    ev_base = eval_full(mutated, mode="baseline")
    check(ev_base.exit_code == 1, f"baseline expected exit 1, got {ev_base.exit_code}")
    check(
        ev_base.baseline_diff["classifications"][cid] == "NEW_FAILURE",
        "REQUIRED NOT_RUN must be NEW_FAILURE in baseline mode",
    )
    ev_strict = eval_full(mutated, mode="strict")
    check(ev_strict.exit_code == 1, f"strict expected exit 1, got {ev_strict.exit_code}")
    check(cid in [r.case_id for r in ev_strict.strict_violations], "strict must list NOT_RUN case")
    return "baseline exit 1 NEW_FAILURE; strict exit 1"


@fi("FI-03", "REQUIRED case degrades to OPEN_QUESTION")
def fi03():
    cid = "D0-CLOSED-T01-C03-CTAS"
    original = by_id(CTX.results, cid)
    check(original.status is T.Status.MATCH, "precondition: case MATCH")
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.status = T.Status.OPEN_QUESTION
    res.detail = "injected open question"
    res.notes = {"ordered": False, "findings": ["injected_open"], "project_checks_executed": True}
    ev_base = eval_full(mutated, mode="baseline")
    check(ev_base.exit_code == 1 and not ev_base.baseline_diff["matched"], "baseline must drift")
    check(ev_base.baseline_diff["classifications"][cid] == "NEW_FAILURE", "must be NEW_FAILURE")
    ev_strict = eval_full(mutated, mode="strict")
    check(ev_strict.exit_code == 1, "strict must fail on REQUIRED OPEN_QUESTION")
    check(cid in [r.case_id for r in ev_strict.strict_violations], "strict violations must include case")
    return "baseline exit 1 NEW_FAILURE; strict exit 1"


# ---------------------------------------------------------------------------
# FI-04..FI-06, FI-16, FI-21: real run_mid_case + SQLite physical contracts
# ---------------------------------------------------------------------------


def mid_case_from_sql(sql: str, state: str = "CLOSED", tcode: str = "T01") -> T.CaseResult:
    compiler = FixedSQLCompiler(sql)
    return T.run_mid_case(
        compiler, "D0", T.DATA_D0, state, T.T_BY_CODE[tcode], "VIEW"
    )


@fi("FI-04", "mid relation business columns reordered")
def fi04():
    res = mid_case_from_sql("SELECT dept, id, amount * 2 AS amount FROM t")
    check(res.case_id == "MID-D0-CLOSED-T01-VIEW", f"unexpected case id {res.case_id}")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}")
    check("physical_order_changed" in res.notes["findings"], f"findings={res.notes['findings']}")
    check(res.notes["physical_layout_ok"] is False, "layout must be marked failed")
    return f"{res.status.value}; findings={res.notes['findings']}"


@fi("FI-05", "mid relation injects _mp_expr_99 helper")
def fi05():
    res = mid_case_from_sql(
        "SELECT id, amount * 2 AS amount, dept, 999 AS _mp_expr_99 FROM t"
    )
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}")
    check(
        any("unexpected_physical_columns:_mp_expr_99" in f for f in res.notes["findings"]),
        f"findings={res.notes['findings']}",
    )
    return f"{res.status.value}; findings={res.notes['findings']}"


@fi("FI-06", "mid relation injects ordinary junk column")
def fi06():
    res = mid_case_from_sql(
        "SELECT id, amount * 2 AS amount, dept, 999 AS junk FROM t"
    )
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}")
    check(
        any("unexpected_physical_columns:junk" in f for f in res.notes["findings"]),
        f"findings={res.notes['findings']}",
    )
    return f"{res.status.value}; findings={res.notes['findings']}"


@fi("FI-16", "known COLUMN_IDENTITY_MISMATCH gains unexpected business column")
def fi16():
    cid = "MID-D0-OPEN-T01-VIEW"
    res = mid_case_from_sql(
        "SELECT *, amount * 2 AS amount, 999 AS extra_business FROM t",
        state="OPEN",
        tcode="T01",
    )
    check(res.case_id == cid, f"unexpected id {res.case_id}")
    check(res.status is not T.Status.MATCH, "must not be MATCH")
    check(
        any("extra_business" in f for f in res.notes["findings"]),
        f"extra column not reported: {res.notes['findings']}",
    )
    entry = next(e for e in CTX.baseline["known_failures"] if e["case_id"] == cid)
    problems = T.known_failure_problems(res, entry)
    check(bool(problems), "known_failure_problems must detect new dimension")
    mutated = replace_results(copy.deepcopy(CTX.results), [res])
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get(cid)}",
    )
    return f"{res.status.value}; findings={res.notes['findings']}; CHANGED_FAILURE"


@fi("FI-21", "legal T06 anonymous layout and normal closed T01 still pass")
def fi21():
    t06 = T.run_mid_case(
        CTX.compiler, "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T06"], "VIEW"
    )
    check(t06.status is T.Status.MATCH, f"T06 must MATCH, got {t06.status}: {t06.detail}")
    check(
        t06.notes["contract_columns"] == ["id", "_expr_0", "dept", "amount"],
        f"unexpected T06 contract {t06.notes['contract_columns']}",
    )
    check(t06.notes["physical_layout_ok"] is True and t06.notes["physical_values_ok"] is True,
          "T06 physical checks must pass")
    check(t06.notes["findings"] == [], f"T06 findings should be empty: {t06.notes['findings']}")
    t06_ctas = T.run_mid_case(
        CTX.compiler, "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T06"], "CTAS"
    )
    check(t06_ctas.status is T.Status.MATCH, f"T06 CTAS must MATCH, got {t06_ctas.status}")
    t01 = T.run_mid_case(
        CTX.compiler, "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], "VIEW"
    )
    check(t01.status is T.Status.MATCH, f"closed T01 must MATCH, got {t01.status}")
    return "T06 VIEW/CTAS + closed T01 MATCH"


# ---------------------------------------------------------------------------
# FI-07..FI-11: lineage structure, roles, transforms, flags, stage errors
# ---------------------------------------------------------------------------


@fi("FI-07", "target lineage wrong; correct source only in another output column")
def fi07():
    bad_join_doc = lineage_doc(
        [
            lineage_col(0, "s", [("t.amount", "direct")], ["aggregated"]),
            lineage_col(1, "other", [("u.amount", "direct")], []),
        ]
    )
    ok_t01_doc = lineage_doc(
        [
            lineage_col(
                0, "s", [("t.amount", "direct")], ["derived", "aggregated"]
            )
        ]
    )

    def runner(source: str):
        if "join" in source:
            return bad_join_doc, "", ""
        return ok_t01_doc, "", ""

    ok, findings = T.validate_lineage_doc(bad_join_doc, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(not ok, "wrong target column source must be rejected")
    check(any("u.amount" in f for f in findings), f"findings={findings}")
    res = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    got = {r.case_id: r for r in res}
    check(got["LINEAGE-T01"].status is T.Status.MATCH, "T01 control should match")
    check(
        got["LINEAGE-JOIN"].status is T.Status.COLUMN_IDENTITY_MISMATCH,
        f"JOIN lineage should fail, got {got['LINEAGE-JOIN'].status}",
    )
    return f"LINEAGE-JOIN rejected; findings={findings}"


@fi("FI-08", "target lineage has an extra wrong direct source")
def fi08():
    doc = lineage_doc(
        [
            lineage_col(
                0,
                "s",
                [("t.amount", "direct"), ("u.amount", "direct")],
                ["derived", "aggregated"],
            )
        ]
    )
    ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok, "extra direct source must be rejected")
    check(any("unexpected_sources" in f for f in findings), f"findings={findings}")

    def runner(source: str):
        return doc, "", ""

    res = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    got = {r.case_id: r for r in res}
    check(got["LINEAGE-T01"].status is T.Status.COLUMN_IDENTITY_MISMATCH, "T01 must reject extra source")
    return f"rejected; findings={findings}"


@fi("FI-09", "lineage missing aggregated / opaque / incomplete / bad column count")
def fi09():
    base_col = lineage_col(0, "s", [("t.amount", "direct")], ["derived"])
    doc_missing = lineage_doc([base_col])
    ok, findings = T.validate_lineage_doc(doc_missing, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok and any("missing_transforms:aggregated" in f for f in findings), f"findings={findings}")

    col_opaque = lineage_col(0, "s", [("t.amount", "direct")], ["derived", "aggregated"], is_opaque=True)
    ok, findings = T.validate_lineage_doc(lineage_doc([col_opaque]), T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok and any("opaque" in f for f in findings), f"findings={findings}")

    col_inc = lineage_col(0, "s", [("t.amount", "direct")], ["derived", "aggregated"], is_incomplete=True)
    ok, findings = T.validate_lineage_doc(lineage_doc([col_inc]), T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok and any("incomplete" in f for f in findings), f"findings={findings}")

    ok, findings = T.validate_lineage_doc(
        lineage_doc(
            [lineage_col(0, "s", [("t.amount", "direct")], ["derived", "aggregated"])],
            is_incomplete=True,
        ),
        T.LINEAGE_SPECS["LINEAGE-T01"],
    )
    check(not ok and any("document_marked_incomplete" in f for f in findings), f"findings={findings}")

    ok, findings = T.validate_lineage_doc(
        lineage_doc(
            [
                lineage_col(0, "s", [("t.amount", "direct")], ["derived", "aggregated"]),
                lineage_col(1, "extra", [], []),
            ]
        ),
        T.LINEAGE_SPECS["LINEAGE-T01"],
    )
    check(not ok and any("column_count" in f for f in findings), f"findings={findings}")

    def runner(source: str):
        return doc_missing, "", ""

    res = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    check(by_id(res, "LINEAGE-T01").status is T.Status.COLUMN_IDENTITY_MISMATCH, "run must reject missing transform")
    return "missing aggregated, opaque, incomplete, column-count all rejected"


@fi("FI-10", "materialized lineage-agreement SQL fails (no_such_table)")
def fi10():
    fault_compiler = FaultDownstreamCompiler(CTX.compiler)
    res = T.run_lineage_cases(CTX.bin_path, fault_compiler)
    got = {r.case_id: r for r in res}
    for cid in ("LINEAGE-AGREE-T01", "LINEAGE-AGREE-JOIN"):
        check(
            got[cid].status is T.Status.SQL_EXECUTION_ERROR,
            f"{cid} expected SQL_EXECUTION_ERROR, got {got[cid].status}: {got[cid].detail}",
        )
        check("SQL_ERROR" not in json.dumps(got[cid].observed, default=str), "must not encode error as value")
    mutated = replace_results(
        copy.deepcopy(CTX.results),
        [got["LINEAGE-AGREE-T01"], got["LINEAGE-AGREE-JOIN"]],
    )
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    for cid in ("LINEAGE-AGREE-T01", "LINEAGE-AGREE-JOIN"):
        check(
            ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
            f"{cid} must be CHANGED_FAILURE, got {ev.baseline_diff['classifications'].get(cid)}",
        )
    return "SQL_EXECUTION_ERROR; baseline CHANGED_FAILURE (not KNOWN_FAILURE)"


@fi("FI-11", "lineage command timeout keeps TIMEOUT identity")
def fi11():
    def runner(source: str):
        return None, "lineage command timed out", "TIMEOUT"

    res = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    got = {r.case_id: r for r in res}
    for cid in ("LINEAGE-T01", "LINEAGE-JOIN", "LINEAGE-AGREE-T01", "LINEAGE-AGREE-JOIN"):
        check(got[cid].status is T.Status.TIMEOUT, f"{cid} expected TIMEOUT, got {got[cid].status}")
    mutated = replace_results(
        copy.deepcopy(CTX.results),
        [got["LINEAGE-T01"], got["LINEAGE-JOIN"], got["LINEAGE-AGREE-T01"], got["LINEAGE-AGREE-JOIN"]],
    )
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"] == "CHANGED_FAILURE",
        "known identity failure degraded to timeout must be CHANGED_FAILURE",
    )
    check(
        ev.baseline_diff["classifications"]["LINEAGE-T01"] == "NEW_FAILURE",
        "LINEAGE-T01 timeout must be NEW_FAILURE",
    )
    return "all four TIMEOUT; baseline drift exit 1"


# ---------------------------------------------------------------------------
# FI-12..FI-13: upstream evidence separation and failure modes
# ---------------------------------------------------------------------------


def upstream_result(compile_fn):
    res = T.run_r01(
        CTX.compiler,
        Path("simulated-prqlc"),
        "simulated upstream binary for fault injection",
        tool_status="AVAILABLE",
        compile_fn=compile_fn,
        simulated=True,
    )
    return by_id(res, "R01-UPSTREAM-PRQLC")


def upstream_timeout_fn(path, source, dialect):
    raise subprocess.TimeoutExpired(cmd="prqlc", timeout=1)


def upstream_ok_fn(path, source, dialect):
    return 0, "SELECT 1 AS s\n", ""


@fi("FI-12", "upstream all timeout + uppercase/empty/diagnostic/all-executed modes")
def fi12():
    res = upstream_result(upstream_timeout_fn)
    notes_json = json.dumps(res.notes, ensure_ascii=False)
    check(res.status is T.Status.TIMEOUT, f"expected TIMEOUT, got {res.status}")
    check(res.notes["upstream_evidence_complete"] is False, "timeout run is incomplete")
    check("UPSTREAM_CONFIRMED" not in notes_json, "must never label timed-out evidence CONFIRMED")
    check(res.notes.get("simulated") is True, "simulated run must be marked")
    check(
        res.notes["upstream_execution_status_counts"] == {"COMPILE_TIMEOUT": 12},
        f"counts={res.notes['upstream_execution_status_counts']}",
    )
    mutated = replace_results(copy.deepcopy(CTX.results), [res])
    ev_base = eval_full(mutated, mode="baseline")
    check(ev_base.exit_code == 1, f"baseline expected exit 1, got {ev_base.exit_code}")
    check(
        ev_base.baseline_diff["classifications"]["R01-UPSTREAM-PRQLC"] == "NEW_FAILURE",
        "timeout upstream must be NEW_FAILURE",
    )
    ev_strict = eval_full(mutated, mode="strict")
    check(ev_strict.exit_code == 1, "strict must fail on upstream timeout")
    ev_required = eval_full(mutated, mode="baseline", require_prqlc=True)
    check(ev_required.exit_code == 2 and ev_required.required_upstream_error, "require-prqlc must exit 2")

    # Real tool resolution distinguishes not-found vs version-mismatch.
    cand, st, _ = T.resolve_upstream_prqlc("definitely-missing-prqlc-binary-xyz")
    check(cand is None and st == "NOT_FOUND", f"missing path status={st}")
    cand, st, _ = T.resolve_upstream_prqlc(sys.executable)
    check(cand is None and st == "VERSION_MISMATCH", f"python-as-prqlc status={st}")

    # Unavailable tool statuses: allowed optional NOT_RUN without --require-prqlc.
    for tool_status in ("NOT_CONFIGURED", "NOT_FOUND", "VERSION_MISMATCH"):
        nr = copy.deepcopy(by_id(CTX.results, "R01-UPSTREAM-PRQLC"))
        nr.status = T.Status.NOT_RUN
        nr.notes = {
            "tool_status": tool_status,
            "evidence": ["UPSTREAM_UNAVAILABLE"],
            "upstream_evidence_complete": False,
            "adjudication": "PENDING",
            "ordered": False,
            "findings": [],
        }
        ev_nr = eval_full(replace_results(copy.deepcopy(CTX.results), [nr]))
        check(ev_nr.exit_code == 0, f"{tool_status} NOT_RUN should be allowed optionally")
        ev_nr_req = eval_full(
            replace_results(copy.deepcopy(CTX.results), [nr]), require_prqlc=True
        )
        check(ev_nr_req.exit_code == 2, f"{tool_status} NOT_RUN must fail --require-prqlc")

    # Compile success but SQLite execution failure.
    def engine_error_fn(path, source, dialect):
        return 0, "SELECT * FROM no_such_table AS s\n", ""

    res_engine = upstream_result(engine_error_fn)
    check(res_engine.status is T.Status.SQL_EXECUTION_ERROR, f"got {res_engine.status}")
    check(res_engine.notes["upstream_evidence_complete"] is False, "engine error is incomplete")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res_engine.notes), "no CONFIRMED on engine error")
    check(
        res_engine.notes["evidence"] == ["ENGINE_EXECUTION_ERROR", "SIMULATED"],
        f"evidence={res_engine.notes['evidence']}",
    )
    ev_engine_req = eval_full(
        replace_results(copy.deepcopy(CTX.results), [res_engine]), require_prqlc=True
    )
    check(ev_engine_req.exit_code == 2, "engine error upstream must fail --require-prqlc")

    # Empty SQL output.
    def empty_fn(path, source, dialect):
        return 0, "   \n", ""

    res_empty = upstream_result(empty_fn)
    check(res_empty.status is T.Status.COMPILE_REJECTED, f"got {res_empty.status}")
    check(res_empty.notes["upstream_evidence_complete"] is False, "empty SQL is incomplete")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res_empty.notes), "no CONFIRMED on empty SQL")

    # Explicit language diagnostic with a quoted source line + span (all rejected).
    def reject_fn(path, source, dialect):
        first_line = source.splitlines()[0]
        diag = (
            "Error: \n"
            "   ╭─[<unknown>:1:1]\n"
            "   │\n"
            f" 1 │ {first_line}\n"
            "   │ ┬\n"
            "   │ ╰── Unknown name `foo`\n"
            "───╯\n"
        )
        return 1, "", diag

    res_reject = upstream_result(reject_fn)
    check(res_reject.status is T.Status.OPEN_QUESTION, f"got {res_reject.status}")
    check(res_reject.notes["upstream_evidence_complete"] is True, "explicit diagnostics are terminal observations")
    check(res_reject.notes["evidence"] == ["SIMULATED", "UPSTREAM_REJECTED"], f"evidence={res_reject.notes['evidence']}")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res_reject.notes), "rejection is not CONFIRMED")
    ev_reject_req = eval_full(
        replace_results(copy.deepcopy(CTX.results), [res_reject]), require_prqlc=True
    )
    check(ev_reject_req.exit_code == 0, f"valid explicit-rejection evidence should complete required run, got {ev_reject_req.exit_code}")

    # A bare `Error:` prefix without source-span evidence is not a language diagnostic.
    def bare_error_fn(path, source, dialect):
        return 1, "", "Error: unknown identifier `foo`\n"

    res_bare = upstream_result(bare_error_fn)
    check(res_bare.status is T.Status.COMPILE_REJECTED, f"bare error must stay COMPILE_REJECTED, got {res_bare.status}")
    check(res_bare.notes["upstream_evidence_complete"] is False, "bare error is not complete evidence")
    check(
        res_bare.notes["upstream_execution_status_counts"] == {"COMPILE_ERROR": 12},
        f"bare error counts={res_bare.notes['upstream_execution_status_counts']}",
    )

    # All 12 executed successfully: observations exist, adjudication still pending.
    res_ok = upstream_result(upstream_ok_fn)
    check(res_ok.status is T.Status.OPEN_QUESTION, f"got {res_ok.status}")
    check(res_ok.notes["upstream_evidence_complete"] is True, "all executed is complete observation")
    check(res_ok.notes["evidence"] == ["SIMULATED", "UPSTREAM_EXECUTED"], f"evidence={res_ok.notes['evidence']}")
    check(res_ok.notes["adjudication"] == "PENDING", "adjudication must remain PENDING")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res_ok.notes), "executed is not CONFIRMED")
    ev_ok_req = eval_full(
        replace_results(copy.deepcopy(CTX.results), [res_ok]), require_prqlc=True
    )
    check(ev_ok_req.exit_code == 0, f"complete upstream observations should satisfy require-prqlc, got {ev_ok_req.exit_code}")
    return "all timeout/engine error/empty/rejected/executed modes separated; no CONFIRMED"


@fi("FI-13", "upstream partial: 11 executed, 1 timeout")
def fi13():
    calls = {"n": 0}

    def partial_fn(path, source, dialect):
        calls["n"] += 1
        if calls["n"] == len(T.R01_VARIANTS):
            raise subprocess.TimeoutExpired(cmd="prqlc", timeout=1)
        return 0, "SELECT 1 AS s\n", ""

    res = upstream_result(partial_fn)
    check(res.status is T.Status.TIMEOUT, f"expected TIMEOUT, got {res.status}")
    check(res.notes["upstream_evidence_complete"] is False, "partial run must be incomplete")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res.notes), "partial success is not CONFIRMED")
    counts = res.notes["upstream_execution_status_counts"]
    check(counts == {"COMPILE_TIMEOUT": 1, "EXECUTED": 11}, f"counts={counts}")
    check(res.notes["evidence"] == ["SIMULATED", "UPSTREAM_TIMEOUT"], f"evidence={res.notes['evidence']}")
    ev_req = eval_full(
        replace_results(copy.deepcopy(CTX.results), [res]), require_prqlc=True
    )
    check(ev_req.exit_code == 2, f"partial upstream with --require-prqlc must exit 2, got {ev_req.exit_code}")
    ev_base = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev_base.exit_code == 1, "partial upstream must drift baseline")
    return "11 EXECUTED + 1 TIMEOUT -> TIMEOUT, exit 2 when required"


# ---------------------------------------------------------------------------
# FI-14..FI-15, FI-22..FI-24: binding, SQL shape, ordering, types
# ---------------------------------------------------------------------------


@fi("FI-14", "SQLite Unicode identifier binding vs Python lower")
def fi14():
    con = T.sqlite3.connect(T.SQLITE_MEMORY)
    try:
        con.execute('CREATE TABLE z AS SELECT 7 AS "É", 9 AS "é"')
        names, rows = T.execute_query(con, "SELECT * FROM z")
        check(names == ["É", "é"], f"names={names}")
        check(T.sqlite_bind_index(names, "é") == 1, "ASCII-fold helper must pick index 1")
        check(T.sqlite_engine_bind_index(con, "z", names, "é") == 1, "engine binding must pick index 1")
        _, actual = T.execute_query(con, 'SELECT "é" FROM z')
        check(actual == [(9,)], f"SQLite actual binding returned {actual}")
        with T.fresh_sqlite(T.DATA_D0) as con2:
            pass
    finally:
        con.close()
    # Binding assessment on a materialized relation with both cases.
    con2 = T.sqlite3.connect(T.SQLITE_MEMORY)
    try:
        con2.execute('CREATE TABLE z AS SELECT 7 AS "É", 9 AS "é"')
        names, rows = T.execute_query(con2, "SELECT * FROM z")
        idx = T.sqlite_engine_bind_indices(con2, "z", names, ["é"])
        assessment = T.assess_binding(
            names, rows, ["é"], [(9,)], resolved_indices=idx
        )
        check(assessment["values_ok"] is True, f"assessment={assessment}")
        check(assessment["resolved_indices"] == [1], f"assessment={assessment}")
    finally:
        con2.close()
    return "É/é bound to index 1 -> value 9 via real SQLite"


@fi("FI-15", "multiplication/COUNT/string/comment not detected as output wildcard")
def fi15():
    cases = [
        ("SELECT id, amount * 2 AS amount, dept FROM t", False),
        ("SELECT COUNT(*) FROM t", False),
        ("SELECT '*' AS marker FROM t", False),
        ("SELECT id /* * */ FROM t", False),
        ("SELECT id, amount*2 AS amount FROM t", False),
        ("SELECT * FROM t", True),
        ("SELECT t.* FROM t", True),
        ('SELECT "t".* FROM "t"', True),
    ]
    for sql, expected in cases:
        got = T.analyze_sql_shape(sql)["has_output_wildcard"]
        check(got is expected, f"{sql!r}: expected {expected}, got {got}")
    sqlite_a = by_id(CTX.results, "DIALECT-sql.sqlite-A")
    sqlite_b = by_id(CTX.results, "DIALECT-sql.sqlite-B")
    check(sqlite_a.status is T.Status.MATCH and sqlite_b.status is T.Status.MATCH, "sqlite dialect probes MATCH")
    check(sqlite_a.notes["has_output_wildcard"] is True, "A has projection wildcard")
    check(sqlite_b.notes["has_output_wildcard"] is False, "B has no projection wildcard")
    check("ENGINE_EXECUTED" in sqlite_a.notes["evidence"], "sqlite A evidence includes engine execution")
    for target in ("sql.postgres", "sql.mysql", "sql.oracle"):
        res = by_id(CTX.results, f"DIALECT-{target}-A")
        check(res.notes["engine_status"] == "NOT_EXECUTED", f"{target} engine status wrong")
        check("ENGINE_EXECUTED" not in res.notes["evidence"], f"{target} must not claim ENGINE_EXECUTED")
        check(res.notes["structure_status"] == "STRUCTURE_VERIFIED", f"{target} structure should be verified")
    return "multiplication/COUNT/string/comment rejected; dialect evidence split"


@fi("FI-22", "unordered row multiset reorder is signature-neutral")
def fi22():
    cid = "D0-OPEN-T01-C01-VIEW"
    original = by_id(CTX.results, cid)
    check(original.status is T.Status.VALUE_MISMATCH, f"precondition status {original.status}")
    check(original.notes.get("ordered") is False, "precondition unordered")
    check(len(original.observed["rows"]) >= 2, "need multi-row observed result")
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.observed["rows"] = list(reversed(res.observed["rows"]))
    check(
        T.compute_failure_signature(original) == T.compute_failure_signature(res),
        "unordered signature must be invariant to row order",
    )
    ev = eval_full(mutated)
    check(ev.exit_code == 0 and ev.baseline_diff["matched"], "reordered unordered rows must not drift")
    check(ev.baseline_diff["classifications"][cid] == "KNOWN_FAILURE", "still KNOWN_FAILURE")
    # Good unordered case reorder also remains MATCH.
    good_cid = "D0-CLOSED-T01-C01-VIEW"
    good = by_id(CTX.results, good_cid)
    check(good.status is T.Status.MATCH, "precondition good MATCH")
    ev2 = eval_full(copy.deepcopy(CTX.results))
    check(ev2.exit_code == 0, "control baseline still matches")
    return "known-failure signature unchanged; baseline matched"


@fi("FI-23", "ordered query with swapped rows fails")
def fi23():
    cid = "D0-CLOSED-T01-C04-VIEW"
    stub = FixedSQLCompiler(
        "SELECT id, amount FROM ("
        "SELECT 4 AS id, 12 AS amount UNION ALL SELECT 2 AS id, 4 AS amount"
        ") ORDER BY id DESC"
    )
    res = T.run_simple_query(
        stub,
        cid,
        "matrix",
        "ignored",
        T.DATA_D0,
        ("id", "amount"),
        [(2, 4), (4, 12)],
        True,
        "INV-01",
        defect="B03",
    )
    check(res.notes.get("ordered") is True, "ordered flag must be recorded")
    check(res.status is T.Status.VALUE_MISMATCH, f"expected VALUE_MISMATCH, got {res.status}")
    mutated = replace_results(copy.deepcopy(CTX.results), [res])
    ev = eval_full(mutated)
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(ev.baseline_diff["classifications"][cid] == "NEW_FAILURE", "ordered swap must be NEW_FAILURE")
    return "ordered swap -> VALUE_MISMATCH; baseline NEW_FAILURE exit 1"


@fi("FI-24", "NULL/int/string/bool/float type distinctions")
def fi24():
    for expected, observed in (
        ([(None,)], [(0,)]),
        ([(1,)], [("1",)]),
        ([(True,)], [(1,)]),
        ([(1,)], [(1.0,)]),
    ):
        status, _ = T.classify_relation(["amount"], expected, ["amount"], observed, False)
        check(status is T.Status.VALUE_MISMATCH, f"{expected} vs {observed} should mismatch")
    cid = "D0-OPEN-T01-C03-VIEW"
    original = by_id(CTX.results, cid)
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.observed["rows"] = [[30.0]]
    sig_int = T.compute_failure_signature(original)
    sig_float = T.compute_failure_signature(res)
    check(sig_int != sig_float, "int 30 and float 30.0 signatures must differ")
    ev = eval_full(mutated)
    check(ev.exit_code == 1, "type change drift must exit 1")
    check(ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE", "type drift CHANGED_FAILURE")
    return "NULL/0, int/str, bool/int, int/float all rejected; typed signature drifts"


# ---------------------------------------------------------------------------
# FI-17..FI-20, FI-25: swaps, tampering, duplicates, partial, baseline errors
# ---------------------------------------------------------------------------


@fi("FI-17", "failure count unchanged but old failure fixed + good case fails")
def fi17():
    old_cid = "D0-OPEN-T01-C03-VIEW"
    good_cid = "D0-CLOSED-T01-C03-VIEW"
    mutated = copy.deepcopy(CTX.results)
    old_res = by_id(mutated, old_cid)
    old_res.status = T.Status.MATCH
    old_res.defect = None
    old_res.detail = ""
    good_res = by_id(mutated, good_cid)
    good_res.status = T.Status.VALUE_MISMATCH
    good_res.defect = "B03"
    good_res.detail = "injected new failure"
    good_res.expected = {"columns": ["s"], "rows": [[60]]}
    good_res.observed = {"columns": ["s"], "rows": [[31]]}
    good_res.notes = {"ordered": False, "findings": ["injected"]}
    ev = eval_full(mutated)
    check(ev.exit_code == 1 and not ev.baseline_diff["matched"], "must drift")
    cls = ev.baseline_diff["classifications"]
    check(cls[old_cid] == "UNEXPECTED_PASS", f"old={cls.get(old_cid)}")
    check(cls[good_cid] == "NEW_FAILURE", f"new={cls.get(good_cid)}")
    return "UNEXPECTED_PASS + NEW_FAILURE detected despite equal counts"


@fi("FI-18", "observed mutated while stale detail/stored signature kept")
def fi18():
    cid = "D0-OPEN-T01-C03-VIEW"
    original = by_id(CTX.results, cid)
    stale_sig = T.compute_failure_signature(original)
    mutated = copy.deepcopy(CTX.results)
    res = by_id(mutated, cid)
    res.observed["rows"] = [[-123456]]
    res.detail = original.detail
    res.notes["failure_signature"] = stale_sig  # stale pre-stored signature must be ignored
    ev = eval_full(mutated)
    check(ev.exit_code == 1 and not ev.baseline_diff["matched"], "stale signature must not hide drift")
    check(ev.baseline_diff["classifications"][cid] == "CHANGED_FAILURE", "must be CHANGED_FAILURE")
    check(
        any("failure_signature" in e for e in ev.baseline_diff["drift_errors"]),
        "drift should mention signature",
    )
    return "stale stored signature ignored; recomputed signature drifts"


@fi("FI-19", "duplicate raw case definitions detected before dict conversion")
def fi19():
    try:
        T.build_inventory([("DUP-CASE", "matrix"), ("OTHER", "mid"), ("DUP-CASE", "matrix")])
    except RuntimeError as exc:
        check("duplicate case IDs" in str(exc), f"unexpected error {exc}")
    else:
        raise AssertionError("duplicate raw entries were not detected")
    entries = T.static_inventory_entries()
    ids = [cid for cid, _ in entries]
    check(len(ids) == len(set(ids)) == 801, f"static inventory size/unique mismatch {len(ids)}")
    inv = T.build_inventory(entries)
    obl = T.static_obligations(inv)
    from collections import Counter
    counts = Counter(obl.values())
    check(
        counts == {"REQUIRED": 788, "ADJUDICATION_PENDING": 12, "OPTIONAL_UPSTREAM": 1},
        f"obligation counts={counts}",
    )
    return "duplicate raw entries raise; 801 unique; 788/12/1 obligations"


@fi("FI-20", "partial run missing selected case and partial known-failure checks")
def fi20():
    ids = ["D0-CLOSED-T01-C03-VIEW", "D0-CLOSED-T01-C03-CTAS"]
    subset = [by_id(CTX.results, cid) for cid in ids]
    ev_missing = eval_partial([subset[0]], ids)
    check(ev_missing.exit_code == 2, f"missing requested case must exit 2, got {ev_missing.exit_code}")
    check(any("missing result case" in e for e in ev_missing.coverage_errors), f"{ev_missing.coverage_errors}")
    ev_ok = eval_partial(subset, ids)
    check(ev_ok.exit_code == 0, f"complete partial good cases should exit 0, got {ev_ok.exit_code}")
    check(ev_ok.baseline_diff is not None and ev_ok.baseline_diff["matched"], "partial baseline should match")
    known_id = "D0-OPEN-T01-C03-VIEW"
    known = copy.deepcopy(by_id(CTX.results, known_id))
    ev_known = eval_partial([known], [known_id])
    check(ev_known.exit_code == 0, "partial known failure matching should exit 0")
    tampered = copy.deepcopy(known)
    tampered.observed["rows"] = [[-999999]]
    ev_tampered = eval_partial([tampered], [known_id])
    check(ev_tampered.exit_code == 1, "partial run must still validate selected known-failure signature")
    check(
        ev_tampered.baseline_diff["classifications"][known_id] == "CHANGED_FAILURE",
        "partial signature drift classification",
    )
    return "missing selected -> exit 2; partial known-failure signature still enforced"


@fi("FI-25", "baseline declaration errors and contract/defect tamper detected")
def fi25():
    bad = copy.deepcopy(CTX.baseline)
    bad["known_failures"][0].pop("failure_signature")
    check(T.validate_baseline_document(bad), "missing failure_signature must produce error")
    ev = eval_full(CTX.results, mode="baseline")
    # evaluate_run uses baseline parameter captured through eval_full; call directly for bad docs
    assert CTX is not None
    ev_bad = T.evaluate_run(
        CTX.results, mode="baseline", inventory_map=CTX.inventory,
        obligations=CTX.obligations, baseline=bad,
    )
    check(ev_bad.exit_code == 2 and ev_bad.baseline_diff["baseline_invalid"], "invalid baseline exit 2")

    dup = copy.deepcopy(CTX.baseline)
    dup["known_failures"].append(copy.deepcopy(dup["known_failures"][0]))
    errs = T.validate_baseline_document(dup)
    check(any("duplicate baseline entry" in e for e in errs), f"duplicate baseline errors={errs}")
    ev_dup = T.evaluate_run(
        CTX.results, mode="baseline", inventory_map=CTX.inventory,
        obligations=CTX.obligations, baseline=dup,
    )
    check(ev_dup.exit_code == 2, "duplicate baseline entry exit 2")

    ver = copy.deepcopy(CTX.baseline)
    ver["format_version"] = 99
    try:
        T.validate_baseline_document(ver)
    except ValueError as exc:
        check("format_version" in str(exc), f"unexpected error {exc}")
    else:
        raise AssertionError("unknown format_version accepted")
    ev_ver = T.evaluate_run(
        CTX.results, mode="baseline", inventory_map=CTX.inventory,
        obligations=CTX.obligations, baseline=ver,
    )
    check(ev_ver.exit_code == 2, "unknown format_version exit 2")

    unknown = copy.deepcopy(CTX.baseline)
    ghost = copy.deepcopy(unknown["known_failures"][0])
    ghost["case_id"] = "UNKNOWN-CASE-GHOST"
    unknown["known_failures"].append(ghost)
    check(not T.validate_baseline_document(unknown), "unknown case is inventory-level, structure valid")
    ev_unknown = T.evaluate_run(
        CTX.results, mode="baseline", inventory_map=CTX.inventory,
        obligations=CTX.obligations, baseline=unknown,
    )
    check(ev_unknown.exit_code == 1, f"unknown baseline case must drift exit 1, got {ev_unknown.exit_code}")
    check(
        any("unknown case" in e for e in ev_unknown.baseline_diff["drift_errors"]),
        "unknown case drift error missing",
    )

    bad_kind = copy.deepcopy(CTX.baseline)
    bad_kind["known_failures"][0]["failure_kind"] = "BOGUS_KIND"
    errs = T.validate_baseline_document(bad_kind)
    check(any("illegal failure_kind" in e for e in errs), f"illegal kind errors={errs}")
    ev_kind = T.evaluate_run(
        CTX.results, mode="baseline", inventory_map=CTX.inventory,
        obligations=CTX.obligations, baseline=bad_kind,
    )
    check(ev_kind.exit_code == 2, "illegal failure kind exit 2")

    # Wrong contract/defect attached to a live result still drifts.
    cid = "D0-OPEN-T01-C03-VIEW"
    for field_name, value in (("contract", "INV-99"), ("defect", "B04")):
        mutated = copy.deepcopy(CTX.results)
        setattr(by_id(mutated, cid), field_name, value)
        ev_field = eval_full(mutated)
        check(ev_field.exit_code == 1, f"{field_name} tamper must exit 1")
        check(
            ev_field.baseline_diff["classifications"][cid] == "CHANGED_FAILURE",
            f"{field_name} tamper must be CHANGED_FAILURE",
        )
    # Baseline entry with contract conflicting with its own signature is invalid.
    conflict = copy.deepcopy(CTX.baseline)
    conflict["known_failures"][0]["contract"] = "INV-99"
    errs = T.validate_baseline_document(conflict)
    check(any("conflicts with contract" in e for e in errs), f"conflict errors={errs}")
    return "missing sig/dup/version/unknown id/bad kind/contract/defect all rejected"


class DialectStubCompiler:
    """Compiler stub returning per-probe SQL for dialect verification."""

    def __init__(self, probe_a: str, probe_b: str) -> None:
        self.probe_a = probe_a
        self.probe_b = probe_b

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        if "select {x = id" in source:
            return T.CompileOutcome(0, self.probe_b, "", False)
        return T.CompileOutcome(0, self.probe_a, "", False)


def agreement_with_sql(sql: str, *, expected: int = 60) -> T.CaseResult:
    stub = FixedSQLCompiler(sql)
    stub.bin_path = CTX.bin_path
    return T.run_agreement_case(
        stub,
        "LINEAGE-AGREE-T01",
        expected=expected,
        inline_source="from t\nderive {amount = amount * 2}\naggregate {s = sum amount}\n",
        source_a="from t\nderive {amount = amount * 2}\n",
        source_b="from mid\naggregate {s = sum amount}\n",
        extra_sql="",
        lineage_spec=T.LINEAGE_SPECS["LINEAGE-T01"],
        lineage_runner=lambda source: (valid_t01_lineage_doc(), "", ""),
    )


def eval_partial_mode(
    results: list[T.CaseResult],
    ids: list[str],
    *,
    mode: str = "baseline",
    baseline: dict | None = None,
):
    assert CTX is not None
    inv = {cid: CTX.inventory[cid] for cid in ids}
    obl = {cid: CTX.obligations[cid] for cid in ids}
    return T.evaluate_run(
        results,
        mode=mode,
        inventory_map=inv,
        obligations=obl,
        baseline=baseline if mode == "baseline" else None,
        partial=True,
        upstream_available=False,
    )


def real_lineage_doc(case_id: str) -> dict:
    spec = T.LINEAGE_SPECS[case_id]
    doc, err, kind = T.run_lineage_doc(CTX.bin_path, spec["query"])
    check(kind == "" and doc is not None, f"real lineage failed for {case_id}: {kind} {err}")
    return copy.deepcopy(doc)


@fi("FI-26", "scalar single-row aggregate gains an extra row")
def fi26():
    res = agreement_with_sql("SELECT 60 AS s UNION ALL SELECT 1000")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}: {res.detail}")
    check("scalar_row_count_mismatch" in res.detail, f"detail={res.detail}")
    stock = by_id(CTX.results, "LINEAGE-AGREE-T01")
    check(stock.status is T.Status.COLUMN_IDENTITY_MISMATCH, "precondition known identity failure")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get('LINEAGE-AGREE-T01')}",
    )
    return "extra scalar row -> SHAPE_MISMATCH -> CHANGED_FAILURE"


@fi("FI-27", "scalar single-column aggregate gains an extra column")
def fi27():
    res = agreement_with_sql("SELECT 60 AS s, 23 AS extra")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}: {res.detail}")
    check("scalar_column_count_mismatch" in res.detail, f"detail={res.detail}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1 and ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"] == "CHANGED_FAILURE",
          "extra scalar column must drift CHANGED_FAILURE")
    return "extra scalar column -> SHAPE_MISMATCH -> CHANGED_FAILURE"


@fi("FI-28", "scalar output field has wrong name")
def fi28():
    res = agreement_with_sql("SELECT 60 AS wrong")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}: {res.detail}")
    check("scalar_column_name_mismatch" in res.detail, f"detail={res.detail}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1 and ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"] == "CHANGED_FAILURE",
          "wrong scalar name must drift CHANGED_FAILURE")
    return "wrong scalar field name -> SHAPE_MISMATCH -> CHANGED_FAILURE"


@fi("FI-29", "zero rows vs one-row NULL are distinguished")
def fi29():
    zero = T.run_compiled_scalar_stage(FixedSQLCompiler("SELECT 60 AS s WHERE 0"), "x", T.DATA_D0)
    null_row = T.run_compiled_scalar_stage(
        FixedSQLCompiler("SELECT NULL AS s"), "x", T.DATA_D0, allow_null=True
    )
    check(zero["status"] == "SHAPE_MISMATCH", f"zero rows must be SHAPE_MISMATCH, got {zero['status']}")
    check(zero["row_count"] == 0 and zero["scalar_structure"]["row_count"] == 0, "zero rows evidence wrong")
    check(null_row["status"] == "OK", f"one-row NULL should be a valid scalar structure, got {null_row}")
    check(null_row["row_count"] == 1 and null_row["value"] is None, "NULL row evidence wrong")
    check(
        zero["scalar_structure"]["row_count"] != null_row["scalar_structure"]["row_count"],
        "zero rows and NULL row must be distinguishable",
    )
    null_disallowed = T.run_compiled_scalar_stage(
        FixedSQLCompiler("SELECT NULL AS s"), "x", T.DATA_D0, allow_null=False
    )
    check(null_disallowed["status"] == "SHAPE_MISMATCH", "NULL must be rejected when contract disallows it")
    res = agreement_with_sql("SELECT 60 AS s WHERE 0")
    check(res.status is T.Status.SHAPE_MISMATCH, f"zero-row agreement got {res.status}")
    return "zero rows != one-row NULL; disallowed NULL rejected"


@fi("FI-30", "known wrong value 30 preserved but extra row/column added")
def fi30():
    res = agreement_with_sql("SELECT 30 AS s, 23 AS extra UNION ALL SELECT 1000, 42")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}")
    check("30" in res.detail or "scalar" in res.detail, f"detail={res.detail}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"]["LINEAGE-AGREE-T01"] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get('LINEAGE-AGREE-T01')}",
    )
    return "same first cell 30 + extra rows/columns -> CHANGED_FAILURE"


@fi("FI-31", "lineage qualified_name correct but source column wrong")
def fi31():
    doc = real_lineage_doc("LINEAGE-T01")
    ok_real, findings_real = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(ok_real, f"real T01 lineage must pass: {findings_real}")
    doc["columns"][0]["sources"][0]["column"] = "wrong"
    ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok, "column mismatch accepted")
    check(any("qualified_name_inconsistent" in f for f in findings), f"findings={findings}")
    check(any("missing_sources:t.amount(direct)" in f for f in findings), f"findings={findings}")

    def runner(source: str):
        if "join" in source:
            return real_lineage_doc("LINEAGE-JOIN"), "", ""
        return doc, "", ""

    res = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    check(by_id(res, "LINEAGE-T01").status is T.Status.COLUMN_IDENTITY_MISMATCH, "run must reject tampered lineage")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [by_id(res, "LINEAGE-T01")]))
    check(ev.exit_code == 1 and ev.baseline_diff["classifications"]["LINEAGE-T01"] == "NEW_FAILURE",
          "tampered lineage must be NEW_FAILURE")
    return "column wrong with correct qualified_name rejected"


@fi("FI-32", "lineage table_path wrong but table_id exists")
def fi32():
    doc = real_lineage_doc("LINEAGE-T01")
    doc["columns"][0]["sources"][0]["table_path"] = ["wrong"]
    ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok, "wrong table_path accepted")
    check(any("table_id_path_mismatch" in f for f in findings), f"findings={findings}")
    return "table_path/table_id mismatch rejected"


@fi("FI-33", "lineage table_id does not exist")
def fi33():
    doc = real_lineage_doc("LINEAGE-T01")
    doc["columns"][0]["sources"][0]["table_id"] = 999
    ok, findings = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-T01"])
    check(not ok, "unknown table_id accepted")
    check(any("unknown_table_id:999" in f for f in findings), f"findings={findings}")
    return "unknown table_id rejected"


@fi("FI-34", "lineage table_id mapping and forged alias/qualified_name (fixture corrected)")
def fi34():
    doc = real_lineage_doc("LINEAGE-JOIN")
    ok_real, findings_real = T.validate_lineage_doc(doc, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok_real, f"real JOIN lineage must pass: {findings_real}")
    bad = copy.deepcopy(doc)
    bad["columns"][0]["sources"][0]["table_id"] = 0  # t exists, but path u.amount
    ok, findings = T.validate_lineage_doc(bad, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(not ok, "wrong real table mapping accepted")
    check(any("table_id_path_mismatch" in f for f in findings), f"findings={findings}")

    # Positive: consistent renumbering of the physical table ID space only.
    renum = copy.deepcopy(doc)
    phys_map = {0: 7, 1: 9}
    for table in renum["source_tables"]:
        table["table_id"] = phys_map[table["table_id"]]
    for col in renum["columns"]:
        for src in col["sources"]:
            src["table_id"] = phys_map[src["table_id"]]
    for src in renum["predicate_sources"]:
        src["table_id"] = phys_map[src["table_id"]]
    ok_renum, findings_renum = T.validate_lineage_doc(renum, T.LINEAGE_SPECS["LINEAGE-JOIN"])
    check(ok_renum, f"consistent physical renumbering must pass: {findings_renum}")

    # Negative: forged alias and/or qualified_name without a matching real query.
    target = doc["columns"][0]["sources"][0]
    for label, updates in (
        ("alias-only", {"table_alias": "bogus"}),
        ("qualified-only", {"qualified_name": "bogus.amount"}),
        ("both", {"table_alias": "bogus", "qualified_name": "bogus.amount"}),
    ):
        forged = copy.deepcopy(doc)
        forged["columns"][0]["sources"][0].update(updates)
        ok_forged, findings_forged = T.validate_lineage_doc(
            forged, T.LINEAGE_SPECS["LINEAGE-JOIN"]
        )
        check(not ok_forged, f"[{label}] forged lineage accepted")
        check(
            any("unexpected_source_relation" in f or "qualified_name_inconsistent" in f
                for f in findings_forged),
            f"[{label}] findings={findings_forged}",
        )
    return "wrong real table + alias/qualified forgeries rejected; physical renumbering accepted"


@fi("FI-35", "upstream CLI argument error is not a language rejection")
def fi35():
    def arg_error_fn(path, source, dialect):
        return 2, "", "error: unexpected argument '--hide-signature-comment' found\n"

    res = upstream_result(arg_error_fn)
    check(res.status is T.Status.COMPILE_REJECTED, f"expected COMPILE_REJECTED, got {res.status}")
    check(
        res.notes["upstream_execution_status_counts"] == {"COMPILE_ERROR": 12},
        f"counts={res.notes['upstream_execution_status_counts']}",
    )
    check(res.notes["upstream_evidence_complete"] is False, "argument error must not be complete evidence")
    check("UPSTREAM_REJECTED" not in res.notes["evidence"], f"evidence={res.notes['evidence']}")
    check("UPSTREAM_CONFIRMED" not in json.dumps(res.notes), "no UPSTREAM_CONFIRMED")
    ev_req = eval_full(replace_results(copy.deepcopy(CTX.results), [res]), require_prqlc=True)
    check(ev_req.exit_code == 2, f"require-prqlc must exit 2, got {ev_req.exit_code}")
    return "12 argument errors -> COMPILE_ERROR, incomplete, require-prqlc exit 2"


@fi("FI-36", "upstream stdin permission error is not a language rejection")
def fi36():
    def stdin_error_fn(path, source, dialect):
        return 2, "", "error: failed to read stdin: permission denied\n"

    res = upstream_result(stdin_error_fn)
    check(res.status is T.Status.COMPILE_REJECTED, f"expected COMPILE_REJECTED, got {res.status}")
    check(
        res.notes["upstream_execution_status_counts"] == {"COMPILE_ERROR": 12},
        f"counts={res.notes['upstream_execution_status_counts']}",
    )
    check(res.notes["upstream_evidence_complete"] is False, "stdin error must be incomplete")
    check("UPSTREAM_REJECTED" not in res.notes["evidence"], f"evidence={res.notes['evidence']}")
    ev_req = eval_full(replace_results(copy.deepcopy(CTX.results), [res]), require_prqlc=True)
    check(ev_req.exit_code == 2, f"require-prqlc must exit 2, got {ev_req.exit_code}")
    return "12 stdin permission errors -> COMPILE_ERROR, exit 2 when required"


@fi("FI-37", "upstream 11 executed + 1 tool failure, and mixed diagnostic/tool failure")
def fi37():
    calls = {"n": 0}

    def partial_fn(path, source, dialect):
        calls["n"] += 1
        if calls["n"] == len(T.R01_VARIANTS):
            return 2, "", "error: unexpected argument '--hide-signature-comment' found\n"
        return 0, "SELECT 1 AS s\n", ""

    res = upstream_result(partial_fn)
    check(res.status is T.Status.COMPILE_REJECTED, f"expected COMPILE_REJECTED, got {res.status}")
    check(res.notes["upstream_evidence_complete"] is False, "11+1 tool failure is incomplete")
    counts = res.notes["upstream_execution_status_counts"]
    check(counts == {"COMPILE_ERROR": 1, "EXECUTED": 11}, f"counts={counts}")
    check(res.notes["evidence"] == ["SIMULATED", "UPSTREAM_COMPILE_ERROR"], f"evidence={res.notes['evidence']}")
    ev_req = eval_full(replace_results(copy.deepcopy(CTX.results), [res]), require_prqlc=True)
    check(ev_req.exit_code == 2, f"partial upstream with require-prqlc must exit 2, got {ev_req.exit_code}")
    ev_base = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev_base.exit_code == 1, "incomplete upstream must drift baseline")

    source = T.R01_VARIANTS[0][1]
    first = source.splitlines()[0]
    mixed = (
        "Error: \n   ╭─[<unknown>:1:1]\n   │\n"
        f" 1 │ {first}\n   │ ┬\n   │ ╰── Unknown name `x`\n───╯\n"
        "error: unexpected argument '--hide-signature-comment' found\n"
    )
    check(
        not T.is_explicit_language_diagnostic(mixed, source),
        "mixed diagnostic + tool failure must not be accepted as language rejection",
    )
    check(
        T.classify_upstream_compile_failure(2, mixed, source)["execution_status"] == "COMPILE_ERROR",
        "mixed failure must classify COMPILE_ERROR",
    )
    return "11 EXECUTED + 1 tool failure -> incomplete, exit 2"


def dialect_results(probe_a: str, probe_b: str) -> list[T.CaseResult]:
    return T.run_dialects(DialectStubCompiler(probe_a, probe_b))


@fi("FI-38", "all 13 dialect B probes lose every target field")
def fi38():
    res = dialect_results("SELECT *, amount * 2 AS amount FROM t", "SELECT 0 AS wrong FROM t")
    b_res = [r for r in res if r.case_id.endswith("-B")]
    check(len(b_res) == 13, f"expected 13 B probes, got {len(b_res)}")
    for r in b_res:
        check(r.status is T.Status.SHAPE_MISMATCH, f"{r.case_id} got {r.status}: {r.detail}")
    a_missing = dialect_results("SELECT * FROM t", "SELECT id AS x, amount AS \"X\" FROM t")
    a_res = [r for r in a_missing if r.case_id.endswith("-A")]
    for r in a_res:
        check(r.status is T.Status.SHAPE_MISMATCH, f"A missing computation got {r.status}: {r.detail}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), res))
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    new_failures = [
        cid for cid, cls in ev.baseline_diff["classifications"].items()
        if cid.startswith("DIALECT-") and cls == "NEW_FAILURE"
    ]
    check(len(new_failures) == 13, f"expected 13 dialect NEW_FAILUREs, got {len(new_failures)}")
    return "13 B probes SHAPE_MISMATCH; 13 NEW_FAILURE, exit 1"


@fi("FI-39", "dialect probes swap source fields")
def fi39():
    res = dialect_results(
        "SELECT *, amount * 2 AS amount FROM t",
        "SELECT amount AS x, id AS \"X\" FROM t",
    )
    for r in res:
        if r.case_id.endswith("-B"):
            check(r.status is T.Status.SHAPE_MISMATCH, f"{r.case_id} got {r.status}: {r.detail}")
            check(
                any("source_mismatch" in f for f in r.notes["structure_findings"]),
                f"{r.case_id} findings={r.notes['structure_findings']}",
            )
    return "13 swapped-source B probes SHAPE_MISMATCH"


@fi("FI-40", "dialect probe wrong operator / constant")
def fi40():
    for label, probe_a, probe_b in (
        ("mult3", "SELECT *, amount * 3 AS amount FROM t", "SELECT id AS x, amount * 3 AS \"X\" FROM t"),
        ("const", "SELECT *, 0 AS amount FROM t", "SELECT 1 AS x, amount AS \"X\" FROM t"),
    ):
        res = dialect_results(probe_a, probe_b)
        for r in res:
            check(r.status is T.Status.SHAPE_MISMATCH, f"[{label}] {r.case_id} got {r.status}: {r.detail}")
    return "operator/constant errors rejected on all 26 probes"


@fi("FI-41", "comments/strings cannot forge target fields")
def fi41():
    res = dialect_results(
        "SELECT 0 AS wrong FROM t /* amount * 2 AS amount */",
        "SELECT 'id AS x, amount AS \"X\"' AS wrong FROM t",
    )
    for r in res:
        check(r.status is T.Status.SHAPE_MISMATCH, f"{r.case_id} got {r.status}: {r.detail}")
    return "comment/string forgeries rejected on all 26 probes"


@fi("FI-42", "correctness verdict is independent of baseline presence/content")
def fi42():
    repaired = T.run_mid_case(
        FixedSQLCompiler("SELECT id, amount * 2 AS amount, dept FROM t"),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], "VIEW",
    )
    cid = repaired.case_id
    check(repaired.status is T.Status.MATCH, f"repair must MATCH, got {repaired.status}")

    strict = eval_partial_mode([repaired], [cid], mode="strict")
    check(strict.exit_code == 0, f"strict partial should accept repair, got {strict.exit_code}")

    frozen = eval_partial_mode([repaired], [cid], mode="baseline", baseline=CTX.baseline)
    check(frozen.exit_code == 1, "frozen baseline must drift on unexpected pass")
    check(frozen.baseline_diff["classifications"][cid] == "UNEXPECTED_PASS", "expected UNEXPECTED_PASS")

    without_entry = copy.deepcopy(CTX.baseline)
    without_entry["known_failures"] = [
        e for e in without_entry["known_failures"] if e["case_id"] != cid
    ]
    no_entry = eval_partial_mode([repaired], [cid], mode="baseline", baseline=without_entry)
    check(no_entry.exit_code == 0, f"baseline without entry should accept repair, got {no_entry.exit_code}")
    check(no_entry.baseline_diff["classifications"][cid] == "EXPECTED_MATCH", "expected EXPECTED_MATCH")

    poisoned = copy.deepcopy(CTX.baseline)
    for entry in poisoned["known_failures"]:
        if entry["case_id"] == cid:
            entry["failure_signature"]["observed"] = {"columns": ["bogus"], "rows": [[999]]}
    poisoned_ev = eval_partial_mode([repaired], [cid], mode="baseline", baseline=poisoned)
    check(poisoned_ev.exit_code == 1, "poisoned baseline must still drift on repair")
    check(poisoned_ev.baseline_diff["classifications"][cid] == "UNEXPECTED_PASS", "repair stays UNEXPECTED_PASS")
    check(repaired.status is T.Status.MATCH, "semantic status must not be modified by baseline comparisons")
    return "strict MATCH; frozen UNEXPECTED_PASS; removed entry EXPECTED_MATCH; poisoned baseline no semantic effect"


@fi("FI-43", "old layout change with new business error drifts")
def fi43():
    res = T.run_mid_case(
        FixedSQLCompiler("SELECT id, amount * 0 AS amount, dept, 123 AS extra FROM t"),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], "VIEW",
    )
    check(res.case_id == "MID-D0-OPEN-T01-VIEW", f"id={res.case_id}")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}: {res.detail}")
    check(any("unexpected_physical_columns:extra" in f for f in res.notes["findings"]),
          f"findings={res.notes['findings']}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1, f"expected exit 1, got {ev.exit_code}")
    check(
        ev.baseline_diff["classifications"]["MID-D0-OPEN-T01-VIEW"] == "CHANGED_FAILURE",
        f"classification={ev.baseline_diff['classifications'].get('MID-D0-OPEN-T01-VIEW')}",
    )
    same_layout_bad_values = T.run_mid_case(
        FixedSQLCompiler("SELECT id, amount * 0 AS amount, dept, 123 AS \"amount:1\" FROM t"),
        "D0", T.DATA_D0, "OPEN", T.T_BY_CODE["T01"], "VIEW",
    )
    check(
        same_layout_bad_values.status is T.Status.COLUMN_IDENTITY_MISMATCH,
        f"same legacy layout with wrong values got {same_layout_bad_values.status}",
    )
    check(
        "physical_values_mismatch" in same_layout_bad_values.notes["findings"],
        f"findings={same_layout_bad_values.notes['findings']}",
    )
    return "layout change + business error + value change both CHANGED_FAILURE"


@fi("FI-44", "undeclared extra business/helper output columns rejected")
def fi44():
    res = T.run_mid_case(
        FixedSQLCompiler("SELECT id, amount * 2 AS amount, dept, 1 AS junk FROM t"),
        "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], "VIEW",
    )
    check(res.case_id == "MID-D0-CLOSED-T01-VIEW", f"id={res.case_id}")
    check(res.status is T.Status.SHAPE_MISMATCH, f"expected SHAPE_MISMATCH, got {res.status}")
    check(any("junk" in f for f in res.notes["findings"]), f"findings={res.notes['findings']}")
    helper = T.run_mid_case(
        FixedSQLCompiler("SELECT id, amount * 2 AS amount, dept, 1 AS _mp_expr_99 FROM t"),
        "D0", T.DATA_D0, "CLOSED", T.T_BY_CODE["T01"], "VIEW",
    )
    check(helper.status is T.Status.SHAPE_MISMATCH, f"undeclared helper got {helper.status}")
    check(any("_mp_expr_99" in f for f in helper.notes["findings"]), f"findings={helper.notes['findings']}")
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1 and ev.baseline_diff["classifications"]["MID-D0-CLOSED-T01-VIEW"] == "NEW_FAILURE",
          "extra output column on good case must be NEW_FAILURE")
    return "undeclared junk/helper columns rejected; NEW_FAILURE exit 1"


@fi("FI-45", "simulated repair is not forced into failure by a stale/wrong baseline")
def fi45():
    res = agreement_with_sql("SELECT (SELECT SUM(amount * 2) FROM t) AS s", expected=60)
    check(res.status is T.Status.MATCH, f"repaired agreement must MATCH, got {res.status}: {res.detail}")
    cid = res.case_id
    ev = eval_full(replace_results(copy.deepcopy(CTX.results), [res]))
    check(ev.exit_code == 1, f"full frozen baseline must drift on repaired known failure, got {ev.exit_code}")
    cls = ev.baseline_diff["classifications"][cid]
    check(cls == "UNEXPECTED_PASS", f"expected UNEXPECTED_PASS, got {cls}")
    check(cls not in ("CHANGED_FAILURE", "SHAPE_MISMATCH", "UNKNOWN"), "repair misclassified as failure")
    strict = eval_partial_mode([res], [cid], mode="strict")
    check(strict.exit_code == 0, f"strict must accept repaired agreement, got {strict.exit_code}")
    return "repaired agreement: strict exit 0; frozen baseline UNEXPECTED_PASS"


# ---------------------------------------------------------------------------
# Round 4: dialect complete-query negative injections (D-F01..D-F21)
# ---------------------------------------------------------------------------


class DialectInjectCompiler:
    """Delegate to the real compiler, replacing one dialect/probe outcome."""

    def __init__(
        self, real: T.Compiler, target: str, probe: str, sql: str
    ) -> None:
        self.real = real
        self.target = target
        self.probe = probe
        self.sql = sql
        self.bin_path = real.bin_path
        self.injected = 0

    def compile(self, source: str, dialect: str = "sql.sqlite") -> T.CompileOutcome:
        if dialect == self.target and source == T.DIALECT_SOURCES[self.probe]:
            self.injected += 1
            return T.CompileOutcome(0, self.sql, "", False)
        return self.real.compile(source, dialect)


def dialect_boundary_results(
    target: str, probe: str, sql: str
) -> tuple[T.CaseResult, int]:
    compiler = DialectInjectCompiler(CTX.compiler, target, probe, sql)
    all_results = T.run_dialects(compiler)
    check(compiler.injected == 1, f"dialect injection did not hit target: {compiler.injected}")
    case_id = f"DIALECT-{target}-{probe}"
    injected = by_id(all_results, case_id)
    control_by = {r.case_id: r for r in CTX.results}
    for res in all_results:
        if res.case_id == case_id:
            continue
        check(
            T.canonical_json(res.to_json())
            == T.canonical_json(control_by[res.case_id].to_json()),
            f"unrelated dialect result changed during injection: {res.case_id}",
        )
    return injected, compiler.injected


def assert_full_negative_dialect(
    target: str,
    probe: str,
    sql: str,
    *,
    needle: str | None = None,
    expected_status: T.Status = T.Status.SHAPE_MISMATCH,
) -> str:
    injected, count = dialect_boundary_results(target, probe, sql)
    check(
        injected.status is expected_status,
        f"{injected.case_id} got {injected.status}: {injected.detail}",
    )
    if needle is not None:
        blob = json.dumps(injected.notes, default=str)
        check(needle in blob, f"{injected.case_id} missing finding {needle!r}: {blob[:600]}")
    summary = T.validate_full_injection(
        CTX.results,
        [injected],
        CTX.inventory,
        CTX.obligations,
        CTX.baseline,
        expected_status={injected.case_id: expected_status},
        expected_classification={injected.case_id: "NEW_FAILURE"},
        injection_count=count,
        expected_injection_count=1,
    )
    return (
        f"{injected.case_id}: {injected.status.value} -> NEW_FAILURE; "
        f"baseline exit {summary['baseline_exit']}, strict added {summary['strict_added']}"
    )


def probe_mismatch(
    label: str, probe: str, sql: str, needle: str | None = None,
    *, target: str | None = None,
) -> dict:
    res = T.verify_dialect_probe_shape(sql, probe, target)
    check(
        res["status"] == "STRUCTURE_MISMATCH",
        f"[{label}] probe {probe} accepted {sql!r}: {res}",
    )
    if needle is not None:
        check(
            any(needle in f for f in res["findings"]),
            f"[{label}] missing {needle!r} in {res['findings']}",
        )
    return res


@fi("FI-46", "D-F01..F05 unbound/mixed qualifiers and alias visibility")
def fi46():
    variants = [
        ("D-F01-B-q", "B", 'SELECT q.id AS x, q.amount AS "X" FROM t AS a', "unbound"),
        ("D-F01-B-mixed-bound-unbound", "B", 'SELECT q.id AS x, a.amount AS "X" FROM t AS a', "unbound"),
        ("D-F02-A-calc-q", "A", "SELECT a.id, q.amount * 2 AS amount, a.dept FROM t AS a", "unbound"),
        ("D-F02-A-calc-q-wild", "A", "SELECT a.*, q.amount * 2 AS amount FROM t AS a", "unbound"),
        ("D-F03-B-wildcard", "B", "SELECT a.*, amount AS \"X\" FROM t AS a", "unexpected_wildcard"),
        ("D-F03-A-wildcard-q", "A", "SELECT q.*, a.amount * 2 AS amount FROM t AS a", "unbound_wildcard"),
        ("D-F04-mixed", "A", "SELECT a.id, q.amount * 2 AS amount, a.dept FROM t AS a", "unbound"),
        ("D-F05-original-hidden", "A", "SELECT t.id, t.amount * 2 AS amount, t.dept FROM t AS a", "unbound"),
        ("D-F05-original-hidden-wild", "A", "SELECT t.*, t.amount * 2 AS amount FROM t AS a", "unbound"),
        ("D-F05-original-hidden-B", "B", 'SELECT t.id AS x, t.amount AS "X" FROM t AS a', "unbound"),
    ]
    for label, probe, sql, needle in variants:
        probe_mismatch(label, probe, sql, needle)
    # Quoted representative dialect forms must also bind qualifiers.
    quoted = [
        ("D-F01-snowflake-B", "B", 'SELECT "q"."id" AS "x", "q"."amount" AS "X" FROM "t" AS "a"'),
        ("D-F05-snowflake-hidden", "A", 'SELECT "t".*, "t"."amount" * 2 AS "amount" FROM "t" AS "a"'),
        ("D-F03-oracle-wild", "A", 'SELECT "q".*, "a"."amount" * 2 AS "amount" FROM "t" AS "a"'),
        ("D-F05-mysql-backtick", "B", 'SELECT `t`.`id` AS `x`, `t`.`amount` AS `X` FROM `t` AS `a`'),
        ("D-F01-mssql-bracket", "B", 'SELECT [q].[id] AS [x], [q].[amount] AS [X] FROM [t] AS [a]'),
    ]
    for label, probe, sql in quoted:
        probe_mismatch(label, probe, sql, "unbound")
    # All 13 dialects reject an unbound qualifier in Probe B.
    all_res = df = T.run_dialects(
        DialectStubCompiler(
            "SELECT *, amount * 2 AS amount FROM t",
            'SELECT q.id AS x, q.amount AS "X" FROM t AS a',
        )
    )
    for res in all_res:
        if res.case_id.endswith("-B"):
            check(res.notes.get("structure_status") == "STRUCTURE_MISMATCH",
                  f"{res.case_id} structure={res.notes.get('structure_status')}")
            if res.case_id == "DIALECT-sql.sqlite-B":
                # SQLite executes the injected unbound-qualifier SQL and fails at the
                # engine boundary; the structure verdict itself is still MISMATCH.
                check(res.status in (T.Status.SHAPE_MISMATCH, T.Status.SQL_EXECUTION_ERROR),
                      f"{res.case_id} got {res.status}")
            else:
                check(res.status is T.Status.SHAPE_MISMATCH, f"{res.case_id} got {res.status}")
            check(any("unbound" in f for f in res.notes["structure_findings"]),
                  f"{res.case_id} findings={res.notes['structure_findings']}")
    return f"{len(variants)} dialect variants + {len(quoted)} quoted variants + 13 B probes rejected"


@fi("FI-47", "D-F06..F11 source path replacement and extra WHERE/LIMIT/OFFSET/FETCH/TOP")
def fi47():
    variants = [
        ("D-F06-other-t", "A", "SELECT id, amount * 2 AS amount, dept FROM other.t", "source_relation_mismatch"),
        ("D-F06-other-t-B", "B", 'SELECT id AS x, amount AS "X" FROM other.t', "source_relation_mismatch"),
        ("D-F07-multipath", "A", "SELECT id, amount * 2 AS amount, dept FROM catalog.schema.t", "source_relation_mismatch"),
        ("D-F07-multipath-quoted", "B", 'SELECT id AS x, amount AS "X" FROM "catalog"."schema"."t"', "source_relation_mismatch"),
        ("D-F08-where-10", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE 1 = 0", "WHERE"),
        ("D-F08-where-10-B", "B", 'SELECT id AS x, amount AS "X" FROM t WHERE 1 = 0', "WHERE"),
        ("D-F09-where-filter", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE amount > 0", "WHERE"),
        ("D-F09-where-or", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE 1 = 1 OR 2 = 2", "WHERE"),
        ("D-F10-limit-1", "A", "SELECT id, amount * 2 AS amount, dept FROM t LIMIT 1", "LIMIT"),
        ("D-F10-limit-999999", "A", "SELECT id, amount * 2 AS amount, dept FROM t LIMIT 999999", "LIMIT"),
        ("D-F10-limit-0", "B", 'SELECT id AS x, amount AS "X" FROM t LIMIT 0', "LIMIT"),
        ("D-F11-offset", "A", "SELECT id, amount * 2 AS amount, dept FROM t OFFSET 1", "OFFSET"),
        ("D-F11-fetch", "A", "SELECT id, amount * 2 AS amount, dept FROM t FETCH FIRST 1 ROWS ONLY", "FETCH"),
        ("D-F11-top", "A", "SELECT TOP 1 id, amount * 2 AS amount, dept FROM t", "modifier"),
        ("D-F11-limit-comma", "B", 'SELECT id AS x, amount AS "X" FROM t LIMIT 0, 1', "LIMIT"),
    ]
    for label, probe, sql, needle in variants:
        res = probe_mismatch(label, probe, sql, needle)
        check(res["status"] == "STRUCTURE_MISMATCH", f"[{label}] {res}")
    # SQLite real execution evidence: LIMIT 1 / WHERE 1=0 really lose rows.
    for label, probe, sql, expected_rows in (
        ("sqlite-where-1eq0", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE 1 = 0", 0),
        ("sqlite-limit-1", "A", "SELECT id, amount * 2 AS amount, dept FROM t LIMIT 1", 1),
    ):
        res = assert_full_negative_dialect(
            "sql.sqlite", probe, sql, needle="sql_trailing_clause" if "WHERE" in sql else "LIMIT"
        )
        injected = by_id(CTX.results, f"DIALECT-sql.sqlite-{probe}")
        rerun, _ = dialect_boundary_results("sql.sqlite", probe, sql)
        check(rerun.status is T.Status.SHAPE_MISMATCH, f"[{label}] {rerun.status}")
        check(
            len(rerun.notes.get("engine_rows", [])) == expected_rows,
            f"[{label}] expected real SQLite rows={expected_rows}, "
            f"got {len(rerun.notes.get('engine_rows', []))}",
        )
    return f"{len(variants)} clause/path variants rejected; SQLite row-loss evidence asserted"


@fi("FI-48", "D-F12..F14 set operations and row-count modifiers")
def fi48():
    variants = [
        ("D-F12-union-all", "A", "SELECT id, amount * 2 AS amount, dept FROM t UNION ALL SELECT id, amount, dept FROM t", "UNION"),
        ("D-F12-union-distinct", "A", "SELECT id, amount * 2 AS amount, dept FROM t UNION SELECT id, amount, dept FROM t", "UNION"),
        ("D-F13-intersect", "A", "SELECT id, amount * 2 AS amount, dept FROM t INTERSECT SELECT id, amount, dept FROM t", "INTERSECT"),
        ("D-F13-except", "A", "SELECT id, amount * 2 AS amount, dept FROM t EXCEPT SELECT id, amount, dept FROM t", "EXCEPT"),
        ("D-F13-union-B", "B", 'SELECT id AS x, amount AS "X" FROM t UNION ALL SELECT id, amount FROM t', "UNION"),
        ("D-F14-distinct", "A", "SELECT DISTINCT id, amount * 2 AS amount, dept FROM t", "DISTINCT"),
        ("D-F14-distinct-B", "B", 'SELECT DISTINCT id AS x, amount AS "X" FROM t', "DISTINCT"),
        ("D-F14-distinct-on", "A", "SELECT DISTINCT ON (id) id, amount * 2 AS amount, dept FROM t", "DISTINCT"),
        ("D-F14-top", "B", 'SELECT TOP 1 id AS x, amount AS "X" FROM t', "TOP"),
        ("D-F14-unique", "A", "SELECT UNIQUE id, amount * 2 AS amount, dept FROM t", "UNIQUE"),
    ]
    for label, probe, sql, needle in variants:
        probe_mismatch(label, probe, sql, needle)
    # SQLite real execution evidence: UNION ALL duplicates rows.
    rerun, _ = dialect_boundary_results(
        "sql.sqlite", "A",
        "SELECT id, amount * 2 AS amount, dept FROM t UNION ALL SELECT id, amount, dept FROM t",
    )
    check(rerun.status is T.Status.SHAPE_MISMATCH, f"union inject got {rerun.status}")
    check(
        len(rerun.notes.get("engine_rows", [])) == 8,
        f"expected 8 SQLite rows from UNION ALL, got {len(rerun.notes.get('engine_rows', []))}",
    )
    return f"{len(variants)} set-op/modifier variants rejected; SQLite duplicate-row evidence=8"


@fi("FI-49", "D-F15..F16 joins, multiple sources, GROUP BY/HAVING/QUALIFY")
def fi49():
    variants = [
        ("D-F15-join", "A", "SELECT t.id, t.amount * 2 AS amount, t.dept FROM t JOIN u ON t.id = u.id", "JOIN"),
        ("D-F15-left-join", "A", "SELECT t.id, t.amount * 2 AS amount, t.dept FROM t LEFT JOIN u ON t.id = u.id", "LEFT"),
        ("D-F15-comma", "A", "SELECT id, amount * 2 AS amount, dept FROM t, u", "comma"),
        ("D-F15-comma-B", "B", 'SELECT id AS x, amount AS "X" FROM t, u', "comma"),
        ("D-F15-subquery-source", "A", "SELECT id, amount * 2 AS amount, dept FROM (SELECT * FROM t) AS s", "subquery"),
        ("D-F16-group-by", "A", "SELECT id, amount * 2 AS amount, dept FROM t GROUP BY id", "GROUP"),
        ("D-F16-having", "A", "SELECT id, amount * 2 AS amount, dept FROM t HAVING amount > 0", "HAVING"),
        ("D-F16-qualify", "B", 'SELECT id AS x, amount AS "X" FROM t QUALIFY id > 0', "QUALIFY"),
        ("D-F16-order-by", "A", "SELECT id, amount * 2 AS amount, dept FROM t ORDER BY id", "ORDER"),
        ("D-F16-window", "A", "SELECT id, amount * 2 AS amount, dept FROM t WINDOW w AS ()", "WINDOW"),
    ]
    for label, probe, sql, needle in variants:
        probe_mismatch(label, probe, sql, needle)
    return f"{len(variants)} join/multi-source/grouping variants rejected"


@fi("FI-50", "D-F17..F19 multiple statements, trailing tokens, malformed structures")
def fi50():
    variants = [
        ("D-F17-second-stmt", "A", "SELECT id, amount * 2 AS amount, dept FROM t; SELECT 1", "multiple_statements"),
        ("D-F17-second-select", "B", 'SELECT id AS x, amount AS "X" FROM t; DELETE FROM t', "multiple_statements"),
        ("D-F18-extra-after-alias", "A", "SELECT id, amount * 2 AS amount, dept FROM t AS a garbage", "unconsumed"),
        ("D-F18-number", "A", "SELECT id, amount * 2 AS amount, dept FROM t 123", "unconsumed"),
        ("D-F18-two-semis", "B", 'SELECT id AS x, amount AS "X" FROM t;;', "multiple_statements"),
        ("D-F19-unterminated-string", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE 'x = 1", "uncertain"),
        ("D-F19-unterminated-quoted-ident", "B", 'SELECT id AS "x, amount AS "X" FROM t', "uncertain"),
        ("D-F19-unbalanced-paren", "A", "SELECT id, (amount * 2 AS amount, dept FROM t", "uncertain"),
        ("D-F19-dangling-dot", "A", "SELECT id, amount * 2 AS amount, dept FROM t.", "uncertain"),
        ("D-F19-unclosed-comment", "B", 'SELECT id AS x, amount AS "X" FROM t /* comment', "uncertain"),
        ("D-F19-empty-select", "A", "SELECT FROM t", "uncertain"),
        ("D-F19-leading-with", "A", "WITH x AS (SELECT * FROM t) SELECT id, amount * 2 AS amount, dept FROM x", "uncertain"),
        ("D-F19-subquery-projection", "A", "SELECT id, (SELECT amount * 2 FROM t LIMIT 1) AS amount, dept FROM t", "uncertain"),
    ]
    for label, probe, sql, needle in variants:
        res = T.verify_dialect_probe_shape(sql, probe)
        if needle == "uncertain":
            check(res["status"] == "STRUCTURE_UNCERTAIN",
                  f"[{label}] expected UNCERTAIN, got {res['status']}: {res['findings']}")
        else:
            check(res["status"] == "STRUCTURE_MISMATCH",
                  f"[{label}] expected MISMATCH, got {res['status']}: {res['findings']}")
            check(any(needle in f for f in res["findings"]),
                  f"[{label}] missing {needle!r} in {res['findings']}")
    return f"{len(variants)} malformed/multi-statement/trailing variants blocked"


@fi("FI-51", "D-F20/F21 disguised projection, wrong SQLite binding, extra combinations")
def fi51():
    # Correct-looking output aliases but wrong source/extra clauses.
    variants = [
        ("D-F20-A-wrong-source-mask", "A", "SELECT id, amount * 2 AS amount, dept FROM t -- WHERE 1=0", None),
        ("D-F20-B-wrong-source-mask", "B", 'SELECT id AS x, amount AS "X" FROM other.t -- FROM t', "source_relation_mismatch"),
        ("D-F21-A-where-and-limit", "A", "SELECT id, amount * 2 AS amount, dept FROM t WHERE 1=0 LIMIT 0", "WHERE"),
        ("D-F21-B-comment-keyword", "B", 'SELECT id AS x, amount AS "X" FROM t /* WHERE 1=0 UNION ALL */', None),
        ("D-F21-A-multi-clause", "A", "SELECT DISTINCT id, amount * 2 AS amount, dept FROM t GROUP BY id HAVING 1=1 LIMIT 1", "DISTINCT"),
        ("D-F21-B-alias-hide-wild", "B", 'SELECT a.*, a.amount AS "X" FROM t AS a', "unexpected_wildcard"),
        ("D-F21-A-semicolon-tail", "A", "SELECT id, amount * 2 AS amount, dept FROM t; -- trailing comment", None),
    ]
    for label, probe, sql, needle in variants:
        if needle is None:
            res = T.verify_dialect_probe_shape(sql, probe)
            check(res["status"] == "STRUCTURE_VERIFIED",
                  f"[{label}] control variant should remain legal: {res}")
        else:
            probe_mismatch(label, probe, sql, needle)
    # Wrong SQLite binding: "X" bound to id instead of amount (engine rows show wrong binding).
    rerun, _ = dialect_boundary_results(
        "sql.sqlite", "B", 'SELECT id AS x, id AS "X" FROM t'
    )
    check(rerun.status is T.Status.SHAPE_MISMATCH, f"sqlite wrong-binding status {rerun.status}")
    rows = rerun.notes.get("engine_rows", [])
    check(rows == [[1, 1], [2, 2], [3, 3], [4, 4]],
          f"expected wrong-binding rows, got {rows}")
    summary = T.validate_full_injection(
        CTX.results, [rerun], CTX.inventory, CTX.obligations, CTX.baseline,
        expected_status={rerun.case_id: T.Status.SHAPE_MISMATCH},
        expected_classification={rerun.case_id: "NEW_FAILURE"},
        injection_count=2, expected_injection_count=2,
    )
    return f"{len(variants)} control/disguised variants checked; wrong SQLite binding evidence + full drift"


@fi("FI-52", "full 801 injection: Probe B unbound qualifier q (sql.postgres-B)")
def fi52():
    return assert_full_negative_dialect(
        "sql.postgres", "B",
        'SELECT q.id AS x, q.amount AS "X" FROM t AS a',
        needle="unbound",
    )


@fi("FI-53", "full 801 injection: Probe A WHERE 1=0 (sql.sqlite-A)")
def fi53():
    return assert_full_negative_dialect(
        "sql.sqlite", "A",
        "SELECT id, amount * 2 AS amount, dept FROM t WHERE 1 = 0",
        needle="WHERE",
    )


@fi("FI-54", "full 801 injection: Probe A source other.t (sql.postgres-A)")
def fi54():
    return assert_full_negative_dialect(
        "sql.postgres", "A",
        "SELECT id, amount * 2 AS amount, dept FROM other.t",
        needle="source_relation_mismatch",
    )


@fi("FI-55", "full 801 injection: Probe A UNION ALL (sql.mysql-A)")
def fi55():
    return assert_full_negative_dialect(
        "sql.mysql", "A",
        "SELECT id, amount * 2 AS amount, dept FROM t UNION ALL SELECT id, amount, dept FROM t",
        needle="UNION",
    )


def full_lineage_injection(
    case_id: str, mutate, *, needle: str | None = None
) -> str:
    spec = T.LINEAGE_SPECS[case_id]
    base = real_lineage_doc(case_id)
    ok_real, findings_real = T.validate_lineage_doc(base, spec)
    check(ok_real, f"real {case_id} lineage must pass before mutation: {findings_real}")
    mutated = copy.deepcopy(base)
    mutate(mutated)
    ok_bad, findings_bad = T.validate_lineage_doc(mutated, spec)
    check(not ok_bad, f"{case_id} mutation accepted: {findings_bad}")
    if needle is not None:
        check(any(needle in f for f in findings_bad),
              f"{case_id} missing {needle!r} in {findings_bad}")
    calls = {"n": 0}

    def runner(source: str):
        for cid, sp in T.LINEAGE_SPECS.items():
            if source == sp["query"]:
                if cid == case_id:
                    calls["n"] += 1
                    return copy.deepcopy(mutated), "", ""
                return real_lineage_doc(cid), "", ""
        raise AssertionError(f"unexpected lineage source: {source!r}")

    results = T.run_lineage_cases(CTX.bin_path, CTX.compiler, lineage_runner=runner)
    agree_id = "LINEAGE-AGREE-T01" if case_id == "LINEAGE-T01" else "LINEAGE-AGREE-JOIN"
    affected = [case_id, agree_id]
    replacements = []
    for cid in affected:
        res = by_id(results, cid)
        check(
            res.status is T.Status.COLUMN_IDENTITY_MISMATCH,
            f"{cid} got {res.status}: {res.detail}",
        )
        check(res.status is not T.Status.HARNESS_ERROR, f"{cid} must not be HARNESS_ERROR")
        replacements.append(res)
    check(calls["n"] == 2, f"{case_id} lineage evaluation did not hit both paths: {calls['n']}")
    # The target case was MATCH in the frozen baseline -> NEW_FAILURE. The linked
    # agreement case was already a frozen COLUMN_IDENTITY_MISMATCH (known failure B03),
    # and the mutated lineage output changes its failure signature -> CHANGED_FAILURE.
    expected_classes = {case_id: "NEW_FAILURE", agree_id: "CHANGED_FAILURE"}
    summary = T.validate_full_injection(
        CTX.results,
        replacements,
        CTX.inventory,
        CTX.obligations,
        CTX.baseline,
        expected_status={cid: T.Status.COLUMN_IDENTITY_MISMATCH for cid in affected},
        expected_classification=expected_classes,
        expected_affected_ids=set(affected),
        injection_count=calls["n"],
        expected_injection_count=2,
    )
    return (
        f"{case_id} -> COLUMN_IDENTITY_MISMATCH/NEW_FAILURE; {agree_id} -> CHANGED_FAILURE "
        f"(findings={findings_bad[:2]}); baseline exit {summary['baseline_exit']}, "
        f"strict added {summary['strict_added']}"
    )


@fi("FI-56", "full 801 injection: LINEAGE-T01 forged alias + qualified_name (bogus.amount)")
def fi56():
    def mutate(doc: dict) -> None:
        src = doc["columns"][0]["sources"][0]
        src["table_alias"] = "bogus"
        src["qualified_name"] = "bogus.amount"

    return full_lineage_injection("LINEAGE-T01", mutate, needle="qualified_name_inconsistent")


@fi("FI-57", "full 801 injection: LINEAGE-JOIN output/predicate reference instance conflict")
def fi57():
    def mutate(doc: dict) -> None:
        # t.id predicate silently reuses the u reference instance (ref_id=1).
        doc["predicate_sources"][0]["table_ref_id"] = doc["predicate_sources"][1]["table_ref_id"]

    return full_lineage_injection("LINEAGE-JOIN", mutate, needle="table_ref_conflict")


@fi("FI-58", "lineage negative matrix L-F01..F18 (official cases, full run verdict)")
def fi58():
    t01_doc = real_lineage_doc("LINEAGE-T01")
    join_doc = real_lineage_doc("LINEAGE-JOIN")
    t01_source = t01_doc["columns"][0]["sources"][0]
    join_src = join_doc["columns"][0]["sources"][0]
    join_preds = join_doc["predicate_sources"]

    # Pure structural variants (each asserted separately).
    pure_variants = [
        ("L-F01-alias-only", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias="bogus"), "unexpected_source_relation"),
        ("L-F02-qualified-only", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(qualified_name="bogus.amount"), "qualified_name_inconsistent"),
        ("L-F03-both-forged", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias="bogus", qualified_name="bogus.amount"), "qualified_name_inconsistent"),
        ("L-F06-duplicate-table-id", "LINEAGE-T01", lambda d: d["source_tables"].append({"kind": "extern_table", "table_id": d["source_tables"][0]["table_id"], "path": ["other"], "name": "other"}), "duplicate_source_table_id"),
        ("L-F09-collapse-ref-ids", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_ref_id=d["predicate_sources"][1]["table_ref_id"]), "table_ref_conflict"),
        ("L-F12-forged-predicate-alias", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_alias="bogus", qualified_name="bogus.id"), "unexpected_source_relation"),
        ("L-F13-missing-source", "LINEAGE-T01", lambda d: d["columns"][0].update(sources=[]), "missing_sources"),
        ("L-F13-duplicate-source", "LINEAGE-T01", lambda d: d["columns"][0]["sources"].append(copy.deepcopy(d["columns"][0]["sources"][0])), "duplicate_source_entries"),
        ("L-F13-extra-source", "LINEAGE-T01", lambda d: d["columns"][0]["sources"].append(copy.deepcopy(join_src)), "unexpected_sources"),
        ("L-F14-table-id-bool", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_id=True), "invalid_table_id"),
        ("L-F14-table-id-string", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_id="0"), "invalid_table_id"),
        ("L-F14-ref-id-bool", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_ref_id=True), "invalid_table_ref_id"),
        ("L-F14-ref-id-none", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_ref_id=None), "invalid_table_ref_id"),
        ("L-F15-qualified-right-column-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(column="wrong"), "qualified_name_inconsistent"),
        ("L-F16-role-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(role="derived"), "missing_sources"),
        ("L-F16-kind-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(kind="cte"), "invalid_source_kind"),
        ("L-F16-wildcard-wrong", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(is_wildcard=True), "missing_sources"),
        ("L-F17-missing-ref-field", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].pop("table_ref_id"), "missing_field:table_ref_id"),
        ("L-F17-missing-qualified", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].pop("qualified_name"), "missing_field:qualified_name"),
        ("L-F18-alias-swap-cross-instance", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(table_alias="u"), "unexpected_source_relation"),
        ("L-F18-source-table-kind", "LINEAGE-T01", lambda d: d["source_tables"][0].update(kind="cte"), "invalid_source_table_kind"),
        ("L-F18-predicate-qualified-forged", "LINEAGE-JOIN", lambda d: d["predicate_sources"][0].update(qualified_name="u.id"), "qualified_name_inconsistent"),
        ("L-F18-ref-split-output-predicate", "LINEAGE-JOIN", lambda d: d["predicate_sources"][1].update(table_ref_id=0), "table_ref_conflict"),
        ("L-F18-empty-alias", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_alias=""), "invalid_table_alias"),
        ("L-F18-table-path-empty", "LINEAGE-T01", lambda d: d["columns"][0]["sources"][0].update(table_path=[]), "invalid_table_path"),
    ]
    for label, cid, mutate, needle in pure_variants:
        base = real_lineage_doc(cid)
        mutate(base)
        ok, findings = T.validate_lineage_doc(base, T.LINEAGE_SPECS[cid])
        check(not ok, f"[{label}] accepted")
        check(any(needle in f for f in findings), f"[{label}] missing {needle!r}: {findings}")

    # Official-case full-run verdicts for representative variants of each class.
    full_t01 = [
        ("L-F01/02/03-forgery", lambda d: d["columns"][0]["sources"][0].update(table_alias="bogus", qualified_name="bogus.amount")),
        ("L-F13-extra-source-full", lambda d: d["columns"][0]["sources"].append(copy.deepcopy(join_src))),
        ("L-F17-missing-ref-full", lambda d: d["columns"][0]["sources"][0].pop("table_ref_id")),
    ]
    for label, mutate in full_t01:
        detail = full_lineage_injection("LINEAGE-T01", mutate)
        check("NEW_FAILURE" in detail and "COLUMN_IDENTITY_MISMATCH" in detail, f"[{label}] {detail}")
    full_join = [
        ("L-F07-shared-ref-full", lambda d: d["predicate_sources"][0].update(table_ref_id=d["predicate_sources"][1]["table_ref_id"])),
        ("L-F08-split-ref-full", lambda d: d["predicate_sources"][1].update(table_ref_id=0)),
        ("L-F12-predicate-alias-full", lambda d: d["predicate_sources"][0].update(table_alias="bogus", qualified_name="bogus.id")),
    ]
    for label, mutate in full_join:
        detail = full_lineage_injection("LINEAGE-JOIN", mutate)
        check("NEW_FAILURE" in detail and "COLUMN_IDENTITY_MISMATCH" in detail, f"[{label}] {detail}")
    return (
        f"{len(pure_variants)} structural variants rejected; "
        f"{len(full_t01) + len(full_join)} official-case full-run injections -> NEW_FAILURE"
    )


SELF_JOIN_QUERY = "from a=t\njoin b=t (a.id == b.id)\nselect {x=a.amount,y=b.amount}\n"


def self_join_spec() -> dict:
    return T.build_lineage_spec(
        SELF_JOIN_QUERY,
        {"a_ref": (["t"], "a"), "b_ref": (["t"], "b")},
        [
            {"index": 0, "name": "x", "sources": [{"relation": "a_ref", "column": "amount", "role": "direct"}], "required_transforms": ("joined",)},
            {"index": 1, "name": "y", "sources": [{"relation": "b_ref", "column": "amount", "role": "direct"}], "required_transforms": ("joined",)},
        ],
        [
            {"relation": "a_ref", "column": "id", "role": "predicate"},
            {"relation": "b_ref", "column": "id", "role": "predicate"},
        ],
    )


@fi("FI-59", "independent self-join lineage identity fixtures (not part of 801 inventory)")
def fi59():
    doc, err, kind = T.run_lineage_doc(CTX.bin_path, SELF_JOIN_QUERY)
    check(kind == "" and doc is not None, f"real self-join lineage failed: {kind} {err}")
    spec = self_join_spec()
    ok, findings = T.validate_lineage_doc(doc, spec)
    check(ok, f"real self-join lineage rejected: {findings}")
    ids = [(c["name"], c["sources"][0]["table_id"], c["sources"][0]["table_ref_id"], c["sources"][0]["table_alias"], c["sources"][0]["qualified_name"]) for c in doc["columns"]]
    check(ids == [("x", 0, 0, "a", "t.amount"), ("y", 0, 1, "b", "t.amount")], f"unexpected self-join ids: {ids}")
    variants = []
    d = copy.deepcopy(doc); d["columns"][1]["sources"][0]["table_ref_id"] = 0
    variants.append(("L-F09-selfjoin-collapse", d, "table_ref_conflict"))
    d = copy.deepcopy(doc)
    d["columns"][0]["sources"], d["columns"][1]["sources"] = d["columns"][1]["sources"], d["columns"][0]["sources"]
    variants.append(("L-F10-selfjoin-swap-output-sources", d, "missing_sources"))
    d = copy.deepcopy(doc); d["columns"][0]["sources"][0]["table_alias"] = "b"; d["columns"][0]["sources"][0]["qualified_name"] = "t.amount"
    variants.append(("L-F11-alias-of-other-instance", d, "table_ref_conflict"))
    d = copy.deepcopy(doc); d["predicate_sources"][0]["table_ref_id"] = 1
    variants.append(("L-F12-predicate-ref-conflict", d, "table_ref_conflict"))
    d = copy.deepcopy(doc); d["columns"][0]["sources"].append(copy.deepcopy(d["columns"][0]["sources"][0]))
    variants.append(("L-F13-duplicate-selfjoin-source", d, "duplicate_source_entries"))
    d = copy.deepcopy(doc); d["columns"][0]["sources"][0]["table_ref_id"] = False
    variants.append(("L-F14-bool-ref-id", d, "invalid_table_ref_id"))
    d = copy.deepcopy(doc); d["predicate_sources"][0].pop("table_ref_id")
    variants.append(("L-F17-missing-predicate-ref", d, "missing_field:table_ref_id"))
    d = copy.deepcopy(doc); d["columns"][0]["sources"][0]["table_alias"] = "c"; d["columns"][0]["sources"][0]["qualified_name"] = "t.amount"
    variants.append(("L-F18-extra-alias-instance", d, "unexpected_source_relation"))
    d = copy.deepcopy(doc)
    d["source_tables"].append({"kind": "extern_table", "table_id": 0, "path": ["t"], "name": "t"})
    variants.append(("L-F18-duplicate-catalog", d, "duplicate_source_table_id"))
    d = copy.deepcopy(doc); d["predicate_sources"][1]["qualified_name"] = "t.k"
    variants.append(("L-F18-predicate-qualified", d, "qualified_name_inconsistent"))
    for label, mutated, needle in variants:
        ok_bad, findings_bad = T.validate_lineage_doc(mutated, spec)
        check(not ok_bad, f"[{label}] independent fixture accepted")
        check(any(needle in f for f in findings_bad), f"[{label}] missing {needle!r}: {findings_bad}")
        ok_eval, _, _, _, eval_findings = T.evaluate_lineage(
            CTX.bin_path, spec, lineage_runner=lambda s, m=mutated: (m, "", "")
        )
        check(not ok_eval, f"[{label}] evaluate_lineage accepted")
        check(any(needle in f for f in eval_findings), f"[{label}] evaluate findings={eval_findings}")
    return f"real self-join identity ok; {len(variants)} independent negative fixtures rejected via core evaluator (scope: fixture, not 801)"


@fi("FI-60", "full-injection guard self-tests: broken tests must be detected")
def fi60():
    control = CTX.results
    target_id = "DIALECT-sql.postgres-A"
    stock = by_id(control, target_id)
    bad_sql = "SELECT id, amount * 2 AS amount, dept FROM other.t"
    injected, count = dialect_boundary_results("sql.postgres", "A", bad_sql)
    valid_kwargs = dict(
        expected_status={target_id: T.Status.SHAPE_MISMATCH},
        expected_classification={target_id: "NEW_FAILURE"},
        injection_count=count,
        expected_injection_count=1,
    )
    # Baseline guard: a no-op replacement must be detected.
    try:
        T.validate_full_injection(
            control, [copy.deepcopy(stock)], CTX.inventory, CTX.obligations, CTX.baseline,
            expected_status={target_id: T.Status.VALUE_MISMATCH},
            expected_classification={target_id: "NEW_FAILURE"},
            injection_count=1, expected_injection_count=1,
        )
    except T.CheckFailure:
        pass
    else:
        raise AssertionError("guard failed to detect unchanged replacement")
    # Nonexistent target ID.
    fake = copy.deepcopy(injected)
    fake.case_id = "DIALECT-NO-SUCH-TARGET-A"
    try:
        T.validate_full_injection(
            control, [fake], CTX.inventory, CTX.obligations, CTX.baseline,
            expected_status={fake.case_id: T.Status.SHAPE_MISMATCH},
            expected_classification={fake.case_id: "NEW_FAILURE"},
            injection_count=1, expected_injection_count=1,
        )
    except (T.CheckFailure, AssertionError):
        pass
    else:
        raise AssertionError("guard failed to detect unknown injection target")
    # Duplicate replacement result IDs.
    try:
        T.validate_full_injection(
            control, [injected, copy.deepcopy(injected)], CTX.inventory,
            CTX.obligations, CTX.baseline,
            expected_status={target_id: T.Status.SHAPE_MISMATCH},
            expected_classification={target_id: "NEW_FAILURE"},
            injection_count=1, expected_injection_count=1,
        )
    except (T.CheckFailure, AssertionError):
        pass
    else:
        raise AssertionError("guard failed to detect duplicate replacement IDs")
    # Injection counter mismatch (test never hit its target).
    try:
        T.validate_full_injection(
            control, [injected], CTX.inventory, CTX.obligations, CTX.baseline,
            **{**valid_kwargs, "injection_count": 0},
        )
    except T.CheckFailure:
        pass
    else:
        raise AssertionError("guard failed to detect injection miss")
    # Expected-status mismatch (would also catch strict already-failing false positive).
    try:
        T.validate_full_injection(
            control, [injected], CTX.inventory, CTX.obligations, CTX.baseline,
            expected_status={target_id: T.Status.MATCH},
            expected_classification={target_id: "NEW_FAILURE"},
            injection_count=1, expected_injection_count=1,
        )
    except T.CheckFailure:
        pass
    else:
        raise AssertionError("guard failed to detect wrong expected status")
    # Positive control still passes and control group remains untouched.
    snapshot = [T.canonical_json(r.to_json()) for r in control]
    summary = T.validate_full_injection(
        control, [injected], CTX.inventory, CTX.obligations, CTX.baseline, **valid_kwargs
    )
    check(summary["baseline_exit"] == 1, f"guard control baseline exit {summary['baseline_exit']}")
    check(snapshot == [T.canonical_json(r.to_json()) for r in control], "guard mutated control")
    # Attempted passive expectation: a known failure replaced by a good result must be UNEXPECTED_PASS.
    repaired = agreement_with_sql("SELECT (SELECT SUM(amount * 2) FROM t) AS s", expected=60)
    check(repaired.status is T.Status.MATCH, f"repair precondition {repaired.status}")
    repaired_summary = T.validate_full_injection(
        control, [repaired], CTX.inventory, CTX.obligations, CTX.baseline,
        expected_status={repaired.case_id: T.Status.MATCH},
        expected_classification={repaired.case_id: "UNEXPECTED_PASS"},
        injection_count=2, expected_injection_count=2,
    )
    check(repaired_summary["baseline_exit"] == 1, "known-failure repair must still drift")
    return "unchanged/unknown/duplicate/miss/wrong-status injections rejected; valid control & repair classified"


@fi("FI-61", "A executable comments and lexical comment context")
def fi61():
    uncertain_variants = [
        ("M-EXEC-01-where", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */"),
        ("M-EXEC-02-versioned-limit", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*!80000 LIMIT 1 */"),
        ("M-EXEC-03-distinct", "sql.mysql", "A",
         "SELECT /*! DISTINCT */ id, amount * 2 AS amount, dept FROM t"),
        ("M-EXEC-04-between-projection", "sql.mysql", "A",
         "SELECT id, amount /*! * 2 */ AS amount, dept FROM t"),
        ("M-EXEC-05-B-order", "sql.mysql", "B",
         "SELECT id AS x, amount AS `X` FROM t /*!50000 ORDER BY id */"),
        ("M-EXEC-06-B-projection", "sql.mysql", "B",
         "SELECT /*!50000 SQL_NO_CACHE */ id AS x, amount AS `X` FROM t"),
        ("M-EXEC-07-mariadb-exec", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*M!100000 WHERE 1=0 */"),
        ("M-UNCLOSED-block", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* unclosed"),
    ]
    for label, target, probe, sql in uncertain_variants:
        res = T.verify_dialect_probe_shape(sql, probe, target)
        check(res["status"] == "STRUCTURE_UNCERTAIN",
              f"[{label}] expected UNCERTAIN, got {res['status']}: {res['findings']}")
        if label == "M-UNCLOSED-block":
            check(any("sql_lex_failed" in f for f in res["findings"]),
                  f"[{label}] findings={res['findings']}")
        else:
            check(any("executable_comment_unsupported" in f for f in res["findings"]),
                  f"[{label}] findings={res['findings']}")

    verified_variants = [
        ("R-EXEC-01-ordinary-block-keywords", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* ordinary WHERE LIMIT UNION text */"),
        ("R-EXEC-02-block-with-fake-prefix-text", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /*! fake */"),
        ("R-EXEC-03-postgres-bang-is-plain", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */"),
        ("R-EXEC-04-line-LF", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment\n"),
        ("R-EXEC-05-line-CRLF", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment\r\n"),
        ("R-EXEC-06-line-CR", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment\r"),
        ("R-EXEC-07-line-eof", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment"),
        ("R-EXEC-08-mysql-hash", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t # WHERE 1=0\n"),
        ("R-EXEC-09-mysql-hash-eof", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t # WHERE 1=0"),
        ("R-EXEC-10-postgres-dashdash", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t --x\n"),
    ]
    for label, target, probe, sql in verified_variants:
        res = T.verify_dialect_probe_shape(sql, probe, target)
        check(res["status"] == "STRUCTURE_VERIFIED",
              f"[{label}] expected VERIFIED, got {res['status']}: {res['findings']}")

    mismatch_variants = [
        ("M-EXEC-08-line-then-WHERE-CRLF", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment\r\nWHERE 1=0", "WHERE"),
        ("M-EXEC-09-line-then-WHERE-CR", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t -- comment\rWHERE 1=0", "WHERE"),
        ("M-EXEC-10-mysql-dashdash-no-space", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t --x\n", "unconsumed"),
    ]
    for label, target, probe, sql, needle in mismatch_variants:
        res = T.verify_dialect_probe_shape(sql, probe, target)
        check(res["status"] == "STRUCTURE_MISMATCH",
              f"[{label}] expected MISMATCH, got {res['status']}: {res['findings']}")
        check(any(needle in f for f in res["findings"]),
              f"[{label}] missing {needle!r}: {res['findings']}")

    no_target = T.verify_dialect_probe_shape(
        "SELECT id, amount * 2 AS amount, dept FROM t --x\n", "A", None
    )
    check(no_target["status"] == "STRUCTURE_UNCERTAIN"
          and any("line_comment_semantics_uncertain" in f for f in no_target["findings"]),
          f"default --x must be uncertain: {no_target['findings']}")

    # Lexical context: quoted strings / quoted identifiers are consumed before
    # comment recognition, so /*! inside them is never an executable comment.
    str_tokens = T._tokenize_sql("SELECT '/*! WHERE 1=0 */' FROM t", "sql.mysql")
    check(str_tokens is not None and any(k == "STRING" for k, _ in str_tokens),
          f"string containing /*! mis-lexed: {str_tokens}")
    ident_tokens = T._tokenize_sql("SELECT `/*!` FROM `t`", "sql.mysql")
    check(ident_tokens is not None
          and any(k == "IDENT_BT" and v == "/*!" for k, v in ident_tokens),
          f"quoted identifier containing /*! mis-lexed: {ident_tokens}")
    check(T._tokenize_sql(
        "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */", "sql.mysql"
    ) is None, "executable comment must not be silently tokenized away")
    return (
        f"{len(uncertain_variants)} executable/unclosed variants uncertain; "
        f"{len(verified_variants)} ordinary-comment/line-ending controls verified; "
        f"{len(mismatch_variants)} line-comment-injection variants rejected; lexical context isolated"
    )


@fi("FI-62", "B numeric literal precision/type contract")
def fi62():
    variants = [
        ("M-NUM-01-precision-up", "A",
         "SELECT id, amount * 2.0000000000000001 AS amount, dept FROM t",
         "numeric_literal_not_proven:2.0000000000000001"),
        ("M-NUM-02-precision-down", "A",
         "SELECT id, amount * 1.9999999999999999 AS amount, dept FROM t",
         "numeric_literal_not_proven:1.9999999999999999"),
        ("M-NUM-03-float-two", "A",
         "SELECT id, amount * 2.0 AS amount, dept FROM t",
         "numeric_literal_not_proven:2.0"),
        ("M-NUM-04-trailing-dot", "A",
         "SELECT id, amount * 2. AS amount, dept FROM t",
         "numeric_literal_not_proven:2."),
        ("M-NUM-05-exp-lower", "A",
         "SELECT id, amount * 2e0 AS amount, dept FROM t",
         "numeric_literal_not_proven"),
        ("M-NUM-06-exp-plus", "A",
         "SELECT id, amount * 2E+0 AS amount, dept FROM t",
         "numeric_literal_not_proven"),
        ("M-NUM-07-exp-negative", "A",
         "SELECT id, amount * 2e-1 AS amount, dept FROM t",
         "numeric_literal_not_proven"),
        ("M-NUM-08-twenty", "A",
         "SELECT id, amount * 20 AS amount, dept FROM t",
         "numeric_literal_not_proven:20"),
        ("M-NUM-09-point-two", "A",
         "SELECT id, amount * 0.2 AS amount, dept FROM t",
         "numeric_literal_not_proven:0.2"),
        ("M-NUM-10-very-long", "A",
         "SELECT id, amount * 2.000000000000000000000000000000001 AS amount, dept FROM t",
         "numeric_literal_not_proven"),
        ("M-NUM-11-leading-zero", "A",
         "SELECT id, amount * 02 AS amount, dept FROM t",
         "numeric_literal_not_proven:02"),
        ("M-NUM-12-leading-zeros", "A",
         "SELECT id, amount * 0002 AS amount, dept FROM t",
         "numeric_literal_not_proven:0002"),
        ("M-NUM-13-string", "A",
         "SELECT id, amount * '2' AS amount, dept FROM t",
         "probe_amount_string_literal_not_number"),
        ("M-NUM-14-suffix", "A",
         "SELECT id, amount * 2abc AS amount, dept FROM t",
         "numeric_literal_not_proven:2abc"),
        ("M-NUM-15-double-dot", "A",
         "SELECT id, amount * 2.0.0 AS amount, dept FROM t",
         "numeric_literal_not_proven:2.0.0"),
        ("M-NUM-16-swapped-order", "A",
         "SELECT id, 2.0 * amount AS amount, dept FROM t",
         "numeric_literal_not_proven:2.0"),
        ("M-NUM-17-wildcard-projection", "A",
         "SELECT *, amount * 1.9999999999999999 AS amount FROM t",
         "numeric_literal_not_proven:1.9999999999999999"),
        ("M-NUM-18-repaired-projection", "A",
         "SELECT id, amount * 2.0 AS amount, dept FROM t",
         "numeric_literal_not_proven:2.0"),
        ("M-NUM-19-qualified-swapped", "A",
         "SELECT a.id, 2.0 * a.amount AS amount, a.dept FROM t AS a",
         "numeric_literal_not_proven:2.0"),
        ("M-NUM-20-fullwidth-digit", "A",
         "SELECT id, amount * \uff12 AS amount, dept FROM t",
         "probe_amount_expression_not_double"),
        ("M-NUM-21-arabic-indic-digit", "A",
         "SELECT id, amount * \u0662 AS amount, dept FROM t",
         "probe_amount_expression_not_double"),
        ("M-NUM-22-double-dot-malformed", "A",
         "SELECT id, amount * 2..0 AS amount, dept FROM t",
         "numeric_literal_not_proven"),
    ]
    for label, probe, sql, needle in variants:
        res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
        check(res["status"] == "STRUCTURE_MISMATCH",
              f"[{label}] expected MISMATCH, got {res['status']}: {res['findings']}")
        check(any(needle in f for f in res["findings"]),
              f"[{label}] missing {needle!r}: {res['findings']}")
    legal = [
        "SELECT id, amount * 2 AS amount, dept FROM t",
        "SELECT id, 2 * amount AS amount, dept FROM t",
        "SELECT id, amount * (2) AS amount, dept FROM t",
        "SELECT id, (amount) * 2 AS amount, dept FROM t",
        "SELECT id, ((amount)) * ((2)) AS amount, dept FROM t",
        "SELECT *, amount * 2 AS amount FROM t",
        "SELECT a.id, 2 * a.amount AS amount, a.dept FROM t AS a",
    ]
    for sql in legal:
        res = T.verify_dialect_probe_shape(sql, "A", "sql.postgres")
        check(res["status"] == "STRUCTURE_VERIFIED",
              f"legal integer form rejected: {sql!r}: {res['findings']}")
    return (
        f"{len(variants)} non-integer/non-two literals rejected; "
        f"{len(legal)} exact integer-two forms accepted"
    )


@fi("FI-63", "C PostgreSQL quoted/unquoted identifier binding matrix")
def fi63():
    variants = [
        ("PG-BIND-01-quoted-A-unquoted-ref", "A",
         'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "A"',
         "probe_unbound_column_qualifier:A"),
        ("PG-BIND-02-quoted-A-lower-ref", "A",
         'SELECT a.id, a.amount * 2 AS amount, a.dept FROM t AS "A"',
         "probe_unbound_column_qualifier:a"),
        ("PG-BIND-03-unquoted-a-quoted-A-ref", "A",
         'SELECT "A".id, "A".amount * 2 AS amount, "A".dept FROM t AS a',
         "probe_unbound_column_qualifier:A"),
        ("PG-BIND-04-mixed-legal-illegal", "A",
         'SELECT "A".id, A.amount * 2 AS amount, "A".dept FROM t AS "A"',
         "probe_unbound_column_qualifier:A"),
        ("PG-BIND-05-wildcard-wrong-case", "A",
         'SELECT A.*, A.amount * 2 AS amount FROM t AS "A"',
         "probe_unbound_wildcard_qualifier:A"),
        ("PG-BIND-06-mixed-case-alias-unquoted", "A",
         'SELECT Ab.id, Ab.amount * 2 AS amount, Ab.dept FROM t AS "Ab"',
         "probe_unbound_column_qualifier:Ab"),
        ("PG-BIND-07-physical-column-quoted-upper", "A",
         'SELECT "A"."ID", "A".amount * 2 AS amount, "A".dept FROM t AS "A"',
         "probe_item0_not_id"),
        ("PG-BIND-08-quoted-table-wrong-case", "A",
         'SELECT id, amount * 2 AS amount, dept FROM "T"',
         "probe_source_relation_mismatch"),
        ("PG-BIND-09-B-unquoted-upper-alias", "B",
         "SELECT id AS x, amount AS X FROM t",
         "probe_item1_alias_mismatch"),
        ("PG-BIND-10-B-quoted-lower-alias", "B",
         'SELECT id AS x, amount AS "x" FROM t',
         "probe_item1_alias_mismatch"),
        ("PG-BIND-11-B-first-alias-upper", "B",
         'SELECT id AS "X", amount AS "X" FROM t',
         "probe_item0_alias_mismatch"),
        ("PG-BIND-12-B-qualifier-wrong-case", "B",
         'SELECT "A".id AS x, "A".amount AS "X" FROM t AS "a"',
         "probe_unbound_column_qualifier:A"),
        ("PG-BIND-13-backtick-unsupported", "A",
         "SELECT `t`.id, `t`.amount * 2 AS amount, `t`.dept FROM t",
         "unsupported_identifier_quote_style:backtick@sql.postgres"),
        ("PG-BIND-14-bracket-unsupported", "B",
         'SELECT [t].id AS x, [t].amount AS "X" FROM t',
         "unsupported_identifier_quote_style:bracket@sql.postgres"),
        ("PG-BIND-15-quoted-upper-output-alias", "A",
         'SELECT "t".id, "t".amount * 2 AS "AMOUNT", "t".dept FROM "t"',
         "probe_amount_alias_mismatch"),
        ("PG-BIND-16-quoted-physical-other", "B",
         'SELECT "t"."ID" AS x, "t".amount AS "X" FROM "t"',
         "probe_item0_source_mismatch"),
        ("PG-BIND-17-self-designed-mixed", "A",
         'SELECT "A".id, A.amount * 2 AS amount, "a".dept FROM t AS "A"',
         "probe_unbound_column_qualifier:A"),
    ]
    for label, probe, sql, needle in variants:
        res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
        check(res["status"] == "STRUCTURE_MISMATCH",
              f"[{label}] expected MISMATCH, got {res['status']}: {res['findings']}")
        check(any(needle in f for f in res["findings"]),
              f"[{label}] missing {needle!r}: {res['findings']}")
    return f"{len(variants)} PostgreSQL invalid binding/quote forms rejected"


@fi("FI-64", "D target propagation through run_dialects and local helpers")
def fi64():
    mysql_b_dq = 'SELECT id AS x, amount AS "X" FROM t'
    pg_backtick_a = "SELECT `t`.id, `t`.amount * 2 AS amount, `t`.dept FROM t"
    normal_a = "SELECT *, amount * 2 AS amount FROM t"
    normal_b = 'SELECT id AS x, amount AS "X" FROM t'

    # The compatibility entry (no target) accepts these, so a run_dialects
    # result that differs proves the concrete target reached verification.
    no_target_mysql = T.verify_dialect_probe_shape(mysql_b_dq, "B", None)
    check(no_target_mysql["status"] == "STRUCTURE_VERIFIED",
          f"no-target legacy comparison unexpectedly rejected: {no_target_mysql['findings']}")
    all_mysql = T.run_dialects(DialectStubCompiler(normal_a, mysql_b_dq))
    mysql_b = by_id(all_mysql, "DIALECT-sql.mysql-B")
    check(mysql_b.notes.get("structure_status") == "STRUCTURE_UNCERTAIN",
          f"run_dialects did not apply sql.mysql policy: "
          f"{mysql_b.notes.get('structure_status')} {mysql_b.notes.get('structure_findings')}")
    check(any("identifier_quote_style_uncertain:double_quote@sql.mysql" in f
              for f in mysql_b.notes.get("structure_findings", [])),
          f"missing mysql quote uncertainty: {mysql_b.notes.get('structure_findings')}")

    no_target_pg = T.verify_dialect_probe_shape(pg_backtick_a, "A", None)
    check(no_target_pg["status"] == "STRUCTURE_VERIFIED",
          f"no-target legacy backtick unexpectedly rejected: {no_target_pg['findings']}")
    all_pg = T.run_dialects(DialectStubCompiler(pg_backtick_a, normal_b))
    pg_a = by_id(all_pg, "DIALECT-sql.postgres-A")
    check(pg_a.notes.get("structure_status") == "STRUCTURE_MISMATCH",
          f"run_dialects did not apply sql.postgres policy: "
          f"{pg_a.notes.get('structure_status')} {pg_a.notes.get('structure_findings')}")
    check(any("unsupported_identifier_quote_style:backtick@sql.postgres" in f
              for f in pg_a.notes.get("structure_findings", [])),
          f"missing postgres quote finding: {pg_a.notes.get('structure_findings')}")

    local = probe_mismatch(
        "D-chain-local", "A", pg_backtick_a,
        "unsupported_identifier_quote_style:backtick@sql.postgres",
        target="sql.postgres",
    )
    direct = T.verify_dialect_probe_shape(pg_backtick_a, "A", "sql.postgres")
    check(local["status"] == direct["status"] == "STRUCTURE_MISMATCH"
          and local["findings"] == direct["findings"],
          "local helper and direct verifier disagree for same target")

    # Both policies stay isolated: postgres SQL is not judged by mysql rules.
    pg_normal = T.verify_dialect_probe_shape(normal_b, "B", "sql.postgres")
    check(pg_normal["status"] == "STRUCTURE_VERIFIED", f"postgres normal rejected: {pg_normal}")
    check(T.verify_dialect_probe_shape(normal_b, "B", "sql.mysql")["status"] == "STRUCTURE_UNCERTAIN",
          "mysql must treat double-quoted X as uncertain")
    return (
        "run_dialects passes concrete targets (mysql double-quote uncertainty, "
        "postgres backtick rejection); local helper matches direct verifier; "
        "no-target compatibility does not mask formal target loss"
    )


@fi("FI-65", "complete-801 negative lexical matrix N01..N12")
def fi65():
    cases = [
        ("N01", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*! WHERE 1=0 */",
         T.Status.OPEN_QUESTION, "executable_comment_unsupported"),
        ("N02", "sql.mysql", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /*!80000 LIMIT 1 */",
         T.Status.OPEN_QUESTION, "executable_comment_unsupported"),
        ("N03", "sql.mysql", "B",
         "SELECT id AS x, amount AS `X` FROM t /*!50000 LIMIT 1 */",
         T.Status.OPEN_QUESTION, "executable_comment_unsupported"),
        ("N04", "sql.postgres", "A",
         "SELECT id, amount * 2.0000000000000001 AS amount, dept FROM t",
         T.Status.SHAPE_MISMATCH, "numeric_literal_not_proven:2.0000000000000001"),
        ("N05", "sql.postgres", "A",
         "SELECT id, amount * 1.9999999999999999 AS amount, dept FROM t",
         T.Status.SHAPE_MISMATCH, "numeric_literal_not_proven:1.9999999999999999"),
        ("N06", "sql.postgres", "A",
         "SELECT id, amount * 2.0 AS amount, dept FROM t",
         T.Status.SHAPE_MISMATCH, "numeric_literal_not_proven:2.0"),
        ("N07", "sql.postgres", "A",
         "SELECT id, 2e0 * amount AS amount, dept FROM t",
         T.Status.SHAPE_MISMATCH, "numeric_literal_not_proven"),
        ("N08", "sql.postgres", "A",
         'SELECT A.id, A.amount * 2 AS amount, A.dept FROM t AS "A"',
         T.Status.SHAPE_MISMATCH, "probe_unbound_column_qualifier:A"),
        ("N09", "sql.postgres", "A",
         'SELECT A.*, A.amount * 2 AS amount FROM t AS "A"',
         T.Status.SHAPE_MISMATCH, "probe_unbound_wildcard_qualifier:A"),
        ("N10", "sql.postgres", "B",
         'SELECT "A".id AS x, "A".amount AS "X" FROM t AS "a"',
         T.Status.SHAPE_MISMATCH, "probe_unbound_column_qualifier:A"),
        ("N11", "sql.postgres", "B",
         "SELECT id AS x, amount AS X FROM t",
         T.Status.SHAPE_MISMATCH, "probe_item1_alias_mismatch"),
        ("N12", "sql.postgres", "A",
         'SELECT A.id, A.amount * 2.0 AS amount, A.dept FROM t AS "A"',
         T.Status.SHAPE_MISMATCH, "numeric_literal_not_proven:2.0"),
    ]
    for label, target, probe, sql, exp_status, needle in cases:
        cid = f"DIALECT-{target}-{probe}"
        ctrl = by_id(CTX.results, cid)
        check(ctrl.status is T.Status.MATCH, f"[{label}] control {cid} not MATCH: {ctrl.status}")
        check(ctrl.notes.get("structure_status") == "STRUCTURE_VERIFIED",
              f"[{label}] control {cid} structure={ctrl.notes.get('structure_status')}")
        if label == "N12":
            local = T.verify_dialect_probe_shape(sql, probe, target)
            check(any("probe_unbound_column_qualifier:A" in f for f in local["findings"]),
                  f"[{label}] combo missing unbound finding: {local['findings']}")
        detail = assert_full_negative_dialect(
            target, probe, sql, needle=needle, expected_status=exp_status
        )
        check("NEW_FAILURE" in detail, f"[{label}] {detail}")
    return (
        f"{len(cases)} independent complete-801 negative injections -> NEW_FAILURE; "
        "strict delta and 218 historical failures preserved"
    )


@fi("FI-66", "E PostgreSQL nested block comments and hidden trailing clauses")
def fi66():
    mismatch_variants = [
        ("F-N01-nested-hides-WHERE", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ WHERE 1=0",
         "sql_trailing_clause:WHERE"),
        ("F-N02-three-level-WHERE", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* a /* b /* c */ -- */ -- */ WHERE id > 0",
         "sql_trailing_clause:WHERE"),
        ("F-N03-nested-hides-LIMIT", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ LIMIT 1",
         "sql_trailing_clause:LIMIT"),
        ("F-N04-probe-B-nested-WHERE", "sql.postgres", "B",
         "SELECT id AS x, amount AS \"X\"\nFROM t /* a /* b */ -- */ WHERE 1=0",
         "WHERE"),
        ("F-N07-lf-multiline", "sql.postgres", "A",
         "SELECT id,\n  amount * 2 AS amount,\n  dept\nFROM t /* a\n/* b */\n-- */\nWHERE 1=0",
         "WHERE"),
        ("F-N07-crlf-multiline", "sql.postgres", "A",
         "SELECT id,\r\n  amount * 2 AS amount,\r\n  dept\r\nFROM t /* a\r\n/* b */\r\n-- */\r\nWHERE 1=0",
         "WHERE"),
        ("F-N08-four-level-then-ORDER", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* l1 /* l2 /* l3 /* l4 */ l3 */ l2 */ l1 */ ORDER BY id",
         "sql_trailing_clause:ORDER"),
    ]
    for label, target, probe, sql, needle in mismatch_variants:
        res = T.verify_dialect_probe_shape(sql, probe, target)
        check(res["status"] == "STRUCTURE_MISMATCH",
              f"[{label}] expected MISMATCH, got {res['status']}: {res['findings']}")
        check(any(needle in f for f in res["findings"]),
              f"[{label}] missing {needle!r}: {res['findings']}")

    unclosed_variants = [
        ("F-N05-inner-closed-outer-open", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b */"),
        ("F-N06-three-level-unclosed", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept\nFROM t /* a /* b /* c */ */"),
        ("F-N06-deep-unclosed", "sql.postgres", "B",
         "SELECT id AS x, amount AS \"X\" FROM t /* a /* b /* c */"),
    ]
    for label, target, probe, sql in unclosed_variants:
        res = T.verify_dialect_probe_shape(sql, probe, target)
        check(res["status"] == "STRUCTURE_UNCERTAIN",
              f"[{label}] expected UNCERTAIN, got {res['status']}: {res['findings']}")
        check(any("unterminated_block_comment" in f for f in res["findings"]),
              f"[{label}] missing unterminated_block_comment: {res['findings']}")

    # Other targets keep their Round 5 behavior: PostgreSQL nesting is not
    # generalized to all dialects (mysql still ends at the first "*/").
    mysql_same_sql = "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ */"
    mysql_res = T.verify_dialect_probe_shape(mysql_same_sql, "A", "sql.mysql")
    pg_res = T.verify_dialect_probe_shape(mysql_same_sql, "A", "sql.postgres")
    check(mysql_res["status"] == "STRUCTURE_MISMATCH"
          and pg_res["status"] == "STRUCTURE_VERIFIED",
          f"nested-comment rule leaked across targets: mysql={mysql_res} pg={pg_res}")

    full_cases = [
        ("N01", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ WHERE 1=0",
         T.Status.SHAPE_MISMATCH, "sql_trailing_clause:WHERE"),
        ("N02", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* a /* b /* c */ -- */ -- */ WHERE id > 0",
         T.Status.SHAPE_MISMATCH, "sql_trailing_clause:WHERE"),
        ("N03", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */ -- */ LIMIT 1",
         T.Status.SHAPE_MISMATCH, "sql_trailing_clause:LIMIT"),
        ("N04", "sql.postgres", "B",
         "SELECT id AS x, amount AS \"X\"\nFROM t /* a /* b */ -- */ WHERE 1=0",
         T.Status.SHAPE_MISMATCH, "sql_trailing_clause:WHERE"),
        ("N05", "sql.postgres", "A",
         "SELECT id, amount * 2 AS amount, dept FROM t /* outer /* inner */",
         T.Status.OPEN_QUESTION, "unterminated_block_comment"),
    ]
    for label, target, probe, sql, exp_status, needle in full_cases:
        cid = f"DIALECT-{target}-{probe}"
        ctrl = by_id(CTX.results, cid)
        check(ctrl.status is T.Status.MATCH, f"[{label}] control {cid} not MATCH: {ctrl.status}")
        check(ctrl.notes.get("structure_status") == "STRUCTURE_VERIFIED",
              f"[{label}] control {cid} structure={ctrl.notes.get('structure_status')}")
        detail = assert_full_negative_dialect(
            target, probe, sql, needle=needle, expected_status=exp_status
        )
        check("NEW_FAILURE" in detail, f"[{label}] {detail}")
    return (
        f"{len(mismatch_variants)} nested-comment trailing clauses rejected; "
        f"{len(unclosed_variants)} unclosed nested comments uncertain; "
        f"{len(full_cases)} complete-801 injections -> NEW_FAILURE"
    )


@fi("FI-67", "F PostgreSQL zero-length quoted identifiers")
def fi67():
    variants = [
        ("F-EMPTY-01-table-alias", "A",
         'SELECT id, amount * 2 AS amount, dept FROM t AS ""'),
        ("F-EMPTY-02-table-alias-B", "B",
         'SELECT id AS x, amount AS "X" FROM t AS ""'),
        ("F-EMPTY-03-qualifier", "A",
         'SELECT "".id AS x, "".amount AS "X" FROM t AS ""'),
        ("F-EMPTY-04-output-alias", "B",
         'SELECT id AS "", amount AS "X" FROM t'),
        ("F-EMPTY-05-column-item", "A",
         'SELECT "", amount * 2 AS amount, dept FROM t'),
        ("F-EMPTY-06-expression", "A",
         'SELECT id, "" * 2 AS amount, dept FROM t'),
        ("F-EMPTY-07-wildcard", "A",
         'SELECT "".*, amount * 2 AS amount FROM t'),
        ("F-EMPTY-08-relation-name", "A",
         'SELECT id, amount * 2 AS amount, dept FROM ""'),
        ("F-EMPTY-09-qualified-table", "B",
         'SELECT id AS x, amount AS "X" FROM "".""'),
    ]
    for label, probe, sql in variants:
        res = T.verify_dialect_probe_shape(sql, probe, "sql.postgres")
        check(res["status"] == "STRUCTURE_UNCERTAIN",
              f"[{label}] expected UNCERTAIN, got {res['status']}: {res['findings']}")
        check(any("zero_length_delimited_identifier" in f for f in res["findings"]),
              f"[{label}] missing zero_length_delimited_identifier: {res['findings']}")

    # Lexical provenance: the rejection is at token creation, not a later
    # binding/alias mismatch; string literals and non-empty identifiers stay.
    check(T._tokenize_sql('SELECT "" FROM t', "sql.postgres") is None,
          "postgres empty identifier must fail lexing")
    check(T._tokenize_sql('SELECT "" AS "" FROM ""', "sql.postgres") is None,
          "postgres empty identifier in any position must fail lexing")
    str_tokens = T._tokenize_sql("SELECT '' FROM t", "sql.postgres")
    check(str_tokens is not None and ("STRING", "''") in str_tokens,
          f"empty string literal mis-lexed: {str_tokens}")
    space_tokens = T._tokenize_sql('SELECT " " FROM t', "sql.postgres")
    check(space_tokens is not None and ("IDENT_DQ", " ") in space_tokens,
          f"single-space identifier mis-lexed: {space_tokens}")
    quote_tokens = T._tokenize_sql('SELECT """" FROM t', "sql.postgres")
    check(quote_tokens is not None and ("IDENT_DQ", '"') in quote_tokens,
          f"escaped-quote identifier mis-lexed: {quote_tokens}")
    sqlite_empty = T._tokenize_sql('SELECT "" FROM t', "sql.sqlite")
    check(sqlite_empty is not None and ("IDENT_DQ", "") in sqlite_empty,
          f"sqlite policy unexpectedly changed: {sqlite_empty}")

    full_cases = [
        ("N06", "sql.postgres", "A",
         'SELECT id, amount * 2 AS amount, dept FROM t AS ""'),
        ("N07", "sql.postgres", "B",
         'SELECT id AS x, amount AS "X" FROM t AS ""'),
        ("N08", "sql.postgres", "B",
         'SELECT id AS "", amount AS "X" FROM t'),
    ]
    for label, target, probe, sql in full_cases:
        cid = f"DIALECT-{target}-{probe}"
        ctrl = by_id(CTX.results, cid)
        check(ctrl.status is T.Status.MATCH, f"[{label}] control {cid} not MATCH: {ctrl.status}")
        check(ctrl.notes.get("structure_status") == "STRUCTURE_VERIFIED",
              f"[{label}] control {cid} structure={ctrl.notes.get('structure_status')}")
        detail = assert_full_negative_dialect(
            target, probe, sql,
            needle="zero_length_delimited_identifier",
            expected_status=T.Status.OPEN_QUESTION,
        )
        check("NEW_FAILURE" in detail, f"[{label}] {detail}")
    return (
        f"{len(variants)} PostgreSQL empty quoted identifier positions uncertain; "
        f"lexical token checks pass; {len(full_cases)} complete-801 injections -> NEW_FAILURE"
    )


def _configure_console_output() -> None:
    """Make console printing encoding-safe without changing the encoding.

    Non-UTF-8 Windows consoles (e.g. GBK) cannot encode every Unicode
    diagnostic from the preserved Unicode fixtures.  Switching both streams to
    backslashreplace keeps the real encoding and preserves diagnostic
    information instead of dropping or swallowing errors.
    """
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.reconfigure(errors="backslashreplace")
        except (AttributeError, ValueError):
            pass


def main(argv: list[str]) -> int:
    global CTX
    _configure_console_output()
    p = argparse.ArgumentParser(description="Batch 1A Round 2 end-to-end fault injection")
    p.add_argument("--bin", default=None, help="Path to built moonprql CLI binary")
    args = p.parse_args(argv)

    try:
        bin_path = T.resolve_bin(args.bin)
    except FileNotFoundError as exc:
        print(f"ENVIRONMENT ERROR: {exc}", file=sys.stderr)
        return 2
    baseline_sha_before = T.sha256_file(T.DEFAULT_BASELINE)
    inventory = T.static_inventory()
    obligations = T.static_obligations(inventory)
    baseline = T.load_baseline(T.DEFAULT_BASELINE)
    print("Running one real complete baseline execution to seed fault injection...", flush=True)
    compiler = T.Compiler(bin_path)
    results = T.collect_all_cases(
        compiler, None, None, "", False, tool_status="NOT_CONFIGURED"
    )
    CTX = Ctx(bin_path, compiler, inventory, obligations, baseline, results)
    sanity = eval_full(results)
    if sanity.exit_code != 0 or not sanity.baseline_diff["matched"]:
        print("SETUP ERROR: real baseline execution does not match frozen baseline", file=sys.stderr)
        for err in (sanity.baseline_diff or {}).get("drift_errors", [])[:10]:
            print(f"  {err}", file=sys.stderr)
        return 2
    print(f"Seed run: {len(results)} cases, baseline matched (exit {sanity.exit_code})")

    failures = 0
    for code, title, fn in TESTS:
        try:
            detail = fn()
        except Exception as exc:
            failures += 1
            print(f"FAIL {code}: {title} -> {type(exc).__name__}: {exc}")
        else:
            print(f"PASS {code}: {title} -> {detail}")

    baseline_sha_after = T.sha256_file(T.DEFAULT_BASELINE)
    if baseline_sha_after != baseline_sha_before:
        failures += 1
        print("FAIL BASELINE-INTEGRITY: frozen baseline file was modified during harness execution")
    else:
        print(f"PASS BASELINE-INTEGRITY: sha256={baseline_sha_before}")

    if failures:
        print(f"END-TO-END FAULT INJECTION FAILED: {failures} failure(s)")
        return 1
    print(f"END-TO-END FAULT INJECTION PASSED ({len(TESTS)} FI groups)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
