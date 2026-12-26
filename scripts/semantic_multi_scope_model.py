"""Independent multi-instance symbolic model and Round 5A Round 2 suite.

This module is intentionally separate from ``semantic_source_scope_model.py``:
the earlier single-table finite-state model and its 256 composed cases stay
untouched, while this module models multiple relation instances with symbolic
identities.  The model never reads candidate SQL/RQ/lineage output to build its
expectations and never copies resolver integer allocation rules; physical
instance references are symbolic tokens (``t#ref1``, ``t#ref2``) whose only
property used by acceptance is identity/distinctness.
"""
from __future__ import annotations

import copy
import itertools
from concurrent.futures import ThreadPoolExecutor
import json
import re
import sqlite3
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from semantic_source_scope_model import (
    R5Result,
    compare_error,
    compare_relation,
    ERROR_RE,
    _exec_d4,
)

# ---------------------------------------------------------------------------
# Independent dataset (adds hierarchy table `p`; DDL is real SQLite)
# ---------------------------------------------------------------------------
M_DDL = """
CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);
INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);
CREATE TABLE u (k INTEGER, amount INTEGER);
INSERT INTO u VALUES (1, 90), (2, 20);
CREATE TABLE v (id INTEGER, amount INTEGER, dept INTEGER);
INSERT INTO v VALUES (3, 30, 8), (4, 40, 7);
CREATE TABLE w (id INTEGER, price INTEGER);
INSERT INTO w VALUES (1, 500), (2, 600);
CREATE TABLE p (id INTEGER, parent_id INTEGER, amount INTEGER);
INSERT INTO p VALUES (1, NULL, 10), (2, 1, 20), (3, 1, 30), (4, 2, 40);
"""

BASE_COLS: dict[str, list[str]] = {
    "t": ["id", "amount", "dept"],
    "u": ["k", "amount"],
    "v": ["id", "amount", "dept"],
    "w": ["id", "price"],
    "p": ["id", "parent_id", "amount"],
}
BASE_ROWS: dict[str, list[tuple[Any, ...]]] = {
    "t": [(1, 9, 7), (2, 2, 8)],
    "u": [(1, 90), (2, 20)],
    "v": [(3, 30, 8), (4, 40, 7)],
    "w": [(1, 500), (2, 600)],
    "p": [(1, None, 10), (2, 1, 20), (3, 1, 30), (4, 2, 40)],
}
M_SCHEMA = [
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
    (["v"], ["id", "amount", "dept"]),
    (["w"], ["id", "price"]),
    (["p"], ["id", "parent_id", "amount"]),
]
M_SCHEMA_JSON = json.dumps(
    {"tables": [{"path": p, "columns": c} for p, c in M_SCHEMA]},
    separators=(",", ":"),
)
OPEN_T_SCHEMA_JSON = json.dumps(
    {"tables": [{"path": ["t"], "columns": ["id", "amount", "dept"]}]},
    separators=(",", ":"),
)
CLOSED_TABLES = set(BASE_COLS)


class ModelError(Exception):
    def __init__(self, code: str, message: str = "") -> None:
        super().__init__(f"{code}: {message}")
        self.code = code
        self.message = message


# ---------------------------------------------------------------------------
# Symbolic model state
# ---------------------------------------------------------------------------

@dataclass
class MCol:
    id: int
    name: str | None
    kind: str  # table_column | table_wildcard | computed
    table: str | None = None
    ref: str | None = None
    col: str | None = None
    expr: Any = None  # symbolic expression tree; ("ref", cid) / ("lit", v) / ("bin", op, l, r)
    const: Any = None


@dataclass
class MSlot:
    name: str | None
    cid: int
    table: str | None
    ref: str | None
    col: str | None
    wildcard: bool


@dataclass
class MQual:
    qid: str
    alias: str
    original: list[MSlot]
    allowed: list[int]
    state: str  # Active | Retired


@dataclass
class MFrameCol:
    name: str | None
    cid: int
    alias: str | None
    table: str | None = None
    ref: str | None = None
    wildcard: bool = False


@dataclass
class MState:
    frame: list[MFrameCol] = field(default_factory=list)
    quals: list[MQual] = field(default_factory=list)
    visible: dict[int, str] = field(default_factory=dict)
    cols: dict[int, MCol] = field(default_factory=dict)
    rows: list[dict[Any, Any]] = field(default_factory=list)
    next_cid: int = 0
    next_qid: int = 0
    ref_seq: dict[str, int] = field(default_factory=dict)
    predicates: list[dict[str, Any]] = field(default_factory=list)
    referenced_tables: list[str] = field(default_factory=list)
    intro_log: list[dict[str, Any]] = field(default_factory=list)
    predicate_log: list[dict[str, Any]] = field(default_factory=list)

    def clone(self) -> "MState":
        return copy.deepcopy(self)

    def alloc_cid(self, name, kind, *, table=None, ref=None, col=None, expr=None, const=None) -> int:
        cid = self.next_cid
        self.next_cid += 1
        self.cols[cid] = MCol(cid, name, kind, table, ref, col, expr, const)
        return cid

    def alloc_qid(self) -> str:
        q = f"q#{self.next_qid}"
        self.next_qid += 1
        return q

    def next_ref(self, table: str) -> str:
        n = self.ref_seq.get(table, 0) + 1
        self.ref_seq[table] = n
        return f"{table}#ref{n}"

    # -- unified qualified view ------------------------------------------
    def effective_qualifier_columns(self, q: MQual) -> list[MFrameCol]:
        out: list[MFrameCol] = []
        for idx in q.allowed:
            if idx < 0 or idx >= len(q.original):
                continue
            slot = q.original[idx]
            if slot.wildcard:
                out.append(MFrameCol(None, slot.cid, q.alias, slot.table, slot.ref, True))
            else:
                out.append(MFrameCol(slot.name, slot.cid, q.alias))
        for fc in self.frame:
            if fc.alias != q.alias:
                continue
            if self.visible.get(fc.cid) != q.qid:
                continue
            exists = False
            for e in out:
                if e.cid == fc.cid and e.name == fc.name and e.wildcard == fc.wildcard:
                    exists = True
                    break
            if not exists:
                out.append(fc)
        return out

    def effective_qualified_columns(self, alias: str) -> list[MFrameCol]:
        matching = [q for q in self.quals if q.alias == alias]
        if not matching:
            return [fc for fc in self.frame if fc.alias == alias]
        out: list[MFrameCol] = []
        for q in matching:
            out.extend(self.effective_qualifier_columns(q))
        return out

    def reconcile(self) -> None:
        new_visible: dict[int, str] = {}
        for fc in self.frame:
            owner = self._choose_visible_owner(fc)
            if owner is not None and fc.cid not in new_visible:
                new_visible[fc.cid] = owner
        kept: list[MQual] = []
        for q in self.quals:
            has_visible = any(o == q.qid for o in new_visible.values())
            if q.allowed or has_visible:
                kept.append(q)
        kept_ids = {q.qid for q in kept}
        self.quals = kept
        self.visible = {cid: owner for cid, owner in new_visible.items() if owner in kept_ids}

    def _slot_matches_origin(self, slot: MSlot, fc: MFrameCol, cid: int) -> bool:
        if fc.wildcard:
            return slot.wildcard and slot.cid == cid and slot.table == fc.table and slot.ref == fc.ref
        if slot.wildcard:
            return False
        meta = self.cols.get(cid)
        if meta is None or slot.cid != cid:
            return False
        if meta.kind == "table_column" and meta.table and meta.ref:
            return slot.table == meta.table and slot.ref == meta.ref
        return True

    def _choose_visible_owner(self, fc: MFrameCol) -> str | None:
        if fc.alias is None:
            return None
        existing = self.visible.get(fc.cid)
        if existing is not None:
            for q in self.quals:
                if q.qid == existing and q.alias == fc.alias:
                    return existing
        candidates = [q for q in self.quals if q.alias == fc.alias]
        if len(candidates) == 1:
            return candidates[0].qid
        for q in candidates:
            for slot in q.original:
                if self._slot_matches_origin(slot, fc, fc.cid):
                    return q.qid
        for q in candidates:
            for slot in q.original:
                if slot.wildcard and fc.wildcard and slot.cid == fc.cid:
                    return q.qid
                if not slot.wildcard and not fc.wildcard and slot.cid == fc.cid:
                    return q.qid
        return None

    # -- instance creation ------------------------------------------------
    def _add_instance_meta(
        self, table: str, alias: str, closed: bool, intro_kind: str = "join"
    ) -> tuple[MQual, list[MFrameCol], list[dict[Any, Any]]]:
        ref = self.next_ref(table)
        qid = self.alloc_qid()
        self.intro_log.append({
            "ref": ref, "table": table, "alias": alias, "kind": intro_kind,
            "ordinal": len(self.intro_log),
        })
        base_rows = BASE_ROWS[table]
        slots: list[MSlot] = []
        fcs: list[MFrameCol] = []
        right_rows: list[dict[Any, Any]] = []
        if closed:
            for col in BASE_COLS[table]:
                cid = self.alloc_cid(col, "table_column", table=table, ref=ref, col=col)
                slots.append(MSlot(col, cid, table, ref, col, False))
                fcs.append(MFrameCol(col, cid, alias))
            for row in base_rows:
                right_rows.append({slots[i].cid: row[i] for i in range(len(slots))})
        else:
            wc = self.alloc_cid(None, "table_wildcard", table=table, ref=ref)
            slots.append(MSlot(None, wc, table, ref, None, True))
            fcs.append(MFrameCol(None, wc, alias, table, ref, True))
            for row in base_rows:
                right_rows.append({("wc", wc, col): row[i] for i, col in enumerate(BASE_COLS[table])})
        q = MQual(qid, alias, slots, list(range(len(slots))), "Active")
        return q, fcs, right_rows

    def _install_instance(self, q: MQual, fcs: list[MFrameCol]) -> None:
        self.quals.append(q)
        self.frame.extend(fcs)
        for fc in fcs:
            self.visible[fc.cid] = q.qid

    # -- value/ref resolution --------------------------------------------
    def field_ref(self, alias: str | None, col: str, wildcard_ok: bool = True) -> tuple[Any, ...]:
        if alias is None:
            matches = [fc for fc in self.frame if not fc.wildcard and fc.name == col]
            if len(matches) == 0:
                raise ModelError("undefined_ident", f"unqualified column {col}")
            if len(matches) > 1:
                raise ModelError("ambiguous_column", f"unqualified column {col}")
            return ("cid", matches[0].cid)
        view = self.effective_qualified_columns(alias)
        if not view:
            raise ModelError("undefined_ident", f"unknown alias {alias}")
        matches = [fc for fc in view if not fc.wildcard and fc.name == col]
        wilds = [fc for fc in view if fc.wildcard]
        if len(matches) == 1 and not wilds:
            return ("cid", matches[0].cid)
        # A single named slot plus an open wildcard is ambiguous: the wildcard
        # can legitimately provide the same column name (unified view rule).
        if len(matches) > 1 or (len(matches) >= 1 and wilds):
            raise ModelError("ambiguous_column", f"{alias}.{col}")
        if len(wilds) == 1 and wildcard_ok:
            return ("wc", wilds[0].cid, wilds[0].table, wilds[0].ref, col)
        if len(wilds) > 1:
            raise ModelError("ambiguous_column", f"{alias}.{col}")
        raise ModelError("undefined_ident", f"{alias}.{col}")


def sql_eq(a: Any, b: Any) -> bool:
    if a is None or b is None:
        return False
    return a == b


def sql_arith(op: str, a: Any, b: Any) -> Any:
    if a is None or b is None:
        return None
    if op == "+":
        return a + b
    if op == "-":
        return a - b
    if op == "*":
        return a * b
    if op in ("==", "!=", "<", "<=", ">", ">="):
        if op == "==":
            return 1 if a == b else 0
        if op == "!=":
            return 1 if a != b else 0
        if op == "<":
            return 1 if a < b else 0
        if op == "<=":
            return 1 if a <= b else 0
        if op == ">":
            return 1 if a > b else 0
        if op == ">=":
            return 1 if a >= b else 0
    raise ModelError("invalid_argument", f"unsupported op {op}")


def value_from_row(row: dict[Any, Any], ref: tuple[Any, ...]) -> Any:
    if ref[0] == "cid":
        return row.get(ref[1])
    return row.get(("wc", ref[1], ref[4]))


# ---------------------------------------------------------------------------
# Rendering helpers and expression evaluation
# ---------------------------------------------------------------------------

def render_ref(alias: str | None, col: str) -> str:
    return f"{alias}.{col}" if alias else col


def render_expr(expr: tuple[Any, ...]) -> str:
    kind = expr[0]
    if kind == "lit":
        return str(expr[1])
    if kind == "col":
        return render_ref(expr[1], expr[2])
    if kind == "bin":
        _, op, left, right = expr
        return f"{render_expr(left)} {op} {render_expr(right)}"
    raise ValueError(f"bad expr {expr!r}")


def eval_expr(st: MState, row: dict[Any, Any], expr: tuple[Any, ...]) -> tuple[Any, Any]:
    """Return (row value, symbolic meta expr)."""
    kind = expr[0]
    if kind == "lit":
        return expr[1], ("lit", expr[1])
    if kind == "col":
        alias, col = expr[1], expr[2]
        ref = st.field_ref(alias, col)
        val = value_from_row(row, ref)
        if ref[0] == "cid":
            meta = st.cols[ref[1]]
            if meta.kind == "table_column":
                return val, ("origin", meta.table, meta.ref, meta.col)
            return val, ("ref", ref[1])
        return val, ("origin", ref[2], ref[3], ref[4])
    if kind == "bin":
        _, op, le, rexpr = expr
        lv, lm = eval_expr(st, row, le)
        rv, rm = eval_expr(st, row, rexpr)
        return sql_arith(op, lv, rv), ("bin", op, lm, rm)
    raise ModelError("invalid_argument", f"bad expr {expr!r}")


def expr_uses_physical(expr: Any) -> tuple[bool, Any]:
    """Return (has_constant_leaf, origin_leaves_summary) helper."""
    if not isinstance(expr, tuple):
        return True, None
    if expr[0] == "lit":
        return True, ("lit", expr[1])
    if expr[0] == "origin":
        return False, expr
    if expr[0] == "ref":
        return False, expr
    if expr[0] == "bin":
        lc, _ = expr_uses_physical(expr[2])
        rc, _ = expr_uses_physical(expr[3])
        return lc or rc, expr
    return True, expr


# ---------------------------------------------------------------------------
# Model operations
# ---------------------------------------------------------------------------


def _canon_lit(value: Any) -> Any:
    if isinstance(value, bool):
        return int(value)
    return value


def _symbolic_from_meta(st: "MState", meta: Any, seen: set[int] | None = None) -> dict[str, Any]:
    """Translate an independent model expression meta node into a symbolic tree.

    Leaves reference symbolic relation instances (``table``, ``ref``) rather
    than candidate numeric identifiers.  Computed column references are
    expanded recursively with cycle detection over the model state.
    """
    seen = set() if seen is None else seen
    if not isinstance(meta, tuple) or not meta:
        raise ModelError("invalid_argument", f"bad model meta {meta!r}")
    kind = meta[0]
    if kind == "origin":
        return {"kind": "column", "table": meta[1], "ref": meta[2], "column": meta[3]}
    if kind == "lit":
        return {"kind": "literal", "value": _canon_lit(meta[1])}
    if kind == "bin":
        return {
            "kind": "binary",
            "op": meta[1],
            "left": _symbolic_from_meta(st, meta[2], seen),
            "right": _symbolic_from_meta(st, meta[3], seen),
        }
    if kind == "ref":
        cid = meta[1]
        if cid in seen:
            raise ModelError("reference_cycle", f"model computed column cycle {cid}")
        col = st.cols.get(cid)
        if col is None:
            raise ModelError("unknown_cid", f"model missing cid {cid}")
        if col.kind == "table_column":
            return {"kind": "column", "table": col.table, "ref": col.ref, "column": col.col}
        if col.kind == "table_wildcard":
            return {"kind": "column", "table": col.table, "ref": col.ref, "column": None}
        if col.kind == "computed":
            return _symbolic_from_meta(st, col.expr, seen | {cid})
        if col.kind == "constant":
            return {"kind": "literal", "value": _canon_lit(col.const)}
    if kind == "col":
        ref = st.field_ref(meta[1], meta[2])
        return _symbolic_from_ref(st, ref)
    raise ModelError("invalid_argument", f"unsupported model meta {kind!r}")


def _symbolic_from_ref(st: "MState", ref: tuple[Any, ...]) -> dict[str, Any]:
    if ref[0] == "wc":
        return {"kind": "column", "table": ref[2], "ref": ref[3], "column": ref[4]}
    cid = ref[1]
    meta = st.cols.get(cid)
    if meta is None:
        raise ModelError("unknown_cid", f"model missing cid {cid}")
    if meta.kind == "table_column":
        return {"kind": "column", "table": meta.table, "ref": meta.ref, "column": meta.col}
    if meta.kind == "table_wildcard":
        return {"kind": "column", "table": meta.table, "ref": meta.ref, "column": None}
    if meta.kind == "computed":
        return _symbolic_from_meta(st, meta.expr, {cid})
    if meta.kind == "constant":
        return {"kind": "literal", "value": _canon_lit(meta.const)}
    raise ModelError("invalid_argument", f"unsupported model column kind {meta.kind!r}")


def apply_from(st: MState, table: str, alias: str | None, closed: set[str]) -> tuple[MState, str]:
    st = MState(referenced_tables=[table])
    eff_alias = alias or table
    q, fcs, rows = st._add_instance_meta(table, eff_alias, table in closed, intro_kind="from")
    st._install_instance(q, fcs)
    st.rows = rows
    line = f"from {table}" if eff_alias == table else f"from {eff_alias} = {table}"
    return st, line


def join_condition_matches(
    left: MState,
    left_row: dict[Any, Any],
    right_state: MState,
    right_row: dict[Any, Any],
    cond: tuple[Any, ...],
) -> bool:
    kind = cond[0]
    if kind == "cross":
        return True
    if kind == "eq":
        _, (la, lc), (ra, rc) = cond
        lref = left.field_ref(la if la != "this" else left_alias_for(left, la), lc)
        rref = right_field_ref(right_state, ra if ra != "that" else None, rc)
        return sql_eq(value_from_row(left_row, lref), value_from_row(right_row, rref))
    if kind == "eq_plus":
        _, (la, lc), delta, (ra, rc) = cond
        lref = left.field_ref(la if la != "this" else left_alias_for(left, la), lc)
        rref = right_field_ref(right_state, ra if ra != "that" else None, rc)
        lv = value_from_row(left_row, lref)
        rv = value_from_row(right_row, rref)
        if lv is None or rv is None:
            return False
        return lv + delta == rv
    raise ModelError("invalid_argument", f"bad cond {cond!r}")


def left_alias_for(st: MState, alias: str | None) -> str | None:
    if alias in (None, "this"):
        return None
    return alias


def right_field_ref(right_state: MState, alias: str | None, col: str) -> tuple[Any, ...]:
    # right_state contains only the freshly created right instance metadata
    if alias is None:
        alias = right_state.quals[-1].alias if right_state.quals else None
    return right_state.field_ref(alias, col)


def apply_join(
    st: MState,
    table: str,
    alias: str,
    cond: tuple[Any, ...],
    closed: set[str],
    render_cond: str | None = None,
    render_alias: str | None = None,
) -> tuple[MState, str]:
    if any(q.alias == alias for q in st.quals):
        # Only generated after the old alias is fully gone; otherwise ambiguous.
        raise ModelError("ambiguous_column", f"alias {alias} already present")
    left_rows = st.rows
    nxt = st.clone()
    if table not in nxt.referenced_tables:
        nxt.referenced_tables.append(table)
    eff_alias = alias or table
    q, fcs, right_rows = nxt._add_instance_meta(table, eff_alias, table in closed, intro_kind="join")
    nxt._install_instance(q, fcs)
    right_only = MState(cols=nxt.cols, quals=[q], frame=fcs, visible={fc.cid: q.qid for fc in fcs})
    # Predicate origin metadata (symbolic physical refs) for lineage acceptance.
    def add_predicate_origins(state: MState, ref: tuple[Any, ...]) -> None:
        origins: list[tuple[Any, Any, Any]] = []
        if ref[0] == "wc":
            origins = [(ref[2], ref[3], ref[4])]
        elif ref[0] == "cid":
            meta = state.cols.get(ref[1])
            if meta is not None and meta.kind == "table_column":
                origins = [(meta.table, meta.ref, meta.col)]
            elif meta is not None and meta.kind == "computed" and meta.expr is not None:
                origins = _expr_summary(state, meta.expr, {ref[1]})[0]
        for table, rf, col in origins:
            entry = {"table": table, "ref": rf, "column": col}
            if entry not in nxt.predicates:
                nxt.predicates.append(entry)

    ck = cond[0]
    if ck in ("eq", "eq_plus"):
        la, lc = cond[1]
        if ck == "eq":
            ra, rc = cond[2]
        else:
            ra, rc = cond[3]
        l_alias = None if la in (None, "this") else la
        lref = st.field_ref(l_alias, lc)
        add_predicate_origins(st, lref)
        r_alias = None if ra in (None, "that") else ra
        rref = right_only.field_ref(r_alias, rc)
        add_predicate_origins(right_only, rref)
        left_sym = _symbolic_from_ref(st, lref)
        right_sym = _symbolic_from_ref(right_only, rref)
        if ck == "eq":
            cond_expr = {"kind": "binary", "op": "==", "left": left_sym, "right": right_sym}
        else:
            delta = cond[2]
            if delta == 0:
                cond_expr = {"kind": "binary", "op": "==", "left": left_sym, "right": right_sym}
            elif delta > 0:
                cond_expr = {
                    "kind": "binary", "op": "==",
                    "left": {"kind": "binary", "op": "+", "left": left_sym,
                             "right": {"kind": "literal", "value": _canon_lit(delta)}},
                    "right": right_sym,
                }
            else:
                cond_expr = {
                    "kind": "binary", "op": "==",
                    "left": {"kind": "binary", "op": "-", "left": left_sym,
                             "right": {"kind": "literal", "value": _canon_lit(-delta)}},
                    "right": right_sym,
                }
        right_ref = q.original[0].ref if q.original else None
        nxt.predicate_log.append({
            "kind": "join",
            "ordinal": len(nxt.predicate_log),
            "table": table,
            "alias": eff_alias,
            "right_ref": right_ref,
            "condition": cond_expr,
        })
    joined: list[dict[Any, Any]] = []
    for lr in left_rows:
        for rr in right_rows:
            if join_condition_matches(st, lr, right_only, rr, cond):
                merged = dict(lr)
                merged.update(rr)
                joined.append(merged)
    nxt.rows = joined
    nxt.reconcile()
    if render_cond is None:
        render_cond = render_join_cond(cond)
    ra = render_alias or alias
    line = f"join {ra} = {table} ({render_cond})" if ra != table else f"join {table} ({render_cond})"
    return nxt, line


def render_join_cond(cond: tuple[Any, ...]) -> str:
    kind = cond[0]
    if kind == "cross":
        return "1 == 1"
    if kind == "eq":
        _, (la, lc), (ra, rc) = cond
        return f"{render_ref(la, lc)} == {render_ref(ra, rc)}"
    if kind == "eq_plus":
        _, (la, lc), delta, (ra, rc) = cond
        if delta < 0:
            return f"{render_ref(la, lc)} - {-delta} == {render_ref(ra, rc)}"
        if delta == 0:
            return f"{render_ref(la, lc)} == {render_ref(ra, rc)}"
        return f"{render_ref(la, lc)} + {delta} == {render_ref(ra, rc)}"
    raise ValueError(cond)


def _effective_view_entry(st: MState, alias: str, col: str) -> MFrameCol:
    view = st.effective_qualified_columns(alias)
    matches = [fc for fc in view if not fc.wildcard and fc.name == col]
    if not matches:
        raise ModelError("undefined_ident", f"{alias}.{col}")
    if len(matches) > 1:
        raise ModelError("ambiguous_column", f"{alias}.{col}")
    return matches[0]


def apply_select(st: MState, items: list[tuple[Any, ...]]) -> tuple[MState, str]:
    nxt = st.clone()
    input_frame = st.frame
    input_quals = st.quals
    input_visible = st.visible
    held: dict[str, list[int]] = {}
    blocked: list[str] = []
    new_cols: list[MFrameCol] = []

    def add_allowed_for_q(q: MQual) -> None:
        if q.state != "Active":
            return
        for idx in q.allowed:
            skip = False
            if 0 <= idx < len(q.original):
                slot = q.original[idx]
                if not slot.wildcard and slot.name is not None and slot.name in blocked:
                    skip = True
            if not skip:
                lst = held.setdefault(q.qid, [])
                if idx not in lst:
                    lst.append(idx)

    def add_one_slot(qid: str, idx: int) -> None:
        lst = held.setdefault(qid, [])
        if idx not in lst:
            lst.append(idx)

    def append_col(fc: MFrameCol) -> None:
        for existing in new_cols:
            if existing.cid == fc.cid and existing.name == fc.name and existing.wildcard == fc.wildcard:
                return
        new_cols.append(fc)

    rendered_parts: list[str] = []
    for item in items:
        kind = item[0]
        if kind == "direct":
            name = item[1]
            matches = [fc for fc in input_frame if not fc.wildcard and fc.name == name]
            if not matches:
                raise ModelError("undefined_ident", f"column {name}")
            if len(matches) > 1:
                raise ModelError("ambiguous_column", f"column {name}")
            fc = matches[0]
            blocked.append(name)
            append_col(MFrameCol(name, fc.cid, fc.alias))
            rendered_parts.append(name)
        elif kind == "qual":
            alias, col = item[1], item[2]
            view = st.effective_qualified_columns(alias)
            if not view:
                raise ModelError("undefined_ident", f"unknown table alias `{alias}`")
            matches = [fc for fc in view if not fc.wildcard and fc.name == col]
            wilds = [fc for fc in view if fc.wildcard]
            if len(matches) > 1 or (matches and wilds):
                raise ModelError("ambiguous_column", f"{alias}.{col}")
            if len(matches) == 0:
                if len(wilds) == 1:
                    wfc = wilds[0]
                    cid = nxt.alloc_cid(col, "table_column", table=wfc.table, ref=wfc.ref, col=col)
                    for i, row in enumerate(nxt.rows):
                        row[cid] = row.get(("wc", wfc.cid, col))
                    append_col(MFrameCol(col, cid, alias))
                    rendered_parts.append(f"{alias}.{col}")
                    continue
                if len(wilds) > 1:
                    raise ModelError("ambiguous_column", f"{alias}.{col}")
                raise ModelError("undefined_ident", f"{alias}.{col}")
            fc = matches[0]
            meta_name = nxt.cols[fc.cid].name if nxt.cols.get(fc.cid) and nxt.cols[fc.cid].name else col
            for q in input_quals:
                if q.alias == alias and q.state == "Active":
                    for i, slot in enumerate(q.original):
                        if not slot.wildcard and slot.cid == fc.cid and i in q.allowed:
                            add_one_slot(q.qid, i)
            append_col(MFrameCol(meta_name, fc.cid, alias))
            rendered_parts.append(f"{alias}.{col}")
        elif kind == "qstar":
            alias = item[1]
            matched = st.effective_qualified_columns(alias)
            if not matched:
                raise ModelError("undefined_ident", f"unknown table alias `{alias}` in `{alias}.*`")
            for fc in matched:
                append_col(fc)
            for q in input_quals:
                if q.alias == alias:
                    add_allowed_for_q(q)
            rendered_parts.append(f"{alias}.*")
        elif kind == "rename":
            newname, expr = item[1], item[2]
            blocked.append(newname)
            vals: list[Any] = []
            first_meta = None
            for row in st.rows:
                val, meta = eval_expr(st, row, expr)
                vals.append(val)
                if first_meta is None:
                    first_meta = meta
            if first_meta is None:
                _, first_meta = eval_expr(st, {}, expr)
            cid = nxt.alloc_cid(newname, "computed", expr=first_meta)
            for i, val in enumerate(vals):
                nxt.rows[i][cid] = val
            append_col(MFrameCol(newname, cid, None))
            rendered_parts.append(f"{newname} = {render_expr(expr)}")
        else:
            raise ModelError("invalid_argument", f"bad select item {item!r}")

    if not new_cols:
        raise ModelError("invalid_argument", "select produced empty frame")

    updated: list[MQual] = []
    for q in input_quals:
        if q.state == "Active":
            chosen = held.get(q.qid, [])
            new_allowed: list[int] = []
            for idx in q.allowed:
                if idx in chosen:
                    slot = q.original[idx] if 0 <= idx < len(q.original) else None
                    if slot is not None and not slot.wildcard and slot.name in blocked:
                        continue
                    new_allowed.append(idx)
            updated.append(MQual(q.qid, q.alias, q.original, new_allowed, "Active" if new_allowed else "Retired"))
        else:
            updated.append(MQual(q.qid, q.alias, q.original, list(q.allowed), q.state))
    nxt.quals = updated
    nxt.visible = dict(input_visible)
    nxt.frame = new_cols
    nxt.reconcile()
    line = "select {" + ", ".join(rendered_parts) + "}"
    return nxt, line


def apply_exclude(st: MState, kind: str, alias: str, col: str | None) -> tuple[MState, str]:
    nxt = st.clone()
    actions: list[tuple[str, Any]] = []
    if kind == "qstar":
        removed_cols = [fc for fc in nxt.frame if fc.alias == alias]
        if not removed_cols:
            raise ModelError("undefined_ident", f"{alias}.*")
        nxt.frame = [fc for fc in nxt.frame if fc.alias != alias]
        actions.append(("ExcludeAlias", alias))
        item_str = f"{alias}.*"
    elif kind == "qcol":
        matches = [fc for fc in nxt.frame if not fc.wildcard and fc.name == col and fc.alias == alias]
        if not matches:
            # open wildcard alias -> invalid_argument diagnostic
            if any(fc.alias == alias and fc.wildcard for fc in nxt.frame):
                raise ModelError("invalid_argument", f"cannot exclude {alias}.{col} from unknown schema")
            raise ModelError("undefined_ident", f"{alias}.{col}")
        if len(matches) > 1:
            raise ModelError("ambiguous_column", f"{alias}.{col}")
        targets = [matches[0].cid]
        nxt.frame = [fc for fc in nxt.frame if not (not fc.wildcard and fc.name == col and fc.alias == alias)]
        for cid in targets:
            actions.append(("ExcludeQualified", alias, cid))
        item_str = f"{alias}.{col}"
    elif kind == "ucol":
        matches = [fc for fc in nxt.frame if not fc.wildcard and fc.name == col]
        if not matches:
            raise ModelError("undefined_ident", col)
        if len(matches) > 1:
            raise ModelError("ambiguous_column", col)
        removed_cid = matches[0].cid
        nxt.frame = [fc for fc in nxt.frame if not (not fc.wildcard and fc.name == col)]
        actions.append(("ExcludeUnqualified", removed_cid))
        item_str = col
    else:
        raise ModelError("invalid_argument", kind)
    if not nxt.frame:
        raise ModelError("invalid_argument", "empty frame after exclude")
    # scope apply_exclude_actions on owned copy
    for action in actions:
        if action[0] == "ExcludeAlias":
            a = action[1]
            removed_ids = {q.qid for q in nxt.quals if q.alias == a}
            nxt.quals = [q for q in nxt.quals if q.alias != a]
            nxt.visible = {cid: ow for cid, ow in nxt.visible.items() if ow not in removed_ids}
        elif action[0] == "ExcludeQualified":
            a, target_cid = action[1], action[2]
            new_qs: list[MQual] = []
            for q in nxt.quals:
                if q.alias != a:
                    new_qs.append(q)
                    continue
                kept: list[int] = []
                for idx in q.allowed:
                    if 0 <= idx < len(q.original):
                        slot = q.original[idx]
                        if not slot.wildcard and slot.cid == target_cid:
                            continue
                    kept.append(idx)
                new_qs.append(MQual(q.qid, q.alias, q.original, kept, "Retired" if not kept else q.state))
            nxt.quals = new_qs
        elif action[0] == "ExcludeUnqualified":
            target_cid = action[1]
            new_qs = []
            for q in nxt.quals:
                kept = []
                for idx in q.allowed:
                    if 0 <= idx < len(q.original):
                        slot = q.original[idx]
                        if not slot.wildcard and slot.cid == target_cid:
                            continue
                    kept.append(idx)
                new_qs.append(MQual(q.qid, q.alias, q.original, kept, "Retired" if not kept else q.state))
            nxt.quals = new_qs
    nxt.reconcile()
    return nxt, f"select !{{{item_str}}}"


def apply_derive(st: MState, name: str, expr: tuple[Any, ...]) -> tuple[MState, str]:
    nxt = st.clone()
    vals: list[Any] = []
    first_meta = None
    for row in st.rows:
        val, meta = eval_expr(st, row, expr)
        vals.append(val)
        if first_meta is None:
            first_meta = meta
    if first_meta is None:
        _, first_meta = eval_expr(st, {}, expr)
    if expr[0] == "lit":
        cid = nxt.alloc_cid(name, "computed", expr=first_meta, const=expr[1])
    else:
        cid = nxt.alloc_cid(name, "computed", expr=first_meta)
    for i, val in enumerate(vals):
        nxt.rows[i][cid] = val
    new_frame: list[MFrameCol] = []
    replaced = False
    for fc in nxt.frame:
        if not fc.wildcard and fc.name == name:
            if not replaced:
                new_frame.append(MFrameCol(name, cid, None))
                replaced = True
        else:
            new_frame.append(fc)
    if not replaced:
        new_frame.append(MFrameCol(name, cid, None))
    nxt.frame = new_frame
    nxt.reconcile()
    return nxt, f"derive {{{name} = {render_expr(expr)}}}"


def apply_filter(st: MState, expr: tuple[Any, ...]) -> tuple[MState, str]:
    nxt = st.clone()
    kept: list[dict[Any, Any]] = []
    first_meta = None
    for row in st.rows:
        val, meta = eval_expr(st, row, expr)
        if first_meta is None:
            first_meta = meta
        if val is not None and val is not False and val != 0:
            kept.append(row)
    if first_meta is None:
        _, first_meta = eval_expr(st, {}, expr)
    cond_expr = _symbolic_from_meta(st, first_meta, set())
    origins, _, _ = _expr_summary(st, first_meta, set())
    for table, rf, col in origins:
        entry = {"table": table, "ref": rf, "column": col}
        if entry not in nxt.predicates:
            nxt.predicates.append(entry)
    nxt.rows = kept
    nxt.predicate_log.append({
        "kind": "filter",
        "ordinal": len(nxt.predicate_log),
        "condition": cond_expr,
    })
    return nxt, f"filter {render_expr(expr)}"


def apply_realias(st: MState, new_alias: str) -> tuple[MState, str]:
    nxt = st.clone()
    wc_count = sum(1 for fc in nxt.frame if fc.wildcard)
    if wc_count > 1:
        raise ModelError("invalid_transform", "multiple open wildcards")
    qid = nxt.alloc_qid()
    slots: list[MSlot] = []
    for fc in nxt.frame:
        if fc.wildcard:
            slots.append(MSlot(None, fc.cid, fc.table, fc.ref, None, True))
        else:
            meta = nxt.cols.get(fc.cid)
            if meta is not None and meta.kind == "table_column":
                slots.append(MSlot(fc.name, fc.cid, meta.table, meta.ref, meta.col, False))
            else:
                slots.append(MSlot(fc.name, fc.cid, None, None, None, False))
    new_frame: list[MFrameCol] = []
    for fc in nxt.frame:
        if fc.wildcard:
            new_frame.append(MFrameCol(None, fc.cid, new_alias, fc.table, fc.ref, True))
        else:
            new_frame.append(MFrameCol(fc.name, fc.cid, new_alias))
    q = MQual(qid, new_alias, slots, list(range(len(slots))), "Active")
    nxt.frame = new_frame
    nxt.quals = [q]
    nxt.visible = {}
    for fc in new_frame:
        if fc.cid not in nxt.visible:
            nxt.visible[fc.cid] = qid
    return nxt, ""


def apply_clone(
    st_unused: MState | None,
    table: str,
    selected_cols: list[str] | None,
    alias1: str,
    alias2: str,
    left_join_col: str,
    right_join_col: str,
) -> tuple[MState, list[str]]:
    st = MState()
    cols = selected_cols or list(BASE_COLS[table])
    # A LET-defined relation is one definition instance; each usage below is a
    # local reference to that definition.  The definition's physical source
    # token is shared, while the two usages remain distinct relation instances
    # in scope/quota terms (and carry distinct local reference ids in RQ).
    base_ref = st.next_ref(table)
    q1, fcs1, rows1 = _clone_instance(st, table, alias1, cols, base_ref)
    st._install_instance(q1, fcs1)
    q2, fcs2, rows2 = _clone_instance(st, table, alias2, cols, base_ref)
    st._install_instance(q2, fcs2)
    joined = []
    for r1 in rows1:
        for r2 in rows2:
            v1 = r1[fcs1[cols.index(left_join_col)].cid]
            v2 = r2[fcs2[cols.index(right_join_col)].cid]
            if sql_eq(v1, v2):
                merged = dict(r1)
                merged.update(r2)
                joined.append(merged)
    st.rows = joined
    st.reconcile()
    st.referenced_tables = [table]
    left_meta = st.cols[fcs1[cols.index(left_join_col)].cid]
    right_meta = st.cols[fcs2[cols.index(right_join_col)].cid]
    st.predicates = [
        {"table": left_meta.table, "ref": left_meta.ref, "column": left_meta.col},
        {"table": right_meta.table, "ref": right_meta.ref, "column": right_meta.col},
    ]
    st.intro_log = [
        {"ref": base_ref, "table": table, "alias": alias1, "kind": "from", "ordinal": 0},
        {"ref": base_ref, "table": table, "alias": alias2, "kind": "join", "ordinal": 1},
    ]
    st.predicate_log = [{
        "kind": "join",
        "ordinal": 0,
        "table": table,
        "alias": alias2,
        "right_ref": base_ref,
        "condition": {
            "kind": "binary", "op": "==",
            "left": {"kind": "column", "table": table, "ref": base_ref, "column": left_join_col},
            "right": {"kind": "column", "table": table, "ref": base_ref, "column": right_join_col},
        },
    }]
    return st, []


def _clone_instance(st: MState, table: str, alias: str, cols: list[str], ref: str) -> tuple[MQual, list[MFrameCol], list[dict[Any, Any]]]:
    qid = st.alloc_qid()
    slots: list[MSlot] = []
    fcs: list[MFrameCol] = []
    base_cols = BASE_COLS[table]
    for col in cols:
        cid = st.alloc_cid(col, "table_column", table=table, ref=ref, col=col)
        slots.append(MSlot(col, cid, table, ref, col, False))
        fcs.append(MFrameCol(col, cid, alias))
    rows: list[dict[Any, Any]] = []
    for brow in BASE_ROWS[table]:
        row = {}
        for i, col in enumerate(cols):
            row[fcs[i].cid] = brow[base_cols.index(col)]
        rows.append(row)
    q = MQual(qid, alias, slots, list(range(len(slots))), "Active")
    return q, fcs, rows


# ---------------------------------------------------------------------------
# Model sequence executor / renderer
# ---------------------------------------------------------------------------

@dataclass
class RenderedCase:
    source: str
    expected: Any  # {"cols": [...], "rows": [...]} or {"rc": 1, "code": ...}
    expected_items: list[dict[str, Any]] = field(default_factory=list)
    predicate_origins: list[dict[str, Any]] = field(default_factory=list)
    referenced_tables: list[str] = field(default_factory=list)
    final_state: MState | None = None
    labels: list[str] = field(default_factory=list)
    instance_declarations: list[dict[str, Any]] = field(default_factory=list)
    predicate_expectations: list[dict[str, Any]] = field(default_factory=list)


class RenderCtx:
    def __init__(self) -> None:
        self.defs: list[str] = []
        self.func_n = 0
        self.clone_n = 0


def model_origin_of(st: MState, cid: int, seen: set[int] | None = None) -> dict[str, Any]:
    """Recursively resolve one model cid into symbolic physical origins."""
    seen = seen or set()
    if cid in seen:
        return {"kind": "cycle", "origins": [], "ops": [], "lits": [], "has_const": False}
    seen = seen | {cid}
    meta = st.cols.get(cid)
    if meta is None:
        return {"kind": "unknown", "origins": [], "ops": [], "lits": [], "has_const": False}
    if meta.kind == "table_column":
        return {
            "kind": "table_column",
            "origins": [(meta.table, meta.ref, meta.col)],
            "ops": [],
            "lits": [],
            "has_const": False,
            "table": meta.table,
            "ref": meta.ref,
            "col": meta.col,
        }
    if meta.kind == "table_wildcard":
        return {
            "kind": "table_wildcard",
            "origins": [(meta.table, meta.ref, None)],
            "ops": [],
            "lits": [],
            "has_const": False,
            "table": meta.table,
            "ref": meta.ref,
        }
    origins, ops, lits = _expr_summary(st, meta.expr, seen)
    return {
        "kind": "computed",
        "origins": _dedup_origins(origins),
        "ops": ops,
        "lits": lits,
        "has_const": bool(lits),
    }


def _dedup_origins(origins: list[tuple[Any, Any, Any]]) -> list[tuple[Any, Any, Any]]:
    out = []
    for o in origins:
        if o not in out:
            out.append(o)
    return out


def _expr_summary(st: MState, expr: Any, seen: set[int]) -> tuple[list[tuple[Any, Any, Any]], list[str], list[str]]:
    if not isinstance(expr, tuple):
        return [], [], []
    kind = expr[0]
    if kind == "lit":
        return [], [], [str(expr[1])]
    if kind == "origin":
        return [(expr[1], expr[2], expr[3])], [], []
    if kind == "ref":
        info = model_origin_of(st, expr[1], seen)
        return list(info.get("origins", [])), list(info.get("ops", [])), list(info.get("lits", []))
    if kind == "bin":
        lo, lop, ll = _expr_summary(st, expr[2], seen)
        ro, rop, rl = _expr_summary(st, expr[3], seen)
        return lo + ro, lop + [expr[1]] + rop, ll + rl
    return [], [], []


def final_relation_expectation(st: MState) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    cols: list[str] = []
    rows: list[list[Any]] = [[] for _ in st.rows]
    items: list[dict[str, Any]] = []
    for idx, fc in enumerate(st.frame):
        if fc.wildcard:
            base_cols = BASE_COLS[fc.table or ""]
            for cname in base_cols:
                cols.append(cname)
                for ri, row in enumerate(st.rows):
                    rows[ri].append(row.get(("wc", fc.cid, cname)))
            items.append({
                "kind": "wildcard",
                "name": None,
                "alias": fc.alias,
                "cid": fc.cid,
                "origin": {"kind": "table_wildcard", "table": fc.table, "ref": fc.ref, "col": None,
                           "origins": [(fc.table, fc.ref, None)], "ops": [], "lits": [], "has_const": False},
            })
        else:
            cols.append(fc.name or "")
            for ri, row in enumerate(st.rows):
                rows[ri].append(row.get(fc.cid))
            origin = model_origin_of(st, fc.cid)
            items.append({
                "kind": "single",
                "name": fc.name or "",
                "alias": fc.alias,
                "cid": fc.cid,
                "origin": origin,
            })
    return {"cols": cols, "rows": [tuple(r) for r in rows]}, items


def execute_ops(
    st: MState | None,
    ops: list[tuple[Any, ...]],
    ctx: RenderCtx,
    *,
    closed: set[str],
    lines: list[str] | None = None,
    is_main: bool = True,
) -> tuple[MState, list[str], list[str]]:
    """Execute and render model ops.  Returns (state, lines, labels)."""
    lines = [] if lines is None else lines
    labels: list[str] = []
    for idx, op in enumerate(ops):
        kind = op[0]
        if kind == "from":
            if st is not None:
                raise ModelError("invalid_argument", "duplicate from")
            st, line = apply_from(None, op[1], op[2], closed)  # type: ignore[arg-type]
            lines.append(line)
            labels.append("from_relation")
        elif kind == "join":
            if st is None:
                raise ModelError("invalid_argument", "join before from")
            table, alias, cond = op[1], op[2], op[3]
            st, line = apply_join(st, table, alias, cond, closed)
            lines.append(line)
            labels.append("join_relation")
        elif kind == "select":
            if st is None:
                raise ModelError("invalid_argument", "select before from")
            items = op[1]
            st, line = apply_select(st, items)
            lines.append(line)
            for it in items:
                if it[0] == "direct":
                    labels.append("select_direct")
                elif it[0] == "qual":
                    labels.append("select_qualified")
                elif it[0] == "qstar":
                    labels.append("select_qualified_star")
                elif it[0] == "rename":
                    labels.append("select_rename")
                elif it[0] == "qual_open_single":
                    labels.append("select_qualified")
            if len(items) > 1 and any(i[0] != "qual" for i in items):
                labels.append("select_mixed")
        elif kind == "exclude":
            if st is None:
                raise ModelError("invalid_argument", "exclude before from")
            st, line = apply_exclude(st, op[1], op[2], op[3])
            lines.append(line)
            labels.append("exclude_qualified_star" if op[1] == "qstar" else
                          ("exclude_qualified_column" if op[1] == "qcol" else "select_direct"))
        elif kind == "derive":
            if st is None:
                raise ModelError("invalid_argument", "derive before from")
            name, expr = op[1], op[2]
            # classify overwrite for labels before applying
            existed = any(not fc.wildcard and fc.name == name for fc in st.frame)
            st, line = apply_derive(st, name, expr)
            lines.append(line)
            if expr[0] == "lit":
                labels.append("derive_overwrite" if existed else "derive_constant")
            elif expr[0] == "bin":
                labels.append("derive_overwrite" if existed else "derive_arithmetic")
            else:
                labels.append("derive_overwrite" if existed else "derive_constant")
        elif kind == "filter":
            if st is None:
                raise ModelError("invalid_argument", "filter before from")
            st, line = apply_filter(st, op[1])
            lines.append(line)
            labels.append("filter_predicate")
        elif kind == "realias":
            if st is None:
                raise ModelError("invalid_argument", "realias before from")
            new_alias = op[1]
            st, _ = apply_realias(st, new_alias)
            ctx.func_n += 1
            fname = f"re{ctx.func_n}"
            ctx.defs.append(f"let {fname} = rel -> (from {new_alias} = rel)")
            lines.append(fname)
            labels.append("re_alias_current")
        elif kind == "clone":
            _, table, selected, a1, a2, c1, c2 = op
            st, payload = apply_clone(None, table, selected, a1, a2, c1, c2)
            ctx.clone_n += 1
            bname = f"base{ctx.clone_n}"
            sel = ""
            if selected:
                sel = " | select {" + ", ".join(f"{table}.{c}" for c in selected) + "}"
            ctx.defs.append(f"let {bname} = (from {table}{sel})")
            lines.append(f"from {a1} = {bname}")
            lines.append(f"join {a2} = {bname} ({a1}.{c1} == {a2}.{c2})")
            labels.extend(["from_relation", "join_relation", "clone_scope"])
        elif kind == "child":
            if st is None:
                raise ModelError("invalid_argument", "child before from")
            new_alias, inner = op[1], op[2]
            child_state = st.clone()
            child_state, _ = apply_realias(child_state, new_alias)
            ctx.func_n += 1
            fname = f"fn{ctx.func_n}"
            body_lines = [f"from {new_alias} = rel"]
            child_state, body_lines, inner_labels = execute_ops(
                child_state, inner, ctx, closed=closed, lines=body_lines, is_main=False
            )
            def_text = f"let {fname} = rel -> (\n" + "\n".join("  " + b for b in body_lines) + "\n)"
            ctx.defs.append(def_text)
            lines.append(fname)
            labels.append("enter_child_scope")
            labels.extend(inner_labels)
            labels.append("leave_child_scope")
            st = child_state
        else:
            raise ModelError("invalid_argument", f"unknown op {op!r}")
    return st, lines, labels


def render_model_case(ops: list[tuple[Any, ...]], closed: set[str] | None = None) -> RenderedCase:
    closed = CLOSED_TABLES if closed is None else closed
    ctx = RenderCtx()
    st: MState | None = None
    labels: list[str] = []
    try:
        st, lines, labels = execute_ops(st, ops, ctx, closed=closed)
        if st is None:
            raise ModelError("invalid_argument", "no relation")
        expected, items = final_relation_expectation(st)
        body = list(lines)
        # Predicate sources for join conditions rendered in lines (used for lineage checks)
        pred_sources = []
        seen_pred = set()
        for p in st.predicates:
            key = (p.get("table"), p.get("ref"), p.get("column"))
            if key not in seen_pred:
                seen_pred.add(key)
                pred_sources.append(dict(p))
        source = _assemble_prql(ctx.defs, body)
        return RenderedCase(
            source, expected, items, pred_sources, list(st.referenced_tables), st, labels,
            instance_declarations=copy.deepcopy(st.intro_log),
            predicate_expectations=copy.deepcopy(st.predicate_log),
        )
    except ModelError as exc:
        # Render as much as possible: re-run prefix until failure to build source
        source = _render_until_error(ops, closed, exc)
        return RenderedCase(source, {"rc": 1, "code": exc.code}, [], [], [], None, [])


def _assemble_prql(defs: list[str], lines: list[str]) -> str:
    text = ""
    if defs:
        text += "\n".join(defs) + "\n"
    text += "\n".join(lines) + "\n"
    return text


def _render_until_error(ops: list[tuple[Any, ...]], closed: set[str], err: ModelError) -> str:
    ctx = RenderCtx()
    st: MState | None = None
    lines: list[str] = []
    for idx, op in enumerate(ops):
        try:
            st, new_lines, _ = execute_ops(st, [op], ctx, closed=closed, lines=list(lines))
            lines = new_lines
        except ModelError as sub:
            # append a syntactically plausible failing line for the op
            # we cannot render via model; generate from op shape
            lines.append(_render_failing_op(op))
            break
    return _assemble_prql(ctx.defs, lines)


def _render_failing_op(op: tuple[Any, ...]) -> str:
    kind = op[0]
    if kind == "exclude":
        if op[1] == "qcol":
            return f"select !{{{op[2]}.{op[3]}}}"
        if op[1] == "qstar":
            return f"select !{{{op[2]}.*}}"
        return f"select !{{{op[3]}}}"
    if kind == "select":
        parts = []
        for it in op[1]:
            if it[0] == "direct":
                parts.append(it[1])
            elif it[0] == "qual":
                parts.append(f"{it[1]}.{it[2]}")
            elif it[0] == "qstar":
                parts.append(f"{it[1]}.*")
            elif it[0] == "rename":
                parts.append(f"{it[1]} = {render_expr(it[2])}")
        return "select {" + ", ".join(parts) + "}"
    if kind == "realias":
        return f"# re-alias {op[1]}"
    if kind == "join":
        return f"join {op[2]} = {op[1]} ({render_join_cond(op[3])})"
    if kind == "derive":
        return f"derive {{{op[1]} = {render_expr(op[2])}}}"
    return "# unsupported"


# ---------------------------------------------------------------------------
# Scenario-family generators M01..M16 (symbolic state only, no candidate IO)
# ---------------------------------------------------------------------------

def I_q(a, c):
    return ("qual", a, c)


def I_d(c):
    return ("direct", c)


def I_qstar(a):
    return ("qstar", a)


def I_r(n, a, c):
    return ("rename", n, ("col", a, c))


def E_c(a, c):
    return ("col", a, c)


def E_lit(v):
    return ("lit", v)


def E_bin(op, l, r):
    return ("bin", op, l, r)


def _ops_key(ops) -> str:
    return repr(ops)


def generate_model_case_specs() -> list[dict[str, Any]]:
    """Generate deterministic task-aligned M01..M16 multi-instance checks."""
    specs: list[dict[str, Any]] = []
    seen_ops: set[str] = set()
    seen_sources: set[str] = set()
    litn = [100]

    def lit() -> int:
        litn[0] += 1
        return litn[0]

    def add(family: str, ops: list[tuple[Any, ...]], subclasses: set[str] | None = None,
            closed: set[str] | None = None, schema_text: str | None = None) -> None:
        key = _ops_key(ops)
        if key in seen_ops:
            return
        rendered = render_model_case(ops, closed)
        norm = _normalize_source(rendered.source)
        if norm in seen_sources:
            return

        def has_multi(seq: list[tuple[Any, ...]]) -> bool:
            for o in seq:
                if o[0] in ("join", "clone"):
                    return True
                if o[0] == "child" and has_multi(o[2]):
                    return True
            return False

        # Every model case must involve at least two relation instances or an
        # explicit clone/lifecycle switch; single-table cases are rejected.
        if not has_multi(ops):
            return
        seen_ops.add(key)
        seen_sources.add(norm)
        labels = list(rendered.labels)
        # Record same-alias re-introduction truthfully from the operation stream.
        reuse_labels: list[str] = []

        def scan_alias_reuse(seq: list[tuple[Any, ...]], seen: set[str]) -> None:
            for o in seq:
                if o[0] == "from":
                    seen.add(o[2] or o[1])
                elif o[0] == "join":
                    if o[2] in seen:
                        reuse_labels.append("introduce_same_alias")
                    seen.add(o[2])
                elif o[0] == "realias":
                    seen.add(o[1])
                elif o[0] == "child":
                    seen.add(o[1])
                    scan_alias_reuse(o[2], seen)

        scan_alias_reuse(ops, set())
        labels = labels + reuse_labels
        is_error = isinstance(rendered.expected, dict) and "code" in rendered.expected
        sig = re.sub(r"\b\d+\b", "#", norm)
        specs.append({
            "case_id": f"R5A2-MODEL-{len(specs) + 1:03d}-{family}",
            "family": family,
            "ops": ops,
            "subclasses": sorted(subclasses or []),
            "closed": sorted(closed) if closed is not None else None,
            "schema_text": schema_text,
            "rendered": rendered,
            "operations": sorted(set(labels)),
            "operation_sequence": labels,
            "semantic_signature": sig,
            "schema_mode": "partial_open" if schema_text == OPEN_T_SCHEMA_JSON else "closed",
            "multi_instance": True,
            "is_error": is_error,
            "negative": is_error,
            "paired": bool(subclasses and "single_col_wildcard_pair" in subclasses),
        })

    # =====================================================================
    # M01: two different physical tables exist simultaneously
    # =====================================================================
    m01_forms = [
        ("t", "t", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
        ("t", "t", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id"))),
        ("u", "u", "v", "v", ("eq_plus", ("u", "k"), 2, ("v", "id"))),
        ("t", "t", "w", "w", ("eq", ("t", "id"), ("w", "id"))),
        ("u", "u", "w", "w", ("eq", ("u", "k"), ("w", "id"))),
        ("v", "v", "w", "w", ("eq_plus", ("v", "id"), -2, ("w", "id"))),
    ]
    for ltab, la, rtab, ra, cond in m01_forms:
        lcols, rcols = BASE_COLS[ltab], BASE_COLS[rtab]
        base = [("from", ltab, None), ("join", rtab, ra, cond)]
        union = lcols + rcols
        uniq = [c for c in union if union.count(c) == 1]
        add("M01", base + [("select", [I_q(la, lcols[0]), I_q(ra, rcols[-1])])],
            {"distinct_physical_tables"})
        add("M01", base + [("select", [I_r("l0", la, lcols[0]), I_r("r1", ra, rcols[-1])])],
            {"distinct_physical_tables"})
        uq = next((c for c in uniq if c != lcols[0]), uniq[0] if uniq else lcols[0])
        add("M01", base + [("select", [I_q(la, lcols[0]), I_d(uq)])],
            {"distinct_physical_tables", "mixed_unqualified"})
        add("M01", base + [("exclude", "qcol", ra, rcols[0]),
                           ("select", [I_qstar(la), I_q(ra, rcols[-1])])],
            {"distinct_physical_tables"})
        add("M01", base + [("derive", "total", E_bin("+", E_c(la, lcols[-1]), E_c(ra, rcols[-1]))),
                           ("select", [I_d("total")])],
            {"distinct_physical_tables", "computed_multi_source"})
        add("M01", base + [("select", [I_qstar(la), I_qstar(ra)])],
            {"distinct_physical_tables"})
        add("M01", base + [("select", [I_q(la, lcols[-1]), I_q(ra, rcols[-1])])],
            {"distinct_physical_tables", "same_name_cross_instance"})
        add("M01", base + [("select", [I_qstar(la)])],
            {"distinct_physical_tables"})

    # =====================================================================
    # M02: two different instances of the same physical table
    # =====================================================================
    m03_aliases = [("a", "b"), ("l", "r"), ("p1", "p2"), ("t", "t2")]
    for table in ["t", "v"]:
        cols = BASE_COLS[table]
        for a, b in m03_aliases:
            cond = ("eq", (a, "id"), (b, "id"))
            base = [("from", table, a), ("join", table, b, cond)]
            for pi in range(8):
                c = lit()
                if pi == 0:
                    ops = base + [("select", [I_q(a, "id"), I_q(b, cols[1])])]
                elif pi == 1:
                    ops = base + [("select", [I_q(a, "id"), I_r("a_amt", a, cols[1]),
                                              I_r("b_amt", b, cols[1])])]
                elif pi == 2:
                    ops = base + [("exclude", "qcol", b, cols[1]),
                                  ("select", [I_q(a, "id"), I_q(b, "id"), I_q(b, cols[2])])]
                elif pi == 3:
                    ops = base + [("exclude", "qcol", b, cols[1]),
                                  ("select", [I_qstar(a), I_qstar(b)])]
                elif pi == 4:
                    ops = base + [("derive", cols[1], E_lit(c)),
                                  ("select", [I_r("old", a, cols[1]), I_r("cur", None, cols[1]),
                                              I_r("bamt", b, cols[1])])]
                elif pi == 5:
                    ops = base + [("select", [I_r("aid", a, cols[0]), I_r("bamt", b, cols[1])]),
                                  ("realias", "wide"),
                                  ("select", [I_q("wide", "aid"), I_q("wide", "bamt")])]
                elif pi == 6:
                    ops = base + [("exclude", "qcol", a, cols[2]),
                                  ("exclude", "qcol", b, cols[2]),
                                  ("select", [I_q(a, "id"), I_q(b, cols[1])])]
                else:
                    ops = base + [("derive", cols[1], E_lit(c)),
                                  ("exclude", "qcol", a, cols[1]),
                                  ("select", [I_r("aold", a, cols[1]), I_r("bamt", b, cols[1]),
                                              I_r("cur", None, cols[1])])]
                add("M02", ops, {"same_table_distinct_instances"})

    # p self join with the task's hierarchy rows (child_amount/parent_amount)
    for a, b in [("c", "pr"), ("child", "parent")]:
        cond = ("eq", (a, "parent_id"), (b, "id"))
        base = [("from", "p", a), ("join", "p", b, cond)]
        for pi in range(8):
            c = lit()
            if pi == 0:
                ops = base + [("select", [I_r("child_amount", a, "amount"),
                                          I_r("parent_amount", b, "amount")])]
            elif pi == 1:
                ops = base + [("select", [I_q(a, "id"), I_q(b, "amount")])]
            elif pi == 2:
                ops = base + [("derive", "diff", E_bin("-", E_c(a, "amount"), E_c(b, "amount"))),
                              ("select", [I_r("d", None, "diff"), I_q(a, "id")])]
            elif pi == 3:
                ops = base + [("select", [I_qstar(a), I_qstar(b)])]
            elif pi == 4:
                ops = base + [("exclude", "qcol", b, "amount"),
                              ("select", [I_q(a, "id"), I_q(a, "amount"), I_q(b, "id")])]
            elif pi == 5:
                ops = base + [("exclude", "qcol", a, "parent_id"),
                              ("select", [I_qstar(a), I_q(b, "amount")])]
            elif pi == 6:
                ops = base + [("derive", "amount", E_bin("+", E_c(a, "amount"), E_lit(c))),
                              ("select", [I_r("old", a, "amount"), I_r("cur", None, "amount"),
                                          I_r("parent_amt", b, "amount")])]
            else:
                ops = base + [("select", [I_q(a, "amount"), I_q(b, "id"), I_q(b, "amount")])]
            add("M02", ops, {"same_table_distinct_instances"})

    # LET-defined relation used through two local instances (clone_scope)
    clone_choices = [
        ("t", ["id", "amount"], "id", "id"),
        ("t", ["id", "amount", "dept"], "id", "id"),
        ("t", None, "id", "id"),
        ("v", ["id", "amount"], "id", "id"),
        ("u", ["k", "amount"], "k", "k"),
        ("v", ["id", "amount", "dept"], "id", "id"),
        ("t", ["id", "amount"], "amount", "amount"),
        ("u", ["k", "amount"], "amount", "amount"),
    ]
    for table, sel, c1, c2 in clone_choices:
        for a1, a2 in [("a", "b"), ("l", "r")]:
            cols = sel or BASE_COLS[table]
            ops = [("clone", table, sel, a1, a2, c1, c2),
                   ("select", [I_q(a1, cols[0]), I_q(a2, cols[-1])])]
            add("M02", ops, {"same_table_distinct_instances", "clone_scope"})

    # =====================================================================
    # M03: old qualified instance fully exits then same alias is reused
    # =====================================================================
    reuse_cfgs = [
        ("v", 2), ("v", 1), ("v", 3), ("v", 4), ("v", 5), ("w", 6),
        ("w", 0), ("w", 1), ("w", 2), ("w", 3), ("w", 4), ("w", 5),
    ]
    m03_contexts: list[tuple[list[tuple[Any, ...]], str, str, tuple[Any, ...]]] = []
    for old_alias, old_table in (("u", "u"), ("z", "u")):
        for join_table, delta in reuse_cfgs:
            if join_table == "v":
                cond = ("eq_plus", ("t", "id"), 2 if delta is None else delta, (old_alias, "id"))
            else:
                cond = ("eq", ("t", "id"), (old_alias, "id")) if delta == 0 else (
                    "eq_plus", ("t", "id"), delta, (old_alias, "id"))
            base_ops = [("from", "t", None),
                        ("join", old_table, old_alias, ("eq", ("t", "id"), (old_alias, "k")))]
            m03_contexts.append((base_ops, join_table, old_alias, cond))
    assert len(m03_contexts) == 24, len(m03_contexts)
    for ctx_i, (base_ops, join_table, reused_alias, cond) in enumerate(m03_contexts):
        old = base_ops[1][2]
        newcols = BASE_COLS[join_table]
        c0, c1 = newcols[0], newcols[1]
        for pi in range(8):
            c = lit()
            ops = list(base_ops)
            if pi == 0:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_qstar(reused_alias)])]
            elif pi == 1:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_qstar(reused_alias)]),
                        ("select", [I_q(reused_alias, c0)])]
            elif pi == 2:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_q(reused_alias, c0), I_q(reused_alias, c1)])]
            elif pi == 3:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_r("a", reused_alias, c0), I_r("b", reused_alias, c1)])]
            elif pi == 4:
                other_tbl = "w" if join_table == "v" else "v"
                if other_tbl == "w":
                    other_cond = ("eq", ("t", "id"), (reused_alias, "id"))
                else:
                    other_cond = ("eq_plus", ("t", "id"), 2, (reused_alias, "id"))
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_qstar(reused_alias)]),
                        ("exclude", "qstar", reused_alias, None),
                        ("join", other_tbl, reused_alias, other_cond),
                        ("select", [I_qstar(reused_alias)])]
            elif pi == 5:
                ops += [("exclude", "qstar", old, None),
                        ("derive", "amount", E_lit(c)),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_qstar(reused_alias)])]
            elif pi == 6:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("select", [I_q(reused_alias, c0), I_q(reused_alias, c1)]),
                        ("derive", "extra", E_lit(c)),
                        ("select", [I_d("extra")])]
            else:
                ops += [("exclude", "qstar", old, None),
                        ("join", join_table, reused_alias, cond),
                        ("derive", "total", E_bin("+", E_c(reused_alias, c0), E_c(reused_alias, c1))),
                        ("select", [I_d("total")])]
            add("M03", ops, {"exit_alias_reuse_partial"})

    # =====================================================================
    # M04: one qualified instance only partially invalidated
    # =====================================================================
    m04_contexts = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))],
         "u", ["k", "amount"]),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))],
         "u", ["k", "amount"]),
        ([("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))],
         "v", ["id", "amount", "dept"]),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))],
         "b", ["id", "amount", "dept"]),
        ([("from", "p", "c"), ("join", "p", "pr", ("eq", ("c", "parent_id"), ("pr", "id")))],
         "c", ["id", "parent_id", "amount"]),
    ]
    for base, target, cols in m04_contexts:
        c0, c1, clast = cols[0], cols[1], cols[-1]
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("select", [I_q(target, c1)])], {"partial_retain"})
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("select", [I_q(target, c0)])], {"partial_retain", "negative_diagnostic"})
        add("M04", base + [("exclude", "qcol", target, clast),
                           ("select", [I_qstar(target)])], {"partial_retain"})
        add("M04", base + [("exclude", "qcol", target, clast),
                           ("select", [I_q(target, clast)])], {"partial_retain", "negative_diagnostic"})
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("derive", c0, E_lit(lit())),
                           ("select", [I_q(target, c1)])], {"partial_retain"})
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("derive", c0, E_lit(lit())),
                           ("select", [I_q(target, c0)])], {"partial_retain", "negative_diagnostic"})
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("select", [I_qstar(target)]),
                           ("select", [I_q(target, c1)])], {"partial_retain"})
        add("M04", base + [("exclude", "qcol", target, c0),
                           ("derive", "extra", E_lit(lit())),
                           ("select", [I_qstar(target), I_d("extra")])], {"partial_retain"})

    # =====================================================================
    # M05: qualified and ordinary (unqualified) projection mixed
    # =====================================================================
    m05_contexts = [
        ("A", [("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id")))],
         "t", "amount", ["amount", "dept", "price"]),
        ("B", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))],
         "t", "id", ["id", "dept", "k"]),
        ("C", [("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))],
         "v", "id", ["id", "dept", "k"]),
        ("D", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
               ("exclude", "qcol", "u", "amount")], "t", "id", ["id", "amount", "dept", "k"]),
    ]
    for label, base, target, qcol, uniq in m05_contexts:
        tcols = BASE_COLS[target] if target in ("t", "v") else ["id", "amount"]
        qname = target + "." + qcol
        del qname
        uq = next((x for x in uniq if x != qcol), uniq[0])
        uq2 = next((x for x in uniq if x not in (qcol, uq)), uq)
        uq_expr = next((x for x in uniq if x not in (uq, qcol, "amount")), uq)
        other = next((x for x in tcols if x != qcol), tcols[0])
        add("M05", base + [("select", [I_q(target, qcol), I_d(uq)])],
            {"mixed_projection"})
        add("M05", base + [("select", [I_d(uq), I_q(target, other)])],
            {"mixed_projection"})
        add("M05", base + [("select", [I_d(uq), I_d(uq2)])],
            {"mixed_projection"})
        add("M05", base + [("select", [I_r("qn", target, qcol), I_d(uq)])],
            {"mixed_projection"})
        add("M05", base + [("derive", "total", E_bin("+", E_c(target, "amount" if "amount" in tcols else qcol),
                                                      E_c(None, uq_expr))),
                           ("select", [I_d("total"), I_q(target, qcol)])],
            {"mixed_projection"})
        add("M05", base + [("select", [I_qstar(target), I_d(uq)])],
            {"mixed_projection", "single_col_wildcard_pair"})
        if label in ("A", "B", "C"):
            amb = "id" if label == "A" else "amount"
            add("M05", base + [("select", [I_d(amb)])],
                {"mixed_projection", "negative_diagnostic"})
        else:
            add("M05", base + [("select", [I_d("missing_col")])],
                {"mixed_projection", "negative_diagnostic"})
        add("M05", base + [("select", [I_d("no_such_column")])],
            {"mixed_projection", "negative_diagnostic"})

    # =====================================================================
    # M06: immediately visible owner differs from persistent capability
    # =====================================================================
    m06_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "t", "u", "amount"),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))], "v", "u", "amount"),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))], "a", "b", "amount"),
        ([("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id")))], "t", "w", "price"),
    ]
    for base, la, ra, rcol in m06_bases:
        add("M06", base + [("derive", "amount", E_lit(lit())),
                           ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"visible_owner_vs_capability"})
        add("M06", base + [("derive", "amount", E_lit(lit())),
                           ("select", [I_r("old", la, "amount"), I_r("rold", ra, rcol),
                                       I_r("cur", None, "amount")])],
            {"visible_owner_vs_capability"})
        add("M06", base + [("select", [I_qstar(la)]),
                           ("derive", "amount", E_lit(lit())),
                           ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"visible_owner_vs_capability"})
        add("M06", base + [("derive", "extra", E_bin("+", E_c(la, "amount"), E_lit(lit()))),
                           ("select", [I_r("la_amt", la, "amount"), I_r("extra_out", None, "extra")])],
            {"visible_owner_vs_capability"})
        add("M06", base + [("select", [I_r("k0", la, "id"), I_r("k1", la, "amount")]),
                           ("realias", "rw"),
                           ("select", [I_q("rw", "k0"), I_q("rw", "k1")])],
            {"visible_owner_vs_capability"})
        add("M06", base + [("derive", "amount", E_lit(lit())),
                           ("select", [I_d("amount"), I_q(la, "id")])],
            {"visible_owner_vs_capability"})

    # =====================================================================
    # M07: direct projection followed by derive overwrite
    # =====================================================================
    m07_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "t", "u"),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))], "v", "u"),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))], "a", "b"),
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "t", "u"),
    ]
    for base, la, ra in m07_bases:
        sel2 = [("select", [I_q(la, "id"), I_q(la, "amount")])]
        add("M07", base + sel2 + [("derive", "amount", E_lit(lit())),
                                  ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"project_then_overwrite"})
        add("M07", base + sel2 + [("derive", "amount", E_bin("*", E_c(None, "amount"), E_lit(2))),
                                  ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"project_then_overwrite"})
        add("M07", base + sel2 + [("derive", "extra", E_bin("+", E_c(None, "amount"), E_lit(lit()))),
                                  ("select", [I_r("base_amt", None, "amount"),
                                              I_r("extra_out", None, "extra")])],
            {"project_then_overwrite"})
        add("M07", base + [("select", [I_q(la, "id"), I_q(la, "amount")]),
                           ("derive", "amount", E_bin("+", E_c(la, "amount"), E_lit(lit()))),
                           ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"project_then_overwrite"})
        add("M07", base + [("select", [I_qstar(la)]),
                           ("derive", "amount", E_lit(lit())),
                           ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"project_then_overwrite"})
        add("M07", base + sel2 + [("derive", "amount", E_lit(lit())),
                                  ("derive", "amount", E_lit(lit())),
                                  ("select", [I_r("old", la, "amount"), I_r("cur", None, "amount")])],
            {"project_then_overwrite"})
        add("M07", base + [("select", [I_qstar(la)]),
                           ("derive", "amount", E_lit(lit())),
                           ("select", [I_qstar(la)])],
            {"project_then_overwrite"})
        add("M07", base + [("select", [I_q(la, "id"), I_q(la, "amount")]),
                           ("derive", "amount", E_lit(lit())),
                           ("select", [I_r("old", la, "amount"), I_q(la, "id")])],
            {"project_then_overwrite"})

    # =====================================================================
    # M08: introduce a new physical JOIN after logical re-alias
    # =====================================================================
    realias_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"), I_r("x2", "u", "amount")])],
         [("v", "v", "amount", ("eq_plus", ("rw", "x0"), 2, ("v", "id"))),
          ("u", "u2", "amount", ("eq", ("rw", "x0"), ("u2", "k"))),
          ("w", "w", "price", ("eq", ("rw", "x0"), ("w", "id")))], ["x1", "x2"]),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k"))),
          ("select", [I_r("x0", "v", "id"), I_r("x1", "v", "amount"), I_r("x2", "u", "amount")])],
         [("u", "u2", "amount", ("eq_plus", ("rw", "x0"), -2, ("u2", "k"))),
          ("w", "w", "price", ("eq_plus", ("rw", "x0"), -2, ("w", "id")))], ["x1", "x2"]),
        ([("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"), I_r("x2", "w", "price")])],
         [("u", "u2", "amount", ("eq", ("rw", "x0"), ("u2", "k"))),
          ("v", "v", "amount", ("eq_plus", ("rw", "x0"), 2, ("v", "id")))], ["x1", "x2"]),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
          ("select", [I_r("x0", "a", "id"), I_r("x1", "a", "amount"), I_r("x2", "b", "amount")])],
         [("v", "v", "amount", ("eq_plus", ("rw", "x0"), 2, ("v", "id"))),
          ("t", "t2", "amount", ("eq", ("rw", "x0"), ("t2", "id")))], ["x1", "x2"]),
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"),
                      I_r("x2", "u", "amount"), I_r("x3", "v", "amount")])],
         [("w", "w", "price", ("eq", ("rw", "x0"), ("w", "id"))),
          ("t", "t2", "amount", ("eq", ("rw", "x0"), ("t2", "id")))], ["x1", "x3"]),
        ([("from", "u", None), ("join", "w", "w", ("eq", ("u", "k"), ("w", "id"))),
          ("select", [I_r("x0", "u", "k"), I_r("x1", "u", "amount"), I_r("x2", "w", "price")])],
         [("v", "v", "amount", ("eq_plus", ("rw", "x0"), 2, ("v", "id"))),
          ("u", "u2", "amount", ("eq", ("rw", "x0"), ("u2", "k")))], ["x1", "x2"]),
    ]
    for base, joins, selnames in realias_bases:
        for jtab, jalias, jcol, jcond in joins[:3]:
            rbase = base + [("realias", "rw")]
            add("M08", rbase + [("join", jtab, jalias, jcond),
                                ("select", [I_q("rw", "x1"), I_q(jalias, jcol)])],
                {"re_alias_interleave"})
            add("M08", rbase + [("join", jtab, jalias, jcond),
                                ("select", [I_r("leftv", "rw", "x1"),
                                            I_r("rightv", jalias, jcol)])],
                {"re_alias_interleave"})
            add("M08", rbase + [("join", jtab, jalias, jcond),
                                ("derive", "total", E_bin("+", E_c("rw", "x1"), E_c(jalias, jcol))),
                                ("select", [I_r("tot", None, "total")])],
                {"re_alias_interleave"})
            add("M08", rbase + [("join", jtab, jalias, jcond),
                                ("select", [I_q("rw", "x0"), I_q("rw", "x1"),
                                            I_q(jalias, jcol)])],
                {"re_alias_interleave"})

    # =====================================================================
    # M09: multiple logical re-aliases then a physical JOIN
    # =====================================================================
    for base, joins, _selnames in realias_bases[:5]:
        for jtab, jalias, jcol, jcond in joins[:2]:
            cond2 = tuple(
                ("eq_plus", ("w2", "x0"), cond[2], cond[3]) if cond[0] == "eq_plus"
                and cond[1] == ("rw", "x0") else
                (("eq", ("w2", "x0"), cond[2]) if cond[0] == "eq" and cond[1] == ("rw", "x0") else cond)
                for cond in [jcond]
            )[0]
            rbase = base + [("realias", "w1"), ("realias", "w2")]
            add("M09", rbase + [("join", jtab, jalias, cond2),
                                ("select", [I_q("w2", "x1"), I_q(jalias, jcol)])],
                {"re_alias_interleave"})
            add("M09", rbase + [("join", jtab, jalias, cond2),
                                ("select", [I_r("leftv", "w2", "x1"),
                                            I_r("rightv", jalias, jcol)])],
                {"re_alias_interleave"})
        # three re-alias levels for one join choice
        jtab, jalias, jcol, jcond = joins[0]
        cond3 = tuple(
            ("eq_plus", ("w3", "x0"), cond[2], cond[3]) if cond[0] == "eq_plus"
            and cond[1] == ("rw", "x0") else
            (("eq", ("w3", "x0"), cond[2]) if cond[0] == "eq" and cond[1] == ("rw", "x0") else cond)
            for cond in [jcond]
        )[0]
        rbase = base + [("realias", "w1"), ("realias", "w2"), ("realias", "w3")]
        add("M09", rbase + [("join", jtab, jalias, cond3),
                            ("select", [I_q("w3", "x1"), I_q(jalias, jcol)])],
            {"re_alias_interleave"})

    # =====================================================================
    # M10: several physical references before creating a logical qualifier
    # =====================================================================
    multi_bases = [
        ("m0", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "t", "u", "v"),
        ("m1", [("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id"))),
                ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "t", "v", "u"),
        ("m2", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("join", "w", "w", ("eq", ("t", "id"), ("w", "id")))], "t", "u", "w"),
        ("m3", [("from", "u", None), ("join", "t", "t", ("eq", ("u", "k"), ("t", "id"))),
                ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "u", "t", "v"),
        ("m4", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("join", "t", "t2", ("eq", ("t", "id"), ("t2", "id")))], "t", "u", "t2"),
        ("m5", [("from", "v", None), ("join", "t", "t", ("eq_plus", ("v", "id"), -2, ("t", "id"))),
                ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "v", "t", "u"),
    ]

    def _alias_cols(alias: str) -> list[str]:
        return BASE_COLS["t"] if alias == "t2" else BASE_COLS[alias]

    for bi, (blabel, bops, a0, a1, a2) in enumerate(multi_bases):
        for pi in range(8):
            c = lit()
            ops = list(bops)
            ca0, ca1, ca2 = _alias_cols(a0), _alias_cols(a1), _alias_cols(a2)
            alias = f"all{bi}{pi}"
            if pi == 0:
                ops += [("select", [I_q(a0, ca0[0]), I_q(a1, ca1[0]), I_q(a2, ca2[0])])]
            elif pi == 1:
                ops += [("exclude", "qcol", a1, ca1[-1]),
                        ("select", [I_qstar(a0), I_qstar(a2)])]
            elif pi == 2:
                ops += [("derive", "amount", E_lit(c)),
                        ("select", [I_r("tamt", a0, ca0[-1]), I_r("cur", None, "amount")])]
            elif pi == 3:
                ops += [("exclude", "qstar", a1, None),
                        ("select", [I_qstar(a0), I_q(a2, ca2[0])])]
            elif pi == 4:
                ops += [("exclude", "qcol", a0, ca0[1]),
                        ("select", [I_q(a0, ca0[0]), I_q(a2, ca2[-1])])]
            elif pi == 5:
                ops += [("select", [I_r("x0", a0, ca0[0]), I_r("x1", a1, ca1[-1]),
                                    I_r("x2", a2, ca2[-1])]),
                        ("realias", alias),
                        ("select", [I_q(alias, "x0"), I_q(alias, "x1"), I_q(alias, "x2")])]
            elif pi == 6:
                ops += [("select", [I_r("x0", a0, ca0[0]), I_r("x1", a1, ca1[-1])]),
                        ("child", "wrap", [("select", [I_r("y0", "wrap", "x0"),
                                                       I_r("y1", "wrap", "x1")])])]
            else:
                ops += [("derive", "s", E_bin("+", E_c(a0, ca0[-1]), E_c(a2, ca2[-1]))),
                        ("select", [I_d("s"), I_q(a0, ca0[0])])]
            subs = {"multi_join"}
            if pi in (5, 6):
                subs.add("re_alias_interleave")
            add("M10", ops, subs)

    # =====================================================================
    # M11: several physical sources combined into one logical output
    # =====================================================================
    m11_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))],
         "t", E_bin("+", E_c("t", "amount"), E_c("u", "amount"))),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))],
         "a", E_bin("-", E_c("a", "amount"), E_c("b", "amount"))),
        ([("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))],
         "t", E_bin("+", E_c("t", "amount"), E_c("v", "amount"))),
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))],
         "t", E_bin("+", E_bin("+", E_c("t", "amount"), E_c("u", "amount")), E_c("v", "amount"))),
        ([("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id")))],
         "t", E_bin("*", E_c("t", "amount"), E_c("w", "price"))),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))],
         "v", E_bin("-", E_c("v", "amount"), E_c("u", "amount"))),
        ([("from", "p", "c"), ("join", "p", "pr", ("eq", ("c", "parent_id"), ("pr", "id")))],
         "c", E_bin("-", E_c("c", "amount"), E_c("pr", "amount"))),
    ]
    for base, overwrite_alias, expr in m11_bases:
        add("M11", base + [("derive", "calc", expr),
                           ("select", [I_r("calc_out", None, "calc")])],
            {"computed_multi_source"})
        add("M11", base + [("derive", "calc", expr),
                           ("select", [I_d("calc")])],
            {"computed_multi_source"})
        add("M11", base + [("derive", "calc", expr),
                           ("select", [I_r("calc_out", None, "calc"),
                                       I_q(overwrite_alias, "id")])],
            {"computed_multi_source"})
        add("M11", base + [("derive", "amount", expr),
                           ("select", [I_r("old", overwrite_alias, "amount"),
                                       I_r("cur", None, "amount")])],
            {"computed_multi_source"})

    # =====================================================================
    # M12: partial-open relation logical rebinding
    # =====================================================================
    open_contexts = [
        ("o0", "w", "w", ("eq", ("t", "id"), ("w", "id")), [], ["t", "w"]),
        ("o1", "u", "u", ("eq", ("t", "id"), ("u", "k")), [], ["t", "u"]),
        ("o2", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")), [], ["t", "v"]),
        ("o3", "w", "w", ("eq", ("t", "id"), ("w", "id")),
         [("exclude", "qcol", "t", "dept"), ("derive", "tag", E_lit(453))], ["t", "w"]),
        ("o4", "u", "u", ("eq", ("t", "id"), ("u", "k")),
         [("exclude", "qcol", "t", "amount")], ["t", "u"]),
        ("o5", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")),
         [("derive", "extra", E_lit(461))], ["t", "v"]),
        ("o6", "w", "w", ("eq", ("t", "id"), ("w", "id")),
         [("derive", "amount", E_lit(451))], ["t", "w"]),
        ("o7", "u", "u", ("eq", ("t", "id"), ("u", "k")),
         [("derive", "dept", E_lit(452))], ["t", "u"]),
    ]
    for oi, (olabel, otable, oalias, ocond, extra_ops, aliases) in enumerate(open_contexts):
        ocols = BASE_COLS[otable]
        for pi in range(8):
            ops = [("from", "t", None), ("join", otable, oalias, ocond)] + list(extra_ops)
            if pi == 0:
                ops += [("select", [I_qstar("t"), I_qstar(oalias)])]
            elif pi == 1:
                if olabel in ("o3", "o7"):
                    ops += [("exclude", "qcol", "t", "id"),
                            ("select", [I_qstar("t"), I_qstar(oalias)])]
                else:
                    ops += [("exclude", "qcol", "t", "dept"),
                            ("select", [I_qstar("t"), I_qstar(oalias)])]
            elif pi == 2:
                ops += [("select", [I_q("t", "id"), I_qstar(oalias)])]
            elif pi == 3:
                ops += [("select", [I_q(oalias, ocols[0])])]
            elif pi == 4:
                ops += [("select", [I_q(oalias, ocols[0]), I_q(oalias, ocols[1])])]
            elif pi == 5:
                ops += [("exclude", "qstar", oalias, None), ("select", [I_qstar("t")])]
            elif pi == 6:
                ops += [("select", [I_q(oalias, ocols[-1])])]
            else:
                ops += [("exclude", "qcol", oalias, ocols[0])]
            add("M12", ops, {"partial_open"}, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)

    for otable, open_col in (("w", "price"), ("u", "k"), ("v", "amount")):
        ocols = BASE_COLS[otable]
        base = [("from", "t", None), ("join", otable, otable, (("eq", ("t", "id"), ("w", "id")) if otable == "w"
                                                               else ("eq", ("t", "id"), ("u", "k")) if otable == "u"
                                                               else ("eq_plus", ("t", "id"), 2, ("v", "id"))))]
        add("M12", base + [("select", [I_qstar("t"), I_qstar(otable)]),
                           ("realias", "rw"),
                           ("select", [I_qstar("rw")])],
            {"partial_open", "partial_open_rebind"}, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)
        if otable != "v":
            add("M12", base + [("select", [I_qstar("t"), I_qstar(otable)]),
                               ("realias", "rw"),
                               ("select", [I_q("rw", open_col)])],
                {"partial_open", "partial_open_rebind"}, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)
        else:
            add("M12", base + [("select", [I_qstar("t"), I_qstar(otable)]),
                               ("realias", "rw"),
                               ("select", [I_q("rw", open_col)])],
                {"partial_open", "partial_open_rebind", "negative_diagnostic"},
                closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)
        add("M12", base + [("derive", "tag", E_lit(lit())),
                           ("select", [I_qstar("t"), I_qstar(otable)]),
                           ("realias", "rw"),
                           ("select", [I_qstar("rw")])],
            {"partial_open", "partial_open_rebind"}, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)
        add("M12", base + [("select", [I_q("t", "id"), I_q(otable, ocols[-1])]),
                           ("realias", "rw"),
                           ("select", [I_qstar("rw")])],
            {"partial_open", "partial_open_rebind"}, closed={"t"}, schema_text=OPEN_T_SCHEMA_JSON)

    # =====================================================================
    # M13: same-named fields coming from different relation instances
    # =====================================================================
    m13_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "t", "u", ["amount"]),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))], "a", "b",
         ["id", "amount", "dept"]),
        ([("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "t", "v",
         ["id", "amount", "dept"]),
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "t", "u", ["amount"]),
    ]
    for base, la, ra, shared in m13_bases:
        c0 = shared[0]
        c1 = shared[1] if len(shared) > 1 else shared[0]
        lid = "id"
        add("M13", base + [("select", [I_q(la, c0), I_q(ra, c0)])],
            {"same_name_cross_instance"})
        add("M13", base + [("select", [I_r("left_" + c0, la, c0), I_r("right_" + c0, ra, c0)])],
            {"same_name_cross_instance"})
        add("M13", base + [("select", [I_q(ra, c0), I_q(la, c0)])],
            {"same_name_cross_instance"})
        add("M13", base + [("derive", "diff", E_bin("-", E_c(la, c0), E_c(ra, c0))),
                           ("select", [I_r("diff_out", None, "diff")])],
            {"same_name_cross_instance"})
        add("M13", base + [("select", [I_qstar(la), I_qstar(ra)])],
            {"same_name_cross_instance"})
        add("M13", base + [("select", [I_q(la, c0), I_r("right_col", ra, c0), I_q(la, lid)])],
            {"same_name_cross_instance"})
        add("M13", base + [("derive", "total", E_bin("+", E_c(la, c0), E_c(ra, c0))),
                           ("select", [I_r("total_out", None, "total"), I_q(la, lid)])],
            {"same_name_cross_instance"})
        add("M13", base + [("exclude", "qcol", la, c0),
                           ("select", [I_q(la, lid), I_q(ra, c0)])],
            {"same_name_cross_instance"})

    # =====================================================================
    # M14: parent-child and sibling scope isolation
    # =====================================================================
    parent_setups = [
        ("p0", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("select", [I_r("tid", "t", "id"), I_r("ua", "u", "amount")])],
         ["tid", "ua"]),
        ("p1", [("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id"))),
                ("select", [I_r("tid", "t", "id"), I_r("tamt", "t", "amount"),
                            I_r("vamt", "v", "amount")])],
         ["tid", "tamt", "vamt"]),
        ("p2", [("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id"))),
                ("select", [I_r("tid", "t", "id"), I_r("tamt", "t", "amount"),
                            I_r("price1", "w", "price")])],
         ["tid", "tamt", "price1"]),
        ("p3", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("exclude", "qcol", "u", "amount")],
         ["id", "amount", "dept", "k"]),
        ("p4", [("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
                ("select", [I_r("aid", "a", "id"), I_r("aamt", "a", "amount"),
                            I_r("bamt", "b", "amount")])],
         ["aid", "aamt", "bamt"]),
        ("p5", [("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k"))),
                ("select", [I_r("vid", "v", "id"), I_r("vamt", "v", "amount")])],
         ["vid", "vamt"]),
    ]
    child_bodies = [
        ("c0", lambda a, cols: [("select", [I_q(a, cols[0]), I_q(a, cols[1])])]),
        ("c1", lambda a, cols: [("derive", "d", E_bin("*", E_c(a, cols[1]), E_lit(2))),
                                ("select", [I_d("d")])]),
        ("c2", lambda a, cols: [("exclude", "qcol", a, cols[-1]), ("select", [I_qstar(a)])]),
        ("c3", lambda a, cols: [("select", [I_r("z0", a, cols[0]), I_r("z1", a, cols[1])])]),
    ]
    for si, (plabel, pops, pcols) in enumerate(parent_setups):
        for ci2, (clabel, fn) in enumerate(child_bodies):
            ops = list(pops) + [("child", "x", fn("x", pcols))]
            add("M14", ops, {"parent_child_sibling", "re_alias_interleave"})

    sibling_bases = [
        ("t", "u", "u", ("eq", ("t", "id"), ("u", "k")), [I_r("x0", "t", "id"),
                                                           I_r("x1", "t", "amount"),
                                                           I_r("x2", "u", "amount")]),
        ("v", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")), [I_r("x0", "v", "id"),
                                                                   I_r("x1", "v", "amount"),
                                                                   I_r("x2", "u", "amount")]),
        ("t", "w", "w", ("eq", ("t", "id"), ("w", "id")), [I_r("x0", "t", "id"),
                                                           I_r("x1", "t", "amount"),
                                                           I_r("x2", "w", "price")]),
        ("t", "t", "b", ("eq", ("t", "id"), ("b", "id")), [I_r("x0", "t", "id"),
                                                           I_r("x1", "t", "amount"),
                                                           I_r("x2", "b", "amount")]),
    ]
    for i in range(8):
        c = lit()
        ltab, rtab, ralias, cond, sel = sibling_bases[i % 4]
        base = [("from", ltab, None), ("join", rtab, ralias, cond), ("select", sel)]
        if i % 2 == 0:
            inner = [("select", [I_q("x", "x0"), I_q("x", "x1")])]
        else:
            inner = [("derive", "delta", E_bin("+", E_c("x", "x1"), E_lit(c))),
                     ("select", [I_d("delta"), I_q("x", "x0")])]
        add("M14", base + [("child", "x", inner)],
            {"parent_child_sibling", "re_alias_interleave"})

    # children that perform JOINs after re-alias (scope isolation + re-alias)
    child_join_parents = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"), I_r("x2", "u", "amount")])],
         ("v", "v", "amount", ("eq_plus", ("q", "x0"), 2, ("v", "id")))),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k"))),
          ("select", [I_r("x0", "v", "id"), I_r("x1", "v", "amount"), I_r("x2", "u", "amount")])],
         ("w", "w", "price", ("eq_plus", ("q", "x0"), -2, ("w", "id")))),
        ([("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"), I_r("x2", "w", "price")])],
         ("u", "u", "amount", ("eq", ("q", "x0"), ("u", "k")))),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id"))),
          ("select", [I_r("x0", "a", "id"), I_r("x1", "a", "amount"), I_r("x2", "b", "amount")])],
         ("v", "v", "amount", ("eq_plus", ("q", "x0"), 2, ("v", "id")))),
    ]
    for pbase, (jtab, jalias, jcol, jcond) in child_join_parents:
        body1 = [("join", jtab, jalias, jcond),
                 ("select", [I_q("q", "x1"), I_q(jalias, jcol)])]
        add("M14", pbase + [("child", "q", body1)],
            {"parent_child_sibling", "re_alias_interleave"})
        body2 = [("join", jtab, jalias, jcond),
                 ("derive", "combined", E_bin("+", E_c("q", "x1"), E_c(jalias, jcol))),
                 ("select", [I_r("combined_out", None, "combined")])]
        add("M14", pbase + [("child", "q", body2)],
            {"parent_child_sibling", "re_alias_interleave"})

    # sequential child calls (two isolated function scopes in one pipeline)
    for base, sel_a, sel_b in [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
          ("select", [I_r("x0", "t", "id"), I_r("x1", "t", "amount"), I_r("x2", "u", "amount")])],
         [I_r("y0", "x", "x0"), I_r("y1", "x", "x1")], [I_q("y", "y0"), I_q("y", "y1")]),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k"))),
          ("select", [I_r("x0", "v", "id"), I_r("x1", "v", "amount"), I_r("x2", "u", "amount")])],
         [I_r("y0", "x", "x0"), I_r("y1", "x", "x1")], [I_q("y", "y0"), I_q("y", "y1")]),
    ]:
        ops = base + [("child", "x", [("select", sel_a)]),
                      ("child", "y", [("select", sel_b)])]
        add("M14", ops, {"parent_child_sibling", "re_alias_interleave"})

    # =====================================================================
    # M15: qualified single column and qualified wildcard consistency
    # =====================================================================
    m15_contexts = [
        ("g0", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))], "t"),
        ("g1", [("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))], "t"),
        ("g2", [("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))], "a"),
        ("g3", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("derive", "amount", E_lit(lit()))], "t"),
        ("g4", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("select", [I_q("t", "id"), I_q("t", "amount"), I_q("t", "dept")])], "t"),
        ("g5", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("exclude", "qcol", "u", "k")], "t"),
        ("g6", [("from", "t", None), ("join", "w", "w", ("eq", ("t", "id"), ("w", "id")))], "t"),
        ("g7", [("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k"))),
                ("exclude", "qstar", "u", None)], "t"),
    ]
    for gi, (glabel, base, alias) in enumerate(m15_contexts):
        for pi in range(8):
            c = lit()
            ops = list(base)
            if pi == 0:
                ops += [("select", [I_qstar(alias)]), ("select", [I_r("x", alias, "id")])]
            elif pi == 1:
                ops += [("select", [I_q(alias, "id")]), ("select", [I_qstar(alias)])]
            elif pi == 2:
                ops += [("exclude", "qcol", alias, "dept"), ("select", [I_qstar(alias)])]
            elif pi == 3:
                ops += [("select", [I_qstar(alias)]), ("exclude", "qcol", alias, "dept"),
                        ("select", [I_q(alias, "id")])]
            elif pi == 4:
                ops += [("derive", "amount", E_lit(c)),
                        ("select", [I_r("old", alias, "amount"), I_r("cur", None, "amount")])]
            elif pi == 5:
                ops += [("select", [I_q(alias, "amount")]), ("select", [I_qstar(alias)])]
            elif pi == 6:
                ops += [("select", [I_qstar(alias)]), ("derive", "amount", E_lit(c)),
                        ("select", [I_qstar(alias)])]
            else:
                ops += [("select", [I_qstar(alias)]), ("select", [I_qstar(alias)])]
            add("M15", ops, {"single_col_wildcard_pair"})

    # =====================================================================
    # M16: continuous projection / exclude / overwrite / rebinding
    # =====================================================================
    m16_bases = [
        ([("from", "t", None), ("join", "u", "u", ("eq", ("t", "id"), ("u", "k")))],
         "t", "u", ("id", "amount", "dept"), ("k", "amount"),
         ("v", "v", "amount", ("eq_plus", ("t", "id"), 2, ("v", "id")))),
        ([("from", "t", None), ("join", "v", "v", ("eq_plus", ("t", "id"), 2, ("v", "id")))],
         "t", "v", ("id", "amount", "dept"), ("id", "amount", "dept"),
         ("u", "u", "amount", ("eq", ("t", "id"), ("u", "k")))),
        ([("from", "t", "a"), ("join", "t", "b", ("eq", ("a", "id"), ("b", "id")))],
         "a", "b", ("id", "amount", "dept"), ("id", "amount", "dept"),
         ("v", "v", "amount", ("eq_plus", ("a", "id"), 2, ("v", "id")))),
        ([("from", "v", None), ("join", "u", "u", ("eq_plus", ("v", "id"), -2, ("u", "k")))],
         "v", "u", ("id", "amount", "dept"), ("k", "amount"),
         ("t", "t2", "amount", ("eq_plus", ("v", "id"), -2, ("t2", "id")))),
    ]
    for base, la, ra, lcols, rcols, (jtab, jalias, jcol, jcond) in m16_bases:
        c0, c1 = lcols[0], lcols[1]
        r0, r1 = rcols[0], rcols[1]
        sel3 = [("select", [I_q(la, c0), I_q(la, c1), I_q(ra, r0)])]
        add("M16", base + sel3 + [("derive", "tag", E_lit(lit())),
                                  ("select", [I_q(la, c0), I_d("tag")])],
            {"continuous_chain"})
        add("M16", base + sel3 + [("exclude", "qcol", la, c1),
                                  ("select", [I_q(la, c0), I_q(ra, r0)])],
            {"continuous_chain"})
        add("M16", base + [("select", [I_r("x0", la, c0), I_r("x1", la, c1), I_r("x2", ra, r0)]),
                           ("realias", "rw"),
                           ("derive", "tot", E_bin("+", E_c("rw", "x0"), E_c("rw", "x1"))),
                           ("select", [I_d("tot"), I_q("rw", "x2")])],
            {"continuous_chain", "re_alias_interleave"})
        add("M16", base + sel3 + [("derive", "extra", E_bin("+", E_c(la, c1), E_lit(lit()))),
                                  ("select", [I_r("old", la, c1), I_r("extra_out", None, "extra")])],
            {"continuous_chain"})
        add("M16", base + [("exclude", "qcol", ra, r0),
                           ("select", [I_q(la, c0), I_q(la, c1), I_q(ra, r1)]),
                           ("derive", "tag", E_lit(lit())),
                           ("select", [I_qstar(la), I_d("tag")])],
            {"continuous_chain"})
        add("M16", base + sel3 + [("join", jtab, jalias, (("eq_plus", (la, c0), jcond[2], jcond[3])
                                                         if jcond[0] == "eq_plus" else
                                                         ("eq", (la, c0), (jalias, jcol)))),
                                  ("select", [I_q(la, c1), I_q(jalias, jcol)])],
            {"continuous_chain"})
        add("M16", base + [("select", [I_qstar(la)]),
                           ("derive", c1, E_lit(lit())),
                           ("select", [I_r("old", la, c1), I_r("cur", None, c1)])],
            {"continuous_chain"})
        add("M16", base + sel3 + [("exclude", "qcol", ra, r0),
                                  ("select", [I_q(la, c0), I_q(la, c1)]),
                                  ("realias", "rw"),
                                  ("select", [I_q("rw", c0), I_q("rw", c1)])],
            {"continuous_chain", "re_alias_interleave"})

    return specs


def _cond_delta(cond: tuple[Any, ...]) -> int:
    if cond[0] == "eq_plus":
        return cond[2]
    return 0


_NORM_COMMENT_RE = re.compile(r"#[^\n]*")


def _normalize_source(source: str) -> str:
    s = _NORM_COMMENT_RE.sub("", source)
    s = re.sub(r"\s+", " ", s).strip().lower()
    return s


# ---------------------------------------------------------------------------
# Model case execution and suite statistics
# ---------------------------------------------------------------------------

def build_multi_instance_cases(compiler: Any) -> list[R5Result]:
    S = "r5a2-multi-instance-model"
    specs = generate_model_case_specs()
    out: list[R5Result] = []
    for idx, spec in enumerate(specs):
        rendered: RenderedCase = spec["rendered"]
        family = spec["family"]
        subs = spec["subclasses"]
        schema_text = spec["schema_text"] or M_SCHEMA_JSON
        cid = f"R5A2-MODEL-{idx + 1:03d}-{family}"
        expected = rendered.expected
        out_rc = compiler.compile_raw_schema_text(rendered.source, schema_text)
        notes: dict[str, Any] = {
            "family": family,
            "subclasses": subs,
            "source": rendered.source,
            "expected_kind": "error" if isinstance(expected, dict) and "code" in expected else "relation",
            "real_db": False,
        }
        if isinstance(expected, dict) and "code" in expected:
            m = ERROR_RE.search(out_rc.stderr or "")
            code = m.group(1) if m else None
            ok = out_rc.rc != 0 and code == expected["code"]
            detail = "" if ok else f"expected error {expected['code']} got rc={out_rc.rc} code={code} stderr={out_rc.stderr[:160]}"
            observed = {"rc": out_rc.rc, "code": code}
            out.append(R5Result(cid, S, ok, detail, "", expected, observed, notes))
            continue
        if out_rc.rc != 0:
            out.append(R5Result(cid, S, False, f"compile failed: {out_rc.stderr[:200]}", "", expected,
                                {"rc": out_rc.rc, "stderr": out_rc.stderr[:160]},
                                {**notes, "execution_status": "compile_error"}))
            continue
        try:
            con = sqlite3.connect(":memory:")
            con.executescript(M_DDL)
            cur = con.execute(out_rc.sql)
            cols = [d[0] for d in (cur.description or [])]
            rows = [tuple(r) for r in cur.fetchall()]
            observed = {"cols": cols, "rows": rows}
            ok, detail = compare_relation(observed, expected)
        except Exception as exc:
            observed = {"sqlite_error": str(exc)}
            ok, detail = False, f"sqlite error: {exc}"
            notes["execution_status"] = "sql_error"
        else:
            notes["execution_status"] = "executed"
            notes["real_db"] = True
        out.append(R5Result(cid, S, ok, detail, out_rc.sql, expected, observed, notes))
    return out


# ---------------------------------------------------------------------------
# Real CLI observation collection (compile + SQLite + resolve + lineage)
# ---------------------------------------------------------------------------

def _run_cli(bin_path: str, args: list[str], stdin_text: str) -> tuple[int, str, str]:
    r = subprocess.run(
        [bin_path, *args],
        input=stdin_text.encode("utf-8"),
        capture_output=True,
        timeout=60,
    )
    return (
        r.returncode,
        r.stdout.decode("utf-8", "replace"),
        r.stderr.decode("utf-8", "replace"),
    )


def collect_observation(
    bin_path: str, source: str, schema_text: str | None = None, ddl: str | None = None
) -> dict[str, Any]:
    schema = M_SCHEMA_JSON if schema_text is None else schema_text
    ddl_text = M_DDL if ddl is None else ddl
    obs: dict[str, Any] = {"source": source, "schema_text": schema, "ddl": ddl_text}
    rc, so, se = _run_cli(
        bin_path,
        ["compile", "--target", "sql.sqlite", "--no-signature", "--schema-json", schema],
        source,
    )
    obs["compile"] = {"rc": rc, "stdout": so, "stderr": se}
    if rc == 0:
        try:
            con = sqlite3.connect(":memory:")
            con.executescript(ddl_text)
            cur = con.execute(so)
            obs["sql_result"] = {
                "cols": [d[0] for d in (cur.description or [])],
                "rows": [tuple(r) for r in cur.fetchall()],
            }
        except Exception as exc:
            obs["sql_result"] = {"error": str(exc)}
    else:
        obs["sql_result"] = None
    for key, args in (
        ("resolve", ["resolve", "--json", "--schema-json", schema]),
        ("lineage", ["lineage", "--json", "--schema-json", schema]),
        ("detailed", ["lineage", "--detailed", "--json", "--schema-json", schema]),
    ):
        rc2, so2, se2 = _run_cli(bin_path, args, source)
        entry: dict[str, Any] = {"rc": rc2, "stderr": se2[:400]}
        if rc2 == 0:
            try:
                entry["doc"] = json.loads(so2)
            except Exception as exc:
                entry["json_error"] = str(exc)
        obs[key] = entry
    return obs


def _error_code_from_stderr(stderr: str) -> str | None:
    m = ERROR_RE.search(stderr or "")
    return m.group(1) if m else None


# ---------------------------------------------------------------------------
# RQ recursive CID -> origin oracle
# ---------------------------------------------------------------------------

class RefMapper:
    """Consistency mapping between model symbolic refs and actual numeric refs."""

    def __init__(self) -> None:
        self.exp_to_act: dict[tuple[str, str], tuple[tuple[str, ...], int]] = {}
        self.act_to_exp: dict[tuple[tuple[str, ...], int], tuple[str, str]] = {}

    def bind(self, table: str, ref: str, path: tuple[str, ...], act_ref: int) -> str | None:
        exp_key = (table, ref)
        act_key = (path, act_ref)
        if exp_key in self.exp_to_act and self.exp_to_act[exp_key] != act_key:
            return f"symbolic ref {table}/{ref} mapped to two actual refs"
        if act_key in self.act_to_exp and self.act_to_exp[act_key] != exp_key:
            return f"actual ref {act_key} reused by distinct symbolic instances"
        self.exp_to_act[exp_key] = act_key
        self.act_to_exp[act_key] = exp_key
        return None


def _rq_tables(doc: dict[str, Any]) -> dict[int, list[str]] | None:
    tables = doc.get("tables")
    if not isinstance(tables, list):
        return None
    out: dict[int, list[str]] = {}
    for t in tables:
        if not isinstance(t, dict):
            return None
        tid = t.get("id")
        if not isinstance(tid, int):
            return None
        rel = t.get("relation")
        path: list[str] | None = None
        if isinstance(rel, dict) and isinstance(rel.get("path"), list):
            path = [str(x) for x in rel["path"]]
        elif isinstance(t.get("name"), str):
            path = [t["name"]]
        out[tid] = path or []
    return out


def _rq_output_cids(doc: dict[str, Any]) -> tuple[list[int], dict[int, dict[str, Any]], dict[int, list[str]]]:
    errors: list[str] = []
    if not isinstance(doc, dict) or doc.get("kind") != "query":
        raise ValueError("RQ doc is not a query")
    rel = doc.get("relation")
    if not isinstance(rel, dict) or rel.get("kind") != "pipeline":
        raise ValueError("RQ relation is not a pipeline")
    transforms = rel.get("transforms")
    if not isinstance(transforms, list) or not transforms:
        raise ValueError("RQ pipeline transforms missing")
    last = transforms[-1]
    if not isinstance(last, dict) or last.get("kind") != "select":
        # Resolver is expected to append a terminal select; fail loudly if not.
        raise ValueError("RQ pipeline lacks terminal select projection")
    cids = last.get("columns")
    if not isinstance(cids, list) or not cids or not all(isinstance(c, int) for c in cids):
        raise ValueError("RQ terminal select columns malformed")
    if len(set(cids)) != len(cids):
        raise ValueError("RQ terminal select contains duplicate cids")
    cols_reg = doc.get("columns")
    if not isinstance(cols_reg, list) or not cols_reg:
        raise ValueError("RQ columns registry missing")
    registry: dict[int, dict[str, Any]] = {}
    for idx, entry in enumerate(cols_reg):
        if not isinstance(entry, dict):
            raise ValueError("RQ columns registry entry malformed")
        if entry.get("id") != idx:
            raise ValueError("RQ columns registry ids are not contiguous/unique")
        if idx in registry:
            raise ValueError("RQ duplicate column id")
        registry[idx] = entry
    for cid in cids:
        if cid not in registry:
            raise ValueError(f"RQ output cid {cid} not in registry")
    rel_cols = rel.get("columns")
    if not isinstance(rel_cols, list) or len(rel_cols) != len(cids):
        raise ValueError("RQ relation.columns length disagrees with terminal select")
    for rc in rel_cols:
        if not isinstance(rc, dict) or rc.get("kind") not in ("single", "wildcard"):
            raise ValueError("RQ relation.columns entry malformed")
    tables = _rq_tables(doc)
    if tables is None:
        raise ValueError("RQ tables metadata malformed")
    return cids, registry, tables


def _rq_table_def_map(doc: dict[str, Any]) -> dict[int, dict[str, Any]]:
    tables = doc.get("tables")
    out: dict[int, dict[str, Any]] = {}
    if isinstance(tables, list):
        for t in tables:
            if isinstance(t, dict) and isinstance(t.get("id"), int):
                out[t["id"]] = t
    return out


def _rq_resolve_table_column(
    doc: dict[str, Any],
    tid: int,
    tref: int,
    col: str,
    visiting: set[int],
    table_visiting: set[tuple[int, int]],
) -> list[tuple[int, int, str]]:
    """Resolve a table_column origin; pipeline-defined local tables trace to their sources."""
    defs = _rq_table_def_map(doc)
    table = defs.get(tid)
    if not isinstance(table, dict):
        raise ValueError(f"RQ origin references undeclared table_id {tid}")
    rel = table.get("relation")
    if not isinstance(rel, dict):
        raise ValueError("RQ referenced table relation missing")
    kind = rel.get("kind")
    if kind == "extern_ref":
        path = rel.get("path")
        if not isinstance(path, list) or not path:
            raise ValueError("RQ extern_ref path missing")
        return [(tid, tref, col)]
    if kind == "pipeline":
        cols = rel.get("columns")
        if not isinstance(cols, list) or not cols:
            raise ValueError("RQ local relation columns missing")
        idx = None
        for i, c in enumerate(cols):
            if isinstance(c, dict) and c.get("kind") == "single" and c.get("name") == col:
                idx = i
                break
        if idx is None:
            raise ValueError(f"RQ local relation has no exported single column {col!r}")
        transforms = rel.get("transforms")
        if not isinstance(transforms, list) or not transforms:
            raise ValueError("RQ local relation transforms missing")
        last = transforms[-1]
        if not isinstance(last, dict) or last.get("kind") != "select":
            raise ValueError("RQ local relation lacks terminal select")
        export_cids = last.get("columns")
        if not isinstance(export_cids, list) or len(export_cids) != len(cols):
            raise ValueError("RQ local relation export cids mismatch")
        cid = export_cids[idx]
        if not isinstance(cid, int):
            raise ValueError("RQ local relation export cid malformed")
        key = (tid, cid)
        if key in table_visiting:
            raise ValueError("RQ cyclic local relation reference")
        traced = _rq_trace(doc, cid, visiting, table_visiting | {key})
        return traced["origins"]
    raise ValueError(f"unknown RQ table relation kind {kind!r}")


def _rq_trace(
    doc: dict[str, Any],
    cid: int,
    visiting: set[int] | None = None,
    table_visiting: set[tuple[int, int]] | None = None,
) -> dict[str, Any]:
    visiting = visiting or set()
    table_visiting = table_visiting or set()
    if cid in visiting:
        raise ValueError("RQ cyclic column reference")
    cols_reg = doc["columns"]
    if cid < 0 or cid >= len(cols_reg):
        raise ValueError("RQ column_ref target out of range")
    entry = cols_reg[cid]
    origin = entry.get("origin")
    if not isinstance(origin, dict):
        raise ValueError("RQ column origin missing")
    kind = origin.get("kind")
    if kind == "table_column":
        tid, tref, col = origin.get("table_id"), origin.get("table_ref_id"), origin.get("column")
        if not isinstance(tid, int) or not isinstance(tref, int) or not isinstance(col, str):
            raise ValueError("RQ table_column origin malformed")
        resolved = _rq_resolve_table_column(doc, tid, tref, col, visiting | {cid}, table_visiting)
        return {
            "origins": resolved,
            "ops": [],
            "lits": [],
            "wildcard": False,
            "kind": "table_column",
        }
    if kind == "table_wildcard":
        tid, tref = origin.get("table_id"), origin.get("table_ref_id")
        if not isinstance(tid, int) or not isinstance(tref, int):
            raise ValueError("RQ table_wildcard origin malformed")
        return {
            "origins": [(tid, tref, None)],
            "ops": [],
            "lits": [],
            "wildcard": True,
            "kind": "table_wildcard",
        }
    if kind == "computed":
        expr = origin.get("expr")
        return _rq_trace_expr(doc, expr, visiting | {cid})
    raise ValueError(f"unknown RQ origin kind {kind!r}")


def _rq_trace_expr(doc: dict[str, Any], expr: Any, visiting: set[int]) -> dict[str, Any]:
    if not isinstance(expr, dict):
        raise ValueError("RQ computed expr malformed")
    ek = expr.get("kind")
    if ek == "column_ref":
        ref_id = expr.get("id")
        if not isinstance(ref_id, int):
            raise ValueError("RQ column_ref id malformed")
        return _rq_trace(doc, ref_id, visiting)
    if ek == "literal":
        val = expr.get("value")
        if not isinstance(val, str):
            val = str(val)
        return {"origins": [], "ops": [], "lits": [val], "wildcard": False, "kind": "computed"}
    if ek == "binary":
        op = expr.get("op")
        if not isinstance(op, str):
            raise ValueError("RQ binary op missing")
        left = _rq_trace_expr(doc, expr.get("left"), visiting)
        right = _rq_trace_expr(doc, expr.get("right"), visiting)
        return {
            "origins": left["origins"] + right["origins"],
            "ops": left["ops"] + [op] + right["ops"],
            "lits": left["lits"] + right["lits"],
            "wildcard": left["wildcard"] or right["wildcard"],
            "kind": "computed",
        }
    if ek == "unary":
        inner = _rq_trace_expr(doc, expr.get("expr"), visiting)
        return {
            "origins": inner["origins"],
            "ops": inner["ops"] + [str(expr.get("op", "unary"))],
            "lits": inner["lits"],
            "wildcard": inner["wildcard"],
            "kind": "computed",
        }
    raise ValueError(f"unsupported RQ expr kind {ek!r}")


def _match_origins(
    expected: list[tuple[str, str, Any]],
    actual: list[tuple[tuple[str, ...], int, Any]],
    mapper: RefMapper,
    *,
    allow_wildcard: bool,
) -> list[str]:
    errs: list[str] = []
    if len(expected) != len(actual):
        return [f"origin count mismatch expected={expected} actual={actual}"]
    if len(expected) == 0:
        return []
    # Try deterministic order match first; if table/col ordering differs try simple permutation for <=3.
    pairs: list[tuple[int, int]] | None = None
    for perm in itertools.permutations(range(len(actual))):
        ok_order = True
        for i, j in enumerate(perm):
            et, eref, ecol = expected[i]
            apath, aref, acol = actual[j]
            if not apath or apath[-1] != et:
                ok_order = False
                break
            if allow_wildcard:
                if acol != ecol:
                    ok_order = False
                    break
            else:
                if acol != ecol:
                    ok_order = False
                    break
        if ok_order:
            pairs = [(i, perm[i]) for i in range(len(expected))]
            break
    if pairs is None:
        return [f"origin table/column mismatch expected={expected} actual={actual}"]
    local = RefMapper()
    local.exp_to_act = dict(mapper.exp_to_act)
    local.act_to_exp = dict(mapper.act_to_exp)
    for i, j in pairs:
        et, eref, ecol = expected[i]
        apath, aref, acol = actual[j]
        if eref is None:
            continue
        err = local.bind(et, eref, tuple(apath), aref)
        if err:
            errs.append(err)
            return errs
    mapper.exp_to_act = local.exp_to_act
    mapper.act_to_exp = local.act_to_exp
    return errs


def verify_rq(doc: dict[str, Any], case: dict[str, Any], mapper: Any = None) -> tuple[list[str], int]:
    """Delegate to the independent frozen-mapping acceptance oracle."""
    from semantic_acceptance_oracle import VerificationContext, verify_rq as _verify_rq
    ctx = mapper if isinstance(mapper, VerificationContext) else None
    return _verify_rq(doc, case, ctx)


# ---------------------------------------------------------------------------
# Lineage oracle (direct sources, predicate sources, detailed nodes)
# ---------------------------------------------------------------------------

def _validate_span(obj: dict[str, Any], what: str, errors: list[str]) -> None:
    span = obj.get("span")
    if not isinstance(span, dict) or not isinstance(span.get("start"), int) or not isinstance(span.get("end"), int):
        errors.append(f"{what}: span malformed")
    elif span["start"] > span["end"]:
        errors.append(f"{what}: span start>end")


def _validate_nodes_edges(
    doc: dict[str, Any],
    lineage_cols: list[dict[str, Any]],
    errors: list[str],
    *,
    detailed: bool,
) -> None:
    nodes = doc.get("nodes")
    if not isinstance(nodes, list) or not nodes:
        errors.append(f"{'detailed ' if detailed else ''}lineage nodes missing")
        return
    ids = set()
    node_by_id: dict[int, dict[str, Any]] = {}
    out_nodes: dict[int, dict[str, Any]] = {}
    for node in nodes:
        if not isinstance(node, dict):
            errors.append("lineage node malformed")
            return
        nid = node.get("id")
        if not isinstance(nid, int) or nid in ids:
            errors.append("lineage node id duplicate/malformed")
            return
        ids.add(nid)
        node_by_id[nid] = node
        kind = node.get("kind")
        if kind == "output_column":
            oi = node.get("output_index")
            if not isinstance(oi, int):
                errors.append("lineage output node missing output_index")
                return
            out_nodes[oi] = node
            if not isinstance(node.get("cid"), int) or not isinstance(node.get("name"), (str, type(None))):
                errors.append("lineage output node metadata malformed")
                return
        elif kind == "column":
            if node.get("cid") is not None and not isinstance(node.get("cid"), int):
                errors.append("lineage column node cid malformed")
                return
        elif kind == "source_column":
            if node.get("source_kind") != "extern_table":
                errors.append("lineage source node kind malformed")
                return
            p = node.get("table_path")
            if not isinstance(p, list) or not p:
                errors.append("lineage source node table_path malformed")
                return
            if not isinstance(node.get("table_id"), int) or not isinstance(node.get("table_ref_id"), int):
                errors.append("lineage source node table identity malformed")
                return
            if not isinstance(node.get("is_wildcard"), bool):
                errors.append("lineage source node wildcard flag malformed")
                return
        else:
            errors.append(f"lineage node kind unknown {kind!r}")
            return
    for idx, col in enumerate(lineage_cols):
        node = out_nodes.get(idx)
        if node is None:
            errors.append(f"lineage missing output_column node {idx}")
            continue
        if node.get("cid") != col.get("cid"):
            errors.append(f"lineage output node {idx} cid mismatch")
        if node.get("name") != col.get("name"):
            errors.append(f"lineage output node {idx} name mismatch")
        if col.get("node_id") != node.get("id"):
            errors.append(f"lineage column {idx} node_id mismatch")
        if bool(node.get("is_wildcard")) != bool(col.get("is_wildcard")):
            errors.append(f"lineage output node {idx} wildcard flag mismatch")
    edges = doc.get("edges")
    if not isinstance(edges, list):
        errors.append("lineage edges missing")
    else:
        for e in edges:
            if not isinstance(e, dict):
                errors.append("lineage edge malformed")
                return
            if e.get("from_node") not in ids or e.get("to_node") not in ids:
                errors.append("lineage edge references unknown node")
                return
            if e.get("role") not in ("direct", "predicate"):
                errors.append("lineage edge role malformed")
                return
            if not isinstance(e.get("transforms"), list):
                errors.append("lineage edge transforms malformed")
                return
            via_ref = e.get("via_table_ref_id")
            via_alias = e.get("via_table_alias")
            if via_ref is not None and not isinstance(via_ref, int):
                errors.append("lineage edge via_table_ref_id malformed")
                return
            if via_alias is not None and not isinstance(via_alias, str):
                errors.append("lineage edge via_table_alias malformed")
                return
            target = node_by_id.get(e.get("to_node"))
            if isinstance(target, dict) and target.get("kind") == "source_column":
                if via_ref != target.get("table_ref_id") or via_alias != target.get("table_alias"):
                    errors.append("lineage edge to source_column has inconsistent via table identity")
                    return


def _source_key_actual(
    src: dict[str, Any], tables: dict[int, list[str]], mapper: RefMapper, expected_table: str,
    expected_ref: str, expected_col: Any, expected_wildcard: bool, role: str,
) -> list[str]:
    errs: list[str] = []
    if not isinstance(src, dict):
        return ["source entry not an object"]
    if src.get("kind") != "extern_table":
        errs.append(f"source kind {src.get('kind')!r}")
    if src.get("role") != role:
        errs.append(f"source role {src.get('role')!r} expected {role!r}")
    path = src.get("table_path")
    if not isinstance(path, list) or not path:
        errs.append("source table_path missing")
        return errs
    path_t = tuple(str(x) for x in path)
    if path_t[-1] != expected_table:
        errs.append(f"source table path {path_t} expected {expected_table}")
    tid, tref = src.get("table_id"), src.get("table_ref_id")
    if not isinstance(tid, int) or not isinstance(tref, int):
        errs.append("source table_id/ref missing")
    else:
        doc_path = tuple(tables.get(tid, []))
        if doc_path and doc_path[-1] != expected_table:
            errs.append(f"source table_id path {doc_path} expected {expected_table}")
    if expected_wildcard:
        if not src.get("is_wildcard", False):
            errs.append("source wildcard flag false")
        if src.get("column") is not None:
            errs.append("source wildcard column must be null")
        if not str(src.get("qualified_name", "")).endswith(".*"):
            errs.append("source wildcard qualified_name malformed")
    else:
        if src.get("is_wildcard", False):
            errs.append("source single marked wildcard")
        if src.get("column") != expected_col:
            errs.append(f"source column {src.get('column')!r} expected {expected_col!r}")
        qn = src.get("qualified_name")
        exp_qn = ".".join(path) + "." + str(expected_col)
        if qn != exp_qn:
            errs.append(f"source qualified_name {qn!r} expected {exp_qn!r}")
    if isinstance(tid, int) and isinstance(tref, int) and not expected_wildcard:
        b = mapper.bind(expected_table, expected_ref, path_t, tref)
        if b:
            errs.append(b)
    elif isinstance(tid, int) and isinstance(tref, int):
        b = mapper.bind(expected_table, expected_ref, path_t, tref)
        if b:
            errs.append(b)
    return errs


def verify_lineage(doc: dict[str, Any], case: dict[str, Any], mapper: RefMapper | None = None) -> tuple[list[str], int]:
    errors: list[str] = []
    checks = 0
    if not isinstance(doc, dict) or doc.get("kind") != "query_lineage":
        return ["lineage doc kind wrong"], 1
    st_list = doc.get("source_tables")
    tables: dict[int, list[str]] = {}
    if not isinstance(st_list, list):
        return ["lineage source_tables malformed"], 1
    for entry in st_list:
        if not isinstance(entry, dict):
            return ["lineage source_tables entry malformed"], 1
        tid = entry.get("table_id")
        path = entry.get("path")
        if not isinstance(tid, int) or not isinstance(path, list) or not path:
            return ["lineage source_tables entry malformed"], 1
        tables[tid] = [str(x) for x in path]
    cols = doc.get("columns")
    items = case.get("expected_items") or []
    checks += 1
    if not isinstance(cols, list) or len(cols) != len(items):
        return [f"lineage columns count expected={len(items)} actual={len(cols) if isinstance(cols, list) else None}"], checks
    if mapper is None:
        mapper = RefMapper()
    expected_direct_keys: dict[int, list[tuple[Any, ...]]] = {}
    for idx, (entry, item) in enumerate(zip(cols, items)):
        checks += 1
        if not isinstance(entry, dict):
            errors.append(f"lineage column {idx} malformed")
            continue
        if entry.get("index") != idx:
            errors.append(f"lineage column {idx} index={entry.get('index')}")
        if not isinstance(entry.get("cid"), int):
            errors.append(f"lineage column {idx} cid missing")
        is_wild = item.get("kind") == "wildcard"
        if bool(entry.get("is_wildcard")) != is_wild:
            errors.append(f"lineage column {idx} is_wildcard mismatch")
        if is_wild:
            if entry.get("name") is not None:
                errors.append(f"lineage wildcard column {idx} name must be null")
        else:
            if entry.get("name") != item.get("name"):
                errors.append(f"lineage column {idx} name {entry.get('name')!r} expected {item.get('name')!r}")
        if entry.get("is_incomplete") is not False:
            errors.append(f"lineage column {idx} marked incomplete")
        if entry.get("is_opaque") is not False:
            errors.append(f"lineage column {idx} marked opaque")
        if not isinstance(entry.get("transforms"), list) or not all(isinstance(t, str) for t in entry.get("transforms", [])):
            errors.append(f"lineage column {idx} transforms malformed")
        if "params" in entry and not isinstance(entry.get("params"), list):
            errors.append(f"lineage column {idx} params malformed")
        if "span" in entry:
            _validate_span(entry, f"lineage column {idx}", errors)
        origin = item.get("origin") or {}
        exp_origins = [tuple(o) for o in origin.get("origins", [])]
        sources = entry.get("sources")
        if not isinstance(sources, list):
            errors.append(f"lineage column {idx} sources malformed")
            continue
        if len(sources) != len(exp_origins):
            errors.append(f"lineage column {idx} source count expected={len(exp_origins)} actual={len(sources)}")
            continue
        if not exp_origins:
            if sources:
                errors.append(f"lineage column {idx} expected constant/no physical source but got {sources!r}")
            expected_direct_keys[idx] = []
            continue
        # deterministic ordered matching (same left-to-right order); permits permutations for duplicate names
        src_keys: list[tuple[Any, ...]] = []
        matched = False
        for perm in itertools.permutations(range(len(sources))):
            trial_mapper = RefMapper()
            trial_mapper.exp_to_act = dict(mapper.exp_to_act)
            trial_mapper.act_to_exp = dict(mapper.act_to_exp)
            trial_errs: list[str] = []
            keys: list[tuple[Any, ...]] = []
            for i, j in enumerate(perm):
                et, eref, ecol = exp_origins[i]
                src = sources[j]
                if is_wild:
                    if not (src.get("column") is None and src.get("is_wildcard") is True):
                        trial_errs.append("wildcard source shape")
                        break
                else:
                    if src.get("column") != ecol or src.get("is_wildcard") is not False:
                        trial_errs.append("source column mismatch")
                        break
                path = src.get("table_path")
                if not isinstance(path, list) or not path or path[-1] != et:
                    trial_errs.append("source path mismatch")
                    break
                trial_errs.extend(
                    _source_key_actual(src, tables, trial_mapper, et, eref, ecol, is_wild, "direct")
                )
                keys.append((et, eref, ecol))
            if not trial_errs:
                mapper = trial_mapper
                src_keys = keys
                matched = True
                break
        if not matched:
            # produce diagnostic from ordered attempt
            for i, src in enumerate(sources[: len(exp_origins)]):
                et, eref, ecol = exp_origins[i]
                errors.extend(
                    f"lineage column {idx}: {e}"
                    for e in _source_key_actual(src, tables, mapper, et, eref, ecol, is_wild, "direct")
                )
            if not errors:
                errors.append(f"lineage column {idx} sources do not match expected origins")
        expected_direct_keys[idx] = src_keys
    # predicate_sources: must be role=predicate and match model predicate origins exactly
    preds = doc.get("predicate_sources")
    exp_preds = case.get("predicate_origins") or []
    checks += 1
    if not isinstance(preds, list):
        errors.append("predicate_sources malformed")
    else:
        if len(preds) != len(exp_preds):
            errors.append(f"predicate source count expected={len(exp_preds)} actual={len(preds)}")
        else:
            used: set[int] = set()
            for pred in exp_preds:
                found = False
                for j, src in enumerate(preds):
                    if j in used:
                        continue
                    trial = RefMapper()
                    trial.exp_to_act = dict(mapper.exp_to_act)
                    trial.act_to_exp = dict(mapper.act_to_exp)
                    errs = _source_key_actual(
                        src, tables, trial, pred["table"], pred["ref"], pred["column"], False, "predicate"
                    )
                    if not errs:
                        used.add(j)
                        mapper = trial
                        found = True
                        break
                if not found:
                    errors.append(f"predicate source missing/mismatched for {pred}")
        for j, src in enumerate(preds):
            if isinstance(src, dict) and src.get("role") != "predicate":
                errors.append(f"predicate source {j} role must be predicate")
    if doc.get("has_opaque_predicate") not in (False, None):
        errors.append("has_opaque_predicate must be false")
    if doc.get("is_incomplete") is not False:
        errors.append("lineage is_incomplete must be false")
    if not isinstance(doc.get("predicate_params"), list):
        errors.append("predicate_params malformed")
    # source_tables: all model-referenced tables must appear and each entry must be a real extern_table
    st = doc.get("source_tables")
    checks += 1
    if not isinstance(st, list):
        errors.append("source_tables malformed")
    else:
        actual_names: list[str] = []
        for entry in st:
            if not isinstance(entry, dict):
                errors.append("source_tables entry malformed")
                continue
            if entry.get("kind") != "extern_table":
                errors.append(f"source_tables entry kind {entry.get('kind')!r}")
            path = entry.get("path")
            if not isinstance(path, list) or not path:
                errors.append("source_tables path malformed")
                continue
            actual_names.append(str(path[-1]))
        expected_tables = case.get("referenced_tables")
        if expected_tables is not None:
            if sorted(actual_names) != sorted(expected_tables):
                errors.append(f"source_tables mismatch expected={sorted(expected_tables)} actual={sorted(actual_names)}")
    _validate_nodes_edges(doc, [c for c in cols if isinstance(c, dict)], errors, detailed=False)
    return errors, checks


def _detailed_reachable_sources(
    node_by_id: dict[int, dict[str, Any]],
    edges: list[dict[str, Any]],
    start_id: int,
) -> list[dict[str, Any]]:
    adjacency: dict[int, list[int]] = {}
    for e in edges:
        if e.get("role") != "direct":
            continue
        src, dst = e.get("from_node"), e.get("to_node")
        if isinstance(src, int) and isinstance(dst, int):
            adjacency.setdefault(src, []).append(dst)
    seen = {start_id}
    stack = [start_id]
    while stack:
        cur = stack.pop()
        for nxt in adjacency.get(cur, []):
            if nxt not in seen and nxt in node_by_id:
                seen.add(nxt)
                stack.append(nxt)
    return [node_by_id[nid] for nid in seen if node_by_id[nid].get("kind") == "source_column"]


def _verify_detailed_graph(
    lin: dict[str, Any],
    case: dict[str, Any],
    mapper: RefMapper,
    errors: list[str],
) -> int:
    checks = 0
    items = case.get("expected_items") or []
    nodes = lin.get("nodes")
    edges = lin.get("edges")
    cols = lin.get("columns")
    if not isinstance(nodes, list) or not isinstance(edges, list) or not isinstance(cols, list):
        errors.append("detailed graph structures missing")
        return 1
    node_by_id = {n["id"]: n for n in nodes if isinstance(n, dict) and isinstance(n.get("id"), int)}
    out_nodes = {
        n["output_index"]: n for n in nodes
        if isinstance(n, dict) and n.get("kind") == "output_column" and isinstance(n.get("output_index"), int)
    }
    for idx, item in enumerate(items):
        checks += 1
        node = out_nodes.get(idx)
        col = cols[idx] if idx < len(cols) and isinstance(cols[idx], dict) else {}
        if node is None:
            errors.append(f"detailed output {idx} missing output node")
            continue
        if col.get("node_id") != node.get("id"):
            errors.append(f"detailed output {idx} node_id does not reference its output node")
            continue
        reach = _detailed_reachable_sources(node_by_id, edges, node["id"])
        origin = item.get("origin") or {}
        exp_origins = [tuple(o) for o in origin.get("origins", [])]
        matched_ids: set[int] = set()
        for et, eref, ecol in exp_origins:
            want = mapper.exp_to_act.get((et, eref)) if mapper is not None else None
            found = None
            for sn in reach:
                path = [str(x) for x in (sn.get("table_path") or [])]
                if not path or path[-1] != et:
                    continue
                if ecol is None:
                    if not (sn.get("is_wildcard") is True and sn.get("name") is None):
                        continue
                else:
                    if sn.get("is_wildcard") is not False or sn.get("name") != ecol:
                        continue
                if want is not None:
                    wpath, wref = want
                    if tuple(path) != wpath or sn.get("table_ref_id") != wref:
                        continue
                found = sn
                break
            if found is None:
                errors.append(
                    f"detailed output {idx} has no dependency path to source {et}.{ecol} ref={eref}"
                )
            else:
                matched_ids.add(found["id"])
        if not exp_origins and reach:
            errors.append(
                f"detailed output {idx} has no physical origin but graph reaches source nodes "
                f"{[sn.get('id') for sn in reach]}"
            )
        elif exp_origins:
            extra = [sn.get("id") for sn in reach if sn.get("id") not in matched_ids]
            if extra:
                errors.append(
                    f"detailed output {idx} reaches unexpected source nodes {extra}"
                )
    return checks


def verify_detailed(doc: dict[str, Any], case: dict[str, Any], mapper: RefMapper | None = None) -> tuple[list[str], int]:
    errors: list[str] = []
    checks = 0
    if not isinstance(doc, dict) or doc.get("kind") != "detailed_lineage":
        return ["detailed lineage doc kind wrong"], 1
    lin = doc.get("lineage")
    if not isinstance(lin, dict):
        return ["detailed lineage missing lineage payload"], 1
    if mapper is None:
        mapper = RefMapper()
    lerrs, lchecks = verify_lineage(lin, case, mapper)
    errors.extend(f"detailed lineage payload: {e}" for e in lerrs)
    checks += lchecks + 1
    if not isinstance(doc.get("file_sources"), list):
        errors.append("detailed file_sources malformed")
    deps = doc.get("execution_dependencies")
    if not isinstance(deps, list):
        errors.append("detailed execution_dependencies malformed")
    else:
        for dep in deps:
            if not isinstance(dep, dict):
                errors.append("execution dependency malformed")
                return errors, checks
            if dep.get("role") == "direct":
                errors.append("execution dependency must not masquerade as direct source")
    if doc.get("has_opaque_execution_dependency") not in (False, None):
        errors.append("has_opaque_execution_dependency must be false")
    # Verify real data-dependency edges from each output node to expected sources.
    checks += _verify_detailed_graph(lin, case, mapper, errors)
    return errors, checks


def verify_observation(case: dict[str, Any], obs: dict[str, Any]) -> dict[str, Any]:
    """Single verification entry point shared by real acceptance and fault injection."""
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
    expected = case.get("expected")
    compile_obs = obs.get("compile") or {}
    if isinstance(expected, dict) and "code" in expected:
        checks += 1
        breakdown["compile"] += 1
        rc = compile_obs.get("rc")
        code = _error_code_from_stderr(compile_obs.get("stderr", ""))
        if rc == 0:
            errors.append(f"compile expected error {expected['code']} but rc=0")
        elif code != expected["code"]:
            errors.append(f"compile error code {code!r} expected {expected['code']!r}")
        if case.get("verify_error_entries"):
            for key in ("resolve", "lineage", "detailed"):
                entry = obs.get(key)
                checks += 1
                breakdown["error_entries"] += 1
                erc = entry.get("rc") if isinstance(entry, dict) else None
                ecode = _error_code_from_stderr(entry.get("stderr", "")) if isinstance(entry, dict) else None
                if erc == 0 or ecode != expected["code"]:
                    errors.append(
                        f"{key} diagnostic mismatch rc={erc} code={ecode!r} expected={expected['code']!r}"
                    )
        return {"ok": not errors, "errors": errors, "checks": checks, "breakdown": breakdown}
    checks += 1
    breakdown["compile"] += 1
    if compile_obs.get("rc") != 0:
        errors.append(f"compile failed rc={compile_obs.get('rc')} stderr={compile_obs.get('stderr','')[:160]}")
    sql_obs = obs.get("sql_result")
    checks += 1
    breakdown["sqlite"] += 1
    if not isinstance(sql_obs, dict) or "cols" not in sql_obs:
        errors.append(f"sql execution missing/failed: {sql_obs!r}")
    else:
        ok, detail = compare_relation(sql_obs, expected)
        if not ok:
            errors.append(f"sql relation mismatch: {detail}")
    # resolve
    resolve_obs = obs.get("resolve")
    checks += 1
    breakdown["rq"] += 1
    mapper = RefMapper()
    if not isinstance(resolve_obs, dict) or resolve_obs.get("rc") != 0 or not isinstance(resolve_obs.get("doc"), dict):
        errors.append(f"resolve --json failed: {resolve_obs.get('rc') if isinstance(resolve_obs, dict) else None}")
    elif case.get("expected_items"):
        rerrs, rchecks = verify_rq(resolve_obs["doc"], case, mapper)
        errors.extend(f"rq: {e}" for e in rerrs)
        checks += rchecks
        breakdown["rq"] += rchecks
    # lineage
    lin_obs = obs.get("lineage")
    checks += 1
    breakdown["lineage"] += 1
    if not isinstance(lin_obs, dict) or lin_obs.get("rc") != 0 or not isinstance(lin_obs.get("doc"), dict):
        errors.append(f"lineage --json failed: {lin_obs.get('rc') if isinstance(lin_obs, dict) else None}")
    elif case.get("expected_items"):
        lerrs, lchecks = verify_lineage(lin_obs["doc"], case, mapper)
        errors.extend(f"lineage: {e}" for e in lerrs)
        checks += lchecks
        breakdown["lineage"] += lchecks
    # detailed
    det_obs = obs.get("detailed")
    checks += 1
    breakdown["detailed"] += 1
    if not isinstance(det_obs, dict) or det_obs.get("rc") != 0 or not isinstance(det_obs.get("doc"), dict):
        errors.append(f"lineage --detailed --json failed: {det_obs.get('rc') if isinstance(det_obs, dict) else None}")
    elif case.get("expected_items"):
        derrs, dchecks = verify_detailed(det_obs["doc"], case, mapper)
        errors.extend(f"detailed: {e}" for e in derrs)
        checks += dchecks
        breakdown["detailed"] += dchecks
    return {"ok": not errors, "errors": errors, "checks": checks, "breakdown": breakdown}



# ---------------------------------------------------------------------------
# Real acceptance runner for the multi-instance model
# ---------------------------------------------------------------------------

def case_from_spec(spec: dict[str, Any]) -> dict[str, Any]:
    r = spec["rendered"]
    return {
        "source": r.source,
        "expected": r.expected,
        "expected_items": r.expected_items,
        "predicate_origins": r.predicate_origins,
        "referenced_tables": r.referenced_tables,
        "schema_text": spec.get("schema_text") or M_SCHEMA_JSON,
        "family": spec["family"],
        "subclasses": spec["subclasses"],
        "operations": spec.get("operations", []),
        "operation_sequence": spec.get("operation_sequence", []),
        "schema_mode": spec.get("schema_mode", "closed"),
        "is_error": spec.get("is_error", False),
        "negative": spec.get("negative", False),
        "paired": spec.get("paired", False),
        "semantic_signature": spec.get("semantic_signature", ""),
        "instance_declarations": copy.deepcopy(getattr(r, "instance_declarations", []) or []),
        "predicate_expectations": copy.deepcopy(getattr(r, "predicate_expectations", []) or []),
    }


def run_real_model_acceptance(
    bin_path: str,
    specs: list[dict[str, Any]] | None = None,
    *,
    max_workers: int = 8,
    obs_cache: dict[str, dict[str, Any]] | None = None,
    fault_hook: Any = None,
) -> list[R5Result]:
    """Run every model case through real CLI + SQLite + RQ + lineage verification.

    ``fault_hook(case_id, observation)`` is an in-memory test hook used by the
    suite-level injection experiments; the normal path passes ``None``.
    """
    specs = generate_model_case_specs() if specs is None else specs
    S = "r5a2-multi-instance-model"
    ordered = list(specs)

    def run_one(indexed: tuple[int, dict[str, Any]]) -> R5Result:
        idx, spec = indexed
        case = case_from_spec(spec)
        cid = spec.get("case_id") or f"R5A2-MODEL-{idx + 1:03d}-{spec['family']}"
        notes: dict[str, Any] = {
            "family": spec["family"],
            "subclasses": spec["subclasses"],
            "source": case["source"],
            "schema_mode": spec.get("schema_mode", "closed"),
            "operation_sequence": spec.get("operation_sequence", []),
            "operations": spec.get("operations", []),
            "expected_kind": "error" if spec.get("is_error") else "relation",
            "is_error": bool(spec.get("is_error")),
            "negative": bool(spec.get("negative")),
            "paired": bool(spec.get("paired")),
            "semantic_signature": spec.get("semantic_signature", ""),
            "real_db": False,
        }
        try:
            cache_hit = obs_cache is not None and cid in obs_cache
            notes["cache_hit"] = bool(cache_hit)
            notes["used_real_cli"] = not cache_hit
            if cache_hit:
                obs = copy.deepcopy(obs_cache[cid])
            else:
                obs = collect_observation(bin_path, case["source"], case["schema_text"])
            if obs_cache is not None and cid not in obs_cache:
                obs_cache[cid] = copy.deepcopy(obs)
            if fault_hook is not None:
                obs = fault_hook(cid, obs)
                if obs is None:
                    obs = {}
            res = verify_observation(case, obs)
        except Exception as exc:
            return R5Result(cid, S, False, f"harness error {type(exc).__name__}: {exc}", "", None, None,
                            {**notes, "execution_status": "harness_error", "checks": 0})
        notes["checks"] = res.get("checks", 0)
        notes["breakdown"] = res.get("breakdown", {})
        notes["errors"] = res.get("errors", [])[:20]
        notes["error_count"] = len(res.get("errors", []))
        notes["obligations"] = res.get("obligations")
        notes["failure_category"] = res.get("failure_category")
        notes["error_categories"] = res.get("error_categories", [])
        if case["expected"] and isinstance(case["expected"], dict) and "rows" in case["expected"]:
            notes["expected_rows"] = case["expected"]["rows"]
            notes["expected_cols"] = case["expected"]["cols"]
        sql_obs = obs.get("sql_result") if isinstance(obs, dict) else None
        if isinstance(sql_obs, dict) and "cols" in sql_obs:
            notes["real_db"] = True
            notes["execution_status"] = "executed"
            notes["observed_cols"] = sql_obs.get("cols")
            notes["observed_rows"] = sql_obs.get("rows")
        elif notes["is_error"]:
            notes["execution_status"] = "expected_diagnostic"
        else:
            notes["execution_status"] = "sql_error"
        obs_compact = {
            "compile_rc": (obs.get("compile") or {}).get("rc") if isinstance(obs, dict) else None,
            "sql_result": sql_obs,
            "resolve_rc": (obs.get("resolve") or {}).get("rc") if isinstance(obs, dict) else None,
            "lineage_rc": (obs.get("lineage") or {}).get("rc") if isinstance(obs, dict) else None,
            "detailed_rc": (obs.get("detailed") or {}).get("rc") if isinstance(obs, dict) else None,
        }
        return R5Result(
            cid, S, bool(res.get("ok")), "; ".join(res.get("errors", [])[:6]),
            sql_text(obs), case["expected"], obs_compact, notes,
        )

    indexed = list(enumerate(ordered))
    if max_workers <= 1:
        return [run_one(item) for item in indexed]
    with ThreadPoolExecutor(max_workers=max_workers) as ex:
        return list(ex.map(run_one, indexed))


def sql_text(obs: dict[str, Any]) -> str:
    if not isinstance(obs, dict):
        return ""
    c = obs.get("compile") or {}
    return str(c.get("stdout", ""))[:1200]


# ---------------------------------------------------------------------------
# Round 5A Round 3 independent acceptance verifier bridge
# ---------------------------------------------------------------------------
# These definitions intentionally shadow the legacy mutable-mapper verifier
# above; all acceptance callers reach the frozen-mapping oracle in
# `semantic_acceptance_oracle.py`.  The legacy helpers remain only as dead
# reference code for historical comparison scripts.

def verify_lineage(doc: dict[str, Any], case: dict[str, Any], mapper: Any = None) -> tuple[list[str], int]:
    from semantic_acceptance_oracle import VerificationContext, verify_lineage as _verify_lineage
    ctx = mapper if isinstance(mapper, VerificationContext) else None
    return _verify_lineage(doc, case, ctx)


def verify_detailed(doc: dict[str, Any], case: dict[str, Any], mapper: Any = None) -> tuple[list[str], int]:
    from semantic_acceptance_oracle import VerificationContext, verify_detailed as _verify_detailed
    ctx = mapper if isinstance(mapper, VerificationContext) else None
    return _verify_detailed(doc, case, ctx)


def verify_observation(case: dict[str, Any], obs: dict[str, Any]) -> dict[str, Any]:
    from semantic_acceptance_oracle import verify_observation as _verify_observation
    return _verify_observation(case, obs)
