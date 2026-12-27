# MoonPRQL

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/)

[**Try Web Studio**](https://ykdshaxing.github.io/moonprql/?lang=en) · [Mooncakes](https://mooncakes.io/docs/YKDshaxing/moonprql) · [Releases](https://github.com/YKDshaxing/moonprql/releases) · [Docs](https://github.com/YKDshaxing/moonprql/tree/main/docs) · [简体中文](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md)

MoonPRQL is an independent PRQL compiler and static column lineage analyzer built entirely in MoonBit. Generate SQL for **13 dialects** and trace output columns back to their sources without connecting to a database.

[![Web Studio showing the multi-table and self-join preset alongside the generated PostgreSQL query](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-overview-en.png)](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-overview-en.png)

## MoonPRQL in 30 seconds

PRQL (Pipelined Relational Query Language) lets you write a query in the order you want the data transformed.

Which ten departments have the highest average salary if we count only employees earning more than 5,000? [Open the query in Web Studio](https://ykdshaxing.github.io/moonprql/#s=eyJ2IjoxLCJxIjoiZnJvbSBlbXBsb3llZXNcbmZpbHRlciBzYWxhcnkgPiA1MDAwXG5ncm91cCBkZXBhcnRtZW50IChcbiAgYWdncmVnYXRlIHsgYXZnX3NhbGFyeSA9IGF2ZXJhZ2Ugc2FsYXJ5IH1cbilcbnNvcnQgey1hdmdfc2FsYXJ5fVxudGFrZSAxMCIsImQiOiJzcWwucG9zdGdyZXMiLCJjIjowLCJzIjowLCJ0IjoiY29tcGlsZXIiLCJsIjoiZW4ifQ) to see the PostgreSQL output.

```prql
from employees
filter salary > 5000
group department (
  aggregate { avg_salary = average salary }
)
sort {-avg_salary}
take 10
```

With **Signature** off, MoonPRQL generates this PostgreSQL query.

```sql
SELECT
  department,
  AVG(salary) AS avg_salary
FROM
  employees
WHERE
  salary > 5000
GROUP BY
  department
ORDER BY
  avg_salary DESC
LIMIT 10
```

Switch to **SQL Server** (`sql.mssql`). The same `take 10` now produces `SELECT TOP (10)` at the start of the query and drops the trailing `LIMIT 10`.

## Where does `avg_salary` come from?

[Open Column Lineage](https://ykdshaxing.github.io/moonprql/#s=eyJ2IjoxLCJxIjoiZnJvbSBlbXBsb3llZXNcbmZpbHRlciBzYWxhcnkgPiA1MDAwXG5ncm91cCBkZXBhcnRtZW50IChcbiAgYWdncmVnYXRlIHsgYXZnX3NhbGFyeSA9IGF2ZXJhZ2Ugc2FsYXJ5IH1cbilcbnNvcnQgey1hdmdfc2FsYXJ5fVxudGFrZSAxMCIsImQiOiJzcWwucG9zdGdyZXMiLCJjIjowLCJzIjowLCJ0IjoibGluZWFnZSIsImwiOiJlbiJ9) and select **avg_salary** in the output list. MoonPRQL traces the same relational representation it uses to generate SQL. It needs neither table data nor a live schema.

[![Column lineage from employees.salary through the aggregation to avg_salary](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-lineage-en.png)](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-lineage-en.png)

| Output | Value source | Transformation |
|---|---|---|
| `department` | `employees.department` | Direct reference |
| `avg_salary` | `employees.salary` | Average (`aggregated`) |

**Which rows contribute?** The SDK's `lineage(src)` lists both columns separately in `predicate_sources`. Salary determines which rows pass the filter, and department determines which rows contribute to each average. Both outputs have `is_opaque: false` and `is_incomplete: false`.

[Detailed lineage](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) also reports file sources from `std.read_*` and execution dependencies of nested windows used by `rank` and `rank_dense`. The graph separates direct inputs and predicates from window context such as partition and sort keys.

### Explore more queries

- [E-commerce funnel](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/01_ecommerce_funnel.prql) calculates payment rates and net revenue by channel with conditional aggregates.
- [Customer activity](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/02_cohort_retention.prql) computes cumulative spending per user before filtering for purchases.
- [Revenue by department](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/03_revenue_join.prql) joins paid orders to employees, then uses a left join to keep departments with no paid orders.

## Quick start

The compiler is implemented entirely in MoonBit with no extra Mooncakes dependencies. You can embed it, run it in CI, or explore a query offline. This checkout is the **v0.4.0 release candidate**. Check [Mooncakes](https://mooncakes.io/docs/YKDshaxing/moonprql) and [GitHub Releases](https://github.com/YKDshaxing/moonprql/releases) for published versions.

### MoonBit

Use `moonc >= 1.0.0-rc3`. In a MoonBit module, add the published package.

```bash
moon add YKDshaxing/moonprql
```

Import both packages in the executable's `moon.pkg`.

```moonbit
import {
  "YKDshaxing/moonprql",
  "YKDshaxing/moonprql/sql",
}

pkgtype(kind: "executable")
```

Save this as `main.mbt` and run `moon run --target wasm-gc .` in that package. You can also target `js` or `native`.

```moonbit
fn main {
  let src = "from employees | select { department, salary } | take 10"
  let opts = @sql.CompileOptions::for_dialect(@sql.Dialect::Postgres)
  match @moonprql.compile_with_options(src, opts) {
    Ok(sql) => println(sql)
    Err(err) => println(err.render(src))
  }
}
```

To use this checkout directly, run `moon run --frozen --deny-warn --target wasm-gc .` inside [basic-compile](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) or [lineage-audit](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit). Their `moon.work` files point to the local library.

### Native CLI

Download a [CLI archive](https://github.com/YKDshaxing/moonprql/releases) for `windows-x86_64`, `linux-x86_64`, `linux-arm64` or `macos-arm64` and check it against `SHA256SUMS`. To build from source, run `python scripts/build_cli.py`. Add the extracted directory or `_build/cli-stage` to your `PATH`.

Run these commands from the repository root. The first two read from standard input.

```bash
echo 'from employees | take 10' | moonprql compile -t sql.postgres
echo 'from employees | take 10' | moonprql plan -t sql.postgres --json

moonprql compile -t sql.postgres --strict-duplicate-aliases examples/analytics-suite/01_ecommerce_funnel.prql
moonprql lineage --detailed --json examples/analytics-suite/03_revenue_join.prql
moonprql fmt --check examples/analytics-suite/01_ecommerce_funnel.prql
moonprql targets
```

Use `moonprql fmt --write query.prql` to replace a file atomically. The [CLI reference](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) covers `parse`, `resolve`, policy flags, eight `--max-*` limits, exit codes and NDJSON diagnostics (`--error-format json`).

**Check the input columns before replacing a field.** Suppose `t(id, price)` contains a price of 7. Without a schema, `from t | derive {price = 100}` can generate `SELECT *, 100 AS price`. An outer SQLite query that reads `price` by name can still return **7**. If you only need these two columns, write `from t | select {id, price = 100}`.

To retain other columns, supply a complete catalog via the v0.4.0 CLI’s `--schema-json` or use MoonBit’s `compile_with_schema`. On `compile` and `plan`, opt into `--strict-open-outputs` to reject potentially ambiguous open projections. It defaults to off and cannot infer hidden columns. The SDK and Studio expose neither setting, so list output columns explicitly there.

### Web Studio & JavaScript / TypeScript

Build the browser app and SDK together, then open the local server on port 8080. The bilingual Studio runs the compiler in a Web Worker, works offline with local assets and needs no backend. Try the 12 presets, compare dialects, inspect CTEs or export SQL, SVG and JSON.

```bash
python scripts/build_web_studio.py
python -m http.server -d examples/web-studio --bind 127.0.0.1 8080
```

For Node.js 20+, save this as `demo.mjs` at the repository root and run `node demo.mjs` after the build. The [SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) includes TypeScript declarations and has no runtime npm dependencies.

```js
import { compile, lineage } from "./js/index.mjs";

const src = `from employees
filter salary > 5000
group department (
  aggregate { avg_salary = average salary }
)
sort {-avg_salary}
take 10`;

console.log(compile(src, { target: "sql.postgres", signature_comment: false }));
console.log(lineage(src).columns);
```

## SQL dialects

| Target | Selector |
|---|---|
| Generic · ANSI | `sql.generic` · `sql.ansi` |
| SQLite · DuckDB | `sql.sqlite` · `sql.duckdb` |
| PostgreSQL · MySQL | `sql.postgres` · `sql.mysql` |
| Microsoft SQL Server · Oracle | `sql.mssql` · `sql.oracle` |
| ClickHouse · GlareDB | `sql.clickhouse` · `sql.glaredb` |
| BigQuery · Snowflake · Redshift | `sql.bigquery` · `sql.snowflake` · `sql.redshift` |

`sql.any` is a selector. In the CLI and Studio it preserves the query's `prql target:...` header and defaults to `sql.generic` if no concrete target is set.

The [dialect matrix](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) covers generation and diagnostics for all 13 targets. For example, DuckDB can use `QUALIFY` to filter window results, while SQLite needs a CTE. The live execution suite covers **SQLite, DuckDB and PostgreSQL**.

## How the compiler works

The parser builds a PL syntax tree. The formatter reads that tree directly and preserves comments. Semantic resolution expands functions and resolves names into a database-independent relational query (RQ). SQL planning and lineage analysis consume RQ independently.

```mermaid
flowchart TD
    A[PRQL] --> B[Lexer and parser]
    B --> C[PL AST]
    C --> D[Semantic resolution]
    C --> F[Formatter]
    D --> E[RQ IR]
    E --> G[CTE planning]
    G --> H[SQL generation]
    E --> I[Static lineage]
```

Explore the [MoonBit API](https://github.com/YKDshaxing/moonprql/blob/main/pkg.generated.mbti) one stage at a time. `inspect_sql_plan` shows the compiler's CTE boundaries, recursion and final SQL. Database optimizers choose physical execution plans separately.

| Task | MoonBit | JS / TS |
|---|---|---|
| Parse and resolve | `parse`, `resolve` | `parse`, `resolve` |
| Format idempotently | `format` | `format` |
| Generate SQL | `compile`, `compile_with_policy` | `compile`, `compileAllDialects` |
| Trace dependencies | `lineage`, `lineage_detailed` | `lineage(src, { detailed: true })` |
| Inspect CTEs | `inspect_sql_plan` | `inspectPlan` |

Use `resolve` once and pass the resulting query to `compile_query`, `lineage_query` or `inspect_query_plan` to reuse it across analyses. The SDK exposes `info()` for version and target discovery and reports compiler errors as `MoonprqlError`.

## Verification and benchmarks

**The v0.4.0 candidate** uses the [pinned rc3 toolchain](https://github.com/YKDshaxing/moonprql/blob/main/scripts/toolchain-lock.json). The results below cover earlier builds.

**Local v0.3.1 tests** on Windows with `moonc 1.0.0-rc1` passed on `wasm-gc` (290), `js` (295) and `native` (290). Web Studio and the JS SDK each passed five checks.

The v0.3.1 candidate has **698 Oracle cases** across separate runs, including 462 dual-compiler database comparisons. See the [evidence and scope notes](https://github.com/YKDshaxing/moonprql/blob/main/docs/verification-0.3.1.md).

The [v0.3.0 acceptance report](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) breaks down **696 checks** against the `prqlc 0.13.14` baseline. In a dual execution, the same engine runs SQL from both compilers. Independent assertions compare MoonPRQL results with expected values.

| v0.3.0 | Coverage |
|---|---|
| SQLite 3 | 328 core + 22 math extension dual executions |
| DuckDB 2.0.1 | 56 dual executions + 8 independent assertions |
| PostgreSQL 16.16 / 17.12 | 56 dual executions + 8 independent assertions |
| Dialect matrix | 85 compiler comparisons + 22 documented skips |
| Diagnostics and limits | 63 shared negative cases + 48 guardrail checks |

The v0.3.0 suite also covered 10,000 formatter fuzz cases. CLI tests covered 87 cases on Windows and 88 on POSIX. C file I/O fault injection covered 15 and 16 cases respectively.

### Performance

The [v0.3.0 benchmarks](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) report the range of per-query medians across six queries on Windows 11. CLI timings include process startup. SDK timings come from a warm Node.js process.

| Operation | Median range |
|---|---:|
| MoonPRQL CLI · PostgreSQL | 19.13–20.68 ms |
| `prqlc 0.13.14` CLI · PostgreSQL | 43.01–47.53 ms |
| JS SDK · PostgreSQL | 0.49–0.85 ms |
| JS SDK · all 13 targets | 1.01–2.72 ms |

### Reproduce the checks

Run the quick suite from the root of a Git checkout with Python, Node.js 20+ and a MoonBit toolchain configured for native builds.

```bash
python scripts/run_acceptance.py --profile quick
```

<details>
<summary>Full and release checks</summary>

Put `prqlc 0.13.14` on `PATH` or set `PRQLC_BIN`. In a Python virtual environment, install the [database verification dependencies](https://github.com/YKDshaxing/moonprql/blob/main/scripts/requirements-acceptance.txt) and run the full suite with SQLite and DuckDB.

```bash
python -m pip install -r scripts/requirements-acceptance.txt
python scripts/run_acceptance.py --profile full --engines duckdb
```

The release profile also requires a clean Git working tree, SQLite math functions and a running PostgreSQL instance. Set the connection string privately via `MOONPRQL_POSTGRES_DSN`.

```bash
python scripts/run_acceptance.py --profile release --engines duckdb,postgres
```

</details>

## Compatibility and limits

- **Language.** The implemented PRQL 0.13 milestones M1–M2C cover pipelines, modules, functions, windows, set operations and recursive loops. [Upstream differences](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) include `1quarter`, an interval extension that `prqlc 0.13.14` rejects.
- **Analysis.** Open wildcards can leave columns unknown. Raw SQL (`s"..."`) can obscure dependencies. Check completeness and opacity flags, but do not rely on them to detect all embedded SQL.
- **Execution.** Studio and the CLI generate SQL without executing it. Only use trusted raw SQL and bind values through your database driver. Default URI credential redaction applies to detailed lineage's `FileSourceInfo`. SQL, syntax trees, RQ and Studio share links can still contain sensitive data.
- **Configuration.** Use `SemanticPolicy` and `SqlPolicy` to control behavior such as duplicate aliases and SQLite extensions. `ParseLimits` and `CompileLimits` bound input, expansion and output. See the [security policy](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) for defaults.

## Documentation

| Topic | Resources |
|---|---|
| Compiler | [Architecture](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [Dialects](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [Lineage](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [Upstream](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) |
| Integration | [MoonBit](https://github.com/YKDshaxing/moonprql/blob/main/moonprql.mbt) · [CLI](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [Web Studio](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) · [JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) |
| Examples | [Compilation](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) · [Lineage audit](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) · [Analytics](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) |
| v0.3.0 | [Acceptance](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [Benchmarks](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) · [Release evidence](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) |
| Maintenance | [Security](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) · [Changelog](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md) · [Release audit](https://github.com/YKDshaxing/moonprql/blob/main/scripts/release_audit.py) |

## License and upstream attribution

MoonPRQL is licensed under [Apache-2.0](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE). This independent MoonBit implementation uses the public PRQL 0.13 specification and [PRQL/prql](https://github.com/PRQL/prql) (Apache-2.0, baseline `0.13.14`) as [behavioral references](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md). The compiler runs without Rust `prqlc`.

Distribution checks cover the [Mooncakes source package](https://github.com/YKDshaxing/moonprql/blob/main/scripts/release_audit.py) (93 files for v0.3.1), [native CLI archives](https://github.com/YKDshaxing/moonprql/blob/main/scripts/package_cli.py) (five files each), [Web Studio and the JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/scripts/build_web_studio.py). Each distribution must include the repository [LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) (11,358 bytes) and [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) (19,581 bytes), both with LF endings. These preserve the attributions and license terms for the MoonBit toolchain's `moonbitlang/core`, `libbacktrace`, `simdutf` and `mimalloc`.
