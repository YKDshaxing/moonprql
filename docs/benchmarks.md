# MoonPRQL Performance Benchmarks

All measurements below are generated directly by [`scripts/benchmark.py`](https://github.com/YKDshaxing/moonprql/blob/main/scripts/benchmark.py) on real build artifacts (no hand-copied estimates).

## Test Environment & Provenance

| Field | Value |
|---|---|
| Generated (UTC) | `2026-12-15T15:05:45Z` |
| Git Commit | `83a25f307bdca47bd46f9da8ca2408544d5df4cf` (`dirty=True`) |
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
| `01_ecommerce_funnel` | 508 | 18.82 | 19.43 | 48.98 | 49.65 | 0.38x |
| `02_cohort_retention` | 352 | 19.01 | 21.05 | 48.31 | 49.33 | 0.39x |
| `03_revenue_join` | 590 | 19.07 | 20.21 | 75.25 | 78.69 | 0.25x |
| `04_hierarchy_loop` | 274 | 25.44 | 26.37 | 70.29 | 75.84 | 0.36x |
| `05_set_reconciliation` | 435 | 25.75 | 28.75 | 69.95 | 84.55 | 0.37x |
| `synthetic_30_stage` | 890 | 25.95 | 27.68 | 71.80 | 75.67 | 0.36x |

## 2. In-Process Stage Latencies (`js/` ESM Engine, Median / P95 ms)

Measured inside a warm Node.js process (`js/index.mjs`, zero process-spawn overhead). For `compileAllDialects` (all 13 targets), the `13-Dialect Outcome` column records the exact number of dialects emitting SQL alongside any expected compile-time capability diagnostics (e.g., `sql.glaredb` rejecting `loop` and set-ops).

| Query | `parse` | `resolve` | `format` | `lineage` | `lineage --detailed` | `compile` (`postgres`) | `compileAllDialects` (13) | 13-Dialect Outcome |
|---|---:|---:|---:|---:|---:|---:|---:|---|
| `01_ecommerce_funnel` | 0.23 / 0.48 | 0.33 / 0.68 | 0.07 / 0.24 | 0.49 / 0.78 | 0.51 / 0.74 | 0.64 / 1.21 | 1.14 / 1.82 | `13/13 SQL` |
| `02_cohort_retention` | 0.08 / 0.15 | 0.18 / 0.38 | 0.04 / 0.05 | 0.30 / 0.50 | 0.36 / 0.64 | 0.46 / 0.60 | 0.89 / 1.37 | `13/13 SQL` |
| `03_revenue_join` | 0.19 / 0.34 | 0.28 / 0.41 | 0.06 / 0.14 | 0.49 / 0.82 | 0.56 / 0.98 | 0.63 / 1.02 | 1.25 / 1.95 | `13/13 SQL` |
| `04_hierarchy_loop` | 0.07 / 0.11 | 0.16 / 0.27 | 0.03 / 0.03 | 0.30 / 0.51 | 0.36 / 0.66 | 0.45 / 0.54 | 0.94 / 1.40 | `12/13 SQL (sql.glaredb: unsupported_feature)` |
| `05_set_reconciliation` | 0.08 / 0.13 | 0.17 / 0.28 | 0.04 / 0.05 | 0.29 / 0.56 | 0.36 / 0.45 | 0.47 / 0.77 | 1.09 / 1.85 | `12/13 SQL (sql.glaredb: unsupported_feature)` |
| `synthetic_30_stage` | 0.22 / 0.45 | 0.46 / 0.71 | 0.10 / 0.11 | 0.55 / 0.78 | 0.61 / 0.98 | 0.78 / 1.15 | 2.34 / 3.59 | `13/13 SQL` |

## Reproduce Locally

```bash
python scripts/build_cli.py
python scripts/build_web_studio.py
python scripts/benchmark.py --prqlc /path/to/prqlc --runs 15 --write-doc docs/benchmarks.md
```
