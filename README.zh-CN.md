# MoonPRQL

[![CI](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/actions/workflows/ci.yml)
[![Release](https://github.com/YKDshaxing/moonprql/actions/workflows/release.yml/badge.svg)](https://github.com/YKDshaxing/moonprql/releases)
[![Web Studio](https://github.com/YKDshaxing/moonprql/actions/workflows/pages.yml/badge.svg)](https://ykdshaxing.github.io/moonprql/)

[**在线体验**](https://ykdshaxing.github.io/moonprql/?lang=zh) · [Mooncakes](https://mooncakes.io/docs/YKDshaxing/moonprql) · [下载 CLI](https://github.com/YKDshaxing/moonprql/releases) · [文档](https://github.com/YKDshaxing/moonprql/tree/main/docs) · [English](https://github.com/YKDshaxing/moonprql/blob/main/README.md)

MoonPRQL 是用 MoonBit 独立实现的 PRQL 编译器和静态列级血缘分析工具。同一份查询可以生成 **13 种 SQL 方言**，无需连接数据库就能追踪输出列的来源。

[![Web Studio 并排展示多表关联与自连接预设及生成的 PostgreSQL 查询](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-overview-zh.png)](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-overview-zh.png)

## 30 秒看懂 MoonPRQL

PRQL 是一种用管道组织查询步骤的关系查询语言。你可以按处理数据的顺序写下每一步。

只统计工资高于 5,000 的员工，哪些部门的平均工资排在前十？[在 Web Studio 中打开这条查询](https://ykdshaxing.github.io/moonprql/#s=eyJ2IjoxLCJxIjoiZnJvbSBlbXBsb3llZXNcbmZpbHRlciBzYWxhcnkgPiA1MDAwXG5ncm91cCBkZXBhcnRtZW50IChcbiAgYWdncmVnYXRlIHsgYXZnX3NhbGFyeSA9IGF2ZXJhZ2Ugc2FsYXJ5IH1cbilcbnNvcnQgey1hdmdfc2FsYXJ5fVxudGFrZSAxMCIsImQiOiJzcWwucG9zdGdyZXMiLCJjIjowLCJzIjowLCJ0IjoiY29tcGlsZXIiLCJsIjoiemgifQ)，即可查看生成的 PostgreSQL 语句。

```prql
from employees
filter salary > 5000
group department (
  aggregate { avg_salary = average salary }
)
sort {-avg_salary}
take 10
```

关闭「签名注释」后，MoonPRQL 会生成下面的 PostgreSQL 查询。

```sql
SELECT
  department,
  AVG(salary) AS avg_salary
FROM
  employees
WHERE
  salary > 5000
GROUP BY
  department
ORDER BY
  avg_salary DESC
LIMIT 10
```

切换到 **SQL Server**（`sql.mssql`），同一行 `take 10` 会让查询以 `SELECT TOP (10)` 开头，末尾的 `LIMIT 10` 随之消失。

## `avg_salary` 从哪里来？

[打开列级血缘视图](https://ykdshaxing.github.io/moonprql/#s=eyJ2IjoxLCJxIjoiZnJvbSBlbXBsb3llZXNcbmZpbHRlciBzYWxhcnkgPiA1MDAwXG5ncm91cCBkZXBhcnRtZW50IChcbiAgYWdncmVnYXRlIHsgYXZnX3NhbGFyeSA9IGF2ZXJhZ2Ugc2FsYXJ5IH1cbilcbnNvcnQgey1hdmdfc2FsYXJ5fVxudGFrZSAxMCIsImQiOiJzcWwucG9zdGdyZXMiLCJjIjowLCJzIjowLCJ0IjoibGluZWFnZSIsImwiOiJ6aCJ9)，在输出列清单中选择 **avg_salary**。血缘分析与 SQL 生成共用同一份关系查询中间表示，无需读取表数据或查询数据库目录。

[![列级血缘图展示 employees.salary 经聚合生成 avg_salary 的过程](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-lineage-zh.png)](https://raw.githubusercontent.com/YKDshaxing/moonprql/main/docs/assets/studio-lineage-zh.png)

| 输出列 | 值的来源 | 变换 |
|---|---|---|
| `department` | `employees.department` | 直接引用 |
| `avg_salary` | `employees.salary` | 求平均值（`aggregated`） |

**哪些行参与了计算？** SDK 的 `lineage(src)` 还在 `predicate_sources` 中单独列出这两列。`salary` 决定哪些行通过过滤，`department` 决定每行计入哪个部门的平均值。两个输出列的 `is_opaque` 和 `is_incomplete` 均为 `false`。

[详细血缘](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md)还会列出 `std.read_*` 的文件来源，以及 `rank`、`rank_dense` 用到的嵌套窗口执行依赖。依赖图会区分直接取值、谓词和窗口上下文（如分区键与排序键）。

### 进阶示例

- [电商漏斗分析](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/01_ecommerce_funnel.prql)用条件聚合计算各渠道的支付率和净收入。
- [用户活跃与消费](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/02_cohort_retention.prql)先用窗口函数计算每位用户的累计消费，再筛选购买事件。
- [部门收入归因](https://github.com/YKDshaxing/moonprql/blob/main/examples/analytics-suite/03_revenue_join.prql)将已支付订单与员工关联，再通过左连接保留没有已支付订单的部门。

## 快速上手

编译器由 MoonBit 独立实现，核心库没有额外的 Mooncakes 依赖。你可以把它嵌入应用、接入 CI，也可以离线分析查询。当前源码为 **v0.4.0 候选版**，已发布的版本以 [Mooncakes](https://mooncakes.io/docs/YKDshaxing/moonprql) 和 [GitHub Releases](https://github.com/YKDshaxing/moonprql/releases) 为准。

### MoonBit

使用 `moonc >= 1.0.0-rc3`，在 MoonBit 模块中添加已发布的包。

```bash
moon add YKDshaxing/moonprql
```

在可执行包的 `moon.pkg` 中引入这两个包。

```moonbit
import {
  "YKDshaxing/moonprql",
  "YKDshaxing/moonprql/sql",
}

pkgtype(kind: "executable")
```

将下面的代码保存为 `main.mbt`，在包目录执行 `moon run --target wasm-gc .`。也可以把目标换成 `js` 或 `native`。

```moonbit
fn main {
  let src = "from employees | select { department, salary } | take 10"
  let opts = @sql.CompileOptions::for_dialect(@sql.Dialect::Postgres)
  match @moonprql.compile_with_options(src, opts) {
    Ok(sql) => println(sql)
    Err(err) => println(err.render(src))
  }
}
```

要直接试用当前源码，可进入 [basic-compile](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) 或 [lineage-audit](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) 目录执行 `moon run --frozen --deny-warn --target wasm-gc .`。两个示例都通过 `moon.work` 引用本地库。

### 原生 CLI

从[发布页](https://github.com/YKDshaxing/moonprql/releases)下载对应平台的 CLI，用 `SHA256SUMS` 校验。支持 `windows-x86_64`、`linux-x86_64`、`linux-arm64` 和 `macos-arm64`。也可运行 `python scripts/build_cli.py` 从源码构建。将解压目录或 `_build/cli-stage` 加入 `PATH`。

在仓库根目录运行以下命令。前两条从标准输入读取查询。

```bash
echo 'from employees | take 10' | moonprql compile -t sql.postgres
echo 'from employees | take 10' | moonprql plan -t sql.postgres --json

moonprql compile -t sql.postgres --strict-duplicate-aliases examples/analytics-suite/01_ecommerce_funnel.prql
moonprql lineage --detailed --json examples/analytics-suite/03_revenue_join.prql
moonprql fmt --check examples/analytics-suite/01_ecommerce_funnel.prql
moonprql targets
```

`moonprql fmt --write query.prql` 会原子替换原文件。[CLI 手册](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md)说明了 `parse`、`resolve`、策略选项、8 项 `--max-*` 上限、退出码和 NDJSON 诊断（`--error-format json`）。

**覆盖已有列时，请先确认输入列。** 例如，表 `t(id, price)` 中的 `price` 为 7。未提供表结构时，`from t | derive {price = 100}` 可能生成 `SELECT *, 100 AS price`。SQLite 外层查询按列名读取时可能仍得到 **7**。若只需这两列，可改用 `from t | select {id, price = 100}`。

要保留其他列，请给 v0.4.0 的 CLI 提供完整的 `--schema-json`，或在 MoonBit 中使用 `compile_with_schema`。对 `compile` 和 `plan` 启用 `--strict-open-outputs` 可拒绝部分无法证明列名唯一的输出。该选项默认关闭，无法推断未知列。SDK 和 Studio 暂未提供这两项设置，建议显式列出输出列。

### Web Studio 与 JavaScript / TypeScript

下面的命令会同时构建浏览器应用和 SDK，再启动本地服务。用浏览器访问本机的 8080 端口即可打开 Studio。双语 Studio 在 Web Worker 中运行编译器，加载本地资源即可离线工作，无需后端。可以载入 12 个预设、比较方言、查看 CTE，或导出 SQL、SVG 和 JSON。

```bash
python scripts/build_web_studio.py
python -m http.server -d examples/web-studio --bind 127.0.0.1 8080
```

使用 Node.js 20+ 时，将下例保存为仓库根目录下的 `demo.mjs`，构建后执行 `node demo.mjs`。[SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) 附带 TypeScript 类型声明，运行时没有 npm 依赖。

```js
import { compile, lineage } from "./js/index.mjs";

const src = `from employees
filter salary > 5000
group department (
  aggregate { avg_salary = average salary }
)
sort {-avg_salary}
take 10`;

console.log(compile(src, { target: "sql.postgres", signature_comment: false }));
console.log(lineage(src).columns);
```

## SQL 方言

| 目标 | 选择参数 |
|---|---|
| Generic · ANSI | `sql.generic` · `sql.ansi` |
| SQLite · DuckDB | `sql.sqlite` · `sql.duckdb` |
| PostgreSQL · MySQL | `sql.postgres` · `sql.mysql` |
| Microsoft SQL Server · Oracle | `sql.mssql` · `sql.oracle` |
| ClickHouse · GlareDB | `sql.clickhouse` · `sql.glaredb` |
| BigQuery · Snowflake · Redshift | `sql.bigquery` · `sql.snowflake` · `sql.redshift` |

`sql.any` 是目标选择器。CLI 和 Studio 选用它时会沿用查询头里的 `prql target:...`，没有指定具体方言时回退到 `sql.generic`。

[方言矩阵](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md)覆盖 13 个目标的代码生成与诊断。例如，过滤窗口计算结果时，DuckDB 可以用 `QUALIFY`，SQLite 则需要公用表表达式（CTE）。真实数据库执行验证覆盖 **SQLite、DuckDB 和 PostgreSQL**。

## 编译器架构

解析器生成 PL 语法树。格式化器直接读取这棵树，保留注释，重复格式化得到相同结果。语义分析器解析名称、展开函数，生成与数据库无关的关系查询（RQ）。SQL 规划和血缘分析分别读取 RQ。

```mermaid
flowchart TD
    A[PRQL] --> B[Lexer and parser]
    B --> C[PL AST]
    C --> D[Semantic resolution]
    C --> F[Formatter]
    D --> E[RQ IR]
    E --> G[CTE planning]
    G --> H[SQL generation]
    E --> I[Static lineage]
```

可以用 [MoonBit API](https://github.com/YKDshaxing/moonprql/blob/main/pkg.generated.mbti) 逐步查看编译结果。`inspect_sql_plan` 展示编译器划分的 CTE、递归标记和最终 SQL。物理执行计划由数据库优化器决定。

| 用途 | MoonBit | JS / TS |
|---|---|---|
| 解析与语义分析 | `parse`, `resolve` | `parse`, `resolve` |
| 幂等格式化 | `format` | `format` |
| 生成 SQL | `compile`, `compile_with_policy` | `compile`, `compileAllDialects` |
| 追踪依赖 | `lineage`, `lineage_detailed` | `lineage(src, { detailed: true })` |
| 查看 CTE | `inspect_sql_plan` | `inspectPlan` |

需要多次分析时，可将 `resolve` 返回的查询直接传给 `compile_query`、`lineage_query` 或 `inspect_query_plan`。SDK 可通过 `info()` 查询版本和目标方言，编译错误以 `MoonprqlError` 抛出。

## 工程验证与性能

**v0.4.0 候选版**使用 [锁定的 rc3 工具链](https://github.com/YKDshaxing/moonprql/blob/main/scripts/toolchain-lock.json)。下列数据分别来自此前的候选版和正式版。

**v0.3.1 本地验证**（Windows，`moonc 1.0.0-rc1`）通过了 `wasm-gc` 290 项、`js` 295 项、`native` 290 项测试，Web Studio 和 JS SDK 各通过 5 项。

v0.3.1 候选的分阶段验证共覆盖 **698 项 Oracle 主案例**，其中 462 项为双编译器数据库执行对拍。详见[交付证据与申报数据校订](https://github.com/YKDshaxing/moonprql/blob/main/docs/verification-0.3.1.md)。

[v0.3.0 验收报告](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md)记录了以 `prqlc 0.13.14` 为基线的 **696 项检查**。双编译器对拍在同一数据库上执行两份 SQL 并比较结果。独立断言则直接将 MoonPRQL 的执行结果与预期值比较。

| v0.3.0 | 验证范围 |
|---|---|
| SQLite 3 | 328 项基础对拍 + 22 项数学扩展对拍 |
| DuckDB 2.0.1 | 56 项对拍 + 8 项独立断言 |
| PostgreSQL 16.16 / 17.12 | 56 项对拍 + 8 项独立断言 |
| 方言矩阵 | 85 项双编译器比较 + 22 项有记录的跳过 |
| 诊断与资源限制 | 63 项共同拒绝用例 + 48 项防护检查 |

v0.3.0 还验证了 10,000 例格式化模糊测试。Windows 上运行了 87 例 CLI 测试和 15 例 C 文件 I/O 故障注入测试，POSIX 上分别为 88 例和 16 例。

### 性能基准

[v0.3.0 性能报告](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md)在 Windows 11 上测试了 6 条查询。下表列出各查询耗时中位数的范围。CLI 计入进程启动时间，SDK 在已预热的 Node.js 进程中运行。

| 操作 | 耗时中位数范围 |
|---|---:|
| MoonPRQL CLI 编译到 PostgreSQL | 19.13–20.68 ms |
| `prqlc 0.13.14` CLI 编译到 PostgreSQL | 43.01–47.53 ms |
| JS SDK 编译到 PostgreSQL | 0.49–0.85 ms |
| JS SDK 检查全部 13 个目标 | 1.01–2.72 ms |

### 复现验证

在 Git 仓库根目录运行快速验收。请先安装 Python、Node.js 20+，并确认 MoonBit 工具链可以构建原生程序。

```bash
python scripts/run_acceptance.py --profile quick
```

<details>
<summary>全量验收与发布检查</summary>

将 `prqlc 0.13.14` 加入 `PATH` 或设置 `PRQLC_BIN`。在 Python 虚拟环境中安装[数据库验证依赖](https://github.com/YKDshaxing/moonprql/blob/main/scripts/requirements-acceptance.txt)，再运行包含 SQLite 和 DuckDB 的全量验收。

```bash
python -m pip install -r scripts/requirements-acceptance.txt
python scripts/run_acceptance.py --profile full --engines duckdb
```

发布检查还要求 Git 工作区干净、SQLite 支持数学函数，并能连接 PostgreSQL。请通过环境变量 `MOONPRQL_POSTGRES_DSN` 提供连接信息。

```bash
python scripts/run_acceptance.py --profile release --engines duckdb,postgres
```

</details>

## 兼容性与限制

- **语言范围**　已实现 PRQL 0.13 的 M1–M2C 里程碑，涵盖管道、模块、函数、窗口、集合运算和递归查询。与[上游的差异](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)包括对 `1quarter` 时间间隔的扩展支持，`prqlc 0.13.14` 会拒绝这种写法。
- **分析边界**　开放通配符可能留下未知列，原生 SQL 片段（`s"..."`）可能隐藏依赖。可以检查完整性和不透明标记，但仅靠这些标记无法检出所有内嵌 SQL。
- **执行边界**　Studio 和 CLI 只生成 SQL，不执行查询。仅嵌入可信 SQL，通过数据库驱动绑定参数。详细血缘的 `FileSourceInfo` 默认对 URI 凭据脱敏。生成的 SQL、语法树、RQ 和 Studio 分享链接仍可能含有敏感信息。
- **配置**　通过 `SemanticPolicy` 和 `SqlPolicy` 控制重复别名、SQLite 扩展等行为。`ParseLimits` 和 `CompileLimits` 限制输入规模、展开和输出。默认值见[安全说明](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md)。

## 文档导航

| 主题 | 资料 |
|---|---|
| 编译器 | [架构](https://github.com/YKDshaxing/moonprql/blob/main/docs/architecture.md) · [方言](https://github.com/YKDshaxing/moonprql/blob/main/docs/dialects.md) · [血缘](https://github.com/YKDshaxing/moonprql/blob/main/docs/lineage.md) · [上游兼容性](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md) |
| 集成 | [MoonBit](https://github.com/YKDshaxing/moonprql/blob/main/moonprql.mbt) · [CLI](https://github.com/YKDshaxing/moonprql/blob/main/docs/cli.md) · [Web Studio](https://github.com/YKDshaxing/moonprql/tree/main/examples/web-studio) · [JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/js/README.md) |
| 示例 | [编译](https://github.com/YKDshaxing/moonprql/tree/main/examples/basic-compile) · [血缘审计](https://github.com/YKDshaxing/moonprql/tree/main/examples/lineage-audit) · [分析查询](https://github.com/YKDshaxing/moonprql/tree/main/examples/analytics-suite) |
| v0.3.0 | [验收报告](https://github.com/YKDshaxing/moonprql/blob/main/docs/contest-acceptance.md) · [性能基准](https://github.com/YKDshaxing/moonprql/blob/main/docs/benchmarks.md) · [发布记录](https://github.com/YKDshaxing/moonprql/blob/main/docs/release-0.3.0.md) |
| 维护 | [安全说明](https://github.com/YKDshaxing/moonprql/blob/main/SECURITY.md) · [更新日志](https://github.com/YKDshaxing/moonprql/blob/main/CHANGELOG.md) · [发布审计](https://github.com/YKDshaxing/moonprql/blob/main/scripts/release_audit.py) |

## 开源许可与上游归属

MoonPRQL 采用 [Apache-2.0](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE) 许可证。项目用 MoonBit 独立实现，以公开的 PRQL 0.13 规范和 [PRQL/prql](https://github.com/PRQL/prql)（Apache-2.0，基线 `0.13.14`）为[行为参考](https://github.com/YKDshaxing/moonprql/blob/main/docs/upstream.md)。编译器运行时无需 Rust 版 `prqlc`。

分发检查覆盖 [Mooncakes 源码包](https://github.com/YKDshaxing/moonprql/blob/main/scripts/release_audit.py)（v0.3.1 共 93 个文件）、[原生 CLI 归档](https://github.com/YKDshaxing/moonprql/blob/main/scripts/package_cli.py)（每份 5 个文件）、[Web Studio 和 JS SDK](https://github.com/YKDshaxing/moonprql/blob/main/scripts/build_web_studio.py)。各分发产物均须携带仓库的 [LICENSE](https://github.com/YKDshaxing/moonprql/blob/main/LICENSE)（11,358 字节）与 [NOTICE](https://github.com/YKDshaxing/moonprql/blob/main/NOTICE)（19,581 字节），均使用 LF 换行，保留 MoonBit 工具链涉及的 `moonbitlang/core`、`libbacktrace`、`simdutf` 和 `mimalloc` 的归属与许可条款。
