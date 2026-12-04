///|
test "root facade exposes version, lex, parse, parse_to_json, and format" {
  assert_eq(@moonprql.version(), "0.1.0")
  let query = "from employees | filter salary > 100000 | sort -salary | take 10"
  guard @moonprql.lex(query) is Ok(lexed) else { fail("lex failed") }
  assert_true(lexed.tokens.length() > 10)
  guard @moonprql.parse(query) is Ok(program) else { fail("parse failed") }
  assert_eq(program.stmts.length(), 1)
  guard @moonprql.parse_to_json(query) is Ok(json) else {
    fail("parse_to_json failed")
  }
  assert_true(json.contains("\"kind\":\"program\""))
  guard @moonprql.format(query) is Ok(formatted) else { fail("format failed") }
  assert_eq(
    formatted, "from employees\nfilter salary > 100000\nsort -salary\ntake 10\n",
  )
  // Verify idempotence through root facade
  assert_eq(@moonprql.format(formatted), Ok(formatted))
}

///|
test "root facade respects ParseLimits" {
  let limits : @moonprql.ParseLimits = {
    ..@moonprql.ParseLimits::default(),
    max_source_bytes: 8,
  }
  guard @moonprql.parse_with_limits("from employees", limits) is Err(err) else {
    fail("expected limit error")
  }
  assert_eq(err.code, SourceTooLarge)
  guard @moonprql.format_with_limits("from employees", limits) is Err(err2) else {
    fail("expected format limit error")
  }
  assert_eq(err2.code, SourceTooLarge)
}

///|
test "root facade resolves PRQL to RQ IR, JSON, and exposes supported_targets" {
  let targets = @moonprql.supported_targets()
  assert_eq(targets.length(), 7)
  assert_true(targets.contains("sql.sqlite"))
  assert_true(targets.contains("sql.postgres"))
  assert_true(targets.contains("sql.duckdb"))

  let src =
    #|prql target:sql.sqlite version:"0.13"
    #|
    #|let bonus = s rate:0.1 -> s * rate
    #|
    #|from e=employees
    #|join side:left d=departments (==dept_id)
    #|filter e.salary > 50000
    #|derive { b = bonus e.salary rate:0.15 }
    #|select { e.name, dept = d.name, b }
    #|sort {-b}
    #|take 10
  guard @moonprql.resolve(src) is Ok(query) else { fail("resolve failed") }
  assert_eq(query.def.target, Some("sql.sqlite"))
  assert_eq(query.def.version, Some("0.13"))
  assert_eq(query.relation.columns.length(), 3)

  guard @moonprql.parse(src) is Ok(program) else { fail("parse failed") }
  guard @moonprql.resolve_program(program) is Ok(query2) else {
    fail("resolve_program failed")
  }
  assert_eq(query, query2)

  guard @moonprql.resolve_to_json(src) is Ok(json) else {
    fail("resolve_to_json failed")
  }
  assert_true(json.contains("\"target\":\"sql.sqlite\""))
  assert_true(json.contains("\"kind\":\"join\""))
  assert_true(json.contains("\"kind\":\"take\""))
}

///|
test "root facade resolve_with_limits enforces CompileLimits" {
  let limits : @moonprql.CompileLimits = {
    ..@moonprql.CompileLimits::default(),
    max_expansion_steps: 16,
  }
  let bomb =
    #|let dup = x -> x + x
    #|from t
    #|derive { y = dup (dup (dup (dup (dup x)))) }
  guard @moonprql.resolve_with_limits(bomb, limits) is Err(err) else {
    fail("expected ExpansionStepsExceeded")
  }
  assert_eq(err.code, ExpansionStepsExceeded)
}
