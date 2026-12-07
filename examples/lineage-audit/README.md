# Column Lineage Audit Example (`examples/lineage-audit`)

Three-target (`wasm-gc`, `js`, `native`) MoonBit library consumer demonstrating static output-column lineage extraction via `@moonprql.lineage` and deterministic JSON serialization via `QueryLineage::to_json`.

Inspects a multi-table pipeline spanning CTEs, joins, derived expressions, parameterized filters (`$min_qty`), grouping, aggregation, and window accumulation — reporting every output column's upstream source columns, dependency roles (`direct`, `window_context`, `relation_level`, `predicate`), and transform tags (`derived`, `aggregated`, `windowed`, `joined`).

## Run Locally (All 3 Targets)

```bash
cd examples/lineage-audit
moon run --frozen --deny-warn --target wasm-gc .
moon run --frozen --deny-warn --target js .
moon run --frozen --deny-warn --target native .
```
