import {
  studio_info,
  studio_analyze_v2,
  studio_compare_v2,
  studio_format_v2,
} from "./dist/moonprql_studio.js";

/**
 * Structured error thrown by MoonPRQL SDK operations when option validation,
 * parsing, semantic resolution, or SQL generation fails.
 */
export class MoonprqlError extends Error {
  constructor(err) {
    const detail = err && typeof err === "object" ? err : {};
    super(detail.message || "MoonPRQL compilation failed");
    this.name = "MoonprqlError";
    this.stage = detail.stage || "internal";
    this.code = detail.code || "runtime_error";
    this.hint = detail.hint ?? null;
    this.rendered = detail.rendered ?? null;
    this.span = detail.span ?? null;
  }
}

function makeOptionsError(code, message, hint = null) {
  return new MoonprqlError({
    stage: "options",
    code,
    message,
    hint,
    rendered: null,
    span: null,
  });
}

function parseEnvelope(raw, fallbackStage) {
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch (err) {
    throw new MoonprqlError({
      stage: fallbackStage,
      code: "invalid_engine_json",
      message: err && err.message ? String(err.message) : String(err),
    });
  }
  if (!parsed || typeof parsed !== "object") {
    throw new MoonprqlError({
      stage: fallbackStage,
      code: "invalid_engine_json",
      message: "MoonPRQL engine returned a non-object response",
    });
  }
  return parsed;
}

function safeGetPrototypeOf(val, label) {
  try {
    return Object.getPrototypeOf(val);
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed to inspect prototype: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
}

function safeOwnKeys(val, label) {
  try {
    return Reflect.ownKeys(val);
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed to enumerate keys: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
}

function assertPlainOptionsObject(val, label) {
  if (val === null || typeof val !== "object") {
    throw makeOptionsError("invalid_options", `${label} must be a plain object`);
  }
  let isArr;
  try {
    isArr = Array.isArray(val);
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed to inspect object: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
  if (isArr) {
    throw makeOptionsError("invalid_options", `${label} must be a plain object`);
  }
  const proto = safeGetPrototypeOf(val, label);
  if (proto !== Object.prototype && proto !== null) {
    throw makeOptionsError("invalid_options", `${label} must be a plain object`);
  }
  let ownToJson;
  try {
    ownToJson = Object.getOwnPropertyDescriptor(val, "toJSON");
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed while checking toJSON: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
  if (ownToJson !== undefined) {
    throw makeOptionsError("invalid_options", `${label} must not define a custom toJSON property`);
  }
  let protoToJson;
  try {
    protoToJson = val.toJSON;
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed while checking toJSON: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
  if (typeof protoToJson === "function") {
    throw makeOptionsError("invalid_options", `${label} must not define a custom toJSON method`);
  }
}

function readOwnDataProperty(obj, key, label) {
  let desc;
  try {
    desc = Object.getOwnPropertyDescriptor(obj, key);
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      `${label} failed to inspect property \`${key}\`: ${err && err.message ? String(err.message) : String(err)}`
    );
  }
  if (!desc) {
    return undefined;
  }
  if ("get" in desc || "set" in desc) {
    throw makeOptionsError("invalid_options", `${label} must not use accessor property \`${key}\``);
  }
  return desc.value;
}

const ALLOWED_LIMIT_KEYS = new Set([
  "max_source_bytes",
  "max_tokens",
  "max_ast_nodes",
  "max_parse_depth",
  "max_call_depth",
  "max_expansion_steps",
  "max_cte_count",
  "max_output_bytes",
]);

const ALLOWED_SEMANTIC_POLICY_KEYS = new Set([
  "strict_duplicate_aliases",
  "strict_return_types",
  "first_last_explicit_frames",
]);

const ALLOWED_SQL_POLICY_KEYS = new Set([
  "reject_format_specifiers",
  "sqlite_profile",
  "intersect_mode",
]);

function validateLimitsObject(limits) {
  if (limits === null) {
    return null;
  }
  assertPlainOptionsObject(limits, "option `limits`");
  const out = Object.create(null);
  for (const key of safeOwnKeys(limits, "option `limits`")) {
    if (typeof key !== "string") {
      throw makeOptionsError("invalid_options", "option `limits` must not contain symbol keys");
    }
    if (!ALLOWED_LIMIT_KEYS.has(key)) {
      throw makeOptionsError(
        "invalid_options",
        `unknown limit key \`${key}\``,
        "supported limits: max_source_bytes, max_tokens, max_ast_nodes, max_parse_depth, max_call_depth, max_expansion_steps, max_cte_count, max_output_bytes"
      );
    }
    const val = readOwnDataProperty(limits, key, "option `limits`");
    if (val === undefined) {
      continue;
    }
    if (val === null) {
      out[key] = null;
      continue;
    }
    if (
      typeof val !== "number" ||
      !Number.isInteger(val) ||
      val < -2147483648 ||
      val > 2147483647
    ) {
      throw makeOptionsError(
        "invalid_limit",
        `${key} must be a safe 32-bit integer (0 for default, or positive within safe ceiling)`
      );
    }
    out[key] = val;
  }
  return out;
}

function validateSemanticPolicyObject(pol) {
  if (pol === null) {
    return null;
  }
  assertPlainOptionsObject(pol, "option `semantic_policy`");
  const out = Object.create(null);
  for (const key of safeOwnKeys(pol, "option `semantic_policy`")) {
    if (typeof key !== "string") {
      throw makeOptionsError(
        "invalid_options",
        "option `semantic_policy` must not contain symbol keys"
      );
    }
    if (!ALLOWED_SEMANTIC_POLICY_KEYS.has(key)) {
      throw makeOptionsError(
        "invalid_options",
        `unknown semantic_policy key \`${key}\``,
        "supported keys: strict_duplicate_aliases, strict_return_types, first_last_explicit_frames"
      );
    }
    const val = readOwnDataProperty(pol, key, "option `semantic_policy`");
    if (val === undefined) {
      continue;
    }
    if (typeof val !== "boolean") {
      throw makeOptionsError("invalid_options", `option \`semantic_policy.${key}\` must be a boolean`);
    }
    out[key] = val;
  }
  return out;
}

function validateSqlPolicyObject(pol) {
  if (pol === null) {
    return null;
  }
  assertPlainOptionsObject(pol, "option `sql_policy`");
  const out = Object.create(null);
  for (const key of safeOwnKeys(pol, "option `sql_policy`")) {
    if (typeof key !== "string") {
      throw makeOptionsError("invalid_options", "option `sql_policy` must not contain symbol keys");
    }
    if (!ALLOWED_SQL_POLICY_KEYS.has(key)) {
      throw makeOptionsError(
        "invalid_options",
        `unknown sql_policy key \`${key}\``,
        "supported keys: reject_format_specifiers, sqlite_profile, intersect_mode"
      );
    }
    const val = readOwnDataProperty(pol, key, "option `sql_policy`");
    if (val === undefined) {
      continue;
    }
    if (key === "reject_format_specifiers") {
      if (typeof val !== "boolean") {
        throw makeOptionsError(
          "invalid_options",
          "option `sql_policy.reject_format_specifiers` must be a boolean"
        );
      }
    } else if (typeof val !== "string") {
      throw makeOptionsError("invalid_options", `option \`sql_policy.${key}\` must be a string`);
    }
    out[key] = val;
  }
  return out;
}

function validateAndSerializeOptions(options, keyMap, fixedExtra = {}) {
  const out = Object.create(null);
  if (options !== undefined && options !== null) {
    assertPlainOptionsObject(options, "options");
    for (const key of safeOwnKeys(options, "options")) {
      if (typeof key !== "string") {
        throw makeOptionsError("invalid_options", "options must not contain symbol keys");
      }
      const mappedKey = Object.prototype.hasOwnProperty.call(keyMap, key) ? keyMap[key] : null;
      if (!mappedKey) {
        throw makeOptionsError("invalid_options", `unknown option \`${key}\``);
      }
      const val = readOwnDataProperty(options, key, "options");
      if (val === undefined) {
        continue;
      }
      if (Object.prototype.hasOwnProperty.call(out, mappedKey)) {
        throw makeOptionsError("invalid_options", `duplicate option \`${mappedKey}\``);
      }
      if (mappedKey === "limits") {
        out[mappedKey] = validateLimitsObject(val);
      } else if (mappedKey === "semantic_policy") {
        out[mappedKey] = validateSemanticPolicyObject(val);
      } else if (mappedKey === "sql_policy") {
        out[mappedKey] = validateSqlPolicyObject(val);
      } else if (mappedKey === "target") {
        if (val !== null && typeof val !== "string") {
          throw makeOptionsError("invalid_options", "option `target` must be a string or null");
        }
        out[mappedKey] = val;
      } else if (
        mappedKey === "compact" ||
        mappedKey === "signature_comment" ||
        mappedKey === "detailed_lineage" ||
        mappedKey === "redact_credentials"
      ) {
        if (typeof val !== "boolean") {
          throw makeOptionsError("invalid_options", `option \`${mappedKey}\` must be a boolean`);
        }
        out[mappedKey] = val;
      } else {
        out[mappedKey] = val;
      }
    }
  }
  for (const [fk, fv] of Object.entries(fixedExtra)) {
    out[fk] = fv;
  }
  try {
    return JSON.stringify(out);
  } catch (err) {
    throw makeOptionsError(
      "invalid_options",
      err && err.message ? String(err.message) : "failed to serialize options"
    );
  }
}

const COMPILE_KEYS = {
  target: "target",
  compact: "compact",
  signature_comment: "signature_comment",
  signatureComment: "signature_comment",
  limits: "limits",
  semantic_policy: "semantic_policy",
  semanticPolicy: "semantic_policy",
  sql_policy: "sql_policy",
  sqlPolicy: "sql_policy",
};

const COMPARE_KEYS = {
  compact: "compact",
  signature_comment: "signature_comment",
  signatureComment: "signature_comment",
  limits: "limits",
  semantic_policy: "semantic_policy",
  semanticPolicy: "semantic_policy",
  sql_policy: "sql_policy",
  sqlPolicy: "sql_policy",
};

const PARSE_KEYS = {
  limits: "limits",
};

const RESOLVE_KEYS = {
  limits: "limits",
  semantic_policy: "semantic_policy",
  semanticPolicy: "semantic_policy",
};

const LINEAGE_KEYS = {
  limits: "limits",
  semantic_policy: "semantic_policy",
  semanticPolicy: "semantic_policy",
  detailed: "detailed_lineage",
  detailed_lineage: "detailed_lineage",
  detailedLineage: "detailed_lineage",
  redact_credentials: "redact_credentials",
  redactCredentials: "redact_credentials",
};

/**
 * Return compiler metadata: version, 13 supported SQL dialects, semantic targets,
 * default limits, safe JS ceilings, default policies, and 12 canonical presets.
 */
export function info() {
  const res = parseEnvelope(studio_info(), "init");
  if (!res.ok) {
    throw new MoonprqlError(res.error);
  }
  return {
    version: res.version,
    dialects: res.dialects,
    semantic_targets: res.semantic_targets,
    limits_default: res.limits_default,
    limits_ceiling: res.limits_ceiling,
    policies_default: res.policies_default,
    presets: res.presets,
  };
}

/**
 * Compile a PRQL 0.13 query string into SQL for the requested target dialect
 * (or the query's `prql target:...` header, defaulting to `sql.generic`).
 */
export function compile(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, COMPILE_KEYS, { stop_after: "sql" });
  const res = parseEnvelope(studio_analyze_v2(source, optsJson), "analyze");
  if (!res.ok || typeof res.sql !== "string") {
    throw new MoonprqlError(res.error);
  }
  return res.sql;
}

/**
 * Parse and resolve a PRQL query once, then compile across all 13 SQL dialects.
 * Per-dialect SQL failures are returned inside each item of `results`.
 */
export function compileAllDialects(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, COMPARE_KEYS);
  const res = parseEnvelope(studio_compare_v2(source, optsJson), "compare");
  if (!res.ok) {
    throw new MoonprqlError(res.error);
  }
  return {
    limits: res.limits,
    policies: res.policies,
    results: res.results,
  };
}

/**
 * Parse a PRQL program into its PL AST JSON object without running resolution or SQL generation.
 */
export function parse(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, PARSE_KEYS, { stop_after: "parse" });
  const res = parseEnvelope(studio_analyze_v2(source, optsJson), "parse");
  if (!res.ok || !res.pl_ast) {
    throw new MoonprqlError(res.error);
  }
  return res.pl_ast;
}

/**
 * Resolve a PRQL query into its database-independent RQ IR JSON object.
 */
export function resolve(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, RESOLVE_KEYS, { stop_after: "resolve" });
  const res = parseEnvelope(studio_analyze_v2(source, optsJson), "resolve");
  if (!res.ok || !res.rq_ir) {
    throw new MoonprqlError(res.error);
  }
  return res.rq_ir;
}

/**
 * Canonically format a PRQL source string.
 */
export function format(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, PARSE_KEYS);
  const res = parseEnvelope(studio_format_v2(source, optsJson), "format");
  if (!res.ok || typeof res.formatted !== "string") {
    throw new MoonprqlError(res.error);
  }
  return res.formatted;
}

/**
 * Analyze column-level lineage for a PRQL query.
 * When `options.detailed` is `true`, returns `DetailedLineage` including validated
 * `file_sources` (with URI credentials redacted by default) and live `execution_dependencies`.
 */
export function lineage(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, LINEAGE_KEYS, { stop_after: "lineage" });
  const parsedOpts = JSON.parse(optsJson);
  const wantDetailed = Boolean(parsedOpts.detailed_lineage);
  const res = parseEnvelope(studio_analyze_v2(source, optsJson), "lineage");
  if (!res.ok) {
    throw new MoonprqlError(res.error);
  }
  return wantDetailed ? res.detailed_lineage : res.lineage;
}

/**
 * Compile a PRQL query and return its structured Anchor-split SQL CTE plan summary.
 */
export function inspectPlan(source, options = {}) {
  const optsJson = validateAndSerializeOptions(options, COMPILE_KEYS, { stop_after: "sql" });
  const res = parseEnvelope(studio_analyze_v2(source, optsJson), "sql");
  if (!res.ok || !res.sql_plan) {
    throw new MoonprqlError(res.error);
  }
  return res.sql_plan;
}
