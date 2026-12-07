# Multi-Dialect Analytics Suite (`examples/analytics-suite`)

Five canonical PRQL 0.13 analytics queries designed against the sample dataset in [`testdata/sqlite_datasets/schema.sql`](../../testdata/sqlite_datasets/schema.sql):

| File | Scenario | Key PRQL Features |
|---|---|---|
| `01_ecommerce_funnel.prql` | Channel conversion funnel & net revenue | `derive`, `case`, `??`, `group`/`aggregate`, `as float`, `sort` |
| `02_cohort_retention.prql` | User event cumulative spend trajectory | Partitioned `window expanding:true`, `row_number`, post-window `filter` CTE split |
| `03_revenue_join.prql` | Department revenue attribution | `let` CTE, `join side:inner` & `join side:left`, `group`, `??` defaults |
| `04_hierarchy_loop.prql` | Organization tree traversal | Recursive `loop` CTE (`WITH RECURSIVE`) with self-join |
| `05_set_reconciliation.prql` | Active employees missing paid orders | `remove` set difference + enrichment `join` |

## Usage with the MoonPRQL CLI

```bash
# Check canonical formatting across all queries
moonprql fmt --check examples/analytics-suite/*.prql

# Compile a query to PostgreSQL, DuckDB, or SQLite
moonprql compile -t sql.postgres examples/analytics-suite/01_ecommerce_funnel.prql
moonprql compile -t sql.duckdb examples/analytics-suite/02_cohort_retention.prql
moonprql compile -t sql.sqlite examples/analytics-suite/04_hierarchy_loop.prql

# Inspect column lineage as deterministic JSON
moonprql lineage --json examples/analytics-suite/03_revenue_join.prql
```
