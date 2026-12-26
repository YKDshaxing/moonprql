"""Independent semantic acceptance oracles for Batch 1B Round 5A Round 3.

This module implements three separate verification views that share one frozen
relation-instance mapping constructed only from the reference model's
introduction declarations and the real resolved-query (RQ) structure:

* RQ: output provenance and JOIN/FILTER predicate semantics.
* Lineage: direct source provenance and predicate source obligations.
* Detailed lineage: output dependency graph, predicate dependency graph and
  live SQL execution dependencies.

Nothing here derives an expected instance binding from final output columns.
All numeric identifiers are compared only through the frozen mapping (or, for
entry-local IDs such as lineage node ids / CID numbers inside one entry, only
for internal consistency), so legal consistent renumbering passes while
semantic instance swaps are rejected.
"""
from __future__ import annotations

import copy
from collections import Counter
from dataclasses import dataclass, field
from types import MappingProxyType
from typing import Any

from semantic_source_scope_model import ERROR_RE, compare_relation


def _error_code_from_stderr(stderr: str) -> str | None:
    m = ERROR_RE.search(stderr or "")
    return m.group(1) if m else None

# ---------------------------------------------------------------------------
# Stable internal error categories
# ---------------------------------------------------------------------------

E_INSTANCE = "INSTANCE_BINDING_MISMATCH"
E_UNKNOWN_CID = "UNKNOWN_CID"
E_STAGE = "INVALID_STAGE_REFERENCE"
E_JOIN_PRED = "JOIN_PREDICATE_MISMATCH"
E_MISSING_JOIN_FILTER = "MISSING_JOIN_FILTER"
E_FILTER_PRED = "FILTER_PREDICATE_MISMATCH"
E_MISSING_FILTER = "MISSING_FILTER_EXPRESSION"
E_PRED_MALFORMED = "PREDICATE_EXPRESSION_MALFORMED"
E_PRED_EXPECT = "PREDICATE_EXPECTATION_INCONSISTENT"
E_MISSING_PRED_PATH = "MISSING_PREDICATE_SOURCE_PATH"
E_GRAPH_SRC = "GRAPH_SOURCE_INSTANCE_MISMATCH"
E_DANGLING = "DANGLING_GRAPH_EDGE"
E_GRAPH = "GRAPH_INTEGRITY"
E_GRAPH_CYCLE = "GRAPH_DEPENDENCY_CYCLE"
E_OUTPUT = "OUTPUT_PROVENANCE_MISMATCH"
E_MISSING_OUT_PATH = "MISSING_OUTPUT_SOURCE_PATH"
E_PRED_SOURCE = "PREDICATE_SOURCE_MISMATCH"
E_REGISTRY = "CID_REGISTRY_MISMATCH"
E_CYCLE = "REFERENCE_CYCLE"
E_CROSS = "SUMMARY_DETAILED_MISMATCH"
E_EXEC_DEP = "EXECUTION_DEPENDENCY_MISMATCH"
E_EXEC_STRUCT = "EXECUTION_DEPENDENCY_MISMATCH"

ALL_CATEGORIES = (
    E_INSTANCE, E_UNKNOWN_CID, E_STAGE, E_JOIN_PRED, E_MISSING_JOIN_FILTER,
    E_FILTER_PRED, E_MISSING_FILTER, E_PRED_MALFORMED, E_PRED_EXPECT,
    E_MISSING_PRED_PATH, E_GRAPH_SRC, E_DANGLING, E_GRAPH, E_GRAPH_CYCLE,
    E_OUTPUT, E_MISSING_OUT_PATH, E_PRED_SOURCE, E_REGISTRY, E_CYCLE,
    E_CROSS, E_EXEC_DEP,
)


class OracleError(Exception):
    def __init__(self, category: str, message: str = "") -> None:
        super().__init__(f"{category}: {message}")
        self.category = category
        self.message = message


def failure_category(errors: list[str]) -> str:
    """Return the stable category prefix of the first categorized error."""
    for e in errors:
        if not isinstance(e, str):
            continue
        head = e.split(":", 1)[0].strip()
        if head in ALL_CATEGORIES:
            return head
    return "UNCATEGORIZED"


def _err(cat: str, msg: str) -> str:
    return f"{cat}: {msg}"


def _lit_canon(v: Any) -> Any:
    if isinstance(v, bool):
        return int(v)
    return v


def _lit_equal(a: Any, b: Any) -> bool:
    a = _lit_canon(a)
    b = _lit_canon(b)
    if isinstance(a, bool) or isinstance(b, bool):
        return False
    if type(a) is type(b):
        return a == b
    # int/float are deliberately NOT silently unified (conservative literal check)
    return False


# ---------------------------------------------------------------------------
# RQ structure parsing
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class ActualIntro:
    ordinal: int
    kind: str  # from | join
    table_id: int
    table_ref_id: int
    alias: str
    columns: tuple[tuple[int, str, str | None], ...]  # (cid, kind, name)


@dataclass(frozen=True)
class RqStructure:
    tables: MappingProxyType  # tid -> {"id","name","kind","path":tuple,"columns":tuple, ...}
    registry: MappingProxyType  # cid -> {"id","name","origin":dict}
    top_transforms: tuple[dict, ...]
    all_relations: tuple[tuple[str, tuple[dict, ...]], ...]
    top_intros: tuple[ActualIntro, ...]
    all_intros: tuple[ActualIntro, ...]
    top_joins: tuple[dict, ...]
    top_filters: tuple[dict, ...]
    join_allowed: tuple[frozenset[int], ...]
    filter_allowed: tuple[frozenset[int], ...]
    known_refs: frozenset[tuple[int, int]]
    ref_alias: MappingProxyType  # (tid,tref) -> alias
    final_select_cids: tuple[int, ...]
    final_relation_columns: tuple[dict, ...]
    computed_cids: tuple[int, ...]
    compute_meta: MappingProxyType  # cid -> {"name":str|None,"has_window":bool,"window_cids":tuple}


def _window_column_cids(win: Any) -> tuple[int, ...]:
    out: list[int] = []
    if not isinstance(win, dict):
        return ()
    part = win.get("partition")
    if isinstance(part, list):
        for p in part:
            if isinstance(p, int) and not isinstance(p, bool):
                if p not in out:
                    out.append(p)
            elif isinstance(p, dict):
                for key in ("column", "cid", "id"):
                    v = p.get(key)
                    if isinstance(v, int) and not isinstance(v, bool) and v not in out:
                        out.append(v)
    sort = win.get("sort")
    if isinstance(sort, list):
        for item in sort:
            if isinstance(item, dict):
                for key in ("column", "cid", "id"):
                    v = item.get(key)
                    if isinstance(v, int) and not isinstance(v, bool) and v not in out:
                        out.append(v)
    return tuple(out)


def _parse_table_entry(t: Any) -> dict[str, Any]:
    if not isinstance(t, dict):
        raise OracleError(E_INSTANCE, "RQ table entry malformed")
    tid = t.get("id")
    if not isinstance(tid, int) or isinstance(tid, bool):
        raise OracleError(E_INSTANCE, "RQ table id malformed")
    name = t.get("name")
    if not isinstance(name, str) or not name:
        raise OracleError(E_INSTANCE, f"RQ table {tid} name malformed")
    rel = t.get("relation")
    if not isinstance(rel, dict):
        raise OracleError(E_INSTANCE, f"RQ table {tid} relation malformed")
    kind = rel.get("kind")
    if kind == "extern_ref":
        path = rel.get("path")
        if not isinstance(path, list) or not path or not all(isinstance(x, str) and x for x in path):
            raise OracleError(E_INSTANCE, f"RQ extern table {tid} path malformed")
        cols: list[dict[str, Any]] = []
        raw_cols = rel.get("columns")
        if not isinstance(raw_cols, list):
            raise OracleError(E_INSTANCE, f"RQ extern table {tid} columns missing")
        for c in raw_cols:
            if not isinstance(c, dict) or c.get("kind") not in ("single", "wildcard"):
                raise OracleError(E_INSTANCE, f"RQ extern table {tid} column malformed")
            if c.get("kind") == "single" and (not isinstance(c.get("name"), str) or not c.get("name")):
                raise OracleError(E_INSTANCE, f"RQ extern table {tid} single column name malformed")
            cols.append({"kind": c["kind"], "name": c.get("name") if c["kind"] == "single" else None})
        return {"id": tid, "name": name, "kind": "extern_ref", "path": tuple(path), "columns": tuple(cols)}
    if kind == "pipeline":
        raw_cols = rel.get("columns")
        if not isinstance(raw_cols, list):
            raise OracleError(E_INSTANCE, f"RQ pipeline table {tid} columns missing")
        cols = []
        for c in raw_cols:
            if not isinstance(c, dict) or c.get("kind") not in ("single", "wildcard"):
                raise OracleError(E_INSTANCE, f"RQ pipeline table {tid} column malformed")
            if c.get("kind") == "single" and (not isinstance(c.get("name"), str) or not c.get("name")):
                raise OracleError(E_INSTANCE, f"RQ pipeline table {tid} single column name malformed")
            cols.append({"kind": c["kind"], "name": c.get("name") if c["kind"] == "single" else None})
        raw_tr = rel.get("transforms")
        if not isinstance(raw_tr, list) or not raw_tr:
            raise OracleError(E_INSTANCE, f"RQ pipeline table {tid} transforms missing")
        return {"id": tid, "name": name, "kind": "pipeline", "path": None,
                "columns": tuple(cols), "transforms": copy.deepcopy(raw_tr)}
    raise OracleError(E_INSTANCE, f"RQ table {tid} relation kind {kind!r} unsupported")


def _parse_intro_columns(raw: Any, what: str) -> tuple[tuple[int, str, str | None], ...]:
    if not isinstance(raw, list):
        raise OracleError(E_INSTANCE, f"{what} columns malformed")
    if not raw:
        raise OracleError(E_INSTANCE, f"{what} columns empty")
    out: list[tuple[int, str, str | None]] = []
    seen: set[int] = set()
    for entry in raw:
        if not isinstance(entry, dict):
            raise OracleError(E_INSTANCE, f"{what} column entry malformed")
        cid = entry.get("cid")
        if not isinstance(cid, int) or isinstance(cid, bool):
            raise OracleError(E_INSTANCE, f"{what} column cid malformed")
        if cid in seen:
            raise OracleError(E_INSTANCE, f"{what} duplicate cid {cid}")
        seen.add(cid)
        col = entry.get("column")
        if not isinstance(col, dict) or col.get("kind") not in ("single", "wildcard"):
            raise OracleError(E_INSTANCE, f"{what} column kind malformed")
        if col["kind"] == "single":
            nm = col.get("name")
            if not isinstance(nm, str) or not nm:
                raise OracleError(E_INSTANCE, f"{what} column name malformed")
            out.append((cid, "single", nm))
        else:
            out.append((cid, "wildcard", None))
    return tuple(out)


def _collect_expr_column_refs(expr: Any, out: list[Any]) -> None:
    if isinstance(expr, dict):
        if expr.get("kind") == "column_ref":
            out.append(expr.get("id"))
            return
        for key, val in expr.items():
            if key in ("span",):
                continue
            _collect_expr_column_refs(val, out)
    elif isinstance(expr, list):
        for item in expr:
            _collect_expr_column_refs(item, out)


def _validate_computed_expr_shape(expr: Any, what: str) -> None:
    if not isinstance(expr, dict):
        raise OracleError(E_INSTANCE, f"{what} computed expression malformed")
    kind = expr.get("kind")
    if not isinstance(kind, str) or not kind:
        raise OracleError(E_INSTANCE, f"{what} computed expression kind missing")
    if kind == "column_ref":
        if not isinstance(expr.get("id"), int):
            raise OracleError(E_INSTANCE, f"{what} column_ref id malformed")
    elif kind == "literal":
        if "value" not in expr:
            raise OracleError(E_INSTANCE, f"{what} literal missing value")
    elif kind == "binary":
        if not isinstance(expr.get("op"), str):
            raise OracleError(E_INSTANCE, f"{what} binary op malformed")
        _validate_computed_expr_shape(expr.get("left"), what)
        _validate_computed_expr_shape(expr.get("right"), what)
    elif kind == "unary":
        if not isinstance(expr.get("op"), str):
            raise OracleError(E_INSTANCE, f"{what} unary op malformed")
        inner = expr.get("expr", expr.get("operand"))
        _validate_computed_expr_shape(inner, what)
    elif kind == "builtin_call":
        if not isinstance(expr.get("name"), str):
            raise OracleError(E_INSTANCE, f"{what} builtin_call name malformed")
        args = expr.get("args")
        if not isinstance(args, list):
            raise OracleError(E_INSTANCE, f"{what} builtin_call args malformed")
        for a in args:
            _validate_computed_expr_shape(a, what)
    else:
        # Unknown production expression kinds are accepted structurally but
        # still have to be dict-shaped with a non-empty kind string.
        # This avoids rejecting new syntax while predicates remain strictly checked.
        pass


def parse_rq_structure(doc: Any) -> RqStructure:
    """Parse and validate the structural RQ relation/instance information."""
    if not isinstance(doc, dict) or doc.get("kind") != "query":
        raise OracleError(E_INSTANCE, "RQ doc is not a query")
    rel = doc.get("relation")
    if not isinstance(rel, dict) or rel.get("kind") != "pipeline":
        raise OracleError(E_INSTANCE, "RQ relation is not a pipeline")
    top_tr_raw = rel.get("transforms")
    if not isinstance(top_tr_raw, list) or not top_tr_raw:
        raise OracleError(E_INSTANCE, "RQ pipeline transforms missing")
    top_transforms = copy.deepcopy(top_tr_raw)

    raw_tables = doc.get("tables")
    if not isinstance(raw_tables, list) or not raw_tables:
        raise OracleError(E_INSTANCE, "RQ tables metadata missing")
    tables: dict[int, dict[str, Any]] = {}
    for t in raw_tables:
        meta = _parse_table_entry(t)
        if meta["id"] in tables:
            raise OracleError(E_INSTANCE, f"duplicate RQ table id {meta['id']}")
        tables[meta["id"]] = meta

    # Registry structural validation.
    raw_registry = doc.get("columns")
    if not isinstance(raw_registry, list) or not raw_registry:
        raise OracleError(E_REGISTRY, "RQ columns registry missing")
    registry: dict[int, dict[str, Any]] = {}
    for idx, entry in enumerate(raw_registry):
        if not isinstance(entry, dict):
            raise OracleError(E_REGISTRY, "RQ columns registry entry malformed")
        if entry.get("id") != idx or isinstance(entry.get("id"), bool):
            raise OracleError(E_REGISTRY, "RQ columns registry ids are not contiguous/unique")
        name = entry.get("name")
        if name is not None and not isinstance(name, str):
            raise OracleError(E_REGISTRY, f"RQ registry entry {idx} name malformed")
        origin = entry.get("origin")
        if not isinstance(origin, dict):
            raise OracleError(E_REGISTRY, f"RQ registry entry {idx} origin missing")
        registry[idx] = {"id": idx, "name": name, "origin": copy.deepcopy(origin)}

    # Collect every relation definition (top level and pipeline tables).
    relations: list[tuple[str, tuple[dict, ...]]] = [("__top__", tuple(top_transforms))]
    for tid in sorted(tables):
        meta = tables[tid]
        if meta["kind"] == "pipeline":
            relations.append((f"table:{tid}", tuple(copy.deepcopy(meta["transforms"]))))

    all_intros: list[ActualIntro] = []
    top_intros: list[ActualIntro] = []
    known_refs: set[tuple[int, int]] = set()
    ref_alias: dict[tuple[int, int], str] = {}
    computed_cids: list[int] = []
    compute_meta: dict[int, dict[str, Any]] = {}
    top_joins: list[dict[str, Any]] = []
    top_filters: list[dict[str, Any]] = []
    join_allowed: list[frozenset[int]] = []
    filter_allowed: list[frozenset[int]] = []
    ref_columns_map: dict[tuple[int, int], list[tuple[int, str, str | None]]] = {}

    def parse_relation(scope: str, transforms: tuple[dict, ...], is_top: bool) -> list[ActualIntro]:
        scope_refs: set[tuple[int, int]] = set()
        available: set[int] = set()
        intro_seq: list[ActualIntro] = []
        intro_ord = 0
        for tr in transforms:
            if not isinstance(tr, dict) or not isinstance(tr.get("kind"), str):
                raise OracleError(E_INSTANCE, f"RQ {scope} transform malformed")
            kind = tr["kind"]
            if kind in ("from", "join"):
                obj = tr.get("table") if kind == "from" else tr.get("with")
                if not isinstance(obj, dict):
                    raise OracleError(E_INSTANCE, f"RQ {scope} {kind} relation reference missing")
                tid, tref, alias = obj.get("source"), obj.get("id"), obj.get("name")
                if not isinstance(tid, int) or isinstance(tid, bool) or tid not in tables:
                    raise OracleError(E_INSTANCE, f"RQ {scope} {kind} source table id malformed")
                if not isinstance(tref, int) or isinstance(tref, bool) or tref < 0:
                    raise OracleError(E_INSTANCE, f"RQ {scope} {kind} table_ref_id malformed")
                if not isinstance(alias, str) or not alias:
                    raise OracleError(E_INSTANCE, f"RQ {scope} {kind} alias malformed")
                ref = (tid, tref)
                if ref in scope_refs:
                    raise OracleError(E_INSTANCE, f"RQ {scope} duplicate physical TableRef {ref}")
                scope_refs.add(ref)
                cols = _parse_intro_columns(obj.get("columns"), f"RQ {scope} {kind} {alias}")
                # table_ref columns must not repeat a CID inside this intro (checked above)
                prev_alias = ref_alias.get(ref)
                if prev_alias is not None and prev_alias != alias:
                    # Same physical (table_id, tref) can only be declared once per
                    # actual physical reference; conflicting alias is invalid.
                    raise OracleError(E_INSTANCE, f"RQ TableRef {ref} alias conflict {prev_alias}/{alias}")
                ref_alias[ref] = alias
                known_refs.add(ref)
                cols_flat = [(c[0], c[1], c[2]) for c in cols]
                ref_columns_map.setdefault(ref, []).extend(cols_flat)
                intro = ActualIntro(
                    ordinal=intro_ord, kind=kind, table_id=tid, table_ref_id=tref,
                    alias=alias, columns=cols,
                )
                intro_ord += 1
                intro_seq.append(intro)
                all_intros.append(intro)
                if is_top:
                    top_intros.append(intro)
                    if kind == "join":
                        top_joins.append(tr)
                        join_allowed.append(frozenset(available | {c[0] for c in cols}))
                available |= {c[0] for c in cols}
            elif kind == "compute":
                comp = tr.get("compute")
                if not isinstance(comp, dict):
                    raise OracleError(E_INSTANCE, f"RQ {scope} compute malformed")
                cid = comp.get("id")
                if not isinstance(cid, int) or isinstance(cid, bool) or cid < 0:
                    raise OracleError(E_INSTANCE, f"RQ {scope} compute id malformed")
                if cid not in registry:
                    raise OracleError(E_UNKNOWN_CID, f"RQ {scope} compute cid {cid} missing from registry")
                expr = comp.get("expr")
                _validate_computed_expr_shape(expr, f"RQ {scope} compute {cid}")
                refs: list[Any] = []
                _collect_expr_column_refs(expr, refs)
                for r in refs:
                    if not isinstance(r, int) or isinstance(r, bool) or r not in registry:
                        raise OracleError(E_UNKNOWN_CID, f"RQ compute {cid} references unknown cid {r!r}")
                    if r not in available:
                        raise OracleError(E_STAGE, f"RQ compute {cid} references unavailable cid {r}")
                origin = registry[cid]["origin"]
                if origin.get("kind") == "computed":
                    if comp.get("name") is not None and registry[cid].get("name") is not None:
                        if comp.get("name") != registry[cid].get("name"):
                            raise OracleError(E_REGISTRY, f"RQ compute {cid} name differs from registry")
                if cid in available:
                    # Reusing an existing CID for a new compute is a duplicate binding.
                    raise OracleError(E_REGISTRY, f"RQ compute reuses existing cid {cid}")
                if cid in compute_meta:
                    raise OracleError(E_REGISTRY, f"RQ duplicate compute cid {cid}")
                win = comp.get("window")
                compute_meta[cid] = {
                    "name": comp.get("name"),
                    "has_window": win is not None,
                    "window_cids": _window_column_cids(win),
                }
                computed_cids.append(cid)
                available.add(cid)
            elif kind == "filter":
                expr = tr.get("expr")
                if is_top:
                    top_filters.append(tr)
                    filter_allowed.append(frozenset(available))
                if expr is None:
                    if is_top:
                        # recorded as missing in predicate verification
                        pass
                else:
                    refs = []
                    _collect_expr_column_refs(expr, refs)
                    for r in refs:
                        if not isinstance(r, int) or isinstance(r, bool) or r not in registry:
                            raise OracleError(E_UNKNOWN_CID, f"RQ {scope} filter references unknown cid {r!r}")
                        if r not in available:
                            raise OracleError(E_STAGE, f"RQ {scope} filter references unavailable cid {r}")
            elif kind == "join":
                pass
            elif kind == "select":
                cols = tr.get("columns")
                if not isinstance(cols, list):
                    raise OracleError(E_INSTANCE, f"RQ {scope} select columns malformed")
                for c in cols:
                    if not isinstance(c, int) or isinstance(c, bool) or c not in registry:
                        raise OracleError(E_UNKNOWN_CID, f"RQ {scope} select references unknown cid {c!r}")
            elif kind == "sort":
                pass
            else:
                # Other production transforms do not introduce relation instances.
                pass
        return intro_seq

    for scope, transforms in relations:
        parse_relation(scope, transforms, is_top=(scope == "__top__"))

    # Validate registry entries and TableRef.columns <-> CID registry bijection.
    for cid in sorted(registry):
        entry = registry[cid]
        origin = entry["origin"]
        okind = origin.get("kind")
        if okind in ("table_column", "table_wildcard"):
            tid = origin.get("table_id")
            tref = origin.get("table_ref_id")
            if not isinstance(tid, int) or isinstance(tid, bool) or tid not in tables:
                raise OracleError(E_REGISTRY, f"cid {cid} origin table_id {tid!r} unknown")
            if not isinstance(tref, int) or isinstance(tref, bool):
                raise OracleError(E_REGISTRY, f"cid {cid} origin table_ref_id malformed")
            if (tid, tref) not in known_refs:
                raise OracleError(E_INSTANCE, f"cid {cid} origin references undeclared TableRef {(tid, tref)}")
            if okind == "table_column":
                col = origin.get("column")
                if not isinstance(col, str) or not col:
                    raise OracleError(E_REGISTRY, f"cid {cid} table_column column malformed")
                table_meta = tables[tid]
                # closed extern/pipeline tables constrain origin column names; open tables
                # (relation.columns containing a wildcard) can legitimately expose extra names.
                has_wildcard_schema = any(c["kind"] == "wildcard" for c in table_meta["columns"])
                if not has_wildcard_schema:
                    allowed_names = {c["name"] for c in table_meta["columns"] if c["kind"] == "single"}
                    if allowed_names and col not in allowed_names:
                        raise OracleError(E_REGISTRY, f"cid {cid} origin column {col!r} not in table {tid} schema")
            else:
                if origin.get("column") is not None and origin.get("column") is not False:
                    # table_wildcard origin should not carry a concrete column
                    raise OracleError(E_REGISTRY, f"cid {cid} table_wildcard carries column")
        elif okind == "computed":
            _validate_computed_expr_shape(origin.get("expr"), f"registry cid {cid}")
        else:
            raise OracleError(E_REGISTRY, f"cid {cid} unknown origin kind {okind!r}")

    # Every intro column entry must be backed by a registry origin pointing back
    # to exactly that instance and column kind/name.
    for intro in all_intros:
        for cid, ckind, cname in intro.columns:
            if cid not in registry:
                raise OracleError(E_UNKNOWN_CID, f"TableRef {(intro.table_id, intro.table_ref_id)} column cid {cid} missing")
            origin = registry[cid]["origin"]
            okind = origin.get("kind")
            if ckind == "single":
                if not (okind == "table_column"
                        and origin.get("table_id") == intro.table_id
                        and origin.get("table_ref_id") == intro.table_ref_id
                        and origin.get("column") == cname):
                    raise OracleError(
                        E_INSTANCE,
                        f"TableRef {(intro.table_id, intro.table_ref_id)} column {cname} cid {cid} "
                        f"origin mismatch: {origin!r}",
                    )
            else:
                if not (okind == "table_wildcard"
                        and origin.get("table_id") == intro.table_id
                        and origin.get("table_ref_id") == intro.table_ref_id):
                    raise OracleError(
                        E_INSTANCE,
                        f"TableRef {(intro.table_id, intro.table_ref_id)} wildcard cid {cid} origin mismatch",
                    )

    # Conversely every physical table/wildcard registry entry must be owned by
    # a TableRef.columns declaration; no CID may belong to two instances.
    intro_cid_owner: dict[int, tuple[tuple[int, int], str, str | None]] = {}
    for intro in all_intros:
        ref = (intro.table_id, intro.table_ref_id)
        for cid, ckind, cname in intro.columns:
            prev = intro_cid_owner.get(cid)
            if prev is not None and prev[0] != ref:
                raise OracleError(E_INSTANCE, f"cid {cid} declared by two TableRefs {prev[0]} and {ref}")
            intro_cid_owner[cid] = (ref, ckind, cname)
    for cid, entry in registry.items():
        okind = entry["origin"].get("kind")
        if okind not in ("table_column", "table_wildcard"):
            continue
        ref = (entry["origin"].get("table_id"), entry["origin"].get("table_ref_id"))
        owner = intro_cid_owner.get(cid)
        if owner is None:
            raise OracleError(E_INSTANCE, f"registry cid {cid} ({okind} on {ref}) not declared by any TableRef.columns")
        if owner[0] != ref:
            raise OracleError(
                E_INSTANCE,
                f"registry cid {cid} claims {ref} but TableRef.columns owner is {owner[0]}",
            )
        if okind == "table_column" and (owner[1] != "single" or owner[2] != entry["origin"].get("column")):
            raise OracleError(E_INSTANCE, f"registry cid {cid} column/kind disagrees with TableRef.columns")
        if okind == "table_wildcard" and owner[1] != "wildcard":
            raise OracleError(E_INSTANCE, f"registry cid {cid} wildcard kind disagrees with TableRef.columns")

    # Final terminal select shape.
    last = top_transforms[-1]
    if not isinstance(last, dict) or last.get("kind") != "select":
        raise OracleError(E_INSTANCE, "RQ pipeline lacks terminal select projection")
    final_cids_raw = last.get("columns")
    if not isinstance(final_cids_raw, list) or not final_cids_raw:
        raise OracleError(E_INSTANCE, "RQ terminal select columns malformed")
    if not all(isinstance(c, int) and not isinstance(c, bool) for c in final_cids_raw):
        raise OracleError(E_UNKNOWN_CID, "RQ terminal select column id malformed")
    if len(set(final_cids_raw)) != len(final_cids_raw):
        raise OracleError(E_INSTANCE, "RQ terminal select contains duplicate cids")
    for c in final_cids_raw:
        if c not in registry:
            raise OracleError(E_UNKNOWN_CID, f"RQ terminal select cid {c} missing")
    rel_cols = rel.get("columns")
    if not isinstance(rel_cols, list) or len(rel_cols) != len(final_cids_raw):
        raise OracleError(E_INSTANCE, "RQ relation.columns length disagrees with terminal select")
    clean_rel_cols: list[dict[str, Any]] = []
    for rc in rel_cols:
        if not isinstance(rc, dict) or rc.get("kind") not in ("single", "wildcard"):
            raise OracleError(E_INSTANCE, "RQ relation.columns entry malformed")
        if rc["kind"] == "single" and not isinstance(rc.get("name"), str):
            raise OracleError(E_INSTANCE, "RQ relation.columns single name malformed")
        clean_rel_cols.append({"kind": rc["kind"], "name": rc.get("name") if rc["kind"] == "single" else None})

    return RqStructure(
        tables=MappingProxyType({k: copy.deepcopy(v) for k, v in tables.items()}),
        registry=MappingProxyType(registry),
        top_transforms=tuple(top_transforms),
        all_relations=tuple(relations),
        top_intros=tuple(top_intros),
        all_intros=tuple(all_intros),
        top_joins=tuple(top_joins),
        top_filters=tuple(top_filters),
        join_allowed=tuple(join_allowed),
        filter_allowed=tuple(filter_allowed),
        known_refs=frozenset(known_refs),
        ref_alias=MappingProxyType(dict(ref_alias)),
        final_select_cids=tuple(final_cids_raw),
        final_relation_columns=tuple(clean_rel_cols),
        computed_cids=tuple(computed_cids),
        compute_meta=MappingProxyType(compute_meta),
    )


# ---------------------------------------------------------------------------
# CID tracing
# ---------------------------------------------------------------------------

def _resolve_table_column(
    structure: RqStructure,
    tid: int,
    tref: int,
    col: str,
    visiting_cids: set[int],
    visiting_tables: set[tuple[int, int]],
) -> list[tuple[int, int, str]]:
    meta = structure.tables.get(tid)
    if meta is None:
        raise OracleError(E_UNKNOWN_CID, f"table id {tid} missing")
    if meta["kind"] == "extern_ref":
        return [(tid, tref, col)]
    if meta["kind"] == "pipeline":
        cols = meta["columns"]
        idx = None
        for i, c in enumerate(cols):
            if c["kind"] == "single" and c["name"] == col:
                idx = i
                break
        if idx is None:
            raise OracleError(E_UNKNOWN_CID, f"pipeline table {tid} has no exported single column {col!r}")
        trs = meta["transforms"]
        last = trs[-1]
        if not isinstance(last, dict) or last.get("kind") != "select":
            raise OracleError(E_INSTANCE, f"pipeline table {tid} lacks terminal select")
        exp_cids = last.get("columns")
        if not isinstance(exp_cids, list) or len(exp_cids) != len(cols):
            raise OracleError(E_INSTANCE, f"pipeline table {tid} export cids mismatch")
        cid = exp_cids[idx]
        if not isinstance(cid, int) or cid not in structure.registry:
            raise OracleError(E_UNKNOWN_CID, f"pipeline table {tid} export cid malformed")
        key = (tid, cid)
        if key in visiting_tables:
            raise OracleError(E_CYCLE, f"cyclic pipeline table reference {tid}/{cid}")
        traced = trace_cid(structure, cid, set(visiting_cids), visiting_tables | {key})
        return traced["origins"]
    raise OracleError(E_INSTANCE, f"unknown table kind {meta['kind']!r}")


def _trace_expr(
    structure: RqStructure,
    expr: Any,
    visiting_cids: set[int],
    visiting_tables: set[tuple[int, int]],
) -> dict[str, Any]:
    if not isinstance(expr, dict):
        raise OracleError(E_PRED_MALFORMED, "RQ computed expression malformed")
    kind = expr.get("kind")
    if kind == "column_ref":
        cid = expr.get("id")
        if not isinstance(cid, int) or isinstance(cid, bool):
            raise OracleError(E_UNKNOWN_CID, f"RQ column_ref id malformed: {cid!r}")
        return trace_cid(structure, cid, visiting_cids, visiting_tables)
    if kind == "literal":
        raw = expr.get("value")
        val = raw if isinstance(raw, str) else str(raw)
        return {"origins": [], "ops": [], "lits": [val], "wildcard": False, "kind": "computed"}
    if kind == "binary":
        op = expr.get("op")
        if not isinstance(op, str):
            raise OracleError(E_PRED_MALFORMED, "RQ binary op missing")
        left = _trace_expr(structure, expr.get("left"), visiting_cids, visiting_tables)
        right = _trace_expr(structure, expr.get("right"), visiting_cids, visiting_tables)
        return {
            "origins": left["origins"] + right["origins"],
            "ops": left["ops"] + [op] + right["ops"],
            "lits": left["lits"] + right["lits"],
            "wildcard": left["wildcard"] or right["wildcard"],
            "kind": "computed",
        }
    if kind == "unary":
        inner = _trace_expr(
            structure, expr.get("expr", expr.get("operand")), visiting_cids, visiting_tables
        )
        return {
            "origins": inner["origins"],
            "ops": inner["ops"] + [str(expr.get("op", "unary"))],
            "lits": inner["lits"],
            "wildcard": inner["wildcard"],
            "kind": "computed",
        }
    if kind == "builtin_call":
        args = expr.get("args")
        if not isinstance(args, list):
            raise OracleError(E_PRED_MALFORMED, "RQ builtin_call args malformed")
        origins: list[tuple[int, int, str | None]] = []
        ops: list[str] = []
        lits: list[str] = []
        wildcard = False
        for a in args:
            res = _trace_expr(structure, a, visiting_cids, visiting_tables)
            origins.extend(res["origins"])
            ops.extend(res["ops"])
            lits.extend(res["lits"])
            wildcard = wildcard or res["wildcard"]
        return {"origins": origins, "ops": ops, "lits": lits, "wildcard": wildcard, "kind": "computed"}
    raise OracleError(E_PRED_MALFORMED, f"unsupported RQ expression kind {kind!r}")


def trace_cid(
    structure: RqStructure,
    cid: int,
    visiting_cids: set[int] | None = None,
    visiting_tables: set[tuple[int, int]] | None = None,
) -> dict[str, Any]:
    """Trace an RQ CID to physical external origins with cycle/type checks."""
    visiting_cids = set() if visiting_cids is None else visiting_cids
    visiting_tables = set() if visiting_tables is None else visiting_tables
    if not isinstance(cid, int) or isinstance(cid, bool):
        raise OracleError(E_UNKNOWN_CID, f"CID must be an integer, got {cid!r}")
    if cid in visiting_cids:
        raise OracleError(E_CYCLE, f"cyclic CID reference at {cid}")
    if cid < 0 or cid not in structure.registry:
        raise OracleError(E_UNKNOWN_CID, f"CID {cid} does not exist")
    entry = structure.registry[cid]
    origin = entry["origin"]
    kind = origin.get("kind")
    if kind == "table_column":
        tid, tref, col = origin.get("table_id"), origin.get("table_ref_id"), origin.get("column")
        if not isinstance(tid, int) or isinstance(tid, bool) or not isinstance(tref, int) or isinstance(tref, bool) or not isinstance(col, str):
            raise OracleError(E_REGISTRY, f"cid {cid} table_column origin malformed")
        origins = _resolve_table_column(
            structure, tid, tref, col, visiting_cids | {cid}, visiting_tables
        )
        return {"origins": origins, "ops": [], "lits": [], "wildcard": False, "kind": "table_column"}
    if kind == "table_wildcard":
        tid, tref = origin.get("table_id"), origin.get("table_ref_id")
        if not isinstance(tid, int) or isinstance(tid, bool) or not isinstance(tref, int) or isinstance(tref, bool):
            raise OracleError(E_REGISTRY, f"cid {cid} table_wildcard origin malformed")
        if tid not in structure.tables:
            raise OracleError(E_UNKNOWN_CID, f"cid {cid} wildcard table {tid} missing")
        return {"origins": [(tid, tref, None)], "ops": [], "lits": [], "wildcard": True, "kind": "table_wildcard"}
    if kind == "computed":
        res = _trace_expr(structure, origin.get("expr"), visiting_cids | {cid}, visiting_tables)
        res["kind"] = "computed"
        return res
    raise OracleError(E_REGISTRY, f"cid {cid} unknown origin kind {kind!r}")


# ---------------------------------------------------------------------------
# Frozen instance mapping built only from declarations + real RQ structure
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class FrozenInstanceMapping:
    """Immutable mapping from expected symbolic instances to actual identities.

    ``exp_to_act[(table, ref)] = (path_tuple, table_id, table_ref_id)`` where
    the actual identity is the resolved physical external origin.  The mapping
    has no mutation API; projection/predicate verification only reads it.
    """
    exp_to_act: MappingProxyType
    act_to_exp: MappingProxyType
    intros: tuple[MappingProxyType, ...]
    declarations: tuple[MappingProxyType, ...]
    ref_alias: MappingProxyType

    def resolve_expected(self, table: str, ref: str) -> tuple[tuple[str, ...], int, int] | None:
        return self.exp_to_act.get((table, ref))

    def expected_for_actual(self, path: tuple[str, ...], tid: int, tref: int) -> tuple[str, str] | None:
        return self.act_to_exp.get((path, tid, tref))

    def alias_for(self, tid: int, tref: int) -> str | None:
        return self.ref_alias.get((tid, tref))


@dataclass(frozen=True)
class VerificationContext:
    mapping: FrozenInstanceMapping
    structure: RqStructure
    build_checks: int = 0
    obligations: dict[str, int] = field(default_factory=dict)


def _table_root_paths(structure: RqStructure, tid: int, seen: set[int] | None = None) -> set[tuple[str, ...]]:
    seen = set() if seen is None else seen
    if tid in seen:
        raise OracleError(E_CYCLE, f"cyclic pipeline table definition at {tid}")
    meta = structure.tables.get(tid)
    if meta is None:
        raise OracleError(E_UNKNOWN_CID, f"table id {tid} missing")
    if meta["kind"] == "extern_ref":
        return {tuple(meta["path"])}
    out: set[tuple[str, ...]] = set()
    for tr in meta["transforms"]:
        if not isinstance(tr, dict):
            continue
        if tr.get("kind") == "from":
            obj = tr.get("table")
        elif tr.get("kind") == "join":
            obj = tr.get("with")
        else:
            continue
        if not isinstance(obj, dict) or not isinstance(obj.get("source"), int):
            raise OracleError(E_INSTANCE, "pipeline transform relation reference malformed")
        out |= _table_root_paths(structure, obj["source"], seen | {tid})
    if not out:
        raise OracleError(E_INSTANCE, f"pipeline table {tid} has no physical root")
    return out


def _intro_physical_identities(structure: RqStructure, intro: ActualIntro) -> set[tuple[tuple[str, ...], int, int]]:
    idents: set[tuple[tuple[str, ...], int, int]] = set()
    for cid, _ck, _cn in intro.columns:
        traced = trace_cid(structure, cid)
        for ptid, ptref, _pcol in traced["origins"]:
            meta = structure.tables.get(ptid)
            if meta is None:
                raise OracleError(E_INSTANCE, f"traced physical table {ptid} missing")
            if meta["kind"] != "extern_ref":
                # A wildcard on a pipeline table cannot be resolved to a single
                # physical external relation here.
                raise OracleError(E_INSTANCE, f"physical origin table {ptid} is not external")
            idents.add((tuple(meta["path"]), ptid, ptref))
    if not idents:
        raise OracleError(E_INSTANCE, f"instance {(intro.table_id, intro.table_ref_id)} has no physical origin")
    return idents


def build_instance_mapping(
    expected_introductions: Any,
    observed_relation_structure: Any,
) -> FrozenInstanceMapping:
    """Establish and freeze expected->actual instance mapping from RQ structure."""
    if isinstance(observed_relation_structure, RqStructure):
        structure = observed_relation_structure
    else:
        structure = parse_rq_structure(observed_relation_structure)
    if not isinstance(expected_introductions, list):
        raise OracleError(E_INSTANCE, "expected instance declarations malformed")
    decls: list[dict[str, Any]] = []
    for i, d in enumerate(expected_introductions):
        if not isinstance(d, dict):
            raise OracleError(E_INSTANCE, f"declaration {i} malformed")
        ref, table, alias, kind = d.get("ref"), d.get("table"), d.get("alias"), d.get("kind")
        if not isinstance(ref, str) or not ref:
            raise OracleError(E_INSTANCE, f"declaration {i} ref malformed")
        if not isinstance(table, str) or not table:
            raise OracleError(E_INSTANCE, f"declaration {i} table malformed")
        if not isinstance(alias, str) or not alias:
            raise OracleError(E_INSTANCE, f"declaration {i} alias malformed")
        if kind not in ("from", "join"):
            raise OracleError(E_INSTANCE, f"declaration {i} kind {kind!r} unsupported")
        ordv = d.get("ordinal", i)
        if not isinstance(ordv, int) or isinstance(ordv, bool) or ordv != i:
            raise OracleError(E_INSTANCE, f"declaration {i} ordinal {ordv!r} not sequential")
        decls.append({"ref": ref, "table": table, "alias": alias, "kind": kind, "ordinal": i})

    actual_top = list(structure.top_intros)
    if len(decls) != len(actual_top):
        raise OracleError(
            E_INSTANCE,
            f"introduced instance count mismatch expected={len(decls)} actual={len(actual_top)}",
        )
    exp_to_act: dict[tuple[str, str], tuple[tuple[str, ...], int, int]] = {}
    act_to_exp: dict[tuple[tuple[str, ...], int, int], tuple[str, str]] = {}
    intros: list[dict[str, Any]] = []
    for i, (decl, intro) in enumerate(zip(decls, actual_top)):
        if decl["kind"] != intro.kind:
            raise OracleError(
                E_INSTANCE,
                f"introduction {i} kind mismatch expected={decl['kind']} actual={intro.kind}",
            )
        # Alias text is a lookup label, not instance identity. A consistent
        # alias rename (RQ TableRef.name plus lineage/detailed table_alias and
        # edge via_table_alias) is legal; physical identity is bound through
        # structure, table path, TableRef columns and traced origins, while
        # cross-document alias consistency is enforced via ref_alias.
        # Table source path must match declaration (full path for dotted names,
        # otherwise last segment must equal declared table name).
        root_paths = _table_root_paths(structure, intro.table_id)
        def table_matches(path: tuple[str, ...]) -> bool:
            if "." in decl["table"]:
                return tuple(decl["table"].split(".")) == path
            return bool(path) and path[-1] == decl["table"]
        if not any(table_matches(p) for p in root_paths):
            raise OracleError(
                E_INSTANCE,
                f"introduction {i} physical path {sorted(root_paths)!r} does not match declared table {decl['table']!r}",
            )
        idents = _intro_physical_identities(structure, intro)
        if len(idents) != 1:
            raise OracleError(
                E_INSTANCE,
                f"introduction {i} ({intro.alias}) maps to multiple physical origins {sorted(idents)!r}",
            )
        ident = next(iter(idents))
        if not table_matches(ident[0]):
            raise OracleError(
                E_INSTANCE,
                f"introduction {i} resolved physical path {ident[0]} does not match declared table {decl['table']!r}",
            )
        ekey = (decl["table"], decl["ref"])
        prev = exp_to_act.get(ekey)
        if prev is not None and prev != ident:
            raise OracleError(
                E_INSTANCE,
                f"symbolic instance {ekey} maps to two actual origins {prev} and {ident}",
            )
        prev_exp = act_to_exp.get(ident)
        if prev_exp is not None and prev_exp != ekey:
            raise OracleError(
                E_INSTANCE,
                f"actual origin {ident} reused by distinct symbolic instances {prev_exp} and {ekey}",
            )
        exp_to_act[ekey] = ident
        act_to_exp[ident] = ekey
        intros.append({
            "ordinal": i,
            "declaration": decl,
            "expected_ref": decl["ref"],
            "table": decl["table"],
            "alias": intro.alias,
            "kind": intro.kind,
            "actual_table_id": intro.table_id,
            "actual_table_ref_id": intro.table_ref_id,
            "actual_columns": list(intro.columns),
            "physical_identity": ident,
        })

    return FrozenInstanceMapping(
        exp_to_act=MappingProxyType(dict(exp_to_act)),
        act_to_exp=MappingProxyType(dict(act_to_exp)),
        intros=tuple(MappingProxyType(copy.deepcopy(x)) for x in intros),
        declarations=tuple(MappingProxyType(copy.deepcopy(d)) for d in decls),
        ref_alias=structure.ref_alias,
    )


def build_context(case: dict[str, Any], rq_doc: Any) -> VerificationContext:
    structure = parse_rq_structure(rq_doc)
    decls = case.get("instance_declarations") if isinstance(case, dict) else None
    if not isinstance(decls, list):
        raise OracleError(E_INSTANCE, "case lacks instance_declarations")
    mapping = build_instance_mapping(decls, structure)
    # Validate predicate expectation internal consistency against declarations.
    preds = case.get("predicate_expectations") if isinstance(case, dict) else None
    if preds is None:
        preds = []
    if not isinstance(preds, list):
        raise OracleError(E_PRED_EXPECT, "predicate_expectations malformed")
    # Each expected join corresponds in order to a JOIN introduction and its
    # declared symbolic right instance.
    join_decls = [d for d in decls if isinstance(d, dict) and d.get("kind") == "join"]
    exp_joins = [p for p in preds if isinstance(p, dict) and p.get("kind") == "join"]
    if len(exp_joins) != len(join_decls):
        raise OracleError(
            E_PRED_EXPECT,
            f"expected join predicate count {len(exp_joins)} disagrees with join declarations {len(join_decls)}",
        )
    for idx, (p, d) in enumerate(zip(exp_joins, join_decls)):
        if p.get("table") != d.get("table") or p.get("right_ref") != d.get("ref") or p.get("alias") != d.get("alias"):
            raise OracleError(
                E_PRED_EXPECT,
                f"expected join predicate {idx} identity {p.get('table')}/{p.get('right_ref')}/{p.get('alias')} "
                f"disagrees with declaration {d.get('table')}/{d.get('ref')}/{d.get('alias')}",
            )
    ctx = VerificationContext(
        mapping=mapping, structure=structure, build_checks=1 + len(decls)
    )
    ctx.obligations["instance_mapping"] = len(decls)
    return ctx


# ---------------------------------------------------------------------------
# Predicate expression parsing / comparison
# ---------------------------------------------------------------------------

def _canon_rq_literal(expr: dict[str, Any]) -> Any:
    val = expr.get("value")
    lk = expr.get("literal_kind")
    if lk in ("int", "integer"):
        try:
            return int(val) if not isinstance(val, bool) else int(val)
        except Exception as exc:  # noqa: BLE001
            raise OracleError(E_PRED_MALFORMED, f"invalid int literal {val!r}") from exc
    if lk in ("float", "decimal", "real"):
        try:
            return float(val)
        except Exception as exc:  # noqa: BLE001
            raise OracleError(E_PRED_MALFORMED, f"invalid float literal {val!r}") from exc
    if lk in ("bool", "boolean"):
        if isinstance(val, bool):
            return val
        if isinstance(val, str):
            if val.lower() in ("true", "1"):
                return True
            if val.lower() in ("false", "0"):
                return False
        raise OracleError(E_PRED_MALFORMED, f"invalid bool literal {val!r}")
    if lk in ("null", "none"):
        return None
    if lk in ("string", "str", "text"):
        if not isinstance(val, str):
            raise OracleError(E_PRED_MALFORMED, f"invalid string literal {val!r}")
        return val
    if isinstance(val, (int, float, bool)) or val is None:
        return val
    if not isinstance(val, str):
        raise OracleError(E_PRED_MALFORMED, f"literal value malformed {val!r}")
    return val


def _symbolic_from_cid(
    ctx: VerificationContext,
    cid: Any,
    visiting: frozenset[int],
) -> dict[str, Any]:
    structure = ctx.structure
    if not isinstance(cid, int) or isinstance(cid, bool):
        raise OracleError(E_UNKNOWN_CID, f"column_ref id must be integer, got {cid!r}")
    if cid in visiting:
        raise OracleError(E_CYCLE, f"cyclic computed column reference at {cid}")
    if cid not in structure.registry:
        raise OracleError(E_UNKNOWN_CID, f"column_ref cid {cid} does not exist")
    origin = structure.registry[cid]["origin"]
    okind = origin.get("kind")
    if okind in ("table_column", "table_wildcard"):
        traced = trace_cid(structure, cid)
        if len(traced["origins"]) != 1:
            raise OracleError(
                E_INSTANCE,
                f"cid {cid} resolves to multiple physical origins {traced['origins']!r}",
            )
        ptid, ptref, pcol = traced["origins"][0]
        meta = structure.tables.get(ptid)
        if meta is None or meta["kind"] != "extern_ref":
            raise OracleError(E_INSTANCE, f"cid {cid} origin table {ptid} is not external")
        sym = ctx.mapping.expected_for_actual(tuple(meta["path"]), ptid, ptref)
        if sym is None:
            raise OracleError(
                E_INSTANCE,
                f"actual origin path={list(meta['path'])} table_id={ptid} ref={ptref} "
                f"has no declared symbolic instance",
            )
        if okind == "table_wildcard" or traced["wildcard"]:
            return {"kind": "column", "table": sym[0], "ref": sym[1], "column": None}
        return {"kind": "column", "table": sym[0], "ref": sym[1], "column": pcol}
    if okind == "computed":
        return parse_predicate_expr(
            ctx, origin.get("expr"), allowed_cids=None, stage="computed",
            visiting=visiting | {cid}, direct_cids=None,
        )
    raise OracleError(E_REGISTRY, f"cid {cid} unknown origin kind {okind!r}")


def parse_predicate_expr(
    ctx: VerificationContext,
    expr: Any,
    *,
    allowed_cids: frozenset[int] | None,
    stage: str,
    visiting: frozenset[int] = frozenset(),
    direct_cids: list[int] | None = None,
) -> dict[str, Any]:
    """Recursively parse a real RQ predicate expression into a symbolic tree."""
    if not isinstance(expr, dict):
        raise OracleError(E_PRED_MALFORMED, f"{stage}: predicate expression not an object")
    kind = expr.get("kind")
    if kind == "column_ref":
        cid = expr.get("id")
        if not isinstance(cid, int) or isinstance(cid, bool):
            raise OracleError(E_UNKNOWN_CID, f"{stage}: column_ref id malformed {cid!r}")
        if cid not in ctx.structure.registry:
            raise OracleError(E_UNKNOWN_CID, f"{stage}: column_ref cid {cid} does not exist")
        if allowed_cids is not None and cid not in allowed_cids:
            raise OracleError(E_STAGE, f"{stage}: cid {cid} is not available at this stage")
        if direct_cids is not None:
            direct_cids.append(cid)
        return _symbolic_from_cid(ctx, cid, visiting)
    if kind == "literal":
        return {"kind": "literal", "value": _canon_rq_literal(expr)}
    if kind == "binary":
        op = expr.get("op")
        if not isinstance(op, str) or not op:
            raise OracleError(E_PRED_MALFORMED, f"{stage}: binary operator missing")
        left = parse_predicate_expr(
            ctx, expr.get("left"), allowed_cids=allowed_cids, stage=stage,
            visiting=visiting, direct_cids=direct_cids,
        )
        right = parse_predicate_expr(
            ctx, expr.get("right"), allowed_cids=allowed_cids, stage=stage,
            visiting=visiting, direct_cids=direct_cids,
        )
        return {"kind": "binary", "op": op, "left": left, "right": right}
    if kind == "unary":
        op = expr.get("op")
        if not isinstance(op, str) or not op:
            raise OracleError(E_PRED_MALFORMED, f"{stage}: unary operator missing")
        inner_raw = expr.get("expr", expr.get("operand"))
        inner = parse_predicate_expr(
            ctx, inner_raw, allowed_cids=allowed_cids, stage=stage,
            visiting=visiting, direct_cids=direct_cids,
        )
        return {"kind": "unary", "op": op, "expr": inner}
    raise OracleError(E_PRED_MALFORMED, f"{stage}: unsupported expression kind {kind!r}")


def predicate_exprs_equal(actual: Any, expected: Any) -> bool:
    """Conservative structural comparison; only top/nested '==' may swap sides."""
    if not isinstance(actual, dict) or not isinstance(expected, dict):
        return False
    ak, ek = actual.get("kind"), expected.get("kind")
    if ak != ek:
        return False
    if ak == "column":
        return (
            actual.get("table") == expected.get("table")
            and actual.get("ref") == expected.get("ref")
            and actual.get("column") == expected.get("column")
        )
    if ak == "literal":
        return _lit_equal(actual.get("value"), expected.get("value"))
    if ak == "binary":
        if actual.get("op") != expected.get("op"):
            return False
        if predicate_exprs_equal(actual.get("left"), expected.get("left")) and \
           predicate_exprs_equal(actual.get("right"), expected.get("right")):
            return True
        if actual.get("op") == "==":
            return (
                predicate_exprs_equal(actual.get("left"), expected.get("right"))
                and predicate_exprs_equal(actual.get("right"), expected.get("left"))
            )
        return False
    if ak == "unary":
        return actual.get("op") == expected.get("op") and \
            predicate_exprs_equal(actual.get("expr"), expected.get("expr"))
    return False


def _canon_expected_expr(node: Any) -> dict[str, Any]:
    if not isinstance(node, dict):
        raise OracleError(E_PRED_EXPECT, "expected predicate node malformed")
    kind = node.get("kind")
    if kind == "column":
        return {
            "kind": "column", "table": node.get("table"),
            "ref": node.get("ref"), "column": node.get("column"),
        }
    if kind == "literal":
        return {"kind": "literal", "value": node.get("value")}
    if kind == "binary":
        return {
            "kind": "binary", "op": node.get("op"),
            "left": _canon_expected_expr(node.get("left")),
            "right": _canon_expected_expr(node.get("right")),
        }
    if kind == "unary":
        return {
            "kind": "unary", "op": node.get("op"),
            "expr": _canon_expected_expr(node.get("expr")),
        }
    raise OracleError(E_PRED_EXPECT, f"expected predicate kind {kind!r} unsupported")


def symbolic_leaves(tree: Any, out: list[tuple[str, str, str | None]] | None = None) -> list[tuple[str, str, str | None]]:
    out = [] if out is None else out
    if not isinstance(tree, dict):
        return out
    kind = tree.get("kind")
    if kind == "column":
        leaf = (tree.get("table"), tree.get("ref"), tree.get("column"))
        if leaf not in out:
            out.append(leaf)
    elif kind == "binary":
        symbolic_leaves(tree.get("left"), out)
        symbolic_leaves(tree.get("right"), out)
    elif kind == "unary":
        symbolic_leaves(tree.get("expr"), out)
    return out


def expected_predicate_origins(case: dict[str, Any]) -> list[tuple[str, str, str | None]]:
    """Derive independent expected predicate physical origins from model expressions."""
    expectations = case.get("predicate_expectations") or []
    derived: list[tuple[str, str, str | None]] = []
    for p in expectations:
        if not isinstance(p, dict):
            raise OracleError(E_PRED_EXPECT, "predicate expectation entry malformed")
        kind = p.get("kind")
        if kind not in ("join", "filter"):
            raise OracleError(E_PRED_EXPECT, f"predicate expectation kind {kind!r} unsupported")
        cond = _canon_expected_expr(p.get("condition"))
        for leaf in symbolic_leaves(cond):
            if leaf not in derived:
                derived.append(leaf)
    if not derived and not expectations:
        # Legacy fixed cases may carry only predicate_origins.
        for o in case.get("predicate_origins") or []:
            if isinstance(o, dict):
                tup = (o.get("table"), o.get("ref"), o.get("column"))
                if tup not in derived:
                    derived.append(tup)
    legacy = [
        (o.get("table"), o.get("ref"), o.get("column"))
        for o in case.get("predicate_origins") or [] if isinstance(o, dict)
    ]
    if expectations and legacy and sorted(map(repr, legacy)) != sorted(map(repr, derived)):
        raise OracleError(
            E_PRED_EXPECT,
            f"predicate_origins {legacy!r} disagree with derived predicate leaves {derived!r}",
        )
    return derived


# ---------------------------------------------------------------------------
# Shared helpers
# ---------------------------------------------------------------------------

def _bump(ctx: VerificationContext | None, key: str, n: int = 1) -> None:
    if ctx is not None and n:
        ctx.obligations[key] = ctx.obligations.get(key, 0) + n


def _leaf_identity(
    ctx: VerificationContext, leaf: Any, where: str
) -> tuple[tuple[tuple[str, ...], int, int], Any]:
    if not (isinstance(leaf, (tuple, list)) and len(leaf) == 3):
        raise OracleError(E_PRED_EXPECT, f"{where}: expected origin leaf malformed {leaf!r}")
    et, eref, ecol = leaf
    if not isinstance(et, str) or not isinstance(eref, str):
        raise OracleError(E_PRED_EXPECT, f"{where}: expected origin table/ref malformed {leaf!r}")
    ident = ctx.mapping.resolve_expected(et, eref)
    if ident is None:
        raise OracleError(
            E_INSTANCE,
            f"{where}: expected symbolic instance {et}/{eref} has no frozen actual binding",
        )
    return ident, ecol


def _source_shape(
    src: Any,
    role: str,
    where: str,
    errors: list[str],
) -> tuple[tuple[str, ...], int, int, str | None, bool] | None:
    """Validate one extern table source entry; return physical tuple or None."""
    if not isinstance(src, dict):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source entry not an object"))
        return None
    ok = True
    if src.get("kind") != "extern_table":
        errors.append(_err(E_PRED_SOURCE, f"{where}: source kind {src.get('kind')!r} not extern_table"))
        ok = False
    if src.get("role") != role:
        errors.append(_err(E_PRED_SOURCE, f"{where}: source role {src.get('role')!r} expected {role!r}"))
        ok = False
    path_raw = src.get("table_path")
    if not isinstance(path_raw, list) or not path_raw or not all(isinstance(x, str) and x for x in path_raw):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source table_path malformed {path_raw!r}"))
        return None
    path = tuple(path_raw)
    tid, tref = src.get("table_id"), src.get("table_ref_id")
    if not isinstance(tid, int) or isinstance(tid, bool):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source table_id malformed {tid!r}"))
        ok = False
    if not isinstance(tref, int) or isinstance(tref, bool):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source table_ref_id malformed {tref!r}"))
        ok = False
    alias = src.get("table_alias")
    if alias is not None and (not isinstance(alias, str) or not alias):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source table_alias malformed {alias!r}"))
        ok = False
    col = src.get("column")
    if col is not None and (not isinstance(col, str) or not col):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source column malformed {col!r}"))
        ok = False
    isw = src.get("is_wildcard")
    if not isinstance(isw, bool):
        errors.append(_err(E_PRED_SOURCE, f"{where}: source is_wildcard not bool"))
        ok = False
        isw = False
    if isw:
        if col is not None:
            errors.append(_err(E_PRED_SOURCE, f"{where}: wildcard source carries column {col!r}"))
            ok = False
        qn = src.get("qualified_name")
        if not isinstance(qn, str) or not qn.endswith(".*"):
            errors.append(_err(E_PRED_SOURCE, f"{where}: wildcard qualified_name malformed {qn!r}"))
            ok = False
    else:
        if not isinstance(col, str) or not col:
            errors.append(_err(E_PRED_SOURCE, f"{where}: non-wildcard source column missing"))
            ok = False
            col = ""
        qn = src.get("qualified_name")
        exp_qn = ".".join(path) + "." + str(col)
        if qn != exp_qn:
            errors.append(_err(E_PRED_SOURCE, f"{where}: qualified_name {qn!r} expected {exp_qn!r}"))
            ok = False
    if not ok:
        return None
    return path, tid, tref, col, isw  # type: ignore[return-value]


def _match_source_list(
    ctx: VerificationContext,
    sources: Any,
    expected_leaves: list[Any],
    *,
    role: str,
    where: str,
    errors: list[str],
    missing_category: str,
    mismatch_category: str,
) -> bool:
    """Match physical sources against frozen-mapped expected origin leaves."""
    if not isinstance(sources, list):
        errors.append(_err(mismatch_category, f"{where}: sources not a list"))
        return False
    expected: list[tuple[tuple[tuple[str, ...], int, int], str | None]] = []
    map_ok = True
    for i, leaf in enumerate(expected_leaves):
        try:
            ident, ecol = _leaf_identity(ctx, leaf, f"{where} expected[{i}]")
        except OracleError as exc:
            errors.append(str(exc))
            map_ok = False
            continue
        expected.append((ident, ecol))
    if not map_ok:
        return False
    if len(expected) != len(sources):
        errors.append(
            _err(
                missing_category,
                f"{where}: source count expected={len(expected)} actual={len(sources)}",
            )
        )
        return False
    if not expected:
        return True
    parsed: list[tuple[int, tuple[tuple[str, ...], int, int, str | None, bool]]] = []
    for j, src in enumerate(sources):
        shape = _source_shape(src, role, f"{where} source[{j}]", errors)
        if shape is not None:
            parsed.append((j, shape))
    if len(parsed) != len(sources):
        return False
    # Bijection search; expected sizes are tiny in this language subset.
    used: dict[int, int] = {}

    def matches(exp_idx: int, shape: tuple[tuple[str, ...], int, int, str | None, bool]) -> bool:
        (epath, etid, etref), ecol = expected[exp_idx]
        spath, stid, stref, scol, sisw = shape
        if ecol is None:
            return sisw and scol is None and spath == epath and stid == etid and stref == etref
        return (not sisw) and scol == ecol and spath == epath and stid == etid and stref == etref

    def search(exp_idx: int) -> bool:
        if exp_idx == len(expected):
            return True
        for j in range(len(sources)):
            if j in used:
                continue
            if matches(exp_idx, parsed[j][1]):
                used[j] = exp_idx
                if search(exp_idx + 1):
                    return True
                del used[j]
        return False

    if not search(0):
        errors.append(
            _err(
                mismatch_category,
                f"{where}: sources do not match frozen expected origins "
                f"expected={expected_leaves!r} actual_tables="
                f"{[src.get('qualified_name') for src in sources if isinstance(src, dict)]!r}",
            )
        )
        return False
    return True


def _context_equal(a: FrozenInstanceMapping, b: FrozenInstanceMapping) -> bool:
    return (
        dict(a.exp_to_act) == dict(b.exp_to_act)
        and dict(a.act_to_exp) == dict(b.act_to_exp)
        and dict(a.ref_alias) == dict(b.ref_alias)
    )


def _recover_context_from_lineage(
    doc: dict[str, Any], case: dict[str, Any]
) -> VerificationContext:
    """Standalone-entry fallback: derive a frozen mapping from declarations
    and the actual physical source identities present in a lineage document.

    The shared acceptance path always passes a context built from the real RQ
    document; this fallback exists only so direct `verify_lineage` /
    `verify_detailed` calls have an explicit, frozen mapping input.
    """
    decls = case.get("instance_declarations")
    if not isinstance(decls, list) or not decls:
        raise OracleError(E_INSTANCE, "case lacks instance_declarations for frozen mapping")
    entries: list[dict[str, Any]] = []
    if isinstance(doc, dict):
        if doc.get("kind") == "detailed_lineage":
            lin = doc.get("lineage")
            if isinstance(lin, dict):
                doc = lin
        for col in doc.get("columns") or []:
            if isinstance(col, dict) and isinstance(col.get("sources"), list):
                entries.extend(s for s in col["sources"] if isinstance(s, dict))
        if isinstance(doc.get("predicate_sources"), list):
            entries.extend(s for s in doc["predicate_sources"] if isinstance(s, dict))
        for node in doc.get("nodes") or []:
            if isinstance(node, dict) and node.get("kind") == "source_column":
                entries.append({
                    "kind": node.get("source_kind"),
                    "table_id": node.get("table_id"),
                    "table_ref_id": node.get("table_ref_id"),
                    "table_path": node.get("table_path"),
                    "table_alias": node.get("table_alias"),
                    "column": node.get("name"),
                    "is_wildcard": node.get("is_wildcard"),
                    "qualified_name": None,
                })
    identities: dict[tuple[tuple[str, ...], int, int], set[str]] = {}
    for src in entries:
        path = src.get("table_path")
        tid, tref = src.get("table_id"), src.get("table_ref_id")
        if not isinstance(path, list) or not path or not isinstance(tid, int) or not isinstance(tref, int):
            continue
        key = (tuple(str(x) for x in path), tid, tref)
        alias = src.get("table_alias")
        identities.setdefault(key, set())
        if isinstance(alias, str) and alias:
            identities[key].add(alias)
    exp_to_act: dict[tuple[str, str], tuple[tuple[str, ...], int, int]] = {}
    act_to_exp: dict[tuple[tuple[str, ...], int, int], tuple[str, str]] = {}
    for i, d in enumerate(decls):
        if not isinstance(d, dict):
            raise OracleError(E_INSTANCE, f"declaration {i} malformed")
        table, ref, alias = d.get("table"), d.get("ref"), d.get("alias")
        if not all(isinstance(x, str) and x for x in (table, ref, alias)):
            raise OracleError(E_INSTANCE, f"declaration {i} malformed")
        candidates: list[tuple[tuple[str, ...], int, int]] = []
        for key, aliases in identities.items():
            path = key[0]
            table_ok = (
                tuple(table.split(".")) == path if "." in table else (bool(path) and path[-1] == table)
            )
            if table_ok:
                candidates.append(key)
        if len(candidates) > 1:
            narrowed = [k for k in candidates if alias in identities[k]]
            if narrowed:
                candidates = narrowed
        unique = sorted(set(candidates))
        if len(unique) != 1:
            raise OracleError(
                E_INSTANCE,
                f"declaration {i} {table}/{alias} maps to ambiguous/absent physical sources {unique!r}",
            )
        ident = unique[0]
        ekey = (table, ref)
        prev = exp_to_act.get(ekey)
        if prev is not None and prev != ident:
            raise OracleError(E_INSTANCE, f"symbolic instance {ekey} maps to multiple actual identities")
        pex = act_to_exp.get(ident)
        if pex is not None and pex != ekey:
            raise OracleError(E_INSTANCE, f"actual identity {ident} reused by {pex} and {ekey}")
        exp_to_act[ekey] = ident
        act_to_exp[ident] = ekey
    return VerificationContext(
        mapping=FrozenInstanceMapping(
            exp_to_act=MappingProxyType(exp_to_act),
            act_to_exp=MappingProxyType(act_to_exp),
            intros=(),
            declarations=tuple(MappingProxyType(copy.deepcopy(d)) for d in decls if isinstance(d, dict)),
            ref_alias=MappingProxyType({}),
        ),
        structure=None,  # type: ignore[arg-type]
        build_checks=len(decls),
    )


# ---------------------------------------------------------------------------
# RQ verification
# ---------------------------------------------------------------------------

def _literal_token(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


def verify_rq(
    doc: dict[str, Any],
    case: dict[str, Any],
    ctx: VerificationContext | None = None,
) -> tuple[list[str], int]:
    """Verify RQ output provenance and JOIN/FILTER predicate semantics.

    The expected->actual instance mapping is frozen before looking at any
    output.  A legacy mutable mapper object passed as ``ctx`` is intentionally
    not trusted; a fresh frozen context is built from declarations + doc.
    """
    errors: list[str] = []
    checks = 0
    try:
        structure = parse_rq_structure(doc)
    except OracleError as exc:
        return [str(exc)], 1
    if isinstance(ctx, VerificationContext):
        try:
            fresh = build_instance_mapping(case.get("instance_declarations"), structure)
            if not _context_equal(fresh, ctx.mapping):
                errors.append(
                    _err(
                        E_INSTANCE,
                        "RQ introduction structure mapping disagrees with frozen instance mapping",
                    )
                )
        except OracleError as exc:
            errors.append(str(exc))
        mapping = ctx.mapping
        run_ctx = ctx
    else:
        try:
            run_ctx = build_context(case, doc)
        except OracleError as exc:
            return [str(exc)], 1
        mapping = run_ctx.mapping
        structure = run_ctx.structure
        checks += run_ctx.build_checks
    checks += 1
    items = case.get("expected_items") or []
    if not isinstance(items, list):
        return errors + [_err(E_OUTPUT, "case expected_items malformed")], checks
    if len(structure.final_select_cids) != len(items):
        errors.append(
            _err(
                E_OUTPUT,
                f"RQ output count expected={len(items)} actual={len(structure.final_select_cids)}",
            )
        )
    for ordinal in range(min(len(items), len(structure.final_select_cids))):
        item = items[ordinal]
        checks += 1
        _bump(run_ctx, "rq_output")
        if not isinstance(item, dict):
            errors.append(_err(E_OUTPUT, f"rq output {ordinal} expectation malformed"))
            continue
        ek = item.get("kind")
        relcol = structure.final_relation_columns[ordinal]
        if ek == "single":
            if relcol.get("kind") != "single" or relcol.get("name") != item.get("name"):
                errors.append(
                    _err(
                        E_OUTPUT,
                        f"rq output {ordinal} name/kind mismatch: {relcol!r} vs {item.get('name')!r}",
                    )
                )
                continue
        elif ek == "wildcard":
            if relcol.get("kind") != "wildcard":
                errors.append(
                    _err(E_OUTPUT, f"rq output {ordinal} expected wildcard, got {relcol!r}")
                )
                continue
        else:
            errors.append(_err(E_OUTPUT, f"rq output {ordinal} kind {ek!r} unsupported"))
            continue
        cid = structure.final_select_cids[ordinal]
        try:
            actual = trace_cid(structure, cid)
        except OracleError as exc:
            errors.append(str(exc))
            continue
        origin = item.get("origin") or {}
        if not isinstance(origin, dict):
            errors.append(_err(E_OUTPUT, f"rq output {ordinal} origin malformed"))
            continue
        exp_origins = list(origin.get("origins") or [])
        # Validate every actual physical origin is reachable and maps back to a
        # declared symbolic instance through the frozen mapping.
        actual_phys: list[tuple[tuple[tuple[str, ...], int, int], str | None, bool]] = []
        trace_ok = True
        for tid, tref, col in actual.get("origins", []):
            meta = structure.tables.get(tid)
            if meta is None or meta.get("kind") != "extern_ref":
                errors.append(
                    _err(E_GRAPH_SRC, f"rq output {ordinal}: traced origin table {tid} is not external")
                )
                trace_ok = False
                continue
            ident = (tuple(meta["path"]), tid, tref)
            if mapping.expected_for_actual(*ident) is None:
                errors.append(
                    _err(
                        E_INSTANCE,
                        f"rq output {ordinal}: actual origin {ident} has no declared symbolic instance",
                    )
                )
                trace_ok = False
            isw = bool(actual.get("wildcard"))
            if col is None and not isw:
                # table_wildcard origins have col None and wildcard True
                errors.append(_err(E_OUTPUT, f"rq output {ordinal}: null column on non-wildcard origin"))
                trace_ok = False
            actual_phys.append((ident, col, isw))
        if not trace_ok:
            continue
        if bool(actual.get("wildcard")) != (ek == "wildcard"):
            errors.append(_err(E_OUTPUT, f"rq output {ordinal} wildcard flag mismatch"))
        if len(actual_phys) != len(exp_origins):
            errors.append(
                _err(
                    E_OUTPUT,
                    f"rq output {ordinal} origin count expected={len(exp_origins)} actual={len(actual_phys)}",
                )
            )
        else:
            # bijection matching using frozen mapping and expected columns
            expected_resolved: list[tuple[tuple[tuple[str, ...], int, int], str | None]] = []
            ok_map = True
            for i, leaf in enumerate(exp_origins):
                try:
                    expected_resolved.append(_leaf_identity(run_ctx, leaf, f"rq output {ordinal} expected[{i}]"))
                except OracleError as exc:
                    errors.append(str(exc))
                    ok_map = False
            if ok_map:
                used: set[int] = set()

                def m(exp_idx: int, act: tuple[tuple[tuple[str, ...], int, int], str | None, bool]) -> bool:
                    (epath, etid, etref), ecol = expected_resolved[exp_idx]
                    (apath, atid, atref), acol, aisw = act
                    if (apath, atid, atref) != (epath, etid, etref):
                        return False
                    if ecol is None:
                        return aisw is True and acol is None
                    return aisw is False and acol == ecol

                def search(i: int) -> bool:
                    if i == len(expected_resolved):
                        return True
                    for j, act in enumerate(actual_phys):
                        if j in used:
                            continue
                        if m(i, act):
                            used.add(j)
                            if search(i + 1):
                                return True
                            used.remove(j)
                    return False

                if not search(0):
                    errors.append(
                        _err(
                            E_OUTPUT,
                            f"rq output {ordinal} origins disagree with frozen mapping "
                            f"expected={exp_origins!r} actual={actual_phys!r}",
                        )
                    )
        exp_ops = list(origin.get("ops") or [])
        exp_lits = [str(x) for x in (origin.get("lits") or [])]
        if list(actual.get("ops") or []) != exp_ops:
            errors.append(
                _err(
                    E_OUTPUT,
                    f"rq output {ordinal} ops mismatch expected={exp_ops} actual={actual.get('ops')}",
                )
            )
        if [str(x) for x in (actual.get("lits") or [])] != exp_lits:
            errors.append(
                _err(
                    E_OUTPUT,
                    f"rq output {ordinal} literal mismatch expected={exp_lits} actual={actual.get('lits')}",
                )
            )

    # ------------------------------------------------------------------
    # Predicate expectations, JOIN filters and FILTER transforms
    # ------------------------------------------------------------------
    expectations = case.get("predicate_expectations")
    if expectations is None:
        expectations = []
    if not isinstance(expectations, list) or not all(isinstance(p, dict) for p in expectations):
        errors.append(_err(E_PRED_EXPECT, "predicate_expectations malformed"))
        expectations = []
    exp_joins = [p for p in expectations if p.get("kind") == "join"]
    exp_filters = [p for p in expectations if p.get("kind") == "filter"]
    if len(exp_joins) + len(exp_filters) != len(expectations):
        errors.append(_err(E_PRED_EXPECT, "predicate_expectations contains unknown kind"))
    # JOIN arity/completeness: every actual top JOIN needs a declared
    # expectation; every expected join must correspond to an actual JOIN intro
    # (also checked by build_context) and carry a real filter expression.
    checks += 1
    if len(exp_joins) != len(structure.top_joins):
        errors.append(
            _err(
                E_MISSING_JOIN_FILTER if len(structure.top_joins) > len(exp_joins) else E_JOIN_PRED,
                f"JOIN predicate count expected={len(exp_joins)} actual_joins={len(structure.top_joins)}",
            )
        )
    if len(exp_filters) != len(structure.top_filters):
        errors.append(
            _err(
                E_MISSING_FILTER if len(structure.top_filters) > len(exp_filters) else E_FILTER_PRED,
                f"FILTER predicate count expected={len(exp_filters)} actual_filters={len(structure.top_filters)}",
            )
        )
    for i, p in enumerate(exp_joins):
        checks += 1
        _bump(run_ctx, "join_predicate")
        _bump(run_ctx, "rq_predicate")
        if i >= len(structure.top_joins):
            errors.append(_err(E_JOIN_PRED, f"join[{i}] missing actual JOIN transform"))
            continue
        tr = structure.top_joins[i]
        if tr.get("side") != "inner":
            errors.append(_err(E_JOIN_PRED, f"join[{i}] side {tr.get('side')!r} not inner"))
        filt = tr.get("filter")
        if filt is None or (isinstance(filt, dict) and not filt):
            errors.append(_err(E_MISSING_JOIN_FILTER, f"join[{i}] lacks filter predicate"))
            continue
        allowed = structure.join_allowed[i] if i < len(structure.join_allowed) else frozenset()
        try:
            parsed = parse_predicate_expr(
                run_ctx, filt, allowed_cids=allowed, stage=f"join[{i}]"
            )
            expected_cond = _canon_expected_expr(p.get("condition"))
        except OracleError as exc:
            errors.append(str(exc))
            continue
        if not predicate_exprs_equal(parsed, expected_cond):
            errors.append(
                _err(
                    E_JOIN_PRED,
                    f"join[{i}] predicate mismatch expected={expected_cond!r} actual={parsed!r}",
                )
            )
    for i, p in enumerate(exp_filters):
        checks += 1
        _bump(run_ctx, "filter_predicate")
        _bump(run_ctx, "rq_predicate")
        if i >= len(structure.top_filters):
            errors.append(_err(E_FILTER_PRED, f"filter[{i}] missing actual FILTER transform"))
            continue
        tr = structure.top_filters[i]
        expr = tr.get("expr")
        if expr is None or (isinstance(expr, dict) and not expr):
            errors.append(_err(E_MISSING_FILTER, f"filter[{i}] lacks predicate expression"))
            continue
        allowed = structure.filter_allowed[i] if i < len(structure.filter_allowed) else frozenset()
        try:
            parsed = parse_predicate_expr(
                run_ctx, expr, allowed_cids=allowed, stage=f"filter[{i}]"
            )
            expected_cond = _canon_expected_expr(p.get("condition"))
        except OracleError as exc:
            errors.append(str(exc))
            continue
        if not predicate_exprs_equal(parsed, expected_cond):
            errors.append(
                _err(
                    E_FILTER_PRED,
                    f"filter[{i}] predicate mismatch expected={expected_cond!r} actual={parsed!r}",
                )
            )
    return errors, checks


# ---------------------------------------------------------------------------
# Lineage graph validation
# ---------------------------------------------------------------------------

_EDGE_ROLES = frozenset(("direct", "window_context", "relation_level", "predicate"))
_NODE_KINDS = frozenset(("output_column", "column", "source_column", "relation_input"))


def _validate_span_obj(span: Any, where: str, errors: list[str]) -> None:
    if not isinstance(span, dict):
        errors.append(_err(E_GRAPH, f"{where}: span malformed"))
        return
    start, end = span.get("start"), span.get("end")
    if not isinstance(start, int) or isinstance(start, bool) or not isinstance(end, int) or isinstance(end, bool):
        errors.append(_err(E_GRAPH, f"{where}: span bounds malformed"))
    elif start < 0 or end < start:
        errors.append(_err(E_GRAPH, f"{where}: span range invalid"))


def _validate_graph(
    doc: dict[str, Any],
    columns: list[Any],
    ctx: VerificationContext,
    errors: list[str],
    *,
    detailed: bool,
) -> dict[str, Any] | None:
    where = "detailed lineage graph" if detailed else "lineage graph"
    nodes = doc.get("nodes")
    if not isinstance(nodes, list) or not nodes:
        errors.append(_err(E_GRAPH, f"{where}: nodes missing/empty"))
        return None
    node_by_id: dict[int, dict[str, Any]] = {}
    out_nodes: dict[int, dict[str, Any]] = {}
    for node in nodes:
        if not isinstance(node, dict):
            errors.append(_err(E_GRAPH, f"{where}: node not an object"))
            return None
        nid = node.get("id")
        if not isinstance(nid, int) or isinstance(nid, bool) or nid < 0:
            errors.append(_err(E_GRAPH, f"{where}: node id malformed {nid!r}"))
            return None
        if nid in node_by_id:
            errors.append(_err(E_GRAPH, f"{where}: duplicate node id {nid}"))
            return None
        node_by_id[nid] = node
        kind = node.get("kind")
        if kind not in _NODE_KINDS:
            errors.append(_err(E_GRAPH, f"{where}: node {nid} unknown kind {kind!r}"))
            return None
        if not isinstance(node.get("is_wildcard"), bool):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} is_wildcard not bool"))
            return None
        tp = node.get("table_path")
        if not isinstance(tp, list) or not all(isinstance(x, str) and x for x in tp):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} table_path malformed"))
            return None
        name = node.get("name")
        if name is not None and not isinstance(name, str):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} name malformed"))
            return None
        cid = node.get("cid")
        if cid is not None and (not isinstance(cid, int) or isinstance(cid, bool)):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} cid malformed"))
            return None
        for fld in ("table_id", "table_ref_id"):
            val = node.get(fld)
            if val is not None and (not isinstance(val, int) or isinstance(val, bool)):
                errors.append(_err(E_GRAPH, f"{where}: node {nid} {fld} malformed"))
                return None
        alias = node.get("table_alias")
        if alias is not None and not isinstance(alias, str):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} table_alias malformed"))
            return None
        oi = node.get("output_index")
        if oi is not None and (not isinstance(oi, int) or isinstance(oi, bool)):
            errors.append(_err(E_GRAPH, f"{where}: node {nid} output_index malformed"))
            return None
        if kind == "output_column":
            if not isinstance(oi, int) or isinstance(oi, bool) or not isinstance(cid, int) or isinstance(cid, bool):
                errors.append(_err(E_GRAPH, f"{where}: output node {nid} output_index/cid malformed"))
                return None
            if oi in out_nodes:
                errors.append(_err(E_GRAPH, f"{where}: duplicate output_column node index {oi}"))
                return None
            out_nodes[oi] = node
            if node.get("table_id") is not None or node.get("table_ref_id") is not None or tp:
                errors.append(_err(E_GRAPH, f"{where}: output node {nid} carries physical table fields"))
                return None
            if node.get("source_kind") is not None:
                errors.append(_err(E_GRAPH, f"{where}: output node {nid} carries source_kind"))
                return None
        elif kind == "column":
            if cid is None:
                errors.append(_err(E_GRAPH, f"{where}: column node {nid} cid missing"))
                return None
            if oi is not None:
                errors.append(_err(E_GRAPH, f"{where}: column node {nid} has output_index"))
                return None
            if tp:
                errors.append(_err(E_GRAPH, f"{where}: column node {nid} table_path nonempty"))
                return None
            if node.get("source_kind") is not None:
                errors.append(_err(E_GRAPH, f"{where}: column node {nid} carries source_kind"))
                return None
            if ctx.structure is not None:
                if cid not in ctx.structure.registry:
                    errors.append(_err(E_UNKNOWN_CID, f"{where}: column node {nid} cid {cid} unknown"))
                    return None
        elif kind == "relation_input":
            if cid is not None or oi is not None:
                errors.append(_err(E_GRAPH, f"{where}: relation_input node {nid} carries cid/output_index"))
                return None
            if tp or node.get("table_id") is not None or node.get("table_ref_id") is not None:
                errors.append(_err(E_GRAPH, f"{where}: relation_input node {nid} carries physical table fields"))
                return None
            if not node.get("is_wildcard"):
                errors.append(_err(E_GRAPH, f"{where}: relation_input node {nid} must be wildcard"))
                return None
        else:  # source_column
            if cid is not None or oi is not None:
                errors.append(_err(E_GRAPH, f"{where}: source node {nid} carries cid/output_index"))
                return None
            if node.get("source_kind") != "extern_table":
                errors.append(_err(E_GRAPH, f"{where}: source node {nid} source_kind malformed"))
                return None
            if not tp:
                errors.append(_err(E_GRAPH, f"{where}: source node {nid} table_path empty"))
                return None
            tid = node.get("table_id")
            tref = node.get("table_ref_id")
            if not isinstance(tid, int) or not isinstance(tref, int):
                errors.append(_err(E_GRAPH, f"{where}: source node {nid} table identity malformed"))
                return None
            if not isinstance(alias, str) or not alias:
                errors.append(_err(E_GRAPH, f"{where}: source node {nid} table_alias missing"))
                return None
            isw = bool(node.get("is_wildcard"))
            if isw:
                if name is not None:
                    errors.append(_err(E_GRAPH, f"{where}: wildcard source node {nid} has name {name!r}"))
                    return None
            else:
                if not isinstance(name, str) or not name:
                    errors.append(_err(E_GRAPH, f"{where}: source node {nid} column name missing"))
                    return None
            if ctx.structure is not None:
                meta = ctx.structure.tables.get(tid)
                if meta is None or meta.get("kind") != "extern_ref":
                    errors.append(
                        _err(E_GRAPH_SRC, f"{where}: source node {nid} table_id {tid} is not external")
                    )
                    return None
                if list(meta.get("path") or []) != list(tp):
                    errors.append(
                        _err(
                            E_GRAPH_SRC,
                            f"{where}: source node {nid} path {tp!r} disagrees with table {tid} path {meta.get('path')!r}",
                        )
                    )
                    return None
                ref_alias_expected = ctx.structure.ref_alias.get((tid, tref))
                if ref_alias_expected is not None and alias != ref_alias_expected:
                    errors.append(
                        _err(
                            E_INSTANCE,
                            f"{where}: source node {nid} table_alias {alias!r} disagrees "
                            f"with RQ TableRef alias {ref_alias_expected!r} for {(tid, tref)}",
                        )
                    )
                    return None
                if ctx.mapping.expected_for_actual(tuple(tp), tid, tref) is None:
                    errors.append(
                        _err(
                            E_GRAPH_SRC,
                            f"{where}: source node {nid} physical identity {(tuple(tp), tid, tref, name)!r} "
                            "is not a declared instance",
                        )
                    )
                    return None
    # Output graph node <-> summary column consistency
    if len(out_nodes) != len(columns):
        errors.append(
            _err(E_GRAPH, f"{where}: output_column nodes count={len(out_nodes)} expected columns={len(columns)}")
        )
        return None
    for idx, col in enumerate(columns):
        node = out_nodes.get(idx)
        if node is None:
            errors.append(_err(E_GRAPH, f"{where}: missing output_column node {idx}"))
            return None
        if not isinstance(col, dict):
            errors.append(_err(E_GRAPH, f"{where}: summary column {idx} malformed"))
            return None
        if node.get("cid") != col.get("cid"):
            errors.append(_err(E_GRAPH, f"{where}: output node {idx} cid mismatch"))
            return None
        if node.get("name") != col.get("name"):
            errors.append(_err(E_GRAPH, f"{where}: output node {idx} name mismatch"))
            return None
        if bool(node.get("is_wildcard")) != bool(col.get("is_wildcard")):
            errors.append(_err(E_GRAPH, f"{where}: output node {idx} wildcard flag mismatch"))
            return None
        if col.get("node_id") != node.get("id"):
            errors.append(_err(E_GRAPH, f"{where}: summary column {idx} node_id does not reference output node"))
            return None

    edges = doc.get("edges")
    if not isinstance(edges, list):
        errors.append(_err(E_GRAPH, f"{where}: edges missing"))
        return None
    seen_edges: set[tuple[Any, ...]] = set()
    for idx, e in enumerate(edges):
        if not isinstance(e, dict):
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} not an object"))
            return None
        src, dst = e.get("from_node"), e.get("to_node")
        if src not in node_by_id or dst not in node_by_id:
            errors.append(
                _err(E_DANGLING, f"{where}: edge {idx} references unknown node {src!r}->{dst!r}")
            )
            return None
        role = e.get("role")
        if role not in _EDGE_ROLES:
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} role {role!r} malformed"))
            return None
        trs = e.get("transforms")
        if not isinstance(trs, list) or not all(isinstance(t, str) for t in trs):
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} transforms malformed"))
            return None
        via_ref = e.get("via_table_ref_id")
        via_alias = e.get("via_table_alias")
        if via_ref is not None and (not isinstance(via_ref, int) or isinstance(via_ref, bool)):
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} via_table_ref_id malformed"))
            return None
        if via_alias is not None and not isinstance(via_alias, str):
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} via_table_alias malformed"))
            return None
        if (via_ref is None) != (via_alias is None):
            errors.append(_err(E_GRAPH, f"{where}: edge {idx} has half-specified via identity"))
            return None
        target = node_by_id.get(dst)
        if target is not None and target.get("kind") == "source_column":
            if via_ref != target.get("table_ref_id") or via_alias != target.get("table_alias"):
                errors.append(
                    _err(
                        E_GRAPH_SRC,
                        f"{where}: edge {idx} via identity {(via_ref, via_alias)!r} disagrees with "
                        f"target source node {(target.get('table_ref_id'), target.get('table_alias'))!r}",
                    )
                )
                return None
        if via_ref is not None and via_alias is not None and ctx.structure is not None:
            aliases_for_ref = {
                alias for (tid, tref), alias in ctx.structure.ref_alias.items() if tref == via_ref
            }
            if aliases_for_ref and via_alias not in aliases_for_ref:
                errors.append(
                    _err(
                        E_GRAPH_SRC,
                        f"{where}: edge {idx} via alias {via_alias!r} not declared for ref id {via_ref}",
                    )
                )
                return None
        key = (src, dst, role, tuple(trs), via_ref, via_alias)
        if key in seen_edges:
            errors.append(_err(E_GRAPH, f"{where}: duplicate edge {idx}"))
            return None
        seen_edges.add(key)
    return {"node_by_id": node_by_id, "out_nodes": out_nodes, "edges": edges}


def _direct_reachable_sources(
    graph: dict[str, Any], start_id: int
) -> list[tuple[int, dict[str, Any]]]:
    node_by_id = graph["node_by_id"]
    adj: dict[int, list[int]] = {}
    for e in graph["edges"]:
        if e.get("role") != "direct":
            continue
        adj.setdefault(e["from_node"], []).append(e["to_node"])
    seen = {start_id}
    stack = [start_id]
    while stack:
        cur = stack.pop()
        for nxt in adj.get(cur, []):
            if nxt not in seen and nxt in node_by_id:
                seen.add(nxt)
                stack.append(nxt)
    return [
        (nid, node_by_id[nid])
        for nid in sorted(seen)
        if node_by_id[nid].get("kind") == "source_column"
    ]


def _source_node_matches(
    ctx: VerificationContext,
    node: dict[str, Any],
    ident: tuple[tuple[str, ...], int, int],
    ecol: str | None,
) -> bool:
    path, tid, tref = ident
    if node.get("kind") != "source_column":
        return False
    if tuple(node.get("table_path") or ()) != path:
        return False
    if node.get("table_id") != tid or node.get("table_ref_id") != tref:
        return False
    if ecol is None:
        return node.get("is_wildcard") is True and node.get("name") is None
    return node.get("is_wildcard") is False and node.get("name") == ecol


# ---------------------------------------------------------------------------
# Lineage verification
# ---------------------------------------------------------------------------

def verify_lineage(
    doc: dict[str, Any],
    case: dict[str, Any],
    ctx: VerificationContext | VerificationContext | None = None,
) -> tuple[list[str], int]:
    errors: list[str] = []
    checks = 0
    if not isinstance(doc, dict) or doc.get("kind") != "query_lineage":
        return [_err(E_GRAPH, "lineage doc kind wrong")], 1
    if isinstance(ctx, VerificationContext):
        run_ctx = ctx
    elif isinstance(ctx, dict) and ctx.get("kind") == "query":
        try:
            run_ctx = build_context(case, ctx)
        except OracleError as exc:
            return [str(exc)], 1
        checks += run_ctx.build_checks
    else:
        try:
            run_ctx = _recover_context_from_lineage(doc, case)
        except OracleError as exc:
            return [str(exc)], 1
        checks += run_ctx.build_checks
    # source_tables
    st_list = doc.get("source_tables")
    tables: dict[int, tuple[str, ...]] = {}
    if not isinstance(st_list, list):
        return errors + [_err(E_GRAPH, "lineage source_tables malformed")], checks + 1
    checks += 1
    for entry in st_list:
        if not isinstance(entry, dict):
            errors.append(_err(E_GRAPH, "lineage source_tables entry malformed"))
            continue
        if entry.get("kind") != "extern_table":
            errors.append(_err(E_GRAPH, f"lineage source_tables entry kind {entry.get('kind')!r}"))
        tid = entry.get("table_id")
        path_raw = entry.get("path")
        if not isinstance(tid, int) or isinstance(tid, bool) or tid in tables:
            errors.append(_err(E_GRAPH, f"lineage source_tables table_id malformed/duplicate {tid!r}"))
            continue
        if not isinstance(path_raw, list) or not path_raw or not all(isinstance(x, str) and x for x in path_raw):
            errors.append(_err(E_GRAPH, f"lineage source_tables path malformed for table {tid}"))
            continue
        path = tuple(path_raw)
        tables[tid] = path
        if run_ctx.structure is not None:
            meta = run_ctx.structure.tables.get(tid)
            if meta is None or meta.get("kind") != "extern_ref":
                errors.append(_err(E_GRAPH_SRC, f"lineage source_tables table {tid} is not an RQ external table"))
            elif tuple(meta.get("path") or ()) != path:
                errors.append(
                    _err(E_GRAPH_SRC, f"lineage source_tables table {tid} path {path!r} disagrees with RQ")
                )
        name = entry.get("name")
        if name is not None and not isinstance(name, str):
            errors.append(_err(E_GRAPH, f"lineage source_tables name malformed for table {tid}"))
    expected_tables = case.get("referenced_tables")
    if expected_tables is not None:
        actual_names = [path[-1] for path in tables.values()]
        if sorted(actual_names) != sorted(str(x) for x in expected_tables):
            errors.append(
                _err(
                    E_OUTPUT,
                    f"lineage source_tables mismatch expected={sorted(expected_tables)} "
                    f"actual={sorted(actual_names)}",
                )
            )
    # columns
    cols = doc.get("columns")
    items = case.get("expected_items") or []
    checks += 1
    if not isinstance(cols, list) or len(cols) != len(items):
        return errors + [
            _err(
                E_OUTPUT,
                f"lineage columns count expected={len(items)} actual={len(cols) if isinstance(cols, list) else None}",
            )
        ], checks
    graph_ok = True
    if isinstance(cols, list) and all(isinstance(c, dict) for c in cols):
        graph = _validate_graph(doc, cols, run_ctx, errors, detailed=False)
        if graph is None:
            graph_ok = False
    else:
        errors.append(_err(E_GRAPH, "lineage columns entries malformed"))
        graph_ok = False
    for idx, (entry, item) in enumerate(zip(cols, items)):
        checks += 1
        if not isinstance(entry, dict):
            errors.append(_err(E_GRAPH, f"lineage column {idx} malformed"))
            continue
        _bump(run_ctx, "lineage_direct")
        if entry.get("index") != idx:
            errors.append(_err(E_OUTPUT, f"lineage column {idx} index={entry.get('index')!r}"))
        cid = entry.get("cid")
        if not isinstance(cid, int) or isinstance(cid, bool):
            errors.append(_err(E_OUTPUT, f"lineage column {idx} cid missing/malformed"))
        is_wild = bool(item.get("kind") == "wildcard") if isinstance(item, dict) else False
        if bool(entry.get("is_wildcard")) != is_wild:
            errors.append(_err(E_OUTPUT, f"lineage column {idx} is_wildcard mismatch"))
        if is_wild:
            if entry.get("name") is not None:
                errors.append(_err(E_OUTPUT, f"lineage column {idx} wildcard name must be null"))
        else:
            if not isinstance(item, dict) or entry.get("name") != item.get("name"):
                errors.append(
                    _err(
                        E_OUTPUT,
                        f"lineage column {idx} name {entry.get('name')!r} expected "
                        f"{item.get('name') if isinstance(item, dict) else None!r}",
                    )
                )
        if entry.get("is_incomplete") is not False:
            errors.append(_err(E_GRAPH, f"lineage column {idx} marked incomplete"))
        if entry.get("is_opaque") is not False:
            errors.append(_err(E_GRAPH, f"lineage column {idx} marked opaque"))
        trs = entry.get("transforms")
        if not isinstance(trs, list) or not all(isinstance(t, str) for t in trs):
            errors.append(_err(E_GRAPH, f"lineage column {idx} transforms malformed"))
        if "params" in entry and not isinstance(entry.get("params"), list):
            errors.append(_err(E_GRAPH, f"lineage column {idx} params malformed"))
        if "span" in entry:
            _validate_span_obj(entry.get("span"), f"lineage column {idx}", errors)
        sources = entry.get("sources")
        if not isinstance(sources, list):
            errors.append(_err(E_OUTPUT, f"lineage column {idx} sources malformed"))
            continue
        origin = item.get("origin") if isinstance(item, dict) else None
        if not isinstance(origin, dict):
            errors.append(_err(E_OUTPUT, f"lineage column {idx} expected origin malformed"))
            continue
        exp_origins = list(origin.get("origins") or [])
        if exp_origins:
            _match_source_list(
                run_ctx,
                sources,
                exp_origins,
                role="direct",
                where=f"lineage column {idx}",
                errors=errors,
                missing_category=E_MISSING_OUT_PATH,
                mismatch_category=E_OUTPUT,
            )
        else:
            if sources:
                errors.append(
                    _err(
                        E_OUTPUT,
                        f"lineage column {idx} expected no physical source but got {sources!r}",
                    )
                )
    # predicate_sources derived independently from model predicate expectations
    preds = doc.get("predicate_sources")
    checks += 1
    try:
        exp_leaves = expected_predicate_origins(case)
    except OracleError as exc:
        errors.append(str(exc))
        exp_leaves = []
    if not isinstance(preds, list):
        errors.append(_err(E_PRED_SOURCE, "predicate_sources malformed"))
    else:
        if exp_leaves:
            _bump(run_ctx, "lineage_predicate", len(exp_leaves))
        _match_source_list(
            run_ctx,
            preds,
            exp_leaves,
            role="predicate",
            where="lineage predicate_sources",
            errors=errors,
            missing_category=E_PRED_SOURCE,
            mismatch_category=E_PRED_SOURCE,
        )
        for j, src in enumerate(preds):
            if isinstance(src, dict) and src.get("role") != "predicate":
                errors.append(_err(E_PRED_SOURCE, f"predicate source {j} role must be predicate"))
    if doc.get("has_opaque_predicate") not in (False, None):
        errors.append(_err(E_GRAPH, "has_opaque_predicate must be false"))
    if doc.get("is_incomplete") is not False:
        errors.append(_err(E_GRAPH, "lineage is_incomplete must be false"))
    if not isinstance(doc.get("predicate_params"), list):
        errors.append(_err(E_GRAPH, "predicate_params malformed"))
    _ = graph_ok
    return errors, checks


# ---------------------------------------------------------------------------
# Detailed lineage verification
# ---------------------------------------------------------------------------

def _expr_ref_cids(expr: Any, out: set[int]) -> None:
    if isinstance(expr, dict):
        if expr.get("kind") == "column_ref":
            cid = expr.get("id")
            if isinstance(cid, int) and not isinstance(cid, bool):
                out.add(cid)
            return
        for k, v in expr.items():
            if k in ("span", "window"):
                continue
            _expr_ref_cids(v, out)
    elif isinstance(expr, list):
        for item in expr:
            _expr_ref_cids(item, out)


def _computed_expr(structure: RqStructure, cid: int) -> Any:
    entry = structure.registry.get(cid)
    if not isinstance(entry, dict):
        return None
    origin = entry.get("origin")
    if not isinstance(origin, dict) or origin.get("kind") != "computed":
        return None
    return origin.get("expr")


def _compute_closure(structure: RqStructure, seed_cids: set[int]) -> set[int]:
    seen = set(seed_cids)
    stack = list(seed_cids)
    while stack:
        cid = stack.pop()
        expr = _computed_expr(structure, cid)
        if expr is None:
            continue
        refs: set[int] = set()
        _expr_ref_cids(expr, refs)
        for r in refs:
            if r not in seen:
                seen.add(r)
                stack.append(r)
    return seen


def _live_cids(structure: RqStructure) -> set[int]:
    seeds: set[int] = set(structure.final_select_cids)
    for tr in structure.top_transforms:
        if isinstance(tr, dict) and tr.get("kind") == "filter":
            refs: set[int] = set()
            _expr_ref_cids(tr.get("expr"), refs)
            seeds |= refs
        if isinstance(tr, dict) and tr.get("kind") == "join":
            refs = set()
            _expr_ref_cids(tr.get("filter"), refs)
            seeds |= refs
    return _compute_closure(structure, seeds)


def _expected_rank_deps(structure: RqStructure) -> dict[int, dict[str, Any]]:
    live = _live_cids(structure)
    out: dict[int, dict[str, Any]] = {}
    for owner in structure.computed_cids:
        expr = _computed_expr(structure, owner)
        if not (isinstance(expr, dict) and expr.get("kind") == "builtin_call"):
            continue
        op = expr.get("name")
        if op not in ("std.rank", "std.rank_dense"):
            continue
        if owner not in live:
            continue
        meta = structure.compute_meta.get(owner) or {}
        refs: set[int] = set()
        _expr_ref_cids(expr, refs)
        closure = _compute_closure(structure, refs)
        nested: list[int] = []
        for cid in structure.computed_cids:
            if cid == owner or cid not in closure:
                continue
            cmeta = structure.compute_meta.get(cid) or {}
            if cmeta.get("has_window"):
                nested.append(cid)
        if not nested:
            continue
        out[owner] = {
            "operator": op,
            "name": meta.get("name") if meta.get("name") is not None else (structure.registry[owner].get("name")),
            "dependency_cids": nested,
            "closure": closure,
            "window_cids": list(meta.get("window_cids") or ())
            + [c for c in nested for c in (structure.compute_meta.get(c) or {}).get("window_cids", ())],
        }
    return out


def _validate_dep_source_raw(
    src: Any, where: str, errors: list[str], allowed_roles: set[str]
) -> tuple[tuple[str, ...], int, int, str | None, bool, str] | None:
    if not isinstance(src, dict):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source not object"))
        return None
    ok = True
    if src.get("kind") != "extern_table":
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source kind {src.get('kind')!r}"))
        ok = False
    role = src.get("role")
    if role not in allowed_roles:
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source role {role!r} invalid"))
        ok = False
    path_raw = src.get("table_path")
    if not isinstance(path_raw, list) or not path_raw or not all(isinstance(x, str) and x for x in path_raw):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source table_path malformed"))
        return None
    path = tuple(path_raw)
    tid, tref = src.get("table_id"), src.get("table_ref_id")
    if not isinstance(tid, int) or isinstance(tid, bool) or not isinstance(tref, int) or isinstance(tref, bool):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source table id/ref malformed"))
        ok = False
    alias = src.get("table_alias")
    if alias is not None and (not isinstance(alias, str) or not alias):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source alias malformed"))
        ok = False
    col = src.get("column")
    if col is not None and (not isinstance(col, str) or not col):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source column malformed"))
        ok = False
    isw = src.get("is_wildcard")
    if not isinstance(isw, bool):
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source is_wildcard not bool"))
        ok = False
        isw = False
    if isw:
        if col is not None:
            errors.append(_err(E_EXEC_DEP, f"{where}: wildcard dep source carries column"))
            ok = False
    else:
        if not isinstance(col, str) or not col:
            errors.append(_err(E_EXEC_DEP, f"{where}: non-wildcard dep source column missing"))
            ok = False
    qn = src.get("qualified_name")
    exp_qn = ".".join(path) + "." + ("*" if isw else str(col))
    if qn != exp_qn:
        errors.append(_err(E_EXEC_DEP, f"{where}: dependency source qualified_name {qn!r} expected {exp_qn!r}"))
        ok = False
    if not ok:
        return None
    return path, tid, tref, col, isw, role  # type: ignore[return-value]


def _trace_physical_origins(structure: RqStructure, cid: int) -> list[tuple[tuple[str, ...], int, int, str | None, bool]]:
    traced = trace_cid(structure, cid)
    out: list[tuple[tuple[str, ...], int, int, str | None, bool]] = []
    for tid, tref, col in traced.get("origins", []):
        meta = structure.tables.get(tid)
        if meta is None or meta.get("kind") != "extern_ref":
            continue
        out.append((tuple(meta["path"]), tid, tref, col, col is None))
    return out


def _verify_execution_dependencies(
    run_ctx: VerificationContext,
    det: dict[str, Any],
    errors: list[str],
    checks: int,
) -> int:
    checks += 1
    _bump(run_ctx, "execution_dependency")
    structure = run_ctx.structure
    files = det.get("file_sources")
    if not isinstance(files, list):
        errors.append(_err(E_EXEC_DEP, "file_sources malformed"))
    else:
        for i, f in enumerate(files):
            if not isinstance(f, dict):
                errors.append(_err(E_EXEC_DEP, f"file_sources[{i}] not object"))
                continue
            # production schema validation for completeness (no file-reader test cases)
            if not isinstance(f.get("reader"), str) or not isinstance(f.get("path"), str):
                errors.append(_err(E_EXEC_DEP, f"file_sources[{i}] reader/path malformed"))
            for bkey in ("credentials_redacted", "columns_known", "is_opaque", "has_explicit_options"):
                if not isinstance(f.get(bkey), bool):
                    errors.append(_err(E_EXEC_DEP, f"file_sources[{i}] {bkey} malformed"))
            _validate_span_obj(f.get("span"), f"file_sources[{i}]", errors)
        if structure is not None:
            # Current acceptance cases use no file readers; a fabricated file
            # source on such a query must not pass silently.
            has_reader = any(
                isinstance(t, dict) and t.get("kind") == "read" for t in structure.top_transforms
            )
            if files and not has_reader:
                errors.append(_err(E_EXEC_DEP, "unexpected file_sources for query without file reader"))
    deps = det.get("execution_dependencies")
    if not isinstance(deps, list):
        errors.append(_err(E_EXEC_DEP, "execution_dependencies malformed"))
        return checks
    opaque_flag = det.get("has_opaque_execution_dependency")
    if opaque_flag is not False:
        errors.append(_err(E_EXEC_DEP, "has_opaque_execution_dependency must be false"))
    expected = _expected_rank_deps(structure) if structure is not None else {}
    seen_owners: list[int] = []
    for i, dep in enumerate(deps):
        checks += 1
        where = f"execution_dependency[{i}]"
        if not isinstance(dep, dict):
            errors.append(_err(E_EXEC_DEP, f"{where}: not an object"))
            continue
        if dep.get("kind") != "rank_nested_window":
            errors.append(_err(E_EXEC_DEP, f"{where}: kind {dep.get('kind')!r} unsupported"))
        table_id = dep.get("table_id")
        if table_id is not None:
            if not isinstance(table_id, int) or isinstance(table_id, bool):
                errors.append(_err(E_EXEC_DEP, f"{where}: table_id malformed"))
            elif structure is not None and table_id not in structure.tables:
                errors.append(_err(E_EXEC_DEP, f"{where}: table_id {table_id} unknown"))
        owner = dep.get("owner_cid")
        if not isinstance(owner, int) or isinstance(owner, bool):
            errors.append(_err(E_EXEC_DEP, f"{where}: owner_cid malformed"))
            continue
        if owner in seen_owners:
            errors.append(_err(E_EXEC_DEP, f"{where}: duplicate owner_cid {owner}"))
        seen_owners.append(owner)
        operator = dep.get("operator")
        if operator not in ("std.rank", "std.rank_dense"):
            errors.append(_err(E_EXEC_DEP, f"{where}: operator {operator!r} unsupported"))
        owner_name = dep.get("owner_name")
        if owner_name is not None and not isinstance(owner_name, str):
            errors.append(_err(E_EXEC_DEP, f"{where}: owner_name malformed"))
        dep_cids = dep.get("dependency_cids")
        if not isinstance(dep_cids, list) or not dep_cids or not all(
            isinstance(c, int) and not isinstance(c, bool) for c in dep_cids
        ):
            errors.append(_err(E_EXEC_DEP, f"{where}: dependency_cids malformed"))
            dep_cids = []
        for c in dep_cids:
            if structure is not None and c not in structure.registry:
                errors.append(_err(E_UNKNOWN_CID, f"{where}: dependency cid {c} unknown"))
        params = dep.get("params")
        if not isinstance(params, list) or not all(isinstance(p, str) for p in params):
            errors.append(_err(E_EXEC_DEP, f"{where}: params malformed"))
        if dep.get("has_opaque_sstring") is not False:
            errors.append(_err(E_EXEC_DEP, f"{where}: has_opaque_sstring must be false"))
        _validate_span_obj(dep.get("span"), where, errors)
        sources = dep.get("sources")
        parsed_sources: list[tuple[tuple[str, ...], int, int, str | None, bool, str]] = []
        if not isinstance(sources, list):
            errors.append(_err(E_EXEC_DEP, f"{where}: sources malformed"))
        else:
            for j, src in enumerate(sources):
                shape = _validate_dep_source_raw(
                    src, f"{where}.sources[{j}]", errors,
                    {"direct", "window_context", "relation_level", "predicate"},
                )
                if shape is not None:
                    parsed_sources.append(shape)
        if structure is not None:
            exp = expected.get(owner)
            if exp is None:
                errors.append(_err(E_EXEC_DEP, f"{where}: owner_cid {owner} is not a live nested rank compute"))
                continue
            if operator != exp["operator"]:
                errors.append(
                    _err(E_EXEC_DEP, f"{where}: operator {operator!r} disagrees with RQ {exp['operator']!r}")
                )
            if owner_name != exp["name"]:
                errors.append(
                    _err(E_EXEC_DEP, f"{where}: owner_name {owner_name!r} disagrees with RQ {exp['name']!r}")
                )
            if dep_cids != exp["dependency_cids"]:
                errors.append(
                    _err(
                        E_EXEC_DEP,
                        f"{where}: dependency_cids {dep_cids!r} disagree with RQ {exp['dependency_cids']!r}",
                    )
                )
            # Every source must be a real physical origin reachable from this
            # compute's closure or window spec, and required origins must exist.
            allowed: set[tuple[tuple[str, ...], int, int, str | None, bool]] = set()
            closure_with_window = set(exp["closure"])
            for wcid in exp["window_cids"]:
                closure_with_window.add(wcid)
            for cid in closure_with_window:
                if cid not in structure.registry:
                    continue
                try:
                    allowed.update(_trace_physical_origins(structure, cid))
                except OracleError as exc:
                    errors.append(str(exc))
            actual_physical = {(p, t, r, c, w) for (p, t, r, c, w, _role) in parsed_sources}
            for shape in parsed_sources:
                p, t, r, c, w, _role = shape
                if (p, t, r, c, w) not in allowed:
                    errors.append(
                        _err(
                            E_GRAPH_SRC,
                            f"{where}: source {(p, t, r, c, w)!r} is not a physical origin of owner {owner}",
                        )
                    )
            # required direct dependency origins
            for dc in dep_cids:
                if dc not in structure.registry:
                    continue
                try:
                    req = _trace_physical_origins(structure, dc)
                except OracleError as exc:
                    errors.append(str(exc))
                    continue
                for leaf in req:
                    found = any(
                        (p, t, r, c, w) == leaf and role == "direct"
                        for (p, t, r, c, w, role) in parsed_sources
                    )
                    if not found:
                        errors.append(
                            _err(
                                E_EXEC_DEP,
                                f"{where}: missing direct dependency source {leaf!r}",
                            )
                        )
            # window context origins required
            for wcid in exp["window_cids"]:
                if wcid not in structure.registry:
                    continue
                try:
                    wreq = _trace_physical_origins(structure, wcid)
                except OracleError as exc:
                    errors.append(str(exc))
                    continue
                for leaf in wreq:
                    found = any(
                        (p, t, r, c, w) == leaf and role in ("window_context", "relation_level")
                        for (p, t, r, c, w, role) in parsed_sources
                    )
                    if not found:
                        errors.append(
                            _err(
                                E_EXEC_DEP,
                                f"{where}: missing window_context source {leaf!r}",
                            )
                        )
            _ = actual_physical
    if structure is not None:
        missing_owners = [cid for cid in expected if cid not in seen_owners]
        if missing_owners:
            errors.append(
                _err(E_EXEC_DEP, f"missing execution dependencies for rank owners {missing_owners!r}")
            )
    return checks


def verify_detailed(
    doc: dict[str, Any],
    case: dict[str, Any],
    ctx: VerificationContext | None = None,
) -> tuple[list[str], int]:
    errors: list[str] = []
    checks = 0
    if not isinstance(doc, dict) or doc.get("kind") != "detailed_lineage":
        return [_err(E_GRAPH, "detailed lineage doc kind wrong")], 1
    lin = doc.get("lineage")
    if not isinstance(lin, dict):
        return [_err(E_GRAPH, "detailed lineage missing lineage payload")], 1
    if isinstance(ctx, VerificationContext):
        run_ctx = ctx
    elif isinstance(ctx, dict) and ctx.get("kind") == "query":
        try:
            run_ctx = build_context(case, ctx)
        except OracleError as exc:
            return [str(exc)], 1
        checks += run_ctx.build_checks
    else:
        try:
            run_ctx = _recover_context_from_lineage(lin, case)
        except OracleError as exc:
            return [str(exc)], 1
        checks += run_ctx.build_checks
    lerrs, lchecks = verify_lineage(lin, case, run_ctx)
    errors.extend(lerrs)
    checks += lchecks + 1
    checks = _verify_execution_dependencies(run_ctx, doc, errors, checks)
    items = case.get("expected_items") or []
    cols = lin.get("columns") if isinstance(lin.get("columns"), list) else []
    # Detailed graph path checks operate even if summary verification produced
    # errors, as long as the graph shape itself is structurally usable.
    graph_errors: list[str] = []
    graph = _validate_graph(lin, cols, run_ctx, graph_errors, detailed=True)
    if graph is None:
        # graph validation already reported through verify_lineage; add specific
        # detailed note only if verify_lineage hadn't (it always validates).
        return errors, checks
    # --- output dependency paths ---
    for idx, item in enumerate(items):
        checks += 1
        _bump(run_ctx, "detailed_output_graph")
        node = graph["out_nodes"].get(idx)
        if node is None:
            errors.append(_err(E_MISSING_OUT_PATH, f"detailed output {idx} missing output node"))
            continue
        reach = _direct_reachable_sources(graph, node["id"])
        origin = item.get("origin") if isinstance(item, dict) else None
        exp_origins = list(origin.get("origins") or []) if isinstance(origin, dict) else []
        expected_resolved: list[tuple[tuple[tuple[str, ...], int, int], str | None]] = []
        map_ok = True
        for i, leaf in enumerate(exp_origins):
            try:
                expected_resolved.append(_leaf_identity(run_ctx, leaf, f"detailed output {idx} expected[{i}]"))
            except OracleError as exc:
                errors.append(str(exc))
                map_ok = False
        if not map_ok:
            continue
        used: set[int] = set()

        def node_match(exp_idx: int, sn_item: tuple[int, dict[str, Any]]) -> bool:
            (ident, ecol) = expected_resolved[exp_idx]
            return _source_node_matches(run_ctx, sn_item[1], ident, ecol)

        def search(exp_idx: int) -> bool:
            if exp_idx == len(expected_resolved):
                return True
            for j, sn_item in enumerate(reach):
                if j in used:
                    continue
                if node_match(exp_idx, sn_item):
                    used.add(j)
                    if search(exp_idx + 1):
                        return True
                    used.remove(j)
            return False

        if not expected_resolved:
            if reach:
                errors.append(
                    _err(
                        E_GRAPH_SRC,
                        f"detailed output {idx} has no physical origin but graph reaches source nodes "
                        f"{[sn.get('id') for _, sn in reach]}",
                    )
                )
            continue
        if not search(0):
            errors.append(
                _err(
                    E_MISSING_OUT_PATH,
                    f"detailed output {idx} lacks dependency path to expected sources {exp_origins!r} "
                    f"(reachable={[ (sn.get('table_path'), sn.get('name'), sn.get('table_ref_id')) for _, sn in reach ]!r})",
                )
            )
        elif len(used) != len(reach):
            extra = [sn.get("id") for j, (_, sn) in enumerate(reach) if j not in used]
            errors.append(
                _err(
                    E_GRAPH_SRC,
                    f"detailed output {idx} reaches unexpected source nodes {extra}",
                )
            )
    # --- predicate dependency paths derived from model expectations + RQ filters ---
    if run_ctx.structure is not None:
        structure = run_ctx.structure
        expectations = case.get("predicate_expectations") or []
        if not isinstance(expectations, list):
            expectations = []
        exp_joins = [p for p in expectations if isinstance(p, dict) and p.get("kind") == "join"]
        exp_filters = [p for p in expectations if isinstance(p, dict) and p.get("kind") == "filter"]

        def check_predicate_leaf(leaf: tuple[Any, Any, Any], direct_cids: list[int], stage: str, allowed_sources: list[Any] | None = None) -> None:
            nonlocal checks
            checks += 1
            _bump(run_ctx, "detailed_predicate_graph")
            try:
                ident, ecol = _leaf_identity(run_ctx, leaf, stage)
            except OracleError as exc:
                errors.append(str(exc))
                return
            candidates: list[int] = []
            for cid in direct_cids:
                try:
                    sym = _symbolic_from_cid(run_ctx, cid, frozenset())
                except OracleError as exc:
                    errors.append(str(exc))
                    continue
                if leaf in symbolic_leaves(sym):
                    if cid not in candidates:
                        candidates.append(cid)
            if not candidates:
                errors.append(
                    _err(
                        E_MISSING_PRED_PATH,
                        f"{stage}: expected predicate leaf {leaf!r} has no RQ filter column_ref",
                    )
                )
                return
            for cid in candidates:
                starts = [
                    n for n in graph["node_by_id"].values()
                    if n.get("kind") == "column" and n.get("cid") == cid
                ]
                if not starts:
                    errors.append(
                        _err(
                            E_MISSING_PRED_PATH,
                            f"{stage}: detailed graph lacks column node for predicate cid {cid} ({leaf!r})",
                        )
                    )
                    continue
                found_path = False
                for start in starts:
                    reach = _direct_reachable_sources(graph, start["id"])
                    if any(_source_node_matches(run_ctx, sn, ident, ecol) for _, sn in reach):
                        found_path = True
                    if allowed_sources is not None:
                        for _, sn in reach:
                            if not any(_source_node_matches(run_ctx, sn, aident, acol) for aident, acol in allowed_sources):
                                errors.append(
                                    _err(
                                        E_GRAPH_SRC,
                                        f"{stage}: unexplained extra source node {sn.get('id')} "
                                        f"({sn.get('table_path')}.{sn.get('name')}) reachable from predicate start node {start['id']}",
                                    )
                                )
                                return
                    if found_path:
                        break
                if not found_path:
                    errors.append(
                        _err(
                            E_MISSING_PRED_PATH,
                            f"{stage}: no direct detailed dependency path from predicate cid {cid} "
                            f"to physical source {ident!r}.{ecol!r}",
                        )
                    )

        def process_predicates(
            plist: list[dict[str, Any]],
            trs: list[dict[str, Any]],
            allowed_list: tuple[frozenset[int], ...],
            kind_name: str,
        ) -> None:
            for i, p in enumerate(plist):
                stage = f"detailed {kind_name}[{i}]"
                if i >= len(trs):
                    errors.append(_err(E_MISSING_PRED_PATH, f"{stage}: missing RQ filter transform"))
                    continue
                tr = trs[i]
                expr = tr.get("filter") if kind_name == "join" else tr.get("expr")
                if not isinstance(expr, dict) or not expr:
                    errors.append(
                        _err(E_MISSING_JOIN_FILTER if kind_name == "join" else E_MISSING_FILTER, f"{stage}: missing filter expression")
                    )
                    continue
                allowed = allowed_list[i] if i < len(allowed_list) else frozenset()
                direct_cids: list[int] = []
                try:
                    parse_predicate_expr(
                        run_ctx, expr, allowed_cids=allowed, stage=stage,
                        direct_cids=direct_cids,
                    )
                    cond = _canon_expected_expr(p.get("condition"))
                except OracleError as exc:
                    errors.append(str(exc))
                    continue
                leaves = symbolic_leaves(cond)
                pred_allowed: list[Any] = []
                allowed_ok = True
                for leaf in leaves:
                    try:
                        pred_allowed.append(_leaf_identity(run_ctx, leaf, stage))
                    except OracleError as exc:
                        errors.append(str(exc))
                        allowed_ok = False
                for leaf in leaves:
                    check_predicate_leaf(leaf, direct_cids, stage, pred_allowed if allowed_ok else None)

        process_predicates(exp_joins, list(structure.top_joins), structure.join_allowed, "join")
        process_predicates(exp_filters, list(structure.top_filters), structure.filter_allowed, "filter")
        # Legacy predicate_origins without explicit expectations
        if not expectations:
            legacy = [
                (o.get("table"), o.get("ref"), o.get("column"))
                for o in (case.get("predicate_origins") or [])
                if isinstance(o, dict)
            ]
            if legacy:
                all_cids: list[int] = []
                for tr in list(structure.top_joins):
                    refs = set()
                    _expr_ref_cids(tr.get("filter"), refs)
                    all_cids.extend(sorted(refs))
                for tr in list(structure.top_filters):
                    refs = set()
                    _expr_ref_cids(tr.get("expr"), refs)
                    all_cids.extend(sorted(refs))
                for leaf in legacy:
                    check_predicate_leaf(leaf, all_cids, "detailed legacy predicate")
    return errors, checks


# ---------------------------------------------------------------------------
# Single verification entry point
# ---------------------------------------------------------------------------

def _expected_predicate_applicable(case: dict[str, Any]) -> tuple[list[Any], list[Any]]:
    expectations = case.get("predicate_expectations") or []
    joins = [p for p in expectations if isinstance(p, dict) and p.get("kind") == "join"]
    filters = [p for p in expectations if isinstance(p, dict) and p.get("kind") == "filter"]
    return joins, filters


def _predicate_leaves_for_case(case: dict[str, Any]) -> list[Any]:
    try:
        return expected_predicate_origins(case)
    except OracleError:
        return []


def verify_observation(case: dict[str, Any], obs: dict[str, Any]) -> dict[str, Any]:
    """Single verification entry shared by acceptance and fault injection."""
    errors: list[str] = []
    checks = 0
    breakdown: dict[str, int] = {
        "compile": 0,
        "sqlite": 0,
        "rq": 0,
        "lineage": 0,
        "detailed": 0,
        "error_entries": 0,
    }
    obligations: dict[str, Any] = {}
    ctx: VerificationContext | None = None
    expected = case.get("expected")
    compile_obs = obs.get("compile") or {}
    if isinstance(expected, dict) and "code" in expected:
        checks += 1
        breakdown["compile"] += 1
        rc = compile_obs.get("rc")
        code = _error_code_from_stderr(compile_obs.get("stderr", ""))
        if rc == 0:
            errors.append(_err(E_OUTPUT, f"compile expected error {expected['code']} but rc=0"))
        elif code != expected["code"]:
            errors.append(_err(E_OUTPUT, f"compile error code {code!r} expected {expected['code']!r}"))
        if case.get("verify_error_entries"):
            for key in ("resolve", "lineage", "detailed"):
                entry = obs.get(key)
                checks += 1
                breakdown["error_entries"] += 1
                erc = entry.get("rc") if isinstance(entry, dict) else None
                ecode = _error_code_from_stderr(entry.get("stderr", "")) if isinstance(entry, dict) else None
                if erc == 0 or ecode != expected["code"]:
                    errors.append(
                        _err(
                            E_OUTPUT,
                            f"{key} diagnostic mismatch rc={erc} code={ecode!r} expected={expected['code']!r}",
                        )
                    )
        diag_reason = (
            "expected diagnostic case: compiler rejects input before producing a verified output relation"
        )
        diag_dims = (
            "instance_mapping", "rq_output", "rq_predicate", "lineage_direct",
            "lineage_predicate", "detailed_output_graph", "detailed_predicate_graph",
            "execution_dependency",
        )
        diag_obligations: dict[str, Any] = {
            d: {"applicable": False, "checked": 0} for d in diag_dims
        }
        diag_obligations["not_applicable_reasons"] = {d: diag_reason for d in diag_dims}
        return {
            "ok": not errors,
            "errors": errors,
            "checks": checks,
            "breakdown": breakdown,
            "failure_category": failure_category(errors) if errors else None,
            "error_categories": sorted({failure_category([e]) for e in errors}) if errors else [],
            "obligations": diag_obligations,
        }
    checks += 1
    breakdown["compile"] += 1
    if compile_obs.get("rc") != 0:
        errors.append(
            _err(
                E_OUTPUT,
                f"compile failed rc={compile_obs.get('rc')} stderr={compile_obs.get('stderr', '')[:160]}",
            )
        )
    sql_obs = obs.get("sql_result")
    checks += 1
    breakdown["sqlite"] += 1
    if not isinstance(sql_obs, dict) or "cols" not in sql_obs:
        errors.append(_err(E_OUTPUT, f"sql execution missing/failed: {sql_obs!r}"))
    else:
        ok, detail = compare_relation(sql_obs, expected)
        if not ok:
            errors.append(_err(E_OUTPUT, f"sql relation mismatch: {detail}"))
    items = case.get("expected_items") or []
    decls = case.get("instance_declarations") or []
    resolve_obs = obs.get("resolve")
    checks += 1
    breakdown["rq"] += 1
    resolve_doc = None
    if not isinstance(resolve_obs, dict) or resolve_obs.get("rc") != 0 or not isinstance(resolve_obs.get("doc"), dict):
        errors.append(
            _err(
                E_OUTPUT,
                f"resolve --json failed: {resolve_obs.get('rc') if isinstance(resolve_obs, dict) else None}",
            )
        )
    elif items:
        resolve_doc = resolve_obs["doc"]
        try:
            ctx = build_context(case, resolve_doc)
        except OracleError as exc:
            errors.append(str(exc))
            ctx = None
        else:
            checks += ctx.build_checks
        if ctx is not None:
            rerrs, rchecks = verify_rq(resolve_doc, case, ctx)
            errors.extend(e if _is_categorized(e) else _err(E_OUTPUT, f"rq: {e}") for e in rerrs)
            checks += rchecks
            breakdown["rq"] += rchecks
    lin_obs = obs.get("lineage")
    checks += 1
    breakdown["lineage"] += 1
    lin_doc = None
    if not isinstance(lin_obs, dict) or lin_obs.get("rc") != 0 or not isinstance(lin_obs.get("doc"), dict):
        errors.append(
            _err(
                E_OUTPUT,
                f"lineage --json failed: {lin_obs.get('rc') if isinstance(lin_obs, dict) else None}",
            )
        )
    elif items:
        lin_doc = lin_obs["doc"]
        if ctx is not None:
            lerrs, lchecks = verify_lineage(lin_doc, case, ctx)
        elif decls:
            lerrs, lchecks = verify_lineage(lin_doc, case, None)
        else:
            lerrs, lchecks = [_err(E_INSTANCE, "missing instance declarations for lineage")], 1
        errors.extend(e if _is_categorized(e) else _err(E_OUTPUT, f"lineage: {e}") for e in lerrs)
        checks += lchecks
        breakdown["lineage"] += lchecks
    det_obs = obs.get("detailed")
    checks += 1
    breakdown["detailed"] += 1
    det_doc = None
    if not isinstance(det_obs, dict) or det_obs.get("rc") != 0 or not isinstance(det_obs.get("doc"), dict):
        errors.append(
            _err(
                E_OUTPUT,
                f"lineage --detailed --json failed: {det_obs.get('rc') if isinstance(det_obs, dict) else None}",
            )
        )
    elif items:
        det_doc = det_obs["doc"]
        if ctx is not None:
            derrs, dchecks = verify_detailed(det_doc, case, ctx)
        elif decls:
            derrs, dchecks = verify_detailed(det_doc, case, None)
        else:
            derrs, dchecks = [_err(E_INSTANCE, "missing instance declarations for detailed")], 1
        errors.extend(e if _is_categorized(e) else _err(E_OUTPUT, f"detailed: {e}") for e in derrs)
        checks += dchecks
        breakdown["detailed"] += dchecks
        # Cross-check regular lineage summary vs detailed payload summary.
        if isinstance(lin_doc, dict) and isinstance(det_doc.get("lineage"), dict):
            checks += 1
            summary_keys = (
                "kind", "source_tables", "columns", "predicate_sources",
                "predicate_params", "has_opaque_predicate", "is_incomplete",
            )
            a = {k: lin_doc.get(k) for k in summary_keys}
            b = {k: det_doc["lineage"].get(k) for k in summary_keys}
            if a != b:
                errors.append(_err(E_CROSS, "lineage summary disagrees with detailed lineage payload summary"))
    # obligations summary
    joins, filters = _expected_predicate_applicable(case)
    pred_leaves = _predicate_leaves_for_case(case)
    ob = ctx.obligations if ctx is not None else {}
    obligations = {
        "instance_mapping": {
            "applicable": bool(decls) and bool(items),
            "checked": int(ob.get("instance_mapping", 0)),
            "declarations": len(decls),
        },
        "rq_output": {
            "applicable": bool(items),
            "checked": int(ob.get("rq_output", 0)),
        },
        "rq_predicate": {
            "applicable": bool(joins or filters),
            "checked": int(ob.get("rq_predicate", 0)),
            "join_obligations": int(ob.get("join_predicate", 0)),
            "filter_obligations": int(ob.get("filter_predicate", 0)),
            "expected_joins": len(joins),
            "expected_filters": len(filters),
        },
        "lineage_direct": {
            "applicable": bool(items),
            "checked": int(ob.get("lineage_direct", 0)),
        },
        "lineage_predicate": {
            "applicable": bool(pred_leaves),
            "checked": int(ob.get("lineage_predicate", 0)),
            "expected_leaves": len(pred_leaves),
        },
        "detailed_output_graph": {
            "applicable": bool(items),
            "checked": int(ob.get("detailed_output_graph", 0)),
        },
        "detailed_predicate_graph": {
            "applicable": bool(pred_leaves),
            "checked": int(ob.get("detailed_predicate_graph", 0)),
            "expected_leaves": len(pred_leaves),
        },
        "execution_dependency": {
            "applicable": isinstance(det_doc, dict),
            "checked": int(ob.get("execution_dependency", 0)),
        },
    }
    not_applicable_reasons: dict[str, str] = {}
    is_diag_error = isinstance(case.get("expected"), dict) and "code" in case["expected"]
    for key, entry in obligations.items():
        if entry.get("applicable"):
            continue
        if is_diag_error:
            not_applicable_reasons[key] = (
                "expected diagnostic case: compiler rejects input before producing a verified output relation"
            )
        elif key in ("rq_predicate",):
            not_applicable_reasons[key] = "query contains no JOIN or FILTER predicate in independent expectations"
        elif key in ("lineage_predicate", "detailed_predicate_graph"):
            not_applicable_reasons[key] = "query has zero symbolic predicate column leaves in independent expectations"
        elif key in ("instance_mapping",):
            not_applicable_reasons[key] = "no introduced physical relation instances in independent expectations"
        elif key == "execution_dependency":
            not_applicable_reasons[key] = "no detailed JSON document available for execution dependency inspection"
        else:
            not_applicable_reasons[key] = "no projected output items in independent expectations"
    obligations["not_applicable_reasons"] = not_applicable_reasons
    return {
        "ok": not errors,
        "errors": errors,
        "checks": checks,
        "breakdown": breakdown,
        "failure_category": failure_category(errors) if errors else None,
        "error_categories": sorted({failure_category([e]) for e in errors}) if errors else [],
        "obligations": obligations,
    }


def verify_execution_dependencies(
    doc: dict[str, Any],
    case: dict[str, Any],
    resolve_doc: dict[str, Any] | None = None,
) -> dict[str, Any]:
    """Independent focused entry for the detailed execution dependency contract.

    `doc` is the detailed JSON document; `resolve_doc` is the RQ JSON document of
    the same real observation (or a previously built VerificationContext may be
    passed as `resolve_doc`). Checks are derived solely from RQ + case mapping.
    """
    try:
        if isinstance(resolve_doc, VerificationContext):
            run_ctx = VerificationContext(
                mapping=resolve_doc.mapping, structure=resolve_doc.structure
            )
        else:
            if not isinstance(resolve_doc, dict):
                return {
                    "ok": False,
                    "errors": [_err(E_INSTANCE, "resolve_doc (RQ) required for execution dependency verification")],
                    "checks": 1,
                    "failure_category": E_INSTANCE,
                }
            built = build_context(case, resolve_doc)
            run_ctx = VerificationContext(mapping=built.mapping, structure=built.structure)
    except OracleError as exc:
        return {"ok": False, "errors": [str(exc)], "checks": 1, "failure_category": failure_category([str(exc)])}
    errors: list[str] = []
    checks = _verify_execution_dependencies(run_ctx, doc, errors, 0)
    return {
        "ok": not errors,
        "errors": errors,
        "checks": checks,
        "failure_category": failure_category(errors) if errors else None,
        "obligations": run_ctx.obligations,
    }


def _is_categorized(e: str) -> bool:
    return isinstance(e, str) and e.split(":", 1)[0].strip() in ALL_CATEGORIES
