#!/usr/bin/env python3
"""Build or verify the MoonPRQL Web Studio JS ES Module bundle."""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
from package_cli import validate_notice_bytes  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_ARTIFACT = REPO_ROOT / "_build" / "js" / "release" / "build" / "cmd" / "studio" / "studio.js"
STUDIO_DIR = REPO_ROOT / "examples" / "web-studio"
DIST_DIR = STUDIO_DIR / "dist"
DIST_BUNDLE = DIST_DIR / "moonprql_studio.js"
LEGAL_FILES = ("LICENSE", "NOTICE")
ATTRIBUTION_BANNER = (
    b"/*!\n"
    b" * MoonPRQL Web Studio Engine (YKDshaxing/moonprql)\n"
    b" * Copyright 2026 YKDshaxing. Licensed under the Apache License, Version 2.0.\n"
    b" *\n"
    b" * Incorporates compiled code from moonbitlang/core (Apache-2.0):\n"
    b" * This product includes software developed at\n"
    b" * International Digital Economy Academy (https://www.idea.edu.cn/).\n"
    b" *\n"
    b" * Full license and third-party notices are distributed in LICENSE and NOTICE.\n"
    b" */\n"
)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def run_moon_build() -> None:
    cmd = ["moon", "build", "--release", "--target", "js", "--frozen", "--deny-warn", "cmd/studio"]
    res = subprocess.run(cmd, cwd=REPO_ROOT, check=False)
    if res.returncode != 0:
        raise SystemExit(res.returncode)
    if not BUILD_ARTIFACT.is_file():
        print(f"error: expected MoonBit JS artifact not found: {BUILD_ARTIFACT}", file=sys.stderr)
        raise SystemExit(1)


def atomic_write_bytes(dest: Path, data: bytes) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".moonprql_studio.", suffix=".tmp", dir=str(dest.parent))
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_name, dest)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description="Build or check the MoonPRQL Web Studio ESM bundle.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Run incremental moon build and fail if dist/moonprql_studio.js is missing or out of date.",
    )
    args = parser.parse_args()

    legal_payloads: dict[str, bytes] = {}
    for name in LEGAL_FILES:
        src = REPO_ROOT / name
        if not src.is_file():
            print(f"error: required legal file missing: {src}", file=sys.stderr)
            return 1
        legal_payloads[name] = src.read_bytes()
    validate_notice_bytes(legal_payloads["NOTICE"])

    run_moon_build()
    raw_built = BUILD_ARTIFACT.read_bytes()
    if not raw_built:
        print(f"error: built JS artifact is empty: {BUILD_ARTIFACT}", file=sys.stderr)
        return 1
    built_bytes = ATTRIBUTION_BANNER + raw_built
    built_hash = sha256_bytes(built_bytes)

    if args.check:
        if not DIST_BUNDLE.is_file():
            print(
                f"error: studio bundle missing: {DIST_BUNDLE}\n"
                "hint: run `python scripts/build_web_studio.py`",
                file=sys.stderr,
            )
            return 1
        dist_bytes = DIST_BUNDLE.read_bytes()
        dist_hash = sha256_bytes(dist_bytes)
        if dist_bytes != built_bytes:
            print(
                f"error: studio bundle is stale: {DIST_BUNDLE}\n"
                f"  built sha256: {built_hash} ({len(built_bytes)} bytes)\n"
                f"  dist  sha256: {dist_hash} ({len(dist_bytes)} bytes)\n"
                "hint: run `python scripts/build_web_studio.py`",
                file=sys.stderr,
            )
            return 1
        for name, expected_bytes in legal_payloads.items():
            mirror = STUDIO_DIR / name
            if not mirror.is_file():
                print(
                    f"error: studio legal mirror missing: {mirror}\n"
                    "hint: run `python scripts/build_web_studio.py`",
                    file=sys.stderr,
                )
                return 1
            if mirror.read_bytes() != expected_bytes:
                print(
                    f"error: studio legal mirror is stale: {mirror}\n"
                    "hint: run `python scripts/build_web_studio.py`",
                    file=sys.stderr,
                )
                return 1
        print(f"OK: {DIST_BUNDLE} and legal files match build ({len(built_bytes)} bytes, sha256={built_hash[:12]})")
        return 0

    atomic_write_bytes(DIST_BUNDLE, built_bytes)
    for name, expected_bytes in legal_payloads.items():
        atomic_write_bytes(STUDIO_DIR / name, expected_bytes)
    print(f"Built {DIST_BUNDLE} and synced LICENSE/NOTICE ({len(built_bytes)} bytes, sha256={built_hash[:12]})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
