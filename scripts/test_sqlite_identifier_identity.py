#!/usr/bin/env python3
"""Batch 1C permanent acceptance for SQLite identifier case collisions (B04).

This harness is independent of the frozen Batch 1A verifier
(``scripts/test_sqlite_column_identity.py``) and the frozen baseline
(``testdata/semantic-contracts/batch1a-known-failures.json``).  It never edits
those files.  Instead it:

* runs fixed regression cases C01-C25 (real CLI, real SQLite execution,
  structured rejection diagnostics when SQLite cannot expose two case-variant
  public output names);
* runs metamorphic cases MT01-MT12 with an independent Python reference model
  for the dataset (no candidate SQL is used as the oracle);
* self-tests the verifier via fault injection FI01-FI12 using in-memory
  observations / controlled references only (never touching production code);
* re-classifies every B04 case ID from the frozen Batch 1A baseline against the
  historical Batch 1B CLI (hash-verified) and the current Batch 1C CLI, with
  explicit ``HISTORICAL_BASELINE / CURRENT_CORRECTNESS / EXPECTED_REPAIR /
  REGRESSION / HARNESS_ERROR / UNRESOLVED`` categories.

Exit code is 0 only when every current check passes and the historical baseline
comparison is available (or, when ``--allow-missing-history`` is passed, still
current-correct).  Missing / hash-mismatched historical CLI is always reported
as ``UNAVAILABLE`` / ``HASH_MISMATCH``.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import time
import traceback
from collections import Counter
from pathlib import Path
from typing import Any, Callable, Iterable

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CURRENT_CLI = ROOT / "_build" / "cli-batch1c-r2" / "moonprql.exe"
DEFAULT_ROUND1_CLI = ROOT / "_build" / "cli-batch1c" / "moonprql.exe"
ROUND1_CLI_EXPECTED_SHA256 = (
    "7be80b9cdb2584a9f44c58bd7e770bb887b0ef610722cb373e94d4ef264e2236"
)
DEFAULT_HISTORICAL_CLI = ROOT / "_build" / "cli-batch1b-final" / "moonprql.exe"
HISTORICAL_CLI_EXPECTED_SHA256 = (
    "e401e6fcf5cc923c1e6162e51f7f357a74046041300f453c933fe37b2711f064"
)
FROZEN_BASELINE = (
    ROOT / "testdata" / "semantic-contracts" / "batch1a-known-failures.json"
)
FROZEN_VERIFIER = ROOT / "scripts" / "test_sqlite_column_identity.py"
SNAPSHOT_START = ROOT / "_build" / "batch1c-snapshot-start.json"


# ---------------------------------------------------------------------------
# Fixtures (small fixed B04 dataset + richer MT/FI dataset)
# ---------------------------------------------------------------------------

FIXED_SCHEMA: dict[str, Any] = {
    "tables": [
        {"path": ["t"], "columns": ["id", "amount", "dept"]},
        {"path": ["u"], "columns": ["k", "Amount"]},
    ]
}

FIXED_ROWS_T = [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")]
FIXED_ROWS_U = [(1, 100), (2, 200), (3, 300)]

FIXED_SETUP = (
    "CREATE TABLE t(id INTEGER, amount INTEGER, dept TEXT);"
    "INSERT INTO t VALUES (1, 9, 'A'), (2, 2, 'A'), (3, 13, 'B'), (4, 6, 'B');"
    "CREATE TABLE u(k INTEGER, Amount INTEGER);"
    "INSERT INTO u VALUES (1, 100), (2, 200), (3, 300);"
)

MT_ROWS_M = [
    (1, 9, "A", "g1"),
    (2, 2, "A", "g1"),
    (3, 13, "B", "g2"),
    (4, 6, "B", "g2"),
    (5, None, "A", "g2"),
    (6, -4, "C", "g1"),
    (7, 0, "C", "g1"),
    (8, 9, "B", "g2"),
]
MT_ROWS_V = [(1, 100), (2, 200), (3, 300), (5, 500), (7, 700), (9, 900)]

MT_SCHEMA: dict[str, Any] = {
    "tables": [
        {"path": ["m"], "columns": ["id", "amount", "dept", "grp"]},
        {"path": ["v"], "columns": ["k", "Amount"]},
    ]
}
MT_ALT_SCHEMA: dict[str, Any] = {
    "tables": [
        {"path": ["m"], "columns": ["grp", "amount", "id", "dept"]},
        {"path": ["v"], "columns": ["k", "Amount"]},
    ]
}


def sql_literal(value: Any) -> str:
    if value is None:
        return "NULL"
    if isinstance(value, int):
        return str(value)
    return "'" + str(value).replace("'", "''") + "'"


def make_setup(schema: dict[str, Any], row_map: dict[str, list[tuple[Any, ...]]]) -> str:
    parts = []
    for table in schema["tables"]:
        name = table["path"][-1]
        cols = table["columns"]
        parts.append(
            f"CREATE TABLE {name}("
            + ", ".join(f"{c} {'INTEGER' if any(isinstance(r[cols.index(c)], int) or r[cols.index(c)] is None for r in row_map.get(name, [])) else 'TEXT'}" for c in cols)
            + ");"
        )
    return ""


MT_SETUP = (
    "CREATE TABLE m(id INTEGER, amount INTEGER, dept TEXT, grp TEXT);"
    "INSERT INTO m VALUES "
    + ", ".join(
        "(" + ", ".join(sql_literal(v) for v in row) + ")" for row in MT_ROWS_M
    )
    + ";"
    "CREATE TABLE v(k INTEGER, Amount INTEGER);"
    "INSERT INTO v VALUES "
    + ", ".join(
        "(" + ", ".join(sql_literal(v) for v in row) + ")" for row in MT_ROWS_V
    )
    + ";"
)

# Physical table column order swapped (same logical data by column name).
MT_ALT_SETUP = (
    "CREATE TABLE m(grp TEXT, amount INTEGER, id INTEGER, dept TEXT);"
    "INSERT INTO m VALUES "
    + ", ".join(
        "(" + ", ".join(sql_literal(v) for v in (row[3], row[1], row[0], row[2])) + ")"
        for row in MT_ROWS_M
    )
    + ";"
    "CREATE TABLE v(k INTEGER, Amount INTEGER);"
    "INSERT INTO v VALUES "
    + ", ".join(
        "(" + ", ".join(sql_literal(v) for v in row) + ")" for row in MT_ROWS_V
    )
    + ";"
)

FIXED_SCHEMA_JSON = json.dumps(FIXED_SCHEMA, separators=(",", ":"))
MT_SCHEMA_JSON = json.dumps(MT_SCHEMA, separators=(",", ":"))
MT_ALT_SCHEMA_JSON = json.dumps(MT_ALT_SCHEMA, separators=(",", ":"))


# ---------------------------------------------------------------------------
# Hashing / process / CLI utilities
# ---------------------------------------------------------------------------


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_text(text: str) -> str:
    return sha256_bytes(text.encode("utf-8"))


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def utc_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def sqlite_version() -> str:
    return sqlite3.sqlite_version


def run_process(
    cmd: list[str], input_text: str | None = None, timeout: int = 60
) -> dict[str, Any]:
    try:
        proc = subprocess.run(
            cmd,
            input=None if input_text is None else input_text.encode("utf-8"),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=timeout,
        )
        return {
            "cmd": cmd,
            "rc": proc.returncode,
            "stdout": proc.stdout.decode("utf-8", "replace"),
            "stderr": proc.stderr.decode("utf-8", "replace"),
            "timeout": False,
        }
    except subprocess.TimeoutExpired as exc:
        return {
            "cmd": cmd,
            "rc": -124,
            "stdout": (exc.stdout or b"").decode("utf-8", "replace")
            if isinstance(exc.stdout, bytes)
            else (exc.stdout or ""),
            "stderr": "TIMEOUT",
            "timeout": True,
        }


def parse_last_json(text: str) -> Any:
    stripped = text.strip()
    if not stripped:
        return None
    try:
        return json.loads(stripped)
    except Exception:
        pass
    for line in reversed(stripped.splitlines()):
        line = line.strip()
        if not line:
            continue
        try:
            return json.loads(line)
        except Exception:
            continue
    return None


def compile_source(
    cli: Path,
    source: str,
    schema: dict[str, Any] | None = None,
    strict: bool = False,
    dialect: str = "sql.sqlite",
    timeout: int = 60,
) -> dict[str, Any]:
    cmd = [
        str(cli),
        "compile",
        "-t",
        dialect,
        "--no-signature",
        "--error-format",
        "json",
    ]
    if strict:
        cmd.append("--strict-duplicate-aliases")
    if schema is not None:
        cmd += ["--schema-json", json.dumps(schema, separators=(",", ":"))]
    proc = run_process(cmd, source, timeout=timeout)
    diag = None
    if proc["rc"] != 0:
        parsed = parse_last_json(proc["stderr"])
        if isinstance(parsed, dict):
            diag = parsed
    return {
        "cmd": cmd,
        "rc": proc["rc"],
        "sql": proc["stdout"].strip() if proc["rc"] == 0 else "",
        "stdout": proc["stdout"],
        "stderr": proc["stderr"],
        "diag": diag,
        "timeout": proc["timeout"],
    }


def run_resolve(
    cli: Path,
    source: str,
    schema: dict[str, Any] | None = None,
    timeout: int = 60,
) -> dict[str, Any]:
    cmd = [str(cli), "resolve", "--json"]
    if schema is not None:
        cmd += ["--schema-json", json.dumps(schema, separators=(",", ":"))]
    proc = run_process(cmd, source, timeout=timeout)
    data = None
    if proc["rc"] == 0:
        parsed = parse_last_json(proc["stdout"])
        if isinstance(parsed, dict):
            data = parsed
    return {
        "cmd": cmd,
        "rc": proc["rc"],
        "data": data,
        "stdout": proc["stdout"],
        "stderr": proc["stderr"],
        "timeout": proc["timeout"],
    }


def run_lineage(
    cli: Path,
    source: str,
    schema: dict[str, Any] | None = None,
    detailed: bool = False,
    timeout: int = 60,
) -> dict[str, Any]:
    cmd = [str(cli), "lineage", "--json"]
    if detailed:
        cmd.append("--detailed")
    if schema is not None:
        cmd += ["--schema-json", json.dumps(schema, separators=(",", ":"))]
    proc = run_process(cmd, source, timeout=timeout)
    data = None
    if proc["rc"] == 0:
        parsed = parse_last_json(proc["stdout"])
        if isinstance(parsed, dict):
            data = parsed
    return {
        "cmd": cmd,
        "rc": proc["rc"],
        "data": data,
        "stdout": proc["stdout"],
        "stderr": proc["stderr"],
        "timeout": proc["timeout"],
    }


# ---------------------------------------------------------------------------
# SQLite execution / materialization helpers
# ---------------------------------------------------------------------------


def execute_sql(
    setup_sql: str, sql: str, timeout: int = 30
) -> dict[str, Any]:
    con = sqlite3.connect(":memory:")
    con.executescript(setup_sql)
    try:
        cur = con.execute(sql)
        columns = [d[0] for d in cur.description] if cur.description else []
        rows = [list(r) for r in cur.fetchall()]
        return {"ok": True, "columns": columns, "rows": rows, "error": None}
    except Exception as exc:  # sqlite3.Error, etc.
        return {"ok": False, "columns": [], "rows": [], "error": str(exc)}
    finally:
        con.close()


def assess_materialized_binding(
    setup_sql: str,
    sql: str,
    method: str,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    unordered: bool = False,
) -> dict[str, Any]:
    """Materialize candidate SQL as VIEW/CTAS ``mid`` and independently check
    physical column names and name-bound values."""
    errors: list[str] = []
    details: dict[str, Any] = {"method": method}
    con = sqlite3.connect(":memory:")
    con.executescript(setup_sql)
    try:
        if method == "VIEW":
            con.execute("CREATE VIEW mid AS " + sql)
        elif method == "CTAS":
            con.execute("CREATE TABLE mid AS " + sql)
        else:
            return {"ok": False, "errors": [f"unknown method {method}"], "details": details}
        physical = [row[1] for row in con.execute("PRAGMA table_info(mid)")]
        details["physical_columns"] = physical
        shadow = [c for c in physical if ":" in c and c.rsplit(":", 1)[-1].isdigit()]
        details["shadow_columns"] = shadow
        if shadow:
            errors.append(
                f"SQLite renamed colliding output column(s) to shadow suffix: {shadow}"
            )
        if physical != expected_columns:
            errors.append(
                f"physical columns mismatch: expected {expected_columns}, got {physical}"
            )
        # Direct SELECT * rows (ordered / multiset).
        cur = con.execute("SELECT * FROM mid")
        cols_star = [d[0] for d in cur.description]
        rows_star = [list(r) for r in cur.fetchall()]
        details["select_star_columns"] = cols_star
        details["select_star_rows"] = rows_star
        # Name binding for every expected logical column.
        bound_values: dict[str, list[Any]] = {}
        for name in expected_columns:
            q = name.replace('"', '""')
            try:
                cur = con.execute(f'SELECT "{q}" FROM mid')
                bound_values[name] = [r[0] for r in cur.fetchall()]
            except Exception as exc:
                errors.append(f"cannot bind column {name!r} by name: {exc}")
        details["bound_values"] = bound_values
        expected_col_values = {
            name: [row[i] for row in expected_rows]
            for i, name in enumerate(expected_columns)
        }
        for name in expected_columns:
            got = bound_values.get(name)
            exp = expected_col_values[name]
            if got is None:
                continue
            if unordered:
                if Counter(map(repr, got)) != Counter(map(repr, exp)):
                    errors.append(
                        f"name-bound values for {name!r} mismatch: expected {exp}, got {got}"
                    )
            else:
                if got != exp:
                    errors.append(
                        f"name-bound values for {name!r} mismatch: expected {exp}, got {got}"
                    )
        # Also verify row multiset when expected columns match.
        if not unordered:
            if rows_star != [list(r) for r in expected_rows]:
                errors.append(
                    f"row mismatch: expected {[list(r) for r in expected_rows]}, got {rows_star}"
                )
        else:
            if Counter(json.dumps(r, sort_keys=True, default=str) for r in rows_star) != Counter(
                json.dumps(list(r), sort_keys=True, default=str) for r in expected_rows
            ):
                errors.append(
                    f"row multiset mismatch: expected {[list(r) for r in expected_rows]}, got {rows_star}"
                )
    except Exception as exc:
        errors.append(f"materialization/execution error: {exc}")
    finally:
        con.close()
    return {"ok": not errors, "errors": errors, "details": details}


# ---------------------------------------------------------------------------
# Validation helpers (also used by fault-injection self-tests)
# ---------------------------------------------------------------------------


def norm_rows(rows: Iterable[Iterable[Any]]) -> list[list[Any]]:
    return [list(r) for r in rows]


def rows_multiset(rows: Iterable[Iterable[Any]]) -> Counter:
    return Counter(
        json.dumps(list(r), sort_keys=True, default=str, ensure_ascii=False)
        for r in rows
    )


def validate_collision_diag(
    comp: dict[str, Any],
    expected_pairs: list[tuple[str, str]] | None = None,
    target: str = "sql.sqlite",
) -> tuple[bool, list[str]]:
    """Validate a structured ``target_identifier_collision`` rejection.

    A bare nonzero exit code, unrelated semantic error, executable stdout SQL,
    or missing target/name/reason/alias-hint is NOT accepted.
    """
    errors: list[str] = []
    if not isinstance(comp, dict):
        return False, ["compile result is not a dict"]
    rc = comp.get("rc")
    if rc is None:
        errors.append("missing exit code")
    elif rc == 0:
        errors.append("expected nonzero exit code, got 0")
    if (comp.get("sql") or "").strip():
        errors.append("rejected query still emitted executable SQL on stdout")
    diag = comp.get("diag")
    if not isinstance(diag, dict):
        errors.append(
            f"stderr is not a structured JSON diagnostic: {comp.get('stderr')!r}"
        )
        return False, errors
    code = diag.get("code")
    if code != "target_identifier_collision":
        errors.append(
            f"wrong diagnostic code: expected target_identifier_collision, got {code!r}"
        )
    message = diag.get("message")
    if not isinstance(message, str):
        errors.append("diagnostic message is not a string")
        message = ""
    if "SQLite" not in message:
        errors.append("message does not mention SQLite")
    if target not in message:
        errors.append(f"message does not mention current SQL target {target!r}")
    if "ASCII case-insensitively" not in message:
        errors.append("message does not explain SQLite ASCII case-insensitive comparison")
    if "independently addressable" not in message:
        errors.append("message does not say columns are not independently addressable")
    if expected_pairs:
        matched = any(
            f"'{a}'" in message and f"'{b}'" in message for a, b in expected_pairs
        )
        if not matched:
            errors.append(
                f"message does not name any expected conflicting pair {expected_pairs}: {message!r}"
            )
    hint = diag.get("hint")
    if not isinstance(hint, str) or not hint.strip():
        errors.append("missing alias-suggestion hint")
    else:
        hl = hint.lower()
        if "distinct" not in hl or "alias" not in hl:
            errors.append(
                f"hint does not suggest distinct output aliases: {hint!r}"
            )
    span = diag.get("span")
    if not (
        isinstance(span, dict)
        and isinstance(span.get("start"), int)
        and isinstance(span.get("end"), int)
        and 0 <= span["start"] <= span["end"]
    ):
        errors.append(f"invalid or missing diagnostic span: {span!r}")
    # Guard against an unrelated parse/arity/semantic error masquerading as a fix.
    if code == "target_identifier_collision" and isinstance(hint, str) and hint:
        pass
    return (not errors), errors


def evaluate_success_result(
    comp: dict[str, Any],
    exec_result: dict[str, Any] | None,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    unordered: bool = False,
) -> tuple[bool, list[str], dict[str, Any]]:
    """Pure success-result evaluator (rows, columns, order, names, NULLs)."""
    errors: list[str] = []
    if comp.get("rc") != 0:
        diag = comp.get("diag")
        code = diag.get("code") if isinstance(diag, dict) else None
        msg = diag.get("message") if isinstance(diag, dict) else comp.get("stderr")
        errors.append(
            f"expected successful compile, got rc={comp.get('rc')} code={code!r} message={msg!r}"
        )
        return False, errors, {"columns": [], "rows": []}
    sql = (comp.get("sql") or "").strip()
    if not sql:
        errors.append("compile succeeded but produced empty SQL")
        return False, errors, {"columns": [], "rows": []}
    if exec_result is None:
        errors.append("missing SQLite execution result")
        return False, errors, {"columns": [], "rows": []}
    if not exec_result.get("ok"):
        errors.append(f"SQLite execution failed: {exec_result.get('error')}")
        return False, errors, {"columns": [], "rows": []}
    columns = exec_result.get("columns") or []
    rows = exec_result.get("rows") or []
    if columns != expected_columns:
        errors.append(
            f"output columns mismatch: expected {expected_columns}, got {columns}"
        )
    exp_rows = [list(r) for r in expected_rows]
    if unordered:
        if rows_multiset(rows) != rows_multiset(exp_rows):
            errors.append(
                f"row multiset mismatch: expected {exp_rows}, got {rows}"
            )
    else:
        if rows != exp_rows:
            errors.append(f"rows mismatch: expected {exp_rows}, got {rows}")
    return (not errors), errors, {"columns": columns, "rows": rows, "sql": sql}


def sqlite_exec_result_for(
    setup_sql: str, comp: dict[str, Any]
) -> dict[str, Any] | None:
    if comp.get("rc") != 0 or not (comp.get("sql") or "").strip():
        return None
    return execute_sql(setup_sql, comp["sql"])


# ---------------------------------------------------------------------------
# Case record helpers
# ---------------------------------------------------------------------------


def make_check(
    name: str,
    kind: str,
    source: str,
    schema: dict[str, Any] | None,
    strict: bool,
    comp: dict[str, Any],
    ok: bool,
    errors: list[str],
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    rec: dict[str, Any] = {
        "name": name,
        "kind": kind,
        "source": source,
        "schema": "none" if schema is None else "provided",
        "strict": strict,
        "rc": comp.get("rc"),
        "ok": bool(ok),
        "errors": list(errors),
        "diag": comp.get("diag"),
        "sql": comp.get("sql", ""),
        "cmd": comp.get("cmd"),
    }
    if extra:
        rec.update(extra)
    return rec


def accept_check(
    cli: Path,
    name: str,
    source: str,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    schema: dict[str, Any] | None,
    setup_sql: str = FIXED_SETUP,
    strict: bool = False,
    unordered: bool = False,
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    comp = compile_source(cli, source, schema=schema, strict=strict)
    exec_res = sqlite_exec_result_for(setup_sql, comp)
    ok, errors, observed = evaluate_success_result(
        comp, exec_res, expected_columns, expected_rows, unordered=unordered
    )
    if exec_res is not None and not exec_res.get("ok") and comp.get("rc") == 0:
        # evaluate_success_result already records execution failure.
        pass
    ex = dict(extra or {})
    ex.update({"expected_columns": expected_columns, "expected_rows": [list(r) for r in expected_rows], "observed": observed})
    return make_check(name, "accept", source, schema, strict, comp, ok, errors, ex)


def reject_check(
    cli: Path,
    name: str,
    source: str,
    expected_pairs: list[tuple[str, str]],
    schema: dict[str, Any] | None,
    strict: bool = False,
    extra: dict[str, Any] | None = None,
) -> dict[str, Any]:
    comp = compile_source(cli, source, schema=schema, strict=strict)
    ok, errors = validate_collision_diag(comp, expected_pairs)
    return make_check(name, "reject", source, schema, strict, comp, ok, errors, extra)


def diag_code_check(
    cli: Path,
    name: str,
    source: str,
    expected_code: str,
    schema: dict[str, Any] | None,
    strict: bool = False,
) -> dict[str, Any]:
    comp = compile_source(cli, source, schema=schema, strict=strict)
    errors: list[str] = []
    if comp.get("rc") == 0:
        errors.append("expected rejection, got rc=0")
    if (comp.get("sql") or "").strip():
        errors.append("rejected query emitted executable SQL")
    diag = comp.get("diag")
    if not isinstance(diag, dict):
        errors.append(f"missing JSON diagnostic: {comp.get('stderr')!r}")
    else:
        got = diag.get("code")
        if got != expected_code:
            errors.append(f"expected code {expected_code!r}, got {got!r}")
    return make_check(
        name, "reject-other", source, schema, strict, comp, not errors, errors
    )


def lineage_checks(
    cli: Path,
    name: str,
    source: str,
    schema: dict[str, Any] | None,
    expected_columns: list[str],
    expected_sources: dict[str, list[str]],
    expected_transforms: dict[str, list[str]] | None = None,
) -> dict[str, Any]:
    res = run_lineage(cli, source, schema=schema)
    errors: list[str] = []
    obs: dict[str, Any] = {}
    if res["rc"] != 0 or not isinstance(res.get("data"), dict):
        errors.append(f"lineage failed: rc={res['rc']} stderr={res['stderr'][:400]!r}")
    else:
        data = res["data"]
        cols = data.get("columns")
        if not isinstance(cols, list):
            errors.append("lineage JSON missing columns list")
        else:
            names = [c.get("name") for c in cols]
            obs["names"] = names
            if names != expected_columns:
                errors.append(
                    f"lineage output columns mismatch: expected {expected_columns}, got {names}"
                )
            by_name = {c.get("name"): c for c in cols}
            for cname, srcs in expected_sources.items():
                c = by_name.get(cname)
                if not isinstance(c, dict):
                    errors.append(f"missing lineage column {cname!r}")
                    continue
                got_srcs = []
                for s in c.get("sources") or []:
                    if isinstance(s, dict):
                        got_srcs.append(s.get("qualified_name"))
                obs[f"sources:{cname}"] = got_srcs
                if got_srcs != srcs:
                    errors.append(
                        f"lineage sources for {cname!r}: expected {srcs}, got {got_srcs}"
                    )
                if expected_transforms and cname in expected_transforms:
                    got_tr = c.get("transforms") or []
                    obs[f"transforms:{cname}"] = got_tr
                    for tname in expected_transforms[cname]:
                        if tname not in got_tr:
                            errors.append(
                                f"lineage transforms for {cname!r} missing {tname!r}: {got_tr}"
                            )
    return {
        "name": name,
        "kind": "lineage",
        "source": source,
        "schema": "none" if schema is None else "provided",
        "ok": not errors,
        "errors": errors,
        "observed": obs,
        "cmd": res.get("cmd"),
        "rc": res.get("rc"),
    }


# ---------------------------------------------------------------------------
# Fixed regression cases C01-C24
# ---------------------------------------------------------------------------


def run_fixed(cli: Path, historical_cli: Path | None) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    def group(cid: str, title: str, checks: list[dict[str, Any]]) -> None:
        errs = []
        for c in checks:
            for e in c.get("errors", []):
                errs.append(f"{c['name']}: {e}")
        cases.append(
            {
                "id": cid,
                "title": title,
                "group": "fixed",
                "ok": all(c["ok"] for c in checks),
                "errors": errs,
                "checks": checks,
            }
        )

    # C01 forward x/X final public collision
    src_c01 = "from t\nselect {x = id, X = amount}\n"
    group(
        "C01",
        "正序 x/X 最终公开输出冲突",
        [
            reject_check(cli, "C01-reject", src_c01, [("x", "X")], FIXED_SCHEMA),
            lineage_checks(
                cli,
                "C01-lineage-preserved",
                src_c01,
                FIXED_SCHEMA,
                ["x", "X"],
                {"x": ["t.id"], "X": ["t.amount"]},
            ),
        ],
    )

    # C02 reverse X/x
    group(
        "C02",
        "逆序 X/x 最终公开输出冲突",
        [
            reject_check(
                cli,
                "C02-reject",
                "from t\nselect {X = amount, x = id}\n",
                [("X", "x")],
                FIXED_SCHEMA,
            )
        ],
    )

    # C03 derive AMOUNT final collision
    group(
        "C03",
        "derive AMOUNT 最终公开输出冲突",
        [
            reject_check(
                cli,
                "C03-reject",
                "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\n",
                [("amount", "AMOUNT")],
                FIXED_SCHEMA,
            )
        ],
    )

    # C04 positive control no collision
    group(
        "C04",
        "x/xx 无冲突正常对照",
        [
            accept_check(
                cli,
                "C04-accept",
                "from t\nselect {x = id, xx = amount}\n",
                ["x", "xx"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C05 internal collision then sum x
    src_c05 = "from t\nselect {x = id, X = amount}\nfilter X > 0\naggregate {total = sum x}\n"
    group(
        "C05",
        "内部冲突消解后 sum x",
        [
            accept_check(cli, "C05-accept", src_c05, ["total"], [(10,)], FIXED_SCHEMA),
            lineage_checks(
                cli,
                "C05-lineage-sum-x",
                src_c05,
                FIXED_SCHEMA,
                ["total"],
                {"total": ["t.id"]},
                {"total": ["aggregated"]},
            ),
        ],
    )

    # C06 sum X
    src_c06 = "from t\nselect {x = id, X = amount}\nfilter x > 0\naggregate {total = sum X}\n"
    group(
        "C06",
        "内部冲突消解后 sum X 绑定 amount",
        [
            accept_check(cli, "C06-accept", src_c06, ["total"], [(30,)], FIXED_SCHEMA),
            lineage_checks(
                cli,
                "C06-lineage-sum-X",
                src_c06,
                FIXED_SCHEMA,
                ["total"],
                {"total": ["t.amount"]},
                {"total": ["aggregated"]},
            ),
        ],
    )

    # C07 two columns explicitly renamed safely
    group(
        "C07",
        "两列显式安全重命名",
        [
            accept_check(
                cli,
                "C07-accept",
                "from t\nselect {x = id, X = amount}\nselect {left_value = x, right_value = X}\n",
                ["left_value", "right_value"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C08 filter uses X before safe output
    group(
        "C08",
        "filter 使用 X 数值并安全输出",
        [
            accept_check(
                cli,
                "C08-accept",
                "from t\nselect {x = id, X = amount}\nfilter X > 5\nsort X\nselect {v = X}\n",
                ["v"],
                [(6,), (9,), (13,)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C09 sort uses X
    group(
        "C09",
        "sort X 排序后安全输出",
        [
            accept_check(
                cli,
                "C09-accept",
                "from t\nselect {x = id, X = amount}\nsort X\nselect {a = x, b = X}\n",
                ["a", "b"],
                [(2, 2), (4, 6), (1, 9), (3, 13)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C10 group
    group(
        "C10",
        "group 分组聚合保留字段身份",
        [
            accept_check(
                cli,
                "C10-accept",
                "from t\nselect {grp = dept, x = id, X = amount}\ngroup grp (aggregate {low = sum x, high = sum X})\n",
                ["grp", "low", "high"],
                [("A", 3, 11), ("B", 7, 19)],
                FIXED_SCHEMA,
                unordered=True,
            )
        ],
    )

    # C11 aggregate multiple expressions
    group(
        "C11",
        "aggregate 同时聚合 x 与 X",
        [
            accept_check(
                cli,
                "C11-accept",
                "from t\nselect {x = id, X = amount}\naggregate {total_low = sum x, total_high = sum X}\n",
                ["total_low", "total_high"],
                [(10, 30)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C12 window
    group(
        "C12",
        "window 行号运算保留列绑定",
        [
            accept_check(
                cli,
                "C12-accept",
                "from t\nselect {x = id, X = amount}\nsort x\nderive {rn = row_number this}\nselect {a = x, b = X, rn}\n",
                ["a", "b", "rn"],
                [(1, 9, 1), (2, 2, 2), (3, 13, 3), (4, 6, 4)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C13 LET export then safe rename
    group(
        "C13",
        "LET 导出后安全重命名",
        [
            accept_check(
                cli,
                "C13-accept",
                "let q = (from t\nselect {x = id, X = amount})\nfrom q\nselect {l = x, r = X}\n",
                ["l", "r"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C14 relation function projection then safe rename
    group(
        "C14",
        "关系函数投影后安全重命名",
        [
            accept_check(
                cli,
                "C14-accept",
                "let f = rel -> (rel | select {x = id, X = amount})\nfrom t\nf\nselect {a = x, b = X}\n",
                ["a", "b"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C15 JOIN case collision across sources
    group(
        "C15",
        "JOIN 不同来源大小写碰撞",
        [
            accept_check(
                cli,
                "C15-aggregate",
                "from t\njoin u (t.id == u.k)\nselect {x = t.id, X = u.Amount}\naggregate {low = sum x, high = sum X}\n",
                ["low", "high"],
                [(6, 600)],
                FIXED_SCHEMA,
            ),
            accept_check(
                cli,
                "C15-select",
                "from t\njoin u (t.id == u.k)\nselect {x = t.id, X = u.Amount}\nfilter X > 0\nselect {a = x, b = X}\n",
                ["a", "b"],
                [(1, 100), (2, 200), (3, 300)],
                FIXED_SCHEMA,
            ),
        ],
    )

    # C16 helper name case collision (`_EXPR_0` / `_expr_0`)
    group(
        "C16",
        "helper 名称大小写碰撞避让",
        [
            accept_check(
                cli,
                "C16-upper-helper",
                "from t\nselect {x = id, X = amount, _EXPR_0 = dept}\nselect {a = x, b = X, c = _EXPR_0}\n",
                ["a", "b", "c"],
                [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
                FIXED_SCHEMA,
            ),
            accept_check(
                cli,
                "C16-lower-helper",
                "from t\nselect {x = id, X = amount, _expr_0 = dept}\nselect {a = x, b = X, c = _expr_0}\n",
                ["a", "b", "c"],
                [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
                FIXED_SCHEMA,
            ),
        ],
    )

    # C17 multi-level CTE propagation
    group(
        "C17",
        "多级 CTE 物理名传播",
        [
            accept_check(
                cli,
                "C17-accept",
                "from t\nselect {x = id, X = amount}\nselect {x2 = x, X2 = X}\nselect {a = x2, b = X2}\n",
                ["a", "b"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C18 three or more case variants
    group(
        "C18",
        "三个及以上大小写变体",
        [
            reject_check(
                cli,
                "C18-reject-three",
                "from t\nselect {foo = id, FOO = amount, Foo = dept}\n",
                [("foo", "FOO"), ("foo", "Foo"), ("FOO", "Foo")],
                FIXED_SCHEMA,
            ),
            accept_check(
                cli,
                "C18-safe-rename-three",
                "from t\nselect {foo = id, FOO = amount, Foo = dept}\nselect {a = foo, b = FOO, c = Foo}\n",
                ["a", "b", "c"],
                [(1, 9, "A"), (2, 2, "A"), (3, 13, "B"), (4, 6, "B")],
                FIXED_SCHEMA,
            ),
        ],
    )

    # C19 non-ASCII names are not folded
    group(
        "C19",
        "显式非 ASCII 名称正常对照",
        [
            accept_check(
                cli,
                "C19-accept",
                "from t\nselect {É = id, é = amount}\n",
                ["É", "é"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            )
        ],
    )

    # C20 exact same-name duplicate compatibility
    c20_src = "from a = t\njoin b = t (a.id == b.id)\nselect {a.amount, b.amount}\n"
    c20_checks = [
        accept_check(
            cli,
            "C20-exact-duplicate",
            c20_src,
            ["amount", "amount"],
            [(9, 9), (2, 2), (13, 13), (6, 6)],
            FIXED_SCHEMA,
            unordered=True,
        )
    ]
    if historical_cli is not None:
        old = compile_source(historical_cli, c20_src, schema=FIXED_SCHEMA)
        new = compile_source(cli, c20_src, schema=FIXED_SCHEMA)
        same_sql = old.get("rc") == 0 and new.get("rc") == 0 and old["sql"] == new["sql"]
        old_exec = sqlite_exec_result_for(FIXED_SETUP, old)
        old_ok, old_errs, _ = evaluate_success_result(
            old,
            old_exec,
            ["amount", "amount"],
            [(9, 9), (2, 2), (13, 13), (6, 6)],
            unordered=True,
        )
        errs = []
        if not same_sql:
            errs.append("exact-duplicate SQL changed relative to historical CLI")
        if not old_ok:
            errs.extend(f"historical: {e}" for e in old_errs)
        c20_checks.append(
            {
                "name": "C20-historical-compat",
                "kind": "compat",
                "source": c20_src,
                "ok": not errs,
                "errors": errs,
                "historical_sql": old.get("sql", ""),
                "current_sql": new.get("sql", ""),
                "cmd": new.get("cmd"),
            }
        )
    else:
        c20_checks.append(
            {
                "name": "C20-historical-compat",
                "kind": "compat",
                "source": c20_src,
                "ok": True,
                "errors": [],
                "note": "historical CLI unavailable; compatibility SQL comparison skipped",
                "status": "UNAVAILABLE",
            }
        )
    group("C20", "精确同名重复字段兼容性", c20_checks)

    # C21 strict duplicate aliases control
    group(
        "C21",
        "strict duplicate aliases 对照",
        [
            diag_code_check(
                cli,
                "C21-strict-exact-duplicate",
                "from t\nselect {x = id, x = amount}\n",
                "duplicate_column",
                FIXED_SCHEMA,
                strict=True,
            ),
            reject_check(
                cli,
                "C21-strict-case-variant",
                "from t\nselect {x = id, X = amount}\n",
                [("x", "X")],
                FIXED_SCHEMA,
                strict=True,
            ),
            accept_check(
                cli,
                "C21-strict-safe",
                "from t\nselect {x = id, xx = amount}\n",
                ["x", "xx"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
                strict=True,
            ),
            accept_check(
                cli,
                "C21-nonstrict-exact-duplicate",
                "from t\nselect {x = id, x = amount}\n",
                ["_expr_0", "x"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                FIXED_SCHEMA,
            ),
        ],
    )

    # C22 no-schema known field collisions
    group(
        "C22",
        "无 schema 已知字段碰撞",
        [
            reject_check(
                cli,
                "C22-open-reject-explicit",
                "from t\nselect {x = id, X = amount}\n",
                [("x", "X")],
                None,
            ),
            reject_check(
                cli,
                "C22-open-reject-known-wildcard",
                "from t\nselect {*, Amount = amount * 2}\n",
                [("amount", "Amount")],
                None,
            ),
            accept_check(
                cli,
                "C22-open-safe-rename",
                "from t\nselect {x = id, X = amount}\nselect {a = x, b = X}\n",
                ["a", "b"],
                [(1, 9), (2, 2), (3, 13), (4, 6)],
                None,
            ),
            accept_check(
                cli,
                "C22-open-safe-aggregate",
                "from t\nselect {x = id, X = amount}\naggregate {low = sum x, high = sum X}\n",
                ["low", "high"],
                [(10, 30)],
                None,
            ),
            accept_check(
                cli,
                "C22-open-wildcard-not-all-rejected",
                "from t\nselect {*, zz = id}\n",
                ["id", "amount", "dept", "zz"],
                [(1, 9, "A", 1), (2, 2, "A", 2), (3, 13, "B", 3), (4, 6, "B", 4)],
                None,
            ),
        ],
    )

    # C23 WITH_SCHEMA known field collisions
    group(
        "C23",
        "WITH_SCHEMA 已知字段碰撞",
        [
            reject_check(
                cli,
                "C23-schema-wildcard-compute-collision",
                "from t\nselect {*, Amount = amount * 2}\n",
                [("amount", "Amount")],
                FIXED_SCHEMA,
            ),
            reject_check(
                cli,
                "C23-schema-join-wildcard-collision",
                "from t\njoin u (t.id == u.k)\nselect {t.*, u.Amount}\n",
                [("amount", "Amount")],
                FIXED_SCHEMA,
            ),
            accept_check(
                cli,
                "C23-schema-wildcard-safe",
                "from t\nselect {*, Amount2 = amount * 2}\n",
                ["id", "amount", "dept", "Amount2"],
                [(1, 9, "A", 18), (2, 2, "A", 4), (3, 13, "B", 26), (4, 6, "B", 12)],
                FIXED_SCHEMA,
            ),
            accept_check(
                cli,
                "C23-schema-join-wildcard-safe",
                "from t\njoin u (t.id == u.k)\nselect {t.*, high = u.Amount}\nselect {id, amount, dept, high}\n",
                ["id", "amount", "dept", "high"],
                [(1, 9, "A", 100), (2, 2, "A", 200), (3, 13, "B", 300)],
                FIXED_SCHEMA,
            ),
        ],
    )

    # C24 known conflicting field dropped by later projection
    group(
        "C24",
        "已知冲突字段被后续投影删除",
        [
            accept_check(
                cli,
                "C24-drop-conflict",
                "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\nselect {id, AMOUNT}\n",
                ["id", "AMOUNT"],
                [(1, 18), (2, 4), (3, 26), (4, 12)],
                FIXED_SCHEMA,
                unordered=True,
            ),
            accept_check(
                cli,
                "C24-drop-conflict-after-window",
                "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\nsort amount\nderive {rn = row_number this}\nfilter rn >= 1\nselect {id, AMOUNT}\n",
                ["id", "AMOUNT"],
                [(1, 18), (2, 4), (3, 26), (4, 12)],
                FIXED_SCHEMA,
                unordered=True,
            ),
        ],
    )

    # C25 two independent SQL scopes reuse names
    src_c25 = (
        "let a = (from t\nselect {x = id, X = amount})\n"
        "let b = (from t\nselect {x = id, X = amount})\n"
        "from a\njoin b (a.x == b.x)\nselect {l = a.x, r = b.X}\n"
    )
    c25 = accept_check(
        cli,
        "C25-two-scopes",
        src_c25,
        ["l", "r"],
        [(1, 9), (2, 2), (3, 13), (4, 6)],
        FIXED_SCHEMA,
    )
    c25["extra_assert_two_ctes"] = "table_0" in c25.get("sql", "") and "table_1" in c25.get("sql", "")
    if not c25["extra_assert_two_ctes"]:
        c25["ok"] = False
        c25["errors"].append("expected two independent CTE scopes (table_0/table_1)")
    group("C25", "两个独立 SQL 作用域允许复用名称", [c25])

    return cases


# ---------------------------------------------------------------------------
# Metamorphic cases MT01-MT12
# ---------------------------------------------------------------------------


def expected_mt_summary(filters: Callable[[tuple[Any, ...]], bool] | None = None) -> tuple[int, int]:
    rows = [r for r in MT_ROWS_M if filters is None or filters(r)]
    low = sum(r[0] for r in rows)
    high = 0
    has_any = False
    for r in rows:
        if r[1] is not None:
            high += r[1]
            has_any = True
    if not has_any:
        high = 0
    return low, high


def expected_mt_direct_rows() -> list[tuple[Any, ...]]:
    return [(r[0], r[1]) for r in MT_ROWS_M]


def expected_mt_join_rows() -> list[tuple[Any, ...]]:
    vmap = {k: amt for k, amt in MT_ROWS_V}
    out = []
    for r in MT_ROWS_M:
        out.append((r[0], vmap.get(r[0])))
    return out


def mt_compile_run(
    cli: Path,
    source: str,
    schema: dict[str, Any],
    setup_sql: str,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    unordered: bool = False,
) -> tuple[dict[str, Any], dict[str, Any]]:
    comp = compile_source(cli, source, schema=schema)
    exec_res = sqlite_exec_result_for(setup_sql, comp)
    ok, errors, observed = evaluate_success_result(
        comp, exec_res, expected_columns, expected_rows, unordered=unordered
    )
    rec = make_check(
        "run",
        "accept",
        source,
        schema,
        False,
        comp,
        ok,
        errors,
        {
            "expected_columns": expected_columns,
            "expected_rows": [list(r) for r in expected_rows],
            "observed": observed,
        },
    )
    return rec, {"comp": comp, "exec": exec_res, "observed": observed, "ok": ok, "errors": errors}


def run_metamorphic(cli: Path) -> list[dict[str, Any]]:
    cases: list[dict[str, Any]] = []

    def record(
        cid: str,
        title: str,
        relation: str,
        expected_change: bool,
        subchecks: list[dict[str, Any]],
        invariance_check: Callable[[], list[str]] | None = None,
        details: dict[str, Any] | None = None,
    ) -> None:
        errs: list[str] = []
        for sc in subchecks:
            for e in sc.get("errors", []):
                errs.append(f"{sc.get('name')}: {e}")
        if invariance_check is not None:
            errs.extend(invariance_check())
        if not subchecks:
            errs.append("no subchecks executed")
        cases.append(
            {
                "id": cid,
                "title": title,
                "group": "metamorphic",
                "relation": relation,
                "expected_change": expected_change,
                "held": not errs,
                "ok": not errs,
                "errors": errs,
                "details": details or {},
                "checks": subchecks,
            }
        )

    # MT01 swap x/X projection order
    src1 = "from m\nselect {x = id, X = amount}\naggregate {low = sum x, high = sum X}\n"
    src2 = "from m\nselect {X = amount, x = id}\naggregate {low = sum x, high = sum X}\n"
    r1, _ = mt_compile_run(cli, src1, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(cli, src2, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r1["name"] = "order-x-X"
    r2["name"] = "order-X-x"
    record(
        "MT01",
        "交换 x/X 投影顺序",
        "保持：聚合值仍分别绑定 id 与 amount",
        False,
        [r1, r2],
        details={
            "x_first_sql_has_internal_rename": "_expr_" in r1.get("sql", ""),
            "X_first_sql_has_internal_rename": "_expr_" in r2.get("sql", ""),
        },
    )

    # MT02 swap physical table column order
    src_mt02 = "from m\nselect {x = id, X = amount}\naggregate {low = sum x, high = sum X}\n"
    r1, _ = mt_compile_run(cli, src_mt02, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(
        cli, src_mt02, MT_ALT_SCHEMA, MT_ALT_SETUP, ["low", "high"], [(36, 35)]
    )
    r1["name"] = "standard-column-order"
    r2["name"] = "swapped-column-order"
    record(
        "MT02",
        "交换原始物理表列顺序",
        "保持：按列名绑定的结果不随物理列顺序变化",
        False,
        [r1, r2],
    )

    # MT03 change relation alias (with left join missing rows)
    expected_join = expected_mt_join_rows()
    src_a = (
        "from a = m\njoin side:left b = v (a.id == b.k)\n"
        "select {x = a.id, X = b.Amount}\nsort x\nselect {id_out = x, amt_out = X}\n"
    )
    src_b = (
        "from mm = m\njoin side:left vv = v (mm.id == vv.k)\n"
        "select {x = mm.id, X = vv.Amount}\nsort x\nselect {id_out = x, amt_out = X}\n"
    )
    r1, _ = mt_compile_run(
        cli, src_a, MT_SCHEMA, MT_SETUP, ["id_out", "amt_out"], expected_join
    )
    r2, _ = mt_compile_run(
        cli, src_b, MT_SCHEMA, MT_SETUP, ["id_out", "amt_out"], expected_join
    )
    r1["name"] = "alias-a-b"
    r2["name"] = "alias-mm-vv"
    record(
        "MT03",
        "改变关系别名（LEFT JOIN 缺失行为 NULL）",
        "保持：别名重命名与左连接缺失行均不改变列身份和值",
        False,
        [r1, r2],
        details={"reference_rows": [list(r) for r in expected_join]},
    )

    # MT04 change case combination
    src_base = "from m\nselect {x = id, X = amount}\naggregate {low = sum x, high = sum X}\n"
    src_case = "from m\nselect {aM = id, Am = amount}\naggregate {low = sum aM, high = sum Am}\n"
    r1, _ = mt_compile_run(cli, src_base, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(cli, src_case, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r1["name"] = "case-x-X"
    r2["name"] = "case-aM-Am"
    record(
        "MT04",
        "改变大小写组合",
        "保持：不同大小写变体组合仍按逻辑字段绑定到正确源列",
        False,
        [r1, r2],
    )

    # MT05 add unrelated field
    src_add = (
        "from m\nselect {x = id, X = amount, extra = dept}\n"
        "filter extra != \"Z\"\nselect {x, X}\n"
        "aggregate {low = sum x, high = sum X}\n"
    )
    r1, _ = mt_compile_run(cli, src_base, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(cli, src_add, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r1["name"] = "without-extra"
    r2["name"] = "with-unrelated-extra"
    record(
        "MT05",
        "添加不相关字段",
        "保持：额外字段不改变目标列聚合值",
        False,
        [r1, r2],
    )

    # MT06 introduce equivalent LET
    src_let = (
        "let q = (from m\nselect {x = id, X = amount})\n"
        "from q\naggregate {low = sum x, high = sum X}\n"
    )
    r1, _ = mt_compile_run(cli, src_base, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(cli, src_let, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r1["name"] = "inline-pipeline"
    r2["name"] = "equivalent-let"
    record(
        "MT06",
        "引入等价 LET",
        "保持：LET 物化边界两侧逻辑结果一致",
        False,
        [r1, r2],
    )

    # MT07 introduce equivalent relation function
    src_fn = (
        "let f = rel -> (rel | select {x = id, X = amount})\n"
        "from m\nf\naggregate {low = sum x, high = sum X}\n"
    )
    r1, _ = mt_compile_run(cli, src_base, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r2, _ = mt_compile_run(cli, src_fn, MT_SCHEMA, MT_SETUP, ["low", "high"], [(36, 35)])
    r1["name"] = "without-function"
    r2["name"] = "with-relation-function"
    record(
        "MT07",
        "引入等价关系函数",
        "保持：函数投影内部的物理名称消解不改变逻辑结果",
        False,
        [r1, r2],
    )

    # MT08 insert real SQL stage boundary (window forces CTE)
    mt08_expected = expected_mt_summary(lambda r: r[1] is not None and r[1] > 0)
    src_inline = (
        "from m\nfilter amount > 0\nselect {x = id, X = amount}\n"
        "aggregate {low = sum x, high = sum X}\n"
    )
    src_boundary = (
        "from m\nfilter amount > 0\nselect {x = id, X = amount}\n"
        "sort x\nderive {rn = row_number this}\nfilter rn >= 1\n"
        "select {x, X}\naggregate {low = sum x, high = sum X}\n"
    )
    r1, _ = mt_compile_run(
        cli, src_inline, MT_SCHEMA, MT_SETUP, ["low", "high"], [mt08_expected]
    )
    r2, _ = mt_compile_run(
        cli, src_boundary, MT_SCHEMA, MT_SETUP, ["low", "high"], [mt08_expected]
    )
    r1["name"] = "inline-filtered"
    r2["name"] = "with-real-cte-boundary"
    if "WITH " not in r2.get("sql", ""):
        r2["ok"] = False
        r2["errors"].append("expected a real CTE boundary (WITH ...) in generated SQL")
    record(
        "MT08",
        "插入真实 SQL 阶段边界",
        "保持：真实 CTE 边界前后结果一致且行过滤生效",
        False,
        [r1, r2],
        details={"reference_summary": list(mt08_expected)},
    )

    # MT09 inline vs legal materialization control (VIEW and CTAS)
    src_mt09 = (
        "from m\nselect {x = id, X = amount}\nsort x\n"
        "select {left_value = x, right_value = X}\n"
    )
    expected_sorted = sorted(expected_mt_direct_rows(), key=lambda r: r[0])
    r_direct, info = mt_compile_run(
        cli, src_mt09, MT_SCHEMA, MT_SETUP, ["left_value", "right_value"], expected_sorted
    )
    r_direct["name"] = "direct-execute"
    mat_checks: list[dict[str, Any]] = [r_direct]
    if info["comp"].get("rc") == 0:
        for method in ("VIEW", "CTAS"):
            mat = assess_materialized_binding(
                MT_SETUP,
                info["comp"]["sql"],
                method,
                ["left_value", "right_value"],
                expected_sorted,
            )
            mat_checks.append(
                {
                    "name": f"materialized-{method.lower()}",
                    "kind": "materialize",
                    "ok": mat["ok"],
                    "errors": mat["errors"],
                    "details": mat["details"],
                    "source": src_mt09,
                }
            )
    else:
        mat_checks.append(
            {
                "name": "materialized-view",
                "kind": "materialize",
                "ok": False,
                "errors": ["candidate failed to compile before materialization"],
            }
        )
    record(
        "MT09",
        "内联与合法物化对照",
        "保持：安全重命名后的查询在直接执行与 VIEW/CTAS 物化后结果一致",
        False,
        mat_checks,
    )

    # MT10 conflict output safe rename (intentional expected change)
    raw = reject_check(
        cli, "raw-final-collision", "from m\nselect {x = id, X = amount}\n", [("x", "X")], MT_SCHEMA
    )
    safe1 = accept_check(
        cli,
        "safe-direct-rename",
        "from m\nselect {left_value = id, right_value = amount}\nsort left_value\n",
        ["left_value", "right_value"],
        expected_sorted,
        MT_SCHEMA,
        setup_sql=MT_SETUP,
    )
    safe2 = accept_check(
        cli,
        "safe-chained-rename",
        "from m\nselect {x = id, X = amount}\nselect {left_value = x, right_value = X}\nsort left_value\n",
        ["left_value", "right_value"],
        expected_sorted,
        MT_SCHEMA,
        setup_sql=MT_SETUP,
    )
    def mt10_invariance() -> list[str]:
        errs = []
        if safe1.get("observed", {}).get("rows") != safe2.get("observed", {}).get("rows"):
            errs.append("safe direct rename and chained rename rows differ")
        if safe1.get("observed", {}).get("columns") != safe2.get("observed", {}).get("columns"):
            errs.append("safe direct rename and chained rename columns differ")
        return errs

    record(
        "MT10",
        "冲突输出安全重命名",
        "不保持（预期变化）：原始 x/X 最终输出被明确诊断拒绝；显式安全重命名成功并给出相同数据",
        True,
        [raw, safe1, safe2],
        invariance_check=mt10_invariance,
    )

    # MT11 change helper column name case
    expected_mt11 = sorted(
        [(r[0], r[1], r[2]) for r in MT_ROWS_M], key=lambda r: r[0]
    )
    src_h1 = (
        "from m\nselect {x = id, X = amount, _EXPR_0 = dept}\n"
        "select {a = x, b = X, c = _EXPR_0}\nsort a\n"
    )
    src_h2 = (
        "from m\nselect {x = id, X = amount, _expr_0 = dept}\n"
        "select {a = x, b = X, c = _expr_0}\nsort a\n"
    )
    r1, _ = mt_compile_run(
        cli, src_h1, MT_SCHEMA, MT_SETUP, ["a", "b", "c"], expected_mt11
    )
    r2, _ = mt_compile_run(
        cli, src_h2, MT_SCHEMA, MT_SETUP, ["a", "b", "c"], expected_mt11
    )
    r1["name"] = "user-helper-upper"
    r2["name"] = "user-helper-lower"
    record(
        "MT11",
        "改变辅助列名称大小写",
        "保持：用户显式辅助名与内部 helper 名称大小写冲突避让后值仍正确",
        False,
        [r1, r2],
    )

    # MT12 repeated compilation determinism
    src_det = (
        "from m\nselect {x = id, X = amount}\n"
        "sort x\nderive {rn = row_number this}\n"
        "select {a = x, b = X, rn}\n"
    )
    c1 = compile_source(cli, src_det, schema=MT_SCHEMA)
    c2 = compile_source(cli, src_det, schema=MT_SCHEMA)
    errs: list[str] = []
    if c1.get("rc") != 0 or c2.get("rc") != 0:
        errs.append(
            f"compile failed: rc1={c1.get('rc')} rc2={c2.get('rc')} stderr1={c1.get('stderr')[:200]!r}"
        )
    if c1.get("sql") != c2.get("sql"):
        errs.append("repeated compilation produced different SQL text")
    det_check = {
        "name": "deterministic-compile",
        "kind": "determinism",
        "source": src_det,
        "ok": not errs,
        "errors": errs,
        "sql_sha256": sha256_text(c1.get("sql", "")),
        "cmd": c1.get("cmd"),
    }
    record(
        "MT12",
        "同一输入重复编译确定性",
        "保持：同一输入跨进程重复编译得到逐字节相同 SQL",
        False,
        [det_check],
        details={"sql_sha256_run1": sha256_text(c1.get("sql", "")), "sql_sha256_run2": sha256_text(c2.get("sql", ""))},
    )

    return cases


# ---------------------------------------------------------------------------
# Fault injection self-tests FI01-FI12
# ---------------------------------------------------------------------------


def ascii_lower(name: str) -> str:
    return "".join(chr(ord(ch) + 32) if "A" <= ch <= "Z" else ch for ch in name)


def detect_folded_collision(
    names: list[str], fold_fn: Callable[[str], str]
) -> tuple[str, str] | None:
    seen: dict[str, str] = {}
    for name in names:
        key = fold_fn(name)
        prev = seen.get(key)
        if prev is not None and prev != name:
            return (prev, name)
        if prev is None:
            seen[key] = name
    return None


def ident_rule_self_test(fold_fn: Callable[[str], str]) -> tuple[bool, list[str]]:
    errors: list[str] = []
    checks = [
        (["x", "X"], True, "x/X must collide"),
        (["amount", "AMOUNT"], True, "amount/AMOUNT must collide"),
        (["_mp_expr_0", "_MP_EXPR_0"], True, "helper family must collide"),
        (["foo", "FOO", "Foo"], True, "3 variants must collide"),
        (["É", "é"], False, "non-ASCII must not be ASCII-folded"),
        (["x", "xx"], False, "x/xx must not collide"),
    ]
    for names, should_collide, label in checks:
        got = detect_folded_collision(names, fold_fn)
        if should_collide and got is None:
            errors.append(f"missed collision: {label}")
        if not should_collide and got is not None:
            errors.append(f"false collision: {label} -> {got}")
    return (not errors), errors


def validate_identity_evidence(
    columns_: list[str] | None,
    rows_: list[Iterable[Any]] | None,
    source_map: dict[str, list[str]] | None,
    expected_columns: list[str],
    expected_rows: list[tuple[Any, ...]],
    expected_sources: dict[str, list[str]],
) -> tuple[bool, list[str]]:
    """Verify both values AND logical-to-source column identity."""
    errors: list[str] = []
    if columns_ is None or rows_ is None:
        return False, ["missing execution result"]
    if columns_ != expected_columns:
        errors.append(f"columns mismatch: expected {expected_columns}, got {columns_}")
    rows = norm_rows(rows_)
    exp = [list(r) for r in expected_rows]
    if rows != exp:
        errors.append(f"rows mismatch: expected {exp}, got {rows}")
    if not isinstance(source_map, dict):
        errors.append("missing source lineage map")
    else:
        for cname, exp_src in expected_sources.items():
            got = source_map.get(cname)
            if got != exp_src:
                errors.append(
                    f"logical column {cname!r} source mismatch: expected {exp_src}, got {got}"
                )
    return (not errors), errors


def run_fault_injection(cli: Path) -> list[dict[str, Any]]:
    fixtures: list[dict[str, Any]] = []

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
        # A raised validator exception is NOT a detection success.
        ok = bool(control_ok and fault_detected and exception_info is None)
        rec: dict[str, Any] = {
            "id": fid,
            "title": title,
            "group": "fault_injection",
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

    def safe_fault(fn: Callable[[], tuple[bool, list[str]]]) -> tuple[bool, list[str], str | None]:
        try:
            detected, errs = fn()
            return bool(detected), errs, None
        except Exception as exc:
            return False, [], f"{type(exc).__name__}: {exc}\n{traceback.format_exc()}"

    # FI01: comparator degrades to exact string identity
    control_ok, control_errs = ident_rule_self_test(ascii_lower)
    def fi01_fault() -> tuple[bool, list[str]]:
        injected_ok, injected_errs = ident_rule_self_test(lambda s: s)
        # Fault is detected when the identical self-test fails for the faulty comparator.
        return (not injected_ok), injected_errs
    det, errs, exc = safe_fault(fi01_fault)
    record("FI01", "大小写比较器退化为精确字符串", control_ok, control_errs, det, errs, exc)

    # FI02: wrong full Unicode casefold
    def fi02_fault() -> tuple[bool, list[str]]:
        injected_ok, injected_errs = ident_rule_self_test(lambda s: s.casefold())
        return (not injected_ok), injected_errs
    det, errs, exc = safe_fault(fi02_fault)
    record("FI02", "误用 Unicode 全量 casefold", control_ok, control_errs, det, errs, exc)

    # FI03/04: reference binds all fields to first / last column
    expected_cols = ["left_value", "right_value"]
    expected_rows = [(1, 9), (2, 2), (3, 13), (4, 6)]
    def fi03_fault() -> tuple[bool, list[str]]:
        bad_rows = [(r[0], r[0]) for r in expected_rows]
        ok, errs, _ = evaluate_success_result(
            {"rc": 0, "sql": "SELECT 1", "diag": None},
            {"ok": True, "columns": expected_cols, "rows": bad_rows},
            expected_cols,
            expected_rows,
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi03_fault)
    record("FI03", "引用全绑第一字段", control_ok, control_errs, det, errs, exc)

    def fi04_fault() -> tuple[bool, list[str]]:
        bad_rows = [(r[1], r[1]) for r in expected_rows]
        ok, errs, _ = evaluate_success_result(
            {"rc": 0, "sql": "SELECT 1", "diag": None},
            {"ok": True, "columns": expected_cols, "rows": bad_rows},
            expected_cols,
            expected_rows,
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi04_fault)
    record("FI04", "引用全绑最后字段", control_ok, control_errs, det, errs, exc)

    # FI05: only add double quotes (SQLite still folds identifiers)
    ctrl_sql = "SELECT id AS x, amount AS xx FROM t"
    ctrl_mat = assess_materialized_binding(
        FIXED_SETUP, ctrl_sql, "VIEW", ["x", "xx"], [(1, 9), (2, 2), (3, 13), (4, 6)]
    )
    def fi05_fault() -> tuple[bool, list[str]]:
        bad_sql = 'SELECT id AS "x", amount AS "X" FROM t'
        mat = assess_materialized_binding(
            FIXED_SETUP,
            bad_sql,
            "VIEW",
            ["x", "X"],
            [(1, 9), (2, 2), (3, 13), (4, 6)],
        )
        return (not mat["ok"]), mat["errors"]
    det, errs, exc = safe_fault(fi05_fault)
    record(
        "FI05",
        "只加双引号",
        ctrl_mat["ok"],
        ctrl_mat["errors"],
        det,
        errs,
        exc,
        extra={"fault_detail": "SQLite renames colliding output to suffix or binds wrong column"},
    )

    # FI06: drop one column
    def fi06_fault() -> tuple[bool, list[str]]:
        ok, errs, _ = evaluate_success_result(
            {"rc": 0, "sql": "SELECT 1", "diag": None},
            {"ok": True, "columns": ["a", "b"], "rows": [(1, 9), (2, 2)]},
            ["a", "b", "c"],
            [(1, 9, "A"), (2, 2, "A")],
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi06_fault)
    record("FI06", "丢一列", True, [], det, errs, exc)

    # FI07/FI08: false rejection of safe-renamed / internally-resolved query
    valid_diag_comp = {
        "rc": 1,
        "sql": "",
        "diag": {
            "code": "target_identifier_collision",
            "message": (
                "SQLite cannot expose both 'x' and 'X' as independently addressable "
                "output columns for target sql.sqlite because SQLite compares "
                "identifiers ASCII case-insensitively"
            ),
            "span": {"start": 0, "end": 1},
            "hint": "use distinct output aliases for 'x' and 'X' (rename one column explicitly)",
        },
        "stderr": "",
    }
    def fi07_fault() -> tuple[bool, list[str]]:
        ok, errs, _ = evaluate_success_result(
            valid_diag_comp,
            None,
            ["left_value", "right_value"],
            expected_rows,
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi07_fault)
    record("FI07", "误拒可安全重命名查询", True, [], det, errs, exc)

    def fi08_fault() -> tuple[bool, list[str]]:
        ok, errs, _ = evaluate_success_result(
            valid_diag_comp,
            None,
            ["total_low", "total_high"],
            [(10, 30)],
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi08_fault)
    record("FI08", "误拒内部冲突已消解查询", True, [], det, errs, exc)

    # FI09: user field silently replaced by internal helper name
    def fi09_fault() -> tuple[bool, list[str]]:
        ok, errs, _ = evaluate_success_result(
            {"rc": 0, "sql": "SELECT 1", "diag": None},
            {
                "ok": True,
                "columns": ["_expr_0", "_expr_1"],
                "rows": [(1, 9), (2, 2), (3, 13), (4, 6)],
            },
            ["x", "xx"],
            [(1, 9), (2, 2), (3, 13), (4, 6)],
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi09_fault)
    record("FI09", "用户字段被静默替换为内部名", True, [], det, errs, exc)

    # FI10: historical CLI missing or wrong hash -> UNAVAILABLE / HASH_MISMATCH
    def classify_historical_cli(path: Path | None, expected_sha: str | None) -> dict[str, Any]:
        if path is None or not path.exists():
            return {"status": "UNAVAILABLE", "path": str(path), "sha256": None}
        sha = sha256_file(path)
        if expected_sha and sha != expected_sha:
            return {"status": "HASH_MISMATCH", "path": str(path), "sha256": sha}
        return {"status": "OK", "path": str(path), "sha256": sha}

    ctrl_cli_sha = sha256_file(cli)
    ctrl_hist = classify_historical_cli(cli, ctrl_cli_sha)
    def fi10_fault() -> tuple[bool, list[str]]:
        missing = classify_historical_cli(ROOT / "_build" / "__fi10_missing_cli__.exe", "0" * 64)
        wrong_hash = classify_historical_cli(cli, "0" * 64)
        detected = (
            missing["status"] == "UNAVAILABLE"
            and wrong_hash["status"] == "HASH_MISMATCH"
        )
        errs = []
        if not detected:
            errs.append(f"unexpected statuses: missing={missing}, wrong_hash={wrong_hash}")
        return detected, errs
    det, errs, exc = safe_fault(fi10_fault)
    record(
        "FI10",
        "历史 CLI 不存在/哈希错",
        ctrl_hist["status"] == "OK",
        [] if ctrl_hist["status"] == "OK" else [str(ctrl_hist)],
        det,
        errs,
        exc,
        extra={"control_status": ctrl_hist["status"]},
    )

    # FI11: arbitrary nonzero exit code cannot pass as correct diagnosis
    ctrl_ok, ctrl_errs = validate_collision_diag(
        valid_diag_comp, [("x", "X")]
    )
    def fi11_fault() -> tuple[bool, list[str]]:
        bad_variants = [
            {"rc": 1, "sql": "", "diag": None, "stderr": "error: parse failed"},
            {
                "rc": 1,
                "sql": "",
                "diag": {"code": "undefined_ident", "message": "undefined", "hint": None, "span": {"start": 0, "end": 1}},
                "stderr": "",
            },
            {
                "rc": 1,
                "sql": "",
                "diag": {"code": "duplicate_column", "message": "duplicate", "hint": "x", "span": {"start": 0, "end": 1}},
                "stderr": "",
            },
            {
                "rc": 0,
                "sql": "SELECT 1",
                "diag": valid_diag_comp["diag"],
                "stderr": "",
            },
        ]
        all_rejected = True
        errs: list[str] = []
        for i, variant in enumerate(bad_variants):
            ok, verrs = validate_collision_diag(variant, [("x", "X")])
            if ok:
                all_rejected = False
                errs.append(f"variant {i} unexpectedly accepted as valid diagnosis")
        return all_rejected, errs
    det, errs, exc = safe_fault(fi11_fault)
    record("FI11", "任意非零退出码当正确诊断", ctrl_ok, ctrl_errs, det, errs, exc)

    # FI12: values happen to match but source column identity is wrong
    exp_src = {"x": ["t.id"], "X": ["t.amount"]}
    ctrl_val_ok, ctrl_val_errs = validate_identity_evidence(
        ["x", "X"],
        [(1, 9), (2, 2), (3, 13), (4, 6)],
        exp_src,
        ["x", "X"],
        [(1, 9), (2, 2), (3, 13), (4, 6)],
        exp_src,
    )
    def fi12_fault() -> tuple[bool, list[str]]:
        bad_src = {"x": ["t.amount"], "X": ["t.amount"]}
        ok, errs = validate_identity_evidence(
            ["x", "X"],
            [(1, 9), (2, 2), (3, 13), (4, 6)],
            bad_src,
            ["x", "X"],
            [(1, 9), (2, 2), (3, 13), (4, 6)],
            exp_src,
        )
        return (not ok), errs
    det, errs, exc = safe_fault(fi12_fault)
    record("FI12", "值对但列来源错", ctrl_val_ok, ctrl_val_errs, det, errs, exc)

    return fixtures


# ---------------------------------------------------------------------------
# Historical Batch 1A baseline B04 adapter + current classification
# ---------------------------------------------------------------------------


B04_IDS = [
    "B04-01-INLINE",
    "B04-01-MID-VIEW",
    "B04-01-MID-CTAS",
    "B04-01-VIEW",
    "B04-01-CTAS",
    "B04-02-INLINE",
    "B04-02-MID-VIEW",
    "B04-02-MID-CTAS",
    "B04-02-VIEW",
    "B04-02-CTAS",
    "B04-03-INLINE",
    "B04-03-MID-VIEW",
    "B04-03-MID-CTAS",
    "B04-03-VIEW",
    "B04-03-CTAS",
    "B04-03-SELECT-VIEW",
    "B04-03-SELECT-CTAS",
    "B04-04-MID-VIEW",
    "B04-04-MID-CTAS",
    "B04-04-VIEW",
    "B04-04-CTAS",
]

B04_FAMILIES = {
    "B04-01": {
        "source_a": "from t\nselect {x = id, X = amount}\n",
        "binding_cols": ["x", "X"],
        "binding_rows": [(1, 9), (2, 2), (3, 13), (4, 6)],
        "consumer": "aggregate {s = sum X}\n",
        "inline_expected": 30,
        "downstream_expected": 30,
        "diag_pairs": [("x", "X")],
    },
    "B04-02": {
        "source_a": "from t\nselect {X = amount, x = id}\n",
        "binding_cols": ["X", "x"],
        "binding_rows": [(9, 1), (2, 2), (13, 3), (6, 4)],
        "consumer": "aggregate {s = sum x}\n",
        "inline_expected": 10,
        "downstream_expected": 10,
        "diag_pairs": [("X", "x")],
    },
    "B04-03": {
        "source_a": "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}\n",
        "binding_cols": ["id", "amount", "dept", "AMOUNT"],
        "binding_rows": [(1, 9, "A", 18), (2, 2, "A", 4), (3, 13, "B", 26), (4, 6, "B", 12)],
        "consumer": "aggregate {s = sum AMOUNT}\n",
        "inline_expected": 60,
        "downstream_expected": 60,
        "diag_pairs": [("amount", "AMOUNT")],
        "extra_downstream": (
            "from mid\nselect {id, AMOUNT}\n",
            ["id", "AMOUNT"],
            [(1, 18), (2, 4), (3, 26), (4, 12)],
        ),
    },
    "B04-04": {
        "source_a": "from t\nselect {x = id, xx = amount}\n",
        "binding_cols": ["x", "xx"],
        "binding_rows": [(1, 9), (2, 2), (3, 13), (4, 6)],
        "consumer": "aggregate {s = sum xx}\n",
        "inline_expected": 30,
        "downstream_expected": 30,
        "diag_pairs": [],
    },
}

B04_SETUP = (
    "CREATE TABLE t(id INTEGER, amount INTEGER, dept TEXT);"
    "INSERT INTO t VALUES (1, 9, 'A'), (2, 2, 'A'), (3, 13, 'B'), (4, 6, 'B');"
)

B04_BASELINE_METHOD = {
    "B04-01-INLINE": "INLINE",
    "B04-01-MID-VIEW": "MID-VIEW",
    "B04-01-MID-CTAS": "MID-CTAS",
    "B04-01-VIEW": "VIEW",
    "B04-01-CTAS": "CTAS",
    "B04-02-INLINE": "INLINE",
    "B04-02-MID-VIEW": "MID-VIEW",
    "B04-02-MID-CTAS": "MID-CTAS",
    "B04-02-VIEW": "VIEW",
    "B04-02-CTAS": "CTAS",
    "B04-03-INLINE": "INLINE",
    "B04-03-MID-VIEW": "MID-VIEW",
    "B04-03-MID-CTAS": "MID-CTAS",
    "B04-03-VIEW": "VIEW",
    "B04-03-CTAS": "CTAS",
    "B04-03-SELECT-VIEW": "SELECT-VIEW",
    "B04-03-SELECT-CTAS": "SELECT-CTAS",
    "B04-04-MID-VIEW": "MID-VIEW",
    "B04-04-MID-CTAS": "MID-CTAS",
    "B04-04-VIEW": "VIEW",
    "B04-04-CTAS": "CTAS",
}


def classify_historical_cli(path: Path | None, expected_sha: str) -> dict[str, Any]:
    if path is None or not path.exists():
        return {
            "status": "UNAVAILABLE",
            "path": None if path is None else str(path),
            "exists": False,
            "expected_sha256": expected_sha,
            "sha256": None,
        }
    sha = sha256_file(path)
    return {
        "status": "OK" if sha == expected_sha else "HASH_MISMATCH",
        "path": str(path),
        "exists": True,
        "expected_sha256": expected_sha,
        "sha256": sha,
    }


def evaluate_frozen_b04_id_old(cli: Path, case_id: str, family: str, method: str) -> dict[str, Any]:
    """Re-run one frozen B04 case against the historical CLI without schema."""
    fam = B04_FAMILIES[family]
    if method == "INLINE":
        src = fam["source_a"] + fam["consumer"]
        comp = compile_source(cli, src, schema=None)
        if comp["rc"] != 0:
            return {"status": "COMPILE_REJECTED", "comp": comp}
        ex = execute_sql(B04_SETUP, comp["sql"])
        if not ex["ok"]:
            return {"status": "SQL_EXECUTION_ERROR", "comp": comp, "exec": ex}
        if ex["columns"] != ["s"]:
            return {"status": "SHAPE_MISMATCH", "comp": comp, "exec": ex}
        if rows_multiset(ex["rows"]) != rows_multiset([[fam["inline_expected"]]]):
            return {"status": "VALUE_MISMATCH", "comp": comp, "exec": ex}
        return {"status": "MATCH", "comp": comp, "exec": ex}
    if method in ("MID-VIEW", "MID-CTAS"):
        comp = compile_source(cli, fam["source_a"], schema=None)
        if comp["rc"] != 0:
            return {"status": "COMPILE_REJECTED", "comp": comp}
        material = assess_materialized_binding(
            B04_SETUP,
            comp["sql"],
            "VIEW" if method == "MID-VIEW" else "CTAS",
            fam["binding_cols"],
            fam["binding_rows"],
        )
        if not material["ok"]:
            return {
                "status": "COLUMN_IDENTITY_MISMATCH",
                "comp": comp,
                "material": material,
            }
        return {"status": "MATCH", "comp": comp, "material": material}
    # VIEW / CTAS / SELECT-VIEW / SELECT-CTAS: frozen run_materialized_query
    # only materializes A and classifies B's downstream relation; it does not
    # assert A's mid-column identity for these IDs.
    comp_a = compile_source(cli, fam["source_a"], schema=None)
    if comp_a["rc"] != 0:
        return {"status": "COMPILE_REJECTED", "stage": "A", "comp": comp_a}
    if method.startswith("SELECT-"):
        query, exp_cols, exp_rows = fam["extra_downstream"]
    else:
        query, exp_cols, exp_rows = "from mid\n" + fam["consumer"], ["s"], [[fam["downstream_expected"]]]
    comp_b = compile_source(cli, query, schema=None)
    if comp_b["rc"] != 0:
        return {"status": "COMPILE_REJECTED", "stage": "B", "comp": comp_b}
    con = sqlite3.connect(":memory:")
    con.executescript(B04_SETUP)
    try:
        con.execute(("CREATE VIEW mid AS " if method.endswith("VIEW") else "CREATE TABLE mid AS ") + comp_a["sql"])
        cur = con.execute(comp_b["sql"])
        cols = [d[0] for d in cur.description] if cur.description else []
        rows = [list(r) for r in cur.fetchall()]
        ex = {"ok": True, "columns": cols, "rows": rows}
    except Exception as exc:
        ex = {"ok": False, "columns": [], "rows": [], "error": str(exc)}
    finally:
        con.close()
    if not ex["ok"]:
        return {"status": "SQL_EXECUTION_ERROR", "stage": "B", "exec": ex}
    if ex["columns"] != exp_cols:
        return {"status": "SHAPE_MISMATCH", "stage": "B", "exec": ex}
    if rows_multiset(ex["rows"]) != rows_multiset(exp_rows):
        return {"status": "VALUE_MISMATCH", "stage": "B", "exec": ex}
    return {"status": "MATCH", "comp_a": comp_a, "comp_b": comp_b, "exec": ex}


def evaluate_frozen_b04_id_new(cli: Path, case_id: str, family: str, method: str, baseline_kind: str | None) -> dict[str, Any]:
    fam = B04_FAMILIES[family]
    # Historical 14 failures: current contract diagnoses the public output collision.
    if baseline_kind is not None:
        comp = compile_source(cli, fam["source_a"], schema=None)
        ok, errors = validate_collision_diag(comp, fam["diag_pairs"])
        return {
            "status": "DIAGNOSED_TARGET_IDENTIFIER_COLLISION" if ok else "NEW_BEHAVIOR_MISMATCH",
            "comp": comp,
            "diagnostic_ok": ok,
            "diagnostic_errors": errors,
        }
    # Historical passing cases must remain passing with identical values.
    if method == "INLINE":
        src = fam["source_a"] + fam["consumer"]
        comp = compile_source(cli, src, schema=None)
        exec_res = sqlite_exec_result_for(B04_SETUP, comp)
        ok, errors, observed = evaluate_success_result(
            comp, exec_res, ["s"], [(fam["inline_expected"],)]
        )
        return {
            "status": "MATCH" if ok else "NEW_BEHAVIOR_MISMATCH",
            "comp": comp,
            "errors": errors,
            "observed": observed,
        }
    if method in ("MID-VIEW", "MID-CTAS"):
        comp = compile_source(cli, fam["source_a"], schema=None)
        if comp["rc"] != 0:
            return {"status": "NEW_BEHAVIOR_MISMATCH", "comp": comp, "errors": ["unexpected compile rejection"]}
        mat = assess_materialized_binding(
            B04_SETUP,
            comp["sql"],
            "VIEW" if method == "MID-VIEW" else "CTAS",
            fam["binding_cols"],
            fam["binding_rows"],
        )
        return {
            "status": "MATCH" if mat["ok"] else "NEW_BEHAVIOR_MISMATCH",
            "comp": comp,
            "material": mat,
            "errors": mat["errors"],
        }
    comp_a = compile_source(cli, fam["source_a"], schema=None)
    if comp_a["rc"] != 0:
        return {"status": "NEW_BEHAVIOR_MISMATCH", "stage": "A", "comp": comp_a, "errors": ["unexpected compile rejection"]}
    mat = assess_materialized_binding(
        B04_SETUP,
        comp_a["sql"],
        "VIEW" if method.endswith("VIEW") else "CTAS",
        fam["binding_cols"],
        fam["binding_rows"],
    )
    if not mat["ok"]:
        return {"status": "NEW_BEHAVIOR_MISMATCH", "stage": "A-materialize", "material": mat, "errors": mat["errors"]}
    query = "from mid\n" + fam["consumer"]
    comp_b = compile_source(cli, query, schema=None)
    con = sqlite3.connect(":memory:")
    con.executescript(B04_SETUP)
    try:
        con.execute(("CREATE VIEW mid AS " if method.endswith("VIEW") else "CREATE TABLE mid AS ") + comp_a["sql"])
        cur = con.execute(comp_b["sql"]) if comp_b["rc"] == 0 else None
        cols = [d[0] for d in cur.description] if cur is not None and cur.description else []
        rows = [list(r) for r in cur.fetchall()] if cur is not None else []
        exec_res = {"ok": cur is not None, "columns": cols, "rows": rows, "error": None if cur is not None else comp_b.get("stderr")}
    except Exception as exc:
        exec_res = {"ok": False, "columns": [], "rows": [], "error": str(exc)}
    finally:
        con.close()
    ok, errors, observed = evaluate_success_result(
        comp_b, exec_res, ["s"], [(fam["downstream_expected"],)]
    )
    return {
        "status": "MATCH" if ok else "NEW_BEHAVIOR_MISMATCH",
        "comp_b": comp_b,
        "exec": exec_res,
        "observed": observed,
        "errors": errors,
    }


def run_b04_historical(
    current_cli: Path,
    historical_cli: Path | None,
    historical_status: dict[str, Any],
    frozen_baseline: dict[str, Any] | None,
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Re-classify every B04 ID using frozen baseline + old CLI + new CLI."""
    harness_errors: list[str] = []
    baseline_known: dict[str, dict[str, Any]] = {}
    if frozen_baseline is None:
        harness_errors.append("frozen Batch 1A baseline is unavailable/unparseable")
    else:
        for entry in frozen_baseline.get("known_failures", []):
            if entry.get("defect") == "B04":
                baseline_known[entry.get("case_id")] = entry
        if len(baseline_known) != 14:
            harness_errors.append(
                f"frozen baseline B04 known failure count expected 14, got {len(baseline_known)}"
            )
        b04_count = (
            frozen_baseline.get("inventory", {})
            .get("group_counts", {})
            .get("b04")
        )
        if b04_count != 21:
            harness_errors.append(
                f"frozen baseline inventory b04 count expected 21, got {b04_count}"
            )
    missing_from_spec = sorted(set(B04_IDS) - set(B04_BASELINE_METHOD.keys()))
    if missing_from_spec:
        harness_errors.append(
            f"B04 case spec missing IDs: {missing_from_spec}"
        )

    old_ready = historical_cli is not None and historical_status.get("status") == "OK"
    rows: list[dict[str, Any]] = []
    counts: Counter = Counter()
    for cid in B04_IDS:
        family, suffix = cid.split("-", 2)[0] + "-" + cid.split("-", 2)[1], cid.split("-", 2)[2]
        method = B04_BASELINE_METHOD[cid]
        baseline_entry = baseline_known.get(cid)
        baseline_kind = baseline_entry.get("failure_kind") if baseline_entry else None
        rec: dict[str, Any] = {
            "case_id": cid,
            "family": family,
            "method": method,
            "baseline_known_failure": baseline_entry is not None,
            "baseline_failure_kind": baseline_kind,
            "baseline_summary": baseline_entry.get("summary") if baseline_entry else None,
        }
        # Historical CLI reproduction.
        old_res: dict[str, Any] | None = None
        if old_ready:
            try:
                old_res = evaluate_frozen_b04_id_old(historical_cli, cid, family, method)
                old_status = old_res["status"]
                rec["historical_observation"] = old_status
                if baseline_entry is not None:
                    if old_status != baseline_kind:
                        # Our independent adapter must reproduce the frozen failure kind.
                        rec["historical_matches_baseline"] = False
                        rec["historical_error"] = (
                            f"adapter observed {old_status}, frozen baseline records {baseline_kind}"
                        )
                        counts["HARNESS_ERROR"] += 1
                    else:
                        rec["historical_matches_baseline"] = True
                else:
                    if old_status != "MATCH":
                        rec["historical_matches_baseline"] = False
                        rec["historical_error"] = (
                            f"historical CLI failed previously-passing case: {old_status}"
                        )
                        counts["HARNESS_ERROR"] += 1
                    else:
                        rec["historical_matches_baseline"] = True
            except Exception as exc:
                rec["historical_observation"] = "HARNESS_EXCEPTION"
                rec["historical_error"] = f"{type(exc).__name__}: {exc}"
                counts["HARNESS_ERROR"] += 1
        else:
            rec["historical_observation"] = (
                "UNAVAILABLE"
                if historical_status.get("status") == "UNAVAILABLE"
                else historical_status.get("status", "UNAVAILABLE")
            )
            rec["historical_matches_baseline"] = None
            rec["historical_error"] = (
                "historical CLI missing" if historical_status.get("status") == "UNAVAILABLE"
                else f"historical CLI hash mismatch: expected {historical_status.get('expected_sha256')}, got {historical_status.get('sha256')}"
            )

        # Current CLI observation per contractual expectation.
        try:
            new_res = evaluate_frozen_b04_id_new(
                current_cli, cid, family, method, baseline_kind
            )
            rec["current_observation"] = new_res
            current_ok = new_res["status"] in (
                "MATCH",
                "DIAGNOSED_TARGET_IDENTIFIER_COLLISION",
            )
        except Exception as exc:
            rec["current_observation"] = {
                "status": "HARNESS_EXCEPTION",
                "error": f"{type(exc).__name__}: {exc}",
            }
            current_ok = False
            counts["HARNESS_ERROR"] += 1

        # Classification.
        if rec.get("historical_error") and old_ready:
            # Adapter could not reproduce baseline: harness issue, not a product regression.
            cls = "HARNESS_ERROR"
        elif not current_ok:
            if baseline_kind is None or (old_ready and rec.get("historical_observation") == "MATCH"):
                cls = "REGRESSION"
            else:
                cls = "UNRESOLVED"
        elif not old_ready:
            # Current correctness established; historical baseline unavailable.
            cls = "HISTORICAL_BASELINE"
        elif baseline_kind is not None:
            cls = "EXPECTED_REPAIR"
        else:
            cls = "CURRENT_CORRECTNESS"
        rec["classification"] = cls
        counts[cls] += 1
        rows.append(rec)

    # Overall historical availability summary (explicit UNAVAILABLE/HASH_MISMATCH).
    summary = {
        "total_b04_ids": len(rows),
        "baseline_known_failures_b04": len(baseline_known),
        "counts_by_classification": dict(counts),
        "expected_repair": counts.get("EXPECTED_REPAIR", 0),
        "current_correctness": counts.get("CURRENT_CORRECTNESS", 0),
        "regression": counts.get("REGRESSION", 0),
        "unresolved": counts.get("UNRESOLVED", 0),
        "harness_error": counts.get("HARNESS_ERROR", 0) + len(harness_errors),
        "historical_baseline_class": counts.get("HISTORICAL_BASELINE", 0),
        "harness_errors": harness_errors,
    }
    return rows, summary


# ---------------------------------------------------------------------------
# Frozen baseline integrity + report assembly
# ---------------------------------------------------------------------------


def check_frozen_integrity() -> dict[str, Any]:
    info: dict[str, Any] = {
        "snapshot_start": str(SNAPSHOT_START),
        "snapshot_present": SNAPSHOT_START.exists(),
        "frozen_verifier": str(FROZEN_VERIFIER),
        "frozen_baseline": str(FROZEN_BASELINE),
        "files": {},
        "errors": [],
    }
    targets = {
        "scripts/test_sqlite_column_identity.py": FROZEN_VERIFIER,
        "testdata/semantic-contracts/batch1a-known-failures.json": FROZEN_BASELINE,
    }
    current_hashes = {}
    for key, path in targets.items():
        if path.exists():
            h = sha256_file(path)
            current_hashes[key] = h
            info["files"][key] = {"exists": True, "sha256": h}
        else:
            current_hashes[key] = None
            info["files"][key] = {"exists": False, "sha256": None}
            info["errors"].append(f"missing frozen file: {path}")
    if SNAPSHOT_START.exists():
        try:
            snap = json.loads(SNAPSHOT_START.read_text(encoding="utf-8"))
            frozen = snap.get("frozen_batch1a_files", {})
            for key, h in current_hashes.items():
                expected = frozen.get(key)
                # snapshot stores strings or dict records; normalize.
                exp_sha = expected.get("sha256") if isinstance(expected, dict) else expected
                if exp_sha is not None and h != exp_sha:
                    info["errors"].append(
                        f"frozen file changed since snapshot start: {key} expected {exp_sha}, got {h}"
                    )
                info["files"][key]["snapshot_sha256"] = exp_sha
        except Exception as exc:
            info["errors"].append(f"cannot read snapshot start: {exc}")
    return info


def verify_lineage_and_rq(cli: Path) -> list[dict[str, Any]]:
    """Batch 1C section 8: resolve/lineage keep distinct logical fields even
    though SQLite final output is diagnosed as non-representable."""
    checks: list[dict[str, Any]] = []

    # resolve preserves two distinct logical output fields x and X.
    src = "from t\nselect {x = id, X = amount}\n"
    res = run_resolve(cli, src, schema=FIXED_SCHEMA)
    errs: list[str] = []
    obs: dict[str, Any] = {}
    if res["rc"] != 0 or not isinstance(res.get("data"), dict):
        errs.append(f"resolve failed: rc={res['rc']} stderr={res['stderr'][:300]!r}")
    else:
        data = res["data"]
        rel_cols = data.get("relation", {}).get("columns")
        names = [
            c.get("name") for c in rel_cols or [] if isinstance(c, dict)
        ]
        obs["relation_columns"] = names
        if names != ["x", "X"]:
            errs.append(f"resolve relation columns expected ['x','X'], got {names}")
        # Both fields have distinct cids and distinct origins.
        names_by_cid = {}
        for c in data.get("columns", []) or []:
            if isinstance(c, dict) and c.get("name") in ("x", "X"):
                names_by_cid[c["name"]] = {
                    "cid": c.get("id"),
                    "origin_kind": (c.get("origin") or {}).get("kind"),
                }
        obs["column_meta"] = names_by_cid
        if set(names_by_cid.keys()) != {"x", "X"}:
            errs.append(f"resolve column metadata missing x/X: {names_by_cid}")
        elif names_by_cid["x"]["cid"] == names_by_cid["X"]["cid"]:
            errs.append("x and X incorrectly share the same cid")
    checks.append(
        {
            "name": "C01-resolve-distinct-logical-fields",
            "kind": "rq",
            "source": src,
            "ok": not errs,
            "errors": errs,
            "observed": obs,
            "cmd": res.get("cmd"),
            "rc": res.get("rc"),
        }
    )

    # Detailed lineage retains x -> t.id and X -> t.amount with distinct nodes.
    lin = run_lineage(cli, src, schema=FIXED_SCHEMA, detailed=True)
    errs2: list[str] = []
    obs2: dict[str, Any] = {}
    if lin["rc"] != 0 or not isinstance(lin.get("data"), dict):
        errs2.append(f"detailed lineage failed: rc={lin['rc']} stderr={lin['stderr'][:300]!r}")
    else:
        data = lin["data"]
        base = data.get("lineage", data)
        cols = base.get("columns", []) if isinstance(base, dict) else []
        for c in cols:
            if not isinstance(c, dict):
                continue
            nm = c.get("name")
            srcs = [
                s.get("qualified_name")
                for s in (c.get("sources") or [])
                if isinstance(s, dict)
            ]
            obs2[nm] = {
                "cid": c.get("cid"),
                "sources": srcs,
                "is_opaque": c.get("is_opaque"),
                "is_incomplete": c.get("is_incomplete"),
            }
        if obs2.get("x", {}).get("sources") != ["t.id"]:
            errs2.append(f"x lineage expected t.id, got {obs2.get('x')}")
        if obs2.get("X", {}).get("sources") != ["t.amount"]:
            errs2.append(f"X lineage expected t.amount, got {obs2.get('X')}")
        if "x" in obs2 and "X" in obs2 and obs2["x"]["cid"] == obs2["X"]["cid"]:
            errs2.append("detailed lineage x/X share cid")
    checks.append(
        {
            "name": "C01-lineage-detailed-distinct-sources",
            "kind": "lineage",
            "source": src,
            "ok": not errs2,
            "errors": errs2,
            "observed": obs2,
            "cmd": lin.get("cmd"),
            "rc": lin.get("rc"),
        }
    )

    # Aggregate transforms remain explicit in detailed lineage (total -> t.amount).
    src_agg = "from t\nselect {x = id, X = amount}\naggregate {total = sum X}\n"
    lin_agg = run_lineage(cli, src_agg, schema=FIXED_SCHEMA, detailed=True)
    errs3: list[str] = []
    obs3: dict[str, Any] = {}
    if lin_agg["rc"] != 0 or not isinstance(lin_agg.get("data"), dict):
        errs3.append(f"aggregate detailed lineage failed: {lin_agg.get('stderr', '')[:300]!r}")
    else:
        base = lin_agg["data"].get("lineage", lin_agg["data"])
        for c in base.get("columns", []) if isinstance(base, dict) else []:
            if isinstance(c, dict):
                obs3[c.get("name")] = {
                    "sources": [s.get("qualified_name") for s in (c.get("sources") or []) if isinstance(s, dict)],
                    "transforms": c.get("transforms"),
                }
        if obs3.get("total", {}).get("sources") != ["t.amount"]:
            errs3.append(f"total lineage expected t.amount, got {obs3.get('total')}")
        if "aggregated" not in (obs3.get("total", {}).get("transforms") or []):
            errs3.append(f"total lineage missing aggregated transform: {obs3.get('total')}")
    checks.append(
        {
            "name": "C06-lineage-aggregate-transform",
            "kind": "lineage",
            "source": src_agg,
            "ok": not errs3,
            "errors": errs3,
            "observed": obs3,
            "cmd": lin_agg.get("cmd"),
            "rc": lin_agg.get("rc"),
        }
    )
    return checks


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", default=str(DEFAULT_CURRENT_CLI), help="current Batch 1C CLI path")
    parser.add_argument(
        "--historical-cli",
        default=str(DEFAULT_HISTORICAL_CLI),
        help="frozen Batch 1B historical CLI path for baseline negative control",
    )
    parser.add_argument(
        "--historical-sha256",
        default=HISTORICAL_CLI_EXPECTED_SHA256,
        help="expected SHA256 of the frozen historical CLI",
    )
    parser.add_argument(
        "--round1-cli",
        default=str(DEFAULT_ROUND1_CLI),
        help="frozen Round 1 CLI path for Round 2 negative control",
    )
    parser.add_argument(
        "--round1-sha256",
        default=ROUND1_CLI_EXPECTED_SHA256,
        help="expected SHA256 of the frozen Round 1 CLI",
    )
    parser.add_argument("--out", default="", help="write JSON report to this path")
    parser.add_argument(
        "--allow-missing-history",
        action="store_true",
        help="do not fail overall solely because historical baseline CLI is UNAVAILABLE/HASH_MISMATCH",
    )
    parser.add_argument("--skip-fi", action="store_true", help="skip FI01-FI12 (not for final acceptance)")
    args = parser.parse_args(argv)

    started = utc_now()
    current_cli = Path(args.cli)
    historical_cli = Path(args.historical_cli)
    round1_cli = Path(args.round1_cli)
    current_sha = sha256_file(current_cli) if current_cli.exists() else None
    historical_status = classify_historical_cli(
        historical_cli, args.historical_sha256
    )
    if historical_status["status"] != "OK":
        historical_cli_for_run = None
    else:
        historical_cli_for_run = historical_cli

    frozen_baseline = None
    baseline_error = None
    if FROZEN_BASELINE.exists():
        try:
            frozen_baseline = json.loads(FROZEN_BASELINE.read_text(encoding="utf-8"))
        except Exception as exc:
            baseline_error = f"{type(exc).__name__}: {exc}"
    else:
        baseline_error = "frozen baseline file missing"

    harness_errors: list[str] = []
    fixed_cases: list[dict[str, Any]] = []
    mt_cases: list[dict[str, Any]] = []
    fi_cases: list[dict[str, Any]] = []
    b04_rows: list[dict[str, Any]] = []
    b04_summary: dict[str, Any] = {}
    lineage_checks: list[dict[str, Any]] = []
    frozen_integrity = check_frozen_integrity()

    if current_sha is None:
        harness_errors.append(f"current CLI not found: {current_cli}")
    else:
        try:
            fixed_cases = run_fixed(current_cli, historical_cli_for_run)
        except Exception as exc:
            harness_errors.append(
                f"fixed cases crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
        try:
            mt_cases = run_metamorphic(current_cli)
        except Exception as exc:
            harness_errors.append(
                f"metamorphic cases crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
        if not args.skip_fi:
            try:
                fi_cases = run_fault_injection(current_cli)
            except Exception as exc:
                harness_errors.append(
                    f"fault injection crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
                )
        try:
            lineage_checks = verify_lineage_and_rq(current_cli)
        except Exception as exc:
            harness_errors.append(
                f"lineage/RQ checks crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )
        try:
            b04_rows, b04_summary = run_b04_historical(
                current_cli,
                historical_cli_for_run,
                historical_status,
                frozen_baseline,
            )
        except Exception as exc:
            harness_errors.append(
                f"B04 historical baseline adapter crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )

    round2_report: dict[str, Any] | None = None
    if current_sha is not None:
        try:
            import test_batch1c_round2_regressions as r2_module

            round2_report = r2_module.run_round2_suite(
                current_cli, round1_cli, args.round1_sha256
            )
        except Exception as exc:
            harness_errors.append(
                f"Round 2 B01 suite crashed: {type(exc).__name__}: {exc}\n{traceback.format_exc()}"
            )

    # Summaries.
    fixed_failures = [c["id"] for c in fixed_cases if not c.get("ok")]
    mt_failures = [c["id"] for c in mt_cases if not c.get("ok")]
    fi_failures = [c["id"] for c in fi_cases if not c.get("ok")]
    lineage_failures = [c["name"] for c in lineage_checks if not c.get("ok")]
    # Fixed sections include lineage checks as extra; also surface separately.
    fixed_ok = (
        len(fixed_cases) == 25
        and not fixed_failures
        and all(c.get("ok") for c in lineage_checks)
    )
    mt_ok = len(mt_cases) == 12 and not mt_failures
    fi_ok = len(fi_cases) == 12 and not fi_failures
    b04_ok = (
        b04_summary.get("total_b04_ids") == 21
        and b04_summary.get("regression", 1) == 0
        and b04_summary.get("unresolved", 1) == 0
        and b04_summary.get("harness_error", 1) == 0
        and not harness_errors
    )
    historical_ok = historical_status.get("status") == "OK"
    history_ok = historical_ok or args.allow_missing_history
    frozen_ok = not frozen_integrity.get("errors")
    round2_ok = bool(
        round2_report is not None and round2_report.get("summary", {}).get("ok")
    )

    overall_ok = bool(
        current_sha is not None
        and fixed_ok
        and mt_ok
        and fi_ok
        and b04_ok
        and round2_ok
        and history_ok
        and frozen_ok
        and not harness_errors
    )

    finished = utc_now()
    report: dict[str, Any] = {
        "schema_version": 1,
        "kind": "batch1c_sqlite_identifier_identity_acceptance",
        "started_at": started,
        "finished_at": finished,
        "environment": {
            "python": sys.version.split()[0],
            "platform": sys.platform,
            "sqlite_version": sqlite_version(),
        },
        "script": {
            "path": str(Path(__file__).resolve()),
            "sha256": sha256_file(Path(__file__).resolve()),
        },
        "cli": {
            "current": {
                "path": str(current_cli),
                "exists": current_cli.exists(),
                "sha256": current_sha,
            },
            "historical": historical_status,
        },
        "command_template": (
            "<cli> compile -t sql.sqlite --no-signature --error-format json "
            "[--strict-duplicate-aliases] [--schema-json <compact-json>] < source"
        ),
        "frozen_integrity": frozen_integrity,
        "frozen_baseline": {
            "path": str(FROZEN_BASELINE),
            "loaded": frozen_baseline is not None,
            "error": baseline_error,
        },
        "summary": {
            "ok": overall_ok,
            "fixed": {
                "total": len(fixed_cases),
                "passed": sum(1 for c in fixed_cases if c.get("ok")),
                "failed": len(fixed_failures),
                "failures": fixed_failures,
                "lineage_rq_checks_total": len(lineage_checks),
                "lineage_rq_checks_failed": lineage_failures,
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
            "b04_historical": b04_summary,
            "round2": (
                round2_report.get("summary")
                if round2_report is not None
                else {"ok": False, "harness_errors": ["Round 2 suite did not run"]}
            ),
            "harness_errors": harness_errors + list(frozen_integrity.get("errors", [])),
        },
        "fixed_cases": fixed_cases,
        "rq_lineage_section8_checks": lineage_checks,
        "metamorphic_cases": mt_cases,
        "fault_injection_cases": fi_cases,
        "b04_historical_cases": b04_rows,
        "round2": round2_report,
        "limitations": [
            "Open-wildcard tables without a schema only diagnose collisions among names known to the compiler: explicit output names and known fields propagated per physical relation instance (table_id, table_ref_id) through LET/table-declaration export chains, append branches and loop branches. Unreferenced physical columns of an open table remain an explicit Batch 1D static guarantee boundary and are not fabricated.",
            "SQLite folding implemented by the planner follows ASCII case folding (A-Z); non-ASCII characters are intentionally not Unicode-casefolded.",
            "Only SQLite receives the final-output target_identifier_collision diagnostic; other SQL targets keep their existing identifier semantics.",
        ],
    }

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

    r2_fixed = (
        round2_report["summary"]["fixed"] if round2_report is not None else {}
    )
    r2_mt = (
        round2_report["summary"]["metamorphic"] if round2_report is not None else {}
    )
    r2_fi = (
        round2_report["summary"]["fault_injection"] if round2_report is not None else {}
    )
    print(
        "Batch 1C acceptance: current_cli={} sha256={} sqlite={} fixed={}/{} mt={}/{} fi={}/{} b04={} r2_fixed={}/{} r2_mt={}/{} r2_fi={}/{} round1_control={} overall_ok={}".format(
            current_cli,
            current_sha,
            sqlite_version(),
            report["summary"]["fixed"]["passed"],
            report["summary"]["fixed"]["total"],
            report["summary"]["metamorphic"]["passed"],
            report["summary"]["metamorphic"]["total"],
            report["summary"]["fault_injection"]["passed"],
            report["summary"]["fault_injection"]["total"],
            b04_summary.get("counts_by_classification", {}),
            r2_fixed.get("passed", 0),
            r2_fixed.get("total", 0),
            r2_mt.get("passed", 0),
            r2_mt.get("total", 0),
            r2_fi.get("passed", 0),
            r2_fi.get("total", 0),
            (
                round2_report["summary"]["round1_negative_control"]["all_four_forms_expose_bug"]
                if round2_report is not None
                else False
            ),
            overall_ok,
        )
    )
    if harness_errors or frozen_integrity.get("errors"):
        print("harness/frozen errors:")
        for e in harness_errors + list(frozen_integrity.get("errors", [])):
            print(" -", e)
    if fixed_failures:
        print("fixed failures:", fixed_failures)
    if mt_failures:
        print("mt failures:", mt_failures)
    if fi_failures:
        print("fi failures:", fi_failures)
    if lineage_failures:
        print("lineage failures:", lineage_failures)
    if round2_report is not None and not round2_report.get("summary", {}).get("ok"):
        print("round2 summary:", json.dumps(round2_report.get("summary"), ensure_ascii=False))
        for c in (
            round2_report.get("fixed_cases", [])
            + round2_report.get("metamorphic_cases", [])
            + round2_report.get("fault_injection_cases", [])
        ):
            if not c.get("ok"):
                print("round2 failure:", c.get("id"), c.get("errors"))
    return 0 if overall_ok else 1


if __name__ == "__main__":
    sys.exit(main())
