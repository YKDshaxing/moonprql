// Pure Worker message handler shared between browser Module Worker (`worker.js`)
// and Node.js protocol regression tests (`scripts/test_web_studio.py`).

function nowMs() {
  if (typeof performance !== "undefined" && typeof performance.now === "function") {
    return performance.now();
  }
  return Date.now();
}

function safeJsonParse(raw, fallbackStage) {
  try {
    return JSON.parse(raw);
  } catch (err) {
    return {
      ok: false,
      stage: fallbackStage,
      error: {
        stage: fallbackStage,
        code: "invalid_engine_json",
        message: err && err.message ? String(err.message) : String(err),
        hint: null,
        rendered: null,
        span: null,
      },
    };
  }
}

function normalizeLimitArg(val) {
  if (val === undefined || val === null) {
    return 0;
  }
  if (typeof val === "number" && Number.isInteger(val) && val >= -2147483648 && val <= 2147483647) {
    return val;
  }
  return -1;
}

export function createWorkerHandler(loadEngine) {
  let engine = null;
  let loadError = null;
  let cachedInfo = null;

  async function ensureEngine() {
    if (engine) {
      return engine;
    }
    if (loadError) {
      throw loadError;
    }
    try {
      const mod = await loadEngine();
      if (
        !mod ||
        typeof mod.studio_info !== "function" ||
        typeof mod.studio_analyze !== "function" ||
        typeof mod.studio_format !== "function" ||
        typeof mod.studio_compile_all_dialects !== "function"
      ) {
        throw new Error(
          "Loaded bundle is missing required studio_* exports. Rebuild via `python scripts/build_web_studio.py`."
        );
      }
      engine = mod;
      return engine;
    } catch (err) {
      loadError = err;
      throw err;
    }
  }

  return async function handleMessage(msg) {
    const reqId = msg && typeof msg.reqId === "number" ? msg.reqId : 0;
    const kind = msg && typeof msg.kind === "string" ? msg.kind : "";
    const docVersion = msg && typeof msg.docVersion === "number" ? msg.docVersion : 0;
    const optionsHash = msg && typeof msg.optionsHash === "string" ? msg.optionsHash : "";
    const started = nowMs();

    let mod;
    try {
      mod = await ensureEngine();
    } catch (err) {
      const detail = err && err.message ? String(err.message) : String(err);
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: false,
        initError: true,
        durationMs: Number((nowMs() - started).toFixed(3)),
        error: {
          stage: "init",
          code: "bundle_unavailable",
          message: `Failed to load MoonPRQL Studio engine: ${detail}`,
          hint: "Run `python scripts/build_web_studio.py` and serve `examples/web-studio` over HTTP.",
          rendered: null,
          span: null,
        },
      };
    }

    if (kind === "init") {
      if (!cachedInfo) {
        cachedInfo = safeJsonParse(mod.studio_info(), "init");
      }
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: Boolean(cachedInfo && cachedInfo.ok),
        durationMs: Number((nowMs() - started).toFixed(3)),
        payload: cachedInfo,
      };
    }

    if (kind === "analyze") {
      const source = typeof msg.source === "string" ? msg.source : "";
      const target = typeof msg.target === "string" ? msg.target : "";
      const compact = Boolean(msg.compact);
      const signatureComment = Boolean(msg.signatureComment);
      const maxSourceBytes = normalizeLimitArg(msg.maxSourceBytes);
      const maxExpansionSteps = normalizeLimitArg(msg.maxExpansionSteps);
      const maxCteCount = normalizeLimitArg(msg.maxCteCount);
      const raw = mod.studio_analyze(
        source,
        target,
        compact,
        signatureComment,
        maxSourceBytes,
        maxExpansionSteps,
        maxCteCount
      );
      const payload = safeJsonParse(raw, "analyze");
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: Boolean(payload && payload.ok),
        durationMs: Number((nowMs() - started).toFixed(3)),
        payload,
      };
    }

    if (kind === "format") {
      const source = typeof msg.source === "string" ? msg.source : "";
      const maxSourceBytes = normalizeLimitArg(msg.maxSourceBytes);
      const raw = mod.studio_format(source, maxSourceBytes);
      const payload = safeJsonParse(raw, "format");
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: Boolean(payload && payload.ok),
        durationMs: Number((nowMs() - started).toFixed(3)),
        payload,
      };
    }

    if (kind === "compile_all") {
      const source = typeof msg.source === "string" ? msg.source : "";
      const compact = Boolean(msg.compact);
      const signatureComment = Boolean(msg.signatureComment);
      const maxSourceBytes = normalizeLimitArg(msg.maxSourceBytes);
      const maxExpansionSteps = normalizeLimitArg(msg.maxExpansionSteps);
      const maxCteCount = normalizeLimitArg(msg.maxCteCount);
      const raw = mod.studio_compile_all_dialects(
        source,
        compact,
        signatureComment,
        maxSourceBytes,
        maxExpansionSteps,
        maxCteCount
      );
      const payload = safeJsonParse(raw, "compile_all");
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: Boolean(payload && payload.ok),
        durationMs: Number((nowMs() - started).toFixed(3)),
        payload,
      };
    }

    if (kind === "benchmark") {
      if (!cachedInfo) {
        cachedInfo = safeJsonParse(mod.studio_info(), "init");
      }
      const presets = cachedInfo && Array.isArray(cachedInfo.presets) ? cachedInfo.presets : [];
      const compact = Boolean(msg.compact);
      const signatureComment = Boolean(msg.signatureComment);
      const maxSourceBytes = normalizeLimitArg(msg.maxSourceBytes);
      const maxExpansionSteps = normalizeLimitArg(msg.maxExpansionSteps);
      const maxCteCount = normalizeLimitArg(msg.maxCteCount);

      const results = [];
      for (const preset of presets) {
        const t0 = nowMs();
        const raw = mod.studio_analyze(
          preset.source,
          preset.default_dialect,
          compact,
          signatureComment,
          maxSourceBytes,
          maxExpansionSteps,
          maxCteCount
        );
        const elapsed = Number((nowMs() - t0).toFixed(3));
        const res = safeJsonParse(raw, "benchmark");
        const passedExpectation = preset.expect_blocked
          ? !res.ok &&
            (!preset.expected_error_code ||
              (res.error && res.error.code === preset.expected_error_code))
          : Boolean(res.ok);
        results.push({
          id: preset.id,
          title: preset.title,
          category: preset.category,
          dialect: preset.default_dialect,
          expectBlocked: Boolean(preset.expect_blocked),
          expectedErrorCode: preset.expected_error_code || null,
          ok: Boolean(res.ok),
          passedExpectation,
          cteCount: res.sql_plan && Array.isArray(res.sql_plan.ctes) ? res.sql_plan.ctes.length : 0,
          isRecursive: Boolean(res.sql_plan && res.sql_plan.is_recursive),
          errorCode: res.error ? res.error.code : null,
          durationMs: elapsed,
        });
      }
      return {
        reqId,
        kind,
        docVersion,
        optionsHash,
        ok: true,
        durationMs: Number((nowMs() - started).toFixed(3)),
        payload: { results },
      };
    }

    return {
      reqId,
      kind,
      docVersion,
      optionsHash,
      ok: false,
      durationMs: Number((nowMs() - started).toFixed(3)),
      error: {
        stage: "worker",
        code: "unknown_message_kind",
        message: `Unknown worker message kind: ${kind}`,
        hint: null,
        rendered: null,
        span: null,
      },
    };
  };
}
