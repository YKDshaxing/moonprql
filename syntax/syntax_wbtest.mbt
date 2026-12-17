///|
test "char_utf8_len handles 1 to 4 byte Unicode scalar values" {
  assert_eq(char_utf8_len('a'), 1)
  assert_eq(char_utf8_len('é'), 2)
  assert_eq(char_utf8_len('中'), 3)
  assert_eq(char_utf8_len('🚀'), 4)
}

///|
test "interpolation scanner distinguishes format specifiers from named args and quoted text" {
  let cases = [
    ("amount:.2f", "amount", Some(".2f")),
    ("a.b:04d", "a.b", Some("04d")),
    ("func side:left", "func side:left", None),
    ("fn `into`:3", "fn `into`:3", None),
    ("fn `key: name`:3:04d", "fn `key: name`:3", Some("04d")),
    (" `amount net`:04d", " `amount net`", Some("04d")),
    ("coalesce a 'x:y'", "coalesce a 'x:y'", None),
    ("r\"\"\"a\":}b\"\"\":04d", "r\"\"\"a\":}b\"\"\"", Some("04d")),
    ("r'a\\':04d", "r'a\\'", Some("04d")),
    ("ts:%H:%M", "ts", Some("%H:%M")),
    ("ts:#04d", "ts", Some("#04d")),
    (
      "a # fake } : comment\n + b:%H:%M",
      "a # fake } : comment\n + b",
      Some("%H:%M"),
    ),
    (
      "a # fake } : comment\r\n + b:#04d",
      "a # fake } : comment\r\n + b",
      Some("#04d"),
    ),
    ("func\r\n  side:left", "func\r\n  side:left", None),
    ("func\n  side:left:%H:%M", "func\n  side:left", Some("%H:%M")),
    (" ts:04d", " ts", Some("04d")),
    (" ts:%H:%M", " ts", Some("%H:%M")),
    ("a in b:%H", "a in b", Some("%H")),
    ("a in (b):%H", "a in (b)", Some("%H")),
    ("a + # comment\n b:%H", "a + # comment\n b", Some("%H")),
    ("a + # !\n b:%H", "a + # !\n b", Some("%H")),
    ("a + # comment\r\n b:#04d", "a + # comment\r\n b", Some("#04d")),
    ("func a # comment\n side:left", "func a # comment\n side:left", None),
    (
      "func a # comment\n side:left:%H:%M",
      "func a # comment\n side:left",
      Some("%H:%M"),
    ),
  ]
  for case in cases {
    let (source, expected_expr, expected_format) = case
    guard Lexer::from_source("{\{source}}", ParseLimits::default(), 0)
      is Ok(lexer) else {
      fail("expected a lexer")
    }
    guard lexer.lex_interpolation(0) is Ok(Expr(expr, offset, format)) else {
      fail("expected an interpolation for \{source}")
    }
    assert_eq(offset, 1)
    assert_eq(expr, expected_expr)
    assert_eq(format, expected_format)
  }
}

///|
test "is_plain_ident rejects keywords, spaces, and SQL injection payloads" {
  assert_true(is_plain_ident("employees"))
  assert_false(is_plain_ident("*"))
  assert_false(is_plain_ident("into"))
  assert_false(is_plain_ident("in"))
  assert_false(is_plain_ident("case"))
  assert_true(is_plain_ident("from"))
  assert_true(is_plain_ident("员工"))
  assert_false(is_plain_ident(""))
  assert_false(is_plain_ident("let"))
  assert_false(is_plain_ident("true"))
  assert_false(is_plain_ident("false"))
  assert_false(is_plain_ident("null"))
  assert_false(is_plain_ident("my col"))
  assert_false(is_plain_ident("a; DROP TABLE users;--"))
}
