# Changelog

All notable changes to `YKDshaxing/moonprql` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.4.1] - 2026-12-29

### Expression fixes

- Preserve right-hand grouping in generated SQL, including nested additions that can change rounding, integer overflow and filter results.
- Truncate DuckDB integer division on floating-point columns while retaining exact integer division for BIGINT inputs.
- Group compound and signed expressions in SQL string interpolation so they bind as a single operand and adjacent minus signs cannot form a line comment.

### Changes carried forward from the 0.4.0 candidate

- Builds now require MoonBit `moonc >= 1.0.0-rc3`. CI pins `1.0.0-rc3+59b6157b9` for all four CLI platforms.
- Updated the bundled core notices for `builtin/double_fma_soft.mbt` and retained earlier third-party attributions.
- The library, CLI, SQL signature, Studio and JS SDK now report `0.4.1`. Regenerating interfaces with rc3 changed only the header comments.

This release includes the schema and column-identity changes below. When upgrading from 0.3.0, review the new diagnostics and open projection limits under **Changed**.

### Changes carried forward from the 0.3.1 candidate

The 2026-12-17 hardening work and the subsequent column-identity changes below were tested together in the v0.3.1 candidate. See the [verification record](https://github.com/YKDshaxing/moonprql/blob/main/docs/verification-0.3.1.md) for the scope of each run.

#### Added

- MoonBit now accepts schema catalogs through `schema_catalog_from_json`, `resolve_with_schema`, `compile_with_schema`, `inspect_sql_plan_with_schema` and `lineage_with_schema`. The CLI accepts `--schema-json` for schema-aware operations.
- `OpenOutputPolicy` and the CLI flag `--strict-open-outputs` opt into additional checks for open projections during compilation and planning. The default remains off. The JS SDK and Studio do not expose these controls or schema input.
- Column-identity regression tests now cover relation instances, qualified projections, derived relations and SQLite materialization. The Oracle suite retains the 14 migrated case IDs and adds two compensating dual executions, bringing the candidate total to 698 main cases.

#### Changed

- Name resolution follows the field bindings visible at stage entry. Qualified references and wildcard expansion track which fields remain visible for each relation instance. Previously accepted ambiguous queries may now produce diagnostics.
- SQLite isolates internal helper columns and rejects public names that collide under ASCII case folding. Known overwrites that cannot retain an open wildcard safely can require a complete schema. If a pre-existing column is unknown to the compiler, default mode can still return the old value through a downstream name lookup. List the output columns explicitly or supply the full schema.
- **Migration from 0.3.0.** Review exhaustive matches on `SqlErrorCode` for `TargetIdentifierCollision`, `SchemaRequiredForOverwrite` and `UnprovenOpenOutput`. Some policy-aware functions gained an optional `open_output_policy` argument. Check stored function types and use `parse_extended_args_with_schema` for CLI schema input. Public interfaces changed in the root, `cli`, `semantic` and `sql` packages.

#### Fixed

- **Security & Algorithmic DoS Hardening (no `.mbti` changes in this hardening step alone)**:
  - **B-1 (`syntax/lexer.mbt`)**: Replaced per-character multi-quote lookahead (`matches_quotes`) with linear quote-run scanning in plain, raw, f-string, and s-string lexers to eliminate $O(N^2)$ lexing on long near-miss quote sequences.
  - **B-2 (`sql/anchor*.mbt`, `sql/expr_{analysis,cast}.mbt`, `rq/analysis.mbt`)**: Memoized diamond DAG traversals across `TableDecl` inspections, `cid_matches_setop_wildcard` (pair-keyed by `(cid, wc_cid)`), `stage_expr_is_pure_constant`, `stage_col_provenance`, `expr_join_sides`, `expr_is_known_boolean`, `classify_oracle_static_type`, `expr_is_statically_{decimal,float}`, and `SString`/aggregate checks; replaced exponential recursive weighted counting with two-phase $O(V + E)$ reverse-post-order propagation in `count_stage_compute_uses_batch`, `count_stage_window_uses_batch`, and `propagate_stage_source_refs` with explicit illegal-cycle rejection (`InvalidIr`) and exact per-map stop boundaries.
  - **M-1 (`semantic/resolver_{pipeline,callable}.mbt`)**: Unwound pure `Var(Let)` and `Param(bound)` alias tail chains iteratively while preserving environment/cycle semantics, and added paired `enter_eval_depth`/`leave_eval_depth` guards on recursive `Pipeline` and `FuncCall` stages.
  - **M-2 (`rq/analysis.mbt`)**: Hardened `redact_uri_credentials` to cover scheme-relative `//user:pass@host`, `#fragment` and SPA `#route?token=...` secrets (including trailing `?` and `?` inside keys), `;` and trailing query delimiters, decode-aware authority separator bridging (protecting numeric passwords and partially encoded nested URIs while preserving benign `host:port` + `email` queries), multi-round case-preserving percent decoding with unified `-`/`_` key normalization and unconditional 5x+ fail-closed redaction across keys and values, and unified depth (`<= 2`) and operation budgets across nested URIs and non-URI `?k=v` chains.
  - **M-3 (`rq/analysis.mbt`, `lineage/{analyzer,detailed}.mbt`, `sql/codegen.mbt`)**: Added private `512`-depth / `500,000`-step direct-RQ guards on `lineage_query`, `lineage_detailed_query`, `inspect_query_dependencies`, `@rq.inspect_file_sources`, and `@rq.inspect_rank_execution_deps` (degrading cleanly to `is_incomplete = true` or `[]` without stack overflow), and charged wide `Select`/`Sort`/`Aggregate`/`SetOp`/`From`/`Join`/`Take`/`Loop`/column arrays in SQL RQ pre-validation.
- **Compiler, Formatter & Dialect Correctness**:
  - **B-3 (`sql/expr_cast.mbt`)**: Fixed Oracle `date.to_text` (`TO_CHAR`) literal quoting to use Oracle's strict 7-character unquoted punctuation allowlist (`- / , . ; :` and space), stateful `FM` fill-mode toggling across `%B`/`%A` and numeric tokens, compound `%F`/`%T` suffix ambiguity checks, and a conservative 64-byte model length guard.
  - **B-4 (`syntax/fmt.mbt`)**: Fixed formatter semantic corruption on unary pipeline stages (`let x = 1 | -2`, `1 | -2 + 3`, `1 | ==id`, `1 | *`) and separated adjacent unary operators (`! ==id` instead of `!==id`).
  - **B-5 (`semantic/{frame,resolver_pipeline}.mbt`)**: Symmetrically deduplicated repeated closed `Single(cid)` columns in `select { id, * }` / `select { *, * }` (rejecting in `strict_duplicate_aliases` mode), while preserving upstream open-wildcard projection counts (`select { t.*, t.* }`) and eliminating false `ambiguous_column` errors on same-source repeated wildcards.
  - **M-4 (`syntax/lexer.mbt`)**: Separated expression vs `:fmt` scanning states in `lex_interpolation` using a forward token-state machine so `f"{ts:#04d}"`, `f"{ts:%H:%M}"`, `f"{a + b:%H:%M}"`, `f"{a in b:%H}"`, in-expression `#` comments, and leading spaces scan and format accurately (without conflating `:fmt` specifiers with named arguments).
  - **M-5 (`sql/{expr_text,anchor_projection}.mbt`)**: Added multi-evaluation opaque `SString` guards for `std.text.starts_with` (`sql.generic`, `sql.mysql`) and `std.text.ends_with` (`sql.generic`, `sql.postgres`, `sql.mysql`, dynamic `sql.sqlite`), while keeping single-eval dialects, static/empty SQLite `ends_with`, SQLite `AS MATERIALIZED` CTEs, and single-table live-window CTEs allowed.
  - **4-Radix `Int64::MIN` (`rq/analysis.mbt`, `semantic/resolver_{pipeline,window}.mbt`)**: Consolidated `eval_const_int64` in `@rq` with iterative negation and full 4-radix (`dec`/`0x`/`0o`/`0b`) `Int64::MIN` support, fixing `make_signed_int_expr(Int64::MIN)`.
- **JS/TS SDK, Web Studio, Verification Gates & Docs**:
  - **M-7 (`js/index.d.ts`, `examples/web-studio/app.js`)**: Added exact 3-overload TypeScript return narrowing for `detailed`, `detailed_lineage`, and `detailedLineage`, widened `CompileOptions.target` to `SqlDialect | (string & {}) | null`, and removed the misleading per-CTE `Recursive` badge from Web Studio X-Ray (retaining the query-level indicator).
  - **M-9 (`scripts/oracle_common.py`, `scripts/fuzz_format.py`, `.github/workflows/verify-reusable.yml`)**: Enforced exact `Decimal == Decimal` in `strict` Oracle mode, added `--min-compiled-ok-ratio` (default `0.70`), expanded grammar coverage, and subprocess timeouts to `fuzz_format.py`, and enabled `--native-spot-check 25 --require-native` in CI `web-studio-and-audit`.
  - **M-8/M-11/M-12 (`docs/{cli,dialects,lineage}.md`, `SECURITY.md`, `testdata/oracle/04_dialects_matrix.json`, `cmd/studio/studio.mbt`)**: Corrected CLI/Studio limit ceilings, split Postgres/Redshift/GlareDB cast rows, fixed Oracle `CASE` nesting note, documented direct-RQ budgets, URI redaction scope, Windows `FileRenameInfoEx` fallback, and `bypass_actors` observability, and repaired mangled `$` parameter strings in `04_dialects_matrix.json`.

## [0.3.0] - 2026-12-15

### Added

- **Purely Additive Compiler Policy, Plan & Detailed Lineage Interfaces (100% Source-Compatible with Existing Consumers)**:
  - **Shared RQ Static Analysis (`rq/analysis.mbt`)**: Lifted dialect-independent `From(TableDecl)` pipeline inlining (`should_inline_from_table_decl`), 4-radix overflow-checked constant integer evaluation (`parse_uint64_literal`, `eval_const_int64`), validated `std.read_*` file-source parsing (`parse_read_file_sstring`, `inspect_file_sources`), URI credential redaction (`redact_uri_credentials` covering userinfo, percent-encoded parameter names, and AWS/GCS/Azure/Alibaba OSS/Tencent COS signed URL parameters), and live `rank`/`rank_dense` nested-window execution dependency analysis (`compute_live_rank_window_deps`, `inspect_rank_execution_deps` across inlined/materialized CTEs, `SetOp` arms, and `Loop` relations).
  - **Detailed Lineage (`lineage/detailed.mbt`, `moonprql.mbt`)**: Added `DetailedLineage`, `FileSourceInfo` (`columns_known=false, is_opaque=false`, default URI credential redaction with opt-out `redact_credentials=false`), `ExecutionDependency`, `lineage_with_options`, `lineage_detailed`, `lineage_detailed_query`, `lineage_detailed_with_options`, `lineage_detailed_to_json`, and `inspect_query_dependencies` without modifying any existing `pub(all)` lineage types.
  - **Zero-Break CLI Extensions (`cli/`)**: Added `ExtendedCommand`, `ExtendedParsedArgs`, `CompilerSettings`, `PlanCommand`, `DetailedLineageCommand`, `CLI_HARD_MAX_SOURCE_BYTES` (`1_048_576`, matching `io_bridge.c`), and `parse_extended_args` exposing `moonprql plan [-t ...] [--compact] [--no-signature] [--json]`, `moonprql lineage --detailed [--json]`, all 6 semantic/SQL policy flags, and all 8 `--max-*` resource limits, with order-independent `EXIT_USAGE=2` rejection for inapplicable flags (including alongside `--help`) while preserving legacy `parse_args` compatibility.
  - **Web Studio `v2` (`cmd/studio/`, `examples/web-studio/`)**: Preserved the 4 legacy ESM exports and added `studio_analyze_v2`, `studio_compare_v2`, and `studio_format_v2` with strict pure-MoonBit JSON options validation, 12 canonical presets (original 6 + 6 M2C feature presets), policy/limit/detailed-lineage UI controls, backward-compatible `#s=` `v1`/`v2` share links with strict `v2` validation, and unified detailed lineage JSON preview & export.
  - **Standalone Zero-Dependency JS SDK (`js/`)**: Added `js/{package.json,index.mjs,index.d.ts,README.md,test/sdk.test.mjs}` wrapping the MoonBit JS ESM studio core (`info`, `compile`, `compileAllDialects`, `parse`, `resolve`, `format`, `lineage`, `inspectPlan`, `MoonprqlError`) with strict pre-serialization key/type/accessor/revoked-proxy validation and synced `LICENSE`/`NOTICE` (excluded from Mooncakes via `.moonignore` and guarded by `release_audit.py`).
- **Multi-Engine Live Oracles, C Bridge Fault Injection & Reproducible Verification**:
  - Added live **DuckDB** (`64/64`), **PostgreSQL** (`60+/60+`), and **SQLite 3 math extension** (`22/22`, `--require-sqlite-math`) dual-execution suites (`scripts/oracle_engines.py`, `testdata/oracle/06_live_engines.json`, `07_sqlite_math.json`), type-aware numeric/multiset comparison, enumerated `skip_reason` checks, and `scripts/acceptance-baseline.json`.
  - Added real-binary native CLI integration & red-team suite (`scripts/test_cli_native.py`, 87 scenarios per platform) and real MoonBit native C I/O bridge fault-injection harness (`tests/native/`, `scripts/test_io_bridge.py`: 15 Windows + 16 POSIX fault scenarios).
  - Added deterministic PRQL 0.13 formatter idempotence & compile-equivalence fuzzer (`scripts/fuzz_format.py`, 1,000 cases in CI / 10,000 local cases), reproducible CLI & in-process benchmark suite vs `prqlc 0.13.14` (`scripts/benchmark.py`, `docs/benchmarks.md`), one-command fail-closed acceptance runner (`scripts/run_acceptance.py`), security policy (`SECURITY.md`), and contest acceptance evidence report (`docs/contest-acceptance.md`).
  - Added hash-locked toolchain installer (`scripts/toolchain-lock.json`, `scripts/install_toolchain.py`), reusable verification workflow (`.github/workflows/verify-reusable.yml`) shared across CI, Release, and Pages, and run-bound release draft staging/approval verification (`scripts/publish_release.py`).

### Changed

- **Pure Same-Package Modularization (Zero `.mbti` Diff, 719/719 Byte-for-Byte Corpus Parity)**:
  - Split `sql/anchor.mbt` (16,341 lines) into 10 cohesive files (`anchor.mbt`, `anchor_{analysis,sources,rank,pipeline,materialize,projection,setop,multiset,loop}.mbt`).
  - Split `semantic/resolver.mbt` (10,852 lines) into 9 cohesive files (`resolver.mbt`, `resolver_{env,types,callable,pipeline,window,setop,expr,builtin}.mbt`).
  - Split `sql/expr.mbt` (8,975 lines) into 10 cohesive files (`expr.mbt`, `expr_{analysis,literal,operator,cast,builtin,math,text,window,pagination}.mbt`).

### Fixed

- **Dual-Layer Expression & IR Depth Hardening**: Added paired depth guards on right-associative `Pow` (`**`), unary, parenthesized, interpolated, and type expressions, plus iterative `O(N)` non-recursive AST/RQ height & traversal step budgets (including expressionless transforms and literal-only `SString`/`FString` fragments) without rebalancing left-associative `+`.
- **Temporal & Diagnostic Precision**: Unified `validate_literal_for_dialect` across normal and `validate_only` (`rank`/pruned `derive`) paths; added structured Oracle timestamp normalization (missing seconds + colonless offsets, year `0000`, `-12:59..+14:00` TZ bounds, 9-digit fractional & interval bounds); preserved `RecursionDetected`/`ExpansionStepsExceeded` inside `resolve_read_file`; avoided double step-charging on imported bindings at the end of scalar alias chains; normalized `SemanticError::render` spans; fixed ClickHouse `s"{{min_x:Int64}}"` hint and dynamic Web Studio default limit labels.

## [0.2.0] - 2026-12-15

### Added

- **E. Duplicate Output Aliases by Default**: `select` and `aggregate` accept repeated output aliases (`select { z = id, z = amount }` emits `id AS _expr_0, amount AS z`, with downstream `z` resolving to the last binding), deduplicate repeated unaliased same-source column selections (`select { id, id }`), and demote shadowed earlier aliases on wildcard expansion (`select { id = amount, * }`). Inline table duplicate columns (`from [{ a = 1, a = 2 }]`) remain rejected with `duplicate_column`.
- **F. `from_text` (`format:csv` and `format:json`)**: Added zero-dependency RFC 4180 CSV (leading UTF-8 BOM stripping, `\r\n`/`\n`/`\r` newlines, quoted fields, skipped blank lines, header-only 0-row tables, expansion-step budget checks) and `moonbitlang/core/json`-backed JSON (`[{...}]` with standard lexicographical column order and `{"columns": [...], "data": [...]}` with empty `data` support) in `semantic/from_text.mbt`, supporting top-level, piped (`"..." | from_text`), `let`/`into`, `join`, and set-operation relations, plus 0-row literal lowering across all 7 SQL targets (`WHERE FALSE`, MySQL `FROM DUAL WHERE FALSE`, BigQuery `LIMIT 0`).
- **I. Function Parameter Type Annotation Checking & Higher-Order Function Calls**: Enforced parameter type checking for `<int>`, `<float>`, `<text>`, `<bool>`, `<date>`, `<time>`, `<timestamp>`, `<array>`, `<relation>`, `<func>`, and `<range>` (including `std.`-prefixed built-in names) across positional, named, default, and piped arguments, with frame-column shadowing awareness, inline-table compatibility for `<relation>` and `<array>`, and higher-order function parameter invocation (`let apply = g <func> x -> g x`).
- **J. SQLite Temporal Lowering (`DATE` / `TIME` / `DATETIME`)**: `sql.sqlite` now lowers `@date`, `@time`, and `@timestamp` literals to `DATE(...)`, `TIME(...)`, and `DATETIME(...)` with normalization of lowercase `t`/`z` and colonless offsets (`+0800` -> `+08:00`) so SQLite 3 normalizes timezone-offset timestamps to UTC (`@2026-12-08T09:00:00+08:00` -> `'2026-12-08 01:00:00'`).
- **C. Open-Wildcard Partitioned `take` & Window CTE Lowering (`_mp_expr_*` Isolation)**: Single-wildcard open-`*` partitioned `take`, post-window `filter`, nested windows, and `group` overwrites now lower cleanly across CTEs on all 7 dialects while preserving PostgreSQL `DISTINCT ON` and direct DuckDB/BigQuery `QUALIFY` paths. Helper and computed columns projected alongside `*` inside open CTEs use an isolated `_mp_expr_*` internal namespace (restoring logical aliases in the outer `SELECT`) so unreferenced base-table columns (including `_expr_0`/`_expr_1`) cannot silently shadow outer `WHERE`/`ORDER BY`/`derive` references; unsafe multi-wildcard splits and open-wildcard set operations/loops over hidden-column CTEs are rejected with `unsupported_feature`.
- **I. `type` Declarations, Module `import`, and Higher-Order Type Checking**: Added PRQL 0.13 `type` declarations (named, closed/open tuple, array/relation, and function types with memoized resolution, fail-closed step-budgeted compatibility checks, and 256-byte bounded type diagnostics) and module `import` statements (`std.*` imports, aliases, re-exports, forward imports, cycle interception, and conflict checks), plus structural tuple/function-signature parameter validation (covering `std.*` transforms, casts, and builtins) and function return-type annotation validation (purely additive `syntax/pkg.generated.mbti` update).
- **G. Complete 13 `prqlc 0.13.14` SQL Targets + `sql.any` Target Selection**:
  - Added `@sql.Dialect` variants `Ansi`, `Mssql`, `Snowflake`, `Redshift`, `Glaredb`, and `Oracle` alongside `@sql.parse_target_option` for the `sql.any` wildcard (13 concrete SQL dialects + `sql.any` across `semantic`, `sql`, `cli`, `cmd/studio`, Web Studio, and `testdata/oracle/04_dialects_matrix.json`).
  - Added structured `SqlPagination` (`TOP (N)` / `TOP (@n)` with compound-CTE wrapping, `OFFSET ... ROWS FETCH FIRST/NEXT ... ROWS ONLY`, MSSQL unsorted `ORDER BY (SELECT NULL)`, Snowflake `LIMIT NULL OFFSET M`), 3-valued `Scalar`/`Predicate` boolean separation for `sql.mssql` and `sql.oracle` (with NULL-preserving `std.any`/`std.every` and synced multi-eval ref counting), dialect-aware recursive CTE headers (`WITH` vs `WITH RECURSIVE` + explicit column lists), capability-driven `QUALIFY` (Snowflake) and window `ORDER BY`/frame guards, and Oracle `FROM DUAL` / no-`AS` table aliases / mixed `TableWildcard`.
  - **Public API Compatibility Note (`v0.2.0`)**: Adding 6 constructors to the `pub(all) enum @sql.Dialect` (`sql/pkg.generated.mbti`) is a source-breaking change for downstream callers performing exhaustive `match` over `@sql.Dialect` without a wildcard arm; this change is queued for the next minor (`v0.2.0`) release.
- **M2C. Final PRQL 0.13 Language & Stdlib Compatibility + Opt-In Strict Policies** (strictly additive `.mbti` additions across `semantic`, `sql`, and root `moonprql`):
  - **Additive Policy APIs**: Added `SemanticPolicy` (`strict_duplicate_aliases`, `strict_return_types`, `first_last_explicit_frames`), `ResolveOptions`, `resolve_with_options`, `resolve_program_with_options`, `SqliteProfile` (`Minimal`, `MathExtensions`, `MathAndRegexp`), `IntersectMode` (`Upstream`, `BagAll`), `SqlPolicy` (`reject_format_specifiers`, `sqlite_profile`, `intersect_mode`), `compile_query_with_policy`, `inspect_query_plan_with_policy`, `compile_with_policy`, and `inspect_sql_plan_with_policy`.
  - **Partial Application, `from rel` / `from x = rel`, & Return-Type Propagation**: Unified internal callables for chained positional and named partial application across user closures, `std` builtins, casts, and transforms (with HOF partial signature slicing and full `func ... -> ...` diagnostics), saturated return-type propagation (`g (f id)`), opt-in `strict_return_types`, and piped `from rel` / `from x = rel` frame re-aliasing.
  - **Nested Ranking Operands & Post-`group` Sort Clearing**: Enabled nested window/aggregate operands for `std.rank`, `std.rank_dense`, and `std.row_number` with `Planner.rank_exec_deps` retaining execution dependencies of live `rank`/`rank_dense` outputs across CTE splits while keeping dropped outputs, `row_number` operands, and lineage clean; exiting top-level `group` clears outer ordering (sealing preceding `sort | take N` into a CTE while preserving enclosing `window (group ...)` sorts).
  - **`std.math.*` & `std.read_*` Expansion**: Added `std.math.{cos, sin, tan, acos, asin, atan, degrees, radians, pi, log}` across all 13 SQL dialects (with dialect-native `PI()`/`ACOS(-1)`/`LOG`/`DEGREES`/`RADIANS` lowering, BigQuery `ACOS(-1)` compatibility, and MSSQL `CAST(... AS FLOAT)` precision preservation), structured `std.read_csv` and `std.read_parquet` on `sql.duckdb`, `sql.clickhouse`, `sql.glaredb`, and `sql.generic` (with DuckDB-only parquet options `binary_as_string`, `file_row_number`, `hive_partitioning`, `union_by_name`), and structured `std.read_json` on `sql.duckdb`, `sql.clickhouse`, and `sql.generic`.
  - **Calendar, Time, and TZ Validation**: Added lexical proleptic Gregorian date (`0000..9999`), time bounds, fractional-without-seconds (`@12:30.5`), and TZ offset (`±23:59`) validation, plus SQLite Layer-2 `±14:59` offset and hand-constructed RQ re-validation.
  - **Oracle Expected-Runtime-Error Mode**: Extended `scripts/oracle_diff.py` with `expected_sqlite_error` dual-execution verification (validating matching SQLite runtime overflow behavior between MoonPRQL and `prqlc 0.13.14`), bringing the Oracle suite to 532 passing cases.

### Changed

- **M2C Default Behavior Alignments (Migration Notes)**:
  - **Post-`group` sort clearing**: Exiting a top-level `group` now clears outer ordering (matching `prqlc 0.13.14`); add an explicit trailing `sort` after `group` if deterministic output order is required.
  - **`first` / `last` default frames**: `std.first` and `std.last` now omit explicit window frames by default to match `prqlc 0.13.14` (on `sql.redshift`, ordered unframed `first` emits `ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` and ordered unframed `last` returns `unsupported_feature`); opt into `SemanticPolicy.first_last_explicit_frames = true` to retain pre-M2C explicit frame copying.
  - **`intersect` multiplicity**: `SqlPolicy::default()` now uses `IntersectMode::Upstream` (positional equi-`INNER JOIN` on SQLite/DuckDB/MSSQL matching upstream `std.intersect`); opt into `IntersectMode::BagAll` to retain pre-M2C `INTERSECT ALL` bag multiplicity.
  - **SQLite math extensions profile**: `SqlPolicy::default()` now uses `SqliteProfile::MathExtensions` (allowing `FLOOR`/`CEIL`/`POWER`/`SQRT`/`LN`/`LOG10`/`EXP`/trig/`PI`/`LOG` to compile on `sql.sqlite`); opt into `SqliteProfile::Minimal` to reject optional SQLite math extensions at compile time, or `SqliteProfile::MathAndRegexp` to additionally emit `REGEXP`.
  - **`:fmt` interpolation specifiers**: `:fmt` suffixes in `f"..."` and `s"..."` are now ignored by default (matching `prqlc 0.13.14`); opt into `SqlPolicy.reject_format_specifiers = true` for compile-time rejection.
  - **Temporal literal validation**: Invalid calendar dates, fractional times without `:SS`, and out-of-range TZ offsets now fail at lex time (`invalid_date_time`); SQLite temporal offsets outside `±14:59` fail with `unsupported_feature`.

## [0.1.2] - 2026-12-10

### Added

- **Complete `simdutf` & `mimalloc` MIT License Attribution & Cross-Platform Distribution Verification**:
  - Appended the verbatim `simdutf` MIT license notice (from the MoonBit toolchain's `CREDITS.md`) and Microsoft `mimalloc` MIT license notice (confirmed via `mi_malloc`/`mi_free`/`mimalloc` symbols in Linux and macOS native release executables) to [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE), fixed the Section 4 wording in `LICENSE` (`the License` -> `this License`), and added source provenance documentation pinned to `PRQL/prql@0.13.14`.
  - Added a visible bilingual `Apache-2.0 · NOTICE` footer in Web Studio (`examples/web-studio/index.html`, `i18n.js`, `styles.css`), synced `LICENSE` and `NOTICE` into `examples/web-studio/` during `scripts/build_web_studio.py`, and upgraded `scripts/package_cli.py`, `scripts/test_web_studio.py`, `scripts/release_audit.py`, `.github/workflows/pages.yml`, and `.github/workflows/release.yml` to enforce full verbatim license/disclaimer verification across all upstream components, binary linked-component scanning, byte-for-byte `LICENSE`/`NOTICE` equality, and same-SHA `verify-suite` gating (Ubuntu 3-target check/test, Web Studio, and clean-source Mooncakes package audit) before publishing releases.

### Changed

- Canonicalized `LICENSE` byte-for-byte against the Apache-2.0 text and documented the SQL keyword table's public sources. CLI packaging, the Mooncakes release audit, Studio, and Pages use the same active-toolchain `core/NOTICE` check and fail on missing, unreadable, empty, or incomplete attributions. The CLI release job also reports dynamic dependencies and embedded copyright strings.
- Tagged releases run the SHA-256-verified `prqlc 0.13.14` Oracle suite before publication. Oracle resolves the reference compiler from `--prqlc`, `PRQLC_BIN`, or `PATH` in that order and rejects an invalid configured path immediately.
- **PRQL 0.13 Compatibility Roadmap & Documentation Precision**:
  - Updated [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md), [`docs/dialects.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md), [`docs/architecture.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md), [`README.md`](https://github.com/YKDshaxing/moonprql/blob/main/README.md), [`README.zh-CN.md`](https://github.com/YKDshaxing/moonprql/blob/main/README.zh-CN.md), and the release notes template to clearly distinguish the verified `v0.1.1`/`v0.1.2` subset from MoonPRQL's final complete PRQL 0.13 compatibility target (including all remaining `prqlc 0.13.14` SQL targets and standard semantics, with zero public `.mbti` signature changes).
  - The remaining stages cover open-wildcard partitioned `take`, duplicate output aliases, CSV/JSON `from_text`, six SQL targets and `sql.any`, function type checking, and SQLite timezone normalization. The final checklist covers types and modules, dates and diagnostics, windows and sets, and numeric precision.

### Fixed

- A. Aggregate `sum` returns zero on empty or all-NULL inputs. Window `sum` preserves NULL results. Ordered aggregate windows, including both levels of `sum (min amount)`, default to the whole partition and preserve explicit frames.
- B. `rank`, `rank_dense`, and `row_number` accept a scalar operand and use the window order. `group` isolates its sort so an outer sort cannot change group ranks or supply the order for a partitioned `take`. Nested rank operands with window or aggregate calls remain tracked in the compatibility roadmap.
- D. Implicit queries, `let main`, and `into main` use the same module scope. A sole explicit relation compiles as the entry point, and collisions report a duplicate declaration. Nested lexical shadowing and `derive` column replacement remain supported.
- H. A single `prql` header may appear before other statements. `prql version:` validates Cargo version requirements against PRQL `0.13.14` and reports `invalid_header` for invalid or unsatisfied requirements.
- `fmt` chooses short string delimiters, including for raw strings nested inside interpolations. It also preserves quoted aliases such as `` `*` `` and keyword-named functions such as `` `into` ``.
- Within a `derive` tuple, a qualified read such as `t.x` makes the original input column visible to subsequent unqualified reads of `x`. The next stage starts with the replacement in its output frame.
- Non-aggregating `group` pipelines keep original partition keys available to explicit projections. An open wildcard output also includes same-named columns derived inside the group.
- Consecutive compatible `take` slices share a single limit and offset. Anonymous expressions receive `_expr_N` names when projected through a CTE.
- Multi-piece `f"..."` interpolation and `std.concat` use `CONCAT` on six targets and `||` on SQLite. DuckDB keeps the surrounding text when an interpolated value is `NULL`.
- The CLI help explains that `fmt` uses LF outside string literals and preserves their embedded newlines. Embedded newlines in literals and raw SQL can still appear with `--compact`.

## [0.1.1] - 2026-12-08

### Added

- **Apache-2.0 Section 4(d) `NOTICE` Compliance Across All Distributions**:
  - Added repository-root [`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) reproducing upstream `moonbitlang/core` (International Digital Economy Academy and third-party components) as well as MoonBit native runtime and `libbacktrace` attribution notices.
  - Updated `scripts/package_cli.py`, `.github/workflows/release.yml`, `scripts/build_web_studio.py`, `.github/workflows/pages.yml`, `scripts/test_web_studio.py`, and `scripts/release_audit.py` so every CLI release archive, Mooncakes package, Web Studio JS ESM bundle (`dist/moonprql_studio.js`), and GitHub Pages deployment bundles and enforces `NOTICE` + `LICENSE` preservation.
- **Bilingual Web Studio Redesign & Productivity Features**:
  - Redesigned `examples/web-studio` UI with instant **中文 / EN** language switching, zero-backend `#s=` shareable URLs, keyboard shortcuts (`Ctrl/Cmd+Enter`, `Alt/Option+Shift+F`), and `.sql` / `.svg` / `.json` exports, deployed to GitHub Pages.

### Fixed

- **MoonBit `v1.0.0-rc2` Native Compatibility**: Replaced pattern destructuring on `@utf8.Malformed(_)` in `cmd/moonprql/main.mbt` so `moon check --frozen --deny-warn --target native` passes cleanly on both `moonc v1.0.0-rc1` and `v1.0.0-rc2`.

## [0.1.0] - 2026-12-07

### Added

- **Frontend (`syntax`)**: Lexer and parser for the implemented PRQL 0.13 syntax with UTF-8 byte spans, caret-annotated diagnostics, deterministic PL AST JSON output, `ParseLimits` resource guardrails, and an idempotent comment-preserving formatter (`format`).
- **Semantic Analyzer & RQ IR (`semantic`, `rq`)**: Lexical scoping, `let` scalar/CTE/function expansion with cycle & expansion-step protection (`CompileLimits`), relational frame tracking, `std.*` standard library builtins, and deterministic RQ IR JSON serialization.
- **Anchor CTE Planner & Multi-Dialect SQL Backend (`sql`)**: Automatic Anchor-split CTE materialization, SQL plan inspection (`inspect_query_plan` / `inspect_sql_plan`), and dialect-safe code generation for 7 SQL dialects (`sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`, `sql.duckdb`, `sql.clickhouse`, `sql.bigquery`), including identifier/string escaping hardened against dialect-specific quoting and session-mode pitfalls.
- **Static Column Lineage Analyzer (`lineage`)**: Output column, source table, dependency role, transform tag, `$param`, and opaque `s-string` lineage graph extraction with deterministic JSON serialization.
- **Native CLI (`cli`, `cmd/moonprql`)**: Pure three-target CLI dispatcher plus zero-dependency native executable with `compile`, `parse`, `resolve`, `lineage`, `fmt` (atomic write with optimistic conflict detection), `targets`, `version`, and `--error-format json` NDJSON diagnostics.
- **Offline Web Studio (`cmd/studio`, `examples/web-studio`)**: MoonBit JS ESM studio engine and zero-CDN browser workbench featuring live SQL compilation across all 7 dialects, CTE plan inspector, column lineage SVG graph, canonical PRQL formatter, and Module Web Worker execution.
- **Dual-Execution Differential Oracle & Release Engineering**:
  - 210+ real SQLite 3 dual-execution differential test cases against official `prqlc 0.13.14`, plus 7-dialect compile matrix, shared negative diagnostics, and defensive guardrail suites (`scripts/oracle_diff.py`, `testdata/oracle/`, `testdata/sqlite_datasets/schema.sql`).
  - Reproducible release CLI build & packaging scripts (`scripts/build_cli.py`, `scripts/package_cli.py`) generating normalized `.zip` / `.tar.gz` archives, `SHA256SUMS`, and `build-info.json`.
  - Clean-source `moon package` & isolated external consumer 3-target byte-determinism audit (`scripts/release_audit.py`).
  - Runnable examples (`examples/basic-compile`, `examples/lineage-audit`, `examples/analytics-suite`, `examples/web-studio`), bilingual README, technical `docs/`, and upgraded multi-platform GitHub Actions CI.
