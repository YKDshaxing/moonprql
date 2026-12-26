#!/usr/bin/env python3
"""Batch 1B final closure acceptance suite.

Independent semantic closure for B01 (passive wildcard duplicate slots),
metamorphic properties, targeted fault injections and (when available)
NB01/NB02 evidence checks. All expectations are derived from the formal
contract, never from the candidate's current output. Every probe runs the real
production CLI subcommands and executes SQL against a fresh in-memory SQLite
database. Normal execution and fault injections share ``judge_probe``.
"""

from __future__ import annotations

import copy
import hashlib
import json
import sqlite3
import subprocess
import time
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parent.parent

SUITE_NAME = "batch1b-final-closure"
VERIFIER_FILES = (
    "scripts/semantic_batch1b_closure.py",
    "scripts/semantic_r5b_suite.py",
    "scripts/test_sqlite_schema_identity.py",
)

FIXED_IDS = [f"C{i:02d}" for i in range(1, 21)]
MT_IDS = [f"MT-C{i:02d}" for i in range(1, 11)]
FI_IDS = [f"FI-C{i:02d}" for i in range(1, 9)]
REQUIRED_CASE_IDS = FIXED_IDS + MT_IDS + FI_IDS

FROZEN_R5B_R2_REL = "_build/cli-batch1b-r5b-r2/moonprql.exe"
FROZEN_R5B_R2_SHA256 = "41a243dad38a5fec066cface348657577ca68e1761f87d4bae64d3e9a5dd20b6"


def sha256_file(path: str | Path) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def verifier_sha_map() -> dict[str, str | None]:
    out: dict[str, str | None] = {}
    for rel in VERIFIER_FILES:
        p = REPO_ROOT / rel
        out[rel] = sha256_file(p) if p.is_file() else None
    return out


# ---------------------------------------------------------------------------
# Fixtures (independent DDL + schema declarations)
# ---------------------------------------------------------------------------

T_COLS = ["id", "amount", "dept"]
U_COLS = ["k", "amount"]


def schema_of(*entries: tuple[list[str], list[str]]) -> dict[str, Any]:
    return {
        "tables": [
            {"path": list(path), "columns": list(cols)}
            for path, cols in entries
        ]
    }


S_TU = schema_of((["t"], T_COLS), (["u"], U_COLS))
DDL_TU = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);\n"
)
DDL_TU_LEFT = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 9, 7), (2, 2, 8), (3, 13, 9);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);\n"
)
S_P = schema_of((["p"], ["id", "parent_id", "amount"]))
DDL_P = (
    "CREATE TABLE p (id INTEGER, parent_id INTEGER, amount INTEGER);\n"
    "INSERT INTO p VALUES (1, NULL, 10), (2, 1, 20), (3, 1, 30), (4, 2, 40);\n"
)
S_ORDERS = schema_of(
    (["orders"], ["order_id", "price"]),
    (["items"], ["item_key", "price"]),
)
DDL_ORDERS = (
    "CREATE TABLE orders (order_id INTEGER, price INTEGER);\n"
    "INSERT INTO orders VALUES (1, 9), (2, 2);\n"
    "CREATE TABLE items (item_key INTEGER, price INTEGER);\n"
    "INSERT INTO items VALUES (1, 90), (2, 20);\n"
)
S_ABC = schema_of(
    (["a"], ["id", "amount"]),
    (["b"], ["k", "amount"]),
    (["c"], ["m", "amount"]),
)
DDL_ABC = (
    "CREATE TABLE a (id INTEGER, amount INTEGER);\n"
    "INSERT INTO a VALUES (1, 10), (2, 20);\n"
    "CREATE TABLE b (k INTEGER, amount INTEGER);\n"
    "INSERT INTO b VALUES (1, 100), (2, 200);\n"
    "CREATE TABLE c (m INTEGER, amount INTEGER);\n"
    "INSERT INTO c VALUES (1, 1000), (2, 2000);\n"
)
DDL_EQUAL = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 50, 7), (2, 50, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 50), (2, 50);\n"
)
DDL_PERTURB_T = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 19, 7), (2, 12, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 90), (2, 20);\n"
)
DDL_PERTURB_U = (
    "CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);\n"
    "INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);\n"
    "CREATE TABLE u (k INTEGER, amount INTEGER);\n"
    "INSERT INTO u VALUES (1, 190), (2, 120);\n"
)

WRAP_X = (
    "let wrap = rel -> (\n"
    "  from x = rel\n"
    "  select {x.*}\n"
    ")\n\n"
)
WRAP_JOIN = WRAP_X + "from t\njoin u (t.id == u.k)\nwrap\n"


def probe(
    label: str,
    source: str,
    schema: dict[str, Any] | None,
    expected: dict[str, Any],
    ddl: str = DDL_TU,
    strict: bool = False,
) -> dict[str, Any]:
    return {
        "label": label,
        "source": source,
        "schema": schema,
        "ddl": ddl,
        "strict": strict,
        "expected": expected,
    }


# ---------------------------------------------------------------------------
# CLI / SQLite observation layer
# ---------------------------------------------------------------------------


def run_cli(
    bin_path: str, args: list[str], source: str, timeout: float = 30.0
) -> dict[str, Any]:
    try:
        proc = subprocess.run(
            [str(bin_path), *args, "--error-format", "json"],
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
            "json_diagnostic": False,
            "timeout": True,
        }
    except OSError as exc:
        return {
            "rc": -998,
            "stdout": "",
            "stderr": str(exc),
            "code": "harness_oserror",
            "message": str(exc),
            "json_diagnostic": False,
            "timeout": False,
        }
    so = proc.stdout
    se = proc.stderr
    code = None
    msg = None
    json_ok = False
    for line in se.splitlines():
        s = line.strip()
        if s.startswith("{"):
            try:
                obj = json.loads(s)
            except json.JSONDecodeError:
                continue
            if isinstance(obj, dict) and "code" in obj:
                code = obj.get("code")
                msg = obj.get("message")
                json_ok = True
                break
    return {
        "rc": proc.returncode,
        "stdout": so.strip(),
        "stderr": se[:1000],
        "code": code,
        "message": msg,
        "json_diagnostic": json_ok,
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


def _schema_args(schema: dict[str, Any] | None) -> list[str]:
    if schema is None:
        return []
    return ["--schema-json", json.dumps(schema, ensure_ascii=False, separators=(",", ":"))]


def _policy_args(strict: bool) -> list[str]:
    return ["--strict-duplicate-aliases"] if strict else []


def collect_obs(
    bin_path: str,
    source: str,
    schema: dict[str, Any] | None,
    ddl: str,
    strict: bool = False,
    run_aux: bool = True,
) -> dict[str, Any]:
    sargs = _schema_args(schema)
    pargs = _policy_args(strict)
    comp_args = ["compile", "--target", "sql.sqlite", "--no-signature", *pargs, *sargs]
    comp = run_cli(bin_path, comp_args, source)
    obs: dict[str, Any] = {
        "compile_rc": comp["rc"],
        "sql": comp["stdout"] if comp["rc"] == 0 and comp["stdout"] else None,
        "diagnostic_code": comp["code"],
        "diagnostic_message": comp["message"],
        "diagnostic_json_ok": bool(comp["json_diagnostic"]),
        "compile_stderr": comp["stderr"] if comp["rc"] != 0 else "",
        "compile_timeout": bool(comp["timeout"]),
        "sqlite": None,
    }
    if comp["rc"] == 0 and obs["sql"]:
        obs["sqlite"] = exec_sqlite(obs["sql"], ddl)
    if run_aux:
        r_res = run_cli(bin_path, ["resolve", "--json", *pargs, *sargs], source)
        rq = None
        if r_res["rc"] == 0:
            try:
                rq = json.loads(r_res["stdout"])
            except json.JSONDecodeError:
                rq = None
        obs.update({
            "resolve_rc": r_res["rc"],
            "rq": rq,
            "rq_error_code": r_res["code"] if r_res["rc"] != 0 else None,
            "rq_error_message": r_res["message"] if r_res["rc"] != 0 else None,
            "rq_timeout": bool(r_res["timeout"]),
            "rq_diagnostic_json_ok": bool(r_res["json_diagnostic"]),
        })
        l_res = run_cli(bin_path, ["lineage", "--json", *pargs, *sargs], source)
        lin = None
        if l_res["rc"] == 0:
            try:
                lin = json.loads(l_res["stdout"])
            except json.JSONDecodeError:
                lin = None
        obs.update({
            "lineage_rc": l_res["rc"],
            "lineage": lin,
            "lineage_error_code": l_res["code"] if l_res["rc"] != 0 else None,
            "lineage_error_message": l_res["message"] if l_res["rc"] != 0 else None,
            "lineage_timeout": bool(l_res["timeout"]),
            "lineage_diagnostic_json_ok": bool(l_res["json_diagnostic"]),
        })
        d_res = run_cli(
            bin_path, ["lineage", "--detailed", "--json", *pargs, *sargs], source
        )
        dlin = None
        if d_res["rc"] == 0:
            try:
                dlin = json.loads(d_res["stdout"])
            except json.JSONDecodeError:
                dlin = None
        obs.update({
            "detailed_rc": d_res["rc"],
            "detailed": dlin,
            "detailed_error_code": d_res["code"] if d_res["rc"] != 0 else None,
            "detailed_error_message": d_res["message"] if d_res["rc"] != 0 else None,
            "detailed_timeout": bool(d_res["timeout"]),
            "detailed_diagnostic_json_ok": bool(d_res["json_diagnostic"]),
        })
    return obs


# ---------------------------------------------------------------------------
# Observation extraction / shared judge
# ---------------------------------------------------------------------------


def extract_rq_columns(rq: Any) -> list[Any] | None:
    if not isinstance(rq, dict):
        return None
    rel = rq.get("relation")
    if not isinstance(rel, dict):
        return None
    cols = rel.get("columns")
    if not isinstance(cols, list):
        return None
    out: list[Any] = []
    for c in cols:
        if not isinstance(c, dict):
            return None
        kind = c.get("kind")
        if kind == "single":
            out.append(c.get("name"))
        elif kind == "all":
            out.append("*")
        else:
            out.append(c.get("name"))
    return out


def extract_lineage_columns(obs: dict[str, Any]) -> list[dict[str, Any]] | None:
    lin = obs.get("lineage")
    if not isinstance(lin, dict):
        return None
    cols = lin.get("columns")
    if not isinstance(cols, list):
        return None
    out: list[dict[str, Any]] = []
    for c in cols:
        if not isinstance(c, dict):
            return None
        sources = []
        for s in c.get("sources") or []:
            if isinstance(s, dict):
                sources.append({
                    "qualified_name": s.get("qualified_name"),
                    "table_alias": s.get("table_alias"),
                    "column": s.get("column"),
                })
        out.append({
            "index": c.get("index"),
            "cid": c.get("cid"),
            "name": c.get("name"),
            "sources": sources,
        })
    return out


def extract_detailed_lineage_columns(obs: dict[str, Any]) -> list[dict[str, Any]] | None:
    det = obs.get("detailed")
    if not isinstance(det, dict):
        return None
    lin = det.get("lineage")
    if not isinstance(lin, dict):
        return None
    cols = lin.get("columns")
    if not isinstance(cols, list):
        return None
    out: list[dict[str, Any]] = []
    for c in cols:
        if not isinstance(c, dict):
            return None
        sources = []
        for s in c.get("sources") or []:
            if isinstance(s, dict):
                sources.append({
                    "qualified_name": s.get("qualified_name"),
                    "table_alias": s.get("table_alias"),
                    "column": s.get("column"),
                })
        out.append({
            "index": c.get("index"),
            "cid": c.get("cid"),
            "name": c.get("name"),
            "sources": sources,
        })
    return out


def source_key(src: dict[str, Any]) -> str:
    alias = src.get("table_alias")
    col = src.get("column")
    if alias and col:
        return f"{alias}.{col}"
    return str(src.get("qualified_name") or "")


def semantic_signature(obs: dict[str, Any]) -> dict[str, Any] | None:
    cols = extract_lineage_columns(obs)
    rq_cols = extract_rq_columns(obs.get("rq"))
    sq = obs.get("sqlite")
    if cols is None or rq_cols is None or not isinstance(sq, dict) or not sq.get("ok"):
        return None
    names = [c["name"] for c in cols]
    sources = [[source_key(s) for s in c["sources"]] for c in cols]
    return {
        "names": names,
        "rq_names": rq_cols,
        "sources": sources,
        "rows": sq.get("rows"),
    }


def judge_probe(spec: dict[str, Any], obs: dict[str, Any] | None) -> tuple[bool, str, dict[str, bool]]:
    """Shared semantic judge used by fixed cases, MT and fault injection."""
    if obs is None:
        return False, "observation missing", {"observation": False}
    exp = spec["expected"]
    status = exp["status"]
    checks: dict[str, bool] = {}
    reasons: list[str] = []

    if status == "error":
        code = exp["expected_diagnostic"]
        timeout_any = any(
            bool(obs.get(k))
            for k in ("compile_timeout", "rq_timeout", "lineage_timeout", "detailed_timeout")
        )
        compile_bad = (
            obs.get("compile_rc") == 1
            and obs.get("diagnostic_code") == code
            and bool(obs.get("diagnostic_json_ok"))
            and not obs.get("compile_timeout")
        )
        msg_ok = True
        contains = exp.get("diagnostic_message_contains")
        if contains:
            msg_ok = all(str(x) in str(obs.get("diagnostic_message") or "") for x in contains)
        resolve_bad = (
            obs.get("resolve_rc") == 1
            and obs.get("rq_error_code") == code
            and bool(obs.get("rq_diagnostic_json_ok"))
        )
        lineage_bad = (
            obs.get("lineage_rc") == 1
            and obs.get("lineage_error_code") == code
            and bool(obs.get("lineage_diagnostic_json_ok"))
        )
        detailed_bad = (
            obs.get("detailed_rc") == 1
            and obs.get("detailed_error_code") == code
            and bool(obs.get("detailed_diagnostic_json_ok"))
        )
        no_sqlite = obs.get("sqlite") is None
        checks = {
            "compile_diagnostic": bool(compile_bad and msg_ok),
            "resolve_diagnostic": bool(resolve_bad),
            "lineage_diagnostic": bool(lineage_bad),
            "detailed_lineage_diagnostic": bool(detailed_bad),
            "no_timeout": not timeout_any,
            "no_sqlite_on_error": no_sqlite,
        }
        ok = all(checks.values())
        reasons.append(
            f"expected error={code}; compile_rc={obs.get('compile_rc')} "
            f"diag={obs.get('diagnostic_code')} msg={str(obs.get('diagnostic_message'))[:120]}; "
            f"resolve_rc={obs.get('resolve_rc')} rq_code={obs.get('rq_error_code')}; "
            f"lineage_rc={obs.get('lineage_rc')} lin_code={obs.get('lineage_error_code')}; "
            f"detailed_rc={obs.get('detailed_rc')} det_code={obs.get('detailed_error_code')}"
        )
        return bool(ok), "; ".join(reasons), checks

    # expected success
    exp_cols = exp.get("columns")
    exp_rows = exp.get("rows")
    exp_sources = exp.get("sources")
    exp_cid_groups = exp.get("distinct_cid_groups", [])
    compile_ok = (
        obs.get("compile_rc") == 0
        and isinstance(obs.get("sql"), str)
        and bool(obs.get("sql", "").strip())
        and obs.get("diagnostic_code") is None
        and not obs.get("compile_timeout")
    )
    sq = obs.get("sqlite")
    sqlite_ok = bool(isinstance(sq, dict) and sq.get("ok"))
    sqlite_values_ok = False
    sqlite_detail = "sqlite not ok"
    if sqlite_ok:
        col_count_ok = exp_cols is None or len(sq.get("cols") or []) == len(exp_cols)
        rows_ok = exp_rows is None or sq.get("rows") == exp_rows
        sqlite_values_ok = bool(col_count_ok and rows_ok)
        sqlite_detail = (
            f"sqlite_ok={sqlite_ok} cols_n={len(sq.get('cols') or [])} "
            f"rows_ok={rows_ok} got_rows={sq.get('rows')}"
        )
    ref_ok = True
    ref_detail = ""
    ref_sql = exp.get("reference_sql")
    if ref_sql is not None:
        ref = exec_sqlite(ref_sql, spec["ddl"])
        ref_ok = bool(
            ref.get("ok")
            and exp_rows is None
            or (ref.get("ok") and ref.get("rows") == exp_rows)
        )
        # exact reference equality always required against candidate rows
        ref_ok = bool(
            ref.get("ok")
            and isinstance(sq, dict)
            and sq.get("ok")
            and sq.get("rows") == ref.get("rows")
            and exp_rows is not None
            and ref.get("rows") == exp_rows
        )
        ref_detail = f"ref_ok={ref_ok} ref_rows={ref.get('rows')}"

    rq_cols = extract_rq_columns(obs.get("rq")) if obs.get("resolve_rc") == 0 else None
    rq_ok = rq_cols is not None and rq_cols == exp_cols
    lin_cols = extract_lineage_columns(obs) if obs.get("lineage_rc") == 0 else None
    det_cols = extract_detailed_lineage_columns(obs) if obs.get("detailed_rc") == 0 else None
    lineage_names_ok = False
    lineage_sources_ok = False
    distinct_cids_ok = False
    detailed_ok = False
    lineage_detail = "lineage missing"
    if lin_cols is not None:
        names = [c["name"] for c in lin_cols]
        lineage_names_ok = exp_cols is None or names == exp_cols
        if exp_sources is not None and len(exp_sources) == len(lin_cols):
            got_sources = [
                [source_key(s) for s in c["sources"]]
                for c in lin_cols
            ]
            lineage_sources_ok = all(
                exp_sources[i] is None or got_sources[i] == exp_sources[i]
                for i in range(len(exp_sources))
            )
        elif exp_sources is None:
            lineage_sources_ok = True
        else:
            lineage_sources_ok = False
        distinct_cids_ok = True
        for group in exp_cid_groups:
            cids = [lin_cols[i].get("cid") for i in group if i < len(lin_cols)]
            if len(cids) != len(group) or len(set(cids)) != len(group) or any(c is None for c in cids):
                distinct_cids_ok = False
                break
        if det_cols is not None and len(det_cols) == len(lin_cols):
            det_names = [c["name"] for c in det_cols]
            det_sources = [
                [source_key(s) for s in c["sources"]]
                for c in det_cols
            ]
            got_sources = [
                [source_key(s) for s in c["sources"]]
                for c in lin_cols
            ]
            details_src_match = (
                exp_sources is None
                or all(
                    exp_sources[i] is None or det_sources[i] == exp_sources[i]
                    for i in range(len(exp_sources))
                )
            )
            detailed_ok = bool(
                det_names == names
                and det_sources == got_sources
                and details_src_match
                and len(det_cols) == len(names)
            )
        lineage_detail = (
            f"lin_names={names} exp={exp_cols} names_ok={lineage_names_ok} "
            f"src_ok={lineage_sources_ok} cid_groups_ok={distinct_cids_ok} det_ok={detailed_ok}"
        )
    checks = {
        "compile": bool(compile_ok),
        "sqlite": bool(sqlite_values_ok),
        "reference_sql": bool(ref_ok),
        "rq_columns": bool(rq_ok),
        "lineage_names": bool(lineage_names_ok),
        "lineage_sources": bool(lineage_sources_ok),
        "lineage_distinct_cids": bool(distinct_cids_ok),
        "detailed_lineage": bool(detailed_ok),
    }
    ok = all(checks.values())
    reasons.append(f"{sqlite_detail} rq_cols={rq_cols} exp_cols={exp_cols} {ref_detail} {lineage_detail}")
    return bool(ok), " | ".join(reasons), checks


def run_probe(
    bin_path: str, spec: dict[str, Any]
) -> tuple[dict[str, Any], dict[str, Any]]:
    obs = collect_obs(
        bin_path,
        spec["source"],
        spec["schema"],
        spec["ddl"],
        strict=bool(spec.get("strict", False)),
    )
    ok, reason, checks = judge_probe(spec, obs)
    result = {
        "label": spec["label"],
        "passed": bool(ok),
        "detail": reason,
        "checks": checks,
        "expected": spec["expected"],
        "source": spec["source"],
        "schema": spec["schema"],
        "strict": bool(spec.get("strict", False)),
        "observation_summary": {
            "compile_rc": obs.get("compile_rc"),
            "diagnostic_code": obs.get("diagnostic_code"),
            "diagnostic_message": obs.get("diagnostic_message"),
            "sql": obs.get("sql"),
            "sqlite_cols": (obs.get("sqlite") or {}).get("cols") if isinstance(obs.get("sqlite"), dict) else None,
            "sqlite_rows": (obs.get("sqlite") or {}).get("rows") if isinstance(obs.get("sqlite"), dict) else None,
            "rq_columns": extract_rq_columns(obs.get("rq")),
            "lineage_columns": [
                {
                    "name": c.get("name"),
                    "cid": c.get("cid"),
                    "sources": [s.get("qualified_name") for s in c.get("sources", [])],
                }
                for c in (extract_lineage_columns(obs) or [])
            ],
        },
    }
    return result, obs


# ---------------------------------------------------------------------------
# Fixed closure cases C01..C20
# ---------------------------------------------------------------------------


def build_fixed_cases() -> list[dict[str, Any]]:
    amb = {"status": "error", "expected_diagnostic": "ambiguous_column"}
    cases: list[dict[str, Any]] = []

    def add(cid: str, title: str, probes: list[dict[str, Any]], contract: str = "") -> None:
        cases.append({
            "case_id": cid,
            "section": "fixed_regressions",
            "title": title,
            "contract": contract,
            "probes": probes,
        })

    add(
        "C01", "原始反例：函数 wildcard 后普通 amount",
        [probe("C01-main", WRAP_JOIN + "select {amount}\n", S_TU, amb)],
        "function re-alias + passive x.* keeps both amount slots; unqualified amount ambiguous_column",
    )
    add(
        "C02", "普通 wildcard select {*}",
        [probe("C02-main", "let wrap = rel -> (\n  from x = rel\n  select {*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C03", "this wildcard select {this.*}",
        [probe("C03-main", "let wrap = rel -> (\n  from x = rel\n  select {this.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C04", "无额外投影的 identity relation function",
        [probe("C04-main", "let wrap = rel -> (from x = rel)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C05", "限定访问 x.amount",
        [probe("C05-main", WRAP_X + "let wrap2 = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.amount}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap2\n", S_TU, amb)],
    )
    add(
        "C06", "函数内部普通 amount 访问",
        [probe("C06-main", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n  select {amount}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, amb)],
    )
    add(
        "C07", "LET 导出对照",
        [probe("C07-main", "let q = (\n  from t\n  join u (t.id == u.k)\n)\n\nfrom x = q\nselect {x.*}\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C08", "右侧先展开 select {u.*, t.*} 再函数包装",
        [probe("C08-main", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {u.*, t.*}\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C09", "左侧先展开 select {t.*, u.*} 再函数包装",
        [probe("C09-main", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C10", "完整 wildcard 合法输出（5 槽位）",
        [probe(
            "C10-main", WRAP_JOIN,
            S_TU,
            {
                "status": "ok",
                "columns": ["id", "amount", "dept", "k", "amount"],
                "rows": [[1, 9, 7, 1, 90], [2, 2, 8, 2, 20]],
                "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
                "distinct_cid_groups": [[1, 4]],
                "reference_sql": "SELECT t.id, t.amount, t.dept, u.k, u.amount FROM t JOIN u ON t.id = u.k",
            },
        )],
        "wildcard alone succeeds; logical names preserve both amount; values/order/sources per ordinal",
    )
    add(
        "C11", "仍可唯一解析的字段",
        [probe(
            "C11-main", WRAP_JOIN + "select {id, k, dept}\n",
            S_TU,
            {
                "status": "ok",
                "columns": ["id", "k", "dept"],
                "rows": [[1, 1, 7], [2, 2, 8]],
                "sources": [["t.id"], ["u.k"], ["t.dept"]],
            },
        )],
    )
    add(
        "C12", "显式消歧并保持来源",
        [
            probe(
                "C12-main",
                WRAP_X + "from t\njoin u (t.id == u.k)\nselect {id = t.id, left_amount = t.amount, right_amount = u.amount}\nwrap\nselect {id, left_amount, right_amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "left_amount", "right_amount"],
                    "rows": [[1, 9, 90], [2, 2, 20]],
                    "sources": [["t.id"], ["t.amount"], ["u.amount"]],
                },
            )
        ],
    )
    add(
        "C13", "连续两次 select {x.*}",
        [probe("C13-main", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb)],
    )
    add(
        "C14", "两层关系函数包装",
        [
            probe("C14-main", "let wrap_a = rel -> (\n  from x = rel\n  select {x.*}\n)\nlet wrap_b = rel -> (\n  from y = rel\n  select {y.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap_a\nwrap_b\nselect {amount}\n", S_TU, amb),
            probe(
                "C14-full",
                "let wrap_a = rel -> (\n  from x = rel\n  select {x.*}\n)\nlet wrap_b = rel -> (\n  from y = rel\n  select {y.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap_a\nwrap_b\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount", "dept", "k", "amount"],
                    "rows": [[1, 9, 7, 1, 90], [2, 2, 8, 2, 20]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
                    "distinct_cid_groups": [[1, 4]],
                },
            ),
        ],
    )
    add(
        "C15", "相同物理表不同实例（自连接 child/parent）",
        [
            probe(
                "C15-ambiguous",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom c = p\njoin p2 = p (c.parent_id == p2.id)\nwrap\nselect {amount}\n",
                S_P, amb, DDL_P,
            ),
            probe(
                "C15-alias",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom c = p\njoin p2 = p (c.parent_id == p2.id)\nselect {id = c.id, child_amount = c.amount, parent_amount = p2.amount}\nwrap\nselect {id, child_amount, parent_amount}\n",
                S_P,
                {
                    "status": "ok",
                    "columns": ["id", "child_amount", "parent_amount"],
                    "rows": [[2, 20, 10], [3, 30, 10], [4, 40, 20]],
                    "sources": [["c.id"], ["c.amount"], ["p2.amount"]],
                },
                DDL_P,
            ),
        ],
    )
    add(
        "C16", "三个物理来源",
        [
            probe("C16-ambiguous", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom a\njoin b (a.id == b.k)\njoin c (b.k == c.m)\nwrap\nselect {amount}\n", S_ABC, amb, DDL_ABC),
            probe(
                "C16-full",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom a\njoin b (a.id == b.k)\njoin c (b.k == c.m)\nwrap\n",
                S_ABC,
                {
                    "status": "ok",
                    "columns": ["id", "amount", "k", "amount", "m", "amount"],
                    "rows": [[1, 10, 1, 100, 1, 1000], [2, 20, 2, 200, 2, 2000]],
                    "sources": [
                        ["a.id"], ["a.amount"], ["b.k"], ["b.amount"],
                        ["c.m"], ["c.amount"],
                    ],
                    "distinct_cid_groups": [[1, 3, 5]],
                },
                DDL_ABC,
            ),
            probe(
                "C16-unique",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom a\njoin b (a.id == b.k)\njoin c (b.k == c.m)\nwrap\nselect {id, k, m}\n",
                S_ABC,
                {
                    "status": "ok",
                    "columns": ["id", "k", "m"],
                    "rows": [[1, 1, 1], [2, 2, 2]],
                    "sources": [["a.id"], ["b.k"], ["c.m"]],
                },
                DDL_ABC,
            ),
        ],
    )
    add(
        "C17", "显式 alias-last 保护",
        [
            probe(
                "C17-select",
                "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\nselect {id, amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount"],
                    "rows": [[1, 90], [2, 20]],
                    "sources": [["t.id"], ["u.amount"]],
                },
            ),
            probe(
                "C17-full",
                "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", None, "dept", "amount"],
                    "rows": [[1, 9, 7, 90], [2, 2, 8, 20]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.amount"]],
                },
            ),
            probe(
                "C17-sum",
                "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\naggregate {total = sum amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["total"],
                    "rows": [[110]],
                    "sources": [None],
                },
            ),
        ],
    )
    add(
        "C18", "LEFT JOIN 与 NULL",
        [
            probe(
                "C18-full",
                WRAP_X + "from t\njoin side:left u (t.id == u.k)\nwrap\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount", "dept", "k", "amount"],
                    "rows": [[1, 9, 7, 1, 90], [2, 2, 8, 2, 20], [3, 13, 9, None, None]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
                    "distinct_cid_groups": [[1, 4]],
                },
                DDL_TU_LEFT,
            ),
            probe(
                "C18-ambiguous",
                WRAP_X + "from t\njoin side:left u (t.id == u.k)\nwrap\nselect {amount}\n",
                S_TU, amb, DDL_TU_LEFT,
            ),
            probe(
                "C18-explicit-select",
                "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\nselect {id, amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount"],
                    "rows": [[1, 90], [2, 20], [3, None]],
                    "sources": [["t.id"], ["u.amount"]],
                },
                DDL_TU_LEFT,
            ),
            probe(
                "C18-explicit-full",
                "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", None, "dept", "amount"],
                    "rows": [[1, 9, 7, 90], [2, 2, 8, 20], [3, 13, 9, None]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.amount"]],
                },
                DDL_TU_LEFT,
            ),
        ],
    )
    add(
        "C19", "不同业务字段名 orders/items",
        [
            probe("C19-ambiguous", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom orders\njoin items (orders.order_id == items.item_key)\nwrap\nselect {price}\n", S_ORDERS, amb, DDL_ORDERS),
            probe(
                "C19-full",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom orders\njoin items (orders.order_id == items.item_key)\nwrap\n",
                S_ORDERS,
                {
                    "status": "ok",
                    "columns": ["order_id", "price", "item_key", "price"],
                    "rows": [[1, 9, 1, 90], [2, 2, 2, 20]],
                    "sources": [["orders.order_id"], ["orders.price"], ["items.item_key"], ["items.price"]],
                    "distinct_cid_groups": [[1, 3]],
                },
                DDL_ORDERS,
            ),
            probe(
                "C19-unique",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\nfrom orders\njoin items (orders.order_id == items.item_key)\nwrap\nselect {order_id, item_key}\n",
                S_ORDERS,
                {
                    "status": "ok",
                    "columns": ["order_id", "item_key"],
                    "rows": [[1, 1], [2, 2]],
                    "sources": [["orders.order_id"], ["items.item_key"]],
                },
                DDL_ORDERS,
            ),
            probe(
                "C19-explicit",
                "from orders\njoin items (orders.order_id == items.item_key)\nselect {orders.*, price = items.price}\nselect {order_id, price}\n",
                S_ORDERS,
                {
                    "status": "ok",
                    "columns": ["order_id", "price"],
                    "rows": [[1, 90], [2, 20]],
                    "sources": [["orders.order_id"], ["items.price"]],
                },
                DDL_ORDERS,
            ),
        ],
    )
    add(
        "C20", "重复同一物理字段、R01 边界与严格策略",
        [
            probe(
                "C20-dup-same-cid",
                "from t\nselect {id, amount, id}\n", S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount"],
                    "rows": [[1, 9], [2, 2]],
                    "sources": [["t.id"], ["t.amount"]],
                },
            ),
            probe(
                "C20-dup-wildcard",
                "from t\nselect {*, *}\n", S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount", "dept"],
                    "rows": [[1, 9, 7], [2, 2, 8]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"]],
                },
            ),
            probe(
                "C20-strict-same-cid",
                "from t\nselect {id, id}\n", S_TU,
                {"status": "error", "expected_diagnostic": "duplicate_column", "diagnostic_message_contains": ["duplicate column name `id`"]},
                strict=True,
            ),
            probe(
                "C20-strict-wildcard",
                "from t\nselect {*, *}\n", S_TU,
                {"status": "error", "expected_diagnostic": "duplicate_column", "diagnostic_message_contains": ["duplicate column name `id`"]},
                strict=True,
            ),
            probe(
                "C20-strict-wrap",
                WRAP_JOIN, S_TU,
                {"status": "error", "expected_diagnostic": "duplicate_column", "diagnostic_message_contains": ["duplicate column name `amount`"]},
                strict=True,
            ),
            probe(
                "C20-explicit-conflict",
                "from t\nselect {id, id = amount}\n", S_TU,
                {
                    "status": "ok",
                    "columns": [None, "id"],
                    "rows": [[1, 9], [2, 2]],
                    "sources": [["t.id"], ["t.amount"]],
                },
            ),
            probe(
                "C20-r01-alias-first-1",
                "from t\nselect {id = amount, *}\n", S_TU,
                {
                    "status": "ok",
                    "columns": [None, "id", "amount", "dept"],
                    "rows": [[9, 1, 9, 7], [2, 2, 2, 8]],
                    "sources": [["t.amount"], ["t.id"], ["t.amount"], ["t.dept"]],
                },
            ),
            probe(
                "C20-r01-alias-first-2",
                "from t\nselect {amount = id, *}\n", S_TU,
                {
                    "status": "ok",
                    "columns": [None, "id", "amount", "dept"],
                    "rows": [[1, 1, 9, 7], [2, 2, 2, 8]],
                    "sources": [["t.id"], ["t.id"], ["t.amount"], ["t.dept"]],
                },
            ),
        ],
    )
    return cases


# ---------------------------------------------------------------------------
# Metamorphic cases MT-C01..MT-C10
# ---------------------------------------------------------------------------


def _run_mt_probes(
    bin_path: str, probes: list[dict[str, Any]]
) -> tuple[dict[str, bool], dict[str, str], dict[str, dict[str, Any]], dict[str, dict[str, Any]]]:
    checks: dict[str, bool] = {}
    details: dict[str, str] = {}
    results: dict[str, dict[str, Any]] = {}
    obs_map: dict[str, dict[str, Any]] = {}
    for spec in probes:
        res, obs = run_probe(bin_path, spec)
        label = spec["label"]
        checks[label] = bool(res["passed"])
        details[label] = res["detail"]
        results[label] = res
        obs_map[label] = obs
    return checks, details, results, obs_map


def build_mt_cases() -> list[dict[str, Any]]:
    """Return declarative MT case definitions.

    Each case has one or more probes judged by ``judge_probe`` plus a
    ``relations`` list of binary/unary metamorphic assertions over probe
    observations executed by ``run_mt_case``.
    """
    cases: list[dict[str, Any]] = []
    amb = {"status": "error", "expected_diagnostic": "ambiguous_column"}
    full_expected = {
        "status": "ok",
        "columns": ["id", "amount", "dept", "k", "amount"],
        "rows": [[1, 9, 7, 1, 90], [2, 2, 8, 2, 20]],
        "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
        "distinct_cid_groups": [[1, 4]],
    }
    unique_expected = {
        "status": "ok", "columns": ["id", "k"],
        "rows": [[1, 1], [2, 2]], "sources": [["t.id"], ["u.k"]],
    }

    cases.append({
        "case_id": "MT-C01", "section": "metamorphic",
        "title": "identity function vs wildcard function",
        "probes": [
            probe("identity-amb", "let wrap = rel -> (from x = rel)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
            probe("wildcard-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
            probe("identity-unique", "let wrap = rel -> (from x = rel)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {id, k}\n", S_TU, unique_expected),
            probe("wildcard-unique", WRAP_JOIN + "select {id, k}\n", S_TU, unique_expected),
            probe("identity-full", "let wrap = rel -> (from x = rel)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
            probe("wildcard-full", WRAP_JOIN, S_TU, full_expected),
        ],
        "relations": [
            {"kind": "signature_eq", "left": "identity-full", "right": "wildcard-full"},
            {"kind": "rq_errors_eq", "left": "identity-amb", "right": "wildcard-amb", "code": "ambiguous_column"},
        ],
    })

    cases.append({
        "case_id": "MT-C02", "section": "metamorphic",
        "title": "* vs this.* vs x.* complete view equivalence",
        "probes": [
            probe("star-full", "let wrap = rel -> (\n  from x = rel\n  select {*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
            probe("this-full", "let wrap = rel -> (\n  from x = rel\n  select {this.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
            probe("x-full", WRAP_JOIN, S_TU, full_expected),
            probe("star-amb", "let wrap = rel -> (\n  from x = rel\n  select {*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
            probe("this-amb", "let wrap = rel -> (\n  from x = rel\n  select {this.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
            probe("x-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
        ],
        "relations": [
            {"kind": "signature_eq", "left": "star-full", "right": "this-full"},
            {"kind": "signature_eq", "left": "this-full", "right": "x-full"},
            {"kind": "signature_eq", "left": "star-full", "right": "x-full"},
        ],
    })

    cases.append({
        "case_id": "MT-C03", "section": "metamorphic",
        "title": "LET export vs function re-binding",
        "probes": [
            probe("let-amb", "let q = (\n  from t\n  join u (t.id == u.k)\n)\nfrom x = q\nselect {x.*}\nselect {amount}\n", S_TU, amb),
            probe("fn-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
            probe("let-unique", "let q = (\n  from t\n  join u (t.id == u.k)\n)\nfrom x = q\nselect {x.*}\nselect {id, k}\n", S_TU, unique_expected),
            probe("fn-unique", WRAP_JOIN + "select {id, k}\n", S_TU, unique_expected),
            probe("let-full", "let q = (\n  from t\n  join u (t.id == u.k)\n)\nfrom x = q\nselect {x.*}\n", S_TU, full_expected),
            probe("fn-full", WRAP_JOIN, S_TU, full_expected),
        ],
        "relations": [
            {"kind": "signature_eq", "left": "let-full", "right": "fn-full"},
            {"kind": "rq_errors_eq", "left": "let-amb", "right": "fn-amb", "code": "ambiguous_column"},
        ],
    })

    cases.append({
        "case_id": "MT-C04", "section": "metamorphic",
        "title": "source order permutation u.*,t.* vs t.*,u.*",
        "probes": [
            probe("order-ut-amb", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {u.*, t.*}\nwrap\nselect {amount}\n", S_TU, amb),
            probe("order-tu-amb", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\nwrap\nselect {amount}\n", S_TU, amb),
            probe("order-ut-full", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {u.*, t.*}\nwrap\n", S_TU, {
                "status": "ok",
                "columns": ["k", "amount", "id", "amount", "dept"],
                "rows": [[1, 90, 1, 9, 7], [2, 20, 2, 2, 8]],
                "sources": [["u.k"], ["u.amount"], ["t.id"], ["t.amount"], ["t.dept"]],
                "distinct_cid_groups": [[1, 3]],
            }),
            probe("order-tu-full", WRAP_X + "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\nwrap\n", S_TU, full_expected),
        ],
        "relations": [
            {"kind": "rq_errors_eq", "left": "order-ut-amb", "right": "order-tu-amb", "code": "ambiguous_column"},
            {"kind": "permutation_equiv", "left": "order-tu-full", "right": "order-ut-full",
             "order": [3, 4, 0, 1, 2]},
        ],
    })

    cases.append({
        "case_id": "MT-C05", "section": "metamorphic",
        "title": "logical qualifier alpha-renaming x -> r -> current",
        "probes": [
            probe("alias-x-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
            probe("alias-r-amb", "let wrap = rel -> (\n  from r = rel\n  select {r.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
            probe("alias-current-amb", "let wrap = rel -> (\n  from current = rel\n  select {current.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
            probe("alias-x-full", WRAP_JOIN, S_TU, full_expected),
            probe("alias-r-full", "let wrap = rel -> (\n  from r = rel\n  select {r.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
            probe("alias-current-full", "let wrap = rel -> (\n  from current = rel\n  select {current.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
        ],
        "relations": [
            {"kind": "signature_eq", "left": "alias-x-full", "right": "alias-r-full"},
            {"kind": "signature_eq", "left": "alias-r-full", "right": "alias-current-full"},
            {"kind": "rq_errors_eq", "left": "alias-x-amb", "right": "alias-current-amb", "code": "ambiguous_column"},
        ],
    })

    cases.append({
        "case_id": "MT-C06", "section": "metamorphic",
        "title": "single / double / continuous wildcard wrappers",
        "probes": [
            probe("single-full", WRAP_JOIN, S_TU, full_expected),
            probe("double-full", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nwrap\n", S_TU, full_expected),
            probe("continuous-full", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n", S_TU, full_expected),
            probe("single-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
            probe("double-amb", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nwrap\nselect {amount}\n", S_TU, amb),
            probe("continuous-amb", "let wrap = rel -> (\n  from x = rel\n  select {x.*}\n  select {x.*}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n", S_TU, amb),
        ],
        "relations": [
            {"kind": "signature_eq", "left": "single-full", "right": "double-full"},
            {"kind": "signature_eq", "left": "double-full", "right": "continuous-full"},
        ],
    })

    eq_full = {
        "status": "ok",
        "columns": ["id", "amount", "dept", "k", "amount"],
        "rows": [[1, 50, 7, 1, 50], [2, 50, 8, 2, 50]],
        "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
        "distinct_cid_groups": [[1, 4]],
    }
    cases.append({
        "case_id": "MT-C07", "section": "metamorphic",
        "title": "equal left/right values still keep distinct identities",
        "probes": [
            probe("equal-full", WRAP_JOIN, S_TU, eq_full, DDL_EQUAL),
            probe("equal-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb, DDL_EQUAL),
        ],
        "relations": [
            {"kind": "signature_sources_eq", "left": "equal-full", "right": "equal-full"},
        ],
    })

    cases.append({
        "case_id": "MT-C08", "section": "metamorphic",
        "title": "independent value perturbation only changes matching ordinal",
        "probes": [
            probe("base-full", WRAP_JOIN, S_TU, full_expected),
            probe("t-perturbed-full", WRAP_JOIN, S_TU, {
                "status": "ok",
                "columns": ["id", "amount", "dept", "k", "amount"],
                "rows": [[1, 19, 7, 1, 90], [2, 12, 8, 2, 20]],
                "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
                "distinct_cid_groups": [[1, 4]],
            }, DDL_PERTURB_T),
            probe("u-perturbed-full", WRAP_JOIN, S_TU, {
                "status": "ok",
                "columns": ["id", "amount", "dept", "k", "amount"],
                "rows": [[1, 9, 7, 1, 190], [2, 2, 8, 2, 120]],
                "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"]],
                "distinct_cid_groups": [[1, 4]],
            }, DDL_PERTURB_U),
            probe("t-perturbed-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb, DDL_PERTURB_T),
            probe("u-perturbed-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb, DDL_PERTURB_U),
        ],
        "relations": [
            {"kind": "only_slot_changes", "base": "base-full", "variant": "t-perturbed-full", "slot": 1},
            {"kind": "only_slot_changes", "base": "base-full", "variant": "u-perturbed-full", "slot": 4},
        ],
    })

    cases.append({
        "case_id": "MT-C09", "section": "metamorphic",
        "title": "unique computed field added to passive wildcard",
        "probes": [
            probe(
                "extra-full",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*, extra = 1}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\n",
                S_TU,
                {
                    "status": "ok",
                    "columns": ["id", "amount", "dept", "k", "amount", "extra"],
                    "rows": [[1, 9, 7, 1, 90, 1], [2, 2, 8, 2, 20, 1]],
                    "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.k"], ["u.amount"], None],
                    "distinct_cid_groups": [[1, 4]],
                },
            ),
            probe(
                "extra-amb",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*, extra = 1}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {amount}\n",
                S_TU, amb,
            ),
            probe(
                "extra-only",
                "let wrap = rel -> (\n  from x = rel\n  select {x.*, extra = 1}\n)\n\nfrom t\njoin u (t.id == u.k)\nwrap\nselect {extra}\n",
                S_TU,
                {
                    "status": "ok", "columns": ["extra"],
                    "rows": [[1], [1]], "sources": [None],
                },
            ),
        ],
        "relations": [],
    })

    cases.append({
        "case_id": "MT-C10", "section": "metamorphic",
        "title": "explicit override vs passive wildcard expansion distinction",
        "probes": [
            probe("passive-full", WRAP_JOIN, S_TU, full_expected),
            probe("passive-amb", WRAP_JOIN + "select {amount}\n", S_TU, amb),
            probe("explicit-full", "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n", S_TU, {
                "status": "ok",
                "columns": ["id", None, "dept", "amount"],
                "rows": [[1, 9, 7, 90], [2, 2, 8, 20]],
                "sources": [["t.id"], ["t.amount"], ["t.dept"], ["u.amount"]],
            }),
            probe("explicit-select", "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\nselect {id, amount}\n", S_TU, {
                "status": "ok",
                "columns": ["id", "amount"],
                "rows": [[1, 90], [2, 20]],
                "sources": [["t.id"], ["u.amount"]],
            }),
        ],
        "relations": [
            {"kind": "passive_vs_explicit"},
        ],
    })
    return cases


def _run_relation(
    rel: dict[str, Any], obs_map: dict[str, dict[str, Any]]
) -> tuple[bool, str]:
    kind = rel["kind"]
    if kind == "signature_eq":
        a = semantic_signature(obs_map[rel["left"]])
        b = semantic_signature(obs_map[rel["right"]])
        return bool(a is not None and b is not None and a == b), f"sig_eq left==right: {a == b}"
    if kind == "signature_sources_eq":
        a = semantic_signature(obs_map[rel["left"]])
        b = semantic_signature(obs_map[rel["right"]])
        ok = bool(a is not None and b is not None and a.get("sources") == b.get("sources") and a.get("names") == b.get("names"))
        return ok, f"source_sets_equal: {ok}"
    if kind == "rq_errors_eq":
        a = obs_map[rel["left"]]
        b = obs_map[rel["right"]]
        code = rel.get("code", "ambiguous_column")
        ok = (
            a.get("compile_rc") == 1 and b.get("compile_rc") == 1
            and a.get("diagnostic_code") == code and b.get("diagnostic_code") == code
            and a.get("rq_error_code") == code and b.get("rq_error_code") == code
        )
        return bool(ok), f"both error={code}: {ok}"
    if kind == "permutation_equiv":
        left = semantic_signature(obs_map[rel["left"]])
        right = semantic_signature(obs_map[rel["right"]])
        order = rel["order"]
        if left is None or right is None:
            return False, "missing signature"
        ok = True
        if len(left["names"]) != len(order) or len(right["names"]) != len(order):
            return False, "arity mismatch in permutation"
        for i, src_idx in enumerate(order):
            if right["names"][i] != left["names"][src_idx]:
                ok = False
            if right["sources"][i] != left["sources"][src_idx]:
                ok = False
        rows_l = left["rows"]
        rows_r = right["rows"]
        if len(rows_l) != len(rows_r):
            ok = False
        else:
            for rl, rr in zip(rows_l, rows_r):
                if [rr[i] for i in range(len(order))] != [rl[j] for j in order]:
                    ok = False
        return bool(ok), f"permutation_equiv order={order}: {ok}"
    if kind == "only_slot_changes":
        base = obs_map[rel["base"]]["sqlite"]["rows"]
        var = obs_map[rel["variant"]]["sqlite"]["rows"]
        slot = rel["slot"]
        if len(base) != len(var):
            return False, "row count changed"
        for rb, rv in zip(base, var):
            if len(rb) != len(rv):
                return False, "arity changed"
            for i in range(len(rb)):
                if i == slot:
                    if rb[i] == rv[i]:
                        return False, f"slot {slot} did not change"
                elif rb[i] != rv[i]:
                    return False, f"unrelated slot {i} changed"
        return True, f"only_slot_changed={slot}"
    if kind == "passive_vs_explicit":
        passive = semantic_signature(obs_map["passive-full"])
        explicit = semantic_signature(obs_map["explicit-full"])
        if passive is None or explicit is None:
            return False, "missing signature"
        ok = bool(
            passive["names"] == ["id", "amount", "dept", "k", "amount"]
            and explicit["names"] == ["id", None, "dept", "amount"]
            and passive["names"] != explicit["names"]
            and len(passive["rows"]) == len(explicit["rows"])
            and all(len(r) == 5 for r in passive["rows"])
            and all(len(r) == 4 for r in explicit["rows"])
        )
        return ok, "passive keeps two named amounts; explicit demotes old slot and binds named amount"
    return False, f"unknown relation kind {kind}"


def run_mt_case(bin_path: str, case: dict[str, Any]) -> tuple[dict[str, Any], list[Any]]:
    checks, details, results, obs_map = _run_mt_probes(bin_path, case["probes"])
    rel_checks: dict[str, bool] = {}
    rel_details: dict[str, str] = {}
    for i, rel in enumerate(case.get("relations") or []):
        ok, detail = _run_relation(rel, obs_map)
        rel_checks[f"relation_{i}_{rel['kind']}"] = bool(ok)
        rel_details[f"relation_{i}"] = detail
    all_ok = all(checks.values()) and all(rel_checks.values()) and bool(checks) and len(case["probes"]) > 0
    if case["case_id"] == "MT-C10":
        passive = semantic_signature(obs_map.get("passive-full", {}))
        explicit = semantic_signature(obs_map.get("explicit-full", {}))
        relation_ok = bool(
            passive is not None and explicit is not None
            and passive["names"][1] == "amount" and passive["names"][4] == "amount"
            and explicit["names"][1] is None and explicit["names"][3] == "amount"
        )
        rel_checks["passive_vs_explicit_distinction"] = relation_ok
        rel_details["passive_vs_explicit_distinction"] = (
            f"passive_names={(passive or {}).get('names')} explicit_names={(explicit or {}).get('names')}"
        )
        all_ok = all_ok and relation_ok
    result = {
        "case_id": case["case_id"],
        "section": "metamorphic",
        "title": case["title"],
        "passed": bool(all_ok),
        "checks": {**{f"probe:{k}": v for k, v in checks.items()}, **rel_checks},
        "probe_details": details,
        "relation_details": rel_details,
        "probe_results": results,
        "relations": case.get("relations", []),
    }
    return result, case["probes"]


# ---------------------------------------------------------------------------
# Targeted fault injections FI-C01..FI-C08
# ---------------------------------------------------------------------------


def _replace_with_error_ambiguous(obs: dict[str, Any]) -> dict[str, Any]:
    obs.update({
        "compile_rc": 1,
        "sql": None,
        "diagnostic_code": "ambiguous_column",
        "diagnostic_message": "column `amount` is ambiguous",
        "diagnostic_json_ok": True,
        "compile_timeout": False,
        "sqlite": None,
        "resolve_rc": 1,
        "rq": None,
        "rq_error_code": "ambiguous_column",
        "rq_error_message": "column `amount` is ambiguous",
        "rq_timeout": False,
        "rq_diagnostic_json_ok": True,
        "lineage_rc": 1,
        "lineage": None,
        "lineage_error_code": "ambiguous_column",
        "lineage_error_message": "column `amount` is ambiguous",
        "lineage_timeout": False,
        "lineage_diagnostic_json_ok": True,
        "detailed_rc": 1,
        "detailed": None,
        "detailed_error_code": "ambiguous_column",
        "detailed_error_message": "column `amount` is ambiguous",
        "detailed_timeout": False,
        "detailed_diagnostic_json_ok": True,
    })
    return obs


def _accepted_by_judge(spec: dict[str, Any], obs: dict[str, Any]) -> tuple[bool, str]:
    ok, reason, _ = judge_probe(spec, obs)
    return bool(ok), reason


def _four_step(
    spec: dict[str, Any],
    base_obs: dict[str, Any],
    mutate: Callable[[dict[str, Any]], dict[str, Any]],
) -> dict[str, Any]:
    snapshot = copy.deepcopy(base_obs)
    base_ok, base_reason, base_checks = judge_probe(spec, base_obs)
    mutated = copy.deepcopy(base_obs)
    mutated = mutate(mutated)
    injected_changed = mutated != base_obs
    mut_ok, mut_reason, mut_checks = judge_probe(spec, mutated)
    restored_ok, restored_reason, restored_checks = judge_probe(spec, base_obs)
    preserved = base_obs == snapshot
    passed = bool(base_ok and injected_changed and not mut_ok and restored_ok and preserved)
    return {
        "passed": passed,
        "baseline_ok": bool(base_ok),
        "baseline_reason": base_reason,
        "injection_applied": bool(injected_changed),
        "mutated_rejected": bool(not mut_ok),
        "mutated_failed_checks": sorted([k for k, v in mut_checks.items() if not v]),
        "mutated_reason": mut_reason,
        "restored_ok": bool(restored_ok),
        "restored_reason": restored_reason,
        "original_obs_preserved": bool(preserved),
    }


def _historical_wrong_obs(
    bin_path: str,
    source: str,
    schema: dict[str, Any],
    ddl: str,
    target_spec: dict[str, Any],
    label: str,
) -> dict[str, Any]:
    """Collect a real historical wrong-success observation if the frozen CLI is intact.

    Otherwise return a clearly labelled portable controlled wrong-success
    observation (never claimed as historical evidence).
    """
    hist_p = REPO_ROOT / FROZEN_R5B_R2_REL
    if hist_p.is_file():
        actual_sha = sha256_file(hist_p)
        if actual_sha == FROZEN_R5B_R2_SHA256:
            obs = collect_obs(str(hist_p), source, schema, ddl)
            comp_ok = obs.get("compile_rc") == 0 and bool(obs.get("sql"))
            sq = obs.get("sqlite")
            sq_ok = isinstance(sq, dict) and bool(sq.get("ok")) and bool(sq.get("rows"))
            judge_ok, _, _ = judge_probe(target_spec, obs)
            valid_wrong_success = bool(comp_ok and sq_ok and not judge_ok)
            return {
                "source_kind": "real_historical_r5b_r2",
                "historical_path": str(hist_p),
                "historical_sha256": actual_sha,
                "expected_sha256": FROZEN_R5B_R2_SHA256,
                "historical_execution_attempted": True,
                "valid_wrong_success": valid_wrong_success,
                "obs": obs,
            }
        return {
            "source_kind": "harness_error_sha_mismatch",
            "historical_path": str(hist_p),
            "historical_sha256": actual_sha,
            "expected_sha256": FROZEN_R5B_R2_SHA256,
            "historical_execution_attempted": False,
            "valid_wrong_success": False,
            "obs": None,
        }
    # Portable fallback: real observation from current CLI on an analogous
    # explicitly-selected query that silently succeeds with the wrong source.
    analog = target_spec["source"].replace("select {amount}", "select {u.amount}").replace("select {price}", "select {items.price}")
    obs = collect_obs(bin_path, analog, schema, ddl)
    comp_ok = obs.get("compile_rc") == 0 and bool(obs.get("sql"))
    sq = obs.get("sqlite")
    sq_ok = isinstance(sq, dict) and bool(sq.get("ok")) and bool(sq.get("rows"))
    judge_ok, _, _ = judge_probe(target_spec, obs)
    return {
        "source_kind": "portable_controlled_wrong_success",
        "historical_path": None,
        "historical_sha256": None,
        "expected_sha256": FROZEN_R5B_R2_SHA256,
        "historical_execution_attempted": False,
        "valid_wrong_success": bool(comp_ok and sq_ok and not judge_ok),
        "obs": obs if (comp_ok and sq_ok and not judge_ok) else None,
    }


def run_fi_cases(
    bin_path: str, fixed_cases: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    by_id = {c["case_id"]: c for c in fixed_cases}

    def spec_of(cid: str, label_filter: str | None = None) -> dict[str, Any]:
        probes = by_id[cid]["probes"]
        if label_filter is None:
            return probes[0]
        for p in probes:
            if p["label"] == label_filter:
                return p
        raise KeyError((cid, label_filter))

    results: list[dict[str, Any]] = []

    def add_fi(cid: str, title: str, record: dict[str, Any], meta: dict[str, Any]) -> None:
        results.append({
            "case_id": cid,
            "section": "fault_injections",
            "title": title,
            "passed": bool(record["passed"]),
            "record": record,
            "meta": meta,
        })

    # FI-C01: correct ambiguity diagnosis passes (positive control).
    c01_spec = spec_of("C01")
    c01_obs = collect_obs(bin_path, c01_spec["source"], c01_spec["schema"], c01_spec["ddl"])
    ok01, reason01, checks01 = judge_probe(c01_spec, c01_obs)
    rec01 = {
        "passed": bool(ok01),
        "baseline_ok": bool(ok01),
        "baseline_reason": reason01,
        "injection_applied": False,
        "mutated_rejected": True,
        "restored_ok": bool(ok01),
        "original_obs_preserved": True,
    }
    add_fi("FI-C01", "正确歧义诊断通过（正控制）", rec01, {"positive_control": True})

    # FI-C02: replace C01 correct diagnosis with real old R5B-R2 wrong success.
    hist_c02 = _historical_wrong_obs(
        bin_path, c01_spec["source"], c01_spec["schema"], c01_spec["ddl"], c01_spec, "C01"
    )
    if hist_c02["valid_wrong_success"] and hist_c02["obs"] is not None:
        rec02 = _four_step(c01_spec, c01_obs, lambda _m: copy.deepcopy(hist_c02["obs"]))
        rec02["historical_observation_precheck"] = {
            "source_kind": hist_c02["source_kind"],
            "valid_wrong_success": True,
            "compile_rc": hist_c02["obs"].get("compile_rc"),
            "sql_non_empty": bool(hist_c02["obs"].get("sql")),
            "sqlite_ok": (hist_c02["obs"].get("sqlite") or {}).get("ok"),
            "rows": (hist_c02["obs"].get("sqlite") or {}).get("rows"),
            "violates_target_expectation": True,
        }
    else:
        rec02 = {
            "passed": False,
            "baseline_ok": bool(ok01),
            "baseline_reason": reason01,
            "injection_applied": False,
            "mutated_rejected": False,
            "mutated_reason": f"historical wrong observation precheck failed: {hist_c02['source_kind']}",
            "restored_ok": bool(ok01),
            "original_obs_preserved": True,
            "historical_observation_precheck": hist_c02,
        }
    add_fi("FI-C02", "将 C01 正确诊断替换为旧候选真实错误成功观测", rec02, {
        "historical_source_kind": hist_c02["source_kind"],
        "historical_valid_wrong_success": hist_c02["valid_wrong_success"],
    })

    # FI-C03: replace C08 correct diagnosis with old silent left success.
    c08_spec = spec_of("C08")
    c08_obs = collect_obs(bin_path, c08_spec["source"], c08_spec["schema"], c08_spec["ddl"])
    hist_c03 = _historical_wrong_obs(
        bin_path, c08_spec["source"], c08_spec["schema"], c08_spec["ddl"], c08_spec, "C08"
    )
    if hist_c03["valid_wrong_success"] and hist_c03["obs"] is not None:
        rec03 = _four_step(c08_spec, c08_obs, lambda _m: copy.deepcopy(hist_c03["obs"]))
        rec03["historical_observation_precheck"] = {
            "source_kind": hist_c03["source_kind"],
            "valid_wrong_success": True,
            "compile_rc": hist_c03["obs"].get("compile_rc"),
            "sql_non_empty": bool(hist_c03["obs"].get("sql")),
            "sqlite_ok": (hist_c03["obs"].get("sqlite") or {}).get("ok"),
            "rows": (hist_c03["obs"].get("sqlite") or {}).get("rows"),
            "violates_target_expectation": True,
        }
    else:
        rec03 = {
            "passed": False,
            "baseline_ok": judge_probe(c08_spec, c08_obs)[0],
            "baseline_reason": judge_probe(c08_spec, c08_obs)[1],
            "injection_applied": False,
            "mutated_rejected": False,
            "mutated_reason": f"historical wrong observation precheck failed: {hist_c03['source_kind']}",
            "restored_ok": judge_probe(c08_spec, c08_obs)[0],
            "original_obs_preserved": True,
            "historical_observation_precheck": hist_c03,
        }
    add_fi("FI-C03", "将 C08 正确诊断替换为旧候选静默选择错误成功观测", rec03, {
        "historical_source_kind": hist_c03["source_kind"],
        "historical_valid_wrong_success": hist_c03["valid_wrong_success"],
    })

    # FI-C04: delete first amount slot from full wildcard output.
    c10_spec = spec_of("C10")
    c10_obs = collect_obs(bin_path, c10_spec["source"], c10_spec["schema"], c10_spec["ddl"])
    def mut04(m: dict[str, Any]) -> dict[str, Any]:
        sq = m.get("sqlite")
        if isinstance(sq, dict) and sq.get("ok"):
            sq["cols"] = [c for i, c in enumerate(sq.get("cols") or []) if i != 1]
            sq["rows"] = [[v for i, v in enumerate(r) if i != 1] for r in (sq.get("rows") or [])]
        rq = m.get("rq")
        if isinstance(rq, dict):
            rel = rq.get("relation")
            if isinstance(rel, dict) and isinstance(rel.get("columns"), list):
                rel["columns"] = [c for i, c in enumerate(rel["columns"]) if i != 1]
        for key in ("lineage", "detailed"):
            obj = m.get(key)
            inner = obj.get("lineage") if key == "detailed" and isinstance(obj, dict) else obj
            if isinstance(inner, dict) and isinstance(inner.get("columns"), list):
                kept = [c for i, c in enumerate(inner["columns"]) if i != 1]
                for idx, c in enumerate(kept):
                    c["index"] = idx
                inner["columns"] = kept
        return m
    rec04 = _four_step(c10_spec, c10_obs, mut04)
    add_fi("FI-C04", "完整 wildcard 中删除第一个 amount 槽位", rec04, {})

    # FI-C05: keep values but rename first amount logical name to anonymous.
    def mut05(m: dict[str, Any]) -> dict[str, Any]:
        rq = m.get("rq")
        if isinstance(rq, dict):
            rel = rq.get("relation")
            if isinstance(rel, dict) and isinstance(rel.get("columns"), list) and len(rel["columns"]) > 1:
                rel["columns"][1]["name"] = None
        for key in ("lineage", "detailed"):
            obj = m.get(key)
            inner = obj.get("lineage") if key == "detailed" and isinstance(obj, dict) else obj
            if isinstance(inner, dict) and isinstance(inner.get("columns"), list) and len(inner["columns"]) > 1:
                inner["columns"][1]["name"] = None
        return m
    rec05 = _four_step(c10_spec, c10_obs, mut05)
    add_fi("FI-C05", "保留数值但将第一个 amount 逻辑名称改为匿名", rec05, {})

    # FI-C06: keep names but change both sources to u.amount.
    def mut06(m: dict[str, Any]) -> dict[str, Any]:
        for key in ("lineage", "detailed"):
            obj = m.get(key)
            inner = obj.get("lineage") if key == "detailed" and isinstance(obj, dict) else obj
            if isinstance(inner, dict) and isinstance(inner.get("columns"), list):
                cols = inner["columns"]
                if len(cols) > 4:
                    donor = copy.deepcopy(cols[4].get("sources") or [])
                    cols[1]["sources"] = donor
                    cols[4]["sources"] = donor
        return m
    rec06 = _four_step(c10_spec, c10_obs, mut06)
    add_fi("FI-C06", "保持两个名称相同但将来源全部改为 u.amount", rec06, {})

    # FI-C07: explicit B03-D override wrongly becomes ambiguous_column.
    c17_spec = spec_of("C17", "C17-select")
    c17_obs = collect_obs(bin_path, c17_spec["source"], c17_spec["schema"], c17_spec["ddl"])
    rec07 = _four_step(c17_spec, c17_obs, _replace_with_error_ambiguous)
    add_fi("FI-C07", "显式 B03-D 覆盖被错误改为 ambiguous_column", rec07, {})

    # FI-C08: unique legal field access wrongly over-rejected.
    c11_spec = spec_of("C11")
    c11_obs = collect_obs(bin_path, c11_spec["source"], c11_spec["schema"], c11_spec["ddl"])
    rec08 = _four_step(c11_spec, c11_obs, _replace_with_error_ambiguous)
    add_fi("FI-C08", "普通合法唯一字段访问被过度拒绝为 ambiguous_column", rec08, {})
    return results


# ---------------------------------------------------------------------------
# Orchestration / report
# ---------------------------------------------------------------------------


def _run_fixed_case(bin_path: str, case: dict[str, Any]) -> dict[str, Any]:
    probe_results: list[dict[str, Any]] = []
    for spec in case["probes"]:
        res, _obs = run_probe(bin_path, spec)
        probe_results.append(res)
    all_ok = bool(probe_results) and all(r["passed"] for r in probe_results)
    return {
        "case_id": case["case_id"],
        "section": "fixed_regressions",
        "title": case["title"],
        "contract": case.get("contract", ""),
        "passed": all_ok,
        "probes": probe_results,
        "detail": "; ".join(
            f"{r['label']}: {'PASS' if r['passed'] else 'FAIL'} {r['detail'][:240]}"
            for r in probe_results
        ),
    }


def run_nb01_historical_checks(bin_path: str) -> list[dict[str, Any]]:
    """NB01 status-matrix checks (pure helper in semantic_r5b_suite)."""
    results: list[dict[str, Any]] = []
    try:
        import semantic_r5b_suite as r5b
    except Exception as exc:
        return [{
            "case_id": "NB01-IMPORT",
            "section": "nb01_historical",
            "passed": False,
            "detail": f"cannot import semantic_r5b_suite: {type(exc).__name__}: {exc}",
        }]
    gate = getattr(r5b, "evaluate_historical_wrong_success", None)
    if gate is None:
        return [{
            "case_id": "NB01-API",
            "section": "nb01_historical",
            "passed": False,
            "detail": "semantic_r5b_suite.evaluate_historical_wrong_success missing",
        }]
    spec = {"expected_status": "error", "expected_diagnostic": "ambiguous_column"}
    valid_obs = {
        "compile_rc": 0,
        "sql": "SELECT u.amount FROM t JOIN u ON t.id = u.k",
        "diagnostic_code": None,
        "diagnostic_json_ok": False,
        "compile_timeout": False,
        "sqlite": {"ok": True, "cols": ["amount"], "rows": [[90], [20]]},
        "resolve_rc": 0,
        "rq": {},
        "lineage_rc": 0,
        "lineage": {},
        "detailed_rc": 0,
        "detailed": {},
    }
    sha = r5b.FROZEN_R5B_R1_SHA256
    matrix = [
        ("exists-valid", dict(valid_obs), sha, sha, True, "valid"),
        ("missing-file", None, None, sha, False, "unavailable"),
        ("sha-mismatch-new-candidate", dict(valid_obs), "0" * 64, sha, False, "harness_error"),
        ("launch-failure", {**valid_obs, "compile_rc": -998, "diagnostic_code": "harness_oserror", "sql": None, "sqlite": None}, sha, sha, False, "harness_error"),
        ("timeout", {**valid_obs, "compile_rc": -999, "compile_timeout": True, "diagnostic_code": "harness_timeout", "sql": None, "sqlite": None}, sha, sha, False, "harness_error"),
        ("empty-sql", {**valid_obs, "sql": ""}, sha, sha, False, "harness_error"),
        ("sqlite-error", {**valid_obs, "sqlite": {"ok": False, "error": "boom"}}, sha, sha, False, "harness_error"),
        ("already-correct-diagnostic", {**valid_obs, "compile_rc": 1, "sql": None, "sqlite": None, "diagnostic_code": "ambiguous_column", "diagnostic_json_ok": True}, sha, sha, False, "fail"),
    ]
    for name, obs, actual_sha, expected_sha, expected_ok, expected_status in matrix:
        try:
            out = gate(obs, spec, expected_sha256=expected_sha, actual_sha256=actual_sha)
        except Exception as exc:
            out = {"ok": False, "status": "harness_error", "reason": f"{type(exc).__name__}: {exc}"}
        ok = bool(out.get("ok") == expected_ok and out.get("status") == expected_status)
        results.append({
            "case_id": f"NB01-{name}",
            "section": "nb01_historical",
            "passed": ok,
            "detail": f"expected ok={expected_ok} status={expected_status}; got {out}",
        })
    return results


def run_nb02_report_checks(bin_path: str) -> list[dict[str, Any]]:
    results: list[dict[str, Any]] = []
    try:
        import test_sqlite_schema_identity as schema_mod
    except Exception as exc:
        return [{
            "case_id": "NB02-IMPORT",
            "section": "nb02_report_paths",
            "passed": False,
            "detail": f"cannot import schema verifier: {type(exc).__name__}: {exc}",
        }]
    plan = getattr(schema_mod, "_plan_round5b_report_targets", None)
    if plan is None:
        return [{
            "case_id": "NB02-API",
            "section": "nb02_report_paths",
            "passed": False,
            "detail": "test_sqlite_schema_identity._plan_round5b_report_targets missing",
        }]
    try:
        p_none = plan(None)
        p_new = plan(str(REPO_ROOT / "_build" / "nb02-new-closure-probe-report.json"))
        p_protected = plan(str(REPO_ROOT / "_build" / "batch1b-r5b-only-report.json"))
        p_side = plan(str(REPO_ROOT / "_build" / "batch1b-r5b"))
        checks = [
            (
                "NB02-no-report-plans-no-write",
                p_none.get("main_path") is None and p_none.get("side_path") is None and p_none.get("error") is None,
                p_none,
            ),
            (
                "NB02-new-report-plan-ok",
                p_new.get("error") is None and p_new.get("main_path") is not None and p_new.get("side_path") is not None
                and p_new.get("side_path") != p_new.get("main_path"),
                p_new,
            ),
            (
                "NB02-protected-main-rejected",
                p_protected.get("error") is not None and "historical" in str(p_protected.get("error", "")).lower(),
                p_protected,
            ),
            (
                "NB02-protected-side-rejected",
                p_side.get("error") is not None and "side" in str(p_side.get("error", "")).lower(),
                p_side,
            ),
        ]
        for cid, ok, payload in checks:
            results.append({
                "case_id": cid,
                "section": "nb02_report_paths",
                "passed": bool(ok),
                "detail": json.dumps(payload, ensure_ascii=False, default=str)[:500],
            })
    except Exception as exc:
        results.append({
            "case_id": "NB02-EXCEPTION",
            "section": "nb02_report_paths",
            "passed": False,
            "detail": f"{type(exc).__name__}: {exc}",
        })
    return results


def run_closure_all(bin_path: str) -> dict[str, Any]:
    fixed_cases = build_fixed_cases()
    fixed_results = [_run_fixed_case(bin_path, c) for c in fixed_cases]
    mt_cases = build_mt_cases()
    mt_results = []
    for case in mt_cases:
        res, _probes = run_mt_case(bin_path, case)
        mt_results.append(res)
    fi_results = run_fi_cases(bin_path, fixed_cases)
    nb01_results = run_nb01_historical_checks(bin_path)
    nb02_results = run_nb02_report_checks(bin_path)

    def summarize(items: list[dict[str, Any]]) -> dict[str, Any]:
        total = len(items)
        passed = sum(1 for r in items if r.get("passed"))
        return {
            "total": total,
            "passed": passed,
            "failed": total - passed,
            "failed_case_ids": [r["case_id"] for r in items if not r.get("passed")],
        }

    fixed_stats = summarize(fixed_results)
    mt_stats = summarize(mt_results)
    fi_stats = summarize(fi_results)
    nb01_stats = summarize(nb01_results)
    nb02_stats = summarize(nb02_results)

    present_ids = [r["case_id"] for r in fixed_results + mt_results + fi_results]
    missing_ids = sorted(set(REQUIRED_CASE_IDS) - set(present_ids))
    unexpected_ids = sorted(set(present_ids) - set(REQUIRED_CASE_IDS))
    counts_ok = bool(
        not missing_ids and not unexpected_ids
        and len(fixed_results) == 20 and len(mt_results) == 10 and len(fi_results) == 8
    )
    ok = bool(
        counts_ok
        and fixed_stats["failed"] == 0 and mt_stats["failed"] == 0
        and fi_stats["failed"] == 0 and nb01_stats["failed"] == 0 and nb02_stats["failed"] == 0
    )
    probe_total = sum(len(r.get("probes") or []) for r in fixed_results)
    probe_passed = sum(
        sum(1 for p in (r.get("probes") or []) if p.get("passed")) for r in fixed_results
    )
    stats = {
        "fixed_case_total": fixed_stats["total"],
        "fixed_case_passed": fixed_stats["passed"],
        "fixed_probe_total": probe_total,
        "fixed_probe_passed": probe_passed,
        "metamorphic_total": mt_stats["total"],
        "metamorphic_passed": mt_stats["passed"],
        "fault_injection_total": fi_stats["total"],
        "fault_injection_passed": fi_stats["passed"],
        "nb01_checks_total": nb01_stats["total"],
        "nb01_checks_passed": nb01_stats["passed"],
        "nb02_checks_total": nb02_stats["total"],
        "nb02_checks_passed": nb02_stats["passed"],
        "sqlite_executions_attempted": sum(
            1 for r in fixed_results for p in (r.get("probes") or [])
            if (p.get("observation_summary", {}).get("compile_rc") == 0)
        ),
        "diagnostic_verifications_passed": sum(
            1 for r in fixed_results for p in (r.get("probes") or [])
            if p.get("expected", {}).get("status") == "error" and p.get("passed")
        ),
        "historical_comparisons": {
            "real_historical_cases": [
                r["case_id"] for r in fi_results
                if (r.get("meta") or {}).get("historical_source_kind") == "real_historical_r5b_r2"
            ],
            "portable_cases": [
                r["case_id"] for r in fi_results
                if (r.get("meta") or {}).get("historical_source_kind") != "real_historical_r5b_r2"
            ],
        },
        "simulated_injections_total": fi_stats["total"],
        "simulated_injections_passed": fi_stats["passed"],
        "counts_ok": counts_ok,
        "missing_case_ids": missing_ids,
        "unexpected_case_ids": unexpected_ids,
    }
    return {
        "suite": SUITE_NAME,
        "cli_path": str(bin_path),
        "cli_sha256": sha256_file(bin_path) if Path(bin_path).is_file() else None,
        "verifier_files_sha256": verifier_sha_map(),
        "expected_case_ids": REQUIRED_CASE_IDS,
        "counts_ok": counts_ok,
        "missing_case_ids": missing_ids,
        "unexpected_case_ids": unexpected_ids,
        "sections": {
            "fixed_regressions": fixed_stats,
            "metamorphic": mt_stats,
            "fault_injections": fi_stats,
            "nb01_historical": nb01_stats,
            "nb02_report_paths": nb02_stats,
        },
        "stats": stats,
        "fixed_results": fixed_results,
        "metamorphic_results": mt_results,
        "fault_injection_results": fi_results,
        "nb01_historical_results": nb01_results,
        "nb02_report_path_results": nb02_results,
        "failures": [
            {"case_id": r["case_id"], "section": r.get("section"), "detail": str(r.get("detail") or r.get("title") or "")[:500]}
            for r in fixed_results + mt_results + fi_results + nb01_results + nb02_results
            if not r.get("passed")
        ],
        "ok": ok,
        "all_ok": ok,
        "exit_code": 0 if ok else 1,
    }


if __name__ == "__main__":
    import sys

    if len(sys.argv) < 2:
        print("usage: python -B scripts/semantic_batch1b_closure.py <cli-path>", file=sys.stderr)
        sys.exit(2)
    payload = run_closure_all(sys.argv[1])
    print(json.dumps(payload, ensure_ascii=False, indent=2))
    sys.exit(int(payload["exit_code"]))
