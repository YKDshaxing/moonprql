# SQL Dialects Reference

MoonPRQL's SQL code generator (`YKDshaxing/moonprql/sql`) implements **7 explicit SQL dialects**, selectable via `prql target:sql.<name>` in PRQL source, `-t sql.<name>` in the CLI, or `CompileOptions::for_dialect(...)` in MoonBit.

Unknown targets are explicitly rejected according to the entrypoint:

- PRQL header (`prql target:sql.unknown`): rejected by the semantic resolver (`semantic/resolver.mbt`) with `unknown_target`.
- SQL library API (`@sql.Dialect::from_target(...)`): rejected by the SQL backend (`sql/dialect.mbt`) with `unsupported_dialect`.
- CLI flag (`moonprql compile -t ...`): rejected by the argument parser (`cli/args.mbt`) with exit code `2` and error code `invalid_argument`.

---

## Dialect Capability Matrix

| Feature | `sql.generic` | `sql.sqlite` | `sql.postgres` | `sql.mysql` | `sql.duckdb` | `sql.clickhouse` | `sql.bigquery` |
|---|---|---|---|---|---|---|---|
| Identifier quotes | `"..."` (`""`) | `"..."` (`""`) | `"..."` (`""`) | `` `...` `` (```` `` ````) | `"..."` (`""`) | `` `...` `` (`\`-escaped) | `` `...` `` (`\`-escaped) |
| String literal `\` / ctrl escaping | `'...'` | `'...'` (`CHAR(0)` for NUL) | `E'...'` when `\`/ctrl present | `CONVERT(X'...' USING utf8mb4)` when `\`/ctrl present | `'...'` | `'...'` (`\`-escaped) | `'...'` (`\`-escaped) |
| Regex `~=` | `~` | **Rejected** (`unsupported_feature`) | `~` | `REGEXP_LIKE(a, b)` | `REGEXP_MATCHES(a, b)` | `match(a, b)` | `REGEXP_CONTAINS(a, b)` |
| `group` + `take 1` | Window `ROW_NUMBER` CTE | Window `ROW_NUMBER` CTE | `DISTINCT ON` (when eligible) | Window `ROW_NUMBER` CTE | `QUALIFY` | Window `ROW_NUMBER` CTE | `QUALIFY` |
| Post-window `filter` | CTE split | CTE split | CTE split | CTE split | `QUALIFY` | CTE split | `QUALIFY` |
| `$param` placeholders | `$name` | `$name` | 1-based `$1`..`$65535` only | **Rejected** (`unsupported_feature`) | `$name` | **Rejected** (`unsupported_feature`) | `@name` (letter/`_` prefix) |
| `f"..."` concatenation | `\|\|` | `\|\|` | `\|\|` | `CONCAT(...)` | `\|\|` | `\|\|` | `\|\|` |
| `std.stddev` | `STDDEV(x)` | **Rejected** (`unsupported_feature`) | `STDDEV(x)` | `STDDEV_SAMP(x)` | `STDDEV(x)` | `stddevSamp(x)` | `STDDEV(x)` |
| Math extensions (`floor`/`ceil`/`pow`/`sqrt`/`ln`/`log10`/`exp`) | Supported | **Rejected** (`unsupported_feature`) | Supported (`POWER`, etc.) | Supported | Supported | Supported | Supported |
| Interval literals (`3days`) | `INTERVAL` | **Rejected** (`unsupported_feature`) | `INTERVAL` | `INTERVAL` | `INTERVAL` | `INTERVAL` | `INTERVAL` |
| Outer join NULL semantics | Standard SQL | Standard SQL (`SQLite >= 3.39` for RIGHT/FULL) | Standard SQL | LEFT/RIGHT supported; **`join side:full` rejected (`unsupported_feature`)** | Standard SQL | Appends `SETTINGS join_use_nulls = 1` | Standard SQL |

---

## Type Cast Mapping (`as <type>`)

`map_cast_type` (`sql/dialect.mbt`) validates cast targets against an explicit whitelist and parameterized numeric/string grammar (`VARCHAR(N)`, `DECIMAL(P, S)`, etc.), rejecting arbitrary SQL payloads with `invalid_identifier`.

| PRQL Type | `generic` | `sqlite` | `postgres` | `mysql` | `duckdb` | `clickhouse` | `bigquery` |
|---|---|---|---|---|---|---|---|
| `int` / `int32` | `INT` | `INTEGER` | `INTEGER` | `SIGNED` | `INTEGER` | `Int32` | `INT64` |
| `int64` / `bigint` | `BIGINT` | `INTEGER` | `BIGINT` | `SIGNED` | `BIGINT` | `Int64` | `INT64` |
| `float` / `float32` | `FLOAT` | `REAL` | `REAL` | `FLOAT` | `FLOAT` | `Float32` | `FLOAT64` |
| `float64` / `double` | `DOUBLE PRECISION` | `REAL` | `DOUBLE PRECISION` | `DOUBLE` | `DOUBLE` | `Float64` | `FLOAT64` |
| `text` / `string` | `TEXT` | `TEXT` | `TEXT` | `CHAR` | `VARCHAR` | `String` | `STRING` |
| `bool` / `boolean` | `BOOLEAN` | `INTEGER` | `BOOLEAN` | `SIGNED` | `BOOLEAN` | `Bool` | `BOOL` |
| `numeric` / `decimal` | `NUMERIC`/`DECIMAL` | `NUMERIC` | `NUMERIC`/`DECIMAL` | `DECIMAL` | `DECIMAL` | `Decimal(38, 9)` | `NUMERIC` |
| `date` | `DATE` | `TEXT` | `DATE` | `DATE` | `DATE` | `Date` | `DATE` |
| `timestamp` | `TIMESTAMP` | `TEXT` | `TIMESTAMP` | `DATETIME` | `TIMESTAMP` | `DateTime` | `TIMESTAMP` |

---

## Dialect-Specific Safety Decisions

1. **Session-Mode-Independent String Escaping**:
   - **PostgreSQL**: strings containing `\`, `\n`, `\r`, or `\t` use explicit `E'...'` syntax so meaning does not change under `standard_conforming_strings = off`.
   - **MySQL**: strings containing `\`, `\n`, `\r`, or `\t` use `CONVERT(X'...' USING utf8mb4)` so meaning does not change under `NO_BACKSLASH_ESCAPES`.
   - **NUL byte (`\u{0000}`)**: rejected with `unsupported_expression` in every dialect except `sql.sqlite` (which splits into `'...' || CHAR(0) || '...'`); rejected unconditionally in SQL identifiers (`invalid_identifier`).
2. **Dialect-Specific Reserved Keywords**:
   - Every dialect quotes both the shared ANSI/SQLite keyword set and its own extra reserved keywords (e.g. `ilike` in Postgres/DuckDB, `rank`/`row_number` in MySQL, `format`/`settings` in ClickHouse, `struct`/`unnest` in BigQuery).
3. **ClickHouse Outer-Join NULL Safety**:
   - ClickHouse defaults unmatched outer-join columns to type defaults (`0` / `""`) unless `join_use_nulls = 1` is set. MoonPRQL automatically appends `SETTINGS join_use_nulls = 1` whenever a `sql.clickhouse` query contains a `LEFT`, `RIGHT`, or `FULL` outer join (and omits it for `INNER` joins).
4. **Explicit SQLite 3 & MySQL Boundaries**:
   - **SQLite (`sql.sqlite`)**: standard SQLite builds do not include `REGEXP`, `STDDEV`, SQL `INTERVAL` arithmetic, or optional `-DSQLITE_ENABLE_MATH_FUNCTIONS` (`FLOOR`/`CEIL`/`POW`/`SQRT`/`LN`/`LOG10`/`EXP`). Rather than emitting SQL that crashes at execution time, `sql.sqlite` rejects these explicitly at compile time with `unsupported_feature`. Core `std.math.abs` and `std.math.round` remain fully supported.
   - **MySQL (`sql.mysql`)**: MySQL does not support native `FULL OUTER JOIN`; `join side:full` is explicitly rejected at compile time with `unsupported_feature` (emulate via `join side:left` + `append`).
