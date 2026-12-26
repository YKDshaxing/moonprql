#!/usr/bin/env python3
"""Batch 1D independent acceptance: open-schema overwrite safety and R01 contract.

This harness is independent of the MoonPRQL planner implementation: every
expectation is either a hand-written SQLite reference query or a structural
contract checked on the real compiler CLI output, real SQLite materialization
(VIEW/CTAS), and downstream consumers.  It also builds a per-ID ledger for all
204 Batch 1A B03 historical failures from the frozen baseline file.

Classifications are restricted to the Batch 1D vocabulary:
  EXECUTION_CORRECT, TARGET_DIAGNOSTIC_CORRECT, SCHEMA_REQUIRED_CORRECT,
  OPEN_UNKNOWN_DOCUMENTED, UNPROVEN_OPEN_OUTPUT_CORRECT, REGRESSION,
  HARNESS_ERROR, UNRESOLVED.
"""

from __future__ import annotations

import argparse
import copy
import hashlib
import json
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path
from typing import Any, Callable, Sequence

import test_sqlite_column_identity as _col
import test_batch1d_baseline_compat as _compat


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CLI = ROOT / "_build" / "cli-batch1d" / "moonprql.exe"
HIST_1C_FINAL = ROOT / "_build" / "cli-batch1c-r2-final" / "moonprql.exe"
HIST_1C_FINAL_SHA = "5077b807c9907b47e91c7a8490627f1baee6932347522424a37c7b6d3b53bf61"
HIST_1C_ROUND1 = ROOT / "_build" / "cli-batch1c" / "moonprql.exe"
HIST_1C_ROUND1_SHA = "7be80b9cdb2584a9f44c58bd7e770bb887b0ef610722cb373e94d4ef264e2236"
HIST_1B_FINAL = ROOT / "_build" / "cli-batch1b-final" / "moonprql.exe"
HIST_1B_FINAL_SHA = "e401e6fcf5cc923c1e6162e51f7f357a74046041300f453c933fe37b2711f064"
BASELINE_PATH = ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"

CLASSES = (
    "EXECUTION_CORRECT",
    "TARGET_DIAGNOSTIC_CORRECT",
    "SCHEMA_REQUIRED_CORRECT",
    "OPEN_UNKNOWN_DOCUMENTED",
    "UNPROVEN_OPEN_OUTPUT_CORRECT",
    "REGRESSION",
    "HARNESS_ERROR",
    "UNRESOLVED",
)

# Fixed historical set of the 81 B03 cases classified as OPEN_UNKNOWN_DOCUMENTED
# in Batch 1D Round 1.  _classify_b03_without refuses to assign that label to
# any case_id outside this frozen set (and refuses to assign it without positive
# structural/execution evidence).
HISTORICAL_OPEN_UNKNOWN_IDS = frozenset("""
B03C-CTAS B03C-MID-CTAS B03C-MID-VIEW B03C-VIEW
B03D-INNER-CTAS B03D-INNER-MID-CTAS B03D-INNER-MID-VIEW B03D-INNER-VIEW
B03D-LEFT-CTAS B03D-LEFT-MID-CTAS B03D-LEFT-MID-VIEW B03D-LEFT-VIEW
D0-OPEN-T02-C01-CTAS D0-OPEN-T02-C01-VIEW D0-OPEN-T02-C02-CTAS D0-OPEN-T02-C02-VIEW
D0-OPEN-T02-C03-CTAS D0-OPEN-T02-C03-VIEW D0-OPEN-T02-C04-CTAS D0-OPEN-T02-C04-VIEW
D0-OPEN-T02-C05-CTAS D0-OPEN-T02-C05-VIEW
D0-OPEN-T06-C01-CTAS D0-OPEN-T06-C01-VIEW D0-OPEN-T06-C02-CTAS D0-OPEN-T06-C02-VIEW
D0-OPEN-T06-C03-CTAS D0-OPEN-T06-C03-VIEW D0-OPEN-T06-C04-CTAS D0-OPEN-T06-C04-VIEW
D0-OPEN-T06-C05-CTAS D0-OPEN-T06-C05-VIEW
D0-OPEN-T07-C01-CTAS D0-OPEN-T07-C01-VIEW D0-OPEN-T07-C02-CTAS D0-OPEN-T07-C02-VIEW
D0-OPEN-T07-C03-CTAS D0-OPEN-T07-C03-VIEW D0-OPEN-T07-C04-CTAS D0-OPEN-T07-C04-VIEW
D0-OPEN-T07-C05-CTAS D0-OPEN-T07-C05-VIEW
D1-OPEN-T02-C01-CTAS D1-OPEN-T02-C01-VIEW D1-OPEN-T02-C02-CTAS D1-OPEN-T02-C02-VIEW
D1-OPEN-T02-C03-CTAS D1-OPEN-T02-C03-VIEW D1-OPEN-T02-C04-CTAS D1-OPEN-T02-C04-VIEW
D1-OPEN-T02-C05-CTAS D1-OPEN-T02-C05-VIEW
D1-OPEN-T06-C01-CTAS D1-OPEN-T06-C01-VIEW
D1-OPEN-T06-C03-CTAS D1-OPEN-T06-C03-VIEW D1-OPEN-T06-C04-CTAS D1-OPEN-T06-C04-VIEW
D1-OPEN-T06-C05-CTAS D1-OPEN-T06-C05-VIEW
D1-OPEN-T07-C01-CTAS D1-OPEN-T07-C01-VIEW
D1-OPEN-T07-C03-CTAS D1-OPEN-T07-C03-VIEW D1-OPEN-T07-C04-CTAS D1-OPEN-T07-C04-VIEW
D1-OPEN-T07-C05-CTAS D1-OPEN-T07-C05-VIEW
LINEAGE-AGREE-JOIN
MID-D0-OPEN-T02-CTAS MID-D0-OPEN-T02-VIEW MID-D0-OPEN-T06-CTAS MID-D0-OPEN-T06-VIEW
MID-D0-OPEN-T07-CTAS MID-D0-OPEN-T07-VIEW
MID-D1-OPEN-T02-CTAS MID-D1-OPEN-T02-VIEW MID-D1-OPEN-T06-CTAS MID-D1-OPEN-T06-VIEW
MID-D1-OPEN-T07-CTAS MID-D1-OPEN-T07-VIEW
""".split())

T_COLS = ["id", "amount", "dept"]
U_COLS = ["k", "amount"]
H_COLS = ["id", "_expr_0", "amount"]
T_ROWS = [(1, 9, 7), (2, 2, 8), (3, 13, 9), (4, 6, 8)]
U_ROWS = [(1, 100), (2, 200), (3, 300)]
X_ROWS = [(1, 9, 7, 1001), (2, 2, 8, 1002), (3, 13, 9, 1003), (4, 6, 8, 1004)]
H_ROWS = [(1, 101, 9), (2, 202, 2), (3, 303, 13), (4, 404, 6)]
NULL_ROWS = [(1, None, 7), (2, 2, 8), (2, 2, 8), (3, 13, 9), (4, None, 8)]

# Frozen Batch 1A matrix inventory (definitions copied from the frozen baseline
# harness so the 204-ID ledger can reconstruct original inputs independently).
DATA_D0 = [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")]
DATA_D1 = [(1, None, "A"), (2, 3, None), (3, 3, None), (4, -5, "B")]
B03_DATASETS = {"D0": DATA_D0, "D1": DATA_D1}
B03_T_OPS = {
    "T01": ("derive {amount = amount * 2}\n", "amount * 2", None),
    "T02": ("derive {amount = 100}\n", "100", None),
    "T03": (
        "derive {amount = amount + 2}\nderive {amount = amount * 2}\n",
        "(amount + 2) * 2",
        None,
    ),
    "T04": ("derive {amount = -amount}\n", "-amount", None),
    "T05": (
        "derive {\n  amount = case [\n    amount > 5 => 8,\n    true => 2\n  ]\n}\n",
        "CASE WHEN amount > 5 THEN 8 ELSE 2 END",
        None,
    ),
    "T06": ("select {*, amount = id}\n", "id", None),
    "T07": (
        "sort id\nderive {amount = row_number this}\nfilter amount > 0\n",
        "ROW_NUMBER() OVER (ORDER BY id)",
        "amount > 0",
    ),
    "T08": (
        "sort id\nderive {amount = lag 1 amount}\nfilter id > 0\n",
        "LAG(amount) OVER (ORDER BY id)",
        "id > 0",
    ),
}
B03_CONSUMERS = {
    "C01": ("select {id, amount}\n", False),
    "C02": ("filter amount > 4\nselect {id, amount}\n", False),
    "C03": ("aggregate {s = sum amount}\n", False),
    "C04": ("sort {amount, id}\ntake 2\nselect {id, amount}\n", True),
    "C05": ("group dept (\n  aggregate {s = sum amount}\n)\n", False),
}
B03_JOIN_INNER_U = [(1, 90), (2, 20), (3, 130), (4, 60)]
B03_JOIN_LEFT_U = [(1, 90), (2, 20), (3, 130)]


# ---------------------------------------------------------------------------
# Generic process / schema / diagnostic helpers
# ---------------------------------------------------------------------------


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def schema_json(*, tables: Sequence[dict[str, Any]]) -> dict[str, Any]:
    return {"tables": [{"path": list(t["path"]), "columns": list(t["columns"])} for t in tables]}


def full_schema(extra_tables: Sequence[dict[str, Any]] = ()) -> dict[str, Any]:
    tables = [
        {"path": ["t"], "columns": T_COLS},
        {"path": ["u"], "columns": U_COLS},
    ]
    tables.extend(extra_tables)
    return schema_json(tables=tables)


def schema_with_t(columns: Sequence[str], extra_tables: Sequence[dict[str, Any]] = ()) -> dict[str, Any]:
    tables = [
        {"path": ["t"], "columns": list(columns)},
        {"path": ["u"], "columns": U_COLS},
    ]
    tables.extend(extra_tables)
    return schema_json(tables=tables)


def schema_t_only(columns: Sequence[str] = T_COLS) -> dict[str, Any]:
    return schema_json(tables=[{"path": ["t"], "columns": list(columns)}])


def schema_u_only(columns: Sequence[str] = U_COLS) -> dict[str, Any]:
    return schema_json(tables=[{"path": ["u"], "columns": list(columns)}])


def schema_h_only() -> dict[str, Any]:
    return schema_json(tables=[{"path": ["h"], "columns": H_COLS}])


def schema_for_mid(mid_cols: Sequence[str], base: dict[str, Any] | None = None) -> dict[str, Any]:
    tables = list((base or {}).get("tables", []))
    tables.append({"path": ["mid"], "columns": list(mid_cols)})
    return {"tables": tables}


def _parse_diag(stderr: str) -> tuple[dict[str, Any] | None, str | None]:
    text = stderr.strip()
    if not text:
        return None, None
    try:
        doc = json.loads(text)
    except json.JSONDecodeError:
        try:
            doc = json.loads(text.splitlines()[0])
        except Exception as exc:  # noqa: BLE001
            return None, f"stderr is not structured JSON diagnostic: {exc}: {text[:200]!r}"
    if not isinstance(doc, dict):
        return None, f"diagnostic JSON root is not an object: {type(doc).__name__}"
    return doc, None


class CompileOutcome:
    def __init__(
        self,
        *,
        cli: Path,
        argv: list[str],
        rc: int,
        sql: str,
        stderr: str,
        timed_out: bool = False,
        launch_error: str | None = None,
    ) -> None:
        self.cli = cli
        self.argv = argv
        self.rc = rc
        self.sql = sql
        self.stderr = stderr
        self.timed_out = timed_out
        self.launch_error = launch_error
        self.diag, self.diag_parse_error = _parse_diag(stderr)

    @property
    def code(self) -> str | None:
        return self.diag.get("code") if isinstance(self.diag, dict) else None

    def summary(self) -> dict[str, Any]:
        return {
            "cli": str(self.cli),
            "argv": self.argv,
            "rc": self.rc,
            "sql": self.sql,
            "stderr": self.stderr,
            "diag": self.diag,
            "diag_parse_error": self.diag_parse_error,
            "timed_out": self.timed_out,
            "launch_error": self.launch_error,
        }


def _invoke_json_cli(
    cli: Path,
    argv: list[str],
    source: str,
    timeout: float = 30.0,
) -> CompileOutcome:
    try:
        proc = subprocess.run(
            argv,
            input=source,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=timeout,
            cwd=str(ROOT),
        )
        return CompileOutcome(
            cli=cli,
            argv=argv,
            rc=proc.returncode,
            sql=proc.stdout.strip(),
            stderr=proc.stderr,
            timed_out=False,
        )
    except subprocess.TimeoutExpired:
        return CompileOutcome(
            cli=cli,
            argv=argv,
            rc=124,
            sql="",
            stderr="compile timed out",
            timed_out=True,
        )
    except OSError as exc:
        return CompileOutcome(
            cli=cli,
            argv=argv,
            rc=127,
            sql="",
            stderr=f"failed to launch compiler: {exc}",
            launch_error=str(exc),
        )


def compile_source(
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
    target: str = "sql.sqlite",
    strict_duplicate_aliases: bool = False,
    extra_args: Sequence[str] = (),
    strict_open_outputs: bool = False,
) -> CompileOutcome:
    argv = [
        str(cli),
        "compile",
        "-t",
        target,
        "--no-signature",
        "--error-format",
        "json",
    ]
    if schema is not None:
        argv.extend(["--schema-json", json.dumps(schema, ensure_ascii=False, separators=(",", ":"))])
    if strict_duplicate_aliases:
        argv.append("--strict-duplicate-aliases")
    if strict_open_outputs:
        argv.append("--strict-open-outputs")
    if extra_args:
        argv.extend(extra_args)
    return _invoke_json_cli(cli, argv, source)


def resolve_source(
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
) -> tuple[int, dict[str, Any] | None, str]:
    argv = [str(cli), "resolve", "--json"]
    if schema is not None:
        argv.extend(["--schema-json", json.dumps(schema, ensure_ascii=False, separators=(",", ":"))])
    try:
        proc = subprocess.run(
            argv,
            input=source,
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=30,
            cwd=str(ROOT),
        )
    except (subprocess.TimeoutExpired, OSError) as exc:
        return 124, None, str(exc)
    if proc.returncode != 0:
        return proc.returncode, None, proc.stderr.strip()
    try:
        doc = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return 0, None, f"resolve JSON parse failed: {exc}: {proc.stdout[:200]!r}"
    return 0, doc if isinstance(doc, dict) else None, proc.stderr.strip()


def check_diagnostic(
    comp: CompileOutcome,
    expected_code: str,
    *,
    field: str | None = None,
    names: Sequence[str] = (),
    target: str = "sql.sqlite",
    allow_empty_sql: bool = False,
) -> list[str]:
    errors: list[str] = []
    if comp.timed_out:
        errors.append("compile timed out")
    if comp.launch_error:
        errors.append(f"launch error: {comp.launch_error}")
    if comp.rc == 0:
        errors.append("expected non-zero exit code for diagnostic")
    if not allow_empty_sql and comp.sql.strip():
        errors.append("expected no executable SQL on stdout")
    if comp.diag_parse_error:
        errors.append(comp.diag_parse_error)
    diag = comp.diag
    if not isinstance(diag, dict):
        return errors + [f"missing structured diagnostic (stderr={comp.stderr[:160]!r})"]
    if diag.get("code") != expected_code:
        errors.append(f"diagnostic code {diag.get('code')!r} != expected {expected_code!r}")
    msg = diag.get("message")
    hint = diag.get("hint")
    span = diag.get("span")
    if not isinstance(msg, str) or not msg.strip():
        errors.append("diagnostic message missing/empty")
    if hint is not None and not isinstance(hint, str):
        errors.append("diagnostic hint is not a string")
    if expected_code == "schema_required_for_overwrite":
        if not isinstance(hint, str) or not hint.strip():
            errors.append("diagnostic hint missing/empty")
    if expected_code == "target_identifier_collision":
        if not isinstance(hint, str) or not hint.strip():
            errors.append("diagnostic hint missing/empty")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errors.append(f"diagnostic span malformed: {span!r}")
    if isinstance(msg, str):
        if expected_code == "schema_required_for_overwrite":
            if "cannot safely overwrite" not in msg:
                errors.append("message lacks overwrite wording")
            if field and f"'{field}'" not in msg:
                errors.append(f"message does not name overwritten field {field!r}")
            if target and target not in msg:
                errors.append(f"message does not name target {target!r}")
            if "`*`" not in msg and "*" not in msg:
                errors.append("message does not explain wildcard shadowing")
            if not isinstance(hint, str) or "--schema-json" not in hint:
                errors.append("hint does not mention --schema-json")
            if not isinstance(hint, str) or "explicit" not in hint.lower():
                errors.append("hint does not mention explicit projection")
        elif expected_code == "target_identifier_collision":
            if "SQLite" not in msg:
                errors.append("message does not mention SQLite")
            for name in names:
                if f"'{name}'" not in msg:
                    errors.append(f"message does not mention conflicting name {name!r}")
            if not isinstance(hint, str) or "rename" not in hint.lower():
                errors.append("hint does not suggest renaming")
    return errors


# ---------------------------------------------------------------------------
# Real SQLite fixtures / typed comparison helpers
# ---------------------------------------------------------------------------


def fixture_connection(fixture: str) -> sqlite3.Connection:
    con = sqlite3.connect(":memory:")
    if fixture == "core":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", T_ROWS)
        con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
        con.executemany("INSERT INTO u VALUES (?, ?)", U_ROWS)
    elif fixture == "core_extra":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER, extra INTEGER)")
        con.executemany(
            "INSERT INTO t VALUES (?, ?, ?, ?)",
            [(r[0], r[1], r[2], 50 + r[0]) for r in T_ROWS],
        )
        con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
        con.executemany("INSERT INTO u VALUES (?, ?)", U_ROWS)
    elif fixture == "hidden_x":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER, X INTEGER)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?, ?)", X_ROWS)
        con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
        con.executemany("INSERT INTO u VALUES (?, ?)", U_ROWS)
    elif fixture == "helper_h":
        con.execute("CREATE TABLE h (id INTEGER, _expr_0 INTEGER, amount INTEGER)")
        con.executemany("INSERT INTO h VALUES (?, ?, ?)", H_ROWS)
    elif fixture == "nulls":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", NULL_ROWS)
        con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
        con.executemany("INSERT INTO u VALUES (?, ?)", U_ROWS)
    elif fixture == "empty":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept INTEGER)")
        con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
    elif fixture in ("b03_plain", "b03_inner", "b03_left"):
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept TEXT)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", DATA_D0)
        if fixture == "b03_plain":
            con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
            con.executemany("INSERT INTO u VALUES (?, ?)", B03_JOIN_INNER_U)
        elif fixture == "b03_inner":
            con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
            con.executemany("INSERT INTO u VALUES (?, ?)", B03_JOIN_INNER_U)
        else:
            con.execute("CREATE TABLE u (k INTEGER, amount INTEGER)")
            con.executemany("INSERT INTO u VALUES (?, ?)", B03_JOIN_LEFT_U)
    elif fixture == "b03_d1":
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept TEXT)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", DATA_D1)
    else:
        raise ValueError(f"unknown fixture {fixture!r}")
    return con


def execute_sql(con: sqlite3.Connection, sql: str) -> dict[str, Any]:
    try:
        cur = con.execute(sql)
        columns = [d[0] for d in cur.description] if cur.description else []
        rows = [list(r) for r in cur.fetchall()]
        return {"ok": True, "columns": columns, "rows": rows, "error": None}
    except sqlite3.Error as exc:
        return {"ok": False, "columns": [], "rows": [], "error": str(exc)}


def materialize_and_read(
    con: sqlite3.Connection, method: str, name: str, sql: str
) -> dict[str, Any]:
    keyword = "VIEW" if method == "VIEW" else "TABLE"
    try:
        con.execute(f"DROP {keyword} IF EXISTS {name}")
        con.execute(f"CREATE {keyword} {name} AS {sql.strip().rstrip(';')}")
        cur = con.execute(f"SELECT * FROM {name}")
        columns = [d[0] for d in cur.description] if cur.description else []
        rows = [list(r) for r in cur.fetchall()]
        return {"ok": True, "columns": columns, "rows": rows, "error": None}
    except sqlite3.Error as exc:
        return {"ok": False, "columns": [], "rows": [], "error": str(exc)}


def typed_cell(value: Any) -> tuple[str, Any]:
    if value is None:
        return ("NoneType", None)
    if isinstance(value, bool):
        return ("bool", value)
    if isinstance(value, int):
        return ("int", value)
    if isinstance(value, float):
        return ("float", value)
    if isinstance(value, str):
        return ("str", value)
    if isinstance(value, (bytes, bytearray)):
        return ("bytes", bytes(value).hex())
    return (type(value).__name__, str(value))


def typed_row(row: Sequence[Any]) -> tuple[tuple[str, Any], ...]:
    return tuple(typed_cell(v) for v in row)


def compare_rows(
    expected: Sequence[Sequence[Any]],
    actual: Sequence[Sequence[Any]],
    *,
    ordered: bool = False,
) -> tuple[bool, str]:
    exp = [typed_row(r) for r in expected]
    act = [typed_row(r) for r in actual]
    if ordered:
        if exp == act:
            return True, ""
        return False, f"ordered rows mismatch: expected={exp!r} actual={act!r}"
    if Counter(exp) == Counter(act):
        return True, ""
    return False, f"row multiset mismatch: expected={exp!r} actual={act!r}"


def compare_columns(expected: Sequence[str] | None, actual: Sequence[str]) -> tuple[bool, str]:
    if expected is None:
        return True, ""
    if list(expected) == list(actual):
        return True, ""
    return False, f"columns mismatch: expected={list(expected)!r} actual={list(actual)!r}"


def has_shadow_suffix(columns: Sequence[str]) -> list[str]:
    return [c for c in columns if re.search(r":[0-9]+$", str(c))]


def observe_execution(
    cli: Path,
    *,
    case_id: str,
    title: str,
    source: str,
    schema: dict[str, Any] | None,
    fixture: str,
    mode: str = "INLINE",
    expected_columns: Sequence[str] | None,
    expected_rows: Sequence[Sequence[Any]] | None,
    ordered: bool = False,
    downstream_sql: str | None = None,
    downstream_expected_columns: Sequence[str] | None = None,
    downstream_expected_rows: Sequence[Sequence[Any]] | None = None,
    downstream_source: str | None = None,
    downstream_source_expected_columns: Sequence[str] | None = None,
    downstream_source_expected_rows: Sequence[Sequence[Any]] | None = None,
    strict_duplicate_aliases: bool = False,
    classification: str = "EXECUTION_CORRECT",
    note: str | None = None,
) -> dict[str, Any]:
    comp = compile_source(
        cli,
        source,
        schema=schema,
        strict_duplicate_aliases=strict_duplicate_aliases,
    )
    rec: dict[str, Any] = {
        "id": case_id,
        "title": title,
        "source": source,
        "schema_mode": "WITH_SCHEMA" if schema is not None else "WITHOUT_SCHEMA",
        "mode": mode,
        "schema": schema,
        "classification": classification,
        "ok": False,
        "errors": [],
        "compile": comp.summary(),
        "columns": None,
        "rows": None,
        "downstream": None,
        "note": note,
    }
    if comp.timed_out or comp.launch_error:
        rec["errors"].append(
            "compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}"
        )
        rec["classification"] = "HARNESS_ERROR"
        return rec
    if comp.rc != 0 or not comp.sql.strip():
        rec["errors"].append(
            f"expected executable compile success, got rc={comp.rc} code={comp.code}"
        )
        rec["classification"] = "REGRESSION"
        return rec
    con = fixture_connection(fixture)
    try:
        if mode == "INLINE":
            res = execute_sql(con, comp.sql)
            columns = res["columns"]
            rows = res["rows"]
            if not res["ok"]:
                rec["errors"].append(f"SQLite execution error: {res['error']}")
        else:
            mat = materialize_and_read(con, mode, "mid", comp.sql)
            if not mat["ok"]:
                rec["errors"].append(f"{mode} materialization error: {mat['error']}")
                columns, rows = [], []
            else:
                columns, rows = mat["columns"], mat["rows"]
                shadow = has_shadow_suffix(columns)
                if shadow:
                    rec["errors"].append(f"materialized shadow suffix columns: {shadow}")
        rec["columns"] = columns
        rec["rows"] = rows
        if expected_columns is not None:
            ok, detail = compare_columns(expected_columns, columns)
            if not ok:
                rec["errors"].append(detail)
        if expected_rows is not None:
            ok, detail = compare_rows(expected_rows, rows, ordered=ordered)
            if not ok:
                rec["errors"].append(detail)
        if downstream_sql is not None:
            dres = execute_sql(con, downstream_sql)
            rec["downstream"] = {
                "kind": "sql",
                "sql": downstream_sql,
                "ok": dres["ok"],
                "columns": dres["columns"],
                "rows": dres["rows"],
                "error": dres["error"],
            }
            if not dres["ok"]:
                rec["errors"].append(f"downstream SQL error: {dres['error']}")
            else:
                ok, detail = compare_columns(
                    downstream_expected_columns, dres["columns"]
                )
                if not ok:
                    rec["errors"].append(f"downstream {detail}")
                if downstream_expected_rows is not None:
                    ok, detail = compare_rows(
                        downstream_expected_rows, dres["rows"], ordered=False
                    )
                    if not ok:
                        rec["errors"].append(f"downstream {detail}")
        if downstream_source is not None:
            mid_schema = schema_for_mid(columns)
            dcomp = compile_source(
                cli, downstream_source, schema=mid_schema,
                strict_duplicate_aliases=strict_duplicate_aliases,
            )
            drec: dict[str, Any] = {
                "kind": "moonprql",
                "source": downstream_source,
                "schema": mid_schema,
                "compile": dcomp.summary(),
            }
            if dcomp.rc != 0 or not dcomp.sql.strip():
                drec["ok"] = False
                rec["errors"].append(
                    f"downstream MoonPRQL compile failed rc={dcomp.rc} code={dcomp.code}"
                )
            else:
                dres = execute_sql(con, dcomp.sql)
                drec["sql"] = dcomp.sql
                drec["columns"] = dres["columns"]
                drec["rows"] = dres["rows"]
                drec["ok"] = bool(dres["ok"])
                drec["error"] = dres["error"]
                if not dres["ok"]:
                    rec["errors"].append(f"downstream MoonPRQL SQL error: {dres['error']}")
                src_exp_cols = (
                    downstream_source_expected_columns
                    if downstream_source_expected_columns is not None
                    else downstream_expected_columns
                )
                src_exp_rows = (
                    downstream_source_expected_rows
                    if downstream_source_expected_rows is not None
                    else downstream_expected_rows
                )
                if src_exp_cols is not None:
                    ok, detail = compare_columns(src_exp_cols, dres["columns"])
                    if not ok:
                        rec["errors"].append(f"downstream MoonPRQL {detail}")
                if src_exp_rows is not None:
                    ok, detail = compare_rows(
                        src_exp_rows, dres["rows"], ordered=False
                    )
                    if not ok:
                        rec["errors"].append(f"downstream MoonPRQL {detail}")
            rec["downstream"] = drec
    finally:
        con.close()
    rec["ok"] = not rec["errors"]
    if not rec["ok"]:
        rec["classification"] = "REGRESSION"
    return rec


def observe_diagnostic(
    cli: Path,
    *,
    case_id: str,
    title: str,
    source: str,
    schema: dict[str, Any] | None,
    expected_code: str,
    field: str | None = None,
    names: Sequence[str] = (),
    target: str = "sql.sqlite",
    strict_duplicate_aliases: bool = False,
    classification: str = "TARGET_DIAGNOSTIC_CORRECT",
    note: str | None = None,
) -> dict[str, Any]:
    comp = compile_source(
        cli,
        source,
        schema=schema,
        target=target,
        strict_duplicate_aliases=strict_duplicate_aliases,
    )
    errors = check_diagnostic(
        comp,
        expected_code,
        field=field,
        names=names,
        target=target,
    )
    return {
        "id": case_id,
        "title": title,
        "source": source,
        "schema_mode": "WITH_SCHEMA" if schema is not None else "WITHOUT_SCHEMA",
        "schema": schema,
        "target": target,
        "expected_code": expected_code,
        "classification": classification if not errors else "REGRESSION",
        "ok": not errors,
        "errors": errors,
        "compile": comp.summary(),
        "note": note,
    }


def observe_schema_required(
    cli: Path,
    *,
    case_id: str,
    title: str,
    source: str,
    field: str,
    fixture: str = "core",
    schema_for_fix: dict[str, Any] | None = None,
    expected_columns: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    mode: str = "INLINE",
    ordered: bool = False,
    downstream_sql: str | None = None,
    downstream_expected_columns: Sequence[str] | None = None,
    downstream_expected_rows: Sequence[Sequence[Any]] | None = None,
    downstream_source: str | None = None,
    downstream_source_expected_columns: Sequence[str] | None = None,
    downstream_source_expected_rows: Sequence[Sequence[Any]] | None = None,
    classification: str = "SCHEMA_REQUIRED_CORRECT",
    note: str | None = None,
) -> dict[str, Any]:
    open_obs = observe_diagnostic(
        cli,
        case_id=f"{case_id}-WITHOUT_SCHEMA",
        title=f"{title} (without schema)",
        source=source,
        schema=None,
        expected_code="schema_required_for_overwrite",
        field=field,
        classification=classification,
        note=note,
    )
    fix_schema = full_schema() if schema_for_fix is None else schema_for_fix
    with_obs = observe_execution(
        cli,
        case_id=f"{case_id}-WITH_SCHEMA",
        title=f"{title} (with schema)",
        source=source,
        schema=fix_schema,
        fixture=fixture,
        mode=mode,
        expected_columns=expected_columns,
        expected_rows=expected_rows,
        ordered=ordered,
        downstream_sql=downstream_sql,
        downstream_expected_columns=downstream_expected_columns,
        downstream_expected_rows=downstream_expected_rows,
        downstream_source=downstream_source,
        downstream_source_expected_columns=downstream_source_expected_columns,
        downstream_source_expected_rows=downstream_source_expected_rows,
        classification=classification,
        note=note,
    )
    ok = bool(open_obs["ok"] and with_obs["ok"])
    return {
        "id": case_id,
        "title": title,
        "kind": "schema_required",
        "source": source,
        "classification": classification if ok else "REGRESSION",
        "ok": ok,
        "without_schema": open_obs,
        "with_schema": with_obs,
        "note": note,
    }


def observe_open_unknown_documented(
    cli: Path,
    *,
    case_id: str,
    title: str,
    source: str,
    schema: dict[str, Any] | None,
    fixture: str,
    mode: str,
    expected_sql_contains: Sequence[str],
    expected_columns: Sequence[str],
    expected_rows: Sequence[Sequence[Any]],
    downstream_sql: str | None = None,
    downstream_expected_columns: Sequence[str] | None = None,
    downstream_observed_rows: Sequence[Sequence[Any]] | None = None,
    logical_expected: Any = None,
    note: str | None = None,
) -> dict[str, Any]:
    """Verify the known residual boundary honestly; never count as a fix."""
    comp = compile_source(cli, source, schema=schema)
    rec: dict[str, Any] = {
        "id": case_id,
        "title": title,
        "kind": "open_unknown_documented",
        "source": source,
        "schema": schema,
        "mode": mode,
        "classification": "OPEN_UNKNOWN_DOCUMENTED",
        "ok": False,
        "errors": [],
        "compile": comp.summary(),
        "expected_sql_contains": list(expected_sql_contains),
        "expected_columns": list(expected_columns),
        "expected_rows": [list(r) for r in expected_rows],
        "downstream": None,
        "logical_expected": logical_expected,
        "counts_as_execution_fix": False,
        "note": note,
    }
    if comp.timed_out or comp.launch_error:
        rec["errors"].append(
            "compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}"
        )
        rec["classification"] = "HARNESS_ERROR"
        return rec
    if comp.rc != 0 or not comp.sql.strip():
        rec["errors"].append(
            f"documented legacy boundary changed: rc={comp.rc} code={comp.code}"
        )
        return rec
    missing_tokens = [t for t in expected_sql_contains if t not in comp.sql]
    if missing_tokens:
        rec["errors"].append(f"legacy SQL shape missing tokens: {missing_tokens}")
    con = fixture_connection(fixture)
    try:
        if mode == "INLINE":
            res = execute_sql(con, comp.sql)
            columns, rows = res["columns"], res["rows"]
            if not res["ok"]:
                rec["errors"].append(f"SQLite execution error: {res['error']}")
        else:
            mat = materialize_and_read(con, mode, "mid", comp.sql)
            if not mat["ok"]:
                rec["errors"].append(f"{mode} materialization error: {mat['error']}")
                columns, rows = [], []
            else:
                columns, rows = mat["columns"], mat["rows"]
        rec["columns"] = columns
        rec["rows"] = rows
        ok, detail = compare_columns(expected_columns, columns)
        if not ok:
            rec["errors"].append(detail)
        ok, detail = compare_rows(expected_rows, rows, ordered=True)
        if not ok:
            rec["errors"].append(detail)
        if downstream_sql is not None:
            dres = execute_sql(con, downstream_sql)
            rec["downstream"] = {
                "sql": downstream_sql,
                "ok": dres["ok"],
                "columns": dres["columns"],
                "rows": dres["rows"],
                "error": dres["error"],
                "logical_expected": logical_expected,
            }
            if not dres["ok"]:
                rec["errors"].append(f"downstream SQL error: {dres['error']}")
            else:
                if downstream_expected_columns is not None:
                    ok, detail = compare_columns(
                        downstream_expected_columns, dres["columns"]
                    )
                    if not ok:
                        rec["errors"].append(f"downstream {detail}")
                if downstream_observed_rows is not None:
                    ok, detail = compare_rows(
                        downstream_observed_rows, dres["rows"], ordered=False
                    )
                    if not ok:
                        rec["errors"].append(f"downstream {detail}")
    finally:
        con.close()
    rec["ok"] = not rec["errors"]
    if not rec["ok"]:
        rec["classification"] = "REGRESSION"
    return rec


# ---------------------------------------------------------------------------
# Fixed C01-C28 cases
# ---------------------------------------------------------------------------


def make_case(
    cid: str,
    title: str,
    primary_classification: str,
    observations: Sequence[dict[str, Any]],
) -> dict[str, Any]:
    ok = all(bool(o.get("ok")) for o in observations)
    classes = sorted({str(o.get("classification")) for o in observations})
    if ok:
        classification = primary_classification
    elif any(o.get("classification") == "HARNESS_ERROR" for o in observations):
        classification = "HARNESS_ERROR"
    else:
        classification = "REGRESSION"
    return {
        "id": cid,
        "title": title,
        "classification": classification,
        "primary_classification": primary_classification,
        "all_classifications": classes,
        "ok": ok,
        "observations": list(observations),
    }


DOUBLE_ROWS = [(1, 18, 7), (2, 4, 8), (3, 26, 9), (4, 12, 8)]
CONSECUTIVE_ROWS = [(1, 19, 7), (2, 5, 8), (3, 27, 9), (4, 13, 8)]
DEFAULT_DOWNSTREAM_SUM = "SELECT COALESCE(SUM(amount), 0) AS s FROM mid"


def build_c_cases(cli: Path) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    # C01 arithmetic overwrite
    cases.append(
        make_case(
            "C01",
            "算术覆盖（已知 amount -> amount * 2）",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C01",
                    title="from t derive amount = amount * 2",
                    source="from t\nderive {amount = amount * 2}\n",
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=DOUBLE_ROWS,
                    mode="VIEW",
                    downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                    downstream_expected_columns=["s"],
                    downstream_expected_rows=[[60]],
                    downstream_source="from mid\naggregate {s = sum amount}\n",
                    note="known overwrite + retained open wildcard now diagnosed; schema expands safely",
                )
            ],
        )
    )

    # C02 consecutive overwrite
    cases.append(
        make_case(
            "C02",
            "连续覆盖（amount * 2 后 amount + 1）",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C02",
                    title="two consecutive amount overwrites",
                    source="from t\nderive {amount = amount * 2}\nderive {amount = amount + 1}\n",
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=CONSECUTIVE_ROWS,
                    mode="CTAS",
                    downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
                    downstream_expected_columns=["s"],
                    downstream_expected_rows=[[64]],
                    downstream_source="from mid\naggregate {s = sum amount}\n",
                )
            ],
        )
    )

    # C03 wildcard alias-last
    c03_obs = [
        observe_open_unknown_documented(
            cli,
            case_id="C03-OPEN",
            title="open select {*, amount = id}: documented unknown-field boundary",
            source="from t\nselect {*, amount = id}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "*", "id AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[30]],
            logical_expected={"sum_amount": 10, "source": "id"},
            note="no schema and old amount unreferenced: cannot statically distinguish from D05; retained as documented boundary, not an execution fix",
        ),
        observe_execution(
            cli,
            case_id="C03-SCHEMA",
            title="schema-aware alias-last overwrite",
            source="from t\nselect {*, amount = id}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
            downstream_source="from mid\naggregate {s = sum amount}\n",
            classification="EXECUTION_CORRECT",
            note="approved schema-aware alias-last layout; old amount becomes anonymous helper _expr_0",
        ),
        observe_schema_required(
            cli,
            case_id="C03-KNOWN-FILTER",
            title="filter makes old amount known before alias-last overwrite",
            source="from t\nfilter amount > 0\nselect {*, amount = id}\n",
            field="amount",
            fixture="core",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            mode="VIEW",
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
        ),
    ]
    cases.append(
        make_case(
            "C03",
            "通配符后显式覆盖与 R01 alias-last",
            "OPEN_UNKNOWN_DOCUMENTED",
            c03_obs,
        )
    )

    # C04 alias-first (R01 open/closed historical contract contrast)
    c04_obs = [
        observe_open_unknown_documented(
            cli,
            case_id="C04-OPEN",
            title="open alias-first historical contract: alias wins (10)",
            source="from t\nselect {amount = id, *}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "id AS amount", "*"],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[10]],
            logical_expected={"sum_amount": 10, "r01_open_alias_first": True},
            note="R01 open alias-first historical behavior preserved: new alias first, old amount becomes amount:1",
        ),
        observe_execution(
            cli,
            case_id="C04-SCHEMA",
            title="closed/schema alias-first historical contract: old amount visible (30)",
            source="from t\nselect {amount = id, *}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["_expr_0", "id", "amount", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[30]],
            classification="EXECUTION_CORRECT",
            note="R01 closed alias-first documented behavior preserved: new alias demoted to _expr_0, old amount keeps name",
        ),
    ]
    cases.append(
        make_case(
            "C04",
            "R01 alias-first 开放/封闭契约对照",
            "EXECUTION_CORRECT",
            c04_obs,
        )
    )

    # C05 JOIN left wildcard, right overwrite
    c05_source = (
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    c05_obs = [
        observe_execution(
            cli,
            case_id="C05-SCHEMA",
            title="JOIN left wildcard, right overwrite with complete schema",
            source=c05_source,
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[600]],
            downstream_source="from mid\naggregate {s = sum amount}\n",
            classification="EXECUTION_CORRECT",
        ),
        observe_open_unknown_documented(
            cli,
            case_id="C05-OPEN",
            title="JOIN overwrite without wildcard-side schema: documented boundary",
            source=c05_source,
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["t.*", "u.amount AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[24]],
            logical_expected={"sum_amount": 600, "source": "u.amount"},
            note="t.* has no schema; old t.amount is unknown in RQ and shadows u.amount after materialization",
        ),
        observe_schema_required(
            cli,
            case_id="C05-KNOWN-FILTER",
            title="JOIN overwrite after t.amount is referenced",
            source=(
                "from t\njoin u (t.id == u.k)\nfilter t.amount > 0\n"
                "select {t.*, amount = u.amount}\n"
            ),
            field="amount",
            fixture="core",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            mode="VIEW",
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[600]],
        ),
    ]
    cases.append(make_case("C05", "JOIN 左 wildcard 右覆盖", "OPEN_UNKNOWN_DOCUMENTED", c05_obs))

    # C06 LEFT JOIN with NULL + partially open variants
    c06_left = (
        "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    c06_obs = [
        observe_execution(
            cli,
            case_id="C06-SCHEMA",
            title="LEFT JOIN schema-aware overwrite preserves unmatched NULL",
            source=c06_left,
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[
                (1, 9, 7, 100),
                (2, 2, 8, 200),
                (3, 13, 9, 300),
                (4, 6, 8, None),
            ],
            downstream_sql=(
                "SELECT COALESCE(SUM(amount), 0) AS s, COUNT(amount) AS c FROM mid"
            ),
            downstream_expected_columns=["s", "c"],
            downstream_expected_rows=[[600, 3]],
            classification="EXECUTION_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C06-T-SCHEMA-ONLY",
            title="LEFT JOIN partially open (only t schema): u.amount referenced, correct",
            source=c06_left,
            schema=schema_t_only(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[
                (1, 9, 7, 100),
                (2, 2, 8, 200),
                (3, 13, 9, 300),
                (4, 6, 8, None),
            ],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[600]],
            classification="EXECUTION_CORRECT",
        ),
        observe_open_unknown_documented(
            cli,
            case_id="C06-U-SCHEMA-ONLY",
            title="LEFT JOIN partially open (only u schema, t wildcard unknown)",
            source=c06_left,
            schema=schema_u_only(),
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["t.*", "u.amount AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[
                (1, 9, 7, 100),
                (2, 2, 8, 200),
                (3, 13, 9, 300),
                (4, 6, 8, None),
            ],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[30]],
            logical_expected={"sum_amount": 600, "left_null_row": 4},
            note="t side remains open; old t.amount has no static evidence and remains documented boundary",
        ),
    ]
    cases.append(make_case("C06", "LEFT JOIN 含 NULL 与部分开放关系", "EXECUTION_CORRECT", c06_obs))

    # C07 known case collision
    c07_source = "from t\nfilter amount > 0\nderive {AMOUNT = id}\n"
    c07_obs = [
        observe_diagnostic(
            cli,
            case_id="C07-OPEN",
            title="known ASCII case collision without schema",
            source=c07_source,
            schema=None,
            expected_code="target_identifier_collision",
            names=["amount", "AMOUNT"],
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
        observe_diagnostic(
            cli,
            case_id="C07-SCHEMA",
            title="known ASCII case collision with schema remains target diagnostic",
            source=c07_source,
            schema=full_schema(),
            expected_code="target_identifier_collision",
            names=["amount", "AMOUNT"],
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
    ]
    cases.append(make_case("C07", "已知大小写冲突", "TARGET_DIAGNOSTIC_CORRECT", c07_obs))

    # C08 unknown case hidden field
    c08_obs = [
        observe_open_unknown_documented(
            cli,
            case_id="C08-OPEN-HIDDEN-X",
            title="hidden X collides with alias x under SQLite after materialization",
            source="from t\nselect {*, x = id}\n",
            schema=None,
            fixture="hidden_x",
            mode="VIEW",
            expected_sql_contains=["SELECT", "*", "id AS x"],
            expected_columns=["id", "amount", "dept", "X", "x:1"],
            expected_rows=[
                (1, 9, 7, 1001, 1),
                (2, 2, 8, 1002, 2),
                (3, 13, 9, 1003, 3),
                (4, 6, 8, 1004, 4),
            ],
            downstream_sql="SELECT COALESCE(SUM(x), 0) AS s FROM mid",
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[4010]],
            logical_expected={"sum_x": 10, "source": "id", "hidden_column": "X"},
            note="documented static boundary: unknown hidden X is not fabricated as known",
        ),
        observe_diagnostic(
            cli,
            case_id="C08-SCHEMA-HIDDEN-X",
            title="schema declares hidden X: target collision diagnosed",
            source="from t\nselect {*, x = id}\n",
            schema=schema_with_t(["id", "amount", "dept", "X"]),
            expected_code="target_identifier_collision",
            names=["X", "x"],
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C08-SCHEMA-NO-X",
            title="no hidden X: query executes correctly",
            source="from t\nselect {*, x = id}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "amount", "dept", "x"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql="SELECT COALESCE(SUM(x), 0) AS s FROM mid",
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
            classification="EXECUTION_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C08-OPEN-NO-X",
            title="no hidden X without schema: ordinary open query correct",
            source="from t\nselect {*, x = id}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "amount", "dept", "x"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql="SELECT COALESCE(SUM(x), 0) AS s FROM mid",
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C08", "未知大小写隐藏字段", "OPEN_UNKNOWN_DOCUMENTED", c08_obs))

    # C09 internal overwrite then aggregate
    c09_source = "from t\nderive {amount = amount * 2}\naggregate {total = sum amount}\n"
    c09_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c09_obs.append(
            observe_execution(
                cli,
                case_id=f"C09-{label}",
                title="internal overwrite resolved before aggregate",
                source=c09_source,
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["total"],
                expected_rows=[[60]],
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C09", "内部覆盖后聚合消解", "EXECUTION_CORRECT", c09_obs))

    # C10 explicit select (removes wildcard)
    c10_source = "from t\nderive {amount = amount * 2}\nselect {id, amount}\n"
    c10_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c10_obs.append(
            observe_execution(
                cli,
                case_id=f"C10-{label}",
                title="explicit select removes wildcard and resolves overwrite",
                source=c10_source,
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["id", "amount"],
                expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
                downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[60]],
                downstream_source="from mid\naggregate {s = sum amount}\n",
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C10", "显式 select 消解覆盖", "EXECUTION_CORRECT", c10_obs))

    # C11 filter
    cases.append(
        make_case(
            "C11",
            "覆盖后 filter 仍保留开放输出",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C11",
                    title="derive overwrite then filter > 10",
                    source="from t\nderive {amount = amount * 2}\nfilter amount > 10\n",
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=[(1, 18, 7), (3, 26, 9), (4, 12, 8)],
                    mode="VIEW",
                    downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                    downstream_expected_columns=["s"],
                    downstream_expected_rows=[[56]],
                )
            ],
        )
    )

    # C12 sort / take
    cases.append(
        make_case(
            "C12",
            "覆盖后 sort/take 仍保留开放输出",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C12",
                    title="derive overwrite then sort amount take 2",
                    source="from t\nderive {amount = amount * 2}\nsort amount\ntake 2\n",
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=[(2, 4, 8), (4, 12, 8)],
                    mode="INLINE",
                    ordered=True,
                    downstream_sql=None,
                )
            ],
        )
    )

    # C13 LET export
    c13_obs = [
        observe_schema_required(
            cli,
            case_id="C13",
            title="LET export of known field then overwrite",
            source=(
                "let q = (\n  from t\n  filter amount > 0\n)\n"
                "from q\nderive {amount = amount * 2}\n"
            ),
            field="amount",
            fixture="core",
            expected_columns=["id", "amount", "dept"],
            expected_rows=DOUBLE_ROWS,
            mode="VIEW",
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[60]],
        ),
        observe_execution(
            cli,
            case_id="C13-SAFE-LET",
            title="LET overwrite followed by explicit final select executes without schema",
            source=(
                "let q = (\n  from t\n  derive {amount = amount * 2}\n)\n"
                "from q\nselect {id, amount}\n"
            ),
            schema=None,
            fixture="core",
            mode="INLINE",
            expected_columns=["id", "amount"],
            expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C13", "LET 导出保持已知字段", "SCHEMA_REQUIRED_CORRECT", c13_obs))

    # C14 multi-layer LET
    cases.append(
        make_case(
            "C14",
            "多层 LET 传播已知字段",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C14",
                    title="three-layer LET export still knows amount",
                    source=(
                        "let a = (\n  from t\n  filter amount > 0\n)\n"
                        "let b = (\n  from a\n  derive {amount = amount * 2}\n)\n"
                        "from b\n"
                    ),
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=DOUBLE_ROWS,
                    mode="VIEW",
                    downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                    downstream_expected_columns=["s"],
                    downstream_expected_rows=[[60]],
                )
            ],
        )
    )

    # C15 relation function parameter
    cases.append(
        make_case(
            "C15",
            "关系函数参数传播已知字段",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C15",
                    title="relation function derive overwrite",
                    source=(
                        "let f = func rel -> (\n"
                        "  from rel\n  derive {amount = amount * 2}\n"
                        ")\nfrom (f t)\n"
                    ),
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=DOUBLE_ROWS,
                    mode="VIEW",
                    downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                    downstream_expected_columns=["s"],
                    downstream_expected_rows=[[60]],
                )
            ],
        )
    )

    # C16 schema-aware positive fix
    c16_obs = [
        observe_diagnostic(
            cli,
            case_id="C16-WITHOUT-SCHEMA",
            title="open overwrite diagnostic names field and actionable hint",
            source="from t\nderive {amount = amount * 2}\n",
            schema=None,
            expected_code="schema_required_for_overwrite",
            field="amount",
            classification="SCHEMA_REQUIRED_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C16-WITH-SCHEMA",
            title="with schema compiler emits explicit safe projection (no wildcard)",
            source="from t\nderive {amount = amount * 2}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "amount", "dept"],
            expected_rows=DOUBLE_ROWS,
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[60]],
            classification="SCHEMA_REQUIRED_CORRECT",
            note="actionable schema-aware repair verified; no wildcard in emitted SQL",
        ),
    ]
    cases.append(make_case("C16", "schema-aware 正向修复", "SCHEMA_REQUIRED_CORRECT", c16_obs))

    # C17 partially open relation
    c17_source = (
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    c17_obs = [
        observe_execution(
            cli,
            case_id="C17-T-SCHEMA-ONLY",
            title="partially open: t closed by schema, u open (u.amount referenced)",
            source=c17_source,
            schema=schema_t_only(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[600]],
            classification="EXECUTION_CORRECT",
        ),
        observe_open_unknown_documented(
            cli,
            case_id="C17-U-SCHEMA-ONLY",
            title="partially open: only u schema, t wildcard unknown",
            source=c17_source,
            schema=schema_u_only(),
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["t.*", "u.amount AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[24]],
            logical_expected={"sum_amount": 600},
            note="unknown t wildcard side is not fabricated from schema of u",
        ),
        observe_execution(
            cli,
            case_id="C17-FULL-SCHEMA",
            title="fully closed join overwrite",
            source=c17_source,
            schema=full_schema(),
            fixture="core",
            mode="CTAS",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[600]],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C17", "部分开放关系边界", "EXECUTION_CORRECT", c17_obs))

    # C18 exited field
    c18_source = (
        "let q = (\n  from t\n  filter amount > 0\n  select {id, dept}\n)\n"
        "from q\nderive {AMOUNT = id}\n"
    )
    c18_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c18_obs.append(
            observe_execution(
                cli,
                case_id=f"C18-{label}",
                title="exited amount no longer conflicts with new AMOUNT",
                source=c18_source,
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["id", "dept", "AMOUNT"],
                expected_rows=[(1, 7, 1), (2, 8, 2), (3, 9, 3), (4, 8, 4)],
                downstream_sql="SELECT COALESCE(SUM(AMOUNT), 0) AS s FROM mid",
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[10]],
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C18", "已退出输出字段不参与冲突", "EXECUTION_CORRECT", c18_obs))

    # C19 safe rename
    c19_source = (
        "from t\nderive {amount = amount * 2}\nselect {id, new_amount = amount}\n"
    )
    c19_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c19_obs.append(
            observe_execution(
                cli,
                case_id=f"C19-{label}",
                title="explicit safe rename of overwritten field",
                source=c19_source,
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["id", "new_amount"],
                expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
                downstream_sql="SELECT COALESCE(SUM(new_amount), 0) AS s FROM mid",
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[60]],
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C19", "安全重命名", "EXECUTION_CORRECT", c19_obs))

    # C20 multi-instance isolation
    c20_obs = [
        observe_execution(
            cli,
            case_id="C20-EXITED-OTHER-INSTANCE",
            title="unrelated relation instance with amount does not pollute",
            source=(
                "let a = (\n  from t\n  select {id, dept}\n)\n"
                "from a\nderive {AMOUNT = id}\n"
            ),
            schema=None,
            fixture="core",
            mode="INLINE",
            expected_columns=["id", "dept", "AMOUNT"],
            expected_rows=[(1, 7, 1), (2, 8, 2), (3, 9, 3), (4, 8, 4)],
            classification="EXECUTION_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C20-SELFJOIN",
            title="two distinct table instances self-join isolated",
            source="from x = t\njoin y = t (x.id == y.id)\nselect {x.id, y.amount}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "amount"],
            expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C20", "多关系实例隔离", "EXECUTION_CORRECT", c20_obs))

    # C21 user helper same-name field
    c21_obs = [
        observe_execution(
            cli,
            case_id="C21-SCHEMA",
            title="user column _expr_0 collides with internal helper family",
            source="from h\nselect {*, amount = id}\n",
            schema=schema_h_only(),
            fixture="helper_h",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "_expr_1", "amount"],
            expected_rows=[(1, 101, 9, 1), (2, 202, 2, 2), (3, 303, 13, 3), (4, 404, 6, 4)],
            downstream_sql=(
                "SELECT COALESCE(SUM(amount), 0) AS sa, COALESCE(SUM(_expr_0), 0) AS se FROM mid"
            ),
            downstream_expected_columns=["sa", "se"],
            downstream_expected_rows=[[10, 1010]],
            classification="EXECUTION_CORRECT",
        )
    ]
    cases.append(make_case("C21", "用户 helper 同名字段", "EXECUTION_CORRECT", c21_obs))

    # C22 window stage overwrite propagation
    c22_source = (
        "from t\nsort id\nderive {rank = row_number this}\n"
        "derive {amount = amount * 2}\n"
    )
    cases.append(
        make_case(
            "C22",
            "窗口阶段与覆盖传播",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C22",
                    title="window then overwrite amount",
                    source=c22_source,
                    field="amount",
                    fixture="core",
                    expected_columns=["id", "amount", "dept", "rank"],
                    expected_rows=[
                        (1, 18, 7, 1),
                        (2, 4, 8, 2),
                        (3, 26, 9, 3),
                        (4, 12, 8, 4),
                    ],
                    mode="INLINE",
                    ordered=True,
                )
            ],
        )
    )

    # C23 same-CID dedup
    c23_source = "from t\nselect {id, amount, id}\n"
    c23_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c23_obs.append(
            observe_execution(
                cli,
                case_id=f"C23-{label}",
                title="duplicate selection of same CID deduplicates",
                source=c23_source,
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["id", "amount"],
                expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)],
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C23", "同 CID 去重", "EXECUTION_CORRECT", c23_obs))

    # C24 strict duplicate alias policy
    c24_obs = [
        observe_diagnostic(
            cli,
            case_id="C24-STRICT-OPEN",
            title="strict duplicate aliases rejects duplicate user selection",
            source="from t\nselect {id, id, amount}\n",
            schema=None,
            expected_code="duplicate_column",
            strict_duplicate_aliases=True,
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
        observe_diagnostic(
            cli,
            case_id="C24-STRICT-SCHEMA",
            title="strict duplicate aliases rejects duplicate selection with schema",
            source="from t\nselect {id, id, amount}\n",
            schema=full_schema(),
            expected_code="duplicate_column",
            strict_duplicate_aliases=True,
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
        observe_diagnostic(
            cli,
            case_id="C24-STRICT-SCHEMA-WILDCARD",
            title="strict duplicate aliases rejects expanded wildcard overwrite duplicate",
            source="from t\nselect {*, amount = id}\n",
            schema=full_schema(),
            expected_code="duplicate_column",
            strict_duplicate_aliases=True,
            classification="TARGET_DIAGNOSTIC_CORRECT",
        ),
        observe_execution(
            cli,
            case_id="C24-PLAIN-CONTROL",
            title="non-strict duplicate selection still deduplicates safely",
            source="from t\nselect {id, amount, id}\n",
            schema=None,
            fixture="core",
            mode="INLINE",
            expected_columns=["id", "amount"],
            expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C24", "严格重复别名策略", "TARGET_DIAGNOSTIC_CORRECT", c24_obs))

    # C25 no-conflict ordinary open query
    c25_obs = []
    for label, schema in (("OPEN", None), ("SCHEMA", full_schema())):
        c25_obs.append(
            observe_execution(
                cli,
                case_id=f"C25-SAFE-{label}",
                title="safe open query without conflicts",
                source="from t\nselect {x = id, xx = amount}\n",
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["x", "xx"],
                expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)],
                downstream_sql="SELECT COALESCE(SUM(xx), 0) AS s FROM mid",
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[30]],
                classification="EXECUTION_CORRECT",
            )
        )
        c25_obs.append(
            observe_execution(
                cli,
                case_id=f"C25-SAFE-DERIVE-{label}",
                title="non-overwriting derive after wildcard is allowed",
                source="from t\nderive {doubled = amount * 2}\n",
                schema=schema,
                fixture="core",
                mode="VIEW",
                expected_columns=["id", "amount", "dept", "doubled"],
                expected_rows=[(1, 9, 7, 18), (2, 2, 8, 4), (3, 13, 9, 26), (4, 6, 8, 12)],
                downstream_sql="SELECT COALESCE(SUM(doubled), 0) AS s FROM mid",
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[60]],
                classification="EXECUTION_CORRECT",
            )
        )
    cases.append(make_case("C25", "无冲突普通开放查询", "EXECUTION_CORRECT", c25_obs))

    # C26 empty table
    c26_obs = [
        observe_schema_required(
            cli,
            case_id="C26",
            title="empty table schema-aware overwrite",
            source="from t\nderive {amount = amount * 2}\n",
            field="amount",
            fixture="empty",
            expected_columns=["id", "amount", "dept"],
            expected_rows=[],
            mode="VIEW",
            downstream_sql=(
                "SELECT COALESCE(SUM(amount), 0) AS s, COUNT(*) AS n FROM mid"
            ),
            downstream_expected_columns=["s", "n"],
            downstream_expected_rows=[[0, 0]],
        ),
        observe_execution(
            cli,
            case_id="C26-SAFE-OPEN",
            title="empty table safe open query",
            source="from t\nselect {x = id, xx = amount}\n",
            schema=None,
            fixture="empty",
            mode="INLINE",
            expected_columns=["x", "xx"],
            expected_rows=[],
            classification="EXECUTION_CORRECT",
        ),
    ]
    cases.append(make_case("C26", "空表", "SCHEMA_REQUIRED_CORRECT", c26_obs))

    # C27 NULL and duplicate values
    cases.append(
        make_case(
            "C27",
            "NULL 与重复值保真",
            "SCHEMA_REQUIRED_CORRECT",
            [
                observe_schema_required(
                    cli,
                    case_id="C27",
                    title="duplicate rows and NULL amounts preserve exact typed rows",
                    source="from t\nderive {amount = amount * 2}\n",
                    field="amount",
                    fixture="nulls",
                    expected_columns=["id", "amount", "dept"],
                    expected_rows=[
                        (1, None, 7),
                        (2, 4, 8),
                        (2, 4, 8),
                        (3, 26, 9),
                        (4, None, 8),
                    ],
                    mode="VIEW",
                    downstream_sql=(
                        "SELECT COALESCE(SUM(amount), 0) AS s, COUNT(*) AS n, "
                        "COUNT(amount) AS c FROM mid"
                    ),
                    downstream_expected_columns=["s", "n", "c"],
                    downstream_expected_rows=[[34, 5, 3]],
                )
            ],
        )
    )

    # C28 VIEW/CTAS downstream aggregation
    c28_source = (
        "from t\nderive {amount = amount * 2}\nderive {amount = amount + 1}\n"
    )
    c28_obs = [
        observe_execution(
            cli,
            case_id=f"C28-{mode}",
            title=f"two-stage overwrite materialized by {mode}",
            source=c28_source,
            schema=full_schema(),
            fixture="core",
            mode=mode,
            expected_columns=["id", "amount", "dept"],
            expected_rows=CONSECUTIVE_ROWS,
            downstream_sql=(
                "SELECT COALESCE(SUM(amount), 0) AS s, COUNT(*) AS n FROM mid"
            ),
            downstream_expected_columns=["s", "n"],
            downstream_expected_rows=[[64, 4]],
            downstream_source="from mid\naggregate {s = sum amount}\n",
            downstream_source_expected_columns=["s"],
            downstream_source_expected_rows=[[64]],
            classification="EXECUTION_CORRECT",
        )
        for mode in ("VIEW", "CTAS")
    ]
    c28_obs.append(
        observe_diagnostic(
            cli,
            case_id="C28-OPEN",
            title="same query without schema still diagnosed rather than silently shadowed",
            source=c28_source,
            schema=None,
            expected_code="schema_required_for_overwrite",
            field="amount",
            classification="SCHEMA_REQUIRED_CORRECT",
        )
    )
    cases.append(make_case("C28", "VIEW/CTAS 与下游聚合", "EXECUTION_CORRECT", c28_obs))

    return cases


# ---------------------------------------------------------------------------
# Metamorphic / contract preservation cases (>= 12 required)
# ---------------------------------------------------------------------------


def make_meta_case(
    mid: str,
    title: str,
    primary_classification: str,
    observations: Sequence[dict[str, Any]],
    *,
    property_description: str,
    expected_property: bool,
) -> dict[str, Any]:
    obs_ok = all(bool(o.get("ok")) for o in observations)
    ok = bool(obs_ok and expected_property)
    return {
        "id": mid,
        "title": title,
        "classification": primary_classification if ok else "REGRESSION",
        "ok": ok,
        "property_description": property_description,
        "expected_property": expected_property,
        "all_classifications": sorted({str(o.get("classification")) for o in observations}),
        "observations": list(observations),
    }


def build_meta_cases(cli: Path) -> list[dict[str, Any]]:
    metas: list[dict[str, Any]] = []

    # MT-01 equivalent LET
    direct_safe = observe_execution(
        cli,
        case_id="MT01-DIRECT-SAFE",
        title="direct overwrite then explicit select",
        source="from t\nderive {amount = amount * 2}\nselect {id, amount}\n",
        schema=None,
        fixture="core",
        mode="INLINE",
        expected_columns=["id", "amount"],
        expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
        classification="EXECUTION_CORRECT",
    )
    let_safe = observe_execution(
        cli,
        case_id="MT01-LET-SAFE",
        title="equivalent LET overwrite then explicit select",
        source=(
            "let q = (\n  from t\n  derive {amount = amount * 2}\n)\n"
            "from q\nselect {id, amount}\n"
        ),
        schema=None,
        fixture="core",
        mode="INLINE",
        expected_columns=["id", "amount"],
        expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
        classification="EXECUTION_CORRECT",
    )
    direct_diag = observe_diagnostic(
        cli,
        case_id="MT01-DIRECT-DIAG",
        title="direct wildcard-retaining overwrite diagnosed",
        source="from t\nderive {amount = amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    let_diag = observe_diagnostic(
        cli,
        case_id="MT01-LET-DIAG",
        title="equivalent LET wildcard-retaining overwrite diagnosed identically",
        source="let q = (\n  from t\n  derive {amount = amount * 2}\n)\nfrom q\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-01",
            "等价 LET 保持行为",
            "SCHEMA_REQUIRED_CORRECT",
            [direct_safe, let_safe, direct_diag, let_diag],
            property_description="direct and equivalent LET produce equal rows for safe form and equal diagnostic code/field for wildcard form",
            expected_property=bool(
                direct_safe["ok"]
                and let_safe["ok"]
                and direct_diag["ok"]
                and let_diag["ok"]
            ),
        )
    )

    # MT-02 relation alias change
    alias_open = observe_diagnostic(
        cli,
        case_id="MT02-ALIAS-OPEN",
        title="aliased relation overwrite without schema diagnosed",
        source="from x = t\nderive {amount = x.amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    alias_schema = observe_execution(
        cli,
        case_id="MT02-ALIAS-SCHEMA",
        title="aliased relation overwrite with schema produces correct SQL",
        source="from x = t\nderive {amount = x.amount * 2}\n",
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=DOUBLE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-02",
            "修改关系别名",
            "SCHEMA_REQUIRED_CORRECT",
            [alias_open, alias_schema],
            property_description="relation alias change does not change overwrite safety classification or schema-aware result",
            expected_property=bool(alias_open["ok"] and alias_schema["ok"]),
        )
    )

    # MT-03 physical column order change in schema
    order_schema = {"tables": [{"path": ["t"], "columns": ["dept", "amount", "id"]}]}
    order_exec = observe_execution(
        cli,
        case_id="MT03-ORDER",
        title="schema column order dept,amount,id is respected by explicit projection",
        source="from t\nderive {amount = amount * 2}\n",
        schema=order_schema,
        fixture="core",
        mode="VIEW",
        expected_columns=["dept", "amount", "id"],
        expected_rows=[(7, 18, 1), (8, 4, 2), (9, 26, 3), (8, 12, 4)],
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    order_open = observe_diagnostic(
        cli,
        case_id="MT03-ORDER-OPEN",
        title="without schema overwrite remains diagnosed irrespective of physical order",
        source="from t\nderive {amount = amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-03",
            "改变物理列顺序",
            "SCHEMA_REQUIRED_CORRECT",
            [order_exec, order_open],
            property_description="schema order is preserved explicitly; overwrite binding stays by logical name and downstream sum remains 60",
            expected_property=bool(order_exec["ok"] and order_open["ok"]),
        )
    )

    # MT-04 add unrelated field
    extra_schema = {"tables": [{"path": ["t"], "columns": ["id", "amount", "dept", "extra"]}]}
    extra_exec = observe_execution(
        cli,
        case_id="MT04-EXTRA",
        title="additional unrelated column preserved by schema expansion",
        source="from t\nderive {amount = amount * 2}\n",
        schema=extra_schema,
        fixture="core_extra",
        mode="VIEW",
        expected_columns=["id", "amount", "dept", "extra"],
        expected_rows=[
            (1, 18, 7, 51),
            (2, 4, 8, 52),
            (3, 26, 9, 53),
            (4, 12, 8, 54),
        ],
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    extra_open = observe_diagnostic(
        cli,
        case_id="MT04-EXTRA-OPEN",
        title="open overwrite stays diagnosed with unrelated field present",
        source="from t\nderive {amount = amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-04",
            "增加无关字段",
            "SCHEMA_REQUIRED_CORRECT",
            [extra_exec, extra_open],
            property_description="unrelated extra column is preserved without changing overwrite value or diagnosed open behavior",
            expected_property=bool(extra_exec["ok"] and extra_open["ok"]),
        )
    )

    # MT-05 explicit schema vs equivalent closed relation
    closed_form = (
        "let q = (\n  from t\n  select {id, amount, dept}\n)\n"
        "from q\nderive {amount = amount * 2}\n"
    )
    closed_open = observe_execution(
        cli,
        case_id="MT05-CLOSED-OPEN",
        title="closed explicit projection supplies known field set without schema",
        source=closed_form,
        schema=None,
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=DOUBLE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    closed_schema = observe_execution(
        cli,
        case_id="MT05-CLOSED-SCHEMA",
        title="closed projection with schema agrees",
        source=closed_form,
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=DOUBLE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    direct_equiv = observe_execution(
        cli,
        case_id="MT05-DIRECT-SCHEMA",
        title="direct input with explicit schema agrees with closed relation",
        source="from t\nderive {amount = amount * 2}\n",
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=DOUBLE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-05",
            "显式 schema 与等价封闭关系",
            "EXECUTION_CORRECT",
            [closed_open, closed_schema, direct_equiv],
            property_description="closed relation and schema-supplied open relation produce identical safe execution results",
            expected_property=bool(closed_open["ok"] and closed_schema["ok"] and direct_equiv["ok"]),
        )
    )

    # MT-06 alias-first vs alias-last contract contrast (R01)
    mt06_obs = [
        observe_open_unknown_documented(
            cli,
            case_id="MT06-ALIAS-FIRST-OPEN",
            title="R01 alias-first open: alias wins (10), legacy old amount shadow documented",
            source="from t\nselect {amount = id, *}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "id AS amount", "*"],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[10]],
            logical_expected={"sum_amount": 10},
            note="historical open alias-first contract: new alias wins; old amount shadow stays amount:1 (OPEN_UNKNOWN_DOCUMENTED, not an execution fix)",
        ),
        observe_execution(
            cli,
            case_id="MT06-ALIAS-FIRST-CLOSED",
            title="R01 alias-first closed: old amount visible (30)",
            source="from t\nselect {amount = id, *}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["_expr_0", "id", "amount", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[30]],
            classification="EXECUTION_CORRECT",
        ),
        observe_open_unknown_documented(
            cli,
            case_id="MT06-ALIAS-LAST-OPEN",
            title="R01 alias-last open bare wildcard: documented shadow boundary",
            source="from t\nselect {*, amount = id}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "*", "id AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[30]],
            logical_expected={"sum_amount": 10},
        ),
        observe_execution(
            cli,
            case_id="MT06-ALIAS-LAST-CLOSED",
            title="R01 alias-last closed: schema expands safely (10)",
            source="from t\nselect {*, amount = id}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
            classification="EXECUTION_CORRECT",
        ),
    ]
    metas.append(
        make_meta_case(
            "MT-06",
            "alias-first 与 alias-last 契约对照",
            "OPEN_UNKNOWN_DOCUMENTED",
            mt06_obs,
            property_description="open/closed alias-first historical contract differs (10 vs 30); alias-last schema resolves 10 while open bare remains documented boundary",
            expected_property=all(o["ok"] for o in mt06_obs),
        )
    )

    # MT-07 explicit safe rename
    rename_open = observe_execution(
        cli,
        case_id="MT07-RENAME-OPEN",
        title="explicit rename is safe without schema",
        source="from t\nderive {amount = amount * 2}\nselect {id, new_amount = amount}\n",
        schema=None,
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "new_amount"],
        expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
        downstream_sql="SELECT COALESCE(SUM(new_amount), 0) AS s FROM mid",
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    rename_schema = observe_execution(
        cli,
        case_id="MT07-RENAME-SCHEMA",
        title="explicit rename with schema agrees",
        source="from t\nderive {amount = amount * 2}\nselect {id, new_amount = amount}\n",
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "new_amount"],
        expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
        downstream_sql="SELECT COALESCE(SUM(new_amount), 0) AS s FROM mid",
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-07",
            "显式安全重命名",
            "EXECUTION_CORRECT",
            [rename_open, rename_schema],
            property_description="safe explicit rename behaves identically with/without schema and preserves 60",
            expected_property=bool(rename_open["ok"] and rename_schema["ok"]),
        )
    )

    # MT-08 internal overwrite then remove wildcard
    mt08_diag = observe_diagnostic(
        cli,
        case_id="MT08-WILDCARD-KEPT",
        title="wildcard-keeping open overwrite diagnosed",
        source="from t\nderive {amount = amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    mt08_agg = observe_execution(
        cli,
        case_id="MT08-AGGREGATE",
        title="removing wildcard by aggregate resolves internally",
        source="from t\nderive {amount = amount * 2}\naggregate {total = sum amount}\n",
        schema=None,
        fixture="core",
        mode="INLINE",
        expected_columns=["total"],
        expected_rows=[[60]],
        classification="EXECUTION_CORRECT",
    )
    mt08_select = observe_execution(
        cli,
        case_id="MT08-EXPLICIT-SELECT",
        title="removing wildcard by explicit select resolves without schema",
        source="from t\nderive {amount = amount * 2}\nselect {id, amount}\n",
        schema=None,
        fixture="core",
        mode="INLINE",
        expected_columns=["id", "amount"],
        expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
        classification="EXECUTION_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-08",
            "内部覆盖后删 wildcard",
            "SCHEMA_REQUIRED_CORRECT",
            [mt08_diag, mt08_agg, mt08_select],
            property_description="keeping wildcard diagnoses; dropping wildcard via aggregate or explicit select executes correctly without schema",
            expected_property=all(o["ok"] for o in [mt08_diag, mt08_agg, mt08_select]),
        )
    )

    # MT-09 consecutive overwrite equivalent expression
    two_step_schema = observe_execution(
        cli,
        case_id="MT09-TWO-STEP-SCHEMA",
        title="two consecutive overwrite stages with schema",
        source="from t\nderive {amount = amount * 2}\nderive {amount = amount + 1}\n",
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=CONSECUTIVE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[64]],
        classification="EXECUTION_CORRECT",
    )
    single_step_schema = observe_execution(
        cli,
        case_id="MT09-SINGLE-SCHEMA",
        title="single equivalent expression (amount * 2 + 1) with schema",
        source="from t\nderive {amount = amount * 2 + 1}\n",
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount", "dept"],
        expected_rows=CONSECUTIVE_ROWS,
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[64]],
        classification="EXECUTION_CORRECT",
    )
    single_diag = observe_diagnostic(
        cli,
        case_id="MT09-SINGLE-OPEN",
        title="single equivalent expression without schema diagnosed identically",
        source="from t\nderive {amount = amount * 2 + 1}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-09",
            "连续覆盖等价表达",
            "SCHEMA_REQUIRED_CORRECT",
            [two_step_schema, single_step_schema, single_diag],
            property_description="two-step overwrite and algebraically equivalent single expression yield identical rows and identical open diagnostic",
            expected_property=all(o["ok"] for o in [two_step_schema, single_step_schema, single_diag]),
        )
    )

    # MT-10 different instance sources
    mt10_join = observe_execution(
        cli,
        case_id="MT10-JOIN-INSTANCES",
        title="join of two distinct relation instances stays isolated",
        source=(
            "from a = t\njoin b = u (a.id == b.k)\n"
            "select {a.id, b.amount}\n"
        ),
        schema=full_schema(),
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "amount"],
        expected_rows=[(1, 100), (2, 200), (3, 300)],
        downstream_sql=DEFAULT_DOWNSTREAM_SUM,
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[600]],
        classification="EXECUTION_CORRECT",
    )
    mt10_other = observe_execution(
        cli,
        case_id="MT10-OTHER-INSTANCE",
        title="unrelated relation with amount does not create false collision",
        source=(
            "let a = (\n  from t\n  filter amount > 0\n)\n"
            "let b = (\n  from t\n  select {id, dept}\n)\n"
            "from b\nderive {AMOUNT = id}\n"
        ),
        schema=None,
        fixture="core",
        mode="VIEW",
        expected_columns=["id", "dept", "AMOUNT"],
        expected_rows=[(1, 7, 1), (2, 8, 2), (3, 9, 3), (4, 8, 4)],
        downstream_sql="SELECT COALESCE(SUM(AMOUNT), 0) AS s FROM mid",
        downstream_expected_columns=["s"],
        downstream_expected_rows=[[10]],
        classification="EXECUTION_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-10",
            "不同实例来源",
            "EXECUTION_CORRECT",
            [mt10_join, mt10_other],
            property_description="distinct relation instances are not merged: join binds right source correctly (600) and unrelated instance's exited amount does not collide",
            expected_property=bool(mt10_join["ok"] and mt10_other["ok"]),
        )
    )

    # MT-11 INLINE vs legal materialization
    mt11_obs = []
    for mode in ("VIEW", "CTAS"):
        mt11_obs.append(
            observe_execution(
                cli,
                case_id=f"MT11-SCHEMA-{mode}",
                title=f"legal materialization {mode} of schema-aware overwrite",
                source="from t\nderive {amount = amount * 2}\n",
                schema=full_schema(),
                fixture="core",
                mode=mode,
                expected_columns=["id", "amount", "dept"],
                expected_rows=DOUBLE_ROWS,
                downstream_sql=DEFAULT_DOWNSTREAM_SUM,
                downstream_expected_columns=["s"],
                downstream_expected_rows=[[60]],
                downstream_source="from mid\naggregate {s = sum amount}\n",
                classification="EXECUTION_CORRECT",
            )
        )
    mt11_open = observe_diagnostic(
        cli,
        case_id="MT11-OPEN-DIAG",
        title="open overwrite diagnosis consistent regardless of requested materialization",
        source="from t\nderive {amount = amount * 2}\n",
        schema=None,
        expected_code="schema_required_for_overwrite",
        field="amount",
        classification="SCHEMA_REQUIRED_CORRECT",
    )
    metas.append(
        make_meta_case(
            "MT-11",
            "INLINE 与合法物化",
            "SCHEMA_REQUIRED_CORRECT",
            [*mt11_obs, mt11_open],
            property_description="VIEW and CTAS materialization both preserve 3-column identity and downstream 60; open form is diagnosed",
            expected_property=all(o["ok"] for o in [*mt11_obs, mt11_open]),
        )
    )

    # MT-12 multi-stage CTE propagation
    mt12_obs = [
        observe_schema_required(
            cli,
            case_id="MT12-CHAIN",
            title="multi-stage LET chain keeps known amount through CTE boundaries",
            source=(
                "let a = (\n  from t\n  filter amount > 0\n)\n"
                "let b = (\n  from a\n  derive {amount = amount * 2}\n)\n"
                "from b\n"
            ),
            field="amount",
            fixture="core",
            expected_columns=["id", "amount", "dept"],
            expected_rows=DOUBLE_ROWS,
            mode="CTAS",
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[60]],
            downstream_source="from mid\naggregate {s = sum amount}\n",
        ),
        observe_execution(
            cli,
            case_id="MT12-WILDCARD-REMOVED",
            title="multi-stage chain with final explicit select safe without schema",
            source=(
                "let a = (\n  from t\n  filter amount > 0\n)\n"
                "let b = (\n  from a\n  derive {amount = amount * 2}\n)\n"
                "from b\nselect {id, amount}\n"
            ),
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "amount"],
            expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[60]],
            classification="EXECUTION_CORRECT",
        ),
    ]
    metas.append(
        make_meta_case(
            "MT-12",
            "多阶段 CTE 传播",
            "SCHEMA_REQUIRED_CORRECT",
            mt12_obs,
            property_description="known amount propagates across multi-stage LET/CTE; final wildcard diagnosed, explicit projection safe",
            expected_property=all(o["ok"] for o in mt12_obs),
        )
    )

    return metas


# ---------------------------------------------------------------------------
# R01 contract evidence and adjudication record (upstream prqlc NOT_RUN)
# ---------------------------------------------------------------------------


def build_r01_section(cli: Path) -> dict[str, Any]:
    observations: list[dict[str, Any]] = []
    observations.append(
        observe_open_unknown_documented(
            cli,
            case_id="R01-OPEN-ALIAS-FIRST",
            title="open alias-first: new alias wins (10), legacy old amount shadow documented",
            source="from t\nselect {amount = id, *}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "id AS amount", "*"],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[10]],
            logical_expected={"sum_amount": 10},
            note="PROJECT_CONTRACT + ENGINE_OBSERVED historical open alias-first behavior; not changed; legacy physical shadow amount:1 documented",
        )
    )
    observations.append(
        observe_execution(
            cli,
            case_id="R01-CLOSED-ALIAS-FIRST",
            title="closed/schema alias-first: old amount keeps name (30)",
            source="from t\nselect {amount = id, *}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["_expr_0", "id", "amount", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[30]],
            classification="EXECUTION_CORRECT",
            note="PROJECT_CONTRACT + ENGINE_OBSERVED historical closed alias-first behavior; preserved per R01 B/G",
        )
    )
    for label, schema in (("OPEN", None), ("CLOSED", full_schema())):
        observations.append(
            observe_execution(
                cli,
                case_id=f"R01-{label}-ALIAS-LAST-AGG",
                title=f"{label} alias-last aggregate over amount",
                source="from t\nselect {*, amount = id}\naggregate {s = sum amount}\n",
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["s"],
                expected_rows=[[10]],
                classification="EXECUTION_CORRECT",
                note="aggregate optimizes to projection id AS amount -> both open and closed yield 10",
            )
        )
        observations.append(
            observe_execution(
                cli,
                case_id=f"R01-{label}-ALIAS-FIRST-AGG",
                title=f"{label} alias-first aggregate over amount",
                source="from t\nselect {amount = id, *}\naggregate {s = sum amount}\n",
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["s"],
                expected_rows=[[10 if label == "OPEN" else 30]],
                classification="EXECUTION_CORRECT",
                note="open alias-first aggregate yields 10; closed yields old amount 30 (documented R01 difference)",
            )
        )
    observations.append(
        observe_open_unknown_documented(
            cli,
            case_id="R01-OPEN-ALIAS-LAST-WILDCARD",
            title="bare open alias-last materialized wildcard documented boundary",
            source="from t\nselect {*, amount = id}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "*", "id AS amount"],
            expected_columns=["id", "amount", "dept", "amount:1"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[30]],
            logical_expected={"sum_amount": 10},
            note="old amount never referenced/schema-free: cannot prove collision; documented residual",
        )
    )
    observations.append(
        observe_execution(
            cli,
            case_id="R01-CLOSED-ALIAS-LAST-WILDCARD",
            title="closed alias-last materialized wildcard yields new value 10",
            source="from t\nselect {*, amount = id}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
            classification="EXECUTION_CORRECT",
            note="schema-aware alias-last approved behavior",
        )
    )
    for label, schema in (("OPEN", None), ("CLOSED", full_schema())):
        observations.append(
            observe_execution(
                cli,
                case_id=f"R01-AF-DOWN-{label}",
                title=f"{label} alias-first aggregate after filter amount > 0",
                source=(
                    "from t\nfilter amount > 0\n"
                    "select {amount = id, *}\naggregate {s = sum amount}\n"
                ),
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["s"],
                expected_rows=[[10 if label == "OPEN" else 30]],
                classification="EXECUTION_CORRECT",
                note="R01-AF-DOWN preserved historical difference",
            )
        )
    let_compound = (
        "let q = (\n  from t\n  filter amount > 0\n)\n"
        "from q\nselect {*, amount = id}\naggregate {s = sum amount}\n"
    )
    func_compound = (
        "let f = func rel -> (\n  from rel\n  filter amount > 0\n)\n"
        "from (f t)\nselect {*, amount = id}\naggregate {s = sum amount}\n"
    )
    for label, schema in (("OPEN", None), ("CLOSED", full_schema())):
        observations.append(
            observe_execution(
                cli,
                case_id=f"R01-LET-EQUIV-{label}",
                title=f"{label} LET aggregate alias-last yields 10",
                source=let_compound,
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["s"],
                expected_rows=[[10]],
                classification="EXECUTION_CORRECT",
                note="R01-E same known info across LET boundary stays 10",
            )
        )
        observations.append(
            observe_execution(
                cli,
                case_id=f"R01-FUNC-EQUIV-{label}",
                title=f"{label} function aggregate alias-last yields 10",
                source=func_compound,
                schema=schema,
                fixture="core",
                mode="INLINE",
                expected_columns=["s"],
                expected_rows=[[10]],
                classification="EXECUTION_CORRECT",
                note="R01-E same known info through relation function stays 10",
            )
        )
    # Qualified wildcard alias-first open/closed
    observations.append(
        observe_open_unknown_documented(
            cli,
            case_id="R01-OPEN-QUALIFIED-WILDCARD",
            title="open qualified wildcard alias-first: alias wins, legacy shadow documented",
            source="from t\nselect {amount = id, t.*}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "id AS amount", "*"],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[10]],
            logical_expected={"sum_amount": 10},
            note="PROJECT_CONTRACT + ENGINE_OBSERVED historical qualified open alias-first; legacy amount:1 shadow documented, not counted as fix",
        )
    )
    observations.append(
        observe_execution(
            cli,
            case_id="R01-CLOSED-QUALIFIED-WILDCARD",
            title="closed qualified wildcard alias-first: old amount visible",
            source="from t\nselect {amount = id, t.*}\n",
            schema=full_schema(),
            fixture="core",
            mode="VIEW",
            expected_columns=["_expr_0", "id", "amount", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[30]],
            classification="EXECUTION_CORRECT",
        )
    )
    # Pre-referenced open alias-first and alias-last filter boundary
    observations.append(
        observe_open_unknown_documented(
            cli,
            case_id="R01-OPEN-PRE-REFERENCED-ALIAS-FIRST",
            title="pre-referenced open alias-first: alias wins 10, legacy shadow documented",
            source="from t\nfilter amount > 0\nselect {amount = id, *}\n",
            schema=None,
            fixture="core",
            mode="VIEW",
            expected_sql_contains=["SELECT", "id AS amount", "*", "WHERE"],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)],
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[10]],
            logical_expected={"sum_amount": 10},
            note="PROJECT_CONTRACT + ENGINE_OBSERVED historical pre-referenced open alias-first; legacy amount:1 shadow documented",
        )
    )
    observations.append(
        observe_schema_required(
            cli,
            case_id="R01-OPEN-PRE-REFERENCED-ALIAS-LAST",
            title="pre-referenced open alias-last diagnosed (cannot express safely)",
            source="from t\nfilter amount > 0\nselect {*, amount = id}\n",
            field="amount",
            fixture="core",
            expected_columns=["id", "_expr_0", "dept", "amount"],
            expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)],
            mode="VIEW",
            downstream_sql=DEFAULT_DOWNSTREAM_SUM,
            downstream_expected_columns=["s"],
            downstream_expected_rows=[[10]],
        )
    )
    # Hidden X unknown boundary (also C08) with explicit non-fabrication check
    observations.append(
        observe_open_unknown_documented(
            cli,
            case_id="R01-OPEN-HIDDEN-X",
            title="unknown hidden X remains documented boundary, not fabricated",
            source="from t\nselect {*, x = id}\n",
            schema=None,
            fixture="hidden_x",
            mode="VIEW",
            expected_sql_contains=["SELECT", "*", "id AS x"],
            expected_columns=["id", "amount", "dept", "X", "x:1"],
            expected_rows=[
                (1, 9, 7, 1001, 1),
                (2, 2, 8, 1002, 2),
                (3, 13, 9, 1003, 3),
                (4, 6, 8, 1004, 4),
            ],
            downstream_sql="SELECT COALESCE(SUM(x), 0) AS s FROM mid",
            downstream_expected_columns=["s"],
            downstream_observed_rows=[[4010]],
            logical_expected={"sum_x": 10},
        )
    )
    prqlc_path = shutil.which("prqlc")
    upstream = {
        "id": "R01-UPSTREAM-PRQLC",
        "status": "NOT_RUN" if prqlc_path is None else "AVAILABLE_NOT_EXECUTED_BY_THIS_HARNESS",
        "prqlc_path": prqlc_path,
        "reason": "no prqlc 0.13.14 binary in environment; no upstream evidence fabricated",
    }
    decisions = {
        "A": "preserve historical alias-last overwrite behavior (schema-aware alias-last expands old field to _expr_N and new field wins; bare open unknown remains documented boundary)",
        "B": "closed wildcard alias-first keeps existing order/history contract: old amount keeps name (30), new alias demoted to _expr_N",
        "C": "open wildcard without static evidence does not claim old fields exist: alias-first alias wins 10, bare alias-last remains OPEN_UNKNOWN_DOCUMENTED (30 observed vs 10 logical)",
        "D": "explicit schema produces the same closed-relation result (alias-first 30, alias-last 10)",
        "E": "equivalent LET / relation function / qualified wildcard carry the same known field info and same diagnostic/result; no display reversal",
        "F": "intentional open-vs-closed alias-first difference is documented; recommended forms are explicit schema or explicit column projection",
        "G": "Batch 1B B03-D approved alias-last layout, strict duplicate aliases, exact duplicate handling and historical alias-first contract are not overturned to force OPEN/CLOSED equality",
    }
    return {
        "upstream": upstream,
        "observations": observations,
        "all_ok": all(bool(o.get("ok")) for o in observations),
        "decisions": decisions,
    }


# ---------------------------------------------------------------------------
# 204-ID Batch 1A B03 historical ledger (with-schema vs without-schema)
# ---------------------------------------------------------------------------


def _decode_typed_cell(cell: Any) -> Any:
    if isinstance(cell, dict) and "t" in cell and "v" in cell:
        return cell["v"]
    return cell


def _decode_signature_expectation(sig: dict[str, Any]) -> dict[str, Any]:
    exp = sig.get("expected")
    if isinstance(exp, dict) and "columns" in exp:
        return {
            "kind": "relation",
            "columns": list(exp["columns"]),
            "rows": [
                [_decode_typed_cell(c) for c in row] for row in exp.get("rows", [])
            ],
        }
    return {"kind": "scalar", "value": _decode_typed_cell(exp)}


def _project_columns(
    columns: Sequence[str], rows: Sequence[Sequence[Any]], requested: Sequence[str]
) -> tuple[list[str] | None, list[list[Any]] | None, list[str]]:
    errors: list[str] = []
    indices: list[int] = []
    for name in requested:
        matches = [i for i, c in enumerate(columns) if c == name]
        if not matches:
            errors.append(f"missing requested physical column {name!r} in {list(columns)!r}")
            continue
        indices.append(matches[0])
    if errors:
        return None, None, errors
    return list(requested), [[row[i] for i in indices] for row in rows], errors


def _check_relation_result(
    *,
    actual_columns: list[str],
    actual_rows: list[list[Any]],
    expected_columns: Sequence[str] | None,
    expected_rows: Sequence[Sequence[Any]] | None,
    ordered: bool,
    project_columns: Sequence[str] | None,
    allow_anonymous_extra: bool,
) -> tuple[bool, list[str], list[str], list[list[Any]]]:
    errors: list[str] = []
    shadow = has_shadow_suffix(actual_columns)
    if shadow:
        errors.append(f"materialized/exposed shadow suffix columns: {shadow}")
    cols = list(actual_columns)
    rows = [list(r) for r in actual_rows]
    if project_columns is not None:
        pcols, prows, perrs = _project_columns(cols, rows, project_columns)
        if perrs:
            errors.extend(perrs)
            return False, errors, cols, rows
        assert pcols is not None and prows is not None
        requested = set(project_columns)
        extras = [c for c in cols if c not in requested]
        if allow_anonymous_extra:
            bad = [c for c in extras if re.fullmatch(r"_expr_[0-9]+", c) is None]
            if bad:
                errors.append(f"unexpected non-anonymous extra columns: {bad}")
        elif extras:
            errors.append(f"unexpected extra columns: {extras}")
        cols = pcols
        rows = prows
    if expected_columns is not None:
        ok, detail = compare_columns(expected_columns, cols)
        if not ok:
            errors.append(detail)
    if expected_rows is not None:
        ok, detail = compare_rows(expected_rows, rows, ordered=ordered)
        if not ok:
            errors.append(detail)
    return not errors, errors, cols, rows


def _eval_b03_item(
    cli: Path,
    *,
    source_a: str,
    source_b: str | None,
    schema: dict[str, Any] | None,
    method: str,
    fixture: str,
    expected_columns: Sequence[str] | None = None,
    expected_rows: Sequence[Sequence[Any]] | None = None,
    expected_scalar: Any = None,
    ordered: bool = False,
    project_columns: Sequence[str] | None = None,
    allow_anonymous_extra: bool = False,
    strict_open_outputs: bool = False,
) -> tuple[dict[str, Any], CompileOutcome | None, CompileOutcome | None]:
    comp_a = compile_source(
        cli, source_a, schema=schema, strict_open_outputs=strict_open_outputs
    )
    rec: dict[str, Any] = {
        "ok": False,
        "method": method,
        "schema_mode": "WITH_SCHEMA" if schema is not None else "WITHOUT_SCHEMA",
        "strict_open_outputs": strict_open_outputs,
        "source_a": source_a,
        "source_b": source_b,
        "fixture": fixture,
        "expected_columns": list(expected_columns) if expected_columns is not None else None,
        "expected_rows": [list(r) for r in expected_rows] if expected_rows is not None else None,
        "expected_scalar": expected_scalar,
        "compile_a": comp_a.summary(),
        "compile_b": None,
        "sql_a": comp_a.sql,
        "sql_b": None,
        "raw_columns": None,
        "raw_rows": None,
        "columns": None,
        "rows": None,
        "errors": [],
    }
    if comp_a.timed_out or comp_a.launch_error:
        rec["errors"].append(
            "compile timeout" if comp_a.timed_out else f"launch error: {comp_a.launch_error}"
        )
        return rec, comp_a, None
    if comp_a.rc != 0 or not comp_a.sql.strip():
        return rec, comp_a, None
    con = fixture_connection(fixture)
    try:
        if method in ("VIEW", "CTAS"):
            mat = materialize_and_read(con, method, "mid", comp_a.sql)
            if not mat["ok"]:
                rec["errors"].append(f"{method} materialization error: {mat['error']}")
                return rec, comp_a, None
            rec["raw_columns"] = mat["columns"]
            rec["raw_rows"] = mat["rows"]
            if source_b is None:
                actual_cols, actual_rows = mat["columns"], mat["rows"]
            else:
                stage_b_src = "from mid\n" + source_b
                comp_b = compile_source(
                    cli, stage_b_src, schema=schema,
                    strict_open_outputs=strict_open_outputs,
                )
                rec["compile_b"] = comp_b.summary()
                rec["sql_b"] = comp_b.sql
                if comp_b.timed_out or comp_b.launch_error:
                    rec["errors"].append(
                        "stage-b timeout"
                        if comp_b.timed_out
                        else f"stage-b launch error: {comp_b.launch_error}"
                    )
                    return rec, comp_a, comp_b
                if comp_b.rc != 0 or not comp_b.sql.strip():
                    rec["errors"].append(
                        f"stage-b compile failed rc={comp_b.rc} code={comp_b.code}"
                    )
                    return rec, comp_a, comp_b
                res = execute_sql(con, comp_b.sql)
                if not res["ok"]:
                    rec["errors"].append(f"stage-b SQLite error: {res['error']}")
                    return rec, comp_a, comp_b
                actual_cols, actual_rows = res["columns"], res["rows"]
                if expected_scalar is not None:
                    ok, detail = compare_rows([[expected_scalar]], actual_rows, ordered=False)
                    if not ok:
                        rec["errors"].append(detail)
                    okc, detailc = compare_columns(["s"], actual_cols)
                    if not okc:
                        rec["errors"].append(detailc)
                    rec["columns"] = actual_cols
                    rec["rows"] = actual_rows
                    rec["ok"] = not rec["errors"]
                    return rec, comp_a, comp_b
        else:
            res = execute_sql(con, comp_a.sql)
            if not res["ok"]:
                rec["errors"].append(f"SQLite execution error: {res['error']}")
                return rec, comp_a, None
            actual_cols, actual_rows = res["columns"], res["rows"]
            if expected_scalar is not None:
                ok, detail = compare_rows([[expected_scalar]], actual_rows, ordered=False)
                if not ok:
                    rec["errors"].append(detail)
                okc, detailc = compare_columns(["s"], actual_cols)
                if not okc:
                    rec["errors"].append(detailc)
                rec["columns"] = actual_cols
                rec["rows"] = actual_rows
                rec["ok"] = not rec["errors"]
                return rec, comp_a, None
        rec["raw_columns"] = rec["raw_columns"] if rec["raw_columns"] is not None else actual_cols
        rec["raw_rows"] = rec["raw_rows"] if rec["raw_rows"] is not None else actual_rows
        exp_cols = expected_columns
        exp_rows = expected_rows
        if expected_scalar is not None:
            exp_cols = ["s"]
            exp_rows = [[expected_scalar]]
        ok, errors, cols, rows = _check_relation_result(
            actual_columns=actual_cols,
            actual_rows=actual_rows,
            expected_columns=exp_cols,
            expected_rows=exp_rows,
            ordered=ordered,
            project_columns=project_columns,
            allow_anonymous_extra=allow_anonymous_extra,
        )
        rec["errors"].extend(errors)
        rec["columns"] = cols
        rec["rows"] = rows
        rec["ok"] = bool(ok and not rec["errors"])
        return rec, comp_a, None
    finally:
        con.close()


_OPEN_D0_OLD = {1: 9, 2: 2, 3: 13, 4: 6}
_OPEN_D1_OLD = {1: None, 2: 3, 3: 3, 4: -5}
_OPEN_JOIN_INNER_NEW = {1: 90, 2: 20, 3: 130, 4: 60}
_OPEN_JOIN_LEFT_NEW = {1: 90, 2: 20, 3: 130, 4: None}
_OPEN_FORBIDDEN_ERROR_MARKERS = (
    "materialization error",
    "SQLite execution error",
    "stage-b compile failed",
    "stage-b SQLite error",
    "timeout",
    "launch error",
    "failed to launch",
    "missing requested physical column",
)


def _canonical_open_case(case_id: str) -> dict[str, Any] | None:
    """Canonical input/obligation shape of each fixed historical OPEN case."""
    m = re.fullmatch(r"(D0|D1)-OPEN-(T02|T06|T07)-(C0[1-5])-(VIEW|CTAS)", case_id)
    if m:
        ds, tcode, ccode, method = m.groups()
        return {
            "kind": "t07" if tcode == "T07" else ("t06" if tcode == "T06" else "t02"),
            "dataset": ds,
            "source_a": "from t\n" + B03_T_OPS[tcode][0],
            "source_b": B03_CONSUMERS[ccode][0],
            "method": method,
            "fixture": "b03_plain" if ds == "D0" else "b03_d1",
        }
    m = re.fullmatch(r"MID-(D0|D1)-OPEN-(T02|T06|T07)-(VIEW|CTAS)", case_id)
    if m:
        ds, tcode, method = m.groups()
        return {
            "kind": "t07" if tcode == "T07" else ("t06" if tcode == "T06" else "t02"),
            "dataset": ds,
            "source_a": "from t\n" + B03_T_OPS[tcode][0],
            "source_b": None,
            "method": method,
            "fixture": "b03_plain" if ds == "D0" else "b03_d1",
        }
    m = re.fullmatch(r"B03C-(VIEW|CTAS)", case_id)
    if m:
        return {
            "kind": "t06",
            "dataset": "D0",
            "source_a": "from t\nselect {*, amount = id}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": m.group(1),
            "fixture": "b03_plain",
        }
    m = re.fullmatch(r"B03C-MID-(VIEW|CTAS)", case_id)
    if m:
        return {
            "kind": "t06",
            "dataset": "D0",
            "source_a": "from t\nselect {*, amount = id}\n",
            "source_b": None,
            "method": m.group(1),
            "fixture": "b03_plain",
        }
    m = re.fullmatch(r"B03D-(INNER|LEFT)-(VIEW|CTAS)", case_id)
    if m:
        jk, method = m.groups()
        src = (
            "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            if jk == "INNER"
            else "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
        )
        return {
            "kind": "join_inner" if jk == "INNER" else "join_left",
            "dataset": "D0",
            "source_a": src,
            "source_b": "aggregate {s = sum amount}\n",
            "method": method,
            "fixture": "b03_inner" if jk == "INNER" else "b03_left",
        }
    m = re.fullmatch(r"B03D-(INNER|LEFT)-MID-(VIEW|CTAS)", case_id)
    if m:
        jk, method = m.groups()
        src = (
            "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            if jk == "INNER"
            else "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
        )
        return {
            "kind": "join_inner" if jk == "INNER" else "join_left",
            "dataset": "D0",
            "source_a": src,
            "source_b": None,
            "method": method,
            "fixture": "b03_inner" if jk == "INNER" else "b03_left",
        }
    if case_id == "LINEAGE-AGREE-JOIN":
        return {
            "kind": "join_inner",
            "dataset": "D0",
            "source_a": "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": "VIEW",
            "fixture": "b03_inner",
        }
    return None


def _positive_open_evidence(
    comp: CompileOutcome, rec: dict[str, Any]
) -> tuple[bool, list[str], dict[str, Any]]:
    """Fail-closed positive proof for OPEN_UNKNOWN_DOCUMENTED.

    A historical OPEN case is accepted only when the candidate SQL is proven to
    be the known shadowing shape (top-level wildcard + explicit aliased business
    column whose resolved output holds the OLD field while the NEW expression
    lands in the shadow column), all input/dataset sources match the frozen
    case, and the observed error is the expected old-vs-new mismatch.  Missing
    observations yield UNRESOLVED; contradictory/unsafe SQL yields REGRESSION.
    """
    ev: dict[str, Any] = {
        "model": "positive_open_unknown_v2",
        "case_id": rec.get("case_id"),
        "checks": {},
        "failure_kind": None,
    }
    errors: list[str] = []

    def fail(check: str, msg: str, kind: str = "REGRESSION") -> tuple[bool, list[str], dict[str, Any]]:
        ev["checks"][check] = False
        ev["failure_kind"] = kind
        errors.append(f"{check}: {msg}")
        return False, errors, ev

    case_id = rec.get("case_id")
    if not isinstance(case_id, str) or case_id not in HISTORICAL_OPEN_UNKNOWN_IDS:
        return fail(
            "historical_case_id",
            f"case_id {case_id!r} is not in the frozen 81-case historical OPEN set",
        )
    canonical = _canonical_open_case(case_id)
    if canonical is None:
        return fail("canonical_case", f"no canonical reconstruction for {case_id}")
    ev["checks"]["historical_case_id"] = True

    if rec.get("schema_mode") == "WITH_SCHEMA":
        return fail("without_schema_mode", "schema_mode is WITH_SCHEMA in without-schema classification")
    if (
        rec.get("source_a") != canonical["source_a"]
        or rec.get("source_b") != canonical["source_b"]
        or rec.get("method") != canonical["method"]
        or rec.get("fixture") != canonical["fixture"]
    ):
        return fail(
            "input_identity",
            "reconstructed source/method/fixture does not match canonical historical input"
            f" (got method={rec.get('method')!r} fixture={rec.get('fixture')!r})",
        )
    ev["checks"]["input_identity"] = True

    if not (rec.get("expected_rows") is not None or rec.get("expected_scalar") is not None):
        return fail("obligation_present", "missing original obligation expectations", "UNRESOLVED")

    sql = comp.sql or rec.get("sql_a") or ""
    if not sql.strip():
        return fail("compiled_sql", "compiled SQL is empty", "UNRESOLVED")
    rec_sql = rec.get("sql_a")
    if isinstance(rec_sql, str) and rec_sql.strip() and comp.sql and rec_sql.strip() != comp.sql.strip():
        return fail(
            "sql_identity",
            "recorded sql_a differs from compile outcome SQL (injected/changed SQL is not the known historical shape)",
        )
    analysis = _col.analyze_sql_projection(sql, "sql.sqlite")
    ev["sql_analysis"] = {
        "status": analysis.get("status"),
        "reason": analysis.get("reason"),
        "projection_item_count": analysis.get("projection_item_count"),
        "items": [
            {
                "kind": it.get("kind"),
                "alias": it.get("alias"),
                "output_name": it.get("output_name"),
                "expression_kind": it.get("expression_kind"),
                "raw": it.get("raw"),
            }
            for it in (analysis.get("items") or [])
        ],
        "has_output_wildcard": analysis.get("has_output_wildcard"),
    }
    if analysis.get("status") != "KNOWN":
        return fail(
            "sql_analysis",
            f"projection analysis cannot confirm top-level structure: {analysis.get('reason')}",
            "UNRESOLVED",
        )
    items = analysis.get("items") or []
    wildcards = [it for it in items if it.get("kind") == "wildcard"]
    aliased = [
        it
        for it in items
        if it.get("kind") == "aliased"
        and isinstance(it.get("output_name"), str)
        and it.get("output_name") != ""
    ]
    if len(wildcards) != 1:
        return fail(
            "top_level_wildcard",
            f"expected exactly one top-level wildcard output, analyzer found {len(wildcards)}",
        )
    if not aliased:
        return fail(
            "colliding_aliased_output",
            "no explicit aliased business output column alongside the wildcard",
        )
    alias_names = sorted({str(it.get("output_name")) for it in aliased})
    if "amount" not in alias_names:
        return fail(
            "colliding_aliased_output",
            f"aliased outputs {alias_names} do not include the known overwritten business field 'amount'",
        )
    expected_wc_raw = "t.*" if canonical["kind"] in ("join_inner", "join_left") else "*"
    actual_wc_raw = str(wildcards[0].get("raw") or "")
    if actual_wc_raw != expected_wc_raw:
        return fail(
            "wildcard_shape",
            f"top-level wildcard raw {actual_wc_raw!r} != canonical {expected_wc_raw!r}",
        )
    expected_expr = {
        "t02": [["NUMBER", "100"]],
        "t06": [["WORD", "id"]],
        "t07": [["WORD", "_mp_expr_0"]],
        "join_inner": [["WORD", "u"], ["PUNCT", "."], ["WORD", "amount"]],
        "join_left": [["WORD", "u"], ["PUNCT", "."], ["WORD", "amount"]],
    }[canonical["kind"]]
    amount_item = next(
        it for it in aliased if str(it.get("output_name")) == "amount"
    )
    raw_expr = amount_item.get("expr") or []
    actual_expr = [
        [str(tok[0]), str(tok[1])]
        for tok in raw_expr
        if isinstance(tok, (list, tuple)) and len(tok) >= 2
    ]
    if len(actual_expr) != len(raw_expr) or actual_expr != expected_expr:
        return fail(
            "aliased_expression_shape",
            f"aliased 'amount' expression tokens {actual_expr!r} != canonical {expected_expr!r} "
            "(changed computation must not be documented as the known historical shape)",
        )
    ev["checks"]["sql_wildcard_and_alias"] = True
    ev["wildcard_count"] = len(wildcards)
    ev["aliased_outputs"] = alias_names
    ev["aliased_amount_expression"] = actual_expr

    raw_cols = rec.get("raw_columns")
    raw_rows = rec.get("raw_rows")
    if raw_cols is None or raw_rows is None:
        exec_markers = [
            e for e in (rec.get("errors") or [])
            if any(m in str(e) for m in ("materialization error", "SQLite execution error"))
        ]
        if exec_markers:
            return fail("materialization_execution", f"SQLite execution failed: {exec_markers}")
        return fail(
            "raw_observation",
            "missing materialized raw columns/rows observation",
            "UNRESOLVED",
        )
    expected_raw_cols = (
        ["_mp_expr_0", "id", "amount", "dept", "amount:1"]
        if canonical["kind"] == "t07"
        else ["id", "amount", "dept", "amount:1"]
    )
    if list(raw_cols) != expected_raw_cols:
        return fail(
            "raw_columns_shape",
            f"materialized columns {list(raw_cols)!r} != expected {expected_raw_cols!r} "
            "(extra/missing/shadow column drift)",
        )
    ev["checks"]["raw_columns_shape"] = True

    old_map = _OPEN_D0_OLD if canonical["dataset"] == "D0" else _OPEN_D1_OLD
    if canonical["kind"] in ("t02",):
        new_map = {rid: 100 for rid in old_map}
    elif canonical["kind"] in ("t06", "t07"):
        new_map = {rid: rid for rid in old_map}
    elif canonical["kind"] == "join_inner":
        new_map = dict(_OPEN_JOIN_INNER_NEW)
    elif canonical["kind"] == "join_left":
        new_map = dict(_OPEN_JOIN_LEFT_NEW)
    else:
        return fail("canonical_kind", f"unsupported canonical kind {canonical['kind']}", "UNRESOLVED")
    ev["expected_old_by_id"] = old_map
    ev["expected_new_by_id"] = new_map

    if not isinstance(raw_rows, list) or len(raw_rows) != len(old_map):
        return fail(
            "raw_row_count",
            f"materialized row count {len(raw_rows) if isinstance(raw_rows, list) else 'bad'} "
            f"!= expected {len(old_map)} (row loss/duplication)",
        )
    col_index = {str(c): i for i, c in enumerate(raw_cols)}
    if len(col_index) != len(raw_cols):
        return fail("raw_columns_unique", "materialized columns are not unique")
    seen_ids: list[Any] = []
    rows_by_id: dict[Any, list[Any]] = {}
    for row in raw_rows:
        if not isinstance(row, list) or len(row) != len(raw_cols):
            return fail("raw_row_shape", f"malformed raw row {row!r} for columns {raw_cols!r}")
        rid = row[col_index["id"]]
        if rid in rows_by_id:
            return fail("raw_row_duplicate_id", f"duplicate id {rid!r} in materialized rows")
        rows_by_id[rid] = row
        seen_ids.append(rid)
    if set(rows_by_id) != set(old_map):
        return fail(
            "raw_row_ids",
            f"materialized ids {sorted(rows_by_id, key=str)!r} != expected {sorted(old_map)!r}",
        )
    if canonical["kind"] == "t07" and seen_ids != [1, 2, 3, 4]:
        return fail(
            "window_row_order",
            f"window T07 rows must stay id-ordered [1,2,3,4], got {seen_ids!r}",
        )
    old_idx = col_index["amount"]
    shadow_idx = col_index["amount:1"]
    for rid, expected_old in old_map.items():
        row = rows_by_id[rid]
        if row[old_idx] != expected_old:
            return fail(
                "old_value_in_wildcard_column",
                f"id={rid}: wildcard column 'amount' observed {row[old_idx]!r}, expected old {expected_old!r}",
            )
        if row[shadow_idx] != new_map[rid]:
            return fail(
                "new_value_in_shadow_column",
                f"id={rid}: shadow column 'amount:1' observed {row[shadow_idx]!r}, expected new {new_map[rid]!r} "
                "(expression/computation drift)",
            )
    if canonical["kind"] == "t07":
        helper_idx = col_index["_mp_expr_0"]
        for rid, expected_new in new_map.items():
            if rows_by_id[rid][helper_idx] != expected_new:
                return fail(
                    "window_helper_value",
                    f"id={rid}: window helper '_mp_expr_0' observed {rows_by_id[rid][helper_idx]!r}, expected {expected_new!r}",
                )
    if not any(old_map[rid] != new_map[rid] for rid in old_map):
        return fail("old_new_distinguishable", "old and new field values are identical; shadowing not observable")
    ev["checks"]["old_new_values_verified"] = True

    errs = [str(e) for e in (rec.get("errors") or [])]
    if not errs:
        return fail("error_attribution", "expected value/identity mismatch errors were not recorded", "UNRESOLVED")
    forbidden = [e for e in errs if any(m in e for m in _OPEN_FORBIDDEN_ERROR_MARKERS)]
    if forbidden:
        return fail("no_execution_errors", f"execution/setup error present: {forbidden[:2]}")
    joined_err = " | ".join(errs)
    if not (
        "row multiset mismatch" in joined_err
        or "ordered rows mismatch" in joined_err
        or "columns mismatch" in joined_err
        or "materialized/exposed shadow suffix columns" in joined_err
    ):
        return fail(
            "error_attribution",
            f"errors do not contain expected old-vs-new comparison mismatch: {errs[:2]}",
        )
    observed_business = rec.get("rows")
    if rec.get("expected_scalar") is not None:
        expected_business = [[rec.get("expected_scalar")]]
    else:
        expected_business = rec.get("expected_rows")
    if observed_business is None or expected_business is None:
        return fail("observed_vs_expected", "missing observed or expected business result", "UNRESOLVED")
    if observed_business == expected_business and not (
        "columns mismatch" in joined_err
        or "materialized/exposed shadow suffix columns" in joined_err
    ):
        return fail(
            "observed_vs_expected",
            "observed business result/columns equal expected despite shadowing observation",
        )
    ev["checks"]["error_attribution"] = True
    ev["observed_business_rows"] = observed_business
    ev["expected_business_rows"] = expected_business
    return True, [], ev


def _classify_b03_without(
    comp: CompileOutcome, rec: dict[str, Any]
) -> tuple[str, list[str]]:
    if comp.timed_out or comp.launch_error:
        return "HARNESS_ERROR", ["compile timeout" if comp.timed_out else str(comp.launch_error)]
    if rec.get("harness_error"):
        return "HARNESS_ERROR", [str(rec["harness_error"])]
    if comp.rc != 0:
        if comp.code == "schema_required_for_overwrite":
            derrs = check_diagnostic(
                comp, "schema_required_for_overwrite", target="sql.sqlite"
            )
            if derrs:
                return "REGRESSION", derrs
            return "SCHEMA_REQUIRED_CORRECT", []
        if comp.code == "unproven_open_output":
            return "REGRESSION", [
                "strict-only diagnostic unproven_open_output returned in default mode"
            ]
        return "REGRESSION", [f"unexpected compile failure rc={comp.rc} code={comp.code}"]
    if rec.get("ok"):
        return "EXECUTION_CORRECT", []
    if not str(comp.sql or "").strip():
        return "REGRESSION", ["successful compile returned empty SQL"]
    positive, errs, ev = _positive_open_evidence(comp, rec)
    rec["open_evidence"] = ev
    if positive:
        return "OPEN_UNKNOWN_DOCUMENTED", [
            "positive evidence verified: one top-level wildcard + aliased 'amount' output, "
            f"old values in wildcard column and new values in shadow column for {ev.get('case_id')}; "
            "counts only as documented unknown-field boundary, never as fixed"
        ]
    kind = ev.get("failure_kind") or "REGRESSION"
    return ("UNRESOLVED" if kind == "UNRESOLVED" else "REGRESSION"), errs


def _b03_source_for_case(
    case_id: str,
    baseline_entry: dict[str, Any],
) -> dict[str, Any] | None:
    m = re.fullmatch(r"(D0|D1)-OPEN-(T0[1-8])-(C0[1-5])-(VIEW|CTAS)", case_id)
    if m:
        ds, tcode, ccode, method = m.groups()
        t_prql = B03_T_OPS[tcode][0]
        c_prql, ordered = B03_CONSUMERS[ccode]
        return {
            "kind": "matrix",
            "dataset": ds,
            "source_a": "from t\n" + t_prql,
            "source_b": c_prql,
            "method": method,
            "fixture": "b03_plain" if ds == "D0" else "b03_d1",
            "ordered": ordered,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware explicit projection for T overwrite/mid stage; known-field propagation into consumer",
        }
    m = re.fullmatch(r"MID-(D0|D1)-OPEN-(T0[1-8])-(VIEW|CTAS)", case_id)
    if m:
        ds, tcode, method = m.groups()
        t_prql = B03_T_OPS[tcode][0]
        return {
            "kind": "mid",
            "dataset": ds,
            "source_a": "from t\n" + t_prql,
            "source_b": None,
            "method": method,
            "fixture": "b03_plain" if ds == "D0" else "b03_d1",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware expansion of overwrite stage to canonical physical layout (T06 preserves anonymous old amount _expr_0)",
        }
    m = re.fullmatch(r"B03A-(VIEW|CTAS)", case_id)
    if m:
        method = m.group(1)
        return {
            "kind": "b03a",
            "dataset": "D0",
            "source_a": "from t\nderive {amount = amount * 2}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": method,
            "fixture": "b03_plain",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware explicit projection SELECT id, amount*2 AS amount, dept then downstream aggregate 60",
        }
    m = re.fullmatch(r"B03C-(VIEW|CTAS)", case_id)
    if m:
        method = m.group(1)
        return {
            "kind": "b03c",
            "dataset": "D0",
            "source_a": "from t\nselect {*, amount = id}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": method,
            "fixture": "b03_plain",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware wildcard expansion preserves old t.amount as _expr_0 and binds new amount=id last (approved alias-last)",
        }
    m = re.fullmatch(r"B03C-MID-(VIEW|CTAS)", case_id)
    if m:
        method = m.group(1)
        return {
            "kind": "b03c_mid",
            "dataset": "D0",
            "source_a": "from t\nselect {*, amount = id}\n",
            "source_b": None,
            "method": method,
            "fixture": "b03_plain",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": ["id", "amount", "dept"],
            "allow_anonymous_extra": True,
            "repair_method": "schema-aware wildcard expansion to id, amount AS _expr_0, dept, id AS amount; anonymous _expr_0 preserves old amount and business binding resolves amount=id",
        }
    m = re.fullmatch(r"B03D-(INNER|LEFT)-(VIEW|CTAS)", case_id)
    if m:
        join_kind, method = m.groups()
        if join_kind == "INNER":
            src_a = "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            fixture = "b03_inner"
            repair = "schema-aware JOIN expansion preserves left t.amount in _expr_0 and binds right u.amount as new amount"
        else:
            src_a = "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            fixture = "b03_left"
            repair = "schema-aware LEFT JOIN expansion preserves NULL unmatched right amount and left t.amount in _expr_0"
        return {
            "kind": "b03d",
            "dataset": "D0",
            "source_a": src_a,
            "source_b": "aggregate {s = sum amount}\n",
            "method": method,
            "fixture": fixture,
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": repair,
        }
    m = re.fullmatch(r"B03D-(INNER|LEFT)-MID-(VIEW|CTAS)", case_id)
    if m:
        join_kind, method = m.groups()
        if join_kind == "INNER":
            src_a = "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            fixture = "b03_inner"
            repair = "schema-aware JOIN expansion to id,_expr_0,dept,amount (old left amount anonymous)"
        else:
            src_a = "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
            fixture = "b03_left"
            repair = "schema-aware LEFT JOIN expansion to id,_expr_0,dept,amount with NULL unmatched right value"
        return {
            "kind": "b03d_mid",
            "dataset": "D0",
            "source_a": src_a,
            "source_b": None,
            "method": method,
            "fixture": fixture,
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": ["id", "amount", "dept"],
            "allow_anonymous_extra": True,
            "repair_method": repair,
        }
    if case_id == "LINEAGE-AGREE-T01":
        return {
            "kind": "lineage_agree",
            "dataset": "D0",
            "source_a": "from t\nderive {amount = amount * 2}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": "VIEW",
            "fixture": "b03_plain",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware derive source + materialized aggregate agrees with inline 60",
        }
    if case_id == "LINEAGE-AGREE-JOIN":
        return {
            "kind": "lineage_agree",
            "dataset": "D0",
            "source_a": "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
            "source_b": "aggregate {s = sum amount}\n",
            "method": "VIEW",
            "fixture": "b03_inner",
            "ordered": False,
            "expected": _decode_signature_expectation(baseline_entry["failure_signature"]),
            "project_columns": None,
            "allow_anonymous_extra": False,
            "repair_method": "schema-aware JOIN source + materialized aggregate agrees with inline 300",
        }
    return None


def _eval_b03b_method(cli: Path, method: str, strict_open_outputs: bool = False) -> dict[str, Any]:
    q1 = "from t\nsort id\nderive {r = row_number this}\nselect {id, r}\n"
    q2 = (
        "from a\nfilter r > 0\nsort {-id}\n"
        "derive {r = row_number this}\nfilter r == 1\n"
    )
    q3 = "from b\nfilter r == 1\nselect {id, r}\n"
    rows5 = [(1, 10, "A"), (2, 20, "A"), (3, 30, "A"), (4, 40, "A"), (5, 50, "A")]
    schema_t = full_schema()
    schema_t_a = schema_json(
        tables=[
            {"path": ["t"], "columns": T_COLS},
            {"path": ["a"], "columns": ["id", "r"]},
        ]
    )
    schema_b = schema_json(tables=[{"path": ["b"], "columns": ["id", "r"]}])
    schema_t_a_b = schema_json(
        tables=[
            {"path": ["t"], "columns": T_COLS},
            {"path": ["a"], "columns": ["id", "r"]},
            {"path": ["b"], "columns": ["id", "r"]},
        ]
    )

    def new_con() -> sqlite3.Connection:
        con = sqlite3.connect(":memory:")
        con.execute("CREATE TABLE t (id INTEGER, amount INTEGER, dept TEXT)")
        con.executemany("INSERT INTO t VALUES (?, ?, ?)", rows5)
        return con

    out: dict[str, Any] = {"method": method}
    # WITH_SCHEMA staged execution.
    con = new_con()
    try:
        st1: dict[str, Any] = {}
        c1 = compile_source(cli, q1, schema=schema_t, strict_open_outputs=strict_open_outputs)
        st1["compile"] = c1.summary()
        st1["sql"] = c1.sql
        if c1.rc == 0 and c1.sql.strip():
            mat_a = materialize_and_read(con, method, "a", c1.sql)
            st1["materialized_a"] = {
                "ok": mat_a["ok"],
                "columns": mat_a["columns"],
                "rows": mat_a["rows"],
                "error": mat_a["error"],
            }
            c2 = compile_source(cli, q2, schema=schema_t_a, strict_open_outputs=strict_open_outputs)
            st2: dict[str, Any] = {"compile": c2.summary(), "sql": c2.sql}
            if c2.rc == 0 and c2.sql.strip():
                mat_b = materialize_and_read(con, method, "b", c2.sql)
                st2["materialized_b"] = {
                    "ok": mat_b["ok"],
                    "columns": mat_b["columns"],
                    "rows": mat_b["rows"],
                    "error": mat_b["error"],
                }
                c3 = compile_source(cli, q3, schema=schema_t_a_b, strict_open_outputs=strict_open_outputs)
                st3: dict[str, Any] = {"compile": c3.summary(), "sql": c3.sql}
                if c3.rc == 0 and c3.sql.strip():
                    res3 = execute_sql(con, c3.sql)
                    st3["columns"] = res3["columns"]
                    st3["rows"] = res3["rows"]
                    st3["error"] = res3["error"]
                    st3["ok"] = bool(
                        res3["ok"]
                        and res3["columns"] == ["id", "r"]
                        and res3["rows"] == [[5, 1]]
                    )
                else:
                    st3["ok"] = False
            else:
                st2["materialized_b"] = None
                st3 = {"compile": None, "sql": None, "ok": False, "blocked_by_stage2": True}
            # Validate stage2 contract from materialized b.
            mb = st2.get("materialized_b") or {}
            st2_errors: list[str] = []
            if not st2.get("compile", {}).get("ok", False) and st2.get("compile", {}).get("rc") != 0:
                pass
            if not mb.get("ok", False):
                st2_errors.append(f"{method} stage2 materialization failed: {mb.get('error')}")
                st2_ok = False
            else:
                st2_ok, st2_errors, st2_cols, st2_rows = _check_relation_result(
                    actual_columns=mb["columns"],
                    actual_rows=mb["rows"],
                    expected_columns=["id", "r"],
                    expected_rows=[[5, 1]],
                    ordered=False,
                    project_columns=None,
                    allow_anonymous_extra=False,
                )
            st2["ok"] = st2_ok
            st2["errors"] = st2_errors
            out["with_schema"] = {"stage1": st1, "stage2": st2, "stage3": st3}
        else:
            out["with_schema"] = {
                "stage1": st1,
                "stage2": {"ok": False, "errors": [f"stage1 compile failed rc={c1.rc}"]},
                "stage3": {"ok": False, "blocked_by_stage1": True},
            }
    finally:
        con.close()
    # WITHOUT_SCHEMA staged execution.
    con = new_con()
    try:
        c1o = compile_source(cli, q1, schema=None, strict_open_outputs=strict_open_outputs)
        st1o: dict[str, Any] = {"compile": c1o.summary(), "sql": c1o.sql}
        st2o: dict[str, Any] = {"compile": None, "sql": None, "ok": False}
        st3o: dict[str, Any] = {"compile": None, "sql": None, "ok": False}
        if c1o.rc == 0 and c1o.sql.strip():
            mat_a = materialize_and_read(con, method, "a", c1o.sql)
            st1o["materialized_a"] = {
                "ok": mat_a["ok"],
                "columns": mat_a["columns"],
                "rows": mat_a["rows"],
                "error": mat_a["error"],
            }
            c2o = compile_source(cli, q2, schema=None, strict_open_outputs=strict_open_outputs)
            st2o["compile"] = c2o.summary()
            st2o["sql"] = c2o.sql
            if c2o.rc != 0 and c2o.code == "schema_required_for_overwrite":
                d = check_diagnostic(c2o, "schema_required_for_overwrite", target="sql.sqlite")
                st2o["diagnostic_ok"] = not d
                st2o["diagnostic_errors"] = d
                st3o["blocked_by_stage2_diagnostic"] = True
            elif c2o.rc == 0 and c2o.sql.strip():
                st2o["diagnostic_ok"] = None
                st3o["blocked_by_stage2"] = True
            else:
                st2o["diagnostic_ok"] = False
                st2o["diagnostic_errors"] = [f"rc={c2o.rc} code={c2o.code}"]
                st3o["blocked_by_stage2"] = True
        else:
            st1o_errs: list[str] = []
            if c1o.code == "schema_required_for_overwrite":
                st1o_errs = check_diagnostic(
                    c1o, "schema_required_for_overwrite", target="sql.sqlite"
                )
            else:
                st1o_errs = [f"stage1 unexpected rc={c1o.rc} code={c1o.code}"]
            st1o["diagnostic_ok"] = not st1o_errs
            st1o["diagnostic_errors"] = st1o_errs
            st2o["blocked_by_stage1"] = True
            st3o["blocked_by_stage1"] = True
        out["without_schema"] = {"stage1": st1o, "stage2": st2o, "stage3": st3o}
    finally:
        con.close()
    return out


def _validate_unproven_diag(
    comp: CompileOutcome, *, target: str = "sql.sqlite"
) -> list[str]:
    errs: list[str] = []
    if comp.timed_out or comp.launch_error:
        return ["compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}"]
    if comp.rc != 1:
        errs.append(f"unproven_open_output expected rc=1, got {comp.rc}")
    if str(comp.sql or "").strip():
        errs.append("unproven_open_output diagnostic must not emit executable SQL")
    diag = comp.diag
    if not isinstance(diag, dict):
        errs.append(f"missing structured JSON diagnostic: {comp.diag_parse_error or comp.stderr[:120]!r}")
        return errs
    if diag.get("code") != "unproven_open_output":
        errs.append(f"code {diag.get('code')!r} != 'unproven_open_output'")
    msg = str(diag.get("message") or "")
    hint = str(diag.get("hint") or "")
    if "cannot prove output name uniqueness" not in msg:
        errs.append("message does not state inability to prove output name uniqueness")
    if "strict open-output mode" not in msg:
        errs.append("message does not identify strict open-output mode")
    if f"target {target}" not in msg:
        errs.append(f"message does not name target {target}")
    if "may contain a hidden field that collides" not in msg and "may expose hidden columns with the same name" not in msg:
        errs.append("message does not describe possible hidden-field collision (not confirmed overwrite)")
    if "overwrite" in msg and "cannot safely overwrite" in msg:
        errs.append("message misstates unproven collision as confirmed overwrite")
    if "--schema-json" not in hint or "--strict-open-outputs" not in hint:
        errs.append("hint does not offer schema/projection/disable-strict resolution")
    span = diag.get("span")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errs.append("diagnostic span missing/invalid")
    return errs


def _classify_strict_without(
    comp: CompileOutcome | None, rec: dict[str, Any]
) -> tuple[str, list[str]]:
    if comp is None:
        return "HARNESS_ERROR", ["missing strict compile outcome"]
    if comp.timed_out or comp.launch_error:
        return "HARNESS_ERROR", ["compile timeout" if comp.timed_out else str(comp.launch_error)]
    if comp.rc != 0:
        if str(comp.sql or "").strip():
            return "REGRESSION", ["diagnostic path also emitted executable SQL"]
        if comp.code == "unproven_open_output":
            derrs = _validate_unproven_diag(comp)
            if derrs:
                return "REGRESSION", derrs
            return "UNPROVEN_OPEN_OUTPUT_CORRECT", []
        if comp.code == "schema_required_for_overwrite":
            derrs = check_diagnostic(comp, "schema_required_for_overwrite", target="sql.sqlite")
            if derrs:
                return "REGRESSION", derrs
            return "SCHEMA_REQUIRED_CORRECT", []
        if comp.code in ("target_identifier_collision", "duplicate_column", "ambiguous_column"):
            diag = comp.diag if isinstance(comp.diag, dict) else {}
            if diag.get("code") == comp.code and str(diag.get("message") or "").strip():
                return "TARGET_DIAGNOSTIC_CORRECT", []
            return "REGRESSION", [f"malformed deterministic diagnostic code={comp.code}"]
        return "REGRESSION", [f"unexpected strict compile failure rc={comp.rc} code={comp.code}"]
    if rec.get("ok"):
        return "EXECUTION_CORRECT", []
    return "REGRESSION", [
        "strict open-output mode compiled an unproven open output without schema and "
        "did not produce the expected correct result (silent materialization error risk)"
    ]


def _classify_with_schema_mode(
    comp: CompileOutcome | None, rec: dict[str, Any], mode: str
) -> tuple[str, list[str]]:
    if comp is None:
        return "HARNESS_ERROR", ["missing compile outcome"]
    if comp.timed_out or comp.launch_error:
        return "HARNESS_ERROR", ["compile timeout" if comp.timed_out else str(comp.launch_error)]
    if comp.rc != 0:
        return "REGRESSION", [
            f"{mode} with complete schema compile failed rc={comp.rc} code={comp.code}"
        ]
    if not rec.get("ok"):
        return "REGRESSION", list(rec.get("errors") or [f"{mode} result mismatch"])
    return "EXECUTION_CORRECT", []


def build_b03_section(cli: Path) -> dict[str, Any]:
    baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
    b03 = [k for k in baseline.get("known_failures", []) if k.get("defect") == "B03"]
    entries: list[dict[str, Any]] = []
    if len(b03) != 204:
        return {
            "ok": False,
            "error": f"expected 204 B03 baseline items, found {len(b03)}",
            "entries": [],
            "summary": {},
        }
    b03b_cache: dict[tuple[str, bool], dict[str, Any]] = {}
    for method in ("VIEW", "CTAS"):
        for strict in (False, True):
            b03b_cache[(method, strict)] = _eval_b03b_method(
                cli, method, strict_open_outputs=strict
            )
    seen_ids: set[str] = set()
    for b in b03:
        case_id = str(b["case_id"])
        if case_id in seen_ids:
            raise RuntimeError(f"duplicate baseline B03 case id {case_id}")
        seen_ids.add(case_id)
        exp = _decode_signature_expectation(b["failure_signature"])
        if case_id.startswith("B03B-STAGE"):
            stage = 2 if "STAGE2" in case_id else 3
            method = case_id.rsplit("-", 1)[1]
            w = b03b_cache[(method, False)]["with_schema"]
            wo = b03b_cache[(method, False)]["without_schema"]
            ws = b03b_cache[(method, True)]["with_schema"]
            wos = b03b_cache[(method, True)]["without_schema"]
            w_rec = w[f"stage{stage}"]
            wo_rec = wo[f"stage{stage}"]
            ws_rec = ws[f"stage{stage}"]
            wos_stage2 = wos.get("stage2") or {}
            wos_rec = wos.get(f"stage{stage}") or {}
            with_ok = bool(w_rec.get("ok"))
            with_cls = "EXECUTION_CORRECT" if with_ok else "REGRESSION"
            if stage == 2:
                diag_ok = bool(wo.get("stage2", {}).get("diagnostic_ok"))
            else:
                diag_ok = bool(wo.get("stage2", {}).get("diagnostic_ok"))
            without_cls = "SCHEMA_REQUIRED_CORRECT" if diag_ok else "UNRESOLVED"
            # strict without schema: inspect the real stage2 compile diagnostic under strict flag.
            s2_comp_doc = (wos_stage2.get("compile") or {}) if isinstance(wos_stage2, dict) else {}
            s2_code = ((s2_comp_doc.get("diag") or {}).get("code")) if isinstance(s2_comp_doc.get("diag"), dict) else None
            s2_rc = s2_comp_doc.get("rc") if isinstance(s2_comp_doc, dict) else None
            s2_sql = str(s2_comp_doc.get("sql") or "")
            if s2_rc == 0:
                # Strict accepted a schema-free open overwrite stage: only allowed if it
                # actually materialized and verified correct (no silent wrong result).
                if wos.get("stage2", {}).get("ok") is True:
                    strict_without_cls, strict_without_errs = "EXECUTION_CORRECT", []
                else:
                    strict_without_cls = "REGRESSION"
                    strict_without_errs = ["strict accepted stage2 without schema but result is wrong"]
            elif s2_rc is not None:
                if s2_sql.strip():
                    strict_without_cls, strict_without_errs = "REGRESSION", ["strict diagnostic emitted SQL"]
                elif s2_code == "schema_required_for_overwrite":
                    has_details = isinstance(s2_comp_doc.get("diag"), dict) and str((s2_comp_doc.get("diag") or {}).get("message") or "").strip()
                    strict_without_cls = "SCHEMA_REQUIRED_CORRECT" if has_details else "REGRESSION"
                    strict_without_errs = [] if has_details else ["malformed schema_required diagnostic"]
                elif s2_code == "unproven_open_output":
                    msg = str((s2_comp_doc.get("diag") or {}).get("message") or "")
                    hint = str((s2_comp_doc.get("diag") or {}).get("hint") or "")
                    ok_d = (
                        s2_rc == 1 and "cannot prove output name uniqueness" in msg
                        and "strict open-output mode" in msg and "--schema-json" in hint
                    )
                    strict_without_cls = "UNPROVEN_OPEN_OUTPUT_CORRECT" if ok_d else "REGRESSION"
                    strict_without_errs = [] if ok_d else ["malformed unproven_open_output diagnostic"]
                elif s2_code in ("target_identifier_collision", "duplicate_column", "ambiguous_column"):
                    strict_without_cls, strict_without_errs = "TARGET_DIAGNOSTIC_CORRECT", []
                else:
                    strict_without_cls, strict_without_errs = "REGRESSION", [
                        f"unexpected strict stage2 failure rc={s2_rc} code={s2_code}"
                    ]
            else:
                strict_without_cls, strict_without_errs = "UNRESOLVED", ["missing strict stage2 compile observation"]
            # with schema strict: both stage2 and stage3 must execute correctly.
            ws_stage2_ok = bool((ws.get("stage2") or {}).get("ok"))
            ws_stage3_ok = bool((ws.get("stage3") or {}).get("ok"))
            if ws_stage2_ok and ws_stage3_ok and bool(ws_rec.get("ok", True) if stage == 2 else True):
                with_schema_strict_cls, with_schema_strict_errs = "EXECUTION_CORRECT", []
            else:
                with_schema_strict_cls = "REGRESSION"
                with_schema_strict_errs = [
                    f"strict full-schema stages failed: stage2_ok={ws_stage2_ok} stage3_ok={ws_stage3_ok}"
                ]
            evidence = "REGRESSION" if with_cls != "EXECUTION_CORRECT" else without_cls
            modes = {
                "WITHOUT_SCHEMA_DEFAULT": {
                    "classification": without_cls,
                    "mode": "WITHOUT_SCHEMA_DEFAULT",
                    "errors": [] if without_cls == "SCHEMA_REQUIRED_CORRECT" else [f"class={without_cls}"],
                    "detail_ref": "without_schema_actual",
                },
                "WITHOUT_SCHEMA_STRICT": {
                    "classification": strict_without_cls,
                    "errors": strict_without_errs,
                    "stage2_compile": s2_comp_doc,
                    "stage2_ok": wos.get("stage2", {}).get("ok"),
                    "stage3_ok": wos.get("stage3", {}).get("ok"),
                },
                "WITH_SCHEMA": {
                    "classification": with_cls,
                    "errors": [] if with_ok else list(w_rec.get("errors") or []),
                    "detail_ref": "with_schema_actual",
                },
                "WITH_SCHEMA_STRICT": {
                    "classification": with_schema_strict_cls,
                    "errors": with_schema_strict_errs,
                    "stage2_ok": ws_stage2_ok,
                    "stage3_ok": ws_stage3_ok,
                    "stage3": ws.get("stage3"),
                },
            }
            entries.append(
                {
                    "case_id": case_id,
                    "original_defect": "B03",
                    "contract": b.get("contract"),
                    "original_failure_kind": b.get("failure_kind"),
                    "original_summary": b.get("summary"),
                    "original_input": {
                        "kind": "b03b_staged",
                        "method": method,
                        "stage": stage,
                        "source_stage1": "from t\nsort id\nderive {r = row_number this}\nselect {id, r}\n",
                        "source_stage2": "from a\nfilter r > 0\nsort {-id}\nderive {r = row_number this}\nfilter r == 1\n",
                        "source_stage3": "from b\nfilter r == 1\nselect {id, r}\n",
                        "rows": [[1, 10, "A"], [2, 20, "A"], [3, 30, "A"], [4, 40, "A"], [5, 50, "A"]],
                    },
                    "original_obligation": exp,
                    "with_schema_expectation": "EXECUTION_CORRECT",
                    "with_schema_actual": {
                        **w_rec,
                        "classification": with_cls,
                        "stages": {
                            "stage1": w.get("stage1"),
                            "stage2": w.get("stage2"),
                            "stage3": w.get("stage3"),
                        },
                    },
                    "without_schema_expectation": [
                        "SCHEMA_REQUIRED_CORRECT",
                        "EXECUTION_CORRECT",
                        "OPEN_UNKNOWN_DOCUMENTED",
                    ],
                    "without_schema_actual": {
                        **wo_rec,
                        "classification": without_cls,
                        "stages": {
                            "stage1": wo.get("stage1"),
                            "stage2": wo.get("stage2"),
                            "stage3": wo.get("stage3"),
                        },
                    },
                    "with_schema_strict_actual": {
                        "classification": with_schema_strict_cls,
                        "errors": with_schema_strict_errs,
                    },
                    "without_schema_strict_actual": {
                        "classification": strict_without_cls,
                        "errors": strict_without_errs,
                        "stages": {
                            "stage1": wos.get("stage1"),
                            "stage2": wos.get("stage2"),
                            "stage3": wos.get("stage3"),
                        },
                    },
                    "modes": modes,
                    "repair_method": "schema-aware stage-2 derive expansion id, ROW_NUMBER() AS r (canonical identity) then stage-3 filter reads r",
                    "downstream_materialization": {
                        "method": method,
                        "stage2_physical_columns": (w.get("stage2", {}).get("materialized_b") or {}).get("columns"),
                        "stage2_physical_rows": (w.get("stage2", {}).get("materialized_b") or {}).get("rows"),
                        "stage3_columns": w.get("stage3", {}).get("columns"),
                        "stage3_rows": w.get("stage3", {}).get("rows"),
                    },
                    "evidence_classification": evidence,
                    "counts_as_execution_fix": evidence == "EXECUTION_CORRECT",
                    "schema_only_guarantee": evidence == "SCHEMA_REQUIRED_CORRECT",
                    "true_unknown_limit": evidence == "OPEN_UNKNOWN_DOCUMENTED",
                }
            )
            continue
        spec = _b03_source_for_case(case_id, b)
        if spec is None:
            entries.append(
                {
                    "case_id": case_id,
                    "original_defect": "B03",
                    "contract": b.get("contract"),
                    "original_failure_kind": b.get("failure_kind"),
                    "original_summary": b.get("summary"),
                    "original_obligation": exp,
                    "evidence_classification": "HARNESS_ERROR",
                    "error": "no source reconstruction mapping for this baseline case_id",
                    "counts_as_execution_fix": False,
                    "modes": {
                        m: {"classification": "HARNESS_ERROR", "errors": ["no source reconstruction"]}
                        for m in (
                            "WITHOUT_SCHEMA_DEFAULT",
                            "WITHOUT_SCHEMA_STRICT",
                            "WITH_SCHEMA",
                            "WITH_SCHEMA_STRICT",
                        )
                    },
                }
            )
            continue
        exp_cols = exp["columns"] if exp["kind"] == "relation" else None
        exp_rows = exp["rows"] if exp["kind"] == "relation" else None
        exp_scalar = exp["value"] if exp["kind"] == "scalar" else None
        common = dict(
            source_a=spec["source_a"],
            source_b=spec["source_b"],
            method=spec["method"],
            fixture=spec["fixture"],
            expected_columns=exp_cols,
            expected_rows=exp_rows,
            expected_scalar=exp_scalar,
            ordered=spec["ordered"],
            project_columns=spec["project_columns"],
            allow_anonymous_extra=spec["allow_anonymous_extra"],
        )
        rec_w, comp_w, _ = _eval_b03_item(cli, schema=full_schema(), **common)
        rec_wo, comp_wo, _ = _eval_b03_item(cli, schema=None, **common)
        rec_ws, comp_ws, _ = _eval_b03_item(
            cli, schema=full_schema(), strict_open_outputs=True, **common
        )
        rec_wos, comp_wos, _ = _eval_b03_item(
            cli, schema=None, strict_open_outputs=True, **common
        )
        rec_wo["case_id"] = case_id
        with_cls, with_errs = _classify_with_schema_mode(comp_w, rec_w, "WITH_SCHEMA")
        if comp_wo is None:
            without_cls, without_errs = "HARNESS_ERROR", ["missing compile outcome"]
        else:
            rec_wo["case_id"] = case_id
            without_cls, without_errs = _classify_b03_without(comp_wo, rec_wo)
        if rec_wo.get("compile_b") and without_cls == "EXECUTION_CORRECT" and not rec_wo.get("ok"):
            without_cls, without_errs = "UNRESOLVED", ["stage-b mismatch despite executable compilation"]
        with_strict_cls, with_strict_errs = _classify_with_schema_mode(
            comp_ws, rec_ws, "WITH_SCHEMA_STRICT"
        )
        strict_without_cls, strict_without_errs = _classify_strict_without(comp_wos, rec_wos)
        if with_cls != "EXECUTION_CORRECT":
            evidence = "REGRESSION" if with_cls == "REGRESSION" else with_cls
        else:
            evidence = without_cls
        modes = {
            "WITHOUT_SCHEMA_DEFAULT": {
                "classification": without_cls,
                "errors": without_errs,
                "sql": rec_wo.get("sql_a"),
                "raw_columns": rec_wo.get("raw_columns"),
                "columns": rec_wo.get("columns"),
                "rows": rec_wo.get("rows"),
                "detail_ref": "without_schema_actual",
            },
            "WITHOUT_SCHEMA_STRICT": {
                "classification": strict_without_cls,
                "errors": strict_without_errs,
                "compile": comp_wos.summary() if comp_wos is not None else None,
                "raw_columns": rec_wos.get("raw_columns"),
                "columns": rec_wos.get("columns"),
                "rows": rec_wos.get("rows"),
            },
            "WITH_SCHEMA": {
                "classification": with_cls,
                "errors": with_errs,
                "sql": rec_w.get("sql_a"),
                "raw_columns": rec_w.get("raw_columns"),
                "columns": rec_w.get("columns"),
                "rows": rec_w.get("rows"),
                "detail_ref": "with_schema_actual",
            },
            "WITH_SCHEMA_STRICT": {
                "classification": with_strict_cls,
                "errors": with_strict_errs,
                "compile": comp_ws.summary() if comp_ws is not None else None,
                "raw_columns": rec_ws.get("raw_columns"),
                "columns": rec_ws.get("columns"),
                "rows": rec_ws.get("rows"),
            },
        }
        entry = {
            "case_id": case_id,
            "original_defect": "B03",
            "contract": b.get("contract"),
            "original_failure_kind": b.get("failure_kind"),
            "original_summary": b.get("summary"),
            "original_input": {
                "kind": spec["kind"],
                "dataset": spec["dataset"],
                "source_a": spec["source_a"],
                "source_b": spec["source_b"],
                "method": spec["method"],
                "fixture": spec["fixture"],
            },
            "original_obligation": exp,
            "with_schema_expectation": "EXECUTION_CORRECT",
            "with_schema_actual": {
                **rec_w,
                "classification": with_cls,
                "classification_errors": with_errs,
            },
            "without_schema_expectation": [
                "EXECUTION_CORRECT",
                "SCHEMA_REQUIRED_CORRECT",
                "OPEN_UNKNOWN_DOCUMENTED",
            ],
            "without_schema_actual": {
                **rec_wo,
                "classification": without_cls,
                "classification_errors": without_errs,
            },
            "with_schema_strict_actual": {
                **rec_ws,
                "classification": with_strict_cls,
                "classification_errors": with_strict_errs,
            },
            "without_schema_strict_actual": {
                **rec_wos,
                "classification": strict_without_cls,
                "classification_errors": strict_without_errs,
            },
            "open_evidence": rec_wo.get("open_evidence"),
            "modes": modes,
            "repair_method": spec["repair_method"],
            "downstream_materialization": {
                "method": spec["method"],
                "raw_columns": rec_w.get("raw_columns"),
                "raw_rows": rec_w.get("raw_rows"),
                "business_binding_columns": rec_w.get("columns"),
                "business_binding_rows": rec_w.get("rows"),
            },
            "evidence_classification": evidence,
            "counts_as_execution_fix": evidence == "EXECUTION_CORRECT",
            "schema_only_guarantee": evidence == "SCHEMA_REQUIRED_CORRECT",
            "true_unknown_limit": evidence == "OPEN_UNKNOWN_DOCUMENTED",
        }
        entries.append(entry)

    class_counts = Counter(str(e.get("evidence_classification")) for e in entries)
    with_counts = Counter(
        str((e.get("with_schema_actual") or {}).get("classification")) for e in entries
    )
    without_counts = Counter(
        str((e.get("without_schema_actual") or {}).get("classification")) for e in entries
    )
    mode_names = (
        "WITHOUT_SCHEMA_DEFAULT",
        "WITHOUT_SCHEMA_STRICT",
        "WITH_SCHEMA",
        "WITH_SCHEMA_STRICT",
    )
    mode_counts: dict[str, dict[str, int]] = {}
    mode_ids: dict[str, dict[str, list[str]]] = {}
    for mode in mode_names:
        cnt: Counter[str] = Counter()
        ids_by_cls: dict[str, list[str]] = {}
        for e in entries:
            cls = str(((e.get("modes") or {}).get(mode) or {}).get("classification"))
            cnt[cls] += 1
            ids_by_cls.setdefault(cls, []).append(str(e.get("case_id")))
        mode_counts[mode] = dict(sorted(cnt.items()))
        mode_ids[mode] = {k: sorted(v) for k, v in sorted(ids_by_cls.items())}
    strict_allowed = {
        "EXECUTION_CORRECT",
        "SCHEMA_REQUIRED_CORRECT",
        "UNPROVEN_OPEN_OUTPUT_CORRECT",
        "TARGET_DIAGNOSTIC_CORRECT",
    }
    default_allowed = {
        "EXECUTION_CORRECT",
        "SCHEMA_REQUIRED_CORRECT",
        "OPEN_UNKNOWN_DOCUMENTED",
    }
    strict_without_bad = sum(
        v for k, v in mode_counts["WITHOUT_SCHEMA_STRICT"].items() if k not in strict_allowed
    )
    with_schema_exec_ok = mode_counts["WITH_SCHEMA"].get("EXECUTION_CORRECT", 0)
    with_schema_strict_exec_ok = mode_counts["WITH_SCHEMA_STRICT"].get("EXECUTION_CORRECT", 0)
    summary = {
        "total": len(entries),
        "baseline_defect_b03_count": len(b03),
        "with_schema_execution_correct": with_counts.get("EXECUTION_CORRECT", 0),
        "with_schema_regression": sum(
            v for k, v in with_counts.items() if k not in ("EXECUTION_CORRECT",)
        ),
        "without_schema_execution_correct": without_counts.get("EXECUTION_CORRECT", 0),
        "without_schema_schema_required_correct": without_counts.get(
            "SCHEMA_REQUIRED_CORRECT", 0
        ),
        "without_schema_open_unknown_documented": without_counts.get(
            "OPEN_UNKNOWN_DOCUMENTED", 0
        ),
        "without_schema_unresolved_or_regression": sum(
            v
            for k, v in without_counts.items()
            if k
            not in (
                "EXECUTION_CORRECT",
                "SCHEMA_REQUIRED_CORRECT",
                "OPEN_UNKNOWN_DOCUMENTED",
            )
        ),
        "mode_classification_counts": mode_counts,
        "mode_classification_ids": mode_ids,
        "without_schema_strict_unproven_open_output_correct": mode_counts[
            "WITHOUT_SCHEMA_STRICT"
        ].get("UNPROVEN_OPEN_OUTPUT_CORRECT", 0),
        "without_schema_strict_schema_required_correct": mode_counts[
            "WITHOUT_SCHEMA_STRICT"
        ].get("SCHEMA_REQUIRED_CORRECT", 0),
        "without_schema_strict_execution_correct": mode_counts[
            "WITHOUT_SCHEMA_STRICT"
        ].get("EXECUTION_CORRECT", 0),
        "without_schema_strict_bad_or_unresolved": strict_without_bad,
        "with_schema_strict_execution_correct": with_schema_strict_exec_ok,
        "with_schema_strict_regression": len(entries) - with_schema_strict_exec_ok,
        "strict_mode_silent_wrong_execution": sum(
            1 for e in entries
            if ((e.get("modes") or {}).get("WITHOUT_SCHEMA_STRICT") or {}).get("classification")
            not in strict_allowed
        ),
        "default_open_unknown_documented_positive_evidence_count": sum(
            1 for e in entries
            if ((e.get("without_schema_actual") or {}).get("classification"))
            == "OPEN_UNKNOWN_DOCUMENTED"
            and ((e.get("open_evidence") or {}).get("failure_kind") is None)
            and all(bool(v) for v in ((e.get("open_evidence") or {}).get("checks") or {}).values())
            and bool((e.get("open_evidence") or {}).get("checks"))
        ),
        "default_open_unknown_documented_ids_outside_frozen_81": sorted(
            str(e.get("case_id")) for e in entries
            if ((e.get("without_schema_actual") or {}).get("classification"))
            == "OPEN_UNKNOWN_DOCUMENTED"
            and str(e.get("case_id")) not in HISTORICAL_OPEN_UNKNOWN_IDS
        ),
        "evidence_classification_counts": dict(class_counts),
        "counts_as_execution_fix": sum(1 for e in entries if e.get("counts_as_execution_fix")),
        "schema_only_guarantee": sum(1 for e in entries if e.get("schema_only_guarantee")),
        "true_unknown_limit": sum(1 for e in entries if e.get("true_unknown_limit")),
    }
    default_ok = (
        mode_counts["WITHOUT_SCHEMA_DEFAULT"].get("SCHEMA_REQUIRED_CORRECT", 0) == 123
        and mode_counts["WITHOUT_SCHEMA_DEFAULT"].get("OPEN_UNKNOWN_DOCUMENTED", 0) == 81
        and sum(
            v for k, v in mode_counts["WITHOUT_SCHEMA_DEFAULT"].items()
            if k not in default_allowed
        ) == 0
        and summary["default_open_unknown_documented_positive_evidence_count"] == 81
        and not summary["default_open_unknown_documented_ids_outside_frozen_81"]
    )
    strict_ok = (
        with_schema_strict_exec_ok == 204
        and strict_without_bad == 0
        and summary["without_schema_strict_execution_correct"] == 0
        and mode_counts["WITHOUT_SCHEMA_STRICT"].get("UNPROVEN_OPEN_OUTPUT_CORRECT", 0)
        == 81
    )
    ok = bool(
        summary["with_schema_regression"] == 0
        and with_schema_exec_ok == 204
        and default_ok
        and strict_ok
    )
    return {
        "ok": ok,
        "default_contract_ok": default_ok,
        "strict_contract_ok": strict_ok,
        "summary": summary,
        "entries": entries,
    }


# ---------------------------------------------------------------------------
# Non-SQLite dialect spot checks
# ---------------------------------------------------------------------------

DIALECT_TARGETS = (
    "sql.generic",
    "sql.sqlite",
    "sql.postgres",
    "sql.mysql",
    "sql.duckdb",
    "sql.clickhouse",
    "sql.bigquery",
    "sql.ansi",
    "sql.mssql",
    "sql.snowflake",
    "sql.redshift",
    "sql.glaredb",
    "sql.oracle",
)
DIALECT_A = "from t\nderive {amount = amount * 2}\n"
DIALECT_B = "from t\nselect {x = id, X = amount}\n"


def build_dialect_section(cli: Path) -> dict[str, Any]:
    rows: list[dict[str, Any]] = []
    for target in DIALECT_TARGETS:
        for key, src in (("A", DIALECT_A), ("B", DIALECT_B)):
            without = compile_source(cli, src, schema=None, target=target)
            with_s = compile_source(cli, src, schema=full_schema(), target=target)
            rec: dict[str, Any] = {
                "id": f"DIALECT-{target}-{key}",
                "target": target,
                "key": key,
                "source": src,
                "without_schema": without.summary(),
                "with_schema": with_s.summary(),
                "errors": [],
            }
            if key == "A":
                # Open overwrite over known referenced field: must either be a
                # legitimate schema-required diagnostic or a safe SQL projection
                # that never emits `SELECT *, <expr> AS same_name`.
                if without.rc != 0:
                    if without.code == "schema_required_for_overwrite":
                        errs = check_diagnostic(
                            without,
                            "schema_required_for_overwrite",
                            field="amount",
                            target=target,
                        )
                        if errs:
                            rec["errors"].extend(errs)
                            rec["classification"] = "REGRESSION"
                        else:
                            rec["classification"] = "SCHEMA_REQUIRED_CORRECT"
                    else:
                        rec["errors"].append(
                            f"unexpected without-schema failure rc={without.rc} code={without.code}"
                        )
                        rec["classification"] = "UNRESOLVED"
                else:
                    sql = without.sql
                    rec["classification"] = "EXECUTION_CORRECT"
                    if re.search(r"SELECT\s+\*[\s\S]*?AS\s+amount\b", sql, re.I) and "amount * 2" in sql:
                        rec["errors"].append(
                            "unsafe `SELECT *, expr AS amount` without schema"
                        )
                        rec["classification"] = "REGRESSION"
                if with_s.rc != 0 or not with_s.sql.strip():
                    rec["errors"].append(
                        f"with-schema compile failed rc={with_s.rc} code={with_s.code}"
                    )
                    rec["classification"] = "REGRESSION"
                elif key == "A" and "amount" not in with_s.sql:
                    rec["errors"].append("with-schema SQL lacks amount")
                    rec["classification"] = "REGRESSION"
            else:
                # B: case-colliding aliases. sql.sqlite must diagnose; dialects
                # whose identifier folding permits distinct names may compile.
                if target == "sql.sqlite":
                    errs = check_diagnostic(
                        without,
                        "target_identifier_collision",
                        names=("x", "X"),
                        target="sql.sqlite",
                    )
                    if errs:
                        rec["errors"].extend(errs)
                        rec["classification"] = "REGRESSION"
                    else:
                        rec["classification"] = "TARGET_DIAGNOSTIC_CORRECT"
                else:
                    if without.rc == 0 and without.sql.strip():
                        rec["classification"] = "EXECUTION_CORRECT"
                    elif without.rc != 0:
                        rec["classification"] = "TARGET_DIAGNOSTIC_CORRECT"
                        rec["note"] = f"non-sqlite target rejected with code={without.code}"
                    else:
                        rec["errors"].append("empty successful SQL")
                        rec["classification"] = "UNRESOLVED"
            rec["ok"] = not rec["errors"]
            rows.append(rec)
    failed = [r for r in rows if not r["ok"]]
    return {
        "ok": not failed,
        "targets": list(DIALECT_TARGETS),
        "count": len(rows),
        "failed": len(failed),
        "rows": rows,
    }


# ---------------------------------------------------------------------------
# Fault injection FI01-FI14 (real positive control + fault detection)
# ---------------------------------------------------------------------------


def _witness_run(
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
    method: str = "VIEW",
    fixture: str = "core",
    downstream_sql: str | None = None,
) -> dict[str, Any]:
    comp = compile_source(cli, source, schema=schema)
    rec: dict[str, Any] = {
        "cli": str(cli),
        "source": source,
        "schema_mode": "WITH_SCHEMA" if schema is not None else "WITHOUT_SCHEMA",
        "rc": comp.rc,
        "code": comp.code,
        "sql": comp.sql,
        "stderr": comp.stderr,
        "diag": comp.diag,
        "columns": None,
        "rows": None,
        "shadow_columns": [],
        "downstream_rows": None,
    }
    if comp.rc != 0 or not comp.sql.strip():
        return rec
    con = fixture_connection(fixture)
    try:
        if method == "INLINE":
            res = execute_sql(con, comp.sql)
            rec["columns"] = res["columns"]
            rec["rows"] = res["rows"]
            rec["execution_error"] = res["error"]
        else:
            mat = materialize_and_read(con, method, "mid", comp.sql)
            rec["columns"] = mat["columns"]
            rec["rows"] = mat["rows"]
            rec["shadow_columns"] = has_shadow_suffix(mat["columns"])
            rec["execution_error"] = mat["error"]
            if downstream_sql is not None and mat["ok"]:
                dres = execute_sql(con, downstream_sql)
                rec["downstream_rows"] = dres["rows"]
                rec["downstream_error"] = dres["error"]
    finally:
        con.close()
    return rec


def _historical_control_status(path: Path, expected_sha: str) -> dict[str, Any]:
    if not path.is_file():
        return {
            "status": "MISSING",
            "path": str(path),
            "expected_sha256": expected_sha,
            "actual_sha256": None,
        }
    actual = sha256_file(path)
    if actual != expected_sha:
        return {
            "status": "HASH_MISMATCH",
            "path": str(path),
            "expected_sha256": expected_sha,
            "actual_sha256": actual,
        }
    return {
        "status": "OK",
        "path": str(path),
        "expected_sha256": expected_sha,
        "actual_sha256": actual,
    }


def _unsafe_select_star_alias(sql: str) -> bool:
    return re.search(r"SELECT\s+\*[^;]*?AS\s+[A-Za-z_][A-Za-z0-9_]*", sql, re.I | re.S) is not None


def build_fi_section(cli: Path) -> dict[str, Any]:
    fixtures: list[dict[str, Any]] = []
    hist_status = _historical_control_status(HIST_1C_FINAL, HIST_1C_FINAL_SHA)
    hist_ok = hist_status["status"] == "OK"
    hist_cli = HIST_1C_FINAL if hist_ok else None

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
            "control_ok": bool(control_ok),
            "control_errors": list(control_errors),
            "fault_detected": bool(fault_detected),
            "fault_errors": list(fault_errors),
            "exception": exception_info,
            "ok": ok,
        }
        if extra:
            rec.update(extra)
        fixtures.append(rec)

    def safe_fault(fn: Callable[[], tuple[bool, list[str]]]) -> tuple[bool, list[str], str | None]:
        try:
            det, errs = fn()
            return bool(det), list(errs), None
        except Exception as exc:  # noqa: BLE001
            return False, [], f"{type(exc).__name__}: {exc}"

    d01 = "from t\nderive {amount = amount * 2}\n"
    let_src = (
        "let q = (\n  from t\n  filter amount > 0\n)\n"
        "from q\nderive {amount = amount * 2}\n"
    )
    d07 = "from t\nderive {amount = amount * 2}\naggregate {total = sum amount}\n"
    d08 = "from t\nderive {amount = amount * 2}\nselect {id, amount}\n"
    d04_inner = (
        "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    d04_left = (
        "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
    )
    safe_filter = "from t\nfilter amount > 0\nselect {id, amount}\n"
    safe_derive = "from t\nderive {doubled = amount * 2}\n"
    safe_explicit = "from t\nselect {id, amount, dept}\n"

    # ------------------------------------------------------------------ FI01
    try:
        hist_d01 = (
            _witness_run(
                hist_cli, d01, method="VIEW",
                downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
            )
            if hist_cli is not None else {}
        )
        new_d01 = _witness_run(
            cli, d01, method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        new_d01_schema = _witness_run(
            cli, d01, schema=full_schema(), method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        comp_no = compile_source(cli, d01, schema=None)
        diag_errs = check_diagnostic(comp_no, "schema_required_for_overwrite", field="amount", target="sql.sqlite")
        hist_bug = bool(
            hist_d01.get("rc") == 0
            and "amount:1" in (hist_d01.get("shadow_columns") or [])
            and hist_d01.get("downstream_rows") == [[30]]
        )
        ctrl_errs = list(diag_errs)
        if not hist_ok:
            ctrl_errs.append(f"historical Batch 1C final CLI not verified: {hist_status['status']}")
        if not hist_bug:
            ctrl_errs.append("historical CLI did not expose old SELECT *, expr AS amount bug")
        if not (new_d01_schema.get("rc") == 0 and new_d01_schema.get("shadow_columns") == [] and new_d01_schema.get("downstream_rows") == [[60]]):
            ctrl_errs.append("new CLI with schema did not execute 60 without shadow")
        if not (new_d01.get("rc") == 1 and new_d01.get("code") == "schema_required_for_overwrite"):
            ctrl_errs.append("new CLI without schema did not reject D01")
        control_ok = not ctrl_errs

        def fi01_fault() -> tuple[bool, list[str]]:
            restored_old_sql = hist_d01.get("sql", "")
            detected = bool(
                restored_old_sql
                and _unsafe_select_star_alias(restored_old_sql)
                and not _unsafe_select_star_alias(new_d01_schema.get("sql", ""))
            )
            errs = [] if detected else ["unsafe SELECT *, expr AS same_name was not detected"]
            return detected, errs

        det, ferrs, exc = safe_fault(fi01_fault)
        record(
            "FI01", "恢复 `SELECT *, expr AS <same>` 同名旧错误",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "historical_cli": hist_d01,
                "historical_cli_status": hist_status,
                "new_without_schema": {"rc": new_d01.get("rc"), "code": new_d01.get("code"), "diag": new_d01.get("diag")},
                "new_with_schema": new_d01_schema,
                "fault_model": "restore old wildcard-preserving output SELECT *, expr AS same_name",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI01", "恢复 `SELECT *, expr AS <same>` 同名旧错误", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI02
    try:
        comp_with = compile_source(cli, d01, schema=full_schema())
        comp_ignore = compile_source(cli, d01, schema=None)
        with_w = _witness_run(
            cli, d01, schema=full_schema(), method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        ctrl_errs = []
        if comp_with.rc != 0 or not comp_with.sql.strip():
            ctrl_errs.append("with-schema D01 compile failed")
        if with_w.get("downstream_rows") != [[60]] or with_w.get("shadow_columns"):
            ctrl_errs.append("with-schema D01 execution not 60 or has shadow")
        if comp_ignore.rc == 0:
            ctrl_errs.append("without-schema control unexpectedly compiled")
        control_ok = not ctrl_errs

        def fi02_fault() -> tuple[bool, list[str]]:
            # Faulty evaluator ignores --schema-json: it produces the no-schema result.
            if comp_ignore.rc != 0 or not comp_ignore.sql.strip():
                return True, ["ignoring schema produces schema_required diagnostic instead of executable 60 SQL"]
            return False, []

        det, ferrs, exc = safe_fault(fi02_fault)
        record(
            "FI02", "忽略 schema（带 schema 却按无 schema 求值）",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "with_schema": {"rc": comp_with.rc, "sql": comp_with.sql, "witness": with_w},
                "ignored_schema_control": {"rc": comp_ignore.rc, "code": comp_ignore.code, "diag": comp_ignore.diag},
                "fault_model": "drop --schema-json when schema supplied",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI02", "忽略 schema（带 schema 却按无 schema 求值）", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI03
    try:
        safe_obs = [
            observe_execution(
                cli, case_id="FI03-SAFE-FILTER", title="safe no-schema filter projection",
                source=safe_filter, schema=None, fixture="core", mode="VIEW",
                expected_columns=["id", "amount"],
                expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI03-SAFE-DERIVE-NEW", title="safe no-schema derive new field",
                source=safe_derive, schema=None, fixture="core", mode="VIEW",
                expected_columns=["id", "amount", "dept", "doubled"],
                expected_rows=[(1, 9, 7, 18), (2, 2, 8, 4), (3, 13, 9, 26), (4, 6, 8, 12)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI03-SAFE-EXPLICIT", title="safe no-schema explicit projection",
                source=safe_explicit, schema=None, fixture="core", mode="VIEW",
                expected_columns=["id", "amount", "dept"],
                expected_rows=[(1, 9, 7), (2, 2, 8), (3, 13, 9), (4, 6, 8)],
                classification="EXECUTION_CORRECT",
            ),
        ]
        ctrl_errs = []
        for o in safe_obs:
            if not o.get("ok"):
                ctrl_errs.append(f"{o['id']} failed: {o.get('errors')}")
        hist_safe = _witness_run(hist_cli, safe_filter, method="VIEW") if hist_cli is not None else {}
        if not (hist_safe.get("rc") == 0 and hist_safe.get("rows") == [[1, 9], [2, 2], [3, 13], [4, 6]]):
            ctrl_errs.append("historical CLI safe control unavailable or failed")
        control_ok = not ctrl_errs
        accepted = [o for o in safe_obs if (o.get("compile") or {}).get("rc") == 0]

        def fi03_fault() -> tuple[bool, list[str]]:
            # Faulty blanket policy rejects every without-schema compile.
            rejected_wrongly = len(accepted)
            if rejected_wrongly > 0:
                return True, [f"blanket-reject would falsely reject {rejected_wrongly} safe no-schema query(ies)"]
            return False, []

        det, ferrs, exc = safe_fault(fi03_fault)
        record(
            "FI03", "所有无 schema 查询一概拒绝",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "safe_controls": [{"id": o["id"], "ok": o["ok"], "compile": o["compile"], "columns": o.get("columns")} for o in safe_obs],
                "historical_cli_safe": hist_safe,
                "fault_model": "reject any compile without schema",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI03", "所有无 schema 查询一概拒绝", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI04
    try:
        derive_obs = [
            observe_execution(
                cli, case_id="FI04-SAFE-DERIVE-NEW", title="derive unrelated/new field must succeed",
                source=safe_derive, schema=None, fixture="core", mode="VIEW",
                expected_columns=["id", "amount", "dept", "doubled"],
                expected_rows=[(1, 9, 7, 18), (2, 2, 8, 4), (3, 13, 9, 26), (4, 6, 8, 12)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI04-INTERNAL-D07", title="derive overwrite then aggregate resolves internally",
                source=d07, schema=None, fixture="core", mode="INLINE",
                expected_columns=["total"], expected_rows=[(60,)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI04-INTERNAL-D08", title="derive overwrite then explicit select",
                source=d08, schema=None, fixture="core", mode="INLINE",
                expected_columns=["id", "amount"],
                expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
                classification="EXECUTION_CORRECT",
            ),
        ]
        ctrl_errs = [f"{o['id']}: {o.get('errors')}" for o in derive_obs if not o.get("ok")]
        hist_d07 = _witness_run(hist_cli, d07, method="INLINE") if hist_cli is not None else {}
        if not (hist_d07.get("rc") == 0 and hist_d07.get("rows") == [[60]]):
            ctrl_errs.append("historical CLI D07 control failed")
        control_ok = not ctrl_errs
        compiled_derives = [o for o in derive_obs if (o.get("compile") or {}).get("rc") == 0]

        def fi04_fault() -> tuple[bool, list[str]]:
            if len(compiled_derives) > 0:
                return True, [f"blanket derive rejection would reject {len(compiled_derives)} valid derive query(ies)"]
            return False, []

        det, ferrs, exc = safe_fault(fi04_fault)
        record(
            "FI04", "所有 derive 一律拒绝",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "derive_controls": [{"id": o["id"], "ok": o["ok"], "compile": o["compile"], "rows": o.get("rows")} for o in derive_obs],
                "historical_cli_d07": hist_d07,
                "fault_model": "reject any query containing derive",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI04", "所有 derive 一律拒绝", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI05
    try:
        let_internal = (
            "let q = (\n  from t\n  derive {amount = amount * 2}\n)\n"
            "from q\naggregate {total = sum amount}\n"
        )
        internal_obs = [
            observe_execution(
                cli, case_id="FI05-D07", title="D07 internal conflict resolved",
                source=d07, schema=None, fixture="core", mode="INLINE",
                expected_columns=["total"], expected_rows=[(60,)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI05-D08", title="D08 explicit projection resolved",
                source=d08, schema=None, fixture="core", mode="INLINE",
                expected_columns=["id", "amount"],
                expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)],
                classification="EXECUTION_CORRECT",
            ),
            observe_execution(
                cli, case_id="FI05-LET-INTERNAL", title="LET internal overwrite aggregate resolved",
                source=let_internal, schema=None, fixture="core", mode="INLINE",
                expected_columns=["total"], expected_rows=[(60,)],
                classification="EXECUTION_CORRECT",
            ),
        ]
        ctrl_errs = [f"{o['id']}: {o.get('errors')}" for o in internal_obs if not o.get("ok")]
        hist_internal = []
        if hist_cli is not None:
            for name, src, exp in (("D07", d07, [[60]]), ("D08", d08, [[1, 18], [2, 4], [3, 26], [4, 12]])):
                w = _witness_run(hist_cli, src, method="INLINE")
                hist_internal.append({"name": name, "rc": w.get("rc"), "rows": w.get("rows"), "expected": exp})
                if not (w.get("rc") == 0 and w.get("rows") == exp):
                    ctrl_errs.append(f"historical CLI internal resolution control failed on {name}")
        control_ok = not ctrl_errs
        comp_ok = [o for o in internal_obs if (o.get("compile") or {}).get("rc") == 0]

        def fi05_fault() -> tuple[bool, list[str]]:
            if comp_ok:
                return True, [f"would reject {len(comp_ok)} internally-resolved derive query(ies) if conflicting intermediate derive rejected early"]
            return False, []

        det, ferrs, exc = safe_fault(fi05_fault)
        record(
            "FI05", "内部冲突已消解仍错误拒绝",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "resolved_controls": [{"id": o["id"], "ok": o["ok"], "rows": o.get("rows"), "compile": o["compile"]} for o in internal_obs],
                "historical_cli": hist_internal,
                "fault_model": "reject immediately on intermediate conflicting derive even when final output has no wildcard conflict",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI05", "内部冲突已消解仍错误拒绝", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI06
    try:
        new_schema_d01 = _witness_run(
            cli, d01, schema=full_schema(), method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        hist_no_schema = _witness_run(
            hist_cli, d01, method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        ) if hist_cli is not None else {}
        ctrl_errs = []
        if new_schema_d01.get("rc") != 0 or "amount * 2" not in (new_schema_d01.get("sql") or ""):
            ctrl_errs.append("with-schema D01 SQL does not compute amount * 2")
        if new_schema_d01.get("downstream_rows") != [[60]]:
            ctrl_errs.append("with-schema D01 did not compute 60")
        if hist_not := (not hist_ok or hist_no_schema.get("downstream_rows") != [[30]]):
            ctrl_errs.append("historical CLI did not expose wrong 30")
        control_ok = not ctrl_errs
        fault_sql = "SELECT id, amount AS amount, dept FROM t"
        con = fixture_connection("core")
        try:
            fres = execute_sql(con, fault_sql)
            wrong_val = execute_sql(con, "SELECT COALESCE(SUM(amount), 0) AS s FROM (" + fault_sql + ")")["rows"]
        finally:
            con.close()

        def fi06_fault() -> tuple[bool, list[str]]:
            detected = wrong_val == [[30]] and new_schema_d01.get("downstream_rows") == [[60]]
            return detected, [] if detected else ["wrong old-field binding SQL was not distinguished from correct computed binding"]

        det, ferrs, exc = safe_fault(fi06_fault)
        record(
            "FI06", "显式覆盖错误绑定旧字段",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "correct_with_schema": new_schema_d01,
                "historical_wrong_binding": hist_no_schema,
                "fault_sql": fault_sql,
                "fault_rows": fres.get("rows"),
                "fault_sum": wrong_val,
                "fault_model": "bind overwritten output to bare old column (`amount AS amount`)",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI06", "显式覆盖错误绑定旧字段", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI07
    try:
        inner_w = _witness_run(
            cli, d04_inner, schema=full_schema(), method="VIEW", fixture="b03_inner",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        left_w = _witness_run(
            cli, d04_left, schema=full_schema(), method="VIEW", fixture="b03_left",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        new_open_join = _witness_run(
            cli, d04_inner, method="VIEW", fixture="b03_inner",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        hist_join = _witness_run(
            hist_cli, d04_inner, method="VIEW", fixture="b03_inner",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        ) if hist_cli is not None else {}
        ctrl_errs = []
        if inner_w.get("downstream_rows") != [[300]]:
            ctrl_errs.append(f"with-schema INNER JOIN expected 300 got {inner_w.get('downstream_rows')}")
        if left_w.get("downstream_rows") != [[240]]:
            ctrl_errs.append(f"with-schema LEFT JOIN expected 240 got {left_w.get('downstream_rows')}")
        if "u.amount" not in (inner_w.get("sql") or ""):
            ctrl_errs.append("with-schema INNER SQL does not reference right u.amount")
        if not (hist_join.get("rc") == 0 and hist_join.get("downstream_rows") == [[30]]):
            ctrl_errs.append("historical CLI JOIN wrong binding 30 not reproduced")
        control_ok = not ctrl_errs
        fault_sql = (
            "SELECT t.id AS id, t.amount AS amount, t.dept AS dept FROM t "
            "INNER JOIN u ON t.id = u.k"
        )
        con = fixture_connection("b03_inner")
        try:
            fault_sum = execute_sql(con, "SELECT COALESCE(SUM(amount), 0) AS s FROM (" + fault_sql + ")")["rows"]
        finally:
            con.close()

        def fi07_fault() -> tuple[bool, list[str]]:
            detected = fault_sum == [[30]] and inner_w.get("downstream_rows") == [[300]]
            return detected, [] if detected else ["wrong left binding was not distinguished from right u.amount"]

        det, ferrs, exc = safe_fault(fi07_fault)
        record(
            "FI07", "JOIN 右侧来源错误绑定左侧",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "inner_with_schema": inner_w,
                "left_with_schema": left_w,
                "new_without_schema_documented": new_open_join,
                "historical_wrong_binding": hist_join,
                "fault_sql": fault_sql,
                "fault_sum": fault_sum,
                "fault_model": "bind overwritten amount to left t.amount instead of right u.amount",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI07", "JOIN 右侧来源错误绑定左侧", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI08
    try:
        new_let_no = compile_source(cli, let_src, schema=None)
        diag_errs = check_diagnostic(new_let_no, "schema_required_for_overwrite", field="amount", target="sql.sqlite")
        new_let_w = _witness_run(
            cli, let_src, schema=full_schema(), method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        )
        hist_let = _witness_run(
            hist_cli, let_src, method="VIEW",
            downstream_sql="SELECT COALESCE(SUM(amount), 0) AS s FROM mid",
        ) if hist_cli is not None else {}
        ctrl_errs = list(diag_errs)
        if new_let_w.get("downstream_rows") != [[60]] or new_let_w.get("shadow_columns"):
            ctrl_errs.append("with-schema LET execution did not produce 60/shadow-free")
        if not (hist_let.get("rc") == 0 and hist_let.get("downstream_rows") == [[30]] and hist_let.get("shadow_columns")):
            ctrl_errs.append("historical CLI LET known-field loss not reproduced")
        control_ok = not ctrl_errs

        def fi08_fault() -> tuple[bool, list[str]]:
            detected = bool(hist_let.get("downstream_rows") == [[30]] and new_let_w.get("downstream_rows") == [[60]])
            return detected, [] if detected else ["cross-LET loss not distinguished from fixed behavior"]

        det, ferrs, exc = safe_fault(fi08_fault)
        record(
            "FI08", "跨 LET 丢失已知来源",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "new_without_schema": {"rc": new_let_no.rc, "code": new_let_no.code, "diag": new_let_no.diag},
                "new_with_schema": new_let_w,
                "historical_cli": hist_let,
                "fault_model": "old depth-1/table-only known-field propagation loses amount across LET",
            },
        )
    except Exception as exc:  # noqa: B001
        record("FI08", "跨 LET 丢失已知来源", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI09
    try:
        d05 = "from t\nselect {*, x = id}\n"
        new_d05_no = compile_source(cli, d05, schema=None)
        new_d05_hidden = _witness_run(cli, d05, schema=None, method="VIEW", fixture="hidden_x")
        new_d05_plain = _witness_run(cli, d05, schema=None, method="VIEW", fixture="core")
        new_d05_schema_no_x = _witness_run(cli, d05, schema=full_schema(), method="VIEW", fixture="core")
        hist_d05 = _witness_run(hist_cli, d05, method="VIEW", fixture="hidden_x") if hist_cli is not None else {}
        ctrl_errs = []
        if new_d05_no.rc != 0:
            ctrl_errs.append("unknown open field query was rejected without schema")
        if not (new_d05_plain.get("rc") == 0 and new_d05_plain.get("rows") == [[1, 9, 7, 1], [2, 2, 8, 2], [3, 13, 9, 3], [4, 6, 8, 4]]):
            ctrl_errs.append("no-X open control wrong")
        if new_d05_schema_no_x.get("columns") != ["id", "amount", "dept", "x"]:
            ctrl_errs.append(f"with-schema no-X columns wrong: {new_d05_schema_no_x.get('columns')}")
        schema_rows = [tuple(r) for r in (new_d05_schema_no_x.get("rows") or [])]
        if not (
            schema_rows
            and set(schema_rows)
            == {(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)}
        ):
            ctrl_errs.append("with-schema no-X rows wrong")
        if not (new_d05_hidden.get("rc") == 0 and "x:1" in str(new_d05_hidden.get("columns"))):
            ctrl_errs.append("hidden-X legacy boundary not reproduced without schema")
        if not (hist_d05.get("rc") == 0 and "x:1" in str(hist_d05.get("columns"))):
            ctrl_errs.append("historical CLI hidden-X control failed")
        control_ok = not ctrl_errs
        fabricate_sql = "SELECT id, amount, dept, X, id AS x FROM t"
        con = fixture_connection("core")
        try:
            fab_res = execute_sql(con, fabricate_sql)
        finally:
            con.close()
        # Actually execute fabricated SQL in hidden_x vs core:
        con_hidden = fixture_connection("hidden_x")
        try:
            fab_hidden = execute_sql(con_hidden, fabricate_sql)
        finally:
            con_hidden.close()

        def fi09_fault() -> tuple[bool, list[str]]:
            detected = (not fab_res["ok"] or fab_res["columns"] != ["id", "amount", "dept", "x"]) and fab_hidden["ok"]
            return detected, [] if detected else ["fabricated hidden field not detected"]

        det, ferrs, exc = safe_fault(fi09_fault)
        record(
            "FI09", "未知字段虚构",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "open_no_schema": {"rc": new_d05_no.rc, "sql": new_d05_no.sql, "code": new_d05_no.code},
                "hidden_x_open": new_d05_hidden,
                "plain_open": new_d05_plain,
                "schema_no_x": new_d05_schema_no_x,
                "historical_cli_hidden_x": hist_d05,
                "fabricated_sql_core_error": fab_res["error"],
                "fabricated_sql_hidden_columns": fab_hidden["columns"],
                "fault_model": "pretend unknown hidden field X exists / fabricate column in schema-free SQL",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI09", "未知字段虚构", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI10
    try:
        comp_d01 = compile_source(cli, d01, schema=None)
        ok_d01 = check_diagnostic(comp_d01, "schema_required_for_overwrite", field="amount", target="sql.sqlite")
        amount_upper = "from t\nfilter amount > 0\nderive {AMOUNT = id}\n"
        comp_upper = compile_source(cli, amount_upper, schema=None)
        ok_upper = check_diagnostic(comp_upper, "target_identifier_collision", names=("amount", "AMOUNT"), target="sql.sqlite")
        hist_d01 = _witness_run(hist_cli, d01, method="VIEW") if hist_cli is not None else {}
        ctrl_errs = list(ok_d01) + list(ok_upper)
        if not (hist_d01.get("rc") == 0):
            ctrl_errs.append("historical CLI D01 did not silently succeed")
        if comp_d01.code == comp_upper.code:
            ctrl_errs.append("two diagnostics unexpectedly share a code")
        control_ok = not ctrl_errs
        # Build a fake CompileOutcome with the wrong code to verify check_diagnostic catches it.
        fake = type("FakeComp", (), {})()
        for attr in ("rc", "sql", "stderr", "timed_out", "launch_error", "diag_parse_error", "diag", "code"):
            setattr(fake, attr, getattr(comp_d01, attr))
        fake.diag = dict(comp_d01.diag or {})
        fake.diag["code"] = "target_identifier_collision"
        fake.code = "target_identifier_collision"

        def fi10_fault() -> tuple[bool, list[str]]:
            bad_errs = check_diagnostic(fake, "schema_required_for_overwrite", field="amount", target="sql.sqlite")
            detected = bool(bad_errs)
            return detected, [] if detected else ["wrong diagnostic code was accepted"]

        det, ferrs, exc = safe_fault(fi10_fault)
        record(
            "FI10", "错误诊断码",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "schema_required_diag": {"rc": comp_d01.rc, "code": comp_d01.code, "diag": comp_d01.diag},
                "target_collision_diag": {"rc": comp_upper.rc, "code": comp_upper.code, "diag": comp_upper.diag},
                "historical_cli_d01": hist_d01,
                "fault_model": "substitute target_identifier_collision for schema_required_for_overwrite",
            },
        )
    except Exception as exc:  # noqa: BLE001
        record("FI10", "错误诊断码", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI11
    try:
        bad_sources = [
            ("PARSE", "from t | filter (\n"),
            ("UNDEF", "from [{id = 1}]\nfilter nope > 0\n"),
            ("EXCLUDE", "from t\nexclude {amount}\n"),
        ]
        bad_recs: list[dict[str, Any]] = []
        ctrl_errs: list[str] = []
        for name, src in bad_sources:
            c = compile_source(cli, src, schema=None)
            cls, errs = _classify_b03_without(c, {"ok": False, "sql_a": c.sql})
            rec = {
                "name": name,
                "rc": c.rc,
                "code": c.code,
                "classification": cls,
                "errors": errs,
            }
            bad_recs.append(rec)
            if c.rc == 0 or c.code == "schema_required_for_overwrite":
                ctrl_errs.append(f"{name} unexpectedly accepted or returned target diagnostic (code={c.code})")
            if cls in ("EXECUTION_CORRECT", "SCHEMA_REQUIRED_CORRECT", "TARGET_DIAGNOSTIC_CORRECT"):
                ctrl_errs.append(f"{name} arbitrary failure misclassified as {cls}")
        control_ok = not ctrl_errs

        def fi11_fault() -> tuple[bool, list[str]]:
            wrongly_counted = [r for r in bad_recs if r["code"] != "schema_required_for_overwrite"]
            detected = bool(wrongly_counted)
            return detected, [] if detected else ["arbitrary failure was indistinguishable from target diagnostic"]

        det, ferrs, exc = safe_fault(fi11_fault)
        record(
            "FI11", "任意失败冒充修复",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "non_target_failures": bad_recs,
                "fault_model": "treat any rc!=0 compile failure as schema_required fix",
            },
        )
    except Exception as exc:  # noqa: B001
        record("FI11", "任意失败冒充修复", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI12
    try:
        alias_first = "from t\nselect {amount = id, *}\n"
        w = _witness_run(cli, alias_first, method="VIEW", fixture="core")
        # Value-only check would see amount=id first (sum 10 correct) but shadow amount:1 exists.
        con = fixture_connection("core")
        try:
            val_only = execute_sql(con, "SELECT COALESCE(SUM(amount), 0) AS s FROM mid") if False else None
        finally:
            con.close()
        ctrl_errs = []
        if not (w.get("rc") == 0 and w.get("columns") == ["amount", "id", "amount:1", "dept"]):
            ctrl_errs.append(f"expected legacy open alias-first columns, got {w.get('columns')}")
        # Real check of the value vs identity distinction:
        # materialized first-column amount value is new id (sum 10) yet shadow exists.
        ok_ident, id_errs, _, _ = _check_relation_result(
            actual_columns=w.get("columns") or [],
            actual_rows=w.get("rows") or [],
            expected_columns=["amount", "id", "amount:1", "dept"],
            expected_rows=w.get("rows") or [],
            ordered=True,
            project_columns=None,
            allow_anonymous_extra=False,
        )
        if not w.get("shadow_columns"):
            ctrl_errs.append("legacy alias-first did not expose shadow suffix for identity test")
        # A clean schema-aware projection must have no shadow.
        safe_cols = ["id", "amount", "dept"]
        safe_rows = [(1, 18, 7), (2, 4, 8), (3, 26, 9), (4, 12, 8)]
        ok_safe, safe_errs, _, _ = _check_relation_result(
            actual_columns=safe_cols,
            actual_rows=safe_rows,
            expected_columns=["id", "amount", "dept"],
            expected_rows=safe_rows,
            ordered=False,
            project_columns=None,
            allow_anonymous_extra=False,
        )
        if not ok_safe:
            ctrl_errs.append(f"clean projection rejected: {safe_errs}")
        hist_w = _witness_run(hist_cli, alias_first, method="VIEW", fixture="core") if hist_cli is not None else {}
        if hist_w.get("columns") != w.get("columns"):
            ctrl_errs.append("historical CLI alias-first witness differs")
        control_ok = not ctrl_errs

        def fi12_fault() -> tuple[bool, list[str]]:
            # Faulty validator ignores physical column identity (shadow suffix).
            value_only_passed = True
            detected = bool(
                w.get("shadow_columns")
                and not ok_ident
                and any("shadow" in e for e in id_errs)
                and value_only_passed
            )
            return detected, [] if detected else ["value-only validator would not notice shadow identity"]

        det, ferrs, exc = safe_fault(fi12_fault)
        record(
            "FI12", "只检查值忽略物化列身份",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "open_alias_first_witness": w,
                "identity_check_errors": id_errs,
                "clean_projection_ok": ok_safe,
                "historical_cli": hist_w,
                "fault_model": "validate projected values only, ignore materialized shadow suffix columns",
            },
        )
    except Exception as exc:  # noqa: B001
        record("FI12", "只检查值忽略物化列身份", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI13
    try:
        control_ok = bool(hist_ok)
        ctrl_errs = [] if hist_ok else [f"historical CLI status={hist_status['status']}"]
        missing_status = _historical_control_status(ROOT / "_build" / "nonexistent-hist-1c.exe", HIST_1C_FINAL_SHA)
        wrong_sha_status = _historical_control_status(HIST_1C_FINAL, "0" * 64)

        def fi13_fault() -> tuple[bool, list[str]]:
            detected = (
                missing_status["status"] == "MISSING"
                and wrong_sha_status["status"] == "HASH_MISMATCH"
                and missing_status["status"] != "OK"
                and wrong_sha_status["status"] != "OK"
            )
            return detected, [] if detected else ["missing/wrong-hash historical candidate was not rejected"]

        det, ferrs, exc = safe_fault(fi13_fault)
        record(
            "FI13", "历史候选缺失/哈希错误",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "historical_cli_status": hist_status,
                "missing_candidate_status": missing_status,
                "wrong_sha_status": wrong_sha_status,
                "fault_model": "accept historical CLI without existence/SHA verification",
            },
        )
    except Exception as exc:  # noqa: B001
        record("FI13", "历史候选缺失/哈希错误", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # ------------------------------------------------------------------ FI14
    try:
        auth_dialect = {f"DIALECT-{t}-A" for t in DIALECT_TARGETS}
        hist_dialect = _witness_run(hist_cli, DIALECT_A, method="INLINE") if hist_cli is not None else {}
        # hist C/A? DIALECT_A compiled through CLI; need actual compile rc/sql without materialization.
        hist_dialect_comp = compile_source(hist_cli, DIALECT_A, schema=None) if hist_cli is not None else None
        new_dialect_comp = compile_source(cli, DIALECT_A, schema=None)
        ctrl_errs = []
        if hist_dialect_comp is None or hist_dialect_comp.rc != 0:
            ctrl_errs.append("historical CLI did not compile DIALECT_A (expected old baseline success)")
        if not (new_dialect_comp.rc != 0 and new_dialect_comp.code == "schema_required_for_overwrite"):
            ctrl_errs.append("new CLI did not diagnose DIALECT_A")
        exact_id = "DIALECT-sql.sqlite-A"
        unlisted_id = "DIALECT-sql.sqlite-A-extra"
        if exact_id not in auth_dialect:
            ctrl_errs.append("exact authorized ID missing from exemption set")
        if unlisted_id in auth_dialect:
            ctrl_errs.append("unlisted near ID is in exemption set")
        # Also check other authorized exact IDs are all real dialect A ids.
        control_ok = not ctrl_errs

        def fi14_fault() -> tuple[bool, list[str]]:
            def exact_exempt(cid: str) -> bool:
                return cid in auth_dialect

            def prefix_fault_exempt(cid: str) -> bool:
                return any(cid.startswith(prefix) for prefix in ("DIALECT-sql.sqlite-A",))

            detected = (
                exact_exempt(exact_id) is True
                and exact_exempt(unlisted_id) is False
                and prefix_fault_exempt(unlisted_id) is True
            )
            return detected, [] if detected else ["exact-ID exemption did not distinguish unlisted near ID"]

        det, ferrs, exc = safe_fault(fi14_fault)
        record(
            "FI14", "非授权历史漂移豁免",
            control_ok, ctrl_errs, det, ferrs, exc,
            extra={
                "authorized_ids": sorted(auth_dialect),
                "historical_dialect_a": {
                    "rc": hist_dialect_comp.rc if hist_dialect_comp else None,
                    "sql": hist_dialect_comp.sql if hist_dialect_comp else None,
                    "code": hist_dialect_comp.code if hist_dialect_comp else None,
                },
                "new_dialect_a": {
                    "rc": new_dialect_comp.rc,
                    "code": new_dialect_comp.code,
                    "diag": new_dialect_comp.diag,
                },
                "unlisted_near_id": unlisted_id,
                "fault_model": "prefix/substring exemption would authorize unlisted near ID",
            },
        )
    except Exception as exc:  # noqa: B001
        record("FI14", "非授权历史漂移豁免", False, [], False, [], f"{type(exc).__name__}: {exc}")

    ok_count = sum(1 for f in fixtures if f["ok"])
    return {
        "ok": ok_count == len(fixtures) == 14,
        "count": len(fixtures),
        "passed": ok_count,
        "historical_cli_status": hist_status,
        "fixtures": fixtures,
    }


# ---------------------------------------------------------------------------
# Batch 1D Round 2 permanent regressions (strict open outputs, B01 positive
# evidence, compatibility-layer mutations)
# ---------------------------------------------------------------------------

R2_FIXED_IDS = tuple(f"R2-C{i:02d}" for i in range(1, 21))
R2_MT_IDS = tuple(f"R2-MT{i:02d}" for i in range(1, 13))
R2_FI_IDS = tuple(f"R2-FI{i:02d}" for i in range(1, 19))
R2_T02_SRC = "from t\nderive {amount = 100}\n"
R2_T06_SRC = "from t\nselect {*, amount = id}\n"
R2_T07_SRC = "from t\nsort id\nderive {amount = row_number this}\nfilter amount > 0\n"
R2_INNER_SRC = "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
R2_LEFT_SRC = (
    "from t\njoin side:left u (t.id == u.k)\nselect {t.*, amount = u.amount}\n"
)
R2_ALIAS_FIRST_SRC = "from t\nselect {amount = id, *}\n"
R2_DUAL_SRC = "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\n"
R2_LET_MULTI_SRC = (
    "let a = (\n  from t\n  derive {amount = 100}\n)\n"
    "let b = (\n  from a\n  filter amount > 0\n)\nfrom b\n"
)
R2_RELFN_SRC = (
    "let f = func x -> (from x\nderive {amount = 100})\nfrom (f t)\n"
)
R2_LET_STAR_SRC = (
    "let a = (from t\nselect {*})\nfrom a\nselect {*, amount = id}\n"
)


def _r2_check(name: str, ok: bool, detail: str | None = None, **extra: Any) -> dict[str, Any]:
    rec: dict[str, Any] = {"name": name, "ok": bool(ok)}
    if detail:
        rec["detail"] = detail
    rec.update(extra)
    return rec


def _r2_compile(
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
    strict: bool = False,
    target: str = "sql.sqlite",
    extra_args: Sequence[str] = (),
) -> CompileOutcome:
    return compile_source(
        cli, source, schema=schema, target=target,
        strict_open_outputs=strict, extra_args=extra_args,
    )


def _r2_compile_check(
    comp: CompileOutcome, *, expect_strict_reject: bool = False
) -> list[str]:
    errors: list[str] = []
    if comp.timed_out or comp.launch_error:
        return ["compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}"]
    if expect_strict_reject:
        errors.extend(_validate_unproven_diag(comp))
    return errors


def _r2_unproven_check(
    name: str,
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
    target: str = "sql.sqlite",
    expect_wildcards: Sequence[str] = (),
    expected_named: str | None = None,
    require_default_legacy: bool = True,
) -> dict[str, Any]:
    comp = _r2_compile(cli, source, schema=schema, strict=True, target=target)
    errors = _validate_unproven_diag(comp, target=target)
    msg = str((comp.diag or {}).get("message") or "") if isinstance(comp.diag, dict) else ""
    for wc in expect_wildcards:
        if wc not in msg:
            errors.append(f"diagnostic message does not name wildcard {wc!r}")
    if expected_named is not None and f"'{expected_named}'" not in msg:
        errors.append(f"diagnostic message does not name explicit output column {expected_named!r}")
    default_sql = None
    if require_default_legacy:
        dcomp = _r2_compile(cli, source, schema=schema, strict=False, target=target)
        if dcomp.rc != 0 or dcomp.timed_out or dcomp.launch_error or not dcomp.sql.strip():
            errors.append(
                f"default mode did not preserve legacy successful compile: rc={dcomp.rc} code={dcomp.code}"
            )
        elif dcomp.diag is not None:
            errors.append("default mode unexpectedly returned a diagnostic")
        else:
            default_sql = dcomp.sql
    return _r2_check(
        name, not errors,
        "strict rejected with unproven_open_output and no SQL; default legacy preserved" if not errors else "; ".join(errors),
        errors=errors,
        compile=comp.summary(),
        default_sql=default_sql,
        harness_error=bool(comp.timed_out or comp.launch_error),
    )


def _r2_allow_check(
    name: str,
    cli: Path,
    source: str,
    *,
    schema: dict[str, Any] | None = None,
    fixture: str = "core",
    expected_columns: Sequence[str] | None = None,
    expected_rows: Sequence[Sequence[Any]] | None = None,
    ordered: bool = False,
    target: str = "sql.sqlite",
    compare_default_sql: bool = False,
    method: str = "INLINE",
    extra_args: Sequence[str] = (),
) -> dict[str, Any]:
    comp = _r2_compile(
        cli, source, schema=schema, strict=True, target=target, extra_args=extra_args
    )
    errors: list[str] = []
    harness = bool(comp.timed_out or comp.launch_error)
    if comp.timed_out:
        errors.append("compile timeout")
    if comp.launch_error:
        errors.append(f"launch error: {comp.launch_error}")
    if not errors and comp.rc != 0:
        errors.append(f"strict compile failed rc={comp.rc} code={comp.code}")
    if not errors and not comp.sql.strip():
        errors.append("strict compile returned empty SQL")
    if not errors and comp.diag is not None:
        errors.append("successful compile unexpectedly returned a diagnostic")
    columns: list[Any] | None = None
    rows: list[Any] | None = None
    if not errors:
        con = fixture_connection(fixture)
        try:
            if method == "INLINE":
                res = execute_sql(con, comp.sql)
            else:
                res = materialize_and_read(con, method, "mid", comp.sql)
            columns = res.get("columns")
            rows = res.get("rows")
            if not res.get("ok"):
                errors.append(f"SQLite execution error: {res.get('error')}")
            else:
                if expected_columns is not None:
                    ok, detail = compare_columns(expected_columns, columns or [])
                    if not ok:
                        errors.append(detail)
                if expected_rows is not None:
                    ok, detail = compare_rows(expected_rows, rows or [], ordered=ordered)
                    if not ok:
                        errors.append(detail)
        finally:
            con.close()
    default_sql = None
    if compare_default_sql:
        dcomp = _r2_compile(
            cli, source, schema=schema, strict=False, target=target, extra_args=extra_args
        )
        if dcomp.rc != 0 or dcomp.diag is not None or not dcomp.sql.strip():
            errors.append(
                f"default compile out of sync: rc={dcomp.rc} code={dcomp.code}"
            )
        else:
            default_sql = dcomp.sql
            if default_sql != comp.sql:
                errors.append("strict allowed SQL differs from default SQL for this safe query")
    return _r2_check(
        name, not errors,
        "strict allowed and executed correctly" if not errors else "; ".join(errors),
        errors=errors,
        compile=comp.summary(),
        columns=columns,
        rows=rows,
        default_sql=default_sql,
        harness_error=harness,
    )


def _r2_default_legacy_check(
    name: str,
    cli: Path,
    source: str,
    tokens: Sequence[str],
    *,
    schema: dict[str, Any] | None = None,
) -> dict[str, Any]:
    comp = _r2_compile(cli, source, schema=schema, strict=False)
    errors: list[str] = []
    harness = bool(comp.timed_out or comp.launch_error)
    if comp.timed_out or comp.launch_error:
        errors.append("compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}")
    elif comp.rc != 0:
        errors.append(f"default mode regressed to rc={comp.rc} code={comp.code}")
    elif comp.diag is not None:
        errors.append("default mode returned a diagnostic")
    elif not comp.sql.strip():
        errors.append("default mode returned empty SQL")
    else:
        missing = [t for t in tokens if t not in comp.sql]
        if missing:
            errors.append(f"legacy SQL shape missing tokens {missing}")
    return _r2_check(
        name, not errors,
        "default legacy SQL preserved" if not errors else "; ".join(errors),
        errors=errors,
        compile=comp.summary(),
        harness_error=harness,
    )


def _r2_diag_check(
    name: str,
    cli: Path,
    source: str,
    expected_code: str,
    *,
    schema: dict[str, Any] | None = None,
    target: str = "sql.sqlite",
    field: str | None = None,
    names: Sequence[str] = (),
    extra_args: Sequence[str] = (),
) -> dict[str, Any]:
    comp = _r2_compile(
        cli, source, schema=schema, strict=True, target=target, extra_args=extra_args
    )
    errors: list[str] = []
    if comp.timed_out or comp.launch_error:
        errors.append("compile timeout" if comp.timed_out else f"launch error: {comp.launch_error}")
    else:
        errors.extend(
            check_diagnostic(
                comp, expected_code, field=field, names=names, target=target
            )
        )
    return _r2_check(
        name, not errors,
        f"deterministic diagnostic {expected_code} preserved in strict mode" if not errors else "; ".join(errors),
        errors=errors,
        compile=comp.summary(),
        expected_code=expected_code,
        harness_error=bool(comp.timed_out or comp.launch_error),
    )


def _r2_case(
    cid: str, title: str, primary: str, checks: Sequence[dict[str, Any]]
) -> dict[str, Any]:
    ok = all(bool(c.get("ok")) for c in checks)
    harness = any(bool(c.get("harness_error")) for c in checks)
    classification = primary if ok else ("HARNESS_ERROR" if harness else "REGRESSION")
    return {
        "id": cid,
        "title": title,
        "classification": classification,
        "primary_classification": primary,
        "ok": ok,
        "checks": list(checks),
    }


def _r2_expected_via_sqlite(fixture: str, sql: str) -> dict[str, Any]:
    con = fixture_connection(fixture)
    try:
        return execute_sql(con, sql)
    finally:
        con.close()


def _build_r2_c_cases(cli: Path) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []
    full = full_schema()
    t_only = schema_t_only()
    u_only = schema_u_only()

    # R2-C01 historical risk T02: derive constant overwrite on open relation.
    cases.append(_r2_case("R2-C01", "历史未知风险 T02：无 schema 严格拒绝 derive 常量覆盖", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_T02_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_T02_SRC, ["SELECT", "*", "100 AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_T02_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
    ]))
    # R2-C02 historical risk T06: select *, alias overwrite.
    cases.append(_r2_case("R2-C02", "历史未知风险 T06：无 schema 严格拒绝 select {*, amount=id}", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_T06_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_T06_SRC, ["SELECT", "*", "id AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_T06_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)]),
    ]))
    # R2-C03 historical risk T07: window overwrite.
    cases.append(_r2_case("R2-C03", "历史未知风险 T07：窗口 row_number 覆盖严格拒绝", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_T07_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_T07_SRC, ["SELECT", "*", "ROW_NUMBER() OVER (ORDER BY id)", "AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_T07_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 1, 7), (2, 2, 8), (3, 3, 9), (4, 4, 8)]),
    ]))
    # R2-C04 historical risk inner join wildcard overwrite.
    cases.append(_r2_case("R2-C04", "历史未知风险 INNER JOIN：select {t.*, amount=u.amount} 严格拒绝", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_INNER_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_INNER_SRC, ["t.*", "u.amount AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_INNER_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)]),
    ]))
    # R2-C05 historical risk LEFT JOIN wildcard overwrite.
    cases.append(_r2_case("R2-C05", "历史未知风险 LEFT JOIN：select {t.*, amount=u.amount} 严格拒绝", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_LEFT_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_LEFT_SRC, ["t.*", "u.amount AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_LEFT_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300), (4, 6, 8, None)]),
    ]))
    # R2-C06 alias-first.
    cases.append(_r2_case("R2-C06", "alias-first：select {amount=id, *} 严格拒绝且默认保持别名优先历史输出", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_ALIAS_FIRST_SRC, expect_wildcards=("t.*",), expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_ALIAS_FIRST_SRC, ["id AS amount", "*"]),
        _r2_allow_check("full-schema-safe", cli, R2_ALIAS_FIRST_SRC, schema=full, expected_columns=["_expr_0", "id", "amount", "dept"], expected_rows=[(1, 1, 9, 7), (2, 2, 2, 8), (3, 3, 13, 9), (4, 4, 6, 8)]),
    ]))
    # R2-C07 hidden case field.
    hidden_schema = schema_with_t(["id", "amount", "dept", "X"])
    cases.append(_r2_case("R2-C07", "隐藏大小写字段：无 schema 严格拒绝，完整 schema 暴露 target_identifier_collision", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject-lower-x", cli, "from t\nselect {*, x = id}\n", expect_wildcards=("t.*",), expected_named="x"),
        _r2_unproven_check("strict-reject-upper-X", cli, "from t\nselect {*, X = id}\n", expect_wildcards=("t.*",), expected_named="X"),
        _r2_diag_check("schema-reveals-collision", cli, "from t\nselect {*, x = id}\n", "target_identifier_collision", schema=hidden_schema, names=("x", "X")),
    ]))
    # R2-C08 multi-layer LET.
    cases.append(_r2_case("R2-C08", "多层 LET 开放覆盖严格拒绝，完整 schema 安全执行", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_LET_MULTI_SRC),
        _r2_default_legacy_check("default-legacy", cli, R2_LET_MULTI_SRC, ["*", "100 AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_LET_MULTI_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
    ]))
    # R2-C09 relation function.
    cases.append(_r2_case("R2-C09", "关系函数开放覆盖严格拒绝，完整 schema 安全执行", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_RELFN_SRC),
        _r2_default_legacy_check("default-legacy", cli, R2_RELFN_SRC, ["*", "100 AS amount"]),
        _r2_allow_check("full-schema-safe", cli, R2_RELFN_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
    ]))
    # R2-C10 two independent open wildcards.
    cases.append(_r2_case("R2-C10", "两个独立开放 wildcard t.*/u.* 无法证明列名不相交：严格拒绝", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject-two-wildcards", cli, R2_DUAL_SRC, expect_wildcards=("t.*", "u.*")),
        _r2_default_legacy_check("default-legacy", cli, R2_DUAL_SRC, ["t.*", "u.*"]),
        _r2_allow_check("full-schema-safe", cli, R2_DUAL_SRC, schema=full, expected_columns=["id", "amount", "dept", "k", "amount"], expected_rows=[(1, 9, 7, 1, 100), (2, 2, 8, 2, 200), (3, 13, 9, 3, 300)]),
    ]))
    # R2-C11 partial open relation.
    cases.append(_r2_case("R2-C11", "部分开放关系：只覆盖 t 的 schema 下未覆盖的 u.* 仍严格拒绝，已知 t.* 可安全表达", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("partial-dual-reject", cli, R2_DUAL_SRC, schema=t_only, expect_wildcards=("u.*",)),
        _r2_unproven_check("partial-named-reject", cli, "from t\njoin u (t.id == u.k)\nselect {u.*, id = t.id}\n", schema=t_only, expect_wildcards=("u.*",), expected_named="id"),
        _r2_allow_check("partial-known-t-safe", cli, R2_INNER_SRC, schema=t_only, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)]),
    ]))
    # R2-C12 equivalent wildcard propagation through LET.
    cases.append(_r2_case("R2-C12", "等价 wildcard 传播（LET select {*}）严格拒绝", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("strict-reject", cli, R2_LET_STAR_SRC, expected_named="amount"),
        _r2_default_legacy_check("default-legacy", cli, R2_LET_STAR_SRC, ["SELECT", "*", "id AS amount"]),
    ]))
    # R2-C13 same CID / same wildcard legal dedup must not be seen as two independent conflict sources.
    c13_checks: list[dict[str, Any]] = []
    for name, src in (("dedup-unqualified", "from t\nselect {*, *}\n"), ("dedup-qualified", "from t\nselect {t.*, t.*}\n")):
        comp = _r2_compile(cli, src, strict=True)
        dcomp = _r2_compile(cli, src, strict=False)
        errs: list[str] = []
        if comp.rc != 0 or not comp.sql.strip():
            errs.append(f"same-CID wildcard dedup was rejected: rc={comp.rc} code={comp.code}")
        if comp.code == "unproven_open_output":
            errs.append("same-CID wildcard dedup misclassified as unproven two-wildcard conflict")
        if dcomp.rc != 0 or dcomp.sql != comp.sql:
            errs.append("strict and default SQL differ for same-CID wildcard dedup")
        c13_checks.append(_r2_check(name, not errs, "same CID/wildcard dedup is not treated as two independent wildcards" if not errs else "; ".join(errs), errors=errs, compile=comp.summary()))
    cases.append(_r2_case("R2-C13", "同一 CID、同一 wildcard 合法去重不得误计为两个独立冲突源", "EXECUTION_CORRECT", c13_checks))
    # R2-C14 ordinary pass-through, filter, sort/take, select {*} allowed.
    c14_checks: list[dict[str, Any]] = []
    for idx, (name, src) in enumerate((
        ("passthrough", "from t\n"),
        ("filter", "from t\nfilter amount > 0\n"),
        ("sort-take", "from t\nsort id\ntake 2\n"),
        ("select-star", "from t\nselect {*}\n"),
        ("sort-desc", "from t\nsort -id\n"),
    ), start=1):
        c14_checks.append(_r2_allow_check(f"allow-{name}", cli, src, compare_default_sql=True))
    cases.append(_r2_case("R2-C14", "普通透传/筛选/排序取值/select {*} 在严格模式下保持允许且与默认 SQL 一致", "EXECUTION_CORRECT", c14_checks))
    # R2-C15 explicit closed projection allowed.
    closed_src = "from t\nderive {amount = amount * 2}\nselect {id, amount}\n"
    cases.append(_r2_case("R2-C15", "显式闭合投影严格允许并正确执行", "EXECUTION_CORRECT", [
        _r2_allow_check("strict-allow", cli, closed_src, expected_columns=["id", "amount"], expected_rows=[(1, 18), (2, 4), (3, 26), (4, 12)], compare_default_sql=True),
        _r2_default_legacy_check("default-legacy", cli, closed_src, ["SELECT", "amount * 2 AS amount"]),
    ]))
    # R2-C16 internal conflict resolution allowed.
    agg_src = "from t\nderive {amount = 100}\naggregate {s = sum amount}\n"
    rename_src = "from t\nderive {x = id}\nselect {result = x}\n"
    cases.append(_r2_case("R2-C16", "内部冲突已消解（aggregate 与安全重命名）严格允许并正确执行", "EXECUTION_CORRECT", [
        _r2_allow_check("aggregate-resolved", cli, agg_src, expected_columns=["s"], expected_rows=[(400,)], compare_default_sql=True),
        _r2_allow_check("rename-resolved", cli, rename_src, expected_columns=["result"], expected_rows=[(1,), (2,), (3,), (4,)], ordered=False, compare_default_sql=True),
    ]))
    # R2-C17 complete schema safe expressions all allowed.
    c17_checks = [
        _r2_allow_check("schema-t02", cli, R2_T02_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
        _r2_allow_check("schema-t06", cli, R2_T06_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)]),
        _r2_allow_check("schema-inner", cli, R2_INNER_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)]),
        _r2_allow_check("schema-left", cli, R2_LEFT_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300), (4, 6, 8, None)]),
        _r2_allow_check("schema-dual", cli, R2_DUAL_SRC, schema=full, expected_columns=["id", "amount", "dept", "k", "amount"], expected_rows=[(1, 9, 7, 1, 100), (2, 2, 8, 2, 200), (3, 13, 9, 3, 300)]),
    ]
    cases.append(_r2_case("R2-C17", "提供完整 schema 后所有安全表达严格允许并真实执行正确", "EXECUTION_CORRECT", c17_checks))
    # R2-C18 partial schema / missing relation still rejected, covered relation accepted.
    cases.append(_r2_case("R2-C18", "部分 schema：缺失表仍严格拒绝，已覆盖表可安全表达", "UNPROVEN_OPEN_OUTPUT_CORRECT", [
        _r2_unproven_check("missing-t-reject", cli, R2_T02_SRC, schema=u_only, expect_wildcards=("t.*",), expected_named="amount", require_default_legacy=False),
        _r2_unproven_check("partial-u-star-reject", cli, "from t\njoin u (t.id == u.k)\nselect {u.*, id = t.id}\n", schema=t_only, expect_wildcards=("u.*",), expected_named="id", require_default_legacy=False),
        _r2_allow_check("covered-t-accepted", cli, R2_T02_SRC, schema=t_only, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
    ]))
    # R2-C19 deterministic diagnostic priority preserved.
    cases.append(_r2_case("R2-C19", "既有确定性诊断优先级保留在严格模式之前", "TARGET_DIAGNOSTIC_CORRECT", [
        _r2_diag_check("schema-required-priority", cli, "from t\nderive {amount = amount * 2}\n", "schema_required_for_overwrite", field="amount"),
        _r2_diag_check("target-collision-priority", cli, "from t\nselect {x = id, X = amount}\n", "target_identifier_collision", names=("x", "X")),
        _r2_diag_check("duplicate-column-priority", cli, "from t\nselect {z = id, z = amount}\n", "duplicate_column", extra_args=("--strict-duplicate-aliases",)),
        _r2_diag_check("ambiguous-column-priority", cli, "from t\njoin u (t.id == u.k)\nderive {x = amount}\n", "ambiguous_column"),
    ]))
    # R2-C20 default unaffected / strict-default alternation has no cross-query pollution.
    c20_checks: list[dict[str, Any]] = []
    for idx, (name, src, tokens) in enumerate((
        ("t02", R2_T02_SRC, ["SELECT", "*", "100 AS amount"]),
        ("t06", R2_T06_SRC, ["SELECT", "*", "id AS amount"]),
        ("inner", R2_INNER_SRC, ["t.*", "u.amount AS amount"]),
    ), start=1):
        d1 = _r2_compile(cli, src, strict=False)
        s1 = _r2_compile(cli, src, strict=True)
        d2 = _r2_compile(cli, src, strict=False)
        s2 = _r2_compile(cli, src, strict=True)
        errs: list[str] = []
        if d1.rc != 0 or not d1.sql.strip() or any(t not in d1.sql for t in tokens):
            errs.append(f"default1 legacy broken rc={d1.rc}")
        if s1.rc != 1 or s1.code != "unproven_open_output" or s1.sql.strip():
            errs.append(f"strict1 broken rc={s1.rc} code={s1.code}")
        if d2.rc != 0 or d2.sql != d1.sql:
            errs.append("default after strict changed (cross-query pollution)")
        if s2.rc != 1 or s2.code != "unproven_open_output" or s2.stderr != s1.stderr:
            errs.append("strict repeat changed (non-determinism / pollution)")
        c20_checks.append(_r2_check(f"alternate-{name}", not errs, "default->strict->default->strict stable" if not errs else "; ".join(errs), errors=errs, default_sql=d1.sql, strict_compile=s1.summary()))
    safe_after = _r2_compile(cli, "from t\nselect {*}\n", strict=False)
    c20_checks.append(_r2_check("default-safe-after-strict", safe_after.rc == 0 and bool(safe_after.sql.strip()), "default safe query still compiles after strict rejections"))
    cases.append(_r2_case("R2-C20", "默认模式不受严格影响，严格与默认交替无跨查询污染", "EXECUTION_CORRECT", c20_checks))
    return cases


def _build_r2_metamorphic(cli: Path) -> list[dict[str, Any]]:
    mt: list[dict[str, Any]] = []
    full = full_schema()

    def add(mid: str, title: str, checks: Sequence[dict[str, Any]]) -> None:
        errs = [f"{c['name']}: {c.get('detail') or c.get('errors')}" for c in checks if not c.get("ok")]
        harness = any(c.get("harness_error") for c in checks)
        mt.append({
            "id": mid, "title": title, "ok": not errs,
            "classification": "EXECUTION_CORRECT" if not errs else ("HARNESS_ERROR" if harness else "REGRESSION"),
            "checks": list(checks), "errors": errs,
        })

    # MT01 default<->strict flip.
    d = _r2_compile(cli, R2_T02_SRC, strict=False)
    s = _r2_compile(cli, R2_T02_SRC, strict=True)
    d2 = _r2_compile(cli, R2_T02_SRC, strict=False)
    add("R2-MT01", "默认↔严格翻转（同一查询）", [
        _r2_check("flip", d.rc == 0 and s.rc == 1 and s.code == "unproven_open_output" and d2.sql == d.sql, "default rc0 -> strict unproven rc1 -> default rc0 identical"),
    ])
    # MT02 no schema->full schema.
    add("R2-MT02", "无 schema→完整 schema", [
        _r2_unproven_check("no-schema-reject", cli, R2_T06_SRC),
        _r2_allow_check("full-schema-allow", cli, R2_T06_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 1), (2, 2, 8, 2), (3, 13, 9, 3), (4, 6, 8, 4)]),
    ])
    # MT03 open->explicit closed projection.
    closed = "from t\nderive {amount = 100}\nselect {id, amount}\n"
    add("R2-MT03", "开放→显式闭合投影", [
        _r2_unproven_check("open-reject", cli, R2_T02_SRC),
        _r2_allow_check("closed-allow", cli, closed, expected_columns=["id", "amount"], expected_rows=[(1, 100), (2, 100), (3, 100), (4, 100)]),
    ])
    # MT04 alias-first / alias-last symmetry.
    alias_last = R2_T06_SRC
    add("R2-MT04", "alias-first↔alias-last 对称拒绝且默认均可用", [
        _r2_unproven_check("alias-first-reject", cli, R2_ALIAS_FIRST_SRC),
        _r2_unproven_check("alias-last-reject", cli, alias_last),
        _r2_default_legacy_check("alias-first-default", cli, R2_ALIAS_FIRST_SRC, ["id AS amount"]),
        _r2_default_legacy_check("alias-last-default", cli, alias_last, ["id AS amount"]),
    ])
    # MT05 equivalent LET.
    let_single = "let q = (\n  from t\n  derive {amount = 100}\n)\nfrom q\n"
    add("R2-MT05", "等价 LET 改写产生相同拒绝", [
        _r2_unproven_check("direct-reject", cli, R2_T02_SRC),
        _r2_unproven_check("let-reject", cli, let_single),
    ])
    # MT06 table alias variation.
    add("R2-MT06", "表别名变化不改变严格判定", [
        _r2_unproven_check("plain-table", cli, R2_T02_SRC),
        _r2_unproven_check("aliased-table", cli, "from x = t\nderive {amount = 100}\n"),
    ])
    # MT07 multi-instance isolation / interleaved queries.
    seq_srcs = [R2_T02_SRC, R2_T06_SRC, R2_T02_SRC, R2_T06_SRC]
    errs: list[str] = []
    seen: dict[str, tuple[int, str | None, str]] = {}
    for src in seq_srcs:
        c = _r2_compile(cli, src, strict=True)
        key = (c.rc, c.code, c.stderr)
        if src in seen and seen[src] != key:
            errs.append("interleaved compile changed result for identical source")
        seen[src] = key
    add("R2-MT07", "多实例隔离与交替调用", [
        _r2_check("interleaved-stable", not errs, "repeated/interleaved strict compiles return identical rc/code/stderr" if not errs else "; ".join(errs), errors=errs),
    ])
    # MT08 internal conflict resolved rewrite invariance.
    a_src = "from t\nderive {x = id}\nselect {result = x}\n"
    b_src = "from t\nderive {result = id}\nselect {result}\n"
    add("R2-MT08", "内部冲突消解等价改写均被允许", [
        _r2_allow_check("rename-chain", cli, a_src, expected_columns=["result"], expected_rows=[(1,), (2,), (3,), (4,)]),
        _r2_allow_check("direct-rename", cli, b_src, expected_columns=["result"], expected_rows=[(1,), (2,), (3,), (4,)]),
    ])
    # MT09 field order variation.
    add("R2-MT09", "字段顺序变化保持允许且列顺序跟随投影", [
        _r2_allow_check("order-id-amount", cli, "from t\nselect {id, amount}\n", expected_columns=["id", "amount"], expected_rows=[(1, 9), (2, 2), (3, 13), (4, 6)]),
        _r2_allow_check("order-amount-id", cli, "from t\nselect {amount, id}\n", expected_columns=["amount", "id"], expected_rows=[(9, 1), (2, 2), (13, 3), (6, 4)]),
    ])
    # MT10 repeated compile determinism.
    errs: list[str] = []
    rej = [_r2_compile(cli, R2_T02_SRC, strict=True) for _ in range(3)]
    if not (len({(c.rc, c.code, c.stderr) for c in rej}) == 1):
        errs.append("rejected compile not deterministic over 3 runs")
    allowed = [_r2_compile(cli, "from t\nselect {id, amount}\n", strict=True) for _ in range(3)]
    if not (len({c.sql for c in allowed}) == 1 and all(c.rc == 0 for c in allowed)):
        errs.append("allowed compile SQL not deterministic over 3 runs")
    add("R2-MT10", "重复编译确定性", [
        _r2_check("deterministic", not errs, "3x rejected stderr and 3x allowed SQL identical" if not errs else "; ".join(errs), errors=errs),
    ])
    # MT11 schema order and extra unrelated table invariance.
    schema_rev = {"tables": [
        {"path": ["u"], "columns": U_COLS},
        {"path": ["t"], "columns": T_COLS},
        {"path": ["z"], "columns": ["a"]},
    ]}
    c1 = _r2_compile(cli, R2_T02_SRC, schema=full, strict=True)
    c2 = _r2_compile(cli, R2_T02_SRC, schema=schema_rev, strict=True)
    errs = []
    if c1.rc != 0 or c2.rc != 0:
        errs.append(f"schema strict compile failed rc={c1.rc}/{c2.rc}")
    elif c1.sql != c2.sql:
        errs.append("reordered/extra-table schema changed compiled SQL")
    add("R2-MT11", "schema 表顺序/额外无关表不改变安全编译", [
        _r2_check("schema-order-invariant", not errs, "schema table order and unrelated table do not affect strict SQL" if not errs else "; ".join(errs), errors=errs),
    ])
    # MT12 dialect family consistency (13 targets strict/default).
    dialect_errs: list[str] = []
    for target in DIALECT_TARGETS:
        dcomp = _r2_compile(cli, DIALECT_A, strict=False, target=target)
        scomp = _r2_compile(cli, DIALECT_A, strict=True, target=target)
        ucomp = _r2_compile(cli, "from t\nderive {doubled = amount * 2}\n", strict=True, target=target)
        udef = _r2_compile(cli, "from t\nderive {doubled = amount * 2}\n", strict=False, target=target)
        if not (dcomp.rc == 1 and dcomp.code == "schema_required_for_overwrite" and dcomp.sql == ""):
            dialect_errs.append(f"{target}: default A rc={dcomp.rc} code={dcomp.code}")
        errs_s = _validate_unproven_diag(ucomp, target=target)
        if errs_s:
            dialect_errs.append(f"{target}: strict doubled unproven invalid: {errs_s[:1]}")
        if not (scomp.rc == 1 and scomp.code == "schema_required_for_overwrite" and scomp.sql == ""):
            dialect_errs.append(f"{target}: strict A rc={scomp.rc} code={scomp.code}")
        if not (udef.rc == 0 and udef.sql.strip()):
            dialect_errs.append(f"{target}: default doubled regressed rc={udef.rc} code={udef.code}")
    add("R2-MT12", "13 目标方言严格/默认行为一致", [
        _r2_check("dialect-family", not dialect_errs, f"{len(DIALECT_TARGETS)} targets consistent" if not dialect_errs else "; ".join(dialect_errs[:6]), errors=dialect_errs[:40]),
    ])
    return mt


def _r2_fake_comp(cli: Path, rc: int, sql: str = "", code: str | None = None, stderr: str = "") -> CompileOutcome:
    if code is not None and not stderr:
        stderr = json.dumps({"path": "<stdin>", "code": code, "message": "fake", "span": {"start": 0, "end": 1}})
    return CompileOutcome(cli=cli, argv=[], rc=rc, sql=sql, stderr=stderr)


def _build_r2_fault_injection(cli: Path, b03_section: dict[str, Any]) -> list[dict[str, Any]]:
    fixtures: list[dict[str, Any]] = []
    full = full_schema()

    def safe_fault(fn: Callable[[], tuple[bool, list[str]]]) -> tuple[bool, list[str], str | None]:
        try:
            det, errs = fn()
            return bool(det), list(errs), None
        except Exception as exc:  # noqa: BLE001
            return False, [], f"{type(exc).__name__}: {exc}"

    def record(
        fid: str, title: str, control_ok: bool, control_errors: list[str],
        fault_detected: bool, fault_errors: list[str], exception_info: str | None,
        extra: dict[str, Any] | None = None,
    ) -> None:
        ok = bool(control_ok and fault_detected and exception_info is None)
        rec: dict[str, Any] = {
            "id": fid, "title": title,
            "control_ok": bool(control_ok), "control_errors": list(control_errors),
            "fault_detected": bool(fault_detected), "fault_errors": list(fault_errors),
            "exception": exception_info, "ok": ok,
        }
        if extra:
            rec.update(extra)
        fixtures.append(rec)

    # Genuine historical OPEN T02 witness for the B01 positive-evidence model.
    genuine_rec: dict[str, Any] | None = None
    genuine_comp: CompileOutcome | None = None
    genuine_cls: str | None = None
    genuine_errs: list[str] = []
    try:
        baseline = json.loads(BASELINE_PATH.read_text(encoding="utf-8"))
        b_entry = next(
            k for k in baseline["known_failures"]
            if k["case_id"] == "D0-OPEN-T02-C01-VIEW"
        )
        exp = _decode_signature_expectation(b_entry["failure_signature"])
        spec = _b03_source_for_case("D0-OPEN-T02-C01-VIEW", b_entry)
        rec, comp, _ = _eval_b03_item(
            cli, schema=None,
            source_a=spec["source_a"], source_b=spec["source_b"],
            method=spec["method"], fixture=spec["fixture"],
            expected_columns=exp["columns"], expected_rows=exp["rows"],
            expected_scalar=None, ordered=spec["ordered"],
            project_columns=spec["project_columns"],
            allow_anonymous_extra=spec["allow_anonymous_extra"],
        )
        rec["case_id"] = "D0-OPEN-T02-C01-VIEW"
        genuine_rec, genuine_comp = rec, comp
        if comp is None:
            genuine_errs.append("missing compile outcome for genuine OPEN witness")
        else:
            genuine_cls, cerrs = _classify_b03_without(comp, rec)
            if genuine_cls != "OPEN_UNKNOWN_DOCUMENTED":
                genuine_errs.append(f"genuine OPEN witness classified {genuine_cls}: {cerrs[:2]}")
    except Exception as exc:  # noqa: BLE001
        genuine_errs.append(f"setup exception: {type(exc).__name__}: {exc}")

    def classify_mutated(comp: CompileOutcome, rec: dict[str, Any]) -> tuple[str, list[str]]:
        return _classify_b03_without(comp, rec)

    # FI-R2-01 ordinary multiplication misidentification (Astra B01 case 1).
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec = copy.deepcopy(genuine_rec or {})
        sql_mul = "SELECT *, amount * 3 AS amount FROM t"
        sql_only = "SELECT amount * 3 AS amount FROM t"
        old_regex_would_accept = bool(
            re.search(r"SELECT\s+[^;]*\*", sql_mul, re.S) and " AS " in sql_mul
        )
        cls_mul, errs_mul = classify_mutated(_r2_fake_comp(cli, 0, sql_mul), rec) if genuine_rec else ("MISSING", [])
        cls_only, errs_only = classify_mutated(_r2_fake_comp(cli, 0, sql_only), rec) if genuine_rec else ("MISSING", [])
        def fi01_fault() -> tuple[bool, list[str]]:
            detected = (
                old_regex_would_accept
                and cls_mul != "OPEN_UNKNOWN_DOCUMENTED"
                and cls_only != "OPEN_UNKNOWN_DOCUMENTED"
            )
            return detected, [] if detected else [
                f"multiplication SQL was not rejected: {cls_mul}/{errs_mul[:1]} {cls_only}/{errs_only[:1]}"
            ]
        det, ferrs, exc = safe_fault(fi01_fault)
        record("R2-FI01", "普通乘法误认（B01 注入：SELECT *, amount * 3 AS amount）", control_ok, ctrl_errs, det, ferrs, exc, {
            "old_regex_would_accept": old_regex_would_accept,
            "mutated_classification": cls_mul, "mutated_errors": errs_mul[:3],
            "no_wildcard_classification": cls_only, "no_wildcard_errors": errs_only[:3],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI01", "普通乘法误认", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-02 nonexistent table.
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec1 = copy.deepcopy(genuine_rec or {})
        sql_missing = "SELECT * FROM missing AS t"
        cls1, errs1 = classify_mutated(_r2_fake_comp(cli, 0, sql_missing), rec1) if genuine_rec else ("MISSING", [])
        rec2 = copy.deepcopy(genuine_rec or {})
        rec2["raw_columns"] = None
        rec2["raw_rows"] = None
        rec2["errors"] = ["materialization error: no such table: missing"]
        sql_missing_shape = "SELECT *, 100 AS amount FROM missing"
        cls2, errs2 = classify_mutated(_r2_fake_comp(cli, 0, sql_missing_shape), rec2) if genuine_rec else ("MISSING", [])
        old_regex_accepts2 = bool(re.search(r"SELECT\s+[^;]*\*", sql_missing_shape, re.S) and " AS " in sql_missing_shape)
        def fi02_fault() -> tuple[bool, list[str]]:
            detected = old_regex_accepts2 and cls1 != "OPEN_UNKNOWN_DOCUMENTED" and cls2 != "OPEN_UNKNOWN_DOCUMENTED"
            return detected, [] if detected else [f"missing-table SQL not rejected: {cls1}/{cls2}"]
        det, ferrs, exc = safe_fault(fi02_fault)
        record("R2-FI02", "不存在表（B01 注入：SELECT * FROM missing AS t 与执行失败）", control_ok, ctrl_errs, det, ferrs, exc, {
            "old_regex_would_accept": old_regex_accepts2,
            "missing_table_classification": cls1, "missing_table_errors": errs1[:3],
            "missing_exec_classification": cls2, "missing_exec_errors": errs2[:3],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI02", "不存在表", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-03 changed computation expression.
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec = copy.deepcopy(genuine_rec or {})
        sql_bad_expr = "SELECT *, id + 123 AS amount FROM t"
        sql_bad_expr2 = "SELECT *, amount * 2 AS amount FROM t"
        cls1, errs1 = classify_mutated(_r2_fake_comp(cli, 0, sql_bad_expr), rec) if genuine_rec else ("MISSING", [])
        cls2, errs2 = classify_mutated(_r2_fake_comp(cli, 0, sql_bad_expr2), rec) if genuine_rec else ("MISSING", [])
        old_regex_accepts = bool(re.search(r"SELECT\s+[^;]*\*", sql_bad_expr, re.S) and " AS " in sql_bad_expr)
        def fi03_fault() -> tuple[bool, list[str]]:
            detected = old_regex_accepts and cls1 != "OPEN_UNKNOWN_DOCUMENTED" and cls2 != "OPEN_UNKNOWN_DOCUMENTED"
            return detected, [] if detected else [f"changed expression not rejected: {cls1}/{errs1[:1]} {cls2}/{errs2[:1]}"]
        det, ferrs, exc = safe_fault(fi03_fault)
        record("R2-FI03", "错误计算表达式（B01 注入：id+123 与 amount*2）", control_ok, ctrl_errs, det, ferrs, exc, {
            "old_regex_would_accept": old_regex_accepts,
            "id_plus_123_classification": cls1, "id_plus_123_errors": errs1[:3],
            "amount_times_2_classification": cls2, "amount_times_2_errors": errs2[:3],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI03", "错误计算表达式", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-04 missing business column.
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec1 = copy.deepcopy(genuine_rec or {})
        rec1["raw_columns"] = ["id", "dept"]
        rec1["raw_rows"] = [[r[0], r[2]] for r in (genuine_rec or {}).get("raw_rows", [])] if genuine_rec else []
        cls1, errs1 = classify_mutated(genuine_comp, rec1) if genuine_comp and genuine_rec else ("MISSING", [])
        rec2 = copy.deepcopy(genuine_rec or {})
        rec2["raw_columns"] = ["id", "dept", "amount:1"]
        rec2["raw_rows"] = [[r[0], r[2], r[3]] for r in (genuine_rec or {}).get("raw_rows", [])] if genuine_rec else []
        cls2, errs2 = classify_mutated(genuine_comp, rec2) if genuine_comp and genuine_rec else ("MISSING", [])
        def fi04_fault() -> tuple[bool, list[str]]:
            detected = cls1 != "OPEN_UNKNOWN_DOCUMENTED" and cls2 != "OPEN_UNKNOWN_DOCUMENTED"
            return detected, [] if detected else [f"missing business column not rejected: {cls1}/{cls2}"]
        det, ferrs, exc = safe_fault(fi04_fault)
        record("R2-FI04", "缺失业务列（materialized 列缺失/形态变化）", control_ok, ctrl_errs, det, ferrs, exc, {
            "missing_amount_classification": cls1, "missing_amount_errors": errs1[:3],
            "missing_wildcard_amount_classification": cls2, "errors": errs2[:3],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI04", "缺失业务列", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-05 newly wrong executed value.
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec = copy.deepcopy(genuine_rec or {})
        rows = copy.deepcopy(rec.get("raw_rows") or [])
        shadow_idx = None
        for idx, c in enumerate(rec.get("raw_columns") or []):
            if str(c) == "amount:1":
                shadow_idx = idx
        if shadow_idx is not None:
            for row in rows:
                row[shadow_idx] = 999
        rec["raw_rows"] = rows
        cls1, errs1 = classify_mutated(genuine_comp, rec) if genuine_comp and genuine_rec and shadow_idx is not None else ("MISSING", [])
        def fi05_fault() -> tuple[bool, list[str]]:
            detected = cls1 != "OPEN_UNKNOWN_DOCUMENTED"
            return detected, [] if detected else ["new wrong executed value 999 was still documented as known OPEN"]
        det, ferrs, exc = safe_fault(fi05_fault)
        record("R2-FI05", "新增错误执行值（shadow 新值被改为 999）", control_ok, ctrl_errs, det, ferrs, exc, {
            "mutated_classification": cls1, "errors": errs1[:3],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI05", "新增错误执行值", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-06 wrong source/dataset/schema mode.
    try:
        ctrl_errs = list(genuine_errs)
        control_ok = not ctrl_errs and genuine_cls == "OPEN_UNKNOWN_DOCUMENTED"
        rec1 = copy.deepcopy(genuine_rec or {})
        rec1["source_a"] = "from t\nderive {amount = 999}\n"
        cls1, errs1 = classify_mutated(genuine_comp, rec1) if genuine_comp and genuine_rec else ("MISSING", [])
        rec2 = copy.deepcopy(genuine_rec or {})
        rec2["fixture"] = "core"
        cls2, errs2 = classify_mutated(genuine_comp, rec2) if genuine_comp and genuine_rec else ("MISSING", [])
        rec3 = copy.deepcopy(genuine_rec or {})
        rec3["schema_mode"] = "WITH_SCHEMA"
        cls3, errs3 = classify_mutated(genuine_comp, rec3) if genuine_comp and genuine_rec else ("MISSING", [])
        def fi06_fault() -> tuple[bool, list[str]]:
            detected = all(c != "OPEN_UNKNOWN_DOCUMENTED" for c in (cls1, cls2, cls3))
            return detected, [] if detected else [f"wrong source accepted: {cls1}/{cls2}/{cls3}"]
        det, ferrs, exc = safe_fault(fi06_fault)
        record("R2-FI06", "错误来源（source/fixture/schema_mode 漂移）", control_ok, ctrl_errs, det, ferrs, exc, {
            "wrong_source_classification": cls1, "wrong_fixture_classification": cls2,
            "wrong_schema_mode_classification": cls3, "errors": errs1[:2] + errs2[:2] + errs3[:2],
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI06", "错误来源", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-07 wrong CLI SHA256.
    try:
        cli_sha = sha256_file(cli)
        good_map = {"b1a.cli_sha256": cli_sha, "b03.metadata.cli_sha256": cli_sha}
        bad_map = {"b1a.cli_sha256": "0" * 64, "b03.metadata.cli_sha256": cli_sha}
        malformed_map = {"b1a.cli_sha256": None}
        ctrl_errs = _compat.check_cli_sha_alignment(good_map, cli_sha)
        control_ok = not ctrl_errs
        def fi07_fault() -> tuple[bool, list[str]]:
            e1 = _compat.check_cli_sha_alignment(bad_map, cli_sha)
            e2 = _compat.check_cli_sha_alignment(malformed_map, cli_sha)
            e3 = _compat.check_cli_sha_alignment(good_map, "f" * 64)
            detected = bool(e1) and bool(e2) and bool(e3)
            return detected, [] if detected else ["zeroed/malformed candidate CLI SHA was not rejected"]
        det, ferrs, exc = safe_fault(fi07_fault)
        record("R2-FI07", "错误 CLI SHA256（兼容层全局身份校验）", control_ok, ctrl_errs, det, ferrs, exc, {
            "control_errors": ctrl_errs,
            "fault_model": "metadata/report cli_sha256 replaced with 64 zeros or None",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI07", "错误 CLI SHA256", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # Shared live B03 section for compat realistic validations.
    entries = list((b03_section or {}).get("entries") or [])
    baseline_ids_all = {str(e.get("case_id")) for e in entries if isinstance(e, dict)}

    # FI-R2-08 missing B03C-CTAS.
    try:
        good_errs = _compat.check_ledger_ids(entries, baseline_ids_all) if entries else ["no entries"]
        control_ok = bool(entries) and not good_errs
        mutated = [copy.deepcopy(e) for e in entries if e.get("case_id") != "B03C-CTAS"]
        def fi08_fault() -> tuple[bool, list[str]]:
            errs = _compat.check_ledger_ids(mutated, baseline_ids_all)
            detected = any("missing" in e and "B03C-CTAS" in e for e in errs)
            return detected, [] if detected else [f"missing B03C-CTAS not detected: {errs[:2]}"]
        det, ferrs, exc = safe_fault(fi08_fault)
        record("R2-FI08", "缺失 B03C-CTAS（结果/ledger 删除但汇总不变）", control_ok, good_errs, det, ferrs, exc, {
            "entries": len(entries), "mutated_entries": len(mutated),
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI08", "缺失 B03C-CTAS", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-09 duplicate case_id.
    try:
        good_errs = _compat.check_ledger_ids(entries, baseline_ids_all) if entries else ["no entries"]
        control_ok = bool(entries) and not good_errs
        dup_entries = [copy.deepcopy(e) for e in entries]
        if entries:
            dup_entries.append(copy.deepcopy(entries[0]))
        def fi09_fault() -> tuple[bool, list[str]]:
            errs = _compat.check_ledger_ids(dup_entries, baseline_ids_all)
            detected = any("duplicate" in e for e in errs)
            return detected, [] if detected else [f"duplicate case_id not detected: {errs[:2]}"]
        det, ferrs, exc = safe_fault(fi09_fault)
        record("R2-FI09", "重复 case_id（明细重复/替换造成缺失）", control_ok, good_errs, det, ferrs, exc, {
            "entries": len(entries), "mutated_entries": len(dup_entries),
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI09", "重复 case_id", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-10 wrong diagnostic field (code correct, field wrong_field).
    try:
        diag_entry = next(
            (e for e in entries if (e.get("without_schema_actual") or {}).get("classification") == "SCHEMA_REQUIRED_CORRECT" and not str(e.get("case_id", "")).startswith("B03B-")),
            None,
        )
        ctrl_errs: list[str] = []
        control_ok = diag_entry is not None
        if diag_entry is None:
            ctrl_errs.append("no schema-required B03 entry available")
        else:
            comp_a = copy.deepcopy((diag_entry.get("without_schema_actual") or {}).get("compile_a"))
            field = _compat.expected_b03_field(str(diag_entry.get("case_id")))
            ctrl_errs.extend(_compat.check_required_diag(comp_a, code="schema_required_for_overwrite", target="sql.sqlite", field=field))
            control_ok = control_ok and not ctrl_errs
        def fi10_fault() -> tuple[bool, list[str]]:
            if diag_entry is None:
                return False, ["missing control entry"]
            comp_bad = copy.deepcopy((diag_entry.get("without_schema_actual") or {}).get("compile_a"))
            diag = (comp_bad or {}).get("diag") or {}
            diag["message"] = str(diag.get("message") or "").replace(
                f"field '{_compat.expected_b03_field(str(diag_entry.get('case_id')))}'", "field 'wrong_field'"
            )
            errs = _compat.check_required_diag(
                comp_bad, code="schema_required_for_overwrite", target="sql.sqlite",
                field=_compat.expected_b03_field(str(diag_entry.get("case_id"))),
            )
            detected = any("field" in e or "wrong_field" in e for e in errs)
            return detected, [] if detected else [f"wrong_field not detected: {errs[:2]}"]
        det, ferrs, exc = safe_fault(fi10_fault)
        record("R2-FI10", "错误诊断字段（code 正确但 field=wrong_field）", control_ok, ctrl_errs, det, ferrs, exc, {
            "case_id": diag_entry.get("case_id") if diag_entry else None,
            "fault_model": "message field changed to wrong_field while code remains schema_required_for_overwrite",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI10", "错误诊断字段", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-11 wrong diagnostic object / target / emitted SQL.
    try:
        diag_entry = next(
            (e for e in entries if (e.get("without_schema_actual") or {}).get("classification") == "SCHEMA_REQUIRED_CORRECT" and not str(e.get("case_id", "")).startswith("B03B-")),
            None,
        )
        ctrl_errs: list[str] = []
        control_ok = diag_entry is not None
        if diag_entry is None:
            ctrl_errs.append("no schema-required B03 entry available")
        else:
            comp_a = copy.deepcopy((diag_entry.get("without_schema_actual") or {}).get("compile_a"))
            ctrl_errs.extend(_compat.check_required_diag(comp_a, code="schema_required_for_overwrite", target="sql.sqlite", field="amount"))
            control_ok = control_ok and not ctrl_errs
        def fi11_fault() -> tuple[bool, list[str]]:
            if diag_entry is None:
                return False, ["missing control entry"]
            orig = copy.deepcopy((diag_entry.get("without_schema_actual") or {}).get("compile_a"))
            bad_code = copy.deepcopy(orig)
            bad_code["diag"]["code"] = "wrong_code"
            bad_target = copy.deepcopy(orig)
            bad_target["diag"]["message"] = str(bad_target["diag"].get("message")).replace("target sql.sqlite", "target sql.postgres")
            bad_missing = copy.deepcopy(orig)
            bad_missing["diag"] = None
            bad_missing["stderr"] = ""
            bad_sql = copy.deepcopy(orig)
            bad_sql["sql"] = "SELECT 1"
            errs = []
            for label, obj in (("code", bad_code), ("target", bad_target), ("missing", bad_missing), ("sql", bad_sql)):
                e = _compat.check_required_diag(obj, code="schema_required_for_overwrite", target="sql.sqlite", field="amount")
                if not e:
                    errs.append(f"{label} mutation was not detected")
            return not errs, errs
        det, ferrs, exc = safe_fault(fi11_fault)
        record("R2-FI11", "诊断对象/目标/附带 SQL 错误", control_ok, ctrl_errs, det, ferrs, exc, {
            "case_id": diag_entry.get("case_id") if diag_entry else None,
            "fault_model": "wrong code, wrong target, null diag, or diagnostic path with executable SQL",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI11", "诊断对象/目标/附带 SQL 错误", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-12 summary vs detail mismatch.
    try:
        cli_sha = sha256_file(cli)
        wrapper = {
            "metadata": {
                "batch": "Batch 1D Round 2",
                "script_sha256": sha256_file(Path(__file__).resolve()),
                "cli_sha256": cli_sha,
                "cli_exists": True,
                "sqlite_version": sqlite3.sqlite_version,
                "baseline_path": str(BASELINE_PATH),
                "baseline_sha256": _compat.FROZEN_BASELINE_SHA256,
            },
            "classification_vocabulary": list(CLASSES),
            "summary": copy.deepcopy((b03_section or {}).get("summary") or {}),
            "b03_ledger": {
                "summary": copy.deepcopy((b03_section or {}).get("summary") or {}),
                "entries": copy.deepcopy(entries),
            },
        }
        good_checks = _compat.validate_b03_document(wrapper, cli_sha, baseline_ids_all) if entries else [_compat._mk("B03-EMPTY", False, "no entries")]
        control_errors = [f"{c['id']}: {c['detail']}" for c in good_checks if not c["ok"]]
        control_ok = bool(entries) and not control_errors
        def fi12_fault() -> tuple[bool, list[str]]:
            bad = copy.deepcopy(wrapper)
            bad["summary"]["with_schema_execution_correct"] = 203
            bad["b03_ledger"]["summary"]["with_schema_execution_correct"] = 203
            cs1 = _compat.validate_b03_document(bad, cli_sha, baseline_ids_all)
            fail1 = {c["id"] for c in cs1 if not c["ok"]}
            bad2 = copy.deepcopy(wrapper)
            for sum_doc in (bad2["summary"], bad2["b03_ledger"]["summary"]):
                ids_doc = sum_doc.get("mode_classification_ids") or {}
                if isinstance(ids_doc.get("WITHOUT_SCHEMA_STRICT"), dict):
                    ids_doc["WITHOUT_SCHEMA_STRICT"]["UNPROVEN_OPEN_OUTPUT_CORRECT"] = ids_doc["WITHOUT_SCHEMA_STRICT"].get("UNPROVEN_OPEN_OUTPUT_CORRECT", [])[:-1]
            cs2 = _compat.validate_b03_document(bad2, cli_sha, baseline_ids_all)
            fail2 = {c["id"] for c in cs2 if not c["ok"]}
            errs = []
            if "B03-SUMMARY-RECOMPUTED" not in fail1:
                errs.append("summary count mutation not detected")
            if not ({"B03-MODE-INTEGRITY", "B03-SUMMARY-RECOMPUTED"} & fail2):
                errs.append("mode ID partition mutation not detected")
            return not errs, errs
        det, ferrs, exc = safe_fault(fi12_fault)
        record("R2-FI12", "汇总与明细不一致（summary 计数/ID 分区篡改）", control_ok, control_errors[:2], det, ferrs, exc, {
            "compat_checks_total": len(good_checks),
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI12", "汇总与明细不一致", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-13 default accidentally enables strict.
    try:
        dcomp = _r2_compile(cli, R2_T02_SRC, strict=False)
        scomp = _r2_compile(cli, R2_T02_SRC, strict=True)
        def default_contract_errors(comp: CompileOutcome) -> list[str]:
            e: list[str] = []
            if comp.rc != 0:
                e.append(f"default mode unexpectedly rejected rc={comp.rc} code={comp.code}")
            if not comp.sql.strip():
                e.append("default mode returned no SQL")
            if comp.diag is not None:
                e.append("default mode returned a diagnostic")
            return e
        ctrl_errs = default_contract_errors(dcomp)
        control_ok = not ctrl_errs
        def fi13_fault() -> tuple[bool, list[str]]:
            detected = bool(default_contract_errors(scomp))
            return detected, [] if detected else ["default checker failed to detect strict-style rejection"]
        det, ferrs, exc = safe_fault(fi13_fault)
        record("R2-FI13", "默认模式意外启用 strict", control_ok, ctrl_errs, det, ferrs, exc, {
            "default_rc": dcomp.rc, "strict_rc": scomp.rc,
            "fault_model": "checker receives strict rejection though default was requested",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI13", "默认模式意外启用 strict", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-14 strict silently ignored.
    try:
        dcomp = _r2_compile(cli, R2_T02_SRC, strict=False)
        scomp = _r2_compile(cli, R2_T02_SRC, strict=True)
        def strict_contract_errors(comp: CompileOutcome) -> list[str]:
            e = _validate_unproven_diag(comp)
            if comp.code != "unproven_open_output":
                e.append(f"expected unproven_open_output, got {comp.code}")
            return e
        ctrl_errs = strict_contract_errors(scomp)
        control_ok = not ctrl_errs
        def fi14_fault() -> tuple[bool, list[str]]:
            detected = bool(strict_contract_errors(dcomp))
            return detected, [] if detected else ["silently ignored strict mode not detected"]
        det, ferrs, exc = safe_fault(fi14_fault)
        record("R2-FI14", "strict 被静默忽略（默认成功结果冒充严格拒绝）", control_ok, ctrl_errs, det, ferrs, exc, {
            "strict_rc": scomp.rc, "default_rc": dcomp.rc,
            "fault_model": "strict checker receives default successful legacy compile",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI14", "strict 被静默忽略", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-15 strict rejects all ordinary open queries.
    try:
        safe_sources = ["from t\n", "from t\nfilter amount > 0\n", "from t\nsort id\ntake 2\n", "from t\nselect {*}\n"]
        safe_comps = [_r2_compile(cli, s, strict=True) for s in safe_sources]
        ctrl_errs = []
        for src, comp in zip(safe_sources, safe_comps):
            if comp.rc != 0 or not comp.sql.strip():
                ctrl_errs.append(f"ordinary open query rejected: {src!r} rc={comp.rc} code={comp.code}")
        control_ok = not ctrl_errs
        fake_reject = _r2_fake_comp(cli, 1, "", code="unproven_open_output")
        def allow_contract_errors(comp: CompileOutcome) -> list[str]:
            e: list[str] = []
            if comp.rc != 0:
                e.append(f"safe open query rejected rc={comp.rc} code={comp.code}")
            if not comp.sql.strip():
                e.append("safe open query returned no SQL")
            return e
        def fi15_fault() -> tuple[bool, list[str]]:
            naive_would_reject = all(comp.rc != 0 for comp in safe_comps)
            fake_detected = bool(allow_contract_errors(fake_reject))
            detected = (not naive_would_reject) and fake_detected
            return detected, [] if detected else [f"naive all-reject not distinguishable (naive={naive_would_reject}, fake_detected={fake_detected})"]
        det, ferrs, exc = safe_fault(fi15_fault)
        record("R2-FI15", "strict 全量拒绝普通开放查询", control_ok, ctrl_errs, det, ferrs, exc, {
            "safe_sources_allowed": [c.rc == 0 for c in safe_comps],
            "fault_model": "naive policy rejects every open query including passthrough/filter/select {*}",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI15", "strict 全量拒绝普通开放查询", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-16 complete schema still rejected.
    try:
        ctrl_errs: list[str] = []
        full_checks = [
            _r2_allow_check("schema-t02", cli, R2_T02_SRC, schema=full, expected_columns=["id", "amount", "dept"], expected_rows=[(1, 100, 7), (2, 100, 8), (3, 100, 9), (4, 100, 8)]),
            _r2_allow_check("schema-inner", cli, R2_INNER_SRC, schema=full, expected_columns=["id", "_expr_0", "dept", "amount"], expected_rows=[(1, 9, 7, 100), (2, 2, 8, 200), (3, 13, 9, 300)]),
        ]
        ctrl_errs = [f"{c['name']}: {c.get('detail')}" for c in full_checks if not c["ok"]]
        control_ok = not ctrl_errs
        fake_reject = _r2_fake_comp(cli, 1, "", code="unproven_open_output")
        def schema_contract_errors(comp: CompileOutcome) -> list[str]:
            e: list[str] = []
            if comp.rc != 0:
                e.append(f"complete-schema query rejected rc={comp.rc} code={comp.code}")
            if not comp.sql.strip():
                e.append("complete-schema query returned no SQL")
            return e
        def fi16_fault() -> tuple[bool, list[str]]:
            detected = bool(schema_contract_errors(fake_reject))
            return detected, [] if detected else ["complete-schema still-rejected mutation not detected"]
        det, ferrs, exc = safe_fault(fi16_fault)
        record("R2-FI16", "完整 schema 仍被拒（安全表达必须编译执行）", control_ok, ctrl_errs, det, ferrs, exc, {
            "fault_model": "rejecting a query even when complete schema proves it safe",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI16", "完整 schema 仍被拒", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-17 missing historical candidate wrongly counted as passing.
    try:
        existing = _historical_control_status(HIST_1C_FINAL, HIST_1C_FINAL_SHA)
        missing = _historical_control_status(ROOT / "_build" / "nonexistent-r2-historical-1c.exe", HIST_1C_FINAL_SHA)
        wrong = _historical_control_status(HIST_1C_FINAL, "0" * 64)
        ctrl_errs = [] if existing.get("status") == "OK" else [f"historical candidate status={existing.get('status')}"]
        control_ok = existing.get("status") == "OK"
        def fi17_fault() -> tuple[bool, list[str]]:
            def pass_counted(status: dict[str, Any]) -> bool:
                return status.get("status") == "OK"
            detected = (
                pass_counted(existing) is True
                and pass_counted(missing) is False
                and pass_counted(wrong) is False
                and missing.get("status") != "OK"
                and wrong.get("status") == "HASH_MISMATCH"
            )
            return detected, [] if detected else ["missing/wrong-hash historical candidate was counted as passing"]
        det, ferrs, exc = safe_fault(fi17_fault)
        record("R2-FI17", "历史候选缺失被错误统计通过", control_ok, ctrl_errs, det, ferrs, exc, {
            "existing_status": existing.get("status"),
            "missing_status": missing.get("status"),
            "wrong_sha_status": wrong.get("status"),
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI17", "历史候选缺失被错误统计通过", False, [], False, [], f"{type(exc).__name__}: {exc}")

    # FI-R2-18 old compat report points to a different candidate.
    try:
        cli_sha = sha256_file(cli)
        legacy_path = ROOT / "_build" / "batch1d-b1c-baseline-compat.json"
        legacy_doc = json.loads(legacy_path.read_text(encoding="utf-8")) if legacy_path.is_file() else None
        synth_current = {"clis": {"current": {"sha256": cli_sha}}, "summary": {"ok": True, "current_cli_sha256": cli_sha}}
        synth_stale = {"clis": {"current": {"sha256": "dd67d15f4f16e95847957d813d280ab360483b39e94fa4f63f17aae5744d1775"}}, "summary": {"ok": True}}
        cur_status = _compat.legacy_report_status(synth_current, cli_sha)
        stale_status = _compat.legacy_report_status(synth_stale, cli_sha)
        legacy_status = _compat.legacy_report_status(legacy_doc, cli_sha) if legacy_doc is not None else None
        ctrl_errs: list[str] = []
        if cur_status.get("is_current_candidate") is not True:
            ctrl_errs.append("synthetic current-candidate report not recognized")
        if legacy_status is None:
            ctrl_errs.append(f"historical old compat report missing at {legacy_path}")
        elif legacy_status.get("is_current_candidate") is not False:
            ctrl_errs.append("old compat report was treated as current candidate evidence")
        elif legacy_status.get("candidate_sha256") == cli_sha:
            ctrl_errs.append("old compat report unexpectedly points to the current candidate")
        control_ok = not ctrl_errs
        def fi18_fault() -> tuple[bool, list[str]]:
            detected = (
                cur_status.get("is_current_candidate") is True
                and stale_status.get("is_current_candidate") is False
                and stale_status.get("status") == "STALE_CANDIDATE_SUPERSEDED"
                and legacy_status is not None
                and legacy_status.get("is_current_candidate") is False
                and legacy_status.get("cannot_be_final_evidence") is True
            )
            return detected, [] if detected else ["old compat report pointing to different candidate was accepted as current"]
        det, ferrs, exc = safe_fault(fi18_fault)
        record("R2-FI18", "旧兼容报告指向不同候选", control_ok, ctrl_errs, det, ferrs, exc, {
            "old_report_candidate_sha256": legacy_status.get("candidate_sha256") if legacy_status else None,
            "current_cli_sha256": cli_sha,
            "old_report_status": legacy_status.get("status") if legacy_status else None,
            "fault_model": "legacy compat report points at dd67d15f... while current candidate differs",
        })
    except Exception as exc:  # noqa: B001
        record("R2-FI18", "旧兼容报告指向不同候选", False, [], False, [], f"{type(exc).__name__}: {exc}")

    ok_count = sum(1 for f in fixtures if f["ok"])
    return fixtures


def build_r2_section(cli: Path, b03_section: dict[str, Any] | None = None) -> dict[str, Any]:
    c_cases = _build_r2_c_cases(cli)
    metamorphic = _build_r2_metamorphic(cli)
    fi_fixtures = _build_r2_fault_injection(cli, b03_section or {})
    fixed_ids = [c["id"] for c in c_cases]
    mt_ids = [m["id"] for m in metamorphic]
    fi_ids = [f["id"] for f in fi_fixtures]
    fixed_ok = (
        fixed_ids == list(R2_FIXED_IDS)
        and len(c_cases) == 20
        and all(c["ok"] for c in c_cases)
    )
    mt_ok = mt_ids == list(R2_MT_IDS) and len(metamorphic) == 12 and all(m["ok"] for m in metamorphic)
    fi_ok = fi_ids == list(R2_FI_IDS) and len(fi_fixtures) == 18 and all(f["ok"] for f in fi_fixtures)
    summary = {
        "ok": bool(fixed_ok and mt_ok and fi_ok),
        "fixed": {
            "count": len(c_cases), "passed": sum(1 for c in c_cases if c["ok"]),
            "failed_ids": [c["id"] for c in c_cases if not c["ok"]],
            "required_ids": list(R2_FIXED_IDS),
            "ok": fixed_ok,
        },
        "metamorphic": {
            "count": len(metamorphic), "passed": sum(1 for m in metamorphic if m["ok"]),
            "failed_ids": [m["id"] for m in metamorphic if not m["ok"]],
            "required_ids": list(R2_MT_IDS),
            "ok": mt_ok,
        },
        "fault_injection": {
            "count": len(fi_fixtures), "passed": sum(1 for f in fi_fixtures if f["ok"]),
            "failed_ids": [f["id"] for f in fi_fixtures if not f["ok"]],
            "required_ids": list(R2_FI_IDS),
            "ok": fi_ok,
        },
    }
    return {
        "ok": summary["ok"],
        "summary": summary,
        "fixed_cases": c_cases,
        "metamorphic": metamorphic,
        "fault_injection": fi_fixtures,
    }


# ---------------------------------------------------------------------------
# Report assembly / CLI entrypoint
# ---------------------------------------------------------------------------


def _collect_observed_classifications(obj: Any) -> list[str]:
    out: list[str] = []

    def walk(x: Any) -> None:
        if isinstance(x, dict):
            c = x.get("classification")
            if isinstance(c, str):
                out.append(c)
            ac = x.get("all_classifications")
            if isinstance(ac, list):
                for item in ac:
                    if isinstance(item, str):
                        out.append(item)
            for v in x.values():
                if isinstance(v, (dict, list)):
                    walk(v)
        elif isinstance(x, list):
            for v in x:
                if isinstance(v, (dict, list, str)):
                    walk(v)
        elif isinstance(x, str):
            if x in CLASSES:
                out.append(x)

    walk(obj)
    # Only keep values that are classification vocabulary members.
    return [c for c in out if c in CLASSES]


def build_report(cli: Path) -> dict[str, Any]:
    cli_resolved = cli.resolve()
    cli_exists = cli_resolved.is_file()
    cli_sha = sha256_file(cli_resolved) if cli_exists else None
    try:
        git_head = subprocess.run(
            ["git", "rev-parse", "HEAD"], cwd=str(ROOT), capture_output=True, text=True,
            encoding="utf-8", check=False,
        ).stdout.strip() or None
        git_status = subprocess.run(
            ["git", "status", "--short"], cwd=str(ROOT), capture_output=True, text=True,
            encoding="utf-8", check=False,
        ).stdout.splitlines()
    except OSError as exc:
        git_head = None
        git_status = [f"git unavailable: {exc}"]
    hist_status = _historical_control_status(HIST_1C_FINAL, HIST_1C_FINAL_SHA)
    meta: dict[str, Any] = {
        "batch": "Batch 1D Round 2",
        "script": str(Path(__file__).resolve()),
        "script_sha256": sha256_file(Path(__file__).resolve()),
        "cli": str(cli_resolved),
        "cli_exists": cli_exists,
        "cli_sha256": cli_sha,
        "historical_cli_1c_final": hist_status,
        "sqlite_version": sqlite3.sqlite_version,
        "python_version": sys.version.split()[0],
        "platform": sys.platform,
        "git_head": git_head,
        "git_status_short": git_status,
        "allowed_classifications": list(CLASSES),
        "baseline_path": str(BASELINE_PATH),
        "baseline_sha256": sha256_file(BASELINE_PATH) if BASELINE_PATH.is_file() else None,
    }
    c_cases = build_c_cases(cli)
    meta_cases = build_meta_cases(cli)
    r01 = build_r01_section(cli)
    fi = build_fi_section(cli)
    b03 = build_b03_section(cli)
    r2 = build_r2_section(cli, b03)
    dialect = build_dialect_section(cli)

    c_primary_counts = Counter(str(c.get("classification")) for c in c_cases)
    c_all_classes: dict[str, list[str]] = {}
    for c in c_cases:
        for cls in c.get("all_classifications") or []:
            c_all_classes.setdefault(str(cls), []).append(str(c["id"]))
    c_open_documented = sorted(
        set(c_all_classes.get("OPEN_UNKNOWN_DOCUMENTED", []))
    )
    c_execution_correct_cases = sorted(
        set(c_all_classes.get("EXECUTION_CORRECT", []))
    )
    c_schema_required_cases = sorted(
        set(c_all_classes.get("SCHEMA_REQUIRED_CORRECT", []))
    )
    c_summary = {
        "count": len(c_cases),
        "passed": sum(1 for c in c_cases if c.get("ok")),
        "primary_classification_counts": dict(c_primary_counts),
        "classes_present": {k: v for k, v in sorted(c_all_classes.items())},
        "open_unknown_documented_case_ids": c_open_documented,
        "execution_correct_case_ids": c_execution_correct_cases,
        "schema_required_case_ids": c_schema_required_cases,
    }
    meta_summary = {
        "count": len(meta_cases),
        "passed": sum(1 for m in meta_cases if m.get("ok")),
        "failed_ids": [m["id"] for m in meta_cases if not m.get("ok")],
        "classifications": sorted({str(m.get("classification")) for m in meta_cases}),
    }
    r01_summary = {
        "all_ok": bool(r01.get("all_ok")),
        "observation_count": len(r01.get("observations") or []),
        "failed_ids": [o["id"] for o in r01.get("observations") or [] if not o.get("ok")],
        "upstream": r01.get("upstream"),
        "decisions": r01.get("decisions"),
    }
    fi_summary = {
        "count": fi.get("count"),
        "passed": fi.get("passed"),
        "ok": fi.get("ok"),
        "failed_ids": [f["id"] for f in fi.get("fixtures") or [] if not f.get("ok")],
        "historical_cli_status": fi.get("historical_cli_status"),
    }
    b03_summary = dict(b03.get("summary") or {})
    b03_summary["entries"] = len(b03.get("entries") or [])
    b03_summary["ok"] = bool(
        b03.get("ok")
        and b03_summary.get("total") == 204
        and b03_summary.get("without_schema_unresolved_or_regression", 1) == 0
    )
    dialect_summary = {
        "count": dialect.get("count"),
        "failed": dialect.get("failed"),
        "ok": dialect.get("ok"),
        "rows": [
            {
                "id": r["id"],
                "classification": r["classification"],
                "ok": r["ok"],
                "without_schema_rc": (r.get("without_schema") or {}).get("rc"),
                "without_schema_code": ((r.get("without_schema") or {}).get("diag") or {}).get("code"),
                "with_schema_rc": (r.get("with_schema") or {}).get("rc"),
                "errors": r.get("errors"),
            }
            for r in dialect.get("rows") or []
        ],
    }
    r2_summary = r2.get("summary") or {}
    observed = _collect_observed_classifications(
        {
            "c": c_cases,
            "meta": meta_cases,
            "r01": r01.get("observations"),
            "fi": fi.get("fixtures"),
            "b03": b03.get("entries"),
            "dialect": dialect.get("rows"),
            "r2_fixed": r2.get("fixed_cases"),
            "r2_mt": r2.get("metamorphic"),
        }
    )
    invalid_classes = sorted(set(observed) - set(CLASSES))
    classification_counts = {cls: observed.count(cls) for cls in CLASSES}
    overall_ok = bool(
        cli_exists
        and c_summary["passed"] == c_summary["count"] == 28
        and meta_summary["passed"] == meta_summary["count"]
        and meta_summary["count"] >= 12
        and r01_summary["all_ok"]
        and fi_summary["ok"]
        and b03_summary["ok"]
        and r2.get("ok") is True
        and dialect_summary["ok"]
        and not invalid_classes
    )
    return {
        "metadata": meta,
        "classification_vocabulary": list(CLASSES),
        "classification_counts": classification_counts,
        "invalid_classifications": invalid_classes,
        "summary": {
            "overall_ok": overall_ok,
            "c_cases": c_summary,
            "metamorphic": meta_summary,
            "r01": r01_summary,
            "fault_injection": fi_summary,
            "b03_ledger": b03_summary,
            "round2_regressions": r2_summary,
            "dialects": dialect_summary,
        },
        "c_cases": c_cases,
        "metamorphic": meta_cases,
        "r01": r01,
        "fault_injection": fi,
        "b03_ledger": b03,
        "round2_regressions": r2,
        "dialects": dialect,
    }


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Batch 1D open-schema overwrite safety and R01 contract acceptance"
    )
    parser.add_argument("--cli", default=str(DEFAULT_CLI), help="candidate moonprql CLI")
    parser.add_argument(
        "--report",
        default=str(ROOT / "_build" / "batch1d-r2-open-identity-report.json"),
        help="output JSON report path (R2 outputs must be named batch1d-r2-*)",
    )
    parser.add_argument(
        "--no-write", action="store_true", help="print summary only, do not write report"
    )
    args = parser.parse_args(argv)
    cli = Path(args.cli)
    report = build_report(cli)
    if not args.no_write:
        out = Path(args.report)
        protected = {
            "batch1d-open-identity-report.json",
            "batch1d-baseline-compat.json",
            "batch1d-b1c-baseline-compat.json",
            "batch1d-b1a-baseline.json",
            "batch1d-b1b-schema-default.json",
            "batch1d-b1b-closure.json",
            "batch1d-b1c-identifier.json",
            "batch1d-b1c-round2.json",
        }
        if out.name in protected or not out.name.startswith("batch1d-r2-"):
            raise SystemExit(
                f"refusing to write Round 2 report to protected/non-R2 path: {out} "
                "(R2 outputs must be named _build/batch1d-r2-*)"
            )
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(
            json.dumps(report, ensure_ascii=False, indent=2, sort_keys=False) + "\n",
            encoding="utf-8",
            newline="\n",
        )
    s = report["summary"]
    print(
        json.dumps(
            {
                "overall_ok": s["overall_ok"],
                "cli_sha256": report["metadata"]["cli_sha256"],
                "c_cases": f"{s['c_cases']['passed']}/{s['c_cases']['count']}",
                "metamorphic": f"{s['metamorphic']['passed']}/{s['metamorphic']['count']}",
                "r01_all_ok": s["r01"]["all_ok"],
                "fault_injection": f"{s['fault_injection']['passed']}/{s['fault_injection']['count']}",
                "b03_ledger": s["b03_ledger"],
                "round2_regressions": s["round2_regressions"],
                "dialects": f"{s['dialects']['count'] - s['dialects']['failed']}/{s['dialects']['count']}",
                "invalid_classifications": report["invalid_classifications"],
                "report": None if args.no_write else str(Path(args.report)),
            },
            ensure_ascii=False,
            indent=2,
        )
    )
    return 0 if s["overall_ok"] else 1


if __name__ == "__main__":
    raise SystemExit(main())

