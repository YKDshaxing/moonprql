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
    resolve_moonprql,
    resolve_prqlc,
    validate_numeric_spec,
    verify_prqlc_version,
)

LIVE_SUITE_PATH = ORACLE_DIR / "06_live_engines.json"
DUCKDB_SCHEMA_PATH = REPO_ROOT / "testdata" / "engine_datasets" / "duckdb.sql"
POSTGRES_SCHEMA_PATH = REPO_ROOT / "testdata" / "engine_datasets" / "postgres.sql"

DEFAULT_MAX_ROWS = 1_000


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
    with psycopg_mod.connect(dsn, autocommit=False) as conn:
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
) -> tuple[int, list[str], str]:
    dialect = "sql.duckdb" if engine == "duckdb" else "sql.postgres"
    schema_sql = (
        DUCKDB_SCHEMA_PATH.read_text(encoding="utf-8")
        if engine == "duckdb"
        else POSTGRES_SCHEMA_PATH.read_text(encoding="utf-8")
    )
    failures: list[str] = []
    passed = 0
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
            with psycopg_mod.connect(postgres_dsn) as conn:
                with conn.cursor() as cur:
                    cur.execute("SELECT version()")
                    engine_ver = str(cur.fetchone()[0]).split(",")[0]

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
                failures.append(f"[{cid}] moonprql {engine} exec failed: {exc}\nSQL:\n{sql_m}")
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
                    failures.append(f"[{cid}] prqlc {engine} exec failed: {exc}\nSQL:\n{sql_p}")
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

    return passed, failures, engine_ver


def validate_engine_selection(
    requested: list[str],
    required: set[str],
    *,
    min_by_engine: dict[str, int] | None = None,
) -> None:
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
    for c in cases:
        cid = c["id"]
        assert cid not in seen, f"duplicate live-engine case id: {cid}"
        seen.add(cid)
        eng = c["engine"]
        assert eng in by_engine, f"invalid engine {eng!r} in {cid}"
        by_engine[eng] += 1
        validate_numeric_spec(c)
        assert c.get("mode", "dual") in ("dual", "assert")
        if c.get("mode") == "assert":
            assert isinstance(c.get("expected_rows"), list)

    baseline = load_baseline(BASELINE_PATH)["oracle"]
    assert by_engine["duckdb"] >= int(baseline["min_duckdb_live"]), by_engine
    assert by_engine["postgres"] >= int(baseline["min_postgres_live"]), by_engine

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

    # Negative gate check 3: required engine with 0 passed cases in final gate MUST fail closed!
    gate_failures: list[str] = []
    evaluate_required_engine_gate(
        {"duckdb": {"status": "passed", "passed": 0, "total": 0}},
        {"duckdb"},
        gate_failures,
    )
    assert len(gate_failures) == 1 and "passed=0" in gate_failures[0], gate_failures

    import subprocess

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

    print(
        f"ALL ORACLE_ENGINES SELF-TESTS PASSED "
        f"(duckdb={by_engine['duckdb']}, postgres={by_engine['postgres']}, "
        f"fail-closed --require-engines & zero-case gates verified)!"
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
    parser.add_argument("--min-postgres", type=int, default=int(oracle_cfg["min_postgres_live"]))
    parser.add_argument("--json-report", type=Path, default=None)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    requested = [e.strip() for e in args.engines.split(",") if e.strip()]
    required = {e.strip() for e in args.require_engines.split(",") if e.strip()}
    try:
        validate_engine_selection(
            requested,
            required,
            min_by_engine={"duckdb": args.min_duckdb, "postgres": args.min_postgres},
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
            passed, eng_fails, ver = run_engine_suite(
                "duckdb", duck_cases, moonprql_bin, prqlc_bin, duckdb_mod=duckdb
            )
            failures.extend(eng_fails)
            min_duckdb_eff = max(args.min_duckdb, 1) if "duckdb" in required else args.min_duckdb
            if passed < min_duckdb_eff:
                failures.append(
                    f"[duckdb] passed count ({passed}) < required minimum ({min_duckdb_eff})"
                )
            engine_results["duckdb"] = {
                "status": "passed" if not eng_fails and passed >= min_duckdb_eff else "failed",
                "version": ver,
                "passed": passed,
                "total": len(duck_cases),
                "threshold": min_duckdb_eff,
            }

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
            passed, eng_fails, ver = run_engine_suite(
                "postgres",
                pg_cases,
                moonprql_bin,
                prqlc_bin,
                psycopg_mod=psycopg,
                postgres_dsn=dsn,
            )
            failures.extend(eng_fails)
            min_postgres_eff = max(args.min_postgres, 1) if "postgres" in required else args.min_postgres
            if passed < min_postgres_eff:
                failures.append(
                    f"[postgres] passed count ({passed}) < required minimum ({min_postgres_eff})"
                )
            engine_results["postgres"] = {
                "status": "passed" if not eng_fails and passed >= min_postgres_eff else "failed",
                "version": ver,
                "passed": passed,
                "total": len(pg_cases),
                "threshold": min_postgres_eff,
            }

    evaluate_required_engine_gate(engine_results, required, failures)

    print(f"=== Live Engine Oracle Summary (prqlc={prqlc_ver}) ===")
    for eng, info in engine_results.items():
        if info["status"] == "skipped":
            print(f"  {eng:10s}: SKIPPED ({info['reason']})")
        else:
            print(
                f"  {eng:10s}: {info['passed']}/{info['total']} passed "
                f"(threshold >= {info['threshold']}, engine={info.get('version')})"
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
