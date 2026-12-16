## MoonPRQL 项目申报书

**基本信息**

- 项目名称：MoonPRQL：PRQL 0.13 多方言 SQL 编译器、静态列级血缘分析器与多端工具链
- 参赛者：YKDshaxing
- 联系方式：19508087860
- GitHub 仓库链接：https://github.com/YKDshaxing/moonprql
- Mooncakes 包链接：https://mooncakes.io/docs/YKDshaxing/moonprql
- 在线演示链接：https://ykdshaxing.github.io/moonprql/
- 项目方向：语言与开发工具 / 关系查询编译器与静态列级血缘分析
- 是否为移植项目：否

**项目简介**

MoonPRQL 是用 MoonBit（`moonc >= 1.0.0-rc1`）从零独立实现的 **PRQL 0.13**（*Pipelined Relational Query Language*）多方言 SQL 编译器与工程工具链，面向需要在 MoonBit 应用、数据治理流水线、命令行工具链、Node.js/TypeScript 应用及浏览器离线环境中编译、格式化和审计分析型查询的开发者，提供零外部 Mooncakes 依赖的三目标库（`wasm-gc` / `js` / `native`）、无数据库连接静态列级与执行依赖血缘分析器、保留注释的幂等规范格式化器、四平台原生 CLI、双语零后端 Web Studio 及零依赖 JS/TS SDK。项目以 PRQL 官方文档、`PRQL/prql@0.13.14` 语法与标准库定义以及 `prqlc 0.13.14` 可观测行为为参考基线，**不将任何标准必需语义列为永久排除项**；当前 `v0.3.0` 候选版本已完成 PRQL 0.13 核心语言与标准库里程碑 M1–M2C 全部 **13 个具象 SQL 目标 + `sql.any`**、SQLite 3 + DuckDB + PostgreSQL 三数据库真机对拍、10,000 例格式化幂等模糊测试、原生 CLI 对比 `prqlc 0.13.14` 性能基准及一键失败关闭验收闭环。

**核心功能范围**

- **完整三段式编译管线与模块化内核（`PRQL -> PL AST -> RQ IR -> SQL`）**：
  - `syntax`：支持公历日期（`0000..9999`）/时间/时区偏移校验的词法器、Pratt 与管道解析器（覆盖 `type` 声明、模块 `import`、注解、范围、元组、多进制整数字面量）、UTF-8 字节精准 `Span` 高亮诊断、双层表达式深度与非递归 AST 高度防爆守卫，以及保留行/文档注释的幂等格式化器；
  - `semantic`（9 个职责拆分同包模块）与 `rq`：完整支持作用域与模块 `import`（转发导出、前向导入、`std.*`）、`let` 标量/关系/函数展开与链式位置/命名偏应用、高阶函数与结构化元组类型校验、RFC 4180 CSV 与 JSON `from_text`、`std.read_csv`/`std.read_parquet`/`std.read_json`、`std.math.*`、`std.text.*`、`std.date.to_text`、`prql version:...` 语义化版本校验、可选严格语义策略 `SemanticPolicy`（`strict_duplicate_aliases`、`strict_return_types`、`first_last_explicit_frames`）及确定性 RQ IR JSON 序列化；
  - `sql`（Anchor 规划器 10 模块 + 表达式与方言后端 10 模块）：Anchor-Split CTE 规划器（含 `_mp_expr_*` 开放通配符隔离、嵌套 `rank`/`rank_dense` 执行依赖保留、组后排序清理、`WITH RECURSIVE` 递归 `loop` 与多集合 `append`/`remove`/`intersect` 规划）、可选 `SqlPolicy`（`SqliteProfile`、`IntersectMode`、`reject_format_specifiers`）以及全部 **13 个具象 `prqlc 0.13.14` SQL 目标**（`sql.generic`、`sql.sqlite`、`sql.postgres`、`sql.mysql`、`sql.duckdb`、`sql.clickhouse`、`sql.bigquery`、`sql.ansi`、`sql.mssql`、`sql.snowflake`、`sql.redshift`、`sql.glaredb`、`sql.oracle`）与 `sql.any` 目标选择器的安全转义代码生成和 `inspect_sql_plan` CTE 计划检视；
- **无数据库连接静态列级血缘与纯增量详细血缘（`lineage` + `rq/analysis.mbt`）**：
  - 基础 `QueryLineage`（`lineage` / `lineage_with_options` / `lineage_to_json`）输出确定性 JSON 血缘图，追踪源表、输出列依赖角色（`direct`/`window_context`/`relation_level`/`predicate`）、变换标签、`predicate_sources` 与 `$param`，并显式标记未知通配符与不透明 `s"..."`；
  - 纯增量 `DetailedLineage`（`lineage_detailed*` / `inspect_query_dependencies`，不破坏任何既有 `pub(all)` 枚举或结构体）额外输出经严格校验的文件表来源 `FileSourceInfo`（默认对 URI 用户凭据、百分号编码查询参数名及 AWS/GCS/Azure/阿里云 OSS/腾讯云 COS 签名 URL 凭据脱敏，区分“来源已知、列未知、非不透明”）以及与 SQL CTE 物化完全对齐的存活 `rank`/`rank_dense` 嵌套窗口执行依赖 `ExecutionDependency`（覆盖跨 `let` 内联/物化 CTE、`SetOp` 双分支与 `Loop` 关系）；
- **多端统一接口（MoonBit 三目标库、四平台原生 CLI、Web Studio `v2`、零依赖 `js/` SDK）**：
  - **原生 CLI（`moonprql`）**：支持 `compile`、`plan [--json]`、`parse`、`resolve`、`lineage [--detailed] [--json]`、`fmt [--check|--write]`、`targets`、`version`、`help`，完整开放 6 项策略 flag、8 项 `--max-*` 资源上限（`--max-source-bytes` 严格对齐 C 桥 `1 MiB` 写回安全边界）、单行 NDJSON 诊断与不适用选项顺序无关 `EXIT_USAGE=2` 拒绝；`fmt --write` 经 `cmd/moonprql/io_bridge.c` 实现同目录临时文件、权限保留、乐观并发快照核验与原子重命名（Windows 15 项 + Linux POSIX 16 项真实故障注入全部通过）；
  - **离线双语 Web Studio `v2`（`cmd/studio` + `examples/web-studio`）**：保留 4 个旧版 ESM 导出并新增 `studio_*_v2` 严格 JSON 选项入口，内置 12 个教学与 M2C 特性预设、全部 13 方言对照、策略与 8 项限额面板、详细血缘 SVG/JSON 预览与一致导出、向后兼容 `v1` 且严格校验 `v2` 的 `#s=` 分享链接及页面可见 `Apache-2.0 · NOTICE` 合规页脚；
  - **独立零依赖 `js/` SDK**：提供 `js/{package.json,index.mjs,index.d.ts,test/sdk.test.mjs}`，面向 Node.js 与前端工程暴露 `info`、`compile`、`compileAllDialects`、`parse`、`resolve`、`format`、`lineage`、`inspectPlan` 与 `MoonprqlError`，序列化前严格校验键白名单、类型、accessor 与已撤销 `Proxy`，且经 `.moonignore` 与 `release_audit.py` 确保绝不混入 Mooncakes 源码包；
- **七维度工程实测与自动化验收闭环（`scripts/run_acceptance.py`）**：
  - **三目标单测与确定性**：`wasm-gc` **207/207**、`js` **212/212**、`native` **207/207**（`--frozen --deny-warn`），隔离外部消费者三目标输出 **14,734 字节逐字节一致**；纯同包模块化拆分通过 **719/719** 语料逐字节回归；
  - **三数据库真机 Oracle 对拍**：与官方 `prqlc 0.13.14` 联合验证 **SQLite 3 双执行 328/328** + **WSL SQLite 3.45.1 数学扩展 22/22** + **DuckDB 2.0.1 真机 64/64**（含临时 CSV/JSON/Parquet 文件读取与 `quarter`）+ **本机 PostgreSQL 17.12 真机 64/64**（CI 配置 `postgres:16-alpine` 服务）+ **13 方言编译/诊断矩阵 107/107** + **共同负例 63/63** + **48 项基线护栏**（合计 **696 项**）；云/商业方言仅诚实标注编译矩阵验证，不虚报真机执行；
  - **格式化模糊测试、原生 CLI 红队与实测性能基准**：`scripts/fuzz_format.py` 通过 **10,000/10,000** 确定性模糊用例（其中 **8,680** 例全编译至逐字节一致 SQL，**1,320** 例一致诊断，50 例原生 CLI 抽检零漂移）；原生 CLI 集成与红队通过 **87/87**；`scripts/benchmark.py` 实测原生 CLI 冷启动中位数 **18.82–25.95 ms**，较官方 Rust `prqlc 0.13.14`（**48.31–75.25 ms**）快 **2.5×–3.9×**，进程内 JS ESM 单方言编译 **0.45–0.78 ms**、13 方言全量编译 **0.89–2.34 ms**；
  - **供应链与发布门禁**：锁哈希工具链安装器（`scripts/toolchain-lock.json`）、跨 CI/Release/Pages 复用的验证工作流（`verify-reusable.yml`）、仅暂存不自动发布的受审发布守卫（`scripts/publish_release.py`）与安全策略（`SECURITY.md`）。

**移植或参考说明**

- 参考项目名称：PRQL（参考编译器 `prqlc`，基线标签 `0.13.14`）
- 参考项目链接：https://github.com/PRQL/prql
- 参考项目许可证：Apache License 2.0
- 本项目许可证：Apache License 2.0

与参考项目及生态现有项目相比，本项目做了以下重新设计、生态差异化定位与合规交付安排：

- **纯 MoonBit 独立架构与三目标零依赖嵌入**：全部编译器核心与工具链采用纯 MoonBit 独立编写（零外部 Mooncakes 依赖，未复制或链接上游 Rust 源码），可直接原生编译嵌入 `wasm-gc`、`js` 与 `native` 三目标；
- **与 MoonBit 生态现有 SQL/数据项目上下游互补**：不同于 SQL 解析/转译库（`bobzhang/sqlglot`、`moonbit-community/sqlparser`）、编程式 SQL 构造器（`ash1day/sql`、`jaredzhou/queryx`）、内存文本查询（`haol-05/moonloom`）及数据库驱动（`moonbitstack/moonsqls`），MoonPRQL 专注于高阶声明式管道查询语言 PRQL 0.13 的前端编译、Anchor CTE 自动拆解、多方言安全下沉、离线列级与执行依赖血缘分析、保留注释的幂等格式化与资源受控防爆护栏，其输出可直接交由生态驱动或下游 SQL 引擎执行；
- **核心边界语义严格对齐与透明记录**：所有 `v0.1.2` 申报阶段列出的 PRQL 0.13 能力（A 空集 `sum`/窗口帧、B 嵌套 `rank` 与组后清排、C 开放通配符分区 `take` 与 `_mp_expr_*` 隔离、D 作用域与 `main`、E 默认重复别名与可选严格模式、F CSV/JSON `from_text` + `std.read_*` + `std.math.*` + `:fmt`、G 全部 13 具象方言 + `sql.any`、H `prql version:...`、I `type`/`import`/链式偏应用与高阶类型检查、J 公历/时区校验与 SQLite UTC 归一、K `intersect` 模式与 SQLite 能力档位）均已在 `v0.3.0` 交付并纳入自动对拍；少数有意识的工程增强（如 `remove` 一对一多重集与 NULL 匹配、64 位整数 `//` 精确除法、ClickHouse 外连接 `SETTINGS join_use_nulls = 1`、`quarter` 间隔扩展及 BigQuery `ACOS(-1)` / MSSQL `CAST(... AS FLOAT)` 精度保护）均在 `docs/upstream.md` 与 `acceptance-baseline.json` 中逐例透明说明；
- **全链路开源许可与分发权利合规**：根目录 `LICENSE`（11,358 B，纯 LF）与 Apache-2.0 正文逐字节一致；`NOTICE`（19,344 B，纯 LF）完整收录本机活动工具链 `moonbitlang/core` 全部 29/29 段（覆盖官网 36/36 段，含 IDEA 归属、fdlibm、V8、Golang、musl/Arm/Rich Felker、SunPro/FreeBSD、Orson Peters Zlib）、MoonBit 原生运行时/`libbacktrace` BSD-3-Clause、`simdutf` 完整 MIT 正文、`mimalloc` 完整 MIT 正文、`PRQL/prql@0.13.14` 规范溯源及 SQLite 公有领域关键词来源；全仓经系统扫描确认不含第三方受限许可查找表或内嵌规范文件；Mooncakes 88 文件源码包、四平台 5 文件原生 CLI 归档、Web Studio 静态产物及 `js/` SDK 分发目录均强制捆绑并逐字节核验 `LICENSE`/`NOTICE`（且原生二进制强制校验 `has_tcc=False`）。

**预期使用场景**

- **多方言分析查询编译与 CTE 计划审查（MVP 核心场景）**：通过 `moonprql compile -t sql.postgres query.prql -o query.sql` 或 `moonprql plan -t sql.duckdb --json query.prql`，将同一份 PRQL 0.13 管道查询安全编译为全部 13 种目标 SQL，并按需启用 `--strict-duplicate-aliases`、`--sqlite-profile minimal`、`--intersect-mode bag-all` 等 6 项策略与 8 项 `--max-*` 资源上限；
- **无数据库连接静态列级与执行依赖血缘审计**：通过 `moonprql lineage --detailed --json query.prql`，在数据治理、CI 评审或合规审计阶段离线提取输出列源表、依赖角色、变换标签、`predicate_sources`、默认脱敏的文件来源（`read_csv`/`read_parquet`/`read_json`）以及与 SQL CTE 一致的存活嵌套窗口执行依赖；
- **查询仓库 CI 格式门禁与本地安全写回**：在 CI 运行 `moonprql fmt --check examples/analytics-suite/*.prql`（Windows PowerShell 使用 `moonprql fmt --check (Get-ChildItem examples/analytics-suite/*.prql).FullName`），本地通过 `moonprql fmt --write query.prql` 保留注释并经同目录临时文件、快照校验与原子重命名安全回写；
- **MoonBit 与 JS/TS 应用原生嵌入及资源受控编译**：MoonBit 项目通过 `moon add YKDshaxing/moonprql` 在 `wasm-gc` / `js` / `native` 三目标调用 `compile_with_policy`、`inspect_sql_plan_with_policy`、`lineage_detailed_with_options` 与 `format`；Node.js / TypeScript 项目直接引入零依赖 `js/` SDK（`compile`、`compileAllDialects`、`lineage`、`inspectPlan`、`format`），按调用方预算限制不可信外部查询；
- **浏览器零安装教学、评审与 13 方言实时对照**：访问离线双语 Web Studio（https://ykdshaxing.github.io/moonprql/），在独立 Module Web Worker 中体验 12 个开箱预设、并排对比 13 种 SQL 方言、实时调节 6 项策略与 8 项限额、交互查看并导出详细血缘 SVG/JSON 以及通过兼容 `v1`/`v2` 的 `#s=` 链接分享复现查询。
