#!/usr/bin/env python3
"""Build or verify the MoonPRQL Web Studio and JS SDK ES Module bundles."""

from __future__ import annotations

import argparse
import hashlib
import os
import subprocess
import sys
import tempfile
from pathlib import Path

sys.dont_write_bytecode = True
from package_cli import validate_notice_bytes  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
BUILD_ARTIFACT = REPO_ROOT / "_build" / "js" / "release" / "build" / "cmd" / "studio" / "studio.js"
STUDIO_DIR = REPO_ROOT / "examples" / "web-studio"
JS_SDK_DIR = REPO_ROOT / "js"
BUNDLE_DESTS = (
    STUDIO_DIR / "dist" / "moonprql_studio.js",
    JS_SDK_DIR / "dist" / "moonprql_studio.js",
)
LEGAL_DEST_DIRS = (STUDIO_DIR, JS_SDK_DIR)
LEGAL_FILES = ("LICENSE", "NOTICE")
ATTRIBUTION_BANNER = (
    b"/*!\n"
    b" * MoonPRQL Web Studio & JS SDK Engine (YKDshaxing/moonprql)\n"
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
    parser = argparse.ArgumentParser(description="Build or check the MoonPRQL Web Studio & JS SDK ESM bundles.")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Run incremental moon build and fail if dist/moonprql_studio.js or legal mirrors are missing or out of date.",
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
        for dest in BUNDLE_DESTS:
            if not dest.is_file():
                print(
                    f"error: studio/sdk bundle missing: {dest}\n"
                    "hint: run `python scripts/build_web_studio.py`",
                    file=sys.stderr,
                )
                return 1
            dist_bytes = dest.read_bytes()
            dist_hash = sha256_bytes(dist_bytes)
            if dist_bytes != built_bytes:
                print(
                    f"error: studio/sdk bundle is stale: {dest}\n"
                    f"  built sha256: {built_hash} ({len(built_bytes)} bytes)\n"
                    f"  dist  sha256: {dist_hash} ({len(dist_bytes)} bytes)\n"
                    "hint: run `python scripts/build_web_studio.py`",
                    file=sys.stderr,
                )
                return 1
        for dest_dir in LEGAL_DEST_DIRS:
            for name, expected_bytes in legal_payloads.items():
                mirror = dest_dir / name
                if not mirror.is_file():
                    print(
                        f"error: legal mirror missing: {mirror}\n"
                        "hint: run `python scripts/build_web_studio.py`",
                        file=sys.stderr,
                    )
                    return 1
                if mirror.read_bytes() != expected_bytes:
                    print(
                        f"error: legal mirror is stale: {mirror}\n"
                        "hint: run `python scripts/build_web_studio.py`",
                        file=sys.stderr,
                    )
                    return 1
        print(
            f"OK: {len(BUNDLE_DESTS)} bundles and legal mirrors match build "
            f"({len(built_bytes)} bytes, sha256={built_hash[:12]})"
        )
        return 0

    for dest in BUNDLE_DESTS:
        atomic_write_bytes(dest, built_bytes)
    for dest_dir in LEGAL_DEST_DIRS:
        for name, expected_bytes in legal_payloads.items():
            atomic_write_bytes(dest_dir / name, expected_bytes)
    print(
        f"Built {len(BUNDLE_DESTS)} bundles and synced LICENSE/NOTICE "
        f"({len(built_bytes)} bytes, sha256={built_hash[:12]})"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
