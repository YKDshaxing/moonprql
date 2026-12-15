# MoonPRQL (`YKDshaxing/moonprql`)

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/)
· [**Live Web Studio (Try Online)**](https://ykdshaxing.github.io/moonprql/?lang=en)
· [**mooncakes.io (`YKDshaxing/moonprql`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)
· [**NOTICE**](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL is a MoonBit compiler and tooling suite for **PRQL 0.13** (*Pipelined Relational Query Language*). Release **`v0.2.0`** implements all **13 concrete `prqlc 0.13.14` SQL targets** plus the `sql.any` target wildcard, PRQL 0.13 language & standard-library milestones M1–M2C (`type` declarations, module `import`, chained partial application & higher-order type checking, RFC 4180 CSV/JSON `from_text`, `std.read_*`, `std.math.*`, nested ranking dependencies, opt-in strict `SemanticPolicy`/`SqlPolicy` APIs), static column lineage, a comment-preserving formatter, a four-platform native CLI, and a bilingual, zero-backend Web Studio.

The MoonBit library has no additional Mooncakes package dependencies. `v0.2.0` passes **198 `wasm-gc`**, **202 `js`**, and **198 `native`** unit tests (`--frozen --deny-warn`), plus **532 Oracle checks** against `prqlc 0.13.14` and SQLite 3.53.2. [Compatibility & verification details](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)

[中文文档 (README.zh-CN.md)](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md) · [Architecture](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [SQL Dialects](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [Column Lineage](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI Reference](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [Upstream & Compatibility](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [Changelog](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## Highlights

- **Three-Stage Compiler Pipeline (`PRQL -> PL -> RQ -> SQL`)**:
  - `syntax`: Lexer (with proleptic Gregorian calendar, time, and TZ offset validation), Pratt/pipeline parser (`type`, `import`, annotations, ranges, tuples), UTF-8 byte spans, caret diagnostics, and comment-preserving idempotent formatter (`format`).
  - `semantic` + `rq`: Lexical scope, module `import` (re-exports, forward imports, `std.*`), `let` scalar/CTE/function expansion with chained positional/named partial application & HOF type checking, `from_text` (CSV/JSON), `std.read_*`, `std.math.*`, `SemanticPolicy`, and database-independent Relational Query (RQ) IR with deterministic JSON output.
  - `sql`: Anchor-split CTE planner (`WITH table_0 AS (...), ...`) with `_mp_expr_*` open-wildcard CTE isolation, `SqlPolicy` (`SqliteProfile`, `IntersectMode`, `reject_format_specifiers`), and dialect-safe code generator for **all 13 concrete `prqlc 0.13.14` SQL targets**: `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`, `sql.ansi`, `sql.mssql`, `sql.snowflake`, `sql.redshift`, `sql.glaredb`, `sql.oracle` (plus `sql.any` target selection).
- **Static Column Lineage Analyzer (`lineage`)**: traces known output columns, joins, aggregations, window partition/sort contexts, set operations, recursive loops, and `$param` bindings into deterministic JSON graphs; unknown wildcard columns and raw `s"..."` SQL fragments are explicitly marked incomplete or opaque.
- **Defensive Guardrails (`ParseLimits` & `CompileLimits`)**: resource limits against oversized inputs, deep nesting, recursive macro loops (`recursion_detected`), exponential macro expansion (`expansion_steps_exceeded`), excessive CTE materialization, plus SQL identifier quoting, cast-type whitelist validation, and dialect-aware string escaping.
- **Dual-Execution & Compatibility Oracle** compares MoonPRQL and official `prqlc 0.13.14` on **328 queries run in SQLite 3** (including expected runtime error verification) and includes **104** 13-target compile/diagnostic checks, **63** shared negative tests, and **37** guardrail checks (**532 total**).
- **Native CLI & Bilingual Web Studio**: zero-dependency native `moonprql` executable (`compile`, `parse`, `resolve`, `lineage`, `fmt`, `targets`) and zero-backend **中文 / EN** browser studio in [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) supporting all 13 concrete SQL dialects (+ `sql.any` auto target selection), shareable `#s=` URLs, keyboard shortcuts, and `.sql`/`.json`/`.svg` exports ([hosted deployment](https://ykdshaxing.github.io/moonprql/?lang=en) reflects the currently deployed Pages release).

---

## Installation (MoonBit Library)

> Note: `YKDshaxing/moonprql` targets `moonc >= 1.0.0-rc1` (verification records are available for `moonc v1.0.0-rc1` and `v1.0.0-rc2`).

The following command installs the latest published Mooncakes version ([Mooncakes package](https://mooncakes.io/docs/YKDshaxing/moonprql)):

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
| `compile(source)` / `compile_with_options(source, options)` / `compile_with_policy(source, options, sem_policy, sql_policy)` | End-to-end `PRQL -> PL -> RQ -> SQL` compilation (with optional opt-in strict `SemanticPolicy` / `SqlPolicy`) |
| `format(source)` / `format_with_limits(source, limits)` | Comment-preserving canonical PRQL formatting (idempotent) |
| `parse(source)` / `parse_to_json(source)` | Parse PRQL source into PL AST / deterministic JSON |
| `resolve(source)` / `resolve_with_options(source, options)` / `resolve_to_json(source)` | Semantic resolution into database-independent RQ IR |
| `lineage(source)` / `lineage_to_json(source)` | Output column lineage & dependency graph extraction |
| `inspect_sql_plan(source, options~)` / `inspect_sql_plan_with_policy(...)` | Inspect Anchor-split CTE stages, `is_recursive`, and final SQL |
| `sql_targets()` / `supported_targets()` / `version()` | Inspect all 13 implemented SQL dialects (+ `sql.any`) and package version |

---

## Native CLI

Download prebuilt native CLI archives (`windows-x86_64`, `linux-x86_64`, `linux-arm64`, `macos-arm64`) with verified `SHA256SUMS` from [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases) (published automatically on tagged releases), or build and smoke-test locally from source:

```bash
python scripts/build_cli.py
```

Example commands:

```bash
# Compile PRQL from stdin or file to a target SQL dialect
moonprql compile -t sql.postgres examples/analytics-suite/01_ecommerce_funnel.prql

# Canonical formatting check / atomic in-place write
# (the shell expands the glob in Bash/zsh; `fmt --check` accepts multiple files.
#  Windows PowerShell passes `*.prql` literally, so use:
#  moonprql fmt --check (Get-ChildItem examples/analytics-suite/*.prql).FullName)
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

# 3. SQLite 3 dual execution and compile-time compatibility checks
python scripts/oracle_diff.py --prqlc /path/to/prqlc

# 4. Web Studio JS ESM build & Node worker/graph verification
python scripts/test_web_studio.py

# 5. Clean-source moon package + isolated external consumer 3-target byte-determinism audit
python scripts/release_audit.py
```

Use `prqlc 0.13.14`. You can set `PRQLC_BIN` instead of passing `--prqlc`. The runner searches `PATH` when neither is set and exits with an error for an invalid configured path.

---

## License & Upstream Attribution

MoonPRQL uses Apache-2.0. `v0.2.0` verification checks the **59-file** Mooncakes source package, the 5-file native CLI archives, and the staged Web Studio site. Each carries the repository `LICENSE` and the **19,344-byte** `NOTICE` with third-party attributions and license terms for `moonbitlang/core`, `libbacktrace`, `simdutf`, and `mimalloc`. The Web Studio JS bundle also includes an attribution header. [LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) · [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL targets complete compatibility with the public PRQL 0.13 language specification pioneered by [PRQL/prql](https://github.com/PRQL/prql) (Apache-2.0, pinned baseline `0.13.14`). See [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) for the compatibility target and current stage behavior.
