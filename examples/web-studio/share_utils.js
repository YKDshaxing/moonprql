export const SHARE_HASH_PREFIX = "#s=";
export const MAX_SHARE_SOURCE_CHARS = 24576;
export const MAX_SHARE_HASH_CHARS = 36000;

const ALLOWED_DIALECTS = new Set([
  "",
  "sql.generic",
  "sql.sqlite",
  "sql.postgres",
  "sql.mysql",
  "sql.duckdb",
  "sql.clickhouse",
  "sql.bigquery",
  "sql.ansi",
  "sql.mssql",
  "sql.snowflake",
  "sql.redshift",
  "sql.glaredb",
  "sql.oracle",
]);

const ALLOWED_SQLITE_PROFILES = new Set(["minimal", "math", "math-regexp"]);
const ALLOWED_INTERSECT_MODES = new Set(["upstream", "bag-all"]);

export const DEFAULT_POLICIES = Object.freeze({
  semantic: Object.freeze({
    strict_duplicate_aliases: false,
    strict_return_types: false,
    first_last_explicit_frames: false,
  }),
  sql: Object.freeze({
    reject_format_specifiers: false,
    sqlite_profile: "math",
    intersect_mode: "upstream",
  }),
});

export function normalizePolicies(raw) {
  const sem = raw && typeof raw.semantic === "object" && raw.semantic ? raw.semantic : {};
  const sql = raw && typeof raw.sql === "object" && raw.sql ? raw.sql : {};
  const sqliteProfile =
    typeof sql.sqlite_profile === "string" && ALLOWED_SQLITE_PROFILES.has(sql.sqlite_profile)
      ? sql.sqlite_profile
      : "math";
  const intersectMode =
    typeof sql.intersect_mode === "string" && ALLOWED_INTERSECT_MODES.has(sql.intersect_mode)
      ? sql.intersect_mode
      : "upstream";
  return {
    semantic: {
      strict_duplicate_aliases: Boolean(sem.strict_duplicate_aliases),
      strict_return_types: Boolean(sem.strict_return_types),
      first_last_explicit_frames: Boolean(sem.first_last_explicit_frames),
    },
    sql: {
      reject_format_specifiers: Boolean(sql.reject_format_specifiers),
      sqlite_profile: sqliteProfile,
      intersect_mode: intersectMode,
    },
  };
}

export function hasNonDefaultPolicies(policies) {
  const norm = normalizePolicies(policies);
  return (
    norm.semantic.strict_duplicate_aliases ||
    norm.semantic.strict_return_types ||
    norm.semantic.first_last_explicit_frames ||
    norm.sql.reject_format_specifiers ||
    norm.sql.sqlite_profile !== "math" ||
    norm.sql.intersect_mode !== "upstream"
  );
}

function normalizeSharedTarget(raw) {
  if (typeof raw !== "string") {
    return "";
  }
  const trimmed = raw.trim().toLowerCase();
  if (trimmed === "" || trimmed === "sql.any" || trimmed === "any") {
    return "";
  }
  return ALLOWED_DIALECTS.has(trimmed) ? trimmed : "";
}

const ALLOWED_TABS = new Set(["compiler", "xray", "lineage", "lab"]);
const ALLOWED_LANGS = new Set(["zh", "en"]);

function bytesToBase64Url(bytes) {
  let binary = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function base64UrlToBytes(b64url) {
  if (!/^[A-Za-z0-9_-]+$/.test(b64url)) {
    return null;
  }
  const padLen = (4 - (b64url.length % 4)) % 4;
  const padded = b64url.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat(padLen);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

export function encodeShareState(input) {
  if (!input || typeof input.source !== "string") {
    return { ok: false, reason: "invalid" };
  }
  if (input.source.length > MAX_SHARE_SOURCE_CHARS) {
    return { ok: false, reason: "too_large" };
  }
  const normPolicies = normalizePolicies(input.policies);
  const includePolicies = hasNonDefaultPolicies(normPolicies);
  const payload = {
    v: includePolicies ? 2 : 1,
    q: input.source,
    d: normalizeSharedTarget(input.target),
    c: input.compact ? 1 : 0,
    s: input.signatureComment ? 1 : 0,
    t: ALLOWED_TABS.has(input.tab) ? input.tab : "compiler",
    l: ALLOWED_LANGS.has(input.lang) ? input.lang : "zh",
  };
  if (includePolicies) {
    payload.p = {
      sda: normPolicies.semantic.strict_duplicate_aliases ? 1 : 0,
      srt: normPolicies.semantic.strict_return_types ? 1 : 0,
      flef: normPolicies.semantic.first_last_explicit_frames ? 1 : 0,
      rfs: normPolicies.sql.reject_format_specifiers ? 1 : 0,
      sp: normPolicies.sql.sqlite_profile,
      im: normPolicies.sql.intersect_mode,
    };
  }
  try {
    const jsonBytes = new TextEncoder().encode(JSON.stringify(payload));
    const encoded = bytesToBase64Url(jsonBytes);
    const hash = `${SHARE_HASH_PREFIX}${encoded}`;
    if (hash.length > MAX_SHARE_HASH_CHARS) {
      return { ok: false, reason: "too_large" };
    }
    return { ok: true, hash };
  } catch {
    return { ok: false, reason: "encode_failed" };
  }
}

export function decodeShareHash(rawHash) {
  if (typeof rawHash !== "string" || !rawHash.startsWith(SHARE_HASH_PREFIX)) {
    return null;
  }
  if (rawHash.length > MAX_SHARE_HASH_CHARS) {
    return null;
  }
  const token = rawHash.slice(SHARE_HASH_PREFIX.length).trim();
  if (!token) {
    return null;
  }
  try {
    const bytes = base64UrlToBytes(token);
    if (!bytes) {
      return null;
    }
    const jsonStr = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    const parsed = JSON.parse(jsonStr);
    if (
      !parsed ||
      typeof parsed !== "object" ||
      (parsed.v !== 1 && parsed.v !== 2) ||
      typeof parsed.q !== "string"
    ) {
      return null;
    }
    if (parsed.q.length > MAX_SHARE_SOURCE_CHARS) {
      return null;
    }
    const source = parsed.q.startsWith("\uFEFF") ? parsed.q.slice(1) : parsed.q;
    let policies;
    if (parsed.v === 1) {
      policies = normalizePolicies(null);
    } else {
      const p = parsed.p;
      if (!p || typeof p !== "object" || Array.isArray(p)) {
        return null;
      }
      const allowedPKeys = new Set(["sda", "srt", "flef", "rfs", "sp", "im"]);
      for (const key of Object.keys(p)) {
        if (!allowedPKeys.has(key)) {
          return null;
        }
      }
      const isBit = (v) => v === 0 || v === 1;
      if (
        !isBit(p.sda) ||
        !isBit(p.srt) ||
        !isBit(p.flef) ||
        !isBit(p.rfs) ||
        typeof p.sp !== "string" ||
        !ALLOWED_SQLITE_PROFILES.has(p.sp) ||
        typeof p.im !== "string" ||
        !ALLOWED_INTERSECT_MODES.has(p.im)
      ) {
        return null;
      }
      policies = normalizePolicies({
        semantic: {
          strict_duplicate_aliases: p.sda === 1,
          strict_return_types: p.srt === 1,
          first_last_explicit_frames: p.flef === 1,
        },
        sql: {
          reject_format_specifiers: p.rfs === 1,
          sqlite_profile: p.sp,
          intersect_mode: p.im,
        },
      });
    }
    return {
      source,
      target: normalizeSharedTarget(parsed.d),
      compact: Boolean(parsed.c),
      signatureComment: Boolean(parsed.s),
      tab: typeof parsed.t === "string" && ALLOWED_TABS.has(parsed.t) ? parsed.t : "compiler",
      lang: typeof parsed.l === "string" && ALLOWED_LANGS.has(parsed.l) ? parsed.l : null,
      policies,
    };
  } catch {
    return null;
  }
}

export function sanitizeFilenameSegment(raw, fallback = "query") {
  if (typeof raw !== "string" || raw.trim() === "") {
    return fallback;
  }
  const cleaned = raw
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9._-]+/g, "_")
    .replace(/^[_.-]+|[_.-]+$/g, "")
    .slice(0, 48);
  return cleaned || fallback;
}
