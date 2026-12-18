const STORAGE_KEY = "moonprql_studio_lang";

export const SUPPORTED_LANGS = ["zh", "en"];

export const MESSAGES = {
  zh: {
    "page.title": "MoonPRQL 网页工作台 · 离线 PRQL 到 SQL 编译器",
    "brand.subtitle": "Studio",
    "nav.aria": "工作台视图",
    "nav.langAria": "界面语言",
    "tab.compiler": "实时编译",
    "view.custom": "自定义查询",
    "view.detail": "依赖明细",
    "view.fit": "适应画布",
    "view.resetZoom": "恢复到 100%",
    "view.plus": "放大",
    "view.minus": "缩小",
    "view.cte": "CTE 计划",
    "view.source": "源码",
    "view.expand": "切换专注模式 (Esc)",
    "view.split": "调整编辑区宽度",
    "view.options": "输出选项",
    "view.theme": "切换明暗主题",
    "tab.xray": "编译透视",
    "tab.lineage": "列级血缘",
    "tab.lab": "预设与压测",

    "toolbar.aria": "编译选项",
    "toolbar.preset": "示例",
    "toolbar.dialect": "目标方言",
    "toolbar.dialectAuto": "自动（跟随查询声明）",
    "toolbar.compact": "紧凑 SQL",
    "toolbar.signature": "签名注释",
    "toolbar.format": "格式化",
    "toolbar.formatTitle": "规范格式化 PRQL（Alt + Shift + F）",
    "toolbar.import": "导入 .prql",
    "toolbar.share": "分享",
    "toolbar.shareCopied": "已复制链接",
    "toolbar.shareUpdated": "已更新地址栏",
    "toolbar.shareTooLarge": "源码过长，暂无法编码到链接",
    "toolbar.run": "编译",
    "toolbar.runTitle": "立即编译当前查询（Ctrl/Cmd + Enter）",

    "status.initializing": "正在初始化",
    "status.ready": "就绪",
    "status.compiled": "编译成功",
    "status.compiling": "正在编译…",
    "status.formatting": "正在格式化…",
    "status.errorStage": "编译错误（{stage}）",
    "status.formatError": "格式化失败",
    "status.timedOut": "运行超时",
    "status.workerError": "Worker 异常",
    "status.bundleMissing": "缺少构建产物",
    "status.initFailed": "初始化失败",

    "banner.setupTitle": "尚未找到 MoonPRQL Studio 运行包",
    "banner.setupDesc": "请先在本地生成浏览器 ES 模块，再通过 HTTP 服务打开工作台：",
    "banner.workerStartTitle": "无法启动模块 Web Worker",
    "banner.workerStartDesc": "{message}。请通过 HTTP 服务（而非 file://）打开 examples/web-studio：",
    "banner.workerLoadTitle": "Web Worker 加载失败",
    "banner.workerLoadDesc": "{message}。请确认已构建 Studio 运行包并通过 HTTP 服务访问：",
    "banner.bundleMissingTitle": "未找到 MoonPRQL Studio ES 模块",
    "banner.bundleMissingDesc": "请先构建 JS ES 模块运行包：",
    "banner.timeoutTitle": "编译任务已超时中止",
    "banner.timeoutMsg": "Worker 请求（{kind}）超过 {ms} ms 已被强制终止。请编辑查询或点击“编译 / 重启 Worker”恢复（不会自动无限重试）。",
    "banner.restartWorker": "重启 Worker",

    "editor.heading": "PRQL",
    "editor.meta": "{lines} 行 · {bytes} 字节",
    "editor.metaSingle": "1 行 · {bytes} 字节",
    "editor.clear": "清空",
    "editor.aria": "PRQL 源码编辑器",
    "editor.placeholder": "输入 PRQL 0.13 查询语句，例如：from orders | filter status != \"cancelled\"",

    "diag.hintPrefix": "提示：",
    "diag.jump": "定位到源码",
    "diag.loc": "第 {line} 行 第 {col} 列（UTF-16 [{uStart}, {uEnd})，字节 [{bStart}, {bEnd})）",
    "diag.noSpan": "无源码定位范围",
    "diag.unknownError": "未知编译错误",

    "sql.heading": "生成 SQL",
    "sql.cteCount": "{count} 个 CTE",
    "sql.cteCountSingle": "1 个 CTE",
    "sql.recursive": "WITH RECURSIVE",
    "sql.compareBtn": "13 方言对照",
    "sql.compareBtnActive": "收起方言对照",
    "sql.copyBtn": "复制 SQL",
    "sql.exportBtn": "导出 .sql",
    "sql.copied": "已复制",
    "sql.empty": "-- 当前输入暂无 SQL 输出 --",
    "sql.truncatedNotice": "\n\n-- [预览已截断：仅显示前 {preview} / {total} 字符，语法高亮已暂停以保持流畅。请点击“复制 SQL”获取完整语句。]",
    "sql.plainNotice": "\n\n-- [纯文本预览（共 {total} 字符）：超过 {limit} 字符时自动暂停语法高亮以保持流畅。]",

    "compare.heading": "13 种 SQL 方言并排对照",
    "compare.close": "关闭",
    "compare.failed": "无法跨方言编译当前查询。",
    "compare.compileError": "编译失败",
    "compare.cteMeta": "{count} 个 CTE",
    "compare.cteMetaSingle": "1 个 CTE",
    "compare.cteRecMeta": "{count} 个 CTE · 递归",
    "compare.cteRecMetaSingle": "1 个 CTE · 递归",

    "mode.visual": "可视化",
    "mode.json": "原始 JSON",
    "mode.aria": "切换视图模式",

    "xray.plHeading": "PL 抽象语法树",
    "xray.rqHeading": "RQ 关系代数图",
    "xray.planHeading": "CTE 锚点拆分计划",
    "xray.stageOk": "已完成",
    "xray.stageFailed": "失败",
    "xray.stageSkipped": "已跳过",
    "xray.plEmpty": "当前输入无法生成 PL AST。",
    "xray.treeCapped": "树形视图上限为 {max} 个节点以保障浏览流畅；切换到“原始 JSON”可查看完整 AST。",
    "xray.rqEmpty": "当前输入无法生成 RQ 关系图。",
    "xray.rqAria": "RQ 关系代数图",
    "xray.rqSummary": "表节点 {tables} · 列节点 {columns} · 依赖边 {edges}",
    "xray.planEmpty": "当前输入无法生成 SQL 锚点计划。",
    "xray.planMeta": "方言：{dialect} · CTE 阶段：{ctes} · 递归：{recursive}",
    "xray.planRecursiveYes": "是（WITH RECURSIVE）",
    "xray.planRecursiveNo": "否",
    "xray.planNote": "下方分段展示单个 CTE 片段；完整可执行语句请在“实时编译”中复制。",
    "xray.cteTitle": "CTE #{index}：{name}",
    "xray.cteRecursive": "递归",
    "xray.cteMaterialized": "物化",
    "xray.cteFragment": "CTE 片段",
    "xray.mainBodyTitle": "最终查询主体（main_sql）",
    "xray.mainBodyTag": "主查询",

    "lineage.outputsHeading": "输出列清单",
    "lineage.exportSvg": "导出 SVG",
    "lineage.exportJson": "导出 JSON",
    "lineage.predicatesHeading": "查询级谓词来源与参数",
    "lineage.detailedHeading": "外部文件来源与执行依赖",
    "lineage.noDetailed": "无外部文件或嵌套 rank 窗口依赖",
    "lineage.fileRedacted": "已脱敏凭据",
    "lineage.execOpaque": "不透明 s-string",
    "lineage.noneSelected": "未选中输出列",
    "lineage.emptyPrompt": "编译查询后，在左侧选择任意输出列以追踪其完整上游血缘。",
    "lineage.emptyList": "暂无血缘数据。",
    "lineage.nonePredicates": "无",
    "lineage.paramsPrefix": "参数：",
    "lineage.colSub": "{count} 个源列 · {transforms} · 节点 #{nodeId}",
    "lineage.selectedTitle": "#{index} {name}（节点 #{nodeId}）",
    "lineage.transformsPrefix": "变换：",
    "lineage.opaque": "包含不透明表达式",
    "lineage.incomplete": "血缘不完整",
    "lineage.svgAria": "列 {name} 的上游血缘图",
    "lineage.thUpstream": "上游节点",
    "lineage.thDownstream": "下游节点",
    "lineage.thRole": "依赖角色",
    "lineage.thTransforms": "变换标记",
    "lineage.thVia": "经由表引用 / 别名",
    "lineage.constantRow": "常量或字面量输出列（无上游表列依赖边）。",
    "lineage.anon": "（匿名）",
    "lineage.expr": "（表达式）",

    "lab.policiesHeading": "编译策略（SemanticPolicy 与 SqlPolicy）",
    "lab.resetPolicies": "恢复默认策略",
    "lab.policyStrictDup": "严格禁止重复输出列别名（strict_duplicate_aliases）",
    "lab.policyStrictRet": "严格校验函数返回类型（strict_return_types）",
    "lab.policyFirstLastFrames": "保留 first()/last() 显式窗口帧（first_last_explicit_frames）",
    "lab.policyRejectFmtSpec": "拒绝 SQL 插值格式说明符（reject_format_specifiers）",
    "lab.policySqliteProfile": "SQLite 扩展档位（sqlite_profile）",
    "lab.policyIntersectMode": "集合交集模式（intersect_mode）",
    "lab.limitsHeading": "编译安全护栏（CompileLimits）",
    "lab.resetLimits": "恢复默认",
    "lab.limitSourceBytes": "最大源码字节数（0 = 默认 {default}）",
    "lab.limitTokens": "最大词法 Token 数（0 = 默认 {default}）",
    "lab.limitAstNodes": "最大 AST 节点数（0 = 默认 {default}）",
    "lab.limitParseDepth": "最大语法嵌套深度（0 = 默认 {default}）",
    "lab.limitCallDepth": "最大函数调用深度（0 = 默认 {default}）",
    "lab.limitExpansionSteps": "最大宏展开步数（0 = 默认 {default}）",
    "lab.limitCteCount": "最大 CTE 数量（0 = 默认 {default}）",
    "lab.limitOutputBytes": "最大输出 SQL 字节数（0 = 默认 {default}）",
    "lab.runBench": "运行全部 12 项压测",
    "lab.benchIdle": "在隔离的浏览器 Web Worker 中运行全部 12 个标准与策略预设，校验编译与安全拦截行为。",
    "lab.benchRunning": "正在 Web Worker 中运行全部 12 项预设…",
    "lab.benchSummary": "{passed}/{total} 项符合预期行为 · 总耗时 {ms} ms",
    "lab.presetsHeading": "典型场景与安全测试预设",
    "lab.guardrailLabel": "安全护栏拦截 · {dialect}",
    "lab.loadPreset": "载入编辑器",
    "lab.thPreset": "预设名称",
    "lab.thDialect": "方言",
    "lab.thExpected": "预期行为",
    "lab.thOutcome": "实际结果",
    "lab.thCtes": "CTE 数",
    "lab.thLatency": "耗时",
    "lab.expBlock": "拦截（{code}）",
    "lab.expOk": "正常编译",
    "lab.outCompiled": "编译成功",
    "lab.outBlocked": "已拦截（{code}）",
    "lab.cteRec": "{count}（递归）",

    "json.truncated": "\n\n/* ... 已截断 {omitted} 字符以保障浏览器渲染性能 ... */",

    "footer.license": "Apache-2.0：查看许可证正文",
    "footer.notice": "NOTICE：第三方归属与许可声明",
  },
  en: {
    "page.title": "MoonPRQL Web Studio · Offline PRQL to SQL Compiler",
    "brand.subtitle": "Studio",
    "nav.aria": "Studio Views",
    "nav.langAria": "Interface language",
    "tab.compiler": "Live Compiler",
    "view.custom": "Custom query",
    "view.detail": "Details",
    "view.fit": "Fit graph",
    "view.resetZoom": "Reset to 100%",
    "view.plus": "Zoom in",
    "view.minus": "Zoom out",
    "view.cte": "CTE plan",
    "view.source": "Source",
    "view.expand": "Toggle focus mode (Esc)",
    "view.split": "Resize editor",
    "view.options": "Options",
    "view.theme": "Toggle theme",
    "tab.xray": "Pipeline",
    "tab.lineage": "Lineage",
    "tab.lab": "Lab",

    "toolbar.aria": "Compiler options",
    "toolbar.preset": "Preset",
    "toolbar.dialect": "Dialect",
    "toolbar.dialectAuto": "Auto (query target)",
    "toolbar.compact": "Compact SQL",
    "toolbar.signature": "Signature",
    "toolbar.format": "Format",
    "toolbar.formatTitle": "Format PRQL source (Alt + Shift + F)",
    "toolbar.import": "Import .prql",
    "toolbar.share": "Share",
    "toolbar.shareCopied": "Link Copied",
    "toolbar.shareUpdated": "URL Updated",
    "toolbar.shareTooLarge": "Query too large for URL hash",
    "toolbar.run": "Run",
    "toolbar.runTitle": "Compile current query now (Ctrl/Cmd + Enter)",

    "status.initializing": "Initializing",
    "status.ready": "Ready",
    "status.compiled": "Compiled",
    "status.compiling": "Compiling…",
    "status.formatting": "Formatting…",
    "status.errorStage": "Error ({stage})",
    "status.formatError": "Format error",
    "status.timedOut": "Timed out",
    "status.workerError": "Worker error",
    "status.bundleMissing": "Bundle missing",
    "status.initFailed": "Init failed",

    "banner.setupTitle": "MoonPRQL Studio bundle not found",
    "banner.setupDesc": "Build the local ES module bundle first, then serve the studio over HTTP:",
    "banner.workerStartTitle": "Unable to start Module Web Worker",
    "banner.workerStartDesc": "{message}. Serve examples/web-studio over HTTP (not file://):",
    "banner.workerLoadTitle": "Web Worker failed to load",
    "banner.workerLoadDesc": "{message}. Ensure the studio bundle is built and served over HTTP:",
    "banner.bundleMissingTitle": "MoonPRQL Studio ES module not found",
    "banner.bundleMissingDesc": "Build the JS ES module first:",
    "banner.timeoutTitle": "Worker watchdog terminated request",
    "banner.timeoutMsg": "Worker request ({kind}) exceeded {ms} ms and was terminated. Edit the query or click Run / Restart Worker to recover (no automatic retry loop).",
    "banner.restartWorker": "Restart Worker",

    "editor.heading": "PRQL",
    "editor.meta": "{lines} lines · {bytes} B",
    "editor.metaSingle": "1 line · {bytes} B",
    "editor.clear": "Clear",
    "editor.aria": "PRQL source editor",
    "editor.placeholder": "Write PRQL 0.13 here, e.g.: from orders | filter status != \"cancelled\"",

    "diag.hintPrefix": "Hint: ",
    "diag.jump": "Jump to span",
    "diag.loc": "line {line}:{col} (utf16 [{uStart}, {uEnd}), bytes [{bStart}, {bEnd}))",
    "diag.noSpan": "no source span",
    "diag.unknownError": "Unknown compiler error",

    "sql.heading": "Compiled SQL",
    "sql.cteCount": "{count} CTEs",
    "sql.cteCountSingle": "1 CTE",
    "sql.recursive": "WITH RECURSIVE",
    "sql.compareBtn": "Compare dialects",
    "sql.compareBtnActive": "Close comparison",
    "sql.copyBtn": "Copy SQL",
    "sql.exportBtn": "Export .sql",
    "sql.copied": "Copied",
    "sql.empty": "-- No SQL output for current input --",
    "sql.truncatedNotice": "\n\n-- [Preview truncated at {preview} of {total} chars; syntax highlighting paused for responsiveness. Use \"Copy SQL\" for the complete statement.]",
    "sql.plainNotice": "\n\n-- [Plain-text preview ({total} chars); syntax highlighting paused above {limit} chars for responsiveness.]",

    "compare.heading": "13-Dialect Comparison",
    "compare.close": "Close",
    "compare.failed": "Failed to compile across dialects.",
    "compare.compileError": "Compilation failed",
    "compare.cteMeta": "{count} CTEs",
    "compare.cteMetaSingle": "1 CTE",
    "compare.cteRecMeta": "{count} CTEs · REC",
    "compare.cteRecMetaSingle": "1 CTE · REC",

    "mode.visual": "Visual",
    "mode.json": "Raw JSON",
    "mode.aria": "Switch inspection mode",

    "xray.plHeading": "PL Abstract Syntax Tree",
    "xray.rqHeading": "RQ Relational Graph",
    "xray.planHeading": "CTE Anchor Split Plan",
    "xray.stageOk": "OK",
    "xray.stageFailed": "Failed",
    "xray.stageSkipped": "Skipped",
    "xray.plEmpty": "PL AST not available for current input.",
    "xray.treeCapped": "Tree view capped at {max} DOM nodes for responsiveness; switch to Raw JSON for the full AST.",
    "xray.rqEmpty": "RQ IR not available for current input.",
    "xray.rqAria": "RQ Relational Graph",
    "xray.rqSummary": "Tables {tables} · Columns {columns} · Edges {edges}",
    "xray.planEmpty": "SQL Anchor Plan not available for current input.",
    "xray.planMeta": "Dialect: {dialect} · CTE stages: {ctes} · Recursive: {recursive}",
    "xray.planRecursiveYes": "yes (WITH RECURSIVE)",
    "xray.planRecursiveNo": "no",
    "xray.planNote": "Cards below show individual fragments; use \"Copy SQL\" in Live Compiler for the complete executable query.",
    "xray.cteTitle": "CTE #{index}: {name}",
    "xray.cteRecursive": "RECURSIVE",
    "xray.cteMaterialized": "MATERIALIZED",
    "xray.cteFragment": "CTE fragment",
    "xray.mainBodyTitle": "Final Query Body (main_sql)",
    "xray.mainBodyTag": "main body",

    "lineage.outputsHeading": "Output Columns",
    "lineage.exportSvg": "Export SVG",
    "lineage.exportJson": "Export JSON",
    "lineage.predicatesHeading": "Query Predicate Sources & Params",
    "lineage.detailedHeading": "File Sources & Execution Deps",
    "lineage.noDetailed": "No external file sources or nested rank window deps",
    "lineage.fileRedacted": "credentials redacted",
    "lineage.execOpaque": "opaque s-string",
    "lineage.noneSelected": "No output column selected",
    "lineage.emptyPrompt": "Compile a query and select an output column to trace its upstream graph.",
    "lineage.emptyList": "No lineage available.",
    "lineage.nonePredicates": "None",
    "lineage.paramsPrefix": "Params: ",
    "lineage.colSub": "{count} src · {transforms} · node #{nodeId}",
    "lineage.selectedTitle": "#{index} {name} (node #{nodeId})",
    "lineage.transformsPrefix": "Transforms: ",
    "lineage.opaque": "opaque",
    "lineage.incomplete": "incomplete",
    "lineage.svgAria": "Column lineage graph for {name}",
    "lineage.thUpstream": "Upstream Node",
    "lineage.thDownstream": "Downstream Node",
    "lineage.thRole": "Role",
    "lineage.thTransforms": "Transforms",
    "lineage.thVia": "Via Table Ref / Alias",
    "lineage.constantRow": "Constant or literal output column (no upstream column edges).",
    "lineage.anon": "(anonymous)",
    "lineage.expr": "(expr)",

    "lab.policiesHeading": "Compiler Policies (SemanticPolicy & SqlPolicy)",
    "lab.resetPolicies": "Reset Policies",
    "lab.policyStrictDup": "Reject duplicate output aliases (strict_duplicate_aliases)",
    "lab.policyStrictRet": "Enforce strict return types (strict_return_types)",
    "lab.policyFirstLastFrames": "Preserve explicit frames on first()/last() (first_last_explicit_frames)",
    "lab.policyRejectFmtSpec": "Reject SQL format specifiers (reject_format_specifiers)",
    "lab.policySqliteProfile": "SQLite profile (sqlite_profile)",
    "lab.policyIntersectMode": "Intersect mode (intersect_mode)",
    "lab.limitsHeading": "Compiler Guardrails (CompileLimits)",
    "lab.resetLimits": "Reset Defaults",
    "lab.limitSourceBytes": "Max Source Bytes (0 = default {default})",
    "lab.limitTokens": "Max Lexer Tokens (0 = default {default})",
    "lab.limitAstNodes": "Max AST Nodes (0 = default {default})",
    "lab.limitParseDepth": "Max Parse Depth (0 = default {default})",
    "lab.limitCallDepth": "Max Call Depth (0 = default {default})",
    "lab.limitExpansionSteps": "Max Expansion Steps (0 = default {default})",
    "lab.limitCteCount": "Max CTE Count (0 = default {default})",
    "lab.limitOutputBytes": "Max Output Bytes (0 = default {default})",
    "lab.runBench": "Run All 12 Presets",
    "lab.benchIdle": "Execute all 12 canonical and policy presets inside the isolated Web Worker to verify compilation and guardrail blocks.",
    "lab.benchRunning": "Running all 12 presets in Web Worker…",
    "lab.benchSummary": "{passed}/{total} matched expected behavior · total {ms} ms",
    "lab.presetsHeading": "Canonical & Adversarial Presets",
    "lab.guardrailLabel": "Guardrail block · {dialect}",
    "lab.loadPreset": "Load in Editor",
    "lab.thPreset": "Preset",
    "lab.thDialect": "Dialect",
    "lab.thExpected": "Expected",
    "lab.thOutcome": "Outcome",
    "lab.thCtes": "CTEs",
    "lab.thLatency": "Latency",
    "lab.expBlock": "block ({code})",
    "lab.expOk": "compile ok",
    "lab.outCompiled": "Compiled",
    "lab.outBlocked": "Blocked ({code})",
    "lab.cteRec": "{count} (REC)",

    "json.truncated": "\n\n/* ... truncated {omitted} chars for browser display budget ... */",

    "footer.license": "Apache-2.0: view the license text",
    "footer.notice": "NOTICE: third-party notices and licenses",
  },
};

export const PRESET_COPY = {
  ecommerce_funnel: {
    zh: {
      title: "电商漏斗分析（多级 CTE 锚点）",
      description:
        "多阶段过滤、派生计算、分组聚合与聚合后筛选，展示自动 CTE 锚点拆分与列级血缘追踪。",
    },
    en: {
      title: "E-Commerce Funnel (Multi-CTE Anchor)",
      description:
        "Multi-stage filter, derive, group/aggregate, and post-aggregate filter demonstrating automatic CTE anchor splitting and column lineage.",
    },
  },
  retention_window: {
    zh: {
      title: "留存窗口分析（QUALIFY 与 CTE）",
      description:
        "分区滚动求和窗口（rows:-2..0）搭配 lag/rank 与窗口后筛选：DuckDB、BigQuery 与 Snowflake 输出 QUALIFY，SQLite 与 Postgres 自动拆分锚点 CTE。",
    },
    en: {
      title: "Retention Window (QUALIFY vs CTE)",
      description:
        "Partitioned rolling sum frame (rows:-2..0) with lag/rank and post-window filter: emits QUALIFY on DuckDB/BigQuery/Snowflake and an Anchor CTE on SQLite/Postgres.",
    },
  },
  multi_table_join: {
    zh: {
      title: "多表关联与自连接血缘",
      description:
        "员工表关联部门表并自连接主管表（emp 与 mgr），演示别名消歧血缘边与 f-string 多源列追踪。",
    },
    en: {
      title: "Multi-Table & Self-Join Lineage",
      description:
        "Joins employees with departments and self-joins employees as managers (emp vs mgr), illustrating alias-disambiguated edge lineage and f-string multi-source columns.",
    },
  },
  recursive_loop: {
    zh: {
      title: "递归序列循环（WITH RECURSIVE）",
      description:
        "使用 PRQL loop 展开递归序列，演示 WITH RECURSIVE 计划、RQ 循环回边与递归血缘标记。",
    },
    en: {
      title: "Recursive Loop (WITH RECURSIVE)",
      description:
        "Recursive sequence expansion using PRQL loop, demonstrating WITH RECURSIVE CTE planning, RQ loop back-edges, and looped lineage tags.",
    },
  },
  identifier_escaping: {
    zh: {
      title: "对抗标识符注入转义",
      description:
        "包含双引号、单引号、分号、SQL 注释与保留字的对抗性表名与列名，在 13 种 SQL 方言下均安全转义。",
    },
    en: {
      title: "Identifier Injection Escaping",
      description:
        "Adversarial table and column identifiers containing quotes, semicolons, SQL comments, and reserved keywords safely quoted across all 13 SQL dialects.",
    },
  },
  macro_bomb_defense: {
    zh: {
      title: "指数级宏炸弹防护",
      description:
        "嵌套指数级宏展开（2^13 次调用），由 CompileLimits::max_expansion_steps 确定性拦截，不会卡死 Web Worker。",
    },
    en: {
      title: "Exponential Macro Bomb Defense",
      description:
        "Nested exponential macro expansion (2^13 calls) deterministically intercepted by CompileLimits::max_expansion_steps without hanging the Web Worker.",
    },
  },
  types_and_modules: {
    zh: {
      title: "模块、类型别名与导入",
      description:
        "演示 PRQL module 模块定义、结构类型别名、选择性 import 导入与函数偏应用，零开销编译为目标 SQL。",
    },
    en: {
      title: "Modules, Type Aliases & Imports",
      description:
        "PRQL module definitions, structural type aliases, selective imports, and partial function application compiled cleanly to SQL.",
    },
  },
  from_text_csv_json: {
    zh: {
      title: "内联 CSV 与 JSON 表（from_text）",
      description:
        "通过 from_text 解析内联 CSV 与 JSON 数据表，执行关联与分组聚合，无需依赖外部数据库表。",
    },
    en: {
      title: "Inline CSV & JSON (from_text)",
      description:
        "Parses inline CSV and JSON tables via from_text, joins them, and aggregates totals without external table dependencies.",
    },
  },
  file_readers_duckdb: {
    zh: {
      title: "DuckDB 文件读取与详细血缘脱敏",
      description:
        "通过 read_parquet 读取外部 Parquet 文件并配置 hive_partitioning，在详细血缘中自动脱敏 URI 凭据。",
    },
    en: {
      title: "DuckDB File Readers & Detailed Lineage",
      description:
        "Reads external Parquet files with hive_partitioning and demonstrates URI credential redaction in detailed lineage.",
    },
  },
  math_and_text_std: {
    zh: {
      title: "标准数学与文本函数库",
      description:
        "演示 std.math 与 std.text 标准库函数（round、floor、sqrt、lower、trim、starts_with）在不同方言与 SQLite 档位下的行为。",
    },
    en: {
      title: "Standard Math & Text Library",
      description:
        "Uses std.math and std.text helpers (round, floor, sqrt, lower, trim, starts_with) across dialects and SQLite profiles.",
    },
  },
  strict_policy_guard: {
    zh: {
      title: "严格重复列别名策略拦截",
      description:
        "启用 SemanticPolicy::strict_duplicate_aliases 后，在语义解析阶段确定性拦截重复输出列别名。",
    },
    en: {
      title: "Strict Duplicate Alias Policy Guard",
      description:
        "Demonstrates SemanticPolicy::strict_duplicate_aliases rejecting silent duplicate output column aliases before SQL generation.",
    },
  },
  multiset_bag_intersect: {
    zh: {
      title: "多重集交集（SQLite BagAll）",
      description:
        "启用 SqlPolicy::intersect_mode = bag-all 后，SQLite 通过 MATERIALIZED CTE 与 ROW_NUMBER 精确保留重复行重数。",
    },
    en: {
      title: "Multiset Bag Intersect (SQLite BagAll)",
      description:
        "Opt-in SqlPolicy::intersect_mode = bag-all preserves exact duplicate row multiplicity in SQLite via MATERIALIZED CTEs and ROW_NUMBER pairing.",
    },
  },
};

const ROLE_LABELS = {
  zh: {
    direct: "直接依赖",
    expression: "表达式",
    aggregate: "聚合",
    window: "窗口函数",
    window_context: "窗口上下文",
    relation_level: "关系级依赖",
    filter: "过滤谓词",
    predicate: "谓词条件",
    join_condition: "连接条件",
    sort: "排序键",
    group: "分组键",
    loop: "递归循环",
    set_op: "集合运算",
  },
  en: {
    direct: "direct",
    expression: "expression",
    aggregate: "aggregate",
    window: "window",
    window_context: "window_context",
    relation_level: "relation_level",
    filter: "filter",
    predicate: "predicate",
    join_condition: "join_condition",
    sort: "sort",
    group: "group",
    loop: "loop",
    set_op: "set_op",
  },
};

const NODE_KIND_LABELS = {
  zh: {
    source_column: "源表列",
    relation_input: "关系输入",
    output_column: "输出列",
    column: "中间列",
    derived: "派生列",
    computed: "计算列",
  },
  en: {
    source_column: "source_column",
    relation_input: "relation_input",
    output_column: "output_column",
    column: "column",
    derived: "derived",
    computed: "computed",
  },
};

export function normalizeLang(raw) {
  if (!raw || typeof raw !== "string") {
    return null;
  }
  const lower = raw.trim().toLowerCase();
  if (lower === "zh" || lower.startsWith("zh-")) {
    return "zh";
  }
  if (lower === "en" || lower.startsWith("en-")) {
    return "en";
  }
  return null;
}

export function detectInitialLang() {
  try {
    if (typeof window !== "undefined" && window.location && window.location.search) {
      const qs = new URLSearchParams(window.location.search);
      const fromUrl = normalizeLang(qs.get("lang"));
      if (fromUrl) {
        return fromUrl;
      }
    }
  } catch {
    // Ignore restricted URL environments
  }
  try {
    if (typeof localStorage !== "undefined") {
      const saved = normalizeLang(localStorage.getItem(STORAGE_KEY));
      if (saved) {
        return saved;
      }
    }
  } catch {
    // Ignore storage privacy restrictions
  }
  try {
    if (typeof navigator !== "undefined") {
      const navLang = normalizeLang(
        navigator.language || (Array.isArray(navigator.languages) ? navigator.languages[0] : "")
      );
      if (navLang) {
        return navLang;
      }
    }
  } catch {
    // Ignore restricted navigator
  }
  return "zh";
}

export function saveLang(lang) {
  const norm = normalizeLang(lang) || "zh";
  try {
    if (typeof localStorage !== "undefined") {
      localStorage.setItem(STORAGE_KEY, norm);
    }
  } catch {
    // Ignore storage quota / privacy errors
  }
  return norm;
}

export function t(lang, key, params) {
  const table = MESSAGES[lang] || MESSAGES.zh;
  let template = Object.prototype.hasOwnProperty.call(table, key)
    ? table[key]
    : Object.prototype.hasOwnProperty.call(MESSAGES.en, key)
      ? MESSAGES.en[key]
      : key;
  if (!params) {
    return template;
  }
  return template.replace(/\{(\w+)\}/g, (_, k) =>
    params[k] !== undefined && params[k] !== null ? String(params[k]) : ""
  );
}

export function localizePreset(lang, preset) {
  if (!preset) {
    return { title: "", description: "" };
  }
  const entry = PRESET_COPY[preset.id];
  const loc = entry && (entry[lang] || entry.en);
  return {
    title: loc ? loc.title : preset.title,
    description: loc ? loc.description : preset.description,
  };
}

export function localizeRole(lang, role) {
  const key = role || "direct";
  const map = ROLE_LABELS[lang] || ROLE_LABELS.en;
  return map[key] || key;
}

export function localizeNodeKind(lang, kind) {
  const map = NODE_KIND_LABELS[lang] || NODE_KIND_LABELS.en;
  return map[kind] || kind || "";
}

export function formatByteLimit(bytes) {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) {
    return "1 MiB";
  }
  if (bytes % 1048576 === 0) {
    return `${bytes / 1048576} MiB`;
  }
  if (bytes % 1024 === 0) {
    return `${bytes / 1024} KiB`;
  }
  return `${bytes} B`;
}

export function applyLimitMetadataToDom(domRefs, lang, limitsDefault, limitsCeiling) {
  const def = limitsDefault || {};
  const parseDef = def.parse || {};
  const defBytes =
    typeof parseDef.max_source_bytes === "number" ? parseDef.max_source_bytes : 1048576;
  const defTokens = typeof parseDef.max_tokens === "number" ? parseDef.max_tokens : 100000;
  const defAst = typeof parseDef.max_ast_nodes === "number" ? parseDef.max_ast_nodes : 100000;
  const defParseDepth =
    typeof parseDef.max_parse_depth === "number" ? parseDef.max_parse_depth : 128;
  const defCallDepth = typeof def.max_call_depth === "number" ? def.max_call_depth : 32;
  const defSteps =
    typeof def.max_expansion_steps === "number" ? def.max_expansion_steps : 4096;
  const defCtes = typeof def.max_cte_count === "number" ? def.max_cte_count : 128;
  const defOutBytes =
    typeof def.max_output_bytes === "number" ? def.max_output_bytes : 4194304;

  if (domRefs.limitSourceBytesLabel) {
    domRefs.limitSourceBytesLabel.textContent = t(lang, "lab.limitSourceBytes", {
      default: formatByteLimit(defBytes),
    });
  }
  if (domRefs.limitTokensLabel) {
    domRefs.limitTokensLabel.textContent = t(lang, "lab.limitTokens", { default: defTokens });
  }
  if (domRefs.limitAstNodesLabel) {
    domRefs.limitAstNodesLabel.textContent = t(lang, "lab.limitAstNodes", { default: defAst });
  }
  if (domRefs.limitParseDepthLabel) {
    domRefs.limitParseDepthLabel.textContent = t(lang, "lab.limitParseDepth", {
      default: defParseDepth,
    });
  }
  if (domRefs.limitCallDepthLabel) {
    domRefs.limitCallDepthLabel.textContent = t(lang, "lab.limitCallDepth", {
      default: defCallDepth,
    });
  }
  if (domRefs.limitExpansionStepsLabel) {
    domRefs.limitExpansionStepsLabel.textContent = t(lang, "lab.limitExpansionSteps", {
      default: defSteps,
    });
  }
  if (domRefs.limitCteCountLabel) {
    domRefs.limitCteCountLabel.textContent = t(lang, "lab.limitCteCount", {
      default: defCtes,
    });
  }
  if (domRefs.limitOutputBytesLabel) {
    domRefs.limitOutputBytesLabel.textContent = t(lang, "lab.limitOutputBytes", {
      default: formatByteLimit(defOutBytes),
    });
  }

  const ceil = limitsCeiling || {};
  if (domRefs.limitSourceBytes && typeof ceil.max_source_bytes === "number") {
    domRefs.limitSourceBytes.max = String(ceil.max_source_bytes);
  }
  if (domRefs.limitTokens && typeof ceil.max_tokens === "number") {
    domRefs.limitTokens.max = String(ceil.max_tokens);
  }
  if (domRefs.limitAstNodes && typeof ceil.max_ast_nodes === "number") {
    domRefs.limitAstNodes.max = String(ceil.max_ast_nodes);
  }
  if (domRefs.limitParseDepth && typeof ceil.max_parse_depth === "number") {
    domRefs.limitParseDepth.max = String(ceil.max_parse_depth);
  }
  if (domRefs.limitCallDepth && typeof ceil.max_call_depth === "number") {
    domRefs.limitCallDepth.max = String(ceil.max_call_depth);
  }
  if (domRefs.limitExpansionSteps && typeof ceil.max_expansion_steps === "number") {
    domRefs.limitExpansionSteps.max = String(ceil.max_expansion_steps);
  }
  if (domRefs.limitCteCount && typeof ceil.max_cte_count === "number") {
    domRefs.limitCteCount.max = String(ceil.max_cte_count);
  }
  if (domRefs.limitOutputBytes && typeof ceil.max_output_bytes === "number") {
    domRefs.limitOutputBytes.max = String(ceil.max_output_bytes);
  }
}
