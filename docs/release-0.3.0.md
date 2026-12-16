# MoonPRQL `0.3.0` Release Evidence

- [Annotated tag `v0.3.0`](https://github.com/YKDshaxing/moonprql/tree/v0.3.0) (`7d57b7bc9a0aa8a0a1c894409962baa94c738132`) points to commit [`65f7c419e2cc57bf9f0621bf9a31a0016fbcf694`](https://github.com/YKDshaxing/moonprql/commit/65f7c419e2cc57bf9f0621bf9a31a0016fbcf694).
- [Same-SHA CI (`#11`)](https://github.com/YKDshaxing/moonprql/actions/runs/49706862211) succeeded **9/9** (`ubuntu-24.04`, `macos-15`, `windows-2025` three-target check/test + C I/O bridge + CLI; live multi-engine Oracle on SQLite+math + DuckDB 2.0.1 + PostgreSQL 16.16; Web Studio + JS SDK + fuzzer + clean-source Mooncakes audit; and all 4 platform `package-cli` jobs) on hash-locked `moonc v1.0.0-rc1+3c0520448` (`moon 0.1.20261126`).
- [Same-SHA Release (`#6`)](https://github.com/YKDshaxing/moonprql/actions/runs/49710107141) succeeded **12/12**, including private draft staging (`stage-release`), manual approval by `YKDshaxing` in environment `release-approval`, and read-only post-approval verification (`verify-staged-release`).
- [Same-SHA GitHub Pages (`#8`)](https://github.com/YKDshaxing/moonprql/actions/runs/49706861746) deployed the offline bilingual Web Studio `v2` (`PRQL Compiler Studio · v0.3.0`) to [https://ykdshaxing.github.io/moonprql/](https://ykdshaxing.github.io/moonprql/).
- [Public Immutable GitHub Release (`v0.3.0`)](https://github.com/YKDshaxing/moonprql/releases/tag/v0.3.0) (`Latest` + `Immutable` badge, protected by Active Tag Ruleset `Protect release tags` on `v*` with 0 bypass actors) and [Mooncakes registry metadata](https://mooncakes.io/api/v0/manifest/YKDshaxing/moonprql/0.3.0).

---

## Mooncakes Public Package (`YKDshaxing/moonprql@0.3.0`)

- Public download: [`0.3.0.zip`](https://download.mooncakes.io/user/YKDshaxing/moonprql/0.3.0.zip)
- Size: **`552,352` bytes** (`88` unique members)
- SHA-256: `f5582a7e41ec5acf27e56221bb519d9190db6392f9dfdf9c456a148f34cd7631`
- Source equivalence: **88/88 members** in the live public Mooncakes ZIP match `git archive v0.3.0` (`65f7c419e2cc57bf9f0621bf9a31a0016fbcf694`) raw byte for byte, including `LICENSE` (`11,358` bytes, pure LF) and `NOTICE` (`19,344` bytes, pure LF, covering all 29 active local toolchain `moonbitlang/core` paragraphs plus MoonBit native runtime/`libbacktrace`, `simdutf` MIT, and `mimalloc` MIT).
- Live registry consumer test: a fresh isolated `moon new` package adding `YKDshaxing/moonprql` from live Mooncakes resolved `YKDshaxing/moonprql@0.3.0` and compiled & executed `version()`, `compile_with_options`, `lineage_detailed`, and `inspect_sql_plan` cleanly across `wasm-gc`, `js`, and `native` (`--deny-warn`, `VERSION=0.3.0`).
- Clean-source external consumer determinism (same-SHA CI & local `--from-git-ref HEAD`): `wasm-gc`, `js`, and `native` produce byte-identical `14,734`-byte output.

---

## Published Native CLI Archives (`v0.3.0`)

All five assets below were downloaded directly from the published [GitHub Release `v0.3.0`](https://github.com/YKDshaxing/moonprql/releases/tag/v0.3.0) and independently verified: every platform archive matches `SHA256SUMS` byte for byte, contains the exact 5-member layout (`moonprql`/`moonprql.exe`, `LICENSE`, `NOTICE`, `README.md`, `CHANGELOG.md`), bundles byte-identical `LICENSE` (`11,358` B) and `NOTICE` (`19,344` B), and has `has_tcc=False`.

| Asset | Bytes | SHA-256 | Verified Contents |
|---|---:|---|---|
| [`SHA256SUMS`](https://github.com/YKDshaxing/moonprql/releases/download/v0.3.0/SHA256SUMS) | 405 | `d4224575ba622cb08f938ba393074df6ba8018f6307f54628d1015b5063b45f3` | 4 platform checksums (pure LF) |
| [`moonprql-v0.3.0-linux-arm64.tar.gz`](https://github.com/YKDshaxing/moonprql/releases/download/v0.3.0/moonprql-v0.3.0-linux-arm64.tar.gz) | 1,208,022 | `e93eff6a7a65bd76e142d4a728356de1e73cb2480cfad6d803a8ec8810477236` | 5 members, `LICENSE`/`NOTICE` exact, CI extracted CLI **88/88** |
| [`moonprql-v0.3.0-linux-x86_64.tar.gz`](https://github.com/YKDshaxing/moonprql/releases/download/v0.3.0/moonprql-v0.3.0-linux-x86_64.tar.gz) | 1,288,636 | `85fa2535b93fc00fd2c4deec2659c0301b471d9ffd1b37b061cfcc2e25033303` | 5 members, `LICENSE`/`NOTICE` exact, CI extracted CLI **88/88** |
| [`moonprql-v0.3.0-macos-arm64.tar.gz`](https://github.com/YKDshaxing/moonprql/releases/download/v0.3.0/moonprql-v0.3.0-macos-arm64.tar.gz) | 1,121,341 | `211e80eb79cff7ff9a0f177d7c03c9edfd47f0c73022bd3dbc5ab95155cd1753` | 5 members, `LICENSE`/`NOTICE` exact, CI extracted CLI **88/88** |
| [`moonprql-v0.3.0-windows-x86_64.zip`](https://github.com/YKDshaxing/moonprql/releases/download/v0.3.0/moonprql-v0.3.0-windows-x86_64.zip) | 972,204 | `e472608bf17dee4dcf7e0e01c61cbf29d4f81d5874eed834a16f69b3284acd8b` | 5 members, `LICENSE`/`NOTICE` exact, CI extracted CLI **87/87**, live unpacked `moonprql.exe --version` → `moonprql 0.3.0` |

---

## Same-SHA Verification Summary (`65f7c419`)

| Verification Gate | Exact Measured Scope & Result | Evidence Source |
|---|---|---|
| Three-target MoonBit unit tests (`--frozen --deny-warn`) | `wasm-gc` **207/207**, `js` **212/212**, `native` **207/207** | CI `#11` & Release `#6` (Linux, macOS, Windows) |
| Live Multi-Engine Oracle + Matrix + Guardrails | **696/696 PASS**: **462 live dual-execution** (`328` SQLite 3 + `22` SQLite math + `56` DuckDB 2.0.1 + `56` PostgreSQL 16.16 CI / 17.12 local) + **16 live engine assertions** (`8` DuckDB + `8` PostgreSQL for extensions & documented upstream deviations) + **107 dialect-matrix** (`85` dual-compiler + `22` documented skips) + **63 shared negatives** + **48 baseline-pinned guardrails** | [Release `#6` Oracle log](https://github.com/YKDshaxing/moonprql/actions/runs/49710107141/job/153128369501) |
| Native CLI Integration & Red-Team Suite | **87/87** on Windows (`x86_64`), **88/88** on POSIX (`linux-x86_64`, `linux-arm64`, `macos-arm64`, includes POSIX dangling-symlink test) | Release `#6` extracted archive suites |
| C I/O Bridge Fault-Injection Harness | **15/15** on Windows, **16/16** on Linux & macOS | CI `#11` & Release `#6` |
| Formatter Idempotence & Compile-Equivalence Fuzzer | **10,000/10,000 PASS** (`8,680` identical SQL + `1,320` identical `(stage, code)` diagnostics, `0` failures, `50/50` native CLI spot-checks); CI runs `1,000/1,000` | Local clean `65f7c41` & Release `#6` |
| Clean `65f7c41` (`dirty=False`) Benchmarks | Native CLI cold-start median **19.13–20.68 ms** vs `prqlc 0.13.14` **43.01–47.53 ms** (`0.40×–0.46×` on Windows 11 across 6 queries, including OS process spawn); in-process JS ESM **0.49–0.85 ms** (`postgres`), **1.01–2.72 ms** (all 13 targets) | [`docs/benchmarks.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) |
| Web Studio `v2` & Standalone `js/` SDK | `test_web_studio.py` **5/5 PASS**, `node --test js/test/sdk.test.mjs` **5/5 PASS**, live Pages `v0.3.0` verified with 0 console errors | [Release `#6` audit log](https://github.com/YKDshaxing/moonprql/actions/runs/49710107141/job/153128369524) & [Pages `#8`](https://github.com/YKDshaxing/moonprql/actions/runs/49706861746) |
