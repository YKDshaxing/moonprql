#!/usr/bin/env python3
"""Batch 1B Round 5B formal semantic acceptance suite.

Scope: RI-04 (function / logical re-alias), RI-05 (GROUP / WINDOW), RI-06 (LOOP
field certainty and qualifier boundaries), RI-07 (SET OPERATION and schema
relevance).

Design rules enforced here:
- All formal expectations are written independently from the project contracts
  (Prompt §§7-12, §14, §15, §16, §18), never copied from candidate observations.
- Independent reference SQL is handwritten SQL executed on a fresh SQLite
  database (never derived from candidate SQL). Both candidate SQLite output and
  reference SQLite output are checked against contract column lists, row values,
  NULLs and multiset multiplicity (Counter, never set()).
- ``judge_semantic(spec, obs)`` is a pure in-memory judge: normal acceptance and
  fault injection FI-5B-01..12 call the exact same function.
- Multi-entry checks use real CLI subcommands: compile --target sql.sqlite,
  resolve --json, lineage --json, lineage --detailed --json, all with
  --schema-json when schema is present and --error-format json.
- Recursive RQ self-reference (loop.self_ref used inside loop.step) is legal;
  structural checks reject dangling CIDs / table ids, never legal recursion.
"""

from __future__ import annotations

import copy
from collections import Counter
from dataclasses import dataclass, field
import hashlib
import json
import platform
from pathlib import Path
import sqlite3
import subprocess
import time
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parent.parent

SUITE_NAME = "batch1b-round5b"
VERIFIER_FILES = (
    "scripts/semantic_r5b_suite.py",
    "scripts/test_sqlite_schema_identity.py",
)

FROZEN_R5A_R2_REL = "_build/cli-batch1b-r5a-r2/moonprql.exe"
FROZEN_R5A_R2_SHA256 = "8e5efefa98450982f4a10baff5cd9b7d0542e8497e83b4e2bda5687c2838aa8d"
FROZEN_R5B_R1_REL = "_build/cli-batch1b-r5b/moonprql.exe"
FROZEN_R5B_R1_SHA256 = "ee8b2b8b1381f24129fe3e6cd94f92827e2a3c10656bb517e9327f33f4a2b293"
FROZEN_BASELINE_EVIDENCE_REL = "_build/batch1b-r5b-before.json"
ROUND1_SECTION_COUNTS = {
    "original_14": 14,
    "permanent_regressions": 56,
    "metamorphic": 14,
    "positive_controls": 3,
    "negative_injections": 12,
}

EXPECTED_SECTION_COUNTS = {
    **ROUND1_SECTION_COUNTS,
    "r2_regressions": 20,
    "r2_metamorphic": 8,
    "r2_injections": 8,
}

ORIG14_FORMAL_IDS = [f"R5B-ORIG-{i:02d}" for i in range(1, 15)]
PERMANENT_IDS = (
    [f"R5B-L{i:02d}" for i in range(1, 19)]
    + [f"R5B-F{i:02d}" for i in range(1, 13)]
    + [f"R5B-G{i:02d}" for i in range(1, 15)]
    + [f"R5B-S{i:02d}" for i in range(1, 13)]
)
MT_IDS = [f"R5B-MT-{i:02d}" for i in range(1, 15)]
POS_IDS = ["R5B-POS-01", "R5B-POS-02", "R5B-POS-03"]
FI_IDS = [f"R5B-FI-5B-{i:02d}" for i in range(1, 13)]
R2_REG_IDS = [f"R5B-R2-{i:02d}" for i in range(1, 21)]
R2_MT_IDS = [f"R5B-MT-R2-{i:02d}" for i in range(1, 9)]
R2_FI_IDS = [f"R5B-FI-R2-{i:02d}" for i in range(1, 9)]
R2_ALL_IDS = R2_REG_IDS + R2_MT_IDS + R2_FI_IDS
REQUIRED_CASE_IDS = (
    ORIG14_FORMAL_IDS + PERMANENT_IDS + MT_IDS + POS_IDS + FI_IDS
    + R2_REG_IDS + R2_MT_IDS + R2_FI_IDS
)


# ---------------------------------------------------------------------------
# DDL and schema fixtures
# ---------------------------------------------------------------------------

DDL_BASE = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);\n"
    "CREATE TABLE v (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO v VALUES (3, 30, 8), (4, 40, 7);\n"
    "CREATE TABLE w (id INTEGER, price INTEGER);\n"
    "INSERT INTO w VALUES (1, 500), (2, 600);\n"
)

DDL_DUP = DDL_BASE + "INSERT INTO t VALUES (3, 5, 7), (4, NULL, 7), (5, 11, 8);\n"

# Synchronized schema-less-amount variant of u: physical DDL and schema JSON
# both declare u(k, label), never declaring a column absent from the table.
DDL_U_NO_AMOUNT = DDL_BASE.replace(
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);",
    "CREATE TABLE u (k INTEGER, label INTEGER);\n"
    "INSERT INTO u VALUES (1, 500), (2, 600);",
)

DDL_NS = DDL_BASE + (
    "ATTACH DATABASE ':memory:' AS sales;\n"
    "ATTACH DATABASE ':memory:' AS archive;\n"
    "CREATE TABLE sales.t (id INTEGER, amount INTEGER);\n"
    "INSERT INTO sales.t VALUES (1, 100), (2, 50);\n"
    "CREATE TABLE archive.t (id INTEGER, amount INTEGER);\n"
    "INSERT INTO archive.t VALUES (1, 200), (3, 70);\n"
)

# Equal numeric values on both physical sources (MT-14: values alone cannot
# distinguish instances, lineage/RQ instance provenance must distinguish them).
DDL_EQUAL_VALUES = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 50, 7), (2, 50, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 50), (2, 50);\n"
    "CREATE TABLE v (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO v VALUES (3, 30, 8), (4, 40, 7);\n"
)

T_COLS3 = ["id", "amount", "dept"]
T_COLS2 = ["id", "amount"]
U_COLS = ["k", "amount"]
V_COLS = ["id", "amount", "dept"]
W_COLS = ["id", "price"]
U_NO_AMOUNT_COLS = ["k", "label"]


def schema_of(*entries: tuple[list[str], list[str]]) -> dict[str, Any]:
    return {
        "tables": [
            {"path": list(path), "columns": list(cols)}
            for path, cols in entries
        ]
    }


S0: None = None
S_T2 = schema_of((["t"], T_COLS2))
S_T3 = schema_of((["t"], T_COLS3))
S_U = schema_of((["u"], U_COLS))
S_V = schema_of((["v"], V_COLS))
S_T3_U = schema_of((["t"], T_COLS3), (["u"], U_COLS))
S_FULL = schema_of(
    (["t"], T_COLS3), (["u"], U_COLS), (["v"], V_COLS), (["w"], W_COLS)
)
S_T3_V = schema_of((["t"], T_COLS3), (["v"], V_COLS))
S_TU_V = schema_of(
    (["t"], T_COLS3), (["u"], U_COLS), (["v"], V_COLS)
)
S_T3_UNOAMT = schema_of((["t"], T_COLS3), (["u"], U_NO_AMOUNT_COLS))
S_TU_UK_ONLY = schema_of((["t"], T_COLS3), (["u"], ["k"]))

DDL_U_K_ONLY = DDL_BASE.replace(
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);",
    "CREATE TABLE u (k INTEGER);\n"
    "INSERT INTO u VALUES (1), (2);",
)
assert "CREATE TABLE u (k INTEGER);" in DDL_U_K_ONLY

DDL_ORDERS = (
    "CREATE TABLE orders (order_key INTEGER, price INTEGER);\n"
    "INSERT INTO orders VALUES (1, 9), (2, 2);\n"
    "CREATE TABLE items (item_key INTEGER, price INTEGER);\n"
    "INSERT INTO items VALUES (1, 90), (2, 20);\n"
)
DDL_ORDERS_NO_PRICE = (
    "CREATE TABLE orders (order_key INTEGER, price INTEGER);\n"
    "INSERT INTO orders VALUES (1, 9), (2, 2);\n"
    "CREATE TABLE items (item_key INTEGER);\n"
    "INSERT INTO items VALUES (1), (2);\n"
)
S_ORDERS = schema_of((["orders"], ["order_key", "price"]))
S_ORDERS_V = schema_of(
    (["orders"], ["order_key", "price"]), (["v"], ["id", "amount", "dept"])
)
S_ORDERS_FULL = schema_of(
    (["orders"], ["order_key", "price"]), (["items"], ["item_key", "price"])
)
S_ORDERS_NO_PRICE = schema_of(
    (["orders"], ["order_key", "price"]), (["items"], ["item_key"])
)
S_SALES_T = schema_of((["sales", "t"], T_COLS2))
S_ARCHIVE_T = schema_of((["archive", "t"], T_COLS2))
S_SALES_AND_ARCHIVE_T = schema_of(
    (["sales", "t"], T_COLS2), (["archive", "t"], T_COLS2)
)


def sha256_file(path: Path | str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def verifier_sha_map() -> dict[str, str]:
    return {
        rel: sha256_file(REPO_ROOT / rel)
        for rel in VERIFIER_FILES
        if (REPO_ROOT / rel).is_file()
    }


# ---------------------------------------------------------------------------
# Result record
# ---------------------------------------------------------------------------


@dataclass
class R5BResult:
    case_id: str
    section: str
    ri_group: str
    passed: bool
    detail: str
    checks: dict[str, bool] = field(default_factory=dict)
    contract: dict[str, Any] = field(default_factory=dict)
    meta: dict[str, Any] = field(default_factory=dict)
    outcome: str | None = None

    def to_json(self) -> dict[str, Any]:
        outcome = self.outcome or ("pass" if self.passed else "fail")
        return {
            "case_id": self.case_id,
            "section": self.section,
            "ri_group": self.ri_group,
            "passed": bool(self.passed),
            "status": outcome,
            "outcome": outcome,
            "detail": self.detail,
            "checks": self.checks,
            "contract": self.contract,
            "meta": self.meta,
        }


def _r_field(r: Any, name: str, default: Any = None) -> Any:
    if isinstance(r, dict):
        return r.get(name, default)
    return getattr(r, name, default)


# ---------------------------------------------------------------------------
# Real CLI / SQLite observation layer
# ---------------------------------------------------------------------------


def run_cli(
    bin_path: str,
    args: list[str],
    source: str,
    timeout: float = 30.0,
) -> dict[str, Any]:
    cmd = [str(bin_path), *args, "--error-format", "json"]
    try:
        proc = subprocess.run(
            cmd,
            input=source,
            encoding="utf-8",
            capture_output=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return {
            "rc": -999,
            "stdout": "",
            "stderr": "",
            "code": "harness_timeout",
            "message": f"CLI timed out after {timeout}s: {args}",
            "timeout": True,
        }
    except OSError as exc:
        return {
            "rc": -998,
            "stdout": "",
            "stderr": str(exc),
            "code": "harness_oserror",
            "message": str(exc),
            "timeout": False,
        }
    so = proc.stdout
    se = proc.stderr
    code = None
    msg = None
    json_line_ok = False
    for line in se.splitlines():
        s = line.strip()
        if s.startswith("{"):
            try:
                obj = json.loads(s)
            except json.JSONDecodeError:
                continue
            if isinstance(obj, dict) and "code" in obj:
                code = obj["code"]
                msg = obj.get("message")
                json_line_ok = True
                break
    return {
        "rc": proc.returncode,
        "stdout": so.strip(),
        "stderr": se[:600],
        "code": code,
        "message": msg,
        "json_diagnostic": json_line_ok,
        "timeout": False,
    }


def exec_sqlite(sql: str, ddl: str, timeout_ms: int = 5000) -> dict[str, Any]:
    con = sqlite3.connect(":memory:")
    steps = [0]
    t0 = time.monotonic()

    def handler() -> int:
        steps[0] += 1
        if steps[0] > 4000:
            return 1
        if (time.monotonic() - t0) * 1000.0 > timeout_ms:
            return 1
        return 0

    con.set_progress_handler(handler, 5000)
    try:
        con.executescript(ddl)
        cur = con.execute(sql)
        cols = [d[0] for d in (cur.description or [])]
        rows = [list(r) for r in cur.fetchall()]
        return {"ok": True, "cols": cols, "rows": rows, "steps": steps[0]}
    except Exception as exc:
        return {"ok": False, "error": str(exc), "steps": steps[0]}
    finally:
        con.close()


def _parse_json_field(res: dict[str, Any]) -> tuple[Any | None, str | None]:
    if res["rc"] != 0:
        return None, res.get("code")
    try:
        return json.loads(res["stdout"]), None
    except json.JSONDecodeError as exc:
        return None, f"json_decode_error:{exc}"


def schema_args(schema: dict[str, Any] | None) -> list[str]:
    if schema is None:
        return []
    return ["--schema-json", json.dumps(schema, ensure_ascii=False, separators=(",", ":"))]


def collect_observation(
    bin_path: str,
    source: str,
    schema: dict[str, Any] | None,
    ddl: str,
    reference_sql: str | None = None,
    run_aux: bool = True,
) -> dict[str, Any]:
    sargs = schema_args(schema)
    comp = run_cli(
        bin_path,
        ["compile", "--target", "sql.sqlite", "--no-signature", *sargs],
        source,
    )
    obs: dict[str, Any] = {
        "compile_rc": comp["rc"],
        "sql": comp["stdout"] if comp["rc"] == 0 and comp["stdout"] else None,
        "diagnostic_code": comp["code"],
        "diagnostic_message": comp["message"],
        "diagnostic_json_ok": bool(comp.get("json_diagnostic")),
        "compile_stderr": comp["stderr"] if comp["rc"] != 0 else "",
        "compile_timeout": bool(comp.get("timeout")),
        "sqlite": None,
        "reference": None,
    }
    if comp["rc"] == 0 and obs["sql"]:
        obs["sqlite"] = exec_sqlite(obs["sql"], ddl)
    if reference_sql is not None:
        obs["reference_sql"] = reference_sql
        obs["reference"] = exec_sqlite(reference_sql, ddl)

    if run_aux:
        r_res = run_cli(bin_path, ["resolve", "--json", *sargs], source)
        rq, rq_err = _parse_json_field(r_res)
        obs["resolve_rc"] = r_res["rc"]
        obs["rq"] = rq
        obs["rq_error_code"] = rq_err if r_res["rc"] != 0 else (
            rq_err if rq_err else None
        )
        obs["rq_timeout"] = bool(r_res.get("timeout"))

        l_res = run_cli(bin_path, ["lineage", "--json", *sargs], source)
        lin, lin_err = _parse_json_field(l_res)
        obs["lineage_rc"] = l_res["rc"]
        obs["lineage"] = lin
        obs["lineage_error_code"] = lin_err if l_res["rc"] != 0 else (
            lin_err if lin_err else None
        )
        obs["lineage_timeout"] = bool(l_res.get("timeout"))

        d_res = run_cli(
            bin_path, ["lineage", "--detailed", "--json", *sargs], source
        )
        dlin, dlin_err = _parse_json_field(d_res)
        obs["detailed_rc"] = d_res["rc"]
        obs["detailed"] = dlin
        obs["detailed_error_code"] = (
            dlin_err if d_res["rc"] != 0 else (dlin_err if dlin_err else None)
        )
        obs["detailed_timeout"] = bool(d_res.get("timeout"))
    return obs


# ---------------------------------------------------------------------------
# Local RQ and lineage structural checks (LOOP / SETOP / GROUP adapter subset)
# ---------------------------------------------------------------------------


def _walk_dicts(node: Any):
    if isinstance(node, dict):
        yield node
        for v in node.values():
            yield from _walk_dicts(v)
    elif isinstance(node, list):
        for item in node:
            yield from _walk_dicts(item)


def _is_compute_def(d: dict[str, Any]) -> bool:
    return (
        isinstance(d.get("id"), int)
        and "expr" in d
        and "name" in d
        and isinstance(d.get("name"), str)
    )


def _collect_defined_cids(rq: dict[str, Any]) -> set[int]:
    cids: set[int] = set()
    root_cols = rq.get("columns")
    if isinstance(root_cols, list):
        for c in root_cols:
            if isinstance(c, dict) and isinstance(c.get("id"), int):
                cids.add(c["id"])
    for d in _walk_dicts(rq):
        cid = d.get("cid")
        if isinstance(cid, int):
            cids.add(cid)
        if _is_compute_def(d):
            cids.add(d["id"])
        if (
            d.get("kind") == "loop_col"
            and isinstance(d.get("initial"), int)
            and isinstance(d.get("step"), int)
        ):
            cids.add(d["initial"])
            cids.add(d["step"])
    return cids


def check_rq_structure(rq: Any, expected_columns: list[str] | None) -> tuple[bool, str]:
    """Check output slot count/names, CID closure and legal loop self-reference."""
    if not isinstance(rq, dict) or rq.get("kind") != "query":
        return False, f"RQ kind is not query: {type(rq).__name__}"
    rel = rq.get("relation")
    if not isinstance(rel, dict) or not isinstance(rel.get("columns"), list):
        return False, "RQ missing relation.columns list"
    rel_cols = rel["columns"]
    if expected_columns is not None:
        if len(rel_cols) != len(expected_columns):
            return False, (
                f"RQ output slot count {len(rel_cols)} != expected {len(expected_columns)}"
            )
        if all(isinstance(c, dict) and c.get("kind") == "single" for c in rel_cols):
            names = [c.get("name") for c in rel_cols]
            if names != list(expected_columns):
                return False, f"RQ output names {names} != expected {list(expected_columns)}"

    tables = rq.get("tables")
    if not isinstance(tables, list) or not tables:
        return False, "RQ tables list missing/empty"
    table_def_ids = {t.get("id") for t in tables if isinstance(t, dict)}

    # Collect physical table instance ids (from/self_ref/join table objects) too,
    # because origin.table_id refers to relation table definition ids.
    instance_ids: set[int] = set()
    sources: set[int] = set()
    for d in _walk_dicts(rq):
        if isinstance(d.get("columns"), list) and isinstance(d.get("source"), int):
            if isinstance(d.get("id"), int):
                instance_ids.add(d["id"])
            sources.add(d["source"])

    for tid in sources:
        if tid not in table_def_ids:
            return False, f"dangling table source id {tid} not in RQ tables"

    # Every column_ref must reference a defined CID (no dangling CIDs).
    defined_cids = _collect_defined_cids(rq)
    for d in _walk_dicts(rq):
        if d.get("kind") == "column_ref":
            cid = d.get("id")
            if cid not in defined_cids:
                return False, f"dangling column_ref cid {cid} (not in {len(defined_cids)} defined CIDs)"

    # Root output column origins must point at known table definitions/instances.
    for c in rq.get("columns") or []:
        if not isinstance(c, dict):
            continue
        origin = c.get("origin")
        if isinstance(origin, dict) and origin.get("kind") in ("table_column", "table_wildcard"):
            tid = origin.get("table_id")
            if tid not in table_def_ids and tid not in instance_ids:
                return False, f"output column {c.get('name')} origin.table_id {tid} unknown"

    # Loop self-reference: legal by language design; verify self_ref arity matches
    # initial and self_ref instance is actually used in step (never flag as cycle).
    loop_count = 0
    for t in tables:
        if not isinstance(t, dict):
            continue
        relation = t.get("relation")
        if isinstance(relation, dict) and relation.get("kind") == "loop":
            loop_count += 1
            init = relation.get("initial") or {}
            sref = relation.get("self_ref") or {}
            ic = init.get("columns")
            sc = sref.get("columns")
            if not isinstance(ic, list) or not isinstance(sc, list) or len(ic) != len(sc):
                return False, "loop self_ref column arity differs from initial"
            step = relation.get("step")
            if not isinstance(step, list) or not step:
                return False, "loop step empty/missing"
            sref_id = sref.get("id")
            sref_source = sref.get("source")
            used_self = False
            for d in _walk_dicts(step):
                if d.get("id") == sref_id and isinstance(d.get("columns"), list):
                    used_self = True
                if isinstance(d.get("source"), int) and d.get("source") == sref_source:
                    used_self = True
            if not used_self and not _step_has_explicit_from(step):
                return False, "loop self_ref not referenced in step and no explicit step FROM"

    return True, f"rq_ok(loops={loop_count}, defined_cids={len(defined_cids)})"


def _step_has_explicit_from(step: list[Any]) -> bool:
    for tr in step:
        if isinstance(tr, dict) and tr.get("kind") == "from":
            return True
    return False


def check_lineage_structure(
    lineage: Any,
    detailed: Any,
    expected_columns: list[str] | None,
    expected_sources: list[dict[str, Any]] | None = None,
) -> tuple[bool, bool, str]:
    """Returns (lineage_ok, detailed_ok, detail)."""
    lin_ok = (
        isinstance(lineage, dict)
        and lineage.get("kind") == "query_lineage"
        and isinstance(lineage.get("columns"), list)
        and len(lineage["columns"]) > 0
    )
    reason = "ok"
    if not lin_ok:
        return False, False, "lineage root/columns invalid"
    if expected_columns is not None and len(lineage["columns"]) != len(expected_columns):
        return False, False, (
            f"lineage column count {len(lineage['columns'])} != expected {len(expected_columns)}"
        )
    lin_inner_pre = (
        detailed.get("lineage")
        if isinstance(detailed, dict) and isinstance(detailed.get("lineage"), dict)
        else None
    )
    if expected_sources:
        for label, col_list in (("lineage", lineage["columns"]), ("detailed", (lin_inner_pre or {}).get("columns", []))):
            if label == "detailed" and not col_list:
                continue
            cols_by_index = {c.get("index"): c for c in col_list}
            for req in expected_sources:
                idx = req["index"]
                col = cols_by_index.get(idx)
                if col is None:
                    return False, False, f"{label} missing output column index {idx}"
                sources = col.get("sources") or []
                direct = [
                    s for s in sources
                    if s.get("role") == "direct" or s.get("kind") == "extern_table"
                ]
                if not direct:
                    return False, False, f"{label} column {idx} has no direct sources"
                if req.get("role_only_direct") and not any(
                    s.get("role") == "direct" for s in direct
                ):
                    return False, False, f"{label} column {idx} lacks direct-role source"
                allowed_paths = req.get("table_paths")
                if allowed_paths is not None:
                    for s in sources:
                        if s.get("is_wildcard"):
                            continue
                        tp = s.get("table_path")
                        if tp not in allowed_paths:
                            return False, False, (
                                f"{label} col {idx} source table_path {tp} not in allowed {allowed_paths}"
                            )
                allowed_aliases = req.get("table_aliases")
                if allowed_aliases is not None:
                    for s in sources:
                        if s.get("is_wildcard"):
                            continue
                        if s.get("table_alias") not in allowed_aliases:
                            return False, False, (
                                f"{label} col {idx} source table_alias {s.get('table_alias')} "
                                f"not in allowed {allowed_aliases}"
                            )

    lin_inner = detailed.get("lineage") if isinstance(detailed, dict) else None
    det_ok = (
        isinstance(detailed, dict)
        and detailed.get("kind") == "detailed_lineage"
        and isinstance(lin_inner, dict)
        and isinstance(lin_inner.get("columns"), list)
        and len(lin_inner["columns"]) == len(lineage["columns"])
        and isinstance(lin_inner.get("nodes"), list)
        and len(lin_inner["nodes"]) > 0
        and isinstance(lin_inner.get("edges"), list)
    )
    if det_ok:
        node_ids = {n.get("id") for n in lin_inner["nodes"]}
        for e in lin_inner["edges"]:
            if (
                not isinstance(e, dict)
                or e.get("from_node") not in node_ids
                or e.get("to_node") not in node_ids
            ):
                det_ok = False
                reason = "detailed lineage edge references missing node id"
                break
    if not det_ok and reason == "ok":
        reason = "detailed lineage root/columns/nodes invalid"
    return True, det_ok, reason


# ---------------------------------------------------------------------------
# Pure semantic judge (shared by normal acceptance and fault injections)
# ---------------------------------------------------------------------------


def _rows_match(got_rows: list[list[Any]], exp_rows: list[list[Any]], ordered: bool) -> bool:
    if ordered:
        return got_rows == exp_rows
    return Counter(tuple(r) for r in got_rows) == Counter(tuple(r) for r in exp_rows)


def _loop_rq_flags(rq: Any) -> dict[str, Any] | None:
    """Extract structural openness evidence of the first `loop` relation in RQ.

    `initial_has_wildcard`: whether loop `initial` TableRef still contains an open
    `Wildcard` column (true OPEN initial).
    `loop_decl_all_single`: whether declared loop relation `columns` are all
    named `single` slots (for open-initial loops, these come from the closed step
    frame; for closed-initial loops, they come from initial).
    """
    if not isinstance(rq, dict):
        return None
    for t in rq.get("tables") or []:
        if not isinstance(t, dict):
            continue
        rel = t.get("relation") or {}
        if rel.get("kind") != "loop":
            continue
        init_cols = (rel.get("initial") or {}).get("columns") or []
        init_wc = any(
            isinstance(c, dict)
            and ((c.get("column") or {}).get("kind") == "wildcard")
            for c in init_cols
        )
        loop_cols = rel.get("columns") or []
        decl_all_single = bool(loop_cols) and all(
            isinstance(c, dict) and c.get("kind") == "single" for c in loop_cols
        )
        return {
            "loop_found": True,
            "initial_has_wildcard": init_wc,
            "loop_decl_all_single": decl_all_single,
        }
    return {"loop_found": False}


def _check_loop_flags(exp: dict[str, Any], obs: dict[str, Any]) -> tuple[bool, str]:
    want = exp.get("expected_rq_loop_flags")
    if not want:
        return True, "no_loop_flags_contract"
    got = _loop_rq_flags(obs.get("rq"))
    if got is None or not got.get("loop_found"):
        return False, f"loop RQ missing (got={got})"
    for k, v in want.items():
        if got.get(k) != v:
            return False, f"loop flag {k}={got.get(k)} != expected {v}"
    return True, f"loop_flags_ok({got})"


def _judge_single(
    exp: dict[str, Any],
    obs: dict[str, Any] | None,
) -> tuple[bool, str, dict[str, bool]]:
    if obs is None:
        return False, "observation missing", {"observed": False}
    expected_status = exp["expected_status"]
    expected_diag = exp.get("expected_diagnostic")
    exp_cols = exp.get("expected_columns")
    exp_rows = exp.get("expected_rows")
    ordered = bool(exp.get("ordered", False))

    if expected_status == "stage_boundary":
        # Semantic layer must succeed and match structural loop flags; SQL layer
        # explicitly rejects with the adjudicated stage diagnostic (never a
        # crash/timeout, never masquerading as the target ambiguity code).
        resolve_ok = (
            obs.get("resolve_rc") == 0
            and obs.get("lineage_rc") == 0
            and obs.get("detailed_rc") == 0
        )
        # Note: OPEN initial with narrower closed projection in step legitimately
        # differs in self_ref expanded arity vs serialized initial arity, and main's
        # expected_columns must not leak into boundary variants; check structural
        # well-formedness + explicit RQ loop flags instead.
        rq_obj = obs.get("rq") if isinstance(obs.get("rq"), dict) else {}
        loop_rels = [
            (t.get("relation") or {})
            for t in (rq_obj.get("tables") or [])
            if isinstance(t, dict) and (t.get("relation") or {}).get("kind") == "loop"
        ]
        rq_ok = bool(loop_rels) and all(
            isinstance(rel.get("columns"), list) and len(rel["columns"]) > 0
            and isinstance(rel.get("self_ref"), dict)
            and bool(rel["self_ref"].get("id"))
            and isinstance(rel.get("step"), list) and len(rel["step"]) > 0
            for rel in loop_rels
        )
        flags_ok, flags_reason = _check_loop_flags(exp, obs)
        comp_boundary = (
            obs.get("compile_rc", 0) != 0
            and obs.get("diagnostic_code") == expected_diag
            and expected_diag not in ("ambiguous_column", "syntax_error")
            and bool(obs.get("diagnostic_json_ok"))
            and not obs.get("compile_timeout")
        )
        ok = bool(resolve_ok and rq_ok and flags_ok and comp_boundary)
        return ok, (
            f"stage_boundary(expected={expected_diag}, compile_rc={obs.get('compile_rc')}, "
            f"code={obs.get('diagnostic_code')}, resolve_rc={obs.get('resolve_rc')}, "
            f"{flags_reason}, {exp.get('boundary_note', '')})"
        ), {"stage_boundary": ok, "diagnostic": bool(comp_boundary)}

    if expected_status == "error":
        aux_codes = {
            "resolve": obs.get("rq_error_code") if obs.get("resolve_rc") else obs.get("rq_error_code"),
            "lineage": obs.get("lineage_error_code"),
            "detailed": obs.get("detailed_error_code"),
        }
        compile_bad = (
            obs.get("compile_rc", 0) != 0
            and obs.get("diagnostic_code") == expected_diag
            and bool(obs.get("diagnostic_json_ok"))
            and obs.get("diagnostic_code") != "syntax_error"
        )
        aux_bad = (
            obs.get("resolve_rc", 0) != 0
            and obs.get("rq_error_code") == expected_diag
            and obs.get("lineage_rc", 0) != 0
            and obs.get("lineage_error_code") == expected_diag
            and obs.get("detailed_rc", 0) != 0
            and obs.get("detailed_error_code") == expected_diag
        )
        timeout_any = any(
            obs.get(k)
            for k in ("compile_timeout", "rq_timeout", "lineage_timeout", "detailed_timeout")
        )
        ok = bool(compile_bad and aux_bad and not timeout_any)
        reason = (
            f"diag_ok(expected={expected_diag}, compile={obs.get('diagnostic_code')}, "
            f"aux={aux_codes}, rc={obs.get('compile_rc')}, timeout={timeout_any})"
        )
        return ok, reason, {"diagnostic": ok}

    # expected_status == "ok"
    compile_ok = (
        obs.get("compile_rc") == 0
        and isinstance(obs.get("sql"), str)
        and len(obs["sql"].strip()) > 0
        and obs.get("diagnostic_code") is None
        and not obs.get("compile_timeout")
    )
    sq = obs.get("sqlite")
    sqlite_exec_ok = isinstance(sq, dict) and bool(sq.get("ok"))
    values_ok = False
    sqlite_reason = "sqlite execution failed or missing"
    if sqlite_exec_ok:
        cols_ok = (exp_cols is None) or (list(sq["cols"]) == list(exp_cols))
        rows_ok = (exp_rows is None) or _rows_match(sq["rows"], exp_rows, ordered)
        values_ok = bool(cols_ok and rows_ok)
        sqlite_reason = (
            f"cols_ok={cols_ok} rows_ok={rows_ok} "
            f"got_cols={sq['cols']} got_rows={sq['rows'][:8]} (n={len(sq['rows'])})"
        )
    sqlite_ok = bool(sqlite_exec_ok and values_ok)

    ref_ok = True
    ref_detail = "no_reference_sql"
    if exp.get("reference_sql") is not None:
        ref = obs.get("reference")
        ref_ok = False
        if isinstance(ref, dict) and ref.get("ok") and sqlite_exec_ok:
            ref_cols_ok = (exp_cols is None) or list(ref["cols"]) == list(exp_cols)
            ref_rows_ok = (exp_rows is None) or _rows_match(ref["rows"], exp_rows, ordered)
            cand_matches_ref_cols = (exp_cols is not None) or sq["cols"] == ref["cols"]
            cand_matches_ref_rows = (exp_rows is not None) and _rows_match(
                sq["rows"], ref["rows"], ordered
            )
            # Require candidate and reference to agree on column names and row
            # bags whenever contract gives them (and also direct equality when
            # explicit expected_columns/rows are omitted).
            ref_cols_match = (sq["cols"] == ref["cols"])
            ref_rows_match = _rows_match(sq["rows"], ref["rows"], ordered)
            ref_ok = bool(
                ref_cols_ok
                and ref_rows_ok
                and ref_cols_match
                and ref_rows_match
                and (exp_cols is None or cand_matches_ref_cols)
                and (exp_rows is None or cand_matches_ref_rows)
            )
        ref_detail = f"ref_ok={ref_ok} ref={ref}"

    rq_ok = False
    rq_detail = "rq missing or rc != 0"
    if obs.get("resolve_rc") == 0:
        rq_ok, rq_detail = check_rq_structure(obs.get("rq"), exp_cols)

    lin_ok, det_ok, lin_detail = check_lineage_structure(
        obs.get("lineage"),
        obs.get("detailed"),
        exp_cols,
        exp.get("expected_sources"),
    )
    lin_rc_ok = obs.get("lineage_rc") == 0 and obs.get("detailed_rc") == 0
    flags_ok, flags_reason = _check_loop_flags(exp, obs)

    checks = {
        "compile": bool(compile_ok),
        "sqlite": bool(sqlite_ok),
        "reference": bool(ref_ok),
        "rq": bool(rq_ok and obs.get("resolve_rc") == 0),
        "lineage": bool(lin_ok and lin_rc_ok and obs.get("lineage_rc") == 0),
        "detailed_lineage": bool(det_ok and lin_rc_ok),
    }
    if exp.get("expected_rq_loop_flags"):
        checks["loop_rq_flags"] = bool(flags_ok)
    all_ok = all(checks.values())
    detail = (
        f"{sqlite_reason}; {ref_detail}; {rq_detail}; {lin_detail}; {flags_reason} "
        f"(rq_rc={obs.get('resolve_rc')}, lin_rc={obs.get('lineage_rc')}, det_rc={obs.get('detailed_rc')})"
    )
    return all_ok, detail, checks


def _merge_checks(a: dict[str, bool], b: dict[str, bool]) -> dict[str, bool]:
    out = dict(a)
    for k, v in b.items():
        out[k] = out.get(k, True) and bool(v)
    return out


def judge_semantic(
    spec: dict[str, Any], obs: dict[str, Any] | None
) -> tuple[bool, str, dict[str, bool]]:
    """Pure judge shared by acceptance and all FI cases."""
    if obs is None:
        return False, "observation is None", {}
    kind = spec.get("kind", "standard")
    if kind == "mixed_open_setop":
        # Semantic layer must accept and expose a well-formed RQ relation;
        # SQL backend may either emit valid executable SQL or explicitly
        # refuse mixed OPEN/CLOSED setops with `unsupported_feature`.
        # Never accept silent wrong SQL or semantic undefined/ambiguous errors.
        return _judge_mixed_open_setop(spec, obs)

    ok_main, reason_main, checks_main = _judge_single(spec, obs)
    reasons = [f"main[{reason_main}]"]
    checks = dict(checks_main)
    v_obs = obs.get("variant_obs") or []
    variants = spec.get("variants") or []
    if len(v_obs) != len(variants):
        return False, f"variant_obs count {len(v_obs)} != variants {len(variants)}", {"variants_complete": False}
    v_all_ok = True
    for i, v_spec in enumerate(variants):
        merged_exp = dict(spec)
        merged_exp.update(v_spec)
        if (
            "expected_status" not in v_spec
            and v_spec.get("expected_diagnostic") is not None
        ):
            merged_exp["expected_status"] = "error"
            merged_exp["expected_diagnostic"] = v_spec["expected_diagnostic"]
        merged_exp["reference_sql"] = v_spec.get("reference_sql")
        merged_exp["expected_sources"] = v_spec.get("expected_sources")
        merged_exp["expected_rq_loop_flags"] = v_spec.get("expected_rq_loop_flags")
        merged_exp["boundary_note"] = v_spec.get("boundary_note", "")
        if merged_exp.get("expected_status") == "error":
            merged_exp["reference_sql"] = None
        v_ok, v_reason, v_checks = _judge_single(merged_exp, v_obs[i])
        v_all_ok = v_all_ok and v_ok
        checks = _merge_checks(checks, v_checks)
        reasons.append(f"var{i}[{v_reason}]")
    checks["variants"] = v_all_ok
    return bool(ok_main and v_all_ok), "; ".join(reasons), checks


def evaluate_historical_wrong_success(
    obs: dict[str, Any] | None,
    spec: dict[str, Any],
    *,
    expected_sha256: str | None,
    actual_sha256: str | None,
) -> dict[str, Any]:
    """Validate a real historical wrong-success observation before injection.

    Status vocabulary: valid / unavailable / harness_error / fail.
    UNAVAILABLE and HARNESS_ERROR must never be counted as an injected wrong
    observation being rejected. Only status == "valid" proves that the
    historical binary executed normally and actually produced a wrong-success
    output that violates the current independent semantic expectation.
    """
    if actual_sha256 is None:
        return {
            "ok": False,
            "status": "unavailable",
            "reason": "historical CLI missing (file not present); unavailable is never counted as pass",
        }
    if not expected_sha256:
        return {
            "ok": False,
            "status": "harness_error",
            "reason": "declared historical SHA256 is missing",
        }
    if actual_sha256 != expected_sha256:
        return {
            "ok": False,
            "status": "harness_error",
            "reason": (
                f"historical CLI sha256 mismatch: expected {expected_sha256}, "
                f"got {actual_sha256}; refusing to execute unverified binary"
            ),
        }
    if not isinstance(obs, dict):
        return {
            "ok": False,
            "status": "harness_error",
            "reason": "historical CLI did not produce an observation",
        }
    if (
        obs.get("compile_timeout")
        or obs.get("compile_rc") == -999
        or obs.get("diagnostic_code") == "harness_timeout"
    ):
        return {
            "ok": False,
            "status": "harness_error",
            "reason": "historical CLI launch timed out",
        }
    if (
        obs.get("compile_rc") == -998
        or obs.get("diagnostic_code") == "harness_oserror"
    ):
        return {
            "ok": False,
            "status": "harness_error",
            "reason": f"historical CLI failed to start: {str(obs.get('compile_stderr'))[:200]}",
        }
    if obs.get("compile_rc") != 0:
        ok_j, reason_j, _ = judge_semantic(spec, obs)
        if ok_j:
            return {
                "ok": False,
                "status": "fail",
                "reason": (
                    "historical candidate already returns the correct diagnosis; "
                    "it no longer matches the historical wrong-success definition"
                ),
            }
        return {
            "ok": False,
            "status": "fail",
            "reason": (
                "historical candidate did not reproduce wrong success: "
                f"compile_rc={obs.get('compile_rc')}, code={obs.get('diagnostic_code')}, {str(reason_j)[:200]}"
            ),
        }
    sql = obs.get("sql")
    if not isinstance(sql, str) or not sql.strip():
        return {
            "ok": False,
            "status": "harness_error",
            "reason": "historical compile emitted empty SQL output",
        }
    sq = obs.get("sqlite")
    if not isinstance(sq, dict):
        return {
            "ok": False,
            "status": "harness_error",
            "reason": "historical SQL was not executed against SQLite",
        }
    if not sq.get("ok"):
        return {
            "ok": False,
            "status": "harness_error",
            "reason": f"historical SQLite execution failed: {sq.get('error')}",
        }
    if not sq.get("rows"):
        return {
            "ok": False,
            "status": "fail",
            "reason": "historical wrong success produced no result rows",
        }
    ok_j, reason_j, _ = judge_semantic(spec, obs)
    if ok_j:
        return {
            "ok": False,
            "status": "fail",
            "reason": (
                "historical observation satisfies the current semantic expectation "
                f"instead of violating it: {str(reason_j)[:200]}"
            ),
        }
    return {
        "ok": True,
        "status": "valid",
        "reason": (
            "valid historical wrong-success observation: compile_rc=0, sql non-empty, "
            f"sqlite ok, rows={sq.get('rows')}, violates current expectation"
        ),
    }


def _historical_final_outcome(
    precheck: dict[str, Any], record: dict[str, Any]
) -> tuple[str, bool]:
    """Return (outcome, passed): outcome is pass/fail/unavailable/harness_error."""
    status = precheck.get("status")
    if status == "unavailable":
        return "unavailable", False
    if status == "harness_error":
        return "harness_error", False
    if status != "valid":
        return "fail", False
    if record.get("passed"):
        return "pass", True
    return "fail", False


def _judge_mixed_open_setop(
    spec: dict[str, Any], obs: dict[str, Any]
) -> tuple[bool, str, dict[str, bool]]:
    resolve_ok = (
        obs.get("resolve_rc") == 0
        and obs.get("lineage_rc") == 0
        and obs.get("detailed_rc") == 0
    )
    rq_ok, rq_reason = check_rq_structure(
        obs.get("rq"), spec.get("expected_columns") or ["amount"]
    )
    compile_rc = obs.get("compile_rc")
    if compile_rc == 0:
        exp = dict(spec)
        exp["expected_status"] = "ok"
        ok_c, reason_c, checks_c = _judge_single(exp, obs)
        return bool(ok_c and resolve_ok and rq_ok), f"setop compiled: {reason_c}", {
            **checks_c,
            "rq": bool(rq_ok and resolve_ok),
        }
    boundary_ok = compile_rc != 0 and obs.get("diagnostic_code") == "unsupported_feature"
    return (
        bool(boundary_ok and resolve_ok and rq_ok),
        f"mixed OPEN/CLOSED setop SQL capability boundary: compile_code={obs.get('diagnostic_code')}, "
        f"resolve_rc={obs.get('resolve_rc')}, rq={rq_reason}",
        {
            "compile_boundary_explicit": boundary_ok,
            "semantic_resolve": resolve_ok,
            "rq": bool(rq_ok and resolve_ok),
        },
    )


# ---------------------------------------------------------------------------
# Case builders
# ---------------------------------------------------------------------------

WRAP_STAR = (
    "let wrap = rel -> (\n"
    "  from x = rel\n"
    "  select {x.*}\n"
    ")\n\n"
)

CONTRACT_ZH = {
    "RI-04": "关系函数 re-alias 保持真实槽位、值来源与确定性；不复活排除字段、不导入调用方旧限定符",
    "RI-05": "GROUP 非聚合恢复直接分组键且不复活排除字段；AGGREGATE 仅保留分组键限定权、聚合输出非限定访问；WINDOW 保留行级结构",
    "RI-06": "LOOP 建立新关系边界：旧 t 限定符退出；字段确定性跨边界保守传播；新 OPEN wildcard 不被旧字段无依据遮蔽",
    "RI-07": "SET OPERATION 建立新关系输出：旧左右限定符退出、位置映射值与重复次数保留、可经新别名重绑定；无关 schema 不干扰语义",
}


def _sem_spec(
    case_id: str,
    ri_group: str,
    source: str,
    schema: dict[str, Any] | None,
    expected_status: str,
    *,
    ddl: str = DDL_BASE,
    expected_diagnostic: str | None = None,
    expected_columns: list[str] | None = None,
    expected_rows: list[list[Any]] | None = None,
    reference_sql: str | None = None,
    ordered: bool = False,
    expected_sources: list[dict[str, Any]] | None = None,
    variants: list[dict[str, Any]] | None = None,
    kind: str = "standard",
    section: str = "permanent_regressions",
    sub_label: str = "",
    contract_text: str | None = None,
    expected_rq_loop_flags: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return {
        "case_id": case_id,
        "section": section,
        "ri_group": ri_group,
        "source": source,
        "schema": schema,
        "ddl": ddl,
        "expected_status": expected_status,
        "expected_diagnostic": expected_diagnostic,
        "expected_columns": expected_columns,
        "expected_rows": expected_rows,
        "reference_sql": reference_sql,
        "ordered": ordered,
        "expected_sources": expected_sources,
        "variants": variants or [],
        "kind": kind,
        "sub_label": sub_label,
        "contract_text": contract_text or CONTRACT_ZH.get(ri_group, "5B 正式关系边界契约"),
        "expected_rq_loop_flags": expected_rq_loop_flags,
    }


def build_original_14_specs() -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Load original PRQL/schema inputs from _r5b_queries(), attach independent contracts."""
    import semantic_r5a_r2_suite as r2

    raw = r2._r5b_queries()
    baseline_evidence: dict[str, Any] = {}
    ev_path = REPO_ROOT / FROZEN_BASELINE_EVIDENCE_REL
    if ev_path.is_file():
        ev = json.loads(ev_path.read_text(encoding="utf-8"))
        summary = ev.get("historical_5b_characterization_summary") or {}
        baseline_evidence = {
            "bin_sha256": ev.get("bin_sha256"),
            "status_by_name": summary.get("queries") or {},
            "probes": {
                p["probe_id"]: p
                for p in (ev.get("probes") or [])
                if isinstance(p, dict) and str(p.get("probe_id", "")).startswith("ORIG14-")
            },
        }

    # Formal expectations explicitly adjudicated by Round 5B Prompt §§9-12.
    contracts: list[dict[str, Any]] = [
        dict(
            expected_status="ok",
            expected_columns=["id", "amount"],
            expected_rows=[[1, 9], [2, 2]],
            reference_sql="SELECT id, amount FROM t",
            contract="F01 基础函数重绑定 select {x.id, x.amount}",
        ),
        dict(
            expected_status="ok",
            expected_columns=["id", "amount", "dept", "extra"],
            expected_rows=[[1, 18, 7, 14], [2, 4, 8, 7]],
            reference_sql="SELECT id, amount * 2 AS amount, dept, amount + 5 AS extra FROM t",
            contract="F02 derive 阶段入口语义：同阶段 extra 使用阶段输入 amount，经 x.* 重绑定导出",
        ),
        dict(
            expected_status="ok",
            expected_columns=["id", "amount", "extra"],
            expected_rows=[[1, 18, 14], [2, 4, 7]],
            reference_sql="SELECT id, amount * 2 AS amount, amount + 5 AS extra FROM t",
            contract="F03 同阶段多表达式后显式限定重绑定 x.id, x.amount, x.extra",
        ),
        dict(
            expected_status="ok",
            expected_columns=["id", "amount", "dept"],
            expected_rows=[[1, 9, 7], [2, 2, 8]],
            reference_sql="SELECT id, amount, dept FROM t",
            contract="GROUP 非聚合子阶段排除 dept 后，父级恢复分组键且不丢失子阶段输出",
        ),
        dict(
            expected_status="ok",
            expected_columns=["dept", "total"],
            expected_rows=[[7, 9], [8, 2]],
            reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
            contract="GROUP AGGREGATE 输出 dept 与非限定聚合名 total",
        ),
        dict(
            # §11.2 explicit ruling: only dept may be returned by t.*.
            expected_status="ok",
            expected_columns=["dept"],
            expected_rows=[[7], [8]],
            reference_sql="SELECT dept FROM t GROUP BY dept",
            contract="§11.2 裁决：聚合后 select {t.*} 只允许返回直接分组键 dept（值为 7, 8），不恢复行级 amount/id/total",
        ),
        dict(
            # §7.1 / §9: RI-06 original counterexample must be ambiguous.
            expected_status="error",
            expected_diagnostic="ambiguous_column",
            contract="§7.1/§9.3：t-only schema 下 LOOP 输出 JOIN OPEN u 后非限定 amount 必须报 ambiguous_column",
        ),
        dict(
            # §9.1 explicit ruling: t.* exits after LOOP.
            expected_status="error",
            expected_diagnostic="undefined_ident",
            contract="§9.1 裁决：LOOP 输出为新关系边界，select {t.*} 报 undefined_ident",
        ),
        dict(
            # §12.1 explicit ruling: setop old qualifiers exit.
            expected_status="error",
            expected_diagnostic="undefined_ident",
            contract="§12.1 裁决：SET OPERATION 输出后 select {t.id, t.amount} 报 undefined_ident",
        ),
        dict(
            expected_status="ok",
            expected_columns=["id", "amount"],
            expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
            reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t",
            contract="SET OPERATION append 保留位置映射值与 multiplicity（UNION ALL，4 行）",
        ),
        dict(
            expected_status="error",
            expected_diagnostic="ambiguous_column",
            contract="完整 t、u schema 下 LOOP 后 JOIN 非限定 amount 同样 ambiguous_column（控制对照）",
        ),
        dict(
            expected_status="error",
            expected_diagnostic="ambiguous_column",
            contract="无 LOOP 对照：t-only schema 下 t JOIN OPEN u 非限定 amount 报 ambiguous_column",
        ),
        dict(
            # §9.3 explicit ruling: old t qualifier exits, t.amount undefined.
            expected_status="error",
            expected_diagnostic="undefined_ident",
            contract="§9.3 裁决：LOOP 后 t.amount 报 undefined_ident（旧 t 限定实例已退出）",
        ),
        dict(
            # §9.3 explicit ruling: u.amount succeeds and yields 90, 20.
            expected_status="ok",
            expected_columns=["amount"],
            expected_rows=[[90], [20]],
            reference_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k",
            expected_sources=[{"index": 0, "table_paths": [["u"]], "role_only_direct": True}],
            contract="§9.3 裁决：LOOP 后 u.amount 成功返回 90, 20，限定访问与非限定歧义区分",
        ),
    ]
    specs: list[dict[str, Any]] = []
    for idx, (q, c_raw) in enumerate(zip(raw, contracts), 1):
        c = dict(c_raw)
        cid = f"R5B-ORIG-{idx:02d}"
        schema = json.loads(q["schema"]) if q.get("schema") else None
        exp_status = c.pop("expected_status")
        contract_zh = c.pop("contract")
        spec = _sem_spec(
            cid,
            _ri_for_orig(idx),
            q["source"],
            schema,
            exp_status,
            section="original_14",
            **c,
        )
        spec["contract_text"] = contract_zh
        spec["orig_case_id"] = f"R5A2-5B-CHAR-{idx:02d}"
        spec["orig_query_name"] = q["name"]
        specs.append(spec)
    baseline_evidence["ri_for_idx"] = {s["case_id"]: s["ri_group"] for s in specs}
    return specs, baseline_evidence


def _ri_for_orig(idx: int) -> str:
    if idx in (1, 2, 3):
        return "RI-04"
    if idx in (4, 5, 6):
        return "RI-05"
    if idx in (7, 8, 11, 12, 13, 14):
        return "RI-06"
    return "RI-07"


def _ok_obs_meta(obs: dict[str, Any]) -> dict[str, Any]:
    sq = obs.get("sqlite") if isinstance(obs.get("sqlite"), dict) else None
    return {
        "compile_rc": obs.get("compile_rc"),
        "diagnostic_code": obs.get("diagnostic_code"),
        "cols": (sq or {}).get("cols"),
        "rows": (sq or {}).get("rows"),
        "sqlite_ok": (sq or {}).get("ok"),
    }


def run_semantic_spec(bin_path: str, spec: dict[str, Any]) -> R5BResult:
    obs = collect_observation(
        bin_path,
        spec["source"],
        spec["schema"],
        spec["ddl"],
        spec.get("reference_sql"),
        run_aux=True,
    )
    v_obs: list[dict[str, Any]] = []
    for v in spec.get("variants") or []:
        v_src = v.get("source", spec["source"])
        v_sch = v.get("schema", spec["schema"])
        v_ddl = v.get("ddl", spec["ddl"])
        v_ref = v.get("reference_sql", spec.get("reference_sql") if v.get("inherit_reference") else None)
        # Only inherit reference_sql when source is unchanged and reference is
        # not overridden with explicit different expected rows.
        if v_ref is not None and v.get("source", spec["source"]) != spec["source"] and "reference_sql" not in v:
            v_ref = None
        v_o = collect_observation(bin_path, v_src, v_sch, v_ddl, v_ref, run_aux=True)
        v_obs.append(v_o)
    obs["variant_obs"] = v_obs

    ok, reason, checks = judge_semantic(spec, obs)
    meta: dict[str, Any] = {
        "main_observation": _ok_obs_meta(obs),
        "variant_count": len(v_obs),
        "variant_observations": [_ok_obs_meta(vo) for vo in v_obs],
        "sub_label": spec.get("sub_label", ""),
    }
    for k in (
        "orig_case_id",
        "orig_query_name",
        "orig_historical_status",
        "contract_zh",
        "mt_id",
        "input_families",
        "characterization_status",
        "branch_evidence_note",
    ):
        if k in spec:
            meta[k] = spec[k]
    meta["loop_rq_flags_main"] = _loop_rq_flags(obs.get("rq"))
    meta["loop_rq_flags_variants"] = [_loop_rq_flags(vo.get("rq")) for vo in v_obs]
    all_obs = [obs] + v_obs
    meta["execution_stats"] = {
        "prql_relation_variants": len(all_obs),
        "sqlite_executions_attempted": sum(
            1 for o in all_obs if isinstance(o.get("sqlite"), dict)
        ),
        "sqlite_executions_succeeded": sum(
            1 for o in all_obs
            if isinstance(o.get("sqlite"), dict) and o["sqlite"].get("ok")
        ),
        "diagnostic_checks_passed": sum(
            1 for o in all_obs if o.get("diagnostic_code") is not None
        ),
    }
    return R5BResult(
        case_id=spec["case_id"],
        section=spec["section"],
        ri_group=spec["ri_group"],
        passed=bool(ok),
        detail=reason,
        checks=checks,
        contract={
            "expected_status": spec.get("expected_status"),
            "expected_diagnostic": spec.get("expected_diagnostic"),
            "expected_columns": spec.get("expected_columns"),
            "expected_rows": spec.get("expected_rows"),
            "reference_sql": spec.get("reference_sql"),
            "contract_zh": spec.get("contract_text", ""),
            "variant_contracts": [
                {
                    k: v[k]
                    for k in (
                        "expected_status", "expected_diagnostic",
                        "expected_columns", "expected_rows", "contract_note",
                    )
                    if k in v
                }
                for v in (spec.get("variants") or [])
            ],
        },
        meta=meta,
    )


def _err_variants(
    source: str,
    diag: str,
    *schemas: dict[str, Any] | None,
    ddl: str = DDL_BASE,
    note: str = "",
) -> list[dict[str, Any]]:
    out = []
    for s in schemas:
        out.append({
            "source": source,
            "schema": s,
            "ddl": ddl,
            "expected_status": "error",
            "expected_diagnostic": diag,
            "contract_note": note,
        })
    return out


def build_permanent_specs() -> list[dict[str, Any]]:
    specs: list[dict[str, Any]] = []
    L = lambda n: f"R5B-L{n:02d}"
    F = lambda n: f"R5B-F{n:02d}"
    G = lambda n: f"R5B-G{n:02d}"
    S = lambda n: f"R5B-S{n:02d}"

    loop_join_amt = "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n"

    # ---------------- L01-L18 (RI-06) ----------------
    specs.append(_sem_spec(
        L(1), "RI-06",
        "from t\nloop (filter false)\nselect {id, amount}\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t",
        sub_label="L01 完整 schema identity loop",
        variants=[{
            "source": "from t\nloop (filter false)\n",
            "schema": S_T3,
            "expected_status": "ok",
            "expected_columns": ["id", "amount", "dept"],
            "expected_rows": [[1, 9, 7], [2, 2, 8]],
            "reference_sql": "SELECT id, amount, dept FROM t",
            "contract_note": "无 select 的 identity loop 完整列透传",
        }],
    ))
    specs.append(_sem_spec(
        L(2), "RI-06", loop_join_amt, S_T3, "error",
        expected_diagnostic="ambiguous_column",
        sub_label="L02 t-only 3列 schema loop 后 JOIN OPEN u 非限定 amount 歧义",
        variants=_err_variants(
            loop_join_amt, "ambiguous_column", S_T2, S0, S_V,
            note="原始 t(id,amount) schema / 无 schema / 无关 v schema 对照下均歧义",
        ),
    ))
    specs.append(_sem_spec(
        L(3), "RI-06",
        "from t\njoin u (t.id == u.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="L03 t-only schema 无 LOOP 对照",
    ))
    specs.append(_sem_spec(
        L(4), "RI-06", loop_join_amt, S_FULL, "error",
        expected_diagnostic="ambiguous_column",
        sub_label="L04 完整 t、u schema LOOP 后同样歧义",
        variants=_err_variants(loop_join_amt, "ambiguous_column", S_T3_U),
    ))
    specs.append(_sem_spec(
        L(5), "RI-06",
        "from t\nloop (filter false)\nselect {t.*}\n",
        S_FULL, "error", expected_diagnostic="undefined_ident",
        sub_label="L05 旧限定符 t.* 退出",
    ))
    specs.append(_sem_spec(
        L(6), "RI-06",
        "from t\nloop (filter false)\nselect {t.amount}\n",
        S_FULL, "error", expected_diagnostic="undefined_ident",
        sub_label="L06 旧限定符 t.amount 退出",
        variants=_err_variants(
            "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {t.amount}\n",
            "undefined_ident", S_T3, S_FULL,
        ),
    ))
    specs.append(_sem_spec(
        L(7), "RI-06",
        "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {u.amount}\n",
        S_T3, "ok",
        expected_columns=["amount"], expected_rows=[[90], [20]],
        reference_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k",
        expected_sources=[{"index": 0, "table_paths": [["u"]], "role_only_direct": True}],
        sub_label="L07 新 JOIN 限定符 u.amount 正确且来源属于 u",
        variants=[{
            "source": "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {u.amount}\n",
            "schema": S_FULL,
            "expected_status": "ok",
            "expected_columns": ["amount"],
            "expected_rows": [[90], [20]],
            "reference_sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
        }],
    ))
    let_loop = "let q = (\n  from t\n  loop (filter false)\n)\n\n"
    specs.append(_sem_spec(
        L(8), "RI-06",
        let_loop + "from x = q\njoin u (x.id == u.k)\nselect {l = x.amount, r = u.amount}\n",
        S_FULL, "ok",
        expected_columns=["l", "r"], expected_rows=[[9, 90], [2, 20]],
        reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        expected_sources=[
            {"index": 0, "table_paths": [["t"]], "role_only_direct": True},
            {"index": 1, "table_paths": [["u"]], "role_only_direct": True},
        ],
        sub_label="L08 LOOP 输出通过 LET 重新绑定为 x（完整与 t-only schema）",
        variants=[
            {
                "source": let_loop + "from x = q\njoin u (x.id == u.k)\nselect {l = x.amount, r = u.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["l", "r"],
                "expected_rows": [[9, 90], [2, 20]],
                "reference_sql": "SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
            },
            {
                "source": let_loop + "from x = q\njoin u (x.id == u.k)\nselect {amount}\n",
                "schema": S_T3,
                "expected_status": "error",
                "expected_diagnostic": "ambiguous_column",
                "contract_note": "重新绑定为 x 后非限定 amount 对 OPEN u 仍歧义（对应 L08b）",
            },
        ],
    ))
    specs.append(_sem_spec(
        L(9), "RI-06",
        "from t\nselect {id, amount}\nloop (filter false)\njoin u (this.id == u.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="L09 LOOP 前存在显式 SELECT（非裸 From 分支确定性保留）",
        variants=[
            {
                "source": "from t\nselect {id, amount}\nloop (filter false)\nselect {id, amount}\n",
                "schema": S_FULL,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 9], [2, 2]],
                "reference_sql": "SELECT id, amount FROM t",
            },
            {
                "source": "from t\nselect {id, amount}\nloop (filter false)\njoin u (this.id == that.k)\nselect {u.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["amount"],
                "expected_rows": [[90], [20]],
                "reference_sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
            },
        ],
    ))
    specs.append(_sem_spec(
        L(10), "RI-06",
        "from t\nderive {amount = amount * 2}\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="L10 LOOP 前 derive 覆盖后确定性仍保留",
        variants=[{
            "source": "from t\nderive {amount = amount * 2}\nloop (filter false)\nselect {id, amount}\n",
            "schema": S_FULL,
            "expected_status": "ok",
            "expected_columns": ["id", "amount"],
            "expected_rows": [[1, 18], [2, 4]],
            "reference_sql": "SELECT id, amount * 2 AS amount FROM t",
        }],
    ))
    specs.append(_sem_spec(
        L(11), "RI-06",
        "from t\nderive {x = amount * 3}\nselect {id = id, y = x + 1}\nloop (filter false)\njoin u (this.id == u.k)\nselect {y, u.amount}\n",
        S_FULL, "ok",
        expected_columns=["y", "amount"], expected_rows=[[28, 90], [7, 20]],
        reference_sql="SELECT t.amount * 3 + 1 AS y, u.amount FROM t JOIN u ON t.id = u.k",
        sub_label="L11 LOOP 前计算字段和重命名",
        variants=[
            {
                "source": "from t\nderive {x = amount * 3}\nselect {id = id, y = x + 1}\nloop (filter false)\njoin u (this.id == u.k)\nselect {y, u.amount}\n",
                "schema": S_T3,
                "expected_status": "error",
                "expected_diagnostic": "ambiguous_column",
                "contract_note": "OPEN u 未证明不含 y 时保守报 ambiguous_column",
            },
            {
                "source": "from t\nderive {x = amount * 3}\nselect {id = id, y = x + 1}\nloop (filter false)\nselect {y}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["y"],
                "expected_rows": [[28], [7]],
                "reference_sql": "SELECT amount * 3 + 1 AS y FROM t",
            },
        ],
    ))
    specs.append(_sem_spec(
        L(12), "RI-06",
        WRAP_STAR + "from t\nloop (filter false)\nwrap\njoin u (this.id == u.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="L12 LOOP 后再次进入函数再 JOIN OPEN u",
        variants=[
            {
                "source": WRAP_STAR + "from t\nloop (filter false)\nwrap\njoin u (this.id == u.k)\nselect {u.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["amount"],
                "expected_rows": [[90], [20]],
                "reference_sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
            },
            {
                "source": WRAP_STAR + "from t\nloop (filter false)\nwrap\nselect {id, amount}\n",
                "schema": S_FULL,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 9], [2, 2]],
                "reference_sql": "SELECT id, amount FROM t",
            },
        ],
    ))
    specs.append(_sem_spec(
        L(13), "RI-06",
        "from t\nloop (filter false)\njoin u (this.id == u.k)\njoin v (this.id + 2 == v.id)\nselect {ua = u.amount, va = v.amount}\n",
        S_FULL, "ok",
        expected_columns=["ua", "va"], expected_rows=[[90, 30], [20, 40]],
        reference_sql="SELECT u.amount AS ua, v.amount AS va FROM t JOIN u ON t.id = u.k JOIN v ON t.id + 2 = v.id",
        sub_label="L13 LOOP 后再次 JOIN 两个不同关系",
        variants=[
            {
                "source": "from t\nloop (filter false)\njoin u (this.id == u.k)\njoin v (this.id + 2 == v.id)\nselect {amount}\n",
                "schema": S_T3,
                "expected_status": "error",
                "expected_diagnostic": "ambiguous_column",
            },
            {
                "source": "from t\nloop (filter false)\njoin u (this.id == u.k)\njoin v (this.id + 2 == v.id)\nselect {u.amount, v.amount}\n",
                "schema": S_T3_U,
                "expected_status": "ok",
                "expected_columns": ["amount", "amount"],
                "expected_rows": [[90, 30], [20, 40]],
                "reference_sql": "SELECT u.amount, v.amount FROM t JOIN u ON t.id = u.k JOIN v ON t.id + 2 = v.id",
            },
        ],
    ))
    specs.append(_sem_spec(
        L(14), "RI-06", loop_join_amt, S_V, "error",
        expected_diagnostic="ambiguous_column",
        sub_label="L14 无关 schema 对照（仅 v 与 S0 无 schema 一致歧义）",
        variants=_err_variants(loop_join_amt, "ambiguous_column", S0),
    ))
    specs.append(_sem_spec(
        L(15), "RI-06",
        "from u\nloop (filter false)\nselect {amount}\n",
        S0, "ok",
        expected_columns=["amount"], expected_rows=[[90], [20]],
        reference_sql="SELECT amount FROM u",
        sub_label="L15 开放与关闭分支的真实组合（main: S0 无 u schema，真实 OPEN initial / OPEN step）",
        expected_rq_loop_flags={"initial_has_wildcard": True, "loop_decl_all_single": False},
        contract_text="L15 主例：schema=S0（None）未提供 u 字段，u 为真实 OPEN；initial 与 step（filter false）均为 OPEN（Frame 含 All，RQ initial/loop 含 wildcard）；后续 L15 var0 由 S_U 提供 u 闭 schema，属 CLOSED 而非 OPEN（NB02 已修正文字）",
        variants=[
            {
                "source": "from u\nloop (filter false)\njoin v (this.k == v.id)\nselect {amount}\n",
                "schema": S_U,
                "expected_status": "error",
                "expected_diagnostic": "ambiguous_column",
                "contract_note": "NB02 修正：本变体 schema=S_U 明确给出 u(k, amount)，故 u 为 CLOSED initial、filter false 为 CLOSED step、LOOP 输出 CLOSED；只有后接的 v 不在 S_U 中才是 OPEN v。LOOP 输出 CLOSED amount 与 OPEN v 冲突报 ambiguous_column（不再误写为初始 OPEN u）",
            },
            {
                "source": "from t\nloop (filter false | select {id, amount, dept})\nselect {id, amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 9], [2, 2]],
                "reference_sql": "SELECT id, amount FROM t",
                "contract_note": "initial CLOSED（t 由 S_T3 闭 schema）/ step CLOSED（显式 3 列 select {id, amount, dept}）分支",
                "expected_rq_loop_flags": {"initial_has_wildcard": False, "loop_decl_all_single": True},
            },
            {
                "source": "from t\nloop (filter false | select {this.*})\nselect {id, amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 9], [2, 2]],
                "reference_sql": "SELECT id, amount FROM t",
                "contract_note": "NB02 修正：step 中 select {this.*} 的 this 指向 CLOSED self_ref（S_T3 已知 id, amount, dept），通配符在语义层被完全展开为 3 个 Single 列，step frame 实为 CLOSED（白盒 WB-5B-R2-12 is_closed()==True 佐证），并非 OPEN step",
                "expected_rq_loop_flags": {"initial_has_wildcard": False, "loop_decl_all_single": True},
            },
            {
                "source": "from u\nloop (filter false | select {k, amount})\nselect {k, amount}\n",
                "schema": S_U,
                "expected_status": "ok",
                "expected_columns": ["k", "amount"],
                "expected_rows": [[1, 90], [2, 20]],
                "reference_sql": "SELECT k, amount FROM u",
                "contract_note": "initial CLOSED（u 由 S_U 闭 schema）/ step CLOSED（select {k, amount} 闭投影）分支",
                "expected_rq_loop_flags": {"initial_has_wildcard": False, "loop_decl_all_single": True},
            },
        ],
    ))
    nonempty_src = (
        "from [{n = 1}]\nloop (\n  filter n < 10\n  select {n = n + 1}\n)\n"
        "filter n >= 5\nselect {n}\n"
    )
    nonempty_ref = (
        "WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 10) "
        "SELECT n FROM r WHERE n >= 5"
    )
    nonempty_phys_src = (
        "from t\nselect {id, n = 1}\nloop (\n  filter n < 3\n  select {id, n = n + 1}\n)\n"
        "select {id, n}\n"
    )
    nonempty_phys_ref = (
        "WITH RECURSIVE r(id, n) AS (SELECT id, 1 FROM t UNION ALL SELECT id, n + 1 FROM r WHERE n < 3) "
        "SELECT id, n FROM r"
    )
    specs.append(_sem_spec(
        L(16), "RI-06", nonempty_src, S0, "ok",
        expected_columns=["n"],
        expected_rows=[[5], [6], [7], [8], [9], [10]],
        reference_sql=nonempty_ref,
        sub_label="L16 真实执行非空递归 step 的有限循环（内联与物理表）",
        variants=[{
            "source": nonempty_phys_src,
            "schema": S_T3,
            "ddl": DDL_BASE,
            "expected_status": "ok",
            "expected_columns": ["id", "n"],
            "expected_rows": [[1, 1], [2, 1], [1, 2], [2, 2], [1, 3], [2, 3]],
            "reference_sql": nonempty_phys_ref,
        }],
    ))
    specs.append(_sem_spec(
        L(17), "RI-06",
        "from [{n = 1}]\nloop (filter false | select {n = n + 1, m = n * 2})\nselect {n}\n",
        S0, "error", expected_diagnostic="invalid_transform",
        sub_label="L17 非法递归列数不一致诊断保持",
        variants=_err_variants(
            "from t\nloop (filter false | select {id, amount})\n",
            "invalid_transform", S_T3,
        ),
    ))
    specs.append(_sem_spec(
        L(18), "RI-06",
        "from a = t\njoin b = t (a.id == b.id)\nselect {id = a.id, a_amount = a.amount, b_amount = b.amount}\nloop (filter false)\njoin u (this.id == u.k)\nselect {b_amount, u.amount}\n",
        S_FULL, "ok",
        expected_columns=["b_amount", "amount"], expected_rows=[[9, 90], [2, 20]],
        reference_sql="SELECT a.amount AS b_amount, u.amount FROM t a JOIN u ON a.id = u.k",
        sub_label="L18 同物理表不同实例经 LOOP 边界保持来源隔离",
        variants=[
            {
                "source": "from a = t\nloop (filter false)\njoin b = t (this.id + 1 == b.id)\nselect {b.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["amount"],
                "expected_rows": [[2]],
                "reference_sql": "SELECT b.amount FROM t a JOIN t b ON b.id = a.id + 1 WHERE a.id = 1",
            },
            {
                "source": "from a = t\nloop (filter false)\njoin b = t (this.id + 1 == b.id)\nselect {a.amount}\n",
                "schema": S_T3,
                "expected_status": "error",
                "expected_diagnostic": "undefined_ident",
                "contract_note": "旧实例别名 a 退出，即使同表另一实例 b 存在也不复活",
            },
        ],
    ))

    # ---------------- F01-F12 (RI-04) ----------------
    specs.append(_sem_spec(
        F(1), "RI-04",
        "let wrap = rel -> (from x = rel | select {x.id, x.amount})\nfrom t\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t",
        sub_label="F01 基础关系函数",
    ))
    specs.append(_sem_spec(
        F(2), "RI-04",
        WRAP_STAR + "from t\nderive {amount = amount * 2, extra = amount + 5}\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "amount", "dept", "extra"],
        expected_rows=[[1, 18, 7, 14], [2, 4, 8, 7]],
        reference_sql="SELECT id, amount * 2 AS amount, dept, amount + 5 AS extra FROM t",
        sub_label="F02 derive 覆盖后重绑定（阶段入口语义）",
    ))
    specs.append(_sem_spec(
        F(3), "RI-04",
        "let wrap2 = rel -> (from x = rel | select {x.id, x.amount, x.extra})\nfrom t\nderive {amount = amount * 2, extra = amount + 5}\nwrap2\n",
        S_FULL, "ok",
        expected_columns=["id", "amount", "extra"],
        expected_rows=[[1, 18, 14], [2, 4, 7]],
        reference_sql="SELECT id, amount * 2 AS amount, amount + 5 AS extra FROM t",
        sub_label="F03 同阶段多个表达式后重绑定（显式限定）",
    ))
    specs.append(_sem_spec(
        F(4), "RI-04",
        WRAP_STAR + "from t\nwrap\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "amount", "dept"],
        expected_rows=[[1, 9, 7], [2, 2, 8]],
        reference_sql="SELECT id, amount, dept FROM t",
        sub_label="F04 连续两次函数重绑定",
        variants=[{
            "source": WRAP_STAR + "from t\nwrap\nwrap\nwrap\n",
            "schema": S_FULL,
            "expected_status": "ok",
            "expected_columns": ["id", "amount", "dept"],
            "expected_rows": [[1, 9, 7], [2, 2, 8]],
            "reference_sql": "SELECT id, amount, dept FROM t",
        }],
    ))
    specs.append(_sem_spec(
        F(5), "RI-04",
        "let f = rel -> (\n  from x = rel\n  join u (x.id == u.k)\n  select {l = x.amount, r = u.amount}\n)\nfrom t\nf\n",
        S_FULL, "ok",
        expected_columns=["l", "r"], expected_rows=[[9, 90], [2, 20]],
        reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        expected_sources=[
            {"index": 0, "table_paths": [["t"]], "role_only_direct": True},
            {"index": 1, "table_paths": [["u"]], "role_only_direct": True},
        ],
        sub_label="F05 函数内重新绑定后 JOIN",
    ))
    specs.append(_sem_spec(
        F(6), "RI-04",
        WRAP_STAR + "from t\njoin u (t.id == u.k)\nselect {l = t.id, r = u.amount}\nwrap\n",
        S_FULL, "ok",
        expected_columns=["l", "r"], expected_rows=[[1, 90], [2, 20]],
        reference_sql="SELECT t.id AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        sub_label="F06 函数内重新绑定后限定 wildcard（x.*）",
        variants=[{
            "source": WRAP_STAR + "from t\nwrap\nselect {t.id}\n",
            "schema": S_FULL,
            "expected_status": "error",
            "expected_diagnostic": "undefined_ident",
            "contract_note": "调用方旧限定符 t 不导入函数重绑定后的新视图",
        }],
    ))
    specs.append(_sem_spec(
        F(7), "RI-04",
        WRAP_STAR + "from t\njoin u (t.id == u.k)\nselect {id = t.id, left_amount = t.amount, right_amount = u.amount}\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "left_amount", "right_amount"],
        expected_rows=[[1, 9, 90], [2, 2, 20]],
        reference_sql="SELECT t.id AS id, t.amount AS left_amount, u.amount AS right_amount FROM t JOIN u ON t.id = u.k",
        sub_label="F07 JOIN 后显式投影多个来源再交给函数",
    ))
    specs.append(_sem_spec(
        F(8), "RI-04",
        WRAP_STAR + "from t\nselect !{amount}\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "dept"], expected_rows=[[1, 7], [2, 8]],
        reference_sql="SELECT id, dept FROM t",
        sub_label="F08 排除字段后重绑定，被排除字段不得复活",
        variants=[{
            "source": "let w2 = rel -> (from x = rel | select {x.amount})\nfrom t\nselect !{amount}\nw2\n",
            "schema": S_FULL,
            "expected_status": "error",
            "expected_diagnostic": "undefined_ident",
        }],
    ))
    specs.append(_sem_spec(
        F(9), "RI-04",
        WRAP_STAR + "from t\nwrap\njoin u (this.id == u.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="F09 部分 OPEN 经函数重绑定后 JOIN 新 OPEN 来源",
        variants=[
            {
                "source": WRAP_STAR + "from t\nwrap\njoin u (this.id == u.k)\nselect {u.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["amount"],
                "expected_rows": [[90], [20]],
                "reference_sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
            },
            {
                "source": WRAP_STAR + "from u\njoin v (u.k == v.id)\nwrap\n",
                "schema": S0,
                "expected_status": "error",
                "expected_diagnostic": "invalid_transform",
                "contract_note": "多个 OPEN wildcard 无法安全合并为单一 x.* 时保持明确 invalid_transform 诊断",
            },
        ],
    ))
    specs.append(_sem_spec(
        F(10), "RI-04",
        WRAP_STAR + "from a = t\njoin b = t (a.id == b.id)\nselect {id = a.id, amount = b.amount}\nwrap\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
        reference_sql="SELECT a.id AS id, b.amount AS amount FROM t a JOIN t b ON a.id = b.id",
        sub_label="F10 同表不同实例投影后重新绑定",
        variants=[{
            "source": WRAP_STAR + "from a = t\njoin b = t (a.id == b.id)\nselect {id = a.id, amount = b.amount}\nwrap\nselect {a.amount}\n",
            "schema": S_FULL,
            "expected_status": "error",
            "expected_diagnostic": "undefined_ident",
        }],
    ))
    specs.append(_sem_spec(
        F(11), "RI-04",
        WRAP_STAR + "from t\nwrap\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {dept, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 14], [8, 13]],
        reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
        sub_label="F11 函数重绑定后进入 GROUP/WINDOW",
        variants=[{
            "source": WRAP_STAR + "from t\nwrap\nwindow partition:dept sort:id (\n  derive {r = row_number this}\n)\nselect {id, r}\n",
            "schema": S_FULL,
            "ddl": DDL_DUP,
            "expected_status": "ok",
            "expected_columns": ["id", "r"],
            "expected_rows": [[1, 1], [2, 1], [3, 2], [4, 3], [5, 2]],
            "reference_sql": "SELECT id, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS r FROM t",
        }],
    ))
    specs.append(_sem_spec(
        F(12), "RI-04",
        WRAP_STAR + "from t\nloop (filter false)\nwrap\nselect {id, amount}\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t",
        sub_label="F12 LOOP 或 SET OPERATION 的输出经过合法函数重新绑定",
        variants=[{
            "source": WRAP_STAR + "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nwrap\nselect {id, amount}\n",
            "schema": S_FULL,
            "expected_status": "ok",
            "expected_columns": ["id", "amount"],
            "expected_rows": [[1, 9], [2, 2], [1, 9], [2, 2]],
            "reference_sql": "SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t",
        }],
    ))

    # ---------------- G01-G14 (RI-05) ----------------
    specs.append(_sem_spec(
        G(1), "RI-05",
        "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 14], [8, 13]],
        reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
        sub_label="G01 GROUP 直接分组键（无外层 select）",
    ))
    specs.append(_sem_spec(
        G(2), "RI-05",
        "from t\ngroup dept (\n  select !{dept}\n)\nselect {t.*}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "amount", "dept"],
        expected_rows=[[1, 9, 7], [2, 2, 8], [3, 5, 7], [4, None, 7], [5, 11, 8]],
        reference_sql="SELECT id, amount, dept FROM t",
        sub_label="G02 GROUP 非聚合子投影排除分组键后恢复分组键（含 NULL）",
    ))
    specs.append(_sem_spec(
        G(3), "RI-05",
        "from t\ngroup dept (\n  select !{amount}\n  select !{dept}\n)\nselect {t.*}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "dept"],
        expected_rows=[[1, 7], [2, 8], [3, 7], [4, 7], [5, 8]],
        reference_sql="SELECT id, dept FROM t",
        sub_label="G03 GROUP 嵌套排除（不复活已排除 amount）",
    ))
    specs.append(_sem_spec(
        G(4), "RI-05",
        "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {dept, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 14], [8, 13]],
        reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
        sub_label="G04 GROUP AGGREGATE 基础输出",
    ))
    specs.append(_sem_spec(
        G(5), "RI-05",
        "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.*}\n",
        S_FULL, "ok", ddl=DDL_BASE,
        expected_columns=["dept"], expected_rows=[[7], [8]],
        reference_sql="SELECT dept FROM t GROUP BY dept",
        sub_label="G05 聚合后限定单列 t.dept 与 wildcard t.*（仅分组键）",
        variants=[
            {
                "source": "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.dept}\n",
                "schema": S_FULL,
                "ddl": DDL_BASE,
                "expected_status": "ok",
                "expected_columns": ["dept"],
                "expected_rows": [[7], [8]],
                "reference_sql": "SELECT dept FROM t GROUP BY dept",
            },
            {
                "source": "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.dept}\n",
                "schema": S_FULL,
                "ddl": DDL_DUP,
                "expected_status": "ok",
                "expected_columns": ["dept"],
                "expected_rows": [[7], [8]],
                "reference_sql": "SELECT dept FROM t GROUP BY dept",
            },
        ],
    ))
    specs.append(_sem_spec(
        G(6), "RI-05",
        "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.amount}\n",
        S_FULL, "error", expected_diagnostic="undefined_ident", ddl=DDL_DUP,
        sub_label="G06 聚合后原始非分组字段与聚合输出限定访问拒绝",
        variants=[
            _v_err("from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.id}\n", "undefined_ident"),
            _v_err("from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {t.total}\n", "undefined_ident"),
            _v_err("from t\ngroup {d = amount} (\n  aggregate {total = sum id}\n)\nselect {t.amount}\n", "undefined_ident"),
        ],
    ))
    specs.append(_sem_spec(
        G(7), "RI-05",
        "from t\ngroup {dept, id} (\n  aggregate {total = sum amount}\n)\nselect {dept, id, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "id", "total"],
        expected_rows=[[7, 1, 9], [7, 3, 5], [7, 4, 0], [8, 2, 2], [8, 5, 11]],
        reference_sql="SELECT dept, id, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept, id",
        sub_label="G07 多键分组",
    ))
    specs.append(_sem_spec(
        G(8), "RI-05",
        "from t\njoin u (t.id == u.k)\ngroup t.dept (\n  aggregate {total = sum u.amount}\n)\nselect {dept, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 90], [8, 20]],
        reference_sql="SELECT t.dept AS dept, COALESCE(SUM(u.amount), 0) AS total FROM t JOIN u ON t.id = u.k GROUP BY t.dept",
        sub_label="G08 JOIN 后分组（多源聚合归属）",
    ))
    specs.append(_sem_spec(
        G(9), "RI-05",
        "let q = (\n  from t\n  group dept (\n    aggregate {total = sum amount}\n  )\n)\n\nfrom x = q\nselect {x.dept, x.total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 14], [8, 13]],
        reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
        sub_label="G09 聚合结果重新绑定后 x.dept/x.total 访问",
    ))
    specs.append(_sem_spec(
        G(10), "RI-05",
        "from t\nwindow partition:dept sort:id (\n  derive {r = row_number this}\n)\nselect {id, dept, r}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "dept", "r"],
        expected_rows=[[1, 7, 1], [3, 7, 2], [4, 7, 3], [2, 8, 1], [5, 8, 2]],
        reference_sql="SELECT id, dept, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS r FROM t",
        sub_label="G10 WINDOW 排名（唯一 sort:id 避免 ties）",
    ))
    specs.append(_sem_spec(
        G(11), "RI-05",
        "from t\nwindow partition:dept sort:id (\n  derive {amount = amount + 1}\n)\nselect {id, amount}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "amount"],
        expected_rows=[[1, 10], [2, 3], [3, 6], [4, None], [5, 12]],
        reference_sql="SELECT id, amount + 1 AS amount FROM t",
        sub_label="G11 WINDOW 后字段覆盖（阶段入口值与 NULL 保留）",
        variants=[{
            "source": "from t\nselect !{amount}\nwindow partition:dept sort:id (\n  derive {r = row_number this}\n)\nselect {amount}\n",
            "schema": S_FULL,
            "ddl": DDL_DUP,
            "expected_status": "error",
            "expected_diagnostic": "undefined_ident",
            "contract_note": "WINDOW 不恢复已明确排除的字段",
        }],
    ))
    specs.append(_sem_spec(
        G(12), "RI-05",
        "from t\ngroup dept (\n  window partition:dept sort:id (\n    derive {r = row_number this}\n  )\n)\nselect {id, dept, r}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "dept", "r"],
        expected_rows=[[1, 7, 1], [3, 7, 2], [4, 7, 3], [2, 8, 1], [5, 8, 2]],
        reference_sql="SELECT id, dept, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS r FROM t",
        sub_label="G12 GROUP 与 WINDOW 跨阶段组合",
    ))
    specs.append(_sem_spec(
        G(13), "RI-05",
        "from t\nderive {amount = amount * 2}\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {dept, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 28], [8, 26]],
        reference_sql="SELECT dept, COALESCE(SUM(amount * 2), 0) AS total FROM t GROUP BY dept",
        sub_label="G13 GROUP 前发生字段覆盖",
        variants=[{
            "source": "from t\nselect {renamed = amount}\ngroup renamed (\n  aggregate {total = sum renamed}\n)\nselect {renamed, total}\n",
            "schema": S_FULL,
            "ddl": DDL_BASE,
            "expected_status": "ok",
            "expected_columns": ["renamed", "total"],
            "expected_rows": [[9, 9], [2, 2]],
            "reference_sql": "SELECT amount AS renamed, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY amount",
            "contract_note": "已重命名字段作为分组键",
        }],
    ))
    specs.append(_sem_spec(
        G(14), "RI-05",
        "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {dept, total}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["dept", "total"], expected_rows=[[7, 14], [8, 13]],
        reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept",
        sub_label="G14 同一分组多行以及 NULL 输入（dept7=14, dept8=13）",
        variants=[{
            "source": "from t\ngroup {d = amount} (\n  aggregate {total = sum id}\n)\nselect {d, total}\n",
            "schema": S_FULL,
            "ddl": DDL_DUP,
            "expected_status": "ok",
            "expected_columns": ["d", "total"],
            "expected_rows": [[None, 4], [2, 2], [5, 3], [9, 1], [11, 5]],
            "reference_sql": "SELECT amount AS d, COALESCE(SUM(id), 0) AS total FROM t GROUP BY amount",
            "contract_note": "计算分组键含 NULL 输入值分组；输出名 d 非限定可访问",
        }],
    ))

    # ---------------- S01-S12 (RI-07) ----------------
    setop_base = "from t\nselect {id, amount}\nappend (\n  from t\n  select {id, amount}\n)\n"
    specs.append(_sem_spec(
        S(1), "RI-07",
        setop_base + "select {id, amount}\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"],
        expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t",
        sub_label="S01 append 基础输出",
    ))
    dup10 = [[1, 9, 7], [2, 2, 8], [3, 5, 7], [4, None, 7], [5, 11, 8]] * 2
    specs.append(_sem_spec(
        S(2), "RI-07",
        "from t\nappend (from t)\nselect {id, amount, dept}\n",
        S_FULL, "ok", ddl=DDL_DUP,
        expected_columns=["id", "amount", "dept"], expected_rows=dup10,
        reference_sql="SELECT id, amount, dept FROM t UNION ALL SELECT id, amount, dept FROM t",
        sub_label="S02 append 重复行与 NULL multiplicity 保留",
    ))
    specs.append(_sem_spec(
        S(3), "RI-07",
        "from t\nselect {x = dept, y = id}\nappend (from t | select {y = id, x = dept})\nselect {x, y}\n",
        S_FULL, "ok",
        expected_columns=["x", "y"],
        expected_rows=[[7, 1], [8, 2], [1, 7], [2, 8]],
        reference_sql="SELECT dept AS x, id AS y FROM t UNION ALL SELECT id, dept FROM t",
        sub_label="S03 两侧字段名称不同但位置对应（位置映射契约）",
    ))
    specs.append(_sem_spec(
        S(4), "RI-07",
        setop_base + "select {t.id, t.amount}\n",
        S_FULL, "error", expected_diagnostic="undefined_ident",
        sub_label="S04 集合输出旧限定符退出（含同表左右）",
        variants=[
            _v_err(setop_base + "select {t.*}\n", "undefined_ident"),
            _v_err("from t\nselect {id, amount}\nappend (from u | select {id = k, amount})\nselect {t.id}\n", "undefined_ident"),
        ],
    ))
    specs.append(_sem_spec(
        S(5), "RI-07",
        "let q = (\n  from t\n  select {id, amount}\n  append (\n    from t\n    select {id, amount}\n  )\n)\n\nfrom x = q\nselect {x.id, x.amount}\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"],
        expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t",
        sub_label="S05 集合输出重新绑定为 x",
    ))
    specs.append(_sem_spec(
        S(6), "RI-07",
        "from t\nselect {id, amount}\nappend (from t | select {id, amount})\njoin u (this.id == that.k)\nselect {amount}\n",
        S_T3, "error", expected_diagnostic="ambiguous_column",
        sub_label="S06 集合后新 JOIN 的开放关系歧义",
        variants=[
            {
                "source": "from t\nselect {id, amount}\nappend (from t | select {id, amount})\njoin u (this.id == that.k)\nselect {u.amount}\n",
                "schema": S_T3,
                "expected_status": "ok",
                "expected_columns": ["amount"],
                "expected_rows": [[90], [20], [90], [20]],
                "reference_sql": "SELECT u.amount FROM (SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t) AS s JOIN u ON s.id = u.k",
            },
            _v_err(
                "from t\nselect {id, amount}\nappend (from t | select {id, amount})\njoin u (this.id == that.k)\nselect {amount}\n",
                "ambiguous_column", schema=S_FULL,
            ),
        ],
    ))
    specs.append(_sem_spec(
        S(7), "RI-07",
        "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nderive {amount = amount + 1}\nselect {id, amount}\n",
        S_T3, "ok",
        expected_columns=["id", "amount"],
        expected_rows=[[1, 10], [2, 3], [1, 10], [2, 3]],
        reference_sql="SELECT id, amount + 1 AS amount FROM (SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t) AS s",
        sub_label="S07 集合后普通算术覆盖",
    ))
    specs.append(_sem_spec(
        S(8), "RI-07",
        WRAP_STAR + "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nwrap\nselect {id, amount}\n",
        S_FULL, "ok",
        expected_columns=["id", "amount"],
        expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
        reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t",
        sub_label="S08 集合后函数重绑定",
    ))
    specs.append(_sem_spec(
        S(9), "RI-07",
        "from u\nappend (from t)\nselect {amount}\n",
        S_T3, "ok",
        kind="mixed_open_setop",
        expected_columns=["amount"],
        sub_label="S09 集合一侧 OPEN，另一侧 CLOSED（语义 resolve 成功；SQL 边界显式 unsupported_feature 或可执行值正确）",
    ))
    s10_unqual = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
    s10_qual = "from t\njoin u (t.id == u.k)\nselect {u.amount, id}\n"
    specs.append(_sem_spec(
        S(10), "RI-07",
        s10_unqual, S_V, "error", expected_diagnostic="ambiguous_column",
        sub_label="S10 无关 schema 增删变形（含同列名 amount/id 的无关表 v）",
        variants=[
            *[
                {
                    "source": s10_unqual, "schema": sch, "ddl": DDL_BASE,
                    "expected_status": "error", "expected_diagnostic": "ambiguous_column",
                }
                for sch in (S0, S_T3, S_T3_V, S_T3_U, S_TU_V)
            ],
            {
                "source": s10_qual, "schema": S_T3_U, "ddl": DDL_BASE,
                "expected_status": "ok", "expected_columns": ["amount", "id"],
                "expected_rows": [[90, 1], [20, 2]],
                "reference_sql": "SELECT u.amount, t.id FROM t JOIN u ON t.id = u.k",
            },
            {
                "source": s10_qual, "schema": S_TU_V, "ddl": DDL_BASE,
                "expected_status": "ok", "expected_columns": ["amount", "id"],
                "expected_rows": [[90, 1], [20, 2]],
                "reference_sql": "SELECT u.amount, t.id FROM t JOIN u ON t.id = u.k",
            },
        ],
    ))
    specs.append(_sem_spec(
        S(11), "RI-07",
        "from s = sales.t\njoin a = archive.t (s.id == a.id)\nselect {amount}\n",
        S_SALES_T, "error", expected_diagnostic="ambiguous_column", ddl=DDL_NS,
        sub_label="S11 同名末段但不同完整路径（sales.t 与 archive.t）",
        variants=[
            {
                "source": "from s = sales.t\njoin a = archive.t (s.id == a.id)\nselect {sa = s.amount, aa = a.amount}\n",
                "schema": S_SALES_AND_ARCHIVE_T,
                "ddl": DDL_NS,
                "expected_status": "ok",
                "expected_columns": ["sa", "aa"],
                "expected_rows": [[100, 200]],
                "reference_sql": "SELECT s.amount AS sa, a.amount AS aa FROM sales.t AS s JOIN archive.t AS a ON s.id = a.id",
            },
            {
                "source": "from s = sales.t\nselect {s.id, s.amount}\n",
                "schema": S_ARCHIVE_T,
                "ddl": DDL_NS,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 100], [2, 50]],
                "reference_sql": "SELECT id, amount FROM sales.t",
                "contract_note": "archive.t 同名末段 schema 不得污染 sales.t",
            },
            {
                "source": "from s = sales.t\nselect {s.id, s.amount}\n",
                "schema": S0,
                "ddl": DDL_NS,
                "expected_status": "ok",
                "expected_columns": ["id", "amount"],
                "expected_rows": [[1, 100], [2, 50]],
                "reference_sql": "SELECT id, amount FROM sales.t",
            },
        ],
    ))
    specs.append(_sem_spec(
        S(12), "RI-07",
        "from t\nselect {id}\nremove (from t | filter id == 1 | select {id})\nselect {id}\n",
        S_T2, "ok",
        expected_columns=["id"], expected_rows=[[2]],
        reference_sql="SELECT id FROM t EXCEPT SELECT id FROM t WHERE id = 1",
        sub_label="S12 其他集合操作 remove / intersect",
        variants=[
            {
                "source": "from t\nselect {id}\nintersect (from t | filter id == 1 | select {id})\nselect {id}\n",
                "schema": S_T2,
                "expected_status": "ok",
                "expected_columns": ["id"],
                "expected_rows": [[1]],
                "reference_sql": "SELECT id FROM t INTERSECT SELECT id FROM t WHERE id = 1",
            },
            _v_err(
                "from t\nselect {id}\nintersect (from t | filter id == 1 | select {id})\nselect {t.id}\n",
                "undefined_ident", schema=S_T2,
            ),
        ],
    ))

    return specs


def _v_err(
    source: str,
    diag: str,
    schema: dict[str, Any] | None = None,
    ddl: str = DDL_BASE,
) -> dict[str, Any]:
    d: dict[str, Any] = {
        "source": source,
        "expected_status": "error",
        "expected_diagnostic": diag,
    }
    if schema is not None:
        d["schema"] = schema
    if ddl != DDL_BASE:
        d["ddl"] = ddl
    return d


# ---------------------------------------------------------------------------
# Metamorphic tests MT-01..MT-14 (three-way verification per Prompt §16)
# ---------------------------------------------------------------------------


def _leg(
    bin_path: str,
    source: str,
    schema: dict[str, Any] | None,
    *,
    ddl: str = DDL_BASE,
    expected_status: str = "ok",
    expected_diagnostic: str | None = None,
    expected_columns: list[str] | None = None,
    expected_rows: list[list[Any]] | None = None,
    reference_sql: str | None = None,
    expected_sources: list[dict[str, Any]] | None = None,
) -> tuple[bool, str, dict[str, Any]]:
    exp = {
        "expected_status": expected_status,
        "expected_diagnostic": expected_diagnostic,
        "expected_columns": expected_columns,
        "expected_rows": expected_rows,
        "reference_sql": reference_sql,
        "expected_sources": expected_sources,
        "ordered": False,
    }
    obs = collect_observation(bin_path, source, schema, ddl, reference_sql, run_aux=True)
    ok, detail, _ = _judge_single(exp, obs)
    return ok, detail, obs


def judge_schema_invariance(
    obs_a: dict[str, Any], obs_b: dict[str, Any]
) -> tuple[bool, str]:
    """Pure in-memory invariance judge for unrelated-schema / ordering checks."""
    ra, rb = obs_a.get("compile_rc"), obs_b.get("compile_rc")
    da, db = obs_a.get("diagnostic_code"), obs_b.get("diagnostic_code")
    if ra != rb:
        return False, f"compile rc changed: {ra} -> {rb}"
    if da != db:
        return False, f"diagnostic changed: {da} -> {db}"
    if ra != 0:
        if da is None:
            return False, "both failed without structured semantic diagnostic code"
        return True, f"diagnostic invariant ({da})"
    sa, sb = obs_a.get("sqlite"), obs_b.get("sqlite")
    if not (isinstance(sa, dict) and isinstance(sb, dict) and sa.get("ok") and sb.get("ok")):
        return False, "sqlite execution failed in one branch"
    if sa["cols"] != sb["cols"]:
        return False, f"columns changed {sa['cols']} -> {sb['cols']}"
    if not _rows_match(sa["rows"], sb["rows"], ordered=False):
        return False, f"row bag changed {sa['rows']} -> {sb['rows']}"
    return True, f"result invariant (cols={sa['cols']}, rows={len(sa['rows'])})"


def _direct_table_paths(obs: dict[str, Any]) -> list[list[list[str]]]:
    lin = obs.get("lineage") or {}
    out: list[list[list[str]]] = []
    for c in lin.get("columns") or []:
        paths = [
            s.get("table_path")
            for s in (c.get("sources") or [])
            if s.get("role") == "direct" or s.get("kind") == "extern_table"
        ]
        out.append(sorted(paths, key=lambda x: json.dumps(x)))
    return out


def _make_mt(
    n: int,
    ri_group: str,
    sub_label: str,
    passed: bool,
    detail: str,
    checks: dict[str, bool],
    meta: dict[str, Any],
) -> R5BResult:
    return R5BResult(
        case_id=f"R5B-MT-{n:02d}",
        section="metamorphic",
        ri_group=ri_group,
        passed=bool(passed),
        detail=detail,
        checks=checks,
        contract={
            "metamorphic_rule": sub_label,
            "three_way": "原案例自身正确 + 变形案例自身正确 + 两者满足变形关系",
        },
        meta={**meta, "three_way_ok": bool(passed)},
    )


def run_mt_case(n: int, bin_path: str) -> R5BResult:
    rid = f"R5B-MT-{n:02d}"

    if n == 1:
        src_a = "from t\nselect {id, amount}\n"
        src_b = WRAP_STAR + "from t\nselect {id, amount}\nwrap\n"
        args = dict(
            expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
            reference_sql="SELECT id, amount FROM t",
        )
        oka, da, oa = _leg(bin_path, src_a, S_FULL, **args)
        okb, db_, ob = _leg(bin_path, src_b, S_FULL, **args)
        rel = oa["sqlite"]["cols"] == ob["sqlite"]["cols"] and _rows_match(
            oa["sqlite"]["rows"], ob["sqlite"]["rows"], False
        ) and _direct_table_paths(oa) == _direct_table_paths(ob)
        p = oka and okb and rel
        return _make_mt(n, "RI-04", "MT-01 逻辑重新绑定前后列/值/物理来源不变", p,
                        f"base={oka} mut={okb} rel={rel}", {"base": oka, "mut": okb, "relation": rel},
                        {"base_obs": _ok_obs_meta(oa), "mut_obs": _ok_obs_meta(ob), "base_lineage_paths": _direct_table_paths(oa), "mut_lineage_paths": _direct_table_paths(ob)})

    if n == 2:
        src1 = WRAP_STAR + "from t\nderive {amount = amount * 2}\nwrap\nselect {id, amount}\n"
        src3 = WRAP_STAR + "from t\nderive {amount = amount * 2}\nwrap\nwrap\nwrap\nselect {id, amount}\n"
        args = dict(
            expected_columns=["id", "amount"], expected_rows=[[1, 18], [2, 4]],
            reference_sql="SELECT id, amount * 2 AS amount FROM t",
        )
        ok1, _, o1 = _leg(bin_path, src1, S_FULL, **args)
        ok3, _, o3 = _leg(bin_path, src3, S_FULL, **args)
        old_alias_ok, _, _ = _leg(
            bin_path, WRAP_STAR + "from t\nderive {amount = amount * 2}\nwrap\nselect {t.amount}\n",
            S_FULL, expected_status="error", expected_diagnostic="undefined_ident",
        )
        rel = o1["sqlite"]["rows"] == o3["sqlite"]["rows"] and _direct_table_paths(o1) == _direct_table_paths(o3)
        p = ok1 and ok3 and rel and old_alias_ok
        return _make_mt(n, "RI-04", "MT-02 一次与多次逻辑重新绑定等价，物理来源不变、旧别名退出", p,
                        f"ok1={ok1} ok3={ok3} rel={rel} old_alias_exit={old_alias_ok}",
                        {"base": ok1, "mut": ok3, "relation": bool(rel and old_alias_ok)},
                        {"one_wrap": _ok_obs_meta(o1), "three_wrap": _ok_obs_meta(o3)})

    if n == 3:
        args = dict(
            expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
            reference_sql="SELECT id, amount FROM t",
        )
        oka, _, oa = _leg(bin_path, "from t\nselect {id, amount}\n", S_FULL, **args)
        okb, _, ob = _leg(bin_path, "from t\nloop (filter false)\nselect {id, amount}\n", S_FULL, **args)
        tstar_pre_ok, _, _ = _leg(
            bin_path, "from t\nselect {t.*}\n", S_FULL,
            expected_columns=["id", "amount", "dept"], expected_rows=[[1, 9, 7], [2, 2, 8]],
            reference_sql="SELECT id, amount, dept FROM t",
        )
        tstar_post_err, _, _ = _leg(
            bin_path, "from t\nloop (filter false)\nselect {t.*}\n", S_FULL,
            expected_status="error", expected_diagnostic="undefined_ident",
        )
        rel = oa["sqlite"]["cols"] == ob["sqlite"]["cols"] and oa["sqlite"]["rows"] == ob["sqlite"]["rows"]
        p = oka and okb and rel and tstar_pre_ok and tstar_post_err
        return _make_mt(n, "RI-06", "MT-03 identity LOOP 输出等价，但旧限定作用域边界不同", p,
                        f"base={oka} loop={okb} vals_rel={rel} t.*_before_ok={tstar_pre_ok} t.*_after_undef={tstar_post_err}",
                        {"base": oka, "mut": okb, "relation": bool(rel and tstar_pre_ok and tstar_post_err)},
                        {"base": _ok_obs_meta(oa), "loop": _ok_obs_meta(ob)})

    if n == 4:
        s_no_loop = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
        s_loop = "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n"
        args = dict(expected_status="error", expected_diagnostic="ambiguous_column")
        ok1, _, o1 = _leg(bin_path, s_no_loop, S_T3, **args)
        ok2, _, o2 = _leg(bin_path, s_loop, S_T3, **args)
        rel = o1["diagnostic_code"] == o2["diagnostic_code"] == "ambiguous_column"
        p = ok1 and ok2 and rel
        return _make_mt(n, "RI-06", "MT-04 LOOP 插入与歧义保持（关键变形）", p,
                        f"no_loop={ok1} loop={ok2} same_diag={rel}", {"base": ok1, "mut": ok2, "relation": rel},
                        {"no_loop_code": o1["diagnostic_code"], "loop_code": o2["diagnostic_code"], "no_loop_rc": o1["compile_rc"], "loop_rc": o2["compile_rc"]})

    if n == 5:
        legs_ok: list[bool] = []
        details: list[str] = []
        patts: list[tuple[str, dict[str, Any] | None, str, str | None, list[list[Any]] | None, str | None]] = []
        for prefix in ("plain", "loop"):
            if prefix == "plain":
                src = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
            else:
                src = "from t\nloop (filter false)\njoin u (this.id == u.k)\nselect {amount}\n"
            patts.extend([
                (f"{prefix}-t-only", src, S_T3, DDL_BASE, "error", "ambiguous_column", None, None),
                (f"{prefix}-u-has-amount", src, S_T3_U, DDL_BASE, "error", "ambiguous_column", None, None),
                (f"{prefix}-u-no-amount", src, S_T3_UNOAMT, DDL_U_NO_AMOUNT, "ok", None, ["amount"], [[9], [2]]),
            ])
        obs_list: list[dict[str, Any]] = []
        for label, src, sch, ddl, st, code, ecols, erows in patts:
            ref_sql = "SELECT t.amount FROM t JOIN u ON t.id = u.k" if st == "ok" else None
            ok, d, o = _leg(
                bin_path, src, sch, ddl=ddl, expected_status=st,
                expected_diagnostic=code, expected_columns=ecols, expected_rows=erows,
                reference_sql=ref_sql,
                expected_sources=[{"index": 0, "table_paths": [["t"]], "role_only_direct": True}] if st == "ok" else None,
            )
            legs_ok.append(ok)
            obs_list.append(o)
            details.append(f"{label}={ok}")
        # relational consistency across the 3 schema stages (for both plain and loop)
        rels: list[bool] = []
        for off in (0, 3):
            d1 = obs_list[off]["diagnostic_code"]
            d2 = obs_list[off + 1]["diagnostic_code"]
            rc3 = obs_list[off + 2]["compile_rc"]
            rels.append(d1 == d2 == "ambiguous_column" and rc3 == 0)
        p = all(legs_ok) and all(rels)
        return _make_mt(n, "RI-06", "MT-05 相关 schema 增强（u 有 amount 仍歧义；u 无 amount 且 schema/DDL 同步则唯一）", p,
                        "; ".join(details) + f" rels={rels}", {"base": legs_ok[0] and legs_ok[3], "mut": all(legs_ok), "relation": all(rels)},
                        {"legs": [_ok_obs_meta(o) for o in obs_list]})

    if n == 6:
        qd = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
        qv = "from t\njoin u (t.id == u.k)\nselect {la = t.amount, ra = u.amount}\n"
        pairs_d = [(S0, S_V), (S_T3, S_T3_V), (S_T3_U, S_TU_V)]
        pairs_v = [(S0, S_V), (S_T3, S_T3_V), (S_T3_U, S_TU_V)]
        all_base_ok = True
        all_rel = True
        pair_meta = []
        for i, (sa, sb) in enumerate(pairs_d):
            oka, _, oa = _leg(bin_path, qd, sa, expected_status="error", expected_diagnostic="ambiguous_column")
            okb, _, ob = _leg(bin_path, qd, sb, expected_status="error", expected_diagnostic="ambiguous_column")
            inv, inv_reason = judge_schema_invariance(oa, ob)
            all_base_ok = all_base_ok and oka and okb
            all_rel = all_rel and inv
            pair_meta.append({"kind": f"diag-{i}", "base_ok": oka and okb, "invariant": inv, "reason": inv_reason})
        for i, (sa, sb) in enumerate(pairs_v):
            aargs = dict(expected_columns=["la", "ra"], expected_rows=[[9, 90], [2, 20]],
                         reference_sql="SELECT t.amount AS la, u.amount AS ra FROM t JOIN u ON t.id = u.k")
            oka, _, oa = _leg(bin_path, qv, sa, **aargs)
            okb, _, ob = _leg(bin_path, qv, sb, **aargs)
            inv, inv_reason = judge_schema_invariance(oa, ob)
            all_base_ok = all_base_ok and oka and okb
            all_rel = all_rel and inv
            pair_meta.append({"kind": f"val-{i}", "base_ok": oka and okb, "invariant": inv, "reason": inv_reason})
        p = all_base_ok and all_rel
        return _make_mt(n, "RI-07", "MT-06 无关 schema 增删变形（S0/S1, S2/S2+v, S4/S5 诊断与值均不变）", p,
                        f"each_correct={all_base_ok} invariant={all_rel}", {"base": all_base_ok, "mut": all_base_ok, "relation": all_rel},
                        {"pairs": pair_meta})

    if n == 7:
        src = "from t\njoin u (t.id == u.k)\nselect {u.amount, id}\n"
        exp = dict(expected_columns=["amount", "id"], expected_rows=[[90, 1], [20, 2]],
                   reference_sql="SELECT u.amount, t.id FROM t JOIN u ON t.id = u.k")
        base_ok, _, base_obs = _leg(bin_path, src, S_T3_U, **exp)
        perm_schemas: list[tuple[str, dict[str, Any]]] = [
            ("tu-swap", {"tables": [copy.deepcopy(S_T3_U["tables"][1]), copy.deepcopy(S_T3_U["tables"][0])]}),
            ("tuv-reverse", {"tables": list(reversed(copy.deepcopy(S_TU_V["tables"])))}),
            ("v-col-order", {"tables": [
                copy.deepcopy(S_TU_V["tables"][0]),
                copy.deepcopy(S_TU_V["tables"][1]),
                {"path": ["v"], "columns": list(reversed(V_COLS))},
            ]}),
        ]
        perm_oks: list[bool] = []
        invs: list[bool] = []
        pmeta = []
        for label, psch in perm_schemas:
            ok, _, po = _leg(bin_path, src, psch, **exp)
            inv, inv_reason = judge_schema_invariance(base_obs, po)
            perm_oks.append(ok)
            invs.append(inv)
            pmeta.append({"variant": label, "self_ok": ok, "invariant": inv, "reason": inv_reason})
        p = base_ok and all(perm_oks) and all(invs)
        return _make_mt(n, "RI-07", "MT-07 catalog 顺序扰动与无关表列序扰动不改变绑定/结果", p,
                        f"base={base_ok} perms={perm_oks} inv={invs} (raw numeric IDs allowed to change)",
                        {"base": base_ok, "mut": all(perm_oks), "relation": all(invs)}, {"variants": pmeta})

    if n == 8:
        g_base = "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\n"
        args = dict(expected_columns=["dept"], expected_rows=[[7], [8]], reference_sql="SELECT dept FROM t GROUP BY dept")
        ok1, _, o1 = _leg(bin_path, g_base + "select {dept}\n", S_FULL, ddl=DDL_DUP, **args)
        ok2, _, o2 = _leg(bin_path, g_base + "select {t.dept}\n", S_FULL, ddl=DDL_DUP, **args)
        n1 = "from t\ngroup dept (\n  select !{dept}\n)\nselect {dept}\n"
        n2 = "from t\ngroup dept (\n  select !{dept}\n)\nselect {t.dept}\n"
        nd_args = dict(expected_columns=["dept"], reference_sql="SELECT dept FROM t")
        no1, _, on1 = _leg(bin_path, n1, S_FULL, ddl=DDL_DUP, **nd_args)
        no2, _, on2 = _leg(bin_path, n2, S_FULL, ddl=DDL_DUP, **nd_args)
        rel1 = judge_schema_invariance(o1, o2)[0]
        rel2 = judge_schema_invariance(on1, on2)[0]
        p = ok1 and ok2 and no1 and no2 and rel1 and rel2
        return _make_mt(n, "RI-05", "MT-08 分组键透传（非限定分组键与合法限定视图一致）", p,
                        f"agg_pair=({ok1},{ok2},rel={rel1}) nonagg_pair=({no1},{no2},rel={rel2})",
                        {"base": ok1 and no1, "mut": ok2 and no2, "relation": rel1 and rel2},
                        {"agg_unqual": _ok_obs_meta(o1), "agg_qual": _ok_obs_meta(o2), "nonagg_unqual": _ok_obs_meta(on1), "nonagg_qual": _ok_obs_meta(on2)})

    if n == 9:
        s_a = "from a = t\nselect {id = a.id, amount = a.amount}\nappend (from b = t | select {id = b.id, amount = b.amount})\nselect {id, amount}\n"
        s_b = "from alpha = t\nselect {id = alpha.id, amount = alpha.amount}\nappend (from beta = t | select {id = beta.id, amount = beta.amount})\nselect {id, amount}\n"
        args = dict(expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
                    reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t")
        oka, _, oa = _leg(bin_path, s_a, S_FULL, **args)
        okb, _, ob = _leg(bin_path, s_b, S_FULL, **args)
        exit_a, _, _ = _leg(bin_path, s_a.rsplit("select {id, amount}", 1)[0] + "select {a.id}\n", S_FULL,
                            expected_status="error", expected_diagnostic="undefined_ident")
        exit_b, _, _ = _leg(bin_path, s_b.rsplit("select {id, amount}", 1)[0] + "select {alpha.id}\n", S_FULL,
                            expected_status="error", expected_diagnostic="undefined_ident")
        inv = judge_schema_invariance(oa, ob)[0]
        p = oka and okb and inv and exit_a and exit_b
        return _make_mt(n, "RI-07", "MT-09 集合左右别名变形不影响输出值与旧限定符退出", p,
                        f"oka={oka} okb={okb} inv={inv} old_a_exit={exit_a} old_alpha_exit={exit_b}",
                        {"base": oka, "mut": okb, "relation": bool(inv and exit_a and exit_b)}, {})

    if n == 10:
        sel = "select {id, amount, dept}\n"
        src_a = "from t\n" + sel
        src_b = "from t\n" + sel + "append (\n  from t\n" + sel + ")\nselect {id, amount, dept}\n"
        ok_a, _, oa = _leg(bin_path, src_a, S_FULL, ddl=DDL_DUP, expected_columns=["id", "amount", "dept"],
                           reference_sql="SELECT id, amount, dept FROM t")
        ok_b, _, ob = _leg(bin_path, src_b, S_FULL, ddl=DDL_DUP, expected_columns=["id", "amount", "dept"],
                           reference_sql="SELECT id, amount, dept FROM t UNION ALL SELECT id, amount, dept FROM t")
        ba = Counter(tuple(r) for r in oa["sqlite"]["rows"]) if oa.get("sqlite", {}).get("ok") else Counter()
        bb = Counter(tuple(r) for r in ob["sqlite"]["rows"]) if ob.get("sqlite", {}).get("ok") else Counter()
        rel = bb == (ba + ba) and len(ob["sqlite"]["rows"]) == 2 * len(oa["sqlite"]["rows"])
        null_a = sum(1 for r in oa["sqlite"]["rows"] if r[1] is None)
        null_b = sum(1 for r in ob["sqlite"]["rows"] if r[1] is None)
        p = ok_a and ok_b and rel and null_b == 2 * null_a
        return _make_mt(n, "RI-07", "MT-10 append 重复关系：每行 multiplicity 恰好两倍（含 NULL）", p,
                        f"ok_a={ok_a} ok_b={ok_b} doubled_bag={rel} rows {len(oa['sqlite']['rows'])}->{len(ob['sqlite']['rows'])} nulls {null_a}->{null_b}",
                        {"base": ok_a, "mut": ok_b, "relation": bool(rel and null_b == 2 * null_a)},
                        {"base_rows": len(oa["sqlite"]["rows"]), "append_rows": len(ob["sqlite"]["rows"]), "base_nulls": null_a, "append_nulls": null_b})

    if n == 11:
        letq = "let q = (\n  from t\n  loop (filter false)\n)\n\n"
        oka, _, oa = _leg(bin_path, "from t\nloop (filter false)\nselect {id, amount}\n", S_FULL,
                          expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
                          reference_sql="SELECT id, amount FROM t")
        okb, _, ob = _leg(bin_path, letq + "from x = q\nselect {x.id, x.amount}\n", S_FULL,
                          expected_columns=["id", "amount"], expected_rows=[[1, 9], [2, 2]],
                          reference_sql="SELECT id, amount FROM t")
        old_t_exit, _, _ = _leg(bin_path, letq + "from x = q\nselect {t.amount}\n", S_FULL,
                                expected_status="error", expected_diagnostic="undefined_ident")
        let_s = "let q = (\n  from t\n  select {id, amount}\n  append (from t | select {id, amount})\n)\n\n"
        ok_s1, _, os1 = _leg(bin_path, "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {id, amount}\n",
                             S_FULL, expected_columns=["id", "amount"],
                             expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
                             reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t")
        ok_s2, _, os2 = _leg(bin_path, let_s + "from x = q\nselect {x.id, x.amount}\n", S_FULL,
                             expected_columns=["id", "amount"],
                             expected_rows=[[1, 9], [2, 2], [1, 9], [2, 2]],
                             reference_sql="SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t")
        inv_l = judge_schema_invariance(oa, ob)[0]
        inv_s = judge_schema_invariance(os1, os2)[0]
        p = oka and okb and old_t_exit and ok_s1 and ok_s2 and inv_l and inv_s
        return _make_mt(n, "RI-06", "MT-11 LOOP/SETOP 后经 x 限定访问等价且旧别名不复活", p,
                        f"loop_eq=({oka},{okb},{inv_l}) setop_eq=({ok_s1},{ok_s2},{inv_s}) old_t_still_exit={old_t_exit}",
                        {"base": oka and ok_s1, "mut": okb and ok_s2, "relation": bool(inv_l and inv_s and old_t_exit)}, {})

    if n == 12:
        base_src = "from t\nloop (filter false)\nselect {amount}\n"
        open_src = "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n"
        b_ok, _, bo = _leg(bin_path, base_src, S_T3, expected_columns=["amount"], expected_rows=[[9], [2]],
                           reference_sql="SELECT amount FROM t")
        o_ok, _, oo = _leg(bin_path, open_src, S_T3, expected_status="error", expected_diagnostic="ambiguous_column")
        u_no_amt_src = "from t\nloop (filter false)\njoin u (this.id == u.k)\nselect {amount}\n"
        u_ok, _, uo = _leg(bin_path, u_no_amt_src, S_T3_UNOAMT, ddl=DDL_U_NO_AMOUNT,
                           expected_columns=["amount"], expected_rows=[[9], [2]],
                           reference_sql="SELECT t.amount FROM t JOIN u ON t.id = u.k")
        rel = b_ok and (bo["sqlite"]["rows"] == [[9], [2]]) and u_ok and o_ok
        p = b_ok and o_ok and u_ok and rel
        return _make_mt(n, "RI-06", "MT-12 新 OPEN 来源隔离：旧字段未解析过新 wildcard 时不遮蔽", p,
                        f"base_ok={b_ok} new_open_ambig={o_ok} closed_u_unique={u_ok}",
                        {"base": b_ok, "mut": o_ok, "relation": bool(rel)}, {})

    if n == 13:
        # 1 & 2: join left/right amount perturbation with join keys unchanged.
        ddl_l = DDL_BASE.replace("(1, 9, 7)", "(1, 109, 7)")
        ddl_r = DDL_BASE.replace("INSERT INTO u VALUES (1, 90), (2, 20);", "INSERT INTO u VALUES (1, 190), (2, 20);")
        j_src = "from t\njoin u (t.id == u.k)\nselect {l = t.amount, r = u.amount}\n"
        j_cols = ["l", "r"]
        ok_j0, _, oj0 = _leg(bin_path, j_src, S_FULL, ddl=DDL_BASE, expected_columns=j_cols,
                             reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k")
        ok_jl, _, ojl = _leg(bin_path, j_src, S_FULL, ddl=ddl_l, expected_columns=j_cols, expected_rows=[[109, 90], [2, 20]],
                             reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k")
        ok_jr, _, ojr = _leg(bin_path, j_src, S_FULL, ddl=ddl_r, expected_columns=j_cols, expected_rows=[[9, 190], [2, 20]],
                             reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k")
        left_only = Counter(tuple([r[0]]) for r in ojl["sqlite"]["rows"]) != Counter(tuple([r[0]]) for r in oj0["sqlite"]["rows"]) and \
            Counter(tuple([r[1]]) for r in ojl["sqlite"]["rows"]) == Counter(tuple([r[1]]) for r in oj0["sqlite"]["rows"])
        right_only = Counter(tuple([r[1]]) for r in ojr["sqlite"]["rows"]) != Counter(tuple([r[1]]) for r in oj0["sqlite"]["rows"]) and \
            Counter(tuple([r[0]]) for r in ojr["sqlite"]["rows"]) == Counter(tuple([r[0]]) for r in oj0["sqlite"]["rows"])

        # 3: aggregate input perturbation verified against pure-Python sum and SQL.
        a_src = "from t\ngroup dept (\n  aggregate {total = sum amount}\n)\nselect {dept, total}\n"
        ddl_agg2 = DDL_DUP.replace("(3, 5, 7)", "(3, 11, 7)")

        def py_group_sum(sql_amounts: list[tuple[int, int | None, int]]) -> list[list[int]]:
            groups: dict[int, list[int]] = {}
            for _id, amt, d in sql_amounts:
                groups.setdefault(d, []).append(amt)  # type: ignore[arg-type]
            out = []
            for d in sorted(groups):
                vals = [v for v in groups[d] if v is not None]
                out.append([d, sum(vals) if vals else 0])
            return out

        rows_py1 = py_group_sum([(1, 9, 7), (2, 2, 8), (3, 5, 7), (4, None, 7), (5, 11, 8)])
        rows_py2 = py_group_sum([(1, 9, 7), (2, 2, 8), (3, 11, 7), (4, None, 7), (5, 11, 8)])
        ok_a0, _, oa0 = _leg(bin_path, a_src, S_FULL, ddl=DDL_DUP, expected_columns=["dept", "total"],
                             expected_rows=rows_py1, reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept")
        ok_a2, _, oa2 = _leg(bin_path, a_src, S_FULL, ddl=ddl_agg2, expected_columns=["dept", "total"],
                             expected_rows=rows_py2, reference_sql="SELECT dept, COALESCE(SUM(amount), 0) AS total FROM t GROUP BY dept")

        # 4: recursion initial value perturbation verified by Python loop simulation.
        def py_recurse(n_start: int) -> list[list[int]]:
            # Recursive CTE: anchor (initial) rows are part of the result along
            # with successive step rows, then the post-loop filter applies.
            seq = [n_start]
            n = n_start
            while n < 10:
                n = n + 1
                seq.append(n)
            return [[x] for x in seq if x >= 6]

        rec_tpl = "from [{n = %d}]\nloop (\n  filter n < 10\n  select {n = n + 1}\n)\nfilter n >= 6\nselect {n}\n"
        ok_r1, _, or1 = _leg(bin_path, rec_tpl % 1, S0, expected_columns=["n"], expected_rows=py_recurse(1),
                             reference_sql="WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r WHERE n < 10) SELECT n FROM r WHERE n >= 6")
        ok_r6, _, or6 = _leg(bin_path, rec_tpl % 8, S0, expected_columns=["n"], expected_rows=py_recurse(8),
                             reference_sql="WITH RECURSIVE r(n) AS (SELECT 8 UNION ALL SELECT n + 1 FROM r WHERE n < 10) SELECT n FROM r WHERE n >= 6")

        rec_rel = py_recurse(1) != py_recurse(8) and _rows_match(or1["sqlite"]["rows"], py_recurse(1), False) and _rows_match(or6["sqlite"]["rows"], py_recurse(8), False)
        legs_ok = all([ok_j0, ok_jl, ok_jr, ok_a0, ok_a2, ok_r1, ok_r6])
        rel_ok = bool(left_only and right_only and ok_a0 and ok_a2 and _rows_match(oa0["sqlite"]["rows"], rows_py1, False)
                      and _rows_match(oa2["sqlite"]["rows"], rows_py2, False) and rec_rel)
        p = legs_ok and rel_ok
        return _make_mt(n, "RI-06", "MT-13 输入值扰动（左 amount / 右 amount / 聚合输入 / 递归初始值）", p,
                        f"legs_ok={legs_ok} rel_ok={rel_ok} (left_only={left_only}, right_only={right_only}, py_agg={rows_py1}->{rows_py2}, py_rec={py_recurse(1)}->{py_recurse(8)})",
                        {"base": ok_j0 and ok_a0 and ok_r1, "mut": ok_jl and ok_jr and ok_a2 and ok_r6, "relation": rel_ok},
                        {"py_agg_expected": [rows_py1, rows_py2], "py_rec_expected": [py_recurse(1), py_recurse(8)]})

    if n == 14:
        j_src = "from t\njoin u (t.id == u.k)\nselect {l = t.amount, r = u.amount}\n"
        srcs_u = [
            {"index": 0, "table_paths": [["t"]], "role_only_direct": True},
            {"index": 1, "table_paths": [["u"]], "role_only_direct": True},
        ]
        ok1, d1, o1 = _leg(
            bin_path, j_src, S_T3_U, ddl=DDL_EQUAL_VALUES,
            expected_columns=["l", "r"], expected_rows=[[50, 50], [50, 50]],
            reference_sql="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
            expected_sources=srcs_u,
        )
        self_src = "from a = t\njoin b = t (a.id == b.id)\nselect {l = a.amount, r = b.amount}\n"
        srcs_alias = [
            {"index": 0, "table_paths": [["t"]], "table_aliases": ["a"], "role_only_direct": True},
            {"index": 1, "table_paths": [["t"]], "table_aliases": ["b"], "role_only_direct": True},
        ]
        ok2, d2, o2 = _leg(
            bin_path, self_src, S_T3, ddl=DDL_EQUAL_VALUES,
            expected_columns=["l", "r"], expected_rows=[[50, 50], [50, 50]],
            reference_sql="SELECT a.amount AS l, b.amount AS r FROM t a JOIN t b ON a.id = b.id",
            expected_sources=srcs_alias,
        )
        # RQ instance identity: trace final select column CIDs -> compute expr
        # column_ref -> defining table instance (name and instance id) in RQ.
        rq_alias_match = False
        rq_trace: dict[str, Any] = {}
        try:
            rel = o2["rq"]["relation"]
            cid_to_inst: dict[int, tuple[Any, str | None]] = {}
            def collect_inst_cids(node: Any) -> None:
                for d in _walk_dicts(node):
                    if isinstance(d.get("columns"), list) and isinstance(d.get("id"), int) and isinstance(d.get("source"), int):
                        inst_id = d["id"]
                        alias = d.get("name")
                        for cc in d["columns"]:
                            if isinstance(cc, dict) and isinstance(cc.get("cid"), int):
                                cid_to_inst[cc["cid"]] = (inst_id, alias)
            collect_inst_cids(rel)
            transforms = rel.get("transforms") or []
            sel_tr = transforms[-1] if transforms and transforms[-1].get("kind") == "select" else None
            if sel_tr and isinstance(sel_tr.get("columns"), list):
                final_cids = sel_tr["columns"]
                targets = []
                for fc in final_cids:
                    found_alias = None
                    # find defining compute for fc or direct cid
                    for d in _walk_dicts(rel):
                        if _is_compute_def(d) and d.get("id") == fc and isinstance(d.get("expr"), dict) and d["expr"].get("kind") == "column_ref":
                            ref_cid = d["expr"]["id"]
                            found_alias = cid_to_inst.get(ref_cid)
                            break
                    if found_alias is None:
                        found_alias = cid_to_inst.get(fc)
                    targets.append(found_alias)
                if len(targets) == 2 and all(t is not None for t in targets):
                    rq_trace = {"targets": targets}
                    rq_alias_match = targets[0][1] == "a" and targets[1][1] == "b" and targets[0][0] != targets[1][0]
        except Exception as exc:
            rq_alias_match = False
            rq_trace = {"error": str(exc)}
        p = ok1 and ok2 and rq_alias_match
        return _make_mt(n, "RI-04", "MT-14 相同值不同实例：值无法区分时由真实 lineage/RQ 实例来源区分", p,
                        f"t_vs_u_lineage={ok1} self_join_alias_lineage={ok2} rq_instance_trace_match={rq_alias_match} {rq_trace} | {d1} | {d2}",
                        {"base": ok1, "mut": ok2, "relation": rq_alias_match},
                        {"lineage_sources": _direct_table_paths(o1), "self_join_rq_instance_trace": rq_trace})

    raise ValueError(f"unknown MT number {n}")


# ---------------------------------------------------------------------------
# Positive controls and FI-5B-01..12 fault injections (shared judge)
# ---------------------------------------------------------------------------


def _cid_positions(node: Any, parent: Any = None):
    """Yield (container, key) pairs for every CID-bearing position in RQ JSON."""
    if isinstance(node, dict):
        for k, v in list(node.items()):
            if k == "cid" and isinstance(v, int):
                yield node, k
            elif k == "id" and node.get("kind") == "column_ref" and isinstance(v, int):
                yield node, k
            elif k == "id" and _is_compute_def(node) and isinstance(v, int):
                yield node, k
            elif k == "id" and "origin" in node and isinstance(v, int):
                yield node, k
            elif k in ("initial", "step") and node.get("kind") == "loop_col" and isinstance(v, int):
                yield node, k
            elif k == "column" and "direction" in node and isinstance(v, int):
                yield node, k
            elif k == "columns" and node.get("kind") == "select" and isinstance(v, list):
                for idx, item in enumerate(v):
                    if isinstance(item, int):
                        yield v, idx
            elif k == "partition" and isinstance(v, list):
                for idx, item in enumerate(v):
                    if isinstance(item, int):
                        yield v, idx
            elif k == "compute" and isinstance(v, list):
                for idx, item in enumerate(v):
                    if isinstance(item, int):
                        yield v, idx
            else:
                yield from _cid_positions(v, node)
    elif isinstance(node, list):
        for item in node:
            yield from _cid_positions(item, node)


def remap_cids(rq: dict[str, Any], mapping: dict[int, int]) -> dict[str, Any]:
    out = copy.deepcopy(rq)
    for container, key in _cid_positions(out):
        old = container[key]
        if old not in mapping:
            raise ValueError(f"CID {old} missing from renumber mapping")
        container[key] = mapping[old]
    return out


def _shift_refs_only(rq: dict[str, Any], offset: int) -> dict[str, Any]:
    out = copy.deepcopy(rq)
    for d in _walk_dicts(out):
        if d.get("kind") == "column_ref" and isinstance(d.get("id"), int):
            d["id"] = d["id"] + offset
    return out


def _mini_spec_from_kwargs(**kw: Any) -> dict[str, Any]:
    d = {
        "expected_status": kw.get("expected_status", "ok"),
        "expected_diagnostic": kw.get("expected_diagnostic"),
        "expected_columns": kw.get("expected_columns"),
        "expected_rows": kw.get("expected_rows"),
        "reference_sql": kw.get("reference_sql"),
        "expected_sources": kw.get("expected_sources"),
        "ordered": False,
    }
    return d


def run_positive_controls(
    bin_path: str, specs_by_id: dict[str, dict[str, Any]]
) -> list[R5BResult]:
    out: list[R5BResult] = []
    # POS-01: correct RI-06 ambiguity diagnosis accepted by judge (FI-5B-01 positive control).
    spec = specs_by_id["R5B-L02"]
    ok, d, checks = _judge_single(spec, collect_observation(bin_path, spec["source"], spec["schema"], spec["ddl"]))
    out.append(R5BResult("R5B-POS-01", "positive_controls", "RI-06", ok,
                         f"correct RI-06 ambiguity diagnosis accepted by judge: {d}", {"judge_accept": ok},
                         {"role": "FI-5B-01 positive control"}))
    # POS-02: non-empty recursion real output accepted by judge (FI-5B-12 positive control).
    spec16 = specs_by_id["R5B-L16"]
    obs16 = collect_observation(bin_path, spec16["source"], spec16["schema"], spec16["ddl"], spec16["reference_sql"])
    ok2, d2, _ = _judge_single(spec16, obs16)
    out.append(R5BResult("R5B-POS-02", "positive_controls", "RI-06", ok2,
                         f"non-empty recursion output accepted: {d2}", {"judge_accept": ok2},
                         {"role": "FI-5B-12 positive control", "obs": _ok_obs_meta(obs16)}))
    # POS-03: alias replacement + consistent CID renumbering invariance.
    alias_ok, alias_detail, renum_ok, renum_detail = _check_alias_and_renumber(bin_path)
    p3 = alias_ok and renum_ok
    out.append(R5BResult("R5B-POS-03", "positive_controls", "RI-04", p3,
                         f"{alias_detail} | {renum_detail}", {"alias_invariance": alias_ok, "cid_renumber_invariance": renum_ok},
                         {"role": "FI-5B-11 positive control"}))
    return out


def _check_alias_and_renumber(bin_path: str) -> tuple[bool, str, bool, str]:
    s_a = "from a = t\njoin b = u (a.id == b.k)\nselect {x = a.amount, y = b.amount}\n"
    s_b = "from alpha = t\njoin beta = u (alpha.id == beta.k)\nselect {x = alpha.amount, y = beta.amount}\n"
    exp = _mini_spec_from_kwargs(
        expected_columns=["x", "y"], expected_rows=[[9, 90], [2, 20]],
        reference_sql="SELECT t.amount AS x, u.amount AS y FROM t JOIN u ON t.id = u.k",
        expected_sources=[
            {"index": 0, "table_paths": [["t"]], "role_only_direct": True},
            {"index": 1, "table_paths": [["u"]], "role_only_direct": True},
        ],
    )
    oka, da, oa = _leg(bin_path, s_a, S_T3_U, expected_columns=exp["expected_columns"], expected_rows=exp["expected_rows"],
                       reference_sql=exp["reference_sql"], expected_sources=exp["expected_sources"])
    okb, db_, ob = _leg(bin_path, s_b, S_T3_U, expected_columns=exp["expected_columns"], expected_rows=exp["expected_rows"],
                        reference_sql=exp["reference_sql"], expected_sources=exp["expected_sources"])
    same_paths = _direct_table_paths(oa) == _direct_table_paths(ob)
    alias_ok = bool(oka and okb and same_paths)
    alias_detail = f"alias replacement oka={oka} okb={okb} same_table_paths={same_paths} ({da}; {db_})"

    rq = oa.get("rq") or {}
    domain = sorted({pos_container[key] for pos_container, key in _cid_positions(rq)})
    mapping = {c: 100000 + i for i, c in enumerate(domain)}
    try:
        rq2 = remap_cids(rq, mapping)
        inv = {v: k for k, v in mapping.items()}
        roundtrip = remap_cids(rq2, inv) == rq
        cid_vals_after = [container[k] for container, k in _cid_positions(rq2)]
        leftover = [v for v in cid_vals_after if v < 100000]
        st_ok, st_reason = check_rq_structure(rq2, exp["expected_columns"])
        bad_rq = _shift_refs_only(rq, 100000)
        bad_ok, bad_reason = check_rq_structure(bad_rq, exp["expected_columns"])
        renum_ok = bool(domain and roundtrip and not leftover and st_ok and not bad_ok)
        renum_detail = (
            f"CID count={len(domain)} roundtrip={roundtrip} leftover_unshifted={len(leftover)} "
            f"renumbered_structure_ok={st_ok} ({st_reason}); inconsistent_refs_rejected={not bad_ok} ({bad_reason})"
        )
    except Exception as exc:
        renum_ok = False
        renum_detail = f"renumber exception: {type(exc).__name__}: {exc}"
    return alias_ok, alias_detail, renum_ok, renum_detail


def _four_step(
    spec: dict[str, Any],
    base_obs: dict[str, Any],
    mutate_fn: Callable[[dict[str, Any]], dict[str, Any]],
) -> dict[str, Any]:
    before_snapshot = copy.deepcopy(base_obs)
    base_ok, base_detail, _ = judge_semantic(spec, base_obs)
    mut_obs = mutate_fn(copy.deepcopy(base_obs))
    injection_applied = mut_obs != base_obs
    mut_pass, mut_detail, mut_checks = judge_semantic(spec, mut_obs)
    restored_ok, rest_detail, _ = judge_semantic(spec, base_obs)
    preserved = base_obs == before_snapshot
    return {
        "passed": bool(base_ok and injection_applied and not mut_pass and restored_ok and preserved),
        "baseline_ok": bool(base_ok),
        "baseline_detail": base_detail[:400],
        "injection_applied": bool(injection_applied),
        "mutated_rejected": not mut_pass,
        "mutated_failed_checks": [k for k, v in mut_checks.items() if not v],
        "mutated_judge_reason": mut_detail[:500],
        "restored_ok": bool(restored_ok),
        "original_obs_preserved": preserved,
        "before_sqlite": (base_obs.get("sqlite") or {}).get("rows"),
        "after_sqlite": (mut_obs.get("sqlite") or {}).get("rows") if isinstance(mut_obs, dict) else None,
        "before_rc": base_obs.get("compile_rc"),
        "after_rc": mut_obs.get("compile_rc") if isinstance(mut_obs, dict) else None,
        "after_diag_code": mut_obs.get("diagnostic_code") if isinstance(mut_obs, dict) else None,
    }


def _sql_invariance_pair_step(
    base_a: dict[str, Any],
    base_b: dict[str, Any],
    mut_b: dict[str, Any],
) -> dict[str, Any]:
    base_ok, base_r = judge_schema_invariance(base_a, base_b)
    mut_pass, mut_r = judge_schema_invariance(base_a, mut_b)
    rest_ok, rest_r = judge_schema_invariance(base_a, base_b)
    return {
        "passed": bool(base_ok and not mut_pass and rest_ok),
        "baseline_ok": base_ok,
        "baseline_detail": base_r,
        "mutated_rejected": not mut_pass,
        "mutated_judge_reason": mut_r,
        "restored_ok": rest_ok,
        "original_obs_preserved": True,
        "before_sqlite": (base_a.get("sqlite") or {}).get("rows"),
        "after_sqlite": (mut_b.get("sqlite") or {}).get("rows") if isinstance(mut_b, dict) else None,
        "before_rc": base_a.get("compile_rc"),
        "after_rc": mut_b.get("compile_rc") if isinstance(mut_b, dict) else None,
        "after_diag_code": mut_b.get("diagnostic_code") if isinstance(mut_b, dict) else None,
    }


def run_fault_injections(
    bin_path: str, specs_by_id: dict[str, dict[str, Any]]
) -> tuple[list[R5BResult], list[dict[str, Any]]]:
    results: list[R5BResult] = []
    rows_for_report: list[dict[str, Any]] = []
    # FI targets each case's main formal contract; variant sweeps are covered
    # in their own permanent-regression runs. Using a shallow copy with empty
    # variants avoids requiring variant observations inside _four_step.
    specs_by_id = {
        k: {**v, "variants": []} for k, v in specs_by_id.items()
    }

    hist_bin_p = REPO_ROOT / FROZEN_R5A_R2_REL
    hist_bin = str(hist_bin_p) if hist_bin_p.is_file() else None
    hist_bin_sha = sha256_file(hist_bin_p) if hist_bin_p.is_file() else None

    def add_fi(
        n: int,
        target_desc: str,
        record: dict[str, Any],
        ri_group: str,
        extra_meta: dict[str, Any] | None = None,
        outcome: str | None = None,
        historical_dependency: bool = False,
    ) -> None:
        cid = f"R5B-FI-5B-{n:02d}"
        final_outcome = outcome or ("pass" if bool(record["passed"]) else "fail")
        passed = bool(record["passed"]) and final_outcome == "pass"
        record["outcome"] = final_outcome
        checks = {
            "baseline_ok": bool(record.get("baseline_ok")),
            "mutated_rejected": bool(record.get("mutated_rejected", True)),
            "restored_ok": bool(record.get("restored_ok")),
            "original_obs_preserved": bool(record.get("original_obs_preserved", True)),
            "injection_applied": bool(record.get("injection_applied", True)),
            "outcome_pass": final_outcome == "pass",
        }
        if "positive_control_ok" in record:
            checks["positive_control_ok"] = bool(record["positive_control_ok"])
        meta = {
            "injection": record,
            "historical_dependency": bool(historical_dependency),
            "historical_outcome": final_outcome,
            **(extra_meta or {}),
        }
        r = R5BResult(
            cid, "negative_injections", ri_group, bool(passed),
            f"{target_desc}: baseline_ok={record.get('baseline_ok')} mutated_rejected={record.get('mutated_rejected')} "
            f"injection_applied={record.get('injection_applied')} outcome={final_outcome} "
            f"restored_ok={record.get('restored_ok')} | mut_reason={str(record.get('mutated_judge_reason', ''))[:240]}",
            checks,
            {"target_error": target_desc},
            meta,
            outcome=final_outcome,
        )
        results.append(r)
        rows_for_report.append({
            "id": cid,
            "fi_id": f"FI-5B-{n:02d}",
            "target_error": target_desc,
            "old_or_injected_observation": {
                "before_rc": record.get("before_rc"),
                "after_rc": record.get("after_rc"),
                "after_diag_code": record.get("after_diag_code"),
                "before_sqlite_rows": record.get("before_sqlite"),
                "after_sqlite_rows": record.get("after_sqlite"),
            },
            "judge_result": {
                "mutated_rejected": record.get("mutated_rejected"),
                "mutated_failed_checks": record.get("mutated_failed_checks"),
                "judge_reason": record.get("mutated_judge_reason"),
            },
            "positive_restore": {
                "baseline_ok": record.get("baseline_ok"),
                "restored_ok": record.get("restored_ok"),
                "original_obs_preserved": record.get("original_obs_preserved"),
            },
            "outcome": final_outcome,
            "passed": bool(passed),
        })

    # FI-5B-01: correct RI-06 ambiguity diagnosis should pass (positive control
    # and ability to distinguish historical wrong acceptance). Historical
    # observation is validated before it may count as evidence.
    s02 = specs_by_id["R5B-L02"]
    obs02 = collect_observation(bin_path, s02["source"], s02["schema"], s02["ddl"])
    pos_ok, pos_d, _ = judge_semantic(s02, obs02)
    hist_obs_02: dict[str, Any] = {}
    if hist_bin is None or hist_bin_sha is None:
        hist_precheck_01 = evaluate_historical_wrong_success(
            None, s02, expected_sha256=FROZEN_R5A_R2_SHA256, actual_sha256=None
        )
    elif hist_bin_sha != FROZEN_R5A_R2_SHA256:
        hist_precheck_01 = evaluate_historical_wrong_success(
            None, s02, expected_sha256=FROZEN_R5A_R2_SHA256, actual_sha256=hist_bin_sha
        )
    else:
        hist_obs_02 = collect_observation(
            hist_bin, s02["source"], s02["schema"], s02["ddl"]
        )
        hist_precheck_01 = evaluate_historical_wrong_success(
            hist_obs_02, s02,
            expected_sha256=FROZEN_R5A_R2_SHA256, actual_sha256=hist_bin_sha,
        )
    hist_pass, hist_d, _ = judge_semantic(s02, hist_obs_02) if hist_obs_02 else (False, "historical observation not run", {})
    hist_real_valid = bool(hist_precheck_01.get("ok"))
    rec01 = {
        "baseline_ok": bool(pos_ok),
        "positive_control_ok": bool(pos_ok),
        "injection_applied": bool(hist_real_valid and hist_obs_02 and hist_obs_02 != obs02),
        "mutated_rejected": bool(hist_real_valid and not hist_pass),
        "mutated_judge_reason": (
            f"positive control: {pos_d[:160]}; historical precheck={hist_precheck_01.get('status')}: "
            f"{hist_precheck_01.get('reason')}; historical wrong obs verdict: {hist_d[:160]}"
        ),
        "restored_ok": bool(pos_ok),
        "original_obs_preserved": True,
        "passed": bool(pos_ok and hist_real_valid and hist_obs_02 and hist_obs_02 != obs02 and not hist_pass),
        "before_rc": obs02.get("compile_rc"),
        "after_rc": hist_obs_02.get("compile_rc"),
        "before_sqlite": None,
        "after_sqlite": (hist_obs_02.get("sqlite") or {}).get("rows"),
        "historical_observation_precheck": hist_precheck_01,
    }
    outcome01, _ = _historical_final_outcome(hist_precheck_01, rec01)
    add_fi(
        1, "正确 RI-06 歧义诊断应通过（正控制）且同一判定器拒绝历史错误成功", rec01, "RI-06",
        {"historical_r5a_r2_sha256": hist_bin_sha,
         "historical_r5a_r2_expected_sha256": FROZEN_R5A_R2_SHA256,
         "historical_obs_was_wrong_success": hist_real_valid,
         "historical_obs_was_correct_diagnostic": bool(hist_precheck_01.get("status") == "fail"),
         "historical_obs_status": hist_precheck_01.get("status"),
         "historical_obs_reason": hist_precheck_01.get("reason"),
         "historical_real_execution": bool(hist_precheck_01.get("status") in ("valid", "fail"))},
        outcome=outcome01, historical_dependency=True,
    )

    # FI-5B-02: replace ambiguous outcome with real historical R5A-R2 successful observation.
    l02_mini = _mini_spec_from_kwargs(expected_status="error", expected_diagnostic="ambiguous_column")
    if hist_real_valid and hist_obs_02:
        rec02 = _four_step(l02_mini, obs02, lambda _m: copy.deepcopy(hist_obs_02))
    else:
        base_ok02, base_d02, _ = judge_semantic(l02_mini, obs02)
        rec02 = {
            "passed": False,
            "baseline_ok": bool(base_ok02),
            "baseline_detail": base_d02[:400],
            "injection_applied": False,
            "mutated_rejected": False,
            "mutated_failed_checks": [],
            "mutated_judge_reason": (
                f"historical observation precheck {hist_precheck_01.get('status')}: "
                f"{hist_precheck_01.get('reason')}"
            ),
            "restored_ok": bool(base_ok02),
            "original_obs_preserved": True,
            "before_rc": obs02.get("compile_rc"),
            "after_rc": hist_obs_02.get("compile_rc") if hist_obs_02 else None,
            "before_sqlite": None,
            "after_sqlite": (hist_obs_02.get("sqlite") or {}).get("rows") if hist_obs_02 else None,
        }
    rec02["historical_observation_precheck"] = hist_precheck_01
    rec02["historical_bin_sha256"] = hist_bin_sha
    rec02["historical_expected_sha256"] = FROZEN_R5A_R2_SHA256
    rec02["historical_real_sql"] = hist_obs_02.get("sql") if hist_obs_02 else None
    rec02["historical_obs_was_wrong_success"] = hist_real_valid
    outcome02, _ = _historical_final_outcome(hist_precheck_01, rec02)
    # Store the REAL failed R5BResult produced by judging the historical wrong observation
    # so summarize_round5b can prove a single error observation flips overall suite failure.
    extra_meta02: dict[str, Any] = {
        "historical_r5a_r2_sha256": hist_bin_sha,
        "historical_obs_was_wrong_success": hist_real_valid,
        "historical_obs_status": hist_precheck_01.get("status"),
        "historical_obs_reason": hist_precheck_01.get("reason"),
        "historical_real_execution": bool(
            hist_precheck_01.get("status") in ("valid", "fail")
        ),
        "historical_observation_precheck": hist_precheck_01,
    }
    if hist_real_valid and hist_obs_02:
        hist_failed_j = judge_semantic(s02, hist_obs_02)[0]
        hist_failed_res = R5BResult(
            "R5B-ORIG-07", "original_14", "RI-06", bool(hist_failed_j),
            f"historical R5A-R2 real response judged against formal RI-06-loop contract: {hist_d[:300]}",
            {"diagnostic": bool(hist_failed_j)}, {"expected_diagnostic": "ambiguous_column"},
            {"origin": "FI-5B-02 real historical wrong response"},
        )
        extra_meta02["historical_failed_formal_result"] = hist_failed_res.to_json()
    add_fi(
        2, "将应当歧义的结果替换为历史 R5A-R2 真实成功观测", rec02, "RI-06",
        extra_meta02, outcome=outcome02, historical_dependency=True,
    )

    # FI-5B-03: replace allowed u.amount with LOOP-left amount (values AND provenance).
    s07 = specs_by_id["R5B-L07"]
    obs07 = collect_observation(bin_path, s07["source"], s07["schema"], s07["ddl"], s07["reference_sql"])
    loop_left_src = "from t\nloop (filter false)\nselect {amount}\n"
    loop_left_obs = collect_observation(bin_path, loop_left_src, s07["schema"], s07["ddl"])
    rec03a = _four_step(s07, obs07, lambda m: _replace_sqlite_rows(m, (loop_left_obs.get("sqlite") or {}).get("rows", [])))
    rec03b = _four_step(s07, obs07, lambda m: _replace_lineage_from(m, loop_left_obs))
    rec03 = {
        "passed": rec03a["passed"] and rec03b["passed"],
        "baseline_ok": rec03a["baseline_ok"] and rec03b["baseline_ok"],
        "mutated_rejected": rec03a["mutated_rejected"] and rec03b["mutated_rejected"],
        "restored_ok": rec03a["restored_ok"] and rec03b["restored_ok"],
        "original_obs_preserved": rec03a["original_obs_preserved"] and rec03b["original_obs_preserved"],
        "value_swap_reason": rec03a["mutated_judge_reason"],
        "lineage_swap_reason": rec03b["mutated_judge_reason"],
        "mutated_judge_reason": f"value_swap[{rec03a['mutated_judge_reason'][:180]}] | lineage_swap[{rec03b['mutated_judge_reason'][:180]}]",
        "mutated_failed_checks": sorted(set(rec03a["mutated_failed_checks"] + rec03b["mutated_failed_checks"])),
        "before_rc": rec03a["before_rc"], "after_rc": rec03a["after_rc"],
        "before_sqlite": rec03a["before_sqlite"], "after_sqlite": rec03a["after_sqlite"],
    }
    add_fi(3, "将原本允许的限定 u.amount 错误替换为 LOOP 左侧 amount（值替换与来源替换双重检验）", rec03, "RI-06")

    # FI-5B-04: restore exited t qualifier as a successful output.
    s05 = specs_by_id["R5B-L05"]
    obs05 = collect_observation(bin_path, s05["source"], s05["schema"], s05["ddl"])
    loop_ok_obs = collect_observation(bin_path, loop_left_src, s05["schema"], s05["ddl"])
    rec04 = _four_step(s05, obs05, lambda _m: loop_ok_obs)
    add_fi(4, "将已经退出的 t 限定实例恢复为成功输出", rec04, "RI-06")

    # FI-5B-05: GROUP wrongly restores original non-group fields.
    s_g05 = specs_by_id["R5B-G05"]
    obs_g05 = collect_observation(bin_path, s_g05["source"], s_g05["schema"], s_g05["ddl"], s_g05["reference_sql"])
    row_level_obs = collect_observation(bin_path, "from t\nselect {id, amount, dept}\n", S_FULL, s_g05["ddl"])
    rec05 = _four_step(s_g05, obs_g05, lambda _m: row_level_obs)
    add_fi(5, "GROUP 后错误恢复原始非分组字段", rec05, "RI-05")

    # FI-5B-06: GROUP aggregate replaced by single-row raw field values.
    s_g14 = specs_by_id["R5B-G14"]
    obs_g14 = collect_observation(bin_path, s_g14["source"], s_g14["schema"], s_g14["ddl"], s_g14["reference_sql"])
    unagg_src = "from t\nderive {total = amount}\nselect {dept, total}\n"
    unagg_obs = collect_observation(bin_path, unagg_src, S_FULL, DDL_DUP)
    real_unagg_rows = (unagg_obs.get("sqlite") or {}).get("rows", [])
    first_per_dept: dict[Any, list[Any]] = {}
    for r in real_unagg_rows:
        first_per_dept.setdefault(r[0], r)
    single_row_vals = [first_per_dept[k] for k in sorted(first_per_dept)]
    rec06 = _four_step(s_g14, obs_g14, lambda m: _replace_sqlite_rows(m, single_row_vals))
    add_fi(6, "GROUP 聚合结果使用单行原字段替代 aggregate", rec06, "RI-05")

    # FI-5B-07: append duplicate rows wrongly deduplicated.
    s_s01 = specs_by_id["R5B-S01"]
    obs_s01 = collect_observation(bin_path, s_s01["source"], s_s01["schema"], s_s01["ddl"], s_s01["reference_sql"])
    seen: set[Any] = set()
    dedup_rows = []
    for r in (obs_s01.get("sqlite") or {}).get("rows", []):
        key = tuple(r)
        if key not in seen:
            seen.add(key)
            dedup_rows.append(r)
    rec07 = _four_step(s_s01, obs_s01, lambda m: _replace_sqlite_rows(m, dedup_rows))
    add_fi(7, "append 输出重复行被错误去重", rec07, "RI-07")

    # FI-5B-08: setop output wrongly obtains original table qualifier access.
    s_s04 = specs_by_id["R5B-S04"]
    obs_s04 = collect_observation(bin_path, s_s04["source"], s_s04["schema"], s_s04["ddl"])
    setop_ok_obs = collect_observation(
        bin_path,
        "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {id, amount}\n",
        S_FULL, s_s04["ddl"],
    )
    rec08 = _four_step(s_s04, obs_s04, lambda _m: setop_ok_obs)
    add_fi(8, "集合结果错误获得原表限定访问权", rec08, "RI-07")

    # FI-5B-09: after function rebind, wrongly read pre-overwrite field.
    s_f03 = specs_by_id["R5B-F03"]
    obs_f03 = collect_observation(bin_path, s_f03["source"], s_f03["schema"], s_f03["ddl"], s_f03["reference_sql"])
    pre_overwrite_obs = collect_observation(
        bin_path, "from t\nderive {extra = amount + 5}\nselect {id, amount, extra}\n",
        S_FULL, s_f03["ddl"],
    )
    rec09 = _four_step(s_f03, obs_f03, lambda _m: pre_overwrite_obs)
    add_fi(9, "函数重绑定后错误读取覆盖前字段", rec09, "RI-04")

    # FI-5B-10: unrelated schema causes diagnostic or result change -> must be detected.
    q_amb = "from t\njoin u (t.id == u.k)\nselect {amount}\n"
    _, _, oa_d = _leg(bin_path, q_amb, S_T3, expected_status="error", expected_diagnostic="ambiguous_column")
    _, _, ob_d = _leg(bin_path, q_amb, S_T3_V, expected_status="error", expected_diagnostic="ambiguous_column")
    _, _, wrong_diag_obs = _leg(bin_path, "from t\nloop (filter false)\nselect {t.amount}\n", S_T3,
                                expected_status="error", expected_diagnostic="undefined_ident")
    rec10a = _sql_invariance_pair_step(oa_d, ob_d, wrong_diag_obs)

    q_val = "from t\njoin u (t.id == u.k)\nselect {t.amount}\n"
    _, _, oa_v = _leg(bin_path, q_val, S_T3, expected_columns=["amount"], expected_rows=[[9], [2]],
                      reference_sql="SELECT t.amount FROM t JOIN u ON t.id = u.k")
    _, _, ob_v = _leg(bin_path, q_val, S_T3_V, expected_columns=["amount"], expected_rows=[[9], [2]],
                      reference_sql="SELECT t.amount FROM t JOIN u ON t.id = u.k")
    _, _, wrong_val_obs = _leg(bin_path, "from t\njoin u (t.id == u.k)\nselect {u.amount}\n", S_T3_V,
                               expected_columns=["amount"], expected_rows=[[90], [20]],
                               reference_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k")
    rec10b = _sql_invariance_pair_step(oa_v, ob_v, wrong_val_obs)
    rec10 = {
        "passed": rec10a["passed"] and rec10b["passed"],
        "baseline_ok": rec10a["baseline_ok"] and rec10b["baseline_ok"],
        "mutated_rejected": rec10a["mutated_rejected"] and rec10b["mutated_rejected"],
        "restored_ok": rec10a["restored_ok"] and rec10b["restored_ok"],
        "original_obs_preserved": True,
        "diag_pollution_reason": rec10a["mutated_judge_reason"],
        "value_pollution_reason": rec10b["mutated_judge_reason"],
        "mutated_judge_reason": f"diag_pollution[{rec10a['mutated_judge_reason']}] | value_pollution[{rec10b['mutated_judge_reason']}]",
        "before_rc": rec10a["before_rc"], "after_rc": rec10b["after_rc"],
        "before_sqlite": rec10a["before_sqlite"], "after_sqlite": rec10b["after_sqlite"],
    }
    add_fi(10, "无关 schema 导致诊断或结果变化，必须识别", rec10, "RI-07")

    # FI-5B-11: legal alias replacement and consistent ID renumbering must be allowed.
    alias_ok, alias_detail, renum_ok, renum_detail = _check_alias_and_renumber(bin_path)
    rec11 = {
        "passed": bool(alias_ok and renum_ok),
        "baseline_ok": bool(alias_ok and renum_ok),
        "positive_control_ok": True,
        "mutated_rejected": True,  # positive injection: allowed transformation correctly NOT rejected
        "restored_ok": True,
        "original_obs_preserved": True,
        "mutated_judge_reason": f"allowed positive transform: {alias_detail} | {renum_detail}",
        "before_rc": 0, "after_rc": 0, "before_sqlite": [[9, 90], [2, 20]], "after_sqlite": [[9, 90], [2, 20]],
    }
    add_fi(11, "合法别名替换以及一致 ID 重编号，必须允许（正向注入不误拒）", rec11, "RI-04")

    # FI-5B-12: non-empty recursion correct result passes; deleting recursive rows rejected.
    s_l16 = specs_by_id["R5B-L16"]
    obs_l16 = collect_observation(bin_path, s_l16["source"], s_l16["schema"], s_l16["ddl"], s_l16["reference_sql"])
    rec12 = _four_step(s_l16, obs_l16, lambda m: _drop_partial_rows(m, 2))
    rec12["dropped_row_count"] = 2
    add_fi(12, "正确非空递归结果通过，删除部分递归行后必须拒绝", rec12, "RI-06")

    return results, rows_for_report


def _replace_sqlite_rows(obs: dict[str, Any], new_rows: Any) -> dict[str, Any]:
    sq = obs.get("sqlite")
    if isinstance(sq, dict) and isinstance(new_rows, list):
        sq["rows"] = copy.deepcopy(new_rows)
    return obs


def _replace_lineage_from(obs: dict[str, Any], donor_obs: dict[str, Any]) -> dict[str, Any]:
    obs["lineage"] = copy.deepcopy(donor_obs.get("lineage"))
    det = obs.get("detailed")
    donor_det = donor_obs.get("detailed")
    if isinstance(det, dict) and isinstance(donor_det, dict):
        det["lineage"] = copy.deepcopy(donor_det.get("lineage"))
    return obs


def _drop_partial_rows(obs: dict[str, Any], count: int) -> dict[str, Any]:
    sq = obs.get("sqlite")
    if isinstance(sq, dict) and isinstance(sq.get("rows"), list) and count > 0:
        sq["rows"] = sq["rows"][:-count]
    return obs


# ---------------------------------------------------------------------------
# Orchestration, aggregation, integrity and report payloads
# ---------------------------------------------------------------------------


def run_round5b_all(bin_path: str, compiler: Any = None) -> list[R5BResult]:
    """Run all 5B formal cases against the given CLI binary.

    ``compiler`` is accepted for interface compatibility with the default
    runner and intentionally not used: 5B runs real CLI processes directly so
    compile/resolve/lineage caches never mask cross-entry differences.
    """
    orig_specs, baseline_ev = build_original_14_specs()
    perm_specs = build_permanent_specs()
    specs_by_id = {s["case_id"]: s for s in orig_specs + perm_specs}

    status_by_name = baseline_ev.get("status_by_name") or {}
    probes_by_id = baseline_ev.get("probes") or {}
    for spec in orig_specs:
        orig_name = spec.get("orig_query_name", "")
        spec["orig_historical_status"] = status_by_name.get(orig_name, "unknown")

    results: list[R5BResult] = []
    for spec in orig_specs:
        r = run_semantic_spec(bin_path, spec)
        orig_idx = int(spec["case_id"].rsplit("-", 1)[1])
        bp = probes_by_id.get(f"ORIG14-{orig_idx:02d}") or {}
        bsq = bp.get("sqlite") if isinstance(bp.get("sqlite"), dict) else None
        r.meta["orig_historical_status"] = spec.get("orig_historical_status")
        r.meta["orig_query_name"] = orig_name
        r.meta["orig_case_id"] = spec.get("orig_case_id")
        r.meta["frozen_baseline_evidence"] = {
            "recorded_bin_sha256": baseline_ev.get("bin_sha256"),
            "rc": bp.get("rc"),
            "diagnostic_code": bp.get("diagnostic_code"),
            "sqlite": (
                {"ok": bsq.get("ok"), "cols": bsq.get("cols"), "rows": bsq.get("rows")}
                if bsq else None
            ),
            "sql_present": bool(bp.get("sql")),
        }
        r.meta["contract_zh"] = spec.get("contract_text", "")
        results.append(r)

    for spec in perm_specs:
        results.append(run_semantic_spec(bin_path, spec))

    for n in range(1, 15):
        results.append(run_mt_case(n, bin_path))

    results.extend(run_positive_controls(bin_path, specs_by_id))

    fi_results, _ = run_fault_injections(bin_path, specs_by_id)
    results.extend(fi_results)

    # Round 5B Round 2 independent regression / metamorphic / fault-injection groups.
    r2_reg_specs = build_r2_regression_specs()
    r2_mt_specs = build_r2_metamorphic_specs()
    r2_all_by_id = {
        s["case_id"]: s for s in (r2_reg_specs + r2_mt_specs)
    }
    hist_r5b_bin_p = REPO_ROOT / FROZEN_R5B_R1_REL
    hist_r5b_exists = hist_r5b_bin_p.is_file()
    hist_r5b_sha = sha256_file(hist_r5b_bin_p) if hist_r5b_exists else None
    hist_r5b_identity_ok = bool(
        hist_r5b_exists and hist_r5b_sha == FROZEN_R5B_R1_SHA256
    )
    hist_r5b_bin = str(hist_r5b_bin_p) if hist_r5b_identity_ok else None
    if not hist_r5b_exists:
        hist_r5b_status = "unavailable"
    elif not hist_r5b_identity_ok:
        hist_r5b_status = "harness_error_sha_mismatch"
    else:
        hist_r5b_status = "available"

    for spec in r2_reg_specs + r2_mt_specs:
        r = run_semantic_spec(bin_path, spec)
        r.meta["contract_note_extra"] = spec.get("contract_text", "")
        if spec.get("case_id") in {s["case_id"] for s in r2_reg_specs}:
            r.meta["characterization_note"] = spec.get("contract_text", "")
        r.meta["round1_historical_status"] = hist_r5b_status
        r.meta["round1_bin_sha256_actual"] = hist_r5b_sha
        r.meta["round1_bin_sha256_expected"] = FROZEN_R5B_R1_SHA256
        if hist_r5b_bin is not None:
            h_obs = collect_observation(
                hist_r5b_bin, spec["source"], spec["schema"], spec["ddl"],
                spec.get("reference_sql"), run_aux=True,
            )
            main_only = {**spec, "variants": []}
            h_pass, h_reason, _ = judge_semantic(main_only, h_obs)
            r.meta["round1_observation"] = _ok_obs_meta(h_obs)
            r.meta["round1_judge_passed_main"] = bool(h_pass)
            r.meta["round1_judge_reason"] = h_reason[:400]
            r.meta["round1_bin_sha256"] = hist_r5b_sha
            if spec["case_id"] == "R5B-R2-18":
                r.meta["round1_variant_observations"] = [
                    _ok_obs_meta(collect_observation(
                        hist_r5b_bin, v.get("source", spec["source"]),
                        v.get("schema", spec.get("schema")), v.get("ddl", spec["ddl"]),
                        v.get("reference_sql") if v.get("expected_status") == "ok" else None,
                        run_aux=True,
                    ))
                    for v in (spec.get("variants") or [])
                ]
        results.append(r)

    results.extend(run_r2_fault_injections(bin_path, r2_all_by_id))
    return results


def _outcome_of(r: Any) -> str:
    o = _r_field(r, "outcome", None)
    if o in ("pass", "fail", "unavailable", "harness_error"):
        return o
    return "pass" if bool(_r_field(r, "passed", False)) else "fail"


def _aggregate(results: list[Any]) -> dict[str, Any]:
    items = list(results)
    attempted = len(items)
    outcomes = [_outcome_of(r) for r in items]
    passed = sum(1 for o in outcomes if o == "pass")
    semantic_failed = sum(1 for o in outcomes if o == "fail")
    unavailable = sum(1 for o in outcomes if o == "unavailable")
    harness_errors = sum(1 for o in outcomes if o == "harness_error")
    failed = attempted - passed

    sections: dict[str, Any] = {}
    for sec, exp_total in EXPECTED_SECTION_COUNTS.items():
        sec_items = [r for r in items if _r_field(r, "section") == sec]
        sec_outcomes = [_outcome_of(r) for r in sec_items]
        sec_failed = [r for r in sec_items if _outcome_of(r) != "pass"]
        sections[sec] = {
            "total": len(sec_items),
            "passed": sum(1 for o in sec_outcomes if o == "pass"),
            "failed": len(sec_failed),
            "failed_outcome": sum(1 for o in sec_outcomes if o == "fail"),
            "unavailable": sum(1 for o in sec_outcomes if o == "unavailable"),
            "harness_error": sum(1 for o in sec_outcomes if o == "harness_error"),
            "expected_total": exp_total,
            "failed_case_ids": [_r_field(r, "case_id") for r in sec_failed],
        }

    case_ids = [_r_field(r, "case_id") for r in items]
    ids_unique = len(case_ids) == len(set(case_ids))
    known_sections = all(_r_field(r, "section") in EXPECTED_SECTION_COUNTS for r in items)
    integrity_ok = bool(attempted > 0 and ids_unique and known_sections)
    present_ids = set(case_ids)
    req_set = set(REQUIRED_CASE_IDS)
    missing_ids = sorted(req_set - present_ids)
    unexpected_ids = sorted(present_ids - req_set)
    counts_ok = bool(
        integrity_ok
        and not missing_ids
        and not unexpected_ids
        and attempted == sum(EXPECTED_SECTION_COUNTS.values())
        and all(sections[s]["total"] == EXPECTED_SECTION_COUNTS[s] for s in EXPECTED_SECTION_COUNTS)
    )

    by_ri: dict[str, Any] = {}
    for ri in ("RI-04", "RI-05", "RI-06", "RI-07"):
        ri_items = [r for r in items if _r_field(r, "ri_group") == ri]
        ri_outcomes = [_outcome_of(r) for r in ri_items]
        ri_p = sum(1 for o in ri_outcomes if o == "pass")
        ri_non_pass = [r for r in ri_items if _outcome_of(r) != "pass"]
        by_ri[ri] = {
            "total": len(ri_items),
            "passed": ri_p,
            "failed": len(ri_items) - ri_p,
            "failed_outcome": sum(1 for o in ri_outcomes if o == "fail"),
            "unavailable": sum(1 for o in ri_outcomes if o == "unavailable"),
            "harness_error": sum(1 for o in ri_outcomes if o == "harness_error"),
            "failed_case_ids": [_r_field(r, "case_id") for r in ri_non_pass],
        }

    def dim_stat(check_key: str) -> dict[str, Any]:
        rs = [r for r in items if check_key in (_r_field(r, "checks", {}) or {})]
        p = sum(1 for r in rs if bool(_r_field(r, "checks", {}).get(check_key)))
        return {
            "cases_with_check": len(rs),
            "passed": p,
            "failed": len(rs) - p,
        }

    lineage_dim = dim_stat("lineage")
    lineage_dim["detailed_lineage"] = dim_stat("detailed_lineage")

    dimension_stats = {
        "RI-04": by_ri["RI-04"],
        "RI-05": by_ri["RI-05"],
        "RI-06": by_ri["RI-06"],
        "RI-07": by_ri["RI-07"],
        "original_14": sections["original_14"],
        "permanent_regressions": sections["permanent_regressions"],
        "metamorphic": sections["metamorphic"],
        "positive_controls": sections["positive_controls"],
        "negative_injections": sections["negative_injections"],
        "r2_regressions": sections["r2_regressions"],
        "r2_metamorphic": sections["r2_metamorphic"],
        "r2_injections": sections["r2_injections"],
        "sqlite_execution": dim_stat("sqlite"),
        "rq_observations": dim_stat("rq"),
        "lineage_observations": lineage_dim,
        "diagnostic_checks": dim_stat("diagnostic"),
    }

    failed_cases = [
        {
            "case_id": _r_field(r, "case_id"),
            "section": _r_field(r, "section"),
            "ri_group": _r_field(r, "ri_group"),
            "outcome": _outcome_of(r),
            "detail": _r_field(r, "detail", ""),
        }
        for r in items if _outcome_of(r) != "pass"
    ]

    def _is_historical_dep(r: Any) -> bool:
        meta = _r_field(r, "meta", {}) or {}
        return bool(meta.get("historical_dependency"))

    hist_dep_items = [r for r in items if _is_historical_dep(r)]
    hist_dep_outcomes = [_outcome_of(r) for r in hist_dep_items]
    inj_sections = ("negative_injections", "r2_injections")
    portable_items = [
        r for r in items
        if _r_field(r, "section") in inj_sections and not _is_historical_dep(r)
    ]
    portable_outcomes = [_outcome_of(r) for r in portable_items]
    real_exec_hist = []
    for r in hist_dep_items:
        meta = _r_field(r, "meta", {}) or {}
        if meta.get("historical_real_execution") is True:
            real_exec_hist.append(_r_field(r, "case_id"))
    r5b_injection_stats = {
        "real_historical_total": len(hist_dep_items),
        "real_historical_passed": sum(1 for o in hist_dep_outcomes if o == "pass"),
        "real_historical_failed": sum(1 for o in hist_dep_outcomes if o == "fail"),
        "historical_unavailable": sum(1 for o in hist_dep_outcomes if o == "unavailable"),
        "historical_harness_errors": sum(1 for o in hist_dep_outcomes if o == "harness_error"),
        "historical_real_executions": len(real_exec_hist),
        "historical_real_execution_case_ids": real_exec_hist,
        "historical_dependency_case_ids": [_r_field(r, "case_id") for r in hist_dep_items],
        "portable_injections_total": len(portable_items),
        "portable_injections_passed": sum(1 for o in portable_outcomes if o == "pass"),
        "portable_injections_failed": sum(1 for o in portable_outcomes if o == "fail"),
        "portable_injection_case_ids": [_r_field(r, "case_id") for r in portable_items],
        "note": (
            "Historical-dependency injections (FI-5B-01/02, FI-R2-01..04) are only counted as "
            "real_historical_passed after validated real historical execution + rejection + "
            "restore; unavailable/harness_error are never counted as pass. Portable injections "
            "are controlled in-memory mutations on the current candidate."
        ),
    }

    r1_items = [r for r in items if _r_field(r, "section") in ROUND1_SECTION_COUNTS]
    r1_passed = sum(1 for r in r1_items if _outcome_of(r) == "pass")
    r2_items = [r for r in items if _r_field(r, "section") not in ROUND1_SECTION_COUNTS]
    r2_passed = sum(1 for r in r2_items if _outcome_of(r) == "pass")

    return {
        "attempted": attempted,
        "passed": passed,
        "failed": failed,
        "semantic_failed": semantic_failed,
        "unavailable": unavailable,
        "harness_errors": harness_errors,
        "outcome_counts": {
            "pass": passed,
            "fail": semantic_failed,
            "unavailable": unavailable,
            "harness_error": harness_errors,
        },
        "r5b_injection_stats": r5b_injection_stats,
        "real_historical_passed": r5b_injection_stats["real_historical_passed"],
        "real_historical_failed": r5b_injection_stats["real_historical_failed"],
        "historical_unavailable": r5b_injection_stats["historical_unavailable"],
        "historical_harness_errors": r5b_injection_stats["historical_harness_errors"],
        "historical_real_executions": r5b_injection_stats["historical_real_executions"],
        "portable_injections_passed": r5b_injection_stats["portable_injections_passed"],
        "sections": sections,
        "round1_99_summary": {
            "attempted": len(r1_items),
            "passed": r1_passed,
            "failed": len(r1_items) - r1_passed,
            "unavailable": sum(1 for r in r1_items if _outcome_of(r) == "unavailable"),
            "harness_error": sum(1 for r in r1_items if _outcome_of(r) == "harness_error"),
            "ok": len(r1_items) == 99 and r1_passed == 99,
        },
        "r2_added_summary": {
            "attempted": len(r2_items),
            "passed": r2_passed,
            "failed": len(r2_items) - r2_passed,
            "unavailable": sum(1 for r in r2_items if _outcome_of(r) == "unavailable"),
            "harness_error": sum(1 for r in r2_items if _outcome_of(r) == "harness_error"),
            "ok": len(r2_items) == 36 and r2_passed == len(r2_items),
        },
        "by_ri_group": by_ri,
        "dimension_stats": dimension_stats,
        "integrity_ok": integrity_ok,
        "counts_ok": counts_ok,
        "ids_unique": ids_unique,
        "missing_case_ids": missing_ids,
        "unexpected_case_ids": unexpected_ids,
        "failed_cases": failed_cases,
        "failed_case_ids": [f["case_id"] for f in failed_cases],
    }


def summarize_round5b(results: list[Any]) -> dict[str, Any]:
    base = _aggregate(results)
    # Suite-level injection proof: put a real failed formal result (generated by
    # judging the real historical R5A-R2 wrong observation in FI-5B-02) into a
    # copy of the result list and verify overall suite aggregation flips to fail.
    hist_failed_dict: dict[str, Any] | None = None
    for r in results:
        if _r_field(r, "case_id") == "R5B-FI-5B-02":
            meta = _r_field(r, "meta", {}) or {}
            cand = meta.get("historical_failed_formal_result")
            if isinstance(cand, dict):
                hist_failed_dict = copy.deepcopy(cand)
            break

    proof_ok = False
    proof: dict[str, Any] = {}
    if hist_failed_dict is not None:
        mutated_items = [
            copy.deepcopy(r.to_json() if hasattr(r, "to_json") else r)
            for r in results
        ]
        replaced = False
        target_slot: str | None = None
        # Pick a currently passing original_14 case so the mutation strictly
        # increases the failed count even when running on a failing historical CLI.
        for idx, item in enumerate(mutated_items):
            if item.get("section") == "original_14" and item.get("passed") is True:
                target_slot = item.get("case_id")
                failed_copy = copy.deepcopy(hist_failed_dict)
                failed_copy["case_id"] = target_slot
                failed_copy["passed"] = False
                failed_copy["status"] = "fail"
                failed_copy["outcome"] = "fail"
                mutated_items[idx] = failed_copy
                replaced = True
                break
        mut_agg = _aggregate(mutated_items)
        restored_agg = _aggregate(results)
        clean_ok_pre = bool(base["counts_ok"] and base["integrity_ok"] and base["failed"] == 0)
        mut_clean_ok = bool(mut_agg["counts_ok"] and mut_agg["integrity_ok"] and mut_agg["failed"] == 0)
        proof_ok = bool(
            replaced
            and not mut_clean_ok
            and mut_agg["failed"] == base["failed"] + 1
            and restored_agg == base
        )
        proof = {
            "injected_case_slot": target_slot,
            "injected_record_source": "FI-5B-02 real frozen R5A-R2 wrong response judged by judge_semantic",
            "target_case_replaced": replaced,
            "clean_suite_ok_before": clean_ok_pre,
            "mutated_suite_ok": mut_clean_ok,
            "mutated_suite_failed": mut_agg["failed"],
            "mutated_exit_code": 0 if mut_clean_ok else 1,
            "restored_matches_clean": restored_agg == base,
            "passed": proof_ok,
        }
    else:
        proof = {
            "passed": False,
            "reason": (
                "missing FI-5B-02 historical failed formal result record: real historical "
                "candidate unavailable or harness error; suite-level proof cannot be claimed"
            ),
        }

    ok = bool(
        base["counts_ok"] and base["integrity_ok"] and base["failed"] == 0
        and base["unavailable"] == 0 and base["harness_errors"] == 0 and proof_ok
    )
    out = dict(base)
    out["suite_level_injection_proof"] = proof
    out["suite_level_injection_ok"] = proof_ok
    out["legacy_135_traceability"] = {
        "legacy_total": 135,
        "current_total": len(results),
        "id_mapping_changed": False,
        "note": (
            "All 135 legacy Round-5B case IDs are preserved unchanged; NB01 only adds "
            "explicit outcome status (pass/fail/unavailable/harness_error) and separates "
            "real historical dependency counts from portable injection counts."
        ),
    }
    out["ok"] = ok
    out["all_ok"] = ok
    out["exit_code"] = 0 if ok else 1
    out["expected_section_counts"] = dict(EXPECTED_SECTION_COUNTS)
    out["dimension_definitions"] = {
        "RI-04/RI-05/RI-06/RI-07": "按案例主 ri_group 统计（每个主案例恰好归属一个 RI 维度，合计等于 attempted）",
        "original_14/permanent_regressions/metamorphic/positive_controls/negative_injections": "5B 第一轮原有五个互斥 section（合计恒为 99，与本轮新增 section 分开汇总于 round1_99_summary）",
        "r2_regressions/r2_metamorphic/r2_injections": "5B-R2 新增三个互斥 section（合计 36），与第一轮五 section 互斥，全部 8 个 section 合计等于 attempted",
        "sqlite_execution/rq_observations/lineage_observations/diagnostic_checks": "交叉检查维度：统计所有主案例/变体在该维度执行了 checks 项的案例数；同一案例可同时进入多个交叉维度，禁止把这些维度数相加冒充独立案例总量",
        "lineage_observations.detailed_lineage": "普通 lineage 的子集补充：lineage --detailed --json 图结构检查维度",
    }
    return out


def _baseline_formal_ok(spec: dict[str, Any], bp: dict[str, Any]) -> bool | None:
    if not bp or "rc" not in bp:
        return None
    if spec.get("expected_status") == "error":
        return bool(bp.get("rc") != 0 and bp.get("diagnostic_code") == spec.get("expected_diagnostic"))
    bsq = bp.get("sqlite") if isinstance(bp.get("sqlite"), dict) else None
    if bp.get("rc") != 0 or not bsq or not bsq.get("ok"):
        return False
    cols_ok = spec.get("expected_columns") is None or list(bsq.get("cols", [])) == list(spec["expected_columns"])
    rows_ok = spec.get("expected_rows") is None or _rows_match(
        bsq.get("rows", []), spec["expected_rows"], False
    )
    return bool(cols_ok and rows_ok)


def build_original_14_table(results: list[Any]) -> list[dict[str, Any]]:
    ev_path = REPO_ROOT / FROZEN_BASELINE_EVIDENCE_REL
    ev: dict[str, Any] = {}
    if ev_path.is_file():
        ev = json.loads(ev_path.read_text(encoding="utf-8"))
    probes = {
        p["probe_id"]: p
        for p in (ev.get("probes") or [])
        if isinstance(p, dict) and str(p.get("probe_id", "")).startswith("ORIG14-")
    }
    specs, _ = build_original_14_specs()
    spec_by_id = {s["case_id"]: s for s in specs}
    res_by_id = {_r_field(r, "case_id"): r for r in results}

    table: list[dict[str, Any]] = []
    for i in range(1, 15):
        cid = f"R5B-ORIG-{i:02d}"
        spec = spec_by_id[cid]
        r = res_by_id.get(cid)
        bp = probes.get(f"ORIG14-{i:02d}") or {}
        b_base_ok = _baseline_formal_ok(spec, bp)
        new_passed = bool(_r_field(r, "passed", False)) if r is not None else False
        if b_base_ok is False and new_passed:
            conclusion = "已修复并验证通过"
        elif b_base_ok is True and new_passed:
            conclusion = "基线已符合正式契约，升级为正式永久回归并保持通过"
        elif new_passed:
            conclusion = "当前候选通过正式契约（基线信息未记录）"
        else:
            conclusion = "未通过正式契约"
        bsq = bp.get("sqlite") if isinstance(bp.get("sqlite"), dict) else None
        old_obs_str = (
            f"rc={bp.get('rc')} code={bp.get('diagnostic_code')}"
            + (f" rows={bsq.get('rows')}" if bsq else "")
        )
        meta = _r_field(r, "meta", {}) or {}
        mobs = meta.get("main_observation") or {}
        new_obs_str = f"rc={mobs.get('compile_rc')} code={mobs.get('diagnostic_code')} rows={mobs.get('rows')}"
        formal_desc = spec.get("contract_text") or spec.get("expected_status")
        table.append({
            "orig_characterization_id": spec.get("orig_case_id"),
            "orig_query_name": spec.get("orig_query_name"),
            "formal_id": cid,
            "historical_status_on_frozen_r5a_r2": meta.get("orig_historical_status"),
            "formal_contract": formal_desc,
            "formal_expected": {
                "status": spec.get("expected_status"),
                "diagnostic": spec.get("expected_diagnostic"),
                "columns": spec.get("expected_columns"),
                "rows": spec.get("expected_rows"),
            },
            "frozen_baseline_observation": old_obs_str,
            "frozen_baseline_meets_formal_contract": b_base_ok,
            "candidate_observation": new_obs_str,
            "final_result": "pass" if new_passed else "fail",
            "conclusion": conclusion,
        })
    return table


def build_round5b_report_payload(
    results: list[Any],
    stats: dict[str, Any],
    bin_path: str | Path,
) -> dict[str, Any]:
    bin_p = Path(bin_path)
    bin_sha = sha256_file(bin_p) if bin_p.is_file() else None
    try:
        from sqlite3 import sqlite_version
    except ImportError:
        sqlite_version = None
    return {
        "suite": SUITE_NAME,
        "python_version": platform.python_version(),
        "sqlite_version": sqlite_version,
        "cli_path": str(bin_p),
        "cli_sha256": bin_sha,
        "verifier_files_sha256": verifier_sha_map(),
        "expected_section_counts": dict(EXPECTED_SECTION_COUNTS),
        "round1_99_summary": stats.get("round1_99_summary", {}),
        "r2_added_summary": stats.get("r2_added_summary", {}),
        "r2_metamorphic_extra_stats": _r2_metamorphic_extra_stats(results),
        "r2_literal_compatibility_table": _r2_literal_table(results),
        "required_case_id_count": len(REQUIRED_CASE_IDS),
        "ok": bool(stats.get("ok")),
        "all_ok": bool(stats.get("all_ok")),
        "integrity_ok": bool(stats.get("integrity_ok")),
        "counts_ok": bool(stats.get("counts_ok")),
        "attempted": stats.get("attempted"),
        "passed": stats.get("passed"),
        "failed": stats.get("failed"),
        "semantic_failed": stats.get("semantic_failed"),
        "unavailable": stats.get("unavailable"),
        "harness_errors": stats.get("harness_errors"),
        "outcome_counts": stats.get("outcome_counts", {}),
        "real_historical_passed": stats.get("real_historical_passed"),
        "real_historical_failed": stats.get("real_historical_failed"),
        "historical_unavailable": stats.get("historical_unavailable"),
        "historical_harness_errors": stats.get("historical_harness_errors"),
        "historical_real_executions": stats.get("historical_real_executions"),
        "portable_injections_passed": stats.get("portable_injections_passed"),
        "r5b_injection_stats": stats.get("r5b_injection_stats", {}),
        "legacy_id_to_current_id": {cid: cid for cid in REQUIRED_CASE_IDS},
        "legacy_135_traceability": stats.get("legacy_135_traceability", {}),
        "outcome_definitions": {
            "pass": "目标语义验证确实完成并通过（历史注入须为真实历史候选有效执行+拒绝+恢复）",
            "fail": "候选实际执行但与预期语义不符或未复现目标错误",
            "unavailable": "明确可识别的历史依赖缺失，绝不计入通过",
            "harness_error": "历史候选身份不符/启动失败/超时/输出或 SQLite 异常，不得冒充目标语义错误",
        },
        "sections": stats.get("sections", {}),
        "by_ri_group": stats.get("by_ri_group", {}),
        "dimension_stats": stats.get("dimension_stats", {}),
        "dimension_definitions": stats.get("dimension_definitions", {}),
        "missing_case_ids": stats.get("missing_case_ids", []),
        "unexpected_case_ids": stats.get("unexpected_case_ids", []),
        "suite_level_injection_proof": stats.get("suite_level_injection_proof", {}),
        "stats": stats,
        "original_14_table": build_original_14_table(results),
        "failures": stats.get("failed_cases", []),
        "results": [
            r.to_json() if hasattr(r, "to_json") else r for r in results
        ],
    }


def build_round5b_injection_report_payload(
    results: list[Any],
    stats: dict[str, Any],
    bin_path: str | Path,
) -> dict[str, Any]:
    fi_results = [r for r in results if _r_field(r, "section") == "negative_injections"]
    pos_results = [r for r in results if _r_field(r, "section") == "positive_controls"]
    r2_fi_results = [r for r in results if _r_field(r, "section") == "r2_injections"]
    fi_table: list[dict[str, Any]] = []
    for r in fi_results:
        meta = _r_field(r, "meta", {}) or {}
        rec = meta.get("injection", {})
        fi_table.append({
            "id": _r_field(r, "case_id"),
            "fi_id": (_r_field(r, "contract", {}) or {}).get("fi_id") or _r_field(r, "case_id", "").replace("R5B-", ""),
            "target_error": (_r_field(r, "contract", {}) or {}).get("target_error", ""),
            "old_or_injected_observation": {
                "before_rc": rec.get("before_rc"),
                "after_rc": rec.get("after_rc"),
                "after_diag_code": rec.get("after_diag_code"),
                "before_sqlite_rows": rec.get("before_sqlite"),
                "after_sqlite_rows": rec.get("after_sqlite"),
            },
            "judge_result": {
                "mutated_rejected": rec.get("mutated_rejected"),
                "mutated_failed_checks": rec.get("mutated_failed_checks"),
                "judge_reason": rec.get("mutated_judge_reason"),
            },
            "positive_restore": {
                "baseline_ok": rec.get("baseline_ok"),
                "restored_ok": rec.get("restored_ok"),
                "original_obs_preserved": rec.get("original_obs_preserved"),
            },
            "historical_dependency": bool(meta.get("historical_dependency")),
            "historical_obs_status": meta.get("historical_obs_status"),
            "historical_obs_reason": meta.get("historical_obs_reason"),
            "historical_real_execution": bool(meta.get("historical_real_execution")),
            "injection_applied": rec.get("injection_applied"),
            "outcome": _outcome_of(r),
            "passed": bool(_r_field(r, "passed", False)),
        })
    for item, r in zip(fi_table, fi_results):
        cid = _r_field(r, "case_id")
        num = cid.rsplit("-", 1)[1]
        item["fi_id"] = f"FI-5B-{num}"
    fi_ok = bool(fi_results) and all(bool(_r_field(r, "passed", False)) for r in fi_results)
    pos_ok = bool(pos_results) and all(bool(_r_field(r, "passed", False)) for r in pos_results)
    r2_fi_ok = bool(r2_fi_results) and all(
        bool(_r_field(r, "passed", False)) for r in r2_fi_results
    )
    r2_fi_table: list[dict[str, Any]] = []
    for r in r2_fi_results:
        meta = _r_field(r, "meta", {}) or {}
        rec = meta.get("injection", {})
        r2_fi_table.append({
            "id": _r_field(r, "case_id"),
            "fi_id": (_r_field(r, "contract", {}) or {}).get("fi_id"),
            "target_error": (_r_field(r, "contract", {}) or {}).get("target_error", ""),
            "before_rc": rec.get("before_rc"),
            "after_rc": rec.get("after_rc"),
            "after_diag_code": rec.get("after_diag_code"),
            "mutated_rejected": rec.get("mutated_rejected"),
            "baseline_ok": rec.get("baseline_ok"),
            "restored_ok": rec.get("restored_ok"),
            "original_obs_preserved": rec.get("original_obs_preserved"),
            "historical_source_sha256": meta.get("historical_r5b_r1_sha256"),
            "historical_dependency": bool(meta.get("historical_dependency")),
            "historical_obs_status": meta.get("historical_obs_status"),
            "historical_obs_reason": meta.get("historical_obs_reason"),
            "historical_real_execution": bool(meta.get("historical_real_execution")),
            "injection_applied": rec.get("injection_applied"),
            "outcome": _outcome_of(r),
            "passed": bool(_r_field(r, "passed", False)),
            "detail": _r_field(r, "detail", ""),
        })
    proof = stats.get("suite_level_injection_proof", {})
    overall_ok = bool(fi_ok and pos_ok and r2_fi_ok and proof.get("passed"))
    r5b_inj_stats = stats.get("r5b_injection_stats", {})
    return {
        "suite": SUITE_NAME + "-fault-injection",
        "cli_path": str(bin_path),
        "cli_sha256": sha256_file(bin_path) if Path(bin_path).is_file() else None,
        "verifier_files_sha256": verifier_sha_map(),
        "fault_injection_total": len(fi_results),
        "fault_injection_passed": sum(1 for r in fi_results if _r_field(r, "passed", False)),
        "fault_injection_outcomes": {
            "pass": sum(1 for r in fi_results if _outcome_of(r) == "pass"),
            "fail": sum(1 for r in fi_results if _outcome_of(r) == "fail"),
            "unavailable": sum(1 for r in fi_results if _outcome_of(r) == "unavailable"),
            "harness_error": sum(1 for r in fi_results if _outcome_of(r) == "harness_error"),
        },
        "r2_fault_injection_total": len(r2_fi_results),
        "r2_fault_injection_passed": sum(1 for r in r2_fi_results if _r_field(r, "passed", False)),
        "r2_fault_injection_outcomes": {
            "pass": sum(1 for r in r2_fi_results if _outcome_of(r) == "pass"),
            "fail": sum(1 for r in r2_fi_results if _outcome_of(r) == "fail"),
            "unavailable": sum(1 for r in r2_fi_results if _outcome_of(r) == "unavailable"),
            "harness_error": sum(1 for r in r2_fi_results if _outcome_of(r) == "harness_error"),
        },
        "r5b_injection_stats": r5b_inj_stats,
        "real_historical_passed": r5b_inj_stats.get("real_historical_passed"),
        "real_historical_failed": r5b_inj_stats.get("real_historical_failed"),
        "historical_unavailable": r5b_inj_stats.get("historical_unavailable"),
        "historical_harness_errors": r5b_inj_stats.get("historical_harness_errors"),
        "historical_real_executions": r5b_inj_stats.get("historical_real_executions"),
        "portable_injections_passed": r5b_inj_stats.get("portable_injections_passed"),
        "r2_negative_injections_all_rejected_and_restored": r2_fi_ok,
        "r2_injection_table": r2_fi_table,
        "positive_control_total": len(pos_results),
        "positive_control_passed": sum(1 for r in pos_results if _r_field(r, "passed", False)),
        "negative_injections_all_rejected_and_restored": fi_ok,
        "positive_controls_all_passed": pos_ok,
        "suite_level_injection_proof": proof,
        "injection_table": fi_table,
        "positive_controls": [
            {"case_id": _r_field(r, "case_id"), "outcome": _outcome_of(r), "passed": bool(_r_field(r, "passed", False)), "detail": _r_field(r, "detail", "")}
            for r in pos_results
        ],
        "ok": overall_ok,
        "all_ok": overall_ok,
    }


# ---------------------------------------------------------------------------
# Batch 1B Round 5B Round 2: propagated catalog evidence root-cause regressions
# ---------------------------------------------------------------------------


R2_FAMILIES = {
    "A_from_t": "from t",
    "B_let_t": "let q = (from t)\nfrom q",
    "C_let_select_t": "let q = (\n  from t\n  select {id, amount}\n)\nfrom q",
    "D_loop_t": "from t\nloop (filter false)",
    "E_append_t": "from t\nappend (from t)",
    "F_fn_realias_t": "let wrap = rel -> (from x = rel)\nfrom t\nwrap",
    "G_derive_amount_t": "from t\nderive {amount = amount * 2}",
}

R2_J = "join u (this.id == that.k)\nselect {amount}"
R2_UQ = "join u (this.id == that.k)\nselect {u.amount}"


def _r2_with_loop(inp: str, depth: int, tail: str = R2_J) -> str:
    return inp + "\n" + ("loop (filter false)\n" * depth) + tail + "\n"


def _r2_err_variant(
    source: str, diag: str = "ambiguous_column",
    schema: dict[str, Any] | None = S_T3,
    ddl: str = DDL_BASE, note: str = "",
) -> dict[str, Any]:
    return {
        "source": source, "schema": schema, "ddl": ddl,
        "expected_status": "error", "expected_diagnostic": diag,
        "contract_note": note or f"独立预期诊断 {diag}（非与主例字符串比较）",
    }


def _r2_ok_variant(
    source: str, cols: list[str], rows: list[list[Any]],
    schema: dict[str, Any] | None = S_T3, ddl: str = DDL_BASE,
    ref_sql: str | None = None, sources: list[dict[str, Any]] | None = None,
    note: str = "",
) -> dict[str, Any]:
    return {
        "source": source, "schema": schema, "ddl": ddl,
        "expected_status": "ok", "expected_columns": cols,
        "expected_rows": rows, "reference_sql": ref_sql,
        "expected_sources": sources, "ordered": False, "contract_note": note,
    }


def build_r2_regression_specs() -> list[dict[str, Any]]:
    specs: list[dict[str, Any]] = []
    sec = "r2_regressions"

    def add(n: int, label: str, src: str, sch: Any, st: str,
            diag: str | None = None, cols: list[str] | None = None,
            rows: list[list[Any]] | None = None, ref: str | None = None,
            sources: list[dict[str, Any]] | None = None,
            variants: list[dict[str, Any]] | None = None,
            note: str | None = None, ddl: str = DDL_BASE,
            ordered: bool = False, extra: dict[str, Any] | None = None) -> None:
        sp = _sem_spec(
            f"R5B-R2-{n:02d}", "RI-06", src, sch, st, section=sec,
            expected_diagnostic=diag, expected_columns=cols, expected_rows=rows,
            reference_sql=ref, expected_sources=sources, variants=variants or [],
            ddl=ddl, ordered=ordered, sub_label=label,
            contract_text=note or label,
        )
        if extra:
            sp.update(extra)
        specs.append(sp)

    # 01: LET -> LOOP
    s01_src = _r2_with_loop(R2_FAMILIES["B_let_t"], 1)
    add(1, "R2-01 LET → identity LOOP 后 JOIN OPEN u 非限定 amount 歧义",
        s01_src, S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop(R2_FAMILIES["B_let_t"], 0), note="无 LOOP 控制同样 ambiguous_column"),
        ],
        note="R5B-R2-01 LET 导出的 t 保留外部 catalog 证据，进入 LOOP 不丢失；JOIN OPEN u 后非限定 amount 报 ambiguous_column")

    # 02: LET explicit projection -> LOOP
    add(2, "R2-02 LET 显式投影 select {id, amount} → LOOP → JOIN OPEN u",
        _r2_with_loop(R2_FAMILIES["C_let_select_t"], 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("let q = (from t\nselect {id, amount, dept})\nfrom q", 1),
                            note="LET 投影 id, amount, dept（含额外闭列 dept）后进入 LOOP 仍歧义"),
        ],
        note="R5B-R2-02 LET 显式列投影导出后 catalog 证据无损传递至 LOOP")

    # 03: double LET -> LOOP
    b2 = "let a = (from t)\nlet b = (from a)\nfrom b"
    add(3, "R2-03 双层 LET 导出 t → LOOP → JOIN OPEN u",
        _r2_with_loop(b2, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(b2 + "\n" + R2_J, note="双层 LET 不加 LOOP 对照 ambiguous_column"),
        ],
        note="R5B-R2-03 双层 LET 再实例化不丢失适用 catalog 证据")

    # 04: double LOOP
    add(4, "R2-04 双 LOOP（identity）后 JOIN OPEN u 非限定 amount 歧义",
        _r2_with_loop("from t", 2), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_ok_variant(_r2_with_loop("from t", 2, R2_UQ), ["amount"], [[90], [20]],
                           ref_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k",
                           sources=[{"index": 0, "table_paths": [["u"]], "role_only_direct": True}],
                           note="双 LOOP 后 u.amount 仍明确来自右表 u"),
        ],
        note="R5B-R2-04 Known → LOOP → Known → LOOP 连续传播不丢失证据")

    # 05: triple LOOP (and quadruple variant)
    add(5, "R2-05 三次 LOOP（identity）后 JOIN OPEN u 非限定 amount 歧义",
        _r2_with_loop("from t", 3), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("from t", 4), note="四次 LOOP 也不因额外递归深度丢失证据"),
        ],
        note="R5B-R2-05 证明修复不是只为第二次 LOOP 添加特例")

    # 06: APPEND -> LOOP
    app_base = "from t\nappend (from t)"
    add(6, "R2-06 APPEND 输出 → LOOP → JOIN OPEN u 非限定 amount 歧义",
        _r2_with_loop(app_base, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop(app_base, 2), note="APPEND 后连续两次 LOOP 仍 ambiguous_column"),
        ],
        note="R5B-R2-06 集合输出槽位 catalog 证据经 LOOP 保留，新 OPEN u 不被错误遮蔽")

    # 07: explicit projection APPEND -> LOOP
    app_sel = "from t\nselect {id, amount}\nappend (\n  from t\n  select {id, amount}\n)"
    add(7, "R2-07 显式投影 APPEND → LOOP → JOIN OPEN u",
        _r2_with_loop(app_sel, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop(app_sel, 0), note="显式投影 APPEND 无 LOOP 对照同样 ambiguous_column"),
        ],
        note="R5B-R2-07 显式 select 后的 APPEND 输出仍保留适用 catalog 证据")

    # 08: APPEND -> LET -> LOOP
    app_let = "let q = (\n  from t\n  append (from t)\n)\nfrom q"
    add(8, "R2-08 APPEND → LET 导出 → LOOP → JOIN OPEN u",
        _r2_with_loop(app_let, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("let q = (from t\nappend (from t))\nfrom q", 2),
                            note="APPEND → LET → 双 LOOP 同样 ambiguous_column"),
        ],
        note="R5B-R2-08 集合输出经 LET RelationExport 再实例化后进入 LOOP 证据保持")

    # 09: LOOP -> LET -> LOOP
    loop_let = "let q = (\n  from t\n  loop (filter false)\n)\nfrom q"
    add(9, "R2-09 已有 LOOP → LET 导出 → 再一次 LOOP",
        _r2_with_loop(loop_let, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop(loop_let, 2),
                            note="LOOP → LET → 双 LOOP 同样 ambiguous_column"),
        ],
        note="R5B-R2-09 第一次 LOOP 的 LoopCol 显式绑定经 RelationExport 传到下一次 LOOP")

    # 10: computed overwrite -> LET -> LOOP
    der_let = "let q = (\n  from t\n  derive {amount = amount * 2}\n)\nfrom q"
    add(10, "R2-10 计算覆盖 amount = amount * 2 → LET → LOOP（不获得遮蔽新 u.* 权限）",
        _r2_with_loop(der_let, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("let q = (\n  from t\n  derive {amount = 100}\n)\nfrom q", 1),
                            note="常量计算字段 derive {amount = 100} 在已知 schema 关系契约内仍不遮蔽新 OPEN u"),
        ],
        note="R5B-R2-10 计算字段的结构化确定性与 catalog 证据以真实关系事实为依据，不扩大对新 OPEN wildcard 的遮蔽权限")

    # 11: function logical re-alias -> LOOP
    fn1 = "let wrap = rel -> (from x = rel)\nfrom t\nwrap"
    add(11, "R2-11 函数逻辑 re-alias（from x = rel）后 → LOOP",
        _r2_with_loop(fn1, 1), S_T3, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("let wrap = rel -> (\n  from x = rel\n  select {x.id, x.amount, x.dept}\n)\nfrom t\nwrap", 1),
                            note="函数内显式投影重绑定后再 LOOP 同样 ambiguous_column"),
            _r2_err_variant(_r2_with_loop(fn1, 2), note="函数逻辑绑定后连续两次 LOOP 同样 ambiguous_column"),
        ],
        note="R5B-R2-11 逻辑 alias 重建不丢失已有字段 catalog 证据")

    # 12: unrelated schema v does not affect outcome
    add(12, "R2-12 仅增加无关 v schema 时核心反例仍报 ambiguous_column",
        s01_src, S_T3_V, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("from t", 2), schema=S_T3_V, note="双 LOOP + 无关 v schema 仍歧义"),
            _r2_err_variant(_r2_with_loop(app_base, 1), schema=S_T3_V, note="APPEND → LOOP + 无关 v schema 仍歧义"),
            _r2_err_variant(_r2_with_loop(app_let, 1), schema=S_T3_V, note="APPEND → LET → LOOP + 无关 v schema 仍歧义"),
        ],
        note="R5B-R2-12 无关 schema 不凭空赋予或消除字段证据，语义结果与 S_T 一致")

    # 13: full schema t, u (both have amount)
    add(13, "R2-13 完整 t, u schema 下核心反例均报 ambiguous_column",
        s01_src, S_T3_U, "error", diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop("from t", 2), schema=S_T3_U, note="完整 schema 双 LOOP 歧义"),
            _r2_err_variant(_r2_with_loop(app_base, 1), schema=S_T3_U, note="完整 schema APPEND → LOOP 歧义"),
            _r2_err_variant(_r2_with_loop("from t", 1), schema=S_T3_U, note="完整 schema 单次 LOOP 控制同样歧义"),
        ],
        note="R5B-R2-13 完整 t, u 闭 schema 下两个明确同名字段必然歧义")

    # 14: full schema where right table u has NO amount (synchronized DDL + schema)
    ref_uk = "SELECT t.amount FROM t JOIN u ON t.id = u.k"
    ref_uk_app = "SELECT t.amount FROM t JOIN u ON t.id = u.k UNION ALL SELECT t.amount FROM t JOIN u ON t.id = u.k"
    add(14, "R2-14 右表 u 明确只有 k（真实 DDL 与 schema 同步），左 amount 唯一可成功访问",
        _r2_with_loop("from t", 1), S_TU_UK_ONLY, "ok", cols=["amount"], rows=[[9], [2]],
        ref=ref_uk, ddl=DDL_U_K_ONLY,
        variants=[
            _r2_ok_variant(_r2_with_loop("from t", 0), ["amount"], [[9], [2]],
                           schema=S_TU_UK_ONLY, ddl=DDL_U_K_ONLY, ref_sql=ref_uk, note="普通 t 无 LOOP 唯一 amount 成功"),
            _r2_ok_variant(_r2_with_loop(R2_FAMILIES["B_let_t"], 1), ["amount"], [[9], [2]],
                           schema=S_TU_UK_ONLY, ddl=DDL_U_K_ONLY, ref_sql=ref_uk, note="LET 输入经 LOOP 唯一 amount 成功"),
            _r2_ok_variant(_r2_with_loop(app_base, 1), ["amount"], [[9], [9], [2], [2]],
                           schema=S_TU_UK_ONLY, ddl=DDL_U_K_ONLY, ref_sql=ref_uk_app,
                           note="APPEND 输入行多重集合为 {9,2} 各两次（UNION ALL 4 行，多重集比较）"),
            _r2_ok_variant(_r2_with_loop("from t", 1), ["amount"], [[9], [2]],
                           schema=S_T3_UNOAMT, ddl=DDL_U_NO_AMOUNT,
                           ref_sql=ref_uk, note="u(k, label) 同步 DDL 变体下唯一 amount 同样成功"),
        ],
        note="R5B-R2-14 防止以统一报 ambiguous_column 伪装修复：右表确证无 amount 时唯一左字段正常返回")

    # 15: legal qualified right table u.amount under t-only schema
    ref_uq = "SELECT u.amount FROM t JOIN u ON t.id = u.k"
    ref_uq_app = "SELECT u.amount FROM t JOIN u ON t.id = u.k UNION ALL SELECT u.amount FROM t JOIN u ON t.id = u.k"
    src_u = [{"index": 0, "table_paths": [["u"]], "role_only_direct": True}]
    add(15, "R2-15 合法限定右表 u.amount 在 LOOP 后仍精确来自 u",
        _r2_with_loop(R2_FAMILIES["B_let_t"], 1, R2_UQ), S_T3, "ok",
        cols=["amount"], rows=[[90], [20]], ref=ref_uq, sources=src_u,
        variants=[
            _r2_ok_variant(_r2_with_loop("from t", 2, R2_UQ), ["amount"], [[90], [20]],
                           ref_sql=ref_uq, sources=src_u, note="双 LOOP 后 u.amount 值与 lineage 均属 u"),
            _r2_ok_variant(_r2_with_loop(app_base, 1, R2_UQ), ["amount"], [[90], [90], [20], [20]],
                           ref_sql=ref_uq_app, sources=src_u, note="APPEND 后 u.amount 多重集合 {90×2,20×2}，来源均 u"),
            _r2_ok_variant(_r2_with_loop("from t", 1, R2_UQ), ["amount"], [[90], [20]],
                           ref_sql=ref_uq, sources=src_u, note="单次 identity LOOP 后 u.amount 来源属 u"),
        ],
        note="R5B-R2-15 限定右表访问正常且真实 lineage 来源为 u.amount")

    # 16: legal re-binding of left relation via LET x
    l16_src = "let q = (\n  from t\n  loop (filter false)\n  loop (filter false)\n)\n\nfrom x = q\njoin u (x.id == u.k)\nselect {l = x.amount, r = u.amount}\n"
    add(16, "R2-16 双 LOOP 输出经 from x = q 重绑定后 x.amount 与 u.amount 均合法且来源正确",
        l16_src, S_T3, "ok", cols=["l", "r"], rows=[[9, 90], [2, 20]],
        ref="SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        sources=[
            {"index": 0, "table_paths": [["t"]], "role_only_direct": True},
            {"index": 1, "table_paths": [["u"]], "role_only_direct": True},
        ],
        variants=[
            _r2_ok_variant("let q = (\n  from t\n  loop (filter false)\n)\nfrom x = q\njoin u (x.id == u.k)\nselect {x.amount}\n",
                           ["amount"], [[9], [2]], ref_sql="SELECT t.amount AS amount FROM t JOIN u ON t.id = u.k",
                           sources=[{"index": 0, "table_paths": [["t"]], "role_only_direct": True}],
                           note="LOOP 后 LET 重绑定 x 的 x.amount 来源仍追溯至物理 t.amount"),
        ],
        note="R5B-R2-16 字段确定性保留不复活旧限定符，但允许建立新的合法逻辑限定 x")

    # 17: old qualifiers exit (t.* / t.amount -> undefined_ident)
    add(17, "R2-17 LOOP 后旧 t 限定符保持退出（undefined_ident）",
        "from t\nloop (filter false)\nselect {t.amount}\n", S_T3, "error",
        diag="undefined_ident",
        variants=[
            _r2_err_variant("from t\nloop (filter false)\nselect {t.*}\n", "undefined_ident", S_T3, note="LOOP 后 t.* 报 undefined_ident"),
            _r2_err_variant("from t\nloop (filter false)\nloop (filter false)\nselect {t.amount}\n", "undefined_ident", S_T3, note="双 LOOP 后 t.amount 报 undefined_ident"),
            _r2_err_variant("from t\nappend (from t)\nloop (filter false)\nselect {t.dept}\n", "undefined_ident", S_T3, note="APPEND → LOOP 后 t.dept 报 undefined_ident"),
        ],
        note="R5B-R2-17 保留字段确定性绝不复活旧表 t 的限定实例")

    # 18: Literal compatibility positive controls + explicitly labelled characterization
    lit_loop_src = "from [{id=1, amount=9}]\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n"
    ref_lit_loop = "SELECT l.amount AS amount FROM (SELECT 1 AS id, 9 AS amount) l JOIN u ON l.id = u.k"
    add(18, "R2-18 Literal 与无 schema 兼容正控（含明确标注的未裁决 characterization 对照）",
        lit_loop_src, S_T3, "ok", cols=["amount"], rows=[[9]], ref=ref_lit_loop,
        variants=[
            {**_r2_err_variant("from [{id=1, amount=9}]\njoin u (this.id == that.k)\nselect {amount}\n",
                               "ambiguous_column", S_T3, note=""),
             "contract_note": "【已裁决/与第一轮一致】纯 Literal 无 LOOP 直接 JOIN OPEN u 非限定 amount 报 ambiguous_column"},
            {**_r2_ok_variant("let q = (from [{id=1, amount=9}])\nfrom q\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n",
                              ["amount"], [[9]], ref_sql=ref_lit_loop, note=""),
             "contract_note": "【与第一轮一致】纯 Literal 经 LET 导出再 identity LOOP 后 JOIN OPEN u 保持原兼容行为（rc=0，值来自字面量行匹配）",
             "characterization_status": "unchanged_literal_compat"},
            {**_r2_ok_variant(lit_loop_src, ["amount"], [[9]], schema=S_V, ref_sql=ref_lit_loop, note=""),
             "contract_note": "【INV-R2-06/07 与第一轮一致】仅提供无关外部 schema S_V 时，纯 Literal 不获得虚构外部 catalog 证据，行为不变",
             "characterization_status": "unchanged_literal_compat"},
            {**_r2_ok_variant("from [{id=1, amount=9}]\nloop (filter false)\nselect {id, amount}\n",
                              ["id", "amount"], [[1, 9]], schema=S_T3,
                              ref_sql="SELECT l.id, l.amount FROM (SELECT 1 AS id, 9 AS amount) l", note=""),
             "contract_note": "【已裁决正控】纯 Literal 单独经 LOOP 后投影正常，提供无关 t schema（S_T3）不改变结果",
             "characterization_status": "unchanged_literal_compat"},
            {**_r2_ok_variant("from t\nselect {id}\nappend (from [{id = 1}]\nselect {id})\n",
                              ["id"], [[1], [2], [1]], schema=S_T3,
                              ref_sql="SELECT id FROM t UNION ALL SELECT 1 AS id", note=""),
             "contract_note": "【混合场景】真实 schema 表 t 与内联 Literal 经 append 位置映射组合后值多重集合正确（t schema 不污染 Literal catalog 事实）",
             "characterization_status": "mixed_literal_catalog_schema"},
            {**_r2_ok_variant("from [{id=1, amount=9}]\nselect {id, amount=amount+1}\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n",
                              ["amount"], [[10]], schema=S_T3,
                              ref_sql="SELECT l.amount + 1 AS amount FROM (SELECT 1 AS id, 9 AS amount) l JOIN u ON l.id = u.k", note=""),
             "contract_note": "【未裁决边界 characterization，§7.2/§7.3(7)】Literal 计算列 LOOP + OPEN u：第一轮因 Computed 节点类型启发式报 ambiguous_column；本轮遵循 WB-5B-R2-09/INV-R2-06（Literal 计算输出无外部 catalog 证据）后与纯 Literal LOOP 兼容分支一致返回正确值 10（独立参考 SQL 验证）",
             "characterization_status": "unadjudicated_literal_computed_loop"},
            {**_r2_err_variant("from [{id=1, amount=9}]\nselect {id, amount=amount+1}\njoin u (this.id == that.k)\nselect {amount}\n",
                               "ambiguous_column", S_T3, note=""),
             "contract_note": "【与第一轮一致的表征对照】Literal 计算列不加 LOOP 直接 JOIN OPEN u 仍为 ambiguous_column（保持旧行为不变）",
             "characterization_status": "unchanged_literal_direct_computed"},
        ],
        note="R5B-R2-18 Literal 兼容边界：区分已裁决正控、与第一轮一致的兼容行为及显式标注的未裁决 Literal 计算+LOOP 表征")

    # 19: different table and field names (orders/order_key/price, items/item_key/price)
    ord_let = "let q = (from orders)\nfrom q"
    ord_join = "join items (this.order_key == that.item_key)\nselect {price}\n"
    add(19, "R2-19 更换表名与字段名（orders/items, order_key/item_key/price）后核心反例仍由结构决定",
        ord_let + "\nloop (filter false)\n" + ord_join, S_ORDERS, "error",
        diag="ambiguous_column", ddl=DDL_ORDERS,
        variants=[
            _r2_err_variant("from orders\nloop (filter false)\nloop (filter false)\n" + ord_join,
                            schema=S_ORDERS, ddl=DDL_ORDERS, note="orders 双 LOOP 后 price 同样歧义"),
            _r2_err_variant("from orders\nappend (from orders)\nloop (filter false)\n" + ord_join,
                            schema=S_ORDERS, ddl=DDL_ORDERS, note="orders APPEND → LOOP 后 price 同样歧义"),
            _r2_ok_variant("from orders\nloop (filter false)\njoin items (this.order_key == that.item_key)\nselect {items.price}\n",
                           ["price"], [[90], [20]], schema=S_ORDERS, ddl=DDL_ORDERS,
                           ref_sql="SELECT items.price FROM orders JOIN items ON orders.order_key = items.item_key",
                           sources=[{"index": 0, "table_paths": [["items"]], "role_only_direct": True}],
                           note="换名后合法限定 items.price 返回 items 的值 90,20 且来源属 items"),
        ],
        note="R5B-R2-19 证明证据模型不依赖 t/u/amount/id 特定名称或字段特判")

    # 20: stage order combinations (LET→LOOP→LOOP, LOOP→LET→LOOP, APPEND→LOOP→LOOP, SELECT→LET→LOOP, DERIVE→LET→LOOP)
    add(20, "R2-20 五种阶段操作顺序组合进入 LOOP 后均保持证据（独立预期 ambiguous_column）",
        _r2_with_loop("let q = (from t)\nfrom q\nloop (filter false)", 1), S_T3, "error",
        diag="ambiguous_column",
        variants=[
            _r2_err_variant(_r2_with_loop(loop_let, 1), note="顺序 LOOP → LET → LOOP"),
            _r2_err_variant(_r2_with_loop(app_base + "\nloop (filter false)", 1), note="顺序 APPEND → LOOP → LOOP"),
            _r2_err_variant(_r2_with_loop("let q = (from t\nselect {id, amount})\nfrom q", 1), note="顺序 SELECT → LET → LOOP"),
            _r2_err_variant(_r2_with_loop("let q = (from t\nderive {amount = amount + 1})\nfrom q", 1), note="顺序 DERIVE → LET → LOOP"),
        ],
        note="R5B-R2-20 各阶段顺序（非目标 ambiguous_column 的 unsupported/invalid_ir 后端边界另在 MT-R2-07 单独按真实阶段诊断记录）")

    return specs


def _mt_r2_spec(
    n: int, sub: str, families: list[str], main_kw: dict[str, Any],
    variants: list[dict[str, Any]], extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    sp = _sem_spec(
        f"R5B-MT-R2-{n:02d}", "RI-06",
        main_kw["source"], main_kw["schema"], main_kw["expected_status"],
        section="r2_metamorphic",
        expected_diagnostic=main_kw.get("expected_diagnostic"),
        expected_columns=main_kw.get("expected_columns"),
        expected_rows=main_kw.get("expected_rows"),
        reference_sql=main_kw.get("reference_sql"),
        expected_sources=main_kw.get("expected_sources"),
        ddl=main_kw.get("ddl", DDL_BASE),
        ordered=False, variants=variants,
        sub_label=f"MT-04-R2-{n:02d} {sub}",
        contract_text=f"MT-04-R2 变形组：{sub}（每个变体独立对照正式契约，不以返回相同字符串代替独立预期）",
    )
    sp["mt_id"] = "MT-04-R2"
    sp["input_families"] = families
    if main_kw.get("expected_rq_loop_flags") is not None:
        sp["expected_rq_loop_flags"] = main_kw["expected_rq_loop_flags"]
    if extra:
        sp.update(extra)
    return sp


def build_r2_metamorphic_specs() -> list[dict[str, Any]]:
    groups: list[dict[str, Any]] = []

    # MT-R2-01: J(R), J(L(R)), J(L(L(R))) across all 7 input families A-G (S_T).
    m_kw = {
        "source": _r2_with_loop(R2_FAMILIES["A_from_t"], 0),
        "schema": S_T3, "expected_status": "error", "expected_diagnostic": "ambiguous_column",
    }
    v_list: list[dict[str, Any]] = []
    for fname, inp in R2_FAMILIES.items():
        for depth in (1, 2):
            v_list.append(_r2_err_variant(
                _r2_with_loop(inp, depth), schema=S_T3,
                note=f"{fname} 经 {depth} 次 identity LOOP 后 J 变换独立预期 ambiguous_column"))
    g1 = _mt_r2_spec(1, "J(R)/J(L(R))/J(L(L(R))) 在 7 族输入上的变换不变性（S_T）",
                     list(R2_FAMILIES.keys()), m_kw, v_list)
    groups.append(g1)

    # MT-R2-02: Deeper/nested composition transformations on LET/select/re-alias/derive families, S_T & S_TV.
    m_kw2 = {
        "source": _r2_with_loop(R2_FAMILIES["G_derive_amount_t"], 1),
        "schema": S_T3, "expected_status": "error", "expected_diagnostic": "ambiguous_column",
    }
    v2 = [
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["C_let_select_t"], 1), schema=S_T3_V,
                        note="显式投影 LET 输入在 S_TV 下 J(L(R)) 独立歧义"),
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["F_fn_realias_t"], 1), schema=S_T3,
                        note="函数逻辑重绑定输入 J(L(R)) 在 S_T 下独立歧义"),
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["F_fn_realias_t"], 2), schema=S_T3_V,
                        note="函数逻辑重绑定输入 J(L(L(R))) 在 S_TV 下独立歧义"),
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["G_derive_amount_t"], 2), schema=S_T3_V,
                        note="算术覆盖输入 J(L(L(R))) 在 S_TV 下独立歧义"),
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["G_derive_amount_t"], 3), schema=S_T3,
                        note="算术覆盖输入连续 3 次 LOOP 后 J 独立歧义"),
        _r2_err_variant(_r2_with_loop(R2_FAMILIES["E_append_t"], 3), schema=S_T3,
                        note="APPEND 输入连续 3 次 LOOP 后 J 独立歧义"),
        _r2_err_variant(_r2_with_loop("let a = (from t)\nlet b = (from a)\nfrom b", 2), schema=S_T3,
                        note="双层 LET 后连续 2 次 LOOP 再 J 独立歧义"),
    ]
    groups.append(_mt_r2_spec(
        2, "深层组合与重绑定/算术覆盖关系族的连续 LOOP 稳定性（S_T / S_TV）",
        ["G_derive_amount_t", "C_let_select_t", "F_fn_realias_t", "E_append_t", "B_let_t"],
        m_kw2, v2))

    # MT-R2-03: 4-schema matrix S_T / S_TV / S_TU / S_TU_WITHOUT_AMOUNT with synchronized DDLs.
    ref_t_k = "SELECT t.amount FROM t JOIN u ON t.id = u.k"
    ref_app_k = "SELECT t.amount FROM t JOIN u ON t.id = u.k UNION ALL SELECT t.amount FROM t JOIN u ON t.id = u.k"
    m3 = {
        "source": _r2_with_loop("from t", 1), "schema": S_T3,
        "expected_status": "error", "expected_diagnostic": "ambiguous_column",
    }
    v3: list[dict[str, Any]] = []
    for sch in (S_T3_V, S_T3_U):
        v3.append(_r2_err_variant(_r2_with_loop("from t", 1), schema=sch, note=f"普通 t schema={list(x['path'][0] for x in sch['tables'])} 歧义"))
    v3.append(_r2_ok_variant(_r2_with_loop("from t", 1), ["amount"], [[9], [2]],
                             schema=S_TU_UK_ONLY, ddl=DDL_U_K_ONLY, ref_sql=ref_t_k,
                             note="u 物理表与 schema 均为 u(k) 时普通 t LOOP 后唯一 amount 成功"))
    for fname in ("B_let_t", "D_loop_t"):
        for sch, st in ((S_T3_V, "err"), (S_T3_U, "err"), (S_TU_UK_ONLY, "ok")):
            src = _r2_with_loop(R2_FAMILIES[fname], 1)
            if st == "err":
                v3.append(_r2_err_variant(src, schema=sch, note=f"{fname} 在闭 u amount schema 下歧义"))
            else:
                v3.append(_r2_ok_variant(src, ["amount"], [[9], [2]], schema=sch, ddl=DDL_U_K_ONLY,
                                         ref_sql=ref_t_k, note=f"{fname} 在 u(k) 无 amount schema 下成功"))
    for sch, st in ((S_T3, "err"), (S_T3_V, "err"), (S_T3_U, "err")):
        v3.append(_r2_err_variant(_r2_with_loop(R2_FAMILIES["E_append_t"], 1), schema=sch,
                                  note=f"APPEND → LOOP 在 {sch is S_T3 and 'S_T' or (sch is S_T3_V and 'S_TV' or 'S_TU')} 下歧义"))
    v3.append(_r2_ok_variant(_r2_with_loop(R2_FAMILIES["E_append_t"], 1), ["amount"], [[9], [9], [2], [2]],
                             schema=S_TU_UK_ONLY, ddl=DDL_U_K_ONLY, ref_sql=ref_app_k,
                             note="APPEND 在 u(k) schema 下返回 {9,2} 各两次的多重集"))
    groups.append(_mt_r2_spec(
        3, "四 schema 对照矩阵（S_T / S_T+unused_v / S_TU 同名 / S_TU 右无 amount 同步 DDL）",
        ["A_from_t", "B_let_t", "D_loop_t", "E_append_t"], m3, v3))

    # MT-R2-04: value-preserving R vs L(R) vs L(L(R)) with NULL and duplicate multiplicity (DDL_DUP).
    t_dup_pairs = [[1, 9], [2, 2], [3, 5], [4, None], [5, 11]]
    t_app_pairs = t_dup_pairs + t_dup_pairs
    t_g_pairs = [[1, 18], [2, 4], [3, 10], [4, None], [5, 22]]
    ref_a = "SELECT id, amount FROM t"
    ref_e = "SELECT id, amount FROM t UNION ALL SELECT id, amount FROM t"
    ref_g = "SELECT id, amount * 2 AS amount FROM t"
    m4 = {
        "source": "from t\nappend (from t)\nselect {id, amount}\n",
        "schema": S_T3, "expected_status": "ok",
        "expected_columns": ["id", "amount"], "expected_rows": t_app_pairs,
        "reference_sql": ref_e, "ddl": DDL_DUP,
    }
    v4 = [
        _r2_ok_variant("from t\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_dup_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_a, note="L(R) 与 R 值多重集合及 NULL 保持"),
        _r2_ok_variant("from t\nloop (filter false)\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_dup_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_a, note="L(L(R)) 与 R 值多重集合及 NULL 保持"),
        _r2_ok_variant("from t\nappend (from t)\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_app_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_e, note="APPEND 后 L(R) 行 multiplicity 翻倍精确保持（10 行）"),
        _r2_ok_variant("from t\nappend (from t)\nloop (filter false)\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_app_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_e, note="APPEND 后 L(L(R)) 行 multiplicity 与重复行保持"),
        _r2_ok_variant("from t\nderive {amount = amount * 2}\nselect {id, amount}\n", ["id", "amount"], t_g_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_g, note="G 算术覆盖基线值（含 NULL）"),
        _r2_ok_variant("from t\nderive {amount = amount * 2}\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_g_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_g, note="G 算术覆盖后 L(R) 值保持"),
        _r2_ok_variant("from t\nderive {amount = amount * 2}\nloop (filter false)\nloop (filter false)\nselect {id, amount}\n", ["id", "amount"], t_g_pairs,
                       schema=S_T3, ddl=DDL_DUP, ref_sql=ref_g, note="G 算术覆盖后 L(L(R)) 值保持"),
        _r2_ok_variant(R2_FAMILIES["C_let_select_t"] + "\nloop (filter false)\nloop (filter false)\nselect {id, amount}\n",
                       ["id", "amount"], t_dup_pairs, schema=S_T3, ddl=DDL_DUP, ref_sql=ref_a,
                       note="LET 显式投影 C 经 L(L(R)) 值保持"),
    ]
    groups.append(_mt_r2_spec(
        4, "关系值保持变形 R / L(R) / L(L(R))（DDL_DUP 含 NULL 与重复值，保留列顺序与 multiplicity）",
        ["A_from_t", "C_let_select_t", "E_append_t", "G_derive_amount_t"], m4, v4))

    # MT-R2-05: normal qualified access u.amount and re-bound x.amount.
    src_u = [{"index": 0, "table_paths": [["u"]], "role_only_direct": True}]
    m5 = {
        "source": _r2_with_loop(R2_FAMILIES["D_loop_t"], 1, R2_UQ),
        "schema": S_T3, "expected_status": "ok",
        "expected_columns": ["amount"], "expected_rows": [[90], [20]],
        "reference_sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
        "expected_sources": src_u,
    }
    v5 = []
    for fname in ("A_from_t", "B_let_t", "F_fn_realias_t"):
        v5.append(_r2_ok_variant(_r2_with_loop(R2_FAMILIES[fname], 1, R2_UQ), ["amount"], [[90], [20]],
                                 ref_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k",
                                 sources=src_u, note=f"{fname} 后 u.amount 稳定来自右关系 u"))
    v5.append(_r2_ok_variant(_r2_with_loop(R2_FAMILIES["E_append_t"], 1, R2_UQ), ["amount"], [[90], [90], [20], [20]],
                             ref_sql="SELECT u.amount FROM t JOIN u ON t.id = u.k UNION ALL SELECT u.amount FROM t JOIN u ON t.id = u.k",
                             sources=src_u, note="APPEND 后 u.amount 多重集合来自 u"))
    # Re-bound left x.amount via from x = q
    src_t = [{"index": 0, "table_paths": [["t"]], "role_only_direct": True}]
    for fname, rows, refsql in (
        ("A_from_t", [[9], [2]], "SELECT t.amount FROM t JOIN u ON t.id = u.k"),
        ("B_let_t", [[9], [2]], "SELECT t.amount FROM t JOIN u ON t.id = u.k"),
        ("D_loop_t", [[9], [2]], "SELECT t.amount FROM t JOIN u ON t.id = u.k"),
        ("E_append_t", [[9], [9], [2], [2]], ref_app_k),
    ):
        if fname == "B_let_t":
            src = "let inner_q = (from t)\nlet q = (from inner_q)\nfrom x = q\njoin u (x.id == u.k)\nselect {x.amount}\n"
        else:
            src = f"let q = (\n  {R2_FAMILIES[fname].replace(chr(10), chr(10) + '  ')}\n)\nfrom x = q\njoin u (x.id == u.k)\nselect {{x.amount}}\n"
        v5.append(_r2_ok_variant(src, ["amount"], rows, ref_sql=refsql, sources=src_t,
                                 note=f"{fname} 重绑定为 x 后 x.amount 稳定来自左关系 t"))
    groups.append(_mt_r2_spec(
        5, "正常限定访问变形（u.amount 稳定来自右、重绑定 x.amount 稳定来自左，含 lineage 校验）",
        ["A_from_t", "B_let_t", "D_loop_t", "E_append_t", "F_fn_realias_t"], m5, v5))

    # MT-R2-06: stage order permutations across S_T and S_TV.
    order_specs = [
        ("LET→LOOP→LOOP", "let q = (from t)\nfrom q\nloop (filter false)\n"),
        ("LOOP→LET→LOOP", "let q = (\nfrom t\nloop (filter false)\n)\nfrom q\nloop (filter false)\n"),
        ("APPEND→LOOP→LOOP", "from t\nappend (from t)\nloop (filter false)\nloop (filter false)\n"),
        ("SELECT→LET→LOOP", "let q = (\nfrom t\nselect {id, amount}\n)\nfrom q\nloop (filter false)\n"),
        ("DERIVE→LET→LOOP", "let q = (\nfrom t\nderive {amount = amount * 2}\n)\nfrom q\nloop (filter false)\n"),
    ]
    m6 = {
        "source": order_specs[0][1] + R2_J + "\n", "schema": S_T3,
        "expected_status": "error", "expected_diagnostic": "ambiguous_column",
    }
    v6 = []
    for label, prefix in order_specs:
        v6.append(_r2_err_variant(prefix + R2_J + "\n", schema=S_T3_V, note=f"{label} + 无关 v schema 独立预期 ambiguous_column"))
        v6.append(_r2_err_variant(prefix + R2_J + "\n", schema=S_T3_U, note=f"{label} + 完整 t/u schema 独立预期 ambiguous_column"))
    groups.append(_mt_r2_spec(
        6, "五种阶段顺序组合在 S_TV / S_TU 下的独立诊断对照（LET/LOOP/APPEND/SELECT/DERIVE）",
        ["LET", "LOOP", "APPEND", "SELECT", "DERIVE"], m6, v6))

    # MT-R2-07: real OPEN/CLOSED branch combinations with RQ structural evidence and exact stage diagnostics.
    m7 = {
        "source": "from u\nloop (filter false)\nselect {amount}\n",
        "schema": S_T3, "expected_status": "ok",
        "expected_columns": ["amount"], "expected_rows": [[90], [20]],
        "reference_sql": "SELECT amount FROM u",
        "expected_rq_loop_flags": {"initial_has_wildcard": True, "loop_decl_all_single": False},
    }
    v7 = [
        _r2_err_variant("from u\nloop (filter false)\njoin v (this.k == v.id)\nselect {amount}\n",
                        "ambiguous_column", S_T3,
                        note="【真 OPEN/OPEN initial 加新 OPEN v】u、v 均不在 S_T3 schema 中，LOOP 输出含独立 LoopWildcard origin，与 v.* 均开放，非限定 amount 歧义"),
        {
            "source": "from u\nloop (filter false | select {k, amount})\nselect {k, amount}\n",
            "schema": S_T3, "ddl": DDL_BASE,
            "expected_status": "stage_boundary", "expected_diagnostic": "unsupported_feature",
            "expected_columns": ["k", "amount"],
            "expected_rq_loop_flags": {"initial_has_wildcard": True, "loop_decl_all_single": True},
            "boundary_note": "【OPEN initial / CLOSED step】u 不在 S_T3 中故 initial 含 Wildcard（真 OPEN），step select {k, amount} 为闭投影（loop 声明列全 single）；语义 resolve 成功，SQL 后端显式 unsupported_feature 能力边界（不冒充 ambiguous_column）",
            "contract_note": "OPEN initial / CLOSED step 后端能力边界精确断言",
        },
        {
            "source": "from t\nloop (filter false | select {id, amount, dept} | join u (this.id == u.k))\nselect {id, amount}\n",
            "schema": S_T3, "ddl": DDL_BASE,
            "expected_status": "stage_boundary", "expected_diagnostic": "invalid_ir",
            "expected_columns": ["id", "amount"],
            "expected_rq_loop_flags": {"initial_has_wildcard": False, "loop_decl_all_single": True},
            "boundary_note": "【CLOSED initial / OPEN step】initial t 由 S_T3 闭 schema（无 Wildcard）；step 中 join OPEN u 引入未闭合来源，SQL 编译期显式报 invalid_ir（closed loop column counts do not match），记录真实阶段与诊断码，不伪装成 unsupported_feature 或 ambiguous_column",
            "contract_note": "CLOSED initial / OPEN step 后端 IR 显式诊断边界",
        },
        _r2_ok_variant("from t\nloop (filter false | select {id, amount, dept})\nselect {id, amount}\n",
                       ["id", "amount"], [[1, 9], [2, 2]], schema=S_T3, ref_sql="SELECT id, amount FROM t",
                       note="【CLOSED initial / CLOSED step】对照基线成功且值与参考 SQL 一致"),
        _r2_ok_variant("from t\nloop (filter false | select {this.*})\nselect {id, amount}\n",
                       ["id", "amount"], [[1, 9], [2, 2]], schema=S_T3, ref_sql="SELECT id, amount FROM t",
                       note="【this.* 非 OPEN step 证据】this.* 在闭 self_ref 上展开为闭列（白盒 is_closed()==True）"),
    ]
    for idx in (3, 4):
        v7[idx]["expected_rq_loop_flags"] = {"initial_has_wildcard": False, "loop_decl_all_single": True}
    groups.append(_mt_r2_spec(
        7, "OPEN/CLOSED initial × OPEN/CLOSED step 真实分支矩阵（RQ 结构证据 + 精确阶段诊断）",
        ["OPEN_u", "CLOSED_t"], m7, v7))

    # MT-R2-08: name-agnostic generalization on orders/items.
    ord_j = "join items (this.order_key == that.item_key)\nselect {price}\n"
    m8 = {
        "source": "let q = (from orders)\nfrom q\nloop (filter false)\n" + ord_j,
        "schema": S_ORDERS, "expected_status": "error", "expected_diagnostic": "ambiguous_column",
        "ddl": DDL_ORDERS,
    }
    v8 = [
        _r2_err_variant("from orders\nloop (filter false)\nloop (filter false)\n" + ord_j,
                        schema=S_ORDERS, ddl=DDL_ORDERS, note="orders 双 LOOP + OPEN items 下 price 歧义"),
        _r2_err_variant("from orders\nappend (from orders)\nloop (filter false)\n" + ord_j,
                        schema=S_ORDERS, ddl=DDL_ORDERS, note="orders APPEND → LOOP + OPEN items 下 price 歧义"),
        _r2_err_variant("from orders\nloop (filter false)\n" + ord_j, schema=S_ORDERS_V, ddl=DDL_ORDERS,
                        note="仅多给无关 v schema 时 orders price 仍歧义"),
        _r2_err_variant("from orders\nloop (filter false)\n" + ord_j, schema=S_ORDERS_FULL, ddl=DDL_ORDERS,
                        note="完整 orders/items 同名 price schema 下 price 歧义"),
        _r2_ok_variant("from orders\nloop (filter false)\n" + ord_j.replace("{price}", "{items.price}"),
                       ["price"], [[90], [20]], schema=S_ORDERS, ddl=DDL_ORDERS,
                       ref_sql="SELECT items.price FROM orders JOIN items ON orders.order_key = items.item_key",
                       sources=[{"index": 0, "table_paths": [["items"]], "role_only_direct": True}],
                       note="限定 items.price 在 orders S_ORDERS 下成功且来源属 items"),
        _r2_ok_variant("from orders\nloop (filter false)\n" + ord_j,
                       ["price"], [[9], [2]], schema=S_ORDERS_NO_PRICE, ddl=DDL_ORDERS_NO_PRICE,
                       ref_sql="SELECT orders.price FROM orders JOIN items ON orders.order_key = items.item_key",
                       note="items 物理 DDL 与 schema 同步为 item_key（无 price）时唯一左 price 成功"),
    ]
    groups.append(_mt_r2_spec(
        8, "跨名称泛化（orders/items、order_key/item_key/price）多 schema 正反变形",
        ["orders_let", "orders_loop2", "orders_append"], m8, v8))

    return groups


def _replace_diag_code(obs: dict[str, Any], new_code: str) -> dict[str, Any]:
    obs["diagnostic_code"] = new_code
    return obs


def run_r2_fault_injections(
    bin_path: str, specs_by_id: dict[str, dict[str, Any]]
) -> list[R5BResult]:
    out: list[R5BResult] = []
    hist_bin_p = Path(REPO_ROOT / FROZEN_R5B_R1_REL)
    hist_exists = hist_bin_p.is_file()
    hist_bin = str(hist_bin_p)
    hist_sha = sha256_file(hist_bin_p) if hist_exists else None
    hist_identity_ok = bool(hist_exists and hist_sha == FROZEN_R5B_R1_SHA256)

    def emit(
        n: int,
        desc: str,
        rec: dict[str, Any],
        extra_meta: dict[str, Any] | None = None,
        outcome: str | None = None,
        historical_dependency: bool = False,
    ) -> None:
        cid = f"R5B-FI-R2-{n:02d}"
        final_outcome = outcome or ("pass" if bool(rec.get("passed")) else "fail")
        passed = bool(rec["passed"]) and final_outcome == "pass"
        rec["outcome"] = final_outcome
        checks = {
            "baseline_ok": bool(rec.get("baseline_ok")),
            "mutated_rejected": bool(rec.get("mutated_rejected")),
            "restored_ok": bool(rec.get("restored_ok")),
            "original_obs_preserved": bool(rec.get("original_obs_preserved", True)),
            "injection_applied": bool(rec.get("injection_applied", True)),
            "outcome_pass": final_outcome == "pass",
        }
        out.append(R5BResult(
            cid, "r2_injections", "RI-06", bool(passed),
            f"{desc}: baseline_ok={rec.get('baseline_ok')} mutated_rejected={rec.get('mutated_rejected')} "
            f"injection_applied={rec.get('injection_applied')} outcome={final_outcome} "
            f"restored_ok={rec.get('restored_ok')} | {str(rec.get('mutated_judge_reason', ''))[:220]}",
            checks,
            {"fi_id": f"FI-R2-{n:02d}", "target_error": desc},
            {
                "injection": rec,
                "historical_dependency": bool(historical_dependency),
                "historical_outcome": final_outcome,
                **(extra_meta or {}),
            },
            outcome=final_outcome,
        ))

    def clean_main_spec(cid: str) -> dict[str, Any]:
        s = dict(specs_by_id[cid])
        s["variants"] = []
        return s

    # Historical round-1 observations are only executed after path existence and
    # SHA256 identity match the declared frozen candidate. Missing -> UNAVAILABLE;
    # mismatch/launch/timeout/SQLite trouble -> HARNESS_ERROR. Neither can count
    # as a rejected injected wrong observation.
    hist_obs_cache: dict[str, dict[str, Any]] = {}

    def real_hist_obs(spec: dict[str, Any]) -> dict[str, Any] | None:
        if not hist_identity_ok:
            return None
        key = spec["case_id"]
        if key not in hist_obs_cache:
            hist_obs_cache[key] = collect_observation(
                hist_bin, spec["source"], spec["schema"], spec["ddl"],
                spec.get("reference_sql"), run_aux=True,
            )
        return hist_obs_cache[key]

    def historical_case(n: int, cid: str, desc: str) -> None:
        sp = clean_main_spec(cid)
        base_obs = collect_observation(
            bin_path, sp["source"], sp["schema"], sp["ddl"],
            sp.get("reference_sql"), run_aux=True,
        )
        base_ok, base_reason, _ = judge_semantic(sp, base_obs)
        if hist_exists:
            h_obs = real_hist_obs(sp)
            precheck = evaluate_historical_wrong_success(
                h_obs, sp,
                expected_sha256=FROZEN_R5B_R1_SHA256, actual_sha256=hist_sha,
            )
        else:
            h_obs = None
            precheck = evaluate_historical_wrong_success(
                None, sp,
                expected_sha256=FROZEN_R5B_R1_SHA256, actual_sha256=None,
            )
        if precheck.get("ok") and h_obs is not None:
            rec = _four_step(sp, base_obs, lambda _m: copy.deepcopy(h_obs))
        else:
            rec = {
                "passed": False,
                "baseline_ok": bool(base_ok),
                "baseline_detail": base_reason[:400],
                "injection_applied": False,
                "mutated_rejected": False,
                "mutated_failed_checks": [],
                "mutated_judge_reason": (
                    f"historical observation precheck {precheck.get('status')}: "
                    f"{precheck.get('reason')}"
                ),
                "restored_ok": bool(base_ok),
                "original_obs_preserved": True,
                "before_rc": base_obs.get("compile_rc"),
                "after_rc": h_obs.get("compile_rc") if isinstance(h_obs, dict) else None,
                "before_sqlite": (base_obs.get("sqlite") or {}).get("rows"),
                "after_sqlite": (
                    (h_obs.get("sqlite") or {}).get("rows")
                    if isinstance(h_obs, dict) else None
                ),
            }
        rec["historical_observation_precheck"] = precheck
        rec["historical_obs_was_wrong_success"] = bool(precheck.get("ok"))
        outcome, _ = _historical_final_outcome(precheck, rec)
        emit(
            n, desc, rec,
            {
                "historical_r5b_r1_sha256": hist_sha,
                "historical_r5b_r1_expected_sha256": FROZEN_R5B_R1_SHA256,
                "historical_r5b_r1_exists": hist_exists,
                "historical_obs_was_wrong_success": bool(precheck.get("ok")),
                "historical_obs_status": precheck.get("status"),
                "historical_obs_reason": precheck.get("reason"),
                "historical_observation_precheck": precheck,
                "historical_real_execution": bool(
                    precheck.get("status") in ("valid", "fail")
                ),
                "historical_source_rows": (
                    (h_obs.get("sqlite") or {}).get("rows")
                    if isinstance(h_obs, dict) and isinstance(h_obs.get("sqlite"), dict)
                    else None
                ),
            },
            outcome=outcome,
            historical_dependency=True,
        )

    historical_case(1, "R5B-R2-01", "FI-R2-01 正常 ambiguous_column 诊断正控制通过且拒绝错误成功替换")
    historical_case(2, "R5B-R2-02", "FI-R2-02 将 LET → LOOP 正确歧义观测替换为第一轮 R5B 历史错误成功响应")
    historical_case(3, "R5B-R2-04", "FI-R2-03 将连续双 LOOP 正确歧义观测替换为第一轮历史错误成功响应")
    historical_case(4, "R5B-R2-06", "FI-R2-04 将 APPEND → LOOP 正确歧义观测替换为第一轮历史错误成功响应")

    # FI-R2-05: unique field access that should succeed wrongly turned into ambiguous_column.
    sp14 = clean_main_spec("R5B-R2-14")
    obs14 = collect_observation(
        bin_path, sp14["source"], sp14["schema"], sp14["ddl"], sp14["reference_sql"]
    )
    def mut05(m: dict[str, Any]) -> dict[str, Any]:
        m["compile_rc"] = 1
        m["diagnostic_code"] = "ambiguous_column"
        m["sqlite"] = None
        return m
    rec05 = _four_step(sp14, obs14, mut05)
    emit(5, "FI-R2-05 将右表确证无 amount 时的合法唯一字段访问错误替换为 ambiguous_column",
         rec05)

    # FI-R2-06: replace correct u.amount source (values and lineage) with left amount.
    sp15 = clean_main_spec("R5B-R2-15")
    obs15 = collect_observation(
        bin_path, sp15["source"], sp15["schema"], sp15["ddl"], sp15["reference_sql"]
    )
    left_src = "from t\nloop (filter false)\nselect {amount}\n"
    left_obs = collect_observation(bin_path, left_src, S_T3, sp15["ddl"])
    rec06a = _four_step(sp15, obs15, lambda m: _replace_sqlite_rows(m, (left_obs.get("sqlite") or {}).get("rows", [])))
    rec06b = _four_step(sp15, obs15, lambda m: _replace_lineage_from(m, left_obs))
    rec06 = {
        "passed": rec06a["passed"] and rec06b["passed"],
        "baseline_ok": rec06a["baseline_ok"] and rec06b["baseline_ok"],
        "mutated_rejected": rec06a["mutated_rejected"] and rec06b["mutated_rejected"],
        "injection_applied": rec06a["injection_applied"] and rec06b["injection_applied"],
        "restored_ok": rec06a["restored_ok"] and rec06b["restored_ok"],
        "original_obs_preserved": rec06a["original_obs_preserved"] and rec06b["original_obs_preserved"],
        "before_rc": rec06a["before_rc"], "after_rc": rec06a["after_rc"],
        "before_sqlite": rec06a["before_sqlite"], "after_sqlite": rec06a["after_sqlite"],
        "mutated_judge_reason": f"value[{rec06a['mutated_judge_reason'][:120]}] lineage[{rec06b['mutated_judge_reason'][:120]}]",
    }
    emit(6, "FI-R2-06 将正确 u.amount 值/来源替换为左侧 t.amount", rec06)

    # FI-R2-07: deduplicate APPEND multiplicity rows.
    app_src14 = _r2_with_loop("from t\nappend (from t)", 1)
    spec_app14 = _sem_spec(
        "R5B-R2-FI-APP", "RI-06", app_src14, S_TU_UK_ONLY, "ok",
        expected_columns=["amount"], expected_rows=[[9], [2], [9], [2]],
        reference_sql="SELECT t.amount FROM t JOIN u ON t.id = u.k UNION ALL SELECT t.amount FROM t JOIN u ON t.id = u.k",
        ddl=DDL_U_K_ONLY, ordered=False,
    )
    obs_app14 = collect_observation(
        bin_path, spec_app14["source"], spec_app14["schema"], spec_app14["ddl"],
        spec_app14["reference_sql"],
    )
    def mut07(m: dict[str, Any]) -> dict[str, Any]:
        rows = (m.get("sqlite") or {}).get("rows") or []
        seen: list[list[Any]] = []
        for r in rows:
            if r not in seen:
                seen.append(r)
        m["sqlite"]["rows"] = seen
        return m
    rec07 = _four_step(spec_app14, obs_app14, mut07)
    emit(7, "FI-R2-07 将 APPEND 正确多重集合删除重复行（4 行压成 2 行）", rec07)

    # FI-R2-08: unrelated-schema invariance pair, one side changed to another diagnostic.
    spec_r2_01_a = clean_main_spec("R5B-R2-01")
    spec_r2_01_tv = {**spec_r2_01_a, "schema": S_T3_V}
    a_obs = collect_observation(bin_path, spec_r2_01_a["source"], S_T3, spec_r2_01_a["ddl"])
    b_obs = collect_observation(bin_path, spec_r2_01_tv["source"], S_T3_V, spec_r2_01_tv["ddl"])
    before_b = copy.deepcopy(b_obs)
    mut_b = copy.deepcopy(b_obs)
    mut_b["compile_rc"] = 1
    mut_b["diagnostic_code"] = "undefined_ident"
    pair_ok, pair_reason = judge_schema_invariance(a_obs, b_obs)
    mut_pair_ok, mut_pair_reason = judge_schema_invariance(a_obs, mut_b)
    rest_pair_ok, _ = judge_schema_invariance(a_obs, b_obs)
    sem_a_ok, _, _ = judge_semantic(spec_r2_01_a, a_obs)
    sem_b_ok, _, _ = judge_semantic(spec_r2_01_tv, b_obs)
    rec08 = {
        "passed": bool(pair_ok and sem_a_ok and sem_b_ok and mut_b != b_obs and not mut_pair_ok and rest_pair_ok and b_obs == before_b),
        "baseline_ok": bool(pair_ok and sem_a_ok and sem_b_ok),
        "injection_applied": mut_b != b_obs,
        "mutated_rejected": not mut_pair_ok,
        "restored_ok": rest_pair_ok,
        "original_obs_preserved": b_obs == before_b,
        "before_rc": a_obs.get("compile_rc"), "after_rc": mut_b.get("compile_rc"),
        "before_sqlite": (a_obs.get("sqlite") or {}).get("rows") if a_obs.get("sqlite") else None,
        "after_sqlite": None,
        "mutated_judge_reason": f"base[{pair_reason}] mut[{mut_pair_reason}]",
    }
    emit(8, "FI-R2-08 无关 schema 对照组中一侧被改为另一诊断（undefined_ident）必须识别", rec08)

    return out


def _r2_metamorphic_extra_stats(results: list[Any]) -> dict[str, Any]:
    mt_items = [r for r in results if _r_field(r, "section") == "r2_metamorphic"]
    reg_items = [r for r in results if _r_field(r, "section") == "r2_regressions"]
    fams: set[str] = set()

    def sum_exec(rows: list[Any]) -> dict[str, int]:
        return {
            "prql_relations_checked": sum(((_r_field(r, "meta", {}) or {}).get("execution_stats") or {}).get("prql_relation_variants", 0) for r in rows),
            "sqlite_executions_attempted": sum(((_r_field(r, "meta", {}) or {}).get("execution_stats") or {}).get("sqlite_executions_attempted", 0) for r in rows),
            "sqlite_executions_succeeded": sum(((_r_field(r, "meta", {}) or {}).get("execution_stats") or {}).get("sqlite_executions_succeeded", 0) for r in rows),
            "cli_diagnostic_results_observed": sum(((_r_field(r, "meta", {}) or {}).get("execution_stats") or {}).get("diagnostic_checks_passed", 0) for r in rows),
        }

    for r in mt_items:
        for f in (_r_field(r, "meta", {}) or {}).get("input_families") or []:
            fams.add(f)
    return {
        "metamorphic_group_count": len(mt_items),
        "mt04_r2_groups_passed": sum(1 for r in mt_items if _r_field(r, "passed", False)),
        "distinct_input_families_declared": sorted(fams),
        "input_family_group_coverage_count": len(fams),
        "mt_prql_variants_and_exec": sum_exec(mt_items),
        "regression_prql_variants_and_exec": sum_exec(reg_items),
        "note": "按主案例汇总组数/变体数/执行次数；维度不交叉相加冒充独立案例总数。",
    }


def _r2_literal_table(results: list[Any]) -> list[dict[str, Any]]:
    r18 = next((r for r in results if _r_field(r, "case_id") == "R5B-R2-18"), None)
    if r18 is None:
        return []
    meta = _r_field(r18, "meta", {}) or {}
    notes = []
    spec_list = build_r2_regression_specs()
    spec18 = next(s for s in spec_list if s["case_id"] == "R5B-R2-18")
    contract_items = [{"label": "R2-18 主例（纯 Literal LOOP + OPEN u）", "note": "已裁决/保留既有 Literal LOOP 兼容行为", "status": "adjudicated_compat"}]
    for i, v in enumerate(spec18["variants"]):
        contract_items.append({
            "label": f"R2-18 变体 {i}",
            "note": v.get("contract_note", ""),
            "status": v.get("characterization_status", "adjudicated_compat"),
        })
    new_main = meta.get("main_observation") or {}
    old_main = meta.get("round1_observation") or {}
    rows_out = [{
        "label": contract_items[0]["label"],
        "characterization_status": contract_items[0]["status"],
        "round1_r5b_observation": old_main,
        "r5b_r2_new_observation": new_main,
        "changed": old_main.get("compile_rc") != new_main.get("compile_rc")
        or old_main.get("diagnostic_code") != new_main.get("diagnostic_code")
        or (old_main.get("rows") or []) != (new_main.get("rows") or []),
        "contract_note": contract_items[0]["note"],
    }]
    old_vars = meta.get("round1_variant_observations") or []
    for i, item in enumerate(contract_items[1:]):
        vo = (meta.get("variant_observations") or [])[i] if i < len(meta.get("variant_observations") or []) else {}
        ov = old_vars[i] if i < len(old_vars) else {}
        changed = (
            ov.get("compile_rc") != vo.get("compile_rc")
            or ov.get("diagnostic_code") != vo.get("diagnostic_code")
            or sorted(json.dumps(r, ensure_ascii=False) for r in (ov.get("rows") or []))
            != sorted(json.dumps(r, ensure_ascii=False) for r in (vo.get("rows") or []))
        )
        rows_out.append({
            "label": item["label"],
            "characterization_status": item["status"],
            "round1_r5b_observation": ov,
            "r5b_r2_new_observation": vo,
            "changed": changed,
            "contract_note": item["note"],
        })
    return rows_out
