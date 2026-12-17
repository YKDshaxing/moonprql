# MoonPRQL (`YKDshaxing/moonprql`)

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/)
· [**Live Web Studio (Try Online)**](https://ykdshaxing.github.io/moonprql/?lang=en)
· [**mooncakes.io (`YKDshaxing/moonprql`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)
· [**NOTICE**](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)
· [**Security**](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md)

MoonPRQL is a pure MoonBit compiler and tooling suite for **PRQL 0.13** (*Pipelined Relational Query Language*). Release **`v0.3.1`** implements all **13 concrete `prqlc 0.13.14` SQL targets** plus `sql.any`, complete M1–M2C PRQL 0.13 language & standard-library semantics, static column & detailed execution-dependency lineage (with hardened default URI credential redaction), a comment-preserving idempotent formatter, a four-platform native CLI, an offline bilingual Web Studio `v2`, and a standalone zero-dependency JS/TS SDK.

The MoonBit library has zero additional Mooncakes package dependencies. `v0.3.1` passes **219 `wasm-gc`**, **224 `js`**, and **219 `native`** unit tests (`--frozen --deny-warn`), multi-engine Oracle verification against `prqlc 0.13.14` (SQLite 3 + math extension in CI, DuckDB 2.0.1, PostgreSQL 16 CI / 17.12 local, 107 13-dialect matrix checks, 63 shared negatives, and 48 guardrails), **10,000 formatter fuzz cases** (with `--min-compiled-ok-ratio 0.70` and native CLI spot checks), **87 Windows / 88 POSIX native CLI red-team tests**, and **15 Windows + 16 POSIX C I/O bridge fault-injection tests**. [Acceptance report](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [v0.3.0 Release evidence](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) · [Benchmarks vs `prqlc`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)

[中文文档 (README.zh-CN.md)](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md) · [Architecture](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [SQL Dialects](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [Column Lineage](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI Reference](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) · [Benchmarks](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) · [Acceptance](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [Release 0.3.0](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) · [Upstream & Compatibility](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [Changelog](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## Highlights

- **Modular Three-Stage Compiler Pipeline (`PRQL -> PL -> RQ -> SQL`)**:
  - `syntax`: Lexer (proleptic Gregorian calendar, time, and TZ offset validation), Pratt/pipeline parser (`type`, `import`, annotations, ranges, tuples), UTF-8 byte spans, dual-layer depth guardrails, caret diagnostics, and comment-preserving idempotent formatter (`format`).
  - `semantic` (9 modular files) + `rq`: Lexical scope, module `import` (re-exports, forward imports, `std.*`), `let` scalar/CTE/function expansion with chained positional/named partial application & HOF type checking, RFC 4180 CSV/JSON `from_text`, `std.read_*`, `std.math.*`, `SemanticPolicy`, shared RQ static analysis (`rq/analysis.mbt`), and deterministic RQ IR JSON.
  - `sql` (10 Anchor CTE modules + 10 expression/dialect modules): Anchor-split CTE planner (`WITH table_0 AS (...), ...`) with `_mp_expr_*` open-wildcard isolation, `SqlPolicy` (`SqliteProfile`, `IntersectMode`, `reject_format_specifiers`), CTE plan inspection (`inspect_sql_plan`), and dialect-safe codegen for **all 13 concrete `prqlc 0.13.14` SQL targets**: `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`, `sql.ansi`, `sql.mssql`, `sql.snowflake`, `sql.redshift`, `sql.glaredb`, `sql.oracle` (plus `sql.any`).
- **Static Column & Detailed Execution-Dependency Lineage (`lineage`)**:
  - `QueryLineage` traces known output columns, joins, aggregations, window partition/sort contexts, set operations, recursive loops, and `$param` bindings into deterministic JSON graphs, marking unknown wildcards and raw `s"..."` fragments explicitly.
  - Additive `DetailedLineage` (`lineage_detailed*`, `inspect_query_dependencies`) adds validated `std.read_*` `FileSourceInfo` (redacting URI userinfo, percent-encoded query param names, and AWS/GCS/Azure/OSS/COS signed URL tokens by default) and live `rank`/`rank_dense` nested-window `ExecutionDependency` tracking across CTEs, `SetOp` arms, and `Loop` relations.
- **Multi-Engine Live Oracle & Performance Verified Against `prqlc 0.13.14`**:
  - Live verification against `prqlc 0.13.14` across **SQLite 3** (**328** core + **22** math extension dual-execution), **DuckDB 2.0.1** (**64** live: **56** dual-execution + **8** extension/deviation assertions), and **PostgreSQL 16.16 CI / 17.12 local** (**64** live: **56** dual-execution + **8** extension/deviation assertions), plus **107** 13-dialect compile checks (`85` dual-compiler + `22` documented skips), **63** shared negatives, **48** guardrails, and **10,000** formatter fuzz cases.
  - Native CLI cold-start median (Windows 11, including process spawn across 6 queries) **19.13–20.68 ms** vs official Rust `prqlc 0.13.14` **43.01–47.53 ms** (**0.40×–0.46×**, i.e., **2.2×–2.5× faster**); in-process JS ESM compile **0.49–0.85 ms** single dialect / **1.01–2.72 ms** all 13 dialects ([`docs/benchmarks.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)).
- **Four-Platform Native CLI, Bilingual Web Studio `v2` & Standalone JS SDK**:
  - Native `moonprql` CLI (`compile`, `plan`, `parse`, `resolve`, `lineage --detailed`, atomic `fmt --write`, `targets`) exposing all 6 policy flags and 8 `--max-*` limits, hardened by 15 Windows + 16 POSIX C I/O bridge fault-injection tests.
  - Zero-backend **中文 / EN** Web Studio `v2` ([`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio)) with 12 presets, 13-dialect diffing, policy/limit panels, detailed lineage SVG/JSON export, and `v1`/`v2` `#s=` share links.
  - Standalone zero-dependency JS/TS SDK ([`js/`](https://github.com/YKDshaxing/moonprql/tree/main/js)) exporting `info`, `compile`, `compileAllDialects`, `parse`, `resolve`, `format`, `lineage`, `inspectPlan`, and `MoonprqlError`.

---

## Installation (MoonBit Library)

> Note: `YKDshaxing/moonprql` targets `moonc >= 1.0.0-rc1` (locked verification on `moonc v1.0.0-rc1`).

```bash
moon add YKDshaxing/moonprql
```

To build directly against a local checkout, use a `moon.work` workspace as shown in [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) and [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit).

---

## Quick Start (MoonBit API)

```moonbit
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
    #|take 5
    #|
  let opts = @sql.CompileOptions::for_dialect(@sql.Dialect::Postgres)
  match @moonprql.compile_with_options(prql, opts) {
    Ok(sql_text) => println(sql_text)
    Err(err) => println(err.render(prql))
  }
}
```

Core root-package entry points (see [`moonprql.mbt`](https://github.com/YKDshaxing/moonprql/blob/main/moonprql.mbt)):

| Function | Purpose |
|---|---|
| `compile` / `compile_with_options` / `compile_with_policy` | End-to-end `PRQL -> PL -> RQ -> SQL` compilation (with optional `SemanticPolicy` / `SqlPolicy` & `CompileLimits`) |
| `format` / `format_with_limits` | Comment-preserving canonical PRQL formatting (idempotent) |
| `parse` / `parse_to_json` | Parse PRQL source into PL AST / deterministic JSON |
| `resolve` / `resolve_with_options` / `resolve_to_json` | Semantic resolution into database-independent RQ IR |
| `lineage` / `lineage_with_options` / `lineage_to_json` | Static column lineage & dependency graph extraction |
| `lineage_detailed` / `lineage_detailed_with_options` / `inspect_query_dependencies` | Detailed lineage with redacted `FileSourceInfo` & live `rank` nested-window `ExecutionDependency` |
| `inspect_sql_plan` / `inspect_sql_plan_with_policy` | Inspect Anchor-split CTE stages, `is_recursive`, and final SQL |
| `sql_targets()` / `supported_targets()` / `version()` | Inspect all 13 concrete SQL dialects (+ `sql.any`) and package version |

---

## Native CLI

Download prebuilt native CLI archives (`windows-x86_64`, `linux-x86_64`, `linux-arm64`, `macos-arm64`) with verified `SHA256SUMS` from [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases), or build locally from source:

```bash
python scripts/build_cli.py
```

Example commands:

```bash
# Compile PRQL to any of the 13 SQL dialects (with optional strict policy / limits)
moonprql compile -t sql.postgres --strict-duplicate-aliases examples/analytics-suite/01_ecommerce_funnel.prql

# Inspect Anchor-split CTE plan as text or JSON
moonprql plan -t sql.postgres --json examples/analytics-suite/01_ecommerce_funnel.prql

# Extract standard or detailed column + execution-dependency lineage JSON
moonprql lineage --detailed --json examples/analytics-suite/03_revenue_join.prql

# Canonical formatting check / atomic in-place write
# (Windows PowerShell: moonprql fmt --check (Get-ChildItem examples/analytics-suite/*.prql).FullName)
moonprql fmt --check examples/analytics-suite/*.prql
moonprql fmt --write query.prql

# List supported SQL targets
moonprql targets
```

See [`docs/cli.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) for all commands, 6 policy flags, 8 `--max-*` limits, exit codes (`0` / `1` / `2`), and `--error-format json` NDJSON diagnostics.

---

## Runnable Examples & JS SDK

| Deliverable | Description | How to Run |
|---|---|---|
| [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) | Three-target (`wasm-gc` / `js` / `native`) multi-dialect compile, format, and CTE plan inspection | `cd examples/basic-compile && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) | Three-target column lineage & parameter dependency audit | `cd examples/lineage-audit && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/analytics-suite`](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) | Five analytical PRQL queries (funnel, cohort, joins, recursive `loop`, set reconciliation) | `moonprql compile -t sql.sqlite examples/analytics-suite/01_ecommerce_funnel.prql` |
| [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) | Bilingual (`中文 / EN`) zero-backend PRQL Studio `v2` ([live site](https://ykdshaxing.github.io/moonprql/?lang=en)) with 12 presets, policy/limit panels, `#s=` share links & `.sql`/`.json`/`.svg` export | `python scripts/build_web_studio.py && python -m http.server 8000 -d examples/web-studio` |
| [`js/`](https://github.com/YKDshaxing/moonprql/tree/main/js) | Standalone zero-dependency ESM SDK with TypeScript declarations (`index.d.ts`) | `python scripts/build_web_studio.py && node --test js/test/sdk.test.mjs` |

---

## Reproducible Local Verification

```bash
# One-command quick acceptance (3-target tests, C bridge, CLI, Studio, JS SDK, 1,000-case fuzzer)
python scripts/run_acceptance.py --profile quick

# Full local acceptance (10,000-case fuzzer, SQLite+DuckDB live oracles, prqlc benchmarks, clean-source audit, CLI package)
python scripts/run_acceptance.py --profile full --prqlc /path/to/prqlc --engines duckdb

# Strict release acceptance (clean git HEAD + SQLite math + DuckDB + PostgreSQL fail-closed)
python scripts/run_acceptance.py --profile release --prqlc /path/to/prqlc --engines duckdb,postgres --postgres-dsn "..."
```

Use `prqlc 0.13.14` (via `--prqlc`, `PRQLC_BIN`, or `PATH`). See [`docs/contest-acceptance.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) for the complete 7-dimension acceptance breakdown and [`SECURITY.md`](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) for resource-limit and trust-boundary contracts.

---

## License & Upstream Attribution

MoonPRQL uses Apache-2.0. `v0.3.1` verification audits the **89-file** clean-source Mooncakes package, the 5-file native CLI archives, the Web Studio static bundle, and the `js/` SDK distribution. Every artifact carries the repository `LICENSE` (`11,358 B`, pure LF) and `NOTICE` (`19,344 B`, pure LF) preserving third-party attributions and license terms for `moonbitlang/core`, `libbacktrace`, `simdutf`, and `mimalloc`. [LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) · [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL targets complete compatibility with the public PRQL 0.13 language specification pioneered by [PRQL/prql](https://github.com/PRQL/prql) (Apache-2.0, pinned baseline `0.13.14`). See [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) for compatibility details.
