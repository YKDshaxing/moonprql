# `@ykdshaxing/moonprql` (Zero-Dependency JS/TS SDK)

Standalone ES Module JavaScript & TypeScript SDK for [MoonPRQL](https://github.com/YKDshaxing/moonprql), built directly from the pure MoonBit PRQL 0.13 compiler (`cmd/studio`).

- **Zero runtime npm dependencies**, **zero DOM assumptions** (works in Node.js 20+ and browser ESM/Workers).
- Exposes `info`, `compile`, `compileAllDialects`, `parse`, `resolve`, `format`, `lineage` (`{ detailed: true }` / `{ detailed_lineage: true }` / `{ detailedLineage: true }` supported with exact TypeScript overload narrowing), `inspectPlan`, and `MoonprqlError`.
- Full support for all 13 SQL dialects (`target` accepts `SqlDialect`, custom strings validated at runtime, or `null` to defer to the PRQL header), six policy options (`semantic_policy` / `sql_policy`), and all 8 `CompileLimits` guardrails.

## Replacing columns

The SDK does not accept schema catalogs or the CLI's `--strict-open-outputs` flag. Unknown options raise `invalid_options`. If `t` already has a `price` column, `from t | derive {price = 100}` can expose both values. An outer SQLite query can read the old value by name. Use `from t | select {id, price = 100}` when those are the desired columns. To preserve additional fields, list them or use the [CLI with a complete schema](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md).

## Usage (Node.js 20+ / Browser ESM)

```js
import {
  compile,
  compileAllDialects,
  format,
  inspectPlan,
  lineage,
  MoonprqlError,
} from "./index.mjs";

const sql = compile(
  'from orders | filter status != "cancelled" | select { id, amount }',
  {
    target: "sql.postgres",
    compact: false,
    signature_comment: false,
    semantic_policy: { strict_duplicate_aliases: true },
    sql_policy: { sqlite_profile: "math", intersect_mode: "upstream" },
  }
);

const plan = inspectPlan("from orders | take 10 | filter amount > 0", {
  target: "sql.sqlite",
});

const detailed = lineage(
  'from (read_csv "https://user:secret@example.com/a.csv?token=abc") | select { id }',
  { detailed: true }
);
// detailed.file_sources[0].path === "https://***@example.com/a.csv?token=***"
```

## Build & Test

```bash
python scripts/build_web_studio.py
node --test js/test/sdk.test.mjs
```

## License & Notices

Licensed under the Apache License, Version 2.0 (see [`LICENSE`](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)). Third-party attribution notices for compiled `moonbitlang/core` code are distributed in [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE).
