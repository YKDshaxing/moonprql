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
| `predicate_sources` | `Array[SourceRef]` | Upstream columns referenced in `filter` / `join` predicates |
| `predicate_params` | `Array[String]` | `$param` placeholders referenced in predicates |
| `has_opaque_predicate` | `Bool` | `true` if any predicate contains an opaque `s"..."` SQL fragment |
| `is_incomplete` | `Bool` | `true` if any output column or wildcard cannot be statically closed |
| `nodes` | `Array[LineageNode]` | Full deterministic provenance graph nodes |
| `edges` | `Array[LineageEdge]` | Full deterministic provenance graph edges |

### `DependencyRole`

- `direct`: column value flows directly into the output expression
- `window_context`: column influences output via window `PARTITION BY` or `ORDER BY`
- `relation_level`: output depends on relation cardinality/membership (e.g. `count this`, `row_number this`)
- `predicate`: column is referenced inside a `filter` or `join` condition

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
