# Static Column Lineage Analysis

MoonPRQL includes a built-in static column lineage analyzer (`YKDshaxing/moonprql/lineage`) operating directly on the database-independent RQ IR (`@rq.Query`) — no live database connection or table catalog required.

---

## Public API

- `@moonprql.lineage(source)` -> `Result[QueryLineage, SemanticError]`
- `@moonprql.lineage_with_limits(source, limits)` -> `Result[QueryLineage, SemanticError]`
- `@moonprql.lineage_with_options(source, options)` -> `Result[QueryLineage, SemanticError]`
- `@moonprql.lineage_query(query)` -> `QueryLineage`
- `@moonprql.lineage_to_json(source)` -> `Result[String, SemanticError]`
- `@moonprql.lineage_detailed(source)` -> `Result[DetailedLineage, SemanticError]`
- `@moonprql.lineage_detailed_with_options(source, options, redact_credentials~)` -> `Result[DetailedLineage, SemanticError]`
- `@moonprql.lineage_detailed_query(query, redact_credentials~)` -> `DetailedLineage`
- `@moonprql.lineage_detailed_to_json(source)` -> `Result[String, SemanticError]`
- `@moonprql.inspect_query_dependencies(query)` -> `Array[ExecutionDependency]`

CLI equivalent:

```bash
moonprql lineage --json examples/analytics-suite/03_revenue_join.prql
moonprql lineage --detailed --json examples/analytics-suite/03_revenue_join.prql
```

---

## Data Model (`lineage/types.mbt`)

### `QueryLineage`

| Field | Type | Description |
|---|---|---|
| `target` | `String?` | Optional target dialect declared in `prql target:...` |
| `source_tables` | `Array[SourceTable]` | All upstream input relations (`extern_table`, `inline_literal`, `s_string_relation`) |
| `columns` | `Array[OutputColumnLineage]` | Ordered list of query output columns and their provenance |
| `predicate_sources` | `Array[SourceRef]` | Upstream columns used by `filter` and `join` conditions, `sort` keys, `take` partition keys, sort keys and range bounds, `aggregate` group keys, and `remove` / `intersect` matching. A windowed output also records its own partition and order dependencies as `window_context` |
| `predicate_params` | `Array[String]` | `$param` placeholders used by the operations listed under `predicate_sources` |
| `has_opaque_predicate` | `Bool` | `true` if those dependencies include opaque SQL |
| `is_incomplete` | `Bool` | `true` if any output column or wildcard cannot be statically closed |
| `nodes` | `Array[LineageNode]` | Full deterministic provenance graph nodes |
| `edges` | `Array[LineageEdge]` | Full deterministic provenance graph edges |

### `DependencyRole`

- `direct`: column value flows directly into the output expression
- `window_context`: column influences output via window `PARTITION BY` or `ORDER BY`
- `relation_level`: output depends on relation cardinality/membership (e.g. `count this`, `row_number this`)
- `predicate`: column is referenced by a row-selecting or ordering step (`filter`, `join`, `sort`, `take`, `aggregate` group key, `remove` / `intersect` matching)

### `TransformTag`

Each output column and edge records which relational operations touched the value:

`derived`, `aggregated`, `windowed`, `joined`, `set_op`, `looped`, `s_string_opaque`.

---

### `DetailedLineage` (`lineage/detailed.mbt`)

Purely additive view preserving `QueryLineage` unchanged while surfacing two extra dimensions:

- **`file_sources : Array[FileSourceInfo]`**: validated `std.read_csv`, `std.read_parquet`, and `std.read_json` relations (`columns_known = false`, `is_opaque = false`), redacting URI userinfo (including scheme-relative `//user:pass@host`), query parameters (`&` and `;` delimiters), `#fragment` secrets (including SPA hash-route queries `#route?token=...`), multi-encoded parameter names (`-`/`_` normalized across AWS/GCS/Azure/Alibaba OSS/Tencent COS/API key tokens), and nested URI parameter values (failing closed to `***` beyond nesting depth 2) by default (`redact_credentials = true`; pass `redact_credentials = false` to inspect raw paths). Note: URI redaction applies only during `FileSourceInfo` construction—it does not globally scrub raw SQL, AST, RQ IR, or Web Studio share links.
- **`execution_dependencies : Array[ExecutionDependency]`**: live `std.rank` / `std.rank_dense` nested-window computes executing in preceding CTE stages, sharing `@rq.should_inline_from_table_decl` and `@rq.eval_const_int64` with the SQL Anchor planner so inlined `let` pipelines, materialized CTEs, `SetOp` (`append`/`remove`/`intersect`) arms, and `Loop` relations match SQL execution exactly while skipping validation-only inner `rank` operands and keeping dropped `rank`/`row_number` outputs excluded.

### Direct-RQ Safety Budgets

Direct-RQ entry points (`lineage_query`, `lineage_detailed_query`, `inspect_query_dependencies`, `@rq.inspect_file_sources`, `@rq.inspect_rank_execution_deps`) enforce hard `512`-depth and `500,000`-step safety budgets without throwing stack overflows on hostile hand-constructed `@rq.Query` graphs:

- `lineage_query` and `lineage_detailed_query` degrade cleanly with `is_incomplete = true` (and empty `file_sources` / `execution_dependencies` so partial dependencies are never mistaken for complete results).
- Array-returning helpers (`inspect_query_dependencies`, `@rq.inspect_file_sources`, `@rq.inspect_rank_execution_deps`) return an empty array `[]` when the budget is exceeded; an empty array therefore does **not** prove the absence of dependencies and must not be used for security allowlisting.

### Example JSON Output

```json
// moonprql lineage --json (abbreviated)
{
  "kind": "query_lineage",
  "target": "sql.postgres",
  "source_tables": [{ "kind": "extern_table", "path": ["orders"] }],
  "columns": [{ "name": "total", "sources": [{ "table": ["orders"], "column": "amount" }], "transforms": ["aggregated"] }],
  "is_incomplete": false
}
```

```json
// moonprql lineage --detailed --json (abbreviated)
{
  "kind": "detailed_lineage",
  "lineage": { "kind": "query_lineage", "is_incomplete": false },
  "file_sources": [{ "reader": "std.read_csv", "path": "https://***@lake.example.com/data.csv?token=***", "credentials_redacted": true, "columns_known": false, "is_opaque": false }],
  "execution_dependencies": [{ "kind": "rank_window_operand", "operator": "std.rank", "dependency_cids": [2], "has_opaque_sstring": false }],
  "has_opaque_execution_dependency": false
}
```

---

## Inspecting Columns Programmatically

`QueryLineage` provides convenience lookup helpers:

- `lin.column_at(index)` -> `OutputColumnLineage?`
- `lin.column_by_name(name)` -> `OutputColumnLineage?`
- `lin.columns_by_name(name)` -> `Array[OutputColumnLineage]`
- `lin.to_json()` / `det.to_json()` -> deterministic JSON string (byte-identical across `wasm-gc`, `js`, and `native`)

See [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) for a complete runnable example, [`docs/contest-acceptance.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) for verification reports (covering SQLite 3 + math, DuckDB 2.0.1, local PostgreSQL 17.12, and CI `postgres:16-alpine`), and [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) for compatibility notes.
