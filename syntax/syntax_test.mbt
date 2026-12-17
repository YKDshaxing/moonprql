///|
fn assert_ok_parse(source : String) -> @syntax.Program raise {
  match @syntax.parse(source) {
    Ok(p) => p
    Err(e) => fail("expected parse success, got error:\n" + e.render(source))
  }
}

///|
fn assert_err_code(
  source : String,
  expected : @syntax.SyntaxErrorCode,
) -> @syntax.SyntaxError raise {
  match @syntax.parse(source) {
    Ok(_) => fail("expected parse failure \{expected.as_str()} for:\n" + source)
    Err(e) => {
      assert_eq(e.code, expected)
      e
    }
  }
}

///|
fn strip_span_expr(expr : @syntax.Expr) -> @syntax.Expr {
  let zero = @syntax.Span::empty(0)
  let kind : @syntax.ExprKind = match expr.kind {
    Ident(p) => Ident(p)
    Literal(l) => Literal(l)
    Param(p) => Param(p)
    FString(items) => FString(items.map(strip_span_interp))
    SString(items) => SString(items.map(strip_span_interp))
    Unary(op, inner) => Unary(op, strip_span_expr(inner))
    Binary(op, l, r) => Binary(op, strip_span_expr(l), strip_span_expr(r))
    Range(a, b) => Range(a.map(strip_span_expr), b.map(strip_span_expr))
    Tuple(items) => Tuple(items.map(strip_span_expr))
    Array(items) => Array(items.map(strip_span_expr))
    Assign(n, v) => Assign(n, strip_span_expr(v))
    FuncCall(c, args, nargs) =>
      FuncCall(
        strip_span_expr(c),
        args.map(strip_span_expr),
        nargs.map(fn(a) {
          { name: a.name, value: strip_span_expr(a.value), span: zero, }
        }),
      )
    Func(pp, np, rt, body) =>
      Func(
        pp.map(strip_span_param),
        np.map(strip_span_param),
        rt,
        strip_span_expr(body),
      )
    Pipeline(stages) => Pipeline(stages.map(strip_span_expr))
    Case(branches) =>
      Case(
        branches.map(fn(b) {
          {
            condition: strip_span_expr(b.condition),
            value: strip_span_expr(b.value),
            span: zero,
          }
        }),
      )
    Paren(inner) => Paren(strip_span_expr(inner))
  }
  { kind, span: zero, }
}

///|
fn strip_span_interp(item : @syntax.InterpolateItem) -> @syntax.InterpolateItem {
  match item {
    Literal(s) => Literal(s)
    Expr(e, f) => Expr(strip_span_expr(e), f)
  }
}

///|
fn strip_span_param(p : @syntax.FuncParam) -> @syntax.FuncParam {
  {
    name: p.name,
    ty: p.ty,
    default_value: p.default_value.map(strip_span_expr),
    span: @syntax.Span::empty(0),
  }
}

///|
fn strip_span_type_expr(ty : @syntax.TypeExpr) -> @syntax.TypeExpr {
  let zero = @syntax.Span::empty(0)
  let kind : @syntax.TypeExprKind = match ty.kind {
    Named(parts) => Named(parts)
    Tuple(fields) =>
      Tuple(
        fields.map(fn(f) {
          match f {
            Single(n, t) =>
              @syntax.TypeTupleField::Single(n, strip_span_type_expr(t))
            Wildcard => Wildcard
          }
        }),
      )
    Array(elem) => Array(elem.map(strip_span_type_expr))
    Func(params, ret) =>
      Func(
        params.map(fn(ps) { ps.map(strip_span_type_expr) }),
        ret.map(strip_span_type_expr),
      )
  }
  { kind, span: zero, }
}

///|
fn strip_span_stmt(stmt : @syntax.Stmt) -> @syntax.Stmt {
  let zero = @syntax.Span::empty(0)
  let anns : Array[@syntax.Annotation] = stmt.annotations.map(fn(a) {
    @syntax.Annotation::{ expr: strip_span_expr(a.expr), span: zero, }
  })
  let kind : @syntax.StmtKind = match stmt.kind {
    PrqlHeader(args) =>
      PrqlHeader(
        args.map(fn(a) {
          { name: a.name, value: strip_span_expr(a.value), span: zero, }
        }),
      )
    VarDef(n, v, k) => VarDef(n, strip_span_expr(v), k)
    ModuleDef(n, body) => ModuleDef(n, body.map(strip_span_stmt))
    TypeDef(n, ty) => TypeDef(n, strip_span_type_expr(ty))
    Import(a, p) => Import(a, p)
    Query(e) => Query(strip_span_expr(e))
  }
  { kind, annotations: anns, span: zero, }
}

///|
fn assert_fmt_idempotent_and_roundtrip(source : String) -> String raise {
  let ast0 = assert_ok_parse(source)
  let formatted1 = match @syntax.format(source) {
    Ok(s) => s
    Err(e) => fail("first format failed:\n" + e.render(source))
  }
  let formatted2 = match @syntax.format(formatted1) {
    Ok(s) => s
    Err(e) => fail("second format failed:\n" + e.render(formatted1))
  }
  assert_eq(formatted1, formatted2)
  let ast1 = assert_ok_parse(formatted1)
  assert_eq(ast0.stmts.map(strip_span_stmt), ast1.stmts.map(strip_span_stmt))
  formatted1
}

///|
test "lex and parse all literal kinds" {
  let src =
    #|from t
    #|derive {
    #|  a = 42,
    #|  b = 1_000_000,
    #|  c = 0xFF_01,
    #|  d = 0b1010_0101,
    #|  e = 0o755,
    #|  f = 3.14,
    #|  g = 1e6,
    #|  h = 2.5e-3,
    #|  i = true,
    #|  j = false,
    #|  k = null,
    #|  l = "hello\n\t\"world\"\u{4E2D}",
    #|  m = 'single',
    #|  n = "",
    #|  o = """multi "quote" text""",
    #|  p = r"raw\nstring",
    #|  q = @2026-12-01,
    #|  r = @08:30:00,
    #|  s = @2026-12-01T08:30:00.123+08:00,
    #|  t1 = 3days,
    #|  t2 = 2hours,
    #|  t3 = 1weeks,
    #|  t4 = 6months,
    #|  t5 = 1years,
    #|  t6 = 500milliseconds,
    #|  t7 = 100microseconds,
    #|  t8 = 1day,
    #|}
  let prog = assert_ok_parse(src)
  assert_eq(prog.stmts.length(), 1)
  guard prog.stmts[0].kind is Query({ kind: Pipeline(stages), .. }) else {
    fail("expected pipeline")
  }
  assert_eq(stages.length(), 2)
  guard stages[1].kind is FuncCall(_, args, _) else { fail("expected derive") }
  guard args[0].kind is Tuple(items) else { fail("expected tuple") }
  assert_eq(items.length(), 27)
  // Verify decoded string with unicode escape `\u{4E2D}` => '中'
  guard items[11].kind is Assign("l", { kind: Literal(String(decoded)), .. }) else {
    fail("expected string literal for l")
  }
  assert_eq(decoded, "hello\n\t\"world\"中")
  // Verify raw string preserves backslash
  guard items[15].kind is Assign("p", { kind: Literal(RawString(raw)), .. }) else {
    fail("expected raw string for p")
  }
  assert_eq(raw, "raw\\nstring")
  // Verify temporal literals
  guard items[16].kind is Assign("q", { kind: Literal(Date("2026-12-01")), .. }) else {
    fail("expected date literal")
  }
  guard items[17].kind is Assign("r", { kind: Literal(Time("08:30:00")), .. }) else {
    fail("expected time literal")
  }
  guard items[18].kind
    is Assign(
      "s",
      { kind: Literal(Timestamp("2026-12-01T08:30:00.123+08:00")), .. },
    ) else {
    fail("expected timestamp literal")
  }
  guard items[19].kind
    is Assign("t1", { kind: Literal(ValueAndUnit("3", "days")), .. }) else {
    fail("expected interval 3days")
  }
  let _ = assert_fmt_idempotent_and_roundtrip(src)
}

///|
test "parse f-strings and s-strings with escapes and format specs" {
  let src =
    #|from employees
    #|derive {
    #|  full_name = f"{first_name} {last_name}",
    #|  tagged = f"literal {{braces}} {amount:.2f}",
    #|  coalesced = s"COALESCE({bonus}, 0)",
    #|  bucket = s"DATE_TRUNC('month', {created_at})",
    #|  raw_sql = s"""SELECT * FROM "users" WHERE id = {target_id}""",
    #|}
  let prog = assert_ok_parse(src)
  guard prog.stmts[0].kind is Query({ kind: Pipeline(stages), .. }) else {
    fail("expected pipeline")
  }
  guard stages[1].kind is FuncCall(_, args, _) else { fail("expected derive") }
  guard args[0].kind is Tuple(items) else { fail("expected tuple") }
  guard items[0].kind is Assign("full_name", { kind: FString(f_items), .. }) else {
    fail("expected f-string")
  }
  assert_eq(f_items.length(), 3)
  guard items[1].kind is Assign("tagged", { kind: FString(t_items), .. }) else {
    fail("expected f-string with format")
  }
  guard t_items[0] is Literal("literal {braces} ") else {
    fail("expected escaped braces literal")
  }
  guard t_items[1] is Expr({ kind: Ident(["amount"]), .. }, Some(".2f")) else {
    fail("expected format spec .2f")
  }
  guard items[2].kind is Assign("coalesced", { kind: SString(s_items), .. }) else {
    fail("expected s-string")
  }
  assert_eq(s_items.length(), 3)
  let _ = assert_fmt_idempotent_and_roundtrip(src)
}

///|
test "operator precedence matches PRQL 0.13 specification" {
  // Precedence low -> high: || < && < ?? < ==/!=/>/</in < +/- < *///% < ** < .. < unary < .
  let prog = assert_ok_parse("a || b && c ?? d == e + f * g ** h ** i")
  guard prog.stmts[0].kind is Query(expr) else { fail("expected query") }
  guard expr.kind is Binary(Or, { kind: Ident(["a"]), .. }, rhs_or) else {
    fail("expected top-level ||")
  }
  guard rhs_or.kind is Binary(And, { kind: Ident(["b"]), .. }, rhs_and) else {
    fail("expected && under ||")
  }
  guard rhs_and.kind is Binary(Coalesce, { kind: Ident(["c"]), .. }, rhs_coal) else {
    fail("expected ?? under &&")
  }
  guard rhs_coal.kind is Binary(Eq, { kind: Ident(["d"]), .. }, rhs_eq) else {
    fail("expected == under ??")
  }
  guard rhs_eq.kind is Binary(Add, { kind: Ident(["e"]), .. }, rhs_add) else {
    fail("expected + under ==")
  }
  guard rhs_add.kind is Binary(Mul, { kind: Ident(["f"]), .. }, rhs_mul) else {
    fail("expected * under +")
  }
  // Right-associative **: g ** (h ** i)
  guard rhs_mul.kind
    is Binary(
      Pow,
      { kind: Ident(["g"]), .. },
      {
        kind: Binary(
          Pow,
          { kind: Ident(["h"]), .. },
          { kind: Ident(["i"]), .. },
        ),
        ..
      },
    ) else {
    fail("expected right-associative **")
  }
  // Left-associative subtraction and integer division/mod
  let prog2 = assert_ok_parse("10 - 3 - 2")
  guard prog2.stmts[0].kind
    is Query(
      {
        kind: Binary(
          Sub,
          { kind: Binary(Sub, _, _), .. },
          { kind: Literal(Int("2")), .. },
        ),
        ..
      },
    ) else {
    fail("expected left-associative subtraction")
  }
  let prog3 = assert_ok_parse("2 ** -1")
  guard prog3.stmts[0].kind
    is Query(
      {
        kind: Binary(
          Pow,
          { kind: Literal(Int("2")), .. },
          { kind: Unary(Neg, { kind: Literal(Int("1")), .. }), .. },
        ),
        ..
      },
    ) else {
    fail("expected 2 ** (-1)")
  }
}

///|
test "disambiguate unary call args, binary subtraction, ranges, and wildcards" {
  // sort -salary => FuncCall(sort, [Unary(Neg, salary)])
  let p1 = assert_ok_parse("from employees | sort -salary | take -5")
  guard p1.stmts[0].kind is Query({ kind: Pipeline(st1), .. }) else {
    fail("expected pipeline")
  }
  guard st1[1].kind
    is FuncCall(
      { kind: Ident(["sort"]), .. },
      [{ kind: Unary(Neg, { kind: Ident(["salary"]), .. }), .. }],
      [],
    ) else {
    fail("expected sort -salary as unary neg arg")
  }
  guard st1[2].kind
    is FuncCall(
      { kind: Ident(["take"]), .. },
      [{ kind: Unary(Neg, { kind: Literal(Int("5")), .. }), .. }],
      [],
    ) else {
    fail("expected take -5 as unary neg arg")
  }

  // filter a - b > 0 and filter a-b > 0 => binary subtraction
  let p2 = assert_ok_parse("from t | filter a - b > 0 && c-d == 1")
  guard p2.stmts[0].kind is Query({ kind: Pipeline(st2), .. }) else {
    fail("expected pipeline")
  }
  guard st2[1].kind
    is FuncCall(
      { kind: Ident(["filter"]), .. },
      [
        {
          kind: Binary(
            And,
            { kind: Binary(Gt, { kind: Binary(Sub, _, _), .. }, _), .. },
            { kind: Binary(Eq, { kind: Binary(Sub, _, _), .. }, _), .. },
          ),
          ..
        },
      ],
      [],
    ) else {
    fail("expected binary subtractions inside filter")
  }

  // Ranges vs open-ended ranges in window/take
  let p3 = assert_ok_parse(
    "from t\nwindow rows:0.. (derive { s = sum x })\nwindow rows:.. (derive { all_s = sum x })\ntake ..10\ntake 1..5\ntake 5..",
  )
  guard p3.stmts[0].kind is Query({ kind: Pipeline(st3), .. }) else {
    fail("expected pipeline")
  }
  assert_eq(st3.length(), 6)
  guard st3[1].kind
    is FuncCall(
      { kind: Ident(["window"]), .. },
      [{ kind: Paren(_), .. }],
      [{ name: "rows", value: { kind: Range(Some(_), None), .. }, .. }],
    ) else {
    fail("expected window rows:0.. (...) not to swallow paren")
  }
  guard st3[2].kind
    is FuncCall(
      { kind: Ident(["window"]), .. },
      [{ kind: Paren(_), .. }],
      [{ name: "rows", value: { kind: Range(None, None), .. }, .. }],
    ) else {
    fail("expected window rows:.. (...)")
  }
  guard st3[3].kind
    is FuncCall(
      { kind: Ident(["take"]), .. },
      [{ kind: Range(None, Some({ kind: Literal(Int("10")), .. })), .. }],
      [],
    ) else {
    fail("expected take ..10")
  }

  // Wildcards vs multiplication
  let p4 = assert_ok_parse(
    "from e=employees\nderive { total = price * qty }\nselect e.*\nselect *\nselect !{password, ssn}",
  )
  guard p4.stmts[0].kind is Query({ kind: Pipeline(st4), .. }) else {
    fail("expected pipeline")
  }
  guard st4[1].kind
    is FuncCall(
      _,
      [
        {
          kind: Tuple(
            [{ kind: Assign("total", { kind: Binary(Mul, _, _), .. }), .. }],
          ),
          ..
        },
      ],
      [],
    ) else {
    fail("expected price * qty as multiplication")
  }
  guard st4[2].kind
    is FuncCall(
      { kind: Ident(["select"]), .. },
      [{ kind: Ident(["e", "*"]), .. }],
      [],
    ) else {
    fail("expected select e.*")
  }
  guard st4[3].kind
    is FuncCall(
      { kind: Ident(["select"]), .. },
      [{ kind: Ident(["*"]), .. }],
      [],
    ) else {
    fail("expected select *")
  }
  guard st4[4].kind
    is FuncCall(
      { kind: Ident(["select"]), .. },
      [{ kind: Unary(Not, { kind: Tuple(_), .. }), .. }],
      [],
    ) else {
    fail("expected select !{password, ssn}")
  }
  let _ = assert_fmt_idempotent_and_roundtrip(
    "from employees | sort -salary | take 1..10",
  )
}

///|
test "a prql header is allowed only at the beginning of the program" {
  let _ = assert_ok_parse(
    "# comment\n\nprql version:\"0.13\" target:sql.sqlite\nfrom sales",
  )
  for
    source in [
      "prql version:\"0.13\"\nprql target:sql.sqlite\nfrom sales", "let x = 1\nprql target:sql.sqlite\nfrom sales",
      "from sales\nprql target:sql.sqlite", "module m {\nprql target:sql.sqlite\n}\nfrom sales",
      "@{a=1}\nprql target:sql.sqlite\nfrom sales",
    ] {
    let _ = assert_err_code(source, InvalidStatement)
  }
}

///|
test "parse prql header, annotations, let, custom functions, module, into, case" {
  let src =
    #|#! Analytics query header
    #|prql target:sql.postgres version:"0.13"
    #|
    #|@{binding_strength=1}
    #|let tax_rate = 0.08
    #|
    #|let add = a b:1 -> a + b
    #|
    #|let typed_scale = func x <float> factor:1.5 <float> -> <float> x * factor
    #|
    #|module helpers {
    #|  let double = n -> n * 2
    #|}
    #|
    #|from orders
    #|filter amount > 100 && status ~= "^paid"
    #|into big_orders
    #|
    #|from big_orders
    #|derive {
    #|  tier = case [
    #|    amount >= 1000 => "gold",
    #|    amount >= 250 => "silver",
    #|    true => "bronze",
    #|  ],
    #|  clean_name = customer_name | std.text.trim | std.text.lower,
    #|}
    #|select {id, tier, clean_name}
  let prog = assert_ok_parse(src)
  assert_eq(prog.stmts.length(), 7)
  guard prog.stmts[0].kind is PrqlHeader(hargs) else {
    fail("expected PrqlHeader")
  }
  assert_eq(hargs.length(), 2)
  assert_eq(prog.stmts[1].annotations.length(), 1)
  guard prog.stmts[2].kind
    is VarDef("add", { kind: Func(pp, np, None, _), .. }, Let) else {
    fail("expected lambda let add")
  }
  assert_eq(pp.length(), 1)
  assert_eq(np.length(), 1)
  guard prog.stmts[3].kind
    is VarDef(
      "typed_scale",
      { kind: Func(tpp, tnp, Some("float"), _), .. },
      Let,
    ) else {
    fail("expected typed func")
  }
  assert_eq(tpp[0].ty, Some("float"))
  assert_eq(tnp[0].ty, Some("float"))
  guard prog.stmts[4].kind is ModuleDef("helpers", mod_stmts) else {
    fail("expected module helpers")
  }
  assert_eq(mod_stmts.length(), 1)
  guard prog.stmts[5].kind is VarDef("big_orders", _, Into) else {
    fail("expected into big_orders")
  }
  let _ = assert_fmt_idempotent_and_roundtrip(src)
}

///|
test "parse all relational transforms including join, group, window, set ops, loop, inline table" {
  let src =
    #|let seed = (
    #|  from [{id = 1, parent_id = null, name = "root"}]
    #|)
    #|
    #|from e=employees
    #|join side:left d=(
    #|  from departments
    #|  filter active == true
    #|) (==dept_id)
    #|filter (
    #|  e.salary >= 50000
    #|  && (e.status | in ["active", "probation"])
    #|  && e.age in 21..65
    #|)
    #|window rows:-2..0 partition:d.name sort:e.hire_date (
    #|  derive {
    #|    rolling_sal = sum e.salary,
    #|    prev_sal = lag 1 e.salary,
    #|  }
    #|)
    #|group {d.name} (
    #|  aggregate {
    #|    headcount = count this,
    #|    avg_sal = average e.salary,
    #|    max_sal = max e.salary,
    #|  }
    #|  sort {-avg_sal}
    #|)
    #|append contractors
    #|remove terminated
    #|intersect active_roster
    #|take 20
  let prog = assert_ok_parse(src)
  assert_eq(prog.stmts.length(), 2)
  guard prog.stmts[1].kind is Query({ kind: Pipeline(stages), .. }) else {
    fail("expected main query pipeline")
  }
  assert_eq(stages.length(), 9)
  let _ = assert_fmt_idempotent_and_roundtrip(src)

  // Recursive loop query
  let loop_src =
    #|from [{n = 1}]
    #|loop (
    #|  filter n < 10
    #|  select {n = n + 1}
    #|)
  let loop_prog = assert_ok_parse(loop_src)
  guard loop_prog.stmts[0].kind is Query({ kind: Pipeline(lstages), .. }) else {
    fail("expected loop pipeline")
  }
  assert_eq(lstages.length(), 2)
  let _ = assert_fmt_idempotent_and_roundtrip(loop_src)
}

///|
test "context-sensitive keywords work as column identifiers and backticks escape arbitrary names" {
  let src =
    #|from `my table`
    #|select {
    #|  case,
    #|  module,
    #|  func,
    #|  into,
    #|  prql,
    #|  `let`,
    #|  `select`,
    #|  `a; DROP TABLE users;--`,
    #|  `quote"here`,
    #|}
  let prog = assert_ok_parse(src)
  guard prog.stmts[0].kind is Query({ kind: Pipeline(stages), .. }) else {
    fail("expected pipeline")
  }
  guard stages[0].kind is FuncCall(_, [{ kind: Ident(["my table"]), .. }], _) else {
    fail("expected backtick table name")
  }
  let formatted = assert_fmt_idempotent_and_roundtrip(src)
  assert_true(formatted.contains("`my table`"))
  assert_true(formatted.contains("`let`"))
  assert_true(formatted.contains("`a; DROP TABLE users;--`"))
}

///|
test "line continuation and pipe styles format canonically and preserve comments" {
  let src =
    #|#! Module doc comment
    #|# Leading comment
    #|from employees  # source table
    #|  | filter age > 20  # adult filter
    #|  | select {name, age}
    #|# Trailing note
  let formatted = assert_fmt_idempotent_and_roundtrip(src)
  let expected =
    #|#! Module doc comment
    #|# Leading comment
    #|from employees  # source table
    #|filter age > 20  # adult filter
    #|select {name, age}
    #|# Trailing note
    #|
  assert_eq(formatted, expected)

  // Empty and comment-only files
  assert_eq(@syntax.format("   \n\n  "), Ok(""))
  assert_eq(@syntax.format("# solo comment\n"), Ok("# solo comment\n"))

  // Leading-backslash PRQL line continuation
  let cont_src = "from employees\nfilter age > 20\n  \\ && active == true\n"
  let cont_prog = assert_ok_parse(cont_src)
  guard cont_prog.stmts[0].kind is Query({ kind: Pipeline(cstages), .. }) else {
    fail("expected 2-stage pipeline with backslash continuation")
  }
  assert_eq(cstages.length(), 2)
}

///|
test "UTF-8 byte spans and diagnostic rendering accuracy" {
  // '中' = 3 UTF-8 bytes, '文' = 3 UTF-8 bytes
  let src = "from 员工\nfilter 薪资 > )"
  let err = assert_err_code(src, UnexpectedToken)
  // Line 1: "from " (5) + "员工" (6) + "\n" (1) = 12 bytes
  // Line 2: "filter " (7) + "薪资" (6) + " > " (3) = 16 -> ')' is at byte 28
  assert_eq(err.span.start, 28)
  assert_eq(err.span.end, 29)
  let pos = @syntax.position_at(src, err.span.start)
  assert_eq(pos, @syntax.Position::new(2, 13))
  let rendered = err.render(src)
  assert_true(rendered.contains("error[unexpected_token]"))
  assert_true(rendered.contains("line 2, column 13"))
  assert_true(rendered.contains("filter 薪资 > )"))
  assert_true(rendered.contains("^"))
}

///|
test "deterministic JSON serialization of AST and errors" {
  let prog = assert_ok_parse("from employees | filter age > 20")
  let json = prog.to_json()
  assert_true(json.contains("\"kind\":\"program\""))
  assert_true(json.contains("\"kind\":\"pipeline\""))
  assert_true(json.contains("\"kind\":\"func_call\""))
  assert_true(json.contains("\"op\":\">\""))
  assert_true(json.contains("\"span\":{\"start\":0,\"end\":32}"))
  let err = assert_err_code("filter a & b", InvalidCharacter)
  let err_json = err.to_json()
  assert_true(err_json.contains("\"code\":\"invalid_character\""))
  assert_true(err_json.contains("\"span\":"))
}

///|
test "comprehensive negative syntax error diagnostics" {
  let _ = assert_err_code("from \"unterminated", UnterminatedString)
  let _ = assert_err_code("from f\"hello {a\"", UnterminatedInterpolation)
  let _ = assert_err_code("from f\"hello }\"", UnterminatedInterpolation)
  let _ = assert_err_code("from f\"hello {}\"", UnterminatedInterpolation)
  let _ = assert_err_code("from \"bad\\qescape\"", InvalidEscape)
  let _ = assert_err_code("from \"\\u{ZZZZ}\"", InvalidEscape)
  let _ = assert_err_code("from `unterminated", UnterminatedBacktickIdent)
  let _ = assert_err_code("from ``", InvalidCharacter)
  let _ = assert_err_code("derive { x = 0x }", InvalidNumber)
  let _ = assert_err_code("derive { x = 5lightyears }", InvalidNumber)
  let _ = assert_err_code("derive { d = @2026-99 }", InvalidDateTime)
  let _ = assert_err_code("filter a & b", InvalidCharacter)
  let _ = assert_err_code("filter a ~ b", InvalidCharacter)
  let _ = assert_err_code("derive { x = a ? b }", InvalidCharacter)
  let _ = assert_err_code("from employees |", InvalidPipe)
  let _ = assert_err_code("filter ()", UnexpectedToken)
  let _ = assert_err_code("derive { x = case [] }", InvalidCaseBranch)
  let _ = assert_err_code("derive { x = case [a > 1] }", InvalidCaseBranch)
  let _ = assert_err_code("let 123 = 1", InvalidStatement)
}

///|
test "redteam ParseLimits guardrails reject oversized and deeply nested inputs" {
  let tight_bytes : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_source_bytes: 16,
  }
  match
    @syntax.parse_with_limits("from employees | filter age > 20", tight_bytes) {
    Err(e) => assert_eq(e.code, SourceTooLarge)
    Ok(_) => fail("expected SourceTooLarge")
  }

  let tight_tokens : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_tokens: 5,
  }
  match @syntax.parse_with_limits("a + b + c + d + e", tight_tokens) {
    Err(e) => assert_eq(e.code, TooManyTokens)
    Ok(_) => fail("expected TooManyTokens")
  }

  let tight_nodes : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_ast_nodes: 4,
  }
  match @syntax.parse_with_limits("a + b + c + d + e", tight_nodes) {
    Err(e) => assert_eq(e.code, TooManyAstNodes)
    Ok(_) => fail("expected TooManyAstNodes")
  }

  let tight_depth : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_parse_depth: 8,
  }
  let deep_parens = StringBuilder()
  for _ in 0..<20 {
    deep_parens.write_char('(')
  }
  deep_parens.write_string("x")
  for _ in 0..<20 {
    deep_parens.write_char(')')
  }
  match @syntax.parse_with_limits(deep_parens.to_string(), tight_depth) {
    Err(e) => assert_eq(e.code, ParseDepthExceeded)
    Ok(_) => fail("expected ParseDepthExceeded")
  }
}

///|
test "formatter preserves precedence, handles synthetic ASTs, CRLF, params, and advanced lambdas" {
  let queries : Array[String] = [
    "from t\nfilter (a + b) * c == 10 && (x || y) && (2 ** 3) ** 4 > 0", "from t\nderive { d = a - (b - c), s = (sum a) + (sum b), p = $user_id, empty_t = {}, empty_a = [] }",
    "let curry = a -> b -> a + b\n\nlet zero = -> 42\n\nfrom t\nselect {x = curry 1 2}",
    "from t\r\nfilter a == 1\r\nselect {a}\r\n", "from t\nfilter a == 1 \\\n  && b == 2\nselect {a, b}",
    "from t\nderive { m = \"\"\"\"quoted \"\"\" inside\"\"\"\", s = '''a '' b''' }",
  ]
  for q in queries {
    let _ = assert_fmt_idempotent_and_roundtrip(q)
  }

  // Synthetic AST without explicit Paren still formats with required precedence parentheses.
  let z = @syntax.Span::empty(0)
  let a : @syntax.Expr = { kind: Ident(["a"]), span: z, }
  let b : @syntax.Expr = { kind: Ident(["b"]), span: z, }
  let c : @syntax.Expr = { kind: Ident(["c"]), span: z, }
  let add_ab : @syntax.Expr = { kind: Binary(Add, a, b), span: z, }
  let mul_expr : @syntax.Expr = { kind: Binary(Mul, add_ab, c), span: z, }
  let pow_ab : @syntax.Expr = { kind: Binary(Pow, a, b), span: z, }
  let pow_left : @syntax.Expr = { kind: Binary(Pow, pow_ab, c), span: z, }
  let synthetic_prog : @syntax.Program = {
    stmts: [
      { kind: Query(mul_expr), annotations: [], span: z, },
      { kind: Query(pow_left), annotations: [], span: z, },
    ],
    comments: [],
    span: z,
  }
  assert_eq(
    @syntax.format_program(synthetic_prog),
    "(a + b) * c\n\n(a ** b) ** c\n",
  )
}

///|
test "formatter keeps raw strings, quoted symbols, and keyword-named idents re-parseable" {
  let queries = [
    "from [{x = r'''a\"\"\"b'c'''}] | select {x}", "from t | select {a = r\"x'y\", b = r'p\"q', c = r'''\"\"''', d = r\"\"}",
    "from t | select {a = r\"\"\"\"x'\"\"\"\", b = r\"\"\"\"\"x\"\"\"\" y\"\"\"\"\", c = r\"\"\"\"x'\"\"\"\"}",
    "from t | select {a = r\"\"\"x\"\"y\"\"\"}", "from sales | select {`*`=id}",
    "from sales | derive {`*` = id, `into` = 1, `in` = 2, `case` = 3}", "let `into` = n:2 tbl -> (tbl | take n)\n\nfrom sales\n`into` n:1\nselect {id}",
    "let `prql` = x -> x + 1\nlet `module` = x -> x\nlet `func` = x -> x\nlet `let` = x -> x\nfrom t\nselect {a = `prql` 1, b = `module` 2, c = `func` 3, d = `let` 4}",
    "from t | select {`true`, `false`, `null`, `case`, t.`in`, t.*}", "from t | derive {y = f `*` 1, z = g x:1 `*`, w = count *}",
    "from a\n| from b\nselect {x}",
  ]
  for q in queries {
    let _ = assert_fmt_idempotent_and_roundtrip(q)
  }
  let raw = assert_fmt_idempotent_and_roundtrip(queries[0])
  assert_true(raw.contains("r'''a\"\"\"b'c'''"))
  let star = assert_fmt_idempotent_and_roundtrip(queries[4])
  assert_true(star.contains("select {`*` = id}"))
  let into = assert_fmt_idempotent_and_roundtrip(queries[6])
  assert_true(into.contains("let `into` = tbl n:2 ->"))
  assert_true(into.contains("\n`into` n:1\n"))
  let mixed = assert_fmt_idempotent_and_roundtrip(
    "from t | select {a = r'''\"x'y''', b = r\"x'\"}",
  )
  assert_true(mixed.contains("a = r'''\"x'y'''"))
  assert_true(mixed.contains("b = r\"x'\""))
  // A body that starts with one quote kind and ends with the other (only
  // reachable through a synthetic AST) has no raw spelling; it falls back to an
  // escaped plain string with the same value.
  let z = @syntax.Span::empty(0)
  let raw_lit : @syntax.Expr = { kind: Literal(RawString("\"x'")), span: z, }
  let synthetic : @syntax.Program = {
    stmts: [{ kind: Query(raw_lit), annotations: [], span: z, }],
    comments: [],
    span: z,
  }
  let mixed_fmt = @syntax.format_program(synthetic)
  assert_eq(mixed_fmt, "\"\\\"x'\"\n")
  assert_eq(@syntax.format(mixed_fmt), Ok(mixed_fmt))
}

///|
test "M2A: parse, format roundtrip, JSON, and negatives for type, import, and structured type annotations" {
  let src =
    #|@{doc = "scalar alias"}
    #|type MyInt = int
    #|
    #|type StdInt = std.int
    #|
    #|type ModT = a.b.T
    #|
    #|type EmptyRec = {}
    #|
    #|type AnyRec = {..}
    #|
    #|type Row = {a = int, b = text, ..}
    #|
    #|type PosRec = {int, text}
    #|
    #|type EmptyArr = []
    #|
    #|type Ints = [int]
    #|
    #|type Rel = [{a = int, ..}]
    #|
    #|type F0 = func
    #|
    #|type F1 = func -> int
    #|
    #|type F2 = func int text -> bool
    #|
    #|type F3 = func [int] -> [text]
    #|
    #|type F4 = func -> func int -> bool
    #|
    #|@{note = "import"}
    #|import std.math.abs
    #|
    #|import a = std.math.abs
    #|
    #|import m.x
    #|
    #|import alias = a.b.v
    #|
    #|module inner {
    #|  type Local = {k = int, v = text}
    #|
    #|  import std.select
    #|
    #|  let f = r <{a = int, b = text, ..}> xs <[int]> g <func int -> bool> -> <[{a = int}]> r
    #|}
    #|
    #|from `type`
    #|select {`type`, `import`, x = abs -1}
  let prog = assert_ok_parse(src)
  assert_eq(prog.stmts.length(), 21)
  guard prog.stmts[0].kind is TypeDef("MyInt", { kind: Named(["int"]), .. }) else {
    fail("expected TypeDef MyInt")
  }
  assert_eq(prog.stmts[0].annotations.length(), 1)
  guard prog.stmts[5].kind
    is TypeDef(
      "Row",
      {
        kind: Tuple(
          [
            Single(Some("a"), { kind: Named(["int"]), .. }),
            Single(Some("b"), { kind: Named(["text"]), .. }),
            Wildcard,
          ],
        ),
        ..
      },
    ) else {
    fail("expected TypeDef Row")
  }
  guard prog.stmts[9].kind
    is TypeDef(
      "Rel",
      {
        kind: Array(
          Some(
            {
              kind: Tuple(
                [Single(Some("a"), { kind: Named(["int"]), .. }), Wildcard],
              ),
              ..
            },
          ),
        ),
        ..
      },
    ) else {
    fail("expected TypeDef Rel")
  }
  guard prog.stmts[12].kind
    is TypeDef(
      "F2",
      {
        kind: Func(
          Some([{ kind: Named(["int"]), .. }, { kind: Named(["text"]), .. }]),
          Some({ kind: Named(["bool"]), .. }),
        ),
        ..
      },
    ) else {
    fail("expected TypeDef F2")
  }
  guard prog.stmts[15].kind is Import(None, ["std", "math", "abs"]) else {
    fail("expected Import std.math.abs")
  }
  assert_eq(prog.stmts[15].annotations.length(), 1)
  guard prog.stmts[16].kind is Import(Some("a"), ["std", "math", "abs"]) else {
    fail("expected Import a = std.math.abs")
  }
  let formatted = assert_fmt_idempotent_and_roundtrip(src)
  assert_true(formatted.contains("type Row = {a = int, b = text, ..}"))
  assert_true(formatted.contains("type F2 = func int text -> bool"))
  assert_true(formatted.contains("import a = std.math.abs"))
  assert_true(formatted.contains("from `type`"))
  assert_true(formatted.contains("`import`"))

  // Backtick-quoted `type` and `import` names in type/import declarations stay roundtrip-safe
  let kw_src =
    #|type `type` = int
    #|import `import` = std.math.`abs`
    #|from t | select {a = `import` -1}
  let kw_fmt = assert_fmt_idempotent_and_roundtrip(kw_src)
  assert_true(kw_fmt.contains("type `type` = int"))
  assert_true(kw_fmt.contains("import `import` = std.math.abs"))

  // Multiline tuple type formats cleanly and roundtrips
  let ml_src = "type M = {\n  a = int,\n  b = text,\n  ..\n}\nfrom t"
  let ml_fmt = assert_fmt_idempotent_and_roundtrip(ml_src)
  assert_true(ml_fmt.contains("type M = {a = int, b = text, ..}"))

  // JSON serialization includes type_def and import shapes
  let json = prog.to_json()
  assert_true(json.contains("\"kind\":\"type_def\""))
  assert_true(json.contains("\"kind\":\"named\""))
  assert_true(json.contains("\"kind\":\"tuple\""))
  assert_true(json.contains("\"kind\":\"wildcard\""))
  assert_true(json.contains("\"kind\":\"array\""))
  assert_true(json.contains("\"kind\":\"func\""))
  assert_true(json.contains("\"kind\":\"import\""))
  assert_true(json.contains("\"alias\":\"a\""))

  // Wildcard import parses cleanly into AST (explicitly rejected by semantic resolver)
  let wc_imp = assert_ok_parse("import m.*\nfrom t")
  guard wc_imp.stmts[0].kind is Import(None, ["m", "*"]) else {
    fail("expected Import(None, [m, *])")
  }
  let _ = assert_fmt_idempotent_and_roundtrip("import m.*\nfrom t")

  // Negative syntax cases: bare `type`/`import` keywords & invalid type/import syntax
  let bad_sources : Array[String] = [
    "from t | select {type}", "from t | select {import}", "let type = 1\nfrom t",
    "let import = 1\nfrom t", "from t | select {t.type}", "from t | select {t.import}",
    "type T int", "type T =", "type T =\n  int", "type T = int || float", "type T = int | float",
    "type T = [int, text]", "type T = {a = int, .., b = text}", "type T = func ->",
    "type T = func int", "type T = (int)", "type 123 = int", "import", "import m.",
    "import m.{x, y}", "import m.*.x", "import *", "from t | select { a = (import m.x) }",
    "let f = x <int || float> -> x\nfrom t", "let f = x <int | float> -> x\nfrom t",
    "let f = x <> -> x\nfrom t",
  ]
  for bad in bad_sources {
    guard @syntax.parse(bad) is Err(_) else {
      fail("expected syntax error for:\n" + bad)
    }
  }
}

///|
test "M2C: proleptic Gregorian calendar, time bounds, fractional-without-seconds, and TZ offset validation" {
  // Valid proleptic Gregorian dates (including leap years 0000, 2000, 2024), times, and TZ offsets up to ±23:59
  let valid_sources : Array[String] = [
    "from t | select { a = @0000-02-29, b = @2000-02-29, c = @2024-02-29, d = @9999-12-31 }",
    "from t | select { a = @00:00:00, b = @23:59:59, c = @12:30:45.123456, d = @12:30 }",
    "from t | select { a = @2024-01-01T12:00:00Z, b = @2024-01-01t12:00:00z, c = @2024-01-01T12:00:00+0800, d = @2024-01-01T12:00:00+23:59, e = @2024-01-01T12:00:00-23:59 }",
    "from t | select { a = @12:00:00+00:00, b = @12:00:00-14:59, c = @12:00:00+2359 }",
  ]
  for ok_src in valid_sources {
    let _ = assert_ok_parse(ok_src)
  }

  // Invalid calendar dates, out-of-range times, fractional seconds without `:SS`, and out-of-range TZ offsets
  let invalid_sources : Array[String] = [
    "from t | select { d = @2023-02-29 }", "from t | select { d = @1900-02-29 }",
    "from t | select { d = @2024-02-30 }", "from t | select { d = @2024-00-10 }",
    "from t | select { d = @2024-13-01 }", "from t | select { d = @2024-04-31 }",
    "from t | select { d = @2024-06-31 }", "from t | select { d = @2024-09-31 }",
    "from t | select { d = @2024-11-31 }", "from t | select { d = @2024-01-00 }",
    "from t | select { t1 = @24:00:00 }", "from t | select { t1 = @25:00:00 }", "from t | select { t1 = @12:60:00 }",
    "from t | select { t1 = @12:00:60 }", "from t | select { t1 = @12:30.5 }", "from t | select { t1 = @2024-01-01T12:30.5Z }",
    "from t | select { t1 = @2024-01-01T12:00:00+24:00 }", "from t | select { t1 = @2024-01-01T12:00:00+25:00 }",
    "from t | select { t1 = @2024-01-01T12:00:00-24:00 }", "from t | select { t1 = @2024-01-01T12:00:00+12:60 }",
    "from t | select { t1 = @12:00:00+2400 }",
  ]
  for bad_src in invalid_sources {
    guard @syntax.parse(bad_src) is Err(err) else {
      fail("expected syntax error for temporal literal:\n" + bad_src)
    }
    assert_eq(err.code, InvalidDateTime)
  }
}

///|
test "Batch 1: quarter/quarters interval extension and dual-layer expression depth hardening" {
  // D1: `quarter` and `quarters` lex, parse, and format idempotently
  let q_prog = assert_ok_parse(
    "from t | select { a = 1quarter, b = 2quarters, c = dt + 3quarters }",
  )
  assert_eq(q_prog.stmts.length(), 1)
  let _ = assert_fmt_idempotent_and_roundtrip(
    "from t\nselect {a = 1quarter, b = 2quarters, c = dt + 3quarters}",
  )
  guard @syntax.parse("from t | select { x = 1bogus }") is Err(unit_err) else {
    fail("expected invalid_number for unknown interval unit")
  }
  assert_eq(unit_err.code, InvalidNumber)
  match unit_err.hint {
    Some(h) => assert_true(h.contains("quarters"))
    None => fail("expected hint listing valid interval units")
  }

  // D11: Left-associative binary chain within depth passes & preserves exact left-associativity
  let tight : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_parse_depth: 12,
  }
  let ok_chain = assert_ok_parse("from t | select { x = 1 + 2 + 3 + 4 }")
  assert_eq(ok_chain.stmts.length(), 1)
  let shallow_ok = @syntax.parse_with_limits("1 + 2 + 3 + 4", tight)
  guard shallow_ok is Ok(chain_prog) else {
    fail(
      "expected shallow left-assoc chain to succeed within max_parse_depth=12",
    )
  }
  // Verify left-associativity `(((1 + 2) + 3) + 4)` was NOT rebalanced
  match chain_prog.stmts[0].kind {
    Query(
      {
        kind: Binary(
          Add,
          {
            kind: Binary(
              Add,
              {
                kind: Binary(
                  Add,
                  { kind: Literal(Int("1")), .. },
                  { kind: Literal(Int("2")), .. },
                ),
                ..
              },
              { kind: Literal(Int("3")), .. },
            ),
            ..
          },
          { kind: Literal(Int("4")), .. },
        ),
        ..
      },
    ) => ()
    _ =>
      fail("left-associative addition chain must preserve exact associativity")
  }

  // D11: Left-associative chain over limit -> ParseDepthExceeded (including 15,000 `+`)
  let sb_add = StringBuilder()
  sb_add.write_string("from t | derive { x = ")
  for _ in 0..<20 {
    sb_add.write_string("1 + ")
  }
  sb_add.write_string("1 }")
  guard @syntax.parse_with_limits(sb_add.to_string(), tight) is Err(add_err) else {
    fail(
      "expected ParseDepthExceeded for 20-add chain under max_parse_depth=12",
    )
  }
  assert_eq(add_err.code, ParseDepthExceeded)

  let sb_huge = StringBuilder()
  sb_huge.write_string("from t | derive { x = ")
  for _ in 0..<15000 {
    sb_huge.write_string("1 + ")
  }
  sb_huge.write_string("1 }")
  guard @syntax.parse(sb_huge.to_string()) is Err(huge_err) else {
    fail(
      "expected ParseDepthExceeded for 15,000-add chain under default limits",
    )
  }
  assert_eq(huge_err.code, ParseDepthExceeded)

  // D11: Right-associative `**` chain over limit -> ParseDepthExceeded
  let sb_pow = StringBuilder()
  sb_pow.write_string("from t | derive { x = ")
  for _ in 0..<20 {
    sb_pow.write_string("2 ** ")
  }
  sb_pow.write_string("2 }")
  guard @syntax.parse_with_limits(sb_pow.to_string(), tight) is Err(pow_err) else {
    fail("expected ParseDepthExceeded for right-associative `**` chain")
  }
  assert_eq(pow_err.code, ParseDepthExceeded)

  // D11: Deep unary chain over limit -> ParseDepthExceeded
  let sb_unary = StringBuilder()
  for _ in 0..<20 {
    sb_unary.write_char('-')
  }
  sb_unary.write_char('1')
  guard @syntax.parse_with_limits(sb_unary.to_string(), tight) is Err(un_err) else {
    fail("expected ParseDepthExceeded for deep unary chain")
  }
  assert_eq(un_err.code, ParseDepthExceeded)

  // D11: Deep nested interpolation over limit -> ParseDepthExceeded
  let sb_interp = StringBuilder()
  sb_interp.write_string("f\"{")
  for _ in 0..<15 {
    sb_interp.write_char('(')
  }
  sb_interp.write_char('x')
  for _ in 0..<15 {
    sb_interp.write_char(')')
  }
  sb_interp.write_string("}\"")
  guard @syntax.parse_with_limits(sb_interp.to_string(), tight) is Err(int_err) else {
    fail("expected ParseDepthExceeded inside interpolation")
  }
  assert_eq(int_err.code, ParseDepthExceeded)

  // D11: Wide-but-shallow tuple passes under tight max_parse_depth (bounded by max_ast_nodes, not depth)
  let sb_wide = StringBuilder()
  sb_wide.write_string("from t | select { ")
  for i in 0..<100 {
    if i > 0 {
      sb_wide.write_string(", ")
    }
    sb_wide.write_string("c\{i}")
  }
  sb_wide.write_string(" }")
  guard @syntax.parse_with_limits(sb_wide.to_string(), tight) is Ok(_) else {
    fail("expected wide shallow tuple to pass under max_parse_depth=12")
  }

  // D11: Platform hard ceiling (512) blocks stack risk even when caller passes huge max_parse_depth
  let huge_limit : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_parse_depth: 50_000,
  }
  let sb_cap = StringBuilder()
  for _ in 0..<600 {
    sb_cap.write_string("1 + ")
  }
  sb_cap.write_char('1')
  guard @syntax.parse_with_limits(sb_cap.to_string(), huge_limit)
    is Err(cap_err) else {
    fail(
      "expected platform hard depth ceiling to block 600-add chain even with max_parse_depth=50000",
    )
  }
  assert_eq(cap_err.code, ParseDepthExceeded)

  // B2: Nested interpolation depth uses the same 512 hard ceiling in BOTH lex_with_limits & parse_with_limits
  let sb_nested_f = StringBuilder()
  for _ in 0..<520 {
    sb_nested_f.write_string("f\"{")
  }
  sb_nested_f.write_char('1')
  for _ in 0..<520 {
    sb_nested_f.write_string("}\"")
  }
  let nested_f = sb_nested_f.to_string()
  guard @syntax.lex_with_limits(nested_f, huge_limit) is Err(lex_nest_err) else {
    fail("expected lex_with_limits hard depth ceiling on 520 nested f-strings")
  }
  assert_eq(lex_nest_err.code, ParseDepthExceeded)
  guard @syntax.parse_with_limits(nested_f, huge_limit) is Err(parse_nest_err) else {
    fail(
      "expected parse_with_limits hard depth ceiling on 520 nested f-strings",
    )
  }
  assert_eq(parse_nest_err.code, ParseDepthExceeded)

  // B2: Cumulative token budget across multiple f"" and s"" interpolations
  let tight_tok : @syntax.ParseLimits = {
    ..@syntax.ParseLimits::default(),
    max_tokens: 32,
  }
  let sb_multi_f = StringBuilder()
  sb_multi_f.write_string("from t | select { z = f\"")
  for _ in 0..<10 {
    sb_multi_f.write_string("{1 + 2}")
  }
  sb_multi_f.write_string("\" }")
  guard @syntax.parse_with_limits(sb_multi_f.to_string(), tight_tok)
    is Err(f_tok_err) else {
    fail("expected TooManyTokens across multiple f-string interpolations")
  }
  assert_eq(f_tok_err.code, TooManyTokens)

  let sb_multi_s = StringBuilder()
  sb_multi_s.write_string("from t | select { z = s\"")
  for _ in 0..<10 {
    sb_multi_s.write_string("{1 + 2}")
  }
  sb_multi_s.write_string("\" }")
  guard @syntax.parse_with_limits(sb_multi_s.to_string(), tight_tok)
    is Err(s_tok_err) else {
    fail("expected TooManyTokens across multiple s-string interpolations")
  }
  assert_eq(s_tok_err.code, TooManyTokens)

  // Default max_tokens (100,000) catches 15,000 x 11-token interpolations
  let sb_bomb = StringBuilder()
  sb_bomb.write_string("from t | select { z = f\"")
  for _ in 0..<15000 {
    sb_bomb.write_string("{(((((1)))))}")
  }
  sb_bomb.write_string("\" }")
  guard @syntax.parse(sb_bomb.to_string()) is Err(bomb_err) else {
    fail("expected TooManyTokens for 15,000 x 11-token f-string interpolations")
  }
  assert_eq(bomb_err.code, TooManyTokens)

  // Normal f-string, s-string, and empty interpolation error behavior remain intact
  let _ = assert_ok_parse(
    "from t | select { a = f\"hi {x}\", b = s\"COALESCE({x}, 0)\" }",
  )
  guard @syntax.parse("from t | select { a = f\"{}\" }") is Err(empty_i_err) else {
    fail("expected UnterminatedInterpolation for empty {}")
  }
  assert_eq(empty_i_err.code, UnterminatedInterpolation)
}

///|
test "v0.3.1 B-1: linear quote-run scan for plain, raw, f-string, s-string, escapes, and full-token trailing quotes" {
  // Long near-miss quote runs (delim_len=10, 1000 repeats of 9 quotes + 'a') stay linear
  let open_q = "\"\"\"\"\"\"\"\"\"\""
  let near_q = "\"\"\"\"\"\"\"\"\""
  let sb = StringBuilder()
  for _ in 0..<1000 {
    sb.write_char('a')
    sb.write_string(near_q)
  }
  sb.write_char('a')
  let body = sb.to_string()
  for prefix in ["", "r", "f", "s"] {
    let src = "from t | select { x = " + prefix + open_q + body + open_q + " }"
    let prog = assert_ok_parse(src)
    assert_eq(prog.stmts.length(), 1)
  }
  // Escaped quote inside single-quoted string and multiline raw/plain string
  let esc_prog = assert_ok_parse(
    "from t | select { a = \"x\\\"y\", b = \"\"\"a\\\"b\"\"\", c = f\"x\\\"{y}\", d = s\"x\\\"{y}\" }",
  )
  assert_eq(esc_prog.stmts.length(), 1)
  // Full-token verification of `"""a""""`: closes first triple-quoted string, trailing lone `"` is unterminated
  guard @syntax.lex("\"\"\"a\"\"\"\"") is Err(trail_err) else {
    fail(
      "expected UnterminatedString on trailing lone quote in `\"\"\"a\"\"\"\"`",
    )
  }
  assert_eq(trail_err.code, UnterminatedString)
  // Empty string `""` followed by another token still lexes cleanly
  guard @syntax.lex("\"\" \"x\"") is Ok(empty_lex) else {
    fail("expected empty string pair to lex cleanly")
  }
  assert_true(empty_lex.tokens.length() >= 2)
}

///|
test "v0.3.1 M-4: f-string interpolation preserves #format, multiple colons, comments, CRLF, and leading spaces" {
  let check_fstr = fn(
    src : String,
    expected_fmt : String?,
  ) -> Unit raise Error {
    let prog = assert_ok_parse(src)
    guard prog.stmts.length() == 1 && prog.stmts[0].kind is Query(qexpr) else {
      fail("expected single query stmt")
    }
    guard qexpr.kind is Pipeline(stages) &&
      stages.length() == 2 &&
      stages[1].kind is FuncCall(_, args, _) &&
      args.length() == 1 &&
      args[0].kind is Tuple(items) &&
      items.length() == 1 &&
      items[0].kind is Assign(_, rhs) &&
      rhs.kind is FString(parts) else {
      fail("expected FString in select item for: \{src}")
    }
    let mut found = false
    for p in parts {
      if p is Expr(_, fmt) {
        assert_eq(fmt, expected_fmt)
        found = true
      }
    }
    assert_true(found)
  }
  check_fstr("from t | select { x = f\"{ts:%H:%M}\" }", Some("%H:%M"))
  check_fstr("from t | select { x = f\"{a + b:%H:%M}\" }", Some("%H:%M"))
  check_fstr("from t | select { x = f\"{ts:#04d}\" }", Some("#04d"))
  check_fstr(
    "from t | select { x = f\"{(a # fake } : comment\n + b):%H:%M}\" }",
    Some("%H:%M"),
  )
  check_fstr(
    "from t | select { x = f\"{(a # fake } : comment\r\n + b):#04d}\" }",
    Some("#04d"),
  )
  check_fstr("from t | select { x = f\"{ ts:04d}\" }", Some("04d"))
  check_fstr("from t | select { x = f\"{func side:left}\" }", None)
  check_fstr(
    "from t | select { x = f\"{func side:left:%H:%M}\" }",
    Some("%H:%M"),
  )
  check_fstr("from t | select { x = f\"{a in b:%H}\" }", Some("%H"))
  check_fstr("from t | select { x = f\"{a in (b):%H}\" }", Some("%H"))
  check_fstr(
    "from t | select { x = f\"{(a + # comment\n b):%H}\" }",
    Some("%H"),
  )
  check_fstr(
    "from t | select { x = f\"{(a + # !\r\n b):#04d}\" }",
    Some("#04d"),
  )
  guard @syntax.format(
      "from t | select { a = f\"{a in b:%H}\", b = f\"{(a + # comment\n b):%H}\" }",
    )
    is Ok(fmt_m4) else {
    fail("expected format success for `in` and comment inside interpolation")
  }
  assert_eq(@syntax.format(fmt_m4), Ok(fmt_m4))
}

///|
test "v0.3.1 B-4: formatter preserves AST semantics and idempotence for unary/pipe/eq-self edge cases" {
  let cases = [
    "let x = 1 | -2", "let x = 1 | -2 + 3", "let x = 1 | (-1 + 2) * 3", "let x = 1 | +2",
    "let x = 1 | ==id", "let x = 1 | *", "from t | join u (! ==id)", "let x = 1 | ! ==id",
    "let x = 1 | == ==id", "from t\n# keep pipe before unary\n| -1",
  ]
  for src in cases {
    guard @syntax.parse(src) is Ok(ast1) else {
      fail("initial parse failed for: \{src}")
    }
    guard @syntax.format(src) is Ok(fmt1) else {
      fail("format failed for: \{src}")
    }
    guard @syntax.parse(fmt1) is Ok(ast2) else {
      fail("formatted output failed to re-parse:\n\{fmt1}")
    }
    // Idempotence
    guard @syntax.format(fmt1) is Ok(fmt2) else {
      fail("second format failed for:\n\{fmt1}")
    }
    assert_eq(fmt1, fmt2)
    let unwrap_paren = fn(e : @syntax.Expr) -> @syntax.Expr {
      let mut cur = e
      while cur.kind is Paren(inner) {
        cur = inner
      }
      cur
    }
    // Structural AST equivalence (strip spans and outer formatter parens)
    assert_eq(ast1.stmts.length(), ast2.stmts.length())
    match (ast1.stmts[0].kind, ast2.stmts[0].kind) {
      (VarDef(_, e1, _), VarDef(_, e2, _)) =>
        match (unwrap_paren(e1).kind, unwrap_paren(e2).kind) {
          (Pipeline(s1), Pipeline(s2)) => assert_eq(s1.length(), s2.length())
          _ => fail("expected Pipeline preserved in VarDef for:\n\{fmt1}")
        }
      (Query(q1), Query(q2)) =>
        match (unwrap_paren(q1).kind, unwrap_paren(q2).kind) {
          (Pipeline(s1), Pipeline(s2)) => assert_eq(s1.length(), s2.length())
          _ => fail("expected Pipeline preserved in Query for:\n\{fmt1}")
        }
      _ => fail("statement kind drifted after formatting:\n\{fmt1}")
    }
  }
  // Explicitly verify `! ==id` keeps separating space and does not collapse into `!==id`
  guard @syntax.format("from t | join u (! ==id)") is Ok(fmt_join) else {
    fail("format join failed")
  }
  assert_true(fmt_join.contains("! ==id"))
  assert_false(fmt_join.contains("!==id"))
  // Explicitly verify `let x = 1 | -2 + 3` keeps explicit `|` before `-2 + 3`
  guard @syntax.format("let x = 1 | -2 + 3") is Ok(fmt_neg_add) else {
    fail("format neg add failed")
  }
  assert_true(fmt_neg_add.contains("| -2 + 3"))
  // Verify parenthesized `(-1 + 2) * 3` stays valid and keeps 2 pipeline stages
  guard @syntax.format("let x = 1 | (-1 + 2) * 3") is Ok(fmt_paren) else {
    fail("format paren failed")
  }
  guard @syntax.parse(fmt_paren) is Ok(ast_p) else {
    fail("re-parse paren failed:\n\{fmt_paren}")
  }
  guard ast_p.stmts[0].kind is VarDef(_, pe, _) else {
    fail("expected VarDef for parenthesized unary stage:\n\{fmt_paren}")
  }
  let mut pe_u = pe
  while pe_u.kind is Paren(inner) {
    pe_u = inner
  }
  guard pe_u.kind is Pipeline(ps) && ps.length() == 2 else {
    fail(
      "expected 2 pipeline stages for parenthesized unary stage:\n\{fmt_paren}",
    )
  }
}
