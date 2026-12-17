# MoonPRQL（`YKDshaxing/moonprql`）

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**在线体验 Web Studio**](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**mooncakes.io (`YKDshaxing/moonprql`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)
· [**NOTICE**](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)
· [**安全边界 (SECURITY)**](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md)

MoonPRQL 是用纯 MoonBit 实现的 **PRQL 0.13**（*Pipelined Relational Query Language*）编译与分析工具链。**`v0.3.1`** 版本完整覆盖全部 **13 个 `prqlc 0.13.14` 具象 SQL 目标**及 `sql.any` 通配目标、M1–M2C 核心语言与标准库语义、静态列级与执行依赖详细血缘（强化后的默认 URI 凭据脱敏）、保留注释的幂等格式化器、四平台原生 CLI、双语零后端 Web Studio `v2` 以及独立零依赖 JS/TS SDK。

MoonBit 库零额外 Mooncakes 包依赖。`v0.3.1` 通过 **219 项 `wasm-gc`**、**224 项 `js`**、**219 项 `native`** 单测（`--frozen --deny-warn`）、多引擎 Oracle 真机验证（覆盖 SQLite 3、CI 数学扩展、DuckDB 2.0.1 与 PostgreSQL 16 CI / 17.12 本机，加 107 项 13 方言矩阵、63 项共同负例与 48 项护栏）、**10,000 例格式化幂等模糊测试**（含 `--min-compiled-ok-ratio 0.70` 与原生 CLI 抽检）、**Windows 87 项 / POSIX 88 项原生 CLI 红队用例**以及 **Windows 15 项 + POSIX 16 项 C I/O 桥故障注入测试**。[七维度验收报告](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [v0.3.0 发布取证档案](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) · [对比 `prqlc` 性能基准](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)

[English README](https://github.com/YKDshaxing/moonprql/blob/main/README.md) · [编译器架构](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [13 大 SQL 方言矩阵](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [列血缘分析](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI 参考手册](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) · [性能基准](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) · [验收报告](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [0.3.0 发布证据](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) · [上游兼容说明](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [变更日志](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## 核心特性

- **模块化三段式编译流水线（`PRQL -> PL -> RQ -> SQL`）**：
  - `syntax`：支持公历日期/时间/时区校验的词法器、`type`/`import`/注解/范围/元组解析、UTF-8 字节精准 `Span` 诊断、双层深度护栏与保留注释的幂等格式化（`format`）。
  - `semantic`（9 个同包模块）+ `rq`：作用域与模块 `import`（转发导出、前向导入、`std.*`）、`let` 常量/CTE/函数展开（链式位置/命名偏应用与高阶类型检查）、RFC 4180 CSV/JSON `from_text`、`std.read_*`、`std.math.*`、`SemanticPolicy` 策略、共享 RQ 静态分析（`rq/analysis.mbt`）及确定性 RQ IR JSON。
  - `sql`（10 个 Anchor 规划模块 + 10 个表达式与方言模块）：锚点 CTE 自动拆解（`_mp_expr_*` 开放通配符隔离、`inspect_sql_plan` 计划检视）、`SqlPolicy`（`SqliteProfile`、`IntersectMode`、`reject_format_specifiers`）以及全部 **13 个具象 `prqlc 0.13.14` SQL 目标**安全代码生成（外加 `sql.any`）。
- **静态列级血缘与纯增量详细血缘（`lineage`）**：
  - 基础 `QueryLineage` 追踪源表、输出列依赖角色、变换标签、`predicate_sources` 与 `$param`，并显式标记未知通配符与不透明 `s"..."`。
  - 纯增量 `DetailedLineage`（`lineage_detailed*` / `inspect_query_dependencies`）新增经校验的 `std.read_*` 文件来源（默认对 URI 凭据、百分号编码查询参数名与 AWS/GCS/Azure/OSS/COS 签名参数脱敏）以及与 SQL CTE 物化对齐的存活 `rank`/`rank_dense` 嵌套窗口执行依赖（覆盖跨 `let`、`SetOp` 与 `Loop`）。
- **多数据库真机对拍与实测性能基准**：
  - 与官方 `prqlc 0.13.14` 联跑 **SQLite 3**（328 基础 + 22 数学扩展双执行）、**DuckDB 2.0.1**（64 项真机：56 双执行 + 8 扩展/偏差独立断言）、**PostgreSQL 16.16 CI / 17.12 本机**（64 项真机：56 双执行 + 8 扩展/偏差独立断言）三数据库实测，叠加 107 项 13 方言矩阵（85 双编译 + 22 项记录跳过）、63 项共同负例、48 项护栏与 10,000 例格式化模糊测试。
  - 原生 CLI 冷启动中位数（Windows 11，6 组查询含进程启动）**19.13–20.68 ms**，较官方 Rust `prqlc 0.13.14`（43.01–47.53 ms）为 **0.40×–0.46×**（快 **2.2×–2.5×**）；进程内 JS ESM 单方言编译 **0.49–0.85 ms**，13 方言全量 **1.01–2.72 ms**（详见 [`docs/benchmarks.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)）。
- **四平台原生 CLI、双语 Web Studio `v2` 与零依赖 `js/` SDK**：
  - 原生 `moonprql` CLI 支持 `compile` / `plan` / `parse` / `resolve` / `lineage --detailed` / 原子 `fmt --write` / `targets`，开放全部 6 项策略 flag 与 8 项 `--max-*` 上限（Windows 15 项 + POSIX 16 项 C 桥故障注入实测通过）。
  - 零后端 **中文 / EN** Web Studio `v2`（[`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio)）提供 12 预设、13 方言对比、策略/限额控制、详细血缘 SVG/JSON 导出与兼容 `v1`/`v2` 的 `#s=` 分享链接。
  - 独立零依赖 JS/TS SDK（[`js/`](https://github.com/YKDshaxing/moonprql/tree/main/js)）导出 `info`、`compile`、`compileAllDialects`、`parse`、`resolve`、`format`、`lineage`、`inspectPlan` 与 `MoonprqlError`。

---

## 安装与引入

> 说明：需使用 `moonc >= 1.0.0-rc1`（锁哈希验证基线 `moonc v1.0.0-rc1`）。

```bash
moon add YKDshaxing/moonprql
```

如需基于本地源码直接开发调试，可在 `moon.work` 工作区中引用源码，详见 [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) 与 [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit)。

---

## 快速上手（MoonBit API）

```moonbit
fn main {
  let prql =
    #|from e=employees
    #|filter e.active == 1
    #|join side:left d=departments (e.dept_id == d.id)
    #|derive { total_comp = e.salary + (e.bonus ?? 0) }
    #|group { d.name } (
    #|  aggregate {
    #|    headcount = count this,
    #|    avg_comp = average total_comp,
    #|  }
    #|)
    #|sort { -avg_comp, name }
    #|take 5
    #|
  let opts = @sql.CompileOptions::for_dialect(@sql.Dialect::Postgres)
  match @moonprql.compile_with_options(prql, opts) {
    Ok(sql_text) => println(sql_text)
    Err(err) => println(err.render(prql))
  }
}
```

根包主要公开 API（详见 [`moonprql.mbt`](https://github.com/YKDshaxing/moonprql/blob/main/moonprql.mbt)）：

- `compile` / `compile_with_options` / `compile_with_policy`：端到端编译（支持 `SemanticPolicy` / `SqlPolicy` / `CompileLimits`）
- `format` / `format_with_limits`：保留注释的幂等 PRQL 格式化
- `parse` / `parse_to_json` / `resolve` / `resolve_with_options` / `resolve_to_json`：PL AST 与 RQ IR JSON 输出
- `lineage` / `lineage_with_options` / `lineage_to_json`：静态列级血缘分析与确定性 JSON 图
- `lineage_detailed` / `lineage_detailed_with_options` / `inspect_query_dependencies`：详细血缘（脱敏文件来源 + 存活 `rank` 嵌套窗口执行依赖）
- `inspect_sql_plan` / `inspect_sql_plan_with_policy`：查看锚点拆解后的 CTE 阶段、是否递归及完整 SQL

---

## 原生 CLI 使用示例

可从 [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases) 获取四平台预编译归档（`windows-x86_64` / `linux-x86_64` / `linux-arm64` / `macos-arm64`，附 `SHA256SUMS`），或本地从源码构建：

```bash
python scripts/build_cli.py

# 编译 PRQL 为指定 SQL 方言（支持 6 项策略与 8 项 --max-* 上限）
moonprql compile -t sql.postgres --strict-duplicate-aliases examples/analytics-suite/01_ecommerce_funnel.prql

# 输出 Anchor CTE 计划与详细血缘 JSON
moonprql plan -t sql.postgres --json examples/analytics-suite/01_ecommerce_funnel.prql
moonprql lineage --detailed --json examples/analytics-suite/03_revenue_join.prql

# 格式化检查与原子原地写回
# （Windows PowerShell：moonprql fmt --check (Get-ChildItem examples/analytics-suite/*.prql).FullName）
moonprql fmt --check examples/analytics-suite/*.prql
moonprql fmt --write query.prql
```

完整参数、退出码（`0` / `1` / `2`）与 `--error-format json` NDJSON 诊断格式见 [`docs/cli.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md)。

---

## 开箱即用示例与 JS SDK

| 产物目录 | 说明 | 本地运行方式 |
|---|---|---|
| [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) | 三目标（`wasm-gc` / `js` / `native`）多方言编译、格式化与 CTE 计划检视 | `cd examples/basic-compile && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) | 三目标静态列血缘与参数依赖审计示例 | `cd examples/lineage-audit && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/analytics-suite`](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) | 5 个多方言分析场景查询（漏斗、留存、归因、递归组织树、集合对账） | `moonprql compile -t sql.sqlite examples/analytics-suite/01_ecommerce_funnel.prql` |
| [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) | 中英双语零后端离线 Web Studio `v2`（[在线体验](https://ykdshaxing.github.io/moonprql/?lang=zh)，含 12 预设、策略/限额、详细血缘导出与 `#s=` 分享） | `python scripts/build_web_studio.py && python -m http.server 8000 -d examples/web-studio` |
| [`js/`](https://github.com/YKDshaxing/moonprql/tree/main/js) | 独立零依赖 JS/TS ESM SDK（含 `index.d.ts`） | `python scripts/build_web_studio.py && node --test js/test/sdk.test.mjs` |

---

## 一键本地验收命令

```bash
# 快速开发验收（三目标单测、C 桥故障注入、CLI、Studio、JS SDK、1,000 例格式化模糊测试）
python scripts/run_acceptance.py --profile quick

# 全量本地验收（增加 10,000 例模糊测试、SQLite+DuckDB 真机 Oracle、prqlc 基准、发布审计与 CLI 打包）
python scripts/run_acceptance.py --profile full --prqlc /path/to/prqlc --engines duckdb

# 严格发布验收（干净 git HEAD + SQLite 数学扩展 + DuckDB + PostgreSQL 失败关闭门禁）
python scripts/run_acceptance.py --profile release --prqlc /path/to/prqlc --engines duckdb,postgres --postgres-dsn "..."
```

对拍使用 `prqlc 0.13.14`（支持 `--prqlc`、`PRQLC_BIN` 或 `PATH`）。详细七维度实测证据见 [`docs/contest-acceptance.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md)，安全与信任边界见 [`SECURITY.md`](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md)。

---

## 开源许可与上游声明

MoonPRQL 采用 Apache-2.0。`v0.3.1` 已核对 **89 文件**的 Mooncakes 源码包、5 文件的原生 CLI 归档、Web Studio 静态站点与 `js/` SDK 目录。所有分发产物均携带仓库 `LICENSE`（11,358 B，纯 LF）和 **19,344 字节**的 `NOTICE`，完整保留 `moonbitlang/core`、`libbacktrace`、`simdutf` 与 `mimalloc` 的归属与许可正文。[LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) · [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL 面向公开的 PRQL 0.13 语言规范构建，参考上游项目 [PRQL/prql](https://github.com/PRQL/prql)（Apache-2.0，固定基线 `0.13.14`）。兼容目标与当前阶段行为详见 [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)。
