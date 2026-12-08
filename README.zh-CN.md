# MoonPRQL（`YKDshaxing/moonprql`）

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**在线体验 Web Studio**](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**mooncakes.io (`YKDshaxing/moonprql@0.1.1`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Release `v0.1.1`**](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)

使用纯 MoonBit（`moonc >= 1.0.0-rc1`）从零实现的 **PRQL**（*Pipelined Relational Query Language*，0.13.x）多方言 SQL 编译器、静态列血缘分析器、规范格式化器、原生 CLI 与零后端 Web Studio。

零外部依赖，完整支持 **`wasm-gc`**、**`js`**、**`native`** 三目标，且三目标编译与血缘输出字节级一致；内置 **210+ 条真实 SQLite 3 双执行差分用例**，与官方 **`prqlc 0.13.14`** 逐行逐列对拍验证语义等价性。

[English README](https://github.com/YKDshaxing/moonprql/blob/main/README.md) · [编译器架构](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [7 大 SQL 方言矩阵](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [列血缘分析](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI 参考手册](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [上游兼容与差异说明](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [变更日志](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## 核心特性

- **完整三段式编译流水线（`PRQL -> PL -> RQ -> SQL`）**：
  - `syntax`：完整 PRQL 0.13 词法/语法解析、UTF-8 字节精准 `Span` 与高亮报错、注释保留的幂等规范格式化（`format`）。
  - `semantic` + `rq`：作用域与 `let` 常量/CTE/自定义函数展开、列帧追踪（`Frame`）、`std.*` 标准库与数据库无关 RQ 中间表示（支持确定性 JSON 序列化）。
  - `sql`：锚点 CTE 自动拆解引擎（`WITH table_0 AS (...), ...`）与 **7 大 SQL 方言**安全转义代码生成：`sql.generic`、`sql.sqlite`、`sql.postgres`、`sql.mysql`、`sql.duckdb`、`sql.clickhouse`、`sql.bigquery`。
- **静态输出列血缘分析（`lineage`）**：自动追踪每个输出列的上游源表/源列、依赖角色（`direct` / `window_context` / `relation_level` / `predicate`）、变换标签（`derived` / `aggregated` / `windowed` / `joined` / `set_op` / `looped` / `s_string_opaque`）以及 `$param` 绑定参数，输出确定性 JSON 血缘图。
- **防御性资源与注入护栏（`ParseLimits` & `CompileLimits`）**：防护超大输入、超深嵌套、直接/间接递归宏（`recursion_detected`）、非递归指数级宏展开（`expansion_steps_exceeded`）、过多 CTE 物化、SQL 标识符注入以及方言敏感字符串转义。
- **双引擎真实执行对拍**：**210 条 `sql.sqlite` 真实 SQLite 3 双执行等价用例**（MoonPRQL vs 官方 `prqlc 0.13.14` 逐行比对），另含 **39 条** 7 方言编译矩阵、**10 条**共同编译期负例与 **8 条**防御性护栏校验。
- **零依赖原生 CLI 与在线双语 Web Studio**：提供支持 `compile` / `parse` / `resolve` / `lineage` / `fmt` / `targets` 的原生可执行文件，以及已上线零后端 **中文 / EN** 交互式工作台 [**ykdshaxing.github.io/moonprql**](https://ykdshaxing.github.io/moonprql/?lang=zh)（源码见 [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio)），支持 `#s=` 分享链接、快捷键与 `.sql`/`.json`/`.svg` 一键导出。

---

## 安装与引入

> 说明：需使用 `moonc >= 1.0.0-rc1`（已在 `moonc v1.0.0-rc1` 与 `v1.0.0-rc2` 上全量验证通过）。

已正式发布至 [mooncakes.io](https://mooncakes.io/docs/YKDshaxing/moonprql)，可直接安装：

```bash
moon add YKDshaxing/moonprql
```

本地源码工作区引入方式可参考 [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) 与 [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit)。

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

- `compile` / `compile_with_options`：端到端 PRQL 编译为 SQL
- `format` / `format_with_limits`：保留注释的幂等 PRQL 格式化
- `parse` / `parse_to_json`：解析 PL AST 与确定性 JSON
- `resolve` / `resolve_to_json`：语义解析与 RQ IR JSON 输出
- `lineage` / `lineage_to_json`：输出列血缘分析与确定性 JSON 图
- `inspect_sql_plan`：查看锚点拆解后的 CTE 阶段、是否递归及完整 SQL

---

## 原生 CLI 使用示例

可直接从 [**GitHub Release `v0.1.1`**](https://github.com/YKDshaxing/moonprql/releases/tag/v0.1.1) 下载四平台零依赖预编译二进制（`windows-x86_64` / `linux-x86_64` / `linux-arm64` / `macos-arm64`，附 `SHA256SUMS`），或从源码本地构建：

```bash
# 本地构建 release 原生 CLI 并执行冒烟测试
python scripts/build_cli.py

# 编译 PRQL 为指定 SQL 方言
moonprql compile -t sql.postgres examples/analytics-suite/01_ecommerce_funnel.prql

# 格式化检查与原子原地写回
moonprql fmt --check examples/analytics-suite/*.prql
moonprql fmt --write query.prql

# 输出确定性 JSON 血缘图 / PL AST / RQ IR
moonprql lineage --json examples/analytics-suite/03_revenue_join.prql
moonprql targets
```

完整参数、退出码（`0` / `1` / `2`）与 `--error-format json` NDJSON 诊断格式见 [`docs/cli.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md)。

---

## 开箱即用示例

| 示例目录 | 说明 | 本地运行方式 |
|---|---|---|
| [`examples/basic-compile`](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) | 三目标（`wasm-gc` / `js` / `native`）多方言编译、格式化与 CTE 计划检视 | `cd examples/basic-compile && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/lineage-audit`](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) | 三目标静态列血缘与参数依赖审计示例 | `cd examples/lineage-audit && moon run --frozen --deny-warn --target wasm-gc .` |
| [`examples/analytics-suite`](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) | 5 个多方言分析场景查询（漏斗、留存、归因、递归组织树、集合对账） | `moonprql compile -t sql.sqlite examples/analytics-suite/01_ecommerce_funnel.prql` |
| [`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) | 已上线中英双语（`中文 / EN`）零后端离线浏览器 PRQL Studio：[在线体验](https://ykdshaxing.github.io/moonprql/?lang=zh)（由 [`pages.yml`](https://github.com/YKDshaxing/moonprql/blob/main/.github/workflows/pages.yml) 自动部署，支持 `#s=` 分享链接与 `.sql`/`.json`/`.svg` 导出） | 在线直达或本地运行 `python scripts/build_web_studio.py && python -m http.server 8000 -d examples/web-studio` |

---

## 可复现本地验证命令

```bash
# 1. 格式、接口与三目标编译测试
moon fmt --check
moon info --frozen
moon check --frozen --deny-warn --target wasm-gc
moon check --frozen --deny-warn --target js
moon check --frozen --deny-warn --target native
moon test --frozen --deny-warn --target wasm-gc
moon test --frozen --deny-warn --target js
moon test --frozen --deny-warn --target native

# 2. 原生 CLI release 构建、可复现打包与解包冒烟验证
python scripts/build_cli.py
python scripts/package_cli.py --verify

# 3. 210+ 条官方 prqlc 0.13.14 + 真实 SQLite 3 双执行差分对拍
python scripts/oracle_diff.py --prqlc /path/to/prqlc

# 4. Web Studio JS ESM 构建与 Node Worker/Graph 测试
python scripts/test_web_studio.py

# 5. Clean-Source moon package + 隔离外部消费者三目标字节一致审计
python scripts/release_audit.py
```

---

## 开源许可与上游声明

本项目以 [Apache-2.0](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) 协议开源。依据 Apache-2.0 第 4(d) 条，[`NOTICE`](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE) 完整保留了上游 `moonbitlang/core`（International Digital Economy Academy 等）及原生运行时/`libbacktrace` 归属声明，并随全部四平台 CLI 归档、Web Studio JS 产物、Mooncakes 源码包及 GitHub Pages 站点一并分发。

MoonPRQL 为基于公开 PRQL 0.13 语言规范独立实现的纯 MoonBit 编译器，致敬上游项目 [PRQL/prql](https://github.com/PRQL/prql)（Apache-2.0）。已知兼容性与设计差异详见 [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)。
