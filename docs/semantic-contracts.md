# Semantic Contracts and Audit Baseline (Batch 1A)

This document defines the **engineering semantic contract** used to audit MoonPRQL's
SQL lowering and relations across materialization boundaries. It is an internal
project contract and audit baseline, **not** an official PRQL language
specification, and it does not assert capabilities the compiler does not yet
have. Where behavior is unverified or conflicts with upstream, it is recorded as
an open question rather than silently promoted into a requirement.

The permanent verification harness is:

- `scripts/test_sqlite_column_identity.py` — 640-case differential matrix,
  64 independent intermediate-relation checks with per-scenario semantic output
  contracts (canonical target plus recognized legacy defect variants), B03/B04/R01/control/lineage/dialect cases, unit self-tests, and
  `strict` / `baseline` modes with static case obligations.
- `scripts/test_semantic_contract_harness.py` — end-to-end negative fault
  injection (FI-01..FI-45) exercising real case runners, real SQLite execution,
  the real baseline comparator and the run-level verdict/exit-code path.
- `scripts/test_semantic_repair_acceptance.py` — end-to-end positive repair
  injection (RI-01..RI-15) and acceptance scenarios B..H. Independent correct SQL
  is supplied through in-memory compiler adapters and executed on real SQLite;
  all injected results are marked `SIMULATED` and excluded from the real
  801-case statistics.
- `testdata/semantic-contracts/batch1a-known-failures.json` — frozen baseline
  format v2: inventory, static known-failure IDs, failure kinds, defect/contract
  links, and recomputable `failure_signature` objects.
- `scripts/test_sqlite_helper_isolation.py` — prior Batch 1 Round 1/2 regression
  (B01/B02), kept unchanged and tracked as already fixed baselines.

## 1. Evidence Levels

Every contract claim and observation carries one or more evidence tags. Tags must
not be conflated: an engine observation is not a language guarantee, and a
project target is not an already-implemented behavior.

| Tag | Meaning |
|---|---|
| `PROJECT_CONTRACT` | Behavior already decided or implemented by this project (includes documented duplicate-alias handling and explicit diagnostic tests). |
| `UPSTREAM_EXECUTED` | Real `prqlc 0.13.14` execution produced an observation for the case. This is execution evidence only; architecture adjudication remains `PENDING`. |
| `UPSTREAM_REJECTED` | Upstream returned an explicit language diagnostic (not a crash/timeout), recorded as an observation. |
| `UPSTREAM_CONFIRMED` | Reserved for a completed semantic adjudication backed by matching upstream evidence; never emitted merely because a tool exists or a run executed. |
| `ENGINE_OBSERVED` | Observed by executing against a real database engine (here SQLite via Python `sqlite3`). |
| `PROJECT_TARGET` | Correctness goal the project intends to guarantee (not yet fully achieved in current production code). |
| `OPEN_QUESTION` | Requires independent architecture adjudication; the harness records evidence but does not assert either outcome. |
| `ENGINE_LIMITATION` | Capability boundary of the target engine or of schema-less compilation. |

Batch 1A environment: the frozen baseline was established on SQLite `3.53.1`
(Python `sqlite3`). Round 2 revalidation in this workspace also used SQLite
`3.53.1`; the independent reviewer re-executed on SQLite `3.53.2` and observed
the same 488/152 matrix counts and 32/32 intermediate counts, while finding
harness false-pass bugs rather than version-dependent SQL behavior. The
baseline file records both the original reference version and the revalidation
version separately. SQLite's duplicate-column renaming is `ENGINE_OBSERVED`
behavior and must not be assumed to be a general SQL rule.

## 2. Invariants

### INV-01 — Column Identity

A logical field must bind to the intended data across execution and
materialization. The contract distinguishes:

- **Source column** — physical column of an input table (`t.amount`).
- **Logical output column** — named field of a PRQL relation before SQL lowering.
- **Physical output column** — result column actually exposed by the database
  (`cursor.description` entry).
- **Internal helper column** — synthesized column (`_mp_expr_N`, `_expr_N`) used
  for planning, never a user business field.
- **Anonymous column** — demoted duplicate-alias column exposed as `_expr_N` in
  the project's default duplicate-alias convention.
- **Table reference instance** — a specific aliased table occurrence (self-joins
  have distinct instances even with identical source column names).
- **Computed CID** — IR column identity for a computed value.

Correctness is evaluated by values bound to logical fields, not by comparing
column-name strings alone. A renamed suffix (`amount:1`) is not the same logical
field. Verification uses `cursor.description` plus raw tuple rows, never
`dict()` (which would hide duplicate names).

### INV-02 — Replacement Semantics

When project semantics replace a field (`derive`, `select` alias, window
replacement), downstream consumers of that logical name must receive the new
value; stale physical columns must not win. Qualified references to the original
source remain valid only within defined scope rules:

- `from t | derive {amount = amount * 2} | select {old = t.amount, new = amount}`
  must keep `old = amount`, `new = 2 * amount` (`PROJECT_CONTRACT`, verified
  `CTRL-OLD-NEW-QUALIFIED`).
- Within one `derive` tuple, each RHS is evaluated against the pre-derive frame:
  `derive {amount = amount * 2, other = amount + 1}` yields `other = old + 1`
  (`PROJECT_CONTRACT`; upstream confirmation `NOT_RUN` in this environment).
- Separate `derive` stages chain: the second sees the replaced `amount`
  (`PROJECT_CONTRACT`; upstream confirmation `NOT_RUN`).
- An explicit closed `select {id, amount}` followed by `derive` and
  `select {old = t.amount, ...}` produces `undefined_ident`; this diagnostic is
  preserved and asserted (`CTRL-EXPLICIT-SELECT-DIAG`).

Current violations: **B03** (Section 4).

### INV-03 — Output Shape Integrity

Every result relation must preserve:

- column count, names and relative order;
- business-column completeness with no fabricated business columns;
- uniqueness of expected business names; SQLite `:N` suffix columns must not
  shadow a logical business field;
- actual values per business row, NULL presence, and duplicate-row counts;
- visibility/classification of confirmed internal helpers.

Matching value sets is insufficient: swapped per-row values, changed multiplicity,
or `NULL` replaced by `0` must fail. Each intermediate scenario has its own
physical output contract (expected exact column sequence and physical values);
a global helper-name regex is never used to accept arbitrary extra columns.
Unexpected columns — including `_mp_expr_99`, `_expr_99`, or an ordinary `junk`
column — violate the contract. Arbitrary colon fields (`price:usd`) are never
accepted as helpers. Under the project duplicate-alias rule, closed
`select {*, amount = id}` legitimately exposes the demoted old `amount` as
anonymous `_expr_0` with layout `id, _expr_0, dept, amount` (`PROJECT_CONTRACT`);
this exact layout and the old-amount value in `_expr_0` are asserted, not merely
tolerated.

**Correctness target vs. historical defect layout (Round 3).** The semantic
contract defines what the output *must* be; it never treats a known-broken
layout as the correctness target:

- The contract target for a materialized intermediate relation is always the
  canonical logical layout `id, amount, dept` — with T06 as the single explicit
  exception `id, _expr_0, dept, amount` where `_expr_0` preserves the demoted
  old `amount` (`PROJECT_CONTRACT`). The anonymous slot is legitimate; a
  missing anonymous slot when it is required is a shape failure.
- Current OPEN-wildcard output (`id, amount, dept, amount:1`; T07/T08
  `_mp_expr_0, id, amount, dept, amount:1`) is a **recognized legacy defect
  layout**, not an acceptable target. The harness recognizes it only to bind
  the business columns and report `COLUMN_IDENTITY_MISMATCH` with concrete
  findings (stale `amount`, exposed helper). Any layout that matches neither
  the semantic target nor a recognized defect variant is `SHAPE_MISMATCH`.
- A primary failure does not hide additional findings: results carry `findings`
  alongside the primary status, and signatures include all findings. The frozen
  baseline records the historical defect signatures; the semantic layer neither
  consults nor depends on the baseline file (Section 10).

### INV-04 — Compositional Consistency

When the premises below hold, these forms must preserve the same target business
semantics:

```text
A | B
let q = (A)  ->  from q | B
A -> CREATE VIEW -> from view | B
A -> CREATE TABLE AS -> from table | B
```

Premises for strict equivalence: identical input rows; preserved known field
identities; no unspecified-order ambiguity (ordered comparisons are used only
where the query specifies order, otherwise multiplicity-preserving multisets);
no volatile functions; identical transaction snapshots; no intentional type or
collation changes; no reliance on engine natural physical order; no external
engine nondeterminism.

The 640-case matrix tests these four organizations. Current result: OPEN input
with VIEW/CTAS fails 76/80 per organization; INLINE/LET and all CLOSED paths pass
80/80. Matrix failures are **not** excused by the three premises because the
business order is explicitly constrained or compared as a multiset.

### INV-05 — Lineage and Execution Agreement

For statically resolvable fields, logical source, static lineage, and actual
database consumption must be mutually explainable. Two failure classes must be
kept distinct:

1. Wrong upstream static lineage (the resolver reports the wrong source).
2. Correct static lineage whose identity is lost during SQL materialization, so
   downstream execution reads a different source.

Lineage verification is structured, not flattened: the checker keeps the real
`moonprql lineage --json` document and validates the target output column by
name, index, output-column count, exact `(qualified_name, role)` source set,
required transforms, `is_opaque`, and column/document `is_incomplete`. A correct
source appearing on some other output column never satisfies the target; extra
or duplicate direct sources, missing `aggregated` semantics, opaque output, or
incomplete lineage are rejected. Predicate sources remain separate from direct
data sources.

**Structural consistency (Round 3).** Source entries are cross-checked as a
graph, not only by field presence: `source_tables` is the authoritative
`table_id -> table_path` catalog; every source `table_id`/`table_ref_id` must
exist in the catalog; `table_path` must match the catalog entry for that
`table_id`; `table_alias.column` must equal `qualified_name`; `kind` must be
`extern_table`; `predicate_sources` must reference known tables and resolve to
real columns; and a `joined` source requires a resolved join predicate. A
self-consistent whole-document renumbering of table IDs remains valid, and a
legitimate alias rename (`u` -> `other`) with matching `qualified_name` and
`table_path` remains valid. Contradictions such as a correct `qualified_name`
over a wrong source column, a wrong `table_path` for an existing `table_id`, a
dangling `table_id`, or a `table_id` silently repointed to a different real
table are all rejected (`LINEAGE_SPEC_ERROR` / fixture failures) rather than
accepted on the strength of a matching string.

Current observations: `LINEAGE-T01` reports exactly `s -> (t.amount, direct)`
with transforms `derived, aggregated`; `LINEAGE-JOIN` reports exactly
`s -> (u.amount, direct)` with `aggregated` (and predicate roles for `t.id`,
`u.k`). Independent reference SQL and real MoonPRQL inline execution both return
`60` / `300`; after VIEW materialization, independently compiled downstream
aggregates read stale columns (`30`). Since static lineage is correct and
materialization loses identity, these are class 2 (`COLUMN_IDENTITY_MISMATCH`,
defect B03), recorded by `LINEAGE-AGREE-T01` / `LINEAGE-AGREE-JOIN`. When an
independent compilation reads a new external relation (`from mid`), the compiler
cannot trace the external VIEW back to original tables without schema/metadata;
the contract does not demand that.

Stage failures stay distinct: compile timeout -> `TIMEOUT`; CLI rejection ->
`COMPILE_REJECTED`; SQLite execution error -> `SQL_EXECUTION_ERROR`; lineage
timeout -> `TIMEOUT`; lineage JSON parse/structure error -> `HARNESS_ERROR`.
An execution error is never formatted into a business value and re-compared.

### INV-06 — Dialect Identifier Equality

Identifier handling is engine-specific: case-insensitivity, quote behavior,
duplicate-result renaming, length limits, and collision policy differ. SQLite
behavior observed here:

- identifier comparison uses SQLite's ASCII-only folding (not Python Unicode
  `lower()`/`casefold()`); with columns `"É"` and `"é"`, `SELECT "é"` resolves
  to the second column. On live materialized relations the harness asks SQLite
  itself to resolve each quoted identifier and also tests the ASCII-fold
  fallback against real SQLite;
- direct duplicate names are renamed when materialized; ASCII-fold collisions
  pick the first matching output column;
- duplicate result names in a materialized relation are renamed with `:N`
  (`x` + `X` becomes `x` and `X:1`; `amount` + `AMOUNT` becomes `amount` and
  `AMOUNT:1`);
- output columns of a direct `SELECT` may repeat identical names without
  renaming, but materializing the same query renames duplicates.

These are `ENGINE_OBSERVED` for SQLite only. No other engine's duplicate-name
behavior is assumed. The 13-dialect probe (26 compilations) records
`COMPILE_SUCCESS`, `STRUCTURE_VERIFIED`/`STRUCTURE_UNCERTAIN` (lightweight
lexical projection-shape analysis that distinguishes `*`, `t.*`/`"t".*` from
multiplication, `COUNT(*)`, string literals, and comments), and
`ENGINE_EXECUTED` separately. `ENGINE_EXECUTED` is recorded only for targets
whose SQL was actually run; the two `sql.sqlite` probes execute against SQLite,
while the other 12 targets remain compile/structure evidence only.

Current violations: **B04** (Section 4). `x`/`X` and `amount`/`AMOUNT` are
distinct PRQL logical names that SQLite cannot expose as distinct accessible
columns after materialization; resolution is an open architecture choice
(rewrite vs diagnostic) and is not decided here.

### INV-07 — Explicit Uncertainty

Unproven behavior is recorded, not assumed correct:

- Missing upstream or engine environment is `NOT_RUN`, never a pass.
- Case obligations are static and decided before execution: 788 `REQUIRED`
  cases must reach an asserted status (`MATCH` or a frozen known failure), 12
  R01 project-observation variants are `ADJUDICATION_PENDING` (allowed only as
  `OPEN_QUESTION` after real project-side compile/SQL/lineage checks executed),
  and `R01-UPSTREAM-PRQLC` is `OPTIONAL_UPSTREAM` (optional `NOT_RUN` only when
  the matching tool is unavailable/not configured or version-mismatched).
  A `REQUIRED` case cannot silently degrade to `NOT_RUN`/`OPEN_QUESTION`.
- Tool status (`NOT_CONFIGURED`, `NOT_FOUND`, `VERSION_MISMATCH`, `AVAILABLE`),
  per-case upstream execution status (`COMPILE_TIMEOUT`, `COMPILE_ERROR`,
  `EMPTY_SQL`, `UPSTREAM_REJECTED`, `ENGINE_EXECUTION_ERROR`, `EXECUTED`), and
  architecture adjudication (`PENDING` vs completed) are separate dimensions.
  Timeouts, empty SQL, engine errors, or partial success (e.g. 11/12) never
  produce `UPSTREAM_CONFIRMED`; `--require-prqlc` exits 2 when observations are
  incomplete. Simulated fault-injection runs are explicitly tagged `SIMULATED`.
- Tool/harness failures are `HARNESS_ERROR` and exit code 2, never counted as a
  normal semantic failure or hidden by an empty-result comparison.
- Current production compiler is **not** claimed fixed for B03/B04 in this batch.

Open items: **R01** (Section 5), upstream confirmation for derive scoping and
non-SQLite duplicate-name behavior.

## 3. Differential Matrix (640 Cases)

Fixed schema: `CREATE TABLE t (id INTEGER, amount INTEGER, dept TEXT)`.

Datasets:

- `D0`: `(1, 9, 'A'), (2, 2, 'A'), (3, 13, 'B'), (4, 6, 'B')`
- `D1`: `(1, NULL, 'A'), (2, 3, NULL), (3, 3, NULL), (4, -5, 'B')`

Input states:

- `OPEN`: `from t`
- `CLOSED`: `from t | select {id, amount, dept}` (explicit enumeration; this is
  **not** schema-aware compilation)

Compute operations (T01–T08), each with an independent hand-written reference
expression:

| Code | PRQL operation | Independent reference `amount` |
|---|---|---|
| T01 | `derive {amount = amount * 2}` | `amount * 2` |
| T02 | `derive {amount = 100}` | `100` |
| T03 | `derive {amount = amount + 2}` then `* 2` | `(amount + 2) * 2` |
| T04 | `derive {amount = -amount}` | `-amount` |
| T05 | `case [amount > 5 => 8, true => 2]` | `CASE WHEN amount > 5 THEN 8 ELSE 2 END` |
| T06 | `select {*, amount = id}` | `id` |
| T07 | `sort id; derive amount = row_number this; filter amount > 0` | `ROW_NUMBER() OVER (ORDER BY id)`, then `amount > 0` |
| T08 | `sort id; derive amount = lag 1 amount; filter id > 0` | `LAG(amount) OVER (ORDER BY id)`, then `id > 0` |

Consumers (C01–C05):

| Code | PRQL | Reference and comparison |
|---|---|---|
| C01 | `select {id, amount}` | `SELECT id, amount FROM ...`; multiset |
| C02 | `filter amount > 4; select {id, amount}` | `WHERE amount > 4`; multiset |
| C03 | `aggregate {s = sum amount}` | `COALESCE(SUM(amount), 0) AS s`; multiset |
| C04 | `sort {amount, id}; take 2; select {id, amount}` | `ORDER BY amount, id LIMIT 2`; ordered sequence |
| C05 | `group dept (aggregate {s = sum amount})` | `GROUP BY dept`; multiset, no natural order assumption |

Organizations: `INLINE` (`A | B`), `LET` (`let q = (A)` then `from q | B`),
`VIEW` and `CTAS` (A and B are independent CLI compilations; A is materialized
by its real generated SQL as `mid`, B reads `from mid`).

Reference construction never consumes MoonPRQL output:

```sql
WITH a AS (SELECT id, dept, <reference expression> AS amount FROM t)
[, b AS (SELECT * FROM a WHERE <operator filter>)]
<downstream reference query over a/b>
```

The same hand-written SQL is executed on an isolated in-memory SQLite database
with the same rows. Values compare type-sensitively (`int` ≠ `float` ≠ `str` ≠
`bool` ≠ `NULL`; SQLite numeric equivalence is intentionally not assumed).

Baseline result (SQLite 3.53.1, CLI SHA256
`3189d7d6a7ef61f84301792688675d8c836e13445666936444b76d9dfe3474c6`):

| Input / organization | Total | Match | Value mismatch |
|---|---:|---:|---:|
| CLOSED / INLINE, LET, VIEW, CTAS | 80 each | 80 each | 0 |
| OPEN / INLINE, LET | 80 each | 80 each | 0 |
| OPEN / VIEW | 80 | 4 | 76 |
| OPEN / CTAS | 80 | 4 | 76 |

Total: **488 matched, 152 value mismatches**. The 8 matching OPEN VIEW/CTAS cases
are all `D1 + C02 + {T05..T08}` where both the expected and actual filtered
results are empty.

## 4. Intermediate Relations, Known Defects, and Method

### 4.1 Intermediate materialization identity (64 relations)

For every `dataset × input state × T01..T08 × {VIEW, CTAS}` the harness executes
the real compiled SQL, reads `SELECT * FROM mid` raw metadata/rows, resolves each
logical business name through real SQLite binding, and compares the result
against the independent **semantic contract** (business columns
`id, amount, dept`, T06 `id, _expr_0, dept, amount` with old-amount in the
anonymous slot) and hand-computed expected tuples.

Recognized layouts and how they are judged (Round 3):

- Semantic target: `id, amount, dept` (T06: `id, _expr_0, dept, amount`).
  Judged directly by binding and value comparison.
- Legacy defect variants, recognized only to produce a precise failure:
  - `id, amount, dept, amount:1` (OPEN T01–T06 stale shadow),
  - `_mp_expr_0, id, amount, dept, amount:1` (OPEN T07/T08 stale shadow plus
    exposed helper).
  These bind the business columns through real SQLite, report stale binding as
  `COLUMN_IDENTITY_MISMATCH`, and record findings such as
  `column_identity_mismatch`, `stale_amount_shadow`, and
  `anonymous_preserved_value_mismatch` if T06's anonymous slot is wrong.
- Any other layout (wrong column count, extra/missing business column, wrong
  anonymous slot, reordered columns, fabricated names) is `SHAPE_MISMATCH`.
- T06 anonymous rule: an `_expr_N` name is accepted only for T06 and only in
  the exact `id, _expr_N, dept, amount` layout; the value in `_expr_N` must be
  the pre-replacement old `amount`. Anonymous names are never accepted for
  ordinary columns or as arbitrary extras.

Observed in the frozen real baseline: all 32 OPEN relations remain
`COLUMN_IDENTITY_MISMATCH` (their frozen historical layout is still produced by
the current compiler and is reported as a defect, not as the correctness
target); all 32 CLOSED relations match, including the four CLOSED T06 cases with
the explicit anonymous layout (no findings). `find_coincidental_matches` detects
the **8** downstream matches whose intermediate relation identity is wrong;
empty-result coincidence never counts as correctness.

Semantic target vs. frozen evidence: the 32 OPEN intermediate-relational
known-failure entries in the baseline were migrated (Round 3, Section 7.2) so
their `failure_signature.expected` is the semantic target rather than the
historical wrong layout. The `observed` payload still records the real broken
output, so the cases continue to compare as `KNOWN_FAILURE` without hiding the
defect; if the compiler is repaired, the same case becomes `UNEXPECTED_PASS`
while `strict` becomes `MATCH`.

### 4.2 B01/B02 (prior fix, unchanged)

`scripts/test_sqlite_helper_isolation.py` (Cases A–Q) remains the permanent
regression for SQLite `_mp_expr_*` helper ordering/family-root reservation
(Round 1/2). Batch 1A does not modify it; its passing state must remain intact.

### 4.3 B03 — Ordinary field overwrite / stale physical binding

Evidence: `ENGINE_OBSERVED` + `PROJECT_TARGET` (INV-01/02/03/04/05).

- B03-A minimal: `from t | derive {amount = amount * 2}`; same-pipeline
  `sum amount` = `60`; after VIEW/CTAS `sum amount` = `30`.
- B03-B user field `r`: Stage 1 (`id, r`) materialized; Stage 2 recomputes `r`
  and filters `r == 1`; Stage 2 relation columns are
  `['_mp_expr_0', 'id', 'r', 'r:1']` (stale `r` wins); Stage 3 returns `[]`
  instead of `(5, 1)`.
- B03-C `select {*, amount = id}`: inline `sum amount = 10`, materialized `30`;
  relation columns `['id', 'amount', 'dept', 'amount:1']` with stale `amount`.
- B03-D JOIN: `select {t.*, amount = u.amount}`: inline `sum amount = 300`,
  materialized `30`. LEFT JOIN with an unmatched row returns `240` expected vs
  `30` materialized; unmatched `u.amount` must stay `NULL`. Explicit distinct
  alias control (`new_amount`) returns `300` for both.

### 4.4 B04 — SQLite case-insensitive name collision

Evidence: `ENGINE_OBSERVED` + `PROJECT_TARGET` (INV-06), with open architecture
choice on rewrite vs diagnostic.

- `select {x = id, X = amount}`: inline `sum X = 30`; materialized relation is
  `['x', 'X:1']`; downstream `sum X` = `10`.
- Reverse `select {X = amount, x = id}`: inline `sum x = 10`; materialized
  `['X', 'x:1']`; downstream `sum x` = `30`.
- `select {id, amount, dept} | derive {AMOUNT = amount * 2}`: inline `60`;
  materialized `['id', 'amount', 'dept', 'AMOUNT:1']`; downstream `60` expected,
  observed `30`; `select {id, AMOUNT}` returns old `amount` columns.
- Control `select {x = id, xx = amount}`: materialized columns `['x', 'xx']`,
  values and downstream aggregate `30` correct.

This is distinct from PRQL case sensitivity: PRQL treats `x`/`X` as distinct
logical names; SQLite cannot expose both as independently accessible columns
after materialization.

## 5. R01 — Open Question: Wildcard/Alias Visibility

Observed (`ENGINE_OBSERVED`, SQLite 3.53.1, D0; output `s = SUM(...)`):

| Case | Query shape | Observed `s` | Lineage source |
|---|---|---:|---|
| R01-OPEN-ALIAS-FIRST | `from t \| select {amount = id, *}` | 10 | `t.id` |
| R01-CLOSED-ALIAS-FIRST | closed input, then same | 30 | `t.amount` |
| R01-OPEN-ALIAS-LAST | `select {*, amount = id}` | 10 | `t.id` |
| R01-CLOSED-ALIAS-LAST | closed input, then same | 10 | `t.id` |
| R01-OPEN-ID-ALIAS-FIRST | `select {id = amount, *}`, sum `id` | 30 | `t.amount` |
| R01-CLOSED-ID-ALIAS-FIRST | closed input, then same | 10 | `t.id` |
| R01-OPEN-ID-ALIAS-LAST | `select {*, id = amount}`, sum `id` | 30 | `t.amount` |
| R01-CLOSED-ID-ALIAS-LAST | closed input, then same | 30 | `t.amount` |
| R01-OPEN-QUALIFIED-WILDCARD | `select {amount = id, t.*}` | 10 | `t.id` |
| R01-OPEN-LET | `let a = (...)` then aggregate | 10 | `t.id` |
| R01-INLINE-LITERAL | inline literal rows, alias-first | 11 | `<inline>.amount` |
| R01-OPEN-PRE-REFERENCED | `filter amount > 0` before alias-first | 10 | `t.id` |

Evidence status: `PROJECT_CONTRACT` + `ENGINE_OBSERVED`. Existing project behavior
(documented in `docs/upstream.md` row E and protected by
`semantic/semantic_test.mbt`) demotes an alias before a wildcard only when the
wildcard's members are known (inline/closed), so `select {id = amount, *}` yields
`t.id` in both closed and inline cases. With an open table the compiler cannot
know wildcard members, so the alias wins (`t.id` for alias-first, `t.amount` for
`*, id = amount`). `R01-UPSTREAM-PRQLC` is `NOT_RUN`: no `prqlc 0.13.14` binary is
available in this environment. Whether open and closed inputs must behave
identically is `OPEN_QUESTION` for architecture adjudication; the harness records
results and lineage but does not assert a requirement.

## 6. Protective Controls (INV-02 scope boundaries)

Status: all 8 `MATCH` against `PROJECT_CONTRACT` expectations; upstream
confirmation for tuple vs staged derive scoping is `NOT_RUN` (no prqlc).

- `CTRL-OLD-NEW-QUALIFIED`: qualified source `t.amount` remains old value while
  derived `amount` is new.
- `CTRL-TUPLE-DERIVE`: same tuple RHS evaluated pre-derive (`other = old + 1`).
- `CTRL-SEPARATE-DERIVE`: second derive sees replaced value (`other = new + 1`).
- `CTRL-EXPLICIT-SELECT-DIAG`: explicit closed select removes `t.amount` from
  scope → `undefined_ident`.
- `CTRL-SELFJOIN`, `CTRL-COLON-FIELD`, `CTRL-CLOSED-SELECT`,
  `CTRL-NULL-PRESERVE`: distinct instance binding, colon-bearing business field,
  closed select, NULL retention.

These controls are intended to prevent a future schema-aware implementation from
silently widening `t.amount` scope past explicit selection.

## 7. Dialect Compile Baseline

26 real compilations (`from t | derive {amount = amount * 2}` and
`from t | select {x = id, X = amount}` × 13 concrete targets) all compile
successfully: `sql.generic`, `sql.sqlite`, `sql.postgres`, `sql.mysql`,
`sql.duckdb`, `sql.clickhouse`, `sql.bigquery`, `sql.ansi`, `sql.mssql`,
`sql.snowflake`, `sql.redshift`, `sql.glaredb`, `sql.oracle`. `sql.any` is a
selector, not a 14th target.

Evidence classification inside the dialect group itself: both `sql.sqlite`
probes are compiled, structure-verified, and executed against SQLite
(`COMPILE_SUCCESS` + `STRUCTURE_VERIFIED` + `ENGINE_EXECUTED`, 4-row execution
check); the other 12 targets are `COMPILE_SUCCESS` + `STRUCTURE_VERIFIED` with
`engine_status = NOT_EXECUTED`. No claim is made that other engines exhibit or
avoid the same duplicate-name behavior. Outputs differ by quoting/wildcard shape
(for example ClickHouse emits `t.amount * 2`, Snowflake quotes all identifiers,
Oracle emits `"t".*`); these are recorded in the harness report. If the
lightweight projection analyzer cannot decide a shape, it reports `UNKNOWN`
(`STRUCTURE_UNCERTAIN`, case not `MATCH`) rather than assuming verified.

**Probe contracts and proof boundary (Round 3).** Dialect verification is no
longer a text/pattern check:

- Probe A (`from t | derive {amount = amount * 2}`) must expose the overwritten
  business value. Exactly `SELECT *`-style wildcard output or an explicit
  projection containing `amount * 2 AS amount` is accepted; mere presence of an
  `amount` token is not.
- Probe B (`from t | select {x = id, X = amount}`) must produce exactly two
  output aliases: `x` bound to `id` and `X` bound to `amount`, with the correct
  source expressions (either order). A missing alias, swapped sources, a wrong
  operator or constant, extra fields, or `SELECT 0 AS wrong FROM t` are
  `SHAPE_MISMATCH`.
- The analyzer tokenizes SQL and ignores comments and string literals, so fake
  columns inside comments/strings cannot satisfy a probe.
- For `sql.sqlite` both probes also execute against real SQLite and their
  `cursor.description` and rows are verified: probe B must return columns
  `['x', 'X']` with exact values; probe A whose execution exposes the legacy
  `['id', 'amount', 'dept', 'amount']` duplicate-name collapse is still
  classified `LEGACY_AMOUNT_SHADOW` with `ENGINE_CONFLICT_*` findings recorded
  under `conflict_recorded_by = B03`, not as clean.
- Proof boundary: for the other 12 targets, `STRUCTURE_VERIFIED` is only a
  lightweight lexical projection proof that the SQL signature matches the
  probe contract. It is not a semantic proof for the target engine, and those
  targets remain `NOT_EXECUTED`; no duplicate-name or case-collision behavior
  is claimed for them.

## 7.1 Baseline Format v2 and Failure Signatures

Known failures are frozen by structured, human-readable `failure_signature`
(schema 1), not merely by case ID and failure kind. Each entry contains:
`failure_kind`, `contract`, `defect`, `ordered`, normalized `expected` and
`observed` relations/values, and sorted `findings`. Values are type-tagged
(`NoneType`, `bool`, `int`, `float`, `str`, ...); unordered rows are sorted as
a multiplicity-preserving multiset, ordered rows retain sequence. The signature
is recomputed from live `CaseResult` evidence at comparison time; any stale
pre-stored signature is ignored. Thus `60 -> 30` worsening to `60 -> -999999`,
changed expected values, changed contract/defect, changed field structure, or
new findings all drift, while reordering genuinely unordered rows does not.

The v1 -> v2 baseline migration preserved all 218 known-failure case IDs,
failure kinds, defects, and contract links exactly; no entry was added, removed,
or reclassified. Baseline loading rejects unknown versions, missing/invalid
signatures, illegal failure kinds, duplicate IDs, internal contract/defect
conflicts, and (during comparison) references to unknown or non-REQUIRED cases.
There is no auto-rewrite, auto-accept, or auto-delete capability.

## 7.2 Round 3 Baseline Migration (`round3_migration`)

Round 3 separated the semantic contract from the frozen failure baseline. The
old baseline encoded the *current wrong physical layout* (`id, amount, dept,
amount:1` / `_mp_expr_0, id, amount, dept, amount:1`) as `failure_signature.expected`
for the 32 `MID-*-OPEN-*` cases. That made a correct repair look like a shape
regression and made the audit standard depend on the defect. The migration only
replaced those expected payloads with the independent semantic target:

- `format_version = 2` and `signature_schema = 1` are unchanged.
- All 218 case IDs, failure kinds, defects, contracts and severity
  classifications are unchanged (`ids_added = []`, `ids_removed = []`,
  `classification_changes = []`).
- Exactly 32 entries changed — `MID-{D0,D1}-OPEN-T{01..08}-{VIEW,CTAS}` —
  `expected_changed_count = 32`, `observed_changed_count = 0`. T06's target is
  the legal anonymous layout `id, _expr_0, dept, amount` (old amount preserved);
  other T01–T05/T07/T08 target `id, amount, dept`.
- No `observed` payload, `summary`, finding, or signature schema field changed
  (`signature_schema_new_fields = []`). The real broken output is still
  recorded as observed evidence.
- The file carries a top-level `round3_migration` audit record listing the 32
  changed case IDs, counts, and a human-readable note. Any unexplained
  difference aborts migration; the migration was generated deterministically
  from the semantic contract, not by blanket rewritten acceptance.

**Manual review requirement.** Baseline content is a historical snapshot and is
never auto-accepted by the harness. Any future edit to
`batch1a-known-failures.json` (including `round3_migration`) must be reviewed by
a human against the semantic contract and the real case evidence; the harness
only detects drift and reports `UNEXPECTED_PASS` / `CHANGED_FAILURE` /
`NEW_FAILURE` — it does not remove entries or rewrite expected payloads.

## 8. State Model and Baseline Semantics

Execution status per case (a case may carry detail in several dimensions; the
primary status is single-valued):

`MATCH`, `VALUE_MISMATCH`, `SHAPE_MISMATCH`, `COLUMN_IDENTITY_MISMATCH`,
`COMPILE_REJECTED`, `SQL_EXECUTION_ERROR`, `TIMEOUT`, `HARNESS_ERROR`,
`OPEN_QUESTION`, `NOT_RUN`.

Baseline relation (independent dimension):

- `KNOWN_FAILURE` — matches a frozen failure entry including recomputed signature
  (still a real semantic failure).
- `EXPECTED_MATCH` — not in baseline and currently matches.
- `NEW_FAILURE` — not in baseline and currently fails, including a `REQUIRED`
  case that degraded to `NOT_RUN`/`OPEN_QUESTION`/`TIMEOUT` or a pending/optional
  case that violated its obligation (drift).
- `UNEXPECTED_PASS` — frozen failure now matches (drift; requires review, entry
  is never auto-removed).
- `CHANGED_FAILURE` — frozen failure now has a different kind, contract, defect,
  or failure signature (drift).
- `UNRESOLVED` — allowed `OPEN_QUESTION` for executed adjudication-pending cases
  or allowed `NOT_RUN` for unavailable optional upstream evidence; not asserted.
- `HARNESS_ERROR` — tool/environment failure; exit code 2.

Modes and exit codes:

- `--mode strict`: uses the same static obligations; exits 1 while any `REQUIRED`
  case is not `MATCH` or any pending/optional case violates its obligation; exits
  2 for environment/argument/harness/required-upstream-evidence failures. Allowed
  unresolved cases are reported separately and are not passes.
- `--mode baseline`: compares to `batch1a-known-failures.json`; exits 0 only with
  no drift, no obligation violation, and no harness/environment error, printing
  `BASELINE MATCHED` plus `SEMANTIC FAILURES REMAIN: N`. The baseline is never
  auto-updated by the script.
- `--case <id>` (repeatable): partial execution. Blank-only `--case`, unknown IDs,
  missing requested results, or duplicate results exit 2; partial runs print
  `PARTIAL ...` wording and never claim a full `BASELINE MATCHED`. Selected
  known-failure signatures and obligations are still validated.
- `--require-prqlc`: exits 2 when matching `prqlc 0.13.14` is unavailable or when
  upstream observations are incomplete (e.g. any timeout, empty SQL, engine
  error, or partial 11/12 success). Complete explicit-rejection or executed
  observations still leave adjudication `PENDING`; no `UPSTREAM_CONFIRMED` label
  is emitted.

## 8.1 End-to-End Fault Injection

`scripts/test_semantic_contract_harness.py` seeds one real 801-case baseline run,
then injects faults through real runners and the real comparator/run evaluator:
FI-01 same-kind value worsening; FI-02/03 `REQUIRED` case degraded to
`NOT_RUN`/`OPEN_QUESTION`; FI-04..06 real SQLite mid-relation layout reorder,
`_mp_expr_99`, and `junk`; FI-07..09 structured lineage wrong target/extra
source/missing aggregated/opaque/incomplete; FI-10 `no_such_table` stage SQL
error; FI-11 lineage timeout; FI-12/13 upstream all-timeout, unavailable statuses,
engine error, empty SQL, explicit rejection, all-executed, and 11/12 partial;
FI-14 Unicode SQLite binding; FI-15 multiplication vs wildcard and dialect
evidence split; FI-16 known identity failure plus extra business column;
FI-17 equal-count swap `UNEXPECTED_PASS` + `NEW_FAILURE`; FI-18 stale stored
signature ignored; FI-19 raw duplicate IDs; FI-20 partial missing case/partial
known-failure validation; FI-21 legal T06 layout; FI-22 unordered multiset
reorder; FI-23 ordered row swap; FI-24 NULL/int/string/bool/float distinctions;
FI-25 malformed baseline declarations. Upstream fault runs are explicitly marked
`SIMULATED` and never recorded as real `prqlc` behavior.

Round 3 adds negative fault injections FI-26..FI-45 covering the five review
findings and the three-layer split:

- Scalar protocol: FI-26 extra row, FI-27 extra column, FI-28 wrong field name,
  FI-29 zero rows vs one-row NULL, FI-30 lost structure around a preserved
  wrong value.
- Structured lineage: FI-31 wrong source column under a correct
  `qualified_name`, FI-32 wrong `table_path`, FI-33 dangling `table_id`,
  FI-34 repointed `table_id` (Round 4 corrects its former alias-rename
  premise; the current checks are described in Section 11.8).
- Upstream diagnostics: FI-35 CLI argument error and FI-36 stdin error are not
  language diagnostics; FI-37 11-executed-plus-tool-failure and mixed
  diagnostic/tool failure.
- Dialect probes: FI-38 all probe-B target fields lost, FI-39 swapped sources,
  FI-40 wrong operator/constant, FI-41 forged fields in comments/strings.
- Separation: FI-42 semantic verdict independent of baseline presence/content;
  FI-43 old layout change combined with a new business error drifts;
  FI-44 undeclared extra business/helper columns rejected; FI-45 simulated
  repair is not forced into failure by a stale/wrong baseline.

## 8.2 End-to-End Positive Repair Injection (RI-01..RI-15, Scenarios B..H)

`scripts/test_semantic_repair_acceptance.py` first executes one real 801-case
baseline run for seed evidence, then replaces only selected compilations with
independently constructed correct SQL through in-memory compiler adapters
(`RepairCompiler` / `FixedSQLCompiler`). SQLite execution, case runners,
semantic evaluators, baseline comparator and run-level verdict are all real.
Produced results carry `notes.simulated = True` and
`notes.repair_injection = "SIMULATED_INDEPENDENT_SQL"`; they are never merged
into the real 801-case baseline or its counts.

RI coverage: RI-01 multiplication (D0/D1 × OPEN/CLOSED × VIEW/CTAS plus
VIEW/CTAS/INLINE/LET consumers, value 60); RI-02 constant overwrite; RI-03
chained arithmetic; RI-04 unary negation; RI-05 conditional CASE including NULL
condition; RI-06 T06 explicit alias with preserved legal anonymous old amount;
RI-07 window ranking with no exposed helper/stale amount; RI-08 LAG with
first-row NULL preserved; RI-09 re-ranked field `r` across materialized stages
(B03-B); RI-10 JOIN overwrite bound to `u.amount`; RI-11 LEFT JOIN NULL
preservation and aggregate ignoring NULL; RI-12 correct scalar aggregates
accepted; RI-13 real CLI structured lineage accepted and consistent ID
renumbering; RI-14 real control group plus real B04-01 left unchanged; RI-15
seven semantically equivalent SQL forms accepted.

Scenarios: B repaired `D0-OPEN-T01-C03-VIEW` gives MATCH and baseline
`UNEXPECTED_PASS` (partial strict exit 0, full baseline exit 1); C repaired OPEN
intermediate relation VIEW/CTAS; D known wrong value worsened to `-999999`
(`CHANGED_FAILURE`); E same first value with extra row/column
(`SHAPE_MISMATCH` -> `CHANGED_FAILURE`); F repaired known failure plus degraded
good case (`UNEXPECTED_PASS = 1`, `NEW_FAILURE = 1`, failure total unchanged);
G comparator-layer isolation (strict MATCH, frozen baseline
`UNEXPECTED_PASS`, no-entry `EXPECTED_MATCH`, poisoned baseline has no semantic
effect, baseline file hash unchanged); H full determinable OPEN repair set
(160 matrix + 32 mid all MATCH, partial strict exit 0, results marked
SIMULATED).

**Boundary:** real compiler behavior is unchanged. `B04-01-MID-VIEW` remains a
real `COLUMN_IDENTITY_MISMATCH` (SQLite case-insensitive collision is not faked
or repaired); OPEN T06 business binding and preserved anonymous old amount are
verified but R01 wildcard/alias adjudication remains `PENDING`; 192 simulated
results never enter the real 801-case statistics.

Frozen baseline for this batch (801 cases = 640 matrix + 64 mid + 97 special):
570 expected matches, 218 known failures (B03: 162 value + 42 identity; B04: 6
value + 6 identity + 2 shape), 13 unresolved. Inventory hash:
`88dcac440cc14d34548826d3144bdeb3785520c16abeb663b9f5d617a78657f2`.

## 9. Known Limitations and Out of Scope

- No schema-aware compilation exists: unreferenced unknown input columns cannot
  be enumerated, helper columns remain physically visible in open `*` output, and
  SQLite `:N` renaming of unknown columns is an `ENGINE_LIMITATION`.
- Batch 1A changes **no** production code (`sql/`, `semantic/`, `rq/`,
  `syntax/`, `lineage/`, CLI, SDK, `.mbti`, tests, CI, version). B03/B04 remain
  open; this batch establishes the measurement system only.
- Non-SQLite duplicate-name behavior is unverified (`COMPILE_SUCCESS` +
  `STRUCTURE_VERIFIED` only; no `ENGINE_EXECUTED`).
- Upstream `prqlc 0.13.14` is not configured in this environment; R01 upstream
  evidence is `NOT_RUN` and R01 adjudication remains pending. Simulated harness
  runs verify evidence classification only, not real upstream behavior.
- SQLite duplicate-column naming is version-dependent engine behavior; if a
  future SQLite changes it, baseline review is required.
- Residual verification risks: failure signatures could over-normalize if a
  new case legitimately uses a different anonymous/helper naming scheme; the
  lightweight SQL shape analyzer intentionally reports `UNKNOWN` on unsupported
  constructs rather than guessing; multiple simultaneous failures are captured
  as primary status plus findings/signature rather than separate case IDs;
  `R01` project-side observations are still pending architecture adjudication.

## 10. Round 3 — Semantic Contract, Execution Evidence, and Regression Baseline

Round 3 hardens the harness after an independent review found five false-pass
paths (R2-B01..R2-B05) and one architectural conflation: the audit baseline was
treated as the definition of correctness. The verification stack is now three
explicit layers, and each layer has a single responsibility.

1. **Semantic Contract (correctness).** Independent of the known-failure list.
   A case is judged against hand-written expected values, structural output
   contracts, scalar protocol, structured lineage consistency, upstream
   diagnostic evidence, and dialect probe contracts. `evaluate_scalar_result`,
   `mid_semantic_contract`, `classify_mid_layout`, `assess_binding`,
   `validate_lineage_doc`, `classify_upstream_compile_failure`,
   `analyze_sql_projection`, `verify_dialect_probe_shape` and
   `verify_sqlite_dialect_engine` are pure semantic functions: none reads
   `batch1a-known-failures.json` or any cached status.
2. **Execution Evidence.** Real SQLite (`sqlite3`), real CLI compilations, real
   `moonprql lineage --json` runs, real case runners and real comparator input
   capture `observed` relations, `findings`, stage errors and timing. Missing
   tooling or failed stages stay `NOT_RUN`/`TIMEOUT`/`COMPILE_REJECTED`/
   `HARNESS_ERROR`; they never become business values.
3. **Regression Baseline.** `compare_baseline` compares the semantic outcome
   and observed signature against the frozen file and yields `KNOWN_FAILURE`,
   `EXPECTED_MATCH`, `NEW_FAILURE`, `UNEXPECTED_PASS`, `CHANGED_FAILURE`,
   `UNRESOLVED` or `HARNESS_ERROR`. It consumes the semantic layer's result and
   never influences it.

Corollaries:

- **Semantic checks do not read the baseline.** FI-42 and Scenario G show that
  strict mode, partial runs and even a poisoned or absent baseline entry do not
  change a case's semantic status. Only the baseline *relation* changes:
  repaired-known-failure becomes `UNEXPECTED_PASS`; unlisted-good stays
  `EXPECTED_MATCH`.
- **A real repair is dual-visible.** Fixing a known failure must simultaneously
  yield `MATCH` under `strict` and `UNEXPECTED_PASS` under `baseline`; neither
  outcome can suppress the other. `UNEXPECTED_PASS` is a review signal, never
  auto-accepted or auto-removed.
- **Wrong layout is defect evidence, not target.** The semantic target for
  materialized MID relations is `id, amount, dept` (T06:
  `id, _expr_0, dept, amount`). Recognized legacy variants (`amount:1`,
  `_mp_expr_0` leading) only drive precise `COLUMN_IDENTITY_MISMATCH` findings;
  other layouts are `SHAPE_MISMATCH`. See Section 4.1.
- **Legitimate physical variants.** Canonical target, legacy_open_shadow,
  legacy_open_window_shadow and the T06 anonymous layout are explicitly
  enumerated. Nothing accepts an arbitrary extra column or arbitrary `_expr_N`/
  `_mp_expr_N` name; T06's anonymous name is permitted only in the exact T06
  layout with the old `amount` value preserved.
- **Scalar protocol.** Single-row single-column aggregates are checked with a
  dedicated protocol (`columns`, `rows`, `row_count`, `column_count`,
  `row_widths`, `has_value`, `value`, `value_type`, `null_ok`, `structure_ok`,
  `findings`). Multi-column, multi-row, wrong field name, or zero-row versus
  one-row-NULL results are shape failures, not `rows[0][0]` picks (B01 / FI-26..30).
- **Lineage structural consistency.** Source entries must agree with an
  independent expected specification (relation path, alias, column, role, kind,
  wildcard, qualified name) and a `source_tables` catalog on `table_id`.  Round 4
  corrects the Round 3 assumption that an arbitrary JSON alias/qualified-name
  rewrite or `table_ref_id == table_id` was legitimate; see Section 11 (B02 /
  FI-31..34, FI-56..59, RI-28..35, RI-38).
- **Upstream diagnostic classification.** Only positive structured diagnostic
  evidence (structured header, quoted source line, span/position marker, no
  tool-failure markers) counts as `UPSTREAM_REJECTED`. CLI argument errors,
  stdin/permission errors, missing tooling, timeouts and empty SQL are tool or
  harness failures and produce `COMPILE_ERROR`; with `--require-prqlc` they exit
  2 instead of 0 (B03 / FI-35..37).
- **Dialect probe contracts.** Probes are checked against structural contracts
  (probe A wildcard or explicit `amount * 2 AS amount`; probe B exactly
  `x <- id`, `X <- amount` with correct expressions), tokenized to ignore
  comments/strings, and for `sql.sqlite` verified against real execution
  columns and rows. For the other 12 dialects `STRUCTURE_VERIFIED` is only a
  lexical projection proof with `engine_status = NOT_EXECUTED`; no claim about
  their engines' duplicate-name or case behavior is made (B04 / FI-38..41).
- **B04 remains undecided.** The SQLite case-insensitive collision (`x`/`X`,
  `amount`/`AMOUNT`) is still an open architecture choice between rewriting and
  diagnostics; the harness records it and verifies the control group (`x`/`xx`)
  but does not fake a repair (RI-14, FI-04..06).
- **Real CLI evidence vs. simulated repair SQL.** `_build/cli-stage/moonprql.exe`
  is used for all real compilations, SQL execution and lineage. Positive repair
  RI/scenarios use in-memory compiler adapters that return independently written
  SQL; this is clearly labelled simulated injection, marked in every result's
  `notes` (`simulated`, `repair_injection`), and excluded from the real 801-case
  baseline statistics. Real baseline runs still show the production compiler's
  actual 570 MATCH / 218 known failures / 13 unresolved state.
- **801 real cases vs. new self-tests.** The 801-case baseline count (640
  matrix + 64 mid + 97 special) is only the real production run. The 12
  self-test groups, 60 FI groups (round 4 adds FI-46..60), 42 RI groups
  (round 4 adds RI-23..42) including Scenarios B..H are harness validation
  cases; their synthetic results (including 160 matrix + 32 mid repaired
  results, renumbered lineage documents and any upstream mocks) are never added
  to that count.
- **Baseline migration and human review.** Only the 32 MID OPEN
  `failure_signature.expected` payloads were migrated to the semantic target
  (Section 7.2), deterministically and with zero changes to IDs, kinds,
  contracts, observed evidence or schema. The `round3_migration` record makes
  the change auditable; any future baseline change requires explicit human
  review and is never auto-accepted.

## 11. Round 4 — Finite SQL Query Structure, Lineage Identity Model, and Complete-Run Guards

Round 4 closes the three Round 3 review findings without changing production
compiler code, the 801-case inventory, obligations, the frozen baseline or
`_build/cli-stage/moonprql.exe`: Blocking-01 (dialect probe validation lacked
complete source binding and full statement consumption), Blocking-02 (lineage
validation conflated physical table identity with relation-reference identity)
and Non-blocking-01 (incomplete failure-statistics accounting). It also adds
positive repair/legal-variant injection, negative fault injection, complete
801-case end-to-end anti-bypass checks, and self-invalidation tests for the
validation guards.

### 11.1 Finite query structure contract

`scripts/test_sqlite_column_identity.py` now has a single conservative SQL
structure parser used by both dialect probes:

- `_tokenize_sql` produces `WORD`, `IDENT`, `STRING`, `NUMBER`, `PUNCT`, `OP`
  tokens. It handles plain identifiers, double-quoted identifiers
  (`"..."` with `""` escape), backtick identifiers (`` `...` `` with doubled
  backtick), SQL Server bracket identifiers (`[...]` with `]]` escape), line
  and block comments, string literals separate from identifiers, parenthesis
  depth, whitespace/newlines and a trailing semicolon. Unterminated strings,
  quoted identifiers or comments return no tokens (conservative failure).
- `parse_query_shape(sql)` returns a `QueryShape` with `status` (`OK`,
  `UNSUPPORTED`, `DISALLOWED`), `projection_items` (kind, alias/output name,
  expression tokens, `expression_kind`, `references`, `column_reference`,
  `wildcard_reference`, qualifier), `source_relation_path`, `source_alias`,
  `visible_qualifiers`, `select_modifiers`, `trailing_clauses`,
  `consumed_all_tokens`, `findings`, `unsupported_reason` and `raw_tokens`.
  It consumes the whole token stream; there is no `contains`, `split("FROM")`
  or keyword-regex shortcut.
- `verify_dialect_probe_shape(sql, probe)` maps `UNSUPPORTED` to
  `STRUCTURE_UNCERTAIN` (`structure_uncertain:<reason>` plus shape findings),
  `DISALLOWED` to `STRUCTURE_MISMATCH`, and only an `OK` shape with zero
  findings to `STRUCTURE_VERIFIED`.
- Probe A accepts the historical wildcard form
  (`*, amount * 2 AS amount`, wildcard first and one computed `amount` item)
  or the repaired explicit form (`id, amount * 2 AS amount, dept`), with legal
  qualifiers, aliases, parentheses, whitespace and identifier quoting. A
  double-column expression is recognised structurally (`expression_kind =
  double_column` referring to `amount`), not by mere occurrence of `amount`,
  `2` or `*`.
- Probe B requires exactly two ordered aliased items, case-preserved `x <- id`
  and `X <- amount`, with the source columns bound to the expected relation,
  no wildcard, no extra item and no source swap. Closing comments and trailing
  semicolons are consumed; comments and strings containing SQL keywords do not
  create real clauses.

### 11.2 Source path and alias visibility

The independent expected source for both fixed probes is the single relation
path `["t"]`. The validator compares the complete path, not the last segment:
`FROM other.t`, `FROM catalog.schema.t` and quoted multi-segment paths are
`probe_source_relation_mismatch`. `FROM (SELECT ...)` and joins/multiple
sources are rejected.

Visibility rules:

- `FROM t`: visible qualifier is `t`; `id`, `t.id`, `*`, `t.*` are legal.
- `FROM t AS a` and `FROM t a`: the visible qualifier is `a` only; `id`,
  `a.id`, `*`, `a.*` are legal, while `t.id`, `t.*`, `q.id`, `q.*` are
  unbound-qualifier mismatches. The original table name is not silently kept
  visible when an alias is declared.
- Qualifiers are checked on wildcard items, direct columns, arithmetic
  operands, nested parentheses and across mixed items in one projection;
  each distinct unbound qualifier produces a finding naming it.
- Quoted identifiers are not case-folded. Unquoted words compare ASCII-fold;
  an identifier token and a word token match only by exact text unless both
  are unquoted words. Probe B alias text `x` versus `X` remains distinct.

### 11.3 Token consumption and unsupported structures

The parser classifies everything outside the fixed single-source row-preserving
projection conservatively:

- `DISTINCT`, `TOP`, `WHERE`, `GROUP BY`, `HAVING`, `QUALIFY`, `ORDER BY`,
  `LIMIT`, `OFFSET`, `FETCH`, `WINDOW`, `UNION`/`INTERSECT`/`EXCEPT`, `JOIN`
  forms, comma-separated sources, subqueries, multiple statements and
  unconsumed trailing tokens are `DISALLOWED` -> `STRUCTURE_MISMATCH`
  (`sql_trailing_clause:*`, `sql_set_operation:*`, `sql_join_clause:*`,
  `sql_multiple_source_relations:comma`, `sql_multiple_statements`,
  `sql_unconsumed_trailing_tokens`, ...). `LIMIT 999999` is not treated as
  equivalent to the original query, and `WHERE 1=1` is conservatively
  rejected rather than simplified.
- Unclosed strings/comments/quoted identifiers, unbalanced parentheses, empty
  projection/items, malformed items, `WITH` CTEs, projection subqueries,
  unsupported `FROM` shapes and dangling dots are `UNSUPPORTED` ->
  `STRUCTURE_UNCERTAIN` (`unbalanced_parens`, `subquery_in_projection`,
  `cte_not_supported`, `dangling_qualifier`, ...). `STRUCTURE_UNCERTAIN` can
  never become `MATCH`, `NOT_RUN` or an allowed unresolved case.
- Comments/strings are lexed before clause analysis, so keywords inside them
  do not create or hide clauses.

### 11.4 `STRUCTURE_VERIFIED` versus real database execution

Structure verification is the semantic contract; it is not evidence of
runtime behaviour:

- `sql.sqlite` probes are additionally executed in a real in-memory SQLite
  database. `verify_sqlite_dialect_engine` checks result columns, rows, row
  count and engine binding (`CLEAN`, `LEGACY_AMOUNT_SHADOW`,
  `CLEAN_QUERY_OUTPUT`, unexpected layout). Both structure and execution
  obligations must hold for `MATCH`; an engine execution error stays
  `SQL_EXECUTION_ERROR` and does not get downgraded to a structure finding.
- The other 12 dialects execute no SQL: they keep real CLI compilation plus
  finite structure verification with `engine_status = NOT_EXECUTED`. No claim
  is made about their runtime duplicate-name or case behaviour.
- Historical wildcard Probe A layouts are structurally recognised for `t.*`/
  `a.*`/bare `*`, but SQLite execution records `LEGACY_AMOUNT_SHADOW` with a
  conflicting duplicate `amount` column; this does not adjudicate R01, which
  remains `PENDING`.

### 11.5 Physical table identity, relation-reference identity, column source identity, and qualified name

Lineage validation now separates four concepts:

1. **PhysicalTableIdentity**: `source_tables` maps `table_id` (non-negative
   integer, never a Python `bool` or string) to a physical path. Duplicate IDs,
   duplicate paths, conflicting `(table_id, path)` mappings, unknown IDs,
   mismatched `table_path` and bad source-table kinds are rejected.
2. **RelationReferenceIdentity**: `table_ref_id` is an independent
   non-negative integer identifying one relation reference instance in a
   query. Every source record in the covered fixed cases must carry it when
   `require_table_ref_id` is set (`extern_table`). One reference ID must bind
   to exactly one `(table_id, path, alias)` (`lineage_table_ref_conflict`); one
   expected logical reference must use exactly one reference ID
   (`lineage_split_reference_instance`); different logical references must not
   share a reference ID (`lineage_shared_reference_instance`).
3. **ColumnSourceIdentity**: `(relation reference instance, column, role,
   kind, is_wildcard, qualified_name)`; output columns are checked by index,
   name, count, sources, transforms, opaque/incomplete/wildcard; predicate
   sources are checked separately. Comparison uses `Counter`/multiset
   signatures, never a set that would silently collapse duplicate entries or
   distinct instances.
4. **QualifiedName**: for the verified `extern_table` interface the real
   serialization constructs it as
   `'.'.join(table_path) + "." + ("*" if is_wildcard else column)` (see
   `lineage/types.mbt`). It is **not** `table_alias + "." + column`: a real
   single-table alias query `from a=t\nselect {x=a.amount}` yields
   `table_alias = "a"`, `table_path = ["t"]`, `qualified_name = "t.amount"`.
   Rules for unverified source kinds are not invented.

Real CLI evidence for the identity model:

- `LINEAGE-T01`: `table_id=0`, `table_ref_id=0`, alias `t`, column `amount`,
  `qualified_name="t.amount"`.
- `LINEAGE-JOIN`: output `s` from `u.amount` (`table_id=1`, `table_ref_id=1`,
  alias `u`); predicates `t.id` (`0,0`, alias `t`) and `u.k` (`1,1`, alias `u`).
- Real double-alias join `from a=t join b=u (a.id == b.k) select {amount =
  b.amount} aggregate {s = sum amount}`: output `(table_id=1,
  table_ref_id=1, alias=b, qualified=u.amount)`, predicates `a.id (0,0,t.id)`
  and `b.k (1,1,u.k)`.
- Real self-join `from a=t join b=t (a.id == b.id) select
  {x=a.amount,y=b.amount}`: both columns have `table_id=0`,
  `table_path=["t"]`, `qualified_name="t.amount"`, with `table_ref_id` 0/1
  and aliases `a`/`b`; predicates `a.id` (ref 0) and `b.id` (ref 1).

### 11.6 Independent `table_id` and `table_ref_id` numbering spaces

The validator never assumes `table_ref_id == table_id`. Physical table IDs and
reference instance IDs are independent namespaces. Consistent relabelling in
either space—or both with different values—is accepted when the mapping stays
consistent: e.g. physical IDs `7, 9` with reference IDs `21, 34`; permuting
reference IDs `0<->1` across a self-join's outputs and predicates; or physical
ID `42` with reference ID `99`. Missing, `null`, bool or string reference IDs
are rejected when the contract requires complete reference evidence. These
relabellings are simulated internal edits of real CLI documents
(`SIMULATED_RENUMBERING`), not production compiler repairs.

### 11.7 Fixed expected sources are defined independently

`LINEAGE_SPECS` (and self-join fixtures) are defined with
`build_lineage_spec(query, relations, outputs, predicate_sources)` using
hand-written expected relations (logical key, table path, alias), expected
outputs (index, name, sources with relation key/column/role/kind/wildcard and
explicit path-derived `qualified_name`, required transforms) and expected
predicates. Expected copies are compared with actual source entries using the
six-field signature above. The validator never reads an alias or qualified
name from the document under test to construct its own expectation, and the
harness fixture factory requires an explicit `table_ref_id` and derives
`qualified_name` from the table path, not the alias.

### 11.8 Legitimate alias rewrite versus forged JSON

The old FI-34 premise ("renaming `table_alias` and `qualified_name` in an
already-generated JSON document is a legitimate alias rename") was wrong and
has been replaced:

- **Rejected forgeries** (original PRQL and expected spec unchanged): changing
  only `table_alias` (`lineage_source_unexpected_source_relation`), only
  `qualified_name` (`lineage_source_qualified_name_inconsistent`), or both
  together (both findings) is rejected; FI-56 injects both into the full 801
  run and blocks it.
- **Accepted legitimate alias changes** come from real aliased PRQL validated
  by independent specs: real single-table alias `x=a.amount` (`a`/`t.amount`),
  real double-alias join, and real self-join (RI-28..31). FI-34 now checks the
  real-table mapping rejection, independent physical renumbering acceptance,
  and alias/qualified forgeries.

### 11.9 Round 4 FI and RI coverage

Negative FI (Round 3 FI-01..45 retained; FI-34 corrected; new FI-46..60):

- FI-46 D-F01..F05: 10 unbound/mixed/alias-shadowing variants + 5 quoted
  variants + all 13 dialect Probe B unbound-qualifier probes (structure
  mismatch; SQLite also rejects at engine boundary).
- FI-47 D-F06..F11: 15 source-path/WHERE/LIMIT/OFFSET/FETCH/TOP variants plus
  two complete-801 SQLite injections with real row-loss evidence (WHERE 1=0
  returns 0 rows, LIMIT 1 returns 1 row).
- FI-48 D-F12..F14: 10 set-operation/row-count modifier variants; SQLite
  `UNION ALL` real duplicate-row evidence (8 rows).
- FI-49 D-F15..F16: 10 join/multiple-source/GROUP BY/HAVING/QUALIFY/ORDER/WINDOW
  variants.
- FI-50 D-F17..F19: 13 multi-statement/trailing-token/malformed-structure
  variants (7 mismatch + 6 uncertain).
- FI-51 D-F20/F21: 7 control/disguised variants, real SQLite wrong-binding
  evidence (`SELECT id AS x, id AS "X" FROM t` rows `[[1,1],...]`), and full
  801 drift with `injection_count=2`.
- FI-52..FI-55: the four complete-801 dialect negative flows—Probe B unbound
  `q` (`sql.postgres-B`), Probe A `WHERE 1=0` (`sql.sqlite-A`), Probe A
  `other.t` (`sql.postgres-A`), Probe A `UNION ALL` (`sql.mysql-A`).
- FI-56/FI-57: complete-801 lineage negative flows—LINEAGE-T01 forged alias +
  `bogus.amount`, and LINEAGE-JOIN output/predicate reference-instance
  conflict. The target case becomes `COLUMN_IDENTITY_MISMATCH`/`NEW_FAILURE`;
  the linked agreement case changes its failure signature from a frozen
  failure to `CHANGED_FAILURE` and is checked as such.
- FI-58 L-F01..L-F18: 25 pure structural variants (alias/qualified forgery,
  duplicate table IDs, reference collapse/split/cross-instance alias,
  missing/duplicate/extra sources, bad IDs/types, wrong column/role/kind/
  wildcard, missing required fields, bad table kind/path/alias, forged
  predicate qualified names) plus 6 additional official-case complete-801
  injections (3 T01, 3 JOIN).
- FI-59: independent self-join lineage fixture (not part of the 801 inventory;
  real CLI document validated by its own spec, 10 negative variants rejected
  through `validate_lineage_doc` and `evaluate_lineage`).
- FI-60: complete-injection guard self-tests (unchanged replacement, unknown
  target, duplicate IDs, injection-count miss, wrong expected status, valid
  control remains green and unmutated, known-failure repair classified
  `UNEXPECTED_PASS` rather than a fake pass).

Positive RI (Round 3 RI-01..22 / Scenarios B..H retained; new RI-23..42):

- RI-23: D-R01..R05 wildcard/explicit projection and legal aliases, real
  structure + real SQLite execution columns/rows and mid-runner evidence
  (historical wildcard layouts keep known identity failure; clean explicit
  layouts MATCH).
- RI-24: D-R06..R09 explicit aliases, parentheses, whitespace/multiline
  formatting, comments, comments containing `WHERE`/`LIMIT`/`UNION`, trailing
  semicolon (7 variants, all clean SQLite execution).
- RI-25: D-R10..R12 Probe B qualified/aliased forms, double-quoted/backtick/
  bracket identifier forms for Probe A and B, and `]]`/`""`/doubled-backtick
  escape tokenization (10 variants).
- RI-26: D-R13 all 13 dialects × 2 probes = 26 real CLI outputs
  `STRUCTURE_VERIFIED`; 26 real dialect results MATCH; exactly 2 SQLite
  `ENGINE_EXECUTED` and 24 `NOT_EXECUTED`.
- RI-27: D-R14 5 self-chosen legal equivalents (semicolon, parentheses,
  comments, multiline/aliases) verified and executed.
- RI-28..RI-31: L-R01..L-R06/L-R10 real CLI T01, JOIN, single-table alias,
  double-table alias join, self-join; identity rows, same-physical/different-
  instance grouping and output/predicate instance consistency asserted.
- RI-32..RI-35: L-R07..L-R12 simulated physical-only, reference-only and dual-
  space renumbering; reversed predicate/source-table order; self-join
  reference permutation; far relabeling combinations—all accepted via
  `validate_lineage_doc` and `evaluate_lineage` (marked simulated).
- RI-36..RI-38: complete-801 positive injections—Probe A legal wildcard table
  alias (`sql.postgres-A`), Probe A explicit alias (`sql.sqlite-A`), Probe B
  qualified (`sql.postgres-B`), Probe B alias (`sql.sqlite-B`, plus MySQL
  backtick form), LINEAGE-T01 renumbering, LINEAGE-JOIN independent dual-space
  renumbering. Targets remain `EXPECTED_MATCH`, baseline exit 0, no drift,
  strict delta +0/-0; agreement cases stay `KNOWN_FAILURE`.
- RI-39: complete-801 known-failure repairs (`D0-OPEN-T01-C03-VIEW`,
  `MID-D0-OPEN-T01-VIEW`, `MID-D0-OPEN-T02-VIEW`, marked SIMULATED) produce
  `MATCH`/`UNEXPECTED_PASS`, strict removes exactly the target, baseline exit
  1, frozen baseline never auto-updated.
- RI-40: 9 guard self-invalidations (no-op replacement, unknown ID, duplicate
  IDs, count miss, unrelated-case change, polluted control, repair mislabeled
  as category-A pass, broken baseline infrastructure, missing coverage).
- RI-41: real control statistics asserted dynamically (570 MATCH, 168 VALUE,
  48 COLUMN_IDENTITY, 2 SHAPE, 12 OPEN_QUESTION, 1 NOT_RUN; B03 204, B04 14,
  total 218, strict 218, unresolved 13, drift 0, harness 0, complete 801,
  partial False).
- RI-42: statistics mutation tests: new MATCH-case failure, known failure
  repaired to MATCH, failure category change (VALUE->SHAPE), partial run,
  required unresolved and illegal unresolved, coverage missing/duplicate,
  defect-free confirmed failure (`UNSPECIFIED`), frozen baseline/current
  divergence; confirms `OPEN_QUESTION` and `HARNESS_ERROR` are not counted as
  real defects even with a defect label and simulated results are excluded
  from real counters.

### 11.10 Complete 801-case anti-bypass mechanism

Both harness and repair scripts build one real control group with
`collect_all_cases` using the real CLI (801 results, unique IDs, no missing or
extra IDs, no `HARNESS_ERROR`, baseline RC=0, strict RC=1, 218 known failures,
13 allowed unresolved) and reuse it read-only through `deepcopy` snapshots.
Injection occurs only at real boundaries:

- Dialect: `Compiler.compile` returns one replaced `CompileOutcome` for one
  explicit `(target, probe)`; the result travels through real `run_dialects`,
  real structure validation, real SQLite execution where applicable, and real
  `CaseResult` construction. Other 25 dialect results are compared
  canonical-JSON-equal to the control and the injector's hit counter must equal
  the expected injection count.
- Lineage: `lineage_runner` returns a deepcopy of the real CLI document with
  only the target field changed; evaluation runs through real
  `evaluate_lineage`/`validate_lineage_doc`, real `run_lineage_cases`, and the
  linked agreement paths. No pre-set failed `CaseResult` is constructed.

`assemble_full_injection` requires exactly 801 results, exact inventory IDs,
no duplicates, no `HARNESS_ERROR` in the control, replacement IDs equal to the
declared affected set, every replacement actually changes its canonical
payload, unaffected cases byte-identical, and control results not mutated.
`validate_full_injection` then runs the real `evaluate_run`/`evaluate_strict`/
`compare_baseline` path with `partial=False` and asserts: control baseline
green before and after; target is `REQUIRED`; target status matches expected;
baseline classifications equal control classifications plus the declared
delta; drift error count equals the changed-classification count and every
drift error names a changed ID; baseline `matched`/exit code consistency;
strict violation set equals control set plus/minus exactly the expected target
(never just RC=1); allowed unresolved set unchanged; strict exit consistent;
coverage/harness/upstream infrastructure errors are absent. Complete negative
flows cover the six required scenarios (FI-52..57) plus FI-47, FI-51, FI-58
and FI-60; complete positive flows cover the five required cases (RI-36..38);
known-failure repair (RI-39) verifies `UNEXPECTED_PASS` separately from
category-A equivalence. FI-60 and RI-40 prove the guards reject no-op,
unknown, duplicate, miss, wrong-status, polluted-control, unrelated-case and
infrastructure-broken inputs.

### 11.11 Statistics accounting

`build_run_statistics` is the single structured source used by console
printing and `--report` (additive JSON; baseline schema unchanged):

- `current_results`: total, `by_status`, `by_defect_and_status`,
  `by_defect_total` for confirmed semantic failures, plus `simulated_count`,
  `simulated_case_ids` and `real_*` counters that exclude `notes.simulated`.
- `frozen_baseline`: available, total, `by_defect_and_failure_kind`,
  `by_defect_total`, `by_failure_kind` computed dynamically from the frozen
  entries (loaded best-effort for statistics in strict mode too; it never
  participates in the strict verdict).
- `evaluation`: mode, exit code, strict violation count/IDs/by-status, allowed
  unresolved count/IDs/by-status, known/expected-match/unresolved counts, new
  failures, unexpected passes, changed failures/signature drifts, baseline
  drift count/errors, matched/invalid, coverage errors, harness error
  count/IDs, required upstream error.
- `coverage`: expected/result total/unique IDs/missing/extra/duplicate IDs/
  complete/partial; `upstream`: available/info; top-level `partial`.

Only confirmed failure statuses enter defect counters; `MATCH`,
`OPEN_QUESTION`, `NOT_RUN`, `HARNESS_ERROR` never count as known compiler
defects, a confirmed failure without a defect label goes to `UNSPECIFIED`, and
simulated results are visible in `current_results` but excluded from `real_*`.
Control-group table (dynamically generated, not hard-coded):

| Defect | VALUE | COLUMN_IDENTITY | SHAPE | Total |
|---|---:|---:|---:|---:|
| B03 | 162 | 42 | 0 | 204 |
| B04 | 6 | 6 | 2 | 14 |
| Total | 168 | 48 | 2 | 218 |

570 + 218 + 13 = 801; strict violations = 218; allowed unresolved = 13;
baseline drift = 0; harness errors = 0; partial = False.

### 11.12 Coverage added and not covered

Covered by Round 4: finite SQL structure verification for the two fixed probes
and all 13 dialect outputs; full relation-path/alias/qualifier/token
consumption checks; the corrected physical/reference/column/qualified lineage
identity model for T01, JOIN and real alias/self-join fixtures; complete-801
negative/positive/repair injections and guard self-tests; structured
statistics and its mutation tests.

Not covered: this is a finite validator, not a general SQL parser—arbitrary
joins, CTEs, subqueries, window/filter clauses, dialect-specific trailing
syntax or unlisted source kinds are conservatively rejected as
`STRUCTURE_MISMATCH` or `STRUCTURE_UNCERTAIN` rather than proven; only SQLite
has real database execution evidence, the other 12 dialects have
`engine_status = NOT_EXECUTED`; the independent self-join fixture is not part
of the 801 inventory; JSON alias rewriting is not an accepted alias-change
mechanism (only real aliased PRQL is); R01 remains `PENDING`; B03/B04
production failures (218) remain unfixed; upstream `prqlc 0.13.14` is
unavailable (`NOT_CONFIGURED`); Batch 1B has not started.

### 11.13 Round 4 validation commands and actual results

Run in this workspace with the real CLI
`_build/cli-stage/moonprql.exe` (SHA256
`3189d7d6a7ef61f84301792688675d8c836e13445666936444b76d9dfe3474c6`) and
frozen baseline SHA256
`8f7f0bb1977566166900e454cecfa26f9ce4f84858901c41ed14727e21970584`:

| Command | Result |
|---|---|
| `python -B scripts/test_sqlite_column_identity.py --self-test` | RC=0; SELF-TESTS PASSED (12 groups) |
| `python -B scripts/test_semantic_contract_harness.py --bin _build/cli-stage/moonprql.exe` | RC=0; END-TO-END FAULT INJECTION PASSED (60 FI groups: old 45 + new FI-46..60; FI-52..57 six full-801 negative injections, FI-58 6 official-case full-run injections + 25 structural lineage variants, FI-59 10 independent self-join negative fixtures, FI-60 guard self-tests; FI-46..51 parameterized dialect/lineage negative matrices) |
| `python -B scripts/test_semantic_repair_acceptance.py --bin _build/cli-stage/moonprql.exe` | RC=0; REPAIR INJECTION PASSED (42 RI groups: RI-01..22 + new RI-23..42, plus legacy SCENARIO-B..H checks; 10 complete-801 positive/repair case injections across RI-36..39 (1+4+2+3); RI-40 9 guard self-invalidations; RI-41 control statistics; RI-42 8 statistic mutations + exclusions) |
| `python -B scripts/test_sqlite_helper_isolation.py --bin _build/cli-stage/moonprql.exe` | RC=0; All SQLite helper-isolation checks passed |
| `python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode baseline [--report ...]` | RC=0; 801 cases; 570 EXPECTED_MATCH, 218 KNOWN_FAILURE, 13 UNRESOLVED; no new failures, no drift, baseline not modified; `BASELINE MATCHED`; report `case_count=801`, `partial=False` |
| `python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode strict [--report ...]` | RC=1 (expected with unmodified production code); 218 confirmed failures, 0 obligation violations, 13 allowed unresolved; failure set = 168 VALUE + 48 COLUMN_IDENTITY + 2 SHAPE |
| Independent Python check of baseline/strict `--report` JSON (system temp, no import of the harness statistics function) | Status, defect×failure-kind, known-failure set (218), unresolved set (13), coverage (801, unique 801, partial False), strict violation set (218), drift (0), and all 801 raw per-case results recomputed independently; console, JSON summary and raw results consistent; temporary reports deleted after check |
| `python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode baseline --case DIALECT-sql.postgres-A` | RC=0; `Case count: 1 (PARTIAL run; selected 1 of 801)`, `PARTIAL RUN: ... not a full baseline`, `partial=True`, `PARTIAL BASELINE COMPARISON OK ... (not a full baseline pass)` |
| `python -B scripts/test_sqlite_column_identity.py --bin _build/cli-stage/moonprql.exe --mode baseline --require-prqlc` | RC=2 (`ENVIRONMENT ERROR: prqlc 0.13.14 required but unavailable (NOT_CONFIGURED)`) |
| File/encoding/Git checks | only the four allowed files were modified on top of pre-existing workspace state; seven frozen files, CLI and baseline hashes unchanged; UTF-8, LF, trailing newline, no trailing whitespace, Python syntax OK; no commit/push/reset/checkout; no new dependencies or permanent data files |

Actual control statistics (from the baseline report): current and frozen both
`B03: COLUMN_IDENTITY_MISMATCH=42, VALUE_MISMATCH=162, TOTAL=204` and `B04:
COLUMN_IDENTITY_MISMATCH=6, SHAPE_MISMATCH=2, VALUE_MISMATCH=6, TOTAL=14`;
total 218; status distribution `MATCH=570, VALUE_MISMATCH=168,
COLUMN_IDENTITY_MISMATCH=48, SHAPE_MISMATCH=2, OPEN_QUESTION=12, NOT_RUN=1`;
strict violations 218; allowed unresolved 13; drift 0; harness errors 0;
partial False. These figures are generated from the actual run; they remain
"current known production failures", not resolved defects.

---

## 12. Round 5: target-dialect lexical policy and final Batch 1A closure

### 12.1 Scope of the finite dialect lexical policy

Round 5 adds a minimal immutable `DialectLexicalPolicy` for the fixed probe
contract.  It is not a general SQL parser and does not introduce a plugin
system or third-party parser.  The policy carries: the concrete target, the
allowed/ambiguous identifier quote styles, the binding comparison mode
(`postgres_effective`, `sqlite_fold`, `conservative`, `legacy_effective`),
the executable-comment policy, the line-comment mode and MySQL `#` comment
support.  Only rules needed by the fixed probes and supported by the target
documentation/real outputs are encoded.  All other cases are reported as
`STRUCTURE_UNCERTAIN` instead of being silently accepted.

### 12.2 Target propagation to the structure verifier

The real call chain is now:

`run_dialects -> verify_dialect_probe_shape(sql, probe, target) ->
parse_query_shape(sql, target) -> _lex_sql(sql, policy) -> identifier binding
and numeric verification -> QueryShape -> CaseResult -> evaluate_run`.

`del target` is removed.  `run_dialects` passes each concrete target to both
`verify_dialect_probe_shape` and `analyze_sql_shape`; the local helper
`probe_mismatch`/`verify_probe` accepts an explicit target; all 26 real CLI
dialect outputs are verified under their own target.  `target=None` remains a
compatibility entry for low-level self-tests only: it is conservative on
executable comments and ambiguous `--`, allows all quote token kinds, and is
not used by formal dialect runs.  FI-64 proves that dropping target passing
would change the mysql double-quote and postgres backtick results and fail
the dedicated assertions.

### 12.3 Ordinary comments vs executable comments

Lexical comment recognition happens only in real lexical context: quoted
strings (`'...'`), quoted identifiers (`"..."`, `` `...` ``, `[...]`) are
consumed atomically before comment recognition, and an ordinary block comment
is skipped as one unit so text inside it is never re-parsed.  MySQL
executable comments (`/*! ... */`, versioned `/*!80000 ... */`) and the
MariaDB executable form `/*M! ... */` are rejected with
`executable_comment_unsupported` -> `STRUCTURE_UNCERTAIN` for `sql.mysql`,
`sql.generic` and the compatibility entry.  The check is prefix-based, not a
`WHERE 1=0` text search, and does not depend on server version.  For targets
where `/*!` is an ordinary block comment (e.g. PostgreSQL), ordinary comment
rules apply.

### 12.4 Line comments and uncertain lexical structures

Line comments terminate at LF, CRLF, lone CR or EOF.  MySQL requires
whitespace/control after `--` (otherwise `--` is not a comment and the
following tokens remain visible to the parser); MySQL `#` comments are
supported only for `sql.mysql`.  For the compatibility entry, a `--` followed
by non-whitespace is reported as `line_comment_semantics_uncertain`; for
targets with standard `--` semantics the comment consumes to the line end.
Unterminated comments/strings/identifiers yield `sql_lex_failed` ->
`STRUCTURE_UNCERTAIN`.  No general SQL comment specification database is
implemented.

### 12.5 Fixed integer-multiplier contract

Both the old and repaired Probe A projection branches prove `amount * 2`
through `_is_numeric_two`/_parse_double_expression: only the raw ASCII token
spelling `2` (optionally wrapped in parentheses) is accepted, in either
operand order, qualified or unqualified.  Leading zeros, decimal forms,
exponent forms, suffixes, strings, very long literals and non-ASCII digits
are rejected as non-proven numeric literals (not as syntax errors); no
parser fallback to `2` exists.

### 12.6 Why float equivalence is forbidden

`float("2.0000000000000001") == 2.0` is true, and SQL numeric literal
typing/precision matters: SQLite returns `amount * 2` as integer and
`amount * 2.0` as real, with a real precision difference at
`9007199254740993` (`18014398509481986` vs `18014398509481984`).  Therefore
no `float`, `math.isclose`, epsilon, `round` or Decimal-only mathematical
comparison is used to prove the multiplier; RI-49 records the real SQLite
integer/real evidence separately from structure verification.

### 12.7 PostgreSQL quoted vs unquoted identifier binding

For `sql.postgres`, unquoted identifiers fold to lower-case and
double-quoted identifiers preserve exact spelling; binding compares effective
names (ASCII fold for unquoted, decoded spelling for quoted).  `FROM t AS
"A"` therefore binds `"A"` but not `A`/`a`, while `FROM t AS "a"` binds `A`
and `a`; `"A"` and `a`/`A` do not cross-bind.  The rule applies consistently
to the FROM relation path, source aliases, direct columns, computed
expressions and wildcard qualifiers.  PostgreSQL accepts only the
double-quote identifier form; backtick/bracket forms are rejected.  MySQL
uses backticks, SQLite accepts all three quote forms with ASCII-fold binding,
MSSQL accepts double quotes/brackets, and BigQuery/ClickHouse use their known
forms; other targets keep only proven rules and return `STRUCTURE_UNCERTAIN`
for cross-form case ambiguities instead of generalizing PostgreSQL semantics.
Output alias spelling is checked separately from relation binding.

### 12.8 Output alias contract vs relation binding

Relation/column binding and final output alias spelling are separate
obligations.  For PostgreSQL, an unquoted output alias folds to lower-case
(so `AS X` cannot preserve `X`), while a quoted `AS "X"` preserves it; Probe
B keeps `x` and `"X"`, and Probe A expects effective output `amount`.
For other dialects the existing output-spelling contract is retained.  This
does not claim that every non-PostgreSQL database runtime distinguishes `x`
from `X`; R01 stays `PENDING`.

### 12.9 Unsupported dialect semantics

The checker does not invent folding or comment rules for targets/settings it
cannot prove.  Unknown targets yield uncertainty for all quote forms;
ambiguous quote forms (e.g. MySQL double-quoted identifiers depending on
`ANSI_QUOTES`) and mixed quoted/unquoted case comparisons for conservative
targets return `STRUCTURE_UNCERTAIN`.  Non-SQLite targets remain
`engine_status = NOT_EXECUTED`; no database execution evidence is fabricated.

### 12.10 Added FI/RI and complete-801 injection ranges

- Negative FI: FI-01..60 preserved; new FI-61..65 cover executable comments
  and lexical context, numeric literal precision/type variants, PostgreSQL
  binding/quote negatives, target-propagation anti-regression, and complete
  801 negative injections N01..N12 (mysql executable comments, postgres
  numeric variants, postgres quoted-alias/wildcard/alias-case errors and a
  cross-category combination).  Each complete injection goes through real
  `Compiler.compile` boundary replacement, real `run_dialects`, real
  `evaluate_run`, strict violation-set deltas and baseline drift checks.
- Positive RI: RI-01..42 preserved (including 160+32 simulated repairs); new
  RI-43..49 cover legal comments/line endings, legal integer-two expressions,
  the PostgreSQL binding matrix, other-dialect regression and all 26 real CLI
  outputs, Windows console/subprocess encoding checks, complete 801 positive
  injections P01..P10, and the real SQLite integer/real precision experiment.

### 12.11 Windows console encoding compatibility

The harness keeps the Unicode fixture (`É`/`é` and SQLite ASCII-fold value
assertions) unchanged and configures only the current process stdout/stderr
with `errors="backslashreplace"`; it does not swallow exceptions, alter the
stream encoding, system locale or user environment.  RI-47 runs child
processes under default, UTF-8, GBK and ASCII environments with raw
stdout/stderr byte capture; the full harness is also run externally with
default, `-X utf8`, `PYTHONIOENCODING=gbk:strict` and `ascii:strict`.

### 12.12 Actual verification commands and results (Round 5)

Verified with the real CLI `_build/cli-stage/moonprql.exe` and frozen baseline
`8f7f0bb1977566166900e454cecfa26f9ce4f84858901c41ed14727e21970584`:

| Command | Result |
|---|---|
| `python -B scripts/test_sqlite_column_identity.py --self-test` | RC=0; 12/12 groups; lexical policy self-checks pass |
| `python -B scripts/test_semantic_contract_harness.py --bin _build/cli-stage/moonprql.exe` | RC=0; 65 FI groups (old 60 + FI-61..65) |
| `python -X utf8 -B scripts/test_semantic_contract_harness.py --bin _build/cli-stage/moonprql.exe` | RC=0; 65 FI groups |
| child process `PYTHONIOENCODING=gbk:strict` / `ascii:strict` full harness | RC=0; 65 FI groups; no `UnicodeEncodeError`, no truncated run; safe backslashreplace escapes |
| `python -B scripts/test_semantic_repair_acceptance.py --bin _build/cli-stage/moonprql.exe` | RC=0; 49 RI groups (old 42 + RI-43..49); 160+32 simulated repairs preserved; 10 complete-801 positive injections |
| `python -B scripts/test_sqlite_helper_isolation.py --bin _build/cli-stage/moonprql.exe` | RC=0; all helper-isolation checks pass |
| baseline / strict modes | baseline RC=0 (`BASELINE MATCHED`, 570 MATCH + 218 known failures + 13 unresolved); strict RC=1 (218 confirmed failures, 0 obligation violations, 13 allowed unresolved) |
| independent JSON report recomputation | 801 unique results, status/defect distribution, strict violation set 218, allowed unresolved 13, drift 0, coverage/harness errors 0, partial False; consistent with console and raw results |
| partial `--case DIALECT-sql.postgres-A` | RC=0; partial=True, 1 of 801 selected, explicitly not a full baseline pass |
| `--mode baseline --require-prqlc` | RC=2; `prqlc 0.13.14` `NOT_CONFIGURED` (no real upstream evidence) |
| file/encoding/Git checks | only the four allowed files modified on top of pre-existing workspace state; frozen files/CLI/baseline hashes unchanged; UTF-8, LF, trailing newline, no trailing whitespace, Python syntax OK; no commit/push/reset/checkout; temporary files cleaned |

Control statistics remain unchanged: 801 cases, status distribution
`MATCH=570, VALUE_MISMATCH=168, COLUMN_IDENTITY_MISMATCH=48, SHAPE_MISMATCH=2,
OPEN_QUESTION=12, NOT_RUN=1`; defect totals B03=204, B04=14, total 218; strict
violations 218; allowed unresolved 13; drift 0; harness errors 0; partial
False.  These are current production failures, not repaired defects.

### 12.13 Remaining limitations

This remains a finite structure verifier, not a general SQL parser or
dialect compatibility engine.  The target lexical policies cover the fixed
probes and real CLI outputs only; exotic legal comments/quoting outside the
listed forms return `STRUCTURE_UNCERTAIN`, and mixed cross-form case binding
for non-PostgreSQL conservative targets is intentionally not assumed.
Only SQLite has real database execution evidence (12 other targets remain
`NOT_EXECUTED`); `prqlc 0.13.14` is unavailable (`NOT_CONFIGURED`); R01 is
still `PENDING`; B04 case-collision adjudication remains pending architecture
review; the 218 production semantic failures are unfixed; Batch 1B has not
started; this work awaits independent architecture review and does not
declare Batch 1A accepted or releasable.

### 12.14 Round 5.1: PostgreSQL nested block comments and zero-length identifiers

Two local lexical gaps found in adversarial review are closed inside the
existing finite policy (new policy flags `nested_block_comments` and
`reject_zero_length_delimited_identifiers`, enabled only for `sql.postgres`;
other targets keep their Round 5 rules):

1. PostgreSQL block comments use an iterative delimiter-depth scan
   (`depth` starts at 1; each contiguous `/*` increments, each `*/`
   decrements; a single forward cursor, O(n) time, O(1) extra state, no
   recursion).  Only the actual delimiter pairs change depth.
2. Inside a block comment, `--`, `#`, quotes and newlines have no lexical
   meaning; they never start a line comment, string or identifier scan.
3. After the outermost `*/` the scanner resumes normal SQL tokenization, so
   valid clauses after a nested comment (`WHERE`, `LIMIT`, `ORDER BY`, ...)
   are again seen by the full `QueryShape` contract instead of being hidden.
   Quoted strings/identifiers remain atomically consumed before comment
   recognition, so `'/* text */'` and `"/* name */"` never open a comment.
4. An unclosed block comment (including inner-closed/outer-open) is a lexical
   failure `unterminated_block_comment` -> `STRUCTURE_UNCERTAIN`, never a
   silent pass at EOF.
5. PostgreSQL zero-length quoted identifiers (`""`) are rejected at token
   creation with `zero_length_delimited_identifier` -> lexical failure ->
   `STRUCTURE_UNCERTAIN` in every position (table, alias, column, qualifier,
   output alias, wildcard qualifier, expression).  The check uses the decoded
   text length, not `strip()`.
6. Non-empty names are unaffected: `" "` (one space), `""""` (one double
   quote), `"a""b"` and comment-like names such as `"/*name*/"` stay valid
   and preserve Round 5 escaping/binding.  Empty string literal `''` is still
   a legal `STRING` token and is not conflated with an empty identifier.
7. Round 5.1 adds FI-66..67 and RI-50..51 (with FI-01..65 and RI-01..49
   preserved): 7 nested-comment trailing-clause negatives (WHERE/LIMIT/ORDER,
   LF/CRLF, Probe A/B) and 3 unclosed forms; 9 PostgreSQL empty-identifier
   positions plus lexer token-kind checks; 9 legal nested/ordinary comment
   forms (including depth-128), 6 legal non-empty quoted-identifier forms and
   the `''` vs `""` token separation; plus 8 complete-801 negative injections
   N01..N08 and 8 complete-801 positive injections P01..P08 through the real
   `Compiler.compile` boundary.  A cross-target control confirms nested
   commentary is not generalized to MySQL.

Actual Round 5.1 verification with the frozen CLI and baseline:

| Command | Result |
|---|---|
| `python -B scripts/test_sqlite_column_identity.py --self-test` | RC=0; 12/12 groups; new lexical self-checks pass |
| `python -B scripts/test_semantic_contract_harness.py --bin _build/cli-stage/moonprql.exe` | RC=0; 67 FI groups; full nested/empty matrices and N01..N08 |
| `PYTHONIOENCODING=gbk:strict` / `ascii:strict` full harness | RC=0; 67 FI groups each; no `UnicodeEncodeError` |
| `python -B scripts/test_semantic_repair_acceptance.py --bin _build/cli-stage/moonprql.exe` | RC=0; 51 RI groups; 160+32 simulated repairs preserved; P01..P08 |
| `python -B scripts/test_sqlite_helper_isolation.py --bin _build/cli-stage/moonprql.exe` | RC=0; all helper-isolation checks pass |
| baseline / strict modes | baseline RC=0 (`BASELINE MATCHED`, 570 + 218 + 13); strict RC=1 (218 confirmed failures, 0 obligation violations, 13 allowed unresolved) |
| independent JSON recomputation | 801 unique IDs; status/defect distribution, strict violations 218, allowed unresolved 13, drift 0, coverage/harness errors 0, partial False |
| `--mode baseline --require-prqlc` | RC=2; `prqlc 0.13.14` `NOT_CONFIGURED` |

Control statistics remain unchanged (B03=204, B04=14, total 218; 13 allowed
unresolved; 0 drift).  This is still only lexical/structural evidence for
PostgreSQL, not real PostgreSQL execution evidence; the 218 production
semantic failures remain, R01 remains `PENDING`, B04 remains pending
architecture adjudication, Batch 1B has not started, and Batch 1A is not
declared accepted or releasable here.

## 13. Batch 1B — Schema-Aware Compilation, Column Identity Propagation, and Overwrite Semantics

This section is additive; Sections 1–12 and their Batch 1A evidence are
unchanged.  Batch 1B adds an optional closed schema catalog as a compile-time
input and repairs the root causes behind the `B03` overwrite family (B03-A/B/C/D
and same-group `derive` overwrites) **when a schema is supplied**.  The
frozen Batch 1A 801 baseline (570 expected matches, 218 known failures,
13 unresolved) is preserved without a schema, and the no-schema path still
carries the 218 frozen Batch 1A semantic failures.  Section 13's statement
that the no-schema path is behaviorally identical is calibrated by Section 15
(Compatibility-01): Round 2/3 stage-entry `derive` binding also improves a
narrow class of schema-free queries whose explicit projection formed a closed
relation; it is not a claim that every schema-free output is unchanged from
the pre-Batch-1B compiler.

### 13.1 Production pipeline and closed/open table contract

Schema is consumed inside the real compiler pipeline, not via Python
pre-processing, string substitution, test-only SQL rewriting, or synthetic
`select` injection into PRQL:

```text
PRQL Source + optional SchemaCatalog
  -> syntax Parser
  -> semantic Resolver (schema lookup, Frame/CID/Source binding)
  -> rq Query (table_id / table_ref_id / column_id + origin)
  -> lineage / sql Anchor-Split Planner & Explicit Projection
  -> Dialect SQL
```

- A table listed in the catalog is **closed**: its columns are exactly the
  declared list in declared order. `*` expands to those columns; overwriting a
  business column produces an explicit projection; any undeclared column is
  `undefined_ident`.
- A table not listed keeps the existing **OPEN** wildcard semantics.  A partial
  catalog (some tables listed, others not) is valid, and an empty catalog is
  equivalent to no schema.
- Catalog keys use structured path segments with a length-prefixed encoding:
  `["shop","orders"]` (two segments) is never conflated with `["shop.orders"]`
  (one segment).
- Under a closed schema, resolution never infers helper/identity columns from
  `_expr_*` or `_mp_expr_*` naming patterns.  User columns with such names
  (including `_expr_0`, `_mp_expr_0`, `price:usd`, `amount:1`, `_mp_expr_0:1`)
  remain selectable; synthesized anonymous columns avoid them.

### 13.2 Schema validation and resource limits

`SchemaCatalog::validate` / `validate_with_limits` / `SchemaCatalog::from_json`
(shared by the resolver and CLI) reject:

- malformed JSON, non-object roots, missing/unknown root keys (only `tables`
  allowed), non-array `tables`, non-object entries, missing/unknown entry keys
  (only `path` and `columns` allowed), non-string items, and wrong types;
- empty `path`, empty path segments, empty `columns`, zero-length column names;
- duplicate table paths (including different column lists) and duplicate column
  names within a table;
- control characters (`< 0x20` or `0x7F`) in paths or column names;
- `SchemaLimits`: `max_tables=256`, `max_columns_per_table=1024`,
  `max_total_columns=8192`, `max_identifier_bytes=256` (UTF-8 bytes),
  `max_total_bytes=1_048_576`.

Column names containing spaces are valid and are never trimmed (a catalog entry
with the single-space column `" "` works end-to-end; `" "` is not silently
matched to another name).  All schema failures use `invalid_schema`; the CLI
maps them to exit `2` as invalid arguments.  Schema text is never interpolated
into generated SQL.

### 13.3 Overwrite semantics, qualified old sources, and self-joins

- `derive {amount = amount * 2}` on a closed `t(id, amount, dept)` emits an
  explicit projection `id, amount * 2 AS amount, dept` (no `*`) and computes the
  sum from the new values.
- `select {*, amount = id}` produces `id, amount AS _expr_0, dept, id AS amount`
  (old business column preserved as an anonymous column; new `amount` owns the
  business name; the schema-verified intermediate layout is
  `id, _expr_0, dept, amount`).
- Same-group `derive` reads original input columns and evaluates left-to-right:
  `derive {amount = amount * 2, other = amount + 1}` computes `other` from the
  old `amount`, while `derive {a = salary + 100, b = a * 2}` chains within the
  group.  A second `derive` stage sees the overwritten `amount`.
- The original qualified source (`t.amount`) stays addressable after an
  overwrite until an explicit projection closes the source:
  `derive {amount = amount * 2} | select {old = t.amount, new = amount}`
  returns old and new values.  After an explicit `select` (for example
  `select {id, amount, dept}`), a later `t.amount` reference is
  `undefined_ident`.
- Window/aggregate/sort/take splits preserve overwrite identity: for example
  T07/T08 outputs and `sort {-amount} | take 3 | derive {amount = amount * 2}`
  project the overwritten column and let downstream CTEs bind the new value.
- Self-join aliases instantiate distinct `table_ref_id`s under the same
  `table_id`, with distinct column ids and qualified source bindings
  (`t AS a INNER JOIN t AS b`, same table id, different ref ids/CIDs).
- LEFT JOIN unmatched rows yield `NULL` for overwritten right-side values;
  INNER/LEFT duplicate right rows are preserved; partial-schema JOINs keep
  `*` for OPEN sides and expand closed sides.

### 13.4 CLI contract

`--schema-json <JSON>` (and `--schema-json=<JSON>`) is accepted by `compile`,
`plan`, `resolve`, and `lineage` (including `lineage --detailed`).  Without the
flag the legacy schema-free resolution is used and the frozen 801 baseline is
preserved (see Section 15.5 for the Compatibility-01 calibration: some
explicit-projection `derive` queries without schema changed from the wrong
101 to the correct 19/5/27/13 as a deliberate correctness fix).  Repetition, missing/empty values, and
invalid catalogs exit `2`; schema-induced unknown columns exit `1` with
`undefined_ident`; commands that do not support the flag (`parse`, `fmt`,
`targets`, `version`, `help`) reject it with exit `2`.  `--error-format json`
still emits NDJSON diagnostics for these failures.

### 13.5 Schema-aware acceptance evidence (Channel C)

New script `scripts/test_sqlite_schema_identity.py` imports the frozen Batch 1A
script read-only, compiles every query through the real candidate CLI
(`_build/cli-batch1b/moonprql.exe`, SHA256
`f6fa0c5ad3589ffe93f697f1d1d2b5a7495442d977e665f698a58410fe99092e`), and uses
two independent VIEW/CTAS compilations: stage A is compiled with schema,
materialized, and its physical layout read from SQLite; stage B is recompiled
against that verified intermediate schema; a schema-unaware recompilation of
stage B also verifies that schema-aware products are readable by plain
consumers.

| Suite | Result |
|---|---|
| 640-case schema-aware differential matrix | 640/640 `MATCH`; 640/640 audits OK |
| Schema-unaware downstream consumers over schema-aware VIEW/CTAS products | 320/320 OK |
| 64 materialized intermediate relations | 64/64 `MATCH` |
| B03 204-item clearing | 200 `FIXED_WITH_SCHEMA`; 4 `CONTRACT_REVIEW_REQUIRED`; 0 `STILL_FAILING`; 0 `NOT_EXECUTED` |
| Extra root-cause + CLI diagnostic matrix | 131/131 passed |

Clearing breakdown by category: matrix 152 (all fixed), mid 32 (all fixed),
B03A 2 fixed, B03B 4 fixed, B03C 4 fixed, B03D 4 fixed + 4
`CONTRACT_REVIEW_REQUIRED`, LINEAGE-AGREE 2 fixed.

The 4 `CONTRACT_REVIEW_REQUIRED` items are `B03D-INNER-MID-VIEW`,
`B03D-INNER-MID-CTAS`, `B03D-LEFT-MID-VIEW`, `B03D-LEFT-MID-CTAS`.  Independent
verification confirms the business `amount` binds to `u.amount` while the old
`t.amount` is preserved anonymously under `_expr_0` (observed intermediate
layout `id, _expr_0, dept, amount`); the frozen Batch 1A B03-D mid shape rule
rejects the extra anonymous column.  These items are therefore not counted as
fixed and require contract adjudication.

### 13.6 Three-channel results and protective regressions

- **Channel A (frozen CLI `_build/cli-stage/moonprql.exe`, SHA256
  `3189d7d6a7ef61f84301792688675d8c836e13445666936444b76d9dfe3474c6`, unchanged):**
  baseline 570 `EXPECTED_MATCH` / 218 `KNOWN_FAILURE` / 13 `UNRESOLVED`,
  `BASELINE MATCHED`, RC=0.
- **Channel B (candidate CLI, no schema):** baseline identical (570/218/13,
  RC=0, `unexpected_passes=0`); strict RC=1 (218 confirmed failures, 0 new
  failures, 0 unexpected passes, 13 allowed unresolved); 67 FI groups RC=0;
  51 RI groups RC=0; helper isolation RC=0.
- **Channel C (candidate CLI + explicit schema):** 640/640 matrix, 64/64 mid,
  204-item clearing as above, 131/131 extra checks, RC=0 (suite result only;
  not a release declaration).
- **MoonBit checks:** `moon check --target native` RC=0; `moon test` native
  231/231, wasm-gc 231/231, js 236/236; `moon info` RC=0 with only additive
  `.mbti` entries.

The frozen Batch 1A files (`scripts/test_sqlite_column_identity.py`,
`scripts/test_semantic_contract_harness.py`,
`scripts/test_semantic_repair_acceptance.py`,
`scripts/test_sqlite_helper_isolation.py`,
`testdata/semantic-contracts/batch1a-known-failures.json`) are unmodified.

### 13.7 Remaining limitations

- Without a schema catalog, the historical 218 failures (B03=204, B04=14)
  remain exactly as frozen; Batch 1B does not alter the no-schema path.
- B04 (SQLite case-insensitive identifier collision) remains out of scope.
- The 4 B03-D JOIN intermediate cases above await contract adjudication on
  whether the preserved anonymous old column is an accepted intermediate shape.
- Schema input is accepted only as a compile-time catalog; it is not persisted
  in generated SQL, materialized views, or any external contract.

## 14. Batch 1B Round 2 — Column Binding, Scope, and Schema Integrity

This section is additive to Section 13. Sections 1–12 (Batch 1A) and the
Round 1 evidence in Section 13 remain as historical records; where Round 1
listed 4 `CONTRACT_REVIEW_REQUIRED` B03-D items, Section 14.5 records their
formal contract adjudication.  The frozen 801 baseline and the 218 frozen
Batch 1A failures are preserved, but the pre-Round-2 wording "the schema-free
path is unchanged" is superseded by Section 15.5: field-level stage-entry
binding also fixes schema-free explicit-projection `derive` queries whose
frame had become closed.

### 14.1 Stage-entry derive binding (Blocking-01)

`apply_derive` (`semantic/resolver_pipeline.mbt`) snapshots the stage-entry
Single column names for closed frames and applies the adjudicated rules
(Round 2 implemented this with a frame-level closed test; Round 3 replaces
that test with a per-field stage-entry snapshot that also covers open frames —
see Section 15.4; the Round 2 evidence below remains historical):

| Rule | Statement |
|---|---|
| A | A field that already exists at stage entry reads its **stage-entry** value for every RHS in the tuple, regardless of whether the value came from a table column or an earlier computed stage. |
| B | A brand-new name introduced in the tuple can be referenced by later RHS in the same tuple (`derive {a = amount + 1, b = a * 2}`). |
| C | The next stage reads the overwritten tuple's results. |
| D | The qualified original source (`t.amount`) remains addressable after an overwrite. |
| E | After an explicit `select`, the narrowed scope makes a stale qualified source `undefined_ident`. |

Evidence (candidate CLI `_build/cli-batch1b-r2/moonprql.exe`, schema
`t(id, amount, dept)`):

- Source:
  `from t | derive {amount = amount * 2} | derive {amount = 100, other = amount + 1} | select {id, amount, other}`.
  - Round 1 CLI rows: `(1,100,101), (2,100,101), (3,100,101), (4,100,101)` (wrong).
  - Round 2 CLI SQL: `WITH table_0 AS (SELECT id, 100 AS amount, amount * 2 AS _expr_0 FROM t) SELECT id, amount, _expr_0 + 1 AS other FROM table_0`
    → rows `(1,100,19), (2,100,5), (3,100,27), (4,100,13)`.
  - LET form (`let q = (from t | derive {amount = amount * 2}) ...`) produces the
    same rows; VIEW/CTAS two-stage compilation matches as well.
- RQ dependency: the first-stage computed column is `id=3`
  (`amount * 2`, referencing table column `id=1`), the new constant is `id=4`
  (`literal 100`), and `other` (`id=5`) references `column_ref id=3` — never the
  new constant.
- Lineage: new `amount` has `sources: []` and `transforms: ["derived"]`;
  `other` reports `extern_table` `t.amount` (via the stage-entry computed
  column's lineage), never the new constant.

Permanent matrix (`scripts/test_sqlite_schema_identity.py`):

- 6 stage transforms `T1..T6` (identity, `amount*2`, `amount+2`, constant `50`,
  `sort id | derive {amount = row_number this}`, `sort id | derive {amount = lag 1 amount}`)
  × 5 same-group overwrites `C1..C5`
  (`{amount=100, other=amount+1}`, `{other=amount+1, amount=100}`,
  `{amount=amount+1, other=amount+1}`, `{amount=0, other=amount}`,
  `{amount=100, other=amount+1, third=other*2}`)
  × 2 datasets `D0/D1` × 4 organizations `INLINE/LET/VIEW/CTAS` = **240**
  executable combinations, each compared against an independent Python/SQL
  oracle; all 240 are legal and attempted, with `NULL + 1 = NULL` preserved.
- Stats: `attempted=240, passed=240, failed=0, unsupported=0, not_run=0, harness_errors=0`.
- Metamorphic / regression relations: MR-D01 (INLINE == LET),
  MR-D02 (INLINE == VIEW == CTAS two-stage), MR-D03 (independent RHS tuple order),
  MR-D04 (local alias chain), MR-D05 (renamed fields gross/balance/qty/score),
  MR-D06 (unrelated added field), MR-D07 (triple distinction old/stage/source
  with a WINDOW stage), MR-D08 (empty/unrelated catalog == no schema).

### 14.2 Unified unqualified candidate adjudication (Blocking-02)

Round 3 (Section 15) replaces the frame-level scope inputs and
`known_closed_table_ids` / `known_closed_trefs` described here with private
field-level `FieldBinding` provenance plus wildcard-origin identities; the
Round 2 cases and evidence remain as historical regression coverage.

All unqualified lookups — `select`, `derive`, `filter`, `sort`, `aggregate`,
`group`, windows, JOIN conditions, `this`/`that`, user-function arguments, and
`let` re-instantiation — go through `Resolver::lookup_unqualified_columns`
(`semantic/resolver_env.mbt`). Each column records the scope inputs active at
its creation (`column_scope_inputs` by CID) and each table/ref carries whether
its physical column set is known-closed (`known_closed_table_ids` /
`known_closed_trefs`). Rules:

1. A known unique physical source plus another OPEN relation that may share the
   column name → `ambiguous_column`.
2. Two known sources both containing the name → `ambiguous_column`.
3. One CLOSED relation explicitly omitting the name plus one OPEN relation →
   the unique wildcard may be materialized.
4. Two unknown OPEN relations keep the historical multi-wildcard ambiguity;
   `derive {result = amount + 1}` over such a relation is not silently bound.
5. Explicit qualified access `t.amount` / `u.amount` is legal and binds to the
   requested instance; a known table that lacks the column is `undefined_ident`.
6. Explicit logic is never misreported: `derive {chosen = t.amount}` and
   `derive {amount = 7}` compile even with partial schemas. A name created
   *within* the same joined relation is distinct from a field that already
   belonged to the left output before the JOIN (MR-J07); the latter stays
   ambiguous when the right side is open.
7. Candidate equivalence is per source instance (`table_ref_id` / wildcard CID /
   materialized source CID), never by `table_id`, table path, or column name;
   self-join aliases `a=t` and `b=t` are distinct instances.
8. An unrelated catalog does not alter behavior.
9. The schema-aware adjudication only engages when a visible source is
   schema-known (including known-closed relations re-instantiated through
   `let`); schema-free queries and empty catalogs keep historical precedence.

Partial-schema JOIN matrix `S0..S7`:
`S0` no catalog (ambiguous), `S1` only `t(id,amount,dept)` (ambiguous),
`S2` only `u(k,amount)` (ambiguous), `S3` both (ambiguous),
`S4` both listed with `u(k)` lacking `amount` (resolves `t.amount` = 30),
`S5` both listed with `t(id,dept)` lacking `amount` (resolves `u.amount` = 300),
`S6` only `t(id,dept)` closed without `amount`, `u` open (materializes
`u.amount` = 300), `S7` only unrelated schema (ambiguous).
Negative consumer forms (select/filter/sort/derive/group/window/JOIN ON/function
argument/this-that) all report `ambiguous_column` for `S1/S2/S3`, while the
corresponding `S5` forms resolve to `u.amount` with independently computed rows.
MR-J01..J08 cover swapped left/right schemas, qualified bindings, catalog
completion/reordering, alias changes, pre-JOIN vs post-JOIN alias scope,
self-join qualified access, and the third-relation case.

### 14.3 Strict schema JSON object protocol (Non-blocking-01)

`SchemaCatalog::from_json` performs a bounded raw scan before `@json.parse`:

- Decodes JSON strings (string boundaries, backslash escapes, `\uXXXX`),
  decodes object keys, and rejects duplicate keys at any object depth, including
  keys equal only after Unicode decoding (for example `"tables"` vs
  `"\u0074ables"`), duplicates separated by other valid fields, and duplicates
  whose later value would be structurally valid.
- Bounds raw input (`max_total_bytes = 1_048_576`) and nesting depth
  (`SCHEMA_JSON_MAX_DEPTH = 64`) before parsing; no regex/split scanning and no
  "parse into map then check" approach.
- Value parsing still uses `@json.parse` and structural validation; failures
  keep the `invalid_schema` diagnostic classification and are never converted
  into an empty catalog or a schema-free compile.
- CLI `--schema-json` duplicate/invalid input exits `2` with
  `invalid_argument` and message `invalid \`--schema-json\` (invalid_schema): ...`;
  `--error-format json` emits the corresponding NDJSON diagnostic line.

Negative matrix J01..J12 covers duplicate root `tables` (empty, identical, or
later `[]`), duplicate `path`, duplicate `columns`, Unicode-escaped duplicate
keys, duplicates with valid interleaved fields, escaped quotes in values,
nesting depth overflow, rejection across `compile`/`resolve`/`lineage`/
`lineage --detailed`/`plan`, and JSON diagnostics. Positive J-R01..R08 covers
multiple tables with independent paths/columns, column names equal to
`tables`/`columns`/`path`, reordered keys, escaped quotes/backslashes, valid
Unicode escapes, empty catalogs, single-space column names, and same-named keys
in different scopes.

Public surface: schema parsing returns the additive `SchemaError`
(`code_str() == "invalid_schema"`); `SemanticErrorCode::InvalidSchema` is not
added, and schema-aware compile/resolve/lineage/plan surface invalid catalogs
as `SemanticError` with code `invalid_argument` and message prefixed
`invalid_schema:`.

### 14.4 Public API source compatibility (Non-blocking-02)

The Round 1 preview enum additions were removed:

- `cli::ExtendedCommand` again has exactly `Legacy`, `Plan`, `LineageDetailed`;
  `parse_args` and `parse_extended_args` keep their original signatures.
  Schema-aware parsing is additive via
  `parse_extended_args_with_schema(...) -> Result[ExtendedParsedArgsWithSchema, ArgError]`,
  where `ExtendedParsedArgsWithSchema` carries `command`, `settings`,
  `error_format`, and `schema : SchemaCatalog?`. `parse_extended_args` rejects
  `--schema-json` with `invalid_argument` and a hint to use the new function.
- `semantic::SemanticErrorCode` again has its original 25 members.
- A real downstream probe (`_build/compat-probe`, local path dependency on
  `YKDshaxing/moonprql@0.3.1`, not modifying project `moon.mod`/`moon.pkg`)
  exhaustively matches the HEAD `ExtendedCommand` and `SemanticErrorCode`
  members and constructs the old `ResolveOptions`/`SemanticPolicy` struct
  literals and compile/resolve/lineage/parse calls. Under Round 1 it produced
  2 `[0011] Partial match` errors; under Round 2 `moon check --target wasm-gc`
  reports **0 errors** (only two unused-package warnings from the probe's own
  `moon.pkg` imports).

### 14.5 B03-D formal contract (`approved_b03d_alias_last`)

The four items `B03D-INNER-MID-VIEW`, `B03D-INNER-MID-CTAS`,
`B03D-LEFT-MID-VIEW`, `B03D-LEFT-MID-CTAS` are adjudicated with the formal
contract basis `approved_b03d_alias_last`:

- Legal layout: `id, _expr_N, dept, amount` — at most one anonymous slot
  holding the old `t.amount`, the business `amount` bound to `u.amount`, no
  `amount:1` shadow column, and no extra helper columns.
- INNER expected rows: `(1,9,'A',90), (2,2,'A',20), (3,13,'A',130), (4,6,'B',60)`,
  `SUM(amount) = 300`.
- LEFT expected rows: the same four plus `(4,6,'B',NULL)` for the unmatched
  row (`SUM(amount) = 240`; NULL preserved, not coerced to `0`).
- Verification is a complete type-sensitive multiset comparison over the full
  physical row tuples (not a `{row_id: old_amount}` dictionary), plus physical
  column count/order, anonymous slot position/name, no duplicates, and SUM.
- The frozen raw status remains `SHAPE_MISMATCH` in
  `frozen_result_status`; classification becomes `FIXED_WITH_SCHEMA` only when
  the independent contract verification succeeds, with
  `schema_contract_status = "MATCH"` and `contract_basis = "approved_b03d_alias_last"`.
  The global anonymous-column rule is not relaxed and no other
  `SHAPE_MISMATCH` case is reclassified automatically.
- Twelve negative mutations (M01 anonymous old value replaced by `u.amount`,
  M02 business `amount` from `t.amount`, M03 swap anonymous/business values,
  M04 missing anonymous slot, M05 extra anonymous column, M06 wrong anonymous
  position, M07 `amount:1` shadow substitution, M08 LEFT NULL coerced to 0,
  M09 dropped unmatched row, M10 duplicate row, M11 numeric type change, M12
  extra helper columns) all pass the real contract classifier as rejections,
  and two positive controls (`_expr_0` INNER, `_expr_3` LEFT) pass.

### 14.6 Round 2 validation evidence

Candidate CLI: `_build/cli-batch1b-r2/moonprql.exe`, SHA256
`39e442ac1e0cf31da0eaccd47b3aa846b5b1eb883f48cfe4ba953c1de2e44a0a`,
size 2,529,792 bytes.

- **Channel A (frozen `_build/cli-stage/moonprql.exe`, SHA256
  `3189d7d6a7ef61f84301792688675d8c836e13445666936444b76d9dfe3474c6`,
  2,482,688 bytes):** baseline `570 EXPECTED_MATCH / 218 KNOWN_FAILURE /
  13 UNRESOLVED`, `BASELINE MATCHED`, RC=0.
- **Channel B (Round 1 `_build/cli-batch1b/moonprql.exe`, SHA256
  `f6fa0c5ad3589ffe93f697f1d1d2b5a7495442d977e665f698a58410fe99092e`,
  2,515,968 bytes):** immutable pre-fix reproduction (INLINE error rows and
  partial-schema JOIN 30/300 bindings).
- **Channel C (Round 2 candidate, no schema):** baseline `570/218/13`,
  `unexpected_passes=0`, RC=0; strict RC=1 with 218 confirmed failures, 0 new
  failures, 0 unexpected passes, 13 allowed unresolved; helper isolation RC=0;
  67 FI groups RC=0; 51 RI groups RC=0.
- **Channel D (Round 2 candidate + `--schema-json`,
  `scripts/test_sqlite_schema_identity.py`):** 640/640 matrix `MATCH` with
  640/640 audits and 320/320 plain downstream consumers; 64/64 mid `MATCH`;
  B03 204-item clearing `204 FIXED_WITH_SCHEMA` (200 direct matches + 4 via
  formal B03-D contract), 0 `STILL_FAILING`, 0 `CONTRACT_REVIEW_REQUIRED`,
  0 `NOT_EXECUTED`; 131/131 extra root-cause/diagnostic checks; 376/376 Round 2
  permanent regressions (240/240 derive matrix, 14 B03-D contract checks,
  88 JOIN checks, 21 JSON checks, 2 lineage/RQ checks, 9 derive metamorphic +
  matrix controls); RC=0.
- **MoonBit checks:** `moon check --target native` RC=0; `moon test --target
  native` 235/235, `--target wasm-gc` 235/235, `--target js` 240/240; `moon
  info` regenerated `.mbti` with additive Round 2 entries and restored enum
  member sets.
- **Frozen five files unchanged** (SHA256): `scripts/test_sqlite_column_identity.py`
  `43a5049c…`, `scripts/test_semantic_contract_harness.py` `569f8bc6…`,
  `scripts/test_semantic_repair_acceptance.py` `421c9ea1…`,
  `scripts/test_sqlite_helper_isolation.py` `fc7a1fc9…`,
  `testdata/semantic-contracts/batch1a-known-failures.json` `8f7f0bb1…`.

### 14.7 Remaining limitations (Round 2)

- Without a schema catalog, the frozen 801 baseline and the 218 frozen Batch 1A
  failures remain unchanged (B03=204, B04=14).  However, "schema-free" is not
  a guarantee that every historical output is preserved: the stage-entry
  `derive` binding fix also changes some schema-free explicit-projection
  queries (Compatibility-01, Section 15.5).  The unknown-open-wildcard overwrite
  limitation (`derive {own = ...}` over an OPEN wildcard without a catalog)
  remains conservative.
- B04 (SQLite case-insensitive identifier collisions) remains out of scope.
- Schema-aware adjudication relies on explicit closed catalogs; an OPEN table
  that actually omits a column in the physical database still requires the
  caller to declare that table as closed (or explicitly qualify references).
- `--schema-json` remains a compile-time input only; it is not persisted into
  generated SQL or materialized relations.

## 15. Batch 1B Round 3 — Field Binding Provenance and Deterministic Propagation

This chapter is additive to Sections 13–14. It records the Round 3 root-cause
fix for Blocking-01 (JOIN ambiguity lost through `select {*}` / LET), Blocking-02
(computed fields created after a JOIN read a later constant instead of the
stage-entry value when an unknown wildcard exists), and the Compatibility-01
calibration. Sections 13–14 remain historical Round 1/2 evidence.

### 15.1 Private field-level binding provenance

`semantic/binding.mbt` introduces private metadata owned by each `Resolver`
(not exported in `.mbti`, no global cache, no public frame/column type change):

- `BindingProvenance = PhysicalSource | UserBinding | ExportedBinding | WildcardSource`.
- `FieldBinding { provenance, schema_backed : Bool, resolved_origins : Array[Int32] }`,
  stored per resolved column CID in `Resolver.field_bindings`.
- `Resolver.wildcard_binding_origins : Map[Int32, Int32]` maps each wildcard CID
  to an origin identity allocated lazily by `next_origin_id`; every new wildcard
  instance gets a fresh identity. Identity is never inferred from
  `table_id` or even a shared `table_ref_id`.
- `Resolver.tref_wildcard_origins : Map[Int32, Array[Int32]]` records the
  wildcard origins visible through a table ref instance; a materialized physical
  column (`materialize_table_ref_column`) binds `PhysicalSource` with
  `schema_backed = schema_tref_cols.contains(tref_id)` and resolves the unique
  wildcard origin of that table ref when it exists (explicitly projected column
  shadows the same table's wildcard).
- `RelationExport { slots : Array[ExportSlot], wildcard_group_count : Int32 }`
  with `ExportSlot = ExportSingle(Array[Int32], Bool, BindingProvenance) | ExportWildcard(Int32)`
  is kept per table declaration in `Resolver.relation_exports`.
  `resolve_relation_expr_with_export` returns the export at LET, pipeline
  subquery, and function-call relation boundaries; `default_relation_export`
  infers a schema-backed closed export only for closed schema tables.

`instantiate_table_ref` consumes the export and allocates a fresh origin for
every group on every instantiation: Single slots become `ExportedBinding`
(with `schema_backed` OR-ed with a schema-closed source and `resolved_origins`
remapped to the new origins), and Wildcard slots register a new origin as
`WildcardSource`. Thus `let q = (...)` followed by `from a=q join b=q` creates
two independent instances; a second `from q` does not share mutable candidate
state with the first.

### 15.2 SELECT / LET / exclusion propagation

- `apply_select` no longer writes frame-wide scope records. `ColumnRef` and
  wildcard pass-through keep the original CID and binding (including the source
  table's wildcard origins), so an explicit `select {*}` never erases a visible
  wildcard candidate. Aliases, non-ColumnRef expressions, and anonymous
  duplicates receive `UserBinding` derived from the input frame; wildcard
  columns (`All`) keep/register their origins.
- `apply_select_exclude` retains the frame's exclusion semantics. An excluded
  wildcard is removed from the frame's visible origins, so an eliminated source
  no longer creates ambiguity; a later JOIN with a new wildcard registers a
  fresh origin and ambiguity is re-evaluated from scratch.
- `demote_conflicting_select_cols` preserves the normal demotion behavior for
  unrelated same-name columns, but when the incoming column and the old column
  are both `TableColumn` origins with the same `(table_id, table_ref_id)`
  (a repeated-name export re-materialized through LET, `same_table_ref_source`),
  both are kept instead of renaming one to an anonymous duplicate. This keeps
  `let q = (from t join u ...)\nfrom q\nselect {*}` ambiguous instead of hiding
  the conflict behind a generated duplicate.
- `select` without a schema does not acquire a new wildcard candidate set
  merely because a projection occurred; only real provenance and visible
  wildcard origins participate.

### 15.3 Partial-schema conservative adjudication

`lookup_unqualified_columns` and `lookup_qualified_with_schema`
(`semantic/resolver_env.mbt`) decide from `FieldBinding` plus the frame's
visible wildcard origins:

- More than one Single candidate → `ambiguous_column`.
- A unique Single candidate plus at least one visible wildcard origin: if the
  frame has schema evidence (`schema_backed == true` on any visible Single,
  checked by `frame_has_schema_evidence`) and the candidate's
  `resolved_origins` do not cover all visible wildcard origins, the lookup is
  `ambiguous_column`; if the binding resolves all of them, it is `FoundSingle`.
- With no schema evidence (`S0`, an unrelated catalog `S4`, or an explicit
  empty catalog `S5`), legacy precedence is retained; an unrelated/empty
  catalog never creates uncertainty for tables it does not describe.
- No Single match: distinct wildcard origins determine `FoundWildcard`
  (one origin) versus `Ambiguous` (several origins).
- Qualified `alias.column` resolves the exact physical column when one Single
  matches, but still checks visible wildcard origins for that alias under
  schema evidence; otherwise it remains ambiguous. Explicitly choosing
  `t.amount` or `u.amount` binds that exact source and removes the unqualified
  candidate; a subsequent JOIN introducing a new wildcard origin re-evaluates
  ambiguity rather than inheriting a stale "resolved" flag.
- `apply_aggregate` and `apply_set_op` bind their new output columns with
  `UserBinding` via the same helper; `materialize_wildcard_column` (SetOp /
  Loop) uses `physical_binding(false)` and does not claim schema closure it
  does not have.

### 15.4 Field-level derive stage entry and mixed frames

`apply_derive` no longer consults `state.frame.is_closed()`. It clones an
`eval_frame` and records the stage-entry Single names (`entry_single_names`)
per name. For every tuple field it writes a `UserBinding` against the eval
frame; `stage_entry_existing = entry_single_names.contains(name)` controls
whether the RHS reads the stage-entry Single (even when the current frame still
contains unknown wildcard columns); newly introduced names remain resolvable
within the same tuple through `open_group_keys`. `apply_window`/aggregate
restore group-key CIDs through the same binding map.

With a mixed frame containing an unknown wildcard (for example
`from t join u (t.id == u.k)` with no schema, or with only `t` declared), the
pattern
`derive {own = t.amount * 2}` followed by
`derive {own = 100, other = own + 1}` now yields:

- Round 2 CLI SQL: `SELECT 100 AS own FROM t INNER JOIN u ...`, then
  `SELECT own + 1 AS other` → `101` on every row (wrong).
- Round 3 CLI SQL: `SELECT t.amount * 2 AS own FROM t INNER JOIN u ...`, then
  `SELECT own + 1 AS other` → `19/5/27/13` for `DATA_D0` (independent Python
  reference matches; `NULL` in `D1` propagates as `NULL + 1 = NULL`).
- RQ: computed `own` CID 5 references table column `t.amount` CID 1; final
  constant `own` CID 6 is `literal 100`; `other` CID 7 references
  `column_ref` CID 5 (the stage-entry computed field), never CID 6.
- Lineage: `other` reports `extern_table` `t.amount`, `steps ["derived","joined"]`;
  final constant `own` has `sources: []`; JOIN predicate sources are `t.id`
  and `u.k`.
- Multi-entry (`compile`, `resolve --json`, `lineage --json`,
  `lineage --detailed --json`, `plan --json`) agree on own/other references,
  predicate sources, and SQL (`t.amount * 2`, not `100 + 1`).

The same improvement applies to `select {*}` prefix, LET wrapping, and WINDOW
stage variants (Round 2: `101`; Round 3: `19/5/27/13`); `select {own}` was
already `100` in both and remains `100`, with Round 3 retaining the stage-entry
`_expr_0` computation alongside it when needed.

### 15.5 Compatibility-01: calibrated schema-free behavior

The frozen Batch 1A 801 baseline remains exact: without schema,
`test_sqlite_column_identity.py` reports 801 cases = 570 `EXPECTED_MATCH` +
218 `KNOWN_FAILURE` (B03 204 + B04 14) + 13 `UNRESOLVED`, `BASELINE MATCHED`
and `strict_violations=218, new_failures=0, unexpected_passes=0,
signature_drifts=0` on the Round 3 CLI. The 218 frozen failures and the
unknown-OPEN-wildcard overwrite limitation remain.

However, "without a schema, all behavior is unchanged" is explicitly
**withdrawn** for the narrow class of queries whose explicit projection formed
a closed relation. Permanent regression case
`R3-COMPAT01-NO-SCHEMA-STAGE-ENTRY` (and its LET variant) uses:

```prql
from t
select {id, amount}
derive {amount = amount * 2}
derive {amount = 100, other = amount + 1}
select {amount, other}
```

- Original frozen/Round 1 CLI SQL: `WITH table_0 AS (SELECT 100 AS amount FROM t)
  SELECT amount, amount + 1 AS other FROM table_0` → `(100,101)` four times.
- Round 2 and Round 3 SQL: `WITH table_0 AS (SELECT 100 AS amount,
  amount * 2 AS _expr_0 FROM t) SELECT amount, _expr_0 + 1 AS other FROM
  table_0` → `(100,19), (100,5), (100,27), (100,13)`.

The permanent check also asserts the SQL contains both `amount * 2` and
`100 AS amount`; it is run with `compile_no_schema` (no `--schema-json`) in both
direct and LET organization forms. This accepted correctness change is the only
schema-free behavioral change claimed; other schema-free outputs are covered
by the frozen 801 baseline and the permanent R3 compatibility checks.

### 15.6 Round 3 permanent regression evidence

`python -B scripts/test_sqlite_schema_identity.py --bin
_build/cli-batch1b-r3/moonprql.exe --report
_build/batch1b-r3-schema-report.json` (RC=0): all historical Channel C checks
pass (640/640 matrix, 64/64 mid, 204/204 `FIXED_WITH_SCHEMA`, 131/131 extra,
376/376 Round 2), plus the Round 3 suite with stats
`attempted=1023, passed=1023, failed=0, unsupported=0, not_run=0,
harness_errors=0` and 429 explicit mandatory IDs plus all 12 `MR-P01..MR-P12`
prefixes covered:

| Section / group | attempted | passed | failed | unsupported | not_run | harness_errors |
|---|---:|---:|---:|---:|---:|---:|
| `r3-join-provenance` (JOIN S0..S5, 10 forms, consumers, positives, elimination/reintroduction, self-join, multi-LET) | 219 | 219 | 0 | 0 | 0 | 0 |
| `r3-mixed-matrix` (D0/D1 × 6 stage transforms × 5 same-group overwrites × 6 organizations, S1) | 360 | 360 | 0 | 0 | 0 | 0 |
| `r3-mixed-schema-cross` (same matrix with cross schema S2/S3) | 360 | 360 | 0 | 0 | 0 | 0 |
| `r3-metamorphic` (MR-P01..MR-P12) | 12 | 12 | 0 | 0 | 0 | 0 |
| `r3-multientry` (compile/resolve/lineage/lineage --detailed/plan × ambiguity and values) | 60 | 60 | 0 | 0 | 0 | 0 |
| `r3-compat-no-schema` (Compatibility-01 direct + LET) | 2 | 2 | 0 | 0 | 0 | 0 |
| `r3-stress` (12-layer nested LET, 24-column wide schema, qualified positive) | 4 | 4 | 0 | 0 | 0 | 0 |
| `r3-selfproof` (validator rejects injected success/101/empty-lineage) | 3 | 3 | 0 | 0 | 0 | 0 |
| `r3-integrity` (unique IDs, mandatory coverage, accounting/no-double-count) | 3 | 3 | 0 | 0 | 0 | 0 |

Control on the preserved Round 2 CLI
(`--bin _build/cli-batch1b-r2/moonprql.exe --round3-only`): RC=1,
`628/1023` passed, **395 failed**, including `r3-join-provenance` lost-ambiguity
cases and `r3-mixed-matrix` wrong-value cases. This confirms the new permanent
regressions genuinely detect the old candidate. The self-proof checks
(`_r3_compile_ambiguous_ok`, `r3-selfproof`) inject false success, wrong error
code, rows `101`, and empty lineage and require rejection; harness/integrity
checks reject duplicate IDs, missing mandatory IDs, and unsupported/not_run
accounting.

### 15.7 Remaining limitations (Round 3)

- Schema-aware name disambiguation is conservative: with only partial schema
  (one side known-closed, another side OPEN) an unqualified ambiguous name is
  reported as `ambiguous_column` rather than guessed; explicit qualification or
  a complete catalog is required to resolve it.
- Without a schema, an overwrite over an unknown OPEN wildcard still cannot
  prove which physical source survived and therefore retains the documented
  conservative behavior; only the explicit-projection closed-relation
  stage-entry case is fixed (Section 15.5).
- SQLite remains the execution-evidence dialect for the new suites; other
  dialects' SQL generation is covered by historical contracts, not by new
  live execution in this round.
- Batch 1C has not started. B04 (SQLite case-insensitive collisions) remains
  pending/out of scope; R01 wildcard/alias visibility remains an upstream
  adjudication item. No final release decision is made here.

---

## 16. Batch 1B Round 4 — Stage-entry authority and qualified source lifetime

This chapter is additive to Sections 13–15. It records the two field-level
contracts that jointly eliminate Blocking-01 and Blocking-02, the seven-concept
model, the permanent regressions (`--round4-only`), the old-candidate negative
control, and the calibrated schema-free compatibility boundary. It does not
change public APIs, `.mbti` interfaces, the CLI surface, or Batch 1A frozen
tests.

### 16.1 Root causes fixed

**Blocking-01 (stage-entry authority).** For

```prql
from t
join u (t.id == u.k)
derive {amount = t.amount * 2}
derive {amount = 100, p = u.amount, b = amount + 1}
select {amount, p, b}
```

with Schema S1/S3 and `t=(1,9),(2,2)`, `u=(1,90),(2,20)`, the correct result is
`(amount, p, b) = (100, 90, 19), (100, 20, 5)`: `b = amount + 1` in the second
`derive` tuple reads the stage-entry `amount` (`t.amount * 2` = 18/4), not the
new constant written in the same tuple (`100`). Round 3 produced
`(100, 90, 91), (100, 20, 21)` (and could change with RHS order) because the
wildcard materialization re-bound the overwritten `amount` name inside the same
`derive` tuple and its lineage/RQ also lost the dependency. Round 4 produces the
correct rows for direct, (legal) `select {*}` prefix, explicit source-retaining
projection, LET-wrapped forms, S0–S5 schema states, NULL/negative/zero datasets,
duplicate JOIN matches, LEFT unmatched rows, empty input, and left/right mirror.

**Blocking-02 (qualified source lifetime).** For LET examples L01–L03 on
`t=(1,9),(2,2)`:

- L01 `let q = (from t) | from q | derive {amount = 100} | select {q.*}` →
  `(id, amount) = (1, 9), (2, 2)` (Round 3 lost `amount`, leaving `id`);
- L02 LET computed `derive {amount = amount + 3}` then overwrite `amount = 100`
  and `select {q.*}` → `(id, amount) = (1, 12), (2, 5)`;
- L03 `select {old = q.amount, current = amount}` → `(12, 100), (5, 100)`.

Round 3 could drop `q.*` columns or report `undefined_ident`. The same fix makes
`select {*}` / `select {t.*}` / LET transparent projections preserve still-valid
qualified source slots, while real narrowing (`select {id}`), renaming,
exclusion (`select !{amount}`), overwriting (`select {*, amount=100}`), and
delete-then-recreate remain irreversible and never revive old sources.

### 16.2 Seven-concept model and final priority

1. **Value Identity** — identity is the RQ `ColumnId` plus its origin; a new
   constant/computed overwrite gets a new CID and must not mutate the origin of
   an older value.
2. **Visible Binding** — unqualified names resolve through the frame's visible
   bindings; ambiguity stays `ambiguous_column`.
3. **Stage Entry Binding** — captured once per `derive` stage (`DeriveStage`)
   before evaluating its tuple; fixed priority:
   - A. determined entry binding → use the entry CID directly (Computed/Windowed
     origin does not demote it);
   - B. entry ambiguity → preserve `ambiguous_column`;
   - C. entry undetermined + new alias in the same tuple → chain to the earlier
     item of the same tuple;
   - D. entry still unknown OPEN → legacy wildcard/open-group physical discovery;
   - E. `alias.column` → resolve through the relation instance's allowed
     qualified sources;
   - F. the next stage starts from the new output frame.
4. **Tuple-local Binding** — a new name in the same `derive` tuple can be used by
   a later item of that tuple; an overwritten name's RHS still reads the stage
   entry.
5. **Qualified Source Binding** — overwriting an ordinary name does not destroy
   a qualified source that is still valid; `q.amount` / `t.amount` denotes the
   source relation instance, while unqualified `amount` denotes the visible
   binding.
6. **Wildcard Provenance** — wildcard expansion has per-instance origin
   identity; only undetermined fields are conservatively checked against
   wildcard provenance; determined fields are not materialized or rewritten by
   wildcard heuristics.
7. **Projection Scope** — decided by the actual output slots/names/source
   survival, not by a coarse `SELECT` boolean: transparent wildcard projection
   preserves hidden source slots only when output slots are identical; narrowing,
   renaming, exclusion and overwrite remove the affected source slots.

### 16.3 Private architecture repair

- `semantic/binding.mbt`: `SourceSlot { SourceField(name, cid) | SourceWildcard(origin) }`,
  `Resolver::source_scope_for`, `source_slot_present_in_output`,
  `projection_slots_identical`, `update_source_scopes`,
  `update_source_scopes_after_select(..., wildcard_only)`, and
  `update_source_scopes_after_exclude`.
- `semantic/resolver.mbt`: `mut derive_stage : DeriveStage?` and
  `source_scopes : Map[Int32, Array[SourceSlot]]`; removed
  `derive_wildcard_refs` and `projected_schema_trefs`.
- `semantic/resolver_pipeline.mbt`: `lookup_derive_input` stage-entry priority
  and `discover_derive_wildcard_input` fallback; `apply_derive` captures
  `entry_bindings` and temporarily installs `DeriveStage` with restoration;
  `apply_select` tracks `wildcard_only` and updates source scopes;
  `apply_select_exclude` updates source scopes via the exclude rule. An explicit
  unqualified/aliased/anonymous projection clears stale relation-instance
  qualifiers (preserving the Round 2/3 `EXTRA-EXPLICIT-SELECT-DIAG` /
  `EXTRA-EXPLICIT-SELECT-DIAG-CLOSED` stale qualified-source contract), while a
  qualified or wildcard source-preserving projection retains the still-present
  source slots; `select {*, amount=100}` remains non-transparent.
- `semantic/resolver_env.mbt`: `instantiate_table_ref` registers fresh
  `source_slots` per relation instance (including each LET import re-instance);
  `lookup_qualified_with_schema` and `columns_for_alias_with_schema` read
  `source_scopes`; `mark_schema_sources_projected` and
  `lookup_schema_source_column` were removed.
- `semantic/resolver_window.mbt`, `semantic/resolver_setop.mbt`: aggregate/set-op
  outputs update source scopes conservatively.
- `semantic/frame.mbt` was not modified in this round; qualified lookup uses
  relation-instance scopes rather than `FrameColumn` alias tags.

### 16.4 Permanent regression matrix (`r4-stage-authority`, `r4-qualified-lifecycle`, `r4-metamorphic`)

Run with `--round4-only --report _build/r4-permanent-report.json` on the Round 4
CLI: `attempted=551, passed=551, failed=0, unsupported=0, not_run=0,
harness_errors=0`, `real_db_sql_execution.attempted=484, passed=484`, core
matrix 256/256:

| Section | attempted | passed | failed | unsupported | not_run | harness_errors |
|---|---:|---:|---:|---:|---:|---:|
| `r4-stage-authority` (256 core matrix + T05..T08×C01..C08×S1/S3 64 + T09/T10/C09..C12 + B01 original/swap/no-overwrite/projection/S0..S5/D0/D1/DUP/LEFT/EMPTY/mirror + no-schema open mixed direct/LET) | 349 | 349 | 0 | 0 | 0 | 0 |
| `r4-qualified-lifecycle` (L01..L18, P01..P12, Q01..Q08; field order, 3-col schema, NULL/zero/negative, D1/D3 variants) | 53 | 53 | 0 | 0 | 0 | 0 |
| `r4-metamorphic` (MR-A01..MR-A16, including physical-source perturbation both directions and transparent/narrowing boundaries) | 48 | 48 | 0 | 0 | 0 | 0 |
| `r4-multientry` (5 entries × 7 success B01/L02/L03 forms + 4 rejection cases) | 55 | 55 | 0 | 0 | 0 | 0 |
| `r4-selfproof` (FI-R4-01..FI-R4-12 through the real comparators; simulated injections excluded from real-DB counts) | 12 | 12 | 0 | 0 | 0 | 0 |
| `r4-extra-probes` (12 Stage 9 directions + fixed-seed bounded differential seed=20261126, 8/8 executed, 0 skipped) | 21 | 21 | 0 | 0 | 0 | 0 |
| `r4-compat` (schema-free open mixed with empty catalog/S0 replica) | 2 | 2 | 0 | 0 | 0 | 0 |
| `r4-integrity` (9 negative integrity mutations + positive control + final audit) | 11 | 11 | 0 | 0 | 0 | 0 |

The 256-case core matrix is `D2/D3 × T01..T04 × C01..C08 × S1/S3 × DIRECT/STAR`,
each compared against an independent Python value oracle (SQLite executes the
generated SQL; expected rows are not derived from candidate SQL). Mandatory
dimension/ID checks are explicit (not generated-list self-proof): unique IDs,
exact 256 core IDs, 38 lifecycle tokens, 16 MR-A groups, 12 self-proof IDs, 55
multi-entry IDs, Blocking-01 explicit IDs, dataset/schema/T/C/organization
coverage, accounting consistency, and empty-dataset non-masking. Nine negative
integrity mutations (delete Blocking sample, delete core dimension, delete MR
group, duplicate ID, corrupt attempted count, unsupported marker, simulated
harness error, missing positive self-proof, empty-dataset masked error) are all
rejected, with the unmutated control accepted. The full Channel C run with
Round 4 included is `PASS` (`RC=0`): 640/640 matrix, 64/64 mid, 320/320
schema-unaware downstream consumers, 204/204 B03 clearing, 131/131 extra
root-cause/diagnostic checks, 376/376 Round 2, 1023/1023 Round 3, 551/551
Round 4, and `all_ok=true` in `_build/batch1b-r4-schema-report.json`.

### 16.5 Old-candidate negative control

`python -B scripts/test_sqlite_schema_identity.py --bin
_build/cli-batch1b-r3/moonprql.exe --round4-only --report
_build/r4-r3-cli-control.json` returns `RC=1` with
`attempted=551, passed=291, failed=260, unsupported=0, not_run=0,
harness_errors=0`, `real_db_sql_execution` 226/484 passed, core matrix 96/256
passed. Failures are real semantic diffs, e.g. `R4-CORE-D2-T01-C01-S1-DIRECT`
observed `(100,90,91),(100,20,21)` vs expected `(100,90,19),(100,20,5)`, and
`R4-CORE-D2-T01-C01-S3-STAR` fails with `undefined_ident u.amount` after the
transparent SELECT in the old candidate. No parameter/path/harness error is
reported.

### 16.6 Schema-free compatibility (calibrated)

The frozen 801 baseline and 218 known failures are unchanged (verified by the
preserved baseline script). Two narrow schema-free correctness changes are now
explicitly documented rather than over-claimed:

1. **Compatibility-01 (Round 3, retained):** explicit-projection closed relation
   `from t | select {id, amount} | derive {amount = amount * 2} | derive
   {amount = 100, other = amount + 1}` → `(100,19),(100,5),(100,27),(100,13)`
   instead of Round 1/2 `(100,101)`.
2. **Round 4 open mixed computed field:** pure schema-free
   `from t | join u (t.id == u.k) | derive {own = t.amount * 2} | derive
   {own = 100, other = own + 1} | select {own, other}` → `(100,19),(100,5)`;
   the preserved Round 2 CLI actually returns `(100,101),(100,101)` on D2, while
   the Round 3 CLI and Round 4 CLI both pass the new regression (the Round 4
   suite has `R4-COMPAT-NO-SCHEMA-OPEN-MIXED`, its LET form, and an empty-catalog
   replica). This is a correctness change, not a claim that all schema-free
   behavior is identical.

Not claimed: unknown OPEN wildcard physical overwrite and computed LET export
over an unknown OPEN wildcard without a catalog (e.g. L02 `select {q.*}` with no
catalog / only-u schema) still has the documented conservative/duplicate-shape
boundary. Partial OPEN ambiguity remains conservative (`ambiguous_column` is
preserved; `q.amount` ambiguity is not guessed). B04 (SQLite case-insensitive
collisions) and R01 (wildcard/alias visibility) remain pending and were not
changed. SQLite is the only live execution dialect for these new checks; other
dialects' SQL generation is covered by historical contracts, not by new live
execution here. Batch 1C has not started. These suite results are acceptance
evidence only and are not a final release declaration.

Validation evidence collected in this round: Round 4 CLI `--round4-only`
`551/551` (`_build/r4-permanent-report.json`), `--round3-only` `1023/1023`
(`_build/r4-r3-recheck.json`); old R3 CLI negative control `291/551` with 260
real semantic failures (`_build/r4-r3-cli-control.json`); full Channel C report
with Round 4 included is written to `_build/batch1b-r4-schema-report.json`.

---

## 17. Batch 1B Round 5A — Relation scope and per-slot source lifetime

Round 5A replaces the Round 4 `source_scopes` diff/name-based tracking with a
unified logical relation-scope model whose qualified-source access is decided
by managed `QualifierBinding` identities and per-slot `allowed` arrays. It fixes
the three review defects RI-01 (cross-instance same-name exclusion), RI-02
(partial source retention collapsing a whole source), and RI-03 (hidden-source
revival and stale-alias pollution), without changing public APIs, enums, `.mbti`
interfaces, SQL/lineage/CLI behavior surfaces, or any frozen Batch 1A file.

### 17.1 Invariants and defect roots

- **I1 (deterministic value identity)** — `ColumnId` plus origin remains the
  value identity; a new computed/constant overwrite gets a new CID. Exclusion
  actions are resolved to identities (alias / CID), never plain names.
- **I2 (qualified expansion consistency)** — qualified single-column lookup and
  `alias.*` expansion consume one unified effective view.
- **I3 (instance isolation)** — every physical or logical relation instance owns
  a distinct `QualifierId`; excluding `u.amount`/`u.*` never removes `t.amount`
  or another `u` instance's bindings.
- **I4 (partial source retention)** — a positive or negative projection updates
  only the affected slots; unrelated retained slots and unrelated `extra` aliases
  do not collapse a source to empty.
- **I5 (irreversible removal)** — once a slot is removed from `allowed` (or a
  binding is `Retired`), later derive/transparent-select/alias reuse cannot
  revive it.
- **I6 (operation intent distinguishable)** — positive projection records which
  slots each item carries; negative projection records resolved exclusion
  actions; the two paths are never approximated by a before/after frame diff.

### 17.2 Five separated identities

`TableId` identifies a declared physical table; `TableRefId` identifies one
physical FROM/JOIN/LET instantiation; `ColumnId` (CID) identifies value identity;
`QualifierId` is a new private identity allocated by `Resolver.next_qualifier_id`
for each logical qualified binding; `SlotId` is an index into that binding's
ordered `original` export slots. A physical `TableRefId` is no longer the sole
identity of a qualified view: 5B logical aliases can own a private `QualifierId`
while reusing the same existing CIDs.

### 17.3 Private relation-scope model (`semantic/source_scope.mbt`)

> **Revised by Round 5A Round 2 (Chapter 18).** The initial Round 5A shape — a
> resolver-side arena (`Resolver.qualifiers`), a shared `Resolver.tref_qualifier`
> key map, `register_qualifier` / `register_logical_qualifier`,
> `relation_scope_for_frame`, `retire_qualifiers_for_inputs`, and
> `Resolver.source_scopes` — was removed. The authoritative model is Chapter 18.
> In the final implementation:

- `priv struct QualifierId { raw : Int32 }` is a private nominal logical
  identity allocated by `Resolver.next_qualifier_id`; it is never written into
  `FrameInput.table_ref_id`, `TableRef.id`, or `TableColumn.table_ref_id`, and
  is never looked up in a map keyed by physical IDs.
- `priv struct QualifierBinding { id : QualifierId, alias_name : String?,
  original : Array[SourceSlot], allowed : Array[Int32], state : QualifierState
  }` stores immutable exported slots (`SourceSlot` carries per-slot physical
  origin plus CID), the persistent allowed slot indices, and `Active`/`Retired`
  state. It stores no `table_id` or `table_ref_id`.
- `priv struct RelationScope { qualifiers : Array[QualifierBinding], visible :
  Array[VisibleOwner] }` is a value owned by `PipelineState.scope` (copy-on-write
  via `RelationScope::clone`); lookups receive it as an explicit `scope`
  parameter. `RelationScope::empty` is the only constructor; there is no
  resolver-side arena or mutable global registry.
- `create_physical_relation_scope(alias, table_id, table_ref_id, frame_cols)`
  creates a fresh physical binding; `bind_current_relation_as_alias` and
  `register_output_qualifier` create fresh logical bindings over current ordered
  output CIDs; `reconcile_scope(frame, scope)` drops fully exited qualifiers and
  rebuilds `visible`; `combine_join_scopes(left, right)` composes joined scopes;
  `apply_exclude_actions(scope, actions)` applies resolved exclusion actions.

### 17.4 Three separated information layers

1. **Original export slots** (`QualifierBinding.original`) — immutable ordered
   exported fields/wildcards registered at instantiation (or built from current
   output CIDs for a logical alias).
2. **Qualified source scope** (`allowed`) — persistent accessible slot indices;
   only `Active` slots participate in persistent qualified expansion, while a
   `Retired` binding exposes only immediate visible qualified columns.
3. **Visible frame** (`Frame.columns`) — current unqualified/visible business
   bindings after `derive`/`select`; overwriting an ordinary name changes the
   visible frame without mutating `original`.

### 17.5 Positive projection (`apply_select`)

Each `select { ... }` item registers its effect locally:

- A source-preserving item (`*`, `this.*`, `alias.*`, or an explicit qualified
  column `alias.col`) adds only the slots it carries into a per-qualifier
  `held` map; `alias.*` expands through the unified qualified view.
- An unqualified column, alias assignment, or computed expression records its
  output name in `blocked_names` per the preserved historical stale-qualified
  source contract; an unrelated `extra = 1` only blocks `extra`.
- At the end, each `Active` qualifier keeps exactly `allowed ∩ held` minus
  blocked names; an empty result transitions to `Retired` with `allowed: []`.
  Same-name SELECT replacement (`select {*, amount = 100}` / `select {t.*,
  amount = 100}`) therefore closes stale slots of that name (R4-P12/P12B),
  while an unrelated extra alias, deduplicated qualified item, or partially
  retained source never clears other slots (RI-02).

### 17.6 Negative projection (`apply_select_exclude`)

Resolution records explicit actions rather than diffing frames:

- `ExcludeAlias(alias_name)` — whole-instance `alias.*`: all qualifiers owned by
  that alias become `allowed: []` and `Retired`.
- `ExcludeQualified(alias_name, cid)` — `!{alias.col}`: only that alias's
  qualifier slots whose original `SourceField` has that resolved CID are removed.
- `ExcludeUnqualified(cid)` — `!{col}`: the resolved visible column's CID is
  removed from `allowed` for all scope qualifiers, leaving other CIDs intact.

Actions are applied by `apply_exclude_actions`; there is no global
`removed_names` set and no cross-instance name deletion (RI-01). A hidden slot
removed by `!{alias.*}` or `!{alias.k}` cannot be revived by a later derive,
transparent select, or same-name replacement (RI-03); `!{alias.k}` leaves the
hidden `alias.amount` accessible when it was not excluded. `!{alias.col}` after
an overwrite targets the visible resolved CID, so an older qualified slot with a
different CID is not silently treated as the deleted field.

### 17.7 Unified qualified adjudication

> **Revised by Round 5A Round 2:** both view functions take the owning scope
> explicitly: `effective_qualifier_columns(frame, scope, q)` and
> `effective_qualified_columns(frame, scope, alias_name)`.

`effective_qualifier_columns(frame, scope, q)` expands one managed qualifier:
- `Active` — `allowed` slots in `original` export order, followed by legitimate
  immediate visible qualified columns only when that qualifier is the unique
  owner of the alias text in the current frame;
- `Retired` — only immediate visible qualified columns of that alias, never
  persistent slots and never hidden sources.

`effective_qualified_columns(frame, scope, alias)` aggregates managed qualifiers
and skips a `Retired` binding when an `Active` same-alias binding exists; only a
frame with no managed qualifier (unmanaged internal loop/set-op references)
falls back to direct frame column matching. `lookup_qualified_with_schema` and
`columns_for_alias_with_schema` both consume this single view, removing the
former second-pass lookup and dual fallback. Partial-schema conservative
ambiguity and `resolved_origins` schema-evidence checks are retained.

### 17.8 Instance isolation, lifetime transitions, and alias reuse

- `instantiate_table_ref` registers a fresh physical qualifier with fresh slots
  for every FROM/JOIN/LET import; self-joins, multi-instance LET relations, and
  three-instance joins keep independent CIDs/qualifier IDs.
- When an alias is reused for a new join (`join u = v/w`), the new physical
  qualifier is independent; old-alias bindings that fully exited the visible
  frame are removed from `scope.qualifiers` by `reconcile_scope` and cannot
  receive lookups intended for the new instance.
- Aggregate, set-op, window and loop outputs reconcile the scope against the
  new frame; fully exited input qualifiers are dropped and a new relation never
  implicitly revives old qualified sources. (The initial
  `retire_qualifiers_for_inputs` helper was removed in Round 5A Round 2.)

### 17.9 5B architecture hand-off and white-box proof

> **Revised by Round 5A Round 2:** the hooks below are the final ones; the
> former `register_logical_qualifier`, `qualifier_ids_for_inputs`,
> `qualifier_ids_for_alias` and the resolver-side `tref_qualifier` mapping no
> longer exist.

- Private relation-scope helpers in `semantic/source_scope.mbt` (all called by
  the production resolver, no unused stubs): `create_physical_relation_scope`
  (physical instantiation), `bind_current_relation_as_alias` and
  `register_output_qualifier` (logical aliases over current output CIDs),
  `reconcile_scope` (scope/frame reconciliation after derive and other frame
  transitions), `apply_exclude_actions` (resolved exclusion actions),
  `combine_join_scopes` (JOIN scope composition), `effective_qualified_columns`
  / `effective_qualifier_columns` (single unified qualified view),
  `choose_visible_owner` / `find_owner_in_scope` (visible ownership), and
  `RelationScope::clone` (snapshot). The task-book capability names
  `project_relation_scope`, `exclude_relation_slots`, `apply_derive_ownership`,
  `resolve_qualified_slot`, `expand_qualified_slots` and
  `snapshot_relation_scope` are not separate functions in the final code; they
  correspond to `apply_select`'s copy-on-write scope update,
  `apply_exclude_actions`, `apply_derive` + `reconcile_scope`,
  `lookup_qualified_with_schema` over the unified view, `effective_*` expansion
  and `RelationScope::clone` respectively.
- Minimal necessary 5B adaptation: `Resolver::re_alias_piped_state` in
  `semantic/resolver_callable.mbt` builds a fresh logical qualifier through
  `register_output_qualifier(new_alias, cloned_frame.columns)` for the
  re-aliased piped relation and rewrites cloned frame inputs to that logical
  key, so `let wrap = rel -> (from x = rel | select {x.*})` sees the current
  output CIDs rather than the input source's stale scope.
- Five white-box tests in `semantic/semantic_wbtest.mbt` (see 18.8): binding the
  current relation as alias `w` over `from t | derive {amount = amount * 2,
  extra = amount + 5}` expands current output CIDs `[0,3,2,4]` with physical
  slots `(cid 0, 0, 0)`, `(cid 3, -1, -1)`, `(cid 2, 0, 0)` without creating a
  TableRef; a numeric coincidence between `QualifierId.raw` and
  `TableRefId`/`TableId` (`1 == 1`) does not link the two; parent/child/sibling
  scopes stay independent; a fully exited alias is removed and a new same-alias
  instance receives a new `QualifierId`; multi-source re-alias keeps distinct
  `(table_id, table_ref_id)` wildcard origins per slot.
- 5B stays open for RI-04..07. Two observation entries exist:
  `--round5b-characterization` in `scripts/test_sqlite_schema_identity.py`
  (`_build/r5b-characterization-*.json`) and the `5B characterization` block of
  `--round5a-r2-only` (14 queries plus summary, stored under
  `characterization_5b`, excluded from main statistics). Neither is a Round 5A
  pass obligation or a claim that 5B is complete.

### 17.10 Non-blocking-01 — Round 4 test expectation change record

`semantic/semantic_test.mbt` line 306 (test `qualified wildcard reads restore
the input binding within a derive tuple`) was updated during Round 4 from
`("derive {x=100} | derive {k=t.x,m=x}", true)` to `false`. Under Round 4
stage-entry authority, the second `derive` tuple's `m = x` reads the
stage-entry binding of `x` (the derived `x=100` CID, not the input `x`), so
`m_input` must not equal the input `x`'s CID; this is the same semantic basis
already asserted by the neighboring false cases. Round 4's starting snapshot
omitted that file; no historical hash is fabricated and the preserved baseline
files are unchanged. Round 5A keeps this expectation.

### 17.11 Historical compatibility boundaries

- Frozen Batch 1A 801-case baseline remains 570 `EXPECTED_MATCH` / 218
  `KNOWN_FAILURE` / 13 `UNRESOLVED` with `new_failures=0`, `unexpected_passes=0`,
  `signature_drifts=0`, `coverage_errors=0`, `harness_errors=0`; B03 204 and B04
  14 failure categories are unchanged.
- Round 4 `select {*, amount=100}` same-name SELECT replacement, R4-P12/P12B,
  `EXTRA-EXPLICIT-SELECT-DIAG` / `-CLOSED` stale-qualified diagnostics,
  strict duplicate aliases, B03-D legal anonymous old column, Round 3 ambiguity
  propagation, OPEN wildcard origin identity, and LET multi-instance isolation
  are preserved.
- The new model intentionally changes the three Round 5A defects only; the
  surviving historical stale-unqualified-projection behavior is retained.

### 17.12 Test entry points and statistics separation

- `scripts/test_sqlite_schema_identity.py` adds `--round5a-only` (report key
  `round5a_permanent_regressions`, overall `{round5a_ok, all_ok}`),
  `--round5b-characterization` (observation-only JSON report; never included in
  5A totals), and runs Round 5A in the default full acceptance. Existing
  `--round3-only` (1023), `--round4-only` (551), and all historical reports and
  exit codes remain available.
- Statistics report `attempted / passed / failed / unsupported / not_run /
  harness_errors`, per-section counts, `real_db_sql_execution`, and
  `simulated_injection_cases` separately. Simulated self-proof injections are
  never counted as real database executions.

### 17.13 Independent finite-state reference model

`scripts/semantic_source_scope_model.py` is a pure Python business-state model
(`SingleModel` with `allowed` file names, visible `(name, value-identity-token,
value)` bindings, extra column names, and a version counter). It never reads
candidate RQ/SQL to construct expectations; candidate SQL is only executed
against SQLite (or SQLite `:memory:` DDL for the 24-column stress schema) and
compared on column order/types/NULL/duplicate rows. Coverage: 70 fixed core
audit combinations (54 single-table retention × overwrite × read + 16
cross-instance), 256 deterministic seeded composed sequences (seed
`20261224`, lengths 2–5, fixed-seed stratified), and 27 Stage 13 exploratory
cases covering dedup, three instances, multi-instance LET, overwrite-then-delete
(including overwritten multi-field exclusion), alias reuse, same visible frame
with different lifetimes, OPEN/closed wildcard coexistence, NULL/zero/negative,
duplicate matches, empty input, nested LET/relation functions, and a 24-column
wide schema (including independent 24-column DDL execution).

### 17.14 Permanent suite results (R5A CLI)

Final candidate `_build/cli-batch1b-r5a/moonprql.exe` SHA256
`3019e44ef7afaf15e4ddbab5eace4c2d1b672594174c85c0d91d2355a38afa8c`
(2,552,832 bytes), SQLite 3.53.1:

| Section | Count | Passed | Failed | Real-DB/simulated notes |
|---|---:|---:|---:|---|
| `r5a-instance-isolation` | 14 | 14 | 0 | real DB |
| `r5a-partial-retention` | 28 | 28 | 0 | real DB |
| `r5a-hidden-lifetime` | 17 | 17 | 0 | real DB |
| `r5a-qualified-consistency` | 12 | 12 | 0 | real DB |
| `r5a-model-core` | 70 | 70 | 0 | 70 fixed (54 + 16) |
| `r5a-model-composed` | 256 | 256 | 0 | seeded 20261224 |
| `r5a-metamorphic` | 28 | 28 | 0 | MR-5A-01..20 + paired controls |
| `r5a-selfproof` | 17 | 17 | 0 | simulated injection only |
| `r5a-multientry` | 30 | 30 | 0 | 6 queries × 5 CLI entries |
| `r5a-extra-exploratory` | 27 | 27 | 0 | Stage 13 extra combinations |
| `r5a-integrity` | 20 | 20 | 0 | positive + 19 rejected mutations |
| **Total** | **519** | **519** | **0** | `real_db_sql_execution=373`, `simulated_injection_cases=17`, `integrity_ok=true` |

### 17.15 Integrity self-proof

`validate_round5a_suite` validates required IDs/sections/counts, core=70,
composed≥256, duplicate IDs, zero unsupported/not_run/harness errors, accounting
consistency, simulated-injection separation, real-DB evidence, and sufficient
negative/irreversible checks; it rejects any 5B observation substitution. The
actual suite passes the positive control. Nineteen mutations are rejected:
delete A01/B01/C01/C05/C06, delete MR-5A-16 family, delete mirror dimension,
delete partial-retention subset, delete required result category (hidden
lifetime), duplicate ID, unsupported, not run, harness error, bad attempted
count, bad passed count, insufficient model coverage, positive-only (removing
negative/irreversible diagnostics), 5B observation substitute, and missing
extra exploratory section.

### 17.16 Multi-entry and injection separation

`r5a-multientry` executes representative queries from the A01–A04 / B01–B06 /
C01–C09 families (A01, B01, C01, C05, C07, and a self-join probe) through
`compile`, `resolve --json`, `lineage --json`, `lineage --detailed --json`, and
`plan --target sql.sqlite --json`, checking column names/order,
values, NULL, duplicate rows, lineage sources, plan output, and error codes
without hardcoding numeric CIDs or comparing SQL strings. `r5a-selfproof`
(FI-5A-01..20) exercises the real comparators/summary path with mutations and
records `simulated_injection=True, real_db=False`; these 17 are excluded from
the real-DB execution count.

### 17.17 Validation evidence and negative controls

- MoonBit: `moon check --target native` RC=0; `moon test --target native`
  236/236; `moon test --target wasm-gc` 236/236; `moon test --target js`
  241/241; no public `.mbti` interface changed by Round 5A.
- Historical checks on R5A CLI: preserved 801 baseline on original `cli-stage`
  and R5A both `BASELINE MATCHED` (570/218/13; `new_failures=0`,
  `unexpected_passes=0`, `signature_drifts=0`, `coverage_errors=0`,
  `harness_errors=0`); strict RC=1 with 218 frozen strict violations and 0
  obligation violations; FI 67/67; RI 51/51; SQLite helper isolation passed.
- Suites on R5A CLI: `--round3-only` 1023/1023; `--round4-only` 551/551;
  `--round5a-only` 519/519; full default report
  `_build/batch1b-r5a-schema-report.json` `overall.all_ok=true` with matrix
  640/640 (audit 0 failures), 320/320 schema-unaware downstream consumers, mid
  64/64, B03 clearing 204, extra root-cause 131/131, Round 2 376/376, Round 3
  1023/1023, Round 4 551/551, Round 5A 519/519.
- Negative controls: Round 4 CLI against the 519-case Round 5A suite returns
  RC=1 with 389/519 passed, 130 real semantic failures, 0 harness errors; Round
  3 CLI returns RC=1 with 351/519 passed, 168 failures, 0 harness errors.
- `--round5b-characterization` observations are stored separately in
  `_build/r5b-characterization-r4.json` and `_build/r5b-characterization-r5a.json`
  and are not counted in Round 5A pass statistics. Round 5A suite results are
  local candidate/acceptance evidence only, not a final release declaration;
  Batch 1C has not started and Round 5B remains deferred.

## 18. Batch 1B Round 5A Round 2 — Scope ownership and multi-instance acceptance

Round 5A Round 2 structurally reworks the Round 5A relation-scope model. It
changes no public API, CLI flag, `.mbti` interface, SQL/lineage output surface,
or frozen Batch 1A file; production changes are confined to `semantic/*.mbt`
(plus test files and scripts). It closes the two Round 5A blocking defects and
the false-pass acceptance defect, and records the two non-blocking items
(independent multi-instance reference model; unified fault-injection numbering
and real/simulated separation).

### 18.1 Final identity and scope model

Six concepts are separate and none is interchangeable with another:

- **`TableId`** — declared physical table identity.
- **`TableRefId`** — one physical FROM/JOIN/LET instantiation of a table.
- **`QualifierId`** — `priv struct QualifierId { raw : Int32 }`
  (`semantic/source_scope.mbt:8`), a private nominal logical qualifier identity
  allocated only by `Resolver::alloc_qualifier_id` (`Resolver.next_qualifier_id`
  is the only mutable resolver-level counter). It is never written into
  `FrameInput.table_ref_id`, `TableRef.id`, or `TableColumn.table_ref_id`, and
  physical references and qualifiers are never registered in one untyped
  integer-keyed map. Lookup never depends on a numeric relationship between the
  two counters; the only physical → logical initialization is
  `create_physical_relation_scope`, which builds a separate `RelationScope`
  value.
- **`ColumnId` (CID)** — value identity of an output/computed column.
- **`SlotId`** — index into a binding's ordered `original : Array[SourceSlot]`.
- **`SourceSlot`** — `SourceField(name?, cid, table_id, table_ref_id)` or
  `SourceWildcard(wildcard_cid, table_id, table_ref_id)`
  (`semantic/binding.mbt`), carrying per-slot physical origin metadata.
  Computed, constant and multi-source values record `(-1, -1)` rather than
  inventing a physical origin; `source_slots_for_columns` and
  `column_physical_origin` both derive slots from each column's real
  `ColumnOrigin` only.

`priv struct QualifierBinding { id : QualifierId, alias_name : String?,
original : Array[SourceSlot], allowed : Array[Int32], state : QualifierState }`
stores immutable exported slots, the persistent accessible slot subset and
`Active`/`Retired` state. It stores no `table_id`/`table_ref_id`.
`priv struct RelationScope { qualifiers : Array[QualifierBinding], visible :
Array[VisibleOwner] }` is a real value owned by `PipelineState.scope`
(`semantic/resolver.mbt:103`) and passed explicitly to lookups; join operands
carry their own `JoinSide { frame : Frame, scope : RelationScope }`
(`semantic/resolver.mbt:125`). Every update is copy-on-write
(`RelationScope::clone` at `source_scope.mbt:63`, local arrays, rebuilt
records); child, sibling and caller scopes are never mutated.
`Resolver` retains only the global qualifier-ID allocator and immutable
metadata; the earlier resolver-side arena (`Resolver.qualifiers`,
`Resolver.tref_qualifier`, `Resolver.source_scopes`, `register_qualifier`,
`register_logical_qualifier`, `relation_scope_for_frame`,
`retire_qualifiers_for_inputs`) is removed.

### 18.2 Visible ownership vs persistent qualified capability

`visible : Array[VisibleOwner]` records which qualifier currently owns each
visible output CID (`VisibleOwner { cid, owner }`), recomputed by
`reconcile_scope` through `choose_visible_owner` (explicit ownership first,
then a unique same-alias qualifier, a slot matching both CID and physical
origin, or a slot containing the CID). `allowed` records which exported slots
remain persistently addressable through qualification. The two are separate:
`effective_qualifier_columns` emits `allowed` slots in original order plus
immediately visible columns explicitly owned by that qualifier; a `Retired`
binding has no persistent slots left but may still own immediately visible
output columns.

- **Full exit** — `reconcile_scope` drops a qualifier only when
  `allowed.is_empty()` and it has no visible owned column. A fully exited
  instance is removed from `scope.qualifiers`, so it takes no part in lookup,
  uniqueness/ambiguity, wildcard expansion, or OPEN materialization, does not
  block a new same-alias instance, and cannot be revived by `derive` or a
  transparent select. `apply_exclude_actions` removes a whole-alias exclusion
  (`!{alias.*}`) from the current bindings immediately.
- **Partial invalidation** — a slot removed by `!{alias.col}` or `!{col}` (or
  closed by a narrowing projection) leaves remaining slots in `allowed` and
  changes `Active` to `Retired` only when `allowed` becomes empty; remaining
  slots stay addressable.
- **Duplicate names and ordering** — the ordered `original`/`allowed` arrays
  preserve duplicate names, anonymous slots and OPEN wildcards; the view is an
  `Array[FrameColumn]`, never a `Map[String, Column]`, and no over-rejection is
  introduced for names that are still uniquely resolvable.
- **Unified view** — `effective_qualified_columns(frame, scope, alias)` at
  `source_scope.mbt:501` (delegating to `effective_qualifier_columns` at
  `source_scope.mbt:436`) is the single authoritative qualified view.
  `lookup_qualified_with_schema` (`semantic/resolver_env.mbt:968`) and
  `columns_for_alias_with_schema` (`resolver_env.mbt:1064`, a direct
  delegation) both consume it; a frame with no current binding for the alias
  (unmanaged outputs such as post-aggregate group keys) falls back to direct
  frame alias columns. Qualified single-column lookup and `alias.*` expansion
  therefore cannot disagree.

### 18.3 State propagation audit

Scope transitions were audited across all state-mutating paths:

| Path | Scope behavior | Site |
|---|---|---|
| `from` / physical instantiation | fresh `create_physical_relation_scope(alias, table_id, table_ref_id, frame_cols)`; separate logical scope, no physical ID overwrite | `semantic/resolver_env.mbt:786`; callers in `resolver_pipeline.mbt` |
| LET import / re-instantiation | fresh physical scope per import | `resolver_env.mbt:786` |
| `join` | both sides lowered with their own `JoinSide`; condition lookup uses `lookup_join_qualified_with_schema(left, right, ...)`; output scope is `combine_join_scopes(merged_frame, left_scope, right_scope)` on copies | `resolver_setop.mbt:131`, `resolver_env.mbt:1022` |
| `derive` | all items evaluated, frame fields updated, then `reconcile_scope(state.frame, state.scope)` | `resolver_pipeline.mbt:1950` |
| `select` | per-item `held` slots and `blocked_names` applied to an owned copy of bindings, then reconciled | `resolver_pipeline.mbt:2542-2592` |
| `select !{...}` | resolved `ExcludeAction`s applied by `apply_exclude_actions` to a cloned scope, then reconciled | `resolver_pipeline.mbt:2726-2727` |
| `group` / `aggregate` | `group` reconciles on exit; `aggregate` forms a new relation with `RelationScope::empty()` | `resolver_window.mbt:167`, `444` |
| `window` | inner pipeline runs with the carried scope; scope unchanged except inner frame transitions | `resolver_pipeline.mbt` stage dispatch; `resolver_window.mbt:456` |
| `filter` / `sort` / `take` | do not change visible columns or qualified sources; scope carried unchanged by `PipelineState` | `resolver_pipeline.mbt:1643/2816/2872` |
| `loop` | loop self-reference and loop output each get a fresh physical scope | `resolver_setop.mbt:488/646` |
| `append` / `remove` / `intersect` | output forms a new relation with `RelationScope::empty()` | `resolver_setop.mbt:327` |
| relation function call / re-alias | `re_alias_piped_state` builds a fresh logical scope through `register_output_qualifier(new_alias, cloned_frame.columns)` and rewrites cloned frame inputs' alias text only | `resolver_callable.mbt:783` |

### 18.4 Schema-aware versus schema-free boundary

The qualified view is independent of schema availability: slots carry their
real physical origin in both modes and `SourceWildcard` keeps the wildcard CID
of its own physical instance (including an OPEN table in a non-first input).
Schema-aware ambiguity evidence (`resolved_origins` / `schema_backed`) is
unchanged from Round 3/4; schema-free OPEN wildcard overwrite and unqualified
mixed-name resolution keep their documented conservative limits. Same-table
distinct instances (`a = t`, `b = t` or self-join `p`) are kept distinct by
physical `table_ref_id` and separate `QualifierId`s; equal data values never
merge their sources.

### 18.5 Round 5B hooks and boundaries

Private helpers in `semantic/source_scope.mbt`, all used by production code (no
unused stubs): `create_physical_relation_scope` (189),
`bind_current_relation_as_alias` (245), `register_output_qualifier` (257,
documented alias of the former), `reconcile_scope` (384),
`effective_qualifier_columns` (436), `effective_qualified_columns` (501),
`combine_join_scopes` (522), `apply_exclude_actions` (560),
`choose_visible_owner` (349), `find_owner_in_scope` (310),
`column_physical_origin` (294), `source_slots_for_columns` (213), and
`RelationScope::clone` (63). The task-book capability names
`project_relation_scope`, `exclude_relation_slots`, `apply_derive_ownership`,
`resolve_qualified_slot`, `expand_qualified_slots` and
`snapshot_relation_scope` were not added as separate dead functions; the
corresponding behavior lives in `apply_select`'s copy-on-write update,
`apply_exclude_actions`, `apply_derive` + `reconcile_scope`,
`lookup_qualified_with_schema` over the unified view, the `effective_*`
expansion, and `RelationScope::clone`. `register_output_qualifier` is used by
`re_alias_piped_state` (`semantic/resolver_callable.mbt:783`);
`combine_join_scopes` by `apply_join` (`resolver_setop.mbt:131`);
`create_physical_relation_scope` by `resolver_env.mbt:786` and
`resolver_setop.mbt:488/646`; `apply_exclude_actions` and `reconcile_scope` by
`resolver_pipeline.mbt:2726/1950/2590` and `resolver_window.mbt:167`.

Supported function re-alias range: relation-function calls and piped relation
re-aliasing go through `Resolver::re_alias_piped_state`
(`semantic/resolver_callable.mbt`), which accepts a relation whose current
frame has at most one open wildcard (a piped relation with multiple open
wildcards is rejected with `invalid_transform` and hint
`narrow columns with select { ... } before re-aliasing the joined relation`).
It builds a fresh logical qualifier over the current ordered output CIDs
(`register_output_qualifier`), rewrites only the alias text of cloned frame
inputs, never restores fields already lost from the visible frame, never
inherits old qualifiers, and never overwrites physical `FrameInput` identity
fields. Nested re-alias chains are covered by R5A2-08; re-aliasing a
multi-source joined relation is covered by R5A2-09 (three physical joins under
one logical alias with per-field origins), and the old `qid`/`tref` collision
regression is covered by R5A2-01/02/03 and MT01/MT03.

RI-04 (complex relation function / re-alias), RI-05 (GROUP/WINDOW), RI-06
(LOOP and open relations), RI-07 (schema correlation) remain Round 5B
characterization items unless listed as improved/covered in 18.14. No 5B
completeness is claimed.

### 18.6 White-box invariants and tests (WB01–WB15)

`semantic/semantic_wbtest.mbt` gains five tests (lines 265, 359, 416, 477,
531) using private-access helpers `wb_make_resolver`, `wb_resolve_state`,
`wb_slot_cids`, `wb_frame_cids`, `wb_alias_frame`:

| Test (line) | What it proves | WB mapping |
|---|---|---|
| `wb: Round 5B bind_current_relation_as_alias expands [0,3,2,4] with structural identity isolation` (265) | `from t \| derive {amount = amount * 2, extra = amount + 5}` yields frame CIDs `[0,3,2,4]` while the `t` binding keeps `original=[0,1,2]`, `allowed=[0,1,2]`; binding alias `w` adds no TableRef/table, gets `w_qid != t_qid`, slots `(cid0, 0, 0)`, `(cid3, -1, -1)`, `(cid2, 0, 0)` and `allowed=[0,1,2,3]`; original scope untouched (`visible` length 2); `effective_qualified_columns(..., "w")` returns CIDs `[0,3,2,4]` / names `[id, amount, dept, extra]`; `lookup_qualified_with_schema` `w.amount -> cid 3`, `w.id -> cid 0` | WB02, WB03, WB06, WB14, WB15 |
| `wb: private QualifierId never enters physical identity fields or overwrites a TableRef binding` (359) | `t_qid.raw=0` and `frame.inputs[0].table_ref_id=0`; `w_qid.raw=1`; a following `from u` has `table_ref_id=1` — numerically equal to `w_qid.raw` — yet is independent: `u` binding gets a new `QualifierId` (raw 2), `w` view remains `[0,1,2]`, `t` state unchanged | WB01, WB03 |
| `wb: parent, child and sibling scopes own independent copy-on-write state` (416) | child `apply_exclude_actions(parent.scope, [ExcludeQualified("t", 1)])` + reconcile gives `allowed=[0,2]`, view `[id(0), dept(2)]`, `t.amount NotFound`, `t.id FoundSingle(0)`; sibling `ExcludeAlias("t")` leaves zero qualifiers/visible; parent and `parent_snapshot` remain `allowed=[0,1,2]`, `visible` 3 | WB05, WB07, WB08, WB12, WB14, WB15 |
| `wb: fully exited qualifier is removed and same-alias new instance does not see it` (477) | after `join u` and `ExcludeAlias("u")`, `after.qualifiers` contains only `t` and `qualifiers_for_alias("u")` is empty; a fresh `from t join u = v (...)` gets a new `u` qualifier with `id != old_u_qid`, its own original slots and matching `effective_qualified_columns` view | WB04, WB06 |
| `wb: multi-source re-alias keeps per-slot wildcard physical origins` (531) | schema-free `from e = t join d = u (e.id == d.k)` re-aliased to `w` keeps ≥2 `SourceWildcard` slots whose first two `(table_id, table_ref_id)` differ; unified expansion emits ≥2 `All(Some("w"), ...)` columns with distinct origins | WB09, WB10, WB11 |

WB13 (JOIN condition left/right real scopes) has no dedicated white-box test;
it is covered by black-box R5A2-01/03/04/07/08/10/14 and the existing
`semantic_test.mbt` join tests through the actual `ExprMode::Join(JoinSide,
JoinSide)` code path. No old white-box assertion was modified in this round:
the five pre-existing tests in that file are unchanged and there was no
qualifier-map white-box mapping test in the Round 5A file to replace (the old
map tests had already been removed together with the old implementation in an
earlier round). `semantic/semantic_test.mbt` is unchanged in this round.

### 18.7 Test entry points, counting separation, and old-test record

- `scripts/test_sqlite_schema_identity.py` gains `--round5a-r2-only`
  (report key `round5a_r2`, report sections `round5a_r2_permanent_regressions`
  and `overall.round5a_r2_ok`), and runs the Round 5A Round 2 suite in the
  default full acceptance as well; no previous section, count, flag or exit
  code semantic was changed.
- `scripts/semantic_r5a_r2_suite.py` defines the permanent cases, the model
  runner glue, negative/positive injections, the false-pass reproduction,
  suite-level injections, coverage integrity, the 5B characterization block,
  `run_round5a_r2_all` and `summarize_round5a_r2`.
  `scripts/semantic_multi_scope_model.py` is the independent model and
  `verify_observation` implementation.
- Statistics separate: main attempted/passed/failed vs `characterization_5b`
  (excluded from main totals); `real_db` SQL executions vs
  `simulated_injection=True, real_db=False` checks; `passed_through_real_acceptance`
  marks checks whose real observation came from the CLI; a 5B characterization
  result is never counted as a closed main requirement.
- Old test/expectation change record: the Round 5A `semantic_wbtest.mbt` held
  five tests and no qualifier mapping assertion; this round adds five tests
  without modifying the old five. `semantic_test.mbt` was not edited in this
  round (its Round 4 expectation change is recorded in 17.10). The only
  pre-existing test code modified in the Round 5A Round 2 working period was
  the Round 5A model/suite scripts themselves (new files) and
  `scripts/test_sqlite_schema_identity.py` (new entry point only).

### 18.8 Independent multi-instance reference model

`scripts/semantic_multi_scope_model.py` provides an independent Python
reference model for multi-instance relation scope behavior. It:

- generates **855 executable instances** (`generate_model_case_specs()`, IDs
  `R5A2-MODEL-001-M01` .. `R5A2-MODEL-855-M16`) across families **M01–M16**
  (family counts 48/96/192/40/31/24/32/52/25/48/28/73/30/40/64/32 and
  19 subclasses), 17 operation patterns and two schema modes (`closed` 782,
  `partial_open` 73);
- never reads candidate RQ/SQL or the SQLite result to construct expectations
  and never copies the candidate's qualifier/table-ref allocation; identity is
  symbolic (`T_first` / `U_first` instance tokens) and the generated PRQL is
  executed independently against SQLite with DDL;
- never pads counts with whitespace, comments, case or irrelevant constants:
  sources are de-duplicated by normalized text, 855 distinct rendered sources
  are executed, and 698 distinct semantic signatures are recorded (42 duplicate
  signature groups covering 199 cases are reported with labels and
  intersections; they are genuine different PRQL literals/family derivations
  with coinciding reduced signatures, not padding);
- covers the required subclasses at or above the required minima:
  re-alias interleaving with physical allocation (`re_alias_interleave` ≥128),
  exit/alias reuse/partial invalidation (`exit_alias_reuse_partial` ≥128),
  same-table distinct instances (≥64), partial-open (≥64), and single-column
  vs wildcard pairing (≥64);
- records positive relations and negative diagnostics as pairs where
  applicable (67 negative diagnostic instances; 68 paired checks), and every
  instance is verified through the same `verify_observation` over real CLI
  outputs (`compile` + real SQLite execution, `resolve --json`,
  `lineage --json`, `lineage --detailed --json`).

`validate_model_coverage(specs, results)` independently re-scans the case
operation sequences and checks 34 constraints (spec count ≥512, ID format,
sequence and uniqueness, all 16 families, each subclass minimum,
partial-open label vs schema mode, required operations present, operation
sequence matches operations, no single-table disguise, truthful same-table and
exit/reuse labels, positive/negative consistency, signature uniqueness,
rendered source uniqueness, result/spec metadata equality, and execution
status: expected diagnostic vs expected executed relation with real DB rows).
The status counts (855 executed specs, 788 positive relations, 67 negative
diagnostics, 16,855 checks) are reported separately from injected mutations.

### 18.9 Permanent regression cases R5A2-01..16

Each case in `build_permanent_cases()` records its PRQL/schema, independent
expected value/sources, reference SQL execution, expected diagnostic when
applicable and entry points:

| Case | Classification | Scenario |
|---|---|---|
| R5A2-01 | Blocking-01, logical re-alias join, physical source identity | wrapped relation function joins `u` with `this/that` and selects `l = x.amount, r = u.amount` |
| R5A2-02 | Blocking-01, logical re-alias, qualified wildcard | `let wrap = rel -> (from x = rel \| select {x.*})` over `t` |
| R5A2-03 | Blocking-01, JOIN context, equivalence pair | explicit `x.id == u.k` equals `this.id == that.k` |
| R5A2-04 | Blocking-02, alias exit/reuse, field preservation | `select !{u.*}` then `join u = v` then wildcard chain keeps `id, amount` |
| R5A2-05 | Blocking-02, alias exit/reuse, qualified single | same chain ending in `u.amount` resolves `v.amount` |
| R5A2-06 | Blocking-02, equivalence pair with R5A2-04 | fresh alias `z` over `v` equals reused `u` |
| R5A2-07 | same-table distinct instances | self-join `c = p join p` gives `p#ref1`/`p#ref2` |
| R5A2-08 | re-alias chain, JOIN context | `re1` then `re2` re-alias chain before join |
| R5A2-09 | multi-source logical output, per-field origin | one logical `r` over `t,u,v` keeps `a=t.amount, b=u.amount, c=v.amount` |
| R5A2-10 | project then rename join | removed `t.dept` stays removed; rename binds `tid/tamt` |
| R5A2-11 | partial slot invalidation | excluding `u.k` keeps `u.amount`; later `u.k` fails |
| R5A2-12 | visible owner vs capability | `derive {amount=100}` + `select !{u.*}` makes `u.amount` undefined |
| R5A2-13 | partial open, second input OPEN | t-only schema: `u.amount` keeps `u` wildcard identity |
| R5A2-14 | equal-value sources, same table distinct | `a = t`, `b = t` equal values stay distinguishable |
| R5A2-15 | scope isolation, white-box supplement | child exclusion + sibling derive leave parent intact; whitebox snapshot checks |
| R5A2-16 | alias reuse multiple times | three successive `u` aliases; only current `u = w` supplies `id, price` |

The 16 cases produce 436 checks in the run; every variant is verified by the
single `verify_observation` (compile + SQLite rows, RQ origin chain, ordinary
lineage sources, detailed lineage graph nodes/edges).

### 18.10 Metamorphic family MT01–MT12

`build_metamorphic_cases()` defines 12 independent metamorphic families, each
with its own preconditions and relation kind, checking the original case,
the transformed case, and that the stated relation holds (623 checks total):

| ID | Family | Relation requirement |
|---|---|---|
| MT01 | qualified alpha-renaming | renaming legal qualified instances preserves values and physical sources without capture |
| MT02 | physical allocation order perturbation | an extra unique-key self-join shifts physical ref allocation without changing rows/sources |
| MT03 | logical allocation order perturbation | adding two logical re-alias layers preserves values and per-field physical origins |
| MT04 | equivalent JOIN condition spelling | `this/that` equals explicit left/right qualifiers when both are legal |
| MT05 | qualified wildcard vs explicit closed expansion | closed `x.*` equals explicit contract-order expansion |
| MT06 | historical alias reuse vs fresh alias | reused `u` after full exclusion equals fresh `z` |
| MT07 | input value perturbation | changing only left/right amounts changes only `l`/`r`; keys fixed |
| MT08 | equal value sources | equal data values still leave `t.amount` and `u.amount` distinct in RQ/lineage |
| MT09 | projection and irrelevant column perturbation | adding/removing unrelated fields does not change retained sources |
| MT10 | child scope independent handling | child exclusion affects only child projection; parent/sibling stay intact |
| MT11 | same-table instance swap | swapping two `p` instances swaps physical refs even with equal paths/values |
| MT12 | append identity projection | keeping identical qualified slots/names/order is an identity transformation |

Alpha-renaming is counted once as MT01, not mixed into model case counts.

### 18.11 RQ and lineage real-origin verification

`verify_observation(case, observed)` checks real CLI observations from the
final output projection recursively:

- **RQ (`resolve --json`)**: every terminal output column must have a
  `columns` registry entry whose `origin` chain reaches expected
  `table_column(table_id, table_ref_id, column)` / `table_wildcard` /
  `computed` with expected `column_ref` dependencies; output ordinal, name, CID,
  physical table path, physical ref instance, source column and expression
  dependencies are compared structurally; constants may have no source but a
  missing origin is never accepted as a constant; an unexplained structure
  fails. Self-join `table_ref_id`s are compared for inequality without
  hardcoding numbers; root `columns` registry is never used as the output list
  by itself.
- **Ordinary lineage (`lineage --json`)**: checks output columns,
  `sources` entries (`table_path`, `table_id`, `table_ref_id`, `table_alias`,
  `column`, `is_wildcard`, `role`, `qualified_name`), direct vs predicate
  roles, and rejects missing/extra sources; `direct` and `predicate`/
  `execution` dependencies are not conflated.
- **Detailed lineage (`lineage --detailed --json`)**: separately validates
  `detailed_lineage.nodes`/`edges` from `output_column` through `column` to
  `source_column`, checking real dependency edges, `via_table_ref_id` /
  `via_table_alias`, column node identity and output ordinals; a correct
  ordinary lineage alone never marks detailed lineage as passed.
- Coverage: 816 model results carry RQ checks (3,414 checks), ordinary lineage
  checks (5,082) and detailed checks (7,662); permanent cases add their own
  variants and 16 detailed checks per case as applicable.

Validation extent and public observability limits (documented, not failures):
the checks verify real final-output RQ origin chains, ordinary lineage direct
and predicate sources, and detailed lineage node/edge graphs for the covered
cases, including structural table path, physical ref instance, alias, column,
role, opacity/incompleteness flags and output ordinals. They do not and cannot
verify from public CLI output alone: the private `QualifierId.raw` values,
`RelationScope` qualifier bindings, `allowed` slot indices, `visible`
ownership, or `SourceSlot` metadata (these are internal and not emitted by
`resolve --json`, `lineage --json` or `--detailed --json`); the RQ terminal
`relation.columns` list carries output names/kinds only, so output CIDs are
derived from the terminal `select`/`compute` transforms; shared `column` nodes
can be reused by several outputs and wildcard expansion nodes can be shared;
`detailed_lineage.execution_dependencies` is currently empty for these queries
(so execution-dependency correctness beyond the detailed value-dependency graph
is not observable); alias text and `qualified_name` change under
alpha-renaming; and numeric CIDs/table/ref IDs are per-query allocations whose
absolute values are never asserted. The negative controls
`R5A2-LIN-NEG-11..14` exercise the detailed graph separately from ordinary
lineage so a correct ordinary lineage alone cannot mark detailed validation as
passed.

### 18.12 Positive controls, fault injection, and the old 30/30 false pass

Every injection calls the same `verify_observation` with
`observed = real CLI output` and `mutated = mutate_one_property(observed)`:

- **Positive controls (9, `R5A2-POS-01..09`)**: the unmutated real response
  passes; correct sources (`l=t.amount, r=u.amount`), correct projection order,
  same-table distinct refs, correct predicate/direct distinction, complete
  detailed graph, internal ID renumbering kept consistent, key-order-preserved
  JSON, and a correct error diagnostic all pass. Simulated controls are not
  counted as real DB executions.
- **RQ negative controls (11, `R5A2-RQ-NEG-01..11`)** on R5A2-01/07/09 and the
  overwrite support case: delete origins, delete transforms, rewrite `l` to
  `u.amount`, point both outputs to one source, swap self-join physical refs,
  dangling CID 9999, delete output field, swap output slots, construct a
  `cid5<->cid6` dependency cycle, turn computed `a` into a sourceless constant,
  and strip an overwritten column's source. All 11 are rejected by the real
  verifier.
- **Lineage negative controls (14, `R5A2-LIN-NEG-01..14`)**: ordinary lineage
  source swap/delete/role/alias/ref/column/count/order mutations (10) and
  detailed-graph edge/node deletion, output-node removal, wrong via-ref and
  wrong node kind mutations (4, `11..14`). Each runs only on a real interface
  case that exposes the mutated information; all 14 are rejected.
- **SQLite result injections (12, `R5A2-SQL-INJ-01..12`)**: missing column,
  extra column, column order, column name, row loss, duplicate row, row
  multiplicity, NULL vs ordinary value, left/right value swap, duplicate-field
  merge, success↔diagnostic swap (both directions in one item), and wrong
  diagnostic code. All 12 are rejected by `verify_observation`. Old FI-5A gap
  mapping: gap 06 (column name), 07 (row loss), 08 (multiplicity), 09 (duplicate
  merge) are now explicit items 04/05/07/10; legacy 01/03, 02, 12, 13, 14,
  04/05 remain mapped; 10/11 had no historical definition and are covered by
  the new swap/wrong-code checks without backdating counts.
- **Old 30/30 false pass reproduction (`R5A2-FALSE-PASS-30`)**: the old
  multi-entry checker's 30 checks (15 SQL entries + 15 JSON-document entries)
  are reproduced; using the old corruption
  `d["columns"] = [{"name": c["name"]} for c in d["columns"]]; d.pop("transforms", None)`,
  the old verifier reports 30/30 passed both before and after corruption
  (applicable successful document entries 15, actually mutated 15). The new
  `verify_observation` rejects all 15 mutated entries and misses 0; the 15
  inapplicable entries (10 SQL entries without a JSON document, 5 diagnostic
  entries) are reported with their reasons.

### 18.13 Suite-level single-fault injection and coverage integrity

`run_suite_level_injections` checks the "real suite passes normally; a single
fault makes it fail; failure localizes to the target case; removing the fault
passes again; CLI file unchanged; no pollution of later tests" sequence for
five targets without modifying candidate CLI files (in-memory observation
mutation, SHA256 compared before/after, observation cache fingerprint compared):

| Injection | Suite | Target | Observed |
|---|---|---|---|
| `R5A2-SUITE-INJ-01-RQ` | permanent R5A2-01..16 | R5A2-01 | normal 16/16; single fault fails only R5A2-01; restore passes; cache clean; fresh run passes |
| `R5A2-SUITE-INJ-02-LINEAGE` | permanent | R5A2-01 | same pattern |
| `R5A2-SUITE-INJ-03-DETAILED` | permanent | R5A2-01 | same pattern |
| `R5A2-SUITE-INJ-04-SQLITE` | permanent | R5A2-01 | same pattern |
| `R5A2-SUITE-INJ-05-COVERAGE-INTEGRITY` | coverage validator | R5A2-MODEL-855-M16 | normal coverage ok; single deletion fails coverage and names the target; restore ok; CLI unchanged; cache clean |

`run_coverage_integrity` adds a positive control
(`R5A2-COV-POS`), five mutation checks (`R5A2-COV-INJ-01-DELETE`,
`02-DUPLICATE`, `03-WRONG-LABEL`, `04-REPLACE-SCENARIO`,
`05-SINGLE-TABLE-DISGUISE`) and a summary
(`R5A2-COV-SUMMARY`). Each mutation is rejected, localizes the target case and
restores to passing coverage:
- DELETE → `results_all_expected_ids_present` /
  `results_count_matches_specs` (missing `R5A2-MODEL-855-M16`);
- DUPLICATE → `results_no_duplicate_ids` / count mismatch (856 vs 855);
- WRONG-LABEL → `result_metadata_matches_specs` (`family`, `subclasses`);
- REPLACE-SCENARIO → metadata mismatch (`family`, `subclasses`, `source`,
  `operation_sequence`, `operations`, `semantic_signature`);
- SINGLE-TABLE-DISGUISE → `no_single_table_disguise`.

### 18.14 5B characterization (separate)

`run_r5b_characterization(bin_path)` runs 14 queries (plus a summary row,
`R5A2-5B-CHAR-SUMMARY`) through the real CLI and SQLite, comparing against an
independent expectation and the R4/R5A historical records. These results are
printed and stored separately under `characterization_5b`, are excluded from
main attempted/passed totals, and are labeled `characterization_only=True`,
`not_counted_in_main_stats=True`:

| Status | Count | Queries |
|---|---:|---|
| 已改善 (improved) | 3 | `RI-04-function-star`, `RI-04-function-qualified`, `RI-05-group-select` |
| 已覆盖 (covered) | 5 | `RI-04-function-baseline`, `RI-05-group-aggregate`, `RI-07-setop-output`, `RI-06-loop-full-schema-amount-control`, `RI-06-loop-t-only-no-loop-amount-control` |
| 仍错 (still_wrong) | 1 | `RI-06-loop` (task-book open loop case with t-only schema accepts `amount` as `table_0.amount`) |
| 未验证 (unverified) | 5 | `RI-05-group-old-source`, `RI-06-loop-qualified`, `RI-07-setop-qualified`, `RI-06-loop-t-only-qualified-t-amount`, `RI-06-loop-t-only-qualified-u-amount` |

The two Round 5A-improved examples are `RI-04-function-star` (relation
function re-alias + star returns `(id, amount, dept, extra)` with
`(1,18,7,14)/(2,4,8,7)`) and `RI-05-group-select` (`group` + `select` keeps
`dept`: `(1,9,7)/(2,2,8)`). The open loop case `from t / loop (filter false) /
join u (this.id == that.k) / select {amount}` with only `t` in the schema is
still accepted (returns `table_0.amount`), a pre-existing Round 5B open
relation limitation, not a new regression of the scope architecture; with a
closed schema it is rejected as `ambiguous_column`, and without the loop the
same open query is also `ambiguous_column`. The additional t-only loop probes
(`select {t.amount}` after loop → `undefined_ident`; `select {u.amount}` → rc 0)
are recorded as unverified boundaries, not as closed requirements.

### 18.15 Historical reverse validation

With the preserved Round 5A CLI (SHA256
`3019e44ef7afaf15e4ddbab5eace4c2d1b672594174c85c0d91d2355a38afa8c`),
`--round5a-r2-only` returns exit 1: 856/942 passed, **86 failed**, 0 harness
errors, `integrity_ok=false`. The failures are real semantic failures including
Blocking-01 SQL data errors (`R5A2-01` observed `[(90,90),(20,20)]` vs expected
`[(9,90),(2,20)]` plus wrong RQ/lineage/detailed sources), Blocking-02 field
loss (`R5A2-04` observed columns `["id"]` vs expected `["id","amount"]`), 60
model failures (`R5A2-MODEL-464..515-M08` 52 and `750..757-M14` 8), MT04,
`R5A2-RQ-NEG-03`, `R5A2-SQL-INJ-09`, 6 positive controls, 5 suite injections
(normal suite not green), and 7 coverage-integrity results (model/spec
mismatch on the old CLI). With the preserved Round 4 CLI (SHA256
`990208da493d78729a9a1a55963e47936b419753b6f8bd7ff03f2371c07f198f`), exit 1:
881/942 passed, **61 failed**, 0 harness errors (`R5A2-12` still missing, 47
model failures, false-pass-30 not all passing on R4, 5 suite injections, 7
coverage-integrity, plus the 5B characterization block reports these R4 states
as baseline).

### 18.16 Validation evidence

- Toolchain: `moon 0.1.20261126 (ccd306a 2026-11-26)`, Python 3.13.14, SQLite
  3.53.1. `moon check` passes (10 tasks). `moon test --target wasm-gc`
  240/240, `--target js` 245/245, `--target native` 240/240.
- Candidate CLI `_build/cli-batch1b-r5a-r2/moonprql.exe` (2,561,024 bytes,
  SHA256 `8e5efefa98450982f4a10baff5cd9b7d0542e8497e83b4e2bda5687c2838aa8d`).
- `--round5a-r2-only` on the candidate: 942/942 main checks passed, 0 failed,
  0 unsupported, 0 not_run, 0 harness errors, `integrity_ok=true`,
  `counts_ok=true`; sections 16 permanent, 855 model, 12 metamorphic, 11 RQ
  negative, 14 lineage negative (4 detailed), 12 SQLite injections, 9 positive
  controls, 1 false-pass reproduction, 5 suite injections, 7 coverage
  integrity; real SQLite executions 853 (permanent variant SQL 19 + model SQL
  788 + metamorphic 27 + false-pass SQL entries 10 + characterization-derived
  9); coverage checks 34/34; 5B characterization 14 queries reported separately
  (see 18.14).
- Frozen Batch 1A checks on the candidate CLI: contract harness
  `test_semantic_contract_harness.py` exits 0 with all 67 FI groups passing and
  baseline integrity SHA256
  `8f7f0bb1977566166900e454cecfa26f9ce4f84858901c41ed14727e21970584`;
  `test_semantic_repair_acceptance.py` exits 0 (51 groups, 160+32 simulated
  repaired cases accepted, boundary notes unchanged); helper isolation passes
  all checks (exit 0); column identity baseline reports
  `EXPECTED_MATCH 570 / KNOWN_FAILURE 218 / UNRESOLVED 13`, `BASELINE MATCHED`
  (exit 0); strict mode reports 218 confirmed failures, 0 obligation
  violations, `new_failures=0`, `unexpected_passes=0`, `signature_drifts=0`,
  `harness_errors=0`, B03 204 (VALUE 162, COLUMN 42), B04 14, exit 1 (the
  expected strict nonzero outcome, not counted as a passing test).
- Full default schema-aware acceptance
  (`python -B scripts/test_sqlite_schema_identity.py --bin
  _build/cli-batch1b-r5a-r2/moonprql.exe --report
  _build/batch1b-r5a-r2-schema-report.json`): exit 0,
  `overall.all_ok=true`; matrix 640/640 (audit 640/640), schema-unaware
  downstream consumers 320/320, mid 64/64, B03 clearing 204 (all
  FIXED_WITH_SCHEMA; B03A 2, B03B 4, B03C 4, B03D 8, LINEAGE-AGREE 2, matrix
  152, mid 32), extra root-cause 131/131, Round 2 376/376, Round 3
  1023/1023, Round 4 551/551, Round 5A 519/519, Round 5A Round 2 942/942 main
  (5B characterization 14 queries + summary excluded, status counts as in
  18.14).
- Round 5A Round 2 suite results are local candidate/acceptance evidence only,
  not a final release declaration; Round 5B remains open and Batch 1C has not
  started.

---

## 19. Round 5A Round 3 独立语义验收强化（生产冻结）

本章描述 Batch 1B Round 5A Round 3 对**验收器、参考模型测试入口、白盒测试与文档**的强化。生产代码保持冻结：
候选 CLI `_build/cli-batch1b-r5a-r2/moonprql.exe`（SHA256
`8e5efefa98450982f4a10baff5cd9b7d0542e8497e83b4e2bda5687c2838aa8d`）未重新编译或替换；9 个
`semantic/resolver*.mbt` / `from_text.mbt` 文件仅做 CRLF→LF 纯换行规范化（规范化源代码 SHA256 完全相同），
`resolver_types.mbt` 原本即为 LF，未处理。所有注入统一经共享判定入口
`scripts/semantic_acceptance_oracle.py` 的 `verify_observation(case, obs)` 或明确标注的独立公开入口完成。

### 19.1 独立物理实例的建立与冻结映射（B01）

- 参考侧从独立期望（`instance_declarations` / `expected_items` / `predicate_expectations`）构造
  `ExpectedRelationInstance` 列表，不读取被测最终输出来生成期望实例。
- 实际侧从 RQ `relation.transforms` 的 `from`/`join` 引入事件构造 `ActualRelationInstance`，记录真实
  `TableRef`（`id`、完整 `source` 路径数组、逻辑 `name` 别名标签）以及该引入的列 CID 集合。
- `build_instance_mapping(expected_relations, rq_doc)`（`scripts/semantic_acceptance_oracle.py:834`）按结构、
  全路径（区分 `s1.t` 与 `s2.t`，不只看末段 `t`）、列 schema 和 `trace_cid` 解析的物理身份建立一一对应，
  返回不可变（frozen dataclass，字段为 tuple/mappingproxy）的 `FrozenInstanceMapping`（同文件 `:758`）。
  映射键是物理实例身份 `(path_tuple, table_id, table_ref_id)`，**不是** alias 字符串；`alias` 仅作查找标签，
  且跨文档 `table_alias` 与 RQ `TableRef.name` 的一致性由 `ref_alias` 单独强制检查。
- **禁止从最终输出反推映射**：映射在 `build_context`（`:944`）中一次性冻结，后续 `verify_rq`、
  `verify_lineage`、`verify_detailed` 共享同一个 `VerificationContext`（`:782`），任何输出替换都不能改写映射。
- 每个实例交叉核对 `TableRef.columns` 的 CID 与 registry origin；三份公开文档
  （`resolve --json`、`lineage --json`、`lineage --detailed --json`）共用同一冻结映射，不允许各入口各自建立
  内部自洽但互不相同的实例置换。

### 19.2 为什么禁止从最终输出反推实例映射

若用最终投影列的来源去“认领”期望实例，错误查询只要把 `select {b.id, a.amount}` 的两个列来源互换，
反推映射就会跟着把 `a↔b` 的期望身份一起对调，从而“内部自洽地”通过验收（Round 5A Round 2 旧验证器假通过
正是 B01 根因）。冻结映射只依赖独立引入声明与 RQ 引入事件；映射完成后，最终输出 CID 的来源必须与该映射
匹配（符号叶子经 bijection 核对），自连接中数值相等的列（例如 `a.amount` 与 `b.amount` 取值相同）也无法借
数值相等掩盖实例偷换。`INST-01..16` 与 `B01-REAL-G1/G2-*`（真实可编译执行、甚至 SQLite 行值与列名完全相同的
错误 PRQL 查询）专门验证这一点；`obs["source"]` 恢复为正确文本也仍然拒绝。

### 19.3 合法 ID 重编号 / 一致 alias 重命名 vs 错误实例交换

- **合法统一重编号**（`INST-11`）：RQ `TableRef.id`、`cid` 与 lineage/详细图节点 `id`/`cid`/边端点按一致的双射
  同步重编号时通过。原因是实例绑定与图路径均通过冻结映射和 `trace_cid` 追踪到物理 `extern_table` 身份与列名，
  不依赖 CID 字面常数值（如 0/1）。
- **合法一致 alias 重命名**（`INST-12`）：同步修改 RQ `TableRef.name`、lineage/详细图来源 `table_alias`、源节点
  `table_alias` 与边 `via_table_alias` 时通过；若只改一处造成跨文档 `table_alias` 不一致，则以
  `INSTANCE_BINDING_MISMATCH` 拒绝。alias 是查找标签而非实例身份，因此不再对 `decl["alias"] == intro.name`
  做死相等要求。
- **错误实例交换**（`INST-02..09`、SUITE-R3-01）：只要物理 `(table_path, table_id, table_ref_id)` 组合与期望
  实例身份错位——即使输出名称、SQLite 行值完全相同——也会被 `verify_rq`/`verify_lineage`/`verify_detailed`
  独立拒绝，稳定类别为 `OUTPUT_PROVENANCE_MISMATCH` 或 `INSTANCE_BINDING_MISMATCH`。

### 19.4 谓词来源集合检查 vs 谓词表达式语义检查（B02）

二者是不同层次，不能互相替代：

1. **谓词来源集合检查**（`lineage.predicate_sources` 与图 `source_column` 来源）：回答“谓词用到了哪些物理列”。
   旧验证器只看来源集合，`this.id == that.k` 改成 `this.amount == that.k` 若未触发来源变化检查，或来源集合恰好
   相同（例如左 `t.id` 换成右 `b.id`）就可能漏检。
2. **谓词表达式语义检查**（`predicate_expectations` 对真实 RQ filter 表达式树）：`expected_predicate_origins`
   （`:1188`）与 `verify_rq`（`:1506`）递归比较 RQ 表达式节点（`column_ref`、`literal`、`binary`、`unary`、
   `computed`/`builtin_call` 等按当前 RQ schema 可观察形式核对）。支持的模型谓词 AST 为
   `ColumnRef / Literal / Binary / Unary`；等价归一化只包含可靠等价变换（如 `==` 左右交换及对称项整理），
   绝不允许 `==`→`!=` 或 `>`→`>=` 之类改变语义的“等价”。`column_ref` 的 `id` 同时受冻结映射和 CID 阶段可用性约束：
   - 引用的 CID 必须在已注册 CID 表中（否则 `UNKNOWN_CID`）；
   - JOIN 条件只能引用该 JOIN 完成时已引入/已计算且在可见阶段可用的列；引用后续 `derive` 计算列返回
     `INVALID_STAGE_REFERENCE`；
   - JOIN 必须存在 `filter`（缺失给 `MISSING_JOIN_FILTER`），数量与 `join` transform 对应；谓词不匹配给
     `JOIN_PREDICATE_MISMATCH` / `FILTER_PREDICATE_MISMATCH`；
   - 递归比较带 `visiting` 节点访问集合，循环引用给 `REFERENCE_CYCLE`（或图循环 `GRAPH_DEPENDENCY_CYCLE`），
     绝不依赖 Python `RecursionError` 崩溃充当拒绝。
   `FILTER` 的 `filter` 表达式同样走这套比较；谓词来源集合检查与表达式检查并列独立计数。

### 19.5 详细输出图、详细谓词图与执行依赖验证入口（B03）

详细血缘图不能只用摘要或“有节点”证明正确，三类义务分开验证：

- **详细输出图验证**（`verify_detailed`（`:2641`）中的输出分支与 `_validate_graph`（`:1803`））：对每个期望输出项，
  要求图中对应 `output_column` 节点（按 `output_index` 或关联 CID/`node_id` 定位）存在一条到正确物理
  `source_column`（正确 `table_ref_id`/完整路径实例与列名）的必要路径；不能由候选声明反推来源。
- **详细谓词图验证**（`verify_detailed` 中的谓词分支 `check_predicate_leaf`）：由独立谓词预期产生
  `ExpectedPredicateDependency`，用 RQ filter 表达式的叶子 CID 在详细图找到对应 `column` 节点，验证其存在
  通往预期物理 `source_column` 的必要路径，并且从该谓词起点可达的所有 `source_column` 都属于**该谓词条件**的
  预期物理叶子集合（拒绝同表错误列/额外来源边）。这只允许“同一谓词内多叶子共享中间节点”的合法共享，
  不因候选 `predicate_sources` 摘要被删而漏检（`GRAPH-07` 同时删摘要与边仍拒绝），也不强制整图是一棵树或
  节点数组顺序固定（`GRAPH` 系列覆盖合法共享节点、非树结构、节点重编号与数组换序正控）。
- **图完整性**：节点 `id` 唯一、无悬空边（`DANGLING_GRAPH_EDGE`）、`via_table_ref_id`/`via_table_alias` 与目标
  源节点一致、边方向为数据流方向（来源 → 使用方）、`table_alias` 与 RQ `ref_alias` 一致、图可达性无
  `GRAPH_DEPENDENCY_CYCLE`；普通 `lineage` 摘要、详细 payload 内嵌摘要与详细图三方交叉核对（不一致给
  `SUMMARY_DETAILED_MISMATCH`），同时摘要本身也按冻结映射独立核对（`OUTPUT_PROVENANCE_MISMATCH` /
  `PREDICATE_SOURCE_MISMATCH`）。
- **执行依赖（`verify_execution_dependencies`（`:3142`）公开 focused 入口）**：验证
  `execution_dependencies`、`file_sources`、`has_opaque_execution_dependency`。普通 JOIN 必须保持空依赖、
  `file_sources=[]`、`opaque=False`（`EXEC-DEP-01`），不得虚构执行依赖；真实嵌套窗口
  `std.rank(lag 1 amount)` / `std.rank_dense(lag 1 amount)` 产生 `rank_nested_window` 执行依赖且
  `dependency_cids`/`operator`/来源经 RQ 追踪核对（`EXEC-DEP-02`）。
  **已知观察边界**：窗口/rank 查询的普通 lineage 摘要与图使用 `relation_level`/`relation_input`/`window_context`
  抽象表示窗口上下文，而非纯 `direct` 源，RQ `trace_cid` 只沿表达式参数追踪，二者抽象层级不同。因此对 rank 类
  查询使用公开的 focused `verify_execution_dependencies` 严格核对执行依赖维度，不伪造“rank 全 lineage 图也按普通
  direct 规则通过”的结论；非窗口普通模型与固定案例仍全量走 `verify_observation` 三入口。

### 19.6 普通 lineage 摘要与详细图的一致性要求

`detailed` payload 中的 `lineage` 摘要与独立 `lineage --json` 输出按固定键集合
`("kind", "source_tables", "columns", "predicate_sources", "predicate_params", "has_opaque_predicate", "is_incomplete")`
逐字段交叉比较；任何一边篡改而另一边未同步都会被拒绝。反过来，仅修改 `detailed.lineage.nodes/edges`（保持摘要
不变）不会触发摘要交叉错误，从而能够干净地单独检验详细图检查是否真实有效（`GRAPH-02..05` 即利用这一点单独
考验图必要路径检查）。普通 lineage 的 `sources` 与详细图中 `output_column` 可达的 `source_column` 集合也相互核对。

### 19.7 真实执行、正向控制、负向注入的统计边界

- 所有注入测试返回统一字段：`case_id`、`injection_id`、`entry_point`、`original_ok`、`mutation_applied`、
  `expected_failure_category`、`actual_failure_category`、`negative_rejected`、`restored_ok`，并附
  `independent_entries_ok`、`compile_untouched_valid`、`used_real_cli`、`used_real_sqlite`、`cache_hit`、
  `verifier_used_cache_for_verdict`、`simulated_modified_fields`。
- **负向注入通过（`passed`）**要求同时满足：原始观测通过、故障真实施加、注入后返回 `ok=False` 且
  `failure_category` 属于稳定语义类别集合（`ALL_CATEGORIES`）并落在该测试预期类别内、`errors` 非空、要求的
  独立公开入口（`verify_rq`/`verify_lineage`/`verify_detailed`）在无异常退出的情况下也独立拒绝、候选
  `compile` 结果未被改动且 `rc=0`、移除注入后恢复通过。**字典字段数变化、source 字符串差异、测试编号存在、
  候选编译失败/异常退出、JSON 解析失败或未捕获 Python 异常都不算语义拒绝**（`harness_error` 或入口异常会
  让 `integrity_ok=False`，绝不计为注入通过）。负向拒绝数与负向测试 `passed` 数分开统计（本套件 50/50 局部
  负注入 `negative_rejected=True` 且 `passed=True`）。
- **真实 CLI 与 SQLite**：正控/负控的基础观测均来自真实 CLI（`compile`/`resolve`/`lineage`/`--detailed`）与
  真实内存 SQLite 执行。观测缓存（`RawObsProvider` 与模型 `obs_cache`）**只存原始观测 JSON**，每次判定都深拷贝
  后重新调用 `verify_observation`；缓存命中如实记为 `cache_hit=True`/`fresh_cli_execution_for_base=False`，
  绝不把缓存命中写成新的真实 CLI 执行次数。套件级注入 `SUITE-R3-01..06` 同时用缓存原始观测路径和完全无缓存的
  全新真实 CLI 路径各跑一遍，确认失败 case 定位、类别和未受影响 case 完全一致。
- **套件级注入分层**：`run_suite_probe_core`（正常验证核心）→ `run_r3_coverage_obligations` 与
  `summarize_round5a_r3`（覆盖聚合）→ `run_r3_suite_injections`（注入驱动）→
  `test_sqlite_schema_identity.py` 中共享的 `_compute_round5a_r3_overall` 与 `main()`（顶层报告与退出码）。
  `--round5a-r3-suite-probe` 是非递归内部探针入口（报告明确标注 `mode="round5a-r3-suite-probe"`，不冒充完整
  默认矩阵重跑），用于在真实子进程中验证 `overall.all_ok`、`overall.round5a_r3_ok` 和进程退出码。
- **适用/不适用义务**：`verify_observation` 返回 8 个维度义务（`instance_mapping`、`rq_output`、`rq_predicate`、
  `lineage_direct`、`lineage_predicate`、`detailed_output_graph`、`detailed_predicate_graph`、
  `execution_dependency`）及 `not_applicable_reasons`。适用义务必须 `applicable=True 且 checked>0`（禁止空义务
  假通过）；不适用必须给出具体原因。855 个模型案例中 788 个关系成功案例 8 维全部适用且非空（合计 6304 个适用
  义务单元），67 个预期诊断案例 8 维均不适用并附原因（536 个不适用义务单元，诊断案例自身另行严格校验编译
  `rc != 0` 与 stderr 诊断码与独立期望一致）。

### 19.8 NB01 CID owner 已证明范围、构造不变量与剩余风险

本轮未修改任何生产作用域代码。审计与白盒测试（`semantic/semantic_wbtest.mbt` 中 `WB-R3-01..12`，连同原有
白盒测试在 native 下共 22/22 通过，三目标 MoonBit 测试均全过）确认以下**构造层不变量**：

- `QualifierId`（`source_scope.mbt:131` `alloc_qualifier_id`）是单调分配的私有 nominal 类型，绝不写入
  `TableRef.id`/`TableRefId`/物理 `table_ref_id`；`RelationScope` 为 copy-on-write（`clone()`），父子/兄弟
  scope 互不污染。
- `QualifierBinding.allowed`/`original`（及 `state: Active/Retired`）是**持久限定槽位权限**，而
  `scope.visible` 与 `owner_for`（`source_scope.mbt:106`）是**当前 frame 立即可见列 owner**，两者生命周期不同：
  `apply_select`（`resolver_pipeline.mbt:2036`）只让 `alias.*` 等 source-preserving 投影保留 `allowed`；普通
  非限定投影或同名替换项将 `allowed` 清空并置 `Retired`，同时 `visible` 按当前 frame 列记录 owner（`Assign`
  重命名列 alias 为 `None`）。因此“`allowed=[]`/Retired”不表示立即可见 owner 丢失，“旧持久槽位 Retired”也
  不会让旧列重新成为立即可见 owner（`WB-R3-08`）。
- `effective_qualifier_columns`（`source_scope.mbt:436`）与 `effective_qualified_columns`（`:501`）是
  `lookup_qualified_with_schema` 和 `alias.*` 的唯一视图入口：先列 `allowed` 持久槽位，再补 `visible` 中
  `alias` 匹配且 `owner_is` 成立的列（按 name+cid 去重）。
- `Frame::upsert_derived`（`frame.mbt:290`）契约是替换首个同名 `Single` 并丢弃后续同名 `Single`：在 JOIN 后
  `derive { amount = ... }` 会把 `t.amount` 和 `u.amount` 都移出立即可见 frame（新列 owner 为 `None`），
  但持久 `q.allowed` 仍保留原 `t.amount`/`u.amount` CID，`t.amount`/`u.amount` 限定查找仍精确返回原物理 CID
  （`WB-R3-06` 专门验证这一易误判处）。
- 合并路径：`combine_join_scopes`（`source_scope.mbt:522`）仅在 `apply_join`（`resolver_setop.mbt:131`）调用；
  `resolve_relation_arg_with_alias` 对 `Param(bound)` 递归实例化 `bound.expr` 产生新物理 TableRef 与新 CID
  （左右输入 CID 不相交）；`re_alias_piped_state`（`resolver_callable.mbt:756`）为 `from x = rel` 创建单一新
  scope 替换旧 scope，不继承旧 qualifier、不改物理 `FrameInput` 字段。

**NB01 裁决（三选一中的选项 1，限定范围）**：在上述已审计构造不变量、当前支持的关系 scope 路径以及白盒测试
`WB-R3-01..12` + 855 个独立多实例模型案例范围内，当前字段所有权与限定槽位机制**充分且无新发现生产错误**。
这**不是**对全部可能 PRQL 输入空间的数学证明。仍保留风险的未穷举路径包括：深层嵌套高阶关系函数叠加多层
逻辑 re-alias 与多 open wildcard 的交叉组合、部分 open schema 下多步 `exclude`/`derive` 同名覆盖与循环/集合运算
边界交叉、以及并发/异常恢复等非当前模型生成路径。白盒测试是有限案例集合，抽样通过不写成全面证明。

### 19.9 NB02 wildcard 契约与尚未处理的 Round 5B 问题

- 新增固定永久回归 `R5A3-WILDCARD-01`（逻辑 re-alias 包装函数内 `join u (this.id == that.k)` 后 `select {x.*}`）：
  在 R5A-R2 上 SQLite 真实返回 `t` 的 `id, amount, dept` 三列 `[(1,9,7),(2,2,8)]`，RQ/普通 lineage/详细图 direct
  来源全部归属 `t` 实例，谓词来源同时包含 `t.id` 与 `u.k`；历史 R5A CLI（SHA256 `3019e44e…`）真实编译为 `u`
  的 `k, amount` 并被新验证器以 `OUTPUT_PROVENANCE_MISMATCH` 拒绝。变体覆盖显式 `x.id == u.k`（历史 R5A 直接
  编译诊断失败）、仅左 schema、仅右 schema、完全无 `--schema-json`、同表不同实例自连接。
  对 OPEN 关系（如仅右 schema 或无 schema 下 t 开放）：不强求静态具体列，静态可观察能力为 1 个来自 `t` 实例的
  `is_wildcard` 通配项，而 SQLite 真实执行仍为 `t` 的三列三行（此处为 2 行数据）；静态与 SQLite 结果在报告中分开
  报告，不把 OPEN wildcard 静态项当成已知完整列清单。
- **Round 5B 未处理问题（不计入 5A 已解决范围）**：RI-04（复杂关系函数/re-alias）的
  `function-baseline` covered、`function-star`/`function-qualified` improved 仅代表对应 3 个样本，不代表
  RI-04 全部组合关闭；RI-05 仍有 `RI-05-group-old-source` unverified（`group-select` improved、
  `group-aggregate` covered）；RI-06 仍有 `RI-06-loop` still_wrong（t-only 开放 schema 下 loop 后非限定
  `amount` 被静默接受为 `table_0.amount`）以及 `loop-qualified`、`loop-t-only-qualified-t-amount`、
  `loop-t-only-qualified-u-amount` 共 3 项 unverified；RI-07 仍有 `RI-07-setop-qualified` unverified
  （`setop-output` covered）。以上 14 个 5B 特征查询（加 1 个汇总行共 15 行）全部单独存放于
  `characterization_5b`，不纳入主验收通过/失败总数。

### 19.10 Round 5A Round 3 命令与报告入口

- 专项全量：`python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b-r5a-r2/moonprql.exe --round5a-r3-only`
  → 默认写 `_build/batch1b-r5a-r3-only-report.json`（以及 `-injection-report.json` 与 `-historical-cli-report.json`），
  预期 93 项 R3 检查全过（9 个 section 数量固定为 16/20/22/8/6/4/5/5/7，由 `EXPECTED_R3_SECTION_COUNTS` 校验）。
- 完整默认：`python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b-r5a-r2/moonprql.exe`
  → 包含旧 matrix 640 / mid 64 / consumers 320 / FIXED_WITH_SCHEMA 204 / extras 131 / Round 2 376 / Round 3 1023 /
  Round 4 551 / Round 5A 519 / Round 5A R2 942 主检查，并新增执行 Round 5A R3 的 93 项；未传 `--report` 时默认写
  `_build/batch1b-r5a-r3-schema-report.json`，`all_ok` 纳入 `round5a_r3_ok`。
- 旧参数兼容：`--round5a-r2-only` 保持不变（未传 `--report` 时不写文件；任何模式下脚本都拒绝把报告写到两个冻结
  R2 报告路径 `_build/batch1b-r5a-r2-schema-report.json` 和 `_build/batch1b-r5a-r2-r2-only-report.json`，防止误覆盖）。
- 确定性单例重放：
  `python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b-r5a-r2/moonprql.exe --round5a-r3-only --round5a-r3-case INST-02`
  （默认写 `_build/batch1b-r5a-r3-case-replay-report.json`，报告中显式标注 `full_r3_suite_executed=false` 和单例范围说明）。

## 20. Batch 1B Round 5B：复杂关系边界、字段绑定确定性与递归/集合关系语义

> 阶段说明：本节记录 Batch 1B Round 5B 的正式裁决与在本轮验收器覆盖范围内的验证结论。§19.9 中
> `RI-06-loop still_wrong` 是 Round 5A Round 3 阶段的历史表征记录，保留原文不改写；该缺陷在本轮
> 已实施生产修复并通过独立回归，历史状态与当前正式状态在报告中分列。本节结论同样不是对全部 PRQL
> 输入空间的数学证明，也不表示 Batch 1B 整体已放行。

### 20.1 本轮修复范围与 RI-04～RI-07 状态

| 分组 | 初始风险评分 | 本轮结论 | 实际变更性质 |
|---|---|---|---|
| RI-06 递归 `loop` 字段绑定与来源 | 7/10（Blocking） | 已修复并验证（在回归覆盖范围内） | 生产代码修复（`semantic/binding.mbt`、`semantic/resolver_setop.mbt`）+ 永久回归 |
| RI-04 关系函数与 re-alias 来源保持 | 中（非阻塞复验） | 在覆盖契约范围内符合裁决 | 仅补正式永久回归与边界验证，未改函数路径生产代码 |
| RI-05 `group` 分组键恢复与聚合限定 | 中（非阻塞复验） | 在覆盖契约范围内符合裁决 | 仅补正式永久回归与边界验证，未改聚合路径生产代码 |
| RI-07 集合操作后的限定退出与位置映射 | 中（非阻塞复验） | 在覆盖契约范围内符合裁决 | 仅补正式永久回归与边界验证，未改 `apply_set_op` 生产代码 |

### 20.2 LOOP 是新逻辑关系边界

- `loop` 完成后产生新的物理输出关系（独立 `TableRefId`、全新输出 CID 与 LoopWildcard origin），
  不是把 initial 的表实例原样延长。
- 因此 `from t loop (...) ... select {t.*}`、`select {t.amount}`、`select {t.dept}` 均为 `undefined_ident`；
  普通非限定输出名（如 `amount`、`n`）可以正常访问。
- `self_ref` 物理实例拥有全新重映射的 CID 与 wildcard origin（不复用 initial 的数字或旧 TableRefId）；
  RQ 中 `loop.self_ref` 引用自身 `initial` 列是合法递归自引用，验收器只检查 CID 闭合与列数一致，不把合法
  self-reference 当作引用环拒绝。

### 20.3 值来源（A）、名称绑定确定性（B）、当前访问权限（C）分离传播

- `FieldBinding` 同时承载 provenance（来源）、`schema_backed`（schema/目录证据确定性）与
  `resolved_origins`（已解析来源 origin 集合），但 **A（列值物理来源）≠ C（当前用户能否按某限定名访问）**：
  - LOOP 输出列的 provenance 保守合并 initial 与 step 两分支来源（`u.amount` 的来源只属于 `u`）；
  - 同时 LOOP 输出以非限定 `Single` 列进入新 scope，旧 `t` 限定符退出，故 `t.amount` 不可访问；
  - 在 LOOP 输出之后再 `join u` 时，LOOP 输出列若因 schema 证据不完整而落入名称兼容分支，会被
    `join u` 的 OPEN 潜在同名列影响确定性判定。
- 修复核心：`binding.mbt` 不再让未显式登记的 `LoopCol` 回退到 `physical_binding(false)`（无 schema
  证据而落入名称兼容分支导致假确定），而是：
  - `slot_catalog_schema_backed`（`semantic/binding.mbt:188`）区分**真实 catalog `schema_tref_cols`
    证据**与内联字面量默认导出的伪 `schema_backed=true`，不把整 catalog 非空或无关字段当作证据；
  - `bind_recursive_input_columns`（`semantic/binding.mbt:213`）把 initial 的 `RelationExport`
    映射到 self_ref 新 CID，wildcard 组分配全新 origin 并登记 `tref_wildcard_origins`；
  - `bind_loop_output_columns`（`semantic/binding.mbt:286`）为每个 `LoopCol` 显式登记
    `ExportedBinding`：`schema_backed` 要求 initial 与 step 对应分支**及**真实 catalog 证据同时成立，
    `resolved_origins` 仅当 init/step 两分支都证明包含对应旧 wildcard origin 时才映射到新 LoopWildcard origin；
    LoopWildcard 使用独立 origin。
- 非裸 `from` 进入 LOOP（LOOP 前有 `select`/`derive`）时，`apply_loop` 在
  `semantic/resolver_setop.mbt:383-386`、`:439` 补设 pre-loop `relation_exports` 事实，避免 pre-loop
  导出事实丢失；`:493` 调用输入重映射、`:574-666` 收集 `loop_pairs` 并调用输出绑定登记。

### 20.4 identity LOOP 后新 OPEN 表非限定 `amount` 歧义的原因

在 t-only schema 下，`u` 为 OPEN（无目录 schema 约束）。identity LOOP（如 `loop (filter false)`）输出
只证明列名与部分来源边界，不足以证明输出对 `u` 未来可能包含的任意列具有排他性；因此 LOOP 后再 `join u`
并访问非限定 `amount` 时，`t` 侧经 LOOP 边界后不再能作为“已闭 schema 的排除证据”，与 `u.amount` 形成
潜在同名冲突，必须给出 `ambiguous_column`（与无 LOOP 的 `t JOIN OPEN u` 行为一致）。完整 t、u schema
下同样为 `ambiguous_column`（物理两表都含 `amount`）。若仅访问 `u.amount` 则确定成功，返回 `u` 的值且
普通/详细 lineage 的 direct 来源均归属 `u`。

### 20.5 `group` 非聚合恢复与聚合后限定边界

- **非聚合 `group` 子阶段**：`group dept (select !{dept})` 只影响子阶段投影；父级恢复分组键 `dept`
  并保留分组键来源，不复活子阶段已排除的其他行级字段语义（按契约恢复分组键本身合法），随后
  `select {t.*}` 返回 `t` 的列（`R5B-ORIG-04`）。
- **聚合后（`group dept (aggregate {total = sum amount})`）**：
  - 直接分组键 `dept` 保留 `t` 的限定来源，因此 `select {t.*}` 只返回 `dept`（值为 7、8，不混入聚合
    表达式 `total` 或其他被聚合消去的行级字段）；`select {t.dept}` 成功且来源为 `t.dept`。
  - `t.amount`、`t.id` 等被聚合消去的行级字段，以及聚合输出别名 `total`，通过 `t.` 访问均为
    `undefined_ident`；聚合结果通过非限定名 `total` 访问成功。
  - 计算分组键（如 `group dept + 1` 产生的非直接原列键）不自动获得 `t.amount` 或原列名的限定权限。
- 无 schema 的聚合后 `select {t.*}` / `select {t.dept}` 当前给 `undefined_ident`（见 §20.9 兼容边界）。

### 20.6 集合操作（`append`/`remove`/`intersect`）后的限定与位置映射

- SETOP 输出进入新关系边界，输出列 `alias` 置为 `None`：旧限定名 `t.id`/`t.amount` 在 SETOP 后均为
  `undefined_ident`；普通非限定输出列名可正常访问。
- 位置映射保持各输入分支的位置对应关系与 multiplicity：`append` 为 `UNION ALL` 语义（含重复行保留），
  行值与顺序以独立参考 SQL 和 multiset 双重核对。`setop_schema_backed` 的证据不被盲删。

### 20.7 函数与逻辑 re-alias（`from x = rel`）来源保持

- 关系函数体内 `from x = rel` 会把传入关系重绑定到新逻辑别名 `x`，保持底层物理来源不变：
  `select {x.id, x.amount}`、`derive` 后 `select {x.*}`、以及多表达式后 `select {x.id, x.amount, x.extra}`
  在覆盖范围内均保持正确来源与列值。
- LET 重绑定（如 `from x = u` 或 LOOP 后重新 `from x = ...`）产生新的限定入口，旧实例别名按当前
  scope 规则退出；多个 OPEN wildcard 同时重绑定到 `x.*` 时保持明确诊断（`invalid_transform`），
  不静默挑选其中一个来源。

### 20.8 无关 schema 不干扰（S0 系列）

在基准查询 S0（`from t select {id, amount}` 等）中向 schema 添加无关表 `v`、追加无关字段、改变数组列
顺序，或引入 `sales.t` / `archive.t` 命名空间表而不在查询中引用它们，查询的编译结果、SQLite 值、列名
顺序与 lineage 来源保持不变（`MT-01`～`MT-14` 与 `S01`～`S12` 覆盖）。若显式 `ATTACH` 并引用
`sales.t` 与 `archive.t`，则 lineage `table_path` 分别精确归属 `sales.t` 与 `archive.t`，不被同名
裸表名 `t` 混淆（`MT-14` 用全等值数据排除“靠值猜来源”）。

### 20.9 有/无 schema 兼容边界

- t-only schema 下 JOIN OPEN `u` 的非限定 `amount`（无论是否经过 LOOP）都是 `ambiguous_column`；
  显式 `u.amount` 合法。
- OPEN 关系含计算列 `y` 时，非限定 `y` 仍可能因 OPEN 潜在同名列而报 `ambiguous_column`（保守语义）；
  给 `u` 提供闭 schema 后 `y, u.amount` 等合法访问成功（`L11` 同时断言这两种情况）。
- 无 schema 聚合后的 `select {t.*}` / `select {t.dept}` 当前保持 `undefined_ident`（分组键 schema
  未闭合时的兼容约束），不强行把它改成跨后端承诺。
- **混合 OPEN/CLOSED 集合操作的后端边界（`S09`）**：如 `from u append (from t)`（一侧无 schema）
  在语义层 `resolve --json` 合法成功，但 SQL 后端显式返回 `unsupported_feature` 诊断（fail-closed），
  不属于静默算错或身份误判。验收器对 `mixed_open_setop` 单独判定“语义成功 + SQL 明确拒绝（或可执行值正确）”，
  不要求 SQL 后端支持所有 OPEN 集合形态。

### 20.10 原 14 个 5B 表征案例的正式裁决表

原 14 个案例（`R5B-ORIG-01`～`R5B-ORIG-14`）已全部升级为正式契约（不再使用 `expected=None` 或拿 observed
当 expected），在 5B 专项与默认完整验收中作为必过的 `original_14` section 统计：

| 正式 ID | 原表征 ID / 查询名 | 5A-R3 历史状态 | 正式契约裁决 | 候选正式结果 |
|---|---|---|---|---|
| R5B-ORIG-01 | CHAR-01 `RI-04-function-baseline` | covered | `wrap` 重绑定后 `select {x.id, x.amount}` 返回 `id, amount` = `[[1,9],[2,2]]` | pass |
| R5B-ORIG-02 | CHAR-02 `RI-04-function-star` | improved | `derive` 后 `wrap` 内 `x.*` 返回 `id,amount,dept,extra` 含 `18,14` / `4,7` | pass |
| R5B-ORIG-03 | CHAR-03 `RI-04-function-qualified` | improved | 显式 `x.id, x.amount, x.extra` 返回 `[[1,18,14],[2,4,7]]` | pass |
| R5B-ORIG-04 | CHAR-04 `RI-05-group-select` | improved | 非聚合 `group dept (select !{dept})` 后 `select {t.*}` 返回原三列三行 | pass |
| R5B-ORIG-05 | CHAR-05 `RI-05-group-aggregate` | covered | 聚合输出 `dept, total` = `[[7,9],[8,2]]` | pass |
| R5B-ORIG-06 | CHAR-06 `RI-05-group-old-source` | unverified | 聚合后 `select {t.*}` 仅返回 `dept` = `[[7],[8]]` | pass |
| R5B-ORIG-07 | CHAR-07 `RI-06-loop` | still_wrong | t-only schema 下 LOOP 后 JOIN OPEN `u` 非限定 `amount` 报 `ambiguous_column`（4 入口同码） | pass（生产已修复） |
| R5B-ORIG-08 | CHAR-08 `RI-06-loop-qualified` | unverified | LOOP 后 `select {t.*}` 报 `undefined_ident` | pass |
| R5B-ORIG-09 | CHAR-09 `RI-07-setop-qualified` | unverified | SETOP 后 `select {t.id, t.amount}` 报 `undefined_ident` | pass |
| R5B-ORIG-10 | CHAR-10 `RI-07-setop-output` | covered | SETOP `append` 保留位置映射与 multiplicity（4 行） | pass |
| R5B-ORIG-11 | CHAR-11 `...full-schema-amount-control` | covered | 完整 t、u schema 下 LOOP 后非限定 `amount` 报 `ambiguous_column` | pass |
| R5B-ORIG-12 | CHAR-12 `...no-loop-amount-control` | covered | 无 LOOP 对照：t JOIN OPEN `u` 非限定 `amount` 报 `ambiguous_column` | pass |
| R5B-ORIG-13 | CHAR-13 `...qualified-t-amount` | unverified | LOOP 后 `t.amount` 报 `undefined_ident` | pass |
| R5B-ORIG-14 | CHAR-14 `...qualified-u-amount` | unverified | LOOP 后 `u.amount` 成功返回 `[90],[20]`，lineage 来源属 `u` | pass |

注：默认完整验收中旧 `round5a_r2_permanent_regressions.characterization_5b` 仍保留为**历史表征子对象**
（附 `scope_note_5b` 与 `formal_5b_report_ref` 字段，不计入 5A-R2 主 942 项统计）；当前正式裁决以报告顶层
`round5b.original_14_table`（或 `--round5b-only` 报告的 `original_14_table`）为准，不再把已修复的
`RI-06` 当作当前 `still_wrong`。

### 20.11 当前未覆盖或刻意保留的复杂组合

- 深层嵌套高阶关系函数叠加多层逻辑 re-alias、多 OPEN wildcard 与递归 `loop` 的三方以上交叉组合未穷举。
- 非终止 `loop` step（如 `from u loop (select {k, amount})`）在 SQLite 中对应无终止条件的递归 CTE；
  验收器对所有递归 SQL 执行强制配置 `sqlite3` `set_progress_handler` 与 subprocess 超时，不把“超时被中断”
  当作语义通过或失败证据。`L16` 非空递归测试使用有显式终止条件的真实递归与独立递归 SQL 交叉验证。
- 部分 OPEN schema 下多步 `exclude`/`derive` 同名覆盖与循环/集合边界交叉仍有保守诊断空间；混合
  OPEN/CLOSED SETOP 的 SQL 后端支持边界（`unsupported_feature`）按显式诊断保留，不在 5B 扩后端。

### 20.12 Round 5B 验收命令与报告入口

- 5B 专项独立入口（99 个互斥主案例：14 原始 + 56 固定永久回归 L01–L18/F01–F12/G01–G14/S01–S12 +
  14 组变形 MT-01～14 + 3 正向控制 + 12 组故障注入 FI-5B-01～12）：
  `python -B scripts/test_sqlite_schema_identity.py --round5b-only --bin _build/cli-batch1b-r5b/moonprql.exe`
  默认写 `_build/batch1b-r5b-only-report.json` 与 `_build/batch1b-r5b-injection-report.json`。
  传入 `--report <path>` 时注入报告写到 `<stem>-injection-report.json`；任何模式拒绝覆盖受保护的
  R2/R3 报告（退出码 2）。
- 完整默认验收：
  `python -B scripts/test_sqlite_schema_identity.py --bin _build/cli-batch1b-r5b/moonprql.exe --report _build/batch1b-r5b-schema-report.json`
  默认链路在保留全部 R1～R5A-R3 维度之外纳入 `round5b_ok` 进入 `overall.all_ok`，并把 R3 side reports
  重定向到 `<stem>-r3-injection-report.json` / `<stem>-r3-historical-cli-report.json`、5B 注入报告写到
  `<stem>-r5b-injection-report.json`，避免覆盖 `_build/batch1b-r5a-r2-*` 与 `_build/batch1b-r5a-r3-*`。
- 候选/验收器哈希防漂移：报告内 `cli_sha256` 与 `verifier_files_sha256` 均为运行时动态计算；零案例、
  缺失必需案例 ID 或额外未知案例 ID 均判失败并返回非零退出码。故障注入与正常验收共用同一个纯内存
  `judge_semantic` 判定器，执行“基线过 → 单一变异拒 → 恢复过 → 原观测未被改”四步。

### 20.13 Round 5B Round 2：派生关系 `catalog_backed` 证据无损传递收口

本节只补充 Round 5B Round 2 的正式增量契约；§19 与 §20.1–20.12 保留其历史快照意义，不改写为
“当时已全部证明”。Round 5B 第一轮在基础 `t → LOOP` 上通过，但在 LET 导出、连续双 LOOP、APPEND 之后
再进 LOOP 再 JOIN OPEN `u` 时丢失证据，导致非限定 `amount` 静默成功。根因是旧
`slot_catalog_schema_backed` 按当前 `ColumnOrigin` 节点类型反推历史证据（`TableColumn` 要求
`tref_id ∈ schema_tref_cols`，`Computed` 恒真，`LoopCol`/`SetOp` 恒假），而 LET 重实例化产生新
`TableRefId`、LOOP 产生 `LoopCol`、APPEND 产生 `SetOp` 列，均不在 `schema_tref_cols` 中。

- **两类事实分离**：私有 `FieldBinding` 同时记录 `schema_backed`（结构化 schema 形态事实）与
  `catalog_backed`（外部 catalog 证据事实），并强制不变量 `catalog_backed => schema_backed`。
  `ExportSingle` 扩展为四元组 `(resolved_groups, schema_backed, catalog_backed, provenance)`，
  均为私有内部结构，不改变公开 API、`.mbti` 或 RQ 公共类型。
- **证据只在源头建立**：`export_for_table`（`semantic/binding.mbt:475`）仅对闭 `ExternRef` 且非空列的表
  建立 `(true, true)`；内联 `Literal` 建立 `(true, false)`；未知/混合来源 `(false, false)`。
  `materialize_table_ref_column`（`semantic/resolver_env.mbt:911`）与 `binding_for_cid` fallback
  对真实 `TableColumn` 仅在 `tref_id ∈ schema_tref_cols` 时给 `(true, true)`。`physical_binding`
  对按需展开的通配列保守给 `(schema_backed, false)`。绝不因无关外部 schema 存在或为 `Computed` 节点
  而虚构 catalog 证据。
- **LET 导出与重实例化无损传递**：`export_from_frame`（`binding.mbt:393`）写入 `binding.catalog_backed`；
  `instantiate_table_ref`（`resolver_env.mbt:625`）从 `ExportSingle` 取出 `catalog_backed` 直接写入
  新 `tref_id` 的列绑定（`catalog_backed || is_schema_closed_source`），不再依赖新 `TableRefId` 落入
  `schema_tref_cols`。双层 LET、`from x = q` 逻辑重绑定同理保留。
- **LOOP 链式传递与逐槽证据**：`apply_loop`（`resolver_setop.mbt`）在 `initial_frame` 生成后按位置提取
  `init_catalog_flags[i] = slot_catalog_backed(fc)`（与 `initial_frame.columns` 和 `source_export` 严格
  1:1 对齐）。`bind_recursive_input_columns`（`binding.mbt:235`）为 self_ref 写
  `sb = schema_backed && catalog_flag`、`cb = catalog_backed && sb`；`bind_loop_output_columns`
  （`binding.mbt:310`）写 `schema_backed = ib.schema_backed && sb.schema_backed && catalog_flag`、
  `catalog_backed = ib.catalog_backed && sb.catalog_backed && catalog_flag`。`slot_catalog_backed`
  （`binding.mbt:220`）只读 `FieldBinding.catalog_backed`，不做任何 `ColumnOrigin` 白名单匹配，
  因此 `LoopCol` 再次进 LOOP 仍能拿到上一轮的真实证据。
- **SETOP 槽位保守合并**：`apply_set_op`（`resolver_setop.mbt:312`）保持原 `schema_backed` OR 语义不变，
  另按 `mapping` 逐输出槽计算 `catalog_backed(l) && catalog_backed(r)`。`t append t` 为 `true`，
  `t append OPEN u` 为 `false`，绝不把 OPEN 分支标记为已 resolved。
- **通配 origin 重映射与旧限定退出**：`resolved_origins` 仅在初始与 step 均解析了对应旧 wildcard
  origin 时映射到新的 loop wildcard origin，绝不包含后接 OPEN `u` 的新 origin；`t` 旧限定符在 LOOP
  后照旧退出（`t.amount`/`t.*`/`t.dept` 报 `undefined_ident`），退出限定符不会清除左列自身的
  `catalog_backed` 证据。`u.amount` 限定访问正常解析且 lineage 来源稳定指向 `u`。
- **判定分支（不变）**：`lookup_unqualified_columns`（`resolver_env.mbt:401`）在 `single_count == 1`
  且 frame 含 `All` 通配时，若 `frame_has_schema_evidence` 为 false 走历史兼容分支返回 `FoundSingle`；
  为 true 则要求该列 `resolved_origins` 覆盖所有可见 wildcard origin，否则报 `ambiguous_column`。
  本轮修复的是进入该分支前 `schema_backed`/`catalog_backed` 在派生链路上的真实性，而非放宽判定本身。
- **Literal 兼容边界与一处显式表征变更**：纯 `Literal` 经 LOOP（含经 LET 再 LOOP）后 JOIN OPEN `u`
  非限定 `amount` 仍返回左列值（`schema_backed`/`catalog_backed` 在 LOOP 输出被保守降为 false，走兼容分支），
  且加无关 `S_V`/`S_T3_V` schema 不改变结果。纯 `Literal` 无 LOOP 直接 JOIN OPEN `u` 本就因 Frame 中
  已有 Single + Wildcard 且 `schema_backed=true`（用户投影绑定）而报 `ambiguous_column`，保持不变。
  **显式表征变化**：Literal 计算列（如 `select {id, amount=amount+1}`）LOOP 后 JOIN OPEN `u`，旧候选因
  `Computed => true` 启发式误给证据而报 `ambiguous_column`，本轮按统一证据规则返回左列正确值（与独立
  SQLite 参考 SQL 一致）；该组合在本轮前未独立裁决，报告中以
  `characterization_status="unadjudicated_literal_computed_loop"` 明确标注（`R5B-R2-18`）。
- **正式裁决的三个反例**：LET→LOOP、LOOP→LOOP、APPEND→LOOP 在 t-only schema（`S_T`、`S_TV`）下
  `join u (this.id == that.k)` 后 `select {amount}` 均与无 LOOP 基线一致报 `ambiguous_column`
  （compile/resolve/lineage/detailed 四入口同码）；右表确证无 `amount`（`u(k)`，DDL/schema 同步）时
  普通/LET/LOOP/APPEND 各自返回左表 `amount`（APPEND 保持 4 行多重集合）；`u.amount` 均返回右表值。
- **验收覆盖与边界**：原 5B 第一轮 99 项稳定 ID 与数量全部保留，新增 `R5B-R2-01..20`（20 项永久回归）、
  `R5B-MT-R2-01..08`（8 组 `MT-04-R2` 变形组，覆盖 A–G 七族输入关系，独立预期而非字符串相等比较）、
  `R5B-FI-R2-01..08`（8 组故障注入，其中 3 组用冻结 R5B 第一轮 CLI 的真实错误成功观测做替换），
  以及 `WB-5B-R2-01..12` 真实白盒测试。`L15`（`R5B-L15`）描述按真实 RQ 与白盒 `Frame.is_closed()`
  证据修正：main 在 `S0` 下为真 OPEN initial / OPEN step；var0 的 `u` 在 `S_U` 下是 CLOSED initial
  （只有后接 `v` 是 OPEN）；`select {this.*}` 在闭 self_ref 上展开成 Single 列，step frame 为 CLOSED。
  补充的 OPEN/CLOSED 组合（`MT-04-R2-07`）如实记录 SQL 后端阶段边界（`unsupported_feature`、
  `invalid_ir`），不伪装成 `ambiguous_column` 或互换错误码。未穷举的深层高阶组合边界同 §20.11。


---

# 二十一、Batch 1B 最终收口：被动 wildcard 身份保留与历史验收可靠性

本节记录 Batch 1B 综合收口轮次的增量契约，不改写前序章节的历史快照语义。

1. **被动 wildcard 展开与显式覆盖的区别**：`select {x.*}` / `select {*}` / `select {this.*}` 等通配符投影是被动展开，展开项继承输入槽位的逻辑名、CID 与物理来源；投影项分类记录为 `WildcardExpansion`。用户显式 `amount = u.amount` 属于主动创建/覆盖，投影项分类为 `ExplicitAssignment`，继续按既有 alias-last 契约把被覆盖的旧同名字槽位匿名化为 `_expr_*` 并保留其源依赖。`demote_conflicting_select_cols` 仅在两个冲突项均为被动 wildcard 展开时跳过匿名化；其他组合保持旧规则（同 `(table_id, table_ref_id)` 的 `same_table_ref_source` 保留双槽，其余匿名化）。普通 `select {id, amount, id}`、`select {*, *}` 的相同 CID 去重不变，`--strict-duplicate-aliases` 仍对同视图重复输出名报 `duplicate_column`。
2. **同一逻辑视图内允许多个独立同名槽位**：relation function 的 `from x = rel` 重绑定不要求新旧槽位共享物理 `TableRefId`。进入同一逻辑视图的不同物理来源仍然可以各自拥有同名 `amount` 槽位（独立 CID、来源、顺序与歧义），不得因为物理 TableRef 不同就把先出现的槽位静默匿名化；`x.amount` 限定访问与普通 `amount` 在对应同一逻辑视图时给出一致的 `ambiguous_column` 裁决。`select {x.*}` 自身允许合法输出（RQ 逻辑列可保留两个 `amount`，SQL 后端以各自物理列名投影），唯一字段仍可正常访问。
3. **LET 与 relation function 的重复名称裁决**：LET 导出与 relation function 导出在“未显式覆盖时保留同名槽位候选数量、最终普通名称歧义”上一致；区别仅在于物理 TableRef 共享与否（LET 可复用同一 TableRef，function 重绑定可产生新 TableRef），二者不再因此产生不同的选择结果。既有 `select {amount}` 的歧义、`select {u.amount}` 的合法限定访问、以及 B03-D 的显式 alias-last 覆盖均保持。
4. **B03-D 显式 alias-last 保护**：`INNER/LEFT` × `VIEW/CTAS` 四个已裁决案例及旧匿名槽位规则不变；`select {t.*, amount = u.amount}` 仍产生一个匿名旧 `t.amount` 槽位与一个显式 `u.amount` 的 `amount` 槽位，`aggregate { total = sum amount }` 仍按显式 `amount` 求和；strict 模式下重复别名仍报 `duplicate_column`。R01 历史兼容边界（`select {id = amount, *}` / `select {amount = id, *}`）保持既有匿名化形状。
5. **历史候选缺失时的验收状态**：5B 故障注入结果区分 `pass` / `fail` / `unavailable` / `harness_error`。真实历史候选（`FI-5B-01/02`、`FI-R2-01..04`）只有在文件存在、SHA256 与声明一致、进程正常启动、未超时、compile rc=0、SQL 非空、SQLite 执行成功、原始观测确实违反当前独立预期、注入后共享判定器拒绝且恢复通过时，才计为 `real_historical_passed`；明确缺失记 `unavailable`，身份不符/启动失败/超时/空 SQL/SQLite 异常记 `harness_error`，二者绝不折算为历史通过。统计字段包含 `real_historical_passed/failed`、`historical_unavailable`、`historical_harness_errors`、`historical_real_executions`、`portable_injections_passed`；历史候选全部缺失时 `historical_real_executions = 0`，135 个既有稳定 case ID 保持不变并提供 `legacy_id_to_current_id` 映射与结果 `status/outcome`。可移植故障注入仍独立检验当前候选判定器。
6. **普通回归与历史对照的复现边界**：当前候选的固定语义回归、变形测试、真实 SQLite/RQ/lineage 验证与可移植受控注入不依赖本地历史 Windows 二进制；历史候选对照（冻结 R5B-R1 / R5A-R2 本地 CLI）是额外证据，仅在对应二进制存在且身份哈希匹配时真实执行。干净克隆缺少 `_build` 下历史候选时可以复现普通回归，但历史对照会明确标记 `unavailable`（无历史候选时套件不虚报 135/135 全通过），不能宣称整个历史审计体系已支持无历史二进制的完全复现。
7. **`--round5b-only` 无 `--report` 时的行为**：不提供 `--report` 时正常执行 5B 专项并打印摘要，不生成主 JSON 报告、也不生成 injection side report，不写入或覆盖任何受保护历史报告；退出码遵循该专项实际验收结果。提供 `--report <path>` 时先校验主报告与其派生 `<stem>-injection-report.json` side report 是否命中冻结保护列表（5A、历史 R5B/R5B-R2、frozen R2），命中则在任何写入前以退出码 2 拒绝并准确标明保护对象（R5B 历史报告不再被称作 5A 报告），否则写入主报告与独立命名空间 side report。`--batch1b-closure-only` 与默认完整 Schema 验收均接入新收口专项（`batch1b_closure_ok` / `batch1b_closure`）。
8. **本轮实际验证范围**：已验证固定语义案例 `C01..C20`（含 SQLite 真实数据、RQ 逻辑列、lineage/detailed 来源、strict 策略）、变形关系 `MT-C01..C10`、目标故障注入 `FI-C01..C08`、NB01 历史依赖状态矩阵与真实 5B 135 项（本地历史候选存在时真实执行，缺失时显式 `unavailable` 且不计通过）、NB02 报告路径保护与零写入行为、MoonBit 三目标测试与 Batch 1A 冻结验收基线。未声称覆盖所有未列出的高阶组合；SQL 后端实现、公共 API 与 `.mbti` 均未改动。


---

# 二十二、Batch 1C：SQLite 标识符大小写冲突与物理列身份安全整改

本章记录 Batch 1C 对 B04 的增量裁决；§1–§21 的历史快照（含 B04 原“pending/已知失败”记录）
保持原样，不回写成“当时已修复”。

### 22.1 分层裁决与根因边界

- **根因**：PRQL 逻辑列身份区分大小写（`x` 与 `X` 是两个不同列），而 SQLite 物理标识符按
  ASCII 大小写不敏感方式比较。原先 SQL 后端把逻辑列名直接作为 SQLite 内部/最终物理名，导致
  物化（VIEW/CTAS）后发生 `X:1`/`x:1` 阴影后缀或按名重绑到另一列。B04-01/02/03 分别对应
  正序、逆序与 `derive` 覆盖场景；B04-04（`x`/`xx`）是无冲突正向对照。
- **分层职责**：
  - 逻辑语义层（RQ / resolver / lineage）不改：CID、逻辑字段名、来源实例、依赖、血缘与投影
    顺序保持大小写敏感；`select {x = id, X = amount}` 在 `resolve` 中仍是两个不同逻辑字段，
    `x -> t.id`、`X -> t.amount`。
  - SQL 编译器内部物理层：当两个不同逻辑字段进入同一 SQLite 物理命名空间冲突时，沿用并依赖
    按 CID 的物理名映射（`SourceColInfo.phys_name`、`CtePosCol`、`StageState::new_from_cte`）与
    已有确定性内部别名分配（`_expr_N` / `_mp_expr_N`），使 CTE、子查询、窗口/聚合辅助列及
    中间物化可按真实字段身份正确引用；后续阶段通过 `pos_cols` 传递各槽位的物理名，不以
    `String -> String` 名称表合并不同 CID。不依赖 SQLite `:1`/`:2` 后缀，也不把用户字段静默
    改名为内部辅助名。
  - 最终公开输出层：SQLite 无法把仅大小写不同的两个逻辑列同时公开为可独立按名访问的列；
    当最终投影（含已知 wildcard 展开列）出现此类冲突时，在 SQL 规划阶段返回稳定诊断
    `target_identifier_collision`，而不是生成会静默错读的 SQL。

### 22.2 SQLite 目标标识符等价规则（仅 `sql.sqlite`）

- 等价规则是 ASCII 字母大小写折叠（仅 `A-Z` 与 `a-z` 等价），与 SQLite 对标识符的实际比较一致；
  不采用广义 Unicode casefold/大小写折叠。非 ASCII 名称（如 `É` 与 `é`）按 SQLite 规则保持不同，
  可同时作为最终输出并通过真实 SQLite 执行。
- 双引号引用不改变 SQLite 对标识符的大小写不敏感比较，因此“只给冲突列加引号”不是修复。
- 该规则只用于 `sql.sqlite` 的最终输出诊断；其他 SQL 目标仍保持原行为，不把 SQLite 规则扩散到
  其他方言。已用旧/新 CLI 对 `sql.generic/sql.postgres/sql.mysql/sql.duckdb/sql.clickhouse/
  sql.bigquery/sql.ansi/sql.snowflake/sql.mssql` 的编译输出逐项对比，非 SQLite 目标零差异。

### 22.3 最终输出诊断契约

- 公共错误码：`SqlErrorCode::TargetIdentifierCollision`（`sql/error.mbt`，`as_str()` 为
  `target_identifier_collision`）。这是公开枚举的最小兼容新增；`sql/pkg.generated.mbti` 由
  MoonBit 工具自动生成，不手改。
- 检查位置：`sql/anchor.mbt` 的 `Planner::plan_query` 在关系规划成功后、仅对 `Sqlite` 调用：
  1. `find_sqlite_final_output_collision` 按最终关系列顺序检查显式 `Single(Some(name))` 输出名，
     以 ASCII 折叠等价比较，报告第一对冲突名与槽位；
  2. 对包含 wildcard 槽位的顶层关系，`collect_final_visible_names_with_wildcards` 只展开当前关系中
     已存在、已知归属同一 `(table_id, table_ref_id)` 实例的 `TableColumn`，再以
     `find_visible_name_collision` 检查已知可见名；不虚构未知列，不把内部匿名 helper 列算作用户
     可见输出。
- 诊断内容：消息包含当前目标（`sql.sqlite`）、冲突的两个逻辑名、SQLite ASCII 大小写不敏感原因，
  并给出建议 hint：显式使用不同输出别名重命名其中一列。span 取最终输出槽位对应 `ColumnMeta`
  的语法 span（无槽位时退化为关系 span）。CLI `compile --error-format json` 输出结构化
  `code/message/span/hint`；非零退出、stdout 不产生可执行 SQL。
- 优先级与兼容：精确同名重复列仍按既有语义规则处理（非 strict 下沿用既有匿名化形状；strict 下
  仍报 `duplicate_column`）；本诊断只处理“逻辑名不同但 SQLite 物理上大小写等价”的最终公开输出。
  不提前在语义 Resolver 拒绝，因此 RQ/lineage 与安全重命名路径不受影响。

### 22.4 必须成功的投影形态与开放 schema 边界

- 冲突字段仅作为内部阶段字段、或最终不再同时公开时均正常编译并真实执行：冲突中间投影后
  `aggregate {s = sum X}` / `sum x`、显式安全重命名 `select {left_value = x, right_value = X}`、
  `derive {AMOUNT = amount * 2}` 后 `aggregate {s = sum AMOUNT}`、`filter`/`select` 仅输出其中一个
  或改名、`select {x}` 单输出、JOIN/LET/关系函数/多级 CTE 的内部同大小写冲突、窗口/排序/分组
  中间阶段等（见验收 C05–C19、C24–C25、MT01–MT12）。正向对照 B04-04 `x/xx` 保持正常编译、执行
  与物化。
- 开放/未知 schema：对请求中已确定的字段（显式列引用、已知 `TableColumn`、字面量表/闭 schema
  已知列）执行上述最终诊断；对真正未知的 wildcard 列不虚构字段列表，也不因存在未知列就无条件
  拒绝所有开放表查询。无 schema 的普通安全查询（如 `select {x = id, xx = amount}`、已知冲突但
  后续改名/聚合、`select {*, zz = id}`）继续保持既有可用性。若未知 wildcard 中可能但无静态证据的
  同折叠名同时暴露，仍属于已记录的静态保证边界（不在本轮假装完全覆盖）；有 schema 时已知列
  碰撞会触发诊断。
- **未提供 schema 且未知 wildcard 列与显式别名碰撞的最小残余边界**：实际表 `t` 含未在 RQ 中
  出现的列 `X` 时，无 schema 编译 `from t\nselect {*, x = id}` 仍生成 `SELECT *, id AS x FROM t`；
  VIEW 物化后列名为 `x:1`，下游 `aggregate {s = sum x}` 可能读到原 `X` 列而非别名 `x`（独立
  复现为返回 300 而非 3）。该组合无法仅靠编译期静态证据判定（不得虚构字段列表或全局拒绝所有
  开放表查询）；提供 schema 或显式列投影时已知碰撞会被本诊断拒绝或安全消解。此残余风险以静态
  保证边界记录，不声称无 schema 未知 wildcard 与显式别名的所有大小写碰撞均已消除。

### 22.5 B04 历史 21 项处理与验收分层

- 历史 14 项 B04 失败（`B04-01/02/03` 的 MID-VIEW/CTAS/VIEW/CTAS 及 `B04-03-SELECT-VIEW/CTAS`）
  的输入均在最终公开输出同时暴露大小写冲突列。按 22.1 的最终层裁决，这 14 项全部由“目标不可
  表示”的显式 `target_identifier_collision` 诊断解决（0 项靠把冲突列静默改成可执行但错绑的 SQL
  来“修复”）；新候选对其实际 `compile` 返回非零、结构化诊断且无 SQL，真实 SQLite 不执行该输出。
- 历史通过的 7 项（`B04-01/02/03-INLINE` 与 `B04-04-MID-VIEW/MID-CTAS/VIEW/CTAS`）保持真实执行
  与历史期望值不变；B04 中需要值正确性的安全形态（六个必须成功示例）均由独立回归在真实 SQLite
  中验证得到 30/10/(1,9).../60/筛选值等。
- 新旧验收分类：`scripts/test_sqlite_identifier_identity.py` 独立重放 21 个 B04 原始输入：
  旧 Batch 1B CLI 真实复现历史 14 失败（`EXPECTED_REPAIR` 前置历史证据）；当前 CLI 的 14 项为
  `DIAGNOSED_TARGET_IDENTIFIER_COLLISION`，7 项为 `CURRENT_CORRECTNESS`；0 `REGRESSION`、
  0 `UNRESOLVED`、0 `HARNESS_ERROR`。Batch 1A 冻结的 14 项 baseline 语义差异全部为这 14 项
  最终公开输出裁决变化；无其他 B04 或非 B04 放宽。
- 对冻结 Batch 1A 基线的影响：`test_sqlite_column_identity.py --mode baseline` 报告 14 项
  `CHANGED_FAILURE`（均为 B04 历史诊断变化）及 1 项 `NEW_FAILURE`：`DIALECT-sql.sqlite-B`
  （输入恰为 `from t\nselect {x = id, X = amount}`，旧行为直接输出 `x,X`，新裁决按最终公开输出
  冲突拒绝）。该变化属于同一最终公开输出契约的显式裁决，不是放宽比较器或漏判；非 B04 项无其他
  漂移。`test_semantic_contract_harness.py` 与 `test_semantic_repair_acceptance.py` 因自身完整
  801 基线种子要求与 14 项新诊断不一致而在 seed 阶段以退出码 2 报告 `SETUP ERROR`（此为用户要求
  保留冻结基准的预期结果，不是生产回归或 harness 异常）；`test_sqlite_helper_isolation.py` 全部
  通过。未修改任何冻结 Batch 1A 验收器、基线或历史报告。

### 22.6 运行入口与验证记录

- 新永久验收：`python -X utf8 -B scripts/test_sqlite_identifier_identity.py --cli
  _build/cli-batch1c/moonprql.exe --out _build/batch1c-acceptance-final.json`（固定 C01–C25、
  变形 MT01–MT12、故障注入 FI01–FI12、B04 历史 21 项与 RQ/lineage 检查；旧 CLI 缺失时显式标注
  `UNAVAILABLE`，历史哈希以快照为准）。
- `moon check --deny-warn`；`moon test --target wasm-gc|js|native --frozen` 均通过（本轮新增/更新
  `sql/sql_test.mbt` 覆盖最终碰撞诊断、非 ASCII、非 SQLite 保留、内部消解与 strict/精确同名兼容）。
- 详细命令行、候选 SHA256、验证器 SHA256、数据库版本与报告路径记录在最终交付报告与
  `_build/batch1c-acceptance-final.json`；不宣称其他未列出的跨方言标识符规范或未知 wildcard
  静态推断已被完整证明。

### 22.7 Batch 1C Round 2：已知开放字段跨关系传播与冻结验收兼容（B01 / NB01）

- **B01 根因**：Round 1 的 `Planner::collect_final_visible_names_with_wildcards` 只把当前最终关系
  wildcard 槽位已有的 `TableColumn(tid, tref_id, name)` 与 `TableWildcard(tid, tref_id)` 做完全
  相等匹配。LET 导出、连续 LET、关系/别名重绑定、关系函数、JOIN/APPEND/LOOP 导出会产生新的
  `TableRef`（新的 `tref_id`）或新的输出 CID，导致已经观测到的已知字段（如 `amount`）在沿逻辑
  关系透传后丢失，最终 `derive {AMOUNT = id}` 只看到 `AMOUNT` 而漏掉 `amount`，生成旧静默错列
  SQL（Round 1 实测 `WITH table_0 AS (SELECT * FROM t WHERE amount > 0) SELECT *, id AS "AMOUNT"
  FROM table_0`，`SUM("AMOUNT") = 30` 而非 10）。
- **传播实现（作用域感知的已知 wildcard 字段追踪）**：`sql/anchor.mbt` 在最终输出检查前做纯
  查询规划期递归追踪（不修改语义层、不依赖表名猜测、不扫描全局同源表、不删除 `tref_id` 隔离：
  - 缓存键区分物理表 `tid` 与具体引用实例 `tref_id`（并区分 wildcard 输出 CID），每次最终检查
    独立创建缓存与 `visiting` 集合；
  - `TableWildcard(tid,tref_id)` 沿该实例对应表声明的关系导出 `Select` 槽位展开：`Pipeline`
    取末端 `Select(cids)` 中与 `Wildcard` 导出槽位对齐的 CID，`Loop` 分别展开 `initial_tref`
    与 step 末端 `Select` 对应槽位（`self_ref` 仅在 `visiting` 环保护下回看直接表列，不无界递归）；
  - `SetOp(Append, left, right)` 合并左右两侧已证明的字段，`LoopCol` 合并 initial/step 的已证明
    字段，`TableColumn` 只在该实例直接的 `(tid,tref_id)` 元数据中出现时贡献；
  - 只有当前最终关系槽位真正承载的已知字段才进入可见性检查；被 `select {id, dept}` 移除、被
    显式重命名替换（且旧名不再公开）、或仅存在于内部中间阶段/匿名 helper 的字段不会错误计入。
    结构上只沿已记录的真实导出边传播，天然有界（每个实例/槽位最多访问一次）。
- **四状态语义裁决**：
  - A 已知字段仍与最终别名同时可见（如 LET+filter 后 `derive {AMOUNT = id}`、`select {*}`、
    连续多层 LET、关系函数、别名、JOIN、合法开放 LOOP、闭合 APPEND）：必须拒绝为
    `target_identifier_collision`；
  - B 已知字段已退出最终输出（`select {id, dept}` 后 `derive {AMOUNT = id}`、`select {old_amount
    = amount, ...}` 安全重命名、冲突仅内部存在后聚合/投影消解）：必须允许并真实执行；
  - C 显式安全重命名（原 `amount` 投影为 `old_amount` 且原 `amount` 不再保留、`safe = id`）：
    不得假冲突；
  - D 真正无 schema 未知字段（`from t\nderive {AMOUNT = id}` 而 `amount` 从未在 RQ 静态出现）：
    不虚构字段、强迫保留既有可用性，属 Batch 1D 边界；有 schema 或已知字段时执行上述裁决。
- **Round 2 永久回归**：`scripts/test_batch1c_round2_regressions.py` 由
  `scripts/test_sqlite_identifier_identity.py` 默认导入；固定 R2-C01–R2-C17（16 个规定形态 +
  别名/JOIN/LOOP/APPEND 可达路径）、变形 MT-R2-01–MT-R2-09（含直接 vs LET、单层 vs 多层、
  `select {*}` vs 自然透传、别名替换、过滤等价来源、安全别名、增加无关实例、删除字段行为转换、
  关系函数等价）、故障注入 FI-R2-01–FI-R2-06（含真实 Round 1 CLI 四形态负向对照）。正向案例
  真实执行 SQLite 并核验 VIEW/CTAS 物理列与下游消费者；负向案例校验真实错误码、两个冲突名、
  `sql.sqlite` 目标、退出码非零及无可执行 SQL 输出。
- **NB01 冻结验收兼容层**：新增 `scripts/test_batch1c_baseline_compat.py`，不修改冻结 Batch 1A
  验证器/基线/历史 harness（67 FI / 51 repair）/历史 CLI/历史报告，逐项证明：
  1. 冻结 Batch 1B CLI（SHA256 `e401e6...`）重跑原始历史验收全部通过：801 baseline matched
     570/218/13、67/67 FI、51/51 repair；
  2. 当前 Round 2 候选用冻结验证器真实产生 801 观测：恰好 14 个 B04 ID 为
     `CHANGED_FAILURE`、`DIALECT-sql.sqlite-B` 为 `NEW_FAILURE`，其余 786 项零非预期漂移；
     逐 ID 以原始 PRQL 重新编译核验非零退出、零可执行 SQL、结构化 `target_identifier_collision`、
     目标 `sql.sqlite`、冲突名对、span 与 hint；拒绝未授权第 16 项漂移及 B04 前缀批量匹配；
  3. 内存适配器仅对这 15 项精确 ID 生效。当前候选执行 67 FI/51 RI 组：66 FI + 45 RI 直接通过；
     FI-15、RI-14/26/37/41/42/46 中依赖旧契约（sqlite-B 应 MATCH、B04 旧状态或旧 570/218
     计数）的断言被明确标注 `SUPERSEDED_WITH_REPLACEMENT`，合计 7 组提供独立替代验证
     （`NB01-REPL-FI15`、`NB01-REPL-RI14/26/37/41/42/46`）全部通过；0 非预期失败、0 未覆盖义务；
  4. 兼容层自身 8 项负向自测（第 16 项未授权漂移、错误诊断码、缺失授权 ID、修改原始输入、
     历史候选缺失/SHA 不符、正常控制项退化、新候选退回旧静默错误、残缺诊断/SQL 残留）全部通过。
  结果报告写入 `_build/batch1c-r2-baseline-compat.json`，不覆盖任何历史报告。
---

## 23. Batch 1D：开放 Schema 安全边界、字段覆盖可表示性与 R01 语义裁决

本批处理开放关系（无 `--schema-json`）下“已知字段被同名字段覆盖但仍保留 wildcard”的安全边界，并正式裁决 R01 开放/封闭 wildcard 的 alias-first / alias-last 契约。它不重开整体语义整改，也不宣称所有未知字段问题已解决。

### 23.1 根因与四类边界

- **根因（Stage 1 冻结 Batch 1C 最终 CLI 真实复现）**：无 schema 开放关系下，`derive {amount = amount * 2}`、`select {*, amount = id}`、JOIN 覆盖等最终仍生成 `SELECT *, <expr> AS <same_name>`；SQLite 物化（VIEW/CTAS）后旧列先取得 `<name>`，新计算列被重命名为 `<name>:1`，下游按 `<name>` 读取静默取旧值（D01 `SUM(amount)=30` 应为 60；B03C `SUM(amount)=30` 应为 10；B03D `SUM(amount)=30` 应为 300/240；D02 19/5/27/13；D05 hidden `X` + `select {*, x=id}` `SUM(x)=410` 应为 10）。内部已消解形态（`derive` 后 `aggregate`/显式投影，D07/D08）正确，不属于根因。
- **分层状态**：
  - `CLOSED`：关系字段集完整（显式 `select {id, amount, dept}` 或完整 `--schema-json`）。wildcard 必须展开为显式列投影，覆盖/重命名按已知逻辑身份安全生成 SQL；`WITH_SCHEMA` 下 Batch 1B 204 项 B03 clearing 全部 `FIXED_WITH_SCHEMA`。
  - `PARTIALLY OPEN`：JOIN/多表中仅部分实例有 schema；有 schema 的实例可展开，缺 schema 的实例仍为开放 wildcard，潜在未知同名字段归入真实未知边界。
  - `OPEN`：无 schema 的开放 `from t`。只有查询本身已引用/证明的字段（如 `amount` 出现在覆盖表达式中，或通过 Batch 1C R2 的已知字段传播可证明）进入静态已知集合；未知列不虚构。
- **已知覆盖与未知字段区分**：已知字段被覆盖且必须保留开放 `*` 时，SQLite 无完整字段集就无法同时保留任意未知列并让新值占用同名输出；编译器不得生成已知错误 SQL，改为明确结构化诊断 `schema_required_for_overwrite`。未知开放字段（从未在查询中出现，例如 `select {*, x = id}` 的 `x`/`X`，或 `select {*, amount = id}` 中旧 `amount` 从未被引用）无法静态证明存在性，按 §5.4 默认保留开放兼容并记录为 `OPEN_UNKNOWN_DOCUMENTED` 限制，不伪造字段、不无条件拒绝所有 wildcard+alias 查询。

### 23.2 诊断契约 `schema_required_for_overwrite`

- 新增 `SqlErrorCode::SchemaRequiredForOverwrite`（`sql/error.mbt`，`as_str() = "schema_required_for_overwrite"`；`sql/pkg.generated.mbti` 由真实 `moon info --frozen` 生成）。
- 触发条件：`render_stage_select` 中此前 wildcard 槽位已输出某个已知字段名，随后出现非 helper 计算列或非同一直接字段的改名具体源列，其目标输出名与该已知字段名相同；最终无法安全表达。
- 输出与退出码：`compile --error-format json` 退出码 `1`，stdout 无任何可执行 SQL；stderr 为单条 NDJSON 诊断：
  - `code`: `schema_required_for_overwrite`
  - `message`: `cannot safely overwrite field '<name>' after an open wildcard on target <target>: the old field remains inside `*` and would shadow the new value because the relation's complete field set is unknown`
  - `hint`: `supply the relation schema with `--schema-json`, or close the projection with an explicit column list (or rename the overwritten field)`
  - `span`: 指向被覆盖/改名输出列在原始 PRQL 中的有效起止偏移。
- 解决方式：提供完整 `--schema-json` 让 wildcard 安全展开（如 `SELECT id, amount * 2 AS amount, dept FROM t`），或改为显式列投影/显式安全重命名。不会因出现 `derive` 一词直接拒绝：内部可消解（后接 aggregate、显式 `select {id, amount}`、显式列出全部输出）仍编译并正确执行。
- 诊断仅阻止“最终输出仍保留真实冲突风险”的形态；无冲突普通开放查询（`select {id, amount}`、`derive {doubled = amount * 2}`、`filter amount > 0` 等）继续无 schema 编译。

### 23.3 R01 正式裁决 A–G 与证据

本环境没有可用的 `prqlc 0.13.14`；`R01-UPSTREAM-PRQLC` 保持 `NOT_RUN`，不虚构上游输出、不安装依赖。以下区分历史公开契约/引擎实测证据与项目裁决：

- **A** 保留历史 alias-last 覆盖行为（`select {*, amount = id}`）：提供 schema 时按既有投影顺序展开为 `id, amount AS _expr_0, dept, id AS amount`（旧字段匿名保留、新字段占用 `amount`，下游 `SUM(amount)=10`）；无 schema 裸 alias-last 仍是 `OPEN_UNKNOWN_DOCUMENTED`（物化旧 `amount` 在前，下游读 30 而非 10）。
- **B** 已知封闭 wildcard 的 alias-first 保持历史契约：schema/closed 下 `select {amount = id, *}` 输出 `_expr_0, id, amount, dept`，旧 `amount` 可见（下游 30），新 alias 匿名；不推翻 Batch 1B `approved_b03d_alias_last` 与历史 alias-first 契约。
- **C** 开放 wildcard 无静态同名字段证据时不凭空声明：open alias-first 新 alias 先占 `amount`（下游 10），旧 `amount` 作为历史阴影 `amount:1` 记录为 `OPEN_UNKNOWN_DOCUMENTED`；裸 open alias-last 仍属未知边界。
- **D** 显式提供 schema 后行为与对应封闭关系一致：alias-first 30、alias-last 10，且不产生 `:1` 阴影。
- **E** 同一实际已知字段信息不因等价 LET、关系函数、qualified wildcard 或不同 SQL 阶段边界发生无依据反转：`R01-*-LET`、`*-FUNC`、`*-QUALIFIED-*`、`R01-AF-DOWN` 按同一契约记录；已知字段经 Batch 1C R2 传播（跨 LET/filter）继续进入本批覆盖诊断（如前置 `filter amount > 0` 后 `select {*, amount = id}` 在无 schema 下报 `schema_required_for_overwrite`，schema 下得到 `id,_expr_0,dept,amount` 正确 10）。
- **F** 开放与封闭之间有意保留的历史 alias-first 差异（open 10/旧值阴影 vs closed 30/旧字段可见）已文档化；推荐使用显式 schema 或显式列投影以消除差异。
- **G** 不为了使 OPEN 与 CLOSED 输出相同而推翻 Batch 1B 验收的 B03-D alias-last 布局、strict duplicate aliases、精确同名重复列规则或既有 alias-first 契约。
- 证据记录于 `scripts/test_sqlite_open_identity.py` 的 R01 段（19 个观察）：包含 R01 open/closed alias-first/last 物化列/值、aggregate 路径、LET/函数等价、qualified wildcard、前置引用、hidden-X 边界；上游对照明确 `NOT_RUN`。

### 23.4 永久验收基础设施与结果

- 新增独立验收 `scripts/test_sqlite_open_identity.py`（真实 CLI + 真实内存 SQLite 物化/执行，不使用被测输出作正确性 oracle；分类词汇固定为 `EXECUTION_CORRECT/TARGET_DIAGNOSTIC_CORRECT/SCHEMA_REQUIRED_CORRECT/OPEN_UNKNOWN_DOCUMENTED/REGRESSION/HARNESS_ERROR/UNRESOLVED`）：
  - 固定 C01–C28：28/28 通过；覆盖算术/连续覆盖、wildcard alias-last/first、JOIN、LEFT JOIN NULL、大小写冲突、hidden-X、内部 aggregate 消解、显式 select、filter/sort/take、LET/多层 LET/关系函数、schema-aware 修复、部分开放、已退出字段、安全重命名、多实例隔离、helper 同名字段、窗口传播、同 CID 去重、strict duplicate aliases、普通开放安全查询、空表、NULL 与重复值、VIEW/CTAS 下游聚合。
  - 12 组变形 MT-01–MT-12 全部通过（等价 LET、关系别名、列顺序、增加无关字段、schema 与等价封闭关系、alias-first/last 对照、显式重命名、删除 wildcard、连续覆盖等价、不同实例来源、INLINE 与合法物化、多阶段 CTE 传播）。
  - 故障注入 FI01–FI14 全部通过：每组具备真实正向控制、故障检测与历史 Batch 1C 最终 CLI（SHA256 `5077b807c9907b47e91c7a8490627f1baee6932347522424a37c7b6d3b53bf61`）负向对照（旧 `SELECT *, expr AS same` 30/旧绑定/跨 LET 30 等），并验证历史候选缺失或缺哈希被拒绝、精确 ID 豁免不放行近似未授权 ID、只检查值不忽略物化阴影列身份、任意失败不冒充诊断修复。
  - 204 项 Batch 1A B03 逐 ID 账本（原始输入、原失败签名/义务、WITH_SCHEMA/WITHOUT_SCHEMA 预期与实测、物化业务绑定、分类）：WITH_SCHEMA 204/204 真实正确 SQL 执行；WITHOUT_SCHEMA 0 项直接正确执行，123 项合法 `schema_required_for_overwrite` 诊断（`SCHEMA_REQUIRED_CORRECT`），81 项未知开放字段限制（`OPEN_UNKNOWN_DOCUMENTED`，单列不计入修复），0 未解决/回归。
  - 13 个 SQL 方言 × A/B 抽查 26/26：A（无 schema 开放覆盖）全部得到目标相关的 `schema_required_for_overwrite`，带 schema 全部编译安全投影；B 在 `sql.sqlite` 为 `target_identifier_collision`，其余 12 方言正常编译。
- 结果报告 `_build/batch1d-open-identity-report.json`（由脚本生成，不覆盖任何历史报告）。

### 23.5 前序兼容与已知限制

- 新增 `scripts/test_batch1d_baseline_compat.py`（不改冻结验证器/基线/历史 CLI/历史报告）：对冻结 Batch 1A `--mode baseline` 的 801 项验证精确 155 项授权漂移 = 123 项 B03 新诊断（`CHANGED_FAILURE`，含 96 matrix + 20 MID + 6 B03 专项 + 1 LINEAGE-AGREE）+ 14 项 B04 既有 `target_identifier_collision` + 4 项原“空结果巧合 MATCH”的 D1 T05/T08-C02 新诊断（`NEW_FAILURE`）+ 13 个非 SQLite 方言 A 新诊断 + `DIALECT-sql.sqlite-B`；其余 552 `EXPECTED_MATCH`、81 `KNOWN_FAILURE`（B03 未知边界）、13 `UNRESOLVED` 不变；不存在未授权漂移。
- 冻结 Batch 1B 完整验收除 3 项旧“开放 `derive {amount=amount*2}` 须编译成功”期望（`DIAG-EMPTY-CATALOG-VALID`、`DIAG-EMPTY-CATALOG-EQUIVALENT`、`J-R06-EMPTY-CATALOG`）外全部通过：matrix 640、mid 64、b03_clearing 204 `FIXED_WITH_SCHEMA`、round3 1023、round4 551、round5a 519、round5a-r2 942、round5a-r3 93、round5b 99+36、batch1b closure 全部；3 项由独立兼容检查替代验证（空 catalog 与无 schema 等价产生同一 `schema_required_for_overwrite`，完整 schema 编译显式安全投影）。
- Batch 1C 验收全部保持通过：identifier 25/25、变形 12/12、故障注入 12/12、B04 历史 14 `EXPECTED_REPAIR` + 7 `CURRENT_CORRECTNESS`、Round 2 17/17+9/9+6/6；helper isolation 全部通过。旧 `test_batch1c_baseline_compat.py` 因精确假定 15 项旧漂移，在 Batch 1D 下报 155 项差异而失败，其 15 项历史转换（14 B04 + `DIALECT-sql.sqlite-B`）已在 Batch 1D 兼容层中作为授权漂移子集重新验证并标注 `SUPERSEDED_BY_BATCH1D_COMPAT`；不修改其冻结文件/报告。
- **真实未知字段限制（诚实计分 7/10，≥7 高影响阻塞记录）**：在无 `--schema-json` 且旧字段从未在 RQ 中被引用时，开放/部分开放关系上的同名覆盖仍可能静默算错（如 `from t\nselect {*, amount = id}`、`from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}`、`from t\nderive {amount = 100}`、不引用旧 amount 的窗口覆盖、以及 hidden `X` 表上的 `select {*, x = id}`）。这是编译器静态信息不足的明确边界：204 个历史 B03 项中 81 项在无 schema 下仍落入此限制；提供完整 `--schema-json` 时 204/204 正确执行，或使用显式列投影/安全重命名可消除风险。该残留使本轮范围评分按用户规则记为 7 分（不是全量语义整改完成），不得宣称未知开放字段已完全解决；除此之外没有发现新的 ≥7 问题。

## 24. Batch 1D Round 2：严格开放输出策略与验收完整性

### 24.1 可选严格开放输出策略（`OpenOutputPolicy`）

- 公开类型：`pub(all) struct OpenOutputPolicy { strict_open_outputs : Bool }`（`sql/dialect.mbt`），`OpenOutputPolicy::default()` 返回 `{ strict_open_outputs: false }`；根包 `pub type OpenOutputPolicy = @sql.OpenOutputPolicy`。与 `SqlPolicy` 分离，**不修改** `SqlPolicy` 字段，既有 `SqlPolicy` 字面量与构造保持源码兼容。
- 编译入口均通过带默认值的可选参数 `open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default()` 透传：`sql.compile_query_with_policy`、`sql.inspect_query_plan_with_policy`、根包 `compile_with_policy`/`compile_with_schema_and_policy`/`inspect_sql_plan_with_policy`/`inspect_sql_plan_with_schema_and_policy`、CLI `CompilerSettings.open_output_policy` 与 `SqlPolicy` 并列。CLI 仅 `compile`/`plan` 接受 `--strict-open-outputs`，其余子命令以 `EXIT_USAGE`（rc=2）拒绝且不读取输入。默认值 `false`，不强制用户启用。
- 严格模式契约：最终公开输出同时包含（a）开放 wildcard（无法由 schema 展开）与（b）额外引入的独立命名业务输出列时，无法证明业务列名不与 wildcard 中隐藏字段冲突，返回 `unproven_open_output` 并拒绝；两个独立开放关系产生的 wildcard 同时公开时同样因无法证明不相交而拒绝。检查覆盖 alias-last/alias-first、JOIN、LEFT JOIN、多层 LET、关系函数、窗口、部分开放关系与等价 wildcard 传播；同一最终 `Select` CID（或同槽位）的合法重复 `*`/`t.*` 去重，不误计为两个独立源。
- 必须拒绝（无 schema，示例）：`derive {amount = 100}`、`select {*, amount = id}`、`select {amount = id, *}`、`select {*, x = id}`、`join` 后 `select {t.*, amount = u.amount}`、LEFT JOIN 同形、`select {t.*, u.*}`、多层 LET/函数/窗口/等价传播、部分开放关系中仍开放的表；带完整 schema 时上述安全可表达形态（含 JOIN 双 wildcard、alias-first）正确编译执行。
- 必须允许（严格模式）：普通开放透传 `from t`、`filter`、`sort`/`take`、`select {*}`、显式闭合投影 `select {id, amount}`、内部冲突已消解（`derive {amount=100}` 后 `aggregate`，或 `derive {x=id}` 后 `select {result=x}`）、完整 schema 安全查询、同一 CID 重复 wildcard。普通编译错误/不存在表等仍按原语义错误报告，不伪造成 `unproven_open_output`。
- 诊断优先级：既有确定性诊断优先——`target_identifier_collision`、`schema_required_for_overwrite`、`duplicate_column`、`ambiguous_column`（实际实现中 `schema_required_for_overwrite` 在 `render_stage_select` 阶段先于最终严格检查产生；SQLite 大小写冲突在 `plan_query` 中先于严格检查）。严格新增稳定码 `unproven_open_output`（`SqlErrorCode::UnprovenOpenOutput`）。诊断消息只说明“无法证明唯一性”与风险来源，不表述为已确定发生的字段覆盖：单命名列为 `cannot prove output name uniqueness on target <target> in strict open-output mode: open wildcard output '<label>' may contain a hidden field that collides with explicit output column '<name>' because the relation's complete field set is unknown`；双 wildcard 为 `... open wildcard outputs '<a>' and '<b>' may expose hidden columns with the same name because their complete field sets are unknown`；hint 同时给出 `--schema-json`、显式列投影、关闭 `--strict-open-outputs` 三种解决方式；span 指向对应输出槽位/wildcard 列。
- 默认模式保持 Round 1 兼容：155 项授权漂移不变（123 B03 `schema_required_for_overwrite` + 14 B04 `target_identifier_collision` + 13 非 SQLite 方言 A + `DIALECT-sql.sqlite-B` + 4 个 B03C 新诊断），默认模式仍有 81 项 `OPEN_UNKNOWN_DOCUMENTED` 开放未知字段风险，不得宣称已消除。启用严格模式后，这 81 项均以 `unproven_open_output` 拒绝，未执行 SQL。严格模式无法推断未知字段集合。

### 24.2 B01 历史限制正向证据模型（默认模式）

- `scripts/test_sqlite_open_identity.py` 的 `OPEN_UNKNOWN_DOCUMENTED` 不再由 `SELECT .* * AS` 宽松正则或仅凭历史 case_id + 执行错误判定；改为 fail-closed 正向证据 `_positive_open_evidence`，必须同时满足：case_id 在固定 81 个历史 ID 集合、原始输入/数据集/方法/fixture 身份一致、当前 CLI 真实编译成功且有有效 SQL、SQL 词法结构确认最终公开输出含真实顶层 wildcard（复用 Batch 1A 投影分析，区分 `*`/`t.*`/`"t".*` 与乘法、`COUNT(*)`、字符串/注释/标识符星号及内部 CTE）、存在别名冲突业务列 `amount`、表达式 token 形状符合历史签名、实际 SQLite 物化/VIEW/CTAS 与下游观察有效、旧值仍占 wildcard 列且新值落 shadow（`amount:1`）列、结果行/列/ID 与数据集一致、错误精确归因于该遮蔽、无额外漂移或错误；编译/物化/启动异常归 `HARNESS_ERROR`，观测缺失归 `UNRESOLVED`，任何不满足正向证据的回归/错误归 `REGRESSION`；若历史错误已正确修复则识别为 `EXECUTION_CORRECT`。新增 `UNPROVEN_OPEN_OUTPUT_CORRECT` 分类用于严格模式下经诊断校验的 `unproven_open_output`。三个 Astra 注入案例（乘法误认 wildcard、不存在表、计算表达式变化）已作为 R2 永久回归。

### 24.3 NB01 兼容层完整性

- `scripts/test_batch1d_baseline_compat.py` 重写为从明细重算的完整性验证：逐报告校验候选 CLI SHA 与磁盘真实 SHA 全局对齐；B03 报告 schema_version/格式/固定 204 ID 完整且无重复无缺失、results 与分类一一对应、汇总从明细重算、四模式计数契约（123/81、123/81、204、204）、诊断 code+target+field 精确校验、无错误 SQL、WITH/WITHOUT 不交换；B1A 801 结果与冻结 inventory 一一对应、155 漂移逐项真实诊断校验；B1B schema/mid/clearing/rounds/closure 与嵌套报告完整性；B1C identifier/round2 完整性；旧 Batch 1C 兼容报告仅可识别为过期候选并隔离（不得作为最终证据）；冻结基线与历史输入身份校验；必要的真实 CLI 重放（T05/T08/空 catalog）。
- 兼容层内置三个单故障变异自检，必须均被检出：`metadata.cli_sha256` 置 64 个 0、删除实际 results 中 `B03C-CTAS`、保留诊断码但把字段改为 `wrong_field`。

## 25. Release Gate 1：Oracle 契约同步与三数据库回归（未发布源码）

> 版本边界声明：本节仅描述**未发布** `v0.3.1` 源码树（基准提交 `b39d0e67ad23cc568d30127857870d1cbb6665f5`）的 Oracle 验收契约迁移，**不构成正式发布或大赛验收通过声明**。历史已发布版本 `v0.3.0` 的主案例口径仍为 **696**（`docs/release-0.3.0.md`、`docs/contest-acceptance.md` 中的历史 696 保持原样不改）；当前未发布源码在契约迁移后为 **698** 个 Oracle 主案例。本轮生产编译器代码（`.mbt`、`.mbti`、MoonBit 测试）相对 HEAD 零改动。

### 25.1 原始 14 个失败稳定 ID 与新旧义务映射

Release Gate 1 前，冻结编译器在原套件上精确产生 **14 个独立失败案例**（`oracle_diff` 的 `failures` 数组长度为 17，因为其中包含 3 条汇总门禁级失败信息；本地运行记录为 `_build/rg1-before-classification.json`，随仓库提供的用例清单见[迁移清单](../testdata/rg1-contract-migration.json)）。迁移后 **14 个稳定 ID 全部保留，零删除**：

| 类别 | 稳定 ID（14 个全部保留） | 原始义务 | 当前义务与 case kind |
|---|---|---|---|
| 辅助列物理槽位迁移（10） | `guard_074_moonprql_b2_sqlite_window_shadow_unreferenced_col`、`guard_075_moonprql_b2_sqlite_scalar_shadow_unreferenced_col`、`guard_076_moonprql_case_c3_sqlite_open_post_window_filter`、`guard_077_moonprql_b2_sqlite_sales_amount_shadow_window`、`guard_087_moonprql_b2r1_sqlite_base_expr_cols_window_filter`、`guard_088_moonprql_b2r1_sqlite_base_expr_cols_ptake`、`guard_089_moonprql_case_c_sqlite_open_group_take1`、`guard_090_moonprql_case_c_sqlite_open_group_take1_derive_filter`、`guard_091_moonprql_case_c_sqlite_open_win_filter_excl`、`guard_092_moonprql_case_c_sqlite_open_win_filter_rederive` | `moonprql_sqlite_assert`：对 MoonPRQL 生成 SQL 在 SQLite 的真实输出按旧物理列序比对冻结列名/行值 | 仍为 `moonprql_sqlite_assert`：原 PRQL、`setup_sql`、默认严格 `numeric_mode`、列数、列名多重集合完全不变；仅按已验证双射 `new_expected[old_to_new[j]] = old_expected[j]` 同步重排 `expected_columns` 与 `expected_rows`，正式执行严格按新物理列序与列名比对（`check_column_names` 保持开启） |
| 开放覆盖安全诊断（2） | `guard_078_moonprql_case_c_sqlite_g6_open_group_overwrite`、`guard_079_moonprql_case_c_sqlite_g7_open_group_overwrite_take1` | 原为 `moonprql_sqlite_assert` 无 schema 直接执行 SQL 的断言（Batch 1D 后无 schema 已正确拒绝，旧义务失效） | 转为 `open_overwrite_diagnostic_guardrail`，冲突字段均为 `dept`；保留原无 schema PRQL 并验证 `schema_required_for_overwrite` 诊断，同时新增完整 schema 正向执行、闭合投影正向执行等强制子义务 |
| 开放覆盖安全诊断（1） | `pipe_087_group_open_projection_keeps_inner_alias` | 原在 `03` 中为 `sqlite_dual_execution`（无 schema 双编译器执行比对） | 迁移至 `05` 原位腾出 `03` 主案例槽位给补偿 dual；`kind = open_overwrite_diagnostic_guardrail`，冲突字段 `a`，保留原无 schema PRQL 的诊断义务并扩展正向保护 |
| 上游语义差异（1） | `core_083_derive_new_tuple_qualified_read_restores_input` | 原在 `01` 中为 `sqlite_dual_execution`（要求双方结果等价） | 迁移至 `05` 原位腾出 `01` 主案例槽位给补偿 dual；`kind = documented_divergence`，双方真实编译并在 SQLite 执行，各自比对独立冻结期望并证明差异来源，绝不计入双编译器结果等价通过数 |

### 25.2 10 项双射映射与严格槽位保护

公式统一为 `new_expected[old_to_new[j]] = old_expected[j]`（同时作用于 `expected_columns` 与每一行 `expected_rows`）：

- `guard_074`：`[1,2,3,0,4,5]` → 新列序 `['_mp_expr_0','id','dept','x','x','z']`（两个 `x` 槽位独立：旧派生 `x` 与新派生/原表 `x` 值不混同）。
- `guard_075`：`[2,3,4,0,1,5]` → 新列序 `['_mp_expr_0','_mp_expr_1','id','dept','x','x']`（重复 `x` 独立槽位保留）。
- `guard_076`：`[1,2,3,0,4]` → `['_mp_expr_0','id','dept','amount','r']`。
- `guard_077`：`[1,2,3,0,4]` → `['_mp_expr_0','id','dept','amount','amount']`（重复 `amount` 独立槽位保留）。
- `guard_087`：`[1,2,3,4,5,0,6]` → `['_mp_expr_0','id','dept','x','_expr_0','_expr_1','r']`（用户 `_expr_0/_expr_1` 与内部 `_mp_expr_0` 严格区分）。
- `guard_088`：`[1,2,3,4,5,0]` → `['_mp_expr_0','id','dept','x','_expr_0','_expr_1']`（用户 `_expr_0/_expr_1` 严格区分）。
- `guard_089`：`[1,2,3,0]` → `['_mp_expr_0','id','dept','amount']`。
- `guard_090`：`[1,2,3,0,4]` → `['_mp_expr_0','id','dept','amount','doubled']`。
- `guard_091`：`[1,2,3,0]` → `['_mp_expr_0','id','dept','amount']`。
- `guard_092`：`[1,2,3,0,4]` → `['_mp_expr_0','id','dept','amount','r']`。

10 项双射均满足结构不变量：内部 `_mp_expr_*` helper 槽位按原相对顺序整体移至前缀位置，所有非 helper 业务槽位相对顺序完全不变，每槽列名不变，重排后列与行等于真实 SQLite 执行结果。禁止删除 `expected_columns`、设置 `check_column_names=false`、集合/排序后比较、按同名字典合并槽位、按候选 SQL 生成期望或使用通用自动 helper 对齐逻辑。

### 25.3 三项开放覆盖安全诊断契约

无 schema 时，三个查询必须以 `rc = 1` 拒绝，stdout 不含任何有效 SQL，stderr 为单行可解析 JSON（CLI JSON 诊断结构字段为 `path/code/message/span/hint`，target 与冲突字段位于 `message` 文本中，检查器据精确模式核验 target=`sql.sqlite` 与冲突字段）：

- 冲突字段：`pipe_087` 为 `a`；`guard_078`、`guard_079` 为 `dept`。
- `span` 必须在源 PRQL 的 `[start, end)` 合法范围内且切片指向相关源表达式；`hint` 必须给出可操作建议（提供 schema `--schema-json` 或显式投影/rename）。
- 语法错误、其他诊断 code、错误 target/field、`rc=2` 用法错误、崩溃（`rc=101` 或信号码）、超时、非法 JSON 或 stdout 仍输出 SQL 均判失败。
- 诊断优先级：追加 `--strict-open-outputs` 时仍先报 `schema_required_for_overwrite`，不被后阶段的 `unproven_open_output` 抢占。
- 完整 schema 正向保护（传入 `--schema-json`）：
  - `pipe_087`：列多重集 `["a","id","x"]`，行无序多重集匹配 `("A",1,2),("B",2,4),("A",3,6)`。
  - `guard_078`：实际列序 `["dept","id","amount","r"]`，行 `["A",1,10,1],["B",3,20,1],["C",4,null,1]`。注意 `A` 组 `amount=10` 存在并列，原查询未显式 tie-break，故不把 `id=1` 宣称为跨实现绝对唯一赢家；另加 `sort {amount, id}` 确定性强断言，以及分区成员资格、`r=1`、每组行数、`amount` 值、`NULL` 和来源表（`sales` 表 `dept`/`id`/`amount`）不变量核验。
  - `guard_079`：列 `["dept","id","amount"]`，行 `["A",1,10],["B",3,20],["C",4,null]`。
- 闭合投影正向保护（无 schema，在原 PRQL 后追加闭合投影）：
  - `pipe_087` 追加 `select {id,a} sort id`：期望列 `["id","a"]`、行 `(1,"A"),(2,"B"),(3,"A")`。
  - `guard_078` 追加 `select {id,dept,amount,r}`、`guard_079` 追加 `select {id,dept,amount}`：均正常编译执行并按独立冻结期望比对。
  - 上游观察：`pipe_087` 与 `guard_078` 闭合变体 `prqlc 0.13.14` 正常通过；`guard_079` 闭合变体触发上游 `prqlc 0.13.14` 崩溃（`rc=101`，`gen_expr.rs:687` panic）。契约设置 `prqlc_projection_policy = "independent_assertion"`，把上游崩溃记录为已知上游限制，绝不要求 MoonPRQL 复刻崩溃，也绝不计入双编译器通过数。
- 每个主案例只有在全部强制子义务通过时才计 1 个通过的 guardrail；遗漏任一强制子义务会被完整性检查拦截。三者合计强制子义务为 `4 + 6 + 4 = 14` 项（`pipe_087` 4、`guard_078` 6、`guard_079` 4）。

### 25.4 `core_083` 上游语义差异与独立证据链

- PRQL 输入：`from t | derive {x=100} | derive {k=t.x,m=x} | select {x,k,m}`。
- MoonPRQL 依据已批准的阶段入口（stage-entry）语义契约（本文件 §16.1、§17.10 以及 `semantic/semantic_test.mbt` 白盒用例 `qualified wildcard reads restore the input binding within a derive tuple`）：在同一 `derive` 元组内，非限定名 `x` 读取**阶段入口派生列 `x`**（常量 100），而限定名 `t.x` 显式读取**输入关系原列**（2/4/6）。因此 MoonPRQL 结果列 `["x","k","m"]` 为 `(100,2,100),(100,4,100),(100,6,100)`，SQL 采用分层 CTE 隔离内层派生与外层投影，且 `lineage` 显示 `x <- [] [derived]`、`k <- [t.x]`、`m <- [] [derived]`。
- 上游 `prqlc 0.13.14` 实测（版本 `prqlc 0.13.14`，可执行文件 SHA256 `4ef3184514ba2f5598e84acc63a7987c2cc5645aa8a4ce09d829fe2214fc6d23`）生成扁平 SQL `SELECT 100 AS x, x AS k, x AS m FROM t`（SQL 内 `m` 的 `x` 解析为原表输入列），SQLite 实测结果为 `(100,2,2),(100,4,4),(100,6,6)`。
- 契约执行方式（5 个强制子义务）：① 校验 `prqlc_version_pin = "prqlc 0.13.14"`；② MoonPRQL 真实编译并在有界资源 SQLite 上执行，严格比对冻结列序、行数、行值与重复槽位；③ `prqlc` 真实编译并在同一 SQLite 上执行，严格比对其固定参考观察；④ 精确差异形状检查（非分歧列 `x`、`k` 的值多重集一致，`m` 列值多重集确实不同且差异精确落在 `m`）；⑤ 逻辑来源证明（结合 `lineage` 解析与真实值验证 `x` 为常量 100、`k` 来源 `t.x`、`m` 来源阶段入口派生 `x`）。
- 上游版本升级或 `prqlc` 观察漂移、编译崩溃/超时/空 SQL、非分歧列未授权差异或任意其他差异均显式失败，不会自动更新参考值。`core_083` 被标记为 `documented_divergence`，独立计数为 **1**，绝不混入 328 或 462 双执行通过数。

### 25.5 新增补偿双执行主案例

为保持普通双编译器等价执行覆盖不降低（仍为 328，而非 328-2=326），在 `core_083` 与 `pipe_087` 腾出的原套件槽位上原位补入两个独立 dual 主案例（规范化 PRQL 与全部现有 Oracle 主案例查重通过，子检查不在顶层重复统计）：

1. `core_rg1_derive_stage_entry_alias_order`（`01_sqlite_core.json`）：`from t\nderive {x=100}\nderive {m=x,k=t.x}\nselect {x,k,m}\n`。与原 `core_083` 对照：同一 `derive` 元组内交换绑定书写顺序（先写 `m=x` 再写 `k=t.x`），验证元组内字段顺序不影响阶段入口解析。双方预期列 `["x","k","m"]`、行 `(100,2,100),(100,4,100),(100,6,100)`。运行器除比较 MoonPRQL 与 `prqlc` 结果外，还将双方分别与独立静态冻结期望做三方一致性校验。
2. `pipe_rg1_group_overwrite_closed_projection`（`03_sqlite_window_set_loop.json`）：`from t\ngroup a (derive {a="changed"})\nselect {id,a}\nsort id\n`。在开放 `group` 内 `derive` 覆盖字段 `a` 后立即做闭合投影 `select {id,a}`（在默认与严格语义下均无需 schema 即可证明闭合安全），预期列 `["id","a"]`、`ordered = true`、行 `(1,"A"),(2,"B"),(3,"A")`，同样执行三方一致性校验。

### 25.6 统计口径、门槛与 Schema / 严格模式使用边界

| 指标 | 数值 | 说明 |
|---|---|---|
| 历史已发布 `v0.3.0` Oracle 主案例 | 696 | `328 + 22 + 107 + 63 + 48 + 64 + 64`（旧 328 含 `core_083` 与 `pipe_087`，旧 guardrail 为 48）；历史文档数字保持不变 |
| 当前未发布 `v0.3.1` SQLite 核心等价双执行 | 328 | 含 2 个补偿 dual，不含 `core_083`/`pipe_087` |
| 当前未发布 SQLite 数学扩展等价双执行 | 22 | `07` 套件；WSL SQLite 3.45.1 下 22/22 通过 |
| 当前未发布方言编译矩阵 | 107 | 含 85 项双方编译/诊断一致 + 22 项既有授权跳过（15 `moonprql_stricter_reject` + 7 `prqlc_bug_or_incompatible_sql`），不混入数据库行结果双执行数 |
| 当前未发布共享负例 | 63 | 不变 |
| 当前未发布 guardrails | 50 | 46 经典 guardrail（34 `moonprql_guardrail` + 1 `identifier_sqlite_safety` + 11 `moonprql_sqlite_assert`）+ 3 `open_overwrite_diagnostic_guardrail` + 1 `documented_divergence`；`required_guardrail_ids` 由原 48 扩充到 50 |
| `oracle_diff.py` 主案例合计 | **570** | `328 + 22 + 107 + 63 + 50`；WSL `--require-sqlite-math` 下 `total_passed = 570`、跳过 0 |
| DuckDB 2.0.1 / PostgreSQL 活引擎主案例 | 64 + 64 | 每库严格为 **56 dual + 8 独立 assert**，不得把 64 全称为双对拍 |
| 完整 Oracle 主案例总数 | **698** | `570 + 64 + 64`（仅用于未发布源码验收口径） |
| 真实双编译器等价数据库执行 | **462** | `328 + 22 + 56 + 56` |
| 独立引擎断言数据库执行 | **16** | `8 + 8` |
| 已记录双方执行的上游差异 | **1** | `core_083`（双方均在 SQLite 真实执行，但不计入 462） |

- 配套子义务独立统计：4 个特殊 guardrail 共 **19** 个强制子义务（`guard_078` 6 项、`pipe_087` 4 项、`guard_079` 4 项、`core_083` 5 项），在报告 `sub_obligation_summary` 中单列，绝不累加进主案例数。主案例计数全部由 `main_outcomes` 明细重算并与报告汇总自检一致。
- 门槛只加强不降低：`min_sqlite_dual = 328`、`min_sqlite_math = 20`、`min_dialect_matrix = 107`、`min_shared_negatives = 63`、`min_guardrails` 由 48 加强为 **50**、`min_duckdb_live = 60`、`min_duckdb_dual = 52`、`min_postgres_live = 60`、`min_postgres_dual = 52`（注意 DuckDB/PG 的 live 门槛仍为原基线 60，正式验收命令行显式传入 `--min-duckdb 64 --min-duckdb-dual 56 --min-postgres 64 --min-postgres-dual 56` 执行更强的正式运行门槛）。`oracle_diff.py` 在正式运行前强制校验 baseline 完整性与有效门槛下限，任何降低门槛、删除原 48 个 required ID、新增宽松 skip reason 或未知 case kind 的行为均非零退出。
- 无数学扩展的 Windows SQLite（如 `3.53.2`）核心回归不带 `--require-sqlite-math` 运行，`sqlite_math_skipped = 22` 属环境缺数学函数导致的显式记录跳过，其通过数 548 不与 WSL 的 570 累加；完整数学验收以支持数学扩展的 SQLite（WSL 3.45.1）为准。
- **Schema 与 `--strict-open-outputs` 边界**：对本节三个已知旧字段的覆盖用例，未提供 schema 时编译器确定性地报 `schema_required_for_overwrite`（`rc=1`）；该诊断优先级高于严格开放输出检查，因此同时开启 `--strict-open-outputs` 时这三项仍报 `schema_required_for_overwrite` 而非 `unproven_open_output`。提供完整 `--schema-json` 后，编译器展开完整字段集，既不触发 `schema_required_for_overwrite` 也不触发 `unproven_open_output`，查询正常编译执行。反之，`--strict-open-outputs` **不能替代 schema**：它只在输出名称唯一性无法证明时额外拒绝部分开放输出形态，无法在无 schema 时证明隐藏字段集合；默认模式（`strict_open_outputs = false`）也仍保留已记录的开放未知字段边界（81 项 `OPEN_UNKNOWN_DOCUMENTED` 历史边界案例），不能宣称开放未知字段风险已在默认模式消除。
- 静态迁移清单 `testdata/rg1-contract-migration.json` 保存全部 14 项原始义务身份/哈希与迁移后静态期望，不含机器绝对路径或时间戳，供仓库内永久回归与独立复核使用。

### 24.4 NB02 历史义务映射与报告隔离

- 旧 `_build/batch1d-b1c-baseline-compat.json` 记录的 CLI SHA 为过期候选 `dd67d15f...`（非 Batch 1D Round 1 最终候选 `89f9878f...`），仅作历史记录，不作为最终候选证据。本轮以最终 R2 CLI 重新执行适用的历史验证：冻结 67 组 FI 与 51 组 repair 逐 ID 建立义务映射，区分历史实际通过、当前直接通过、当前由替代验证覆盖、当前未覆盖、非预期失败；不修改冻结脚本、不覆盖旧报告/日志，结果输出到 `_build/batch1d-r2-obligations.json`。
