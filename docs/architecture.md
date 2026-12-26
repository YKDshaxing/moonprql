# MoonPRQL Compiler Architecture

MoonPRQL follows the three-stage relational compiler architecture pioneered by PRQL (`PRQL Source -> PL AST -> RQ IR -> SQL`), implemented in pure zero-dependency MoonBit (`moonc >= 1.0.0-rc1`) across `wasm-gc`, `js`, and `native` targets.

---

## Compilation Pipeline

```text
PRQL Source (UTF-8)
  │
  ▼
1. syntax/       Lexer + Parser -> PL AST (UTF-8 byte Spans) + Idempotent Formatter
  │
  ▼
2. semantic/     Scope + let/Function Expansion + Relational Frame Resolver + std.*
  │              (+ optional closed SchemaCatalog as compile-time input)
  ▼
3. rq/           Database-Independent Relational Query IR (Query, Tables, Columns)
  ├──► lineage/  Static Output Column Lineage & Dependency Graph (QueryLineage)
  │
  ▼
4. sql/          Anchor-Split CTE Planner + 13-Dialect Safe SQL Code Generator
  │
  ├──► moonprql.mbt  Root Facade Package (YKDshaxing/moonprql)
  ├──► cli/          Pure 3-Target CLI Dispatcher + cmd/moonprql Native Executable
  └──► cmd/studio/   JS ESM Engine for Offline Web Studio (examples/web-studio)
```

---

## Package Layout

| Package | Targets | Responsibility |
|---|---|---|
| `syntax` | `wasm-gc`, `js`, `native` | Lexer, Pratt/pipeline parser for PRQL 0.13 syntax, UTF-8 byte `Span` & `position_at`, dual-layer expression depth guards, caret diagnostics, PL JSON serializer, and comment-preserving canonical formatter (`format`). |
| `rq` | `wasm-gc`, `js`, `native` | Database-independent Relational Query IR (`Query`, `TableDecl`, `TableRef`, `Relation`, `Transform`, `Compute`, `ColumnMeta`, `ColumnOrigin`), shared pure static analysis (`analysis.mbt`: 4-radix integer eval, `From(TableDecl)` inlining, validated `std.read_*` parsing, URI credential redaction, live `rank` nested-window dependency analysis), deterministic JSON serializer, and `CompileLimits`. |
| `semantic` | `wasm-gc`, `js`, `native` | Modular resolver (`resolver.mbt` + `resolver_{env,types,callable,pipeline,window,setop,expr,builtin}.mbt`, `from_text.mbt`, `frame.mbt`): lexical scope, module `import`, `type` declarations, `let` scalar/CTE/function expansion with chained partial application & HOF type checks, CSV/JSON `from_text`, `std.read_*`, `std.math.*`, `SemanticPolicy`, relational `Frame` tracking, PL -> RQ lowering, and optional closed `SchemaCatalog` validation/column-closure (`schema.mbt`). |
| `sql` | `wasm-gc`, `js`, `native` | Modular Anchor-split CTE planner (`anchor.mbt` + `anchor_{analysis,sources,rank,pipeline,materialize,projection,setop,multiset,loop}.mbt`), modular expression lowerer (`expr.mbt` + `expr_{analysis,literal,operator,cast,builtin,math,text,window,pagination}.mbt`), 13-dialect (+ `sql.any`) quoting/escaping/type-cast & `SqlPolicy` rules (`dialect.mbt`), SQL rendering (`codegen.mbt`), and CTE plan inspection (`plan_inspect.mbt`). |
| `lineage` | `wasm-gc`, `js`, `native` | Static dataflow analysis over `rq.Query`, producing `QueryLineage` (`analyzer.mbt`) plus additive `DetailedLineage`, `FileSourceInfo` (default URI credential redaction), and live `ExecutionDependency` (`detailed.mbt`). |
| `cli` | `wasm-gc`, `js`, `native` | Pure functional CLI argument parser (`args.mbt`, exposing `parse_extended_args` & legacy `parse_args`), command dispatcher (`dispatch.mbt`), NDJSON diagnostic formatting, and abstract `CliIo` boundary. |
| `.` (`moonprql.mbt`) | `wasm-gc`, `js`, `native` | Unified root public API re-exporting key types and top-level helpers (`compile*`, `format*`, `parse*`, `resolve*`, `lineage*`, `lineage_detailed*`, `inspect_query_dependencies`, `inspect_sql_plan*`, plus additive schema-aware variants `*_with_schema*` and `schema_catalog_from_json`). |
| `cmd/moonprql` | `native` | Thin native entrypoint binding `cli.run` to cross-platform C-IO (`io_bridge.c`) with strict UTF-8 validation, 1 MiB verify cap, and atomic file replacement for `fmt --write`. |
| `cmd/studio` | `js` | JS ESM bridge (`studio.mbt`, `options.mbt`, `presets.mbt`) powering the offline zero-CDN browser studio in `examples/web-studio` and the standalone zero-dependency JS/TS SDK in `js/`. |

---

## Schema-Aware Compilation (Closed Schema Catalog)

MoonPRQL accepts an optional *closed schema catalog* (`semantic/schema.mbt`) as a compile-time input. Supplying a catalog is optional: when no catalog is supplied, or when the catalog has no entry for a referenced table, that table keeps the historical OPEN wildcard (`*`) behavior. The schema-free path keeps the frozen Batch 1A 801 baseline (570 expected matches, 218 known failures, 13 unresolved) and its 218 failures, but it is not claimed to be byte-for-byte identical to every pre-Batch-1B output: the field-level stage-entry derive binding fixes schema-free queries whose explicit projection formed a closed relation (Compatibility-01), and Round 4 also fixes the pure schema-free open mixed query `from t | join u (t.id == u.k) | derive {own = t.amount * 2} | derive {own = 100, other = own + 1} | select {own, other}` (Round 2 `(100,101)`; Round 3/Round 4 `(100,19),(100,5)`). It is not a claim that every schema-free output is identical; unknown OPEN wildcard/LET-computed-export limits remain (see Compatibility-01 and Chapter 16 in `docs/semantic-contracts.md`).

The catalog is consumed by the real production pipeline — it is not a pre-processor or test-only SQL rewrite, and schema text is never concatenated into generated SQL:

```text
PRQL Source + optional SchemaCatalog
  -> syntax Parser (PL AST)
  -> semantic Resolver (schema lookup, Frame/CID/Source binding)
  -> rq Query (table_id / table_ref_id / column_id + origin)
  -> lineage / sql Anchor-Split Planner & Explicit Projection
  -> Dialect SQL
```

Core rules:

- **Closed tables**: if a table path is listed in the catalog, the entry is complete, ordered, and closed. Its columns are exactly the declared list in the declared order; `*` expands to those columns; `undefined_ident` is reported for any column not declared there. Resolution never guesses helper columns from `_expr_*` / `_mp_expr_*` names.
- **OPEN tables**: unlisted tables (including every table when the catalog is empty, and other tables when only some tables are listed) retain the existing OPEN wildcard semantics.
- **Structured paths**: a table path is an ordered list of segments, so `["shop", "orders"]` (two segments) is distinct from `["shop.orders"]` (one segment). Catalog lookups use a length-prefixed path encoding rather than delimiter concatenation.
- **Overwrite semantics and column identity**: overwriting a column (for example `derive {amount = amount * 2}`) emits an explicit projection (`amount * 2 AS amount`) instead of leaving a stale `*` binding. The original qualified source (`t.amount`) remains addressable until an explicit projection (`select`) closes that source; afterward a stale reference is `undefined_ident`. Same-group `derive` reads original sources and evaluates left-to-right.
- **Self-joins**: each table alias instantiates its own `table_ref_id` while sharing the same `table_id`; column ids and lineage remain distinct per alias.
- **Validation**: `SchemaCatalog::validate` / `validate_with_limits` and `SchemaCatalog::from_json` reject empty paths, empty path segments, empty column lists, zero-length column names, duplicate paths or duplicate columns, control characters (below `0x20` or `0x7F`), and enforce `SchemaLimits` (`max_tables=256`, `max_columns_per_table=1024`, `max_total_columns=8192`, `max_identifier_bytes=256`, `max_total_bytes=1_048_576`). Column names containing spaces (including a single space `" "`) are valid and are never trimmed. Schema failures use the semantic error code `invalid_schema`.

CLI exposure is `--schema-json <JSON>` on `compile`, `plan`, `resolve`, and `lineage` (see [`cli.md`](cli.md)).

### Batch 1B Round 2: column binding, scope, and schema integrity

#### Stage-entry derive binding

`apply_derive` snapshots the stage-entry Single column names when the frame is closed. Within one `derive` tuple:

- **Rule A** — a field that already exists at stage entry reads its stage-entry value for every RHS in that tuple, regardless of whether it was a table column or computed by an earlier stage;
- **Rule B** — a brand-new name introduced in the tuple can be referenced by later RHS in the same tuple (for example `derive {a = amount + 1, b = a * 2}`);
- **Rule C** — the next pipeline stage reads the tuple's result;
- **Rule D** — the qualified original source (`t.amount`) remains addressable after an overwrite;
- **Rule E** — an explicit `select` narrows scope, so a later stale `t.amount` is `undefined_ident`.

Inline (`from t | derive ... | derive ...`) and LET (`let q = (from t | derive ...) | from q | derive ...`) compile through the same stage-entry rule. `rq.Query` keeps the stage-entry computed column as a distinct CID: RHS expressions of the overwriting tuple reference that CID, while the new constant/computed column does not inherit the old source. Lineage follows the CID graph, so `other = amount + 1` reports the original `t.amount` source while a new constant `amount` has no sources.

#### Unified unqualified candidate adjudication across JOINs

Unqualified lookups in `select`, `derive`, `filter`, `sort`, `aggregate`, `group`, windows, JOIN conditions, `this`/`that`, user-function arguments, and `let` re-instantiation all funnel through `lookup_unqualified_columns` in `semantic/resolver_env.mbt`. Each column carries the scope inputs active when it was created (recorded as `table_ref_id`s plus wildcard CIDs); a known-closed table/ref set tracks relations whose columns are fully declared:

- Known unique physical source + another OPEN relation that may share the column → `ambiguous_column`;
- Two known sources both containing the column → `ambiguous_column`;
- One CLOSED relation explicitly omitting the column + one OPEN relation → the unique wildcard may be materialized;
- Two unknown OPEN relations → preserved multi-wildcard ambiguity;
- Explicit qualified access `t.amount` / `u.amount` is always legal and binds to that instance; a known table missing the column is `undefined_ident`;
- Explicit logic (`derive {chosen = t.amount}`, `derive {amount = 7}`) is never misreported as ambiguous. A name introduced *within* the same joined relation is distinct from a field that already belonged to the left output before the JOIN (MR-J07); the latter remains ambiguous when the right side is open;
- Candidate equivalence is per source instance (`table_ref_id` / wildcard CID / materialized source CID), never by `table_id`, table path, or column name; self-join aliases `a=t` and `b=t` are distinct instances;
- An unrelated catalog does not change behavior;
- The schema-aware adjudication activates only when at least one visible source is schema-known (or derived from a known-closed relation); schema-free queries keep the historical precedence rules, and an empty catalog is equivalent to no schema.

#### Strict schema JSON object protocol

`SchemaCatalog::from_json` runs a bounded raw-JSON pre-scan (`schema.mbt`) before `@json.parse`:

- object members are decoded (handling string boundaries, escapes, and `\uXXXX`) and compared as decoded keys; duplicate keys at any object depth (`tables`, `path`, `columns`, or any unknown key) are rejected with `duplicate key \`...\``, even when the later value would be valid and silently overwrite the earlier one;
- raw input size (default `max_total_bytes = 1_048_576`) and nesting depth (`SCHEMA_JSON_MAX_DEPTH = 64`) are bounded before parsing; the scanner has no regex/split fallback and never relies on a map having already collapsed duplicates;
- values are still parsed by `@json.parse` and validated structurally; failures keep the `invalid_schema` diagnostic code.

Internally, schema parsing returns `SchemaError` (`code_str() == "invalid_schema"`). To preserve the public `SemanticErrorCode` member set, `SemanticErrorCode::InvalidSchema` is not introduced: compile/resolve/lineage/plan schema-aware APIs surface invalid catalogs as `SemanticError` with code `invalid_argument` and a message prefixed `invalid_schema:`, while the CLI maps them to exit `2`.

#### Public API compatibility

The Round 1 preview additions `cli::ExtendedCommand::Schema` and `semantic::SemanticErrorCode::InvalidSchema` were removed to restore source-compatible exhaustive matches for pre-existing callers:

- `ExtendedCommand` again has only `Legacy`, `Plan`, `LineageDetailed`; `parse_args` and `parse_extended_args` keep their original signatures. Schema-aware parsing is available through the additive `parse_extended_args_with_schema` returning `ExtendedParsedArgsWithSchema { command, settings, error_format, schema }`.
- `parse_extended_args` rejects `--schema-json` with `invalid_argument` and a hint pointing to `parse_extended_args_with_schema`.
- `SemanticErrorCode` again has its original 25 members; root-level schema catalog parsing uses the additive `SchemaError` alias (`@moonprql.SchemaError`) returned by `schema_catalog_from_json`.
- A minimal downstream probe that exhaustively matches the HEAD enum members and constructs the old `ResolveOptions`/`SemanticPolicy`/`Frame` literals compiles with 0 errors.

### Batch 1B Round 3: field binding provenance and deterministic propagation

Round 2's frame-level closedness and scope-input lists were not sufficient once a JOIN or LET exported a relation: `select {*}` pass-through and LET re-instantiation could erase the visible wildcard candidates, and `derive` could let a newly created constant shadow the stage-entry computed field. Round 3 replaces that state with private field-level binding provenance in `semantic/binding.mbt`, `semantic/resolver*.mbt`:

- **Binding provenance** — `BindingProvenance = PhysicalSource | UserBinding | ExportedBinding | WildcardSource`. Each resolved column CID stores a `FieldBinding { provenance, schema_backed, resolved_origins }` in `Resolver.field_bindings`. A physical table column is `PhysicalSource`; an explicit `derive`/`select` alias/aggregate/set-op result is `UserBinding`; a column imported from a LET-exported relation is `ExportedBinding`; an OPEN wildcard is `WildcardSource`.
- **Wildcard origin identity** — every wildcard source instance gets a fresh `origin_id` from `Resolver.next_origin_id` (lazily registered in `wildcard_binding_origins`), not a `table_ref_id` or `table_id`. The same table exported and instantiated twice therefore has distinct origins; `tref_wildcard_origins` records the visible wildcard origins of a table ref for later physical-column materialization.
- **Relation export/import contract** — `RelationExport { slots: Array[ExportSlot], wildcard_group_count }` with `ExportSlot = ExportSingle(resolved_groups, schema_backed, provenance) | ExportWildcard(group)` is stored per table declaration in `relation_exports`. LET, nested pipelines, and function-call relation results produce an export; `instantiate_table_ref` allocates a new origin for every group on every import, maps Single slots to `ExportedBinding` with remapped origins, and registers Wildcard slots with fresh origins. No frame or compile shares mutable provenance state.
- **SELECT pass-through** — `apply_select` keeps the original CID and binding for `ColumnRef`/`*` pass-through columns, derives `UserBinding` (with the input frame's origins) for aliases, non-column expressions, and anonymous columns, and never lets `select {*}` erase the visible wildcard origins. `select` exclusion (`apply_select_exclude`) preserves the frame's exclusion path. When duplicate names arise across an export, `demote_conflicting_select_cols` only skips demotion for two `TableColumn` origins with the same `(table_id, table_ref_id)` (`same_table_ref_source`), so an explicit repeated-name LET export remains ambiguous instead of being hidden as an anonymous duplicate.
- **Partial-schema conservative adjudication** — `lookup_unqualified_columns` and `lookup_qualified_with_schema` combine the binding with the frame: more than one Single candidate is `ambiguous_column`; a unique Single is accepted only when its `resolved_origins` cover every visible wildcard origin whenever any visible column has `schema_backed == true` (schema evidence). Explicit qualification materializes the exact physical column and records its table ref's wildcard origin; an unrelated or empty catalog provides no schema evidence and cannot pollute resolution. Explicit disambiguation removes the named candidates, and a following JOIN that adds a fresh wildcard origin makes the name ambiguous again.
- **Field-level derive stage entry** — `apply_derive` takes an `eval_frame` snapshot and an `entry_single_names` set, not `state.frame.is_closed()`. Every new field is bound as `UserBinding` of the eval frame; an RHS name is kept from the stage-entry frame when it was a Single at stage entry (`stage_entry_existing`), while a new local alias in the same tuple stays resolvable (`open_group_keys`). The overwritten field's stage-entry value remains the RHS dependency in RQ, the new constant/computed field has no inherited sources, and the next stage reads the new field. This also fixes schema-free queries whose explicit projection formed a closed relation while leaving unknown OPEN wildcard overwrite limits conservative.
- **No global state** — provenance lives on the per-compilation `Resolver`, uses bounded maps keyed by CID/table/ref IDs, and is rebuilt for each independent compile; earlier `column_scope_inputs`, known-closed table/ref sets, and frame-input tracking were removed.

Evidence: `scripts/test_sqlite_schema_identity.py` now includes the Round 3 permanent suites (`r3-join-provenance` 219 cases, `r3-mixed-matrix` 360, `r3-mixed-schema-cross` 360, `r3-metamorphic` 12, `r3-multientry` 60, `r3-stress` 4, `r3-compat-no-schema` 2, `r3-selfproof` 3, `r3-integrity` 3; total 1023) as well as the preserved Round 2 376 regressions and all historical Channel C checks.

### Batch 1B Round 4: stage-entry authority and qualified source lifetime

Round 4 fixes two interface-level root causes with one field-level model, without changing public APIs, `.mbti` interfaces, or any frozen Batch 1A file:

- **Stage-entry authority (`Blocking-01`)** — `apply_derive` captures a per-stage `DeriveStage { entry_bindings, wildcard_refs }` once from the stage-entry frame before evaluating any item of the `derive` tuple. `lookup_derive_input` applies fixed priority: an already determined entry binding (`schema_backed` or `UserBinding`) is returned directly regardless of its `Computed` origin; entry ambiguity is preserved; a new alias in the same tuple may chain to earlier items; only an undetermined OPEN entry falls back to legacy wildcard materialization (`origin_for_wildcard` / `lookup_materialized_wildcard_column`). A new constant/computed overwrite must not re-interpret the stage-entry computed field as the newly written value. The stage state is restored on exit for nested/exception-safe paths.
- **Qualified source lifetime (`Blocking-02`)** — `Resolver.source_scopes` records per table-ref the relation instance's `SourceSlot`s (`SourceField(name, cid)` / `SourceWildcard(origin)`). `instantiate_table_ref` registers them per instantiation (and re-registers a LET relation fresh for every import), so `q.*` / `q.col` resolves through the relation instance rather than the current frame name table. Overwriting an ordinary name does not destroy still-valid qualified source slots; a transparent projection (`select {*}` / `select {alias.*}` whose projection slots are identical) preserves them, while a real narrowing/rename/exclusion/overwrite projection (`select {id}`, `select !{amount}`, `select {*, amount=100}`, `select {amount=id}`) removes the source slots that no longer survive and never revives excluded/renamed old sources. An explicit unqualified/aliased/anonymous projection clears stale relation-instance qualifiers (preserving the historical Round 2/3 stale qualified-source diagnostics), while a qualified or wildcard source-preserving projection retains its still-present source slots; `select {*, amount=100}` remains non-transparent. `columns_for_alias_with_schema` and qualified lookup read `source_scopes`; `projected_schema_trefs` and the coarse `mark_schema_sources_projected` flag are removed. Qualified `q.*` and explicit `q.col` agree; duplicate/ambiguous names and partial-OPEN ambiguity remain protected.
- **Compatibility** — Schema-free open mixed computed fields now follow stage-entry authority for determined user computed bindings (`(100,19),(100,5)`), while undetermined OPEN wildcard physical behavior keeps its historical conservative fallback. Unknown OPEN wildcard + LET computed export (`S0/S2` L02 `select {q.*}` duplicate-column shape) is not claimed fixed and remains documented as a limitation.

Evidence: the permanent Round 4 suite (`--round4-only`, `round4_permanent_regressions`) executes 551 checks: `r4-stage-authority` 349 (256-case mandatory matrix D2/D3 × T01..T04 × C01..C08 × S1/S3 × DIRECT/STAR with independent Python oracles, plus extra T05..T08/C09..C12/T09/T10, S0..S5, LEFT/duplicate/EMPTY/mirror), `r4-qualified-lifecycle` 53 (L01..L18, P01..P12, Q01..Q08), `r4-metamorphic` 48 (MR-A01..MR-A16), `r4-multientry` 55 (5 entries × success/error cases), `r4-selfproof` 12 (FI-R4-01..12 through real comparators, simulated injections excluded from real-DB counts), `r4-extra-probes` 21 (12 Stage 9 direction probes + fixed-seed seed=20261126 bounded differential), `r4-compat` 2, and `r4-integrity` 11 (9 negative integrity mutations + positive control + final audit). On the Round 4 CLI: 551/551 passed, real-DB SQL checks 484/484, 0 harness/integrity errors. On the preserved Round 3 CLI (`--round4-only --report _build/r4-r3-cli-control.json`): 291/551 passed, **260 failed**, 0 harness errors, including `(100,90,91)/(100,20,21)` Blocking-01 wrong values and lost-LET-column Blocking-02 failures.

### Batch 1B Round 5A: unified relation scope and per-slot source lifetime

Round 5A removes the Round 4 `source_scopes`/before-after diff and global name-based exclusion path, replacing it with one private relation-scope model in `semantic/source_scope.mbt`. Round 5A Round 2 (next subsection) moved that scope out of a resolver arena into `PipelineState` and removed the shared untyped key maps; the bullets below describe the final state.

- **Separated identities** — physical `TableId`, physical instantiation `TableRefId`, value identity `ColumnId`, private nominal logical qualifier `QualifierId` (`priv struct QualifierId { raw : Int32 }`, allocated by `Resolver.next_qualifier_id`), ordered export slot index (`SlotId`), and source slot (`SourceSlot`). `QualifierBinding { id, alias_name, original : Array[SourceSlot], allowed : Array[Int32], state }` stores immutable exported slots, the persistent allowed subset, and `Active`/`Retired` state; it stores no `table_id`/`table_ref_id`. `QualifierId` is never written into `FrameInput.table_ref_id`, `TableRef.id`, or `TableColumn.table_ref_id`, and is never stored in a map shared with physical IDs.
- **Scope owned by pipeline state** — `RelationScope { qualifiers, visible }` is a value held by `PipelineState.scope` (and passed to lookups explicitly), copied on write; child, sibling and nested scopes never mutate a parent or the caller. `Resolver` keeps only the global qualifier-ID allocator and immutable metadata.
- **Per-slot positive projection** — `apply_select` records per-item `held` slots (only from `*`, `this.*`, `alias.*`, or explicit qualified columns) and `blocked_names` (unqualified/aliased/computed projections per the preserved historical stale-source contract), then updates each active binding's `allowed` to `allowed ∩ held` minus blocked names; empty becomes `Retired`. Unrelated `extra = 1`, same-source dedup, and partial retention never collapse other sources; same-name `select {*, amount=100}` / `{t.*, amount=100}` still closes stale slots (R4-P12/P12B).
- **Resolved negative actions** — `apply_select_exclude` records `ExcludeAlias(alias)`, `ExcludeQualified(alias, cid)`, or `ExcludeUnqualified(cid)` from the visible target columns and applies them to managed bindings. Cross-instance same-name exclusion no longer removes another instance (`!{u.amount}` leaves `t.amount`; `!{u.*}` retires only `u`), `!{u.k}` removes only `u.k`, and deleted/retired sources never revive on later derive/transparent select (`derive {amount=100} | select !{u.*}` rejects `u.amount`/`u.*`).
- **Unified qualified view** — `effective_qualified_columns(frame, scope, alias)` and the single-qualifier `effective_qualifier_columns(frame, scope, q)` render active allowed slots in original export order plus uniquely owned visible qualified columns; retired bindings expose only visible immediate qualified columns and are skipped when an active same-alias binding exists. `lookup_qualified_with_schema` and `columns_for_alias_with_schema` consume this single view, removing the former second-pass fallback; schema-evidence ambiguity checks are retained.
- **Isolation and lifetime transitions** — `create_physical_relation_scope` registers a fresh qualifier per physical instance (FROM/JOIN/LET); scope reconciliation (`reconcile_scope`) after each frame transition removes fully exited qualifiers and keeps only still-visible owners, while partially invalidated bindings keep their remaining slots. Alias reuse (`join u = v/w`) allocates a new qualifier without polluting the old alias.
- **5B hand-off** — `bind_current_relation_as_alias(alias, columns)` and `register_output_qualifier(alias, columns)` build fresh logical qualifiers from current output CIDs without a new TableRef/CTE; `Resolver::re_alias_piped_state` in `semantic/resolver_callable.mbt` uses `register_output_qualifier` and supports re-aliasing at most one open wildcard (multiple open wildcards are rejected with `invalid_transform`), never restores lost fields and never inherits old qualifiers. RI-04..07 remain deferred 5B work recorded only by `--round5b-characterization` and the separate `--round5a-r2-only` characterization block.
- **Public observability limits** — `QualifierId` values, `RelationScope` bindings, `allowed`/`visible` ownership and `SourceSlot` metadata are private and are not emitted by `resolve --json`, `lineage --json` or `--detailed --json`; RQ terminal output CIDs are reachable only through terminal `select`/`compute` transforms; shared column/wildcard expansion nodes can be reused, and `detailed_lineage.execution_dependencies` is currently empty for these queries. Validation covers what the public interfaces emit and does not claim direct observation of those internal structures.

Evidence: the permanent Round 5A suite (`--round5a-only`, `round5a_permanent_regressions`) executes 519 checks: `r5a-instance-isolation` 14, `r5a-partial-retention` 28, `r5a-hidden-lifetime` 17, `r5a-qualified-consistency` 12, `r5a-model-core` 70 (54 single-table + 16 cross-instance), `r5a-model-composed` 256 (seeded Python business-state model), `r5a-metamorphic` 28, `r5a-selfproof` 17 (simulated only), `r5a-multientry` 30 (6 queries × 5 CLI entries), `r5a-extra-exploratory` 27 (Stage 13 including 24-column wide schema), and `r5a-integrity` 20 (positive control + 19 rejected mutations). On the final Round 5A CLI (SHA256 `3019e44ef7afaf15e4ddbab5eace4c2d1b672594174c85c0d91d2355a38afa8c`): 519/519 passed, 373 real-DB executions, 17 simulated injections, 0 harness errors. Preserved checks also pass: 801 baseline 570/218/13 (original and R5A CLI), FI 67, RI 51, helper isolation, Round 3 1023/1023, Round 4 551/551, and full report `all_ok=true` (640 matrix, 320 downstream, 64 mid, 204 B03 clearing, 131 extra). Historical negative controls: Round 4 CLI 389/519 passed (130 real failures) and Round 3 CLI 351/519 passed (168 failures), both 0 harness errors. Details and the Round 4 test-expectation record (Non-blocking-01) are in Chapter 17 of `docs/semantic-contracts.md`.

### Batch 1B Round 5A Round 3: frozen production scope and hardened verifiers

Round 5A Round 3 changes **no production scope or resolver logic** (nine resolver/from_text files had CRLF→LF line-ending normalization only, with identical normalized source SHA256). It hardens the acceptance verifier and adds white-box scope tests (`WB-R3-01..12`) plus `docs/semantic-contracts.md` Chapter 19:

- Two scope lifecycle facts are now explicitly pinned by white-box tests: `allowed`/`Retired` on a qualifier binding are *persistent qualified-slot permissions*, distinct from the frame's immediate visible owners (`visible` / `owner_for`); and `Frame::upsert_derived` replaces the first same-name `Single` and drops later same-name `Single` items, so `derive { amount = ... }` after a JOIN removes both `t.amount` and `u.amount` from immediate visibility while `effective_qualified_columns` still resolves them through persistent `allowed` CIDs.
- Verifier-side instance identity is built from independent declarations and RQ `from`/`join` introduction events into a frozen bijection (`build_instance_mapping` → `FrozenInstanceMapping`) keyed by `(full table path, table_id, table_ref_id)`, never inferred backward from terminal output origins. Uniform CID/node renumbering and cross-document-consistent alias renaming pass; instance swaps fail even when output names and SQLite values match.
- RQ JOIN/FILTER predicate *expression* comparison (AST with safe `==` symmetry, stage-availability and `visiting` cycle checks) is kept separate from predicate *source-set* checks. Detailed output graph, detailed predicate graph (with per-predicate allowed-source check) and summary↔graph cross-checks are separate obligations; execution dependencies use a focused public `verify_execution_dependencies` entry. Plain JOINs keep empty `execution_dependencies` (unlike the line above about other queries, nested-window `std.rank`/`std.rank_dense` DO emit `rank_nested_window` dependencies), while window lineage summaries use `relation_level`/`window_context` abstractions.
- The new permanent regression `R5A3-WILDCARD-01` (`wrap` re-alias + physical `JOIN u` + `select {x.*}`) locks in `t` as the wildcard source against historical R5A's `u` source pollution. Open-schema variants distinguish static wildcard observability from real SQLite output columns.

### Batch 1B Round 5A Round 2: scope ownership and multi-instance acceptance

Round 5A Round 2 is a structural rework of the Round 5A model, not a new feature surface. It fixes Blocking-01 (a logical qualifier ID and a physical `TableRefId` shared one integer space and one mapping, so a wrapped relation function could resolve `x.amount` against the wrong instance), Blocking-02 (a qualified wildcard read after `select !{u.*}` and an alias-reusing join lost columns), and Blocking-03 (a 30/30 "passing" multi-entry check accepted corrupted JSON observations). Chapter 18 of `docs/semantic-contracts.md` is the authoritative description; the rules are:

- **Nominal logical identity, value-owned scope** — `QualifierId` is a private nominal type that never enters physical identity fields; `RelationScope` is a real value owned by each `PipelineState` (copy-on-write); `Resolver` only allocates global qualifier IDs and holds immutable metadata. Resolution never depends on the numeric relation between qualifier IDs and table-ref IDs.
- **Per-slot physical source** — `SourceSlot` is either `SourceField(name?, cid, table_id, table_ref_id)` or `SourceWildcard(wildcard_cid, table_id, table_ref_id)`, with `(-1, -1)` for computed/constant slots. A computed column never invents a single physical source, and multi-source or re-aliased relations keep per-slot physical origin instead of binding every slot to `inputs[0]` or a first table ref.
- **Ownership vs persistent capability** — visible field ownership is tracked separately (`visible : Array[VisibleOwner]`) from persistent qualified capability (`QualifierBinding.allowed`). A fully exited instance is removed from `scope.qualifiers`: it no longer participates in lookup, uniqueness, ambiguity, wildcard expansion, or OPEN materialization, does not block a new same-alias instance, and is not revived by `derive`; a partially invalidated binding keeps its remaining slots. The unified qualified view is the single entry point and preserves ordered slots and duplicate names.
- **JOIN context** — JOIN conditions carry `(frame, scope)` for both sides (`ExprMode::Join(JoinSide, JoinSide)`, `JoinSide { frame, scope }`), and `combine_join_scopes` composes a joined scope from the two side scopes without mutating them.
- **Single verification path** — every real outcome goes through one `verify_observation` (compile + SQLite execution, `resolve --json`, `lineage --json`, `lineage --detailed --json`); positive controls and in-memory fault injections call that same verifier. Acceptance uses an independent multi-instance Python model (`scripts/semantic_multi_scope_model.py`, 855 instances, families M01–M16) that never reads candidate RQ/SQL to build expectations and never copies the allocator, plus permanent cases R5A2-01..16, metamorphic family MT01..12, and coverage-integrity mutations (`scripts/semantic_r5a_r2_suite.py`).
- **5B boundary** — RI-04..07 and open-loop/aggregate/set-op qualified behavior remain Round 5B characterization items; `--round5a-r2-only` reports them in a separate `5B characterization` block that is excluded from main pass totals and is not a claim that Round 5B is closed.

Evidence: `--round5a-r2-only` runs 942 main checks plus a separately reported 14-query (+1 summary) 5B characterization block: 16 permanent regressions, 855 multi-instance model results (16,855 checks: 3,414 RQ origin checks, 5,082 ordinary lineage source checks, 7,662 detailed-graph checks), 12 metamorphic families, 11 RQ negative controls, 14 lineage negative controls (4 detailed), 12 SQLite result injections, 9 positive controls, the reproduced 30/30 false-pass check, 5 suite-level single-fault injections, and 7 coverage-integrity results (34 coverage checks + 5 rejected mutation controls). Of these, 853 real SQLite executions are real database work; the negative, positive-control, suite-injection and coverage-integrity checks are simulated in-memory mutations and are not counted as real database executions. On the Round 5A Round 2 CLI the main suite is 942/942 with 0 harness errors and `integrity_ok=true`; the same suite on the preserved Round 5A CLI gives 856/942 passed (86 real failures, including Blocking-01/02 SQL/RQ/lineage failures, 0 harness errors) and on the Round 4 CLI 881/942 passed (61 failures). Details are in Chapter 18 of `docs/semantic-contracts.md`.

---

## Anchor-Split CTE Planner (`sql/anchor*.mbt`)

Relational pipelines in PRQL allow flexible ordering of transforms (`derive` -> `filter` -> `window` -> `filter` -> `group` -> `take` -> `join` -> `sort`), whereas SQL enforces a rigid single-`SELECT` evaluation order (`FROM/JOIN -> WHERE -> GROUP BY -> HAVING -> WINDOW -> QUALIFY -> SELECT -> ORDER BY -> LIMIT/OFFSET`).

MoonPRQL's Anchor planner splits supported pipelines into deterministic CTE stages (`table_0`, `table_1`, ...) whenever a subsequent transform cannot safely share the same `SELECT` block:

- `filter` referencing newly derived columns or window results (except dialects supporting `QUALIFY` such as DuckDB, BigQuery, and Snowflake where direct `QUALIFY` applies)
- `derive` referencing window outputs or post-aggregation expressions
- Multi-stage `group` / `aggregate` pipelines or `take` followed by `filter` / `take` / `group`
- Subpipelines feeding `join`, `append`, `remove`, `intersect`, or recursive `loop` (`WITH RECURSIVE`)

### Open-Wildcard (`*`) Cross-CTE Internal Namespace Contract

When a single-wildcard open-`*` pipeline requires a CTE split that materializes helper rank, window, or derived columns alongside `*` (for example partitioned `take` on SQLite/Generic/MySQL/ClickHouse or post-window `filter`), MoonPRQL reserves the dedicated internal prefix **`_mp_expr_*`** (`_mp_expr_0`, `_mp_expr_1`, ...) exclusively for those open-`*` CTE columns:

- Every computed or helper column projected alongside `*` inside an open-`*` CTE uses `_mp_expr_N`; explicitly referenced input columns (including `_expr_0` / `_expr_1` columns produced by upstream PRQL queries) are reserved case-insensitively so synthesized aliases skip them, and logical aliases retained in the final open output are restored in the outer `SELECT` (e.g. `_mp_expr_0 AS r`). On SQLite, when an explicitly referenced column matches `_mp_expr_<digits>:<numeric-suffix>` (for example `_mp_expr_0:1` or `_MP_EXPR_0:1`, a historical helper auto-renamed by an upstream SQLite VIEW/CTAS), the allocator also reserves the family root `_mp_expr_<digits>` so the fresh helper skips `_mp_expr_0` and cannot shift the referenced suffix's physical identity. Without database schema this reservation cannot enumerate unreferenced unknown input columns sharing a reserved prefix; such columns stay visible through the open projection boundary described below and may be renamed with `:N` by SQLite when their family root is reused.
- On **SQLite**, an open-`*` CTE emits synthesized internal helper projections **before** `*` (for example `SELECT ROW_NUMBER() OVER (...) AS _mp_expr_0, * FROM ...`) instead of after it. SQLite keeps the first result-column name and renames later duplicates with a `:N` suffix, so ordering helpers first lets the freshly computed helper own `_mp_expr_N` even when the input relation (for example a VIEW/CTAS produced by an earlier independent MoonPRQL compilation) still exposes a historical `_mp_expr_N` column; the historical duplicate is renamed to `_mp_expr_N:1` instead. Consequences: physical helper columns are still visible in open `*` output (not eliminated), their physical position changes from trailing to leading, and historical duplicate helper names may appear with SQLite's `:N` suffix. Business columns keep their original relative order. Other dialects keep the wildcard-first projection order unchanged and do not apply the SQLite family-root reservation.
- Closed projections (`select { ... }`), PostgreSQL `DISTINCT ON` (`take 1`), and direct DuckDB/BigQuery `QUALIFY` paths (requiring no extra CTE) emit **zero** `_mp_expr_*` columns; closed CTEs and non-CTE anonymous aliases continue to use `_expr_*`. When an open-`*` DuckDB/BigQuery query references an excluded window column only in outer `ORDER BY` (for example `sort r | select !{r}`) and therefore still splits a CTE, that CTE isolates the window column under `_mp_expr_*`.
- Open-`*` branches whose CTE carries extra hidden `_mp_expr_*` columns are explicitly rejected with `unsupported_feature` before entering open-`*` set operations (`append`, `remove`, `intersect`) or open-`*` `loop` bases, preventing SQL compound column-count mismatches.

You can inspect the exact CTE breakdown programmatically via `@moonprql.inspect_sql_plan(source, options~)`.

---

## Recursive `loop` Field-Binding Boundary (Batch 1B Round 5B)

`loop` introduces a new logical relation boundary rather than extending the initial input's physical table scope:

- The loop output frame gets a fresh `TableRefId` and fresh output CIDs, and `self_ref` gets remapped CIDs plus a dedicated loop-wildcard origin (never reusing initial CIDs or `TableRefId`s).
- `semantic/binding.mbt` explicitly registers an `ExportedBinding` (`FieldBinding`) for every loop output column (`bind_loop_output_columns`) and remaps initial `RelationExport` facts onto the recursive input CIDs (`bind_recursive_input_columns`). Round 5B Round 2 replaces the per-node `slot_catalog_schema_backed` heuristic with explicit `FieldBinding.catalog_backed` facts queried by `slot_catalog_backed`: external catalog tables establish `(schema_backed=true, catalog_backed=true)` (`export_for_table` / `schema_tref_cols`), LET exports and re-instantiation carry both flags losslessly through `ExportSingle`, SETOP combines `catalog_backed` per mapped slot (`lb && rb`), and LOOP only propagates flags proven on both initial and step branches (`catalog_backed => schema_backed`). Inline `Literal` relations keep `schema_backed=true, catalog_backed=false` at export so pure literal relations retain legacy no-catalog LOOP compatibility without fabricating external catalog evidence.
- For non-bare `from` loop bases (pre-loop `select`/`derive`), `apply_loop` (`semantic/resolver_setop.mbt`) also persists the pre-loop `relation_exports` entry for the initial relation.
- Consequence for scoping: after `loop`, old qualifiers such as `t` retire (`t.*` / `t.amount` report `undefined_ident`), ordinary unqualified output names remain accessible, and joining a subsequent OPEN `u` makes an unqualified `amount` `ambiguous_column` under t-only schema (consistent with non-loop `t JOIN OPEN u`), while `u.amount` still resolves directly to `u` with lineage sources on `u`.

---

## Defensive Resource Guardrails

Untrusted PRQL queries are bounded at every stage by explicit, deterministic limits:

### `ParseLimits::default()` (`syntax/span.mbt`)

| Field | Default | Error Code |
|---|---:|---|
| `max_source_bytes` | `1_048_576` (1 MiB) | `source_too_large` (CLI I/O: `input_too_large`) |
| `max_tokens` | `100_000` | `too_many_tokens` |
| `max_ast_nodes` | `100_000` | `too_many_ast_nodes` |
| `max_parse_depth` | `128` | `parse_depth_exceeded` |

### `CompileLimits::default()` (`rq/limits.mbt`)

| Field | Default | Error Code |
|---|---:|---|
| `parse` | `ParseLimits::default()` | (syntax codes above) |
| `max_call_depth` | `32` | `call_depth_exceeded` / `recursion_detected` |
| `max_expansion_steps` | `4_096` | `expansion_steps_exceeded` |
| `max_cte_count` | `128` | `cte_limit_exceeded` |
| `max_output_bytes` | `4_194_304` (4 MiB) | `output_too_large` |

All limits can be tightened or raised per call via `parse_with_limits`, `resolve_with_limits`, `lineage_with_limits`, `CompileOptions::limits`, CLI `--max-*` flags, Web Studio `v2`, and the `js/` SDK. See [`SECURITY.md`](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) for trust boundaries and fail-closed resource guarantees.


## Projection Conflict Adjudication and Wildcard Identity (Batch 1B Closure)

`apply_select` in `semantic/resolver_pipeline.mbt` labels each projected item with the private `ProjectionOrigin` enum: `WildcardExpansion` for items appended by `x.*`/`*`/`this.*`, `ExplicitAssignment` for `name = expr`, `DirectReference` for bare column references, and `ComputedProjection` for computed expressions. `demote_conflicting_select_cols` uses this origin pair together with the incoming item: when both conflicting items are passive `WildcardExpansion`, the existing logical slot is preserved (same name, CID, physical source, and order) and is not anonymized merely because a relation-function re-alias created a distinct physical `TableRefId`. For every other pair the prior rule is unchanged: conflicting slots are anonymized to `_expr_*` unless `same_table_ref_source` proves both physical origins share `(table_id, table_ref_id)` (LET export), while explicit alias-last overwrite keeps anonymizing the shadowed old slot (B03-D). Same-CID dedup (`already_selected`), strict duplicate-alias diagnostics, and the R01 alias-first compatibility shape are preserved. The private `ProjectionOrigin` annotation does not change RQ/lineage public shapes or SQL codegen; `same_table_ref_source` remains in `semantic/binding.mbt` for its original responsibility.


---

## SQLite Identifier Boundary and Final-Output Collision Diagnostics (Batch 1C)

The semantic layer keeps logical column identity case-sensitive (`x` and `X` are distinct CIDs, with
distinct origins and lineage). The SQL backend separates three naming concerns:

1. **Internal physical identity** — `SourceColInfo.phys_name` / `CtePosCol` / `StageState::new_from_cte`
   carry a physical name per CID across stage and CTE boundaries. When two distinct logical fields enter
   the same SQLite physical namespace inside an internal stage or CTE, the existing deterministic
   helpers (`alloc_internal_col_name` -> `_expr_N`, `alloc_open_cte_col_name` -> `_mp_expr_N`) resolve
   the physical name while the logical CID binding stays unchanged. Downstream `render_stage_select`
   and expression emitters resolve references from that per-CID mapping rather than from a global
   string-to-string alias table, so internal projections, aggregates, filters, windows, joins, LET
   exports and multi-stage CTEs can still address the intended field. Quoting-only fixes and global
   lowercasing are deliberately not used.
2. **Final visible output** — `Planner::plan_query` (`sql/anchor.mbt`) checks the top-level relation for
   `sql.sqlite` only after planning. `find_sqlite_final_output_collision` compares explicit output names
   with ASCII folding; `collect_final_visible_names_with_wildcards` adds only known `TableColumn` entries
   of wildcard slots from the same `(table_id, table_ref_id)` instance (never fabricated fields or
   anonymous helper columns), and `find_visible_name_collision` checks the combined list. A collision
   returns `SqlErrorCode::TargetIdentifierCollision` (`target_identifier_collision`, declared in
   `sql/error.mbt`) with the target, both colliding logical names, the SQLite ASCII case-insensitivity
   explanation and a distinct-alias hint; the span comes from the final output column metadata. The
   generated `sql/pkg.generated.mbti` only reflects the new enum variant.
3. **Other dialects** — the check is gated on `Dialect::Sqlite`; PostgreSQL, MySQL, ClickHouse, DuckDB,
   BigQuery, ANSI, Snowflake, Oracle and MSSQL lowering output is unchanged.

The check applies to known/default-schema fields and explicit references in open schemas. Truly unknown
wildcard columns remain outside static guarantees; non-colliding open-schema queries remain available.
Exact duplicate logical names and `--strict-duplicate-aliases` (`duplicate_column`) are unchanged.

### Known Open-Field Propagation across LET/Wildcard Boundaries (Batch 1C Round 2)

Round 1's final-output wildcard expansion matched only direct `TableColumn(tid, tref_id, col)`
metadata of the current final relation instance.  LET relation exports, chained LETs, table/relation
functions, JOINs, APPEND and LOOP establish fresh `TableRefId`s and output CIDs, so a known field
observed on an earlier relation (`amount`) was not visible at the final relation boundary even
though it remained logically propagated.  `sql/anchor.mbt` now performs scoped, memoized
propagation of known wildcard fields before final-output collision checking:

- instance cache keys include physical table `tid`, reference instance `tref_id` and wildcard output
  CID; each final check starts with fresh caches and a `visiting` cycle guard;
- `TableWildcard(tid, tref_id)` follows that instance's declared relation export through the
  matching `Wildcard` slot: `Pipeline` expands the aligned CID of its terminal `Select`; `Loop`
  expands `initial_tref` and the step terminal `Select` slot with `self_ref` bounded by `visiting`;
  `SetOp(Append, left, right)` and `LoopCol(initial, step)` merge proven fields from both sides;
  direct `TableColumn(tid, tref_id, col)` contributes only for its own instance;
- only fields carried by the final relation slots are visible; fields removed by `select {id, dept}`,
  replaced by explicit rename, or living only in internal/anonymous helpers never enter the check;
- the semantic layer, RQ identity and lineage remain unchanged; unknown open-schema columns are
  never fabricated (Batch 1D boundary).

The independent compatibility layer `scripts/test_batch1c_baseline_compat.py` runs the frozen Batch
1A verifier, 67-group contract harness and 51-group repair acceptance without modifying them.  It
verifies the historical Batch 1B CLI against the legacy suites, proves the current candidate's raw
801 drift is exactly the 14 B04 IDs plus `DIALECT-sql.sqlite-B`, independently re-compiles each
original PRQL to a real structured `target_identifier_collision` on `sql.sqlite`, and wraps only
those 15 exact IDs in memory.  Current results: 66/67 FI and 45/51 repair pass; the 7 groups containing
old-contract assertions (FI-15, RI-14/26/37/41/42/46) are superseded with independent replacement
verifications; 8 adapter self-tests reject unauthorized drift, wrong diagnostics, missing IDs,
modified inputs, missing/mismatched historical CLI, degraded controls and reversion to the legacy
silent error.
### Open-Schema Overwrite Safety Diagnostics (Batch 1D)

`render_stage_select` (`sql/anchor_projection.mbt`) now tracks the exact known field names
physically emitted by earlier wildcard items (`emitted_wc_known_fields`), using the scoped
`known_wildcard_cid_field_names` / instance/cid cache traversal (`sql/anchor.mbt`).  If a later
non-helper computed column or a renamed concrete source column targets one of those output names,
SQLite materialization would keep the old field under that name and rename the new value to
`<name>:1`; planning returns the structured `SqlErrorCode::SchemaRequiredForOverwrite`
(`schema_required_for_overwrite`) instead of emitting known-wrong SQL.  The same helper preserves
direct same-field projections and internal conflict resolution (aggregate/select stages still
compile and execute 60/10 correctly), and never rejects unrelated `derive` queries.

The diagnostic is produced by `Planner::schema_required_overwrite_error` with target-specific
message, overwritten field name, span, and hint (`--schema-json` or explicit column list/rename).
With `--schema-json` the existing closed-schema expansion path generates explicit safe projections;
without schema, fields never proven to exist are not fabricated and remain the documented
`OPEN_UNKNOWN_DOCUMENTED` boundary.  `sql/pkg.generated.mbti` reflects only the new enum variant.
Permanent coverage lives in `scripts/test_sqlite_open_identity.py` (C01-C28, 12 metamorphic,
FI01-FI14, 204 B03 ledger, R01 record, 13-dialect probes) and
`scripts/test_batch1d_baseline_compat.py` (155 exact authorized Batch 1A drift items and 3
superseded Batch 1B empty-catalog expectations, without editing frozen verifiers or baselines).

### Strict Open-Output Safety Policy (Batch 1D Round 2)

`OpenOutputPolicy` (`sql/dialect.mbt`) is an opt-in policy kept deliberately separate from
`SqlPolicy` so existing `SqlPolicy` record literals and constructors remain source-compatible.
It carries a single `strict_open_outputs : Bool` flag with `OpenOutputPolicy::default() == { strict_open_outputs: false }`,
preserving all Batch 1D Round 1 default behavior.  `Planner` stores the resolved policy; every SQL
entry point threads it through an optional labelled parameter with the default value
(`compile_query_with_policy`, `inspect_query_plan_with_policy`, root `compile_with_policy`,
`compile_with_schema_and_policy`, `inspect_sql_plan_with_policy`, `inspect_sql_plan_with_schema_and_policy`,
`CompilerSettings` and the CLI `--strict-open-outputs` flag for `compile`/`plan`).

When strict mode is enabled, `Planner::plan_query` runs `check_strict_open_output` after the
existing SQLite `target_identifier_collision` check (and other deterministic diagnostics), so
proven errors keep priority.  The check inspects the final relation slots: open `Wildcard` slots are
deduplicated by their final `Select` column CID (or slot index when no aligned final `Select` exists),
preventing legitimate duplicate wildcard references to the same physical CID from being counted as
two independent collision sources.  A final output containing an open wildcard plus explicit named
business output columns is rejected with `SqlErrorCode::UnprovenOpenOutput`
(`unproven_open_output`), and two independent open wildcard sources are rejected the same way.
Diagnostics name the target, the open relation label (derived from `TableWildcard` extern relation
metadata, falling back to `open wildcard`) and the conflicting explicit column, with hint to supply
`--schema-json`, close the projection explicitly, or disable `--strict-open-outputs`.  Pure open
passthrough, filters/sorts/takes, `select {*}`, closed projections, internally resolved conflicts
(e.g. overwrite followed by aggregate or explicit projection), complete schema queries, and
same-CID duplicate wildcard slots remain allowed.  The strict check never lowers an existing
wire/API shape: the only added public symbols are `OpenOutputPolicy`, its `default()` and
`SqlErrorCode::UnprovenOpenOutput`, plus optional labelled arguments defaulted to `OpenOutputPolicy::default()`.
