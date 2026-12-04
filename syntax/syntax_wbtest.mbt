///|
test "char_utf8_len handles 1 to 4 byte Unicode scalar values" {
  assert_eq(char_utf8_len('a'), 1)
  assert_eq(char_utf8_len('é'), 2)
  assert_eq(char_utf8_len('中'), 3)
  assert_eq(char_utf8_len('🚀'), 4)
}

///|
test "split_interpolation_format distinguishes format specifiers from named args" {
  assert_eq(split_interpolation_format("amount:.2f"), ("amount", Some(".2f")))
  assert_eq(split_interpolation_format("a.b:04d"), ("a.b", Some("04d")))
  assert_eq(
    split_interpolation_format("func side:left"),
    ("func side:left", None),
  )
  assert_eq(
    split_interpolation_format("coalesce a 'x:y'"),
    ("coalesce a 'x:y'", None),
  )
}

///|
test "is_plain_ident rejects keywords, spaces, and SQL injection payloads" {
  assert_true(is_plain_ident("employees"))
  assert_true(is_plain_ident("*"))
  assert_true(is_plain_ident("员工"))
  assert_false(is_plain_ident(""))
  assert_false(is_plain_ident("let"))
  assert_false(is_plain_ident("true"))
  assert_false(is_plain_ident("false"))
  assert_false(is_plain_ident("null"))
  assert_false(is_plain_ident("my col"))
  assert_false(is_plain_ident("a; DROP TABLE users;--"))
}
