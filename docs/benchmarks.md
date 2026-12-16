# MoonPRQL Performance Benchmarks

All measurements below are generated directly by [`scripts/benchmark.py`](https://github.com/YKDshaxing/moonprql/blob/main/scripts/benchmark.py) on real build artifacts (no hand-copied estimates).

## Test Environment & Provenance

| Field | Value |
|---|---|
| Generated (UTC) | `2026-12-16T04:42:07Z` |
| Git Commit | `65f7c419e2cc57bf9f0621bf9a31a0016fbcf694` (`dirty=False`) |
| OS / Arch | `Windows 11` (`AMD64`) |
| CPU | `AMD64 Family 25 Model 97 Stepping 2, AuthenticAMD` (32 logical cores) |
| MoonBit Toolchain | `moon 0.1.20261126 (ccd306a 2026-11-26) ~\.moon\bin\moon.exe` / `moonc v1.0.0-rc1+3c0520448 (2026-11-26) ~\.moon\bin\moonc.exe` |
| MoonPRQL CLI | `moonprql 0.3.0` (2,383,360 bytes) |
| Reference Compiler | `prqlc 0.13.14` |
| Node.js Runtime | `v24.18.0` |
| Iterations | CLI: 3 warmup + 15 measured; In-process JS ESM: 20 warmup + 80 measured |

## 1. Native CLI Cold-Start Comparison (`compile -t sql.postgres`, no signature)

Includes full OS process spawn + stdin read + `PRQL -> PL -> RQ -> SQL` + stdout write.

| Query | Input Bytes | MoonPRQL Median (ms) | MoonPRQL P95 (ms) | `prqlc 0.13.14` Median (ms) | `prqlc 0.13.14` P95 (ms) | Ratio (MoonPRQL / ref) |
|---|---:|---:|---:|---:|---:|---:|
| `01_ecommerce_funnel` | 508 | 19.20 | 20.50 | 46.56 | 47.59 | 0.41x |
| `02_cohort_retention` | 352 | 19.17 | 20.65 | 47.41 | 48.23 | 0.40x |
| `03_revenue_join` | 590 | 19.13 | 20.24 | 47.53 | 48.31 | 0.40x |
| `04_hierarchy_loop` | 274 | 19.15 | 22.68 | 43.01 | 44.40 | 0.45x |
| `05_set_reconciliation` | 435 | 20.52 | 86.13 | 44.12 | 47.09 | 0.46x |
| `synthetic_30_stage` | 890 | 20.68 | 24.63 | 46.45 | 53.09 | 0.45x |

## 2. In-Process Stage Latencies (`js/` ESM Engine, Median / P95 ms)

Measured inside a warm Node.js process (`js/index.mjs`, zero process-spawn overhead). For `compileAllDialects` (all 13 targets), the `13-Dialect Outcome` column records the exact number of dialects emitting SQL alongside any expected compile-time capability diagnostics (e.g., `sql.glaredb` rejecting `loop` and set-ops).

| Query | `parse` | `resolve` | `format` | `lineage` | `lineage --detailed` | `compile` (`postgres`) | `compileAllDialects` (13) | 13-Dialect Outcome |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `01_ecommerce_funnel` | 0.22 / 0.60 | 0.37 / 0.77 | 0.09 / 0.29 | 0.55 / 1.01 | 0.55 / 0.86 | 0.71 / 1.35 | 1.20 / 1.95 | `13/13 SQL` |
| `02_cohort_retention` | 0.11 / 0.44 | 0.20 / 0.42 | 0.04 / 0.08 | 0.35 / 0.75 | 0.40 / 0.79 | 0.51 / 0.79 | 1.16 / 2.84 | `13/13 SQL` |
| `03_revenue_join` | 0.18 / 0.63 | 0.39 / 0.74 | 0.10 / 0.34 | 0.52 / 0.93 | 0.59 / 0.88 | 0.67 / 0.99 | 1.42 / 2.08 | `13/13 SQL` |
| `04_hierarchy_loop` | 0.07 / 0.11 | 0.17 / 0.32 | 0.03 / 0.07 | 0.31 / 0.37 | 0.39 / 0.58 | 0.49 / 0.70 | 1.01 / 1.55 | `12/13 SQL (sql.glaredb: unsupported_feature)` |
| `05_set_reconciliation` | 0.09 / 0.14 | 0.18 / 0.23 | 0.04 / 0.05 | 0.31 / 0.47 | 0.38 / 0.51 | 0.50 / 0.72 | 1.17 / 1.73 | `12/13 SQL (sql.glaredb: unsupported_feature)` |
| `synthetic_30_stage` | 0.21 / 0.26 | 0.49 / 0.91 | 0.10 / 0.15 | 0.58 / 0.81 | 0.66 / 1.33 | 0.85 / 2.51 | 2.72 / 4.15 | `13/13 SQL` |

## Reproduce Locally

```bash
python scripts/build_cli.py
python scripts/build_web_studio.py
python scripts/benchmark.py --prqlc /path/to/prqlc --runs 15 --write-doc docs/benchmarks.md
```
