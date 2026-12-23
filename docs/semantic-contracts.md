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
