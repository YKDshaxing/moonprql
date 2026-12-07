# MoonPRQL Web Studio (Zero-Backend Browser Playground)

100% offline, zero-CDN interactive browser studio powered by the pure MoonBit compiler (`cmd/studio/` compiled to an ES Module running inside a browser Web Worker).

## Views

1. **Live Compiler** — Write PRQL 0.13 on the left and switch across all 7 SQL dialects (`generic`, `sqlite`, `postgres`, `mysql`, `duckdb`, `clickhouse`, `bigquery`) with caret diagnostics, UTF-16 span jump, copy full SQL, and side-by-side 7-dialect comparison.
2. **Pipeline X-Ray** — Inspect the 3 real compiler stages:
   - **PL AST** (collapsible tree + budgeted raw JSON)
   - **RQ Relational Graph** (SVG showing `TableRef.source -> TableDecl.id` references and `Loop` recursive back-edges)
   - **CTE Anchor Split Plan** (`WITH [RECURSIVE]`, `MATERIALIZED` badges, individual CTE fragments, and final query body)
3. **Column Lineage Graph** — Select any output column (anchored by `node_id`) to traverse upstream `edges` and highlight source table columns, self-join aliases (`emp` vs `mgr`), roles, transform tags, and query-level predicates.
4. **Adversarial & Benchmark Lab** — Load all 6 canonical presets (E-Commerce Funnel, Retention Window, Multi-Table & Self-Join Lineage, Recursive Loop, Identifier Injection Escaping, Exponential Macro Bomb Defense), tune `CompileLimits`, and run the in-Worker benchmark suite.

## Build & Preview Locally

```bash
python scripts/build_web_studio.py
python -m http.server -d examples/web-studio 8080
```

Then open `http://127.0.0.1:8080` in your browser.

## Automated Node ESM & SQLite Regression Suite

```bash
python scripts/test_web_studio.py
```
