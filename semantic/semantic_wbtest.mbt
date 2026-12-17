///|
test "wb: std builtin metadata lookup covers short, unprefixed, and full std paths" {
  // Aggregates
  guard lookup_builtin(["count"]) is Some(c_spec) else {
    fail("expected count spec")
  }
  assert_eq(c_spec.canonical, "std.count")
  assert_eq(c_spec.kind, Aggregate)
  assert_eq(c_spec.frameable, true)
  assert_eq(c_spec.accepts_relation_placeholder, true)
  assert_eq(lookup_builtin(["std", "count"]), Some(c_spec))

  // Non-frameable vs frameable window functions
  guard lookup_builtin(["lag"]) is Some(lag_spec) else {
    fail("expected lag spec")
  }
  assert_eq(lag_spec.kind, Window)
  assert_eq(lag_spec.frameable, false)
  guard lookup_builtin(["first"]) is Some(first_spec) else {
    fail("expected first spec")
  }
  assert_eq(first_spec.kind, Window)
  assert_eq(first_spec.frameable, true)

  // Prefix-free submodule paths
  guard lookup_builtin(["text", "lower"]) is Some(tl) else {
    fail("expected text.lower")
  }
  assert_eq(tl.canonical, "std.text.lower")
  assert_eq(lookup_builtin(["std", "text", "lower"]), Some(tl))
  guard lookup_builtin(["math", "round"]) is Some(mr) else {
    fail("expected math.round")
  }
  assert_eq(mr.min_args, 1)
  assert_eq(mr.max_args, Some(2))
  guard lookup_builtin(["date", "to_text"]) is Some(dt) else {
    fail("expected date.to_text")
  }
  assert_eq(dt.canonical, "std.date.to_text")
  assert_eq(lookup_builtin(["unknown_fn"]), None)
  assert_true(is_cast_ident(["as"]))
  assert_true(is_cast_ident(["std", "as"]))
  assert_true(!is_cast_ident(["cast"]))
}

///|
test "wb: Frame lookup, disambiguation, upsert_derived, and exclude invariants" {
  let frame = Frame::empty()
  frame.columns.push(All(Some("e"), 0, 0, 0))
  frame.columns.push(Single(Some("bonus"), 1, None))

  // Explicit Single wins over All wildcard
  guard frame.lookup_unqualified("bonus") is FoundSingle(1, Some("bonus"), None) else {
    fail("expected FoundSingle for bonus")
  }
  // Unknown column falls back to single All wildcard
  guard frame.lookup_unqualified("salary") is FoundWildcard(0, 0, 0, Some("e")) else {
    fail("expected FoundWildcard for salary")
  }

  // Adding a second All makes unqualified unknown lookup Ambiguous, while Single still wins
  frame.columns.push(All(Some("d"), 1, 1, 2))
  guard frame.lookup_unqualified("bonus") is FoundSingle(1, Some("bonus"), None) else {
    fail("expected Single bonus to still win over two wildcards")
  }
  guard frame.lookup_unqualified("salary") is Ambiguous(_) else {
    fail("expected Ambiguous across two All wildcards")
  }
  guard frame.lookup_qualified("d", "name") is FoundWildcard(1, 1, 2, Some("d")) else {
    fail("expected FoundWildcard for d.name")
  }

  // upsert_derived replaces Single in-place without duplicating
  frame.upsert_derived(Some("bonus"), 9)
  assert_eq(frame.columns.length(), 3)
  assert_eq(frame.columns[1], Single(Some("bonus"), 9, None))

  // exclude_unqualified refuses unknown wildcard column and removes explicit Single
  guard frame.exclude_unqualified("salary") is UnknownWildcardColumn("salary") else {
    fail("expected UnknownWildcardColumn for salary")
  }
  guard frame.exclude_unqualified("bonus") is Removed else {
    fail("expected Removed for bonus")
  }
  guard frame.exclude_alias_wildcard("d") is Removed else {
    fail("expected Removed for d.*")
  }
  assert_eq(frame.columns, [All(Some("e"), 0, 0, 0)])
}

///|
test "wb: @rq.parse_uint64_literal, @rq.eval_const_int64, and make_signed_int_expr handle all radices and Int64::MIN" {
  let z = @syntax.Span::empty(0)
  assert_eq(@rq.parse_uint64_literal("42"), Some(42L))
  assert_eq(@rq.parse_uint64_literal("1_000_000"), Some(1000000L))
  assert_eq(@rq.parse_uint64_literal("0xFF"), Some(255L))
  assert_eq(@rq.parse_uint64_literal("0XFF"), Some(255L))
  assert_eq(@rq.parse_uint64_literal("0b1010"), Some(10L))
  assert_eq(@rq.parse_uint64_literal("0B1010"), Some(10L))
  assert_eq(@rq.parse_uint64_literal("0o755"), Some(493L))
  assert_eq(@rq.parse_uint64_literal("0O755"), Some(493L))
  assert_eq(
    @rq.parse_uint64_literal("9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_eq(@rq.parse_uint64_literal("9223372036854775808"), None)
  assert_eq(@rq.parse_uint64_literal("0x8000000000000000"), None)
  assert_eq(@rq.parse_uint64_literal("18446744073709551617"), None)
  assert_eq(@rq.parse_uint64_literal(""), None)
  assert_eq(@rq.parse_uint64_literal("0x"), None)
  assert_eq(@rq.parse_uint64_literal("12z"), None)
  // Full-radix Int64::MIN, leading zeros, underscores, and off-by-one overflows
  let neg = fn(raw : String) -> @rq.Expr {
    { kind: Unary(Neg, { kind: Literal(Int(raw)), span: z, }), span: z, }
  }
  let min_i64 : Int64 = -9223372036854775808L
  assert_eq(@rq.eval_const_int64(neg("9223372036854775808")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0009223372036854775808")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0x8000_0000_0000_0000")), Some(min_i64))
  assert_eq(@rq.eval_const_int64(neg("0X8000000000000000")), Some(min_i64))
  assert_eq(
    @rq.eval_const_int64(neg("0o1000000000000000000000")),
    Some(min_i64),
  )
  assert_eq(
    @rq.eval_const_int64(
      neg("0b1000000000000000000000000000000000000000000000000000000000000000"),
    ),
    Some(min_i64),
  )
  assert_eq(@rq.eval_const_int64(neg("9223372036854775809")), None)
  assert_eq(@rq.eval_const_int64(neg("0x8000000000000001")), None)
  assert_eq(@rq.eval_const_int64(neg("0o1000000000000000000001")), None)
  // Negating MIN back to positive overflows and must return None
  assert_eq(
    @rq.eval_const_int64({
      kind: Unary(Neg, neg("9223372036854775808")),
      span: z,
    }),
    None,
  )
  // make_signed_int_expr(Int64::MIN) must produce valid unsigned magnitude without overflow
  let min_expr = make_signed_int_expr(min_i64, z)
  assert_eq(@rq.eval_const_int64(min_expr), Some(min_i64))
}

///|
test "wb: SemanticError::to_json escapes control characters and quotes cleanly" {
  let err = SemanticError::new(
    InvalidArgument,
    "bad \"col\"\n\t\u{0001}",
    @syntax.Span::new(0, 3),
    hint="use `id`",
  )
  let json = err.to_json()
  assert_true(json.contains("\"code\":\"invalid_argument\""))
  assert_true(json.contains("\\\"col\\\"\\n\\t\\u0001"))
  assert_true(json.contains("\"hint\":\"use `id`\""))
}

///|
test "wb: validate_produced_rq_expr_depth charges literal-only SString and FString fragments at and over budget" {
  let z = @syntax.Span::empty(0)
  // 1 root step + 499,999 literal fragments = 500,000 exact budget -> Ok
  let at_limit_parts : Array[@rq.InterpolatePart] = Array::make(
    HARD_MAX_TRAVERSAL_STEPS - 1,
    @rq.InterpolatePart::Literal("a"),
  )
  let over_limit_parts : Array[@rq.InterpolatePart] = Array::make(
    HARD_MAX_TRAVERSAL_STEPS,
    @rq.InterpolatePart::Literal("a"),
  )
  let sstr_ok : @rq.Expr = { kind: SString(at_limit_parts), span: z, }
  let fstr_ok : @rq.Expr = { kind: FString(at_limit_parts), span: z, }
  let sstr_over : @rq.Expr = { kind: SString(over_limit_parts), span: z, }
  let fstr_over : @rq.Expr = { kind: FString(over_limit_parts), span: z, }

  assert_true(validate_produced_rq_expr_depth(sstr_ok, 128, [0]) is Ok(_))
  assert_true(validate_produced_rq_expr_depth(fstr_ok, 128, [0]) is Ok(_))

  guard validate_produced_rq_expr_depth(sstr_over, 128, [0]) is Err(e_s) else {
    fail("expected ExpansionStepsExceeded for over-budget literal SString")
  }
  assert_eq(e_s.code, ExpansionStepsExceeded)
  assert_true(e_s.message.contains("safety budget"))

  guard validate_produced_rq_expr_depth(fstr_over, 128, [0]) is Err(e_f) else {
    fail("expected ExpansionStepsExceeded for over-budget literal FString")
  }
  assert_eq(e_f.code, ExpansionStepsExceeded)
  assert_true(e_f.message.contains("safety budget"))
}
