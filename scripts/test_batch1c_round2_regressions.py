#!/usr/bin/env python3
"""Batch 1C Round 2 permanent regressions + metamorphic + fault injection.

Covers the B01 known-open-field propagation fix (LET / relation export
boundaries) and keeps the Batch 1D unknown-field boundary honest.  This module
is imported by ``test_sqlite_identifier_identity.py`` so the Round 2 partition
runs as part of the default acceptance.  It can also be run standalone.
"""

from __future__ import annotations

import argparse
import json
import sqlite3
import sys
import traceback
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts"))

import test_sqlite_identifier_identity as T  # noqa: E402

R2_DEFAULT_CLI = ROOT / "_build" / "cli-batch1c-r2" / "moonprql.exe"
ROUND1_CLI_DEFAULT = ROOT / "_build" / "cli-batch1c" / "moonprql.exe"
ROUND1_CLI_EXPECTED_SHA256 = (
    "7be80b9cdb2584a9f44c58bd7e770bb887b0ef610722cb373e94d4ef264e2236"
)
HISTORICAL_ROUND1_DEFAULT = ROOT / "_build" / "cli-batch1b-final" / "moonprql.exe"

R2_SETUP = (
    "CREATE TABLE t(id INTEGER, amount INTEGER, dept INTEGER);"
    "INSERT INTO t VALUES (1,9,7),(2,2,8),(3,13,9),(4,6,8);"
    "CREATE TABLE u(k INTEGER, amount INTEGER);"
    "INSERT INTO u VALUES (1,10),(2,20),(3,30),(4,40);"
)

R2_SCHEMA_FULL = {
    "tables": [
        {"path": ["t"], "columns": ["id", "amount", "dept"]},
        {"path": ["u"], "columns": ["k", "amount"]},
    ]
}

R2_EXPECTED_PAIR = [("amount", "AMOUNT")]

# Source fixtures (kept in one place so fixed/MT/FI assertions stay aligned).
SRC_C01 = "let q = (from t | filter amount > 0)\nfrom q\nderive {AMOUNT = id}"
SRC_C02 = "let q = (from t | sort amount)\nfrom q\nderive {AMOUNT = id}"
SRC_C03 = "let q = (from t | filter amount > 0 | select {*})\nfrom q\nderive {AMOUNT = id}"
SRC_C04 = "let q = (from t | filter amount > 0)\nfrom q\nselect {*, AMOUNT = id}"
SRC_C05 = "let a = (from t | filter amount > 0)\nlet b = (from a | sort id)\nfrom b\nderive {AMOUNT = id}"
SRC_C06 = (
    "let a = (from t | filter amount > 0)\n"
    "let b = (from a | sort id)\n"
    "let c = (from b | take 10)\n"
    "from c\nderive {AMOUNT = id}"
)
SRC_C07 = (
    "let q = (from t | filter amount > 0 | select {old_amount = amount, id, dept})\n"
    "from q\nderive {AMOUNT = id}"
)
SRC_C08_A = "let f = rel -> (rel | filter amount > 0)\nfrom t\nf\nderive {AMOUNT = id}"
SRC_C08_B = (
    "let f = rel -> (rel | select {*})\n"
    "from t\nfilter amount > 0\nf\nderive {AMOUNT = id}"
)
SRC_C09 = "let q = (from t | filter amount > 0 | select {id, dept})\nfrom q\nderive {AMOUNT = id}"
SRC_C10 = (
    "let q = (from t | filter amount > 0 | select {old_amount = amount, id, dept})\n"
    "from q\nselect {*}\nderive {AMOUNT = id}"
)
SRC_C11 = "let q = (from t | filter amount > 0)\nfrom q\nderive {safe = id}"
SRC_C13 = (
    "let a = (from t | filter amount > 0 | select {id})\n"
    "let b = (from t | filter amount > 0 | select {id})\n"
    "from a\njoin b (a.id == b.id)\nselect {a.id, AMOUNT = a.id}"
)
SRC_C14A = (
    "let q1 = (from t | filter amount > 0 | select {id, dept})\n"
    "let q2 = (from t | sort amount | take 10)\n"
    "from q1\njoin q2 (q1.id == q2.id)\nselect {q1.id, AMOUNT = q1.id}"
)
SRC_C14B = (
    "let q1 = (from t | filter amount > 0 | select {id, dept})\n"
    "let q2 = (from t | sort amount | take 10)\n"
    "from q1\njoin q2 (q1.id == q2.id)\nselect {*, AMOUNT = q1.id}"
)
SRC_C15 = (
    "let q = (from t | derive {ID = amount})\n"
    "from q\nselect {low = id, high = ID}"
)
SRC_C16 = "let q = (from t | filter amount > 0)\nfrom q\naggregate {total = sum amount}"

SRC_ALIAS_CONFLICT = (
    "let q = (from t | filter amount > 0)\n"
    "from x = q\nderive {AMOUNT = x.id}"
)
SRC_JOIN_CONFLICT = (
    "from t\nfilter amount > 0\njoin u (t.id == u.k)\n"
    "select {*, AMOUNT = t.id}"
)
SRC_LOOP_CONFLICT = (
    "from t\nfilter amount > 0\nloop (filter id < 0)\n"
    "select {*, AMOUNT = id}"
)
SRC_LOOP_SAFE = (
    "from t\nfilter amount > 0\nloop (filter id < 0)\n"
    "select {id, dept, AMOUNT = id}"
)
SRC_APPEND_CONFLICT = (
    "let a = (from t | filter amount > 0 | select {id, amount})\n"
    "let b = (from t | filter amount > 0 | select {id, amount})\n"
    "from a\nappend b\nselect {*, AMOUNT = id}"
)
SRC_APPEND_SAFE = (
    "let a = (from t | filter amount > 0 | select {id, amount})\n"
    "let b = (from t | filter amount > 0 | select {id, amount})\n"
    "from a\nappend b\nselect {id, AMOUNT = id}"
)

ROWS_OLD_RENAMED = [(9, 1, 7, 1), (2, 2, 8, 2), (13, 3, 9, 3), (6, 4, 8, 4)]
ROWS_REMOVED = [(1, 7, 1), (2, 8, 2), (3, 9, 3), (4, 8, 4)]
ROWS_SAFE = [(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)]
ROWS_ID_AMOUNT = [(1, 1), (2, 2), (3, 3), (4, 4)]
ROWS_LOW_HIGH = [(1, 9), (2, 2), (3, 13), (4, 6)]
ROWS_APPEND = [(1, 1), (2, 2), (3, 3), (4, 4), (1, 1), (2, 2), (3, 3), (4, 4)]


def fold_ascii(name: str) -> str:
    return "".join(chr(ord(ch) + 32) if "A" <= ch <= "Z" else ch for ch in name)


def folded_collision(names: list[str]) -> tuple[str, str] | None:
    seen: dict[str, str] = {}
    for name in names:
        key = fold_ascii(name)
        prev = seen.get(key)
        if prev is not None and prev != name:
            return (prev, name)
        if prev is None:
            seen[key] = name
    return None


def r2_execute_downstream(
    compiled_sql: str,
    method: str,
    downstream_sql: str,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
) -> dict[str, Any]:
    errors: list[str] = []
    con = sqlite3.connect(":memory:")
    con.executescript(R2_SETUP)
    columns: list[str] = []
    rows: list[list[Any]] = []
    try:
        if method == "VIEW":
            con.execute("CREATE VIEW r2_obj AS " + compiled_sql)
        elif method == "CTAS":
            con.execute("CREATE TABLE r2_obj AS " + compiled_sql)
        else:
            errors.append(f"unknown materialization method {method}")
        cur = con.execute(downstream_sql)
        columns = [d[0] for d in cur.description] if cur.description else []
        rows = [list(r) for r in cur.fetchall()]
        if columns != expected_columns:
            errors.append(
                f"downstream columns expected {expected_columns}, got {columns}"
            )
        if rows != [list(r) for r in expected_rows]:
            errors.append(
                f"downstream rows expected {[list(r) for r in expected_rows]}, got {rows}"
            )
    except Exception as exc:
        errors.append(f"{type(exc).__name__}: {exc}")
    finally:
        con.close()
    return {
        "ok": not errors,
        "errors": errors,
        "columns": columns,
        "rows": rows,
        "downstream_sql": downstream_sql,
    }


def r2_accept_materialized(
    cli: Path,
    name: str,
    source: str,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    schema: dict[str, Any] | None,
    downstream_sql: str,
    downstream_columns: list[str],
    downstream_rows: list[tuple[Any, ...]],
) -> dict[str, Any]:
    comp = T.compile_source(cli, source, schema=schema)
    exec_res = T.sqlite_exec_result_for(R2_SETUP, comp)
    ok, errors, observed = T.evaluate_success_result(
        comp, exec_res, expected_columns, expected_rows
    )
    mat_details: dict[str, Any] = {}
    down_details: dict[str, Any] = {}
    if comp.get("rc") == 0 and (comp.get("sql") or "").strip():
        for method in ("VIEW", "CTAS"):
            mat = T.assess_materialized_binding(
                R2_SETUP, comp["sql"], method, expected_columns, expected_rows
            )
            mat_details[method] = {
                "ok": mat["ok"],
                "errors": mat["errors"],
                "physical_columns": mat["details"].get("physical_columns"),
                "shadow_columns": mat["details"].get("shadow_columns"),
                "select_star_columns": mat["details"].get("select_star_columns"),
                "select_star_rows": mat["details"].get("select_star_rows"),
            }
            if not mat["ok"]:
                errors.extend([f"{method} materialization: {e}" for e in mat["errors"]])
            down = r2_execute_downstream(
                comp["sql"],
                method,
                downstream_sql,
                downstream_columns,
                downstream_rows,
            )
            down_details[method] = down
            if not down["ok"]:
                errors.extend([f"{method} downstream: {e}" for e in down["errors"]])
    else:
        errors.append("no executable SQL to materialize")
    extra = {
        "expected_columns": expected_columns,
        "expected_rows": [list(r) for r in expected_rows],
        "observed": observed,
        "materialization": mat_details,
        "downstream": down_details,
    }
    return T.make_check(name, "accept", source, schema, False, comp, not errors, errors, extra)


def r2_reject(
    cli: Path,
    name: str,
    source: str,
    schema: dict[str, Any] | None = None,
    pairs: list[tuple[str, str]] | None = None,
) -> dict[str, Any]:
    comp = T.compile_source(cli, source, schema=schema)
    ok, errors = T.validate_collision_diag(comp, pairs or R2_EXPECTED_PAIR)
    extra = {
        "expected_pairs": [list(p) for p in (pairs or R2_EXPECTED_PAIR)],
        "target": "sql.sqlite",
        "no_executable_sql": not bool((comp.get("sql") or "").strip()),
    }
    return T.make_check(name, "reject", source, schema, False, comp, ok, errors, extra)


def run_round2_fixed(cli: Path) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    def group(cid: str, title: str, checks: list[dict[str, Any]]) -> None:
        errs = []
        for c in checks:
            for e in c.get("errors", []):
                errs.append(f"{c['name']}: {e}")
        if not checks:
            errs.append("no checks executed")
        cases.append(
            {
                "id": cid,
                "title": title,
                "group": "round2_fixed",
                "ok": not errs,
                "errors": errs,
                "checks": checks,
            }
        )

    group("R2-C01", "LET+filter 已知 amount + derive AMOUNT", [
        r2_reject(cli, "R2-C01-reject", SRC_C01),
    ])
    group("R2-C02", "LET+sort 已知 amount + derive AMOUNT", [
        r2_reject(cli, "R2-C02-reject", SRC_C02),
    ])
    group("R2-C03", "LET+select{*} 透传已知 amount", [
        r2_reject(cli, "R2-C03-reject", SRC_C03),
    ])
    group("R2-C04", "LET+select{*, AMOUNT=id}", [
        r2_reject(cli, "R2-C04-reject", SRC_C04),
    ])
    group("R2-C05", "连续两层 LET 透传", [
        r2_reject(cli, "R2-C05-reject", SRC_C05),
    ])
    group("R2-C06", "连续三层 LET 透传", [
        r2_reject(cli, "R2-C06-reject", SRC_C06),
    ])
    group("R2-C07", "关系显式重命名后安全透传", [
        r2_accept_materialized(
            cli, "R2-C07-accept", SRC_C07,
            ["old_amount", "id", "dept", "AMOUNT"], ROWS_OLD_RENAMED, None,
            'SELECT SUM(old_amount) AS old_total, SUM("AMOUNT") AS alias_total FROM r2_obj',
            ["old_total", "alias_total"], [(30, 10)],
        ),
    ])
    group("R2-C08", "关系函数 wildcard 透传", [
        r2_reject(cli, "R2-C08-fn-filter", SRC_C08_A),
        r2_reject(cli, "R2-C08-fn-selectstar", SRC_C08_B),
    ])
    group("R2-C09", "已知 amount 被 select{id,dept} 删除后允许", [
        r2_accept_materialized(
            cli, "R2-C09-accept", SRC_C09,
            ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
            'SELECT SUM("AMOUNT") AS total FROM r2_obj',
            ["total"], [(10,)],
        ),
    ])
    group("R2-C10", "amount 显式安全重命名后 wildcard 透传", [
        r2_accept_materialized(
            cli, "R2-C10-accept", SRC_C10,
            ["old_amount", "id", "dept", "AMOUNT"], ROWS_OLD_RENAMED, None,
            'SELECT SUM(old_amount) AS old_total, SUM("AMOUNT") AS alias_total FROM r2_obj',
            ["old_total", "alias_total"], [(30, 10)],
        ),
    ])
    group("R2-C11", "安全业务别名 safe=id 不误报", [
        r2_accept_materialized(
            cli, "R2-C11-accept", SRC_C11,
            ["id", "amount", "dept", "safe"], ROWS_SAFE, None,
            "SELECT SUM(safe) AS safe_total, SUM(amount) AS amount_total FROM r2_obj",
            ["safe_total", "amount_total"], [(10, 30)],
        ),
    ])
    group("R2-C12", "完整 schema 同一冲突查询仍拒绝", [
        r2_reject(cli, "R2-C12-reject", SRC_C01, schema=R2_SCHEMA_FULL),
    ])
    group("R2-C13", "无关关系实例有 amount 但最终关系不含", [
        r2_accept_materialized(
            cli, "R2-C13-accept", SRC_C13,
            ["id", "AMOUNT"], ROWS_ID_AMOUNT, None,
            'SELECT SUM("AMOUNT") AS total FROM r2_obj',
            ["total"], [(10,)],
        ),
    ])
    group("R2-C14", "两实例各自独立已知字段与生命周期", [
        r2_accept_materialized(
            cli, "R2-C14-allow-q1-lifecycle", SRC_C14A,
            ["id", "AMOUNT"], ROWS_ID_AMOUNT, None,
            'SELECT SUM("AMOUNT") AS total FROM r2_obj',
            ["total"], [(10,)],
        ),
        r2_reject(cli, "R2-C14-reject-q2-visible", SRC_C14B),
    ])
    group("R2-C15", "仅内部冲突、最终安全投影消解", [
        r2_accept_materialized(
            cli, "R2-C15-accept", SRC_C15,
            ["low", "high"], ROWS_LOW_HIGH, None,
            "SELECT SUM(low) AS low_total, SUM(high) AS high_total FROM r2_obj",
            ["low_total", "high_total"], [(10, 30)],
        ),
    ])
    group("R2-C16", "最终聚合只保留 total", [
        r2_accept_materialized(
            cli, "R2-C16-accept", SRC_C16,
            ["total"], [(30,)], None,
            "SELECT total * 2 AS doubled FROM r2_obj",
            ["doubled"], [(60,)],
        ),
    ])
    # Supplementary reachable export paths from Round 2 section 4.3.
    group("R2-C17", "表别名/JOIN/LOOP/APPEND 导出路径补充", [
        r2_reject(cli, "R2-C17-alias-reject", SRC_ALIAS_CONFLICT),
        r2_reject(cli, "R2-C17-join-reject", SRC_JOIN_CONFLICT),
        r2_reject(cli, "R2-C17-loop-reject", SRC_LOOP_CONFLICT),
        r2_accept_materialized(
            cli, "R2-C17-loop-safe", SRC_LOOP_SAFE,
            ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
            'SELECT SUM("AMOUNT") AS total FROM r2_obj',
            ["total"], [(10,)],
        ),
        r2_reject(cli, "R2-C17-append-reject", SRC_APPEND_CONFLICT),
        r2_accept_materialized(
            cli, "R2-C17-append-safe", SRC_APPEND_SAFE,
            ["id", "AMOUNT"], ROWS_APPEND, None,
            'SELECT COUNT(*) AS n, SUM("AMOUNT") AS total FROM r2_obj',
            ["n", "total"], [(8, 20)],
        ),
    ])
    return cases


def run_round2_metamorphic(cli: Path) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    def record(
        cid: str,
        title: str,
        expected_change: bool,
        subchecks: list[dict[str, Any]],
        details: dict[str, Any] | None = None,
    ) -> None:
        errs: list[str] = []
        for c in subchecks:
            for e in c.get("errors", []):
                errs.append(f"{c.get('name')}: {e}")
        if not subchecks:
            errs.append("no subchecks executed")
        cases.append(
            {
                "id": cid,
                "title": title,
                "group": "round2_metamorphic",
                "expected_change": expected_change,
                "held": not errs,
                "ok": not errs,
                "errors": errs,
                "details": details or {},
                "checks": subchecks,
            }
        )

    # MT-R2-01 direct vs equivalent LET
    direct_bad = "from t\nfilter amount > 0\nderive {AMOUNT = id}"
    let_bad = SRC_C01
    direct_safe = "from t\nfilter amount > 0\nselect {id, dept}\nderive {AMOUNT = id}"
    let_safe = SRC_C09
    record(
        "MT-R2-01",
        "直接查询 vs 等价 LET（负向均拒、安全投影均执行）",
        False,
        [
            r2_reject(cli, "direct-conflict", direct_bad),
            r2_reject(cli, "let-conflict", let_bad),
            r2_accept_materialized(
                cli, "direct-safe", direct_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "let-safe", let_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-02 single-layer vs multi-layer LET
    multi_bad = (
        "let a = (from t | filter amount > 0)\n"
        "let b = (from a | sort id | take 10)\n"
        "from b\nderive {AMOUNT = id}"
    )
    multi_safe = (
        "let a = (from t | filter amount > 0)\n"
        "let b = (from a | select {id, dept})\n"
        "from b\nderive {AMOUNT = id}"
    )
    record(
        "MT-R2-02",
        "单层 vs 多层 LET 等价传播",
        False,
        [
            r2_reject(cli, "single-layer-conflict", SRC_C01),
            r2_reject(cli, "multi-layer-conflict", multi_bad),
            r2_accept_materialized(
                cli, "single-layer-safe", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "multi-layer-safe", multi_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-03 explicit wildcard vs natural passthrough
    explicit_safe = (
        "let a = (from t | filter amount > 0 | select {id, dept})\n"
        "let b = (from a | select {*})\n"
        "from b\nderive {AMOUNT = id}"
    )
    record(
        "MT-R2-03",
        "显式 select{*} wildcard vs 自然透传",
        False,
        [
            r2_reject(cli, "natural-passthrough-conflict", SRC_C01),
            r2_reject(cli, "explicit-wildcard-conflict", SRC_C03),
            r2_accept_materialized(
                cli, "natural-safe", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "explicit-star-safe", explicit_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-04 relation alias rename
    alias_bad = SRC_ALIAS_CONFLICT
    alias_safe = (
        "let q = (from t | filter amount > 0 | select {id, dept})\n"
        "from x = q\nderive {AMOUNT = x.id}"
    )
    record(
        "MT-R2-04",
        "修改关系别名（q -> x）",
        False,
        [
            r2_reject(cli, "alias-q-conflict", SRC_C01),
            r2_reject(cli, "alias-x-conflict", alias_bad),
            r2_accept_materialized(
                cli, "alias-q-safe", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "alias-x-safe", alias_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-05 filter-derived knowledge vs explicit source projection
    explicit_proj_bad = (
        "let q = (from t | select {id, amount, dept})\n"
        "from q\nderive {AMOUNT = id}"
    )
    explicit_proj_safe = (
        "from t\nselect {id, dept}\nderive {AMOUNT = id}"
    )
    record(
        "MT-R2-05",
        "filter 已知引用 vs 等价显式来源投影",
        False,
        [
            r2_reject(cli, "filter-known-conflict", SRC_C01),
            r2_reject(cli, "projected-source-conflict", explicit_proj_bad),
            r2_accept_materialized(
                cli, "filter-safe", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "projection-safe", explicit_proj_safe,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-06 safe alias replacement
    safe_alias_other = (
        "let q = (from t | filter amount > 0)\n"
        "from q\nderive {alias_id = id}"
    )
    record(
        "MT-R2-06",
        "安全别名替换（safe=id -> alias_id=id）",
        False,
        [
            r2_accept_materialized(
                cli, "safe-alias", SRC_C11,
                ["id", "amount", "dept", "safe"], ROWS_SAFE, None,
                "SELECT SUM(safe) AS total FROM r2_obj", ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "alias-id", safe_alias_other,
                ["id", "amount", "dept", "alias_id"], ROWS_SAFE, None,
                "SELECT SUM(alias_id) AS total FROM r2_obj", ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-07 add unrelated relation instance with amount known
    unrelated_join = (
        "let q1 = (from t | filter amount > 0 | select {id, dept})\n"
        "let q2 = (from t | sort amount | take 10)\n"
        "from q1\njoin q2 (q1.id == q2.id)\n"
        "select {q1.id, q1.dept, AMOUNT = q1.id}"
    )
    record(
        "MT-R2-07",
        "增加含 amount 的无关关系实例",
        False,
        [
            r2_accept_materialized(
                cli, "without-unrelated-instance", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
            r2_accept_materialized(
                cli, "with-unrelated-instance", unrelated_join,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
    )
    # MT-R2-08 delete conflicting field -> behavior flips reject to accept
    record(
        "MT-R2-08",
        "删除冲突字段后的行为转换（拒绝 -> 允许执行）",
        True,
        [
            r2_reject(cli, "before-delete-conflict", SRC_C01),
            r2_accept_materialized(
                cli, "after-delete-accept", SRC_C09,
                ["id", "dept", "AMOUNT"], ROWS_REMOVED, None,
                'SELECT SUM("AMOUNT") AS total FROM r2_obj', ["total"], [(10,)],
            ),
        ],
        details={
            "transition": "target_identifier_collision -> rc=0 with executable SQLite output SUM(AMOUNT)=10"
        },
    )
    # MT-R2-09 relation function vs direct
    fn_equivalent = (
        "let f = rel -> (rel | select {*})\n"
        "from t\nfilter amount > 0\nf\nderive {AMOUNT = id}"
    )
    record(
        "MT-R2-09",
        "关系函数参数 vs 直接关系引用",
        False,
        [
            r2_reject(cli, "direct-conflict", SRC_C01),
            r2_reject(cli, "function-conflict", fn_equivalent),
        ],
    )
    return cases


# ---------------------------------------------------------------------------
# Round 2 metamorphic/fault models on real RQ JSON + real CLI observations
# ---------------------------------------------------------------------------


def r2_materialize_observation(sql: str) -> dict[str, Any]:
    """Materialize candidate SQL as VIEW/CTAS and observe physical columns,
    shadow-suffixed columns, rows and SUM(AMOUNT)."""
    out: dict[str, Any] = {"ok": True, "methods": {}, "errors": []}
    for method in ("VIEW", "CTAS"):
        detail: dict[str, Any] = {"method": method}
        con = sqlite3.connect(":memory:")
        con.executescript(R2_SETUP)
        try:
            if method == "VIEW":
                con.execute("CREATE VIEW z AS " + sql)
            else:
                con.execute("CREATE TABLE z AS " + sql)
            detail["physical_columns"] = [r[1] for r in con.execute("PRAGMA table_info(z)")]
            detail["shadow_columns"] = [
                c for c in detail["physical_columns"]
                if ":" in c and c.rsplit(":", 1)[-1].isdigit()
            ]
            cur = con.execute("SELECT * FROM z")
            detail["select_star_columns"] = [d[0] for d in cur.description]
            detail["rows"] = [list(r) for r in cur.fetchall()]
            try:
                cur = con.execute('SELECT SUM("AMOUNT") AS alias_sum FROM z')
                detail["sum_amount_alias"] = cur.fetchone()[0]
            except Exception as exc:
                detail["sum_amount_alias"] = None
                detail["sum_error"] = str(exc)
            try:
                cur = con.execute('SELECT SUM(id) AS expected_sum FROM z')
                detail["sum_id_expected"] = cur.fetchone()[0]
            except Exception as exc:
                detail["sum_id_expected"] = None
                detail["sum_id_error"] = str(exc)
        except Exception as exc:
            detail["error"] = f"{type(exc).__name__}: {exc}"
            out["ok"] = False
            out["errors"].append(f"{method}: {exc}")
        finally:
            con.close()
        out["methods"][method] = detail
    return out


def r2_cli_witness(cli: Path, source: str, schema: dict[str, Any] | None = None) -> dict[str, Any]:
    comp = T.compile_source(cli, source, schema=schema)
    witness: dict[str, Any] = {
        "rc": comp.get("rc"),
        "sql": comp.get("sql", ""),
        "diag": comp.get("diag"),
        "stderr": comp.get("stderr", "")[:1200],
    }
    if comp.get("rc") == 0 and (comp.get("sql") or "").strip():
        exec_res = T.sqlite_exec_result_for(R2_SETUP, comp)
        witness["direct"] = exec_res
        witness["materialized"] = r2_materialize_observation(comp["sql"])
    return witness


def r2_resolve_query(cli: Path, source: str, schema: dict[str, Any] | None = None) -> dict[str, Any]:
    res = T.run_resolve(cli, source, schema=schema)
    data = res.get("data")
    if isinstance(data, dict) and "query" in data and isinstance(data["query"], dict):
        data = data["query"]
    return {"rc": res["rc"], "data": data, "cmd": res.get("cmd"), "stderr": res.get("stderr", "")}


def r2_origin_by_cid(q: dict[str, Any]) -> dict[int, dict[str, Any]]:
    out: dict[int, dict[str, Any]] = {}
    cols = q.get("columns") or []
    for i, meta in enumerate(cols):
        if not isinstance(meta, dict):
            continue
        cid = meta.get("id", i)
        out[int(cid)] = meta.get("origin") or {}
    return out


def r2_direct_instance_names(q: dict[str, Any], tid: int, tref_id: int) -> list[str]:
    names: list[str] = []
    for origin in r2_origin_by_cid(q).values():
        if (
            isinstance(origin, dict)
            and origin.get("kind") == "table_column"
            and origin.get("table_id") == tid
            and origin.get("table_ref_id") == tref_id
        ):
            name = origin.get("column")
            if isinstance(name, str) and name not in names:
                names.append(name)
    return names


def r2_all_table_column_names(q: dict[str, Any], tid: int | None = None) -> list[str]:
    names: list[str] = []
    for origin in r2_origin_by_cid(q).values():
        if not isinstance(origin, dict) or origin.get("kind") != "table_column":
            continue
        if tid is not None and origin.get("table_id") != tid:
            continue
        name = origin.get("column")
        if isinstance(name, str) and name not in names:
            names.append(name)
    return names


def r2_final_slot_cids(q: dict[str, Any]) -> list[int]:
    rel = q.get("relation") or {}
    trs = rel.get("transforms") or []
    if trs and isinstance(trs[-1], dict) and trs[-1].get("kind") == "select":
        return [int(x) for x in trs[-1].get("columns") or []]
    return []


def r2_final_explicit_names(q: dict[str, Any]) -> list[str]:
    names: list[str] = []
    for col in (q.get("relation") or {}).get("columns") or []:
        if isinstance(col, dict) and col.get("kind") == "single" and col.get("name"):
            names.append(col["name"])
    return names


def r2_model_direct_only_final_names(q: dict[str, Any]) -> list[str]:
    """Degenerate collector: only direct TableColumn metadata of the exact
    final wildcard instance (no LET/relation-export propagation)."""
    origins = r2_origin_by_cid(q)
    rel_cols = (q.get("relation") or {}).get("columns") or []
    cids = r2_final_slot_cids(q)
    names: list[str] = []
    for i, col in enumerate(rel_cols):
        if not isinstance(col, dict):
            continue
        kind = col.get("kind")
        if kind == "single" and col.get("name"):
            names.append(col["name"])
        elif kind == "wildcard" and i < len(cids):
            origin = origins.get(cids[i]) or {}
            if origin.get("kind") == "table_wildcard":
                for name in r2_direct_instance_names(
                    q, origin.get("table_id"), origin.get("table_ref_id")
                ):
                    if name not in names:
                        names.append(name)
    return names


def r2_model_global_same_source_names(q: dict[str, Any]) -> list[str]:
    """Degenerate collector: merges all instances of the same source table id
    regardless of table_ref_id and mixes them into final visible names."""
    names = r2_final_explicit_names(q)
    tables = q.get("tables") or []
    for t in tables:
        if not isinstance(t, dict):
            continue
        rel_kind = (t.get("relation") or {}).get("kind")
        if rel_kind != "extern_ref":
            continue
        for name in r2_all_table_column_names(q, t.get("id")):
            if name not in names:
                names.append(name)
    # Also model the wildcard final instance being polluted by same-source siblings.
    origins = r2_origin_by_cid(q)
    rel_cols = (q.get("relation") or {}).get("columns") or []
    cids = r2_final_slot_cids(q)
    for i, col in enumerate(rel_cols):
        if isinstance(col, dict) and col.get("kind") == "wildcard" and i < len(cids):
            origin = origins.get(cids[i]) or {}
            if origin.get("kind") == "table_wildcard":
                tid = origin.get("table_id")
                for name in r2_all_table_column_names(q, tid):
                    if name not in names:
                        names.append(name)
    return names


def r2_model_depth_limited_names(q: dict[str, Any], max_depth: int) -> list[str]:
    """Degenerate collector: follows TableWildcard through at most max_depth
    Pipeline table-declaration hops (fails across second/third LET layers)."""
    origins = r2_origin_by_cid(q)
    tables = {int(t.get("id")): t for t in (q.get("tables") or []) if isinstance(t, dict)}
    visiting: set[str] = set()

    def names_for_instance(tid: int, tref_id: int, depth: int) -> list[str]:
        key = f"inst:{tid}:{tref_id}:{depth}"
        out = list(r2_direct_instance_names(q, tid, tref_id))
        if depth <= 0 or key in visiting:
            return out
        visiting.add(key)
        decl = tables.get(tid) or {}
        rel = decl.get("relation") or {}
        if rel.get("kind") == "pipeline":
            trs = rel.get("transforms") or []
            rel_cols = rel.get("columns") or []
            if trs and isinstance(trs[-1], dict) and trs[-1].get("kind") == "select":
                cids = trs[-1].get("columns") or []
                if len(cids) == len(rel_cols):
                    for i, rc in enumerate(rel_cols):
                        if isinstance(rc, dict) and rc.get("kind") == "wildcard":
                            origin = origins.get(int(cids[i])) or {}
                            if origin.get("kind") == "table_wildcard":
                                for nm in names_for_instance(
                                    int(origin.get("table_id")),
                                    int(origin.get("table_ref_id")),
                                    depth - 1,
                                ):
                                    if nm not in out:
                                        out.append(nm)
        visiting.discard(key)
        return out

    rel_cols = (q.get("relation") or {}).get("columns") or []
    cids = r2_final_slot_cids(q)
    names: list[str] = []
    for i, col in enumerate(rel_cols):
        if not isinstance(col, dict):
            continue
        if col.get("kind") == "single" and col.get("name"):
            names.append(col["name"])
        elif col.get("kind") == "wildcard" and i < len(cids):
            origin = origins.get(int(cids[i])) or {}
            if origin.get("kind") == "table_wildcard":
                for nm in names_for_instance(
                    int(origin.get("table_id")),
                    int(origin.get("table_ref_id")),
                    max_depth,
                ):
                    if nm not in names:
                        names.append(nm)
    return names


def r2_classify_any_nonzero_as_collision(comp: dict[str, Any]) -> bool:
    """Faulty acceptance predicate: any nonzero compile exit is treated as a
    fixed target_identifier_collision diagnosis (ignores code/message/SQL)."""
    return comp.get("rc") not in (0, None)


def run_round2_fault_injection(
    cli: Path,
    round1_cli: Path | None,
    round1_status: dict[str, Any],
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    fixtures: list[dict[str, Any]] = []
    round1_control: dict[str, Any] = {
        "status": round1_status,
        "cases": {},
        "all_expose_bug": False,
    }

    def record(
        fid: str,
        title: str,
        control_ok: bool,
        control_errors: list[str],
        fault_detected: bool,
        fault_errors: list[str],
        exception_info: str | None,
        extra: dict[str, Any] | None = None,
    ) -> None:
        ok = bool(control_ok and fault_detected and exception_info is None)
        rec: dict[str, Any] = {
            "id": fid,
            "title": title,
            "group": "round2_fault_injection",
            "control_ok": control_ok,
            "control_errors": control_errors,
            "fault_detected": fault_detected,
            "fault_errors": fault_errors,
            "exception": exception_info,
            "ok": ok,
        }
        if extra:
            rec.update(extra)
        fixtures.append(rec)

    def safe_fault(fn: Any) -> tuple[bool, list[str], str | None]:
        try:
            detected, errs = fn()
            return bool(detected), errs, None
        except Exception as exc:
            return False, [], f"{type(exc).__name__}: {exc}\n{traceback.format_exc()}"

    old_cli = round1_cli if round1_status.get("status") == "OK" else None
    r1_witness: dict[str, Any] = {}
    if old_cli is not None:
        for key, src in [
            ("B01-FILTER", SRC_C01),
            ("B01-SORT", SRC_C02),
            ("B01-SELECTSTAR", SRC_C03),
            ("B01-SELECTSTAR-ALIAS", SRC_C04),
        ]:
            w = r2_cli_witness(old_cli, src)
            mat = w.get("materialized") or {}
            view = (mat.get("methods") or {}).get("VIEW", {})
            ctas = (mat.get("methods") or {}).get("CTAS", {})
            bug = (
                w.get("rc") == 0
                and "AMOUNT:1" in (view.get("physical_columns") or [])
                and view.get("sum_amount_alias") == 30
                and view.get("sum_id_expected") == 10
            )
            round1_control["cases"][key] = {
                "rc": w.get("rc"),
                "sql": w.get("sql", ""),
                "view_physical_columns": view.get("physical_columns"),
                "view_shadow_columns": view.get("shadow_columns"),
                "view_sum_amount_alias": view.get("sum_amount_alias"),
                "view_sum_id_expected": view.get("sum_id_expected"),
                "ctas_physical_columns": ctas.get("physical_columns"),
                "ctas_sum_amount_alias": ctas.get("sum_amount_alias"),
                "exposes_bug": bug,
            }
            r1_witness[key] = w
        round1_control["all_expose_bug"] = bool(
            round1_control["cases"]
            and all(c.get("exposes_bug") for c in round1_control["cases"].values())
        )
    new_witness_c01 = r2_cli_witness(cli, SRC_C01)
    new_ok_c01, new_errs_c01 = T.validate_collision_diag(
        {
            "rc": new_witness_c01.get("rc"),
            "sql": new_witness_c01.get("sql", ""),
            "diag": new_witness_c01.get("diag"),
            "stderr": new_witness_c01.get("stderr", ""),
        },
        R2_EXPECTED_PAIR,
    )

    # FI-R2-01: degenerate to direct TableRefId matching only
    def fi01_fault() -> tuple[bool, list[str]]:
        res = r2_resolve_query(cli, SRC_C01)
        if res["rc"] != 0 or not isinstance(res["data"], dict):
            return False, [f"resolve failed for RQ fault model: {res.get('stderr')}"]
        q = res["data"]
        bad_names = r2_model_direct_only_final_names(q)
        bad_collision = folded_collision(bad_names)
        return (bad_collision is None), []
    det, errs, exc = safe_fault(fi01_fault)
    control_ok_01 = bool(new_ok_c01 and round1_control.get("all_expose_bug"))
    control_errs_01 = list(new_errs_c01)
    if not round1_control.get("all_expose_bug"):
        control_errs_01.append("real Round 1 CLI did not expose B01 on all four reproduced forms")
    record(
        "FI-R2-01",
        "退化为只匹配直接 TableRefId",
        control_ok_01,
        control_errs_01,
        det,
        errs,
        exc,
        extra={
            "new_cli_control": {
                "rc": new_witness_c01.get("rc"),
                "diag": new_witness_c01.get("diag"),
                "sql": new_witness_c01.get("sql", ""),
            },
            "round1_real_negative_control": round1_control["cases"].get("B01-FILTER"),
            "fault_model": {
                "description": "final wildcard expanded only with TableColumn(tid,tref) direct metadata of exact instance",
                "direct_only_final_names": r2_model_direct_only_final_names(
                    (r2_resolve_query(cli, SRC_C01)["data"] or {})
                ),
                "detected_collision": folded_collision(
                    r2_model_direct_only_final_names(
                        (r2_resolve_query(cli, SRC_C01)["data"] or {})
                    )
                ),
            },
        },
    )

    # FI-R2-02: erroneously merge all same-source relation instances
    witness_old_c13 = r2_cli_witness(old_cli, SRC_C13) if old_cli else {}
    witness_new_c13 = r2_cli_witness(cli, SRC_C13)
    new_c13_exec_ok = bool(
        witness_new_c13.get("rc") == 0
        and (witness_new_c13.get("direct") or {}).get("ok")
        and (witness_new_c13.get("direct") or {}).get("rows") == [list(r) for r in ROWS_ID_AMOUNT]
        and (witness_new_c13.get("materialized") or {}).get("ok")
    )
    old_c13_control_ok = True
    if old_cli is not None:
        old_c13_control_ok = bool(
            witness_old_c13.get("rc") == 0
            and (witness_old_c13.get("direct") or {}).get("ok")
            and (witness_old_c13.get("direct") or {}).get("rows") == [list(r) for r in ROWS_ID_AMOUNT]
        )

    def fi02_fault() -> tuple[bool, list[str]]:
        res = r2_resolve_query(cli, SRC_C13)
        if res["rc"] != 0 or not isinstance(res["data"], dict):
            return False, ["resolve failed for FI-R2-02"]
        bad_names = r2_model_global_same_source_names(res["data"])
        bad_collision = folded_collision(bad_names)
        return (bad_collision is not None), []
    det, errs, exc = safe_fault(fi02_fault)
    control_errs_02 = []
    if not new_c13_exec_ok:
        control_errs_02.append(f"new CLI did not allow/execute R2-C13 correctly: {witness_new_c13}")
    if not old_c13_control_ok:
        control_errs_02.append(f"Round 1 CLI control on R2-C13 failed: {witness_old_c13}")
    record(
        "FI-R2-02",
        "错误合并所有同源表实例",
        not control_errs_02,
        control_errs_02,
        det,
        errs,
        exc,
        extra={
            "new_cli_control": witness_new_c13,
            "round1_real_control": witness_old_c13 if old_cli else {"status": "UNAVAILABLE"},
            "fault_model": {
                "description": "merge every TableColumn(tid,*) of same source table id across instances into final visible names",
                "bad_collision": folded_collision(
                    r2_model_global_same_source_names(
                        (r2_resolve_query(cli, SRC_C13)["data"] or {})
                    )
                ),
            },
        },
    )

    # FI-R2-03: historical fields removed by SELECT still considered visible
    witness_old_c09 = r2_cli_witness(old_cli, SRC_C09) if old_cli else {}
    witness_new_c09 = r2_cli_witness(cli, SRC_C09)
    new_c09_ok = bool(
        witness_new_c09.get("rc") == 0
        and (witness_new_c09.get("direct") or {}).get("rows") == [list(r) for r in ROWS_REMOVED]
        and (witness_new_c09.get("materialized") or {}).get("methods", {}).get("VIEW", {}).get("physical_columns") == ["id", "dept", "AMOUNT"]
        and (witness_new_c09.get("materialized") or {}).get("methods", {}).get("VIEW", {}).get("sum_amount_alias") == 10
    )

    def fi03_fault() -> tuple[bool, list[str]]:
        res = r2_resolve_query(cli, SRC_C09)
        if res["rc"] != 0 or not isinstance(res["data"], dict):
            return False, ["resolve failed for FI-R2-03"]
        q = res["data"]
        # Faulty history scan: every TableColumn ever present in the query is
        # treated as still visible, including amount removed by SELECT.
        bad_names = r2_final_explicit_names(q)
        for name in r2_all_table_column_names(q):
            if name not in bad_names:
                bad_names.append(name)
        bad_collision = folded_collision(bad_names)
        return (bad_collision is not None), []
    det, errs, exc = safe_fault(fi03_fault)
    record(
        "FI-R2-03",
        "历史出现过但被 SELECT 删除的字段仍算可见",
        new_c09_ok,
        [] if new_c09_ok else [f"new CLI R2-C09 mismatch: {witness_new_c09}"],
        det,
        errs,
        exc,
        extra={
            "new_cli_control": witness_new_c09,
            "round1_real_control": witness_old_c09 if old_cli else {"status": "UNAVAILABLE"},
            "fault_model": {
                "description": "collect all TableColumn names in RQ history even after projection removed them",
                "bad_collision": folded_collision(
                    r2_final_explicit_names((r2_resolve_query(cli, SRC_C09)["data"] or {}))
                    + [
                        n for n in r2_all_table_column_names(
                            (r2_resolve_query(cli, SRC_C09)["data"] or {})
                        )
                        if n not in r2_final_explicit_names(
                            (r2_resolve_query(cli, SRC_C09)["data"] or {})
                        )
                    ]
                ),
            },
        },
    )

    # FI-R2-04: miss fields across second/third LET layer
    witness_old_c06 = r2_cli_witness(old_cli, SRC_C06) if old_cli else {}
    witness_new_c06 = r2_cli_witness(cli, SRC_C06)
    new_c06_ok, new_c06_errs = T.validate_collision_diag(
        {
            "rc": witness_new_c06.get("rc"),
            "sql": witness_new_c06.get("sql", ""),
            "diag": witness_new_c06.get("diag"),
            "stderr": witness_new_c06.get("stderr", ""),
        },
        R2_EXPECTED_PAIR,
    )
    old_c06_bug = False
    if old_cli is not None:
        mat_old = (witness_old_c06.get("materialized") or {}).get("methods") or {}
        old_c06_bug = bool(
            witness_old_c06.get("rc") == 0
            and (mat_old.get("VIEW", {}) or {}).get("sum_amount_alias") == 30
            and "AMOUNT:1" in ((mat_old.get("VIEW", {}) or {}).get("physical_columns") or [])
        )

    def fi04_fault() -> tuple[bool, list[str]]:
        res = r2_resolve_query(cli, SRC_C06)
        if res["rc"] != 0 or not isinstance(res["data"], dict):
            return False, ["resolve failed for FI-R2-04"]
        q = res["data"]
        bad_names_depth1 = r2_model_depth_limited_names(q, 1)
        bad_collision_depth1 = folded_collision(bad_names_depth1)
        full_names = r2_model_depth_limited_names(q, 8)
        full_collision = folded_collision(full_names)
        # Fault detected when depth-1 model misses, while deeper model sees it.
        return (
            bad_collision_depth1 is None and full_collision == ("amount", "AMOUNT")
        ), []
    det, errs, exc = safe_fault(fi04_fault)
    control_errs_04 = []
    if not new_c06_ok:
        control_errs_04.extend(new_c06_errs)
    if old_cli is not None and not old_c06_bug:
        control_errs_04.append("Round 1 CLI did not expose the three-layer LET B01 bug")
    record(
        "FI-R2-04",
        "跨第二层 LET 后遗漏字段",
        not control_errs_04,
        control_errs_04,
        det,
        errs,
        exc,
        extra={
            "new_cli_control": {
                "rc": witness_new_c06.get("rc"),
                "diag": witness_new_c06.get("diag"),
                "sql": witness_new_c06.get("sql", ""),
            },
            "round1_real_negative_control": {
                "rc": witness_old_c06.get("rc"),
                "sql": witness_old_c06.get("sql", ""),
                "view_physical_columns": (
                    ((witness_old_c06.get("materialized") or {}).get("methods") or {})
                    .get("VIEW", {})
                    .get("physical_columns")
                ),
                "view_sum_amount_alias": (
                    ((witness_old_c06.get("materialized") or {}).get("methods") or {})
                    .get("VIEW", {})
                    .get("sum_amount_alias")
                ),
            },
            "fault_model": {
                "description": "wildcard propagation limited to one Pipeline export hop",
                "depth1_names": r2_model_depth_limited_names(
                    (r2_resolve_query(cli, SRC_C06)["data"] or {}), 1
                ),
                "depth1_collision": folded_collision(
                    r2_model_depth_limited_names(
                        (r2_resolve_query(cli, SRC_C06)["data"] or {}), 1
                    )
                ),
                "full_names": r2_model_depth_limited_names(
                    (r2_resolve_query(cli, SRC_C06)["data"] or {}), 8
                ),
                "full_collision": folded_collision(
                    r2_model_depth_limited_names(
                        (r2_resolve_query(cli, SRC_C06)["data"] or {}), 8
                    )
                ),
            },
        },
    )

    # FI-R2-05: arbitrary diagnostics treated as collision fix
    src_undef = "from [{id = 1}]\nfilter nope > 0"
    src_parse = "from t | filter ("
    comp_undef = T.compile_source(cli, src_undef)
    comp_parse = T.compile_source(cli, src_parse)
    old_comp_undef = T.compile_source(old_cli, src_undef) if old_cli else None
    valid_undef, errs_undef = T.validate_collision_diag(comp_undef, R2_EXPECTED_PAIR)
    valid_parse, errs_parse = T.validate_collision_diag(comp_parse, R2_EXPECTED_PAIR)

    def fi05_fault() -> tuple[bool, list[str]]:
        faulty_on_undef = r2_classify_any_nonzero_as_collision(comp_undef)
        faulty_on_parse = r2_classify_any_nonzero_as_collision(comp_parse)
        # The faulty classifier must accept both unrelated diagnostics while
        # the real validator rejects them.
        return (
            faulty_on_undef
            and faulty_on_parse
            and not valid_undef
            and not valid_parse
        ), []
    det, errs, exc = safe_fault(fi05_fault)
    control_errs_05 = []
    if valid_undef or valid_parse:
        control_errs_05.extend(errs_undef + errs_parse)
    if (comp_undef.get("diag") or {}).get("code") == "target_identifier_collision":
        control_errs_05.append("undefined_ident diagnostic mislabeled as target_identifier_collision")
    if (comp_parse.get("diag") or {}).get("code") == "target_identifier_collision":
        control_errs_05.append("syntax_error diagnostic mislabeled as target_identifier_collision")
    if (comp_undef.get("sql") or "").strip() or (comp_parse.get("sql") or "").strip():
        control_errs_05.append("unrelated rejected query emitted executable SQL")
    record(
        "FI-R2-05",
        "任意诊断被误判为冲突",
        not control_errs_05,
        control_errs_05,
        det,
        errs,
        exc,
        extra={
            "new_cli_controls": {
                "undefined_ident": {
                    "rc": comp_undef.get("rc"),
                    "diag": comp_undef.get("diag"),
                    "sql": comp_undef.get("sql", ""),
                    "validator_ok": valid_undef,
                    "faulty_classifier": r2_classify_any_nonzero_as_collision(comp_undef),
                },
                "syntax_error": {
                    "rc": comp_parse.get("rc"),
                    "diag": comp_parse.get("diag"),
                    "sql": comp_parse.get("sql", ""),
                    "validator_ok": valid_parse,
                    "faulty_classifier": r2_classify_any_nonzero_as_collision(comp_parse),
                },
            },
            "round1_real_control": (
                {"rc": old_comp_undef.get("rc"), "diag": old_comp_undef.get("diag")}
                if old_comp_undef is not None else {"status": "UNAVAILABLE"}
            ),
        },
    )

    # FI-R2-06: fabricate unknown fields
    src_unknown = "from t\nderive {AMOUNT = id}"
    witness_old_unknown = r2_cli_witness(old_cli, src_unknown) if old_cli else {}
    witness_new_unknown = r2_cli_witness(cli, src_unknown)
    con = sqlite3.connect(":memory:")
    con.executescript(R2_SETUP)
    sqlite_physical = [r[1] for r in con.execute("PRAGMA table_info(t)")]
    con.close()

    def fi06_fault() -> tuple[bool, list[str]]:
        # Faulty oracle reads real SQLite physical columns and injects all of
        # them into the open wildcard as if they were compiler-known.
        malicious_names = ["id", "amount", "dept", "AMOUNT"]
        bad_collision = folded_collision(malicious_names)
        # The real candidate must allow the unreferenced field query.
        real_allows = (
            witness_new_unknown.get("rc") == 0
            and bool((witness_new_unknown.get("sql") or "").strip())
        )
        real_direct = witness_new_unknown.get("direct") or {}
        real_rows_ok = real_direct.get("rows") == [list(r) for r in ROWS_SAFE]
        return (
            bad_collision == ("amount", "AMOUNT")
            and real_allows
            and real_rows_ok
            and sqlite_physical == ["id", "amount", "dept"]
        ), []
    det, errs, exc = safe_fault(fi06_fault)
    control_errs_06 = []
    if witness_new_unknown.get("rc") != 0:
        control_errs_06.append("new CLI unexpectedly rejected the schema-less unknown-field query")
    if (witness_new_unknown.get("materialized") or {}).get("methods", {}).get("VIEW", {}).get("shadow_columns") != ["AMOUNT:1"]:
        control_errs_06.append(
            f"unknown field boundary observation changed: {witness_new_unknown.get('materialized')}"
        )
    if old_cli is not None and witness_old_unknown.get("rc") != 0:
        control_errs_06.append("Round 1 CLI control on unknown-field query changed")
    record(
        "FI-R2-06",
        "未知字段被虚构",
        not control_errs_06,
        control_errs_06,
        det,
        errs,
        exc,
        extra={
            "new_cli_control": witness_new_unknown,
            "round1_real_control": witness_old_unknown if old_cli else {"status": "UNAVAILABLE"},
            "fault_model": {
                "description": "oracle inspects real SQLite PRAGMA table_info(t) and fabricates unreferenced columns as known wildcard fields",
                "sqlite_physical_columns": sqlite_physical,
                "fabricated_collision": folded_collision(["id", "amount", "dept", "AMOUNT"]),
                "boundary_note": "Batch 1D unknown-field boundary: candidate still allows and materialized VIEW shows SQLite suffix AMOUNT:1",
            },
        },
    )

    return fixtures, round1_control


def classify_round1_cli(path: Path | None, expected_sha: str) -> dict[str, Any]:
    if path is None or not path.exists():
        return {"status": "UNAVAILABLE", "path": str(path), "sha256": None}
    sha = T.sha256_file(path)
    if sha != expected_sha:
        return {"status": "HASH_MISMATCH", "path": str(path), "sha256": sha}
    return {"status": "OK", "path": str(path), "sha256": sha}


def run_round2_suite(
    current_cli: Path,
    round1_cli: Path | None = None,
    round1_sha256: str = ROUND1_CLI_EXPECTED_SHA256,
) -> dict[str, Any]:
    started = T.utc_now()
    if round1_cli is None:
        round1_cli = ROUND1_CLI_DEFAULT
    round1_status = classify_round1_cli(round1_cli, round1_sha256)
    harness_errors: list[str] = []
    fixed_cases: list[dict[str, Any]] = []
    mt_cases: list[dict[str, Any]] = []
    fi_cases: list[dict[str, Any]] = []
    round1_control: dict[str, Any] = {}
    current_sha = T.sha256_file(current_cli) if current_cli.exists() else None
    if current_sha is None:
        harness_errors.append(f"current CLI not found: {current_cli}")
    else:
        try:
            fixed_cases = run_round2_fixed(current_cli)
        except Exception as exc:
            harness_errors.append(
                f"R2 fixed crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
        try:
            mt_cases = run_round2_metamorphic(current_cli)
        except Exception as exc:
            harness_errors.append(
                f"R2 metamorphic crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
        try:
            fi_cases, round1_control = run_round2_fault_injection(
                current_cli,
                round1_cli if round1_status.get("status") == "OK" else None,
                round1_status,
            )
        except Exception as exc:
            harness_errors.append(
                f"R2 fault injection crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
    fixed_failures = [c["id"] for c in fixed_cases if not c.get("ok")]
    mt_failures = [c["id"] for c in mt_cases if not c.get("ok")]
    fi_failures = [c["id"] for c in fi_cases if not c.get("ok")]
    fixed_ok = len(fixed_cases) == 17 and not fixed_failures
    mt_ok = len(mt_cases) >= 8 and not mt_failures
    fi_ok = len(fi_cases) == 6 and not fi_failures
    round1_ok = round1_status.get("status") == "OK" and bool(
        round1_control.get("all_expose_bug")
    )
    if round1_status.get("status") != "OK" and not harness_errors:
        harness_errors.append(f"Round 1 frozen CLI not available/verified: {round1_status}")
    if round1_status.get("status") == "OK" and not round1_control.get("all_expose_bug"):
        harness_errors.append("Round 1 CLI did not expose B01 on all four reproduced forms")
    ok = bool(
        current_sha is not None
        and fixed_ok
        and mt_ok
        and fi_ok
        and round1_ok
        and not harness_errors
    )
    summary = {
        "ok": ok,
        "fixed": {
            "total": len(fixed_cases),
            "passed": sum(1 for c in fixed_cases if c.get("ok")),
            "failed": len(fixed_failures),
            "failures": fixed_failures,
            "required_ids": [f"R2-C{i:02d}" for i in range(1, 17)],
            "supplementary_ids": ["R2-C17"],
        },
        "metamorphic": {
            "total": len(mt_cases),
            "passed": sum(1 for c in mt_cases if c.get("ok")),
            "failed": len(mt_failures),
            "failures": mt_failures,
            "expected_change_cases": [
                c["id"] for c in mt_cases if c.get("expected_change")
            ],
        },
        "fault_injection": {
            "total": len(fi_cases),
            "passed": sum(1 for c in fi_cases if c.get("ok")),
            "failed": len(fi_failures),
            "failures": fi_failures,
        },
        "round1_negative_control": {
            "status": round1_status,
            "all_four_forms_expose_bug": round1_control.get("all_expose_bug"),
            "forms": {
                k: {
                    "exposes_bug": v.get("exposes_bug"),
                    "rc": v.get("rc"),
                    "view_physical_columns": v.get("view_physical_columns"),
                    "view_sum_amount_alias": v.get("view_sum_amount_alias"),
                    "view_sum_id_expected": v.get("view_sum_id_expected"),
                }
                for k, v in (round1_control.get("cases") or {}).items()
            },
        },
        "harness_errors": harness_errors,
    }
    return {
        "schema_version": 1,
        "kind": "batch1c_round2_b01_nb01_suite",
        "started_at": started,
        "finished_at": T.utc_now(),
        "script": {
            "path": str(Path(__file__).resolve()),
            "sha256": T.sha256_file(Path(__file__).resolve()),
        },
        "cli": {
            "current": {
                "path": str(current_cli),
                "exists": current_cli.exists(),
                "sha256": current_sha,
            },
            "round1_control": round1_status,
        },
        "summary": summary,
        "fixed_cases": fixed_cases,
        "metamorphic_cases": mt_cases,
        "fault_injection_cases": fi_cases,
        "round1_negative_control": round1_control,
        "limitations": [
            "Schema-less unreferenced physical columns remain the explicit Batch 1D unknown-field boundary; FI-R2-06 asserts the candidate still allows the query and records the AMOUNT:1 materialization suffix rather than fabricating known fields.",
            "Known-field propagation is per physical relation instance (table_id, table_ref_id) and follows only RQ export origins (Pipeline Select wildcard slots, append SetOp branches, loop initial/self_ref branches); it never scans same-name columns globally.",
        ],
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", default=str(R2_DEFAULT_CLI), help="Round 2 candidate CLI path")
    parser.add_argument(
        "--round1-cli",
        default=str(ROUND1_CLI_DEFAULT),
        help="frozen Round 1 CLI path for negative control",
    )
    parser.add_argument(
        "--round1-sha256",
        default=ROUND1_CLI_EXPECTED_SHA256,
        help="expected SHA256 of the frozen Round 1 CLI",
    )
    parser.add_argument("--out", default="", help="write JSON report to this path")
    args = parser.parse_args(argv)
    report = run_round2_suite(Path(args.cli), Path(args.round1_cli), args.round1_sha256)
    if args.out:
        out_path = Path(args.out)
        if not out_path.is_absolute():
            out_path = ROOT / out_path
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(
            json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        print(f"report written: {out_path}")
    else:
        print(json.dumps(report["summary"], ensure_ascii=False, indent=2))
    print(
        "Batch 1C Round 2 suite: fixed={}/{} mt={}/{} fi={}/{} round1_control={} overall_ok={}".format(
            report["summary"]["fixed"]["passed"],
            report["summary"]["fixed"]["total"],
            report["summary"]["metamorphic"]["passed"],
            report["summary"]["metamorphic"]["total"],
            report["summary"]["fault_injection"]["passed"],
            report["summary"]["fault_injection"]["total"],
            report["summary"]["round1_negative_control"]["all_four_forms_expose_bug"],
            report["summary"]["ok"],
        )
    )
    for c in report["fixed_cases"] + report["metamorphic_cases"] + report["fault_injection_cases"]:
        if not c.get("ok"):
            print(f"FAIL {c['id']}: {c.get('errors')}")
    for e in report["summary"]["harness_errors"]:
        print("HARNESS ERROR:", e)
    return 0 if report["summary"]["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
