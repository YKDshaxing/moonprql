///|
pub type Span = @syntax.Span

///|
pub type Position = @syntax.Position

///|
pub type ParseLimits = @syntax.ParseLimits

///|
pub type SyntaxError = @syntax.SyntaxError

///|
pub type SyntaxErrorCode = @syntax.SyntaxErrorCode

///|
pub type LexResult = @syntax.LexResult

///|
pub type Program = @syntax.Program

///|
pub type CompileLimits = @rq.CompileLimits

///|
pub type Query = @rq.Query

///|
pub type SemanticError = @semantic.SemanticError

///|
pub type SemanticErrorCode = @semantic.SemanticErrorCode

///|
pub type SemanticPolicy = @semantic.SemanticPolicy

///|
pub type ResolveOptions = @semantic.ResolveOptions

///|
/// One closed table schema entry (`path` + ordered business `columns`).
pub type TableSchema = @semantic.TableSchema

///|
/// Optional closed schema catalog supplied as compile-time input.
pub type SchemaCatalog = @semantic.SchemaCatalog

///|
/// Resource limits validating a schema catalog.
pub type SchemaLimits = @semantic.SchemaLimits

///|
/// Dedicated schema-catalog validation error (`code_str() == "invalid_schema"`).
pub type SchemaError = @semantic.SchemaError

///|
pub type Dialect = @sql.Dialect

///|
pub type CompileOptions = @sql.CompileOptions

///|
pub type SqliteProfile = @sql.SqliteProfile

///|
pub type IntersectMode = @sql.IntersectMode

///|
pub type SqlPolicy = @sql.SqlPolicy

///|
/// Opt-in safety policy for open (schema-less) relation outputs.
pub type OpenOutputPolicy = @sql.OpenOutputPolicy

///|
pub type SqlError = @sql.SqlError

///|
pub type SqlErrorCode = @sql.SqlErrorCode

///|
pub type CteStageSummary = @sql.CteStageSummary

///|
pub type SqlPlanSummary = @sql.SqlPlanSummary

///|
pub type TransformTag = @lineage.TransformTag

///|
pub type SourceKind = @lineage.SourceKind

///|
pub type DependencyRole = @lineage.DependencyRole

///|
pub type LineageNodeKind = @lineage.LineageNodeKind

///|
pub type SourceRef = @lineage.SourceRef

///|
pub type SourceTable = @lineage.SourceTable

///|
pub type LineageNode = @lineage.LineageNode

///|
pub type LineageEdge = @lineage.LineageEdge

///|
pub type OutputColumnLineage = @lineage.OutputColumnLineage

///|
pub type QueryLineage = @lineage.QueryLineage

///|
pub type FileSourceInfo = @lineage.FileSourceInfo

///|
pub type ExecutionDependency = @lineage.ExecutionDependency

///|
pub type DetailedLineage = @lineage.DetailedLineage

///|
pub type ReadFileSpec = @rq.ReadFileSpec

///|
pub type RankExecutionDep = @rq.RankExecutionDep

///|
/// Unified error type returned by end-to-end `compile` / `compile_with_options`.
#derive(Eq, Debug)
pub(all) enum CompileError {
  Semantic(SemanticError)
  Sql(SqlError)
}

///|
/// Return the machine-readable snake_case error code string.
pub fn CompileError::code_str(self : CompileError) -> String {
  match self {
    Semantic(e) => e.code.as_str()
    Sql(e) => e.code.as_str()
  }
}

///|
/// Return the human-readable diagnostic message.
pub fn CompileError::message(self : CompileError) -> String {
  match self {
    Semantic(e) => e.message
    Sql(e) => e.message
  }
}

///|
/// Return the UTF-8 byte span associated with this error.
pub fn CompileError::span(self : CompileError) -> Span {
  match self {
    Semantic(e) => e.span
    Sql(e) => e.span
  }
}

///|
/// Return the optional remediation hint associated with this error.
pub fn CompileError::hint(self : CompileError) -> String? {
  match self {
    Semantic(e) => e.hint
    Sql(e) => e.hint
  }
}

///|
/// Render a caret-annotated diagnostic against the original PRQL source text.
pub fn CompileError::render(self : CompileError, source : String) -> String {
  match self {
    Semantic(e) => e.render(source)
    Sql(e) => e.render(source)
  }
}

///|
/// Serialize this diagnostic into deterministic JSON (`{code, message, span, hint}`).
pub fn CompileError::to_json(self : CompileError) -> String {
  match self {
    Semantic(e) => e.to_json()
    Sql(e) => e.to_json()
  }
}

///|
/// Return the semantic version of the MoonPRQL package.
pub fn version() -> String {
  "0.3.1"
}

///|
/// Return the list of target names accepted by the PRQL semantic resolver (`prql target:...`).
/// Note: use `sql_targets()` to inspect the subset of dialects currently implemented
/// by the SQL codegen backend.
pub fn supported_targets() -> Array[String] {
  @semantic.supported_targets()
}

///|
/// Return the list of target names accepted by the PRQL semantic resolver (`prql target:...`).
pub fn semantic_targets() -> Array[String] {
  @semantic.supported_targets()
}

///|
/// Return the list of SQL dialects currently implemented by the SQL codegen backend.
pub fn sql_targets() -> Array[String] {
  @sql.implemented_dialects()
}

///|
/// Lex PRQL 0.13 source text into tokens and preserved comments.
pub fn lex(source : String) -> Result[LexResult, SyntaxError] {
  @syntax.lex(source)
}

///|
/// Lex PRQL 0.13 source text with explicit resource limits.
pub fn lex_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[LexResult, SyntaxError] {
  @syntax.lex_with_limits(source, limits)
}

///|
/// Parse PRQL 0.13 source text into a PL AST.
pub fn parse(source : String) -> Result[Program, SyntaxError] {
  @syntax.parse(source)
}

///|
/// Parse PRQL 0.13 source text into a PL AST with explicit resource limits.
pub fn parse_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[Program, SyntaxError] {
  @syntax.parse_with_limits(source, limits)
}

///|
/// Parse PRQL 0.13 source text and serialize its PL AST into deterministic JSON.
pub fn parse_to_json(source : String) -> Result[String, SyntaxError] {
  match @syntax.parse(source) {
    Ok(program) => Ok(program.to_json())
    Err(e) => Err(e)
  }
}

///|
/// Parse and canonically format PRQL 0.13 source text (idempotent, comment-preserving).
pub fn format(source : String) -> Result[String, SyntaxError] {
  @syntax.format(source)
}

///|
/// Parse and canonically format PRQL 0.13 source text with explicit resource limits.
pub fn format_with_limits(
  source : String,
  limits : ParseLimits,
) -> Result[String, SyntaxError] {
  @syntax.format_with_limits(source, limits)
}

///|
/// Parse and semantically resolve PRQL 0.13 source text into database-independent RQ IR.
pub fn resolve(source : String) -> Result[Query, SemanticError] {
  @semantic.resolve(source)
}

///|
/// Parse and semantically resolve PRQL 0.13 source text with explicit resource limits.
pub fn resolve_with_limits(
  source : String,
  limits : CompileLimits,
) -> Result[Query, SemanticError] {
  @semantic.resolve_with_limits(source, limits)
}

///|
/// Semantically resolve a pre-parsed PL AST into database-independent RQ IR.
pub fn resolve_program(
  program : Program,
  limits~ : CompileLimits = @rq.CompileLimits::default(),
) -> Result[Query, SemanticError] {
  @semantic.resolve_program(program, limits~)
}

///|
/// Parse and semantically resolve PRQL 0.13 source text with explicit limits and `SemanticPolicy`.
pub fn resolve_with_options(
  source : String,
  options : ResolveOptions,
) -> Result[Query, SemanticError] {
  @semantic.resolve_with_options(source, options)
}

///|
/// Semantically resolve a pre-parsed PL AST with explicit limits and `SemanticPolicy`.
pub fn resolve_program_with_options(
  program : Program,
  options : ResolveOptions,
) -> Result[Query, SemanticError] {
  @semantic.resolve_program_with_options(program, options)
}

///|
/// Parse and semantically resolve PRQL source text with an optional closed schema catalog.
pub fn resolve_with_schema(
  source : String,
  schema : SchemaCatalog,
) -> Result[Query, SemanticError] {
  @semantic.resolve_with_schema(source, schema)
}

///|
/// Parse and semantically resolve PRQL source text with explicit options and an
/// optional closed schema catalog. An empty catalog is equivalent to no schema.
pub fn resolve_with_schema_and_options(
  source : String,
  options : ResolveOptions,
  schema : SchemaCatalog,
) -> Result[Query, SemanticError] {
  @semantic.resolve_with_schema_and_options(source, options, schema)
}

///|
/// Semantically resolve a pre-parsed PL AST with an optional closed schema catalog.
pub fn resolve_program_with_schema(
  program : Program,
  schema : SchemaCatalog,
) -> Result[Query, SemanticError] {
  @semantic.resolve_program_with_schema(program, schema)
}

///|
/// Semantically resolve a pre-parsed PL AST with explicit options and schema catalog.
pub fn resolve_program_with_schema_and_options(
  program : Program,
  options : ResolveOptions,
  schema : SchemaCatalog,
) -> Result[Query, SemanticError] {
  @semantic.resolve_program_with_schema_and_options(program, options, schema)
}

///|
/// Parse a `--schema-json` document into a validated schema catalog.
pub fn schema_catalog_from_json(
  raw : String,
) -> Result[SchemaCatalog, SchemaError] {
  @semantic.SchemaCatalog::from_json(raw)
}

///|
/// Parse and resolve PRQL 0.13 source text, serializing the RQ IR into deterministic JSON.
pub fn resolve_to_json(source : String) -> Result[String, SemanticError] {
  match @semantic.resolve(source) {
    Ok(query) => Ok(query.to_json())
    Err(e) => Err(e)
  }
}

///|
/// Compile a pre-resolved RQ IR `Query` into SQL text using the specified `CompileOptions`.
pub fn compile_query(
  query : Query,
  options~ : CompileOptions = @sql.CompileOptions::default(),
) -> Result[String, SqlError] {
  @sql.compile_query(query, options~)
}

///|
/// Compile a pre-resolved RQ IR `Query` into SQL text with explicit `CompileOptions` and `SqlPolicy`.
pub fn compile_query_with_policy(
  query : Query,
  options : CompileOptions,
  policy : SqlPolicy,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[String, SqlError] {
  @sql.compile_query_with_policy(query, options, policy, open_output_policy~)
}

///|
/// Compile a pre-resolved RQ IR `Query` and inspect its Anchor-split CTE plan summary.
pub fn inspect_query_plan(
  query : Query,
  options~ : CompileOptions = @sql.CompileOptions::default(),
) -> Result[SqlPlanSummary, SqlError] {
  @sql.inspect_query_plan(query, options~)
}

///|
/// Compile a pre-resolved RQ IR `Query` with explicit `CompileOptions` and `SqlPolicy`
/// and inspect its Anchor-split CTE plan summary.
pub fn inspect_query_plan_with_policy(
  query : Query,
  options : CompileOptions,
  policy : SqlPolicy,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[SqlPlanSummary, SqlError] {
  @sql.inspect_query_plan_with_policy(
    query,
    options,
    policy,
    open_output_policy~,
  )
}

///|
/// Compile PRQL 0.13 source text end-to-end and inspect its Anchor-split CTE plan summary.
pub fn inspect_sql_plan(
  source : String,
  options~ : CompileOptions = @sql.CompileOptions::default(),
) -> Result[SqlPlanSummary, CompileError] {
  inspect_sql_plan_with_policy(
    source,
    options,
    @semantic.SemanticPolicy::default(),
    @sql.SqlPolicy::default(),
  )
}

///|
/// Compile PRQL 0.13 source text end-to-end with explicit `CompileOptions`, `SemanticPolicy`,
/// and `SqlPolicy` (using `options.limits` consistently across both phases) and inspect its plan.
pub fn inspect_sql_plan_with_policy(
  source : String,
  options : CompileOptions,
  semantic_policy : SemanticPolicy,
  sql_policy : SqlPolicy,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[SqlPlanSummary, CompileError] {
  let query = match
    @semantic.resolve_with_options(source, {
      limits: options.limits,
      policy: semantic_policy,
    }) {
    Ok(q) => q
    Err(e) => return Err(Semantic(e))
  }
  match
    @sql.inspect_query_plan_with_policy(
      query,
      options,
      sql_policy,
      open_output_policy~,
    ) {
    Ok(summary) => Ok(summary)
    Err(e) => Err(Sql(e))
  }
}

///|
/// Compile PRQL 0.13 source text end-to-end (`PRQL -> PL -> RQ -> SQL`) with default options.
pub fn compile(source : String) -> Result[String, CompileError] {
  compile_with_options(source, @sql.CompileOptions::default())
}

///|
/// Compile PRQL 0.13 source text end-to-end (`PRQL -> PL -> RQ -> SQL`) with explicit `CompileOptions`.
/// Passes `options.limits` through both semantic resolution and SQL codegen.
pub fn compile_with_options(
  source : String,
  options : CompileOptions,
) -> Result[String, CompileError] {
  compile_with_policy(
    source,
    options,
    @semantic.SemanticPolicy::default(),
    @sql.SqlPolicy::default(),
  )
}

///|
/// Compile PRQL 0.13 source text end-to-end (`PRQL -> PL -> RQ -> SQL`) with explicit
/// `CompileOptions`, `SemanticPolicy`, and `SqlPolicy` (passing `options.limits` uniformly to both phases).
pub fn compile_with_policy(
  source : String,
  options : CompileOptions,
  semantic_policy : SemanticPolicy,
  sql_policy : SqlPolicy,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[String, CompileError] {
  let query = match
    @semantic.resolve_with_options(source, {
      limits: options.limits,
      policy: semantic_policy,
    }) {
    Ok(q) => q
    Err(e) => return Err(Semantic(e))
  }
  match
    @sql.compile_query_with_policy(
      query,
      options,
      sql_policy,
      open_output_policy~,
    ) {
    Ok(sql) => Ok(sql)
    Err(e) => Err(Sql(e))
  }
}

///|
/// Compile PRQL source text end-to-end with an optional closed schema catalog.
pub fn compile_with_schema(
  source : String,
  schema : SchemaCatalog,
) -> Result[String, CompileError] {
  compile_with_schema_and_policy(
    source,
    @sql.CompileOptions::default(),
    @semantic.SemanticPolicy::default(),
    @sql.SqlPolicy::default(),
    schema,
  )
}

///|
/// Compile PRQL source text end-to-end with explicit options and schema catalog.
pub fn compile_with_schema_and_options(
  source : String,
  options : CompileOptions,
  schema : SchemaCatalog,
) -> Result[String, CompileError] {
  compile_with_schema_and_policy(
    source,
    options,
    @semantic.SemanticPolicy::default(),
    @sql.SqlPolicy::default(),
    schema,
  )
}

///|
/// Compile PRQL source text end-to-end with explicit options, policies, and
/// schema catalog. Schema is only a compile-time input and is never concatenated
/// into SQL text.
pub fn compile_with_schema_and_policy(
  source : String,
  options : CompileOptions,
  semantic_policy : SemanticPolicy,
  sql_policy : SqlPolicy,
  schema : SchemaCatalog,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[String, CompileError] {
  let query = match
    @semantic.resolve_with_schema_and_options(
      source,
      { limits: options.limits, policy: semantic_policy, },
      schema,
    ) {
    Ok(q) => q
    Err(e) => return Err(Semantic(e))
  }
  match
    @sql.compile_query_with_policy(
      query,
      options,
      sql_policy,
      open_output_policy~,
    ) {
    Ok(sql) => Ok(sql)
    Err(e) => Err(Sql(e))
  }
}

///|
/// Parse, resolve with an optional closed schema catalog, and analyze output
/// column lineage.
pub fn lineage_with_schema(
  source : String,
  schema : SchemaCatalog,
) -> Result[QueryLineage, SemanticError] {
  lineage_with_schema_and_options(
    source,
    @semantic.ResolveOptions::default(),
    schema,
  )
}

///|
/// Parse, resolve with explicit options and schema catalog, and analyze output
/// column lineage.
pub fn lineage_with_schema_and_options(
  source : String,
  options : ResolveOptions,
  schema : SchemaCatalog,
) -> Result[QueryLineage, SemanticError] {
  match @semantic.resolve_with_schema_and_options(source, options, schema) {
    Ok(query) => Ok(@lineage.analyze(query))
    Err(e) => Err(e)
  }
}

///|
/// Compile PRQL source text end-to-end with a schema catalog and inspect its
/// Anchor-split CTE plan summary.
pub fn inspect_sql_plan_with_schema(
  source : String,
  schema : SchemaCatalog,
  options~ : CompileOptions = @sql.CompileOptions::default(),
) -> Result[SqlPlanSummary, CompileError] {
  let query = match
    @semantic.resolve_with_schema_and_options(
      source,
      { limits: options.limits, policy: @semantic.SemanticPolicy::default(), },
      schema,
    ) {
    Ok(q) => q
    Err(e) => return Err(Semantic(e))
  }
  match
    @sql.inspect_query_plan_with_policy(
      query,
      options,
      @sql.SqlPolicy::default(),
    ) {
    Ok(summary) => Ok(summary)
    Err(e) => Err(Sql(e))
  }
}

///|
/// Compile PRQL source text end-to-end with explicit options and policies plus
/// a schema catalog, and inspect its Anchor-split CTE plan summary.
pub fn inspect_sql_plan_with_schema_and_policy(
  source : String,
  options : CompileOptions,
  semantic_policy : SemanticPolicy,
  sql_policy : SqlPolicy,
  schema : SchemaCatalog,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[SqlPlanSummary, CompileError] {
  let query = match
    @semantic.resolve_with_schema_and_options(
      source,
      { limits: options.limits, policy: semantic_policy, },
      schema,
    ) {
    Ok(q) => q
    Err(e) => return Err(Semantic(e))
  }
  match
    @sql.inspect_query_plan_with_policy(
      query,
      options,
      sql_policy,
      open_output_policy~,
    ) {
    Ok(summary) => Ok(summary)
    Err(e) => Err(Sql(e))
  }
}

///|
/// Parse, resolve with explicit options and schema catalog, and analyze detailed
/// lineage, optionally redacting URI credentials (enabled by default).
pub fn lineage_detailed_with_schema_and_options(
  source : String,
  options : ResolveOptions,
  schema : SchemaCatalog,
  redact_credentials~ : Bool = true,
) -> Result[DetailedLineage, SemanticError] {
  match @semantic.resolve_with_schema_and_options(source, options, schema) {
    Ok(query) =>
      Ok(@lineage.analyze_detailed_with_options(query, redact_credentials~))
    Err(e) => Err(e)
  }
}

///|
/// Analyze output column lineage for a pre-resolved RQ IR `Query`.
pub fn lineage_query(query : Query) -> QueryLineage {
  @lineage.analyze(query)
}

///|
/// Parse, resolve, and analyze output column lineage for PRQL 0.13 source text
/// using default `CompileLimits`.
pub fn lineage(source : String) -> Result[QueryLineage, SemanticError] {
  lineage_with_limits(source, @rq.CompileLimits::default())
}

///|
/// Parse, resolve, and analyze output column lineage for PRQL 0.13 source text
/// with explicit `CompileLimits`.
pub fn lineage_with_limits(
  source : String,
  limits : CompileLimits,
) -> Result[QueryLineage, SemanticError] {
  match @semantic.resolve_with_limits(source, limits) {
    Ok(query) => Ok(@lineage.analyze(query))
    Err(e) => Err(e)
  }
}

///|
/// Parse, resolve, and serialize output column lineage into deterministic JSON.
pub fn lineage_to_json(source : String) -> Result[String, SemanticError] {
  match lineage(source) {
    Ok(lin) => Ok(lin.to_json())
    Err(e) => Err(e)
  }
}

///|
/// Parse, resolve, and analyze output column lineage with explicit `ResolveOptions`
/// (`CompileLimits` + `SemanticPolicy`).
pub fn lineage_with_options(
  source : String,
  options : ResolveOptions,
) -> Result[QueryLineage, SemanticError] {
  match @semantic.resolve_with_options(source, options) {
    Ok(query) => Ok(@lineage.analyze(query))
    Err(e) => Err(e)
  }
}

///|
/// Analyze detailed lineage (base `QueryLineage` + validated file sources + live
/// execution dependencies) for a pre-resolved RQ IR `Query`.
pub fn lineage_detailed_query(
  query : Query,
  redact_credentials~ : Bool = true,
) -> DetailedLineage {
  @lineage.analyze_detailed_with_options(query, redact_credentials~)
}

///|
/// Parse, resolve, and analyze detailed lineage using default `ResolveOptions`.
pub fn lineage_detailed(
  source : String,
) -> Result[DetailedLineage, SemanticError] {
  lineage_detailed_with_options(source, @semantic.ResolveOptions::default())
}

///|
/// Parse, resolve, and analyze detailed lineage with explicit `ResolveOptions`
/// and optional URI credential redaction (enabled by default).
pub fn lineage_detailed_with_options(
  source : String,
  options : ResolveOptions,
  redact_credentials~ : Bool = true,
) -> Result[DetailedLineage, SemanticError] {
  match @semantic.resolve_with_options(source, options) {
    Ok(query) =>
      Ok(@lineage.analyze_detailed_with_options(query, redact_credentials~))
    Err(e) => Err(e)
  }
}

///|
/// Parse, resolve, and serialize `DetailedLineage` into deterministic JSON.
pub fn lineage_detailed_to_json(
  source : String,
) -> Result[String, SemanticError] {
  match lineage_detailed(source) {
    Ok(det) => Ok(det.to_json())
    Err(e) => Err(e)
  }
}

///|
/// Inspect live SQL execution dependencies (e.g., `std.rank` / `std.rank_dense`
/// nested window computes) for a pre-resolved RQ IR `Query`.
pub fn inspect_query_dependencies(query : Query) -> Array[ExecutionDependency] {
  @lineage.inspect_execution_dependencies(query)
}
