#!/usr/bin/env python3
"""Real SQLite execution regression for MoonPRQL helper-column isolation.

Background:
1. An open-`*` CTE that projects an internal helper column after `*`
   (`SELECT *, ROW_NUMBER() AS _mp_expr_0 ...`) against a relation that already
   exposes a historical `_mp_expr_0` lets SQLite keep the historical name for
   the star column and rename the fresh helper to `_mp_expr_0:1`, so downstream
   `WHERE _mp_expr_0 <= ...` silently filters on the stale rank.
2. SQLite also renames duplicate result names by appending `:N`. If an input
   relation exposes both `_mp_expr_0` and `_mp_expr_0:1` and a later open-`*`
   CTE reuses `_mp_expr_0` before `*`, SQLite shifts the historical names to
   `_mp_expr_0:1` / `_mp_expr_0:2`; an explicit PRQL reference to `_mp_expr_0:1`
   then silently binds the wrong column. The compiler therefore reserves the
   whole `_mp_expr_<digits>` family root whenever a suffixed member is
   explicitly referenced.

This script builds NO compiler itself; it invokes the real MoonPRQL CLI against
in-memory SQLite databases and verifies business results using
`cursor.description` + tuple rows (never dict(), which would hide duplicate
column names). Expected results are derived from hand-written SQLite SQL or
direct Python computation, never from MoonPRQL output.

Usage:
  python scripts/build_cli.py
  python scripts/test_sqlite_helper_isolation.py
  python scripts/test_sqlite_helper_isolation.py --bin _build/cli-stage/moonprql.exe -v

Only Python standard library (`sqlite3`, `subprocess`, ...) is required.
Exit code is non-zero if any compilation, SQL execution, or assertion fails.
"""

from __future__ import annotations

import argparse
from collections import Counter
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys

REPO_ROOT = Path(__file__).resolve().parent.parent


class CheckFailure(AssertionError):
    pass


def default_bin_path() -> Path:
    name = "moonprql.exe" if os.name == "nt" else "moonprql"
    candidates = [
        REPO_ROOT / "_build" / "cli-stage" / name,
        REPO_ROOT / "_build" / "native" / "release" / "build" / "cmd" / "moonprql" / name,
    ]
    for path in candidates:
        if path.is_file():
            return path
    return candidates[0]


def resolve_bin(explicit: str | None) -> Path:
    if explicit is not None:
        path = Path(explicit).resolve()
    else:
        env = os.environ.get("MOONPRQL_BIN")
        path = Path(env).resolve() if env else default_bin_path()
    if not path.is_file():
        raise CheckFailure(
            f"MoonPRQL CLI binary not found at {path}; run `python scripts/build_cli.py` "
            "or pass --bin <path>"
        )
    return path


class Harness:
    def __init__(self, bin_path: Path, verbose: bool = False) -> None:
        self.bin_path = bin_path
        self.verbose = verbose
        self.metadata: list[tuple[str, list[str]]] = []

    def compile_source(self, source: str, dialect: str = "sql.sqlite", label: str = "") -> str:
        res = subprocess.run(
            [
                str(self.bin_path),
                "compile",
                "--no-signature",
                "-t",
                dialect,
            ],
            input=source.encode("utf-8"),
            capture_output=True,
            timeout=30,
            check=False,
        )
        if res.returncode != 0:
            raise CheckFailure(
                f"compile failed ({label or source!r}, target={dialect}): rc={res.returncode} "
                f"stderr={res.stderr.decode('utf-8', 'replace')!r}"
            )
        sql = res.stdout.decode("utf-8")
        if not sql.strip():
            raise CheckFailure(
                f"compile returned empty SQL for {label or source!r} (target={dialect})"
            )
        if self.verbose:
            print(f"--- SQL [{label}] ({dialect}) ---\n{sql.rstrip()}")
        return sql

    def compile_sqlite(self, source: str, label: str = "") -> str:
        return self.compile_source(source, dialect="sql.sqlite", label=label)

    def query(self, conn: sqlite3.Connection, sql: str, label: str = ""):
        try:
            cur = conn.execute(sql.strip().rstrip(";"))
            names = [d[0] for d in cur.description]
            rows = [tuple(r) for r in cur.fetchall()]
        except sqlite3.Error as exc:
            raise CheckFailure(f"SQLite execution failed [{label}]: {exc}\nSQL:\n{sql}") from exc
        self.metadata.append((label, names))
        if self.verbose:
            print(f"columns [{label}]: {names}")
            print(f"rows    [{label}]: {rows}")
        return names, rows

    def run_query(self, conn: sqlite3.Connection, source: str, label: str):
        sql = self.compile_sqlite(source, label=label)
        names, rows = self.query(conn, sql, label=label)
        return names, rows, sql


def require(cond: bool, message: str) -> None:
    if not cond:
        raise CheckFailure(message)


# Only complete compiler helper shapes are accepted as non-business columns:
# `_mp_expr_<digits>` / `_expr_<digits>` optionally carrying SQLite's single
# numeric duplicate suffix `:<digits>`. Arbitrary colon-containing user columns
# such as `price:usd` or `unexpected:column` must never match.
_HELPER_PHYSICAL_RE = re.compile(r"(?:_mp_expr|_expr)_[0-9]+(?::[0-9]+)?")


def is_helper_physical_name(name: str) -> bool:
    return _HELPER_PHYSICAL_RE.fullmatch(name) is not None


def single_index(names: list[str], column: str) -> int:
    matches = [i for i, n in enumerate(names) if n == column]
    require(
        len(matches) == 1,
        f"expected exactly one output column named {column!r}, got {names!r}",
    )
    return matches[0]


def assert_projection(
    names: list[str],
    rows: list[tuple],
    business_cols: list[str],
    expected: list[tuple],
    label: str,
    ordered: bool = False,
    expected_names: list[str] | None = None,
    expected_helper_count: int | None = None,
    expected_full_rows: list[tuple] | None = None,
    full_ordered: bool | None = None,
) -> None:
    """Verify full column shape plus business columns and values.

    - Every expected business column must occur exactly once and in the given
      relative order.
    - Every non-business output column must match the strict compiler helper
      shape (`_mp_expr_N` / `_expr_N`, optionally with numeric `:N` suffix).
    - `expected_names` pins the exact output column list (count, names, order).
    - `expected_helper_count` pins the exact number of helper columns when
      exact numbering is intentionally not hardcoded.
    - `expected_full_rows` pins the complete tuples (including helper values),
      preventing swapped historical helper identities from passing.
    """
    positions = [single_index(names, col) for col in business_cols]
    require(
        positions == sorted(positions),
        f"[{label}] business column order changed: expected {business_cols} in order, "
        f"got columns {names!r}",
    )
    extras = [name for name in names if name not in business_cols]
    for name in extras:
        require(
            is_helper_physical_name(name),
            f"[{label}] unexpected non-business column {name!r} in output {names!r}",
        )
    if expected_names is not None:
        require(
            names == expected_names,
            f"[{label}] output columns mismatch: expected {expected_names}, got {names}",
        )
    if expected_helper_count is not None:
        require(
            len(extras) == expected_helper_count,
            f"[{label}] expected {expected_helper_count} helper columns, "
            f"got {len(extras)} in {names!r}",
        )
    for row in rows:
        require(
            len(row) == len(names),
            f"[{label}] row arity {len(row)} does not match {len(names)} columns: {row!r}",
        )
    projected = [tuple(row[i] for i in positions) for row in rows]
    if ordered:
        require(
            projected == expected,
            f"[{label}] ordered rows mismatch:\n  expected={expected}\n  got     ={projected}",
        )
    else:
        require(
            Counter(projected) == Counter(expected),
            f"[{label}] row multiset mismatch:\n  expected={expected}\n  got     ={projected}",
        )
    if expected_full_rows is not None:
        full_ordered_flag = ordered if full_ordered is None else full_ordered
        if full_ordered_flag:
            require(
                rows == expected_full_rows,
                f"[{label}] ordered full rows mismatch:\n"
                f"  expected={expected_full_rows}\n  got     ={rows}",
            )
        else:
            require(
                Counter(rows) == Counter(expected_full_rows),
                f"[{label}] full row multiset mismatch:\n"
                f"  expected={expected_full_rows}\n  got     ={rows}",
            )


# ---------------------------------------------------------------------------
# Negative validation of the assertion helper itself
# ---------------------------------------------------------------------------
def expect_check_failure(fn, needle: str, label: str) -> None:
    try:
        fn()
    except CheckFailure as exc:
        require(
            needle in str(exc),
            f"[{label}] CheckFailure message {str(exc)!r} missing {needle!r}",
        )
        return
    raise CheckFailure(f"[{label}] invalid input was accepted by assert_projection")


def check_checker_negative_validation() -> None:
    # 1. Arbitrary colon-containing column must not count as a helper.
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "id", "dept", "unexpected:column"],
            [(1, 1, "A", 7)],
            ["id", "dept"],
            [(1, "A")],
            "neg-colon",
        ),
        "unexpected non-business column 'unexpected:column'",
        "neg-colon",
    )
    # 2. Extra valid-looking helper beyond the expected shape is rejected.
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "_mp_expr_99", "id", "dept"],
            [(1, 2, 1, "A")],
            ["id", "dept"],
            [(1, "A")],
            "neg-extra-helper",
            expected_names=["_mp_expr_0", "id", "dept"],
        ),
        "output columns mismatch",
        "neg-extra-helper-names",
    )
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "_mp_expr_99", "id", "dept"],
            [(1, 2, 1, "A")],
            ["id", "dept"],
            [(1, "A")],
            "neg-helper-count",
            expected_helper_count=1,
        ),
        "expected 1 helper columns, got 2",
        "neg-helper-count",
    )
    # 3. Missing business column is rejected.
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "id"],
            [(1, 1)],
            ["id", "dept"],
            [(1, "A")],
            "neg-missing-business",
        ),
        "expected exactly one output column named 'dept'",
        "neg-missing-business",
    )
    # 4. Duplicate business column name is rejected.
    expect_check_failure(
        lambda: assert_projection(
            ["id", "dept", "id"],
            [(1, "A", 1)],
            ["id", "dept"],
            [(1, "A")],
            "neg-duplicate-business",
        ),
        "expected exactly one output column named 'id'",
        "neg-duplicate-business",
    )
    # 5. Two historical helpers with unchanged names but swapped values fail.
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
            [(1, 2, 1, "A")],
            ["id", "dept"],
            [(1, "A")],
            "neg-swapped-helpers",
            expected_names=["_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
            expected_full_rows=[(2, 1, 1, "A")],
        ),
        "full row multiset mismatch",
        "neg-swapped-helpers",
    )
    # 6. Wrong business column relative order fails.
    expect_check_failure(
        lambda: assert_projection(
            ["_mp_expr_0", "dept", "id"],
            [(1, "A", 1)],
            ["id", "dept"],
            [(1, "A")],
            "neg-business-order",
        ),
        "business column order changed",
        "neg-business-order",
    )


def sales_setup(conn: sqlite3.Connection) -> None:
    conn.executescript(
        """
        CREATE TABLE sales (id INTEGER, dept TEXT);
        INSERT INTO sales VALUES (1, 'A'), (2, 'A'), (3, 'B'), (4, 'B');
        """
    )


Q_FIRST = "from sales\ngroup dept (sort id | take 2)\n"
Q_SECOND = "from stage\ngroup dept (sort {-id} | take 1)\n"
Q_WINDOW_FILTER = (
    "from stage\nsort id\nderive { r = row_number this }\nfilter r == 1\n"
)


def make_stage_view(h: Harness, conn: sqlite3.Connection, materialized: bool) -> None:
    sql1 = h.compile_sqlite(Q_FIRST, label="first-query")
    if materialized:
        conn.execute("CREATE TABLE stage AS " + sql1.strip().rstrip(";"))
    else:
        conn.execute("CREATE VIEW stage AS " + sql1.strip().rstrip(";"))


# ---------------------------------------------------------------------------
# Case A / C: cross-VIEW and cross-CTAS partitioned take + window filter
# ---------------------------------------------------------------------------
def check_cross_relation(h: Harness, materialized: bool) -> None:
    kind = "CTAS" if materialized else "VIEW"
    conn = sqlite3.connect(":memory:")
    sales_setup(conn)
    make_stage_view(h, conn, materialized=materialized)

    # Case A: top-1 by descending id per dept -> ids 2, 4.
    label = f"CaseA-{kind}"
    names, rows, sql2 = h.run_query(conn, Q_SECOND, label)
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (4, "B")],
        label,
        expected_names=["_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
        expected_full_rows=[(1, 2, 2, "A"), (1, 2, 4, "B")],
        full_ordered=False,
    )
    require(
        sql2.find("ROW_NUMBER()") < sql2.find("*\n  FROM"),
        f"[{label}] fresh helper is not projected before wildcard:\n{sql2}",
    )

    # Case B: row_number sort id; filter r == 1 -> only id 1 with r == 1.
    label = f"CaseB-{kind}"
    names, rows, _ = h.run_query(conn, Q_WINDOW_FILTER, label)
    assert_projection(
        names,
        rows,
        ["id", "dept", "r"],
        [(1, "A", 1)],
        label,
        ordered=True,
        expected_names=["_mp_expr_0", "_mp_expr_0:1", "id", "dept", "r"],
        expected_full_rows=[(1, 1, 1, "A", 1)],
        full_ordered=True,
    )
    conn.close()


# ---------------------------------------------------------------------------
# Case D: 3+ independent compilations chained through VIEW / CTAS
# ---------------------------------------------------------------------------
def check_four_stage_chain(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    rows_in = [(i, "A") for i in range(1, 7)] + [(i + 10, "B") for i in range(1, 7)]
    conn.execute("CREATE TABLE chain_sales (id INTEGER, dept TEXT)")
    conn.executemany("INSERT INTO chain_sales VALUES (?, ?)", rows_in)

    stages = [
        (
            "from chain_sales\ngroup dept (sort id | take 4)\n",
            [(1, "A"), (2, "A"), (3, "A"), (4, "A"), (11, "B"), (12, "B"), (13, "B"), (14, "B")],
            False,
            ["_mp_expr_0", "id", "dept"],
        ),
        (
            "from v1\ngroup dept (sort {-id} | take 3)\n",
            [(2, "A"), (3, "A"), (4, "A"), (12, "B"), (13, "B"), (14, "B")],
            True,
            ["_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
        ),
        (
            "from v2\ngroup dept (sort id | take 2)\n",
            [(2, "A"), (3, "A"), (12, "B"), (13, "B")],
            False,
            ["_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2", "id", "dept"],
        ),
        (
            "from v3\ngroup dept (sort {-id} | take 1)\n",
            [(3, "A"), (13, "B")],
            True,
            ["_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2", "_mp_expr_0:3", "id", "dept"],
        ),
    ]
    for idx, (source, expected, materialized, expected_names) in enumerate(stages, start=1):
        view_name = f"v{idx}"
        sql = h.compile_sqlite(source, label=f"CaseD-stage{idx}")
        label = f"CaseD-stage{idx}-compile"
        if materialized:
            conn.execute(f"CREATE TABLE {view_name} AS " + sql.strip().rstrip(";"))
        else:
            conn.execute(f"CREATE VIEW {view_name} AS " + sql.strip().rstrip(";"))
        names, rows = h.query(
            conn,
            f"SELECT * FROM {view_name}",
            label=f"CaseD-stage{idx}-output",
        )
        assert_projection(
            names,
            rows,
            ["id", "dept"],
            expected,
            label,
            expected_names=expected_names,
            expected_helper_count=idx,
        )
        # Later stages only exist against relations carrying historical helper columns.
        if idx >= 2:
            require(
                any(is_helper_physical_name(n) and ":" not in n for n in names),
                f"[CaseD-stage{idx}] expected a live helper column in {names!r}",
            )
        if idx >= 3:
            require(
                any(":" in n for n in names),
                f"[CaseD-stage{idx}] expected SQLite-renamed historical helper in {names!r}",
            )
    conn.close()


# ---------------------------------------------------------------------------
# Case E: duplicate values, duplicate rows, deterministic tie-breaking
# ---------------------------------------------------------------------------
def check_duplicates(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE dup_sales (seq INTEGER, dept TEXT, amount INTEGER)")
    data = [
        (1, "A", 10),
        (2, "A", 10),
        (3, "A", 20),
        (4, "A", 5),
        (5, "A", 20),
        (6, "A", 20),
        (7, "B", 7),
        (8, "B", 7),
    ]
    conn.executemany("INSERT INTO dup_sales VALUES (?, ?, ?)", data)
    source = "from dup_sales\ngroup dept (sort {-amount, seq} | take 3)\n"
    label = "CaseE1-duplicates"
    names, rows, _ = h.run_query(conn, source, label)
    # Independent hand-written SQLite reference (not produced by MoonPRQL).
    ref_sql = """
        SELECT seq, dept, amount FROM (
          SELECT *, ROW_NUMBER() OVER (PARTITION BY dept ORDER BY amount DESC, seq) AS rn
          FROM dup_sales
        ) WHERE rn <= 3
    """
    ref_names, ref_rows = h.query(conn, ref_sql, label="CaseE1-reference")
    expected = [tuple(r) for r in ref_rows]
    require(
        Counter(expected)
        == Counter(
            [
                (3, "A", 20),
                (5, "A", 20),
                (6, "A", 20),
                (7, "B", 7),
                (8, "B", 7),
            ]
        ),
        f"[CaseE1] independent reference mismatched hand expectation: {expected}",
    )
    assert_projection(
        names,
        rows,
        ["seq", "dept", "amount"],
        expected,
        label,
        expected_names=["_mp_expr_0", "seq", "dept", "amount"],
        expected_full_rows=[
            (1, 3, "A", 20),
            (2, 5, "A", 20),
            (3, 6, "A", 20),
            (1, 7, "B", 7),
            (2, 8, "B", 7),
        ],
        full_ordered=False,
    )

    # Duplicate complete rows: multiplicity must be preserved (no dedupe / no dict()).
    conn.execute("CREATE TABLE ddup (id INTEGER, dept TEXT)")
    conn.executemany(
        "INSERT INTO ddup VALUES (?, ?)",
        [(1, "A"), (1, "A"), (2, "A"), (3, "B"), (3, "B")],
    )
    label = "CaseE2-full-row-duplicates"
    names, rows, _ = h.run_query(
        conn,
        "from ddup\ngroup dept (sort id | take 2)\n",
        label,
    )
    expected = [(1, "A"), (1, "A"), (3, "B"), (3, "B")]
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        expected,
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[
            (1, 1, "A"),
            (2, 1, "A"),
            (1, 3, "B"),
            (2, 3, "B"),
        ],
        full_ordered=False,
    )
    require(len(rows) == 4, f"[CaseE2] expected 4 physical rows, got {len(rows)}")
    conn.close()


# ---------------------------------------------------------------------------
# Case F: NULL and empty/short inputs
# ---------------------------------------------------------------------------
def check_nulls_and_empty(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE empty_t (id INTEGER, dept TEXT)")
    label = "CaseF1-empty"
    names, rows, _ = h.run_query(
        conn, "from empty_t\ngroup dept (sort id | take 2)\n", label
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [],
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[],
    )
    require("id" in names and "dept" in names, f"[{label}] missing base columns: {names}")

    conn.execute("CREATE TABLE one_t (id INTEGER, dept TEXT)")
    conn.execute("INSERT INTO one_t VALUES (1, 'A')")
    label = "CaseF2-single"
    names, rows, _ = h.run_query(
        conn, "from one_t\ngroup dept (sort id | take 2)\n", label
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(1, "A")],
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[(1, 1, "A")],
    )

    conn.execute("CREATE TABLE null_t (id INTEGER, dept TEXT)")
    null_rows = [
        (None, "A"),
        (1, "A"),
        (2, "A"),
        (None, "B"),
        (10, "B"),
        (None, None),
        (5, None),
    ]
    conn.executemany("INSERT INTO null_t VALUES (?, ?)", null_rows)

    # Ascending sort puts NULL first in SQLite.
    label = "CaseF3-null-asc"
    names, rows, _ = h.run_query(
        conn, "from null_t\ngroup dept (sort id | take 2)\n", label
    )
    expected = [
        (None, "A"),
        (1, "A"),
        (None, "B"),
        (10, "B"),
        (None, None),
        (5, None),
    ]
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        expected,
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[
            (1, None, "A"),
            (2, 1, "A"),
            (1, None, "B"),
            (2, 10, "B"),
            (1, None, None),
            (2, 5, None),
        ],
        full_ordered=False,
    )

    # Descending sort puts NULL last in SQLite.
    label = "CaseF4-null-desc"
    names, rows, _ = h.run_query(
        conn, "from null_t\ngroup dept (sort {-id} | take 1)\n", label
    )
    expected = [(2, "A"), (10, "B"), (5, None)]
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        expected,
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[(1, 2, "A"), (1, 10, "B"), (1, 5, None)],
        full_ordered=False,
    )

    # Partial group shorter than take returns every original row with NULLs intact.
    label = "CaseF5-partial-take"
    names, rows, _ = h.run_query(
        conn, "from null_t\ngroup dept (sort id | take 5)\n", label
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        null_rows,
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[
            (1, None, "A"),
            (2, 1, "A"),
            (3, 2, "A"),
            (1, None, "B"),
            (2, 10, "B"),
            (1, None, None),
            (2, 5, None),
        ],
        full_ordered=False,
    )
    conn.close()


# ---------------------------------------------------------------------------
# Case G: multiple internal compute columns and follow-up operations
# ---------------------------------------------------------------------------
def check_multiple_helpers(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    sales_setup(conn)
    make_stage_view(h, conn, materialized=False)

    label = "CaseG1-multi-window"
    source = (
        "from stage\nsort id\n"
        "derive { rn = row_number this, prev = lag id, dbl = id * 2 }\n"
        "filter rn <= 2\nsort id\n"
    )
    names, rows, sql = h.run_query(conn, source, label)
    expected = [
        (1, "A", 1, None, 2),
        (2, "A", 2, 1, 4),
    ]
    assert_projection(
        names,
        rows,
        ["id", "dept", "rn", "prev", "dbl"],
        expected,
        label,
        ordered=True,
        expected_names=[
            "_mp_expr_0",
            "_mp_expr_1",
            "_mp_expr_2",
            "_mp_expr_0:1",
            "id",
            "dept",
            "rn",
            "prev",
            "dbl",
        ],
        expected_full_rows=[
            (1, None, 2, 1, 1, "A", 1, None, 2),
            (2, 1, 4, 2, 2, "A", 2, 1, 4),
        ],
        full_ordered=True,
    )
    require(
        sql.find("AS _mp_expr_0") < sql.find("AS _mp_expr_1") < sql.find("*\n  FROM"),
        f"[{label}] helper ordering not deterministic before wildcard:\n{sql}",
    )

    label = "CaseG2-partition-and-scalar"
    source = (
        "from stage\nderive { dbl = id * 2 }\n"
        "group dept (sort {-id} | derive { rn = row_number this })\n"
        "filter rn <= 1\n"
    )
    names, rows, _ = h.run_query(conn, source, label)
    expected = [(2, "A", 4, 1), (4, "B", 8, 1)]
    assert_projection(
        names,
        rows,
        ["id", "dept", "dbl", "rn"],
        expected,
        label,
        expected_names=[
            "_mp_expr_0",
            "_mp_expr_1",
            "_mp_expr_0:1",
            "id",
            "dept",
            "dbl",
            "rn",
        ],
    )
    conn.close()


# ---------------------------------------------------------------------------
# Case H: normal controls that must remain correct
# ---------------------------------------------------------------------------
def check_normal_controls(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    sales_setup(conn)

    label = "CaseH1-direct-table"
    names, rows, _ = h.run_query(
        conn, "from sales\ngroup dept (sort {-id} | take 1)\n", label
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (4, "B")],
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[(1, 2, "A"), (1, 4, "B")],
        full_ordered=False,
    )

    label = "CaseH2-single-pipeline"
    names, rows, _ = h.run_query(
        conn,
        "from sales\ngroup dept (sort id | take 2)\ngroup dept (sort {-id} | take 1)\n",
        label,
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (4, "B")],
        label,
        expected_names=["_mp_expr_1", "_mp_expr_0", "id", "dept"],
    )

    # Explicit projection before creating the view.
    sql_closed_first = h.compile_sqlite(
        "from sales\ngroup dept (sort id | take 2)\nselect { id, dept }\n",
        label="CaseH3-closed-first",
    )
    conn.execute("CREATE VIEW stage_closed1 AS " + sql_closed_first.strip().rstrip(";"))
    label = "CaseH3-closed-first"
    names, rows, _ = h.run_query(
        conn, "from stage_closed1\ngroup dept (sort {-id} | take 1)\n", label
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (4, "B")],
        label,
        expected_names=["_mp_expr_0", "id", "dept"],
        expected_full_rows=[(1, 2, "A"), (1, 4, "B")],
        full_ordered=False,
    )

    # Explicit projection on the second query.
    label = "CaseH4-closed-second"
    names, rows, _ = h.run_query(
        conn,
        "from sales\ngroup dept (sort id | take 2)\n"
        "group dept (sort {-id} | take 1)\nselect { id, dept }\n",
        label,
    )
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (4, "B")],
        label,
        expected_names=["id", "dept"],
        expected_full_rows=[(2, "A"), (4, "B")],
        full_ordered=False,
    )

    # Plain query with no helper columns at all.
    label = "CaseH5-no-helper"
    names, rows, sql = h.run_query(
        conn, "from sales\nfilter id > 1\nsort id\n", label
    )
    require("_mp_expr_" not in sql, f"[{label}] unexpected helper in SQL:\n{sql}")
    assert_projection(
        names,
        rows,
        ["id", "dept"],
        [(2, "A"), (3, "B"), (4, "B")],
        label,
        ordered=True,
        expected_names=["id", "dept"],
        expected_full_rows=[(2, "A"), (3, "B"), (4, "B")],
        full_ordered=True,
    )
    conn.close()


# ---------------------------------------------------------------------------
# Case I: explicit same-name reserved-prefix input fields + case folding
# ---------------------------------------------------------------------------
def check_explicit_reserved_fields(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    conn.execute(
        'CREATE TABLE weird (id INTEGER, dept TEXT, "_expr_0" INTEGER, '
        '"_expr_1" INTEGER, "_mp_expr_0" INTEGER, "_mp_expr_1" INTEGER)'
    )
    data = [
        (1, "A", 101, 102, 201, 202),
        (2, "A", 111, 112, 211, 212),
        (3, "B", 121, 122, 221, 222),
        (4, "B", 131, 132, 231, 232),
    ]
    conn.executemany("INSERT INTO weird VALUES (?,?,?,?,?,?)", data)

    # Explicit `_mp_expr_0` reference reserves that name; fresh helper uses `_mp_expr_1`,
    # and the pre-existing user `_mp_expr_1` is renamed `_mp_expr_1:1` by SQLite.
    for label, filter_col in [
        ("CaseI1-explicit-lower", "_mp_expr_0"),
        ("CaseI2-explicit-upper", "_MP_EXPR_0"),
    ]:
        source = (
            "from weird\nsort id\nderive { r = row_number this }\n"
            f"filter {filter_col} > 210\nsort id\n"
        )
        names, rows, sql = h.run_query(conn, source, label)
        require(
            "_mp_expr_1 AS r" in sql or "AS _mp_expr_1" in sql,
            f"[{label}] expected helper `_mp_expr_1` in:\n{sql}",
        )
        require(
            "AS _mp_expr_0" not in sql,
            f"[{label}] explicit `_mp_expr_0` was shadowed by helper:\n{sql}",
        )
        expected_full = [
            (2, 2, "A", 111, 112, 211, 212, 2),
            (3, 3, "B", 121, 122, 221, 222, 3),
            (4, 4, "B", 131, 132, 231, 232, 4),
        ]
        # Column order: helper `_mp_expr_1`, star columns (id, dept, _expr_0, _expr_1,
        # _mp_expr_0, _mp_expr_1:1), then `r`.
        expected_names = [
            "_mp_expr_1",
            "id",
            "dept",
            "_expr_0",
            "_expr_1",
            "_mp_expr_0",
            "_mp_expr_1:1",
            "r",
        ]
        require(
            names == expected_names,
            f"[{label}] metadata mismatch: expected {expected_names}, got {names}",
        )
        require(rows == expected_full, f"[{label}] rows mismatch: {rows}")

    # Unreferenced same-name user field: fresh helper legitimately owns `_mp_expr_0`;
    # SQLite renames the unknown historical user column to `_mp_expr_0:1` while keeping
    # all original values. Verify columns and values explicitly (acknowledged visibility
    # boundary, not silently dropped).
    label = "CaseI3-unreferenced-same-name"
    source = "from weird\ngroup dept (sort id | take 1)\n"
    names, rows, sql = h.run_query(conn, source, label)
    require(
        "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS _mp_expr_0" in sql,
        f"[{label}] missing fresh helper:\n{sql}",
    )
    expected_names = [
        "_mp_expr_0",
        "id",
        "dept",
        "_expr_0",
        "_expr_1",
        "_mp_expr_0:1",
        "_mp_expr_1",
    ]
    require(
        names == expected_names,
        f"[{label}] metadata mismatch: expected {expected_names}, got {names}",
    )
    expected_rows = [
        (1, 1, "A", 101, 102, 201, 202),
        (1, 3, "B", 121, 122, 221, 222),
    ]
    require(rows == expected_rows, f"[{label}] rows mismatch: {rows}")

    # Closed explicit selection of every reserved-prefix business column stays intact.
    label = "CaseI4-explicit-select"
    names, rows, _ = h.run_query(
        conn,
        "from weird\nselect { id, _expr_0, _expr_1, _mp_expr_0, _mp_expr_1 }\n",
        label,
    )
    require(
        names == ["id", "_expr_0", "_expr_1", "_mp_expr_0", "_mp_expr_1"],
        f"[{label}] metadata mismatch: {names}",
    )
    require(
        rows == [(r[0], r[2], r[3], r[4], r[5]) for r in data],
        f"[{label}] rows mismatch: {rows}",
    )

    # Explicit reference to a historical MoonPRQL helper column from a prior VIEW.
    conn2 = sqlite3.connect(":memory:")
    sales_setup(conn2)
    make_stage_view(h, conn2, materialized=False)
    label = "CaseI5-stage-explicit-old-helper"
    names, rows, sql = h.run_query(
        conn2,
        "from stage\nsort id\nderive { x = _mp_expr_0 }\nfilter _mp_expr_0 == 1\n",
        label,
    )
    require(
        "_mp_expr_0 AS x" in sql,
        f"[{label}] explicit helper reference was renamed:\n{sql}",
    )
    assert_projection(
        names,
        rows,
        ["id", "dept", "x"],
        [(1, "A", 1), (3, "B", 1)],
        label,
        ordered=True,
        expected_names=["_mp_expr_0", "id", "dept", "x"],
        expected_full_rows=[(1, 1, "A", 1), (1, 3, "B", 1)],
        full_ordered=True,
    )
    conn.close()
    conn2.close()


# ---------------------------------------------------------------------------
# Case J: qualified single-table wildcard (`e.*`) in a multi-table JOIN + metadata
# ---------------------------------------------------------------------------
def check_join_wildcard(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    conn.executescript(
        """
        CREATE TABLE employees (id INTEGER, dept_id INTEGER, salary INTEGER);
        CREATE TABLE departments (id INTEGER, name TEXT);
        INSERT INTO employees VALUES (1, 10, 100), (2, 10, 200), (3, 20, 150), (4, 20, 300);
        INSERT INTO departments VALUES (10, 'eng'), (20, 'ops');
        """
    )
    label = "CaseJ1-join-wildcard"
    source = (
        "from e=employees | join d=departments (e.dept_id == d.id) "
        "| group d.name (sort {-e.salary, e.id} | take 1) | select { e.* }"
    )
    names, rows, sql = h.run_query(conn, source, label)
    assert_projection(
        names,
        rows,
        ["id", "dept_id", "salary"],
        [(2, 10, 200), (4, 20, 300)],
        label,
        expected_names=["_mp_expr_0", "id", "dept_id", "salary"],
    )
    conn.execute("CREATE VIEW emp_stage AS " + sql.strip().rstrip(";"))

    label = "CaseJ2-join-wildcard-chain"
    names, rows, _ = h.run_query(
        conn,
        "from emp_stage\ngroup dept_id (sort {-salary, id} | take 1)\n",
        label,
    )
    assert_projection(
        names,
        rows,
        ["id", "dept_id", "salary"],
        [(2, 10, 200), (4, 20, 300)],
        label,
        expected_names=["_mp_expr_0", "_mp_expr_0:1", "id", "dept_id", "salary"],
        expected_full_rows=[(1, 1, 2, 10, 200), (1, 1, 4, 20, 300)],
        full_ordered=False,
    )
    conn.close()


# ---------------------------------------------------------------------------
# Round 2 helpers: build a relation whose open-`*` output exposes both
# `_mp_expr_0` and the SQLite-renamed `_mp_expr_0:1` via real compilation.
# ---------------------------------------------------------------------------
def make_two_helper_relation(
    h: Harness,
    conn: sqlite3.Connection,
    n: int,
    materialized: bool,
    label_prefix: str,
) -> tuple[str, str]:
    conn.execute("CREATE TABLE t (id INTEGER, dept TEXT)")
    conn.executemany("INSERT INTO t VALUES (?, ?)", [(i, "A") for i in range(1, n + 1)])
    q1 = f"from t\ngroup dept (sort id | take {n})\n"
    q2 = f"from v\ngroup dept (sort {{-id}} | take {n})\n"
    sql1 = h.compile_sqlite(q1, label=f"{label_prefix}-q1")
    conn.execute("CREATE VIEW v AS " + sql1.strip().rstrip(";"))
    sql2 = h.compile_sqlite(q2, label=f"{label_prefix}-q2")
    kind = "CREATE TABLE" if materialized else "CREATE VIEW"
    conn.execute(f"{kind} w AS " + sql2.strip().rstrip(";"))
    return q1, q2


def check_case_k_suffix_matrix(h: Harness) -> None:
    for n in (3, 5, 8):
        for materialized in (False, True):
            for field in ("_mp_expr_0:1", "_MP_EXPR_0:1"):
                kind = "CTAS" if materialized else "VIEW"
                prefix = f"CaseK-n{n}-{kind}-{'upper' if field.startswith('_M') else 'lower'}"
                conn = sqlite3.connect(":memory:")
                make_two_helper_relation(h, conn, n, materialized, prefix)

                # Verify the intermediate relation really carries both helpers with
                # independent reference ranks: desc rank = n+1-i, asc rank = i.
                w_names, w_rows = h.query(
                    conn,
                    'SELECT id, "_mp_expr_0", "_mp_expr_0:1" FROM w ORDER BY id',
                    label=f"{prefix}-w-check",
                )
                require(
                    w_names == ["id", "_mp_expr_0", "_mp_expr_0:1"],
                    f"[{prefix}] w column check mismatch: {w_names}",
                )
                require(
                    w_rows == [(i, n + 1 - i, i) for i in range(1, n + 1)],
                    f"[{prefix}] w historical rank mismatch:\n"
                    f"  expected={[(i, n + 1 - i, i) for i in range(1, n + 1)]}\n"
                    f"  got     ={w_rows}",
                )
                full_names, full_rows = h.query(
                    conn, "SELECT * FROM w", label=f"{prefix}-w-full"
                )
                require(
                    full_names == ["_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
                    f"[{prefix}] w full metadata mismatch: {full_names}",
                )
                require(
                    Counter(full_rows)
                    == Counter((n + 1 - i, i, i, "A") for i in range(1, n + 1)),
                    f"[{prefix}] w full rows mismatch: {full_rows}",
                )

                q3 = f"from w\ngroup dept (sort id | take 2)\nfilter `{field}` == 1\n"
                sql3 = h.compile_sqlite(q3, label=f"{prefix}-q3")
                require(
                    "AS _mp_expr_1," in sql3,
                    f"[{prefix}] fresh helper should be `_mp_expr_1` (family root "
                    f"`_mp_expr_0` protected by `{field}`):\n{sql3}",
                )
                require(
                    "AS _mp_expr_0," not in sql3,
                    f"[{prefix}] fresh helper reused protected family root:\n{sql3}",
                )
                names3, rows3 = h.query(conn, sql3, label=f"{prefix}-q3-output")
                assert_projection(
                    names3,
                    rows3,
                    ["id", "dept"],
                    [(1, "A")],
                    f"{prefix}-q3-output",
                    expected_names=["_mp_expr_1", "_mp_expr_0", "_mp_expr_0:1", "id", "dept"],
                    expected_full_rows=[(1, n, 1, 1, "A")],
                )
                conn.close()


def check_case_l_deep_suffix(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    n = 5
    conn.execute("CREATE TABLE t (id INTEGER, dept TEXT)")
    conn.executemany("INSERT INTO t VALUES (?, ?)", [(i, "A") for i in range(1, n + 1)])

    sql1 = h.compile_sqlite(f"from t\ngroup dept (sort id | take {n})\n", label="CaseL-q1")
    conn.execute("CREATE VIEW v1 AS " + sql1.strip().rstrip(";"))
    sql2 = h.compile_sqlite(
        f"from v1\ngroup dept (sort {{-id}} | take {n})\n", label="CaseL-q2"
    )
    conn.execute("CREATE VIEW v2 AS " + sql2.strip().rstrip(";"))
    sql3 = h.compile_sqlite(
        f"from v2\ngroup dept (sort id | take {n})\n", label="CaseL-q3"
    )
    conn.execute("CREATE VIEW v3 AS " + sql3.strip().rstrip(";"))

    v3_names, v3_rows = h.query(conn, "SELECT * FROM v3", label="CaseL-v3-full")
    require(
        v3_names == ["_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2", "id", "dept"],
        f"[CaseL-v3] metadata mismatch: {v3_names}",
    )
    require(
        Counter(v3_rows)
        == Counter((i, n + 1 - i, i, i, "A") for i in range(1, n + 1)),
        f"[CaseL-v3] rows mismatch: {v3_rows}",
    )
    sel_names, sel_rows = h.query(
        conn,
        'SELECT id, "_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2" FROM v3 ORDER BY id',
        label="CaseL-v3-check",
    )
    require(
        sel_names == ["id", "_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2"],
        f"[CaseL-v3] select metadata mismatch: {sel_names}",
    )
    require(
        sel_rows == [(i, i, n + 1 - i, i) for i in range(1, n + 1)],
        f"[CaseL-v3] historical rank mapping mismatch: {sel_rows}",
    )

    # New helper on v3 must skip protected root `_mp_expr_0` and use `_mp_expr_1`.
    q4 = (
        f"from v3\ngroup dept (sort {{-id}} | take 4)\n"
        "filter `_mp_expr_0:2` == 2\n"
    )
    sql4 = h.compile_sqlite(q4, label="CaseL-q4")
    require(
        "AS _mp_expr_1," in sql4,
        f"[CaseL-q4] expected fresh helper `_mp_expr_1`:\n{sql4}",
    )
    require(
        "AS _mp_expr_0," not in sql4,
        f"[CaseL-q4] fresh helper reused protected root `_mp_expr_0`:\n{sql4}",
    )
    names4, rows4 = h.query(conn, sql4, label="CaseL-q4-output")
    expected_names4 = [
        "_mp_expr_1",
        "_mp_expr_0",
        "_mp_expr_0:1",
        "_mp_expr_0:2",
        "id",
        "dept",
    ]
    assert_projection(
        names4,
        rows4,
        ["id", "dept"],
        [(2, "A")],
        "CaseL-q4-output",
        expected_names=expected_names4,
        expected_full_rows=[(4, 2, 4, 2, 2, "A")],
    )
    # Materialize the result as a VIEW and re-read it to prove stage isolation.
    conn.execute("CREATE VIEW v4 AS " + sql4.strip().rstrip(";"))
    names4v, rows4v = h.query(conn, "SELECT * FROM v4", label="CaseL-v4-reload")
    assert_projection(
        names4v,
        rows4v,
        ["id", "dept"],
        [(2, "A")],
        "CaseL-v4-reload",
        expected_names=expected_names4,
        expected_full_rows=[(4, 2, 4, 2, 2, "A")],
    )

    # derive: restores the deeper historical field as `hist` without re-aliasing helpers.
    q_derive = "from v3\nderive { hist = `_mp_expr_0:2` }\n"
    names_d, rows_d, _ = h.run_query(conn, q_derive, "CaseL-derive")
    assert_projection(
        names_d,
        rows_d,
        ["id", "dept", "hist"],
        [(i, "A", i) for i in range(1, n + 1)],
        "CaseL-derive",
        expected_names=[
            "_mp_expr_0",
            "_mp_expr_0:1",
            "_mp_expr_0:2",
            "id",
            "dept",
            "hist",
        ],
        expected_full_rows=[
            (i, n + 1 - i, i, i, "A", i) for i in range(1, n + 1)
        ],
        full_ordered=False,
    )

    # filter on the deeper historical field alone.
    q_filter = "from v3\nfilter `_mp_expr_0:2` == 2\n"
    names_f, rows_f, _ = h.run_query(conn, q_filter, "CaseL-filter")
    assert_projection(
        names_f,
        rows_f,
        ["id", "dept"],
        [(2, "A")],
        "CaseL-filter",
        expected_names=["_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2", "id", "dept"],
        expected_full_rows=[(2, 4, 2, 2, "A")],
    )

    # sort by the deeper historical field in descending order.
    q_sort = "from v3\nsort {-`_mp_expr_0:2`}\n"
    names_s, rows_s, _ = h.run_query(conn, q_sort, "CaseL-sort")
    assert_projection(
        names_s,
        rows_s,
        ["id", "dept"],
        [(i, "A") for i in range(n, 0, -1)],
        "CaseL-sort",
        ordered=True,
        expected_names=["_mp_expr_0", "_mp_expr_0:1", "_mp_expr_0:2", "id", "dept"],
        expected_full_rows=[
            (i, n + 1 - i, i, i, "A") for i in range(n, 0, -1)
        ],
        full_ordered=True,
    )
    conn.close()


def check_case_n_derive_historical(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    n = 3
    make_two_helper_relation(h, conn, n, False, "CaseN")
    q = (
        "from w\ngroup dept (sort id | take 2)\n"
        "derive { orig = `_mp_expr_0:1` }\n"
    )
    names, rows, sql = h.run_query(conn, q, "CaseN")
    require(
        "AS _mp_expr_1," in sql,
        f"[CaseN] expected fresh helper `_mp_expr_1`:\n{sql}",
    )
    require(
        '"_mp_expr_0:1" AS orig' in sql,
        f"[CaseN] explicit historical field not projected as orig:\n{sql}",
    )
    assert_projection(
        names,
        rows,
        ["id", "dept", "orig"],
        [(1, "A", 1), (2, "A", 2)],
        "CaseN",
        expected_names=[
            "_mp_expr_1",
            "_mp_expr_0",
            "_mp_expr_0:1",
            "id",
            "dept",
            "orig",
        ],
        expected_full_rows=[(1, 3, 1, 1, "A", 1), (2, 2, 2, 2, "A", 2)],
        full_ordered=False,
    )
    conn.close()


def check_case_o_window_historical_filter(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    n = 3
    make_two_helper_relation(h, conn, n, False, "CaseO")
    q = (
        "from w\nsort id\nderive { n = row_number this }\n"
        "filter n == 1 && `_mp_expr_0:1` == 1\n"
    )
    names, rows, sql = h.run_query(conn, q, "CaseO")
    require(
        "AS _mp_expr_1," in sql,
        f"[CaseO] expected fresh helper `_mp_expr_1`:\n{sql}",
    )
    require(
        '"`_mp_expr_0:1`"' not in sql and '"_mp_expr_0:1" = 1' in sql,
        f"[CaseO] historical filter reference changed:\n{sql}",
    )
    assert_projection(
        names,
        rows,
        ["id", "dept", "n"],
        [(1, "A", 1)],
        "CaseO",
        ordered=True,
        expected_names=[
            "_mp_expr_1",
            "_mp_expr_0",
            "_mp_expr_0:1",
            "id",
            "dept",
            "n",
        ],
        expected_full_rows=[(1, 3, 1, 1, "A", 1)],
        full_ordered=True,
    )
    conn.close()


def check_case_m_multiple_families(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    n = 3
    conn.execute("CREATE TABLE t (id INTEGER, dept TEXT)")
    conn.executemany("INSERT INTO t VALUES (?, ?)", [(i, "A") for i in range(1, n + 1)])
    q1 = (
        "from t\nsort id\nderive { a = row_number this, b = rank this }\n"
        "filter a <= 3\n"
    )
    sql1 = h.compile_sqlite(q1, label="CaseM-q1")
    conn.execute("CREATE VIEW m1 AS " + sql1.strip().rstrip(";"))
    m1_names, m1_rows = h.query(conn, "SELECT * FROM m1", label="CaseM-m1-full")
    require(
        m1_names == ["_mp_expr_0", "_mp_expr_1", "id", "dept", "a", "b"],
        f"[CaseM-m1] metadata mismatch: {m1_names}",
    )
    require(
        Counter(m1_rows)
        == Counter((i, i, i, "A", i, i) for i in range(1, n + 1)),
        f"[CaseM-m1] rows mismatch: {m1_rows}",
    )

    q2 = (
        "from m1\nsort {-id}\nderive { c = row_number this, d = rank this }\n"
        "filter c <= 3\n"
    )
    sql2 = h.compile_sqlite(q2, label="CaseM-q2")
    conn.execute("CREATE VIEW m2 AS " + sql2.strip().rstrip(";"))
    m2_names, m2_rows = h.query(conn, "SELECT * FROM m2", label="CaseM-m2-full")
    expected_m2_names = [
        "_mp_expr_0",
        "_mp_expr_1",
        "_mp_expr_0:1",
        "_mp_expr_1:1",
        "id",
        "dept",
        "a",
        "b",
        "c",
        "d",
    ]
    require(m2_names == expected_m2_names, f"[CaseM-m2] metadata mismatch: {m2_names}")
    expected_m2_rows = []
    for i in range(1, n + 1):
        desc_rank = n + 1 - i
        expected_m2_rows.append((desc_rank, desc_rank, i, i, i, "A", i, i, desc_rank, desc_rank))
    require(
        Counter(m2_rows) == Counter(expected_m2_rows),
        f"[CaseM-m2] rows mismatch:\n  expected={expected_m2_rows}\n  got     ={m2_rows}",
    )

    # Only first family referenced: root `_mp_expr_0` skipped, fresh helper takes
    # `_mp_expr_1` (unreferenced family 1 may legally shift).
    q_first = (
        "from m2\ngroup dept (sort id | take 3)\nfilter `_mp_expr_0:1` == 1\n"
    )
    names_f, rows_f, sql_f = h.run_query(conn, q_first, "CaseM-first-family")
    require(
        "AS _mp_expr_1," in sql_f and "AS _mp_expr_0," not in sql_f,
        f"[CaseM-first-family] fresh helper alias unexpected:\n{sql_f}",
    )
    require(
        names_f
        == [
            "_mp_expr_1",
            "_mp_expr_0",
            "_mp_expr_1:1",
            "_mp_expr_0:1",
            "_mp_expr_1:2",
            "id",
            "dept",
            "a",
            "b",
            "c",
            "d",
        ],
        f"[CaseM-first-family] metadata mismatch: {names_f}",
    )
    require(
        len(rows_f) == 1 and rows_f[0][names_f.index("id")] == 1,
        f"[CaseM-first-family] expected single id=1 row, got {rows_f}",
    )
    require(
        rows_f[0][names_f.index("_mp_expr_0:1")] == 1,
        f"[CaseM-first-family] referenced historical value changed: {rows_f}",
    )

    # Only second family referenced: root `_mp_expr_1` skipped, fresh helper takes
    # `_mp_expr_0` (unreferenced family 0 may legally shift).
    q_second = (
        "from m2\ngroup dept (sort id | take 3)\nfilter `_mp_expr_1:1` == 1\n"
    )
    names_s, rows_s, sql_s = h.run_query(conn, q_second, "CaseM-second-family")
    require(
        "AS _mp_expr_0," in sql_s and "AS _mp_expr_1," not in sql_s,
        f"[CaseM-second-family] fresh helper alias unexpected:\n{sql_s}",
    )
    require(
        names_s
        == [
            "_mp_expr_0",
            "_mp_expr_0:1",
            "_mp_expr_1",
            "_mp_expr_0:2",
            "_mp_expr_1:1",
            "id",
            "dept",
            "a",
            "b",
            "c",
            "d",
        ],
        f"[CaseM-second-family] metadata mismatch: {names_s}",
    )
    require(
        len(rows_s) == 1 and rows_s[0][names_s.index("id")] == 1,
        f"[CaseM-second-family] expected single id=1 row, got {rows_s}",
    )
    require(
        rows_s[0][names_s.index("_mp_expr_1:1")] == 1,
        f"[CaseM-second-family] referenced historical value changed: {rows_s}",
    )

    # Both families referenced: roots 0 and 1 reserved, fresh helper takes `_mp_expr_2`.
    q_both = (
        "from m2\ngroup dept (sort id | take 3)\n"
        "filter `_mp_expr_0:1` == 1 && `_mp_expr_1:1` == 1\n"
    )
    names_b, rows_b, sql_b = h.run_query(conn, q_both, "CaseM-both-families")
    require(
        "AS _mp_expr_2," in sql_b and "AS _mp_expr_0," not in sql_b and "AS _mp_expr_1," not in sql_b,
        f"[CaseM-both-families] fresh helper alias unexpected:\n{sql_b}",
    )
    assert_projection(
        names_b,
        rows_b,
        ["id", "dept", "a", "b", "c", "d"],
        [(1, "A", 1, 1, 3, 3)],
        "CaseM-both-families",
        expected_names=[
            "_mp_expr_2",
            "_mp_expr_0",
            "_mp_expr_1",
            "_mp_expr_0:1",
            "_mp_expr_1:1",
            "id",
            "dept",
            "a",
            "b",
            "c",
            "d",
        ],
        expected_full_rows=[(1, 3, 3, 1, 1, 1, "A", 1, 1, 3, 3)],
    )

    # Two fresh helpers allocated simultaneously with both families protected.
    q_two = (
        "from m2\nsort id\nderive { p = row_number this, q = rank this }\n"
        "filter `_mp_expr_0:1` == 1 && `_mp_expr_1:1` == 1\nfilter p <= 2\n"
    )
    names_t, rows_t, sql_t = h.run_query(conn, q_two, "CaseM-two-new-helpers")
    require(
        "AS _mp_expr_2," in sql_t and "AS _mp_expr_3," in sql_t,
        f"[CaseM-two-new-helpers] expected helpers `_mp_expr_2`/`_mp_expr_3`:\n{sql_t}",
    )
    assert_projection(
        names_t,
        rows_t,
        ["id", "dept", "a", "b", "c", "d", "p", "q"],
        [(1, "A", 1, 1, 3, 3, 1, 1)],
        "CaseM-two-new-helpers",
        ordered=True,
        expected_names=[
            "_mp_expr_2",
            "_mp_expr_3",
            "_mp_expr_0",
            "_mp_expr_1",
            "_mp_expr_0:1",
            "_mp_expr_1:1",
            "id",
            "dept",
            "a",
            "b",
            "c",
            "d",
            "p",
            "q",
        ],
        expected_full_rows=[(1, 1, 3, 3, 1, 1, 1, "A", 1, 1, 3, 3, 1, 1)],
        full_ordered=True,
    )
    conn.close()


def check_case_p_colon_business_fields(h: Harness) -> None:
    conn = sqlite3.connect(":memory:")
    conn.executescript(
        """
        CREATE TABLE business_data (
          id INTEGER,
          dept TEXT,
          "price:usd" INTEGER,
          "business:1" INTEGER
        );
        INSERT INTO business_data VALUES
          (1, 'A', 10, 100),
          (2, 'A', 20, 200),
          (3, 'B', 30, 300);
        """
    )
    require(
        not is_helper_physical_name("price:usd")
        and not is_helper_physical_name("business:1")
        and not is_helper_physical_name("unexpected:column"),
        "arbitrary colon-containing business fields must not match helper shape",
    )
    label = "CaseP1-colon-fields-group-take"
    names, rows, sql = h.run_query(
        conn,
        "from business_data\ngroup dept (sort id | take 1)\n",
        label,
    )
    require(
        "AS _mp_expr_0," in sql,
        f"[{label}] colon business fields must not shift helper numbering:\n{sql}",
    )
    assert_projection(
        names,
        rows,
        ["id", "dept", "price:usd", "business:1"],
        [(1, "A", 10, 100), (3, "B", 30, 300)],
        label,
        expected_names=[
            "_mp_expr_0",
            "id",
            "dept",
            "price:usd",
            "business:1",
        ],
        expected_full_rows=[(1, 1, "A", 10, 100), (1, 3, "B", 30, 300)],
        full_ordered=False,
    )

    label = "CaseP2-colon-fields-filter"
    names, rows, sql = h.run_query(
        conn,
        "from business_data\nfilter `price:usd` > 15\n",
        label,
    )
    require("_mp_expr_" not in sql, f"[{label}] unexpected helper:\n{sql}")
    assert_projection(
        names,
        rows,
        ["id", "dept", "price:usd", "business:1"],
        [(2, "A", 20, 200), (3, "B", 30, 300)],
        label,
        expected_names=["id", "dept", "price:usd", "business:1"],
        expected_full_rows=[(2, "A", 20, 200), (3, "B", 30, 300)],
        full_ordered=False,
    )
    conn.close()


# ---------------------------------------------------------------------------
# Compile-only dialect/shape controls (not runtime database execution)
# ---------------------------------------------------------------------------
def check_compile_controls(h: Harness) -> None:
    sq = "sql.sqlite"
    # Direct explicit roots / prefix fields still compile with protected helper names.
    sql_expr = h.compile_sqlite(
        "from weird\nderive { r = row_number this }\nfilter _expr_0 > 0\nsort id\n",
        label="CaseQ-expr-root",
    )
    require(
        "AS _mp_expr_0," in sql_expr,
        f"[CaseQ-expr-root] `_expr_0` must not reserve `_mp_expr_0`:\n{sql_expr}",
    )

    # Non-SQLite targets must not pick up the SQLite family-root reservation.
    for dialect, label in [
        ("sql.generic", "CaseQ-generic"),
        ("sql.postgres", "CaseQ-postgres"),
    ]:
        sql = h.compile_source(
            "from t\nfilter `_mp_expr_0:1` == 1\ngroup dept (sort id | take 2)\n",
            dialect=dialect,
            label=label,
        )
        require(
            "AS _mp_expr_0" in sql and "AS _mp_expr_1," not in sql,
            f"[{label}] non-SQLite dialect changed helper allocation:\n{sql}",
        )
        require(
            "*,\n    ROW_NUMBER()" in sql,
            f"[{label}] non-SQLite projection order changed:\n{sql}",
        )

    # PostgreSQL DISTINCT ON and QUALIFY paths remain intact.
    pg = h.compile_source(
        "from sales | group dept (sort {-amount, id} | take 1)",
        dialect="sql.postgres",
        label="CaseQ-pg-distinct-on",
    )
    require(
        "DISTINCT ON (dept)" in pg and "_mp_expr_0" not in pg,
        f"[CaseQ-pg-distinct-on] PostgreSQL path changed:\n{pg}",
    )
    for dialect in ("sql.duckdb", "sql.bigquery", "sql.snowflake"):
        sql = h.compile_source(
            "from t | group dept (sort id | take 2)",
            dialect=dialect,
            label=f"CaseQ-qualify-{dialect}",
        )
        require(
            "QUALIFY" in sql and "_mp_expr_0" not in sql,
            f"[CaseQ-qualify-{dialect}] QUALIFY path changed:\n{sql}",
        )

    # Determinism of the new suffix-protected path under SQLite.
    src = (
        "from w\ngroup dept (sort id | take 2)\n"
        "filter `_mp_expr_0:1` == 1\n"
    )
    require(
        h.compile_source(src, dialect=sq, label="CaseQ-det-1")
        == h.compile_source(src, dialect=sq, label="CaseQ-det-2"),
        "[CaseQ-determinism] repeated compilation differed",
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--bin",
        default=None,
        help="Path to built MoonPRQL CLI (default: MOONPRQL_BIN or _build/cli-stage/moonprql)",
    )
    parser.add_argument("-v", "--verbose", action="store_true", help="Print SQL, columns, and rows")
    args = parser.parse_args()

    try:
        bin_path = resolve_bin(args.bin)
        h = Harness(bin_path, verbose=args.verbose)
        print(f"MoonPRQL CLI: {bin_path}")
        print(f"SQLite library: {sqlite3.sqlite_version}")

        h.metadata.clear()
        check_checker_negative_validation()
        print("PASS checker negative validation")
        check_cross_relation(h, materialized=False)
        print("PASS Case A/B (cross-VIEW)")
        check_cross_relation(h, materialized=True)
        print("PASS Case C (cross-CTAS)")
        check_four_stage_chain(h)
        print("PASS Case D (four-stage independent compile chain)")
        check_duplicates(h)
        print("PASS Case E (duplicates / multiplicity)")
        check_nulls_and_empty(h)
        print("PASS Case F (NULL / empty / short groups)")
        check_multiple_helpers(h)
        print("PASS Case G (multiple internal helpers)")
        check_normal_controls(h)
        print("PASS Case H (normal controls)")
        check_explicit_reserved_fields(h)
        print("PASS Case I (explicit reserved-prefix fields / case folding)")
        check_join_wildcard(h)
        print("PASS Case J (qualified JOIN wildcard + metadata)")
        check_case_k_suffix_matrix(h)
        print("PASS Case K (12 historical `:1` suffix variants: VIEW/CTAS/lower/upper/3-5-8 rows)")
        check_case_l_deep_suffix(h)
        print("PASS Case L (deeper `:2` suffix, derive/filter/sort/VIEW reload)")
        check_case_n_derive_historical(h)
        print("PASS Case N (derive historical suffix field values)")
        check_case_o_window_historical_filter(h)
        print("PASS Case O (ordinary window + historical suffix filter)")
        check_case_m_multiple_families(h)
        print("PASS Case M (multiple helper name families)")
        check_case_p_colon_business_fields(h)
        print("PASS Case P (ordinary colon-containing business fields)")
        check_compile_controls(h)
        print("PASS Case Q (compile-only normal/dialect controls)")

        print("\nObserved output metadata (description order, exact names):")
        for label, names in h.metadata:
            if label.endswith("-reference"):
                continue
            print(f"  {label}: {names}")
        print("\nAll SQLite helper-isolation checks passed.")
        return 0
    except CheckFailure as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    except Exception as exc:  # pragma: no cover - unexpected harness condition
        print(f"ERROR: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
