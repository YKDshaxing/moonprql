# SQL Dialects Reference

MoonPRQL (`v0.1.1` / `v0.1.2` stage) implements **7 SQL targets** for its supported PRQL 0.13 subset, selectable via `prql target:sql.<name>` in PRQL source, `-t sql.<name>` in the CLI, or `CompileOptions::for_dialect(...)` in MoonBit. The table below records SQL lowering and compile-time boundaries for this release; engine execution evidence is listed separately in [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md).

Unknown or not-yet-implemented targets are explicitly rejected according to the entrypoint:

- PRQL header (`prql target:sql.unknown`): rejected by the semantic resolver (`semantic/resolver.mbt`) with `unknown_target`.
- SQL library API (`@sql.Dialect::from_target(...)`): rejected by the SQL backend (`sql/dialect.mbt`) with `unsupported_dialect`.
- CLI flag (`moonprql compile -t ...`): rejected by the argument parser (`cli/args.mbt`) with exit code `2` and error code `invalid_argument`.

The remaining enumerated targets in `prqlc 0.13.14` are `sql.ansi`, `sql.mssql`, `sql.snowflake`, `sql.redshift`, `sql.glaredb`, and `sql.oracle` (plus the `sql.any` target-selection setting). All six targets and `sql.any` are in MoonPRQL's final PRQL 0.13 compatibility scope (see `docs/upstream.md`).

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
| Multi-piece `f"..."` interpolation without format specifiers | `CONCAT(...)` | `\|\|` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` |
| `std.stddev` | `STDDEV(x)` | **Rejected** (`unsupported_feature`) | `STDDEV(x)` | `STDDEV_SAMP(x)` | `STDDEV(x)` | `stddevSamp(x)` | `STDDEV(x)` |
| Math extensions (`floor`/`ceil`/`pow`/`sqrt`/`ln`/`log10`/`exp`) | Lowered (`FLOOR`, `CEIL`, `POW`/`POWER`, `SQRT`, `LN`, `LOG10`, `EXP`) | **Rejected** (`unsupported_feature`) | Lowered (`POWER`, etc.) | Lowered | Lowered | Lowered | Lowered |
| Interval literals (`3days`, integer units) | `INTERVAL` | **Rejected** (`unsupported_feature`) | `INTERVAL` | `INTERVAL` (date `+`/`-` only) | `INTERVAL` | `INTERVAL` | `INTERVAL` |
| Outer join NULL semantics | Standard SQL | Standard SQL (`SQLite >= 3.39` for RIGHT/FULL) | Standard SQL | LEFT/RIGHT supported; **`join side:full` rejected (`unsupported_feature`)** | Standard SQL | Appends `SETTINGS join_use_nulls = 1` (subject to join-condition restrictions) | Standard SQL |

> **Applicability Notes (`v0.1.1` / `v0.1.2` stage)**:
> - The window, `group` + `take 1`, and CTE rows apply to eligible query shapes. A live open wildcard (`*`) can prevent a CTE split in this release. PostgreSQL `DISTINCT ON` and DuckDB/BigQuery `QUALIFY` apply only where the planner can preserve semantics.
> - `f"..."` and `s"..."` format specifiers (`:fmt`) are rejected during SQL lowering in this release.
> - DuckDB `CONCAT` skips `NULL` arguments. For inputs `NULL` and `"x"`, `f"a{v}z"` returns `az` and `axz`, respectively. SQLite uses `||`, which returns `NULL` when an operand is `NULL`.
> - On `sql.clickhouse`, queries requiring `SETTINGS join_use_nulls = 1` for an outer join currently reject cross-table non-equality `JOIN ON` conditions in the same query (`unsupported_feature`).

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

## `v0.1.1` / `v0.1.2` Dialect Boundaries

1. **Session-Mode-Independent String Escaping**:
   - **PostgreSQL**: strings containing `\`, `\n`, `\r`, or `\t` use explicit `E'...'` syntax so meaning does not change under `standard_conforming_strings = off`.
   - **MySQL**: strings containing `\`, `\n`, `\r`, or `\t` use `CONVERT(X'...' USING utf8mb4)` so meaning does not change under `NO_BACKSLASH_ESCAPES`.
   - **NUL byte (`\u{0000}`)**: rejected with `unsupported_expression` in every dialect except `sql.sqlite` (which splits into `'...' || CHAR(0) || '...'`); rejected unconditionally in SQL identifiers (`invalid_identifier`).
2. **Dialect-Specific Reserved Keywords**:
   - Every dialect quotes identifiers listed in MoonPRQL's shared ANSI/SQLite keyword table and its dialect-specific extra keyword table in `sql/dialect.mbt` (e.g., `ilike` in Postgres/DuckDB, `rank`/`row_number` in MySQL, `format`/`settings` in ClickHouse, `struct`/`unnest` in BigQuery).
3. **ClickHouse Outer-Join NULL Safety**:
   - ClickHouse defaults unmatched outer-join columns to type defaults (`0` / `""`) unless `join_use_nulls = 1` is set. MoonPRQL appends `SETTINGS join_use_nulls = 1` whenever a `sql.clickhouse` query contains a supported `LEFT`, `RIGHT`, or `FULL` outer join (and omits it for `INNER` joins). In this release, combining an outer join requiring `join_use_nulls = 1` with a cross-table non-equality `JOIN ON` condition in the same query is rejected with `unsupported_feature`.
4. **Current SQLite 3 & MySQL Conservative Boundaries**:
   - **SQLite (`sql.sqlite`)**: standard SQLite builds do not include `REGEXP`, `STDDEV`, SQL `INTERVAL` arithmetic, or optional `-DSQLITE_ENABLE_MATH_FUNCTIONS` (`FLOOR`/`CEIL`/`POW`/`SQRT`/`LN`/`LOG10`/`EXP`). In this stage, `sql.sqlite` conservatively rejects these at compile time with `unsupported_feature` (core `std.math.abs` and `std.math.round` are supported); future releases will introduce capability profiles and an opt-in strict policy alongside PRQL 0.13 standard defaults.
   - **MySQL (`sql.mysql`)**: MySQL does not support native `FULL OUTER JOIN`; `join side:full` is currently rejected at compile time with `unsupported_feature`. A manual emulation must combine the left-join rows with only unmatched right rows, preserving multiplicities.
