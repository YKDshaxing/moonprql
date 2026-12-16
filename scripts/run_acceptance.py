#!/usr/bin/env python3
"""One-command fail-closed acceptance runner for YKDshaxing/moonprql (`--profile quick|full|release`)."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any, Callable

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import redact_postgres_dsn_secrets  # noqa: E402
from oracle_engines import parse_engine_list  # noqa: E402

REPO_ROOT = SCRIPT_DIR.parent
VALID_PROFILES = ("quick", "full", "release")
SUPPORTED_ENGINES = ("duckdb", "postgres")
RELEASE_REQUIRED_ENGINES = ("duckdb", "postgres")
MANAGED_SUB_REPORTS = (
    "io_bridge",
    "cli_native",
    "fuzz_format",
    "oracle_diff",
    "oracle_engines",
    "benchmark",
    "release_audit",
)


class CliUsageError(ValueError):
    """Raised on argparse errors so main() can still clean stale reports and emit ok=false JSON."""


class AcceptanceArgumentParser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        raise CliUsageError(message)


VALUE_FLAGS = frozenset(
    {
        "--profile",
        "--python",
        "--prqlc",
        "--engines",
        "--postgres-dsn",
        "--fuzz-count",
        "--reports-dir",
        "--json-report",
    }
)
BOOL_FLAGS = frozenset({"--require-sqlite-math", "--self-test"})


def _safe_write(stream: Any, text: str, *, flush: bool = False) -> None:
    try:
        stream.write(text)
    except UnicodeEncodeError:
        enc = getattr(stream, "encoding", None) or "utf-8"
        safe = text.encode(enc, errors="replace").decode(enc, errors="replace")
        stream.write(safe)
    if flush:
        stream.flush()


def sanitize_secret(text: str, secret: str | None) -> str:
    return redact_postgres_dsn_secrets(text, secret)


def purge_stale_sub_reports(reports_dir: Path) -> None:
    if not reports_dir.is_dir():
        return
    for sub_name in MANAGED_SUB_REPORTS:
        p = reports_dir / f"{sub_name}.json"
        if p.is_file():
            try:
                p.unlink()
            except OSError:
                pass


def _build_parser(*, strict: bool) -> AcceptanceArgumentParser:
    parser = AcceptanceArgumentParser(
        description="Run unified MoonPRQL contest & release acceptance checks.",
        allow_abbrev=False,
        add_help=strict,
    )
    parser.add_argument(
        "--profile",
        default="quick",
        help="Acceptance depth: quick (dev), full (local full oracle+fuzz+bench+audit), release (clean git HEAD + all engines fail-closed).",
    )
    parser.add_argument("--python", default=sys.executable, help="Python executable for oracle/engine scripts.")
    parser.add_argument("--prqlc", default=None, help="Path to official prqlc 0.13.14 executable.")
    parser.add_argument(
        "--engines",
        default=None,
        help="Comma-separated live engines (full defaults to duckdb; release requires duckdb,postgres).",
    )
    parser.add_argument("--postgres-dsn", default=None, help="PostgreSQL DSN passed via child env MOONPRQL_POSTGRES_DSN (never logged).")
    parser.add_argument("--require-sqlite-math", action="store_true", help="Fail closed if SQLite lacks math functions.")
    parser.add_argument(
        "--fuzz-count",
        type=int if strict else str,
        default=None,
        help="Override formatter fuzz case count (quick=1000, full/release=10000).",
    )
    parser.add_argument(
        "--reports-dir",
        type=Path if strict else str,
        default=(REPO_ROOT / "_build" / "reports") if strict else None,
    )
    parser.add_argument(
        "--json-report",
        type=Path if strict else str,
        default=None,
        help="Output path for aggregated acceptance JSON.",
    )
    parser.add_argument("--self-test", action="store_true", help="Run fail-closed negative self-tests.")
    return parser


def _sanitize_argv_for_fallback(parser: argparse.ArgumentParser, argv: list[str]) -> list[str]:
    """Drop broken value-flags (missing value) and invalid `bool_flag=...` tokens before `--`, using argparse's own rules."""
    cleaned: list[str] = []
    i = 0
    n = len(argv)
    while i < n:
        tok = argv[i]
        if tok == "--":
            cleaned.extend(argv[i:])
            break
        if tok in VALUE_FLAGS:
            if i + 1 < n and parser._parse_optional(argv[i + 1]) is None:
                cleaned.append(tok)
                cleaned.append(argv[i + 1])
                i += 2
                continue
            i += 1
            continue
        if "=" in tok and tok.split("=", 1)[0] in BOOL_FLAGS:
            i += 1
            continue
        cleaned.append(tok)
        i += 1
    return cleaned


def resolve_output_context_from_argv(argv: list[str]) -> tuple[Path, Path, str | None, str, bool]:
    """Resolve output paths, DSN, profile, and --self-test with exact argparse semantics (no abbrev, last wins)."""
    fb = _build_parser(strict=False)
    try:
        ns, _ = fb.parse_known_args(argv)
    except CliUsageError:
        try:
            ns, _ = fb.parse_known_args(_sanitize_argv_for_fallback(fb, argv))
        except Exception:
            default_reports = (REPO_ROOT / "_build" / "reports").resolve()
            return (
                default_reports,
                default_reports / "acceptance_report.json",
                os.environ.get("MOONPRQL_POSTGRES_DSN"),
                "quick",
                False,
            )
    raw_reports = ns.reports_dir
    raw_json = ns.json_report
    raw_dsn = ns.postgres_dsn if ns.postgres_dsn is not None else os.environ.get("MOONPRQL_POSTGRES_DSN")
    raw_profile = ns.profile if ns.profile is not None else "quick"
    reports_dir = Path(raw_reports).resolve() if raw_reports is not None else (REPO_ROOT / "_build" / "reports").resolve()
    out_json = Path(raw_json).resolve() if raw_json is not None else (reports_dir / "acceptance_report.json")
    return reports_dir, out_json, raw_dsn, raw_profile, bool(ns.self_test)


def resolve_output_paths_from_argv(argv: list[str]) -> tuple[Path, Path, str | None, str]:
    reports_dir, out_json, raw_dsn, raw_profile, _ = resolve_output_context_from_argv(argv)
    return reports_dir, out_json, raw_dsn, raw_profile


def parse_moon_test_passed_count(raw_stdout: str) -> int | None:
    m = re.search(r"Total tests:\s*(\d+),\s*passed:\s*(\d+),\s*failed:\s*(\d+)", raw_stdout)
    if m and int(m.group(3)) == 0 and m.group(1) == m.group(2):
        return int(m.group(2))
    return None


def parse_profile_engines(raw: str | None, profile: str) -> list[str]:
    if profile == "quick":
        return []
    if profile == "release":
        effective_raw = raw if raw is not None else "duckdb,postgres"
        engines = parse_engine_list(effective_raw, "--engines", allow_empty=False)
        for eng in engines:
            if eng not in SUPPORTED_ENGINES:
                raise ValueError(f"Unsupported engine {eng!r} in --engines (supported: {', '.join(SUPPORTED_ENGINES)})")
        missing_rel = [e for e in RELEASE_REQUIRED_ENGINES if e not in engines]
        if missing_rel:
            raise ValueError(
                f"Profile `release` requires all live engines {list(RELEASE_REQUIRED_ENGINES)}; "
                f"missing {missing_rel} in --engines={effective_raw!r}."
            )
        return engines
    effective_raw = raw if raw is not None else "duckdb"
    engines = parse_engine_list(effective_raw, "--engines", allow_empty=False)
    for eng in engines:
        if eng not in SUPPORTED_ENGINES:
            raise ValueError(f"Unsupported engine {eng!r} in --engines (supported: {', '.join(SUPPORTED_ENGINES)})")
    return engines


def write_report_atomic(out_json: Path, payload: dict[str, object]) -> None:
    out_json.parent.mkdir(parents=True, exist_ok=True)
    tmp = out_json.parent / f".{out_json.name}.tmp.{os.getpid()}"
    tmp.write_bytes((json.dumps(payload, indent=2) + "\n").encode("utf-8"))
    os.replace(tmp, out_json)


def run_step(
    name: str,
    cmd: list[str],
    *,
    cwd: Path = REPO_ROOT,
    env: dict[str, str] | None = None,
    secret_to_redact: str | None = None,
    on_raw_stdout: Callable[[str], None] | None = None,
) -> dict[str, object]:
    safe_cmd_str = sanitize_secret(" ".join(cmd), secret_to_redact)
    _safe_write(sys.stdout, f"\n>>> [{name}] {safe_cmd_str}\n", flush=True)
    t0 = time.perf_counter()
    try:
        res = subprocess.run(
            cmd,
            cwd=cwd,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        dur = round(time.perf_counter() - t0, 3)
        raw_out = (res.stdout or b"").decode("utf-8", errors="replace")
        raw_err = (res.stderr or b"").decode("utf-8", errors="replace")
        if on_raw_stdout is not None:
            on_raw_stdout(raw_out)
        out_s = sanitize_secret(raw_out, secret_to_redact)
        err_s = sanitize_secret(raw_err, secret_to_redact)
        rc = res.returncode
    except (OSError, UnicodeError, subprocess.SubprocessError) as exc:
        dur = round(time.perf_counter() - t0, 3)
        out_s = ""
        err_s = sanitize_secret(f"Failed to execute command: {exc}", secret_to_redact)
        rc = 127

    if out_s:
        _safe_write(sys.stdout, out_s)
    if err_s:
        _safe_write(sys.stderr, err_s)
    ok = rc == 0
    _safe_write(sys.stdout, f"<<< [{name}] {'PASS' if ok else 'FAIL'} ({dur:.2f}s, rc={rc})\n", flush=True)
    return {
        "name": name,
        "status": "pass" if ok else "fail",
        "ok": ok,
        "returncode": rc,
        "duration_seconds": dur,
        "stdout_tail": out_s[-1500:] if out_s else "",
        "stderr_tail": err_s[-1500:] if err_s else "",
    }


def load_verified_sub_report(
    step: dict[str, object],
    report_path: Path,
    *,
    expected_kind: str,
) -> dict[str, object] | None:
    if not step["ok"]:
        return None
    if not report_path.is_file():
        step["ok"] = False
        step["status"] = "fail"
        step["stderr_tail"] = f"Expected sub-report was not written in current run: {report_path.name}"
        return None
    try:
        doc = json.loads(report_path.read_text(encoding="utf-8"))
    except Exception as exc:
        step["ok"] = False
        step["status"] = "fail"
        step["stderr_tail"] = f"Sub-report {report_path.name} is invalid JSON: {exc}"
        return None
    if not isinstance(doc, dict) or doc.get("kind") != expected_kind or doc.get("ok") is not True:
        step["ok"] = False
        step["status"] = "fail"
        step["stderr_tail"] = f"Sub-report {report_path.name} did not report ok=true for kind={expected_kind!r}"
        return None
    return doc


def git_meta() -> tuple[str, bool]:
    try:
        sha = (
            subprocess.run(["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, stdout=subprocess.PIPE, check=False)
            .stdout.decode("utf-8", errors="replace")
            .strip()
        )
        dirty = bool(
            subprocess.run(["git", "status", "--porcelain"], cwd=REPO_ROOT, stdout=subprocess.PIPE, check=False)
            .stdout.decode("utf-8", errors="replace")
            .strip()
        )
        return sha or "unknown", dirty
    except (OSError, UnicodeError, subprocess.SubprocessError):
        return "unknown", True


def build_summary(
    *,
    ok: bool,
    profile: str,
    moon_tests: dict[str, int],
    sub_reports: dict[str, object],
    steps: list[dict[str, object]],
    fatal_error: str | None = None,
) -> dict[str, object]:
    git_sha, git_dirty = git_meta()
    payload: dict[str, object] = {
        "kind": "acceptance_report",
        "ok": ok,
        "profile": profile,
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
        "git_commit": git_sha,
        "git_dirty": git_dirty,
        "moon_tests": moon_tests,
        "sub_reports": sub_reports,
        "steps": [
            {
                "name": s["name"],
                "status": s["status"],
                "ok": s["ok"],
                "returncode": s["returncode"],
                "duration_seconds": s["duration_seconds"],
            }
            for s in steps
        ],
    }
    if fatal_error:
        payload["fatal_error"] = fatal_error
    return payload


def run_self_test() -> int:
    script = str(Path(__file__).resolve())
    with tempfile.TemporaryDirectory(prefix="moonprql_accept_st_") as td:
        td_p = Path(td)
        rep_dir = td_p / "reports"
        rep_dir.mkdir()
        out_json = rep_dir / "acceptance_report.json"

        def seed_stale_success() -> None:
            out_json.write_text(json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8")
            (rep_dir / "oracle_engines.json").write_text(
                json.dumps({"kind": "oracle_live_engines_report", "ok": True, "stale": True}), encoding="utf-8"
            )
            (rep_dir / "io_bridge.json").write_text(
                json.dumps({"kind": "io_bridge_report", "ok": True, "stale": True}), encoding="utf-8"
            )

        # 1. Seed stale `ok: true` summary and sub-reports; verify failing `--profile release --engines ...`
        #    overwrites summary with `ok: false` AND removes all stale sub-reports on disk!
        for bad_engines in (",", "duckdb,duckdb", "duckdb"):
            seed_stale_success()
            res = subprocess.run(
                [
                    sys.executable,
                    script,
                    "--profile",
                    "release",
                    "--engines",
                    bad_engines,
                    "--reports-dir",
                    str(rep_dir),
                    "--json-report",
                    str(out_json),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            assert res.returncode != 0, f"expected fail-closed exit for release --engines {bad_engines!r}"
            doc = json.loads(out_json.read_text(encoding="utf-8"))
            assert doc["ok"] is False and "stale" not in doc, doc
            assert all(v is None for v in doc["sub_reports"].values()), doc["sub_reports"]
            assert not (rep_dir / "oracle_engines.json").exists(), "stale oracle_engines.json survived failure!"
            assert not (rep_dir / "io_bridge.json").exists(), "stale io_bridge.json survived failure!"
        print("[self-test PASS] release --engines , / duckdb,duckdb / duckdb overwrite summary & remove stale sub-reports")

        # 2. Missing `node` on PATH overwrites prior `ok: true` report AND removes stale sub-reports
        seed_stale_success()
        env_no_node = {k: v for k, v in os.environ.items() if k.upper() != "PATH"}
        env_no_node["PATH"] = str(td_p)
        res_no_node = subprocess.run(
            [
                sys.executable,
                script,
                "--profile",
                "quick",
                "--reports-dir",
                str(rep_dir),
                "--json-report",
                str(out_json),
            ],
            env=env_no_node,
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_no_node.returncode != 0
        doc_nn = json.loads(out_json.read_text(encoding="utf-8"))
        assert doc_nn["ok"] is False and "node" in str(doc_nn.get("fatal_error", "")).lower(), doc_nn
        assert not (rep_dir / "oracle_engines.json").exists(), "stale oracle_engines.json survived missing node!"
        assert not (rep_dir / "io_bridge.json").exists(), "stale io_bridge.json survived missing node!"
        print("[self-test PASS] missing `node` overwrites stale ok:true report & removes stale sub-reports")

        # 2b. Invalid `--profile bogus` & unknown flag ALSO overwrite prior `ok: true` report & remove stale sub-reports!
        for bad_args in (
            ["--profile", "bogus"],
            ["--profile", "quick", "--unknown-flag-xyz"],
            ["--profile", "quick", "--fuzz-count", "not_an_int"],
        ):
            seed_stale_success()
            res_bad_cli = subprocess.run(
                [sys.executable, script, *bad_args, "--reports-dir", str(rep_dir), "--json-report", str(out_json)],
                capture_output=True,
                text=True,
                check=False,
            )
            assert res_bad_cli.returncode != 0, bad_args
            doc_bc = json.loads(out_json.read_text(encoding="utf-8"))
            assert doc_bc["ok"] is False and "stale" not in doc_bc and doc_bc.get("fatal_error"), doc_bc
            assert not (rep_dir / "oracle_engines.json").exists(), f"stale sub-report survived {bad_args}"
        print("[self-test PASS] invalid --profile / CLI args overwrite stale ok:true report & remove stale sub-reports")

        # 3. Adversarial PostgreSQL passwords (invalid % escape & quoted password with spaces)
        #    MUST NOT appear in run_step logs, CLI stderr/stdout, or acceptance JSON!
        adversarial_cases = [
            (
                "my%ZZsecret_99",
                "postgresql://tester:my%ZZsecret_99@127.0.0.1:1/nonexistent",
                'libpq error: invalid percent-encoded token: "my%ZZsecret_99"',
            ),
            (
                "my secret pass 123",
                "host=127.0.0.1 port=1 dbname=nonexistent user=tester password='my secret pass 123'",
                "connection failed for host=127.0.0.1 password='my secret pass 123' user=tester",
            ),
        ]
        for secret_pw, fake_dsn, simulated_err in adversarial_cases:
            # 3a. Exercise real `run_step` subprocess output redaction path directly!
            step_res = run_step(
                "simulated_pg_err",
                [sys.executable, "-c", f"import sys; sys.stderr.write({simulated_err!r} + '\\n'); sys.exit(1)"],
                secret_to_redact=fake_dsn,
            )
            assert step_res["ok"] is False
            step_blob = str(step_res["stdout_tail"]) + "\n" + str(step_res["stderr_tail"])
            for tok in (secret_pw, "secret", "pass 123", fake_dsn):
                assert tok not in step_blob, f"leaked {tok!r} in run_step output: {step_blob!r}"
            # 3b. Exercise CLI invocation with `--postgres-dsn`!
            res_dsn = subprocess.run(
                [
                    sys.executable,
                    script,
                    "--profile",
                    "release",
                    "--engines",
                    "duckdb",
                    "--postgres-dsn",
                    fake_dsn,
                    "--reports-dir",
                    str(rep_dir),
                    "--json-report",
                    str(out_json),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            assert res_dsn.returncode != 0
            combined = res_dsn.stdout + "\n" + res_dsn.stderr + "\n" + out_json.read_text(encoding="utf-8")
            for tok in (secret_pw, "secret", "pass 123", fake_dsn):
                assert tok not in combined, f"PostgreSQL credential {tok!r} leaked into logs or JSON!"
        print("[self-test PASS] adversarial PostgreSQL credentials (invalid % escape & quoted spaces) never leak")

        # 2c. Repeated `--reports-dir` / `--json-report` picks LAST value on CLI error and NEVER touches earlier dir;
        #     and flag abbreviations like `--reports-d` are rejected (allow_abbrev=False).
        dir_a = td_p / "dir_a"
        dir_b = td_p / "dir_b"
        dir_a.mkdir()
        dir_b.mkdir()
        (dir_a / "acceptance_report.json").write_text(
            json.dumps({"kind": "acceptance_report", "ok": True, "marker": "dir_a"}), encoding="utf-8"
        )
        (dir_a / "oracle_engines.json").write_text(
            json.dumps({"kind": "oracle_live_engines_report", "ok": True, "marker": "dir_a"}), encoding="utf-8"
        )
        (dir_b / "acceptance_report.json").write_text(
            json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8"
        )
        (dir_b / "oracle_engines.json").write_text(
            json.dumps({"kind": "oracle_live_engines_report", "ok": True, "stale": True}), encoding="utf-8"
        )
        res_dup = subprocess.run(
            [
                sys.executable,
                script,
                "--reports-dir",
                str(dir_a),
                "--reports-dir",
                str(dir_b),
                "--unknown-flag-dup",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_dup.returncode == 2
        doc_a = json.loads((dir_a / "acceptance_report.json").read_text(encoding="utf-8"))
        doc_b = json.loads((dir_b / "acceptance_report.json").read_text(encoding="utf-8"))
        assert doc_a["ok"] is True and doc_a.get("marker") == "dir_a", doc_a
        assert (dir_a / "oracle_engines.json").is_file(), "earlier --reports-dir must NOT be cleaned!"
        assert doc_b["ok"] is False and "stale" not in doc_b, doc_b
        assert not (dir_b / "oracle_engines.json").exists(), "selected (last) --reports-dir stale sub-report survived!"

        # Flag abbreviation `--reports-d` MUST be rejected even with otherwise valid args (allow_abbrev=False)
        res_abbr = subprocess.run(
            [sys.executable, script, "--reports-d", str(dir_b), "--reports-dir", str(dir_b)],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_abbr.returncode == 2
        assert "unrecognized arguments" in res_abbr.stderr.lower() and "--reports-d" in res_abbr.stderr, res_abbr.stderr

        # 2d. Hyphenated valid paths (`-1`, `-`) & repeated `--json-report` match argparse 100% identically!
        for hyph_name in ("-1", "-"):
            hyph_dir = td_p / hyph_name
            hyph_dir.mkdir(exist_ok=True)
            (dir_a / "acceptance_report.json").write_text(
                json.dumps({"kind": "acceptance_report", "ok": True, "marker": "dir_a"}), encoding="utf-8"
            )
            (dir_a / "oracle_engines.json").write_text(
                json.dumps({"kind": "oracle_live_engines_report", "ok": True, "marker": "dir_a"}), encoding="utf-8"
            )
            (hyph_dir / "acceptance_report.json").write_text(
                json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8"
            )
            (hyph_dir / "oracle_engines.json").write_text(
                json.dumps({"kind": "oracle_live_engines_report", "ok": True, "stale": True}), encoding="utf-8"
            )
            res_hyph = subprocess.run(
                [sys.executable, script, "--reports-dir", str(dir_a), "--reports-dir", hyph_name, "--bad-flag"],
                cwd=td_p,
                capture_output=True,
                text=True,
                check=False,
            )
            assert res_hyph.returncode == 2
            doc_a2 = json.loads((dir_a / "acceptance_report.json").read_text(encoding="utf-8"))
            doc_h = json.loads((hyph_dir / "acceptance_report.json").read_text(encoding="utf-8"))
            assert doc_a2["ok"] is True and doc_a2.get("marker") == "dir_a", (hyph_name, doc_a2)
            assert (dir_a / "oracle_engines.json").is_file(), f"dir_a touched for {hyph_name!r}!"
            assert doc_h["ok"] is False and "stale" not in doc_h, (hyph_name, doc_h)
            assert not (hyph_dir / "oracle_engines.json").exists(), f"stale sub-report survived in {hyph_name!r}!"

        # Repeated `--json-report` picks LAST target only
        j1 = dir_a / "r1.json"
        j2 = dir_b / "r2.json"
        j1.write_text(json.dumps({"kind": "acceptance_report", "ok": True, "marker": "j1"}), encoding="utf-8")
        j2.write_text(json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8")
        res_jdup = subprocess.run(
            [
                sys.executable,
                script,
                "--reports-dir",
                str(dir_b),
                "--json-report",
                str(j1),
                "--json-report",
                str(j2),
                "--bad-jdup",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_jdup.returncode == 2
        assert json.loads(j1.read_text(encoding="utf-8")).get("marker") == "j1"
        assert json.loads(j2.read_text(encoding="utf-8"))["ok"] is False

        # 2e. `-- --self-test` after `--` MUST NOT bypass failure cleanup, and `--self-test` errors MUST redact secrets!
        (dir_b / "acceptance_report.json").write_text(
            json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8"
        )
        (dir_b / "oracle_engines.json").write_text(
            json.dumps({"kind": "oracle_live_engines_report", "ok": True, "stale": True}), encoding="utf-8"
        )
        res_dd = subprocess.run(
            [sys.executable, script, "--reports-dir", str(dir_b), "--", "--self-test"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_dd.returncode == 2
        doc_dd = json.loads((dir_b / "acceptance_report.json").read_text(encoding="utf-8"))
        assert doc_dd["ok"] is False and "stale" not in doc_dd, doc_dd
        assert not (dir_b / "oracle_engines.json").exists(), "stale sub-report survived `-- --self-test`!"

        st_secret = "SELF_TEST_ERR_SECRET_777"
        res_st_err = subprocess.run(
            [
                sys.executable,
                script,
                "--self-test",
                "--postgres-dsn",
                f"postgresql://u:{st_secret}@127.0.0.1:1/db",
                f"--bad={st_secret}",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_st_err.returncode == 2
        assert st_secret not in (res_st_err.stdout + res_st_err.stderr), "secret leaked in --self-test CLI error!"

        # 2f. Explicit assignment to boolean flags (`--self-test=false`, `--require-sqlite-math=1`, empty `=`,
        #     and secret value in bool assignment) MUST NOT raise uncaught traceback, MUST clean stale reports & redact!
        for bad_bool_flag in ("--self-test=false", "--self-test=", "--require-sqlite-math=1", "--require-sqlite-math="):
            (dir_b / "acceptance_report.json").write_text(
                json.dumps({"kind": "acceptance_report", "ok": True, "stale": True}), encoding="utf-8"
            )
            (dir_b / "oracle_engines.json").write_text(
                json.dumps({"kind": "oracle_live_engines_report", "ok": True, "stale": True}), encoding="utf-8"
            )
            res_bb = subprocess.run(
                [sys.executable, script, "--reports-dir", str(dir_b), bad_bool_flag],
                capture_output=True,
                text=True,
                check=False,
            )
            assert res_bb.returncode == 2, (bad_bool_flag, res_bb.returncode, res_bb.stderr)
            assert "Traceback" not in res_bb.stderr, (bad_bool_flag, res_bb.stderr)
            doc_bb = json.loads((dir_b / "acceptance_report.json").read_text(encoding="utf-8"))
            assert doc_bb["ok"] is False and "stale" not in doc_bb, (bad_bool_flag, doc_bb)
            assert not (dir_b / "oracle_engines.json").exists(), f"stale sub-report survived {bad_bool_flag}"

        bool_secret = "TEST777_BOOL_SECRET"
        res_bool_sec = subprocess.run(
            [
                sys.executable,
                script,
                "--self-test",
                "--postgres-dsn",
                f"postgresql://u:{bool_secret}@localhost/db",
                f"--require-sqlite-math={bool_secret}",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_bool_sec.returncode == 2
        assert "Traceback" not in res_bool_sec.stderr
        assert bool_secret not in (res_bool_sec.stdout + res_bool_sec.stderr), res_bool_sec.stderr
        print("[self-test PASS] hyphen paths (-1, -), repeated --json-report, invalid bool assignments, `-- --self-test` & redacted CLI errors verified")

        # 3b. Common-word PostgreSQL password (`password=test`) MUST NOT corrupt MoonBit test summary parsing!
        parsed_count: list[int | None] = [None]
        pw_test_dsn = "host=127.0.0.1 dbname=demo user=tester password=test"
        t_res = run_step(
            "moon_test_pw_collision",
            [sys.executable, "-c", "print('Total tests: 207, passed: 207, failed: 0.')"],
            secret_to_redact=pw_test_dsn,
            on_raw_stdout=lambda raw: parsed_count.__setitem__(0, parse_moon_test_passed_count(raw)),
        )
        assert t_res["ok"] is True and parsed_count[0] == 207, (t_res, parsed_count)
        assert "test" not in str(t_res["stdout_tail"]), f"password token leaked in stdout_tail: {t_res['stdout_tail']!r}"
        print("[self-test PASS] password=test redacts logs without breaking MoonBit test count parsing")

        # 4. Non-UTF8 / non-locale raw bytes emitted by a subprocess MUST NOT crash run_step even under GBK stdout!
        bin_step = run_step(
            "binary_stderr_probe",
            [sys.executable, "-c", r"import sys; sys.stdout.buffer.write(b'ok\xff\xfe\n'); sys.stderr.buffer.write(b'\x80\x81bad\n')"],
        )
        assert bin_step["ok"] is True and "\ufffd" in str(bin_step["stdout_tail"]) and "\ufffd" in str(bin_step["stderr_tail"]), bin_step
        gbk_env = dict(os.environ)
        gbk_env["PYTHONIOENCODING"] = "gbk"
        gbk_probe = (
            "import sys; sys.path.insert(0, " + repr(str(SCRIPT_DIR)) + "); "
            "from run_acceptance import run_step; "
            "r = run_step('gbk_probe', [sys.executable, '-c', "
            "\"import sys; sys.stdout.buffer.write(b'ok\\\\xff\\\\xfe\\\\n'); sys.stderr.buffer.write(b'\\\\x80\\\\x81bad\\\\n')\"]); "
            "assert r['ok'] is True and '\\ufffd' in r['stdout_tail'] and '\\ufffd' in r['stderr_tail']"
        )
        res_gbk = subprocess.run(
            [sys.executable, "-c", gbk_probe],
            env=gbk_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        assert res_gbk.returncode == 0, f"GBK stdout crashed on U+FFFD: {res_gbk.stderr.decode('gbk', 'replace')}"
        # Also verify summary/error output with non-GBK emoji path does NOT crash under GBK stdout/stderr!
        emoji_json = td_p / "report_\U0001f680.json"
        gbk_summary_probe = (
            "import sys; sys.path.insert(0, " + repr(str(SCRIPT_DIR)) + "); "
            "from run_acceptance import _safe_write; "
            f"_safe_write(sys.stdout, '  Report JSON  : ' + {str(emoji_json)!r} + '\\n', flush=True)"
        )
        res_gbk_emoji = subprocess.run(
            [sys.executable, "-c", gbk_summary_probe],
            env=gbk_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        assert res_gbk_emoji.returncode == 0, f"GBK summary crashed on emoji path: {res_gbk_emoji.stderr.decode('gbk', 'replace')}"
        res_gbk_cli = subprocess.run(
            [sys.executable, script, "--profile", "bogus", "--reports-dir", str(dir_b), "--json-report", str(emoji_json)],
            env=gbk_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        assert res_gbk_cli.returncode == 2 and emoji_json.is_file()
        assert json.loads(emoji_json.read_text(encoding="utf-8"))["ok"] is False
        print("[self-test PASS] raw non-UTF8 output & emoji report paths handled safely under UTF-8 and GBK consoles")

        # 5. Missing sub-report in isolated run dir causes step to fail even if step exited 0
        step_stub: dict[str, object] = {"name": "stub", "status": "pass", "ok": True, "returncode": 0, "duration_seconds": 0.0}
        loaded = load_verified_sub_report(step_stub, td_p / "does_not_exist.json", expected_kind="benchmark_report")
        assert loaded is None and step_stub["ok"] is False
        print("[self-test PASS] missing per-run sub-report fails step closed")

    print("ALL RUN_ACCEPTANCE SELF-TESTS PASSED!")
    return 0


def main() -> int:
    parser = _build_parser(strict=True)

    empty_sub_reports: dict[str, object] = {name: None for name in MANAGED_SUB_REPORTS}

    def fail_closed(
        msg: str,
        *,
        reports_dir: Path,
        out_json: Path,
        profile: str,
        dsn_secret: str | None,
        moon_tests: dict[str, int] | None = None,
        steps: list[dict[str, object]] | None = None,
        exit_code: int = 1,
    ) -> int:
        purge_stale_sub_reports(reports_dir)
        safe_msg = sanitize_secret(msg, dsn_secret)
        _safe_write(sys.stderr, f"ERROR: {safe_msg}\n", flush=True)
        summary = build_summary(
            ok=False,
            profile=profile,
            moon_tests=moon_tests or {},
            sub_reports=dict(empty_sub_reports),
            steps=steps or [],
            fatal_error=safe_msg,
        )
        write_report_atomic(out_json, summary)
        return exit_code

    raw_argv = sys.argv[1:]
    try:
        args = parser.parse_args(raw_argv)
    except CliUsageError as exc:
        rep_dir, out_json, dsn_secret, raw_profile, is_self_test = resolve_output_context_from_argv(raw_argv)
        safe_err = sanitize_secret(f"Invalid CLI arguments: {exc}", dsn_secret)
        if is_self_test:
            _safe_write(sys.stderr, f"ERROR: {safe_err}\n", flush=True)
            return 2
        return fail_closed(
            safe_err,
            reports_dir=rep_dir,
            out_json=out_json,
            profile=raw_profile,
            dsn_secret=dsn_secret,
            exit_code=2,
        )

    if args.self_test:
        return run_self_test()

    py = args.python
    reports_dir = args.reports_dir.resolve()
    reports_dir.mkdir(parents=True, exist_ok=True)
    out_json = args.json_report.resolve() if args.json_report else (reports_dir / "acceptance_report.json")
    dsn_secret = args.postgres_dsn or os.environ.get("MOONPRQL_POSTGRES_DSN")

    # Purge any stale sub-reports from prior runs immediately before validation/execution.
    purge_stale_sub_reports(reports_dir)

    if args.profile not in VALID_PROFILES:
        return fail_closed(
            f"Invalid --profile {args.profile!r}; expected one of {', '.join(VALID_PROFILES)}.",
            reports_dir=reports_dir,
            out_json=out_json,
            profile=str(args.profile),
            dsn_secret=dsn_secret,
            exit_code=2,
        )

    try:
        engines_list = parse_profile_engines(args.engines, args.profile)
    except ValueError as exc:
        return fail_closed(
            str(exc),
            reports_dir=reports_dir,
            out_json=out_json,
            profile=args.profile,
            dsn_secret=dsn_secret,
            exit_code=2,
        )

    node_bin = shutil.which("node")
    if not node_bin:
        return fail_closed(
            "`node` not found on PATH; fail-closed.",
            reports_dir=reports_dir,
            out_json=out_json,
            profile=args.profile,
            dsn_secret=dsn_secret,
            exit_code=1,
        )

    steps: list[dict[str, object]] = []
    moon_test_counts: dict[str, int] = {}
    sub_reports = dict(empty_sub_reports)

    def record(step: dict[str, object]) -> dict[str, object]:
        steps.append(step)
        return step

    try:
        with tempfile.TemporaryDirectory(prefix="moonprql_accept_run_") as run_td:
            run_dir = Path(run_td).resolve()

            # 1. Formatting & generated interfaces (.mbti)
            record(run_step("moon_fmt_check", ["moon", "fmt", "--check"], secret_to_redact=dsn_secret))
            record(run_step("moon_info_frozen", ["moon", "info", "--frozen"], secret_to_redact=dsn_secret))
            mbti_dirty: list[bool] = [False]
            mbti_diff = run_step(
                "mbti_clean_diff",
                ["git", "status", "--porcelain=v1", "--untracked-files=all", "--", "*.mbti"],
                secret_to_redact=dsn_secret,
                on_raw_stdout=lambda raw: mbti_dirty.__setitem__(0, bool(raw.strip())),
            )
            if mbti_diff["ok"] and mbti_dirty[0]:
                mbti_diff["ok"] = False
                mbti_diff["status"] = "fail"
                mbti_diff["stderr_tail"] = f"Dirty or untracked .mbti files:\n{mbti_diff['stdout_tail']}"
            record(mbti_diff)

            # 2. Three-target check & test (--frozen --deny-warn)
            for target in ("wasm-gc", "js", "native"):
                record(
                    run_step(
                        f"moon_check_{target}",
                        ["moon", "check", "--frozen", "--deny-warn", "--target", target],
                        secret_to_redact=dsn_secret,
                    )
                )
                parsed_passed: list[int | None] = [None]
                t_step = run_step(
                    f"moon_test_{target}",
                    ["moon", "test", "--frozen", "--deny-warn", "--target", target],
                    secret_to_redact=dsn_secret,
                    on_raw_stdout=lambda raw: parsed_passed.__setitem__(0, parse_moon_test_passed_count(raw)),
                )
                if t_step["ok"] and parsed_passed[0] is not None:
                    moon_test_counts[target] = parsed_passed[0]
                elif t_step["ok"]:
                    t_step["ok"] = False
                    t_step["status"] = "fail"
                    t_step["stderr_tail"] = "Failed to parse clean MoonBit test summary"
                record(t_step)

            # 3. C I/O bridge fault injection & toolchain self-tests
            io_rep_path = run_dir / "io_bridge.json"
            record(run_step("toolchain_self_test", [py, "scripts/install_toolchain.py", "--self-test"], secret_to_redact=dsn_secret))
            io_step = run_step(
                "io_bridge_fault_injection",
                [py, "scripts/test_io_bridge.py", "--json-report", str(io_rep_path)],
                secret_to_redact=dsn_secret,
            )
            sub_reports["io_bridge"] = load_verified_sub_report(io_step, io_rep_path, expected_kind="io_bridge_report")
            record(io_step)

            # 4. Native CLI build + integration/red-team suite
            cli_rep_path = run_dir / "cli_native.json"
            record(run_step("build_cli", [py, "scripts/build_cli.py"], secret_to_redact=dsn_secret))
            cli_step = run_step(
                "test_cli_native",
                [py, "scripts/test_cli_native.py", "--json-report", str(cli_rep_path)],
                secret_to_redact=dsn_secret,
            )
            sub_reports["cli_native"] = load_verified_sub_report(cli_step, cli_rep_path, expected_kind="native_cli_report")
            record(cli_step)

            # 5. Web Studio & standalone zero-dep JS SDK
            record(run_step("test_web_studio", [py, "scripts/test_web_studio.py"], secret_to_redact=dsn_secret))
            record(run_step("test_js_sdk", [node_bin, "--test", "js/test/sdk.test.mjs"], secret_to_redact=dsn_secret))

            # 6. Formatter idempotence & compile equivalence fuzzer (self-test + full run)
            record(run_step("fuzz_format_self_test", [py, "scripts/fuzz_format.py", "--self-test"], secret_to_redact=dsn_secret))
            fuzz_count = args.fuzz_count if args.fuzz_count is not None else (1000 if args.profile == "quick" else 10000)
            fuzz_rep_path = run_dir / "fuzz_format.json"
            fuzz_step = run_step(
                "fuzz_format",
                [py, "scripts/fuzz_format.py", "--count", str(fuzz_count), "--require-native", "--json-report", str(fuzz_rep_path)],
                secret_to_redact=dsn_secret,
            )
            sub_reports["fuzz_format"] = load_verified_sub_report(fuzz_step, fuzz_rep_path, expected_kind="formatter_fuzz_report")
            record(fuzz_step)

            # 7. Audit & publisher self-tests
            record(run_step("publish_release_self_test", [py, "scripts/publish_release.py", "--self-test"], secret_to_redact=dsn_secret))
            record(run_step("release_audit_self_test", [py, "scripts/release_audit.py", "--self-test"], secret_to_redact=dsn_secret))

            # 8. Full / Release profile gates: Oracle differential, live engines, benchmarks, clean audit, CLI package
            if args.profile in ("full", "release"):
                record(run_step("oracle_diff_self_test", [py, "scripts/oracle_diff.py", "--self-test"], secret_to_redact=dsn_secret))
                record(run_step("oracle_engines_self_test", [py, "scripts/oracle_engines.py", "--self-test"], secret_to_redact=dsn_secret))
                record(run_step("benchmark_self_test", [py, "scripts/benchmark.py", "--self-test"], secret_to_redact=dsn_secret))

                oracle_diff_path = run_dir / "oracle_diff.json"
                od_cmd = [py, "scripts/oracle_diff.py", "--json-report", str(oracle_diff_path)]
                if args.prqlc:
                    od_cmd.extend(["--prqlc", args.prqlc])
                if args.require_sqlite_math or args.profile == "release":
                    od_cmd.append("--require-sqlite-math")
                od_step = run_step("oracle_diff", od_cmd, secret_to_redact=dsn_secret)
                sub_reports["oracle_diff"] = load_verified_sub_report(od_step, oracle_diff_path, expected_kind="oracle_diff_report")
                record(od_step)

                oracle_eng_path = run_dir / "oracle_engines.json"
                engines_csv = ",".join(engines_list)
                oe_cmd = [
                    py,
                    "scripts/oracle_engines.py",
                    "--engines",
                    engines_csv,
                    "--require-engines",
                    engines_csv,
                    "--json-report",
                    str(oracle_eng_path),
                ]
                if args.prqlc:
                    oe_cmd.extend(["--prqlc", args.prqlc])
                child_env = dict(os.environ)
                if args.postgres_dsn:
                    child_env["MOONPRQL_POSTGRES_DSN"] = args.postgres_dsn
                oe_step = run_step("oracle_live_engines", oe_cmd, env=child_env, secret_to_redact=dsn_secret)
                sub_reports["oracle_engines"] = load_verified_sub_report(
                    oe_step, oracle_eng_path, expected_kind="oracle_live_engines_report"
                )
                record(oe_step)

                bench_path = run_dir / "benchmark.json"
                bench_cmd = [py, "scripts/benchmark.py", "--require-prqlc", "--json-report", str(bench_path)]
                if args.prqlc:
                    bench_cmd.extend(["--prqlc", args.prqlc])
                b_step = run_step("benchmark", bench_cmd, secret_to_redact=dsn_secret)
                sub_reports["benchmark"] = load_verified_sub_report(b_step, bench_path, expected_kind="benchmark_report")
                record(b_step)

                audit_path = run_dir / "release_audit.json"
                ra_cmd = [py, "scripts/release_audit.py", "--skip-web-studio", "--json-report", str(audit_path)]
                if args.profile == "release":
                    ra_cmd.extend(["--from-git-ref", "HEAD"])
                ra_step = run_step("release_audit", ra_cmd, secret_to_redact=dsn_secret)
                sub_reports["release_audit"] = load_verified_sub_report(ra_step, audit_path, expected_kind="release_audit_report")
                record(ra_step)

                pkg_cmd = [py, "scripts/package_cli.py", "--verify"]
                if args.profile == "release":
                    pkg_cmd.append("--require-clean-git")
                record(run_step("package_cli_verify", pkg_cmd, secret_to_redact=dsn_secret))

            # Copy fresh verified sub-reports out to reports_dir ONLY for steps that succeeded in THIS run
            for sub_name in MANAGED_SUB_REPORTS:
                src_f = run_dir / f"{sub_name}.json"
                dst_f = reports_dir / f"{sub_name}.json"
                if sub_reports[sub_name] is not None and src_f.is_file():
                    dst_f.write_bytes(src_f.read_bytes())
                elif dst_f.is_file():
                    dst_f.unlink()
    except Exception as exc:
        return fail_closed(
            f"Unexpected acceptance runner error ({type(exc).__name__}): {exc}",
            reports_dir=reports_dir,
            out_json=out_json,
            profile=args.profile,
            dsn_secret=dsn_secret,
            moon_tests=moon_test_counts,
            steps=steps,
            exit_code=1,
        )

    all_ok = all(bool(s["ok"]) for s in steps)
    summary = build_summary(
        ok=all_ok,
        profile=args.profile,
        moon_tests=moon_test_counts,
        sub_reports=sub_reports,
        steps=steps,
    )
    write_report_atomic(out_json, summary)

    passed_n = sum(1 for s in steps if s["ok"])
    _safe_write(sys.stdout, f"\n=== Acceptance Summary (profile={args.profile}) ===\n")
    _safe_write(sys.stdout, f"  Steps passed : {passed_n}/{len(steps)}\n")
    _safe_write(sys.stdout, f"  Report JSON  : {out_json}\n")
    if not all_ok:
        failed_names = [s["name"] for s in steps if not s["ok"]]
        _safe_write(sys.stderr, f"  FAILED STEPS : {failed_names}\n", flush=True)
        return 1
    _safe_write(sys.stdout, "ALL ACCEPTANCE GATES PASSED!\n", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
