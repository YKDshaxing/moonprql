# MoonPRQL Web Studio (Zero-Backend Browser Playground)

100% offline, zero-CDN interactive browser studio powered by the pure MoonBit compiler (`cmd/studio/` compiled to an ES Module running inside a browser Web Worker), featuring instant **中文 / EN** bilingual UI switching, zero-backend shareable URLs, keyboard shortcuts, and artifact export.

Live online deployment: https://ykdshaxing.github.io/moonprql/

**Replacing columns.** Studio has no schema input or strict open-output switch. If `t` already contains `price`, `from t | derive {price = 100}` can leave two columns named `price`. An outer SQLite query may read the old value. Choose the fields explicitly with `from t | select {id, price = 100}`, adding any other fields you need. The [CLI](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) also accepts a full catalog via `--schema-json` and offers `--strict-open-outputs` for additional checks.

## Views & Capabilities

1. **Live Compiler (`实时编译`)**: Write PRQL 0.13 on the left and switch across all 13 concrete SQL dialects (`generic`, `sqlite`, `postgres`, `mysql`, `duckdb`, `clickhouse`, `bigquery`, `ansi`, `mssql`, `snowflake`, `redshift`, `glaredb`, `oracle`) plus `sql.any` auto target selection (deferring to the query's `prql target:...` header or `sql.generic`), with caret diagnostics, UTF-16 span jump, copy full SQL, export `.sql`, and side-by-side 13-dialect comparison (covering the 13 concrete SQL dialects).
2. **Pipeline X-Ray (`编译透视`)**: Inspect the 3 real compiler stages:
   - **PL AST** (collapsible tree + budgeted raw JSON)
   - **RQ Relational Graph** (SVG showing `TableRef.source -> TableDecl.id` references and `Loop` recursive back-edges)
   - **CTE Anchor Split Plan** (`WITH [RECURSIVE]`, `MATERIALIZED` metadata, individual CTE fragments, and final query body)
3. **Column Lineage Graph (`列级血缘`)**: Select any output column (anchored by `node_id`) to traverse upstream `edges`, inspect source table columns, self-join aliases (`emp` vs `mgr`), roles, transform tags, and query-level predicates, and export the diagram as standalone `.svg` or complete `.json`.
4. **Benchmark Lab (`预设与压测`)**: Choose from 12 presets, including a retention window, a self-join and a recursive loop. Tune `CompileLimits` and run benchmarks in the Worker.
5. **Bilingual UI, Share Links & Shortcuts**:
   - Instant **中文 / EN** switching without restarting the compiler Worker (supports `?lang=zh` / `?lang=en` and `localStorage`).
   - Zero-backend **Share Link (`分享链接`)** encoding query, dialect, options, active view, and language into a URL `#s=...` fragment.
   - Keyboard shortcuts: `Ctrl/Cmd + Enter` to compile immediately, `Alt + Shift + F` to format PRQL source.

## Build & Preview Locally

```bash
python scripts/build_web_studio.py
python -m http.server -d examples/web-studio 8080
```

Then open `http://127.0.0.1:8080` in your browser (or `http://127.0.0.1:8080/?lang=zh` / `?lang=en`).

## Automated Node ESM & SQLite Regression Suite

```bash
python scripts/test_web_studio.py
```
