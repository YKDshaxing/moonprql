///|
fn main {
  let prql =
    #|from e=employees
    #|filter e.active == 1
    #|join side:left d=departments (e.dept_id == d.id)
    #|derive { total_comp = e.salary + (e.bonus ?? 0) }
    #|group { d.name } (
    #|  aggregate {
    #|    headcount = count this,
    #|    avg_comp = average total_comp,
    #|  }
    #|)
    #|filter headcount >= 2
    #|sort { -avg_comp, name }
    #|take 5
    #|
  println(
    "=== MoonPRQL v\{@moonprql.version()} — Basic Multi-Dialect Compile ===",
  )
  match @moonprql.format(prql) {
    Ok(formatted) => {
      println("\n--- Canonical PRQL ---")
      println(formatted)
    }
    Err(err) => {
      println("format error: \{err.render(prql)}")
      abort("format failed")
    }
  }
  let dialects : Array[@sql.Dialect] = [
    @sql.Dialect::Sqlite,
    @sql.Dialect::Postgres,
    @sql.Dialect::Duckdb,
  ]
  for dialect in dialects {
    let opts = @sql.CompileOptions::for_dialect(dialect)
    match @moonprql.compile_with_options(prql, opts) {
      Ok(sql_text) => {
        println("--- SQL (\{dialect.as_str()}) ---")
        println(sql_text)
      }
      Err(err) => {
        println("compile error (\{dialect.as_str()}): \{err.render(prql)}")
        abort("compile failed")
      }
    }
  }
  match
    @moonprql.inspect_sql_plan(
      prql,
      options=@sql.CompileOptions::for_dialect(@sql.Dialect::Duckdb),
    ) {
    Ok(plan) => {
      println("--- Plan Summary (\{plan.dialect.as_str()}) ---")
      println("recursive=\{plan.is_recursive}, cte_count=\{plan.ctes.length()}")
    }
    Err(err) => {
      println("inspect_sql_plan error: \{err.render(prql)}")
      abort("inspect_sql_plan failed")
    }
  }
}
