# MoonPRQL (`YKDshaxing/moonprql`)

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/)
· [**Live Web Studio (Try Online)**](https://ykdshaxing.github.io/moonprql/?lang=en)
· [**mooncakes.io (`YKDshaxing/moonprql@0.1.1`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Release `v0.1.1`**](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)

Pure MoonBit (`moonc >= 1.0.0-rc1`) compiler, column lineage analyzer, canonical formatter, native CLI, and zero-backend Web Studio for **PRQL** (*Pipelined Relational Query Language*, 0.13.x).

Zero external dependencies. Runs identically across **`wasm-gc`**, **`js`**, and **`native`** targets, verified by a **210+ query dual-execution oracle** comparing MoonPRQL against official **`prqlc 0.13.14`** on real **SQLite 3** result sets.

[中文文档 (README.zh-CN.md)](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md) · [Architecture](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [SQL Dialects](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [Column Lineage](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI Reference](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [Upstream & Compatibility](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [Changelog](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## Highlights

- **Full Three-Stage Compiler Pipeline (`PRQL -> PL -> RQ -> SQL`)**:
  - `syntax`: PRQL 0.13 lexer, Pratt/pipeline parser with UTF-8 byte spans, caret diagnostics, and comment-preserving idempotent formatter (`format`).
  - `semantic` + `rq`: lexical scope & `let` constant/CTE/function expansion, frame & column tracking, `std.*` standard library, and database-independent Relational Query (RQ) IR with deterministic JSON output.
  - `sql`: Anchor-split CTE planner (`WITH table_0 AS (...), ...`) and dialect-safe code generator for **7 SQL dialects**: `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`.
- **Static Column Lineage Analyzer (`lineage`)**: traces output columns, joins, aggregations, window partition/sort contexts, set operations, recursive loops, `$param` bindings, and opaque `s"..."` fragments into deterministic JSON graphs.
- **Defensive Guardrails (`ParseLimits` & `CompileLimits`)**: protects against oversized inputs, deep nesting, recursive macro loops (`recursion_detected`), exponential macro expansion (`expansion_steps_exceeded`), excessive CTE materialization, SQL identifier injection, and dialect-unsafe escaping.
- **Dual-Execution Differential Oracle**: **210 SQLite 3 dual-execution queries** (comparing MoonPRQL vs official `prqlc 0.13.14` row-by-row on real SQLite 3), plus **39** 7-dialect compile checks, **10** shared negative tests, and **8** defensive guardrail checks.
- **Native CLI & Live Bilingual Web Studio**: zero-dependency native `moonprql` executable (`compile`, `parse`, `resolve`, `lineage`, `fmt`, `targets`) and live zero-backend **中文 / EN** browser studio at [**ykdshaxing.github.io/moonprql**](https://ykdshaxing.github.io/moonprql/?lang=en) (source in [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio)) with shareable `#s=` URLs, keyboard shortcuts, and `.sql`/`.json`/`.svg` exports.

---

## Installation (MoonBit Library)

> Note: `YKDshaxing/moonprql` targets `moonc >= 1.0.0-rc1` (verified on `moonc v1.0.0-rc1` & `v1.0.0-rc2`).

Install the published package directly from [mooncakes.io](https://mooncakes.io/docs/YKDshaxing/moonprql):

```bash
moon add YKDshaxing/moonprql
```

Or import it from a local workspace checkout (as demonstrated in [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) and [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit)):

```moonbit
// moon.mod
import {
  "YKDshaxing/moonprql@0.1.1",
}
```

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
| `compile(source)` / `compile_with_options(source, options)` | End-to-end `PRQL -> PL -> RQ -> SQL` compilation |
| `format(source)` / `format_with_limits(source, limits)` | Comment-preserving canonical PRQL formatting (idempotent) |
| `parse(source)` / `parse_to_json(source)` | Parse PRQL source into PL AST / deterministic JSON |
| `resolve(source)` / `resolve_to_json(source)` | Semantic resolution into database-independent RQ IR |
| `lineage(source)` / `lineage_to_json(source)` | Output column lineage & dependency graph extraction |
| `inspect_sql_plan(source, options~)` | Inspect Anchor-split CTE stages, `is_recursive`, and final SQL |
| `sql_targets()` / `supported_targets()` / `version()` | Inspect implemented SQL dialects and package version |

---

## Native CLI

Download prebuilt zero-dependency binaries (`windows-x86_64`, `linux-x86_64`, `linux-arm64`, `macos-arm64`) with verified `SHA256SUMS` from [**GitHub Release `v0.1.1`**](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1), or build and smoke-test locally from source:

```bash
python scripts/build_cli.py
```

Example commands:

```bash
# Compile PRQL from stdin or file to a target SQL dialect
moonprql compile -t sql.postgres examples/analytics-suite/01_ecommerce_funnel.prql

# Canonical formatting check / atomic in-place write
moonprql fmt --check examples/analytics-suite/*.prql
moonprql fmt --write query.prql

# Inspect PL AST, RQ IR, or column lineage as deterministic JSON
moonprql parse --json query.prql
moonprql resolve --json query.prql
moonprql lineage --json examples/analytics-suite/03_revenue_join.prql

# List supported SQL targets
moonprql targets
```

See [`docs/cli.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) for all flags, exit codes (`0` / `1` / `2`), and `--error-format json` NDJSON diagnostics.

---

## Runnable Examples

| Example | Description | How to Run |
|---|---|---|
| [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) | Three-target (`wasm-gc` / `js` / `native`) multi-dialect compile, format, and CTE plan inspection | `cd examples/basic-compile && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) | Three-target column lineage & parameter dependency audit | `cd examples/lineage-audit && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/analytics-suite`](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) | Five analytical PRQL queries (funnel, cohort, joins, recursive `loop`, set reconciliation) | `moonprql compile -t sql.sqlite examples/analytics-suite/01_ecommerce_funnel.prql` |
| [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) | Live bilingual (`中文 / EN`) zero-backend PRQL Studio compiled via `cmd/studio` JS ESM, deployed at [**ykdshaxing.github.io/moonprql**](https://ykdshaxing.github.io/moonprql/?lang=en) via [`pages.yml`](https://github.com/YKDshaxing/moonprql/blob/main/.github/workflows/pages.yml) (with `#s=` share links & `.sql`/`.json`/`.svg` export) | Open online or run `python scripts/build_web_studio.py && python -m http.server 8000 -d examples/web-studio` |

---

## Reproducible Local Verification

```bash
# 1. Format, interface check, and 3-target library check & test
moon fmt --check
moon info --frozen
moon check --frozen --deny-warn --target wasm-gc
moon check --frozen --deny-warn --target js
moon check --frozen --deny-warn --target native
moon test --frozen --deny-warn --target wasm-gc
moon test --frozen --deny-warn --target js
moon test --frozen --deny-warn --target native

# 2. Native release CLI build, reproducible archive packaging & unpacked smoke test
python scripts/build_cli.py
python scripts/package_cli.py --verify

# 3. 210+ query dual-execution oracle against official prqlc 0.13.14 & SQLite 3
python scripts/oracle_diff.py --prqlc /path/to/prqlc

# 4. Web Studio JS ESM build & Node worker/graph verification
python scripts/test_web_studio.py

# 5. Clean-source moon package + isolated external consumer 3-target byte-determinism audit
python scripts/release_audit.py
```

---

## License & Upstream Attribution

Licensed under the [Apache License 2.0](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE). Third-party and upstream standard library/runtime attribution notices (including `moonbitlang/core` International Digital Economy Academy and `libbacktrace` notices under Apache-2.0 Section 4(d)) are preserved in [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) and bundled with every compiled CLI release archive, Web Studio JS bundle, Mooncakes package, and GitHub Pages deployment.

MoonPRQL is an independent, clean-room MoonBit implementation targeting the public PRQL 0.13 language specification pioneered by [PRQL/prql](https://github.com/PRQL/prql) (Apache-2.0). See [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) for compatibility notes and documented behavioral differences.
