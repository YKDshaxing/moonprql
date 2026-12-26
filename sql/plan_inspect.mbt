///|
/// Display summary of a single planned CTE stage in topological order.
/// `sql` is the rendered body fragment of this CTE (not standalone when it references earlier CTEs).
#derive(Eq, Debug)
pub(all) struct CteStageSummary {
  name : String
  materialized : Bool
  sql : String
}

///|
/// Read-only inspection summary of an Anchor-split SQL compilation plan.
///
/// - `full_sql` is the complete executable SQL statement, byte-for-byte identical to
///   `compile_query(query, options~)` (including `WITH [RECURSIVE]`, statement-level
///   clauses such as ClickHouse `SETTINGS join_use_nulls = 1`, and any signature comment).
/// - `ctes[i].sql` and `main_sql` are display fragments of individual CTE bodies and the
///   final query body for inspection/X-Ray views; use `full_sql` for execution or copying.
#derive(Eq, Debug)
pub(all) struct SqlPlanSummary {
  dialect : Dialect
  is_recursive : Bool
  ctes : Array[CteStageSummary]
  main_sql : String
  full_sql : String
}

///|
/// Serialize a `CteStageSummary` into deterministic JSON.
pub fn CteStageSummary::to_json(self : CteStageSummary) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"name\":")
  write_json_string(sb, self.name)
  sb.write_string(",\"materialized\":")
  sb.write_string(if self.materialized { "true" } else { "false" })
  sb.write_string(",\"sql\":")
  write_json_string(sb, self.sql)
  sb.write_char('}')
  sb.to_string()
}

///|
/// Serialize a `SqlPlanSummary` into deterministic JSON.
pub fn SqlPlanSummary::to_json(self : SqlPlanSummary) -> String {
  let sb = StringBuilder()
  sb.write_string("{\"dialect\":")
  write_json_string(sb, self.dialect.as_str())
  sb.write_string(",\"is_recursive\":")
  sb.write_string(if self.is_recursive { "true" } else { "false" })
  sb.write_string(",\"ctes\":[")
  for i in 0..<self.ctes.length() {
    if i > 0 {
      sb.write_char(',')
    }
    sb.write_string(self.ctes[i].to_json())
  }
  sb.write_string("],\"main_sql\":")
  write_json_string(sb, self.main_sql)
  sb.write_string(",\"full_sql\":")
  write_json_string(sb, self.full_sql)
  sb.write_char('}')
  sb.to_string()
}

///|
/// Compile a pre-resolved `@rq.Query` and return both the final SQL (`full_sql`) and
/// its Anchor-split CTE stage display fragments in topological order.
pub fn inspect_query_plan(
  query : @rq.Query,
  options~ : CompileOptions = CompileOptions::default(),
) -> Result[SqlPlanSummary, SqlError] {
  inspect_query_plan_with_policy(query, options, SqlPolicy::default())
}

///|
/// Compile a pre-resolved `@rq.Query` with explicit `CompileOptions` and `SqlPolicy`
/// and return both `full_sql` and its Anchor-split CTE stage display fragments.
pub fn inspect_query_plan_with_policy(
  query : @rq.Query,
  options : CompileOptions,
  policy : SqlPolicy,
  open_output_policy~ : OpenOutputPolicy = OpenOutputPolicy::default(),
) -> Result[SqlPlanSummary, SqlError] {
  let (dialect, plan, full_sql) = match
    compile_query_internal(query, options, policy, open_output_policy) {
    Ok(v) => v
    Err(e) => return Err(e)
  }
  let ctes : Array[CteStageSummary] = []
  for cte in plan.ctes {
    let body_sql = format_sql_body(cte.body, options.format, "", dialect)
    ctes.push({ name: cte.name, materialized: cte.materialized, sql: body_sql, })
  }
  let main_sql = format_sql_body(plan.main, options.format, "", dialect)
  Ok({ dialect, is_recursive: plan.is_recursive, ctes, main_sql, full_sql, })
}
