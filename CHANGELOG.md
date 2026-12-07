# Changelog

All notable changes to `YKDshaxing/moonprql` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - Unreleased

### Added

- **Frontend (`syntax`)**: Full PRQL 0.13 lexer and parser with UTF-8 byte spans, caret-annotated diagnostics, deterministic PL AST JSON output, `ParseLimits` resource guardrails, and an idempotent comment-preserving formatter (`format`).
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
