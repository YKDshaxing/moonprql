#!/usr/bin/env python3
"""Reproducible MoonPRQL performance benchmark: native CLI vs prqlc 0.13.14 & in-process stage latencies."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import resolve_moonprql, resolve_prqlc, verify_prqlc_version  # noqa: E402

REPO_ROOT = SCRIPT_DIR.parent


def pct95(samples: list[float]) -> float:
    ordered = sorted(samples)
    idx = min(len(ordered) - 1, max(0, int(round(0.95 * (len(ordered) - 1)))))
    return ordered[idx]


def cmd_stdout(cmd: list[str], cwd: Path = REPO_ROOT) -> str:
    res = subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, check=False)
    return res.stdout.strip()


def resolve_optional_prqlc(explicit: str | None, require: bool) -> tuple[Path | None, str | None]:
    if explicit or os.environ.get("PRQLC_BIN", "").strip() or require:
        p = resolve_prqlc(explicit)
        ver = verify_prqlc_version(p)
        return p, ver
    found = shutil.which("prqlc")
    if not found:
        return None, None
    p = Path(found).resolve()
    ver = verify_prqlc_version(p)
    return p, ver


def build_benchmark_queries() -> list[tuple[str, str, str]]:
    """Return (id, description, prql_source) benchmark corpus."""
    queries: list[tuple[str, str, str]] = []
    suite_dir = REPO_ROOT / "examples" / "analytics-suite"
    for p in sorted(suite_dir.glob("*.prql")):
        queries.append((p.stem, f"examples/analytics-suite/{p.name}", p.read_text(encoding="utf-8")))
    stages = ["from events", "filter active == 1"]
    for i in range(1, 29):
        stages.append(f"derive {{ m{i} = amount + {i} }}")
    stages.append("sort { -amount, id }")
    stages.append("take 50")
    stages.append("select { id, amount, m1, m15, m28 }")
    queries.append(("synthetic_30_stage", "30-stage derive/sort/take pipeline", "\n".join(stages) + "\n"))
    return queries


def bench_cli_command(cmd: list[str], payload: bytes, warmup: int, runs: int) -> dict[str, float]:
    for _ in range(warmup):
        r = subprocess.run(cmd, input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        if r.returncode != 0:
            raise RuntimeError(f"Benchmark command failed ({cmd}): rc={r.returncode} err={r.stderr.decode('utf-8', 'replace')}")
    samples_ms: list[float] = []
    out_bytes = 0
    for _ in range(runs):
        t0 = time.perf_counter_ns()
        r = subprocess.run(cmd, input=payload, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        t1 = time.perf_counter_ns()
        if r.returncode != 0:
            raise RuntimeError(f"Benchmark command failed ({cmd}): rc={r.returncode}")
        out_bytes = len(r.stdout)
        samples_ms.append((t1 - t0) / 1_000_000.0)
    return {
        "median_ms": round(statistics.median(samples_ms), 3),
        "p95_ms": round(pct95(samples_ms), 3),
        "min_ms": round(min(samples_ms), 3),
        "max_ms": round(max(samples_ms), 3),
        "output_bytes": out_bytes,
    }


INPROC_BENCH_JS = r"""
import fs from "node:fs";
import { performance } from "node:perf_hooks";
import { pathToFileURL } from "node:url";

const sdkUrl = pathToFileURL(process.argv[2]).href;
const { parse, resolve, format, lineage, compile, compileAllDialects } = await import(sdkUrl);
const cfg = JSON.parse(fs.readFileSync(process.argv[3], "utf8"));
const warmup = cfg.warmup;
const runs = cfg.runs;

function pct95(arr) {
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.max(0, Math.round(0.95 * (s.length - 1))))];
}
function median(arr) {
  const s = [...arr].sort((a, b) => a - b);
  const mid = Math.floor(s.length / 2);
  return s.length % 2 === 0 ? (s[mid - 1] + s[mid]) / 2 : s[mid];
}
function measure(fn) {
  for (let i = 0; i < warmup; i++) fn();
  const times = [];
  for (let i = 0; i < runs; i++) {
    const t0 = performance.now();
    fn();
    times.push(performance.now() - t0);
  }
  return {
    median_ms: Number(median(times).toFixed(3)),
    p95_ms: Number(pct95(times).toFixed(3)),
  };
}

const results = [];
for (const q of cfg.queries) {
  const cmpSnapshot = compileAllDialects(q.prql, { signature_comment: false });
  const okCount = cmpSnapshot.results.filter((r) => r.ok).length;
  const diagNotes = cmpSnapshot.results
    .filter((r) => !r.ok)
    .map((r) => `${r.dialect}: ${r.error && r.error.code ? r.error.code : "error"}`);
  results.push({
    id: q.id,
    bytes: Buffer.byteLength(q.prql, "utf8"),
    all_13_ok_count: okCount,
    all_13_total_count: cmpSnapshot.results.length,
    all_13_expected_diagnostics: diagNotes,
    parse: measure(() => parse(q.prql)),
    resolve: measure(() => resolve(q.prql)),
    format: measure(() => format(q.prql)),
    lineage: measure(() => lineage(q.prql)),
    lineage_detailed: measure(() => lineage(q.prql, { detailed: true })),
    compile_postgres: measure(() => compile(q.prql, { target: "sql.postgres", signature_comment: false })),
    compile_all_13: measure(() => compileAllDialects(q.prql, { signature_comment: false })),
  });
}
console.log(JSON.stringify(results));
"""


def render_markdown(report: dict[str, object]) -> str:
    env = report["environment"]
    cli_rows = report["cli_cold_start"]
    stage_rows = report["in_process_js_stages"]
    ref_label = env["prqlc_version"] or "prqlc (unavailable)"

    lines = [
        "# MoonPRQL Performance Benchmarks",
        "",
        "All measurements below are generated directly by [`scripts/benchmark.py`](https://github.com/YKDshaxing/moonprql/blob/main/scripts/benchmark.py) on real build artifacts (no hand-copied estimates).",
        "",
        "## Test Environment & Provenance",
        "",
        "| Field | Value |",
        "|---|---|",
        f"| Generated (UTC) | `{report['generated_utc']}` |",
        f"| Git Commit | `{env['git_commit']}` (`dirty={env['git_dirty']}`) |",
        f"| OS / Arch | `{env['os']}` (`{env['machine']}`) |",
        f"| CPU | `{env['processor']}` ({env['cpu_count']} logical cores) |",
        f"| MoonBit Toolchain | `{env['moon_version']}` / `{env['moonc_version']}` |",
        f"| MoonPRQL CLI | `{env['moonprql_version']}` ({env['moonprql_cli_bytes']:,} bytes) |",
        f"| Reference Compiler | `{ref_label}` |",
        f"| Node.js Runtime | `{env['node_version']}` |",
        f"| Iterations | CLI: {report['cli_warmup']} warmup + {report['cli_runs']} measured; In-process JS ESM: {report['inproc_warmup']} warmup + {report['inproc_runs']} measured |",
        "",
        "## 1. Native CLI Cold-Start Comparison (`compile -t sql.postgres`, no signature)",
        "",
        "Includes full OS process spawn + stdin read + `PRQL -> PL -> RQ -> SQL` + stdout write.",
        "",
        f"| Query | Input Bytes | MoonPRQL Median (ms) | MoonPRQL P95 (ms) | `{ref_label}` Median (ms) | `{ref_label}` P95 (ms) | Ratio (MoonPRQL / ref) |",
        "|---|---:|---:|---:|---:|---:|---:|",
    ]
    for row in cli_rows:
        mp = row["moonprql"]
        pr = row.get("prqlc")
        if pr is not None:
            ratio = f"{mp['median_ms'] / pr['median_ms']:.2f}x" if pr["median_ms"] > 0 else "n/a"
            pr_med = f"{pr['median_ms']:.2f}"
            pr_p95 = f"{pr['p95_ms']:.2f}"
        else:
            ratio = "n/a"
            pr_med = "n/a"
            pr_p95 = "n/a"
        lines.append(
            f"| `{row['id']}` | {row['bytes']} | {mp['median_ms']:.2f} | {mp['p95_ms']:.2f} | {pr_med} | {pr_p95} | {ratio} |"
        )

    lines.extend(
        [
            "",
            "## 2. In-Process Stage Latencies (`js/` ESM Engine, Median / P95 ms)",
            "",
            "Measured inside a warm Node.js process (`js/index.mjs`, zero process-spawn overhead). For `compileAllDialects` (all 13 targets), the `13-Dialect Outcome` column records the exact number of dialects emitting SQL alongside any expected compile-time capability diagnostics (e.g., `sql.glaredb` rejecting `loop` and set-ops).",
            "",
            "| Query | `parse` | `resolve` | `format` | `lineage` | `lineage --detailed` | `compile` (`postgres`) | `compileAllDialects` (13) | 13-Dialect Outcome |",
            "|---|---:|---:|---:|---:|---:|---:|---:|---|",
        ]
    )
    for row in stage_rows:
        def fmt(k: str) -> str:
            return f"{row[k]['median_ms']:.2f} / {row[k]['p95_ms']:.2f}"

        ok_n = row["all_13_ok_count"]
        tot_n = row["all_13_total_count"]
        diags = row["all_13_expected_diagnostics"]
        outcome = f"{ok_n}/{tot_n} SQL" if not diags else f"{ok_n}/{tot_n} SQL ({', '.join(diags)})"
        lines.append(
            f"| `{row['id']}` | {fmt('parse')} | {fmt('resolve')} | {fmt('format')} | {fmt('lineage')} | {fmt('lineage_detailed')} | {fmt('compile_postgres')} | {fmt('compile_all_13')} | `{outcome}` |"
        )

    lines.extend(
        [
            "",
            "## Reproduce Locally",
            "",
            "```bash",
            "python scripts/build_cli.py",
            "python scripts/build_web_studio.py",
            "python scripts/benchmark.py --prqlc /path/to/prqlc --runs 15 --write-doc docs/benchmarks.md",
            "```",
            "",
        ]
    )
    return "\n".join(lines)


def run_self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="moonprql_bench_st_") as td:
        td_p = Path(td)

        def make_fake_prqlc(name: str, version_line: str) -> Path:
            p = td_p / (f"{name}.bat" if os.name == "nt" else f"{name}.sh")
            if os.name == "nt":
                p.write_text(f"@echo off\necho {version_line}\n", encoding="utf-8")
            else:
                p.write_text(f"#!/bin/sh\necho '{version_line}'\n", encoding="utf-8")
                p.chmod(0o755)
            return p

        # Exact version passes
        ok_bin = make_fake_prqlc("ok_prqlc", "prqlc 0.13.14")
        assert verify_prqlc_version(ok_bin) == "prqlc 0.13.14"

        # Mismatched major & adjacent prefix-colliding versions MUST be rejected!
        for bad_ver in ("prqlc 9.9.9", "prqlc 0.13.140", "prqlc 0.13.14-rc1"):
            bad_bin = make_fake_prqlc(f"bad_{bad_ver.replace(' ', '_').replace('.', '_')}", bad_ver)
            try:
                verify_prqlc_version(bad_bin)
                raise AssertionError(f"expected RuntimeError for wrong prqlc version {bad_ver!r}")
            except RuntimeError as exc:
                assert bad_ver in str(exc) or "Unexpected prqlc version" in str(exc)
        print("[self-test PASS] mismatched & prefix-colliding prqlc versions rejected before benchmarking")
    print("ALL BENCHMARK SELF-TESTS PASSED!")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark MoonPRQL native CLI vs prqlc and in-process stages.")
    parser.add_argument("--cli", default=None, help="Path to native moonprql executable.")
    parser.add_argument("--prqlc", default=None, help="Path to official prqlc 0.13.14 executable.")
    parser.add_argument("--require-prqlc", action="store_true", help="Fail if prqlc 0.13.14 is unavailable.")
    parser.add_argument("--warmup", type=int, default=3)
    parser.add_argument("--runs", type=int, default=15)
    parser.add_argument("--inproc-warmup", type=int, default=20)
    parser.add_argument("--inproc-runs", type=int, default=80)
    parser.add_argument("--json-report", type=Path, default=None)
    parser.add_argument("--write-doc", type=Path, default=None, help="Write Markdown report to docs/benchmarks.md.")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return run_self_test()

    cli_bin = resolve_moonprql(args.cli)
    prqlc_bin, prqlc_ver = resolve_optional_prqlc(args.prqlc, args.require_prqlc)
    node_bin = shutil.which("node")
    if not node_bin:
        raise SystemExit("`node` executable not found on PATH.")
    if not (REPO_ROOT / "js" / "dist" / "moonprql_studio.js").is_file():
        raise SystemExit("js/dist/moonprql_studio.js missing; run `python scripts/build_web_studio.py`.")

    queries = build_benchmark_queries()
    cli_rows = []
    for qid, desc, prql in queries:
        payload = prql.encode("utf-8")
        mp_stats = bench_cli_command(
            [str(cli_bin), "compile", "-t", "sql.postgres", "--no-signature"],
            payload,
            args.warmup,
            args.runs,
        )
        row: dict[str, object] = {
            "id": qid,
            "description": desc,
            "bytes": len(payload),
            "moonprql": mp_stats,
        }
        if prqlc_bin is not None:
            pr_stats = bench_cli_command(
                [str(prqlc_bin), "compile", "-t", "sql.postgres", "--hide-signature-comment"],
                payload,
                args.warmup,
                args.runs,
            )
            row["prqlc"] = pr_stats
        cli_rows.append(row)

    with tempfile.TemporaryDirectory(prefix="moonprql_bench_") as td:
        runner_path = Path(td) / "bench_runner.mjs"
        runner_path.write_text(INPROC_BENCH_JS, encoding="utf-8")
        cfg_path = Path(td) / "cfg.json"
        cfg_path.write_text(
            json.dumps(
                {
                    "warmup": args.inproc_warmup,
                    "runs": args.inproc_runs,
                    "queries": [{"id": qid, "prql": prql} for qid, _, prql in queries],
                }
            ),
            encoding="utf-8",
        )
        node_res = subprocess.run(
            [node_bin, str(runner_path), str(REPO_ROOT / "js" / "index.mjs"), str(cfg_path)],
            cwd=REPO_ROOT,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        if node_res.returncode != 0:
            raise SystemExit(f"In-process JS benchmark failed:\n{node_res.stderr}")
        stage_rows = json.loads(node_res.stdout)

    moon_ver_lines = cmd_stdout(["moon", "version", "--all"]).splitlines()
    moon_v = next((ln.strip() for ln in moon_ver_lines if ln.strip().startswith("moon ")), "unknown")
    moonc_v = next((ln.strip() for ln in moon_ver_lines if ln.strip().startswith("moonc ")), "unknown")

    report = {
        "kind": "benchmark_report",
        "ok": True,
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "cli_warmup": args.warmup,
        "cli_runs": args.runs,
        "inproc_warmup": args.inproc_warmup,
        "inproc_runs": args.inproc_runs,
        "environment": {
            "git_commit": cmd_stdout(["git", "rev-parse", "HEAD"]),
            "git_dirty": bool(cmd_stdout(["git", "status", "--porcelain"])),
            "os": f"{platform.system()} {platform.release()}",
            "machine": platform.machine(),
            "processor": platform.processor() or platform.machine(),
            "cpu_count": os.cpu_count() or 0,
            "moon_version": moon_v,
            "moonc_version": moonc_v,
            "moonprql_version": cmd_stdout([str(cli_bin), "--version"]),
            "moonprql_cli_bytes": cli_bin.stat().st_size,
            "prqlc_version": prqlc_ver,
            "node_version": cmd_stdout([node_bin, "--version"]),
        },
        "cli_cold_start": cli_rows,
        "in_process_js_stages": stage_rows,
    }

    print(f"=== MoonPRQL Benchmarks ({len(queries)} queries) ===")
    for row in cli_rows:
        mp = row["moonprql"]
        pr = row.get("prqlc")
        pr_str = f" | {prqlc_ver} median={pr['median_ms']:.2f}ms" if pr else ""
        print(f"  [CLI] {row['id']:22s}: moonprql median={mp['median_ms']:.2f}ms (p95={mp['p95_ms']:.2f}ms){pr_str}")
    for row in stage_rows:
        print(
            f"  [JS ] {row['id']:22s}: parse={row['parse']['median_ms']:.2f}ms resolve={row['resolve']['median_ms']:.2f}ms "
            f"compile={row['compile_postgres']['median_ms']:.2f}ms all13={row['compile_all_13']['median_ms']:.2f}ms "
            f"({row['all_13_ok_count']}/{row['all_13_total_count']} SQL)"
        )

    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))
    if args.write_doc is not None:
        args.write_doc.parent.mkdir(parents=True, exist_ok=True)
        doc_bytes = render_markdown(report).encode("utf-8")
        args.write_doc.write_bytes(doc_bytes)
        print(f"Wrote Markdown benchmark report to {args.write_doc}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
