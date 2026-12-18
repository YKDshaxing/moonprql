import { buildLineageSubgraph, extractRqGraph } from "./graph_utils.js";
import {
  applyLimitMetadataToDom,
  detectInitialLang,
  localizeNodeKind,
  localizePreset,
  localizeRole,
  normalizeLang,
  saveLang,
  t,
} from "./i18n.js";
import {
  decodeShareHash,
  encodeShareState,
  normalizePolicies,
  sanitizeFilenameSegment,
} from "./share_utils.js";

const SVG_NS = "http://www.w3.org/2000/svg";
const WATCHDOG_TIMEOUT_MS = 8000;
const DEBOUNCE_MS = 180;
const MAX_JSON_PREVIEW_CHARS = 120000;
const MAX_TREE_NODES = 400;
const MAX_SQL_HIGHLIGHT_CHARS = 24000;
const MAX_SQL_PREVIEW_CHARS = 120000;
const MAX_COMPARE_HIGHLIGHT_CHARS = 8000;
const MAX_COMPARE_PREVIEW_CHARS = 32000;

const SQL_KEYWORDS = new Set([
  "SELECT",
  "FROM",
  "WHERE",
  "WITH",
  "RECURSIVE",
  "AS",
  "MATERIALIZED",
  "JOIN",
  "INNER",
  "LEFT",
  "RIGHT",
  "FULL",
  "OUTER",
  "CROSS",
  "ON",
  "GROUP",
  "BY",
  "HAVING",
  "QUALIFY",
  "ORDER",
  "ASC",
  "DESC",
  "NULLS",
  "FIRST",
  "LAST",
  "LIMIT",
  "OFFSET",
  "TOP",
  "FETCH",
  "NEXT",
  "ONLY",
  "DUAL",
  "UNION",
  "EXCEPT",
  "INTERSECT",
  "ALL",
  "DISTINCT",
  "OVER",
  "PARTITION",
  "ROWS",
  "RANGE",
  "BETWEEN",
  "PRECEDING",
  "FOLLOWING",
  "UNBOUNDED",
  "CURRENT",
  "ROW",
  "CASE",
  "WHEN",
  "THEN",
  "ELSE",
  "END",
  "AND",
  "OR",
  "NOT",
  "IN",
  "IS",
  "NULL",
  "TRUE",
  "FALSE",
  "CAST",
  "COALESCE",
  "SETTINGS",
  "VALUES",
]);

const dom = {
  versionBadge: document.getElementById("version-badge"),
  langSwitcher: document.getElementById("lang-switcher"),
  presetSelect: document.getElementById("preset-select"),
  dialectSelect: document.getElementById("dialect-select"),
  compactToggle: document.getElementById("compact-toggle"),
  signatureToggle: document.getElementById("signature-toggle"),
  formatBtn: document.getElementById("format-btn"),
  shareBtn: document.getElementById("share-btn"),
  runBtn: document.getElementById("run-btn"),
  importFileInput: document.getElementById("import-file-input"),
  statusPill: document.getElementById("status-pill"),
  latencyPill: document.getElementById("latency-pill"),
  setupBanner: document.getElementById("setup-banner"),
  setupBannerTitle: document.getElementById("setup-banner-title"),
  setupBannerDesc: document.getElementById("setup-banner-desc"),
  timeoutBanner: document.getElementById("timeout-banner"),
  timeoutBannerMsg: document.getElementById("timeout-banner-msg"),
  restartWorkerBtn: document.getElementById("restart-worker-btn"),
  editorMeta: document.getElementById("editor-meta"),
  clearBtn: document.getElementById("clear-btn"),
  lineNumbers: document.getElementById("line-numbers"),
  editor: document.getElementById("prql-editor"),
  diagPanel: document.getElementById("diag-panel"),
  diagCode: document.getElementById("diag-code"),
  diagLoc: document.getElementById("diag-loc"),
  diagJumpBtn: document.getElementById("diag-jump-btn"),
  diagMessage: document.getElementById("diag-message"),
  diagHint: document.getElementById("diag-hint"),
  diagRendered: document.getElementById("diag-rendered"),
  tabBtns: Array.from(document.querySelectorAll(".tab-btn")),
  tabPanels: {
    compiler: document.getElementById("tab-compiler"),
    xray: document.getElementById("tab-xray"),
    lineage: document.getElementById("tab-lineage"),
    lab: document.getElementById("tab-lab"),
  },
  resolvedDialectBadge: document.getElementById("resolved-dialect-badge"),
  cteCountBadge: document.getElementById("cte-count-badge"),
  recursiveSep: document.getElementById("recursive-sep"),
  recursiveBadge: document.getElementById("recursive-badge"),
  compareDialectsBtn: document.getElementById("compare-dialects-btn"),
  copySqlBtn: document.getElementById("copy-sql-btn"),
  exportSqlBtn: document.getElementById("export-sql-btn"),
  sqlOutput: document.getElementById("sql-output"),
  compareDrawer: document.getElementById("compare-drawer"),
  closeCompareBtn: document.getElementById("close-compare-btn"),
  compareGrid: document.getElementById("compare-grid"),
  plStatusBadge: document.getElementById("pl-status-badge"),
  plJsonToggle: document.getElementById("pl-json-toggle"),
  plTreeView: document.getElementById("pl-tree-view"),
  plJsonView: document.getElementById("pl-json-view"),
  rqStatusBadge: document.getElementById("rq-status-badge"),
  rqJsonToggle: document.getElementById("rq-json-toggle"),
  rqGraphView: document.getElementById("rq-graph-view"),
  rqJsonView: document.getElementById("rq-json-view"),
  planStatusBadge: document.getElementById("plan-status-badge"),
  planJsonToggle: document.getElementById("plan-json-toggle"),
  planCardsView: document.getElementById("plan-cards-view"),
  planJsonView: document.getElementById("plan-json-view"),
  lineageColList: document.getElementById("lineage-col-list"),
  lineagePredicates: document.getElementById("lineage-predicates"),
  lineageDetailedList: document.getElementById("lineage-detailed-list"),
  lineageSelectedTitle: document.getElementById("lineage-selected-title"),
  lineageSelectedTags: document.getElementById("lineage-selected-tags"),
  exportLineageSvgBtn: document.getElementById("export-lineage-svg-btn"),
  exportLineageJsonBtn: document.getElementById("export-lineage-json-btn"),
  lineageJsonToggle: document.getElementById("lineage-json-toggle"),
  lineageSvgHost: document.getElementById("lineage-svg-host"),
  lineageDetailTable: document.getElementById("lineage-detail-table"),
  lineageJsonView: document.getElementById("lineage-json-view"),
  resetPoliciesBtn: document.getElementById("reset-policies-btn"),
  policyStrictDup: document.getElementById("policy-strict-dup"),
  policyStrictRet: document.getElementById("policy-strict-ret"),
  policyFirstLastFrames: document.getElementById("policy-first-last-frames"),
  policyRejectFmtSpec: document.getElementById("policy-reject-fmt-spec"),
  policySqliteProfile: document.getElementById("policy-sqlite-profile"),
  policyIntersectMode: document.getElementById("policy-intersect-mode"),
  resetLimitsBtn: document.getElementById("reset-limits-btn"),
  limitSourceBytesLabel: document.getElementById("limit-source-bytes-label"),
  limitTokensLabel: document.getElementById("limit-tokens-label"),
  limitAstNodesLabel: document.getElementById("limit-ast-nodes-label"),
  limitParseDepthLabel: document.getElementById("limit-parse-depth-label"),
  limitCallDepthLabel: document.getElementById("limit-call-depth-label"),
  limitExpansionStepsLabel: document.getElementById("limit-expansion-steps-label"),
  limitCteCountLabel: document.getElementById("limit-cte-count-label"),
  limitOutputBytesLabel: document.getElementById("limit-output-bytes-label"),
  limitSourceBytes: document.getElementById("limit-source-bytes"),
  limitTokens: document.getElementById("limit-tokens"),
  limitAstNodes: document.getElementById("limit-ast-nodes"),
  limitParseDepth: document.getElementById("limit-parse-depth"),
  limitCallDepth: document.getElementById("limit-call-depth"),
  limitExpansionSteps: document.getElementById("limit-expansion-steps"),
  limitCteCount: document.getElementById("limit-cte-count"),
  limitOutputBytes: document.getElementById("limit-output-bytes"),
  runBenchBtn: document.getElementById("run-bench-btn"),
  presetCards: document.getElementById("preset-cards"),
  benchSummary: document.getElementById("bench-summary"),
  benchResults: document.getElementById("bench-results"),
};

const state = {
  lang: detectInitialLang(),
  activeTab: "compiler",
  loadedFromShare: false,
  worker: null,
  workerGen: 0,
  workerReady: false,
  workerTimedOut: false,
  pendingOnReady: new Map(),
  reqSeq: 0,
  docVersion: 0,
  importSeq: 0,
  debounceTimer: null,
  copyResetTimer: null,
  shareResetTimer: null,
  pending: new Map(),
  latestReqByKind: {
    analyze: 0,
    format: 0,
    compile_all: 0,
    benchmark: 0,
  },
  presets: [],
  limitsDefault: {
    parse: {
      max_source_bytes: 1048576,
      max_tokens: 100000,
      max_ast_nodes: 100000,
      max_parse_depth: 128,
    },
    max_call_depth: 32,
    max_expansion_steps: 4096,
    max_cte_count: 128,
    max_output_bytes: 4194304,
  },
  limitsCeiling: {
    max_source_bytes: 2097152,
    max_tokens: 1000000,
    max_ast_nodes: 1000000,
    max_parse_depth: 512,
    max_call_depth: 256,
    max_expansion_steps: 100000,
    max_cte_count: 256,
    max_output_bytes: 16777216,
  },
  lastStatus: { key: "status.initializing", params: null, tone: "muted" },
  lastBanner: null,
  lastAnalyze: null,
  lastAnalyzeDurationMs: 0,
  lastAnalyzeDocVersion: -1,
  lastAnalyzeOptionsHash: "",
  lastCompare: null,
  lastBenchmark: null,
  lastBenchmarkTotalMs: 0,
  benchRunning: false,
  lastError: null,
  lastErrorSpan: null,
  lastErrorDocVersion: -1,
  selectedLineageNodeId: null,
  compareOpen: false,
};

function msg(key, params) {
  return t(state.lang, key, params);
}

function clearChildren(el) {
  while (el.firstChild) {
    el.removeChild(el.firstChild);
  }
}

function makeEl(tag, className, text) {
  const el = document.createElement(tag);
  if (className) {
    el.className = className;
  }
  if (text !== undefined && text !== null) {
    el.textContent = String(text);
  }
  return el;
}

function makeSvgEl(tag, attrs) {
  const el = document.createElementNS(SVG_NS, tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      el.setAttribute(k, String(v));
    }
  }
  return el;
}

function parseIntField(inputEl) {
  const raw = inputEl.value.trim();
  if (raw === "") {
    return 0;
  }
  const parsed = Number(raw);
  if (!Number.isFinite(parsed) || !Number.isInteger(parsed)) {
    return -1;
  }
  return parsed;
}

function getCurrentOptions() {
  const target = dom.dialectSelect.value;
  const compact = dom.compactToggle.checked;
  const signatureComment = dom.signatureToggle.checked;
  const limits = {
    max_source_bytes: parseIntField(dom.limitSourceBytes),
    max_tokens: parseIntField(dom.limitTokens),
    max_ast_nodes: parseIntField(dom.limitAstNodes),
    max_parse_depth: parseIntField(dom.limitParseDepth),
    max_call_depth: parseIntField(dom.limitCallDepth),
    max_expansion_steps: parseIntField(dom.limitExpansionSteps),
    max_cte_count: parseIntField(dom.limitCteCount),
    max_output_bytes: parseIntField(dom.limitOutputBytes),
  };
  const policies = normalizePolicies({
    semantic: {
      strict_duplicate_aliases: dom.policyStrictDup.checked,
      strict_return_types: dom.policyStrictRet.checked,
      first_last_explicit_frames: dom.policyFirstLastFrames.checked,
    },
    sql: {
      reject_format_specifiers: dom.policyRejectFmtSpec.checked,
      sqlite_profile: dom.policySqliteProfile.value,
      intersect_mode: dom.policyIntersectMode.value,
    },
  });
  const optionsHash = JSON.stringify([target, compact, signatureComment, limits, policies]);
  return {
    target,
    compact,
    signatureComment,
    limits,
    policies,
    maxSourceBytes: limits.max_source_bytes,
    maxExpansionSteps: limits.max_expansion_steps,
    maxCteCount: limits.max_cte_count,
    optionsHash,
  };
}

function applyPoliciesToDom(rawPolicies) {
  const norm = normalizePolicies(rawPolicies);
  dom.policyStrictDup.checked = norm.semantic.strict_duplicate_aliases;
  dom.policyStrictRet.checked = norm.semantic.strict_return_types;
  dom.policyFirstLastFrames.checked = norm.semantic.first_last_explicit_frames;
  dom.policyRejectFmtSpec.checked = norm.sql.reject_format_specifiers;
  dom.policySqliteProfile.value = norm.sql.sqlite_profile;
  dom.policyIntersectMode.value = norm.sql.intersect_mode;
}

function setStatus(key, tone, params = null) {
  state.lastStatus = { key, params, tone };
  dom.statusPill.textContent = msg(key, params);
  dom.statusPill.dataset.tone = tone;
}

function setStageStatus(el, stateKind) {
  if (stateKind === "ok") {
    el.textContent = msg("xray.stageOk");
    el.dataset.tone = "ok";
  } else if (stateKind === "failed") {
    el.textContent = msg("xray.stageFailed");
    el.dataset.tone = "error";
  } else {
    el.textContent = msg("xray.stageSkipped");
    el.dataset.tone = "muted";
  }
}

function setControlsEnabled(enabled) {
  dom.formatBtn.disabled = !enabled;
  dom.runBtn.disabled = !enabled;
  dom.compareDialectsBtn.disabled = !enabled;
  dom.runBenchBtn.disabled = !enabled;
}

function renderBannerState() {
  if (!state.lastBanner) {
    dom.setupBanner.classList.add("hidden");
    dom.timeoutBanner.classList.add("hidden");
    return;
  }
  if (state.lastBanner.kind === "timeout") {
    dom.setupBanner.classList.add("hidden");
    dom.timeoutBanner.classList.remove("hidden");
    dom.timeoutBannerMsg.textContent = msg("banner.timeoutMsg", {
      kind: state.lastBanner.reqKind,
      ms: WATCHDOG_TIMEOUT_MS,
    });
    return;
  }
  dom.timeoutBanner.classList.add("hidden");
  dom.setupBanner.classList.remove("hidden");
  if (state.lastBanner.kind === "worker_start") {
    dom.setupBannerTitle.textContent = msg("banner.workerStartTitle");
    dom.setupBannerDesc.textContent = msg("banner.workerStartDesc", {
      message: state.lastBanner.detail,
    });
  } else if (state.lastBanner.kind === "worker_load") {
    dom.setupBannerTitle.textContent = msg("banner.workerLoadTitle");
    dom.setupBannerDesc.textContent = msg("banner.workerLoadDesc", {
      message: state.lastBanner.detail,
    });
  } else if (state.lastBanner.kind === "bundle_missing") {
    dom.setupBannerTitle.textContent = msg("banner.bundleMissingTitle");
    dom.setupBannerDesc.textContent =
      state.lastBanner.detail || msg("banner.bundleMissingDesc");
  }
}

function renderLimitLabels() {
  applyLimitMetadataToDom(dom, state.lang, state.limitsDefault, state.limitsCeiling);
}

function updateCompareToggleLabel() {
  dom.compareDialectsBtn.textContent = msg(
    state.compareOpen ? "sql.compareBtnActive" : "sql.compareBtn"
  );
  dom.compareDialectsBtn.setAttribute("aria-expanded", state.compareOpen ? "true" : "false");
}

function updateEditorChrome() {
  const text = dom.editor.value;
  paintSource(text);
  markLine();
  syncPreset();
  const lineCount = text.length === 0 ? 1 : text.split("\n").length;
  const bytes = new TextEncoder().encode(text).length;
  const metaKey = lineCount === 1 ? "editor.metaSingle" : "editor.meta";
  dom.editorMeta.textContent = msg(metaKey, {
    lines: lineCount,
    bytes,
  });
  const nums = [];
  for (let i = 1; i <= lineCount; i += 1) {
    nums.push(String(i));
  }
  dom.lineNumbers.textContent = nums.join("\n");
}

function applyLanguage(newLang) {
  state.lang = saveLang(newLang);
  document.documentElement.lang = state.lang === "zh" ? "zh-CN" : "en";
  document.title = msg("page.title");

  for (const btn of dom.langSwitcher.querySelectorAll(".seg-option")) {
    const active = btn.dataset.lang === state.lang;
    btn.classList.toggle("active", active);
    btn.setAttribute("aria-checked", active ? "true" : "false");
  }

  for (const el of document.querySelectorAll("[data-i18n]")) {
    const key = el.getAttribute("data-i18n");
    if (key) {
      el.textContent = msg(key);
    }
  }
  for (const el of document.querySelectorAll("[data-i18n-aria]")) {
    const key = el.getAttribute("data-i18n-aria");
    if (key) {
      el.setAttribute("aria-label", msg(key));
    }
  }
  for (const el of document.querySelectorAll("[data-i18n-placeholder]")) {
    const key = el.getAttribute("data-i18n-placeholder");
    if (key) {
      el.setAttribute("placeholder", msg(key));
    }
  }
  for (const el of document.querySelectorAll("[data-i18n-title]")) {
    const key = el.getAttribute("data-i18n-title");
    if (key) {
      el.setAttribute("title", msg(key));
    }
  }

  if (state.copyResetTimer !== null) {
    clearTimeout(state.copyResetTimer);
    state.copyResetTimer = null;
  }
  dom.copySqlBtn.textContent = msg("sql.copyBtn");
  if (state.shareResetTimer !== null) {
    clearTimeout(state.shareResetTimer);
    state.shareResetTimer = null;
  }
  dom.shareBtn.textContent = msg("toolbar.share");
  updateCompareToggleLabel();
  renderLimitLabels();

  updateEditorChrome();
  setStatus(state.lastStatus.key, state.lastStatus.tone, state.lastStatus.params);
  renderBannerState();

  if (state.presets.length > 0) {
    renderPresetLibrary();
  }
  if (state.lastAnalyze) {
    renderAnalyzeResult(
      state.lastAnalyze,
      state.lastAnalyzeDurationMs,
      state.lastAnalyzeDocVersion,
      state.lastAnalyzeOptionsHash,
      true
    );
  } else {
    dom.cteCountBadge.textContent = msg("sql.cteCount", { count: 0 });
    renderHighlightedSql(dom.sqlOutput, "");
    renderAstTree(dom.plTreeView, null);
    renderRqGraph(dom.rqGraphView, null);
    renderSqlPlanCards(dom.planCardsView, null);
    renderLineageView(null);
    setStageStatus(dom.plStatusBadge, "skipped");
    setStageStatus(dom.rqStatusBadge, "skipped");
    setStageStatus(dom.planStatusBadge, "skipped");
  }
  if (state.lastError) {
    renderDiagnostic(state.lastError, state.lastErrorDocVersion);
  }
  if (state.lastCompare) {
    renderCompareResults(state.lastCompare);
  }
  if (state.lastBenchmark) {
    renderBenchmarkResults(state.lastBenchmark, state.lastBenchmarkTotalMs, state.benchRunning);
  }
  if (state.benchRunning) {
    dom.benchSummary.textContent = msg("lab.benchRunning");
  }
}

function formatJsonBudgeted(value) {
  if (value === null || value === undefined) {
    return "null";
  }
  const full = JSON.stringify(value, null, 2);
  if (full.length <= MAX_JSON_PREVIEW_CHARS) {
    return full;
  }
  const omitted = full.length - MAX_JSON_PREVIEW_CHARS;
  return `${full.slice(0, MAX_JSON_PREVIEW_CHARS)}${msg("json.truncated", { omitted })}`;
}

function renderHighlightedSql(
  preEl,
  sqlText,
  maxHighlightChars = MAX_SQL_HIGHLIGHT_CHARS,
  maxPreviewChars = MAX_SQL_PREVIEW_CHARS
) {
  clearChildren(preEl);
  if (!sqlText) {
    preEl.appendChild(makeEl("span", "empty-state", msg("sql.empty")));
    return;
  }
  if (sqlText.length > maxHighlightChars) {
    const truncated = sqlText.length > maxPreviewChars;
    const body = truncated ? sqlText.slice(0, maxPreviewChars) : sqlText;
    const notice = truncated
      ? msg("sql.truncatedNotice", { preview: maxPreviewChars, total: sqlText.length })
      : msg("sql.plainNotice", { total: sqlText.length, limit: maxHighlightChars });
    preEl.appendChild(document.createTextNode(body + notice));
    return;
  }
  const frag = document.createDocumentFragment();
  const len = sqlText.length;
  let i = 0;

  while (i < len) {
    const ch = sqlText[i];

    // Line comment `-- ...`
    if (ch === "-" && i + 1 < len && sqlText[i + 1] === "-") {
      let j = i + 2;
      while (j < len && sqlText[j] !== "\n") {
        j += 1;
      }
      frag.appendChild(makeEl("span", "tok-comment", sqlText.slice(i, j)));
      i = j;
      continue;
    }

    // Single-quoted string literal
    if (ch === "'") {
      let j = i + 1;
      while (j < len) {
        if (sqlText[j] === "'" && sqlText[j + 1] === "'") {
          j += 2;
        } else if (sqlText[j] === "'") {
          j += 1;
          break;
        } else {
          j += 1;
        }
      }
      frag.appendChild(makeEl("span", "tok-str", sqlText.slice(i, j)));
      i = j;
      continue;
    }

    // Quoted identifier `"..."` or `` `...` ``
    if (ch === '"' || ch === "`") {
      const q = ch;
      let j = i + 1;
      while (j < len) {
        if (sqlText[j] === "\\" && j + 1 < len) {
          j += 2;
        } else if (sqlText[j] === q && sqlText[j + 1] === q) {
          j += 2;
        } else if (sqlText[j] === q) {
          j += 1;
          break;
        } else {
          j += 1;
        }
      }
      frag.appendChild(makeEl("span", "tok-ident", sqlText.slice(i, j)));
      i = j;
      continue;
    }

    // Numbers
    if (ch >= "0" && ch <= "9") {
      let j = i + 1;
      while (j < len && /[0-9._eE+-]/.test(sqlText[j])) {
        j += 1;
      }
      frag.appendChild(makeEl("span", "tok-num", sqlText.slice(i, j)));
      i = j;
      continue;
    }

    // Identifiers / SQL Keywords
    if (/[A-Za-z_]/.test(ch)) {
      let j = i + 1;
      while (j < len && /[A-Za-z0-9_]/.test(sqlText[j])) {
        j += 1;
      }
      const word = sqlText.slice(i, j);
      if (sqlText[j] === "(" && !["IN", "AS", "OVER"].includes(word.toUpperCase())) {
        frag.appendChild(makeEl("span", "tok-fn", word));
      } else if (SQL_KEYWORDS.has(word.toUpperCase())) {
        frag.appendChild(makeEl("span", "tok-kw", word));
      } else {
        frag.appendChild(document.createTextNode(word));
      }
      i = j;
      continue;
    }

    frag.appendChild(document.createTextNode(ch));
    i += 1;
  }

  preEl.appendChild(frag);
}

function isCurrentAnalyzeFresh() {
  const opts = getCurrentOptions();
  return (
    state.lastAnalyze !== null &&
    state.lastAnalyzeDocVersion === state.docVersion &&
    state.lastAnalyzeOptionsHash === opts.optionsHash
  );
}

function downloadTextFile(filename, content, mimeType) {
  const blob = new Blob([content], { type: mimeType });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  a.href = url;
  a.download = filename;
  a.style.display = "none";
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function showTransientShareLabel(key) {
  if (state.shareResetTimer !== null) {
    clearTimeout(state.shareResetTimer);
  }
  dom.shareBtn.textContent = msg(key);
  state.shareResetTimer = setTimeout(() => {
    state.shareResetTimer = null;
    dom.shareBtn.textContent = msg("toolbar.share");
  }, 1800);
}

function invalidateStaleOutputActions() {
  state.lastError = null;
  state.lastErrorSpan = null;
  state.lastErrorDocVersion = -1;
  dom.diagJumpBtn.classList.add("hidden");
  dom.copySqlBtn.disabled = true;
  dom.exportSqlBtn.disabled = true;
  dom.exportLineageSvgBtn.disabled = true;
  dom.exportLineageJsonBtn.disabled = true;
}

function renderDiagnostic(err, docVersion) {
  state.lastError = err || null;
  if (!err) {
    dom.diagPanel.classList.add("hidden");
    state.lastErrorSpan = null;
    state.lastErrorDocVersion = -1;
    return;
  }
  dom.diagPanel.classList.remove("hidden");
  dom.diagCode.textContent = `${err.stage || "error"}[${err.code || "error"}]`;
  dom.diagMessage.textContent = err.message || msg("diag.unknownError");

  if (err.hint) {
    dom.diagHint.textContent = `${msg("diag.hintPrefix")}${err.hint}`;
    dom.diagHint.classList.remove("hidden");
  } else {
    dom.diagHint.classList.add("hidden");
  }

  if (err.rendered) {
    dom.diagRendered.textContent = err.rendered;
    dom.diagRendered.classList.remove("hidden");
  } else {
    dom.diagRendered.classList.add("hidden");
  }

  if (err.span && typeof err.span.utf16_start === "number" && docVersion === state.docVersion) {
    state.lastErrorSpan = err.span;
    state.lastErrorDocVersion = docVersion;
    dom.diagLoc.textContent = msg("diag.loc", {
      line: err.span.start_line,
      col: err.span.start_col,
      uStart: err.span.utf16_start,
      uEnd: err.span.utf16_end,
      bStart: err.span.byte_start,
      bEnd: err.span.byte_end,
    });
    dom.diagJumpBtn.classList.remove("hidden");
  } else {
    state.lastErrorSpan = null;
    state.lastErrorDocVersion = -1;
    dom.diagLoc.textContent = msg("diag.noSpan");
    dom.diagJumpBtn.classList.add("hidden");
  }
}

function jumpToLastErrorSpan() {
  const sp = state.lastErrorSpan;
  if (!sp || state.lastErrorDocVersion !== state.docVersion) {
    return;
  }
  const len = dom.editor.value.length;
  const start = Math.max(0, Math.min(len, sp.utf16_start));
  const end = Math.max(
    start,
    Math.min(len, sp.utf16_end > start ? sp.utf16_end : Math.min(len, start + 1))
  );
  dom.editor.focus();
  dom.editor.setSelectionRange(start, end);
  markLine();
  const row = parseFloat(dom.editor.style.getPropertyValue("--row"));
  dom.editor.scrollTop = Math.max(0, row - dom.editor.clientHeight / 2);
}

// ---------- View 2A: PL AST Budgeted Collapsible Tree ----------

function renderAstTree(container, plAst) {
  clearChildren(container);
  if (!plAst) {
    container.appendChild(makeEl("div", "empty-state", msg("xray.plEmpty")));
    return;
  }
  const budget = { count: 0, truncated: false };

  function buildNode(label, value, depth) {
    if (budget.count >= MAX_TREE_NODES) {
      budget.truncated = true;
      return null;
    }
    budget.count += 1;

    if (value === null || typeof value !== "object") {
      return makeEl("div", "tree-leaf", `${label}: ${JSON.stringify(value)}`);
    }

    const isArr = Array.isArray(value);
    const entries = isArr ? value.map((v, idx) => [String(idx), v]) : Object.entries(value);
    const details = makeEl("details", "tree-node");
    if (depth < 2) {
      details.open = true;
    }
    const kindHint = !isArr && typeof value.kind === "string" ? ` (${value.kind})` : "";
    const summaryText = isArr
      ? `${label} [${entries.length}]`
      : `${label}${kindHint} {${entries.length}}`;
    details.appendChild(makeEl("summary", null, summaryText));

    for (const [k, v] of entries) {
      const child = buildNode(k, v, depth + 1);
      if (!child) {
        break;
      }
      details.appendChild(child);
    }
    return details;
  }

  const root = buildNode("program", plAst, 0);
  if (root) {
    container.appendChild(root);
  }
  if (budget.truncated) {
    container.appendChild(
      makeEl("div", "empty-state", msg("xray.treeCapped", { max: MAX_TREE_NODES }))
    );
  }
}

// ---------- View 2B: RQ Relational Graph (Architectural Blueprint SVG) ----------

function renderRqGraph(container, rqIr) {
  clearChildren(container);
  if (!rqIr) {
    container.appendChild(makeEl("div", "empty-state", msg("xray.rqEmpty")));
    return;
  }

  const { nodes, edges } = extractRqGraph(rqIr);
  const nodeWidth = 192;
  const nodeHeight = 56;
  const colGap = 112;
  const rowGap = 24;
  const padX = 20;
  const padY = 28;

  const layers = new Map();
  for (const n of nodes) {
    layers.set(n.key, 0);
  }
  for (let iter = 0; iter < nodes.length; iter += 1) {
    let changed = false;
    for (const e of edges) {
      if (e.isLoopBack || e.from === e.to) {
        continue;
      }
      const nextLayer = (layers.get(e.from) || 0) + 1;
      if (nextLayer > (layers.get(e.to) || 0)) {
        layers.set(e.to, nextLayer);
        changed = true;
      }
    }
    if (!changed) {
      break;
    }
  }

  const byLayer = new Map();
  let maxLayer = 0;
  for (const n of nodes) {
    const l = layers.get(n.key) || 0;
    if (l > maxLayer) {
      maxLayer = l;
    }
    if (!byLayer.has(l)) {
      byLayer.set(l, []);
    }
    byLayer.get(l).push(n);
  }

  const pos = new Map();
  let maxRows = 1;
  for (const [l, list] of byLayer.entries()) {
    if (list.length > maxRows) {
      maxRows = list.length;
    }
    list.forEach((n, idx) => {
      pos.set(n.key, {
        x: padX + l * (nodeWidth + colGap),
        y: padY + idx * (nodeHeight + rowGap),
      });
    });
  }

  const svgWidth = Math.max(440, padX * 2 + (maxLayer + 1) * nodeWidth + maxLayer * colGap);
  const svgHeight = Math.max(
    156,
    padY * 2 + maxRows * nodeHeight + Math.max(0, maxRows - 1) * rowGap + 24
  );

  const svg = makeSvgEl("svg", {
    width: svgWidth,
    height: svgHeight,
    viewBox: `0 0 ${svgWidth} ${svgHeight}`,
    role: "img",
    "aria-label": msg("xray.rqAria"),
  });

  const defs = makeSvgEl("defs");
  const marker = makeSvgEl("marker", {
    id: "rq-arrow",
    viewBox: "0 0 10 10",
    refX: "8",
    refY: "5",
    markerWidth: "6",
    markerHeight: "6",
    orient: "auto-start-reverse",
  });
  marker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#0b5d69" }));
  defs.appendChild(marker);

  const loopMarker = makeSvgEl("marker", {
    id: "rq-loop-arrow",
    viewBox: "0 0 10 10",
    refX: "8",
    refY: "5",
    markerWidth: "6",
    markerHeight: "6",
    orient: "auto-start-reverse",
  });
  loopMarker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#5b34b0" }));
  defs.appendChild(loopMarker);
  svg.appendChild(defs);

  for (const e of edges) {
    const p1 = pos.get(e.from);
    const p2 = pos.get(e.to);
    if (!p1 || !p2) {
      continue;
    }
    if (e.from === e.to) {
      const cx = p1.x + nodeWidth / 2;
      const topY = p1.y;
      const d = `M ${cx - 24} ${topY} C ${cx - 32} ${topY - 28}, ${cx + 32} ${topY - 28}, ${cx + 24} ${topY}`;
      svg.appendChild(
        makeSvgEl("path", {
          d,
          fill: "none",
          stroke: "#5b34b0",
          "stroke-width": "1.6",
          "stroke-dasharray": "4 3",
          "marker-end": "url(#rq-loop-arrow)",
        })
      );
      const lbl = makeSvgEl("text", {
        x: cx,
        y: topY - 18,
        "text-anchor": "middle",
        fill: "#5b34b0",
        "font-size": "11.5",
        "font-family": "monospace",
      });
      lbl.textContent = e.label;
      svg.appendChild(lbl);
      continue;
    }

    const x1 = p1.x + nodeWidth;
    const y1 = p1.y + nodeHeight / 2;
    const x2 = p2.x;
    const y2 = p2.y + nodeHeight / 2;
    const midX = (x1 + x2) / 2;
    const d = `M ${x1} ${y1} C ${midX} ${y1}, ${midX} ${y2}, ${x2} ${y2}`;
    svg.appendChild(
      makeSvgEl("path", {
        d,
        fill: "none",
        stroke: e.isLoopBack ? "#5b34b0" : "#0b5d69",
        "stroke-width": "1.6",
        "stroke-dasharray": e.isLoopBack ? "4 3" : "none",
        "marker-end": e.isLoopBack ? "url(#rq-loop-arrow)" : "url(#rq-arrow)",
      })
    );
    const lbl = makeSvgEl("text", {
      x: midX,
      y: (y1 + y2) / 2 - 6,
      "text-anchor": "middle",
      fill: "#334155",
      "font-size": "11.5",
      "font-family": "monospace",
    });
    lbl.textContent = e.label;
    svg.appendChild(lbl);
  }

  for (const n of nodes) {
    const p = pos.get(n.key);
    const fill = n.isMain ? "#e8f3f5" : n.kind === "loop" ? "#f3effb" : "#eaf6ef";
    const stroke = n.isMain ? "#0b5d69" : n.kind === "loop" ? "#5b34b0" : "#126b42";
    const g = makeSvgEl("g");
    g.appendChild(
      makeSvgEl("rect", {
        x: p.x,
        y: p.y,
        width: nodeWidth,
        height: nodeHeight,
        rx: "6",
        fill,
        stroke,
        "stroke-width": "1.5",
      })
    );
    const t1 = makeSvgEl("text", {
      x: p.x + 12,
      y: p.y + 23,
      fill: "#111822",
      "font-size": "13",
      "font-weight": "700",
      "font-family": "monospace",
    });
    const titleText = n.preferCte ? `${n.title} [CTE]` : n.title;
    t1.textContent = titleText.length > 22 ? `${titleText.slice(0, 21)}…` : titleText;
    g.appendChild(t1);

    const t2 = makeSvgEl("text", {
      x: p.x + 12,
      y: p.y + 42,
      fill: "#495869",
      "font-size": "11.5",
      "font-family": "monospace",
    });
    t2.textContent = n.subtitle.length > 24 ? `${n.subtitle.slice(0, 23)}…` : n.subtitle;
    g.appendChild(t2);
    svg.appendChild(g);
  }

  container.appendChild(svg);

  const summary = makeEl(
    "div",
    "meta-text svg-summary",
    msg("xray.rqSummary", {
      tables: (rqIr.tables || []).length,
      columns: (rqIr.columns || []).length,
      edges: edges.length,
    })
  );
  container.appendChild(summary);
}

// ---------- View 2C: CTE Anchor Split Plan ----------

function renderSqlPlanCards(container, sqlPlan) {
  clearChildren(container);
  if (!sqlPlan) {
    container.appendChild(makeEl("div", "empty-state", msg("xray.planEmpty")));
    return;
  }

  const ctes = Array.isArray(sqlPlan.ctes) ? sqlPlan.ctes : [];
  const metaBar = makeEl("div", "plan-meta-bar");
  metaBar.appendChild(
    makeEl(
      "div",
      "meta-text",
      msg("xray.planMeta", {
        dialect: sqlPlan.dialect,
        ctes: ctes.length,
        recursive: sqlPlan.is_recursive
          ? msg("xray.planRecursiveYes")
          : msg("xray.planRecursiveNo"),
      })
    )
  );
  metaBar.appendChild(makeEl("p", null, msg("xray.planNote")));
  container.appendChild(metaBar);

  ctes.forEach((cte, idx) => {
    const block = makeEl("section", "plan-stage");
    const head = makeEl("div", "plan-stage-head");
    head.appendChild(makeEl("strong", null, msg("xray.cteTitle", { index: idx + 1, name: cte.name })));

    const tags = [];
    if (cte.materialized) {
      tags.push(msg("xray.cteMaterialized"));
    }
    tags.push(msg("xray.cteFragment"));
    head.appendChild(makeEl("span", "meta-text", tags.join(" · ")));
    block.appendChild(head);

    const pre = makeEl("pre");
    renderHighlightedSql(pre, cte.sql);
    block.appendChild(pre);
    container.appendChild(block);
  });

  const mainBlock = makeEl("section", "plan-stage");
  const mainHead = makeEl("div", "plan-stage-head");
  mainHead.appendChild(makeEl("strong", null, msg("xray.mainBodyTitle")));
  mainHead.appendChild(makeEl("span", "meta-accent", msg("xray.mainBodyTag")));
  mainBlock.appendChild(mainHead);
  const mainPre = makeEl("pre");
  renderHighlightedSql(mainPre, sqlPlan.main_sql);
  mainBlock.appendChild(mainPre);
  container.appendChild(mainBlock);
}

// ---------- View 3: Column Lineage Graph (Strict node_id + edges traversal) ----------

function formatLineageNodeLabel(node) {
  if (!node) {
    return "?";
  }
  if (node.kind === "source_column") {
    const tableStr =
      Array.isArray(node.table_path) && node.table_path.length > 0
        ? node.table_path.join(".")
        : node.source_kind || "source";
    const colStr = node.is_wildcard ? "*" : node.name || msg("lineage.anon");
    const aliasStr = node.table_alias ? ` [${node.table_alias}]` : "";
    return `${tableStr}.${colStr}${aliasStr}`;
  }
  if (node.kind === "relation_input") {
    const tableStr =
      Array.isArray(node.table_path) && node.table_path.length > 0
        ? node.table_path.join(".")
        : node.source_kind || "relation";
    const aliasStr = node.table_alias ? ` [${node.table_alias}]` : "";
    return `${tableStr}.*${aliasStr}`;
  }
  if (node.kind === "output_column") {
    const idx = typeof node.output_index === "number" ? `#${node.output_index} ` : "";
    return `${idx}${node.is_wildcard ? "*" : node.name || msg("lineage.anon")}`;
  }
  const cidStr = typeof node.cid === "number" ? ` (c${node.cid})` : "";
  return `${node.is_wildcard ? "*" : node.name || msg("lineage.expr")}${cidStr}`;
}

function renderLineageSvg(host, detailHost, lineage, selectedCol) {
  clearChildren(host);
  clearChildren(detailHost);
  dom.lineageSelectedTags.textContent = "";

  if (!lineage || !selectedCol) {
    dom.lineageSelectedTitle.textContent = msg("lineage.noneSelected");
    dom.exportLineageSvgBtn.disabled = true;
    host.appendChild(makeEl("div", "empty-state", msg("lineage.emptyPrompt")));
    return;
  }

  const colName = selectedCol.is_wildcard ? "*" : selectedCol.name || msg("lineage.anon");
  dom.lineageSelectedTitle.textContent = msg("lineage.selectedTitle", {
    index: selectedCol.index,
    name: colName,
    nodeId: selectedCol.node_id,
  });

  const metaParts = [];
  if (Array.isArray(selectedCol.transforms) && selectedCol.transforms.length > 0) {
    metaParts.push(`${msg("lineage.transformsPrefix")}${selectedCol.transforms.join(", ")}`);
  }
  if (selectedCol.is_opaque) {
    metaParts.push(msg("lineage.opaque"));
  }
  if (selectedCol.is_incomplete) {
    metaParts.push(msg("lineage.incomplete"));
  }
  dom.lineageSelectedTags.textContent = metaParts.join(" · ");

  const { nodeById, subNodes, subEdges } = buildLineageSubgraph(lineage, selectedCol.node_id);

  const depthMap = new Map();
  for (const n of subNodes) {
    depthMap.set(n.id, 0);
  }
  for (let iter = 0; iter < subNodes.length; iter += 1) {
    let changed = false;
    for (const e of subEdges) {
      if (e.to_node === e.from_node) {
        continue;
      }
      const nextDepth = (depthMap.get(e.to_node) || 0) + 1;
      if (nextDepth > (depthMap.get(e.from_node) || 0) && nextDepth <= subNodes.length) {
        depthMap.set(e.from_node, nextDepth);
        changed = true;
      }
    }
    if (!changed) {
      break;
    }
  }

  let maxCol = 0;
  for (const d of depthMap.values()) {
    if (d > maxCol) {
      maxCol = d;
    }
  }
  depthMap.set(selectedCol.node_id, maxCol);

  const columns = new Map();
  for (const n of subNodes) {
    const c = depthMap.get(n.id) || 0;
    if (!columns.has(c)) {
      columns.set(c, []);
    }
    columns.get(c).push(n);
  }

  const nodeW = 194;
  const nodeH = 68;
  const gapX = 102;
  const gapY = 24;
  const padX = 20;
  const padY = 36;

  // Align inputs with their first consumer to reduce crossed edges.
  const consumer = new Map();
  for (const e of subEdges) {
    if (!consumer.has(e.to_node)) consumer.set(e.to_node, e.from_node);
  }
  const pos = new Map();
  let maxRows = 1;
  for (const list of columns.values()) maxRows = Math.max(maxRows, list.length);
  for (const c of [...columns.keys()].sort((a, b) => b - a)) {
    const list = columns.get(c);
    const row = (node) => pos.get(consumer.get(node.id))?.y ?? 0;
    list.sort((a, b) => row(a) - row(b) || a.id - b.id);
    list.forEach((n, idx) => {
      pos.set(n.id, {
        x: padX + c * (nodeW + gapX),
        y: padY + (idx + (maxRows - list.length) / 2) * (nodeH + gapY),
      });
    });
  }

  const svgW = Math.max(460, padX * 2 + (maxCol + 1) * nodeW + maxCol * gapX);
  const svgH = Math.max(168, padY * 2 + maxRows * nodeH + Math.max(0, maxRows - 1) * gapY + 20);

  const svg = makeSvgEl("svg", {
    width: svgW,
    height: svgH,
    viewBox: `0 0 ${svgW} ${svgH}`,
    role: "img",
    "aria-label": msg("lineage.svgAria", { name: colName }),
  });

  const defs = makeSvgEl("defs");
  const marker = makeSvgEl("marker", {
    id: "lin-arrow",
    viewBox: "0 0 10 10",
    refX: "8",
    refY: "5",
    markerWidth: "6",
    markerHeight: "6",
    orient: "auto-start-reverse",
  });
  marker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#0b5d69" }));
  defs.appendChild(marker);

  const warnMarker = makeSvgEl("marker", {
    id: "lin-warn-arrow",
    viewBox: "0 0 10 10",
    refX: "8",
    refY: "5",
    markerWidth: "6",
    markerHeight: "6",
    orient: "auto-start-reverse",
  });
  warnMarker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#9a5200" }));
  defs.appendChild(warnMarker);

  const loopMarker = makeSvgEl("marker", {
    id: "lin-loop-arrow",
    viewBox: "0 0 10 10",
    refX: "8",
    refY: "5",
    markerWidth: "6",
    markerHeight: "6",
    orient: "auto-start-reverse",
  });
  loopMarker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#5b34b0" }));
  defs.appendChild(loopMarker);
  svg.appendChild(defs);

  const edges = [];
  for (const e of subEdges) {
    const srcPos = pos.get(e.to_node);
    const dstPos = pos.get(e.from_node);
    if (!srcPos || !dstPos) {
      continue;
    }

    const edge = makeSvgEl("g");
    svg.appendChild(edge);
    edges.push({ edge, from: e.to_node, to: e.from_node });
    const parts = [];
    if (e.via_table_alias) {
      parts.push(`as ${e.via_table_alias}`);
    }
    if (Array.isArray(e.transforms) && e.transforms.length > 0) {
      parts.push(e.transforms.join("+"));
    }
    if (e.role && e.role !== "direct") {
      parts.push(localizeRole(state.lang, e.role));
    }
    const edgeLabel = parts.join(" · ");

    if (e.to_node === e.from_node) {
      const cx = srcPos.x + nodeW / 2;
      const topY = srcPos.y;
      edge.appendChild(
        makeSvgEl("path", {
          d: `M ${cx - 20} ${topY} C ${cx - 28} ${topY - 24}, ${cx + 28} ${topY - 24}, ${cx + 20} ${topY}`,
          fill: "none",
          stroke: "#5b34b0",
          "stroke-width": "1.6",
          "stroke-dasharray": "4 3",
          "marker-end": "url(#lin-loop-arrow)",
        })
      );
      continue;
    }

    const x1 = srcPos.x + nodeW;
    const y1 = srcPos.y + nodeH / 2;
    const x2 = dstPos.x;
    const y2 = dstPos.y + nodeH / 2;
    const midX = (x1 + x2) / 2;
    const isBackEdge = srcPos.x >= dstPos.x;
    const isWindowCtx = e.role === "window_context";
    const pathD = isBackEdge
      ? `M ${srcPos.x + nodeW / 2} ${srcPos.y} C ${srcPos.x + nodeW / 2} ${srcPos.y - 32}, ${dstPos.x + nodeW / 2} ${dstPos.y - 32}, ${dstPos.x + nodeW / 2} ${dstPos.y}`
      : `M ${x1} ${y1} C ${midX} ${y1}, ${midX} ${y2}, ${x2} ${y2}`;

    edge.appendChild(
      makeSvgEl("path", {
        d: pathD,
        fill: "none",
        stroke: isBackEdge ? "#5b34b0" : isWindowCtx ? "#9a5200" : "#0b5d69",
        "stroke-width": "1.7",
        "stroke-dasharray": isBackEdge ? "4 3" : "none",
        "marker-end": isBackEdge
          ? "url(#lin-loop-arrow)"
          : isWindowCtx
            ? "url(#lin-warn-arrow)"
            : "url(#lin-arrow)",
      })
    );

    if (edgeLabel) {
      const lblX = isBackEdge ? (srcPos.x + dstPos.x + nodeW) / 2 : midX;
      const lblY = isBackEdge ? Math.min(srcPos.y, dstPos.y) - 22 : (y1 + y2) / 2 - 8;
      const lbl = makeSvgEl("text", {
        x: lblX,
        y: lblY,
        "text-anchor": "middle",
        fill: "#334155",
        stroke: "#ffffff",
        "stroke-width": "3.5",
        "paint-order": "stroke",
        "font-size": "11.5",
        "font-family": "monospace",
      });
      lbl.textContent = edgeLabel.length > 13 ? edgeLabel.slice(0, 12) + "…" : edgeLabel;
      edge.appendChild(makeSvgEl("title")).textContent = edgeLabel;
      edge.appendChild(lbl);
    }
  }

  const nodes = new Map();
  for (const n of subNodes) {
    const p = pos.get(n.id);
    let fill = "#f8fafc";
    let stroke = "#7b8fa6";
    if (n.kind === "source_column" || n.kind === "relation_input") {
      fill = "#eaf6ef";
      stroke = "#126b42";
    } else if (n.kind === "output_column") {
      fill = "#e8f3f5";
      stroke = "#0b5d69";
    }

    const g = makeSvgEl("g", { class: "node-" + n.kind });
    nodes.set(n.id, g);
    g.appendChild(
      makeSvgEl("rect", {
        x: p.x,
        y: p.y,
        width: nodeW,
        height: nodeH,
        rx: "11",
        fill,
        stroke,
        "stroke-width": n.id === selectedCol.node_id ? "2.2" : "1.4",
      })
    );

    const kindTxt = makeSvgEl("text", {
      x: p.x + 16,
      y: p.y + 24,
      fill: "#495869",
      "font-size": "11.5",
      "font-family": "sans-serif",
    });
    kindTxt.textContent = `${localizeNodeKind(state.lang, n.kind)} · #${n.id}`;
    g.appendChild(kindTxt);

    const lblTxt = makeSvgEl("text", {
      x: p.x + 16,
      y: p.y + 49,
      fill: "#111822",
      "font-size": "12.5",
      "font-weight": "700",
      "font-family": "monospace",
    });
    const fullLabel = formatLineageNodeLabel(n);
    const label = n.table_alias && n.table_alias === n.table_path?.at(-1)
      ? fullLabel.replace(/ \[[^\]]+\]$/, "")
      : fullLabel;
    g.appendChild(makeSvgEl("title")).textContent = fullLabel;
    lblTxt.textContent = label.length > 20 ? label.slice(0, 19) + "…" : label;
    g.appendChild(lblTxt);
    svg.appendChild(g);
  }

  // Traverse each direction separately so siblings stay dimmed.
  const upstream = new Map();
  const downstream = new Map();
  for (const { from, to } of edges) {
    if (!upstream.has(to)) upstream.set(to, []);
    if (!downstream.has(from)) downstream.set(from, []);
    upstream.get(to).push(from);
    downstream.get(from).push(to);
  }
  function trace(start, links) {
    const found = new Set([start]);
    for (const id of found) {
      for (const next of links.get(id) || []) found.add(next);
    }
    return found;
  }
  function highlight(id) {
    const path = id === null ? null : new Set([...trace(id, upstream), ...trace(id, downstream)]);
    for (const [key, node] of nodes) node.classList.toggle("dim", !!path && !path.has(key));
    for (const { edge, from, to } of edges) {
      edge.classList.toggle("dim", !!path && (!path.has(from) || !path.has(to)));
    }
  }
  for (const [id, node] of nodes) {
    node.addEventListener("mouseenter", () => highlight(id));
    node.addEventListener("mouseleave", () => highlight(null));
  }
  host.appendChild(svg);
  graphZoom = null;
  sizeGraph();
  host.scrollTo(0, 0);
  dom.exportLineageSvgBtn.disabled = !isCurrentAnalyzeFresh();

  const table = makeEl("table", "data-table");
  const thead = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const h of [
    msg("lineage.thUpstream"),
    msg("lineage.thDownstream"),
    msg("lineage.thRole"),
    msg("lineage.thTransforms"),
    msg("lineage.thVia"),
  ]) {
    hr.appendChild(makeEl("th", null, h));
  }
  thead.appendChild(hr);
  table.appendChild(thead);

  const tbody = document.createElement("tbody");
  if (subEdges.length === 0) {
    const tr = document.createElement("tr");
    const td = makeEl("td", "empty-state", msg("lineage.constantRow"));
    td.colSpan = 5;
    tr.appendChild(td);
    tbody.appendChild(tr);
  } else {
    for (const e of subEdges) {
      const tr = document.createElement("tr");
      tr.appendChild(
        makeEl("td", "mono-cell", `#${e.to_node} ${formatLineageNodeLabel(nodeById.get(e.to_node))}`)
      );
      tr.appendChild(
        makeEl(
          "td",
          "mono-cell",
          `#${e.from_node} ${formatLineageNodeLabel(nodeById.get(e.from_node))}`
        )
      );
      tr.appendChild(makeEl("td", null, localizeRole(state.lang, e.role)));
      tr.appendChild(makeEl("td", "mono-cell", (e.transforms || []).join(", ") || "-"));
      const via =
        e.via_table_ref_id !== null && e.via_table_ref_id !== undefined
          ? `ref#${e.via_table_ref_id}${e.via_table_alias ? ` (${e.via_table_alias})` : ""}`
          : "-";
      tr.appendChild(makeEl("td", "mono-cell", via));
      tbody.appendChild(tr);
    }
  }
  table.appendChild(tbody);
  detailHost.appendChild(table);
}

function renderLineageView(lineage, detailedLineage = null) {
  clearChildren(dom.lineageColList);
  clearChildren(dom.lineagePredicates);
  if (dom.lineageDetailedList) {
    clearChildren(dom.lineageDetailedList);
  }
  dom.lineageJsonView.textContent = formatJsonBudgeted(detailedLineage || lineage);

  if (!lineage || !Array.isArray(lineage.columns) || lineage.columns.length === 0) {
    state.selectedLineageNodeId = null;
    dom.lineageColList.appendChild(makeEl("div", "empty-state", msg("lineage.emptyList")));
    dom.lineagePredicates.appendChild(makeEl("div", null, msg("lineage.nonePredicates")));
    if (dom.lineageDetailedList) {
      dom.lineageDetailedList.appendChild(makeEl("div", null, msg("lineage.noDetailed")));
    }
    renderLineageSvg(dom.lineageSvgHost, dom.lineageDetailTable, null, null);
    return;
  }

  let selected = lineage.columns.find((c) => c.node_id === state.selectedLineageNodeId);
  if (!selected) {
    selected = lineage.columns[0];
    state.selectedLineageNodeId = selected.node_id;
  }

  for (const col of lineage.columns) {
    const btn = makeEl("button", `col-item${col.node_id === selected.node_id ? " active" : ""}`);
    btn.type = "button";
    btn.dataset.nodeId = String(col.node_id);
    const title = `#${col.index} ${col.is_wildcard ? "*" : col.name || msg("lineage.anon")}`;
    btn.appendChild(makeEl("strong", null, title));
    const srcCount = Array.isArray(col.sources) ? col.sources.length : 0;
    const trText =
      Array.isArray(col.transforms) && col.transforms.length > 0
        ? col.transforms.join(", ")
        : localizeRole(state.lang, "direct");
    btn.appendChild(
      makeEl(
        "span",
        "col-item-sub",
        msg("lineage.colSub", { count: srcCount, transforms: trText, nodeId: col.node_id })
      )
    );
    btn.addEventListener("click", () => {
      state.selectedLineageNodeId = col.node_id;
      renderLineageView(lineage, detailedLineage);
    });
    dom.lineageColList.appendChild(btn);
  }

  const preds = Array.isArray(lineage.predicate_sources) ? lineage.predicate_sources : [];
  const params = Array.isArray(lineage.predicate_params) ? lineage.predicate_params : [];
  if (preds.length === 0 && params.length === 0) {
    dom.lineagePredicates.appendChild(makeEl("div", null, msg("lineage.nonePredicates")));
  } else {
    for (const s of preds) {
      const alias = s.table_alias ? ` [${s.table_alias}]` : "";
      dom.lineagePredicates.appendChild(
        makeEl(
          "div",
          null,
          `• ${s.qualified_name || s.column || "*"}${alias} (${localizeRole(state.lang, s.role)})`
        )
      );
    }
    if (params.length > 0) {
      dom.lineagePredicates.appendChild(
        makeEl("div", null, `${msg("lineage.paramsPrefix")}${params.join(", ")}`)
      );
    }
  }

  if (dom.lineageDetailedList) {
    const fileSources =
      detailedLineage && Array.isArray(detailedLineage.file_sources)
        ? detailedLineage.file_sources
        : [];
    const execDeps =
      detailedLineage && Array.isArray(detailedLineage.execution_dependencies)
        ? detailedLineage.execution_dependencies
        : [];
    if (fileSources.length === 0 && execDeps.length === 0) {
      dom.lineageDetailedList.appendChild(makeEl("div", null, msg("lineage.noDetailed")));
    } else {
      for (const fs of fileSources) {
        const tag = fs.credentials_redacted ? ` [${msg("lineage.fileRedacted")}]` : "";
        dom.lineageDetailedList.appendChild(
          makeEl("div", null, `• ${fs.reader}: ${fs.path}${tag}`)
        );
      }
      for (const dep of execDeps) {
        const opTag = dep.has_opaque_sstring ? ` [${msg("lineage.execOpaque")}]` : "";
        const owner = dep.owner_name || `c${dep.owner_cid}`;
        dom.lineageDetailedList.appendChild(
          makeEl("div", null, `• ${dep.kind} (${dep.operator} -> ${owner})${opTag}`)
        );
      }
    }
  }

  renderLineageSvg(dom.lineageSvgHost, dom.lineageDetailTable, lineage, selected);
}

// ---------- View 1 & View 4 Renderers ----------

function renderAnalyzeResult(payload, durationMs, docVersion, optionsHash, preserveStatus = false) {
  state.lastAnalyze = payload;
  state.lastAnalyzeDurationMs = durationMs;
  state.lastAnalyzeDocVersion = docVersion;
  state.lastAnalyzeOptionsHash = optionsHash;
  dom.latencyPill.textContent = `${durationMs.toFixed(1)} ms`;

  const resolvedDialect = payload.dialect || dom.dialectSelect.value || "sql.generic";
  dom.resolvedDialectBadge.textContent = resolvedDialect;

  const cteCount =
    payload.sql_plan && Array.isArray(payload.sql_plan.ctes) ? payload.sql_plan.ctes.length : 0;
  dom.cteCountBadge.textContent = msg(cteCount === 1 ? "sql.cteCountSingle" : "sql.cteCount", {
    count: cteCount,
  });

  const isRecursive = Boolean(payload.sql_plan && payload.sql_plan.is_recursive);
  dom.recursiveSep.classList.toggle("hidden", !isRecursive);
  dom.recursiveBadge.classList.toggle("hidden", !isRecursive);

  const fullSql = payload.sql_plan && payload.sql_plan.full_sql ? payload.sql_plan.full_sql : payload.sql;
  renderHighlightedSql(dom.sqlOutput, fullSql, MAX_SQL_HIGHLIGHT_CHARS, MAX_SQL_PREVIEW_CHARS);

  const opts = getCurrentOptions();
  const isFresh = docVersion === state.docVersion && optionsHash === opts.optionsHash;
  dom.copySqlBtn.disabled = !fullSql || !isFresh;
  dom.exportSqlBtn.disabled = !fullSql || !isFresh;
  dom.exportLineageJsonBtn.disabled = !(payload.lineage && isFresh);

  if (!preserveStatus) {
    if (payload.ok) {
      setStatus("status.compiled", "ok");
      renderDiagnostic(null, docVersion);
    } else {
      setStatus("status.errorStage", "error", { stage: payload.stage || "failed" });
      renderDiagnostic(payload.error, docVersion);
    }
  }

  setStageStatus(dom.plStatusBadge, payload.pl_ast ? "ok" : "failed");
  renderAstTree(dom.plTreeView, payload.pl_ast);
  dom.plJsonView.textContent = formatJsonBudgeted(payload.pl_ast);

  setStageStatus(
    dom.rqStatusBadge,
    payload.rq_ir ? "ok" : payload.pl_ast ? "failed" : "skipped"
  );
  renderRqGraph(dom.rqGraphView, payload.rq_ir);
  dom.rqJsonView.textContent = formatJsonBudgeted(payload.rq_ir);

  setStageStatus(
    dom.planStatusBadge,
    payload.sql_plan ? "ok" : payload.rq_ir ? "failed" : "skipped"
  );
  renderSqlPlanCards(dom.planCardsView, payload.sql_plan);
  dom.planJsonView.textContent = formatJsonBudgeted(payload.sql_plan);

  renderLineageView(payload.lineage, payload.detailed_lineage || null);
}

function renderCompareResults(payload) {
  state.lastCompare = payload;
  clearChildren(dom.compareGrid);
  if (!payload || !payload.ok) {
    const errMsg = payload && payload.error ? payload.error.message : msg("compare.failed");
    dom.compareGrid.appendChild(makeEl("div", "empty-state", errMsg));
    return;
  }

  for (const item of payload.results || []) {
    const block = makeEl("article", "compare-item");
    const head = makeEl("div", "compare-item-head");
    head.appendChild(makeEl("strong", null, item.dialect));
    if (item.ok) {
      const key = item.is_recursive
        ? item.cte_count === 1
          ? "compare.cteRecMetaSingle"
          : "compare.cteRecMeta"
        : item.cte_count === 1
          ? "compare.cteMetaSingle"
          : "compare.cteMeta";
      const meta = makeEl("span", "stage-status", msg(key, { count: item.cte_count }));
      meta.dataset.tone = "ok";
      head.appendChild(meta);
    } else {
      const errSpan = makeEl(
        "span",
        "stage-status",
        item.error ? item.error.code : "error"
      );
      errSpan.dataset.tone = "error";
      head.appendChild(errSpan);
    }
    block.appendChild(head);

    const pre = makeEl("pre");
    if (item.ok) {
      renderHighlightedSql(
        pre,
        item.sql,
        MAX_COMPARE_HIGHLIGHT_CHARS,
        MAX_COMPARE_PREVIEW_CHARS
      );
    } else {
      pre.textContent = item.error ? item.error.message : msg("compare.compileError");
    }
    block.appendChild(pre);
    dom.compareGrid.appendChild(block);
  }
}

function renderPresetLibrary() {
  clearChildren(dom.presetSelect);
  const custom = makeEl("option", null, msg("view.custom"));
  custom.disabled = true;
  custom.value = "";
  dom.presetSelect.appendChild(custom);
  clearChildren(dom.presetCards);

  for (const preset of state.presets) {
    const loc = localizePreset(state.lang, preset);

    const opt = makeEl("option", null, loc.title);
    opt.value = preset.id;
    dom.presetSelect.appendChild(opt);

    const item = makeEl("article", "preset-item");
    item.appendChild(makeEl("h3", "preset-item-title", loc.title));

    const metaText = preset.expect_blocked
      ? msg("lab.guardrailLabel", { dialect: preset.default_dialect })
      : preset.default_dialect;
    item.appendChild(
      makeEl(
        "div",
        `preset-item-meta${preset.expect_blocked ? " meta-warn" : ""}`,
        metaText
      )
    );
    item.appendChild(makeEl("p", "preset-item-desc", loc.description));

    const foot = makeEl("div", "preset-item-foot");
    const loadBtn = makeEl("button", "action-link action-accent", msg("lab.loadPreset"));
    loadBtn.type = "button";
    loadBtn.dataset.presetId = preset.id;
    loadBtn.addEventListener("click", () => {
      loadPresetById(preset.id);
      activateTab("compiler");
    });
    foot.appendChild(loadBtn);
    item.appendChild(foot);
    dom.presetCards.appendChild(item);
  }

  syncPreset();
}

function syncPreset() {
  const source = dom.editor.value;
  const current = state.presets.find((preset) => preset.source === source);
  dom.presetSelect.value = current?.id || "";
}

function renderBenchmarkResults(payload, totalMs, preserveRunning = false) {
  state.lastBenchmark = payload;
  state.lastBenchmarkTotalMs = totalMs;
  if (!preserveRunning) {
    state.benchRunning = false;
  }

  clearChildren(dom.benchResults);
  const rows = payload && Array.isArray(payload.results) ? payload.results : [];
  const passCount = rows.filter((r) => r.passedExpectation).length;
  dom.benchSummary.textContent = msg("lab.benchSummary", {
    passed: passCount,
    total: rows.length,
    ms: totalMs.toFixed(1),
  });

  const table = makeEl("table", "data-table");
  const thead = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const h of [
    msg("lab.thPreset"),
    msg("lab.thDialect"),
    msg("lab.thExpected"),
    msg("lab.thOutcome"),
    msg("lab.thCtes"),
    msg("lab.thLatency"),
  ]) {
    hr.appendChild(makeEl("th", null, h));
  }
  thead.appendChild(hr);
  table.appendChild(thead);

  const tbody = document.createElement("tbody");
  for (const row of rows) {
    const presetObj = state.presets.find((p) => p.id === row.id);
    const title = presetObj ? localizePreset(state.lang, presetObj).title : row.title;

    const tr = document.createElement("tr");
    tr.appendChild(makeEl("td", null, title));
    tr.appendChild(makeEl("td", "mono-cell nowrap-cell", row.dialect));
    tr.appendChild(
      makeEl(
        "td",
        null,
        row.expectBlocked
          ? msg("lab.expBlock", { code: row.expectedErrorCode || "error" })
          : msg("lab.expOk")
      )
    );
    const outTd = document.createElement("td");
    const outText = row.ok
      ? msg("lab.outCompiled")
      : msg("lab.outBlocked", { code: row.errorCode || "error" });
    outTd.appendChild(
      makeEl(
        "span",
        `table-status table-status-${row.passedExpectation ? "ok" : "error"}`,
        outText
      )
    );
    tr.appendChild(outTd);
    tr.appendChild(
      makeEl(
        "td",
        "mono-cell nowrap-cell",
        row.isRecursive ? msg("lab.cteRec", { count: row.cteCount }) : String(row.cteCount)
      )
    );
    tr.appendChild(makeEl("td", "mono-cell nowrap-cell", `${row.durationMs.toFixed(2)} ms`));
    tbody.appendChild(tr);
  }
  table.appendChild(tbody);
  dom.benchResults.appendChild(table);
}

// ---------- Worker Lifecycle, Versioning & Timeout Watchdog ----------

function clearAllPendingRequests() {
  for (const entry of state.pending.values()) {
    clearTimeout(entry.timer);
  }
  state.pending.clear();
}

function terminateWorker() {
  clearAllPendingRequests();
  state.pendingOnReady.clear();
  if (state.worker) {
    state.worker.terminate();
    state.worker = null;
  }
  state.workerReady = false;
}

function handleWorkerTimeout(timedOutEntry) {
  if (timedOutEntry.workerGen !== state.workerGen) {
    return;
  }
  state.workerTimedOut = true;
  terminateWorker();
  setStatus("status.timedOut", "error");
  state.lastBanner = { kind: "timeout", reqKind: timedOutEntry.kind };
  renderBannerState();
  setControlsEnabled(true);
}

function spawnWorker(initialActionKey, initialFn) {
  terminateWorker();
  if (typeof initialFn === "function") {
    state.pendingOnReady.set(initialActionKey || "default", initialFn);
  }
  state.workerTimedOut = false;
  state.lastBanner = null;
  renderBannerState();
  state.workerGen += 1;
  const gen = state.workerGen;

  let worker;
  try {
    worker = new Worker("./worker.js", { type: "module" });
  } catch (err) {
    state.pendingOnReady.clear();
    setStatus("status.workerError", "error");
    state.lastBanner = {
      kind: "worker_start",
      detail: err && err.message ? err.message : String(err),
    };
    renderBannerState();
    return;
  }

  state.worker = worker;
  worker.addEventListener("message", (event) => {
    if (gen !== state.workerGen) {
      return;
    }
    handleWorkerMessage(event.data, gen);
  });
  worker.addEventListener("error", (event) => {
    if (gen !== state.workerGen) {
      return;
    }
    terminateWorker();
    setStatus("status.workerError", "error");
    state.lastBanner = {
      kind: "worker_load",
      detail: event.message || "Module worker load error",
    };
    renderBannerState();
  });

  sendWorkerRequest({ kind: "init" }, gen);
}

function sendWorkerRequest(message, explicitGen) {
  if (!state.worker) {
    return null;
  }
  const gen = explicitGen !== undefined ? explicitGen : state.workerGen;
  const reqId = ++state.reqSeq;
  const opts = getCurrentOptions();
  const fullMsg = {
    ...message,
    reqId,
    docVersion: state.docVersion,
    optionsHash: opts.optionsHash,
  };
  if (message.kind in state.latestReqByKind) {
    state.latestReqByKind[message.kind] = reqId;
  }

  const entry = {
    reqId,
    kind: message.kind,
    docVersion: fullMsg.docVersion,
    optionsHash: fullMsg.optionsHash,
    workerGen: gen,
    timer: setTimeout(() => handleWorkerTimeout(entry), WATCHDOG_TIMEOUT_MS),
  };
  state.pending.set(reqId, entry);
  state.worker.postMessage(fullMsg);
  return reqId;
}

function handleWorkerMessage(msgData, gen) {
  if (!msgData || typeof msgData !== "object") {
    return;
  }
  const pending = state.pending.get(msgData.reqId);
  if (pending) {
    clearTimeout(pending.timer);
    state.pending.delete(msgData.reqId);
  }
  if (gen !== state.workerGen) {
    return;
  }

  if (msgData.initError) {
    terminateWorker();
    setStatus("status.bundleMissing", "error");
    state.lastBanner = {
      kind: "bundle_missing",
      detail: msgData.error && msgData.error.message ? msgData.error.message : "",
    };
    renderBannerState();
    setControlsEnabled(false);
    return;
  }

  if (msgData.kind === "init") {
    if (!msgData.ok || !msgData.payload) {
      terminateWorker();
      setStatus("status.initFailed", "error");
      return;
    }
    state.workerReady = true;
    state.lastBanner = null;
    renderBannerState();
    dom.versionBadge.textContent = `v${msgData.payload.version || "0.3.1"}`;
    if (msgData.payload.limits_default && typeof msgData.payload.limits_default === "object") {
      state.limitsDefault = msgData.payload.limits_default;
    }
    if (msgData.payload.limits_ceiling && typeof msgData.payload.limits_ceiling === "object") {
      state.limitsCeiling = msgData.payload.limits_ceiling;
    }
    renderLimitLabels();
    setControlsEnabled(true);
    setStatus("status.ready", "ok");
    if (state.presets.length === 0 && Array.isArray(msgData.payload.presets)) {
      state.presets = msgData.payload.presets;
      renderPresetLibrary();
      if (
        !state.loadedFromShare &&
        state.presets.length > 0 &&
        dom.editor.value.length === 0 &&
        state.pendingOnReady.size === 0
      ) {
        loadPresetById(state.presets[0].id);
        return;
      }
    }
    if (state.loadedFromShare && state.pendingOnReady.size === 0 && state.lastAnalyze === null) {
      requestAnalyze();
      return;
    }
    const queued = Array.from(state.pendingOnReady.values());
    state.pendingOnReady.clear();
    for (const cb of queued) {
      cb();
    }
    return;
  }

  const currentOpts = getCurrentOptions();

  if (msgData.kind === "format") {
    if (
      msgData.reqId !== state.latestReqByKind.format ||
      msgData.docVersion !== state.docVersion
    ) {
      return;
    }
    const payload = msgData.payload;
    if (payload && payload.ok && typeof payload.formatted === "string") {
      if (payload.formatted !== dom.editor.value) {
        dom.editor.value = payload.formatted;
        state.docVersion += 1;
        invalidateStaleOutputActions();
        updateEditorChrome();
      }
      requestAnalyze();
    } else if (payload && payload.error) {
      setStatus("status.formatError", "error");
      renderDiagnostic(payload.error, msgData.docVersion);
    }
    return;
  }

  if (msgData.kind === "analyze") {
    if (
      msgData.reqId !== state.latestReqByKind.analyze ||
      msgData.docVersion !== state.docVersion ||
      msgData.optionsHash !== currentOpts.optionsHash
    ) {
      return;
    }
    if (msgData.payload) {
      renderAnalyzeResult(
        msgData.payload,
        msgData.durationMs || 0,
        msgData.docVersion,
        msgData.optionsHash
      );
    }
    return;
  }

  if (msgData.kind === "compile_all") {
    if (
      msgData.reqId !== state.latestReqByKind.compile_all ||
      msgData.docVersion !== state.docVersion ||
      msgData.optionsHash !== currentOpts.optionsHash
    ) {
      return;
    }
    renderCompareResults(msgData.payload);
    return;
  }

  if (msgData.kind === "benchmark") {
    if (msgData.reqId !== state.latestReqByKind.benchmark) {
      return;
    }
    renderBenchmarkResults(msgData.payload, msgData.durationMs || 0);
  }
}

function ensureWorkerAndRun(actionKey, fn) {
  if (state.worker && state.workerReady) {
    fn();
    return;
  }
  if (state.worker && !state.workerReady) {
    state.pendingOnReady.set(actionKey, fn);
    return;
  }
  spawnWorker(actionKey, fn);
}

function requestAnalyze() {
  setStatus("status.compiling", "warn");
  ensureWorkerAndRun("analyze", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "analyze",
      source: dom.editor.value,
      target: opts.target,
      compact: opts.compact,
      signatureComment: opts.signatureComment,
      detailedLineage: true,
      limits: opts.limits,
      policies: opts.policies,
    });
    if (state.compareOpen) {
      requestCompareAll();
    }
  });
}

function requestCompareAll() {
  ensureWorkerAndRun("compile_all", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "compile_all",
      source: dom.editor.value,
      compact: opts.compact,
      signatureComment: opts.signatureComment,
      limits: opts.limits,
      policies: opts.policies,
    });
  });
}

function requestFormat() {
  setStatus("status.formatting", "warn");
  ensureWorkerAndRun("format", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "format",
      source: dom.editor.value,
      limits: opts.limits,
    });
  });
}

function requestBenchmark() {
  state.benchRunning = true;
  dom.benchSummary.textContent = msg("lab.benchRunning");
  ensureWorkerAndRun("benchmark", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "benchmark",
      compact: opts.compact,
      signatureComment: opts.signatureComment,
      limits: opts.limits,
    });
  });
}

function scheduleAnalyze() {
  if (state.debounceTimer !== null) {
    clearTimeout(state.debounceTimer);
  }
  state.debounceTimer = setTimeout(() => {
    state.debounceTimer = null;
    requestAnalyze();
  }, DEBOUNCE_MS);
}

function loadPresetById(presetId) {
  const preset = state.presets.find((p) => p.id === presetId);
  if (!preset) {
    return;
  }
  dom.presetSelect.value = preset.id;
  dom.dialectSelect.value = preset.default_dialect || "";
  const po = preset.default_options || null;
  applyPoliciesToDom(
    po
      ? {
          semantic: po.semantic_policy || {},
          sql: po.sql_policy || {},
        }
      : null
  );
  dom.editor.value = preset.source;
  state.docVersion += 1;
  state.selectedLineageNodeId = null;
  invalidateStaleOutputActions();
  updateEditorChrome();
  requestAnalyze();
}

function activateTab(tabId) {
  state.activeTab = tabId;
  document.body.dataset.view = tabId;
  setPane(defaultPane());
  for (const btn of dom.tabBtns) {
    const active = btn.dataset.tab === tabId;
    btn.classList.toggle("active", active);
    btn.setAttribute("aria-selected", active ? "true" : "false");
  }
  for (const [key, panel] of Object.entries(dom.tabPanels)) {
    panel.classList.toggle("active", key === tabId);
  }
}

function applySharedState(shared, triggerAnalyze = true, allowLangSwitch = true) {
  if (!shared) {
    return false;
  }
  state.loadedFromShare = true;
  if (allowLangSwitch && shared.lang && shared.lang !== state.lang) {
    applyLanguage(shared.lang);
  }
  dom.dialectSelect.value = shared.target || "";
  dom.compactToggle.checked = Boolean(shared.compact);
  dom.signatureToggle.checked = Boolean(shared.signatureComment);
  applyPoliciesToDom(shared.policies || null);
  dom.editor.value = shared.source;
  state.docVersion += 1;
  state.selectedLineageNodeId = null;
  invalidateStaleOutputActions();
  updateEditorChrome();
  activateTab(shared.tab || "compiler");
  if (triggerAnalyze) {
    requestAnalyze();
  }
  return true;
}

function getFreshFullSql() {
  if (!isCurrentAnalyzeFresh()) {
    return "";
  }
  return state.lastAnalyze.sql_plan && state.lastAnalyze.sql_plan.full_sql
    ? state.lastAnalyze.sql_plan.full_sql
    : state.lastAnalyze.sql || "";
}

function exportCurrentSql() {
  const fullSql = getFreshFullSql();
  if (!fullSql) {
    return;
  }
  const dialectRaw =
    (state.lastAnalyze && state.lastAnalyze.dialect) || dom.dialectSelect.value || "generic";
  const dialectSlug = sanitizeFilenameSegment(dialectRaw.replace(/^sql\./, ""), "generic");
  downloadTextFile(`moonprql_${dialectSlug}.sql`, `${fullSql}\n`, "text/sql;charset=utf-8");
}

function exportLineageJson() {
  if (!isCurrentAnalyzeFresh() || !state.lastAnalyze.lineage) {
    return;
  }
  const payload = state.lastAnalyze.detailed_lineage || state.lastAnalyze.lineage;
  const jsonText = `${JSON.stringify(payload, null, 2)}\n`;
  downloadTextFile("moonprql_lineage.json", jsonText, "application/json;charset=utf-8");
}

function exportLineageSvg() {
  if (!isCurrentAnalyzeFresh() || !state.lastAnalyze.lineage) {
    return;
  }
  const svgEl = dom.lineageSvgHost.querySelector("svg");
  if (!svgEl) {
    return;
  }
  const clone = svgEl.cloneNode(true);
  clone.removeAttribute("style");
  clone.setAttribute("xmlns", SVG_NS);
  const bgRect = makeSvgEl("rect", {
    x: "0",
    y: "0",
    width: "100%",
    height: "100%",
    fill: "#ffffff",
  });
  const defsEl = clone.querySelector("defs");
  if (defsEl && defsEl.nextSibling) {
    clone.insertBefore(bgRect, defsEl.nextSibling);
  } else {
    clone.insertBefore(bgRect, clone.firstChild);
  }
  const serialized = new XMLSerializer().serializeToString(clone);
  const selectedCol = Array.isArray(state.lastAnalyze.lineage.columns)
    ? state.lastAnalyze.lineage.columns.find((c) => c.node_id === state.selectedLineageNodeId)
    : null;
  const colSlug = sanitizeFilenameSegment(
    selectedCol && !selectedCol.is_wildcard ? selectedCol.name : "column",
    "column"
  );
  downloadTextFile(
    `moonprql_lineage_${colSlug}.svg`,
    `<?xml version="1.0" encoding="UTF-8"?>\n${serialized}\n`,
    "image/svg+xml;charset=utf-8"
  );
}

function wireSegmentedMode(groupEl, primaryViews, jsonView) {
  const buttons = Array.from(groupEl.querySelectorAll(".seg-option"));
  const setMode = (mode) => {
    const showJson = mode === "json";
    jsonView.classList.toggle("hidden", !showJson);
    for (const view of primaryViews) {
      view.classList.toggle("hidden", showJson);
    }
    for (const btn of buttons) {
      const active = btn.dataset.mode === mode;
      btn.classList.toggle("active", active);
      btn.setAttribute("aria-checked", active ? "true" : "false");
    }
  };
  for (const btn of buttons) {
    btn.addEventListener("click", () => setMode(btn.dataset.mode));
  }
}

// Keep the native textarea responsible for selection, IME and undo.
const colors = document.getElementById("prql-colors");
const keywords = new Set("from filter group aggregate sort take select derive join window loop let into module type import as case intersect remove append union".split(" "));
const functions = new Set("sum average count min max abs rank rank_dense lag lead row_number round floor read_csv read_json read_parquet".split(" "));

function paintSource(text) {
  colors.replaceChildren();
  const highlight = text.length <= MAX_SQL_HIGHLIGHT_CHARS;
  dom.editor.classList.toggle("highlighted", highlight);
  if (!highlight) return;
  const tokens = /#[^\n]*|"(?:\\.|[^"\\\n])*"?|'(?:\\.|[^'\\\n])*'?|`[^`\n]*`?|\b\d+(?:\.\d+)?\b|[a-zA-Z_]\w*|[=><!+*/?|:-]+/g;
  const fragment = document.createDocumentFragment();
  let offset = 0;
  for (const match of text.matchAll(tokens)) {
    const word = match[0];
    let kind;
    if (word[0] === "#") kind = "comment";
    else if (/^["']/.test(word)) kind = "str";
    else if (/^\d/.test(word)) kind = "num";
    else if (keywords.has(word)) kind = "kw";
    else if (functions.has(word)) kind = "fn";
    else if (/^[=><!+*/?|:-]/.test(word)) kind = "op";
    else continue;
    fragment.append(text.slice(offset, match.index), makeEl("span", "tok-" + kind, word));
    offset = match.index + word.length;
  }
  fragment.append(text.slice(offset) + "\n");
  colors.append(fragment);
  syncSource();
}

function syncSource() {
  colors.scrollTop = dom.editor.scrollTop;
  colors.scrollLeft = dom.editor.scrollLeft;
  dom.lineNumbers.scrollTop = dom.editor.scrollTop;
}

function markLine() {
  const editor = dom.editor;
  const end = editor.selectionDirection === "backward" ? editor.selectionStart : editor.selectionEnd;
  const prefix = editor.value.slice(0, end);
  let line = 1;
  for (let i = prefix.indexOf("\n"); i >= 0; i = prefix.indexOf("\n", i + 1)) line++;
  const height = parseFloat(getComputedStyle(editor).lineHeight);
  editor.style.setProperty("--row", (line - 1) * height + "px");
  document.getElementById("cursor-pos").textContent = line + " : " + (end - prefix.lastIndexOf("\n"));
}

dom.editor.addEventListener("selectionchange", markLine);
dom.editor.addEventListener("focus", markLine);
new ResizeObserver(() => {
  colors.style.width = dom.editor.clientWidth + "px";
  colors.style.height = dom.editor.clientHeight + "px";
  syncSource();
  markLine();
}).observe(dom.editor);

const root = document.documentElement;
try {
  root.dataset.theme = localStorage.getItem("moonprql.theme") === "light" ? "light" : "dark";
} catch {
  root.dataset.theme = "dark";
}
document.getElementById("theme").addEventListener("click", () => {
  root.dataset.theme = root.dataset.theme === "light" ? "dark" : "light";
  try {
    localStorage.setItem("moonprql.theme", root.dataset.theme);
  } catch {
    // Storage may be unavailable in private browsing.
  }
});

const workspace = document.querySelector(".workspace");
const sourceSwitch = document.getElementById("source-switch");
const options = document.querySelector(".options");
const splitter = document.getElementById("splitter");

function setPane(pane) {
  workspace.dataset.pane = pane;
  sourceSwitch.setAttribute("aria-pressed", String(!pane));
  for (const button of document.querySelectorAll("[data-expand]")) {
    button.setAttribute("aria-pressed", String(pane === button.dataset.expand));
  }
}

function defaultPane() {
  return ["lineage", "lab"].includes(state.activeTab) ? "output" : "";
}

for (const button of document.querySelectorAll("[data-expand]")) {
  button.addEventListener("click", () => {
    const pane = button.dataset.expand;
    setPane(workspace.dataset.pane === pane ? "" : pane);
  });
}
sourceSwitch.addEventListener("click", () => setPane(workspace.dataset.pane ? "" : "output"));
document.addEventListener("pointerdown", (event) => {
  if (!options.contains(event.target)) options.open = false;
});
document.addEventListener("keydown", (event) => {
  if (event.key !== "Escape") return;
  if (options.open) options.open = false;
  else setPane(defaultPane());
});

function resizePanels(percent) {
  const size = Math.min(70, Math.max(25, Math.round(percent)));
  splitter.setAttribute("aria-valuenow", String(size));
  workspace.style.setProperty("--split", size + "%");
}

splitter.addEventListener("pointerdown", (event) => splitter.setPointerCapture(event.pointerId));
splitter.addEventListener("pointermove", (event) => {
  if (!splitter.hasPointerCapture(event.pointerId)) return;
  const rect = workspace.getBoundingClientRect();
  resizePanels(100 * (event.clientX - rect.left) / rect.width);
});
splitter.addEventListener("dblclick", () => resizePanels(46));
splitter.addEventListener("keydown", (event) => {
  if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return;
  event.preventDefault();
  resizePanels(Number(splitter.getAttribute("aria-valuenow")) + (event.key === "ArrowLeft" ? -2 : 2));
});

const stages = document.querySelectorAll(".stage-section");
const stageButtons = document.querySelectorAll("[data-stage]");
function showStage(index) {
  stages.forEach((stage, i) => stage.classList.toggle("hidden", i !== index));
  stageButtons.forEach((btn, i) => btn.setAttribute("aria-pressed", String(i === index)));
}
stageButtons.forEach((btn, i) => btn.addEventListener("click", () => showStage(i)));
showStage(0);

// Only scale the on-screen drawing. Export uses the original viewBox.
const graph = dom.lineageSvgHost;
let graphZoom = null;
function sizeGraph() {
  const svg = graph.querySelector("svg");
  if (!svg || graph.clientWidth <= 32 || graph.clientHeight <= 28) return;
  const box = svg.viewBox.baseVal;
  const fit = Math.min(1.2, (graph.clientWidth - 32) / box.width, (graph.clientHeight - 28) / box.height);
  const scale = graphZoom === "fit" ? fit : graphZoom ?? Math.max(0.78, fit);
  svg.style.width = box.width * scale + "px";
  svg.style.height = box.height * scale + "px";
  document.querySelector('[data-zoom="actual"]').textContent = Math.round(scale * 100) + "%";
}
new ResizeObserver(sizeGraph).observe(graph);
for (const button of document.querySelectorAll("[data-zoom]")) {
  button.addEventListener("click", () => {
    const svg = graph.querySelector("svg");
    if (!svg) return;
    const action = button.dataset.zoom;
    const current = svg.getBoundingClientRect().width / svg.viewBox.baseVal.width;
    if (action === "fit") graphZoom = "fit";
    else if (action === "actual") graphZoom = 1;
    else graphZoom = Math.min(3, Math.max(0.25, current * (action === "in" ? 1.25 : 0.8)));
    sizeGraph();
  });
}
let panStart;
graph.addEventListener("pointerdown", (event) => {
  if (event.button !== 0 || event.pointerType === "touch") return;
  panStart = { x: event.clientX + graph.scrollLeft, y: event.clientY + graph.scrollTop };
  graph.setPointerCapture(event.pointerId);
});
graph.addEventListener("pointermove", (event) => {
  if (panStart && graph.hasPointerCapture(event.pointerId)) {
    graph.scrollTo(panStart.x - event.clientX, panStart.y - event.clientY);
  }
});
graph.addEventListener("lostpointercapture", () => { panStart = null; });
document.getElementById("toggle-detail").addEventListener("click", (event) => {
  const collapsed = dom.lineageDetailTable.classList.toggle("collapsed");
  event.currentTarget.setAttribute("aria-expanded", String(!collapsed));
});

// ---------- Event Wiring ----------

for (const btn of dom.langSwitcher.querySelectorAll(".seg-option")) {
  btn.addEventListener("click", () => {
    if (btn.dataset.lang && btn.dataset.lang !== state.lang) {
      applyLanguage(btn.dataset.lang);
    }
  });
}

dom.editor.addEventListener("input", () => {
  state.docVersion += 1;
  invalidateStaleOutputActions();
  updateEditorChrome();
  scheduleAnalyze();
});

dom.editor.addEventListener("scroll", syncSource);

dom.clearBtn.addEventListener("click", () => {
  dom.editor.value = "";
  state.docVersion += 1;
  invalidateStaleOutputActions();
  updateEditorChrome();
  requestAnalyze();
});

dom.presetSelect.addEventListener("change", () => {
  loadPresetById(dom.presetSelect.value);
});

for (const ctrl of [
  dom.dialectSelect,
  dom.compactToggle,
  dom.signatureToggle,
  dom.policyStrictDup,
  dom.policyStrictRet,
  dom.policyFirstLastFrames,
  dom.policyRejectFmtSpec,
  dom.policySqliteProfile,
  dom.policyIntersectMode,
  dom.limitSourceBytes,
  dom.limitTokens,
  dom.limitAstNodes,
  dom.limitParseDepth,
  dom.limitCallDepth,
  dom.limitExpansionSteps,
  dom.limitCteCount,
  dom.limitOutputBytes,
]) {
  ctrl.addEventListener("change", () => {
    invalidateStaleOutputActions();
    requestAnalyze();
  });
}

dom.resetPoliciesBtn.addEventListener("click", () => {
  applyPoliciesToDom(null);
  invalidateStaleOutputActions();
  requestAnalyze();
});

dom.resetLimitsBtn.addEventListener("click", () => {
  dom.limitSourceBytes.value = "0";
  dom.limitTokens.value = "0";
  dom.limitAstNodes.value = "0";
  dom.limitParseDepth.value = "0";
  dom.limitCallDepth.value = "0";
  dom.limitExpansionSteps.value = "0";
  dom.limitCteCount.value = "0";
  dom.limitOutputBytes.value = "0";
  invalidateStaleOutputActions();
  requestAnalyze();
});

dom.formatBtn.addEventListener("click", requestFormat);
dom.runBtn.addEventListener("click", requestAnalyze);
dom.restartWorkerBtn.addEventListener("click", () => {
  spawnWorker("analyze", () => requestAnalyze());
});
dom.diagJumpBtn.addEventListener("click", jumpToLastErrorSpan);

dom.importFileInput.addEventListener("change", async () => {
  const file = dom.importFileInput.files && dom.importFileInput.files[0];
  dom.importFileInput.value = "";
  if (!file) {
    return;
  }
  const myImportSeq = ++state.importSeq;
  const startDocVersion = state.docVersion;
  const raw = await file.text();
  if (myImportSeq !== state.importSeq || state.docVersion !== startDocVersion) {
    return;
  }
  dom.editor.value = raw.startsWith("\uFEFF") ? raw.slice(1) : raw;
  state.docVersion += 1;
  state.selectedLineageNodeId = null;
  invalidateStaleOutputActions();
  updateEditorChrome();
  requestAnalyze();
});

dom.compareDialectsBtn.addEventListener("click", () => {
  state.compareOpen = !state.compareOpen;
  dom.compareDrawer.classList.toggle("hidden", !state.compareOpen);
  updateCompareToggleLabel();
  renderLimitLabels();
  if (state.compareOpen) {
    requestCompareAll();
  }
});

dom.closeCompareBtn.addEventListener("click", () => {
  state.compareOpen = false;
  dom.compareDrawer.classList.add("hidden");
  updateCompareToggleLabel();
  renderLimitLabels();
});

dom.copySqlBtn.addEventListener("click", async () => {
  const fullSql = getFreshFullSql();
  if (!fullSql) {
    return;
  }
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(fullSql);
      if (state.copyResetTimer !== null) {
        clearTimeout(state.copyResetTimer);
      }
      dom.copySqlBtn.textContent = msg("sql.copied");
      state.copyResetTimer = setTimeout(() => {
        state.copyResetTimer = null;
        dom.copySqlBtn.textContent = msg("sql.copyBtn");
      }, 1200);
    }
  } catch {
    // Clipboard access may be denied in insecure contexts; leave UI functional.
  }
});

dom.exportSqlBtn.addEventListener("click", exportCurrentSql);
dom.exportLineageSvgBtn.addEventListener("click", exportLineageSvg);
dom.exportLineageJsonBtn.addEventListener("click", exportLineageJson);

dom.shareBtn.addEventListener("click", async () => {
  const opts = getCurrentOptions();
  const encoded = encodeShareState({
    source: dom.editor.value,
    target: opts.target,
    compact: opts.compact,
    signatureComment: opts.signatureComment,
    tab: state.activeTab,
    lang: state.lang,
    policies: opts.policies,
  });
  if (!encoded.ok) {
    showTransientShareLabel("toolbar.shareTooLarge");
    return;
  }
  let shareUrl = encoded.hash;
  try {
    const url = new URL(window.location.href);
    url.searchParams.delete("lang");
    url.hash = encoded.hash;
    shareUrl = url.toString();
    if (window.history && typeof window.history.replaceState === "function") {
      window.history.replaceState(null, "", shareUrl);
    }
  } catch {
    // Ignore history API restrictions
  }
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(shareUrl);
      showTransientShareLabel("toolbar.shareCopied");
      return;
    }
  } catch {
    // Fall back to address-bar update confirmation
  }
  showTransientShareLabel("toolbar.shareUpdated");
});

document.addEventListener("keydown", (event) => {
  if ((event.ctrlKey || event.metaKey) && event.key === "Enter") {
    event.preventDefault();
    if (state.debounceTimer !== null) {
      clearTimeout(state.debounceTimer);
      state.debounceTimer = null;
    }
    if (!dom.runBtn.disabled) {
      requestAnalyze();
    }
    return;
  }
  if (
    event.altKey &&
    event.shiftKey &&
    (event.code === "KeyF" || event.key === "F" || event.key === "f")
  ) {
    event.preventDefault();
    if (!dom.formatBtn.disabled) {
      requestFormat();
    }
  }
});

window.addEventListener("hashchange", () => {
  const shared = decodeShareHash(window.location.hash);
  if (shared) {
    applySharedState(shared, true, true);
  }
});

dom.runBenchBtn.addEventListener("click", requestBenchmark);

for (const btn of dom.tabBtns) {
  btn.addEventListener("click", () => activateTab(btn.dataset.tab));
}

wireSegmentedMode(dom.plJsonToggle, [dom.plTreeView], dom.plJsonView);
wireSegmentedMode(dom.rqJsonToggle, [dom.rqGraphView], dom.rqJsonView);
wireSegmentedMode(dom.planJsonToggle, [dom.planCardsView], dom.planJsonView);
wireSegmentedMode(
  dom.lineageJsonToggle,
  [dom.lineageSvgHost, dom.lineageDetailTable, document.getElementById("graph-tools")],
  dom.lineageJsonView
);

const initialShared = decodeShareHash(window.location.hash);
const explicitQueryLang = (() => {
  try {
    return normalizeLang(new URLSearchParams(window.location.search).get("lang"));
  } catch {
    return null;
  }
})();
if (initialShared && initialShared.lang && !explicitQueryLang) {
  state.lang = initialShared.lang;
}
applyLanguage(state.lang);
if (initialShared) {
  applySharedState(initialShared, false, false);
}
spawnWorker();
