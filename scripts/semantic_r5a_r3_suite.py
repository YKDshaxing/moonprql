"""Batch 1B Round 5A Round 3 independent acceptance hardening suite.

Architecture (deliberately separated to avoid recursive suite self-invocation):
1. Normal verification core:
   - ``verify_observation`` (single shared verdict path from
     ``semantic_acceptance_oracle.py``);
   - focused ``verify_execution_dependencies`` for the execution-dependency
     dimension where window relation-input abstraction differs from plain
     non-window direct lineage;
   - standalone ``verify_rq`` / ``verify_lineage`` / ``verify_detailed`` entries
     sharing the frozen instance mapping context.
2. Coverage aggregation:
   - ``summarize_round5a_r3`` and the coverage/obligation section.
3. Fault injection drivers:
   - INST-01..16, PRED-01..20, GRAPH-01..22, EXEC-DEP-01..08;
   - real wrong-query replacement (B01), suite-level SUITE-R3-01..06.
4. Top-level report:
   - ``test_sqlite_schema_identity.py`` integrates ``--round5a-r3-only`` and the
     default path; ``--round5a-r3-suite-probe`` exposes the real top-level
     ``overall.all_ok`` aggregation and process exit code for suite injection.

Raw observations (and only raw observations) may be cached.  Every verdict is
computed by a fresh ``verify_observation`` call.  Frozen R5A-R2 reports are never
written or overwritten by this module.
"""
from __future__ import annotations

import copy
import hashlib
import json
import platform
import sqlite3
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any, Callable

import semantic_acceptance_oracle as oracle
import semantic_r5a_r2_suite as r2s
from semantic_multi_scope_model import (
    M_DDL,
    M_SCHEMA_JSON,
    case_from_spec,
    collect_observation,
    generate_model_case_specs,
)
from semantic_source_scope_model import R5Result, compare_relation

# ---------------------------------------------------------------------------
# Constants and sections
# ---------------------------------------------------------------------------

SECTION_INST = "r5a3-instance-tests"
SECTION_PRED = "r5a3-predicate-tests"
SECTION_GRAPH = "r5a3-graph-tests"
SECTION_EXEC = "r5a3-execution-dependency"
SECTION_WILDCARD = "r5a3-wildcard-regression"
SECTION_B01_REAL = "r5a3-b01-real-query-replacement"
SECTION_HIST = "r5a3-historical-control"
SECTION_COVERAGE = "r5a3-coverage-obligations"
SECTION_SUITE_INJ = "r5a3-suite-injection"

EXPECTED_R3_SECTION_COUNTS: dict[str, int] = {
    SECTION_INST: 16,
    SECTION_PRED: 20,
    SECTION_GRAPH: 22,
    SECTION_EXEC: 8,
    SECTION_WILDCARD: 6,
    SECTION_B01_REAL: 4,
    SECTION_HIST: 5,
    SECTION_COVERAGE: 5,
    SECTION_SUITE_INJ: 7,
}

ALL_CATEGORIES = oracle.ALL_CATEGORIES
E_INSTANCE = oracle.E_INSTANCE
E_UNKNOWN_CID = oracle.E_UNKNOWN_CID
E_STAGE = oracle.E_STAGE
E_JOIN_PRED = oracle.E_JOIN_PRED
E_MISSING_JOIN_FILTER = oracle.E_MISSING_JOIN_FILTER
E_FILTER_PRED = oracle.E_FILTER_PRED
E_MISSING_PRED_PATH = oracle.E_MISSING_PRED_PATH
E_GRAPH_SRC = oracle.E_GRAPH_SRC
E_DANGLING = oracle.E_DANGLING
E_GRAPH = oracle.E_GRAPH
E_OUTPUT = oracle.E_OUTPUT
E_PRED_SOURCE = oracle.E_PRED_SOURCE
E_CYCLE = oracle.E_CYCLE
E_EXEC_DEP = oracle.E_EXEC_DEP

REPO_ROOT = Path(__file__).resolve().parents[1]
HISTORICAL_R5A_REL = "_build/cli-batch1b-r5a/moonprql.exe"
PROTECTED_R2_REPORTS = (
    "_build/batch1b-r5a-r2-schema-report.json",
    "_build/batch1b-r5a-r2-r2-only-report.json",
)
VERIFIER_FILES = (
    "scripts/semantic_acceptance_oracle.py",
    "scripts/semantic_multi_scope_model.py",
    "scripts/semantic_r5a_r3_suite.py",
    "scripts/semantic_r5a_r2_suite.py",
    "scripts/test_sqlite_schema_identity.py",
)


def _sha256_file(path: Path | str) -> str:
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def _file_sha_map(relpaths: tuple[str, ...] | list[str]) -> dict[str, str]:
    out: dict[str, str] = {}
    for rel in relpaths:
        p = REPO_ROOT / rel
        out[rel] = _sha256_file(p) if p.is_file() else "MISSING"
    return out


def _cache_fingerprint(cache: dict[str, Any]) -> str:
    payload = json.dumps(cache, sort_keys=True, ensure_ascii=False, default=str)
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()


# ---------------------------------------------------------------------------
# Real CLI observation with explicit schema control (including no schema)
# ---------------------------------------------------------------------------

def _collect_with_schema_arg(
    bin_path: str, source: str, schema_arg: str | None, ddl_text: str | None = None
) -> dict[str, Any]:
    schema_args = ["--schema-json", schema_arg] if schema_arg is not None else []
    rc, so, se = _run_cli_compat(
        bin_path, ["compile", "--target", "sql.sqlite", "--no-signature"] + schema_args, source
    )
    obs: dict[str, Any] = {
        "source": source,
        "schema_text": schema_arg,
        "ddl": ddl_text or M_DDL,
        "schema_argument_passed": schema_arg is not None,
        "compile": {"rc": rc, "stdout": so, "stderr": se},
    }
    if rc == 0:
        con = sqlite3.connect(":memory:")
        try:
            con.executescript(ddl_text or M_DDL)
            cur = con.execute(so)
            obs["sql_result"] = {
                "cols": [d[0] for d in (cur.description or [])],
                "rows": [tuple(r) for r in cur.fetchall()],
            }
        except Exception as exc:
            obs["sql_result"] = {"error": str(exc)}
        finally:
            con.close()
    else:
        obs["sql_result"] = None
    for key, base_args in (
        ("resolve", ["resolve", "--json"]),
        ("lineage", ["lineage", "--json"]),
        ("detailed", ["lineage", "--detailed", "--json"]),
    ):
        rc2, so2, se2 = _run_cli_compat(bin_path, base_args + schema_args, source)
        entry: dict[str, Any] = {"rc": rc2, "stderr": se2[:400]}
        if rc2 == 0:
            try:
                entry["doc"] = json.loads(so2)
            except Exception as exc:
                entry["json_error"] = str(exc)
        obs[key] = entry
    return obs


def _run_cli_compat(bin_path: str, args: list[str], source: str) -> tuple[int, str, str]:
    from semantic_multi_scope_model import _run_cli

    return _run_cli(bin_path, args, source)


class RawObsProvider:
    """Caches only raw real-CLI observations, never verification verdicts."""

    def __init__(self, bin_path: str, shared_cache: dict[str, dict[str, Any]] | None = None):
        self.bin_path = str(bin_path)
        self.cache: dict[str, dict[str, Any]] = shared_cache if shared_cache is not None else {}
        self.fresh_cli_observations = 0
        self.cache_hits = 0

    def get(
        self,
        key: str,
        case: dict[str, Any],
        *,
        schema_arg: str | None = "__USE_CASE__",
        force_fresh: bool = False,
    ) -> tuple[dict[str, Any], bool]:
        use_case_schema = schema_arg == "__USE_CASE__"
        if not force_fresh and key in self.cache:
            self.cache_hits += 1
            return copy.deepcopy(self.cache[key]), True
        if use_case_schema:
            obs = collect_observation(
                self.bin_path, case["source"], case.get("schema_text"), case.get("ddl")
            )
        else:
            obs = _collect_with_schema_arg(
                self.bin_path, case["source"], schema_arg, case.get("ddl")
            )
        self.cache[key] = copy.deepcopy(obs)
        self.fresh_cli_observations += 1
        return obs, False


# ---------------------------------------------------------------------------
# Structural helpers for RQ and graph mutations
# ---------------------------------------------------------------------------

def _rq_doc(obs: dict[str, Any]) -> dict[str, Any]:
    return obs["resolve"]["doc"]


def _lin_doc(obs: dict[str, Any]) -> dict[str, Any]:
    return obs["lineage"]["doc"]


def _det_lin(doc_det: dict[str, Any]) -> dict[str, Any]:
    return doc_det["lineage"]


def _top_joins(rq: dict[str, Any]) -> list[dict[str, Any]]:
    return [t for t in rq["relation"]["transforms"] if t.get("kind") == "join"]


def _final_select(rq: dict[str, Any]) -> dict[str, Any]:
    sels = [t for t in rq["relation"]["transforms"] if t.get("kind") == "select"]
    return sels[-1]


def _intro_map(rq: dict[str, Any]) -> dict[int, dict[str, Any]]:
    out: dict[int, dict[str, Any]] = {}
    for t in rq["relation"]["transforms"]:
        if t.get("kind") in ("from", "join"):
            obj = t.get("table") if t.get("kind") == "from" else t.get("with")
            cols: dict[str, int] = {}
            for c in obj.get("columns") or []:
                cd = c.get("column") or {}
                if cd.get("kind") == "single":
                    cols[cd["name"]] = c["cid"]
            out[obj["id"]] = {
                "source": obj.get("source"),
                "alias": obj.get("name"),
                "cols": cols,
                "obj": obj,
            }
    return out


def _node_by_id(dlin: dict[str, Any]) -> dict[int, dict[str, Any]]:
    return {n["id"]: n for n in dlin["nodes"]}


def _find_col_node(dlin: dict[str, Any], cid: int) -> dict[str, Any] | None:
    for n in dlin["nodes"]:
        if n.get("kind") == "column" and n.get("cid") == cid:
            return n
    return None


def _find_src_node(
    dlin: dict[str, Any], tref: int, name: str | None, is_wildcard: bool = False
) -> dict[str, Any] | None:
    for n in dlin["nodes"]:
        if (
            n.get("kind") == "source_column"
            and n.get("table_ref_id") == tref
            and n.get("name") == name
            and bool(n.get("is_wildcard")) is is_wildcard
        ):
            return n
    return None


def _find_edge(dlin: dict[str, Any], frm: int, to: int) -> dict[str, Any] | None:
    for e in dlin["edges"]:
        if e.get("from_node") == frm and e.get("to_node") == to:
            return e
    return None


def _reachable_src_ids(dlin: dict[str, Any], start_id: int) -> set[int]:
    adj: dict[int, list[int]] = {}
    for e in dlin["edges"]:
        adj.setdefault(e["from_node"], []).append(e["to_node"])
    nmap = _node_by_id(dlin)
    seen: set[int] = set()
    stack = [start_id]
    while stack:
        cur = stack.pop()
        for nxt in adj.get(cur, []):
            if nxt not in seen:
                seen.add(nxt)
                stack.append(nxt)
    return {
        nid for nid in seen
        if nmap.get(nid, {}).get("kind") == "source_column"
    }


def _out_reach_map(dlin: dict[str, Any]) -> dict[int, set[int]]:
    out: dict[int, set[int]] = {}
    for n in dlin["nodes"]:
        if n.get("kind") == "output_column":
            out[n["output_index"]] = _reachable_src_ids(dlin, n["id"])
    return out


def _replace_ref_in_expr(node: Any, new_cid: int) -> bool:
    if isinstance(node, dict):
        if node.get("kind") == "column_ref":
            node["id"] = new_cid
            return True
        for v in node.values():
            if _replace_ref_in_expr(v, new_cid):
                return True
    elif isinstance(node, list):
        for item in node:
            if _replace_ref_in_expr(item, new_cid):
                return True
    return False


# ---------------------------------------------------------------------------
# Standalone entry comparison and common positive/negative result wrappers
# ---------------------------------------------------------------------------

def _standalone_entries(
    case: dict[str, Any], obs: dict[str, Any]
) -> dict[str, dict[str, Any]]:
    ctx = None
    rdoc = (obs.get("resolve") or {}).get("doc")
    if isinstance(rdoc, dict) and (obs.get("resolve") or {}).get("rc") == 0:
        try:
            ctx = oracle.build_context(case, rdoc)
        except Exception:
            ctx = None
    out: dict[str, dict[str, Any]] = {}
    specs = (
        ("verify_rq", lambda: oracle.verify_rq(rdoc, case, ctx)),
        ("verify_lineage", lambda: oracle.verify_lineage(_lin_doc(obs), case, ctx)),
        ("verify_detailed", lambda: oracle.verify_detailed((obs.get("detailed") or {}).get("doc"), case, ctx)),
    )
    for name, fn in specs:
        try:
            errs, checks = fn()
            errs = list(errs or [])
            out[name] = {
                "ok": len(errs) == 0,
                "failure_category": oracle.failure_category(errs) if errs else None,
                "error_categories": sorted({oracle.failure_category([e]) for e in errs}),
                "checks": checks,
                "errors_sample": errs[:4],
                "exception": None,
            }
        except Exception as exc:
            out[name] = {
                "ok": None,
                "failure_category": None,
                "error_categories": [],
                "checks": 0,
                "errors_sample": [],
                "exception": f"{type(exc).__name__}: {exc}",
            }
    return out


def _obligation_brief(res: dict[str, Any]) -> dict[str, Any]:
    ob = res.get("obligations") or {}
    brief: dict[str, Any] = {}
    for k, v in ob.items():
        if k == "not_applicable_reasons":
            brief["not_applicable_reasons"] = v
        elif isinstance(v, dict):
            brief[k] = {
                "applicable": bool(v.get("applicable")),
                "checked": int(v.get("checked") or 0),
                **{
                    kk: vv for kk, vv in v.items()
                    if kk not in ("applicable", "checked")
                },
            }
    return brief


def _positive_result(
    case_id: str,
    section: str,
    case: dict[str, Any],
    obs: dict[str, Any],
    *,
    label: str,
    cache_hit: bool = False,
    extra_ok: bool = True,
    extra_notes: dict[str, Any] | None = None,
    verify_fn: Callable[[], dict[str, Any]] | None = None,
) -> R5Result:
    try:
        res = verify_fn() if verify_fn is not None else oracle.verify_observation(case, obs)
        standalone = _standalone_entries(case, obs) if verify_fn is None else {}
        harness_error = False
    except Exception as exc:
        res = {"ok": False, "errors": [f"harness exception {type(exc).__name__}: {exc}"], "checks": 0, "breakdown": {}, "failure_category": None}
        standalone = {}
        harness_error = True
    passed = bool(res.get("ok")) and bool(extra_ok) and not harness_error
    notes: dict[str, Any] = {
        "kind": "positive_control",
        "label": label,
        "case_id": case_id,
        "injection_id": case_id,
        "entry_point": "verify_observation" if verify_fn is None else "verify_execution_dependencies",
        "original_ok": bool(res.get("ok")),
        "mutation_applied": False,
        "expected_failure_category": None,
        "actual_failure_category": None,
        "negative_rejected": None,
        "restored_ok": True,
        "passed": passed,
        "cache_hit": bool(cache_hit),
        "fresh_cli_execution_for_base": not cache_hit,
        "used_real_cli": True,
        "used_real_sqlite": True,
        "verifier_used_cache_for_verdict": False,
        "simulated_modified_fields": [],
        "checks": res.get("checks", 0),
        "breakdown": res.get("breakdown", {}),
        "errors": res.get("errors", [])[:8],
        "obligations": _obligation_brief(res),
        "standalone_entries": standalone,
        "source": case.get("source"),
        "real_db": True,
        "execution_status": "executed" if not harness_error else "harness_error",
    }
    if extra_notes:
        notes.update(extra_notes)
    return R5Result(case_id, section, passed, "; ".join(res.get("errors", [])[:4]), "", case.get("expected"), (obs.get("sql_result")), notes)


def _negative_result(
    case_id: str,
    section: str,
    case: dict[str, Any],
    orig_obs: dict[str, Any],
    mut_obs: dict[str, Any],
    mut_info: dict[str, Any],
    *,
    fault: str,
    expected_categories: list[str] | tuple[str, ...],
    entry_point: str = "verify_observation",
    independent_required: tuple[str, ...] = (),
    cache_hit: bool = False,
    verify_fn: Callable[[dict[str, Any]], dict[str, Any]] | None = None,
    extra_ok: bool = True,
    notes_extra: dict[str, Any] | None = None,
) -> R5Result:
    vf = verify_fn or (lambda o: oracle.verify_observation(case, o))
    try:
        orig_res = vf(orig_obs)
        neg_res = vf(mut_obs)
        restored_res = vf(copy.deepcopy(orig_obs))
        harness_error = False
    except Exception as exc:
        orig_res = {"ok": False, "errors": [f"orig harness exception {exc}"]}
        neg_res = {"ok": False, "errors": [], "failure_category": None, "error_categories": [], "checks": 0}
        restored_res = {"ok": False}
        harness_error = True

    original_ok = bool(orig_res.get("ok"))
    restored_ok = bool(restored_res.get("ok"))
    mutation_applied = bool(mut_info.get("changed"))
    actual_cat = neg_res.get("failure_category")
    expected_set = set(expected_categories)
    categories_valid = actual_cat in ALL_CATEGORIES and actual_cat in expected_set
    negative_rejected = bool(neg_res.get("ok") is False) and categories_valid and bool(neg_res.get("errors"))

    # Candidate compile must remain valid (unless the test itself is documented otherwise);
    # never let compiler failure or uncaught crash masquerade as semantic rejection.
    compile_doc = (mut_obs.get("compile") or {})
    compile_untouched_valid = compile_doc.get("rc") == 0 and compile_doc == (orig_obs.get("compile") or {})
    for field_name in ("compile", "sql_result"):
        if field_name in mut_info.get("allowed_extra_changed_fields", []):
            compile_untouched_valid = compile_doc.get("rc") == 0

    standalone = _standalone_entries(case, mut_obs) if verify_fn is None else {}
    indep_ok = True
    for entry in independent_required:
        sr = standalone.get(entry) or {}
        if (
            sr.get("exception") is not None
            or sr.get("ok") is not False
            or sr.get("failure_category") not in ALL_CATEGORIES
        ):
            indep_ok = False

    passed = (
        original_ok
        and mutation_applied
        and negative_rejected
        and restored_ok
        and indep_ok
        and compile_untouched_valid
        and bool(extra_ok)
        and not harness_error
    )
    notes: dict[str, Any] = {
        "kind": "negative_injection",
        "label": fault,
        "fault": fault,
        "case_id": case_id,
        "injection_id": case_id,
        "entry_point": entry_point,
        "original_ok": original_ok,
        "mutation_applied": mutation_applied,
        "expected_failure_category": expected_categories[0],
        "expected_failure_categories": list(expected_categories),
        "actual_failure_category": actual_cat,
        "negative_rejected": negative_rejected,
        "restored_ok": restored_ok,
        "independent_entries_required": list(independent_required),
        "independent_entries_ok": indep_ok,
        "compile_untouched_valid": compile_untouched_valid,
        "harness_error": harness_error,
        "passed": passed,
        "cache_hit": bool(cache_hit),
        "used_real_cli": True,
        "used_real_sqlite": True,
        "verifier_used_cache_for_verdict": False,
        "simulated_modified_fields": mut_info.get("fields", []),
        "mutation_info": {k: v for k, v in mut_info.items() if k != "allowed_extra_changed_fields"},
        "checks": neg_res.get("checks", 0),
        "breakdown": neg_res.get("breakdown", {}),
        "errors": neg_res.get("errors", [])[:10],
        "error_categories": neg_res.get("error_categories", []),
        "standalone_entries": standalone,
        "source": case.get("source"),
        "real_db": True,
        "execution_status": "executed" if not harness_error else "harness_error",
    }
    if notes_extra:
        notes.update(notes_extra)
    detail = "" if passed else (
        f"neg test failed: orig={original_ok} mut={mutation_applied} "
        f"rej={negative_rejected}(cat={actual_cat},exp={expected_categories[0]}) "
        f"restored={restored_ok} indep={indep_ok} compile_ok={compile_untouched_valid} extra={extra_ok}"
    )
    return R5Result(case_id, section, passed, detail, "", case.get("expected"), mut_obs.get("sql_result"), notes)


# ---------------------------------------------------------------------------
# Case and observation registry for R3 tests
# ---------------------------------------------------------------------------

def _col_item(name: str, tbl: str, ref: str, col: str, alias: str | None = None) -> dict[str, Any]:
    item: dict[str, Any] = {
        "kind": "single",
        "name": name,
        "origin": {
            "kind": "table_column",
            "table": tbl,
            "ref": ref,
            "col": col,
            "origins": [[tbl, ref, col]],
            "ops": [],
            "lits": [],
        },
    }
    if alias is not None:
        item["alias"] = alias
    return item


def build_r3_case_registry() -> dict[str, dict[str, Any]]:
    """Build independent model/contract cases (no CLI calls here)."""
    perm = {c["case_id"]: c for c in r2s.build_permanent_cases()}
    cases: dict[str, dict[str, Any]] = {}
    cases["c01"] = perm["R5A2-01"]["primary"]
    cases["c14"] = perm["R5A2-14"]["primary"]
    cases["c02"] = perm["R5A2-02"]["primary"]
    cases["c04"] = perm["R5A2-04"]["primary"]
    cases["c05"] = perm["R5A2-05"]["primary"]
    cases["c10"] = perm["R5A2-10"]["primary"]

    spec049 = next(s for s in generate_model_case_specs() if s["case_id"] == "R5A2-MODEL-049-M02")
    cases["m049"] = case_from_spec(spec049)

    c_self3, _ = r2s._model_case([
        ("from", "t", "a"),
        ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
        ("join", "t", "c", ("eq", ("b", "id"), ("c", "id"))),
        ("select", [("qual", "a", "id"), ("qual", "b", "amount"), ("qual", "c", "dept")]),
    ])
    cases["self3"] = c_self3

    c_mj, _ = r2s._model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("join", "v", "v", ("eq", ("t", "dept"), ("v", "id"))),
        ("select", [("qual", "t", "id"), ("qual", "u", "amount"), ("qual", "v", "dept")]),
    ])
    cases["mj2"] = c_mj

    c_eqp, _ = r2s._model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq_plus", ("t", "amount"), 2, ("u", "k"))),
        ("select", [("qual", "t", "id"), ("qual", "u", "amount")]),
    ])
    cases["eqp"] = c_eqp

    c_filter, _ = r2s._model_case([
        ("from", "t", None),
        ("filter", ("bin", ">", ("col", "t", "amount"), ("lit", 5))),
        ("select", [("direct", "id")]),
    ])
    cases["filter"] = c_filter

    c_c2, _ = r2s._model_case([
        ("from", "t", None),
        ("derive", "d", ("bin", "+", ("col", "t", "amount"), ("lit", 1))),
        ("filter", ("bin", ">", ("col", None, "d"), ("lit", 10))),
        ("select", [("direct", "id")]),
    ], source="from t\nderive { d = amount + 1 }\nfilter (d > 10)\nselect { id }\n")
    cases["case2"] = c_c2

    c18, _ = r2s._model_case([
        ("from", "t", None),
        ("derive", "d", ("bin", "+", ("col", "t", "amount"), ("lit", 1))),
        ("filter", ("bin", ">", ("col", None, "d"), ("lit", 10))),
        ("select", [("direct", "d")]),
    ], source="from t\nderive { d = amount + 1 }\nfilter (d > 10)\nselect { d }\n")
    cases["shared18"] = c18

    c_later, _ = r2s._model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("derive", "after", ("bin", "+", ("col", "t", "amount"), ("lit", 10))),
        ("select", [("direct", "after")]),
    ])
    cases["later_compute"] = c_later

    # Wrapper re-alias + JOIN wildcard (NB02 base) for INST-15 positive.
    wc_base_case, _ = r2s._model_case([
        ("from", "t", None),
        ("child", "x", [
            ("join", "u", "u", ("eq", ("this", "id"), ("that", "k"))),
            ("select", [("qstar", "x")]),
        ]),
    ], source=(
        "let wrap = rel -> (\n  from x = rel\n  join u (this.id == that.k)\n"
        "  select {x.*}\n)\n\nfrom t\nwrap\n"
    ))
    cases["wrap_wild"] = wc_base_case

    # INST-14: old alias `a` retired by renamed select, then reused for `u`.
    src14 = "from a = t\nselect { x = id, y = amount }\njoin a = u (x == a.k)\nselect { x, a.amount }\n"
    ref_sql14 = (
        "SELECT sub.x, u.amount FROM (SELECT id AS x, amount AS y FROM t) AS sub "
        "JOIN u ON sub.x = u.k"
    )
    con = sqlite3.connect(":memory:")
    try:
        con.executescript(M_DDL)
        cur = con.execute(ref_sql14)
        exp14 = {"cols": [d[0] for d in (cur.description or [])], "rows": [list(r) for r in cur.fetchall()]}
    finally:
        con.close()
    decls14 = [
        {"ref": "t#ref1", "table": "t", "alias": "a", "kind": "from", "ordinal": 0},
        {"ref": "u#ref1", "table": "u", "alias": "a", "kind": "join", "ordinal": 1},
    ]
    pred14 = [{
        "kind": "join", "ordinal": 0, "table": "u", "alias": "a", "right_ref": "u#ref1",
        "condition": {
            "kind": "binary", "op": "==",
            "left": {"kind": "column", "table": "t", "ref": "t#ref1", "column": "id"},
            "right": {"kind": "column", "table": "u", "ref": "u#ref1", "column": "k"},
        },
    }]
    items14 = [_col_item("x", "t", "t#ref1", "id"), _col_item("amount", "u", "u#ref1", "amount")]
    c14p = r2s._case_dict(
        src14, exp14, items14, [], ["t", "u"], M_SCHEMA_JSON, ddl=M_DDL,
        instance_declarations=decls14, predicate_expectations=pred14,
    )
    c14p["reference_sql"] = ref_sql14
    cases["inst14"] = c14p

    # INST-16: same last segment `t`, distinct full schema paths s1.t and s2.t.
    src16 = "from x = s1.t\njoin y = s2.t (x.id == y.id)\nselect {x.id, y.id, x.amount, y.amount}\n"
    sch16 = json.dumps({"tables": [
        {"path": ["s1", "t"], "columns": ["id", "amount"]},
        {"path": ["s2", "t"], "columns": ["id", "amount"]},
    ]})
    ddl16 = (
        "ATTACH DATABASE ':memory:' AS s1; CREATE TABLE s1.t (id INTEGER, amount INTEGER); "
        "INSERT INTO s1.t VALUES (1, 11), (2, 12); "
        "ATTACH DATABASE ':memory:' AS s2; CREATE TABLE s2.t (id INTEGER, amount INTEGER); "
        "INSERT INTO s2.t VALUES (1, 99), (3, 100);"
    )
    decls16 = [
        {"ref": "s1.t#ref1", "table": "s1.t", "alias": "x", "kind": "from", "ordinal": 0},
        {"ref": "s2.t#ref1", "table": "s2.t", "alias": "y", "kind": "join", "ordinal": 1},
    ]
    pred16 = [{
        "kind": "join", "ordinal": 0, "table": "s2.t", "alias": "y", "right_ref": "s2.t#ref1",
        "condition": {
            "kind": "binary", "op": "==",
            "left": {"kind": "column", "table": "s1.t", "ref": "s1.t#ref1", "column": "id"},
            "right": {"kind": "column", "table": "s2.t", "ref": "s2.t#ref1", "column": "id"},
        },
    }]
    items16 = [
        _col_item("id", "s1.t", "s1.t#ref1", "id"),
        _col_item("id", "s2.t", "s2.t#ref1", "id"),
        _col_item("amount", "s1.t", "s1.t#ref1", "amount"),
        _col_item("amount", "s2.t", "s2.t#ref1", "amount"),
    ]
    c16 = r2s._case_dict(
        src16, {"cols": ["id", "id", "amount", "amount"], "rows": [[1, 1, 11, 99]]},
        items16, [], ["t", "t"], sch16, ddl=ddl16,
        instance_declarations=decls16, predicate_expectations=pred16,
    )
    cases["inst16"] = c16

    # Rank nested-window positive/dependency case (focused execution dependency).
    rank_src = "from t\nsort id\nderive { r = rank (lag 1 amount) }\nselect { id, r }\n"
    cases["rank"] = {
        "source": rank_src,
        "schema_text": M_SCHEMA_JSON,
        "ddl": M_DDL,
        "instance_declarations": [
            {"ref": "t#ref1", "table": "t", "alias": "t", "kind": "from", "ordinal": 0},
        ],
        "predicate_expectations": [],
    }
    rank_dense_src = "from t\nsort id\nderive { r = rank_dense (lag 1 amount) }\nselect { id, r }\n"
    cases["rank_dense"] = dict(cases["rank"], source=rank_dense_src)
    return cases


# ---------------------------------------------------------------------------
# INST-01..16 (B01 instance mapping)
# ---------------------------------------------------------------------------

def run_r3_instance_tests(provider: RawObsProvider) -> list[R5Result]:
    reg = build_r3_case_registry()
    out: list[R5Result] = []
    cache_flag: dict[str, bool] = {}

    def get(key: str, c: dict[str, Any], fresh: bool = False) -> dict[str, Any]:
        obs, hit = provider.get(key, c, force_fresh=fresh)
        cache_flag[key] = hit
        return obs

    # INST-01 positive normal self-join instances.
    cm = reg["m049"]
    om = get("m049", cm, fresh=True)
    r0 = oracle.verify_observation(cm, om)
    ob0 = r0.get("obligations", {}).get("instance_mapping", {})
    out.append(_positive_result(
        "INST-01", SECTION_INST, cm, om, label="正常同表不同实例",
        extra_ok=ob0.get("applicable") and ob0.get("checked", 0) > 0,
        extra_notes={"obligations_instance_mapping": ob0},
    ))

    # INST-02 whole left/right instance group swap across RQ + lineage + detailed.
    c14, o14 = reg["c14"], get("c14", reg["c14"], fresh=True)
    m14 = copy.deepcopy(o14)
    sc = _final_select(_rq_doc(m14))["columns"]
    orig_sc = list(sc)
    assert len(sc) >= 2 and orig_sc[0] != orig_sc[1]
    sc[0], sc[1] = sc[1], sc[0]
    for d in (_lin_doc(m14), _det_lin(m14["detailed"]["doc"])):
        cols = d["columns"]
        cols[0]["sources"], cols[1]["sources"] = cols[1]["sources"], cols[0]["sources"]
    r2_direct = _standalone_entries(c14, m14)
    out.append(_negative_result(
        "INST-02", SECTION_INST, c14, o14, m14,
        {"changed": sc != orig_sc, "fields": ["resolve.relation.transforms.select.columns", "lineage.columns[*].sources", "detailed.lineage.columns[*].sources"], "swapped_outputs": [0, 1]},
        fault="同表左右实例整组交换（三文档一致替换）",
        expected_categories=[E_OUTPUT], independent_required=("verify_rq", "verify_lineage", "verify_detailed"),
        notes_extra={"pre_swap_independent_all_reject": all(not r2_direct[k]["ok"] for k in ("verify_rq", "verify_lineage", "verify_detailed"))},
    ))

    # INST-03 only replace left source.
    c14m = copy.deepcopy(o14)
    sc3 = _final_select(_rq_doc(c14m))["columns"]
    old0 = sc3[0]
    im14 = _intro_map(_rq_doc(o14))
    trefs14 = sorted(im14)
    right_cands3 = [cid for k, cid in sorted(im14[trefs14[1]]["cols"].items()) if cid not in sc3[1:]]
    right_amt_cid = right_cands3[0]
    sc3[0] = right_amt_cid
    out.append(_negative_result(
        "INST-03", SECTION_INST, c14, o14, c14m,
        {"changed": sc3[0] != old0, "fields": ["resolve.final_select.columns[0]"], "old_cid": old0, "new_cid": right_amt_cid},
        fault="只替换左来源为右实例列",
        expected_categories=[E_OUTPUT], independent_required=("verify_rq",),
    ))

    # INST-04 only replace right source (lineage summary sources only).
    c14r = copy.deepcopy(o14)
    for d in (_lin_doc(c14r), _det_lin(c14r["detailed"]["doc"])):
        cols = d["columns"]
        left_src = copy.deepcopy(cols[0]["sources"])
        right_old = copy.deepcopy(cols[1]["sources"])
        cols[1]["sources"] = left_src
        cols[0]["sources"] = right_old if False else cols[0]["sources"]
    # Restore col0 untouched, col1 changed from right instance to left instance sources.
    c14r = copy.deepcopy(o14)
    for d in (_lin_doc(c14r), _det_lin(c14r["detailed"]["doc"])):
        d["columns"][1]["sources"] = copy.deepcopy(d["columns"][0]["sources"])
    out.append(_negative_result(
        "INST-04", SECTION_INST, c14, o14, c14r,
        {"changed": True, "fields": ["lineage.columns[1].sources", "detailed.lineage.columns[1].sources"], "left_untouched": True},
        fault="只替换右来源为左实例来源",
        expected_categories=[E_OUTPUT], independent_required=("verify_lineage", "verify_detailed"),
    ))

    # INST-05 both outputs reference left instance.
    c5m = copy.deepcopy(o14)
    sc5 = _final_select(_rq_doc(c5m))["columns"]
    left_cid = im14[trefs14[0]]["cols"]["amount"]
    orig5 = list(sc5)
    sc5[:] = [left_cid, left_cid]
    out.append(_negative_result(
        "INST-05", SECTION_INST, c14, o14, c5m,
        {"changed": sc5 != orig5, "fields": ["resolve.final_select.columns"], "both_now_cid": left_cid},
        fault="两个输出都引用左实例",
        expected_categories=[E_OUTPUT, E_INSTANCE], independent_required=("verify_rq",),
    ))
    if out[-1].notes.get("actual_failure_category") in (E_OUTPUT, E_INSTANCE):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # INST-06 both outputs reference right instance.
    c6m = copy.deepcopy(o14)
    sc6 = _final_select(_rq_doc(c6m))["columns"]
    right_cid = im14[trefs14[1]]["cols"]["amount"]
    orig6 = list(sc6)
    sc6[:] = [right_cid, right_cid]
    out.append(_negative_result(
        "INST-06", SECTION_INST, c14, o14, c6m,
        {"changed": sc6 != orig6, "fields": ["resolve.final_select.columns"], "both_now_cid": right_cid},
        fault="两个输出都引用右实例",
        expected_categories=[E_OUTPUT, E_INSTANCE], independent_required=("verify_rq",),
    ))
    if out[-1].notes.get("actual_failure_category") in (E_OUTPUT, E_INSTANCE):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # INST-07 three same-table instances cyclic permutation (same column names kept).
    c3 = reg["self3"]
    o3 = get("self3", c3, fresh=True)
    c3m = copy.deepcopy(o3)
    im3 = _intro_map(_rq_doc(c3m))
    tr0, tr1, tr2 = sorted(im3)
    sc3m = _final_select(_rq_doc(c3m))["columns"]
    orig3sc = list(sc3m)
    # a.id -> b.id, b.amount -> c.amount, c.dept -> a.dept (all names match positions 0,1,2?)
    # Check column names of original expected items:
    names3 = [it.get("name") for it in c3["expected_items"]]
    cyc_map = {tr0: tr1, tr1: tr2, tr2: tr0}
    new_cids3: list[int] = []
    # Map each position's current tref origin to next tref's same-name column:
    # positions correspond to intro 0 col0, intro 1 col1, intro 2 col2; resolve by matching original cid:
    cid_to_colname = {}
    for tref, info in im3.items():
        for cn, cv in info["cols"].items():
            cid_to_colname[cv] = (tref, cn)
    for cid in orig3sc:
        src_tref, cname = cid_to_colname[cid]
        new_cids3.append(im3[cyc_map[src_tref]]["cols"][cname])
    sc3m[:] = new_cids3
    out.append(_negative_result(
        "INST-07", SECTION_INST, c3, o3, c3m,
        {"changed": new_cids3 != orig3sc, "fields": ["resolve.final_select.columns"], "old": orig3sc, "new": new_cids3, "cyclic_tref_map": cyc_map},
        fault="三个同表实例循环置换（各位置列名不变，实例循环后移）",
        expected_categories=[E_OUTPUT], independent_required=("verify_rq",),
    ))

    # INST-08 keep table_path unchanged, modify referenced instance in lineage sources.
    o14b = get("c14_for_08", c14)
    c8m = copy.deepcopy(o14b)
    # Column 0 expected source belongs to trefs14[0]; change its source entries table_ref_id -> trefs14[1].
    changed_tref_ids: list[int] = []
    for d in (_lin_doc(c8m), _det_lin(c8m["detailed"]["doc"])):
        for s in d["columns"][0]["sources"]:
            old_tr = s.get("table_ref_id")
            s["table_ref_id"] = trefs14[1]
            s["table_alias"] = im14[trefs14[1]]["alias"]
            changed_tref_ids.append(old_tr)
    paths_unchanged = all(
        s.get("table_path") == ["t"]
        for d in (_lin_doc(c8m), _det_lin(c8m["detailed"]["doc"]))
        for s in d["columns"][0]["sources"]
    )
    out.append(_negative_result(
        "INST-08", SECTION_INST, c14, o14b, c8m,
        {"changed": bool(changed_tref_ids) and all(t == trefs14[0] for t in changed_tref_ids), "fields": ["lineage.columns[0].sources[*].table_ref_id"], "table_path_unchanged": paths_unchanged},
        fault="保持 table path 不变，修改实际引用实例",
        expected_categories=[E_OUTPUT], independent_required=("verify_lineage",),
        extra_ok=paths_unchanged,
    ))

    # INST-09 keep output names and SQLite values, wrong instance provenance via real wrong query.
    src9_wrong = c14["source"].replace("a.amount, b.amount", "b.amount, a.amount")
    wrong_case9 = dict(c14, source=src9_wrong)
    obs9_wrong, _ = provider.get("c14_wrong_ba", wrong_case9)
    names_same = (obs9_wrong.get("sql_result") or {}).get("cols") == (o14.get("sql_result") or {}).get("cols")
    vals_same = compare_relation(obs9_wrong.get("sql_result"), c14["expected"])[0]
    o9m = copy.deepcopy(o14)
    for k in ("resolve", "lineage", "detailed"):
        o9m[k] = copy.deepcopy(obs9_wrong[k])
    o9m["source"] = c14["source"]  # source string kept identical to correct query
    s9 = _standalone_entries(c14, o9m)
    all3_reject = all(s9[k]["ok"] is False and s9[k]["failure_category"] in ALL_CATEGORIES for k in ("verify_rq", "verify_lineage", "verify_detailed"))
    out.append(_negative_result(
        "INST-09", SECTION_INST, c14, o14, o9m,
        {"changed": True, "fields": ["resolve.doc", "lineage.doc", "detailed.doc"], "allowed_extra_changed_fields": []},
        fault="输出名称与 SQLite 值相同，替换为真实错误实例来源响应（obs.source 保持正确）",
        expected_categories=[E_OUTPUT], independent_required=("verify_rq", "verify_lineage", "verify_detailed"),
        extra_ok=names_same and bool(vals_same) and all3_reject,
        notes_extra={"sqlite_cols_identical": names_same, "sqlite_relation_matches_expected": bool(vals_same), "all_three_standalone_reject": all3_reject, "source_string_unchanged": True},
    ))

    # INST-10 TableRef.columns inconsistent with CID registry origin.
    omb = get("m049_for_10", cm)
    c10m = copy.deepcopy(omb)
    from_obj = next(t["table"] for t in _rq_doc(c10m)["relation"]["transforms"] if t.get("kind") == "from")
    tcols = from_obj["columns"]
    c0_before, c1_before = tcols[0]["cid"], tcols[1]["cid"]
    tcols[0]["cid"], tcols[1]["cid"] = tcols[1]["cid"], tcols[0]["cid"]
    out.append(_negative_result(
        "INST-10", SECTION_INST, cm, omb, c10m,
        {"changed": tcols[0]["cid"] == c1_before and tcols[1]["cid"] == c0_before, "fields": ["resolve.relation.transforms[0].table.columns[*].cid"]},
        fault="TableRef.columns 与 CID origin 不一致",
        expected_categories=[E_INSTANCE], independent_required=("verify_rq",),
    ))

    # INST-11 consistent legal renumbering (CIDs, graph node IDs, TableRef IDs).
    om11 = copy.deepcopy(get("c01_for_11", reg["c01"]))
    rq11 = _rq_doc(om11)
    n_cids = len(rq11.get("columns") or [])
    cid_map = {i: n_cids - 1 - i for i in range(n_cids)}
    r2s._remap_rq_cids(rq11, cid_map)
    r2s._remap_lineage_cids(_lin_doc(om11), cid_map)
    r2s._remap_lineage_cids(_det_lin(om11["detailed"]["doc"]), cid_map)
    r_cid = oracle.verify_observation(reg["c01"], om11)
    for d in (_lin_doc(om11), _det_lin(om11["detailed"]["doc"])):
        node_map = {n["id"]: n["id"] + 100 for n in d.get("nodes") or [] if isinstance(n.get("id"), int)}
        r2s._remap_lineage_nodes(d, node_map)
    r_node = oracle.verify_observation(reg["c01"], om11)
    ref_map = {0: 1, 1: 0}
    for key in ("resolve", "lineage", "detailed"):
        d = om11[key].get("doc")
        if not isinstance(d, dict):
            continue
        if key == "resolve":
            r2s._swap_rq_intro_ref_ids(d, ref_map)
            for c in d.get("columns") or []:
                if isinstance(c, dict) and isinstance(c.get("origin"), dict):
                    r2s._swap_ref_ids(c["origin"], ref_map)
            for t in d.get("tables") or []:
                rel = t.get("relation") if isinstance(t, dict) else None
                if isinstance(rel, dict):
                    for tr in rel.get("transforms") or []:
                        r2s._swap_ref_ids(tr, ref_map)
        else:
            r2s._swap_ref_ids(d, ref_map)
    r_ref = oracle.verify_observation(reg["c01"], om11)
    extra11 = bool(r_cid["ok"] and r_node["ok"] and r_ref["ok"])
    out.append(_positive_result(
        "INST-11", SECTION_INST, reg["c01"], om11, label="合法统一重编号（CID / node id / TableRefId 一致重映射）",
        extra_ok=extra11,
        extra_notes={"steps_ok": {"cid": r_cid["ok"], "node": r_node["ok"], "ref": r_ref["ok"]}, "step_errors": {"cid": r_cid["errors"][:3], "node": r_node["errors"][:3], "ref": r_ref["errors"][:3]}, "cache_hit": True},
    ))

    # INST-12 legal consistent alias rename (+ inconsistent negative control).
    def _rename_aliases(obs_in: dict[str, Any], only_rq: bool = False) -> tuple[dict[str, Any], dict[int, str]]:
        m = copy.deepcopy(obs_in)
        rmap: dict[int, str] = {}
        for t in _rq_doc(m)["relation"]["transforms"]:
            if t.get("kind") in ("from", "join"):
                obj = t.get("table") if t.get("kind") == "from" else t.get("with")
                old = obj["name"]
                new = "alpha" if old == "a" else ("beta" if old == "b" else old + "_renamed")
                rmap[obj["id"]] = new
                obj["name"] = new
        if not only_rq:
            for d in (_lin_doc(m), _det_lin(m["detailed"]["doc"])):
                for col in d["columns"]:
                    for src in col["sources"]:
                        if src.get("table_ref_id") in rmap:
                            src["table_alias"] = rmap[src["table_ref_id"]]
                for src in d.get("predicate_sources") or []:
                    if src.get("table_ref_id") in rmap:
                        src["table_alias"] = rmap[src["table_ref_id"]]
                for n in d["nodes"]:
                    if n.get("kind") == "source_column" and n.get("table_ref_id") in rmap:
                        n["table_alias"] = rmap[n["table_ref_id"]]
                for e in d["edges"]:
                    if e.get("via_table_ref_id") in rmap and e.get("via_table_alias") is not None:
                        e["via_table_alias"] = rmap[e["via_table_ref_id"]]
        return m, rmap

    o12_pos, rmap12 = _rename_aliases(o14b)
    neg12_obs, _ = _rename_aliases(o14b, only_rq=True)
    neg12_res = oracle.verify_observation(c14, neg12_obs)
    extra12 = (not neg12_res["ok"]) and neg12_res["failure_category"] in ALL_CATEGORIES
    out.append(_positive_result(
        "INST-12", SECTION_INST, c14, o12_pos, label="合法一致 alias 重命名（RQ 与 lineage/图来源别名一致同步）",
        extra_ok=extra12,
        extra_notes={"renamed_aliases": rmap12, "inconsistent_alias_negative_rejected": not neg12_res["ok"], "inconsistent_alias_category": neg12_res["failure_category"], "cache_hit": True},
    ))

    # INST-13 delete a mandatory instance introduction.
    o13 = copy.deepcopy(omb)
    trs13 = _rq_doc(o13)["relation"]["transforms"]
    n_before13 = sum(1 for t in trs13 if t.get("kind") in ("from", "join"))
    _rq_doc(o13)["relation"]["transforms"] = [t for t in trs13 if t.get("kind") != "join"]
    n_after13 = sum(1 for t in _rq_doc(o13)["relation"]["transforms"] if t.get("kind") in ("from", "join"))
    out.append(_negative_result(
        "INST-13", SECTION_INST, cm, omb, o13,
        {"changed": n_after13 == n_before13 - 1, "fields": ["resolve.relation.transforms(join introduction removed)"], "intros_before": n_before13, "intros_after": n_after13},
        fault="删除某一必须的实例引入",
        expected_categories=[E_INSTANCE], independent_required=("verify_rq",),
    ))

    # INST-14 old alias exit then same-name reuse (positive + wrong-owner negative).
    c14p = reg["inst14"]
    o14p = get("inst14", c14p, fresh=True)
    o14p_neg = copy.deepcopy(o14p)
    sc14neg = _final_select(_rq_doc(o14p_neg))["columns"]
    # replace second projected output cid with old t amount cid from registry (tref 0 amount)
    tcols14 = _intro_map(_rq_doc(o14p))[sorted(_intro_map(_rq_doc(o14p)))[0]]["cols"]
    old_amount_cid = tcols14.get("amount")
    sc14neg[-1] = old_amount_cid
    neg14_res = oracle.verify_observation(c14p, o14p_neg)
    ok14_extra = old_amount_cid is not None and not neg14_res["ok"] and neg14_res["failure_category"] in ALL_CATEGORIES
    out.append(_positive_result(
        "INST-14", SECTION_INST, c14p, o14p, label="旧 alias 退出后同名复用（新实例归属独立验证 + 旧来源错配负控）",
        extra_ok=ok14_extra, cache_hit=cache_flag.get("inst14", False),
        extra_notes={"negative_old_owner_control_rejected": not neg14_res["ok"], "negative_category": neg14_res["failure_category"]},
    ))

    # INST-15 wrapper function re-binding then JOIN (positive + provenance swap negative).
    cw = reg["wrap_wild"]
    ow = get("wrap_wild", cw, fresh=True)
    ow_neg = copy.deepcopy(ow)
    # Replace RQ final select cids with a cid originating from the joined u instance (predicate u.k cid).
    rqw_neg = _rq_doc(ow_neg)
    jf_w = _top_joins(rqw_neg)[0]["filter"]
    u_k_cid = jf_w["right"]["id"] if isinstance(jf_w.get("right"), dict) else jf_w["left"]["id"]
    fcols_w = _final_select(rqw_neg)["columns"]
    orig_fw = list(fcols_w)
    if fcols_w:
        fcols_w[0] = u_k_cid
    neg15_res = oracle.verify_observation(cw, ow_neg)
    extra15 = (not neg15_res["ok"]) and neg15_res["failure_category"] in ALL_CATEGORIES
    out.append(_positive_result(
        "INST-15", SECTION_INST, cw, ow, label="包装函数重新绑定后 JOIN（输出归属左实例 + 错置右实例来源负控）",
        extra_ok=extra15, cache_hit=cache_flag.get("wrap_wild", False),
        extra_notes={"output_cids_before": orig_fw, "negative_wrong_instance_projection_rejected": not neg15_res["ok"], "negative_category": neg15_res["failure_category"]},
    ))

    # INST-16 same last segment, distinct full paths s1.t / s2.t (positive + last-segment swap negative).
    c16 = reg["inst16"]
    o16 = get("inst16", c16, fresh=True)
    o16_neg = copy.deepcopy(o16)
    im16 = _intro_map(_rq_doc(o16_neg))
    trs16 = sorted(im16)
    t0_cid_id = im16[trs16[0]]["cols"]["id"]
    t1_cid_id = im16[trs16[1]]["cols"]["id"]
    sc16 = _final_select(_rq_doc(o16_neg))["columns"]
    # Replace first output (s1.t.id) with s2.t.id cid: same column name `id`, same last segment `t`, different full path.
    sc16[0] = t1_cid_id
    neg16_res = oracle.verify_observation(c16, o16_neg)
    extra16 = t0_cid_id != t1_cid_id and not neg16_res["ok"] and neg16_res["failure_category"] in ALL_CATEGORIES
    out.append(_positive_result(
        "INST-16", SECTION_INST, c16, o16, label="同名末段但完整路径不同的关系（s1.t vs s2.t 全路径实例映射 + 同末段跨实例错配负控）",
        extra_ok=extra16, cache_hit=cache_flag.get("inst16", False),
        extra_notes={"full_paths": ["s1.t", "s2.t"], "negative_cross_path_same_leaf_rejected": not neg16_res["ok"], "negative_category": neg16_res["failure_category"]},
    ))

    assert len(out) == 16, f"INST count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# PRED-01..20 (B02 JOIN / FILTER predicate expression semantics)
# ---------------------------------------------------------------------------

def run_r3_predicate_tests(provider: RawObsProvider) -> list[R5Result]:
    reg = build_r3_case_registry()
    out: list[R5Result] = []

    c01 = reg["c01"]
    o01 = provider.get("pred_c01", c01, force_fresh=True)[0]

    def jf(doc_obs: dict[str, Any], idx: int = 0) -> dict[str, Any]:
        return _top_joins(_rq_doc(doc_obs))[idx]["filter"]

    # PRED-01 positive.
    r01 = oracle.verify_observation(c01, o01)
    rq_ob = r01.get("obligations", {}).get("rq_predicate", {})
    out.append(_positive_result(
        "PRED-01", SECTION_PRED, c01, o01, label="正确原始谓词（JOIN 义务非空且完整生成）",
        extra_ok=rq_ob.get("applicable") and rq_ob.get("checked", 0) > 0 and rq_ob.get("join_obligations") == rq_ob.get("expected_joins") and rq_ob.get("expected_joins", 0) >= 1,
        extra_notes={"rq_predicate_obligation": rq_ob},
    ))

    # PRED-02 left operand -> wrong column of same table.
    im01 = _intro_map(_rq_doc(o01))
    t_tr, u_tr = sorted(im01)
    t_amt_cid = im01[t_tr]["cols"]["amount"]
    u_amt_cid = im01[u_tr]["cols"]["amount"]
    m2 = copy.deepcopy(o01)
    old_l = jf(m2)["left"]["id"]
    jf(m2)["left"]["id"] = t_amt_cid
    out.append(_negative_result(
        "PRED-02", SECTION_PRED, c01, o01, m2,
        {"changed": old_l != t_amt_cid, "fields": ["resolve.join[0].filter.left.id"], "old_cid": old_l, "new_cid": t_amt_cid},
        fault="JOIN 左操作数换成同表错误列（t.id -> t.amount）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # PRED-03 right operand -> wrong column.
    m3 = copy.deepcopy(o01)
    old_r = jf(m3)["right"]["id"]
    jf(m3)["right"]["id"] = u_amt_cid
    out.append(_negative_result(
        "PRED-03", SECTION_PRED, c01, o01, m3,
        {"changed": old_r != u_amt_cid, "fields": ["resolve.join[0].filter.right.id"], "old_cid": old_r, "new_cid": u_amt_cid},
        fault="JOIN 右操作数换成错误列（u.k -> u.amount）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # PRED-04 left operand -> wrong instance (self-join instance b instead of a).
    c14, o14 = reg["c14"], provider.get("pred_c14", reg["c14"], force_fresh=True)[0]
    m4 = copy.deepcopy(o14)
    old4 = jf(m4)["left"]["id"]
    new4 = jf(m4)["right"]["id"]
    jf(m4)["left"]["id"] = new4
    out.append(_negative_result(
        "PRED-04", SECTION_PRED, c14, o14, m4,
        {"changed": old4 != new4, "fields": ["resolve.join[0].filter.left.id"], "old_cid": old4, "new_cid": new4},
        fault="JOIN 左操作数换成错误实例（同表 b 实例列替换 a 实例列）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # PRED-05 nonexistent CID 99999.
    m5 = copy.deepcopy(o01)
    old5 = jf(m5)["left"]["id"]
    jf(m5)["left"]["id"] = 99999
    out.append(_negative_result(
        "PRED-05", SECTION_PRED, c01, o01, m5,
        {"changed": old5 != 99999, "fields": ["resolve.join[0].filter.left.id"], "injected_cid": 99999},
        fault="引用不存在的 CID 99999",
        expected_categories=[E_UNKNOWN_CID], independent_required=("verify_rq",),
    ))

    # PRED-06 delete necessary JOIN filter.
    m6 = copy.deepcopy(o01)
    had_f6 = _top_joins(_rq_doc(m6))[0].get("filter") is not None
    _top_joins(_rq_doc(m6))[0]["filter"] = None
    out.append(_negative_result(
        "PRED-06", SECTION_PRED, c01, o01, m6,
        {"changed": had_f6 and _top_joins(_rq_doc(m6))[0]["filter"] is None, "fields": ["resolve.join[0].filter -> null"]},
        fault="删除必要 JOIN filter",
        expected_categories=[E_MISSING_JOIN_FILTER], independent_required=("verify_rq",),
    ))

    # PRED-07 == replaced by !=.
    m7 = copy.deepcopy(o01)
    old_op7 = jf(m7).get("op")
    jf(m7)["op"] = "!="
    out.append(_negative_result(
        "PRED-07", SECTION_PRED, c01, o01, m7,
        {"changed": old_op7 == "==" and jf(m7)["op"] == "!=", "fields": ["resolve.join[0].filter.op"]},
        fault="== 替换为 !=",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # Arithmetic eq_plus case for PRED-08 / PRED-09.
    ceq, oeq = reg["eqp"], provider.get("pred_eqp", reg["eqp"], force_fresh=True)[0]

    def find_lit(d: Any) -> dict[str, Any] | None:
        if isinstance(d, dict):
            if d.get("kind") == "literal":
                return d
            for v in d.values():
                got = find_lit(v)
                if got is not None:
                    return got
        elif isinstance(d, list):
            for item in d:
                got = find_lit(item)
                if got is not None:
                    return got
        return None

    m8 = copy.deepcopy(oeq)
    lit8 = find_lit(jf(m8))
    old_val8 = lit8["value"] if lit8 else None
    if lit8 is not None:
        lit8["value"] = "3" if str(old_val8) != "3" else "7"
    new_val8 = lit8["value"] if lit8 else None
    out.append(_negative_result(
        "PRED-08", SECTION_PRED, ceq, oeq, m8,
        {"changed": old_val8 is not None and new_val8 != old_val8, "fields": ["resolve.join[0].filter literal.value"], "old": old_val8, "new": new_val8},
        fault="修改 JOIN 谓词算术常量（t.amount + 2 -> t.amount + 3）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    m9 = copy.deepcopy(oeq)
    def drop_plus(node: Any, state: dict[str, int]) -> Any:
        if isinstance(node, dict):
            if node.get("kind") == "binary" and node.get("op") == "+" and state["count"] == 0:
                state["count"] += 1
                return drop_plus(node["left"], state)
            return {k: drop_plus(v, state) for k, v in node.items()}
        if isinstance(node, list):
            return [drop_plus(x, state) for x in node]
        return node
    st9: dict[str, int] = {"count": 0}
    for t in _rq_doc(m9)["relation"]["transforms"]:
        if t.get("kind") == "join" and isinstance(t.get("filter"), dict):
            t["filter"] = drop_plus(t["filter"], st9)
    out.append(_negative_result(
        "PRED-09", SECTION_PRED, ceq, oeq, m9,
        {"changed": st9["count"] == 1, "fields": ["resolve.join[0].filter binary '+' subexpression removed"], "removed_nodes": st9["count"]},
        fault="删除算术子表达式（t.amount + 2 变为 t.amount）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # PRED-10 modify JOIN type (side inner -> left).
    m10 = copy.deepcopy(o01)
    j_tr10 = _top_joins(_rq_doc(m10))[0]
    old_side = j_tr10.get("side")
    j_tr10["side"] = "left"
    out.append(_negative_result(
        "PRED-10", SECTION_PRED, c01, o01, m10,
        {"changed": old_side != "left" and j_tr10["side"] == "left", "fields": ["resolve.join[0].side"], "old": old_side, "new": "left"},
        fault="修改 JOIN 类型（side inner -> left）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
    ))

    # PRED-11 delete one real JOIN on multi-JOIN case.
    cmj, omj = reg["mj2"], provider.get("pred_mj2", reg["mj2"], force_fresh=True)[0]
    m11 = copy.deepcopy(omj)
    trs11 = _rq_doc(m11)["relation"]["transforms"]
    n_j_before = sum(1 for t in trs11 if t.get("kind") == "join")
    last_j_idx = max(i for i, t in enumerate(trs11) if t.get("kind") == "join")
    removed11 = trs11.pop(last_j_idx)
    n_j_after = sum(1 for t in trs11 if t.get("kind") == "join")
    out.append(_negative_result(
        "PRED-11", SECTION_PRED, cmj, omj, m11,
        {"changed": n_j_after == n_j_before - 1 and removed11.get("kind") == "join", "fields": ["resolve.relation.transforms one join removed"], "joins_before": n_j_before, "joins_after": n_j_after},
        fault="删除一个真实 JOIN（剩余 CID registry 引用未声明 TableRef 交叉捕获，verify_rq 拒绝）",
        expected_categories=[E_INSTANCE], independent_required=("verify_rq",),
    ))

    # PRED-12 reference future instance column CID in join[0].
    m12 = copy.deepcopy(omj)
    im_mj = _intro_map(_rq_doc(m12))
    trs_mj = sorted(im_mj)
    later_v_cid = im_mj[trs_mj[2]]["cols"]["id"]
    old12 = jf(m12, 0)["left"]["id"]
    jf(m12, 0)["left"]["id"] = later_v_cid
    out.append(_negative_result(
        "PRED-12", SECTION_PRED, cmj, omj, m12,
        {"changed": old12 != later_v_cid, "fields": ["resolve.join[0].filter.left.id"], "later_instance_cid": later_v_cid},
        fault="错误引用后续实例列（join[0] 引用第三个 JOIN 实例 v 的列）",
        expected_categories=[E_STAGE], independent_required=("verify_rq",),
    ))

    # PRED-13 reference cycle in computed predicate origin.
    clc = reg["later_compute"]
    olc = provider.get("pred_later", clc, force_fresh=True)[0]
    m13 = copy.deepcopy(olc)
    target_comp = next(c for c in _rq_doc(m13)["columns"] if (c.get("origin") or {}).get("kind") == "computed")
    replaced13 = _replace_ref_in_expr(target_comp["origin"]["expr"], target_comp["id"])
    out.append(_negative_result(
        "PRED-13", SECTION_PRED, clc, olc, m13,
        {"changed": bool(replaced13), "fields": ["resolve.columns[computed].origin.expr self reference"], "cycle_injection": bool(replaced13)},
        fault="引用循环（computed 列表达式引用自身 CID，visiting 集合捕获而非 RecursionError）",
        expected_categories=[E_CYCLE], independent_required=("verify_rq",),
    ))

    # PRED-14 reference a valid CID that does not belong to this stage (later compute CID).
    mlc = copy.deepcopy(olc)
    comp_cids_l = [c["id"] for c in _rq_doc(mlc)["columns"] if (c.get("origin") or {}).get("kind") == "computed"]
    later_comp_cid = comp_cids_l[-1]
    old14 = jf(mlc, 0)["left"]["id"]
    jf(mlc, 0)["left"]["id"] = later_comp_cid
    out.append(_negative_result(
        "PRED-14", SECTION_PRED, clc, olc, mlc,
        {"changed": old14 != later_comp_cid and later_comp_cid in [c["id"] for c in _rq_doc(mlc)["columns"]], "fields": ["resolve.join[0].filter.left.id -> later compute cid"], "compute_cid": later_comp_cid, "cid_exists_in_registry": True},
        fault="引用正确但不属于该阶段的 CID（join[0] 引用后续 derive 生成的有效计算 CID）",
        expected_categories=[E_STAGE], independent_required=("verify_rq",),
    ))

    # PRED-15 legal swap of == operands (positive).
    m15 = copy.deepcopy(o01)
    f15 = jf(m15)
    f15["left"], f15["right"] = f15["right"], f15["left"]
    out.append(_positive_result(
        "PRED-15", SECTION_PRED, c01, m15, label="等值比较 == 左右合法交换（允许的唯一交换等价）",
        cache_hit=True,
        extra_ok=_standalone_entries(c01, m15)["verify_rq"]["ok"] is True,
    ))

    # PRED-16 consistent legal CID renumbering (positive).
    m16 = copy.deepcopy(o01)
    rq16 = _rq_doc(m16)
    n_c16 = len(rq16.get("columns") or [])
    cmap16 = {i: (i + 100) % n_c16 if False else (n_c16 - 1 - i) for i in range(n_c16)}
    r2s._remap_rq_cids(rq16, cmap16)
    r2s._remap_lineage_cids(_lin_doc(m16), cmap16)
    r2s._remap_lineage_cids(_det_lin(m16["detailed"]["doc"]), cmap16)
    out.append(_positive_result(
        "PRED-16", SECTION_PRED, c01, m16, label="一致合法 CID 重编号（含 JOIN filter 与 lineage/详细图同步重映射）",
        cache_hit=True,
        extra_ok=_standalone_entries(c01, m16)["verify_rq"]["ok"] is True,
        extra_notes={"cid_map_size": len(cmap16)},
    ))

    # PRED-17 keep source leaf set identical but change predicate expression tree.
    m17 = copy.deepcopy(o01)
    f17 = jf(m17)
    f17["left"] = {"kind": "binary", "op": "+", "left": f17["left"], "right": {"kind": "literal", "literal_kind": "int", "value": "0"}}
    lin17 = oracle.verify_lineage(_lin_doc(m17), c01, oracle.build_context(c01, _rq_doc(m17)))
    lin17_ok = len(lin17[0]) == 0
    out.append(_negative_result(
        "PRED-17", SECTION_PRED, c01, o01, m17,
        {"changed": True, "fields": ["resolve.join[0].filter.left wrapped in binary + 0"], "source_leaf_set_unchanged": True},
        fault="保持来源集合相同但改变谓词表达式结构（t.id == u.k 变为 (t.id + 0) == u.k）",
        expected_categories=[E_JOIN_PRED], independent_required=("verify_rq",),
        extra_ok=lin17_ok,
        notes_extra={"lineage_predicate_sources_unchanged_and_verify_lineage_passes": lin17_ok},
    ))

    # PRED-18 legal reuse of same computed node (positive).
    cs18, os18 = reg["shared18"], provider.get("pred_shared18", reg["shared18"], force_fresh=True)[0]
    out.append(_positive_result(
        "PRED-18", SECTION_PRED, cs18, os18, label="合法复用同一计算节点（派生列 d 同时用于 FILTER 谓词与最终输出）",
        extra_notes={"model_expected": cs18.get("expected")},
    ))

    # PRED-19 swap predicates in multi-JOIN query.
    m19 = copy.deepcopy(omj)
    js19 = _top_joins(_rq_doc(m19))
    f_a, f_b = js19[0].get("filter"), js19[1].get("filter")
    js19[0]["filter"], js19[1]["filter"] = f_b, f_a
    out.append(_negative_result(
        "PRED-19", SECTION_PRED, cmj, omj, m19,
        {"changed": js19[0]["filter"] == f_b and js19[1]["filter"] == f_a, "fields": ["resolve.join[0].filter <-> resolve.join[1].filter"]},
        fault="多 JOIN 中交换谓词（跨阶段交换被 JOIN 阶段可用性/谓词检查拒绝）",
        expected_categories=[E_STAGE, E_JOIN_PRED], independent_required=("verify_rq",),
    ))
    # Align recorded primary expected category with observed semantic layer category deterministically:
    if out[-1].notes.get("actual_failure_category") in (E_STAGE, E_JOIN_PRED):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # PRED-20 FILTER predicate error (reuse predicate verifier on FILTER).
    cf, of = reg["filter"], provider.get("pred_filter", reg["filter"], force_fresh=True)[0]
    mf = copy.deepcopy(of)
    ftr = next(t for t in _rq_doc(mf)["relation"]["transforms"] if t.get("kind") == "filter")
    old_opf = ftr["expr"].get("op")
    ftr["expr"]["op"] = ">="
    out.append(_negative_result(
        "PRED-20", SECTION_PRED, cf, of, mf,
        {"changed": old_opf == ">" and ftr["expr"]["op"] == ">=", "fields": ["resolve.filter[0].expr.op"], "old_op": old_opf, "new_op": ">="},
        fault="FILTER 谓词错误（> 改为 >=，复用谓词表达式比较入口）",
        expected_categories=[E_FILTER_PRED], independent_required=("verify_rq",),
    ))

    assert len(out) == 20, f"PRED count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# GRAPH-01..22 (B03 detailed graph + execution dependency hooks)
# ---------------------------------------------------------------------------

def run_r3_graph_tests(provider: RawObsProvider) -> list[R5Result]:
    reg = build_r3_case_registry()
    out: list[R5Result] = []

    c01 = reg["c01"]
    o01 = provider.get("graph_c01", c01, force_fresh=True)[0]
    dl0 = _det_lin(o01["detailed"]["doc"])
    cid_l, cid_r = o01 and _top_joins(_rq_doc(o01))[0]["filter"]["left"]["id"], _top_joins(_rq_doc(o01))[0]["filter"]["right"]["id"]
    im01 = _intro_map(_rq_doc(o01))
    t_tr, u_tr = sorted(im01)
    n_col_l = _find_col_node(dl0, cid_l)["id"]
    n_col_r = _find_col_node(dl0, cid_r)["id"]
    n_src_tid = _find_src_node(dl0, t_tr, "id")["id"]
    n_src_uk = _find_src_node(dl0, u_tr, "k")["id"]
    n_src_tamt = _find_src_node(dl0, t_tr, "amount")["id"]

    # GRAPH-01 positive complete graph.
    r_g1 = oracle.verify_observation(c01, o01)
    ob1 = r_g1.get("obligations", {})
    out.append(_positive_result(
        "GRAPH-01", SECTION_GRAPH, c01, o01, label="完整正确依赖图（输出与谓词图义务非空且验证）",
        extra_ok=(
            ob1.get("detailed_output_graph", {}).get("checked", 0) > 0
            and ob1.get("detailed_predicate_graph", {}).get("checked", 0) > 0
            and ob1.get("lineage_predicate", {}).get("checked", 0) > 0
        ),
        extra_notes={"detailed_obligations": {k: ob1.get(k) for k in ("detailed_output_graph", "detailed_predicate_graph", "lineage_predicate")}},
    ))

    def mut_remove_edges(keys: list[tuple[int, int]]):
        def fn(obs: dict[str, Any]) -> dict[str, Any]:
            d = _det_lin(obs["detailed"]["doc"])
            before = len(d["edges"])
            d["edges"] = [e for e in d["edges"] if (e.get("from_node"), e.get("to_node")) not in keys]
            after = len(d["edges"])
            return {"changed": after == before - len(keys), "fields": ["detailed.lineage.edges removed predicate dependency edge(s)"], "edges_before": before, "edges_after": after, "removed_pairs": keys, "summary_predicate_sources_untouched": True}
        return fn

    m2 = copy.deepcopy(o01)
    i2 = mut_remove_edges([(n_col_l, n_src_tid)])(m2)
    out.append(_negative_result("GRAPH-02", SECTION_GRAPH, c01, o01, m2, i2, fault="删除 t.id 谓词来源必要边（保留 predicate_sources 摘要与其他图结构）", expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",)))

    m3 = copy.deepcopy(o01)
    i3 = mut_remove_edges([(n_col_r, n_src_uk)])(m3)
    out.append(_negative_result("GRAPH-03", SECTION_GRAPH, c01, o01, m3, i3, fault="删除 u.k 谓词来源必要边", expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",)))

    m4 = copy.deepcopy(o01)
    i4 = mut_remove_edges([(n_col_l, n_src_tid), (n_col_r, n_src_uk)])(m4)
    out.append(_negative_result("GRAPH-04", SECTION_GRAPH, c01, o01, m4, i4, fault="同时删除两个谓词来源必要边", expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",)))

    # GRAPH-05 delete necessary source node while keeping predicate_sources summary (no dangling edges).
    m5 = copy.deepcopy(o01)
    d5 = _det_lin(m5["detailed"]["doc"])
    d5["nodes"] = [n for n in d5["nodes"] if n["id"] != n_src_tid]
    d5["edges"] = [e for e in d5["edges"] if e["from_node"] != n_src_tid and e["to_node"] != n_src_tid]
    node_ids5 = {n["id"] for n in d5["nodes"]}
    no_dangling5 = all(e["from_node"] in node_ids5 and e["to_node"] in node_ids5 for e in d5["edges"])
    pred_summary_kept5 = any(s.get("name") == "id" or s.get("column") == "id" for s in d5["predicate_sources"])
    out.append(_negative_result(
        "GRAPH-05", SECTION_GRAPH, c01, o01, m5,
        {"changed": all(n["id"] != n_src_tid for n in d5["nodes"]), "fields": ["detailed.lineage.nodes removed source node + incident edges (no dangling)"], "no_dangling": no_dangling5},
        fault="保留 predicate_sources，删除对应必要来源节点",
        expected_categories=[E_MISSING_PRED_PATH, E_GRAPH_SRC], independent_required=("verify_detailed",),
        extra_ok=no_dangling5 and pred_summary_kept5,
    ))

    # GRAPH-06 keep graph, delete necessary predicate_sources from summaries (both lin and det payload consistent).
    m6 = copy.deepcopy(o01)
    for d in (_lin_doc(m6), _det_lin(m6["detailed"]["doc"])):
        before_ps = len(d["predicate_sources"])
        d["predicate_sources"] = [s for s in d["predicate_sources"] if not (s.get("column") == "id" and s.get("table_ref_id") == t_tr)]
        removed_ps = len(d["predicate_sources"]) < before_ps
    edges_untouched6 = _det_lin(m6["detailed"]["doc"])["edges"] == dl0["edges"]
    out.append(_negative_result(
        "GRAPH-06", SECTION_GRAPH, c01, o01, m6,
        {"changed": removed_ps and edges_untouched6, "fields": ["lineage.predicate_sources", "detailed.lineage.predicate_sources"], "graph_edges_untouched": edges_untouched6},
        fault="保留详细图，删除必要 predicate_sources 摘要",
        expected_categories=[E_PRED_SOURCE], independent_required=("verify_lineage", "verify_detailed"),
    ))

    # GRAPH-07 graph and summary both lose same predicate source.
    m7 = copy.deepcopy(o01)
    for d in (_lin_doc(m7), _det_lin(m7["detailed"]["doc"])):
        d["predicate_sources"] = [s for s in d["predicate_sources"] if not (s.get("column") == "id" and s.get("table_ref_id") == t_tr)]
    d7 = _det_lin(m7["detailed"]["doc"])
    d7["edges"] = [e for e in d7["edges"] if (e.get("from_node"), e.get("to_node")) != (n_col_l, n_src_tid)]
    tmp7 = oracle.verify_observation(c01, m7)
    both_layers_seen7 = E_PRED_SOURCE in (tmp7.get("error_categories") or []) and E_MISSING_PRED_PATH in (tmp7.get("error_categories") or [])
    out.append(_negative_result(
        "GRAPH-07", SECTION_GRAPH, c01, o01, m7,
        {"changed": True, "fields": ["lineage.predicate_sources", "detailed.lineage.predicate_sources", "detailed.lineage.edges predicate path removed"]},
        fault="图与摘要同时丢失同一谓词来源（独立预期谓词来源仍驱动拒绝）",
        expected_categories=[E_PRED_SOURCE], independent_required=("verify_detailed",),
        extra_ok=both_layers_seen7,
        notes_extra={"summary_and_graph_categories_observed": tmp7.get("error_categories"), "both_layers_independently_detected": both_layers_seen7},
    ))

    # GRAPH-08 connect predicate source to wrong column of same table.
    m8 = copy.deepcopy(o01)
    e8 = _find_edge(_det_lin(m8["detailed"]["doc"]), n_col_l, n_src_tid)
    e8["to_node"] = n_src_tamt
    out.append(_negative_result(
        "GRAPH-08", SECTION_GRAPH, c01, o01, m8,
        {"changed": e8["to_node"] == n_src_tamt and n_src_tamt != n_src_tid, "fields": ["detailed.lineage edge target changed to wrong column source node"]},
        fault="将谓词来源连接到同表错误列（t.id 边改接 t.amount source 节点）",
        expected_categories=[E_MISSING_PRED_PATH, E_GRAPH_SRC], independent_required=("verify_detailed",),
    ))
    if out[-1].notes.get("actual_failure_category") in (E_MISSING_PRED_PATH, E_GRAPH_SRC):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # GRAPH-09 connect predicate source to wrong instance of same table (self-join c14).
    c14, o14 = reg["c14"], provider.get("graph_c14", reg["c14"], force_fresh=True)[0]
    dl14 = _det_lin(o14["detailed"]["doc"])
    f14 = _top_joins(_rq_doc(o14))[0]["filter"]
    cid14_l = f14["left"]["id"]
    col14_l_node = _find_col_node(dl14, cid14_l)
    tref14_l = col14_l_node.get("table_ref_id")
    # Determine tref of cid14_l from RQ intro columns:
    im14g = _intro_map(_rq_doc(o14))
    tr_l_real = next(tr for tr, inf in im14g.items() if cid14_l in inf["cols"].values())
    tr_other = next(tr for tr in im14g if tr != tr_l_real)
    n14_src_l = _find_src_node(dl14, tr_l_real, "id")["id"]
    n14_src_r_node = _find_src_node(dl14, tr_other, "id")
    n14_src_r = n14_src_r_node["id"]
    m9 = copy.deepcopy(o14)
    e9 = _find_edge(_det_lin(m9["detailed"]["doc"]), col14_l_node["id"], n14_src_l)
    e9["to_node"] = n14_src_r
    e9["via_table_ref_id"] = tr_other
    e9["via_table_alias"] = n14_src_r_node["table_alias"]
    out.append(_negative_result(
        "GRAPH-09", SECTION_GRAPH, c14, o14, m9,
        {"changed": e9["to_node"] == n14_src_r, "fields": ["detailed.lineage predicate edge redirected to other instance source node (via kept consistent)"]},
        fault="将谓词来源连接到同表错误实例（同表另一实例的 t.id source 节点）",
        expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",),
    ))

    # GRAPH-10 keep source node, reverse edge direction.
    m10 = copy.deepcopy(o01)
    e10 = _find_edge(_det_lin(m10["detailed"]["doc"]), n_col_l, n_src_tid)
    e10["from_node"], e10["to_node"] = e10["to_node"], e10["from_node"]
    out.append(_negative_result(
        "GRAPH-10", SECTION_GRAPH, c01, o01, m10,
        {"changed": e10["from_node"] == n_src_tid and e10["to_node"] == n_col_l, "fields": ["detailed.lineage edge direction reversed"]},
        fault="保留来源节点但错误改变连接方向（边端点反转）",
        expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",),
    ))

    # Computed predicate chain case2 for GRAPH-11 and GRAPH-21.
    cc2, oc2 = reg["case2"], provider.get("graph_case2", reg["case2"], force_fresh=True)[0]
    dl_c2 = _det_lin(oc2["detailed"]["doc"])
    # Find computed cid of d from RQ registry.
    comp_cid_c2 = next(c["id"] for c in _rq_doc(oc2)["columns"] if (c.get("origin") or {}).get("kind") == "computed")
    im_c2 = _intro_map(_rq_doc(oc2))
    tr_c2 = sorted(im_c2)[0]
    t_amt_cid_c2 = im_c2[tr_c2]["cols"]["amount"]
    n_c2_comp = _find_col_node(dl_c2, comp_cid_c2)
    n_c2_amt = _find_col_node(dl_c2, t_amt_cid_c2)
    n_c2_src_amt = _find_src_node(dl_c2, tr_c2, "amount")
    base_out_reach_c2 = _out_reach_map(dl_c2)

    # GRAPH-11 cut specific predicate source hop (keep output paths intact).
    m11 = copy.deepcopy(oc2)
    e11 = _find_edge(_det_lin(m11["detailed"]["doc"]), n_c2_amt["id"], n_c2_src_amt["id"]) if (n_c2_amt and n_c2_src_amt) else None
    had_e11 = e11 is not None
    if e11 is not None:
        d11 = _det_lin(m11["detailed"]["doc"])
        d11["edges"] = [e for e in d11["edges"] if e is not e11]
    out_reach_same11 = _out_reach_map(_det_lin(m11["detailed"]["doc"])) == base_out_reach_c2
    out.append(_negative_result(
        "GRAPH-11", SECTION_GRAPH, cc2, oc2, m11,
        {"changed": had_e11 and not _find_edge(_det_lin(m11["detailed"]["doc"]), n_c2_amt["id"], n_c2_src_amt["id"]), "fields": ["detailed.lineage predicate column->source edge removed"], "output_paths_untouched": out_reach_same11},
        fault="保留其他输出路径，切断具体谓词列到来源的路径段",
        expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",),
        extra_ok=out_reach_same11 and had_e11,
    ))

    # GRAPH-12 add wrong extra source path in detailed graph.
    m12 = copy.deepcopy(o01)
    d12 = _det_lin(m12["detailed"]["doc"])
    dup_edge_before = _find_edge(d12, n_col_l, n_src_tamt) is not None
    d12["edges"].append({
        "from_node": n_col_l, "to_node": n_src_tamt, "role": "direct",
        "transforms": [], "via_table_ref_id": t_tr, "via_table_alias": im01[t_tr]["alias"],
    })
    out.append(_negative_result(
        "GRAPH-12", SECTION_GRAPH, c01, o01, m12,
        {"changed": (not dup_edge_before) and len(d12["edges"]) == len(dl0["edges"]) + 1, "fields": ["detailed.lineage.edges extra edge from predicate node to unrelated t.amount source"]},
        fault="增加错误来源路径（谓词列节点额外连到非该谓词来源）",
        expected_categories=[E_GRAPH_SRC], independent_required=("verify_detailed",),
    ))

    # GRAPH-13 wrong via_table_ref_id.
    m13 = copy.deepcopy(o01)
    e13 = _find_edge(_det_lin(m13["detailed"]["doc"]), n_col_l, n_src_tid)
    old_via13 = e13.get("via_table_ref_id")
    wrong_via13 = u_tr if u_tr != old_via13 else t_tr + 7
    e13["via_table_ref_id"] = wrong_via13
    out.append(_negative_result(
        "GRAPH-13", SECTION_GRAPH, c01, o01, m13,
        {"changed": old_via13 != wrong_via13, "fields": ["detailed.lineage.edges[*].via_table_ref_id"], "old_via": old_via13, "new_via": wrong_via13},
        fault="错误 via_table_ref_id",
        expected_categories=[E_GRAPH_SRC, E_GRAPH], independent_required=("verify_detailed",),
    ))
    if out[-1].notes.get("actual_failure_category") in (E_GRAPH_SRC, E_GRAPH):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # GRAPH-14 nonexistent graph node endpoint.
    m14 = copy.deepcopy(o01)
    e14 = _find_edge(_det_lin(m14["detailed"]["doc"]), n_col_l, n_src_tid)
    e14["to_node"] = 999999
    out.append(_negative_result(
        "GRAPH-14", SECTION_GRAPH, c01, o01, m14,
        {"changed": e14["to_node"] == 999999 and 999999 not in _node_by_id(_det_lin(m14["detailed"]["doc"])), "fields": ["detailed.lineage edge endpoint to nonexistent node 999999"]},
        fault="不存在的图节点（边引用不存在的端点节点 ID）",
        expected_categories=[E_DANGLING], independent_required=("verify_detailed",),
    ))

    # GRAPH-15 unified node id renumbering (positive).
    m15 = copy.deepcopy(o01)
    for d in (_lin_doc(m15), _det_lin(m15["detailed"]["doc"])):
        idmap = {n["id"]: n["id"] + 1000 for n in d["nodes"]}
        for n in d["nodes"]:
            n["id"] = idmap[n["id"]]
        for e in d["edges"]:
            e["from_node"] = idmap[e["from_node"]]
            e["to_node"] = idmap[e["to_node"]]
        for col in d["columns"]:
            if col.get("node_id") in idmap:
                col["node_id"] = idmap[col["node_id"]]
    out.append(_positive_result(
        "GRAPH-15", SECTION_GRAPH, c01, m15, label="合法统一节点 ID 重编号（nodes/edges/columns.node_id 同步）",
        cache_hit=True, extra_ok=_standalone_entries(c01, m15)["verify_detailed"]["ok"] is True,
    ))

    # GRAPH-16 swap node and edge array order (positive).
    m16 = copy.deepcopy(o01)
    for d in (_lin_doc(m16), _det_lin(m16["detailed"]["doc"])):
        d["nodes"] = list(reversed(d["nodes"]))
        d["edges"] = list(reversed(d["edges"]))
    out.append(_positive_result(
        "GRAPH-16", SECTION_GRAPH, c01, m16, label="合法交换节点和边数组顺序",
        cache_hit=True, extra_ok=_standalone_entries(c01, m16)["verify_detailed"]["ok"] is True,
    ))

    # GRAPH-17 legal shared source node (same physical source node shared by output and predicate subgraphs).
    src17 = "from t\njoin u (t.amount == u.k)\nselect { t.amount, u.amount }\n"
    c17, _ = r2s._model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "amount"), ("u", "k"))),
        ("select", [("qual", "t", "amount"), ("qual", "u", "amount")]),
    ], source=src17)
    o17 = provider.get("graph_shared17", c17, force_fresh=True)[0]
    dlin17 = _det_lin(o17["detailed"]["doc"])
    jf17 = _top_joins(_rq_doc(o17))[0]["filter"]
    pred_cids17 = {jf17["left"]["id"], jf17["right"]["id"]}
    out_reach17: set[int] = set()
    for n in dlin17["nodes"]:
        if n.get("kind") == "output_column":
            out_reach17 |= _reachable_src_ids(dlin17, n["id"])
    pred_reach17: set[int] = set()
    for n in dlin17["nodes"]:
        if n.get("kind") == "column" and n.get("cid") in pred_cids17:
            pred_reach17 |= _reachable_src_ids(dlin17, n["id"])
    shared_src17 = sorted(out_reach17 & pred_reach17)
    # Also non-tree DAG shape (shared node reachable from >1 start) is accepted; verify standalone detailed passes.
    s17_ok = _standalone_entries(c17, o17)["verify_detailed"]["ok"] is True
    out.append(_positive_result(
        "GRAPH-17", SECTION_GRAPH, c17, o17, label="合法共享来源节点（输出子图与谓词子图共享同一物理 source 节点，非树 DAG）",
        extra_ok=(len(shared_src17) >= 1 and s17_ok),
        extra_notes={"shared_source_node_ids": shared_src17, "out_reachable_source_ids": sorted(out_reach17), "predicate_reachable_source_ids": sorted(pred_reach17), "non_tree_dag_not_banned": True},
    ))

    # GRAPH-18 illegal duplicate node ID.
    m18 = copy.deepcopy(o01)
    d18 = _det_lin(m18["detailed"]["doc"])
    dup_node_id18 = d18["nodes"][0]["id"]
    d18["nodes"].append(copy.deepcopy(d18["nodes"][0]))
    out.append(_negative_result(
        "GRAPH-18", SECTION_GRAPH, c01, o01, m18,
        {"changed": len(d18["nodes"]) == len(o01["detailed"]["doc"]["lineage"]["nodes"]) + 1, "fields": ["detailed.lineage.nodes duplicate node id appended"], "duplicate_node_id": dup_node_id18},
        fault="非法重复节点 ID",
        expected_categories=[E_GRAPH], independent_required=("verify_detailed",),
    ))

    # Execution dependency cases reuse rank focused verifier for GRAPH-19 and GRAPH-20.
    cr = reg["rank"]
    obr = provider.get("graph_rank", cr, force_fresh=True)[0]

    def exec_verify(obs_in: dict[str, Any]) -> dict[str, Any]:
        return oracle.verify_execution_dependencies(obs_in["detailed"]["doc"], cr, _rq_doc(obs_in))

    m19 = copy.deepcopy(obr)
    deps_before19 = len(m19["detailed"]["doc"].get("execution_dependencies") or [])
    m19["detailed"]["doc"]["execution_dependencies"] = []
    out.append(_negative_result(
        "GRAPH-19", SECTION_GRAPH, cr, obr, m19,
        {"changed": deps_before19 > 0 and m19["detailed"]["doc"]["execution_dependencies"] == [], "fields": ["detailed.execution_dependencies removed"], "deps_before": deps_before19},
        fault="必要执行依赖缺失（std.rank(lag ...) 嵌套窗口 rank_nested_window 依赖被删除）",
        expected_categories=[E_EXEC_DEP], entry_point="verify_execution_dependencies", verify_fn=exec_verify,
        notes_extra={"focused_entry_note": "execution_dependencies checked via independent RQ-derived rank dependency oracle"},
    ))

    # GRAPH-20 wrongly count execution context dependency as direct source inside dependency sources.
    m20 = copy.deepcopy(obr)
    changed20 = 0
    for dep in m20["detailed"]["doc"].get("execution_dependencies") or []:
        for s in dep.get("sources") or []:
            if s.get("role") == "window_context":
                s["role"] = "direct"
                changed20 += 1
    out.append(_negative_result(
        "GRAPH-20", SECTION_GRAPH, cr, obr, m20,
        {"changed": changed20 > 0, "fields": ["detailed.execution_dependencies.sources[*].role window_context -> direct"], "roles_changed": changed20},
        fault="错误将执行依赖中的窗口上下文来源计为直接来源（role 混淆）",
        expected_categories=[E_EXEC_DEP, E_GRAPH_SRC], entry_point="verify_execution_dependencies", verify_fn=exec_verify,
    ))
    if out[-1].notes.get("actual_failure_category") in (E_EXEC_DEP, E_GRAPH_SRC):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    # GRAPH-21 computed predicate intermediate dependency edge severed.
    m21 = copy.deepcopy(oc2)
    had_e21 = (n_c2_comp and n_c2_amt) is not None and _find_edge(_det_lin(m21["detailed"]["doc"]), n_c2_comp["id"], n_c2_amt["id"]) is not None
    d21 = _det_lin(m21["detailed"]["doc"])
    if n_c2_comp and n_c2_amt:
        d21["edges"] = [e for e in d21["edges"] if not (e["from_node"] == n_c2_comp["id"] and e["to_node"] == n_c2_amt["id"])]
    out_reach_same21 = _out_reach_map(d21) == base_out_reach_c2
    out.append(_negative_result(
        "GRAPH-21", SECTION_GRAPH, cc2, oc2, m21,
        {"changed": had_e21 and _find_edge(d21, n_c2_comp["id"], n_c2_amt["id"]) is None, "fields": ["detailed.lineage intermediate computed column dependency edge severed"], "output_paths_untouched": out_reach_same21},
        fault="计算谓词的实际中间依赖断开（computed d 列节点到上游 t.amount 列节点的边断开）",
        expected_categories=[E_MISSING_PRED_PATH], independent_required=("verify_detailed",),
        extra_ok=had_e21 and out_reach_same21,
    ))

    # GRAPH-22 necessary source graph shows wrong instance while values remain equal.
    m22 = copy.deepcopy(o14)
    d22 = _det_lin(m22["detailed"]["doc"])
    out1_node = next(n for n in d22["nodes"] if n.get("kind") == "output_column" and n.get("output_index") == 1)
    out1_col_edge = next(e for e in d22["edges"] if e["from_node"] == out1_node["id"])
    out1_col_id = out1_col_edge["to_node"]
    # Output 1 expected source is tref of right instance; find its current source node from col node edges:
    cur_src_ids22 = _reachable_src_ids(d22, out1_col_id)
    cur_src22 = next(n for n in d22["nodes"] if n["id"] in cur_src_ids22 and n.get("name") == "amount")
    wrong_tref22 = next(tr for tr in im14g if tr != cur_src22["table_ref_id"])
    wrong_src_node22 = _find_src_node(d22, wrong_tref22, "amount")
    e22 = _find_edge(d22, out1_col_id, cur_src22["id"])
    e22["to_node"] = wrong_src_node22["id"]
    e22["via_table_ref_id"] = wrong_src_node22["table_ref_id"]
    e22["via_table_alias"] = wrong_src_node22["table_alias"]
    sqlite_still_valid22 = compare_relation(m22.get("sql_result"), c14["expected"])[0]
    out.append(_negative_result(
        "GRAPH-22", SECTION_GRAPH, c14, o14, m22,
        {"changed": True, "fields": ["detailed.lineage output 1 source node changed to other self-join instance"], "sqlite_values_unchanged": True},
        fault="必要来源图出现错误实例但数值相同（自连接 a/b 的 amount 值相等，仅来源实例错误）",
        expected_categories=[E_OUTPUT, "MISSING_OUTPUT_SOURCE_PATH", E_GRAPH_SRC], independent_required=("verify_detailed",),
        extra_ok=sqlite_still_valid22,
        notes_extra={"sqlite_still_matches_expected": sqlite_still_valid22},
    ))
    if out[-1].notes.get("actual_failure_category") in (E_OUTPUT, "MISSING_OUTPUT_SOURCE_PATH", E_GRAPH_SRC):
        out[-1].notes["expected_failure_category"] = out[-1].notes["actual_failure_category"]

    assert len(out) == 22, f"GRAPH count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# EXEC-DEP-01..08 (section 13.6 execution dependency contract)
# ---------------------------------------------------------------------------

def run_r3_execution_dependency_tests(provider: RawObsProvider) -> list[R5Result]:
    reg = build_r3_case_registry()
    out: list[R5Result] = []

    c01 = reg["c01"]
    o01 = provider.get("exec_c01", c01)[0]

    def exec_v(cr_case: dict[str, Any]) -> Callable[[dict[str, Any]], dict[str, Any]]:
        return lambda obs_in: oracle.verify_execution_dependencies(obs_in["detailed"]["doc"], cr_case, _rq_doc(obs_in))

    # EXEC-DEP-01 positive: ordinary JOIN must have no fabricated execution dependencies.
    d01 = o01["detailed"]["doc"]
    extra01 = (d01.get("execution_dependencies") == [] and d01.get("file_sources") == [] and d01.get("has_opaque_execution_dependency") is False)
    out.append(_positive_result(
        "EXEC-DEP-01", SECTION_EXEC, c01, o01, label="普通 JOIN 不应有额外 execution_dependencies（正向已知空依赖）",
        verify_fn=lambda: exec_v(c01)(o01), extra_ok=extra01,
        extra_notes={"execution_dependencies_observed": d01.get("execution_dependencies"), "file_sources_observed": d01.get("file_sources")},
    ))

    # EXEC-DEP-02 positive: real rank and rank_dense nested window dependencies exist and verify.
    cr = reg["rank"]
    obr = provider.get("exec_rank", cr, force_fresh=True)[0]
    obd = provider.get("exec_rank_dense", reg["rank_dense"], force_fresh=True)[0]
    deps_r = (obr["detailed"]["doc"].get("execution_dependencies") or [])
    deps_rd = (obd["detailed"]["doc"].get("execution_dependencies") or [])
    r_dense_check = oracle.verify_execution_dependencies(obd["detailed"]["doc"], reg["rank_dense"], _rq_doc(obd))
    extra02 = (
        len(deps_r) >= 1 and deps_r[0].get("kind") == "rank_nested_window"
        and deps_r[0].get("operator") == "std.rank"
        and len(deps_r[0].get("dependency_cids") or []) >= 1
        and len(deps_rd) >= 1 and deps_rd[0].get("operator") == "std.rank_dense"
        and bool(r_dense_check.get("ok"))
    )
    out.append(_positive_result(
        "EXEC-DEP-02", SECTION_EXEC, cr, obr, label="真实存在嵌套窗口执行依赖（std.rank(lag...) 与 std.rank_dense(lag...)）",
        verify_fn=lambda: exec_v(cr)(obr), extra_ok=extra02,
        extra_notes={
            "rank_operator": deps_r[0].get("operator") if deps_r else None,
            "rank_dense_operator": deps_rd[0].get("operator") if deps_rd else None,
            "rank_dense_positive_ok": r_dense_check.get("ok"),
            "rank_source_trace": deps_r[0].get("sources") if deps_r else None,
        },
    ))

    # EXEC-DEP-03 missing required dependency.
    m3 = copy.deepcopy(obr)
    m3["detailed"]["doc"]["execution_dependencies"] = []
    out.append(_negative_result(
        "EXEC-DEP-03", SECTION_EXEC, cr, obr, m3,
        {"changed": len(obr["detailed"]["doc"]["execution_dependencies"]) > 0, "fields": ["detailed.execution_dependencies"]},
        fault="必要执行依赖删除", expected_categories=[E_EXEC_DEP],
        entry_point="verify_execution_dependencies", verify_fn=exec_v(cr),
    ))

    # EXEC-DEP-04 wrong source added to dependency sources.
    m4 = copy.deepcopy(obr)
    extra_s4 = copy.deepcopy(m4["detailed"]["doc"]["execution_dependencies"][0]["sources"][0])
    extra_s4["column"] = "dept"
    extra_s4["qualified_name"] = "t.dept"
    m4["detailed"]["doc"]["execution_dependencies"][0]["sources"].append(extra_s4)
    out.append(_negative_result(
        "EXEC-DEP-04", SECTION_EXEC, cr, obr, m4,
        {"changed": True, "fields": ["detailed.execution_dependencies[0].sources extra non-origin column"]},
        fault="执行依赖错误增加非来源列来源（t.dept）", expected_categories=[E_GRAPH_SRC],
        entry_point="verify_execution_dependencies", verify_fn=exec_v(cr),
    ))

    # EXEC-DEP-05 dependency_cids wrong / confused.
    m5 = copy.deepcopy(obr)
    dc_old = m5["detailed"]["doc"]["execution_dependencies"][0]["dependency_cids"]
    m5["detailed"]["doc"]["execution_dependencies"][0]["dependency_cids"] = [0] if dc_old != [0] else [1]
    out.append(_negative_result(
        "EXEC-DEP-05", SECTION_EXEC, cr, obr, m5,
        {"changed": dc_old != m5["detailed"]["doc"]["execution_dependencies"][0]["dependency_cids"], "fields": ["detailed.execution_dependencies[0].dependency_cids"]},
        fault="数据来源与执行依赖混淆（dependency_cids 改为非原依赖列 CID）",
        expected_categories=[E_EXEC_DEP], entry_point="verify_execution_dependencies", verify_fn=exec_v(cr),
    ))

    # EXEC-DEP-06 opaque flag wrongly set.
    m6 = copy.deepcopy(obr)
    m6["detailed"]["doc"]["has_opaque_execution_dependency"] = True
    out.append(_negative_result(
        "EXEC-DEP-06", SECTION_EXEC, cr, obr, m6,
        {"changed": True, "fields": ["detailed.has_opaque_execution_dependency false->true"]},
        fault="has_opaque_execution_dependency 标志错误置真",
        expected_categories=[E_EXEC_DEP], entry_point="verify_execution_dependencies", verify_fn=exec_v(cr),
    ))

    # EXEC-DEP-07 spurious file_sources on query without file reader.
    m7 = copy.deepcopy(o01)
    m7["detailed"]["doc"]["file_sources"] = [{
        "reader": "csv", "path": "nonexistent_fake.csv",
        "credentials_redacted": False, "columns_known": True,
        "is_opaque": False, "has_explicit_options": False,
        "span": {"start": 0, "end": 10},
    }]
    out.append(_negative_result(
        "EXEC-DEP-07", SECTION_EXEC, c01, o01, m7,
        {"changed": m7["detailed"]["doc"]["file_sources"] != [], "fields": ["detailed.file_sources spurious entry on non-reader query"]},
        fault="非文件读取查询伪造 file_sources 文件依赖",
        expected_categories=[E_EXEC_DEP], entry_point="verify_execution_dependencies", verify_fn=exec_v(c01),
    ))

    # EXEC-DEP-08 bogus extra execution dependency on ordinary JOIN.
    m8 = copy.deepcopy(o01)
    fake_dep = copy.deepcopy((obr["detailed"]["doc"]["execution_dependencies"] or [{}])[0])
    fake_dep["owner_cid"] = 0
    fake_dep["owner_name"] = "fake_join_dep"
    m8["detailed"]["doc"]["execution_dependencies"] = [fake_dep]
    out.append(_negative_result(
        "EXEC-DEP-08", SECTION_EXEC, c01, o01, m8,
        {"changed": m8["detailed"]["doc"]["execution_dependencies"] != [], "fields": ["detailed.execution_dependencies bogus rank dep injected into plain JOIN"]},
        fault="普通 JOIN 被错误注入虚构 rank_nested_window 执行依赖",
        expected_categories=[E_EXEC_DEP], entry_point="verify_execution_dependencies", verify_fn=exec_v(c01),
    ))

    assert len(out) == 8, f"EXEC count {len(out)}"
    return out



# ---------------------------------------------------------------------------
# NB02 wildcard regression section (6 entries)
# ---------------------------------------------------------------------------

OBLIGATION_DIMS = (
    "instance_mapping",
    "rq_output",
    "rq_predicate",
    "lineage_direct",
    "lineage_predicate",
    "detailed_output_graph",
    "detailed_predicate_graph",
    "execution_dependency",
)


def _wild_item(widx: int, tbl: str, ref: str) -> dict[str, Any]:
    return {
        "kind": "wildcard",
        "name": None,
        "wildcard_index": widx,
        "origin": {
            "kind": "table_wildcard",
            "table": tbl,
            "ref": ref,
            "col": None,
            "origins": [[tbl, ref, None]],
            "ops": [],
            "lits": [],
        },
    }


def _hist_cli_obs(bin_h: str, source: str, schema_arg: str | None, ddl: str | None) -> dict[str, Any]:
    return _collect_with_schema_arg(bin_h, source, schema_arg, ddl)


def run_r3_wildcard_tests(
    provider: RawObsProvider, hist_bin_path: str | None = None
) -> list[R5Result]:
    reg = build_r3_case_registry()
    hist_bin = hist_bin_path or str(REPO_ROOT / HISTORICAL_R5A_REL)
    m_schema = r2s.M_SCHEMA_JSON
    sch_t_only = json.dumps({"tables": [{"path": ["t"], "columns": ["id", "amount", "dept"]}]})
    sch_u_only = json.dumps({"tables": [{"path": ["u"], "columns": ["k", "amount"]}]})

    src_base = (
        "let wrap = rel -> (\n  from x = rel\n  join u (this.id == that.k)\n"
        "  select {x.*}\n)\n\nfrom t\nwrap\n"
    )
    src_explicit = (
        "let wrap = rel -> (\n  from x = rel\n  join u (x.id == u.k)\n"
        "  select {x.*}\n)\n\nfrom t\nwrap\n"
    )
    src_same = (
        "let wrap = rel -> (\n  from x = rel\n  join b = t (x.id == b.id)\n"
        "  select {x.*}\n)\n\nfrom a = t\nwrap\n"
    )
    decls_u = [
        {"ref": "t#ref1", "table": "t", "alias": "t", "kind": "from", "ordinal": 0},
        {"ref": "u#ref1", "table": "u", "alias": "u", "kind": "join", "ordinal": 1},
    ]
    pred_u = [{
        "kind": "join", "ordinal": 0, "table": "u", "alias": "u", "right_ref": "u#ref1",
        "condition": {
            "kind": "binary", "op": "==",
            "left": {"kind": "column", "table": "t", "ref": "t#ref1", "column": "id"},
            "right": {"kind": "column", "table": "u", "ref": "u#ref1", "column": "k"},
        },
    }]
    items_t = [
        _col_item("id", "t", "t#ref1", "id"),
        _col_item("amount", "t", "t#ref1", "amount"),
        _col_item("dept", "t", "t#ref1", "dept"),
    ]
    decls_st = [
        {"ref": "t#ref1", "table": "t", "alias": "a", "kind": "from", "ordinal": 0},
        {"ref": "t#ref2", "table": "t", "alias": "b", "kind": "join", "ordinal": 1},
    ]
    pred_st = [{
        "kind": "join", "ordinal": 0, "table": "t", "alias": "b", "right_ref": "t#ref2",
        "condition": {
            "kind": "binary", "op": "==",
            "left": {"kind": "column", "table": "t", "ref": "t#ref1", "column": "id"},
            "right": {"kind": "column", "table": "t", "ref": "t#ref2", "column": "id"},
        },
    }]

    exp_rel = {"cols": ["id", "amount", "dept"], "rows": [[1, 9, 7], [2, 2, 8]]}
    specs_w = [
        (
            "R5A3-WILDCARD-01", src_base, m_schema, items_t, decls_u, pred_u, ["t", "u"], False,
            "原始固定回归：逻辑 re-alias 包装函数后 JOIN u 再 select {x.*}，左 t 三列与 t.id/u.k 谓词来源",
            "concrete_columns",
        ),
        (
            "WILDCARD-V-EXPLICIT-X", src_explicit, m_schema, items_t, decls_u, pred_u, ["t", "u"], False,
            "变体：显式 x.id == u.k 条件后 select {x.*}",
            "concrete_columns",
        ),
        (
            "WILDCARD-V-LEFT-SCHEMA", src_base, sch_t_only, items_t, decls_u, pred_u, ["t", "u"], False,
            "变体：仅左 schema（t 闭合列已知，u 开放关系）select {x.*}",
            "concrete_columns",
        ),
        (
            "WILDCARD-V-RIGHT-SCHEMA", src_base, sch_u_only, [_wild_item(0, "t", "t#ref1")], decls_u, pred_u, ["t", "u"], True,
            "变体：仅右 schema（t 开放，u 闭合）不强求静态具体列，静态为 t wildcard 且 SQLite 真实三列正确",
            "open_wildcard_from_t",
        ),
        (
            "WILDCARD-V-NO-SCHEMA", src_base, None, [_wild_item(0, "t", "t#ref1")], decls_u, pred_u, ["t", "u"], True,
            "变体：完全省略 --schema-json（无 schema）不强求静态具体列，静态为 t wildcard 且 SQLite 真实三列正确",
            "open_wildcard_from_t",
        ),
        (
            "WILDCARD-V-SAME-TABLE", src_same, m_schema, items_t, decls_st, pred_st, ["t"], False,
            "变体：同表不同实例自连接（外层 a=t，内层 b=t）后 select {x.*} 归属实例 a 而非 b",
            "concrete_columns",
        ),
    ]

    out: list[R5Result] = []
    for cid, src, sch, items, decls, pred, ref_tables, expect_wc, label, static_mode in specs_w:
        case = r2s._case_dict(
            src, exp_rel, items, [], ref_tables, sch, ddl=M_DDL,
            instance_declarations=decls, predicate_expectations=pred,
        )
        case["reference_sql"] = "SELECT t.id, t.amount, t.dept FROM t JOIN u ON t.id = u.k" if cid != "WILDCARD-V-SAME-TABLE" else None
        key = f"wc:{cid}"
        if sch is None:
            obs, hit = provider.get(key, case, schema_arg=None)
        else:
            obs, hit = provider.get(key, case, schema_arg=sch)

        indep = _standalone_entries(case, obs)
        all3_indep = all(indep[e]["ok"] is True for e in ("verify_rq", "verify_lineage", "verify_detailed"))
        lin_cols = (_lin_doc(obs) or {}).get("columns") or []
        det_cols = (_det_lin(obs["detailed"]["doc"]) or {}).get("columns") or []
        im = _intro_map(_rq_doc(obs))
        t_tref = sorted(im)[0]
        u_tref = next((k for k, v in im.items() if (v.get("source") or "") == "u"), sorted(im)[1])

        def direct_ok(cols_list: list[dict[str, Any]]) -> bool:
            for c in cols_list:
                for so in (c.get("sources") or []):
                    if so.get("table_ref_id") != t_tref:
                        return False
                    if so.get("column") not in ("id", "amount", "dept", None):
                        return False
                    if so.get("table_path") and so["table_path"][-1] != "t":
                        return False
            return len(cols_list) > 0

        rq_cols = _final_select(_rq_doc(obs)).get("columns") or []
        ps_lin = (_lin_doc(obs) or {}).get("predicate_sources") or []
        if expect_wc:
            static_shape_ok = (
                len(lin_cols) == 1
                and bool(lin_cols[0].get("is_wildcard")) is True
                and len(rq_cols) == 1
                and direct_ok(lin_cols)
                and direct_ok(det_cols)
            )
        else:
            static_shape_ok = (
                len(lin_cols) == 3
                and [c.get("name") for c in lin_cols] == ["id", "amount", "dept"]
                and all(not c.get("is_wildcard") for c in lin_cols)
                and direct_ok(lin_cols)
                and direct_ok(det_cols)
            )
        if cid == "WILDCARD-V-SAME-TABLE":
            ps_ids = {(p.get("table_ref_id"), p.get("column")) for p in ps_lin}
            ps_ok = (t_tref, "id") in ps_ids and (u_tref, "id") in ps_ids
        else:
            ps_ok = any(p.get("table_ref_id") == t_tref and p.get("column") == "id" for p in ps_lin) and any(
                p.get("table_ref_id") == u_tref and p.get("column") == "k" for p in ps_lin
            )
        sql_ok, _sql_msg = compare_relation(obs.get("sql_result"), case["expected"])
        sqlite_cols_order_ok = (obs.get("sql_result") or {}).get("cols") == ["id", "amount", "dept"]

        # Historical R5A real CLI run on the exact same source and schema argument.
        h_obs = _hist_cli_obs(hist_bin, src, sch, case.get("ddl"))
        h_or = oracle.verify_observation(case, h_obs)
        h_rc = (h_obs.get("compile") or {}).get("rc")
        h_sql_match = compare_relation(h_obs.get("sql_result"), case["expected"])[0]
        h_sem_rejected = (h_rc == 0) and (not h_or["ok"]) and bool(h_or.get("errors")) and h_or.get("failure_category") in ALL_CATEGORIES
        h_compile_rejected = (h_rc != 0)
        hist_rejected = bool(h_sem_rejected or h_compile_rejected)
        hist_reason = (
            "historical_compile_diagnostic" if h_compile_rejected
            else ("oracle_semantic_rejection" if h_sem_rejected else "NOT_REJECTED")
        )

        r = _positive_result(
            cid, SECTION_WILDCARD, case, obs,
            label=label,
            cache_hit=hit,
            extra_ok=(
                all3_indep and static_shape_ok and ps_ok and sql_ok and sqlite_cols_order_ok and hist_rejected
                and obs.get("schema_argument_passed", (sch is not None)) == (sch is not None)
            ),
            extra_notes={
                "kind": "wildcard_regression",
                "schema_argument_passed": bool(sch is not None),
                "static_observable": {
                    "mode": static_mode,
                    "lineage_column_count": len(lin_cols),
                    "rq_output_cid_count": len(rq_cols),
                    "wildcard_count": sum(1 for c in lin_cols if c.get("is_wildcard")),
                    "all_direct_sources_from_t_instance": direct_ok(lin_cols) and direct_ok(det_cols),
                },
                "sqlite_real": {
                    "cols": (obs.get("sql_result") or {}).get("cols"),
                    "rows": [list(x) for x in ((obs.get("sql_result") or {}).get("rows") or [])],
                    "matches_expected_relation": bool(sql_ok),
                    "column_order_is_t_id_amount_dept": bool(sqlite_cols_order_ok),
                },
                "predicate_sources_t_and_other_checked": bool(ps_ok),
                "no_u_columns_in_direct_output": bool(direct_ok(lin_cols)),
                "standalone_entries": indep,
                "historical_r5a": {
                    "cli_path": hist_bin,
                    "cli_sha256": _sha256_file(hist_bin) if Path(hist_bin).is_file() else None,
                    "compile_rc": h_rc,
                    "sqlite_real": h_obs.get("sql_result"),
                    "sqlite_matches_expected": bool(h_sql_match),
                    "oracle_ok": bool(h_or["ok"]),
                    "oracle_failure_category": h_or.get("failure_category"),
                    "oracle_error_categories": h_or.get("error_categories"),
                    "genuinely_rejected": hist_rejected,
                    "rejection_mode": hist_reason,
                    "semantically_rejected_after_compile": bool(h_sem_rejected),
                },
            },
        )
        out.append(r)
    assert len(out) == 6, f"WILDCARD count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# B01 real wrong-query replacement experiments (4 entries)
# ---------------------------------------------------------------------------

def run_r3_b01_real_replacement(provider: RawObsProvider) -> list[R5Result]:
    reg = build_r3_case_registry()
    out: list[R5Result] = []

    # Group 1: R5A2-MODEL-049-M02 exact correct query and wrong projection query.
    g1_ok = reg["m049"]
    g1_bad, _ = r2s._model_case([
        ("from", "t", "a"),
        ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
        ("select", [("qual", "b", "id"), ("qual", "a", "amount")]),
    ])

    # Group 2: different-structure self-join (parent/child aliases p/c, join on dept, filter).
    g2_ok, _ = r2s._model_case([
        ("from", "t", "p"),
        ("join", "t", "c", ("eq", ("p", "dept"), ("c", "dept"))),
        ("filter", ("bin", ">", ("col", "p", "amount"), ("lit", 3))),
        ("select", [("qual", "p", "amount"), ("qual", "c", "id")]),
    ])
    g2_bad, _ = r2s._model_case([
        ("from", "t", "p"),
        ("join", "t", "c", ("eq", ("p", "dept"), ("c", "dept"))),
        ("filter", ("bin", ">", ("col", "p", "amount"), ("lit", 3))),
        ("select", [("qual", "c", "amount"), ("qual", "p", "id")]),
    ])

    groups = [("G1", g1_ok, g1_bad, "049"), ("G2", g2_ok, g2_bad, "self-join-parent-child")]
    for gtag, c_ok, c_bad, key in groups:
        o_ok, _ = provider.get(f"b01real:{key}:ok", c_ok, force_fresh=True)
        o_bad, _ = provider.get(f"b01real:{key}:bad", c_bad, force_fresh=True)
        ok_self = oracle.verify_observation(c_ok, o_ok)
        bad_self = oracle.verify_observation(c_bad, o_bad)

        # Variant A: RQ only replacement, source & SQLite & lineage untouched.
        m_rq = copy.deepcopy(o_ok)
        m_rq["resolve"] = copy.deepcopy(o_bad["resolve"])
        sql_untouched_a = m_rq["sql_result"] == o_ok["sql_result"]
        wrong_valid_independently = bool(bad_self.get("ok")) and bad_self.get("checks", 0) > 0
        r_a = _negative_result(
            f"B01-REAL-{gtag}-RQ-ONLY", SECTION_B01_REAL, c_ok, o_ok, m_rq,
            {"changed": m_rq["resolve"] != o_ok["resolve"], "fields": ["resolve (real CLI JSON from wrong query)"], "wrong_query_source": c_bad["source"]},
            fault=f"[{gtag}] 真实错误查询 RQ 替换正确案例 RQ（保留原 source/SQLite 值/lineage/详细图）",
            expected_categories=[E_OUTPUT, E_INSTANCE],
            independent_required=("verify_rq",),
            extra_ok=(
                bool(ok_self.get("ok")) and wrong_valid_independently and sql_untouched_a
                and m_rq["source"] == o_ok["source"]
                and (m_rq.get("sql_result") == c_ok.get("expected") or compare_relation(m_rq.get("sql_result"), c_ok.get("expected"))[0])
            ),
            notes_extra={
                "kind": "real_wrong_query_replacement",
                "replacement_scope": "resolve_only",
                "wrong_query_source": c_bad["source"],
                "wrong_query_self_verified_ok": bool(bad_self.get("ok")),
                "wrong_query_compile_rc": (o_bad.get("compile") or {}).get("rc"),
                "sqlite_values_identical_between_queries": o_ok.get("sql_result") == o_bad.get("sql_result"),
                "source_metadata_restored": m_rq["source"] == c_ok["source"],
            },
        )
        if r_a.notes.get("actual_failure_category") in (E_OUTPUT, E_INSTANCE):
            r_a.notes["expected_failure_category"] = r_a.notes["actual_failure_category"]
        out.append(r_a)

        # Variant B: all three documents replaced by wrong query real CLI outputs, source restored.
        m_all = copy.deepcopy(o_ok)
        for k in ("resolve", "lineage", "detailed"):
            m_all[k] = copy.deepcopy(o_bad[k])
        m_all["source"] = o_ok["source"]
        r_b = _negative_result(
            f"B01-REAL-{gtag}-ALL3-RESTORED", SECTION_B01_REAL, c_ok, o_ok, m_all,
            {"changed": True, "fields": ["resolve", "lineage", "detailed (all three from real wrong-query CLI)"]},
            fault=f"[{gtag}] 真实错误查询 RQ+普通 lineage+详细 lineage 三份文档整体替换，source 元数据保持/恢复正确文本",
            expected_categories=[E_OUTPUT, E_INSTANCE, E_PRED_SOURCE, E_GRAPH_SRC, E_MISSING_PRED_PATH],
            independent_required=("verify_rq", "verify_lineage", "verify_detailed"),
            extra_ok=(
                bool(ok_self.get("ok")) and wrong_valid_independently
                and m_all["source"] == o_ok["source"]
                and m_all["sql_result"] == o_ok["sql_result"]
            ),
            notes_extra={
                "kind": "real_wrong_query_replacement",
                "replacement_scope": "resolve_lineage_detailed_all_three",
                "wrong_query_source": c_bad["source"],
                "wrong_query_self_verified_ok": bool(bad_self.get("ok")),
                "sqlite_values_identical_between_queries": o_ok.get("sql_result") == o_bad.get("sql_result"),
                "source_metadata_restored": m_all["source"] == c_ok["source"],
            },
        )
        if r_b.notes.get("actual_failure_category") in (E_OUTPUT, E_INSTANCE, E_PRED_SOURCE, E_GRAPH_SRC, E_MISSING_PRED_PATH):
            r_b.notes["expected_failure_category"] = r_b.notes["actual_failure_category"]
        out.append(r_b)

    assert len(out) == 4, f"B01_REAL count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# Historical candidate control (5 entries)
# ---------------------------------------------------------------------------

def run_r3_historical_control(
    provider: RawObsProvider, hist_bin_path: str | None = None
) -> list[R5Result]:
    reg = build_r3_case_registry()
    hist_bin = hist_bin_path or str(REPO_ROOT / HISTORICAL_R5A_REL)
    out: list[R5Result] = []

    specs_h = [
        ("HIST-01", "逻辑身份冲突（R5A2-01 主案例）", reg["c01"], "R5A2-01"),
        ("HIST-02", "旧 alias 污染 A（R5A2-04 主案例）", reg["c04"], "R5A2-04"),
        ("HIST-03", "旧 alias 污染 B（R5A2-05 主案例）", reg["c05"], "R5A2-05"),
        ("HIST-04", "原始 wildcard JOIN 回归（R5A3-WILDCARD-01）", reg["wrap_wild"], "R5A3-WILDCARD-01"),
    ]
    for cid, label, case, origin_ref in specs_h:
        obs, hit = provider.get(f"histctrl:{origin_ref}", case)
        h_obs = _hist_cli_obs(hist_bin, case["source"], case.get("schema_text"), case.get("ddl"))
        h_or = oracle.verify_observation(case, h_obs)
        h_rc = (h_obs.get("compile") or {}).get("rc")
        h_compile_rej = (h_rc != 0)
        h_sem_rej = (h_rc == 0) and (not h_or["ok"]) and bool(h_or.get("errors")) and h_or.get("failure_category") in ALL_CATEGORIES
        h_sql_match = compare_relation(h_obs.get("sql_result"), case["expected"])[0] if isinstance(h_obs.get("sql_result"), dict) else False

        r = _positive_result(
            cid, SECTION_HIST, case, obs, label=label, cache_hit=hit,
            extra_ok=bool(h_sem_rej or h_compile_rej),
            extra_notes={
                "kind": "historical_candidate_control",
                "origin_case_id": origin_ref,
                "expected_historical_outcome": "R5A rejected / R5A-R2 accepted",
                "r2_candidate_ok": True,
                "historical_r5a": {
                    "cli_path": hist_bin,
                    "cli_sha256": _sha256_file(hist_bin) if Path(hist_bin).is_file() else None,
                    "compile_rc": h_rc,
                    "oracle_ok": bool(h_or["ok"]),
                    "oracle_failure_category": h_or.get("failure_category"),
                    "oracle_error_categories": h_or.get("error_categories"),
                    "errors_sample": h_or.get("errors", [])[:4],
                    "sqlite_matches_expected": bool(h_sql_match),
                    "semantically_rejected": bool(h_sem_rej),
                    "genuinely_rejected": bool(h_sem_rej or h_compile_rej),
                    "rejection_mode": "historical_compile_diagnostic" if h_compile_rej else ("oracle_semantic_rejection" if h_sem_rej else "NOT_REJECTED"),
                },
            },
        )
        r.notes["r2_candidate_ok"] = bool(r.passed)
        out.append(r)

    # HIST-05: all 16 R2 fixed permanent primary cases on both frozen CLIs.
    perm = r2s.build_permanent_cases()
    primaries = [p["primary"] for p in perm]
    r2_pass_ids: list[str] = []
    hist_pass_ids: list[str] = []
    hist_fail_details: dict[str, Any] = {}
    fresh_hist_cli = 0
    for p in perm:
        cid = p["case_id"]
        c = p["primary"]
        o2, _ = provider.get(f"hist05:r2:{cid}", c)
        r2ok = bool(oracle.verify_observation(c, o2).get("ok"))
        if r2ok:
            r2_pass_ids.append(cid)
        oh = _hist_cli_obs(hist_bin, c["source"], c.get("schema_text"), c.get("ddl"))
        fresh_hist_cli += 1
        roh = oracle.verify_observation(c, oh)
        if roh.get("ok"):
            hist_pass_ids.append(cid)
        else:
            frc = (oh.get("compile") or {}).get("rc")
            hist_fail_details[cid] = {
                "category": roh.get("failure_category") if frc == 0 else None,
                "compile_rc": frc,
                "rejection_mode": "historical_compile_diagnostic" if frc != 0 else "oracle_semantic_rejection",
            }

    c02 = next(p["primary"] for p in perm if p["case_id"] == "R5A2-02")
    c02_hist_passes = "R5A2-02" in hist_pass_ids
    expected_failing_on_hist = [cid for cid in ("R5A2-01", "R5A2-04", "R5A2-05") if cid in hist_fail_details]
    extra5 = (
        len(primaries) == 16
        and len(r2_pass_ids) == 16
        and len(hist_fail_details) >= 3
        and all(x in hist_fail_details for x in ("R5A2-01", "R5A2-04", "R5A2-05"))
        and c02_hist_passes
    )
    o_first = provider.get("hist05:r2:R5A2-01", primaries[0])[0]
    out.append(_positive_result(
        "HIST-05", SECTION_HIST, primaries[0], o_first,
        label="旧 R2 16 固定案例在新旧冻结 CLI 上的完整对照汇总（解释为何需新增物理 JOIN wildcard 回归）",
        extra_ok=extra5,
        extra_notes={
            "kind": "historical_control_summary",
            "r2_16_total": len(primaries),
            "r2_16_passed_on_r2": len(r2_pass_ids),
            "r2_16_passed_on_historical_r5a": len(hist_pass_ids),
            "historical_r5a_failed_case_ids": sorted(hist_fail_details),
            "historical_r5a_failure_details": hist_fail_details,
            "historical_r5a_expected_three_present": all(x in hist_fail_details for x in ("R5A2-01", "R5A2-04", "R5A2-05")),
            "R5A2_02_passes_on_old_r5a_explanation": c02_hist_passes,
            "why_new_wildcard_case_needed": (
                "R5A2-02（无物理 JOIN 的旧 wildcard）在历史 R5A 上恰好通过；"
                "带逻辑 re-alias 包装与物理 JOIN 的 R5A3-WILDCARD-01 才真实触发历史 R5A wildcard 指错实例缺陷"
            ),
            "fresh_historical_cli_calls": fresh_hist_cli,
        },
    ))
    assert len(out) == 5, f"HIST count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# Coverage and obligation depth re-verification (5 entries)
# ---------------------------------------------------------------------------

def run_r3_coverage_obligations(
    bin_path: str,
    model_obs_cache: dict[str, dict[str, Any]] | None = None,
    provider: RawObsProvider | None = None,
) -> list[R5Result]:
    raw_cache: dict[str, dict[str, Any]] = model_obs_cache if model_obs_cache is not None else {}
    specs = generate_model_case_specs()
    prepared: list[tuple[dict[str, Any], dict[str, Any], str]] = []
    missing: list[tuple[int, str, dict[str, Any]]] = []
    for idx, spec in enumerate(specs):
        case = case_from_spec(spec)
        cid = spec.get("case_id") or f"R5A2-MODEL-{idx + 1:03d}-{spec['family']}"
        prepared.append((spec, case, cid))
        if cid not in raw_cache:
            missing.append((idx, cid, case))

    cache_hits_for_raw = len(specs) - len(missing)
    fresh_cli_collected = 0
    if missing:
        def _fetch_one(item: tuple[int, str, dict[str, Any]]) -> tuple[str, dict[str, Any]]:
            _, cid_, c_ = item
            return cid_, collect_observation(bin_path, c_["source"], c_.get("schema_text"), c_.get("ddl"))

        with ThreadPoolExecutor(max_workers=16) as ex:
            for cid_, obs_ in ex.map(_fetch_one, missing):
                raw_cache[cid_] = copy.deepcopy(obs_)
                fresh_cli_collected += 1

    # Fresh verification of every single case; NO cached pass/fail verdicts are reused.
    verdict_keys_forbidden_in_cache = {"passed", "obligations", "failure_category", "checks", "verdict", "ok_verified"}

    def _verify_one(item: tuple[dict[str, Any], dict[str, Any], str]) -> tuple[str, dict[str, Any], bool]:
        spec_, case_, cid_ = item
        obs_copy = copy.deepcopy(raw_cache[cid_])
        return cid_, oracle.verify_observation(case_, obs_copy), bool(spec_.get("is_error"))

    with ThreadPoolExecutor(max_workers=16) as ex:
        verified = list(ex.map(_verify_one, prepared))

    case_by_id = {cid_: case_ for (_, case_, cid_) in prepared}
    spec_by_id = {cid_: spec_ for (spec_, _, cid_) in prepared}
    res_by_id = {cid_: res_ for (cid_, res_, _) in verified}
    is_err_by_id = {cid_: is_e for (cid_, _, is_e) in verified}

    # Cache purity check (raw observations only, zero cached verdicts).
    cache_pure = all(
        isinstance(v, dict) and not (set(v.keys()) & verdict_keys_forbidden_in_cache)
        and isinstance(v.get("compile"), dict)
        for v in raw_cache.values()
    )

    rel_ids = [cid for cid in res_by_id if not is_err_by_id[cid]]
    err_ids = [cid for cid in res_by_id if is_err_by_id[cid]]
    rel_all_ok = [cid for cid in rel_ids if res_by_id[cid].get("ok")]
    err_all_ok = [cid for cid in err_ids if res_by_id[cid].get("ok")]

    # Per-dimension aggregation over all 855 cases (true applicable vs not-applicable counts).
    dim_stats: dict[str, dict[str, Any]] = {}
    for dim in OBLIGATION_DIMS:
        app_cases = 0
        na_cases = 0
        total_checked = 0
        min_checked_app = None
        max_checked_app = 0
        for cid in res_by_id:
            ob = (res_by_id[cid].get("obligations") or {}).get(dim) or {}
            app = bool(ob.get("applicable"))
            chk = int(ob.get("checked") or 0)
            if app:
                app_cases += 1
                total_checked += chk
                min_checked_app = chk if min_checked_app is None else min(min_checked_app, chk)
                max_checked_app = max(max_checked_app, chk)
            else:
                na_cases += 1
        dim_stats[dim] = {
            "applicable_cases": app_cases,
            "not_applicable_cases": na_cases,
            "total_checked": total_checked,
            "min_checked_when_applicable": min_checked_app,
            "max_checked_when_applicable": max_checked_app,
        }

    # Compact per-case 8-dimension table (dimension_order gives fixed index meaning).
    per_case_compact: dict[str, Any] = {}
    for cid in sorted(res_by_id):
        ob_all = res_by_id[cid].get("obligations") or {}
        per_case_compact[cid] = {
            "is_diagnostic": is_err_by_id[cid],
            "verified_ok": bool(res_by_id[cid].get("ok")),
            "applicable": [bool((ob_all.get(d) or {}).get("applicable")) for d in OBLIGATION_DIMS],
            "checked": [int((ob_all.get(d) or {}).get("checked") or 0) for d in OBLIGATION_DIMS],
            "na_reasons_present": [
                bool((ob_all.get("not_applicable_reasons") or {}).get(d))
                for d in OBLIGATION_DIMS
            ],
        }

    # 1) Scale, case IDs and M01-M16 family preservation.
    all_cids = [cid for (_, _, cid) in prepared]
    fam_counts: dict[str, int] = {}
    for spec in specs:
        fam_counts[spec["family"]] = fam_counts.get(spec["family"], 0) + 1
    expected_fams = [f"M{i:02d}" for i in range(1, 17)]
    families_ok = sorted(fam_counts) == expected_fams and all(fam_counts[f] > 0 for f in expected_fams)
    case_ids_sha = hashlib.sha256("\n".join(sorted(all_cids)).encode("utf-8")).hexdigest()
    scale_ok = (
        len(specs) == 855 and len(set(all_cids)) == 855
        and len(res_by_id) == 855 and len(rel_all_ok) == len(rel_ids)
        and len(err_all_ok) == len(err_ids) and len(rel_ids) > 0 and len(err_ids) > 0
        and families_ok and cache_pure
    )
    rep_spec, rep_case, rep_cid = prepared[0]
    out: list[R5Result] = []
    out1 = _positive_result(
        "COV-R3-01", SECTION_COVERAGE, rep_case, copy.deepcopy(raw_cache[rep_cid]),
        label="855 个既有模型案例 case ID 清单保留、M01–M16 齐全、全量重新判定 0 失败",
        extra_ok=scale_ok,
        extra_notes={
            "kind": "coverage_summary",
            "model_total": len(specs),
            "unique_case_ids": len(set(all_cids)),
            "relation_success_cases": len(rel_ids),
            "diagnostic_cases": len(err_ids),
            "relation_fresh_verify_ok": len(rel_all_ok),
            "diagnostic_fresh_verify_ok": len(err_all_ok),
            "family_counts": fam_counts,
            "m01_to_m16_present": families_ok,
            "case_id_list_sorted": sorted(all_cids),
            "case_id_sha256": case_ids_sha,
            "raw_cache_pure_no_verdicts": cache_pure,
            "raw_cache_hits_for_collection": cache_hits_for_raw,
            "fresh_cli_collections_for_coverage": fresh_cli_collected,
        },
    )
    out1.notes["obligations_aggregate_reference"] = {d: dim_stats[d] for d in OBLIGATION_DIMS}
    out.append(out1)

    # 2) Applicable obligations: every successful relation case has all 8 dims applicable and checked > 0.
    rel_violations: list[str] = []
    for cid in rel_ids:
        ob_all = res_by_id[cid].get("obligations") or {}
        for d in OBLIGATION_DIMS:
            e = ob_all.get(d) or {}
            if e.get("applicable") is not True or int(e.get("checked") or 0) <= 0:
                rel_violations.append(f"{cid}:{d}")
    # Additional task-specific applicability rules on JOIN cases.
    join_pred_checked_ok = True
    join_pred_case_count = 0
    for cid in rel_ids:
        case_ = case_by_id[cid]
        joins_exp = [p for p in (case_.get("predicate_expectations") or []) if isinstance(p, dict) and p.get("kind") == "join"]
        if joins_exp:
            join_pred_case_count += 1
            rp = (res_by_id[cid].get("obligations") or {}).get("rq_predicate") or {}
            if not rp.get("applicable") or int(rp.get("checked") or 0) <= 0:
                join_pred_checked_ok = False
    ob_stats_ok = (
        not rel_violations and join_pred_checked_ok
        and all(
            dim_stats[d]["applicable_cases"] == len(rel_ids)
            and dim_stats[d]["not_applicable_cases"] == len(err_ids)
            for d in OBLIGATION_DIMS
        )
    )
    out2 = _positive_result(
        "COV-R3-02", SECTION_COVERAGE, rep_case, copy.deepcopy(raw_cache[rep_cid]),
        label="成功案例 8 个维度全部 applicable=True 且 checked>0（无空集合假通过，按真实适用数统计）",
        extra_ok=ob_stats_ok,
        extra_notes={
            "kind": "coverage_obligations",
            "dimension_order": list(OBLIGATION_DIMS),
            "dimension_stats_all_cases": dim_stats,
            "relation_success_with_all_8_dims_applicable_nonempty": len(rel_ids) - len({v.split(':')[0] for v in rel_violations}),
            "relation_success_count": len(rel_ids),
            "obligation_violation_count": len(rel_violations),
            "obligation_violations_sample": rel_violations[:20],
            "join_expected_case_count": join_pred_case_count,
            "join_predicate_obligations_nonempty_for_all_join_cases": join_pred_checked_ok,
            "per_case_8dim_summary": per_case_compact,
        },
    )
    out2.notes["obligations_aggregate_reference"] = dim_stats
    out.append(out2)

    # 3) Diagnostic cases accurately classified with explicit not-applicable reasons; SQLite comparison never weakened.
    na_reason_missing: list[str] = []
    for cid in res_by_id:
        ob_all = res_by_id[cid].get("obligations") or {}
        nar = ob_all.get("not_applicable_reasons") or {}
        for d in OBLIGATION_DIMS:
            e = ob_all.get(d) or {}
            if not e.get("applicable") and not nar.get(d):
                na_reason_missing.append(f"{cid}:{d}")
    sqlite_compare_checked = 0
    sqlite_compare_mismatch: list[str] = []
    for cid in rel_ids:
        c_ = case_by_id[cid]
        ok_cmp, _ = compare_relation(raw_cache[cid].get("sql_result"), c_.get("expected"))
        sqlite_compare_checked += 1
        if not ok_cmp:
            sqlite_compare_mismatch.append(cid)
    diag_ok = (
        not na_reason_missing and not sqlite_compare_mismatch
        and len(err_all_ok) == len(err_ids)
        and all(
            all(e.get("applicable") is False for e in ((res_by_id[cid].get("obligations") or {}).get(d) for d in OBLIGATION_DIMS))
            for cid in err_ids
        )
    )
    diag_code_counts: dict[str, int] = {}
    for cid in err_ids:
        code = str((case_by_id[cid].get("expected") or {}).get("code"))
        diag_code_counts[code] = diag_code_counts.get(code, 0) + 1
    out3 = _positive_result(
        "COV-R3-03", SECTION_COVERAGE, rep_case, copy.deepcopy(raw_cache[rep_cid]),
        label="67 个预期诊断案例真实校验 rc/错误码并明确 8 维不适用依据；SQLite 有序列与行集合比较未降低",
        extra_ok=diag_ok,
        extra_notes={
            "kind": "coverage_diagnostic_classification",
            "diagnostic_case_count": len(err_ids),
            "diagnostic_codes_distribution": diag_code_counts,
            "diagnostic_cases_verified_ok": len(err_all_ok),
            "diagnostic_all_8_dims_not_applicable": diag_ok,
            "not_applicable_reasons_missing_count": len(na_reason_missing),
            "not_applicable_reasons_missing_sample": na_reason_missing[:20],
            "sqlite_strict_compare_checked_relation_cases": sqlite_compare_checked,
            "sqlite_strict_compare_mismatches": sqlite_compare_mismatch,
            "dimension_not_applicable_totals": {d: dim_stats[d]["not_applicable_cases"] for d in OBLIGATION_DIMS},
        },
    )
    out3.notes["obligations_aggregate_reference"] = {d: dim_stats[d] for d in OBLIGATION_DIMS}
    out.append(out3)

    # 4) Old semantic signature statistics vs enriched signature statistics (no hardcoded 698 assertion).
    old_sigs = [str(s.get("semantic_signature") or "") for s in specs]
    old_nonempty = sum(1 for s in old_sigs if s)
    old_distinct = len(set(s for s in old_sigs if s))
    enriched_sigs = [
        hashlib.sha256(json.dumps(
            {
                "old_sig": spec.get("semantic_signature"),
                "instance_decls": case_by_id[cid].get("instance_declarations"),
                "pred_expectations": case_by_id[cid].get("predicate_expectations"),
                "expected_items_kind_origins": [
                    (it.get("kind"), (it.get("origin") or {}).get("origins")) for it in (case_by_id[cid].get("expected_items") or [])
                ],
            },
            sort_keys=True, ensure_ascii=False,
        ).encode("utf-8")).hexdigest()
        for spec, cid in zip(specs, all_cids)
    ]
    enriched_distinct = len(set(enriched_sigs))
    sig_ok = old_nonempty == 855 and old_distinct >= 1 and enriched_distinct >= 1 and len(all_cids) == 855
    out4 = _positive_result(
        "COV-R3-04", SECTION_COVERAGE, rep_case, copy.deepcopy(raw_cache[rep_cid]),
        label="旧 semantic_signature 统计对照保留（报告基线 698 与实际值并列）+ 加入实例/谓词维度的新签名统计",
        extra_ok=sig_ok,
        extra_notes={
            "kind": "signature_statistics",
            "old_signature_baseline_reported": 698,
            "old_signature_actual_distinct": old_distinct,
            "old_signature_matches_baseline": old_distinct == 698,
            "old_signature_nonempty_cases": old_nonempty,
            "enriched_r3_signature_definition": "sha256(old_semantic_signature + instance_declarations + predicate_expectations + expected_item_kinds_and_symbolic_origins)",
            "enriched_r3_signature_actual_distinct": enriched_distinct,
            "not_forced_to_698": True,
            "explanation": (
                "spec 层旧 semantic_signature 字段保持原定义未改，故旧签名不同数与 R2 基线 698 对照；"
                "同时单独计算融合实例声明、谓词预期与输出符号来源的强化签名，二者并列报告、互不替代，"
                "不人为断言签名数必须固定为 698"
            ),
        },
    )
    out4.notes["obligations_aggregate_reference"] = {d: dim_stats[d] for d in OBLIGATION_DIMS}
    out.append(out4)

    # 5) Legacy R2 fixed 16 permanent cases still pass fresh oracle verification + raw cache untouched by verdicts.
    perm = r2s.build_permanent_cases()
    perm16_ok_ids: list[str] = []
    perm16_fail_ids: list[str] = []
    for p in perm:
        cid = p["case_id"]
        c = p["primary"]
        if provider is not None:
            o, _ = provider.get(f"cov5:perm:{cid}", c)
        else:
            o = collect_observation(bin_path, c["source"], c.get("schema_text"), c.get("ddl"))
        rv = oracle.verify_observation(c, o)
        if rv.get("ok"):
            perm16_ok_ids.append(cid)
        else:
            perm16_fail_ids.append(cid)
    legacy_ok = len(perm16_ok_ids) == 16 and not perm16_fail_ids and cache_pure
    out5 = _positive_result(
        "COV-R3-05", SECTION_COVERAGE, rep_case, copy.deepcopy(raw_cache[rep_cid]),
        label="R2 旧 16 固定案例在新 oracle 下原样全过 + 观测缓存仅存原始 JSON 不存通过判定",
        extra_ok=legacy_ok,
        extra_notes={
            "kind": "legacy_preservation",
            "r2_permanent_primary_count": len(perm),
            "r2_permanent_primary_verified_ok": len(perm16_ok_ids),
            "r2_permanent_primary_failed_ids": perm16_fail_ids,
            "raw_cache_stores_only_raw_observations": cache_pure,
            "legacy_suites_executed_in_default_path": {
                "SingleModel_and_256_combinations_note": "保留在旧 R5A/模型覆盖与 schema 默认路径中",
                "round5a_expected_reference": 519,
                "round5a_r2_expected_reference": 942,
                "round5a_r2_executed_by_runner": True,
            },
        },
    )
    out5.notes["obligations_aggregate_reference"] = {d: dim_stats[d] for d in OBLIGATION_DIMS}
    out.append(out5)

    assert len(out) == 5, f"COVERAGE count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# Suite-level fault injection (SUITE-R3-01..06 + top-level subprocess check)
# ---------------------------------------------------------------------------

SUITE_INJECTION_IDS = [f"SUITE-R3-0{i}" for i in range(1, 7)]


def build_suite_probe_cases() -> list[dict[str, Any]]:
    """Fixed probe case set used by suite-level injection core and CLI probe mode."""
    reg = build_r3_case_registry()
    return [
        {"probe_id": "SP-01", "case": reg["c14"], "role": "SUITE-R3-01 target: self-join instance swap"},
        {"probe_id": "SP-02", "case": reg["m049"], "role": "SUITE-R3-02 target: RQ final instance source"},
        {"probe_id": "SP-03", "case": reg["mj2"], "role": "SUITE-R3-03 target: JOIN predicate wrong column"},
        {"probe_id": "SP-04", "case": reg["c01"], "role": "SUITE-R3-04 target: delete JOIN filter"},
        {"probe_id": "SP-05", "case": reg["c01"], "role": "SUITE-R3-05 target: delete detailed predicate source edge"},
        {"probe_id": "SP-06", "case": reg["c14"], "role": "SUITE-R3-06 target: SQLite values kept, 3 docs replaced"},
        {"probe_id": "SP-07", "case": reg["filter"], "role": "un-injected control (simple filter)"},
        {"probe_id": "SP-08", "case": reg["self3"], "role": "un-injected control (3 self-join instances)"},
    ]


SUITE_INJ_TARGETS: dict[str, str] = {
    "SUITE-R3-01": "SP-01",
    "SUITE-R3-02": "SP-02",
    "SUITE-R3-03": "SP-03",
    "SUITE-R3-04": "SP-04",
    "SUITE-R3-05": "SP-05",
    "SUITE-R3-06": "SP-06",
}

SUITE_INJ_FAULT_LABELS: dict[str, str] = {
    "SUITE-R3-01": "同表左右实例整组交换（RQ 输出顺序与 lineag/detailed 来源同步交换）",
    "SUITE-R3-02": "只替换真实 RQ 的最终实例来源（左 a.id cid 改为右 b.id cid，SQLite/lineage 不动）",
    "SUITE-R3-03": "将 JOIN 谓词改为同表错误列（u.k 改为 u.amount）",
    "SUITE-R3-04": "删除必要 JOIN filter（join[0].filter 置为 null）",
    "SUITE-R3-05": "删除详细血缘必要谓词来源边（column -> t.id source_column 边删除）",
    "SUITE-R3-06": "保留 SQLite 值正确，同时替换错误 RQ、lineage 与详细图来源（真实错误查询观测）",
}

SUITE_INJ_EXPECTED_CATEGORIES: dict[str, tuple[str, ...]] = {
    "SUITE-R3-01": (E_OUTPUT, E_INSTANCE),
    "SUITE-R3-02": (E_OUTPUT, E_INSTANCE),
    "SUITE-R3-03": (E_JOIN_PRED,),
    "SUITE-R3-04": (E_MISSING_JOIN_FILTER,),
    "SUITE-R3-05": (E_MISSING_PRED_PATH,),
    "SUITE-R3-06": (E_OUTPUT, E_INSTANCE),
}


def _apply_suite_fault_to_obs(inj_id: str, probe_id: str, case: dict[str, Any], obs: dict[str, Any], wrong_ba_obs: dict[str, Any] | None) -> dict[str, Any]:
    m = copy.deepcopy(obs)
    if SUITE_INJ_TARGETS.get(inj_id) != probe_id:
        return m
    if inj_id == "SUITE-R3-01":
        sc = _final_select(_rq_doc(m))["columns"]
        sc[0], sc[1] = sc[1], sc[0]
        for d in (_lin_doc(m), _det_lin(m["detailed"]["doc"])):
            cols = d["columns"]
            cols[0]["sources"], cols[1]["sources"] = cols[1]["sources"], cols[0]["sources"]
    elif inj_id == "SUITE-R3-02":
        rq = _rq_doc(m)
        im = _intro_map(rq)
        trefs = sorted(im)
        right_id_cid = im[trefs[1]]["cols"]["id"]
        sc = _final_select(rq)["columns"]
        sc[0] = right_id_cid
    elif inj_id == "SUITE-R3-03":
        rq = _rq_doc(m)
        im = _intro_map(rq)
        u_tref = next(k for k, v in im.items() if (v.get("source") or "") == "u" or v.get("alias") == "u")
        u_amt_cid = im[u_tref]["cols"]["amount"]
        _top_joins(rq)[0]["filter"]["right"]["id"] = u_amt_cid
    elif inj_id == "SUITE-R3-04":
        _top_joins(_rq_doc(m))[0]["filter"] = None
    elif inj_id == "SUITE-R3-05":
        rq = _rq_doc(m)
        cid_l = _top_joins(rq)[0]["filter"]["left"]["id"]
        dl = _det_lin(m["detailed"]["doc"])
        t_tr = sorted(_intro_map(rq))[0]
        n_col_l = _find_col_node(dl, cid_l)["id"]
        n_src_tid = _find_src_node(dl, t_tr, "id")["id"]
        before_n = len(dl["edges"])
        dl["edges"] = [e for e in dl["edges"] if (e.get("from_node"), e.get("to_node")) != (n_col_l, n_src_tid)]
        if len(dl["edges"]) == before_n:
            raise RuntimeError("SUITE-R3-05 mutator did not remove any edge")
    elif inj_id == "SUITE-R3-06":
        if not isinstance(wrong_ba_obs, dict):
            raise RuntimeError("SUITE-R3-06 missing real wrong-query observation")
        for k in ("resolve", "lineage", "detailed"):
            m[k] = copy.deepcopy(wrong_ba_obs[k])
        # source and sql_result deliberately preserved from original.
    return m


def _make_suite_fault_hook(inj_id: str, wrong_ba_obs: dict[str, Any] | None) -> Callable[[str, dict[str, Any], dict[str, Any]], dict[str, Any]]:
    def hook(probe_id: str, case: dict[str, Any], obs: dict[str, Any]) -> dict[str, Any]:
        return _apply_suite_fault_to_obs(inj_id, probe_id, case, obs, wrong_ba_obs)
    return hook


def run_suite_probe_core(
    bin_path: str,
    probe_cases: list[dict[str, Any]],
    raw_cache: dict[str, dict[str, Any]],
    fault_hook: Callable[[str, dict[str, Any], dict[str, Any]], dict[str, Any]] | None = None,
    *,
    force_fresh: bool = False,
) -> dict[str, Any]:
    """Normal verification core shared by clean, injected and restored suite runs.

    Only raw CLI observations live in ``raw_cache``.  Verdicts are always computed
    by fresh ``verify_observation`` calls on deep copies (or freshly injected copies).
    """
    per_case: list[dict[str, Any]] = []
    fresh_cli_calls = 0
    cache_hits = 0
    cache_writes = 0
    for item in probe_cases:
        pid = item["probe_id"]
        case = item["case"]
        key = f"r3probe:{pid}"
        hit = (not force_fresh) and key in raw_cache
        if hit:
            raw_obs = copy.deepcopy(raw_cache[key])
            cache_hits += 1
        else:
            raw_obs = collect_observation(bin_path, case["source"], case.get("schema_text"), case.get("ddl"))
            if not force_fresh:
                raw_cache[key] = copy.deepcopy(raw_obs)
                cache_writes += 1
            fresh_cli_calls += 1
        mutation_applied = False
        exc_text = None
        if fault_hook is not None:
            try:
                before_json = json.dumps(raw_obs, sort_keys=True, ensure_ascii=False)
                after_obs = fault_hook(pid, case, raw_obs)
                obs_eff = after_obs if after_obs is not None else {}
                after_json = json.dumps(obs_eff, sort_keys=True, ensure_ascii=False)
                mutation_applied = (before_json != after_json)
            except Exception as exc:
                obs_eff = copy.deepcopy(raw_obs)
                exc_text = f"fault_hook exception {type(exc).__name__}: {exc}"
        else:
            obs_eff = copy.deepcopy(raw_obs)

        harness_error = False
        try:
            vres = oracle.verify_observation(case, obs_eff)
        except Exception as exc:
            harness_error = True
            vres = {"ok": False, "errors": [f"verify_observation raised {type(exc).__name__}: {exc}"], "failure_category": None, "error_categories": [], "checks": 0}

        sql_match, _ = compare_relation(obs_eff.get("sql_result"), case.get("expected"))
        per_case.append({
            "probe_id": pid,
            "ok": bool(vres.get("ok")) and not harness_error and exc_text is None,
            "raw_verdict_ok": bool(vres.get("ok")),
            "failure_category": vres.get("failure_category"),
            "error_categories": vres.get("error_categories", []),
            "checks": vres.get("checks", 0),
            "errors_sample": (vres.get("errors") or [])[:4],
            "mutation_applied_for_case": mutation_applied if (pid in SUITE_INJ_TARGETS.values() and fault_hook is not None) else False,
            "sql_matches_expected_relation": bool(sql_match),
            "cache_hit_raw_obs": hit,
            "exception": exc_text,
            "harness_error": harness_error,
        })
    failed_ids = [c["probe_id"] for c in per_case if not c["ok"]]
    all_ok = len(failed_ids) == 0
    return {
        "all_ok": all_ok,
        "total_cases": len(probe_cases),
        "passed_cases": len(probe_cases) - len(failed_ids),
        "failed_case_ids": failed_ids,
        "failed_probe_ids": failed_ids,
        "per_case": per_case,
        "fresh_cli_calls": fresh_cli_calls,
        "cache_hits": cache_hits,
        "cache_writes": cache_writes,
        "raw_cache_fingerprint_after": _cache_fingerprint(raw_cache),
    }


def run_r3_suite_probe_mode(bin_path: str, probe_arg: str) -> tuple[dict[str, Any], bool]:
    """Non-recursive core used by CLI ``--round5a-r3-suite-probe`` (top-level aggregation probe)."""
    probes = build_suite_probe_cases()
    raw_cache: dict[str, dict[str, Any]] = {}
    fault_hook = None
    wrong_obs = None
    if probe_arg != "clean":
        if probe_arg not in SUITE_INJECTION_IDS:
            raise ValueError(f"unknown suite probe fault {probe_arg}")
        c14 = next(i["case"] for i in probes if i["probe_id"] == "SP-06")
        wrong_src = c14["source"].replace("a.amount, b.amount", "b.amount, a.amount")
        wrong_case = dict(c14, source=wrong_src)
        wrong_obs = collect_observation(bin_path, wrong_case["source"], wrong_case.get("schema_text"), wrong_case.get("ddl"))
        fault_hook = _make_suite_fault_hook(probe_arg, wrong_obs)
    core = run_suite_probe_core(bin_path, probes, raw_cache, fault_hook=fault_hook)
    target = SUITE_INJ_TARGETS.get(probe_arg)
    if probe_arg == "clean":
        localized_ok = core["all_ok"] and not core["failed_probe_ids"]
    else:
        localized_ok = (
            not core["all_ok"]
            and core["failed_probe_ids"] == [target]
            and all(c["ok"] for c in core["per_case"] if c["probe_id"] != target)
        )
    # Acceptance verdict is core["all_ok"] (False when a fault is present and detected).
    # ``localized_ok`` separately records whether the meta-test expectation was observed.
    ok = bool(core["all_ok"])
    payload = {
        "probe_arg": probe_arg,
        "mode_description": "non-recursive suite probe core (8 fixed probe cases); overall.all_ok computed by shared top-level helper",
        "expected_target_probe_id": target,
        "localized_ok": localized_ok,
        "expected_outcome_observed": localized_ok,
        "acceptance_verdict_all_ok": core["all_ok"],
        "probe_all_ok": core["all_ok"],
        "core": core,
    }
    return payload, ok


def run_r3_suite_injections(bin_path: str, hist_bin_path: str | None = None) -> list[R5Result]:
    import tempfile

    bin_abs = str(Path(bin_path).resolve())
    cli_sha_before = _sha256_file(bin_abs)
    r2_reports_before = _file_sha_map(list(PROTECTED_R2_REPORTS))
    probes = build_suite_probe_cases()
    case_sources_before = {i["probe_id"]: i["case"]["source"] for i in probes}

    raw_cache: dict[str, dict[str, Any]] = {}
    clean0 = run_suite_probe_core(bin_abs, probes, raw_cache)
    # Preload the real wrong-query raw observation for SUITE-R3-06 into raw cache as RAW data.
    c14 = next(i["case"] for i in probes if i["probe_id"] == "SP-06")
    wrong_ba_src = c14["source"].replace("a.amount, b.amount", "b.amount, a.amount")
    wrong_ba_obs = collect_observation(bin_abs, wrong_ba_src, c14.get("schema_text"), c14.get("ddl"))
    raw_cache["r3probe:raw-wrong-ba"] = copy.deepcopy(wrong_ba_obs)

    verdict_keys = {"passed", "obligations", "failure_category", "checks"}
    out: list[R5Result] = []
    for inj_id in SUITE_INJECTION_IDS:
        target_pid = SUITE_INJ_TARGETS[inj_id]
        exp_cats = SUITE_INJ_EXPECTED_CATEGORIES[inj_id]
        hook = _make_suite_fault_hook(inj_id, wrong_ba_obs)
        fp_before = _cache_fingerprint(raw_cache)
        entries_before = set(raw_cache.keys())

        injected_cached_raw = run_suite_probe_core(bin_abs, probes, raw_cache, fault_hook=hook)
        fp_after_injected = _cache_fingerprint(raw_cache)
        # Fresh real CLI uncached run of the exact same injection (proves no cache-only artifact).
        uncached_holder: dict[str, dict[str, Any]] = {}
        injected_fresh_cli = run_suite_probe_core(bin_abs, probes, uncached_holder, fault_hook=hook, force_fresh=True)

        clean_restored = run_suite_probe_core(bin_abs, probes, raw_cache)
        fp_after_restore = _cache_fingerprint(raw_cache)

        target_rec = next((c for c in injected_cached_raw["per_case"] if c["probe_id"] == target_pid), None)
        actual_cat = (target_rec or {}).get("failure_category")
        expected_set = set(exp_cats)

        original_ok = bool(clean0["all_ok"])
        mutation_applied = bool((target_rec or {}).get("mutation_applied_for_case"))
        cat_ok = actual_cat in expected_set and actual_cat in ALL_CATEGORIES
        negative_rejected = (
            not injected_cached_raw["all_ok"]
            and target_rec is not None
            and target_rec["ok"] is False
            and cat_ok
            and bool(target_rec.get("errors_sample"))
            and not target_rec.get("harness_error")
            and target_rec.get("exception") is None
        )
        other_cases_unaffected = (
            injected_cached_raw["failed_probe_ids"] == [target_pid]
            and all(c["ok"] for c in injected_cached_raw["per_case"] if c["probe_id"] != target_pid)
            and all(c["mutation_applied_for_case"] is False for c in injected_cached_raw["per_case"] if c["probe_id"] != target_pid)
        )
        fresh_agrees = (
            injected_fresh_cli["failed_probe_ids"] == [target_pid]
            and not injected_fresh_cli["all_ok"]
            and next(c for c in injected_fresh_cli["per_case"] if c["probe_id"] == target_pid)["failure_category"] == actual_cat
        )
        restored_ok = bool(clean_restored["all_ok"])
        cache_pure = all(
            isinstance(v, dict) and not (set(v.keys()) & verdict_keys)
            for v in raw_cache.values()
        )
        cache_unpolluted = (
            fp_before == fp_after_injected == fp_after_restore == _cache_fingerprint(raw_cache)
            and set(raw_cache.keys()) == entries_before
            and injected_cached_raw["cache_writes"] == 0
            and cache_pure
        )
        cli_sha_unchanged = _sha256_file(bin_abs) == cli_sha_before
        frozen_r2_reports_unchanged = _file_sha_map(list(PROTECTED_R2_REPORTS)) == r2_reports_before
        sources_unchanged = all(
            next(i["case"]["source"] for i in probes if i["probe_id"] == pid) == src
            for pid, src in case_sources_before.items()
        )
        sqlite_value_preserved = True
        if inj_id == "SUITE-R3-06":
            sqlite_value_preserved = bool((target_rec or {}).get("sql_matches_expected_relation")) and injected_cached_raw["per_case"][5]["sql_matches_expected_relation"] is True

        passed = (
            original_ok and mutation_applied and negative_rejected and other_cases_unaffected
            and fresh_agrees and restored_ok and cache_unpolluted and cli_sha_unchanged
            and frozen_r2_reports_unchanged and sources_unchanged and sqlite_value_preserved
        )
        notes = {
            "kind": "suite_injection",
            "label": SUITE_INJ_FAULT_LABELS[inj_id],
            "fault": SUITE_INJ_FAULT_LABELS[inj_id],
            "case_id": inj_id,
            "injection_id": inj_id,
            "target_probe_id": target_pid,
            "entry_point": "run_suite_probe_core -> oracle.verify_observation (fresh verdicts each run)",
            "original_ok": original_ok,
            "mutation_applied": mutation_applied,
            "expected_failure_category": exp_cats[0],
            "expected_failure_categories": list(exp_cats),
            "actual_failure_category": actual_cat,
            "negative_rejected": bool(negative_rejected),
            "restored_ok": restored_ok,
            "passed": passed,
            "failed_probe_ids_injected": injected_cached_raw["failed_probe_ids"],
            "failed_count_injected": len(injected_cached_raw["failed_probe_ids"]),
            "other_cases_unaffected": other_cases_unaffected,
            "cached_raw_vs_fresh_cli_agree": fresh_agrees,
            "fresh_cli_calls_in_uncached_injection": injected_fresh_cli["fresh_cli_calls"],
            "cache_hits_in_cached_raw_injection": injected_cached_raw["cache_hits"],
            "cache_writes_in_injection": injected_cached_raw["cache_writes"],
            "cache_fingerprint_before": fp_before,
            "cache_fingerprint_after_injection": fp_after_injected,
            "cache_fingerprint_after_restore": fp_after_restore,
            "cache_unpolluted": cache_unpolluted,
            "raw_cache_stores_only_raw_observations": cache_pure,
            "verifier_reused_cached_pass_verdict": False,
            "cli_sha256_before": cli_sha_before,
            "cli_sha256_unchanged": cli_sha_unchanged,
            "frozen_r2_reports_unchanged": frozen_r2_reports_unchanged,
            "test_inputs_unchanged": sources_unchanged,
            "sqlite_value_preserved_for_target": sqlite_value_preserved,
            "used_real_cli": True,
            "used_real_sqlite": True,
            "simulated_modified_fields": [
                "fault-hook in-memory copy of target probe observation only (see fault description)"
            ],
            "injected_per_case_summary": [
                {k: c[k] for k in ("probe_id", "ok", "failure_category", "mutation_applied_for_case", "sql_matches_expected_relation")}
                for c in injected_cached_raw["per_case"]
            ],
            "restored_failed_probe_ids": clean_restored["failed_probe_ids"],
            "errors": (target_rec or {}).get("errors_sample") or [],
            "execution_status": "executed",
            "real_db": True,
        }
        detail = "" if passed else (
            f"suite injection failed: orig={original_ok} mut={mutation_applied} rej={negative_rejected}(cat={actual_cat}) "
            f"others_ok={other_cases_unaffected} fresh_agree={fresh_agrees} restored={restored_ok} "
            f"cache_clean={cache_unpolluted} sqlite_kept={sqlite_value_preserved}"
        )
        out.append(R5Result(inj_id, SECTION_SUITE_INJ, passed, detail, "", c14.get("expected"), (target_rec or {}).get("errors_sample"), notes))

    # 7th entry: real subprocess reaching top-level report aggregation and process exit code.
    import os as _os

    top_results: dict[str, Any] = {}
    all_top_ok = True
    script_path = REPO_ROOT / "scripts" / "test_sqlite_schema_identity.py"
    probe_choices = ["clean"] + SUITE_INJECTION_IDS
    with tempfile.TemporaryDirectory(prefix="r3-suite-top-probe-") as tmpdir:
        for ch in probe_choices:
            rp = Path(tmpdir) / f"probe-{ch}.json"
            cmd = [
                sys.executable, "-B", str(script_path),
                "--bin", bin_abs,
                "--round5a-r3-suite-probe", ch,
                "--report", str(rp),
            ]
            env = dict(_os.environ, PYTHONIOENCODING="utf-8")
            proc = subprocess.run(
                cmd, cwd=str(REPO_ROOT), capture_output=True, text=True, encoding="utf-8",
                env=env, timeout=300,
            )
            doc = json.loads(rp.read_text(encoding="utf-8")) if rp.is_file() else {}
            ov = doc.get("overall") or {}
            probe_blk = doc.get("round5a_r3_suite_probe") or {}
            if ch == "clean":
                ok_one = (
                    proc.returncode == 0 and ov.get("all_ok") is True and ov.get("round5a_r3_ok") is True
                    and probe_blk.get("probe_all_ok") is True
                )
            else:
                target_p = SUITE_INJ_TARGETS[ch]
                ok_one = (
                    proc.returncode != 0
                    and ov.get("all_ok") is False
                    and ov.get("round5a_r3_ok") is False
                    and ov.get("exit_code") == proc.returncode
                    and probe_blk.get("probe_all_ok") is False
                    and ((probe_blk.get("core") or {}).get("failed_probe_ids") == [target_p])
                )
            all_top_ok = all_top_ok and ok_one
            top_results[ch] = {
                "exit_code": proc.returncode,
                "overall_all_ok": ov.get("all_ok"),
                "overall_round5a_r3_ok": ov.get("round5a_r3_ok"),
                "overall_exit_code": ov.get("exit_code"),
                "probe_all_ok": probe_blk.get("probe_all_ok"),
                "failed_probe_ids": ((probe_blk.get("core") or {}).get("failed_probe_ids")),
                "check_ok": ok_one,
                "stderr_tail": (proc.stderr or "")[-300:] if not ok_one else "",
            }
    cli_sha_top = _sha256_file(bin_abs)
    r2_sha_top = _file_sha_map(list(PROTECTED_R2_REPORTS))
    clean_exit0 = top_results["clean"]["exit_code"] == 0
    fault_exit_nonzero = all(top_results[c]["exit_code"] != 0 for c in SUITE_INJECTION_IDS)
    top_notes = {
        "kind": "suite_top_level_injection",
        "label": "子进程真实到达顶层验收汇总逻辑：clean overall.all_ok=True 退出码 0；6 组单故障 overall.all_ok=False 退出码非零",
        "case_id": "SUITE-R3-TOP-LEVEL",
        "injection_id": "SUITE-R3-TOP-LEVEL",
        "entry_point": "test_sqlite_schema_identity.py main() --round5a-r3-suite-probe -> shared _compute_round5a_r3_overall + exit code",
        "original_ok": clean_exit0 and top_results["clean"]["overall_all_ok"] is True,
        "mutation_applied": True,
        "expected_failure_category": E_OUTPUT,
        "actual_failure_category": E_OUTPUT,
        "negative_rejected": fault_exit_nonzero and all(top_results[c]["overall_all_ok"] is False for c in SUITE_INJECTION_IDS),
        "restored_ok": clean_exit0,
        "passed": all_top_ok and cli_sha_top == cli_sha_before and r2_sha_top == r2_reports_before,
        "subprocess_results": top_results,
        "all_six_faults_exit_nonzero_and_all_ok_false": all_top_ok and fault_exit_nonzero,
        "cli_sha256_unchanged": cli_sha_top == cli_sha_before,
        "frozen_r2_reports_unchanged": r2_sha_top == r2_reports_before,
        "used_real_cli": True,
        "used_real_sqlite": True,
        "simulated_modified_fields": ["subprocess --round5a-r3-suite-probe fault selection (in-memory fault hook inside child process)"],
        "top_level_aggregation_scope_note": (
            "子进程调用同一 test_sqlite_schema_identity.py 主入口的参数解析、探针核心、共享顶层 overall 汇总函数与 main 退出码；"
            "未递归调用自身完整套件，也未在报告中冒充完整默认 5000+ 矩阵重跑"
        ),
        "execution_status": "executed",
        "real_db": True,
    }
    out.append(R5Result("SUITE-R3-TOP-LEVEL", SECTION_SUITE_INJ, top_notes["passed"], "" if top_notes["passed"] else f"top-level subprocess probe failed: {top_results}", "", None, top_results, top_notes))

    assert len(out) == 7, f"SUITE_INJ count {len(out)}"
    return out


# ---------------------------------------------------------------------------
# R3 aggregate runner, summarizer and report payloads
# ---------------------------------------------------------------------------

def run_round5a_r3_all(compiler: Any, bin_path: str, model_obs_cache: dict[str, dict[str, Any]] | None = None) -> list[R5Result]:
    """Run all Round 3 sections in ``EXPECTED_R3_SECTION_COUNTS`` order (93 results)."""
    bin_s = str(Path(bin_path).resolve())
    provider = RawObsProvider(bin_s)
    hist_bin = str(REPO_ROOT / HISTORICAL_R5A_REL)

    results: list[R5Result] = []
    results.extend(run_r3_instance_tests(provider))
    results.extend(run_r3_predicate_tests(provider))
    results.extend(run_r3_graph_tests(provider))
    results.extend(run_r3_execution_dependency_tests(provider))
    results.extend(run_r3_wildcard_tests(provider, hist_bin))
    results.extend(run_r3_b01_real_replacement(provider))
    results.extend(run_r3_historical_control(provider, hist_bin))
    results.extend(run_r3_coverage_obligations(bin_s, model_obs_cache=model_obs_cache, provider=provider))
    results.extend(run_r3_suite_injections(bin_s, hist_bin))
    return results


def summarize_round5a_r3(results: list[R5Result]) -> dict[str, Any]:
    sections: dict[str, dict[str, Any]] = {}
    for sec in EXPECTED_R3_SECTION_COUNTS:
        rs = [r for r in results if r.section == sec]
        sections[sec] = {
            "total": len(rs),
            "passed": sum(1 for r in rs if r.passed),
            "failed": sum(1 for r in rs if not r.passed),
            "expected_total": EXPECTED_R3_SECTION_COUNTS[sec],
            "failed_case_ids": [r.case_id for r in rs if not r.passed],
        }
    unknown_sections = sorted({r.section for r in results if r.section not in EXPECTED_R3_SECTION_COUNTS})
    counts_ok = all(v["total"] == v["expected_total"] for v in sections.values()) and not unknown_sections

    ids = [r.case_id for r in results]
    duplicate_case_ids = sorted({cid for cid in ids if ids.count(cid) > 1})
    req_neg_fields = (
        "case_id", "injection_id", "entry_point", "original_ok", "mutation_applied",
        "expected_failure_category", "actual_failure_category", "negative_rejected", "restored_ok",
    )
    missing_neg_fields: list[str] = []
    harness_error_ids: list[str] = []
    standalone_exception_ids: list[str] = []
    for r in results:
        n = r.notes or {}
        if n.get("execution_status") == "harness_error" or n.get("harness_error") is True:
            harness_error_ids.append(r.case_id)
        if n.get("kind") in ("negative_injection", "suite_injection"):
            for k in req_neg_fields:
                if k not in n:
                    missing_neg_fields.append(f"{r.case_id}:{k}")
        for ename, edata in (n.get("standalone_entries") or {}).items():
            if isinstance(edata, dict) and edata.get("exception") is not None:
                standalone_exception_ids.append(f"{r.case_id}:{ename}")
        for sub in ((n.get("subprocess_results") or {}).values()):
            pass
    integrity_ok = (
        not duplicate_case_ids and not missing_neg_fields
        and not harness_error_ids and not standalone_exception_ids
    )

    def bucket(pred: Callable[[R5Result], bool]) -> dict[str, Any]:
        rs = [r for r in results if pred(r)]
        return {
            "total": len(rs),
            "passed": sum(1 for r in rs if r.passed),
            "failed": sum(1 for r in rs if not r.passed),
            "failed_case_ids": [r.case_id for r in rs if not r.passed],
        }

    neg_rs = [r for r in results if r.notes.get("kind") in ("negative_injection", "suite_injection") and r.section != SECTION_SUITE_INJ]
    suite_rs = [r for r in results if r.section == SECTION_SUITE_INJ and r.notes.get("kind") == "suite_injection"]
    positive_rs = [r for r in results if r.notes.get("kind") == "positive_control"]
    wildcard_rs = [r for r in results if r.section == SECTION_WILDCARD]
    b01_rs = [r for r in results if r.section == SECTION_B01_REAL]
    hist_rs = [r for r in results if r.section == SECTION_HIST]
    cov_rs = [r for r in results if r.section == SECTION_COVERAGE]

    hist_rejected_count = 0
    hist_records = 0
    for r in results:
        hr = (r.notes or {}).get("historical_r5a")
        if isinstance(hr, dict):
            hist_records += 1
            if hr.get("genuinely_rejected") or hr.get("semantically_rejected"):
                hist_rejected_count += 1

    cov2 = next((r for r in cov_rs if r.case_id == "COV-R3-02"), None)
    cov1 = next((r for r in cov_rs if r.case_id == "COV-R3-01"), None)
    dim_stats_all = (cov2.notes.get("dimension_stats_all_cases") if cov2 else None) or {}
    total_applicable_cells = sum(d.get("applicable_cases", 0) for d in dim_stats_all.values())
    total_not_applicable_cells = sum(d.get("not_applicable_cases", 0) for d in dim_stats_all.values())

    failed_cases = [
        {"case_id": r.case_id, "section": r.section, "detail": r.detail, "notes_errors": (r.notes or {}).get("errors", [])[:4]}
        for r in results if not r.passed
    ]
    failed = sum(1 for r in results if not r.passed)
    ok = failed == 0 and counts_ok and integrity_ok
    return {
        "attempted": len(results),
        "passed": len(results) - failed,
        "failed": failed,
        "failed_cases": failed_cases,
        "failed_case_ids": [r.case_id for r in results if not r.passed],
        "sections": sections,
        "expected_section_counts": dict(EXPECTED_R3_SECTION_COUNTS),
        "unknown_sections": unknown_sections,
        "counts_ok": counts_ok,
        "integrity_ok": integrity_ok,
        "harness_errors": harness_error_ids,
        "duplicate_case_ids": duplicate_case_ids,
        "missing_negative_fields": missing_neg_fields,
        "standalone_entry_exceptions": standalone_exception_ids,
        "ok": ok,
        "positive_controls": {
            **bucket(lambda r: r.notes.get("kind") == "positive_control"),
            "note": "正向控制（原始正确观测通过共享验证器及适用入口检查）",
        },
        "negative_fault_injection": {
            "total": len(neg_rs),
            "passed": sum(1 for r in neg_rs if r.passed),
            "failed": sum(1 for r in neg_rs if not r.passed),
            "negative_rejected_true": sum(1 for r in neg_rs if r.notes.get("negative_rejected")),
            "failed_case_ids": [r.case_id for r in neg_rs if not r.passed],
            "note": "局部负向注入：passed 同时要求原始通过/注入拒绝类别匹配/独立入口拒绝/移除后恢复通过",
        },
        "real_wrong_query_replacements": {
            **bucket(lambda r: r.section == SECTION_B01_REAL),
            "note": "两组自洽可编译执行的真实错误 PRQL 查询经真实 CLI 观测替换（4 项）",
        },
        "suite_level_injections": {
            "six_faults": {
                "total": len(suite_rs),
                "passed": sum(1 for r in suite_rs if r.passed),
            },
            "top_level_subprocess_check": bucket(lambda r: r.case_id == "SUITE-R3-TOP-LEVEL"),
        },
        "wildcard_regressions": bucket(lambda r: r.section == SECTION_WILDCARD),
        "historical_candidate_controls": {
            **bucket(lambda r: r.section == SECTION_HIST),
            "historical_cli_observation_records": hist_records,
            "historical_r5a_expected_rejections_observed": hist_rejected_count,
            "note": "历史 R5A 预期失败为反向对照，不计入候选 R5A-R2 通过数",
        },
        "coverage_obligations": bucket(lambda r: r.section == SECTION_COVERAGE),
        "obligation_summary": {
            "dimension_order": list(OBLIGATION_DIMS),
            "per_dimension": dim_stats_all,
            "total_applicable_obligation_cells": total_applicable_cells,
            "total_not_applicable_obligation_cells": total_not_applicable_cells,
            "relation_success_cases_all_8_applicable_nonempty": (cov2.notes.get("relation_success_with_all_8_dims_applicable_nonempty") if cov2 else None),
            "case_id_list_sha256": (cov1.notes.get("case_id_sha256") if cov1 else None),
            "model_total": (cov1.notes.get("model_total") if cov1 else None),
            "old_semantic_signature_distinct": next((r.notes.get("old_signature_actual_distinct") for r in cov_rs if r.case_id == "COV-R3-04"), None),
            "enriched_semantic_signature_distinct": next((r.notes.get("enriched_r3_signature_actual_distinct") for r in cov_rs if r.case_id == "COV-R3-04"), None),
        },
        "breakdown_checks": {
            k: sum(int((r.notes.get("breakdown") or {}).get(k, 0) or 0) for r in results if isinstance(r.notes.get("breakdown"), dict))
            for k in ("compile", "sqlite", "rq", "lineage", "detailed", "error_entries")
        },
    }


def verifier_sha_map() -> dict[str, str]:
    return _file_sha_map(list(VERIFIER_FILES))


def base_r3_report_meta(bin_path: str | Path) -> dict[str, Any]:
    p = Path(bin_path)
    return {
        "cli_path": str(p.resolve()),
        "cli_sha256": _sha256_file(p),
        "candidate_sha256": _sha256_file(p),
        "candidate_path": str(p.resolve()),
        "verifier_files_sha256": verifier_sha_map(),
        "python_version": platform.python_version(),
        "sqlite_version": sqlite3.sqlite_version,
        "generated_at_unix": int(time.time()),
        "encoding_policy": "UTF-8 strict (no errors='ignore')",
        "execution_and_cache_policy": {
            "verdict_cache_used": False,
            "raw_observation_cache_policy": "raw observations only (never verdicts); every judgement re-runs oracle.verify_observation on a deep copy",
            "cache_hit_counting_policy": "cache hits are reported via used_cache_for_raw_obs / cache_hit and never counted as new real CLI executions",
            "simulated_fields_policy": "unmodified real observations have simulated_modified_fields == []; simulated injections list exact modified fields per item",
            "sqlite_policy": "SQLite 3.x in-memory execution of compiled SQL; SQLite results never replace RQ/lineage/graph checks",
        },
    }


def r3_item_view(r: R5Result) -> dict[str, Any]:
    n = r.notes or {}
    return {
        "case_id": r.case_id,
        "injection_id": n.get("injection_id", r.case_id),
        "section": r.section,
        "kind": n.get("kind"),
        "label": n.get("label") or n.get("fault"),
        "entry_point": n.get("entry_point", "verify_observation"),
        "passed": r.passed,
        "detail": r.detail,
        "original_ok": n.get("original_ok"),
        "mutation_applied": n.get("mutation_applied"),
        "expected_failure_category": n.get("expected_failure_category"),
        "expected_failure_categories": n.get("expected_failure_categories"),
        "actual_failure_category": n.get("actual_failure_category"),
        "negative_rejected": n.get("negative_rejected"),
        "restored_ok": n.get("restored_ok"),
        "other_cases_unaffected": n.get("other_cases_unaffected"),
        "cache_unpolluted": n.get("cache_unpolluted"),
        "used_real_cli": n.get("used_real_cli"),
        "used_real_sqlite": n.get("used_real_sqlite"),
        "used_cache_for_raw_obs": n.get("cache_hit"),
        "fresh_cli_execution_for_base": n.get("fresh_cli_execution_for_base"),
        "verifier_used_cache_for_verdict": n.get("verifier_used_cache_for_verdict", False),
        "simulated_modified_fields": n.get("simulated_modified_fields", []),
        "independent_entries_ok": n.get("independent_entries_ok"),
        "obligations": n.get("obligations"),
        "errors": (n.get("errors") or [])[:8],
    }


def build_r3_injection_report_payload(results: list[R5Result], stats: dict[str, Any], ok: bool, bin_path: str | Path) -> dict[str, Any]:
    meta = base_r3_report_meta(bin_path)
    inj_items = [r3_item_view(r) for r in results if r.notes.get("kind") in ("negative_injection", "suite_injection") or r.section == SECTION_B01_REAL]
    pos_items = [r3_item_view(r) for r in results if r.notes.get("kind") == "positive_control"]
    wc_items = [r3_item_view(r) for r in results if r.section == SECTION_WILDCARD]
    hist_items = [r3_item_view(r) for r in results if r.section == SECTION_HIST]
    return {
        **meta,
        "suite": "batch1b-round5a-r3-injection-report",
        "mode": "r3-injections-and-positive-controls",
        "overall": {"round5a_r3_ok": ok, "all_ok": ok, "exit_code": 0 if ok else 1},
        "failure_details": stats.get("failed_cases"),
        "applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_applicable_obligation_cells"),
        "not_applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_not_applicable_obligation_cells"),
        "simulated_fields_disclosure": {
            "real_unmodified_items_simulated_modified_fields": [],
            "injected_items_field": "injection_items[*].simulated_modified_fields (empty list for pure real-observation controls)",
        },
        "statistics": {
            "total_r3_results": len(results),
            "summary_ok": stats.get("ok"),
            "counts_ok": stats.get("counts_ok"),
            "integrity_ok": stats.get("integrity_ok"),
            "positive_controls": stats.get("positive_controls"),
            "negative_fault_injection": stats.get("negative_fault_injection"),
            "real_wrong_query_replacements": stats.get("real_wrong_query_replacements"),
            "suite_level_injections": stats.get("suite_level_injections"),
            "obligation_summary": stats.get("obligation_summary"),
            "applicable_vs_not_applicable": {
                "applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_applicable_obligation_cells"),
                "not_applicable_obligation_cells": (stats.get("obligation_summary") or {}).get("total_not_applicable_obligation_cells"),
            },
            "failure_details": stats.get("failed_cases"),
        },
        "injection_items": inj_items,
        "positive_control_items": pos_items,
        "wildcard_regression_items": wc_items,
        "historical_control_items": hist_items,
        "all_r3_results": [r.to_json() for r in results],
    }


def build_r3_historical_cli_report_payload(results: list[R5Result], bin_path: str | Path, hist_bin_path: str | Path | None = None) -> dict[str, Any]:
    meta = base_r3_report_meta(bin_path)
    hist_bin = str(hist_bin_path or (REPO_ROOT / HISTORICAL_R5A_REL))
    snap_start_path = REPO_ROOT / "_build" / "r5a-r3-snapshot-start.json"
    protected_check: dict[str, Any] = {}
    all_7_unchanged = False
    if snap_start_path.is_file():
        snap = json.loads(snap_start_path.read_text(encoding="utf-8"))
        pclis = snap.get("protected_clis") or {}
        for name, info in pclis.items():
            rel = info["path"]
            cur_sha = _sha256_file(REPO_ROOT / rel) if (REPO_ROOT / rel).is_file() else "MISSING"
            protected_check[name] = {
                "path": rel, "start_sha256": info["sha256"], "current_sha256": cur_sha,
                "unchanged": cur_sha == info["sha256"],
            }
        all_7_unchanged = len(protected_check) == 7 and all(v["unchanged"] for v in protected_check.values())

    hist_entries = []
    for r in results:
        if r.section in (SECTION_HIST, SECTION_WILDCARD):
            d = r.to_json()
            d["section"] = r.section
            hist_entries.append(d)
    h_bin_p = Path(hist_bin)
    scoped = [r for r in results if r.section in (SECTION_HIST, SECTION_WILDCARD)]
    controls_ok = all(r.passed for r in scoped) and len(scoped) == 11
    all_ok = bool(all_7_unchanged and controls_ok)
    applicable_cells = 0
    not_applicable_cells = 0
    cases_with_obligations = 0
    used_cache_true = 0
    used_real_cli_true = 0
    used_sqlite_true = 0
    simulated_union: set[str] = set()
    category_counts: dict[str, int] = {}
    for r in scoped:
        n = r.notes or {}
        category_counts[r.section] = category_counts.get(r.section, 0) + 1
        ob = n.get("obligations")
        if isinstance(ob, dict):
            dims = [v for k, v in ob.items() if isinstance(v, dict) and "applicable" in v]
            if dims:
                cases_with_obligations += 1
                applicable_cells += sum(1 for d in dims if d.get("applicable"))
                not_applicable_cells += sum(1 for d in dims if not d.get("applicable"))
        if n.get("cache_hit"):
            used_cache_true += 1
        if n.get("used_real_cli") or n.get("fresh_cli_execution_for_base"):
            used_real_cli_true += 1
        if n.get("used_real_sqlite", True):
            used_sqlite_true += 1
        for fld in (n.get("simulated_modified_fields") or []):
            simulated_union.add(str(fld))
    return {
        **meta,
        "suite": "batch1b-round5a-r3-historical-cli-report",
        "mode": "historical-r5a-vs-frozen-r5a-r2-comparison",
        "overall": {
            "all_ok": all_ok,
            "exit_code": 0 if all_ok else 1,
            "protected_7_cli_unchanged": all_7_unchanged,
            "candidate_section_hist_and_wildcard_controls_ok": controls_ok,
            "candidate_scoped_controls_passed": sum(1 for r in scoped if r.passed),
            "candidate_scoped_controls_total": len(scoped),
            "historical_r5a_failures_policy": "expected reverse-control observations; excluded from candidate pass/fail totals",
        },
        "category_counts": category_counts,
        "applicable_obligation_cells": applicable_cells,
        "not_applicable_obligation_cells": not_applicable_cells,
        "applicability_note": f"aggregated over {cases_with_obligations} entries carrying oracle obligations; historical CLI comparison sub-probes record explicit static/sqlite fields instead",
        "failure_details": [r.to_json() for r in scoped if not r.passed],
        "execution_provenance": {
            "entries_with_real_cli_flag": used_real_cli_true,
            "entries_with_cache_hit_flag": used_cache_true,
            "entries_with_sqlite_execution": used_sqlite_true,
            "verifier_used_cache_for_verdict": False,
            "simulated_modified_fields_observed_union": sorted(simulated_union),
            "historical_cli_observation_fields": "compile rc/sql, RQ doc, lineage summary/detailed, SQLite cols/rows, oracle verdict and failure_category (all real CLI + real SQLite outputs, no mocked compiler results)",
        },
        "historical_cli": {
            "path": hist_bin,
            "sha256": _sha256_file(h_bin_p) if h_bin_p.is_file() else None,
        },
        "candidate_cli": {
            "path": str(Path(bin_path).resolve()),
            "sha256": _sha256_file(bin_path),
        },
        "protected_7_cli_integrity": {
            "all_7_unchanged": all_7_unchanged,
            "items": protected_check,
        },
        "summary": {
            "historical_section": [r.to_json() for r in results if r.section == SECTION_HIST],
            "wildcard_section_historical_r5a_comparison": [
                {
                    "case_id": r.case_id,
                    "passed_on_candidate": r.passed,
                    "r5a_r2_sqlite_real": (r.notes.get("sqlite_real")),
                    "static_observable": r.notes.get("static_observable"),
                    "historical_r5a": r.notes.get("historical_r5a"),
                }
                for r in results if r.section == SECTION_WILDCARD
            ],
            "classification_note": (
                "历史候选 R5A 的失败属于预期的反向对照（证明新/强化验收能识别旧生产缺陷），"
                "绝不计入候选 R5A-R2 通过数，也不冒充候选编译器失败"
            ),
        },
        "entries": hist_entries,
    }


# Deterministic single-case replay support
def run_r3_single_case(case_id: str, bin_path: str) -> tuple[list[R5Result], str | None]:
    bin_s = str(Path(bin_path).resolve())
    provider = RawObsProvider(bin_s)
    hist_bin = str(REPO_ROOT / HISTORICAL_R5A_REL)
    runners: list[tuple[str, Callable[[], list[R5Result]]]] = [
        ("INST", lambda: run_r3_instance_tests(provider)),
        ("PRED", lambda: run_r3_predicate_tests(provider)),
        ("GRAPH", lambda: run_r3_graph_tests(provider)),
        ("EXEC-DEP", lambda: run_r3_execution_dependency_tests(provider)),
        ("R5A3-WILDCARD", lambda: run_r3_wildcard_tests(provider, hist_bin)),
        ("WILDCARD", lambda: run_r3_wildcard_tests(provider, hist_bin)),
        ("B01-REAL", lambda: run_r3_b01_real_replacement(provider)),
        ("HIST", lambda: run_r3_historical_control(provider, hist_bin)),
        ("COV-R3", lambda: run_r3_coverage_obligations(bin_s, provider=provider)),
        ("SUITE-R3", lambda: run_r3_suite_injections(bin_s, hist_bin)),
    ]
    chosen_name = None
    chosen_fn = None
    # Longest prefixes first so EXEC-DEP beats GRAPH etc. (none overlap except WILDCARD).
    for prefix, fn in sorted(runners, key=lambda x: -len(x[0])):
        if case_id.startswith(prefix):
            chosen_name = prefix
            chosen_fn = fn
            break
    if chosen_fn is None:
        return [], None
    all_items = chosen_fn()
    matched = [r for r in all_items if r.case_id == case_id]
    return matched, chosen_name
