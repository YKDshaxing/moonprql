///|
fn wb_make_open_table_chain(
  chain_len : Int32,
  with_base_window : Bool,
) -> Query {
  let z = @syntax.Span::empty(0)
  let tables : Array[TableDecl] = [
    {
      id: 0,
      name: Some("base_ext"),
      relation: { kind: ExternRef(["base_ext"]), columns: [Wildcard], span: z, },
      prefer_cte: false,
    },
  ]
  let cols : Array[ColumnMeta] = []
  let mut next_cid : Int32 = 0
  let alloc_col = fn(name : String?, origin : ColumnOrigin) -> Int32 {
    let cid = next_cid
    next_cid += 1
    cols.push({ id: cid, name, origin, span: z, })
    cid
  }
  // Table 1: base pipeline deriving `k` (optionally with a window compute)
  let b_wc = alloc_col(None, TableWildcard(0, 1))
  let b_x = alloc_col(Some("x"), TableColumn(0, 1, "x"))
  let k_expr : Expr = {
    kind: Binary(Add, { kind: ColumnRef(b_x), span: z, }, {
      kind: Literal(Int("1")),
      span: z,
    }),
    span: z,
  }
  let b_k = alloc_col(
    Some("k"),
    Computed(k_expr, if with_base_window { Windowed } else { Derived }),
  )
  let base_win : Window? = if with_base_window {
    Some({
      frame: None,
      partition: [],
      sort: [{ direction: Asc, column: b_x, }],
    })
  } else {
    None
  }
  tables.push({
    id: 1,
    name: Some("a0"),
    relation: {
      kind: Pipeline([
        From({
          id: 1,
          source: 0,
          columns: [(Wildcard, b_wc), (Single(Some("x")), b_x)],
          name: None,
        }),
        Compute({
          id: b_k,
          expr: k_expr,
          window: base_win,
          is_aggregation: false,
          name: Some("k"),
          span: z,
        }),
        Select([b_wc, b_k]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: z,
    },
    prefer_cte: false,
  })
  for step in 1..<=chain_len {
    let tid = step + 1
    let wc_cid = alloc_col(None, TableWildcard(tid - 1, tid))
    let k_cid = alloc_col(Some("k"), TableColumn(tid - 1, tid, "k"))
    tables.push({
      id: tid,
      name: Some("a\{step}"),
      relation: {
        kind: Pipeline([
          From({
            id: tid,
            source: tid - 1,
            columns: [(Wildcard, wc_cid), (Single(Some("k")), k_cid)],
            name: None,
          }),
          Filter({ kind: Literal(Bool(true)), span: z, }),
          Select([wc_cid, k_cid]),
        ]),
        columns: [Wildcard, Single(Some("k"))],
        span: z,
      },
      prefer_cte: false,
    })
  }
  let top_tid = chain_len + 1
  let top_wc = alloc_col(None, TableWildcard(top_tid, top_tid + 1))
  let top_k = alloc_col(Some("k"), TableColumn(top_tid, top_tid + 1, "k"))
  {
    def: QueryDef::empty(),
    tables,
    columns: cols,
    relation: {
      kind: Pipeline([
        From({
          id: top_tid + 1,
          source: top_tid,
          columns: [(Wildcard, top_wc), (Single(Some("k")), top_k)],
          name: None,
        }),
        Select([top_wc, top_k]),
      ]),
      columns: [Wildcard, Single(Some("k"))],
      span: z,
    },
  }
}

///|
test "wb: open-table chains visit each TableDecl strictly linearly (O(N), never O(N^2))" {
  // 1. Window-free open chains of length 20, 40, 80 (exact Astra R2 #3.2 scaling check)
  let mut win_20 : Int32 = 0
  let mut win_80 : Int32 = 0
  for n in [20, 40, 80] {
    let q = wb_make_open_table_chain(n, false)
    let (deps, win_visits, sort_visits, overflow) = inspect_rank_execution_deps_counted(
      q,
    )
    assert_false(overflow)
    assert_eq(deps.length(), 0)
    // Total tables = n + 2; each table must be visited at most once (<= n + 5).
    assert_true(win_visits <= n + 5)
    assert_true(sort_visits <= n + 5)
    if n == 20 {
      win_20 = win_visits
    } else if n == 80 {
      win_80 = win_visits
    }
  }
  // 4x chain length must stay strictly linear (< 5x visits, nowhere near 16x quadratic!)
  assert_true(win_20 > 0 && win_80 < win_20 * 5)

  // 2. Windowed-base open chains of length 20, 40, 80 also stay strictly linear via ancestor-path memoization
  let mut wtrue_20 : Int32 = 0
  let mut wtrue_80 : Int32 = 0
  for n in [20, 40, 80] {
    let q = wb_make_open_table_chain(n, true)
    let (deps, win_visits, sort_visits, overflow) = inspect_rank_execution_deps_counted(
      q,
    )
    assert_false(overflow)
    assert_eq(deps.length(), 0)
    assert_true(win_visits <= n + 5)
    assert_true(sort_visits <= n + 5)
    if n == 20 {
      wtrue_20 = win_visits
    } else if n == 80 {
      wtrue_80 = win_visits
    }
  }
  assert_true(wtrue_20 > 0 && wtrue_80 < wtrue_20 * 5)
}

///|
test "wb: non-URI nested ?k=v recursion stops at depth 2 with bounded ops" {
  let sb = StringBuilder()
  sb.write_string("https://h/f?next=")
  for _ in 0..<50 {
    sb.write_string("x=r?")
  }
  sb.write_string("token=DEEP_SECRET")
  let ops : Array[Int32] = [0]
  let (red, changed) = redact_uri_credentials_depth(
    sb.to_string(),
    URI_REDACT_MAX_DEPTH,
    ops,
  )
  assert_true(changed)
  assert_false(red.contains("DEEP_SECRET"))
  assert_eq(red, "https://h/f?next=x=r?x=r?x=***")
  // Stopped at depth 2 instead of traversing all 50 nested layers
  assert_true(ops[0] < 200)
}
