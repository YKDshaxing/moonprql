# Static Column Lineage Analysis

MoonPRQL includes a built-in static column lineage analyzer (`YKDshaxing/moonprql/lineage`) operating directly on the database-independent RQ IR (`@rq.Query`) — no live database connection or table catalog required.

---

## Public API

- `@moonprql.lineage(source)` -> `Result[QueryLineage, SemanticError]`
- `@moonprql.lineage_with_limits(source, limits)` -> `Result[QueryLineage, SemanticError]`
- `@moonprql.lineage_query(query)` -> `QueryLineage`
- `@moonprql.lineage_to_json(source)` -> `Result[String, SemanticError]`

CLI equivalent:

```bash
moonprql lineage --json examples/analytics-suite/03_revenue_join.prql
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

## Inspecting Columns Programmatically

`QueryLineage` provides convenience lookup helpers:

- `lin.column_at(index)` -> `OutputColumnLineage?`
- `lin.column_by_name(name)` -> `OutputColumnLineage?`
- `lin.columns_by_name(name)` -> `Array[OutputColumnLineage]`
- `lin.to_json()` -> deterministic JSON string (byte-identical across `wasm-gc`, `js`, and `native`)

See [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) for a complete runnable example.

The example produced identical JSON across all three targets. The local `v0.1.2` candidate passed 173 `wasm-gc`, 177 `js`, and 173 `native` tests. The 330 Oracle checks comprise 254 SQLite dual executions, 47 seven-target compile or diagnostic checks, 21 shared compile-time negatives, and 8 MoonPRQL guardrail checks. The verified source package contains the 19,344-byte repository `NOTICE`. [Compatibility and distribution verification](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)
