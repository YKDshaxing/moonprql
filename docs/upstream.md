# PRQL 0.13 Compatibility and Upstream Attribution

MoonPRQL targets complete PRQL 0.13 language and standard-library compatibility. The baseline is the PRQL language documentation, the grammar and `std` declarations tagged `0.13.14`, and the observable behavior of `prqlc 0.13.14`. Engine-specific results and reference implementation anomalies are recorded against concrete inputs. See the repository [`LICENSE`](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) and [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) for component and data provenance.

## Verified `v0.1.2` Candidate

The local `v0.1.2` candidate builds on the published `v0.1.1` baseline, implements seven SQL targets, and preserves the public `.mbti` signatures. All 277 oracle cases pass, including 217 SQLite 3 dual-execution cases, 39 dialect-matrix checks, 13 shared negative cases, and 8 MoonPRQL guardrail checks. Dual execution compares column names and ordered rows or duplicate-preserving multisets. The dialect matrix checks compiler output and diagnostics.

| Case | Behavior verified against `prqlc 0.13.14` |
|---|---|
| A. Empty and all-NULL `sum` | Aggregates emit `COALESCE(SUM(x), 0)` and return `0`. Window `SUM(x) OVER (...)` preserves NULLs. With a preceding `sort` and no explicit frame, a window sum covers the whole partition. With `rows:-2..0`, the Web Studio retention query uses the rolling frame. The reference query uses `rank spend` in place of the preset's MoonPRQL-compatible `rank this`. |
| B. `rank col` and `rank_dense col` | The surrounding `sort` or `window` supplies the ranking order. SQLite dual execution covers ties and `OVER ()`. BigQuery still requires explicit ordering. The `this` placeholder remains available for `rank`, `rank_dense`, and `row_number`. Scalar expressions such as `rank (amount + 1)` are accepted. MoonPRQL rejects calls such as `rank (lag 1 amount)` and `rank (sum amount)` during resolution. `prqlc 0.13.14` materializes the unused inner window in a CTE for these calls. |
| D. Same-scope declarations | Duplicate `let` and `into` declarations return a semantic diagnostic. Nested scopes can shadow an outer binding, and `derive` can replace a column. |
| H. Header `prql version:...` | The resolver checks Cargo version requirements against `0.13.14`, including caret, tilde, partial versions, comparison operators, wildcards, and comma-separated conjunctions. Malformed or unsatisfied requirements return `invalid_header`. |

## Compatibility Roadmap (Staged Delivery Toward Complete PRQL 0.13)

| Area | Current `v0.1.2` candidate behavior and evidence | Final PRQL 0.13 compatibility target |
|---|---|---|
| `first` and `last` | MoonPRQL preserves supported explicit frames. The reference probe for `window rows:-1..0` omits the frame from `FIRST_VALUE` and `LAST_VALUE`. | Pin the reference cases and document the default behavior for each applicable window frame. Retain explicit-frame behavior as an explicit extension where it differs from the reference. |
| E. Duplicate output aliases | `select { z = id, z = amount }` returns `duplicate_column`. The reference accepts it and emits two columns (`_expr_0` and `z`). | Accept reference-valid projections by default and verify column order and names. Offer duplicate-alias rejection as an opt-in strict check. |
| `intersect` multiplicity | MoonPRQL implements bag intersection (`INTERSECT ALL` multiplicity: `min(left, right)`). In a fixture with two left and three right copies, MoonPRQL returns two rows while reference `std.intersect` (`INNER JOIN`) returns six. | Match the upstream `std.intersect` definition by default. Expose SQL bag-intersection semantics as an explicit extension. |
| SQLite capabilities | The current compiler rejects `REGEXP`, `STDDEV`, interval literals, and selected optional math operations (`floor`/`ceil`/`pow`/`sqrt`/`ln`/`log10`/`exp`) at compile time. | Verify equivalent rewrites and supported capability profiles. Offer minimal-build restrictions as an opt-in strict policy, with capability diagnostics for unavailable runtime features. |
| C. Open-wildcard partitioned `take` | The SQLite CTE path can reject an open `*`. Eligible PostgreSQL `DISTINCT ON` and DuckDB/BigQuery `QUALIFY` paths can compile. | Implement compatible lowering with schema and output-column checks. Verify NULLs, ties, duplicates, helper-column visibility, and downstream CTEs. |
| ClickHouse outer joins | The planner emits `SETTINGS join_use_nulls = 1` for supported outer joins and rejects incompatible cross-table non-equality join combinations. | Test unmatched rows and non-equality join conditions against declared engine versions and preserve the required NULL semantics. |
| F. Grammar, `std.*`, and `from_text` | The parser and resolver implement a subset. This release lacks CSV/JSON `from_text` and rejects SQL lowering of interpolation format specifiers. | Complete the grammar, standard-library signatures and behavior, `from_text`, and the interpolation semantics recognized by the upstream baseline. Document any additional formatting extensions explicitly. |
| I. Function type annotations (`<int>`, etc.) and module `import` | Parameter type annotations remain in the AST. Passing text to `<int>` expands without a type error. Qualified `mod.name` access works and `import mod.name` is currently rejected. | Enforce parameter and return type checking, `type` declarations, and module `import` / conflict diagnostics per PRQL 0.13. |
| J. Timezone-aware timestamps (`@2026-12-08T09:00:00+08:00`) and numeric precision | On `sql.sqlite`, timezone-offset timestamps emit raw literal text. Integer floor division `9007199254740993 // 1` preserves the exact 64-bit value while `prqlc 0.13.14` uses floating-point coercion and returns `9007199254740992`. | Normalize timezone-aware timestamps per PRQL 0.13 and target engine semantics (`DATETIME(...)` UTC on SQLite), validate calendar dates, and document intentional precision expectations alongside upstream precision anomalies. |
| G. SQL targets | `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, and `sql.bigquery` are implemented in this candidate. | Add `sql.ansi`, `sql.mssql`, `sql.snowflake`, and `sql.redshift`, followed by `sql.glaredb` and `sql.oracle`. Verify `sql.any` target selection and track engine execution evidence independently of upstream support labels. |

Complete syntax and default semantics first (E, F, I), then close open projections and expand dialect lowering (C, G, J). Verify engine capability profiles and opt-in strict policies before final acceptance.

| Acceptance area | Checks required for complete compatibility |
|---|---|
| Types, modules, and functions | `type`, `import`, name collisions, parameter and return types, named defaults, partial application, and relation arguments. |
| Dates, parameters, and diagnostics | Offset normalization, invalid calendar dates, time precision, intervals, `$name` / `$1` mappings, version requirements, and ambiguous names. |
| Windows and set operations | `ROWS`, `RANGE`, default and unsorted windows, `append` / `remove` / `intersect` multiplicity, NULL matching, column reordering, and open wildcards. |
| Numeric precision | `/`, `//`, negative inputs, zero divisors, integer overflow, and documented reference precision differences. |

Acceptance cases compare diagnostics, result columns, rows, ordering, multiplicities, and `NULL` behavior. Compatibility improvements that alter existing defaults will carry explicit migration notes.
