import { buildLineageSubgraph, extractRqGraph } from "./graph_utils.js";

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
  presetSelect: document.getElementById("preset-select"),
  dialectSelect: document.getElementById("dialect-select"),
  compactToggle: document.getElementById("compact-toggle"),
  signatureToggle: document.getElementById("signature-toggle"),
  formatBtn: document.getElementById("format-btn"),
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
  recursiveBadge: document.getElementById("recursive-badge"),
  compareDialectsBtn: document.getElementById("compare-dialects-btn"),
  copySqlBtn: document.getElementById("copy-sql-btn"),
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
  lineageSelectedTitle: document.getElementById("lineage-selected-title"),
  lineageSelectedTags: document.getElementById("lineage-selected-tags"),
  lineageJsonToggle: document.getElementById("lineage-json-toggle"),
  lineageSvgHost: document.getElementById("lineage-svg-host"),
  lineageDetailTable: document.getElementById("lineage-detail-table"),
  lineageJsonView: document.getElementById("lineage-json-view"),
  resetLimitsBtn: document.getElementById("reset-limits-btn"),
  limitSourceBytes: document.getElementById("limit-source-bytes"),
  limitExpansionSteps: document.getElementById("limit-expansion-steps"),
  limitCteCount: document.getElementById("limit-cte-count"),
  runBenchBtn: document.getElementById("run-bench-btn"),
  presetCards: document.getElementById("preset-cards"),
  benchSummary: document.getElementById("bench-summary"),
  benchResults: document.getElementById("bench-results"),
};

const state = {
  worker: null,
  workerGen: 0,
  workerReady: false,
  workerTimedOut: false,
  pendingOnReady: new Map(),
  reqSeq: 0,
  docVersion: 0,
  importSeq: 0,
  debounceTimer: null,
  pending: new Map(),
  latestReqByKind: {
    analyze: 0,
    format: 0,
    compile_all: 0,
    benchmark: 0,
  },
  presets: [],
  lastAnalyze: null,
  lastAnalyzeDocVersion: -1,
  lastAnalyzeOptionsHash: "",
  lastErrorSpan: null,
  lastErrorDocVersion: -1,
  selectedLineageNodeId: null,
  compareOpen: false,
};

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
  const maxSourceBytes = parseIntField(dom.limitSourceBytes);
  const maxExpansionSteps = parseIntField(dom.limitExpansionSteps);
  const maxCteCount = parseIntField(dom.limitCteCount);
  const optionsHash = JSON.stringify([
    target,
    compact,
    signatureComment,
    maxSourceBytes,
    maxExpansionSteps,
    maxCteCount,
  ]);
  return {
    target,
    compact,
    signatureComment,
    maxSourceBytes,
    maxExpansionSteps,
    maxCteCount,
    optionsHash,
  };
}

function setStatus(text, tone) {
  dom.statusPill.textContent = text;
  dom.statusPill.className = `badge badge-${tone}`;
}

function setControlsEnabled(enabled) {
  dom.formatBtn.disabled = !enabled;
  dom.runBtn.disabled = !enabled;
  dom.compareDialectsBtn.disabled = !enabled;
  dom.runBenchBtn.disabled = !enabled;
}

function updateEditorChrome() {
  const text = dom.editor.value;
  const lineCount = text.length === 0 ? 1 : text.split("\n").length;
  const bytes = new TextEncoder().encode(text).length;
  dom.editorMeta.textContent = `${lineCount} line${lineCount === 1 ? "" : "s"} · ${bytes} B · v${state.docVersion}`;
  const nums = [];
  for (let i = 1; i <= lineCount; i += 1) {
    nums.push(String(i));
  }
  dom.lineNumbers.textContent = nums.join("\n");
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
  return `${full.slice(0, MAX_JSON_PREVIEW_CHARS)}\n\n/* ... truncated ${omitted} chars for browser display budget ... */`;
}

function renderHighlightedSql(
  preEl,
  sqlText,
  maxHighlightChars = MAX_SQL_HIGHLIGHT_CHARS,
  maxPreviewChars = MAX_SQL_PREVIEW_CHARS
) {
  clearChildren(preEl);
  if (!sqlText) {
    preEl.appendChild(makeEl("span", "empty-state", "-- No SQL output for current input --"));
    return;
  }
  if (sqlText.length > maxHighlightChars) {
    const truncated = sqlText.length > maxPreviewChars;
    const body = truncated ? sqlText.slice(0, maxPreviewChars) : sqlText;
    const notice = truncated
      ? `\n\n-- [Preview truncated at ${maxPreviewChars} of ${sqlText.length} chars; syntax highlighting paused to keep UI responsive. Use "Copy Full SQL" for the complete statement.]`
      : `\n\n-- [Plain-text preview (${sqlText.length} chars); syntax highlighting paused above ${maxHighlightChars} chars to keep UI responsive.]`;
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
      if (SQL_KEYWORDS.has(word.toUpperCase())) {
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

function invalidateStaleOutputActions() {
  state.lastErrorSpan = null;
  state.lastErrorDocVersion = -1;
  dom.diagJumpBtn.classList.add("hidden");
  dom.copySqlBtn.disabled = true;
}

function renderDiagnostic(err, docVersion) {
  if (!err) {
    dom.diagPanel.classList.add("hidden");
    state.lastErrorSpan = null;
    state.lastErrorDocVersion = -1;
    return;
  }
  dom.diagPanel.classList.remove("hidden");
  dom.diagCode.textContent = `${err.stage || "error"}[${err.code || "error"}]`;
  dom.diagMessage.textContent = err.message || "Unknown compiler error";

  if (err.hint) {
    dom.diagHint.textContent = `Hint: ${err.hint}`;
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
    dom.diagLoc.textContent = `line ${err.span.start_line}:${err.span.start_col} (utf16 [${err.span.utf16_start}, ${err.span.utf16_end}), bytes [${err.span.byte_start}, ${err.span.byte_end}))`;
    dom.diagJumpBtn.classList.remove("hidden");
  } else {
    state.lastErrorSpan = null;
    state.lastErrorDocVersion = -1;
    dom.diagLoc.textContent = "no source span";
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
  const end = Math.max(start, Math.min(len, sp.utf16_end > start ? sp.utf16_end : Math.min(len, start + 1)));
  dom.editor.focus();
  dom.editor.setSelectionRange(start, end);
}

// ---------- View 2A: PL AST Budgeted Collapsible Tree ----------

function renderAstTree(container, plAst) {
  clearChildren(container);
  if (!plAst) {
    container.appendChild(makeEl("div", "empty-state", "PL AST not available for current input."));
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
      makeEl(
        "div",
        "empty-state",
        `Tree view capped at ${MAX_TREE_NODES} DOM nodes for browser responsiveness; switch to Raw JSON for the full AST.`
      )
    );
  }
}

// ---------- View 2B: RQ Relational Graph (TableRef.source -> TableDecl.id + Loop Back-Edges) ----------

function renderRqGraph(container, rqIr) {
  clearChildren(container);
  if (!rqIr) {
    container.appendChild(makeEl("div", "empty-state", "RQ IR not available for current input."));
    return;
  }

  const { nodes, edges } = extractRqGraph(rqIr);
  const nodeWidth = 176;
  const nodeHeight = 52;
  const colGap = 76;
  const rowGap = 24;
  const padX = 20;
  const padY = 28;

  // Assign topological layers ignoring self/back edges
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

  const svgWidth = Math.max(420, padX * 2 + (maxLayer + 1) * nodeWidth + maxLayer * colGap);
  const svgHeight = Math.max(150, padY * 2 + maxRows * nodeHeight + Math.max(0, maxRows - 1) * rowGap + 24);

  const svg = makeSvgEl("svg", {
    width: svgWidth,
    height: svgHeight,
    viewBox: `0 0 ${svgWidth} ${svgHeight}`,
    role: "img",
    "aria-label": "RQ Relational Graph",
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
  marker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#69b0ff" }));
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
  loopMarker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#bfb5ff" }));
  defs.appendChild(loopMarker);
  svg.appendChild(defs);

  // Draw edges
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
          stroke: "#bfb5ff",
          "stroke-width": "1.6",
          "stroke-dasharray": "4 3",
          "marker-end": "url(#rq-loop-arrow)",
        })
      );
      const lbl = makeSvgEl("text", {
        x: cx,
        y: topY - 18,
        "text-anchor": "middle",
        fill: "#bfb5ff",
        "font-size": "10",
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
        stroke: e.isLoopBack ? "#bfb5ff" : "#5898e8",
        "stroke-width": "1.6",
        "stroke-dasharray": e.isLoopBack ? "4 3" : "none",
        "marker-end": e.isLoopBack ? "url(#rq-loop-arrow)" : "url(#rq-arrow)",
      })
    );
    const lbl = makeSvgEl("text", {
      x: midX,
      y: (y1 + y2) / 2 - 5,
      "text-anchor": "middle",
      fill: "#9db7d8",
      "font-size": "10",
      "font-family": "monospace",
    });
    lbl.textContent = e.label;
    svg.appendChild(lbl);
  }

  // Draw nodes
  for (const n of nodes) {
    const p = pos.get(n.key);
    const fill = n.isMain ? "#1c2d45" : n.kind === "loop" ? "#261f3d" : "#152329";
    const stroke = n.isMain ? "#4fa3ff" : n.kind === "loop" ? "#8b7bff" : "#38c172";
    const g = makeSvgEl("g");
    g.appendChild(
      makeSvgEl("rect", {
        x: p.x,
        y: p.y,
        width: nodeWidth,
        height: nodeHeight,
        rx: "7",
        fill,
        stroke,
        "stroke-width": "1.4",
      })
    );
    const t1 = makeSvgEl("text", {
      x: p.x + 10,
      y: p.y + 20,
      fill: "#e6edf5",
      "font-size": "12",
      "font-weight": "700",
      "font-family": "monospace",
    });
    t1.textContent = n.preferCte ? `${n.title} [CTE]` : n.title;
    g.appendChild(t1);

    const t2 = makeSvgEl("text", {
      x: p.x + 10,
      y: p.y + 38,
      fill: "#93a4bc",
      "font-size": "10",
      "font-family": "monospace",
    });
    t2.textContent = n.subtitle.length > 26 ? `${n.subtitle.slice(0, 25)}…` : n.subtitle;
    g.appendChild(t2);
    svg.appendChild(g);
  }

  container.appendChild(svg);

  // Summary line below SVG
  const summary = makeEl(
    "div",
    "meta-text",
    `Tables: ${(rqIr.tables || []).length} · Columns: ${(rqIr.columns || []).length} · Edges: ${edges.length}`
  );
  container.appendChild(summary);
}

// ---------- View 2C: CTE Anchor Split Plan ----------

function renderSqlPlanCards(container, sqlPlan) {
  clearChildren(container);
  if (!sqlPlan) {
    container.appendChild(makeEl("div", "empty-state", "SQL Anchor Plan not available for current input."));
    return;
  }

  const list = makeEl("div", "plan-stage-list");
  const ctes = Array.isArray(sqlPlan.ctes) ? sqlPlan.ctes : [];

  const headerMeta = makeEl(
    "div",
    "meta-text",
    `Dialect: ${sqlPlan.dialect} · CTE Stages: ${ctes.length} · Recursive: ${sqlPlan.is_recursive ? "yes (WITH RECURSIVE)" : "no"} · Note: cards below show individual display fragments; use Live Compiler "Copy Full SQL" for the complete executable statement.`
  );
  list.appendChild(headerMeta);

  ctes.forEach((cte, idx) => {
    const card = makeEl("div", "plan-stage-card");
    const head = makeEl("div", "plan-stage-head");
    head.appendChild(makeEl("strong", null, `CTE #${idx + 1}: ${cte.name}`));
    const badges = makeEl("span", "tag-row");
    if (sqlPlan.is_recursive) {
      badges.appendChild(makeEl("span", "badge badge-info", "RECURSIVE"));
    }
    if (cte.materialized) {
      badges.appendChild(makeEl("span", "badge badge-warn", "MATERIALIZED"));
    }
    badges.appendChild(makeEl("span", "badge badge-muted", "CTE fragment"));
    head.appendChild(badges);
    card.appendChild(head);

    const pre = makeEl("pre");
    renderHighlightedSql(pre, cte.sql);
    card.appendChild(pre);
    list.appendChild(card);
  });

  const mainCard = makeEl("div", "plan-stage-card");
  const mainHead = makeEl("div", "plan-stage-head");
  mainHead.appendChild(makeEl("strong", null, "Final Query Body (main_sql fragment)"));
  mainHead.appendChild(makeEl("span", "badge badge-accent", "main body"));
  mainCard.appendChild(mainHead);
  const mainPre = makeEl("pre");
  renderHighlightedSql(mainPre, sqlPlan.main_sql);
  mainCard.appendChild(mainPre);
  list.appendChild(mainCard);

  container.appendChild(list);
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
    const colStr = node.is_wildcard ? "*" : node.name || "(anon)";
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
    return `${idx}${node.is_wildcard ? "*" : node.name || "(anon)"}`;
  }
  const cidStr = typeof node.cid === "number" ? ` (c${node.cid})` : "";
  return `${node.is_wildcard ? "*" : node.name || "(expr)"}${cidStr}`;
}

function renderLineageSvg(host, detailHost, lineage, selectedCol) {
  clearChildren(host);
  clearChildren(detailHost);
  clearChildren(dom.lineageSelectedTags);

  if (!lineage || !selectedCol) {
    dom.lineageSelectedTitle.textContent = "No output column selected";
    host.appendChild(makeEl("div", "empty-state", "Compile a query and select an output column to trace its graph."));
    return;
  }

  dom.lineageSelectedTitle.textContent = `#${selectedCol.index} ${selectedCol.is_wildcard ? "*" : selectedCol.name || "(anonymous)"} (node #${selectedCol.node_id})`;
  for (const tag of selectedCol.transforms || []) {
    dom.lineageSelectedTags.appendChild(makeEl("span", "badge badge-info", tag));
  }
  if (selectedCol.is_opaque) {
    dom.lineageSelectedTags.appendChild(makeEl("span", "badge badge-warn", "opaque"));
  }
  if (selectedCol.is_incomplete) {
    dom.lineageSelectedTags.appendChild(makeEl("span", "badge badge-error", "incomplete"));
  }

  const { nodeById, subNodes, subEdges } = buildLineageSubgraph(lineage, selectedCol.node_id);

  // Reverse edge direction for data-flow rendering: upstream (`to_node`) -> downstream (`from_node`)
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
  // Pin selected output node to rightmost column
  depthMap.set(selectedCol.node_id, maxCol);

  const columns = new Map();
  for (const n of subNodes) {
    const c = depthMap.get(n.id) || 0;
    if (!columns.has(c)) {
      columns.set(c, []);
    }
    columns.get(c).push(n);
  }

  const nodeW = 200;
  const nodeH = 48;
  const gapX = 86;
  const gapY = 22;
  const padX = 20;
  const padY = 24;

  const pos = new Map();
  let maxRows = 1;
  for (const [c, list] of columns.entries()) {
    list.sort((a, b) => a.id - b.id);
    if (list.length > maxRows) {
      maxRows = list.length;
    }
    list.forEach((n, idx) => {
      pos.set(n.id, {
        x: padX + c * (nodeW + gapX),
        y: padY + idx * (nodeH + gapY),
      });
    });
  }

  const svgW = Math.max(460, padX * 2 + (maxCol + 1) * nodeW + maxCol * gapX);
  const svgH = Math.max(160, padY * 2 + maxRows * nodeH + Math.max(0, maxRows - 1) * gapY + 20);

  const svg = makeSvgEl("svg", {
    width: svgW,
    height: svgH,
    viewBox: `0 0 ${svgW} ${svgH}`,
    role: "img",
    "aria-label": `Column lineage graph for ${selectedCol.name || selectedCol.index}`,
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
  marker.appendChild(makeSvgEl("path", { d: "M 0 1 L 10 5 L 0 9 z", fill: "#4fa3ff" }));
  defs.appendChild(marker);
  svg.appendChild(defs);

  // Draw reversed data-flow arrows: upstream (e.to_node) -> downstream (e.from_node)
  for (const e of subEdges) {
    const srcPos = pos.get(e.to_node);
    const dstPos = pos.get(e.from_node);
    if (!srcPos || !dstPos) {
      continue;
    }

    const parts = [];
    if (e.via_table_alias) {
      parts.push(`as ${e.via_table_alias}`);
    }
    if (Array.isArray(e.transforms) && e.transforms.length > 0) {
      parts.push(e.transforms.join("+"));
    }
    if (e.role && e.role !== "direct") {
      parts.push(e.role);
    }
    const edgeLabel = parts.join(" · ");

    if (e.to_node === e.from_node) {
      const cx = srcPos.x + nodeW / 2;
      const topY = srcPos.y;
      svg.appendChild(
        makeSvgEl("path", {
          d: `M ${cx - 20} ${topY} C ${cx - 28} ${topY - 24}, ${cx + 28} ${topY - 24}, ${cx + 20} ${topY}`,
          fill: "none",
          stroke: "#bfb5ff",
          "stroke-width": "1.6",
          "stroke-dasharray": "4 3",
          "marker-end": "url(#lin-arrow)",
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
    const pathD = isBackEdge
      ? `M ${srcPos.x + nodeW / 2} ${srcPos.y} C ${srcPos.x + nodeW / 2} ${srcPos.y - 32}, ${dstPos.x + nodeW / 2} ${dstPos.y - 32}, ${dstPos.x + nodeW / 2} ${dstPos.y}`
      : `M ${x1} ${y1} C ${midX} ${y1}, ${midX} ${y2}, ${x2} ${y2}`;

    svg.appendChild(
      makeSvgEl("path", {
        d: pathD,
        fill: "none",
        stroke: isBackEdge ? "#bfb5ff" : e.role === "window_context" ? "#f0b429" : "#4fa3ff",
        "stroke-width": "1.8",
        "stroke-dasharray": isBackEdge ? "4 3" : "none",
        "marker-end": "url(#lin-arrow)",
      })
    );

    if (edgeLabel) {
      const lbl = makeSvgEl("text", {
        x: isBackEdge ? (srcPos.x + dstPos.x + nodeW) / 2 : midX,
        y: isBackEdge ? Math.min(srcPos.y, dstPos.y) - 22 : (y1 + y2) / 2 - 6,
        "text-anchor": "middle",
        fill: "#b8d4f4",
        "font-size": "10",
        "font-family": "monospace",
      });
      lbl.textContent = edgeLabel;
      svg.appendChild(lbl);
    }
  }

  for (const n of subNodes) {
    const p = pos.get(n.id);
    let fill = "#182230";
    let stroke = "#4b617d";
    if (n.kind === "source_column" || n.kind === "relation_input") {
      fill = "#13291f";
      stroke = "#38c172";
    } else if (n.kind === "output_column") {
      fill = "#192d4a";
      stroke = "#4fa3ff";
    }

    const g = makeSvgEl("g");
    g.appendChild(
      makeSvgEl("rect", {
        x: p.x,
        y: p.y,
        width: nodeW,
        height: nodeH,
        rx: "7",
        fill,
        stroke,
        "stroke-width": n.id === selectedCol.node_id ? "2.2" : "1.4",
      })
    );

    const kindTxt = makeSvgEl("text", {
      x: p.x + 10,
      y: p.y + 16,
      fill: "#93a4bc",
      "font-size": "10",
      "font-family": "monospace",
    });
    kindTxt.textContent = `${n.kind} · #${n.id}`;
    g.appendChild(kindTxt);

    const lblTxt = makeSvgEl("text", {
      x: p.x + 10,
      y: p.y + 34,
      fill: "#e6edf5",
      "font-size": "11",
      "font-weight": "700",
      "font-family": "monospace",
    });
    const fullLabel = formatLineageNodeLabel(n);
    lblTxt.textContent = fullLabel.length > 26 ? `${fullLabel.slice(0, 25)}…` : fullLabel;
    g.appendChild(lblTxt);
    svg.appendChild(g);
  }

  host.appendChild(svg);

  // Structured edge & source detail table
  const table = makeEl("table", "data-table");
  const thead = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const h of ["Upstream Node", "Downstream Node", "Role", "Transforms", "Via Table Ref / Alias"]) {
    hr.appendChild(makeEl("th", null, h));
  }
  thead.appendChild(hr);
  table.appendChild(thead);

  const tbody = document.createElement("tbody");
  if (subEdges.length === 0) {
    const tr = document.createElement("tr");
    const td = makeEl("td", "empty-state", "Constant / literal output column (no upstream column edges).");
    td.colSpan = 5;
    tr.appendChild(td);
    tbody.appendChild(tr);
  } else {
    for (const e of subEdges) {
      const tr = document.createElement("tr");
      tr.appendChild(makeEl("td", null, `#${e.to_node} ${formatLineageNodeLabel(nodeById.get(e.to_node))}`));
      tr.appendChild(makeEl("td", null, `#${e.from_node} ${formatLineageNodeLabel(nodeById.get(e.from_node))}`));
      tr.appendChild(makeEl("td", null, e.role || "direct"));
      tr.appendChild(makeEl("td", null, (e.transforms || []).join(", ") || "-"));
      const via =
        e.via_table_ref_id !== null && e.via_table_ref_id !== undefined
          ? `ref#${e.via_table_ref_id}${e.via_table_alias ? ` (${e.via_table_alias})` : ""}`
          : "-";
      tr.appendChild(makeEl("td", null, via));
      tbody.appendChild(tr);
    }
  }
  table.appendChild(tbody);
  detailHost.appendChild(table);
}

function renderLineageView(lineage) {
  clearChildren(dom.lineageColList);
  clearChildren(dom.lineagePredicates);
  dom.lineageJsonView.textContent = formatJsonBudgeted(lineage);

  if (!lineage || !Array.isArray(lineage.columns) || lineage.columns.length === 0) {
    state.selectedLineageNodeId = null;
    dom.lineageColList.appendChild(makeEl("div", "empty-state", "No lineage available."));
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
    const title = `#${col.index} ${col.is_wildcard ? "*" : col.name || "(anonymous)"}`;
    btn.appendChild(makeEl("strong", null, title));
    const srcCount = Array.isArray(col.sources) ? col.sources.length : 0;
    const trText = Array.isArray(col.transforms) && col.transforms.length > 0 ? col.transforms.join(", ") : "direct";
    btn.appendChild(makeEl("span", "col-item-sub", `${srcCount} src · ${trText} · node#${col.node_id}`));
    btn.addEventListener("click", () => {
      state.selectedLineageNodeId = col.node_id;
      renderLineageView(lineage);
    });
    dom.lineageColList.appendChild(btn);
  }

  // Query-level predicate sources & params
  const preds = Array.isArray(lineage.predicate_sources) ? lineage.predicate_sources : [];
  const params = Array.isArray(lineage.predicate_params) ? lineage.predicate_params : [];
  if (preds.length === 0 && params.length === 0) {
    dom.lineagePredicates.appendChild(makeEl("div", null, "None"));
  } else {
    for (const s of preds) {
      const alias = s.table_alias ? ` [${s.table_alias}]` : "";
      dom.lineagePredicates.appendChild(
        makeEl("div", null, `• ${s.qualified_name || s.column || "*"}${alias} (${s.role})`)
      );
    }
    if (params.length > 0) {
      dom.lineagePredicates.appendChild(makeEl("div", null, `Params: ${params.join(", ")}`));
    }
  }

  renderLineageSvg(dom.lineageSvgHost, dom.lineageDetailTable, lineage, selected);
}

// ---------- View 1 & View 4 Renderers ----------

function renderAnalyzeResult(payload, durationMs, docVersion, optionsHash) {
  state.lastAnalyze = payload;
  state.lastAnalyzeDocVersion = docVersion;
  state.lastAnalyzeOptionsHash = optionsHash;
  dom.latencyPill.textContent = `${durationMs.toFixed(1)} ms`;

  // Live Compiler view
  const resolvedDialect = payload.dialect || dom.dialectSelect.value || "sql.generic";
  dom.resolvedDialectBadge.textContent = resolvedDialect;

  const cteCount =
    payload.sql_plan && Array.isArray(payload.sql_plan.ctes) ? payload.sql_plan.ctes.length : 0;
  dom.cteCountBadge.textContent = `${cteCount} CTE${cteCount === 1 ? "" : "s"}`;

  if (payload.sql_plan && payload.sql_plan.is_recursive) {
    dom.recursiveBadge.classList.remove("hidden");
  } else {
    dom.recursiveBadge.classList.add("hidden");
  }

  const fullSql = payload.sql_plan && payload.sql_plan.full_sql ? payload.sql_plan.full_sql : payload.sql;
  renderHighlightedSql(dom.sqlOutput, fullSql, MAX_SQL_HIGHLIGHT_CHARS, MAX_SQL_PREVIEW_CHARS);
  dom.copySqlBtn.disabled = !fullSql;

  if (payload.ok) {
    setStatus("Compiled", "ok");
    renderDiagnostic(null, docVersion);
  } else {
    setStatus(`Error (${payload.stage || "failed"})`, "error");
    renderDiagnostic(payload.error, docVersion);
  }

  // X-Ray View (progressive stage visibility even on partial errors)
  dom.plStatusBadge.textContent = payload.pl_ast ? "ok" : "failed";
  dom.plStatusBadge.className = `badge badge-${payload.pl_ast ? "ok" : "error"}`;
  renderAstTree(dom.plTreeView, payload.pl_ast);
  dom.plJsonView.textContent = formatJsonBudgeted(payload.pl_ast);

  dom.rqStatusBadge.textContent = payload.rq_ir ? "ok" : payload.pl_ast ? "failed" : "skipped";
  dom.rqStatusBadge.className = `badge badge-${payload.rq_ir ? "ok" : payload.pl_ast ? "error" : "muted"}`;
  renderRqGraph(dom.rqGraphView, payload.rq_ir);
  dom.rqJsonView.textContent = formatJsonBudgeted(payload.rq_ir);

  dom.planStatusBadge.textContent = payload.sql_plan ? "ok" : payload.rq_ir ? "failed" : "skipped";
  dom.planStatusBadge.className = `badge badge-${payload.sql_plan ? "ok" : payload.rq_ir ? "error" : "muted"}`;
  renderSqlPlanCards(dom.planCardsView, payload.sql_plan);
  dom.planJsonView.textContent = formatJsonBudgeted(payload.sql_plan);

  // Lineage View
  renderLineageView(payload.lineage);
}

function renderCompareResults(payload) {
  clearChildren(dom.compareGrid);
  if (!payload || !payload.ok) {
    const errMsg = payload && payload.error ? payload.error.message : "Failed to compile across dialects.";
    dom.compareGrid.appendChild(makeEl("div", "empty-state", errMsg));
    return;
  }

  for (const item of payload.results || []) {
    const card = makeEl("div", "compare-card");
    const head = makeEl("div", "compare-card-head");
    head.appendChild(makeEl("strong", null, item.dialect));
    if (item.ok) {
      const info = `${item.cte_count} CTE${item.cte_count === 1 ? "" : "s"}${item.is_recursive ? " · REC" : ""}`;
      head.appendChild(makeEl("span", "badge badge-ok", info));
    } else {
      head.appendChild(makeEl("span", "badge badge-error", item.error ? item.error.code : "error"));
    }
    card.appendChild(head);

    const pre = makeEl("pre");
    if (item.ok) {
      renderHighlightedSql(
        pre,
        item.sql,
        MAX_COMPARE_HIGHLIGHT_CHARS,
        MAX_COMPARE_PREVIEW_CHARS
      );
    } else {
      pre.textContent = item.error ? item.error.message : "Compilation failed";
    }
    card.appendChild(pre);
    dom.compareGrid.appendChild(card);
  }
}

function renderPresetLibrary() {
  clearChildren(dom.presetSelect);
  clearChildren(dom.presetCards);

  for (const preset of state.presets) {
    const opt = makeEl("option", null, preset.title);
    opt.value = preset.id;
    dom.presetSelect.appendChild(opt);

    const card = makeEl("article", "preset-card");
    const head = makeEl("div", "preset-card-head");
    head.appendChild(makeEl("h4", null, preset.title));
    head.appendChild(
      makeEl(
        "span",
        `badge badge-${preset.expect_blocked ? "warn" : "ok"}`,
        preset.expect_blocked ? "Guardrail Block" : preset.default_dialect
      )
    );
    card.appendChild(head);
    card.appendChild(makeEl("p", null, preset.description));

    const loadBtn = makeEl("button", "btn btn-secondary", "Load in Editor");
    loadBtn.type = "button";
    loadBtn.dataset.presetId = preset.id;
    loadBtn.addEventListener("click", () => {
      loadPresetById(preset.id);
      activateTab("compiler");
    });
    card.appendChild(loadBtn);
    dom.presetCards.appendChild(card);
  }
}

function renderBenchmarkResults(payload, totalMs) {
  clearChildren(dom.benchResults);
  const rows = payload && Array.isArray(payload.results) ? payload.results : [];
  const passCount = rows.filter((r) => r.passedExpectation).length;
  dom.benchSummary.textContent = `${passCount}/${rows.length} matched expected behavior · total ${totalMs.toFixed(1)} ms`;

  const table = makeEl("table", "data-table");
  const thead = document.createElement("thead");
  const hr = document.createElement("tr");
  for (const h of ["Preset", "Dialect", "Expected", "Outcome", "CTEs", "Latency"]) {
    hr.appendChild(makeEl("th", null, h));
  }
  thead.appendChild(hr);
  table.appendChild(thead);

  const tbody = document.createElement("tbody");
  for (const row of rows) {
    const tr = document.createElement("tr");
    tr.appendChild(makeEl("td", null, row.title));
    tr.appendChild(makeEl("td", null, row.dialect));
    tr.appendChild(
      makeEl(
        "td",
        null,
        row.expectBlocked ? `block (${row.expectedErrorCode || "error"})` : "compile ok"
      )
    );
    const outTd = document.createElement("td");
    const outText = row.ok
      ? "Compiled"
      : `Blocked (${row.errorCode || "error"})`;
    outTd.appendChild(
      makeEl("span", `badge badge-${row.passedExpectation ? "ok" : "error"}`, outText)
    );
    tr.appendChild(outTd);
    tr.appendChild(makeEl("td", null, row.isRecursive ? `${row.cteCount} (REC)` : String(row.cteCount)));
    tr.appendChild(makeEl("td", null, `${row.durationMs.toFixed(2)} ms`));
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
  setStatus("Timed out", "error");
  dom.timeoutBannerMsg.textContent = `Worker request (${timedOutEntry.kind}) exceeded ${WATCHDOG_TIMEOUT_MS} ms and was terminated. Edit the query or click Run / Restart Worker to recover (no automatic retry loop).`;
  dom.timeoutBanner.classList.remove("hidden");
  setControlsEnabled(true);
}

function spawnWorker(initialActionKey, initialFn) {
  terminateWorker();
  if (typeof initialFn === "function") {
    state.pendingOnReady.set(initialActionKey || "default", initialFn);
  }
  state.workerTimedOut = false;
  dom.timeoutBanner.classList.add("hidden");
  state.workerGen += 1;
  const gen = state.workerGen;

  let worker;
  try {
    worker = new Worker("./worker.js", { type: "module" });
  } catch (err) {
    state.pendingOnReady.clear();
    setStatus("Worker error", "error");
    dom.setupBanner.classList.remove("hidden");
    dom.setupBannerTitle.textContent = "Unable to start Module Web Worker";
    dom.setupBannerDesc.textContent = `${err && err.message ? err.message : String(err)}. Serve examples/web-studio over HTTP (not file://):`;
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
    setStatus("Worker error", "error");
    dom.setupBanner.classList.remove("hidden");
    dom.setupBannerTitle.textContent = "Web Worker failed to load";
    dom.setupBannerDesc.textContent = `${event.message || "Module worker load error"}. Ensure the studio bundle is built and served over HTTP:`;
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

function handleWorkerMessage(msg, gen) {
  if (!msg || typeof msg !== "object") {
    return;
  }
  const pending = state.pending.get(msg.reqId);
  if (pending) {
    clearTimeout(pending.timer);
    state.pending.delete(msg.reqId);
  }
  if (gen !== state.workerGen) {
    return;
  }

  if (msg.initError) {
    terminateWorker();
    setStatus("Bundle missing", "error");
    dom.setupBanner.classList.remove("hidden");
    dom.setupBannerTitle.textContent = "MoonPRQL Studio ES module not found";
    dom.setupBannerDesc.textContent =
      msg.error && msg.error.message ? msg.error.message : "Build the JS ES module first:";
    setControlsEnabled(false);
    return;
  }

  if (msg.kind === "init") {
    if (!msg.ok || !msg.payload) {
      terminateWorker();
      setStatus("Init failed", "error");
      return;
    }
    state.workerReady = true;
    dom.setupBanner.classList.add("hidden");
    dom.versionBadge.textContent = `v${msg.payload.version || "0.1.0"}`;
    setControlsEnabled(true);
    setStatus("Ready", "ok");
    if (state.presets.length === 0 && Array.isArray(msg.payload.presets)) {
      state.presets = msg.payload.presets;
      renderPresetLibrary();
      if (state.presets.length > 0 && dom.editor.value.length === 0 && state.pendingOnReady.size === 0) {
        loadPresetById(state.presets[0].id);
        return;
      }
    }
    const queued = Array.from(state.pendingOnReady.values());
    state.pendingOnReady.clear();
    for (const cb of queued) {
      cb();
    }
    return;
  }

  const currentOpts = getCurrentOptions();

  if (msg.kind === "format") {
    // Discard stale format replies if the user edited the document after requesting Format
    if (
      msg.reqId !== state.latestReqByKind.format ||
      msg.docVersion !== state.docVersion
    ) {
      return;
    }
    const payload = msg.payload;
    if (payload && payload.ok && typeof payload.formatted === "string") {
      if (payload.formatted !== dom.editor.value) {
        dom.editor.value = payload.formatted;
        state.docVersion += 1;
        invalidateStaleOutputActions();
        updateEditorChrome();
      }
      requestAnalyze();
    } else if (payload && payload.error) {
      setStatus("Format error", "error");
      renderDiagnostic(payload.error, msg.docVersion);
    }
    return;
  }

  if (msg.kind === "analyze") {
    if (
      msg.reqId !== state.latestReqByKind.analyze ||
      msg.docVersion !== state.docVersion ||
      msg.optionsHash !== currentOpts.optionsHash
    ) {
      return;
    }
    if (msg.payload) {
      renderAnalyzeResult(msg.payload, msg.durationMs || 0, msg.docVersion, msg.optionsHash);
    }
    return;
  }

  if (msg.kind === "compile_all") {
    if (
      msg.reqId !== state.latestReqByKind.compile_all ||
      msg.docVersion !== state.docVersion ||
      msg.optionsHash !== currentOpts.optionsHash
    ) {
      return;
    }
    renderCompareResults(msg.payload);
    return;
  }

  if (msg.kind === "benchmark") {
    if (msg.reqId !== state.latestReqByKind.benchmark) {
      return;
    }
    renderBenchmarkResults(msg.payload, msg.durationMs || 0);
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
  setStatus("Compiling…", "warn");
  ensureWorkerAndRun("analyze", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "analyze",
      source: dom.editor.value,
      target: opts.target,
      compact: opts.compact,
      signatureComment: opts.signatureComment,
      maxSourceBytes: opts.maxSourceBytes,
      maxExpansionSteps: opts.maxExpansionSteps,
      maxCteCount: opts.maxCteCount,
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
      maxSourceBytes: opts.maxSourceBytes,
      maxExpansionSteps: opts.maxExpansionSteps,
      maxCteCount: opts.maxCteCount,
    });
  });
}

function requestFormat() {
  setStatus("Formatting…", "warn");
  ensureWorkerAndRun("format", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "format",
      source: dom.editor.value,
      maxSourceBytes: opts.maxSourceBytes,
    });
  });
}

function requestBenchmark() {
  dom.benchSummary.textContent = "Running all 6 presets in Web Worker…";
  ensureWorkerAndRun("benchmark", () => {
    const opts = getCurrentOptions();
    sendWorkerRequest({
      kind: "benchmark",
      compact: opts.compact,
      signatureComment: opts.signatureComment,
      maxSourceBytes: opts.maxSourceBytes,
      maxExpansionSteps: opts.maxExpansionSteps,
      maxCteCount: opts.maxCteCount,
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
  dom.editor.value = preset.source;
  state.docVersion += 1;
  state.selectedLineageNodeId = null;
  invalidateStaleOutputActions();
  updateEditorChrome();
  requestAnalyze();
}

function activateTab(tabId) {
  for (const btn of dom.tabBtns) {
    const active = btn.dataset.tab === tabId;
    btn.classList.toggle("active", active);
    btn.setAttribute("aria-selected", active ? "true" : "false");
  }
  for (const [key, panel] of Object.entries(dom.tabPanels)) {
    panel.classList.toggle("active", key === tabId);
  }
}

function wireJsonToggle(btn, primaryView, jsonView) {
  btn.addEventListener("click", () => {
    const showingJson = !jsonView.classList.contains("hidden");
    jsonView.classList.toggle("hidden", showingJson);
    primaryView.classList.toggle("hidden", !showingJson);
    btn.textContent = showingJson ? "Raw JSON" : "Visual View";
  });
}

// ---------- Event Wiring ----------

dom.editor.addEventListener("input", () => {
  state.docVersion += 1;
  invalidateStaleOutputActions();
  updateEditorChrome();
  scheduleAnalyze();
});

dom.editor.addEventListener("scroll", () => {
  dom.lineNumbers.scrollTop = dom.editor.scrollTop;
});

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
  dom.limitSourceBytes,
  dom.limitExpansionSteps,
  dom.limitCteCount,
]) {
  ctrl.addEventListener("change", () => {
    invalidateStaleOutputActions();
    requestAnalyze();
  });
}

dom.resetLimitsBtn.addEventListener("click", () => {
  dom.limitSourceBytes.value = "0";
  dom.limitExpansionSteps.value = "0";
  dom.limitCteCount.value = "0";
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
  // Discard late file import if the user edited the editor or started another import meanwhile.
  if (myImportSeq !== state.importSeq || state.docVersion !== startDocVersion) {
    return;
  }
  // Strip at most one leading UTF-8 BOM at editor import time so textarea.value
  // and Worker spans stay 100% aligned.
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
  if (state.compareOpen) {
    requestCompareAll();
  }
});

dom.closeCompareBtn.addEventListener("click", () => {
  state.compareOpen = false;
  dom.compareDrawer.classList.add("hidden");
});

dom.copySqlBtn.addEventListener("click", async () => {
  const opts = getCurrentOptions();
  if (
    state.lastAnalyzeDocVersion !== state.docVersion ||
    state.lastAnalyzeOptionsHash !== opts.optionsHash
  ) {
    return;
  }
  const fullSql =
    state.lastAnalyze && state.lastAnalyze.sql_plan && state.lastAnalyze.sql_plan.full_sql
      ? state.lastAnalyze.sql_plan.full_sql
      : state.lastAnalyze && state.lastAnalyze.sql
        ? state.lastAnalyze.sql
        : "";
  if (!fullSql) {
    return;
  }
  try {
    if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
      await navigator.clipboard.writeText(fullSql);
      const prev = dom.copySqlBtn.textContent;
      dom.copySqlBtn.textContent = "Copied!";
      setTimeout(() => {
        dom.copySqlBtn.textContent = prev;
      }, 1200);
    }
  } catch {
    // Clipboard access may be denied in insecure contexts; leave UI functional.
  }
});

dom.runBenchBtn.addEventListener("click", requestBenchmark);

for (const btn of dom.tabBtns) {
  btn.addEventListener("click", () => activateTab(btn.dataset.tab));
}

wireJsonToggle(dom.plJsonToggle, dom.plTreeView, dom.plJsonView);
wireJsonToggle(dom.rqJsonToggle, dom.rqGraphView, dom.rqJsonView);
wireJsonToggle(dom.planJsonToggle, dom.planCardsView, dom.planJsonView);
dom.lineageJsonToggle.addEventListener("click", () => {
  const showingJson = !dom.lineageJsonView.classList.contains("hidden");
  dom.lineageJsonView.classList.toggle("hidden", showingJson);
  dom.lineageSvgHost.classList.toggle("hidden", !showingJson);
  dom.lineageDetailTable.classList.toggle("hidden", !showingJson);
  dom.lineageJsonToggle.textContent = showingJson ? "Raw JSON" : "Visual View";
});

updateEditorChrome();
spawnWorker();
