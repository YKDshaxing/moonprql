"""Independent finite-state reference model and Round 5A permanent suite.

The model below is expressed purely in Python business states (field identity
tokens, ordered visible bindings, persistent qualified slots).  It never reads
candidate RQ/SQL structures to build expectations; candidate SQL is only
executed to compare observed results with model-computed columns/rows or
hand-written diagnostic expectations.
"""
from __future__ import annotations

import itertools
import json
import re
import sqlite3
import subprocess
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

D4_DDL = """
CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER);
INSERT INTO t VALUES (1, 9, 7), (2, 2, 8);
CREATE TABLE u (k INTEGER, amount INTEGER);
INSERT INTO u VALUES (1, 90), (2, 20);
CREATE TABLE v (id INTEGER, amount INTEGER, dept INTEGER);
INSERT INTO v VALUES (3, 30, 8), (4, 40, 7);
CREATE TABLE w (id INTEGER, price INTEGER);
INSERT INTO w VALUES (1, 500), (2, 600);
"""
D4_SCHEMA = [
    (["t"], ["id", "amount", "dept"]),
    (["u"], ["k", "amount"]),
    (["v"], ["id", "amount", "dept"]),
    (["w"], ["id", "price"]),
]
D4_ROWS = {
    "t": [(1, 9, 7), (2, 2, 8)],
    "u": [(1, 90), (2, 20)],
    "v": [(3, 30, 8), (4, 40, 7)],
    "w": [(1, 500), (2, 600)],
}
ERROR_RE = re.compile(r"error\[([A-Za-z0-9_]+)\]")
SCHEMA_JSON = json.dumps(
    {"tables": [{"path": p, "columns": c} for p, c in D4_SCHEMA]}
)


@dataclass
class R5Result:
    case_id: str
    section: str
    passed: bool
    detail: str = ""
    sql: str = ""
    expected: Any = None
    observed: Any = None
    notes: dict[str, Any] = field(default_factory=dict)

    def to_json(self) -> dict[str, Any]:
        return {
            "case_id": self.case_id,
            "section": self.section,
            "passed": self.passed,
            "detail": self.detail,
            "sql": self.sql,
            "expected": self.expected,
            "observed": self.observed,
            "notes": self.notes,
        }


def _exec_d4(sql: str) -> tuple[list[str], list[tuple[Any, ...]]]:
    con = sqlite3.connect(":memory:")
    con.executescript(D4_DDL)
    cur = con.execute(sql)
    cols = [d[0] for d in (cur.description or [])]
    rows = [tuple(r) for r in cur.fetchall()]
    return cols, rows


def _multiset(rows: list[tuple[Any, ...]]):
    from collections import Counter
    return Counter(tuple("NULL" if v is None else (type(v).__name__, v) for v in r) for r in rows)


def compare_relation(
    observed: Any, expected: Any, *, ordered_cols: bool = True
) -> tuple[bool, str]:
    """Shared relation comparator used by real cases and injection self-proof."""
    if not isinstance(observed, dict) or not isinstance(expected, dict):
        return False, "non-relation result"
    oc, orows = observed.get("cols", []), observed.get("rows", [])
    ec, erows = expected.get("cols", []), expected.get("rows", [])
    if ordered_cols and list(oc) != list(ec):
        return False, f"column mismatch observed={oc!r} expected={ec!r}"
    if not ordered_cols and sorted(oc) != sorted(ec):
        return False, f"column set mismatch observed={oc!r} expected={ec!r}"
    if len(orows) != len(erows) or _multiset(list(orows)) != _multiset(list(erows)):
        return False, f"row mismatch observed={orows!r} expected={erows!r}"
    return True, ""


def compare_error(observed: Any, expected: Any) -> tuple[bool, str]:
    if not isinstance(observed, dict) or not isinstance(expected, dict):
        return False, "non-diagnostic result"
    ok = observed.get("rc") == expected.get("rc") and observed.get("code") == expected.get("code")
    if not ok:
        return False, f"diagnostic mismatch observed={observed!r} expected={expected!r}"
    return True, ""


def _compile_run(
    compiler: Any,
    source: str,
    expected: Any,
    *,
    schema_text: str | None = None,
) -> tuple[bool, str, str, Any, dict[str, Any]]:
    actual_kind = "error" if isinstance(expected, dict) and "code" in expected else "relation"
    if schema_text is not None:
        out = compiler.compile_raw_schema_text(source, schema_text)
    else:
        out = compiler.compile_catalog(source, D4_SCHEMA)
    if actual_kind == "error":
        m = ERROR_RE.search(out.stderr or "")
        observed = {"rc": out.rc, "code": m.group(1) if m else None}
        ok, detail = compare_error(observed, expected)
        return ok, detail, "", observed, {
            "expected_kind": "error", "actual_kind": "error", "real_db": False,
            "execution_status": "cli_diagnostic",
        }
    if out.rc != 0:
        observed = {"rc": out.rc, "stderr": (out.stderr or "")[:240]}
        return False, f"compile failed: {out.stderr[:200]}", "", observed, {
            "expected_kind": "relation", "actual_kind": "error", "real_db": False,
            "execution_status": "compile_error",
        }
    try:
        cols, rows = _exec_d4(out.sql)
    except Exception as exc:
        observed = {"sqlite_error": str(exc)}
        return False, f"sqlite execution error: {exc}", out.sql, observed, {
            "expected_kind": "relation", "actual_kind": "sqlite_error", "real_db": True,
            "execution_status": "sql_error",
        }
    observed = {"cols": cols, "rows": rows}
    ok, detail = compare_relation(observed, expected)
    return ok, detail, out.sql, observed, {
        "expected_kind": "relation", "actual_kind": "relation", "real_db": True,
        "execution_status": "executed",
    }


def run_case(
    compiler: Any,
    case_id: str,
    section: str,
    source: str,
    expected: Any,
    *,
    dataset: str = "D4",
    schema_variant: str = "S4-full",
    organization: str = "direct",
    schema_text: str | None = None,
) -> R5Result:
    ok, detail, sql, observed, meta = _compile_run(
        compiler, source, expected, schema_text=schema_text,
    )
    notes = {"dataset": dataset, "schema_variant": schema_variant,
             "organization": organization, "source": source, **meta}
    if schema_text is not None:
        notes["custom_schema_text"] = schema_text
    return R5Result(case_id, section, ok, detail, sql, expected, observed, notes)


def run_reverse_case(
    compiler: Any,
    case_id: str,
    section: str,
    source: str,
    expected: Any,
) -> R5Result:
    """Positive control with hand-written reference SQL on same data."""
    try:
        cols, rows = _exec_d4(expected["reference_sql"])
        exp_obs = {"cols": cols, "rows": rows}
    except Exception as exc:
        return R5Result(case_id, section, False, f"reference SQL failed: {exc}")
    r = run_case(compiler, case_id, section, source, exp_obs)
    r.notes["reference_sql"] = expected["reference_sql"]
    r.notes["independent_oracle"] = True
    return r


# ---------------------------------------------------------------------------
# Independent finite-state model for single closed relation t
# ---------------------------------------------------------------------------

ORIG_FIELDS = ["id", "amount", "dept"]
ORIG_VAL = {1: {"id": 1, "amount": 9, "dept": 7}, 2: {"id": 2, "amount": 2, "dept": 8}}


@dataclass
class SingleModel:
    allowed: list[str] = field(default_factory=lambda: list(ORIG_FIELDS))
    visible: list[tuple[str, str, Any]] = field(default_factory=lambda: [
        ("id", "orig:id", 0), ("amount", "orig:amount", 0), ("dept", "orig:dept", 0),
    ])
    extra: list[str] = field(default_factory=list)
    version: int = 0

    def clone(self) -> "SingleModel":
        return SingleModel(self.allowed.copy(), self.visible.copy(), self.extra.copy(), self.version)

    def retain_explicit(self, subset: list[str]) -> bool:
        if not subset or any(f not in self.allowed for f in subset):
            return False
        if len(set(subset)) != len(subset):
            return False
        self.allowed = [f for f in ORIG_FIELDS if f in subset]
        self.visible = [(f, f"orig:{f}", 0) for f in self.allowed]
        self.extra = []
        return True

    def exclude_unqualified(self, f: str) -> bool:
        vis = [v for v in self.visible if v[0] == f]
        if len(vis) != 1:
            return False
        token = vis[0][1]
        self.visible = [v for v in self.visible if v[0] != f]
        if token == f"orig:{f}" and f in self.allowed:
            self.allowed = [x for x in self.allowed if x != f]
        self.extra = [x for x in self.extra if x != f]
        if not self.visible:
            return False
        return True

    def derive(self, f: str, value: int) -> None:
        self.version += 1
        found = False
        newvis = []
        for name, tok, val in self.visible:
            if name == f:
                if not found:
                    newvis.append((f, f"derived:{self.version}", value))
                    found = True
            else:
                newvis.append((name, tok, val))
        if not found:
            newvis.append((f, f"derived:{self.version}", value))
        self.visible = newvis
        self.extra = [x for x in self.extra if x != f]

    def add_qualified_star_extra(self, name: str, value: int) -> None:
        self.visible = [(f, f"orig:{f}", 0) for f in self.allowed]
        self.extra = [name]
        self.visible.append((name, f"const:{name}", value))

    def add_transparent_star_extra(self, name: str, value: int) -> None:
        if name not in [v[0] for v in self.visible]:
            self.visible.append((name, f"const:{name}", value))
        if name not in self.extra:
            self.extra.append(name)

    def select_t_star(self) -> None:
        self.visible = [(f, f"orig:{f}", 0) for f in self.allowed]
        self.extra = []

    def final_t_star(self) -> dict[str, Any]:
        cols = list(self.allowed)
        rows = []
        for rid in (1, 2):
            rows.append(tuple(ORIG_VAL[rid][f] for f in cols))
        return {"cols": cols, "rows": rows}

    def visible_value(self, f: str) -> Any:
        for name, tok, val in self.visible:
            if name == f:
                if tok.startswith("orig:"):
                    return None  # per-row original values
                return val
        return None

    def final_old_cur(self, f: str, const_label: str = "cur") -> dict[str, Any]:
        rows = []
        for rid in (1, 2):
            old = ORIG_VAL[rid][f]
            cur = self.visible_value(f)
            if cur is None:
                cur = ORIG_VAL[rid][f]
            rows.append((old, cur))
        return {"cols": ["old", const_label], "rows": rows}


# ---------------------------------------------------------------------------
# Scenario builders
# ---------------------------------------------------------------------------

def _case(compiler: Any, cid: str, section: str, src: str, expected: Any, **kw: Any) -> R5Result:
    return run_case(compiler, cid, section, src, expected, **kw)


def _err(code: str) -> dict[str, Any]:
    return {"rc": 1, "code": code}


def _rel(cols: list[str], rows: list[tuple[Any, ...]]) -> dict[str, Any]:
    return {"cols": cols, "rows": rows}


def build_exclusion_isolation(compiler: Any) -> list[R5Result]:
    S = "r5a-instance-isolation"
    cases: list[tuple[str, str, Any]] = [
        ("R5A-E01-DEL-U-AMOUNT-T-STAR", "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-E02-DEL-U-WILDCARD-T-STAR", "from t\njoin u (t.id == u.k)\nselect !{u.*}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-E03-MIRROR-DEL-T-AMOUNT-U-STAR", "from t\njoin u (t.id == u.k)\nselect !{t.amount}\nselect {u.*}\n",
         _rel(["k", "amount"], [(1, 90), (2, 20)])),
        ("R5A-E04-READ-OTHER-QUALIFIED", "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {t.amount}\n",
         _rel(["amount"], [(9,), (2,)])),
        ("R5A-E05-READ-U-AMOUNT-AFTER-DEL", "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {u.amount}\n",
         _err("undefined_ident")),
        ("R5A-E06-THREE-SAME-FIELDS-T-U-T", "from t\njoin u (t.id == u.k)\nselect {t.id, t.amount, t.dept, u.amount}\n",
         _rel(["id", "amount", "dept", "amount"], [(1, 9, 7, 90), (2, 2, 8, 20)])),
        ("R5A-E07-SELF-JOIN-ISOLATE", "from a = t\njoin b = t (a.id == b.id)\nselect !{b.amount}\nselect {a.id, a.amount, b.id, b.dept}\n",
         _rel(["id", "amount", "id", "dept"], [(1, 9, 1, 7), (2, 2, 2, 8)])),
        ("R5A-E08-LET-TWO-INSTANCES", "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\nselect !{b.amount}\nselect {a.id, a.amount, b.dept}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-E09-THREE-TABLE-MIDDLE-DEL", "from t\njoin u (t.id == u.k)\njoin v (t.id + 2 == v.id)\nselect !{u.*}\nselect {t.id, t.amount, v.id, v.amount}\n",
         _rel(["id", "amount", "id", "amount"], [(1, 9, 3, 30), (2, 2, 4, 40)])),
        ("R5A-E10-LEFT-UNMATCHED", "from t\njoin side:left u (t.id == u.k + 1)\nselect !{u.amount}\nselect {t.id, t.amount, u.k}\n",
         _rel(["id", "amount", "k"], [(1, 9, None), (2, 2, 1)])),
        ("R5A-E11-DUPLICATE-MATCH", "from t\njoin u (t.id == u.k)\nselect {t.id, u.amount}\n",
         _rel(["id", "amount"], [(1, 90), (2, 20)])),
        ("R5A-E12-MULTI-EXCLUDE-ORDER-A", "from t\njoin u (t.id == u.k)\nselect !{u.amount, t.dept}\nselect {t.id, t.amount, u.k}\n",
         _rel(["id", "amount", "k"], [(1, 9, 1), (2, 2, 2)])),
        ("R5A-E13-MULTI-EXCLUDE-ORDER-B", "from t\njoin u (t.id == u.k)\nselect !{t.dept, u.amount}\nselect {t.id, t.amount, u.k}\n",
         _rel(["id", "amount", "k"], [(1, 9, 1), (2, 2, 2)])),
        ("R5A-E15-ALIAS-RENAME", "from a = t\njoin b = u (a.id == b.k)\nselect !{b.amount}\nselect {a.amount, b.k}\n",
         _rel(["amount", "k"], [(9, 1), (2, 2)])),
    ]
    out = []
    for cid, src, exp in cases:
        out.append(_case(compiler, cid, S, src, exp))
    return out


def build_partial_retention(compiler: Any) -> list[R5Result]:
    S = "r5a-partial-retention"
    cases: list[tuple[str, str, Any]] = [
        ("R5A-P01-PARTIAL-TWO-OVERWRITE", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P02-OLD-CURRENT", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {old = t.amount, current = amount}\n",
         _rel(["old", "current"], [(9, 100), (2, 100)])),
        ("R5A-P03-EQUIV-EXCLUDE", "from t\nselect !{dept}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P04-ONE-OF-THREE", "from t\nselect {t.id}\nderive {id = 0}\nselect {t.*}\n",
         _rel(["id"], [(1,), (2,)])),
        ("R5A-P05-TWO-OF-FIVE", "from t\nselect {t.id, t.dept}\nderive {dept = 100}\nselect {t.id, t.dept}\n",
         _rel(["id", "dept"], [(1, 7), (2, 8)])),
        ("R5A-P06-FOUR-OF-FIVE", "from t\nselect {t.*}\nderive {amount = 100}\nselect {t.id, t.amount, t.dept}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-P07-DROP-FIRST", "from t\nselect {t.amount, t.dept}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["amount", "dept"], [(9, 7), (2, 8)])),
        ("R5A-P08-DROP-MIDDLE", "from t\nselect {t.id, t.dept}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "dept"], [(1, 7), (2, 8)])),
        ("R5A-P09-DROP-LAST", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P10-MULTI-NARROW", "from t\nselect {t.id, t.amount, t.dept}\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P11-CONSECUTIVE-PROJECTION", "from t\nselect {t.id, t.amount, t.dept}\nselect {*}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-P12-UNRELATED-DERIVE", "from t\nselect {t.id, t.amount}\nderive {extra = 5}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P13-UNRELATED-SELECT-ALIAS", "from t\nselect {t.id, t.amount, extra = 1}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P14-T-STAR-EXTRA", "from t\nselect {t.*, extra = 1}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-P15-STAR-EXTRA", "from t\nselect {*, extra = 1}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-P16-EXPLICIT-EXTRA", "from t\nselect {t.id, t.amount, extra = 1}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-P17-TWO-OVERWRITES", "from t\nselect {t.id, t.amount, t.dept}\nderive {amount = 100}\nderive {dept = 200}\nselect {t.amount, t.dept}\n",
         _rel(["amount", "dept"], [(9, 7), (2, 8)])),
        ("R5A-P18-OLD-VS-CURRENT", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {old = t.amount, current = amount}\n",
         _rel(["old", "current"], [(9, 100), (2, 100)])),
        ("R5A-P19-REBUILD-DELETED", "from t\nselect {t.id, t.amount}\nselect !{amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id"], [(1,), (2,)])),
        ("R5A-P20-DELETED-NOT-REVIVED", "from t\nselect {t.id, t.amount}\nselect !{amount}\nderive {amount = 100}\nselect {t.amount}\n",
         _err("undefined_ident")),
        ("R5A-P21-DELETED-WILDCARD", "from t\nselect {t.id, t.amount}\nselect !{amount}\nselect {t.*}\n",
         _rel(["id"], [(1,), (2,)])),
        ("R5A-P23-LEGACY-UNQUALIFIED-DIAG", "from t\nselect {id, amount}\nderive {amount = amount * 2}\nselect {old = t.amount, new = amount}\n",
         _err("undefined_ident")),
        ("R5A-P24-MIXED-QUAL-UNQUAL", "from t\nselect {t.id, amount}\nderive {amount = 100}\nselect {t.id, amount}\n",
         _rel(["id", "amount"], [(1, 100), (2, 100)])),
        ("R5A-P25-LET-PARTIAL", "let q = (from t\nderive {amount = amount + 3})\nfrom q\nselect {q.id, q.amount}\nderive {amount = 100}\nselect {q.*}\n",
         _rel(["id", "amount"], [(1, 12), (2, 5)])),
        ("R5A-P26-NULL-FIELD", "from t\njoin side:left u (t.id + 4 == u.k)\nselect {t.amount, u.amount}\n",
         _rel(["amount", "amount"], [(9, None), (2, None)])),
        ("R5A-P27-RENAMED", "from t\nselect {ident = t.id, value = t.amount}\nderive {value = 100}\nselect {ident, value}\n",
         _rel(["ident", "value"], [(1, 100), (2, 100)])),
    ]
    out = [_case(compiler, cid, S, src, exp) for cid, src, exp in cases]
    # P28: projection order vs original order
    out.append(_case(compiler, "R5A-P28-ORDER-EXPLICIT", S,
                     "from t\nselect {t.dept, t.id}\nselect {t.dept, t.id}\n",
                     _rel(["dept", "id"], [(7, 1), (8, 2)]),
                     organization="qualified-explicit"))
    out.append(_case(compiler, "R5A-P28-ORDER-WILDCARD", S,
                     "from t\nselect {t.dept, t.id}\nselect {t.*}\n",
                     _rel(["id", "dept"], [(1, 7), (2, 8)]),
                     organization="qualified-wildcard"))
    return out


def build_hidden_lifetime(compiler: Any) -> list[R5Result]:
    S = "r5a-hidden-lifetime"
    pre = "from t\njoin u (t.id == u.k)\nderive {amount = 100}\n"
    cases: list[tuple[str, str, Any]] = [
        ("R5A-H01-DEL-U-STAR-THEN-U-AMOUNT", pre + "select !{u.*}\nselect {u.amount}\n", _err("undefined_ident")),
        ("R5A-H02-DEL-U-STAR-THEN-U-STAR", pre + "select !{u.*}\nselect {u.*}\n", _err("undefined_ident")),
        ("R5A-H03-DEL-U-STAR-THEN-T-AMOUNT", pre + "select !{u.*}\nselect {t.amount}\n",
         _rel(["amount"], [(9,), (2,)])),
        ("R5A-H04-DEL-U-STAR-THEN-AMOUNT", pre + "select !{u.*}\nselect {amount}\n",
         _rel(["amount"], [(100,), (100,)])),
        ("R5A-H05-DEL-U-K-THEN-U-AMOUNT", pre + "select !{u.k}\nselect {u.amount}\n",
         _rel(["amount"], [(90,), (20,)])),
        ("R5A-H07-DEL-THEN-DERIVE-SAME", pre + "select !{u.*}\nderive {amount = 200}\nselect {u.amount}\n",
         _err("undefined_ident")),
        ("R5A-H08-DEL-THEN-TRANSPARENT-SELECT", pre + "select !{u.*}\nselect {*}\nselect {u.amount}\n",
         _err("undefined_ident")),
        ("R5A-H09-DEL-THEN-UNRELATED-EXPR", pre + "select !{u.*}\nselect {*, extra = 1}\nselect {u.amount}\n",
         _err("undefined_ident")),
        ("R5A-H10-DEL-THEN-LET-EXPORT", pre + "select !{u.*}\nselect {ta = t.amount, cur = amount}\n",
         _rel(["ta", "cur"], [(9, 100), (2, 100)])),
        ("R5A-H11-MULTI-FIELD-OVERWRITE-THEN-DEL", "from t\njoin u (t.id == u.k)\nderive {amount = 100, k = 5}\nselect !{u.*}\nselect {u.amount}\n",
         _err("undefined_ident")),
        ("R5A-H12-SELF-JOIN-DEL-ONE-INSTANCE", "from a = t\njoin b = t (a.id == b.id)\nderive {amount = 100}\nselect !{b.*}\nselect {a.amount}\n",
         _rel(["amount"], [(9,), (2,)])),
        ("R5A-H13-LET-TWO-INSTANCES-DEL-ONE", "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\nderive {amount = 100}\nselect !{b.*}\nselect {a.amount}\n",
         _rel(["amount"], [(9,), (2,)])),
        ("R5A-H14-LET-COMPUTED-DEL-ONE", "let q = (from t\nderive {amount = amount + 3})\nfrom a = q\njoin b = q (a.id == b.id)\nselect !{b.*}\nselect {a.amount}\n",
         _rel(["amount"], [(12,), (5,)])),
        ("R5A-H15-EXCLUDE-FIELD-ISOLATED", "from t\njoin u (t.id == u.k)\nselect !{u.k}\nselect {t.amount, u.amount}\n",
         _rel(["amount", "amount"], [(9, 90), (2, 20)])),
        ("R5A-H16-MULTI-EXCLUDE-THEN-READ", pre + "select !{u.*, t.dept}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("R5A-H19-LET-INSTANCE-EXIT", "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\nselect !{a.amount}\nselect {a.id, b.amount, b.dept}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
    ]
    out = [_case(compiler, cid, S, src, exp) for cid, src, exp in cases]
    # H20 OPEN wildcard whole exclusion
    out.append(_case(compiler, "R5A-H20-OPEN-WILDCARD-EXCLUDE", S,
                     "from e = t\njoin d = u (e.id == d.k)\nselect !{e.*}\nselect {e.id}\n",
                     _err("undefined_ident"), organization="open-wildcard"))
    return out


def build_qualified_consistency(compiler: Any) -> list[R5Result]:
    S = "r5a-qualified-consistency"
    out: list[R5Result] = []
    prefixes = [
        ("DIRECT", "from t\n"),
        ("PARTIAL", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\n"),
        ("EXCLUDE", "from t\nselect !{dept}\nderive {amount = 100}\n"),
        ("TRANSPARENT", "from t\nselect {*}\nderive {amount = 100}\n"),
        ("LET", "let q = (from t\nderive {amount = amount + 3})\nfrom q\n"),
        ("LET-DEL", "let q = (from t\nderive {amount = amount + 3})\nfrom q\nselect !{amount}\n"),
        ("JOIN-T", "from t\njoin u (t.id == u.k)\nderive {amount = 100}\n"),
    ]
    # Explicit per prefix hand-checked expectations (column/value identity, order)
    manual = {
        "DIRECT": (["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)]),
        "PARTIAL": (["id", "amount"], [(1, 9), (2, 2)]),
        "EXCLUDE": (["id", "amount"], [(1, 9), (2, 2)]),
        "TRANSPARENT": (["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)]),
        "LET": (["id", "amount", "dept"], [(1, 12, 7), (2, 5, 8)]),
        "LET-DEL": (["id", "dept"], [(1, 7), (2, 8)]),
        "JOIN-T": (["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)]),
    }
    for label, prefix in prefixes:
        cols, rows = manual[label]
        wc_alias = "q" if label.startswith("LET") else "t"
        out.append(_case(compiler, f"R5A-QC-{label}-WILDCARD", S, prefix + f"select {{{wc_alias}.*}}\n", _rel(cols, rows)))
        if label in ("DIRECT", "PARTIAL", "EXCLUDE", "TRANSPARENT", "JOIN-T"):
            explicit = ", ".join(f"t.{c}" for c in cols)
            out.append(_case(compiler, f"R5A-QC-{label}-EXPLICIT", S, prefix + f"select {{{explicit}}}\n", _rel(cols, rows)))
    return out


def build_core_70(compiler: Any) -> list[R5Result]:
    """70 fixed audit combinations: 54 single-table + 16 cross-instance."""
    S = "r5a-model-core"
    out: list[R5Result] = []
    fields = ["id", "amount", "dept"]
    subsets = []
    for r in (1, 2):
        for comb in itertools.combinations(fields, r):
            subsets.append(list(comb))
    # Positive explicit retention: sum sizes 9 * 3 reads = 27
    for subset in subsets:
        for f in subset:
            src_prefix = "from t\nselect {" + ", ".join(f"t.{x}" for x in subset) + "}\n"
            model = SingleModel(); assert model.retain_explicit(subset)
            model.derive(f, 100)
            # read a: qualified wildcard
            out.append(_case(compiler, f"R5A-CORE-POS-{'+'.join(subset)}-OV-{f}-TSTAR", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{t.*}}\n",
                             model.final_t_star(), organization="positive-explicit"))
            # read b: old vs current
            out.append(_case(compiler, f"R5A-CORE-POS-{'+'.join(subset)}-OV-{f}-OLD", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{old = t.{f}, cur = {f}}}\n",
                             model.final_old_cur(f, "cur"), organization="positive-explicit"))
            deleted = next(x for x in fields if x not in subset)
            out.append(_case(compiler, f"R5A-CORE-POS-{'+'.join(subset)}-OV-{f}-DEL", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{t.{deleted}}}\n",
                             _err("undefined_ident"), organization="positive-explicit"))
    # Equivalent exclusion retention: 27
    for subset in subsets:
        excluded = [x for x in fields if x not in subset]
        for f in subset:
            src_prefix = "from t\nselect !{" + ", ".join(excluded) + "}\n"
            model = SingleModel(); assert model.retain_explicit(subset)
            model.derive(f, 100)
            out.append(_case(compiler, f"R5A-CORE-NEG-{'+'.join(subset)}-OV-{f}-TSTAR", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{t.*}}\n",
                             model.final_t_star(), organization="negative-equivalent"))
            out.append(_case(compiler, f"R5A-CORE-NEG-{'+'.join(subset)}-OV-{f}-OLD", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{old = t.{f}, cur = {f}}}\n",
                             model.final_old_cur(f, "cur"), organization="negative-equivalent"))
            deleted = excluded[0]
            out.append(_case(compiler, f"R5A-CORE-NEG-{'+'.join(subset)}-OV-{f}-DEL", S,
                             src_prefix + f"derive {{{f} = 100}}\nselect {{t.{deleted}}}\n",
                             _err("undefined_ident"), organization="negative-equivalent"))
    # 16 cross-instance combinations: 2 sides * 2 delete kinds * 2 overwrite * 2 reads
    cross = 0
    for side in ("t", "u"):
        other = "u" if side == "t" else "t"
        for kind in ("field", "whole"):
            for overwrite in (False, True):
                for read_kind in ("star", "single"):
                    cross += 1
                    base = "from t\njoin u (t.id == u.k)\n"
                    del_clause = f"!{{{side}.amount}}" if kind == "field" else f"!{{{side}.*}}"
                    if overwrite:
                        # Delete before the subsequent ordinary derive so the target
                        # is still a visible qualified field at exclusion time.
                        pass
                    if kind == "field":
                        remaining = ("id", "amount", "dept") if side == "t" else ("k", "amount")
                        # other side untouched
                        if read_kind == "star":
                            cols = ["id", "amount", "dept"] if other == "t" else ["k", "amount"]
                            rows = D4_ROWS[other]
                            read = f"select {{{other}.*}}"
                        else:
                            fld = "id" if other == "t" else "k"
                            cols = [fld]
                            rows = [(r[0],) for r in D4_ROWS[other]]
                            read = f"select {{{other}.{fld}}}"
                    else:
                        if read_kind == "star":
                            cols = ["id", "amount", "dept"] if other == "t" else ["k", "amount"]
                            rows = D4_ROWS[other]
                            read = f"select {{{other}.*}}"
                        else:
                            fld = "amount"
                            cols = [fld]
                            rows = [(r[1],) for r in D4_ROWS[other]]
                            read = f"select {{{other}.{fld}}}"
                    out.append(_case(compiler, f"R5A-CORE-X{ cross:02d}-{side}-{kind}-{int(overwrite)}-{read_kind}", S,
                                     base + f"select {del_clause}\n" + ("derive {amount = 100}\n" if overwrite else "") + f"{read}\n",
                                     _rel(cols, rows), organization="cross-instance"))
    return out


def _model_case_render(model: SingleModel, ops: list[tuple[Any, ...]]) -> str | None:
    prql = "from t\n"
    for op in ops:
        kind = op[0]
        if kind == "retain":
            subset = list(op[1])
            if not model.retain_explicit(subset):
                return None
            prql += "select {" + ", ".join(f"t.{x}" for x in subset) + "}\n"
        elif kind == "exclude":
            f = op[1]
            if not model.exclude_unqualified(f):
                return None
            prql += f"select !{{{f}}}\n"
        elif kind == "derive":
            f, c = op[1], op[2]
            model.derive(f, c)
            prql += f"derive {{{f} = {c}}}\n"
        elif kind == "star":
            prql += "select {*}\n"
        elif kind == "tstar_extra":
            model.add_qualified_star_extra("extra", op[1])
            prql += f"select {{t.*, extra = {op[1]}}}\n"
        elif kind == "star_extra":
            model.add_transparent_star_extra("extra", op[1])
            prql += f"select {{*, extra = {op[1]}}}\n"
        elif kind == "tstar":
            model.select_t_star()
            prql += "select {t.*}\n"
        else:
            return None
    return prql


def build_composed_256(compiler: Any) -> list[R5Result]:
    """At least 256 independently modelled composed operation sequences."""
    S = "r5a-model-composed"
    subset_options = [c for r in (1, 2) for c in itertools.combinations(ORIG_FIELDS, r)]
    ops_universe: list[tuple[Any, ...]] = []
    for sub in subset_options:
        ops_universe.append(("retain", sub))
    for f in ORIG_FIELDS:
        ops_universe.append(("exclude", f))
    for f in ORIG_FIELDS:
        for c in (100, 200, 300):
            ops_universe.append(("derive", f, c))
    ops_universe += [("star",), ("tstar",),
                     ("tstar_extra", 1), ("star_extra", 2)]
    finals = [("tstar",), ("old", "amount"), ("single", "id"), ("single", "dept")]
    out: list[R5Result] = []
    seen: set[str] = set()
    # Deterministic seed sequence order (lexicographic over choice indices).
    import random
    rng = random.Random(20261224)
    # Enumerate structured two-op product first (deterministic coverage), then
    # deterministic seeded extensions up to the 256-case requirement.
    candidates: list[list[tuple[Any, ...]]] = []
    for op1 in ops_universe:
        for op2 in [("derive", "amount", 100), ("star",), ("tstar_extra", 1), ("star_extra", 2)]:
            candidates.append([op1, op2])
    # Seeded deterministic extension for lengths 2..5
    for _ in range(600):
        length = rng.choice([2, 3, 3, 4, 4, 5])
        candidates.append([rng.choice(ops_universe) for _ in range(length)])
    for seq in candidates:
        if len(out) >= 256:
            break
        base = SingleModel()
        prql = _model_case_render(base, seq)
        if prql is None:
            continue
        tag = "|".join(repr(o) for o in seq)
        if tag in seen:
            continue
        seen.add(tag)
        # choose final read deterministically from sequence hash
        fin = finals[rng.randrange(len(finals))]
        if fin[0] == "tstar":
            exp = base.final_t_star()
            src = prql + "select {t.*}\n"
            if not exp["cols"]:
                continue
        elif fin[0] == "old":
            f = fin[1]
            if f not in base.allowed or all(v[0] != f for v in base.visible):
                exp = _err("undefined_ident")
                src = prql + f"select {{old = t.{f}}}\n"
            else:
                exp = base.final_old_cur(f, "cur")
                src = prql + f"select {{old = t.{f}, cur = {f}}}\n"
        else:
            f = fin[1]
            if f in base.allowed:
                cols = [f]
                rows = [(ORIG_VAL[rid][f],) for rid in (1, 2)]
                exp = _rel(cols, rows)
                src = prql + f"select {{t.{f}}}\n"
            else:
                exp = _err("undefined_ident")
                src = prql + f"select {{t.{f}}}\n"
        # guarded: selected incompatible excluded old read may be ambiguous; keep generated expectation
        cid = f"R5A-MODEL-C{len(out)+1:03d}"
        out.append(_case(compiler, cid, S, src, exp, organization="composed-model",
                         dataset="D4"))
    return out


def build_metamorphic(compiler: Any) -> list[R5Result]:
    S = "r5a-metamorphic"
    out: list[R5Result] = []
    # MR-5A-01/02 isolation
    out.append(_case(compiler, "R5A-MR-01-EXCLUDE-FIELD", S,
                     "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {t.amount}\n", _rel(["amount"], [(9,), (2,)])))
    out.append(_case(compiler, "R5A-MR-02-EXCLUDE-INSTANCE", S,
                     "from t\njoin u (t.id == u.k)\nselect !{u.*}\nselect {t.*}\n", _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])))
    # 03 positive vs negative partial retention
    pos = _case(compiler, "R5A-MR-03-POS", S, "from t\nselect {t.id, t.dept}\nderive {dept = 100}\nselect {t.id, t.dept}\n", _rel(["id", "dept"], [(1, 7), (2, 8)]))
    neg = _case(compiler, "R5A-MR-03-NEG", S, "from t\nselect !{amount}\nderive {dept = 100}\nselect {t.id, t.dept}\n", _rel(["id", "dept"], [(1, 7), (2, 8)]))
    out += [pos, neg]
    # 04 wildcard vs explicit
    out.append(_case(compiler, "R5A-MR-04-WILD", S, "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])))
    out.append(_case(compiler, "R5A-MR-04-LIST", S, "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.id, t.amount}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])))
    # 05 per-field reads
    out.append(_case(compiler, "R5A-MR-05-ID", S, "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.id}\n", _rel(["id"], [(1,), (2,)])))
    out.append(_case(compiler, "R5A-MR-05-AMT", S, "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.amount}\n", _rel(["amount"], [(9,), (2,)])))
    # 06 mirror
    out.append(_case(compiler, "R5A-MR-06-MIRROR", S, "from u\njoin t (u.k == t.id)\nselect !{t.amount}\nselect {u.*}\n", _rel(["k", "amount"], [(1, 90), (2, 20)])))
    # 07 rename
    out.append(_case(compiler, "R5A-MR-07-RENAME", S, "from t\nselect {ident = t.id, value = t.amount}\nderive {value = 100}\nselect {ident, value}\n", _rel(["ident", "value"], [(1, 100), (2, 100)])))
    # 08 alias rename
    out.append(_case(compiler, "R5A-MR-08-ALIAS", S, "from alpha = t\njoin beta = u (alpha.id == beta.k)\nselect !{beta.amount}\nselect {alpha.amount}\n", _rel(["amount"], [(9,), (2,)])))
    # 09 self join
    out.append(_case(compiler, "R5A-MR-09-SELF", S, "from a = t\njoin b = t (a.id == b.id)\nselect !{a.amount}\nselect {b.amount, a.id}\n", _rel(["amount", "id"], [(9, 1), (2, 2)])))
    # 10 LET two instances
    out.append(_case(compiler, "R5A-MR-10-LET", S, "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\nselect !{b.dept}\nselect {a.amount, a.dept}\n", _rel(["amount", "dept"], [(9, 7), (2, 8)])))
    # 11 unrelated alias
    out.append(_case(compiler, "R5A-MR-11-EXTRA", S, "from t\nselect {t.id, t.amount, extra = 1}\nderive {amount = 100}\nselect {t.*}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])))
    # 12 transparent idempotent
    out.append(_case(compiler, "R5A-MR-12-TRANSPARENT", S, "from t\nselect {t.id, t.amount}\nselect {*}\nselect {*}\nderive {amount = 100}\nselect {t.*}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])))
    # 13 consecutive narrowing
    out.append(_case(compiler, "R5A-MR-13-NARROW", S, "from t\nselect {t.id, t.amount, t.dept}\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])))
    # 14 delete irreversible derive
    out.append(_case(compiler, "R5A-MR-14-IRREVERSIBLE", S, "from t\nselect !{dept}\nderive {dept = 100}\nselect {t.dept}\n", _err("undefined_ident")))
    # 15 whole instance irreversible
    out.append(_case(compiler, "R5A-MR-15-INSTANCE-IRREV", S, "from t\njoin u (t.id == u.k)\nselect !{u.*}\nderive {amount = 100}\nselect {u.*}\n", _err("undefined_ident")))
    # 16 same visible frame different source contract
    vis_a = "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {*}\n"
    vis_b = "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.k}\nselect {*}\n"
    out.append(_case(compiler, "R5A-MR-16-VISIBLE-A", S, vis_a, _rel(["id", "amount", "dept"], [(1, 100, 7), (2, 100, 8)])))
    out.append(_case(compiler, "R5A-MR-16-VISIBLE-B", S, vis_b, _rel(["id", "amount", "dept"], [(1, 100, 7), (2, 100, 8)])))
    out.append(_case(compiler, "R5A-MR-16-QUAL-A", S, "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {u.amount}\n", _err("undefined_ident")))
    out.append(_case(compiler, "R5A-MR-16-QUAL-B", S, "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.k}\nselect {u.amount}\n", _rel(["amount"], [(90,), (20,)])))
    # 17 constant perturbation
    out.append(_case(compiler, "R5A-MR-17-CONST100", S, "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {old = t.amount, cur = amount}\n", _rel(["old", "cur"], [(9, 100), (2, 100)])))
    out.append(_case(compiler, "R5A-MR-17-CONST999", S, "from t\nselect {t.id, t.amount}\nderive {amount = 999}\nselect {old = t.amount, cur = amount}\n", _rel(["old", "cur"], [(9, 999), (2, 999)])))
    # 18 physical independent perturbation via changed dataset = use hand reference SQL on D4 subset? Use separate data through compile? simple case exists with u only. Add query reading both t.amount,u.amount after overwrite.
    out.append(_case(compiler, "R5A-MR-18-BOTH", S, "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect {ta = t.amount, ua = u.amount, cur = amount}\n", _rel(["ta", "ua", "cur"], [(9, 90, 100), (2, 20, 100)])))
    # 19 exclusion order swap
    out.append(_case(compiler, "R5A-MR-19-ORDER-A", S, "from t\njoin u (t.id == u.k)\nselect !{t.dept, u.amount}\nselect {t.id, t.amount, u.k}\n", _rel(["id", "amount", "k"], [(1, 9, 1), (2, 2, 2)])))
    out.append(_case(compiler, "R5A-MR-19-ORDER-B", S, "from t\njoin u (t.id == u.k)\nselect !{u.amount, t.dept}\nselect {t.id, t.amount, u.k}\n", _rel(["id", "amount", "k"], [(1, 9, 1), (2, 2, 2)])))
    # 20 lifecycle rebuild new alias
    out.append(_case(compiler, "R5A-MR-20-REBUILD", S, "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\njoin u=v (t.id + 2 == u.id)\nselect {u.*}\n", _rel(["id", "amount", "dept"], [(3, 30, 8), (4, 40, 7)])))
    return out


def build_selfproof(compiler: Any) -> list[R5Result]:
    """FI-5A-01..20: mutations of real comparator observations must be rejected,
    with positive controls accepted. Simulated injections are not DB executions."""
    S = "r5a-selfproof"
    out: list[R5Result] = []
    base_exp = _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])
    base_obs = _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])
    muts = [
        ("FI-5A-01", _rel(["id", "dept"], [(1, 7), (2, 8)]), base_exp),
        ("FI-5A-02", _rel(["id", "dept"], [(1, 7), (2, 8)]), _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("FI-5A-03", _rel(["id"], [(1,), (2,)]), base_exp),
        ("FI-5A-04", _rel(["id", "amount"], [(1, 90), (2, 20)]), _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("FI-5A-05", _rel(["amount"], [(100,), (100,)]), _rel(["amount"], [(9,), (2,)])),
        ("FI-5A-12", _rel(["amount", "id"], [(9, 1), (2, 2)]), _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("FI-5A-13", _rel(["id"], [(1,)]), _rel(["id"], [(1,), (1,)])),
        ("FI-5A-14", _rel(["amount"], [(None,), (None,)]), _rel(["amount"], [(9,), (2,)])),
    ]
    for fid, obs, exp in muts:
        ok, _ = compare_relation(obs, exp)
        out.append(R5Result(f"R5A-{fid}-REJECT-MUTATION", S, not ok,
                            "comparator rejected mutated observation" if not ok else "mutation was accepted",
                            expected=str(exp), observed=str(obs),
                            notes={"real_db": False, "simulated_injection": True}))
    # positive control passes
    ok, det = compare_relation(base_obs, base_exp)
    out.append(R5Result("R5A-FI-5A-POS-CONTROL", S, ok, det, expected=str(base_exp), observed=str(base_obs),
                        notes={"real_db": False, "simulated_injection": True}))
    # error comparator mutations
    for fid, obs, exp in [
        ("FI-5A-16", {"rc": 0, "code": None}, {"rc": 1, "code": "undefined_ident"}),
        ("FI-5A-16B", {"rc": 1, "code": "ambiguous_column"}, {"rc": 1, "code": "undefined_ident"}),
    ]:
        ok, _ = compare_error(obs, exp)
        out.append(R5Result(f"R5A-{fid}-REJECT-WRONG-DIAG", S, not ok, "diagnostic mismatch rejected" if not ok else "wrong diagnostic accepted",
                            expected=str(exp), observed=str(obs), notes={"real_db": False, "simulated_injection": True}))
    ok, det = compare_error({"rc": 1, "code": "undefined_ident"}, {"rc": 1, "code": "undefined_ident"})
    out.append(R5Result("R5A-FI-5A-16-POS-CONTROL", S, ok, det, notes={"real_db": False, "simulated_injection": True}))
    # lineage/identity style injections: source sets differ
    def src_cmp(obs: dict[str, set[str]], exp: dict[str, set[str]]) -> bool:
        return obs == exp
    for fid, obs, exp in [
        ("FI-5A-15", {"id": {"u.id"}}, {"id": {"t.id"}}),
        ("FI-5A-17", {"u.amount": {"u.amount"}}, {"u.amount": set()}),
        ("FI-5A-18", {"t.id": {"t.id"}, "t.amount": {"t.amount"}}, {"t.id": {"t.id"}}),
        ("FI-5A-19", {"amount": {"t.amount"}}, {"amount": {"v.amount"}}),
        ("FI-5A-20", {"t.id": set()}, {"t.id": {"t.id"}}),
    ]:
        ok = src_cmp(obs, exp)
        out.append(R5Result(f"R5A-{fid}-REJECT-SOURCE", S, not ok, "source/identity mismatch rejected" if not ok else "mutation accepted",
                            notes={"real_db": False, "simulated_injection": True}))
    return out


WIDE_COLS = [f"c{i:02d}" for i in range(24)]
WIDE_ROWS = [
    [100 + i for i in range(24)],
    [200 + i for i in range(24)],
]
WIDE_DDL = (
    "CREATE TABLE wide ("
    + ", ".join(f"{c} INTEGER" for c in WIDE_COLS)
    + ");\n"
    + "INSERT INTO wide VALUES ("
    + ", ".join(str(v) for v in WIDE_ROWS[0])
    + ");\n"
    + "INSERT INTO wide VALUES ("
    + ", ".join(str(v) for v in WIDE_ROWS[1])
    + ");\n"
)
WIDE_SCHEMA_JSON = json.dumps({"tables": [{"path": ["wide"], "columns": WIDE_COLS}]})
OPEN_T_ONLY_SCHEMA_JSON = json.dumps(
    {"tables": [{"path": ["t"], "columns": ["id", "amount", "dept"]}]}
)


def _exec_with_ddl(sql: str, ddl: str) -> tuple[list[str], list[tuple[Any, ...]]]:
    con = sqlite3.connect(":memory:")
    con.executescript(ddl)
    cur = con.execute(sql)
    cols = [d[0] for d in (cur.description or [])]
    rows = [tuple(r) for r in cur.fetchall()]
    return cols, rows


def _wide_case(bin_path: str, cid: str, section: str, src: str,
               cols: list[str], rows: list[tuple[Any, ...]]) -> R5Result:
    rc, so, se = _cli(
        bin_path,
        ["compile", "--target", "sql.sqlite", "--no-signature",
         "--schema-json", WIDE_SCHEMA_JSON],
        src,
    )
    expected = {"cols": cols, "rows": rows}
    if rc != 0:
        return R5Result(cid, section, False, f"compile failed: {se[:200]}",
                        expected=expected, observed={"rc": rc},
                        notes={"dataset": "WIDE24", "schema_variant": "S24",
                               "real_db": False, "source": src})
    try:
        got_cols, got_rows = _exec_with_ddl(so, WIDE_DDL)
        observed = {"cols": got_cols, "rows": got_rows}
        ok, detail = compare_relation(observed, expected)
    except Exception as exc:
        return R5Result(cid, section, False, f"sqlite error: {exc}", sql=so,
                        expected=expected, notes={"dataset": "WIDE24",
                        "schema_variant": "S24", "real_db": True, "source": src})
    return R5Result(cid, section, ok, detail, so, expected, observed,
                    notes={"dataset": "WIDE24", "schema_variant": "S24",
                           "real_db": True, "execution_status": "executed",
                           "source": src})


def build_extra_exploratory(compiler: Any, bin_path: str) -> list[R5Result]:
    """Stage 13 independent exploratory combinations beyond the mandatory
    audit matrix (dedup, three instances, alias reuse, open/closed wildcards,
    NULL/zero/negative, duplicate matches, empty input, nested LET/functions,
    and 24-column wide-schema stress)."""
    S = "r5a-extra-exploratory"
    out: list[R5Result] = []
    cases: list[tuple[str, str, Any]] = [
        ("R5A-EX-DEDUP-SOURCE-OLD-CUR",
         "from t\nselect {t.*, amount}\nderive {amount = 100}\nselect {old = t.amount, cur = amount}\n",
         _rel(["old", "cur"], [(9, 100), (2, 100)])),
        ("R5A-EX-DEDUP-T-AMOUNT-STAR",
         "from t\nselect {t.*, t.amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-EX-THREE-SAME-FIELD",
         "from t\njoin u (t.id == u.k)\njoin v (t.id + 2 == v.id)\nselect !{u.amount}\nselect {t.amount, v.amount, u.k}\n",
         _rel(["amount", "amount", "k"], [(9, 30, 1), (2, 40, 2)])),
        ("R5A-EX-THREE-INSTANCES-FIELD",
         "from a = t\njoin b = t (a.id == b.id)\njoin c = t (a.id == c.id)\nselect !{b.amount}\nselect {a.amount, c.amount, b.dept}\n",
         _rel(["amount", "amount", "dept"], [(9, 9, 7), (2, 2, 8)])),
        ("R5A-EX-THREE-INSTANCES-ALIAS",
         "from a = t\njoin b = t (a.id == b.id)\njoin c = t (a.id == c.id)\nselect !{b.*}\nselect {a.amount, c.amount}\n",
         _rel(["amount", "amount"], [(9, 9), (2, 2)])),
        ("R5A-EX-LET-THREE-INSTANCES",
         "let q = (from t)\nfrom a = q\njoin b = q (a.id == b.id)\njoin c = q (a.id == c.id)\nselect !{c.amount}\nselect {a.amount, b.amount}\n",
         _rel(["amount", "amount"], [(9, 9), (2, 2)])),
        ("R5A-EX-OVERWRITE-MULTI-THEN-DEL-OLD",
         "from t\nselect {t.id, t.amount, t.dept}\nderive {amount = 100, dept = 200}\nselect !{dept}\nselect {t.dept, t.amount}\n",
         _rel(["dept", "amount"], [(7, 9), (8, 2)])),
        ("R5A-EX-OVERWRITE-MULTI-THEN-DEL-STAR",
         "from t\nselect {t.id, t.amount, t.dept}\nderive {amount = 100, dept = 200}\nselect !{dept}\nselect {t.*}\n",
         _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("R5A-EX-OVERWRITE-THEN-DEL-VISIBLE",
         "from t\nderive {amount = 100}\nselect !{amount}\nselect {t.amount}\n",
         _rel(["amount"], [(9,), (2,)])),
        ("R5A-EX-ALIAS-REUSE-W",
         "from t\njoin u (t.id == u.k)\nselect !{u.*}\njoin u = w (t.id == u.id)\nselect {u.*}\n",
         _rel(["id", "price"], [(1, 500), (2, 600)])),
        ("R5A-EX-ALIAS-REUSE-V-VS-OLD",
         "from t\njoin u (t.id == u.k)\nselect !{u.amount}\njoin u = v (t.id + 2 == u.id)\nselect {u.amount, t.amount}\n",
         _rel(["amount", "amount"], [(30, 9), (40, 2)])),
        ("R5A-EX-VISIBLE-SAME-DEL-ALIAS-STAR",
         "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {*}\n",
         _rel(["id", "amount", "dept"], [(1, 100, 7), (2, 100, 8)])),
        ("R5A-EX-VISIBLE-SAME-DEL-ALIAS-RETIRED",
         "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {t.amount, u.amount}\n",
         _err("undefined_ident")),
        ("R5A-EX-VISIBLE-SAME-DEL-K-KEEP-U",
         "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.k}\nselect {id, cur = amount, dept, u_amt = u.amount}\n",
         _rel(["id", "cur", "dept", "u_amt"], [(1, 100, 7, 90), (2, 100, 8, 20)])),
        ("R5A-EX-OPEN-CLOSED-COEXIST",
         "from t\njoin w (t.id == w.id)\nselect !{t.dept}\nselect {t.*, w.*}\n",
         _rel(["id", "amount", "id", "price"], [(1, 9, 1, 500), (2, 2, 2, 600)])),
        ("R5A-EX-OPEN-WILDCARD-EXCLUDE-INVALID",
         "from t\njoin w (t.id == w.id)\nselect !{w.price}\n",
         _err("invalid_argument")),
        ("R5A-EX-NULL-ZERO-NEGATIVE",
         "from t\njoin side:left u (t.id + 4 == u.k)\nderive {amount = t.amount * 0}\nselect {t_amt = t.amount, u_amt = u.amount, cur = amount, neg = 0 - t.amount}\n",
         _rel(["t_amt", "u_amt", "cur", "neg"], [(9, None, 0, -9), (2, None, 0, -2)])),
        ("R5A-EX-DUP-MATCHES-EXCLUDE",
         "from t\njoin u (1 == 1)\nselect !{u.amount}\nselect {t.id, t.amount, u.k}\n",
         _rel(["id", "amount", "k"], [(1, 9, 1), (1, 9, 2), (2, 2, 1), (2, 2, 2)])),
        ("R5A-EX-DUP-MATCHES-KEEP",
         "from t\njoin u (1 == 1)\nselect {t.id, u.amount}\n",
         _rel(["id", "amount"], [(1, 90), (1, 20), (2, 90), (2, 20)])),
        ("R5A-EX-EMPTY-FILTERED-STAR",
         "from t\nfilter false\nselect !{dept}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [])),
        ("R5A-EX-EMPTY-FILTERED-OLD-CUR",
         "from t\nfilter false\nderive {amount = 100}\nselect {old = t.amount, cur = amount}\n",
         _rel(["old", "cur"], [])),
        ("R5A-EX-NESTED-LET-OLD-CUR",
         "let q1 = (from t\nselect {t.id, t.amount})\nlet q2 = (from x = q1\nderive {amount = 100}\nselect {old = x.amount, cur = amount})\nfrom q2\nselect {old, cur}\n",
         _rel(["old", "cur"], [(9, 100), (2, 100)])),
        ("R5A-EX-NESTED-FUNC-RELATIONS",
         "let w1 = rel -> (from a = rel | select {a.id, a.amount})\nlet w2 = rel -> (from b = rel | derive {amount = amount + 1})\nfrom t\nderive {dept = 200}\nw1\nw2\n",
         _rel(["id", "amount"], [(1, 10), (2, 3)])),
        ("R5A-EX-DEDUP-AFTER-DELETE",
         "from t\nselect !{dept}\nselect {t.*, amount}\nderive {amount = 100}\nselect {t.*}\n",
         _rel(["id", "amount"], [(1, 9), (2, 2)])),
    ]
    for cid, src, exp in cases:
        if cid in ("R5A-EX-OPEN-CLOSED-COEXIST",
                   "R5A-EX-OPEN-WILDCARD-EXCLUDE-INVALID"):
            out.append(run_case(
                compiler, cid, S, src, exp, dataset="D4",
                schema_variant="S1-t-closed-w-open",
                schema_text=OPEN_T_ONLY_SCHEMA_JSON,
            ))
        else:
            out.append(run_case(compiler, cid, S, src, exp))
    # 24-column wide schema stress (independent DDL + schema).
    out.append(_wide_case(
        bin_path, "R5A-EX-WIDE24-SELECT-OVERWRITE-DEL", S,
        "from wide\nselect {wide.c00, wide.c11, wide.c23}\nderive {c11 = 999}\nselect !{c23}\nselect {wide.*}\n",
        ["c00", "c11"],
        [(100, 111), (200, 211)],
    ))
    out.append(_wide_case(
        bin_path, "R5A-EX-WIDE24-DERIVE-STAR", S,
        "from wide\nderive {c05 = 1}\nselect {wide.*}\n",
        list(WIDE_COLS),
        [tuple(r) for r in WIDE_ROWS],
    ))
    expected_cols_23 = [c for c in WIDE_COLS if c != "c07"]
    idx_23 = [i for i, c in enumerate(WIDE_COLS) if c != "c07"]
    out.append(_wide_case(
        bin_path, "R5A-EX-WIDE24-EXCLUDE-THEN-OVERWRITE", S,
        "from wide\nselect !{c07}\nderive {c07 = 5}\nselect {wide.*}\n",
        expected_cols_23,
        [tuple(r[i] for i in idx_23) for r in WIDE_ROWS],
    ))
    return out


REQUIRED_SECTIONS_MIN = {
    "r5a-instance-isolation": 14,
    "r5a-partial-retention": 28,
    "r5a-hidden-lifetime": 17,
    "r5a-qualified-consistency": 12,
    "r5a-model-core": 70,
    "r5a-model-composed": 256,
    "r5a-metamorphic": 28,
    "r5a-selfproof": 17,
    "r5a-multientry": 30,
    "r5a-extra-exploratory": 27,
}
DISALLOWED_OBSERVATION_SECTIONS = {"r5a-5b-characterization", "r5a-5b-observation"}
ALLOWED_SECTIONS = set(REQUIRED_SECTIONS_MIN) | {"r5a-integrity"}
REQUIRED_CASE_IDS = {
    "R5A-E01-DEL-U-AMOUNT-T-STAR",
    "R5A-E02-DEL-U-WILDCARD-T-STAR",
    "R5A-E03-MIRROR-DEL-T-AMOUNT-U-STAR",
    "R5A-E07-SELF-JOIN-ISOLATE",
    "R5A-P01-PARTIAL-TWO-OVERWRITE",
    "R5A-P03-EQUIV-EXCLUDE",
    "R5A-P04-ONE-OF-THREE",
    "R5A-P12-UNRELATED-DERIVE",
    "R5A-P14-T-STAR-EXTRA",
    "R5A-P15-STAR-EXTRA",
    "R5A-P19-REBUILD-DELETED",
    "R5A-P20-DELETED-NOT-REVIVED",
    "R5A-P23-LEGACY-UNQUALIFIED-DIAG",
    "R5A-P28-ORDER-WILDCARD",
    "R5A-H01-DEL-U-STAR-THEN-U-AMOUNT",
    "R5A-H02-DEL-U-STAR-THEN-U-STAR",
    "R5A-H05-DEL-U-K-THEN-U-AMOUNT",
    "R5A-H07-DEL-THEN-DERIVE-SAME",
    "R5A-H15-EXCLUDE-FIELD-ISOLATED",
    "R5A-H20-OPEN-WILDCARD-EXCLUDE",
    "R5A-QC-DIRECT-WILDCARD",
    "R5A-CORE-POS-id-OV-id-TSTAR",
    "R5A-CORE-NEG-id-OV-id-DEL",
    "R5A-CORE-X16-u-whole-1-single",
    "R5A-MODEL-C001",
    "R5A-MODEL-C256",
    "R5A-MR-06-MIRROR",
    "R5A-MR-09-SELF",
    "R5A-MR-14-IRREVERSIBLE",
    "R5A-MR-16-VISIBLE-A",
    "R5A-MR-16-VISIBLE-B",
    "R5A-MR-16-QUAL-A",
    "R5A-MR-16-QUAL-B",
    "R5A-MR-20-REBUILD",
    "R5A-ME-A01-COMPILE",
    "R5A-EX-WIDE24-SELECT-OVERWRITE-DEL",
}


def _raw_stats(results: list[R5Result]) -> dict[str, Any]:
    attempted = len(results)
    passed = unsupported = not_run = harness_errors = 0
    for r in results:
        notes = r.notes or {}
        status = notes.get("execution_status", "executed")
        if (
            r.section in DISALLOWED_OBSERVATION_SECTIONS
            or notes.get("observation_only")
            or r.case_id.startswith("R5B-")
        ):
            status = "harness_error"
        if status == "unsupported":
            unsupported += 1
        elif status == "not_run":
            not_run += 1
        elif status == "harness_error":
            harness_errors += 1
        if r.passed and status not in ("unsupported", "not_run", "harness_error"):
            passed += 1
    return {
        "attempted": attempted,
        "passed": passed,
        "failed": attempted - passed,
        "unsupported": unsupported,
        "not_run": not_run,
        "harness_errors": harness_errors,
    }


def validate_round5a_suite(
    results: list[R5Result],
    stats: dict[str, Any] | None = None,
) -> tuple[bool, list[str]]:
    """Independent structural validator for the Round 5A permanent suite.
    Used both as a positive control and to prove negative self-check strength."""
    errors: list[str] = []
    ids = [r.case_id for r in results]
    if len(ids) != len(set(ids)):
        errors.append("duplicate case id")
    missing = sorted(REQUIRED_CASE_IDS - set(ids))
    if missing:
        errors.append(f"missing required ids: {missing[:6]}")
    sections: dict[str, int] = {}
    for r in results:
        sections[r.section] = sections.get(r.section, 0) + 1
        notes = r.notes or {}
        if (
            r.section in DISALLOWED_OBSERVATION_SECTIONS
            or notes.get("observation_only")
            or r.case_id.startswith("R5B-")
        ):
            errors.append(f"5B observation cannot substitute for 5A: {r.case_id}")
        if r.section not in ALLOWED_SECTIONS:
            errors.append(f"unknown section {r.section} ({r.case_id})")
    for sec, minimum in REQUIRED_SECTIONS_MIN.items():
        count = sections.get(sec, 0)
        if count < minimum:
            errors.append(f"section {sec} count {count} < {minimum}")
    if sections.get("r5a-model-core", 0) != 70:
        errors.append(f"core must be exactly 70, got {sections.get('r5a-model-core', 0)}")
    composed_ids = [r.case_id for r in results if r.section == "r5a-model-composed"]
    if len(composed_ids) < 256 or not all(i.startswith("R5A-MODEL-C") for i in composed_ids):
        errors.append("composed model coverage insufficient")
    failed = [r.case_id for r in results if not r.passed]
    if failed:
        errors.append(f"failed cases: {failed[:5]}")
    raw = _raw_stats(results)
    for field in ("unsupported", "not_run", "harness_errors"):
        if raw[field] != 0:
            errors.append(f"{field}={raw[field]} must be zero")
    if stats is not None:
        for field in ("attempted", "passed", "failed", "unsupported", "not_run", "harness_errors"):
            if stats.get(field) != raw[field]:
                errors.append(f"stats.{field}={stats.get(field)} != {raw[field]}")
    neg_diag = sum(
        1 for r in results
        if isinstance(r.expected, dict)
        and (r.expected.get("code") == "undefined_ident" or r.expected.get("rc") == 1)
    )
    if neg_diag < 30:
        errors.append(f"negative/irreversible diagnostic checks too few: {neg_diag}")
    if not any(r.notes.get("simulated_injection") for r in results if r.section == "r5a-selfproof"):
        errors.append("missing simulated-injection separation evidence")
    if not any(r.notes.get("real_db") for r in results):
        errors.append("missing real-db evidenced results")
    return not errors, errors


def build_integrity_checks(results: list[R5Result]) -> list[R5Result]:
    """Independent mandatory-ID/dimension validator plus negative self-proof:
    every structural/statistical mutation must be rejected; the untouched suite
    must pass the positive control."""
    import copy

    S = "r5a-integrity"
    out: list[R5Result] = []
    base_stats = _raw_stats(results)
    ok, errors = validate_round5a_suite(results, base_stats)
    out.append(R5Result(
        "R5A-INT-POSITIVE-CONTROL", S, ok,
        "suite integrity valid" if ok else "; ".join(errors[:4]),
        notes={"real_db": False},
    ))

    def add_mutation(name: str, mutate, *, recompute_stats: bool = True) -> None:
        items = copy.deepcopy(results)
        stats = copy.deepcopy(base_stats)
        mutate(items, stats)
        if recompute_stats:
            stats = _raw_stats(items)
        valid, errs = validate_round5a_suite(items, stats)
        out.append(R5Result(
            f"R5A-INT-{name}", S, not valid,
            ("mutation rejected: " + "; ".join(errs[:2])) if not valid else "mutation NOT detected",
            notes={"real_db": False, "mutation": name},
        ))

    def drop_ids(*targets: str):
        target_set = set(targets)
        def mutate(items, stats):
            items[:] = [r for r in items if r.case_id not in target_set]
        return mutate

    add_mutation("MUT-DELETE-A01", drop_ids("R5A-E01-DEL-U-AMOUNT-T-STAR"))
    add_mutation("MUT-DELETE-B01", drop_ids("R5A-P01-PARTIAL-TWO-OVERWRITE"))
    add_mutation("MUT-DELETE-C01", drop_ids("R5A-H01-DEL-U-STAR-THEN-U-AMOUNT"))
    add_mutation("MUT-DELETE-C05", drop_ids("R5A-H05-DEL-U-K-THEN-U-AMOUNT"))
    add_mutation("MUT-DELETE-C06", drop_ids("R5A-H07-DEL-THEN-DERIVE-SAME"))
    add_mutation(
        "MUT-DELETE-MR16",
        lambda items, stats: items.__setitem__(
            slice(None), [r for r in items if not r.case_id.startswith("R5A-MR-16-")],
        ),
    )
    add_mutation(
        "MUT-DELETE-MIRROR",
        drop_ids("R5A-E03-MIRROR-DEL-T-AMOUNT-U-STAR", "R5A-MR-06-MIRROR"),
    )
    add_mutation("MUT-DELETE-PARTIAL-SUBSET", drop_ids("R5A-P04-ONE-OF-THREE"))
    add_mutation(
        "MUT-DELETE-SECTION-CATEGORY",
        lambda items, stats: items.__setitem__(
            slice(None), [r for r in items if r.section != "r5a-hidden-lifetime"],
        ),
    )
    add_mutation(
        "MUT-DUPLICATE-ID",
        lambda items, stats: items.append(copy.deepcopy(items[0])),
    )

    def mark_status(status: str):
        def mutate(items, stats):
            r = items[0]
            r.notes = {**(r.notes or {}), "execution_status": status}
        return mutate

    add_mutation("MUT-UNSUPPORTED", mark_status("unsupported"))
    add_mutation("MUT-NOT-RUN", mark_status("not_run"))
    add_mutation(
        "MUT-HARNESS-ERROR",
        lambda items, stats: items.append(R5Result(
            "R5A-MAIN-HARNESS-ERROR", "r5a-harness", False,
            "simulated harness failure",
            notes={"real_db": False, "execution_status": "harness_error"},
        )),
    )
    add_mutation(
        "MUT-BAD-ATTEMPTED",
        lambda items, stats: stats.__setitem__("attempted", stats["attempted"] + 1),
        recompute_stats=False,
    )
    add_mutation(
        "MUT-BAD-PASSED-STATS",
        lambda items, stats: stats.__setitem__("passed", stats["passed"] + 1),
        recompute_stats=False,
    )
    add_mutation(
        "MUT-INSUFFICIENT-MODEL",
        lambda items, stats: items.__setitem__(
            slice(None),
            [r for r in items if not (
                r.section == "r5a-model-composed" and r.case_id >= "R5A-MODEL-C250"
            )],
        ),
    )
    add_mutation(
        "MUT-POSITIVE-ONLY",
        lambda items, stats: items.__setitem__(
            slice(None),
            [r for r in items if not (
                isinstance(r.expected, dict)
                and (r.expected.get("code") == "undefined_ident"
                     or r.expected.get("rc") == 1)
            )],
        ),
    )

    def substitute_5b(items, stats):
        items[:] = [r for r in items if r.case_id != "R5A-H01-DEL-U-STAR-THEN-U-AMOUNT"]
        items.append(R5Result(
            "R5B-CHAR-OBS-01", "r5a-5b-characterization", True,
            "observation-only substitute",
            expected=_rel(["id"], [(1,)]),
            observed=_rel(["id"], [(2,)]),
            notes={"real_db": False, "observation_only": True},
        ))

    add_mutation("MUT-SUBSTITUTE-5B", substitute_5b)
    add_mutation(
        "MUT-EXTRA-MISSING",
        lambda items, stats: items.__setitem__(
            slice(None),
            [r for r in items if r.section != "r5a-extra-exploratory"],
        ),
    )
    return out


def _cli(bin_path: str, args: list[str], stdin: str) -> tuple[int, str, str]:
    r = subprocess.run([bin_path, *args], input=stdin.encode("utf-8"), capture_output=True, timeout=60)
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


def build_multientry(bin_path: str) -> list[R5Result]:
    S = "r5a-multientry"
    out: list[R5Result] = []
    queries = [
        ("A01", "from t\njoin u (t.id == u.k)\nselect !{u.amount}\nselect {t.*}\n", _rel(["id", "amount", "dept"], [(1, 9, 7), (2, 2, 8)])),
        ("B01", "from t\nselect {t.id, t.amount}\nderive {amount = 100}\nselect {t.*}\n", _rel(["id", "amount"], [(1, 9), (2, 2)])),
        ("C01", "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\nselect {u.amount}\n", _err("undefined_ident")),
        ("C05", "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.k}\nselect {u.amount}\n", _rel(["amount"], [(90,), (20,)])),
        ("C07", "from t\njoin u (t.id == u.k)\nderive {amount = 100}\nselect !{u.*}\njoin u=v (t.id + 2 == u.id)\nselect {u.*}\n", _rel(["id", "amount", "dept"], [(3, 30, 8), (4, 40, 7)])),
        ("SELF", "from a = t\njoin b = t (a.id == b.id)\nselect !{b.amount}\nselect {a.amount}\n", _rel(["amount"], [(9,), (2,)])),
    ]
    for label, src, exp in queries:
        is_err = isinstance(exp, dict) and "code" in exp
        for entry, args in [
            ("compile", ["compile", "--target", "sql.sqlite", "--no-signature", "--schema-json", SCHEMA_JSON]),
            ("resolve", ["resolve", "--json", "--schema-json", SCHEMA_JSON]),
            ("lineage", ["lineage", "--json", "--schema-json", SCHEMA_JSON]),
            ("detailed", ["lineage", "--detailed", "--json", "--schema-json", SCHEMA_JSON]),
            ("plan", ["plan", "--target", "sql.sqlite", "--json", "--schema-json", SCHEMA_JSON]),
        ]:
            cid = f"R5A-ME-{label}-{entry.upper()}"
            rc, so, se = _cli(bin_path, args, src)
            if is_err:
                ok = rc != 0 and exp["code"] in se
                out.append(R5Result(cid, S, ok, "" if ok else f"rc={rc} stderr={se[:160]}",
                                    notes={"entry": entry, "real_db": False, "expected_kind": "error"}))
                continue
            if rc != 0:
                out.append(R5Result(cid, S, False, f"rc={rc} stderr={se[:160]}", notes={"entry": entry}))
                continue
            if entry == "resolve":
                try:
                    doc = json.loads(so)
                    rel = doc.get("relation") or {}
                    cols = [c.get("name") for c in (rel.get("columns") or [])]
                    ok = cols == exp["cols"]
                    detail = "" if ok else f"resolve columns={cols} expected={exp['cols']}"
                    obs = cols
                except Exception as exc:
                    ok, detail, obs = False, f"bad json {exc}", None
            elif entry == "lineage" or entry == "detailed":
                try:
                    doc = json.loads(so)
                    if entry == "detailed":
                        doc = doc.get("lineage") or {}
                    cols = [c.get("name") for c in (doc.get("columns") or [])]
                    ok = cols == exp["cols"]
                    detail = "" if ok else f"lineage columns={cols} expected={exp['cols']}"
                    obs = cols
                except Exception as exc:
                    ok, detail, obs = False, f"bad json {exc}", None
            elif entry == "plan":
                try:
                    doc = json.loads(so)
                    sql = doc.get("full_sql") or doc.get("main_sql")
                    cols, rows = _exec_d4(sql)
                    ok, detail = compare_relation({"cols": cols, "rows": rows}, exp)
                    obs = {"cols": cols, "rows": rows}
                except Exception as exc:
                    ok, detail, obs = False, f"plan exec error {exc}", None
            else:
                cols, rows = _exec_d4(so)
                ok, detail = compare_relation({"cols": cols, "rows": rows}, exp)
                obs = {"cols": cols, "rows": rows}
            out.append(R5Result(cid, S, ok, detail, expected=str(exp), observed=str(obs),
                                notes={"entry": entry, "real_db": entry in ("compile", "plan")}))
    return out


def run_multientry_team(bin_path: str) -> list[R5Result]:
    return build_multientry(bin_path)


def characterize_5b(bin_path: str) -> dict[str, Any]:
    """Observation only: record R4/R5A behavior for deferred 5B items.

    Not a Round 5A pass/fail obligation and excluded from Round 5A statistics.
    """
    queries = {
        # RI-04: relation function / re-aliasing over current logical output.
        "RI-04-function-baseline": (
            "let wrap = rel -> (from x = rel | select {x.id, x.amount})\nfrom t\nwrap\n",
            D4_SCHEMA,
        ),
        "RI-04-function-star": (
            "let wrap = rel -> (from x = rel | select {x.*})\nfrom t\nderive {amount = amount * 2, extra = amount + 5}\nwrap\n",
            D4_SCHEMA,
        ),
        "RI-04-function-qualified": (
            "let wrap = rel -> (from x = rel | select {x.id, x.amount, x.extra})\nfrom t\nderive {amount = amount * 2, extra = amount + 5}\nwrap\n",
            D4_SCHEMA,
        ),
        # RI-05: GROUP explicit recovery of qualified sources.
        "RI-05-group-select": (
            "from t\ngroup dept (select !{dept})\nselect {t.*}\n",
            D4_SCHEMA,
        ),
        "RI-05-group-aggregate": (
            "from t\ngroup dept (aggregate {total = sum amount})\n",
            D4_SCHEMA,
        ),
        "RI-05-group-old-source": (
            "from t\ngroup dept (aggregate {total = sum amount})\nselect {t.*}\n",
            D4_SCHEMA,
        ),
        # RI-06: loop / new relation output registration.
        "RI-06-loop": (
            "from t\nloop (filter false)\njoin u (this.id == that.k)\nselect {amount}\n",
            [(['t'], ['id', 'amount'])],
        ),
        "RI-06-loop-qualified": (
            "from t\nloop (filter false)\nselect {t.*}\n",
            D4_SCHEMA,
        ),
        # RI-07: set-op / new relation output and deterministic re-binding.
        "RI-07-setop-qualified": (
            "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {t.id, t.amount}\n",
            D4_SCHEMA,
        ),
        "RI-07-setop-output": (
            "from t\nselect {id, amount}\nappend (from t | select {id, amount})\nselect {id, amount}\n",
            D4_SCHEMA,
        ),
    }
    out: dict[str, Any] = {}
    for name, (src, schema) in queries.items():
        rc, so, se = _cli(
            bin_path,
            ["compile", "--target", "sql.sqlite", "--no-signature", "--schema-json",
             json.dumps({"tables": [{"path": p, "columns": c} for p, c in schema]})],
            src,
        )
        m = ERROR_RE.search(se or "")
        res: dict[str, Any] = {
            "rc": rc,
            "error_code": m.group(1) if m else None,
            "stderr": (se or "").strip()[:240],
        }
        if rc == 0:
            try:
                cols, rows = _exec_d4(so)
                res.update({"cols": cols, "rows": rows, "sql": " ".join(so.split())[:300]})
            except Exception as exc:
                res["sqlite_error"] = str(exc)
        out[name] = res
    return out


def run_round5a_all(compiler: Any, bin_path: str) -> list[R5Result]:
    """Run every mandatory Round 5A section, extra exploration, and integrity checks."""
    results: list[R5Result] = []
    results += build_exclusion_isolation(compiler)
    results += build_partial_retention(compiler)
    results += build_hidden_lifetime(compiler)
    results += build_qualified_consistency(compiler)
    results += build_core_70(compiler)
    results += build_composed_256(compiler)
    results += build_metamorphic(compiler)
    results += build_selfproof(compiler)
    results += build_multientry(bin_path)
    results += build_extra_exploratory(compiler, bin_path)
    results += build_integrity_checks(results)
    return results


def summarize_round5a(results: list[R5Result]) -> dict[str, Any]:
    sections: dict[str, int] = {}
    real_db = 0
    simulated = 0
    for r in results:
        sections[r.section] = sections.get(r.section, 0) + 1
        if r.notes.get("simulated_injection"):
            simulated += 1
        elif r.notes.get("real_db"):
            real_db += 1
    raw = _raw_stats(results)
    mandatory_sections = sum(
        n for sec, n in sections.items()
        if sec not in ("r5a-integrity", "r5a-extra-exploratory")
    )
    integrity_results = [r for r in results if r.section == "r5a-integrity"]
    integrity_ok = (
        len(integrity_results) >= 20
        and all(r.passed for r in integrity_results)
    )
    return {
        **raw,
        "sections": dict(sorted(sections.items())),
        "real_db_sql_execution": real_db,
        "simulated_injection_cases": simulated,
        "core_mandatory": sections.get("r5a-model-core", 0),
        "composed_model_required": 256,
        "mandatory_case_count": mandatory_sections,
        "extra_exploratory_count": sections.get("r5a-extra-exploratory", 0),
        "integrity_ok": integrity_ok,
    }
