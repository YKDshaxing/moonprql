///|
fn empty_span() -> @syntax.Span {
  @syntax.Span::new(0, 0)
}

///|
test "wb: 30-level diamond DAG runs in strictly linear expanded states (no exponential blowup)" {
  let sp = empty_span()
  let tables : Array[@rq.TableDecl] = [
    {
      id: 0,
      name: Some("t"),
      relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: sp, },
      prefer_cte: false,
    },
  ]
  let columns : Array[@rq.ColumnMeta] = [
    { id: 0, name: Some("a"), origin: TableColumn(0, 0, "a"), span: sp, },
  ]
  let tref : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Single(Some("a")), 0)],
    name: Some("t"),
  }
  let transforms : Array[@rq.Transform] = [From(tref)]
  for level in 1..<=30 {
    let prev : Int32 = level - 1
    let expr : @rq.Expr = {
      kind: Binary(Add, { kind: ColumnRef(prev), span: sp, }, {
        kind: ColumnRef(prev),
        span: sp,
      }),
      span: sp,
    }
    let cname = "d\{level}"
    columns.push({
      id: level,
      name: Some(cname),
      origin: Computed(expr, Derived),
      span: sp,
    })
    transforms.push(
      Compute({
        id: level,
        expr,
        window: None,
        is_aggregation: false,
        name: Some(cname),
        span: sp,
      }),
    )
  }
  transforms.push(Select([30]))
  let query : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables,
    columns,
    relation: {
      kind: Pipeline(transforms),
      columns: [Single(Some("d30"))],
      span: sp,
    },
  }
  let (lin, stats) = analyze_with_stats(query)
  assert_false(lin.is_incomplete)
  assert_eq(lin.columns.length(), 1)
  assert_eq(lin.columns[0].sources.length(), 1)
  assert_eq(lin.columns[0].sources[0].qualified_name(), "t.a")
  assert_eq(lin.columns[0].transforms, [Derived])
  // Strictly linear: 31 column states (0..30), nowhere near 2^30!
  assert_eq(stats.expanded_col_states, 31)
  assert_true(stats.summary_visits <= 40)
}

///|
test "wb: deep nested Expr chains stay iterative within 512 depth and degrade safely above 512" {
  let sp = empty_span()
  let make_deep_query = fn(iters : Int32) -> @rq.Query {
    let mut expr : @rq.Expr = { kind: ColumnRef(0), span: sp, }
    for _ in 0..<iters {
      expr = {
        kind: Binary(Add, { kind: Unary(Neg, expr), span: sp, }, {
          kind: Literal(Int("1")),
          span: sp,
        }),
        span: sp,
      }
    }
    let tref : @rq.TableRef = {
      id: 0,
      source: 0,
      columns: [(Single(Some("x")), 0)],
      name: Some("t"),
    }
    {
      def: @rq.QueryDef::empty(),
      tables: [
        {
          id: 0,
          name: Some("t"),
          relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: sp, },
          prefer_cte: false,
        },
      ],
      columns: [
        { id: 0, name: Some("x"), origin: TableColumn(0, 0, "x"), span: sp, },
        {
          id: 1,
          name: Some("deep"),
          origin: Computed(expr, Derived),
          span: sp,
        },
      ],
      relation: {
        kind: Pipeline([
          From(tref),
          Compute({
            id: 1,
            expr,
            window: None,
            is_aggregation: false,
            name: Some("deep"),
            span: sp,
          }),
          Select([1]),
        ]),
        columns: [Single(Some("deep"))],
        span: sp,
      },
    }
  }
  // 250 iterations => depth 501 <= LINEAGE_HARD_MAX_DEPTH (512): traced completely
  let lin_ok = analyze(make_deep_query(250))
  assert_false(lin_ok.is_incomplete)
  assert_eq(lin_ok.columns[0].sources.length(), 1)
  assert_eq(lin_ok.columns[0].sources[0].qualified_name(), "t.x")
  assert_eq(lin_ok.columns[0].transforms, [Derived])
  // 500 iterations => depth 1001 > LINEAGE_HARD_MAX_DEPTH (512): degrades cleanly to incomplete
  let lin_over = analyze(make_deep_query(500))
  assert_true(lin_over.is_incomplete)
  assert_eq(lin_over.columns.length(), 0)
}

///|
test "wb: legal non-pipeline roots (ExternRef, Literal, SString, Loop) preserve optional IDs" {
  let sp = empty_span()

  // 1. Root ExternRef
  let q_ext : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: {
      kind: ExternRef(["analytics", "events"]),
      columns: [Wildcard],
      span: sp,
    },
  }
  let l_ext = analyze(q_ext)
  assert_false(l_ext.is_incomplete)
  assert_eq(l_ext.source_tables.length(), 1)
  assert_eq(l_ext.source_tables[0].table_id, None)
  assert_eq(l_ext.source_tables[0].path, ["analytics", "events"])
  assert_eq(l_ext.columns.length(), 1)
  assert_eq(l_ext.columns[0].cid, None)
  assert_true(l_ext.columns[0].is_wildcard)
  assert_eq(l_ext.columns[0].sources[0].table_id, None)
  assert_eq(l_ext.columns[0].sources[0].table_ref_id, None)
  assert_eq(l_ext.columns[0].sources[0].qualified_name(), "analytics.events.*")

  // 2. Root Literal
  let q_lit : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: {
      kind: Literal(["x", "y"], [
        [
          { kind: Param("p"), span: sp, },
          { kind: Literal(Int("1")), span: sp, },
        ],
      ]),
      columns: [Single(Some("x")), Single(Some("y"))],
      span: sp,
    },
  }
  let l_lit = analyze(q_lit)
  assert_false(l_lit.is_incomplete)
  assert_eq(l_lit.columns.length(), 2)
  assert_eq(l_lit.columns[0].cid, None)
  assert_eq(l_lit.columns[0].params, ["p"])
  assert_eq(l_lit.columns[0].sources[0].qualified_name(), "<inline>.x")
  assert_eq(l_lit.columns[1].params, [])
  assert_eq(l_lit.columns[1].sources[0].qualified_name(), "<inline>.y")

  // 3. Root SString
  let q_ss : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: {
      kind: SString([
        Literal("SELECT * FROM raw WHERE k = "),
        Expr({ kind: Param("k"), span: sp, }, None),
      ]),
      columns: [Wildcard],
      span: sp,
    },
  }
  let l_ss = analyze(q_ss)
  assert_false(l_ss.is_incomplete)
  assert_eq(l_ss.columns.length(), 1)
  assert_eq(l_ss.columns[0].cid, None)
  assert_true(l_ss.columns[0].is_opaque)
  assert_eq(l_ss.columns[0].params, ["k"])
  assert_eq(l_ss.columns[0].transforms, [SStringOpaque])

  // 4. Root Loop
  let init_tref : @rq.TableRef = {
    id: 0,
    source: 0,
    columns: [(Single(Some("n")), 0)],
    name: Some("seed"),
  }
  let self_tref : @rq.TableRef = {
    id: 1,
    source: 99,
    columns: [(Single(Some("n")), 1)],
    name: None,
  }
  let step_expr : @rq.Expr = {
    kind: Binary(Add, { kind: ColumnRef(1), span: sp, }, {
      kind: Literal(Int("1")),
      span: sp,
    }),
    span: sp,
  }
  let q_loop : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("seed"),
        relation: {
          kind: ExternRef(["seed"]),
          columns: [Single(Some("n"))],
          span: sp,
        },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: Some("n"), origin: TableColumn(0, 0, "n"), span: sp, },
      { id: 1, name: Some("n"), origin: TableColumn(0, 0, "n"), span: sp, },
      {
        id: 2,
        name: Some("n"),
        origin: Computed(step_expr, Derived),
        span: sp,
      },
    ],
    relation: {
      kind: Loop(init_tref, self_tref, [
        From(self_tref),
        Compute({
          id: 2,
          expr: step_expr,
          window: None,
          is_aggregation: false,
          name: Some("n"),
          span: sp,
        }),
        Select([2]),
      ]),
      columns: [Single(Some("n"))],
      span: sp,
    },
  }
  let l_loop = analyze(q_loop)
  assert_false(l_loop.is_incomplete)
  assert_eq(l_loop.columns.length(), 1)
  assert_eq(l_loop.columns[0].cid, None)
  assert_eq(l_loop.columns[0].sources[0].qualified_name(), "seed.n")
  assert_eq(l_loop.columns[0].transforms, [Derived, Looped])
}

///|
test "wb: malformed, cyclic, sparse-ID, and multi-wildcard synthetic RQ degrade safely with is_incomplete" {
  let sp = empty_span()

  // 1. Pipeline missing trailing `Select`
  let q_no_sel : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [],
    columns: [],
    relation: { kind: Pipeline([]), columns: [Single(Some("a"))], span: sp, },
  }
  let l_no_sel = analyze(q_no_sel)
  assert_true(l_no_sel.is_incomplete)
  assert_eq(l_no_sel.columns.length(), 1)
  assert_true(l_no_sel.columns[0].is_incomplete)
  assert_eq(l_no_sel.columns[0].cid, None)

  // 2. Sparse IDs + dangling `ColumnRef(9999)` + Select slot mismatch
  let tref_sparse : @rq.TableRef = {
    id: 700,
    source: 50000,
    columns: [(Single(Some("ok_col")), 100000)],
    name: Some("t"),
  }
  let q_sparse : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 50000,
        name: Some("t"),
        relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: sp, },
        prefer_cte: false,
      },
    ],
    columns: [
      {
        id: 100000,
        name: Some("ok_col"),
        origin: TableColumn(50000, 700, "ok_col"),
        span: sp,
      },
    ],
    relation: {
      kind: Pipeline([From(tref_sparse), Select([100000, 9999])]),
      columns: [Single(Some("ok_col"))],
      span: sp,
    },
  }
  let l_sparse = analyze(q_sparse)
  assert_true(l_sparse.is_incomplete)
  assert_eq(l_sparse.columns.length(), 2)
  assert_eq(l_sparse.columns[0].sources[0].qualified_name(), "t.ok_col")
  assert_false(l_sparse.columns[0].is_incomplete)
  assert_true(l_sparse.columns[1].is_incomplete)

  // 3. Cyclic Computed columns + cyclic TableDecl terminate cleanly
  let q_cyc : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("c0"),
        relation: {
          kind: Pipeline([
            From({ id: 0, source: 1, columns: [(Wildcard, 2)], name: None, }),
            Select([2]),
          ]),
          columns: [Wildcard],
          span: sp,
        },
        prefer_cte: true,
      },
      {
        id: 1,
        name: Some("c1"),
        relation: {
          kind: Pipeline([
            From({ id: 1, source: 0, columns: [(Wildcard, 3)], name: None, }),
            Select([3]),
          ]),
          columns: [Wildcard],
          span: sp,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      {
        id: 0,
        name: Some("x"),
        origin: Computed({ kind: ColumnRef(1), span: sp, }, Derived),
        span: sp,
      },
      {
        id: 1,
        name: Some("y"),
        origin: Computed({ kind: ColumnRef(0), span: sp, }, Derived),
        span: sp,
      },
      { id: 2, name: None, origin: TableWildcard(1, 0), span: sp, },
      { id: 3, name: None, origin: TableWildcard(0, 1), span: sp, },
    ],
    relation: {
      kind: Pipeline([Select([0, 2])]),
      columns: [Single(Some("x")), Wildcard],
      span: sp,
    },
  }
  let (l_cyc, cyc_stats) = analyze_with_stats(q_cyc)
  assert_eq(l_cyc.columns.length(), 2)
  assert_true(cyc_stats.expanded_col_states <= 10)
  // Non-Loop cyclic Computed (`x <-> y`) and cyclic Pipeline (`c0 <-> c1`) MUST mark `is_incomplete`!
  assert_true(l_cyc.is_incomplete)
  assert_true(l_cyc.columns[0].is_incomplete)
  assert_true(l_cyc.columns[1].is_incomplete)

  // 4. Multi-wildcard CTE materialized column keeps candidate wildcards + sets `is_incomplete`
  let q_mwc : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("a"),
        relation: { kind: ExternRef(["a"]), columns: [Wildcard], span: sp, },
        prefer_cte: false,
      },
      {
        id: 1,
        name: Some("b"),
        relation: { kind: ExternRef(["b"]), columns: [Wildcard], span: sp, },
        prefer_cte: false,
      },
      {
        id: 2,
        name: Some("j"),
        relation: {
          kind: Pipeline([
            From({
              id: 0,
              source: 0,
              columns: [(Wildcard, 0)],
              name: Some("a"),
            }),
            Join(
              Inner,
              { id: 1, source: 1, columns: [(Wildcard, 1)], name: Some("b"), },
              { kind: Literal(Bool(true)), span: sp, },
              sp,
            ),
            Select([0, 1]),
          ]),
          columns: [Wildcard, Wildcard],
          span: sp,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 0), span: sp, },
      { id: 1, name: None, origin: TableWildcard(1, 1), span: sp, },
      { id: 2, name: None, origin: TableWildcard(2, 2), span: sp, },
      { id: 3, name: None, origin: TableWildcard(2, 2), span: sp, },
      // Appended materialized column `x` at slot index 2 (>= 2) cannot disambiguate `a.*` vs `b.*`
      { id: 4, name: Some("x"), origin: TableColumn(2, 2, "x"), span: sp, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 2,
          source: 2,
          columns: [(Wildcard, 2), (Wildcard, 3), (Single(Some("x")), 4)],
          name: Some("j"),
        }),
        Select([4]),
      ]),
      columns: [Single(Some("x"))],
      span: sp,
    },
  }
  let l_mwc = analyze(q_mwc)
  assert_true(l_mwc.is_incomplete)
  assert_true(l_mwc.columns[0].is_incomplete)
  assert_eq(l_mwc.columns[0].sources.length(), 2)
  assert_eq(l_mwc.columns[0].sources[0].qualified_name(), "a.*")
  assert_eq(l_mwc.columns[0].sources[1].qualified_name(), "b.*")
  assert_true(l_mwc.columns[0].sources[0].is_wildcard)
  assert_true(l_mwc.columns[0].sources[1].is_wildcard)

  // 5. Control-char escaping `< 0x20` (`\u0007`, `\u001f`) in `json.mbt`
  let ctrl_ref : SourceRef = {
    kind: ExternTable,
    table_id: None,
    table_ref_id: None,
    table_path: ["t\u{0007}\u{001F}"],
    table_alias: None,
    column: Some("c\b\u{000C}\r\n\t\"\\"),
    is_wildcard: false,
    role: Direct,
  }
  let cj = ctrl_ref.to_json()
  assert_eq(
    cj, "{\"kind\":\"extern_table\",\"table_id\":null,\"table_ref_id\":null,\"table_path\":[\"t\\u0007\\u001f\"],\"table_alias\":null,\"column\":\"c\\b\\f\\r\\n\\t\\\"\\\\\",\"is_wildcard\":false,\"role\":\"direct\",\"qualified_name\":\"t\\u0007\\u001f.c\\b\\f\\r\\n\\t\\\"\\\\\"}",
  )

  // 6. Malformed self-cyclic `Loop.initial` with `std.count([])` terminates iteratively
  //    (zero stack recursion!) and marks `is_incomplete = true` because the rowset is ungrounded.
  let count_expr : @rq.Expr = { kind: BuiltinCall("std.count", []), span: sp, }
  let q_loop_cyc : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("bad_loop"),
        relation: {
          kind: Loop(
            { id: 10, source: 0, columns: [(Wildcard, 0)], name: None, },
            { id: 11, source: 0, columns: [(Wildcard, 1)], name: None, },
            [],
          ),
          columns: [Wildcard],
          span: sp,
        },
        prefer_cte: true,
      },
    ],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 10), span: sp, },
      { id: 1, name: None, origin: TableWildcard(0, 11), span: sp, },
      { id: 2, name: None, origin: TableWildcard(0, 12), span: sp, },
      {
        id: 3,
        name: Some("cnt"),
        origin: Computed(count_expr, Aggregated),
        span: sp,
      },
    ],
    relation: {
      kind: Pipeline([
        From({ id: 12, source: 0, columns: [(Wildcard, 2)], name: None, }),
        Compute({
          id: 3,
          expr: count_expr,
          window: None,
          is_aggregation: true,
          name: Some("cnt"),
          span: sp,
        }),
        Aggregate([], [3]),
        Select([3]),
      ]),
      columns: [Single(Some("cnt"))],
      span: sp,
    },
  }
  let (l_lcyc, lcyc_stats) = analyze_with_stats(q_loop_cyc)
  assert_true(l_lcyc.is_incomplete)
  assert_true(l_lcyc.columns[0].is_incomplete)
  assert_true(lcyc_stats.expanded_rowset_states <= 5)

  // 7. Synthetic `Filter` directly containing 0-arg `std.count([])` captures `t.*:predicate`
  let q_pred_cnt : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [
      {
        id: 0,
        name: Some("t"),
        relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: sp, },
        prefer_cte: false,
      },
    ],
    columns: [
      { id: 0, name: Some("id"), origin: TableColumn(0, 0, "id"), span: sp, },
    ],
    relation: {
      kind: Pipeline([
        From({
          id: 0,
          source: 0,
          columns: [(Single(Some("id")), 0)],
          name: Some("t"),
        }),
        Filter({
          kind: Binary(Gt, { kind: BuiltinCall("std.count", []), span: sp, }, {
            kind: Literal(Int("0")),
            span: sp,
          }),
          span: sp,
        }),
        Select([0]),
      ]),
      columns: [Single(Some("id"))],
      span: sp,
    },
  }
  let l_pcnt = analyze(q_pred_cnt)
  assert_false(l_pcnt.is_incomplete)
  assert_eq(l_pcnt.predicate_sources.length(), 1)
  assert_eq(l_pcnt.predicate_sources[0].qualified_name(), "t.*")
  assert_eq(l_pcnt.predicate_sources[0].role, Predicate)
}

///|
test "wb: lineage_should_inline_from_table_decl_budgeted matches @rq.should_inline_from_table_decl across all inlining conditions" {
  let sp = empty_span()
  let base_tbl : @rq.TableDecl = {
    id: 0,
    name: Some("t"),
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: sp, },
    prefer_cte: false,
  }
  let check_parity = fn(
    query : @rq.Query,
    decl : @rq.TableDecl,
    tref : @rq.TableRef,
    transforms : Array[@rq.Transform],
    expected : Bool,
  ) -> Unit raise {
    let rq_res = @rq.should_inline_from_table_decl(
      query, decl, tref, transforms,
    )
    let (lin_res, ok) = lineage_should_inline_from_table_decl_budgeted(
      query,
      decl,
      tref,
      transforms,
      Map([]),
      Map([]),
      Map([]),
      [0],
    )
    assert_true(ok)
    assert_eq(rq_res, expected)
    assert_eq(lin_res, rq_res)
  }

  // Case 1: Open consumer selecting [Wildcard, k] over wildcard+single decl (no sort, no window, no shadow) -> false
  let d1 : @rq.TableDecl = {
    id: 1,
    name: Some("d1"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Compute({
          id: 2,
          expr: { kind: ColumnRef(1), span: sp, },
          window: None,
          is_aggregation: false,
          name: Some("k"),
          span: sp,
        }),
        Select([0, 2]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: sp,
    },
    prefer_cte: false,
  }
  let tref1 : @rq.TableRef = {
    id: 2,
    source: 1,
    columns: [(Wildcard, 3), (Single(Some("k")), 4)],
    name: None,
  }
  let q_base : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [base_tbl, d1],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 1), span: sp, },
      { id: 1, name: Some("x"), origin: TableColumn(0, 1, "x"), span: sp, },
      {
        id: 2,
        name: Some("k"),
        origin: Computed({ kind: ColumnRef(1), span: sp, }, Derived),
        span: sp,
      },
      { id: 3, name: None, origin: TableWildcard(1, 2), span: sp, },
      { id: 4, name: Some("k"), origin: TableColumn(1, 2, "k"), span: sp, },
    ],
    relation: {
      kind: Pipeline([
        From(tref1),
        Filter({ kind: Literal(Bool(true)), span: sp, }),
        Select([3, 4]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: sp,
    },
  }
  check_parity(
    q_base,
    d1,
    tref1,
    [
      From(tref1),
      Filter({ kind: Literal(Bool(true)), span: sp, }),
      Select([3, 4]),
    ],
    false,
  )

  // Case 2: Closed consumer selecting only [k] -> true
  check_parity(q_base, d1, tref1, [From(tref1), Select([4])], true)

  // Case 3: Open consumer referencing extra single column `k` in Filter -> true
  check_parity(
    q_base,
    d1,
    tref1,
    [
      From(tref1),
      Filter({
        kind: Binary(Gt, { kind: ColumnRef(4), span: sp, }, {
          kind: Literal(Int("0")),
          span: sp,
        }),
        span: sp,
      }),
      Select([3, 4]),
    ],
    true,
  )

  // Case 4: Open consumer with reordered Select([4, 3]) -> true
  check_parity(q_base, d1, tref1, [From(tref1), Select([4, 3])], true)

  // Case 5: Decl with trailing untaken sort -> true
  let d_sort : @rq.TableDecl = {
    id: 1,
    name: Some("d_sort"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Sort([{ direction: Asc, column: 1, }]),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_sort : @rq.Query = { ..q_base, tables: [base_tbl, d_sort], }
  check_parity(q_sort, d_sort, tref1, [From(tref1), Select([3])], true)

  // Case 6: Decl with sort followed by empty Take(None, None) (NOT noop in rq::take_is_noop_rq!) -> false
  let d_take_none : @rq.TableDecl = {
    id: 1,
    name: Some("d_take_none"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Sort([{ direction: Asc, column: 1, }]),
        Take({ range_start: None, range_end: None, partition: [], sort: [], }),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_take_none : @rq.Query = { ..q_base, tables: [base_tbl, d_take_none], }
  check_parity(
    q_take_none,
    d_take_none,
    tref1,
    [From(tref1), Select([3])],
    false,
  )

  // Case 7: Decl with sort followed by noop Take(Some(0x1), None) -> true
  let d_take_noop : @rq.TableDecl = {
    id: 1,
    name: Some("d_take_noop"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Sort([{ direction: Asc, column: 1, }]),
        Take({
          range_start: Some({ kind: Literal(Int("0x1")), span: sp, }),
          range_end: None,
          partition: [],
          sort: [],
        }),
        Select([0]),
      ]),
      columns: [Wildcard],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_take_noop : @rq.Query = { ..q_base, tables: [base_tbl, d_take_noop], }
  check_parity(
    q_take_noop,
    d_take_noop,
    tref1,
    [From(tref1), Select([3])],
    true,
  )

  // Case 8: Decl with wildcard+single AND window compute under open consumer -> true
  let d_win : @rq.TableDecl = {
    id: 1,
    name: Some("d_win"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Compute({
          id: 2,
          expr: { kind: ColumnRef(1), span: sp, },
          window: Some({
            frame: None,
            partition: [],
            sort: [{ direction: Asc, column: 1, }],
          }),
          is_aggregation: false,
          name: Some("k"),
          span: sp,
        }),
        Select([0, 2]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_win : @rq.Query = { ..q_base, tables: [base_tbl, d_win], }
  check_parity(q_win, d_win, tref1, [From(tref1), Select([3, 4])], true)

  // Case 9: Decl whose inner compute references column `k` shadowing extra single `k` -> true
  let d_shadow : @rq.TableDecl = {
    id: 1,
    name: Some("d_shadow"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("k")), 1)],
          name: None,
        }),
        Compute({
          id: 2,
          expr: { kind: ColumnRef(1), span: sp, },
          window: None,
          is_aggregation: false,
          name: Some("k"),
          span: sp,
        }),
        Select([0, 2]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_shadow : @rq.Query = {
    ..q_base,
    tables: [base_tbl, d_shadow],
    columns: [
      { id: 0, name: None, origin: TableWildcard(0, 1), span: sp, },
      { id: 1, name: Some("k"), origin: TableColumn(0, 1, "k"), span: sp, },
      {
        id: 2,
        name: Some("k"),
        origin: Computed({ kind: ColumnRef(1), span: sp, }, Derived),
        span: sp,
      },
      { id: 3, name: None, origin: TableWildcard(1, 2), span: sp, },
      { id: 4, name: Some("k"), origin: TableColumn(1, 2, "k"), span: sp, },
    ],
  }
  check_parity(q_shadow, d_shadow, tref1, [From(tref1), Select([3, 4])], true)

  // Case 10: Decl with anonymous Single(None) column under open consumer -> true
  let d_anon : @rq.TableDecl = {
    id: 1,
    name: Some("d_anon"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, 0), (Single(Some("x")), 1)],
          name: None,
        }),
        Compute({
          id: 2,
          expr: { kind: ColumnRef(1), span: sp, },
          window: None,
          is_aggregation: false,
          name: None,
          span: sp,
        }),
        Select([0, 2]),
      ]),
      columns: [Wildcard, Single(None)],
      span: sp,
    },
    prefer_cte: false,
  }
  let q_anon : @rq.Query = { ..q_base, tables: [base_tbl, d_anon], }
  check_parity(q_anon, d_anon, tref1, [From(tref1), Select([3, 4])], true)
}
