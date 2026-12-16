# MoonPRQL Compiler Architecture

MoonPRQL follows the three-stage relational compiler architecture pioneered by PRQL (`PRQL Source -> PL AST -> RQ IR -> SQL`), implemented in pure zero-dependency MoonBit (`moonc >= 1.0.0-rc1`) across `wasm-gc`, `js`, and `native` targets.

---

## Compilation Pipeline

```text
PRQL Source (UTF-8)
  │
  ▼
1. syntax/       Lexer + Parser -> PL AST (UTF-8 byte Spans) + Idempotent Formatter
  │
  ▼
2. semantic/     Scope + let/Function Expansion + Relational Frame Resolver + std.*
  │
  ▼
3. rq/           Database-Independent Relational Query IR (Query, Tables, Columns)
  ├──► lineage/  Static Output Column Lineage & Dependency Graph (QueryLineage)
  │
  ▼
4. sql/          Anchor-Split CTE Planner + 13-Dialect Safe SQL Code Generator
  │
  ├──► moonprql.mbt  Root Facade Package (YKDshaxing/moonprql)
  ├──► cli/          Pure 3-Target CLI Dispatcher + cmd/moonprql Native Executable
  └──► cmd/studio/   JS ESM Engine for Offline Web Studio (examples/web-studio)
```

---

## Package Layout

| Package | Targets | Responsibility |
|---|---|---|
| `syntax` | `wasm-gc`, `js`, `native` | Lexer, Pratt/pipeline parser for PRQL 0.13 syntax, UTF-8 byte `Span` & `position_at`, dual-layer expression depth guards, caret diagnostics, PL JSON serializer, and comment-preserving canonical formatter (`format`). |
| `rq` | `wasm-gc`, `js`, `native` | Database-independent Relational Query IR (`Query`, `TableDecl`, `TableRef`, `Relation`, `Transform`, `Compute`, `ColumnMeta`, `ColumnOrigin`), shared pure static analysis (`analysis.mbt`: 4-radix integer eval, `From(TableDecl)` inlining, validated `std.read_*` parsing, URI credential redaction, live `rank` nested-window dependency analysis), deterministic JSON serializer, and `CompileLimits`. |
| `semantic` | `wasm-gc`, `js`, `native` | Modular resolver (`resolver.mbt` + `resolver_{env,types,callable,pipeline,window,setop,expr,builtin}.mbt`, `from_text.mbt`, `frame.mbt`): lexical scope, module `import`, `type` declarations, `let` scalar/CTE/function expansion with chained partial application & HOF type checks, CSV/JSON `from_text`, `std.read_*`, `std.math.*`, `SemanticPolicy`, relational `Frame` tracking, and PL -> RQ lowering. |
| `sql` | `wasm-gc`, `js`, `native` | Modular Anchor-split CTE planner (`anchor.mbt` + `anchor_{analysis,sources,rank,pipeline,materialize,projection,setop,multiset,loop}.mbt`), modular expression lowerer (`expr.mbt` + `expr_{analysis,literal,operator,cast,builtin,math,text,window,pagination}.mbt`), 13-dialect (+ `sql.any`) quoting/escaping/type-cast & `SqlPolicy` rules (`dialect.mbt`), SQL rendering (`codegen.mbt`), and CTE plan inspection (`plan_inspect.mbt`). |
| `lineage` | `wasm-gc`, `js`, `native` | Static dataflow analysis over `rq.Query`, producing `QueryLineage` (`analyzer.mbt`) plus additive `DetailedLineage`, `FileSourceInfo` (default URI credential redaction), and live `ExecutionDependency` (`detailed.mbt`). |
| `cli` | `wasm-gc`, `js`, `native` | Pure functional CLI argument parser (`args.mbt`, exposing `parse_extended_args` & legacy `parse_args`), command dispatcher (`dispatch.mbt`), NDJSON diagnostic formatting, and abstract `CliIo` boundary. |
| `.` (`moonprql.mbt`) | `wasm-gc`, `js`, `native` | Unified root public API re-exporting key types and top-level helpers (`compile*`, `format*`, `parse*`, `resolve*`, `lineage*`, `lineage_detailed*`, `inspect_query_dependencies`, `inspect_sql_plan*`). |
| `cmd/moonprql` | `native` | Thin native entrypoint binding `cli.run` to cross-platform C-IO (`io_bridge.c`) with strict UTF-8 validation, 1 MiB verify cap, and atomic file replacement for `fmt --write`. |
| `cmd/studio` | `js` | JS ESM bridge (`studio.mbt`, `options.mbt`, `presets.mbt`) powering the offline zero-CDN browser studio in `examples/web-studio` and the standalone zero-dependency JS/TS SDK in `js/`. |

---

## Anchor-Split CTE Planner (`sql/anchor*.mbt`)

Relational pipelines in PRQL allow flexible ordering of transforms (`derive` -> `filter` -> `window` -> `filter` -> `group` -> `take` -> `join` -> `sort`), whereas SQL enforces a rigid single-`SELECT` evaluation order (`FROM/JOIN -> WHERE -> GROUP BY -> HAVING -> WINDOW -> QUALIFY -> SELECT -> ORDER BY -> LIMIT/OFFSET`).

MoonPRQL's Anchor planner splits supported pipelines into deterministic CTE stages (`table_0`, `table_1`, ...) whenever a subsequent transform cannot safely share the same `SELECT` block:

- `filter` referencing newly derived columns or window results (except dialects supporting `QUALIFY` such as DuckDB, BigQuery, and Snowflake where direct `QUALIFY` applies)
- `derive` referencing window outputs or post-aggregation expressions
- Multi-stage `group` / `aggregate` pipelines or `take` followed by `filter` / `take` / `group`
- Subpipelines feeding `join`, `append`, `remove`, `intersect`, or recursive `loop` (`WITH RECURSIVE`)

### Open-Wildcard (`*`) Cross-CTE Internal Namespace Contract

When a single-wildcard open-`*` pipeline requires a CTE split that materializes helper rank, window, or derived columns alongside `*` (for example partitioned `take` on SQLite/Generic/MySQL/ClickHouse or post-window `filter`), MoonPRQL reserves the dedicated internal prefix **`_mp_expr_*`** (`_mp_expr_0`, `_mp_expr_1`, ...) exclusively for those open-`*` CTE columns:

- Every computed or helper column projected alongside `*` inside an open-`*` CTE uses `_mp_expr_N` so unreferenced base-table columns (including `_expr_0` / `_expr_1` columns produced by upstream PRQL queries) can never silently shadow outer `WHERE`, `ORDER BY`, or `derive` expressions; logical aliases retained in the final open output are restored in the outer `SELECT` (e.g. `_mp_expr_0 AS r`).
- Closed projections (`select { ... }`), PostgreSQL `DISTINCT ON` (`take 1`), and direct DuckDB/BigQuery `QUALIFY` paths (requiring no extra CTE) emit **zero** `_mp_expr_*` columns; closed CTEs and non-CTE anonymous aliases continue to use `_expr_*`. When an open-`*` DuckDB/BigQuery query references an excluded window column only in outer `ORDER BY` (for example `sort r | select !{r}`) and therefore still splits a CTE, that CTE isolates the window column under `_mp_expr_*`.
- Open-`*` branches whose CTE carries extra hidden `_mp_expr_*` columns are explicitly rejected with `unsupported_feature` before entering open-`*` set operations (`append`, `remove`, `intersect`) or open-`*` `loop` bases, preventing SQL compound column-count mismatches.

You can inspect the exact CTE breakdown programmatically via `@moonprql.inspect_sql_plan(source, options~)`.

---

## Defensive Resource Guardrails

Untrusted PRQL queries are bounded at every stage by explicit, deterministic limits:

### `ParseLimits::default()` (`syntax/span.mbt`)

| Field | Default | Error Code |
|---|---:|---|
| `max_source_bytes` | `1_048_576` (1 MiB) | `source_too_large` (CLI I/O: `input_too_large`) |
| `max_tokens` | `100_000` | `too_many_tokens` |
| `max_ast_nodes` | `100_000` | `too_many_ast_nodes` |
| `max_parse_depth` | `128` | `parse_depth_exceeded` |

### `CompileLimits::default()` (`rq/limits.mbt`)

| Field | Default | Error Code |
|---|---:|---|
| `parse` | `ParseLimits::default()` | (syntax codes above) |
| `max_call_depth` | `32` | `call_depth_exceeded` / `recursion_detected` |
| `max_expansion_steps` | `4_096` | `expansion_steps_exceeded` |
| `max_cte_count` | `128` | `cte_limit_exceeded` |
| `max_output_bytes` | `4_194_304` (4 MiB) | `output_too_large` |

All limits can be tightened or raised per call via `parse_with_limits`, `resolve_with_limits`, `lineage_with_limits`, `CompileOptions::limits`, CLI `--max-*` flags, Web Studio `v2`, and the `js/` SDK. See [`SECURITY.md`](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) for trust boundaries and fail-closed resource guarantees.
