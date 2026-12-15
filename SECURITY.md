# Security Policy & Trust Boundaries

This document describes the security model, resource guardrails, file-system safety boundaries, and vulnerability reporting process for **MoonPRQL**.

## 1. Execution & SQL Injection Trust Boundaries

- **Compiler-only architecture**: MoonPRQL compiles PRQL source text into SQL text, PL AST, RQ IR, SQL plan summaries, and static column lineage graphs. Neither the MoonBit library, the native CLI (`moonprql`), nor the offline Web Studio executes generated SQL against any database.
- **Raw SQL `s"..."` fragments are trusted input**: PRQL `s"..."` strings intentionally embed verbatim SQL fragments into the compiled output. MoonPRQL cannot sanitize arbitrary SQL inside `s"..."`. Note an important distinction in static lineage: `QueryLineage` tracks **value dependencies and query-level predicate dependencies** (`is_opaque` / `has_opaque_predicate`), not all SQL execution dependencies—for example, in `from t | select { n = rank (lag 1 (s"ABS(x)")) }`, the nested `s"ABS(x)"` enters the generated CTE while value/predicate opacity flags remain `false`. Applications that must completely forbid raw SQL fragments should inspect all reachable `SString` nodes in the parsed PL AST / resolved RQ IR and enforce database-side least privilege.
- **External file table functions (`std.read_csv`, `std.read_parquet`, `std.read_json`)**: MoonPRQL only validates that the path argument is a non-empty NUL-free constant string literal and lowers it to dialect-specific SQL (`read_csv_auto`, `file(...)`, etc.). MoonPRQL never opens or reads those paths during compilation; actual filesystem, object-store, or network access is governed solely by the downstream database engine's permissions and sandbox configuration.
- **Parameterized queries (`$param`)**: Identifiers and string literals are escaped per dialect (with NUL bytes rejected everywhere except SQLite `CHAR(0)` splitting, and rejected unconditionally in identifiers). Callers executing compiled SQL should still bind runtime values via database driver parameters rather than concatenating untrusted user data into PRQL source strings.

## 2. Resource Guardrails (`ParseLimits` & `CompileLimits`)

MoonPRQL enforces deterministic resource budgets across lexing, parsing, semantic resolution, CTE materialization, and SQL code generation:

| Limit | Default | Purpose |
|---|---:|---|
| `ParseLimits::max_source_bytes` | `1,048,576` (1 MiB) | Bounds input UTF-8 byte length before lexing |
| `ParseLimits::max_tokens` | `100,000` | Bounds cumulative lexer token allocation (including interpolated expressions inside `f"..."` and `s"..."`) |
| `ParseLimits::max_ast_nodes` | `100,000` | Bounds PL AST node allocation |
| `ParseLimits::max_parse_depth` | `128` (hard ceiling `512` lex/parse/RQ, `256` semantic expansion) | Bounds nested interpolation lexing, recursive parser nesting, structural AST/RQ expression height (including flat left-associative binary chains and right-associative `**`), and recursive semantic expression/type expansion |
| `CompileLimits::max_call_depth` | `32` | Bounds nested user function call depth |
| `CompileLimits::max_expansion_steps` | `4,096` | Bounds macro/variable/function expansion steps against exponential bombs |
| `CompileLimits::max_cte_count` | `128` | Bounds Anchor-split CTE materialization count |
| `CompileLimits::max_output_bytes` | `4,194,304` (4 MiB) | Bounds generated SQL UTF-8 byte output |

**Important boundary**: These limits bound algorithmic and structural compiler work deterministically; they are **not** an OS-level process RSS hard limit. Untrusted multi-tenant hosts should still apply OS/container memory and CPU timeouts around compiler invocations.

Even when a caller constructs a `@syntax.Program` or `@rq.Query` directly in memory (bypassing `parse_with_limits`) or raises `max_parse_depth`, MoonPRQL enforces hard nesting ceilings (`512` for lexer/parser/AST/RQ structural height and `256` for recursive semantic expression/type expansion, with iterative unwinding for pure `let`/`type` alias chains) plus a cumulative traversal budget (`500,000` structural nodes, charged on push across PL `Stmt`/`Expr`/`TypeExpr` nodes and across RQ `Relation`/`Transform`/literal row/`Column`/`Expr` items) via non-recursive `O(N)` traversal to guard standard compilation paths against call-stack overflows, wide hand-constructed nodes, and exponential shared-DAG traversals across `wasm-gc`, `js`, and `native`.

## 3. Native CLI File Safety (`fmt --write` & `io_bridge.c`)

- **Atomic write-back**: `moonprql fmt --write` reads the source file alongside a version snapshot token, writes formatted output to a sibling temporary file in the same directory, flushes to disk, verifies that the target file version has not changed since reading, and atomically replaces the target.
- **Symlink & special-file defense**: The native C I/O bridge (`cmd/moonprql/io_bridge.c`) rejects directories, NUL bytes in paths, invalid UTF-8 inputs, and symlink races where supported by the OS, while preserving permissions/ACLs on in-place formatting.
- **1 MiB native verification ceiling**: `io_bridge.c` enforces an independent hard ceiling (`MP_MAX_VERIFY_BYTES = 1,048,576`) on version-token re-verification reads. Native CLI source size limits must remain within `1..1,048,576` bytes so read limits and atomic write-back verification stay consistent.
- **TOCTOU note**: On filesystems without kernel-enforced transactional compare-and-swap replace, a narrow time-of-check-to-time-of-use window exists between final verification and rename fallback; `moonprql` detects conflicting modifications whenever observable and leaves the original file intact on failure.

## 4. Browser Web Studio Isolation

- **Module Web Worker + Watchdog**: The offline Web Studio (`examples/web-studio`) runs the MoonBit JS ESM compiler inside a dedicated browser Module Web Worker with an 8-second watchdog timer that terminates and restarts hung workers.
- **Direct ESM boundary safety**: Every `cmd/studio` export validates JS argument types (`NaN`, `Infinity`, non-integers, non-strings), enforces hard browser ceilings (`max_source_bytes <= 2 MiB`, `max_expansion_steps <= 100,000`, `max_cte_count <= 256`), and catches unexpected JS runtime exceptions to return structured JSON errors.
- **Offline / zero CDN**: The Studio bundles zero third-party runtime CDN scripts and processes all queries locally in the browser.

## 5. Release Provenance & Immutable Tag Policy

- **Active Tag Protection Ruleset & Verified-Draft Workflow**: Official release staging (`scripts/publish_release.py` via `.github/workflows/release.yml`) is serialized per tag via `concurrency` (`cancel-in-progress: false`) and requires an active GitHub Repository Tag Ruleset targeting `refs/tags/v*` that restricts both `update` and `deletion` with zero bypass actors (paired with GitHub **Immutable Releases**).
- **Zero Auto-Delete, Zero Unguarded Auto-Publish**: Because GitHub's REST API provides neither an atomic `draft=true` precondition on `DELETE /releases/{id}` nor an atomic asset-snapshot precondition on `PATCH /releases/{id}`, `scripts/publish_release.py` intentionally never calls `DELETE` and never automatically calls `PATCH draft=false`. `stage-release` stages verified archives into a private draft, verifies remote draft asset digests byte-for-byte, and emits a run-bound asset manifest (`repo`, `run_id`, `tag`, `expected_sha`, `draft_release_id`, exact per-asset `size` + `sha256`). A read-only `verify-staged-release` job (`contents: read`, `actions: read`, gated by GitHub Environment `release-approval`) runs `--mode verify-approval` to unconditionally verify unambiguous approval history for `github.run_id`, the mandatory 64-hex manifest SHA-256, active tag ruleset, and remote tag SHA without requiring private-draft read tokens. Before clicking **Publish release** manually on GitHub (where Immutable Releases locks the tag and assets), the maintainer can run `--mode verify-draft` with draft-read credentials to re-verify remote draft assets byte-for-byte against the downloaded manifest. Any pre-existing release or draft for the tag causes a fail-closed abort without mutation.

## 6. Reporting a Vulnerability

If you discover a security vulnerability (such as a compiler crash, stack overflow, resource guardrail bypass, SQL escaping bug, or native CLI file-safety issue):

- **Preferred private channel**: Report privately via GitHub Repository Security Advisories at `https://github.com/YKDshaxing/moonprql/security/advisories/new` (if private reporting is unavailable, open a minimal issue at `https://github.com/YKDshaxing/moonprql/issues` requesting a private contact channel without posting exploit details publicly).
- Please include the MoonPRQL version or commit SHA, target (`wasm-gc`, `js`, `native`, CLI, or Web Studio), minimal reproducing PRQL/command input, and expected vs. observed behavior.
