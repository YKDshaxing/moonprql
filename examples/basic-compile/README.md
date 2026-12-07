# Basic Compile Example (`examples/basic-compile`)

Minimal three-target (`wasm-gc`, `js`, `native`) MoonBit library consumer showing how to:

- Canonically format PRQL source with `@moonprql.format`
- Compile a join + derive + group + aggregate + sort + take pipeline across multiple SQL dialects (`sql.sqlite`, `sql.postgres`, `sql.duckdb`) via `@moonprql.compile_with_options`
- Inspect the Anchor-split CTE plan summary via `@moonprql.inspect_sql_plan`

## Run Locally (All 3 Targets)

```bash
cd examples/basic-compile
moon run --frozen --deny-warn --target wasm-gc .
moon run --frozen --deny-warn --target js .
moon run --frozen --deny-warn --target native .
```

All three targets produce identical UTF-8 output.
