#!/usr/bin/env python3
"""Install or verify the hash-locked MoonBit toolchain defined in `scripts/toolchain-lock.json`.

Supports all 4 MoonPRQL CI/release platforms (`windows-x86_64`, `linux-x86_64`, `linux-arm64`,
`macos-arm64`), verifies SHA-256 digests on every downloaded archive, validates exact `moon`/`moonc`
versions, checks repository `NOTICE` against the installed toolchain's `lib/core/NOTICE` via the
exact `moon_executable` path (never leaking host PATH), stages into a sibling temp directory before
replacing a managed install, and refuses to overwrite unmanaged directories or symlinks.
"""

from __future__ import annotations

import argparse
import ctypes
import errno
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.parse
import urllib.request
from typing import Any, Callable
import zipfile

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
LOCK_PATH = SCRIPT_DIR / "toolchain-lock.json"
MANAGED_MARKER = ".moonprql-toolchain-managed"

sys.dont_write_bytecode = True
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from package_cli import safe_extract_tar, safe_extract_zip, validate_notice_bytes  # noqa: E402


def detect_host_platform() -> str:
    sys_name = platform.system().lower()
    raw_arch = platform.machine().lower()
    if raw_arch in ("x86_64", "amd64"):
        arch = "x86_64"
    elif raw_arch in ("arm64", "aarch64"):
        arch = "arm64"
    else:
        raise RuntimeError(f"Unsupported architecture: {platform.machine()!r}")
    if sys_name.startswith("win"):
        os_tag = "windows"
    elif sys_name == "linux":
        os_tag = "linux"
    elif sys_name == "darwin":
        os_tag = "macos"
    else:
        raise RuntimeError(f"Unsupported OS: {platform.system()!r}")
    return f"{os_tag}-{arch}"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def fetch_verified(base_url: str, relative_url: str, dest_file: Path, expected_sha256: str) -> Path:
    dest_file.parent.mkdir(parents=True, exist_ok=True)
    if dest_file.is_file() and sha256_file(dest_file) == expected_sha256:
        print(f"[toolchain] Reusing cached {dest_file.name} (sha256={expected_sha256})", flush=True)
        return dest_file
    quoted_rel = urllib.parse.quote(relative_url, safe="/")
    url = f"{base_url.rstrip('/')}/{quoted_rel}"
    print(f"[toolchain] Downloading {url}", flush=True)
    tmp_path = dest_file.with_suffix(dest_file.suffix + ".part")
    urllib.request.urlretrieve(url, tmp_path)
    actual = sha256_file(tmp_path)
    if actual != expected_sha256:
        tmp_path.unlink(missing_ok=True)
        raise RuntimeError(
            f"SHA-256 mismatch for {dest_file.name}: expected {expected_sha256}, got {actual}"
        )
    tmp_path.replace(dest_file)
    print(f"[toolchain] Verified {dest_file.name} (sha256={actual})", flush=True)
    return dest_file


def extract_archive_safe(archive_path: Path, dest_dir: Path) -> None:
    dest_dir.mkdir(parents=True, exist_ok=True)
    if archive_path.suffix == ".zip":
        with zipfile.ZipFile(archive_path, "r") as zf:
            safe_extract_zip(zf, dest_dir)
    else:
        with tarfile.open(archive_path, "r:*") as tf:
            if sys.version_info >= (3, 12):
                tf.extractall(dest_dir, filter="data")
            else:
                safe_extract_tar(tf, dest_dir, require_normalized_headers=False)


def validate_safe_install_dest(raw_dest: Path, repo_root: Path) -> Path:
    """Validate `--dest` BEFORE resolving symlinks, refusing symlink destinations,
    repository root / ancestors, non-directories, and non-empty unmanaged directories."""
    if raw_dest.is_symlink():
        raise RuntimeError(f"Refusing to install into symlink destination: {raw_dest}")
    # Also check parent components only after rejecting direct symlink on target itself.
    dest = raw_dest.resolve()
    root_res = repo_root.resolve()
    if dest == root_res or dest in root_res.parents:
        raise RuntimeError(f"Refusing to install toolchain into repository root or ancestor: {dest}")
    if dest.exists():
        if not dest.is_dir():
            raise RuntimeError(f"Refusing to overwrite non-directory destination: {dest}")
        entries = list(dest.iterdir())
        if entries and not (dest / MANAGED_MARKER).is_file():
            raise RuntimeError(
                f"Refusing to overwrite non-empty unmanaged directory {dest} "
                f"(missing marker {MANAGED_MARKER!r})"
            )
    return dest


def verify_active_toolchain(lock: dict, env: dict[str, str], repo_root: Path) -> None:
    moon_bin = shutil.which("moon", path=env.get("PATH"))
    moonc_bin = shutil.which("moonc", path=env.get("PATH"))
    if not moon_bin or not moonc_bin:
        raise RuntimeError("Could not locate `moon` and `moonc` on PATH")

    actual_moon = subprocess.check_output([moon_bin, "version"], env=env, text=True).strip().splitlines()[0]
    actual_moonc = subprocess.check_output([moonc_bin, "-v"], env=env, text=True).strip().splitlines()[0]
    if actual_moon != lock["moon"]:
        raise RuntimeError(f"moon version mismatch: expected {lock['moon']!r}, got {actual_moon!r}")
    if actual_moonc != lock["moonc"]:
        raise RuntimeError(f"moonc version mismatch: expected {lock['moonc']!r}, got {actual_moonc!r}")

    # Pass exact `moon_executable` so NOTICE validation NEVER falls back to host process PATH.
    paragraphs = validate_notice_bytes(
        (repo_root / "NOTICE").read_bytes(),
        moon_executable=Path(moon_bin),
    )

    print(
        f"[toolchain] Verified locked toolchain: moon={actual_moon} | moonc={actual_moonc} | "
        f"core NOTICE paragraphs={paragraphs}",
        flush=True,
    )


def atomic_noreplace_rename(src: Path, dst: Path) -> None:
    """Atomically rename `src` to `dst`, failing with `FileExistsError` if `dst` already
    exists (even if `dst` is an empty directory). Never silently overwrites `dst`."""
    if os.name == "nt":
        # Win32 `MoveFileExW(src, dst, 0)` (used by `os.rename` on Windows) fails with
        # ERROR_ALREADY_EXISTS / FileExistsError if `dst` exists as a file or directory.
        os.rename(src, dst)
        return
    if sys.platform.startswith("linux"):
        libc = ctypes.CDLL(None, use_errno=True)
        fn = getattr(libc, "renameat2", None)
        if fn is None:
            raise OSError(errno.ENOTSUP, "renameat2 unavailable for atomic non-replacing rename")
        fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        fn.restype = ctypes.c_int
        AT_FDCWD = -100
        RENAME_NOREPLACE = 1
        rc = fn(AT_FDCWD, os.fsencode(src), AT_FDCWD, os.fsencode(dst), RENAME_NOREPLACE)
        if rc != 0:
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err), str(src), None, str(dst))
        return
    if sys.platform == "darwin":
        libc = ctypes.CDLL(None, use_errno=True)
        fn = getattr(libc, "renamex_np", None)
        if fn is None:
            raise OSError(errno.ENOTSUP, "renamex_np unavailable for atomic non-replacing rename")
        fn.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
        fn.restype = ctypes.c_int
        RENAME_EXCL = 0x00000004
        rc = fn(os.fsencode(src), os.fsencode(dst), RENAME_EXCL)
        if rc != 0:
            err = ctypes.get_errno()
            raise OSError(err, os.strerror(err), str(src), None, str(dst))
        return
    raise OSError(errno.ENOTSUP, f"atomic non-replacing rename unsupported on platform {sys.platform!r}")


def _is_empty_or_managed_dir(path: Path) -> bool:
    if not path.is_dir() or path.is_symlink():
        return False
    entries = list(path.iterdir())
    return not entries or (path / MANAGED_MARKER).is_file()


def swap_staged_toolchain(
    raw_dest: Path,
    stage_dir: Path,
    repo_root: Path,
    *,
    rename_fn: Callable[[Path, Path], Any] | None = None,
    is_managed_fn: Callable[[Path], bool] | None = None,
) -> Path:
    """Re-validate `raw_dest` right before swap, re-verify the moved backup directory
    is empty or managed BEFORE installing or ever deleting it, use atomic non-replacing
    renames so rollback can never clobber a newly-created empty directory, and never
    delete the backup unless the new install is live or rollback succeeded."""
    do_rename = rename_fn if rename_fn is not None else atomic_noreplace_rename
    check_managed = is_managed_fn if is_managed_fn is not None else _is_empty_or_managed_dir
    # Re-validate immediately prior to touching `dest` (closes staging-window TOCTOU).
    dest = validate_safe_install_dest(raw_dest, repo_root)
    backup_root: Path | None = None
    backup_dir: Path | None = None
    backup_safe_to_delete = False

    def restore_backup_or_preserve(reason: str, cause: Exception | None) -> RuntimeError:
        nonlocal backup_safe_to_delete
        assert backup_dir is not None
        try:
            do_rename(backup_dir, dest)
            backup_safe_to_delete = True
            return RuntimeError(f"{reason}; original directory restored intact to {dest}")
        except Exception as restore_exc:
            return RuntimeError(
                f"{reason}; rollback from {backup_dir} failed ({restore_exc}). "
                f"Previous directory preserved intact at recovery path: {backup_dir}"
            )

    try:
        if dest.exists():
            backup_root = Path(tempfile.mkdtemp(prefix=".moonprql_tc_backup_", dir=str(dest.parent)))
            backup_dir = backup_root / "prev"
            do_rename(dest, backup_dir)
            # Re-verify the ACTUAL moved directory AFTER rename to catch files written
            # in the window between `validate_safe_install_dest` and `do_rename(dest, backup_dir)`.
            try:
                is_safe_backup = check_managed(backup_dir)
            except Exception as verify_exc:
                err = restore_backup_or_preserve(
                    f"Failed to verify moved backup directory for {dest}: {verify_exc}",
                    verify_exc,
                )
                raise err from verify_exc
            if not is_safe_backup:
                err = restore_backup_or_preserve(
                    f"Destination {dest} became a non-empty unmanaged directory before swap",
                    None,
                )
                raise err
        try:
            do_rename(stage_dir, dest)
            backup_safe_to_delete = True
            return dest
        except Exception as install_exc:
            if backup_dir is not None and backup_dir.exists():
                try:
                    do_rename(backup_dir, dest)
                    backup_safe_to_delete = True
                except Exception as rollback_exc:
                    raise RuntimeError(
                        f"Failed to install staged toolchain into {dest}: {install_exc}; "
                        f"rollback from {backup_dir} also failed ({rollback_exc}). "
                        f"Previous installation preserved at recovery path: {backup_dir}"
                    ) from install_exc
            raise
    finally:
        if backup_safe_to_delete and backup_root is not None and backup_root.exists():
            shutil.rmtree(backup_root, ignore_errors=True)


def install_from_archives(
    lock: dict,
    bin_archive: Path,
    core_archive: Path,
    raw_dest: Path,
    plat: str,
    repo_root: Path,
    *,
    run_bundle: bool = True,
    before_swap_hook: Callable[[Path], None] | None = None,
    rename_fn: Callable[[Path, Path], Any] | None = None,
) -> Path:
    dest = validate_safe_install_dest(raw_dest, repo_root)
    dest.parent.mkdir(parents=True, exist_ok=True)
    is_win = plat.startswith("windows-")

    stage_root = Path(tempfile.mkdtemp(prefix=".moonprql_tc_stage_", dir=str(dest.parent)))
    stage_dir = stage_root / "toolchain"
    try:
        extract_archive_safe(bin_archive, stage_dir)
        extract_archive_safe(core_archive, stage_dir / "lib")
        (stage_dir / MANAGED_MARKER).write_bytes(f"version={lock['version']}\nplatform={plat}\n".encode("utf-8"))

        bin_dir = stage_dir / "bin"
        if not is_win:
            for f in bin_dir.rglob("*"):
                if f.is_file():
                    f.chmod(f.stat().st_mode | 0o111)
            moonx = bin_dir / "moonx"
            if not moonx.exists():
                try:
                    moonx.symlink_to("moon")
                except OSError:
                    pass

        env = dict(os.environ)
        env["MOON_HOME"] = str(stage_dir)
        env["PATH"] = str(bin_dir) + os.pathsep + env.get("PATH", "")

        if run_bundle:
            moon_exe = str(bin_dir / ("moon.exe" if is_win else "moon"))
            subprocess.run([moon_exe, "-C", str(stage_dir / "lib" / "core"), "bundle", "--all"], env=env, check=True)
        # Verify BEFORE touching any existing installation at `dest`.
        verify_active_toolchain(lock, env, repo_root)

        if before_swap_hook is not None:
            before_swap_hook(dest)

        return swap_staged_toolchain(raw_dest, stage_dir, repo_root, rename_fn=rename_fn)
    finally:
        if stage_root.exists():
            shutil.rmtree(stage_root, ignore_errors=True)


def run_self_test(repo_root: Path, lock_path: Path) -> int:
    """Self-test isolated PATH NOTICE verification, unmanaged-dir protection, and atomic rollback."""
    lock = json.loads(lock_path.read_text(encoding="utf-8"))

    # 1. Verify `verify_active_toolchain` succeeds when process PATH has NO moon at all,
    #    using an isolated env pointing at the real installed toolchain.
    real_moon = shutil.which("moon")
    assert real_moon is not None, "real moon executable required for install_toolchain --self-test"
    real_bin_dir = str(Path(real_moon).resolve().parent)
    old_path = os.environ.get("PATH", "")
    try:
        os.environ["PATH"] = ""
        iso_env = dict(os.environ)
        iso_env["PATH"] = real_bin_dir
        verify_active_toolchain(lock, iso_env, repo_root)
        print("[self-test PASS] isolated PATH NOTICE verification succeeds without host PATH moon")
    finally:
        os.environ["PATH"] = old_path

    with tempfile.TemporaryDirectory(prefix="moonprql_tc_st_") as td:
        tmp = Path(td).resolve()

        # 2. Refuse non-empty unmanaged directory and preserve sentinel file
        unmanaged = tmp / "user_data"
        unmanaged.mkdir()
        sentinel = unmanaged / "important.txt"
        sentinel.write_bytes(b"do-not-delete\n")
        try:
            validate_safe_install_dest(unmanaged, repo_root)
            raise AssertionError("expected validate_safe_install_dest to reject unmanaged directory")
        except RuntimeError as exc:
            assert "unmanaged directory" in str(exc)
        assert sentinel.read_bytes() == b"do-not-delete\n"
        print("[self-test PASS] unmanaged directory refused and sentinel preserved")

        # 3. Refuse repository root
        try:
            validate_safe_install_dest(repo_root, repo_root)
            raise AssertionError("expected validate_safe_install_dest to reject repo root")
        except RuntimeError as exc:
            assert "repository root" in str(exc)
        print("[self-test PASS] repository root destination refused")

        # 4. Failed staging leaves previously managed installation intact
        managed = tmp / "managed_tc"
        managed.mkdir()
        (managed / MANAGED_MARKER).write_bytes(b"version=prev\n")
        prev_file = managed / "keep_me.txt"
        prev_file.write_bytes(b"previous-good-toolchain\n")
        bad_zip = tmp / "corrupt.zip"
        bad_zip.write_bytes(b"not-a-valid-zip")
        try:
            install_from_archives(
                lock, bad_zip, bad_zip, managed, "windows-x86_64", repo_root, run_bundle=False
            )
            raise AssertionError("expected corrupt archive install to fail")
        except Exception:
            pass
        assert prev_file.read_bytes() == b"previous-good-toolchain\n"
        print("[self-test PASS] failed archive leaves previous managed installation intact")

        # 5. Single rename failure rolls back cleanly and cleans up temporary backup dir
        rb_dest = tmp / "rb_managed"
        rb_dest.mkdir()
        (rb_dest / MANAGED_MARKER).write_bytes(b"version=old\n")
        (rb_dest / "keep_me.txt").write_bytes(b"old-ok\n")
        rb_stage = tmp / "rb_stage"
        rb_stage.mkdir()
        (rb_stage / MANAGED_MARKER).write_bytes(b"version=new\n")

        def fail_install_only(src: Path, dst: Path) -> None:
            if src == rb_stage:
                raise OSError("simulated install rename failure")
            atomic_noreplace_rename(src, dst)

        try:
            swap_staged_toolchain(rb_dest, rb_stage, repo_root, rename_fn=fail_install_only)
            raise AssertionError("expected install rename failure")
        except OSError as exc:
            assert "simulated install rename failure" in str(exc)
        assert (rb_dest / "keep_me.txt").read_bytes() == b"old-ok\n"
        assert not list(tmp.glob(".moonprql_tc_backup_*")), "rollback should clean up backup dir"
        print("[self-test PASS] single rename failure restores previous install cleanly")

        # 6. Double rename failure (install + rollback both fail) MUST preserve backup and report recovery path
        dbl_dest = tmp / "dbl_managed"
        dbl_dest.mkdir()
        (dbl_dest / MANAGED_MARKER).write_bytes(b"version=old\n")
        (dbl_dest / "keep_me.txt").write_bytes(b"precious-backup\n")
        dbl_stage = tmp / "dbl_stage"
        dbl_stage.mkdir()
        (dbl_stage / MANAGED_MARKER).write_bytes(b"version=new\n")

        def fail_install_and_rollback(src: Path, dst: Path) -> None:
            if dst == dbl_dest:
                raise OSError("simulated double rename lock")
            atomic_noreplace_rename(src, dst)

        recovery_msg = ""
        try:
            swap_staged_toolchain(dbl_dest, dbl_stage, repo_root, rename_fn=fail_install_and_rollback)
            raise AssertionError("expected double rename failure")
        except RuntimeError as exc:
            recovery_msg = str(exc)
            assert "recovery path:" in recovery_msg, recovery_msg
        preserved_backups = list(tmp.glob(".moonprql_tc_backup_*"))
        assert len(preserved_backups) == 1, f"expected preserved backup dir, got {preserved_backups}"
        recovered_prev = preserved_backups[0] / "prev"
        assert str(recovered_prev) in recovery_msg, recovery_msg
        assert (recovered_prev / "keep_me.txt").read_bytes() == b"precious-backup\n"
        print("[self-test PASS] double rename failure preserves previous backup and reports recovery path")

        # 7. Target directory populated as unmanaged during staging window MUST be refused before swap
        race_dest = tmp / "race_dest"
        race_dest.mkdir()
        # Initially empty (allowed at start of staging), then populated with user file before swap:
        race_sentinel = race_dest / "user_file_created_mid_staging.txt"
        race_sentinel.write_bytes(b"user-owned\n")
        race_stage = tmp / "race_stage"
        race_stage.mkdir()
        (race_stage / MANAGED_MARKER).write_bytes(b"version=new\n")
        try:
            swap_staged_toolchain(race_dest, race_stage, repo_root)
            raise AssertionError("expected re-validation before swap to reject unmanaged dir")
        except RuntimeError as exc:
            assert "unmanaged directory" in str(exc), str(exc)
        assert race_sentinel.read_bytes() == b"user-owned\n"
        print("[self-test PASS] staging-window TOCTOU unmanaged directory mutation refused safely")

        # 8a. Write arriving AFTER final `validate_safe_install_dest` and BEFORE first rename:
        #     moved backup is caught as unmanaged and restored intact to `dest` without deletion!
        sub8a = tmp / "case_8a"
        sub8a.mkdir()
        r8a_dest = sub8a / "empty_then_written"
        r8a_dest.mkdir()
        r8a_stage = sub8a / "stage"
        r8a_stage.mkdir()
        (r8a_stage / MANAGED_MARKER).write_bytes(b"version=new\n")
        injected_8a = {"done": False}

        def race_before_first_rename_8a(src: Path, dst: Path) -> None:
            if src == r8a_dest and not injected_8a["done"]:
                injected_8a["done"] = True
                (r8a_dest / "raced_user_file.txt").write_bytes(b"written-between-check-and-rename\n")
            atomic_noreplace_rename(src, dst)

        try:
            swap_staged_toolchain(r8a_dest, r8a_stage, repo_root, rename_fn=race_before_first_rename_8a)
            raise AssertionError("expected post-rename unmanaged check to abort and restore")
        except RuntimeError as exc:
            assert "restored intact" in str(exc), str(exc)
        assert (r8a_dest / "raced_user_file.txt").read_bytes() == b"written-between-check-and-rename\n"
        assert not list(sub8a.glob(".moonprql_tc_backup_*"))
        print("[self-test PASS] post-check/pre-rename user write caught and restored cleanly")

        # 8b. Same post-check/pre-rename write, plus `dest` becomes occupied before restore:
        #     backup MUST remain intact on disk and recovery path MUST be reported!
        sub8b = tmp / "case_8b"
        sub8b.mkdir()
        r8b_dest = sub8b / "empty_then_written_occupied"
        r8b_dest.mkdir()
        r8b_stage = sub8b / "stage"
        r8b_stage.mkdir()
        (r8b_stage / MANAGED_MARKER).write_bytes(b"version=new\n")
        injected_8b = {"done": False}

        def race_before_first_rename_8b(src: Path, dst: Path) -> None:
            if src == r8b_dest and not injected_8b["done"]:
                injected_8b["done"] = True
                (r8b_dest / "raced_user_file.txt").write_bytes(b"must-survive-occupied\n")
                atomic_noreplace_rename(src, dst)
                # Another process immediately creates an EMPTY directory at `dest` before rollback!
                r8b_dest.mkdir()
                return
            atomic_noreplace_rename(src, dst)

        rec_msg_8b = ""
        try:
            swap_staged_toolchain(r8b_dest, r8b_stage, repo_root, rename_fn=race_before_first_rename_8b)
            raise AssertionError("expected post-rename unmanaged check with empty dir at dest to preserve backup")
        except RuntimeError as exc:
            rec_msg_8b = str(exc)
            assert "recovery path:" in rec_msg_8b, rec_msg_8b
        backups_8b = list(sub8b.glob(".moonprql_tc_backup_*"))
        assert len(backups_8b) == 1, backups_8b
        preserved_8b = backups_8b[0] / "prev"
        assert str(preserved_8b) in rec_msg_8b, rec_msg_8b
        assert (preserved_8b / "raced_user_file.txt").read_bytes() == b"must-survive-occupied\n"
        assert r8b_dest.is_dir() and not list(r8b_dest.iterdir())
        print("[self-test PASS] empty dir appearing before rollback is NOT clobbered; backup preserved & reported")

        # 8c. Backup verification raising PermissionError MUST enter restore/recovery flow!
        sub8c = tmp / "case_8c"
        sub8c.mkdir()
        r8c_dest = sub8c / "unreadable_backup_dest"
        r8c_dest.mkdir()
        (r8c_dest / MANAGED_MARKER).write_bytes(b"version=old\n")
        (r8c_dest / "keep.txt").write_bytes(b"survives-permission-error\n")
        r8c_stage = sub8c / "stage"
        r8c_stage.mkdir()
        (r8c_stage / MANAGED_MARKER).write_bytes(b"version=new\n")

        def raise_perm_err(_p: Path) -> bool:
            raise PermissionError("simulated unreadable backup directory")

        # 8c-1: dest unoccupied -> restored cleanly to dest
        try:
            swap_staged_toolchain(r8c_dest, r8c_stage, repo_root, is_managed_fn=raise_perm_err)
            raise AssertionError("expected PermissionError during backup verify to abort and restore")
        except RuntimeError as exc:
            assert "restored intact" in str(exc), str(exc)
        assert (r8c_dest / "keep.txt").read_bytes() == b"survives-permission-error\n"
        assert not list(sub8c.glob(".moonprql_tc_backup_*"))

        # 8c-2: dest occupied by new empty dir before restore -> backup preserved with recovery path!
        injected_8c = {"done": False}

        def occupy_empty_dir_8c(src: Path, dst: Path) -> None:
            if src == r8c_dest and not injected_8c["done"]:
                injected_8c["done"] = True
                atomic_noreplace_rename(src, dst)
                r8c_dest.mkdir()
                return
            atomic_noreplace_rename(src, dst)

        rec_msg_8c = ""
        try:
            swap_staged_toolchain(
                r8c_dest, r8c_stage, repo_root, rename_fn=occupy_empty_dir_8c, is_managed_fn=raise_perm_err
            )
            raise AssertionError("expected PermissionError + occupied empty dir to report recovery path")
        except RuntimeError as exc:
            rec_msg_8c = str(exc)
            assert "recovery path:" in rec_msg_8c, rec_msg_8c
        backups_8c = list(sub8c.glob(".moonprql_tc_backup_*"))
        assert len(backups_8c) == 1, backups_8c
        preserved_8c = backups_8c[0] / "prev"
        assert str(preserved_8c) in rec_msg_8c, rec_msg_8c
        assert (preserved_8c / "keep.txt").read_bytes() == b"survives-permission-error\n"
        print("[self-test PASS] unreadable backup verification enters restore/recovery flow cleanly")

        # 8d. Direct test of atomic_noreplace_rename refusing to replace an existing empty directory
        sub8d = tmp / "case_8d"
        sub8d.mkdir()
        src8d = sub8d / "src_dir"
        dst8d = sub8d / "existing_empty_dir"
        src8d.mkdir()
        dst8d.mkdir()
        (src8d / "data.txt").write_bytes(b"src\n")
        try:
            atomic_noreplace_rename(src8d, dst8d)
            raise AssertionError("atomic_noreplace_rename MUST refuse to replace an existing empty directory")
        except FileExistsError:
            pass
        assert (src8d / "data.txt").read_bytes() == b"src\n" and dst8d.is_dir()
        print("[self-test PASS] atomic_noreplace_rename refuses overwriting existing empty directory")

    print("ALL INSTALL_TOOLCHAIN SELF-TESTS PASSED!")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Install or verify hash-locked MoonBit toolchain.")
    parser.add_argument("--lock", type=Path, default=LOCK_PATH)
    parser.add_argument(
        "--dest",
        type=Path,
        default=REPO_ROOT / ".toolchain" / "selected",
        help="Destination directory for isolated toolchain installation.",
    )
    parser.add_argument(
        "--cache",
        type=Path,
        default=REPO_ROOT / ".toolchain" / "downloads",
        help="Download cache directory for toolchain archives.",
    )
    parser.add_argument(
        "--platform",
        default=None,
        help="Override host platform key (windows-x86_64|linux-x86_64|linux-arm64|macos-arm64).",
    )
    parser.add_argument(
        "--verify-only",
        action="store_true",
        help="Verify the currently active PATH/MOON_HOME toolchain against toolchain-lock.json without installing.",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run safety and isolated-PATH self-tests for install_toolchain.py.",
    )
    parser.add_argument(
        "--write-github-env",
        action="store_true",
        help="Export MOON_HOME and bin directory to GITHUB_ENV / GITHUB_PATH when running in GitHub Actions.",
    )
    args = parser.parse_args()

    if args.self_test:
        return run_self_test(REPO_ROOT, args.lock)

    lock = json.loads(args.lock.read_text(encoding="utf-8"))
    if args.verify_only:
        verify_active_toolchain(lock, dict(os.environ), REPO_ROOT)
        return 0

    plat = args.platform or detect_host_platform()
    platforms = lock["platforms"]
    if plat not in platforms:
        raise RuntimeError(f"Platform {plat!r} not found in {args.lock}; available: {sorted(platforms)}")
    spec = platforms[plat]
    base_url = lock["base_url"]

    # Validate destination BEFORE downloading archives so invalid paths fail immediately.
    validate_safe_install_dest(args.dest, REPO_ROOT)

    bin_archive = fetch_verified(
        base_url, spec["relative_url"], args.cache / spec["archive"], spec["sha256"]
    )
    core_archive = fetch_verified(
        base_url, spec["core_relative_url"], args.cache / spec["core_archive"], spec["core_sha256"]
    )

    dest = install_from_archives(lock, bin_archive, core_archive, args.dest, plat, REPO_ROOT)
    bin_dir = dest / "bin"

    if args.write_github_env:
        gh_env = os.environ.get("GITHUB_ENV")
        gh_path = os.environ.get("GITHUB_PATH")
        if gh_env:
            with open(gh_env, "a", encoding="utf-8", newline="\n") as f:
                f.write(f"MOON_HOME={dest}\n")
        if gh_path:
            with open(gh_path, "a", encoding="utf-8", newline="\n") as f:
                f.write(f"{bin_dir}\n")
        print(f"[toolchain] Exported MOON_HOME={dest} and PATH+={bin_dir} to GitHub Actions.", flush=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
