///|
fn mk_expr(kind : @rq.ExprKind, start : Int32, end : Int32) -> @rq.Expr {
  { kind, span: @syntax.Span::new(start, end), }
}

///|
/// Minimal strict RFC 8259 JSON syntax validator for verifying every serialized
/// RQ JSON string has zero malformed escapes, trailing commas, or syntax errors.
fn assert_valid_json(input : String) -> Unit raise {
  let chars : Array[Char] = []
  for ch in input {
    chars.push(ch)
  }
  let len = chars.length()
  let mut pos : Int32 = 0

  fn is_hex(ch : Char) -> Bool {
    (ch >= '0' && ch <= '9') ||
    (ch >= 'a' && ch <= 'f') ||
    (ch >= 'A' && ch <= 'F')
  }

  fn parse_string() -> Unit raise {
    if pos >= len || chars[pos] != '"' {
      fail("expected '\"' at \{pos} in JSON: \{input}")
    }
    pos += 1
    while pos < len {
      let ch = chars[pos]
      pos += 1
      if ch == '"' {
        return
      }
      if ch.to_int() < 0x20 {
        fail("unescaped control char at \{pos - 1} in JSON: \{input}")
      }
      if ch == '\\' {
        if pos >= len {
          fail("unterminated escape in JSON: \{input}")
        }
        let esc = chars[pos]
        pos += 1
        match esc {
          '"' | '\\' | '/' | 'b' | 'f' | 'n' | 'r' | 't' => ()
          'u' => {
            if pos + 4 > len {
              fail("truncated \\uXXXX escape in JSON: \{input}")
            }
            for _ in 0..<4 {
              if !is_hex(chars[pos]) {
                fail("invalid hex digit in \\uXXXX escape at \{pos}: \{input}")
              }
              pos += 1
            }
          }
          _ => fail("invalid JSON escape '\\\{esc}' at \{pos - 1}: \{input}")
        }
      }
    }
    fail("unterminated string in JSON: \{input}")
  }

  fn parse_number() -> Unit raise {
    if pos < len && chars[pos] == '-' {
      pos += 1
    }
    if pos >= len || chars[pos] < '0' || chars[pos] > '9' {
      fail("invalid number at \{pos} in JSON: \{input}")
    }
    if chars[pos] == '0' {
      pos += 1
    } else {
      while pos < len && chars[pos] >= '0' && chars[pos] <= '9' {
        pos += 1
      }
    }
  }

  fn expect_lit(lit : String) -> Unit raise {
    for ch in lit {
      if pos >= len || chars[pos] != ch {
        fail("expected '\{lit}' at \{pos} in JSON: \{input}")
      }
      pos += 1
    }
  }

  fn parse_value() -> Unit raise {
    if pos >= len {
      fail("unexpected end of JSON: \{input}")
    }
    match chars[pos] {
      '"' => parse_string()
      't' => expect_lit("true")
      'f' => expect_lit("false")
      'n' => expect_lit("null")
      '[' => {
        pos += 1
        if pos < len && chars[pos] == ']' {
          pos += 1
          return
        }
        while true {
          parse_value()
          if pos < len && chars[pos] == ',' {
            pos += 1
          } else if pos < len && chars[pos] == ']' {
            pos += 1
            return
          } else {
            fail("expected ',' or ']' at \{pos} in JSON: \{input}")
          }
        }
      }
      '{' => {
        pos += 1
        if pos < len && chars[pos] == '}' {
          pos += 1
          return
        }
        while true {
          parse_string()
          if pos >= len || chars[pos] != ':' {
            fail("expected ':' at \{pos} in JSON: \{input}")
          }
          pos += 1
          parse_value()
          if pos < len && chars[pos] == ',' {
            pos += 1
          } else if pos < len && chars[pos] == '}' {
            pos += 1
            return
          } else {
            fail("expected ',' or '}' at \{pos} in JSON: \{input}")
          }
        }
      }
      _ => parse_number()
    }
  }

  parse_value()
  if pos != len {
    fail("trailing characters at \{pos} in JSON: \{input}")
  }
}

///|
test "CompileLimits default values, equality, and JSON serialization" {
  let limits = @rq.CompileLimits::default()
  assert_eq(limits.parse, @syntax.ParseLimits::default())
  assert_eq(limits.max_call_depth, 32)
  assert_eq(limits.max_expansion_steps, 4096)
  assert_eq(limits.max_cte_count, 128)
  assert_eq(limits.max_output_bytes, 4_194_304)

  let expected_json = "{\"parse\":{\"max_source_bytes\":1048576,\"max_tokens\":100000,\"max_ast_nodes\":100000,\"max_parse_depth\":128},\"max_call_depth\":32,\"max_expansion_steps\":4096,\"max_cte_count\":128,\"max_output_bytes\":4194304}"
  let json = limits.to_json()
  assert_eq(json, expected_json)
  assert_valid_json(json)
  // Determinism check
  assert_eq(json, limits.to_json())

  let custom : @rq.CompileLimits = {
    ..limits,
    max_call_depth: 8,
    max_cte_count: 16,
  }
  assert_true(custom != limits)
  let custom_json = custom.to_json()
  assert_valid_json(custom_json)
  assert_true(custom_json.contains("\"max_call_depth\":8"))
  assert_true(custom_json.contains("\"max_cte_count\":16"))
}

///|
test "QueryDef::empty and enum helper string conversions" {
  let empty = @rq.QueryDef::empty()
  assert_eq(empty.version, None)
  assert_eq(empty.target, None)
  assert_eq(empty.other.length(), 0)

  assert_eq(@rq.UnaryOp::Neg.symbol(), "-")
  assert_eq(@rq.UnaryOp::Pos.symbol(), "+")
  assert_eq(@rq.UnaryOp::Not.symbol(), "!")

  assert_eq(@rq.SortDirection::Asc.as_str(), "asc")
  assert_eq(@rq.SortDirection::Desc.as_str(), "desc")

  assert_eq(@rq.JoinSide::Inner.as_str(), "inner")
  assert_eq(@rq.JoinSide::Left.as_str(), "left")
  assert_eq(@rq.JoinSide::Right.as_str(), "right")
  assert_eq(@rq.JoinSide::Full.as_str(), "full")

  assert_eq(@rq.SetOpKind::Append.as_str(), "append")
  assert_eq(@rq.SetOpKind::Remove.as_str(), "remove")
  assert_eq(@rq.SetOpKind::Intersect.as_str(), "intersect")

  assert_eq(@rq.WindowKind::Rows.as_str(), "rows")
  assert_eq(@rq.WindowKind::Range.as_str(), "range")

  assert_eq(@rq.ComputeKind::Derived.as_str(), "derived")
  assert_eq(@rq.ComputeKind::Aggregated.as_str(), "aggregated")
  assert_eq(@rq.ComputeKind::Windowed.as_str(), "windowed")
}

///|
test "Expr::to_json covers all ExprKind and syntax Literal variants" {
  let z = @syntax.Span::empty(0)
  let col0 = mk_expr(ColumnRef(0), 0, 1)
  assert_eq(
    col0.to_json(),
    "{\"kind\":\"column_ref\",\"id\":0,\"span\":{\"start\":0,\"end\":1}}",
  )
  assert_valid_json(col0.to_json())

  let literals : Array[(@syntax.Literal, String)] = [
    (Null, "\"literal_kind\":\"null\",\"value\":null"),
    (Bool(true), "\"literal_kind\":\"bool\",\"value\":true"),
    (Bool(false), "\"literal_kind\":\"bool\",\"value\":false"),
    (Int("42"), "\"literal_kind\":\"int\",\"value\":\"42\""),
    (Float("3.14"), "\"literal_kind\":\"float\",\"value\":\"3.14\""),
    (String("hello"), "\"literal_kind\":\"string\",\"value\":\"hello\""),
    (RawString("a\\b"), "\"literal_kind\":\"raw_string\",\"value\":\"a\\\\b\""),
    (Date("2026-12-04"), "\"literal_kind\":\"date\",\"value\":\"2026-12-04\""),
    (Time("08:30:00"), "\"literal_kind\":\"time\",\"value\":\"08:30:00\""),
    (
      Timestamp("2026-12-04T08:30:00Z"),
      "\"literal_kind\":\"timestamp\",\"value\":\"2026-12-04T08:30:00Z\"",
    ),
    (
      ValueAndUnit("3", "days"),
      "\"literal_kind\":\"interval\",\"value\":\"3\",\"unit\":\"days\"",
    ),
  ]
  for item in literals {
    let (lit, expected_fragment) = item
    let expr : @rq.Expr = { kind: Literal(lit), span: z, }
    let json = expr.to_json()
    assert_valid_json(json)
    assert_true(json.contains("\"kind\":\"literal\","))
    assert_true(json.contains(expected_fragment))
  }

  let unary_neg = mk_expr(Unary(Neg, col0), 1, 3)
  assert_eq(
    unary_neg.to_json(),
    "{\"kind\":\"unary\",\"op\":\"-\",\"expr\":{\"kind\":\"column_ref\",\"id\":0,\"span\":{\"start\":0,\"end\":1}},\"span\":{\"start\":1,\"end\":3}}",
  )
  assert_valid_json(unary_neg.to_json())
  let unary_pos = mk_expr(Unary(Pos, col0), 1, 3)
  assert_valid_json(unary_pos.to_json())
  assert_true(unary_pos.to_json().contains("\"op\":\"+\""))
  let unary_not = mk_expr(Unary(Not, col0), 1, 3)
  assert_valid_json(unary_not.to_json())
  assert_true(unary_not.to_json().contains("\"op\":\"!\""))

  let binary_expr = mk_expr(
    Binary(Add, col0, mk_expr(Literal(Int("1")), 4, 5)),
    0,
    5,
  )
  assert_valid_json(binary_expr.to_json())
  assert_true(
    binary_expr.to_json().contains("\"kind\":\"binary\",\"op\":\"+\""),
  )

  let call_expr = mk_expr(
    BuiltinCall("std.coalesce", [col0, mk_expr(Literal(Int("0")), 10, 11)]),
    0,
    12,
  )
  assert_valid_json(call_expr.to_json())
  assert_true(
    call_expr
    .to_json()
    .contains("\"kind\":\"builtin_call\",\"name\":\"std.coalesce\""),
  )

  let cast_expr = mk_expr(Cast(col0, "float"), 0, 10)
  assert_eq(
    cast_expr.to_json(),
    "{\"kind\":\"cast\",\"expr\":{\"kind\":\"column_ref\",\"id\":0,\"span\":{\"start\":0,\"end\":1}},\"ty\":\"float\",\"span\":{\"start\":0,\"end\":10}}",
  )
  assert_valid_json(cast_expr.to_json())

  let case_with_else = mk_expr(
    Case(
      [
        (mk_expr(Literal(Bool(true)), 1, 5), mk_expr(Literal(Int("1")), 9, 10)),
        (
          mk_expr(Literal(Bool(false)), 11, 16),
          mk_expr(Literal(Int("2")), 20, 21),
        ),
      ],
      Some(mk_expr(Literal(Int("0")), 23, 24)),
    ),
    0,
    25,
  )
  assert_valid_json(case_with_else.to_json())
  assert_true(
    case_with_else.to_json().contains("\"kind\":\"case\",\"branches\":["),
  )
  assert_true(
    case_with_else
    .to_json()
    .contains(
      "\"otherwise\":{\"kind\":\"literal\",\"literal_kind\":\"int\",\"value\":\"0\"",
    ),
  )

  let case_no_else = mk_expr(
    Case([(col0, mk_expr(Literal(Int("1")), 2, 3))], None),
    0,
    4,
  )
  assert_valid_json(case_no_else.to_json())
  assert_true(case_no_else.to_json().contains("\"otherwise\":null"))

  let sstr_expr = mk_expr(
    SString([Literal("COALESCE("), Expr(col0, None), Literal(", 0)")]),
    0,
    15,
  )
  assert_valid_json(sstr_expr.to_json())
  assert_true(sstr_expr.to_json().contains("\"kind\":\"s_string\",\"parts\":["))
  assert_true(sstr_expr.to_json().contains("\"format\":null"))

  let fstr_expr = mk_expr(
    FString([Literal("amt="), Expr(col0, Some(".2f")), Expr(col0, None)]),
    0,
    12,
  )
  assert_valid_json(fstr_expr.to_json())
  assert_true(fstr_expr.to_json().contains("\"kind\":\"f_string\",\"parts\":["))
  assert_true(fstr_expr.to_json().contains("\"format\":\".2f\""))

  let arr_expr = mk_expr(
    Array([mk_expr(Literal(Int("1")), 1, 2), mk_expr(Literal(Int("2")), 4, 5)]),
    0,
    6,
  )
  assert_valid_json(arr_expr.to_json())
  assert_true(arr_expr.to_json().contains("\"kind\":\"array\",\"items\":["))

  let range_both = mk_expr(
    Range(
      Some(mk_expr(Literal(Int("1")), 0, 1)),
      Some(mk_expr(Literal(Int("10")), 3, 5)),
    ),
    0,
    5,
  )
  assert_valid_json(range_both.to_json())
  assert_true(range_both.to_json().contains("\"kind\":\"range\",\"start\":{"))
  let range_left = mk_expr(
    Range(Some(mk_expr(Literal(Int("5")), 0, 1)), None),
    0,
    3,
  )
  assert_valid_json(range_left.to_json())
  assert_true(range_left.to_json().contains("\"end\":null"))
  let range_right = mk_expr(
    Range(None, Some(mk_expr(Literal(Int("5")), 2, 3))),
    0,
    3,
  )
  assert_valid_json(range_right.to_json())
  assert_true(range_right.to_json().contains("\"start\":null"))
  let range_open = mk_expr(Range(None, None), 0, 2)
  assert_eq(
    range_open.to_json(),
    "{\"kind\":\"range\",\"start\":null,\"end\":null,\"span\":{\"start\":0,\"end\":2}}",
  )
  assert_valid_json(range_open.to_json())

  let param_expr = mk_expr(Param("user_id"), 0, 8)
  assert_eq(
    param_expr.to_json(),
    "{\"kind\":\"param\",\"name\":\"user_id\",\"span\":{\"start\":0,\"end\":8}}",
  )
  assert_valid_json(param_expr.to_json())
}

///|
test "JSON escaping handles quotes, backslashes, control characters, and UTF-8" {
  let tricky = "a\"b\\c\nd\re\tf\bg\u{000C}h\u{0000}\u{0001}\u{001A}\u{001F}员工🚀"
  let expr = mk_expr(Literal(String(tricky)), 0, 1)
  let json = expr.to_json()
  assert_eq(
    json, "{\"kind\":\"literal\",\"literal_kind\":\"string\",\"value\":\"a\\\"b\\\\c\\nd\\re\\tf\\bg\\fh\\u0000\\u0001\\u001a\\u001f员工🚀\",\"span\":{\"start\":0,\"end\":1}}",
  )
  assert_valid_json(json)

  let param_injection = mk_expr(Param("x\"; DROP TABLE users;--"), 2, 25)
  let inj_json = param_injection.to_json()
  assert_valid_json(inj_json)
  assert_true(inj_json.contains("\"name\":\"x\\\"; DROP TABLE users;--\""))
}

///|
test "full RQ Query construction covering all transforms, relations, and column origins" {
  let s0 = @syntax.Span::new(0, 10)
  let s1 = @syntax.Span::new(11, 25)
  let s2 = @syntax.Span::new(26, 40)

  // Table 0: ExternRef (employees)
  let t0 : @rq.TableDecl = {
    id: 0,
    name: Some("employees"),
    relation: {
      kind: ExternRef(["public", "employees"]),
      columns: [
        Single(Some("id")),
        Single(Some("dept_id")),
        Single(Some("salary")),
        Wildcard,
      ],
      span: s0,
    },
    prefer_cte: false,
  }

  // Table 1: Literal inline table with multiple rows (bonuses)
  let t1 : @rq.TableDecl = {
    id: 1,
    name: Some("bonuses"),
    relation: {
      kind: Literal(["dept_id", "bonus"], [
        [mk_expr(Literal(Int("10")), 0, 2), mk_expr(Literal(Int("500")), 3, 6)],
        [
          mk_expr(Literal(Int("20")), 7, 9),
          mk_expr(Literal(Int("750")), 10, 13),
        ],
      ]),
      columns: [Single(Some("dept_id")), Single(Some("bonus"))],
      span: s1,
    },
    prefer_cte: true,
  }

  // Table 2: Anonymous SString relation (raw SQL source)
  let t2 : @rq.TableDecl = {
    id: 2,
    name: None,
    relation: {
      kind: SString([
        Literal("SELECT id, salary FROM extra WHERE flag = "),
        Expr(mk_expr(Param("flag"), 0, 5), None),
      ]),
      columns: [Single(Some("id")), Single(Some("salary"))],
      span: s1,
    },
    prefer_cte: true,
  }

  // Table 3: Loop recursive CTE
  let loop_initial : @rq.TableRef = {
    id: 10,
    source: 1,
    columns: [(Single(Some("dept_id")), 0), (Single(Some("bonus")), 1)],
    name: Some("init"),
  }
  let loop_self : @rq.TableRef = {
    id: 11,
    source: 3,
    columns: [(Single(Some("dept_id")), 9), (Single(Some("bonus")), 10)],
    name: Some("rec"),
  }
  let loop_step : Array[@rq.Transform] = [
    From(loop_self),
    Filter(
      mk_expr(
        Binary(
          Lt,
          mk_expr(ColumnRef(9), 0, 1),
          mk_expr(Literal(Int("5")), 2, 3),
        ),
        0,
        3,
      ),
    ),
    Select([9, 10]),
  ]
  let t3 : @rq.TableDecl = {
    id: 3,
    name: Some("rec_cte"),
    relation: {
      kind: Loop(loop_initial, loop_self, loop_step),
      columns: [Single(Some("dept_id")), Single(Some("bonus"))],
      span: s2,
    },
    prefer_cte: true,
  }

  // Self-join TableRefs pointing to t0 with distinct TableRef.id
  let ref_e1 : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [
      (Single(Some("id")), 0),
      (Single(Some("dept_id")), 1),
      (Single(Some("salary")), 2),
      (Wildcard, 3),
    ],
    name: Some("e1"),
  }
  let ref_e2 : @rq.TableRef = {
    id: 1,
    source: 0,
    columns: [(Single(Some("dept_id")), 4)],
    name: Some("e2"),
  }
  let ref_bottom : @rq.TableRef = {
    id: 2,
    source: 2,
    columns: [(Single(Some("id")), 11), (Single(Some("salary")), 12)],
    name: None,
  }

  let derived_expr = mk_expr(
    Binary(
      Mul,
      mk_expr(ColumnRef(2), 0, 6),
      mk_expr(Literal(Float("1.1")), 9, 12),
    ),
    0,
    12,
  )
  let agg_expr = mk_expr(
    BuiltinCall("std.sum", [mk_expr(ColumnRef(5), 0, 1)]),
    0,
    8,
  )
  let win_expr = mk_expr(BuiltinCall("std.row_number", []), 0, 10)
  let rolling_expr = mk_expr(
    BuiltinCall("std.sum", [mk_expr(ColumnRef(2), 0, 1)]),
    0,
    6,
  )
  let range_win_expr = mk_expr(
    BuiltinCall("std.average", [mk_expr(ColumnRef(2), 0, 1)]),
    0,
    10,
  )

  let comp_derived : @rq.Compute = {
    id: 5,
    expr: derived_expr,
    window: None,
    is_aggregation: false,
    name: Some("adjusted"),
    span: s1,
  }
  let comp_agg : @rq.Compute = {
    id: 6,
    expr: agg_expr,
    window: None,
    is_aggregation: true,
    name: Some("total_adjusted"),
    span: s1,
  }
  let comp_win_noframe : @rq.Compute = {
    id: 7,
    expr: win_expr,
    window: Some({
      frame: None,
      partition: [1],
      sort: [{ direction: Desc, column: 2, }],
    }),
    is_aggregation: false,
    name: Some("rn"),
    span: s2,
  }
  let comp_win_rows : @rq.Compute = {
    id: 8,
    expr: rolling_expr,
    window: Some({
      frame: Some({
        kind: Rows,
        start: Some(mk_expr(Literal(Int("-2")), 0, 2)),
        end: Some(mk_expr(Literal(Int("0")), 4, 5)),
      }),
      partition: [1],
      sort: [{ direction: Asc, column: 0, }],
    }),
    is_aggregation: false,
    name: None,
    span: s2,
  }
  let comp_win_range : @rq.Compute = {
    id: 15,
    expr: range_win_expr,
    window: Some({
      frame: Some({ kind: Range, start: None, end: None, }),
      partition: [],
      sort: [],
    }),
    is_aggregation: false,
    name: Some("running_avg"),
    span: s2,
  }

  let transforms : Array[@rq.Transform] = [
    From(ref_e1),
    Join(
      Left,
      ref_e2,
      mk_expr(
        Binary(Eq, mk_expr(ColumnRef(1), 0, 1), mk_expr(ColumnRef(4), 2, 3)),
        0,
        3,
      ),
      s1,
    ),
    Join(Inner, ref_e2, mk_expr(Literal(Bool(true)), 0, 4), s1),
    Join(Right, ref_e2, mk_expr(Literal(Bool(true)), 0, 4), s1),
    Join(Full, ref_e2, mk_expr(Literal(Bool(true)), 0, 4), s1),
    Filter(
      mk_expr(
        Binary(
          Gt,
          mk_expr(ColumnRef(2), 0, 1),
          mk_expr(Literal(Int("0")), 2, 3),
        ),
        0,
        3,
      ),
    ),
    Compute(comp_derived),
    Compute(comp_win_noframe),
    Compute(comp_win_rows),
    Compute(comp_win_range),
    Compute(comp_agg),
    Aggregate([1], [6]),
    Sort([{ direction: Desc, column: 6, }, { direction: Asc, column: 1, }]),
    Take({
      range_start: Some(mk_expr(Literal(Int("1")), 0, 1)),
      range_end: Some(mk_expr(Literal(Int("10")), 3, 5)),
      partition: [1],
      sort: [{ direction: Desc, column: 6, }],
    }),
    Take({ range_start: None, range_end: None, partition: [], sort: [], }),
    SetOp(Append, ref_bottom, [(13, 1, 11), (14, 6, 12)], s2),
    SetOp(Remove, ref_bottom, [(13, 1, 11), (14, 6, 12)], s2),
    SetOp(Intersect, ref_bottom, [(13, 1, 11), (14, 6, 12)], s2),
    Select([13, 14]),
  ]

  let columns : Array[@rq.ColumnMeta] = [
    { id: 0, name: Some("id"), origin: TableColumn(0, 0, "id"), span: s0, },
    {
      id: 1,
      name: Some("dept_id"),
      origin: TableColumn(0, 0, "dept_id"),
      span: s0,
    },
    {
      id: 2,
      name: Some("salary"),
      origin: TableColumn(0, 0, "salary"),
      span: s0,
    },
    { id: 3, name: None, origin: TableWildcard(0, 0), span: s0, },
    {
      id: 4,
      name: Some("dept_id"),
      origin: TableColumn(0, 1, "dept_id"),
      span: s1,
    },
    {
      id: 5,
      name: Some("adjusted"),
      origin: Computed(derived_expr, Derived),
      span: s1,
    },
    {
      id: 6,
      name: Some("total_adjusted"),
      origin: Computed(agg_expr, Aggregated),
      span: s1,
    },
    { id: 7, name: Some("rn"), origin: Computed(win_expr, Windowed), span: s2, },
    { id: 8, name: None, origin: Computed(rolling_expr, Windowed), span: s2, },
    { id: 9, name: Some("dept_id"), origin: LoopCol(0, 9), span: s2, },
    { id: 10, name: Some("bonus"), origin: LoopCol(1, 10), span: s2, },
    { id: 11, name: Some("id"), origin: TableColumn(2, 2, "id"), span: s1, },
    {
      id: 12,
      name: Some("salary"),
      origin: TableColumn(2, 2, "salary"),
      span: s1,
    },
    { id: 13, name: Some("dept_id"), origin: SetOp(Append, 1, 11), span: s2, },
    {
      id: 14,
      name: Some("total_adjusted"),
      origin: SetOp(Remove, 6, 12),
      span: s2,
    },
    {
      id: 15,
      name: Some("running_avg"),
      origin: Computed(range_win_expr, Windowed),
      span: s2,
    },
  ]

  let query : @rq.Query = {
    def: {
      version: Some("0.13"),
      target: Some("sql.postgres"),
      other: [("dialect_opt", "strict"), ("quote", "a\"b")],
    },
    tables: [t0, t1, t2, t3],
    columns,
    relation: {
      kind: Pipeline(transforms),
      columns: [Single(Some("dept_id")), Single(None)],
      span: s0.merge(s2),
    },
  }

  // Verify Query lookup helpers on canonical sequentially-indexed query
  assert_eq(query.table_decl(0), Some(t0))
  assert_eq(query.table_decl(3), Some(t3))
  assert_eq(query.table_decl(-1), None)
  assert_eq(query.table_decl(4), None)

  assert_eq(query.column_meta(0), Some(columns[0]))
  assert_eq(query.column_meta(15), Some(columns[15]))
  assert_eq(query.column_meta(-1), None)
  assert_eq(query.column_meta(16), None)

  let json = query.to_json()
  assert_valid_json(json)
  // Determinism check
  assert_eq(json, query.to_json())

  // Verify key structural fields across all variants
  assert_true(json.has_prefix("{\"kind\":\"query\",\"def\":"))
  assert_true(json.contains("\"version\":\"0.13\",\"target\":\"sql.postgres\""))
  assert_true(
    json.contains(
      "{\"key\":\"dialect_opt\",\"value\":\"strict\"},{\"key\":\"quote\",\"value\":\"a\\\"b\"}",
    ),
  )
  assert_true(
    json.contains("\"kind\":\"extern_ref\",\"path\":[\"public\",\"employees\"]"),
  )
  assert_true(
    json.contains(
      "\"kind\":\"literal\",\"column_names\":[\"dept_id\",\"bonus\"]",
    ),
  )
  assert_true(json.contains("\"kind\":\"s_string\",\"parts\":["))
  assert_true(json.contains("\"kind\":\"loop\",\"initial\":"))
  assert_true(json.contains("\"kind\":\"pipeline\",\"transforms\":["))
  assert_true(json.contains("\"kind\":\"from\",\"table\":"))
  assert_true(json.contains("\"kind\":\"join\",\"side\":\"left\""))
  assert_true(json.contains("\"kind\":\"join\",\"side\":\"inner\""))
  assert_true(json.contains("\"kind\":\"join\",\"side\":\"right\""))
  assert_true(json.contains("\"kind\":\"join\",\"side\":\"full\""))
  assert_true(json.contains("\"kind\":\"filter\",\"expr\":"))
  assert_true(json.contains("\"kind\":\"compute\",\"compute\":"))
  assert_true(json.contains("\"frame\":null"))
  assert_true(json.contains("\"frame\":{\"kind\":\"rows\""))
  assert_true(
    json.contains("\"frame\":{\"kind\":\"range\",\"start\":null,\"end\":null}"),
  )
  assert_true(
    json.contains("\"kind\":\"aggregate\",\"partition\":[1],\"compute\":[6]"),
  )
  assert_true(json.contains("\"kind\":\"sort\",\"columns\":["))
  assert_true(json.contains("\"kind\":\"take\",\"take\":"))
  assert_true(
    json.contains(
      "{\"range_start\":null,\"range_end\":null,\"partition\":[],\"sort\":[]}",
    ),
  )
  assert_true(
    json.contains("\"kind\":\"set_op\",\"op\":\"append\",\"bottom\":"),
  )
  assert_true(
    json.contains("\"kind\":\"set_op\",\"op\":\"remove\",\"bottom\":"),
  )
  assert_true(
    json.contains("\"kind\":\"set_op\",\"op\":\"intersect\",\"bottom\":"),
  )
  assert_true(json.contains("{\"out\":13,\"left\":1,\"right\":11}"))
  assert_true(json.contains("\"kind\":\"select\",\"columns\":[13,14]"))

  // Verify all 5 ColumnOrigin variants in JSON
  assert_true(
    json.contains(
      "\"kind\":\"table_column\",\"table_id\":0,\"table_ref_id\":1,\"column\":\"dept_id\"",
    ),
  )
  assert_true(
    json.contains(
      "\"kind\":\"table_wildcard\",\"table_id\":0,\"table_ref_id\":0",
    ),
  )
  assert_true(json.contains("\"compute_kind\":\"derived\""))
  assert_true(json.contains("\"compute_kind\":\"aggregated\""))
  assert_true(json.contains("\"compute_kind\":\"windowed\""))
  assert_true(json.contains("\"kind\":\"loop_col\",\"initial\":0,\"step\":9"))
  assert_true(
    json.contains(
      "\"kind\":\"set_op\",\"op\":\"append\",\"left\":1,\"right\":11",
    ),
  )
  assert_true(
    json.contains(
      "\"kind\":\"set_op\",\"op\":\"remove\",\"left\":6,\"right\":12",
    ),
  )
}

///|
test "Query::column_meta and Query::table_decl handle non-sequential IDs and empty queries" {
  let z = @syntax.Span::empty(0)
  let empty_query : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: { kind: Pipeline([]), columns: [], span: z, },
  }
  assert_eq(empty_query.column_meta(0), None)
  assert_eq(empty_query.table_decl(0), None)
  let empty_json = empty_query.to_json()
  assert_valid_json(empty_json)
  assert_eq(
    empty_json, "{\"kind\":\"query\",\"def\":{\"version\":null,\"target\":null,\"other\":[]},\"tables\":[],\"columns\":[],\"relation\":{\"kind\":\"pipeline\",\"transforms\":[],\"columns\":[],\"span\":{\"start\":0,\"end\":0}}}",
  )

  // Non-sequential IDs exercise the linear fallback path
  let t10 : @rq.TableDecl = {
    id: 10,
    name: Some("t10"),
    relation: { kind: ExternRef(["t10"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let t5 : @rq.TableDecl = {
    id: 5,
    name: Some("t5"),
    relation: { kind: ExternRef(["t5"]), columns: [Wildcard], span: z, },
    prefer_cte: true,
  }
  let c42 : @rq.ColumnMeta = {
    id: 42,
    name: Some("x"),
    origin: TableColumn(10, 0, "x"),
    span: z,
  }
  let c7 : @rq.ColumnMeta = {
    id: 7,
    name: None,
    origin: SetOp(Intersect, 1, 2),
    span: z,
  }
  let non_seq : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [t10, t5],
    columns: [c42, c7],
    relation: {
      kind: Pipeline([Select([42, 7])]),
      columns: [Single(Some("x")), Single(None)],
      span: z,
    },
  }
  assert_valid_json(non_seq.to_json())
  assert_eq(non_seq.table_decl(10), Some(t10))
  assert_eq(non_seq.table_decl(5), Some(t5))
  assert_eq(non_seq.table_decl(0), None)
  assert_eq(non_seq.table_decl(-5), None)
  assert_eq(non_seq.column_meta(42), Some(c42))
  assert_eq(non_seq.column_meta(7), Some(c7))
  assert_eq(non_seq.column_meta(0), None)
  assert_eq(non_seq.column_meta(-1), None)
}

///|
test "Batch 3 rq analysis: parse_read_file_sstring validation and redact_uri_credentials" {
  let z = @syntax.Span::new(2, 18)
  // Valid read_csv / read_json / read_parquet
  let csv_spec = @rq.parse_read_file_sstring([
    Expr(
      mk_expr(
        BuiltinCall("std.read_csv", [
          mk_expr(Literal(String("data/orders.csv")), 5, 17),
        ]),
        2,
        18,
      ),
      None,
    ),
  ])
  guard csv_spec is Some(cs) else { fail("expected valid read_csv spec") }
  assert_eq(cs.reader, "std.read_csv")
  assert_eq(cs.path, "data/orders.csv")
  assert_false(cs.has_explicit_opts)

  let pq_spec = @rq.parse_read_file_sstring([
    Expr(
      mk_expr(
        BuiltinCall("std.read_parquet", [
          mk_expr(Literal(String("s3://bucket/a.parquet")), 0, 10),
          mk_expr(Literal(Bool(true)), 0, 1),
          mk_expr(Literal(Bool(false)), 0, 1),
          mk_expr(Literal(Bool(true)), 0, 1),
          mk_expr(Literal(Bool(false)), 0, 1),
          mk_expr(Literal(Bool(true)), 0, 1),
        ]),
        2,
        18,
      ),
      None,
    ),
  ])
  guard pq_spec is Some(ps) else { fail("expected valid read_parquet spec") }
  assert_eq(ps.reader, "std.read_parquet")
  assert_true(ps.binary_as_string)
  assert_eq(ps.hive_partitioning, Some(true))
  assert_true(ps.has_explicit_opts)

  // Malformed or raw SQL SString parts MUST return None
  assert_eq(
    @rq.parse_read_file_sstring([Literal("SELECT * FROM raw_tbl")]),
    None,
  )
  assert_eq(
    @rq.parse_read_file_sstring([
      Expr(
        mk_expr(
          BuiltinCall("std.read_csv", [mk_expr(Literal(String("")), 0, 2)]),
          0,
          5,
        ),
        None,
      ),
    ]),
    None,
  )
  assert_eq(
    @rq.parse_read_file_sstring([
      Expr(
        mk_expr(
          BuiltinCall("std.read_csv", [
            mk_expr(Literal(String("a\u{0}b.csv")), 0, 5),
          ]),
          0,
          5,
        ),
        None,
      ),
    ]),
    None,
  )
  assert_eq(
    @rq.parse_read_file_sstring([
      Expr(
        mk_expr(
          BuiltinCall("std.read_csv", [mk_expr(Literal(String("a.csv")), 0, 5)]),
          0,
          5,
        ),
        Some("fmt"),
      ),
    ]),
    None,
  )
  // Inconsistent 6-arg read_parquet (explicit=false with non-default bool=true) rejected
  assert_eq(
    @rq.parse_read_file_sstring([
      Expr(
        mk_expr(
          BuiltinCall("std.read_parquet", [
            mk_expr(Literal(String("a.parquet")), 0, 5),
            mk_expr(Literal(Bool(true)), 0, 1),
            mk_expr(Literal(Bool(false)), 0, 1),
            mk_expr(Literal(Null), 0, 1),
            mk_expr(Literal(Bool(false)), 0, 1),
            mk_expr(Literal(Bool(false)), 0, 1),
          ]),
          0,
          5,
        ),
        None,
      ),
    ]),
    None,
  )

  // URI credential redaction
  assert_eq(
    @rq.redact_uri_credentials("data/sales.csv"),
    ("data/sales.csv", false),
  )
  assert_eq(
    @rq.redact_uri_credentials("https://alice:s3cr3t@example.com/a.csv"),
    ("https://***@example.com/a.csv", true),
  )
  assert_eq(
    @rq.redact_uri_credentials(
      "https://example.com/a.parquet?region=us&X-Amz-Signature=deadbeef&token=abc#frag",
    ),
    (
      "https://example.com/a.parquet?region=us&X-Amz-Signature=***&token=***#frag",
      true,
    ),
  )
  assert_eq(
    @rq.redact_uri_credentials("s3://my-bucket/prefix/data.parquet"),
    ("s3://my-bucket/prefix/data.parquet", false),
  )
  // Percent-encoded query param names and GCS/Azure signed URL params
  assert_eq(
    @rq.redact_uri_credentials(
      "https://example.test/a.csv?%61ccess_token=fixture&X-Goog-Signature=fixture&env=prod",
    ),
    (
      "https://example.test/a.csv?%61ccess_token=***&X-Goog-Signature=***&env=prod",
      true,
    ),
  )
  assert_eq(
    @rq.redact_uri_credentials(
      "https://example.test/b.parquet?%58-%47oog-%43redential=cred&sas_token=tok",
    ),
    (
      "https://example.test/b.parquet?%58-%47oog-%43redential=***&sas_token=***",
      true,
    ),
  )
  // Alibaba OSS V4 & Tencent COS signed URL parameters
  assert_eq(
    @rq.redact_uri_credentials(
      "https://example.test/c.csv?X-Oss-Credential=fixture&x-cos-security-token=fixture&q-ak=fixture&security-token=fixture&env=prod",
    ),
    (
      "https://example.test/c.csv?X-Oss-Credential=***&x-cos-security-token=***&q-ak=***&security-token=***&env=prod",
      true,
    ),
  )

  // Shared 4-radix overflow-checked constant integer evaluation
  assert_eq(@rq.parse_uint64_literal("1"), Some(1L))
  assert_eq(@rq.parse_uint64_literal("0x1"), Some(1L))
  assert_eq(@rq.parse_uint64_literal("0b1"), Some(1L))
  assert_eq(@rq.parse_uint64_literal("0o1"), Some(1L))
  assert_eq(@rq.parse_uint64_literal("0x1_0"), Some(16L))
  assert_eq(
    @rq.parse_uint64_literal("9223372036854775807"),
    Some(9223372036854775807L),
  )
  assert_eq(@rq.parse_uint64_literal("9223372036854775808"), None)
  assert_eq(@rq.eval_const_int64(mk_expr(Literal(Int("0x1")), 0, 3)), Some(1L))
  assert_eq(
    @rq.eval_const_int64(
      mk_expr(
        Unary(Neg, mk_expr(Literal(Int("9223372036854775808")), 1, 20)),
        0,
        20,
      ),
    ),
    Some(-9223372036854775808L),
  )

  // Unreachable dead TableDecl with read_csv is excluded by inspect_file_sources
  let live_tbl : @rq.TableDecl = {
    id: 0,
    name: Some("live_csv"),
    relation: {
      kind: SString([
        Expr(
          mk_expr(
            BuiltinCall("std.read_csv", [
              mk_expr(Literal(String("live.csv")), 0, 8),
            ]),
            0,
            8,
          ),
          None,
        ),
      ]),
      columns: [Wildcard],
      span: z,
    },
    prefer_cte: false,
  }
  let dead_tbl : @rq.TableDecl = {
    id: 1,
    name: Some("dead_csv"),
    relation: {
      kind: SString([
        Expr(
          mk_expr(
            BuiltinCall("std.read_csv", [
              mk_expr(Literal(String("dead.csv")), 0, 8),
            ]),
            0,
            8,
          ),
          None,
        ),
      ]),
      columns: [Wildcard],
      span: z,
    },
    prefer_cte: false,
  }
  let q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [live_tbl, dead_tbl],
    columns: [{ id: 0, name: None, origin: TableWildcard(0, 0), span: z, }],
    relation: {
      kind: Pipeline([
        From({ id: 0, source: 0, columns: [(Wildcard, 0)], name: None, }),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: z,
    },
  }
  let files = @rq.inspect_file_sources(q)
  assert_eq(files.length(), 1)
  assert_eq(files[0].0, Some(0))
  assert_eq(files[0].2.path, "live.csv")
}

///|
test "v0.3.1 M-2 & M-3 & Int64: URI credential redaction hardening, RQ budget guards, and 4-radix Int64::MIN" {
  // 1. All existing hyphenated cloud keys stay redacted after `-` -> `_` key normalization
  let cloud_uri = "https://example.test/data.parquet?X-Amz-Credential=S1&X-Amz-Signature=S2&X-Amz-Security-Token=S3&X-Goog-Credential=S4&X-Goog-Signature=S5&X-Oss-Credential=S6&X-Oss-Signature=S7&X-Oss-Security-Token=S8&X-Cos-Credential=S9&X-Cos-Signature=S10&X-Cos-Security-Token=S11&q-signature=S12&q-ak=S13&q-key-time=S14&security-token=S15&api-key=S16&Env=ProdCase"
  let (cloud_red, cloud_flag) = @rq.redact_uri_credentials(cloud_uri)
  assert_true(cloud_flag)
  for idx in 1..<=16 {
    assert_false(cloud_red.contains("=S\{idx}"))
  }
  // Non-sensitive values preserve original casing!
  assert_true(cloud_red.contains("Env=ProdCase"))

  // 2. Fragment secrets, SPA hash-route queries, semicolon delimiters, trailing delimiters, scheme-relative userinfo
  let bypass_cases : Array[(String, String)] = [
    ("https://host/a.csv#access_token=SECRET1", "SECRET1"),
    ("https://host/a.csv#route?access_token=SECRET2&env=Prod", "SECRET2"),
    ("https://host/a.csv?fmt=csv;token=SECRET3", "SECRET3"),
    ("https://host/a.csv?api-key=SECRET4&", "SECRET4"),
    ("//user:SECRET5@host/a.parquet", "SECRET5"),
    ("https://host/a.csv?%2561ccess_token=SECRET6", "SECRET6"),
    (
      "https://host/a.csv?redirect=https://u:SECRET7@inner.test/x?token=SECRET8",
      "SECRET7",
    ),
    (
      "https://host/a.csv?next=https%3A%2F%2Fu%3ASECRET9%40inner.test%2Fx", "SECRET9",
    ),
  ]
  for pair in bypass_cases {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  // Nested depth > 2 fails closed to `***`
  let deep_nested = "https://h0/a.csv?r1=https://h1/b?r2=https://h2/c?r3=https://u:DEEPSECRET@h3/d"
  let (deep_red, deep_flag) = @rq.redact_uri_credentials(deep_nested)
  assert_true(deep_flag)
  assert_false(deep_red.contains("DEEPSECRET"))
  // Local paths and Windows UNC paths are NOT falsely redacted
  assert_eq(
    @rq.redact_uri_credentials("\\\\fileserver\\share\\sales.csv"),
    ("\\\\fileserver\\share\\sales.csv", false),
  )
  assert_eq(
    @rq.redact_uri_credentials("C:/data/sales.csv"),
    ("C:/data/sales.csv", false),
  )

  // 3. Four-radix Int64::MIN / MAX / off-by-1 / underscores / uppercase / double-negation
  let z = @syntax.Span::empty(0)
  let neg_lit = fn(s : String) -> @rq.Expr {
    { kind: Unary(Neg, { kind: Literal(Int(s)), span: z, }), span: z, }
  }
  assert_eq(
    @rq.eval_const_int64(neg_lit("9223372036854775808")),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(neg_lit("0x8000_0000_0000_0000")),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(neg_lit("0X008000000000000000")),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(neg_lit("0o1000000000000000000000")),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(neg_lit("0O1000000000000000000000")),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(
      neg_lit(
        "0b1000000000000000000000000000000000000000000000000000000000000000",
      ),
    ),
    Some(-9223372036854775808L),
  )
  assert_eq(
    @rq.eval_const_int64(
      neg_lit(
        "0B1000000000000000000000000000000000000000000000000000000000000000",
      ),
    ),
    Some(-9223372036854775808L),
  )
  // Off-by-1 overflows return None
  assert_eq(@rq.eval_const_int64(neg_lit("9223372036854775809")), None)
  assert_eq(@rq.eval_const_int64(neg_lit("0x8000000000000001")), None)
  assert_eq(@rq.eval_const_int64(neg_lit("0o1000000000000000000001")), None)
  assert_eq(
    @rq.eval_const_int64(
      neg_lit(
        "0b1000000000000000000000000000000000000000000000000000000000000001",
      ),
    ),
    None,
  )
  // Negating Int64::MIN overflows back to None
  assert_eq(
    @rq.eval_const_int64({
      kind: Unary(Neg, neg_lit("9223372036854775808")),
      span: z,
    }),
    None,
  )

  // 4. M-3: Deep (>512) and wide (>500,000) hand-built RQ queries fail safe to empty arrays
  let mut deep_expr : @rq.Expr = { kind: Literal(Int("1")), span: z, }
  for _ in 0..<520 {
    deep_expr = { kind: Unary(Neg, deep_expr), span: z, }
  }
  let deep_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [
      { id: 0, name: Some("x"), origin: Computed(deep_expr, Derived), span: z, },
    ],
    relation: {
      kind: Pipeline([
        Compute({
          id: 0,
          expr: deep_expr,
          window: None,
          is_aggregation: false,
          name: Some("x"),
          span: z,
        }),
        Select([0]),
      ]),
      columns: [Single(Some("x"))],
      span: z,
    },
  }
  assert_eq(@rq.inspect_file_sources(deep_q).length(), 0)
  assert_eq(@rq.inspect_rank_execution_deps(deep_q).length(), 0)

  let wide_cids : Array[Int32] = Array::make(500_001, 0)
  let wide_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: { kind: Pipeline([Select(wide_cids)]), columns: [], span: z, },
  }
  assert_eq(@rq.inspect_file_sources(wide_q).length(), 0)
  assert_eq(@rq.inspect_rank_execution_deps(wide_q).length(), 0)

  // 5. Astra Stage 2 R1 Blocking #1 & #2: fragment `?`, nested `;`/`&` userinfo, and mixed-encoded nested URIs
  let extra_bypasses : Array[(String, String)] = [
    ("https://h/f#access_token=SECRET_F1&next=https://a/?x=1", "SECRET_F1"),
    ("https://h/f#token=SECRET_F2?x=1", "SECRET_F2"),
    ("https://h/f#foo=bar?token=SECRET_F3", "SECRET_F3"),
    ("https://h/f?url=https://user:pass;word@host/path", "pass;word"),
    ("https://h/f?url=https://user:p&w@host/path", "p&w"),
    ("https://h/f?url=https://host/path%3Ftoken%3DSECRET_E1", "SECRET_E1"),
    (
      "https://h/f?url=https%3A%2F%2Fhost%2Fpath%253Ftoken%253DSECRET_E2", "SECRET_E2",
    ),
  ]
  for pair in extra_bypasses {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  // Benign controls remain untouched with credentials_redacted = false
  assert_eq(
    @rq.redact_uri_credentials("https://h/f#route?env=prod"),
    ("https://h/f#route?env=prod", false),
  )
  assert_eq(
    @rq.redact_uri_credentials("https://h/f#route/subpath"),
    ("https://h/f#route/subpath", false),
  )
  assert_eq(
    @rq.redact_uri_credentials("https://h/f?url=https://host/a%20b?env=prod"),
    ("https://h/f?url=https://host/a%20b?env=prod", false),
  )
  assert_eq(
    @rq.redact_uri_credentials(
      "https://h/f?url=https://a.com:443&email=bob@example.com",
    ),
    ("https://h/f?url=https://a.com:443&email=bob@example.com", false),
  )

  // 6. Astra Stage 2 R1 Blocking #3: 16,000-table shallow From+Select chain (wildcard + single)
  //    runs iteratively without stack overflow or quadratic hang
  let chain_n : Int32 = 16000
  let chain_tables : Array[@rq.TableDecl] = [
    {
      id: 0,
      name: Some("base"),
      relation: {
        kind: ExternRef(["base"]),
        columns: [Wildcard, Single(Some("x"))],
        span: z,
      },
      prefer_cte: false,
    },
  ]
  let chain_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
    { id: 1, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
  ]
  for i in 1..<chain_n {
    let wc_cid = i * 2
    let s_cid = i * 2 + 1
    chain_cols.push({
      id: wc_cid,
      name: None,
      origin: TableWildcard(i - 1, i),
      span: z,
    })
    chain_cols.push({
      id: s_cid,
      name: Some("x"),
      origin: TableColumn(i - 1, i, "x"),
      span: z,
    })
    chain_tables.push({
      id: i,
      name: Some("t_\{i}"),
      relation: {
        kind: Pipeline([
          From({
            id: i,
            source: i - 1,
            columns: [(Wildcard, wc_cid), (Single(Some("x")), s_cid)],
            name: None,
          }),
          Select([wc_cid, s_cid]),
        ]),
        columns: [Wildcard, Single(Some("x"))],
        span: z,
      },
      prefer_cte: false,
    })
  }
  let top_wc = chain_n * 2
  let top_s = chain_n * 2 + 1
  chain_cols.push({
    id: top_wc,
    name: None,
    origin: TableWildcard(chain_n - 1, chain_n),
    span: z,
  })
  chain_cols.push({
    id: top_s,
    name: Some("x"),
    origin: TableColumn(chain_n - 1, chain_n, "x"),
    span: z,
  })
  let chain_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: chain_tables,
    columns: chain_cols,
    relation: {
      kind: Pipeline([
        From({
          id: chain_n,
          source: chain_n - 1,
          columns: [(Wildcard, top_wc), (Single(Some("x")), top_s)],
          name: None,
        }),
        Select([top_wc, top_s]),
      ]),
      columns: [Wildcard, Single(Some("x"))],
      span: z,
    },
  }
  assert_eq(@rq.inspect_file_sources(chain_q).length(), 0)
  assert_eq(@rq.inspect_rank_execution_deps(chain_q).length(), 0)

  // 7. Astra Stage 2 R2 Blocking #1, #2, #3.1:
  //    5x/6x/10x full-URI encoding, 5x encoded sensitive keys, numeric-password & mixed-encoded
  //    authority separators, 10-deep non-URI `?k=v` depth cap, and benign controls.
  let hex_digit = fn(v : Int32) -> Char {
    if v < 10 {
      ('0'.to_int() + v).unsafe_to_char()
    } else {
      ('A'.to_int() + v - 10).unsafe_to_char()
    }
  }
  let encode_uri_component = fn(s : String) -> String {
    let sb = StringBuilder()
    for ch in s {
      let c = ch.to_int()
      let unreserved = (c >= 65 && c <= 90) ||
        (c >= 97 && c <= 122) ||
        (c >= 48 && c <= 57) ||
        ch == '-' ||
        ch == '_' ||
        ch == '.' ||
        ch == '~'
      if unreserved {
        sb.write_char(ch)
      } else {
        sb.write_char('%')
        sb.write_char(hex_digit((c >> 4) & 0xF))
        sb.write_char(hex_digit(c & 0xF))
      }
    }
    sb.to_string()
  }
  let mut enc_uri = "https://a/?token=FULL_SECRET"
  for rounds in 1..<=10 {
    enc_uri = encode_uri_component(enc_uri)
    if rounds == 1 ||
      rounds == 2 ||
      rounds == 4 ||
      rounds == 5 ||
      rounds == 6 ||
      rounds == 10 {
      let full_url = "https://h/f?next=" + enc_uri
      let (red, flag) = @rq.redact_uri_credentials(full_url)
      assert_true(flag)
      assert_eq(red, "https://h/f?next=***")
      assert_false(red.contains("FULL_SECRET"))
    }
  }
  // 4x and 5x encoded sensitive keys + `%09` tab-prefixed key
  for
    raw_key_url in [
      "https://h/f?%25252574oken=KEY_SECRET4", "https://h/f?%2525252574oken=KEY_SECRET5",
      "https://h/f?%09token=TAB_SECRET",
    ] {
    let (red, flag) = @rq.redact_uri_credentials(raw_key_url)
    assert_true(flag)
    assert_false(red.contains("SECRET"))
  }
  // Authority separator bridging & mixed-encoding attacks + route `?` + bare URI/encoded params
  let r2_attacks : Array[(String, String)] = [
    ("https://h/f?next=https://u:123;x=SECRET_A1@host/path", "SECRET_A1"),
    (
      "https://h/f?next=https%3A%2F%2Fuser%3ASECRET_A2;word%40host%2Fpath", "SECRET_A2",
    ),
    ("https://h/f?next=https://u:123&x=SECRET_A3@host/path", "SECRET_A3"),
    ("https://h/f?next=https://a.com:123&x=SECRET_A4@host/path", "SECRET_A4"),
    ("https://h/f?next=https://a.com:123;x=SECRET_A5@host.com", "SECRET_A5"),
    ("https://h/f?next=https://a.com:99999&x=SECRET_A6@host.com", "SECRET_A6"),
    ("https://h/f?next=https://a.com:123&x=SECRET_A7@host:5432", "SECRET_A7"),
    (
      "https://h/f?next=https%253A%252F%252Fuser%253ASECRET_A8;word%2540host%252Fpath",
      "SECRET_A8",
    ),
    ("https://h/f?next=//u:123;x=SECRET_A9@host/path", "SECRET_A9"),
    ("https://h/f?route?token=SECRET_A10", "SECRET_A10"),
    ("https://h/f?token%3DSECRET_A11", "SECRET_A11"),
    ("https://h/f?https://user:SECRET_A12@host/path", "SECRET_A12"),
    (
      "https://h/f?next=x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?token=SECRET_A13",
      "SECRET_A13",
    ),
  ]
  for pair in r2_attacks {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  // 10-deep non-URI `?k=v` stops at depth 2 and fails closed
  let (d10_red, d10_flag) = @rq.redact_uri_credentials(
    "https://h/f?next=x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?x=r?token=SECRET_D10",
  )
  assert_true(d10_flag)
  assert_eq(d10_red, "https://h/f?next=x=r?x=r?x=***")

  // Benign controls MUST remain completely untouched (`credentials_redacted == false`)
  for
    benign in [
      "https://h/f?url=https://a.com:443&email=bob@example.com", "https://h/f?url=https://a.com&email=bob@example.com",
      "https://h/f?url=https://a.com:443&env=prod&email=bob@example.com", "https://h/f?url=https%3A%2F%2Fa.com%3A443&email=bob%40example.com",
      "https://h/f?url=https://host/a%20b?env=prod", "https://h/f?filter=a%3D1&env=prod",
      "https://h/f?route?env=prod", "https://h/f#foo=bar?env=prod",
    ] {
    assert_eq(@rq.redact_uri_credentials(benign), (benign, false))
  }

  // 8. Astra Stage 2 R3 Blocking #1, #2, #3:
  //    #1: Sensitive params containing `@` after a nested URI must NEVER leak prefix or suffix
  let r3_sens_at : Array[(String, String, String)] = [
    (
      "https://h/f?url=https://a.com&token=HEAD1@SECRET1/path", "HEAD1", "SECRET1",
    ),
    ("https://h/f?url=https://a.com&token=HEAD2@SECRET2", "HEAD2", "SECRET2"),
    (
      "https://h/f?url=https://a.com&access_token=HEAD3@SECRET3/p", "HEAD3", "SECRET3",
    ),
    (
      "https://h/f?url=https://a.com&password=HEAD4@SECRET4/p", "HEAD4", "SECRET4",
    ),
    (
      "https://h/f?url=https://a.com&%74oken=HEAD5%40SECRET5/p", "HEAD5", "SECRET5",
    ),
    (
      "https://h/f?url=https://u:PASS6&token=HEAD6@SECRET6/path", "PASS6", "SECRET6",
    ),
    (
      "https://h/f?url=https://a.com:12345&token=HEAD7@SECRET7/path", "12345", "SECRET7",
    ),
    (
      "https://h/f?url=https://a.com;token=HEAD8@SECRET8/path", "HEAD8", "SECRET8",
    ),
  ]
  for item in r3_sens_at {
    let (raw, s1, s2) = item
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(s1))
    assert_false(red.contains(s2))
  }
  assert_eq(
    @rq.redact_uri_credentials(
      "https://h/f?url=https://a.com&token=abc@SECRET/path",
    ),
    ("https://h/f?url=https://a.com&token=***", true),
  )

  //    #2: Encoded structural chars (`%2F`, `%3F`, `%23` and double-encoded) inside userinfo
  let r3_enc_struct : Array[(String, String)] = [
    ("https://h/f?next=https://u:SECRET_S1;w%2Fx@host/p", "SECRET_S1"),
    ("https://h/f?next=https://u:SECRET_S2;w%3Fx@host/p", "SECRET_S2"),
    ("https://h/f?next=https://u:SECRET_S3;w%23x@host/p", "SECRET_S3"),
    ("https://h/f?next=https://u:SECRET_S4;w%252Fx@host/p", "SECRET_S4"),
    ("https://h/f?next=https://u:SECRET_S5;w%253Fx@host/p", "SECRET_S5"),
    ("https://h/f?next=https://u:SECRET_S6;w%2523x@host/p", "SECRET_S6"),
    (
      "https://h/f?next=https%3A%2F%2Fu%3ASECRET_S7;w%252Fx%40host%2Fp", "SECRET_S7",
    ),
    (
      "https://h/f?next=https%3A%2F%2Fu%3ASECRET_S8;w%253Fx%40host%2Fp", "SECRET_S8",
    ),
    (
      "https://h/f?next=https%3A%2F%2Fu%3ASECRET_S9;w%2523x%40host%2Fp", "SECRET_S9",
    ),
  ]
  for pair in r3_enc_struct {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }

  //    #3: Bare URI segments carrying `?x=1`, `;word@host`, `#frag`, or percent-encoding
  let r3_bare_uris : Array[(String, String)] = [
    ("https://h/f?https://user:SECRET_B1@host/path?x=1", "SECRET_B1"),
    ("https://h/f?https://user:SECRET_B2;word@host/path", "SECRET_B2"),
    (
      "https://h/f?https://user:SECRET_B3;word@host/path?token=SECRET_B3T", "SECRET_B3",
    ),
    ("https://h/f?https://user:SECRET_B4=1@host/path", "SECRET_B4"),
    (
      "https://h/f?https%3A%2F%2Fuser%3ASECRET_B5%40host%2Fpath?x=1", "SECRET_B5",
    ),
    (
      "https://h/f?https%3A%2F%2Fuser%3ASECRET_B6;word%40host%2Fpath", "SECRET_B6",
    ),
    ("https://h/f#https://user:SECRET_B7@host/path?x=1", "SECRET_B7"),
    (
      "https://h/f#https%3A%2F%2Fuser%3ASECRET_B8%40host%2Fpath?x=1", "SECRET_B8",
    ),
    (
      "https://h/f?https://user:SECRET_B9@host/path#token=SECRET_B9T", "SECRET_B9",
    ),
  ]
  for pair in r3_bare_uris {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  let (b3_red, b3_flag) = @rq.redact_uri_credentials(
    "https://h/f?https://user:SECRET_B3;word@host/path?token=SECRET_B3T",
  )
  assert_true(b3_flag)
  assert_false(b3_red.contains("SECRET_B3"))
  assert_false(b3_red.contains("SECRET_B3T"))
  let (b9_red, b9_flag) = @rq.redact_uri_credentials(
    "https://h/f?https://user:SECRET_B9@host/path#token=SECRET_B9T",
  )
  assert_true(b9_flag)
  assert_false(b9_red.contains("SECRET_B9"))
  assert_false(b9_red.contains("SECRET_B9T"))

  // 9. Astra Stage 2 R4 Blocking: mixed encoded/unencoded `?`, `=`, `&`, `#` parameter
  //    classification monotonicity (appending `?env=prod` or changing delimiter encoding
  //    must never re-expose an already detectable credential) + benign controls
  let r4_mixed : Array[(String, String)] = [
    ("https://h/f#token%3DSECRET_M1?env=prod", "SECRET_M1"),
    ("https://h/f?token%3DSECRET_M2?env=prod", "SECRET_M2"),
    ("https://h/f?route%3Ftoken=SECRET_M3", "SECRET_M3"),
    ("https://h/f#route%3Ftoken=SECRET_M4", "SECRET_M4"),
    ("https://h/f#route%3Ftoken%3DSECRET_M5?env=prod", "SECRET_M5"),
    ("https://h/f?token%253DSECRET_M6?env=prod", "SECRET_M6"),
    ("https://h/f?route%253Ftoken=SECRET_M7", "SECRET_M7"),
    ("https://h/f?a%26token=SECRET_M8", "SECRET_M8"),
    ("https://h/f?route%23token=SECRET_M9", "SECRET_M9"),
    ("https://h/f?foo=bar%23token%3DSECRET_M10", "SECRET_M10"),
    ("https://h/f#route#token=SECRET_M11", "SECRET_M11"),
    ("https://h/f?x=1%26token=SECRET_M12", "SECRET_M12"),
  ]
  for pair in r4_mixed {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  for
    benign_r4 in [
      "https://h/f#route?env=prod", "https://h/f#route/subpath", "https://h/f#route%20a?env=prod",
      "https://h/f?filter=a%3D1", "https://h/f?name=a%20b", "https://h/f?color=%23ff00aa",
      "https://h/f?route%3Fenv=prod", "https://h/f?%78=1&env=prod", "https://h/f?url=https://a.com:443&email=bob@example.com",
    ] {
    assert_eq(@rq.redact_uri_credentials(benign_r4), (benign_r4, false))
  }

  // 10. Astra Stage 2 R5 Blocking: RFC 3986 scheme tightening + complementary URI/param
  //     checks — sensitive params whose value is a URL MUST stay redacted consistently
  //     under both plain and encoded separators, while benign non-sensitive URL params stay untouched.
  let r5_sens_url_vals : Array[(String, String)] = [
    ("https://h/f?token=https://secret1.example/p", "secret1.example"),
    ("https://h/f?token%3Dhttps://secret2.example/p", "secret2.example"),
    ("https://h/f?token%3Dhttps%3A%2F%2Fsecret3.example%2Fp", "secret3.example"),
    ("https://h/f#token%3Dhttps://secret4.example/p", "secret4.example"),
    (
      "https://h/f#token%3Dhttps://secret5.example/p?env=prod", "secret5.example",
    ),
    ("https://h/f?route%3Ftoken=https://secret6.example/p", "secret6.example"),
    ("https://h/f#route%3Ftoken=https://secret7.example/p", "secret7.example"),
    ("https://h/f?a%26token=https://secret8.example/p", "secret8.example"),
    ("https://h/f?a%3Btoken=https://secret9.example/p", "secret9.example"),
    ("https://h/f?route%23token=https://secret10.example/p", "secret10.example"),
    (
      "https://h/f?next=https://host/p%26token=https://secret11.example/p", "secret11.example",
    ),
    ("https://h/f?token%253Dhttps://secret12.example/p", "secret12.example"),
  ]
  for pair in r5_sens_url_vals {
    let (raw, secret) = pair
    let (red, flag) = @rq.redact_uri_credentials(raw)
    assert_true(flag)
    assert_false(red.contains(secret))
  }
  // Benign non-sensitive URL values remain unredacted under both plain and encoded separators
  for
    benign_r5 in [
      "https://h/f?url=https://public.example/p", "https://h/f?url=https%3A%2F%2Fpublic.example%2Fp",
      "https://h/f?url%3Dhttps://public.example/p", "https://h/f?route%3Furl=https://public.example/p",
      "https://h/f?url=https://host/a=b%20c?env=prod",
    ] {
    assert_eq(@rq.redact_uri_credentials(benign_r5), (benign_r5, false))
  }
}
