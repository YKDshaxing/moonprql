# Changelog

All notable changes to `YKDshaxing/moonprql` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.2] - 2026-12-08

### Added

- **Complete `simdutf` & `mimalloc` MIT License Attribution & Cross-Platform Distribution Verification**:
  - Appended the verbatim `simdutf` MIT license notice (from the MoonBit toolchain's `CREDITS.md`) and Microsoft `mimalloc` MIT license notice (confirmed via `mi_malloc`/`mi_free`/`mimalloc` symbols in Linux and macOS native release executables) to [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE), fixed the Section 4 wording in `LICENSE` (`the License` -> `this License`), and added source provenance documentation pinned to `PRQL/prql@0.13.14`.
  - Added a visible bilingual `Apache-2.0 · NOTICE` footer in Web Studio (`examples/web-studio/index.html`, `i18n.js`, `styles.css`), synced `LICENSE` and `NOTICE` into `examples/web-studio/` during `scripts/build_web_studio.py`, and upgraded `scripts/package_cli.py`, `scripts/test_web_studio.py`, `scripts/release_audit.py`, `.github/workflows/pages.yml`, and `.github/workflows/release.yml` to enforce full verbatim license/disclaimer verification across all upstream components, binary linked-component scanning, byte-for-byte `LICENSE`/`NOTICE` equality, and same-SHA `verify-suite` gating (Ubuntu 3-target check/test, Web Studio, and clean-source Mooncakes package audit) before publishing releases.

### Changed

- Canonicalized `LICENSE` byte-for-byte against the Apache-2.0 text. The CLI release job reports dynamic dependencies and embedded copyright strings and checks every paragraph of the active toolchain's `lib/core/NOTICE` against the repository `NOTICE` after normalizing whitespace.
- **PRQL 0.13 Compatibility Roadmap & Documentation Precision**:
  - Updated [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md), [`docs/dialects.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md), [`docs/architecture.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md), [`README.md`](https://github.com/YKDshaxing/moonprql/blob/main/README.md), [`README.zh-CN.md`](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md), and the release notes template to clearly distinguish the verified `v0.1.1`/`v0.1.2` subset from MoonPRQL's final complete PRQL 0.13 compatibility target (including all remaining `prqlc 0.13.14` SQL targets and standard semantics, with zero public `.mbti` signature changes).
  - The remaining stages cover open-wildcard partitioned `take`, duplicate output aliases, CSV/JSON `from_text`, six SQL targets and `sql.any`, function type checking, and SQLite timezone normalization. The final checklist covers types and modules, dates and diagnostics, windows and sets, and numeric precision.

### Fixed

- A. With `prqlc 0.13.14` as the reference, aggregate `sum` returns zero for empty and all-NULL inputs. Window `sum` preserves NULL results and defaults to the whole partition when ordered without an explicit frame.
- B. `rank col` and `rank_dense col` use the enclosing window order and track rowset, partition, and ordering dependencies. Rank arguments accept scalar expressions and reject nested window or aggregate calls before an unused computation can be emitted. `rank this`, `rank_dense this`, and `row_number this` remain supported.
- D. Duplicate `let` and `into` declarations in the same lexical scope return a semantic diagnostic. Nested lexical shadowing and `derive` column replacement remain supported.
- H. `prql version:` validates Cargo version requirements against PRQL `0.13.14` and reports `invalid_header` for invalid or unsatisfied requirements.

## [0.1.1] - 2026-12-08

### Added

- **Apache-2.0 Section 4(d) `NOTICE` Compliance Across All Distributions**:
  - Added repository-root [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) reproducing upstream `moonbitlang/core` (International Digital Economy Academy and third-party components) as well as MoonBit native runtime and `libbacktrace` attribution notices.
  - Updated `scripts/package_cli.py`, `.github/workflows/release.yml`, `scripts/build_web_studio.py`, `.github/workflows/pages.yml`, `scripts/test_web_studio.py`, and `scripts/release_audit.py` so every CLI release archive, Mooncakes package, Web Studio JS ESM bundle (`dist/moonprql_studio.js`), and GitHub Pages deployment bundles and enforces `NOTICE` + `LICENSE` preservation.
- **Bilingual Web Studio Redesign & Productivity Features**:
  - Redesigned `examples/web-studio` UI with instant **中文 / EN** language switching, zero-backend `#s=` shareable URLs, keyboard shortcuts (`Ctrl/Cmd+Enter`, `Alt/Option+Shift+F`), and `.sql` / `.svg` / `.json` exports, deployed to GitHub Pages.

### Fixed

- **MoonBit `v1.0.0-rc2` Native Compatibility**: Replaced pattern destructuring on `@utf8.Malformed(_)` in `cmd/moonprql/main.mbt` so `moon check --frozen --deny-warn --target native` passes cleanly on both `moonc v1.0.0-rc1` and `v1.0.0-rc2`.

## [0.1.0] - 2026-12-07

### Added

- **Frontend (`syntax`)**: Lexer and parser for the implemented PRQL 0.13 syntax with UTF-8 byte spans, caret-annotated diagnostics, deterministic PL AST JSON output, `ParseLimits` resource guardrails, and an idempotent comment-preserving formatter (`format`).
- **Semantic Analyzer & RQ IR (`semantic`, `rq`)**: Lexical scoping, `let` scalar/CTE/function expansion with cycle & expansion-step protection (`CompileLimits`), relational frame tracking, `std.*` standard library builtins, and deterministic RQ IR JSON serialization.
- **Anchor CTE Planner & Multi-Dialect SQL Backend (`sql`)**: Automatic Anchor-split CTE materialization, SQL plan inspection (`inspect_query_plan` / `inspect_sql_plan`), and dialect-safe code generation for 7 SQL dialects (`sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`), including identifier/string escaping hardened against dialect-specific quoting and session-mode pitfalls.
- **Static Column Lineage Analyzer (`lineage`)**: Output column, source table, dependency role, transform tag, `$param`, and opaque `s-string` lineage graph extraction with deterministic JSON serialization.
- **Native CLI (`cli`, `cmd/moonprql`)**: Pure three-target CLI dispatcher plus zero-dependency native executable with `compile`, `parse`, `resolve`, `lineage`, `fmt` (atomic write with optimistic conflict detection), `targets`, `version`, and `--error-format json` NDJSON diagnostics.
- **Offline Web Studio (`cmd/studio`, `examples/web-studio`)**: MoonBit JS ESM studio engine and zero-CDN browser workbench featuring live SQL compilation across all 7 dialects, CTE plan inspector, column lineage SVG graph, canonical PRQL formatter, and Module Web Worker execution.
- **Dual-Execution Differential Oracle & Release Engineering**:
  - 210+ real SQLite 3 dual-execution differential test cases against official `prqlc 0.13.14`, plus 7-dialect compile matrix, shared negative diagnostics, and defensive guardrail suites (`scripts/oracle_diff.py`, `testdata/oracle/`, `testdata/sqlite_datasets/schema.sql`).
  - Reproducible release CLI build & packaging scripts (`scripts/build_cli.py`, `scripts/package_cli.py`) generating normalized `.zip` / `.tar.gz` archives, `SHA256SUMS`, and `build-info.json`.
  - Clean-source `moon package` & isolated external consumer 3-target byte-determinism audit (`scripts/release_audit.py`).
  - Runnable examples (`examples/basic-compile`, `examples/lineage-audit`, `examples/analytics-suite`, `examples/web-studio`), bilingual README, technical `docs/`, and upgraded multi-platform GitHub Actions CI.
