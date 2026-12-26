# MoonPRQL v0.3.1 候选版交付证据与申报数据校订

**Candidate status.** The compiler source at `adbfb80` is the reference for this review. The 698 Oracle cases come from separate earlier runs. The [published v0.3.0 record](release-0.3.0.md) covers 696 cases. The benchmark figures below apply only to v0.3.0.

初审申报书保留原文。核对当前源码、性能和验收范围时，请按下表区分历史发布与候选版。本文不代表大赛最终验收结果。

## 申报书数据对照

| 核对项 | v0.3.0 历史记录 | v0.3.1 候选版 |
|---|---|---|
| 版本 | [已发布版本](release-0.3.0.md) | 本地候选，尚未以本次结果证明公开发布 |
| wasm-gc / JS / Native 测试 | 207 / 212 / 207 | 290 / 295 / 290 |
| Oracle 主案例 | 696，其中护栏 48 项 | 698，其中护栏 50 项 |
| Mooncakes 源码 ZIP | 88 个文件 | 93 个文件，含 LICENSE 和 NOTICE |
| 格式化模糊测试与文件 I/O 故障注入 | 见[历史验收报告](contest-acceptance.md) | 不沿用历史统计作为本次实测 |

**实现范围（申报书第 22、23、46 行）。** 编译器核心由 MoonBit 独立实现，无额外 Mooncakes 包依赖。原生 CLI 还使用 [C 文件 I/O 桥接](../cmd/moonprql/io_bridge.c)，浏览器界面和 [SDK](../js/README.md) 使用 JavaScript。申报书中的 9、10、10 是当时拆分 resolver、anchor、expr 的文件数，719 项是当时的重构对照，均不表示当前包的总规模或当前回归总数。

**性能校订（申报书第 34 行）。** 申报书中的 2.5×–3.9× 加速及配套耗时范围无法由现有基准表复核，不用作交付依据。可查证的数据来自 [v0.3.0 性能报告](benchmarks.md)，测量提交为 `65f7c419e2cc57bf9f0621bf9a31a0016fbcf694`。下列数值是六个查询各自中位数的范围，不适用于当前候选版。

| Windows 上的操作 | 中位数范围 |
|---|---:|
| MoonPRQL 原生 CLI 冷启动，PostgreSQL | 19.13–20.68 ms |
| prqlc 0.13.14 原生 CLI 冷启动，PostgreSQL | 43.01–47.53 ms |
| MoonPRQL JS 进程内编译，PostgreSQL | 0.49–0.85 ms |
| MoonPRQL JS 进程内编译，13 个目标 | 1.01–2.72 ms |

## 开放投影的使用边界

表 `t(id, price)` 含一行 `(1, 7)` 时，执行 `from t | derive {price = 100}` 前需要考虑旧列是否已知。默认编译可能同时保留旧列和同名新列。SQLite 外层查询按名读取 `price` 时可能得到 7。仅需要这两列时，使用 `from t | select {id, price = 100}` 可得到 100。

需要保留其他字段时，向 [CLI](cli.md) 提供完整表结构，或使用 MoonBit 的 `compile_with_schema`。以下命令适用于 Bash 和支持原样传递 JSON 参数的 PowerShell 7.3+，使用从候选源码构建的 CLI。

```bash
echo 'from t | derive {price = 100}' | moonprql compile -t sql.sqlite --schema-json '{"tables":[{"path":["t"],"columns":["id","price"]}]}'
```

`compile` 和 `plan` 的 `--strict-open-outputs` 默认关闭。对上述无表结构的例子，启用后会拒绝编译并返回 `unproven_open_output`。若编译器已识别旧字段且无法安全保留开放投影，`schema_required_for_overwrite` 优先。SDK 和 Studio 暂无这两个选项，应显式列出输出列。

[列身份契约第 23–24 节](semantic-contracts.md)记录了 204 个历史 B03 用例。完整表结构下两种模式均有 204 项执行正确。无表结构时，123 项要求提供表结构，另 81 项在默认模式下仍有风险，开启严格模式后均拒绝。拒绝不计入成功执行。

## 分阶段证据

1. **数据库与诊断**。以 `b39d0e6` 为编译器基线，`45c7efe` 提交了[契约迁移清单](../testdata/rg1-contract-migration.json)和验证器。保留全部 14 个原始 ID，增加两个补偿用例。对应 CLI 的 SHA256 为 `2f0b5abe09beda01b98c7daa0d66a0680becc10c1b4dd440445c46ad961eedcb`。
2. **格式化前后对照**。`adbfb80` 只包含官方格式器生成的变更。提交前对同一组文件完成了三目标测试，174 组 CLI 对照的退出码、标准输出和错误输出一致。这些对照不计入 698 项。
3. **本地分发**。对格式化后的候选运行[发布审计](../scripts/release_audit.py)，验证源码包清单、许可文件、解包后三目标测试、独立消费者、示例、Web Studio 和 SDK。独立消费者使用解包后的本地库，Windows 换行归一化后三目标输出均为 14,734 字节。

### Oracle 计数

| 验证范围 | 主案例 | 组成 |
|---|---:|---|
| SQLite 与编译诊断 | 570 | 328 核心双执行、22 数学双执行、107 方言矩阵、63 共同负例、50 护栏 |
| DuckDB 2.0.1 | 64 | 56 双执行、8 独立结果断言 |
| PostgreSQL 17.12 | 64 | 56 双执行、8 独立结果断言 |

共 698 项，其中 462 项为双编译器数据库等价执行，16 项为独立结果断言。107 项方言矩阵包含 85 项一致和 22 项记录在案的跳过。护栏已包含 1 项已知差异，19 个子义务单独记录。详见[计数规则](upstream.md)。

本地报告保存在构建目录，不随仓库分发。以下名称用于核对原始运行记录。

| 本地文件 | 查证内容 |
|---|---|
| `_build/rg1-final-sqlite-wsl.json` | 570 项，包括 22 项数学扩展 |
| `_build/rg1-final-sqlite-win.json` | 548 项通过，22 项数学扩展跳过，不能与 WSL 重复相加 |
| `_build/rg1-final-engines.json` | 两种外部数据库的双执行与独立断言 |
| `_build/rg1-final-contract-migration.json` | 14 个 ID、补偿用例、CLI 和验证脚本哈希 |
| `_build/rg1-final-selftest.json` | 验证器故障注入与入口自检 |

## 最终交付前复验

在干净检出中按 [README 的环境要求](../README.md) 配置锁定工具链、原生编译环境、Node.js、Python 依赖、prqlc 0.13.14、SQLite 数学函数和本地数据库。通过环境变量提供 PostgreSQL 连接信息。先运行本地分发审计，再对最终提交执行完整发布检查。

```bash
python scripts/release_audit.py --self-test
python scripts/release_audit.py
python scripts/run_acceptance.py --profile release --engines duckdb,postgres
```

最终提交的全量报告、同一提交的 CI、四平台实物归档和公开渠道安装结果需分别核验。旧工作区报告和历史发布记录不能替代这些结果。
