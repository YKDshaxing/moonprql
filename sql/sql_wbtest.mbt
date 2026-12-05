///|
test "quote_ident handles bare names, reserved keywords, special chars, injection, and NUL" {
  let z = @syntax.Span::empty(0)
  // Bare lowercase safe identifiers
  assert_eq(quote_ident("employees", z), Ok("employees"))
  assert_eq(quote_ident("_expr_0", z), Ok("_expr_0"))
  assert_eq(quote_ident("dept_id_2", z), Ok("dept_id_2"))

  // Reserved SQL keywords must be double-quoted
  assert_eq(quote_ident("select", z), Ok("\"select\""))
  assert_eq(quote_ident("order", z), Ok("\"order\""))
  assert_eq(quote_ident("group", z), Ok("\"group\""))
  assert_eq(quote_ident("table", z), Ok("\"table\""))
  assert_eq(quote_ident("user", z), Ok("\"user\""))
  assert_eq(quote_ident("window", z), Ok("\"window\""))
  assert_eq(quote_ident("limit", z), Ok("\"limit\""))
  assert_eq(quote_ident("offset", z), Ok("\"offset\""))
  assert_eq(quote_ident("end", z), Ok("\"end\""))

  // Uppercase, spaces, punctuation, non-ASCII, embedded quotes, control chars, injection
  assert_eq(quote_ident("FirstName", z), Ok("\"FirstName\""))
  assert_eq(quote_ident("first name", z), Ok("\"first name\""))
  assert_eq(quote_ident("a\"b", z), Ok("\"a\"\"b\""))
  assert_eq(quote_ident("员工", z), Ok("\"员工\""))
  assert_eq(quote_ident("line1\nline2", z), Ok("\"line1\nline2\""))
  assert_eq(
    quote_ident("a; DROP TABLE users;--", z),
    Ok("\"a; DROP TABLE users;--\""),
  )

  // Empty & NUL rejected with InvalidIdentifier
  guard quote_ident("", z) is Err(e_empty) else { fail("expected Err") }
  assert_eq(e_empty.code, InvalidIdentifier)
  guard quote_ident("abc\u{0000}def", z) is Err(e_nul) else {
    fail("expected Err")
  }
  assert_eq(e_nul.code, InvalidIdentifier)
}

///|
test "quote_table_path quotes each segment and rejects empty paths" {
  let z = @syntax.Span::empty(0)
  assert_eq(quote_table_path(["employees"], z), Ok("employees"))
  assert_eq(
    quote_table_path(["public", "employees"], z),
    Ok("public.employees"),
  )
  assert_eq(
    quote_table_path(["MySchema", "order"], z),
    Ok("\"MySchema\".\"order\""),
  )
  guard quote_table_path([], z) is Err(e) else { fail("expected Err") }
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

  // take 0 -> LIMIT 0
  guard eval_take_clause(mk_take(None, Some(int_e("0"))), z) is Ok(c0) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(c0, Sqlite), Some("LIMIT 0"))
  assert_eq(render_limit_clause(c0, Generic), Some("LIMIT 0"))

  // take 1..1 -> LIMIT 1 (no OFFSET 0)
  guard eval_take_clause(mk_take(Some(int_e("1")), Some(int_e("1"))), z)
    is Ok(c11) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(c11, Sqlite), Some("LIMIT 1"))

  // take 5..15 -> LIMIT 11 OFFSET 4
  guard eval_take_clause(mk_take(Some(int_e("5")), Some(int_e("15"))), z)
    is Ok(c515) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(c515, Sqlite), Some("LIMIT 11 OFFSET 4"))
  assert_eq(render_limit_clause(c515, Generic), Some("LIMIT 11 OFFSET 4"))

  // take 1.. -> NoOp (omits LIMIT/OFFSET)
  guard eval_take_clause(mk_take(Some(int_e("1")), None), z) is Ok(c1open) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(c1open, Sqlite), None)
  assert_eq(render_limit_clause(c1open, Generic), None)

  // take 5.. -> SQLite: LIMIT -1 OFFSET 4, Generic: OFFSET 4
  guard eval_take_clause(mk_take(Some(int_e("5")), None), z) is Ok(c5open) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(c5open, Sqlite), Some("LIMIT -1 OFFSET 4"))
  assert_eq(render_limit_clause(c5open, Generic), Some("OFFSET 4"))

  // take 1..9223372036854775807 -> no Int64 overflow!
  guard eval_take_clause(
      mk_take(Some(int_e("1")), Some(int_e("9223372036854775807"))),
      z,
    )
    is Ok(cmax) else {
    fail("expected Ok")
  }
  assert_eq(
    render_limit_clause(cmax, Sqlite),
    Some("LIMIT 9223372036854775807"),
  )

  // take 0x10 / take (+5) / take $n
  guard eval_take_clause(mk_take(None, Some(int_e("0x10"))), z) is Ok(chex) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(chex, Generic), Some("LIMIT 16"))
  let pos5 : @rq.Expr = { kind: Unary(Pos, int_e("5")), span: z, }
  guard eval_take_clause(mk_take(None, Some(pos5)), z) is Ok(cpos) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(cpos, Generic), Some("LIMIT 5"))
  let param_n : @rq.Expr = { kind: Param("limit_n"), span: z, }
  guard eval_take_clause(mk_take(None, Some(param_n)), z) is Ok(cparam) else {
    fail("expected Ok")
  }
  assert_eq(render_limit_clause(cparam, Sqlite), Some("LIMIT $limit_n"))

  // Invalid bounds
  guard eval_take_clause(mk_take(None, None), z) is Err(e_open) else {
    fail("expected Err")
  }
  assert_eq(e_open.code, InvalidTakeRange)
  guard eval_take_clause(mk_take(Some(int_e("0")), Some(int_e("5"))), z)
    is Err(e_zero) else {
    fail("expected Err")
  }
  assert_eq(e_zero.code, InvalidTakeRange)
  guard eval_take_clause(mk_take(Some(int_e("5")), Some(int_e("3"))), z)
    is Err(e_rev) else {
    fail("expected Err")
  }
  assert_eq(e_rev.code, InvalidTakeRange)
  let neg_min : @rq.Expr = {
    kind: Unary(Neg, int_e("9223372036854775808")),
    span: z,
  }
  guard eval_take_clause(mk_take(None, Some(neg_min)), z) is Err(e_min) else {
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
  assert_eq(alloc_stage_alias(used, "e", z), Ok(("e", "e")))
  assert_eq(alloc_stage_alias(used, "E", z), Ok(("E_1", "\"E_1\"")))
  assert_eq(alloc_stage_alias(used, "e", z), Ok(("e_2", "e_2")))
  assert_eq(alloc_stage_alias(used, "order", z), Ok(("order", "\"order\"")))
  assert_eq(alloc_stage_alias(used, "order", z), Ok(("order_1", "order_1")))
  assert_eq(alloc_stage_alias(used, "", z), Ok(("t", "t")))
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
      order_by: [],
      take: None,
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
  guard eval_partition_take_range(mk_ptake(None, Some(int_e("0"))), z)
    is Ok(Empty) else {
    fail("expected Empty")
  }
  guard eval_partition_take_range(mk_ptake(None, Some(int_e("3"))), z)
    is Ok(AtMost(3L)) else {
    fail("expected AtMost(3)")
  }
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("1")), Some(int_e("9223372036854775807"))),
      z,
    )
    is Ok(AtMost(9223372036854775807L)) else {
    fail("expected AtMost(INT64_MAX)")
  }
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("2")), Some(int_e("9223372036854775807"))),
      z,
    )
    is Ok(Between(2L, 9223372036854775807L)) else {
    fail("expected Between(2, INT64_MAX)")
  }
  guard eval_partition_take_range(mk_ptake(Some(int_e("1")), None), z)
    is Ok(NoOp) else {
    fail("expected NoOp")
  }
  guard eval_partition_take_range(mk_ptake(Some(int_e("4")), None), z)
    is Ok(AtLeast(4L)) else {
    fail("expected AtLeast(4)")
  }
  guard eval_partition_take_range(
      mk_ptake(None, Some({ kind: Param("k"), span: z, })),
      z,
    )
    is Ok(AtMostParam("k")) else {
    fail("expected AtMostParam")
  }
  // Invalid partitioned take bounds
  guard eval_partition_take_range(mk_ptake(None, None), z) is Err(e_open) else {
    fail("expected Err")
  }
  assert_eq(e_open.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("0")), Some(int_e("2"))),
      z,
    )
    is Err(e_zero) else {
    fail("expected Err")
  }
  assert_eq(e_zero.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some(int_e("5")), Some(int_e("3"))),
      z,
    )
    is Err(e_rev) else {
    fail("expected Err")
  }
  assert_eq(e_rev.code, InvalidTakeRange)
  guard eval_partition_take_range(
      mk_ptake(Some({ kind: Param("a"), span: z, }), None),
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
    stage_computes: Map([(11, dep_comp), (20, cyc_a), (21, cyc_b)]),
    window_computes: Map([(10, win_comp)]),
    wheres: [],
    has_aggregate: false,
    group_by: [],
    agg_computes: Map([]),
    post_agg_computes: Map([]),
    havings: [],
    order_by: [],
    take: None,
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
    bindings: Map([(10, Inline(s0)), (11, Inline(s1)), (12, Inline(s2))]),
    qualify_source_cols: false,
    allow_aggregates: false,
    allow_windows: false,
    order_by_aliases: None,
    order_by_has_wildcard: false,
    expanding_cids: [],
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
