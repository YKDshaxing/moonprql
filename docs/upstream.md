# Upstream Attribution & Compatibility with `prqlc 0.13.14`

## Attribution & License Compliance

- **Upstream Specification**: [PRQL/prql](https://github.com/PRQL/prql) (Apache License 2.0), reference compiler `prqlc 0.13.14`.
- **Implementation**: MoonPRQL (`YKDshaxing/moonprql`) is an independent, clean-room implementation written from scratch in pure MoonBit under the **Apache License 2.0** ([`LICENSE`](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)). No Rust source code from `PRQL/prql` is copied or linked.

---

## Dual-Execution Differential Verification

MoonPRQL validates semantic equivalence against official **`prqlc 0.13.14`** using [`scripts/oracle_diff.py`](https://github.com/YKDshaxing/moonprql/blob/main/scripts/oracle_diff.py) and a deterministic four-table SQLite 3 dataset ([`testdata/sqlite_datasets/schema.sql`](https://github.com/YKDshaxing/moonprql/blob/main/testdata/sqlite_datasets/schema.sql)):

1. **210 SQLite 3 dual-execution cases** (`testdata/oracle/01_sqlite_core.json`, `02_sqlite_join_agg.json`, `03_sqlite_window_set_loop.json`): every query is compiled independently by both `moonprql` and `prqlc 0.13.14` targeting `sql.sqlite`, both SQL statements are executed on fresh in-memory SQLite 3 (`>= 3.39.0`) databases, and the resulting column names and row sets are verified equivalent (ordered row-for-row or 1-to-1 duplicate-preserving multiset comparison; exact integer equality, `1e-9` absolute tolerance for floats; step-budgeted progress handler on recursive `loop` queries).
2. **39 7-dialect compile matrix cases** (`04_dialects_matrix.json`): verifies dialect-specific SQL generation across `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, and `sql.bigquery`, plus documented SQLite boundaries.
3. **10 shared compile-time negative cases** (`05_negative_and_guardrails.json`): verifies both compilers cleanly reject invalid PRQL syntax/semantics with exit code `1` (never crashing, timing out, or returning CLI arg error `2`).
4. **8 MoonPRQL defensive guardrail cases** (`05_negative_and_guardrails.json`): verifies `duplicate_column`, `input_too_large`, `recursion_detected`, `expansion_steps_exceeded`, `parse_depth_exceeded`, `invalid_identifier` cast-injection blocking, and hostile-identifier execution safety on real SQLite 3.

---

## Documented Behavioral Differences vs `prqlc 0.13.14`

MoonPRQL intentionally differs from `prqlc 0.13.14` in the following well-defined areas:

1. **Duplicate Output Column Names**:
   - MoonPRQL rejects explicit duplicate output names such as `select { z = id, z = id }` with `duplicate_column`, whereas `prqlc 0.13.14` permits them.
2. **Empty-Set `sum` Semantics**:
   - MoonPRQL compiles `sum x` to standard SQL `SUM(x)` (returning `NULL` over 0 input rows), whereas `prqlc 0.13.14` wraps `sum` in `COALESCE(SUM(x), 0)`. Write `(sum x) ?? 0` when zero-defaulting on empty tables is required identically in both compilers.
3. **Multiset Bag `intersect` Semantics**:
   - MoonPRQL implements true multiset bag intersection (`INTERSECT ALL` multiplicity: `min(left_count, right_count)`). In `prqlc 0.13.14`, `intersect` compiles to an `INNER JOIN` which multiplies duplicate rows when the right-hand relation contains duplicates. Both match identically on deduplicated keys.
4. **Window `rank` / `rank_dense` & Explicit Frames on `first` / `last`**:
   - MoonPRQL accepts `rank this` / `rank_dense this` using the enclosing `sort` / `window` order (and explicitly rejects `rank col`), whereas `prqlc 0.13.14` requires a column argument `rank col`.
   - MoonPRQL preserves explicit `rows:` frames on `first` / `last` (`FIRST_VALUE` / `LAST_VALUE`), whereas `prqlc 0.13.14` omits window frame clauses on `first` / `last`.
5. **Explicit SQLite Compile-Time Safety Rejections**:
   - On `sql.sqlite`, MoonPRQL explicitly rejects `std.stddev`, regex `~=`, `INTERVAL` literals, and SQLite math extensions (`std.math.floor`, `ceil`, `pow`, `sqrt`, `ln`, `log10`, `exp`) with `unsupported_feature` so queries fail fast at compile time rather than at runtime on standard SQLite builds.
6. **ClickHouse Outer-Join `SETTINGS join_use_nulls = 1`**:
   - MoonPRQL automatically appends `SETTINGS join_use_nulls = 1` on `sql.clickhouse` outer joins (`LEFT` / `RIGHT` / `FULL`) to preserve standard SQL `NULL` semantics for unmatched rows.
7. **`let` Binding Shadowing**:
   - MoonPRQL permits lexical shadowing of module-level `let` bindings in declaration order, whereas `prqlc 0.13.14` rejects duplicate `let` names in the same scope.
8. **Partitioned `take` with Open Wildcard**:
   - MoonPRQL requires closing wildcard `*` with an explicit `select { ... }` before partitioned `group ... (take N)` inside a CTE so generated column projections remain deterministic.
