///|
test "quote_ident handles bare names, reserved keywords, special chars, injection, and NUL" {
  let z = @syntax.Span::empty(0)
  // Bare lowercase safe identifiers
  assert_eq(quote_ident("employees", Generic, z), Ok("employees"))
  assert_eq(quote_ident("_expr_0", Generic, z), Ok("_expr_0"))
  assert_eq(quote_ident("dept_id_2", Generic, z), Ok("dept_id_2"))

  // Reserved SQL keywords must be double-quoted
  assert_eq(quote_ident("select", Generic, z), Ok("\"select\""))
  assert_eq(quote_ident("order", Generic, z), Ok("\"order\""))
  assert_eq(quote_ident("group", Generic, z), Ok("\"group\""))
  assert_eq(quote_ident("table", Generic, z), Ok("\"table\""))
  assert_eq(quote_ident("user", Generic, z), Ok("\"user\""))
  assert_eq(quote_ident("window", Generic, z), Ok("\"window\""))
  assert_eq(quote_ident("limit", Generic, z), Ok("\"limit\""))
  assert_eq(quote_ident("offset", Generic, z), Ok("\"offset\""))
  assert_eq(quote_ident("end", Generic, z), Ok("\"end\""))

  // Uppercase, spaces, punctuation, non-ASCII, embedded quotes, control chars, injection
  assert_eq(quote_ident("FirstName", Generic, z), Ok("\"FirstName\""))
  assert_eq(quote_ident("first name", Generic, z), Ok("\"first name\""))
  assert_eq(quote_ident("a\"b", Generic, z), Ok("\"a\"\"b\""))
  assert_eq(quote_ident("员工", Generic, z), Ok("\"员工\""))
  assert_eq(quote_ident("line1\nline2", Generic, z), Ok("\"line1\nline2\""))
  assert_eq(
    quote_ident("a; DROP TABLE users;--", Generic, z),
    Ok("\"a; DROP TABLE users;--\""),
  )

  // Empty & NUL rejected with InvalidIdentifier
  guard quote_ident("", Generic, z) is Err(e_empty) else {
    fail("expected Err")
  }
  assert_eq(e_empty.code, InvalidIdentifier)
  guard quote_ident("abc\u{0000}def", Generic, z) is Err(e_nul) else {
    fail("expected Err")
  }
  assert_eq(e_nul.code, InvalidIdentifier)
}

///|
test "quote_table_path quotes each segment and rejects empty paths" {
  let z = @syntax.Span::empty(0)
  assert_eq(quote_table_path(["employees"], Generic, z), Ok("employees"))
  assert_eq(
    quote_table_path(["public", "employees"], Generic, z),
    Ok("public.employees"),
  )
  assert_eq(
    quote_table_path(["MySchema", "order"], Generic, z),
    Ok("\"MySchema\".\"order\""),
  )
  guard quote_table_path([], Generic, z) is Err(e) else { fail("expected Err") }
  assert_eq(e.code, InvalidIdentifier)
}

///|
test "quote_string_literal escapes single quotes and handles NUL per dialect" {
  let z = @syntax.Span::empty(0)
  assert_eq(quote_string_literal("hello", Generic, z), Ok(("'hello'", false)))
  assert_eq(
    quote_string_literal("it's ''fine''", Sqlite, z),
    Ok(("'it''s ''''fine'''''", false)),
  )
  assert_eq(
    quote_string_literal("a\u{0000}b", Sqlite, z),
    Ok(("'a' || CHAR(0) || 'b'", true)),
  )
  assert_eq(quote_string_literal("\u{0000}", Sqlite, z), Ok(("CHAR(0)", false)))
  assert_eq(
    quote_string_literal("\u{0000}x\u{0000}", Sqlite, z),
    Ok(("CHAR(0) || 'x' || CHAR(0)", true)),
  )
  guard quote_string_literal("a\u{0000}b", Generic, z) is Err(e) else {
    fail("expected Err")
  }
  assert_eq(e.code, UnsupportedExpression)
}

///|
test "map_cast_type whitelists primitive & parameterized types and blocks injection" {
  let z = @syntax.Span::empty(0)
  assert_eq(map_cast_type("int", Generic, z), Ok("INT"))
  assert_eq(map_cast_type("int", Sqlite, z), Ok("INTEGER"))
  assert_eq(map_cast_type("int64", Generic, z), Ok("BIGINT"))
  assert_eq(map_cast_type("int64", Sqlite, z), Ok("INTEGER"))
  assert_eq(map_cast_type("float", Generic, z), Ok("FLOAT"))
  assert_eq(map_cast_type("float", Sqlite, z), Ok("REAL"))
  assert_eq(map_cast_type("double", Generic, z), Ok("DOUBLE PRECISION"))
  assert_eq(map_cast_type("double", Sqlite, z), Ok("REAL"))
  assert_eq(map_cast_type("string", Generic, z), Ok("TEXT"))
  assert_eq(map_cast_type("bool", Generic, z), Ok("BOOLEAN"))
  assert_eq(map_cast_type("bool", Sqlite, z), Ok("INTEGER"))
  assert_eq(map_cast_type("date", Generic, z), Ok("DATE"))
  assert_eq(map_cast_type("date", Sqlite, z), Ok("TEXT"))
  assert_eq(map_cast_type("timestamp", Generic, z), Ok("TIMESTAMP"))
  assert_eq(map_cast_type("timestamp", Sqlite, z), Ok("TEXT"))
  assert_eq(map_cast_type("VARCHAR(64)", Generic, z), Ok("VARCHAR(64)"))
  assert_eq(map_cast_type("varchar(64)", Sqlite, z), Ok("VARCHAR(64)"))
  assert_eq(map_cast_type("DECIMAL(10, 2)", Generic, z), Ok("DECIMAL(10, 2)"))
  assert_eq(map_cast_type("numeric(18,4)", Sqlite, z), Ok("NUMERIC(18, 4)"))

  // Injection & invalid types must be rejected with InvalidIdentifier
  let bad_types = [
    "", "   ", "INT); DROP TABLE users;--", "VARCHAR(-1)", "VARCHAR(0)", "VARCHAR(1, 2)",
    "DECIMAL(2, 5)", "DECIMAL(10, 2, 1)", "evil_type", "int\u{0000}",
  ]
  for bad in bad_types {
    guard map_cast_type(bad, Sqlite, z) is Err(err) else {
      fail("expected InvalidIdentifier for `\{bad}`")
    }
    assert_eq(err.code, InvalidIdentifier)
  }
}

///|
test "numeric literal normalization and UTF-8 byte length calculation" {
  let z = @syntax.Span::empty(0)
  assert_eq(normalize_int_literal("1_000_000", z), Ok("1000000"))
  assert_eq(normalize_int_literal("0xFF", z), Ok("255"))
  assert_eq(normalize_int_literal("0b1010_0101", z), Ok("165"))
  assert_eq(normalize_int_literal("0o77", z), Ok("63"))
  guard normalize_int_literal("12abc", z) is Err(ei) else {
    fail("expected Err")
  }
  assert_eq(ei.code, InvalidIr)

  assert_eq(normalize_float_literal("1_234.5_6", z), Ok("1234.56"))
  assert_eq(normalize_float_literal("1.5e-3", z), Ok("1.5e-3"))
  guard normalize_float_literal("1.2; DROP TABLE t", z) is Err(ef) else {
    fail("expected Err")
  }
  assert_eq(ef.code, InvalidIr)

  // True UTF-8 byte counting (ASCII=1, Chinese=3, Emoji=4)
  assert_eq(utf8_byte_len("abc"), 3)
  assert_eq(utf8_byte_len("员工"), 6)
  assert_eq(utf8_byte_len("🚀"), 4)
  assert_eq(utf8_byte_len("a员工🚀"), 11)
}

///|
test "eval_take_clause covers 1-based inclusive bounds, overflow guard, and dialect rendering" {
  let z = @syntax.Span::empty(0)
  let int_e = fn(s : String) -> @rq.Expr { { kind: Literal(Int(s)), span: z, } }
  let mk_take = fn(s : @rq.Expr?, e : @rq.Expr?) -> @rq.Take {
    { range_start: s, range_end: e, partition: [], sort: [], }
  }

  // take 0 -> LIMIT 0 / TOP (0) / FETCH FIRST 0 ROWS ONLY
  guard eval_take_clause(mk_take(None, Some(int_e("0"))), Generic, z) is Ok(c0) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(c0, Sqlite) is Trailing("LIMIT 0"))
  assert_true(plan_pagination(c0, Generic) is Trailing("LIMIT 0"))
  assert_true(plan_pagination(c0, Mssql) is Top("0"))
  assert_true(
    plan_pagination(c0, Ansi)
    is OffsetFetch(None, Some("FETCH FIRST 0 ROWS ONLY"), false),
  )
  assert_true(
    plan_pagination(c0, Oracle)
    is OffsetFetch(None, Some("FETCH FIRST 0 ROWS ONLY"), false),
  )

  // take 1..1 -> LIMIT 1 (no OFFSET 0)
  guard eval_take_clause(
      mk_take(Some(int_e("1")), Some(int_e("1"))),
      Generic,
      z,
    )
    is Ok(c11) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(c11, Sqlite) is Trailing("LIMIT 1"))

  // take 5..15 -> LIMIT 11 OFFSET 4 / OFFSET 4 ROWS FETCH NEXT 11 ROWS ONLY
  guard eval_take_clause(
      mk_take(Some(int_e("5")), Some(int_e("15"))),
      Generic,
      z,
    )
    is Ok(c515) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(c515, Sqlite) is Trailing("LIMIT 11 OFFSET 4"))
  assert_true(plan_pagination(c515, Generic) is Trailing("LIMIT 11 OFFSET 4"))
  assert_true(
    plan_pagination(c515, Mssql)
    is OffsetFetch(Some("OFFSET 4 ROWS"), Some("FETCH NEXT 11 ROWS ONLY"), true),
  )
  assert_true(
    plan_pagination(c515, Oracle)
    is OffsetFetch(
      Some("OFFSET 4 ROWS"),
      Some("FETCH NEXT 11 ROWS ONLY"),
      false,
    ),
  )

  // take 1.. -> NoOp (omits LIMIT/OFFSET)
  guard eval_take_clause(mk_take(Some(int_e("1")), None), Generic, z)
    is Ok(c1open) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(c1open, Sqlite) is NoPagination)
  assert_true(plan_pagination(c1open, Generic) is NoPagination)

  // take 5.. -> SQLite: LIMIT -1 OFFSET 4, Generic: OFFSET 4, Snowflake: LIMIT NULL OFFSET 4
  guard eval_take_clause(mk_take(Some(int_e("5")), None), Generic, z)
    is Ok(c5open) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(c5open, Sqlite) is Trailing("LIMIT -1 OFFSET 4"))
  assert_true(plan_pagination(c5open, Generic) is Trailing("OFFSET 4"))
  assert_true(
    plan_pagination(c5open, Snowflake) is Trailing("LIMIT NULL OFFSET 4"),
  )
  assert_true(
    plan_pagination(c5open, Mssql)
    is OffsetFetch(Some("OFFSET 4 ROWS"), None, true),
  )

  // take 1..9223372036854775807 -> no Int64 overflow!
  guard eval_take_clause(
      mk_take(Some(int_e("1")), Some(int_e("9223372036854775807"))),
      Generic,
      z,
    )
    is Ok(cmax) else {
    fail("expected Ok")
  }
  assert_true(
    plan_pagination(cmax, Sqlite) is Trailing("LIMIT 9223372036854775807"),
  )

  // take 0x10 / take (+5) / take $n
  guard eval_take_clause(mk_take(None, Some(int_e("0x10"))), Generic, z)
    is Ok(chex) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(chex, Generic) is Trailing("LIMIT 16"))
  let pos5 : @rq.Expr = { kind: Unary(Pos, int_e("5")), span: z, }
  guard eval_take_clause(mk_take(None, Some(pos5)), Generic, z) is Ok(cpos) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(cpos, Generic) is Trailing("LIMIT 5"))
  let param_n : @rq.Expr = { kind: Param("limit_n"), span: z, }
  guard eval_take_clause(mk_take(None, Some(param_n)), Generic, z) is Ok(cparam) else {
    fail("expected Ok")
  }
  assert_true(plan_pagination(cparam, Sqlite) is Trailing("LIMIT $limit_n"))

  // Invalid bounds
  guard eval_take_clause(mk_take(None, None), Generic, z) is Err(e_open) else {
    fail("expected Err")
  }
  assert_eq(e_open.code, InvalidTakeRange)
  guard eval_take_clause(
      mk_take(Some(int_e("0")), Some(int_e("5"))),
      Generic,
      z,
    )
    is Err(e_zero) else {
    fail("expected Err")
  }
  assert_eq(e_zero.code, InvalidTakeRange)
  guard eval_take_clause(
      mk_take(Some(int_e("5")), Some(int_e("3"))),
      Generic,
      z,
    )
    is Err(e_rev) else {
    fail("expected Err")
  }
  assert_eq(e_rev.code, InvalidTakeRange)
  let neg_min : @rq.Expr = {
    kind: Unary(Neg, int_e("9223372036854775808")),
    span: z,
  }
  guard eval_take_clause(mk_take(None, Some(neg_min)), Generic, z) is Err(e_min) else {
    fail("expected Err")
  }
  assert_eq(e_min.code, InvalidTakeRange)

  // NB2: `-(-9223372036854775808)` must not wrap around to INT64_MIN
  let double_neg_min : @rq.Expr = { kind: Unary(Neg, neg_min), span: z, }
  assert_eq(eval_const_int64(double_neg_min), None)
}

///|
test "collect_expr_cids recursively traverses Case, SString, FString, Array, and Range" {
  let z = @syntax.Span::empty(0)
  let c = fn(id : Int32) -> @rq.Expr { { kind: ColumnRef(id), span: z, } }
  let expr : @rq.Expr = {
    kind: Case(
      [
        (
          {
            kind: BuiltinCall("std.in", [
              c(1),
              { kind: Range(Some(c(2)), Some(c(3))), span: z, },
            ]),
            span: z,
          },
          { kind: FString([Literal("v="), Expr(c(4), None)]), span: z, },
        ),
        (
          {
            kind: BuiltinCall("std.in", [
              c(5),
              { kind: Array([c(6), c(7)]), span: z, },
            ]),
            span: z,
          },
          {
            kind: SString([
              Literal("COALESCE("),
              Expr(c(8), None),
              Literal(", 0)"),
            ]),
            span: z,
          },
        ),
      ],
      Some({ kind: Cast(c(9), "text"), span: z, }),
    ),
    span: z,
  }
  let out : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, out, seen)
  assert_eq(out, [1, 2, 3, 4, 5, 6, 7, 8, 9])
}

///|
test "alloc_stage_alias deduplicates case-insensitively and suffixes raw names before quoting" {
  let z = @syntax.Span::empty(0)
  let used : Map[String, Bool] = Map([])
  assert_eq(alloc_stage_alias(used, "e", Generic, z), Ok(("e", "e")))
  assert_eq(alloc_stage_alias(used, "E", Generic, z), Ok(("E_1", "\"E_1\"")))
  assert_eq(alloc_stage_alias(used, "e", Generic, z), Ok(("e_2", "e_2")))
  assert_eq(
    alloc_stage_alias(used, "order", Generic, z),
    Ok(("order", "\"order\"")),
  )
  assert_eq(
    alloc_stage_alias(used, "order", Generic, z),
    Ok(("order_1", "order_1")),
  )
  assert_eq(alloc_stage_alias(used, "", Generic, z), Ok(("t", "t")))
}

///|
test "resolve_inlined_tref_id follows transitive chains and terminates on cycles" {
  let chain : Map[Int32, Int32] = Map([(3, 2), (2, 1)])
  assert_eq(resolve_inlined_tref_id(3, chain), 1)
  assert_eq(resolve_inlined_tref_id(2, chain), 1)
  assert_eq(resolve_inlined_tref_id(1, chain), 1)
  assert_eq(resolve_inlined_tref_id(9, chain), 9)

  let cyc : Map[Int32, Int32] = Map([(1, 2), (2, 1)])
  let r = resolve_inlined_tref_id(1, cyc)
  assert_true(r == 1 || r == 2)
}

///|
test "B5 GROUP BY integer-literal CAST fallback and B4.2 expr_contains_aggregate_or_sstring" {
  let z = @syntax.Span::empty(0)
  // Bare signed integer SQL detection
  assert_true(is_bare_signed_int_sql("1"))
  assert_true(is_bare_signed_int_sql("-1"))
  assert_true(is_bare_signed_int_sql("+2"))
  assert_true(!is_bare_signed_int_sql("\"1\""))
  assert_true(!is_bare_signed_int_sql("dept_id"))
  assert_true(!is_bare_signed_int_sql("1 + 2"))

  // Direct stage rendering of an inline integer-constant GROUP BY cid wraps in CAST
  let q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("e"),
        relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
      {
        id: 1,
        name: Some("k1"),
        origin: Computed({ kind: Literal(Int("1")), span: z, }, Derived),
        span: z,
      },
      {
        id: 2,
        name: Some("k2"),
        origin: Computed(
          { kind: Unary(Neg, { kind: Literal(Int("2")), span: z, }), span: z, },
          Derived,
        ),
        span: z,
      },
      {
        id: 3,
        name: Some("n"),
        origin: Computed(
          { kind: BuiltinCall("std.count", []), span: z, },
          Aggregated,
        ),
        span: z,
      },
    ],
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
  }
  let mk_stage = fn() -> StageState {
    {
      from_sql: "e",
      joins: [],
      has_join_on_sstring: false,
      used_stage_aliases: Map([("e", true)]),
      active_tref_quals: Map([(0, "e")]),
      inlined_tref_map: Map([]),
      inlined_remapped_cids: Map([]),
      setop_wc_owners: Map([]),
      inlined_setop_trefs: Map([]),
      unmat_sstring_source: NoUnmatSString,
      source_cols: Map([]),
      wildcard_cids: Map([(0, 0)]),
      wildcard_has_extra_cols: Map([]),
      stage_computes: Map([
        (
          1,
          {
            id: 1,
            expr: { kind: Literal(Int("1")), span: z, },
            window: None,
            is_aggregation: false,
            name: Some("k1"),
            span: z,
          },
        ),
        (
          2,
          {
            id: 2,
            expr: {
              kind: Unary(Neg, { kind: Literal(Int("2")), span: z, }),
              span: z,
            },
            window: None,
            is_aggregation: false,
            name: Some("k2"),
            span: z,
          },
        ),
      ]),
      window_computes: Map([]),
      wheres: [],
      has_aggregate: true,
      group_by: [1, 2],
      agg_computes: Map([
        (
          3,
          {
            id: 3,
            expr: { kind: BuiltinCall("std.count", []), span: z, },
            window: None,
            is_aggregation: true,
            name: Some("n"),
            span: z,
          },
        ),
      ]),
      post_agg_computes: Map([]),
      havings: [],
      qualifies: [],
      distinct_on: [],
      distinct_on_order: [],
      order_by: [],
      take: None,
      has_local_order: false,
      has_take: false,
    }
  }
  let p_sqlite = Planner::new(q, Sqlite, @rq.CompileLimits::default())
  guard p_sqlite.render_stage_select(
      mk_stage(),
      [3],
      false,
      false,
      false,
      false,
      None,
      z,
    )
    is Ok((sel_sq, _, _)) else {
    fail("expected SQLite render_stage_select Ok")
  }
  assert_eq(sel_sq.group_by, ["CAST(1 AS INTEGER)", "CAST(-2 AS INTEGER)"])

  let p_gen = Planner::new(q, Generic, @rq.CompileLimits::default())
  guard p_gen.render_stage_select(
      mk_stage(),
      [3],
      false,
      false,
      false,
      false,
      None,
      z,
    )
    is Ok((sel_gen, _, _)) else {
    fail("expected Generic render_stage_select Ok")
  }
  assert_eq(sel_gen.group_by, ["CAST(1 AS INT)", "CAST(-2 AS INT)"])

  // expr_contains_aggregate_or_sstring checks direct, transitive inline, and SString
  let bindings : Map[Int32, ColBinding] = Map([
    (10, Inline({ kind: Literal(Int("42")), span: z, })),
    (11, Inline({ kind: BuiltinCall("std.count", []), span: z, })),
    (
      12,
      Inline({
        kind: Binary(Add, { kind: ColumnRef(11), span: z, }, {
          kind: Literal(Int("1")),
          span: z,
        }),
        span: z,
      }),
    ),
    (13, Inline({ kind: SString([Literal("COUNT(*)")]), span: z, })),
  ])
  assert_true(
    !expr_contains_aggregate_or_sstring(
      { kind: ColumnRef(10), span: z, },
      bindings,
      [],
    ),
  )
  assert_true(
    expr_contains_aggregate_or_sstring(
      { kind: ColumnRef(11), span: z, },
      bindings,
      [],
    ),
  )
  assert_true(
    expr_contains_aggregate_or_sstring(
      { kind: ColumnRef(12), span: z, },
      bindings,
      [],
    ),
  )
  assert_true(
    expr_contains_aggregate_or_sstring(
      { kind: ColumnRef(13), span: z, },
      bindings,
      [],
    ),
  )
}

///|
test "Commit 5 whitebox: eval_partition_take_range, parse_window_frame_bound, and cycle-safe depends_on_window" {
  let z = @syntax.Span::empty(0)
  let int_e = fn(s : String) -> @rq.Expr { { kind: Literal(Int(s)), span: z, } }
  let mk_ptake = fn(s : @rq.Expr?, e : @rq.Expr?) -> @rq.Take {
    {
      range_start: s,
      range_end: e,
      partition: [1],
      sort: [{ direction: Desc, column: 2, }],
    }
  }

  // PartitionTakeRange: Empty, AtMost, Between, NoOp, AtLeast, AtMostParam, INT64_MAX
  guard eval_partition_take_range(mk_ptake(None, Some(int_e("0"))), Generic, z)
    is Ok(Empty) else {
    fail("expected Empty")
  }
  guard eval_partition_take_range(mk_ptake(None, Some(int_e("3"))), Generic, z)
    is Ok(AtMost(3L)) else {
    fail("expected AtMost(3)")
  }
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("1")), Some(int_e("9223372036854775807"))),
      Generic,
      z,
    )
    is Ok(AtMost(9223372036854775807L)) else {
    fail("expected AtMost(INT64_MAX)")
  }
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("2")), Some(int_e("9223372036854775807"))),
      Generic,
      z,
    )
    is Ok(Between(2L, 9223372036854775807L)) else {
    fail("expected Between(2, INT64_MAX)")
  }
  guard eval_partition_take_range(mk_ptake(Some(int_e("1")), None), Generic, z)
    is Ok(NoOp) else {
    fail("expected NoOp")
  }
  guard eval_partition_take_range(mk_ptake(Some(int_e("4")), None), Generic, z)
    is Ok(AtLeast(4L)) else {
    fail("expected AtLeast(4)")
  }
  guard eval_partition_take_range(
      mk_ptake(None, Some({ kind: Param("k"), span: z, })),
      Generic,
      z,
    )
    is Ok(AtMostParam("k")) else {
    fail("expected AtMostParam")
  }
  // Invalid partitioned take bounds
  guard eval_partition_take_range(mk_ptake(None, None), Generic, z)
    is Err(e_open) else {
    fail("expected Err")
  }
  assert_eq(e_open.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("0")), Some(int_e("2"))),
      Generic,
      z,
    )
    is Err(e_zero) else {
    fail("expected Err")
  }
  assert_eq(e_zero.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("5")), Some(int_e("3"))),
      Generic,
      z,
    )
    is Err(e_rev) else {
    fail("expected Err")
  }
  assert_eq(e_rev.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some({ kind: Param("a"), span: z, }), None),
      Generic,
      z,
    )
    is Err(e_pstart) else {
    fail("expected Err")
  }
  assert_eq(e_pstart.code, UnsupportedFeature)

  // parse_window_frame_bound
  assert_eq(
    parse_window_frame_bound(None, true),
    Ok((None, "UNBOUNDED PRECEDING")),
  )
  assert_eq(
    parse_window_frame_bound(None, false),
    Ok((None, "UNBOUNDED FOLLOWING")),
  )
  assert_eq(
    parse_window_frame_bound(Some(int_e("0")), true),
    Ok((Some(0L), "CURRENT ROW")),
  )
  assert_eq(
    parse_window_frame_bound(
      Some({ kind: Unary(Neg, int_e("3")), span: z, }),
      true,
    ),
    Ok((Some(-3L), "3 PRECEDING")),
  )
  assert_eq(
    parse_window_frame_bound(Some(int_e("5")), false),
    Ok((Some(5L), "5 FOLLOWING")),
  )
  guard parse_window_frame_bound(
      Some({ kind: Unary(Neg, int_e("9223372036854775808")), span: z, }),
      true,
    )
    is Err(e_min) else {
    fail("expected Err for INT64_MIN")
  }
  assert_eq(e_min.code, InvalidIr)
  guard parse_window_frame_bound(
      Some({ kind: Literal(Float("1.5")), span: z, }),
      true,
    )
    is Err(e_flt) else {
    fail("expected Err for float")
  }
  assert_eq(e_flt.code, UnsupportedFeature)

  // depends_on_window handles direct, transitive, non-window, and cyclic computes without infinite recursion
  let win_comp : @rq.Compute = {
    id: 10,
    expr: { kind: BuiltinCall("std.row_number", []), span: z, },
    window: Some({ frame: None, partition: [], sort: [], }),
    is_aggregation: false,
    name: Some("r"),
    span: z,
  }
  let dep_comp : @rq.Compute = {
    id: 11,
    expr: {
      kind: Binary(Add, { kind: ColumnRef(10), span: z, }, int_e("1")),
      span: z,
    },
    window: None,
    is_aggregation: false,
    name: Some("r1"),
    span: z,
  }
  let cyc_a : @rq.Compute = {
    id: 20,
    expr: { kind: ColumnRef(21), span: z, },
    window: None,
    is_aggregation: false,
    name: Some("a"),
    span: z,
  }
  let cyc_b : @rq.Compute = {
    id: 21,
    expr: { kind: ColumnRef(20), span: z, },
    window: None,
    is_aggregation: false,
    name: Some("b"),
    span: z,
  }
  let stage : StageState = {
    from_sql: "e",
    joins: [],
    has_join_on_sstring: false,
    used_stage_aliases: Map([("e", true)]),
    active_tref_quals: Map([(0, "e")]),
    inlined_tref_map: Map([]),
    inlined_remapped_cids: Map([]),
    setop_wc_owners: Map([]),
    inlined_setop_trefs: Map([]),
    unmat_sstring_source: NoUnmatSString,
    source_cols: Map([]),
    wildcard_cids: Map([]),
    wildcard_has_extra_cols: Map([]),
    stage_computes: Map([(11, dep_comp), (20, cyc_a), (21, cyc_b)]),
    window_computes: Map([(10, win_comp)]),
    wheres: [],
    has_aggregate: false,
    group_by: [],
    agg_computes: Map([]),
    post_agg_computes: Map([]),
    havings: [],
    qualifies: [],
    distinct_on: [],
    distinct_on_order: [],
    order_by: [],
    take: None,
    has_local_order: false,
    has_take: false,
  }
  assert_true(depends_on_window(stage, 10))
  assert_true(depends_on_window(stage, 11))
  assert_true(!depends_on_window(stage, 20))
  assert_true(!depends_on_window(stage, 21))
  assert_true(!depends_on_window(stage, 99))
}

///|
test "Commit 5 wbtest R2-#6: validate_only validates shared long-literal DAGs with zero temp SQL allocation and real byte cap intact" {
  let z = @syntax.Span::empty(0)
  let big_buf = StringBuilder()
  for _ in 0..<2048 {
    big_buf.write_char('x')
  }
  let big_lit = big_buf.to_string()
  let s0 : @rq.Expr = { kind: Literal(String(big_lit)), span: z, }
  let s1 : @rq.Expr = {
    kind: FString([
      Expr({ kind: ColumnRef(10), span: z, }, None),
      Expr({ kind: ColumnRef(10), span: z, }, None),
    ]),
    span: z,
  }
  let s2 : @rq.Expr = {
    kind: FString([
      Expr({ kind: ColumnRef(11), span: z, }, None),
      Expr({ kind: ColumnRef(11), span: z, }, None),
    ]),
    span: z,
  }
  let s3 : @rq.Expr = {
    kind: FString([
      Expr({ kind: ColumnRef(12), span: z, }, None),
      Expr({ kind: ColumnRef(12), span: z, }, None),
    ]),
    span: z,
  }
  let q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
  }
  let limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_output_bytes: 512,
  }
  let budget = RenderBudget::new(limits)
  let init_nodes = budget.remaining_nodes
  let val_ctx : ExprRenderCtx = {
    query: q,
    dialect: Sqlite,
    policy: SqlPolicy::default(),
    bindings: Map([(10, Inline(s0)), (11, Inline(s1)), (12, Inline(s2))]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
    known_float_cids: Map([]),
    sstring_source_cids: Map([]),
    non_numeric_cids: Map([]),
    case_depth: 0,
    context: Scalar,
    validate_only: true,
    budget,
  }
  // 8 copies of a 2048-byte string literal = 16 KB if rendered, yet `validate_only`
  // constructs ZERO concatenated SQL strings, keeps `estimated_bytes == 0` and
  // `max_output_bytes == 512`, while decrementing `remaining_nodes` for every AST node.
  guard render_expr(s3, val_ctx) is Ok(res) else {
    fail("expected validate_only Ok on shared long-literal DAG")
  }
  assert_true(res.sql.length() <= 1)
  assert_eq(budget.estimated_bytes, 0)
  assert_eq(budget.max_output_bytes, 512)
  assert_true(budget.remaining_nodes < init_nodes)
  // Same expression in non-validate_only mode immediately trips `max_output_bytes: 512`.
  let emit_ctx : ExprRenderCtx = { ..val_ctx, validate_only: false, }
  guard render_expr(s3, emit_ctx) is Err(e_big) else {
    fail(
      "expected OutputTooLarge when emitting 16 KB under max_output_bytes: 512",
    )
  }
  assert_eq(e_big.code, OutputTooLarge)
  // Dialect error inside `validate_only` still propagates cleanly (e.g. Generic NUL literal).
  let nul_lit : @rq.Expr = { kind: Literal(String("a\u{0000}b")), span: z, }
  let gen_val_ctx : ExprRenderCtx = { ..val_ctx, dialect: Generic, }
  guard render_expr(nul_lit, gen_val_ctx) is Err(e_nul) else {
    fail(
      "expected UnsupportedExpression for NUL literal in Generic validate_only",
    )
  }
  assert_eq(e_nul.code, UnsupportedExpression)
}

///|
test "Commit 5 wbtest Round-3: weighted count_expr_cid_refs and cycle-safe expr_contains_sstring" {
  let z = @syntax.Span::empty(0)
  let c = fn(id : Int32) -> @rq.Expr { { kind: ColumnRef(id), span: z, } }
  let sw_expr : @rq.Expr = {
    kind: BuiltinCall("std.text.starts_with", [c(1), c(2)]),
    span: z,
  }
  let sw_gen : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(sw_expr, Generic, sw_gen)
  assert_eq(sw_gen.get(1), Some(2))
  assert_eq(sw_gen.get(2), Some(1))

  let sw_sq : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(sw_expr, Sqlite, sw_sq)
  assert_eq(sw_sq.get(1), Some(1))
  assert_eq(sw_sq.get(2), Some(1))

  let ew_dyn : @rq.Expr = {
    kind: BuiltinCall("std.text.ends_with", [c(3), c(4)]),
    span: z,
  }
  let ew_gen : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew_dyn, Generic, ew_gen)
  assert_eq(ew_gen.get(3), Some(4))
  assert_eq(ew_gen.get(4), Some(3))

  let ew_sq : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew_dyn, Sqlite, ew_sq)
  assert_eq(ew_sq.get(3), Some(3))
  assert_eq(ew_sq.get(4), Some(3))

  let ew_lit : @rq.Expr = {
    kind: BuiltinCall("std.text.ends_with", [
      { kind: Literal(String("abc")), span: z, },
      c(5),
    ]),
    span: z,
  }
  let ew_lit_sq : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew_lit, Sqlite, ew_lit_sq)
  assert_eq(ew_lit_sq.get(5), Some(1))
  let ew_lit_gen : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew_lit, Generic, ew_lit_gen)
  assert_eq(ew_lit_gen.get(5), Some(3))

  // expr_contains_sstring: direct, transitive, pure, and cyclic computes
  let sc : Map[Int32, @rq.Compute] = Map([
    (
      10,
      {
        id: 10,
        expr: { kind: SString([Literal("tick()")]), span: z, },
        window: None,
        is_aggregation: false,
        name: Some("t"),
        span: z,
      },
    ),
    (
      11,
      {
        id: 11,
        expr: {
          kind: Binary(Add, c(10), { kind: Literal(Int("1")), span: z, }),
          span: z,
        },
        window: None,
        is_aggregation: false,
        name: Some("t1"),
        span: z,
      },
    ),
    (
      12,
      {
        id: 12,
        expr: {
          kind: Binary(Add, c(1), { kind: Literal(Int("2")), span: z, }),
          span: z,
        },
        window: None,
        is_aggregation: false,
        name: Some("pure"),
        span: z,
      },
    ),
    (
      20,
      {
        id: 20,
        expr: c(21),
        window: None,
        is_aggregation: false,
        name: Some("ca"),
        span: z,
      },
    ),
    (
      21,
      {
        id: 21,
        expr: c(20),
        window: None,
        is_aggregation: false,
        name: Some("cb"),
        span: z,
      },
    ),
  ])
  assert_true(expr_contains_sstring(c(10), sc, []))
  assert_true(expr_contains_sstring(c(11), sc, []))
  assert_true(!expr_contains_sstring(c(12), sc, []))
  assert_true(!expr_contains_sstring(c(20), sc, []))
}

///|
test "Commit 8 wbtest: 7-dialect quoting, string escaping, params, casts, limits, GROUP BY guard, and s-string indent" {
  let z = @syntax.Span::empty(0)
  // 1. Dialect-specific identifier quoting & reserved keywords
  assert_eq(quote_ident("rank", Generic, z), Ok("rank"))
  assert_eq(quote_ident("rank", Sqlite, z), Ok("rank"))
  assert_eq(quote_ident("rank", Mysql, z), Ok("`rank`"))
  assert_eq(quote_ident("div", Mysql, z), Ok("`div`"))
  assert_eq(quote_ident("loop", Mysql, z), Ok("`loop`"))
  assert_eq(quote_ident("struct", Bigquery, z), Ok("`struct`"))
  assert_eq(quote_ident("unnest", Bigquery, z), Ok("`unnest`"))
  assert_eq(quote_ident("prewhere", Clickhouse, z), Ok("`prewhere`"))
  assert_eq(quote_ident("final", Clickhouse, z), Ok("`final`"))
  assert_eq(quote_ident("ilike", Postgres, z), Ok("\"ilike\""))
  assert_eq(quote_ident("current_role", Postgres, z), Ok("\"current_role\""))
  assert_eq(
    quote_ident("current_catalog", Postgres, z),
    Ok("\"current_catalog\""),
  )
  assert_eq(quote_ident("authorization", Postgres, z), Ok("\"authorization\""))
  assert_eq(quote_ident("accessible", Mysql, z), Ok("`accessible`"))
  assert_eq(quote_ident("tablesample", Mysql, z), Ok("`tablesample`"))
  assert_eq(quote_ident("overlaps", Postgres, z), Ok("\"overlaps\""))
  assert_eq(quote_ident("describe", Mysql, z), Ok("`describe`"))
  assert_eq(quote_ident("pivot", Duckdb, z), Ok("\"pivot\""))

  // Backtick & backslash escaping (MySQL doubles backticks and keeps backslash literal; CH/BQ escape both)
  assert_eq(quote_ident("a`b\\c", Mysql, z), Ok("`a``b\\c`"))
  assert_eq(quote_ident("a`b\\c", Clickhouse, z), Ok("`a\\`b\\\\c`"))
  assert_eq(quote_ident("a`b\\c", Bigquery, z), Ok("`a\\`b\\\\c`"))
  assert_eq(quote_ident("a\\", Bigquery, z), Ok("`a\\\\`"))
  assert_eq(quote_ident("a\nb\rc\td", Clickhouse, z), Ok("`a\\nb\\rc\\td`"))
  assert_eq(quote_ident("a\"b", Postgres, z), Ok("\"a\"\"b\""))
  assert_eq(quote_ident("a\"b", Duckdb, z), Ok("\"a\"\"b\""))

  // 2. Dialect-specific session-mode-independent string literal escaping & NUL rejection
  assert_eq(
    quote_string_literal("O'Brien", Postgres, z),
    Ok(("'O''Brien'", false)),
  )
  assert_eq(
    quote_string_literal("a'b\\c", Postgres, z),
    Ok(("E'a''b\\\\c'", false)),
  )
  assert_eq(quote_string_literal("a'b\\c", Duckdb, z), Ok(("'a''b\\c'", false)))
  assert_eq(
    quote_string_literal("O'Brien", Mysql, z),
    Ok(("'O''Brien'", false)),
  )
  assert_eq(
    quote_string_literal("a'b\\c\n", Mysql, z),
    Ok(("CONVERT(X'6127625C630A' USING utf8mb4)", false)),
  )
  assert_eq(
    quote_string_literal("a'b\\c\r\t", Clickhouse, z),
    Ok(("'a\\'b\\\\c\\r\\t'", false)),
  )
  assert_eq(
    quote_string_literal("a'b\\c", Bigquery, z),
    Ok(("'a\\'b\\\\c'", false)),
  )
  let non_sqlite : Array[Dialect] = [
    Generic,
    Postgres,
    Mysql,
    Duckdb,
    Clickhouse,
    Bigquery,
  ]
  for d in non_sqlite {
    guard quote_string_literal("x\u{0000}y", d, z) is Err(e) else {
      fail("expected NUL rejection on \{d.as_str()}")
    }
    assert_eq(e.code, UnsupportedExpression)
  }

  // 3. Parameter rendering & dialect placeholder rejections
  assert_eq(validate_param_name("min_val", Bigquery, z), Ok("@min_val"))
  assert_eq(validate_param_name("_p1", Bigquery, z), Ok("@_p1"))
  assert_eq(validate_param_name("1", Postgres, z), Ok("$1"))
  assert_eq(validate_param_name("65535", Postgres, z), Ok("$65535"))
  assert_eq(validate_param_name("min_val", Duckdb, z), Ok("$min_val"))
  guard validate_param_name("65536", Postgres, z) is Err(e_pg_max) else {
    fail("expected Postgres $65536 upper-bound rejection")
  }
  assert_eq(e_pg_max.code, UnsupportedFeature)
  guard validate_param_name("1", Bigquery, z) is Err(e_bq_num) else {
    fail("expected BigQuery numeric param rejection")
  }
  assert_eq(e_bq_num.code, UnsupportedFeature)
  guard validate_param_name("min_x", Postgres, z) is Err(e_pg_named) else {
    fail("expected Postgres named param rejection")
  }
  assert_eq(e_pg_named.code, UnsupportedFeature)
  guard validate_param_name("0", Postgres, z) is Err(e_pg_zero) else {
    fail("expected Postgres $0 rejection")
  }
  assert_eq(e_pg_zero.code, UnsupportedFeature)
  guard validate_param_name("min_x", Mysql, z) is Err(e_my_p) else {
    fail("expected MySQL param rejection")
  }
  assert_eq(e_my_p.code, UnsupportedFeature)
  guard validate_param_name("min_x", Clickhouse, z) is Err(e_ch_p) else {
    fail("expected ClickHouse param rejection")
  }
  assert_eq(e_ch_p.code, UnsupportedFeature)

  // 4. Dialect cast types (primitive & parameterized + dialect rejections)
  assert_eq(map_cast_type("int", Postgres, z), Ok("INTEGER"))
  assert_eq(map_cast_type("int64", Postgres, z), Ok("BIGINT"))
  assert_eq(map_cast_type("blob", Postgres, z), Ok("BYTEA"))
  assert_eq(map_cast_type("int", Mysql, z), Ok("SIGNED"))
  assert_eq(map_cast_type("text", Mysql, z), Ok("CHAR"))
  assert_eq(map_cast_type("timestamp", Mysql, z), Ok("DATETIME"))
  assert_eq(map_cast_type("VARCHAR(64)", Mysql, z), Ok("CHAR(64)"))
  assert_eq(map_cast_type("TIMESTAMP(6)", Mysql, z), Ok("DATETIME(6)"))
  assert_eq(map_cast_type("text", Duckdb, z), Ok("VARCHAR"))
  assert_eq(map_cast_type("int8", Duckdb, z), Ok("TINYINT"))
  assert_eq(map_cast_type("int", Clickhouse, z), Ok("Int32"))
  assert_eq(map_cast_type("int64", Clickhouse, z), Ok("Int64"))
  assert_eq(map_cast_type("text", Clickhouse, z), Ok("String"))
  assert_eq(map_cast_type("CHAR(8)", Clickhouse, z), Ok("FixedString(8)"))
  assert_eq(map_cast_type("TIMESTAMP(3)", Clickhouse, z), Ok("DateTime64(3)"))
  assert_eq(map_cast_type("int", Bigquery, z), Ok("INT64"))
  assert_eq(map_cast_type("float", Bigquery, z), Ok("FLOAT64"))
  assert_eq(map_cast_type("text", Bigquery, z), Ok("STRING"))
  assert_eq(map_cast_type("bytes", Bigquery, z), Ok("BYTES"))
  assert_eq(map_cast_type("decimal", Bigquery, z), Ok("NUMERIC"))
  assert_eq(map_cast_type("DECIMAL(38, 2)", Duckdb, z), Ok("DECIMAL(38, 2)"))
  assert_eq(map_cast_type("DECIMAL(65, 30)", Mysql, z), Ok("DECIMAL(65, 30)"))
  assert_eq(
    map_cast_type("NUMERIC(1000, 2)", Postgres, z),
    Ok("NUMERIC(1000, 2)"),
  )
  assert_eq(
    map_cast_type("DECIMAL(76, 2)", Clickhouse, z),
    Ok("Decimal(76, 2)"),
  )
  guard map_cast_type("DECIMAL(10, 2)", Bigquery, z) is Err(e_bq_dec) else {
    fail("expected BigQuery parameterized DECIMAL rejection")
  }
  assert_eq(e_bq_dec.code, UnsupportedFeature)
  guard map_cast_type("NUMERIC(10)", Bigquery, z) is Err(e_bq_num1) else {
    fail("expected BigQuery 1-arg NUMERIC rejection")
  }
  assert_eq(e_bq_num1.code, UnsupportedFeature)
  guard map_cast_type("DECIMAL(39, 2)", Duckdb, z) is Err(e_duck_dec) else {
    fail("expected DuckDB DECIMAL(39, 2) rejection")
  }
  assert_eq(e_duck_dec.code, UnsupportedFeature)
  guard map_cast_type("DECIMAL(39)", Duckdb, z) is Err(e_duck_dec1) else {
    fail("expected DuckDB DECIMAL(39) rejection")
  }
  assert_eq(e_duck_dec1.code, UnsupportedFeature)
  guard map_cast_type("DECIMAL(66, 0)", Mysql, z) is Err(e_my_dec) else {
    fail("expected MySQL DECIMAL(66, 0) rejection")
  }
  assert_eq(e_my_dec.code, UnsupportedFeature)
  guard map_cast_type("DECIMAL(40, 31)", Mysql, z) is Err(e_my_dec_s) else {
    fail("expected MySQL DECIMAL(40, 31) scale rejection")
  }
  assert_eq(e_my_dec_s.code, UnsupportedFeature)
  guard map_cast_type("NUMERIC(1001, 0)", Postgres, z) is Err(e_pg_dec) else {
    fail("expected Postgres NUMERIC(1001, 0) rejection")
  }
  assert_eq(e_pg_dec.code, UnsupportedFeature)
  guard map_cast_type("FLOAT(54)", Postgres, z) is Err(e_pg_flt) else {
    fail("expected Postgres FLOAT(54) rejection")
  }
  assert_eq(e_pg_flt.code, UnsupportedFeature)
  guard map_cast_type("DECIMAL(77, 2)", Clickhouse, z) is Err(e_ch_dec) else {
    fail("expected ClickHouse DECIMAL(77, 2) rejection")
  }
  assert_eq(e_ch_dec.code, UnsupportedFeature)
  guard map_cast_type("TIMESTAMP(7)", Mysql, z) is Err(e_my_fsp) else {
    fail("expected MySQL TIMESTAMP(7) rejection")
  }
  assert_eq(e_my_fsp.code, UnsupportedFeature)
  guard map_cast_type("BIT(1)", Mysql, z) is Err(e_my_bit) else {
    fail("expected MySQL BIT(1) rejection")
  }
  assert_eq(e_my_bit.code, UnsupportedFeature)
  guard map_cast_type("TIMESTAMP(7)", Postgres, z) is Err(e_pg_fsp) else {
    fail("expected Postgres TIMESTAMP(7) rejection")
  }
  assert_eq(e_pg_fsp.code, UnsupportedFeature)

  // 5. Open OFFSET limits per dialect & BigQuery rejection
  let int_e = fn(s : String) -> @rq.Expr { { kind: Literal(Int(s)), span: z, } }
  let open_take : @rq.Take = {
    range_start: Some(int_e("6")),
    range_end: None,
    partition: [],
    sort: [],
  }
  guard eval_take_clause(open_take, Mysql, z) is Ok(c_open) else {
    fail("expected Ok")
  }
  assert_true(
    plan_pagination(c_open, Mysql)
    is Trailing("LIMIT 18446744073709551615 OFFSET 5"),
  )
  assert_true(
    plan_pagination(c_open, Clickhouse)
    is Trailing("LIMIT 18446744073709551615 OFFSET 5"),
  )
  assert_true(plan_pagination(c_open, Postgres) is Trailing("OFFSET 5"))
  assert_true(plan_pagination(c_open, Duckdb) is Trailing("OFFSET 5"))
  assert_true(
    plan_pagination(c_open, Snowflake) is Trailing("LIMIT NULL OFFSET 5"),
  )
  assert_true(plan_pagination(c_open, Redshift) is Trailing("OFFSET 5"))
  assert_true(plan_pagination(c_open, Glaredb) is Trailing("OFFSET 5"))
  guard eval_take_clause(open_take, Bigquery, z) is Err(e_bq_off) else {
    fail("expected BigQuery open OFFSET rejection")
  }
  assert_eq(e_bq_off.code, UnsupportedFeature)

  // 6. Weighted ref counting for new dialects
  let c = fn(id : Int32) -> @rq.Expr { { kind: ColumnRef(id), span: z, } }
  let ew : @rq.Expr = {
    kind: BuiltinCall("std.text.ends_with", [c(1), c(2)]),
    span: z,
  }
  let ew_pg : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew, Postgres, ew_pg)
  assert_eq(ew_pg.get(1), Some(2))
  assert_eq(ew_pg.get(2), Some(1))
  let ew_bq : Map[Int32, Int32] = Map([])
  count_expr_cid_refs(ew, Bigquery, ew_bq)
  assert_eq(ew_bq.get(1), Some(1))
  assert_eq(ew_bq.get(2), Some(1))

  // 7. Comment-aware & dialect-quote-aware RawSql CTE indentation (never corrupts multiline literals)
  let raw_sqlite_comment = "SELECT /* ` */ 'x`a\nb' AS v\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_sqlite_comment, "  ", Sqlite),
    "  SELECT /* ` */ 'x`a\nb' AS v\n  FROM t",
  )
  let raw_pg_comment = "SELECT /* outer /* it's $$ */ ' */ 'a\nb' AS v, $$c\nd$$ AS w, E'it''s\\\\'\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_pg_comment, "  ", Postgres),
    "  SELECT /* outer /* it's $$ */ ' */ 'a\nb' AS v, $$c\nd$$ AS w, E'it''s\\\\'\n  FROM t",
  )
  let raw_bq_triple = "SELECT # '\n'''a'b\nc''' AS v\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_bq_triple, "  ", Bigquery),
    "  SELECT # '\n  '''a'b\nc''' AS v\n  FROM t",
  )
  // PG identifier containing `$b$`, MySQL arithmetic `1--1` (not a comment!), ClickHouse `$$...$$` & nested `/* /* */ */`
  let raw_pg_ident_dollar = "SELECT a$b$ AS x, 'p $b$\nline2' AS v\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_pg_ident_dollar, "  ", Postgres),
    "  SELECT a$b$ AS x, 'p $b$\nline2' AS v\n  FROM t",
  )
  let raw_my_arith = "SELECT 1--1 AS n, 'a\nb' AS v\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_my_arith, "  ", Mysql),
    "  SELECT 1--1 AS n, 'a\nb' AS v\n  FROM t",
  )
  let raw_ch_dollar = "SELECT /* /* ' */ ' */ $$a\nb$$ AS v, 'c\nd' AS w\nFROM t"
  assert_eq(
    indent_raw_sql_quote_aware(raw_ch_dollar, "  ", Clickhouse),
    "  SELECT /* /* ' */ ' */ $$a\nb$$ AS v, 'c\nd' AS w\n  FROM t",
  )

  // 8. render_interval_literal: PG quarter->month, MySQL ms->us, fractional & overflow rejections
  assert_eq(
    render_interval_literal("2", "quarters", Postgres, z),
    Ok("INTERVAL '6 MONTH'"),
  )
  assert_eq(
    render_interval_literal("1.5", "days", Postgres, z),
    Ok("INTERVAL '1.5 DAY'"),
  )
  assert_eq(
    render_interval_literal("500", "milliseconds", Mysql, z),
    Ok("INTERVAL 500000 MICROSECOND"),
  )
  guard render_interval_literal("1.5", "quarters", Postgres, z) is Err(e_pg_fq) else {
    fail("expected Err for PG 1.5quarters")
  }
  assert_eq(e_pg_fq.code, UnsupportedExpression)
  guard render_interval_literal("9223372036854775807", "quarters", Postgres, z)
    is Err(e_pg_ov) else {
    fail("expected Err for PG quarter overflow")
  }
  assert_eq(e_pg_ov.code, UnsupportedExpression)
  guard render_interval_literal("9223372036854775807", "milliseconds", Mysql, z)
    is Err(e_my_ov) else {
    fail("expected Err for MySQL ms overflow")
  }
  assert_eq(e_my_ov.code, UnsupportedExpression)

  // Float intervals rejected on MySQL, ClickHouse, BigQuery in BOTH normal and validate_only modes
  let q_empty : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
  }
  let float_iv : @rq.Expr = {
    kind: Literal(ValueAndUnit("1.5", "days")),
    span: z,
  }
  for d in [Clickhouse, Bigquery] {
    for val_only in [false, true] {
      let ctx : ExprRenderCtx = {
        query: q_empty,
        dialect: d,
        policy: SqlPolicy::default(),
        bindings: Map([]),
        qualify_source_cols: false,
        allow_aggregates: false,
        allow_windows: false,
        order_by_aliases: None,
        order_by_has_wildcard: false,
        expanding_cids: [],
        known_float_cids: Map([]),
        sstring_source_cids: Map([]),
        non_numeric_cids: Map([]),
        case_depth: 0,
        context: Scalar,
        validate_only: val_only,
        budget: RenderBudget::new(@rq.CompileLimits::default()),
      }
      guard render_expr(float_iv, ctx) is Err(ef) else {
        fail("expected fractional interval rejection on \{d.as_str()}")
      }
      assert_eq(ef.code, UnsupportedExpression)
    }
  }
  // MySQL rejects standalone intervals (both normal and validate_only) AND fractional intervals in date arithmetic
  for val_only in [false, true] {
    let ctx : ExprRenderCtx = {
      query: q_empty,
      dialect: Mysql,
      policy: SqlPolicy::default(),
      bindings: Map([]),
      qualify_source_cols: false,
      allow_aggregates: false,
      allow_windows: false,
      order_by_aliases: None,
      order_by_has_wildcard: false,
      expanding_cids: [],
      known_float_cids: Map([]),
      sstring_source_cids: Map([]),
      non_numeric_cids: Map([]),
      case_depth: 0,
      context: Scalar,
      validate_only: val_only,
      budget: RenderBudget::new(@rq.CompileLimits::default()),
    }
    guard render_expr(float_iv, ctx) is Err(e_my_iv) else {
      fail("expected standalone interval rejection on mysql")
    }
    assert_eq(e_my_iv.code, UnsupportedFeature)
    let my_add_float : @rq.Expr = {
      kind: Binary(
        Add,
        { kind: Literal(Date("2024-01-15")), span: z, },
        float_iv,
      ),
      span: z,
    }
    guard render_expr(my_add_float, ctx) is Err(e_my_flt) else {
      fail("expected fractional interval rejection in mysql date arithmetic")
    }
    assert_eq(e_my_flt.code, UnsupportedExpression)
  }

  // 9. GROUP BY constant CAST guard across all 7 dialects
  let q_gb : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("e"),
        relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
        prefer_cte: false,
      },
    ],
    columns: [
      {
        id: 1,
        name: Some("k"),
        origin: Computed({ kind: Literal(Int("1")), span: z, }, Derived),
        span: z,
      },
      {
        id: 2,
        name: Some("n"),
        origin: Computed(
          { kind: BuiltinCall("std.count", []), span: z, },
          Aggregated,
        ),
        span: z,
      },
    ],
    relation: { kind: ExternRef(["e"]), columns: [Wildcard], span: z, },
  }
  let expected_gb : Array[(Dialect, String)] = [
    (Generic, "CAST(1 AS INT)"),
    (Sqlite, "CAST(1 AS INTEGER)"),
    (Postgres, "CAST(1 AS BIGINT)"),
    (Duckdb, "CAST(1 AS BIGINT)"),
    (Mysql, "CAST(1 AS SIGNED)"),
    (Clickhouse, "CAST(1 AS Int64)"),
    (Bigquery, "CAST(1 AS INT64)"),
  ]
  for pair in expected_gb {
    let (d, exp_gb) = pair
    let st : StageState = {
      from_sql: "e",
      joins: [],
      has_join_on_sstring: false,
      used_stage_aliases: Map([("e", true)]),
      active_tref_quals: Map([(0, "e")]),
      inlined_tref_map: Map([]),
      inlined_remapped_cids: Map([]),
      setop_wc_owners: Map([]),
      inlined_setop_trefs: Map([]),
      unmat_sstring_source: NoUnmatSString,
      source_cols: Map([]),
      wildcard_cids: Map([]),
      wildcard_has_extra_cols: Map([]),
      stage_computes: Map([
        (
          1,
          {
            id: 1,
            expr: { kind: Literal(Int("1")), span: z, },
            window: None,
            is_aggregation: false,
            name: Some("k"),
            span: z,
          },
        ),
      ]),
      window_computes: Map([]),
      wheres: [],
      has_aggregate: true,
      group_by: [1],
      agg_computes: Map([
        (
          2,
          {
            id: 2,
            expr: { kind: BuiltinCall("std.count", []), span: z, },
            window: None,
            is_aggregation: true,
            name: Some("n"),
            span: z,
          },
        ),
      ]),
      post_agg_computes: Map([]),
      havings: [],
      qualifies: [],
      distinct_on: [],
      distinct_on_order: [],
      order_by: [],
      take: None,
      has_local_order: false,
      has_take: false,
    }
    let planner = Planner::new(q_gb, d, @rq.CompileLimits::default())
    guard planner.render_stage_select(
        st,
        [2],
        false,
        false,
        false,
        false,
        None,
        z,
      )
      is Ok((sel, _, _)) else {
      fail("expected render_stage_select Ok for \{d.as_str()}")
    }
    assert_eq(sel.group_by, [exp_gb])
  }
}

///|
test "v0.3.1 B-2 & B-3 wb: pair-memoized setop/loop wildcard, weighted DAG propagation, cycles, and Oracle TO_CHAR" {
  let z = @syntax.Span::empty(0)
  let c = fn(id : Int32) -> @rq.Expr { { kind: ColumnRef(id), span: z, } }
  let add = fn(a : @rq.Expr, b : @rq.Expr) -> @rq.Expr {
    { kind: Binary(Add, a, b), span: z, }
  }

  // 1. B-3: Oracle TO_CHAR allowlist, FM toggle, compound suffixes, quotes, non-ASCII, >64 byte guard
  assert_eq(
    translate_chrono_to_oracle_to_char("%Y_%m_%d", z),
    Ok("YYYY\"_\"MM\"_\"DD"),
  )
  assert_eq(
    translate_chrono_to_oracle_to_char("%A, %B %d", z),
    Ok("FMDay, Month FMDD"),
  )
  assert_eq(
    translate_chrono_to_oracle_to_char("%B %d %A", z),
    Ok("FMMonth FMDD FMDay"),
  )
  assert_eq(translate_chrono_to_oracle_to_char("%B%d", z), Ok("FMMonthFMDD"))
  assert_eq(translate_chrono_to_oracle_to_char("%B%B", z), Ok("FMMonthMonth"))
  assert_eq(
    translate_chrono_to_oracle_to_char("%A%F", z),
    Ok("FMDayFMYYYY-MM-DD"),
  )
  assert_eq(translate_chrono_to_oracle_to_char("%%", z), Ok("\"%\""))
  assert_eq(translate_chrono_to_oracle_to_char("%Y'%m", z), Ok("YYYY\"'\"MM"))
  assert_eq(
    translate_chrono_to_oracle_to_char("%Y年%m月", z),
    Ok("YYYY\"年\"MM\"月\""),
  )
  assert_true(translate_chrono_to_oracle_to_char("%F%d", z) is Err(_))
  assert_true(translate_chrono_to_oracle_to_char("%F%a", z) is Err(_))
  assert_true(translate_chrono_to_oracle_to_char("%T%S", z) is Err(_))
  assert_true(translate_chrono_to_oracle_to_char("%Y\"%m", z) is Err(_))
  // Overlong (>64 bytes) Oracle format model rejected conservatively
  let long_fmt = "%Y-%m-%d %H:%M:%S %Y-%m-%d %H:%M:%S %Y-%m-%d %H:%M:%S %Y-%m-%d %H:%M:%S"
  guard translate_chrono_to_oracle_to_char(long_fmt, z) is Err(long_err) else {
    fail("expected UnsupportedFeature for overlong Oracle TO_CHAR model")
  }
  assert_eq(long_err.code, UnsupportedFeature)

  // 2. B-2: `cid_matches_setop_wildcard` paired SetOp/LoopCol diamond + distinct wildcards
  // Build a 32-level paired SetOp diamond for (col_k, wc_k) AND a distinct wildcard wc_other
  let cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: Some("a"), origin: TableColumn(0, 0, "a"), span: z, },
    { id: 1, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 2, name: None, origin: TableWildcard(1, 1), span: z, },
  ]
  let mut cur_col : Int32 = 0
  let mut cur_wc : Int32 = 1
  let mut next_id : Int32 = 3
  for lvl in 0..<32 {
    let nc = next_id
    next_id += 1
    let nw = next_id
    next_id += 1
    if lvl % 2 == 0 {
      cols.push({
        id: nc,
        name: Some("a"),
        origin: SetOp(Append, cur_col, cur_col),
        span: z,
      })
      cols.push({
        id: nw,
        name: None,
        origin: SetOp(Append, cur_wc, cur_wc),
        span: z,
      })
    } else {
      cols.push({
        id: nc,
        name: Some("a"),
        origin: LoopCol(cur_col, cur_col),
        span: z,
      })
      cols.push({
        id: nw,
        name: None,
        origin: LoopCol(cur_wc, cur_wc),
        span: z,
      })
    }
    cur_col = nc
    cur_wc = nw
  }
  let q_wc : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: cols,
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
  }
  let planner_wc = Planner::new(q_wc, Generic, @rq.CompileLimits::default())
  let st_wc : StageState = {
    from_sql: "t",
    joins: [],
    has_join_on_sstring: false,
    used_stage_aliases: Map([("t", true)]),
    active_tref_quals: Map([(0, "t")]),
    inlined_tref_map: Map([]),
    inlined_remapped_cids: Map([]),
    setop_wc_owners: Map([]),
    inlined_setop_trefs: Map([]),
    unmat_sstring_source: NoUnmatSString,
    source_cols: Map([]),
    wildcard_cids: Map([]),
    wildcard_has_extra_cols: Map([]),
    stage_computes: Map([]),
    window_computes: Map([]),
    wheres: [],
    has_aggregate: false,
    group_by: [],
    agg_computes: Map([]),
    post_agg_computes: Map([]),
    havings: [],
    qualifies: [],
    distinct_on: [],
    distinct_on_order: [],
    order_by: [],
    take: None,
    has_local_order: false,
    has_take: false,
  }
  assert_true(planner_wc.cid_matches_setop_wildcard(st_wc, cur_col, cur_wc))
  // Same `cur_col` against a DIFFERENT wildcard `2` must NOT return true
  assert_false(planner_wc.cid_matches_setop_wildcard(st_wc, cur_col, 2))
  assert_true(planner_wc.cid_matches_setop_wildcard(st_wc, 0, 1))
  assert_false(planner_wc.cid_matches_setop_wildcard(st_wc, 0, 2))

  // 3. B-2: Weighted compute/window/source-ref DAG propagation equivalence, saturation, and cycle errors
  // DAG: c10 = c0 + c0 (weight 2 to c0), c11 = c10 + c10 (weight 2 to c10 => 4 to c0),
  //      w12 = win(sum c10, partition:[c0], sort:[c10]), c13 = w12 + c11
  let comp10 : @rq.Compute = {
    id: 10,
    expr: add(c(0), c(0)),
    window: None,
    is_aggregation: false,
    name: Some("c10"),
    span: z,
  }
  let comp11 : @rq.Compute = {
    id: 11,
    expr: add(c(10), c(10)),
    window: None,
    is_aggregation: false,
    name: Some("c11"),
    span: z,
  }
  let win12 : @rq.Compute = {
    id: 12,
    expr: { kind: BuiltinCall("std.sum", [c(10)]), span: z, },
    window: Some({
      frame: None,
      partition: [0],
      sort: [{ direction: Asc, column: 10, }],
    }),
    is_aggregation: false,
    name: Some("w12"),
    span: z,
  }
  let comp13 : @rq.Compute = {
    id: 13,
    expr: add(c(12), c(11)),
    window: None,
    is_aggregation: false,
    name: Some("c13"),
    span: z,
  }
  let st_dag : StageState = {
    ..st_wc,
    stage_computes: Map([(10, comp10), (11, comp11), (13, comp13)]),
    window_computes: Map([(12, win12)]),
  }
  // Multi-root compute uses from roots {13: 1, 11: 1}:
  //   c13 -> 1, c11 -> 1 (from c13) + 1 (root) = 2, c10 -> 2*2 = 4 (note: w12 is NOT in stage/agg/post_agg!)
  let comp_counts : Map[Int32, Int32] = Map([])
  guard count_stage_compute_uses_batch(
      st_dag,
      Generic,
      Map([(13, 1), (11, 1)]),
      comp_counts,
      z,
    )
    is Ok(_) else {
    fail("expected acyclic compute uses batch Ok")
  }
  assert_eq(comp_counts.get(13), Some(1))
  assert_eq(comp_counts.get(11), Some(2))
  assert_eq(comp_counts.get(10), Some(4))
  assert_eq(comp_counts.get(12), None)

  // Window uses from roots {13: 2}: w12 hit twice (stops at window_computes!)
  let win_counts : Map[Int32, Int32] = Map([])
  assert_false(
    count_stage_window_uses_batch(st_dag, Generic, Map([(13, 2)]), win_counts),
  )
  assert_eq(win_counts.get(12), Some(2))
  assert_eq(win_counts.get(10), None)

  // Source ref propagation from root {13: 1}:
  //   c13 -> w12 (1) + c11 (1)
  //   w12 -> c10 (1 in expr + 1 in sort = 2) + c0 (1 in partition)
  //   c11 -> c10 (2)
  //   total c10 = 4 -> c0 (8), plus direct c0 (1 from w12 partition) => c0 = 9!
  let src_counts : Map[Int32, Int32] = Map([])
  let had_ss = propagate_stage_source_refs(
    st_dag,
    Generic,
    Map([(13, 1)]),
    src_counts,
  )
  assert_false(had_ss)
  assert_eq(src_counts.get(0), Some(9))

  // Saturation to Int32::MAX on a 35-level doubling DAG (2^35 > 2^31 - 1)
  let sat_comps : Map[Int32, @rq.Compute] = Map([])
  for i in 1..<=35 {
    let prev = i - 1
    sat_comps.set(i, {
      id: i,
      expr: add(c(prev), c(prev)),
      window: None,
      is_aggregation: false,
      name: None,
      span: z,
    })
  }
  let st_sat : StageState = { ..st_wc, stage_computes: sat_comps, }
  let sat_counts : Map[Int32, Int32] = Map([])
  guard count_stage_compute_uses_batch(
      st_sat,
      Generic,
      Map([(35, 1)]),
      sat_counts,
      z,
    )
    is Ok(_) else {
    fail("expected 35-level doubling DAG to succeed with Int32::MAX saturation")
  }
  assert_eq(sat_counts.get(1), Some(1_000_000))

  // Illegal compute cycle rejected with InvalidIr (and fail-safe `true` for propagate_stage_source_refs)
  let cyc_comps : Map[Int32, @rq.Compute] = Map([
    (
      1,
      {
        id: 1,
        expr: c(2),
        window: None,
        is_aggregation: false,
        name: None,
        span: z,
      },
    ),
    (
      2,
      {
        id: 2,
        expr: c(1),
        window: None,
        is_aggregation: false,
        name: None,
        span: z,
      },
    ),
  ])
  let st_cyc : StageState = { ..st_wc, stage_computes: cyc_comps, }
  guard count_stage_compute_uses_batch(
      st_cyc,
      Generic,
      Map([(1, 1)]),
      Map([]),
      z,
    )
    is Err(cyc_ce) else {
    fail("expected InvalidIr on cyclic stage_computes")
  }
  assert_eq(cyc_ce.code, InvalidIr)
  assert_true(
    count_stage_window_uses_batch(st_cyc, Generic, Map([(1, 1)]), Map([])),
  )
  assert_true(
    propagate_stage_source_refs(st_cyc, Generic, Map([(1, 1)]), Map([])),
  )

  // 4. Astra Stage 2 R1 Blocking #3: 16,000-deep chains run iteratively without stack overflow
  let deep_n : Int32 = 16000
  let deep_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: Some("a"), origin: TableColumn(0, 0, "a"), span: z, },
    { id: 1, name: None, origin: TableWildcard(0, 0), span: z, },
  ]
  for i in 1..<=deep_n {
    let cid_a = i * 2
    let cid_w = i * 2 + 1
    let prev_a = (i - 1) * 2
    let prev_w = (i - 1) * 2 + 1
    deep_cols.push({
      id: cid_a,
      name: Some("a"),
      origin: SetOp(Append, prev_a, 0),
      span: z,
    })
    deep_cols.push({
      id: cid_w,
      name: None,
      origin: SetOp(Append, prev_w, 1),
      span: z,
    })
  }
  let q_deep_wc : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: deep_cols,
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
  }
  let pl_deep = Planner::new(q_deep_wc, Generic, @rq.CompileLimits::default())
  assert_true(pl_deep.is_wildcard_cid(deep_n * 2 + 1))
  assert_false(pl_deep.is_wildcard_cid(deep_n * 2))
  assert_true(pl_deep.validate_setop_origin_acyclic(deep_n * 2 + 1, z) is Ok(_))
  assert_true(
    pl_deep.cid_matches_setop_wildcard(st_wc, deep_n * 2, deep_n * 2 + 1),
  )

  let deep_comps : Map[Int32, @rq.Compute] = Map([])
  for i in 1..<=deep_n {
    deep_comps.set(i, {
      id: i,
      expr: c(i - 1),
      window: None,
      is_aggregation: false,
      name: None,
      span: z,
    })
  }
  let st_deep_c : StageState = { ..st_wc, stage_computes: deep_comps, }
  let deep_cc : Map[Int32, Int32] = Map([])
  assert_true(
    count_stage_compute_uses_batch(
      st_deep_c,
      Generic,
      Map([(deep_n, 1)]),
      deep_cc,
      z,
    )
    is Ok(_),
  )
  assert_eq(deep_cc.get(1), Some(1))
  let deep_wc_map : Map[Int32, Int32] = Map([])
  assert_false(
    count_stage_window_uses_batch(
      st_deep_c,
      Generic,
      Map([(deep_n, 1)]),
      deep_wc_map,
    ),
  )
  let deep_sc : Map[Int32, Int32] = Map([])
  assert_false(
    propagate_stage_source_refs(st_deep_c, Generic, Map([(deep_n, 1)]), deep_sc),
  )
  assert_eq(deep_sc.get(0), Some(1))
  assert_false(depends_on_window(st_deep_c, deep_n))
}

///|
test "Batch 1 Round 2 wb: sqlite_open_helper_family_root and reservation rules" {
  // Numeric `:N` suffixes on `_mp_expr_<digits>` map back to their family root.
  assert_eq(sqlite_open_helper_family_root("_mp_expr_0:1"), Some("_mp_expr_0"))
  assert_eq(sqlite_open_helper_family_root("_mp_expr_0:2"), Some("_mp_expr_0"))
  assert_eq(
    sqlite_open_helper_family_root("_mp_expr_12:34"),
    Some("_mp_expr_12"),
  )
  // Conservative extras: any first colon suffix beginning with a digit protects
  // the root (leading zeros, zero, multi-segment, trailing segment text).
  assert_eq(sqlite_open_helper_family_root("_mp_expr_0:0"), Some("_mp_expr_0"))
  assert_eq(sqlite_open_helper_family_root("_mp_expr_0:01"), Some("_mp_expr_0"))
  assert_eq(
    sqlite_open_helper_family_root("_mp_expr_0:1:2"),
    Some("_mp_expr_0"),
  )
  assert_eq(sqlite_open_helper_family_root("_mp_expr_0:1x"), Some("_mp_expr_0"))
  // Non-canonical leading-zero root is protected literally; allocator never emits it.
  assert_eq(
    sqlite_open_helper_family_root("_mp_expr_000:1"),
    Some("_mp_expr_000"),
  )
  // Long decimal runs require no integer conversion and cannot overflow.
  assert_eq(
    sqlite_open_helper_family_root(
      "_mp_expr_999999999999999999999999999999:999999999999999999999999999999",
    ),
    Some("_mp_expr_999999999999999999999999999999"),
  )
  // Exact roots are reserved verbatim by collect_reserved_internal_names; this
  // helper only handles the suffixed duplicates.
  assert_true(sqlite_open_helper_family_root("_mp_expr_0") is None)
  // Non-numeric or malformed suffix does not indicate an auto-renamed helper.
  assert_true(sqlite_open_helper_family_root("_mp_expr_0:") is None)
  assert_true(sqlite_open_helper_family_root("_mp_expr_0:-1") is None)
  assert_true(sqlite_open_helper_family_root("_mp_expr_0:abc") is None)
  assert_true(sqlite_open_helper_family_root("_mp_expr_:1") is None)
  assert_true(sqlite_open_helper_family_root("_mp_expr_x:1") is None)
  assert_true(sqlite_open_helper_family_root("business_mp_expr_0:1") is None)
  assert_true(sqlite_open_helper_family_root("_expr_0:1") is None)
  assert_true(sqlite_open_helper_family_root("price:usd") is None)
  assert_true(sqlite_open_helper_family_root("unexpected:column") is None)

  // Reserving roots mutates the map only after iteration and preserves existing keys.
  let reserved : Map[String, Bool] = Map([
    ("_mp_expr_0:1", true),
    ("_mp_expr_12:34", true),
    ("price:usd", true),
    ("_mp_expr_0:abc", true),
    ("_mp_expr_x:1", true),
    ("_expr_0:1", true),
    ("_mp_expr_0", true),
  ])
  reserve_sqlite_open_helper_family_roots(reserved)
  assert_true(reserved.contains("_mp_expr_0"))
  assert_true(reserved.contains("_mp_expr_12"))
  assert_true(reserved.contains("_mp_expr_0:1"))
  assert_true(reserved.contains("_mp_expr_12:34"))
  assert_true(reserved.contains("price:usd"))
  assert_true(reserved.contains("_mp_expr_0:abc"))
  assert_true(reserved.contains("_mp_expr_x:1"))
  assert_true(reserved.contains("_expr_0:1"))
  assert_false(reserved.contains("_mp_expr_1"))
  assert_false(reserved.contains("_mp_expr_x"))
  assert_false(reserved.contains("_expr_0"))
  assert_eq(reserved.length(), 8)
}
