///|
fn compile_prql_ok(
  src : String,
  options~ : @sql.CompileOptions = @sql.CompileOptions::default(),
) -> String raise {
  let query = match @semantic.resolve(src) {
    Ok(q) => q
    Err(e) => fail("semantic.resolve failed: \{e.render(src)}")
  }
  match @sql.compile_query(query, options~) {
    Ok(sql_out) => sql_out
    Err(e) => fail("sql.compile_query failed: \{e.render(src)}")
  }
}

///|
fn compile_prql_err(
  src : String,
  expected : @sql.SqlErrorCode,
  options~ : @sql.CompileOptions = @sql.CompileOptions::default(),
) -> @sql.SqlError raise {
  let query = match @semantic.resolve(src) {
    Ok(q) => q
    Err(e) => fail("semantic.resolve unexpectedly failed: \{e.render(src)}")
  }
  match @sql.compile_query(query, options~) {
    Ok(sql_out) =>
      fail(
        "expected SqlErrorCode \{expected.as_str()}, but compiled successfully:\n\{sql_out}",
      )
    Err(e) => {
      assert_eq(e.code, expected)
      e
    }
  }
}

///|
test "anonymous projections get a name when the ordered take needs a CTE" {
  let options = @sql.CompileOptions::for_dialect(Sqlite)
  let merged = compile_prql_ok(
    "from t | sort id | take 3 | select {x+1,id} | take 2",
    options~,
  )
  assert_eq(
    merged, "SELECT\n  x + 1,\n  id\nFROM\n  t\nORDER BY\n  id\nLIMIT 2",
  )
  let ranged = compile_prql_ok(
    "from t | sort id | take 3 | select {x+1,id} | take 2..4",
    options~,
  )
  assert_eq(ranged, merged + " OFFSET 1")
  let literal = "from [{v=1},{v=3}] | sort v | take 1 | select {v+1,v*2}"
  let materialized = compile_prql_ok(literal, options~)
  assert_eq(compile_prql_ok(literal + " | take 1", options~), materialized)
  assert_true(materialized.contains("v + 1 AS _expr_0"))
  assert_true(materialized.contains("v * 2 AS _expr_1"))
  assert_true(
    materialized.has_suffix(
      "SELECT\n  _expr_0,\n  _expr_1\nFROM\n  table_1\nORDER BY\n  v",
    ),
  )
}

///|
test "a take over inherited ordering leaves a new anonymous projection inline" {
  let options = @sql.CompileOptions::for_dialect(Sqlite)
  let prefix = "from t | sort id | take 3 | filter id > 1"
  let projection = " | select {x+1} | take 2"
  let inherited = compile_prql_ok(prefix + projection, options~)
  assert_true(!inherited.contains("table_1 AS"))
  assert_true(
    inherited.has_suffix(
      "SELECT\n  x + 1\nFROM\n  table_0\nWHERE\n  id > 1\nORDER BY\n  id\nLIMIT 2",
    ),
  )
  let resorted = compile_prql_ok(prefix + " | sort {id}" + projection, options~)
  assert_true(resorted.contains("table_1 AS"))
  assert_true(resorted.contains("x + 1 AS _expr_0"))
}

///|
test "Dialect API, implemented_dialects, target resolution priority, and unsupported dialects" {
  assert_eq(@sql.implemented_dialects(), [
    "sql.generic", "sql.sqlite", "sql.postgres", "sql.mysql", "sql.duckdb", "sql.clickhouse",
    "sql.bigquery", "sql.ansi", "sql.mssql", "sql.snowflake", "sql.redshift", "sql.glaredb",
    "sql.oracle",
  ])
  assert_eq(@sql.Dialect::Generic.as_str(), "sql.generic")
  assert_eq(@sql.Dialect::Sqlite.as_str(), "sql.sqlite")
  assert_eq(@sql.Dialect::Postgres.as_str(), "sql.postgres")
  assert_eq(@sql.Dialect::Mysql.as_str(), "sql.mysql")
  assert_eq(@sql.Dialect::Duckdb.as_str(), "sql.duckdb")
  assert_eq(@sql.Dialect::Clickhouse.as_str(), "sql.clickhouse")
  assert_eq(@sql.Dialect::Bigquery.as_str(), "sql.bigquery")
  assert_eq(@sql.Dialect::Ansi.as_str(), "sql.ansi")
  assert_eq(@sql.Dialect::Mssql.as_str(), "sql.mssql")
  assert_eq(@sql.Dialect::Snowflake.as_str(), "sql.snowflake")
  assert_eq(@sql.Dialect::Redshift.as_str(), "sql.redshift")
  assert_eq(@sql.Dialect::Glaredb.as_str(), "sql.glaredb")
  assert_eq(@sql.Dialect::Oracle.as_str(), "sql.oracle")
  assert_eq(@sql.Dialect::from_target("sql.generic"), Ok(@sql.Dialect::Generic))
  assert_eq(@sql.Dialect::from_target("generic"), Ok(@sql.Dialect::Generic))
  assert_eq(@sql.Dialect::from_target("sql.sqlite"), Ok(@sql.Dialect::Sqlite))
  assert_eq(@sql.Dialect::from_target("sqlite"), Ok(@sql.Dialect::Sqlite))
  assert_eq(
    @sql.Dialect::from_target("sql.postgres"),
    Ok(@sql.Dialect::Postgres),
  )
  assert_eq(@sql.Dialect::from_target("postgres"), Ok(@sql.Dialect::Postgres))
  assert_eq(@sql.Dialect::from_target("sql.mysql"), Ok(@sql.Dialect::Mysql))
  assert_eq(@sql.Dialect::from_target("mysql"), Ok(@sql.Dialect::Mysql))
  assert_eq(@sql.Dialect::from_target("sql.duckdb"), Ok(@sql.Dialect::Duckdb))
  assert_eq(@sql.Dialect::from_target("duckdb"), Ok(@sql.Dialect::Duckdb))
  assert_eq(
    @sql.Dialect::from_target("sql.clickhouse"),
    Ok(@sql.Dialect::Clickhouse),
  )
  assert_eq(
    @sql.Dialect::from_target("clickhouse"),
    Ok(@sql.Dialect::Clickhouse),
  )
  assert_eq(
    @sql.Dialect::from_target("sql.bigquery"),
    Ok(@sql.Dialect::Bigquery),
  )
  assert_eq(@sql.Dialect::from_target("bigquery"), Ok(@sql.Dialect::Bigquery))
  assert_eq(@sql.Dialect::from_target("sql.ansi"), Ok(@sql.Dialect::Ansi))
  assert_eq(@sql.Dialect::from_target("ansi"), Ok(@sql.Dialect::Ansi))
  assert_eq(@sql.Dialect::from_target("sql.mssql"), Ok(@sql.Dialect::Mssql))
  assert_eq(@sql.Dialect::from_target("mssql"), Ok(@sql.Dialect::Mssql))
  assert_eq(
    @sql.Dialect::from_target("sql.snowflake"),
    Ok(@sql.Dialect::Snowflake),
  )
  assert_eq(@sql.Dialect::from_target("snowflake"), Ok(@sql.Dialect::Snowflake))
  assert_eq(
    @sql.Dialect::from_target("sql.redshift"),
    Ok(@sql.Dialect::Redshift),
  )
  assert_eq(@sql.Dialect::from_target("redshift"), Ok(@sql.Dialect::Redshift))
  assert_eq(@sql.Dialect::from_target("sql.glaredb"), Ok(@sql.Dialect::Glaredb))
  assert_eq(@sql.Dialect::from_target("glaredb"), Ok(@sql.Dialect::Glaredb))
  assert_eq(@sql.Dialect::from_target("sql.oracle"), Ok(@sql.Dialect::Oracle))
  assert_eq(@sql.Dialect::from_target("oracle"), Ok(@sql.Dialect::Oracle))

  assert_eq(@sql.parse_target_option("sql.any"), Ok(None))
  assert_eq(@sql.parse_target_option("any"), Ok(None))
  assert_eq(
    @sql.parse_target_option("sql.oracle"),
    Ok(Some(@sql.Dialect::Oracle)),
  )

  let unsupported = ["sql.unknown", "sql.any", "any", "sql.trino", ""]
  for t in unsupported {
    guard @sql.Dialect::from_target(t) is Err(err) else {
      fail("expected UnsupportedDialect for `\{t}`")
    }
    assert_eq(err.code, @sql.SqlErrorCode::UnsupportedDialect)
    assert_true(err.message.contains("sql.generic"))
    assert_true(err.message.contains("sql.oracle"))
  }

  // `prql target:sql.postgres` works directly when options.target is None
  let pg_from_header = compile_prql_ok(
    "prql target:sql.postgres\nfrom employees | select { name }",
  )
  assert_eq(pg_from_header, "SELECT\n  name\nFROM\n  employees")
  // `options.target` explicitly overrides `query.def.target`
  let overridden = compile_prql_ok(
    "prql target:sql.postgres\nfrom employees | take 5.. | select { name }",
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  assert_true(overridden.contains("LIMIT -1 OFFSET 4"))
  // `prql target:sql.sqlite` respected when options.target is None
  let from_header = compile_prql_ok(
    "prql target:sql.sqlite\nfrom employees | take 5.. | select { name }",
  )
  assert_true(from_header.contains("LIMIT -1 OFFSET 4"))
  // Both None defaults to Generic
  let default_generic = compile_prql_ok(
    "from employees | take 5.. | select { name }",
  )
  assert_true(default_generic.contains("OFFSET 4"))
  assert_true(!default_generic.contains("LIMIT -1"))
}

///|
test "basic pipeline: from, filter (multi-WHERE + OR parens), derive, select, sort, take" {
  let src =
    #|from employees
    #|filter (dept_id == 10 || dept_id == 20)
    #|filter salary >= 50_000
    #|derive { total = salary + bonus }
    #|select { name, total }
    #|sort { -total, name }
    #|take 10
  let expected =
    #|SELECT
    #|  name,
    #|  salary + bonus AS total
    #|FROM
    #|  employees
    #|WHERE
    #|  (dept_id = 10 OR dept_id = 20)
    #|  AND salary >= 50000
    #|ORDER BY
    #|  total DESC,
    #|  name
    #|LIMIT 10
  let sql_out = compile_prql_ok(src)
  assert_eq(sql_out, expected)

  // Compact mode (`format: false`) + `signature_comment: true`
  let compact_opts : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    format: false,
    signature_comment: true,
  }
  let compact = compile_prql_ok(src, options=compact_opts)
  assert_eq(
    compact, "SELECT name, salary + bonus AS total FROM employees WHERE (dept_id = 10 OR dept_id = 20) AND salary >= 50000 ORDER BY total DESC, name LIMIT 10\n-- Generated by MoonPRQL 0.4.0",
  )

  // Pretty mode + `signature_comment: true`
  let pretty_sig : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    signature_comment: true,
  }
  let with_sig = compile_prql_ok(
    "from employees | select { name }",
    options=pretty_sig,
  )
  assert_true(with_sig.has_suffix("\n\n-- Generated by MoonPRQL 0.4.0"))
}

///|
test "Anchor CTE (B1): closed derive+filter drops wildcard and avoids shadowing; open wildcard inlines cleanly" {
  // Closed schema: splits CTE projecting only live cids (no `*`, no duplicate `salary`)
  let closed_src =
    #|from employees
    #|derive { salary = salary * 1.1 }
    #|filter salary > 100000
    #|select { name, salary }
  let closed_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary * 1.1 AS salary
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|WHERE
    #|  salary > 100000
  assert_eq(compile_prql_ok(closed_src), closed_expected)

  // Open `*` with a known overwritten field cannot safely keep `*` without
  // schema: Batch 1D reports a schema-required target diagnostic instead of
  // emitting `SELECT *, salary * 1.1 AS salary`.
  let open_src =
    #|from employees
    #|derive { salary = salary * 1.1 }
    #|filter salary > 100000
  let open_err = compile_prql_err(open_src, SchemaRequiredForOverwrite)
  assert_true(open_err.message.contains("salary"))
  assert_true(open_err.hint is Some(_))

  // Open `*` crossing `take`: inner CTE selects `*` only, scalar derive deferred to outer stage
  let open_take_src =
    #|from employees
    #|derive { s = salary * 1.1 }
    #|sort -s
    #|take 5
    #|filter s > 100000
  let open_take_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *
    #|  FROM
    #|    employees
    #|  ORDER BY
    #|    salary * 1.1 DESC
    #|  LIMIT 5
    #|)
    #|SELECT
    #|  *,
    #|  salary * 1.1 AS s
    #|FROM
    #|  table_0
    #|WHERE
    #|  salary * 1.1 > 100000
    #|ORDER BY
    #|  salary * 1.1 DESC
  let open_take = compile_prql_ok(open_take_src)
  assert_eq(open_take, open_take_expected)
  assert_true(!open_take.contains("_expr_"))

  // Closed chained derive splits CTE; open chained derive inlines with precedence parens
  let closed_chain_src =
    #|from employees
    #|derive { a = salary + 100, b = a * 2 }
    #|select { name, b }
  let closed_chain_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary + 100 AS a
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  a * 2 AS b
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(closed_chain_src), closed_chain_expected)

  let open_chain_src =
    #|from employees
    #|derive { a = salary + 100, b = a * 2 }
  let open_chain_expected =
    #|SELECT
    #|  *,
    #|  salary + 100 AS a,
    #|  (salary + 100) * 2 AS b
    #|FROM
    #|  employees
  assert_eq(compile_prql_ok(open_chain_src), open_chain_expected)
}

///|
test "Anchor CTE (B1): TableDecl let/into dedup, shadowing, and anonymous columns" {
  // 1. Open `let` with non-shadowing derived column -> outer `from t` skips duplicate `bonus`
  let dedup_src =
    #|let t = (from employees | derive { bonus = salary * 0.1 })
    #|from t
  let dedup_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *,
    #|    salary * 0.1 AS bonus
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  *
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(dedup_src), dedup_expected)

  // 2. Shadowing `let` with CLOSED outer consumer -> safely inlines `t` into a closed CTE
  //    (ZERO `*`, ZERO `_expr_0` collision with any unreferenced base `_expr_0` column)
  let shadowed_closed_src =
    #|let t = (from employees | derive { salary = salary * 1.1 })
    #|from t
    #|filter salary > 105000
    #|select { name, salary }
  let shadowed_closed_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary * 1.1 AS salary
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|WHERE
    #|  salary > 105000
  assert_eq(compile_prql_ok(shadowed_closed_src), shadowed_closed_expected)

  // 3. Shadowing `let` with OPEN `*` outer consumer reports the Batch 1D
  //    schema-required overwrite diagnostic instead of leaking a duplicate column
  let shadowed_open_src =
    #|let t = (from employees | derive { salary = salary * 1.1 })
    #|from t
    #|filter salary > 105000
  let _ = compile_prql_err(shadowed_open_src, SchemaRequiredForOverwrite)

  // 4. Anonymous column in `let` (`TableColumn(..., "")`) gets `_expr_0` instead of InvalidIdentifier
  let anon_let_src =
    #|let t = (from employees | select { name, salary * 2 })
    #|from t
  let anon_let_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary * 2 AS _expr_0
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  _expr_0
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(anon_let_src), anon_let_expected)

  // 5. Chained `into` topological CTE materialization
  let chained_into_src =
    #|from employees | filter active | into active_emps
    #|from active_emps | select { id, name } | into projected
    #|from projected | take 3
  let chained_into_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *
    #|  FROM
    #|    employees
    #|  WHERE
    #|    active
    #|),
    #|table_1 AS (
    #|  SELECT
    #|    id,
    #|    name
    #|  FROM
    #|    table_0
    #|)
    #|SELECT
    #|  id,
    #|  name
    #|FROM
    #|  table_1
    #|LIMIT 3
  assert_eq(compile_prql_ok(chained_into_src), chained_into_expected)
}

///|
test "Anchor CTE (B2): ORDER BY across CTEs, consecutive takes, Alias Capture, and Take.sort" {
  // 1. Non-Take CTE omits inner ORDER BY and carries sort + liveness to outer query
  let non_take_sort_src =
    #|from employees
    #|sort -salary
    #|derive { x = salary * 2 }
    #|filter x > 100
    #|select { name, x }
  let non_take_sort_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary * 2 AS x,
    #|    salary
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  x
    #|FROM
    #|  table_0
    #|WHERE
    #|  x > 100
    #|ORDER BY
    #|  salary DESC
  assert_eq(compile_prql_ok(non_take_sort_src), non_take_sort_expected)

  // 2. Non-Take CTE with colliding old vs new `salary` preserves old sort via `_expr_0`
  let colliding_sort_src =
    #|from employees
    #|sort -salary
    #|derive { salary = salary * 1.1 }
    #|filter salary > 100000
    #|select { name, salary }
  let colliding_sort_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary * 1.1 AS salary,
    #|    salary AS _expr_0
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|WHERE
    #|  salary > 100000
    #|ORDER BY
    #|  _expr_0 DESC
  assert_eq(compile_prql_ok(colliding_sort_src), colliding_sort_expected)

  // 3. Take CTE emits inner ORDER BY ... LIMIT AND outer preserves ORDER BY
  let take_then_filter_src =
    #|from employees
    #|sort -salary
    #|take 5
    #|filter dept_id == 10
    #|select { name }
  let take_then_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    dept_id,
    #|    salary
    #|  FROM
    #|    employees
    #|  ORDER BY
    #|    salary DESC
    #|  LIMIT 5
    #|)
    #|SELECT
    #|  name
    #|FROM
    #|  table_0
    #|WHERE
    #|  dept_id = 10
    #|ORDER BY
    #|  salary DESC
  assert_eq(compile_prql_ok(take_then_filter_src), take_then_filter_expected)

  // 4. Consecutive takes and sort after take
  let double_take_src =
    #|from employees
    #|sort -salary
    #|take 10
    #|take 3..5
    #|sort name
    #|select { name, salary }
  let double_take_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    salary
    #|  FROM
    #|    employees
    #|  ORDER BY
    #|    salary DESC
    #|  LIMIT 3 OFFSET 2
    #|)
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|ORDER BY
    #|  name
  assert_eq(compile_prql_ok(double_take_src), double_take_expected)

  // 5. Same-stage later sort overrides earlier sort
  let override_sort_src =
    #|from employees
    #|sort name
    #|sort -salary
    #|select { name, salary }
  let override_sort = compile_prql_ok(override_sort_src)
  assert_true(!override_sort.contains("ORDER BY\n  name"))
  assert_true(override_sort.contains("ORDER BY\n  salary DESC"))

  // 6. Alias Capture protection (direct column, inlined expr, open wildcard, and across CTE)
  let ac1_src =
    #|from employees
    #|sort -salary
    #|select { salary = name }
  let ac1_expected =
    #|SELECT
    #|  name AS salary
    #|FROM
    #|  employees
    #|ORDER BY
    #|  employees.salary DESC
  assert_eq(compile_prql_ok(ac1_src), ac1_expected)

  let ac2_src =
    #|from employees
    #|sort -(salary * 2)
    #|select { salary = name }
  let ac2_expected =
    #|SELECT
    #|  name AS salary
    #|FROM
    #|  employees
    #|ORDER BY
    #|  employees.salary * 2 DESC
  assert_eq(compile_prql_ok(ac2_src), ac2_expected)

  let ac3_src =
    #|from employees
    #|derive { salary = salary * 1.1 }
    #|sort -salary
  let _ = compile_prql_err(ac3_src, SchemaRequiredForOverwrite)

  let ac4_src =
    #|from employees
    #|sort -salary
    #|take 5
    #|filter dept_id == 10
    #|select { salary = name }
  let ac4 = compile_prql_ok(ac4_src)
  assert_true(ac4.contains("ORDER BY\n  table_0.salary DESC"))

  // 7. Take.sort adopted when current stage has no sort; conflicts explicitly rejected
  let adopted_src =
    #|from employees
    #|window sort:(-salary) (take 3)
    #|select { name, salary }
  let adopted_expected =
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  employees
    #|ORDER BY
    #|  salary DESC
    #|LIMIT 3
  assert_eq(compile_prql_ok(adopted_src), adopted_expected)

  let conflict_src =
    #|from employees
    #|sort name
    #|window sort:(-salary) (take 3)
    #|select { name }
  let _ = compile_prql_err(conflict_src, UnsupportedFeature)
}

///|
test "CTE naming skips external table name collisions (table_0 / TABLE_0 / schema.table_0)" {
  let src1 =
    #|from table_0
    #|take 5
    #|filter id > 1
    #|select { id }
  let sql1 = compile_prql_ok(src1)
  assert_true(sql1.has_prefix("WITH table_1 AS ("))
  assert_true(sql1.contains("FROM\n    table_0"))
  assert_true(sql1.contains("FROM\n  table_1"))

  let src2 =
    #|from public.TABLE_0
    #|take 5
    #|filter id > 1
    #|select { id }
  let sql2 = compile_prql_ok(src2)
  assert_true(sql2.has_prefix("WITH table_1 AS ("))
}

///|
test "Inline Literal tables and SString relations (direct vs CTE materialization)" {
  // Identity literal table -> direct SELECT ... UNION ALL SELECT ...
  let lit_src =
    #|from [{id = 1, name = "Alice"}, {id = 2, name = "Bob"}]
  let lit_expected =
    #|SELECT
    #|  1 AS id,
    #|  'Alice' AS name
    #|UNION ALL
    #|SELECT
    #|  2,
    #|  'Bob'
  assert_eq(compile_prql_ok(lit_src), lit_expected)

  // Non-identity select or subsequent transform materializes CTE
  let lit_reorder_src =
    #|from [{id = 1, name = "Alice"}, {id = 2, name = "Bob"}]
    #|select { name, id }
  let lit_reorder = compile_prql_ok(lit_reorder_src)
  assert_true(lit_reorder.has_prefix("WITH table_0 AS ("))
  assert_true(lit_reorder.contains("UNION ALL"))
  assert_true(lit_reorder.contains("SELECT\n  name,\n  id\nFROM\n  table_0"))

  let lit_filtered_src =
    #|from [{id = 1, name = "Alice"}, {id = 2, name = "Bob"}]
    #|filter id > 1
    #|select { name }
  let lit_filtered = compile_prql_ok(lit_filtered_src)
  assert_true(lit_filtered.has_prefix("WITH table_0 AS ("))
  assert_true(lit_filtered.contains("WHERE\n  id > 1"))

  // SString relation: passthrough vs subsequent transform CTE
  let s_direct_src =
    #|from s"SELECT id, name FROM raw_tbl WHERE flag = {$flag}"
  assert_eq(
    compile_prql_ok(s_direct_src),
    "SELECT id, name FROM raw_tbl WHERE flag = $flag",
  )

  let s_cte_src =
    #|from s"SELECT id, name FROM raw_tbl"
    #|filter id > 10
    #|select { name }
  let s_cte_expected =
    #|WITH table_0 AS (
    #|  SELECT id, name FROM raw_tbl
    #|)
    #|SELECT
    #|  name
    #|FROM
    #|  table_0
    #|WHERE
    #|  id > 10
  assert_eq(compile_prql_ok(s_cte_src), s_cte_expected)
}

///|
test "Expressions, NULL comparisons, double-minus guard, division, dates, f-string, Case, Cast" {
  let prql =
    #|from orders
    #|filter (
    #|  deleted_at == null
    #|  && null != created_at
    #|  && status != "cancelled"
    #|  && amount in 10..100
    #|  && (tier | in ["gold", "silver"])
    #|  && score in 50..
    #|  && rank in ..5
    #|)
    #|select {
    #|  neg2 = -(-amount),
    #|  sub_neg = amount - -fee,
    #|  fdiv = amount / (qty + 1),
    #|  idiv = (amount + 1) // qty,
    #|  co = a ?? b ?? 0,
    #|  lbl = f"total: {amount + 2}",
    #|  empty_f = f"",
    #|  d = @2026-12-01,
    #|  t = @08:30:00,
    #|  ts = @2026-12-01T08:30:00Z,
    #|  c1 = amount | as float,
    #|  c2 = as "VARCHAR(64)" status,
    #|  c3 = as "DECIMAL(10, 2)" amount,
    #|  always_x = case [true => "x"],
    #|  bucket = case [
    #|    amount >= 100 => "high",
    #|    amount >= 50 => "mid",
    #|    true => "low",
    #|  ],
    #|  no_else = case [amount >= 100 => "big"],
    #|  raw = s"COALESCE({a}, 0)",
    #|  p = $min_val,
    #|}

  // Generic SQL
  let gen = compile_prql_ok(
    prql,
    options=@sql.CompileOptions::for_dialect(Generic),
  )
  assert_true(gen.contains("deleted_at IS NULL"))
  assert_true(gen.contains("created_at IS NOT NULL"))
  assert_true(gen.contains("status <> 'cancelled'"))
  assert_true(gen.contains("amount BETWEEN 10 AND 100"))
  assert_true(gen.contains("tier IN ('gold', 'silver')"))
  assert_true(gen.contains("score >= 50"))
  assert_true(gen.contains("rank <= 5"))
  assert_true(gen.contains("-(-amount) AS neg2"))
  assert_true(gen.contains("amount - (-fee) AS sub_neg"))
  assert_true(gen.contains("amount / (qty + 1) AS fdiv"))
  assert_true(gen.contains("CAST((amount + 1) / qty AS INT) AS idiv"))
  assert_true(gen.contains("COALESCE(a, b, 0) AS co"))
  assert_true(gen.contains("CONCAT('total: ', amount + 2) AS lbl"))
  assert_true(gen.contains("'' AS empty_f"))
  assert_true(gen.contains("DATE '2026-12-01' AS d"))
  assert_true(gen.contains("TIME '08:30:00' AS t"))
  assert_true(gen.contains("TIMESTAMP '2026-12-01T08:30:00Z' AS ts"))
  assert_true(gen.contains("CAST(amount AS FLOAT) AS c1"))
  assert_true(gen.contains("CAST(status AS VARCHAR(64)) AS c2"))
  assert_true(gen.contains("CAST(amount AS DECIMAL(10, 2)) AS c3"))
  assert_true(gen.contains("'x' AS always_x"))
  assert_true(!gen.contains("CASE ELSE"))
  assert_true(
    gen.contains(
      "CASE WHEN amount >= 100 THEN 'high' WHEN amount >= 50 THEN 'mid' ELSE 'low' END AS bucket",
    ),
  )
  assert_true(gen.contains("CASE WHEN amount >= 100 THEN 'big' END AS no_else"))
  assert_true(gen.contains("COALESCE(a, 0) AS raw"))
  assert_true(gen.contains("$min_val AS p"))

  // SQLite SQL
  let sq = compile_prql_ok(
    prql,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  assert_true(sq.contains("CAST(amount AS REAL) / (qty + 1) AS fdiv"))
  assert_true(sq.contains("CAST((amount + 1) / qty AS INTEGER) AS idiv"))
  assert_true(sq.contains("DATE('2026-12-01') AS d"))
  assert_true(!sq.contains("DATE '2026-12-01'"))
  assert_true(sq.contains("TIME('08:30:00') AS t"))
  assert_true(sq.contains("DATETIME('2026-12-01T08:30:00Z') AS ts"))
  assert_true(sq.contains("CAST(amount AS REAL) AS c1"))
  assert_true(sq.contains("'total: ' || (amount + 2) AS lbl"))

  // Double-minus guard even through open-* inlining in compact mode
  let compact_neg = compile_prql_ok(
    "from t | derive { n = -x, dn = -n, sn = y - n }",
    options={ ..@sql.CompileOptions::default(), format: false, },
  )
  assert_true(compact_neg.contains("-(-x) AS dn"))
  assert_true(compact_neg.contains("y - (-x) AS sn"))
  assert_true(!compact_neg.contains("--"))
}

///|
test "std.* argument reordering and Generic vs SQLite dialect matrix" {
  let common =
    #|from items
    #|select {
    #|  low = text.lower name,
    #|  up = text.upper name,
    #|  tr = text.trim name,
    #|  lt = text.ltrim name,
    #|  rt = text.rtrim name,
    #|  ln = text.length name,
    #|  rep = text.replace "a" "b" name,
    #|  ext = text.extract 2 4 name,
    #|  ct = text.contains "sub" name,
    #|  sw = text.starts_with "pre" name,
    #|  ew_lit = text.ends_with "suf" name,
    #|  ew_dyn = text.ends_with suf_col name,
    #|  ab = math.abs delta,
    #|  rd1 = math.round price,
    #|  rd2 = price | math.round 2,
    #|  dt = date.to_text "%Y-%m-%d" created_at,
    #|  co = coalesce a b c,
    #|  cc = concat (a + 1) b,
    #|}
  let gen = compile_prql_ok(
    common,
    options=@sql.CompileOptions::for_dialect(Generic),
  )
  assert_true(gen.contains("LOWER(name) AS low"))
  assert_true(gen.contains("UPPER(name) AS up"))
  assert_true(gen.contains("TRIM(name) AS tr"))
  assert_true(gen.contains("LTRIM(name) AS lt"))
  assert_true(gen.contains("RTRIM(name) AS rt"))
  assert_true(gen.contains("LENGTH(name) AS ln"))
  assert_true(gen.contains("REPLACE(name, 'a', 'b') AS rep"))
  assert_true(gen.contains("SUBSTRING(name, 2, 4) AS ext"))
  assert_true(gen.contains("POSITION('sub' IN name) > 0 AS ct"))
  assert_true(gen.contains("SUBSTRING(name, 1, LENGTH('pre')) = 'pre' AS sw"))
  assert_true(
    gen.contains(
      "LENGTH(name) >= LENGTH('suf') AND SUBSTRING(name, LENGTH(name) - LENGTH('suf') + 1, LENGTH('suf')) = 'suf' AS ew_lit",
    ),
  )
  assert_true(gen.contains("ABS(delta) AS ab"))
  assert_true(gen.contains("ROUND(price) AS rd1"))
  assert_true(gen.contains("ROUND(price, 2) AS rd2"))
  assert_true(gen.contains("TO_CHAR(created_at, '%Y-%m-%d') AS dt"))
  assert_true(gen.contains("COALESCE(a, b, c) AS co"))
  assert_true(gen.contains("CONCAT(a + 1, b) AS cc"))

  let sq = compile_prql_ok(
    common,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  assert_true(sq.contains("REPLACE(name, 'a', 'b') AS rep"))
  assert_true(sq.contains("SUBSTR(name, 2, 4) AS ext"))
  assert_true(sq.contains("INSTR(name, 'sub') > 0 AS ct"))
  assert_true(sq.contains("INSTR(name, 'pre') = 1 AS sw"))
  assert_true(
    sq.contains(
      "SUBSTR(CAST('a' || name AS BLOB), -3) = CAST('suf' AS BLOB) AS ew_lit",
    ),
  )
  assert_true(
    sq.contains(
      "LENGTH(CAST(name AS BLOB)) >= LENGTH(CAST(suf_col AS BLOB)) AND SUBSTR(CAST('x' || name AS BLOB), LENGTH(CAST(name AS BLOB)) - LENGTH(CAST(suf_col AS BLOB)) + 2) = CAST(suf_col AS BLOB) AS ew_dyn",
    ),
  )
  assert_true(sq.contains("STRFTIME('%Y-%m-%d', created_at) AS dt"))
  assert_true(sq.contains("ROUND(price, 2) AS rd2"))

  // Generic-only math, interval, pow, and regex succeed on Generic and fail explicitly on SQLite
  let gen_only =
    #|from items
    #|filter name ~= "^foo"
    #|select {
    #|  p1 = base ** 3,
    #|  p2 = math.pow 3 base,
    #|  fl = math.floor price,
    #|  cl = math.ceil price,
    #|  sq = math.sqrt price,
    #|  l1 = math.ln price,
    #|  l2 = math.log10 price,
    #|  ex = math.exp price,
    #|  iv = 3days,
    #|}
  let gen_ok = compile_prql_ok(
    gen_only,
    options=@sql.CompileOptions::for_dialect(Generic),
  )
  assert_true(gen_ok.contains("name ~ '^foo'"))
  assert_true(gen_ok.contains("POWER(base, 3) AS p1"))
  assert_true(gen_ok.contains("POWER(base, 3) AS p2"))
  assert_true(gen_ok.contains("FLOOR(price) AS fl"))
  assert_true(gen_ok.contains("CEIL(price) AS cl"))
  assert_true(gen_ok.contains("SQRT(price) AS sq"))
  assert_true(gen_ok.contains("LN(price) AS l1"))
  assert_true(gen_ok.contains("LOG10(price) AS l2"))
  assert_true(gen_ok.contains("EXP(price) AS ex"))
  assert_true(gen_ok.contains("INTERVAL 3 DAY AS iv"))

  let sqlite_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let sqlite_minimal : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    sqlite_profile: Minimal,
  }
  let sqlite_math_regexp : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    sqlite_profile: MathAndRegexp,
  }
  // Under default `SqliteProfile::MathExtensions`, optional SQLite math functions compile cleanly
  // while `INTERVAL` and `REGEXP` remain rejected.
  let sqlite_math_ok = compile_prql_ok(
    "from t | select { p = a ** 2, mp = math.pow 2 a, fl = math.floor a, cl = math.ceil a, sq = math.sqrt a, l1 = math.ln a, l2 = math.log10 a, ex = math.exp a }",
    options=sqlite_opts,
  )
  assert_true(sqlite_math_ok.contains("POWER(a, 2) AS p"))
  assert_true(sqlite_math_ok.contains("FLOOR(a) AS fl"))
  assert_true(sqlite_math_ok.contains("CEIL(a) AS cl"))
  assert_true(sqlite_math_ok.contains("SQRT(a) AS sq"))
  assert_true(sqlite_math_ok.contains("LN(a) AS l1"))
  assert_true(sqlite_math_ok.contains("LOG10(a) AS l2"))
  assert_true(sqlite_math_ok.contains("EXP(a) AS ex"))
  let _ = compile_prql_err(
    "from t | select { x = 3days }",
    UnsupportedFeature,
    options=sqlite_opts,
  )
  let _ = compile_prql_err(
    "from t | filter name ~= \"^a\" | select { name }",
    UnsupportedFeature,
    options=sqlite_opts,
  )
  // Under opt-in `SqliteProfile::Minimal`, all optional math functions + intervals + REGEXP are rejected.
  let sqlite_minimal_rejected = [
    "from t | select { x = a ** 2 }", "from t | select { x = math.pow 2 a }", "from t | select { x = math.floor a }",
    "from t | select { x = math.ceil a }", "from t | select { x = math.sqrt a }",
    "from t | select { x = math.ln a }", "from t | select { x = math.log10 a }",
    "from t | select { x = math.exp a }", "from t | select { x = math.cos a }", "from t | select { x = math.pi }",
    "from t | select { x = math.log 2 a }", "from t | select { x = 3days }", "from t | filter name ~= \"^a\" | select { name }",
  ]
  for bad_sq in sqlite_minimal_rejected {
    let q_min = match @semantic.resolve(bad_sq) {
      Ok(q) => q
      Err(e) => fail("unexpected resolve error for \{bad_sq}: \{e.message}")
    }
    guard @sql.compile_query_with_policy(q_min, sqlite_opts, sqlite_minimal)
      is Err(err) else {
      fail("expected Minimal SQLite rejection for \{bad_sq}")
    }
    assert_eq(err.code, UnsupportedFeature)
  }
  // Under `SqliteProfile::MathAndRegexp`, `REGEXP` compiles while `STDDEV` and intervals stay rejected.
  let q_rx = match
    @semantic.resolve("from t | filter name ~= \"^a\" | select { name }") {
    Ok(q) => q
    Err(e) => fail("unexpected resolve error: \{e.message}")
  }
  guard @sql.compile_query_with_policy(q_rx, sqlite_opts, sqlite_math_regexp)
    is Ok(sq_rx) else {
    fail("expected MathAndRegexp SQLite REGEXP compilation to succeed")
  }
  assert_true(sq_rx.contains("name REGEXP '^a'"))
}

///|
test "Explicit rejection of unsupported transforms and features (never silently dropped)" {
  // SetOp unsupported boundaries (open wildcard on SQLite remove/intersect/CTE-append, mixed schemas)
  let _ = compile_prql_err(
    "from a | remove b",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let _ = compile_prql_err(
    "from a | intersect b",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let _ = compile_prql_err(
    "from a | append b | filter x > 10 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let _ = compile_prql_err(
    "from a | select { x, this.* } | append (from b | select { x })",
    UnsupportedFeature,
  )
  // Loop unsupported boundaries inside recursive step
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (filter n < 5 | take 2 | select { n = n + 1 })",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (filter n < 5 | sort n | select { n = n + 1 })",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (aggregate { n = count this })",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (window sort:n (derive { r = row_number this }) | select { n = r })",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (append [{n = 2}])",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from employees | select { id, depth = 0 } | loop (join side:right e=employees (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from employees | select { id, depth = 0 } | loop (join side:full e=employees (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    UnsupportedFeature,
  )
  // Partitioned take across multi-table double wildcards (`e.*, d.*`) remains rejected.
  let _ = compile_prql_err(
    "from e=employees | join d=departments (e.dept_id == d.id) | group d.name (sort {-e.salary, e.id} | take 1)",
    UnsupportedFeature,
  )
  // std.stddev is supported on Generic, explicitly rejected on SQLite (both aggregate and window)
  let _ = compile_prql_err(
    "from e | aggregate { sd = stddev salary }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let _ = compile_prql_err(
    "from e | window partition:dept_id (derive { sd = stddev salary }) | select { dept_id, sd }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  // FString format specifier: ignored by default (PRQL 0.13.14), rejected under strict `reject_format_specifiers`
  assert_eq(
    compile_prql_ok("from e | select { x = f\"{salary:.2f}\" }"),
    "SELECT\n  salary AS x\nFROM\n  e",
  )
  let q_fmt = match
    @semantic.resolve("from e | select { x = f\"{salary:.2f}\" }") {
    Ok(q) => q
    Err(e) => fail("unexpected resolve error: \{e.message}")
  }
  guard @sql.compile_query_with_policy(q_fmt, @sql.CompileOptions::default(), {
      ..@sql.SqlPolicy::default(),
      reject_format_specifiers: true,
    })
    is Err(fmt_err) else {
    fail("expected strict format specifier error")
  }
  assert_eq(fmt_err.code, UnsupportedFeature)
  // std.in with Param container
  let _ = compile_prql_err(
    "from e | filter id in $ids | select { id }",
    UnsupportedFeature,
  )
  // SQL injection in Cast type
  let _ = compile_prql_err(
    "from e | select { x = as \"INT); DROP TABLE users;--\" id }",
    InvalidIdentifier,
  )
}

///|
test "Security: SQL identifier injection quoting and NUL string splitting" {
  // Backtick-quoted injection identifier is double-quoted safely
  let inj = compile_prql_ok(
    "from `a; DROP TABLE users;--` | select { `col\"1` = `order` }",
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let inj_expected =
    #|SELECT
    #|  "order" AS "col""1"
    #|FROM
    #|  "a; DROP TABLE users;--"
  assert_eq(inj, inj_expected)

  // NUL byte inside string literal (hand-constructed RQ Query)
  let z = @syntax.Span::empty(0)
  let q_nul : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("t"),
        relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      {
        id: 1,
        name: Some("s"),
        origin: Computed(
          { kind: Literal(String("a\u{0000}b")), span: z, },
          Derived,
        ),
        span: z,
      },
    ],
    relation: {
      kind: Pipeline([
        From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
        Compute({
          id: 1,
          expr: { kind: Literal(String("a\u{0000}b")), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("s"),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("s"))],
      span: z,
    },
  }
  guard @sql.compile_query(
      q_nul,
      options=@sql.CompileOptions::for_dialect(Sqlite),
    )
    is Ok(sq_nul) else {
    fail("expected SQLite NUL split to succeed")
  }
  assert_true(sq_nul.contains("'a' || CHAR(0) || 'b' AS s"))
  guard @sql.compile_query(
      q_nul,
      options=@sql.CompileOptions::for_dialect(Generic),
    )
    is Err(gen_nul_err) else {
    fail("expected Generic NUL string to fail")
  }
  assert_eq(gen_nul_err.code, UnsupportedExpression)
}

///|
test "CompileLimits: max_cte_count, max_output_bytes (UTF-8 + signature), and exponential inline bomb" {
  // 1. max_cte_count enforced across TableDecl + Anchor CTEs
  let tight_cte : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 1, },
  }
  let cte_src =
    #|from employees
    #|take 10
    #|filter salary > 100
    #|take 5
    #|filter dept_id == 1
    #|select { name }
  let _ = compile_prql_err(cte_src, CteLimitExceeded, options=tight_cte)

  // 2. max_output_bytes counts UTF-8 bytes including signature comment
  let tight_bytes : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    format: false,
    signature_comment: true,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 35, },
  }
  let _ = compile_prql_err(
    "from employees | select { a = \"员工工资报表\" }",
    OutputTooLarge,
    options=tight_bytes,
  )

  // 3. Exponential inline expansion bomb on open `*` aborted cleanly with OutputTooLarge
  let bomb =
    #|from t
    #|derive {
    #|  a0 = x + x,
    #|  a1 = a0 + a0,
    #|  a2 = a1 + a1,
    #|  a3 = a2 + a2,
    #|  a4 = a3 + a3,
    #|  a5 = a4 + a4,
    #|  a6 = a5 + a5,
    #|  a7 = a6 + a6,
    #|  a8 = a7 + a7,
    #|  a9 = a8 + a8,
    #|  a10 = a9 + a9,
    #|  a11 = a10 + a10,
    #|  a12 = a11 + a11,
    #|  a13 = a12 + a12,
    #|  a14 = a13 + a13,
    #|  a15 = a14 + a14,
    #|}
  let _ = compile_prql_err(bomb, OutputTooLarge)
}

///|
test "Hand-constructed RQ IR: intermediate Select CTE split and InvalidIr validation" {
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1), (Single(Some("x")), 2)],
    name: Some("e"),
  }
  let cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
  ]

  // Intermediate non-final Select splits a CTE
  let q_mid_sel : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Select([1, 2]),
        Filter({
          kind: Binary(Gt, { kind: ColumnRef(2), span: z, }, {
            kind: Literal(Int("0")),
            span: z,
          }),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_mid_sel) is Ok(mid_sql) else {
    fail("expected intermediate Select to compile")
  }
  let mid_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    x
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  id
    #|FROM
    #|  table_0
    #|WHERE
    #|  x > 0
  assert_eq(mid_sql, mid_expected)

  // Missing From -> InvalidIr
  let q_no_from : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([Select([1])]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_no_from) is Err(e1) else { fail("expected Err") }
  assert_eq(e1.code, InvalidIr)

  // Missing final Select -> InvalidIr
  let q_no_sel : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: { kind: Pipeline([From(tref0)]), columns: [], span: z, },
  }
  guard @sql.compile_query(q_no_sel) is Err(e2) else { fail("expected Err") }
  assert_eq(e2.code, InvalidIr)

  // Out-of-bounds cid -> InvalidIr
  let q_bad_cid : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([From(tref0), Select([999])]),
      columns: [Single(None)],
      span: z,
    },
  }
  guard @sql.compile_query(q_bad_cid) is Err(e3) else { fail("expected Err") }
  assert_eq(e3.code, InvalidIr)

  // Out-of-bounds tid -> InvalidIr
  let q_bad_tid : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 77,
          columns: [(Single(Some("id")), 1)],
          name: None,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_bad_tid) is Err(e4) else { fail("expected Err") }
  assert_eq(e4.code, InvalidIr)

  // Case([], None) -> InvalidIr
  let q_empty_case : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: [
      cols[0],
      {
        id: 1,
        name: Some("c"),
        origin: Computed({ kind: Case([], None), span: z, }, Derived),
        span: z,
      },
    ],
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 1,
          expr: { kind: Case([], None), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("c"),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("c"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_empty_case) is Err(e5) else {
    fail("expected Err")
  }
  assert_eq(e5.code, InvalidIr)

  // Empty Aggregate([], []) -> InvalidIr
  let q_empty_agg : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([From(tref0), Aggregate([], []), Select([1])]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_empty_agg) is Err(e6) else { fail("expected Err") }
  assert_eq(e6.code, InvalidIr)

  // Key-only Aggregate([1], []) compiles to GROUP BY id
  let q_key_only_agg : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: cols,
    relation: {
      kind: Pipeline([From(tref0), Aggregate([1], []), Select([1])]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_key_only_agg) is Ok(key_only_sql) else {
    fail("expected key-only Aggregate to compile")
  }
  assert_eq(key_only_sql, "SELECT\n  id\nFROM\n  e\nGROUP BY\n  id")
}

///|
test "SqlError::render and SqlError::to_json cover all codes, empty source, spans, and JSON escaping" {
  let all_codes : Array[(@sql.SqlErrorCode, String)] = [
    (UnsupportedDialect, "unsupported_dialect"),
    (UnsupportedTransform, "unsupported_transform"),
    (UnsupportedExpression, "unsupported_expression"),
    (UnsupportedFeature, "unsupported_feature"),
    (CteLimitExceeded, "cte_limit_exceeded"),
    (OutputTooLarge, "output_too_large"),
    (InvalidIr, "invalid_ir"),
    (InvalidTakeRange, "invalid_take_range"),
    (InvalidIdentifier, "invalid_identifier"),
    (TargetIdentifierCollision, "target_identifier_collision"),
    (SchemaRequiredForOverwrite, "schema_required_for_overwrite"),
  ]
  for pair in all_codes {
    let (code, expected_str) = pair
    assert_eq(code.as_str(), expected_str)
  }

  let err = @sql.SqlError::new(
    UnsupportedFeature,
    "bad \"quote\" \\\n\t\u{0000}\u{0007}",
    @syntax.Span::new(5, 11),
    hint="use `sql.generic`",
  )
  let json = err.to_json()
  assert_eq(
    json, "{\"code\":\"unsupported_feature\",\"message\":\"bad \\\"quote\\\" \\\\\\n\\t\\u0000\\u0007\",\"span\":{\"start\":5,\"end\":11},\"hint\":\"use `sql.generic`\"}",
  )
  let rendered = err.render("from employees\nselect { a }")
  assert_true(rendered.contains("error[unsupported_feature]:"))
  assert_true(rendered.contains("--> line 1, column 6"))
  assert_true(rendered.contains("^~~~~~"))
  assert_true(rendered.contains("= hint: use `sql.generic`"))

  // Safe rendering on empty source, Span(0, 0), negative & reversed & out-of-bounds spans
  let err_empty = @sql.SqlError::new(InvalidIr, "empty", @syntax.Span::empty(0))
  let r_empty = err_empty.render("")
  assert_true(r_empty.contains("error[invalid_ir]: empty"))
  assert_true(r_empty.contains("--> line 1, column 1"))
  assert_true(err_empty.to_json().contains("\"hint\":null"))

  let err_oob = @sql.SqlError::new(InvalidIr, "oob", @syntax.Span::new(-5, -10))
  let r_oob = err_oob.render("")
  assert_true(r_oob.contains("--> line 1, column 1"))
}

///|
test "Stage-2 regression (B1): TableDecl trailing untaken sort preserved across single and nested lets" {
  // 1. Exact failing SQLite e2e case: `let anon = (... | sort {-salary} | select {name, salary * 2}); from anon | take 2`
  let anon_sort_src =
    #|let anon = (from employees | sort {-salary} | select {name, salary * 2})
    #|from anon | take 2
  let anon_sort_expected =
    #|SELECT
    #|  name,
    #|  salary * 2
    #|FROM
    #|  employees
    #|ORDER BY
    #|  salary DESC
    #|LIMIT 2
  assert_eq(compile_prql_ok(anon_sort_src), anon_sort_expected)
  assert_eq(
    compile_prql_ok(
      anon_sort_src,
      options=@sql.CompileOptions::for_dialect(Sqlite),
    ),
    anon_sort_expected,
  )

  // 2. Two-layer `let` penetrating `sort` into outer `take`
  let nested_sort_src =
    #|let s1 = (from employees | sort {-salary})
    #|let s2 = (from s1 | filter dept_id == 10 | select { name, salary })
    #|from s2 | take 2
  let nested_sort_expected =
    #|SELECT
    #|  name,
    #|  salary
    #|FROM
    #|  employees
    #|WHERE
    #|  dept_id = 10
    #|ORDER BY
    #|  employees.salary DESC
    #|LIMIT 2
  assert_eq(compile_prql_ok(nested_sort_src), nested_sort_expected)

  // 3. `let` with `sort` + `take` + post-`take` `filter` preserves ordering through CTE
  let take_filter_let_src =
    #|let top_d10 = (from employees | sort {-salary} | take 5 | filter dept_id == 10)
    #|from top_d10
  let take_filter_let_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *
    #|  FROM
    #|    employees
    #|  ORDER BY
    #|    salary DESC
    #|  LIMIT 5
    #|)
    #|SELECT
    #|  *
    #|FROM
    #|  table_0
    #|WHERE
    #|  dept_id = 10
    #|ORDER BY
    #|  salary DESC
  assert_eq(compile_prql_ok(take_filter_let_src), take_filter_let_expected)

  // 4. Open `let` with trailing `sort` preserves ordering
  let open_sort_let_src =
    #|let sorted_e = (from employees | sort {-salary})
    #|from sorted_e | take 3
  let open_sort_let_expected =
    #|SELECT
    #|  *
    #|FROM
    #|  employees
    #|ORDER BY
    #|  salary DESC
    #|LIMIT 3
  assert_eq(compile_prql_ok(open_sort_let_src), open_sort_let_expected)
}

///|
test "Stage-2 regression (B2): pretty CTE indentation preserves multiline string literals and identifiers" {
  // 1. Multiline string literal inside CTE is NOT corrupted with extra spaces after `\n`
  let ml_str_src = "from employees | derive { note = \"a\\nb\" } | filter note == \"a\\nb\" | select { note }"
  let ml_str_sql = compile_prql_ok(
    ml_str_src,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let ml_str_expected = "WITH table_0 AS (\n  SELECT\n    'a\nb' AS note\n  FROM\n    employees\n)\nSELECT\n  note\nFROM\n  table_0\nWHERE\n  note = 'a\nb'"
  assert_eq(ml_str_sql, ml_str_expected)
  assert_true(!ml_str_sql.contains("'a\n  b'"))

  // 2. Multiline quoted identifier inside CTE is NOT corrupted with extra spaces after `\n`
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("col\n2")), 1)],
    name: Some("e"),
  }
  let q_ml_ident : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      {
        id: 1,
        name: Some("col\n2"),
        origin: TableColumn(0, 0, "col\n2"),
        span: z,
      },
      {
        id: 2,
        name: Some("out\nval"),
        origin: Computed(
          {
            kind: Binary(Mul, { kind: ColumnRef(1), span: z, }, {
              kind: Literal(Int("2")),
              span: z,
            }),
            span: z,
          },
          Derived,
        ),
        span: z,
      },
    ],
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 2,
          expr: {
            kind: Binary(Mul, { kind: ColumnRef(1), span: z, }, {
              kind: Literal(Int("2")),
              span: z,
            }),
            span: z,
          },
          window: None,
          is_aggregation: false,
          name: Some("out\nval"),
          span: z,
        }),
        Filter({
          kind: Binary(Gt, { kind: ColumnRef(2), span: z, }, {
            kind: Literal(Int("10")),
            span: z,
          }),
          span: z,
        }),
        Select([2]),
      ]),
      columns: [Single(Some("out\nval"))],
      span: z,
    },
  }
  guard @sql.compile_query(
      q_ml_ident,
      options=@sql.CompileOptions::for_dialect(Sqlite),
    )
    is Ok(ml_ident_sql) else {
    fail("expected multiline identifier CTE query to compile")
  }
  assert_true(ml_ident_sql.contains("\"col\n2\" * 2 AS \"out\nval\""))
  assert_true(!ml_ident_sql.contains("\"col\n  2\""))
  assert_true(!ml_ident_sql.contains("\"out\n  val\""))

  // 3. Raw s-string CTE with embedded multiline literal preserves literal untouched
  let ml_raw_src = "from s\"SELECT 'x\\ny' AS txt\\nFROM raw_t\" | filter txt == \"x\\ny\" | select { txt }"
  let ml_raw_sql = compile_prql_ok(ml_raw_src)
  assert_true(ml_raw_sql.contains("'x\ny' AS txt\n  FROM raw_t"))
  assert_true(!ml_raw_sql.contains("'x\n  y'"))
}

///|
test "Stage-2 regression (B3): Mul preserves parentheses around right-hand Mod and DivFloat" {
  let expr_src =
    #|from items
    #|select {
    #|  m1 = 10 * (7 % 4),
    #|  m2 = 10 * (1 / 2),
    #|  m3 = a * b * c,
    #|}
  let gen = compile_prql_ok(
    expr_src,
    options=@sql.CompileOptions::for_dialect(Generic),
  )
  assert_true(gen.contains("10 * (7 % 4) AS m1"))
  assert_true(gen.contains("10 * (1 / 2) AS m2"))
  assert_true(gen.contains("a * b * c AS m3"))

  let sq = compile_prql_ok(
    expr_src,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  assert_true(sq.contains("10 * (7 % 4) AS m1"))
  assert_true(sq.contains("10 * (CAST(1 AS REAL) / 2) AS m2"))
  assert_true(sq.contains("a * b * c AS m3"))
}

///|
test "Stage-2 regression (B4 & NB1): chained let wildcard dedup, _expr_0 collision avoidance, and filter shadowing" {
  // 1. Two-layer `let` CTE does not duplicate `bonus` alongside `*`
  let chained_dedup_src =
    #|let t1 = (from employees | derive { bonus = salary * 0.1 })
    #|let t2 = (from t1 | filter salary > 50000)
    #|from t2
  let chained_dedup_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *,
    #|    salary * 0.1 AS bonus
    #|  FROM
    #|    employees
    #|),
    #|table_1 AS (
    #|  SELECT
    #|    *
    #|  FROM
    #|    table_0
    #|  WHERE
    #|    salary > 50000
    #|)
    #|SELECT
    #|  *
    #|FROM
    #|  table_1
  assert_eq(compile_prql_ok(chained_dedup_src), chained_dedup_expected)

  // 2. Base table containing real column `_expr_0`:
  //    - Closed consumer of open-`*` `let` inlines cleanly without `*` or `_expr_0` collision
  //    - Anonymous column in materialized `let` skips real `_expr_0` to `_expr_1`
  let expr0_src =
    #|let t = (from employees | derive { salary = salary * 1.1 })
    #|from t
    #|filter _expr_0 > 10
    #|select { _expr_0, salary }
  let expr0_sql = compile_prql_ok(expr0_src)
  let expr0_expected =
    #|SELECT
    #|  _expr_0,
    #|  salary * 1.1 AS salary
    #|FROM
    #|  employees
    #|WHERE
    #|  _expr_0 > 10
  assert_eq(expr0_sql, expr0_expected)

  let expr0_anon_src =
    #|let t = (from employees | select { _expr_0, salary * 1.1 })
    #|from t
    #|filter _expr_0 > 10
  let expr0_anon_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    _expr_0,
    #|    salary * 1.1 AS _expr_1
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  _expr_0,
    #|  _expr_1
    #|FROM
    #|  table_0
    #|WHERE
    #|  _expr_0 > 10
  assert_eq(compile_prql_ok(expr0_anon_src), expr0_anon_expected)

  // 3. NB1: `Filter` inside `let` references shadowed column `salary` before `derive { salary = 999 }`;
  //    the open final output can no longer keep the old `salary` inside `*`
  let filter_shadow_src =
    #|let t = (from employees | filter salary > 0 | derive { salary = 999 })
    #|from t
  let _ = compile_prql_err(filter_shadow_src, SchemaRequiredForOverwrite)
}

///|
test "Commit 4 JOIN: INNER/LEFT/RIGHT/FULL, aliases, self-join, reserved-keyword & case-insensitive dedup" {
  // 1. INNER JOIN pretty & compact + B1 ORDER BY disambiguation on duplicate column `name`
  let inner_src =
    #|from e=employees
    #|join d=departments (e.dept_id == d.id)
    #|select { e.name, dept_name = d.name }
    #|sort -e.name
  let inner_expected =
    #|SELECT
    #|  e.name,
    #|  d.name AS dept_name
    #|FROM
    #|  employees AS e
    #|  INNER JOIN departments AS d ON e.dept_id = d.id
    #|ORDER BY
    #|  e.name DESC
  assert_eq(compile_prql_ok(inner_src), inner_expected)
  assert_eq(
    compile_prql_ok(inner_src, options={
      ..@sql.CompileOptions::for_dialect(Sqlite),
      format: false,
    }),
    "SELECT e.name, d.name AS dept_name FROM employees AS e INNER JOIN departments AS d ON e.dept_id = d.id ORDER BY e.name DESC",
  )

  // 2. LEFT JOIN anti-join (`d.id == null`), RIGHT JOIN, FULL OUTER JOIN
  let left_src =
    #|from e=employees
    #|join side:left d=departments (e.dept_id == d.id)
    #|filter d.id == null
    #|select { e.name, dept = d.name }
  let left_expected =
    #|SELECT
    #|  e.name,
    #|  d.name AS dept
    #|FROM
    #|  employees AS e
    #|  LEFT JOIN departments AS d ON e.dept_id = d.id
    #|WHERE
    #|  d.id IS NULL
  assert_eq(compile_prql_ok(left_src), left_expected)

  let right_sql = compile_prql_ok(
    "from e=employees | join side:right d=departments (e.dept_id == d.id) | select { e.name, dept = d.name }",
  )
  assert_true(
    right_sql.contains("RIGHT JOIN departments AS d ON e.dept_id = d.id"),
  )

  let full_sql = compile_prql_ok(
    "from e=employees | join side:full d=departments (e.dept_id == d.id) | select { e.name, dept = d.name }",
  )
  assert_true(
    full_sql.contains("FULL OUTER JOIN departments AS d ON e.dept_id = d.id"),
  )

  // 3. Aliased self-join & unaliased self-join (auto `_1` suffix)
  let self_aliased = compile_prql_ok(
    "from e1=employees | join side:left e2=employees (e1.manager_id == e2.id) | select { emp = e1.name, mgr = e2.name }",
  )
  let self_aliased_expected =
    #|SELECT
    #|  e1.name AS emp,
    #|  e2.name AS mgr
    #|FROM
    #|  employees AS e1
    #|  LEFT JOIN employees AS e2 ON e1.manager_id = e2.id
  assert_eq(self_aliased, self_aliased_expected)

  let self_unaliased = compile_prql_ok(
    "from employees | join employees (this.manager_id == that.id)",
  )
  let self_unaliased_expected =
    #|SELECT
    #|  employees.*,
    #|  employees_1.*
    #|FROM
    #|  employees
    #|  INNER JOIN employees AS employees_1 ON employees.manager_id = employees_1.id
  assert_eq(self_unaliased, self_unaliased_expected)

  // 4. B3d: Reserved-keyword self-join appends `_1` BEFORE quoting (`order_1`, NOT `"order"_1`),
  //    case-insensitive alias collision (`e` vs `E` -> `"E_1"`), and multi-segment table path.
  let kw_self = compile_prql_ok(
    "from `order` | join `order` (this.parent_id == that.id)",
  )
  assert_true(kw_self.contains("\"order\".*,"))
  assert_true(kw_self.contains("order_1.*"))
  assert_true(
    kw_self.contains(
      "FROM\n  \"order\"\n  INNER JOIN \"order\" AS order_1 ON \"order\".parent_id = order_1.id",
    ),
  )

  let ci_alias = compile_prql_ok(
    "from e=employees | join E=departments (e.dept_id == E.id) | select { e.name, dept = E.name }",
  )
  assert_true(
    ci_alias.contains(
      "INNER JOIN departments AS \"E_1\" ON e.dept_id = \"E_1\".id",
    ),
  )
  assert_true(ci_alias.contains("\"E_1\".name AS dept"))

  let multi_seg = compile_prql_ok(
    "from public.employees | join hr.departments (this.dept_id == that.id) | select { employees.name, dept = departments.name }",
  )
  assert_true(multi_seg.contains("public.employees AS employees"))
  assert_true(
    multi_seg.contains(
      "INNER JOIN hr.departments AS departments ON employees.dept_id = departments.id",
    ),
  )
}

///|
test "Commit 4 JOIN: left/right CTE splits, 3-way chains, inlined join lets (B2), and B3 boundaries" {
  // 1. B3a: Left filter before RIGHT/FULL splits CTE; left filter before LEFT stays single-stage
  let left_filter_right_src =
    #|from e=employees
    #|filter e.salary > 50000
    #|join side:right d=departments (e.dept_id == d.id)
    #|select { e.name, dept = d.name }
  let left_filter_right_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    dept_id
    #|  FROM
    #|    employees AS e
    #|  WHERE
    #|    salary > 50000
    #|)
    #|SELECT
    #|  table_0.name,
    #|  d.name AS dept
    #|FROM
    #|  table_0
    #|  RIGHT JOIN departments AS d ON table_0.dept_id = d.id
  assert_eq(compile_prql_ok(left_filter_right_src), left_filter_right_expected)

  let left_filter_full = compile_prql_ok(
    "from e=employees | filter e.active | join side:full d=departments (e.dept_id == d.id) | select { e.name, dept = d.name }",
  )
  assert_true(left_filter_full.has_prefix("WITH table_0 AS ("))
  assert_true(
    left_filter_full.contains(
      "FULL OUTER JOIN departments AS d ON table_0.dept_id = d.id",
    ),
  )

  let left_filter_left = compile_prql_ok(
    "from e=employees | filter e.active | join side:left d=departments (e.dept_id == d.id) | select { e.name, dept = d.name }",
  )
  assert_true(!left_filter_left.has_prefix("WITH "))
  assert_true(left_filter_left.contains("WHERE\n  e.active"))

  // 2. B3a: Closed left derive + RIGHT JOIN splits closed CTE (preserving NULL extension + ON ref)
  let closed_derive_right = compile_prql_ok(
    "from e=employees | derive { tag = 1, key = e.dept_id + 0 } | join side:right d=departments (key == d.id) | select { e.name, tag, dept = d.name }",
  )
  let closed_derive_right_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    name,
    #|    1 AS tag,
    #|    dept_id + 0 AS "key"
    #|  FROM
    #|    employees AS e
    #|)
    #|SELECT
    #|  table_0.name,
    #|  table_0.tag,
    #|  d.name AS dept
    #|FROM
    #|  table_0
    #|  RIGHT JOIN departments AS d ON table_0."key" = d.id
  assert_eq(closed_derive_right, closed_derive_right_expected)

  // 3. B3a: Left take splits CTE before JOIN
  let left_take_join = compile_prql_ok(
    "from e=employees | sort -e.salary | take 3 | join d=departments (e.dept_id == d.id) | select { e.name, dept = d.name }",
  )
  assert_true(left_take_join.has_prefix("WITH table_0 AS ("))
  assert_true(left_take_join.contains("LIMIT 3"))
  assert_true(
    left_take_join.contains(
      "INNER JOIN departments AS d ON table_0.dept_id = d.id",
    ),
  )

  // 4. Right-side complex subquery CTE, inline literal table, and 3-way chained join
  let right_sub_src =
    #|let active_d = (from departments | filter active | select { id, name })
    #|from e=employees
    #|join d=active_d (e.dept_id == d.id)
    #|join side:left c=companies (d.id == c.dept_id)
    #|select { e.name, dept = d.name, comp = c.title }
  let right_sub_sql = compile_prql_ok(right_sub_src)
  assert_true(right_sub_sql.has_prefix("WITH table_0 AS ("))
  assert_true(
    right_sub_sql.contains("INNER JOIN table_0 AS d ON e.dept_id = d.id"),
  )
  assert_true(
    right_sub_sql.contains("LEFT JOIN companies AS c ON d.id = c.dept_id"),
  )

  let right_lit_sql = compile_prql_ok(
    "from e=employees | join d=[{id = 10, label = \"Eng\"}, {id = 20, label = \"Sales\"}] (e.dept_id == d.id) | select { e.name, d.label }",
  )
  assert_true(right_lit_sql.contains("UNION ALL"))
  assert_true(
    right_lit_sql.contains("INNER JOIN table_0 AS d ON e.dept_id = d.id"),
  )

  // 5. B3c: Right-side `let` with shadowing `Wildcard + Single` works cleanly on closed outer select
  let right_shadow_closed_src =
    #|let d2 = (from departments | derive { name = text.upper name })
    #|from e=employees
    #|join d=d2 (e.dept_id == d.id)
    #|select { e.name, d.name }
  let right_shadow_closed_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *,
    #|    UPPER(name) AS _mp_expr_0
    #|  FROM
    #|    departments
    #|)
    #|SELECT
    #|  e.name,
    #|  d._mp_expr_0 AS name
    #|FROM
    #|  employees AS e
    #|  INNER JOIN table_0 AS d ON e.dept_id = d.id
  assert_eq(
    compile_prql_ok(right_shadow_closed_src),
    right_shadow_closed_expected,
  )

  // 6. B2: Inlining a `let` containing `Join` + trailing `sort` resolves wildcard to `d`, NOT `e`
  let inlined_join_let_src =
    #|let j = (
    #|  from e=employees
    #|  join d=departments (e.dept_id == d.id)
    #|  sort -e.salary
    #|  select { d.*, emp = e.name }
    #|)
    #|from j
    #|filter name == "Eng"
    #|take 3
  let inlined_join_let_expected =
    #|SELECT
    #|  d.*,
    #|  e.name AS emp
    #|FROM
    #|  employees AS e
    #|  INNER JOIN departments AS d ON e.dept_id = d.id
    #|WHERE
    #|  d.name = 'Eng'
    #|ORDER BY
    #|  e.salary DESC
    #|LIMIT 3
  assert_eq(compile_prql_ok(inlined_join_let_src), inlined_join_let_expected)

  // 7. B2: `Aggregate` inside a right-hand `let` clears upstream `sort` (allowed in right join!)
  let right_agg_after_sort =
    #|let s = (from departments | sort name)
    #|let d_agg = (from s | group id (aggregate { n = count this }))
    #|from e=employees
    #|join d=d_agg (e.dept_id == d.id)
    #|select { e.name, d.n }
  let right_agg_sql = compile_prql_ok(right_agg_after_sort)
  assert_true(right_agg_sql.contains("GROUP BY\n    id"))
  assert_true(!right_agg_sql.contains("ORDER BY"))

  // 8. B3a/B3b/B3c explicit rejections (UnsupportedFeature)
  // B3a: Open `*` + derive + RIGHT / FULL join
  let _ = compile_prql_err(
    "from e=employees | derive { tag = 1 } | join side:right d=departments (e.dept_id == d.id)",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from e=employees | derive { tag = 1 } | join side:full d=departments (e.dept_id == d.id) | select { e.*, d.name }",
    UnsupportedFeature,
  )
  // B3b: Multi-wildcard (`>= 2`) crossing a CTE boundary
  let _ = compile_prql_err(
    "from e=employees | join d=departments (e.dept_id == d.id) | take 5 | filter e.salary > 100",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "let j = (from e=employees | join d=departments (e.dept_id == d.id))\nfrom j | take 3",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from a | join b (a.id == b.id) | filter a.active | join side:right c (a.id == c.id)",
    UnsupportedFeature,
  )
  // B3c: Right-side `let` with shadowing/anonymous `Wildcard + Single` consumed openly with `d.*`
  let _ = compile_prql_err(
    "let d2 = (from departments | derive { name = text.upper name })\nfrom e=employees | join d=d2 (e.dept_id == d.id) | select { e.name, d.* }",
    UnsupportedFeature,
  )
  // Right-side `let` with unconsumed trailing `sort`
  let _ = compile_prql_err(
    "let d_sorted = (from departments | sort name)\nfrom e=employees | join d=d_sorted (e.dept_id == d.id) | select { e.name, d.name }",
    UnsupportedFeature,
  )
  // Stage-2 regression: transitive chained `stage_computes` referencing another joined table across
  // an open-wildcard CTE split must return `UnsupportedFeature` (never `InvalidIr`).
  let _ = compile_prql_err(
    "from e=employees | join d=departments (e.dept_id == d.id) | derive { a = d.name } | derive { b = a } | take 5 | filter b == \"Eng\" | select { e.*, b }",
    UnsupportedFeature,
  )
  let _ = compile_prql_err(
    "from e=employees | join d=departments (e.dept_id == d.id) | derive { a = d.name, b = a, c = text.upper b } | take 5 | filter c == \"ENG\" | select { e.*, c }",
    UnsupportedFeature,
  )
  // Positive control: chained `stage_computes` referencing ONLY the projected wildcard's own table succeeds!
  let same_tbl_chain = compile_prql_ok(
    "from e=employees | join d=departments (e.dept_id == d.id) | derive { a = e.salary + 1 } | derive { b = a * 2 } | take 5 | filter b > 100 | select { e.*, b }",
  )
  assert_true(same_tbl_chain.contains("SELECT\n    e.*\n  FROM"))
  assert_true(same_tbl_chain.contains("(salary + 1) * 2 AS b"))
  assert_true(same_tbl_chain.contains("WHERE\n  (salary + 1) * 2 > 100"))
}

///|
test "Commit 4 GROUP/AGGREGATE: all aggregate functions, Generic vs SQLite, arithmetic, and HAVING" {
  // 1. All aggregate functions on Generic (including `any` -> BOOL_OR, `every` -> BOOL_AND, `stddev` -> STDDEV)
  let all_aggs_src =
    #|from employees
    #|aggregate {
    #|  n_all = count this,
    #|  n_col = count bonus,
    #|  total = sum salary,
    #|  avg_sal = average salary,
    #|  lo = min salary,
    #|  hi = max salary,
    #|  has_high = any (salary > 100000),
    #|  has_act = any active,
    #|  all_act = every active,
    #|  all_pos = every (salary > 0),
    #|  sd = stddev salary,
    #|  ratio = (sum bonus) / (sum salary),
    #|}
  let gen_sql = compile_prql_ok(
    all_aggs_src,
    options=@sql.CompileOptions::for_dialect(Generic),
  )
  assert_true(gen_sql.contains("COUNT(*) AS n_all"))
  assert_true(gen_sql.contains("COUNT(*) AS n_col"))
  assert_true(!gen_sql.contains("COUNT(bonus)"))
  assert_true(gen_sql.contains("COALESCE(SUM(salary), 0) AS total"))
  assert_true(gen_sql.contains("AVG(salary) AS avg_sal"))
  assert_true(gen_sql.contains("MIN(salary) AS lo"))
  assert_true(gen_sql.contains("MAX(salary) AS hi"))
  assert_true(gen_sql.contains("BOOL_OR(salary > 100000) AS has_high"))
  assert_true(gen_sql.contains("BOOL_OR(active) AS has_act"))
  assert_true(gen_sql.contains("BOOL_AND(active) AS all_act"))
  assert_true(gen_sql.contains("BOOL_AND(salary > 0) AS all_pos"))
  assert_true(gen_sql.contains("STDDEV(salary) AS sd"))
  assert_true(
    gen_sql.contains(
      "COALESCE(SUM(bonus), 0) / COALESCE(SUM(salary), 0) AS ratio",
    ),
  )

  // 2. SQLite dialect: `any` -> `MAX(<x> <> 0)`, `every` -> `MIN(<x> <> 0)`, float division `CAST(... AS REAL)`
  let sqlite_aggs_src =
    #|from employees
    #|aggregate {
    #|  n_all = count this,
    #|  n_col = count bonus,
    #|  has_high = any (salary > 100000),
    #|  has_act = any active,
    #|  all_act = every active,
    #|  all_pos = every (salary > 0),
    #|  ratio = (sum bonus) / (sum salary),
    #|}
  let sq_sql = compile_prql_ok(
    sqlite_aggs_src,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  assert_true(sq_sql.contains("COUNT(*) AS n_all"))
  assert_true(sq_sql.contains("COUNT(*) AS n_col"))
  assert_true(!sq_sql.contains("COUNT(bonus)"))
  assert_true(sq_sql.contains("MAX((salary > 100000) <> 0) AS has_high"))
  assert_true(sq_sql.contains("MAX(active <> 0) AS has_act"))
  assert_true(sq_sql.contains("MIN(active <> 0) AS all_act"))
  assert_true(sq_sql.contains("MIN((salary > 0) <> 0) AS all_pos"))
  assert_true(
    sq_sql.contains(
      "CAST(COALESCE(SUM(bonus), 0) AS REAL) / COALESCE(SUM(salary), 0) AS ratio",
    ),
  )

  // 3. Multi-key GROUP BY + multiple HAVING (with OR parens) + ORDER BY + LIMIT (pretty & compact)
  let grouped_src =
    #|from employees
    #|filter active
    #|group { dept_id, role } (
    #|  aggregate {
    #|    headcount = count this,
    #|    total = sum salary,
    #|  }
    #|)
    #|filter (headcount >= 3 || total > 500000)
    #|filter dept_id != 0
    #|sort { -total, dept_id }
    #|take 10
  let grouped_expected =
    #|SELECT
    #|  dept_id,
    #|  role,
    #|  COUNT(*) AS headcount,
    #|  COALESCE(SUM(salary), 0) AS total
    #|FROM
    #|  employees
    #|WHERE
    #|  active
    #|GROUP BY
    #|  dept_id,
    #|  role
    #|HAVING
    #|  (COUNT(*) >= 3 OR COALESCE(SUM(salary), 0) > 500000)
    #|  AND dept_id <> 0
    #|ORDER BY
    #|  total DESC,
    #|  dept_id
    #|LIMIT 10
  assert_eq(compile_prql_ok(grouped_src), grouped_expected)

  let grouped_compact = compile_prql_ok(grouped_src, options={
    ..@sql.CompileOptions::default(),
    format: false,
  })
  assert_eq(
    grouped_compact, "SELECT dept_id, role, COUNT(*) AS headcount, COALESCE(SUM(salary), 0) AS total FROM employees WHERE active GROUP BY dept_id, role HAVING (COUNT(*) >= 3 OR COALESCE(SUM(salary), 0) > 500000) AND dept_id <> 0 ORDER BY total DESC, dept_id LIMIT 10",
  )
}

///|
test "Commit 4 GROUP/AGGREGATE: B4 global agg filter/guard, B5 pre-CTE/const group key, nested agg, JOIN+GROUP, Alias Capture" {
  // 1. B4.1: 0-key global aggregate + filter -> ALWAYS splits CTE + outer WHERE (never bare HAVING)
  let global_filter_src =
    #|from employees
    #|aggregate { n = count this, c = 42 }
    #|filter n > 0
    #|select { c }
  let global_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    42 AS c,
    #|    COUNT(*) AS n
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  c
    #|FROM
    #|  table_0
    #|WHERE
    #|  n > 0
  assert_eq(compile_prql_ok(global_filter_src), global_filter_expected)
  assert_true(!global_filter_expected.contains("HAVING"))

  // 2. B4.2: 0-key global aggregate projecting only constant / dropping agg column -> COUNT(*) guard CTE
  let global_const_src = "from employees | aggregate { c = 42 }"
  let global_const_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    42 AS c,
    #|    COUNT(*) AS _expr_0
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  c
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(global_const_src), global_const_expected)

  let global_drop_agg = compile_prql_ok(
    "from employees | aggregate { n = count this, c = 42 } | select { c }",
  )
  assert_eq(global_drop_agg, global_const_expected)

  // SString inside global aggregate does NOT trigger spurious guard CTE
  let global_sstring = compile_prql_ok(
    "from employees | aggregate { n = s\"COUNT(DISTINCT {dept_id})\" }",
  )
  assert_eq(
    global_sstring, "SELECT\n  COUNT(DISTINCT dept_id) AS n\nFROM\n  employees",
  )

  // 3. B5: Pre-aggregate derive as group key (solves ANSI associativity `2 + b` & integer literal `GROUP BY 1`)
  let derive_key_src =
    #|from employees
    #|derive { b = dept_id + 1 }
    #|group b (aggregate { n = count this })
    #|derive { c = 2 + b }
  let derive_key_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    dept_id + 1 AS b
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  b,
    #|  COUNT(*) AS n,
    #|  2 + b AS c
    #|FROM
    #|  table_0
    #|GROUP BY
    #|  b
  assert_eq(compile_prql_ok(derive_key_src), derive_key_expected)

  let const_key_src =
    #|from employees
    #|group { k = 1 } (aggregate { n = count this })
  let const_key_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    1 AS k
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  k,
    #|  COUNT(*) AS n
    #|FROM
    #|  table_0
    #|GROUP BY
    #|  k
  assert_eq(compile_prql_ok(const_key_src), const_key_expected)

  // 4. B5: Pre-aggregate sort + take 5 + aggregate { count this } (empty live_cids -> dummy `1 AS _expr_0`, no leaked ORDER BY)
  let take_count_src =
    #|from employees
    #|sort -salary
    #|take 5
    #|aggregate { n = count this }
  let take_count_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    1 AS _expr_0
    #|  FROM
    #|    employees
    #|  ORDER BY
    #|    salary DESC
    #|  LIMIT 5
    #|)
    #|SELECT
    #|  COUNT(*) AS n
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(take_count_src), take_count_expected)

  // 5. Post-aggregate derive + filter splits CTE (instead of putting post-agg alias in HAVING)
  let post_agg_filter_src =
    #|from employees
    #|group dept_id (aggregate { total = sum salary })
    #|derive { doubled = total * 2 }
    #|filter doubled > 500000
  let post_agg_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    dept_id,
    #|    COALESCE(SUM(salary), 0) AS total,
    #|    COALESCE(SUM(salary), 0) * 2 AS doubled
    #|  FROM
    #|    employees
    #|  GROUP BY
    #|    dept_id
    #|)
    #|SELECT
    #|  dept_id,
    #|  total,
    #|  doubled
    #|FROM
    #|  table_0
    #|WHERE
    #|  doubled > 500000
  assert_eq(compile_prql_ok(post_agg_filter_src), post_agg_filter_expected)

  // 6. Multi-stage nested group/aggregate (both value-consuming and count-only)
  let nested_agg_src =
    #|from employees
    #|group dept_id (aggregate { dept_total = sum salary })
    #|aggregate { grand_total = sum dept_total, dept_count = count this }
  let nested_agg_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    COALESCE(SUM(salary), 0) AS dept_total
    #|  FROM
    #|    employees
    #|  GROUP BY
    #|    dept_id
    #|)
    #|SELECT
    #|  COALESCE(SUM(dept_total), 0) AS grand_total,
    #|  COUNT(*) AS dept_count
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(nested_agg_src), nested_agg_expected)

  let nested_count_only = compile_prql_ok(
    "from employees | group dept_id (aggregate { n = count this }) | aggregate { num_depts = count this }",
  )
  assert_true(nested_count_only.contains("1 AS _expr_0"))
  assert_true(nested_count_only.contains("GROUP BY\n    dept_id"))
  assert_true(nested_count_only.contains("COUNT(*) AS num_depts"))

  // 7. Full analytical pipeline: JOIN + WHERE + GROUP BY + HAVING + ORDER BY (B1 qualified!) + LIMIT
  let full_analytics_src =
    #|from e=employees
    #|join d=departments (e.dept_id == d.id)
    #|filter e.active
    #|group d.name (
    #|  aggregate {
    #|    headcount = count this,
    #|    total = sum e.salary,
    #|  }
    #|)
    #|filter total > 100000
    #|sort { -total, name }
    #|take 5
  let full_analytics_expected =
    #|SELECT
    #|  d.name,
    #|  COUNT(*) AS headcount,
    #|  COALESCE(SUM(e.salary), 0) AS total
    #|FROM
    #|  employees AS e
    #|  INNER JOIN departments AS d ON e.dept_id = d.id
    #|WHERE
    #|  e.active
    #|GROUP BY
    #|  d.name
    #|HAVING
    #|  COALESCE(SUM(e.salary), 0) > 100000
    #|ORDER BY
    #|  COALESCE(SUM(e.salary), 0) DESC,
    #|  d.name
    #|LIMIT 5
  assert_eq(compile_prql_ok(full_analytics_src), full_analytics_expected)

  // 8. Alias Capture protection in GROUP BY, HAVING, and aggregate ORDER BY
  let ac_group_src =
    #|from employees
    #|group dept_id (aggregate { total = sum salary })
    #|filter dept_id > 10
    #|sort -dept_id
    #|select { dept_id = total }
  let ac_group_expected =
    #|SELECT
    #|  COALESCE(SUM(salary), 0) AS dept_id
    #|FROM
    #|  employees
    #|GROUP BY
    #|  employees.dept_id
    #|HAVING
    #|  employees.dept_id > 10
    #|ORDER BY
    #|  employees.dept_id DESC
  assert_eq(compile_prql_ok(ac_group_src), ac_group_expected)

  // 9. Multiline string literal inside JOIN ON / HAVING inside a CTE stays uncorrupted
  let ml_join_having = compile_prql_ok(
    "from e=employees | join d=departments (e.dept_id == d.id && d.note == \"a\\nb\") | group d.name (aggregate { n = count this }) | filter n > 0 | take 5 | filter n > 1",
  )
  assert_true(ml_join_having.contains("'a\nb'"))
  assert_true(!ml_join_having.contains("'a\n  b'"))
}

///|
test "Commit 4 hand-constructed RQ IR: B5 GROUP BY int-literal CAST fallback, orphan agg, and B6 illegal aggregate contexts" {
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let t1 : @rq.TableDecl = {
    id: 1,
    name: Some("d"),
    relation: { kind: ExternRef(["d"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1), (Single(Some("x")), 2)],
    name: Some("e"),
  }
  let tref1 : @rq.TableRef = {
    id: 1,
    source: 1,
    columns: [(Wildcard, 3), (Single(Some("id")), 4)],
    name: Some("d"),
  }
  let base_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    { id: 3, name: None, origin: TableWildcard(1, 1), span: z, },
    { id: 4, name: Some("id"), origin: TableColumn(1, 1, "id"), span: z, },
    {
      id: 5,
      name: Some("s"),
      origin: Computed(
        {
          kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
          span: z,
        },
        Aggregated,
      ),
      span: z,
    },
    {
      id: 6,
      name: Some("nested"),
      origin: Computed(
        {
          kind: BuiltinCall("std.sum", [
            {
              kind: BuiltinCall("std.average", [
                { kind: ColumnRef(2), span: z, },
              ]),
              span: z,
            },
          ]),
          span: z,
        },
        Aggregated,
      ),
      span: z,
    },
    {
      id: 7,
      name: Some("rn"),
      origin: Computed(
        { kind: BuiltinCall("std.row_number", []), span: z, },
        Windowed,
      ),
      span: z,
    },
  ]

  // 1. B5: Orphan Compute(is_aggregation: true) followed by Select / Filter / non-agg Compute -> InvalidIr
  let agg_comp : @rq.Compute = {
    id: 5,
    expr: {
      kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
    window: None,
    is_aggregation: true,
    name: Some("s"),
    span: z,
  }
  let q_orphan_sel : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([From(tref0), Compute(agg_comp), Select([5])]),
      columns: [Single(Some("s"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_orphan_sel) is Err(e_orph1) else {
    fail("expected Err")
  }
  assert_eq(e_orph1.code, InvalidIr)

  let q_orphan_nonagg : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute(agg_comp),
        Filter({ kind: Literal(Bool(true)), span: z, }),
        Aggregate([1], [5]),
        Select([1, 5]),
      ]),
      columns: [Single(Some("id")), Single(Some("s"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_orphan_nonagg) is Err(e_orph2) else {
    fail("expected Err")
  }
  assert_eq(e_orph2.code, InvalidIr)

  // Mismatched Aggregate agg_cids -> InvalidIr
  let q_mismatch_agg : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([From(tref0), Aggregate([1], [5]), Select([1, 5])]),
      columns: [Single(Some("id")), Single(Some("s"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_mismatch_agg) is Err(e_mis) else {
    fail("expected Err")
  }
  assert_eq(e_mis.code, InvalidIr)

  // 2. B6: Aggregate in WHERE -> InvalidIr
  let sum_x_gt_0 : @rq.Expr = {
    kind: Binary(
      Gt,
      {
        kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
        span: z,
      },
      { kind: Literal(Int("0")), span: z, },
    ),
    span: z,
  }
  let q_agg_where : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([From(tref0), Filter(sum_x_gt_0), Select([1])]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_agg_where) is Err(e_w) else {
    fail("expected Err")
  }
  assert_eq(e_w.code, InvalidIr)

  // 3. B6: Aggregate in JOIN ON -> InvalidIr
  let q_agg_on : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0, t1],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Join(
          Inner,
          tref1,
          {
            kind: Binary(
              Eq,
              {
                kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
                span: z,
              },
              { kind: ColumnRef(4), span: z, },
            ),
            span: z,
          },
          z,
        ),
        Select([1, 4]),
      ]),
      columns: [Single(Some("id")), Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_agg_on) is Err(e_on) else { fail("expected Err") }
  assert_eq(e_on.code, InvalidIr)

  // 4. B6: Aggregate in non-aggregate SELECT/Compute -> InvalidIr
  let q_agg_nonagg_comp : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({ ..agg_comp, is_aggregation: false, }),
        Select([5]),
      ]),
      columns: [Single(Some("s"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_agg_nonagg_comp) is Err(e_nc) else {
    fail("expected Err")
  }
  assert_eq(e_nc.code, InvalidIr)

  // 5. B6: Nested aggregate `sum(average(x))` -> InvalidIr
  let q_nested_agg : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 6,
          expr: {
            kind: BuiltinCall("std.sum", [
              {
                kind: BuiltinCall("std.average", [
                  { kind: ColumnRef(2), span: z, },
                ]),
                span: z,
              },
            ]),
            span: z,
          },
          window: None,
          is_aggregation: true,
          name: Some("nested"),
          span: z,
        }),
        Aggregate([], [6]),
        Select([6]),
      ]),
      columns: [Single(Some("nested"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_nested_agg) is Err(e_nest) else {
    fail("expected Err")
  }
  assert_eq(e_nest.code, InvalidIr)

  // 6. B6: Aggregate inside Literal table -> InvalidIr
  let q_agg_lit : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: {
      kind: Literal(["c"], [[{ kind: BuiltinCall("std.count", []), span: z, }]]),
      columns: [Single(Some("c"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_agg_lit) is Err(e_lit) else {
    fail("expected Err")
  }
  assert_eq(e_lit.code, InvalidIr)

  // 7. B6 / Commit 5 B4: Window builtin in Compute(window: None) -> InvalidIr
  let q_win_builtin : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 7,
          expr: { kind: BuiltinCall("std.row_number", []), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("rn"),
          span: z,
        }),
        Select([7]),
      ]),
      columns: [Single(Some("rn"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_win_builtin) is Err(e_win) else {
    fail("expected Err")
  }
  assert_eq(e_win.code, InvalidIr)

  // 8. Stage-2 regression: intermediate open-wildcard Select on a multi-table join
  //    rejects transitive other-table compute chains AND other-table carried `order_by` with UnsupportedFeature.
  let mid_cols = base_cols.copy()
  mid_cols.push({
    id: 8,
    name: Some("a"),
    origin: Computed({ kind: ColumnRef(4), span: z, }, Derived),
    span: z,
  })
  mid_cols.push({
    id: 9,
    name: Some("b"),
    origin: Computed({ kind: ColumnRef(8), span: z, }, Derived),
    span: z,
  })
  let join_tr : @rq.Transform = Join(
    Inner,
    tref1,
    {
      kind: Binary(Eq, { kind: ColumnRef(1), span: z, }, {
        kind: ColumnRef(4),
        span: z,
      }),
      span: z,
    },
    z,
  )
  let q_mid_chain : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0, t1],
    columns: mid_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        join_tr,
        Compute({
          id: 8,
          expr: { kind: ColumnRef(4), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("a"),
          span: z,
        }),
        Compute({
          id: 9,
          expr: { kind: ColumnRef(8), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("b"),
          span: z,
        }),
        Select([0, 9]),
        Select([0, 9]),
      ]),
      columns: [Wildcard, Single(Some("b"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_mid_chain) is Err(e_mc) else {
    fail("expected Err")
  }
  assert_eq(e_mc.code, UnsupportedFeature)

  let q_mid_sort : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0, t1],
    columns: mid_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        join_tr,
        Sort([{ direction: Desc, column: 4, }]),
        Select([0]),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: z,
    },
  }
  guard @sql.compile_query(q_mid_sort) is Err(e_ms) else {
    fail("expected Err")
  }
  assert_eq(e_ms.code, UnsupportedFeature)
}

///|
fn assert_semantic_err(
  src : String,
  expected : @semantic.SemanticErrorCode,
) -> Unit raise {
  match @semantic.resolve(src) {
    Ok(_) =>
      fail(
        "expected SemanticErrorCode \{expected.as_str()}, but semantic.resolve succeeded",
      )
    Err(e) => assert_eq(e.code, expected)
  }
}

///|
test "Commit 4 regression: PRQL 0.13.14 std.count NULL-row counting semantics across Generic and SQLite" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. Exact repro query: LEFT JOIN + group + `count o.amount` + sort -> COUNT(*) AS n on Generic & SQLite
  let repro_src =
    #|from c=customers
    #|join side:left o=orders (c.id == o.customer_id && o.active == 1)
    #|group {c.id} (aggregate {n = count o.amount})
    #|sort id
  let repro_expected =
    #|SELECT
    #|  c.id,
    #|  COUNT(*) AS n
    #|FROM
    #|  customers AS c
    #|  LEFT JOIN orders AS o ON c.id = o.customer_id AND o.active = 1
    #|GROUP BY
    #|  c.id
    #|ORDER BY
    #|  c.id
  for opts in dialects {
    let sql_out = compile_prql_ok(repro_src, options=opts)
    assert_eq(sql_out, repro_expected)
    assert_true(sql_out.contains("COUNT(*) AS n"))
    assert_true(!sql_out.contains("COUNT(o.amount)"))
    assert_true(sql_out.contains("LEFT JOIN"))
    assert_true(sql_out.contains("GROUP BY"))
    assert_true(sql_out.contains("ORDER BY\n  c.id"))
  }

  // 2. Post-group filter `n >= 2` -> HAVING COUNT(*) >= 2 on Generic & SQLite
  let having_src =
    #|from c=customers
    #|join side:left o=orders (c.id == o.customer_id && o.active == 1)
    #|group {c.id} (aggregate {n = count o.amount})
    #|filter n >= 2
    #|sort id
  let having_expected =
    #|SELECT
    #|  c.id,
    #|  COUNT(*) AS n
    #|FROM
    #|  customers AS c
    #|  LEFT JOIN orders AS o ON c.id = o.customer_id AND o.active = 1
    #|GROUP BY
    #|  c.id
    #|HAVING
    #|  COUNT(*) >= 2
    #|ORDER BY
    #|  c.id
  for opts in dialects {
    let sql_out = compile_prql_ok(having_src, options=opts)
    assert_eq(sql_out, having_expected)
    assert_true(sql_out.contains("HAVING\n  COUNT(*) >= 2"))
    assert_true(!sql_out.contains("COUNT(o.amount)"))
  }

  // 3a. 0-arg `count this` and 1-arg `count o.amount` side-by-side
  let both_src =
    #|from c=customers
    #|join side:left o=orders (c.id == o.customer_id)
    #|group {c.id} (aggregate { n_all = count this, n_amt = count o.amount })
    #|sort id
  for opts in dialects {
    let sql_out = compile_prql_ok(both_src, options=opts)
    assert_true(sql_out.contains("COUNT(*) AS n_all"))
    assert_true(sql_out.contains("COUNT(*) AS n_amt"))
    assert_true(!sql_out.contains("COUNT(o.amount)"))
  }

  // 3b. Zero-row global count (`count this` + `count val`) emits direct COUNT(*) without spurious guard CTE
  let empty_global_src =
    #|from empty_tbl
    #|aggregate { n_all = count this, n_col = count val }
  let empty_global_expected =
    #|SELECT
    #|  COUNT(*) AS n_all,
    #|  COUNT(*) AS n_col
    #|FROM
    #|  empty_tbl
  for opts in dialects {
    assert_eq(
      compile_prql_ok(empty_global_src, options=opts),
      empty_global_expected,
    )
  }

  // 3c. 0-key global count followed by `filter` splits B4.1 CTE + outer WHERE (never bare HAVING)
  let global_filter_src =
    #|from employees
    #|aggregate { n = count bonus }
    #|filter n >= 2
  let global_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    COUNT(*) AS n
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  n
    #|FROM
    #|  table_0
    #|WHERE
    #|  n >= 2
  for opts in dialects {
    let sql_out = compile_prql_ok(global_filter_src, options=opts)
    assert_eq(sql_out, global_filter_expected)
    assert_true(!sql_out.contains("HAVING"))
    assert_true(!sql_out.contains("COUNT(bonus)"))
  }

  // 3d. `take 5 | aggregate { n = count bonus }` preserves CTE liveness for `bonus`
  let take_count_src =
    #|from employees
    #|take 5
    #|aggregate { n = count bonus }
  let take_count_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    bonus
    #|  FROM
    #|    employees
    #|  LIMIT 5
    #|)
    #|SELECT
    #|  COUNT(*) AS n
    #|FROM
    #|  table_0
  for opts in dialects {
    let sql_out = compile_prql_ok(take_count_src, options=opts)
    assert_eq(sql_out, take_count_expected)
  }

  // 4. SString `COUNT(DISTINCT ...)` and all other aggregates (`sum`/`average`/`min`/`max`/`any`/`every`/`stddev`) stay unaffected
  let other_aggs_gen_src =
    #|from employees
    #|aggregate {
    #|  n_distinct = s"COUNT(DISTINCT {dept_id})",
    #|  total = sum bonus,
    #|  avg_b = average bonus,
    #|  lo = min bonus,
    #|  hi = max bonus,
    #|  any_b = any (bonus > 0),
    #|  all_b = every (bonus > 0),
    #|  sd = stddev bonus,
    #|}
  let other_gen_sql = compile_prql_ok(other_aggs_gen_src, options=gen_opts)
  assert_true(other_gen_sql.contains("COUNT(DISTINCT dept_id) AS n_distinct"))
  assert_true(other_gen_sql.contains("COALESCE(SUM(bonus), 0) AS total"))
  assert_true(other_gen_sql.contains("AVG(bonus) AS avg_b"))
  assert_true(other_gen_sql.contains("MIN(bonus) AS lo"))
  assert_true(other_gen_sql.contains("MAX(bonus) AS hi"))
  assert_true(other_gen_sql.contains("BOOL_OR(bonus > 0) AS any_b"))
  assert_true(other_gen_sql.contains("BOOL_AND(bonus > 0) AS all_b"))
  assert_true(other_gen_sql.contains("STDDEV(bonus) AS sd"))

  let other_aggs_sq_src =
    #|from employees
    #|aggregate {
    #|  n_distinct = s"COUNT(DISTINCT {dept_id})",
    #|  total = sum bonus,
    #|  avg_b = average bonus,
    #|  lo = min bonus,
    #|  hi = max bonus,
    #|  any_b = any (bonus > 0),
    #|  all_b = every (bonus > 0),
    #|}
  let other_sq_sql = compile_prql_ok(other_aggs_sq_src, options=sq_opts)
  assert_true(other_sq_sql.contains("COUNT(DISTINCT dept_id) AS n_distinct"))
  assert_true(other_sq_sql.contains("COALESCE(SUM(bonus), 0) AS total"))
  assert_true(other_sq_sql.contains("AVG(bonus) AS avg_b"))
  assert_true(other_sq_sql.contains("MIN(bonus) AS lo"))
  assert_true(other_sq_sql.contains("MAX(bonus) AS hi"))
  assert_true(other_sq_sql.contains("MAX((bonus > 0) <> 0) AS any_b"))
  assert_true(other_sq_sql.contains("MIN((bonus > 0) <> 0) AS all_b"))
  let _ = compile_prql_err(
    "from employees | aggregate { sd = stddev bonus }",
    UnsupportedFeature,
    options=sq_opts,
  )

  // 5a. Semantic argument diagnostics remain intact
  assert_semantic_err(
    "from [{ id = 1 }] | aggregate { n = count nonexistent }",
    UndefinedIdent,
  )
  assert_semantic_err(
    "from employees | select { id } | aggregate { n = count nonexistent }",
    UndefinedIdent,
  )
  assert_semantic_err(
    "from employees | aggregate { n = count nope.x }",
    UndefinedIdent,
  )
  assert_semantic_err(
    "from c=customers | join side:left o=orders (c.id == o.customer_id) | group {c.id} (aggregate { n = count amount })",
    AmbiguousColumn,
  )
  assert_semantic_err(
    "from employees | aggregate { n = count a b }",
    InvalidArity,
  )
  assert_semantic_err(
    "from employees | aggregate { n = count (sum salary) }",
    NestedAggregation,
  )

  // 5b. Fail-closed dialect argument check on SQLite (`~=` rejected inside `count (...)` on SQLite default profile, allowed on Generic)
  let _ = compile_prql_err(
    "from employees | aggregate { n = count (name ~= \"^a\") }",
    UnsupportedFeature,
    options=sq_opts,
  )
  assert_eq(
    compile_prql_ok(
      "from employees | aggregate { n = count (name ~= \"^a\") }",
      options=gen_opts,
    ),
    "SELECT\n  COUNT(*) AS n\nFROM\n  employees",
  )

  // 5c. Hand-constructed RQ validation for `std.count`: nested agg, out-of-range `cid`, and 2-arg arity -> InvalidIr
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1), (Single(Some("x")), 2)],
    name: Some("e"),
  }
  let mk_count_rq = fn(count_args : Array[@rq.Expr]) -> @rq.Query {
    let expr : @rq.Expr = {
      kind: BuiltinCall("std.count", count_args),
      span: z,
    }
    let cols : Array[@rq.ColumnMeta] = [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 3, name: Some("n"), origin: Computed(expr, Aggregated), span: z, },
    ]
    {
      def: @rq.QueryDef::empty(),
      tables: [t0],
      columns: cols,
      relation: {
        kind: Pipeline([
          From(tref0),
          Compute({
            id: 3,
            expr,
            window: None,
            is_aggregation: true,
            name: Some("n"),
            span: z,
          }),
          Aggregate([], [3]),
          Select([3]),
        ]),
        columns: [Single(Some("n"))],
        span: z,
      },
    }
  }
  let q_count_nested = mk_count_rq([
    {
      kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
  ])
  let q_count_oob = mk_count_rq([{ kind: ColumnRef(999), span: z, }])
  let q_count_arity = mk_count_rq([
    { kind: ColumnRef(1), span: z, },
    { kind: ColumnRef(2), span: z, },
  ])
  for opts in dialects {
    guard @sql.compile_query(q_count_nested, options=opts) is Err(e1) else {
      fail("expected Err for nested std.count([std.sum([c])])")
    }
    assert_eq(e1.code, InvalidIr)
    guard @sql.compile_query(q_count_oob, options=opts) is Err(e2) else {
      fail("expected Err for out-of-range std.count([ColumnRef(999)])")
    }
    assert_eq(e2.code, InvalidIr)
    guard @sql.compile_query(q_count_arity, options=opts) is Err(e3) else {
      fail("expected Err for 2-arg std.count")
    }
    assert_eq(e3.code, InvalidIr)
  }

  // 5d. Tight `max_output_bytes` with long expressions in `count (...)` must NOT falsely trigger `OutputTooLarge`
  //     (a) Single long expression whose rendered argument would exceed `max_output_bytes: 50`, while `COUNT(*)` fits
  let single_tight_gen : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 50, },
  }
  let single_tight_sq : @sql.CompileOptions = {
    ..sq_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 50, },
  }
  let long_single_src =
    #|from employees
    #|aggregate { n = count (salary + bonus + commission + allowance + overtime + stipend) }
  for opts in [single_tight_gen, single_tight_sq] {
    assert_eq(
      compile_prql_ok(long_single_src, options=opts),
      "SELECT\n  COUNT(*) AS n\nFROM\n  employees",
    )
  }

  //     (b) Multiple `count (...)` calls whose discarded arguments total > fast_cap (256 * 2 + 4096 = 4608 bytes)
  //         while actual output SQL is < 256 bytes: verifies `estimated_bytes` restoration avoids dead-byte overflow
  let long_lit = String::make(1000, 'a')
  let multi_long_src = "from employees | aggregate {\n" +
    "  n0 = count \"" +
    long_lit +
    "\",\n" +
    "  n1 = count \"" +
    long_lit +
    "\",\n" +
    "  n2 = count \"" +
    long_lit +
    "\",\n" +
    "  n3 = count \"" +
    long_lit +
    "\",\n" +
    "  n4 = count \"" +
    long_lit +
    "\",\n" +
    "  n5 = count \"" +
    long_lit +
    "\",\n" +
    "}"
  let multi_tight_gen : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 256, },
  }
  let multi_tight_sq : @sql.CompileOptions = {
    ..sq_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 256, },
  }
  for opts in [multi_tight_gen, multi_tight_sq] {
    let sql_out = compile_prql_ok(multi_long_src, options=opts)
    assert_true(sql_out.contains("COUNT(*) AS n0"))
    assert_true(sql_out.contains("COUNT(*) AS n5"))
  }

  //     (c) `remaining_nodes` budget is NOT restored across `count (...)`, blocking DAG expansion bombs
  //         even when `max_output_bytes` is huge and each single `count` fits within the node cap
  let mut dag12 : @rq.Expr = { kind: ColumnRef(2), span: z, }
  for _ in 0..<12 {
    dag12 = { kind: Binary(Add, dag12, dag12), span: z, }
  }
  let dag_expr : @rq.Expr = {
    kind: BuiltinCall("std.count", [dag12]),
    span: z,
  }
  let dag_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    {
      id: 3,
      name: Some("n0"),
      origin: Computed(dag_expr, Aggregated),
      span: z,
    },
    {
      id: 4,
      name: Some("n1"),
      origin: Computed(dag_expr, Aggregated),
      span: z,
    },
    {
      id: 5,
      name: Some("n2"),
      origin: Computed(dag_expr, Aggregated),
      span: z,
    },
    {
      id: 6,
      name: Some("n3"),
      origin: Computed(dag_expr, Aggregated),
      span: z,
    },
    {
      id: 7,
      name: Some("n4"),
      origin: Computed(dag_expr, Aggregated),
      span: z,
    },
  ]
  let q_dag_bomb : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: dag_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 3,
          expr: dag_expr,
          window: None,
          is_aggregation: true,
          name: Some("n0"),
          span: z,
        }),
        Compute({
          id: 4,
          expr: dag_expr,
          window: None,
          is_aggregation: true,
          name: Some("n1"),
          span: z,
        }),
        Compute({
          id: 5,
          expr: dag_expr,
          window: None,
          is_aggregation: true,
          name: Some("n2"),
          span: z,
        }),
        Compute({
          id: 6,
          expr: dag_expr,
          window: None,
          is_aggregation: true,
          name: Some("n3"),
          span: z,
        }),
        Compute({
          id: 7,
          expr: dag_expr,
          window: None,
          is_aggregation: true,
          name: Some("n4"),
          span: z,
        }),
        Aggregate([], [3, 4, 5, 6, 7]),
        Select([3, 4, 5, 6, 7]),
      ]),
      columns: [
        Single(Some("n0")),
        Single(Some("n1")),
        Single(Some("n2")),
        Single(Some("n3")),
        Single(Some("n4")),
      ],
      span: z,
    },
  }
  let huge_bytes_opts : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 100_000_000, },
  }
  guard @sql.compile_query(q_dag_bomb, options=huge_bytes_opts) is Err(e_dag) else {
    fail("expected OutputTooLarge for DAG bomb across std.count arguments")
  }
  assert_eq(e_dag.code, OutputTooLarge)
  assert_true(e_dag.message.contains("inline node budget"))
}

///|
test "Commit 5: window functions, OVER frames, default vs ROWS/RANGE, and promoted aggregates across Generic & SQLite" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. Default frame (omits frame clause), multi-partition, multi-sort, and all 7 window builtins
  let all7_src =
    #|from employees
    #|window partition:{dept, team} sort:{-salary, id} (
    #|  derive {
    #|    rn = row_number this,
    #|    rk = rank this,
    #|    drk = rank_dense this,
    #|    prev1 = lag salary,
    #|    prev2 = lag 2 salary,
    #|    prev0 = lag 0 salary,
    #|    next1 = lead salary,
    #|    next2 = lead 2 salary,
    #|    fst = first salary,
    #|    lst = last salary,
    #|  }
    #|)
    #|select { id, dept, rn, rk, drk, prev1, prev2, prev0, next1, next2, fst, lst }
  let all7_expected =
    #|SELECT
    #|  id,
    #|  dept,
    #|  ROW_NUMBER() OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS rn,
    #|  RANK() OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS rk,
    #|  DENSE_RANK() OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS drk,
    #|  LAG(salary, 1) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS prev1,
    #|  LAG(salary, 2) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS prev2,
    #|  LAG(salary, 0) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS prev0,
    #|  LEAD(salary, 1) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS next1,
    #|  LEAD(salary, 2) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS next2,
    #|  FIRST_VALUE(salary) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS fst,
    #|  LAST_VALUE(salary) OVER (PARTITION BY dept, team ORDER BY salary DESC, id) AS lst
    #|FROM
    #|  employees
  for opts in dialects {
    assert_eq(compile_prql_ok(all7_src, options=opts), all7_expected)
  }

  // 2. Explicit frames: rows:..0, rows:-2..0, rows:.., rows:1..2, rows:-2..-1, expanding:true/false, rolling:3/1, range:..0, range:.., range:0..0, range:-10..10
  let frames_src =
    #|from sales
    #|window sort:seq rows:..0 (derive { r_unb_cur = sum amt })
    #|window sort:seq rows:-2..0 (derive { r_2p_cur = sum amt })
    #|window sort:seq rows:.. (derive { r_all = sum amt })
    #|window sort:seq rows:1..2 (derive { r_1f_2f = sum amt })
    #|window sort:seq rows:-2..-1 (derive { r_2p_1p = sum amt })
    #|window sort:seq expanding:true (derive { exp_sum = sum amt })
    #|window sort:seq expanding:false (derive { def_sum = sum amt })
    #|window sort:seq rolling:3 (derive { roll3 = average amt })
    #|window sort:seq rolling:1 (derive { roll1 = min amt })
    #|window sort:{seq, id} range:..0 (derive { rg_unb_cur = sum amt })
    #|window sort:{seq, id} range:.. (derive { rg_all = last amt })
    #|window sort:{seq, id} range:0..0 (derive { rg_cur = max amt })
    #|window sort:seq range:-10..10 (derive { rg_10 = sum amt })
    #|select { seq, r_unb_cur, r_2p_cur, r_all, r_1f_2f, r_2p_1p, exp_sum, def_sum, roll3, roll1, rg_unb_cur, rg_all, rg_cur, rg_10 }
  for opts in dialects {
    let out = compile_prql_ok(frames_src, options=opts)
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS r_unb_cur",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) AS r_2p_cur",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS r_all",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS r_1f_2f",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING) AS r_2p_1p",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS exp_sum",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS def_sum",
      ),
    )
    assert_true(
      out.contains(
        "AVG(amt) OVER (ORDER BY seq ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) AS roll3",
      ),
    )
    assert_true(
      out.contains(
        "MIN(amt) OVER (ORDER BY seq ROWS BETWEEN CURRENT ROW AND CURRENT ROW) AS roll1",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq, id RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rg_unb_cur",
      ),
    )
    assert_true(
      out.contains("LAST_VALUE(amt) OVER (ORDER BY seq, id) AS rg_all"),
    )
    // Opt-in `first_last_explicit_frames` extension preserves explicit frames on `first`/`last`.
    let q_ext = match
      @semantic.resolve_with_options(frames_src, {
        ..@semantic.ResolveOptions::default(),
        policy: {
          ..@semantic.SemanticPolicy::default(),
          first_last_explicit_frames: true,
        },
      }) {
      Ok(q) => q
      Err(e) => fail("unexpected resolve error: \{e.message}")
    }
    let ext_out = match @sql.compile_query(q_ext, options=opts) {
      Ok(s) => s
      Err(e) => fail("unexpected compile error: \{e.message}")
    }
    assert_true(
      ext_out.contains(
        "LAST_VALUE(amt) OVER (ORDER BY seq, id RANGE BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS rg_all",
      ),
    )
    assert_true(
      out.contains(
        "MAX(amt) OVER (ORDER BY seq, id RANGE BETWEEN CURRENT ROW AND CURRENT ROW) AS rg_cur",
      ),
    )
    assert_true(
      out.contains(
        "SUM(amt) OVER (ORDER BY seq RANGE BETWEEN 10 PRECEDING AND 10 FOLLOWING) AS rg_10",
      ),
    )
  }

  // 3. Bare `OVER ()` (no partition, no sort, no frame) + `group` promoted window + tied-sort whole partition vs explicit running ROWS
  assert_eq(
    compile_prql_ok(
      "from e | derive { tot = sum salary, n = count this } | select { id, tot, n }",
    ),
    "SELECT\n  id,\n  SUM(salary) OVER () AS tot,\n  COUNT(*) OVER () AS n\nFROM\n  e",
  )
  assert_eq(
    compile_prql_ok(
      "from e | group dept (derive { dept_tot = sum salary }) | select { id, dept, dept_tot }",
    ),
    "SELECT\n  id,\n  dept,\n  SUM(salary) OVER (PARTITION BY dept) AS dept_tot\nFROM\n  e",
  )
  let ties_src =
    #|from scores
    #|window sort:val (derive { rk = rank this, drk = rank_dense this, whole_sum = sum val })
    #|window sort:val rows:..0 (derive { rows_run = sum val })
    #|select { id, val, rk, drk, whole_sum, rows_run }
  let ties_expected =
    #|SELECT
    #|  id,
    #|  val,
    #|  RANK() OVER (ORDER BY val) AS rk,
    #|  DENSE_RANK() OVER (ORDER BY val) AS drk,
    #|  SUM(val) OVER (ORDER BY val ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS whole_sum,
    #|  SUM(val) OVER (ORDER BY val ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rows_run
    #|FROM
    #|  scores
  for opts in dialects {
    assert_eq(compile_prql_ok(ties_src, options=opts), ties_expected)
  }

  // 4. Promoted aggregates: `count col` (b5836c3 semantics + saved_bytes + SQLite fail-closed), `any`/`every`, `stddev`
  let promo_gen_src =
    #|from employees
    #|window partition:dept (
    #|  derive {
    #|    c0 = count this,
    #|    c1 = count bonus,
    #|    s = sum salary,
    #|    a = average salary,
    #|    lo = min salary,
    #|    hi = max salary,
    #|    any_hi = any (salary > 100),
    #|    all_hi = every (salary > 100),
    #|    sd = stddev salary,
    #|  }
    #|)
    #|select { id, c0, c1, s, a, lo, hi, any_hi, all_hi, sd }
  let promo_gen_sql = compile_prql_ok(promo_gen_src, options=gen_opts)
  assert_true(promo_gen_sql.contains("COUNT(*) OVER (PARTITION BY dept) AS c0"))
  assert_true(promo_gen_sql.contains("COUNT(*) OVER (PARTITION BY dept) AS c1"))
  assert_true(!promo_gen_sql.contains("COUNT(bonus)"))
  assert_true(
    promo_gen_sql.contains(
      "BOOL_OR(salary > 100) OVER (PARTITION BY dept) AS any_hi",
    ),
  )
  assert_true(
    promo_gen_sql.contains(
      "BOOL_AND(salary > 100) OVER (PARTITION BY dept) AS all_hi",
    ),
  )
  assert_true(
    promo_gen_sql.contains("STDDEV(salary) OVER (PARTITION BY dept) AS sd"),
  )

  let promo_sq_src =
    #|from employees
    #|window partition:dept (
    #|  derive {
    #|    c0 = count this,
    #|    c1 = count bonus,
    #|    any_hi = any (salary > 100),
    #|    all_hi = every (salary > 100),
    #|  }
    #|)
    #|select { id, c0, c1, any_hi, all_hi }
  let promo_sq_sql = compile_prql_ok(promo_sq_src, options=sq_opts)
  assert_true(promo_sq_sql.contains("COUNT(*) OVER (PARTITION BY dept) AS c0"))
  assert_true(promo_sq_sql.contains("COUNT(*) OVER (PARTITION BY dept) AS c1"))
  assert_true(
    promo_sq_sql.contains(
      "MAX((salary > 100) <> 0) OVER (PARTITION BY dept) AS any_hi",
    ),
  )
  assert_true(
    promo_sq_sql.contains(
      "MIN((salary > 100) <> 0) OVER (PARTITION BY dept) AS all_hi",
    ),
  )
  // SQLite rejects `stddev` as window; also fail-closed on dialect-unsupported `count` arg in window
  let _ = compile_prql_err(
    "from e | window partition:dept (derive { sd = stddev salary }) | select { sd }",
    UnsupportedFeature,
    options=sq_opts,
  )
  let _ = compile_prql_err(
    "from e | window partition:dept (derive { c = count (name ~= \"^a\") }) | select { c }",
    UnsupportedFeature,
    options=sq_opts,
  )
  assert_eq(
    compile_prql_ok(
      "from e | window partition:dept (derive { c = count (name ~= \"^a\") }) | select { c }",
      options=gen_opts,
    ),
    "SELECT\n  COUNT(*) OVER (PARTITION BY dept) AS c\nFROM\n  e",
  )

  // Window `count` restores `estimated_bytes` under tight `max_output_bytes` (b5836c3 parity)
  let long_lit = String::make(1000, 'a')
  let multi_win_count = "from e | window partition:dept (derive {\n" +
    "  n0 = count \"" +
    long_lit +
    "\",\n" +
    "  n1 = count \"" +
    long_lit +
    "\",\n" +
    "  n2 = count \"" +
    long_lit +
    "\",\n" +
    "  n3 = count \"" +
    long_lit +
    "\",\n" +
    "  n4 = count \"" +
    long_lit +
    "\",\n" +
    "  n5 = count \"" +
    long_lit +
    "\",\n" +
    "}) | select { n0, n1, n2, n3, n4, n5 }"
  let tight_sq : @sql.CompileOptions = {
    ..sq_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 512, },
  }
  let tight_out = compile_prql_ok(multi_win_count, options=tight_sq)
  assert_true(tight_out.contains("COUNT(*) OVER (PARTITION BY dept) AS n0"))
  assert_true(tight_out.contains("COUNT(*) OVER (PARTITION BY dept) AS n5"))
}

///|
test "Commit 5: window Anchor CTE splitting (B1 filter, Rec 1 scalar inline, Rec 2 reuse, nested windows, JOIN/GROUP/Take)" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. B1: Filter referencing window column splits CTE
  let f_ref_src =
    #|from employees
    #|window partition:dept sort:{-salary, id} (derive { r = row_number this })
    #|filter r <= 2
    #|filter salary > 50
    #|select { dept, name, salary, r }
  let f_ref_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    dept,
    #|    name,
    #|    salary,
    #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS r
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  dept,
    #|  name,
    #|  salary,
    #|  r
    #|FROM
    #|  table_0
    #|WHERE
    #|  r <= 2
    #|  AND salary > 50
  for opts in dialects {
    assert_eq(compile_prql_ok(f_ref_src, options=opts), f_ref_expected)
  }

  // 2. B1 CRITICAL: Filter NOT referencing window column STILL MUST split CTE (WHERE must not run before OVER)
  let f_nonref_src =
    #|from employees
    #|window sort:id (derive { s = sum salary })
    #|filter salary > 100
    #|select { id, s }
  let f_nonref_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    SUM(salary) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS s,
    #|    salary
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  s
    #|FROM
    #|  table_0
    #|WHERE
    #|  salary > 100
  for opts in dialects {
    assert_eq(compile_prql_ok(f_nonref_src, options=opts), f_nonref_expected)
  }

  // 3. Rec 1: Pure scalar `stage_computes` & expression partition/sort inline in same layer (no extra CTE)
  let rec1_closed = compile_prql_ok(
    "from e | derive { net = salary - tax } | window partition:(dept + 1) sort:net (derive { r = sum net }) | select { id, r }",
  )
  assert_true(!rec1_closed.contains("WITH "))
  assert_true(
    rec1_closed.contains(
      "SUM(salary - tax) OVER (PARTITION BY dept + 1 ORDER BY salary - tax ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS r",
    ),
  )
  let rec1_open = compile_prql_ok(
    "from e | window partition:(dept + 1) sort:(salary * 2) (derive { r = row_number this })",
  )
  assert_true(!rec1_open.contains("WITH "))
  assert_true(
    rec1_open.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept + 1 ORDER BY salary * 2) AS r",
    ),
  )

  // 4. Rec 2: Anonymous compound windows stay in same layer; closed reference to named window or window-dependent compute splits CTE
  let rec2_anon = compile_prql_ok(
    "from e | window sort:id (derive { diff = salary - (lag 1 salary), combo = (sum salary) - (lag 1 salary) }) | select { id, diff, combo }",
  )
  assert_true(!rec2_anon.contains("WITH "))
  assert_true(
    rec2_anon.contains("salary - LAG(salary, 1) OVER (ORDER BY id) AS diff"),
  )
  assert_true(
    rec2_anon.contains(
      "SUM(salary) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) - LAG(salary, 1) OVER (ORDER BY id) AS combo",
    ),
  )

  let rec2_named_closed = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | derive { r2 = r + r } | select { id, r, r2 }",
  )
  let rec2_named_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    ROW_NUMBER() OVER (ORDER BY id) AS r
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  id,
    #|  r,
    #|  r + r AS r2
    #|FROM
    #|  table_0
  assert_eq(rec2_named_closed, rec2_named_expected)

  let rec2_dep_closed = compile_prql_ok(
    "from e | window sort:id (derive { diff = salary - (lag 1 salary) }) | derive { diff2 = diff * 2 } | select { id, diff, diff2 }",
  )
  assert_true(rec2_dep_closed.has_prefix("WITH table_0 AS ("))
  assert_true(rec2_dep_closed.contains("diff * 2 AS diff2"))

  // Open `*` referencing named window splits CTE once to avoid duplicate window evaluation
  let rec2_open = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | derive { r2 = r + r }",
  )
  let rec2_open_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    *,
    #|    ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  *,
    #|  _mp_expr_0 AS r,
    #|  _mp_expr_0 + _mp_expr_0 AS r2
    #|FROM
    #|  table_0
  assert_eq(rec2_open, rec2_open_expected)

  // 5. Nested windows (named -> window, anonymous `sum (lag 1 salary)`, and window sort/partition depending on window)
  let nested1 = compile_prql_ok(
    "from e | window sort:id (derive { s = sum salary }) | window sort:id (derive { prev_s = lag 1 s }) | select { id, s, prev_s }",
  )
  let nested1_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    SUM(salary) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS s
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  id,
    #|  s,
    #|  LAG(s, 1) OVER (ORDER BY id) AS prev_s
    #|FROM
    #|  table_0
  assert_eq(nested1, nested1_expected)

  let nested2 = compile_prql_ok(
    "from e | window sort:id (derive { x = sum (lag 1 salary) }) | select { id, x }",
  )
  assert_true(nested2.has_prefix("WITH table_0 AS ("))
  assert_true(nested2.contains("LAG(salary, 1) OVER (ORDER BY id) AS _expr_0"))
  assert_true(
    nested2.contains(
      "SUM(_expr_0) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS x",
    ),
  )

  let nested3 = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | window sort:-r (derive { r2 = sum salary }) | select { id, r, r2 }",
  )
  assert_true(nested3.has_prefix("WITH table_0 AS ("))
  assert_true(
    nested3.contains(
      "SUM(salary) OVER (ORDER BY r DESC ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS r2",
    ),
  )

  // 6. Window + Aggregate (both directions), Window + JOIN (both directions), Window + Take, Window in ORDER BY
  let agg_then_win = compile_prql_ok(
    "from e | group dept (aggregate { tot = sum salary }) | sort -tot | derive { rk = rank this }",
  )
  let agg_then_win_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    dept,
    #|    COALESCE(SUM(salary), 0) AS tot
    #|  FROM
    #|    e
    #|  GROUP BY
    #|    dept
    #|)
    #|SELECT
    #|  dept,
    #|  tot,
    #|  RANK() OVER (ORDER BY tot DESC) AS rk
    #|FROM
    #|  table_0
    #|ORDER BY
    #|  tot DESC
  assert_eq(agg_then_win, agg_then_win_expected)

  let win_then_agg = compile_prql_ok(
    "from e | window partition:dept sort:id (derive { diff = salary - (lag 1 salary) }) | group dept (aggregate { avg_diff = average diff })",
  )
  assert_true(win_then_agg.has_prefix("WITH table_0 AS ("))
  assert_true(win_then_agg.contains("AVG(diff) AS avg_diff"))
  assert_true(win_then_agg.contains("GROUP BY\n  dept"))

  let join_then_win = compile_prql_ok(
    "from e=employees | join d=depts (e.dept_id == d.id) | window partition:d.name sort:-e.salary (derive { rk = rank this }) | select { d.name, e.salary, rk }",
  )
  assert_true(!join_then_win.contains("WITH "))
  assert_true(
    join_then_win.contains(
      "RANK() OVER (PARTITION BY d.name ORDER BY e.salary DESC) AS rk",
    ),
  )

  let win_then_join = compile_prql_ok(
    "from e=employees | window sort:e.id (derive { r = row_number this }) | join side:right d=depts (e.dept_id == d.id) | select { d.name, r }",
  )
  assert_true(win_then_join.has_prefix("WITH table_0 AS ("))
  assert_true(win_then_join.contains("RIGHT JOIN depts AS d"))

  let win_then_take = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | sort -salary | take 5 | select { id, r }",
  )
  assert_true(!win_then_take.contains("WITH "))
  assert_true(win_then_take.contains("ORDER BY\n  salary DESC\nLIMIT 5"))

  let take_then_win = compile_prql_ok(
    "from e | sort -salary | take 5 | window sort:id (derive { r = row_number this }) | select { id, r }",
  )
  assert_true(take_then_win.has_prefix("WITH table_0 AS ("))
  assert_true(take_then_win.contains("LIMIT 5"))

  // Window in ORDER BY when not selected in SELECT
  let win_order_only = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | sort -r | select { name }",
  )
  assert_eq(
    win_order_only, "SELECT\n  name\nFROM\n  e\nORDER BY\n  ROW_NUMBER() OVER (ORDER BY id) DESC",
  )

  // Anonymous window inside `window (filter ...)` with closed `select`
  let anon_win_filter_closed = compile_prql_ok(
    "from e | window partition:dept sort:{-salary, id} (filter (row_number this) <= 2) | select { dept, name, salary }",
  )
  let anon_win_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    dept,
    #|    name,
    #|    salary,
    #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS _expr_0
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  dept,
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|WHERE
    #|  _expr_0 <= 2
  assert_eq(anon_win_filter_closed, anon_win_filter_expected)
}

///|
test "Commit 5: B3 open-wildcard window CTE boundaries (sound unknown-schema rejection, closed literal/select ok, cross-let anti-leak)" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. Single-SELECT open `*` window requiring NO CTE split still succeeds directly
  let ok_open_single = compile_prql_ok(
    "from employees | window partition:dept sort:{-salary, id} (derive { r = row_number this })",
  )
  assert_eq(
    ok_open_single, "SELECT\n  *,\n  ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS r\nFROM\n  employees",
  )

  // 2a. Case C: single-wildcard open-`*` window CTE splits now compile cleanly across Generic/SQLite
  //     (preserving column order, downgrading base-column collisions and non-final columns to `_expr_k`,
  //      and deduplicating outer `SELECT *`).
  let open_cte_supported : Array[String] = [
    "from employees | window partition:dept sort:{-salary, id} (derive { r = row_number this }) | filter r <= 2",
    "from employees | window sort:id (derive { r = row_number this }) | filter r <= 1",
    "from employees | window sort:id (derive { r = row_number this }) | filter id <= 1",
    "from employees | window sort:id (derive { diff = salary - (lag 1 salary) }) | filter diff > 0",
    "from employees | window sort:id (derive { s = sum salary }) | window sort:id (derive { prev_s = lag 1 s })",
    "from employees | window sort:id (derive { r = row_number this }) | filter r <= 5 | window sort:id (derive { s = sum salary }) | filter s > 100",
    "from e=employees | join d=depts (e.dept_id == d.id) | window partition:e.dept_id sort:e.id (derive { r = sum d.budget }) | filter r > 0 | select { e.*, r }",
    "from employees | window sort:id (filter (row_number this) <= 2)", "from employees | window sort:id (derive { nested = sum (lag 1 salary) })",
    "from employees | window sort:id (derive { r = row_number this }) | filter r <= 2 | select !{r}",
    "from employees | window sort:id (derive { r = row_number this }) | filter r <= 2 | derive { r = r * 10 }",
    "from employees | derive { a = salary * 2 } | window sort:id (derive { r = row_number this }) | filter r <= 2",
    "from employees | window sort:id (derive { r = row_number this }) | filter r <= 2 | select { r, employees.* }",
    "from e=employees | window sort:e.id (derive { r = row_number this }) | join d=departments (e.dept_id == d.id) | select { e.*, d.dept_name, r }",
    "from e=employees | window sort:e.id (derive { r = row_number this }) | join d=departments (e.dept_id == d.id) | select { e.*, r, d.dept_name }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | derive { copy = r } | filter id > 0",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | derive { copy = r }",
    "from employees | window sort:id (derive { r = row_number this }) | sort { r }",
    "let ranked = (from employees | window sort:id (derive { r = row_number this }) | filter r <= 5)\nfrom ranked | window sort:id (derive { s = row_number this }) | filter s <= 2 | select !{r}",
    "let ranked = (from employees | window sort:id (derive { r = row_number this }) | filter r <= 5)\nfrom ranked | select !{r}",
    "let ranked = (from employees | window sort:id (derive { r = row_number this }))\nfrom ranked | filter r <= 2",
    "let ranked = (from employees | window sort:id (derive { r = row_number this }))\nfrom ranked | filter id <= 2",
  ]
  for opts in dialects {
    for src in open_cte_supported {
      let sql = compile_prql_ok(src, options=opts)
      assert_true(sql.contains("WITH table_0 AS ("))
    }
  }
  // 2b. Double-wildcard cross-CTE, multi-table unmaterialized other-table column refs,
  //     and right-side open-wildcard `join` TableDecls remain explicitly rejected.
  let open_cte_rejected : Array[String] = [
    "from e=employees | join d=depts (e.dept_id == d.id) | window partition:e.dept_id sort:e.id (derive { r = sum d.budget }) | filter r > 0",
    "from e=employees | join d=depts (e.dept_id == d.id) | window partition:e.dept_id sort:e.id (derive { r = sum d.budget }) | filter d.budget > 0 | select { e.*, r }",
    "let ranked = (from employees | window sort:id (derive { r = row_number this }))\nfrom d=departments | join r=ranked (d.id == r.id) | select { d.name, r.r }",
    "let d_extra = (from departments | derive { tag = \"x\" })\nfrom e=employees | join r=d_extra (e.dept_id == r.id) | select !{r.tag}",
  ]
  for opts in dialects {
    for src in open_cte_rejected {
      let _ = compile_prql_err(src, UnsupportedFeature, options=opts)
    }
  }
  for opts in dialects {
    let _ = compile_prql_err(
      "from employees | window sort:id (derive { salary = sum salary }) | filter salary > 100",
      SchemaRequiredForOverwrite,
      options=opts,
    )
  }

  // 3. Closed-schema equivalents (explicit `select`, inline literal table, closed consumer of `let`)
  //    all compile cleanly without `*` in window CTEs.
  let closed_shadow = compile_prql_ok(
    "from employees | window sort:id (derive { salary = sum salary }) | filter salary > 100 | select { id, salary }",
  )
  assert_true(
    closed_shadow.contains(
      "SUM(salary) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS salary",
    ),
  )
  assert_true(closed_shadow.contains("WHERE\n  salary > 100"))
  assert_true(!closed_shadow.contains("*"))

  // Closed inline literal table (known schema, no wildcard) with shadowed `r` works cleanly!
  let lit_win = compile_prql_ok(
    "from [{id = 1, r = 99}, {id = 2, r = 0}] | window sort:id (derive { r = row_number this }) | filter r <= 1",
    options=sq_opts,
  )
  assert_true(lit_win.contains("ROW_NUMBER() OVER (ORDER BY id) AS r"))
  assert_true(lit_win.contains("WHERE\n  r <= 1"))
  assert_true(!lit_win.contains("*"))

  // Closed consumer of open-`*` `let` with window + filter inlines cleanly into a closed CTE
  let let_closed_win = compile_prql_ok(
    "let ranked = (from employees | window sort:id (derive { r = row_number this }) | filter r <= 5)\nfrom ranked | select { id, r }",
    options=sq_opts,
  )
  let let_closed_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    ROW_NUMBER() OVER (ORDER BY id) AS r
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  r
    #|FROM
    #|  table_0
    #|WHERE
    #|  r <= 5
  assert_eq(let_closed_win, let_closed_expected)

  // No-filter `let` with window or plain derive + `select !{r}` inlines and drops `r` cleanly (ZERO leak!)
  let let_drop_win = compile_prql_ok(
    "let ranked = (from employees | window sort:id (derive { r = row_number this }))\nfrom ranked | select !{r}",
    options=sq_opts,
  )
  assert_eq(let_drop_win, "SELECT\n  *\nFROM\n  employees")

  let let_drop_derive = compile_prql_ok(
    "let derived = (from employees | derive { extra = salary * 2 })\nfrom derived | select !{extra}",
    options=sq_opts,
  )
  assert_eq(let_drop_derive, "SELECT\n  *\nFROM\n  employees")

  let let_reorder_derive = compile_prql_ok(
    "let derived = (from employees | derive { extra = salary * 2 })\nfrom derived | select { extra, derived.* }",
    options=sq_opts,
  )
  assert_eq(
    let_reorder_derive, "SELECT\n  salary * 2 AS extra,\n  *\nFROM\n  employees",
  )

  // Hand-constructed duplicate `cid` in open-`*` Select with window -> UnsupportedFeature
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("employees"),
    relation: { kind: ExternRef(["employees"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1)],
    name: Some("employees"),
  }
  let rn_expr : @rq.Expr = { kind: BuiltinCall("std.row_number", []), span: z, }
  let dup_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("r"), origin: Computed(rn_expr, Windowed), span: z, },
  ]
  let mk_dup_q = fn(sel_cids : Array[Int32]) -> @rq.Query {
    {
      def: @rq.QueryDef::empty(),
      tables: [t0],
      columns: dup_cols,
      relation: {
        kind: Pipeline([
          From(tref0),
          Compute({
            id: 2,
            expr: rn_expr,
            window: Some({
              frame: None,
              partition: [],
              sort: [{ direction: Asc, column: 1, }],
            }),
            is_aggregation: false,
            name: Some("r"),
            span: z,
          }),
          Filter({
            kind: Binary(Lte, { kind: ColumnRef(2), span: z, }, {
              kind: Literal(Int("2")),
              span: z,
            }),
            span: z,
          }),
          Select(sel_cids),
        ]),
        columns: [Wildcard, Single(Some("r")), Single(Some("r"))],
        span: z,
      },
    }
  }
  guard @sql.compile_query(mk_dup_q([0, 2, 2])) is Err(e_dup) else {
    fail("expected UnsupportedFeature for duplicate window cid in open Select")
  }
  assert_eq(e_dup.code, UnsupportedFeature)
  guard @sql.compile_query(mk_dup_q([0, 0, 2])) is Err(e_dupwc) else {
    fail(
      "expected UnsupportedFeature for duplicate wildcard cid in open Select",
    )
  }
  assert_eq(e_dupwc.code, UnsupportedFeature)
}

///|
test "Commit 5 acceptance patch: Codex 5 Blocking + 2 Non-blocking regressions" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // Blocking #3: closed reuse of volatile named window evaluates `OVER (...)` strictly ONCE
  let copy_closed = compile_prql_ok(
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | derive { copy = r } | filter id > 0 | select { id, r, copy }",
    options=sq_opts,
  )
  let copy_closed_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    LAG(tick(), 0) OVER (ORDER BY id) AS r
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  r,
    #|  r AS copy
    #|FROM
    #|  table_0
    #|WHERE
    #|  id > 0
  assert_eq(copy_closed, copy_closed_expected)

  // Blocking #3: chained reuse of anonymous window wrapper (`x = (lag 0 s"tick()") + 1`, `copy = x`)
  // now splits cleanly on open `*` while evaluating `OVER (...)` strictly ONCE!
  let chained_open = compile_prql_ok(
    "from employees | window sort:id (derive { x = (lag 0 s\"tick()\") + 1 }) | derive { copy = x }",
    options=sq_opts,
  )
  assert_true(chained_open.has_prefix("WITH table_0 AS ("))
  assert_true(
    chained_open.contains("LAG(tick(), 0) OVER (ORDER BY id) + 1 AS _mp_expr_0"),
  )
  assert_true(chained_open.contains("_mp_expr_0 AS x"))
  assert_true(chained_open.contains("_mp_expr_0 AS copy"))
  let chained_closed = compile_prql_ok(
    "from employees | window sort:id (derive { x = (lag 0 s\"tick()\") + 1 }) | derive { copy = x } | select { id, x, copy }",
    options=sq_opts,
  )
  assert_true(chained_closed.has_prefix("WITH table_0 AS ("))
  assert_true(chained_closed.contains("x AS copy"))

  // Blocking #3: multi-table JOIN + window + `sort { r }` splits CTE so `OVER` is not duplicated in ORDER BY
  let join_sort_win = compile_prql_ok(
    "from e=employees | join d=depts (e.dept_id == d.id) | window sort:e.id (derive { r = lag 0 s\"tick()\" }) | sort { r } | select { e.id, r }",
    options=sq_opts,
  )
  assert_true(join_sort_win.has_prefix("WITH table_0 AS ("))
  assert_true(join_sort_win.has_suffix("ORDER BY\n  r"))

  // Blocking #4: dead/unselected invalid windows MUST produce identical diagnostics as selected ones
  let bad_windows : Array[(String, @sql.CompileOptions, @sql.SqlErrorCode)] = [
    (
      "from e | window sort:id (derive { r = rank (name ~= \"^a\") })",
      sq_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:id rows:-1.5..0 (derive { r = sum salary })",
      gen_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:id rows:-1.5..0 (derive { r = sum salary })",
      sq_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:id (derive { r = stddev salary })",
      sq_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:id (derive { r = lag (-1) salary })",
      sq_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:{a, b} range:-10..0 (derive { r = sum salary })",
      sq_opts,
      UnsupportedFeature,
    ),
    (
      "from e | window sort:id (derive { r = sum (name ~= \"^a\") })",
      sq_opts,
      UnsupportedFeature,
    ),
  ]
  for entry in bad_windows {
    let (prefix, opts, expected_code) = entry
    let _ = compile_prql_err(
      prefix + " | select { r }",
      expected_code,
      options=opts,
    )
    let _ = compile_prql_err(
      prefix + " | select { id }",
      expected_code,
      options=opts,
    )
  }
  // Dead invalid window inside `let` dropped by `select !{r}` is still rejected!
  let _ = compile_prql_err(
    "let bad = (from e | window sort:id (derive { r = rank (name ~= \"^a\") }))\nfrom bad | select !{r}",
    UnsupportedFeature,
    options=sq_opts,
  )
  // Valid dead window on Generic (`stddev`) still succeeds
  assert_eq(
    compile_prql_ok(
      "from e | window sort:id (derive { r = stddev salary }) | select { id }",
      options=gen_opts,
    ),
    "SELECT\n  id\nFROM\n  e",
  )

  // Blocking #5: SQLite partitioned `take $n` emits CTE `LIMIT` integer guard + `CAST($n + 0 AS INTEGER)`,
  //              while Generic keeps `_expr_0 <= $n`
  let ptake_param_src = "from e | group dept (sort id | take $n) | select { id }"
  let ptake_param_sq = compile_prql_ok(ptake_param_src, options=sq_opts)
  let ptake_param_sq_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS _expr_0
    #|  FROM
    #|    e
    #|  LIMIT CASE WHEN (SELECT 1 FROM (SELECT 1 LIMIT $n)) IS NOT NULL THEN -1 ELSE 0 END
    #|)
    #|SELECT
    #|  id
    #|FROM
    #|  table_0
    #|WHERE
    #|  _expr_0 <= CAST($n + 0 AS INTEGER)
  assert_eq(ptake_param_sq, ptake_param_sq_expected)
  let ptake_param_gen = compile_prql_ok(ptake_param_src, options=gen_opts)
  assert_true(ptake_param_gen.contains("WHERE\n  _expr_0 <= $n"))
  assert_true(!ptake_param_gen.contains("LIMIT CASE"))

  // Non-blocking #1: huge literal (5,200 bytes) in window & aggregate `count` with `max_output_bytes: 512` succeeds
  let big_buf = StringBuilder()
  for _ in 0..<5200 {
    big_buf.write_char('a')
  }
  let big_lit = big_buf.to_string()
  let tight_512_sq : @sql.CompileOptions = {
    ..sq_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 512, },
  }
  let tight_512_gen : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 512, },
  }
  let win_big_count = "from e | window partition:dept (derive { c = count \"\{big_lit}\" }) | select { c }"
  let agg_big_count = "from e | aggregate { c = count \"\{big_lit}\" }"
  for opts in [tight_512_gen, tight_512_sq] {
    assert_eq(
      compile_prql_ok(win_big_count, options=opts),
      "SELECT\n  COUNT(*) OVER (PARTITION BY dept) AS c\nFROM\n  e",
    )
    assert_eq(
      compile_prql_ok(agg_big_count, options=opts),
      "SELECT\n  COUNT(*) AS c\nFROM\n  e",
    )
  }

  // Non-blocking #2: partitioned `take 1..` (`NoOp`) after a window consumes ZERO CTEs (`max_cte_count: 0`),
  //                  while invalid `sort (math.floor salary) | take 1..` still fails on SQLite
  let lim0_sq : @sql.CompileOptions = {
    ..sq_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }
  let noop_after_win = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | group dept (sort id | take 1..) | select { id, r }",
    options=lim0_sq,
  )
  assert_eq(
    noop_after_win, "SELECT\n  id,\n  ROW_NUMBER() OVER (ORDER BY id) AS r\nFROM\n  e",
  )
  let noop_by_win_col = compile_prql_ok(
    "from e | window sort:id (derive { r = row_number this }) | group r (sort id | take 1..) | select { id, r }",
    options=lim0_sq,
  )
  assert_eq(
    noop_by_win_col, "SELECT\n  id,\n  ROW_NUMBER() OVER (ORDER BY id) AS r\nFROM\n  e",
  )
  let _ = compile_prql_err(
    "from e | window sort:id (derive { r = row_number this }) | group dept (sort (name ~= \"^a\") | take 1..) | select { id, r }",
    UnsupportedFeature,
    options=lim0_sq,
  )

  // --- Round-2 Codex Blocking Regressions (R2-#1 through R2-#6) ---

  // R2-#1: Open intermediate `Select([*, r])` followed by closed downstream `Filter(r <= 1) -> Select([id, r])`
  //        MUST emit a closed CTE (NO `*`, NO `_expr_0` collision with base `e(id, _expr_0)`!)
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1)],
    name: Some("e"),
  }
  let rn_expr : @rq.Expr = { kind: BuiltinCall("std.row_number", []), span: z, }
  let q_r2_1 : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: Some("r"), origin: Computed(rn_expr, Windowed), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 2,
          expr: rn_expr,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: Some("r"),
          span: z,
        }),
        Select([0, 2]),
        Filter({
          kind: Binary(Lte, { kind: ColumnRef(2), span: z, }, {
            kind: Literal(Int("1")),
            span: z,
          }),
          span: z,
        }),
        Select([1, 2]),
      ]),
      columns: [Single(Some("id")), Single(Some("r"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_r2_1, options=sq_opts) is Ok(r2_1_sql) else {
    fail("expected R2-#1 open intermediate -> closed downstream to compile")
  }
  let r2_1_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    ROW_NUMBER() OVER (ORDER BY id) AS r
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  id,
    #|  r
    #|FROM
    #|  table_0
    #|WHERE
    #|  r <= 1
  assert_eq(r2_1_sql, r2_1_expected)
  assert_true(!r2_1_sql.contains("*"))
  assert_true(!r2_1_sql.contains("_expr_0"))

  // R2-#2: `table_decl_has_window` traverses `JOIN` right tables -> `from mixed` inlines cleanly
  //        (ZERO `b.*`, ZERO `_expr_0` collision), and `mixed` as `JOIN` right table is rejected.
  let r2_2_from_src =
    #|let ranked = (from e | window sort:id (derive { r = row_number this }) | select {id, r})
    #|let mixed = (from b=base | join k=ranked (b.id == k.id) | select {b.*, tag = k.r})
    #|from mixed | filter tag <= 1 | select {id, tag}
  let r2_2_sql = compile_prql_ok(r2_2_from_src, options=sq_opts)
  assert_true(!r2_2_sql.contains("b.*"))
  assert_true(!r2_2_sql.contains("_expr_0"))
  assert_true(r2_2_sql.contains("WHERE\n  tag <= 1"))

  let r2_2_join_rhs_src =
    #|let ranked = (from e | window sort:id (derive { r = row_number this }) | select {id, r})
    #|let mixed = (from b=base | join k=ranked (b.id == k.id) | select {b.*, tag = k.r})
    #|from o=other | join m=mixed (o.id == m.id) | filter m.tag <= 1 | select {o.id, m.tag}
  let _ = compile_prql_err(
    r2_2_join_rhs_src,
    UnsupportedFeature,
    options=sq_opts,
  )

  // R2-#3: SQLite single-table closed `ORDER BY <window_alias>` when window is ALSO projected
  //        splits a CTE so SQLite does not call volatile `tick()` twice per row;
  //        whereas sort-only (`select { id }`) keeps single-SELECT without spurious CTE.
  let r2_3_proj_sort = compile_prql_ok(
    "from e | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | select { id, r }",
    options=sq_opts,
  )
  let r2_3_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    LAG(tick(), 0) OVER (ORDER BY id) AS r
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  id,
    #|  r
    #|FROM
    #|  table_0
    #|ORDER BY
    #|  r
  assert_eq(r2_3_proj_sort, r2_3_expected)
  let r2_3_proj_sort_take = compile_prql_ok(
    "from e | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | select { id, r }",
    options=sq_opts,
  )
  assert_true(r2_3_proj_sort_take.has_prefix("WITH table_0 AS ("))
  assert_true(r2_3_proj_sort_take.has_suffix("ORDER BY\n  r\nLIMIT 2"))
  let r2_3_sort_only = compile_prql_ok(
    "from e | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | select { id }",
    options=sq_opts,
  )
  assert_true(!r2_3_sort_only.contains("WITH "))

  // R2-#4: Hand-constructed `Select([w, x])` where anonymous window `w` is shared by `x = w + 1`
  //        materializes `w` ONCE in `table_0` and computes `x = _expr_0 + 1` in outer SELECT.
  let tick_lag_expr : @rq.Expr = {
    kind: BuiltinCall("std.lag", [
      { kind: Literal(Int("0")), span: z, },
      { kind: SString([Literal("tick()")]), span: z, },
    ]),
    span: z,
  }
  let x_plus1_expr : @rq.Expr = {
    kind: Binary(Add, { kind: ColumnRef(2), span: z, }, {
      kind: Literal(Int("1")),
      span: z,
    }),
    span: z,
  }
  let q_r2_4 : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: None, origin: Computed(tick_lag_expr, Windowed), span: z, },
      {
        id: 3,
        name: Some("x"),
        origin: Computed(x_plus1_expr, Derived),
        span: z,
      },
    ],
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 2,
          expr: tick_lag_expr,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: None,
          span: z,
        }),
        Compute({
          id: 3,
          expr: x_plus1_expr,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([2, 3]),
      ]),
      columns: [Single(None), Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_r2_4, options=sq_opts) is Ok(r2_4_sql) else {
    fail("expected R2-#4 shared anonymous window query to compile")
  }
  let r2_4_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    LAG(tick(), 0) OVER (ORDER BY id) AS _expr_0
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  _expr_0,
    #|  _expr_0 + 1 AS x
    #|FROM
    #|  table_0
  assert_eq(r2_4_sql, r2_4_expected)

  // R2-#5: Partitioned `take 1..` (`NoOp`) after `aggregate` MUST validate referenced
  //        aggregates & post-agg derives in original aggregate scope on SQLite, while
  //        valid aggregates still pass with `max_cte_count: 0`.
  let _ = compile_prql_err(
    "from e | group d (aggregate { a = stddev salary }) | group d (sort a | take 1..) | select { d }",
    UnsupportedFeature,
    options=lim0_sq,
  )
  let _ = compile_prql_err(
    "from e | group d (aggregate { a = sum salary }) | derive { b = (a | as text) ~= \"^1\" } | group d (sort b | take 1..) | select { d }",
    UnsupportedFeature,
    options=lim0_sq,
  )
  assert_eq(
    compile_prql_ok(
      "from e | group d (aggregate { a = sum salary }) | group d (sort a | take 1..) | select { d }",
      options=lim0_sq,
    ),
    "SELECT\n  d\nFROM\n  e\nGROUP BY\n  d",
  )

  // R2-#6: Multi-copy long literal inside `count` under tight `max_output_bytes: 512` succeeds
  //        without inflating `max_output_bytes` or allocating copied SQL strings (see also wbtest
  //        for shared-DAG `validate_only` check).
  let r2_6_agg_src = "from e | aggregate { c = count f\"\{big_lit}\{big_lit}\" }"
  assert_eq(
    compile_prql_ok(r2_6_agg_src, options=tight_512_sq),
    "SELECT\n  COUNT(*) AS c\nFROM\n  e",
  )
  let r2_6_win_src = "from e | window partition:dept (derive { c = count f\"\{big_lit}\{big_lit}\" }) | select { c }"
  assert_eq(
    compile_prql_ok(r2_6_win_src, options=tight_512_sq),
    "SELECT\n  COUNT(*) OVER (PARTITION BY dept) AS c\nFROM\n  e",
  )
}

///|
test "Commit 5: partitioned take (B5 + Rec 3: ranges, open-*, consecutive, JOIN, empty live_cids, outer sort, _expr_0 collision, let, max_cte_count)" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. Basic `take 2`, `take 1..2`, `take 2..3`, `take 2..2`, `take 2..`, `take 0`, `take ..0`, `take 1..`, `take $n`, INT64_MAX
  let top2_src =
    #|from employees
    #|group dept (sort {-salary, id} | take 2)
    #|select { id, dept, name, salary }
    #|sort { dept, -salary, id }
  let top2_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    dept,
    #|    name,
    #|    salary,
    #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS _expr_0
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  dept,
    #|  name,
    #|  salary
    #|FROM
    #|  table_0
    #|WHERE
    #|  _expr_0 <= 2
    #|ORDER BY
    #|  dept,
    #|  salary DESC,
    #|  id
  for opts in dialects {
    assert_eq(compile_prql_ok(top2_src, options=opts), top2_expected)
  }

  let r23 = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2..3) | select { dept, name }",
  )
  assert_true(r23.contains("WHERE\n  _expr_0 BETWEEN 2 AND 3"))

  let r22 = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2..2) | select { dept, name }",
  )
  assert_true(r22.contains("WHERE\n  _expr_0 = 2"))

  let r2open = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2..) | select { dept, name }",
  )
  assert_true(r2open.contains("WHERE\n  _expr_0 >= 2"))

  let r0 = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 0) | select { dept, name }",
  )
  assert_true(r0.contains("WHERE\n  _expr_0 <= 0"))

  let r_to_0 = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take ..0) | select { dept, name }",
  )
  assert_true(r_to_0.contains("WHERE\n  _expr_0 <= 0"))

  // `take 1..` is NoOp (zero CTEs) AND still validates partition/sort expressions fail-closed on SQLite
  let r1open = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 1..) | select { dept, name }",
    options=sq_opts,
  )
  assert_eq(r1open, "SELECT\n  dept,\n  name\nFROM\n  e")
  let _ = compile_prql_err(
    "from e | group dept (sort (name ~= \"^a\") | take 1..) | select { dept, name }",
    UnsupportedFeature,
    options=sq_opts,
  )
  assert_eq(
    compile_prql_ok(
      "from e | group dept (sort (name ~= \"^a\") | take 1..) | select { dept, name }",
      options=gen_opts,
    ),
    "SELECT\n  dept,\n  name\nFROM\n  e",
  )

  let r_param = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take $n) | select { dept, name }",
  )
  assert_true(r_param.contains("WHERE\n  _expr_0 <= $n"))

  // INT64_MAX upper bounds (no overflow!)
  let r_max1 = compile_prql_ok(
    "from e | group dept (sort id | take 1..9223372036854775807) | select { dept, id }",
  )
  assert_true(r_max1.contains("WHERE\n  _expr_0 <= 9223372036854775807"))
  let r_max2 = compile_prql_ok(
    "from e | group dept (sort id | take 2..9223372036854775807) | select { dept, id }",
  )
  assert_true(
    r_max2.contains("WHERE\n  _expr_0 BETWEEN 2 AND 9223372036854775807"),
  )

  // 2. Unsorted partitioned take still selects by partition, with no window ORDER BY.
  let unsorted = compile_prql_ok(
    "from e | sort id | group dept (take 2) | select { dept, id }",
  )
  assert_true(unsorted.contains("ROW_NUMBER() OVER (PARTITION BY dept)"))
  assert_true(unsorted.contains("WHERE\n  _expr_0 <= 2"))
  // Single-table open wildcard partitioned `take` compiles cleanly via CTE (Case C);
  // `take 1..` stays a zero-CTE NoOp, while multi-table double wildcards stay rejected.
  let open_ptake2 = compile_prql_ok(
    "from e | group dept (sort -salary | take 2)",
  )
  assert_eq(
    open_ptake2,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    *,
      #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) AS _mp_expr_0
      #|  FROM
      #|    e
      #|)
      #|SELECT
      #|  *
      #|FROM
      #|  table_0
      #|WHERE
      #|  _mp_expr_0 <= 2
    ),
  )
  let open_ptake0 = compile_prql_ok(
    "from e | group dept (sort -salary | take 0)",
  )
  assert_true(open_ptake0.contains("WHERE\n  _mp_expr_0 <= 0"))
  let open_ptake_noop = compile_prql_ok(
    "from e | group dept (sort -salary | take 1..)",
  )
  assert_eq(open_ptake_noop, "SELECT\n  *\nFROM\n  e")
  let _ = compile_prql_err(
    "from e=employees | join d=depts (e.dept_id == d.id) | group d.name (sort {-e.salary, e.id} | take 1)",
    UnsupportedFeature,
  )

  // Closed inline literal table works without extra `select`
  let lit_ptake = compile_prql_ok(
    "from [{ dept = 'a', v = 10 }, { dept = 'a', v = 20 }] | group dept (sort -v | take 1)",
  )
  assert_true(
    lit_ptake.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY v DESC) AS _expr_0",
    ),
  )
  assert_true(lit_ptake.contains("WHERE\n  _expr_0 <= 1"))

  // 3. Consecutive partitioned `take`
  let consec = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 5) | group team (sort {-salary, id} | take 2) | select { dept, team, id, salary }",
  )
  assert_true(consec.contains("WITH table_0 AS ("))
  assert_true(consec.contains("table_1 AS ("))
  assert_true(consec.contains("WHERE\n    _expr_0 <= 5"))
  assert_true(consec.contains("WHERE\n  _expr_1 <= 2"))

  // 4. Partitioned `take` + RIGHT / FULL / LEFT JOIN (B5: RIGHT/FULL splits CTE before join; LEFT qualifies `table_0._expr_0`)
  let ptake_right = compile_prql_ok(
    "from e=employees | group e.dept_id (sort {-e.salary, e.id} | take 2) | join side:right d=depts (e.dept_id == d.id) | select { d.name, e.salary }",
  )
  assert_true(ptake_right.contains("WITH table_0 AS ("))
  assert_true(ptake_right.contains("table_1 AS ("))
  assert_true(ptake_right.contains("RIGHT JOIN depts AS d"))

  let ptake_full = compile_prql_ok(
    "from e=employees | group e.dept_id (sort {-e.salary, e.id} | take 2) | join side:full d=depts (e.dept_id == d.id) | select { d.name, e.salary }",
  )
  assert_true(ptake_full.contains("FULL OUTER JOIN depts AS d"))

  let ptake_left = compile_prql_ok(
    "from e=employees | group e.dept_id (sort {-e.salary, e.id} | take 2) | join side:left d=depts (e.dept_id == d.id) | select { e.dept_id, d.name, e.salary }",
  )
  assert_true(ptake_left.contains("LEFT JOIN depts AS d"))
  assert_true(ptake_left.contains("WHERE\n  table_0._expr_0 <= 2"))

  // 5. Partitioned `take` + `aggregate { n = count this }` (empty `after_live_cids`: NO redundant `1 AS _expr_0`!)
  let ptake_empty_live = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2) | aggregate { n = count this }",
  )
  let ptake_empty_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS _expr_0
    #|  FROM
    #|    e
    #|)
    #|SELECT
    #|  COUNT(*) AS n
    #|FROM
    #|  table_0
    #|WHERE
    #|  _expr_0 <= 2
  assert_eq(ptake_empty_live, ptake_empty_expected)
  assert_true(!ptake_empty_live.contains("1 AS "))

  // 6. Outer `sort` before `group` is cleared per PRQL 0.13.14 (post-group `sort` orders output)
  let ptake_outer_sort = compile_prql_ok(
    "from e | sort name | group dept (sort {-salary, id} | take 2) | select { dept, name }",
  )
  assert_true(
    ptake_outer_sort.has_suffix(
      "SELECT\n  dept,\n  name\nFROM\n  table_0\nWHERE\n  _expr_0 <= 2",
    ),
  )
  let ptake_post_sort = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2) | sort name | select { dept, name }",
  )
  assert_true(
    ptake_post_sort.has_suffix(
      "SELECT\n  dept,\n  name\nFROM\n  table_0\nWHERE\n  _expr_0 <= 2\nORDER BY\n  name",
    ),
  )

  // 7. Source table column named `_expr_0` -> rank alias shifts to `_expr_1` (zero collision)
  let expr0_col = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2) | select { dept, _expr_0, salary }",
  )
  assert_true(
    expr0_col.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC, id) AS _expr_1",
    ),
  )
  assert_true(expr0_col.contains("WHERE\n  _expr_1 <= 2"))

  // 8. B2: `let` partitioned `take` as JOIN right table (NOT falsely rejected for trailing sort!),
  //    AND `let` with outer `sort` before partitioned `take` inlined for `from` & rejected for `join`
  let let_ptake_join =
    #|let top_emp = (
    #|  from employees
    #|  group dept_id (sort {-salary, id} | take 2)
    #|  select { dept_id, name, salary }
    #|)
    #|from d=departments
    #|join t=top_emp (d.id == t.dept_id)
    #|select { d.dept_name, t.name, t.salary }
  let let_ptake_join_sql = compile_prql_ok(let_ptake_join)
  assert_true(
    let_ptake_join_sql.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept_id ORDER BY salary DESC, id) AS _expr_0",
    ),
  )
  assert_true(
    let_ptake_join_sql.contains("INNER JOIN table_1 AS t ON d.id = t.dept_id"),
  )

  // Pre-group `sort` is cleared by `group` per PRQL 0.13.14 (so `sorted_top` has no trailing sort and joins cleanly).
  let let_pre_group_sort_cleared =
    #|let cleared_top = (
    #|  from employees
    #|  sort name
    #|  group dept_id (sort {-salary, id} | take 2)
    #|  select { dept_id, name }
    #|)
    #|from d=departments
    #|join t=cleared_top (d.id == t.dept_id)
    #|select { d.id, t.name }
  let cleared_join_sql = compile_prql_ok(let_pre_group_sort_cleared)
  assert_true(
    cleared_join_sql.contains("INNER JOIN table_1 AS t ON d.id = t.dept_id"),
  )

  // Post-group `sort` IS preserved in `from` and still rejected as unconsumed trailing sort in `join`.
  let let_sorted_ptake_from =
    #|let sorted_top = (
    #|  from employees
    #|  group dept_id (sort {-salary, id} | take 2)
    #|  sort name
    #|  select { dept_id, name }
    #|)
    #|from sorted_top
  let let_sorted_sql = compile_prql_ok(let_sorted_ptake_from)
  assert_true(let_sorted_sql.has_suffix("ORDER BY\n  name"))

  let let_sorted_ptake_join =
    #|let sorted_top = (
    #|  from employees
    #|  group dept_id (sort {-salary, id} | take 2)
    #|  sort name
    #|  select { dept_id, name }
    #|)
    #|from d=departments
    #|join t=sorted_top (d.id == t.dept_id)
    #|select { d.id, t.name }
  let _ = compile_prql_err(let_sorted_ptake_join, UnsupportedFeature)

  // 9. `max_cte_count` charging on partitioned `take`
  let lim0 : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }
  let _ = compile_prql_err(
    "from e | group dept (sort -salary | take 2) | select { dept, salary }",
    CteLimitExceeded,
    options=lim0,
  )
  // `take 1..` does NOT allocate a CTE when no pre-CTE is required
  assert_eq(
    compile_prql_ok(
      "from e | group dept (sort -salary | take 1..) | select { dept, salary }",
      options=lim0,
    ),
    "SELECT\n  dept,\n  salary\nFROM\n  e",
  )

  // 10. Rec 1: pure scalar compute / expression group key before partitioned `take` inlined cleanly (1 CTE)
  let expr_group_ptake = compile_prql_ok(
    "from e | filter active == true | derive { total = salary + bonus } | group (dept + 1) (sort {-total, id} | take 2) | select { id, total }",
  )
  assert_true(expr_group_ptake.contains("WITH table_0 AS ("))
  assert_true(!expr_group_ptake.contains("table_1"))
  assert_true(
    expr_group_ptake.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept + 1 ORDER BY salary + bonus DESC, id) AS _expr_0",
    ),
  )
  assert_true(expr_group_ptake.contains("WHERE\n    active = TRUE"))

  // 11. Partitioned `take` followed by `OR` filter (parenthesized properly) and followed by `window`
  let ptake_or_filter = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2) | filter (salary > 100 || bonus > 50) | select { dept, salary }",
  )
  assert_true(
    ptake_or_filter.contains(
      "WHERE\n  _expr_0 <= 2\n  AND (salary > 100 OR bonus > 50)",
    ),
  )
  let ptake_then_win = compile_prql_ok(
    "from e | group dept (sort {-salary, id} | take 2) | window sort:id (derive { r = row_number this }) | select { dept, id, r }",
  )
  assert_true(ptake_then_win.contains("ROW_NUMBER() OVER (ORDER BY id) AS r"))
  assert_true(ptake_then_win.contains("WHERE\n  _expr_0 <= 2"))
}

///|
test "PRQL rank columns use only the enclosing window order" {
  let sqlite = @sql.CompileOptions::for_dialect(Sqlite)
  let bigquery = @sql.CompileOptions::for_dialect(Bigquery)
  let sorted = "from scores | sort id | derive { r = rank (amount + 1), d = rank_dense amount } | select { id, r, d }"
  for opts in [sqlite, bigquery] {
    let sql = compile_prql_ok(sorted, options=opts)
    assert_true(sql.contains("RANK() OVER (ORDER BY id) AS r"))
    assert_true(sql.contains("DENSE_RANK() OVER (ORDER BY id) AS d"))
    assert_false(sql.contains("amount"))
  }
  let no_sort = "from scores | derive { r = rank amount, d = rank_dense amount } | select { r, d }"
  let sql = compile_prql_ok(no_sort, options=sqlite)
  assert_true(sql.contains("RANK() OVER () AS r"))
  assert_true(sql.contains("DENSE_RANK() OVER () AS d"))
  let err = compile_prql_err(no_sort, UnsupportedFeature, options=bigquery)
  assert_true(err.message.contains("requires an explicit `ORDER BY`"))
  assert_eq(
    compile_prql_ok(
      "from t | derive { r = rank_dense (s\"tick()\") } | select { r }",
      options=sqlite,
    ),
    "SELECT\n  DENSE_RANK() OVER () AS r\nFROM\n  t",
  )
}

///|
test "ordered aggregate window defaults apply at every level and preserve explicit frames" {
  let whole = "ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING"
  let sql = compile_prql_ok(
    "from sales | sort id | derive {s = sum (min amount), a = average amount, c = count this, m = max amount, sd = stddev amount, last_value = last amount} | select {id, s, a, c, m, sd, last_value}",
  )
  for
    func in [
      "MIN(amount)", "AVG(amount)", "COUNT(*)", "MAX(amount)", "STDDEV(amount)",
    ] {
    assert_true(sql.contains("\{func} OVER (\{whole})"))
  }
  assert_true(sql.contains("SUM(_expr_0) OVER (\{whole})"))
  assert_true(sql.contains("LAST_VALUE(amount) OVER (ORDER BY id)"))
  for
    (options, frame) in [
      ("rows:-1..0", "ROWS BETWEEN 1 PRECEDING AND CURRENT ROW"),
      ("range:-1..0", "RANGE BETWEEN 1 PRECEDING AND CURRENT ROW"),
      ("rolling:2", "ROWS BETWEEN 1 PRECEDING AND CURRENT ROW"),
      ("expanding:true", "ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW"),
    ] {
    let framed = compile_prql_ok(
      "from sales | sort id | window \{options} (derive {s = sum (min amount)}) | select {id, s}",
    )
    assert_true(framed.contains("MIN(amount) OVER (ORDER BY id \{frame})"))
    assert_true(framed.contains("SUM(_expr_0) OVER (ORDER BY id \{frame})"))
  }
}

///|
test "rank validation columns match PRQL 0.13.14 window retention vs pruning" {
  let sqlite = @sql.CompileOptions::for_dialect(Sqlite)
  // `row_number` discards its operand window completely (no LAG/ABS CTE).
  for
    source in [
      "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\"), r = row_number x} | select {r}",
      "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\")} | take 1 | derive {r = row_number x} | select {r}",
      "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\"), y = x + 1, r = row_number y} | select {r}",
      "from [{id=1}] | derive {r = row_number (lag 1 (s\"ABS(-9223372036854775808)\"))} | select {r}",
    ] {
    let sql = compile_prql_ok(source, options=sqlite)
    assert_true(sql.contains("ROW_NUMBER() OVER () AS r"))
    assert_false(sql.contains("LAG("))
    assert_false(sql.contains("ABS("))
  }
  // Live `rank`/`rank_dense` outputs retain reachable window operands in a prior CTE (matching `prqlc 0.13.14`),
  // while dropped `rank`/`rank_dense` outputs prune the operand window completely.
  for (rank, sql_name) in [("rank", "RANK()"), ("rank_dense", "DENSE_RANK()")] {
    for
      source in [
        "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\"), r = \{rank} x} | select {r}",
        "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\")} | take 1 | derive {r = \{rank} x} | select {r}",
        "from [{id=1}] | derive {x = lag 1 (s\"ABS(-9223372036854775808)\"), y = x + 1, r = \{rank} y} | select {r}",
        "from [{id=1}] | derive {r = \{rank} (lag 1 (s\"ABS(-9223372036854775808)\"))} | select {r}",
        "from [{id=1}] | derive {r = \{rank} (lag 1 (s\"ABS(-9223372036854775808)\"))} | filter r < 4 | select {id}",
      ] {
      let sql = compile_prql_ok(source, options=sqlite)
      assert_true(sql.contains("\{sql_name} OVER ()"))
      assert_true(sql.contains("LAG("))
      assert_true(sql.contains("ABS("))
    }
    let dropped = compile_prql_ok(
      "from [{id=1}] | derive {r = \{rank} (lag 1 (s\"ABS(-9223372036854775808)\"))} | select {id}",
      options=sqlite,
    )
    assert_false(dropped.contains("LAG("))
    assert_false(dropped.contains("ABS("))
    assert_false(dropped.contains(sql_name))
  }
  for
    (rank, sql_name) in [
      ("rank", "RANK()"),
      ("rank_dense", "DENSE_RANK()"),
      ("row_number", "ROW_NUMBER()"),
    ] {
    for
      (suffix, expected) in [
        ("derive {r = \{rank} x} | select {r, x}", "\{sql_name} OVER ()"),
        (
          "sort x | derive {r = \{rank} x} | select {r}",
          "\{sql_name} OVER (ORDER BY x)",
        ),
        (
          "group x (derive {r = \{rank} x}) | select {r}",
          "\{sql_name} OVER (PARTITION BY x)",
        ),
      ] {
      let sql = compile_prql_ok(
        "from [{id=1}] | derive {x = lag 0 id} | \{suffix}",
        options=sqlite,
      )
      assert_true(sql.contains("LAG("))
      assert_true(sql.contains(expected))
    }
    let _ = compile_prql_err(
      "from t | derive {r = \{rank} (name ~= \"^A\")} | select {id}",
      UnsupportedFeature,
      options=sqlite,
    )
    let _ = compile_prql_err(
      "from t | derive {x = lag (-1) id, r = \{rank} x} | select {r}",
      UnsupportedFeature,
      options=sqlite,
    )
    let _ = compile_prql_err(
      "from t | aggregate {x = stddev id} | derive {r = \{rank} x} | select {r}",
      UnsupportedFeature,
      options=sqlite,
    )
  }
}

///|
test "PRQL sum defaults empty aggregates to zero and keeps window nulls" {
  let sqlite = @sql.CompileOptions::for_dialect(Sqlite)
  for
    src in [
      "from sales | filter id < 0 | aggregate { total = sum amount }", "from sales | filter amount == null | aggregate { total = sum amount }",
    ] {
    assert_true(
      compile_prql_ok(src, options=sqlite).contains(
        "COALESCE(SUM(amount), 0) AS total",
      ),
    )
  }
  let window_sql = compile_prql_ok(
    "from sales | filter amount == null | derive { total = sum amount } | select { total }",
    options=sqlite,
  )
  assert_true(window_sql.contains("SUM(amount) OVER () AS total"))
  assert_false(window_sql.contains("COALESCE"))
}

///|
test "Commit 5: negative diagnostics and hand-constructed RQ IR guardrails (B4 frames/offsets/arity/contexts)" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let dialects : Array[@sql.CompileOptions] = [gen_opts, sq_opts]

  // 1. PRQL-level negative diagnostics across BOTH Generic & SQLite
  let unsupported_both = [
    // RANGE numeric offset with 0 sort keys or >= 2 sort keys
    "from e | window range:-10..0 (derive { s = sum salary }) | select { s }", "from e | window range:0..10 sort:{a, b} (derive { s = sum salary }) | select { s }",
    // RANGE interval & float bounds rejected on both Generic & SQLite
     "from e | window range:(-1days)..0days sort:ts (derive { s = sum salary }) | select { s }",
    "from e | window range:-1.5..0 sort:val (derive { s = sum salary }) | select { s }",
    // ROWS float bound rejected
     "from e | window rows:-1.5..0 sort:id (derive { s = sum salary }) | select { s }",
    // LAG / LEAD negative, float, dynamic, param offsets
     "from e | window sort:id (derive { x = lag (-1) salary }) | select { x }", "from e | window sort:id (derive { x = lead (-2) salary }) | select { x }",
    "from e | window sort:id (derive { x = lag 1.5 salary }) | select { x }", "from e | window sort:id (derive { x = lead $k salary }) | select { x }",
  ]
  for src in unsupported_both {
    for opts in dialects {
      let _ = compile_prql_err(src, UnsupportedFeature, options=opts)
    }
  }

  // ROWS with `-9223372036854775808` (INT64_MIN) -> InvalidIr
  for opts in dialects {
    let _ = compile_prql_err(
      "from e | window rows:(-9223372036854775808)..0 sort:id (derive { s = sum salary }) | select { s }",
      InvalidIr,
      options=opts,
    )
  }

  // 2. Hand-constructed RQ IR guardrails
  let z = @syntax.Span::empty(0)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("e"),
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref0 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1), (Single(Some("x")), 2)],
    name: Some("e"),
  }
  let base_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    {
      id: 3,
      name: Some("w"),
      origin: Computed({ kind: Literal(Int("0")), span: z, }, Windowed),
      span: z,
    },
  ]
  let mk_win_q = fn(comp : @rq.Compute) -> @rq.Query {
    {
      def: @rq.QueryDef::empty(),
      tables: [t0],
      columns: base_cols,
      relation: {
        kind: Pipeline([From(tref0), Compute(comp), Select([3])]),
        columns: [Single(Some("w"))],
        span: z,
      },
    }
  }
  let empty_win : @rq.Window = { frame: None, partition: [], sort: [], }
  let rows_frame : @rq.WindowFrame = {
    kind: Rows,
    start: Some({ kind: Literal(Int("0")), span: z, }),
    end: Some({ kind: Literal(Int("0")), span: z, }),
  }

  // 2a. is_aggregation && window != None -> InvalidIr
  let q_both = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
    window: Some(empty_win),
    is_aggregation: true,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_both) is Err(e_both) else { fail("expected Err") }
  assert_eq(e_both.code, InvalidIr)

  // 2b. Non-frameable window with explicit frame -> InvalidIr
  for fname in ["std.row_number", "std.rank", "std.rank_dense"] {
    let q_nf = mk_win_q({
      id: 3,
      expr: { kind: BuiltinCall(fname, []), span: z, },
      window: Some({ frame: Some(rows_frame), partition: [], sort: [], }),
      is_aggregation: false,
      name: Some("w"),
      span: z,
    })
    guard @sql.compile_query(q_nf) is Err(e_nf) else { fail("expected Err") }
    assert_eq(e_nf.code, InvalidIr)
  }
  let q_lag_frame = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.lag", [
        { kind: Literal(Int("1")), span: z, },
        { kind: ColumnRef(2), span: z, },
      ]),
      span: z,
    },
    window: Some({ frame: Some(rows_frame), partition: [], sort: [], }),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_lag_frame) is Err(e_lf) else {
    fail("expected Err")
  }
  assert_eq(e_lf.code, InvalidIr)

  // 2c. Reversed frame `start > end` -> InvalidIr
  let q_rev_frame = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.sum", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
    window: Some({
      frame: Some({
        kind: Rows,
        start: Some({ kind: Literal(Int("2")), span: z, }),
        end: Some({ kind: Literal(Int("1")), span: z, }),
      }),
      partition: [],
      sort: [],
    }),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_rev_frame) is Err(e_rf) else {
    fail("expected Err")
  }
  assert_eq(e_rf.code, InvalidIr)

  // 2d. Non-BuiltinCall window compute expr -> InvalidIr
  let q_non_call = mk_win_q({
    id: 3,
    expr: { kind: ColumnRef(2), span: z, },
    window: Some(empty_win),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_non_call) is Err(e_nc) else {
    fail("expected Err")
  }
  assert_eq(e_nc.code, InvalidIr)

  // 2e. Wrong arities: ranking functions with 2 args and lag with 1 -> InvalidIr.
  for name in ["std.row_number", "std.rank", "std.rank_dense"] {
    let q = mk_win_q({
      id: 3,
      expr: {
        kind: BuiltinCall(name, [
          { kind: ColumnRef(1), span: z, },
          { kind: ColumnRef(2), span: z, },
        ]),
        span: z,
      },
      window: Some(empty_win),
      is_aggregation: false,
      name: Some("w"),
      span: z,
    })
    guard @sql.compile_query(q) is Err(err) else { fail("expected Err") }
    assert_eq(err.code, InvalidIr)
  }

  for rank in ["std.rank", "std.rank_dense"] {
    for nested in ["std.lag", "std.sum"] {
      let q = mk_win_q({
        id: 3,
        expr: {
          kind: BuiltinCall(rank, [
            {
              kind: BuiltinCall(nested, [{ kind: ColumnRef(2), span: z, }]),
              span: z,
            },
          ]),
          span: z,
        },
        window: Some(empty_win),
        is_aggregation: false,
        name: Some("w"),
        span: z,
      })
      guard @sql.compile_query(q) is Err(err) else {
        fail("expected InvalidIr for \{rank} containing \{nested}")
      }
      assert_eq(err.code, InvalidIr)
      assert_true(err.message.contains(nested))
    }
    for cid in [0, 3] {
      let q = mk_win_q({
        id: 3,
        expr: {
          kind: BuiltinCall(rank, [{ kind: ColumnRef(cid), span: z, }]),
          span: z,
        },
        window: Some(empty_win),
        is_aggregation: false,
        name: Some("w"),
        span: z,
      })
      guard @sql.compile_query(q) is Err(err) else {
        fail(
          "expected InvalidIr for \{rank} referencing a wildcard or its own column",
        )
      }
      assert_eq(err.code, InvalidIr)
    }
  }

  let q_lag1 = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.lag", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
    window: Some(empty_win),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_lag1) is Err(e_lag1) else { fail("expected Err") }
  assert_eq(e_lag1.code, InvalidIr)

  let q_unk_win = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.math.abs", [{ kind: ColumnRef(2), span: z, }]),
      span: z,
    },
    window: Some(empty_win),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_unk_win) is Err(e_uw) else { fail("expected Err") }
  assert_eq(e_uw.code, UnsupportedFeature)

  // 2f. Nested window inside window arg (hand-constructed) -> InvalidIr
  let q_nested_arg = mk_win_q({
    id: 3,
    expr: {
      kind: BuiltinCall("std.sum", [
        { kind: BuiltinCall("std.row_number", []), span: z, },
      ]),
      span: z,
    },
    window: Some(empty_win),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_nested_arg) is Err(e_na) else {
    fail("expected Err")
  }
  assert_eq(e_na.code, InvalidIr)

  // 2g. Out-of-bounds cid in `win.partition`, `win.sort`, `take.partition` -> InvalidIr
  let q_oob_wp = mk_win_q({
    id: 3,
    expr: { kind: BuiltinCall("std.row_number", []), span: z, },
    window: Some({ frame: None, partition: [999], sort: [], }),
    is_aggregation: false,
    name: Some("w"),
    span: z,
  })
  guard @sql.compile_query(q_oob_wp) is Err(e_wp) else { fail("expected Err") }
  assert_eq(e_wp.code, InvalidIr)

  let q_oob_tp : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Take({
          range_start: None,
          range_end: Some({ kind: Literal(Int("2")), span: z, }),
          partition: [999],
          sort: [{ direction: Asc, column: 1, }],
        }),
        Select([1]),
      ]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_oob_tp) is Err(e_tp) else { fail("expected Err") }
  assert_eq(e_tp.code, InvalidIr)

  // 2h. Window builtin inside WHERE -> InvalidIr
  let q_win_where : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: base_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Filter({
          kind: Binary(
            Lte,
            { kind: BuiltinCall("std.row_number", []), span: z, },
            { kind: Literal(Int("2")), span: z, },
          ),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("id"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_win_where) is Err(e_ww) else {
    fail("expected Err")
  }
  assert_eq(e_ww.code, InvalidIr)

  // 2i. Window `std.count` DAG expansion bomb triggers `OutputTooLarge` (remaining_nodes not restored)
  let mut dag12 : @rq.Expr = { kind: ColumnRef(2), span: z, }
  for _ in 0..<12 {
    dag12 = { kind: Binary(Add, dag12, dag12), span: z, }
  }
  let win_dag_expr : @rq.Expr = {
    kind: BuiltinCall("std.count", [dag12]),
    span: z,
  }
  let win_dag_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    { id: 2, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    {
      id: 3,
      name: Some("n0"),
      origin: Computed(win_dag_expr, Windowed),
      span: z,
    },
    {
      id: 4,
      name: Some("n1"),
      origin: Computed(win_dag_expr, Windowed),
      span: z,
    },
    {
      id: 5,
      name: Some("n2"),
      origin: Computed(win_dag_expr, Windowed),
      span: z,
    },
    {
      id: 6,
      name: Some("n3"),
      origin: Computed(win_dag_expr, Windowed),
      span: z,
    },
    {
      id: 7,
      name: Some("n4"),
      origin: Computed(win_dag_expr, Windowed),
      span: z,
    },
  ]
  let q_win_dag : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t0],
    columns: win_dag_cols,
    relation: {
      kind: Pipeline([
        From(tref0),
        Compute({
          id: 3,
          expr: win_dag_expr,
          window: Some(empty_win),
          is_aggregation: false,
          name: Some("n0"),
          span: z,
        }),
        Compute({
          id: 4,
          expr: win_dag_expr,
          window: Some(empty_win),
          is_aggregation: false,
          name: Some("n1"),
          span: z,
        }),
        Compute({
          id: 5,
          expr: win_dag_expr,
          window: Some(empty_win),
          is_aggregation: false,
          name: Some("n2"),
          span: z,
        }),
        Compute({
          id: 6,
          expr: win_dag_expr,
          window: Some(empty_win),
          is_aggregation: false,
          name: Some("n3"),
          span: z,
        }),
        Compute({
          id: 7,
          expr: win_dag_expr,
          window: Some(empty_win),
          is_aggregation: false,
          name: Some("n4"),
          span: z,
        }),
        Select([3, 4, 5, 6, 7]),
      ]),
      columns: [
        Single(Some("n0")),
        Single(Some("n1")),
        Single(Some("n2")),
        Single(Some("n3")),
        Single(Some("n4")),
      ],
      span: z,
    },
  }
  let huge_bytes_opts : @sql.CompileOptions = {
    ..gen_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: 100_000_000, },
  }
  guard @sql.compile_query(q_win_dag, options=huge_bytes_opts) is Err(e_wdag) else {
    fail("expected OutputTooLarge for window std.count DAG bomb")
  }
  assert_eq(e_wdag.code, OutputTooLarge)
  assert_true(e_wdag.message.contains("inline node budget"))
}

///|
fn count_substr(haystack : String, needle : String) -> Int32 {
  let mut count : Int32 = 0
  let mut rest = haystack[:]
  while true {
    match rest.find(needle[:]) {
      Some(idx) => {
        count += 1
        rest = rest[idx + needle.length():]
      }
      None => break
    }
  }
  count
}

///|
test "Commit 5 Round-3 audit fixes (#1-#5 + Non-blocking): sort-take window guard, text starts/ends_with, mid-select shared anon window, SString MATERIALIZED, closed let-chain inline" {
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // --- Blocking #1: SQLite `sort <window> | take ... | <downstream>` evaluates window strictly ONCE ---
  let b1_filter_sql = compile_prql_ok(
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | filter id > 0 | select { id }",
    options=sq_opts,
  )
  let b1_filter_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    LAG(tick(), 0) OVER (ORDER BY id) AS r
    #|  FROM
    #|    employees
    #|),
    #|table_1 AS (
    #|  SELECT
    #|    id,
    #|    r
    #|  FROM
    #|    table_0
    #|  ORDER BY
    #|    r
    #|  LIMIT 2
    #|)
    #|SELECT
    #|  id
    #|FROM
    #|  table_1
    #|WHERE
    #|  id > 0
    #|ORDER BY
    #|  r
  assert_eq(b1_filter_sql, b1_filter_expected)

  let b1_downstream_cases : Array[String] = [
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | filter r <= 2 | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | select { id, x = r + 1 }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | derive { x = r + 1 } | select { id, x }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | aggregate { s = sum r }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | take 1 | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | sort id | select { id }",
    "from e=employees | window sort:e.id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | join d=employees (==id) | select { e.id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | window sort:id (derive { r2 = row_number this }) | select { id, r2 }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | group dept (sort id | take 1) | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort { id, r } | take 2 | filter id > 0 | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort (-r) | take 2 | filter id > 0 | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2.. | filter id > 0 | select { id }",
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take $n | filter id > 0 | select { id }",
    "from employees | window sort:id (derive { d = (lag 0 s\"tick()\") + 10 }) | sort d | take 2 | filter id > 0 | select { id }",
  ]
  for src in b1_downstream_cases {
    let sql = compile_prql_ok(src, options=sq_opts)
    assert_eq(count_substr(sql, "LAG(tick(), 0) OVER"), 1)
    assert_true(sql.has_prefix("WITH table_0 AS ("))
    // Ensure table_0 materializes the window WITHOUT combining `ORDER BY` + `LIMIT` in table_0.
    let t0_end = match sql.find("),\ntable_1") {
      Some(i) => sql[:i]
      None =>
        match sql.find("\n)\nSELECT") {
          Some(i) => sql[:i]
          None => sql[:]
        }
    }
    assert_true(!t0_end.contains("LIMIT"))
  }

  // Simple `sort r | take 2 | select { id }` still stays single-SELECT with zero extra CTEs
  let b1_simple = compile_prql_ok(
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort r | take 2 | select { id }",
    options=sq_opts,
  )
  assert_true(!b1_simple.contains("WITH "))
  assert_eq(count_substr(b1_simple, "LAG(tick(), 0) OVER"), 1)

  // Hand-constructed RQ: `Compute(r, window) -> Take(sort=[r], end=2) -> Select([id, r])`
  let z = @syntax.Span::empty(0)
  let t_emp : @rq.TableDecl = {
    id: 0,
    name: Some("employees"),
    relation: { kind: ExternRef(["employees"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let tref_emp : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Wildcard, 0), (Single(Some("id")), 1)],
    name: Some("employees"),
  }
  let tick_lag : @rq.Expr = {
    kind: BuiltinCall("std.lag", [
      { kind: Literal(Int("0")), span: z, },
      { kind: SString([Literal("tick()")]), span: z, },
    ]),
    span: z,
  }
  let q_take_sort : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t_emp],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: Some("r"), origin: Computed(tick_lag, Windowed), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From(tref_emp),
        Compute({
          id: 2,
          expr: tick_lag,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: Some("r"),
          span: z,
        }),
        Take({
          range_start: None,
          range_end: Some({ kind: Literal(Int("2")), span: z, }),
          partition: [],
          sort: [{ direction: Asc, column: 2, }],
        }),
        Select([1, 2]),
      ]),
      columns: [Single(Some("id")), Single(Some("r"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_take_sort, options=sq_opts) is Ok(take_sort_sql) else {
    fail("expected hand-constructed Take(sort=[r]) to compile")
  }
  let take_sort_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    LAG(tick(), 0) OVER (ORDER BY id) AS r
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  r
    #|FROM
    #|  table_0
    #|ORDER BY
    #|  r
    #|LIMIT 2
  assert_eq(take_sort_sql, take_sort_expected)

  // Non-blocking: Generic `sort { r, (-r) } | select { id }` splits CTE so OVER runs once
  let gen_dup_sort = compile_prql_ok(
    "from employees | window sort:id (derive { r = lag 0 s\"tick()\" }) | sort { r, (-r) } | select { id }",
    options=gen_opts,
  )
  assert_true(gen_dup_sort.has_prefix("WITH table_0 AS ("))
  assert_eq(count_substr(gen_dup_sort, "LAG(tick(), 0) OVER"), 1)
  assert_true(gen_dup_sort.has_suffix("ORDER BY\n  r,\n  r DESC"))

  // --- Blocking #2: `starts_with` / `ends_with` SQLite INSTR/BLOB + weighted anon window counting ---
  let b2_sw_anon_sq = compile_prql_ok(
    "from employees | window sort:id (derive { ok = (text.starts_with (sum s\"tick()\" | as text) name) }) | select { id, ok }",
    options=sq_opts,
  )
  assert_eq(count_substr(b2_sw_anon_sq, "OVER ("), 1)
  assert_true(
    b2_sw_anon_sq.contains(
      "INSTR(name, CAST(SUM(tick()) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS TEXT)) = 1 AS ok",
    ),
  )

  let b2_sw_anon_gen = compile_prql_ok(
    "from employees | window sort:id (derive { ok = (text.starts_with (sum s\"tick()\" | as text) name) }) | select { id, ok }",
    options=gen_opts,
  )
  assert_eq(count_substr(b2_sw_anon_gen, "OVER ("), 1)
  assert_true(b2_sw_anon_gen.has_prefix("WITH table_0 AS ("))

  let b2_ew_anon_suf_sq = compile_prql_ok(
    "from employees | window sort:id (derive { ok = (text.ends_with (sum s\"tick()\" | as text) name) }) | select { id, ok }",
    options=sq_opts,
  )
  assert_eq(count_substr(b2_ew_anon_suf_sq, "OVER ("), 1)
  assert_true(b2_ew_anon_suf_sq.has_prefix("WITH table_0 AS ("))

  let b2_ew_anon_col_sq = compile_prql_ok(
    "from employees | window sort:id (derive { ok = (text.ends_with suf (first s\"tick()\")) }) | select { id, ok }",
    options=sq_opts,
  )
  assert_eq(count_substr(b2_ew_anon_col_sq, "OVER ("), 1)
  assert_true(b2_ew_anon_col_sq.has_prefix("WITH table_0 AS ("))

  let b2_ew_anon_col_gen = compile_prql_ok(
    "from employees | window sort:id (derive { ok = (text.ends_with \"a\" (first s\"tick()\")) }) | select { id, ok }",
    options=gen_opts,
  )
  assert_eq(count_substr(b2_ew_anon_col_gen, "OVER ("), 1)
  assert_true(b2_ew_anon_col_gen.has_prefix("WITH table_0 AS ("))

  // SQLite `ends_with` empty literal, `'a'`-prefixed literal pad `'b'`, NUL literal, and concat precedence
  let b2_ew_edge = compile_prql_ok(
    "from e | select { e0 = (text.ends_with \"\" name), ea = (text.ends_with \"ab\" (name + \"x\")), en = (text.ends_with \"a\\u{0000}b\" name) }",
    options=sq_opts,
  )
  assert_true(b2_ew_edge.contains("INSTR(name, '') = 1 AS e0"))
  assert_true(
    b2_ew_edge.contains(
      "SUBSTR(CAST('b' || (name + 'x') AS BLOB), -2) = CAST('ab' AS BLOB) AS ea",
    ),
  )
  assert_true(
    b2_ew_edge.contains(
      "SUBSTR(CAST('b' || name AS BLOB), -3) = CAST('a' || CHAR(0) || 'b' AS BLOB) AS en",
    ),
  )

  // --- Blocking #3: Closed intermediate `Select([w_anon, x])` shares anonymous window ONCE ---
  let x_plus1 : @rq.Expr = {
    kind: Binary(Add, { kind: ColumnRef(2), span: z, }, {
      kind: Literal(Int("1")),
      span: z,
    }),
    span: z,
  }
  let q_b3 : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t_emp],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: None, origin: Computed(tick_lag, Windowed), span: z, },
      { id: 3, name: Some("x"), origin: Computed(x_plus1, Derived), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From(tref_emp),
        Compute({
          id: 2,
          expr: tick_lag,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: None,
          span: z,
        }),
        Compute({
          id: 3,
          expr: x_plus1,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([2, 3]),
        Filter({
          kind: Binary(Gt, { kind: ColumnRef(3), span: z, }, {
            kind: Literal(Int("0")),
            span: z,
          }),
          span: z,
        }),
        Select([2, 3]),
      ]),
      columns: [Single(None), Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_b3, options=sq_opts) is Ok(b3_sql) else {
    fail("expected Blocking #3 closed intermediate Select to compile")
  }
  assert_eq(count_substr(b3_sql, "LAG(tick(), 0) OVER"), 1)
  assert_true(b3_sql.contains("_expr_0 + 1 AS x"))
  assert_true(b3_sql.contains("WHERE\n  x > 0"))

  // --- Blocking #4: `derive { x = s"tick()" }` before window / part-take / starts_with / ends_with ---
  //     emits `AS MATERIALIZED` on SQLite (and plain `AS` on Generic), while pure/window CTEs stay plain `AS`.
  let b4_win_src = "from employees | derive { x = s\"tick()\" } | window sort:id (derive { r = sum x }) | sort id | take 2 | filter x > 0 | select { id, x, r }"
  let b4_win_sq = compile_prql_ok(b4_win_src, options=sq_opts)
  assert_true(b4_win_sq.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(b4_win_sq, "tick()"), 1)
  let b4_win_gen = compile_prql_ok(b4_win_src, options=gen_opts)
  assert_true(b4_win_gen.has_prefix("WITH table_0 AS ("))
  assert_true(!b4_win_gen.contains("MATERIALIZED"))
  assert_eq(count_substr(b4_win_gen, "tick()"), 1)

  let b4_ptake_sq = compile_prql_ok(
    "from employees | derive { x = s\"tick()\" } | group x (sort id | take 1) | select { id, x }",
    options=sq_opts,
  )
  assert_true(b4_ptake_sq.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(b4_ptake_sq, "tick()"), 1)

  let b4_sw_sq = compile_prql_ok(
    "from employees | derive { p = s\"tick()\" } | select { id, ok = (text.starts_with p \"v1_hello\") }",
    options=sq_opts,
  )
  assert_true(b4_sw_sq.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_true(b4_sw_sq.contains("INSTR('v1_hello', p) = 1 AS ok"))

  let b4_ew_sq = compile_prql_ok(
    "from employees | derive { p = s\"tick()\" } | select { id, ok = (text.ends_with p \"hello_v1\") }",
    options=sq_opts,
  )
  assert_true(b4_ew_sq.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(b4_ew_sq, "tick()"), 1)

  // Pure expression CTE and window CTE on SQLite must NOT emit `AS MATERIALIZED`
  let pure_cte_sq = compile_prql_ok(
    "from employees | derive { x = salary * 2 } | filter x > 100 | select { id, x }",
    options=sq_opts,
  )
  assert_true(pure_cte_sq.has_prefix("WITH table_0 AS ("))
  assert_true(!pure_cte_sq.contains("MATERIALIZED"))

  // --- Blocking #5: Upstream non-window open-`*` `let` chain into closed consumer emits ZERO `*` / `_expr_0` ---
  let b5_chain_src =
    #|let a = (from employees | derive { x = salary * 2 })
    #|let b = (from a | window sort:id (derive { r = row_number this }))
    #|from b | filter r <= 2 | select { id, x, r }
  let b5_chain_sq = compile_prql_ok(b5_chain_src, options=sq_opts)
  let b5_chain_expected =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    salary * 2 AS x,
    #|    ROW_NUMBER() OVER (ORDER BY id) AS r
    #|  FROM
    #|    employees
    #|)
    #|SELECT
    #|  id,
    #|  x,
    #|  r
    #|FROM
    #|  table_0
    #|WHERE
    #|  r <= 2
  assert_eq(b5_chain_sq, b5_chain_expected)
  assert_true(!b5_chain_sq.contains("SELECT\n    *"))
  assert_true(!b5_chain_sq.contains("SELECT\n  *"))
  assert_true(!b5_chain_sq.contains("_expr_0"))

  let b5_plain_src =
    #|let a = (from employees | derive { x = salary * 2 })
    #|from a | select { id, x }
  let b5_plain_sq = compile_prql_ok(b5_plain_src, options=sq_opts)
  assert_eq(b5_plain_sq, "SELECT\n  id,\n  salary * 2 AS x\nFROM\n  employees")

  // --- Round-3.1 Audit Follow-up (#67): dead window must NOT suppress `AS MATERIALIZED` ---
  let dead_win_mat_1 = compile_prql_ok(
    "from employees | derive { x = s\"tick()\" } | window sort:id (derive { dead = row_number this }) | select { id, x, y = x + 1 }",
    options=sq_opts,
  )
  assert_true(dead_win_mat_1.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(dead_win_mat_1, "tick()"), 1)
  assert_true(!dead_win_mat_1.contains("ROW_NUMBER"))

  let dead_win_mat_2 = compile_prql_ok(
    "from employees | derive { x = s\"tick()\" } | window sort:id (derive { dead = row_number this }) | filter id > 0 | select { id, x, ok = (text.ends_with x \"z_v1\") }",
    options=sq_opts,
  )
  assert_true(dead_win_mat_2.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(dead_win_mat_2, "tick()"), 1)

  let dead_win_mat_3 = compile_prql_ok(
    "let a = (from employees | derive { x = s\"tick()\" } | window sort:id (derive { dead = row_number this }) | select { id, x })\nfrom a | select { id, x, y = x + 1 }",
    options=sq_opts,
  )
  assert_true(dead_win_mat_3.has_prefix("WITH table_0 AS MATERIALIZED ("))
  assert_eq(count_substr(dead_win_mat_3, "tick()"), 1)

  // Live window alongside SString still stays plain `WITH table_0 AS (` (SQLite never flattens window CTEs)
  let live_win_no_mat = compile_prql_ok(
    "from employees | derive { x = s\"tick()\" } | window sort:id (derive { r = row_number this }) | filter id > 0 | select { id, x, r }",
    options=sq_opts,
  )
  assert_true(live_win_no_mat.has_prefix("WITH table_0 AS ("))
  assert_true(!live_win_no_mat.contains("MATERIALIZED"))

  // Non-blocking #67: Generic hand-constructed `Compute(w, anon) -> Compute(x = w + 1) -> Sort([x]) -> Take(2) -> Select([w, x])`
  let q_gen_take_shared : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t_emp],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: None, origin: Computed(tick_lag, Windowed), span: z, },
      { id: 3, name: Some("x"), origin: Computed(x_plus1, Derived), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From(tref_emp),
        Compute({
          id: 2,
          expr: tick_lag,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: None,
          span: z,
        }),
        Compute({
          id: 3,
          expr: x_plus1,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Sort([{ direction: Asc, column: 3, }]),
        Take({
          range_start: None,
          range_end: Some({ kind: Literal(Int("2")), span: z, }),
          partition: [],
          sort: [],
        }),
        Select([2, 3]),
      ]),
      columns: [Single(None), Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_gen_take_shared, options=gen_opts)
    is Ok(gen_take_shared_sql) else {
    fail("expected Generic shared anon window + Sort([x]) + Take(2) to compile")
  }
  assert_eq(count_substr(gen_take_shared_sql, "LAG(tick(), 0) OVER"), 1)
  assert_true(gen_take_shared_sql.has_suffix("ORDER BY\n  x\nLIMIT 2"))
}

///|
test "Commit 6: Generic append/remove/intersect zero-CTE, branch LIMIT, precedence, and open-* post-filter" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let zero_cte_generic : @sql.CompileOptions = {
    ..g_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }
  // 1. Zero-CTE open-* append/remove/intersect on Generic
  assert_eq(
    compile_prql_ok("from a | append b", options=zero_cte_generic),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|UNION ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
    ),
  )
  assert_eq(
    compile_prql_ok("from a | remove b", options=zero_cte_generic),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|EXCEPT ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
    ),
  )
  assert_eq(
    compile_prql_ok("from a | intersect b", options=zero_cte_generic),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|INTERSECT ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
    ),
  )
  // 2. Zero-CTE closed append + unnamed left taking right column name
  assert_eq(
    compile_prql_ok(
      "from a | select { id + 1, name } | append (from b | select { total = id, name })",
      options=zero_cte_generic,
    ),
    (
      #|SELECT
      #|  id + 1 AS total,
      #|  name
      #|FROM
      #|  a
      #|UNION ALL
      #|SELECT
      #|  id AS total,
      #|  name
      #|FROM
      #|  b
    ),
  )
  // 3. Branch-internal sort + take isolates both branches in CTEs
  let branch_lim = compile_prql_ok(
    "from a | sort id | take 2 | select { id } | append (from b | sort -id | take 1 | select { id })",
    options=g_opts,
  )
  assert_true(branch_lim.contains("WITH table_0 AS ("))
  assert_true(branch_lim.contains("LIMIT 2"))
  assert_true(branch_lim.contains("LIMIT 1"))
  assert_true(branch_lim.contains("UNION ALL"))

  // 4. Left-to-right chained precedence: `append | intersect` wraps left `UNION ALL` in CTE
  //    so ANSI SQL's tighter `INTERSECT` binding never reorders evaluation.
  let chained = compile_prql_ok(
    "from a | select { id } | append (from b | select { id }) | intersect (from c | select { id })",
    options=g_opts,
  )
  assert_true(chained.contains("WITH table_0 AS ("))
  assert_true(chained.contains("UNION ALL"))
  assert_true(chained.contains("INTERSECT ALL"))

  // 5. Open-* post-filter, chained open-* append, open-* join, and inlined `let` with trailing sort
  let open_filter = compile_prql_ok(
    "from a | append b | filter x > 10 | select { x }",
    options=g_opts,
  )
  assert_eq(
    open_filter,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    *
      #|  FROM
      #|    a
      #|  UNION ALL
      #|  SELECT
      #|    *
      #|  FROM
      #|    b
      #|)
      #|SELECT
      #|  x
      #|FROM
      #|  table_0
      #|WHERE
      #|  x > 10
    ),
  )
  let open_chain_join = compile_prql_ok(
    "from a | append b | append c | join d (this.dept_id == d.id) | select { d.name }",
    options=g_opts,
  )
  assert_true(
    open_chain_join.contains("INNER JOIN d ON table_1.dept_id = d.id"),
  )
  let open_chain_join_alias = compile_prql_ok(
    "let u = (from a | append b | append c)\nfrom u | join d (==id) | select { u.id, d.name }",
    options=g_opts,
  )
  assert_true(
    open_chain_join_alias.contains("INNER JOIN d ON table_1.id = d.id"),
  )
  let inlined_let_sort = compile_prql_ok(
    "let u = (from a | append b | sort id)\nfrom u | filter x > 10 | select { x }",
    options=g_opts,
  )
  assert_true(inlined_let_sort.contains("WHERE\n  x > 10"))
  assert_true(inlined_let_sort.contains("ORDER BY\n  id"))

  // 6. Named `let` repeated reuse hits CTE cache (only 1 CTE for `b`, plus 1 for chained compound)
  let cached_let = compile_prql_ok(
    "let b = (from employees | select { id })\nfrom a | select { id } | append b | append b",
    options=g_opts,
  )
  assert_true(cached_let.contains("WITH table_0 AS ("))
  assert_true(cached_let.contains("table_1 AS ("))
  assert_true(!cached_let.contains("table_2"))

  // 7. Legal duplicate output column names via `select { e.id, d.id }`
  let dup_cols = compile_prql_ok(
    "from e=a | join d=b (==id) | select { e.id, d.id } | append (from e2=c | join d2=f (==id) | select { e2.id, d2.id })",
    options=zero_cte_generic,
  )
  assert_true(dup_cols.contains("e.id AS id,\n  d.id AS id"))
  assert_true(dup_cols.contains("UNION ALL"))
}

///|
test "Commit 6: SQLite multiset remove/intersect, affinity/collation guards, budgets, and cyclic RQ defense" {
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let zero_cte_sqlite : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }
  // 1. Zero-CTE top-level open-* append (direct and via inlined `let`) and direct resolvable ORDER BY
  assert_eq(
    compile_prql_ok("from a | append b", options=zero_cte_sqlite),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|UNION ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
    ),
  )
  assert_eq(
    compile_prql_ok(
      "let u = (from a | append b)\nfrom u",
      options=zero_cte_sqlite,
    ),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|UNION ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
    ),
  )
  assert_eq(
    compile_prql_ok(
      "from a | append b | sort id | take 2",
      options=zero_cte_sqlite,
    ),
    (
      #|SELECT
      #|  *
      #|FROM
      #|  a
      #|UNION ALL
      #|SELECT
      #|  *
      #|FROM
      #|  b
      #|ORDER BY
      #|  id
      #|LIMIT 2
    ),
  )
  // Non-resolvable expression ORDER BY (`sort (x + 1)`) on SQLite open-* append cannot fold -> rejects CTE wrap
  let _ = compile_prql_err(
    "from a | append b | derive { k = x + 1 } | sort k | select { x }",
    UnsupportedFeature,
    options=s_opts,
  )

  // 2. Mixed open/closed and open Wildcard+Single are strictly rejected on both dialects
  let bad_shapes = [
    "from a | select { x, this.* } | append (from b | select { x })", "from a | derive { y = 1 } | append (from b | select { x })",
    "from a | select { x } | append b", "from a | derive { extra = 1 } | append (from b | derive { extra = 2 })",
    "from a | select { x } | append (from b | sort x | select { x })",
  ]
  for q in bad_shapes {
    let _ = compile_prql_err(q, UnsupportedFeature, options=s_opts)
    let _ = compile_prql_err(
      q,
      UnsupportedFeature,
      options=@sql.CompileOptions::for_dialect(Generic),
    )
  }

  // 3. `let` with `sort` BEFORE `SetOp` does not leak trailing sort (truncated by `SetOp`)
  let pre_sort_let = compile_prql_ok(
    "let t = (from a | sort id | select { id } | append (from b | select { id }))\nfrom t",
    options=s_opts,
  )
  assert_true(pre_sort_let.contains("UNION ALL"))

  // 4. SQLite closed `append` affinity rules:
  //    (a) Same table+col -> bare projection (no `+(...)`), allows `$p` comparison
  let same_tbl_append = compile_prql_ok(
    "from i1 | filter x > 0 | select { x } | append (from i1 | filter x < 10 | select { x }) | filter x == $p",
    options=s_opts,
  )
  assert_true(!same_tbl_append.contains("+(x)"))
  assert_true(same_tbl_append.contains("WHERE\n  x = $p"))
  //    (b) Explicit matching `as int` -> bare projection, allows `$p` comparison
  let cast_append = compile_prql_ok(
    "from a | select { x = (x | as int) } | append (from b | select { x = (x | as int) }) | filter x == $p",
    options=s_opts,
  )
  assert_true(!cast_append.contains("+("))
  assert_true(cast_append.contains("WHERE\n  x = $p"))
  //    (c) Heterogeneous external tables -> top-level allowed without CTE, CTE non-comparison uses `+(...)`,
  //        CTE affinity-sensitive comparison (`==`, `>`, `in`, `join ON`, or via `let`) explicitly rejected
  let hetero_top = compile_prql_ok(
    "from t_real | select { x } | append (from t_int | select { x })",
    options=zero_cte_sqlite,
  )
  assert_true(!hetero_top.contains("WITH"))
  let hetero_group = compile_prql_ok(
    "from t_real | select { x } | append (from t_int | select { x }) | group { x } (aggregate { n = count this })",
    options=s_opts,
  )
  assert_true(hetero_group.contains("+(x)"))
  let hetero_rejected = [
    "from t_real | select { x } | append (from t_int | select { x }) | filter x == $p",
    "from t_real | select { x } | append (from t_int | select { x }) | filter x > 1",
    "from t_real | select { x } | append (from t_int | select { x }) | filter (x | in [1, 2])",
    "from t_real | select { x } | append (from t_int | select { x }) | join c (==x) | select { c.x }",
    "let u = (from t_real | select { x } | append (from t_int | select { x }))\nfrom u | filter x == $p",
  ]
  for q in hetero_rejected {
    let _ = compile_prql_err(q, UnsupportedFeature, options=s_opts)
  }

  // 5. SQLite closed `remove` / `intersect`: unified tagged stream + `_lid` join-back
  let sq_rem = compile_prql_ok(
    "from a | select { x } | remove (from b | select { x })",
    options=s_opts,
  )
  assert_true(sq_rem.contains("AS MATERIALIZED ("))
  assert_true(sq_rem.contains("ROW_NUMBER() OVER ()"))
  assert_true(sq_rem.contains("SUM("))
  assert_true(sq_rem.contains("INNER JOIN"))
  assert_true(!sq_rem.contains("EXCEPT"))
  let bag_policy : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    intersect_mode: BagAll,
  }
  let compile_bag_ok = fn(src : String) -> String {
    let q = match @semantic.resolve(src) {
      Ok(v) => v
      Err(e) => abort("resolve err: \{e.message}")
    }
    match @sql.compile_query_with_policy(q, s_opts, bag_policy) {
      Ok(s) => s
      Err(e) => abort("compile err: \{e.message}")
    }
  }
  // Single-column left `NoCollation` (`text.upper x`) vs right `HasCollation` (`r_nc.x`) emits 0-row header under BagAll!
  let sq_hdr = compile_bag_ok(
    "from l_u | select { x = text.upper x } | intersect (from r_nc | select { x })",
  )
  assert_true(sq_hdr.contains("WHERE\n    0"))
  // Left `CAST(l_nc.x AS TEXT)` inherits `HasCollation` -> no 0-row right header under BagAll!
  let sq_cast_coll = compile_bag_ok(
    "from l_nc | select { x = (x | as text) } | intersect (from r_bin | select { x })",
  )
  assert_true(!sq_cast_coll.contains("WHERE\n    0"))
  // Ambiguous scalar `SString` vs table column collation on SQLite BagAll `intersect` -> UnsupportedFeature
  let q_amb_coll = match
    @semantic.resolve(
      "from a | select { x = s\"tick()\" } | intersect (from r_nc | select { x })",
    ) {
    Ok(v) => v
    Err(e) => fail("unexpected resolve err: \{e.message}")
  }
  guard @sql.compile_query_with_policy(q_amb_coll, s_opts, bag_policy)
    is Err(amb_err) else {
    fail("expected BagAll ambiguous collation error")
  }
  assert_eq(amb_err.code, UnsupportedFeature)
  // Default `IntersectMode::Upstream` on SQLite uses positional equi-INNER JOIN (column swap: t.x = r.y AND t.y = r.x)
  let sq_up_int = compile_prql_ok(
    "from t | select { x, y } | intersect (from b | select { y, x })",
    options=s_opts,
  )
  assert_true(sq_up_int.contains("INNER JOIN"))
  assert_true(sq_up_int.contains(".x = ") && sq_up_int.contains(".y"))
  assert_false(sq_up_int.contains("DISTINCT"))
  // Ordinary `RelationKind::SString` consumer (`from raw | take 1`) stays non-MATERIALIZED
  let raw_take = compile_prql_ok(
    "let raw = (from s\"SELECT tick() AS x FROM a\")\nfrom raw | take 1",
    options=s_opts,
  )
  assert_true(!raw_take.contains("AS MATERIALIZED"))

  // 6. Exact CTE budget boundary: `N` passes and `N - 1` returns `CteLimitExceeded`
  //    SQLite closed `remove`: `table_0` (right) + `table_1` (left_num) + `table_2` (tagged) + `table_3` (counted) = 4 CTEs
  let ok_4_opts : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 4, },
  }
  let fail_3_opts : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 3, },
  }
  let _ = compile_prql_ok(
    "from a | select { x } | remove (from b | select { x })",
    options=ok_4_opts,
  )
  let _ = compile_prql_err(
    "from a | select { x } | remove (from b | select { x })",
    CteLimitExceeded,
    options=fail_3_opts,
  )

  // 7. Hand-crafted cyclic `SetOp` `ColumnOrigin` rejected with `InvalidIr` (never loops infinitely)
  let z = @syntax.Span::empty(0)
  let cyclic_q : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("b"),
        relation: { kind: ExternRef(["b"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: SetOp(Append, 0, 1), span: z, },
      { id: 1, name: None, origin: SetOp(Append, 1, 0), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: None, }),
        SetOp(
          Append,
          { id: 1, source: 1, columns: [(Wildcard, 1)], name: None, },
          [(0, 0, 1)],
          z,
        ),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: z,
    },
  }
  guard @sql.compile_query(cyclic_q, options=s_opts) is Err(cyc_err) else {
    fail("expected InvalidIr for cyclic SetOp ColumnOrigin")
  }
  assert_eq(cyc_err.code, InvalidIr)
}

///|
test "Commit 6 Codex Stage 2 Round 1 fixes (#1-#9): literal mixed CAST, COALESCE/CASE COLLATE, raw SString lost_affinity, compound MATERIALIZED, SString branch barrier, closed ExternRef, anon cycle, let open sort|take, unary + compare" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let zero_cte_sqlite : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }

  // #1: Mixed-CAST inline literal table wraps mixed columns in `+(...)` before entering SQLite CTE
  //     (both row orders) and marks `lost_affinity = true` downstream.
  let lit_mix_1 = compile_prql_ok(
    "from [{x = 9007199254740993}, {x = (1 | as float)}] | append [{x = 1}]",
    options=s_opts,
  )
  assert_true(lit_mix_1.contains("+(9007199254740993) AS x"))
  assert_true(lit_mix_1.contains("+(CAST(1 AS REAL))"))
  let lit_mix_2 = compile_prql_ok(
    "from [{x = (1 | as float)}, {x = 9007199254740993}] | intersect [{x = 9007199254740993}]",
    options=s_opts,
  )
  assert_true(lit_mix_2.contains("+(CAST(1 AS REAL)) AS x"))
  assert_true(lit_mix_2.contains("+(9007199254740993)"))
  // Downstream comparison on mixed-CAST literal table rejects with `UnsupportedFeature`.
  let _ = compile_prql_err(
    "from [{x = 9007199254740993}, {x = (1 | as float)}] | filter x == '1'",
    UnsupportedFeature,
    options=s_opts,
  )

  // #2: Explicit `COLLATE` inside `COALESCE` / `CASE` (`SString` subexpression) returns `UnsupportedFeature`
  //     when paired with a collated table column on SQLite `remove` and `BagAll intersect`.
  let bag_pol : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    intersect_mode: BagAll,
  }
  let coll_rejected = [
    "from l | select { x = s\"{x} COLLATE NOCASE\" ?? \"z\" } | intersect (from r | select { x })",
    "from l | select { x = case [true => s\"{x} COLLATE NOCASE\", true => \"z\"] } | intersect (from r | select { x })",
    "from l | select { x = case [true => \"a\", true => s\"{x} COLLATE NOCASE\"] } | remove (from r | select { x })",
  ]
  for q in coll_rejected {
    let rq_q = match @semantic.resolve(q) {
      Ok(v) => v
      Err(e) => fail("unexpected resolve err: \{e.message}")
    }
    guard @sql.compile_query_with_policy(rq_q, s_opts, bag_pol) is Err(ce) else {
      fail("expected UnsupportedFeature for \{q}")
    }
    assert_eq(ce.code, UnsupportedFeature)
  }
  // When right side is a literal (`NoCollation`), `COALESCE(s"{x} COLLATE NOCASE", 'z')` is unambiguous.
  let coll_vs_lit = compile_prql_ok(
    "from l | select { x = s\"{x} COLLATE NOCASE\" ?? \"z\" } | intersect [{ x = \"A\" }]",
    options=s_opts,
  )
  assert_true(coll_vs_lit.contains("COALESCE(x COLLATE NOCASE, 'z')"))

  // #3: Raw column name in scalar `SString` (`s"x = '1'"`) and interpolated `s"{x} = '1'"`
  //     both rejected when a `lost_affinity` column is visible.
  let _ = compile_prql_err(
    "from a | select { x } | append (from b | select { x }) | filter s\"x = '1'\"",
    UnsupportedFeature,
    options=s_opts,
  )
  let _ = compile_prql_err(
    "from a | select { x } | append (from b | select { x }) | filter s\"{x} = '1'\"",
    UnsupportedFeature,
    options=s_opts,
  )

  // #4: SQLite `append` CTE containing volatile `SString` emits `AS MATERIALIZED` on both
  //     inline `Continue` and named-`let` `Done` paths.
  let comp_mat_inline = compile_prql_ok(
    "from a | select { v = s\"tick()\" } | append (from b | select { v = 10 }) | filter (v + 0) == 1",
    options=s_opts,
  )
  assert_true(comp_mat_inline.contains("AS MATERIALIZED ("))
  let comp_mat_let = compile_prql_ok(
    "let u = (from a | select { v = s\"tick()\" } | append (from b | select { v = 10 }))\nfrom u | filter (v + 0) == 1",
    options=s_opts,
  )
  assert_true(comp_mat_let.contains("AS MATERIALIZED ("))

  // #5: Branch-local `AS MATERIALIZED` barrier before first repeated reference to unmaterialized
  //     `RelationKind::SString` (right branch `select {x, y=x+0}` and left branch `filter (x+0)==1`),
  //     while keeping `from raw | take 1` unmaterialized.
  let raw_rhs_dup = compile_prql_ok(
    "let raw = (from s\"SELECT tick() AS x FROM a\")\nfrom [{x = 1, y = 1}] | intersect (from raw | select { x, y = x + 0 })",
    options=s_opts,
  )
  assert_true(
    raw_rhs_dup.contains(
      "AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_",
    ),
  )
  let raw_lhs_filter = compile_prql_ok(
    "let raw = (from s\"SELECT tick() AS x FROM a\")\nfrom raw | filter (x + 0) == 1 | select { x } | intersect [{ x = 1 }]",
    options=s_opts,
  )
  assert_true(
    raw_lhs_filter.contains(
      "AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_",
    ),
  )
  let raw_take_still_unmat = compile_prql_ok(
    "let raw = (from s\"SELECT tick() AS x FROM a\")\nfrom raw | take 1",
    options=s_opts,
  )
  assert_true(!raw_take_still_unmat.contains("AS MATERIALIZED"))

  // #6: Public `compile_query` handles closed right-hand `ExternRef(["b"])` cleanly without panic
  //     on both Generic and SQLite (`append` and `intersect`), and rejects unnamed columns with `InvalidIr`.
  let z = @syntax.Span::empty(0)
  let closed_ext_q : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("b"),
        relation: {
          kind: ExternRef(["b"]),
          columns: [Single(Some("x"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 2, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 3, name: Some("x"), origin: SetOp(Append, 1, 2), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: Some("a"),
        }),
        SetOp(
          Append,
          {
            id: 1,
            source: 1,
            columns: [(Single(Some("x")), 2)],
            name: Some("b"),
          },
          [(3, 1, 2)],
          z,
        ),
        Select([3]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(closed_ext_q, options=g_opts) is Ok(ce_gen) else {
    fail("expected Generic closed right ExternRef append to compile")
  }
  assert_eq(ce_gen, "SELECT\n  x\nFROM\n  a\nUNION ALL\nSELECT\n  x\nFROM\n  b")
  guard @sql.compile_query(closed_ext_q, options=s_opts) is Ok(ce_sq) else {
    fail("expected SQLite closed right ExternRef append to compile")
  }
  assert_eq(ce_sq, "SELECT\n  x\nFROM\n  a\nUNION ALL\nSELECT\n  x\nFROM\n  b")
  let closed_ext_inter_q : @rq.Query = {
    ..closed_ext_q,
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 2, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 3, name: Some("x"), origin: SetOp(Intersect, 1, 2), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: Some("a"),
        }),
        SetOp(
          Intersect,
          {
            id: 1,
            source: 1,
            columns: [(Single(Some("x")), 2)],
            name: Some("b"),
          },
          [(3, 1, 2)],
          z,
        ),
        Select([3]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(closed_ext_inter_q, options=s_opts) is Ok(ci_sq) else {
    fail("expected SQLite closed right ExternRef intersect to compile")
  }
  assert_true(ci_sq.contains("FROM\n    b"))

  // #7: Anonymous right-hand pipeline cycle detection returns `InvalidIr`, while acyclic shared
  //     anonymous right-hand `TableDecl` reuse succeeds cleanly.
  let anon_cyc_q : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: None,
        relation: {
          kind: Pipeline([
            From({
              id: 2,
              source: 0,
              columns: [(Wildcard, 2), (Single(Some("x")), 3)],
              name: None,
            }),
            SetOp(
              Append,
              {
                id: 3,
                source: 1,
                columns: [(Single(Some("x")), 4)],
                name: None,
              },
              [(5, 3, 4)],
              z,
            ),
            Select([5]),
          ]),
          columns: [Single(Some("x"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 2, name: None, origin: TableWildcard(0, 2), span: z, },
      { id: 3, name: Some("x"), origin: TableColumn(0, 2, "x"), span: z, },
      { id: 4, name: Some("x"), origin: TableColumn(1, 3, "x"), span: z, },
      { id: 5, name: Some("x"), origin: SetOp(Append, 3, 4), span: z, },
      { id: 6, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 7, name: Some("x"), origin: SetOp(Append, 1, 6), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: Some("a"),
        }),
        SetOp(
          Append,
          { id: 1, source: 1, columns: [(Single(Some("x")), 6)], name: None, },
          [(7, 1, 6)],
          z,
        ),
        Select([7]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(anon_cyc_q, options=g_opts) is Err(ac_g_err) else {
    fail("expected InvalidIr for cyclic anonymous right pipeline on Generic")
  }
  assert_eq(ac_g_err.code, InvalidIr)
  guard @sql.compile_query(anon_cyc_q, options=s_opts) is Err(ac_s_err) else {
    fail("expected InvalidIr for cyclic anonymous right pipeline on SQLite")
  }
  assert_eq(ac_s_err.code, InvalidIr)
  // Acyclic shared anonymous right-hand `TableDecl` reused in two `append`s succeeds cleanly.
  let anon_shared_q : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: None,
        relation: {
          kind: Pipeline([
            From({
              id: 2,
              source: 0,
              columns: [(Wildcard, 2), (Single(Some("x")), 3)],
              name: None,
            }),
            Select([3]),
          ]),
          columns: [Single(Some("x"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 2, name: None, origin: TableWildcard(0, 2), span: z, },
      { id: 3, name: Some("x"), origin: TableColumn(0, 2, "x"), span: z, },
      { id: 4, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 5, name: Some("x"), origin: SetOp(Append, 1, 4), span: z, },
      { id: 6, name: Some("x"), origin: TableColumn(1, 3, "x"), span: z, },
      { id: 7, name: Some("x"), origin: SetOp(Append, 5, 6), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: Some("a"),
        }),
        SetOp(
          Append,
          { id: 1, source: 1, columns: [(Single(Some("x")), 4)], name: None, },
          [(5, 1, 4)],
          z,
        ),
        SetOp(
          Append,
          { id: 3, source: 1, columns: [(Single(Some("x")), 6)], name: None, },
          [(7, 5, 6)],
          z,
        ),
        Select([7]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(anon_shared_q, options=s_opts) is Ok(as_sql) else {
    fail("expected acyclic shared anonymous right pipeline to compile")
  }
  assert_true(as_sql.contains("UNION ALL"))

  // #8: Open-wildcard `append` behind `let` (1-layer and 2-layer) folds top-level `sort | take`
  //     with 0 CTEs on SQLite (`max_cte_count = 0`), identical to direct `from a | append b | sort x | take 1`.
  let direct_open = compile_prql_ok(
    "from a | append b | sort x | take 1",
    options=zero_cte_sqlite,
  )
  let let1_open = compile_prql_ok(
    "let u = (from a | append b)\nfrom u | sort x | take 1",
    options=zero_cte_sqlite,
  )
  let let2_open = compile_prql_ok(
    "let u = (from a | append b)\nlet v = (from u)\nfrom v | sort x | take 1",
    options=zero_cte_sqlite,
  )
  assert_eq(let1_open, direct_open)
  assert_eq(let2_open, direct_open)
  assert_true(!let1_open.contains("WITH"))

  // #9: Explicit unary `+` terminates comparison operand `lost_affinity` tracking on SQLite.
  let unary_pos_cmp = compile_prql_ok(
    "from a | select { x } | append (from b | select { x }) | filter (+x) == $p",
    options=s_opts,
  )
  assert_true(unary_pos_cmp.contains("WHERE\n  +x = $p"))
}

///|
test "Commit 6 Swarm c6-auditor Round 2 fixes (#1-#6 + Non-blocking): dynamic ends_with & ptake SString barrier, post_agg/agg/having/live-window SString propagation, std.any/every lost_affinity, SetOp shared window/SString split, DivInt affinity" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // #1A: Dynamic SQLite `std.text.ends_with` (3x expansion) on unmaterialized `RelationKind::SString`
  //      inserts branch-local `AS MATERIALIZED` barrier.
  let raw_ew = compile_prql_ok(
    "let raw = (from s\"SELECT vtick() AS x FROM one_row\")\nfrom raw | select { ok = (x | std.text.ends_with $p) }",
    options=s_opts,
  )
  assert_true(
    raw_ew.contains("AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_"),
  )
  // #1B: Partitioned `take` referencing `raw` column in both `OVER (...)` and projection pins barrier BEFORE `OVER`.
  let raw_ptake = compile_prql_ok(
    "let raw = (from s\"SELECT 1 AS id, tick() AS x FROM two_rows\")\nfrom raw | group { id } (sort (-x) | take 1) | select { x }",
    options=s_opts,
  )
  assert_true(
    raw_ptake.contains("AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_"),
  )

  // #2A: `post_agg_computes` volatile `SString` in `append` compound CTE emits `AS MATERIALIZED`.
  let post_agg_append = compile_prql_ok(
    "from one_row | group { id } (aggregate { n = count this }) | derive { v = s\"tick()\" } | select { v } | append [{ v = 99 }] | filter (v + 0) == 1 | select { v }",
    options=s_opts,
  )
  assert_true(post_agg_append.contains("AS MATERIALIZED ("))
  // #2B: Aggregate / post-agg / HAVING CTE with `SString` joined onto outer table gets branch-local `AS MATERIALIZED`.
  let agg_join_srcs = [
    "let u = (from one_row | group { id } (aggregate { n = count this }) | derive { v = s\"tick()\" } | select { id, v })\nfrom two_rows | join u (true) | select { two_rows.id, u.v }",
    "let u = (from one_row | group { id } (aggregate { v = s\"max(tick())\" }) | select { id, v })\nfrom two_rows | join u (true) | select { two_rows.id, u.v }",
    "let u = (from one_row | group { id } (aggregate { n = count this }) | filter s\"tick() > 0\" | select { id, n })\nfrom two_rows | join u (true) | select { two_rows.id, u.n }",
  ]
  for q in agg_join_srcs {
    let sql = compile_prql_ok(q, options=s_opts)
    assert_true(
      sql.contains("AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_"),
    )
  }

  // #3: Live-window + `SString` CTE stays non-MATERIALIZED for single-table scan,
  //     but pins branch-local `AS MATERIALIZED` when scanned inside a `JOIN`.
  let win_join = compile_prql_ok(
    "let w = (from one_row | derive { x = s\"tick()\", rn = row_number this } | select { id, x, rn })\nfrom two_rows | join w (true) | select { two_rows.id, w.x }",
    options=s_opts,
  )
  assert_true(
    win_join.contains("AS MATERIALIZED (\n  SELECT\n    *\n  FROM\n    table_"),
  )
  let win_single = compile_prql_ok(
    "from one_row | derive { x = s\"tick()\" } | window sort:id (derive { r = row_number this }) | filter id > 0 | select { id, x, r }",
    options=s_opts,
  )
  assert_true(!win_single.contains("MATERIALIZED"))

  // #4: `std.any` / `std.every` rejected on SQLite `lost_affinity` columns (aggregate & window),
  //     allowed with explicit unary `+`.
  let _ = compile_prql_err(
    "from t_txt1 | select { x } | append (from t_txt2 | select { x }) | aggregate { a = any x, e = every x }",
    UnsupportedFeature,
    options=s_opts,
  )
  let _ = compile_prql_err(
    "from t_txt1 | select { x } | append (from t_txt2 | select { x }) | window (derive { a = any x, e = every x }) | select { a, e }",
    UnsupportedFeature,
    options=s_opts,
  )
  let any_pos_ok = compile_prql_ok(
    "from t_txt1 | select { x } | append (from t_txt2 | select { x }) | aggregate { a = any (+x), e = every (+x) }",
    options=s_opts,
  )
  assert_true(any_pos_ok.contains("MAX(+x <> 0)"))

  // #5: Fused `Select` before `SetOp` splits shared anonymous window (`RQ 1`) and
  //     shared `SString` compute (`RQ 2`) cleanly into a single evaluation.
  let z = @syntax.Span::empty(0)
  let tick_lag : @rq.Expr = {
    kind: BuiltinCall("std.lag", [
      { kind: Literal(Int("0")), span: z, },
      { kind: SString([Literal("tick()")]), span: z, },
    ]),
    span: z,
  }
  let x_plus1 : @rq.Expr = {
    kind: Binary(Add, { kind: ColumnRef(2), span: z, }, {
      kind: Literal(Int("1")),
      span: z,
    }),
    span: z,
  }
  let rq1_shared_win_setop : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("one_row"),
        relation: {
          kind: ExternRef(["one_row"]),
          columns: [Wildcard],
          span: z,
        },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("i2_one"),
        relation: {
          kind: ExternRef(["i2_one"]),
          columns: [Single(Some("x")), Single(Some("x"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      { id: 2, name: None, origin: Computed(tick_lag, Windowed), span: z, },
      { id: 3, name: Some("x"), origin: Computed(x_plus1, Derived), span: z, },
      { id: 4, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 5, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 6, name: None, origin: SetOp(Append, 2, 4), span: z, },
      { id: 7, name: Some("x"), origin: SetOp(Append, 3, 5), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("id")), 1)],
          name: Some("one_row"),
        }),
        Compute({
          id: 2,
          expr: tick_lag,
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: None,
          span: z,
        }),
        Compute({
          id: 3,
          expr: x_plus1,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([2, 3]),
        SetOp(
          Append,
          {
            id: 1,
            source: 1,
            columns: [(Single(Some("x")), 4), (Single(Some("x")), 5)],
            name: Some("i2_one"),
          },
          [(6, 2, 4), (7, 3, 5)],
          z,
        ),
        Select([6, 7]),
      ]),
      columns: [Single(None), Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(rq1_shared_win_setop, options=s_opts) is Ok(rq1_sql) else {
    fail("expected RQ1 shared anon window before SetOp to compile")
  }
  assert_eq(count_substr(rq1_sql, "OVER ("), 1)
  assert_eq(count_substr(rq1_sql, "tick()"), 1)

  let tick_expr : @rq.Expr = { kind: SString([Literal("tick()")]), span: z, }
  let rq2_dup_sstring_setop : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("one_row"),
        relation: {
          kind: ExternRef(["one_row"]),
          columns: [Wildcard],
          span: z,
        },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("i2_one"),
        relation: {
          kind: ExternRef(["i2_one"]),
          columns: [Single(Some("x")), Single(Some("x"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("s"), origin: Computed(tick_expr, Derived), span: z, },
      { id: 2, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 3, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 4, name: Some("s"), origin: SetOp(Append, 1, 2), span: z, },
      { id: 5, name: Some("s2"), origin: SetOp(Append, 1, 3), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0)],
          name: Some("one_row"),
        }),
        Compute({
          id: 1,
          expr: tick_expr,
          window: None,
          is_aggregation: false,
          name: Some("s"),
          span: z,
        }),
        Select([1, 1]),
        SetOp(
          Append,
          {
            id: 1,
            source: 1,
            columns: [(Single(Some("x")), 2), (Single(Some("x")), 3)],
            name: Some("i2_one"),
          },
          [(4, 1, 2), (5, 1, 3)],
          z,
        ),
        Select([4, 5]),
      ]),
      columns: [Single(Some("s")), Single(Some("s2"))],
      span: z,
    },
  }
  guard @sql.compile_query(rq2_dup_sstring_setop, options=s_opts) is Ok(rq2_sql) else {
    fail("expected RQ2 dup SString compute before SetOp to compile")
  }
  assert_eq(count_substr(rq2_sql, "tick()"), 1)
  assert_true(rq2_sql.contains("AS MATERIALIZED ("))
  // Non-blocking #2: top-level `out_meta.name` ("s2") overrides left arm alias ("s") on slot 1.
  assert_true(rq2_sql.contains("AS s2"))

  // #6: SQLite `DivInt` (`//` -> `CAST(... AS INTEGER)`) recognized as `KnownCast("INTEGER")`.
  let divint_rejected = [
    "from [{ x = 1 // 1 }, { x = 1 }] | filter x == '1'", "from [{ x = 1 // 1 }, { x = 1 }] | take 10 | filter x == '1'",
    "from one_row | select { x = 1 // 1 } | append (from one_row | select { x = 1 }) | take 10 | filter x == '1'",
    "from [{ x = 1 // 1 }] | append [{ x = 1 }] | take 10 | filter x == '1'",
  ]
  for q in divint_rejected {
    let _ = compile_prql_err(q, UnsupportedFeature, options=s_opts)
  }
  let divint_same_ok = compile_prql_ok(
    "from [{ x = 1 // 1 }] | append [{ x = 2 // 1 }] | take 10 | filter x == '1'",
    options=s_opts,
  )
  assert_true(!divint_same_ok.contains("+("))

  // Non-blocking #1: closed right-hand `ExternRef` with `Single(None)` in `decl.relation.columns`
  // rejects with `InvalidIr` consistently on `append` as well as `intersect`.
  let bad_ext_q : @rq.Query = {
    def: { version: None, target: None, other: [], },
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("b"),
        relation: { kind: ExternRef(["b"]), columns: [Single(None)], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
      { id: 2, name: Some("x"), origin: TableColumn(1, 1, "x"), span: z, },
      { id: 3, name: Some("x"), origin: SetOp(Append, 1, 2), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: Some("a"),
        }),
        SetOp(
          Append,
          {
            id: 1,
            source: 1,
            columns: [(Single(Some("x")), 2)],
            name: Some("b"),
          },
          [(3, 1, 2)],
          z,
        ),
        Select([3]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(bad_ext_q, options=g_opts) is Err(bad_ext_err) else {
    fail(
      "expected InvalidIr for closed ExternRef with Single(None) in decl.relation.columns",
    )
  }
  assert_eq(bad_ext_err.code, InvalidIr)
}

///|
test "Commit 7: Generic/SQLite recursive loop core, hierarchy joins, derive inlining, and CTE composition" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let g_compact : @sql.CompileOptions = { ..g_opts, format: false, }

  // 1. Minimal 1-row Literal counter (both Generic & SQLite, pretty & compact, zero precursor CTE)
  let counter_src = "from [{n = 1}] | loop (filter n < 5 | select { n = n + 1 })"
  let expected_counter =
    #|WITH RECURSIVE table_0 AS (
    #|  SELECT
    #|    1 AS n
    #|  UNION ALL
    #|  SELECT
    #|    n + 1
    #|  FROM
    #|    table_0
    #|  WHERE
    #|    n < 5
    #|)
    #|SELECT
    #|  n
    #|FROM
    #|  table_0
  assert_eq(compile_prql_ok(counter_src, options=g_opts), expected_counter)
  assert_eq(compile_prql_ok(counter_src, options=s_opts), expected_counter)
  let compact_sql = compile_prql_ok(counter_src, options=g_compact)
  assert_true(compact_sql.has_prefix("WITH RECURSIVE table_0 AS ("))
  assert_false(compact_sql.contains("\n"))

  // 2. Multi-column Fibonacci / derive chain inlined into single-layer step SELECT
  let fib_src =
    #|from [{a = 0, b = 1, step = 0}]
    #|loop (
    #|  filter step < 6
    #|  derive { nxt = a + b }
    #|  select { a = b, b = nxt, step = step + 1 }
    #|)
    #|select { step, val = a }
    #|sort step
  let fib_sql = compile_prql_ok(fib_src, options=s_opts)
  assert_true(fib_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(fib_sql.contains("a + b"))
  assert_false(fib_sql.contains("table_1"))
  assert_false(fib_sql.contains("+("))

  // 3. Employee hierarchy traversal (`from e=employees ... | loop (join e=employees ...)`)
  //    Verifies N5 (`alias_name` cleared in `step_frame_cols`) and zero `+(...)` on SQLite.
  let hier_src =
    #|from e=employees
    #|filter e.manager_id == null
    #|select { id = e.id, name = e.name, depth = 0 }
    #|loop (
    #|  join e=employees (this.id == e.manager_id)
    #|  select { id = e.id, name = e.name, depth = depth + 1 }
    #|)
    #|sort { depth, id }
  let hier_sql = compile_prql_ok(hier_src, options=s_opts)
  assert_true(hier_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(hier_sql.contains("FROM\n    employees"))
  assert_true(
    hier_sql.contains("JOIN employees AS e ON table_0.id = e.manager_id"),
  )
  assert_false(hier_sql.contains("+("))
  assert_false(hier_sql.contains("table_1"))

  // 4. `LEFT JOIN` inside `loop` step with depth filter (preserves recursive left side)
  let left_join_src =
    #|from e=employees
    #|filter e.manager_id == null
    #|select { id = e.id, depth = 0 }
    #|loop (
    #|  filter depth < 2
    #|  join side:left e=employees (this.id == e.manager_id)
    #|  select { id = e.id, depth = depth + 1 }
    #|)
  let lj_sql = compile_prql_ok(left_join_src, options=s_opts)
  assert_true(lj_sql.contains("LEFT JOIN employees AS e"))
  assert_true(lj_sql.contains("WHERE\n    table_0.depth < 2"))

  // 5. Multi-row Literal base, LIMIT base, SetOp base, and chained double `loop`
  let multi_lit_sql = compile_prql_ok(
    "from [{n = 1}, {n = 10}] | loop (filter n < 12 | select { n = n + 2 })",
    options=s_opts,
  )
  assert_true(multi_lit_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(multi_lit_sql.contains("table_1 AS ("))

  let lim_base_sql = compile_prql_ok(
    "from employees | sort id | take 1 | select { id, depth = 0 } | loop (join e=employees (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    options=s_opts,
  )
  assert_true(lim_base_sql.contains("LIMIT 1"))
  assert_true(lim_base_sql.contains("table_1 AS ("))

  let chained_loop_sql = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 3 | select { n = n + 1 }) | loop (filter n < 5 | select { n = n + 2 })",
    options=s_opts,
  )
  assert_true(chained_loop_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(chained_loop_sql.contains("table_1 AS ("))

  // 6. Loop as right-hand input of `join` and `append` / `remove` / `intersect`
  let rhs_join_sql = compile_prql_ok(
    "from employees | join r=(from [{n = 1}] | loop (filter n < 3 | select { n = n + 1 })) (this.id == r.n) | select { employees.id, r.n }",
    options=s_opts,
  )
  assert_true(rhs_join_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(rhs_join_sql.contains("AS r ON employees.id = r.n"))

  let rhs_inter_sql = compile_prql_ok(
    "from [{n = 1}, {n = 2}, {n = 5}] | intersect (from [{n = 1}] | loop (filter n < 3 | select { n = n + 1 }))",
    options=s_opts,
  )
  assert_true(rhs_inter_sql.contains("WITH RECURSIVE"))
  assert_true(rhs_inter_sql.contains("INNER JOIN"))

  let lhs_post_agg_sql = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 5 | select { n = n + 1 }) | aggregate { total = sum n, cnt = count this }",
    options=s_opts,
  )
  assert_true(lhs_post_agg_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(lhs_post_agg_sql.contains("COALESCE(SUM(n), 0) AS total"))

  // 7. `table_0` collision avoidance with external table named `table_0`
  let tbl0_sql = compile_prql_ok(
    "from table_0 | select { id, d = 0 } | loop (join t=table_0 (this.id == t.parent_id) | select { id = t.id, d = d + 1 })",
    options=s_opts,
  )
  assert_true(tbl0_sql.contains("WITH RECURSIVE table_1 AS ("))
}

///|
test "Commit 7: Open-wildcard loop, B1/B2 let-inlining and set-op composition, and B3/B4/N5 edge cases" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // Open-wildcard loop (`from nodes | loop (filter id < 10)`)
  let open_sql = compile_prql_ok(
    "from nodes | loop (filter id < 10) | select { id }",
    options=s_opts,
  )
  assert_true(open_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(open_sql.contains("SELECT\n    *\n  FROM\n    nodes"))
  assert_true(
    open_sql.contains(
      "SELECT\n    *\n  FROM\n    table_0\n  WHERE\n    id < 10",
    ),
  )

  // B1: inlining `let` wrapping an open-wildcard `loop` (derive + closed select, and trailing sort + filter)
  let b1_derive =
    #|let r = (from nodes | loop (filter id < 10) | derive { tag = 1 })
    #|from r
    #|select { id, tag }
  let b1_derive_sql = compile_prql_ok(b1_derive, options=s_opts)
  assert_true(b1_derive_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(b1_derive_sql.contains("1 AS tag"))

  let b1_sort =
    #|let r = (from nodes | loop (filter id < 10) | sort id)
    #|from r
    #|filter dept_id == 5
  let b1_sort_sql = compile_prql_ok(b1_sort, options=s_opts)
  assert_true(b1_sort_sql.contains("WHERE\n  dept_id = 5"))

  // B2: open-wildcard `loop` composed with `append` + `sort id` (SQLite/Generic) and `filter id > 5` (Generic)
  let b2_sort_sql = compile_prql_ok(
    "from nodes | loop (filter id < 10) | append other_nodes | sort id",
    options=s_opts,
  )
  assert_true(b2_sort_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(b2_sort_sql.contains("ORDER BY\n  id"))

  let b2_filter_g = compile_prql_ok(
    "from nodes | loop (filter id < 10) | append other_nodes | filter id > 5",
    options=g_opts,
  )
  assert_true(b2_filter_g.contains("WHERE\n  id > 5"))

  let b2_inlined_let_sort =
    #|let r = (from nodes | loop (filter id < 10) | sort id)
    #|from r
    #|append other_nodes
    #|sort id
  let b2_inlined_sql = compile_prql_ok(b2_inlined_let_sort, options=s_opts)
  assert_true(b2_inlined_sql.contains("ORDER BY\n  id"))

  // Open-wildcard `loop` rejects adding/replacing columns or mixing Wildcard + Single
  let _ = compile_prql_err(
    "from nodes | derive { d = 0 } | loop (filter d < 3)",
    UnsupportedFeature,
    options=g_opts,
  )
  let _ = compile_prql_err(
    "from nodes | loop (derive { x = 1 })",
    UnsupportedFeature,
    options=g_opts,
  )
  let _ = compile_prql_err(
    "from nodes | loop (select { id = id + 1 })",
    UnsupportedFeature,
    options=g_opts,
  )
  let _ = compile_prql_err(
    "from nodes | loop (join other (this.id == other.id))",
    UnsupportedFeature,
    options=g_opts,
  )

  // B3: `step` `join` right-hand table guards:
  //   1) `force_alias_extra` prevents shadowing derived column when right-hand table has `Wildcard + Single`
  let b3_shadow =
    #|let e2 = (from employees | derive { id = id + 0 })
    #|from employees
    #|filter manager_id == null
    #|select { id = id + 0, depth = 0 }
    #|loop (
    #|  join e=e2 (this.id == e.manager_id)
    #|  select { id = e.id, depth = depth + 1 }
    #|)
  let b3_shadow_sql = compile_prql_ok(b3_shadow, options=s_opts)
  assert_true(b3_shadow_sql.contains("id + 0 AS _mp_expr_0"))
  assert_true(b3_shadow_sql.contains("e._mp_expr_0"))

  //   2) trailing untaken `sort` on right-hand joined helper inside `loop` -> UnsupportedFeature
  let _ = compile_prql_err(
    "let e2 = (from employees | sort id)\nfrom employees | select { id, depth = 0 } | loop (join e=e2 (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    UnsupportedFeature,
    options=g_opts,
  )
  //   3) wildcard + window on right-hand joined helper inside `loop` -> UnsupportedFeature
  let _ = compile_prql_err(
    "let e2 = (from employees | window sort:id (derive { rn = row_number this }))\nfrom employees | select { id, depth = 0 } | loop (join e=e2 (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    UnsupportedFeature,
    options=g_opts,
  )

  // B4: Case-insensitive duplicate column names in 1-row Literal loop base & multi-row Literal CTE.
  // SQLite cannot expose both `a` and `A` in a final public projection, so consumers
  // rename them explicitly while the internal recursive CTE keeps distinct physical names.
  let b4_single =
    #|from [{a = 1, A = 2}]
    #|loop (filter a < 3 | select { a = a + 1, A = A + 10 })
    #|select { low = a, high = A }
  let b4_single_sql = compile_prql_ok(b4_single, options=s_opts)
  assert_true(b4_single_sql.contains("2 AS _expr_0"))
  assert_true(b4_single_sql.contains("_expr_0 + 10"))
  assert_true(b4_single_sql.contains("a AS low"))
  assert_true(b4_single_sql.contains("_expr_0 AS high"))
  let b4_direct =
    #|from [{a = 1, A = 2}]
    #|loop (filter a < 3 | select { a = a + 1, A = A + 10 })
  let _ = compile_prql_err(b4_direct, TargetIdentifierCollision, options=s_opts)

  let b4_multi =
    #|from [{a = 1, A = 2}, {a = 10, A = 20}]
    #|loop (filter a < 2 | select { a = a + 1, A = A + 10 })
    #|select { low = a, high = A }
  let b4_multi_sql = compile_prql_ok(b4_multi, options=s_opts)
  assert_true(b4_multi_sql.contains("2 AS _expr_0"))
  assert_true(b4_multi_sql.contains("_expr_0 + 10"))
  assert_true(b4_multi_sql.contains("a AS low"))
  assert_true(b4_multi_sql.contains("_expr_0 AS high"))

  // N5: `from e=employees | loop (join e=employees ...)` without prior filter (bare `From` reuse path)
  let n5_src =
    #|let e = (from employees | select { id, depth = 0 })
    #|from e
    #|loop (
    #|  join e=employees (this.id == e.manager_id)
    #|  select { id = e.id, depth = depth + 1 }
    #|)
  let n5_sql = compile_prql_ok(n5_src, options=s_opts)
  assert_true(n5_sql.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(
    n5_sql.contains("JOIN employees AS e ON table_1.id = e.manager_id"),
  )
}

///|
test "Commit 7: SQLite affinity fixed-point, lost_affinity guards, collation, volatile SString B5/N1, and max_cte_count" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // 1. SQLite RealAffinity protection: `t_real.x` + 64-bit integer literal in step wraps BOTH arms in `+(...)`
  let real_src =
    #|from t_real
    #|select { x, d = 0 }
    #|loop (filter d < 1 | select { x = 9007199254740993, d = d + 1 })
  let real_s_sql = compile_prql_ok(real_src, options=s_opts)
  assert_true(real_s_sql.contains("+(x) AS x"))
  assert_true(real_s_sql.contains("+(9007199254740993)"))
  assert_false(real_s_sql.contains("+(0)"))
  // Generic emits no `+(...)`
  let real_g_sql = compile_prql_ok(real_src, options=g_opts)
  assert_false(real_g_sql.contains("+("))

  // 2. Multi-column swap fixed-point (`t_real.x`, `y = 9007199254740993` swapped in step): BOTH wrapped!
  let swap_src =
    #|from t_real
    #|select { x, y = 9007199254740993, d = 0 }
    #|loop (filter d < 1 | select { x = y, y = x, d = d + 1 })
  let swap_sql = compile_prql_ok(swap_src, options=s_opts)
  assert_true(swap_sql.contains("+(x) AS x"))
  assert_true(swap_sql.contains("+(9007199254740993) AS y"))
  assert_true(swap_sql.contains("+(y)"))
  assert_true(swap_sql.contains("+(x)"))

  // 3. `lost_affinity` rejection INSIDE `step` AND downstream on SQLite (while Generic allows it)
  let lost_in_step =
    #|from t_int
    #|select { x, d = 0 }
    #|loop (filter d < 1 && x == '1' | select { x = 2, d = d + 1 })
  let err_step = compile_prql_err(
    lost_in_step,
    UnsupportedFeature,
    options=s_opts,
  )
  assert_true(err_step.message.contains("append`/`loop"))
  let _ = compile_prql_ok(lost_in_step, options=g_opts)

  let lost_in_join =
    #|from [{ id = 1, depth = 0 }]
    #|loop (join e=employees (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })
  let _ = compile_prql_err(lost_in_join, UnsupportedFeature, options=s_opts)
  let _ = compile_prql_ok(lost_in_join, options=g_opts)

  // Explicit `| as int` cast on both arms resolves SQLite affinity cleanly without `+(...)`
  let cast_ok_src =
    #|from [{ id = (1 | as int), depth = 0 }]
    #|loop (join e=employees (this.id == e.manager_id) | select { id = (e.id | as int), depth = depth + 1 })
  let cast_ok_sql = compile_prql_ok(cast_ok_src, options=s_opts)
  assert_false(cast_ok_sql.contains("+("))

  // Downstream `lost_affinity` rejection on SQLite
  let _ = compile_prql_err(
    "from t_real | select { x, d = 0 } | loop (filter d < 1 | select { x = 1, d = d + 1 }) | filter x == '1'",
    UnsupportedFeature,
    options=s_opts,
  )

  // 4. Volatile `SString` B5 rejections inside `loop` step:
  //   4a. Multi-ref `SString` compute across `select` / `filter` / `join`
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (filter n < 3 | derive { t = s\"tick()\" } | select { n = n + t + t })",
    UnsupportedFeature,
    options=s_opts,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (derive { t = s\"tick()\" } | filter t > 0 && n < 3 | select { n = n + t })",
    UnsupportedFeature,
    options=s_opts,
  )
  //   4b. `SString` filter before `join` inside `step`
  let _ = compile_prql_err(
    "from employees | select { id, depth = 0 } | loop (filter s\"tick()\" > 0 | join e=employees (this.id == e.manager_id) | select { id = e.id, depth = depth + 1 })",
    UnsupportedFeature,
    options=s_opts,
  )
  //   4c. `SString` compute defined before `join` and projected/referenced across `join`
  let _ = compile_prql_err(
    "from employees | select { id, depth = 0 } | loop (derive { t = s\"tick()\" } | join e=employees (this.id == e.manager_id) | select { id = e.id, depth = t })",
    UnsupportedFeature,
    options=s_opts,
  )
  //   4d. `SString` compute defined between Join #1 and Join #2 and projected across Join #2
  let _ = compile_prql_err(
    "from employees | select { id, depth = 0 } | loop (join e=employees (this.id == e.manager_id) | derive { t = s\"tick()\" } | join d=departments (e.dept_id == d.id) | select { id = e.id, depth = t })",
    UnsupportedFeature,
    options=s_opts,
  )

  // 5. N1 & CoroutineUnmatSString:
  //   5a. Bare `v = 0` (`KnownNone`) + `v = s"tick()"` (`Unknown`) is rejected on SQLite
  //       (`lost_affinity` + opaque `SString`) while succeeding on Generic; with matching
  //       `KnownNone` (`s"tick()" + 0`) or explicit cast (`| as int`), SQLite accepts it:
  //       single scan needs NO outer barrier, while outer `JOIN` pins a branch-local `AS MATERIALIZED`!
  let _ = compile_prql_err(
    "from [{n = 1, v = 0}] | loop (filter n < 3 | select { n = n + 1, v = s\"tick()\" })",
    UnsupportedFeature,
    options=s_opts,
  )
  let _ = compile_prql_ok(
    "from [{n = 1, v = 0}] | loop (filter n < 3 | select { n = n + 1, v = s\"tick()\" })",
    options=g_opts,
  )
  let vol_single = compile_prql_ok(
    "from [{n = 1, v = 0}] | loop (filter n < 3 | select { n = n + 1, v = s\"tick()\" + 0 })",
    options=s_opts,
  )
  assert_false(vol_single.contains("AS MATERIALIZED"))

  let vol_joined = compile_prql_ok(
    "from two_rows | join r=(from [{n = 1, v = 0}] | loop (filter n < 3 | select { n = n + 1, v = s\"tick()\" + 0 })) (true) | select { two_rows.id, r.n, r.v }",
    options=s_opts,
  )
  assert_true(vol_joined.contains("WITH RECURSIVE table_0 AS ("))
  assert_true(vol_joined.contains("AS MATERIALIZED ("))

  let vol_join_on = compile_prql_ok(
    "from two_rows | join r=(from employees | select { id, depth = 0 } | loop (filter depth < 1 | join e=employees (this.id == e.manager_id && s\"tick()\" > 0) | select { id = e.id, depth = depth + 1 })) (true) | select { two_rows.id, r.id }",
    options=s_opts,
  )
  assert_true(vol_join_on.contains("AS MATERIALIZED ("))

  //   5b. Volatile joined helper inside `step` is pinned `AS MATERIALIZED` BEFORE `rec_cte`
  let vol_helper =
    #|let h = (from employees | derive { tag = s"tick()" } | select { id, manager_id, tag })
    #|from employees
    #|filter manager_id == null
    #|select { id, depth = 0 }
    #|loop (
    #|  join e=h (this.id == e.manager_id)
    #|  select { id = e.id, depth = depth + 1 }
    #|)
  let vol_helper_sql = compile_prql_ok(vol_helper, options=s_opts)
  assert_true(
    vol_helper_sql.contains("WITH RECURSIVE table_0 AS MATERIALIZED ("),
  )
  assert_true(vol_helper_sql.contains("table_1 AS ("))

  // 6. Exact `max_cte_count` enforcement (`N` passes, `N - 1` fails with `CteLimitExceeded`)
  let lim1_opts : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 1, },
  }
  let lim0_opts : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 0, },
  }
  let _ = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 5 | select { n = n + 1 })",
    options=lim1_opts,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (filter n < 5 | select { n = n + 1 })",
    CteLimitExceeded,
    options=lim0_opts,
  )
  // Multi-row literal base uses 2 CTEs (table_0 precursor + table_1 recursive) -> 1 fails, 2 passes
  let lim2_opts : @sql.CompileOptions = {
    ..s_opts,
    limits: { ..@rq.CompileLimits::default(), max_cte_count: 2, },
  }
  let _ = compile_prql_err(
    "from [{n = 1}, {n = 2}] | loop (filter n < 5 | select { n = n + 1 })",
    CteLimitExceeded,
    options=lim1_opts,
  )
  let _ = compile_prql_ok(
    "from [{n = 1}, {n = 2}] | loop (filter n < 5 | select { n = n + 1 })",
    options=lim2_opts,
  )
}

///|
test "Commit 7: Hand-crafted malformed Loop RQ defense (B6 & N3)" {
  let z = @syntax.Span::new(0, 0)
  let g_opts = @sql.CompileOptions::for_dialect(Generic)

  // 1. Standalone root `Query.relation.kind == Loop` compiles cleanly (`enclosing_decl_id = None`)
  let root_loop_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: None,
        relation: {
          kind: Literal(["n"], [[{ kind: Literal(Int("1")), span: z, }]]),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: z, },
      { id: 1, name: Some("n"), origin: TableColumn(99, 1, "n"), span: z, },
      {
        id: 2,
        name: Some("n"),
        origin: Computed({ kind: Literal(Int("0")), span: z, }, Derived),
        span: z,
      },
    ],
    relation: {
      kind: Loop(
        { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
        { id: 1, source: 99, columns: [(Single(Some("n")), 1)], name: None, },
        [
          From({
            id: 1,
            source: 99,
            columns: [(Single(Some("n")), 1)],
            name: None,
          }),
          Filter({
            kind: Binary(Lt, { kind: ColumnRef(1), span: z, }, {
              kind: Literal(Int("3")),
              span: z,
            }),
            span: z,
          }),
          Compute({
            id: 2,
            expr: {
              kind: Binary(Add, { kind: ColumnRef(1), span: z, }, {
                kind: Literal(Int("1")),
                span: z,
              }),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("n"),
            span: z,
          }),
          Select([2]),
        ],
      ),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(root_loop_q, options=g_opts) is Ok(root_loop_sql) else {
    fail("expected standalone root Loop query to compile")
  }
  assert_true(root_loop_sql.contains("WITH RECURSIVE table_0 AS ("))

  // 2. Cyclic `LoopCol` column origin -> InvalidIr
  let cyclic_col_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: None,
        relation: {
          kind: Literal(["n"], [[{ kind: Literal(Int("1")), span: z, }]]),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: false,
      },
      {
        id: 1,
        name: None,
        relation: {
          kind: Loop(
            { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
            { id: 1, source: 1, columns: [(Single(Some("n")), 1)], name: None, },
            [
              From({
                id: 1,
                source: 1,
                columns: [(Single(Some("n")), 1)],
                name: None,
              }),
              Select([1]),
            ],
          ),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: z, },
      { id: 1, name: Some("n"), origin: TableColumn(1, 1, "n"), span: z, },
      { id: 2, name: Some("n"), origin: LoopCol(2, 1), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 2,
          source: 1,
          columns: [(Single(Some("n")), 2)],
          name: None,
        }),
        Select([2]),
      ]),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(cyclic_col_q, options=g_opts) is Err(cyc_col_err) else {
    fail("expected InvalidIr for cyclic LoopCol")
  }
  assert_eq(cyc_col_err.code, InvalidIr)

  // 3. Cyclic `Loop -> anonymous Pipeline -> Loop` table decl -> InvalidIr (no stack overflow)
  let cyc_tbl_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: None,
        relation: {
          kind: Pipeline([
            From({
              id: 2,
              source: 1,
              columns: [(Single(Some("n")), 2)],
              name: None,
            }),
            Select([2]),
          ]),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: false,
      },
      {
        id: 1,
        name: None,
        relation: {
          kind: Loop(
            { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
            { id: 1, source: 1, columns: [(Single(Some("n")), 1)], name: None, },
            [
              From({
                id: 1,
                source: 1,
                columns: [(Single(Some("n")), 1)],
                name: None,
              }),
              Select([1]),
            ],
          ),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: z, },
      { id: 1, name: Some("n"), origin: TableColumn(1, 1, "n"), span: z, },
      { id: 2, name: Some("n"), origin: LoopCol(0, 1), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 3,
          source: 1,
          columns: [(Single(Some("n")), 2)],
          name: None,
        }),
        Select([2]),
      ]),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(cyc_tbl_q, options=g_opts) is Err(cyc_tbl_err) else {
    fail("expected InvalidIr for cyclic Loop -> Pipeline -> Loop")
  }
  assert_eq(cyc_tbl_err.code, InvalidIr)

  // 4. Direct self-join referencing recursive `loop` table inside `step` -> UnsupportedFeature
  let self_join_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: None,
        relation: {
          kind: Literal(["n"], [[{ kind: Literal(Int("1")), span: z, }]]),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: false,
      },
      {
        id: 1,
        name: None,
        relation: {
          kind: Loop(
            { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
            { id: 1, source: 1, columns: [(Single(Some("n")), 1)], name: None, },
            [
              From({
                id: 1,
                source: 1,
                columns: [(Single(Some("n")), 1)],
                name: None,
              }),
              Join(
                Inner,
                {
                  id: 2,
                  source: 1,
                  columns: [(Single(Some("n")), 2)],
                  name: Some("r2"),
                },
                {
                  kind: Binary(Eq, { kind: ColumnRef(1), span: z, }, {
                    kind: ColumnRef(2),
                    span: z,
                  }),
                  span: z,
                },
                z,
              ),
              Select([1]),
            ],
          ),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: z, },
      { id: 1, name: Some("n"), origin: TableColumn(1, 1, "n"), span: z, },
      { id: 2, name: Some("n"), origin: TableColumn(1, 2, "n"), span: z, },
      { id: 3, name: Some("n"), origin: LoopCol(0, 1), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 3,
          source: 1,
          columns: [(Single(Some("n")), 3)],
          name: None,
        }),
        Select([3]),
      ]),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(self_join_q, options=g_opts) is Err(sj_err) else {
    fail("expected UnsupportedFeature for recursive self-join in step")
  }
  assert_eq(sj_err.code, UnsupportedFeature)

  // 5. N3: Intermediate `Select` inside `step`:
  //   5a. Preserves compute expansion of a dropped base column (`c2 = n + 1`, `Select([c2])`, `Select([c2])`)
  //   5b. Rejects direct reference to a column dropped by the intermediate `Select`
  let mid_sel_ok_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: None,
        relation: {
          kind: Literal(["n"], [[{ kind: Literal(Int("1")), span: z, }]]),
          columns: [Single(Some("n"))],
          span: z,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: z, },
      { id: 1, name: Some("n"), origin: TableColumn(99, 1, "n"), span: z, },
      {
        id: 2,
        name: Some("n"),
        origin: Computed({ kind: Literal(Int("0")), span: z, }, Derived),
        span: z,
      },
      {
        id: 3,
        name: Some("n"),
        origin: Computed({ kind: Literal(Int("0")), span: z, }, Derived),
        span: z,
      },
    ],
    relation: {
      kind: Loop(
        { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
        { id: 1, source: 99, columns: [(Single(Some("n")), 1)], name: None, },
        [
          From({
            id: 1,
            source: 99,
            columns: [(Single(Some("n")), 1)],
            name: None,
          }),
          Compute({
            id: 2,
            expr: {
              kind: Binary(Add, { kind: ColumnRef(1), span: z, }, {
                kind: Literal(Int("1")),
                span: z,
              }),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("n"),
            span: z,
          }),
          Select([2]),
          Compute({
            id: 3,
            expr: {
              kind: Binary(Add, { kind: ColumnRef(2), span: z, }, {
                kind: Literal(Int("10")),
                span: z,
              }),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("n"),
            span: z,
          }),
          Select([3]),
        ],
      ),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(mid_sel_ok_q, options=g_opts) is Ok(mid_ok_sql) else {
    fail("expected intermediate Select compute expansion to succeed")
  }
  assert_true(mid_ok_sql.contains("n + 1 + 10"))

  let mid_sel_bad_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: mid_sel_ok_q.tables,
    columns: mid_sel_ok_q.columns,
    relation: {
      kind: Loop(
        { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
        { id: 1, source: 99, columns: [(Single(Some("n")), 1)], name: None, },
        [
          From({
            id: 1,
            source: 99,
            columns: [(Single(Some("n")), 1)],
            name: None,
          }),
          Compute({
            id: 2,
            expr: {
              kind: Binary(Add, { kind: ColumnRef(1), span: z, }, {
                kind: Literal(Int("1")),
                span: z,
              }),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("n"),
            span: z,
          }),
          Select([2]),
          // Direct reference to cid 1 dropped by intermediate Select([2]) -> InvalidIr
          Filter({
            kind: Binary(Lt, { kind: ColumnRef(1), span: z, }, {
              kind: Literal(Int("5")),
              span: z,
            }),
            span: z,
          }),
          Select([2]),
        ],
      ),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(mid_sel_bad_q, options=g_opts) is Err(mid_bad_err) else {
    fail(
      "expected InvalidIr for referencing column dropped by intermediate Select",
    )
  }
  assert_eq(mid_bad_err.code, InvalidIr)

  // 6. Dead `Compute` containing aggregate/window builtin inside `step` -> InvalidIr
  let dead_agg_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: mid_sel_ok_q.tables,
    columns: mid_sel_ok_q.columns,
    relation: {
      kind: Loop(
        { id: 0, source: 0, columns: [(Single(Some("n")), 0)], name: None, },
        { id: 1, source: 99, columns: [(Single(Some("n")), 1)], name: None, },
        [
          From({
            id: 1,
            source: 99,
            columns: [(Single(Some("n")), 1)],
            name: None,
          }),
          Compute({
            id: 2,
            expr: {
              kind: BuiltinCall("std.sum", [{ kind: ColumnRef(1), span: z, }]),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("dead"),
            span: z,
          }),
          Select([1]),
        ],
      ),
      columns: [Single(Some("n"))],
      span: z,
    },
  }
  guard @sql.compile_query(dead_agg_q, options=g_opts) is Err(dead_err) else {
    fail("expected InvalidIr for dead aggregate builtin inside step Compute")
  }
  assert_eq(dead_err.code, InvalidIr)
}

///|
test "Commit 7: Stage 2 c7-auditor regressions (B-1 open lost_affinity, B-2 shadow LoopCol/SetOp, B-3 JOIN ON & sort-take SString, B-4 named let sort cache)" {
  let g_opts = @sql.CompileOptions::for_dialect(Generic)
  let s_opts = @sql.CompileOptions::for_dialect(Sqlite)

  // B-1: Open-wildcard `loop` joining a `lost_affinity` helper CTE MUST still enforce
  // `check_sqlite_lost_affinity_expr` on `JOIN ON`, `WHERE`, `Compute`, `in`, and `SString` on SQLite.
  let b1_cases = [
    "let h = (from t_int | select { x } | append (from t_txt | select { x }))\nfrom nodes | loop (filter id < 0 | join h (this.id == h.x) | select !{h.x})",
    "let h = (from t_int | select { x } | append (from t_txt | select { x }))\nfrom nodes | loop (filter id < 0 | join h (true) | filter h.x == '1' | select !{h.x})",
    "let h = (from t_int | select { x } | append (from t_txt | select { x }))\nfrom nodes | loop (filter id < 0 | join h (true) | derive { f = h.x == '1' } | filter f | select !{h.x, f})",
    "let h = (from t_int | select { x } | append (from t_txt | select { x }))\nfrom nodes | loop (filter id < 0 | join h (true) | filter s\"h.x = '1'\" | select !{h.x})",
    "let h = (from t_int | select { x } | append (from t_txt | select { x }))\nfrom nodes | loop (filter id < 0 | join h (true) | filter (h.x | in ['1', '2']) | select !{h.x})",
  ]
  for src in b1_cases {
    let _ = compile_prql_err(src, UnsupportedFeature, options=s_opts)
    let _ = compile_prql_ok(src, options=g_opts)
  }

  // B-2: `open_consumer_must_inline_table_decl` detects shadowing columns with `LoopCol` or `SetOp` origin:
  //   - open `join` with shadowing `let` wrapping open `loop` (or `append`) rejects with `UnsupportedFeature`
  let _ = compile_prql_err(
    "let r = (from nodes | loop (filter id < 0) | derive { id = id + 100 })\nfrom other | join r (other.dept_id == r.dept_id)",
    UnsupportedFeature,
    options=s_opts,
  )
  let _ = compile_prql_err(
    "let r = (from nodes | append other_nodes | derive { id = id + 100 })\nfrom other | join r (other.dept_id == r.dept_id)",
    UnsupportedFeature,
    options=g_opts,
  )
  //   - open `from r` keeps the overwritten `id` plus wildcard in final output:
  //     Batch 1D reports schema_required_for_overwrite instead of an unsafe duplicate-column CTE
  let _ = compile_prql_err(
    "let r = (from nodes | loop (filter id < 0) | derive { id = id + 100 })\nfrom r | filter dept_id == 10",
    SchemaRequiredForOverwrite,
    options=s_opts,
  )

  // B-3: SQLite `JOIN ON` containing `SString` and `sort s"..." | take 1` base propagate `unmat_sstring` / materialize
  let b3_join_on_loop = compile_prql_ok(
    "from two_rows | join r=(from one_row | join other (one_row.id == other.id && s\"tick()\" > 0) | select { one_row.id, d = 0 } | loop (filter d < 1 | select { id, d = d + 1 })) (true) | select { two_rows.id, r.id, r.d }",
    options=s_opts,
  )
  assert_true(b3_join_on_loop.contains("AS MATERIALIZED ("))

  let b3_join_on_plain = compile_prql_ok(
    "from two_rows | join r=(from one_row | join other (one_row.id == other.id && s\"tick()\" > 0) | select { one_row.id }) (true) | select { two_rows.id, r.id }",
    options=s_opts,
  )
  assert_true(b3_join_on_plain.contains("AS MATERIALIZED ("))

  let b3_sort_take_loop = compile_prql_ok(
    "from two_rows | join r=(from one_row | sort s\"tick()\" | take 1 | select { id } | loop (filter id < 0 | select { id })) (true) | select { two_rows.id, r.id }",
    options=s_opts,
  )
  assert_true(b3_sort_take_loop.contains("AS MATERIALIZED ("))

  // B-3b: `sort s"tick()" | take 1 | filter id > 0 | select { id } | loop (...)` materializes
  // the LIMIT CTE directly (`table_0 AS MATERIALIZED`) so SQLite cannot flatten it and double-evaluate `tick()`.
  let b3b_sort_take_filter_loop = compile_prql_ok(
    "from two_rows | join r=(from one_row | sort s\"tick()\" | take 1 | filter id > 0 | select { id } | loop (filter id < 0 | select { id })) (true) | select { two_rows.id, r.id }",
    options=s_opts,
  )
  assert_true(
    b3b_sort_take_filter_loop.contains(
      "WITH RECURSIVE table_0 AS MATERIALIZED (",
    ),
  )

  // B-4: Named `let` base with `sort | take | derive` (or `sort`) reused by two `loop`s shares ONE cached CTE
  let b4_reused_sort_take =
    #|let base = (from one_row | sort id | take 1 | derive { v = s"tick()" + 0 } | select { id = id + 0, v })
    #|let r1 = (from base | loop (filter id < 0 | select { id = id + 1, v }))
    #|let r2 = (from base | loop (filter id < 0 | select { id = id + 1, v }))
    #|from r1 | join r2 (r1.id == r2.id) | select { r1.id, v1 = r1.v, v2 = r2.v }
  let b4_sql = compile_prql_ok(b4_reused_sort_take, options=s_opts)
  assert_true(b4_sql.contains("AS MATERIALIZED ("))
  // Reusing `base` must NOT duplicate `ORDER BY id LIMIT 1` into two separate CTEs (6 CTEs total, not 8).
  assert_false(b4_sql.contains("table_6"))

  let b4_reused_plain_sort =
    #|let base = (from one_row | sort id | derive { v = s"tick()" + 0 } | select { id = id + 0, v })
    #|let r1 = (from base | loop (filter id < 0 | select { id = id + 1, v }))
    #|let r2 = (from base | loop (filter id < 0 | select { id = id + 1, v }))
    #|from r1 | join r2 (r1.id == r2.id) | select { r1.id, v1 = r1.v, v2 = r2.v }
  let b4_plain_sql = compile_prql_ok(b4_reused_plain_sort, options=s_opts)
  assert_true(b4_plain_sql.contains("AS MATERIALIZED ("))
  assert_false(b4_plain_sql.contains("table_5"))
}

///|
test "Commit 8: 7-dialect identifier quoting, string escaping, injection safety, and params" {
  // Backtick dialects (MySQL, ClickHouse, BigQuery) vs double-quote dialects (Generic, SQLite, Postgres, DuckDB)
  let ident_src =
    #|from `My Schema`.`order`
    #|select { `First Name`, rank, struct, prewhere, ilike, pivot }
  let pg_sql = compile_prql_ok(
    ident_src,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_eq(
    pg_sql,
    (
      #|SELECT
      #|  "First Name",
      #|  rank,
      #|  struct,
      #|  prewhere,
      #|  "ilike",
      #|  pivot
      #|FROM
      #|  "My Schema"."order" AS "order"
    ),
  )
  let my_sql = compile_prql_ok(
    ident_src,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_eq(
    my_sql,
    (
      #|SELECT
      #|  `First Name`,
      #|  `rank`,
      #|  struct,
      #|  prewhere,
      #|  ilike,
      #|  pivot
      #|FROM
      #|  `My Schema`.`order` AS `order`
    ),
  )
  let duck_sql = compile_prql_ok(
    ident_src,
    options=@sql.CompileOptions::for_dialect(Duckdb),
  )
  assert_eq(
    duck_sql,
    (
      #|SELECT
      #|  "First Name",
      #|  rank,
      #|  struct,
      #|  prewhere,
      #|  "ilike",
      #|  "pivot"
      #|FROM
      #|  "My Schema"."order" AS "order"
    ),
  )
  let ch_sql = compile_prql_ok(
    ident_src,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_sql,
    (
      #|SELECT
      #|  `First Name`,
      #|  rank,
      #|  struct,
      #|  `prewhere`,
      #|  `ilike`,
      #|  pivot
      #|FROM
      #|  `My Schema`.`order` AS `order`
    ),
  )
  let bq_sql = compile_prql_ok(
    ident_src,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_eq(
    bq_sql,
    (
      #|SELECT
      #|  `First Name`,
      #|  rank,
      #|  `struct`,
      #|  prewhere,
      #|  ilike,
      #|  pivot
      #|FROM
      #|  `My Schema`.`order` AS `order`
    ),
  )

  // String literal session-mode-independent escaping per dialect
  let plain_quote_src =
    #|from t
    #|select { s = "O'Brien" }
  assert_eq(
    compile_prql_ok(
      plain_quote_src,
      options=@sql.CompileOptions::for_dialect(Postgres),
    ),
    "SELECT\n  'O''Brien' AS s\nFROM\n  t",
  )
  assert_eq(
    compile_prql_ok(
      plain_quote_src,
      options=@sql.CompileOptions::for_dialect(Mysql),
    ),
    "SELECT\n  'O''Brien' AS s\nFROM\n  t",
  )
  let str_src =
    #|from t
    #|select { s = "it's \\path\n" }
  assert_eq(
    compile_prql_ok(str_src, options=@sql.CompileOptions::for_dialect(Postgres)),
    "SELECT\n  E'it''s \\\\path\\n' AS s\nFROM\n  t",
  )
  assert_eq(
    compile_prql_ok(str_src, options=@sql.CompileOptions::for_dialect(Mysql)),
    "SELECT\n  CONVERT(X'69742773205C706174680A' USING utf8mb4) AS s\nFROM\n  t",
  )
  assert_eq(
    compile_prql_ok(
      str_src,
      options=@sql.CompileOptions::for_dialect(Clickhouse),
    ),
    "SELECT\n  'it\\'s \\\\path\\n' AS s\nFROM\n  t",
  )
  assert_eq(
    compile_prql_ok(str_src, options=@sql.CompileOptions::for_dialect(Bigquery)),
    "SELECT\n  'it\\'s \\\\path\\n' AS s\nFROM\n  t",
  )

  // Official reserved keywords (Postgres `current_role`, MySQL `accessible`)
  assert_eq(
    compile_prql_ok(
      "from t | select { current_role }",
      options=@sql.CompileOptions::for_dialect(Postgres),
    ),
    "SELECT\n  \"current_role\"\nFROM\n  t",
  )
  assert_eq(
    compile_prql_ok(
      "from accessible | select { id }",
      options=@sql.CompileOptions::for_dialect(Mysql),
    ),
    "SELECT\n  id\nFROM\n  `accessible`",
  )
  assert_eq(
    compile_prql_ok(
      "from tablesample | select { tablesample }",
      options=@sql.CompileOptions::for_dialect(Mysql),
    ),
    "SELECT\n  `tablesample`\nFROM\n  `tablesample`",
  )

  // NUL string literal rejected on all 6 non-SQLite dialects (including validate_only inside count)
  let nul_src = "from t | aggregate { n = count \"a\\u{0000}b\" }"
  let non_sq : Array[@sql.Dialect] = [
    Generic,
    Postgres,
    Mysql,
    Duckdb,
    Clickhouse,
    Bigquery,
  ]
  for d in non_sq {
    let _ = compile_prql_err(
      nul_src,
      UnsupportedExpression,
      options=@sql.CompileOptions::for_dialect(d),
    )
  }

  // BigQuery `@param`, Postgres 1-based positional `$1`/`$2`, and MySQL/ClickHouse param rejections
  let bq_param = compile_prql_ok(
    "from t | filter (x > $min_x && y < $min_x) | take $lim | select { x }",
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_eq(
    bq_param,
    (
      #|SELECT
      #|  x
      #|FROM
      #|  t
      #|WHERE
      #|  x > @min_x AND y < @min_x
      #|LIMIT @lim
    ),
  )
  let pg_param = compile_prql_ok(
    "from t | filter (x > $1 && y < $1) | take $65535 | select { x }",
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_eq(
    pg_param,
    (
      #|SELECT
      #|  x
      #|FROM
      #|  t
      #|WHERE
      #|  x > $1 AND y < $1
      #|LIMIT $65535
    ),
  )
  let _ = compile_prql_err(
    "from t | filter x > $min_x | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let _ = compile_prql_err(
    "from t | filter x > $0 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let _ = compile_prql_err(
    "from t | filter x > $65536 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let _ = compile_prql_err(
    "from t | take $65536 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  for d in [@sql.Dialect::Mysql, Clickhouse] {
    let _ = compile_prql_err(
      "from t | filter x > $min_x | select { x }",
      UnsupportedFeature,
      options=@sql.CompileOptions::for_dialect(d),
    )
    let _ = compile_prql_err(
      "from t | filter x > $1 | take $2 | select { x }",
      UnsupportedFeature,
      options=@sql.CompileOptions::for_dialect(d),
    )
  }
  let _ = compile_prql_err(
    "from t | filter x > $1 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  let _ = compile_prql_err(
    "from t | take $1 | select { x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  let _ = compile_prql_err(
    "from t | group k (sort x | take $1) | select { k, x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
}

///|
test "Commit 8: 7-dialect operators, precedence, casts, intervals, dates, and builtins" {
  // Operators: DivFloat, DivInt (+ precedence 2 * (a // b) and -(a // b)), Mod, Pow, Regex, FString concat
  let ops_src =
    #|from t
    #|select {
    #|  df = a / b,
    #|  di = a // b,
    #|  di_mul = 2 * (a // b),
    #|  di_neg = -(a // b),
    #|  md = a % b,
    #|  pw = a ** 2,
    #|  rx = (name ~= "^foo"),
    #|  ct = f"{name}-{id}",
    #|}
  let pg_ops = compile_prql_ok(
    ops_src,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_eq(
    pg_ops,
    (
      #|SELECT
      #|  CAST(a AS DOUBLE PRECISION) / b AS df,
      #|  CAST(DIV(CAST(a AS NUMERIC), CAST(b AS NUMERIC)) AS BIGINT) AS di,
      #|  2 * CAST(DIV(CAST(a AS NUMERIC), CAST(b AS NUMERIC)) AS BIGINT) AS di_mul,
      #|  -CAST(DIV(CAST(a AS NUMERIC), CAST(b AS NUMERIC)) AS BIGINT) AS di_neg,
      #|  a % b AS md,
      #|  POWER(a, 2) AS pw,
      #|  name ~ '^foo' AS rx,
      #|  CONCAT(name, '-', id) AS ct
      #|FROM
      #|  t
    ),
  )
  let my_ops = compile_prql_ok(
    ops_src,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_eq(
    my_ops,
    (
      #|SELECT
      #|  a / b AS df,
      #|  a DIV b AS di,
      #|  2 * (a DIV b) AS di_mul,
      #|  -(a DIV b) AS di_neg,
      #|  a % b AS md,
      #|  POWER(a, 2) AS pw,
      #|  REGEXP_LIKE(name, '^foo') AS rx,
      #|  CONCAT(name, '-', id) AS ct
      #|FROM
      #|  t
    ),
  )
  let duck_ops = compile_prql_ok(
    ops_src,
    options=@sql.CompileOptions::for_dialect(Duckdb),
  )
  assert_eq(
    duck_ops,
    (
      #|SELECT
      #|  a / b AS df,
      #|  CAST(TRUNC(a // b) AS BIGINT) AS di,
      #|  2 * CAST(TRUNC(a // b) AS BIGINT) AS di_mul,
      #|  -CAST(TRUNC(a // b) AS BIGINT) AS di_neg,
      #|  a % b AS md,
      #|  POWER(a, 2) AS pw,
      #|  REGEXP_MATCHES(name, '^foo') AS rx,
      #|  CONCAT(name, '-', id) AS ct
      #|FROM
      #|  t
    ),
  )
  let ch_ops = compile_prql_ok(
    ops_src,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_ops,
    (
      #|SELECT
      #|  a / b AS df,
      #|  intDiv(a, b) AS di,
      #|  2 * intDiv(a, b) AS di_mul,
      #|  -intDiv(a, b) AS di_neg,
      #|  a % b AS md,
      #|  POWER(a, 2) AS pw,
      #|  match(name, '^foo') AS rx,
      #|  CONCAT(name, '-', id) AS ct
      #|FROM
      #|  t
    ),
  )
  let bq_ops = compile_prql_ok(
    ops_src,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_eq(
    bq_ops,
    (
      #|SELECT
      #|  a / b AS df,
      #|  DIV(a, b) AS di,
      #|  2 * DIV(a, b) AS di_mul,
      #|  -DIV(a, b) AS di_neg,
      #|  MOD(a, b) AS md,
      #|  POWER(a, 2) AS pw,
      #|  REGEXP_CONTAINS(name, '^foo') AS rx,
      #|  CONCAT(name, '-', id) AS ct
      #|FROM
      #|  t
    ),
  )
  // 64-bit integer precision (`2^53+1`, `INT64_MAX`, negative toward zero) + BigQuery float fallback
  let int64_div_src =
    #|from t
    #|select {
    #|  big = 9007199254740993 // 1,
    #|  max64 = 9223372036854775807 // 1,
    #|  neg = -9 // 4,
    #|  flt = 5.5 // 2.0,
    #|}
  assert_eq(
    compile_prql_ok(
      int64_div_src,
      options=@sql.CompileOptions::for_dialect(Postgres),
    ),
    (
      #|SELECT
      #|  CAST(DIV(CAST(9007199254740993 AS NUMERIC), CAST(1 AS NUMERIC)) AS BIGINT) AS big,
      #|  CAST(DIV(CAST(9223372036854775807 AS NUMERIC), CAST(1 AS NUMERIC)) AS BIGINT) AS max64,
      #|  CAST(DIV(CAST(-9 AS NUMERIC), CAST(4 AS NUMERIC)) AS BIGINT) AS neg,
      #|  CAST(DIV(CAST(5.5 AS NUMERIC), CAST(2.0 AS NUMERIC)) AS BIGINT) AS flt
      #|FROM
      #|  t
    ),
  )
  assert_eq(
    compile_prql_ok(
      int64_div_src,
      options=@sql.CompileOptions::for_dialect(Bigquery),
    ),
    (
      #|SELECT
      #|  DIV(9007199254740993, 1) AS big,
      #|  DIV(9223372036854775807, 1) AS max64,
      #|  DIV(-9, 4) AS neg,
      #|  CAST(TRUNC(5.5 / 2.0) AS INT64) AS flt
      #|FROM
      #|  t
    ),
  )
  // DuckDB & BigQuery float-provenance DivInt across CTEs, Literal tables, casts, and builtins (while keeping 64-bit ints exact)
  let cte_float_div_src = "from [{v = 1.5}] | select { q = v // 1 }"
  assert_true(
    compile_prql_ok(
      cte_float_div_src,
      options=@sql.CompileOptions::for_dialect(Bigquery),
    ).contains("CAST(TRUNC(v / 1) AS INT64) AS q"),
  )
  assert_true(
    compile_prql_ok(
      cte_float_div_src,
      options=@sql.CompileOptions::for_dialect(Duckdb),
    ).contains("CAST(TRUNC(v // 1) AS BIGINT) AS q"),
  )
  let bi_float_div_src =
    #|from t
    #|select {
    #|  sq = (9.0 | math.sqrt) // 2,
    #|  cf = (5 | as float) // 2,
    #|  co = (coalesce (x | as float) 0) // 2,
    #|  fl = (5 | math.floor) // 2,
    #|  big = 9007199254740993 // 1,
    #|}
  assert_eq(
    compile_prql_ok(
      bi_float_div_src,
      options=@sql.CompileOptions::for_dialect(Bigquery),
    ),
    (
      #|SELECT
      #|  CAST(TRUNC(SQRT(9.0) / 2) AS INT64) AS sq,
      #|  CAST(TRUNC(CAST(5 AS FLOAT64) / 2) AS INT64) AS cf,
      #|  CAST(TRUNC(COALESCE(CAST(x AS FLOAT64), 0) / 2) AS INT64) AS co,
      #|  CAST(TRUNC(FLOOR(5) / 2) AS INT64) AS fl,
      #|  DIV(9007199254740993, 1) AS big
      #|FROM
      #|  t
    ),
  )
  assert_eq(
    compile_prql_ok(
      bi_float_div_src,
      options=@sql.CompileOptions::for_dialect(Duckdb),
    ),
    (
      #|SELECT
      #|  CAST(TRUNC(SQRT(9.0) // 2) AS BIGINT) AS sq,
      #|  CAST(TRUNC(CAST(5 AS FLOAT) // 2) AS BIGINT) AS cf,
      #|  CAST(TRUNC(COALESCE(CAST(x AS FLOAT), 0) // 2) AS BIGINT) AS co,
      #|  CAST(TRUNC(FLOOR(5) // 2) AS BIGINT) AS fl,
      #|  CAST(TRUNC(9007199254740993 // 1) AS BIGINT) AS big
      #|FROM
      #|  t
    ),
  )

  // Builtins: text.{length, extract, contains, starts_with, ends_with}, math.round (PG 2-arg NUMERIC cast), date.to_text
  let bi_src =
    #|from t
    #|select {
    #|  ln = (name | text.length),
    #|  ex = (name | text.extract 1 3),
    #|  ct = (name | text.contains "ab"),
    #|  sw = (name | text.starts_with "ab"),
    #|  ew = (name | text.ends_with "yz"),
    #|  r1 = (score | math.round),
    #|  r2 = (score | math.round 2),
    #|  dt = (ts | date.to_text "%Y-%m-%d"),
    #|}
  let pg_bi = compile_prql_ok(
    bi_src,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_eq(
    pg_bi,
    (
      #|SELECT
      #|  LENGTH(name) AS ln,
      #|  SUBSTRING(name, 1, 3) AS ex,
      #|  POSITION('ab' IN name) > 0 AS ct,
      #|  STARTS_WITH(name, 'ab') AS sw,
      #|  RIGHT(name, LENGTH('yz')) = 'yz' AS ew,
      #|  ROUND(score) AS r1,
      #|  ROUND(CAST(score AS NUMERIC), 2) AS r2,
      #|  TO_CHAR(ts, 'YYYY-MM-DD') AS dt
      #|FROM
      #|  t
    ),
  )
  // Postgres chrono -> TO_CHAR literal quoting (`"T"`), adjacent token boundary (`SS""SS`), & unsupported specifier rejection
  assert_eq(
    compile_prql_ok(
      "from t | select { s = (@2024-01-15 | date.to_text \"%Y-%m-%d\"), iso = (ts | date.to_text \"%Y-%m-%dT%H:%M:%S\"), ss = (ts | date.to_text \"%S%S\") }",
      options=@sql.CompileOptions::for_dialect(Postgres),
    ),
    (
      #|SELECT
      #|  TO_CHAR(DATE '2024-01-15', 'YYYY-MM-DD') AS s,
      #|  TO_CHAR(ts, 'YYYY-MM-DD"T"HH24:MI:SS') AS iso,
      #|  TO_CHAR(ts, 'SS""SS') AS ss
      #|FROM
      #|  t
    ),
  )
  // MySQL chrono -> DATE_FORMAT translation (`%M` minutes -> `%i`, `%B` -> `%M`, `%A` -> `%W`, `%F` -> `%Y-%m-%d`)
  assert_eq(
    compile_prql_ok(
      "from t | select { hms = (ts | date.to_text \"%H:%M:%S\"), fmt_full = (ts | date.to_text \"%F %B %A\") }",
      options=@sql.CompileOptions::for_dialect(Mysql),
    ),
    (
      #|SELECT
      #|  DATE_FORMAT(ts, '%H:%i:%S') AS hms,
      #|  DATE_FORMAT(ts, '%Y-%m-%d %M %W') AS fmt_full
      #|FROM
      #|  t
    ),
  )
  let _ = compile_prql_err(
    "from t | select { s = (ts | date.to_text \"%u\") }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let _ = compile_prql_err(
    "from t | select { s = (ts | date.to_text fmt_col) }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let _ = compile_prql_err(
    "from t | select { s = (ts | date.to_text \"%Z\") }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let _ = compile_prql_err(
    "from t | select { s = (ts | date.to_text fmt_col) }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let my_bi = compile_prql_ok(
    bi_src,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_eq(
    my_bi,
    (
      #|SELECT
      #|  CHAR_LENGTH(name) AS ln,
      #|  SUBSTRING(name, 1, 3) AS ex,
      #|  POSITION('ab' IN name) > 0 AS ct,
      #|  LEFT(name, CHAR_LENGTH('ab')) = 'ab' AS sw,
      #|  RIGHT(name, CHAR_LENGTH('yz')) = 'yz' AS ew,
      #|  ROUND(score) AS r1,
      #|  ROUND(score, 2) AS r2,
      #|  DATE_FORMAT(ts, '%Y-%m-%d') AS dt
      #|FROM
      #|  t
    ),
  )
  let duck_bi = compile_prql_ok(
    bi_src,
    options=@sql.CompileOptions::for_dialect(Duckdb),
  )
  assert_eq(
    duck_bi,
    (
      #|SELECT
      #|  LENGTH(name) AS ln,
      #|  SUBSTRING(name, 1, 3) AS ex,
      #|  POSITION('ab' IN name) > 0 AS ct,
      #|  STARTS_WITH(name, 'ab') AS sw,
      #|  ENDS_WITH(name, 'yz') AS ew,
      #|  ROUND(score) AS r1,
      #|  ROUND(score, 2) AS r2,
      #|  STRFTIME(ts, '%Y-%m-%d') AS dt
      #|FROM
      #|  t
    ),
  )
  let ch_bi = compile_prql_ok(
    bi_src,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_bi,
    (
      #|SELECT
      #|  CHAR_LENGTH(name) AS ln,
      #|  substringUTF8(name, 1, 3) AS ex,
      #|  position(name, 'ab') > 0 AS ct,
      #|  startsWith(name, 'ab') AS sw,
      #|  endsWith(name, 'yz') AS ew,
      #|  ROUND(score) AS r1,
      #|  ROUND(score, 2) AS r2,
      #|  formatDateTime(ts, '%Y-%m-%d') AS dt
      #|FROM
      #|  t
    ),
  )
  let bq_bi = compile_prql_ok(
    bi_src,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_eq(
    bq_bi,
    (
      #|SELECT
      #|  LENGTH(name) AS ln,
      #|  SUBSTR(name, 1, 3) AS ex,
      #|  STRPOS(name, 'ab') > 0 AS ct,
      #|  STARTS_WITH(name, 'ab') AS sw,
      #|  ENDS_WITH(name, 'yz') AS ew,
      #|  ROUND(score) AS r1,
      #|  ROUND(score, 2) AS r2,
      #|  FORMAT_TIMESTAMP('%Y-%m-%d', ts) AS dt
      #|FROM
      #|  t
    ),
  )
  // BigQuery `date.to_text` dispatches DATE/TIME/DATETIME to FORMAT_DATE/FORMAT_TIME/FORMAT_DATETIME
  assert_eq(
    compile_prql_ok(
      "from t | select { d = (@2024-01-15 | date.to_text \"%Y-%m-%d\"), tm = (@10:30:00 | date.to_text \"%H:%M:%S\"), ts = (@2024-01-15T10:30:00Z | date.to_text \"%Y-%m-%d\"), dc = ((d_col | as date) | date.to_text \"%Y-%m-%d\") }",
      options=@sql.CompileOptions::for_dialect(Bigquery),
    ),
    (
      #|SELECT
      #|  FORMAT_DATE('%Y-%m-%d', DATE '2024-01-15') AS d,
      #|  FORMAT_TIME('%H:%M:%S', TIME '10:30:00') AS tm,
      #|  FORMAT_TIMESTAMP('%Y-%m-%d', TIMESTAMP '2024-01-15T10:30:00Z') AS ts,
      #|  FORMAT_DATE('%Y-%m-%d', CAST(d_col AS DATE)) AS dc
      #|FROM
      #|  t
    ),
  )

  // Aggregates & Windows: any, every, stddev, ClickHouse lagInFrame/leadInFrame + full frame
  let agg_src =
    #|from t
    #|aggregate { a = any ok, e = every ok, sd = stddev val }
  assert_true(
    compile_prql_ok(agg_src, options=@sql.CompileOptions::for_dialect(Postgres)).contains(
      "BOOL_OR(ok)",
    ),
  )
  assert_true(
    compile_prql_ok(agg_src, options=@sql.CompileOptions::for_dialect(Bigquery)).contains(
      "LOGICAL_OR(ok)",
    ),
  )
  assert_true(
    compile_prql_ok(agg_src, options=@sql.CompileOptions::for_dialect(Bigquery)).contains(
      "LOGICAL_AND(ok)",
    ),
  )
  let ch_agg = compile_prql_ok(
    agg_src,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_agg.contains("MAX(ok <> 0)"))
  assert_true(ch_agg.contains("MIN(ok <> 0)"))
  assert_true(ch_agg.contains("stddevSamp(val)"))
  // MySQL `stddev` uses sample standard deviation `STDDEV_SAMP` on BOTH aggregate and window paths
  let my_agg = compile_prql_ok(
    agg_src,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_true(my_agg.contains("STDDEV_SAMP(val)"))
  let my_win = compile_prql_ok(
    "from t | group dept (window sort:id (derive { sd = stddev val })) | select { id, sd }",
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_true(my_win.contains("STDDEV_SAMP(val) OVER ("))
  // ClickHouse UTF-8 text.extract on CJK & 4-byte emoji
  assert_eq(
    compile_prql_ok(
      "from t | select { zh = (\"中文\" | text.extract 1 1), em = (\"🚀a\" | text.extract 1 1) }",
      options=@sql.CompileOptions::for_dialect(Clickhouse),
    ),
    "SELECT\n  substringUTF8('中文', 1, 1) AS zh,\n  substringUTF8('🚀a', 1, 1) AS em\nFROM\n  t",
  )

  let win_src =
    #|from t
    #|group dept (
    #|  window sort:id (
    #|    derive {
    #|      prev_v = lag 1 val,
    #|      next_v = lead 2 val,
    #|      sd = stddev val,
    #|      a = any ok,
    #|    }
    #|  )
    #|)
    #|select { id, prev_v, next_v, sd, a }
  let ch_win = compile_prql_ok(
    win_src,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_win,
    (
      #|SELECT
      #|  id,
      #|  lagInFrame(toNullable(val), 1, NULL) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS prev_v,
      #|  leadInFrame(toNullable(val), 2, NULL) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS next_v,
      #|  stddevSamp(val) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS sd,
      #|  MAX(ok <> 0) OVER (PARTITION BY dept ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS a
      #|FROM
      #|  t
    ),
  )

  // Intervals & Date/Timestamp literals across dialects (PG timestamptz vs naive, MySQL date arithmetic vs standalone rejection)
  let iv_pg = compile_prql_ok(
    "from t | select { d = 3days, m = 2months, dt = @2024-01-15, tz = @2024-01-15T10:30:00Z, tz2 = @2024-01-15T10:30:00+02:00, naive = @2024-01-15T10:30:00 }",
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_eq(
    iv_pg,
    (
      #|SELECT
      #|  INTERVAL '3 DAY' AS d,
      #|  INTERVAL '2 MONTH' AS m,
      #|  DATE '2024-01-15' AS dt,
      #|  TIMESTAMP WITH TIME ZONE '2024-01-15T10:30:00Z' AS tz,
      #|  TIMESTAMP WITH TIME ZONE '2024-01-15T10:30:00+02:00' AS tz2,
      #|  TIMESTAMP '2024-01-15T10:30:00' AS naive
      #|FROM
      #|  t
    ),
  )
  let iv_my = compile_prql_ok(
    "from t | select { p1 = dt + 3days, p2 = 3days + dt, m1 = dt - 500milliseconds, assoc_r = 1month + (@2023-02-28 + 1day), assoc_l = (1month + @2023-02-28) + 1day }",
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_eq(
    iv_my,
    (
      #|SELECT
      #|  DATE_ADD(dt, INTERVAL 3 DAY) AS p1,
      #|  DATE_ADD(dt, INTERVAL 3 DAY) AS p2,
      #|  DATE_SUB(dt, INTERVAL 500000 MICROSECOND) AS m1,
      #|  DATE_ADD(DATE_ADD(DATE '2023-02-28', INTERVAL 1 DAY), INTERVAL 1 MONTH) AS assoc_r,
      #|  DATE_ADD(DATE_ADD(DATE '2023-02-28', INTERVAL 1 MONTH), INTERVAL 1 DAY) AS assoc_l
      #|FROM
      #|  t
    ),
  )
  // Standalone MySQL interval rejected in both projection and validate_only (`count`), and `3days - dt` / `3days + 1day` rejected
  let _ = compile_prql_err(
    "from t | select { d = 3days }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let _ = compile_prql_err(
    "from t | aggregate { n = count 3days }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let _ = compile_prql_err(
    "from t | select { d = 3days + 1day }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let _ = compile_prql_err(
    "from t | select { d = 3days - dt }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  let iv_ch = compile_prql_ok(
    "from t | select { d = 3days, dt = @2024-01-15, ts = @2024-01-15T10:30:00Z, ts64 = @2024-01-15T10:30:00.123Z }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    iv_ch,
    (
      #|SELECT
      #|  INTERVAL 3 DAY AS d,
      #|  toDate('2024-01-15') AS dt,
      #|  parseDateTimeBestEffort('2024-01-15T10:30:00Z') AS ts,
      #|  parseDateTime64BestEffort('2024-01-15T10:30:00.123Z', 6) AS ts64
      #|FROM
      #|  t
    ),
  )
  // ClickHouse / BigQuery integer intervals
  let iv_bq = compile_prql_ok(
    "from t | select { d = 3days, ms = 500milliseconds }",
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_eq(
    iv_bq,
    (
      #|SELECT
      #|  INTERVAL 3 DAY AS d,
      #|  INTERVAL 500 MILLISECOND AS ms
      #|FROM
      #|  t
    ),
  )
}

///|
test "Commit 8: LIMIT/OFFSET, MySQL FULL JOIN rejection, ClickHouse CYCLIC_ALIASES, and 7-dialect loop" {
  // Open OFFSET across dialects
  let off_src = "from t | select { id } | take 6.."
  assert_true(
    compile_prql_ok(off_src, options=@sql.CompileOptions::for_dialect(Postgres)).contains(
      "OFFSET 5",
    ),
  )
  assert_true(
    compile_prql_ok(off_src, options=@sql.CompileOptions::for_dialect(Duckdb)).contains(
      "OFFSET 5",
    ),
  )
  assert_true(
    compile_prql_ok(off_src, options=@sql.CompileOptions::for_dialect(Mysql)).contains(
      "LIMIT 18446744073709551615 OFFSET 5",
    ),
  )
  assert_true(
    compile_prql_ok(
      off_src,
      options=@sql.CompileOptions::for_dialect(Clickhouse),
    ).contains("LIMIT 18446744073709551615 OFFSET 5"),
  )
  // BigQuery rejects open OFFSET (both plain and compound suffix!)
  let _ = compile_prql_err(
    off_src,
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  let _ = compile_prql_err(
    "from a | select { id } | append (from b | select { id }) | take 6..",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )

  // MySQL rejects FULL OUTER JOIN
  let _ = compile_prql_err(
    "from a | join side:full b (==id) | select { a.id }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  // Other 5 new/existing dialects accept FULL OUTER JOIN (ClickHouse appends `SETTINGS join_use_nulls = 1`)
  for
    d in [@sql.Dialect::Generic, Sqlite, Postgres, Duckdb, Clickhouse, Bigquery] {
    let jsql = compile_prql_ok(
      "from a | join side:full b (==id) | select { a.id }",
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(jsql.contains("FULL OUTER JOIN"))
    if d == Clickhouse {
      assert_true(jsql.contains("\nSETTINGS join_use_nulls = 1"))
    } else {
      assert_false(jsql.contains("SETTINGS join_use_nulls"))
    }
  }
  // ClickHouse LEFT/RIGHT JOINs emit `SETTINGS join_use_nulls = 1` (pretty & compact); INNER JOIN does not
  let ch_left = compile_prql_ok(
    "from a | join side:left b (a.id == b.id) | filter b.id == null | select { a.id }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_left.contains("LEFT JOIN"))
  assert_true(ch_left.contains("\nSETTINGS join_use_nulls = 1"))
  let ch_left_compact = compile_prql_ok(
    "from a | join side:left b (a.id == b.id) | filter b.id == null | select { a.id }",
    options={ ..@sql.CompileOptions::for_dialect(Clickhouse), format: false, },
  )
  assert_true(ch_left_compact.contains(" SETTINGS join_use_nulls = 1"))
  let ch_inner = compile_prql_ok(
    "from a | join b (a.id == b.id && a.ts < b.ts) | select { a.id }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_false(ch_inner.contains("SETTINGS join_use_nulls"))
  // ClickHouse outer join with cross-table non-equality in ON rejected (incompatible with `join_use_nulls = 1` in CH 25.8)
  let _ = compile_prql_err(
    "from a | join side:left b (a.id == b.id && a.ts < b.ts) | select { a.id }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  let _ = compile_prql_err(
    "from a | join side:full b (a.id == b.id || a.k == b.k) | select { a.id }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  // ClickHouse query combining an equi outer join (`SETTINGS join_use_nulls = 1`) with a cross-table non-equi INNER JOIN also rejected
  let _ = compile_prql_err(
    "from a | join side:left b (a.id == b.id) | join c (a.id == c.id && a.ts < c.ts) | select { a.id }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  let _ = compile_prql_err(
    "from a | join c (a.id == c.id && a.ts < c.ts) | join side:left b (a.id == b.id) | select { a.id }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  // Single-side filter + equi-join in ClickHouse LEFT JOIN still succeeds with `SETTINGS join_use_nulls = 1`
  let ch_left_single = compile_prql_ok(
    "from a | join side:left b (a.id == b.id && b.active == true) | select { a.id }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_left_single.contains("SETTINGS join_use_nulls = 1"))

  // Verbatim RawSql body preserves comments + multiline strings + dollar quotes byte-for-byte in pretty vs compact modes across SQLite & Postgres
  let sq_comment_src =
    #|from s"""SELECT /* ` */ 'x`a
    #|b' AS v"""
    #|select { v }
  assert_true(
    compile_prql_ok(
      sq_comment_src,
      options=@sql.CompileOptions::for_dialect(Sqlite),
    ).contains("'x`a\nb'"),
  )
  assert_false(
    compile_prql_ok(
      sq_comment_src,
      options=@sql.CompileOptions::for_dialect(Sqlite),
    ).contains("'x`a\n  b'"),
  )
  let pg_comment_src =
    #|from s"""SELECT /* it's */ 'a
    #|b' AS v, $$c
    #|d$$ AS w"""
    #|select { v, w }
  let pg_dollar_pretty = compile_prql_ok(
    pg_comment_src,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  let pg_dollar_compact = compile_prql_ok(pg_comment_src, options={
    ..@sql.CompileOptions::for_dialect(Postgres),
    format: false,
  })
  assert_true(pg_dollar_pretty.contains("'a\nb'"))
  assert_true(pg_dollar_pretty.contains("$$c\nd$$"))
  assert_false(pg_dollar_pretty.contains("'a\n  b'"))
  assert_false(pg_dollar_pretty.contains("$$c\n  d$$"))
  assert_true(pg_dollar_compact.contains("$$c\nd$$"))
  // PG identifier with `$b$`, MySQL `1--1` arithmetic, ClickHouse `$$a\nb$$` & nested block comments stay byte-identical
  let pg_id_dollar = compile_prql_ok(
    "from s\"\"\"SELECT a$b$ AS x, 'p $b$\nline2' AS v\"\"\"\nselect { x, v }",
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_true(pg_id_dollar.contains("'p $b$\nline2'"))
  assert_false(pg_id_dollar.contains("'p $b$\n  line2'"))
  let my_dash_arith = compile_prql_ok(
    "from s\"\"\"SELECT 1--1 AS n, 'a\nb' AS v\"\"\"\nselect { n, v }",
    options=@sql.CompileOptions::for_dialect(Mysql),
  )
  assert_true(my_dash_arith.contains("'a\nb'"))
  assert_false(my_dash_arith.contains("'a\n  b'"))
  let ch_dollar_raw = compile_prql_ok(
    "from s\"\"\"SELECT /* /* ' */ ' */ $$a\nb$$ AS v\"\"\"\nselect { v }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_dollar_raw.contains("$$a\nb$$"))
  assert_false(ch_dollar_raw.contains("$$a\n  b$$"))

  // ClickHouse CYCLIC_ALIASES protection: qualifies ONLY colliding columns, keeps clean queries bare
  let ch_cyclic = compile_prql_ok(
    "from t | filter x > 0 | select { x = x + 1, y }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_cyclic,
    (
      #|SELECT
      #|  t.x + 1 AS x,
      #|  y
      #|FROM
      #|  t
      #|WHERE
      #|  t.x > 0
    ),
  )
  // ClickHouse cross-column alias capture in SELECT: `select { y = a + 1, x = y }`
  let ch_cross = compile_prql_ok(
    "from t | select { y = a + 1, x = y }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(
    ch_cross,
    (
      #|SELECT
      #|  a + 1 AS y,
      #|  t.y AS x
      #|FROM
      #|  t
    ),
  )
  // ClickHouse non-conflicting query stays bare
  let ch_clean = compile_prql_ok(
    "from t | filter x > 0 | select { x, y }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_eq(ch_clean, "SELECT\n  x,\n  y\nFROM\n  t\nWHERE\n  x > 0")

  // `AS MATERIALIZED` strictly absent on all 6 non-SQLite dialects even with volatile s-strings
  let ss_src = "let x = (from t | derive { v = s\"rand()\" } | select { id, v })\nfrom x | select { a = v + 1, b = v + 2 }"
  for
    d in [@sql.Dialect::Generic, Postgres, Mysql, Duckdb, Clickhouse, Bigquery] {
    let out = compile_prql_ok(
      ss_src,
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_false(out.contains("MATERIALIZED"))
  }

  // `WITH RECURSIVE` loop works cleanly across all 7 dialects
  let loop_src = "from [{n = 1}] | loop (filter n < 5 | select {n = n + 1})"
  for
    d in [
      @sql.Dialect::Generic,
      Sqlite,
      Postgres,
      Mysql,
      Duckdb,
      Clickhouse,
      Bigquery,
    ] {
    let lsql = compile_prql_ok(
      loop_src,
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(lsql.contains("WITH RECURSIVE table_0 AS ("))
    assert_true(lsql.contains("UNION ALL"))
  }
}

///|
test "Commit 8: PostgreSQL DISTINCT ON (open/closed, follow-up transforms, prior sort, constant fallback, alias capture)" {
  let pg = @sql.CompileOptions::for_dialect(Postgres)

  // 1. Open wildcard `*` top-1 per group -> ZERO CTEs!
  let open_sql = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 1)",
    options=pg,
  )
  assert_eq(
    open_sql,
    (
      #|SELECT DISTINCT ON (dept)
      #|  *
      #|FROM
      #|  employees
      #|ORDER BY
      #|  dept,
      #|  salary DESC
    ),
  )
  // Compact mode check
  let compact_pg : @sql.CompileOptions = { ..pg, format: false, }
  assert_eq(
    compile_prql_ok(
      "from employees | group dept (sort {-salary} | take 1)",
      options=compact_pg,
    ),
    "SELECT DISTINCT ON (dept) * FROM employees ORDER BY dept, salary DESC",
  )

  // 2. Closed schema multi-key + matching sort direction
  let closed_sql = compile_prql_ok(
    "from employees | group { dept, team } (sort { -dept, -salary } | take 1) | select { dept, team, name, salary }",
    options=pg,
  )
  assert_eq(
    closed_sql,
    (
      #|SELECT DISTINCT ON (dept, team)
      #|  dept,
      #|  team,
      #|  name,
      #|  salary
      #|FROM
      #|  employees
      #|ORDER BY
      #|  dept DESC,
      #|  team,
      #|  salary DESC
    ),
  )

  // 3. Follow-up `sort` / `filter` / `take` splits CTE first so `distinct_on_order` never leaks
  let post_sort = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 1) | filter salary > 100 | sort name | take 5 | select { dept, name, salary }",
    options=pg,
  )
  assert_eq(
    post_sort,
    (
      #|WITH table_0 AS (
      #|  SELECT DISTINCT ON (dept)
      #|    dept,
      #|    name,
      #|    salary
      #|  FROM
      #|    employees
      #|  ORDER BY
      #|    dept,
      #|    salary DESC
      #|)
      #|SELECT
      #|  dept,
      #|  name,
      #|  salary
      #|FROM
      #|  table_0
      #|WHERE
      #|  salary > 100
      #|ORDER BY
      #|  name
      #|LIMIT 5
    ),
  )

  // 4. Prior outer `sort` before `group` is cleared per PRQL 0.13.14 (zero CTE for DISTINCT ON),
  //    while a post-`group` `sort` wraps DISTINCT ON in a CTE to preserve outer ordering.
  let prior_sort = compile_prql_ok(
    "from employees | sort id | group dept (sort {-salary} | take 1) | select { dept, name }",
    options=pg,
  )
  assert_eq(
    prior_sort,
    (
      #|SELECT DISTINCT ON (dept)
      #|  dept,
      #|  name
      #|FROM
      #|  employees
      #|ORDER BY
      #|  dept,
      #|  salary DESC
    ),
  )
  let post_sort = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 1) | sort id | select { dept, name }",
    options=pg,
  )
  assert_eq(
    post_sort,
    (
      #|WITH table_0 AS (
      #|  SELECT DISTINCT ON (dept)
      #|    dept,
      #|    name,
      #|    id
      #|  FROM
      #|    employees
      #|  ORDER BY
      #|    dept,
      #|    salary DESC
      #|)
      #|SELECT
      #|  dept,
      #|  name
      #|FROM
      #|  table_0
      #|ORDER BY
      #|  id
    ),
  )

  // 5a. Post-DISTINCT-ON computed expression splits CTE cleanly so it runs only on winning rows
  let post_derive = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 1) | select { dept = dept + 1, name }",
    options=pg,
  )
  assert_true(post_derive.contains("WITH table_0 AS ("))
  assert_true(post_derive.contains("SELECT DISTINCT ON (dept)"))

  // 5b. Direct alias rename after DISTINCT ON splits CTE cleanly so `name AS dept` never captures `DISTINCT ON (dept)`
  let alias_cap = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 1) | select { dept = name, orig_dept = dept }",
    options=pg,
  )
  assert_eq(
    alias_cap,
    (
      #|WITH table_0 AS (
      #|  SELECT DISTINCT ON (dept)
      #|    name,
      #|    dept
      #|  FROM
      #|    employees
      #|  ORDER BY
      #|    dept,
      #|    salary DESC
      #|)
      #|SELECT
      #|  name AS dept,
      #|  dept AS orig_dept
      #|FROM
      #|  table_0
    ),
  )

  // 6. Constant literal key falls back safely to ROW_NUMBER() CTE (never emits PG ordinal `DISTINCT ON (1)`)
  let const_fallback = compile_prql_ok(
    "from employees | derive { k = 1 } | group k (sort {-salary} | take 1) | select { name, salary }",
    options=pg,
  )
  assert_false(const_fallback.contains("DISTINCT ON"))
  assert_true(const_fallback.contains("ROW_NUMBER() OVER ("))

  // 7. Top-2 (`take 2`) uses ROW_NUMBER() CTE, NOT DISTINCT ON
  let top2 = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 2) | select { dept, name }",
    options=pg,
  )
  assert_false(top2.contains("DISTINCT ON"))
  assert_true(top2.contains("ROW_NUMBER() OVER ("))

  // 8. Window `ROW_NUMBER()` is NOT a pure constant: open `*` and closed top-1 after window both succeed!
  let win_open_top1 = compile_prql_ok(
    "from t | window sort:id (derive { rn = row_number this }) | group k (sort rn | take 1)",
    options=pg,
  )
  assert_eq(
    win_open_top1,
    (
      #|SELECT DISTINCT ON (k)
      #|  *,
      #|  ROW_NUMBER() OVER (ORDER BY id) AS rn
      #|FROM
      #|  t
      #|ORDER BY
      #|  k,
      #|  ROW_NUMBER() OVER (ORDER BY id)
    ),
  )
  let win_closed_top1 = compile_prql_ok(
    "from t | window sort:id (derive { rn = row_number this }) | group k (sort rn | take 1) | select { k, id, rn }",
    options=pg,
  )
  assert_eq(
    win_closed_top1,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    k,
      #|    id,
      #|    ROW_NUMBER() OVER (ORDER BY id) AS rn
      #|  FROM
      #|    t
      #|)
      #|SELECT DISTINCT ON (k)
      #|  k,
      #|  id,
      #|  rn
      #|FROM
      #|  table_0
      #|ORDER BY
      #|  k,
      #|  rn
    ),
  )
}

///|
test "Commit 8: DuckDB & BigQuery QUALIFY (window filter, partitioned take open/closed, no-live-window fold, SString fallback)" {
  let duck = @sql.CompileOptions::for_dialect(Duckdb)
  let bq = @sql.CompileOptions::for_dialect(Bigquery)

  // 1. Open `*` partitioned `take 2` -> ZERO CTEs with QUALIFY on both DuckDB and BigQuery!
  let ptake_open_src = "from employees | group dept (sort {-salary} | take 2) | sort name | take 10"
  let expected_ptake_open =
    #|SELECT
    #|  *
    #|FROM
    #|  employees
    #|QUALIFY
    #|  ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) <= 2
    #|ORDER BY
    #|  name
    #|LIMIT 10
  assert_eq(compile_prql_ok(ptake_open_src, options=duck), expected_ptake_open)
  assert_eq(compile_prql_ok(ptake_open_src, options=bq), expected_ptake_open)

  // Compact mode check
  let compact_bq : @sql.CompileOptions = { ..bq, format: false, }
  assert_eq(
    compile_prql_ok(ptake_open_src, options=compact_bq),
    "SELECT * FROM employees QUALIFY ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) <= 2 ORDER BY name LIMIT 10",
  )

  // 2. Partitioned `take $n` on BigQuery -> `@n` inside QUALIFY
  let bq_param_ptake = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take $top_n)",
    options=bq,
  )
  assert_eq(
    bq_param_ptake,
    (
      #|SELECT
      #|  *
      #|FROM
      #|  employees
      #|QUALIFY
      #|  ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) <= @top_n
    ),
  )

  // 3. Window + chained filters (including OR parens) -> single QUALIFY, ZERO CTEs
  let win_filt_src =
    #|from employees
    #|group dept (window sort:{-salary} (derive { rn = row_number this }))
    #|filter (rn == 1 || rn == 2)
    #|filter active
    #|select { dept, name, rn }
  let expected_win_filt =
    #|SELECT
    #|  dept,
    #|  name,
    #|  ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) AS rn
    #|FROM
    #|  employees
    #|QUALIFY
    #|  (ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) = 1 OR ROW_NUMBER() OVER (PARTITION BY dept ORDER BY salary DESC) = 2)
    #|  AND active
  assert_eq(compile_prql_ok(win_filt_src, options=duck), expected_win_filt)
  assert_eq(compile_prql_ok(win_filt_src, options=bq), expected_win_filt)

  // 4. BigQuery no-live-window safety: window dropped by `select` -> folds `qualifies` into `WHERE` (with OR parens!)
  let fold_src =
    #|from employees
    #|filter (dept == "eng" || dept == "ops")
    #|group dept (window sort:{-salary} (derive { rn = row_number this }))
    #|filter active
    #|select { dept, name }
  let expected_fold =
    #|SELECT
    #|  dept,
    #|  name
    #|FROM
    #|  employees
    #|WHERE
    #|  (dept = 'eng' OR dept = 'ops')
    #|  AND active
  assert_eq(compile_prql_ok(fold_src, options=bq), expected_fold)
  assert_eq(compile_prql_ok(fold_src, options=duck), expected_fold)

  // 5. Filter with SString falls back cleanly to CTE split (never duplicates volatile SString in QUALIFY)
  let ss_filt = compile_prql_ok(
    "from employees | group dept (window sort:{-salary} (derive { rn = row_number this })) | filter (rn <= 2 && s\"rand()\" > 0.5) | select { dept, name, rn }",
    options=bq,
  )
  assert_true(ss_filt.contains("WITH table_0 AS ("))
  assert_false(ss_filt.contains("QUALIFY"))

  // 6. QUALIFY followed by second window or aggregate splits CTE properly
  let post_qual_agg = compile_prql_ok(
    "from employees | group dept (sort {-salary} | take 2) | group dept (aggregate { avg_top2 = average salary })",
    options=duck,
  )
  assert_true(post_qual_agg.contains("WITH table_0 AS ("))
  assert_true(post_qual_agg.contains("QUALIFY"))
  assert_true(post_qual_agg.contains("GROUP BY"))

  // 7. BigQuery QUALIFY with window ONLY in ORDER BY splits CTE projecting `rn` so QUALIFY stays valid and outer hides `rn`
  let bq_qual_ord = compile_prql_ok(
    "from t | group k (window sort:id (derive { rn = row_number this })) | filter active | sort rn | select { k }",
    options=bq,
  )
  assert_eq(
    bq_qual_ord,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    k,
      #|    ROW_NUMBER() OVER (PARTITION BY k ORDER BY id) AS rn
      #|  FROM
      #|    t
      #|  QUALIFY
      #|    active
      #|)
      #|SELECT
      #|  k
      #|FROM
      #|  table_0
      #|ORDER BY
      #|  rn
    ),
  )
  // Also when `take 5` precedes `aggregate` (`carry_sort = false` closed CTE): hidden window column keeps QUALIFY valid!
  let bq_qual_ord_agg = compile_prql_ok(
    "from t | group k (window sort:id (derive { rn = row_number this })) | filter active | sort rn | take 5 | aggregate { c = count this }",
    options=bq,
  )
  assert_true(bq_qual_ord_agg.contains("WITH table_0 AS ("))
  assert_true(
    bq_qual_ord_agg.contains(
      "ROW_NUMBER() OVER (PARTITION BY k ORDER BY id) AS _expr_1",
    ),
  )
  assert_true(bq_qual_ord_agg.contains("QUALIFY\n    active"))
  assert_true(bq_qual_ord_agg.contains("ORDER BY\n    _expr_1\n  LIMIT 5"))

  // 8. BigQuery omits pure constant keys from window `PARTITION BY` (never emits `PARTITION BY 1`)
  let bq_const_part = compile_prql_ok(
    "from t | derive { k = 1 } | group k (sort id | take 2) | select { id }",
    options=bq,
  )
  assert_eq(
    bq_const_part,
    (
      #|SELECT
      #|  id
      #|FROM
      #|  t
      #|QUALIFY
      #|  ROW_NUMBER() OVER (ORDER BY id) <= 2
    ),
  )
  let bq_mixed_part = compile_prql_ok(
    "from t | derive { k = 1 } | group { k, dept } (sort id | take 2) | select { id }",
    options=bq,
  )
  assert_true(bq_mixed_part.contains("PARTITION BY dept ORDER BY id"))

  // 9. BigQuery requires explicit `ORDER BY` for rank/rank_dense/lag/lead/first/last (selected AND dropped), while allowing empty OVER () for row_number
  assert_eq(
    compile_prql_ok(
      "from t | window (derive { rn = row_number this }) | select { id, rn }",
      options=bq,
    ),
    "SELECT\n  id,\n  ROW_NUMBER() OVER () AS rn\nFROM\n  t",
  )
  for
    bad_win in [
      "from t | window (derive { r = rank this }) | select { id, r }", "from t | window (derive { r = rank this }) | select { id }",
      "from t | window (derive { r = rank_dense this }) | select { id, r }", "from t | window (derive { p = lag 1 x }) | select { id, p }",
      "from t | window (derive { p = lag 1 x }) | select { id }", "from t | window (derive { p = lead 1 x }) | select { id, p }",
      "from t | window (derive { p = first x }) | select { id, p }", "from t | window (derive { p = last x }) | select { id, p }",
    ] {
    let _ = compile_prql_err(bad_win, UnsupportedFeature, options=bq)
  }

  // 10. BigQuery rejects statically-float `PARTITION BY` keys (direct CAST, CTE-projected, Literal table, and dropped window!)
  for
    bad_float_part in [
      "from t | derive { k = x | as float } | group k (sort id | take 1) | select { id }",
      "from t | derive { k = x | as float } | take 5 | group k (sort id | take 1) | select { id }",
      "from [{k = 1.5, id = 1}] | group k (sort id | take 1) | select { id }", "let f = (from t | select { id, k = x | as float })\nfrom f | group k (sort id | take 1) | select { id }",
      "from t | derive { k = x | as float } | group k (window sort:id (derive { rn = row_number this })) | select { id }",
      "from t | derive { k = coalesce (x | as float) 0 } | group k (sort id | take 1) | select { id }",
      "from t | derive { k = id | math.floor } | group k (sort id | take 1) | select { id }",
    ] {
    let _ = compile_prql_err(bad_float_part, UnsupportedFeature, options=bq)
  }
}

///|
test "Commit 8: 7-dialect set operations (native EXCEPT/INTERSECT ALL vs ClickHouse/BigQuery 2-CTE no-_lid multiset)" {
  let rem_src = "from a | select { id, name } | remove (from b | select { id, name })"
  let int_src = "from a | select { id, name } | intersect (from b | select { id, name })"

  // Native EXCEPT ALL / INTERSECT ALL on Generic, Postgres, MySQL (and DuckDB EXCEPT ALL + BagAll INTERSECT ALL)
  for d in [@sql.Dialect::Generic, Postgres, Mysql] {
    let opts = @sql.CompileOptions::for_dialect(d)
    assert_true(compile_prql_ok(rem_src, options=opts).contains("EXCEPT ALL"))
    assert_true(
      compile_prql_ok(int_src, options=opts).contains("INTERSECT ALL"),
    )
  }
  let duck_opts = @sql.CompileOptions::for_dialect(Duckdb)
  assert_true(
    compile_prql_ok(rem_src, options=duck_opts).contains("EXCEPT ALL"),
  )
  // Under default `IntersectMode::Upstream`, DuckDB emits positional equi-INNER JOIN; under `BagAll` it emits `INTERSECT ALL`.
  let duck_up = compile_prql_ok(int_src, options=duck_opts)
  assert_true(duck_up.contains("INNER JOIN"))
  assert_false(duck_up.contains("INTERSECT ALL"))
  let q_duck_int = match @semantic.resolve(int_src) {
    Ok(q) => q
    Err(e) => fail("unexpected resolve err: \{e.message}")
  }
  guard @sql.compile_query_with_policy(q_duck_int, duck_opts, {
      ..@sql.SqlPolicy::default(),
      intersect_mode: BagAll,
    })
    is Ok(duck_bag) else {
    fail("expected DuckDB BagAll intersect to succeed")
  }
  assert_true(duck_bag.contains("INTERSECT ALL"))

  // ClickHouse & BigQuery: exact 2-CTE no-_lid window-count lowering for closed remove & intersect
  let expected_ch_rem =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    name,
    #|    0 AS _expr_0
    #|  FROM
    #|    a
    #|  UNION ALL
    #|  SELECT
    #|    id,
    #|    name,
    #|    1 AS _expr_0
    #|  FROM
    #|    b
    #|),
    #|table_1 AS (
    #|  SELECT
    #|    id,
    #|    name,
    #|    _expr_0,
    #|    SUM(_expr_0) OVER (PARTITION BY id, name) AS _expr_1,
    #|    ROW_NUMBER() OVER (PARTITION BY id, name, _expr_0 ORDER BY _expr_0) AS _expr_2
    #|  FROM
    #|    table_0
    #|)
    #|SELECT
    #|  id,
    #|  name
    #|FROM
    #|  table_1
    #|WHERE
    #|  _expr_0 = 0
    #|  AND _expr_2 > _expr_1
  assert_eq(
    compile_prql_ok(
      rem_src,
      options=@sql.CompileOptions::for_dialect(Clickhouse),
    ),
    expected_ch_rem,
  )
  // BigQuery: single-scan `GROUP BY` + `HAVING` + 2-level correlated `CROSS JOIN UNNEST(GENERATE_ARRAY(...))`
  // (scans `table_0` ONCE for volatile UUIDs, supports FLOAT64/NULL/NaN/STRUCT/ARRAY without PARTITION BY or IS NOT DISTINCT FROM!)
  let expected_bq_rem =
    #|WITH table_0 AS (
    #|  SELECT
    #|    id,
    #|    name,
    #|    0 AS _expr_0
    #|  FROM
    #|    a
    #|  UNION ALL
    #|  SELECT
    #|    id,
    #|    name,
    #|    1 AS _expr_0
    #|  FROM
    #|    b
    #|),
    #|table_1 AS (
    #|  SELECT
    #|    id,
    #|    name,
    #|    SUM(CASE WHEN _expr_0 = 0 THEN 1 ELSE -1 END) AS _expr_1
    #|  FROM
    #|    table_0
    #|  GROUP BY
    #|    id,
    #|    name
    #|  HAVING
    #|    SUM(CASE WHEN _expr_0 = 0 THEN 1 ELSE -1 END) > 0
    #|)
    #|SELECT
    #|  id,
    #|  name
    #|FROM
    #|  table_1
    #|  CROSS JOIN UNNEST(GENERATE_ARRAY(0, DIV(_expr_1 - 1, 1000000))) AS _expr_2
    #|  CROSS JOIN UNNEST(GENERATE_ARRAY(1, LEAST(1000000, _expr_1 - _expr_2 * 1000000))) AS _expr_3
  assert_eq(
    compile_prql_ok(rem_src, options=@sql.CompileOptions::for_dialect(Bigquery)),
    expected_bq_rem,
  )
  // BigQuery volatile `GENERATE_UUID()` + FLOAT64 + STRUCT/ARRAY: `table_0` scanned strictly once, no `IS NOT DISTINCT FROM` or `PARTITION BY`
  let bq_uuid_rem = compile_prql_ok(
    "from a | select { v = s\"GENERATE_UUID()\" } | remove (from b | filter false | select { v = s\"GENERATE_UUID()\" })",
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_true(bq_uuid_rem.contains("GROUP BY\n    v"))
  assert_true(bq_uuid_rem.contains("CROSS JOIN UNNEST(GENERATE_ARRAY("))
  assert_false(bq_uuid_rem.contains("IS NOT DISTINCT FROM"))
  assert_false(bq_uuid_rem.contains("PARTITION BY"))
  assert_false(bq_uuid_rem.contains("FROM\n  table_0"))
  let bq_struct_int = compile_prql_ok(
    "from a | select { x = s\"STRUCT(1 AS a)\", arr = s\"[1, 2]\" } | intersect (from b | select { x = s\"STRUCT(1 AS a)\", arr = s\"[1, 2]\" })",
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_true(bq_struct_int.contains("GROUP BY\n    x,\n    arr"))
  assert_true(
    bq_struct_int.contains(
      "LEAST(SUM(CASE WHEN _expr_0 = 0 THEN 1 ELSE 0 END), SUM(CASE WHEN _expr_0 = 1 THEN 1 ELSE 0 END))",
    ),
  )
  assert_false(bq_struct_int.contains("IS NOT DISTINCT FROM"))

  // BigQuery `intersect` with post-setop filter/sort/take cleanly wraps UNNEST expansion in `table_2`
  let bq_int_post = compile_prql_ok(
    "from a | select { id, name } | intersect (from b | select { id, name }) | filter id > 10 | sort id | take 5",
    options=@sql.CompileOptions::for_dialect(Bigquery),
  )
  assert_true(bq_int_post.contains("WITH table_0 AS ("))
  assert_true(bq_int_post.contains("table_1 AS ("))
  assert_true(bq_int_post.contains("table_2 AS ("))
  assert_true(bq_int_post.contains("CROSS JOIN UNNEST(GENERATE_ARRAY("))
  assert_true(bq_int_post.contains("WHERE\n  id > 10"))
  assert_true(bq_int_post.contains("ORDER BY\n  id\nLIMIT 5"))
  assert_false(bq_int_post.contains("MATERIALIZED"))

  // ClickHouse `intersect` stays strictly 2 CTEs even with post-setop filter/sort/take!
  let ch_int_post = compile_prql_ok(
    "from a | select { id, name } | intersect (from b | select { id, name }) | filter id > 10 | sort id | take 5",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_int_post.contains("WITH table_0 AS ("))
  assert_true(ch_int_post.contains("table_1 AS ("))
  assert_false(ch_int_post.contains("table_2"))
  assert_true(ch_int_post.contains("_expr_2 <= _expr_1"))
  assert_true(ch_int_post.contains("AND id > 10"))
  assert_true(ch_int_post.contains("ORDER BY\n  id\nLIMIT 5"))
  assert_false(ch_int_post.contains("MATERIALIZED"))

  // Branch with LIMIT isolates branch into precursor CTE before UNION ALL (scanned once!)
  let ch_lim_rem = compile_prql_ok(
    "from a | sort id | take 3 | select { id } | remove (from b | sort id | take 2 | select { id })",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_lim_rem.contains("LIMIT 3"))
  assert_true(ch_lim_rem.contains("LIMIT 2"))
  assert_true(ch_lim_rem.contains("UNION ALL"))
  assert_true(ch_lim_rem.contains("SUM(_expr_0) OVER (PARTITION BY id)"))

  // Open-wildcard remove / intersect rejected explicitly on ClickHouse & BigQuery
  for d in [@sql.Dialect::Clickhouse, Bigquery] {
    let _ = compile_prql_err(
      "from a | remove b",
      UnsupportedFeature,
      options=@sql.CompileOptions::for_dialect(d),
    )
    let _ = compile_prql_err(
      "from a | intersect b",
      UnsupportedFeature,
      options=@sql.CompileOptions::for_dialect(d),
    )
  }

  // Open-wildcard append works across all 7 dialects
  for
    d in [
      @sql.Dialect::Generic,
      Sqlite,
      Postgres,
      Mysql,
      Duckdb,
      Clickhouse,
      Bigquery,
    ] {
    let app_sql = compile_prql_ok(
      "from a | append b",
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(app_sql.contains("UNION ALL"))
  }
}

///|
test "inspect_query_plan: CTE stages, recursion, ClickHouse CTE-only outer join, compact/signature, byte limits" {
  // 1. Multi-CTE anchor split matches compile_query identically in pretty and compact modes
  let multi_src =
    #|from employees
    #|take 10
    #|filter salary > 100
    #|select { name, salary }
  guard @semantic.resolve(multi_src) is Ok(multi_q) else {
    fail("resolve failed")
  }
  for pretty in [true, false] {
    for sig in [true, false] {
      let opts : @sql.CompileOptions = {
        ..@sql.CompileOptions::for_dialect(Sqlite),
        format: pretty,
        signature_comment: sig,
      }
      guard @sql.compile_query(multi_q, options=opts) is Ok(compiled) else {
        fail("compile_query failed")
      }
      guard @sql.inspect_query_plan(multi_q, options=opts) is Ok(plan) else {
        fail("inspect_query_plan failed")
      }
      assert_eq(plan.dialect, Sqlite)
      assert_false(plan.is_recursive)
      assert_eq(plan.ctes.length(), 1)
      assert_eq(plan.ctes[0].name, "table_0")
      assert_true(plan.ctes[0].sql.contains("LIMIT 10"))
      assert_true(plan.main_sql.contains("table_0"))
      assert_eq(plan.full_sql, compiled)
      let json = plan.to_json()
      assert_true(json.contains("\"dialect\":\"sql.sqlite\""))
      assert_true(json.contains("\"name\":\"table_0\""))
      assert_true(json.contains("\"is_recursive\":false"))
    }
  }

  // 2. Recursive loop sets is_recursive = true
  let loop_src =
    #|from [{n = 1}]
    #|loop (
    #|  filter n < 5
    #|  select { n = n + 1 }
    #|)
  guard @semantic.resolve(loop_src) is Ok(loop_q) else {
    fail("loop resolve failed")
  }
  guard @sql.compile_query(loop_q) is Ok(loop_sql) else {
    fail("loop compile failed")
  }
  guard @sql.inspect_query_plan(loop_q) is Ok(loop_plan) else {
    fail("loop inspect failed")
  }
  assert_true(loop_plan.is_recursive)
  assert_true(loop_plan.ctes.length() >= 1)
  assert_eq(loop_plan.full_sql, loop_sql)

  // 3. ClickHouse outer join ONLY inside a CTE still emits SETTINGS join_use_nulls = 1 in full_sql
  let ch_cte_outer =
    #|from e = employees
    #|join side:left d = departments (e.dept_id == d.id)
    #|select { e.name, dept = d.name, e.salary }
    #|take 5
    #|filter salary > 100
  guard @semantic.resolve(ch_cte_outer) is Ok(ch_q) else {
    fail("ch resolve failed")
  }
  let ch_opts = @sql.CompileOptions::for_dialect(Clickhouse)
  guard @sql.compile_query(ch_q, options=ch_opts) is Ok(ch_compiled) else {
    fail("ch compile failed")
  }
  guard @sql.inspect_query_plan(ch_q, options=ch_opts) is Ok(ch_plan) else {
    fail("ch inspect failed")
  }
  assert_eq(ch_plan.dialect, Clickhouse)
  assert_true(ch_plan.ctes.length() >= 1)
  assert_true(ch_plan.full_sql.contains("SETTINGS join_use_nulls = 1"))
  assert_false(ch_plan.main_sql.contains("SETTINGS join_use_nulls = 1"))
  assert_eq(ch_plan.full_sql, ch_compiled)

  // 4. Exact max_output_bytes boundary (including signature): exact passes, -1 fails with identical code & span
  let sig_opts : @sql.CompileOptions = {
    ..@sql.CompileOptions::for_dialect(Generic),
    format: false,
    signature_comment: true,
  }
  let utf8_src = "from employees | select { a = \"员工报表\" }"
  guard @semantic.resolve(utf8_src) is Ok(utf8_q) else {
    fail("utf8 resolve failed")
  }
  guard @sql.compile_query(utf8_q, options=sig_opts) is Ok(utf8_sql) else {
    fail("utf8 compile failed")
  }
  // Compute exact UTF-8 byte length of utf8_sql
  let mut exact_bytes : Int32 = 0
  for ch in utf8_sql {
    let cp = ch.to_int()
    if cp <= 0x7F {
      exact_bytes += 1
    } else if cp <= 0x7FF {
      exact_bytes += 2
    } else if cp <= 0xFFFF {
      exact_bytes += 3
    } else {
      exact_bytes += 4
    }
  }
  let exact_opts : @sql.CompileOptions = {
    ..sig_opts,
    limits: { ..@rq.CompileLimits::default(), max_output_bytes: exact_bytes, },
  }
  guard @sql.inspect_query_plan(utf8_q, options=exact_opts) is Ok(exact_plan) else {
    fail("expected exact max_output_bytes to pass")
  }
  assert_eq(exact_plan.full_sql, utf8_sql)

  let minus_one_opts : @sql.CompileOptions = {
    ..sig_opts,
    limits: {
      ..@rq.CompileLimits::default(),
      max_output_bytes: exact_bytes - 1,
    },
  }
  guard @sql.compile_query(utf8_q, options=minus_one_opts) is Err(comp_err) else {
    fail("expected compile_query OutputTooLarge")
  }
  guard @sql.inspect_query_plan(utf8_q, options=minus_one_opts) is Err(insp_err) else {
    fail("expected inspect_query_plan OutputTooLarge")
  }
  assert_eq(comp_err.code, OutputTooLarge)
  assert_eq(insp_err.code, comp_err.code)
  assert_eq(insp_err.span, comp_err.span)
}

///|
test "Case E: duplicate output alias SQL emission and _expr_N collision avoidance" {
  let opts = @sql.CompileOptions::for_dialect(Sqlite)
  let compact : @sql.CompileOptions = { ..opts, format: false, }

  // Demoted bare column ref emits `AS _expr_0` in non-CTE final SELECT
  let s1 = compile_prql_ok(
    "from t | select {z = id, z = amount}",
    options=compact,
  )
  assert_eq(s1, "SELECT id AS _expr_0, amount AS z FROM t")

  let s2 = compile_prql_ok("from t | select {id, id = amount}", options=compact)
  assert_eq(s2, "SELECT id AS _expr_0, amount AS id FROM t")

  // Demoted non-ColumnRef expression keeps no AS in final SELECT, adds AS _expr_0 in CTE
  let s3 = compile_prql_ok(
    "from t | select {z = id + 1, z = amount}",
    options=compact,
  )
  assert_eq(s3, "SELECT id + 1, amount AS z FROM t")

  let s4 = compile_prql_ok(
    "from t | select {z = id + 1, z = amount} | filter z > 0",
    options=compact,
  )
  assert_true(s4.contains("id + 1 AS _expr_0"))

  // Explicit `_expr_0` alias does not collide with synthesized internal alias
  let s5 = compile_prql_ok(
    "from t | select {_expr_0 = id, z = amount, z = b}",
    options=compact,
  )
  assert_eq(s5, "SELECT id AS _expr_0, amount AS _expr_1, b AS z FROM t")

  // Same-source dedup emits single column
  let s6 = compile_prql_ok("from t | select {id, id}", options=compact)
  assert_eq(s6, "SELECT id FROM t")

  // Aggregate duplicate aliases keep no AS on demoted aggregate in final SELECT
  let s7 = compile_prql_ok(
    "from t | group {k} (aggregate {s = sum a, s = sum b}) | filter s > 0",
    options=compact,
  )
  assert_true(
    s7.contains("SELECT k, COALESCE(SUM(a), 0), COALESCE(SUM(b), 0) AS s"),
  )
  assert_true(s7.contains("HAVING COALESCE(SUM(b), 0) > 0"))

  // `select {id = amount, *}` demotes earlier `id = amount` to `_expr_0`
  let s8 = compile_prql_ok(
    "from [{id = 1, amount = 100}] | select {id = amount, *} | sort {id}",
    options=compact,
  )
  assert_true(s8.contains("amount AS _expr_0, id, amount"))
  assert_true(s8.contains("ORDER BY id"))
}

///|
test "Case F: from_text 7-dialect 0-row SQL and JSON negative numbers" {
  let empty_csv = "from_text \"a,b\\n\""
  let sq = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Sqlite),
    format: false,
  })
  assert_eq(sq, "SELECT NULL AS a, NULL AS b WHERE FALSE")

  let pg = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Postgres),
    format: false,
  })
  assert_eq(pg, "SELECT NULL AS a, NULL AS b WHERE FALSE")

  let dk = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Duckdb),
    format: false,
  })
  assert_eq(dk, "SELECT NULL AS a, NULL AS b WHERE FALSE")

  let ch = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Clickhouse),
    format: false,
  })
  assert_eq(ch, "SELECT NULL AS a, NULL AS b WHERE FALSE")

  let gn = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Generic),
    format: false,
  })
  assert_eq(gn, "SELECT NULL AS a, NULL AS b WHERE FALSE")

  let my = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Mysql),
    format: false,
  })
  assert_eq(my, "SELECT NULL AS a, NULL AS b FROM DUAL WHERE FALSE")

  let bq = compile_prql_ok(empty_csv, options={
    ..@sql.CompileOptions::for_dialect(Bigquery),
    format: false,
  })
  assert_eq(bq, "SELECT NULL AS a, NULL AS b LIMIT 0")

  // JSON negatives render cleanly without InvalidIr
  let json_neg = compile_prql_ok(
    "from_text format:json \"[{\\\"a\\\":-7,\\\"b\\\":-1.5,\\\"c\\\":-0}]\"",
    options={ ..@sql.CompileOptions::for_dialect(Sqlite), format: false, },
  )
  assert_eq(json_neg, "SELECT -7 AS a, -1.5 AS b, -0.0 AS c")
}

///|
test "Case J: sql.sqlite temporal normalization and dialect isolation" {
  let prql =
    #|from t
    #|select {
    #|  d = @2026-12-08,
    #|  t1 = @09:30:00,
    #|  t2 = @09:00+0200,
    #|  ts1 = @2026-12-08T09:00:00+08:00,
    #|  ts2 = @2026-12-08T09:00:00+0800,
    #|  ts3 = @2026-12-08t09:00:00z,
    #|  ts4 = @2026-12-08T09:00:00.123+0800,
    #|  fmt = std.date.to_text "%Y-%m-%d" @2026-12-08,
    #|}
  let sq = compile_prql_ok(prql, options={
    ..@sql.CompileOptions::for_dialect(Sqlite),
    format: false,
  })
  assert_true(sq.contains("DATE('2026-12-08') AS d"))
  assert_true(sq.contains("TIME('09:30:00') AS t1"))
  assert_true(sq.contains("TIME('09:00+02:00') AS t2"))
  assert_true(sq.contains("DATETIME('2026-12-08T09:00:00+08:00') AS ts1"))
  assert_true(sq.contains("DATETIME('2026-12-08T09:00:00+08:00') AS ts2"))
  assert_true(sq.contains("DATETIME('2026-12-08T09:00:00Z') AS ts3"))
  assert_true(sq.contains("DATETIME('2026-12-08T09:00:00.123+08:00') AS ts4"))
  assert_true(sq.contains("STRFTIME('%Y-%m-%d', DATE('2026-12-08')) AS fmt"))

  // Verify other dialects are unaffected
  let pg = compile_prql_ok(
    "from t | select {d = @2026-12-08, t = @09:30:00, ts = @2026-12-08T09:00:00+08:00}",
    options={ ..@sql.CompileOptions::for_dialect(Postgres), format: false, },
  )
  assert_true(pg.contains("DATE '2026-12-08' AS d"))
  assert_true(pg.contains("TIME '09:30:00' AS t"))
  assert_true(
    pg.contains("TIMESTAMP WITH TIME ZONE '2026-12-08T09:00:00+08:00' AS ts"),
  )

  let ch = compile_prql_ok(
    "from t | select {d = @2026-12-08, t = @09:30:00, ts = @2026-12-08T09:00:00Z}",
    options={ ..@sql.CompileOptions::for_dialect(Clickhouse), format: false, },
  )
  assert_true(ch.contains("toDate('2026-12-08') AS d"))
  assert_true(ch.contains("'09:30:00' AS t"))
  assert_true(
    ch.contains("parseDateTimeBestEffort('2026-12-08T09:00:00Z') AS ts"),
  )
}

///|
test "M2A Case C: open-wildcard partitioned take, window CTE, g6/g7 overwrites, QUALIFY order-only, and 7-dialect matrix" {
  // 1. Open-`*` partitioned `take 1` & `take 2` across all 7 dialects
  let pt1 = "from sales | group dept (sort {-amount, id} | take 1) | sort id"
  let pt2 = "from sales | group dept (sort {-amount, id} | take 2) | sort id"
  let win_flt = "from sales | group dept (sort {-amount, id} | derive { r = row_number this }) | filter r <= 2 | sort id"

  for d in [@sql.Dialect::Generic, Sqlite, Mysql, Clickhouse] {
    let opts = @sql.CompileOptions::for_dialect(d)
    let s1 = compile_prql_ok(pt1, options=opts)
    assert_true(s1.contains("WITH table_0 AS ("))
    assert_true(
      s1.contains(
        "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY amount DESC, id) AS _mp_expr_0",
      ),
    )
    assert_true(s1.contains("WHERE\n  _mp_expr_0 <= 1"))
    let wf = compile_prql_ok(win_flt, options=opts)
    assert_true(wf.contains("WITH table_0 AS ("))
    assert_true(wf.contains("WHERE\n  _mp_expr_0 <= 2"))
    assert_true(wf.contains("_mp_expr_0 AS r"))
  }

  // Postgres: `take 1` preserves `DISTINCT ON`; `take 2` uses CTE; post-window filter uses CTE
  let pg_opts = @sql.CompileOptions::for_dialect(Postgres)
  let pg_pt1 = compile_prql_ok(pt1, options=pg_opts)
  assert_true(pg_pt1.contains("DISTINCT ON (dept)"))
  let pg_pt2 = compile_prql_ok(pt2, options=pg_opts)
  assert_true(pg_pt2.contains("WITH table_0 AS ("))
  assert_true(pg_pt2.contains("WHERE\n  _mp_expr_0 <= 2"))
  let pg_wf = compile_prql_ok(win_flt, options=pg_opts)
  assert_true(pg_wf.contains("WITH table_0 AS ("))
  assert_true(pg_wf.contains("WHERE\n  _mp_expr_0 <= 2"))
  assert_true(pg_wf.contains("_mp_expr_0 AS r"))

  // DuckDB & BigQuery: partitioned `take` and post-window filter preserve `QUALIFY`
  for d in [@sql.Dialect::Duckdb, Bigquery] {
    let opts = @sql.CompileOptions::for_dialect(d)
    let q1 = compile_prql_ok(pt1, options=opts)
    assert_true(q1.contains("QUALIFY"))
    assert_false(q1.contains("WITH "))
    let qwf = compile_prql_ok(win_flt, options=opts)
    assert_true(qwf.contains("QUALIFY"))
    assert_false(qwf.contains("WITH "))
    // Window ONLY in ORDER BY with open `*` and QUALIFY splits CTE cleanly (L8478-8487 fix)
    let q_ord = compile_prql_ok(
      "from sales | window sort:id (derive { r = row_number this }) | filter amount > 100 | sort r | select !{r}",
      options=opts,
    )
    assert_true(q_ord.contains("WITH table_0 AS ("))
    assert_true(q_ord.contains("ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0"))
    assert_true(q_ord.contains("QUALIFY\n    amount > 100"))
    assert_true(q_ord.contains("ORDER BY\n  _mp_expr_0"))
  }

  // 2. g6 and g7 open-`*` + `group` overwrite cases (all CTE computes isolated as `_mp_expr_k`; logical aliases restored in outer SELECT)
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  // Open-`*` group overwrite with a known key `dept` must not emit `*, _mp_expr_0 AS dept`
  // in final output (the old `dept` would shadow the new value): Batch 1D rejects with
  // schema_required_for_overwrite. The same decision applies to the take-1 form.
  let _ = compile_prql_err(
    "from sales | group dept (sort amount | derive { dept = amount, r = row_number amount }) | filter r == 1 | sort id",
    SchemaRequiredForOverwrite,
    options=sq_opts,
  )
  let _ = compile_prql_err(
    "from sales | group dept (derive { dept = id } | sort {-amount, id} | take 1) | sort id",
    SchemaRequiredForOverwrite,
    options=sq_opts,
  )

  // 3. Base-column overwrite by a window compute in final open output is rejected
  //    with schema_required_for_overwrite (old `amount` would stay inside `*`).
  let _ = compile_prql_err(
    "from sales | window sort:id (derive { amount = sum amount }) | filter amount > 100 | sort id",
    SchemaRequiredForOverwrite,
    options=sq_opts,
  )

  let excl_sql = compile_prql_ok(
    "from sales | window sort:id (derive { r = row_number this }) | filter r <= 2 | select !{r} | sort id",
    options=sq_opts,
  )
  assert_true(
    excl_sql.contains("ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0"),
  )
  assert_true(
    excl_sql.contains("SELECT\n  *\nFROM\n  table_0\nWHERE\n  _mp_expr_0 <= 2"),
  )

  let rederive_sql = compile_prql_ok(
    "from sales | window sort:id (derive { r = row_number this }) | filter r <= 2 | derive { r = r * 10 } | sort id",
    options=sq_opts,
  )
  assert_true(
    rederive_sql.contains("ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0"),
  )
  assert_true(rederive_sql.contains("_mp_expr_0 * 10 AS r"))
  assert_true(rederive_sql.contains("WHERE\n  _mp_expr_0 <= 2"))

  let reorder_sql = compile_prql_ok(
    "from sales | window sort:id (derive { r = row_number this }) | filter r <= 2 | select { r, sales.* } | sort id",
    options=sq_opts,
  )
  assert_true(
    reorder_sql.contains(
      "SELECT\n    ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0,\n    *\n  FROM\n    sales",
    ),
  )
  assert_true(
    reorder_sql.contains(
      "SELECT\n  _mp_expr_0 AS r,\n  *\nFROM\n  table_0\nWHERE\n  _mp_expr_0 <= 2",
    ),
  )

  // 4. Multi-table join narrowed to single wildcard `e.*` succeeds; unmaterialized `d.id` rejected
  let narrow_join_ptake = compile_prql_ok(
    "from e=employees | join d=departments (e.dept_id == d.id) | group d.name (sort {-e.salary, e.id} | take 1) | select { e.* }",
    options=sq_opts,
  )
  assert_true(
    narrow_join_ptake.contains(
      "SELECT\n    ROW_NUMBER() OVER (PARTITION BY d.name ORDER BY e.salary DESC, e.id) AS _mp_expr_0,\n    e.*",
    ),
  )
  let _ = compile_prql_err(
    "from e=employees | join d=departments (e.dept_id == d.id) | group d.name (sort {-e.salary, e.id} | take 1) | filter d.id == 20 | select { e.* }",
    UnsupportedFeature,
    options=sq_opts,
  )
}

///|
test "M2A review fixes: B1 open-wildcard set-op extra columns and B2 unreferenced base-column shadowing" {
  let sq_opts = @sql.CompileOptions::for_dialect(Sqlite)
  let pg_opts = @sql.CompileOptions::for_dialect(Postgres)
  let gen_opts = @sql.CompileOptions::for_dialect(Generic)

  // B1: Open-wildcard CTE with extra hidden physical columns cannot enter set operations (left or right, append/remove/intersect)
  let b1_sqlite_cases : Array[String] = [
    "from t | group dept (sort id | take 1) | append t", "from t | sort id | derive { r = row_number this } | filter r <= 2 | select !{r} | append t",
    "from t | append (from t | group dept (sort id | take 1))", "from t | append (from t | sort id | derive { r = row_number this } | filter r <= 2 | select !{r})",
    "let top1 = (from t | group dept (sort id | take 1))\nfrom top1 | append t",
    "let top1 = (from t | group dept (sort id | take 1))\nfrom t | append top1",
    "let ranked = (from t | sort id | derive { r = row_number this } | filter r <= 2)\nfrom ranked | select !{r} | append t",
  ]
  for src in b1_sqlite_cases {
    let _ = compile_prql_err(src, UnsupportedFeature, options=sq_opts)
  }
  // B1 on Generic & Postgres for append, remove, intersect (both left and right)
  let b1_compound_cases : Array[String] = [
    "from t | group dept (sort id | take 2) | append t", "from t | append (from t | group dept (sort id | take 2))",
    "from t | group dept (sort id | take 2) | remove t", "from t | remove (from t | group dept (sort id | take 2))",
    "from t | group dept (sort id | take 2) | intersect t", "from t | intersect (from t | group dept (sort id | take 2))",
    "from t | sort id | derive { r = row_number this } | filter r <= 2 | select !{r} | remove t",
    "from t | intersect (from t | sort id | derive { r = row_number this } | filter r <= 2 | select !{r})",
  ]
  for src in b1_compound_cases {
    let _ = compile_prql_err(src, UnsupportedFeature, options=gen_opts)
    let _ = compile_prql_err(src, UnsupportedFeature, options=pg_opts)
  }
  // Closed schema after partitioned take or window filter STILL compiles cleanly into set operations
  let closed_append = compile_prql_ok(
    "from t | group dept (sort id | take 1) | select { id, dept } | append (from t | select { id, dept })",
    options=sq_opts,
  )
  assert_true(closed_append.contains("UNION ALL"))
  // Postgres DISTINCT ON `take 1` emits no extra hidden columns, so open append stays valid
  let pg_distinct_append = compile_prql_ok(
    "from t | group dept (sort id | take 1) | append t",
    options=pg_opts,
  )
  assert_true(pg_distinct_append.contains("DISTINCT ON (dept)"))
  assert_true(pg_distinct_append.contains("UNION ALL"))

  // B2 Repro 1: unreferenced base-table column `t.x` (and `_expr_0`) cannot shadow window `x = row_number this`
  let b2_repro1 = compile_prql_ok(
    "from t | sort id | derive { x = row_number this } | filter x <= 2 | derive { z = x + 1 }",
    options=sq_opts,
  )
  assert_eq(
    b2_repro1,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0,
      #|    *
      #|  FROM
      #|    t
      #|)
      #|SELECT
      #|  *,
      #|  _mp_expr_0 AS x,
      #|  _mp_expr_0 + 1 AS z
      #|FROM
      #|  table_0
      #|WHERE
      #|  _mp_expr_0 <= 2
      #|ORDER BY
      #|  id
    ),
  )

  // B2 Repro 2: unreferenced base-table column `t.x` (and `_expr_0`/`_expr_1`) cannot shadow scalar `x = id + 3` across partitioned take CTE
  let b2_repro2 = compile_prql_ok(
    "from t | derive { x = id + 3 } | group dept (sort id | take 1) | filter x > 5",
    options=sq_opts,
  )
  assert_eq(
    b2_repro2,
    (
      #|WITH table_0 AS (
      #|  SELECT
      #|    id + 3 AS _mp_expr_0,
      #|    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS _mp_expr_1,
      #|    *
      #|  FROM
      #|    t
      #|)
      #|SELECT
      #|  *,
      #|  _mp_expr_0 AS x
      #|FROM
      #|  table_0
      #|WHERE
      #|  _mp_expr_1 <= 1
      #|  AND _mp_expr_0 > 5
    ),
  )

  // B2-R1: open-`*` CTEs use private `_mp_expr_*` namespace while closed CTEs still use `_expr_*`
  let closed_ptake = compile_prql_ok(
    "from t | group dept (sort id | take 1) | select { id, dept }",
    options=sq_opts,
  )
  assert_true(closed_ptake.contains("AS _expr_0"))
  assert_false(closed_ptake.contains("_mp_expr_"))
  let open_ptake = compile_prql_ok(
    "from t | group dept (sort id | take 1)",
    options=sq_opts,
  )
  assert_true(open_ptake.contains("AS _mp_expr_0"))
  assert_false(open_ptake.contains("AS _expr_0"))
}

///|
test "Batch 1: open-wildcard CTE helper isolation places SQLite helpers before wildcard" {
  let sq = @sql.CompileOptions::for_dialect(@sql.Dialect::Sqlite)
  // Partitioned take on an input relation that may already expose a historical `_mp_expr_0`
  // projects the fresh helper BEFORE `*` so SQLite keeps the fresh helper's name.
  let stage_ptake = compile_prql_ok(
    "from stage | group dept (sort {-id} | take 1)",
    options=sq,
  )
  assert_true(
    stage_ptake.contains(
      "SELECT\n    ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id DESC) AS _mp_expr_0,\n    *\n  FROM\n    stage",
    ),
  )
  assert_false(stage_ptake.contains("*,\n    ROW_NUMBER()"))

  // Ordinary window compute + post-window filter shares the same projection rule.
  let win_filter = compile_prql_ok(
    "from stage | sort id | derive { r = row_number this } | filter r == 1",
    options=sq,
  )
  assert_true(
    win_filter.contains(
      "SELECT\n    ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_0,\n    *\n  FROM\n    stage",
    ),
  )
  assert_true(
    win_filter.contains(
      "SELECT\n  *,\n  _mp_expr_0 AS r\nFROM\n  table_0\nWHERE\n  _mp_expr_0 = 1",
    ),
  )

  // Multiple internal helpers preserve their deterministic generation order before `*`.
  let multi = compile_prql_ok(
    "from stage | derive { a = row_number this, b = lag id } | filter a <= 2",
    options=sq,
  )
  assert_true(
    multi.contains(
      "SELECT\n    ROW_NUMBER() OVER () AS _mp_expr_0,\n    LAG(id, 1) OVER () AS _mp_expr_1,\n    *\n  FROM\n    stage",
    ),
  )

  // Explicit user reference to a reserved-prefix column stays protected: helper skips `_mp_expr_0`.
  let explicit = compile_prql_ok(
    "from weird | derive { r = row_number this } | filter _mp_expr_0 > 0",
    options=sq,
  )
  assert_true(
    explicit.contains(
      "ROW_NUMBER() OVER () AS _mp_expr_1,\n    *\n  FROM\n    weird",
    ),
  )
  assert_true(explicit.contains("WHERE\n  _mp_expr_0 > 0"))
  // Case-insensitive folding still reserves `_mp_expr_0`.
  let folded = compile_prql_ok(
    "from weird | derive { r = row_number this } | filter _MP_EXPR_0 > 0",
    options=sq,
  )
  assert_true(
    folded.contains(
      "ROW_NUMBER() OVER () AS _mp_expr_1,\n    *\n  FROM\n    weird",
    ),
  )

  // Closed projection and non-wildcard stages keep existing `_expr_*` naming untouched.
  let closed = compile_prql_ok(
    "from t | group dept (sort id | take 1) | select { id, dept }",
    options=sq,
  )
  assert_true(closed.contains("AS _expr_0"))
  assert_false(closed.contains("_mp_expr_"))

  // Deterministic output across repeated compilation.
  let det_src = "from stage | sort id | derive { r = row_number this } | filter r <= 2 | derive { z = r + 1 }"
  assert_eq(
    compile_prql_ok(det_src, options=sq),
    compile_prql_ok(det_src, options=sq),
  )

  // Non-SQLite targets keep their original physical projection order (wildcard before helper).
  for
    d in [
      @sql.Dialect::Generic,
      @sql.Dialect::Postgres,
      @sql.Dialect::Mysql,
      @sql.Dialect::Clickhouse,
      @sql.Dialect::Ansi,
      @sql.Dialect::Mssql,
      @sql.Dialect::Redshift,
      @sql.Dialect::Glaredb,
    ] {
    let other = compile_prql_ok(
      "from t | group dept (sort id | take 2)",
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(other.contains("*,\n    ROW_NUMBER()"))
    assert_false(
      other.contains(
        "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS _mp_expr_0,\n    *",
      ),
    )
  }
  let ora = compile_prql_ok(
    "from t | group dept (sort id | take 2)",
    options=@sql.CompileOptions::for_dialect(@sql.Dialect::Oracle),
  )
  assert_true(ora.contains("\"t\".*,\n    ROW_NUMBER()"))
  // QUALIFY-capable dialects keep emitting QUALIFY (no helper CTE introduced).
  for
    d in [@sql.Dialect::Duckdb, @sql.Dialect::Bigquery, @sql.Dialect::Snowflake] {
    let q = compile_prql_ok(
      "from t | group dept (sort id | take 2)",
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(q.contains("QUALIFY"))
    assert_false(q.contains("_mp_expr_0"))
  }
  // PostgreSQL top-1 DISTINCT ON path remains free of partitioned-take CTE.
  let pg_pt1 = compile_prql_ok(
    "from sales | group dept (sort {-amount, id} | take 1)",
    options=@sql.CompileOptions::for_dialect(@sql.Dialect::Postgres),
  )
  assert_true(pg_pt1.contains("DISTINCT ON (dept)"))
  assert_false(pg_pt1.contains("_mp_expr_0"))

  // Existing open-wildcard set-op rejection remains intact.
  let _ = compile_prql_err(
    "from t | group dept (sort id | take 1) | append t",
    UnsupportedFeature,
    options=sq,
  )
}

///|
test "Batch 1 Round 2: SQLite helper family roots skip suffixed historical references" {
  let sq = @sql.CompileOptions::for_dialect(@sql.Dialect::Sqlite)
  // Explicit suffixed historical reference protects both the full name and its
  // `_mp_expr_0` family root; the fresh helper moves to `_mp_expr_1`.
  let suffix = compile_prql_ok(
    "from w\ngroup dept (sort id | take 2)\nfilter `_mp_expr_0:1` == 1",
    options=sq,
  )
  assert_true(
    suffix.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id) AS _mp_expr_1,\n    *\n  FROM\n    w",
    ),
  )
  assert_false(suffix.contains("AS _mp_expr_0,"))
  assert_true(suffix.contains("\"_mp_expr_0:1\" = 1"))

  // ASCII case folding: uppercase reference reserves the same lowercase root.
  let suffix_upper = compile_prql_ok(
    "from w\ngroup dept (sort id | take 2)\nfilter `_MP_EXPR_0:1` == 1",
    options=sq,
  )
  assert_true(suffix_upper.contains("AS _mp_expr_1,"))
  assert_false(suffix_upper.contains("AS _mp_expr_0,"))
  assert_true(suffix_upper.contains("\"_MP_EXPR_0:1\" = 1"))

  // Deeper numeric suffix `:2` also protects its root.
  let suffix2 = compile_prql_ok(
    "from w\ngroup dept (sort id | take 2)\nfilter `_mp_expr_0:2` == 1",
    options=sq,
  )
  assert_true(suffix2.contains("AS _mp_expr_1,"))
  assert_false(suffix2.contains("AS _mp_expr_0,"))

  // Multiple referenced families reserve both roots 0 and 1; two fresh helpers
  // allocated in one stage skip to `_mp_expr_2` / `_mp_expr_3`.
  let multi = compile_prql_ok(
    "from w\nfilter `_mp_expr_0:1` > 0 && `_mp_expr_1:1` > 0\nsort id\nderive { a = row_number this, b = rank this }\nfilter a <= 2",
    options=sq,
  )
  assert_true(multi.contains("ROW_NUMBER() OVER (ORDER BY id) AS _mp_expr_2,"))
  assert_true(multi.contains("RANK() OVER (ORDER BY id) AS _mp_expr_3,"))

  // `_mp_expr_12:34` protects root `_mp_expr_12`: referencing roots 0..11 explicitly
  // as well forces the allocator past the protected root to `_mp_expr_13`.
  let roots12 = compile_prql_ok(
    "from t\nfilter _mp_expr_0 > 0 && _mp_expr_1 > 0 && _mp_expr_2 > 0 && _mp_expr_3 > 0 && _mp_expr_4 > 0 && _mp_expr_5 > 0 && _mp_expr_6 > 0 && _mp_expr_7 > 0 && _mp_expr_8 > 0 && _mp_expr_9 > 0 && _mp_expr_10 > 0 && _mp_expr_11 > 0 && `_mp_expr_12:34` > 0\nsort id\nderive { r = row_number this }\nfilter r <= 2",
    options=sq,
  )
  assert_true(roots12.contains("AS _mp_expr_13,"))
  assert_false(roots12.contains("AS _mp_expr_12,"))
  assert_true(roots12.contains("\"_mp_expr_12:34\" > 0"))

  // Overlong decimal suffix must not overflow or panic; it protects only itself,
  // leaving the short `_mp_expr_0` candidate available.
  let long = compile_prql_ok(
    "from t\nsort id\nderive { r = row_number this }\nfilter r <= 2 && `_mp_expr_999999999999999999999999999999:999999999999999999999999999999` > 0",
    options=sq,
  )
  assert_true(long.contains("AS _mp_expr_0,"))
  assert_true(
    long.contains(
      "\"_mp_expr_999999999999999999999999999999:999999999999999999999999999999\" > 0",
    ),
  )

  // Ordinary colon-containing business fields and non-candidate lookalikes are
  // not treated as helper families and do not shift helper numbering.
  let colon = compile_prql_ok(
    "from t\nfilter `price:usd` > 0 && `_mp_expr_0:abc` > 0 && `_mp_expr_x:1` > 0 && `_mp_expr_0:` > 0 && `business_mp_expr_0:1` > 0\nsort id\nderive { r = row_number this }\nfilter r <= 2",
    options=sq,
  )
  assert_true(colon.contains("AS _mp_expr_0,"))
  assert_true(colon.contains("\"price:usd\" > 0"))
  assert_true(colon.contains("\"_mp_expr_0:abc\" > 0"))
  assert_true(colon.contains("\"_mp_expr_x:1\" > 0"))
  assert_true(colon.contains("\"_mp_expr_0:\" > 0"))
  assert_true(colon.contains("\"business_mp_expr_0:1\" > 0"))

  // Direct root references keep the pre-existing single-name protection.
  let direct = compile_prql_ok(
    "from weird\nsort id\nderive { r = row_number this }\nfilter _mp_expr_0 > 0",
    options=sq,
  )
  assert_true(direct.contains("AS _mp_expr_1,"))
  assert_false(direct.contains("AS _mp_expr_0,"))

  // Closed projection still uses `_expr_*` and is unaffected by suffix protection.
  let closed = compile_prql_ok(
    "from t\nfilter `_mp_expr_0:1` > 0\ngroup dept (sort id | take 1)\nselect { id, dept }",
    options=sq,
  )
  assert_true(closed.contains("AS _expr_0"))
  assert_false(closed.contains("AS _mp_expr_"))
  assert_true(closed.contains("\"_mp_expr_0:1\" > 0"))

  // Non-SQLite dialects keep their original helper naming and wildcard-first shape.
  for
    d in [
      @sql.Dialect::Generic,
      @sql.Dialect::Postgres,
      @sql.Dialect::Mysql,
      @sql.Dialect::Clickhouse,
      @sql.Dialect::Ansi,
      @sql.Dialect::Mssql,
      @sql.Dialect::Redshift,
      @sql.Dialect::Glaredb,
    ] {
    let other = compile_prql_ok(
      "from t\nfilter `_mp_expr_0:1` == 1\ngroup dept (sort id | take 2)",
      options=@sql.CompileOptions::for_dialect(d),
    )
    assert_true(other.contains("*,\n    ROW_NUMBER()"))
    assert_true(other.contains("AS _mp_expr_0"))
    assert_false(other.contains("AS _mp_expr_1"))
  }

  // Deterministic output across repeated compilation of the new path.
  let det_src = "from w\ngroup dept (sort id | take 2)\nfilter `_mp_expr_0:1` == 1"
  assert_eq(
    compile_prql_ok(det_src, options=sq),
    compile_prql_ok(det_src, options=sq),
  )
}

///|
test "M2B Case G: sql.any precedence matrix across compile and inspect_sql_plan" {
  // Distinguish dialects via pagination (`TOP (3)` vs `LIMIT 3` vs `FETCH FIRST 3 ROWS ONLY`)
  // and quoting (`"t"` on Snowflake/Oracle vs `t` on Generic/MSSQL).
  let no_hdr = "from t | take 3"
  let any_hdr = "prql target:sql.any\nfrom t | take 3"
  let mssql_hdr = "prql target:sql.mssql\nfrom t | take 3"
  let ora_hdr = "prql target:sql.oracle\nfrom t | take 3"

  // No override: no header / sql.any -> Generic; concrete header -> that dialect.
  assert_true(compile_prql_ok(no_hdr).contains("LIMIT 3"))
  assert_true(compile_prql_ok(any_hdr).contains("LIMIT 3"))
  assert_true(compile_prql_ok(mssql_hdr).contains("TOP (3)"))
  assert_true(compile_prql_ok(ora_hdr).contains("FETCH FIRST 3 ROWS ONLY"))

  // Explicit override wins over both `sql.any` and concrete headers.
  let ora_opts = @sql.CompileOptions::for_dialect(Oracle)
  let sf_opts = @sql.CompileOptions::for_dialect(Snowflake)
  let ms_opts = @sql.CompileOptions::for_dialect(Mssql)
  assert_true(
    compile_prql_ok(any_hdr, options=ms_opts).contains("SELECT\n  TOP (3)") ||
    compile_prql_ok(any_hdr, options=ms_opts).contains("SELECT TOP (3)"),
  )
  assert_true(
    compile_prql_ok(mssql_hdr, options=ora_opts).contains(
      "FETCH FIRST 3 ROWS ONLY",
    ),
  )
  assert_true(
    compile_prql_ok(ora_hdr, options=sf_opts).contains("FROM\n  \"t\"\nLIMIT 3"),
  )

  // inspect_query_plan normalizes `sql.any` to `Generic` and respects overrides.
  guard @semantic.resolve(any_hdr) is Ok(q_any) else { fail("resolve failed") }
  guard @sql.inspect_query_plan(q_any) is Ok(plan_any) else {
    fail("inspect failed")
  }
  assert_eq(plan_any.dialect, @sql.Dialect::Generic)
  guard @sql.inspect_query_plan(q_any, options=ms_opts) is Ok(plan_ms) else {
    fail("inspect override failed")
  }
  assert_eq(plan_ms.dialect, @sql.Dialect::Mssql)
  assert_true(plan_ms.main_sql.contains("TOP (3)"))
}

///|
test "M2B Case G: ANSI, MSSQL, Snowflake, Redshift, GlareDB, and Oracle lowering & A1-A5 invariants" {
  let ansi = @sql.CompileOptions::for_dialect(Ansi)
  let mssql = @sql.CompileOptions::for_dialect(Mssql)
  let sf = @sql.CompileOptions::for_dialect(Snowflake)
  let rs = @sql.CompileOptions::for_dialect(Redshift)
  let gl = @sql.CompileOptions::for_dialect(Glaredb)
  let ora = @sql.CompileOptions::for_dialect(Oracle)

  // --- 1. ANSI ---
  let ansi_q = compile_prql_ok(
    "from t | filter name ~= \"abc\" && id > $min_id | derive { q = a / b, iq = a // b, m = a % b, s = f\"{x}-{y}\", iv = 3days, any_ok = true } | select { id, q, iq, m, s, iv } | sort id | take 5..15",
    options=ansi,
  )
  assert_true(ansi_q.contains("REGEXP(name, 'abc')"))
  assert_true(ansi_q.contains("$min_id"))
  assert_true(ansi_q.contains("CAST(a AS DOUBLE PRECISION) / b"))
  assert_true(ansi_q.contains("CAST((a - MOD(a, b)) / b AS BIGINT) AS iq"))
  assert_true(ansi_q.contains("MOD(a, b)"))
  assert_true(ansi_q.contains("CONCAT(x, '-', y)"))
  assert_true(ansi_q.contains("INTERVAL '3' DAY"))
  assert_true(ansi_q.contains("OFFSET 4 ROWS FETCH NEXT 11 ROWS ONLY"))
  let _ = compile_prql_err(
    "from t | derive { d = (dt | std.date.to_text \"%Y-%m-%d\") } | select { d }",
    UnsupportedFeature,
    options=ansi,
  )
  let ansi_rm = compile_prql_ok(
    "from a | select { id } | remove (from b | select { id })",
    options=ansi,
  )
  assert_true(ansi_rm.contains("EXCEPT ALL"))
  let ansi_loop = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    options=ansi,
  )
  assert_true(ansi_loop.contains("WITH RECURSIVE table_0(n) AS ("))

  // --- 2. MSSQL (A1 pagination, A2 3-valued booleans, A3 loop, A4 windows, unicode/trailing spaces, DATEADD, FORMAT, STDEV, GROUP BY const, multiset BIGINT) ---
  let ms_top0 = compile_prql_ok(
    "from t | select { id } | take 0",
    options=mssql,
  )
  assert_true(ms_top0.contains("SELECT TOP (0)"))
  let ms_top_p = compile_prql_ok(
    "from t | select { id } | take $n",
    options=mssql,
  )
  assert_true(ms_top_p.contains("SELECT TOP (@n)"))
  // Unsorted OFFSET/FETCH adds ORDER BY (SELECT NULL)
  let ms_off_unsorted = compile_prql_ok(
    "from t | select { id } | take 5..10",
    options=mssql,
  )
  assert_true(ms_off_unsorted.contains("ORDER BY\n  (SELECT NULL)"))
  assert_true(ms_off_unsorted.contains("OFFSET 4 ROWS FETCH NEXT 6 ROWS ONLY"))
  // Compound append + take 5 wraps UNION ALL in CTE so TOP (5) applies to the union!
  let ms_union_top = compile_prql_ok(
    "from a | select { id } | append (from b | select { id }) | take 5",
    options=mssql,
  )
  assert_true(ms_union_top.contains("WITH table_0 AS ("))
  assert_true(ms_union_top.contains("SELECT TOP (5)"))
  // A2: 3-valued boolean separation in SELECT vs WHERE vs HAVING vs CASE vs SString
  let ms_bool = compile_prql_ok(
    "from t | filter active && flag == null && s\"raw_check(x) = 1\" | derive { t_lit = true, f_lit = false, cmp = (a > 0 && b > 0), is_n = (c == null), c_val = case [a > 0 => 1, true => 0] } | select { t_lit, f_lit, cmp, is_n, c_val }",
    options=mssql,
  )
  assert_true(ms_bool.contains("1 AS t_lit"))
  assert_true(ms_bool.contains("0 AS f_lit"))
  assert_true(
    ms_bool.contains(
      "CASE WHEN a > 0 AND b > 0 THEN 1 WHEN NOT (a > 0 AND b > 0) THEN 0 ELSE NULL END AS cmp",
    ),
  )
  assert_true(ms_bool.contains("CASE WHEN c IS NULL THEN 1 ELSE 0 END AS is_n"))
  assert_true(ms_bool.contains("active <> 0"))
  assert_true(ms_bool.contains("flag IS NULL"))
  assert_true(ms_bool.contains("(raw_check(x) = 1)"))
  assert_false(ms_bool.contains("raw_check(x) = 1 <> 0"))
  // A2: std.any / std.every preserve 3-valued NULL semantics & HAVING wraps scalar MAX with <> 0
  let ms_any_every = compile_prql_ok(
    "from t | group dept (aggregate { a = any ok, e = every (x > 0) }) | filter a",
    options=mssql,
  )
  assert_true(
    ms_any_every.contains(
      "MAX(CASE WHEN ok <> 0 THEN 1 WHEN NOT (ok <> 0) THEN 0 ELSE NULL END) AS a",
    ),
  )
  assert_true(
    ms_any_every.contains(
      "MIN(CASE WHEN x > 0 THEN 1 WHEN NOT (x > 0) THEN 0 ELSE NULL END) AS e",
    ),
  )
  assert_true(ms_any_every.contains("HAVING"))
  assert_true(ms_any_every.contains("<> 0"))
  // A2/B2: volatile SString inside 3-valued scalar comparison is rejected (plain CTEs are not materialized in MSSQL)
  let _ = compile_prql_err(
    "from t | derive { v = s\"NEWID()\" } | select { flag = v > 0 }",
    UnsupportedFeature,
    options=mssql,
  )
  // MSSQL unicode strings, trailing-space-safe text ops, DATEADD, FORMAT, STDEV, CEILING, LOG, ROUND(x, 0), GROUP BY (SELECT NULL)
  let ms_exprs = compile_prql_ok(
    "from t | filter (name | std.text.starts_with \"ab \") && (name | std.text.contains \"xy\") | derive { ln_s = (name | std.text.length), d1 = dt + 3days, d2 = dt - 2hours, fmt = (dt | std.date.to_text \"%Y-%m-%d\"), c = (v | std.math.ceil), l = (v | std.math.ln), r = (v | std.math.round), q = a / b, iq = a // b, dt_lit = @2024-01-15, tm_lit = @12:30:00, ts_lit = @2024-01-15T12:30:00Z } | select { ln_s, d1, d2, fmt, c, l, r, q, iq, dt_lit, tm_lit, ts_lit }",
    options=mssql,
  )
  assert_true(ms_exprs.contains("LEN(CAST(name AS NVARCHAR(MAX)) + N'#') - 1"))
  assert_true(ms_exprs.contains("CHARINDEX(N'xy', name) > 0"))
  assert_true(ms_exprs.contains("DATEADD(DAY, 3, dt)"))
  assert_true(ms_exprs.contains("DATEADD(HOUR, -2, dt)"))
  assert_true(ms_exprs.contains("FORMAT(dt, N'yyyy-MM-dd')"))
  assert_true(ms_exprs.contains("CEILING(v)"))
  assert_true(ms_exprs.contains("LOG(v)"))
  assert_true(ms_exprs.contains("ROUND(v, 0)"))
  assert_true(ms_exprs.contains("CAST(a AS FLOAT) / b"))
  assert_true(ms_exprs.contains("CAST(a / b AS BIGINT)"))
  assert_true(ms_exprs.contains("CAST(N'2024-01-15' AS DATE)"))
  assert_true(ms_exprs.contains("CAST(N'12:30:00' AS TIME)"))
  assert_true(
    ms_exprs.contains("CAST(N'2024-01-15T12:30:00Z' AS DATETIMEOFFSET)"),
  )
  let ms_gb_const = compile_prql_ok(
    "from t | derive { k = 1 } | group k (aggregate { s = stddev amount })",
    options=mssql,
  )
  assert_true(ms_gb_const.contains("STDEV(amount)"))
  assert_true(ms_gb_const.contains("WITH table_0 AS ("))
  assert_true(ms_gb_const.contains("GROUP BY\n  k"))
  // MSSQL closed remove uses BIGINT cast for SUM(_side), omits RECURSIVE on loop, unsorted ROW_NUMBER uses ORDER BY (SELECT NULL)
  let ms_rm = compile_prql_ok(
    "from a | select { id } | remove (from b | select { id })",
    options=mssql,
  )
  assert_true(
    ms_rm.contains("SUM(CAST(_expr_0 AS BIGINT)) OVER (PARTITION BY id)"),
  )
  let ms_loop = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    options=mssql,
  )
  assert_true(ms_loop.contains("WITH table_0(n) AS ("))
  assert_false(ms_loop.contains("WITH RECURSIVE"))
  guard @semantic.resolve(
      "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    )
    is Ok(q_loop) else {
    fail("resolve loop failed")
  }
  guard @sql.inspect_query_plan(q_loop, options=mssql) is Ok(ms_loop_plan) else {
    fail("inspect loop failed")
  }
  assert_true(ms_loop_plan.is_recursive)
  let ms_unsorted_rn = compile_prql_ok(
    "from t | group dept (take 2) | select { id }",
    options=mssql,
  )
  assert_true(
    ms_unsorted_rn.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY (SELECT NULL))",
    ),
  )
  let ms_zero = compile_prql_ok("from_text \"a,b\\n\"", options=mssql)
  assert_true(ms_zero.contains("WHERE\n  1 = 0"))
  // MSSQL rejections: regex, standalone interval, numeric param, unsorted lag, open remove
  let _ = compile_prql_err(
    "from t | filter name ~= \"a\"",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | select { iv = 3days }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | filter id > $1",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | window (derive { p = lag 1 x }) | select { p }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from a | remove b",
    UnsupportedFeature,
    options=mssql,
  )

  // --- 3. Snowflake (always-quoted idents, QUALIFY, REGEXP_INSTR, BOOLOR_AGG/BOOLAND_AGG, LIMIT NULL OFFSET, RECURSIVE col list) ---
  let sf_qual = compile_prql_ok(
    "from sales | group dept (sort {-amount, id} | take 2)",
    options=sf,
  )
  assert_true(sf_qual.contains("FROM\n  \"sales\""))
  assert_true(sf_qual.contains("QUALIFY"))
  assert_true(
    sf_qual.contains(
      "ROW_NUMBER() OVER (PARTITION BY \"dept\" ORDER BY \"amount\" DESC, \"id\") <= 2",
    ),
  )
  assert_false(sf_qual.contains("WITH "))
  let sf_exprs = compile_prql_ok(
    "from t | filter (name ~= \"abc\") && (name ~= pat) && (name | std.text.starts_with \"a\") | derive { lg = (v | std.math.log10), iv = 2days, iq = a // b, s = \"a\\nb\" } | select { lg, iv, iq, s } | take 5..",
    options=sf,
  )
  assert_true(sf_exprs.contains("REGEXP_INSTR(\"name\", 'abc') > 0"))
  assert_true(
    sf_exprs.contains("WHEN \"pat\" = '' THEN TRUE ELSE REGEXP_INSTR("),
  )
  assert_true(sf_exprs.contains("STARTSWITH(\"name\", 'a')"))
  assert_true(sf_exprs.contains("LOG(10, \"v\")"))
  assert_true(sf_exprs.contains("INTERVAL '2 DAY'"))
  assert_true(sf_exprs.contains("CAST(TRUNC(\"a\" / \"b\") AS BIGINT)"))
  assert_true(sf_exprs.contains("'a\\nb'"))
  assert_true(sf_exprs.contains("LIMIT NULL OFFSET 4"))
  let sf_bool_agg = compile_prql_ok(
    "from t | group dept (aggregate { a = any ok, e = every ok })",
    options=sf,
  )
  assert_true(sf_bool_agg.contains("BOOLOR_AGG(\"ok\") AS \"a\""))
  assert_true(sf_bool_agg.contains("BOOLAND_AGG(\"ok\") AS \"e\""))
  // Snowflake rejects ordered/framed boolean window, date.to_text, $param, open loop, open remove
  let _ = compile_prql_err(
    "from t | window sort:id (derive { a = any ok }) | select { a }",
    UnsupportedFeature,
    options=sf,
  )
  let _ = compile_prql_err(
    "from t | derive { d = (dt | std.date.to_text \"%Y\") } | select { d }",
    UnsupportedFeature,
    options=sf,
  )
  let _ = compile_prql_err(
    "from t | filter id > $x",
    UnsupportedFeature,
    options=sf,
  )
  let _ = compile_prql_err(
    "from t | loop (filter id < 5)",
    UnsupportedFeature,
    options=sf,
  )
  let sf_loop = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    options=sf,
  )
  assert_true(sf_loop.contains("WITH RECURSIVE \"table_0\"(\"n\") AS ("))

  // --- 4. Oracle (A5 no AS on table alias, mixed TableWildcard, FROM DUAL, A2 booleans, A3 WITH(cols), TRUNC/MOD/REGEXP_LIKE/||/STDDEV_SAMP/TO_CHAR/:param) ---
  let ora_join = compile_prql_ok(
    "from e=employees | join d=departments (==dept_id) | filter e.active && e.name ~= \"^A\" && e.id > $min_id | derive { pay = e.salary / 2, iq = e.salary // 2, m = e.salary % 2, full = f\"{e.first}-{e.last}\", fmt = (e.hired | std.date.to_text \"%Y-%m-%d\"), lg = (e.salary | std.math.log10), ts = @2024-01-15T12:30:00Z } | select { e.id, pay, iq, m, full, fmt, lg, ts } | take 3",
    options=ora,
  )
  assert_true(ora_join.contains("\"employees\" \"e\""))
  assert_false(ora_join.contains("\"employees\" AS \"e\""))
  assert_true(ora_join.contains("\"departments\" \"d\""))
  assert_false(ora_join.contains("\"departments\" AS \"d\""))
  assert_true(ora_join.contains("\"e\".\"active\" <> 0"))
  assert_true(ora_join.contains("REGEXP_LIKE(\"e\".\"name\", '^A')"))
  assert_true(ora_join.contains(":min_id"))
  assert_true(ora_join.contains("TRUNC(\"e\".\"salary\" / 2) AS \"iq\""))
  assert_true(ora_join.contains("MOD(\"e\".\"salary\", 2) AS \"m\""))
  assert_true(
    ora_join.contains("\"e\".\"first\" || '-' || \"e\".\"last\" AS \"full\""),
  )
  assert_true(
    ora_join.contains("TO_CHAR(\"e\".\"hired\", 'YYYY-MM-DD') AS \"fmt\""),
  )
  assert_true(ora_join.contains("LOG(10, \"e\".\"salary\") AS \"lg\""))
  assert_true(
    ora_join.contains("TIMESTAMP '2024-01-15 12:30:00+00:00' AS \"ts\""),
  )
  assert_true(ora_join.contains("FETCH FIRST 3 ROWS ONLY"))
  // Oracle mixed wildcard ALWAYS qualifies `table.*` (both single table and open-`*` CTE)
  let ora_mix = compile_prql_ok(
    "from employees | derive { x = 1 }",
    options=ora,
  )
  assert_true(ora_mix.contains("\"employees\".*,"))
  assert_false(ora_mix.contains("SELECT\n  *,"))
  let ora_ptake = compile_prql_ok(
    "from employees | group dept (take 2)",
    options=ora,
  )
  assert_true(ora_ptake.contains("\"employees\".*,"))
  assert_true(
    ora_ptake.contains("ROW_NUMBER() OVER (PARTITION BY \"dept\" ORDER BY 1)"),
  )
  // Oracle FROM DUAL on literal UNION ALL & 0-row from_text & recursive loop base arm
  let ora_lit = compile_prql_ok("from [{a = 1}, {a = 2}]", options=ora)
  assert_true(
    ora_lit.contains(
      "SELECT\n  1 AS \"a\"\nFROM\n  DUAL\nUNION ALL\nSELECT\n  2\nFROM\n  DUAL",
    ),
  )
  let ora_zero = compile_prql_ok("from_text \"a,b\\n\"", options=ora)
  assert_true(ora_zero.contains("FROM\n  DUAL\nWHERE\n  1 = 0"))
  let ora_loop = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    options=ora,
  )
  assert_true(ora_loop.contains("WITH \"table_0\"(\"n\") AS ("))
  assert_false(ora_loop.contains("WITH RECURSIVE"))
  assert_true(ora_loop.contains("FROM\n    DUAL"))
  let ora_std = compile_prql_ok(
    "from t | derive { k = 1 } | group k (aggregate { s = stddev x })",
    options=ora,
  )
  assert_true(ora_std.contains("STDDEV_SAMP(\"x\") AS \"s\""))
  assert_true(ora_std.contains("WITH \"table_0\" AS ("))
  assert_true(ora_std.contains("GROUP BY\n  \"k\""))
  // Oracle rejects TIME literal, TIME cast, open-wildcard loop, double-quote in TO_CHAR format
  let _ = compile_prql_err(
    "from t | select { tm = @12:30:00 }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { tm = (x | as time) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | loop (filter id < 5)",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | derive { d = (dt | std.date.to_text \"\\\"%Y\") } | select { d }",
    UnsupportedFeature,
    options=ora,
  )

  // --- 5. Redshift (||, ~, INTERVAL 'N' UNIT, TO_CHAR, native ROUND, LOG, BOOL_OR/BOOL_AND, STDDEV_SAMP, $1, window remove, RECURSIVE(cols), reject constant window sort) ---
  let rs_q = compile_prql_ok(
    "from t | filter name ~= \"foo\" && id > $1 | derive { q = a / b, r = (1.2345 | std.math.round 2), lg = (v | std.math.log10), s = f\"{a}-{b}\", esc = \"a\\nb\", iv = 2weeks, fmt = (dt | std.date.to_text \"%Y-%m-%d\") } | select { q, r, lg, s, esc, iv, fmt } | take 3..",
    options=rs,
  )
  assert_true(rs_q.contains("name ~ 'foo'"))
  assert_true(rs_q.contains("id > $1"))
  assert_true(rs_q.contains("CAST(a AS DOUBLE PRECISION) / b"))
  assert_true(rs_q.contains("ROUND(1.2345, 2) AS r"))
  assert_false(rs_q.contains("AS NUMERIC"))
  assert_true(rs_q.contains("LOG(v) AS lg"))
  assert_true(rs_q.contains("a || '-' || b AS s"))
  assert_true(rs_q.contains("'a' || CHR(10) || 'b' AS esc"))
  assert_true(rs_q.contains("INTERVAL '14' DAY AS iv"))
  assert_true(rs_q.contains("TO_CHAR(dt, 'YYYY-MM-DD') AS fmt"))
  assert_true(rs_q.contains("OFFSET 2"))
  let rs_agg = compile_prql_ok(
    "from t | group dept (aggregate { s = stddev x, a = any ok, e = every ok })",
    options=rs,
  )
  assert_true(rs_agg.contains("STDDEV_SAMP(x) AS s"))
  assert_true(rs_agg.contains("BOOL_OR(ok) AS a"))
  assert_true(rs_agg.contains("BOOL_AND(ok) AS e"))
  let rs_rm = compile_prql_ok(
    "from a | select { id } | remove (from b | select { id })",
    options=rs,
  )
  assert_true(rs_rm.contains("SUM(_expr_0) OVER (PARTITION BY id)"))
  let rs_loop = compile_prql_ok(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    options=rs,
  )
  assert_true(rs_loop.contains("WITH RECURSIVE table_0(n) AS ("))
  // Redshift rejects named param, constant window sort, open loop, open remove
  let _ = compile_prql_err(
    "from t | filter id > $min_id",
    UnsupportedFeature,
    options=rs,
  )
  let _ = compile_prql_err(
    "from t | derive { k = 1 } | window sort:k (derive { r = row_number this }) | select { r }",
    UnsupportedFeature,
    options=rs,
  )
  let _ = compile_prql_err(
    "from t | loop (filter id < 5)",
    UnsupportedFeature,
    options=rs,
  )
  let _ = compile_prql_err("from a | remove b", UnsupportedFeature, options=rs)

  // --- 6. GlareDB (~, INTERVAL 'N UNIT', /, //, ROUND NUMERIC, CONCAT, conservative rejections) ---
  let gl_q = compile_prql_ok(
    "from t | filter name ~= \"foo\" | derive { q = a / b, iq = a // b, r = (v | std.math.round 2), s = f\"{a}-{b}\", iv = 2weeks } | select { q, iq, r, s, iv } | take 4..",
    options=gl,
  )
  assert_true(gl_q.contains("name ~ 'foo'"))
  assert_true(gl_q.contains("CAST(a AS DOUBLE PRECISION) / b"))
  assert_true(gl_q.contains("CAST(TRUNC(a / b) AS BIGINT) AS iq"))
  assert_true(gl_q.contains("ROUND(CAST(v AS NUMERIC), 2) AS r"))
  assert_true(gl_q.contains("CONCAT(a, '-', b) AS s"))
  assert_true(gl_q.contains("INTERVAL '2 WEEK' AS iv"))
  assert_true(gl_q.contains("OFFSET 3"))
  // GlareDB conservative rejections: date.to_text, $param, remove, intersect, loop
  let _ = compile_prql_err(
    "from t | derive { d = (dt | std.date.to_text \"%Y\") } | select { d }",
    UnsupportedFeature,
    options=gl,
  )
  let _ = compile_prql_err(
    "from t | filter id > $1",
    UnsupportedFeature,
    options=gl,
  )
  let _ = compile_prql_err(
    "from a | select { id } | remove (from b | select { id })",
    UnsupportedFeature,
    options=gl,
  )
  let _ = compile_prql_err(
    "from a | select { id } | intersect (from b | select { id })",
    UnsupportedFeature,
    options=gl,
  )
  let _ = compile_prql_err(
    "from [{n = 1}] | loop (filter n < 4 | select { n = n + 1 })",
    UnsupportedFeature,
    options=gl,
  )
}

///|
test "M2B Codex Stage 2 regressions: B1-B7 & N1" {
  let ansi = @sql.CompileOptions::for_dialect(Ansi)
  let mssql = @sql.CompileOptions::for_dialect(Mssql)
  let sf = @sql.CompileOptions::for_dialect(Snowflake)
  let rs = @sql.CompileOptions::for_dialect(Redshift)
  let ora = @sql.CompileOptions::for_dialect(Oracle)

  // --- B1: MSSQL unsorted compound OFFSET..FETCH wraps in CTE; sorted folds cleanly ---
  let b1_range = compile_prql_ok(
    "from a | select { id } | append (from b | select { id }) | take 2..4",
    options=mssql,
  )
  assert_true(b1_range.contains("WITH table_0 AS ("))
  assert_true(b1_range.contains("ORDER BY\n  (SELECT NULL)"))
  assert_true(b1_range.contains("OFFSET 1 ROWS FETCH NEXT 3 ROWS ONLY"))
  let b1_open = compile_prql_ok(
    "from a | select { id } | append (from b | select { id }) | take 2..",
    options=mssql,
  )
  assert_true(b1_open.contains("WITH table_0 AS ("))
  assert_true(b1_open.contains("ORDER BY\n  (SELECT NULL)"))
  assert_true(b1_open.contains("OFFSET 1 ROWS"))
  let b1_sorted = compile_prql_ok(
    "from a | select { id } | append (from b | select { id }) | sort id | take 2..4",
    options=mssql,
  )
  assert_false(b1_sorted.contains("WITH "))
  assert_true(b1_sorted.contains("UNION ALL"))
  assert_true(
    b1_sorted.contains("ORDER BY\n  id\nOFFSET 1 ROWS FETCH NEXT 3 ROWS ONLY"),
  )

  // --- B2: MSSQL & Oracle reject opaque SString inside 2-eval 3-valued scalar booleans ---
  let _ = compile_prql_err(
    "from t | select { p = s\"CHECKSUM(NEWID())\" > 0 }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | select { p = s\"DBMS_RANDOM.VALUE\" > 0.5 }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (s\"CHECKSUM(NEWID())\" > 0) && active }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | select { p = (x > 0) && (s\"NEWID()\" == null) }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | derive { v = s\"DBMS_RANDOM.VALUE\" } | select { p = v > 0.5 }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | group dept (aggregate { a = any (s\"CHECKSUM(NEWID())\" > 0) })",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | group dept (aggregate { e = every (s\"DBMS_RANDOM.VALUE\" > 0.5) })",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | window partition:dept (derive { a = any (s\"DBMS_RANDOM.VALUE\" > 0.5) }) | select { a }",
    UnsupportedFeature,
    options=ora,
  )
  // validate_only parity (discarded std.count argument) also catches volatile scalarized SString
  let _ = compile_prql_err(
    "from t | aggregate { c = count (s\"CHECKSUM(NEWID())\" > 0) }",
    UnsupportedFeature,
    options=mssql,
  )
  // Single-eval contexts (WHERE filter, IS NULL scalarization, IS NULL any) remain allowed
  let b2_ok_filter = compile_prql_ok(
    "from t | filter s\"CHECKSUM(NEWID())\" > 0 | select { id }",
    options=mssql,
  )
  assert_true(b2_ok_filter.contains("WHERE\n  (CHECKSUM(NEWID())) > 0"))
  let b2_ok_null = compile_prql_ok(
    "from t | select { is_n = s\"NEWID()\" == null }",
    options=mssql,
  )
  assert_true(
    b2_ok_null.contains("CASE WHEN (NEWID()) IS NULL THEN 1 ELSE 0 END AS is_n"),
  )
  let b2_ok_any_null = compile_prql_ok(
    "from t | group dept (aggregate { a = any (s\"NEWID()\" == null) })",
    options=mssql,
  )
  assert_true(
    b2_ok_any_null.contains(
      "MAX(CASE WHEN (NEWID()) IS NULL THEN 1 ELSE 0 END) AS a",
    ),
  )

  // --- B3: MSSQL rejects explicit constant window ORDER BY (while keeping unsorted placeholder) ---
  let _ = compile_prql_err(
    "from t | group dept (sort 1 | take 2)",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | sort 1 | derive { r = rank this }",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | derive { k = \"a\" } | window sort:k (derive { r = row_number this }) | select { r }",
    UnsupportedFeature,
    options=mssql,
  )
  let b3_unsorted = compile_prql_ok(
    "from t | group dept (take 2) | select { id }",
    options=mssql,
  )
  assert_true(
    b3_unsorted.contains(
      "ROW_NUMBER() OVER (PARTITION BY dept ORDER BY (SELECT NULL))",
    ),
  )

  // --- B4: Redshift & MSSQL omit pure-constant window PARTITION BY keys ---
  let b4_str = compile_prql_ok(
    "from t | group \"foo\" (sort id | take 2)",
    options=rs,
  )
  assert_true(b4_str.contains("ROW_NUMBER() OVER (ORDER BY id)"))
  assert_false(b4_str.contains("PARTITION BY"))
  let b4_mix = compile_prql_ok(
    "from t | group { dept, \"foo\" } (sort id | take 2)",
    options=rs,
  )
  assert_true(
    b4_mix.contains("ROW_NUMBER() OVER (PARTITION BY dept ORDER BY id)"),
  )
  assert_false(b4_mix.contains("PARTITION BY dept, 'foo'"))
  assert_false(b4_mix.contains("PARTITION BY 'foo'"))
  let b4_all_const = compile_prql_ok(
    "from t | group { 1, \"foo\" } (sort id | take 2)",
    options=rs,
  )
  assert_true(b4_all_const.contains("ROW_NUMBER() OVER (ORDER BY id)"))
  assert_false(b4_all_const.contains("PARTITION BY"))
  // Redshift does NOT inherit BigQuery's float partition key restriction
  let b4_rs_float = compile_prql_ok(
    "from t | derive { f = (x | as float) } | group f (sort id | take 2)",
    options=rs,
  )
  assert_true(b4_rs_float.contains("PARTITION BY CAST(x AS REAL)"))
  // MSSQL also omits pure-constant window PARTITION BY keys
  let b4_ms_const = compile_prql_ok(
    "from t | group \"foo\" (take 2)",
    options=mssql,
  )
  assert_true(
    b4_ms_const.contains("ROW_NUMBER() OVER (ORDER BY (SELECT NULL))"),
  )
  assert_false(b4_ms_const.contains("PARTITION BY"))

  // --- B5: Snowflake TIMESTAMP_TZ vs TIMESTAMP_NTZ ---
  let b5_same_instant = compile_prql_ok(
    "from t | select { eq_instant = @2024-01-01T12:00:00Z == @2024-01-01T17:00:00+05:00 }",
    options=sf,
  )
  assert_true(
    b5_same_instant.contains(
      "TIMESTAMP_TZ '2024-01-01T12:00:00Z' = TIMESTAMP_TZ '2024-01-01T17:00:00+05:00'",
    ),
  )
  let b5_diff_instant = compile_prql_ok(
    "from t | select { diff_instant = @2024-01-01T12:00:00Z == @2024-01-01T12:00:00+05:00, naive = @2024-01-01T12:00:00 }",
    options=sf,
  )
  assert_true(
    b5_diff_instant.contains(
      "TIMESTAMP_TZ '2024-01-01T12:00:00Z' = TIMESTAMP_TZ '2024-01-01T12:00:00+05:00'",
    ),
  )
  assert_true(
    b5_diff_instant.contains("TIMESTAMP_NTZ '2024-01-01T12:00:00' AS \"naive\""),
  )
  assert_false(b5_diff_instant.contains("TIMESTAMP '"))

  // --- B6: Oracle as bool 3-valued normalization (0/1/2/-1/12/NULL) across proj/cmp/filter/agg ---
  let b6_proj = compile_prql_ok(
    "from t | select { b0 = (0 | as bool), b1 = (1 | as bool), b2 = (2 | as bool), bn = (-1 | as bool), b12 = (12 | as bool), bnull = (null | as bool), cmp2 = ((2 | as bool) == true), cmp0 = ((0 | as bool) == true) }",
    options=ora,
  )
  assert_true(b6_proj.contains("ABS(SIGN(0)) AS \"b0\""))
  assert_true(b6_proj.contains("ABS(SIGN(1)) AS \"b1\""))
  assert_true(b6_proj.contains("ABS(SIGN(2)) AS \"b2\""))
  assert_true(b6_proj.contains("ABS(SIGN(-1)) AS \"bn\""))
  assert_true(b6_proj.contains("ABS(SIGN(12)) AS \"b12\""))
  assert_true(b6_proj.contains("CAST(NULL AS NUMBER(1)) AS \"bnull\""))
  assert_true(b6_proj.contains("ABS(SIGN(2)) AS \"cmp2\""))
  assert_true(b6_proj.contains("ABS(SIGN(0)) AS \"cmp0\""))
  assert_false(b6_proj.contains("CAST(12 AS NUMBER(1))"))
  assert_false(b6_proj.contains("CAST(2 AS NUMBER(1))"))
  let b6_filter = compile_prql_ok(
    "from t | filter (2 | as bool) && (x | as bool) | select { id }",
    options=ora,
  )
  assert_true(b6_filter.contains("ABS(SIGN(2)) <> 0 AND ABS(SIGN(\"x\")) <> 0"))
  let b6_agg = compile_prql_ok(
    "from t | group dept (aggregate { a = any (x | as bool), e = every (x | as bool) })",
    options=ora,
  )
  assert_true(b6_agg.contains("MAX(ABS(SIGN(\"x\"))) AS \"a\""))
  assert_true(b6_agg.contains("MIN(ABS(SIGN(\"x\"))) AS \"e\""))
  // Non-numeric Oracle `as bool` inputs rejected
  let _ = compile_prql_err(
    "from t | select { a = (\"abc\" | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { a = (@2024-01-01 | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { a = (f\"{x}\" | as bool) }",
    UnsupportedFeature,
    options=ora,
  )

  // --- B7: ANSI exact integer DivInt (no DOUBLE PRECISION) + float path + budget ---
  let b7_int = compile_prql_ok(
    "from t | select { big = 9007199254740993 // 1, neg = -9 // 4, half = 9223372036854775807 // 2 }",
    options=ansi,
  )
  assert_true(
    b7_int.contains(
      "CAST((9007199254740993 - MOD(9007199254740993, 1)) / 1 AS BIGINT) AS big",
    ),
  )
  assert_true(b7_int.contains("CAST((-9 - MOD(-9, 4)) / 4 AS BIGINT) AS neg"))
  assert_true(
    b7_int.contains(
      "CAST((9223372036854775807 - MOD(9223372036854775807, 2)) / 2 AS BIGINT) AS half",
    ),
  )
  assert_false(b7_int.contains("DOUBLE PRECISION"))
  let b7_flt = compile_prql_ok(
    "from t | select { f = 5.5 // 2.0 }",
    options=ansi,
  )
  assert_true(
    b7_flt.contains(
      "CAST(CASE WHEN CAST(5.5 AS DOUBLE PRECISION) / 2.0 < 0 THEN CEIL(CAST(5.5 AS DOUBLE PRECISION) / 2.0) ELSE FLOOR(CAST(5.5 AS DOUBLE PRECISION) / 2.0) END AS BIGINT) AS f",
    ),
  )

  // --- N1: Boolean-literal simplification prevents 2^N blowup & MSSQL enforces 10-level CASE limit ---
  let n1_14 = compile_prql_ok(
    "from t | select { p = ((((((((((((((x == true) == true) == true) == true) == true) == true) == true) == true) == true) == true) == true) == true) == true) == true) }",
    options=mssql,
  )
  assert_true(
    n1_14.contains(
      "CASE WHEN x = 1 THEN 1 WHEN NOT (x = 1) THEN 0 ELSE NULL END AS p",
    ),
  )
  assert_true(n1_14.length() < 120)
  // 11-deep non-literal boolean comparison chain hits MSSQL's 10-level CASE limit cleanly
  let _ = compile_prql_err(
    "from t | select { p = (((((((((((a > 0) == (b > 0)) == (c > 0)) == (d > 0)) == (e > 0)) == (f > 0)) == (g > 0)) == (h > 0)) == (i > 0)) == (j > 0)) == (k > 0)) }",
    UnsupportedFeature,
    options=mssql,
  )
  // Explicit nested `case [...]`: depth 10 passes on MSSQL, depth 11 rejects
  let mut case10 = "0"
  for _ in 0..<10 {
    case10 = "case [x > 0 => " + case10 + ", true => 1]"
  }
  let _ = compile_prql_ok(
    "from t | select { c = " + case10 + " }",
    options=mssql,
  )
  let case11 = "case [x > 0 => " + case10 + ", true => 1]"
  let _ = compile_prql_err(
    "from t | select { c = " + case11 + " }",
    UnsupportedFeature,
    options=mssql,
  )

  // --- B2-R1: Multi-expansion text predicates & Snowflake dynamic regex reject opaque SString ---
  let _ = compile_prql_err(
    "from t | filter (x | std.text.starts_with s\"CASE WHEN CHECKSUM(NEWID()) > 0 THEN N'a' ELSE N'bb' END\")",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | derive { p = s\"NEWID()\" } | take 2 | filter (x | std.text.starts_with p)",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | filter (x | std.text.ends_with s\"DBMS_RANDOM.STRING('A', 2)\")",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | filter (s\"DBMS_RANDOM.STRING('A', 2)\" | std.text.ends_with \"ab\")",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | filter (x | std.text.contains s\"RAND_SUB()\")",
    UnsupportedFeature,
    options=mssql,
  )
  let _ = compile_prql_err(
    "from t | filter (x ~= s\"RAND_PAT()\")",
    UnsupportedFeature,
    options=sf,
  )
  // Single-eval text predicates with SString remain allowed in Predicate context
  let b2r1_ok_col = compile_prql_ok(
    "from t | filter (s\"LOWER(x)\" | std.text.starts_with \"a\") | select { id }",
    options=mssql,
  )
  assert_true(b2r1_ok_col.contains("LEFT(CAST(LOWER(x) AS NVARCHAR(MAX))"))
  let b2r1_ok_lit_contains = compile_prql_ok(
    "from t | filter (s\"LOWER(x)\" | std.text.contains \"a\") | select { id }",
    options=mssql,
  )
  assert_true(b2r1_ok_lit_contains.contains("CHARINDEX(N'a', LOWER(x)) > 0"))

  // --- B6-R1: Oracle as bool rejects Case, Coalesce, and cross-CTE non-numeric values (while preserving unknown external columns) ---
  let _ = compile_prql_err(
    "from t | select { p = (case [x > 0 => \"abc\", true => \"def\"] | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = ((\"abc\" ?? \"x\") | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = ((x ?? \"abc\") | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | derive { a = \"abc\" } | take 2 | select { p = (a | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from [{ a = \"abc\" }] | select { p = (a | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | aggregate { c = count ((\"abc\" ?? \"x\") | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  // Unknown external table columns and numeric Case/Coalesce remain allowed on Oracle
  let b6r1_ok = compile_prql_ok(
    "from t | select { p1 = (x | as bool), p2 = ((x ?? 0) | as bool), p3 = (case [x > 0 => 1, true => 0] | as bool) }",
    options=ora,
  )
  assert_true(b6r1_ok.contains("ABS(SIGN(\"x\")) AS \"p1\""))
  assert_true(b6r1_ok.contains("ABS(SIGN(COALESCE(\"x\", 0))) AS \"p2\""))
  assert_true(b6r1_ok.contains("ABS(SIGN(CASE WHEN \"x\" > 0 THEN 1"))

  // --- B7-R1: ANSI DivInt rejects opaque SString in LHS, RHS, float path, cross-CTE, and validate_only ---
  let _ = compile_prql_err(
    "from t | select { q = s\"next_val()\" // 2 }",
    UnsupportedFeature,
    options=ansi,
  )
  let _ = compile_prql_err(
    "from t | select { q = 10 // s\"next_val()\" }",
    UnsupportedFeature,
    options=ansi,
  )
  let _ = compile_prql_err(
    "from t | select { q = s\"next_val()\" // 2.0 }",
    UnsupportedFeature,
    options=ansi,
  )
  let _ = compile_prql_err(
    "from t | derive { v = s\"next_val()\" } | take 2 | select { q = v // 2 }",
    UnsupportedFeature,
    options=ansi,
  )
  let _ = compile_prql_err(
    "from t | aggregate { c = count (s\"next_val()\" // 2) }",
    UnsupportedFeature,
    options=ansi,
  )

  // --- B6-R2: Oracle temporal/interval arithmetic type inference into `as bool` ---
  // Rejected non-numeric temporal/interval results (direct, cross-CTE, and validate_only)
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-01 + 1days) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-01 + 1) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-01 - 1) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (1days + 2days) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (2 * 1days) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (-(1days)) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-02T00:00:00Z - @2024-01-01T00:00:00Z) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | derive { d = @2024-01-01 + 1days } | take 2 | select { p = (d | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | derive { iv = 1days + 2days } | take 2 | select { p = (iv | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | aggregate { c = count ((@2024-01-01 + 1days) | as bool) }",
    UnsupportedFeature,
    options=ora,
  )
  // Preserved numeric results: DATE - DATE (direct & cross-CTE), (DATE + INTERVAL) - DATE, ordinary numeric arithmetic, unknown external columns
  let b6r2_ok = compile_prql_ok(
    "from t | derive { d1 = @2024-01-01, d2 = @2024-01-02 } | take 2 | select { p1 = ((d2 - d1) | as bool), p2 = (((d1 + 1days) - d1) | as bool), p3 = ((x + 1) | as bool) }",
    options=ora,
  )
  assert_true(b6r2_ok.contains("ABS(SIGN(\"d2\" - \"d1\")) AS \"p1\""))
  assert_true(
    b6r2_ok.contains("ABS(SIGN(\"d1\" + INTERVAL '1' DAY - \"d1\")) AS \"p2\""),
  )
  assert_true(b6r2_ok.contains("ABS(SIGN(\"x\" + 1)) AS \"p3\""))

  // --- B6-R3-1: Monotonic Bottom vs Numeric vs Unknown across literal tables & multi-CTE date diffs ---
  let b6r3_lit_minus_col = compile_prql_ok(
    "from [{d=@2024-01-01}] | derive { n = @2024-01-02 - d } | take 2 | select { p = n | as bool }",
    options=ora,
  )
  assert_true(b6r3_lit_minus_col.contains("ABS(SIGN(\"n\")) AS \"p\""))
  let b6r3_col_minus_lit = compile_prql_ok(
    "from [{d=@2024-01-02}] | derive { n = d - @2024-01-01 } | take 2 | select { p = n | as bool }",
    options=ora,
  )
  assert_true(b6r3_col_minus_lit.contains("ABS(SIGN(\"n\")) AS \"p\""))
  let b6r3_col_plus_iv_minus_col = compile_prql_ok(
    "from [{d=@2024-01-01}] | derive { n = (d + 1days) - d } | take 2 | select { p = n | as bool }",
    options=ora,
  )
  assert_true(b6r3_col_plus_iv_minus_col.contains("ABS(SIGN(\"n\")) AS \"p\""))
  let b6r3_multi_stage = compile_prql_ok(
    "from [{d=@2024-01-01}] | derive { d1 = d + 1days } | take 5 | derive { d2 = d1 + 2days } | take 3 | derive { n = d2 - d1 } | take 2 | select { p = n | as bool }",
    options=ora,
  )
  assert_true(b6r3_multi_stage.contains("ABS(SIGN(\"n\")) AS \"p\""))
  // Unknown external column subtracted from DATE literal may be DATE - DATE = NUMBER -> allowed
  let b6r3_ext_date_sub = compile_prql_ok(
    "from t | select { p = (@2024-01-02 - order_date) | as bool }",
    options=ora,
  )
  assert_true(
    b6r3_ext_date_sub.contains(
      "ABS(SIGN(DATE '2024-01-02' - \"order_date\")) AS \"p\"",
    ),
  )

  // --- B6-R3-2: Oracle Table 2-5 `TIMESTAMP ± NUMBER` / `NUMBER + TIMESTAMP` -> `DATE` ---
  let b6r3_ts_num = compile_prql_ok(
    "from t | select { p1 = ((@2024-01-01T00:00:00 + 1) - @2024-01-01) | as bool, p2 = ((1 + @2024-01-01T00:00:00) - @2024-01-01) | as bool, p3 = ((@2024-01-01T00:00:00 - 1) - @2024-01-01) | as bool }",
    options=ora,
  )
  assert_true(b6r3_ts_num.contains("AS \"p1\""))
  assert_true(b6r3_ts_num.contains("AS \"p2\""))
  assert_true(b6r3_ts_num.contains("AS \"p3\""))
  // Bare TIMESTAMP ± NUMBER is DATE (still rejected by `as bool`), and (TIMESTAMP + INTERVAL) - DATE is INTERVAL (still rejected)
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-01T00:00:00 + 1) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = (@2024-01-01T00:00:00 - 1) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
  let _ = compile_prql_err(
    "from t | select { p = ((@2024-01-01T00:00:00 + 1days) - @2024-01-01) | as bool }",
    UnsupportedFeature,
    options=ora,
  )
}

///|
test "M2C: SQLite offset bounds, group clear-sort + take CTE, Redshift first/last, Upstream vs BagAll intersect, :fmt, std.math 13 dialects, and std.read_*" {
  let sq = @sql.CompileOptions::for_dialect(Sqlite)
  let dk = @sql.CompileOptions::for_dialect(Duckdb)
  let ms = @sql.CompileOptions::for_dialect(Mssql)
  let rs = @sql.CompileOptions::for_dialect(Redshift)
  let ora = @sql.CompileOptions::for_dialect(Oracle)
  let bq = @sql.CompileOptions::for_dialect(Bigquery)
  let ch = @sql.CompileOptions::for_dialect(Clickhouse)
  let gl = @sql.CompileOptions::for_dialect(Glaredb)
  let sf = @sql.CompileOptions::for_dialect(Snowflake)
  let gen = @sql.CompileOptions::for_dialect(Generic)

  // 1. C1 Layer 2: SQLite temporal offset bounds (`±14:59` ok, `±15:00..±23:59` rejected)
  assert_true(
    compile_prql_ok(
      "from t | select { a = @2024-01-01T12:00:00+14:59, b = @12:00:00-14:59, c = @0000-02-29 }",
      options=sq,
    ).contains("DATETIME('2024-01-01T12:00:00+14:59')"),
  )
  let _ = compile_prql_err(
    "from t | select { a = @2024-01-01T12:00:00+15:00 }",
    UnsupportedFeature,
    options=sq,
  )
  let _ = compile_prql_err(
    "from t | select { a = @12:00:00-15:00 }",
    UnsupportedFeature,
    options=sq,
  )
  // Valid ISO offsets > 14:59 remain allowed on dialects supporting full ±23:59 offsets (e.g. Postgres/Generic)
  assert_true(
    compile_prql_ok(
      "from t | select { a = @2024-01-01T12:00:00+15:00 }",
      options=@sql.CompileOptions::for_dialect(Postgres),
    ).contains("TIMESTAMP WITH TIME ZONE '2024-01-01T12:00:00+15:00'"),
  )

  // 2. A4: `sort | take 3 | group ...` seals `ORDER BY id LIMIT 3` in CTE while clearing outer `ORDER BY`
  let take_then_group = compile_prql_ok(
    "from t | sort id | take 3 | group dept (derive { x = amount + 1 }) | select { id, x }",
    options=sq,
  )
  assert_true(take_then_group.contains("ORDER BY\n    id\n  LIMIT 3"))
  assert_false(take_then_group.has_suffix("ORDER BY\n  id"))
  // `sort | window (group ...)` preserves outer `ORDER BY id` while clearing inner post-group sort
  let win_wrap_group = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (derive { r = rank amount }) | derive { s = sum amount }) | select { id, r, s }",
    options=sq,
  )
  assert_true(win_wrap_group.contains("RANK() OVER (PARTITION BY dept) AS r"))
  assert_true(
    win_wrap_group.contains(
      "SUM(amount) OVER (ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s",
    ),
  )
  assert_true(win_wrap_group.has_suffix("ORDER BY\n  id"))

  // 3. A5: Redshift `first` emits equivalent ROWS frame; `last` with ORDER BY and no explicit frame rejects safely
  let rs_first = compile_prql_ok(
    "from t | sort id | derive { f = first amount } | select { id, f }",
    options=rs,
  )
  assert_true(
    rs_first.contains(
      "FIRST_VALUE(amount) OVER (ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS f",
    ),
  )
  let _ = compile_prql_err(
    "from t | sort id | derive { l = last amount } | select { id, l }",
    UnsupportedFeature,
    options=rs,
  )
  // Opt-in `first_last_explicit_frames` with explicit `rows:-1..0` succeeds on Redshift
  let q_rs_last = match
    @semantic.resolve_with_options(
      "from t | sort id | window rows:-1..0 (derive { l = last amount }) | select { id, l }",
      {
        ..@semantic.ResolveOptions::default(),
        policy: {
          ..@semantic.SemanticPolicy::default(),
          first_last_explicit_frames: true,
        },
      },
    ) {
    Ok(q) => q
    Err(e) => fail("unexpected resolve err: \{e.message}")
  }
  guard @sql.compile_query(q_rs_last, options=rs) is Ok(rs_last_sql) else {
    fail("expected Redshift explicit-frame LAST_VALUE to succeed")
  }
  assert_true(
    rs_last_sql.contains(
      "LAST_VALUE(amount) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS l",
    ),
  )

  // 4. E2: `IntersectMode::Upstream` on SQLite/DuckDB/MSSQL uses positional equi-INNER JOIN & rejects open wildcards
  for opts in [sq, dk, ms] {
    let swap_sql = compile_prql_ok(
      "from a | select { x, y } | intersect (from b | select { y, x })",
      options=opts,
    )
    assert_true(swap_sql.contains("INNER JOIN"))
    assert_false(swap_sql.contains("INTERSECT ALL"))
    assert_false(swap_sql.contains("DISTINCT"))
    let _ = compile_prql_err(
      "from a | intersect b",
      UnsupportedFeature,
      options=opts,
    )
  }

  // 5. D1: `:fmt` ignored by default, rejected under `reject_format_specifiers` across f"", s"", raw relation, and rank validation arg
  assert_true(
    compile_prql_ok(
      "from t | select { a = f\"v={x:.2f}\", b = s\"ROUND({x:.2f})\" }",
      options=sq,
    ).contains("ROUND(x) AS b"),
  )
  let strict_fmt : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    reject_format_specifiers: true,
  }
  for
    fmt_src in [
      "from t | select { a = f\"{x:.2f}\" }", "from t | select { a = s\"ROUND({x:.2f})\" }",
      "from t | derive { r = rank (f\"{x:.2f}\") } | select { id }", "from s\"SELECT {1:.2f} AS x\" | select { x }",
    ] {
    let q_f = match @semantic.resolve(fmt_src) {
      Ok(q) => q
      Err(e) => fail("unexpected resolve err for \{fmt_src}: \{e.message}")
    }
    guard @sql.compile_query_with_policy(q_f, sq, strict_fmt) is Err(fe) else {
      fail("expected strict reject_format_specifiers failure for \{fmt_src}")
    }
    assert_eq(fe.code, UnsupportedFeature)
  }

  // 6. D3: `std.math.{cos, sin, tan, acos, asin, atan, degrees, radians, pi, log}` across dialects
  let math_src = "from t | select { a = math.cos x, b = math.sin x, c = math.tan x, d = math.acos x, e = math.asin x, f = math.atan x, g = math.degrees x, h = math.radians x, i = math.pi, j = math.log 2 x, k = 1 / (math.log 2 x) }"
  let gen_m = compile_prql_ok(math_src, options=gen)
  assert_true(gen_m.contains("COS(x) AS a"))
  assert_true(gen_m.contains("DEGREES(x) AS g"))
  assert_true(gen_m.contains("PI() AS i"))
  assert_true(gen_m.contains("LOG10(x) / LOG10(2) AS j"))
  assert_true(gen_m.contains("1 / (LOG10(x) / LOG10(2)) AS k"))
  let bq_m = compile_prql_ok(math_src, options=bq)
  assert_true(bq_m.contains("(x * (180.0 / ACOS(-1))) AS g"))
  assert_true(bq_m.contains("(x * (ACOS(-1) / 180.0)) AS h"))
  assert_true(bq_m.contains("ACOS(-1) AS i"))
  assert_false(bq_m.contains("PI()"))
  let ora_m = compile_prql_ok(math_src, options=ora)
  assert_true(ora_m.contains("ACOS(-1) AS \"i\""))
  assert_true(ora_m.contains("LOG(2, \"x\") AS \"j\""))
  assert_true(ora_m.contains("(\"x\" * (180.0 / ACOS(-1))) AS \"g\""))
  assert_true(ora_m.contains("(\"x\" * (ACOS(-1) / 180.0)) AS \"h\""))
  let ms_m = compile_prql_ok(
    "from t | select { a = math.radians 90, b = math.degrees 1, c = math.radians (-90), d = math.degrees x, e = math.radians null, f = (math.radians 90) / 2 }",
    options=ms,
  )
  assert_true(ms_m.contains("RADIANS(CAST(90 AS FLOAT)) AS a"))
  assert_true(ms_m.contains("DEGREES(CAST(1 AS FLOAT)) AS b"))
  assert_true(ms_m.contains("RADIANS(CAST(-90 AS FLOAT)) AS c"))
  assert_true(ms_m.contains("DEGREES(CAST(x AS FLOAT)) AS d"))
  assert_true(ms_m.contains("RADIANS(CAST(NULL AS FLOAT)) AS e"))
  assert_true(
    ms_m.contains("CAST(RADIANS(CAST(90 AS FLOAT)) AS FLOAT) / 2 AS f"),
  )
  let sf_m = compile_prql_ok(math_src, options=sf)
  assert_true(sf_m.contains("LOG(2, \"x\") AS \"j\""))
  let rs_m = compile_prql_ok(math_src, options=rs)
  assert_true(rs_m.contains("LOG(x) / LOG(2) AS j"))

  // 7. D2: `std.read_csv`, `std.read_parquet`, `std.read_json` structured rendering & safety guardrails
  let dk_csv = compile_prql_ok(
    "from (read_csv \"o'reilly.csv\") | select { id }",
    options=dk,
  )
  assert_true(dk_csv.contains("SELECT * FROM read_csv_auto('o''reilly.csv')"))
  let dk_pq = compile_prql_ok(
    "from (read_parquet \"a.parquet\" union_by_name:true hive_partitioning:false) | select { id }",
    options=dk,
  )
  assert_true(
    dk_pq.contains(
      "read_parquet('a.parquet', binary_as_string = false, file_row_number = false, hive_partitioning = false, union_by_name = true)",
    ),
  )
  let dk_json = compile_prql_ok(
    "\"a.json\" | read_json | select { id }",
    options=dk,
  )
  assert_true(dk_json.contains("read_json_auto('a.json')"))
  let ch_csv = compile_prql_ok(
    "from (read_csv \"a.csv\") | select { id }",
    options=ch,
  )
  assert_true(ch_csv.contains("file('a.csv', 'CSV')"))
  let ch_pq = compile_prql_ok(
    "from (read_parquet \"a.parquet\") | select { id }",
    options=ch,
  )
  assert_true(ch_pq.contains("file('a.parquet', 'Parquet')"))
  let gl_csv = compile_prql_ok(
    "from (read_csv \"a.csv\") | select { id }",
    options=gl,
  )
  assert_true(gl_csv.contains("csv_scan('a.csv')"))
  let gl_pq = compile_prql_ok(
    "from (read_parquet \"a.parquet\") | select { id }",
    options=gl,
  )
  assert_true(gl_pq.contains("parquet_scan('a.parquet')"))
  let gen_csv = compile_prql_ok(
    "from (read_csv \"a.csv\") | select { id }",
    options=gen,
  )
  assert_true(gen_csv.contains("read_csv('a.csv')"))
  // Non-DuckDB dialects reject explicit DuckDB-only parquet options; engines without file table funcs reject read_*
  let _ = compile_prql_err(
    "from (read_parquet \"a.parquet\" union_by_name:true) | select { id }",
    UnsupportedFeature,
    options=ch,
  )
  let _ = compile_prql_err(
    "from (read_json \"a.json\") | select { id }",
    UnsupportedFeature,
    options=gl,
  )
  for unsupported_d in [sq, ms, ora, rs, sf, bq] {
    let _ = compile_prql_err(
      "from (read_csv \"a.csv\") | select { id }",
      UnsupportedFeature,
      options=unsupported_d,
    )
  }

  // 8. SqliteProfile::{Minimal, MathExtensions, MathAndRegexp} matrix
  let q_sq_math = match
    @semantic.resolve(
      "from t | select { a = math.floor x, b = math.pi, c = math.log 2 x }",
    ) {
    Ok(q) => q
    Err(e) => fail("unexpected resolve err: \{e.message}")
  }
  let q_sq_re = match
    @semantic.resolve("from t | filter (name ~= \"^a\") | select { id }") {
    Ok(q) => q
    Err(e) => fail("unexpected resolve err: \{e.message}")
  }
  let sq_min : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    sqlite_profile: Minimal,
  }
  let sq_ext : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    sqlite_profile: MathExtensions,
  }
  let sq_re : @sql.SqlPolicy = {
    ..@sql.SqlPolicy::default(),
    sqlite_profile: MathAndRegexp,
  }
  guard @sql.compile_query_with_policy(q_sq_math, sq, sq_min) is Err(em1) else {
    fail("expected Minimal SQLite to reject math extensions")
  }
  assert_eq(em1.code, UnsupportedFeature)
  guard @sql.compile_query_with_policy(q_sq_math, sq, sq_ext) is Ok(sql_ext_m) else {
    fail("expected MathExtensions SQLite to compile math extensions")
  }
  assert_true(sql_ext_m.contains("FLOOR(x)"))
  assert_true(sql_ext_m.contains("PI()"))
  guard @sql.compile_query_with_policy(q_sq_re, sq, sq_ext) is Err(em2) else {
    fail("expected MathExtensions SQLite to reject REGEXP")
  }
  assert_eq(em2.code, UnsupportedFeature)
  guard @sql.compile_query_with_policy(q_sq_re, sq, sq_re) is Ok(sql_re_m) else {
    fail("expected MathAndRegexp SQLite to compile REGEXP")
  }
  assert_true(sql_re_m.contains("REGEXP"))

  // 9. SQLite Upstream intersect volatile SString branch materialization barrier (`AS MATERIALIZED`)
  let sq_vol_intersect = compile_prql_ok(
    "from a | select { x = s\"RANDOM()\" } | intersect (from b | select { x })",
    options=sq,
  )
  assert_true(sq_vol_intersect.contains("AS MATERIALIZED"))
  assert_true(sq_vol_intersect.contains("INNER JOIN"))

  // 10. Hand-constructed RQ re-validation for C1 Layer-2 SQLite `12:30.5` and D2 malformed `std.read_*`
  let z = @syntax.Span::empty(0)
  let base_t : @rq.TableDecl = {
    id: 0,
    name: Some("t"),
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let base_tr : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Single(Some("id")), 0)],
    name: Some("t"),
  }
  let base_c : Array[@rq.ColumnMeta] = [
    { id: 0, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
    {
      id: 1,
      name: Some("bad_t"),
      origin: Computed({ kind: Literal(Time("12:30.5")), span: z, }, Derived),
      span: z,
    },
  ]
  let q_bad_sq_time : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [base_t],
    columns: base_c,
    relation: {
      kind: Pipeline([
        From(base_tr),
        Compute({
          id: 1,
          expr: { kind: Literal(Time("12:30.5")), span: z, },
          window: None,
          is_aggregation: false,
          name: Some("bad_t"),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("bad_t"))],
      span: z,
    },
  }
  guard @sql.compile_query(q_bad_sq_time, options=sq) is Err(ebt) else {
    fail("expected SQLite Layer-2 check to reject hand-constructed 12:30.5")
  }
  assert_eq(ebt.code, UnsupportedFeature)

  // Hand-constructed malformed `std.read_*` in RelationKind::SString
  let bad_read_exprs : Array[@rq.Expr] = [
    // Empty path
    {
      kind: BuiltinCall("std.read_csv", [
        { kind: Literal(String("")), span: z, },
      ]),
      span: z,
    },
    // NUL byte in path
    {
      kind: BuiltinCall("std.read_csv", [
        { kind: Literal(String("a\u{0}b.csv")), span: z, },
      ]),
      span: z,
    },
    // Wrong arity for read_parquet (0 args and 2 args are invalid; valid are 1, 5, or 6)
    { kind: BuiltinCall("std.read_parquet", []), span: z, },
    {
      kind: BuiltinCall("std.read_parquet", [
        { kind: Literal(String("a.parquet")), span: z, },
        { kind: Literal(Bool(true)), span: z, },
      ]),
      span: z,
    },
    // Non-bool option in read_parquet
    {
      kind: BuiltinCall("std.read_parquet", [
        { kind: Literal(String("a.parquet")), span: z, },
        { kind: Literal(Int("1")), span: z, },
        { kind: Literal(Bool(false)), span: z, },
        { kind: Literal(Bool(false)), span: z, },
        { kind: Literal(Bool(false)), span: z, },
      ]),
      span: z,
    },
  ]
  for bad_re in bad_read_exprs {
    let bad_td : @rq.TableDecl = {
      id: 0,
      name: None,
      relation: {
        kind: SString([Expr(bad_re, None)]),
        columns: [Wildcard],
        span: z,
      },
      prefer_cte: false,
    }
    let bad_tr : @rq.TableRef = {
      id: 0,
      source: 0,
      columns: [(Wildcard, 0), (Single(Some("id")), 1)],
      name: None,
    }
    let q_bad_read : @rq.Query = {
      def: @rq.QueryDef::empty(),
      tables: [bad_td],
      columns: [
        { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
        { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      ],
      relation: {
        kind: Pipeline([From(bad_tr), Select([1])]),
        columns: [Single(Some("id"))],
        span: z,
      },
    }
    guard @sql.compile_query(q_bad_read, options=dk) is Err(_) else {
      fail(
        "expected SQL re-validation error for malformed hand-constructed std.read_*",
      )
    }
  }

  // 11. Codex Stage 2 B1: `window (group ...)` clears post-window logical sort while keeping outer `ORDER BY`,
  //     ordinary `window (derive ...)` restores sort, and `window (group ... | sort amount)` keeps inner sort.
  let b1_w_grp = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (derive { s = sum amount })) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1_w_grp.contains("RANK() OVER () AS g"))
  assert_true(b1_w_grp.has_suffix("ORDER BY\n  id"))
  let b1_w_grp_take = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (take 1)) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1_w_grp_take.contains("RANK() OVER () AS g"))
  assert_true(b1_w_grp_take.has_suffix("ORDER BY\n  id"))
  let b1_w_plain = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (derive { s = sum amount }) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1_w_plain.contains("RANK() OVER (ORDER BY id) AS g"))
  assert_true(b1_w_plain.has_suffix("ORDER BY\n  id"))
  let b1_w_grp_sort = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (derive { s = sum amount }) | sort amount) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1_w_grp_sort.contains("RANK() OVER (ORDER BY amount) AS g"))
  assert_true(b1_w_grp_sort.has_suffix("ORDER BY\n  amount"))
  let b1_nested_w = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (window rows:-2..0 (group dept (derive { s = sum amount })) | derive { s2 = rank amount }) | derive { g = rank amount } | select { id, s2, g }",
    options=sq,
  )
  assert_true(b1_nested_w.contains("RANK() OVER () AS s2"))
  assert_true(b1_nested_w.contains("RANK() OVER () AS g"))
  assert_true(b1_nested_w.has_suffix("ORDER BY\n  id"))

  // 11b. Codex Stage 2 B1-R1: `window (sort ... | group ...)` restores window-entry physical SQL sort
  //      while keeping logical window sort empty, preserving inner `sort | take` CTEs, handling no-outer-sort,
  //      nested windows, inner aggregate, and subsequent top-level `group`.
  let b1r1_repro = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (sort amount | group dept (derive { s = sum amount })) | derive { g = rank amount } | select { id, g } | take 1",
    options=sq,
  )
  assert_true(b1r1_repro.contains("RANK() OVER () AS g"))
  assert_true(b1r1_repro.has_suffix("ORDER BY\n  id\nLIMIT 1"))
  let b1r1_inner_take = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (sort amount | take 2 | group dept (derive { s = sum amount })) | derive { g = rank amount } | select { id, g } | take 1",
    options=sq,
  )
  assert_true(b1r1_inner_take.contains("ORDER BY\n    amount\n  LIMIT 2"))
  assert_true(b1r1_inner_take.contains("RANK() OVER () AS g"))
  assert_true(b1r1_inner_take.has_suffix("ORDER BY\n  id\nLIMIT 1"))
  let b1r1_no_outer = compile_prql_ok(
    "from t | window rows:-1..0 (sort amount | group dept (derive { s = sum amount })) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1r1_no_outer.contains("RANK() OVER () AS g"))
  assert_false(b1r1_no_outer.contains("ORDER BY"))
  let b1r1_no_outer_take = compile_prql_ok(
    "from t | window rows:-1..0 (sort amount | take 2 | group dept (derive { s = sum amount })) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1r1_no_outer_take.contains("ORDER BY\n    amount\n  LIMIT 2"))
  assert_false(b1r1_no_outer_take.has_suffix("ORDER BY\n  amount"))
  let b1r1_nested_mid_sort = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (sort amount | window rows:-2..0 (sort dept | group dept (derive { s = sum amount }))) | derive { g = rank amount } | select { id, g }",
    options=sq,
  )
  assert_true(b1r1_nested_mid_sort.contains("RANK() OVER () AS g"))
  assert_true(b1r1_nested_mid_sort.has_suffix("ORDER BY\n  amount"))
  let b1r1_after_top_group = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (derive { s = sum amount })) | group dept (derive { s2 = sum amount }) | select { id, s2 }",
    options=sq,
  )
  assert_false(b1r1_after_top_group.contains("ORDER BY"))
  let b1r1_agg_then_group = compile_prql_ok(
    "from t | sort id | window rows:-1..0 (group dept (aggregate { s = sum amount }) | sort s | group dept (derive { r = rank s })) | select { dept, s, r }",
    options=sq,
  )
  assert_false(b1r1_agg_then_group.contains("ORDER BY"))

  // 12. Codex Stage 2 B5: hand-constructed `std.read_parquet` 5-arg compat, 6-arg spoofed explicit flag,
  //     explicit `false`/`null` options, and consistency between `compile_query_with_policy` & `inspect_query_plan_with_policy`.
  let make_pq_query = fn(pq_args : Array[@rq.Expr]) -> @rq.Query {
    let pq_td : @rq.TableDecl = {
      id: 0,
      name: None,
      relation: {
        kind: SString([
          Expr(
            { kind: BuiltinCall("std.read_parquet", pq_args), span: z, },
            None,
          ),
        ]),
        columns: [Wildcard],
        span: z,
      },
      prefer_cte: false,
    }
    let pq_tr : @rq.TableRef = {
      id: 0,
      source: 0,
      columns: [(Wildcard, 0), (Single(Some("id")), 1)],
      name: None,
    }
    {
      def: @rq.QueryDef::empty(),
      tables: [pq_td],
      columns: [
        { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
        { id: 1, name: Some("id"), origin: TableColumn(0, 0, "id"), span: z, },
      ],
      relation: {
        kind: Pipeline([From(pq_tr), Select([1])]),
        columns: [Single(Some("id"))],
        span: z,
      },
    }
  }
  let default_pol = @sql.SqlPolicy::default()
  // 5-arg compat with defaults succeeds on ClickHouse; 5-arg with non-default fails on ClickHouse
  let q_pq5_default = make_pq_query([
    { kind: Literal(String("a.parquet")), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Null), span: z, },
    { kind: Literal(Bool(false)), span: z, },
  ])
  guard @sql.compile_query_with_policy(q_pq5_default, ch, default_pol)
    is Ok(ch_pq5) else {
    fail("expected 5-arg default read_parquet to succeed on ClickHouse")
  }
  assert_true(ch_pq5.contains("file('a.parquet', 'Parquet')"))
  let q_pq5_opt = make_pq_query([
    { kind: Literal(String("a.parquet")), span: z, },
    { kind: Literal(Bool(true)), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Null), span: z, },
    { kind: Literal(Bool(false)), span: z, },
  ])
  guard @sql.compile_query_with_policy(q_pq5_opt, ch, default_pol) is Err(epq5) else {
    fail("expected 5-arg non-default read_parquet to fail on ClickHouse")
  }
  assert_eq(epq5.code, UnsupportedFeature)
  // 6-arg spoofed `explicit=false` while options are set -> InvalidIr on EVERY target for both compile & plan inspect
  let q_pq6_spoof = make_pq_query([
    { kind: Literal(String("a.parquet")), span: z, },
    { kind: Literal(Bool(true)), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Null), span: z, },
    { kind: Literal(Bool(true)), span: z, },
    { kind: Literal(Bool(false)), span: z, },
  ])
  for d_opt in [dk, ch, gl, gen] {
    guard @sql.compile_query_with_policy(q_pq6_spoof, d_opt, default_pol)
      is Err(esp1) else {
      fail(
        "expected spoofed 6-arg read_parquet to fail compile_query_with_policy",
      )
    }
    assert_eq(esp1.code, InvalidIr)
    guard @sql.inspect_query_plan_with_policy(q_pq6_spoof, d_opt, default_pol)
      is Err(esp2) else {
      fail(
        "expected spoofed 6-arg read_parquet to fail inspect_query_plan_with_policy",
      )
    }
    assert_eq(esp2.code, InvalidIr)
  }
  // 6-arg explicit `false` / `null` options (`explicit=true`) -> succeeds on DuckDB, rejected on ClickHouse/GlareDB/Generic
  let q_pq6_exp_false = make_pq_query([
    { kind: Literal(String("a.parquet")), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Null), span: z, },
    { kind: Literal(Bool(false)), span: z, },
    { kind: Literal(Bool(true)), span: z, },
  ])
  guard @sql.compile_query_with_policy(q_pq6_exp_false, dk, default_pol)
    is Ok(dk_pq6) else {
    fail("expected explicit-false/null 6-arg read_parquet to succeed on DuckDB")
  }
  assert_true(
    dk_pq6.contains("read_parquet('a.parquet', binary_as_string = false"),
  )
  guard @sql.inspect_query_plan_with_policy(q_pq6_exp_false, dk, default_pol)
    is Ok(_) else {
    fail(
      "expected explicit-false/null 6-arg read_parquet plan inspect to succeed on DuckDB",
    )
  }
  for non_dk in [ch, gl, gen] {
    guard @sql.compile_query_with_policy(q_pq6_exp_false, non_dk, default_pol)
      is Err(en1) else {
      fail(
        "expected explicit-false/null 6-arg read_parquet to fail on non-DuckDB",
      )
    }
    assert_eq(en1.code, UnsupportedFeature)
    guard @sql.inspect_query_plan_with_policy(
        q_pq6_exp_false, non_dk, default_pol,
      )
      is Err(en2) else {
      fail(
        "expected explicit-false/null 6-arg read_parquet plan inspect to fail on non-DuckDB",
      )
    }
    assert_eq(en2.code, UnsupportedFeature)
  }
}

///|
test "Batch 1: validate_only temporal checks, Oracle timestamp normalization, quarter intervals, ClickHouse hint, and RQ depth guard" {
  // D1: `quarter` and `quarters` end-to-end SQL lowering across dialects (standalone & date arithmetic)
  let pg_q = compile_prql_ok(
    "from t | select { a = 1quarter, b = dt + 2quarters }",
    options=@sql.CompileOptions::for_dialect(Postgres),
  )
  assert_true(pg_q.contains("INTERVAL '3 MONTH'"))
  assert_true(pg_q.contains("INTERVAL '6 MONTH'"))
  let ora_q = compile_prql_ok(
    "from t | select { a = 1quarter, b = dt + 2quarters }",
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  assert_true(ora_q.contains("INTERVAL '3' MONTH"))
  assert_true(ora_q.contains("INTERVAL '6' MONTH"))
  let mssql_q = compile_prql_ok(
    "from t | select { b = dt + 2quarters }",
    options=@sql.CompileOptions::for_dialect(Mssql),
  )
  assert_true(mssql_q.contains("DATEADD(QUARTER, 2, dt)"))
  let _ = compile_prql_err(
    "from t | select { a = 1quarter }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Sqlite),
  )
  let _ = compile_prql_err(
    "from t | select { a = 9223372036854775807quarters }",
    UnsupportedExpression,
    options=@sql.CompileOptions::for_dialect(Postgres),
  )

  // D3: `validate_only` paths (ranking args, discarded `count` arg, & pruned window compute) MUST enforce Oracle `@time` and SQLite `±14:59` checks
  let ora_time_pruned : Array[String] = [
    "from t | select { a = rank @12:30 }", "from t | select { a = rank_dense @12:30:00 }",
    "from t | select { a = row_number @12:30:00 }", "from t | aggregate { c = count @12:30:00 }",
    "from t | sort id | derive { w = lag 1 @12:30:00 } | select { id }",
  ]
  let ora_opts : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    target: Some(@sql.Dialect::Oracle),
  }
  for src in ora_time_pruned {
    let q = match @semantic.resolve(src) {
      Ok(v) => v
      Err(e) => fail("unexpected resolve error for \{src}: \{e.message}")
    }
    guard @sql.compile_query(q, options=ora_opts) is Err(ce) else {
      fail("expected Oracle UnsupportedFeature on compile_query for: " + src)
    }
    assert_eq(ce.code, UnsupportedFeature)
    guard @sql.inspect_query_plan(q, options=ora_opts) is Err(pe) else {
      fail(
        "expected Oracle UnsupportedFeature on inspect_query_plan for: " + src,
      )
    }
    assert_eq(pe.code, UnsupportedFeature)
  }

  let sqlite_tz_pruned : Array[String] = [
    "from t | select { a = rank @12:30+1500 }", "from t | select { a = rank_dense @2024-01-01T12:00:00+15:00 }",
    "from t | select { a = row_number @2024-01-01T12:00:00-15:00 }", "from t | aggregate { c = count @2024-01-01T12:00:00+15:00 }",
    "from t | sort id | derive { w = lag 1 @2024-01-01T12:00:00+15:00 } | select { id }",
  ]
  let sqlite_opts : @sql.CompileOptions = {
    ..@sql.CompileOptions::default(),
    target: Some(@sql.Dialect::Sqlite),
  }
  for src in sqlite_tz_pruned {
    let q = match @semantic.resolve(src) {
      Ok(v) => v
      Err(e) => fail("unexpected resolve error for \{src}: \{e.message}")
    }
    guard @sql.compile_query(q, options=sqlite_opts) is Err(ce) else {
      fail("expected SQLite UnsupportedFeature on compile_query for: " + src)
    }
    assert_eq(ce.code, UnsupportedFeature)
    guard @sql.inspect_query_plan(q, options=sqlite_opts) is Err(pe) else {
      fail(
        "expected SQLite UnsupportedFeature on inspect_query_plan for: " + src,
      )
    }
    assert_eq(pe.code, UnsupportedFeature)
  }

  // D4: Oracle timestamp normalization (missing seconds, Z, ±HHMM -> ±HH:MM, fractional seconds)
  let ora_ts_sql = compile_prql_ok(
    "from t | select { a = @2024-01-01T12:30, b = @2024-01-01T12:30Z, c = @2024-01-01T12:30+0800, d = @2024-01-01T12:30:45.123-0530 }",
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  assert_true(ora_ts_sql.contains("TIMESTAMP '2024-01-01 12:30:00'"))
  assert_true(ora_ts_sql.contains("TIMESTAMP '2024-01-01 12:30:00+00:00'"))
  assert_true(ora_ts_sql.contains("TIMESTAMP '2024-01-01 12:30:00+08:00'"))
  assert_true(ora_ts_sql.contains("TIMESTAMP '2024-01-01 12:30:45.123-05:30'"))

  // D4 + D3 + B3 + R2-B3: Oracle Gregorian calendar, year-0, TZ range (-12:59..+14:00), and 9-digit fractional precision
  let ora_ok_bounds = compile_prql_ok(
    "from t | select { a = @2000-02-29T00:00, b = @2024-02-29T12:30:12.123456789Z, c = @2024-02-29T12:30-1259, d = @2024-02-29T12:30-12:30, e = @2024-02-29T12:30+1400, f = rank @2024-02-29T12:30-1259 }",
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  assert_true(ora_ok_bounds.contains("TIMESTAMP '2000-02-29 00:00:00'"))
  assert_true(
    ora_ok_bounds.contains("TIMESTAMP '2024-02-29 12:30:12.123456789+00:00'"),
  )
  assert_true(ora_ok_bounds.contains("TIMESTAMP '2024-02-29 12:30:00-12:59'"))
  assert_true(ora_ok_bounds.contains("TIMESTAMP '2024-02-29 12:30:00-12:30'"))
  assert_true(ora_ok_bounds.contains("TIMESTAMP '2024-02-29 12:30:00+14:00'"))

  let _ = compile_prql_err(
    "from t | select { d = @0000-01-01 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @0000-02-29T12:34 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30+2359 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30-2359 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30-1300 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30-13:00 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30+1401 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30+14:01 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  // Pruned `validate_only` paths also enforce `-12:59..+14:00`
  let _ = compile_prql_err(
    "from t | select { r = rank @2024-02-29T12:30-1300 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { r = rank @2024-02-29T12:30+1401 }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { ts = @2024-02-29T12:30:12.1234567891Z }",
    UnsupportedExpression,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )

  // B4: Oracle INTERVAL leading field precision (1..2 default, 3..9 explicit, >9 rejected)
  let ora_iv_sql = compile_prql_ok(
    "from t | select { a = 33quarters, b = 34quarters, c = 333333333quarters, d = dt + 34quarters, e = dt - 34quarters, f = 15weeks, g = 100days }",
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  assert_true(ora_iv_sql.contains("INTERVAL '99' MONTH AS \"a\""))
  assert_true(ora_iv_sql.contains("INTERVAL '102' MONTH(3) AS \"b\""))
  assert_true(ora_iv_sql.contains("INTERVAL '999999999' MONTH(9) AS \"c\""))
  assert_true(ora_iv_sql.contains("INTERVAL '102' MONTH(3) AS \"d\""))
  assert_true(ora_iv_sql.contains("INTERVAL '102' MONTH(3) AS \"e\""))
  assert_true(ora_iv_sql.contains("INTERVAL '105' DAY(3) AS \"f\""))
  assert_true(ora_iv_sql.contains("INTERVAL '100' DAY(3) AS \"g\""))
  let _ = compile_prql_err(
    "from t | select { a = 333333334quarters }",
    UnsupportedExpression,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )
  let _ = compile_prql_err(
    "from t | select { a = 1000000000days }",
    UnsupportedExpression,
    options=@sql.CompileOptions::for_dialect(Oracle),
  )

  // D4 + D3 + B3: Malformed / invalid-Gregorian hand-built RQ timestamps fail on Oracle in BOTH direct AND pruned validate_only paths on compile_query AND inspect_query_plan
  let z = @syntax.Span::empty(0)
  for
    bad_ts in [
      "not-a-timestamp", "2024-01-01T12:30.5", "2024-01-01T12:30:00+2500", "1900-02-29T00:00",
      "2023-02-29T12:30", "2024-04-31T00:00",
    ] {
    let bad_lit : @rq.Expr = { kind: Literal(Timestamp(bad_ts)), span: z, }
    let direct_q : @rq.Query = {
      def: @rq.QueryDef::empty(),
      tables: [
        {
          id: 0,
          name: Some("t"),
          relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
          prefer_cte: false,
        },
      ],
      columns: [
        { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
        { id: 1, name: Some("x"), origin: Computed(bad_lit, Derived), span: z, },
      ],
      relation: {
        kind: Pipeline([
          From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
          Compute({
            id: 1,
            expr: bad_lit,
            window: None,
            is_aggregation: false,
            name: Some("x"),
            span: z,
          }),
          Select([1]),
        ]),
        columns: [Single(Some("x"))],
        span: z,
      },
    }
    guard @sql.compile_query(direct_q, options=ora_opts) is Err(be1) else {
      fail("expected Oracle error on direct compile_query for: " + bad_ts)
    }
    assert_eq(be1.code, UnsupportedExpression)
    guard @sql.inspect_query_plan(direct_q, options=ora_opts) is Err(be2) else {
      fail("expected Oracle error on direct inspect_query_plan for: " + bad_ts)
    }
    assert_eq(be2.code, UnsupportedExpression)

    // Pruned validate_only path: inside a `std.rank` argument whose scalar operand is validation-only
    let rank_expr : @rq.Expr = {
      kind: BuiltinCall("std.rank", [bad_lit]),
      span: z,
    }
    let pruned_q : @rq.Query = {
      def: @rq.QueryDef::empty(),
      tables: [
        {
          id: 0,
          name: Some("t"),
          relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
          prefer_cte: false,
        },
      ],
      columns: [
        { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
        {
          id: 1,
          name: Some("r"),
          origin: Computed(rank_expr, Windowed),
          span: z,
        },
      ],
      relation: {
        kind: Pipeline([
          From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
          Compute({
            id: 1,
            expr: rank_expr,
            window: Some({ frame: None, partition: [], sort: [], }),
            is_aggregation: false,
            name: Some("r"),
            span: z,
          }),
          Select([1]),
        ]),
        columns: [Single(Some("r"))],
        span: z,
      },
    }
    guard @sql.compile_query(pruned_q, options=ora_opts) is Err(pe1) else {
      fail("expected Oracle error on pruned rank compile_query for: " + bad_ts)
    }
    assert_eq(pe1.code, UnsupportedExpression)
    guard @sql.inspect_query_plan(pruned_q, options=ora_opts) is Err(pe2) else {
      fail(
        "expected Oracle error on pruned rank inspect_query_plan for: " + bad_ts,
      )
    }
    assert_eq(pe2.code, UnsupportedExpression)
  }

  // D9: ClickHouse `$param` hint uses escaped `s"{{min_x:Int64}}"` and compiles cleanly when followed
  let ch_err = compile_prql_err(
    "from t | select { x = $min_x }",
    UnsupportedFeature,
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  match ch_err.hint {
    Some(h) => assert_true(h.contains("s\"{{min_x:Int64}}\""))
    None => fail("expected ClickHouse param hint")
  }
  let ch_hint_sql = compile_prql_ok(
    "from t | select { a = s\"{{min_x:Int64}}\" }",
    options=@sql.CompileOptions::for_dialect(Clickhouse),
  )
  assert_true(ch_hint_sql.contains("{min_x:Int64} AS a"))

  // D11: Hand-constructed super-deep `@rq.Query` is rejected safely by compile_query & inspect_query_plan
  let mut deep_rq : @rq.Expr = { kind: Literal(Int("1")), span: z, }
  for _ in 0..<200 {
    deep_rq = {
      kind: Binary(Add, deep_rq, { kind: Literal(Int("1")), span: z, }),
      span: z,
    }
  }
  let deep_rq_query : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("t"),
        relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: Computed(deep_rq, Derived), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
        Compute({
          id: 1,
          expr: deep_rq,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(deep_rq_query) is Err(rq_ce) else {
    fail("expected InvalidIr for deep hand-built RQ in compile_query")
  }
  assert_eq(rq_ce.code, InvalidIr)
  guard @sql.inspect_query_plan(deep_rq_query) is Err(rq_pe) else {
    fail("expected InvalidIr for deep hand-built RQ in inspect_query_plan")
  }
  assert_eq(rq_pe.code, InvalidIr)

  // N2: Exponential shared-DAG hand-constructed RQ hits traversal budget cleanly
  let mut rq_dag : @rq.Expr = { kind: Literal(Int("1")), span: z, }
  for _ in 0..<25 {
    rq_dag = { kind: Binary(Add, rq_dag, rq_dag), span: z, }
  }
  let dag_rq_query : @rq.Query = {
    ..deep_rq_query,
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      { id: 1, name: Some("x"), origin: Computed(rq_dag, Derived), span: z, },
    ],
    relation: {
      kind: Pipeline([
        From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
        Compute({
          id: 1,
          expr: rq_dag,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([1]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  guard @sql.compile_query(dag_rq_query) is Err(dag_rq_err) else {
    fail("expected InvalidIr for exponential shared RQ DAG")
  }
  assert_eq(dag_rq_err.code, InvalidIr)

  // R2-N1: Wide expressionless RQ transforms (500,001 Select transforms) hit RQ step budget cleanly
  let wide_trs : Array[@rq.Transform] = Array::make(
    500_001,
    @rq.Transform::Select([]),
  )
  let wide_rq_query : @rq.Query = {
    ..deep_rq_query,
    relation: { kind: Pipeline(wide_trs), columns: [], span: z, },
  }
  guard @sql.compile_query(wide_rq_query) is Err(wide_rq_err) else {
    fail("expected InvalidIr for 500,001 expressionless RQ transforms")
  }
  assert_eq(wide_rq_err.code, InvalidIr)

  // Batch 1 R3-N2: Wide literal-only SString and FString fragments charge RQ traversal step budget
  let mk_interp_q = fn(expr : @rq.Expr) -> @rq.Query {
    {
      ..deep_rq_query,
      columns: [
        { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
        { id: 1, name: Some("x"), origin: Computed(expr, Derived), span: z, },
      ],
      relation: {
        kind: Pipeline([
          From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: Some("t"), }),
          Compute({
            id: 1,
            expr,
            window: None,
            is_aggregation: false,
            name: Some("x"),
            span: z,
          }),
          Select([1]),
        ]),
        columns: [Single(Some("x"))],
        span: z,
      },
    }
  }
  // Within-budget SString & FString compile cleanly
  let small_parts : Array[@rq.InterpolatePart] = Array::make(
    10,
    @rq.InterpolatePart::Literal("a"),
  )
  assert_true(
    @sql.compile_query(mk_interp_q({ kind: SString(small_parts), span: z, }))
    is Ok(_),
  )
  assert_true(
    @sql.compile_query(mk_interp_q({ kind: FString(small_parts), span: z, }))
    is Ok(_),
  )
  // Over-budget SString & FString hit the 500,000 RQ traversal safety budget
  let wide_parts : Array[@rq.InterpolatePart] = Array::make(
    500_001,
    @rq.InterpolatePart::Literal("a"),
  )
  guard @sql.compile_query(mk_interp_q({ kind: SString(wide_parts), span: z, }))
    is Err(sstr_err) else {
    fail("expected InvalidIr for 500,001-fragment literal SString")
  }
  assert_eq(sstr_err.code, InvalidIr)
  assert_true(sstr_err.message.contains("safety budget"))

  guard @sql.compile_query(mk_interp_q({ kind: FString(wide_parts), span: z, }))
    is Err(fstr_err) else {
    fail("expected InvalidIr for 500,001-fragment literal FString")
  }
  assert_eq(fstr_err.code, InvalidIr)
  assert_true(fstr_err.message.contains("safety budget"))
}

///|
test "v0.3.1 B-2, B-3, M-3, M-5: diamond DAG DoS bounds, Oracle TO_CHAR, wide RQ arrays, and text SString guards" {
  let gen = @sql.CompileOptions::for_dialect(Generic)
  let sq = @sql.CompileOptions::for_dialect(Sqlite)
  let pg = @sql.CompileOptions::for_dialect(Postgres)
  let my = @sql.CompileOptions::for_dialect(Mysql)
  let dk = @sql.CompileOptions::for_dialect(Duckdb)
  let bq = @sql.CompileOptions::for_dialect(Bigquery)
  let ora = @sql.CompileOptions::for_dialect(Oracle)

  // 1. B-2: 35-level `derive` diamond hits budget cleanly (no exponential hang in SQL or lineage)
  let sb_der = StringBuilder()
  sb_der.write_string("from t\nderive { d0 = x }\n")
  for i in 1..<=35 {
    sb_der.write_string("derive { d\{i} = d\{i - 1} + d\{i - 1} }\n")
  }
  sb_der.write_string("select { d35 }\n")
  let der_src = sb_der.to_string()
  guard @semantic.resolve(der_src) is Ok(der_q) else {
    fail("expected 35-level derive diamond to resolve")
  }
  match @sql.compile_query(der_q, options=sq) {
    Ok(_) => ()
    Err(e) => assert_eq(e.code, OutputTooLarge)
  }
  match @sql.inspect_query_plan(der_q, options=sq) {
    Ok(_) => ()
    Err(e) => assert_eq(e.code, OutputTooLarge)
  }

  // 2. B-2: 20-level `TableDecl` `append` diamond resolves & finishes quickly (budget or CTE limit, never hang)
  let sb_td = StringBuilder()
  sb_td.write_string("let t0 = (from base | select { id })\n")
  for i in 1..<=20 {
    sb_td.write_string("let t\{i} = (from t\{i - 1} | append t\{i - 1})\n")
  }
  sb_td.write_string("from t20 | select { id }\n")
  guard @semantic.resolve(sb_td.to_string()) is Ok(td_q) else {
    fail("expected TableDecl diamond to resolve")
  }
  assert_true(@sql.compile_query(td_q, options=sq) is Ok(_))
  assert_true(@sql.inspect_query_plan(td_q, options=sq) is Ok(_))

  // 3. B-3: Oracle `date.to_text` FM toggle & punctuation quoting; Postgres unchanged
  let ora_fmt = compile_prql_ok(
    "from t | select { a = (dt | date.to_text \"%Y_%m_%d\"), b = (dt | date.to_text \"%A, %B %d\"), c = (dt | date.to_text \"%B %d %A\") }",
    options=ora,
  )
  assert_true(ora_fmt.contains("TO_CHAR(\"dt\", 'YYYY\"_\"MM\"_\"DD')"))
  assert_true(ora_fmt.contains("TO_CHAR(\"dt\", 'FMDay, Month FMDD')"))
  assert_true(ora_fmt.contains("TO_CHAR(\"dt\", 'FMMonth FMDD FMDay')"))
  let _ = compile_prql_err(
    "from t | select { bad = (dt | date.to_text \"%F%d\") }",
    UnsupportedFeature,
    options=ora,
  )
  let pg_fmt = compile_prql_ok(
    "from t | select { b = (dt | date.to_text \"%A, %B %d\") }",
    options=pg,
  )
  assert_true(pg_fmt.contains("TO_CHAR(dt, 'FMDay, FMMonth DD')"))

  // 4. M-3: Wide Select / Sort / Aggregate arrays charge RQ traversal step budget
  let z = @syntax.Span::empty(0)
  let base_tbl : @rq.TableDecl = {
    id: 0,
    name: Some("t"),
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let wide_sel_cids : Array[Int32] = Array::make(500_001, 0)
  let q_wide_sel : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [base_tbl],
    columns: [
      { id: 0, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    ],
    relation: { kind: Pipeline([Select(wide_sel_cids)]), columns: [], span: z, },
  }
  guard @sql.compile_query(q_wide_sel) is Err(e_ws) else {
    fail("expected InvalidIr on 500,001-column Select")
  }
  assert_eq(e_ws.code, InvalidIr)
  let wide_sorts : Array[@rq.ColumnSort] = Array::make(500_001, {
    direction: Asc,
    column: 0,
  })
  let q_wide_sort : @rq.Query = {
    ..q_wide_sel,
    relation: { kind: Pipeline([Sort(wide_sorts)]), columns: [], span: z, },
  }
  guard @sql.compile_query(q_wide_sort) is Err(e_wso) else {
    fail("expected InvalidIr on 500,001-item Sort")
  }
  assert_eq(e_wso.code, InvalidIr)
  let q_wide_agg : @rq.Query = {
    ..q_wide_sel,
    relation: {
      kind: Pipeline([Aggregate(wide_sel_cids, [])]),
      columns: [],
      span: z,
    },
  }
  guard @sql.compile_query(q_wide_agg) is Err(e_wa) else {
    fail("expected InvalidIr on 500,001-item Aggregate")
  }
  assert_eq(e_wa.code, InvalidIr)

  // 5. M-5: Multi-eval starts_with / ends_with opaque SString guards & single-eval / materialized counterexamples
  // Rejected: starts_with on Generic & Mysql (prefix evaluated 2x)
  for d in [gen, my] {
    let _ = compile_prql_err(
      "from t | filter (x | std.text.starts_with s\"tick()\")",
      UnsupportedFeature,
      options=d,
    )
    let _ = compile_prql_err(
      "from t | derive { p = s\"tick()\" } | take 2 | filter (x | std.text.starts_with p)",
      UnsupportedFeature,
      options=d,
    )
  }
  // Rejected: ends_with on Generic (suffix+col), Postgres/Mysql (suffix), dynamic Sqlite (suffix+col)
  let _ = compile_prql_err(
    "from t | filter (x | std.text.ends_with s\"tick()\")",
    UnsupportedFeature,
    options=gen,
  )
  let _ = compile_prql_err(
    "from t | filter (s\"tick()\" | std.text.ends_with \"a\")",
    UnsupportedFeature,
    options=gen,
  )
  for d in [pg, my] {
    let _ = compile_prql_err(
      "from t | filter (x | std.text.ends_with s\"tick()\")",
      UnsupportedFeature,
      options=d,
    )
    let _ = compile_prql_err(
      "from t | derive { p = s\"tick()\" } | take 2 | filter (x | std.text.ends_with p)",
      UnsupportedFeature,
      options=d,
    )
  }
  let _ = compile_prql_err(
    "from t | filter (x | std.text.ends_with s\"tick()\")",
    UnsupportedFeature,
    options=sq,
  )
  let _ = compile_prql_err(
    "from t | filter (s\"tick()\" | std.text.ends_with suf)",
    UnsupportedFeature,
    options=sq,
  )
  // Allowed counterexamples:
  // - SQLite static literal & empty suffix ends_with with inline SString col (1x eval!)
  assert_true(
    compile_prql_ok(
      "from t | select { a = (s\"tick()\" | std.text.ends_with \"ab\"), b = (s\"tick()\" | std.text.ends_with \"\") }",
      options=sq,
    ).contains("SUBSTR("),
  )
  // - Native single-eval dialects: Postgres/DuckDB starts_with, DuckDB/BigQuery ends_with, Postgres ends_with static suffix + SString col
  assert_true(
    compile_prql_ok(
      "from t | select { ok = (x | std.text.starts_with s\"tick()\") }",
      options=pg,
    ).contains("STARTS_WITH("),
  )
  assert_true(
    compile_prql_ok(
      "from t | select { ok = (x | std.text.starts_with s\"tick()\") }",
      options=dk,
    ).contains("STARTS_WITH("),
  )
  assert_true(
    compile_prql_ok(
      "from t | select { ok = (x | std.text.ends_with s\"tick()\") }",
      options=dk,
    ).contains("ENDS_WITH("),
  )
  assert_true(
    compile_prql_ok(
      "from t | select { ok = (x | std.text.ends_with s\"tick()\") }",
      options=bq,
    ).contains("ENDS_WITH("),
  )
  assert_true(
    compile_prql_ok(
      "from t | select { ok = (s\"tick()\" | std.text.ends_with \"ab\") }",
      options=pg,
    ).contains("RIGHT(tick()"),
  )
  // - Truly materialized SQLite CTE (`AS MATERIALIZED`) remains allowed
  let sq_mat = compile_prql_ok(
    "from t | derive { p = s\"tick()\" } | select { ok = (x | std.text.ends_with p) }",
    options=sq,
  )
  assert_true(sq_mat.contains("AS MATERIALIZED ("))
  assert_eq(count_substr(sq_mat, "tick()"), 1)
}

///|
test "Batch 1C: SQLite final-output case-insensitive identifier collision diagnostics" {
  let sq = @sql.CompileOptions::for_dialect(Sqlite)
  let pg = @sql.CompileOptions::for_dialect(Postgres)
  let e1 = compile_prql_err(
    "from t\nselect {x = id, X = amount}",
    TargetIdentifierCollision,
    options=sq,
  )
  assert_eq(e1.code.as_str(), "target_identifier_collision")
  assert_true(e1.message.contains("'x'"))
  assert_true(e1.message.contains("'X'"))
  assert_true(e1.message.contains("sql.sqlite"))
  assert_true(e1.message.contains("ASCII case-insensitively"))
  match e1.hint {
    Some(h) => assert_true(h.contains("distinct output aliases"))
    None => fail("expected collision hint")
  }
  let e2 = compile_prql_err(
    "from t\nselect {X = amount, x = id}",
    TargetIdentifierCollision,
    options=sq,
  )
  assert_true(e2.message.contains("'X'") && e2.message.contains("'x'"))
  let _ = compile_prql_err(
    "from t\nselect {foo = id, FOO = amount, Foo = dept}",
    TargetIdentifierCollision,
    options=sq,
  )
  let _ = compile_prql_err(
    "from t\nselect {id, amount, dept}\nderive {AMOUNT = amount * 2}",
    TargetIdentifierCollision,
    options=sq,
  )
  let _ = compile_prql_err(
    "from t\nselect {*, Amount = amount * 2}",
    TargetIdentifierCollision,
    options=sq,
  )
  // Non-ASCII names are not ASCII-case-folded by SQLite's identifier rule.
  let non_ascii = compile_prql_ok(
    "from t\nselect {É = id, é = amount}",
    options=sq,
  )
  assert_true(non_ascii.contains("\"É\""))
  assert_true(non_ascii.contains("\"é\""))
  // Other dialects keep their own identifier semantics unchanged.
  let pg_sql = compile_prql_ok(
    "from t\nselect {x = id, X = amount}",
    options=pg,
  )
  assert_true(pg_sql.contains("AS x"))
  assert_true(pg_sql.contains("AS \"X\""))
  // Internal CTE collision is resolved by per-CID physical naming, and the
  // explicitly renamed downstream output stays addressable.
  let ok = compile_prql_ok(
    "from t\nselect {x = id, X = amount}\nselect {left_value = x, right_value = X}",
    options=sq,
  )
  assert_true(ok.contains("id AS x"))
  assert_true(ok.contains("amount AS _expr_0"))
  assert_true(ok.contains("x AS left_value"))
  assert_true(ok.contains("_expr_0 AS right_value"))
  // Exact same-name duplicate aliases keep the pre-existing demotion convention.
  let dup = compile_prql_ok("from t\nselect {x = id, x = amount}", options=sq)
  assert_true(dup.contains("AS _expr_0"))
  assert_true(dup.contains("AS x"))
  // Reserved helper names are compared case-insensitively under SQLite rules.
  let helper = compile_prql_ok(
    "from t\nselect {x = id, X = amount, _EXPR_0 = dept}\nselect {a = x, b = X, c = _EXPR_0}",
    options=sq,
  )
  assert_true(helper.contains("AS _expr_1"))
  assert_true(helper.contains("AS \"_EXPR_0\""))
}

///|
fn compile_r2_open_policy(
  src : String,
  strict : Bool,
) -> Result[String, @sql.SqlError] raise {
  let query = match @semantic.resolve(src) {
    Ok(q) => q
    Err(e) => fail("semantic.resolve failed: \{e.render(src)}")
  }
  @sql.compile_query_with_policy(
    query,
    @sql.CompileOptions::for_dialect(Sqlite),
    @sql.SqlPolicy::default(),
    open_output_policy={ strict_open_outputs: strict, },
  )
}

///|
test "batch1d r2: strict open-output policy diagnostics and allowances" {
  let default_policy = @sql.OpenOutputPolicy::default()
  assert_false(default_policy.strict_open_outputs)
  assert_eq(
    @sql.SqlErrorCode::UnprovenOpenOutput.as_str(),
    "unproven_open_output",
  )
  // Default compatibility is unchanged: an open wildcard with an explicit
  // output column still compiles through the legacy path.
  assert_true(
    compile_r2_open_policy("from t\nselect {*, amount = id}\n", false) is Ok(_),
  )
  // Strict mode rejects open wildcard + explicit business column and two
  // independent open wildcards.
  let reject_cases = [
    "from t\nderive {amount = 100}\n", "from t\nselect {*, amount = id}\n", "from t\nselect {amount = id, *}\n",
    "from t\nselect {*, x = id}\n", "from t\njoin u (t.id == u.k)\nselect {t.*, amount = u.amount}\n",
    "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\n",
  ]
  for src in reject_cases {
    let err = match compile_r2_open_policy(src, true) {
      Ok(sql_out) => fail("expected strict rejection, got: \{sql_out}")
      Err(e) => e
    }
    assert_eq(err.code, @sql.SqlErrorCode::UnprovenOpenOutput)
    assert_true(err.message.contains("cannot prove output name uniqueness"))
    assert_true(err.message.contains("strict open-output mode"))
    assert_true(err.message.contains("sql.sqlite"))
    assert_false(err.message.contains("cannot safely overwrite"))
    match err.hint {
      Some(hint) => {
        assert_true(hint.contains("--schema-json"))
        assert_true(hint.contains("--strict-open-outputs"))
      }
      None => fail("expected strict open-output hint")
    }
  }
  // Single-wildcard diagnostics name the open relation and the business column,
  // without claiming an already-determined overwrite.
  let single = match
    compile_r2_open_policy("from t\nselect {*, x = id}\n", true) {
    Ok(_) => fail("expected strict rejection")
    Err(e) => e
  }
  assert_true(single.message.contains("open wildcard output 't.*'"))
  assert_true(single.message.contains("'x'"))
  assert_true(
    single.message.contains("may contain a hidden field that collides"),
  )
  let double = match
    compile_r2_open_policy(
      "from t\njoin u (t.id == u.k)\nselect {t.*, u.*}\n", true,
    ) {
    Ok(_) => fail("expected strict rejection")
    Err(e) => e
  }
  assert_true(double.message.contains("'t.*' and 'u.*'"))
  assert_true(
    double.message.contains("may expose hidden columns with the same name"),
  )
  // Strict allowances: pure passthrough, filters/sorts/takes, select {*},
  // closed projections, resolved internal conflicts, and duplicate wildcard
  // slots from the same physical relation.
  let allow_cases = [
    "from t\n", "from t\nfilter id > 0\n", "from t\nsort id\ntake 10\n", "from t\nselect {*}\n",
    "from t\nselect {id, amount}\n", "from t\nderive {amount = amount * 2}\nselect {id, amount}\n",
    "from t\nderive {amount = 100}\naggregate {total = sum amount}\n", "from t\nderive {x = id}\nselect {result = x}\n",
    "from t\nselect {*, *}\n",
  ]
  for src in allow_cases {
    match compile_r2_open_policy(src, true) {
      Ok(_) => ()
      Err(e) => fail("expected strict allowance for {src}: \{e.message}")
    }
  }
  // Existing deterministic diagnostics keep priority over strict checks.
  let collision = match
    compile_r2_open_policy("from t\nselect {x = id, X = amount}\n", true) {
    Ok(_) => fail("expected sqlite identifier collision")
    Err(e) => e
  }
  assert_eq(collision.code, @sql.SqlErrorCode::TargetIdentifierCollision)
}

///|
test "infix grouping follows the SQL tree even for equal operators" {
  for
    (expr, expected) in [
      ("a + (b - c)", "a + (b - c)"),
      ("a + (b + c)", "a + (b + c)"),
      ("(a + b) + c", "a + b + c"),
      ("a - (b - c)", "a - (b - c)"),
      ("a * (b * c)", "a * (b * c)"),
      ("a * (b / c)", "a * (b / c)"),
      ("a + (b + (c - d))", "a + (b + (c - d))"),
      ("a && (b && c)", "a AND (b AND c)"),
      ("a || (b || c)", "a OR (b OR c)"),
      ("(a > b) == (c > d)", "(a > b) = (c > d)"),
      ("-(-a)", "-(-a)"),
    ] {
    let sql = compile_prql_ok("from t | select {z = " + expr + "}")
    assert_true(sql.contains(expected + " AS z"))
  }
}

///|
test "SQL interpolation preserves compound and signed PRQL operands" {
  let sql = compile_prql_ok(
    (
      #|from t | select {x = s"2 * {a + b}", y = s"1-{-a}", z = s"2 * {a + b:foo}"}
    ),
  )
  assert_true(sql.contains("2 * (a + b) AS x"))
  assert_true(sql.contains("1-(-a) AS y"))
  assert_true(sql.contains("2 * (a + b) AS z"))
}
