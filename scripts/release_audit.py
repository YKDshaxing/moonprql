#!/usr/bin/env python3
"""Clean-source release audit for YKDshaxing/moonprql: metadata, LF, README links,
fresh moon package exact inventory & duplicate/type safety, isolated 3-target check/test,
isolated external consumer 3-target raw-byte determinism, and bounded verification of all 4 runnable examples."""

from __future__ import annotations

import argparse
import json
import os
import re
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

from build_cli import EXPECTED_TARGETS, build_cli, read_moon_mod_metadata, verify_version_sync  # noqa: E402
from oracle_diff import execute_sqlite_bounded  # noqa: E402
from package_cli import (  # noqa: E402
    safe_extract_tar,
    safe_extract_zip,
    validate_notice_bytes,
    validate_safe_archive_member_path,
)

REPO_ROOT = SCRIPT_DIR.parent
THREE_TARGETS = ("wasm-gc", "js", "native")
LIBRARY_PACKAGES = ("syntax", "rq", "semantic", "sql", "lineage", "cli")
FORBIDDEN_PACKAGE_PREFIXES = (
    "PLAN.md",
    ".agents/",
    ".github/",
    ".toolchain/",
    "cmd/",
    "docs/",
    "examples/",
    "js/",
    "scripts/",
    "testdata/",
    "tests/",
    "_build/",
    ".mooncakes/",
)
TEXT_EXTENSIONS = {
    ".mbt",
    ".mbti",
    ".mod",
    ".pkg",
    ".work",
    ".md",
    ".yml",
    ".yaml",
    ".json",
    ".sql",
    ".prql",
    ".py",
    ".js",
    ".mjs",
    ".ts",
    ".html",
    ".css",
    ".c",
}
TEXT_BASENAMES = {"LICENSE", "NOTICE", ".gitignore", ".gitattributes", ".moonignore", ".nojekyll"}

CONSUMER_MAIN_MBT = r'''///|
fn main {
  let prql =
    #|from e=employees
    #|filter e.active == 1
    #|join side:left d=departments (e.dept_id == d.id)
    #|derive { total_comp = e.salary + (e.bonus ?? 0) }
    #|group { d.name } (
    #|  aggregate {
    #|    headcount = count this,
    #|    avg_comp = average total_comp,
    #|  }
    #|)
    #|sort { -avg_comp, name }
    #|take 3
    #|
  println("VERSION=" + @moonprql.version())
  match @moonprql.format(prql) {
    Ok(fmt_out) => println("FMT_BEGIN\n" + fmt_out + "FMT_END")
    Err(e) => abort("format failed: " + e.message)
  }
  let dialects : Array[@sql.Dialect] = [
    @sql.Dialect::Generic,
    @sql.Dialect::Sqlite,
    @sql.Dialect::Postgres,
    @sql.Dialect::Mysql,
    @sql.Dialect::Duckdb,
    @sql.Dialect::Clickhouse,
    @sql.Dialect::Bigquery,
    @sql.Dialect::Ansi,
    @sql.Dialect::Mssql,
    @sql.Dialect::Snowflake,
    @sql.Dialect::Redshift,
    @sql.Dialect::Glaredb,
    @sql.Dialect::Oracle,
  ]
  for d in dialects {
    let opts = @sql.CompileOptions::for_dialect(d)
    match @moonprql.compile_with_options(prql, opts) {
      Ok(sql_out) => println("DIALECT=" + d.as_str() + "\n" + sql_out)
      Err(e) => abort("compile failed for " + d.as_str() + ": " + e.message())
    }
  }
  match @moonprql.lineage_to_json(prql) {
    Ok(lin_json) => println("LINEAGE=" + lin_json)
    Err(e) => abort("lineage failed: " + e.message)
  }
  let strict_sem : @moonprql.SemanticPolicy = {
    ..@moonprql.SemanticPolicy::default(),
    strict_duplicate_aliases: true,
  }
  let bag_sql : @moonprql.SqlPolicy = {
    ..@moonprql.SqlPolicy::default(),
    sqlite_profile: @sql.SqliteProfile::Minimal,
    intersect_mode: @sql.IntersectMode::BagAll,
  }
  match
    @moonprql.compile_with_policy(
      "from a | select { id } | intersect (from b | select { id })",
      @sql.CompileOptions::for_dialect(@sql.Dialect::Sqlite),
      strict_sem,
      bag_sql,
    ) {
    Ok(pol_sql) => println("POLICY_SQL=" + pol_sql)
    Err(e) => abort("policy compile failed: " + e.message())
  }
}
'''


def run_cmd(
    cmd: list[str],
    cwd: Path,
    *,
    capture_bytes: bool = False,
) -> subprocess.CompletedProcess[bytes] | subprocess.CompletedProcess[str]:
    if capture_bytes:
        return subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    return subprocess.run(cmd, cwd=cwd, encoding="utf-8", errors="backslashreplace", capture_output=True, check=False)


def check_metadata_and_lf(repo_root: Path) -> tuple[str, str]:
    pkg_name, version = read_moon_mod_metadata(repo_root)
    verify_version_sync(repo_root)

    mod_text = (repo_root / "moon.mod").read_text(encoding="utf-8")
    for required_field in (
        'readme = "README.md"',
        'repository = "https://github.com/YKDshaxing/moonprql"',
        'license = "Apache-2.0"',
    ):
        if required_field not in mod_text:
            raise RuntimeError(f"moon.mod missing required publish metadata: {required_field}")

    for req_file in ("LICENSE", "NOTICE", "README.md", "README.zh-CN.md", "CHANGELOG.md"):
        if not (repo_root / req_file).is_file():
            raise RuntimeError(f"Required repository file missing: {req_file}")
    notice_bytes = (repo_root / "NOTICE").read_bytes()
    paragraphs = validate_notice_bytes(notice_bytes)
    print(f"[audit] NOTICE verified ({len(notice_bytes)} bytes, {paragraphs} active core NOTICE paragraphs).")

    crlf_files: list[str] = []
    skip_dirs = {".git", "_build", ".mooncakes", ".agents", ".toolchain", "dist"}
    for root, dirs, files in os.walk(repo_root):
        dirs[:] = [d for d in dirs if d not in skip_dirs]
        for fname in files:
            p = Path(root) / fname
            if p.suffix.lower() in TEXT_EXTENSIONS or p.name in TEXT_BASENAMES:
                raw = p.read_bytes()
                raw.decode("utf-8")
                if b"\r" in raw:
                    crlf_files.append(p.relative_to(repo_root).as_posix())
    if crlf_files:
        raise RuntimeError(f"Carriage returns detected (pure LF required): {crlf_files}")

    return pkg_name, version


def check_readme_links(repo_root: Path) -> None:
    link_re = re.compile(r"https://github\.com/YKDshaxing/moonprql/(blob|tree)/main/([^\s)\"'>#]+)")
    rel_link_re = re.compile(r"\]\((?!https?://|mailto:|#)([^)]+)\)")
    checked = 0
    for doc_name in ("README.md", "README.zh-CN.md"):
        text = (repo_root / doc_name).read_text(encoding="utf-8")
        if doc_name == "README.md":
            rel_matches = rel_link_re.findall(text)
            if rel_matches:
                raise RuntimeError(
                    f"README.md must use absolute GitHub URLs for mooncakes.io compatibility; found relative links: {rel_matches}"
                )
        for kind, target_rel in link_re.findall(text):
            target = repo_root / target_rel
            if kind == "blob" and not target.is_file():
                raise RuntimeError(f"{doc_name} broken blob/main link: {target_rel} (not a file)")
            if kind == "tree" and not target.is_dir():
                raise RuntimeError(f"{doc_name} broken tree/main link: {target_rel} (not a directory)")
            checked += 1
    if checked < 10:
        raise RuntimeError(f"Expected >= 10 absolute GitHub links across README files, found {checked}")
    print(f"[audit] README absolute GitHub links verified ({checked} blob/tree targets).")


def expected_library_files(repo_root: Path) -> set[str]:
    expected: set[str] = {
        "CHANGELOG.md",
        "LICENSE",
        "NOTICE",
        "README.md",
        "README.zh-CN.md",
        "SECURITY.md",
        "moon.mod",
        "moon.pkg",
        "moonprql.mbt",
        "moonprql_test.mbt",
        "pkg.generated.mbti",
    }
    for pkg in LIBRARY_PACKAGES:
        pkg_dir = repo_root / pkg
        if not pkg_dir.is_dir():
            raise RuntimeError(f"Expected library package directory missing: {pkg_dir}")
        for f in pkg_dir.iterdir():
            if f.is_file() and (f.suffix in (".mbt", ".mbti") or f.name == "moon.pkg"):
                expected.add(f.relative_to(repo_root).as_posix())
    return expected


def validate_package_zip_inventory(zip_path: Path, repo_root: Path) -> int:
    zip_basename = zip_path.name
    seen_keys: set[str] = set()
    actual_files: list[str] = []
    dummy_root = zip_path.parent / "__audit_root__"
    with zipfile.ZipFile(zip_path, "r") as zf:
        for zi in zf.infolist():
            name = zi.filename
            mode_type = stat.S_IFMT(zi.external_attr >> 16)
            if mode_type == stat.S_IFLNK:
                raise RuntimeError(f"Package zip {zip_basename} contains forbidden symlink: {name!r}")
            if mode_type not in (0, stat.S_IFREG, stat.S_IFDIR):
                raise RuntimeError(f"Package zip {zip_basename} contains non-regular member: {name!r}")
            if zi.is_dir():
                if mode_type == stat.S_IFREG:
                    raise RuntimeError(f"Package zip {zip_basename} dir entry has regular-file mode: {name!r}")
                validate_safe_archive_member_path(name, dummy_root, allow_dir_trailing_slash=True)
                continue
            if mode_type == stat.S_IFDIR:
                raise RuntimeError(f"Package zip {zip_basename} non-dir entry has directory mode: {name!r}")
            _, canonical_rel = validate_safe_archive_member_path(name, dummy_root)
            dest_key = canonical_rel.casefold()
            if dest_key in seen_keys:
                raise RuntimeError(f"Package zip {zip_basename} contains duplicate or case-colliding member: {name!r}")
            seen_keys.add(dest_key)
            actual_files.append(canonical_rel)

    actual = set(actual_files)
    expected = expected_library_files(repo_root)
    missing = sorted(expected - actual)
    if missing:
        raise RuntimeError(f"Package zip {zip_basename} is missing expected library files: {missing}")

    forbidden = [
        name
        for name in sorted(actual)
        if name.endswith(".c")
        or any(name == p.rstrip("/") or name.startswith(p) for p in FORBIDDEN_PACKAGE_PREFIXES)
    ]
    if forbidden:
        raise RuntimeError(f"Package zip {zip_basename} contains forbidden non-library paths: {forbidden}")

    unexpected = sorted(actual - expected)
    if unexpected:
        raise RuntimeError(f"Package zip {zip_basename} contains unexpected extra files: {unexpected}")

    with zipfile.ZipFile(zip_path, "r") as zf:
        for legal_name in ("LICENSE", "NOTICE"):
            if zf.read(legal_name) != (repo_root / legal_name).read_bytes():
                raise RuntimeError(f"Package zip {zip_basename} member {legal_name} differs from repository original")

    return len(actual_files)


def audit_moon_package(repo_root: Path, pkg_name: str, version: str) -> tuple[Path, int]:
    zip_basename = f"{pkg_name.replace('/', '-')}-{version}.zip"
    publish_dir = repo_root / "_build" / "publish"
    zip_path = publish_dir / zip_basename

    # Delete any stale archive BEFORE running moon package so stale files cannot mask failures.
    if zip_path.exists():
        zip_path.unlink()

    res = run_cmd(["moon", "package", "--frozen"], repo_root)
    if res.returncode != 0:
        raise RuntimeError(f"moon package --frozen failed:\n{res.stdout}\n{res.stderr}")
    if not zip_path.is_file():
        raise RuntimeError(f"Expected fresh package zip not found at {zip_path}")

    file_count = validate_package_zip_inventory(zip_path, repo_root)
    print(f"[audit] Fresh moon package verified: {zip_basename} ({file_count} files, exact inventory match, 0 duplicates, LICENSE/NOTICE byte-identical).")
    return zip_path, file_count


def audit_unpacked_and_external_consumer(zip_path: Path, pkg_name: str, version: str) -> None:
    with tempfile.TemporaryDirectory(prefix="moonprql_clean_audit_") as tmpdir:
        tmp = Path(tmpdir).resolve()
        lib_dir = tmp / "lib"
        lib_dir.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(zip_path, "r") as zf:
            safe_extract_zip(zf, lib_dir)

        # 1. Verify unpacked clean-source library passes check & test on all 3 targets.
        for target in THREE_TARGETS:
            for action in ("check", "test"):
                res = run_cmd(["moon", action, "--frozen", "--deny-warn", "--target", target], lib_dir)
                if res.returncode != 0:
                    raise RuntimeError(
                        f"Isolated clean-source `moon {action} --target {target}` failed:\n{res.stdout}\n{res.stderr}"
                    )
        print("[audit] Isolated clean-source library passed check & test on wasm-gc, js, native.")

        # 2. Verify isolated external consumer runs identically byte-for-byte across all 3 targets.
        consumer_dir = tmp / "consumer"
        consumer_dir.mkdir(parents=True, exist_ok=True)
        (consumer_dir / "moon.mod").write_bytes(
            (
                'name = "YKDshaxing/moonprql_isolated_consumer"\n\n'
                'version = "0.1.0"\n\n'
                "import {\n"
                f'  "{pkg_name}@{version}",\n'
                "}\n"
            ).encode("utf-8")
        )
        (consumer_dir / "moon.work").write_bytes(b'members = [\n  ".",\n  "../lib",\n]\n')
        (consumer_dir / "moon.pkg").write_bytes(
            (
                "import {\n"
                f'  "{pkg_name}",\n'
                f'  "{pkg_name}/sql",\n'
                "}\n\n"
                'pkgtype(kind: "executable")\n'
            ).encode("utf-8")
        )
        (consumer_dir / "main.mbt").write_bytes(CONSUMER_MAIN_MBT.encode("utf-8"))

        # Confirm the workspace resolves strictly to our isolated unpacked lib_dir.
        resolved_lib = (consumer_dir / "../lib").resolve()
        if resolved_lib != lib_dir or not (resolved_lib / "moon.mod").is_file():
            raise RuntimeError(f"Isolated consumer lib path sanity check failed: {resolved_lib}")

        outputs: dict[str, bytes] = {}
        for target in THREE_TARGETS:
            b_res = run_cmd(["moon", "build", "--frozen", "--deny-warn", "--target", target], consumer_dir)
            if b_res.returncode != 0:
                raise RuntimeError(
                    f"Isolated external consumer build ({target}) failed:\n{b_res.stdout}\n{b_res.stderr}"
                )
            r_res = run_cmd(
                ["moon", "run", "--frozen", "--deny-warn", "--target", target, "."],
                consumer_dir,
                capture_bytes=True,
            )
            if r_res.returncode != 0:
                raise RuntimeError(
                    f"Isolated external consumer run ({target}) failed:\n"
                    f"{r_res.stdout.decode('utf-8', 'replace')}\n{r_res.stderr.decode('utf-8', 'replace')}"
                )
            outputs[target] = r_res.stdout

        wasm_text = outputs["wasm-gc"].decode("utf-8")
        if f"VERSION={version}" not in wasm_text:
            raise RuntimeError("Isolated consumer output missing VERSION banner")
        if "FMT_BEGIN" not in wasm_text or "FMT_END" not in wasm_text:
            raise RuntimeError("Isolated consumer output missing formatted PRQL section")
        for tgt in EXPECTED_TARGETS:
            if f"DIALECT={tgt}\n" not in wasm_text and f"DIALECT={tgt}\r\n" not in wasm_text:
                raise RuntimeError(f"Isolated consumer output missing compiled SQL for {tgt}")
        if '"kind":"query_lineage"' not in wasm_text:
            raise RuntimeError("Isolated consumer output missing lineage JSON")
        if "POLICY_SQL=" not in wasm_text:
            raise RuntimeError("Isolated consumer output missing policy compile output")

        if not (outputs["wasm-gc"] == outputs["js"] == outputs["native"]):
            if os.name == "nt" and (
                outputs["wasm-gc"].replace(b"\r\n", b"\n")
                == outputs["js"].replace(b"\r\n", b"\n")
                == outputs["native"].replace(b"\r\n", b"\n")
            ):
                output_size = len(outputs["wasm-gc"].replace(b"\r\n", b"\n"))
                print(
                    "[audit] Isolated external consumer 3-target output identical across wasm-gc/js/native "
                    f"({output_size} bytes after normalizing Windows CRT line endings)."
                )
            else:
                raise RuntimeError(
                    "Isolated external consumer stdout diverged across targets!\n"
                    f"  len(wasm-gc)={len(outputs['wasm-gc'])}, len(js)={len(outputs['js'])}, len(native)={len(outputs['native'])}"
                )
        else:
            print(
                f"[audit] Isolated external consumer 3-target raw stdout BYTE-FOR-BYTE IDENTICAL "
                f"({len(outputs['wasm-gc'])} bytes across wasm-gc, js, native)."
            )


def audit_examples(repo_root: Path, skip_web_studio: bool) -> None:
    # 1 & 2: MoonBit 3-target library examples
    for ex_name in ("basic-compile", "lineage-audit"):
        ex_dir = repo_root / "examples" / ex_name
        fmt_res = run_cmd(["moon", "fmt", "--check"], ex_dir)
        if fmt_res.returncode != 0:
            raise RuntimeError(f"examples/{ex_name} failed `moon fmt --check`:\n{fmt_res.stdout}\n{fmt_res.stderr}")
        outs: dict[str, bytes] = {}
        for target in THREE_TARGETS:
            b_res = run_cmd(["moon", "build", "--frozen", "--deny-warn", "--target", target], ex_dir)
            if b_res.returncode != 0:
                raise RuntimeError(f"examples/{ex_name} build ({target}) failed:\n{b_res.stdout}\n{b_res.stderr}")
            r_res = run_cmd(
                ["moon", "run", "--frozen", "--deny-warn", "--target", target, "."],
                ex_dir,
                capture_bytes=True,
            )
            if r_res.returncode != 0 or not r_res.stdout.strip():
                raise RuntimeError(f"examples/{ex_name} run ({target}) failed")
            outs[target] = r_res.stdout
        norm = {t: b.replace(b"\r\n", b"\n") if os.name == "nt" else b for t, b in outs.items()}
        if not (norm["wasm-gc"] == norm["js"] == norm["native"]):
            raise RuntimeError(f"examples/{ex_name} output diverged across wasm-gc/js/native")
        if ex_name == "lineage-audit":
            if b'"kind":"query_lineage"' not in norm["wasm-gc"]:
                raise RuntimeError("examples/lineage-audit output missing query_lineage JSON")
        print(f"[audit] Example `{ex_name}` passed moon fmt --check + 3-target run determinism.")

    # 3: analytics-suite (.prql files): fmt --check + 13-dialect compile + bounded SQLite 3 execution
    suite_dir = repo_root / "examples" / "analytics-suite"
    prql_files = sorted(suite_dir.glob("*.prql"))
    if len(prql_files) < 5:
        raise RuntimeError(f"Expected >= 5 .prql files in examples/analytics-suite, found {len(prql_files)}")

    cli_bin, _ = build_cli(repo_root, skip_smoke=True)
    fmt_chk = run_cmd([str(cli_bin), "fmt", "--check", *[str(p) for p in prql_files]], repo_root)
    if fmt_chk.returncode != 0:
        raise RuntimeError(f"analytics-suite failed `moonprql fmt --check`:\n{fmt_chk.stdout}\n{fmt_chk.stderr}")

    expected_unsupported = {
        ("04_hierarchy_loop.prql", "sql.glaredb"),
        ("05_set_reconciliation.prql", "sql.glaredb"),
    }
    schema_sql = (repo_root / "testdata" / "sqlite_datasets" / "schema.sql").read_text(encoding="utf-8")
    for p in prql_files:
        is_recursive = "loop" in p.name
        for dialect in EXPECTED_TARGETS:
            c_res = run_cmd([str(cli_bin), "compile", "--no-signature", "-t", dialect, str(p)], repo_root)
            if (p.name, dialect) in expected_unsupported:
                if c_res.returncode == 0 or "unsupported_feature" not in c_res.stderr:
                    raise RuntimeError(
                        f"analytics-suite {p.name} on {dialect} expected unsupported_feature, got rc={c_res.returncode}:\n{c_res.stdout}\n{c_res.stderr}"
                    )
                continue
            if c_res.returncode != 0 or "SELECT" not in c_res.stdout:
                raise RuntimeError(f"analytics-suite {p.name} compile failed on {dialect}:\n{c_res.stderr}")
            if dialect == "sql.sqlite":
                _, rows = execute_sqlite_bounded(
                    schema_sql,
                    c_res.stdout,
                    f"analytics-suite:{p.name}",
                    is_recursive=is_recursive,
                )
                if not rows:
                    raise RuntimeError(f"analytics-suite {p.name} returned 0 rows on sample SQLite dataset")
        lin_res = run_cmd([str(cli_bin), "lineage", "--json", str(p)], repo_root)
        if lin_res.returncode != 0:
            raise RuntimeError(f"analytics-suite {p.name} lineage failed:\n{lin_res.stderr}")
        parsed = json.loads(lin_res.stdout)
        if parsed.get("kind") != "query_lineage":
            raise RuntimeError(f"analytics-suite {p.name} lineage JSON invalid")
    print(f"[audit] Example `analytics-suite` ({len(prql_files)} queries) passed fmt --check, 13-dialect compile, lineage JSON, and bounded SQLite 3 execution.")

    # 4: web-studio & standalone JS SDK
    if not skip_web_studio:
        ws_res = run_cmd([sys.executable, str(repo_root / "scripts" / "test_web_studio.py")], repo_root)
        if ws_res.returncode != 0:
            raise RuntimeError(f"examples/web-studio verification failed:\n{ws_res.stdout}\n{ws_res.stderr}")
        print("[audit] Example `web-studio` passed scripts/test_web_studio.py.")
        sdk_res = run_cmd(["node", "--test", str(repo_root / "js" / "test" / "sdk.test.mjs")], repo_root)
        if sdk_res.returncode != 0:
            raise RuntimeError(f"js/ SDK verification failed:\n{sdk_res.stdout}\n{sdk_res.stderr}")
        print("[audit] Standalone `js/` SDK passed node --test js/test/sdk.test.mjs.")


def export_git_ref(repo_root: Path, git_ref: str, dest: Path) -> None:
    archive_tar = dest / "export.tar"
    res = subprocess.run(
        ["git", "archive", "--format=tar", f"--output={archive_tar}", git_ref],
        cwd=repo_root,
        capture_output=True,
        text=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"git archive {git_ref!r} failed:\n{res.stderr}")
    checkout_dir = dest / "checkout"
    checkout_dir.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive_tar, "r") as tf:
        safe_extract_tar(tf, checkout_dir, require_normalized_headers=False)
    archive_tar.unlink()


def run_audit(target_root: Path, skip_web_studio: bool) -> dict[str, object]:
    pkg_name, version = check_metadata_and_lf(target_root)
    print(f"[audit] Metadata & pure-LF checks passed ({pkg_name}@{version}).")
    check_readme_links(target_root)
    zip_path, pkg_file_count = audit_moon_package(target_root, pkg_name, version)
    audit_unpacked_and_external_consumer(zip_path, pkg_name, version)
    audit_examples(target_root, skip_web_studio=skip_web_studio)
    print(f"ALL RELEASE AUDIT CHECKS PASSED FOR {pkg_name}@{version}!")
    return {
        "kind": "release_audit_report",
        "ok": True,
        "package": pkg_name,
        "version": version,
        "package_archive": zip_path.name,
        "package_file_count": pkg_file_count,
        "web_studio_verified": not skip_web_studio,
    }


def run_self_test(repo_root: Path) -> int:
    """Isolated temp-dir fault-injection self-test proving release_audit.py passes a valid
    baseline copy and rejects each targeted single-fault mutation with the exact expected error."""
    import shutil

    def make_minimal_copy(dst: Path) -> None:
        dst.mkdir(parents=True, exist_ok=True)
        for fname in ("LICENSE", "NOTICE", "README.md", "README.zh-CN.md", "CHANGELOG.md", "SECURITY.md", "moon.mod", "moon.pkg", "moonprql.mbt"):
            shutil.copy2(repo_root / fname, dst / fname)
        (dst / "sql").mkdir(parents=True, exist_ok=True)
        shutil.copy2(repo_root / "sql" / "codegen.mbt", dst / "sql" / "codegen.mbt")

    def expect_fail(label: str, expected_substr: str, fn) -> None:
        try:
            fn()
        except Exception as exc:
            msg = str(exc)
            if expected_substr.lower() not in msg.lower():
                raise AssertionError(
                    f"[self-test FAIL] {label}: raised unexpected error {msg!r} "
                    f"(expected substring {expected_substr!r})"
                ) from exc
            print(f"[self-test PASS] caught fault: {label}")
            return
        raise AssertionError(f"[self-test FAIL] release_audit did NOT catch fault: {label}")

    with tempfile.TemporaryDirectory(prefix="moonprql_audit_st_") as td:
        tmp = Path(td).resolve()

        # 0. Positive control: unmodified minimal copy MUST pass metadata/LF check
        c0 = tmp / "f0_valid_baseline"
        make_minimal_copy(c0)
        check_metadata_and_lf(c0)
        print("[self-test PASS] positive baseline copy passed check_metadata_and_lf")

        # 1. Missing LICENSE
        c1 = tmp / "f1_no_license"
        make_minimal_copy(c1)
        (c1 / "LICENSE").unlink()
        expect_fail("missing LICENSE", "LICENSE", lambda: check_metadata_and_lf(c1))

        # 2. Missing NOTICE
        c2 = tmp / "f2_no_notice"
        make_minimal_copy(c2)
        (c2 / "NOTICE").unlink()
        expect_fail("missing NOTICE", "NOTICE", lambda: check_metadata_and_lf(c2))

        # 3a. Missing moonbitlang/core IDEA attribution paragraph ONLY
        c3a = tmp / "f3a_missing_core_idea"
        make_minimal_copy(c3a)
        notice_txt = (c3a / "NOTICE").read_text(encoding="utf-8")
        core_idea_block = (
            "This product includes software developed at\n"
            "International Digital Economy Academy (https://www.idea.edu.cn/)."
        )
        assert core_idea_block in notice_txt
        (c3a / "NOTICE").write_bytes(notice_txt.replace(core_idea_block, "REDACTED_CORE_IDEA", 1).encode("utf-8"))
        expect_fail(
            "missing moonbitlang/core IDEA attribution",
            "moonbitlang/core IDEA attribution",
            lambda: check_metadata_and_lf(c3a),
        )

        # 3b. Missing MoonBit Native Runtime IDEA attribution block ONLY
        c3b = tmp / "f3b_missing_runtime_idea"
        make_minimal_copy(c3b)
        runtime_idea_block = (
            "Copyright 2025-2026 International Digital Economy Academy\n"
            "Licensed under the Apache License, Version 2.0."
        )
        assert runtime_idea_block in notice_txt
        (c3b / "NOTICE").write_bytes(
            notice_txt.replace(runtime_idea_block, "REDACTED_RUNTIME_IDEA", 1).encode("utf-8")
        )
        expect_fail(
            "missing MoonBit Native Runtime IDEA attribution",
            "MoonBit Native Runtime IDEA attribution",
            lambda: check_metadata_and_lf(c3b),
        )

        # 4. Truncated simdutf / mimalloc MIT license block
        c4 = tmp / "f4_truncated_mit"
        make_minimal_copy(c4)
        (c4 / "NOTICE").write_bytes(
            notice_txt.replace("Copyright 2021 The simdutf authors", "TRUNCATED").encode("utf-8")
        )
        expect_fail("truncated simdutf MIT block", "simdutf", lambda: check_metadata_and_lf(c4))

        # 5. Version mismatch between moon.mod and moonprql.mbt
        c5 = tmp / "f5_version_drift"
        make_minimal_copy(c5)
        mod_txt = (c5 / "moon.mod").read_text(encoding="utf-8")
        (c5 / "moon.mod").write_bytes(mod_txt.replace('version = "', 'version = "99.', 1).encode("utf-8"))
        expect_fail("version drift between moon.mod and moonprql.mbt", "version", lambda: check_metadata_and_lf(c5))

        # 6. CRLF regression in text file
        c6 = tmp / "f6_crlf"
        make_minimal_copy(c6)
        (c6 / "SECURITY.md").write_bytes(b"line1\r\nline2\r\n")
        expect_fail("CRLF line ending in text file", "carriage returns", lambda: check_metadata_and_lf(c6))

        # 7. Real production `validate_package_zip_inventory`: passes clean ZIP, rejects leaked `tests/native/moon.pkg`
        clean_zip = tmp / "clean_pkg.zip"
        expected_files = sorted(expected_library_files(repo_root))
        with zipfile.ZipFile(clean_zip, "w") as zf:
            for rel in expected_files:
                zf.writestr(rel, (repo_root / rel).read_bytes())
        assert validate_package_zip_inventory(clean_zip, repo_root) == len(expected_files)
        print("[self-test PASS] positive synthetic package ZIP passed validate_package_zip_inventory")

        leaked_zip = tmp / "leaked_tests_pkg.zip"
        with zipfile.ZipFile(leaked_zip, "w") as zf:
            for rel in expected_files:
                zf.writestr(rel, (repo_root / rel).read_bytes())
            zf.writestr("tests/native/moon.pkg", b'supported_targets = "-all+native"\n')
        expect_fail(
            "leaked tests/native/moon.pkg in package ZIP",
            "tests/native/moon.pkg",
            lambda: validate_package_zip_inventory(leaked_zip, repo_root),
        )

        leaked_js_zip = tmp / "leaked_js_pkg.zip"
        with zipfile.ZipFile(leaked_js_zip, "w") as zf:
            for rel in expected_files:
                zf.writestr(rel, (repo_root / rel).read_bytes())
            zf.writestr("js/index.mjs", b"export const x = 1;\n")
        expect_fail(
            "leaked js/index.mjs in package ZIP",
            "js/index.mjs",
            lambda: validate_package_zip_inventory(leaked_js_zip, repo_root),
        )

        # 8. Relative link in README.md rejected (mooncakes.io compatibility)
        c8 = tmp / "f8_rel_link"
        make_minimal_copy(c8)
        (c8 / "README.md").write_bytes(b"# MoonPRQL\nSee [local](docs/dialects.md).\n")
        expect_fail("relative link in README.md", "relative links", lambda: check_readme_links(c8))

    print("ALL RELEASE_AUDIT SELF-TESTS PASSED (2 positive controls + 10 targeted single-fault checks)!")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Run MoonPRQL pre-release clean-source & consumer audit.")
    parser.add_argument("--repo-root", type=Path, default=REPO_ROOT)
    parser.add_argument(
        "--from-git-ref",
        default=None,
        help="Optional git ref (e.g. HEAD) to export into a completely clean temp checkout before auditing.",
    )
    parser.add_argument("--skip-web-studio", action="store_true", help="Skip running scripts/test_web_studio.py.")
    parser.add_argument("--json-report", type=Path, default=None, help="Optional JSON evidence output path.")
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="Run isolated single-fault self-tests proving release_audit catches compliance regressions.",
    )
    args = parser.parse_args()

    repo_root = args.repo_root.resolve()
    if args.self_test:
        return run_self_test(repo_root)
    if args.from_git_ref:
        with tempfile.TemporaryDirectory(prefix="moonprql_git_export_") as tmpdir:
            tmp = Path(tmpdir).resolve()
            export_git_ref(repo_root, args.from_git_ref, tmp)
            print(f"[audit] Exported clean git archive for ref `{args.from_git_ref}` into {tmp / 'checkout'}")
            report = run_audit(tmp / "checkout", skip_web_studio=args.skip_web_studio)
            report["from_git_ref"] = args.from_git_ref
    else:
        report = run_audit(repo_root, skip_web_studio=args.skip_web_studio)
    if args.json_report is not None:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_bytes((json.dumps(report, indent=2) + "\n").encode("utf-8"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
