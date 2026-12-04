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
