# MoonPRQL `v0.3.0` Acceptance Verification Report

This document summarizes the seven-dimension engineering acceptance evidence for **`YKDshaxing/moonprql` `v0.3.0`**. Every metric below is backed by reproducible scripts in [`scripts/`](https://github.com/YKDshaxing/moonprql/tree/main/scripts), structured JSON reports generated under `_build/reports/`, and same-SHA post-release verification records in [`docs/release-0.3.0.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md).

---

## 1. Specification Compatibility & Live Multi-Engine Oracle Evidence

MoonPRQL targets complete compatibility with **PRQL 0.13** (reference baseline: [`PRQL/prql@0.13.14`](https://github.com/PRQL/prql/tree/0.13.14) and `prqlc 0.13.14`), implementing all **13 concrete SQL targets** plus the `sql.any` target selector with **zero permanent standard exclusions**.

| Verification Suite | Engine / Tooling | Scope & Contract | Measured Result |
|---|---|---|---:|
| SQLite 3 Dual Execution (`scripts/oracle_diff.py`) | SQLite `3.53.2` + `prqlc 0.13.14` | Result columns, ordered rows / duplicate-preserving multisets, NULLs, expected runtime error parity | **328 / 328 PASS** (threshold ≥ 328) |
| SQLite 3 Math Extension (`--require-sqlite-math`) | WSL Ubuntu 24.04 SQLite `3.45.1` (`-DSQLITE_ENABLE_MATH_FUNCTIONS`) + `prqlc 0.13.14` | `std.math.{floor,ceil,pow,sqrt,ln,log10,exp,cos,sin,tan,acos,asin,atan,degrees,radians,pi,log}` live execution | **22 / 22 PASS** (threshold ≥ 20) |
| Live DuckDB Verification (`scripts/oracle_engines.py`) | DuckDB `v2.0.1` + `prqlc 0.13.14` | **56 dual-execution** (`QUALIFY`, `std.math.*`, `from_text`, real temp-file `read_csv`/`read_json`/`read_parquet`) + **8 independent result assertions** (`quarter` extension & documented upstream deviations) | **64 / 64 PASS** (56 dual + 8 assert; threshold ≥ 60 total / ≥ 52 dual) |
| Live PostgreSQL Verification (`scripts/oracle_engines.py`) | CI `postgres:16-alpine` (`PostgreSQL 16.16`) & local `PostgreSQL 17.12` + `prqlc 0.13.14` | **56 dual-execution** (`DISTINCT ON`, `E'...'`, `$1..$N`, `EXCEPT ALL`/`INTERSECT ALL`, `WITH RECURSIVE`, `TO_CHAR`, `BOOL_OR`/`BOOL_AND`) + **8 independent result assertions** (extensions & documented upstream deviations) | **64 / 64 PASS** (56 dual + 8 assert; threshold ≥ 60 total / ≥ 52 dual) |
| 13-Dialect Compile & Diagnostic Matrix | `moonprql 0.3.0` + `prqlc 0.13.14` | All 13 concrete targets (`generic`, `sqlite`, `postgres`, `mysql`, `duckdb`, `clickhouse`, `bigquery`, `ansi`, `mssql`, `snowflake`, `redshift`, `glaredb`, `oracle`) + `sql.any` (**85** dual-compiler + **22** documented skips) | **107 / 107 PASS** (22 documented skips: `15 moonprql_stricter_reject`, `7 prqlc_bug_or_incompatible_sql`) |
| Shared Compile-Time Negatives | `moonprql 0.3.0` + `prqlc 0.13.14` | Both compilers reject invalid syntax, types, scopes, and unsupported constructs | **63 / 63 PASS** (threshold ≥ 63) |
| MoonPRQL Defensive Guardrails | `moonprql 0.3.0` | All 48 baseline-pinned guardrail IDs (`acceptance-baseline.json`) covering depth, recursion, expansion, injection, temporal bounds | **48 / 48 PASS** (threshold ≥ 48) |

> **Honest Engine Execution Boundary & Exact Count Breakdown**: The **696** Oracle checks comprise **462 live dual-execution checks** (`328` SQLite core + `22` SQLite math + `56` DuckDB + `56` PostgreSQL), **16 live independent engine assertions** (`8` DuckDB + `8` PostgreSQL), **107** 13-dialect compile/diagnostic checks (`85` dual-compiler + `22` documented skips), **63** shared negatives, and **48** guardrails. Live database execution is verified on same-SHA CI (`65f7c419`) and locally across **SQLite 3** (standard + math extension), **DuckDB 2.0.1**, and **PostgreSQL** (`16.16` on CI `postgres:16-alpine` and `17.12` locally). Cloud and commercial targets (**BigQuery, Snowflake, Redshift, Oracle, MSSQL, GlareDB, ClickHouse, MySQL**) are verified via compile-time lowering & diagnostic matrix tests and unit regressions, not claimed as live-engine executed.

---

## 2. Three-Target Library Determinism & Source Compatibility

- **MoonBit Unit Tests (`--frozen --deny-warn`)**:
  - `wasm-gc`: **207 / 207 PASS**
  - `js`: **212 / 212 PASS** (includes `cmd/studio` whitebox tests)
  - `native`: **207 / 207 PASS**
- **Isolated External Consumer Determinism (`scripts/release_audit.py`)**: A fresh external MoonBit package depending on the freshly packed `YKDshaxing-moonprql-0.3.0.zip` produces **byte-identical output (`14,734 bytes`) across `wasm-gc`, `js`, and `native`**.
- **Public API Source Compatibility**: Every `v0.3.0` addition across root, `rq`, `lineage`, and `cli` `.mbti` interfaces is **100% purely additive** (zero modifications to existing `pub(all)` enums/structs); verified against a real external old-consumer test compiling exhaustive matches on legacy `cli.Command` / `lineage.SourceKind`, legacy struct literals, legacy `parse_args`, and the 4 legacy Web Studio ESM exports across all 3 targets.

---

## 3. Formatter Idempotence & Compile Equivalence Fuzzing

- **Tool**: [`scripts/fuzz_format.py`](https://github.com/YKDshaxing/moonprql/blob/main/scripts/fuzz_format.py) (`--seed 20260300`, wired into CI at `1,000` cases and executed locally at `10,000` cases).
- **Measured Result (`v0.3.0`)**:
  - **10,000 / 10,000 PASS** in `14.28s` (`8,680` full SQL compile-equivalence matches + `1,320` exact `(stage, code)` diagnostic parity matches, `0` failures).
  - **50 / 50 PASS** native CLI `moonprql.exe` spot-checks (`fmt` idempotence + byte-identical SQL output).

---

## 4. Native CLI Integration, Red-Team & C I/O Bridge Fault Injection

- **Native CLI Integration & Red-Team Suite (`scripts/test_cli_native.py`)**: **87 / 87 PASS** on Windows (`x86_64`) and **88 / 88 PASS** on POSIX (`linux-x86_64`, `linux-arm64`, `macos-arm64`, adding POSIX dangling-symlink coverage; threshold ≥ 60 per platform), covering all commands (`compile`, `plan`, `parse`, `resolve`, `lineage --detailed`, `fmt --check/--write`, `targets`, `version`), all 6 policy flags, all 8 `--max-*` limits, order-independent `EXIT_USAGE=2` inapplicable-flag rejection, NDJSON diagnostics, UTF-8 / BOM / oversized input handling, and cross-`let` `plan` vs `lineage --detailed` parity.
- **C I/O Bridge Fault Injection (`tests/native/`, `scripts/test_io_bridge.py`)**:
  - Windows (`windows-amd64` / CI `windows-2025`): **15 / 15 PASS** (threshold ≥ 12)
  - POSIX (CI `ubuntu-24.04`, CI `macos-15`, and WSL Ubuntu 24.04): **16 / 16 PASS** (threshold ≥ 12), verifying `0600` temp file mode, `linkat` fallback & conflict, symlink swap refusal, mode preservation, and concurrent modification races.

---

## 5. Multi-Surface Delivery: Web Studio `v2` & Zero-Dependency `js/` SDK

- **Offline Bilingual Web Studio (`scripts/test_web_studio.py`)**: **5 / 5 PASS** — verifies bundle freshness, static zero-CDN offline security, `LICENSE`/`NOTICE` sync & visible footer, all 12 canonical presets, 8 real SQLite 3 executable presets, Worker watchdog, and strict `v1`/`v2` `#s=` share link validation.
- **Standalone Zero-Dependency JS SDK (`node --test js/test/sdk.test.mjs`)**: **5 / 5 PASS** — verifies all 13 dialects, 6 policies with zero cross-call leakage, 8 limits, standard & detailed lineage (URI redaction + cross-CTE/`append` window deps), and hostile option/accessor/revoked-Proxy rejection as structured `MoonprqlError`.

---

## 6. Performance Benchmarks & Modular Maintainability

- **Pure Same-Package Modularization**: `sql/anchor.mbt` (16,341L → 10 files), `semantic/resolver.mbt` (10,852L → 9 files), and `sql/expr.mbt` (8,975L → 10 files) were split with **zero `.mbti` diff** and **719 / 719 byte-for-byte identical** SQL/plan/lineage corpus parity.
- **Reproducible Benchmarks (`scripts/benchmark.py`, [`docs/benchmarks.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md), measured on clean `65f7c419` `dirty=False`)**:
  - **Native CLI Cold-Start (`compile -t sql.postgres`, Windows 11, including OS process spawn)**: MoonPRQL median **19.13–20.68 ms** vs official Rust `prqlc 0.13.14` median **43.01–47.53 ms** (**0.40×–0.46×**, i.e., **2.2×–2.5× faster** across all 6 benchmark queries).
  - **In-Process JS ESM Engine (`js/index.mjs`)**: single-dialect compile **0.49–0.85 ms** median; `compileAllDialects` (13 targets) **1.01–2.72 ms** median (`13/13` SQL on 4 queries; `12/13` SQL + expected `sql.glaredb: unsupported_feature` on `04_hierarchy_loop` and `05_set_reconciliation`, recorded per query in [`docs/benchmarks.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)).

---

## 7. Supply-Chain, Open-Source Licensing & Release Distribution Compliance

- **License & Notice Audit**: Root `LICENSE` (`11,358 B`, pure LF, byte-identical Apache-2.0) and `NOTICE` (`19,344 B`, pure LF, dynamically covering all 29 active local toolchain `moonbitlang/core` paragraphs + MoonBit native runtime/`libbacktrace` BSD-3-Clause + verbatim `simdutf` MIT + verbatim `mimalloc` MIT + `PRQL/prql@0.13.14` provenance + SQLite Public Domain keyword sources). Zero restricted third-party lookup tables or embedded specs exist in the repository.
- **Clean-Source Package & Archive Gates (`scripts/release_audit.py`, `scripts/package_cli.py`, `scripts/publish_release.py`)**:
  - `release_audit.py --self-test`: 2 positive controls + 10 targeted single-fault checks (incl. `tests/` and `js/` leak checks) **PASS**.
  - `release_audit.py --skip-web-studio`: verified fresh `YKDshaxing-moonprql-0.3.0.zip` (**88 files**, exact inventory match, 0 duplicates, `LICENSE`/`NOTICE` byte-identical) + the 3 MoonBit examples (`basic-compile`, `lineage-audit`, `analytics-suite`); the 4th example (`examples/web-studio`) is verified in the dedicated `test_web_studio.py` step (`5/5 PASS`) inside `run_acceptance.py`.
  - `package_cli.py --verify`: bit-for-bit reproducible native CLI archive + unpacked smoke test **PASS** (`has_tcc=False`).
  - `install_toolchain.py --self-test` & `publish_release.py --self-test`: **PASS** (hash-locked toolchain + fail-closed release staging/approval gates).

---

## One-Command Reproduction

```bash
# Quick developer verification (3-target tests, C bridge, CLI, Studio, JS SDK, 1,000-case fuzzer)
python scripts/run_acceptance.py --profile quick

# Full local acceptance (adds 10,000-case fuzzer, SQLite+DuckDB oracles, prqlc benchmarks, release audit & CLI package)
python scripts/run_acceptance.py --profile full --prqlc /path/to/prqlc --engines duckdb

# Strict release acceptance (clean git HEAD, SQLite math + DuckDB + PostgreSQL fail-closed)
python scripts/run_acceptance.py --profile release --prqlc /path/to/prqlc --engines duckdb,postgres --postgres-dsn "..."
```
