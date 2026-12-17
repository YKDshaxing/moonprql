#!/usr/bin/env python3
"""Automated Node.js ESM, Worker protocol, static security, and SQLite E2E tests for MoonPRQL Web Studio."""

from __future__ import annotations

import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parent.parent
STUDIO_DIR = REPO_ROOT / "examples" / "web-studio"
DIST_BUNDLE = STUDIO_DIR / "dist" / "moonprql_studio.js"
BUILD_SCRIPT = REPO_ROOT / "scripts" / "build_web_studio.py"

sys.dont_write_bytecode = True
if str(REPO_ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
import package_cli  # noqa: E402
from package_cli import validate_notice_bytes  # noqa: E402


def run_checked(cmd: list[str], cwd: Path = REPO_ROOT, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    res = subprocess.run(
        cmd,
        cwd=cwd,
        input=input_text,
        text=True,
        encoding="utf-8",
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        raise AssertionError(
            f"Command failed (rc={res.returncode}): {' '.join(cmd)}\n"
            f"STDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}"
        )
    return res


def check_build_and_freshness() -> None:
    run_checked([sys.executable, str(BUILD_SCRIPT)])
    run_checked([sys.executable, str(BUILD_SCRIPT), "--check"])
    assert DIST_BUNDLE.is_file() and DIST_BUNDLE.stat().st_size > 0
    print("[1/5] Build & --check freshness: PASS")


def check_static_assets() -> None:
    for js_file in ["app.js", "i18n.js", "share_utils.js", "graph_utils.js", "worker.js", "worker_core.js"]:
        run_checked(["node", "--check", str(STUDIO_DIR / js_file)])

    url_re = re.compile(r"https?://[^\s'\"<>)]+", re.IGNORECASE)
    forbidden_dom_re = re.compile(r"\b(innerHTML|outerHTML|insertAdjacentHTML|eval\s*\(|new\s+Function)\b")

    for name in ["index.html", "styles.css", "app.js", "i18n.js", "share_utils.js", "graph_utils.js", "worker.js", "worker_core.js"]:
        text = (STUDIO_DIR / name).read_text(encoding="utf-8")
        urls = [u for u in url_re.findall(text) if u != "http://www.w3.org/2000/svg"]
        assert not urls, f"Unexpected external URL(s) in {name}: {urls}"
        bad_dom = forbidden_dom_re.findall(text)
        assert not bad_dom, f"Forbidden DOM/eval API(s) in {name}: {bad_dom}"

    for name in ["index.html", "i18n.js", "share_utils.js", "app.js"]:
        text = (STUDIO_DIR / name).read_text(encoding="utf-8")
        assert "\u2014" not in text, f"Unexpected em-dash in {name}"
        assert " \u2013 " not in text, f"Unexpected spaced en-dash in {name}"

    html = (STUDIO_DIR / "index.html").read_text(encoding="utf-8")
    i18n_js = (STUDIO_DIR / "i18n.js").read_text(encoding="utf-8")
    assert "scripts/build_web_studio.py" in html, "index.html missing initial build hint"
    assert "http.server" in html, "index.html missing initial static preview hint"
    for stale in ("256 KiB", "默认 64", "default 64"):
        assert stale not in html, f"index.html contains stale default limit text {stale!r}"
        assert stale not in i18n_js, f"i18n.js contains stale default limit text {stale!r}"
    assert "1 MiB" in html and "默认 128" in html, "index.html missing real default limits (1 MiB / 128)"
    assert "{default}" in i18n_js, "i18n.js limit labels must be parameterized via {default}"

    footer_m = re.search(r"<footer\s+class=\"studio-footer\"[^>]*>(.*?)</footer>", html, re.DOTALL)
    assert footer_m is not None, "index.html missing .studio-footer legal links"
    footer_links = re.findall(
        r"<a\b[^>]*href=\"([^\"]+)\"[^>]*data-i18n-aria=\"([^\"]+)\"[^>]*data-i18n-title=\"([^\"]+)\"[^>]*>([^<]+)</a>",
        footer_m.group(1),
        re.DOTALL,
    )
    assert footer_links == [
        ("./LICENSE", "footer.license", "footer.license", "Apache-2.0"),
        ("./NOTICE", "footer.notice", "footer.notice", "NOTICE"),
    ], f"Unexpected footer legal links: {footer_links!r}"

    license_path = REPO_ROOT / "LICENSE"
    notice_path = REPO_ROOT / "NOTICE"
    assert license_path.is_file(), "repository LICENSE file missing"
    assert notice_path.is_file(), "repository NOTICE file missing"
    license_raw = license_path.read_bytes()
    notice_raw = notice_path.read_bytes()
    paragraphs = validate_notice_bytes(notice_raw)
    # Regression guards: dropping a condition or disclaimer line from simdutf, mimalloc, Go, or libbacktrace must fail.
    for anchor, target_line, desc in (
        (
            b"Copyright 2021 The simdutf authors",
            b"The above copyright notice and this permission notice shall be included in all\n",
            "simdutf MIT redistribution condition",
        ),
        (
            b"Copyright (c) 2018-2025 Microsoft Corporation, Daan Leijen",
            b"The above copyright notice and this permission notice shall be included in all\n",
            "mimalloc MIT redistribution condition",
        ),
        (
            b"License from Golang:",
            b"LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR\n",
            "Golang BSD-3 disclaimer",
        ),
        (
            b"Copyright (C) 2012-2024 Free Software Foundation, Inc.",
            b"IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED\n",
            "libbacktrace BSD-3 disclaimer",
        ),
    ):
        pos = notice_raw.index(anchor)
        truncated = notice_raw[:pos] + notice_raw[pos:].replace(target_line, b"", 1)
        assert truncated != notice_raw, f"Regression fixture failed to modify {desc}"
        try:
            validate_notice_bytes(truncated)
        except RuntimeError:
            pass
        else:
            raise AssertionError(f"validate_notice_bytes failed to reject NOTICE missing {desc}")

    with tempfile.TemporaryDirectory(prefix="moonprql_active_tc_") as tmp_tc:
        tmp_base = Path(tmp_tc)
        fake_root = tmp_base / "active_moon"
        fake_moon = fake_root / "bin" / ("moon.exe" if os.name == "nt" else "moon")
        fake_moon.parent.mkdir(parents=True)
        fake_moon.touch()
        core_notice = fake_root / "lib" / "core" / "NOTICE"
        core_notice.parent.mkdir(parents=True)

        def expect_notice_failure(diagnostic: str) -> None:
            try:
                validate_notice_bytes(notice_raw, moon_executable=fake_moon)
            except RuntimeError as exc:
                if diagnostic not in str(exc):
                    raise AssertionError(f"Expected {diagnostic!r} in {exc}") from exc
            else:
                raise AssertionError(f"NOTICE validation accepted a toolchain with {diagnostic}")

        expect_notice_failure("Cannot read active toolchain core NOTICE")
        core_notice.mkdir()
        expect_notice_failure("Cannot read active toolchain core NOTICE")
        core_notice.rmdir()
        for empty_notice in (b"", b" \n\t\n"):
            core_notice.write_bytes(empty_notice)
            expect_notice_failure("has no non-empty paragraphs")
        idea = b"This product includes software developed at\r\n International Digital Economy Academy (https://www.idea.edu.cn/)."
        core_notice.write_bytes(idea + b"\r\n\r\nMissing upstream attribution.\r\n")
        expect_notice_failure("Missing upstream attribution.")

        core_notice.write_bytes(idea)
        stale_root = tmp_base / "stale_moon"
        stale_core = stale_root / "lib" / "core" / "NOTICE"
        stale_core.parent.mkdir(parents=True)
        stale_core.write_bytes(idea)
        credits = (
            b"# Credits\n\n## Licenses\n\n- https://github.com/simdutf/simdutf\n\n"
            + package_cli.REQUIRED_SIMDUTF_MIT_BLOCK
            + b"\n"
        )
        (stale_root / "CREDITS.md").write_bytes(credits)
        expect_notice_failure("Cannot read active toolchain CREDITS.md")
        with patch.dict(os.environ, {"MOON_HOME": str(stale_root)}), patch(
            "package_cli.shutil.which", return_value=str(fake_moon)
        ):
            try:
                validate_notice_bytes(notice_raw)
            except RuntimeError as exc:
                if str(fake_root / "CREDITS.md") not in str(exc):
                    raise AssertionError(f"Expected CREDITS.md from active moon, got {exc}") from exc
            else:
                raise AssertionError("NOTICE validation used CREDITS.md from MOON_HOME instead of active moon")
            (fake_root / "CREDITS.md").write_bytes(credits)
            core_notice.unlink()
            try:
                validate_notice_bytes(notice_raw)
            except RuntimeError as exc:
                if str(core_notice) not in str(exc):
                    raise AssertionError(f"Expected core NOTICE from active moon, got {exc}") from exc
            else:
                raise AssertionError("NOTICE validation used core NOTICE from MOON_HOME instead of active moon")
        core_notice.write_bytes(idea)
        if validate_notice_bytes(notice_raw, moon_executable=fake_moon) != 1:
            raise AssertionError("NOTICE validation did not count the normalized attribution paragraph")

    assert (STUDIO_DIR / "LICENSE").read_bytes() == license_raw, "examples/web-studio/LICENSE differs from repo LICENSE"
    assert (STUDIO_DIR / "NOTICE").read_bytes() == notice_raw, "examples/web-studio/NOTICE differs from repo NOTICE"

    js_sdk_dir = REPO_ROOT / "js"
    assert (js_sdk_dir / "LICENSE").read_bytes() == license_raw, "js/LICENSE differs from repo LICENSE"
    assert (js_sdk_dir / "NOTICE").read_bytes() == notice_raw, "js/NOTICE differs from repo NOTICE"
    assert (js_sdk_dir / "dist" / "moonprql_studio.js").read_bytes() == DIST_BUNDLE.read_bytes(), (
        "js/dist/moonprql_studio.js differs from examples/web-studio/dist/moonprql_studio.js"
    )

    bundle_text = DIST_BUNDLE.read_text(encoding="utf-8")
    assert "International Digital Economy Academy" in bundle_text, "dist/moonprql_studio.js missing attribution banner"

    pages_yml = (REPO_ROOT / ".github" / "workflows" / "pages.yml").read_text(encoding="utf-8")
    assert "NOTICE" in pages_yml and "LICENSE" in pages_yml and "validate_notice_bytes" in pages_yml, (
        "pages.yml must deploy LICENSE/NOTICE and enforce validate_notice_bytes"
    )

    print(f"[2/5] Static offline security, NOTICE/footer compliance & JS syntax audit: PASS ({paragraphs} active core NOTICE paragraphs)")


def run_node_esm_and_worker_suite() -> dict[str, str]:
    bundle_url = DIST_BUNDLE.resolve().as_uri()
    worker_core_url = (STUDIO_DIR / "worker_core.js").resolve().as_uri()
    worker_js_url = (STUDIO_DIR / "worker.js").resolve().as_uri()
    graph_utils_url = (STUDIO_DIR / "graph_utils.js").resolve().as_uri()
    i18n_url = (STUDIO_DIR / "i18n.js").resolve().as_uri()
    share_utils_url = (STUDIO_DIR / "share_utils.js").resolve().as_uri()

    node_script = r"""
import assert from "node:assert/strict";
import { Worker } from "node:worker_threads";

const [bundleUrl, workerCoreUrl, workerJsUrl, graphUtilsUrl, i18nUrl, shareUtilsUrl] = process.argv.slice(1);
const mod = await import(bundleUrl);
const { createWorkerHandler } = await import(workerCoreUrl);
const { extractRqGraph, buildLineageSubgraph } = await import(graphUtilsUrl);
const i18n = await import(i18nUrl);
const share = await import(shareUtilsUrl);

// 0. Bilingual i18n parity & share URL hash round-trip contract
const zhKeys = Object.keys(i18n.MESSAGES.zh).sort();
const enKeys = Object.keys(i18n.MESSAGES.en).sort();
assert.deepEqual(zhKeys, enKeys, "zh and en message keys must match exactly");
assert.equal(i18n.t("zh", "tab.compiler"), "实时编译");
assert.equal(i18n.t("en", "tab.compiler"), "Live Compiler");
assert.equal(i18n.t("zh", "footer.license"), "Apache-2.0：查看许可证正文");
assert.equal(i18n.t("zh", "footer.notice"), "NOTICE：第三方归属与许可声明");
assert.equal(i18n.t("en", "footer.license"), "Apache-2.0: view the license text");
assert.equal(i18n.t("en", "footer.notice"), "NOTICE: third-party notices and licenses");
assert.equal(i18n.normalizeLang("zh-CN"), "zh");
assert.equal(i18n.normalizeLang("en-US"), "en");
for (const role of ["direct", "window_context", "relation_level", "predicate"]) {
  assert.notEqual(i18n.localizeRole("zh", role), role, `missing zh translation for DependencyRole ${role}`);
  assert.equal(i18n.localizeRole("en", role), role);
}
for (const kind of ["source_column", "relation_input", "column", "output_column"]) {
  assert.notEqual(i18n.localizeNodeKind("zh", kind), kind, `missing zh translation for LineageNodeKind ${kind}`);
  assert.equal(i18n.localizeNodeKind("en", kind), kind);
}

const enc = share.encodeShareState({
  source: '# 中文注释 🚀\nfrom orders | filter status != "cancelled"',
  target: "sql.duckdb",
  compact: true,
  signatureComment: true,
  tab: "lineage",
  lang: "zh",
});
assert.equal(enc.ok, true);
assert.ok(enc.hash.startsWith("#s="));
const dec = share.decodeShareHash(enc.hash);
assert.deepEqual(dec, {
  source: '# 中文注释 🚀\nfrom orders | filter status != "cancelled"',
  target: "sql.duckdb",
  compact: true,
  signatureComment: true,
  tab: "lineage",
  lang: "zh",
  policies: {
    semantic: {
      strict_duplicate_aliases: false,
      strict_return_types: false,
      first_last_explicit_frames: false,
    },
    sql: {
      reject_format_specifiers: false,
      sqlite_profile: "math",
      intersect_mode: "upstream",
    },
  },
});
// v2 share link round-trip with non-default policies + backward-compatible v1 decode
const encV2 = share.encodeShareState({
  source: "from a | intersect b",
  target: "sql.sqlite",
  compact: false,
  signatureComment: false,
  tab: "lab",
  lang: "en",
  policies: {
    semantic: { strict_duplicate_aliases: true, strict_return_types: false, first_last_explicit_frames: true },
    sql: { reject_format_specifiers: true, sqlite_profile: "minimal", intersect_mode: "bag-all" },
  },
});
assert.equal(encV2.ok, true);
const decV2 = share.decodeShareHash(encV2.hash);
assert.equal(decV2.policies.semantic.strict_duplicate_aliases, true);
assert.equal(decV2.policies.semantic.first_last_explicit_frames, true);
assert.equal(decV2.policies.sql.reject_format_specifiers, true);
assert.equal(decV2.policies.sql.sqlite_profile, "minimal");
assert.equal(decV2.policies.sql.intersect_mode, "bag-all");
// Explicit legacy v1 link still decodes cleanly with default policies
const legacyV1Hash =
  "#s=" +
  Buffer.from(JSON.stringify({ v: 1, q: "from orders", d: "sql.postgres", c: 0, s: 1, t: "compiler", l: "en" }))
    .toString("base64url");
const decLegacyV1 = share.decodeShareHash(legacyV1Hash);
assert.equal(decLegacyV1.source, "from orders");
assert.equal(decLegacyV1.target, "sql.postgres");
assert.equal(decLegacyV1.signatureComment, true);
assert.equal(decLegacyV1.policies.sql.sqlite_profile, "math");
assert.equal(decLegacyV1.policies.sql.intersect_mode, "upstream");
// Malformed v2 share links MUST be rejected (`null`) instead of silently coerced
for (const badPayload of [
  { v: 2, q: "from t", d: "", c: 0, s: 0, t: "compiler", l: "en" },
  { v: 2, q: "from t", d: "", c: 0, s: 0, t: "compiler", l: "en", p: { sda: "false", srt: 0, flef: 0, rfs: 0, sp: "typo", im: "upstream" } },
  { v: 2, q: "from t", d: "", c: 0, s: 0, t: "compiler", l: "en", p: { sda: 1, srt: 0, flef: 0, rfs: 0, sp: "math", im: "upstream", extra: 1 } },
  { v: 2, q: "from t", d: "", c: 0, s: 0, t: "compiler", l: "en", p: { sda: 2, srt: 0, flef: 0, rfs: 0, sp: "math", im: "upstream" } },
]) {
  const badHash = "#s=" + Buffer.from(JSON.stringify(badPayload)).toString("base64url");
  assert.equal(share.decodeShareHash(badHash), null, `expected null for malformed v2 share payload ${JSON.stringify(badPayload)}`);
}
assert.equal(share.decodeShareHash("#s=!!!not_base64!!!"), null);
assert.equal(share.decodeShareHash("#other=123"), null);
assert.equal(share.encodeShareState({ source: "x".repeat(share.MAX_SHARE_SOURCE_CHARS + 1) }).ok, false);
assert.equal(share.sanitizeFilenameSegment("dept_label / 1", "col"), "dept_label_1");

// 1. studio_info contract
const info = JSON.parse(mod.studio_info());
assert.equal(info.ok, true);
assert.equal(info.version, "0.3.1");
assert.deepEqual(info.dialects, [
  "sql.generic",
  "sql.sqlite",
  "sql.postgres",
  "sql.mysql",
  "sql.duckdb",
  "sql.clickhouse",
  "sql.bigquery",
  "sql.ansi",
  "sql.mssql",
  "sql.snowflake",
  "sql.redshift",
  "sql.glaredb",
  "sql.oracle",
]);
assert.equal(info.presets.length, 12);
assert.equal(info.limits_ceiling.max_tokens, 1000000);
assert.equal(info.limits_ceiling.max_output_bytes, 16777216);
assert.equal(info.policies_default.sql.sqlite_profile, "math");
const presetById = Object.fromEntries(info.presets.map((p) => [p.id, p]));
for (const id of [
  "ecommerce_funnel",
  "retention_window",
  "multi_table_join",
  "recursive_loop",
  "identifier_escaping",
  "macro_bomb_defense",
  "types_and_modules",
  "from_text_csv_json",
  "file_readers_duckdb",
  "math_and_text_std",
  "strict_policy_guard",
  "multiset_bag_intersect",
]) {
  assert.ok(presetById[id], `missing preset ${id}`);
  assert.ok(i18n.PRESET_COPY[id] && i18n.PRESET_COPY[id].zh && i18n.PRESET_COPY[id].en, `missing bilingual copy for preset ${id}`);
  const zhPreset = i18n.localizePreset("zh", presetById[id]);
  const enPreset = i18n.localizePreset("en", presetById[id]);
  assert.ok(zhPreset.title && zhPreset.description, `empty zh preset copy for ${id}`);
  assert.ok(enPreset.title && enPreset.description, `empty en preset copy for ${id}`);
}

const sqliteSqls = {};
const nonSqlitePresets = new Set(["file_readers_duckdb", "math_and_text_std"]);

// 2. All 12 presets verification via v2 API (correctness strictly separated from latency measurement)
const latencyReport = {};
for (const p of info.presets) {
  const po = p.default_options || {};
  const v2Opts = {
    target: p.default_dialect,
    compact: false,
    signature_comment: false,
    detailed_lineage: true,
    semantic_policy: po.semantic_policy || {},
    sql_policy: po.sql_policy || {},
  };
  const t0 = performance.now();
  const res = JSON.parse(mod.studio_analyze_v2(p.source, JSON.stringify(v2Opts)));
  latencyReport[p.id] = Number((performance.now() - t0).toFixed(2));
  if (p.expect_blocked) {
    assert.equal(res.ok, false, `${p.id} should be blocked`);
    assert.equal(res.stage, "resolve");
    assert.equal(res.error.code, p.expected_error_code);
    assert.ok(res.pl_ast && typeof res.pl_ast === "object", "blocked resolve should still return pl_ast");
    assert.ok(res.error.span && res.error.span.utf16_end >= res.error.span.utf16_start);
  } else {
    assert.equal(res.ok, true, `${p.id} failed: ${JSON.stringify(res.error)}`);
    assert.equal(res.stage, "complete");
    assert.ok(res.sql && res.sql_plan && res.sql_plan.full_sql === res.sql);
    assert.ok(res.pl_ast && res.rq_ir && res.lineage && res.detailed_lineage);
    if (p.id === "file_readers_duckdb") {
      assert.equal(res.detailed_lineage.file_sources.length, 1);
      assert.equal(res.detailed_lineage.file_sources[0].credentials_redacted, true);
      assert.equal(
        res.detailed_lineage.file_sources[0].path,
        "https://***@lake.example.com/events.parquet?token=***"
      );
    }
    if (!nonSqlitePresets.has(p.id)) {
      const sqOpts = { ...v2Opts, target: "sql.sqlite" };
      const sq = JSON.parse(mod.studio_analyze_v2(p.source, JSON.stringify(sqOpts)));
      assert.equal(sq.ok, true, `${p.id} sqlite compile failed: ${JSON.stringify(sq.error)}`);
      sqliteSqls[p.id] = sq.sql_plan.full_sql;
    }
  }
}

// 2b. Verify all 3 v2 ESM exports directly (policies, limits, invalid options)
const v2Cmp = JSON.parse(
  mod.studio_compare_v2(
    "from t | select { x = math.floor amt }",
    JSON.stringify({ sql_policy: { sqlite_profile: "minimal" } })
  )
);
assert.equal(v2Cmp.ok, true);
assert.equal(v2Cmp.results.find((r) => r.dialect === "sql.sqlite").ok, false);
assert.equal(v2Cmp.results.find((r) => r.dialect === "sql.postgres").ok, true);
const v2FmtErr = JSON.parse(
  mod.studio_format_v2("from t | select { a, b, c }", JSON.stringify({ limits: { max_tokens: 3 } }))
);
assert.equal(v2FmtErr.ok, false);
assert.equal(v2FmtErr.error.code, "too_many_tokens");
assert.equal(JSON.parse(mod.studio_analyze_v2("from t", "{bad")).error.code, "invalid_options");
assert.equal(JSON.parse(mod.studio_analyze_v2(null, "{}")).error.code, "invalid_argument");

// 3. Preset-specific compiler & lineage assertions
// 3a. ecommerce_funnel -> CTE anchor split
const ef = JSON.parse(mod.studio_analyze(presetById.ecommerce_funnel.source, "sql.sqlite", false, false, 0, 0, 0));
assert.ok(ef.sql_plan.ctes.length >= 1, `expected >=1 CTE for ecommerce_funnel, got ${ef.sql_plan.ctes.length}`);

// 3b. retention_window -> rolling sum frame preserved, DuckDB emits QUALIFY, SQLite uses CTE
const rwDuck = JSON.parse(mod.studio_analyze(presetById.retention_window.source, "sql.duckdb", false, false, 0, 0, 0));
const rwSqlite = JSON.parse(mod.studio_analyze(presetById.retention_window.source, "sql.sqlite", false, false, 0, 0, 0));
assert.ok(rwDuck.sql.includes("ROWS BETWEEN 2 PRECEDING AND CURRENT ROW"), "rolling frame should apply to sum");
assert.ok(rwDuck.sql.includes("QUALIFY"), "DuckDB should use QUALIFY for post-window filter");
assert.ok(!rwSqlite.sql.includes("QUALIFY"), "SQLite should split CTE instead of QUALIFY");
assert.ok(rwSqlite.sql_plan.ctes.length >= 1, "SQLite retention_window should emit Anchor CTE");
// Ensure lag/rank do NOT receive ROWS BETWEEN frame
assert.ok(!/LAG\([^)]*\)\s+OVER\s*\([^)]*ROWS BETWEEN/i.test(rwDuck.sql), "LAG must not have rolling frame");
assert.ok(!/RANK\(\)\s+OVER\s*\([^)]*ROWS BETWEEN/i.test(rwDuck.sql), "RANK must not have rolling frame");

// 3c. multi_table_join -> self-join disambiguation via node_id & edges (`emp` vs `mgr`) + RQ join edges
const mj = JSON.parse(mod.studio_analyze(presetById.multi_table_join.source, "sql.postgres", false, false, 0, 0, 0));
const mjRqGraph = extractRqGraph(mj.rq_ir);
assert.ok(mjRqGraph.edges.some((e) => e.label.startsWith("from")), "RQ graph missing from edge");
assert.ok(mjRqGraph.edges.some((e) => e.label.includes("join:left") && e.label.includes("dept")), `RQ graph missing dept join edge: ${JSON.stringify(mjRqGraph.edges)}`);
assert.ok(mjRqGraph.edges.some((e) => e.label.includes("join:left") && e.label.includes("mgr")), `RQ graph missing mgr self-join edge: ${JSON.stringify(mjRqGraph.edges)}`);

// RQ graph set_op edge (`bottom`)
const setOpRes = JSON.parse(mod.studio_analyze("from a | append b", "sql.postgres", false, false, 0, 0, 0));
assert.equal(setOpRes.ok, true);
const setOpGraph = extractRqGraph(setOpRes.rq_ir);
assert.ok(setOpGraph.edges.some((e) => e.label.startsWith("set_op:append")), `RQ graph missing set_op edge: ${JSON.stringify(setOpGraph.edges)}`);

const empNameCol = mj.lineage.columns.find((c) => c.name === "emp_name");
const mgrNameCol = mj.lineage.columns.find((c) => c.name === "mgr_name");
assert.ok(empNameCol && mgrNameCol && empNameCol.node_id !== mgrNameCol.node_id);

function traceAliases(lineage, startNodeId) {
  const { subEdges } = buildLineageSubgraph(lineage, startNodeId);
  const aliases = new Set();
  for (const e of subEdges) {
    if (e.via_table_alias) aliases.add(e.via_table_alias);
  }
  return Array.from(aliases).sort();
}
assert.deepEqual(traceAliases(mj.lineage, empNameCol.node_id), ["emp"]);
assert.deepEqual(traceAliases(mj.lineage, mgrNameCol.node_id), ["mgr"]);

// Duplicate output column names (`name`, `name`) still get distinct node_ids and distinct edge paths
const dupOut = JSON.parse(
  mod.studio_analyze(
    "from emp = employees\njoin mgr = employees (emp.manager_id == mgr.id)\nselect { emp.name, mgr.name }",
    "sql.sqlite",
    false,
    false,
    0,
    0,
    0
  )
);
assert.equal(dupOut.ok, true);
assert.equal(dupOut.lineage.columns.length, 2);
assert.equal(dupOut.lineage.columns[0].name, "name");
assert.equal(dupOut.lineage.columns[1].name, "name");
assert.notEqual(dupOut.lineage.columns[0].node_id, dupOut.lineage.columns[1].node_id);
assert.deepEqual(traceAliases(dupOut.lineage, dupOut.lineage.columns[0].node_id), ["emp"]);
assert.deepEqual(traceAliases(dupOut.lineage, dupOut.lineage.columns[1].node_id), ["mgr"]);

// 3d. recursive_loop -> is_recursive + RQ Loop back-edge + looped lineage
const rl = JSON.parse(mod.studio_analyze(presetById.recursive_loop.source, "sql.sqlite", false, false, 0, 0, 0));
assert.equal(rl.sql_plan.is_recursive, true);
const loopTable = rl.rq_ir.tables.find((t) => t.relation && t.relation.kind === "loop");
assert.ok(loopTable && loopTable.relation.self_ref.source === loopTable.id);
const rlRqGraph = extractRqGraph(rl.rq_ir);
assert.ok(rlRqGraph.edges.some((e) => e.isLoopBack && e.label === "loop self_ref"), "RQ graph missing loop back-edge");
assert.ok(rl.lineage.columns.some((c) => c.transforms.includes("looped")));

// 3e. identifier_escaping across all 13 dialects
const escBatch = JSON.parse(
  mod.studio_compile_all_dialects(presetById.identifier_escaping.source, false, false, 0, 0, 0)
);
assert.equal(escBatch.ok, true);
assert.equal(escBatch.results.length, 13);
for (const item of escBatch.results) {
  assert.equal(item.ok, true, `identifier_escaping failed on ${item.dialect}: ${JSON.stringify(item.error)}`);
  if (item.dialect === "sql.mysql" || item.dialect === "sql.clickhouse" || item.dialect === "sql.bigquery") {
    assert.ok(item.sql.includes("`audit; DROP TABLE users;--`"), `expected backtick table quoting on ${item.dialect}`);
  } else {
    assert.ok(item.sql.includes('"audit; DROP TABLE users;--"'), `expected double-quote table quoting on ${item.dialect}`);
    assert.ok(item.sql.includes('"' + '""quoted"" col"'), `expected doubled double-quote escaping on ${item.dialect}`);
  }
}

// 3f. sql.any target normalization in Studio & share links
const anyEnc = share.encodeShareState({
  source: "from t | select { id }",
  target: "sql.any",
  compact: false,
  signatureComment: false,
  tab: "compiler",
  lang: "en",
});
assert.equal(anyEnc.ok, true);
assert.equal(share.decodeShareHash(anyEnc.hash).target, "");
const mssqlEnc = share.encodeShareState({
  source: "from t | take 3",
  target: "sql.mssql",
  compact: false,
  signatureComment: false,
  tab: "compiler",
  lang: "en",
});
assert.equal(mssqlEnc.ok, true);
assert.equal(share.decodeShareHash(mssqlEnc.hash).target, "sql.mssql");
const anyRes = JSON.parse(
  mod.studio_analyze("prql target:sql.mssql\nfrom t | take 3", "sql.any", false, false, 0, 0, 0)
);
assert.equal(anyRes.ok, true);
assert.equal(anyRes.dialect, "sql.mssql");
assert.ok(anyRes.sql.includes("TOP (3)"));
const anyErrRes = JSON.parse(
  mod.studio_analyze("prql target:sql.any\nfrom t | derive { x = s\"\" }", "", false, false, 0, 0, 0)
);
assert.equal(anyErrRes.ok, false);
assert.equal(anyErrRes.dialect, "sql.generic");

// 4. Direct recursion error code + engine recovery on next query
const recRes = JSON.parse(
  mod.studio_analyze("let f = x -> f x\nfrom t | derive { y = f a }", "sql.generic", false, false, 0, 0, 0)
);
assert.equal(recRes.ok, false);
assert.equal(recRes.error.code, "recursion_detected");
const afterBomb = JSON.parse(mod.studio_analyze("from ok_tbl | select { id }", "sql.sqlite", false, false, 0, 0, 0));
assert.equal(afterBomb.ok, true);

// 5. Structured parse_depth_exceeded on deeply nested left-associative binary chain & right-associative `**`
const deepExpr = "from t | derive { x = " + "1 + ".repeat(15000) + "1 }";
const deepRes = JSON.parse(mod.studio_analyze(deepExpr, "sql.generic", false, false, 0, 0, 0));
assert.equal(deepRes.ok, false);
assert.equal(deepRes.stage, "parse");
assert.equal(deepRes.error.code, "parse_depth_exceeded");
assert.ok(deepRes.error.span && typeof deepRes.error.span.start_line === "number");

const deepPow = "from t | derive { x = " + "2 ** ".repeat(300) + "2 }";
const deepPowRes = JSON.parse(mod.studio_analyze(deepPow, "sql.generic", false, false, 0, 0, 0));
assert.equal(deepPowRes.ok, false);
assert.equal(deepPowRes.stage, "parse");
assert.equal(deepPowRes.error.code, "parse_depth_exceeded");

// 5b. B1: Deep scalar let expansion (300 & 1000) and 1000-level forward type alias never trigger JS RangeError
for (const n of [300, 1000]) {
  const letChain =
    Array.from({ length: n }, (_, i) => `let x${i} = ${i ? `x${i - 1} + 1` : "1"}`).join("\n") +
    `\nfrom t\nselect { x${n - 1} }`;
  const r1 = JSON.parse(mod.studio_analyze(letChain, "sql.sqlite", false, false, 0, 0, 0));
  assert.equal(r1.ok, false);
  assert.equal(r1.stage, "resolve");
  assert.equal(r1.error.code, "expansion_steps_exceeded");
  const rAll = JSON.parse(mod.studio_compile_all_dialects(letChain, false, false, 0, 0, 0));
  assert.equal(rAll.ok, false);
  assert.equal(rAll.stage, "resolve");
  assert.equal(rAll.error.code, "expansion_steps_exceeded");
}
const tyChain =
  Array.from({ length: 1000 }, (_, i) => `type x${i} = ${i + 1 === 1000 ? "int" : `x${i + 1}`}`).join("\n") +
  "\nfrom t\nselect { id }";
const tyRes = JSON.parse(mod.studio_analyze(tyChain, "sql.sqlite", false, false, 0, 0, 0));
assert.equal(tyRes.ok, true);
assert.equal(tyRes.stage, "complete");

// 5c. B2: Cumulative token budget across f-string interpolations catches 15,000 x 11-token bomb
const interpBomb = 'from t | select { z = f"' + "{(((((1)))))}".repeat(15000) + '" }';
const interpFmtRes = JSON.parse(mod.studio_format(interpBomb, 0));
assert.equal(interpFmtRes.ok, false);
assert.equal(interpFmtRes.error.code, "too_many_tokens");

// 5d. N3: Dynamic limit label & ceiling metadata binding renders non-default metadata in both zh and en
const fakeDom = {
  limitSourceBytesLabel: { textContent: "" },
  limitExpansionStepsLabel: { textContent: "" },
  limitCteCountLabel: { textContent: "" },
  limitSourceBytes: { max: "" },
  limitExpansionSteps: { max: "" },
  limitCteCount: { max: "" },
};
const customDef = {
  parse: { max_source_bytes: 524288 },
  max_expansion_steps: 3000,
  max_cte_count: 72,
};
const customCeil = {
  max_source_bytes: 1572864,
  max_expansion_steps: 50000,
  max_cte_count: 192,
};
i18n.applyLimitMetadataToDom(fakeDom, "zh", customDef, customCeil);
assert.ok(fakeDom.limitSourceBytesLabel.textContent.includes("512 KiB"));
assert.ok(fakeDom.limitExpansionStepsLabel.textContent.includes("3000"));
assert.ok(fakeDom.limitCteCountLabel.textContent.includes("72"));
assert.equal(fakeDom.limitSourceBytes.max, "1572864");
assert.equal(fakeDom.limitExpansionSteps.max, "50000");
assert.equal(fakeDom.limitCteCount.max, "192");
i18n.applyLimitMetadataToDom(fakeDom, "en", customDef, customCeil);
assert.ok(fakeDom.limitSourceBytesLabel.textContent.includes("512 KiB"));
assert.ok(fakeDom.limitExpansionStepsLabel.textContent.includes("3000"));
assert.ok(fakeDom.limitCteCountLabel.textContent.includes("72"));

// 6. Unified limits + NaN/Infinity/float/non-string direct ESM boundary safety + partial X-Ray
assert.equal(JSON.parse(mod.studio_analyze("from t", "sql.sqlite", false, false, -1, 0, 0)).error.span, null);
for (const badNum of [NaN, Infinity, -Infinity, 1.5, 2147483648, "10"]) {
  const aBad = JSON.parse(mod.studio_analyze("from t", "sql.sqlite", false, false, 0, badNum, 0));
  assert.equal(aBad.ok, false);
  assert.equal(aBad.stage, "options");
  assert.equal(aBad.error.code, "invalid_limit");
  assert.equal(aBad.error.span, null);
  const fBad = JSON.parse(mod.studio_format("from t", badNum));
  assert.equal(fBad.ok, false);
  assert.equal(fBad.error.code, "invalid_limit");
  const allBad = JSON.parse(mod.studio_compile_all_dialects("from t", false, false, 0, 0, badNum));
  assert.equal(allBad.ok, false);
  assert.equal(allBad.error.code, "invalid_limit");
}
assert.equal(JSON.parse(mod.studio_analyze(null, "sql.sqlite", false, false, 0, 0, 0)).error.code, "invalid_argument");
assert.equal(JSON.parse(mod.studio_format(123, 0)).error.code, "invalid_argument");
assert.equal(JSON.parse(mod.studio_compile_all_dialects(undefined, false, false, 0, 0, 0)).error.code, "invalid_argument");

assert.equal(JSON.parse(mod.studio_format("from t", -1)).error.code, "invalid_limit");
assert.equal(JSON.parse(mod.studio_format("from employees | select { name }", 10)).error.code, "source_too_large");
assert.equal(JSON.parse(mod.studio_compile_all_dialects("from t", false, false, 0, 0, 999)).error.code, "invalid_limit");

// worker_core rejects NaN/float limits instead of coercing them silently to 0
const liveHandler = createWorkerHandler(async () => mod);
const nanWorkerReply = await liveHandler({
  reqId: 99,
  kind: "analyze",
  docVersion: 1,
  optionsHash: "nan",
  source: "from t",
  target: "sql.sqlite",
  maxExpansionSteps: NaN,
});
assert.equal(nanWorkerReply.ok, false);
assert.equal(nanWorkerReply.payload.error.code, "invalid_limit");

const ctePartial = JSON.parse(
  mod.studio_analyze("from e | take 10 | filter a > 1 | take 5 | filter b > 2 | select { a }", "sql.sqlite", false, false, 0, 0, 1)
);
assert.equal(ctePartial.ok, false);
assert.equal(ctePartial.stage, "sql");
assert.equal(ctePartial.error.code, "cte_limit_exceeded");
assert.ok(ctePartial.pl_ast && ctePartial.rq_ir && ctePartial.lineage);

// Per-dialect failure isolation
const isoBatch = JSON.parse(mod.studio_compile_all_dialects("from a | remove b", false, false, 0, 0, 0));
assert.equal(isoBatch.ok, true);
assert.equal(isoBatch.results.find((r) => r.dialect === "sql.postgres").ok, true);
assert.equal(isoBatch.results.find((r) => r.dialect === "sql.sqlite").ok, false);
assert.equal(isoBatch.results.find((r) => r.dialect === "sql.clickhouse").ok, false);

// 7. UTF-16 span accuracy: CJK + non-BMP emoji, CRLF, lone CR, EOF
const emojiSrc = "# 中文🚀注释\nfrom employees\nselect { ??? }";
const emRes = JSON.parse(mod.studio_analyze(emojiSrc, "sql.generic", false, false, 0, 0, 0));
assert.equal(emRes.ok, false);
assert.equal(emRes.stage, "parse");
const emSlice = emojiSrc.slice(emRes.error.span.utf16_start, emRes.error.span.utf16_end);
assert.ok(emSlice.includes("?"), `expected '?' at emoji span slice, got ${JSON.stringify(emSlice)}`);
assert.equal(emRes.error.span.start_line, 3);

const crlfSrc = "from employees\r\nselect { ??? }";
const crlfRes = JSON.parse(mod.studio_analyze(crlfSrc, "sql.generic", false, false, 0, 0, 0));
assert.equal(crlfRes.ok, false);
assert.ok(crlfSrc.slice(crlfRes.error.span.utf16_start, crlfRes.error.span.utf16_end).includes("?"));
assert.equal(crlfRes.error.span.start_line, 2);

const loneCrSrc = "from employees\rselect { ??? }";
const crRes = JSON.parse(mod.studio_analyze(loneCrSrc, "sql.generic", false, false, 0, 0, 0));
assert.equal(crRes.ok, false);
assert.ok(loneCrSrc.slice(crRes.error.span.utf16_start, crRes.error.span.utf16_end).includes("?"));

const eofSrc = "from employees\nselect {";
const eofRes = JSON.parse(mod.studio_analyze(eofSrc, "sql.generic", false, false, 0, 0, 0));
assert.equal(eofRes.ok, false);
assert.ok(eofRes.error.span.utf16_start >= 0 && eofRes.error.span.utf16_end <= eofSrc.length);

// 8. Format roundtrip & idempotency
const fmt1 = JSON.parse(mod.studio_format("from   employees\nfilter  salary>100\nselect {  name , salary }", 0));
assert.equal(fmt1.ok, true);
const fmt2 = JSON.parse(mod.studio_format(fmt1.formatted, 0));
assert.equal(fmt2.ok, true);
assert.equal(fmt1.formatted, fmt2.formatted);

// 9. worker_core missing-bundle error handling
const missingHandler = createWorkerHandler(async () => {
  throw new Error("ENOENT: missing dist/moonprql_studio.js");
});
const missReply = await missingHandler({ reqId: 1, kind: "init", docVersion: 0, optionsHash: "" });
assert.equal(missReply.ok, false);
assert.equal(missReply.initError, true);
assert.equal(missReply.error.code, "bundle_unavailable");
assert.ok(missReply.error.hint.includes("scripts/build_web_studio.py"));

// 10. Real `worker.js` driven inside Node worker_threads via thin `self` shim
const threadBoot = `
import { parentPort, workerData } from "node:worker_threads";
const listeners = [];
globalThis.self = {
  addEventListener(type, fn) {
    if (type === "message") listeners.push(fn);
  },
  postMessage(data) {
    parentPort.postMessage(data);
  },
};
parentPort.on("message", (data) => {
  for (const fn of listeners) fn({ data });
});
await import(workerData.workerJsUrl);
parentPort.postMessage({ __workerLoaded: true });
`;

const worker = new Worker(threadBoot, {
  eval: true,
  workerData: { workerJsUrl },
});

function nextWorkerMsg() {
  return new Promise((resolve, reject) => {
    const onMsg = (m) => {
      worker.off("error", onErr);
      resolve(m);
    };
    const onErr = (e) => {
      worker.off("message", onMsg);
      reject(e);
    };
    worker.once("message", onMsg);
    worker.once("error", onErr);
  });
}

const loaded = await nextWorkerMsg();
assert.equal(loaded.__workerLoaded, true);

worker.postMessage({ reqId: 1, kind: "init", docVersion: 0, optionsHash: "" });
const initMsg = await nextWorkerMsg();
assert.equal(initMsg.ok, true);
assert.equal(initMsg.payload.presets.length, 12);

worker.postMessage({
  reqId: 2,
  kind: "benchmark",
  docVersion: 1,
  optionsHash: "bench",
  compact: false,
  signatureComment: false,
  maxSourceBytes: 0,
  maxExpansionSteps: 0,
  maxCteCount: 0,
});
const benchMsg = await nextWorkerMsg();
assert.equal(benchMsg.ok, true);
assert.equal(benchMsg.payload.results.length, 12);
for (const r of benchMsg.payload.results) {
  assert.equal(r.passedExpectation, true, `benchmark preset ${r.id} did not match expectation: ${JSON.stringify(r)}`);
}

// Verify worker stays healthy after macro_bomb_defense in benchmark
worker.postMessage({
  reqId: 3,
  kind: "format",
  docVersion: 2,
  optionsHash: "fmt",
  source: "from   t | select { x }",
  maxSourceBytes: 0,
});
const fmtMsg = await nextWorkerMsg();
assert.equal(fmtMsg.ok, true);
assert.equal(fmtMsg.docVersion, 2);
assert.ok(fmtMsg.payload.formatted.includes("from t"));

await worker.terminate();

console.log(JSON.stringify({ sqliteSqls, latencyReport }));
"""

    res = run_checked(["node", "--input-type=module", "-e", node_script, bundle_url, worker_core_url, worker_js_url, graph_utils_url, i18n_url, share_utils_url])
    payload = json.loads(res.stdout.strip().splitlines()[-1])
    print(f"[3/5] Node ESM direct API, deep-expr safety, UTF-16 spans & Worker threads: PASS (latencies ms: {payload['latencyReport']})")
    return payload["sqliteSqls"]


def verify_sqlite_execution(sqlite_sqls: dict[str, str]) -> None:
    # 1. ecommerce_funnel
    conn = sqlite3.connect(":memory:")
    conn.execute(
        "CREATE TABLE orders (channel TEXT, status TEXT, quantity INT, unit_price REAL, discount REAL)"
    )
    conn.executemany(
        "INSERT INTO orders VALUES (?, ?, ?, ?, ?)",
        [
            ("web", "paid", 2, 60.0, 10.0),      # gross=120, net=110 (>50)
            ("web", "paid", 2, 60.0, 10.0),      # duplicate row preserved! gross=120, net=110
            ("web", "cancelled", 5, 100.0, 0.0), # excluded by status
            ("app", "paid", 1, 40.0, 0.0),       # net=40 (<=50 excluded)
            ("app", "paid", 3, 50.0, 20.0),      # gross=150, net=130 (>50)
            ("retail", "paid", 1, 80.0, 10.0),   # gross=80, net=70 (>50, but group sum=70 <=100 excluded)
        ],
    )
    cur = conn.execute(sqlite_sqls["ecommerce_funnel"])
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    assert cols == ["channel", "order_count", "total_gross", "total_net", "avg_net", "margin_ratio"], cols
    assert len(rows) == 2, rows
    assert rows[0][0] == "web" and rows[0][1] == 2 and abs(rows[0][3] - 220.0) < 1e-9, rows
    assert rows[1][0] == "app" and rows[1][1] == 1 and abs(rows[1][3] - 130.0) < 1e-9, rows
    conn.close()

    # 2. retention_window (rolling 3-day sum + lag + rank + NULL prev_spend on day 1)
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE daily_metrics (user_id INT, day_num INT, spend INT)")
    conn.executemany(
        "INSERT INTO daily_metrics VALUES (?, ?, ?)",
        [
            (1, 1, 40),   # rolling=40 (<100)
            (1, 2, 70),   # rolling=110, prev=40, rank=2
            (1, 3, 20),   # rolling=130, prev=70, rank=3
            (1, 4, 10),   # rolling=100 (70+20+10), prev=20, rank=4
            (2, 1, 120),  # rolling=120, prev=NULL, rank=1
        ],
    )
    cur = conn.execute(sqlite_sqls["retention_window"])
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    assert cols == ["user_id", "day_num", "spend", "rolling_3d_spend", "prev_spend", "day_rank"], cols
    assert rows == [
        (1, 2, 70, 110, 40, 2),
        (1, 3, 20, 130, 70, 3),
        (1, 4, 10, 100, 20, 4),
        (2, 1, 120, 120, None, 1),
    ], rows
    conn.close()

    # 3. multi_table_join (self-join emp vs mgr + NULL bonus & NULL manager_id)
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE employees (id INT, name TEXT, dept_id INT, manager_id INT, salary INT, bonus INT)")
    conn.execute("CREATE TABLE departments (id INT, name TEXT)")
    conn.executemany("INSERT INTO departments VALUES (?, ?)", [(10, "Core"), (20, "Data")])
    conn.executemany(
        "INSERT INTO employees VALUES (?, ?, ?, ?, ?, ?)",
        [
            (1, "Alice", 10, None, 120000, None),
            (2, "Bob", 10, 1, 90000, 10000),
            (3, "Carol", 20, 1, 45000, 5000),  # filtered out (<50000)
        ],
    )
    cur = conn.execute(sqlite_sqls["multi_table_join"])
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    assert cols == ["emp_id", "emp_name", "mgr_name", "dept_name", "total_comp", "dept_label"], cols
    assert rows == [
        (1, "Alice", None, "Core", 120000, "Core (Alice)"),
        (2, "Bob", "Alice", "Core", 100000, "Core (Bob)"),
    ], rows
    conn.close()

    # 4. recursive_loop
    conn = sqlite3.connect(":memory:")
    cur = conn.execute(sqlite_sqls["recursive_loop"])
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    assert cols == ["n", "running_total"], cols
    assert rows == [(1, 1), (2, 3), (3, 6), (4, 10), (5, 15)], rows
    conn.close()

    # 5. identifier_escaping (verifies column names, values, AND untouched `users` table!)
    conn = sqlite3.connect(":memory:")
    conn.execute("CREATE TABLE users (id INT, username TEXT)")
    conn.execute("INSERT INTO users VALUES (1, 'admin')")
    conn.execute('CREATE TABLE "audit; DROP TABLE users;--" ("""quoted"" col" INT, "user\'s name" TEXT)')
    conn.execute('INSERT INTO "audit; DROP TABLE users;--" VALUES (41, \'ok\'), (9, NULL)')
    cur = conn.execute(sqlite_sqls["identifier_escaping"])
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    assert cols == ["select", 'o\'clock "group"'], cols
    assert rows == [(10, None), (42, "ok")], rows
    # Confirm `users` table was NOT dropped or modified!
    assert conn.execute("SELECT id, username FROM users").fetchall() == [(1, "admin")]
    conn.close()

    # 6. types_and_modules (module + type alias + import + partial application + std.math.abs)
    conn = sqlite3.connect(":memory:")
    cur = conn.execute(sqlite_sqls["types_and_modules"])
    assert [d[0] for d in cur.description] == ["id", "final_amt"]
    assert cur.fetchall() == [(1, 45), (2, 30)]
    conn.close()

    # 7. from_text_csv_json (CSV + JSON inline tables joined & aggregated)
    conn = sqlite3.connect(":memory:")
    cur = conn.execute(sqlite_sqls["from_text_csv_json"])
    assert [d[0] for d in cur.description] == ["tier", "weighted"]
    assert cur.fetchall() == [("gold", 30), ("silver", 7)]
    conn.close()

    # 8. multiset_bag_intersect (SQLite BagAll exact duplicate multiplicity preservation!)
    conn = sqlite3.connect(":memory:")
    cur = conn.execute(sqlite_sqls["multiset_bag_intersect"])
    assert [d[0] for d in cur.description] == ["id"]
    assert cur.fetchall() == [(1,), (1,), (2,)]
    conn.close()

    print("[4/5] Real SQLite 3 execution equivalence (all 8 executable SQLite presets): PASS")


def verify_check_still_clean() -> None:
    run_checked([sys.executable, str(BUILD_SCRIPT), "--check"])
    print("[5/5] Post-test bundle integrity --check: PASS")


def main() -> int:
    check_build_and_freshness()
    check_static_assets()
    sqlite_sqls = run_node_esm_and_worker_suite()
    verify_sqlite_execution(sqlite_sqls)
    verify_check_still_clean()
    print("ALL WEB STUDIO AUTOMATED TESTS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
