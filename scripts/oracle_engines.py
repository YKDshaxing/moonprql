#!/usr/bin/env python3
"""Live non-SQLite database engine execution Oracle for MoonPRQL (DuckDB + PostgreSQL).

Executes MoonPRQL-compiled SQL (and, for dual-execution cases, prqlc 0.13.14 SQL) against real
pinned DuckDB (isolated in-memory connections per case + temp CSV/JSON/Parquet fixtures) and real
PostgreSQL (isolated per-case rolled-back transactions/temp schemas with UTC timezone and statement
timeout). Never reports a missing engine as passed."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import (  # noqa: E402
    BASELINE_PATH,
    ORACLE_DIR,
    REPO_ROOT,
    compare_result_sets,
    compile_moonprql,
    compile_prqlc,
    load_baseline,
    normalize_expected_value,
    normalize_rows,
    redact_postgres_dsn_secrets,
    resolve_moonprql,
    resolve_prqlc,
    validate_numeric_spec,
    verify_prqlc_version,
)

LIVE_SUITE_PATH = ORACLE_DIR / "06_live_engines.json"
DUCKDB_SCHEMA_PATH = REPO_ROOT / "testdata" / "engine_datasets" / "duckdb.sql"
POSTGRES_SCHEMA_PATH = REPO_ROOT / "testdata" / "engine_datasets" / "postgres.sql"

DEFAULT_MAX_ROWS = 1_000


class PostgresConnectionError(RuntimeError):
    """Safe wrapper for PostgreSQL connection failures that never leaks raw libpq DSN/password text."""


def connect_postgres_safe(
    psycopg_mod: Any,
    dsn: str,
    *,
    context: str,
    autocommit: bool | None = None,
) -> Any:
    try:
        if autocommit is None:
            return psycopg_mod.connect(dsn)
        return psycopg_mod.connect(dsn, autocommit=autocommit)
    except Exception as exc:
        sqlstate = getattr(exc, "sqlstate", None)
        state_suffix = f", sqlstate={sqlstate}" if sqlstate else ""
        raise PostgresConnectionError(
            f"[{context}] PostgreSQL connection failed ({type(exc).__name__}{state_suffix}); "
            "raw connection error details redacted to prevent credential exposure"
        ) from None


def prepare_duckdb_file_fixtures(tmp_dir: Path, duckdb_mod: Any) -> dict[str, str]:
    """Generate deterministic temporary CSV, JSON, and Parquet fixtures for DuckDB read_* tests."""
    csv_path = tmp_dir / "sample.csv"
    csv_path.write_bytes(b"id,name,score\n1,Alice,10.5\n2,Bob,20.0\n3,Carol,15.25\n")

    json_path = tmp_dir / "sample.json"
    json_path.write_bytes(
        b'[{"id": 1, "tag": "alpha", "qty": 3}, {"id": 2, "tag": "beta", "qty": 7}]\n'
    )

    parquet_path = tmp_dir / "sample.parquet"
    con = duckdb_mod.connect(":memory:")
    try:
        con.execute(
            f"COPY (SELECT 10 AS id, 'p1' AS label, 100 AS val "
            f"UNION ALL SELECT 20 AS id, 'p2' AS label, 250 AS val) "
            f"TO '{parquet_path.as_posix()}' (FORMAT PARQUET)"
        )
    finally:
        con.close()

    return {
        "TMPDIR": tmp_dir.as_posix(),
        "CSV_FILE": csv_path.as_posix(),
        "JSON_FILE": json_path.as_posix(),
        "PARQUET_FILE": parquet_path.as_posix(),
    }


def render_prql_template(prql: str, substitutions: dict[str, str]) -> str:
    out = prql
    for k, v in substitutions.items():
        out = out.replace("{" + k + "}", v)
    return out


def execute_duckdb_case(
    duckdb_mod: Any,
    schema_sql: str,
    query_sql: str,
    case_id: str,
    *,
    session_sql: str | None = None,
    max_rows: int = DEFAULT_MAX_ROWS,
) -> tuple[list[str], list[tuple[Any, ...]]]:
    con = duckdb_mod.connect(":memory:")
    try:
        con.execute("SET TimeZone = 'UTC'")
        con.execute(schema_sql)
        if session_sql:
            con.execute(session_sql)
        rel = con.execute(query_sql)
        cols = [d[0] for d in (rel.description or [])]
        rows = rel.fetchmany(max_rows + 1)
        if len(rows) > max_rows:
            raise RuntimeError(f"[{case_id}] DuckDB result exceeded max row limit ({max_rows})")
        return cols, normalize_rows(rows)
    finally:
        con.close()


def execute_postgres_case(
    psycopg_mod: Any,
    dsn: str,
    schema_sql: str,
    query_sql: str,
    case_id: str,
    *,
    session_sql: str | None = None,
    max_rows: int = DEFAULT_MAX_ROWS,
) -> tuple[list[str], list[tuple[Any, ...]]]:
    with connect_postgres_safe(psycopg_mod, dsn, context=case_id, autocommit=False) as conn:
        try:
            with conn.cursor() as cur:
                cur.execute("SET LOCAL TIME ZONE 'UTC'")
                cur.execute("SET LOCAL statement_timeout = '5000'")
                cur.execute("CREATE TEMP TABLE _mp_probe (k INT)")
                cur.execute("DROP TABLE _mp_probe")
                cur.execute("SET LOCAL search_path TO pg_temp")
                cur.execute(schema_sql)
                if session_sql:
                    cur.execute(session_sql)
                cur.execute(query_sql)
                cols = [d.name for d in (cur.description or [])]
                rows = cur.fetchmany(max_rows + 1)
                if len(rows) > max_rows:
                    raise RuntimeError(
                        f"[{case_id}] PostgreSQL result exceeded max row limit ({max_rows})"
                    )
                return cols, normalize_rows(rows)
        finally:
            conn.rollback()


def run_engine_suite(
    engine: str,
    cases: list[dict[str, Any]],
    moonprql_bin: Path,
    prqlc_bin: Path | None,
    *,
    duckdb_mod: Any = None,
    psycopg_mod: Any = None,
    postgres_dsn: str | None = None,
) -> tuple[int, list[str], str, dict[str, int]]:
    dialect = "sql.duckdb" if engine == "duckdb" else "sql.postgres"
    schema_sql = (
        DUCKDB_SCHEMA_PATH.read_text(encoding="utf-8")
        if engine == "duckdb"
        else POSTGRES_SCHEMA_PATH.read_text(encoding="utf-8")
    )
    failures: list[str] = []
    passed = 0
    dual_passed = 0
    assert_passed = 0
    engine_ver = "unknown"

    with tempfile.TemporaryDirectory(prefix=f"moonprql_{engine}_fixtures_") as td:
        substitutions: dict[str, str] = {}
        if engine == "duckdb":
            con = duckdb_mod.connect(":memory:")
            try:
                engine_ver = f"duckdb {con.execute('SELECT version()').fetchone()[0]}"
            finally:
                con.close()
            substitutions = prepare_duckdb_file_fixtures(Path(td), duckdb_mod)
        else:
            assert postgres_dsn is not None
            try:
                with connect_postgres_safe(psycopg_mod, postgres_dsn, context="postgres:connect") as conn:
                    with conn.cursor() as cur:
                        cur.execute("SELECT version()")
                        engine_ver = str(cur.fetchone()[0]).split(",")[0]
            except PostgresConnectionError as exc:
                failures.append(str(exc))
                return 0, failures, "unavailable", {"dual_passed": 0, "assert_passed": 0, "total_passed": 0}
            except Exception as exc:
                failures.append(
                    f"[postgres:version] {redact_postgres_dsn_secrets(str(exc), postgres_dsn)}"
                )
                return 0, failures, "unavailable", {"dual_passed": 0, "assert_passed": 0, "total_passed": 0}

        for case in cases:
            cid = case["id"]
            mode = case.get("mode", "dual")
            ordered = bool(case.get("ordered", True))
            check_names = bool(case.get("check_column_names", True))
            session_sql = case.get("session_sql")
            prql = render_prql_template(case["prql"], substitutions)
            try:
                numeric_mode = validate_numeric_spec(case)
            except ValueError as exc:
                failures.append(f"[{cid}] {exc}")
                continue

            rc_m, sql_m, err_m = compile_moonprql(moonprql_bin, prql, dialect)
            if rc_m != 0:
                failures.append(f"[{cid}] moonprql compile failed on {dialect} (rc={rc_m}): {err_m.strip()}")
                continue

            try:
                if engine == "duckdb":
                    cols_m, rows_m = execute_duckdb_case(
                        duckdb_mod, schema_sql, sql_m, f"{cid}:moonprql", session_sql=session_sql
                    )
                else:
                    cols_m, rows_m = execute_postgres_case(
                        psycopg_mod,
                        postgres_dsn,
                        schema_sql,
                        sql_m,
                        f"{cid}:moonprql",
                        session_sql=session_sql,
                    )
            except Exception as exc:
                safe_err = redact_postgres_dsn_secrets(str(exc), postgres_dsn)
                failures.append(f"[{cid}] moonprql {engine} exec failed: {safe_err}\nSQL:\n{sql_m}")
                continue

            if mode == "dual":
                if prqlc_bin is None:
                    failures.append(f"[{cid}] dual mode requires --prqlc binary")
                    continue
                rc_p, sql_p, err_p = compile_prqlc(prqlc_bin, prql, dialect)
                if rc_p != 0:
                    failures.append(f"[{cid}] prqlc compile failed on {dialect} (rc={rc_p}): {err_p.strip()}")
                    continue
                try:
                    if engine == "duckdb":
                        cols_p, rows_p = execute_duckdb_case(
                            duckdb_mod, schema_sql, sql_p, f"{cid}:prqlc", session_sql=session_sql
                        )
                    else:
                        cols_p, rows_p = execute_postgres_case(
                            psycopg_mod,
                            postgres_dsn,
                            schema_sql,
                            sql_p,
                            f"{cid}:prqlc",
                            session_sql=session_sql,
                        )
                except Exception as exc:
                    safe_err = redact_postgres_dsn_secrets(str(exc), postgres_dsn)
                    failures.append(f"[{cid}] prqlc {engine} exec failed: {safe_err}\nSQL:\n{sql_p}")
                    continue

                diff = compare_result_sets(
                    cid, cols_m, rows_m, cols_p, rows_p, ordered, check_names, numeric_mode=numeric_mode
                )
                if diff is not None:
                    failures.append(
                        f"[{cid}] {engine} dual mismatch: {diff}\n"
                        f"--- moonprql SQL ---\n{sql_m}\n--- prqlc SQL ---\n{sql_p}"
                    )
                    continue
            elif mode == "assert":
                expected_cols = case.get("expected_columns", cols_m)
                expected_rows = [
                    tuple(normalize_expected_value(v) for v in r) for r in case["expected_rows"]
                ]
                diff = compare_result_sets(
                    cid,
                    cols_m,
                    rows_m,
                    expected_cols,
                    expected_rows,
                    ordered,
                    "expected_columns" in case,
                    numeric_mode=numeric_mode,
                    rhs_label="expected",
                )
                if diff is not None:
                    failures.append(f"[{cid}] {engine} assert mismatch: {diff}\nSQL:\n{sql_m}")
                    continue
            else:
                failures.append(f"[{cid}] unknown live-engine case mode: {mode!r}")
                continue

            passed += 1
            if mode == "dual":
                dual_passed += 1
            else:
                assert_passed += 1

    return (
        passed,
        failures,
        engine_ver,
        {"dual_passed": dual_passed, "assert_passed": assert_passed, "total_passed": passed},
    )


def evaluate_engine_thresholds(
    engine: str,
    *,
    passed: int,
    dual_passed: int,
    assert_passed: int,
    total: int,
    min_total: int,
    min_dual: int,
    eng_fails: list[str],
    version: str,
    failures: list[str],
) -> dict[str, Any]:
    if passed < min_total:
        failures.append(f"[{engine}] passed count ({passed}) < required minimum ({min_total})")
    if dual_passed < min_dual:
        failures.append(
            f"[{engine}] dual-execution passed count ({dual_passed}) < required minimum ({min_dual})"
        )
    ok = not eng_fails and passed >= min_total and dual_passed >= min_dual
    return {
        "status": "passed" if ok else "failed",
        "version": version,
        "passed": passed,
        "total_passed": passed,
        "dual_passed": dual_passed,
        "assert_passed": assert_passed,
        "total": total,
        "threshold": min_total,
        "dual_threshold": min_dual,
    }


def parse_engine_list(raw: str, flag_name: str, *, allow_empty: bool = False) -> list[str]:
    if not raw.strip():
        if allow_empty:
            return []
        raise ValueError(f"{flag_name} must not be empty (supported: duckdb, postgres)")
    parts = [item.strip() for item in raw.split(",")]
    if any(not p for p in parts):
        raise ValueError(f"{flag_name} contains an empty engine entry in {raw!r}")
    seen: set[str] = set()
    for p in parts:
        if p in seen:
            raise ValueError(f"{flag_name} contains duplicate engine {p!r} in {raw!r}")
        seen.add(p)
    return parts


def validate_engine_selection(
    requested: list[str],
    required: set[str],
    *,
    min_by_engine: dict[str, int] | None = None,
    min_dual_by_engine: dict[str, int] | None = None,
) -> None:
    if not requested:
        raise ValueError("At least one engine must be specified via --engines (supported: duckdb, postgres)")
    if len(set(requested)) != len(requested):
        raise ValueError(f"Duplicate engine(s) in --engines: {requested}")
    for e in [*requested, *required]:
        if e not in ("duckdb", "postgres"):
            raise ValueError(f"Unsupported engine: {e!r}")
    unrequested_required = sorted(required - set(requested))
    if unrequested_required:
        raise ValueError(
            f"Required engine(s) {unrequested_required} were omitted from --engines ({requested}); "
            "cannot satisfy --require-engines when required engines are not requested."
        )
    if min_by_engine is not None:
        for eng, min_val in min_by_engine.items():
            if min_val < 0:
                raise ValueError(f"Minimum case count for {eng!r} must be >= 0, got {min_val}")
            if eng in required and min_val < 1:
                raise ValueError(
                    f"Required engine {eng!r} must require >= 1 passing case (got --min-{eng}={min_val}); "
                    "cannot satisfy --require-engines with zero executed cases."
                )
    if min_dual_by_engine is not None:
        for eng, min_dual in min_dual_by_engine.items():
            if min_dual < 0:
                raise ValueError(f"Minimum dual-execution count for {eng!r} must be >= 0, got {min_dual}")
            if eng in required and min_dual < 1:
                raise ValueError(
                    f"Required engine {eng!r} must require >= 1 dual-execution case (got --min-{eng}-dual={min_dual}); "
                    "cannot satisfy --require-engines with zero dual-execution coverage."
                )


def evaluate_required_engine_gate(
    engine_results: dict[str, dict[str, Any]],
    required: set[str],
    failures: list[str],
) -> None:
    for req_eng in sorted(required):
        info = engine_results.get(req_eng, {})
        st = info.get("status")
        req_passed = int(info.get("passed", 0))
        if st != "passed" or req_passed < 1:
            msg = (
                f"[{req_eng}] REQUIRED engine did not pass >= 1 executed case "
                f"(status={st!r}, passed={req_passed})"
            )
            if msg not in failures:
                failures.append(msg)


def run_self_test() -> int:
    """Verify live-engine suite schema integrity and fail-closed --require-engines gate."""
    doc = json.loads(LIVE_SUITE_PATH.read_text(encoding="utf-8"))
    assert doc.get("suite") == "live_engines"
    cases = doc["cases"]
    seen: set[str] = set()
    by_engine: dict[str, int] = {"duckdb": 0, "postgres": 0}
    dual_by_engine: dict[str, int] = {"duckdb": 0, "postgres": 0}
    for c in cases:
        cid = c["id"]
        assert cid not in seen, f"duplicate live-engine case id: {cid}"
        seen.add(cid)
        eng = c["engine"]
        assert eng in by_engine, f"invalid engine {eng!r} in {cid}"
        by_engine[eng] += 1
        validate_numeric_spec(c)
        mode = c.get("mode", "dual")
        assert mode in ("dual", "assert")
        if mode == "dual":
            dual_by_engine[eng] += 1
        if mode == "assert":
            assert isinstance(c.get("expected_rows"), list)

    baseline = load_baseline(BASELINE_PATH)["oracle"]
    assert by_engine["duckdb"] >= int(baseline["min_duckdb_live"]), by_engine
    assert by_engine["postgres"] >= int(baseline["min_postgres_live"]), by_engine
    assert dual_by_engine["duckdb"] >= int(baseline["min_duckdb_dual"]), dual_by_engine
    assert dual_by_engine["postgres"] >= int(baseline["min_postgres_dual"]), dual_by_engine

    # Negative gate check 0: replacing dual cases with assert-only cases MUST fail the dual-coverage gate!
    dual_gate_fails: list[str] = []
    assert_only_res = evaluate_engine_thresholds(
        "duckdb",
        passed=64,
        dual_passed=0,
        assert_passed=64,
        total=64,
        min_total=60,
        min_dual=int(baseline["min_duckdb_dual"]),
        eng_fails=[],
        version="duckdb stub",
        failures=dual_gate_fails,
    )
    assert assert_only_res["status"] == "failed" and len(dual_gate_fails) == 1, (assert_only_res, dual_gate_fails)
    assert "dual-execution passed count (0)" in dual_gate_fails[0], dual_gate_fails

    try:
        validate_engine_selection(
            ["duckdb"],
            {"duckdb"},
            min_by_engine={"duckdb": 1, "postgres": 60},
            min_dual_by_engine={"duckdb": 0, "postgres": 52},
        )
        raise AssertionError("expected ValueError for required engine with min-dual=0")
    except ValueError as exc:
        assert "dual-execution" in str(exc)

    # Negative gate check 1: `--engines "" --require-engines postgres` MUST fail closed!
    try:
        validate_engine_selection([], {"postgres"})
        raise AssertionError("expected ValueError for required engine omitted from requested")
    except ValueError as exc:
        assert "postgres" in str(exc)

    # Negative gate check 2: required engine with --min-duckdb 0 MUST fail closed!
    try:
        validate_engine_selection(["duckdb"], {"duckdb"}, min_by_engine={"duckdb": 0, "postgres": 60})
        raise AssertionError("expected ValueError for required engine with min=0")
    except ValueError as exc:
        assert "duckdb" in str(exc) and ">= 1" in str(exc)

    # Negative gate check 3: empty `,` / duplicate `duckdb,duckdb` engine lists MUST fail closed!
    for bad_raw in ("", ",", "duckdb,", ",postgres", "duckdb,duckdb"):
        try:
            parse_engine_list(bad_raw, "--engines", allow_empty=False)
            raise AssertionError(f"expected ValueError for --engines {bad_raw!r}")
        except ValueError:
            pass
    for bad_req in (",", "duckdb,", "duckdb,duckdb"):
        try:
            parse_engine_list(bad_req, "--require-engines", allow_empty=True)
            raise AssertionError(f"expected ValueError for --require-engines {bad_req!r}")
        except ValueError:
            pass
    import subprocess

    for bad_argv in (["--engines", ","], ["--engines", "duckdb,duckdb"], ["--engines", ""]):
        res_bad = subprocess.run(
            [sys.executable, str(Path(__file__).resolve()), *bad_argv],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_bad.returncode != 0, f"expected non-zero exit for {bad_argv}, got {res_bad.returncode}"

    # Negative gate check 4: required engine with 0 passed cases in final gate MUST fail closed!
    gate_failures: list[str] = []
    evaluate_required_engine_gate(
        {"duckdb": {"status": "passed", "passed": 0, "total": 0}},
        {"duckdb"},
        gate_failures,
    )
    assert len(gate_failures) == 1 and "passed=0" in gate_failures[0], gate_failures

    res = subprocess.run(
        [sys.executable, str(Path(__file__).resolve()), "--engines", "", "--require-engines", "postgres"],
        capture_output=True,
        text=True,
        check=False,
    )
    assert res.returncode != 0, f"expected non-zero exit when required engine omitted, got {res.returncode}"
    assert "postgres" in (res.stderr + res.stdout).lower(), (res.stdout, res.stderr)

    # Subprocess negative check: empty suite + `--engines duckdb --require-engines duckdb --min-duckdb 0`
    with tempfile.TemporaryDirectory(prefix="moonprql_eng_st_") as td:
        empty_suite = Path(td) / "empty_suite.json"
        empty_suite.write_text('{"suite": "live_engines", "cases": []}\n', encoding="utf-8")
        res_zero = subprocess.run(
            [
                sys.executable,
                str(Path(__file__).resolve()),
                "--suite-file",
                str(empty_suite),
                "--engines",
                "duckdb",
                "--require-engines",
                "duckdb",
                "--min-duckdb",
                "0",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_zero.returncode != 0, (
            f"expected non-zero exit for required engine with --min-duckdb 0 & empty suite, got {res_zero.returncode}"
        )
        assert "duckdb" in (res_zero.stderr + res_zero.stdout).lower(), (res_zero.stdout, res_zero.stderr)

    # Negative gate check 5: PostgreSQL connection failures with invalid % escape & quoted space password
    # MUST produce a safe redacted diagnostic and NEVER leak credentials!
    bad_dsns = [
        ("my%ZZsecret_99", "postgresql://tester:my%ZZsecret_99@127.0.0.1:1/nonexistent"),
        ("my secret pass 123", "host=127.0.0.1 port=notaport dbname=nonexistent user=tester password='my secret pass 123'"),
        ("my secret pass 456", "host=127.0.0.1 unknown_param=1 dbname=nonexistent user=tester password='my secret pass 456'"),
    ]

    class _FakePsycopg:
        def __init__(self, leak_text: str) -> None:
            self._leak = leak_text

        def connect(self, _dsn: str, **_kw: Any) -> Any:
            raise RuntimeError(self._leak)

    for raw_secret, bad_dsn in bad_dsns:
        fake_pg = _FakePsycopg(f'libpq error: invalid token "{raw_secret}" in {bad_dsn}')
        passed_pg, fails_pg, ver_pg, _counts_pg = run_engine_suite(
            "postgres",
            [],
            Path("moonprql"),
            None,
            psycopg_mod=fake_pg,
            postgres_dsn=bad_dsn,
        )
        assert passed_pg == 0 and ver_pg == "unavailable" and len(fails_pg) == 1, (passed_pg, fails_pg, ver_pg)
        for token in (raw_secret, "secret", "pass 123", "pass 456", bad_dsn):
            assert token not in fails_pg[0], f"secret token {token!r} leaked in postgres connect failure: {fails_pg[0]!r}"
        scrubbed = redact_postgres_dsn_secrets(f'libpq error: invalid token "{raw_secret}"', bad_dsn)
        assert raw_secret not in scrubbed and "secret" not in scrubbed, scrubbed

    # If real psycopg is available locally, test real libpq error boundary end-to-end (in-proc AND CLI subprocess + JSON)!
    try:
        import psycopg as _real_psycopg  # type: ignore
    except ImportError:
        _real_psycopg = None
    if _real_psycopg is not None:
        with tempfile.TemporaryDirectory(prefix="moonprql_pg_redact_") as pg_td:
            pg_td_p = Path(pg_td)
            fake_mp = pg_td_p / ("fake_mp.bat" if os.name == "nt" else "fake_mp.sh")
            fake_pr = pg_td_p / ("fake_pr.bat" if os.name == "nt" else "fake_pr.sh")
            if os.name == "nt":
                fake_mp.write_text("@echo off\necho moonprql 0.3.0\n", encoding="utf-8")
                fake_pr.write_text("@echo off\necho prqlc 0.13.14\n", encoding="utf-8")
            else:
                fake_mp.write_text("#!/bin/sh\necho 'moonprql 0.3.0'\n", encoding="utf-8")
                fake_pr.write_text("#!/bin/sh\necho 'prqlc 0.13.14'\n", encoding="utf-8")
                fake_mp.chmod(0o755)
                fake_pr.chmod(0o755)
            for idx_b, (raw_secret, bad_dsn) in enumerate(bad_dsns):
                passed_pg, fails_pg, ver_pg, _counts_pg = run_engine_suite(
                    "postgres",
                    [],
                    Path("moonprql"),
                    None,
                    psycopg_mod=_real_psycopg,
                    postgres_dsn=bad_dsn,
                )
                assert passed_pg == 0 and ver_pg == "unavailable" and len(fails_pg) == 1
                for token in (raw_secret, "secret", "pass 123", "pass 456", bad_dsn):
                    assert token not in fails_pg[0], f"real libpq leaked {token!r}: {fails_pg[0]!r}"
                rep_f = pg_td_p / f"pg_err_{idx_b}.json"
                sub_env = dict(os.environ)
                sub_env["MOONPRQL_POSTGRES_DSN"] = bad_dsn
                res_pg = subprocess.run(
                    [
                        sys.executable,
                        str(Path(__file__).resolve()),
                        "--moonprql",
                        str(fake_mp),
                        "--prqlc",
                        str(fake_pr),
                        "--engines",
                        "postgres",
                        "--require-engines",
                        "postgres",
                        "--json-report",
                        str(rep_f),
                    ],
                    env=sub_env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                assert res_pg.returncode != 0, f"expected failure for bad PG DSN #{idx_b}"
                assert rep_f.is_file(), f"expected JSON report for bad PG DSN #{idx_b}"
                rep_text = rep_f.read_text(encoding="utf-8")
                rep_doc = json.loads(rep_text)
                assert rep_doc["ok"] is False and rep_doc["engines"]["postgres"]["status"] == "failed", rep_doc
                blob = res_pg.stdout + "\n" + res_pg.stderr + "\n" + rep_text
                for token in (raw_secret, "secret", "pass 123", "pass 456", bad_dsn):
                    assert token not in blob, f"CLI/JSON leaked {token!r} for bad PG DSN #{idx_b}: {blob!r}"

    # End-to-end subprocess negative check: assert-only suite MUST fail min-duckdb-dual even when total passes!
    try:
        import duckdb as _real_duckdb  # noqa: F401  # type: ignore
    except ImportError:
        _real_duckdb = None
    if _real_duckdb is not None:
        with tempfile.TemporaryDirectory(prefix="moonprql_dual_gate_") as dg_td:
            dg_p = Path(dg_td)
            assert_suite = dg_p / "assert_only.json"
            assert_suite.write_text(
                json.dumps(
                    {
                        "suite": "live_engines",
                        "cases": [
                            {
                                "id": "duck_assert_only_1",
                                "engine": "duckdb",
                                "mode": "assert",
                                "prql": "from employees | select { id }",
                                "expected_columns": ["k"],
                                "expected_rows": [[1]],
                            }
                        ],
                    }
                )
                + "\n",
                encoding="utf-8",
            )
            fake_mp_dg = dg_p / ("fake_mp.bat" if os.name == "nt" else "fake_mp.sh")
            fake_pr_dg = dg_p / ("fake_pr.bat" if os.name == "nt" else "fake_pr.sh")
            if os.name == "nt":
                fake_mp_dg.write_text("@echo off\necho SELECT 1 AS k\n", encoding="utf-8")
                fake_pr_dg.write_text("@echo off\necho prqlc 0.13.14\n", encoding="utf-8")
            else:
                fake_mp_dg.write_text("#!/bin/sh\necho 'SELECT 1 AS k'\n", encoding="utf-8")
                fake_pr_dg.write_text("#!/bin/sh\necho 'prqlc 0.13.14'\n", encoding="utf-8")
                fake_mp_dg.chmod(0o755)
                fake_pr_dg.chmod(0o755)
            dg_rep = dg_p / "dg_rep.json"
            res_dg = subprocess.run(
                [
                    sys.executable,
                    str(Path(__file__).resolve()),
                    "--suite-file",
                    str(assert_suite),
                    "--moonprql",
                    str(fake_mp_dg),
                    "--prqlc",
                    str(fake_pr_dg),
                    "--engines",
                    "duckdb",
                    "--require-engines",
                    "duckdb",
                    "--min-duckdb",
                    "1",
                    "--min-duckdb-dual",
                    "1",
                    "--json-report",
                    str(dg_rep),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            assert res_dg.returncode != 0, (res_dg.returncode, res_dg.stdout, res_dg.stderr)
            dg_doc = json.loads(dg_rep.read_text(encoding="utf-8"))
            assert dg_doc["ok"] is False and dg_doc["engines"]["duckdb"]["dual_passed"] == 0, dg_doc
            assert dg_doc["engines"]["duckdb"]["assert_passed"] == 1, dg_doc

    print(
        f"ALL ORACLE_ENGINES SELF-TESTS PASSED "
        f"(duckdb={by_engine['duckdb']} [{dual_by_engine['duckdb']} dual], "
        f"postgres={by_engine['postgres']} [{dual_by_engine['postgres']} dual], "
        f"fail-closed --require-engines, dual-coverage & redacted PG connect gates verified)!"
    )
    return 0


def main() -> int:
    baseline = load_baseline(BASELINE_PATH)
    oracle_cfg = baseline["oracle"]

    parser = argparse.ArgumentParser(
        description="Run live DuckDB and PostgreSQL execution Oracle suites for MoonPRQL."
    )
    parser.add_argument("--moonprql", default=None, help="Path to release moonprql CLI binary.")
    parser.add_argument("--prqlc", default=None, help="Path to official prqlc 0.13.14 binary.")
    parser.add_argument("--suite-file", type=Path, default=LIVE_SUITE_PATH)
    parser.add_argument(
        "--engines",
        default="duckdb,postgres",
        help="Comma-separated engines to attempt: duckdb,postgres",
    )
    parser.add_argument(
        "--require-engines",
        default="",
        help="Comma-separated engines that MUST be available and meet baseline minimums (fail-closed).",
    )
    parser.add_argument(
        "--postgres-dsn",
        default=None,
        help="PostgreSQL DSN (falls back to MOONPRQL_POSTGRES_DSN env var).",
    )
    parser.add_argument("--min-duckdb", type=int, default=int(oracle_cfg["min_duckdb_live"]))
    parser.add_argument("--min-duckdb-dual", type=int, default=int(oracle_cfg.get("min_duckdb_dual", 52)))
    parser.add_argument("--min-postgres", type=int, default=int(oracle_cfg["min_postgres_live"]))
    parser.add_argument("--min-postgres-dual", type=int, default=int(oracle_cfg.get("min_postgres_dual", 52)))
    parser.add_argument("--json-report", type=Path, default=None)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    try:
        requested = parse_engine_list(args.engines, "--engines", allow_empty=False)
        required = set(parse_engine_list(args.require_engines, "--require-engines", allow_empty=True))
        validate_engine_selection(
            requested,
            required,
            min_by_engine={"duckdb": args.min_duckdb, "postgres": args.min_postgres},
            min_dual_by_engine={"duckdb": args.min_duckdb_dual, "postgres": args.min_postgres_dual},
        )
    except ValueError as exc:
        parser.error(str(exc))

    moonprql_bin = resolve_moonprql(args.moonprql)
    prqlc_bin = resolve_prqlc(args.prqlc)
    prqlc_ver = verify_prqlc_version(prqlc_bin)

    suite_doc = json.loads(args.suite_file.read_text(encoding="utf-8"))
    all_cases = suite_doc["cases"]
    seen_ids: set[str] = set()
    failures: list[str] = []
    for c in all_cases:
        if c["id"] in seen_ids:
            failures.append(f"[{c['id']}] duplicate live-engine case id")
        seen_ids.add(c["id"])

    engine_results: dict[str, dict[str, Any]] = {}

    if "duckdb" in requested:
        duck_cases = [c for c in all_cases if c.get("engine") == "duckdb"]
        try:
            import duckdb  # type: ignore
        except ImportError:
            msg = "Python `duckdb` package is not installed; DuckDB live suite skipped"
            engine_results["duckdb"] = {"status": "skipped", "passed": 0, "total": len(duck_cases), "reason": msg}
            if "duckdb" in required:
                failures.append(f"[duckdb] REQUIRED engine unavailable: {msg}")
        else:
            passed, eng_fails, ver, counts_d = run_engine_suite(
                "duckdb", duck_cases, moonprql_bin, prqlc_bin, duckdb_mod=duckdb
            )
            failures.extend(eng_fails)
            min_duckdb_eff = max(args.min_duckdb, 1) if "duckdb" in required else args.min_duckdb
            min_duckdb_dual_eff = max(args.min_duckdb_dual, 1) if "duckdb" in required else args.min_duckdb_dual
            engine_results["duckdb"] = evaluate_engine_thresholds(
                "duckdb",
                passed=passed,
                dual_passed=counts_d["dual_passed"],
                assert_passed=counts_d["assert_passed"],
                total=len(duck_cases),
                min_total=min_duckdb_eff,
                min_dual=min_duckdb_dual_eff,
                eng_fails=eng_fails,
                version=ver,
                failures=failures,
            )

    if "postgres" in requested:
        pg_cases = [c for c in all_cases if c.get("engine") == "postgres"]
        dsn = args.postgres_dsn or os.environ.get("MOONPRQL_POSTGRES_DSN")
        try:
            import psycopg  # type: ignore
        except ImportError:
            psycopg = None  # type: ignore
        if psycopg is None or not dsn:
            reason = (
                "Python `psycopg` package not installed"
                if psycopg is None
                else "No --postgres-dsn / MOONPRQL_POSTGRES_DSN configured"
            )
            engine_results["postgres"] = {
                "status": "skipped",
                "passed": 0,
                "total": len(pg_cases),
                "reason": reason,
            }
            if "postgres" in required:
                failures.append(f"[postgres] REQUIRED engine unavailable: {reason}")
        else:
            passed, eng_fails, ver, counts_p = run_engine_suite(
                "postgres",
                pg_cases,
                moonprql_bin,
                prqlc_bin,
                psycopg_mod=psycopg,
                postgres_dsn=dsn,
            )
            failures.extend(eng_fails)
            min_postgres_eff = max(args.min_postgres, 1) if "postgres" in required else args.min_postgres
            min_postgres_dual_eff = max(args.min_postgres_dual, 1) if "postgres" in required else args.min_postgres_dual
            engine_results["postgres"] = evaluate_engine_thresholds(
                "postgres",
                passed=passed,
                dual_passed=counts_p["dual_passed"],
                assert_passed=counts_p["assert_passed"],
                total=len(pg_cases),
                min_total=min_postgres_eff,
                min_dual=min_postgres_dual_eff,
                eng_fails=eng_fails,
                version=ver,
                failures=failures,
            )

    evaluate_required_engine_gate(engine_results, required, failures)

    print(f"=== Live Engine Oracle Summary (prqlc={prqlc_ver}) ===")
    for eng, info in engine_results.items():
        if info["status"] == "skipped":
            print(f"  {eng:10s}: SKIPPED ({info['reason']})")
        else:
            print(
                f"  {eng:10s}: {info['passed']}/{info['total']} passed "
                f"({info.get('dual_passed', 0)} dual + {info.get('assert_passed', 0)} assert, "
                f"threshold >= {info['threshold']} total / >= {info.get('dual_threshold', 0)} dual, "
                f"engine={info.get('version')})"
            )
    print(f"  Failures  : {len(failures)}")

    report = {
        "kind": "oracle_live_engines_report",
        "ok": len(failures) == 0,
        "prqlc_version": prqlc_ver,
        "engines": engine_results,
        "failures": failures,
    }
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))

    if failures:
        print("\nFAILURES:", file=sys.stderr)
        for item in failures[:25]:
            print(f"  - {item}", file=sys.stderr)
        if len(failures) > 25:
            print(f"  ... and {len(failures) - 25} more failures", file=sys.stderr)
        return 1

    print("ALL REQUESTED LIVE ENGINE ORACLE TESTS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
