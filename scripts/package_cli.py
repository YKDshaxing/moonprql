#!/usr/bin/env python3
"""Build and package reproducible MoonPRQL release CLI archives with binary-header validation,
SHA256SUMS, and build-info.json."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import platform
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from build_cli import (  # noqa: E402
    build_cli,
    inspect_binary_platform,
    native_binary_filename,
    read_moon_mod_metadata,
    smoke_test_cli,
)

REPO_ROOT = SCRIPT_DIR.parent
FIXED_ZIP_TIME = (2026, 1, 1, 0, 0, 0)
SUPPORTED_PLATFORMS = (
    "windows-x86_64",
    "linux-x86_64",
    "linux-arm64",
    "macos-arm64",
)


def detect_host_platform() -> str:
    sys_name = platform.system().lower()
    raw_arch = platform.machine().lower()
    if raw_arch in ("x86_64", "amd64"):
        arch = "x86_64"
    elif raw_arch in ("arm64", "aarch64"):
        arch = "arm64"
    else:
        raise RuntimeError(f"Unsupported host architecture: {platform.machine()!r}")

    if sys_name.startswith("win"):
        os_tag = "windows"
    elif sys_name == "linux":
        os_tag = "linux"
    elif sys_name == "darwin":
        os_tag = "macos"
    else:
        raise RuntimeError(f"Unsupported host OS: {platform.system()!r}")

    plat = f"{os_tag}-{arch}"
    if plat not in SUPPORTED_PLATFORMS:
        raise RuntimeError(f"Unsupported host platform {plat!r}; supported: {', '.join(SUPPORTED_PLATFORMS)}")
    return plat


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def capture_cmd_line(cmd: list[str], cwd: Path) -> str:
    res = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, check=False)
    if res.returncode != 0:
        return "unknown"
    out = (res.stdout or res.stderr).strip()
    return out.splitlines()[0].strip() if out else "unknown"


def capture_git_info(repo_root: Path) -> tuple[str, bool | None]:
    commit = capture_cmd_line(["git", "rev-parse", "HEAD"], repo_root)
    if commit == "unknown":
        return "unknown", None
    st = subprocess.run(["git", "status", "--porcelain"], cwd=repo_root, capture_output=True, text=True, check=False)
    if st.returncode != 0:
        return commit, None
    return commit, bool(st.stdout.strip())


def validate_safe_archive_member_path(
    raw_name: str,
    dest_root: Path,
    *,
    allow_dir_trailing_slash: bool = False,
) -> tuple[Path, str]:
    if not raw_name or raw_name.startswith("/") or raw_name.startswith("\\"):
        raise RuntimeError(f"Unsafe absolute archive member path: {raw_name!r}")
    if "\\" in raw_name:
        raise RuntimeError(f"Archive member must use POSIX forward slashes: {raw_name!r}")
    if allow_dir_trailing_slash and raw_name.endswith("/"):
        trimmed = raw_name[:-1]
    else:
        trimmed = raw_name
    if not trimmed:
        raise RuntimeError(f"Empty archive member path: {raw_name!r}")
    parts = trimmed.split("/")
    for seg in parts:
        if seg in ("", ".", ".."):
            raise RuntimeError(f"Archive member contains forbidden path segment {seg!r}: {raw_name!r}")
        if seg.endswith(".") or seg.endswith(" "):
            raise RuntimeError(
                f"Archive member segment has Windows-ambiguous trailing dot/space {seg!r}: {raw_name!r}"
            )
        if ":" in seg:
            raise RuntimeError(f"Archive member segment contains forbidden colon {seg!r}: {raw_name!r}")
        if any(ord(ch) < 0x20 for ch in seg):
            raise RuntimeError(f"Archive member segment contains control character: {raw_name!r}")
    canonical_rel = "/".join(parts)
    resolved_root = dest_root.resolve()
    resolved_dest = (resolved_root / canonical_rel).resolve()
    try:
        resolved_dest.relative_to(resolved_root)
    except ValueError as exc:
        raise RuntimeError(f"Archive member resolves outside extraction root: {raw_name!r}") from exc
    return resolved_dest, canonical_rel


def safe_extract_zip(zf: zipfile.ZipFile, dest_root: Path) -> list[str]:
    """Validate and extract regular files from a ZIP archive identically across Python versions,
    rejecting path traversal, dot/space/colon/control segments, symlinks, malformed dir/file types,
    and duplicate/case-colliding destinations."""
    seen_dest_keys: set[str] = set()
    file_names: list[str] = []
    dest_root.mkdir(parents=True, exist_ok=True)
    for zi in zf.infolist():
        name = zi.filename
        mode_type = stat.S_IFMT(zi.external_attr >> 16)
        if mode_type == stat.S_IFLNK:
            raise RuntimeError(f"ZIP archive contains forbidden symlink entry: {name!r}")
        if mode_type not in (0, stat.S_IFREG, stat.S_IFDIR):
            raise RuntimeError(f"ZIP archive contains unsupported special file type ({oct(mode_type)}): {name!r}")
        if zi.is_dir():
            if mode_type == stat.S_IFREG:
                raise RuntimeError(f"ZIP directory entry has regular-file mode bits: {name!r}")
            out_dir, _ = validate_safe_archive_member_path(name, dest_root, allow_dir_trailing_slash=True)
            out_dir.mkdir(parents=True, exist_ok=True)
            continue
        if mode_type == stat.S_IFDIR:
            raise RuntimeError(f"ZIP non-directory entry has directory mode bits: {name!r}")
        out_path, canonical_rel = validate_safe_archive_member_path(name, dest_root)
        dest_key = canonical_rel.casefold()
        if dest_key in seen_dest_keys:
            raise RuntimeError(f"Duplicate or case-colliding ZIP destination path: {name!r} ({canonical_rel!r})")
        seen_dest_keys.add(dest_key)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_bytes(zf.read(zi))
        unix_mode = (zi.external_attr >> 16) & 0o777
        if os.name != "nt" and unix_mode:
            os.chmod(out_path, unix_mode)
        file_names.append(canonical_rel)
    return sorted(file_names)


def safe_extract_tar(
    tf: tarfile.TarFile,
    dest_root: Path,
    *,
    require_normalized_headers: bool = False,
) -> list[str]:
    """Validate and extract regular files/directories from a tar archive identically on all Python 3.9+ versions,
    rejecting path traversal, dot/space/colon/control segments, non-regular entries, and duplicate/case-colliding destinations."""
    seen_dest_keys: set[str] = set()
    file_names: list[str] = []
    dest_root.mkdir(parents=True, exist_ok=True)
    for member in tf.getmembers():
        if member.type == tarfile.XGLTYPE:
            continue
        name = member.name
        if require_normalized_headers and (
            member.uid != 0
            or member.gid != 0
            or member.mtime != 0
            or member.uname != ""
            or member.gname != ""
        ):
            raise RuntimeError(
                f"Non-normalized tar header on {name!r}: uid={member.uid} gid={member.gid} "
                f"mtime={member.mtime} uname={member.uname!r} gname={member.gname!r}"
            )
        if member.isdir():
            out_dir, _ = validate_safe_archive_member_path(name, dest_root, allow_dir_trailing_slash=True)
            out_dir.mkdir(parents=True, exist_ok=True)
            continue
        if not member.isreg():
            raise RuntimeError(
                f"Tar archive contains forbidden non-regular entry {name!r} (type={member.type!r})"
            )
        out_path, canonical_rel = validate_safe_archive_member_path(name, dest_root)
        dest_key = canonical_rel.casefold()
        if dest_key in seen_dest_keys:
            raise RuntimeError(f"Duplicate or case-colliding tar destination path: {name!r} ({canonical_rel!r})")
        seen_dest_keys.add(dest_key)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        src = tf.extractfile(member)
        if src is None:
            raise RuntimeError(f"Failed to read regular tar member {name!r}")
        with src:
            out_path.write_bytes(src.read())
        if os.name != "nt":
            perm = member.mode & 0o777
            os.chmod(out_path, perm if perm else 0o644)
        file_names.append(canonical_rel)
    return sorted(file_names)


REQUIRED_SIMDUTF_MIT_BLOCK = (
    b"Copyright 2021 The simdutf authors\n\n"
    b"Permission is hereby granted, free of charge, to any person obtaining a copy of\n"
    b"this software and associated documentation files (the \"Software\"), to deal in\n"
    b"the Software without restriction, including without limitation the rights to\n"
    b"use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of\n"
    b"the Software, and to permit persons to whom the Software is furnished to do so,\n"
    b"subject to the following conditions:\n\n"
    b"The above copyright notice and this permission notice shall be included in all\n"
    b"copies or substantial portions of the Software.\n\n"
    b"THE SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\n"
    b"IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS\n"
    b"FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR\n"
    b"COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER\n"
    b"IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN\n"
    b"CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE."
)


def locate_toolchain_credits() -> Path | None:
    """Locate CREDITS.md strictly from the active MoonBit installation root without falling back to stale ~/.moon."""
    moon_home = os.environ.get("MOON_HOME", "").strip()
    if moon_home:
        cand = Path(moon_home) / "CREDITS.md"
        return cand if cand.is_file() else None
    for tool in ("moon", "moonc"):
        resolved = shutil.which(tool)
        if resolved:
            p = Path(resolved).resolve()
            root = p.parent.parent if p.parent.name.lower() == "bin" else p.parent
            cand = root / "CREDITS.md"
            return cand if cand.is_file() else None
    fallback = Path.home() / ".moon" / "CREDITS.md"
    return fallback if fallback.is_file() else None


def extract_simdutf_section_from_credits(credits_bytes: bytes) -> bytes:
    """Extract only the simdutf license section under `## Licenses` from MoonBit CREDITS.md."""
    text = credits_bytes.replace(b"\r\n", b"\n").decode("utf-8")
    m = re.search(
        r"(?ms)^-\s+[^\n]*github\.com/simdutf/simdutf[^\n]*\n(.*?)(?=^\s*-\s+\S|\n##\s+|\Z)",
        text,
    )
    if not m:
        raise RuntimeError("Could not locate `simdutf` license section in MoonBit toolchain CREDITS.md")
    body = m.group(1).strip()
    if "Copyright" not in body or "Permission is hereby granted" not in body or "THE SOFTWARE IS PROVIDED" not in body:
        raise RuntimeError(
            "Extracted `simdutf` section from MoonBit toolchain CREDITS.md is missing copyright/permission/disclaimer text"
        )
    return body.encode("utf-8")


def validate_notice_bytes(raw: bytes, *, require_toolchain_credits: bool = False) -> None:
    if b"\r\n" in raw:
        raise RuntimeError("NOTICE contains CRLF; pure LF is required")
    if b"International Digital Economy Academy" not in raw:
        raise RuntimeError("NOTICE missing required moonbitlang/core IDEA attribution")
    if REQUIRED_SIMDUTF_MIT_BLOCK not in raw:
        raise RuntimeError("NOTICE missing full verbatim simdutf MIT license block")
    credits_path = locate_toolchain_credits()
    if credits_path is None:
        if require_toolchain_credits:
            raise RuntimeError(
                "Active MoonBit toolchain CREDITS.md not found; cannot verify simdutf notice against build toolchain"
            )
        return
    tc_block = extract_simdutf_section_from_credits(credits_path.read_bytes())
    if tc_block not in raw:
        raise RuntimeError(
            f"NOTICE simdutf MIT section differs from active toolchain CREDITS.md ({credits_path})"
        )


def build_archive_entries(
    repo_root: Path,
    binary_path: Path,
    version: str,
    plat: str,
    *,
    require_toolchain_credits: bool = True,
) -> list[tuple[str, bytes, int]]:
    is_windows = plat.startswith("windows-")
    bin_name = native_binary_filename(is_windows=is_windows)
    prefix = f"moonprql-v{version}-{plat}"
    entries: list[tuple[str, bytes, int]] = [
        (f"{prefix}/{bin_name}", binary_path.read_bytes(), 0o755),
    ]
    for doc_name in ("LICENSE", "NOTICE", "README.md", "CHANGELOG.md"):
        doc_path = repo_root / doc_name
        if not doc_path.is_file():
            raise FileNotFoundError(f"Required release file missing: {doc_path}")
        raw = doc_path.read_bytes()
        if b"\r\n" in raw:
            raise RuntimeError(f"CRLF detected in release payload file {doc_path}; pure LF is required")
        if doc_name == "NOTICE":
            validate_notice_bytes(raw, require_toolchain_credits=require_toolchain_credits)
        entries.append((f"{prefix}/{doc_name}", raw, 0o644))
    entries.sort(key=lambda item: item[0])
    return entries


def write_deterministic_zip(archive_path: Path, entries: list[tuple[str, bytes, int]]) -> None:
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive_path, mode="w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for arcname, data, mode in entries:
            zi = zipfile.ZipInfo(filename=arcname, date_time=FIXED_ZIP_TIME)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.create_system = 3  # Unix external attributes
            zi.external_attr = (stat.S_IFREG | mode) << 16
            zf.writestr(zi, data)


def write_deterministic_targz(archive_path: Path, entries: list[tuple[str, bytes, int]]) -> None:
    archive_path.parent.mkdir(parents=True, exist_ok=True)
    tar_buf = io.BytesIO()
    with tarfile.open(fileobj=tar_buf, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        for arcname, data, mode in entries:
            ti = tarfile.TarInfo(name=arcname)
            ti.size = len(data)
            ti.mtime = 0
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.uname = ""
            ti.gname = ""
            ti.type = tarfile.REGTYPE
            tf.addfile(ti, io.BytesIO(data))
    with archive_path.open("wb") as raw_f:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw_f, mtime=0, compresslevel=9) as gz:
            gz.write(tar_buf.getvalue())


def write_archive(archive_path: Path, entries: list[tuple[str, bytes, int]], is_windows: bool) -> None:
    if is_windows:
        write_deterministic_zip(archive_path, entries)
    else:
        write_deterministic_targz(archive_path, entries)


def verify_packaged_release(
    out_dir: Path,
    archive_path: Path,
    entries: list[tuple[str, bytes, int]],
    version: str,
    plat: str,
) -> None:
    is_windows = plat.startswith("windows-")
    bin_name = native_binary_filename(is_windows=is_windows)
    expected_prefix = f"moonprql-v{version}-{plat}"
    expected_names = sorted(name for name, _, _ in entries)

    # 1. Double-pack byte-for-byte archive reproducibility check for the built binary & payload
    with tempfile.TemporaryDirectory(prefix="moonprql_repro_") as tmpdir:
        repro_path = Path(tmpdir) / archive_path.name
        write_archive(repro_path, entries, is_windows=is_windows)
        h1 = sha256_file(archive_path)
        h2 = sha256_file(repro_path)
        if h1 != h2:
            raise RuntimeError(f"Non-deterministic archive detected: {h1} != {h2}")

    # 2. Verify SHA256SUMS and build-info.json
    sums_path = out_dir / "SHA256SUMS"
    sums_raw = sums_path.read_bytes()
    if b"\r\n" in sums_raw:
        raise RuntimeError("SHA256SUMS must use LF line endings")
    expected_sum_line = f"{h1}  {archive_path.name}"
    sum_lines = [ln for ln in sums_raw.decode("utf-8").splitlines() if ln.strip()]
    if sum_lines != [expected_sum_line]:
        raise RuntimeError(f"SHA256SUMS mismatch: got {sum_lines!r}, expected {[expected_sum_line]!r}")

    info_path = out_dir / "build-info.json"
    info_raw = info_path.read_bytes()
    if b"\r\n" in info_raw:
        raise RuntimeError("build-info.json must use LF line endings")
    info = json.loads(info_raw.decode("utf-8"))
    if (
        info.get("version") != version
        or info.get("platform") != plat
        or info.get("binary_platform") != plat
        or info.get("archive_sha256") != h1
    ):
        raise RuntimeError(f"build-info.json metadata mismatch: {info}")
    for key in ("moon_version", "moonc_version"):
        val = info.get(key)
        if not isinstance(val, str) or not val.strip() or val.strip() == "unknown":
            raise RuntimeError(f"build-info.json missing real {key}: {info}")

    # 3. Safe unpack into clean temp directory and verify binary header + permissions + real-fs smoke test
    with tempfile.TemporaryDirectory(prefix="moonprql_unpack_") as tmpdir:
        extract_root = Path(tmpdir)
        if is_windows:
            with zipfile.ZipFile(archive_path, "r") as zf:
                actual_names = safe_extract_zip(zf, extract_root)
        else:
            with tarfile.open(archive_path, "r:gz") as tf:
                actual_names = safe_extract_tar(tf, extract_root, require_normalized_headers=True)

        if actual_names != expected_names:
            raise RuntimeError(f"Archive inventory mismatch: {actual_names} != {expected_names}")

        entry_map = {name: data for name, data, _ in entries}
        for doc_name in ("LICENSE", "NOTICE"):
            extracted_doc = extract_root / expected_prefix / doc_name
            if not extracted_doc.is_file():
                raise RuntimeError(f"Expected unpacked {doc_name} missing: {extracted_doc}")
            actual_doc = extracted_doc.read_bytes()
            if actual_doc != entry_map[f"{expected_prefix}/{doc_name}"]:
                raise RuntimeError(f"Unpacked {doc_name} differs byte-for-byte from repository original")
            if doc_name == "NOTICE":
                validate_notice_bytes(actual_doc, require_toolchain_credits=True)

        extracted_bin = extract_root / expected_prefix / bin_name
        if not extracted_bin.is_file():
            raise RuntimeError(f"Expected unpacked binary missing: {extracted_bin}")
        if not is_windows:
            if (extract_root / expected_prefix / "moonprql.exe").exists():
                raise RuntimeError("Unix archive must not contain moonprql.exe")
            mode = extracted_bin.stat().st_mode
            if not (mode & stat.S_IXUSR):
                raise RuntimeError(f"Unix binary missing executable bit: mode={oct(mode)}")

        actual_bin_plat = inspect_binary_platform(extracted_bin)
        if actual_bin_plat != plat:
            raise RuntimeError(
                f"Unpacked binary header platform {actual_bin_plat!r} does not match target platform {plat!r}"
            )

        smoke_test_cli(extracted_bin, version)


def main() -> int:
    parser = argparse.ArgumentParser(description="Package MoonPRQL release CLI for the current host platform.")
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument(
        "--platform",
        default=None,
        choices=SUPPORTED_PLATFORMS,
        help="Target platform label (must match current host OS, CPU arch, and built executable header).",
    )
    parser.add_argument("--out-dir", type=Path, default=None, help="Output directory (default: _build/dist/<platform>).")
    parser.add_argument("--verify", action="store_true", help="Run double-pack reproducibility and unpacked binary smoke tests.")
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    host_plat = detect_host_platform()
    plat = args.platform or host_plat
    if plat != host_plat:
        raise RuntimeError(
            f"Requested --platform {plat!r} does not match current host {host_plat!r}; "
            "cross-labeling host binaries is forbidden."
        )

    pkg_name, version = read_moon_mod_metadata(repo_root)
    out_dir = args.out_dir.resolve() if args.out_dir else (repo_root / "_build" / "dist" / plat)
    out_dir.mkdir(parents=True, exist_ok=True)

    stage_dir = repo_root / "_build" / "cli-stage" / plat
    binary_path, _ = build_cli(repo_root, out_dir=stage_dir, skip_smoke=False)
    binary_plat = inspect_binary_platform(binary_path)
    if binary_plat != plat:
        raise RuntimeError(
            f"Built executable header reports {binary_plat!r}, which does not match requested platform {plat!r}; "
            "refusing to package a mismatched binary."
        )

    is_windows = plat.startswith("windows-")
    ext = "zip" if is_windows else "tar.gz"
    archive_name = f"moonprql-v{version}-{plat}.{ext}"
    archive_path = out_dir / archive_name

    entries = build_archive_entries(repo_root, binary_path, version, plat)
    write_archive(archive_path, entries, is_windows=is_windows)

    archive_sha = sha256_file(archive_path)
    binary_sha = sha256_file(binary_path)
    git_commit, git_dirty = capture_git_info(repo_root)
    moon_ver = capture_cmd_line(["moon", "version"], repo_root)
    moonc_ver = capture_cmd_line(["moonc", "-v"], repo_root)

    sums_path = out_dir / "SHA256SUMS"
    sums_path.write_bytes(f"{archive_sha}  {archive_name}\n".encode("utf-8"))

    build_info = {
        "archive": archive_name,
        "archive_sha256": archive_sha,
        "binary": native_binary_filename(is_windows=is_windows),
        "binary_platform": binary_plat,
        "binary_sha256": binary_sha,
        "git_commit": git_commit,
        "git_dirty": git_dirty,
        "host_arch": platform.machine(),
        "host_os": platform.system(),
        "moon_version": moon_ver,
        "moonc_version": moonc_ver,
        "package": pkg_name,
        "platform": plat,
        "version": version,
    }
    info_path = out_dir / "build-info.json"
    info_path.write_bytes((json.dumps(build_info, indent=2, sort_keys=True) + "\n").encode("utf-8"))

    if args.verify:
        verify_packaged_release(out_dir, archive_path, entries, version, plat)
        print(f"Verified reproducible release archive + unpacked smoke test: {archive_path}")

    print(f"Packaged {archive_name} ({archive_path.stat().st_size} bytes, sha256={archive_sha})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
