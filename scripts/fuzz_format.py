#!/usr/bin/env python3
"""Deterministic PRQL 0.13 formatter idempotence and compile-equivalence fuzzer."""

from __future__ import annotations

import argparse
import json
import math
import os
import random
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import resolve_moonprql  # noqa: E402

REPO_ROOT = SCRIPT_DIR.parent

COLS = ["id", "amount", "salary", "bonus", "dept_id", "name"]
CLOSED_COLS = ["id", "amount", "dept_id", "bonus", "name"]
NUM_COLS = ["id", "amount", "dept_id", "bonus"]
QUOTED_COLS = ["`select`", "`type`", "`import`", "`into`", "`case`", "`in`"]
TABLES = ["employees", "orders", "sales", "events", "metrics", "items"]
BIN_OPS = ["+", "-", "*", "/", "//", "%"]
CMP_OPS = ["==", "!=", "<", "<=", ">", ">="]
CAST_TYPES = ["int", "float", "text", "bool"]
MATH_1 = ["std.math.abs", "std.math.floor", "std.math.ceil", "std.math.round"]
TEXT_1 = ["std.text.lower", "std.text.upper", "std.text.trim"]
STRING_LITS = [
    '"hello"',
    "'world'",
    '"line1\\nline2"',
    '"quote\\"inside"',
    "r'raw\"quote'",
    'r"raw\'quote"',
    "r'''triple\"\"\"raw'x'''",
]
TEMPORAL_LITS = [
    "@2024-03-15",
    "@2024-03-15T09:30:00Z",
    "@2024-03-15T09:30:00+08:00",
    "@12:30:45",
]
INT_LITS = ["1", "2", "10", "42", "1_000", "0x10", "0b101", "0o17"]
FLOAT_LITS = ["0.5", "1.25", "3.14", "100.0"]


def rand_expr(rng: random.Random, depth: int = 0) -> str:
    if depth >= 2:
        choice = rng.randint(0, 5)
        if choice == 0:
            return rng.choice(NUM_COLS)
        if choice == 1:
            return rng.choice(INT_LITS)
        if choice == 2:
            return rng.choice(FLOAT_LITS)
        if choice == 3:
            return rng.choice(STRING_LITS)
        if choice == 4:
            return rng.choice(["true", "false", "null"])
        return f"${rng.choice(['min_v', 'max_v', 'tag'])}"

    kind = rng.randint(0, 10)
    if kind <= 2:
        lhs = rand_expr(rng, depth + 1)
        rhs = rand_expr(rng, depth + 1)
        op = rng.choice(BIN_OPS)
        return f"({lhs} {op} {rhs})"
    if kind == 3:
        lhs = rng.choice(NUM_COLS)
        rhs = rng.choice(INT_LITS)
        return f"({lhs} ?? {rhs})"
    if kind == 4:
        fn = rng.choice(MATH_1)
        return f"({fn} {rng.choice(NUM_COLS)})"
    if kind == 5:
        fn = rng.choice(TEXT_1)
        return f"({fn} name)"
    if kind == 6:
        c = rng.choice(NUM_COLS)
        return f"case [{c} > 100 => 'high', {c} > 10 => 'mid', true => 'low']"
    if kind == 7:
        return f"({rng.choice(NUM_COLS)} | as {rng.choice(CAST_TYPES)})"
    if kind == 8:
        prefix = rng.choice(["f", "s"])
        col = rng.choice(NUM_COLS)
        if prefix == "f" and rng.random() < 0.35:
            fmt_spec = rng.choice(["%H:%M", "#04d", ".2f"])
            return f'f"prefix_{{{col}:{fmt_spec}}}_suffix"'
        return f'{prefix}"prefix_{{{col}}}_suffix"'
    if kind == 9:
        return rng.choice(TEMPORAL_LITS)
    return rng.choice(NUM_COLS)


def rand_pred(rng: random.Random) -> str:
    c1 = rng.choice(NUM_COLS)
    op = rng.choice(CMP_OPS)
    v1 = rng.choice(INT_LITS)
    kind = rng.randint(0, 4)
    if kind == 0:
        return f"{c1} {op} {v1}"
    if kind == 1:
        c2 = rng.choice(NUM_COLS)
        return f"({c1} > {v1} && {c2} != null)"
    if kind == 2:
        c2 = rng.choice(NUM_COLS)
        return f"({c1} == {v1} || {c2} <= 50)"
    if kind == 3:
        return f"!( {c1} < 0 )"
    return f"({c1} | in [1, 2, 3])"


def generate_query(rng: random.Random, idx: int) -> str:
    lines: list[str] = []
    if rng.random() < 0.2:
        lines.append(f"# Generated query #{idx}")
    if rng.random() < 0.15:
        target = rng.choice(["sql.sqlite", "sql.postgres", "sql.generic", "sql.duckdb"])
        lines.append(f"prql target:{target}")
    if rng.random() < 0.15:
        lines.append("let add_k = x k:1 -> x + k")
    if rng.random() < 0.12:
        lines.append(rng.choice(["let u_neg = 1 | -2", "let u_add = 1 | -2 + 3", "let u_par = 1 | (-1 + 2) * 3"]))
    if rng.random() < 0.1:
        lines.append("type Num = int")

    src_kind = rng.randint(0, 4)
    if src_kind == 0:
        src = f"from {rng.choice(TABLES)}"
    elif src_kind == 1:
        src = f"from t = {rng.choice(TABLES)}"
    elif src_kind == 2:
        src = "from [{id = 1, amount = 10, dept_id = 1, bonus = 2, name = 'a'}, {id = 2, amount = 20, dept_id = 2, bonus = 3, name = 'b'}]"
    elif src_kind == 3:
        src = 'from_text format:csv """\nid,amount,dept_id,bonus,name\n1,10,1,2,a\n2,20,2,3,b\n"""'
    else:
        src = 'from_text format:json \'[{"id": 1, "amount": 10, "dept_id": 1, "bonus": 2, "name": "a"}]\''

    stages: list[str] = [src]
    n_stages = rng.randint(1, 5)
    has_excluded_bonus = False
    is_closed_src = src_kind >= 2
    for _ in range(n_stages):
        st = rng.randint(0, 9)
        if st == 0:
            stages.append(f"filter {rand_pred(rng)}")
        elif st == 1:
            alias = rng.choice(["x1", "x2", "val", rng.choice(QUOTED_COLS)])
            stages.append(f"derive {{ {alias} = {rand_expr(rng, 0)} }}")
        elif st == 2:
            s_dir = rng.choice(["", "-", "+"])
            stages.append(f"sort {{ {s_dir}{rng.choice(['id', 'amount', 'dept_id'])}, id }}")
        elif st == 3:
            stages.append(f"take {rng.choice(['5', '1..10', '2..5', '0x1..0x8'])}")
        elif st == 4:
            w_kind = rng.choice(["rows:-2..0", "rolling:3", "expanding:true"])
            stages.append(f"window {w_kind} (derive {{ w_sum = sum amount }})")
        elif st == 5:
            stages.append(
                f"group {{ dept_id }} (aggregate {{ cnt = count this, total = sum amount }})"
            )
            break
        elif st == 6 and not has_excluded_bonus:
            has_excluded_bonus = True
            stages.append("select !{ bonus }")
        elif st == 7 and is_closed_src and len(stages) == 1:
            # Closed-table duplicate column dedup & self-eq negation join syntax
            stages.append("select { id, * }")
        elif st == 8 and len(stages) == 1 and src_kind == 0:
            # Join with explicit `! ==dept_id` / `==dept_id` condition
            jcond = rng.choice(["==dept_id", "! ==dept_id"])
            stages.append(f"join side:left d=departments ({jcond})")
            stages.append("select { id = this.id, amount = this.amount, dept_id = this.dept_id, name = d.name }")
            break
        elif st == 9 and is_closed_src:
            stages.append("select { id, amount }")
            stages.append("append [{ id = 99, amount = 50 }]")
            break
        else:
            stages.append(f"derive {{ c_expr = {rand_expr(rng, 1)} }}")

    if rng.random() < 0.7:
        if any("aggregate" in s for s in stages):
            stages.append("select { dept_id, cnt, total }")
        elif any(s.startswith("append ") or s.startswith("join ") for s in stages):
            pass
        else:
            sel_cols = rng.sample(["id", "amount", "name", "dept_id"], k=rng.randint(1, 3))
            stages.append("select { " + ", ".join(sel_cols) + " }")

    use_pipes = rng.random() < 0.45
    if use_pipes:
        sep = rng.choice([" | ", "  |  ", " |\n  "])
        body = sep.join(stages)
    else:
        body_parts: list[str] = []
        for s_idx, s in enumerate(stages):
            if s_idx > 0 and rng.random() < 0.15:
                body_parts.append(f"# mid-comment {s_idx}")
            body_parts.append(s)
        body = "\n".join(body_parts)

    lines.append(body)
    return "\n".join(lines) + "\n"


NODE_RUNNER_JS = r"""
import fs from "node:fs";
import { pathToFileURL } from "node:url";

const sdkUrl = pathToFileURL(process.argv[2]).href;
const { format, compile, MoonprqlError } = await import(sdkUrl);
const inputPath = process.argv[3];
const queries = JSON.parse(fs.readFileSync(inputPath, "utf8"));

let passed = 0;
let compiledOk = 0;
let compiledErr = 0;
const failures = [];

function compileSummary(src) {
  try {
    const sql = compile(src, { target: "sql.sqlite", signature_comment: false });
    return { ok: true, unexpected: false, sql };
  } catch (err) {
    if (err instanceof MoonprqlError && typeof err.stage === "string" && typeof err.code === "string") {
      return { ok: false, unexpected: false, stage: err.stage, code: err.code };
    }
    return { ok: false, unexpected: true, error: err && err.stack ? String(err.stack) : String(err) };
  }
}

for (let i = 0; i < queries.length; i++) {
  const src = queries[i];
  try {
    const f1 = format(src);
    const f2 = format(f1);
    if (f1 !== f2) {
      failures.push({ idx: i, reason: "non_idempotent", src, f1, f2 });
      continue;
    }
    const c0 = compileSummary(src);
    const c1 = compileSummary(f1);
    if (c0.unexpected || c1.unexpected) {
      failures.push({ idx: i, reason: "unexpected_non_moonprql_error", src, f1, c0, c1 });
      continue;
    }
    if (c0.ok !== c1.ok) {
      failures.push({ idx: i, reason: "compile_status_drift", src, f1, c0, c1 });
      continue;
    }
    if (c0.ok) {
      compiledOk++;
      if (c0.sql !== c1.sql) {
        failures.push({ idx: i, reason: "compile_sql_drift", src, f1, sql0: c0.sql, sql1: c1.sql });
        continue;
      }
    } else {
      compiledErr++;
      if (c0.stage !== c1.stage || c0.code !== c1.code) {
        failures.push({ idx: i, reason: "compile_error_drift", src, f1, c0, c1 });
        continue;
      }
    }
    passed++;
  } catch (err) {
    failures.push({ idx: i, reason: "format_exception", src, error: String(err) });
  }
}

console.log(JSON.stringify({ total: queries.length, passed, compiledOk, compiledErr, failures: failures.slice(0, 10), failureCount: failures.length }));
process.exit(failures.length === 0 ? 0 : 1);
"""


def parse_ndjson_diag_code(stderr_bytes: bytes) -> str | None:
    lines = [ln.strip() for ln in stderr_bytes.decode("utf-8", "replace").splitlines() if ln.strip()]
    if len(lines) != 1:
        return None
    try:
        obj = json.loads(lines[0])
    except json.JSONDecodeError:
        return None
    if not isinstance(obj, dict):
        return None
    code = obj.get("code")
    return code if isinstance(code, str) and code else None


def validate_min_compiled_ok_ratio(value: float) -> float:
    if not isinstance(value, (int, float)) or isinstance(value, bool) or not math.isfinite(value) or value < 0.0 or value > 1.0:
        raise ValueError(f"--min-compiled-ok-ratio must be a finite number in [0.0, 1.0], got {value!r}")
    return float(value)


def check_compiled_ok_ratio(compiled_ok: int, total: int, min_ratio: float) -> tuple[float, bool]:
    min_ratio = validate_min_compiled_ok_ratio(min_ratio)
    ratio = (compiled_ok / total) if total > 0 else 0.0
    return ratio, ratio >= min_ratio


def run_native_spot_check(
    cli_cmd: list[str],
    queries: list[str],
    *,
    per_cmd_timeout: float = 15.0,
) -> tuple[int, list[str]]:
    failures: list[str] = []
    checked = 0
    for idx, src in enumerate(queries):
        raw = src.encode("utf-8")
        try:
            r1 = subprocess.run(
                [*cli_cmd, "fmt"],
                input=raw,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=per_cmd_timeout,
                check=False,
            )
            if r1.returncode != 0:
                failures.append(f"native fmt #1 failed on idx={idx}: rc={r1.returncode} err={r1.stderr.decode('utf-8', 'replace')}")
                continue
            r2 = subprocess.run(
                [*cli_cmd, "fmt"],
                input=r1.stdout,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=per_cmd_timeout,
                check=False,
            )
            if r2.returncode != 0 or r2.stdout != r1.stdout:
                failures.append(f"native fmt non-idempotent on idx={idx}")
                continue
            c0 = subprocess.run(
                [*cli_cmd, "compile", "-t", "sql.sqlite", "--no-signature", "--error-format", "json"],
                input=raw,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=per_cmd_timeout,
                check=False,
            )
            c1 = subprocess.run(
                [*cli_cmd, "compile", "-t", "sql.sqlite", "--no-signature", "--error-format", "json"],
                input=r1.stdout,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                timeout=per_cmd_timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            failures.append(f"native CLI timed out after {per_cmd_timeout}s on idx={idx}: {exc.cmd}")
            continue
        if c0.returncode != c1.returncode:
            failures.append(f"native compile rc drift on idx={idx}: rc0={c0.returncode} rc1={c1.returncode}")
            continue
        if c0.returncode == 0:
            if c0.stdout != c1.stdout:
                failures.append(f"native compile SQL drift on idx={idx}")
                continue
        else:
            code0 = parse_ndjson_diag_code(c0.stderr)
            code1 = parse_ndjson_diag_code(c1.stderr)
            if code0 is None or code1 is None or code0 != code1:
                failures.append(
                    f"native compile NDJSON diagnostic drift on idx={idx}: code0={code0!r} code1={code1!r}"
                )
                continue
        checked += 1
    return checked, failures


def resolve_staged_cli_for_host(stage_dir: Path, is_windows: bool | None = None) -> Path | None:
    if is_windows is None:
        is_windows = os.name == "nt"
    cand = stage_dir / ("moonprql.exe" if is_windows else "moonprql")
    return cand.resolve() if cand.is_file() else None


def resolve_default_cli(explicit: Path | None) -> Path | None:
    if explicit is not None:
        return resolve_moonprql(str(explicit))
    try:
        return resolve_moonprql(None)
    except FileNotFoundError:
        return None


def run_self_test() -> int:
    node_bin = shutil.which("node")
    if not node_bin:
        raise SystemExit("`node` not found on PATH; cannot run fuzz_format --self-test.")

    with tempfile.TemporaryDirectory(prefix="moonprql_fuzz_selftest_") as td:
        td_p = Path(td)

        # 1. Synthetic non-MoonprqlError thrown identically before & after MUST fail (not pass as consistent_err)!
        fake_sdk = td_p / "fake_sdk.mjs"
        fake_sdk.write_text(
            "export class MoonprqlError extends Error {}\n"
            "export function format(s) { return s; }\n"
            "export function compile() { throw new TypeError('synthetic compiler crash'); }\n",
            encoding="utf-8",
        )
        runner = td_p / "runner.mjs"
        runner.write_text(NODE_RUNNER_JS, encoding="utf-8")
        q_file = td_p / "q.json"
        q_file.write_text(json.dumps(["from t | select { id }\n"]), encoding="utf-8")
        res1 = subprocess.run(
            [node_bin, str(runner), str(fake_sdk), str(q_file)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        assert res1.returncode != 0, f"expected non-zero exit for non-MoonprqlError crash, got {res1.returncode}"
        rep1 = json.loads(res1.stdout)
        assert rep1["failureCount"] == 1 and rep1["failures"][0]["reason"] == "unexpected_non_moonprql_error", rep1
        print("[self-test PASS] non-MoonprqlError crash rejected (never counted as compiled_err_consistent)")

        # 2. Native spot-check MUST reject same exit code (1) with DIFFERENT NDJSON diagnostic codes!
        fake_cli = td_p / "fake_cli.py"
        fake_cli.write_text(
            "import sys\n"
            "cmd = sys.argv[1]\n"
            "data = sys.stdin.read()\n"
            "if cmd == 'fmt':\n"
            "    sys.stdout.write(' '.join(data.split()) + '\\n')\n"
            "    sys.exit(0)\n"
            "if '  ' in data:\n"
            "    sys.stderr.write('{\"code\":\"err_before\",\"message\":\"a\"}\\n')\n"
            "else:\n"
            "    sys.stderr.write('{\"code\":\"err_after\",\"message\":\"b\"}\\n')\n"
            "sys.exit(1)\n",
            encoding="utf-8",
        )
        checked, fails = run_native_spot_check([sys.executable, str(fake_cli)], ["from   t\n"])
        assert checked == 0 and len(fails) == 1 and "NDJSON diagnostic drift" in fails[0], (checked, fails)
        assert parse_ndjson_diag_code(b'{"code":"syntax_error","message":"ok"}\n') == "syntax_error"
        assert parse_ndjson_diag_code(b'{"code":"err_a"}\n{"code":"err_b"}\n') is None
        for non_obj in (b"[]\n", b'"oops"\n', b"123\n", b"null\n", b"not-json\n", b""):
            assert parse_ndjson_diag_code(non_obj) is None, non_obj
        print("[self-test PASS] native CLI NDJSON single-object & diagnostic code drift guards verified")

        # 3. `--require-native --native-spot-check 0` MUST exit non-zero!
        res3 = subprocess.run(
            [sys.executable, str(Path(__file__).resolve()), "--count", "1", "--require-native", "--native-spot-check", "0"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res3.returncode != 0, f"expected non-zero exit for --require-native --native-spot-check 0, got {res3.returncode}"
        print("[self-test PASS] --require-native with --native-spot-check 0 rejected")

        # 4. Dual-file host-platform CLI selection picks moonprql on POSIX and moonprql.exe on Windows
        stage = td_p / "stage"
        stage.mkdir()
        (stage / "moonprql").write_bytes(b"elf")
        (stage / "moonprql.exe").write_bytes(b"pe")
        assert resolve_staged_cli_for_host(stage, is_windows=False).name == "moonprql"
        assert resolve_staged_cli_for_host(stage, is_windows=True).name == "moonprql.exe"
        print("[self-test PASS] dual-file host-platform staged CLI selection verified")

        # 5. compiled_ok ratio threshold validation (exact, below, and invalid values)
        ratio_eq, ok_eq = check_compiled_ok_ratio(7, 10, 0.70)
        assert ok_eq and abs(ratio_eq - 0.70) < 1e-12
        ratio_low, ok_low = check_compiled_ok_ratio(6, 10, 0.70)
        assert not ok_low and abs(ratio_low - 0.60) < 1e-12
        for bad_ratio in (float("nan"), float("inf"), float("-inf"), -0.01, 1.01):
            try:
                validate_min_compiled_ok_ratio(bad_ratio)
                raise AssertionError(f"expected ValueError for invalid ratio {bad_ratio!r}")
            except ValueError:
                pass
        res_bad_ratio = subprocess.run(
            [sys.executable, str(Path(__file__).resolve()), "--count", "1", "--native-spot-check", "0", "--min-compiled-ok-ratio", "nan"],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_bad_ratio.returncode != 0, "expected non-zero exit for --min-compiled-ok-ratio nan"
        res_missing_cli = subprocess.run(
            [
                sys.executable,
                str(Path(__file__).resolve()),
                "--count",
                "1",
                "--native-spot-check",
                "1",
                "--require-native",
                "--cli",
                str(td_p / "nonexistent_moonprql_bin"),
            ],
            capture_output=True,
            text=True,
            check=False,
        )
        assert res_missing_cli.returncode != 0, "expected non-zero exit for missing native CLI with --require-native"
        print("[self-test PASS] compiled_ok ratio boundaries and missing native CLI rejection verified")

    print("ALL FUZZ_FORMAT SELF-TESTS PASSED!")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Run MoonPRQL formatter idempotence and compile-equivalence fuzzer.")
    parser.add_argument("--count", type=int, default=1000, help="Number of seeded PRQL programs to fuzz.")
    parser.add_argument("--seed", type=int, default=20260300, help="Deterministic PRNG seed.")
    parser.add_argument("--native-spot-check", type=int, default=50, help="Count of cases also verified via native CLI.")
    parser.add_argument("--cli", type=Path, default=None, help="Path to native moonprql CLI binary.")
    parser.add_argument("--require-native", action="store_true", help="Fail if native CLI binary is unavailable or spot-check count is 0.")
    parser.add_argument(
        "--min-compiled-ok-ratio",
        type=float,
        default=0.70,
        help="Minimum fraction of fuzzed programs that must compile successfully (default: 0.70).",
    )
    parser.add_argument("--json-report", type=Path, default=None, help="Optional structured JSON report output path.")
    parser.add_argument("--self-test", action="store_true", help="Run negative self-tests for fuzzer fail-closed guards.")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    if args.count < 1:
        raise SystemExit("--count must be >= 1")
    if args.native_spot_check < 0:
        raise SystemExit("--native-spot-check must be >= 0")
    if args.require_native and args.native_spot_check <= 0:
        raise SystemExit("--require-native requires --native-spot-check >= 1")
    try:
        min_compiled_ok_ratio = validate_min_compiled_ok_ratio(args.min_compiled_ok_ratio)
    except ValueError as exc:
        raise SystemExit(str(exc)) from exc

    node_bin = shutil.which("node")
    if not node_bin:
        raise SystemExit("`node` executable not found on PATH; cannot run JS ESM formatter fuzzer.")
    if not (REPO_ROOT / "js" / "dist" / "moonprql_studio.js").is_file():
        raise SystemExit("js/dist/moonprql_studio.js is missing; run `python scripts/build_web_studio.py` first.")

    t0 = time.perf_counter()
    rng = random.Random(args.seed)
    queries = [generate_query(rng, i) for i in range(args.count)]

    with tempfile.TemporaryDirectory(prefix="moonprql_fuzz_fmt_") as td:
        runner_path = Path(td) / "runner.mjs"
        runner_path.write_text(NODE_RUNNER_JS, encoding="utf-8")
        q_path = Path(td) / "queries.json"
        q_path.write_text(json.dumps(queries), encoding="utf-8")
        try:
            res = subprocess.run(
                [node_bin, str(runner_path), str(REPO_ROOT / "js" / "index.mjs"), str(q_path)],
                cwd=REPO_ROOT,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=max(120, args.count // 20),
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise SystemExit(f"Node fuzzer runner timed out after {exc.timeout}s") from exc
    if not res.stdout.strip():
        raise SystemExit(f"Node fuzzer runner failed without output (rc={res.returncode}): {res.stderr}")
    node_rep = json.loads(res.stdout)

    try:
        cli_bin = resolve_default_cli(args.cli)
    except FileNotFoundError:
        cli_bin = None
    native_checked = 0
    native_failures: list[str] = []
    if args.native_spot_check > 0:
        if cli_bin is None or not cli_bin.is_file():
            if args.require_native:
                raise SystemExit("Native CLI binary required (--require-native) but not found for host platform.")
        else:
            spot_n = min(args.native_spot_check, len(queries))
            native_checked, native_failures = run_native_spot_check([str(cli_bin)], queries[:spot_n])

    elapsed = round(time.perf_counter() - t0, 3)
    compiled_ok_ratio, ratio_ok = check_compiled_ok_ratio(
        node_rep["compiledOk"], node_rep["total"], min_compiled_ok_ratio
    )
    ok = (
        res.returncode == 0
        and node_rep["failureCount"] == 0
        and ratio_ok
        and len(native_failures) == 0
        and (not args.require_native or native_checked >= min(args.native_spot_check, len(queries)))
    )

    report = {
        "kind": "formatter_fuzz_report",
        "ok": ok,
        "seed": args.seed,
        "count": args.count,
        "passed": node_rep["passed"],
        "compiled_ok": node_rep["compiledOk"],
        "compiled_ok_ratio": round(compiled_ok_ratio, 6),
        "min_compiled_ok_ratio": min_compiled_ok_ratio,
        "compiled_err_consistent": node_rep["compiledErr"],
        "failure_count": node_rep["failureCount"],
        "failures": node_rep["failures"],
        "native_spot_checked": native_checked,
        "native_failures": native_failures[:10],
        "elapsed_seconds": elapsed,
    }

    print(
        f"=== Formatter Idempotence Fuzzer (seed={args.seed}) ===\n"
        f"  Cases passed       : {report['passed']}/{report['count']} (compiled_ok={report['compiled_ok']} [{compiled_ok_ratio:.1%} >= {min_compiled_ok_ratio:.1%}], consistent_err={report['compiled_err_consistent']})\n"
        f"  Native spot-checks : {native_checked} (failures={len(native_failures)})\n"
        f"  Elapsed            : {elapsed:.3f}s"
    )

    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))

    if not ok:
        if not ratio_ok:
            print(
                f"COMPILED_OK RATIO BELOW THRESHOLD: {compiled_ok_ratio:.4f} < {min_compiled_ok_ratio:.4f}",
                file=sys.stderr,
            )
        print("FUZZ FAILURES:", json.dumps(report["failures"][:5], indent=2), file=sys.stderr)
        if native_failures:
            print("NATIVE FAILURES:", native_failures[:5], file=sys.stderr)
        return 1

    print("ALL FORMATTER IDEMPOTENCE & COMPILE EQUIVALENCE FUZZ CHECKS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
