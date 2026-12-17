export type SqlDialect =
  | "sql.generic"
  | "sql.sqlite"
  | "sql.postgres"
  | "sql.mysql"
  | "sql.duckdb"
  | "sql.clickhouse"
  | "sql.bigquery"
  | "sql.ansi"
  | "sql.mssql"
  | "sql.snowflake"
  | "sql.redshift"
  | "sql.glaredb"
  | "sql.oracle"
  | "sql.any"
  | "";

export type SqliteProfile = "minimal" | "math" | "math-regexp";
export type IntersectMode = "upstream" | "bag-all";

export interface CompileLimitsInput {
  max_source_bytes?: number;
  max_tokens?: number;
  max_ast_nodes?: number;
  max_parse_depth?: number;
  max_call_depth?: number;
  max_expansion_steps?: number;
  max_cte_count?: number;
  max_output_bytes?: number;
}

export interface SemanticPolicyInput {
  strict_duplicate_aliases?: boolean;
  strict_return_types?: boolean;
  first_last_explicit_frames?: boolean;
}

export interface SqlPolicyInput {
  reject_format_specifiers?: boolean;
  sqlite_profile?: SqliteProfile;
  intersect_mode?: IntersectMode;
}

export interface CompileOptions {
  target?: SqlDialect | (string & {}) | null;
  compact?: boolean;
  signature_comment?: boolean;
  signatureComment?: boolean;
  limits?: CompileLimitsInput;
  semantic_policy?: SemanticPolicyInput;
  semanticPolicy?: SemanticPolicyInput;
  sql_policy?: SqlPolicyInput;
  sqlPolicy?: SqlPolicyInput;
}

export interface CompareOptions {
  compact?: boolean;
  signature_comment?: boolean;
  signatureComment?: boolean;
  limits?: CompileLimitsInput;
  semantic_policy?: SemanticPolicyInput;
  semanticPolicy?: SemanticPolicyInput;
  sql_policy?: SqlPolicyInput;
  sqlPolicy?: SqlPolicyInput;
}

export interface ParseOptions {
  limits?: CompileLimitsInput;
}

export interface ResolveOptions {
  limits?: CompileLimitsInput;
  semantic_policy?: SemanticPolicyInput;
  semanticPolicy?: SemanticPolicyInput;
}

export interface LineageOptions extends ResolveOptions {
  detailed?: boolean;
  detailed_lineage?: boolean;
  detailedLineage?: boolean;
  redact_credentials?: boolean;
  redactCredentials?: boolean;
}

export interface MappedSpan {
  byte_start: number;
  byte_end: number;
  utf16_start: number;
  utf16_end: number;
  start_line: number;
  start_col: number;
  end_line: number;
  end_col: number;
}

export interface ErrorDetail {
  stage: string;
  code: string;
  message: string;
  hint: string | null;
  rendered: string | null;
  span: MappedSpan | null;
}

export declare class MoonprqlError extends Error {
  readonly stage: string;
  readonly code: string;
  readonly hint: string | null;
  readonly rendered: string | null;
  readonly span: MappedSpan | null;
  constructor(err: Partial<ErrorDetail>);
}

export interface CteStageSummary {
  name: string;
  materialized: boolean;
  sql: string;
}

export interface SqlPlanSummary {
  dialect: string;
  is_recursive: boolean;
  ctes: CteStageSummary[];
  main_sql: string;
  full_sql: string;
}

export interface DialectCompileResult {
  dialect: string;
  ok: boolean;
  sql: string | null;
  cte_count: number;
  is_recursive: boolean;
  error: ErrorDetail | null;
}

export interface FileSourceInfo {
  table_id: number | null;
  table_name: string | null;
  reader: string;
  path: string;
  credentials_redacted: boolean;
  columns_known: boolean;
  is_opaque: boolean;
  has_explicit_options: boolean;
  span: { start: number; end: number };
}

export interface ExecutionDependency {
  kind: string;
  table_id: number | null;
  owner_cid: number;
  owner_name: string | null;
  operator: string;
  dependency_cids: number[];
  sources: Record<string, unknown>[];
  params: string[];
  has_opaque_sstring: boolean;
  span: { start: number; end: number };
}

export interface QueryLineage {
  kind: "query_lineage";
  target: string | null;
  source_tables: Record<string, unknown>[];
  columns: Record<string, unknown>[];
  predicate_sources: Record<string, unknown>[];
  predicate_params: string[];
  has_opaque_predicate: boolean;
  is_incomplete: boolean;
  nodes: Record<string, unknown>[];
  edges: Record<string, unknown>[];
}

export interface DetailedLineage {
  kind: "detailed_lineage";
  lineage: QueryLineage;
  file_sources: FileSourceInfo[];
  execution_dependencies: ExecutionDependency[];
  has_opaque_execution_dependency: boolean;
}

export interface StudioMetadata {
  version: string;
  dialects: string[];
  semantic_targets: string[];
  limits_default: Record<string, unknown>;
  limits_ceiling: Record<string, number>;
  policies_default: {
    semantic: Required<SemanticPolicyInput>;
    sql: Required<SqlPolicyInput>;
  };
  presets: Record<string, unknown>[];
}

export declare function info(): StudioMetadata;
export declare function compile(source: string, options?: CompileOptions): string;
export declare function compileAllDialects(
  source: string,
  options?: CompareOptions
): {
  limits: Record<string, unknown>;
  policies: {
    semantic: Required<SemanticPolicyInput>;
    sql: Required<SqlPolicyInput>;
  };
  results: DialectCompileResult[];
};
export declare function parse(source: string, options?: ParseOptions): Record<string, unknown>;
export declare function resolve(source: string, options?: ResolveOptions): Record<string, unknown>;
export declare function format(source: string, options?: ParseOptions): string;
export declare function lineage(
  source: string,
  options: LineageOptions & (
    | { detailed: true }
    | { detailed_lineage: true }
    | { detailedLineage: true }
  )
): DetailedLineage;
export declare function lineage(
  source: string,
  options?: LineageOptions & {
    detailed?: false;
    detailed_lineage?: false;
    detailedLineage?: false;
  }
): QueryLineage;
export declare function lineage(
  source: string,
  options?: LineageOptions
): QueryLineage | DetailedLineage;
export declare function inspectPlan(source: string, options?: CompileOptions): SqlPlanSummary;
