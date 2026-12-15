#!/usr/bin/env python3
"""Real native CLI integration & red-team verification suite for MoonPRQL (>=60 cases per platform).

Exercises the compiled native `moonprql` binary (either local build or extracted release archive)
across all 13 concrete SQL dialects + `sql.any`, inspection commands, atomic `fmt --write`, exit
code contracts (`0`/`1`/`2`), UTF-8/BOM/CJK path handling, and red-team I/O & guardrail scenarios."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
BASELINE_PATH = SCRIPT_DIR / "acceptance-baseline.json"

sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from build_cli import EXPECTED_TARGETS, read_moon_mod_metadata  # noqa: E402
from oracle_common import load_baseline, resolve_moonprql  # noqa: E402

TIMEOUT_SECS = 20

DIALECT_EXPECTATIONS: list[tuple[str, str, str]] = [
    ("sql.generic", "from t | sort id | take 2 | select { id }", "LIMIT 2"),
    ("sql.sqlite", "from t | select { s = f\"{a}:{id}\" }", "||"),
    ("sql.postgres", "from t | filter a ~= \"^A\" | select { id }", "~"),
    ("sql.mysql", "from t | select { s = \"a\\\\b\" }", "CONVERT(X'"),
    ("sql.duckdb", "from t | select { x = 1quarter }", "INTERVAL 1 QUARTER"),
    ("sql.clickhouse", "from a | join side:left b (==id) | select { a.id }", "join_use_nulls = 1"),
    ("sql.bigquery", "from t | select { p = std.math.pi }", "ACOS(-1)"),
    ("sql.ansi", "from t | sort id | take 2 | select { id }", "FETCH FIRST 2 ROWS ONLY"),
    ("sql.mssql", "from t | select { s = \"hello\" }", "N'hello'"),
    ("sql.snowflake", "from t | select { ts = @2024-01-01T12:00:00 }", "TIMESTAMP_NTZ"),
    ("sql.redshift", "from t | select { s = \"a\\nb\" }", "CHR(10)"),
    ("sql.glaredb", "from t | filter a ~= \"^A\" | select { id }", "~"),
    ("sql.oracle", "from t | select { iv = 34quarters }", "INTERVAL '102' MONTH(3)"),
    ("sql.any", "from t | select { id }", "SELECT"),
]


def run_cli(
    cli_bin: Path,
    args: list[str],
    *,
    stdin_bytes: bytes | None = None,
    cwd: Path | None = None,
) -> tuple[int, bytes, bytes]:
    res = subprocess.run(
        [str(cli_bin), *args],
        input=stdin_bytes,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        cwd=cwd,
        timeout=TIMEOUT_SECS,
        check=False,
    )
    return res.returncode, res.stdout, res.stderr


def parse_json_diag(stderr_bytes: bytes) -> dict[str, Any]:
    text = stderr_bytes.decode("utf-8", errors="strict").strip()
    lines = [ln for ln in text.splitlines() if ln.strip()]
    assert lines, f"expected JSON diagnostic line on stderr, got empty output"
    obj = json.loads(lines[0])
    assert isinstance(obj, dict), f"expected JSON object, got {type(obj)}"
    for key in ("path", "code", "message", "span", "hint"):
        assert key in obj, f"JSON diagnostic missing key {key!r}: {obj}"
    return obj


def build_cases(cli_bin: Path, version: str, work: Path) -> list[tuple[str, str, Callable[[], None]]]:
    cases: list[tuple[str, str, Callable[[], None]]] = []

    def add(suite: str, name: str, fn: Callable[[], None]) -> None:
        cases.append((suite, name, fn))

    # ==================== CORE: version / help / targets / flags ====================
    def t_version_long() -> None:
        rc, out, err = run_cli(cli_bin, ["--version"])
        assert rc == 0 and not err, (rc, out, err)
        txt = out.decode("utf-8")
        assert version in txt and "moonprql" in txt.lower(), txt

    def t_version_short() -> None:
        rc1, out1, _ = run_cli(cli_bin, ["--version"])
        rc2, out2, err2 = run_cli(cli_bin, ["-V"])
        assert rc1 == 0 and rc2 == 0 and not err2 and out1 == out2

    def t_version_subcmd() -> None:
        rc1, out1, _ = run_cli(cli_bin, ["--version"])
        rc2, out2, err2 = run_cli(cli_bin, ["version"])
        assert rc1 == 0 and rc2 == 0 and not err2 and out1 == out2

    def t_help_long() -> None:
        rc, out, err = run_cli(cli_bin, ["--help"])
        assert rc == 0 and not err, (rc, err)
        txt = out.decode("utf-8")
        for sub in ("compile", "parse", "resolve", "lineage", "fmt", "targets"):
            assert sub in txt, f"help missing {sub}"

    def t_help_short() -> None:
        rc1, out1, _ = run_cli(cli_bin, ["--help"])
        rc2, out2, err2 = run_cli(cli_bin, ["-h"])
        assert rc1 == 0 and rc2 == 0 and not err2 and out1 == out2

    def t_help_subcmd() -> None:
        rc, out, err = run_cli(cli_bin, ["help"])
        assert rc == 0 and not err and b"compile" in out

    def t_help_compile() -> None:
        rc, out, err = run_cli(cli_bin, ["help", "compile"])
        assert rc == 0 and not err and b"--target" in out

    def t_compile_help_flag() -> None:
        rc, out, err = run_cli(cli_bin, ["compile", "--help"])
        assert rc == 0 and not err and b"--no-signature" in out

    def t_targets_list() -> None:
        rc, out, err = run_cli(cli_bin, ["targets"])
        assert rc == 0 and not err
        txt = out.decode("utf-8")
        for tgt in EXPECTED_TARGETS:
            assert tgt in txt, f"targets missing {tgt}"

    def t_compile_default_signature() -> None:
        rc, out, err = run_cli(cli_bin, ["compile"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err
        txt = out.decode("utf-8")
        assert f"-- Generated by MoonPRQL {version}" in txt and "SELECT" in txt

    def t_compile_no_signature() -> None:
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err
        txt = out.decode("utf-8")
        assert "Generated by MoonPRQL" not in txt and "SELECT" in txt

    def t_compile_compact() -> None:
        rc, out, err = run_cli(
            cli_bin, ["compile", "--compact", "--no-signature"], stdin_bytes=b"from t | select { id, name }\n"
        )
        assert rc == 0 and not err
        lines = [ln for ln in out.decode("utf-8").splitlines() if ln.strip()]
        assert len(lines) == 1 and "SELECT id, name FROM t" in lines[0], lines

    add("core", "cli_001_version_long", t_version_long)
    add("core", "cli_002_version_short", t_version_short)
    add("core", "cli_003_version_subcmd", t_version_subcmd)
    add("core", "cli_004_help_long", t_help_long)
    add("core", "cli_005_help_short", t_help_short)
    add("core", "cli_006_help_subcmd", t_help_subcmd)
    add("core", "cli_007_help_compile", t_help_compile)
    add("core", "cli_008_compile_help_flag", t_compile_help_flag)
    add("core", "cli_009_targets_all_14", t_targets_list)
    add("core", "cli_010_compile_default_signature", t_compile_default_signature)
    add("core", "cli_011_compile_no_signature", t_compile_no_signature)
    add("core", "cli_012_compile_compact", t_compile_compact)

    # 14 dialect compilation cases (cli_013 .. cli_026)
    for idx, (dialect, prql, needle) in enumerate(DIALECT_EXPECTATIONS, start=13):
        def _make_dialect_test(d: str = dialect, q: str = prql, nd: str = needle) -> None:
            rc, out, err = run_cli(
                cli_bin, ["compile", "--no-signature", "-t", d], stdin_bytes=(q + "\n").encode("utf-8")
            )
            assert rc == 0 and not err, (d, rc, err.decode("utf-8", "replace"))
            txt = out.decode("utf-8")
            assert nd in txt, f"{d}: expected {nd!r} in:\n{txt}"

        add("core", f"cli_{idx:03d}_compile_{dialect.replace('.', '_')}", _make_dialect_test)

    # ==================== FILE I/O & INSPECT SUBCOMMANDS ====================
    def t_compile_file_input() -> None:
        p = work / "q_in.prql"
        p.write_bytes(b"from employees | select { id, name }\n")
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", str(p)])
        assert rc == 0 and not err and b"FROM\n  employees" in out

    def t_compile_stdin_dash() -> None:
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", "-"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err and b"SELECT" in out

    def t_compile_output_new_file() -> None:
        out_p = work / "compiled_new.sql"
        rc, out, err = run_cli(
            cli_bin,
            ["compile", "--no-signature", "-o", str(out_p)],
            stdin_bytes=b"from t | select { id }\n",
        )
        assert rc == 0 and not out and not err
        assert b"SELECT" in out_p.read_bytes()

    def t_compile_output_overwrite() -> None:
        out_p = work / "compiled_overwrite.sql"
        out_p.write_bytes(b"-- stale content\n")
        rc, out, err = run_cli(
            cli_bin,
            ["compile", "--no-signature", f"--output={out_p}"],
            stdin_bytes=b"from orders | select { id }\n",
        )
        assert rc == 0 and not out and not err
        data = out_p.read_bytes().decode("utf-8")
        assert "orders" in data and "stale" not in data

    def t_compile_output_dash_stdout() -> None:
        rc, out, err = run_cli(
            cli_bin, ["compile", "--no-signature", "-o", "-"], stdin_bytes=b"from t | select { id }\n"
        )
        assert rc == 0 and not err and b"SELECT" in out

    def t_compile_utf8_bom_crlf() -> None:
        p = work / "bom_crlf.prql"
        p.write_bytes(b"\xef\xbb\xbffrom t\r\nselect { id }\r\n")
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", str(p)])
        assert rc == 0 and not err and b"SELECT" in out

    def t_compile_cjk_space_path() -> None:
        sub = work / "中文 目录"
        sub.mkdir(parents=True, exist_ok=True)
        p = sub / "销售 查询.prql"
        p.write_bytes("from 部门 | select { 名称 }\n".encode("utf-8"))
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", str(p)])
        assert rc == 0 and not err and "部门".encode("utf-8") in out

    def t_compile_dash_prefixed_file_after_double_dash() -> None:
        p = work / "-leading-dash.prql"
        p.write_bytes(b"from t | select { id }\n")
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", "--", "-leading-dash.prql"], cwd=work)
        assert rc == 0 and not err and b"SELECT" in out

    def t_parse_text() -> None:
        rc, out, err = run_cli(cli_bin, ["parse"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err and len(out.strip()) > 0

    def t_parse_json() -> None:
        rc, out, err = run_cli(cli_bin, ["parse", "--json"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err
        doc = json.loads(out.decode("utf-8"))
        assert isinstance(doc, dict) and doc.get("stmts"), doc

    def t_resolve_text() -> None:
        rc, out, err = run_cli(cli_bin, ["resolve"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err and len(out.strip()) > 0

    def t_resolve_json() -> None:
        rc, out, err = run_cli(cli_bin, ["resolve", "--json"], stdin_bytes=b"from t | select { id }\n")
        assert rc == 0 and not err
        doc = json.loads(out.decode("utf-8"))
        assert isinstance(doc, dict) and "tables" in doc and "columns" in doc, doc

    def t_lineage_text() -> None:
        rc, out, err = run_cli(cli_bin, ["lineage"], stdin_bytes=b"from t | filter x > $k | select { id }\n")
        assert rc == 0 and not err and b"t" in out

    def t_lineage_json() -> None:
        rc, out, err = run_cli(
            cli_bin, ["lineage", "--json"], stdin_bytes=b"from t | filter x > $k | select { id }\n"
        )
        assert rc == 0 and not err
        doc = json.loads(out.decode("utf-8"))
        assert doc.get("kind") == "query_lineage" and "k" in doc.get("predicate_params", []), doc

    def t_compile_target_eq_syntax() -> None:
        rc, out, err = run_cli(
            cli_bin,
            ["compile", "--no-signature", "--target=sql.duckdb"],
            stdin_bytes=b"from t | select { id }\n",
        )
        assert rc == 0 and not err and b"SELECT" in out

    def t_compile_short_target_eq_syntax() -> None:
        rc, out, err = run_cli(
            cli_bin,
            ["compile", "--no-signature", "-t=sql.postgres"],
            stdin_bytes=b"from t | select { id }\n",
        )
        assert rc == 0 and not err and b"SELECT" in out

    add("core", "cli_027_compile_file_input", t_compile_file_input)
    add("core", "cli_028_compile_stdin_dash", t_compile_stdin_dash)
    add("core", "cli_029_compile_output_new_file", t_compile_output_new_file)
    add("core", "cli_030_compile_output_overwrite", t_compile_output_overwrite)
    add("core", "cli_031_compile_output_dash_stdout", t_compile_output_dash_stdout)
    add("core", "cli_032_compile_utf8_bom_crlf", t_compile_utf8_bom_crlf)
    add("core", "cli_033_compile_cjk_space_path", t_compile_cjk_space_path)
    add("core", "cli_034_compile_double_dash_file", t_compile_dash_prefixed_file_after_double_dash)
    add("core", "cli_035_parse_text", t_parse_text)
    add("core", "cli_036_parse_json", t_parse_json)
    add("core", "cli_037_resolve_text", t_resolve_text)
    add("core", "cli_038_resolve_json", t_resolve_json)
    add("core", "cli_039_lineage_text", t_lineage_text)
    add("core", "cli_040_lineage_json", t_lineage_json)
    add("core", "cli_041_compile_target_eq", t_compile_target_eq_syntax)
    add("core", "cli_042_compile_short_t_eq", t_compile_short_target_eq_syntax)

    # ==================== FMT: stdout / --check / --write ====================
    def t_fmt_stdout_comments() -> None:
        src = b"# header note\nfrom   employees | filter   active==1 | select {id,name}\n"
        rc, out, err = run_cli(cli_bin, ["fmt"], stdin_bytes=src)
        assert rc == 0 and not err
        txt = out.decode("utf-8")
        assert "# header note" in txt and "from employees" in txt

    def t_fmt_check_clean() -> None:
        rc0, formatted, _ = run_cli(cli_bin, ["fmt"], stdin_bytes=b"from t\nselect { id }\n")
        assert rc0 == 0
        p = work / "fmt_clean.prql"
        p.write_bytes(formatted)
        rc, _, err = run_cli(cli_bin, ["fmt", "--check", str(p)])
        assert rc == 0 and not err

    def t_fmt_check_dirty_no_mutate() -> None:
        p = work / "fmt_dirty.prql"
        raw = b"from    t | select {id,   name}\n"
        p.write_bytes(raw)
        rc, _, _ = run_cli(cli_bin, ["fmt", "--check", str(p)])
        assert rc == 1
        assert p.read_bytes() == raw, "fmt --check must not modify file"

    def t_fmt_write_atomic_and_idempotent() -> None:
        p = work / "fmt_write.prql"
        p.write_bytes(b"from    t | filter  x==1 | select {id}\n")
        rc1, _, err1 = run_cli(cli_bin, ["fmt", "--write", str(p)])
        assert rc1 == 0 and not err1
        after1 = p.read_bytes()
        assert b"from t" in after1
        rc2, _, err2 = run_cli(cli_bin, ["fmt", "--check", str(p)])
        assert rc2 == 0 and not err2
        rc3, _, err3 = run_cli(cli_bin, ["fmt", "--write", str(p)])
        assert rc3 == 0 and not err3 and p.read_bytes() == after1

    def t_fmt_write_multi_file() -> None:
        p1 = work / "fmt_m1.prql"
        p2 = work / "fmt_m2.prql"
        p1.write_bytes(b"from t\nselect { id }\n")
        p2.write_bytes(b"from   orders | select {id}\n")
        rc, _, err = run_cli(cli_bin, ["fmt", "--write", str(p1), str(p2)])
        assert rc == 0 and not err
        rc_chk, _, _ = run_cli(cli_bin, ["fmt", "--check", str(p1), str(p2)])
        assert rc_chk == 0

    def t_fmt_write_check_conflict() -> None:
        p = work / "fmt_conflict.prql"
        p.write_bytes(b"from t\nselect { id }\n")
        rc, _, _ = run_cli(cli_bin, ["fmt", "--write", "--check", str(p)])
        assert rc == 2

    def t_fmt_write_stdin_rejected() -> None:
        rc, _, _ = run_cli(cli_bin, ["fmt", "--write", "-"], stdin_bytes=b"from t\n")
        assert rc == 2

    def t_fmt_check_stdin_dirty() -> None:
        rc, _, _ = run_cli(cli_bin, ["fmt", "--check"], stdin_bytes=b"from   t | select {id}\n")
        assert rc == 1

    add("fmt", "cli_043_fmt_stdout_comments", t_fmt_stdout_comments)
    add("fmt", "cli_044_fmt_check_clean", t_fmt_check_clean)
    add("fmt", "cli_045_fmt_check_dirty_no_mutate", t_fmt_check_dirty_no_mutate)
    add("fmt", "cli_046_fmt_write_atomic_idempotent", t_fmt_write_atomic_and_idempotent)
    add("fmt", "cli_047_fmt_write_multi_file", t_fmt_write_multi_file)
    add("fmt", "cli_048_fmt_write_check_conflict", t_fmt_write_check_conflict)
    add("fmt", "cli_049_fmt_write_stdin_rejected", t_fmt_write_stdin_rejected)
    add("fmt", "cli_050_fmt_check_stdin_dirty", t_fmt_check_stdin_dirty)

    # ==================== EXIT_USAGE=2 CONTRACT ====================
    def t_usage_no_args() -> None:
        rc, _, _ = run_cli(cli_bin, [])
        assert rc == 2

    def t_usage_unknown_subcmd() -> None:
        rc, _, _ = run_cli(cli_bin, ["nonexistent-subcmd"])
        assert rc == 2

    def t_usage_unknown_flag() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "--definitely-unknown-flag"])
        assert rc == 2

    def t_usage_unknown_dialect() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "-t", "sql.martian"])
        assert rc == 2

    def t_usage_missing_target_val() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "-t"])
        assert rc == 2

    def t_usage_target_does_not_swallow_double_dash() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "-t", "--", "q.prql"])
        assert rc == 2

    def t_usage_missing_output_val() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "-o"])
        assert rc == 2

    def t_usage_invalid_error_format() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", "--error-format", "xml"])
        assert rc == 2

    def t_usage_json_error_envelope() -> None:
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", "--unknown-flag"])
        assert rc == 2
        diag = parse_json_diag(err)
        assert diag["code"] == "invalid_argument"

    def t_usage_empty_input_path() -> None:
        rc, _, _ = run_cli(cli_bin, ["compile", ""])
        assert rc == 2

    add("redteam", "cli_051_usage_no_args", t_usage_no_args)
    add("redteam", "cli_052_usage_unknown_subcmd", t_usage_unknown_subcmd)
    add("redteam", "cli_053_usage_unknown_flag", t_usage_unknown_flag)
    add("redteam", "cli_054_usage_unknown_dialect", t_usage_unknown_dialect)
    add("redteam", "cli_055_usage_missing_target", t_usage_missing_target_val)
    add("redteam", "cli_056_usage_target_double_dash", t_usage_target_does_not_swallow_double_dash)
    add("redteam", "cli_057_usage_missing_output", t_usage_missing_output_val)
    add("redteam", "cli_058_usage_invalid_error_format", t_usage_invalid_error_format)
    add("redteam", "cli_059_usage_json_error_envelope", t_usage_json_error_envelope)
    add("redteam", "cli_060_usage_empty_input_path", t_usage_empty_input_path)

    # ==================== RED-TEAM: DIAGNOSTICS, IO SAFETY, GUARDRAILS ====================
    def t_rt_syntax_error_text() -> None:
        rc, _, err = run_cli(cli_bin, ["compile"], stdin_bytes=b"from t | select { ( }\n")
        assert rc == 1
        txt = err.decode("utf-8")
        assert "error[" in txt and "-->" in txt

    def t_rt_syntax_error_json() -> None:
        rc, _, err = run_cli(
            cli_bin, ["compile", "--error-format", "json"], stdin_bytes=b"from t | select { ( }\n"
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["span"] is not None

    def t_rt_semantic_error_json_with_path() -> None:
        p = work / "sem_err.prql"
        p.write_bytes(b"from [{a = 1}]\nselect { missing_col }\n")
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", str(p)])
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "undefined_ident" and diag["path"] == str(p)

    def t_rt_sql_error_json_oracle_time() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json", "-t", "sql.oracle"],
            stdin_bytes=b"from t | select { tm = @12:30:00 }\n",
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "unsupported_feature"

    def t_rt_missing_input_file() -> None:
        missing = work / "definitely_missing_12345.prql"
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", str(missing)])
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "io_not_found", diag

    def t_rt_directory_as_input() -> None:
        d = work / "input_dir"
        d.mkdir(exist_ok=True)
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", str(d)])
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "io_failure" and "directory" in diag["message"].lower()

    def t_rt_directory_as_output() -> None:
        d = work / "output_dir"
        d.mkdir(exist_ok=True)
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json", "-o", str(d)],
            stdin_bytes=b"from t | select { id }\n",
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "io_failure" and "directory" in diag["message"].lower()

    def t_rt_missing_output_parent() -> None:
        out_p = work / "no_such_parent_dir" / "out.sql"
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json", "-o", str(out_p)],
            stdin_bytes=b"from t | select { id }\n",
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "io_not_found", diag

    def t_rt_invalid_utf8_stdin() -> None:
        rc, _, err = run_cli(
            cli_bin, ["compile", "--error-format", "json"], stdin_bytes=b"from t\n\xff\xfe\xfd"
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "invalid_utf8"

    def t_rt_invalid_utf8_file() -> None:
        p = work / "bad_utf8.prql"
        p.write_bytes(b"from t\n\xc3\x28\n")
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", str(p)])
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "invalid_utf8"

    def t_rt_oversized_stdin() -> None:
        big = b"#" + (b"a" * (1024 * 1024)) + b"\nfrom t\n"
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json"], stdin_bytes=big)
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "input_too_large"

    def t_rt_oversized_file() -> None:
        p = work / "oversized.prql"
        p.write_bytes(b"#" + (b"x" * (1024 * 1024)) + b"\nfrom t\n")
        rc, _, err = run_cli(cli_bin, ["compile", "--error-format", "json", str(p)])
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "input_too_large"

    def t_rt_deep_binary_chain_guardrail() -> None:
        chain = " + ".join(["1"] * 200)
        rc, _, err = run_cli(
            cli_bin,
            ["parse", "--error-format", "json"],
            stdin_bytes=f"from t | select {{ x = {chain} }}\n".encode("utf-8"),
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "parse_depth_exceeded"

    def t_rt_direct_recursion_guardrail() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json"],
            stdin_bytes=b"let a = a\nfrom t | select { x = a }\n",
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "recursion_detected"

    def t_rt_call_depth_guardrail() -> None:
        lines = ["let f0 = x -> x + x"]
        for i in range(1, 35):
            lines.append(f"let f{i} = x -> f{i - 1} x")
        lines.append("from t | select { z = f34 1 }")
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json"],
            stdin_bytes=("\n".join(lines) + "\n").encode("utf-8"),
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "call_depth_exceeded", diag

    def t_rt_expansion_steps_guardrail() -> None:
        lines = ["let v0 = 1"]
        for i in range(1, 14):
            lines.append(f"let v{i} = v{i - 1} + v{i - 1}")
        lines.append("from t | select { z = v13 }")
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--error-format", "json"],
            stdin_bytes=("\n".join(lines) + "\n").encode("utf-8"),
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "expansion_steps_exceeded", diag

    def t_rt_identifier_injection_quoting() -> None:
        prql = b'from `audit; DROP TABLE users;--` | select { `select` = `"quoted"` }\n'
        rc, out, err = run_cli(cli_bin, ["compile", "--no-signature", "-t", "sql.sqlite"], stdin_bytes=prql)
        assert rc == 0 and not err
        sql = out.decode("utf-8")
        assert '"audit; DROP TABLE users;--"' in sql and '"""quoted"""' in sql

    add("redteam", "cli_061_rt_syntax_error_text", t_rt_syntax_error_text)
    add("redteam", "cli_062_rt_syntax_error_json", t_rt_syntax_error_json)
    add("redteam", "cli_063_rt_semantic_error_json_path", t_rt_semantic_error_json_with_path)
    add("redteam", "cli_064_rt_sql_error_json_oracle_time", t_rt_sql_error_json_oracle_time)
    add("redteam", "cli_065_rt_missing_input_file", t_rt_missing_input_file)
    add("redteam", "cli_066_rt_directory_as_input", t_rt_directory_as_input)
    add("redteam", "cli_067_rt_directory_as_output", t_rt_directory_as_output)
    add("redteam", "cli_068_rt_missing_output_parent", t_rt_missing_output_parent)
    add("redteam", "cli_069_rt_invalid_utf8_stdin", t_rt_invalid_utf8_stdin)
    add("redteam", "cli_070_rt_invalid_utf8_file", t_rt_invalid_utf8_file)
    add("redteam", "cli_071_rt_oversized_stdin", t_rt_oversized_stdin)
    add("redteam", "cli_072_rt_oversized_file", t_rt_oversized_file)
    add("redteam", "cli_073_rt_deep_binary_chain", t_rt_deep_binary_chain_guardrail)
    add("redteam", "cli_074_rt_direct_recursion", t_rt_direct_recursion_guardrail)
    add("redteam", "cli_075_rt_call_depth", t_rt_call_depth_guardrail)
    add("redteam", "cli_076_rt_expansion_steps", t_rt_expansion_steps_guardrail)
    add("redteam", "cli_077_rt_identifier_injection_quoting", t_rt_identifier_injection_quoting)

    # POSIX-specific extra symlink-refusal check (never fakes pass on Windows)
    if os.name != "nt":
        def t_rt_posix_dangling_symlink_refused() -> None:
            link = work / "dangling_out.sql"
            os.symlink(work / "nonexistent_target.sql", link)
            rc, _, err = run_cli(
                cli_bin,
                ["compile", "--error-format", "json", "-o", str(link)],
                stdin_bytes=b"from t | select { id }\n",
            )
            assert rc == 1
            diag = parse_json_diag(err)
            assert diag["code"] == "io_failure"

        add("redteam", "cli_078_rt_posix_dangling_symlink_refused", t_rt_posix_dangling_symlink_refused)

    # Batch 3: Policies, 8 --max-* limits, `plan`, `lineage --detailed`, inapplicable flags
    def t_b3_strict_duplicate_aliases() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--strict-duplicate-aliases", "--error-format", "json"],
            stdin_bytes=b"from t | select { z = id, z = amt }\n",
        )
        assert rc == 1
        assert parse_json_diag(err)["code"] == "duplicate_column"

    def t_b3_strict_return_types() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["resolve", "--strict-return-types", "--error-format", "json"],
            stdin_bytes=b'let f = x <int> -> <int> "bad"\nfrom t | select { v = f id }\n',
        )
        assert rc == 1
        diag = parse_json_diag(err)
        assert diag["code"] == "invalid_argument" and "return value" in diag["message"]

    def t_b3_first_last_explicit_frames() -> None:
        src = b"from t | group g (sort id | window rows:-2..0 (derive { f = first val })) | select { f }\n"
        rc1, out1, _ = run_cli(cli_bin, ["compile", "-t", "sql.sqlite", "--no-signature"], stdin_bytes=src)
        assert rc1 == 0 and b"ROWS BETWEEN" not in out1
        rc2, out2, _ = run_cli(
            cli_bin,
            ["compile", "-t", "sql.sqlite", "--no-signature", "--first-last-explicit-frames"],
            stdin_bytes=src,
        )
        assert rc2 == 0 and b"ROWS BETWEEN 2 PRECEDING" in out2

    def t_b3_reject_format_specifiers() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "--reject-format-specifiers", "--error-format", "json"],
            stdin_bytes=b'from t | select { x = s"{id:04d}" }\n',
        )
        assert rc == 1
        assert parse_json_diag(err)["code"] == "unsupported_feature"

    def t_b3_sqlite_profile_minimal() -> None:
        rc, _, err = run_cli(
            cli_bin,
            ["compile", "-t", "sql.sqlite", "--sqlite-profile", "minimal", "--error-format", "json"],
            stdin_bytes=b"from t | select { x = math.floor amt }\n",
        )
        assert rc == 1
        assert parse_json_diag(err)["code"] == "unsupported_feature"

    def t_b3_intersect_mode_bag_all() -> None:
        rc, out, err = run_cli(
            cli_bin,
            ["compile", "-t", "sql.sqlite", "--intersect-mode", "bag-all", "--no-signature"],
            stdin_bytes=b"from a | select { id } | intersect (from b | select { id })\n",
        )
        assert rc == 0 and not err
        assert b"AS MATERIALIZED" in out

    def t_b3_plan_text_and_json() -> None:
        src = b"from employees | take 10 | filter salary > 100 | select { name }\n"
        rc1, out1, err1 = run_cli(cli_bin, ["plan", "-t", "sql.postgres", "--no-signature"], stdin_bytes=src)
        assert rc1 == 0 and not err1
        txt = out1.decode("utf-8")
        assert "dialect: sql.postgres" in txt and "ctes: 1" in txt and "main_sql:" in txt

        rc2, out2, err2 = run_cli(cli_bin, ["plan", "-t", "sql.postgres", "--no-signature", "--json"], stdin_bytes=src)
        assert rc2 == 0 and not err2
        plan = json.loads(out2.decode("utf-8"))
        assert plan["dialect"] == "sql.postgres" and len(plan["ctes"]) == 1 and "SELECT" in plan["full_sql"]

    def t_b3_lineage_detailed_json_and_text() -> None:
        src = (
            b'from (read_csv "https://alice:pw@example.com/sales.csv?token=sec123&k=1")\n'
            b'sort id\n'
            b'derive { r = rank (lag 1 (s"ABS({x})")) }\n'
            b'select { id, r }\n'
        )
        rc, out, err = run_cli(cli_bin, ["lineage", "--detailed", "--json"], stdin_bytes=src)
        assert rc == 0 and not err
        det = json.loads(out.decode("utf-8"))
        assert det["kind"] == "detailed_lineage"
        assert det["file_sources"][0]["path"] == "https://***@example.com/sales.csv?token=***&k=1"
        assert det["file_sources"][0]["credentials_redacted"] is True
        assert det["file_sources"][0]["columns_known"] is False
        assert det["file_sources"][0]["is_opaque"] is False
        assert len(det["execution_dependencies"]) == 1
        assert det["has_opaque_execution_dependency"] is True
        assert "alice:pw" not in out.decode("utf-8") and "sec123" not in out.decode("utf-8")

        rc2, out2, err2 = run_cli(cli_bin, ["lineage", "--detailed"], stdin_bytes=src)
        assert rc2 == 0 and not err2
        assert "[credentials_redacted]" in out2.decode("utf-8")
        assert "[opaque_sstring]" in out2.decode("utf-8")

        # Percent-encoded query param & GCS/OSS/COS signed URL redaction
        gcs_src = b'from (read_csv "https://example.test/a.csv?%61ccess_token=fixture&X-Goog-Signature=fixture&X-Oss-Credential=fixture&x-cos-security-token=fixture") | select { id }\n'
        rc_g, out_g, err_g = run_cli(cli_bin, ["lineage", "--detailed", "--json"], stdin_bytes=gcs_src)
        assert rc_g == 0 and not err_g
        det_g = json.loads(out_g.decode("utf-8"))
        assert det_g["file_sources"][0]["credentials_redacted"] is True
        assert "fixture" not in det_g["file_sources"][0]["path"]

        # Cross-let `take 1..` inlining parity across decimal, hex, binary, and octal literals
        radix_sqls = []
        for lit in ("1", "0x1", "0b1", "0o1"):
            r_src = f"let q = (from t | sort id | take {lit}.. | select {{ id }})\nfrom q\n".encode("utf-8")
            rc_r, out_r, err_r = run_cli(cli_bin, ["plan", "--no-signature", "--json"], stdin_bytes=r_src)
            assert rc_r == 0 and not err_r, f"take {lit}.. failed: {err_r!r}"
            pr = json.loads(out_r.decode("utf-8"))
            assert len(pr["ctes"]) == 0
            radix_sqls.append(pr["full_sql"])
        assert len(set(radix_sqls)) == 1

        # Cross-let consistency between `plan --json` and `lineage --detailed --json` (incl. `append`)
        inlined_src = b"let q = (from t | sort id | derive { r = rank (lag 1 x) } | select { r, id })\nfrom q | select { id }\n"
        rc_p1, out_p1, err_p1 = run_cli(cli_bin, ["plan", "--json"], stdin_bytes=inlined_src)
        rc_l1, out_l1, err_l1 = run_cli(cli_bin, ["lineage", "--detailed", "--json"], stdin_bytes=inlined_src)
        assert rc_p1 == 0 and not err_p1 and rc_l1 == 0 and not err_l1
        assert len(json.loads(out_p1.decode("utf-8"))["ctes"]) == 0
        assert len(json.loads(out_l1.decode("utf-8"))["execution_dependencies"]) == 0

        cross_src = b"let q = (from t | sort id | derive { v = lag 1 x } | select { id, v })\nfrom q | sort id | derive { r = rank v } | select { id, r }\n"
        rc_p2, out_p2, err_p2 = run_cli(cli_bin, ["plan", "--json"], stdin_bytes=cross_src)
        rc_l2, out_l2, err_l2 = run_cli(cli_bin, ["lineage", "--detailed", "--json"], stdin_bytes=cross_src)
        assert rc_p2 == 0 and not err_p2 and rc_l2 == 0 and not err_l2
        p2 = json.loads(out_p2.decode("utf-8"))
        assert len(p2["ctes"]) == 1 and "LAG(" in p2["full_sql"]
        assert len(json.loads(out_l2.decode("utf-8"))["execution_dependencies"]) == 1

        append_src = (
            b"let q = (\n"
            b"  from a | group g (sort id | derive { v = lag 1 (x + $left) }) | select { id, v }\n"
            b"  append (from b | group g (sort id | derive { v = lag 1 (y + $right) }) | select { id, v })\n"
            b")\n"
            b"from q | sort id | derive { r = rank v } | select { id, r }\n"
        )
        rc_pa, out_pa, err_pa = run_cli(cli_bin, ["plan", "--json"], stdin_bytes=append_src)
        rc_la, out_la, err_la = run_cli(cli_bin, ["lineage", "--detailed", "--json"], stdin_bytes=append_src)
        assert rc_pa == 0 and not err_pa and rc_la == 0 and not err_la
        assert "LAG(" in json.loads(out_pa.decode("utf-8"))["full_sql"]
        la = json.loads(out_la.decode("utf-8"))
        assert len(la["execution_dependencies"]) == 1
        assert la["execution_dependencies"][0]["params"] == ["left", "right"]
        assert len(la["execution_dependencies"][0]["dependency_cids"]) == 2

    def t_b3_all_8_max_limits() -> None:
        limit_cases = [
            (["parse", "--max-source-bytes", "10", "--error-format=json"], b"from employees | select { id, name }\n", "input_too_large"),
            (["parse", "--max-tokens=3", "--error-format=json"], b"from employees | select { id, name }\n", "too_many_tokens"),
            (["fmt", "--max-ast-nodes=2", "--error-format=json"], b"from employees | select { id, name }\n", "too_many_ast_nodes"),
            (["parse", "--max-parse-depth=2", "--error-format=json"], b"from t | select { x = (((1 + 2))) }\n", "parse_depth_exceeded"),
            (["resolve", "--max-call-depth=1", "--error-format=json"], b"let f = x -> x + 1\nlet g = x -> f (f x)\nfrom t | select { y = g id }\n", "call_depth_exceeded"),
            (["resolve", "--max-expansion-steps=1", "--error-format=json"], b"from t | select { a = 1 + 2, b = 3 + 4 }\n", "expansion_steps_exceeded"),
            (["plan", "--max-cte-count=1", "--error-format=json"], b"from t | take 10 | filter a > 1 | take 5 | filter b > 2 | select { a }\n", "cte_limit_exceeded"),
            (["compile", "--max-output-bytes=8", "--error-format=json"], b"from employees | select { id, name }\n", "output_too_large"),
        ]
        for argv, payload, expected_code in limit_cases:
            rc, _, err = run_cli(cli_bin, argv, stdin_bytes=payload)
            assert rc == 1, f"{argv}: expected rc=1, got {rc}"
            assert parse_json_diag(err)["code"] == expected_code, f"{argv}: {err!r}"

    def t_b3_bounds_and_inapplicable_flags_exit_2() -> None:
        bad_argvs = [
            ["compile", "--max-source-bytes", "0"],
            ["compile", "--max-source-bytes", "1048577"],
            ["compile", "--max-cte-count", "257"],
            ["parse", "--strict-duplicate-aliases"],
            ["parse", "--max-cte-count", "10"],
            ["parse", "--detailed"],
            ["resolve", "--sqlite-profile", "minimal"],
            ["lineage", "--intersect-mode", "bag-all"],
            ["fmt", "--max-call-depth", "8"],
            ["targets", "--max-source-bytes", "100"],
            ["parse", "--help", "--sqlite-profile", "minimal"],
            ["parse", "--sqlite-profile", "minimal", "--help"],
            ["help", "--help", "--sqlite-profile", "minimal"],
            ["help", "--sqlite-profile", "minimal", "--help"],
            ["--help", "--sqlite-profile", "minimal"],
            ["--sqlite-profile", "minimal", "--help"],
        ]
        for argv in bad_argvs:
            rc, out, _ = run_cli(cli_bin, argv, stdin_bytes=b"from t\n")
            assert rc == 2 and not out, f"expected EXIT_USAGE=2 for {argv}, got rc={rc}"
        rc_ok, out_ok, err_ok = run_cli(cli_bin, ["parse", "--help"])
        assert rc_ok == 0 and out_ok and not err_ok
        rc_hok, out_hok, err_hok = run_cli(cli_bin, ["help", "--help"])
        assert rc_hok == 0 and out_hok and not err_hok

    add("core", "cli_079_policy_strict_duplicate_aliases", t_b3_strict_duplicate_aliases)
    add("core", "cli_080_policy_strict_return_types", t_b3_strict_return_types)
    add("core", "cli_081_policy_first_last_explicit_frames", t_b3_first_last_explicit_frames)
    add("core", "cli_082_policy_reject_format_specifiers", t_b3_reject_format_specifiers)
    add("core", "cli_083_policy_sqlite_profile_minimal", t_b3_sqlite_profile_minimal)
    add("core", "cli_084_policy_intersect_mode_bag_all", t_b3_intersect_mode_bag_all)
    add("core", "cli_085_plan_text_and_json", t_b3_plan_text_and_json)
    add("core", "cli_086_lineage_detailed_json_and_text", t_b3_lineage_detailed_json_and_text)
    add("redteam", "cli_087_rt_all_8_max_limits", t_b3_all_8_max_limits)
    add("redteam", "cli_088_rt_bounds_and_inapplicable_flags_exit_2", t_b3_bounds_and_inapplicable_flags_exit_2)

    return cases


def main() -> int:
    baseline = load_baseline(BASELINE_PATH)
    default_min = int(baseline["native_cli"]["min_cases_per_platform"])

    parser = argparse.ArgumentParser(description="Run MoonPRQL native CLI integration & red-team suite.")
    parser.add_argument("--cli", default=None, help="Path to native moonprql executable.")
    parser.add_argument(
        "--suite",
        default="all",
        choices=("all", "core", "fmt", "redteam"),
        help="Sub-suite selector.",
    )
    parser.add_argument("--min-cases", type=int, default=default_min)
    parser.add_argument("--json-report", type=Path, default=None)
    args = parser.parse_args()

    cli_bin = resolve_moonprql(args.cli)
    _, version = read_moon_mod_metadata(REPO_ROOT)

    failures: list[str] = []
    passed = 0
    executed = 0

    with tempfile.TemporaryDirectory(prefix="moonprql_cli_native_") as td:
        work = Path(td).resolve()
        all_cases = build_cases(cli_bin, version, work)
        selected = [c for c in all_cases if args.suite == "all" or c[0] == args.suite]

        for suite_name, case_name, fn in selected:
            executed += 1
            try:
                fn()
                passed += 1
            except Exception as exc:
                failures.append(f"[{case_name}] ({suite_name}) {type(exc).__name__}: {exc}")

    if args.suite == "all" and passed < args.min_cases:
        failures.append(
            f"Native CLI passed count ({passed}) < required minimum ({args.min_cases})"
        )

    print(
        f"=== Native CLI Suite ({platform.system()} {platform.machine()}, cli={cli_bin}) ===\n"
        f"  Suite    : {args.suite}\n"
        f"  Passed   : {passed}/{executed} (threshold >= {args.min_cases if args.suite == 'all' else 1})\n"
        f"  Failures : {len(failures)}"
    )

    report = {
        "kind": "native_cli_report",
        "ok": len(failures) == 0,
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
        "cli_path": str(cli_bin),
        "version": version,
        "suite": args.suite,
        "passed": passed,
        "executed": executed,
        "threshold": args.min_cases if args.suite == "all" else 0,
        "failures": failures,
    }
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))

    if failures:
        print("\nFAILURES:", file=sys.stderr)
        for item in failures[:25]:
            print(f"  - {item}", file=sys.stderr)
        return 1

    print("ALL NATIVE CLI INTEGRATION & RED-TEAM TESTS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
