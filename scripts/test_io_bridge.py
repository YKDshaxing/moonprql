#!/usr/bin/env python3
"""Build and execute the native C I/O bridge fault-injection harness (`tests/native/`)."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
BASELINE_PATH = SCRIPT_DIR / "acceptance-baseline.json"

sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from oracle_common import load_baseline  # noqa: E402


def main() -> int:
    baseline = load_baseline(BASELINE_PATH)
    io_cfg = baseline["io_bridge"]
    min_tests = int(io_cfg["min_tests_windows"] if os.name == "nt" else io_cfg["min_tests_posix"])

    parser = argparse.ArgumentParser(description="Run MoonPRQL C I/O bridge fault-injection harness.")
    parser.add_argument("--json-report", type=Path, default=None)
    args = parser.parse_args()

    build_res = subprocess.run(
        ["moon", "build", "--frozen", "--deny-warn", "--target", "native", "tests/native"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    if build_res.returncode != 0:
        print(build_res.stdout, end="")
        print(build_res.stderr, end="", file=sys.stderr)
        raise RuntimeError(f"Failed to build tests/native (rc={build_res.returncode})")

    exe_name = "native.exe" if os.name == "nt" else "native"
    exe_candidates = [
        REPO_ROOT / "_build" / "native" / "debug" / "build" / "tests" / "native" / exe_name,
        REPO_ROOT / "_build" / "native" / "debug" / "build" / "tests" / "native" / "native.exe",
        REPO_ROOT / "_build" / "native" / "debug" / "build" / "tests" / "native" / "native",
    ]
    exe_path = next((p for p in exe_candidates if p.is_file()), None)
    if exe_path is None:
        raise FileNotFoundError(f"Built tests/native executable not found among {exe_candidates}")

    with tempfile.TemporaryDirectory(prefix="moonprql_io_bridge_") as td:
        run_res = subprocess.run(
            [str(exe_path), td],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )

    print(run_res.stdout, end="")
    if run_res.stderr:
        print(run_res.stderr, end="", file=sys.stderr)

    m = re.search(r"IO_BRIDGE_SUMMARY passed=(\d+) total=(\d+)", run_res.stdout)
    passed = int(m.group(1)) if m else 0
    total = int(m.group(2)) if m else 0
    ok = run_res.returncode == 0 and m is not None and passed == total and passed >= min_tests

    report = {
        "kind": "io_bridge_report",
        "ok": ok,
        "platform": f"{platform.system().lower()}-{platform.machine().lower()}",
        "passed": passed,
        "total": total,
        "threshold": min_tests,
    }
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))

    if not ok:
        raise RuntimeError(
            f"C I/O bridge fault-injection suite failed: rc={run_res.returncode} "
            f"passed={passed}/{total} (threshold >= {min_tests})"
        )

    print(f"ALL C I/O BRIDGE FAULT-INJECTION TESTS PASSED ({passed}/{total})!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
