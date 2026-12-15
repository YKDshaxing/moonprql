# MoonPRQL（`YKDshaxing/moonprql`）

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**在线体验 Web Studio**](https://ykdshaxing.github.io/moonprql/?lang=zh)
· [**mooncakes.io (`YKDshaxing/moonprql`)**](https://mooncakes.io/docs/YKDshaxing/moonprql)
· [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases)
· [**Apache-2.0**](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)
· [**NOTICE**](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL 是用 MoonBit 实现的 **PRQL 0.13**（*Pipelined Relational Query Language*）编译工具集。**`v0.2.0`** 版本实现了全部 **13 个 `prqlc 0.13.14` 具象 SQL 目标**及 `sql.any` 通配目标、PRQL 0.13 里程碑 M1–M2C 核心语言与标准库能力（`type` 声明、模块 `import`、链式偏应用与高阶类型检查、RFC 4180 CSV/JSON `from_text`、`std.read_*`、`std.math.*`、嵌套排名依赖与可选严格策略 `SemanticPolicy`/`SqlPolicy`）、静态列级血缘、保留注释的格式化器、四平台原生 CLI 与零后端双语 Web Studio。

MoonBit 库无额外 Mooncakes 包依赖。`v0.2.0` 通过 **198 项 `wasm-gc`**、**202 项 `js`**、**198 项 `native`** 单测（`--frozen --deny-warn`），以及 **532 项 Oracle 对拍与护栏检查**。[兼容性与验证说明](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)

[English README](https://github.com/YKDshaxing/moonprql/blob/main/README.md) · [编译器架构](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [13 大 SQL 方言矩阵](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [列血缘分析](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [CLI 参考手册](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [上游兼容与差异说明](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) · [变更日志](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md)

---

## 核心特性

- **三段式编译流水线（`PRQL -> PL -> RQ -> SQL`）**：
  - `syntax`：支持公历日期/时间/时区校验的词法器、`type`/`import`/注解/范围/元组语法解析、UTF-8 字节精准 `Span` 高亮报错，以及保留注释的幂等规范格式化（`format`）。
  - `semantic` + `rq`：作用域与模块 `import`（转发导出、前向导入、`std.*`）、`let` 常量/CTE/函数展开（支持链式位置/命名偏应用与高阶函数类型校验）、`from_text`（CSV/JSON）、`std.read_*`、`std.math.*`、可选 `SemanticPolicy` 严格策略与数据库无关 RQ 中间表示。
  - `sql`：锚点 CTE 自动拆解引擎（`WITH table_0 AS (...), ...` 与 `_mp_expr_*` 开放通配符隔离）、可选 `SqlPolicy`（`SqliteProfile`、`IntersectMode`、`reject_format_specifiers`）以及全部 **13 个具象 `prqlc 0.13.14` SQL 目标**安全转义代码生成：`sql.generic`、`sql.sqlite`、`sql.postgres`、`sql.mysql`、`sql.duckdb`、`sql.clickhouse`、`sql.bigquery`、`sql.ansi`、`sql.mssql`、`sql.snowflake`、`sql.redshift`、`sql.glaredb`、`sql.oracle`（外加 `sql.any` 通配目标）。
- **静态输出列血缘分析（`lineage`）**：静态追踪已知输出列的上游源表/源列、依赖角色（`direct` / `window_context` / `relation_level` / `predicate`）、变换标签（`derived` / `aggregated` / `windowed` / `joined` / `set_op` / `looped` / `s_string_opaque`）以及 `$param` 绑定参数，并显式标记未知通配符与不透明 `s"..."` 片段，输出确定性 JSON 血缘图。
- **防御性资源与转义护栏（`ParseLimits` & `CompileLimits`）**：对源码大小、嵌套深度、直接/间接递归宏（`recursion_detected`）、指数级宏展开（`expansion_steps_exceeded`）与 CTE 物化数量设置资源上限，并提供按方言区分的标识符引用、强转类型白名单校验与字符串转义。
- **双引擎真实执行与兼容验证**在 SQLite 3 中比对 MoonPRQL 和官方 `prqlc 0.13.14` 的 **328 条双执行用例**（含预期运行时溢出核验），另含 **104 条** 13 方言编译或诊断用例、**63 条**共同编译期负例与 **37 条**护栏校验（共 **532 条**）。
- **零依赖原生 CLI 与双语 Web Studio**：提供支持 `compile` / `parse` / `resolve` / `lineage` / `fmt` / `targets` 的原生可执行文件；[`examples/web-studio`](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) 源码中的零后端 **中文 / EN** 浏览器工作台支持全部 13 个具象 SQL 方言（含 `sql.any` 自动目标选择）、`#s=` 分享链接、快捷键与 `.sql`/`.json`/`.svg` 导出（[在线体验](https://ykdshaxing.github.io/moonprql/?lang=zh) 的实际功能以已部署的 Pages 版本为准）。

---

## 安装与引入

> 说明：需使用 `moonc >= 1.0.0-rc1`（已有 `moonc v1.0.0-rc1` 与 `v1.0.0-rc2` 验证记录）。

以下命令安装 Mooncakes 最新已发布版本（[Mooncakes 包页面](https://mooncakes.io/docs/YKDshaxing/moonprql)）：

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

- `compile` / `compile_with_options` / `compile_with_policy`：端到端 PRQL 编译为 SQL（支持可选 `SemanticPolicy` / `SqlPolicy`）
- `format` / `format_with_limits`：保留注释的幂等 PRQL 格式化
- `parse` / `parse_to_json`：解析 PL AST 与确定性 JSON
- `resolve` / `resolve_with_options` / `resolve_to_json`：语义解析与 RQ IR JSON 输出
- `lineage` / `lineage_to_json`：输出列血缘分析与确定性 JSON 图
- `inspect_sql_plan` / `inspect_sql_plan_with_policy`：查看锚点拆解后的 CTE 阶段、是否递归及完整 SQL

---

## 原生 CLI 使用示例

可从 [**GitHub Releases**](https://github.com/YKDshaxing/moonprql/releases) 获取各正式版本 tag 发布的四平台预编译归档（`windows-x86_64` / `linux-x86_64` / `linux-arm64` / `macos-arm64`，附 `SHA256SUMS`），或从源码本地构建：

```bash
# 本地构建 release 原生 CLI 并执行冒烟测试
python scripts/build_cli.py

# 编译 PRQL 为指定 SQL 方言
moonprql compile -t sql.postgres examples/analytics-suite/01_ecommerce_funnel.prql

# 格式化检查与原子原地写回
# （通配符由 Bash/zsh 展开，`fmt --check` 支持一次传入多个文件；
#  Windows PowerShell 会把 `*.prql` 原样传给程序，应改用：
#  moonprql fmt --check (Get-ChildItem examples/analytics-suite/*.prql).FullName）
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

# 3. SQLite 3 双执行及编译期兼容验证
python scripts/oracle_diff.py --prqlc /path/to/prqlc

# 4. Web Studio JS ESM 构建与 Node Worker/Graph 测试
python scripts/test_web_studio.py

# 5. Clean-Source moon package + 隔离外部消费者三目标字节一致审计
python scripts/release_audit.py
```

对拍使用 `prqlc 0.13.14`。可以用环境变量 `PRQLC_BIN` 指定路径。两者均未设置时，脚本从 `PATH` 查找。显式配置的路径无效时直接报错。

---

## 开源许可与上游声明

MoonPRQL 采用 Apache-2.0。`v0.2.0` 已核对 **59 文件**的 Mooncakes 源码包、5 文件的原生 CLI 归档和 Web Studio 静态站点。三类产物均携带仓库的 `LICENSE` 和 **19,344 字节**的 `NOTICE`，其中记录 `moonbitlang/core`、`libbacktrace`、`simdutf` 和 `mimalloc` 的归属与许可条款。Web Studio 的 JS 产物也包含归属头部说明。[LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) · [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)

MoonPRQL 面向公开的 PRQL 0.13 语言规范构建，参考上游项目 [PRQL/prql](https://github.com/PRQL/prql)（Apache-2.0，固定基线 `0.13.14`）。兼容目标与当前阶段行为详见 [`docs/upstream.md`](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)。
