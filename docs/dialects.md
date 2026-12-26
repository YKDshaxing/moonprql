# SQL Dialects Reference

MoonPRQL implements all **13 concrete `prqlc 0.13.14` SQL targets** (`sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`, `sql.ansi`, `sql.mssql`, `sql.snowflake`, `sql.redshift`, `sql.glaredb`, `sql.oracle`) plus the **`sql.any`** target-selection wildcard (`prql target:sql.any`, CLI `-t sql.any`, or `@sql.parse_target_option("sql.any")`), selectable via `prql target:sql.<name>` in PRQL source, `-t sql.<name>` in the CLI, or `CompileOptions::for_dialect(...)` in MoonBit.

The tables below record SQL lowering rules and compile-time boundaries; live engine execution evidence (SQLite 3 + math, DuckDB 2.0.1, local PostgreSQL 17.12; CI configured with `postgres:16-alpine`) is tracked separately in [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) and [`docs/contest-acceptance.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md).

## Target Selection & `sql.any` Precedence

- **`sql.any` is a target-selection setting, not a 14th concrete dialect**:
  - In PRQL source (`prql target:sql.any`), it defers to any explicit CLI/API override, and falls back to `sql.generic` when no override is supplied.
  - On the CLI (`-t sql.any` / `--target=sql.any` / `-t=any`) or Studio (`target: "" | "sql.any" | "any"`), it represents "no override" so the query header's concrete `prql target:...` is preserved (or falls back to `sql.generic` if the header is omitted or `sql.any`).
  - `@sql.Dialect::from_target("sql.any")` rejects `sql.any` with `unsupported_dialect` (use `@sql.parse_target_option` for optional target flags); `moonprql targets` enumerates the 13 concrete dialects.
- **Unknown targets** are explicitly rejected per entrypoint:
  - PRQL header (`prql target:sql.unknown`): semantic resolver (`semantic/resolver.mbt`) -> `unknown_target`.
  - SQL library API (`@sql.Dialect::from_target` / `@sql.parse_target_option`): SQL backend (`sql/dialect.mbt`) -> `unsupported_dialect`.
  - CLI flag (`moonprql compile -t ...`): argument parser (`cli/args.mbt`) -> exit code `2` and `invalid_argument`.

---

## Dialects Capability Matrix (General, Open-Source & Analytical Targets)

| Feature | `sql.generic` | `sql.sqlite` | `sql.postgres` | `sql.mysql` | `sql.duckdb` | `sql.clickhouse` | `sql.bigquery` |
|---|---|---|---|---|---|---|---|
| Identifier quotes | `"..."` (`""`) | `"..."` (`""`) | `"..."` (`""`) | `` `...` `` (```` `` ````) | `"..."` (`""`) | `` `...` `` (`\`-escaped) | `` `...` `` (`\`-escaped) |
| String literal `\` / ctrl escaping | `'...'` | `'...'` (`CHAR(0)` for NUL) | `E'...'` when `\`/ctrl present | `CONVERT(X'...' USING utf8mb4)` when `\`/ctrl present | `'...'` | `'...'` (`\`-escaped) | `'...'` (`\`-escaped) |
| Pagination (`take`) | `LIMIT` / `OFFSET` | `LIMIT` / `LIMIT -1 OFFSET` | `LIMIT` / `OFFSET` | `LIMIT` / `LIMIT 18446744073709551615 OFFSET` | `LIMIT` / `OFFSET` | `LIMIT` / `LIMIT 18446744073709551615 OFFSET` | `LIMIT` / `LIMIT..OFFSET` (open `OFFSET` rejected) |
| Regex `~=` | `~` | Policy-controlled (`MathAndRegexp`: `REGEXP`; default `MathExtensions` & `Minimal`: **Rejected**) | `~` | `REGEXP_LIKE(a, b)` | `REGEXP_MATCHES(a, b)` | `match(a, b)` | `REGEXP_CONTAINS(a, b)` |
| `group` + `take` / post-window `filter` | Window CTE | Window CTE | `DISTINCT ON` (`take 1`) / CTE | Window CTE | `QUALIFY` | Window CTE | `QUALIFY` |
| `$param` placeholders | `$name` | `$name` | 1-based `$1`..`$65535` | **Rejected** (`unsupported_feature`) | `$name` | **Rejected** (`unsupported_feature`) | `@name` (letter/`_` prefix) |
| Multi-piece `f"..."` / `std.concat` | `CONCAT(...)` | `\|\|` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` |
| `std.any` / `std.every` | `BOOL_OR` / `BOOL_AND` | `MAX(x <> 0)` / `MIN(x <> 0)` | `BOOL_OR` / `BOOL_AND` | `MAX(x <> 0)` / `MIN(x <> 0)` | `BOOL_OR` / `BOOL_AND` | `MAX(x <> 0)` / `MIN(x <> 0)` | `LOGICAL_OR` / `LOGICAL_AND` |
| `std.stddev` | `STDDEV(x)` | **Rejected** (`unsupported_feature`) | `STDDEV(x)` | `STDDEV_SAMP(x)` | `STDDEV(x)` | `stddevSamp(x)` | `STDDEV(x)` |
| Interval literals | `INTERVAL N UNIT` | **Rejected** (`unsupported_feature`) | `INTERVAL 'N UNIT'` | `DATE_ADD`/`DATE_SUB` only | `INTERVAL N UNIT` | `INTERVAL N UNIT` | `INTERVAL N UNIT` |
| `remove` / `intersect` | `EXCEPT ALL` / `INTERSECT ALL` | `remove`: closed `_lid` CTE; `intersect`: `Upstream` `INNER JOIN` (default) or `BagAll` CTE (open rejected) | `EXCEPT ALL` / `INTERSECT ALL` | `EXCEPT ALL` / `INTERSECT ALL` | `remove`: `EXCEPT ALL`; `intersect`: `Upstream` `INNER JOIN` (default, open rejected) or `BagAll` `INTERSECT ALL` | Closed window CTE (open rejected) | Closed `GROUP BY` + `UNNEST` CTE (open rejected) |
| File table functions (`std.read_*`) | `read_csv`, `read_parquet`, `read_json` (no DuckDB opts) | **Rejected** (`unsupported_feature`) | **Rejected** (`unsupported_feature`) | **Rejected** (`unsupported_feature`) | `read_csv_auto`, `read_parquet` (+ DuckDB opts), `read_json_auto` | `file(p, 'CSV'\|'Parquet'\|'JSONEachRow')` | **Rejected** (`unsupported_feature`) |
| Recursive `loop` | `WITH RECURSIVE` | `WITH RECURSIVE` | `WITH RECURSIVE` | `WITH RECURSIVE` | `WITH RECURSIVE` | `WITH RECURSIVE` | `WITH RECURSIVE` |

---

## Dialects Capability Matrix (ANSI, Enterprise & Cloud Warehouse Targets)

| Feature | `sql.ansi` | `sql.mssql` (SQL Server 2017+) | `sql.snowflake` | `sql.redshift` | `sql.glaredb` | `sql.oracle` (Oracle 19c/21c) |
|---|---|---|---|---|---|---|
| Identifier quotes | `"..."` on demand | `"..."` on demand (`QUOTED_IDENTIFIER ON`) | Always `"..."` (incl. CTEs) | `"..."` on demand | `"..."` on demand | Always `"..."` (incl. CTEs) |
| Table alias syntax | `t AS a` | `t AS a` | `"t" AS "a"` | `t AS a` | `t AS a` | `"t" "a"` (no `AS`; column aliases keep `AS`) |
| String literals | `'...'` | `N'...'` (Unicode-safe) | `'...'` (`\`-escaped) | `'...'` (`\|\| CHR(...)` for `\`/ctrl) | `'...'` (standard single-quote; live engine escape check pending) | `'...'` |
| Pagination (`take`) | `OFFSET ... ROWS FETCH FIRST/NEXT ... ROWS ONLY` | `TOP (N)` / `TOP (@n)`; `OFFSET..FETCH` (adds `ORDER BY (SELECT NULL)` if unsorted; wraps compound `TOP` and unsorted compound `OFFSET..FETCH` in CTE) | `LIMIT` / `LIMIT NULL OFFSET M` | `LIMIT` / `OFFSET` | `LIMIT` / `OFFSET` | `FETCH FIRST N ROWS ONLY` / `OFFSET..FETCH NEXT` (unsorted allowed) |
| Booleans (`SELECT` vs `WHERE`) | Native `TRUE`/`FALSE` | 3-valued separation (`1`/`0` + `CASE` in `Scalar`, `1 = 1`/`1 = 0` + `x <> 0` in `Predicate`; rejects `SString` in 2-eval scalarization; enforces MSSQL's 10-level `CASE` nesting limit) | Native `TRUE`/`FALSE` | Native `TRUE`/`FALSE` | Native `TRUE`/`FALSE` | 3-valued separation (`1`/`0` + `CASE` in `Scalar`, `1 = 1`/`1 = 0` + `x <> 0` in `Predicate`; rejects `SString` in 2-eval scalarization; no 10-level `CASE` cap; `as bool` normalizes numeric input via `ABS(SIGN(x))` and rejects non-numeric inputs) |
| `/` and `//` | `CAST(l AS DOUBLE PRECISION) / r`; exact `CAST((l - MOD(l, r)) / r AS BIGINT)` for integers, `CEIL`/`FLOOR` for floats | `CAST(l AS FLOAT) / r`; `CAST(l / r AS BIGINT)` | `l / r`; `CAST(TRUNC(l / r) AS BIGINT)` | `CAST(l AS DOUBLE PRECISION) / r`; `CAST(TRUNC(l / r) AS BIGINT)` | `CAST(l AS DOUBLE PRECISION) / r`; `CAST(TRUNC(l / r) AS BIGINT)` | `l / r`; `TRUNC(l / r)` |
| `%` | `MOD(l, r)` | `l % r` | `l % r` | `l % r` | `l % r` | `MOD(l, r)` |
| Regex `~=` | `REGEXP(a, b)` (`prqlc` compat) | **Rejected** (`unsupported_feature`) | `REGEXP_INSTR(s, p) > 0` (empty/NULL guarded) | `a ~ b` | `a ~ b` (`prqlc` compat) | `REGEXP_LIKE(a, b)` |
| `std.text.*` | `LENGTH`, `SUBSTRING`, `POSITION` | `LEN(CAST(x AS NVARCHAR(MAX)) + N'#') - 1`, `SUBSTRING`, `CHARINDEX` (empty-safe), trailing-space-safe `LEFT`/`RIGHT` | `LENGTH`, `SUBSTR`, `CONTAINS`, `STARTSWITH`, `ENDSWITH` | `LENGTH`, `SUBSTRING`, `POSITION`, `LEFT`/`RIGHT` | `LENGTH`, `SUBSTRING`, `POSITION`, `STARTS_WITH`/`RIGHT` | `LENGTH`, `SUBSTR`, `INSTR`, `SUBSTR`-based `starts_with`/`ends_with` |
| Multi-piece `f"..."` / `std.concat` | `CONCAT(...)` | `CONCAT(...)` | `CONCAT(...)` | `\|\|` | `CONCAT(...)` | `\|\|` |
| `std.date.to_text` | **Rejected** (`unsupported_feature`) | Restricted Chrono -> `.NET FORMAT(col, N'...')` | **Rejected** (`unsupported_feature`) | Chrono -> `TO_CHAR` | **Rejected** (`unsupported_feature`) | Oracle whitelist Chrono -> `TO_CHAR` |
| `std.any` / `std.every` | `BOOL_OR` / `BOOL_AND` | 3-valued `MAX`/`MIN(CASE ...)` | `BOOLOR_AGG` / `BOOLAND_AGG` (unordered/unframed in windows) | `BOOL_OR` / `BOOL_AND` | `BOOL_OR` / `BOOL_AND` | 3-valued `MAX`/`MIN(CASE ...)` |
| `std.stddev` | `STDDEV(x)` | `STDEV(x)` | `STDDEV(x)` | `STDDEV_SAMP(x)` | `STDDEV(x)` | `STDDEV_SAMP(x)` |
| `std.math` specifics | Standard (`ROUND`, `CEIL`, `LN`, `LOG10`, `PI()`, `LOG10(x)/LOG10(b)`) | `ROUND(x, 0)`, `CEILING`, `LOG` (ln), `LOG10`, `PI()`, `LOG10(x)/LOG10(b)`, `DEGREES(CAST(x AS FLOAT))`, `RADIANS(CAST(x AS FLOAT))` | `LOG(10, x)`, `LOG(b, x)`, `PI()` | Native `ROUND(x, d)` (no `NUMERIC` cast), `LOG(x)` (log10), `LOG(x)/LOG(b)`, `PI()` | `ROUND(CAST(x AS NUMERIC), d)`, `PI()`, `LOG10(x)/LOG10(b)` | `LOG(10, x)`, `LOG(b, x)`, `ACOS(-1)` (pi), `x * (180.0 / ACOS(-1))` (degrees), `x * (ACOS(-1) / 180.0)` (radians) |
| `QUALIFY` / Windows | CTE split | CTE split; unsorted `ROW_NUMBER` uses `ORDER BY (SELECT NULL)`; `lag`/`lead`/`first`/`last` require `ORDER BY`; rejects constant window `ORDER BY`, omits constant `PARTITION BY` | `QUALIFY`; unsorted ranking uses `ORDER BY 1`; `lag`/`lead`/`first`/`last` require `ORDER BY` | CTE split; `rank`/`lag`/`lead`/`first`/`last` require `ORDER BY`; ordered unframed `first` emits `ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`, ordered unframed `last` **Rejected**; rejects constant window `ORDER BY`, omits constant `PARTITION BY` | CTE split | CTE split; unsorted ranking uses `ORDER BY 1`; `lag`/`lead` require `ORDER BY` |
| Interval literals | `INTERVAL 'N' UNIT` (`quarter`->`month`, `week`->`day`) | `DATEADD(unit, ±N, dt)` in `+`/`-` only (standalone rejected) | `INTERVAL 'N UNIT'` | `INTERVAL 'N' UNIT` | `INTERVAL 'N UNIT'` (`quarter`->`month`) | `INTERVAL 'N' UNIT` (`quarter`->`month`, `week`->`day`) |
| `quarter`/`quarters` extension | MoonPRQL interval extension (rejected by `prqlc 0.13.14`); converts to `MONTH` on Postgres/GlareDB/ANSI/Oracle/Redshift | `DATEADD(QUARTER, ±N, dt)` | `INTERVAL 'N QUARTER'` | `INTERVAL 'N*3' MONTH` | `INTERVAL 'N*3 MONTH'` | `INTERVAL 'N*3' MONTH[(3..9)]` (>9 digits rejected) |
| `$param` placeholders | `$name` (`prqlc` compat) | `@name` (numeric rejected) | **Rejected** (`unsupported_feature`) | 1-based `$1`..`$65535` (compiler limit) | **Rejected** (`unsupported_feature`) | `:name` |
| `remove` / `intersect` | `EXCEPT ALL` / `INTERSECT ALL` | `remove`: closed window CTE; `intersect`: `Upstream` `INNER JOIN` (default, open rejected) or `BagAll` CTE | Closed window CTE; open rejected | Closed window CTE; open rejected | **Rejected** (`unsupported_feature`) | Closed window CTE; open rejected |
| File table functions (`std.read_*`) | **Rejected** (`unsupported_feature`) | **Rejected** (`unsupported_feature`) | **Rejected** (`unsupported_feature`) | **Rejected** (`unsupported_feature`) | `csv_scan`, `parquet_scan` (`read_json` & DuckDB opts **Rejected**) | **Rejected** (`unsupported_feature`) |
| Recursive `loop` | `WITH RECURSIVE t(cols)` (closed) | `WITH t(cols)` (no `RECURSIVE`; default server recursion limit applies) | `WITH RECURSIVE "t"("cols")` (open rejected) | `WITH RECURSIVE t(cols)` (open rejected) | **Rejected** (`unsupported_feature`) | `WITH "t"("cols")` (no `RECURSIVE`; open rejected) |
| Tableless / 0-row `from_text` | `WHERE FALSE` | `WHERE 1 = 0` | `WHERE FALSE` | `WHERE FALSE` | `WHERE FALSE` | `FROM DUAL` on every arm; `FROM DUAL WHERE 1 = 0` for 0-row |

---

## Type Cast Mapping (`as <type>`)

`map_cast_type` (`sql/dialect.mbt`) validates cast targets against an explicit whitelist and parameterized numeric/string grammar (`VARCHAR(N)`, `DECIMAL(P, S)`, etc.), rejecting arbitrary SQL payloads with `invalid_identifier`.

| PRQL Type | `generic` / `ansi` | `sqlite` | `postgres` | `redshift` | `glaredb` | `mysql` | `duckdb` | `clickhouse` | `bigquery` | `mssql` | `snowflake` | `oracle` |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `int` / `int32` | `INT` / `INTEGER` | `INTEGER` | `INTEGER` | `INTEGER` | `INTEGER` | `SIGNED` | `INTEGER` | `Int32` | `INT64` | `INT` | `INTEGER` | `NUMBER(10)` |
| `int64` / `bigint` | `BIGINT` | `INTEGER` | `BIGINT` | `BIGINT` | `BIGINT` | `SIGNED` | `BIGINT` | `Int64` | `INT64` | `BIGINT` | `BIGINT` | `NUMBER(19)` |
| `float` / `float32` | `FLOAT` / `REAL` | `REAL` | `REAL` | `REAL` | `REAL` | `FLOAT` | `FLOAT` | `Float32` | `FLOAT64` | `REAL` | `FLOAT` | `BINARY_FLOAT` |
| `float64` / `double` | `DOUBLE PRECISION` | `REAL` | `DOUBLE PRECISION` | `DOUBLE PRECISION` | `DOUBLE PRECISION` | `DOUBLE` | `DOUBLE` | `Float64` | `FLOAT64` | `FLOAT` | `DOUBLE` | `BINARY_DOUBLE` |
| `text` / `string` | `TEXT` / `VARCHAR` | `TEXT` | `TEXT` | `VARCHAR` | `VARCHAR` | `CHAR` | `VARCHAR` | `String` | `STRING` | `NVARCHAR(MAX)` | `VARCHAR` | `VARCHAR2(4000)` |
| `bool` / `boolean` | `BOOLEAN` | `INTEGER` | `BOOLEAN` | `BOOLEAN` | `BOOLEAN` | `SIGNED` | `BOOLEAN` | `Bool` | `BOOL` | `BIT` | `BOOLEAN` | `ABS(SIGN(x))` (`NUMBER(1)` for `NULL`) |
| `numeric` / `decimal` | `NUMERIC` / `DECIMAL` | `NUMERIC` | `NUMERIC` / `DECIMAL` | `DECIMAL(38, 9)` | `DECIMAL` | `DECIMAL` | `DECIMAL` | `Decimal(38, 9)` | `NUMERIC` | `NUMERIC` / `DECIMAL` | `NUMBER` | `NUMBER` |
| `date` | `DATE` | `TEXT` | `DATE` | `DATE` | `DATE` | `DATE` | `DATE` | `Date` | `DATE` | `DATE` | `DATE` | `DATE` |
| `time` | `TIME` | `TEXT` | `TIME` | `TIME` | `TIME` | `TIME` | `TIME` | `String` | `TIME` | `TIME` | `TIME` | **Rejected** (`unsupported_feature`) |
| `timestamp` | `TIMESTAMP` | `TEXT` | `TIMESTAMP` | `TIMESTAMP` | `TIMESTAMP` | `DATETIME` | `TIMESTAMP` | `DateTime` | `TIMESTAMP` | `DATETIME2` | `TIMESTAMP_NTZ` | `TIMESTAMP` |

---

## Dialect Notes & Engine Boundaries

1. **Session-Mode-Independent String Escaping**:
   - **PostgreSQL**: strings containing `\`, `\n`, `\r`, or `\t` use explicit `E'...'` syntax so behavior does not change under `standard_conforming_strings = off`.
   - **GlareDB**: currently emits standard single-quoted `'...'` literals (matching `Generic`/`DuckDB`/`ANSI`); `E'...'` escaping is not assumed until verified against a pinned live GlareDB engine version.
   - **MySQL**: strings containing `\`, `\n`, `\r`, or `\t` use `CONVERT(X'...' USING utf8mb4)` so meaning does not change under `NO_BACKSLASH_ESCAPES`.
   - **Redshift**: strings containing `\`, `\n`, `\r`, or `\t` split via `|| CHR(...) ||` so behavior does not depend on `standard_conforming_strings`.
   - **Snowflake**: strings escape `\`, `'`, `\n`, `\r`, and `\t` with Snowflake's backslash escapes.
   - **MSSQL**: string literals use `N'...'` so Unicode text does not depend on database collation/code page.
   - **NUL byte (`\u{0000}`)**: rejected with `unsupported_expression` in every dialect except `sql.sqlite` (which splits into `'...' || CHAR(0) || '...'`); rejected unconditionally in SQL identifiers (`invalid_identifier`).
2. **Oracle 19c/21c Specifics**:
   - Oracle treats empty strings `''` as `NULL` in `VARCHAR2` comparisons, `from_text`, and string functions (`INSTR`, `SUBSTR`, `||`).
   - Oracle forbids unqualified `*` alongside additional select expressions (`SELECT *, 1`), so MoonPRQL always emits qualified `TableWildcard` (`"employees".*, ...` / `"table_0".*, ...`) whenever `*` coexists with any other projected item.
   - Oracle 19c/21c has no standalone SQL `TIME` type (`@time` literals and `as time` casts are rejected with `unsupported_feature`), excludes year `0000` (`ORA-01841`), restricts timezone offsets to `-12:59..+14:00` (`ORA-01874`), caps timestamp fractional seconds at 9 digits (`FF9`), and requires explicit leading precision `(3..9)` on `INTERVAL` literals with 3–9 digits (>9 digits rejected).
3. **Snowflake & Oracle Case-Sensitive Quoted Identifiers & Timestamps**:
   - Matching `prqlc 0.13.14`, both `sql.snowflake` and `sql.oracle` always double-quote identifiers (including CTEs), preserving exact case. When querying unquoted uppercase database objects in Snowflake/Oracle, specify the actual object casing in PRQL (e.g. `EMPLOYEES`).
   - Snowflake timestamp literals always emit explicit `TIMESTAMP_TZ '...'` (when an explicit `Z`/`±HH:MM` offset is present) or `TIMESTAMP_NTZ '...'` (when naive) so semantics never depend on session `TIMESTAMP_TYPE_MAPPING`.
4. **MSSQL Recursion & `QUOTED_IDENTIFIER` Assumptions**:
   - `sql.mssql` assumes standard `SET QUOTED_IDENTIFIER ON` (default in ODBC/OLE DB/JDBC/ADO.NET).
   - Recursive CTEs omit `OPTION (MAXRECURSION 0)` by default so SQL Server's built-in recursion guard remains active; anchor and recursive branches must produce compatible SQL types.
5. **ANSI & GlareDB Compatibility Boundaries**:
   - `sql.ansi` emits ISO SQL pagination (`OFFSET..FETCH`), `MOD`, `INTERVAL 'N' UNIT`, and explicit truncating `//`, while preserving `REGEXP(a, b)` and `$name` as `prqlc 0.13.14` compatibility extensions (not all ANSI engines implement `REGEXP` or `$name` natively).
   - `sql.glaredb` uses a conservative verified subset (`~`, `INTERVAL 'N UNIT'`, `CAST(TRUNC(l / r) AS BIGINT)` integer-type strengthening over `prqlc`'s `TRUNC(l / r)`, `ROUND(CAST(x AS NUMERIC), d)`, `CONCAT`) and explicitly rejects `date.to_text`, `$param`, `remove`/`intersect`, and `loop` until live execution evidence is pinned against a fixed GlareDB engine release.
6. **ClickHouse Outer-Join NULL Safety**:
   - MoonPRQL appends `SETTINGS join_use_nulls = 1` whenever a `sql.clickhouse` query contains a `LEFT`, `RIGHT`, or `FULL` outer join, and rejects combining an outer join with a cross-table non-equality `JOIN ON` in the same query (`unsupported_feature`).
7. **SQLite 3 Capability Profiles (`SqliteProfile`), Temporal Bounds & MySQL Boundaries**:
   - **SQLite (`sql.sqlite`)**: `SqlPolicy.sqlite_profile` defaults to `SqliteProfile::MathExtensions` (enabling `FLOOR`/`CEIL`/`POWER`/`SQRT`/`LN`/`LOG10`/`EXP`/trig/`PI`/`LOG` for builds with `-DSQLITE_ENABLE_MATH_FUNCTIONS`, while still rejecting `REGEXP`, `STDDEV`, and SQL `INTERVAL` literals). Pass `SqliteProfile::Minimal` to reject optional SQLite math extensions at compile time (leaving core `std.math.abs` and `std.math.round`), or `SqliteProfile::MathAndRegexp` to additionally emit `REGEXP`.
   - **Temporal Literal Bounds**: Lexing enforces proleptic Gregorian calendar dates (`0000..9999`), valid time components, no fractional seconds without `:SS` (`@12:30.5`), and TZ offsets within `±23:59`. On `sql.sqlite`, offsets outside SQLite's `±14:59` limit are rejected with `unsupported_feature`.
   - **BigQuery & MSSQL `std.math` Trig Helpers**: BigQuery GoogleSQL lacks native `PI()`, `DEGREES()`, and `RADIANS()` functions, so MoonPRQL lowers `std.math.pi` to `ACOS(-1)`, `std.math.degrees x` to `(x * (180.0 / ACOS(-1)))`, and `std.math.radians x` to `(x * (ACOS(-1) / 180.0))` (matching Oracle and avoiding `x * 180` integer overflow). On `sql.mssql`, `DEGREES` and `RADIANS` truncate integer inputs to integers, so MoonPRQL wraps the argument in `CAST(x AS FLOAT)` (evaluated once) to preserve float precision.
   - **MySQL (`sql.mysql`)**: `join side:full` is rejected with `unsupported_feature` because MySQL lacks native `FULL OUTER JOIN`.


8. **SQLite Identifier Case Folding and Final-Output Collision Boundary (Batch 1C)**:
   - SQLite compares identifiers ASCII case-insensitively (`x` and `X` refer to the same identifier
     namespace; non-ASCII characters such as `É`/`é` are not folded). Double-quoting does not make two
     case-only variants independently addressable in a materialized view/table.
   - The backend keeps distinct logical column identities through internal stages/CTEs using
     per-CID physical names (`SourceColInfo.phys_name`, `CtePosCol`), allocating deterministic internal
     names (`_expr_N`/`_mp_expr_N`) only when an internal physical namespace would otherwise collide.
   - For `sql.sqlite` final output that would expose two case-colliding visible columns, compilation
     fails with structured error code `target_identifier_collision` (message names `sql.sqlite`, both
     logical names and ASCII case-insensitivity; hint requests explicit distinct output aliases) and
     emits no executable SQL. Safe renames, aggregates, filters, single-column projections, internal
     collisions resolved before output, and the `x`/`xx` non-collision control compile and execute
     normally. Other SQL dialects are not subject to this SQLite-specific diagnostic.
   - Known columns in open/default schema and explicit wildcard-expanded columns are checked; truly
     unknown wildcard columns are not fabricated and the existing open-schema availability contract is
     retained.

9. **SQLite Known-Field Propagation across Relation Boundaries (Batch 1C Round 2)**:
   - The SQLite final-output collision check follows known fields through scoped wildcard export
     chains: LET exports and chained LETs, relation/table aliases, relation functions, `select {*}`,
     JOIN, open LOOP (`initial_tref`/`self_ref`/step) and APPEND. Propagation keys distinguish the
     physical table (`table_id`), reference instance (`table_ref_id`) and wildcard output CID, with
     per-check caches and a cycle guard; unrelated same-source instances remain isolated.
   - Only fields actually exposed by the final relation slots are checked: a known `amount` removed by
     `select {id, dept}` or safely renamed to `old_amount` does not conflict; a field still exposed
     alongside explicit `AMOUNT` (case-fold equal under SQLite) yields structured
     `target_identifier_collision` with target `sql.sqlite`, both names, span and distinct-alias hint,
     non-zero exit and zero executable SQL. Truly unknown open-schema wildcard fields are not
     fabricated (Batch 1D boundary); non-SQLite dialect lowering is unchanged.
   - Frozen acceptance compatibility was verified without editing frozen verifiers or baseline:
     historical Batch 1B CLI passes 801/67/51 untouched; current candidate differs only at the 14 B04
     IDs and `DIALECT-sql.sqlite-B`, each independently verified as a real collision diagnostic.
10. **Open-Schema Overwrite Diagnostics Across Targets (Batch 1D)**:
   - When a known field would be overwritten after an open wildcard on any dialect target, the
     backend emits `schema_required_for_overwrite` (message names the actual target such as
     `sql.postgres` or `sql.generic`), exits 1 and produces no executable SQL; `SELECT *, expr AS
     same_name` is no longer emitted for proven overwrites. With `--schema-json` all 13 targets
     compile explicit safe projections (`SELECT id, amount * 2 AS amount, dept FROM t` shape).
     Without schema all 13 dialect-A spot probes return the diagnostic and remain
     target-independent in contract.
   - SQLite-specific case-collision behavior is unchanged: `sql.sqlite` rejects `x`/`X` output with
     `target_identifier_collision`; other 12 targets compile the case-distinct aliases.  B03-D
     JOIN alias-last expansion with schema preserves the left old value anonymously and binds the
     right value; LEFT JOIN keeps unmatched NULLs.
   - Truly unknown open wildcard columns (for example `select {*, x = id}` against a table with an
     unobserved `X`) are not fabricated; the legacy open compatibility behavior and its documented
     shadow-suffix limitation remain. `{"tables":[]}` is still equivalent to no schema and now
     follows the same open-overwrite diagnostic path.

11. **Strict Open-Output Policy across Targets (Batch 1D Round 2)**:
    - `OpenOutputPolicy { strict_open_outputs: Bool }` (default `false`) adds an opt-in strict
      mode at the final-output boundary, independent of target dialect. When enabled, a final output
      keeping an open wildcard plus explicit named output columns, or exposing two independent open
      wildcards, is rejected with `unproven_open_output`; the diagnostic names the actual target
      (e.g. `sql.postgres`), the open relation label (`t.*`/`u.*` or `open wildcard`) and the
      explicit business column, with a hint to supply `--schema-json`, close the projection, or
      disable `--strict-open-outputs`.
    - Default mode is unchanged on all 13 SQL targets: 123 B03 writes emit
      `schema_required_for_overwrite`, dialect-A probes reject per target, and `sql.sqlite` keeps
      `target_identifier_collision` priority; other dialects still compile case-distinct aliases.
      In strict mode the 13 target probes with open `derive {doubled = amount * 2}` reject with
      `unproven_open_output`; with a complete `--schema-json` the same queries compile to explicit
      safe projections and execute correctly, including JOIN double-wildcard and alias-first forms.
    - Pure open passthrough, `filter`, `sort`/`take`, `select {*}`, closed projections, resolved
      internal conflicts, and duplicate wildcard slots from the same final CID remain allowed.
      Existing deterministic diagnostics (`target_identifier_collision`,
      `schema_required_for_overwrite`, `duplicate_column`, `ambiguous_column`) take priority over
      the strict check.
