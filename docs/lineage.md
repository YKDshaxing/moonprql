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

- **`file_sources : Array[FileSourceInfo]`**: validated `std.read_csv`, `std.read_parquet`, and `std.read_json` relations (`columns_known = false`, `is_opaque = false`), redacting URI userinfo (`scheme://user:pass@host` -> `scheme://***@host`), percent-encoded query param names (`?%61ccess_token=...`), and AWS/GCS/Azure/Alibaba OSS/Tencent COS signed URL parameters by default (`redact_credentials = true`; pass `redact_credentials = false` to inspect raw paths).
- **`execution_dependencies : Array[ExecutionDependency]`**: live `std.rank` / `std.rank_dense` nested-window computes executing in preceding CTE stages, sharing `@rq.should_inline_from_table_decl` and `@rq.eval_const_int64` with the SQL Anchor planner so inlined `let` pipelines, materialized CTEs, `SetOp` (`append`/`remove`/`intersect`) arms, and `Loop` relations match SQL execution exactly while skipping validation-only inner `rank` operands and keeping dropped `rank`/`row_number` outputs excluded.

---

## Inspecting Columns Programmatically

`QueryLineage` provides convenience lookup helpers:

- `lin.column_at(index)` -> `OutputColumnLineage?`
- `lin.column_by_name(name)` -> `OutputColumnLineage?`
- `lin.columns_by_name(name)` -> `Array[OutputColumnLineage]`
- `lin.to_json()` / `det.to_json()` -> deterministic JSON string (byte-identical across `wasm-gc`, `js`, and `native`)

See [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) for a complete runnable example.

`v0.3.0` passes 207 `wasm-gc`, 212 `js`, and 207 `native` tests, 696 multi-engine Oracle checks (SQLite 3 + math, DuckDB 2.0.1, local PostgreSQL 17.12 with CI configured on `postgres:16-alpine`, 107 dialect matrix, 63 negatives, 48 guardrails), and audits the 88-file clean-source package with the 19,344-byte `NOTICE`. [Acceptance report](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [Compatibility and distribution verification](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)
