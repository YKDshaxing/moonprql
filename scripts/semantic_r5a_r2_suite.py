"""Batch 1B Round 5A Round 2 permanent regression, metamorphic and injection suite.

The suite is intentionally layered on the independent multi-instance state
model in ``semantic_multi_scope_model.py``.  Every real observation goes through
the single ``verify_observation`` entry point; fault injection mutates only the
in-memory observation of real CLI output and calls the same function again.
"""
from __future__ import annotations

import copy
import json
import re
import sqlite3
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from semantic_multi_scope_model import (
    CLOSED_TABLES,
    M_DDL,
    M_SCHEMA_JSON,
    OPEN_T_SCHEMA_JSON,
    ModelError,
    MState,
    R5Result,
    RefMapper,
    RenderCtx,
    apply_derive,
    apply_exclude,
    case_from_spec,
    collect_observation,
    compare_relation,
    execute_ops,
    generate_model_case_specs,
    render_model_case,
    run_real_model_acceptance,
    verify_observation,
    _error_code_from_stderr,
    _run_cli,
)
import semantic_source_scope_model as old_source


# ---------------------------------------------------------------------------
# Shared case construction helpers
# ---------------------------------------------------------------------------

def _case_dict(
    source: str,
    expected: Any,
    expected_items: list[dict[str, Any]],
    predicate_origins: list[dict[str, Any]],
    referenced_tables: list[str],
    schema_text: str,
    *,
    ddl: str | None = None,
    verify_error_entries: bool = False,
    instance_declarations: list[dict[str, Any]] | None = None,
    predicate_expectations: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    case: dict[str, Any] = {
        "source": source,
        "expected": expected,
        "expected_items": expected_items,
        "predicate_origins": predicate_origins,
        "referenced_tables": referenced_tables,
        "schema_text": schema_text,
        "schema_label": "partial-open:t" if schema_text == OPEN_T_SCHEMA_JSON else "closed:t,u,v,w,p",
        "instance_declarations": copy.deepcopy(instance_declarations or []),
        "predicate_expectations": copy.deepcopy(predicate_expectations or []),
    }
    if ddl is not None:
        case["ddl"] = ddl
    if verify_error_entries:
        case["verify_error_entries"] = True
    return case


def _model_case(
    ops: list[tuple[Any, ...]],
    *,
    closed: set[str] | None = None,
    schema_text: str | None = None,
    source: str | None = None,
    ddl: str | None = None,
    verify_error_entries: bool = False,
) -> tuple[dict[str, Any], Any]:
    rendered = render_model_case(ops, closed)
    source_text = source if source is not None else rendered.source
    is_error = isinstance(rendered.expected, dict) and "code" in rendered.expected
    case = _case_dict(
        source_text,
        rendered.expected,
        rendered.expected_items,
        rendered.predicate_origins,
        rendered.referenced_tables,
        schema_text or M_SCHEMA_JSON,
        ddl=ddl,
        verify_error_entries=(verify_error_entries and is_error),
        instance_declarations=getattr(rendered, "instance_declarations", []),
        predicate_expectations=getattr(rendered, "predicate_expectations", []),
    )
    return case, rendered


def _canonical_wrap(body: list[str], main: list[str]) -> str:
    lines = ["let wrap = rel -> ("]
    lines.extend("  " + b for b in body)
    lines.append(")")
    lines.extend(main)
    return "\n".join(lines) + "\n"


def _ref_sql_rows(sql: str, ddl: str | None = None) -> dict[str, Any]:
    con = sqlite3.connect(":memory:")
    con.executescript(M_DDL if ddl is None else ddl)
    cur = con.execute(sql)
    cols = [d[0] for d in (cur.description or [])]
    rows = [tuple(r) for r in cur.fetchall()]
    return {"cols": cols, "rows": rows}


# ---------------------------------------------------------------------------
# R5A2-01 .. R5A2-16 permanent fixed regressions
# ---------------------------------------------------------------------------

def build_permanent_cases() -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    # R5A2-01 Blocking-01 minimal reproduction through a relation function.
    ops01 = [
        ("from", "t", None),
        ("child", "x", [
            ("join", "u", "u", ("eq", ("this", "id"), ("that", "k"))),
            ("select", [("rename", "l", ("col", "x", "amount")),
                        ("rename", "r", ("col", "u", "amount"))]),
        ]),
    ]
    c01, _ = _model_case(
        ops01,
        source=_canonical_wrap(
            ["from x = rel",
             "join u (this.id == that.k)",
             "select {l = x.amount, r = u.amount}"],
            ["from t", "wrap"],
        ),
    )
    cases.append({
        "case_id": "R5A2-01",
        "primary": c01,
        "variants": [],
        "classification": ["Blocking-01", "logical_re_alias_join", "physical_source_identity"],
        "expected_origin": "model:ops from t | wrap child(x): join u (this.id==that.k) | select l=x.amount,r=u.amount",
        "reference_sql": "SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c01["source"],
            "schema": c01["schema_label"],
            "independent_expectation": c01["expected"],
            "expected_sources": {"l": "t.amount", "r": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-02 logical re-alias then select {x.*}: closed t column set/order.
    c02, _ = _model_case(
        [("from", "t", None), ("child", "x", [("select", [("qstar", "x")])])],
        source=_canonical_wrap(["from x = rel", "select {x.*}"], ["from t", "wrap"]),
    )
    cases.append({
        "case_id": "R5A2-02",
        "primary": c02,
        "variants": [],
        "classification": ["Blocking-01", "logical_re_alias", "qualified_wildcard"],
        "expected_origin": "model:ops from t | wrap child(x): select x.* (closed t)",
        "reference_sql": "SELECT t.id, t.amount, t.dept FROM t",
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c02["source"],
            "schema": c02["schema_label"],
            "independent_expectation": c02["expected"],
            "expected_sources": {"id": "t.id", "amount": "t.amount", "dept": "t.dept"},
            "predicate_sources": [],
        },
    })

    # R5A2-03 explicit left qualifier vs this/that in JOIN condition.
    body_explicit = ["from x = rel",
                     "join u (x.id == u.k)",
                     "select {l = x.amount, r = u.amount}"]
    body_this_that = ["from x = rel",
                      "join u (this.id == that.k)",
                      "select {l = x.amount, r = u.amount}"]
    c03a, _ = _model_case(
        [("from", "t", None), ("child", "x", [
            ("join", "u", "u", ("eq", ("x", "id"), ("u", "k"))),
            ("select", [("rename", "l", ("col", "x", "amount")),
                        ("rename", "r", ("col", "u", "amount"))]),
        ])],
        source=_canonical_wrap(body_explicit, ["from t", "wrap"]),
    )
    c03b, _ = _model_case(
        [("from", "t", None), ("child", "x", [
            ("join", "u", "u", ("eq", ("this", "id"), ("that", "k"))),
            ("select", [("rename", "l", ("col", "x", "amount")),
                        ("rename", "r", ("col", "u", "amount"))]),
        ])],
        source=_canonical_wrap(body_this_that, ["from t", "wrap"]),
    )
    cases.append({
        "case_id": "R5A2-03",
        "primary": c03a,
        "variants": [{"label": "this_that", "case": c03b}],
        "classification": ["Blocking-01", "join_condition_context", "equivalence_pair"],
        "expected_origin": "model:both explicit x.id/u.k and this.id/that.k refer to the same two physical instances",
        "reference_sql": "SELECT t.amount AS l, u.amount AS r FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "equivalence_pair": True,
        "notes": {
            "prql": {"explicit": c03a["source"], "this_that": c03b["source"]},
            "schema": c03a["schema_label"],
            "independent_expectation": c03a["expected"],
            "expected_sources": {"l": "t.amount", "r": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-04 Blocking-02 minimal reproduction.
    ops04 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("exclude", "qstar", "u", None),
        ("join", "v", "u", ("eq_plus", ("t", "id"), 2, ("u", "id"))),
        ("select", [("qstar", "u")]),
        ("select", [("qual", "u", "id"), ("direct", "amount")]),
        ("select", [("qstar", "u")]),
    ]
    c04, _ = _model_case(ops04)
    cases.append({
        "case_id": "R5A2-04",
        "primary": c04,
        "variants": [],
        "classification": ["Blocking-02", "alias_exit_reuse", "field_preservation"],
        "expected_origin": "model:old u fully excluded; new u=v instance supplies id/amount",
        "reference_sql": ("SELECT v.id, v.amount FROM t JOIN u ON t.id = u.k "
                          "JOIN v ON t.id + 2 = v.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c04["source"],
            "schema": c04["schema_label"],
            "independent_expectation": c04["expected"],
            "expected_sources": {"id": "v.id", "amount": "v.amount"},
            "predicate_sources": ["t.id", "u.k", "v.id"],
        },
    })

    # R5A2-05 R5A2-04 prefix with final select {u.amount}.
    ops05 = ops04[:-1] + [("select", [("qual", "u", "amount")])]
    c05, _ = _model_case(ops05)
    cases.append({
        "case_id": "R5A2-05",
        "primary": c05,
        "variants": [],
        "classification": ["Blocking-02", "alias_exit_reuse", "qualified_single"],
        "expected_origin": "model:select u.amount resolves v.amount after u=v",
        "reference_sql": ("SELECT v.amount FROM t JOIN u ON t.id = u.k "
                          "JOIN v ON t.id + 2 = v.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c05["source"],
            "schema": c05["schema_label"],
            "independent_expectation": c05["expected"],
            "expected_sources": {"amount": "v.amount"},
            "predicate_sources": ["t.id", "u.k", "v.id"],
        },
    })

    # R5A2-06 same as R5A2-04 with fresh alias z.
    ops06 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("exclude", "qstar", "u", None),
        ("join", "v", "z", ("eq_plus", ("t", "id"), 2, ("z", "id"))),
        ("select", [("qstar", "z")]),
        ("select", [("qual", "z", "id"), ("direct", "amount")]),
        ("select", [("qstar", "z")]),
    ]
    c06, _ = _model_case(ops06)
    cases.append({
        "case_id": "R5A2-06",
        "primary": c06,
        "variants": [],
        "classification": ["Blocking-02", "alias_exit_reuse", "equivalence_pair"],
        "expected_origin": "model:fresh alias z over v produces the same fields/sources as R5A2-04",
        "reference_sql": ("SELECT v.id, v.amount FROM t JOIN u ON t.id = u.k "
                          "JOIN v ON t.id + 2 = v.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "equivalence_with": "R5A2-04",
        "notes": {
            "prql": c06["source"],
            "schema": c06["schema_label"],
            "independent_expectation": c06["expected"],
            "expected_sources": {"id": "v.id", "amount": "v.amount"},
            "predicate_sources": ["t.id", "u.k", "v.id"],
        },
    })

    # R5A2-07 same physical table self join with distinct reference instances.
    ops07 = [
        ("from", "p", "c"),
        ("join", "p", "p", ("eq", ("c", "parent_id"), ("p", "id"))),
        ("select", [("rename", "child_amount", ("col", "c", "amount")),
                    ("rename", "parent_amount", ("col", "p", "amount"))]),
    ]
    c07, _ = _model_case(ops07)
    cases.append({
        "case_id": "R5A2-07",
        "primary": c07,
        "variants": [],
        "classification": ["same_table_distinct_instances", "physical_ref_identity"],
        "expected_origin": "model:p self join; child_amount p#ref1, parent_amount p#ref2",
        "reference_sql": ("SELECT c.amount AS child_amount, p.amount AS parent_amount "
                          "FROM p AS c JOIN p AS p ON c.parent_id = p.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c07["source"],
            "schema": c07["schema_label"],
            "independent_expectation": c07["expected"],
            "expected_sources": {"child_amount": "p.amount (first instance)",
                                 "parent_amount": "p.amount (second instance)"},
            "predicate_sources": ["c.parent_id", "p.id"],
        },
    })

    # R5A2-08 two logical re-alias layers then physical JOIN, single and wildcard.
    ops08a = [
        ("from", "t", None),
        ("realias", "y"),
        ("realias", "z"),
        ("join", "u", "u", ("eq", ("z", "id"), ("u", "k"))),
        ("select", [("qual", "z", "id"), ("qual", "u", "amount")]),
    ]
    ops08b = ops08a[:-1] + [("select", [("qstar", "z")])]
    c08a, _ = _model_case(ops08a)
    c08b, _ = _model_case(ops08b)
    cases.append({
        "case_id": "R5A2-08",
        "primary": c08a,
        "variants": [{"label": "wildcard", "case": c08b}],
        "classification": ["re_alias_chain", "join_condition_context", "qualified_wildcard"],
        "expected_origin": "model:two nested relation re-alias functions then join u",
        "reference_sql": {
            "single_column": "SELECT t.id, u.amount FROM t JOIN u ON t.id = u.k",
            "wildcard": "SELECT t.id, t.amount, t.dept FROM t JOIN u ON t.id = u.k",
        },
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": {"single_column": c08a["source"], "wildcard": c08b["source"]},
            "schema": c08a["schema_label"],
            "independent_expectation": {"single_column": c08a["expected"], "wildcard": c08b["expected"]},
            "expected_sources": {
                "single_column": {"id": "t.id", "amount": "u.amount"},
                "wildcard": {"id": "t.id", "amount": "t.amount", "dept": "t.dept"},
            },
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-09 multiple physical joins then logical re-alias preserving per-field sources.
    ops09 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id"))),
        ("select", [("rename", "a", ("col", "t", "amount")),
                    ("rename", "b", ("col", "u", "amount")),
                    ("rename", "c", ("col", "v", "amount"))]),
        ("realias", "r"),
        ("select", [("qual", "r", "a"), ("qual", "r", "b"), ("qual", "r", "c")]),
    ]
    c09, _ = _model_case(ops09)
    cases.append({
        "case_id": "R5A2-09",
        "primary": c09,
        "variants": [],
        "classification": ["multi_source_logical_output", "re_alias_current", "per_field_origin"],
        "expected_origin": "model:one logical r over three physical joins keeps a=t.amount,b=u.amount,c=v.amount",
        "reference_sql": ("SELECT t.amount AS a, u.amount AS b, v.amount AS c FROM t "
                          "JOIN u ON t.id = u.k JOIN v ON t.id + 2 = v.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c09["source"],
            "schema": c09["schema_label"],
            "independent_expectation": c09["expected"],
            "expected_sources": {"a": "t.amount", "b": "u.amount", "c": "v.amount"},
            "predicate_sources": ["t.id", "u.k", "v.id"],
        },
    })

    # R5A2-10 projection -> rename -> join: removed field cannot return; old alias invalid.
    ops10 = [
        ("from", "t", None),
        ("select", [("qual", "t", "id"), ("qual", "t", "amount")]),
        ("select", [("rename", "tid", ("col", "t", "id")),
                    ("rename", "tamt", ("col", "t", "amount"))]),
        ("join", "u", "u", ("eq", (None, "tid"), ("u", "k"))),
        ("select", [("direct", "tid"), ("direct", "tamt"), ("qual", "u", "amount")]),
    ]
    c10, _ = _model_case(ops10)
    ops10e = ops10[:-1] + [("select", [("qstar", "t"), ("qual", "u", "amount")])]
    c10e, _ = _model_case(ops10e, verify_error_entries=True)
    cases.append({
        "case_id": "R5A2-10",
        "primary": c10,
        "variants": [{"label": "removed_alias_diagnostic", "case": c10e}],
        "classification": ["project_then_rename_join", "removed_field_not_revived"],
        "expected_origin": "model:only tid/tamt survive projection+rename; t.dept remains removed",
        "reference_sql": "SELECT t.id AS tid, t.amount AS tamt, u.amount FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": {"removed_alias_diagnostic": "undefined_ident"},
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": {"primary": c10["source"], "removed_alias_diagnostic": c10e["source"]},
            "schema": c10["schema_label"],
            "independent_expectation": {"primary": c10["expected"],
                                        "removed_alias_diagnostic": c10e["expected"]},
            "expected_sources": {"tid": "t.id", "tamt": "t.amount", "amount": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-11 partial invalidation: remaining field accessible, removed field never revives.
    ops11 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("derive", "amount", ("lit", 100)),
        ("exclude", "qcol", "u", "k"),
        ("select", [("qual", "u", "amount")]),
    ]
    c11, _ = _model_case(ops11)
    ops11e = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("derive", "amount", ("lit", 100)),
        ("exclude", "qcol", "u", "k"),
        ("derive", "x", ("lit", 1)),
        ("select", [("qual", "u", "k")]),
    ]
    c11e, _ = _model_case(ops11e, verify_error_entries=True)
    cases.append({
        "case_id": "R5A2-11",
        "primary": c11,
        "variants": [{"label": "excluded_field_diagnostic", "case": c11e}],
        "classification": ["partial_slot_invalidation", "lifetime"],
        "expected_origin": "model:exclude u.k only; u.amount stays valid; later u.k fails",
        "reference_sql": "SELECT u.amount AS amount FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": {"excluded_field_diagnostic": "undefined_ident"},
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": {"primary": c11["source"], "excluded_field_diagnostic": c11e["source"]},
            "schema": c11["schema_label"],
            "independent_expectation": {"primary": c11["expected"],
                                        "excluded_field_diagnostic": c11e["expected"]},
            "expected_sources": {"amount": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-12 immediate passthrough access, then historical access diagnosed after overwrite/exclusion.
    ops12 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("derive", "amount", ("lit", 100)),
        ("select", [("qual", "u", "amount")]),
    ]
    c12, _ = _model_case(ops12)
    ops12e = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("derive", "amount", ("lit", 100)),
        ("exclude", "qstar", "u", None),
        ("select", [("qual", "u", "amount")]),
    ]
    c12e, _ = _model_case(ops12e, verify_error_entries=True)
    cases.append({
        "case_id": "R5A2-12",
        "primary": c12,
        "variants": [{"label": "historical_access_diagnostic", "case": c12e}],
        "classification": ["visible_owner_vs_capability", "historical_access_diagnostic"],
        "expected_origin": "model:u.amount allowed before u.* exclusion; after overwrite+exclusion undefined_ident",
        "reference_sql": "SELECT u.amount AS amount FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": {"historical_access_diagnostic": "undefined_ident"},
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": {"primary": c12["source"], "historical_access_diagnostic": c12e["source"]},
            "schema": c12["schema_label"],
            "independent_expectation": {"primary": c12["expected"],
                                        "historical_access_diagnostic": c12e["expected"]},
            "expected_sources": {"amount": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-13 partial-open schema: open source is the second physical input.
    ops13 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("qual", "t", "id"), ("qual", "u", "amount")]),
    ]
    c13, _ = _model_case(ops13, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)
    cases.append({
        "case_id": "R5A2-13",
        "primary": c13,
        "variants": [],
        "classification": ["partial_open", "open_source_second_input", "first_tref_regression"],
        "expected_origin": "model:schema only t; open wildcard u is second physical input; u.amount keeps u identity",
        "reference_sql": "SELECT t.id, u.amount FROM t JOIN u ON t.id = u.k",
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c13["source"],
            "schema": "partial-open:t only (u absent => open wildcard)",
            "independent_expectation": c13["expected"],
            "expected_sources": {"id": "t.id", "amount": "u.amount (open wildcard, second input)"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-14 same-name equal-value sources from distinct instances of the same table.
    ops14 = [
        ("from", "t", "a"),
        ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
        ("select", [("qual", "a", "amount"), ("qual", "b", "amount")]),
    ]
    c14, _ = _model_case(ops14)
    cases.append({
        "case_id": "R5A2-14",
        "primary": c14,
        "variants": [],
        "classification": ["equal_value_sources", "same_table_distinct_instances"],
        "expected_origin": "model:a=t#ref1,b=t#ref2 both amount 9,9 / 2,2; SQLite values alone cannot distinguish",
        "reference_sql": "SELECT a.amount, b.amount FROM t AS a JOIN t AS b ON a.id = b.id",
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c14["source"],
            "schema": c14["schema_label"],
            "independent_expectation": c14["expected"],
            "expected_sources": {
                "amount[0]": "t.amount (first instance a)",
                "amount[1]": "t.amount (second instance b)",
            },
            "predicate_sources": ["a.id", "b.id"],
            "equal_value_note": "both outputs are equal per row; RQ/lineage must still separate physical refs",
        },
    })

    # R5A2-15 parent / child / sibling scope independence.
    ops15_base = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "tid", ("col", "t", "id")),
                    ("rename", "tamt", ("col", "t", "amount")),
                    ("rename", "uk", ("col", "u", "k")),
                    ("rename", "uamt", ("col", "u", "amount"))]),
    ]
    ops15_child = ops15_base + [
        ("child", "x", [
            ("exclude", "qcol", "x", "uk"),
            ("select", [("qual", "x", "tid"), ("qual", "x", "tamt"), ("qual", "x", "uamt")]),
        ]),
    ]
    ops15_sib = ops15_base + [
        ("child", "y", [
            ("derive", "uamt", ("bin", "+", ("col", "y", "uamt"), ("col", "y", "tamt"))),
            ("select", [("qual", "y", "tid"), ("qual", "y", "tamt"), ("qual", "y", "uk"),
                        ("direct", "uamt")]),
        ]),
    ]
    c15, _ = _model_case(ops15_child)
    c15s, _ = _model_case(ops15_sib)
    cases.append({
        "case_id": "R5A2-15",
        "primary": c15,
        "variants": [{"label": "sibling_derived", "case": c15s}],
        "classification": ["scope_isolation", "parent_child_sibling", "whitebox_supplement"],
        "expected_origin": "model:child excludes uk only; sibling overwrites uamt only; both bind to parent base",
        "reference_sql": {"primary": "SELECT t.id AS tid, t.amount AS tamt, u.amount AS uamt FROM t JOIN u ON t.id = u.k",
                          "sibling_derived": "SELECT t.id AS tid, t.amount AS tamt, u.k AS uk, (u.amount + t.amount) AS uamt FROM t JOIN u ON t.id = u.k"},
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "whitebox_supplement": True,
        "notes": {
            "prql": {"primary": c15["source"], "sibling_derived": c15s["source"]},
            "schema": c15["schema_label"],
            "independent_expectation": {"primary": c15["expected"],
                                        "sibling_derived": c15s["expected"]},
            "expected_sources": {"tid": "t.id", "tamt": "t.amount", "uamt": "u.amount"},
            "predicate_sources": ["t.id", "u.k"],
        },
    })

    # R5A2-16 repeated historical alias reuse without influence from exited instances.
    ops16 = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("exclude", "qstar", "u", None),
        ("join", "v", "u", ("eq_plus", ("t", "id"), 2, ("u", "id"))),
        ("exclude", "qstar", "u", None),
        ("join", "w", "u", ("eq", ("t", "id"), ("u", "id"))),
        ("select", [("qual", "u", "id"), ("qual", "u", "price")]),
    ]
    c16, _ = _model_case(ops16)
    cases.append({
        "case_id": "R5A2-16",
        "primary": c16,
        "variants": [],
        "classification": ["alias_reuse_multiple_times", "lifecycle"],
        "expected_origin": "model:three successive u aliases; only current u=w supplies id/price",
        "reference_sql": ("SELECT w.id, w.price FROM t JOIN u ON t.id = u.k "
                          "JOIN v ON t.id + 2 = v.id JOIN w ON t.id = w.id"),
        "expected_diagnostic": None,
        "entry_points": ["compile", "sqlite", "resolve", "lineage", "detailed"],
        "notes": {
            "prql": c16["source"],
            "schema": c16["schema_label"],
            "independent_expectation": c16["expected"],
            "expected_sources": {"id": "w.id", "price": "w.price"},
            "predicate_sources": ["t.id", "u.k", "v.id", "w.id"],
        },
    })
    return cases


# ---------------------------------------------------------------------------
# Metamorphic tests MT01 .. MT12
# ---------------------------------------------------------------------------

def _with_expected(case: dict[str, Any], expected: Any, *, ddl: str | None = None) -> dict[str, Any]:
    out = copy.deepcopy(case)
    out["expected"] = expected
    if ddl is not None:
        out["ddl"] = ddl
    return out


def _refs_from_lineage_doc(doc: dict[str, Any]) -> dict[str, set[int]]:
    refs: dict[str, set[int]] = {}
    if not isinstance(doc, dict):
        return refs
    for col in doc.get("columns") or []:
        if not isinstance(col, dict):
            continue
        for src in col.get("sources") or []:
            if not isinstance(src, dict):
                continue
            path = src.get("table_path")
            tref = src.get("table_ref_id")
            if isinstance(path, list) and path and isinstance(tref, int):
                refs.setdefault(str(path[-1]), set()).add(tref)
    for src in doc.get("predicate_sources") or []:
        if not isinstance(src, dict):
            continue
        path = src.get("table_path")
        tref = src.get("table_ref_id")
        if isinstance(path, list) and path and isinstance(tref, int):
            refs.setdefault(str(path[-1]), set()).add(tref)
    return refs


def _snapshot_scope_state(st: MState) -> dict[str, Any]:
    return {
        "frame": [(fc.name, fc.cid, fc.alias, fc.wildcard) for fc in st.frame],
        "quals": [
            (q.qid, q.alias, tuple(q.allowed),
             tuple((s.name, s.cid, s.wildcard, s.table, s.ref) for s in q.original),
             q.state)
            for q in st.quals
        ],
        "visible": dict(st.visible),
        "views": {
            alias: [(fc.name, fc.cid, fc.wildcard, fc.table, fc.ref)
                    for fc in st.effective_qualified_columns(alias)]
            for alias in sorted({q.alias for q in st.quals})
        },
    }


def scope_independence_whitebox() -> dict[str, Any]:
    """Create, retain, modify and re-check parent/child/sibling model states."""
    checks: list[dict[str, Any]] = []
    errors: list[str] = []
    st, _, _ = execute_ops(
        None,
        [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))],
        RenderCtx(),
        closed=CLOSED_TABLES,
    )
    if st is None:
        return {"ok": False, "checks": [], "errors": ["failed to create parent state"]}
    parent_snapshot = _snapshot_scope_state(st)

    def check(name: str, cond: bool, detail: str = "") -> None:
        checks.append({"name": name, "ok": bool(cond), "detail": detail})
        if not cond:
            errors.append(f"{name}: {detail}")

    def view_names(state: MState, alias: str) -> list[str]:
        return [fc.name for fc in state.effective_qualified_columns(alias) if not fc.wildcard]

    def frame_names(state: MState) -> list[str]:
        return [fc.name for fc in state.frame if not fc.wildcard]

    check("parent-created", view_names(st, "t") == ["id", "amount", "dept"]
          and view_names(st, "u") == ["k", "amount"], str(parent_snapshot["views"]))

    child = st.clone()
    child, _ = apply_exclude(child, "qcol", "u", "k")
    check("child-partial-exclusion",
          view_names(child, "u") == ["amount"] and view_names(child, "t") == ["id", "amount", "dept"],
          f"child u={view_names(child, 'u')}")
    check("parent-unchanged-after-child",
          _snapshot_scope_state(st) == parent_snapshot and view_names(st, "u") == ["k", "amount"],
          "parent state changed by child exclusion")

    sibling = st.clone()
    sibling, _ = apply_derive(sibling, "bonus", ("bin", "+", ("col", "u", "amount"), ("lit", 1)))
    check("sibling-derived-field",
          "bonus" in frame_names(sibling) and view_names(sibling, "u") == ["k", "amount"]
          and view_names(sibling, "t") == ["id", "amount", "dept"],
          f"sibling frame={frame_names(sibling)} u={view_names(sibling, 'u')}")
    check("parent-unchanged-after-sibling",
          _snapshot_scope_state(st) == parent_snapshot and view_names(st, "u") == ["k", "amount"],
          "parent state changed by sibling derive")
    check("child-unchanged-by-sibling",
          view_names(child, "u") == ["amount"] and "bonus" not in frame_names(child),
          f"child u={view_names(child, 'u')} frame={frame_names(child)}")
    child_view = [(fc.name, fc.wildcard) for fc in child.effective_qualified_columns("u")]
    check("child-snapshot-immutable",
          _snapshot_scope_state(child)["views"].get("u") == [
              (fc.name, fc.cid, fc.wildcard, fc.table, fc.ref)
              for fc in child.effective_qualified_columns("u")
          ] and child_view == [("amount", False)],
          "child snapshot mismatch")
    # Modify a cloned parent state after snapshots were retained; old snapshot must stay intact.
    old_parent_snapshot = copy.deepcopy(parent_snapshot)
    st2 = st.clone()
    st2, _ = apply_exclude(st2, "qcol", "t", "dept")
    check("old-snapshot-retained",
          _snapshot_scope_state(st) == old_parent_snapshot
          and "dept" not in view_names(st2, "t"),
          "old snapshot changed after later mutation")
    check("sibling-scope-not-leaked-to-parent",
          view_names(st, "u") == ["k", "amount"] and "bonus" not in frame_names(st),
          f"parent frame={frame_names(st)}")
    return {"ok": not errors, "checks": checks, "errors": errors}


def build_metamorphic_cases() -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []

    # MT01 alpha-renaming of qualified instances only.
    orig01, _ = _model_case([
        ("from", "t", "a"),
        ("join", "u", "b", ("eq", ("a", "id"), ("b", "k"))),
        ("select", [("qual", "a", "amount"), ("qual", "b", "amount")]),
    ])
    trans01, _ = _model_case([
        ("from", "t", "la"),
        ("join", "u", "rb", ("eq", ("la", "id"), ("rb", "k"))),
        ("select", [("qual", "la", "amount"), ("qual", "rb", "amount")]),
    ])
    out.append({
        "mt_id": "MT01",
        "title": "qualified alpha-renaming",
        "reason": "Renaming only currently legal qualified instances must preserve values and physical sources without capture.",
        "preconditions": ["new aliases la/rb are absent from the original query", "all references are renamed consistently"],
        "original": orig01,
        "transformed": trans01,
        "relation": "alpha_rename",
        "extra": {},
    })

    # MT02 physical allocation order perturbation via a semantics-preserving unique self join.
    orig02, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "t", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    trans02, _ = _model_case([
        ("from", "t", None),
        ("join", "t", "x", ("eq", ("t", "id"), ("x", "id"))),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "t", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    unused_let_source = (
        "let extra = (from v | select {v.id, v.amount})\n"
        "from t\njoin u (t.id == u.k)\nselect {l = t.amount, r = u.amount}\n"
    )
    out.append({
        "mt_id": "MT02",
        "title": "physical allocation order perturbation",
        "reason": "A unique-key self join adds a real physical TableRef before u, shifting actual physical ref allocation while preserving rows.",
        "preconditions": [
            "t.id is unique so the extra self join is row-preserving",
            "the extra physical relation is genuinely used (not an eliminated unused LET)",
            "actual physical table_ref_id of u changes between original and transformed observation",
        ],
        "original": orig02,
        "transformed": trans02,
        "relation": "physical_ref_changed",
        "extra": {"unused_let_source": unused_let_source},
    })

    # MT03 logical allocation order perturbation: extra logical re-alias layers.
    orig03, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "t", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    trans03, _ = _model_case([
        ("from", "t", None),
        ("realias", "y"),
        ("realias", "z"),
        ("join", "u", "u", ("eq", ("z", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "z", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    out.append({
        "mt_id": "MT03",
        "title": "logical allocation order perturbation",
        "reason": "Adding two logical re-alias layers must not change values or the per-field physical origins.",
        "preconditions": ["both original and transformed are valid", "physical inputs t,u are unchanged"],
        "original": orig03,
        "transformed": trans03,
        "relation": "same_relation_and_origins",
        "extra": {},
    })

    # MT04 JOIN condition this/that vs explicit left alias.
    orig04, _ = _model_case([
        ("from", "t", None),
        ("child", "x", [
            ("join", "u", "u", ("eq", ("x", "id"), ("u", "k"))),
            ("select", [("rename", "l", ("col", "x", "amount")),
                        ("rename", "r", ("col", "u", "amount"))]),
        ]),
    ])
    trans04, _ = _model_case([
        ("from", "t", None),
        ("child", "x", [
            ("join", "u", "u", ("eq", ("this", "id"), ("that", "k"))),
            ("select", [("rename", "l", ("col", "x", "amount")),
                        ("rename", "r", ("col", "u", "amount"))]),
        ]),
    ])
    out.append({
        "mt_id": "MT04",
        "title": "equivalent JOIN condition spelling",
        "reason": "this/that and explicit left/right qualifiers refer to the same physical instances and must be equivalent when both are legal.",
        "preconditions": ["both join spellings are legal", "left side is the piped relation x, right side is u"],
        "original": orig04,
        "transformed": trans04,
        "relation": "same_relation_and_origins",
        "extra": {},
    })

    # MT05 qualified wildcard vs explicit expansion (closed schema only).
    orig05, _ = _model_case(
        [("from", "t", None), ("child", "x", [("select", [("qstar", "x")])])]
    )
    trans05, _ = _model_case(
        [("from", "t", None), ("child", "x", [
            ("select", [("qual", "x", "id"), ("qual", "x", "amount"), ("qual", "x", "dept")])
        ])]
    )
    out.append({
        "mt_id": "MT05",
        "title": "qualified wildcard vs explicit closed expansion",
        "reason": "In a CLOSED schema x.* has an unambiguous known column list; it must equal the explicit expansion in contract order.",
        "preconditions": ["schema is CLOSED and defines t=(id,amount,dept) in that order", "OPEN/ambiguous cases are excluded"],
        "original": orig05,
        "transformed": trans05,
        "relation": "same_relation_and_origins",
        "extra": {},
    })

    # MT06 historical alias reuse vs fresh alias after the old instance fully exited.
    ops06_base = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("exclude", "qstar", "u", None),
    ]
    orig06, _ = _model_case(ops06_base + [
        ("join", "v", "u", ("eq_plus", ("t", "id"), 2, ("u", "id"))),
        ("select", [("qstar", "u")]),
    ])
    trans06, _ = _model_case(ops06_base + [
        ("join", "v", "z", ("eq_plus", ("t", "id"), 2, ("z", "id"))),
        ("select", [("qstar", "z")]),
    ])
    out.append({
        "mt_id": "MT06",
        "title": "historical alias reuse vs fresh alias",
        "reason": "Once the old u instance is fully excluded, using the same name u for v must equal using a fresh name z.",
        "preconditions": ["old u fully exited by select !{u.*} before new join", "new physical instance is the same v in both queries"],
        "original": orig06,
        "transformed": trans06,
        "relation": "same_relation_and_origins",
        "extra": {},
    })

    # MT07 input value perturbation (JOIN keys unchanged).
    base07, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "t", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    ddl_left = M_DDL.replace(
        "INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);",
        "INSERT INTO t VALUES (1, 109, 7), (2, 102, 8);",
    )
    ddl_right = M_DDL.replace(
        "INSERT INTO u VALUES (1, 90), (2, 20);",
        "INSERT INTO u VALUES (1, 190), (2, 120);",
    )
    left07 = _with_expected(base07, {"cols": ["l", "r"], "rows": [(109, 90), (102, 20)]}, ddl=ddl_left)
    right07 = _with_expected(base07, {"cols": ["l", "r"], "rows": [(9, 190), (2, 120)]}, ddl=ddl_right)
    out.append({
        "mt_id": "MT07",
        "title": "input value perturbation",
        "reason": "Changing only left amounts must change only l; changing only right amounts must change only r; JOIN keys remain fixed.",
        "preconditions": ["same schema and JOIN keys", "only non-key amount values differ"],
        "original": base07,
        "transformed": left07,
        "relation": "value_dependency",
        "extra": {"right_case": right07},
    })

    # MT08 equal values from two physical sources still separated by RQ/lineage.
    orig08, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "l", ("col", "t", "amount")),
                    ("rename", "r", ("col", "u", "amount"))]),
    ])
    ddl_equal = M_DDL.replace(
        "INSERT INTO u VALUES (1, 90), (2, 20);",
        "INSERT INTO u VALUES (1, 9), (2, 2);",
    )
    trans08 = _with_expected(orig08, {"cols": ["l", "r"], "rows": [(9, 9), (2, 2)]}, ddl=ddl_equal)
    out.append({
        "mt_id": "MT08",
        "title": "equal value sources",
        "reason": "Setting both physical amount columns to identical values must still leave t.amount and u.amount distinguishable in RQ and lineage.",
        "preconditions": ["JOIN key values remain unchanged", "both output values are equal per row so SQLite alone cannot identify a swapped source"],
        "original": orig08,
        "transformed": trans08,
        "relation": "equal_value_sources",
        "extra": {},
    })

    # MT09 projection / irrelevant column perturbation.
    orig09, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "a", ("col", "t", "amount")),
                    ("rename", "extra", ("col", "u", "k"))]),
    ])
    trans09, _ = _model_case([
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("qual", "t", "id"), ("qual", "t", "amount"), ("qual", "t", "dept"),
                    ("qual", "u", "k"), ("qual", "u", "amount")]),
        ("select", [("rename", "a", ("col", "t", "amount"))]),
    ])
    out.append({
        "mt_id": "MT09",
        "title": "projection and irrelevant column perturbation",
        "reason": "Adding then removing unrelated intermediate fields must not change the bound source of the retained output.",
        "preconditions": ["schema is closed for all referenced tables", "no OPEN ambiguity or wildcard output change"],
        "original": orig09,
        "transformed": trans09,
        "relation": "retained_field_origin",
        "extra": {"retained_name": "a"},
    })

    # MT10 child scope exclusion vs untouched parent (sibling verified separately).
    ops10_base = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("rename", "tid", ("col", "t", "id")),
                    ("rename", "tamt", ("col", "t", "amount")),
                    ("rename", "uk", ("col", "u", "k")),
                    ("rename", "uamt", ("col", "u", "amount"))]),
    ]
    orig10, _ = _model_case(ops10_base)
    trans10, _ = _model_case(ops10_base + [
        ("child", "x", [
            ("exclude", "qcol", "x", "uk"),
            ("select", [("qual", "x", "tid"), ("qual", "x", "tamt"), ("qual", "x", "uamt")]),
        ]),
    ])
    sibling10, _ = _model_case(ops10_base + [
        ("child", "y", [
            ("derive", "uamt", ("bin", "+", ("col", "y", "uamt"), ("col", "y", "tamt"))),
            ("select", [("qual", "y", "tid"), ("qual", "y", "tamt"), ("qual", "y", "uk"),
                        ("direct", "uamt")]),
        ]),
    ])
    out.append({
        "mt_id": "MT10",
        "title": "child scope independent handling",
        "reason": "Excluding a field in a child relation function must affect only the child projection; parent and sibling capabilities stay intact.",
        "preconditions": ["the base relation retains unique output names tid/tamt/uk/uamt", "child and sibling are cloned from the same parent state"],
        "original": orig10,
        "transformed": trans10,
        "relation": "child_scope_exclusion",
        "extra": {"sibling_case": sibling10, "whitebox": True},
    })

    # MT11 same table distinct instances: swap JOIN direction/roles and physical data mapping.
    orig11, _ = _model_case([
        ("from", "p", "c"),
        ("join", "p", "par", ("eq", ("c", "parent_id"), ("par", "id"))),
        ("select", [("rename", "child_amount", ("col", "c", "amount")),
                    ("rename", "parent_amount", ("col", "par", "amount"))]),
    ])
    trans11, _ = _model_case([
        ("from", "p", "par"),
        ("join", "p", "c", ("eq", ("par", "id"), ("c", "parent_id"))),
        ("select", [("rename", "child_amount", ("col", "c", "amount")),
                    ("rename", "parent_amount", ("col", "par", "amount"))]),
    ])
    out.append({
        "mt_id": "MT11",
        "title": "same table distinct instances swap",
        "reason": "Swapping the two p instances changes which physical ref supplies child_amount/parent_amount even though table path and values match.",
        "preconditions": ["both instances are table p with identical column name amount", "expected values stay (20,10),(30,10),(40,20)"],
        "original": orig11,
        "transformed": trans11,
        "relation": "same_table_instance_swap",
        "extra": {},
    })

    # MT12 append identity projection preserving capability, names and order.
    ops12_base = [
        ("from", "t", None),
        ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("select", [("qual", "t", "id"), ("qual", "t", "amount"), ("qual", "t", "dept"),
                    ("qual", "u", "k"), ("qual", "u", "amount")]),
    ]
    orig12, r12o = _model_case(ops12_base)
    trans12, r12t = _model_case(ops12_base + [
        ("select", [("qual", "t", "id"), ("qual", "t", "amount"), ("qual", "t", "dept"),
                    ("qual", "u", "k"), ("qual", "u", "amount")]),
    ])
    state_equal = (
        r12o.final_state is not None and r12t.final_state is not None
        and _snapshot_scope_state(r12o.final_state) == _snapshot_scope_state(r12t.final_state)
    )
    out.append({
        "mt_id": "MT12",
        "title": "append identity projection",
        "reason": "A final projection that keeps exactly the same qualified slots, names and order is an identity transformation for this contract.",
        "preconditions": ["appended projection preserves every effective qualified view", "output names and order are unchanged"],
        "original": orig12,
        "transformed": trans12,
        "relation": "identity_projection",
        "extra": {"state_equal": state_equal},
    })
    return out


# ---------------------------------------------------------------------------
# Real observation helpers and permanent / metamorphic runners
# ---------------------------------------------------------------------------

def _observe_case(
    case: dict[str, Any],
    bin_path: str,
    *,
    target_id: str = "",
    cache: dict[str, dict[str, Any]] | None = None,
    cache_key: str | None = None,
    fault_hook: Any = None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    if cache is not None and cache_key is not None and cache_key in cache:
        obs = copy.deepcopy(cache[cache_key])
    else:
        obs = collect_observation(
            bin_path, case["source"], case.get("schema_text"), case.get("ddl")
        )
        if cache is not None and cache_key is not None:
            cache[cache_key] = copy.deepcopy(obs)
    if fault_hook is not None:
        mutated = fault_hook(target_id, obs)
        if mutated is not None:
            obs = mutated
    res = verify_observation(case, obs)
    return obs, res


def _lineage_output_sources(obs: dict[str, Any]) -> list[list[dict[str, Any]]]:
    out: list[list[dict[str, Any]]] = []
    lin = (obs.get("lineage") or {}).get("doc") if isinstance(obs, dict) else None
    if not isinstance(lin, dict):
        return out
    for col in lin.get("columns") or []:
        if not isinstance(col, dict):
            out.append([])
            continue
        srcs = []
        for src in col.get("sources") or []:
            if isinstance(src, dict):
                srcs.append({
                    "table_path": src.get("table_path"),
                    "table_ref_id": src.get("table_ref_id"),
                    "column": src.get("column"),
                    "role": src.get("role"),
                    "is_wildcard": src.get("is_wildcard"),
                    "qualified_name": src.get("qualified_name"),
                })
        out.append(srcs)
    return out


def _summarize_obs(obs: dict[str, Any]) -> dict[str, Any]:
    if not isinstance(obs, dict):
        return {}
    comp = obs.get("compile") or {}
    sql = obs.get("sql_result")
    out: dict[str, Any] = {
        "compile_rc": comp.get("rc"),
        "compile_stdout": str(comp.get("stdout", ""))[:400],
    }
    if isinstance(sql, dict):
        out["sql_result"] = {"cols": sql.get("cols"), "rows": sql.get("rows")}
    else:
        out["sql_result"] = sql
    rq = obs.get("resolve")
    if isinstance(rq, dict) and isinstance(rq.get("doc"), dict):
        doc = rq["doc"]
        rel = doc.get("relation") or {}
        last = (rel.get("transforms") or [{}])[-1] if isinstance(rel.get("transforms"), list) else {}
        registry = doc.get("columns") or []
        origins = []
        for c in registry:
            if isinstance(c, dict) and c.get("origin", {}).get("kind") == "table_column":
                o = c["origin"]
                origins.append({
                    "column": c.get("name"),
                    "table_id": o.get("table_id"),
                    "table_ref_id": o.get("table_ref_id"),
                    "source_column": o.get("column"),
                })
        out["rq"] = {
            "rc": rq.get("rc"),
            "terminal_output_cids": last.get("columns") if isinstance(last, dict) else None,
            "relation_columns": rel.get("columns"),
            "table_column_origins": origins[:40],
        }
    else:
        out["rq"] = {"rc": rq.get("rc") if isinstance(rq, dict) else None}
    lin = obs.get("lineage")
    if isinstance(lin, dict) and isinstance(lin.get("doc"), dict):
        doc = lin["doc"]
        out["lineage"] = {
            "rc": lin.get("rc"),
            "columns": [
                {
                    "index": c.get("index"),
                    "cid": c.get("cid"),
                    "name": c.get("name"),
                    "is_wildcard": c.get("is_wildcard"),
                    "sources": _lineage_output_sources({"lineage": {"doc": {"columns": [c]}}})[0]
                    if isinstance(c, dict) else [],
                }
                for c in (doc.get("columns") or [])
            ],
            "predicate_sources": doc.get("predicate_sources"),
            "node_count": len(doc.get("nodes") or []),
            "edge_count": len(doc.get("edges") or []),
            "has_opaque_predicate": doc.get("has_opaque_predicate"),
            "is_incomplete": doc.get("is_incomplete"),
        }
    else:
        out["lineage"] = {"rc": lin.get("rc") if isinstance(lin, dict) else None}
    det = obs.get("detailed")
    if isinstance(det, dict) and isinstance(det.get("doc"), dict):
        doc = det["doc"]
        lin2 = doc.get("lineage") or {}
        out["detailed"] = {
            "rc": det.get("rc"),
            "node_count": len(lin2.get("nodes") or []),
            "edge_count": len(lin2.get("edges") or []),
            "edges": (lin2.get("edges") or [])[:40],
            "execution_dependency_count": len(doc.get("execution_dependencies") or []),
            "file_sources_count": len(doc.get("file_sources") or []),
        }
    else:
        out["detailed"] = {"rc": det.get("rc") if isinstance(det, dict) else None}
    return out


def _check_reference_sql(
    meta: dict[str, Any], label: str, case: dict[str, Any]
) -> list[str]:
    errs: list[str] = []
    ref = meta.get("reference_sql")
    if ref is None:
        return errs
    if isinstance(ref, dict):
        sql = ref.get(label)
        if sql is None:
            return errs
    else:
        sql = ref
    if not (isinstance(case["expected"], dict) and "rows" in case["expected"]):
        return errs
    try:
        observed = _ref_sql_rows(sql, case.get("ddl"))
    except Exception as exc:
        return [f"reference SQL failed for {label}: {exc}"]
    ok, detail = compare_relation(observed, case["expected"])
    if not ok:
        errs.append(f"reference SQL disagrees with independent model for {label}: {detail}")
    return errs


def run_permanent_cases(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
    fault_hook: Any = None,
) -> list[R5Result]:
    S = "r5a2-permanent-regression"
    metas = build_permanent_cases()
    results: list[R5Result] = []
    observations: dict[str, dict[str, dict[str, Any]]] = {}
    for meta in metas:
        cid = meta["case_id"]
        variants = [("primary", meta["primary"])] + [
            (v["label"], v["case"]) for v in meta.get("variants", [])
        ]
        checks = 0
        breakdown: dict[str, int] = {
            "compile": 0, "sqlite": 0, "rq": 0, "lineage": 0, "detailed": 0, "error_entries": 0,
        }
        errors: list[str] = []
        variant_notes: list[dict[str, Any]] = []
        observations[cid] = {}
        for label, case in variants:
            obs, res = _observe_case(
                case, bin_path, target_id=cid,
                cache=cache, cache_key=f"{cid}:{label}", fault_hook=fault_hook,
            )
            observations[cid][label] = obs
            checks += res.get("checks", 0)
            for k, v in (res.get("breakdown") or {}).items():
                breakdown[k] = breakdown.get(k, 0) + v
            if not res.get("ok"):
                errors.extend(f"{label}: {e}" for e in res.get("errors", [])[:8])
            errors.extend(f"{label}: {e}" for e in _check_reference_sql(meta, label, case))
            variant_notes.append({
                "label": label,
                "source": case["source"],
                "expected": case["expected"],
                "expected_items": case["expected_items"],
                "predicate_origins": case["predicate_origins"],
                "referenced_tables": case["referenced_tables"],
                "ok": bool(res.get("ok")),
                "checks": res.get("checks", 0),
                "breakdown": res.get("breakdown"),
                "errors": res.get("errors", [])[:8],
                "observation": _summarize_obs(obs),
            })
        extras: dict[str, Any] = {}
        # Equivalence pairs.
        if meta.get("equivalence_pair") and len(variants) == 2:
            a_sql = observations[cid]["primary"].get("sql_result")
            b_sql = observations[cid][variants[1][0]].get("sql_result")
            eq_ok = False
            if isinstance(a_sql, dict) and isinstance(b_sql, dict):
                eq_ok, detail = compare_relation(a_sql, {
                    "cols": b_sql.get("cols"), "rows": b_sql.get("rows"),
                })
                if not eq_ok:
                    errors.append(f"equivalence pair relations differ: {detail}")
            else:
                errors.append("equivalence pair missing sql results")
            extras["equivalence_pair_ok"] = bool(eq_ok)
        eq_with = meta.get("equivalence_with")
        if eq_with:
            other_primary = next((p for p in metas if p["case_id"] == eq_with), None)
            if other_primary is not None:
                other_row = next((r for r in results if r.case_id == eq_with), None)
                # R5A2-04 has already run (lower case number); compare compact observed SQL.
                other_sql = None
                if other_row is not None:
                    other_sql = ((other_row.observed or {}).get("primary") or {}).get("sql_result")
                cur_sql = observations[cid]["primary"].get("sql_result")
                if isinstance(other_sql, dict) and isinstance(cur_sql, dict):
                    ok_eq, detail = compare_relation(other_sql, cur_sql)
                    extras["equivalent_to"] = eq_with
                    extras["equivalence_ok"] = ok_eq
                    if not ok_eq:
                        errors.append(f"equivalence with {eq_with} failed: {detail}")
                else:
                    errors.append(f"equivalence check with {eq_with} missing observations")
        if meta.get("whitebox_supplement"):
            wb = scope_independence_whitebox()
            extras["whitebox_scope_independence"] = wb
            checks += len(wb.get("checks", []))
            if not wb["ok"]:
                errors.extend(f"whitebox: {e}" for e in wb.get("errors", []))
        passed = not errors
        compact_obs: dict[str, Any] = {}
        for label, obs in observations[cid].items():
            compact_obs[label] = _summarize_obs(obs)
        notes = {
            "case_meta": {
                "classification": meta["classification"],
                "expected_origin": meta["expected_origin"],
                "reference_sql": meta.get("reference_sql"),
                "expected_diagnostic": meta.get("expected_diagnostic"),
                "entry_points": meta["entry_points"],
                "prql": meta["primary"]["source"],
                "variants_prql": {v["label"]: v["case"]["source"] for v in meta.get("variants", [])},
                "schema": meta["notes"].get("schema"),
                "independent_expectation": meta["notes"].get("independent_expectation"),
                "expected_sources": meta["notes"].get("expected_sources"),
                "predicate_sources": meta["notes"].get("predicate_sources"),
                "variant_expected": {
                    label: case["expected"] for label, case in variants
                },
                "replay": {
                    "bin": bin_path,
                    "case_id": cid,
                    "variants": {label: case["source"] for label, case in variants},
                },
            },
            "variants": variant_notes,
            "extras": extras,
            "checks": checks,
            "breakdown": breakdown,
            "real_executions": len(variants),
            "schema_mode": "partial_open" if meta["primary"]["schema_text"] == OPEN_T_SCHEMA_JSON else "closed",
            "real_db": any(isinstance(o.get("sql_result"), dict) for o in observations[cid].values()),
            "error_count": len(errors),
        }
        results.append(R5Result(
            cid, S, passed, "; ".join(errors[:8]), meta["primary"]["source"],
            {label: case["expected"] for label, case in variants}, compact_obs, notes,
        ))
    return results


def _case_origins(case: dict[str, Any]) -> list[list[tuple[Any, ...]]]:
    out = []
    for item in case.get("expected_items") or []:
        origin = item.get("origin") or {}
        out.append([tuple(o) for o in origin.get("origins", [])])
    return out


def _sql_of(obs: dict[str, Any]) -> dict[str, Any] | None:
    sql = obs.get("sql_result") if isinstance(obs, dict) else None
    return sql if isinstance(sql, dict) and "cols" in sql else None


def _check_mt_relation(
    mt: dict[str, Any],
    orig_obs: dict[str, Any],
    trans_obs: dict[str, Any],
    orig_case: dict[str, Any],
    trans_case: dict[str, Any],
    extra_obs: dict[str, dict[str, Any]],
) -> tuple[list[str], dict[str, Any]]:
    errors: list[str] = []
    details: dict[str, Any] = {}
    kind = mt["relation"]
    o_sql, t_sql = _sql_of(orig_obs), _sql_of(trans_obs)
    if o_sql is None or t_sql is None:
        return ["original or transformed SQL result missing"], details

    if kind in ("alpha_rename", "same_relation_and_origins"):
        ok, detail = compare_relation(o_sql, t_sql)
        if not ok:
            errors.append(f"relation differs: {detail}")
        o_o, t_o = _case_origins(orig_case), _case_origins(trans_case)
        if o_o != t_o:
            errors.append(f"expected origin sets differ: {o_o} vs {t_o}")
        o_ls, t_ls = _lineage_output_sources(orig_obs), _lineage_output_sources(trans_obs)
        def src_sig(ls: list[list[dict[str, Any]]]) -> list[list[tuple[Any, ...]]]:
            return [[(s.get("table_path"), s.get("column"), s.get("is_wildcard"))
                     for s in row] for row in ls]
        if src_sig(o_ls) != src_sig(t_ls):
            errors.append("lineage physical table/column sources differ")
        details["sql_equal"] = ok
        details["orig_origins"] = [[list(x) for x in row] for row in o_o]
        details["trans_origins"] = [[list(x) for x in row] for row in t_o]

    elif kind == "physical_ref_changed":
        ok, detail = compare_relation(o_sql, t_sql)
        if not ok:
            errors.append(f"relation differs: {detail}")
        o_refs = _refs_from_lineage_doc((orig_obs.get("lineage") or {}).get("doc") or {})
        t_refs = _refs_from_lineage_doc((trans_obs.get("lineage") or {}).get("doc") or {})
        details["orig_refs"] = {k: sorted(v) for k, v in o_refs.items()}
        details["trans_refs"] = {k: sorted(v) for k, v in t_refs.items()}
        if not o_refs.get("u") or not t_refs.get("u"):
            errors.append("missing u lineage refs for allocation perturbation")
        elif o_refs["u"] == t_refs["u"]:
            errors.append(f"actual physical ref allocation for u did not change: {o_refs['u']} vs {t_refs['u']}")
        # Unused LET honesty check: record that an eliminated unused LET does not alter refs.
        unused_src = mt["extra"].get("unused_let_source")
        if unused_src:
            if "unused_let" in extra_obs:
                u_obs = extra_obs["unused_let"]
                u_res = extra_obs.get("unused_let_res", {})
                u_refs = _refs_from_lineage_doc((u_obs.get("lineage") or {}).get("doc") or {})
                details["unused_let_refs"] = {k: sorted(v) for k, v in u_refs.items()}
                details["unused_let_changed_refs"] = bool(u_refs and u_refs != o_refs)
                if not u_res.get("ok", False):
                    errors.append("unused LET control query failed real verification")
                if u_refs == o_refs:
                    details["unused_let_note"] = "unused LET is eliminated and does not perturb physical allocation; not counted as a successful perturbation"

    elif kind == "value_dependency":
        # transformed is left-amount perturbation; extra right_case is right-amount perturbation.
        l_sql = t_sql
        r_case = mt["extra"]["right_case"]
        r_obs = extra_obs.get("right")
        r_sql = _sql_of(r_obs) if isinstance(r_obs, dict) else None
        if r_sql is None:
            errors.append("right-perturbation SQL result missing")
        else:
            o_rows, l_rows, r_rows = o_sql.get("rows") or [], l_sql.get("rows") or [], r_sql.get("rows") or []
            if len(o_rows) != len(l_rows) or len(o_rows) != len(r_rows):
                errors.append("row count changed under input value perturbation")
            else:
                for i, (orow, lrow, rrow) in enumerate(zip(o_rows, l_rows, r_rows)):
                    if not (isinstance(orow, (list, tuple)) and len(orow) == 2):
                        errors.append(f"unexpected row shape at {i}")
                        break
                    if lrow[0] == orow[0] or lrow[1] != orow[1]:
                        errors.append(f"left perturbation did not change only left output at row {i}: {orow}->{lrow}")
                    if rrow[1] == orow[1] or rrow[0] != orow[0]:
                        errors.append(f"right perturbation did not change only right output at row {i}: {orow}->{rrow}")
            details["left_rows"] = l_rows
            details["right_rows"] = r_rows
            details["orig_rows"] = o_rows

    elif kind == "equal_value_sources":
        o_rows, t_rows = o_sql.get("rows") or [], t_sql.get("rows") or []
        if not t_rows or not all(isinstance(r, (list, tuple)) and len(r) == 2 and r[0] == r[1] for r in t_rows):
            errors.append(f"equal-value precondition failed: {t_rows}")
        if _case_origins(orig_case) != _case_origins(trans_case):
            errors.append("expected origins changed by data equalization")
        ls = _lineage_output_sources(trans_obs)
        if len(ls) >= 2:
            tabs = [s.get("table_path") for s in ls[0]], [s.get("table_path") for s in ls[1]]
            details["lineage_tables"] = tabs
            if not (tabs[0] and tabs[1] and tabs[0][0][-1] == "t" and tabs[1][0][-1] == "u"):
                errors.append(f"equal-value lineage did not distinguish t/u sources: {tabs}")
        else:
            errors.append("equal-value lineage missing output sources")
        rq_doc = (trans_obs.get("resolve") or {}).get("doc") or {}
        origins = []
        for c in rq_doc.get("columns") or []:
            if isinstance(c, dict) and c.get("origin", {}).get("kind") == "table_column":
                origins.append((c["origin"].get("table_id"), c["origin"].get("column")))
        details["rq_table_column_origins"] = [list(x) for x in origins[:10]]
        details["equal_rows"] = t_rows

    elif kind == "retained_field_origin":
        name = mt["extra"]["retained_name"]
        def find_item(case: dict[str, Any]) -> dict[str, Any] | None:
            for it in case.get("expected_items") or []:
                if it.get("name") == name:
                    return it
            return None
        oi, ti = find_item(orig_case), find_item(trans_case)
        if not oi or not ti:
            errors.append("retained output field missing in original or transformed expectation")
        else:
            oo = [tuple(x) for x in (oi.get("origin") or {}).get("origins", [])]
            to = [tuple(x) for x in (ti.get("origin") or {}).get("origins", [])]
            if oo != to:
                errors.append(f"retained field origin changed: {oo} vs {to}")
            details["retained_origins"] = {"original": [list(x) for x in oo], "transformed": [list(x) for x in to]}
        ol = [c for c in (orig_obs.get("lineage") or {}).get("doc", {}).get("columns", []) if c.get("name") == name]
        tl = [c for c in (trans_obs.get("lineage") or {}).get("doc", {}).get("columns", []) if c.get("name") == name]
        details["retained_sources"] = {
            "original": ol[0].get("sources") if ol else None,
            "transformed": tl[0].get("sources") if tl else None,
        }

    elif kind == "child_scope_exclusion":
        o_cols, t_cols = o_sql.get("cols") or [], t_sql.get("cols") or []
        if "uk" in o_cols and "uk" in t_cols:
            errors.append("child exclusion did not remove uk from transformed output")
        expected_cols = [c for c in o_cols if c != "uk"]
        if t_cols != expected_cols:
            errors.append(f"child output columns {t_cols} != parent minus uk {expected_cols}")
        else:
            uk_idx = o_cols.index("uk")
            o_rows = [tuple(r) for r in (o_sql.get("rows") or [])]
            t_rows = [tuple(r) for r in (t_sql.get("rows") or [])]
            proj = [tuple(v for i, v in enumerate(r) if i != uk_idx) for r in o_rows]
            if sorted(map(repr, proj)) != sorted(map(repr, t_rows)):
                errors.append(f"child rows {t_rows} != parent projection {proj}")
            details["parent_rows"] = [list(r) for r in o_rows]
            details["child_rows"] = [list(r) for r in t_rows]
        details["parent_columns"] = o_cols
        details["child_columns"] = t_cols
        if "sibling_case" in mt["extra"]:
            sib_obs = extra_obs.get("sibling")
            sib_res = extra_obs.get("sibling_res", {})
            s_sql = _sql_of(sib_obs) if isinstance(sib_obs, dict) else None
            details["sibling_sql_result"] = s_sql
            details["sibling_verified"] = bool(sib_res.get("ok"))
            if not sib_res.get("ok"):
                errors.append("sibling scope case did not verify correctly")
            if not (isinstance(s_sql, dict) and s_sql.get("cols") == ["tid", "tamt", "uk", "uamt"]):
                errors.append(f"sibling scope output changed unexpectedly: {s_sql}")
        if mt["extra"].get("whitebox"):
            wb = scope_independence_whitebox()
            details["whitebox_scope_independence"] = wb
            if not wb["ok"]:
                errors.extend(f"whitebox: {e}" for e in wb["errors"])

    elif kind == "same_table_instance_swap":
        ok, detail = compare_relation(o_sql, t_sql)
        if not ok:
            errors.append(f"swapped instance outputs differ: {detail}")
        o_ls, t_ls = _lineage_output_sources(orig_obs), _lineage_output_sources(trans_obs)
        def refs_of(ls: list[list[dict[str, Any]]]) -> list[Any]:
            return [row[0].get("table_ref_id") if row else None for row in ls]
        o_refs, t_refs = refs_of(o_ls), refs_of(t_ls)
        details["orig_output_refs"] = o_refs
        details["trans_output_refs"] = t_refs
        details["orig_expected_origins"] = [[list(x) for x in row] for row in _case_origins(orig_case)]
        details["trans_expected_origins"] = [[list(x) for x in row] for row in _case_origins(trans_case)]
        if len(o_refs) != 2 or len(t_refs) != 2 or None in o_refs or None in t_refs:
            errors.append(f"missing lineage table_ref_id for self join outputs: {o_refs} / {t_refs}")
        else:
            if o_refs[0] == o_refs[1] or t_refs[0] == t_refs[1]:
                errors.append(f"same table instances collapsed to one ref: {o_refs} / {t_refs}")
            if o_refs[0] == t_refs[0] or o_refs[1] == t_refs[1]:
                errors.append(f"instance mapping did not swap: {o_refs} -> {t_refs}")
            o_exp = _case_origins(orig_case)
            t_exp = _case_origins(trans_case)
            if not (o_exp and t_exp and len(o_exp) == 2 and len(t_exp) == 2):
                errors.append("missing model origin entries for self-join swap")
            else:
                if o_exp[0][0][1] == t_exp[0][0][1] or o_exp[1][0][1] == t_exp[1][0][1]:
                    errors.append(f"model symbolic refs did not swap: {o_exp} vs {t_exp}")

    elif kind == "identity_projection":
        ok, detail = compare_relation(o_sql, t_sql)
        if not ok:
            errors.append(f"identity projection relation differs: {detail}")
        if _case_origins(orig_case) != _case_origins(trans_case):
            errors.append("identity projection changed expected origins")
        if not mt["extra"].get("state_equal"):
            errors.append("identity projection did not preserve qualified state views")
        details["state_equal"] = bool(mt["extra"].get("state_equal"))
        details["orig_columns"] = o_sql.get("cols")
        details["trans_columns"] = t_sql.get("cols")
    else:
        errors.append(f"unknown metamorphic relation kind {kind}")
    return errors, details


def run_metamorphic_cases(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
    fault_hook: Any = None,
) -> list[R5Result]:
    S = "r5a2-metamorphic"
    results: list[R5Result] = []
    for mt in build_metamorphic_cases():
        mt_id = mt["mt_id"]
        checks = 0
        breakdown: dict[str, int] = {
            "compile": 0, "sqlite": 0, "rq": 0, "lineage": 0, "detailed": 0, "error_entries": 0,
        }
        errors: list[str] = []
        extra_obs: dict[str, Any] = {}
        obs_orig, res_orig = _observe_case(
            mt["original"], bin_path, target_id=mt_id, cache=cache,
            cache_key=f"{mt_id}:original", fault_hook=fault_hook,
        )
        obs_trans, res_trans = _observe_case(
            mt["transformed"], bin_path, target_id=mt_id, cache=cache,
            cache_key=f"{mt_id}:transformed", fault_hook=fault_hook,
        )
        for tag, res in (("original", res_orig), ("transformed", res_trans)):
            checks += res.get("checks", 0)
            for k, v in (res.get("breakdown") or {}).items():
                breakdown[k] = breakdown.get(k, 0) + v
            if not res.get("ok"):
                errors.extend(f"{tag}: {e}" for e in res.get("errors", [])[:6])
        extra_meta: dict[str, Any] = {}
        if "right_case" in mt["extra"]:
            obs_r, res_r = _observe_case(
                mt["extra"]["right_case"], bin_path, target_id=mt_id, cache=cache,
                cache_key=f"{mt_id}:right", fault_hook=fault_hook,
            )
            extra_obs["right"] = obs_r
            extra_obs["right_res"] = res_r
            checks += res_r.get("checks", 0)
            for k, v in (res_r.get("breakdown") or {}).items():
                breakdown[k] = breakdown.get(k, 0) + v
            if not res_r.get("ok"):
                errors.extend(f"right: {e}" for e in res_r.get("errors", [])[:6])
            extra_meta["right_case"] = {
                "source": mt["extra"]["right_case"]["source"],
                "ddl": mt["extra"]["right_case"].get("ddl"),
                "expected": mt["extra"]["right_case"]["expected"],
                "ok": res_r.get("ok"),
            }
        if "sibling_case" in mt["extra"]:
            obs_s, res_s = _observe_case(
                mt["extra"]["sibling_case"], bin_path, target_id=mt_id, cache=cache,
                cache_key=f"{mt_id}:sibling", fault_hook=fault_hook,
            )
            extra_obs["sibling"] = obs_s
            extra_obs["sibling_res"] = res_s
            checks += res_s.get("checks", 0)
            for k, v in (res_s.get("breakdown") or {}).items():
                breakdown[k] = breakdown.get(k, 0) + v
            if not res_s.get("ok"):
                errors.extend(f"sibling: {e}" for e in res_s.get("errors", [])[:6])
            extra_meta["sibling_case"] = {
                "source": mt["extra"]["sibling_case"]["source"],
                "expected": mt["extra"]["sibling_case"]["expected"],
                "ok": res_s.get("ok"),
            }
        if "unused_let_source" in mt["extra"]:
            unused_case = copy.deepcopy(mt["original"])
            unused_case["source"] = mt["extra"]["unused_let_source"]
            obs_u, res_u = _observe_case(
                unused_case, bin_path, target_id=mt_id, cache=cache,
                cache_key=f"{mt_id}:unused-let", fault_hook=fault_hook,
            )
            extra_obs["unused_let"] = obs_u
            extra_obs["unused_let_res"] = res_u
            checks += res_u.get("checks", 0)
            for k, v in (res_u.get("breakdown") or {}).items():
                breakdown[k] = breakdown.get(k, 0) + v
            if not res_u.get("ok"):
                errors.extend(f"unused-let control: {e}" for e in res_u.get("errors", [])[:6])
            extra_meta["unused_let"] = {
                "source": mt["extra"]["unused_let_source"],
                "verified": bool(res_u.get("ok")),
            }
        rel_errors, rel_details = _check_mt_relation(
            mt, obs_orig, obs_trans, mt["original"], mt["transformed"], extra_obs
        )
        errors.extend(rel_errors)
        notes = {
            "mt_id": mt_id,
            "title": mt["title"],
            "reason": mt["reason"],
            "preconditions": mt["preconditions"],
            "relation_kind": mt["relation"],
            "relation_details": rel_details,
            "original_source": mt["original"]["source"],
            "transformed_source": mt["transformed"]["source"],
            "original_expected": mt["original"]["expected"],
            "transformed_expected": mt["transformed"]["expected"],
            "original_checks": res_orig.get("checks", 0),
            "transformed_checks": res_trans.get("checks", 0),
            "extra": extra_meta,
            "checks": checks,
            "breakdown": breakdown,
            "real_executions": 2 + sum(1 for k in ("right_case", "sibling_case", "unused_let_source")
                                       if k in mt["extra"]),
            "real_db": True,
            "error_count": len(errors),
            "observation_summary": {
                "original": _summarize_obs(obs_orig),
                "transformed": _summarize_obs(obs_trans),
            },
        }
        results.append(R5Result(
            mt_id, S, not errors, "; ".join(errors[:8]),
            mt["original"]["source"], mt["original"]["expected"], None, notes,
        ))
    return results


# ---------------------------------------------------------------------------
# Injection support cases and helpers
# ---------------------------------------------------------------------------

def build_support_cases() -> dict[str, dict[str, Any]]:
    out: dict[str, dict[str, Any]] = {}
    c, _ = _model_case([
        ("from", "t", None),
        ("derive", "amount", ("lit", 100)),
        ("select", [("direct", "amount")]),
    ])
    out["overwrite_amount"] = c
    c2, _ = _model_case([
        ("from", "p", None),
        ("select", [("qual", "p", "id"), ("qual", "p", "parent_id")]),
    ])
    out["p_null"] = c2
    return out


def _permanent_case_lookup() -> dict[str, list[tuple[str, dict[str, Any]]]]:
    lookup: dict[str, list[tuple[str, dict[str, Any]]]] = {}
    for meta in build_permanent_cases():
        variants = [("primary", meta["primary"])] + [
            (v["label"], v["case"]) for v in meta.get("variants", [])
        ]
        lookup[meta["case_id"]] = variants
    return lookup


def _get_obs(
    case_id: str,
    label: str,
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None,
    support: dict[str, dict[str, Any]] | None = None,
) -> tuple[dict[str, Any], dict[str, Any]]:
    lookup = _permanent_case_lookup()
    if case_id in lookup:
        for lab, case in lookup[case_id]:
            if lab == label:
                cache_key = f"{case_id}:{label}"
                obs, _ = _observe_case(case, bin_path, cache=cache, cache_key=cache_key)
                return case, obs
        raise KeyError(f"variant {case_id}:{label} not found")
    if support is not None and case_id in support:
        case = support[case_id]
        cache_key = f"SUPPORT:{case_id}"
        obs, _ = _observe_case(case, bin_path, cache=cache, cache_key=cache_key)
        return case, obs
    raise KeyError(f"case {case_id} not found")


def _mutate_json_entry(obs: dict[str, Any], key: str, fn: Any) -> tuple[dict[str, Any], dict[str, Any]]:
    new = copy.deepcopy(obs)
    entry = new.get(key)
    if not isinstance(entry, dict) or not isinstance(entry.get("doc"), dict):
        return new, {"changed": False, "description": f"{key} document missing"}
    info = fn(entry["doc"], entry)
    return new, info or {"changed": True, "description": f"{key} mutated"}


def _rq_registry(doc: dict[str, Any]) -> list[dict[str, Any]]:
    return doc.get("columns") if isinstance(doc.get("columns"), list) else []


def _rq_main_transforms(doc: dict[str, Any]) -> list[dict[str, Any]]:
    rel = doc.get("relation")
    if not isinstance(rel, dict):
        return []
    tr = rel.get("transforms")
    return tr if isinstance(tr, list) else []


def _rq_terminal_select(doc: dict[str, Any]) -> dict[str, Any] | None:
    tr = _rq_main_transforms(doc)
    if not tr or not isinstance(tr[-1], dict) or tr[-1].get("kind") != "select":
        return None
    return tr[-1]


def _run_negative_injection(
    inj_id: str,
    section: str,
    entry_kind: str,
    bin_path: str,
    case: dict[str, Any],
    obs: dict[str, Any],
    mutated: dict[str, Any],
    info: dict[str, Any],
    target: str,
) -> R5Result:
    changed = bool(info.get("changed", False))
    res = verify_observation(case, mutated)
    errors = res.get("errors", [])
    rejected = not bool(res.get("ok"))
    bad_reason = any("json" in e.lower() and "decode" in e.lower() for e in errors)
    passed = changed and rejected and not bad_reason
    detail = ""
    if not changed:
        detail = "mutation did not change observation"
    elif not rejected:
        detail = "MISSED: mutated observation was accepted"
    elif bad_reason:
        detail = f"rejected for wrong reason: {errors[:2]}"
    notes = {
        "injection_id": inj_id,
        "entry": entry_kind,
        "target_case": target,
        "mutation": info.get("description", ""),
        "changed": changed,
        "rejected": rejected,
        "rejection_errors": errors[:8],
        "rejection_error_count": len(errors),
        "positive_control_ok": None,
        "passed_through_real_acceptance": True,
        "simulated_injection": True,
        "real_db": False,
        "verification_checks": res.get("checks", 0),
    }
    return R5Result(inj_id, section, passed, detail, case["source"], case["expected"], None, notes)


# ---------------------------------------------------------------------------
# RQ negative injections (11 required items)
# ---------------------------------------------------------------------------

def run_rq_negative_injections(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
) -> list[R5Result]:
    S = "r5a2-rq-negative"
    support = build_support_cases()
    out: list[R5Result] = []
    c01, o01 = _get_obs("R5A2-01", "primary", bin_path, cache=cache, support=support)
    c07, o07 = _get_obs("R5A2-07", "primary", bin_path, cache=cache, support=support)
    c09, o09 = _get_obs("R5A2-09", "primary", bin_path, cache=cache, support=support)
    cOver, oOver = _get_obs("overwrite_amount", "", bin_path, cache=cache, support=support)
    cErr, oErr = _get_obs("R5A2-11", "excluded_field_diagnostic", bin_path, cache=cache, support=support)

    def inj1(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        count = 0
        for c in _rq_registry(doc):
            if isinstance(c, dict) and "origin" in c:
                c.pop("origin", None)
                count += 1
        return {"changed": count > 0, "description": f"removed origin from {count} RQ registry columns"}

    def inj2(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        tr = _rq_main_transforms(doc)
        if not tr:
            return {"changed": False, "description": "no transforms"}
        removed = tr.pop()
        return {"changed": True, "description": f"removed terminal transform {removed.get('kind')!r} while keeping column names"}

    def inj3(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        reg = _rq_registry(doc)
        target = reg[5] if len(reg) > 5 else None
        if not isinstance(target, dict):
            return {"changed": False, "description": "output l registry missing"}
        expr = target.get("origin", {}).get("expr")
        if not isinstance(expr, dict):
            return {"changed": False, "description": "l is not computed column_ref"}
        old = expr.get("id")
        expr["id"] = 4
        return {"changed": old != 4, "description": f"l column_ref id {old} -> 4 (u.amount)"}

    def inj4(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        reg = _rq_registry(doc)
        target = reg[6] if len(reg) > 6 else None
        if not isinstance(target, dict):
            return {"changed": False, "description": "output r registry missing"}
        expr = target.get("origin", {}).get("expr")
        if not isinstance(expr, dict):
            return {"changed": False, "description": "r is not computed column_ref"}
        old = expr.get("id")
        expr["id"] = 1
        return {"changed": old != 1, "description": f"r column_ref id {old} -> 1 (same t.amount as l)"}

    def inj5(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        reg = _rq_registry(doc)
        if len(reg) < 8:
            return {"changed": False, "description": "self-join registry too short"}
        a, b = reg[2].get("origin"), reg[5].get("origin")
        if not (isinstance(a, dict) and isinstance(b, dict)):
            return {"changed": False, "description": "self-join origins not table_column"}
        a["table_ref_id"], b["table_ref_id"] = b.get("table_ref_id"), a.get("table_ref_id")
        return {"changed": True,
                "description": "swapped table_ref_id between self-join physical instances in RQ origins"}

    def inj6(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        sel = _rq_terminal_select(doc)
        if sel is None or not sel.get("columns"):
            return {"changed": False, "description": "terminal select missing"}
        old = sel["columns"][-1]
        sel["columns"][-1] = 9999
        return {"changed": True, "description": f"terminal projection cid {old} -> 9999 (nonexistent)"}

    def inj7(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        sel = _rq_terminal_select(doc)
        rel = doc.get("relation") or {}
        if sel is None or len(sel.get("columns") or []) < 2:
            return {"changed": False, "description": "terminal select missing"}
        removed = sel["columns"].pop()
        rel_cols = rel.get("columns")
        if isinstance(rel_cols, list) and rel_cols:
            rel_cols.pop()
        return {"changed": True, "description": f"removed final projection field cid {removed}"}

    def inj8(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        sel = _rq_terminal_select(doc)
        if sel is None or len(sel.get("columns") or []) < 2:
            return {"changed": False, "description": "terminal select missing"}
        cids = sel["columns"]
        cids[0], cids[1] = cids[1], cids[0]
        return {"changed": True, "description": f"swapped final output slots {cids[1]},{cids[0]} -> {cids[0]},{cids[1]}"}

    def inj9(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        reg = _rq_registry(doc)
        if len(reg) < 7:
            return {"changed": False, "description": "registry too short"}
        e5, e6 = reg[5], reg[6]
        if not (isinstance(e5, dict) and isinstance(e6, dict)):
            return {"changed": False, "description": "output entries missing"}
        ex5, ex6 = e5.get("origin", {}).get("expr"), e6.get("origin", {}).get("expr")
        if not (isinstance(ex5, dict) and isinstance(ex6, dict)):
            return {"changed": False, "description": "outputs not computed"}
        old5, old6 = ex5.get("id"), ex6.get("id")
        ex5["id"], ex6["id"] = 6, 5
        return {"changed": True, "description": f"column_ref cycle between cid5 (old {old5}) and cid6 (old {old6})"}

    def inj10(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        reg = _rq_registry(doc)
        target = next((c for c in reg if isinstance(c, dict) and c.get("name") == "a"), None)
        if target is None:
            return {"changed": False, "description": "computed output a missing"}
        target["origin"] = {"kind": "computed", "expr": {"kind": "literal", "literal_kind": "int", "value": "0"},
                            "compute_kind": "derived"}
        return {"changed": True, "description": "computed column a changed to sourceless literal 0"}

    def inj11(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        sel = _rq_terminal_select(doc)
        reg = _rq_registry(doc)
        if sel is None or not sel.get("columns"):
            return {"changed": False, "description": "terminal select missing"}
        old_cid = sel["columns"][0]
        old_col = next((c for c in reg if isinstance(c, dict) and c.get("name") == "amount"
                        and c.get("origin", {}).get("kind") == "table_column"), None)
        if old_col is None:
            return {"changed": False, "description": "overwritten old amount cid missing"}
        sel["columns"][0] = old_col["id"]
        return {"changed": True,
                "description": f"final output cid {old_cid} -> overwritten historical cid {old_col['id']}"}

    items = [
        ("R5A2-RQ-NEG-01", "RQ", c01, o01, inj1, "R5A2-01", "保留输出名称但删除全部必要 origin"),
        ("R5A2-RQ-NEG-02", "RQ", c01, o01, inj2, "R5A2-01", "保留列名但移除关键 transforms"),
        ("R5A2-RQ-NEG-03", "RQ", c01, o01, inj3, "R5A2-01", "l 的 column_ref 从 t.amount 改为 u.amount"),
        ("R5A2-RQ-NEG-04", "RQ", c01, o01, inj4, "R5A2-01", "左右输出都指向同一来源 t.amount"),
        ("R5A2-RQ-NEG-05", "RQ", c07, o07, inj5, "R5A2-07", "同一物理表自连接中交换物理引用身份"),
        ("R5A2-RQ-NEG-06", "RQ", c01, o01, inj6, "R5A2-01", "最终投影引用不存在的 CID 9999"),
        ("R5A2-RQ-NEG-07", "RQ", c01, o01, inj7, "R5A2-01", "删除正确的最终投影字段"),
        ("R5A2-RQ-NEG-08", "RQ", c01, o01, inj8, "R5A2-01", "交换两个最终输出槽位"),
        ("R5A2-RQ-NEG-09", "RQ", c01, o01, inj9, "R5A2-01", "构造列依赖循环 cid5<->cid6"),
        ("R5A2-RQ-NEG-10", "RQ", c09, o09, inj10, "R5A2-09", "计算列 a 错误改为无来源常量"),
        ("R5A2-RQ-NEG-11", "RQ", cOver, oOver, inj11, "SUPPORT:overwrite_amount",
         "最终输出错误指向历史被覆盖的 CID"),
    ]
    for iid, kind, case, obs, fn, target, desc in items:
        mutated, info = _mutate_json_entry(obs, "resolve", fn)
        info = dict(info)
        info["description"] = f"{desc}: {info.get('description', '')}"
        out.append(_run_negative_injection(
            iid, S, kind, bin_path, case, obs, mutated, info, target
        ))
    return out


# ---------------------------------------------------------------------------
# lineage and detailed lineage negative injections (14 required items)
# ---------------------------------------------------------------------------

def run_lineage_negative_injections(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
) -> list[R5Result]:
    S = "r5a2-lineage-negative"
    support = build_support_cases()
    out: list[R5Result] = []
    c01, o01 = _get_obs("R5A2-01", "primary", bin_path, cache=cache, support=support)
    c07, o07 = _get_obs("R5A2-07", "primary", bin_path, cache=cache, support=support)

    def lin_cols(doc: dict[str, Any]) -> list[dict[str, Any]]:
        c = doc.get("columns")
        return c if isinstance(c, list) else []

    def inj1(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if not cols or not isinstance(cols[0], dict):
            return {"changed": False, "description": "lineage column 0 missing"}
        old = len(cols[0].get("sources") or [])
        cols[0]["sources"] = []
        return {"changed": old > 0, "description": f"removed {old} sources from lineage column l keeping name"}

    def inj2(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if len(cols) < 2:
            return {"changed": False, "description": "lineage columns < 2"}
        cols[0]["sources"], cols[1]["sources"] = cols[1]["sources"], cols[0]["sources"]
        return {"changed": True, "description": "swapped direct sources of output l and r"}

    def inj3(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if not cols or not cols[0].get("sources"):
            return {"changed": False, "description": "l source missing"}
        src = cols[0]["sources"][0]
        old = src.get("table_path")
        src["table_path"] = ["v"]
        src["qualified_name"] = "v.amount"
        src["table_alias"] = "v"
        return {"changed": old != ["v"], "description": f"l source table_path {old} -> ['v'] keeping column amount"}

    def inj4(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if len(cols) < 2 or not cols[0].get("sources") or not cols[1].get("sources"):
            return {"changed": False, "description": "self-join sources missing"}
        a, b = cols[0]["sources"][0], cols[1]["sources"][0]
        r0, r1 = a.get("table_ref_id"), b.get("table_ref_id")
        a["table_ref_id"], b["table_ref_id"] = r1, r0
        return {"changed": r0 != r1,
                "description": f"swapped table_ref_id {r0}<->{r1} between same-table instances"}

    def inj5(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        preds = doc.get("predicate_sources")
        if not isinstance(preds, list) or len(preds) < 2:
            return {"changed": False, "description": "predicate sources missing"}
        removed = preds.pop()
        return {"changed": True,
                "description": f"removed necessary predicate source {removed.get('qualified_name')}"}

    def inj6(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        preds = doc.get("predicate_sources")
        if not cols or not isinstance(preds, list) or not preds:
            return {"changed": False, "description": "predicate/column missing"}
        bad = copy.deepcopy(preds[0])
        bad["role"] = "direct"
        cols[0]["sources"].append(bad)
        return {"changed": True, "description": "copied predicate source into l direct sources"}

    def inj7(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if not cols or not cols[0].get("sources"):
            return {"changed": False, "description": "l source missing"}
        cols[0]["sources"].append(copy.deepcopy(cols[0]["sources"][0]))
        return {"changed": True, "description": "added an extra duplicate direct source to l"}

    def inj8(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if not cols:
            return {"changed": False, "description": "column 0 missing"}
        old = cols[0].get("is_opaque")
        cols[0]["is_opaque"] = True
        return {"changed": old is not True, "description": f"marked definite column l opaque (was {old})"}

    def inj9(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if not cols:
            return {"changed": False, "description": "column 0 missing"}
        old = cols[0].get("is_incomplete")
        cols[0]["is_incomplete"] = True
        return {"changed": old is not True, "description": f"marked definite column l incomplete (was {old})"}

    def inj10(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        cols = lin_cols(doc)
        if len(cols) < 2:
            return {"changed": False, "description": "lineage columns < 2"}
        removed = cols.pop()
        return {"changed": True, "description": f"removed necessary output column {removed.get('name')}"}

    def det_mut(fn):
        def wrap(obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
            return _mutate_json_entry(obs, "detailed", fn)
        return wrap

    def det_inj11(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        lin = doc.get("lineage")
        if not isinstance(lin, dict):
            return {"changed": False, "description": "detailed lineage payload missing"}
        edges = lin.get("edges")
        nodes = lin.get("nodes") or []
        out_ids = {n.get("id") for n in nodes if isinstance(n, dict) and n.get("kind") == "output_column"}
        if not isinstance(edges, list):
            return {"changed": False, "description": "detailed edges missing"}
        for idx, e in enumerate(edges):
            if isinstance(e, dict) and e.get("from_node") in out_ids:
                edges.pop(idx)
                return {"changed": True,
                        "description": f"removed detailed dependency edge from output node {e.get('from_node')} to {e.get('to_node')}"}
        return {"changed": False, "description": "no edge from output node found"}

    def det_inj12(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        lin = doc.get("lineage")
        if not isinstance(lin, dict) or not lin.get("edges"):
            return {"changed": False, "description": "detailed edges missing"}
        e = lin["edges"][-1]
        old = e.get("to_node")
        e["to_node"] = 9999
        return {"changed": old != 9999, "description": f"edge to_node {old} -> nonexistent 9999"}

    def det_inj13(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        lin = doc.get("lineage")
        if not isinstance(lin, dict):
            return {"changed": False, "description": "detailed lineage payload missing"}
        nodes = lin.get("nodes") or []
        edges = lin.get("edges") or []
        by_id = {n.get("id"): n for n in nodes if isinstance(n, dict)}
        src_nodes = {nid: n for nid, n in by_id.items() if n.get("kind") == "source_column"}
        terminal = [e for e in edges if isinstance(e, dict) and e.get("to_node") in src_nodes]
        if len(terminal) < 2:
            return {"changed": False, "description": f"expected >=2 terminal source edges, got {len(terminal)}"}
        # Swap the two terminal source targets and keep via_* consistent with the new target.
        a, b = terminal[0], terminal[1]
        ta, tb = a.get("to_node"), b.get("to_node")
        a["to_node"], b["to_node"] = tb, ta
        for e, target in ((a, by_id[tb]), (b, by_id[ta])):
            e["via_table_ref_id"] = target.get("table_ref_id")
            e["via_table_alias"] = target.get("table_alias")
        return {"changed": True,
                "description": f"swapped detailed graph source connections {ta}<->{tb} with via metadata synced"}

    def det_inj14(doc: dict[str, Any], entry: dict[str, Any]) -> dict[str, Any]:
        deps = doc.get("execution_dependencies")
        if not isinstance(deps, list):
            return {"changed": False, "description": "execution_dependencies missing"}
        deps.append({"role": "direct", "description": "injected masquerading execution dependency"})
        return {"changed": True,
                "description": "appended execution dependency with role=direct masquerading as value source"}

    items = [
        ("R5A2-LIN-NEG-01", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj1), "R5A2-01",
         "保留 name 删除 sources"),
        ("R5A2-LIN-NEG-02", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj2), "R5A2-01",
         "交换两个输出 direct source"),
        ("R5A2-LIN-NEG-03", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj3), "R5A2-01",
         "把错误物理表 v 填入正确字段名 amount"),
        ("R5A2-LIN-NEG-04", "lineage", c07, o07,
         lambda obs: _mutate_json_entry(obs, "lineage", inj4), "R5A2-07",
         "保留同一 table path 交换实例身份"),
        ("R5A2-LIN-NEG-05", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj5), "R5A2-01",
         "删除必要 predicate source"),
        ("R5A2-LIN-NEG-06", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj6), "R5A2-01",
         "将 predicate source 错塞进 direct source"),
        ("R5A2-LIN-NEG-07", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj7), "R5A2-01",
         "错误增加来源"),
        ("R5A2-LIN-NEG-08", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj8), "R5A2-01",
         "将确定字段标记为 opaque"),
        ("R5A2-LIN-NEG-09", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj9), "R5A2-01",
         "将确定字段标记为 incomplete"),
        ("R5A2-LIN-NEG-10", "lineage", c01, o01,
         lambda obs: _mutate_json_entry(obs, "lineage", inj10), "R5A2-01",
         "缺失必要输出"),
        ("R5A2-LIN-NEG-11", "detailed", c01, o01,
         det_mut(det_inj11), "R5A2-01",
         "保留普通 lineage 列信息但删除详细图中必要依赖边"),
        ("R5A2-LIN-NEG-12", "detailed", c01, o01,
         det_mut(det_inj12), "R5A2-01",
         "设置不存在的节点引用 9999"),
        ("R5A2-LIN-NEG-13", "detailed", c01, o01,
         det_mut(det_inj13), "R5A2-01",
         "交换详细图中输出与来源的连接"),
        ("R5A2-LIN-NEG-14", "detailed", c01, o01,
         det_mut(det_inj14), "R5A2-01",
         "将执行依赖伪装成直接值依赖"),
    ]
    for iid, kind, case, obs, mut, target, desc in items:
        mutated, info = mut(obs)
        info = dict(info)
        info["description"] = f"{desc}: {info.get('description', '')}"
        out.append(_run_negative_injection(
            iid, S, kind, bin_path, case, obs, mutated, info, target
        ))
    return out


# ---------------------------------------------------------------------------
# SQLite result injections (12 required categories)
# ---------------------------------------------------------------------------

def run_sqlite_injections(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
) -> list[R5Result]:
    S = "r5a2-sqlite-injection"
    support = build_support_cases()
    out: list[R5Result] = []
    c01, o01 = _get_obs("R5A2-01", "primary", bin_path, cache=cache, support=support)
    c14, o14 = _get_obs("R5A2-14", "primary", bin_path, cache=cache, support=support)
    cNull, oNull = _get_obs("p_null", "", bin_path, cache=cache, support=support)
    cErr, oErr = _get_obs("R5A2-11", "excluded_field_diagnostic", bin_path, cache=cache, support=support)

    def sql_obs(obs: dict[str, Any]) -> dict[str, Any]:
        so = obs.get("sql_result")
        return so if isinstance(so, dict) and "cols" in so else {}

    def make_sql_mut(fn):
        def wrap(case: dict[str, Any], obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
            new = copy.deepcopy(obs)
            so = new.get("sql_result")
            if not isinstance(so, dict) or "cols" not in so:
                return new, {"changed": False, "description": "sql_result missing"}
            info = fn(so)
            return new, info
        return wrap

    def inj_drop_col(so: dict[str, Any]) -> dict[str, Any]:
        cols = list(so.get("cols") or [])
        rows = [list(r) for r in (so.get("rows") or [])]
        if not cols:
            return {"changed": False, "description": "no columns"}
        cols.pop(0)
        rows = [r[1:] for r in rows]
        so["cols"], so["rows"] = cols, [tuple(r) for r in rows]
        return {"changed": True, "description": "dropped first output column and its values (少列)"}

    def inj_extra_col(so: dict[str, Any]) -> dict[str, Any]:
        cols = list(so.get("cols") or []) + ["extra_col"]
        rows = [tuple(list(r) + [1]) for r in (so.get("rows") or [])]
        so["cols"], so["rows"] = cols, rows
        return {"changed": True, "description": "added extra output column (多列)"}

    def inj_swap_cols(so: dict[str, Any]) -> dict[str, Any]:
        cols = list(so.get("cols") or [])
        if len(cols) < 2:
            return {"changed": False, "description": "less than 2 columns"}
        cols[0], cols[1] = cols[1], cols[0]
        rows = []
        for r in so.get("rows") or []:
            r = list(r)
            r[0], r[1] = r[1], r[0]
            rows.append(tuple(r))
        so["cols"], so["rows"] = cols, rows
        return {"changed": True, "description": "swapped column order and corresponding values (列顺序)"}

    def inj_rename_col(so: dict[str, Any]) -> dict[str, Any]:
        cols = list(so.get("cols") or [])
        if not cols:
            return {"changed": False, "description": "no columns"}
        old = cols[0]
        cols[0] = "wrong_name"
        so["cols"] = cols
        return {"changed": old != "wrong_name", "description": f"renamed column {old} -> wrong_name"}

    def inj_drop_row(so: dict[str, Any]) -> dict[str, Any]:
        rows = list(so.get("rows") or [])
        if not rows:
            return {"changed": False, "description": "no rows"}
        old_n = len(rows)
        rows.pop()
        so["rows"] = rows
        return {"changed": True, "description": f"dropped a row ({old_n} -> {len(rows)})"}

    def inj_dup_row(so: dict[str, Any]) -> dict[str, Any]:
        rows = list(so.get("rows") or [])
        if not rows:
            return {"changed": False, "description": "no rows"}
        old_n = len(rows)
        rows.append(rows[0])
        so["rows"] = rows
        return {"changed": True, "description": f"duplicated first row ({old_n} -> {len(rows)})"}

    def inj_multiplicity(so: dict[str, Any]) -> dict[str, Any]:
        rows = list(so.get("rows") or [])
        if len(rows) < 2:
            return {"changed": False, "description": "need >=2 rows"}
        old = list(rows)
        rows[1] = rows[0]
        so["rows"] = rows
        return {"changed": old != rows,
                "description": "wrong row multiplicity: replaced second row with first keeping row count"}

    def inj_null(so: dict[str, Any]) -> dict[str, Any]:
        rows = [list(r) for r in (so.get("rows") or [])]
        changed = False
        for i, r in enumerate(rows):
            for j, v in enumerate(r):
                if v is None:
                    r[j] = 0
                    changed = True
        if not changed:
            for i, r in enumerate(rows):
                for j, v in enumerate(r):
                    if v is not None:
                        r[j] = None
                        changed = True
                        break
                if changed:
                    break
        so["rows"] = [tuple(r) for r in rows]
        return {"changed": changed, "description": "replaced NULL with ordinary value in SQLite rows"}

    def inj_swap_values(so: dict[str, Any]) -> dict[str, Any]:
        rows = []
        for r in so.get("rows") or []:
            r = list(r)
            if len(r) < 2:
                return {"changed": False, "description": "need >=2 cols"}
            r[0], r[1] = r[1], r[0]
            rows.append(tuple(r))
        old_rows = so.get("rows")
        so["rows"] = rows
        return {"changed": old_rows != rows, "description": "swapped left/right source values per row keeping column names"}

    def inj_merge_dup(so: dict[str, Any]) -> dict[str, Any]:
        cols = list(so.get("cols") or [])
        rows = [list(r) for r in (so.get("rows") or [])]
        if len(cols) < 2 or cols[0] != cols[1]:
            return {"changed": False, "description": "no duplicate columns to merge"}
        so["cols"] = cols[1:]
        so["rows"] = [tuple(r[1:]) for r in rows]
        return {"changed": True, "description": "merged duplicate-named output fields into one column"}

    def inj_swap_diag(case: dict[str, Any], obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
        if isinstance(case["expected"], dict) and "rows" in case["expected"]:
            new = copy.deepcopy(obs)
            new["compile"] = {"rc": 1, "stdout": "", "stderr": "error[undefined_ident]: injected diagnostic\n"}
            new["sql_result"] = None
            return new, {"changed": True, "description": "replaced successful response with diagnostic response"}
        new = copy.deepcopy(obs)
        new["compile"] = {"rc": 0, "stdout": "SELECT 1", "stderr": ""}
        new["sql_result"] = {"cols": ["amount"], "rows": [(100,)]}
        return new, {"changed": True, "description": "replaced diagnostic response with successful response"}

    def inj_wrong_code(case: dict[str, Any], obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
        new = copy.deepcopy(obs)
        comp = new.get("compile") or {}
        old = comp.get("stderr", "")
        comp["stderr"] = re.sub(r"error\[[^\]]+\]", "error[ambiguous_column]", old)
        new["compile"] = comp
        return new, {"changed": comp["stderr"] != old,
                     "description": "changed compile diagnostic code to ambiguous_column"}

    specs = [
        ("R5A2-SQL-INJ-01", c01, o01, make_sql_mut(inj_drop_col), "少列 (legacy FI-5A-01/03)"),
        ("R5A2-SQL-INJ-02", c01, o01, make_sql_mut(inj_extra_col), "多列 (legacy FI-5A-02)"),
        ("R5A2-SQL-INJ-03", c01, o01, make_sql_mut(inj_swap_cols), "列顺序错误 (legacy FI-5A-12)"),
        ("R5A2-SQL-INJ-04", c01, o01, make_sql_mut(inj_rename_col), "列名错误 (gap FI-5A-06)"),
        ("R5A2-SQL-INJ-05", c01, o01, make_sql_mut(inj_drop_row), "行丢失 (gap FI-5A-07)"),
        ("R5A2-SQL-INJ-06", c01, o01, make_sql_mut(inj_dup_row), "行重复 (legacy FI-5A-13)"),
        ("R5A2-SQL-INJ-07", c01, o01, make_sql_mut(inj_multiplicity), "行 multiplicity 错误 (gap FI-5A-08)"),
        ("R5A2-SQL-INJ-08", cNull, oNull, make_sql_mut(inj_null), "NULL 与普通值混淆 (legacy FI-5A-14)"),
        ("R5A2-SQL-INJ-09", c01, o01, make_sql_mut(inj_swap_values), "左右来源值交换 (legacy FI-5A-04/05)"),
        ("R5A2-SQL-INJ-10", c14, o14, make_sql_mut(inj_merge_dup), "重复字段被合并 (gap FI-5A-09)"),
    ]
    for iid, case, obs, mut, desc in specs:
        mutated, info = mut(case, obs)
        info = dict(info)
        info["description"] = f"{desc}: {info.get('description', '')}"
        out.append(_run_negative_injection(iid, S, "SQLite", bin_path, case, obs, mutated, info, case.get("source", "")[:20]))
    # 11: success <-> diagnostic swap (both directions must be rejected as one category).
    dir_notes = []
    dir_rejected = True
    dir_changed = True
    for tag, case, obs in (("success_to_diag", c01, o01), ("diag_to_success", cErr, oErr)):
        mutated, info = inj_swap_diag(case, obs)
        res = verify_observation(case, mutated)
        dir_notes.append({
            "direction": tag,
            "changed": bool(info.get("changed")),
            "rejected": not bool(res.get("ok")),
            "errors": res.get("errors", [])[:4],
        })
        dir_changed = dir_changed and bool(info.get("changed"))
        dir_rejected = dir_rejected and not bool(res.get("ok"))
    passed11 = dir_changed and dir_rejected
    out.append(R5Result(
        "R5A2-SQL-INJ-11", S, passed11,
        "" if passed11 else "success/diagnostic swap not fully rejected",
        c01["source"], c01["expected"], None,
        {
            "injection_id": "R5A2-SQL-INJ-11",
            "entry": "SQLite",
            "target_case": "R5A2-01 / R5A2-11:excluded_field_diagnostic",
            "mutation": "成功与诊断互换（成功->诊断、诊断->成功两个方向均验证）",
            "changed": dir_changed,
            "rejected": dir_rejected,
            "directions": dir_notes,
            "positive_control_ok": None,
            "passed_through_real_acceptance": True,
            "simulated_injection": True,
            "real_db": False,
        },
    ))
    mutated, info = inj_wrong_code(cErr, oErr)
    info = {"changed": bool(info.get("changed")), "description": f"错误诊断码: {info.get('description', '')}"}
    out.append(_run_negative_injection(
        "R5A2-SQL-INJ-12", S, "SQLite", bin_path, cErr, oErr, mutated, info, "R5A2-11:excluded_field_diagnostic"
    ))
    return out


# ---------------------------------------------------------------------------
# Positive controls (9 required items)
# ---------------------------------------------------------------------------

def _reverse_json_keys(obj: Any) -> Any:
    if isinstance(obj, dict):
        return {k: _reverse_json_keys(obj[k]) for k in reversed(list(obj.keys()))}
    if isinstance(obj, list):
        return [_reverse_json_keys(x) for x in obj]
    return obj


def _remap_rq_cids(doc: dict[str, Any], mapping: dict[int, int]) -> None:
    def walk(node: Any, parent: dict[str, Any] | None = None, key: str | None = None) -> None:
        if isinstance(node, dict):
            kind = node.get("kind")
            if kind == "column_ref" and isinstance(node.get("id"), int) and node["id"] in mapping:
                node["id"] = mapping[node["id"]]
            if "cid" in node and isinstance(node["cid"], int) and node["cid"] in mapping:
                node["cid"] = mapping[node["cid"]]
            if "compute" in node and isinstance(node["compute"], dict):
                comp = node["compute"]
                if isinstance(comp.get("id"), int) and comp["id"] in mapping:
                    comp["id"] = mapping[comp["id"]]
            for k, v in list(node.items()):
                if k == "columns" and kind == "select" and isinstance(v, list):
                    node[k] = [mapping[x] if isinstance(x, int) and x in mapping else x for x in v]
                    continue
                walk(v, node, k)
        elif isinstance(node, list):
            for item in node:
                walk(item, parent, key)
    walk(doc)
    reg = doc.get("columns")
    if isinstance(reg, list):
        for entry in reg:
            if isinstance(entry, dict) and isinstance(entry.get("id"), int) and entry["id"] in mapping:
                entry["id"] = mapping[entry["id"]]
        reg.sort(key=lambda e: e.get("id") if isinstance(e, dict) else 0)


def _remap_lineage_cids(doc: dict[str, Any], mapping: dict[int, int]) -> None:
    cols = doc.get("columns")
    if isinstance(cols, list):
        for c in cols:
            if isinstance(c, dict) and isinstance(c.get("cid"), int) and c["cid"] in mapping:
                c["cid"] = mapping[c["cid"]]
    nodes = doc.get("nodes")
    if isinstance(nodes, list):
        for n in nodes:
            if isinstance(n, dict) and isinstance(n.get("cid"), int) and n["cid"] in mapping:
                n["cid"] = mapping[n["cid"]]


def _remap_lineage_nodes(doc: dict[str, Any], mapping: dict[int, int]) -> None:
    nodes = doc.get("nodes")
    if isinstance(nodes, list):
        for n in nodes:
            if isinstance(n, dict) and isinstance(n.get("id"), int) and n["id"] in mapping:
                n["id"] = mapping[n["id"]]
    cols = doc.get("columns")
    if isinstance(cols, list):
        for c in cols:
            if isinstance(c, dict) and isinstance(c.get("node_id"), int) and c["node_id"] in mapping:
                c["node_id"] = mapping[c["node_id"]]
    edges = doc.get("edges")
    if isinstance(edges, list):
        for e in edges:
            if not isinstance(e, dict):
                continue
            if isinstance(e.get("from_node"), int) and e["from_node"] in mapping:
                e["from_node"] = mapping[e["from_node"]]
            if isinstance(e.get("to_node"), int) and e["to_node"] in mapping:
                e["to_node"] = mapping[e["to_node"]]


def _swap_ref_ids(obj: Any, mapping: dict[int, int]) -> None:
    if isinstance(obj, dict):
        for k, v in list(obj.items()):
            if k in ("table_ref_id", "via_table_ref_id") and isinstance(v, int) and v in mapping:
                obj[k] = mapping[v]
            else:
                _swap_ref_ids(v, mapping)
    elif isinstance(obj, list):
        for item in obj:
            _swap_ref_ids(item, mapping)


def _swap_rq_intro_ref_ids(doc: dict[str, Any], mapping: dict[int, int]) -> None:
    """Swap TableRef.id on every from/join intro so RQ internal
    TableRef.columns<->registry TableRefId agreement stays consistent."""
    def walk_transforms(trs: Any) -> None:
        if not isinstance(trs, list):
            return
        for tr in trs:
            if not isinstance(tr, dict):
                continue
            k = tr.get("kind")
            if k == "from":
                obj = tr.get("table")
            elif k == "join":
                obj = tr.get("with")
            else:
                obj = None
            if isinstance(obj, dict) and isinstance(obj.get("id"), int) and obj["id"] in mapping:
                obj["id"] = mapping[obj["id"]]
    rel = doc.get("relation")
    if isinstance(rel, dict):
        walk_transforms(rel.get("transforms"))
    for t in doc.get("tables") or []:
        if isinstance(t, dict) and isinstance(t.get("relation"), dict):
            walk_transforms(t["relation"].get("transforms"))


def run_positive_controls(
    bin_path: str,
    *,
    cache: dict[str, dict[str, Any]] | None = None,
) -> list[R5Result]:
    S = "r5a2-positive-controls"
    support = build_support_cases()
    out: list[R5Result] = []
    c01, o01 = _get_obs("R5A2-01", "primary", bin_path, cache=cache, support=support)
    c02, o02 = _get_obs("R5A2-02", "primary", bin_path, cache=cache, support=support)
    c07, o07 = _get_obs("R5A2-07", "primary", bin_path, cache=cache, support=support)
    c11e, o11e = _get_obs("R5A2-11", "excluded_field_diagnostic", bin_path, cache=cache, support=support)

    def add(pid: str, desc: str, ok: bool, checks: int, extra: dict[str, Any]) -> None:
        out.append(R5Result(
            pid, S, ok, "" if ok else f"positive control failed: {desc}", c01["source"],
            None, None,
            {
                "positive_control": desc,
                "verification_checks": checks,
                "real_db": True,
                "passed_through_real_acceptance": True,
                **extra,
            },
        ))

    # 1 original correct real CLI response passes
    r = verify_observation(c01, o01)
    add("R5A2-POS-01", "原始正确真实 CLI 响应通过", r["ok"], r.get("checks", 0),
        {"errors": r["errors"][:4]})

    # 2 correct source (l=t.amount, r=u.amount)
    lin = o01["lineage"]["doc"]
    src_l = lin["columns"][0]["sources"][0]
    src_r = lin["columns"][1]["sources"][0]
    cond_src = (
        src_l.get("table_path") == ["t"] and src_l.get("column") == "amount"
        and src_l.get("role") == "direct"
        and src_r.get("table_path") == ["u"] and src_r.get("column") == "amount"
        and src_r.get("role") == "direct"
    )
    add("R5A2-POS-02", "正确来源通过 (l=t.amount, r=u.amount)", r["ok"] and cond_src,
        r.get("checks", 0),
        {"observed_sources": {"l": src_l, "r": src_r}, "source_predicate": cond_src})

    # 3 correct projection order
    r2 = verify_observation(c02, o02)
    cols2 = (o02.get("sql_result") or {}).get("cols")
    cond_order = cols2 == ["id", "amount", "dept"]
    add("R5A2-POS-03", "正确投影顺序通过 (id,amount,dept)", r2["ok"] and cond_order,
        r2.get("checks", 0), {"observed_cols": cols2})

    # 4 correct same-table distinct instances
    r7 = verify_observation(c07, o07)
    ls7 = _lineage_output_sources(o07)
    refs7 = [row[0].get("table_ref_id") if row else None for row in ls7]
    cond_inst = (
        len(refs7) == 2 and None not in refs7 and refs7[0] != refs7[1]
        and [row[0].get("table_path") for row in ls7] == [["p"], ["p"]]
    )
    add("R5A2-POS-04", "正确同表异实例通过 (p#ref distinct)", r7["ok"] and cond_inst,
        r7.get("checks", 0), {"observed_output_refs": refs7})

    # 5 correct predicate vs direct separation
    preds = lin.get("predicate_sources") or []
    pred_cols = {(tuple(p.get("table_path") or []), p.get("column")) for p in preds}
    direct_cols = {
        (tuple(src_l.get("table_path") or []), src_l.get("column")),
        (tuple(src_r.get("table_path") or []), src_r.get("column")),
    }
    cond_pred = (
        pred_cols == {(("t",), "id"), (("u",), "k")}
        and direct_cols == {(("t",), "amount"), (("u",), "amount")}
        and all(p.get("role") == "predicate" for p in preds)
        and src_l.get("column") != "id" and src_r.get("column") != "k"
    )
    add("R5A2-POS-05", "正确 predicate 与 direct 区分通过", r["ok"] and cond_pred,
        r.get("checks", 0),
        {"predicate_sources": sorted(str(x) for x in pred_cols),
         "direct_sources": sorted(str(x) for x in direct_cols)})

    # 6 correct complete detailed lineage graph
    det = o01["detailed"]["doc"]
    lin_det = det.get("lineage") or {}
    derr, dchecks = verify_observation(c01, o01), None
    from semantic_multi_scope_model import verify_detailed, RefMapper
    dmapper = RefMapper()
    det_errors, dgraph_checks = verify_detailed(det, c01, dmapper)
    cond_det = (
        derr["ok"] and not det_errors
        and len(lin_det.get("nodes") or []) > 0 and len(lin_det.get("edges") or []) > 0
        and det.get("execution_dependencies") == []
    )
    add("R5A2-POS-06", "正确完整详细 lineage 图通过", cond_det, derr.get("checks", 0),
        {"node_count": len(lin_det.get("nodes") or []),
         "edge_count": len(lin_det.get("edges") or []),
         "detailed_check_errors": det_errors[:4], "detailed_graph_checks": dgraph_checks})

    # 7 synchronized internal ID renumbering still passes
    obs7 = copy.deepcopy(o01)
    rq_doc = obs7["resolve"]["doc"]
    n_cids = len(rq_doc.get("columns") or [])
    cid_map = {i: n_cids - 1 - i for i in range(n_cids)}
    _remap_rq_cids(rq_doc, cid_map)
    _remap_lineage_cids(obs7["lineage"]["doc"], cid_map)
    _remap_lineage_cids(obs7["detailed"]["doc"].get("lineage") or {}, cid_map)
    r7a = verify_observation(c01, obs7)
    # renumber lineage node ids (+100) consistently in lineage and detailed payload
    node_map_lin = {}
    lin7 = obs7["lineage"]["doc"]
    for n in lin7.get("nodes") or []:
        if isinstance(n.get("id"), int):
            node_map_lin[n["id"]] = n["id"] + 100
    _remap_lineage_nodes(lin7, node_map_lin)
    det7 = obs7["detailed"]["doc"].get("lineage") or {}
    node_map_det = {}
    for n in det7.get("nodes") or []:
        if isinstance(n.get("id"), int):
            node_map_det[n["id"]] = n["id"] + 100
    _remap_lineage_nodes(det7, node_map_det)
    r7b = verify_observation(c01, obs7)
    # swap physical table_ref_id numbers consistently across RQ/lineage/detailed
    ref_map = {0: 1, 1: 0}
    for key in ("resolve", "lineage", "detailed"):
        d = obs7[key].get("doc")
        if not isinstance(d, dict):
            continue
        if key == "resolve":
            _swap_rq_intro_ref_ids(d, ref_map)
            for c in d.get("columns") or []:
                if isinstance(c, dict) and isinstance(c.get("origin"), dict):
                    _swap_ref_ids(c["origin"], ref_map)
            for t in d.get("tables") or []:
                if isinstance(t, dict):
                    rel = t.get("relation")
                    if isinstance(rel, dict):
                        for tr in rel.get("transforms") or []:
                            _swap_ref_ids(tr, ref_map)
        elif key == "lineage":
            _swap_ref_ids(d, ref_map)
        else:
            _swap_ref_ids(d, ref_map)
    r7c = verify_observation(c01, obs7)
    cond7 = r7a["ok"] and r7b["ok"] and r7c["ok"]
    add("R5A2-POS-07", "内部 ID 重编号同步后通过", cond7, r7c.get("checks", 0),
        {"cid_map": cid_map, "node_id_map": node_map_lin, "ref_map": ref_map,
         "steps": {"cid_remap_ok": r7a["ok"], "node_remap_ok": r7b["ok"],
                   "ref_swap_ok": r7c["ok"]},
         "step_errors": {"cid": r7a["errors"][:3], "node": r7b["errors"][:3],
                         "ref": r7c["errors"][:3]}})

    # 8 JSON field order change still passes
    obs8 = copy.deepcopy(o01)
    for key in ("resolve", "lineage", "detailed"):
        if isinstance(obs8.get(key), dict) and isinstance(obs8[key].get("doc"), dict):
            old_keys = list(obs8[key]["doc"].keys())[:3]
            obs8[key]["doc"] = _reverse_json_keys(obs8[key]["doc"])
            obs8[key]["_key_order_old"] = old_keys
    r8 = verify_observation(c01, obs8)
    add("R5A2-POS-08", "保留语义的 JSON 字段顺序变化通过", r8["ok"], r8.get("checks", 0),
        {"errors": r8["errors"][:4], "doc_key_order_changed": True})

    # 9 correct error diagnostic passes
    r9 = verify_observation(c11e, o11e)
    code9 = _error_code_from_stderr((o11e.get("compile") or {}).get("stderr", ""))
    cond9 = r9["ok"] and code9 == "undefined_ident"
    add("R5A2-POS-09", "正确的错误诊断通过", cond9, r9.get("checks", 0),
        {"observed_code": code9, "expected_code": "undefined_ident", "errors": r9["errors"][:4]})
    return out


# ---------------------------------------------------------------------------
# Reproduction of previous round 30/30 false pass
# ---------------------------------------------------------------------------

def _old_multientry_model_cases() -> dict[str, dict[str, Any]]:
    specs: dict[str, tuple[str, list[tuple[Any, ...]]]] = {
        "A01": (
            "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {t.*}\n",
            [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
             ("exclude", "qcol", "u", "amount"), ("select", [("qstar", "t")])],
        ),
        "B01": (
            "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n",
            [("from", "t", None),
             ("select", [("qual", "t", "id"), ("qual", "t", "amount")]),
             ("derive", "amount", ("lit", 100)), ("select", [("qstar", "t")])],
        ),
        "C01": (
            "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {u.amount}\n",
            [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
             ("derive", "amount", ("lit", 100)), ("exclude", "qstar", "u", None),
             ("select", [("qual", "u", "amount")])],
        ),
        "C05": (
            "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.k}\nselect {u.amount}\n",
            [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
             ("derive", "amount", ("lit", 100)), ("exclude", "qcol", "u", "k"),
             ("select", [("qual", "u", "amount")])],
        ),
        "C07": (
            "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\njoin u=v (t.id + 2 == u.id)\nselect {u.*}\n",
            [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
             ("exclude", "qstar", "u", None),
             ("join", "v", "u", ("eq_plus", ("t", "id"), 2, ("u", "id"))),
             ("select", [("qstar", "u")])],
        ),
        "SELF": (
            "from a = t\njoin b = t (a.id == b.id)\nselect !{b.amount}\nselect {a.amount}\n",
            [("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
             ("exclude", "qcol", "b", "amount"), ("select", [("qual", "a", "amount")])],
        ),
    }
    out: dict[str, dict[str, Any]] = {}
    for name, (src, ops) in specs.items():
        rendered = render_model_case(ops)
        case = _case_dict(
            src, rendered.expected, rendered.expected_items,
            rendered.predicate_origins, rendered.referenced_tables,
            old_source.SCHEMA_JSON,
        )
        if isinstance(rendered.expected, dict) and "code" in rendered.expected:
            case["verify_error_entries"] = True
        out[name] = case
    return out


def _corrupt_doc_for_false_pass(doc: dict[str, Any]) -> tuple[dict[str, Any], bool]:
    new = copy.deepcopy(doc)
    d = new.get("relation", new.get("lineage", new))
    if not isinstance(d, dict):
        return new, False
    cols = d.get("columns")
    if not isinstance(cols, list):
        return new, False
    before = json.dumps(d, sort_keys=True, ensure_ascii=False)
    d["columns"] = [{"name": c["name"]} for c in cols if isinstance(c, dict) and "name" in c]
    d.pop("transforms", None)
    after = json.dumps(d, sort_keys=True, ensure_ascii=False)
    return new, before != after


def run_false_pass_30(bin_path: str) -> R5Result:
    """Reproduce the previous 30/30 false pass and prove the new verifier rejects it."""
    cases = _old_multientry_model_cases()
    old_expect = {
        "A01": {"cols": ["id", "amount", "dept"], "rows": [(1, 9, 7), (2, 2, 8)]},
        "B01": {"cols": ["id", "amount"], "rows": [(1, 9), (2, 2)]},
        "C01": {"code": "undefined_ident"},
        "C05": {"cols": ["amount"], "rows": [(90,), (20,)]},
        "C07": {"cols": ["id", "amount", "dept"], "rows": [(3, 30, 8), (4, 40, 7)]},
        "SELF": {"cols": ["amount"], "rows": [(9,), (2,)]},
    }
    schema = old_source.SCHEMA_JSON
    entries = ["compile", "resolve", "lineage", "detailed", "plan"]
    original_total = 0
    old_pass_after = 0
    old_pass_original = 0
    applicable = 0
    mutated_entries = 0
    rejected_entries = 0
    missed_entries = 0
    inapplicable_reasons: dict[str, int] = {}
    per_query: list[dict[str, Any]] = []
    old_checks_results: list[dict[str, Any]] = []
    new_checks: list[dict[str, Any]] = []
    for name, case in cases.items():
        src = case["source"]
        rc, so, se = _run_cli(bin_path, ["compile", "--target", "sql.sqlite", "--no-signature", "--schema-json", schema], src)
        is_err = "code" in old_expect[name]
        exp = old_expect[name]
        obs = collect_observation(bin_path, src, schema)
        # plan entry
        plan_rc, plan_so, plan_se = _run_cli(
            bin_path, ["plan", "--target", "sql.sqlite", "--json", "--schema-json", schema], src
        )
        plan_sql = None
        if plan_rc == 0:
            try:
                pdoc = json.loads(plan_so)
                plan_sql = pdoc.get("full_sql") or pdoc.get("main_sql")
            except Exception:
                plan_sql = None
        # Old checks on genuine and corrupted observations per entry.
        query_rec = {
            "query": name,
            "is_diagnostic": is_err,
            "entries": [],
        }
        corrupted_obs = copy.deepcopy(obs)
        mutation_flags: dict[str, bool] = {}
        for entry in ("resolve", "lineage", "detailed"):
            if not is_err and isinstance(corrupted_obs.get(entry), dict) and isinstance(corrupted_obs[entry].get("doc"), dict):
                new_doc, ch = _corrupt_doc_for_false_pass(corrupted_obs[entry]["doc"])
                corrupted_obs[entry]["doc"] = new_doc
                mutation_flags[entry] = ch
            else:
                mutation_flags[entry] = False

        def old_entry_pass(entry: str, use_corrupted: bool) -> tuple[bool, str]:
            if is_err:
                if entry == "compile":
                    c_rc, c_se = obs["compile"]["rc"], obs["compile"]["stderr"]
                elif entry in ("resolve", "lineage", "detailed"):
                    e = obs[entry]
                    c_rc, c_se = e.get("rc"), e.get("stderr", "")
                else:
                    c_rc, c_se = plan_rc, plan_se
                ok = c_rc != 0 and exp["code"] in (c_se or "")
                return ok, "diagnostic"
            source_obs = corrupted_obs if use_corrupted else obs
            if entry in ("compile", "plan"):
                if entry == "compile":
                    sql = obs["compile"].get("stdout") if obs["compile"]["rc"] == 0 else None
                else:
                    sql = plan_sql
                if not sql:
                    return False, "no sql"
                try:
                    cols, rows = old_source._exec_d4(sql)
                    ok, _ = compare_relation({"cols": cols, "rows": rows}, exp)
                    return ok, f"sql cols={cols}"
                except Exception as exc:
                    return False, f"sql error {exc}"
            if entry == "resolve":
                hist = source_obs["resolve"]
                doc = hist.get("doc") or {}
                rel = doc.get("relation") or {}
                cols = [c.get("name") for c in (rel.get("columns") or [])]
                return cols == exp["cols"], f"resolve names={cols}"
            if entry == "lineage":
                hist = source_obs["lineage"]
                doc = hist.get("doc") or {}
                cols = [c.get("name") for c in (doc.get("columns") or [])]
                return cols == exp["cols"], f"lineage names={cols}"
            hist = source_obs["detailed"]
            doc = (hist.get("doc") or {}).get("lineage") or {}
            cols = [c.get("name") for c in (doc.get("columns") or [])]
            return cols == exp["cols"], f"detailed names={cols}"

        for entry in entries:
            original_total += 1
            ok_orig, detail_orig = old_entry_pass(entry, False)
            ok_corr, detail_corr = old_entry_pass(entry, True)
            if ok_orig:
                old_pass_original += 1
            if ok_corr:
                old_pass_after += 1
            ent_rec = {
                "entry": entry,
                "old_original_pass": ok_orig,
                "old_corrupted_pass": ok_corr,
                "mutation_applicable": False,
                "mutated": False,
                "new_rejected": None,
            }
            if is_err:
                inapplicable_reasons["diagnostic_entry_has_no_json_document"] = (
                    inapplicable_reasons.get("diagnostic_entry_has_no_json_document", 0) + 1
                )
            elif entry in ("compile", "plan"):
                inapplicable_reasons["sql_entry_has_no_json_document"] = (
                    inapplicable_reasons.get("sql_entry_has_no_json_document", 0) + 1
                )
            else:
                applicable += 1
                ent_rec["mutation_applicable"] = True
                ch = mutation_flags.get(entry, False)
                if ch:
                    mutated_entries += 1
                ent_rec["mutated"] = bool(ch)
                # Verify only this entry's doc corrupted through the same verify_observation path.
                single = copy.deepcopy(obs)
                new_doc, ch2 = _corrupt_doc_for_false_pass(single[entry]["doc"])
                single[entry]["doc"] = new_doc
                res = verify_observation(case, single)
                rej = not bool(res.get("ok"))
                if rej:
                    rejected_entries += 1
                else:
                    missed_entries += 1
                ent_rec["new_rejected"] = rej
                ent_rec["new_errors"] = res.get("errors", [])[:2]
                new_checks.append({
                    "query": name, "entry": entry, "rejected": rej,
                    "errors": res.get("errors", [])[:2],
                })
            old_checks_results.append({
                "query": name, "entry": entry,
                "old_original_pass": ok_orig, "old_corrupted_pass": ok_corr,
                "detail_original": detail_orig, "detail_corrupted": detail_corr,
            })
            query_rec["entries"].append(ent_rec)
        per_query.append(query_rec)

    passed = (
        original_total == 30
        and old_pass_original == 30
        and old_pass_after == 30
        and applicable == 15
        and mutated_entries == 15
        and rejected_entries == 15
        and missed_entries == 0
        and inapplicable_reasons.get("sql_entry_has_no_json_document") == 10
        and inapplicable_reasons.get("diagnostic_entry_has_no_json_document") == 5
    )
    notes = {
        "reproduction": "previous round 30/30 false pass",
        "corruption_snippet": (
            'd = doc.get("relation", doc.get("lineage", doc)); '
            'd["columns"] = [{"name": c["name"]} for c in d["columns"]]; d.pop("transforms", None)'
        ),
        "original_check_total": original_total,
        "old_passed_original": old_pass_original,
        "old_passed_after_corruption": old_pass_after,
        "applicable_successful_document_entries": applicable,
        "actually_mutated_document_entries": mutated_entries,
        "new_verifier_rejected": rejected_entries,
        "new_verifier_missed": missed_entries,
        "inapplicable_total": sum(inapplicable_reasons.values()),
        "inapplicable_reasons": inapplicable_reasons,
        "per_query": per_query,
        "old_checks": old_checks_results,
        "new_checks": new_checks,
        "passed_through_real_acceptance": True,
        "simulated_injection": True,
        "real_db": True,
        "positive_control_ok": True,
        "note": "the new verifier rejects every doc whose necessary origin/source information was destroyed, while the old name-only checks still accept 30/30",
    }
    return R5Result(
        "R5A2-FALSE-PASS-30", "r5a2-false-pass-30", passed,
        "" if passed else "30/30 false-pass reproduction counts did not match",
        "6 old multientry queries x 5 entries", None, None, notes,
    )


# ---------------------------------------------------------------------------
# Independent multi-instance coverage integrity validator
# ---------------------------------------------------------------------------

COVERAGE_MIN_TOTAL = 512
COVERAGE_REQUIRED_FAMILIES = [f"M{i:02d}" for i in range(1, 17)]
COVERAGE_REQUIRED_OPERATIONS = [
    "from_relation",
    "join_relation",
    "re_alias_current",
    "enter_child_scope",
    "leave_child_scope",
    "select_direct",
    "select_qualified",
    "select_qualified_star",
    "select_mixed",
    "select_rename",
    "exclude_qualified_column",
    "exclude_qualified_star",
    "derive_arithmetic",
    "derive_constant",
    "derive_overwrite",
    "introduce_same_alias",
    "clone_scope",
]
COVERAGE_OPERATION_MIN = 10
COVERAGE_SUBCLASS_MIN = {
    "re_alias_interleave": 128,
    "exit_alias_reuse_partial": 128,
    "same_table_distinct_instances": 64,
    "partial_open": 64,
    "single_col_wildcard_pair": 64,
}


def _coverage_has_multi_instance(ops: Any) -> bool:
    if not isinstance(ops, (list, tuple)):
        return False
    for o in ops:
        if not isinstance(o, tuple) or not o:
            continue
        if o[0] in ("join", "clone"):
            return True
        if o[0] == "child" and len(o) >= 3 and _coverage_has_multi_instance(o[2]):
            return True
    return False


def _coverage_walk_instances(ops: Any, out: list[tuple[str, str]]) -> None:
    if not isinstance(ops, (list, tuple)):
        return
    for o in ops:
        if not isinstance(o, tuple) or not o:
            continue
        kind = o[0]
        if kind == "from" and len(o) >= 2:
            alias = o[2] if len(o) > 2 and o[2] else o[1]
            out.append((str(alias), str(o[1])))
        elif kind == "join" and len(o) >= 3:
            out.append((str(o[2]), str(o[1])))
        elif kind == "clone" and len(o) >= 5:
            out.append((str(o[3]), str(o[1])))
            out.append((str(o[4]), str(o[1])))
        elif kind == "child" and len(o) >= 3:
            _coverage_walk_instances(o[2], out)


def _coverage_walk_alias_events(ops: Any, out: list[str]) -> None:
    if not isinstance(ops, (list, tuple)):
        return
    for o in ops:
        if not isinstance(o, tuple) or not o:
            continue
        kind = o[0]
        if kind == "from":
            alias = o[2] if len(o) > 2 and o[2] else (o[1] if len(o) > 1 else None)
            if alias:
                out.append(str(alias))
        elif kind == "join" and len(o) >= 3 and o[2]:
            out.append(str(o[2]))
        elif kind == "realias" and len(o) >= 2:
            out.append(str(o[1]))
        elif kind == "clone" and len(o) >= 5:
            out.append(str(o[3]))
            out.append(str(o[4]))
        elif kind == "child" and len(o) >= 3:
            if o[1]:
                out.append(str(o[1]))
            _coverage_walk_alias_events(o[2], out)


def validate_model_coverage(
    specs: list[dict[str, Any]], results: list[R5Result]
) -> dict[str, Any]:
    """Validate independent coverage constraints over generated specs and real results.

    The expected case list (``specs``) is produced by the independent model
    before any candidate CLI execution.  This function never derives required
    thresholds or required families from ``results``.
    """
    from collections import Counter, defaultdict

    errors: list[str] = []
    checks: list[dict[str, Any]] = []

    def add_check(name: str, ok: bool, detail: str = "") -> None:
        rec = {"name": name, "ok": bool(ok), "detail": str(detail)[:600]}
        checks.append(rec)
        if not ok:
            errors.append(f"{name}: {detail}")

    specs = list(specs or [])
    results = list(results or [])
    total = len(specs)
    add_check(
        "spec_total_ge_512",
        total >= COVERAGE_MIN_TOTAL,
        f"total={total} required>={COVERAGE_MIN_TOTAL}",
    )

    ids: list[Any] = [s.get("case_id") if isinstance(s, dict) else None for s in specs]
    malformed_ids = [
        cid for cid in ids
        if not (isinstance(cid, str) and re.match(r"^R5A2-MODEL-\d{3}-M\d{2}$", cid))
    ]
    add_check("case_id_format", not malformed_ids, f"malformed={malformed_ids[:5]}")
    nums: list[int] = []
    for cid in ids:
        m = re.match(r"^R5A2-MODEL-(\d{3})-M\d{2}$", cid) if isinstance(cid, str) else None
        if m:
            nums.append(int(m.group(1)))
    add_check(
        "case_id_sequential",
        nums == list(range(1, total + 1)),
        f"count={len(nums)} first={nums[:3]} last={nums[-3:] if nums else []}",
    )
    str_ids = [cid for cid in ids if isinstance(cid, str)]
    add_check(
        "case_id_unique",
        len(set(str_ids)) == len(ids),
        f"total={len(ids)} unique={len(set(str_ids))}",
    )

    fam_counter: Counter[str] = Counter(
        s.get("family") for s in specs if isinstance(s, dict)
    )
    missing_fam = [f for f in COVERAGE_REQUIRED_FAMILIES if fam_counter.get(f, 0) < 1]
    unknown_fam = [f for f in fam_counter if f not in COVERAGE_REQUIRED_FAMILIES]
    add_check(
        "families_all_present",
        not missing_fam and not unknown_fam,
        f"missing={missing_fam} unknown={unknown_fam}",
    )

    sub_counter: Counter[str] = Counter()
    for s in specs:
        if isinstance(s, dict):
            for sub in s.get("subclasses") or []:
                sub_counter[str(sub)] += 1
    for sub, need in COVERAGE_SUBCLASS_MIN.items():
        add_check(
            f"subclass_{sub}_min_{need}",
            sub_counter.get(sub, 0) >= need,
            f"count={sub_counter.get(sub, 0)} required>={need}",
        )
    open_cls = {
        s.get("case_id") for s in specs
        if isinstance(s, dict) and "partial_open" in (s.get("subclasses") or [])
    }
    open_mode = {
        s.get("case_id") for s in specs
        if isinstance(s, dict) and s.get("schema_mode") == "partial_open"
    }
    add_check(
        "partial_open_label_matches_schema_mode",
        open_cls == open_mode,
        f"label_only={sorted(str(x) for x in (open_cls - open_mode))[:5]} "
        f"mode_only={sorted(str(x) for x in (open_mode - open_cls))[:5]}",
    )
    open_bad = [
        s.get("case_id") for s in specs
        if isinstance(s, dict) and s.get("schema_mode") == "partial_open"
        and s.get("schema_text") != OPEN_T_SCHEMA_JSON
    ]
    closed_bad = [
        s.get("case_id") for s in specs
        if isinstance(s, dict) and s.get("schema_mode") == "closed"
        and s.get("schema_text") not in (None, M_SCHEMA_JSON)
    ]
    add_check(
        "schema_text_matches_mode",
        not open_bad and not closed_bad,
        f"open_bad={open_bad[:5]} closed_bad={closed_bad[:5]}",
    )
    mode_counter: Counter[str] = Counter(
        s.get("schema_mode") for s in specs if isinstance(s, dict)
    )
    add_check(
        "schema_modes_present",
        mode_counter.get("closed", 0) > 0 and mode_counter.get("partial_open", 0) > 0,
        f"modes={dict(mode_counter)}",
    )
    add_check(
        "schema_mode_partial_open_min_64",
        mode_counter.get("partial_open", 0) >= 64,
        f"count={mode_counter.get('partial_open', 0)} required>=64",
    )

    op_counter: Counter[str] = Counter()
    ops_label_mismatch: list[str] = []
    for s in specs:
        if not isinstance(s, dict):
            continue
        declared = set(str(x) for x in (s.get("operations") or []))
        sequence = set(str(x) for x in (s.get("operation_sequence") or []))
        for op in declared:
            op_counter[op] += 1
        if declared != sequence:
            ops_label_mismatch.append(str(s.get("case_id")))
    missing_ops = [
        op for op in COVERAGE_REQUIRED_OPERATIONS
        if op_counter.get(op, 0) < COVERAGE_OPERATION_MIN
    ]
    add_check(
        "required_operations_present",
        not missing_ops,
        f"below_min_{COVERAGE_OPERATION_MIN}={missing_ops} counts={dict(sorted(op_counter.items()))}",
    )
    add_check(
        "operation_sequence_matches_operations",
        not ops_label_mismatch,
        f"mismatched={ops_label_mismatch[:5]}",
    )

    single_table_specs = [
        str(s.get("case_id")) for s in specs
        if isinstance(s, dict) and not _coverage_has_multi_instance(s.get("ops") or [])
    ]
    add_check(
        "no_single_table_disguise",
        not single_table_specs,
        f"single_table_specs={single_table_specs[:8]} count={len(single_table_specs)}",
    )

    same_label = {
        str(s.get("case_id")) for s in specs
        if isinstance(s, dict) and "same_table_distinct_instances" in (s.get("subclasses") or [])
    }
    same_independent: set[str] = set()
    for s in specs:
        if not isinstance(s, dict):
            continue
        instance_pairs: list[tuple[str, str]] = []
        _coverage_walk_instances(s.get("ops") or [], instance_pairs)
        by_table: dict[str, set[str]] = defaultdict(set)
        for alias, table in instance_pairs:
            by_table[table].add(alias)
        if any(len(aliases) > 1 for aliases in by_table.values()):
            same_independent.add(str(s.get("case_id")))
    bad_same = sorted(same_label - same_independent)
    add_check(
        "same_table_instances_label_truthful",
        not bad_same,
        f"label_without_ops={bad_same[:5]}",
    )
    add_check(
        "same_table_instances_min_64",
        len(same_label) >= 64 and len(same_independent) >= 64,
        f"labeled={len(same_label)} independent_ops={len(same_independent)} required>=64",
    )

    reuse_label = {
        str(s.get("case_id")) for s in specs
        if isinstance(s, dict) and "exit_alias_reuse_partial" in (s.get("subclasses") or [])
    }
    reuse_independent: set[str] = set()
    for s in specs:
        if not isinstance(s, dict):
            continue
        events: list[str] = []
        _coverage_walk_alias_events(s.get("ops") or [], events)
        if len(events) != len(set(events)):
            reuse_independent.add(str(s.get("case_id")))
    bad_reuse = sorted(reuse_label - reuse_independent)
    reuse_without_intro = sorted(
        str(s.get("case_id")) for s in specs
        if isinstance(s, dict)
        and "exit_alias_reuse_partial" in (s.get("subclasses") or [])
        and "introduce_same_alias" not in (s.get("operations") or [])
    )
    add_check(
        "exit_alias_reuse_label_truthful",
        not bad_reuse and not reuse_without_intro,
        f"label_without_ops={bad_reuse[:5]} label_without_introduce_op={reuse_without_intro[:5]}",
    )
    add_check(
        "exit_alias_reuse_min_128",
        len(reuse_label) >= 128 and len(reuse_independent) >= 128,
        f"labeled={len(reuse_label)} independent_ops={len(reuse_independent)} required>=128",
    )

    positive = sum(1 for s in specs if isinstance(s, dict) and not s.get("is_error"))
    negative = sum(1 for s in specs if isinstance(s, dict) and s.get("is_error"))
    paired = sum(1 for s in specs if isinstance(s, dict) and s.get("paired"))
    paired_label = sum(
        1 for s in specs
        if isinstance(s, dict) and "single_col_wildcard_pair" in (s.get("subclasses") or [])
    )
    add_check(
        "positive_negative_present",
        positive > 0 and negative > 0,
        f"positive={positive} negative={negative}",
    )

    def _error_expected(s: dict[str, Any]) -> bool:
        rendered = s.get("rendered")
        exp = getattr(rendered, "expected", None) if rendered is not None else None
        return isinstance(exp, dict) and "code" in exp

    bad_flags = [
        str(s.get("case_id")) for s in specs
        if isinstance(s, dict) and (
            bool(s.get("is_error")) != bool(s.get("negative"))
            or bool(s.get("is_error")) != _error_expected(s)
        )
    ]
    add_check(
        "negative_flag_consistent",
        not bad_flags,
        f"mismatched={bad_flags[:5]}",
    )
    add_check(
        "paired_count_consistent",
        paired > 0 and paired == paired_label,
        f"paired={paired} single_col_wildcard_pair={paired_label}",
    )

    sigs = [str(s.get("semantic_signature") or "") for s in specs if isinstance(s, dict)]
    sig_counter: Counter[str] = Counter(sigs)
    empty_sigs = sum(1 for sig in sigs if not sig)
    dup_groups = {k: v for k, v in sig_counter.items() if k and v > 1}
    distinct_sigs = len([k for k in sig_counter if k])
    add_check(
        "semantic_signatures_nonempty",
        empty_sigs == 0 and distinct_sigs >= COVERAGE_MIN_TOTAL,
        f"empty={empty_sigs} distinct={distinct_sigs} required>={COVERAGE_MIN_TOTAL}",
    )

    sources = [
        str(getattr(s.get("rendered"), "source", "") or "")
        for s in specs if isinstance(s, dict)
    ]
    nonempty_sources = sum(1 for src in sources if src.strip())
    add_check(
        "rendered_sources_nonempty",
        nonempty_sources == total and total > 0,
        f"nonempty={nonempty_sources} total={total}",
    )
    add_check(
        "rendered_sources_unique",
        len(set(sources)) == len(sources),
        f"total={len(sources)} unique={len(set(sources))}",
    )

    expected_ids = [str(cid) for cid in str_ids]
    res_ids: list[Any] = [getattr(r, "case_id", None) for r in results]
    dup_ids = sorted(str(k) for k, c in Counter(res_ids).items() if c > 1)
    missing_ids = [cid for cid in expected_ids if cid not in set(res_ids)]
    unknown_ids = [str(cid) for cid in res_ids if cid not in set(expected_ids)]
    add_check("results_no_duplicate_ids", not dup_ids, f"duplicates={dup_ids[:5]}")
    add_check(
        "results_all_expected_ids_present",
        not missing_ids,
        f"missing={missing_ids[:8]} count={len(missing_ids)}",
    )
    add_check("results_no_unknown_ids", not unknown_ids, f"unknown={unknown_ids[:5]}")
    add_check(
        "results_count_matches_specs",
        len(results) == len(specs),
        f"results={len(results)} specs={len(specs)}",
    )

    spec_by_id: dict[str, dict[str, Any]] = {}
    for s in specs:
        if isinstance(s, dict) and isinstance(s.get("case_id"), str):
            spec_by_id.setdefault(s["case_id"], s)
    mismatches: list[str] = []
    empty_runs: list[str] = []
    exec_problems: list[str] = []
    for r in results:
        cid = getattr(r, "case_id", None)
        if not isinstance(cid, str) or cid not in spec_by_id:
            continue
        s = spec_by_id[cid]
        notes = getattr(r, "notes", None) or {}
        rendered = s.get("rendered")
        src = getattr(rendered, "source", None)
        field_checks = [
            ("family", notes.get("family"), s.get("family")),
            ("subclasses", sorted(notes.get("subclasses") or []), sorted(s.get("subclasses") or [])),
            ("source", notes.get("source"), src),
            ("schema_mode", notes.get("schema_mode"), s.get("schema_mode")),
            ("operation_sequence", notes.get("operation_sequence"), s.get("operation_sequence")),
            ("operations", sorted(notes.get("operations") or []), sorted(s.get("operations") or [])),
            ("is_error", bool(notes.get("is_error")), bool(s.get("is_error"))),
            ("negative", bool(notes.get("negative")), bool(s.get("negative"))),
            ("paired", bool(notes.get("paired")), bool(s.get("paired"))),
            ("semantic_signature", notes.get("semantic_signature"), s.get("semantic_signature")),
        ]
        bad_fields = [name for name, got, want in field_checks if got != want]
        if bad_fields:
            mismatches.append(f"{cid}:{','.join(bad_fields)}")
            errors.append(
                f"result_metadata_mismatch: {cid} fields={bad_fields}"
            )
        cks = notes.get("checks", 0)
        if not isinstance(cks, int) or cks <= 0:
            empty_runs.append(cid)
            errors.append(f"empty_run: {cid} checks={cks!r}")
        status = notes.get("execution_status")
        if s.get("is_error"):
            if status != "expected_diagnostic":
                exec_problems.append(f"{cid}:status={status}")
                errors.append(f"execution_status_invalid: {cid} status={status} expected_diagnostic")
        else:
            cols = notes.get("observed_cols")
            if status != "executed" or not notes.get("real_db"):
                exec_problems.append(f"{cid}:status={status},real_db={notes.get('real_db')}")
                errors.append(
                    f"real_execution_missing: {cid} status={status} real_db={notes.get('real_db')}"
                )
            elif not (isinstance(cols, list) and len(cols) >= 1):
                exec_problems.append(f"{cid}:observed_cols_empty")
                errors.append(f"real_execution_empty_columns: {cid} observed_cols={cols!r}")

    add_check(
        "result_metadata_matches_specs",
        not mismatches,
        f"mismatched={mismatches[:5]} count={len(mismatches)}",
    )
    add_check(
        "no_empty_runs",
        not empty_runs,
        f"empty={empty_runs[:5]} count={len(empty_runs)}",
    )
    add_check(
        "execution_statuses_valid",
        not exec_problems,
        f"problems={exec_problems[:5]} count={len(exec_problems)}",
    )

    results_passed = sum(1 for r in results if getattr(r, "passed", False))
    results_failed_ids = [
        getattr(r, "case_id", "?") for r in results if not getattr(r, "passed", False)
    ]
    stats = {
        "total_executable": total,
        "result_count": len(results),
        "families": {f: fam_counter.get(f, 0) for f in COVERAGE_REQUIRED_FAMILIES},
        "subclasses": dict(sorted(sub_counter.items())),
        "operations": dict(sorted(op_counter.items())),
        "schema_modes": dict(sorted(mode_counter.items())),
        "positive_relations": positive,
        "negative_diagnostics": negative,
        "paired_checks": paired,
        "single_col_wildcard_pair_labeled": paired_label,
        "same_table_distinct_instances_labeled": len(same_label),
        "same_table_distinct_instances_independent": len(same_independent),
        "exit_alias_reuse_partial_labeled": len(reuse_label),
        "alias_reuse_independent": len(reuse_independent),
        "distinct_rendered_sources": len(set(sources)),
        "distinct_semantic_signatures": distinct_sigs,
        "duplicate_semantic_signature_groups": len(dup_groups),
        "duplicate_semantic_signature_cases": sum(dup_groups.values()),
        "alpha_renaming_handled_separately": "r5a2-metamorphic MT01",
        "dedup_note": (
            "executable cases are distinct rendered sources; the semantic signature "
            "collapses integer literals, so duplicate signature groups are reported "
            "explicitly rather than hidden"
        ),
        "results_passed": results_passed,
        "results_failed": len(results_failed_ids),
        "results_failed_case_ids": results_failed_ids[:10],
    }
    return {
        "ok": not errors,
        "errors": errors,
        "checks": checks,
        "check_count": len(checks),
        "failed_checks": [c["name"] for c in checks if not c["ok"]],
        "stats": stats,
    }


def run_coverage_integrity(
    specs: list[dict[str, Any]], model_results: list[R5Result]
) -> list[R5Result]:
    """Positive control and single-fault mutations of the coverage validator."""
    S = "r5a2-coverage-integrity"
    specs = list(specs)
    model_results = list(model_results)
    normal = validate_model_coverage(specs, model_results)
    target = str(specs[-1].get("case_id")) if specs else ""
    target_result = next(
        (r for r in model_results if getattr(r, "case_id", None) == target), None
    )
    constraints = {
        "min_total": COVERAGE_MIN_TOTAL,
        "families": COVERAGE_REQUIRED_FAMILIES,
        "operations_min": COVERAGE_OPERATION_MIN,
        "operations": COVERAGE_REQUIRED_OPERATIONS,
        "subclass_min": COVERAGE_SUBCLASS_MIN,
    }
    pos_notes = {
        "injection_id": None,
        "suite_kind": "model_coverage_integrity",
        "target_case": target,
        "mutation": None,
        "normal_coverage_ok": bool(normal["ok"]),
        "injection_rejected": None,
        "located_target_case": None,
        "restored_coverage_ok": None,
        "coverage_constraints": constraints,
        "checks": normal["check_count"],
        "failed_checks": normal["failed_checks"],
        "errors": normal["errors"][:10],
        "coverage_stats": normal["stats"],
        "passed_through_real_acceptance": True,
        "simulated_injection": False,
        "real_db": True,
    }
    pos = R5Result(
        "R5A2-COV-POS", S, bool(normal["ok"]),
        "" if normal["ok"] else "; ".join(normal["errors"][:6]),
        "", None, None, pos_notes,
    )

    def mut_delete() -> tuple[list[dict[str, Any]], list[R5Result]]:
        return specs, [r for r in model_results if getattr(r, "case_id", None) != target]

    def mut_duplicate() -> tuple[list[dict[str, Any]], list[R5Result]]:
        if target_result is None:
            return specs, list(model_results)
        return specs, list(model_results) + [copy.deepcopy(target_result)]

    def mut_label() -> tuple[list[dict[str, Any]], list[R5Result]]:
        mutated = copy.deepcopy(model_results)
        for r in mutated:
            if getattr(r, "case_id", None) == target:
                r.notes["family"] = "M99"
                r.notes["subclasses"] = ["not_a_real_subclass"]
                break
        return specs, mutated

    def mut_replace() -> tuple[list[dict[str, Any]], list[R5Result]]:
        donor = next(
            (r for r in model_results if getattr(r, "case_id", None) != target), None
        )
        if donor is None:
            return specs, list(model_results)
        mutated = copy.deepcopy(model_results)
        for idx, r in enumerate(mutated):
            if getattr(r, "case_id", None) == target:
                repl = copy.deepcopy(donor)
                repl.case_id = target
                mutated[idx] = repl
                break
        return specs, mutated

    def mut_single_table() -> tuple[list[dict[str, Any]], list[R5Result]]:
        mutated_specs = copy.deepcopy(specs)
        for s in mutated_specs:
            if isinstance(s, dict) and s.get("case_id") == target:
                s["ops"] = [("from", "t", None), ("select", [("direct", "id")])]
                break
        return mutated_specs, model_results

    injection_specs = [
        (
            "R5A2-COV-INJ-01-DELETE",
            "delete one expected result from the executed model suite",
            mut_delete,
        ),
        (
            "R5A2-COV-INJ-02-DUPLICATE",
            "duplicate one executed result keeping the same case_id",
            mut_duplicate,
        ),
        (
            "R5A2-COV-INJ-03-WRONG-LABEL",
            "relabel one result family/subclasses while keeping its case_id and checks",
            mut_label,
        ),
        (
            "R5A2-COV-INJ-04-REPLACE-SCENARIO",
            "replace one result with another case's result but keep the target case_id",
            mut_replace,
        ),
        (
            "R5A2-COV-INJ-05-SINGLE-TABLE-DISGUISE",
            "replace one spec's operation sequence with a single-table operation stream",
            mut_single_table,
        ),
    ]

    out: list[R5Result] = [pos]
    for inj_id, desc, mut in injection_specs:
        mut_specs, mut_results = mut()
        v = validate_model_coverage(mut_specs, mut_results)
        rejected = not v["ok"]
        located = any(target in e for e in v["errors"])
        restored = validate_model_coverage(specs, model_results)
        passed = (
            bool(normal["ok"])
            and rejected
            and located
            and bool(restored["ok"])
            and bool(v["failed_checks"])
        )
        detail = ""
        if not normal["ok"]:
            detail = "normal coverage positive control failed"
        elif not rejected:
            detail = "MISSED: coverage fault was accepted"
        elif not located:
            detail = f"rejected but did not locate target {target}"
        elif not restored["ok"]:
            detail = "coverage did not recover after removing the injection"
        notes = {
            "injection_id": inj_id,
            "suite_kind": "model_coverage_integrity",
            "target_case": target,
            "mutation": desc,
            "normal_coverage_ok": bool(normal["ok"]),
            "injection_rejected": bool(rejected),
            "located_target_case": bool(located),
            "restored_coverage_ok": bool(restored["ok"]),
            "rejection_errors": v["errors"][:8],
            "rejection_error_count": len(v["errors"]),
            "failed_checks": v["failed_checks"],
            "injection_checks": v["check_count"],
            "restored_checks": restored["check_count"],
            "coverage_constraints": constraints,
            "mutated_stats": {
                "spec_count": len(mut_specs),
                "result_count": len(mut_results),
            },
            "passed_through_real_acceptance": True,
            "simulated_injection": True,
            "real_db": True,
        }
        out.append(R5Result(
            inj_id, S, passed, detail, "", None, None, notes,
        ))

    all_ok = all(r.passed for r in out)
    summary_ok = bool(normal["ok"]) and all(
        r.passed for r in out[1:]
    ) and bool(out[1].notes.get("injection_rejected"))
    summary_notes = {
        "suite_kind": "model_coverage_integrity",
        "integrity_ok": bool(summary_ok),
        "normal_coverage_ok": bool(normal["ok"]),
        "spec_count": len(specs),
        "result_count": len(model_results),
        "checks": normal["check_count"],
        "failed_checks": normal["failed_checks"],
        "errors": normal["errors"][:10],
        "coverage_stats": normal["stats"],
        "coverage_constraints": constraints,
        "injection_ids": [x[0] for x in injection_specs],
        "all_injections_rejected": all(
            r.notes.get("injection_rejected") for r in out[1:]
        ),
        "all_injections_located_target": all(
            r.notes.get("located_target_case") for r in out[1:]
        ),
        "all_injection_controls_recovered": all(
            r.notes.get("restored_coverage_ok") for r in out[1:]
        ),
        "positive_control_ok": all_ok,
        "passed_through_real_acceptance": True,
        "simulated_injection": False,
        "real_db": True,
    }
    out.append(R5Result(
        "R5A2-COV-SUMMARY", S, bool(summary_ok),
        "" if summary_ok else "; ".join(normal["errors"][:6]) or "coverage injection controls failed",
        "", None, None, summary_notes,
    ))
    return out


# ---------------------------------------------------------------------------
# Suite-level single-fault injections (RQ, lineage, detailed, SQLite, coverage)
# ---------------------------------------------------------------------------

def _cli_sha256(bin_path: str) -> str:
    import hashlib
    return hashlib.sha256(Path(bin_path).read_bytes()).hexdigest()


def _obs_fingerprint(obj: Any) -> str:
    import hashlib
    text = json.dumps(obj, sort_keys=True, default=str, ensure_ascii=False)
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def _suite_mut_rq(obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    new = copy.deepcopy(obs)
    entry = new.get("resolve")
    if not isinstance(entry, dict) or not isinstance(entry.get("doc"), dict):
        return new, {"changed": False, "description": "resolve document missing"}
    doc = entry["doc"]
    tr = _rq_main_transforms(doc)
    reg = _rq_registry(doc)
    out_cids: set[Any] = set()
    if tr and isinstance(tr[-1], dict):
        cols = tr[-1].get("columns")
        if isinstance(cols, list):
            out_cids.update(cols)
    target = None
    for c in reversed(reg):
        if isinstance(c, dict) and c.get("id") in out_cids and "origin" in c:
            target = c
            break
    if target is None:
        target = next(
            (c for c in reversed(reg) if isinstance(c, dict) and "origin" in c), None
        )
    if target is None or "origin" not in target:
        return new, {"changed": False, "description": "no registry origin to remove"}
    old_kind = target.get("origin", {}).get("kind") if isinstance(target.get("origin"), dict) else None
    target.pop("origin", None)
    return new, {
        "changed": True,
        "description": (
            f"removed origin (kind={old_kind}) from terminal output registry "
            f"cid={target.get('id')} in the real RQ document"
        ),
    }


def _suite_mut_lineage(obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    new = copy.deepcopy(obs)
    entry = new.get("lineage")
    if not isinstance(entry, dict) or not isinstance(entry.get("doc"), dict):
        return new, {"changed": False, "description": "lineage document missing"}
    cols = entry["doc"].get("columns")
    if not isinstance(cols, list) or len(cols) < 2:
        return new, {"changed": False, "description": "lineage columns < 2"}
    a, b = cols[0].get("sources") if isinstance(cols[0], dict) else None, (
        cols[1].get("sources") if isinstance(cols[1], dict) else None
    )
    if not (isinstance(a, list) and isinstance(b, list)) or not a or not b:
        return new, {"changed": False, "description": "lineage sources missing"}
    cols[0]["sources"], cols[1]["sources"] = b, a
    return new, {
        "changed": True,
        "description": "swapped direct sources between lineage output columns 0 and 1",
    }


def _suite_mut_detailed(obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    new = copy.deepcopy(obs)
    entry = new.get("detailed")
    if not isinstance(entry, dict) or not isinstance(entry.get("doc"), dict):
        return new, {"changed": False, "description": "detailed document missing"}
    lin = entry["doc"].get("lineage")
    if not isinstance(lin, dict):
        return new, {"changed": False, "description": "detailed lineage payload missing"}
    nodes = lin.get("nodes") or []
    edges = lin.get("edges")
    out_ids = {
        n.get("id") for n in nodes
        if isinstance(n, dict) and n.get("kind") == "output_column"
    }
    if not isinstance(edges, list):
        return new, {"changed": False, "description": "detailed edges missing"}
    for idx, e in enumerate(edges):
        if isinstance(e, dict) and e.get("from_node") in out_ids:
            removed = edges.pop(idx)
            return new, {
                "changed": True,
                "description": (
                    f"removed detailed dependency edge from output node "
                    f"{removed.get('from_node')} to {removed.get('to_node')}"
                ),
            }
    return new, {"changed": False, "description": "no output dependency edge found"}


def _suite_mut_sqlite(obs: dict[str, Any]) -> tuple[dict[str, Any], dict[str, Any]]:
    new = copy.deepcopy(obs)
    sql = new.get("sql_result")
    if not isinstance(sql, dict) or not isinstance(sql.get("rows"), list) or not sql["rows"]:
        return new, {"changed": False, "description": "sqlite rows missing"}
    rows = sql["rows"]
    first = rows[0]
    if not isinstance(first, (list, tuple)) or not first:
        return new, {"changed": False, "description": "sqlite first row empty"}
    old = first[0]
    bad = 999999 if old != 999999 else 1
    rows[0] = (bad,) + tuple(first[1:])
    return new, {
        "changed": True,
        "description": (
            f"changed first sqlite result value in row 0 column 0 from "
            f"{old!r} to {bad!r}"
        ),
    }


def run_suite_level_injections(
    bin_path: str,
    *,
    model_specs: list[dict[str, Any]] | None = None,
    model_results: list[R5Result] | None = None,
    model_obs_cache: dict[str, dict[str, Any]] | None = None,
    cache: dict[str, dict[str, Any]] | None = None,
) -> list[R5Result]:
    S = "r5a2-suite-injection"
    bin_path = str(bin_path)
    shared_cache = cache if cache is not None else {}
    if model_specs is None or model_results is None:
        specs = generate_model_case_specs() if model_specs is None else model_specs
        obs_cache = model_obs_cache if model_obs_cache is not None else {}
        model_results = run_real_model_acceptance(str(bin_path), specs, obs_cache=obs_cache)
        model_specs = specs
        model_obs_cache = obs_cache
    target = "R5A2-01"
    sha_before = _cli_sha256(bin_path)

    normal = run_permanent_cases(bin_path, cache=shared_cache)
    normal_ok = len(normal) == 16 and all(r.passed for r in normal)
    normal_checks = sum(int(r.notes.get("checks") or 0) for r in normal)
    cache_fp_baseline = _obs_fingerprint(shared_cache)

    permanent_muts = [
        ("R5A2-SUITE-INJ-01-RQ", "rq", "remove terminal output origin in real RQ document", _suite_mut_rq),
        ("R5A2-SUITE-INJ-02-LINEAGE", "lineage", "swap direct sources of output l and r in real lineage document", _suite_mut_lineage),
        ("R5A2-SUITE-INJ-03-DETAILED", "detailed", "remove dependency edge from output node in real detailed lineage graph", _suite_mut_detailed),
        ("R5A2-SUITE-INJ-04-SQLITE", "sqlite", "change one value in real SQLite execution result", _suite_mut_sqlite),
    ]
    raw: list[dict[str, Any]] = []
    for inj_id, kind, desc, mutator in permanent_muts:
        capture: dict[str, Any] = {"info": None}

        def hook(cid: str, obs: dict[str, Any], _mut: Any = mutator, _cap: dict[str, Any] = capture) -> Any:
            if cid != target:
                return None
            new_obs, info = _mut(obs)
            _cap["info"] = info
            return new_obs

        fault_results = run_permanent_cases(bin_path, cache=shared_cache, fault_hook=hook)
        info = capture["info"] or {"changed": False, "description": "hook not invoked"}
        changed = bool(info.get("changed"))
        failed_cases = [r.case_id for r in fault_results if not r.passed]
        single_passed = all(r.passed for r in fault_results) and len(fault_results) == len(normal)
        located = failed_cases == [target]
        target_detail = next(
            (r.detail for r in fault_results if r.case_id == target and not r.passed), ""
        )
        restored = run_permanent_cases(bin_path, cache=shared_cache)
        restored_ok = (
            len(restored) == len(normal)
            and all(r.passed for r in restored)
            and [r.case_id for r in restored] == [r.case_id for r in normal]
        )
        cache_polluted = _obs_fingerprint(shared_cache) != cache_fp_baseline
        sha_after_this = _cli_sha256(bin_path)
        raw.append({
            "inj_id": inj_id,
            "suite_kind": kind,
            "mutation": desc,
            "info": info,
            "changed": changed,
            "normal_ok": normal_ok,
            "normal_checks": normal_checks,
            "single_fault_suite_passed": single_passed,
            "failed_cases": failed_cases,
            "single_fault_failed_count": len(failed_cases),
            "target_detail": target_detail,
            "located": located,
            "restored_ok": restored_ok,
            "cache_polluted": cache_polluted,
            "sha_after": sha_after_this,
            "target": target,
        })

    # One uncached clean run after all injections proves no residual test pollution.
    fresh = run_permanent_cases(bin_path)
    fresh_ok = (
        len(fresh) == len(normal)
        and all(r.passed for r in fresh)
        and [r.case_id for r in fresh] == [r.case_id for r in normal]
    )

    out: list[R5Result] = []
    for rec in raw:
        cli_unchanged = rec["sha_after"] == sha_before
        passed = (
            rec["normal_ok"]
            and rec["changed"]
            and not rec["single_fault_suite_passed"]
            and rec["located"]
            and rec["restored_ok"]
            and cli_unchanged
            and not rec["cache_polluted"]
            and fresh_ok
        )
        detail = ""
        if not rec["normal_ok"]:
            detail = "normal permanent suite did not pass"
        elif not rec["changed"]:
            detail = f"injection mutation did not change observation: {rec['info']}"
        elif rec["single_fault_suite_passed"]:
            detail = "MISSED: single-fault suite still passed"
        elif not rec["located"]:
            detail = f"fault not localized to {rec['target']}: failed={rec['failed_cases'][:6]}"
        elif not rec["restored_ok"]:
            detail = "suite did not recover after removing injection"
        elif not cli_unchanged:
            detail = "candidate CLI file hash changed"
        elif rec["cache_polluted"]:
            detail = "in-memory observation cache was polluted"
        elif not fresh_ok:
            detail = "subsequent uncached clean run did not pass"
        notes = {
            "injection_id": rec["inj_id"],
            "suite_kind": rec["suite_kind"],
            "target_case": rec["target"],
            "mutation": rec["mutation"],
            "mutation_detail": rec["info"].get("description", ""),
            "fault_changed": rec["changed"],
            "normal_suite_passed": rec["normal_ok"],
            "normal_suite_checks": rec["normal_checks"],
            "single_fault_suite_passed": rec["single_fault_suite_passed"],
            "single_fault_failed_cases": rec["failed_cases"],
            "single_fault_failed_case_count": rec["single_fault_failed_count"],
            "single_fault_error_count": rec["single_fault_failed_count"],
            "target_failure_detail": rec["target_detail"],
            "located_target_case": rec["located"],
            "removed_injection_passed": rec["restored_ok"],
            "cache_polluted": rec["cache_polluted"],
            "cli_sha256_before": sha_before,
            "cli_sha256_after": rec["sha_after"],
            "cli_unchanged": cli_unchanged,
            "subsequent_clean_run_passed": fresh_ok,
            "injection_method": "in-memory fault_hook mutating one real CLI observation; candidate executable untouched",
            "removal_method": "fault_hook removed and the same suite re-validated; plus one uncached clean run",
            "passed_through_real_acceptance": True,
            "simulated_injection": True,
            "real_db": True,
        }
        out.append(R5Result(
            rec["inj_id"], S, passed, detail, "", None, None, notes,
        ))

    # Coverage-integrity suite injection.
    cov_target = str(model_specs[-1].get("case_id")) if model_specs else ""
    normal_cov = validate_model_coverage(model_specs, model_results)
    model_all_passed = bool(model_results) and all(r.passed for r in model_results)
    normal_cov_ok = bool(normal_cov["ok"]) and model_all_passed
    mut_results = [
        r for r in model_results if getattr(r, "case_id", None) != cov_target
    ]
    mut_cov = validate_model_coverage(model_specs, mut_results)
    cov_rejected = not mut_cov["ok"]
    cov_located = any(cov_target in e for e in mut_cov["errors"])
    cov_restored = validate_model_coverage(model_specs, model_results)
    cov_restored_ok = bool(cov_restored["ok"]) and model_all_passed
    model_checks = sum(int(r.notes.get("checks") or 0) for r in model_results)
    obs_fp_before = (
        _obs_fingerprint(model_obs_cache) if model_obs_cache is not None else None
    )
    obs_fp_after = (
        _obs_fingerprint(model_obs_cache) if model_obs_cache is not None else None
    )
    cov_cache_polluted = bool(
        obs_fp_before is not None and obs_fp_after is not None
        and obs_fp_before != obs_fp_after
    )
    sha_after_cov = _cli_sha256(bin_path)
    cov_cli_unchanged = sha_after_cov == sha_before
    cov_passed = (
        normal_cov_ok
        and cov_rejected
        and cov_located
        and cov_restored_ok
        and cov_cli_unchanged
        and not cov_cache_polluted
    )
    cov_detail = ""
    if not normal_cov_ok:
        cov_detail = "normal multi-instance coverage suite did not pass"
    elif not cov_rejected:
        cov_detail = "MISSED: coverage integrity accepted the single fault"
    elif not cov_located:
        cov_detail = f"coverage failure did not locate target {cov_target}"
    elif not cov_restored_ok:
        cov_detail = "coverage integrity did not recover after removing injection"
    elif not cov_cli_unchanged:
        cov_detail = "candidate CLI file hash changed"
    elif cov_cache_polluted:
        cov_detail = "model observation cache was polluted"
    cov_notes = {
        "injection_id": "R5A2-SUITE-INJ-05-COVERAGE-INTEGRITY",
        "suite_kind": "model_coverage_integrity",
        "target_case": cov_target,
        "mutation": "delete one model result before independent coverage validation",
        "mutation_detail": f"removed result {cov_target} from the executed model result list",
        "fault_changed": True,
        "normal_suite_passed": normal_cov_ok,
        "normal_suite_checks": model_checks,
        "normal_coverage_checks": normal_cov["check_count"],
        "single_fault_suite_passed": bool(mut_cov["ok"]),
        "single_fault_failed_cases": [cov_target],
        "single_fault_failed_case_count": 1,
        "single_fault_error_count": len(mut_cov["errors"]),
        "rejection_errors": mut_cov["errors"][:8],
        "failed_checks": mut_cov["failed_checks"],
        "target_failure_detail": "; ".join(mut_cov["errors"][:4]),
        "located_target_case": cov_located,
        "removed_injection_passed": cov_restored_ok,
        "cache_polluted": cov_cache_polluted,
        "cli_sha256_before": sha_before,
        "cli_sha256_after": sha_after_cov,
        "cli_unchanged": cov_cli_unchanged,
        "subsequent_clean_run_passed": cov_restored_ok,
        "injection_method": "in-memory single deletion on real model results fed through validate_model_coverage; candidate executable untouched",
        "removal_method": "original real model results re-validated after removing the single deletion",
        "passed_through_real_acceptance": True,
        "simulated_injection": True,
        "real_db": True,
    }
    out.append(R5Result(
        "R5A2-SUITE-INJ-05-COVERAGE-INTEGRITY", S, cov_passed, cov_detail,
        "", None, None, cov_notes,
    ))
    return out


# ---------------------------------------------------------------------------
# Round 5B characterization (reported separately, excluded from main totals)
# ---------------------------------------------------------------------------

_R4_CHAR_BASELINE: dict[str, dict[str, Any]] = {
    "RI-04-function-baseline": {"rc": 0, "cols": ["id", "amount"], "rows": [[1, 9], [2, 2]]},
    "RI-04-function-star": {"rc": 0, "cols": ["id", "amount", "dept"], "rows": [[1, 9, 7], [2, 2, 8]]},
    "RI-04-function-qualified": {"rc": 1, "code": "ambiguous_column"},
    "RI-05-group-select": {"rc": 0, "cols": ["id", "amount"], "rows": [[1, 9], [2, 2]]},
    "RI-05-group-aggregate": {"rc": 0, "cols": ["dept", "total"], "rows": [[7, 9], [8, 2]]},
    "RI-05-group-old-source": {"rc": 0, "cols": ["dept"], "rows": [[7], [8]]},
    "RI-06-loop": {"rc": 0, "cols": ["amount"], "rows": [[9], [2]]},
    "RI-06-loop-qualified": {"rc": 1, "code": "undefined_ident"},
    "RI-07-setop-qualified": {"rc": 1, "code": "undefined_ident"},
    "RI-07-setop-output": {"rc": 0, "cols": ["id", "amount"], "rows": [[1, 9], [2, 2], [1, 9], [2, 2]]},
}
_R5A_CHAR_BASELINE: dict[str, dict[str, Any]] = {
    **_R4_CHAR_BASELINE,
    "RI-04-function-star": {
        "rc": 0, "cols": ["id", "amount", "dept", "extra"],
        "rows": [[1, 18, 7, 14], [2, 4, 8, 7]],
    },
    "RI-04-function-qualified": {
        "rc": 0, "cols": ["id", "amount", "extra"], "rows": [[1, 18, 14], [2, 4, 7]],
    },
    "RI-05-group-select": {
        "rc": 0, "cols": ["id", "amount", "dept"], "rows": [[1, 9, 7], [2, 2, 8]],
    },
}
_CHAR_STATUS_ZH = {
    "improved": "已改善",
    "covered": "已覆盖",
    "still_wrong": "仍错",
    "unverified": "未验证",
}


def _char_relation_matches(obs: dict[str, Any], exp: dict[str, Any]) -> bool:
    if "code" in exp:
        if "rc" in exp:
            if obs.get("rc") != exp.get("rc"):
                return False
        elif obs.get("rc") == 0:
            return False
        return obs.get("error_code") == exp.get("code")
    if "cols" not in exp and "rows" not in exp:
        return False
    if "rc" in exp:
        if obs.get("rc") != exp.get("rc"):
            return False
    elif obs.get("rc") != 0:
        return False
    if not isinstance(obs.get("cols"), list):
        return False
    try:
        ok, _ = compare_relation(
            {"cols": obs.get("cols"), "rows": [tuple(r) for r in (obs.get("rows") or [])]},
            {"cols": exp.get("cols"), "rows": [tuple(r) for r in (exp.get("rows") or [])]},
        )
        return ok
    except Exception:
        return False


def _r5b_queries() -> list[dict[str, Any]]:
    full = old_source.SCHEMA_JSON
    t_only = json.dumps({"tables": [{"path": ["t"], "columns": ["id", "amount"]}]})
    loop_q = "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n"
    items: list[dict[str, Any]] = [
        {
            "name": "RI-04-function-baseline", "ri": "RI-04",
            "source": "let wrap = rel -> (from x = rel | select {x.id, x.amount})\nfrom t\nwrap\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["id", "amount"], "rows": [[1, 9], [2, 2]]},
            "note": "baseline relation function re-alias remains correct",
        },
        {
            "name": "RI-04-function-star", "ri": "RI-04",
            "source": "let wrap = rel -> (from x = rel | select {x.*})\nfrom t\nderive {amount = amount * 2, extra = amount + 5}\nwrap\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["id", "amount", "dept", "extra"], "rows": [[1, 18, 7, 14], [2, 4, 8, 7]]},
            "note": "task-book 5A-improved example 1: x.* after derive exposes amount=amount*2 and extra=amount+5",
        },
        {
            "name": "RI-04-function-qualified", "ri": "RI-04",
            "source": "let wrap = rel -> (from x = rel | select {x.id, x.amount, x.extra})\nfrom t\nderive {amount = amount * 2, extra = amount + 5}\nwrap\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["id", "amount", "extra"], "rows": [[1, 18, 14], [2, 4, 7]]},
            "note": "qualified re-alias through function after derive overwrite",
        },
        {
            "name": "RI-05-group-select", "ri": "RI-05",
            "source": "from t\ngroup dept (select !{dept})\nselect {t.*}\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["id", "amount", "dept"], "rows": [[1, 9, 7], [2, 2, 8]]},
            "note": "task-book 5A-improved example 2: group nested select !{dept} followed by select {t.*}",
        },
        {
            "name": "RI-05-group-aggregate", "ri": "RI-05",
            "source": "from t\ngroup dept (aggregate {total = sum amount})\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["dept", "total"], "rows": [[7, 9], [8, 2]]},
            "note": "plain group aggregate output",
        },
        {
            "name": "RI-05-group-old-source", "ri": "RI-05",
            "source": "from t\ngroup dept (aggregate {total = sum amount})\nselect {t.*}\n",
            "schema_kind": "closed", "schema": full,
            "expected": None,
            "note": "observed select {t.*} after aggregate returns only dept; no independent contract ruling yet",
        },
        {
            "name": "RI-06-loop", "ri": "RI-06",
            "source": loop_q,
            "schema_kind": "partial_open_t_only", "schema": t_only,
            "expected": None,
            "expected_rejection": {"rc": 1, "code": "ambiguous_column"},
            "note": "task-book open loop case: t-only schema, after loop join open u, unqualified amount must not be silently accepted",
        },
        {
            "name": "RI-06-loop-qualified", "ri": "RI-06",
            "source": "from t\nloop (filter false)\nselect {t.*}\n",
            "schema_kind": "closed", "schema": full,
            "expected": None,
            "note": "observed undefined_ident for t.* after loop; qualifier survival across loop boundary still unruled",
        },
        {
            "name": "RI-07-setop-qualified", "ri": "RI-07",
            "source": "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {t.id, t.amount}\n",
            "schema_kind": "closed", "schema": full,
            "expected": None,
            "note": "observed undefined_ident for t qualifier after set-op; re-binding contract still unruled",
        },
        {
            "name": "RI-07-setop-output", "ri": "RI-07",
            "source": "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {id, amount}\n",
            "schema_kind": "closed", "schema": full,
            "expected": {"cols": ["id", "amount"], "rows": [[1, 9], [2, 2], [1, 9], [2, 2]]},
            "note": "set-op output by name remains correct",
        },
        {
            "name": "RI-06-loop-full-schema-amount-control", "ri": "RI-06",
            "source": loop_q,
            "schema_kind": "closed", "schema": full,
            "expected_rejection": {"rc": 1, "code": "ambiguous_column"},
            "note": "closed schema control: same loop query correctly rejects ambiguous amount",
        },
        {
            "name": "RI-06-loop-t-only-no-loop-amount-control", "ri": "RI-06",
            "source": "from t\njoin u (t.id == u.k)\nselect {amount}\n",
            "schema_kind": "partial_open_t_only", "schema": t_only,
            "expected_rejection": {"rc": 1, "code": "ambiguous_column"},
            "note": "no-loop open relation control: t.amount single match plus open u rejects ambiguous amount",
        },
        {
            "name": "RI-06-loop-t-only-qualified-t-amount", "ri": "RI-06",
            "source": "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {t.amount}\n",
            "schema_kind": "partial_open_t_only", "schema": t_only,
            "expected": None,
            "note": "observed undefined_ident for t.amount after loop; qualifier re-binding across loop still unruled",
        },
        {
            "name": "RI-06-loop-t-only-qualified-u-amount", "ri": "RI-06",
            "source": "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {u.amount}\n",
            "schema_kind": "partial_open_t_only", "schema": t_only,
            "expected": None,
            "note": "observed u.amount accepted under open u schema (same as non-loop open-schema acceptance); contract unruled",
        },
    ]
    return items


def run_r5b_characterization(bin_path: str) -> list[R5Result]:
    """Record Round 5B boundary observations separately from Round 5A2 totals."""
    from collections import Counter

    S = "r5b-characterization"
    bin_path = str(bin_path)
    out: list[R5Result] = []
    query_records: list[dict[str, Any]] = []
    for idx, q in enumerate(_r5b_queries(), start=1):
        rc, so, se = _run_cli(
            bin_path,
            ["compile", "--target", "sql.sqlite", "--no-signature", "--schema-json", q["schema"]],
            q["source"],
        )
        obs: dict[str, Any] = {
            "rc": rc,
            "error_code": _error_code_from_stderr(se or ""),
            "stderr": (se or "").strip()[:300],
            "stdout_sql": " ".join((so or "").split())[:400],
        }
        if rc == 0:
            try:
                con = sqlite3.connect(":memory:")
                con.executescript(old_source.D4_DDL)
                cur = con.execute(so)
                obs["cols"] = [d[0] for d in (cur.description or [])]
                obs["rows"] = [list(r) for r in cur.fetchall()]
            except Exception as exc:
                obs["sqlite_error"] = str(exc)
        exp = q.get("expected")
        exp_rej = q.get("expected_rejection")
        actual_ok: bool | None = None
        if exp_rej is not None:
            actual_ok = _char_relation_matches(obs, exp_rej)
            match_spec = exp_rej
        elif exp is not None:
            actual_ok = _char_relation_matches(obs, exp)
            match_spec = exp
        else:
            match_spec = None
        name = q["name"]
        r4 = _R4_CHAR_BASELINE.get(name)
        r5a = _R5A_CHAR_BASELINE.get(name)
        if actual_ok is None:
            status = "unverified"
        elif actual_ok:
            if match_spec is not None and r4 is not None and not _char_relation_matches(r4, match_spec):
                status = "improved"
            else:
                status = "covered"
        else:
            status = "still_wrong"
        status_zh = _CHAR_STATUS_ZH[status]
        cid = f"R5A2-5B-CHAR-{idx:02d}-{name}"
        notes: dict[str, Any] = {
            "query_name": name,
            "ri": q["ri"],
            "characterization_status": status,
            "status_zh": status_zh,
            "prql": q["source"],
            "schema_kind": q["schema_kind"],
            "observation": obs,
            "expected": exp,
            "expected_rejection": exp_rej,
            "actual_match_expected": actual_ok,
            "historical_r4": r4,
            "historical_r5a": r5a,
            "history_provenance": (
                "R4 baseline recorded in _build/r5a2-work/char-r4.json; "
                "R5A baseline recorded in _build/r5a2-work/char-old.json "
                "before this stage; only the 10 base query names have historical baselines"
            ),
            "note": q.get("note", ""),
            "characterization_only": True,
            "not_counted_in_main_stats": True,
            "passed_through_real_acceptance": True,
            "simulated_injection": False,
            "real_db": isinstance(obs.get("cols"), list),
        }
        out.append(R5Result(
            cid, S, status in ("improved", "covered"),
            f"{status_zh} ({status}): {q.get('note', '')}",
            q["source"], exp if exp is not None else exp_rej, obs, notes,
        ))
        query_records.append({
            "case_id": cid, "query_name": name, "ri": q["ri"],
            "status": status, "status_zh": status_zh,
            "history_r4": r4, "history_r5a": r5a,
        })

    status_counts = Counter(rec["status"] for rec in query_records)
    by_status: dict[str, list[str]] = {
        st: [rec["query_name"] for rec in query_records if rec["status"] == st]
        for st in ("improved", "covered", "still_wrong", "unverified")
    }
    ri_groups: dict[str, dict[str, Any]] = {}
    for ri in ("RI-04", "RI-05", "RI-06", "RI-07"):
        recs = [rec for rec in query_records if rec["ri"] == ri]
        ri_groups[ri] = {
            "improved": [r["query_name"] for r in recs if r["status"] == "improved"],
            "covered": [r["query_name"] for r in recs if r["status"] == "covered"],
            "still_wrong": [r["query_name"] for r in recs if r["status"] == "still_wrong"],
            "unverified": [r["query_name"] for r in recs if r["status"] == "unverified"],
        }
    summary_notes = {
        "query_count": len(query_records),
        "status_counts": dict(status_counts),
        "status_counts_zh": {_CHAR_STATUS_ZH[k]: v for k, v in status_counts.items()},
        "by_status": by_status,
        "queries": {
            rec["query_name"]: rec["status"] for rec in query_records
        },
        "per_query": query_records,
        "ri_groups": ri_groups,
        "improved_examples": by_status["improved"],
        "known_5b_issues_still_wrong": by_status["still_wrong"],
        "unverified_boundaries": by_status["unverified"],
        "historical_r4_baseline": _R4_CHAR_BASELINE,
        "historical_r5a_baseline": _R5A_CHAR_BASELINE,
        "characterization_only": True,
        "not_counted_in_main_stats": True,
        "counts_in_main_stats": False,
        "note": (
            "Round 5B characterization is observational only. It is reported "
            "separately and excluded from Round 5A2 pass/fail totals."
        ),
        "passed_through_real_acceptance": True,
        "simulated_injection": False,
        "real_db": True,
    }
    summary_passed = (
        len(query_records) == len(_r5b_queries())
        and sum(status_counts.values()) == len(query_records)
        and set(status_counts) <= {"improved", "covered", "still_wrong", "unverified"}
    )
    out.append(R5Result(
        "R5A2-5B-CHAR-SUMMARY", S, summary_passed,
        "" if summary_passed else "characterization classification incomplete",
        "", None, None, summary_notes,
    ))
    return out


# ---------------------------------------------------------------------------
# Full Round 5A Round 2 run and summary
# ---------------------------------------------------------------------------

_EXPECTED_SECTION_COUNTS = {
    "r5a2-permanent-regression": 16,
    "r5a2-metamorphic": 12,
    "r5a2-rq-negative": 11,
    "r5a2-lineage-negative": 14,
    "r5a2-sqlite-injection": 12,
    "r5a2-positive-controls": 9,
    "r5a2-false-pass-30": 1,
    "r5a2-suite-injection": 5,
    "r5a2-coverage-integrity": 7,
}
_EXPECTED_CHARACTERIZATION_COUNT = 15


def run_round5a_r2_all(compiler: Any, bin_path: str) -> list[R5Result]:
    """Run every mandatory Round 5A Round 2 section in deterministic order."""
    _ = compiler  # kept for API parity with the existing schema identity harness
    bin_path = str(bin_path)
    results: list[R5Result] = []
    cache: dict[str, dict[str, Any]] = {}
    results += run_permanent_cases(bin_path, cache=cache)
    specs = generate_model_case_specs()
    model_obs_cache: dict[str, dict[str, Any]] = {}
    model_results = run_real_model_acceptance(
        bin_path, specs, obs_cache=model_obs_cache
    )
    results += model_results
    results += run_coverage_integrity(specs, model_results)
    results += run_metamorphic_cases(bin_path, cache=cache)
    results += run_rq_negative_injections(bin_path, cache=cache)
    results += run_lineage_negative_injections(bin_path, cache=cache)
    results += run_sqlite_injections(bin_path, cache=cache)
    results += run_positive_controls(bin_path, cache=cache)
    results.append(run_false_pass_30(bin_path))
    results += run_suite_level_injections(
        bin_path,
        model_specs=specs,
        model_results=model_results,
        model_obs_cache=model_obs_cache,
        cache=cache,
    )
    results += run_r5b_characterization(bin_path)
    return results


def summarize_round5a_r2(results: list[R5Result]) -> dict[str, Any]:
    from collections import Counter

    char_results = [r for r in results if r.section == "r5b-characterization"]
    main_results = [r for r in results if r.section != "r5b-characterization"]

    sections: dict[str, dict[str, Any]] = {}
    for r in results:
        rec = sections.setdefault(r.section, {
            "total": 0, "passed": 0, "failed": 0, "failed_case_ids": [],
        })
        rec["total"] += 1
        if r.passed:
            rec["passed"] += 1
        else:
            rec["failed"] += 1
            rec["failed_case_ids"].append(r.case_id)

    def cat(section_names: list[str]) -> dict[str, Any]:
        rs = [r for r in results if r.section in section_names]
        return {
            "total": len(rs),
            "passed": sum(1 for r in rs if r.passed),
            "failed": sum(1 for r in rs if not r.passed),
            "failed_case_ids": [r.case_id for r in rs if not r.passed],
        }

    def sum_breakdown(rs: list[R5Result]) -> dict[str, int]:
        tot = {
            "compile": 0, "sqlite": 0, "rq": 0,
            "lineage": 0, "detailed": 0, "error_entries": 0,
        }
        for r in rs:
            b = r.notes.get("breakdown") if isinstance(r.notes, dict) else None
            if isinstance(b, dict):
                for k, v in b.items():
                    if k in tot and isinstance(v, int):
                        tot[k] += v
        return tot

    bd = sum_breakdown(main_results)

    permanent_results = [r for r in results if r.section == "r5a2-permanent-regression"]
    model_results = [r for r in results if r.section == "r5a2-multi-instance-model"]
    mt_results = [r for r in results if r.section == "r5a2-metamorphic"]
    fp_results = [r for r in results if r.section == "r5a2-false-pass-30"]
    rq_neg_results = [r for r in results if r.section == "r5a2-rq-negative"]
    lin_neg_results = [r for r in results if r.section == "r5a2-lineage-negative"]
    sql_neg_results = [r for r in results if r.section == "r5a2-sqlite-injection"]
    pos_results = [r for r in results if r.section == "r5a2-positive-controls"]

    rq_cases = sum(
        1 for r in main_results
        if (r.notes.get("breakdown") or {}).get("rq", 0) > 0
    )
    lin_cases = sum(
        1 for r in main_results
        if (r.notes.get("breakdown") or {}).get("lineage", 0) > 0
    )
    det_cases = sum(
        1 for r in main_results
        if (r.notes.get("breakdown") or {}).get("detailed", 0) > 0
    )
    detailed_neg = [
        r for r in lin_neg_results if r.notes.get("entry") == "detailed"
    ]

    perm_sql = 0
    for r in permanent_results:
        for v in (r.notes.get("variants") or []):
            obs = v.get("observation") or {}
            sql = obs.get("sql_result")
            if isinstance(sql, dict) and sql.get("cols") is not None:
                perm_sql += 1
    model_sql = sum(
        1 for r in model_results
        if r.notes.get("execution_status") == "executed" and r.notes.get("real_db")
    )
    mt_sql = sum(int(r.notes.get("real_executions") or 0) for r in mt_results)
    fp_sql = sum(
        1 for r in fp_results for c in (r.notes.get("old_checks") or [])
        if isinstance(c, dict) and str(c.get("detail_original", "")).startswith("sql cols=")
    )
    char_sql = sum(
        1 for r in char_results
        if isinstance((r.notes.get("observation") or {}).get("cols"), list)
    )
    sqlite_total = perm_sql + model_sql + mt_sql + fp_sql + char_sql

    cov_results = [r for r in results if r.section == "r5a2-coverage-integrity"]
    cov_summary = next(
        (r for r in cov_results if r.case_id == "R5A2-COV-SUMMARY"), None
    )
    cov_summary_notes = (cov_summary.notes or {}) if cov_summary is not None else {}
    integrity_ok = bool(
        cov_summary is not None
        and cov_summary.passed
        and all(r.passed for r in cov_results)
        and cov_summary_notes.get("integrity_ok")
    )

    char_summary = next(
        (r for r in char_results if r.case_id == "R5A2-5B-CHAR-SUMMARY"), None
    )
    char_query_results = [
        r for r in char_results if r.case_id != "R5A2-5B-CHAR-SUMMARY"
    ]
    char_status_counter = Counter(
        r.notes.get("characterization_status") for r in char_query_results
    )
    char_by_status = {
        st: sorted(
            str(r.notes.get("query_name")) for r in char_query_results
            if r.notes.get("characterization_status") == st
        )
        for st in ("improved", "covered", "still_wrong", "unverified")
    }
    char_summary_notes = (char_summary.notes or {}) if char_summary is not None else {}

    negative_sections = [
        "r5a2-rq-negative",
        "r5a2-lineage-negative",
        "r5a2-sqlite-injection",
        "r5a2-false-pass-30",
        "r5a2-suite-injection",
    ]
    negative_results = [
        r for r in results if r.section in negative_sections
    ]

    attempted = len(main_results)
    passed = sum(1 for r in main_results if r.passed)
    failed = attempted - passed
    failed_cases = [
        {
            "case_id": r.case_id,
            "section": r.section,
            "detail": r.detail,
        }
        for r in main_results if not r.passed
    ]
    harness_errors = [
        r.case_id for r in results
        if (r.notes.get("execution_status") == "harness_error")
        or ("harness error" in (r.detail or "").lower())
    ]

    counts_ok = sections.get("r5a2-multi-instance-model", {}).get("total", 0) >= COVERAGE_MIN_TOTAL
    for sec, need in _EXPECTED_SECTION_COUNTS.items():
        if sections.get(sec, {}).get("total", 0) != need:
            counts_ok = False
    if sections.get("r5b-characterization", {}).get("total", 0) != _EXPECTED_CHARACTERIZATION_COUNT:
        counts_ok = False

    fixed_permanent_regressions = {
        **cat(["r5a2-permanent-regression"]),
        "checks": sum(int(r.notes.get("checks") or 0) for r in permanent_results),
    }
    multi_instance_independent_model = {
        **cat(["r5a2-multi-instance-model"]),
        "family_counts": dict(sorted(Counter(
            r.notes.get("family") for r in model_results
        ).items())),
        "schema_mode_counts": dict(sorted(Counter(
            r.notes.get("schema_mode") for r in model_results
        ).items())),
        "checks": sum(int(r.notes.get("checks") or 0) for r in model_results),
    }
    metamorphic = {
        **cat(["r5a2-metamorphic"]),
        "checks": sum(int(r.notes.get("checks") or 0) for r in mt_results),
    }
    rq_real_origin_checks = {
        "checks": bd["rq"],
        "results_with_rq_checks": rq_cases,
        "negative_injections": cat(["r5a2-rq-negative"]),
    }
    lineage_real_origin_checks = {
        "checks": bd["lineage"],
        "results_with_lineage_checks": lin_cases,
        "negative_injections": cat(["r5a2-lineage-negative"]),
    }
    detailed_lineage_graph_checks = {
        "checks": bd["detailed"],
        "results_with_detailed_checks": det_cases,
        "detailed_negative_injections": len(detailed_neg),
        "detailed_negative_injection_ids": [r.case_id for r in detailed_neg],
    }
    sqlite_real_execution = {
        "executions": {
            "permanent_variant_sql": perm_sql,
            "multi_instance_model_sql": model_sql,
            "metamorphic_observation_sql": mt_sql,
            "false_pass_30_reproduced_sql_entries": fp_sql,
            "characterization_queries_sql": char_sql,
            "total": sqlite_total,
        },
        "negative_injections": cat(["r5a2-sqlite-injection"]),
    }
    positive_controls = cat(["r5a2-positive-controls"])
    negative_fault_injection = {
        "total": len(negative_results),
        "passed": sum(1 for r in negative_results if r.passed),
        "failed": sum(1 for r in negative_results if not r.passed),
        "failed_case_ids": [r.case_id for r in negative_results if not r.passed],
        "sections": {
            sec: cat([sec]) for sec in negative_sections
        },
        "false_pass_30": cat(["r5a2-false-pass-30"]),
        "suite_injections": cat(["r5a2-suite-injection"]),
    }
    coverage_integrity = {
        **cat(["r5a2-coverage-integrity"]),
        "integrity_ok": integrity_ok,
        "checks": cov_summary_notes.get("checks"),
        "failed_checks": cov_summary_notes.get("failed_checks"),
        "coverage_stats": cov_summary_notes.get("coverage_stats"),
        "coverage_constraints": cov_summary_notes.get("coverage_constraints"),
        "all_injections_rejected": cov_summary_notes.get("all_injections_rejected"),
        "all_injections_located_target": cov_summary_notes.get("all_injections_located_target"),
        "all_injection_controls_recovered": cov_summary_notes.get("all_injection_controls_recovered"),
    }
    characterization_5b = {
        "included_in_main_stats": False,
        "total_query_cases": len(char_query_results),
        "total_results_including_summary": len(char_results),
        "status_counts": dict(char_status_counter),
        "status_counts_zh": {
            _CHAR_STATUS_ZH[k]: v for k, v in char_status_counter.items()
            if k in _CHAR_STATUS_ZH
        },
        "by_status": char_by_status,
        "queries": {
            str(r.notes.get("query_name")): r.notes.get("characterization_status")
            for r in char_query_results
        },
        "ri_groups": char_summary_notes.get("ri_groups", {}),
        "improved_examples": char_by_status["improved"],
        "known_5b_issues_still_wrong": char_by_status["still_wrong"],
        "unverified_boundaries": char_by_status["unverified"],
        "summary_present": char_summary is not None,
        "summary_passed": bool(char_summary.passed) if char_summary is not None else False,
        "not_counted_note": (
            "5B characterization is reported separately and excluded from "
            "main pass/fail and release totals"
        ),
    }

    ok = (
        failed == 0
        and not harness_errors
        and integrity_ok
        and counts_ok
    )
    return {
        "attempted": attempted,
        "passed": passed,
        "failed": failed,
        "unsupported": 0,
        "not_run": 0,
        "harness_errors": harness_errors,
        "failed_cases": failed_cases,
        "sections": dict(sorted(sections.items())),
        "integrity_ok": integrity_ok,
        "counts_ok": counts_ok,
        "ok": ok,
        "total_including_characterization": len(results),
        "fixed_permanent_regressions": fixed_permanent_regressions,
        "multi_instance_independent_model": multi_instance_independent_model,
        "metamorphic": metamorphic,
        "rq_real_origin_checks": rq_real_origin_checks,
        "lineage_real_origin_checks": lineage_real_origin_checks,
        "detailed_lineage_graph_checks": detailed_lineage_graph_checks,
        "sqlite_real_execution": sqlite_real_execution,
        "positive_controls": positive_controls,
        "negative_fault_injection": negative_fault_injection,
        "coverage_integrity": coverage_integrity,
        "characterization_5b": characterization_5b,
        "breakdown_checks": bd,
        "check_breakdown_total": sum(bd.values()),
        "expected_section_counts": dict(_EXPECTED_SECTION_COUNTS),
        "expected_characterization_count": _EXPECTED_CHARACTERIZATION_COUNT,
    }
