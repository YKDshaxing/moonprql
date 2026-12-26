///|
fn assert_ok_resolve(source : String) -> @rq.Query raise {
  let q = match @semantic.resolve(source) {
    Ok(q) => q
    Err(e) => fail("expected resolve success, got error:\n" + e.render(source))
  }
  assert_rq_invariants(q)
  q
}

///|
fn assert_err_resolve(
  source : String,
  expected : @semantic.SemanticErrorCode,
) -> @semantic.SemanticError raise {
  match @semantic.resolve(source) {
    Ok(_) =>
      fail(
        "expected semantic error `\{expected.as_str()}`, but resolved ok:\n" +
        source,
      )
    Err(e) => {
      assert_eq(e.code, expected)
      e
    }
  }
}

///|
fn assert_err_resolve_with_limits(
  source : String,
  limits : @rq.CompileLimits,
  expected : @semantic.SemanticErrorCode,
) -> @semantic.SemanticError raise {
  match @semantic.resolve_with_limits(source, limits) {
    Ok(_) =>
      fail(
        "expected semantic error `\{expected.as_str()}` with limits, but resolved ok:\n" +
        source,
      )
    Err(e) => {
      assert_eq(e.code, expected)
      e
    }
  }
}

///|
fn assert_pipeline_invariants(
  transforms : Array[@rq.Transform],
  rel_cols : Array[@rq.RelationColumn],
) -> Unit raise {
  assert_true(!transforms.is_empty())
  guard transforms[transforms.length() - 1] is Select(select_cids) else {
    fail("RelationKind::Pipeline must end with Transform::Select")
  }
  assert_eq(select_cids.length(), rel_cols.length())
  for tr in transforms {
    match tr {
      Compute(comp) =>
        match comp.window {
          Some(win) => {
            guard comp.expr.kind is BuiltinCall(fn_name, _) else {
              fail(
                "windowed Compute must contain a single atomic BuiltinCall, found non-call",
              )
            }
            if fn_name == "std.lag" ||
              fn_name == "std.lead" ||
              fn_name == "std.rank" ||
              fn_name == "std.rank_dense" ||
              fn_name == "std.row_number" {
              assert_eq(win.frame, None)
            }
          }
          None => ()
        }
      _ => ()
    }
  }
}

///|
/// Verify global RQ IR invariants on every resolved query.
fn assert_rq_invariants(q : @rq.Query) -> Unit raise {
  for i in 0..<q.columns.length() {
    assert_eq(q.columns[i].id, i)
  }
  for i in 0..<q.tables.length() {
    assert_eq(q.tables[i].id, i)
    match q.tables[i].relation.kind {
      Pipeline(trs) =>
        assert_pipeline_invariants(trs, q.tables[i].relation.columns)
      Loop(_, self_ref, step_trs) => {
        assert_eq(self_ref.source, i)
        assert_true(q.tables[i].prefer_cte)
        assert_true(!step_trs.is_empty())
        guard step_trs[0] is From(first_ref) else {
          fail("Loop step must start with From(self_ref)")
        }
        assert_eq(first_ref.id, self_ref.id)
        guard step_trs[step_trs.length() - 1] is Select(_) else {
          fail("Loop step must end with Select")
        }
      }
      _ => ()
    }
  }
  match q.relation.kind {
    Pipeline(trs) => assert_pipeline_invariants(trs, q.relation.columns)
    _ => ()
  }
}

///|
test "prql header directive validates all 14 targets (13 concrete + sql.any) and rejects invalid headers" {
  let targets = @semantic.supported_targets()
  assert_eq(targets.length(), 14)
  assert_true(targets.contains("sql.any"))
  assert_true(targets.contains("sql.oracle"))
  assert_true(targets.contains("sql.mssql"))
  assert_true(targets.contains("sql.snowflake"))
  assert_true(targets.contains("sql.redshift"))
  assert_true(targets.contains("sql.glaredb"))
  assert_true(targets.contains("sql.ansi"))
  for t in targets {
    let q = assert_ok_resolve(
      "prql target:\{t} version:\"0.13\"\nfrom employees\nselect {id}",
    )
    assert_eq(q.def.target, Some(t))
    assert_eq(q.def.version, Some("0.13"))
  }
  let _ = assert_err_resolve(
    "prql target:sql.unknown\nfrom employees",
    UnknownTarget,
  )
  let _ = assert_err_resolve("prql foo:bar\nfrom employees", InvalidHeader)
  let _ = assert_err_resolve("prql target:123\nfrom employees", InvalidHeader)
  let _ = assert_err_resolve("prql version:123\nfrom employees", InvalidHeader)
  let _ = assert_err_resolve(
    "prql target:sql.sqlite\nprql target:sql.postgres\nfrom employees",
    SyntaxError,
  )
  let _ = assert_err_resolve(
    "module m {\n  prql target:sql.sqlite\n}\nfrom employees",
    SyntaxError,
  )
  // Missing / multiple queries and wrapped syntax errors
  let _ = assert_err_resolve("let x = 1", MissingQuery)
  let _ = assert_err_resolve("from a\ninto t", MissingQuery)
  let _ = assert_err_resolve("from a\n\nfrom b", InvalidArgument)
  let _ = assert_err_resolve("from (", SyntaxError)
}

///|
test "prql header checks Cargo version requirements against 0.13.14" {
  let matching = [
    "0", "0.13", "0.13.14", "^0.13.10", "~0.13", "~0.13.14", ">=0.13.14", "<=0.13",
    ">0.13.13", "=0.13", "=0.13.14", "<0.14", "*", "x", "0.13.*", "0.X.*", "^0.13.*",
    " >= 0.13.0 , < 0.14.0 ", "0.13.x, >0.13.13", ">=0.13.14-rc.1", "~0.13.14+build.001",
    "<18446744073709551615.0.0",
  ]
  for req in matching {
    let query = assert_ok_resolve("prql version:\"\{req}\"\nfrom employees")
    assert_eq(query.def.version, Some(req))
  }
  let unmet = [
    ">=999.0.0", ">=0.14", "0.12", "0.13.15", "1", "^0.0.1", "~0.12", "~0.13.15",
    "<=0.13.13", ">0.13", "=0.13.13", "<0.13", "=0.13.14-rc.1", "<0.13.14-rc.1",
    "0.12.*", ">=0.13, <0.13.14",
  ]
  for req in unmet {
    let err = assert_err_resolve(
      "prql version:\"\{req}\"\nfrom employees",
      InvalidHeader,
    )
    assert_true(err.message.contains("does not satisfy"))
  }
  let malformed = [
    "", " ", "bad", "v0.13", "0..13", ".13", "0.13.", "0.13.14.0", "00.13", "0.013",
    "0.13.014", "18446744073709551616", "0.13-rc", "0.13.14-", "0.13.14-rc.01", "0.13.14+",
    "0.13.14+foo..bar", "0.*.14", "= *", "*, >=0.13", ">=0.13 <0.14", ">=0.13 || <0.14",
    "0.13,", ",0.13", "0.13,,<0.14",
  ]
  for req in malformed {
    let err = assert_err_resolve(
      "prql version:\"\{req}\"\nfrom employees",
      InvalidHeader,
    )
    assert_true(err.message.contains("invalid PRQL version requirement"))
  }
  let _ = assert_err_resolve(
    "prql version:\"0.13\"\nprql version:\"*\"\nfrom employees",
    SyntaxError,
  )
}

///|
test "basic transforms: from, filter, derive overwrite & left-to-right, select, sort, take" {
  let src =
    #|from e=employees
    #|filter e.active == true && e.salary >= $min_sal
    #|derive {
    #|  bonus = e.salary * 0.1,
    #|  total = e.salary + bonus,
    #|  bonus = total * 0.05,
    #|}
    #|select {e.id, total, bonus}
    #|sort {-(total + bonus), e.id}
    #|take 5..15
  let q = assert_ok_resolve(src)
  assert_eq(q.tables.length(), 1)
  assert_eq(q.tables[0].prefer_cte, false)
  // Output columns must be [id, total, bonus] without the anonymous sort Compute
  assert_eq(q.relation.columns.length(), 3)
  assert_eq(q.relation.columns[0], Single(Some("id")))
  assert_eq(q.relation.columns[1], Single(Some("total")))
  assert_eq(q.relation.columns[2], Single(Some("bonus")))
  guard q.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  // Find Sort and Take transforms
  let mut saw_sort = false
  let mut saw_take = false
  for tr in trs {
    match tr {
      Sort(keys) => {
        saw_sort = true
        assert_eq(keys.length(), 2)
        assert_eq(keys[0].direction, Desc)
        assert_eq(keys[1].direction, Asc)
        // First sort key is an anonymous Computed column not in output Select
        let sort_meta = q.columns[keys[0].column]
        assert_eq(sort_meta.name, None)
        guard sort_meta.origin is Computed(_, Derived) else {
          fail("expected materialized sort Compute")
        }
      }
      Take(tk) => {
        saw_take = true
        assert_eq(tk.sort.length(), 2)
        guard tk.range_start is Some({ kind: Literal(Int("5")), .. }) else {
          fail("expected take start 5")
        }
        guard tk.range_end is Some({ kind: Literal(Int("15")), .. }) else {
          fail("expected take end 15")
        }
      }
      _ => ()
    }
  }
  assert_true(saw_sort)
  assert_true(saw_take)

  // Validate derive overwriting an explicit Single column replaces it in-place (no duplicate)
  let q_ov = assert_ok_resolve(
    "from [{a = 1, b = 2}]\nderive {a = a + 10, c = a * 2}",
  )
  assert_eq(q_ov.relation.columns.length(), 3)
  assert_eq(q_ov.relation.columns[0], Single(Some("a")))
  assert_eq(q_ov.relation.columns[1], Single(Some("b")))
  assert_eq(q_ov.relation.columns[2], Single(Some("c")))

  // Validate take range boundary errors
  let _ = assert_ok_resolve("from t | take 0")
  let _ = assert_ok_resolve("from t | take ..10")
  let _ = assert_ok_resolve("from t | take 5..")
  let _ = assert_ok_resolve("from t | take 1..1")
  let _ = assert_err_resolve("from t | take -5", InvalidTakeRange)
  let _ = assert_err_resolve("from t | take 0..5", InvalidTakeRange)
  let _ = assert_err_resolve("from t | take 10..5", InvalidTakeRange)
  let _ = assert_err_resolve("from t | take ..", InvalidTakeRange)
  let _ = assert_err_resolve("from t | take \"ten\"", InvalidTakeRange)
}

///|
test "derive binds an input overwrite within one tuple and across stages" {
  let cases = [
    ("derive {x=x+1,y=x*10}", false),
    ("derive {x=x+1} | derive {y=x*10}", true),
  ]
  for case in cases {
    let (derive_stages, reads_updated_x) = case
    let q = assert_ok_resolve("from [{x=2}] | \{derive_stages} | select {x,y}")
    guard q.relation.kind is Pipeline(transforms) &&
      transforms.last() is Some(Select([x_cid, y_cid])) else {
      fail("expected final select of x and y")
    }
    guard q.columns[x_cid].origin
      is Computed(
        { kind: Binary(Add, { kind: ColumnRef(input_x), .. }, _), .. },
        Derived,
      ) else {
      fail("expected x to be derived from the input column")
    }
    guard q.columns[y_cid].origin
      is Computed(
        { kind: Binary(Mul, { kind: ColumnRef(y_input), .. }, _), .. },
        Derived,
      ) else {
      fail("expected y to multiply a column")
    }
    assert_eq(y_input, if reads_updated_x { x_cid } else { input_x })
  }
}

///|
test "qualified wildcard reads restore the input binding within a derive tuple" {
  let cases = [
    ("derive {x=100,k=t.x,m=x}", true),
    ("derive {x=100,k=t.x,m=this.x}", true),
    // Round 4 stage-entry authority: a name already bound at stage entry keeps
    // that derived value identity across the whole tuple; OPEN wildcard
    // discovery is confined to names still undetermined at stage entry.
    ("derive {x=100} | derive {k=t.x,m=x}", false),
    ("derive {x=100,k=t.x} | derive {m=x}", false),
    ("derive {x=100,m=x,k=t.x}", false),
  ]
  for (stages, reads_input) in cases {
    let q = assert_ok_resolve("from t | \{stages} | select {x,k,m}")
    guard q.relation.kind is Pipeline(transforms) &&
      transforms.last() is Some(Select([x, k, m])) &&
      q.columns[k].origin is Computed({ kind: ColumnRef(input_x), .. }, Derived) &&
      q.columns[m].origin is Computed({ kind: ColumnRef(m_input), .. }, Derived) else {
      fail("expected k and m to reference columns in \{stages}")
    }
    guard q.columns[input_x].origin is TableColumn(_, _, "x") else {
      fail("expected qualified t.x to read the input column")
    }
    assert_eq(m_input, if reads_input { input_x } else { x })
  }
  let joined = "from t | join u=t (t.id==u.id)"
  let q = assert_ok_resolve(
    joined + " | derive {x=100,k=t.x,m=x} | select {x,k,m}",
  )
  guard q.relation.kind is Pipeline(transforms) &&
    transforms.last() is Some(Select([_, k, m])) &&
    q.columns[k].origin is Computed({ kind: ColumnRef(input_x), .. }, Derived) &&
    q.columns[m].origin is Computed({ kind: ColumnRef(m_input), .. }, Derived) else {
    fail("expected a qualified lookup to resolve x across the join")
  }
  assert_eq(m_input, input_x)
  let _ = assert_err_resolve(
    joined + " | derive {x=100,k=t.x,j=u.x,m=x}",
    AmbiguousColumn,
  )
}

///|
test "derive reports ambiguity between an explicit input and a discovered wildcard column" {
  let source = "from t | join u (t.id==u.id) | select {t.x,u.*}"
  for items in ["x=100,k=u.x,m=x", "k=u.x,m=x"] {
    let _ = assert_err_resolve(source + " | derive {\{items}}", AmbiguousColumn)
  }
  let _ = assert_ok_resolve(
    source + " | derive {x=100,m=x,k=u.x} | select {x,k,m}",
  )
  let _ = assert_ok_resolve(
    "from t | select {t.x,t.*} | derive {x=100,k=t.x,m=x} | select {x,k,m}",
  )
}

///|
test "group restores original partition keys ahead of the inner output" {
  let ranked = assert_ok_resolve(
    "from [{g='A',k=4},{g='A',k=8},{g='B',k=6}] | group g (sort k | derive {g=k,r=row_number k}) | select {g,k,r} | sort k",
  )
  guard ranked.relation.kind is Pipeline(transforms) &&
    transforms.last() is Some(Select([g, _, r])) else {
    fail("expected final select of g, k, and r")
  }
  guard ranked.columns[g].origin is TableColumn(_, _, "g") else {
    fail("expected the original g in the output")
  }
  guard transforms
    .iter()
    .any(fn(t) {
      t is Compute({ id, window: Some({ partition: [p], .. }), .. }) &&
      id == r &&
      p == g
    }) else {
    fail("expected row_number to partition by the output g")
  }
  let top = assert_ok_resolve(
    "from [{id=1,v=4,d='A'},{id=2,v=8,d='B'}] | group d (select {id,v} | take 1)",
  )
  assert_eq(top.relation.columns, [
    Single(Some("d")),
    Single(Some("id")),
    Single(Some("v")),
  ])
}

///|
test "open group projects inner aliases and resolves explicit keys from the input" {
  let source = "from t | group a (derive {a='changed'})"
  let open_query = assert_ok_resolve(source)
  assert_eq(open_query.relation.columns, [Wildcard, Single(Some("a"))])
  guard open_query.relation.kind is Pipeline(open_transforms) &&
    open_transforms.last() is Some(Select([_, inner_a])) &&
    open_query.columns[inner_a].origin
    is Computed({ kind: Literal(String("changed")), .. }, Derived) else {
    fail("expected the open output to include the derived a")
  }
  for projection in ["a", "t.a", "this.a"] {
    let closed_query = assert_ok_resolve(source + " | select {\{projection}}")
    guard closed_query.relation.kind is Pipeline(closed_transforms) &&
      closed_transforms.last() is Some(Select([a])) &&
      closed_query.columns[a].origin is TableColumn(_, _, "a") else {
      fail("expected \{projection} to select the original partition key")
    }
  }
}

///|
test "open group key binding survives relation references and a derive overwrite" {
  let source = "from t | group a (derive {a='changed'})"
  let binding = "let q = (\{source})\n"
  for
    query in [
      binding + "from q | select {q.a}",
      binding + "let r = (from q)\nfrom r | select {a}",
    ] {
    let q = assert_ok_resolve(query)
    guard q.relation.kind is Pipeline(transforms) &&
      transforms[0] is From(tref) &&
      transforms.last() is Some(Select([a])) &&
      tref.columns is [(_, _), (_, derived), (_, key)] else {
      fail(
        "expected a wildcard, derived slot, and original key on the relation reference",
      )
    }
    assert_eq(a, key)
    assert_true(a != derived)
  }
  for
    (suffix, reads_original) in [
      ("derive {a='outer', k=a}", true),
      ("derive {a='outer'} | derive {k=a}", false),
    ] {
    let q = assert_ok_resolve(source + " | \{suffix} | select {a,k}")
    guard q.relation.kind is Pipeline(transforms) &&
      transforms.last() is Some(Select([a, k])) &&
      q.columns[k].origin is Computed({ kind: ColumnRef(key), .. }, Derived) else {
      fail("expected k to reference a column")
    }
    if reads_original {
      guard q.columns[key].origin is TableColumn(_, _, "a") else {
        fail("expected k to reference the original group key")
      }
    } else {
      assert_eq(key, a)
    }
  }
}

///|
test "select exclusion !{...} and duplicate column enforcement" {
  // Valid exclusion on closed frame
  let q1 = assert_ok_resolve(
    "from [{id = 1, name = \"a\", secret = \"x\"}]\nselect !{secret}",
  )
  assert_eq(q1.relation.columns, [Single(Some("id")), Single(Some("name"))])

  // Valid exclusion of derived column on wildcard table
  let q2 = assert_ok_resolve(
    "from employees\nderive {temp = salary * 2}\nselect !{temp}",
  )
  assert_eq(q2.relation.columns, [Wildcard])

  // Valid exclusion of whole joined wildcard `d.*`
  let q3 = assert_ok_resolve(
    "from e=employees\njoin d=departments (==dept_id)\nselect !{d.*}",
  )
  assert_eq(q3.relation.columns, [Wildcard])

  // Invalid: excluding unknown column from wildcard table must error (never silently keep `*`)
  let _ = assert_err_resolve(
    "from employees\nselect !{salary}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from e=employees\njoin d=departments (==dept_id)\nselect !{e.salary}",
    InvalidArgument,
  )
  // Invalid: excluding all columns leaves empty frame
  let _ = assert_err_resolve("from [{id = 1}]\nselect !{id}", InvalidArgument)
  let _ = assert_err_resolve("from employees\nselect !{*}", InvalidArgument)
  // Duplicate aliases in select demote earlier conflicting items to anonymous
  let q_dup_assign = assert_ok_resolve(
    "from employees\nselect {a = id, a = name}",
  )
  assert_eq(q_dup_assign.relation.columns, [Single(None), Single(Some("a"))])
  let q_dup_col = assert_ok_resolve("from employees\nselect {id, id = id + 1}")
  assert_eq(q_dup_col.relation.columns, [Single(None), Single(Some("id"))])
  // Distinct qualified names `e.name, d.name` are allowed
  let q4 = assert_ok_resolve(
    "from e=employees\njoin d=departments (==dept_id)\nselect {e.name, d.name}",
  )
  assert_eq(q4.relation.columns.length(), 2)
}

///|
test "join, self-join, ==col expansion, this/that disambiguation, no frame pollution" {
  // Self-join: single TableDecl, two distinct TableRef.id values
  let q_self = assert_ok_resolve(
    "from e1=employees\njoin side:left e2=employees (e1.manager_id == e2.id)\nselect {emp = e1.name, mgr = e2.name}",
  )
  assert_eq(q_self.tables.length(), 1)
  guard q_self.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  guard trs[0] is From(tref1) else { fail("expected From") }
  guard trs[1] is Join(Left, tref2, _, _) else { fail("expected Left Join") }
  assert_eq(tref1.source, tref2.source)
  assert_true(tref1.id != tref2.id)

  // Join with recursive `==col` and `this`/`that`: materialized join columns do NOT leak into post-join frame
  let q_eq = assert_ok_resolve(
    "from e=employees\njoin side:full d=departments (==dept_id && this.active == true && that.region == \"US\")",
  )
  // Post-join frame has ONLY the two wildcards [e.*, d.*], NOT extra `dept_id`/`active`/`region`
  assert_eq(q_eq.relation.columns, [Wildcard, Wildcard])
  guard q_eq.relation.kind is Pipeline(eq_trs) else {
    fail("expected Pipeline")
  }
  guard eq_trs[1] is Join(Full, d_ref, cond, _) else {
    fail("expected Full Join")
  }
  // Confirm `d_ref.columns` recorded materialized `dept_id` and `region`
  assert_true(d_ref.columns.length() >= 3)
  // Confirm `==dept_id` lowered to Binary(Eq, ColumnRef, ColumnRef)
  guard cond.kind
    is Binary(
      And,
      {
        kind: Binary(
          And,
          {
            kind: Binary(
              Eq,
              { kind: ColumnRef(_), .. },
              { kind: ColumnRef(_), .. },
            ),
            ..
          },
          _,
        ),
        ..
      },
      _,
    ) else {
    fail("expected expanded ==dept_id equality inside join condition")
  }

  // Post-join `this` refers to merged relation; unqualified column across 2 wildcards is Ambiguous
  let _ = assert_err_resolve(
    "from e=employees\njoin d=departments (==dept_id)\nselect {salary}",
    AmbiguousColumn,
  )
  // Post-join explicit Single wins over wildcards and `this.bonus` works on merged relation
  let q_merged = assert_ok_resolve(
    "from e=employees\njoin d=departments (==dept_id)\nderive {bonus = e.salary * 0.1}\nselect {this.bonus}",
  )
  assert_eq(q_merged.relation.columns, [Single(Some("bonus"))])

  // Missing join condition & `==col` outside join
  let _ = assert_err_resolve(
    "from employees\njoin departments",
    MissingJoinCondition,
  )
  let _ = assert_err_resolve("from employees\nfilter (==id)", InvalidJoinSelfEq)
  let _ = assert_err_resolve(
    "from employees\njoin departments (==(a + b))",
    InvalidJoinSelfEq,
  )
}

///|
test "group and aggregate column order, arithmetic, non-aggregated & nested agg errors" {
  let src =
    #|from employees
    #|group {dept} (
    #|  aggregate {
    #|    headcount = count this,
    #|    non_null_emails = count email,
    #|    ratio = (sum bonus) / (sum salary),
    #|    uniq_roles = s"COUNT(DISTINCT {role})",
    #|  }
    #|  sort {-headcount}
    #|)
  let q = assert_ok_resolve(src)
  // Output column order strictly: group keys first, then aggregate columns
  assert_eq(q.relation.columns, [
    Single(Some("dept")),
    Single(Some("headcount")),
    Single(Some("non_null_emails")),
    Single(Some("ratio")),
    Single(Some("uniq_roles")),
  ])
  guard q.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  // Check `count this` lowered to `BuiltinCall("std.count", [])`
  let mut saw_count_empty = false
  let mut saw_agg = false
  for tr in trs {
    match tr {
      Compute(c) if c.name == Some("headcount") => {
        assert_true(c.is_aggregation)
        guard c.expr.kind is BuiltinCall("std.count", []) else {
          fail("expected std.count([]) for `count this`")
        }
        saw_count_empty = true
      }
      Aggregate(part, aggs) => {
        saw_agg = true
        assert_eq(part.length(), 1)
        assert_eq(aggs.length(), 4)
      }
      _ => ()
    }
  }
  assert_true(saw_count_empty)
  assert_true(saw_agg)

  // Non-aggregated bare column error
  let _ = assert_err_resolve(
    "from employees\ngroup {dept} (aggregate {s = salary})",
    NonAggregatedColumn,
  )
  // Nested aggregation error
  let _ = assert_err_resolve(
    "from employees\naggregate {bad = sum (average salary)}",
    NestedAggregation,
  )
  // Window function inside aggregate error
  let _ = assert_err_resolve(
    "from employees\naggregate {bad = lag 1 salary}",
    InvalidArgument,
  )
}

///|
test "window specs, atomic window splitting, non-frameable enforcement, and promoted aggregates" {
  let src =
    #|from employees
    #|window rows:-2..0 partition:dept sort:hire_date (
    #|  derive {
    #|    diff = salary - (lag 1 salary),
    #|    combo = (sum salary) - (lag salary),
    #|    nested = sum (lag 1 salary),
    #|    rn = row_number this,
    #|    rk = rank this,
    #|    drk = rank_dense this,
    #|    first_sal = first salary,
    #|    last_sal = last salary,
    #|  }
    #|)
  let q = assert_ok_resolve(src)
  guard q.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  let mut diff_non_windowed = false
  let mut combo_non_windowed = false
  let mut nested_windowed_over_colref = false
  let mut first_has_frame = false
  let mut lag_default_offset_ok = false
  for tr in trs {
    match tr {
      Compute(c) => {
        if c.name == Some("diff") {
          assert_eq(c.window, None)
          guard c.expr.kind is Binary(Sub, _, { kind: ColumnRef(_), .. }) else {
            fail(
              "expected outer diff Compute to reference hoisted lag ColumnRef",
            )
          }
          diff_non_windowed = true
        }
        if c.name == Some("combo") {
          assert_eq(c.window, None)
          guard c.expr.kind
            is Binary(
              Sub,
              { kind: ColumnRef(w_sum), .. },
              { kind: ColumnRef(w_lag), .. },
            ) else {
            fail(
              "expected combo to reference two hoisted atomic window columns",
            )
          }
          guard q.columns[w_sum].origin is Computed(_, Windowed) else {
            fail("expected w_sum to be Windowed")
          }
          guard q.columns[w_lag].origin is Computed(_, Windowed) else {
            fail("expected w_lag to be Windowed")
          }
          combo_non_windowed = true
        }
        if c.name == Some("nested") {
          assert_true(c.window is Some(_))
          guard c.expr.kind
            is BuiltinCall("std.sum", [{ kind: ColumnRef(_), .. }]) else {
            fail(
              "expected sum(lag 1 salary) to reference hoisted inner lag cid",
            )
          }
          nested_windowed_over_colref = true
        }
        if c.name == Some("first_sal") {
          guard c.window is Some({ frame: None, .. }) else {
            fail(
              "expected `first` to omit explicit window frame by default per PRQL 0.13.14",
            )
          }
          first_has_frame = true
        }
        if c.window is Some(_) {
          match c.expr.kind {
            BuiltinCall("std.lag", [offset_e, _]) =>
              match offset_e.kind {
                Literal(Int("1")) => lag_default_offset_ok = true
                _ => ()
              }
            _ => ()
          }
        }
      }
      _ => ()
    }
  }
  assert_true(diff_non_windowed)
  assert_true(combo_non_windowed)
  assert_true(nested_windowed_over_colref)
  assert_true(first_has_frame)
  assert_true(lag_default_offset_ok)

  // `expanding:true` -> Rows(None, Some(0)) and `rolling:3` -> Rows(Some(-2), Some(0))
  let q_exp = assert_ok_resolve(
    "from t | window expanding:true (derive {s = sum x})",
  )
  guard q_exp.relation.kind is Pipeline(exp_trs) else {
    fail("expected Pipeline")
  }
  guard exp_trs[1]
    is Compute(
      {
        window: Some(
          {
            frame: Some(
              {
                kind: Rows,
                start: None,
                end: Some({ kind: Literal(Int("0")), .. }),
              },
            ),
            ..
          },
        ),
        ..
      },
    ) else {
    fail("expected expanding:true => Rows(None, Some(0))")
  }
  let q_roll = assert_ok_resolve(
    "from t | window rolling:3 (derive {s = sum x})",
  )
  guard q_roll.relation.kind is Pipeline(roll_trs) else {
    fail("expected Pipeline")
  }
  guard roll_trs[1]
    is Compute(
      {
        window: Some(
          {
            frame: Some(
              {
                kind: Rows,
                start: Some(
                  { kind: Unary(Neg, { kind: Literal(Int("2")), .. }), .. },
                ),
                end: Some({ kind: Literal(Int("0")), .. }),
              },
            ),
            ..
          },
        ),
        ..
      },
    ) else {
    fail("expected rolling:3 => Rows(Some(-2), Some(0))")
  }

  // Mutual exclusion and invalid rolling
  let _ = assert_err_resolve(
    "from t | window rows:-1..0 expanding:true (derive {s = sum x})",
    InvalidWindowSpec,
  )
  let _ = assert_err_resolve(
    "from t | window rolling:0 (derive {s = sum x})",
    InvalidWindowSpec,
  )
  let _ = assert_err_resolve(
    "from t | window unknown_opt:1 (derive {s = sum x})",
    UnknownNamedArg,
  )
}

///|
test "set operations (append/remove/intersect) and recursive loop" {
  // Closed set operations allocate new cids with SetOp origin
  let q_set = assert_ok_resolve(
    "from [{id = 1, name = \"a\"}]\nappend [{id = 2, name = \"b\"}]\nremove [{id = 2, name = \"b\"}]\nintersect (from [{id = 1, name = \"a\"}])",
  )
  assert_eq(q_set.relation.columns, [Single(Some("id")), Single(Some("name"))])
  guard q_set.relation.kind is Pipeline(strs) else { fail("expected Pipeline") }
  guard strs[strs.length() - 1] is Select(final_cids) else {
    fail("expected Select")
  }
  guard q_set.columns[final_cids[0]].origin is SetOp(Intersect, _, _) else {
    fail("expected Intersect origin on final cid")
  }

  // Column count mismatch on closed frames errors with InvalidSetOp
  let _ = assert_err_resolve(
    "from [{id = 1, name = \"a\"}]\nappend [{id = 2}]",
    InvalidSetOp,
  )

  // Wildcard SetOp followed by filter preserves lineage to both tables
  let q_wc_set = assert_ok_resolve(
    "from a | append b | filter x > 10 | select {x}",
  )
  guard q_wc_set.relation.kind is Pipeline(wtrs) else {
    fail("expected Pipeline")
  }
  guard wtrs[wtrs.length() - 1] is Select([x_cid]) else {
    fail("expected single select cid")
  }
  guard q_wc_set.columns[x_cid].origin is SetOp(Append, lx, rx) else {
    fail("expected SetOp(Append) lineage on wildcard-materialized x")
  }
  guard q_wc_set.columns[lx].origin is TableColumn(_, _, "x") else {
    fail("expected left TableColumn x")
  }
  guard q_wc_set.columns[rx].origin is TableColumn(_, _, "x") else {
    fail("expected right TableColumn x")
  }

  // Recursive `loop` produces RelationKind::Loop + LoopCol + prefer_cte
  let q_loop = assert_ok_resolve(
    "from [{n = 1}]\nloop (\n  filter n < 10\n  select {n = n + 1}\n)\nfilter n >= 5",
  )
  assert_eq(q_loop.relation.columns, [Single(Some("n"))])
  guard q_loop.relation.kind is Pipeline(ltrs) else {
    fail("expected Pipeline")
  }
  guard ltrs[0] is From(loop_tref) else { fail("expected From(loop_tref)") }
  let loop_decl = q_loop.tables[loop_tref.source]
  assert_true(loop_decl.prefer_cte)
  guard loop_decl.relation.kind is Loop(_, self_ref, _) else {
    fail("expected RelationKind::Loop")
  }
  assert_eq(self_ref.source, loop_decl.id)
  guard ltrs[ltrs.length() - 1] is Select([n_cid]) else {
    fail("expected Select([n_cid])")
  }
  guard q_loop.columns[n_cid].origin is LoopCol(_, _) else {
    fail("expected LoopCol origin on n_cid")
  }
}

///|
test "let/into lazy CTE cache, modules, custom functions, and non-recursive nested calls" {
  let src =
    #|let unused_tbl = (from secret_table | filter x > 0)
    #|let tax = 0.1
    #|let add = a b -> a + b
    #|let scale = factor:2 x -> x * factor
    #|let top_earners = min_sal:50000 rel -> (
    #|  rel
    #|  | filter salary >= min_sal
    #|)
    #|
    #|module helpers {
    #|  let double = n -> n * 2
    #|  module nested {
    #|    let offset = 7
    #|  }
    #|}
    #|
    #|from employees
    #|filter active == true
    #|into active_emps
    #|
    #|from a=active_emps
    #|join b=active_emps (a.manager_id == b.id)
    #|derive {
    #|  sum3 = add (add 1 2) 3,
    #|  scaled_def = scale a.salary,
    #|  scaled_named = a.salary | scale factor:3,
    #|  doubled = helpers.double a.salary + helpers.nested.offset,
    #|  taxed = a.salary * tax,
    #|}
    #|select {a.id, sum3, scaled_def, scaled_named, doubled, taxed}
  let q = assert_ok_resolve(src)
  // `unused_tbl` must NOT appear in `Query.tables`; `active_emps` is cached once (2 tables total: employees + active_emps)
  assert_eq(q.tables.length(), 2)
  assert_eq(q.tables[0].name, Some("employees"))
  assert_eq(q.tables[0].prefer_cte, false)
  assert_eq(q.tables[1].name, Some("active_emps"))
  assert_eq(q.tables[1].prefer_cte, true)
  // Confirm `add (add 1 2) 3` succeeded without false recursion error
  assert_eq(q.relation.columns.length(), 6)

  // Custom relational pipeline function with named override
  let q_rel_fn = assert_ok_resolve(
    "let top_earners = min_sal:50000 rel -> (rel | filter salary >= min_sal)\nfrom employees\ntop_earners min_sal:90000\nselect {id}",
  )
  assert_eq(q_rel_fn.relation.columns, [Single(Some("id"))])

  // Named arg & arity errors on user functions
  let _ = assert_err_resolve(
    "let f = a b:1 -> a + b\nfrom t | derive {x = f 1 unknown:2}",
    UnknownNamedArg,
  )
  let _ = assert_err_resolve(
    "let f = a b:1 -> a + b\nfrom t | derive {x = f 1 b:2 b:3}",
    DuplicateNamedArg,
  )
  let _ = assert_err_resolve(
    "let f = a b -> a + b\nfrom t | derive {x = f 1}",
    InvalidArity,
  )
}

///|
test "let and into reject duplicates only in the current scope" {
  let duplicates = [
    "let n = 1\nlet n = 2\nfrom employees", "let n = 1\nfrom employees | into n\nfrom n",
    "from employees | into n\nlet n = 1\nfrom employees", "from employees | into n\nfrom departments | into n\nfrom n",
    "module m {\n let n = 1\n let n = 2\n}\nfrom employees", "module m {\n let n = 1\n from employees | into n\n}\nfrom employees",
    "let n = 1\nmodule n {\n let inner = 2\n}\nfrom employees", "module n {\n let inner = 2\n}\nlet n = 1\nfrom employees",
    "module n {\n let a = 1\n}\nmodule n {\n let b = 1\n}\nfrom employees",
  ]
  for src in duplicates {
    let err = assert_err_resolve(src, InvalidArgument)
    assert_true(err.message.contains("duplicate declaration of `n`"))
  }
  let src =
    #|let n = 1
    #|let identity = n -> n
    #|module m {
    #|  let n = 2
    #|  module nested {
    #|    let n = 3
    #|  }
    #|}
    #|from (from [{ id = 1 }] | derive { n = n + 10 })
    #|derive { n = n + 1 }
    #|select { local = n, arg = identity 4, inner = m.n, deep = m.nested.n }
  let q = assert_ok_resolve(src)
  assert_eq(q.relation.columns, [
    Single(Some("local")),
    Single(Some("arg")),
    Single(Some("inner")),
    Single(Some("deep")),
  ])
}

///|
test "std.* short/unprefixed paths, in normalization, regex, as cast, and case lowering" {
  let src =
    #|from orders
    #|filter (
    #|  status ~= "^paid"
    #|  && amount in 10..100
    #|  && (amount | in 10..100)
    #|)
    #|derive {
    #|  low = text.lower name,
    #|  up = std.text.upper name,
    #|  clean = name | text.trim | text.lower,
    #|  ext = text.extract 1 3 name,
    #|  rep = text.replace "a" "b" name,
    #|  sw = text.starts_with "p" name,
    #|  ew = text.ends_with "q" name,
    #|  ct = text.contains "r" name,
    #|  ab = math.abs delta,
    #|  fl = math.floor price,
    #|  cl = math.ceil price,
    #|  rd1 = math.round price,
    #|  rd2 = price | math.round 2,
    #|  pw = math.pow 2 base_val,
    #|  sq = math.sqrt base_val,
    #|  l1 = math.ln base_val,
    #|  l2 = math.log10 base_val,
    #|  ex = math.exp base_val,
    #|  dt = date.to_text "%Y-%m-%d" created_at,
    #|  co = coalesce a b c,
    #|  cc = concat a b,
    #|  cast1 = amount | as float,
    #|  cast2 = as "VARCHAR(64)" name,
    #|  tier = case [
    #|    amount >= 100 => "high",
    #|    amount >= 50 => "mid",
    #|    true => "low",
    #|  ],
    #|  no_else = case [
    #|    amount >= 100 => "high",
    #|  ],
    #|}
  let q = assert_ok_resolve(src)
  guard q.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  // Check filter: `amount in 10..100` and `amount | in 10..100` produce identical BuiltinCall("std.in", [val, Range])
  guard trs[1] is Filter(pred) else { fail("expected Filter") }
  guard pred.kind
    is Binary(
      And,
      {
        kind: Binary(
          And,
          { kind: BuiltinCall("std.regex", [_, _]), .. },
          { kind: BuiltinCall("std.in", [v1, r1]), .. },
        ),
        ..
      },
      { kind: BuiltinCall("std.in", [v2, r2]), .. },
    ) else {
    fail("expected normalized std.regex and identical std.in calls")
  }
  assert_eq(v1.kind, v2.kind)
  guard (r1.kind, r2.kind)
    is (
      Range(
        Some({ kind: Literal(Int("10")), .. }),
        Some({ kind: Literal(Int("100")), .. }),
      ),
      Range(
        Some({ kind: Literal(Int("10")), .. }),
        Some({ kind: Literal(Int("100")), .. }),
      ),
    ) else {
    fail("expected identical Range(10, 100) for both `in` forms")
  }

  // Verify Cast & Case otherwise lowering
  let mut saw_cast1 = false
  let mut saw_cast2 = false
  let mut saw_case_else = false
  let mut saw_case_no_else = false
  for tr in trs {
    match tr {
      Compute(c) => {
        if c.name == Some("cast1") {
          guard c.expr.kind is Cast(_, "float") else {
            fail("expected Cast(_, \"float\")")
          }
          saw_cast1 = true
        }
        if c.name == Some("cast2") {
          guard c.expr.kind is Cast(_, "VARCHAR(64)") else {
            fail("expected Cast(_, \"VARCHAR(64)\")")
          }
          saw_cast2 = true
        }
        if c.name == Some("tier") {
          guard c.expr.kind is Case(branches, Some(_)) else {
            fail("expected Case with trailing true lowered to otherwise: Some")
          }
          assert_eq(branches.length(), 2)
          saw_case_else = true
        }
        if c.name == Some("no_else") {
          guard c.expr.kind is Case(branches, None) else {
            fail("expected Case without trailing true to have otherwise: None")
          }
          assert_eq(branches.length(), 1)
          saw_case_no_else = true
        }
      }
      _ => ()
    }
  }
  assert_true(saw_cast1)
  assert_true(saw_cast2)
  assert_true(saw_case_else)
  assert_true(saw_case_no_else)

  // Reject empty `in []` and empty inline table `from []`
  let _ = assert_err_resolve("from t | filter (x in [])", InvalidArgument)
  let _ = assert_err_resolve("from []", InvalidInlineTable)
  let _ = assert_err_resolve("from [{a = 1}, {b = 2}]", InvalidInlineTable)
  let _ = assert_err_resolve("from [{a = 1, a = 2}]", DuplicateColumn)
}

///|
test "red-team guardrails: recursion, macro bombs, column-width join bomb, limits, UTF-8 diagnostics" {
  // 1. Direct recursion
  let _ = assert_err_resolve(
    "let f = x -> f x\nfrom t | derive {y = f a}",
    RecursionDetected,
  )
  // 2. Mutual recursion
  let _ = assert_err_resolve(
    "let f = x -> g x\nlet g = x -> f x\nfrom t | derive {y = f a}",
    RecursionDetected,
  )
  // 3. Cyclic `let` table definitions
  let _ = assert_err_resolve(
    "let a = (from b)\nlet b = (from a)\nfrom a",
    RecursionDetected,
  )
  // 4. Cyclic scalar `let` definitions
  let _ = assert_err_resolve(
    "let a = b + 1\nlet b = a + 1\nfrom t | derive {x = a}",
    RecursionDetected,
  )
  // 5. Exponential macro bomb (`let dup = x -> x + x` nested 13x => 2^13 > 4096)
  let _ = assert_err_resolve(
    "let dup = x -> x + x\nfrom t | derive {y = dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup (dup a))))))))))))}",
    ExpansionStepsExceeded,
  )
  // 6. Exponential column-width join bomb (`t_k` doubles columns every step)
  let width_bomb =
    #|let t0 = (from [{a = 1, b = 2}])
    #|let t1 = (from l=t0 | join r=t0 (1 == 1))
    #|let t2 = (from l=t1 | join r=t1 (1 == 1))
    #|let t3 = (from l=t2 | join r=t2 (1 == 1))
    #|let t4 = (from l=t3 | join r=t3 (1 == 1))
    #|let t5 = (from l=t4 | join r=t4 (1 == 1))
    #|let t6 = (from l=t5 | join r=t5 (1 == 1))
    #|let t7 = (from l=t6 | join r=t6 (1 == 1))
    #|let t8 = (from l=t7 | join r=t7 (1 == 1))
    #|from t8
  let tight_steps : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 200,
  }
  let _ = assert_err_resolve_with_limits(
    width_bomb,
    tight_steps,
    ExpansionStepsExceeded,
  )
  // 7. Call depth exceeded
  let tight_depth : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_call_depth: 2,
  }
  let _ = assert_err_resolve_with_limits(
    "let f1 = x -> x + 1\nlet f2 = x -> f1 x\nlet f3 = x -> f2 x\nfrom t | derive {y = f3 a}",
    tight_depth,
    CallDepthExceeded,
  )
  // 8. CTE count limit exceeded
  let tight_cte : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_cte_count: 2,
  }
  let _ = assert_err_resolve_with_limits(
    "let a = (from t1)\nlet b = (from a)\nlet c = (from b)\nfrom c",
    tight_cte,
    CteLimitExceeded,
  )
  // 9. UTF-8 error rendering & deterministic JSON output
  let utf8_src = "from [{姓名 = \"张三\"}]\nselect {不存在的列}"
  let err = assert_err_resolve(utf8_src, UndefinedIdent)
  let rendered = err.render(utf8_src)
  assert_true(rendered.contains("error[undefined_ident]"))
  assert_true(rendered.contains("line 2, column 9"))
  assert_true(rendered.contains("^~~~"))
  let json = err.to_json()
  assert_true(json.contains("\"code\":\"undefined_ident\""))
  assert_true(json.contains("\"span\":{\"start\":"))
  assert_true(json.contains("不存在的列"))
}

///|
test "additional edge cases: window filter hoisting, group top-N, s-string from, resolve_program, shadowing" {
  // 1. Window function inside `filter` hoists into anonymous atomic window Compute
  let q_wf = assert_ok_resolve(
    "from employees\nwindow partition:dept sort:-salary (\n  filter ((rank this) <= 3)\n)\nselect {id, name}",
  )
  guard q_wf.relation.kind is Pipeline(wf_trs) else {
    fail("expected Pipeline")
  }
  let mut hoisted_rank = false
  for tr in wf_trs {
    match tr {
      Compute(
        {
          window: Some({ frame: None, partition, sort, }),
          expr: { kind: BuiltinCall("std.rank", []), .. },
          name: None,
          ..
        },
      ) => {
        assert_eq(partition.length(), 1)
        assert_eq(sort.length(), 1)
        hoisted_rank = true
      }
      _ => ()
    }
  }
  assert_true(hoisted_rank)
  // Bare `this` in scalar binary expression must not materialize as wildcard column `this`
  let _ = assert_err_resolve(
    "from employees\nfilter (this == 1)",
    InvalidArgument,
  )

  // 2. Top-1 per group inherits `partition` and `sort` in `Take`
  let q_top1 = assert_ok_resolve(
    "from employees\ngroup {dept} (\n  sort {-salary}\n  take 1\n)",
  )
  guard q_top1.relation.kind is Pipeline(top1_trs) else {
    fail("expected Pipeline")
  }
  let mut saw_part_take = false
  for tr in top1_trs {
    match tr {
      Take(tk) => {
        assert_eq(tk.partition.length(), 1)
        assert_eq(tk.sort.length(), 1)
        saw_part_take = true
      }
      _ => ()
    }
  }
  assert_true(saw_part_take)

  // 3. `from s"..."` and schema-qualified external table `from db.public.employees`
  let q_sstr = assert_ok_resolve(
    "let min_id = 10\nfrom s\"SELECT id, name FROM raw_users WHERE id >= {min_id}\"\nfilter id > 20\nselect {id, name}",
  )
  guard q_sstr.tables[0].relation.kind is SString(parts) else {
    fail("expected SString relation")
  }
  assert_eq(parts.length(), 2)
  guard parts[1] is Expr({ kind: Literal(Int("10")), .. }, None) else {
    fail("expected interpolated let min_id = 10")
  }

  let q_qual = assert_ok_resolve(
    "from db.public.employees\nselect {employees.id, employees.name}",
  )
  guard q_qual.tables[0].relation.kind
    is ExternRef(["db", "public", "employees"]) else {
    fail("expected 3-segment ExternRef")
  }
  assert_eq(q_qual.relation.columns, [Single(Some("id")), Single(Some("name"))])

  // 4. Explicit `Single` from `derive` shadows outer scalar `let`
  let q_shadow = assert_ok_resolve(
    "let bonus = 999\nfrom employees\nderive {bonus = salary * 0.2}\nselect {bonus}",
  )
  guard q_shadow.relation.kind is Pipeline(sh_trs) else {
    fail("expected Pipeline")
  }
  guard sh_trs[sh_trs.length() - 1] is Select([b_cid]) else {
    fail("expected Select([b_cid])")
  }
  guard q_shadow.columns[b_cid].origin
    is Computed({ kind: Binary(Mul, _, _), .. }, Derived) else {
    fail("expected derived bonus column to shadow outer let bonus = 999")
  }

  // 5. `loop` step column count mismatch fails with InvalidTransform
  let _ = assert_err_resolve(
    "from [{n = 1}]\nloop (select {n = n + 1, m = n * 2})",
    InvalidTransform,
  )

  // 6. Direct `resolve_program` entry point
  let prog = match
    @syntax.parse("from [{a = 1, b = 2}, {b = 4, a = 3}]\nselect {a, b}") {
    Ok(p) => p
    Err(e) => fail(e.message)
  }
  let q_prog = match @semantic.resolve_program(prog) {
    Ok(q) => q
    Err(e) => fail(e.message)
  }
  assert_rq_invariants(q_prog)
  guard q_prog.tables[0].relation.kind is Literal(["a", "b"], rows) else {
    fail("expected aligned inline Literal table")
  }
  assert_eq(rows.length(), 2)
  guard rows[1][0].kind is Literal(Int("3")) else {
    fail("expected row 2 aligned by column name `a = 3`")
  }
  guard rows[1][1].kind is Literal(Int("4")) else {
    fail("expected row 2 aligned by column name `b = 4`")
  }

  // 7. `SemanticError::from_syntax_error` preserves span & message
  let syn_err = @syntax.SyntaxError::new(
    UnexpectedToken,
    "bad token",
    @syntax.Span::new(1, 4),
    hint="fix it",
  )
  let sem_err = @semantic.SemanticError::from_syntax_error(syn_err)
  assert_eq(sem_err.code, SyntaxError)
  assert_eq(sem_err.code.as_str(), "syntax_error")
  assert_eq(sem_err.span, @syntax.Span::new(1, 4))
  assert_eq(sem_err.hint, Some("fix it"))

  // 8. End-to-end deterministic `rq.Query::to_json` integration check
  let j1 = q_prog.to_json()
  let j2 = q_prog.to_json()
  assert_eq(j1, j2)
  assert_true(j1.contains("\"kind\":\"literal\""))
}

///|
test "regression: apply_loop preserves preceding select/select! and backfills LoopWildcard" {
  // 1a. `from [{a=1, b=2}] | select {a} | loop (...)` must preserve the 1-column projection in `initial`
  let q1 = assert_ok_resolve(
    "from [{a = 1, b = 2}]\nselect {a}\nloop (\n  filter a < 5\n  select {a = a + 1}\n)",
  )
  assert_eq(q1.relation.columns, [Single(Some("a"))])
  guard q1.relation.kind is Pipeline(trs1) else { fail("expected Pipeline") }
  guard trs1[0] is From(loop_tref1) else { fail("expected From(loop_tref)") }
  guard q1.tables[loop_tref1.source].relation.kind is Loop(init_tref1, _, _) else {
    fail("expected RelationKind::Loop")
  }
  let init_decl1 = q1.tables[init_tref1.source]
  assert_eq(init_decl1.relation.columns, [Single(Some("a"))])
  guard init_decl1.relation.kind is Pipeline(_) else {
    fail("expected initial projection wrapped in Pipeline TableDecl")
  }

  // 1b. `from employees | select {id, manager_id} | loop (...)` preserves 2-column projection
  let q2 = assert_ok_resolve(
    "from employees\nselect {id, manager_id}\nloop (\n  filter id < 10\n  select {id = id + 1, manager_id}\n)",
  )
  assert_eq(q2.relation.columns, [
    Single(Some("id")),
    Single(Some("manager_id")),
  ])
  guard q2.relation.kind is Pipeline(trs2) else { fail("expected Pipeline") }
  guard trs2[0] is From(loop_tref2) else { fail("expected From(loop_tref)") }
  guard q2.tables[loop_tref2.source].relation.kind is Loop(init_tref2, _, _) else {
    fail("expected RelationKind::Loop")
  }
  assert_eq(q2.tables[init_tref2.source].relation.columns, [
    Single(Some("id")),
    Single(Some("manager_id")),
  ])

  // 1c. `select !{b}` before `loop` is preserved
  let q3 = assert_ok_resolve(
    "from [{a = 1, b = 2}]\nselect !{b}\nloop (\n  filter a < 5\n  select {a = a + 1}\n)",
  )
  assert_eq(q3.relation.columns, [Single(Some("a"))])

  // 1d. `LoopWildcard` materialization backfills `loop_tref.columns` for downstream derive/join
  let q4 = assert_ok_resolve(
    "from nodes\nloop (filter id < 10)\nderive {node_id = id}\njoin d=departments (this.dept_id == d.id)\nselect {node_id, d.name}",
  )
  guard q4.relation.kind is Pipeline(trs4) else { fail("expected Pipeline") }
  guard trs4[0] is From(loop_tref4) else { fail("expected From(loop_tref)") }
  let mut has_dept_id = false
  let mut has_id = false
  for pair in loop_tref4.columns {
    let (rel_col, cid) = pair
    if rel_col == Single(Some("dept_id")) {
      guard q4.columns[cid].origin is LoopCol(_, _) else {
        fail("expected LoopCol origin on backfilled dept_id")
      }
      has_dept_id = true
    }
    if rel_col == Single(Some("id")) {
      guard q4.columns[cid].origin is LoopCol(_, _) else {
        fail("expected LoopCol origin on backfilled id")
      }
      has_id = true
    }
  }
  assert_true(has_dept_id)
  assert_true(has_id)
}

///|
test "group starts without the outer sort and clears it on exit per PRQL 0.13.14" {
  let q = assert_ok_resolve(
    "from sales | sort id | group dept (derive {r = rank amount, d = rank_dense amount}) | derive {after = lag 1 amount} | select {id, r, d, after}",
  )
  guard q.relation.kind is Pipeline(transforms) else {
    fail("expected Pipeline")
  }
  let mut group_windows = 0
  let mut outer_windows = 0
  let mut saw_clear_sort = false
  for transform in transforms {
    match transform {
      Compute({ name: Some("r" | "d"), window: Some(win), .. }) => {
        assert_eq(win.partition.length(), 1)
        assert_true(win.sort.is_empty())
        group_windows += 1
      }
      Compute({ name: Some("after"), window: Some(win), .. }) => {
        assert_true(win.partition.is_empty())
        assert_true(win.sort.is_empty())
        outer_windows += 1
      }
      Sort(sorts) if sorts.is_empty() => saw_clear_sort = true
      _ => ()
    }
  }
  assert_eq(group_windows, 2)
  assert_eq(outer_windows, 1)
  assert_true(saw_clear_sort)
}

///|
test "regression: apply_group isolates in-group sort and suppresses global Sort before aggregate" {
  // 2a. `group dept (sort -salary | derive {r = rank this}) | derive {g = rank this}`
  let q1 = assert_ok_resolve(
    "from employees\ngroup dept (\n  sort -salary\n  derive {r = rank this}\n)\nderive {g = rank this}",
  )
  guard q1.relation.kind is Pipeline(trs1) else { fail("expected Pipeline") }
  let mut saw_global_sort = false
  let mut saw_r = false
  let mut saw_g = false
  for tr in trs1 {
    match tr {
      Sort(_) => saw_global_sort = true
      Compute({ name: Some("r"), window: Some(win), .. }) => {
        assert_eq(win.partition.length(), 1)
        assert_eq(win.sort.length(), 1)
        assert_eq(win.sort[0].direction, Desc)
        saw_r = true
      }
      Compute({ name: Some("g"), window: Some(win), .. }) => {
        assert_eq(win.partition.length(), 0)
        assert_eq(win.sort.length(), 0)
        saw_g = true
      }
      _ => ()
    }
  }
  assert_true(!saw_global_sort)
  assert_true(saw_r)
  assert_true(saw_g)

  // 2b. `group dept (sort -salary | take 2) | take 5` does not leak inner sort to outer take
  let q2 = assert_ok_resolve(
    "from employees\ngroup dept (\n  sort -salary\n  take 2\n)\ntake 5",
  )
  guard q2.relation.kind is Pipeline(trs2) else { fail("expected Pipeline") }
  let takes : Array[@rq.Take] = []
  for tr in trs2 {
    match tr {
      Sort(_) =>
        fail("in-group sort without aggregate must not emit global Sort")
      Take(tk) => takes.push(tk)
      _ => ()
    }
  }
  assert_eq(takes.length(), 2)
  assert_eq(takes[0].partition.length(), 1)
  assert_eq(takes[0].sort.length(), 1)
  assert_eq(takes[1].partition.length(), 0)
  assert_eq(takes[1].sort.length(), 0)

  // 2c. Post-aggregate sort inside `group` DOES emit global Sort and persists to outer `take`
  let q3 = assert_ok_resolve(
    "from employees\ngroup dept (\n  aggregate {avg_sal = average salary}\n  sort -avg_sal\n)\ntake 3",
  )
  guard q3.relation.kind is Pipeline(trs3) else { fail("expected Pipeline") }
  let mut saw_post_agg_sort = false
  let mut saw_outer_take = false
  for tr in trs3 {
    match tr {
      Sort(keys) => {
        assert_eq(keys.length(), 1)
        assert_eq(keys[0].direction, Desc)
        saw_post_agg_sort = true
      }
      Take(tk) => {
        assert_eq(tk.partition.length(), 0)
        assert_eq(tk.sort.length(), 1)
        saw_outer_take = true
      }
      _ => ()
    }
  }
  assert_true(saw_post_agg_sort)
  assert_true(saw_outer_take)
}

///|
test "regression: right-associative scalar pipeline emits single atomic window Compute with zero orphans" {
  let src =
    #|let add1 = x -> x + 1
    #|from employees
    #|window sort:hire_date (
    #|  derive {next_sal = salary | lag 1 | add1}
    #|)
  let q = assert_ok_resolve(src)
  guard q.relation.kind is Pipeline(trs) else { fail("expected Pipeline") }
  let windowed_cids : Array[Int32] = []
  let mut outer_ref_cid : Int32 = -1
  for tr in trs {
    match tr {
      Compute(
        {
          id,
          window: Some(_),
          expr: { kind: BuiltinCall("std.lag", _), .. },
          ..
        },
      ) => windowed_cids.push(id)
      Compute(
        {
          name: Some("next_sal"),
          window: None,
          expr: {
            kind: Binary(
              Add,
              { kind: ColumnRef(wcid), .. },
              { kind: Literal(Int("1")), .. },
            ),
            ..
          },
          ..
        },
      ) => outer_ref_cid = wcid
      _ => ()
    }
  }
  assert_eq(windowed_cids.length(), 1)
  assert_eq(outer_ref_cid, windowed_cids[0])

  // Piped macro bomb still blocked by ExpansionStepsExceeded
  let _ = assert_err_resolve(
    "let dup = x -> x + x\nfrom t | derive {y = a | dup | dup | dup | dup | dup | dup | dup | dup | dup | dup | dup | dup | dup}",
    ExpansionStepsExceeded,
  )
}

///|
test "regression: recursive default params and Param(Thunk) unwrapping across transforms" {
  // 4a. Self-recursive default argument reports RecursionDetected (not CallDepthExceeded)
  let _ = assert_err_resolve(
    "let f = x d:(f 1) -> x + d\nfrom t | derive {y = f 2}",
    RecursionDetected,
  )
  // Valid nested call with non-recursive default still succeeds
  let _ = assert_ok_resolve(
    "let f = x d:1 -> x + d\nfrom t | derive {y = f (f 2)}",
  )

  // 4b. `top_by (-salary)` unwraps Unary(Neg) to Desc sort direction
  let q_desc = assert_ok_resolve(
    "let top_by = col rel -> (rel | sort col | take 5)\nfrom employees\ntop_by (-salary)",
  )
  guard q_desc.relation.kind is Pipeline(dtrs) else {
    fail("expected Pipeline")
  }
  guard dtrs[1] is Sort([key0]) else { fail("expected Sort with 1 key") }
  assert_eq(key0.direction, Desc)
  guard q_desc.columns[key0.column].origin is TableColumn(_, _, "salary") else {
    fail("expected Desc sort directly on salary column, not Computed(-salary)")
  }

  // 4c. `top_by {-salary, name}` unwraps Tuple parameter in sort
  let q_multi = assert_ok_resolve(
    "let top_by = col rel -> (rel | sort col | take 5)\nfrom employees\ntop_by {-salary, name}",
  )
  guard q_multi.relation.kind is Pipeline(mtrs) else {
    fail("expected Pipeline")
  }
  guard mtrs[1] is Sort(mkeys) else { fail("expected Sort with 2 keys") }
  assert_eq(mkeys.length(), 2)
  assert_eq(mkeys[0].direction, Desc)
  assert_eq(mkeys[1].direction, Asc)

  // 4d. `select cols` and `select !{col}` unwrap Tuple and Unary(Not) parameters
  let q_proj = assert_ok_resolve(
    "let proj = cols rel -> (rel | select cols)\nfrom [{a = 1, b = 2, c = 3}]\nproj {a, b}",
  )
  assert_eq(q_proj.relation.columns, [Single(Some("a")), Single(Some("b"))])

  let q_excl = assert_ok_resolve(
    "let proj = cols rel -> (rel | select cols)\nfrom [{a = 1, b = 2, secret = 3}]\nproj !{secret}",
  )
  assert_eq(q_excl.relation.columns, [Single(Some("a")), Single(Some("b"))])

  // 4e. `derive`, `group`, and `aggregate` unwrap Tuple/Assign parameters
  let q_wrap = assert_ok_resolve(
    "let add_cols = defs rel -> (rel | derive defs)\nlet summarize = keys aggs rel -> (rel | group keys (aggregate aggs))\nfrom employees\nadd_cols {bonus = salary * 0.1}\nsummarize {dept} {total = sum bonus}",
  )
  assert_eq(q_wrap.relation.columns, [
    Single(Some("dept")),
    Single(Some("total")),
  ])
}

///|
test "regression: Int64 overflow guard, dual-wildcard SetOp lineage, Param alias, and duplicate checks" {
  // Int64 overflow rejected in `take` and `window rolling`
  let _ = assert_err_resolve(
    "from t | take 18446744073709551617",
    InvalidTakeRange,
  )
  let _ = assert_err_resolve(
    "from t | take 9223372036854775808",
    InvalidTakeRange,
  )
  let _ = assert_err_resolve(
    "from t | window rolling:9223372036854775808 (derive {s = sum x})",
    InvalidWindowSpec,
  )

  // Dual-wildcard SetOp pairs matching `derive` Single columns directly
  let q_set = assert_ok_resolve(
    "from a | derive {extra = 1} | append (from b | derive {extra = 2})",
  )
  guard q_set.relation.kind is Pipeline(strs) else { fail("expected Pipeline") }
  guard strs[strs.length() - 1] is Select([_, extra_out_cid]) else {
    fail("expected [wildcard, extra] select cids")
  }
  guard q_set.columns[extra_out_cid].origin is SetOp(Append, l_cid, r_cid) else {
    fail("expected SetOp(Append) origin on extra")
  }
  guard q_set.columns[l_cid].origin is Computed(_, Derived) else {
    fail("expected left extra to be Computed Derived")
  }
  guard q_set.columns[r_cid].origin is TableColumn(_, _, "extra") else {
    fail(
      "expected right extra paired to bottom Single(\"extra\"), not TableWildcard",
    )
  }

  // Relation parameter alias passthrough without duplicate TableRef allocation
  let q_param_rel = assert_ok_resolve(
    "let join_as = tbl rel -> (rel | join rhs=tbl (this.id == rhs.id))\nfrom e=employees\njoin_as departments\nselect {e.id, rhs.name}",
  )
  assert_eq(q_param_rel.relation.columns, [
    Single(Some("id")),
    Single(Some("name")),
  ])

  // Same-source select dedup (`select {e.id, id}`) and duplicate group key check (`group {dept, dept}`)
  let q_dedup_qual = assert_ok_resolve("from e=employees\nselect {e.id, id}")
  assert_eq(q_dedup_qual.relation.columns, [Single(Some("id"))])
  let _ = assert_err_resolve(
    "from employees\ngroup {dept, dept} (aggregate {n = count this})",
    DuplicateColumn,
  )
}

///|
test "Case E: duplicate output alias demotion, same-source dedup, and aggregate aliases" {
  // Same-source unaliased dedup keeps first position
  let q1 = assert_ok_resolve("from employees\nselect {id, id}")
  assert_eq(q1.relation.columns, [Single(Some("id"))])

  let q2 = assert_ok_resolve("from employees\nselect {id, amount, id}")
  assert_eq(q2.relation.columns, [Single(Some("id")), Single(Some("amount"))])

  let q3 = assert_ok_resolve("from t=employees\nselect {t.id, t.id}")
  assert_eq(q3.relation.columns, [Single(Some("id"))])

  let q4 = assert_ok_resolve("from employees\nselect {id, z = id, id}")
  assert_eq(q4.relation.columns, [Single(Some("id")), Single(Some("z"))])

  // Explicit Assign always allocates a new Compute and demotes earlier duplicate
  let q5 = assert_ok_resolve("from employees\nselect {a = id, a = id}")
  assert_eq(q5.relation.columns, [Single(None), Single(Some("a"))])

  // Direct base column demotion wraps in anonymous Compute without mutating shared TableColumn meta
  let q6 = assert_ok_resolve(
    "from employees\nselect {id, id = amount, orig_id = id}",
  )
  assert_eq(q6.relation.columns, [
    Single(None),
    Single(Some("id")),
    Single(Some("orig_id")),
  ])
  guard q6.relation.kind is Pipeline(trs6) else { fail("expected Pipeline") }
  guard trs6[trs6.length() - 1] is Select(cids6) else {
    fail("expected final Select")
  }
  assert_eq(cids6.length(), 3)
  assert_eq(q6.columns[cids6[0]].name, None)
  assert_eq(q6.columns[cids6[1]].name, Some("id"))
  // Downstream `filter` / `select` binds to the last surviving alias
  let q7 = assert_ok_resolve(
    "from employees\nselect {z = id, z = amount}\nfilter z > 10\nselect {z}",
  )
  assert_eq(q7.relation.columns, [Single(Some("z"))])

  // Aggregate allows duplicate aggregate aliases and demotes earlier ones
  let q8 = assert_ok_resolve(
    "from employees\naggregate {s = sum salary, s = sum bonus}",
  )
  assert_eq(q8.relation.columns, [Single(None), Single(Some("s"))])

  let q9 = assert_ok_resolve(
    "from employees\ngroup {dept} (aggregate {s = sum salary, s = sum bonus})\nfilter s > 0",
  )
  assert_eq(q9.relation.columns, [
    Single(Some("dept")),
    Single(None),
    Single(Some("s")),
  ])

  // Aggregate alias colliding with group key still rejects with DuplicateColumn
  let _ = assert_err_resolve(
    "from employees\ngroup {k} (aggregate {k = sum a})",
    DuplicateColumn,
  )
  // Inline table duplicate column still rejects with DuplicateColumn
  let _ = assert_err_resolve("from [{a = 1, a = 2}]", DuplicateColumn)
}

///|
test "Case F: from_text CSV and JSON parsing, entry points, and validation" {
  // Default CSV with triple-quoted leading/trailing blank lines, CRLF, quotes, commas, newlines, empty cell
  let csv_src =
    #|from_text '''
    #|a,b,c
    #|1,"hello, world","say ""hi"""
    #|"line1
    #|line2","",
    #|'''
  let q_csv = assert_ok_resolve(csv_src)
  assert_eq(q_csv.relation.columns, [
    Single(Some("a")),
    Single(Some("b")),
    Single(Some("c")),
  ])
  guard q_csv.tables[0].relation.kind is Literal(cols_csv, rows_csv) else {
    fail("expected Literal table")
  }
  assert_eq(cols_csv, ["a", "b", "c"])
  assert_eq(rows_csv.length(), 2)
  assert_eq(rows_csv[0][1].kind, Literal(String("hello, world")))
  assert_eq(rows_csv[0][2].kind, Literal(String("say \"hi\"")))
  assert_eq(rows_csv[1][0].kind, Literal(String("line1\nline2")))
  assert_eq(rows_csv[1][1].kind, Literal(String("")))
  assert_eq(rows_csv[1][2].kind, Literal(String("")))

  // Header-only CSV (0 rows) and std.from_text
  let q_empty_csv = assert_ok_resolve("std.from_text format:csv \"a,b\\r\\n\"")
  guard q_empty_csv.tables[0].relation.kind is Literal(ecols, erows) else {
    fail("expected Literal table")
  }
  assert_eq(ecols, ["a", "b"])
  assert_eq(erows.length(), 0)

  // Piped start and `let` string variable + RawString
  let q_pipe = assert_ok_resolve(
    "\"x,y\\n1,2\" | from_text | filter x == \"1\"",
  )
  assert_eq(q_pipe.relation.columns, [Single(Some("x")), Single(Some("y"))])

  let q_let_str = assert_ok_resolve(
    "let raw = r'{\"columns\":[\"k\",\"v\"],\"data\":[[1,\"a\\nb\"]]}'\nfrom_text format:json raw",
  )
  assert_eq(q_let_str.relation.columns, [Single(Some("k")), Single(Some("v"))])

  // Direct join against from_text avoids redundant wrapper Pipeline TableDecl
  let q_join_ft = assert_ok_resolve(
    "from employees\njoin rhs=(from_text \"id,tag\\n1,vip\") (==id)\nselect {employees.id, rhs.tag}",
  )
  assert_eq(q_join_ft.relation.columns, [
    Single(Some("id")),
    Single(Some("tag")),
  ])
  let mut literal_decl_count : Int32 = 0
  for tbl in q_join_ft.tables {
    if tbl.relation.kind is Literal(_, _) {
      literal_decl_count += 1
    }
  }
  assert_eq(literal_decl_count, 1)

  // JSON Shape 1: lexicographical column order (`B`, `_`, `aa`, `b`), missing keys, negatives, -0, overflow, nested -> Null
  let json1 =
    #|from_text format:json """
    #|[
    #|  {"b": 1, "aa": -7, "B": -1.5, "_": -0, "big": 9223372036854775808, "min": -9223372036854775808, "nest": [1, 2], "obj": {"k": 1}},
    #|  {"b": 2, "extra": 99}
    #|]
    #|"""
  let q_j1 = assert_ok_resolve(json1)
  guard q_j1.tables[0].relation.kind is Literal(j1_cols, j1_rows) else {
    fail("expected JSON Literal table")
  }
  assert_eq(j1_cols, ["B", "_", "aa", "b", "big", "min", "nest", "obj"])
  assert_eq(j1_rows.length(), 2)
  // Row 0: B = -1.5 (Unary Neg Float), _ = -0.0 (Unary Neg Float), aa = -7 (Unary Neg Int), b = 1, big = Null, min = -9223372036854775808, nest = Null, obj = Null
  guard j1_rows[0][0].kind is Unary(Neg, { kind: Literal(Float("1.5")), .. }) else {
    fail("expected Unary(Neg, Float(\"1.5\"))")
  }
  guard j1_rows[0][1].kind is Unary(Neg, { kind: Literal(Float("0.0")), .. }) else {
    fail("expected Unary(Neg, Float(\"0.0\"))")
  }
  guard j1_rows[0][2].kind is Unary(Neg, { kind: Literal(Int("7")), .. }) else {
    fail("expected Unary(Neg, Int(\"7\"))")
  }
  assert_eq(j1_rows[0][3].kind, Literal(Int("1")))
  assert_eq(j1_rows[0][4].kind, Literal(Null))
  guard j1_rows[0][5].kind
    is Unary(Neg, { kind: Literal(Int("9223372036854775808")), .. }) else {
    fail("expected Int64::MIN via Unary(Neg, Int)")
  }
  assert_eq(j1_rows[0][6].kind, Literal(Null))
  assert_eq(j1_rows[0][7].kind, Literal(Null))
  // Row 1: missing keys filled with Null, extra key ignored
  assert_eq(j1_rows[1][0].kind, Literal(Null))
  assert_eq(j1_rows[1][3].kind, Literal(Int("2")))

  // JSON Shape 2 with empty data
  let q_j2 = assert_ok_resolve(
    "from_text format:json \"{\\\"columns\\\":[\\\"c1\\\",\\\"c2\\\"],\\\"data\\\":[]}\"",
  )
  guard q_j2.tables[0].relation.kind is Literal(j2_cols, j2_rows) else {
    fail("expected JSON Shape 2 Literal")
  }
  assert_eq(j2_cols, ["c1", "c2"])
  assert_eq(j2_rows.length(), 0)

  // Negative validations
  let _ = assert_err_resolve(
    "from employees\nfrom_text \"a\\n1\"",
    InvalidTransform,
  )
  let _ = assert_err_resolve("from employees\nfrom_text", InvalidTransform)
  let _ = assert_err_resolve(
    "from employees\nfrom_text format:json",
    InvalidTransform,
  )
  let _ = assert_err_resolve("from_text unknown:1 \"a\\n1\"", UnknownNamedArg)
  let _ = assert_err_resolve(
    "from_text format:csv format:json \"a\\n1\"",
    DuplicateNamedArg,
  )
  let _ = assert_err_resolve(
    "from_text format:\"json\" \"[]\"",
    InvalidArgument,
  )
  let _ = assert_err_resolve("from_text format:yaml \"a: 1\"", InvalidArgument)
  let _ = assert_err_resolve("from_text \"\"", InvalidInlineTable)
  let _ = assert_err_resolve("from_text \",b\\n1,2\"", InvalidInlineTable)
  let _ = assert_err_resolve("from_text \"a,a\\n1,2\"", DuplicateColumn)
  let _ = assert_err_resolve("from_text \"a,b\\n1\"", InvalidInlineTable)
  let _ = assert_err_resolve(
    "from_text \"a,b\\n1,\\\"unclosed\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve(
    "from_text \"a,b\\n\\\"x\\\"y,2\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve("from_text \"a,b\\n1,x\\\"y\"", InvalidInlineTable)
  let _ = assert_err_resolve("from_text format:json \"[]\"", InvalidInlineTable)
  let _ = assert_err_resolve(
    "from_text format:json \"[{}]\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve(
    "from_text format:json \"[{\\\"a\\\":1}, 3]\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve(
    "from_text format:json \"[{\\\"\\\":1}]\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve(
    "from_text format:json \"{\\\"columns\\\":[\\\"a\\\",\\\"a\\\"],\\\"data\\\":[]}\"",
    DuplicateColumn,
  )
  let _ = assert_err_resolve(
    "from_text format:json \"{\\\"columns\\\":[\\\"a\\\",\\\"b\\\"],\\\"data\\\":[[1]]}\"",
    InvalidInlineTable,
  )
  let _ = assert_err_resolve(
    "from_text format:json \"{bad\"",
    InvalidInlineTable,
  )
  // Cyclic `let` string arg detected
  let _ = assert_err_resolve(
    "let a = b\nlet b = a\nfrom_text a",
    RecursionDetected,
  )
  // Step budget DoS guard on CSV
  let tight_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 5,
  }
  guard @semantic.resolve_with_limits(
      "from_text \"a,b\\n1,2\\n3,4\\n5,6\\n7,8\"", tight_limits,
    )
    is Err(dos_err) else {
    fail("expected ExpansionStepsExceeded for large CSV under tight limit")
  }
  assert_eq(dos_err.code, ExpansionStepsExceeded)
}

///|
test "Case I: static function parameter type annotation checking" {
  // Positive cases across all 9 built-in types + null compatibility + unary + case + inline table relation
  let ok_src =
    #|let f_int = x <int> -> x + 1
    #|let f_flt = x <float> -> x + 1.0
    #|let f_txt = x <text> -> x
    #|let f_bol = x <bool> -> x
    #|let f_dt = x <date> -> x
    #|let f_tm = x <time> -> x
    #|let f_ts = x <timestamp> -> x
    #|let f_arr = x <array> -> 1
    #|let f_rel = r <relation> -> (r | take 1)
    #|let c_int = 42
    #|f_rel [{id = 1}]
    #|select {
    #|  a = f_int 1,
    #|  b = f_int (-5),
    #|  c = f_int null,
    #|  d = f_int c_int,
    #|  e = f_int id,
    #|  f = f_flt (-1.5),
    #|  g = f_txt f"hi-{id}",
    #|  h = f_bol (id > 0),
    #|  i = f_bol (!false),
    #|  j = f_dt @2026-12-08,
    #|  k = f_tm @09:30:00,
    #|  l = f_ts @2026-12-08T09:00:00Z,
    #|  m = f_arr [1, 2, 3],
    #|  n = f_arr null,
    #|  o = f_int (case [id > 0 => 1, true => null]),
    #|  p = f_int (case [id > 0 => 1, true => "mixed"]),
    #|}
  let _ = assert_ok_resolve(ok_src)

  // Uncalled function with mismatched default does NOT fail
  let _ = assert_ok_resolve(
    "let unused = x <int> y <text>:1 -> x\nfrom employees\nselect {id}",
  )

  // Frame column shadowing outer `let` avoids false positive
  let _ = assert_ok_resolve(
    "let c = 1.5\nlet f = x <int> -> x + 1\nfrom employees\nderive {c = 1}\nselect {a = f c}",
  )

  // Strict int vs float rejection and diagnostic message format
  let err_f = assert_err_resolve(
    "let inc = x <int> -> x + 1\nfrom employees\nselect {a = inc \"bad\"}",
    InvalidArgument,
  )
  assert_true(
    err_f.message.contains(
      "function `inc`, param `x` expected type `int`, but found type `text`",
    ),
  )

  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom employees\nselect {a = f 1.5}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <float> -> 1\nfrom employees\nselect {a = f 1}",
    InvalidArgument,
  )
  // Named param default checked when omitted, and overridden arg checked when supplied
  let _ = assert_err_resolve(
    "let f = x <int> y <text>:1 -> x\nfrom employees\nselect {a = f 1}",
    InvalidArgument,
  )
  let _ = assert_ok_resolve(
    "let f = x <int> y <text>:1 -> x\nfrom employees\nselect {a = f y:\"ok\" 1}",
  )
  let _ = assert_err_resolve(
    "let f = x <int> y <text>:\"ok\" -> x\nfrom employees\nselect {a = f y:99 1}",
    InvalidArgument,
  )
  // Piped CurrentRelation checked against non-relation param
  let err_rel = assert_err_resolve(
    "let f = x <int> -> x\nfrom employees\nf",
    InvalidArgument,
  )
  assert_true(
    err_rel.message.contains("expected type `int`, but found type `relation`"),
  )
  // Scalar passed to <relation> and null passed to <relation> rejected
  let _ = assert_err_resolve(
    "let f = r <relation> -> (r | take 1)\nfrom employees\nselect {a = f 1}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = r <relation> -> (r | take 1)\nf null",
    InvalidArgument,
  )
  // Range, Tuple, Bool, homogeneous Case mismatch rejected
  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom employees\nselect {a = f (1..3)}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom employees\nselect {a = f {1, 2}}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom employees\nselect {a = f (id == 1)}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom employees\nselect {a = f (case [id > 0 => \"a\", true => \"b\"])}",
    InvalidArgument,
  )
  // Unknown type names immediately rejected even on unknown column argument
  let _ = assert_err_resolve(
    "let f = x <foo> -> x\nfrom employees\nselect {a = f id}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <scalar> -> x\nfrom employees\nselect {a = f id}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <int32> -> x\nfrom employees\nselect {a = f id}",
    InvalidArgument,
  )
}

///|
test "M1 review regressions: CSV BOM/CR/blank-lines, relation frame shadow, func/range/std types, select wildcard demotion" {
  // 1. CSV UTF-8 BOM stripping (plain and quoted headers, BOM-only rejected)
  let q_bom1 = assert_ok_resolve(
    "from_text \"\u{FEFF}a,b\\n1,2\\n\" | select {a}",
  )
  assert_eq(q_bom1.relation.columns, [Single(Some("a"))])
  let q_bom2 = assert_ok_resolve("from_text \"\u{FEFF}\\\"a\\\",b\\n1,2\\n\"")
  guard q_bom2.tables[0].relation.kind is Literal(b2_cols, b2_rows) else {
    fail("expected Literal")
  }
  assert_eq(b2_cols, ["a", "b"])
  assert_eq(b2_rows.length(), 1)
  let _ = assert_err_resolve("from_text \"\u{FEFF}\"", InvalidInlineTable)

  // 2. CSV CR-only, blank lines between rows, explicit empty quoted row, quoted CR preserved
  let q_cr = assert_ok_resolve("from_text \"a,b\\r1,2\\r\"")
  guard q_cr.tables[0].relation.kind is Literal(cr_cols, cr_rows) else {
    fail("expected Literal")
  }
  assert_eq(cr_cols, ["a", "b"])
  assert_eq(cr_rows.length(), 1)
  assert_eq(cr_rows[0][0].kind, Literal(String("1")))
  assert_eq(cr_rows[0][1].kind, Literal(String("2")))

  let q_blank_multi = assert_ok_resolve("from_text \"a,b\\n1,2\\n\\n3,4\\n\"")
  guard q_blank_multi.tables[0].relation.kind is Literal(_, bm_rows) else {
    fail("expected Literal")
  }
  assert_eq(bm_rows.length(), 2)

  let q_blank_crlf = assert_ok_resolve(
    "from_text \"a,b\\r\\n1,2\\r\\n\\r\\n3,4\\r\\n\"",
  )
  guard q_blank_crlf.tables[0].relation.kind is Literal(_, bc_rows) else {
    fail("expected Literal")
  }
  assert_eq(bc_rows.length(), 2)

  let q_blank_single = assert_ok_resolve("from_text \"a\\n1\\n\\n2\\n\"")
  guard q_blank_single.tables[0].relation.kind is Literal(_, bs_rows) else {
    fail("expected Literal")
  }
  assert_eq(bs_rows.length(), 2)

  let q_quoted_empty = assert_ok_resolve(
    "from_text \"a\\n1\\n\\\"\\\"\\n2\\n\"",
  )
  guard q_quoted_empty.tables[0].relation.kind is Literal(_, qe_rows) else {
    fail("expected Literal")
  }
  assert_eq(qe_rows.length(), 3)
  assert_eq(qe_rows[1][0].kind, Literal(String("")))

  let q_quoted_cr = assert_ok_resolve("from_text \"a\\n\\\"x\\ry\\\"\\n\"")
  guard q_quoted_cr.tables[0].relation.kind is Literal(_, qcr_rows) else {
    fail("expected Literal")
  }
  assert_eq(qcr_rows[0][0].kind, Literal(String("x\ry")))

  // 3. Relation-level function call passes piped frame for shadow detection
  let _ = assert_ok_resolve(
    "let c = \"str\"\nlet f = col <int> r <relation> -> (r | filter col > 0)\nfrom t | derive {c = 1} | f c",
  )
  let _ = assert_ok_resolve(
    "let c = \"str\"\nlet f = col <int> r <relation> -> (r | filter col > 0)\nfrom [{c = 1}] | f c",
  )
  let _ = assert_ok_resolve(
    "let a = \"str\"\nlet f = x <int>:a r <relation> -> (r | filter x > 0)\nfrom [{a = 2}] | f",
  )
  // Unshadowed `let a = "str"` in default still rejected
  let _ = assert_err_resolve(
    "let a = \"str\"\nlet f = x <int>:a r <relation> -> (r | filter x > 0)\nfrom [{b = 2}] | f",
    InvalidArgument,
  )

  // 4. <func>, <range>, std.* prefixed types, inline table matching <array>, and relation-var Pipeline
  let _ = assert_ok_resolve(
    "let apply = g <func> x -> g x\nlet dbl = n <std.int> -> n * 2\nfrom t | select {a = apply dbl id, b = apply (k -> k + 1) id}",
  )
  let _ = assert_ok_resolve(
    "let in_r = r <range> -> (id | in r)\nfrom t | filter (in_r 1..10)",
  )
  let _ = assert_ok_resolve(
    "let in_r = r <std.range> -> (id | in r)\nfrom t | filter (in_r 1..10)",
  )
  let _ = assert_ok_resolve(
    "let f = xs <std.array> -> 1\nfrom t | select {a = f [{a = 1}]}",
  )
  let _ = assert_ok_resolve(
    "let f = g <std.func> -> 1\nfrom t | select {a = f null}",
  )
  let _ = assert_ok_resolve(
    "let f = r <range> -> 1\nfrom t | select {a = f null}",
  )
  let _ = assert_err_resolve(
    "let dbl = n -> n * 2\nlet f = x <int> -> 1\nfrom t | select {a = f dbl}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = x <int> -> 1\nfrom t | select {a = f (n -> n * 2)}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = g <func> -> 1\nfrom t | select {a = f 123}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let f = r <range> -> 1\nfrom t | select {a = f 123}",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from employees | into r1\nlet r2 = (r1 | take 1)\nlet f = x <int> -> 1\nfrom t | select {a = f r2}",
    InvalidArgument,
  )

  // 5. `select {id = amount, *}` demotes earlier `id = amount` so `sort {id}` is unambiguous
  let q_star = assert_ok_resolve(
    "from [{id = 1, amount = 100}]\nselect {id = amount, *}\nsort {id}",
  )
  assert_eq(q_star.relation.columns, [
    Single(None),
    Single(Some("id")),
    Single(Some("amount")),
  ])
}

///|
test "M2A: type declarations, alias expansion, structural validation, and import resolution" {
  // 1. Scalar, chained, forward, cross-module, and lexical `closure_env` type aliases
  let src_aliases =
    #|type MyInt = int
    #|type NumAlias = MyInt
    #|type Fwd = Target
    #|type Target = text
    #|module m {
    #|  type LocalInt = int
    #|  let inc_local = x <LocalInt> -> x + 1
    #|  let inc_qual = x <m.LocalInt> -> x + 1
    #|}
    #|let f = a <NumAlias> b <Fwd> -> a
    #|from t | select { x = f 10 "hi", y = m.inc_local 1, z = m.inc_qual 2 }
  let _ = assert_ok_resolve(src_aliases)

  // Diagnostic preserves original alias AND expanded type
  let alias_err = assert_err_resolve(
    "type MyInt = int\nlet f = x <MyInt> -> x + 1\nfrom t | select { a = f \"bad\" }",
    InvalidArgument,
  )
  assert_true(alias_err.message.contains("`MyInt` (expands to `int`)"))
  assert_true(alias_err.message.contains("`text`"))

  // 2. Structural types: tuple, array, relation alias `[{a = int}]`, function type
  let src_struct =
    #|type Row = {a = int, b = text, ..}
    #|type Pos = {int, text}
    #|type Ints = [int]
    #|type Rel = [{a = int}]
    #|type Fn = func int text -> bool
    #|let use_row = r <Row> -> 1
    #|let use_pos = p <Pos> -> 1
    #|let use_arr = xs <Ints> -> 1
    #|let use_rel = r <Rel> -> (r | take 1)
    #|let use_fn = g <Fn> -> 1
    #|let h = a b -> a == 1
    #|from [{a = 1}]
    #|use_rel
    #|select {
    #|  r1 = use_row {a = 1, b = "ok"},
    #|  r2 = use_row null,
    #|  p1 = use_pos {1, "ok"},
    #|  a1 = use_arr [1, 2, 3],
    #|  a2 = use_arr null,
    #|  f1 = use_fn h,
    #|  f2 = use_fn null,
    #|}
  let _ = assert_ok_resolve(src_struct)
  // Direct structured annotations in `<...>` without `type` alias
  let _ = assert_ok_resolve(
    "let f = r <{a = int, b = text}> xs <[int]> g <func int -> int> -> 1\nfrom t | select { x = f {a = 1, b = \"hi\"} [1, 2] (k -> k + 1) }",
  )
  // Structural mismatches rejected
  let _ = assert_err_resolve(
    "type Row = {a = int, b = text}\nlet f = r <Row> -> 1\nfrom t | select { x = f 123 }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type Row = {a = int, b = text}\nlet f = r <Row> -> 1\nfrom t | select { x = f {a = \"bad\", b = \"ok\"} }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type Ints = [int]\nlet f = xs <Ints> -> 1\nfrom t | select { x = f 123 }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type Ints = [int]\nlet f = xs <Ints> -> 1\nfrom t | select { x = f [\"bad\"] }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type Rel = [{a = int}]\nlet f = r <Rel> -> 1\nfrom t | select { x = f [{a = \"bad\"}] }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type Fn = func int -> int\nlet f = g <Fn> -> 1\nfrom t | select { x = f 123 }",
    InvalidArgument,
  )

  // 3. Eager Pass 2 `type` validation (cycles, unknown types, values used as types)
  let _ = assert_err_resolve("type A = A\nfrom t", RecursionDetected)
  let _ = assert_err_resolve(
    "type A = B\ntype B = A\nfrom t",
    RecursionDetected,
  )
  let _ = assert_err_resolve("type A = [A]\nfrom t", RecursionDetected)
  let _ = assert_err_resolve("type A = {x = A}\nfrom t", RecursionDetected)
  let _ = assert_err_resolve(
    "type A = func A -> int\nfrom t",
    RecursionDetected,
  )
  let _ = assert_err_resolve("type T = UnknownTy\nfrom t", UndefinedIdent)
  let _ = assert_err_resolve(
    "module m { type Bad = UnknownTy }\nfrom t",
    UndefinedIdent,
  )
  let _ = assert_err_resolve("let x = 1\ntype T = x\nfrom t", InvalidArgument)

  // 4. Misusing a type as value/table/call rejected (never falls through to wildcard); `as MyInt` passthrough works
  let _ = assert_err_resolve(
    "type MyInt = int\nfrom t | select { a = MyInt }",
    InvalidArgument,
  )
  let _ = assert_err_resolve("type MyInt = int\nfrom MyInt", InvalidArgument)
  let _ = assert_err_resolve(
    "type MyInt = int\nfrom t | select { a = MyInt 1 }",
    InvalidArgument,
  )
  let q_cast = assert_ok_resolve(
    "type MyInt = int\nfrom t | select { a = as MyInt x }",
  )
  assert_true(q_cast.to_json().contains("\"ty\":\"MyInt\""))

  // 5. `import` for vars, funcs (preserving closure env), relations, types, re-exports, forward imports, `std.*`
  let src_imports =
    #|import m.v
    #|import dbl = m.double_with_k
    #|import m.base_rel
    #|import m.MyInt
    #|import I = std.int
    #|import std.math.abs
    #|import my_abs = std.math.abs
    #|import m_math = std.math
    #|import s = std.select
    #|import f_from = std.from
    #|import cast = std.as
    #|import my_in = std.in
    #|module a {
    #|  let deep = 7
    #|}
    #|module b {
    #|  import a.deep
    #|}
    #|import b.deep
    #|module m {
    #|  let k = 10
    #|  let v = 3
    #|  let double_with_k = x -> x * 2 + k
    #|  let base_rel = (from [{id = 1, val = -5}])
    #|  type MyInt = int
    #|}
    #|let check_t = x <MyInt> y <I> -> x + y
    #|f_from base_rel
    #|filter (id | my_in [1, 2])
    #|s {
    #|  id,
    #|  a = abs val,
    #|  b = my_abs val,
    #|  c = m_math.abs val,
    #|  d = dbl v,
    #|  e = deep,
    #|  g = check_t 1 2,
    #|  h = (val | cast int),
    #|}
  let _ = assert_ok_resolve(src_imports)
  // `import ft = std.from_text` both direct and piped, plus imported string variable
  let _ = assert_ok_resolve(
    "module data { let raw = \"a,b\\n1,2\\n\" }\nimport data.raw\nimport ft = std.from_text\nft raw | select {a}",
  )
  let _ = assert_ok_resolve(
    "import ft = std.from_text\n\"a,b\\n1,2\\n\" | ft | select {a}",
  )
  // `import m.main` supplies entry query when no top-level query exists
  let _ = assert_ok_resolve(
    "module m {\n  let k = 5\n  let main = (from sales | select {id, k})\n}\nimport m.main",
  )

  // 6. Lazy missing import: unused OK, used on open table MUST report UndefinedIdent (never penetrate wildcard!)
  let _ = assert_ok_resolve("import m.nonexistent\nfrom t | select {id}")
  let _ = assert_err_resolve(
    "import m.nonexistent\nfrom t | select {a = nonexistent}",
    UndefinedIdent,
  )
  let _ = assert_err_resolve(
    "import m.nonexistent\nfrom nonexistent",
    UndefinedIdent,
  )
  // Explicit column shadows imported name
  let _ = assert_ok_resolve(
    "module m { let x = 100 }\nimport m.x\nfrom [{x = 1}] | select {v = x}",
  )

  // 7. Wildcard import `import m.*` rejected with InvalidArgument
  let _ = assert_err_resolve("import m.*\nfrom t", InvalidArgument)

  // 8. Import cycles reliably caught as RecursionDetected
  let _ = assert_err_resolve(
    "import x\nfrom t | select {a = x}",
    RecursionDetected,
  )
  let _ = assert_err_resolve(
    "module a { import b.x }\nmodule b { import a.x }\nfrom t | select {v = a.x}",
    RecursionDetected,
  )

  // 9. Bidirectional same-scope duplicate declarations across let/into/type/module/import/main
  let dup_cases : Array[String] = [
    "module m { let x = 1 }\nimport m.x\nlet x = 2\nfrom t", "module m { let x = 1 }\nlet x = 2\nimport m.x\nfrom t",
    "module m1 { let x = 1 }\nmodule m2 { let x = 2 }\nimport m1.x\nimport m2.x\nfrom t",
    "module m { let x = 1 }\nimport m.x\nfrom s | into x\nfrom t", "module m { let x = 1 }\nfrom s | into x\nimport m.x\nfrom t",
    "module m { let x = 1 }\nimport m.x\ntype x = int\nfrom t", "type x = int\nlet x = 1\nfrom t",
    "let x = 1\ntype x = int\nfrom t", "type T = int\ntype T = text\nfrom t", "module m { let main = (from s) }\nimport m.main\nfrom t",
    "from t\nmodule m { let main = (from s) }\nimport m.main",
  ]
  for src in dup_cases {
    let _ = assert_err_resolve(src, InvalidArgument)
  }
}

///|
test "M2A review fixes: B3 tuple arity/position, B4 func signatures, B5 return_ty, and N1 95-layer type chain" {
  // B3: Closed tuple `{a = int, b = text}` full truth table
  let closed_reject : Array[String] = [
    "{}", "{a = 1}", "{a = 1, b = \"a\", c = 3}", "{a = 1, c = 2}", "{b = \"x\", a = 1}",
    "{a = 1, b = 2}",
  ]
  for arg in closed_reject {
    let _ = assert_err_resolve(
      "type R = {a = int, b = text}\nlet f = r <R> -> 1\nfrom t | select { z = f \{arg} }",
      InvalidArgument,
    )
  }
  let closed_accept : Array[String] = [
    "{a = 1, c = \"z\"}", "{a = 1, b = \"z\"}", "{1, \"z\"}",
  ]
  for arg in closed_accept {
    let _ = assert_ok_resolve(
      "type R = {a = int, b = text}\nlet f = r <R> -> 1\nfrom t | select { z = f \{arg} }",
    )
  }
  // B3: Open tuple `{a = int, ..}`, empty `{}`, and `{..}`
  let _ = assert_err_resolve(
    "type R = {a = int, ..}\nlet f = r <R> -> 1\nfrom t | select { z = f {} }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type R = {a = int, ..}\nlet f = r <R> -> 1\nfrom t | select { z = f {a = \"bad\"} }",
    InvalidArgument,
  )
  for arg in ["{a = 1}", "{a = 1, b = \"x\"}", "{1, \"x\"}"] {
    let _ = assert_ok_resolve(
      "type R = {a = int, ..}\nlet f = r <R> -> 1\nfrom t | select { z = f \{arg} }",
    )
  }
  let _ = assert_ok_resolve(
    "type Empty = {}\nlet f = r <Empty> -> 1\nfrom t | select { z = f {} }",
  )
  let _ = assert_err_resolve(
    "type Empty = {}\nlet f = r <Empty> -> 1\nfrom t | select { z = f {a = 1} }",
    InvalidArgument,
  )
  let _ = assert_ok_resolve(
    "type Any = {..}\nlet f = r <Any> -> 1\nfrom t | select { a = f {}, b = f {x = 1} }",
  )

  // B4: Function type signature validation (`func int -> int` vs bare `func`)
  let _ = assert_err_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nlet h = a b -> a + b\nfrom t | select { z = f h }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nlet h = a <text> -> 1\nfrom t | select { z = f h }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nlet h = a <int> -> <text> \"hi\"\nfrom t | select { z = f h }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f (a b -> a + b) }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f std.text.replace }",
    InvalidArgument,
  )
  let _ = assert_ok_resolve(
    "type F = func int -> int\nlet f = g <F> -> 1\nlet h1 = a -> a + 1\nlet h2 = a <int> -> <int> a + 1\nfrom t | select { a = f h1, b = f h2, c = f (x -> x), d = f std.math.abs }",
  )
  let _ = assert_ok_resolve(
    "let f = g <func> -> 1\nlet h = a b -> a + b\nfrom t | select { z = f h }",
  )

  // B5: Function `return_ty` validation (missing imports, unknown types, lambdas, pipeline funcs)
  let _ = assert_err_resolve(
    "import bad = m.missing\nlet f = x -> <bad> x\nfrom t | select { z = f 1 }",
    UndefinedIdent,
  )
  let _ = assert_err_resolve(
    "let f = x -> <Bad> x\nfrom t | select { z = f 1 }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from t | select { z = (x -> <Bad> x) 1 }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "let p = r -> <Bad> (r | take 1)\nfrom t | p",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "import bad = m.missing\nlet p = r -> <bad> (r | take 1)\nfrom t | p",
    UndefinedIdent,
  )
  // Uncalled function with invalid return_ty does not error (matches prqlc 0.13.14)
  let _ = assert_ok_resolve("let f = x -> <Bad> x\nfrom t | select { id }")
  // Valid return_ty alias passes
  let _ = assert_ok_resolve(
    "type MyInt = int\nlet f = x <MyInt> -> <MyInt> x + 1\nfrom t | select { z = f 1 }",
  )

  // N1: 95-layer non-cyclic type alias chain + 20-layer diamond DAG resolve in O(N) without ExpansionStepsExceeded
  let chain_sb = StringBuilder()
  chain_sb.write_string("type T0 = int\n")
  for i in 1..<95 {
    chain_sb.write_string("type T\{i} = T\{i - 1}\n")
  }
  let chain_prefix = chain_sb.to_string()
  let _ = assert_ok_resolve(
    chain_prefix + "let f = x <T94> -> x + 1\nfrom t | select { z = f 1 }",
  )
  let _ = assert_err_resolve(
    chain_prefix + "let f = x <T94> -> x + 1\nfrom t | select { z = f \"bad\" }",
    InvalidArgument,
  )
  let dag_sb = StringBuilder()
  dag_sb.write_string("type D0 = int\n")
  for i in 1..<=20 {
    dag_sb.write_string("type D\{i} = {a = D\{i - 1}, b = D\{i - 1}}\n")
  }
  let _ = assert_ok_resolve(dag_sb.to_string() + "from t | select { id }")
}

///|
test "M2A review R2: N1-R1 30-layer diamond DAG bounded diagnostics/compat and B4-R1 std.* signatures" {
  // N1-R1: 30-layer diamond DAG mismatch must terminate instantly with strictly bounded diagnostic (< 512 bytes)
  let d30_sb = StringBuilder()
  d30_sb.write_string("type D0 = int\n")
  for i in 1..<=30 {
    d30_sb.write_string("type D\{i} = {a = D\{i - 1}, b = D\{i - 1}}\n")
  }
  let d30_prefix = d30_sb.to_string()
  let dag_err = assert_err_resolve(
    d30_prefix + "let f = x <D30> -> 1\nfrom t | select { z = f 123 }",
    InvalidArgument,
  )
  assert_true(dag_err.message.length() < 512)
  assert_true(dag_err.message.contains("`D30`"))

  // N1-R1: 30-layer diamond DAG compatibility check (both equal and mismatched leaf) runs in O(N) via memoization
  let e30_ok_sb = StringBuilder()
  e30_ok_sb.write_string(d30_prefix)
  e30_ok_sb.write_string("type E0 = int\n")
  for i in 1..<=30 {
    e30_ok_sb.write_string("type E\{i} = {a = E\{i - 1}, b = E\{i - 1}}\n")
  }
  let _ = assert_ok_resolve(
    e30_ok_sb.to_string() +
    "type F = func D30 -> int\nlet f = g <F> -> 1\nlet h = x <E30> -> 1\nfrom t | select { z = f h }",
  )
  let e30_bad_sb = StringBuilder()
  e30_bad_sb.write_string(d30_prefix)
  e30_bad_sb.write_string("type E0 = text\n")
  for i in 1..<=30 {
    e30_bad_sb.write_string("type E\{i} = {a = E\{i - 1}, b = E\{i - 1}}\n")
  }
  let dag_compat_err = assert_err_resolve(
    e30_bad_sb.to_string() +
    "type F = func D30 -> int\nlet f = g <F> -> 1\nlet h = x <E30> -> 1\nfrom t | select { z = f h }",
    InvalidArgument,
  )
  assert_true(dag_compat_err.message.length() < 512)

  // N1-R1: Deeply nested non-aliased inline type truncates cleanly with `...` and stays < 512 bytes
  let deep_inline = "{a = {a = {a = {a = {a = {a = {a = {a = int}}}}}}}}"
  let inline_err = assert_err_resolve(
    "let f = x <\{deep_inline}> -> 1\nfrom t | select { z = f 123 }",
    InvalidArgument,
  )
  assert_true(inline_err.message.length() < 512)
  assert_true(inline_err.message.contains("..."))

  // B4-R1: Direct `std.*` symbols against `type F = func int -> int`
  let std_reject_direct : Array[String] = [
    "std.as", "std.filter", "std.select", "std.derive", "std.sort", "std.take", "std.group",
    "std.aggregate", "std.join", "std.window", "std.append", "std.remove", "std.intersect",
    "std.loop", "std.from", "std.from_text", "std.math.round", "std.math.pow", "std.text.replace",
    "std.text.lower", "std.in", "std.coalesce", "std.lag", "std.sum", "std.count",
    "math.round",
  ]
  for sym in std_reject_direct {
    let _ = assert_err_resolve(
      "type F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f \{sym} }",
      InvalidArgument,
    )
  }
  let std_accept_direct : Array[String] = [
    "std.math.abs", "std.math.floor", "std.math.ceil", "std.math.sqrt", "std.text.length",
    "math.abs",
  ]
  for sym in std_accept_direct {
    let _ = assert_ok_resolve(
      "type F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f \{sym} }",
    )
  }
  // B4-R1: Imported aliases against `type F = func int -> int`
  for
    pair in [
      ("cast", "std.as"),
      ("flt", "std.filter"),
      ("sel", "std.select"),
      ("tk", "std.take"),
      ("rnd", "std.math.round"),
    ] {
    let (al, target) = pair
    let _ = assert_err_resolve(
      "import \{al} = \{target}\ntype F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f \{al} }",
      InvalidArgument,
    )
  }
  let _ = assert_ok_resolve(
    "import a = std.math.abs\ntype F = func int -> int\nlet f = g <F> -> 1\nfrom t | select { z = f a }",
  )
  // B4-R1: Exact matching signatures for 2-arg std.* and transforms pass
  let _ = assert_ok_resolve(
    "type F2 = func int int -> int\ntype FFilter = func bool relation -> relation\ntype FText = func text -> text\nlet f2 = g <F2> -> 1\nlet ff = g <FFilter> -> 1\nlet ft = g <FText> -> 1\nfrom t | select { a = f2 std.as, b = f2 std.math.round, c = f2 std.coalesce, d = ff std.filter, e = ft std.text.lower }",
  )
}

///|
fn test_utf8_byte_len(s : String) -> Int32 {
  let mut total : Int32 = 0
  for ch in s {
    let code = ch.to_int()
    if code <= 0x7F {
      total += 1
    } else if code <= 0x7FF {
      total += 2
    } else if code <= 0xFFFF {
      total += 3
    } else {
      total += 4
    }
  }
  total
}

///|
fn extract_expanded_type_text(msg : String) -> String {
  let marker = "(expands to `"
  let end_marker = "`), but found type"
  let start = match msg.find(marker) {
    Some(i) => i + marker.length()
    None => return ""
  }
  let end = match msg.find(end_marker) {
    Some(j) => j
    None => return ""
  }
  if end < start {
    return ""
  }
  let sb = StringBuilder()
  let mut idx = 0
  for ch in msg {
    if idx >= start && idx < end {
      sb.write_char(ch)
    }
    idx += 1
  }
  sb.to_string()
}

///|
test "M2A review R3: B6 fail-closed tuple compatibility (1021/1022/1024 + step limit) and N2 UTF-8 256-byte cap" {
  // B6: 1021, 1022, and 1024 element tuple comparisons NEVER fail-open
  let mk_tuple_ty = fn(n : Int32, last_ty : String) -> String {
    let sb = StringBuilder()
    sb.write_char('{')
    for i in 0..<n {
      if i > 0 {
        sb.write_string(", ")
      }
      if i + 1 == n {
        sb.write_string(last_ty)
      } else {
        sb.write_string("int")
      }
    }
    sb.write_char('}')
    sb.to_string()
  }
  for n in [1021, 1022, 1024] {
    let t_int = mk_tuple_ty(n, "int")
    let t_txt = mk_tuple_ty(n, "text")
    let ok_src = "type A = \{t_int}\ntype B = \{t_int}\ntype F = func A -> int\nlet f = g <F> -> 1\nlet h = x <B> -> 1\nfrom t | select { z = f h }"
    let _ = assert_ok_resolve(ok_src)
    let bad_src = "type A = \{t_int}\ntype B = \{t_txt}\ntype F = func A -> int\nlet f = g <F> -> 1\nlet h = x <B> -> 1\nfrom t | select { z = f h }"
    let _ = assert_err_resolve(bad_src, InvalidArgument)
  }

  // B6: Exhausting max_expansion_steps during structural compatibility MUST fail-closed with ExpansionStepsExceeded
  let t400_int = mk_tuple_ty(400, "int")
  let t400_txt = mk_tuple_ty(400, "text")
  let tight_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 900,
  }
  // Control: Pass 2 definition resolution fits well under 900 steps without calling `f h`
  let ctrl_src = "type A = \{t400_int}\ntype B = \{t400_txt}\ntype F = func A -> int\nlet f = g <F> -> 1\nlet h = x <B> -> 1\nfrom t | select { z = 1 }"
  guard @semantic.resolve_with_limits(ctrl_src, tight_limits) is Ok(_) else {
    fail(
      "expected control without structural compatibility check to fit within 900 steps",
    )
  }
  let over_src = "type A = \{t400_int}\ntype B = \{t400_txt}\ntype F = func A -> int\nlet f = g <F> -> 1\nlet h = x <B> -> 1\nfrom t | select { z = f h }"
  guard @semantic.resolve_with_limits(over_src, tight_limits) is Err(step_err) else {
    fail("expected ExpansionStepsExceeded, must never fail-open")
  }
  assert_eq(step_err.code, ExpansionStepsExceeded)

  // N2: CJK multi-byte field names (3 UTF-8 bytes per CJK char) strictly stay <= 256 UTF-8 bytes
  let cjk_sb = StringBuilder()
  cjk_sb.write_char('{')
  for i in 0..<20 {
    if i > 0 {
      cjk_sb.write_string(", ")
    }
    cjk_sb.write_string("中文字段名_\{i} = int")
  }
  cjk_sb.write_char('}')
  let cjk_err = assert_err_resolve(
    "type CjkRow = \{cjk_sb.to_string()}\nlet f = x <CjkRow> -> 1\nfrom t | select { z = f 123 }",
    InvalidArgument,
  )
  let cjk_expanded = extract_expanded_type_text(cjk_err.message)
  assert_true(!cjk_expanded.is_empty())
  assert_true(cjk_expanded.has_suffix("..."))
  assert_true(test_utf8_byte_len(cjk_expanded) <= 256)

  // N2: CJK field names crossing the 256 UTF-8 byte boundary (80..=86 CJK chars => 248..=266 UTF-8 bytes)
  for cjk_len in 80..<=86 {
    let name_sb = StringBuilder()
    for _ in 0..<cjk_len {
      name_sb.write_char('中')
    }
    let ty_str = "{\{name_sb.to_string()} = int}"
    let b_err = assert_err_resolve(
      "type CjkBound = \{ty_str}\nlet f = x <CjkBound> -> 1\nfrom t | select { z = f 123 }",
      InvalidArgument,
    )
    let b_exp = extract_expanded_type_text(b_err.message)
    assert_true(test_utf8_byte_len(b_exp) <= 256)
  }

  // N2: Exact 256-byte boundary and surrounding lengths (252..=260 bytes) never exceed 256 UTF-8 bytes
  for field_len in 240..<=255 {
    let name_sb = StringBuilder()
    for _ in 0..<field_len {
      name_sb.write_char('a')
    }
    let ty_str = "{\{name_sb.to_string()} = int}"
    let b_err = assert_err_resolve(
      "type Bound = \{ty_str}\nlet f = x <Bound> -> 1\nfrom t | select { z = f 123 }",
      InvalidArgument,
    )
    let b_exp = extract_expanded_type_text(b_err.message)
    let bytes = test_utf8_byte_len(b_exp)
    assert_true(bytes <= 256)
    if test_utf8_byte_len(ty_str) == 256 {
      assert_eq(bytes, 256)
      assert_false(b_exp.contains("..."))
    } else if test_utf8_byte_len(ty_str) > 256 {
      assert_true(b_exp.has_suffix("..."))
    }
  }
}

///|
test "M2C: partial application, HOF signatures, return-type propagation, strict_return_types, strict_duplicate_aliases, from rel, std.math, and std.read_*" {
  // 1. Scalar partial application chains, named defaults, and non-recursive nested calls `inc (inc id)`
  let q_inc = assert_ok_resolve(
    "let add = a b -> a + b\nlet inc = add 1\nfrom t | select { a = inc id, b = inc (inc id) }",
  )
  guard q_inc.relation.kind is Pipeline(trs_inc) else {
    fail("expected Pipeline")
  }
  assert_true(trs_inc.length() >= 3)

  let _ = assert_ok_resolve(
    "let mul_add = a b c -> a * b + c\nlet f = mul_add 2\nlet g = f 3\nfrom t | select { a = g id, b = (id | f 3) }",
  )
  let _ = assert_ok_resolve(
    "let f = a b:10 c -> a + b + c\nlet g = f 1 b:2\nfrom t | select { a = g id }",
  )
  let _ = assert_ok_resolve(
    "let f = a:1 b:2 c -> a + b + c\nlet g = f b:20\nfrom t | select { a = g id }",
  )
  let _ = assert_ok_resolve(
    "let f = a:1 b:2 -> a + b\nlet g = f a:10\nfrom t | select { a = g }",
  )
  // Re-binding an already-bound named parameter in a partial application must fail (`UnknownNamedArg`, matching prqlc 0.13.14)
  let _ = assert_err_resolve(
    "let f = a:1 b -> a + b\nlet g = f a:2\nfrom t | select { a = g a:3 id }",
    UnknownNamedArg,
  )
  // True recursion through partial application must still trigger `RecursionDetected`
  let _ = assert_err_resolve(
    "let f = a b -> f a b\nlet g = f 1\nfrom t | select { a = g id }",
    RecursionDetected,
  )
  // Builtin and transform partial application + preserving 1-arg `math.round` shorthand
  let _ = assert_ok_resolve(
    "let abs_fn = math.abs\nlet round2 = math.round 2\nlet top3 = take 3\nlet pos = filter amount > 0\nfrom t | pos | top3 | select { a = abs_fn amount, b = round2 amount, c = math.round amount }",
  )
  // HOF with partially applied argument & full signature formatting on mismatch
  let _ = assert_ok_resolve(
    "let add = a <int> b <int> -> <int> (a + b)\nlet apply = g <func int -> int> x -> g x\nfrom t | select { a = apply (add 1) id }",
  )
  let hof_err = assert_err_resolve(
    "let add = a <int> b <int> -> <text> (a + b)\nlet apply = g <func int -> int> x -> g x\nfrom t | select { a = apply (add 1) id }",
    InvalidArgument,
  )
  assert_true(hof_err.message.contains("func int -> text"))
  // Saturated return-type propagation (`g (f id)` matches prqlc 0.13.14)
  let ret_prop_err = assert_err_resolve(
    "let f = x <int> -> <int> \"abc\"\nlet g = y <text> -> y\nfrom t | select { a = g (f id) }",
    InvalidArgument,
  )
  assert_true(
    ret_prop_err.message.contains("expected type `text`, but found type `int`"),
  )
  // Direct call `f id` succeeds by default (Decision 1A), fails under `strict_return_types: true`
  let _ = assert_ok_resolve(
    "let f = x <int> -> <int> \"abc\"\nfrom t | select { a = f id }",
  )
  guard @semantic.resolve_with_options(
      "let f = x <int> -> <int> \"abc\"\nfrom t | select { a = f id }",
      {
        ..@semantic.ResolveOptions::default(),
        policy: {
          ..@semantic.SemanticPolicy::default(),
          strict_return_types: true,
        },
      },
    )
    is Err(strict_ret_err) else {
    fail("expected strict_return_types to reject static body mismatch")
  }
  assert_eq(strict_ret_err.code, InvalidArgument)
  assert_true(strict_ret_err.message.contains("return value"))
  // Relation-function `strict_return_types` check
  guard @semantic.resolve_with_options(
      "let bad_rel = rel -> <int> (from rel | take 1)\nfrom t | bad_rel | select { id }",
      {
        ..@semantic.ResolveOptions::default(),
        policy: {
          ..@semantic.SemanticPolicy::default(),
          strict_return_types: true,
        },
      },
    )
    is Err(strict_rel_err) else {
    fail("expected strict_return_types to reject <int> on relation function")
  }
  assert_eq(strict_rel_err.code, InvalidArgument)

  // 2. `from rel` and `from x = rel` inside piped functions (Codex A2)
  let _ = assert_ok_resolve(
    "let top_n = n rel -> (from rel | take n)\nlet top3 = top_n 3\nfrom t | top3 | select { id }",
  )
  let _ = assert_ok_resolve(
    "let top_n = n rel -> (from x = rel | take n | select { x.id })\nlet top3 = top_n 3\nfrom t | top3",
  )
  let _ = assert_ok_resolve(
    "let id_rel = rel -> from rel\nfrom t | id_rel | select { id }",
  )
  // Post-join narrowed relation can be re-aliased cleanly, whereas multi-open-wildcard join rejects re-aliasing
  let _ = assert_ok_resolve(
    "let wrap = rel -> (from x = rel | select { x.id, x.name })\nfrom e=employees | join d=departments (==dept_id) | select { e.id, d.name } | wrap",
  )
  let _ = assert_err_resolve(
    "let wrap = rel -> (from x = rel | take 1)\nfrom e=employees | join d=departments (==dept_id) | wrap",
    InvalidTransform,
  )

  // 3. Opt-in `strict_duplicate_aliases` policy
  let strict_dup_opts : @semantic.ResolveOptions = {
    ..@semantic.ResolveOptions::default(),
    policy: {
      ..@semantic.SemanticPolicy::default(),
      strict_duplicate_aliases: true,
    },
  }
  for
    dup_src in [
      "from t | select { z = id, z = amount }", "from t | select { id, id }", "from t | select { id = amount, id }",
      "from t | derive { x = 1, x = 2 } | select { x }", "from t | aggregate { s = sum a, s = sum b }",
    ] {
    guard @semantic.resolve_with_options(dup_src, strict_dup_opts) is Err(e) else {
      fail("expected strict_duplicate_aliases rejection for \{dup_src}")
    }
    assert_eq(e.code, DuplicateColumn)
  }
  // Sequential `derive` overwrites and distinct table-qualified `select { e.name, d.name }` stay allowed!
  guard @semantic.resolve_with_options(
      "from t | derive { x = 1 } | derive { x = x + 1 } | select { x }", strict_dup_opts,
    )
    is Ok(_) else {
    fail(
      "expected sequential derive overwrite to succeed under strict_duplicate_aliases",
    )
  }
  guard @semantic.resolve_with_options(
      "from e=employees | join d=departments (==dept_id) | select { e.name, d.name }",
      strict_dup_opts,
    )
    is Ok(_) else {
    fail(
      "expected distinct qualified join columns to succeed under strict_duplicate_aliases",
    )
  }

  // 4. `std.math.pi` 0-arg identifier resolution & type inference + new `std.math.*`
  let _ = assert_ok_resolve(
    "import std.math.pi\nfrom t | select { a = math.pi, b = std.math.pi, c = pi, d = math.cos x, e = math.log 2 x }",
  )
  let _ = assert_ok_resolve(
    "let f = v <float> -> v\nfrom t | select { p = f math.pi }",
  )
  let _ = assert_err_resolve(
    "let f = v <int> -> v\nfrom t | select { p = f math.pi }",
    InvalidArgument,
  )

  // 5. `std.read_csv`, `std.read_parquet`, `std.read_json` (both `from (...)` and piped, plus strict arg/option checks)
  for
    ok_read in [
      "from (read_csv \"a.csv\") | select { id }", "\"a.csv\" | read_csv | select { id }",
      "from (read_json \"a.json\") | select { id }", "\"a.json\" | read_json | select { id }",
      "from (read_parquet \"a.parquet\" binary_as_string:true file_row_number:false hive_partitioning:null union_by_name:true) | select { id }",
      "\"a.parquet\" | read_parquet hive_partitioning:true | select { id }",
    ] {
    let _ = assert_ok_resolve(ok_read)
  }
  let _ = assert_err_resolve(
    "from (read_csv \"\") | select { id }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from (read_csv 123) | select { id }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from (read_csv \"a.csv\" unknown:true) | select { id }",
    UnknownNamedArg,
  )
  let _ = assert_err_resolve(
    "from (read_parquet \"a.parquet\" bad_opt:true) | select { id }",
    UnknownNamedArg,
  )
  let _ = assert_err_resolve(
    "from (read_parquet \"a.parquet\" union_by_name:1) | select { id }",
    InvalidArgument,
  )
  let _ = assert_err_resolve(
    "from (read_parquet \"a.parquet\" union_by_name:true union_by_name:false) | select { id }",
    DuplicateNamedArg,
  )
  let _ = assert_err_resolve("from t | read_csv \"a.csv\"", InvalidTransform)

  // 6. Codex Stage 2 B4 & S1: 1-arg scalar shorthands (`math.round`, `lag`, `lead`) vs HOF partial application,
  //    plus tight-budget & cyclic-var error propagation in `infer_static_expr_type`.
  let _ = assert_ok_resolve(
    "from t | select { a = math.round id, b = lag id, c = lead id }",
  )
  let _ = assert_ok_resolve(
    "let f = x <int> -> x\nfrom t | sort id | select { a = f (math.round id), b = f (lag id), c = f (lead id), d = f (id | math.round), e = f (id | lag) }",
  )
  let _ = assert_ok_resolve(
    "let apply = g <func> x -> g x\nlet round2 = math.round 2\nlet lag1 = lag 1\nfrom t | sort id | select { a = apply (math.round 2) id, b = apply round2 id, c = apply (lag 1) id, d = apply lag1 id }",
  )
  let _ = assert_ok_resolve(
    "type RoundFn = func int -> float\ntype LagFn = func array -> int\nlet use_r = g <RoundFn> x -> g x\nlet use_l = g <LagFn> x -> g x\nfrom t | sort id | select { a = use_r (math.round 2) id, b = use_l (lag 1) id }",
  )
  let _ = assert_err_resolve(
    "type BadFn = func text -> int\nlet use_bad = g <BadFn> x -> g x\nfrom t | sort id | select { a = use_bad (lag 1) id }",
    InvalidArgument,
  )
  let strict_ret_opts : @semantic.ResolveOptions = {
    ..@semantic.ResolveOptions::default(),
    policy: {
      ..@semantic.SemanticPolicy::default(),
      strict_return_types: true,
    },
  }
  guard @semantic.resolve_with_options(
      "let r_int = x -> <int> (math.round x)\nlet r_fn = x -> <func> (math.round 2)\nfrom t | select { a = r_int id, b = (r_fn 0) id }",
      strict_ret_opts,
    )
    is Ok(_) else {
    fail(
      "expected 1-arg scalar shorthand and HOF partial return to succeed under strict_return_types",
    )
  }
  // S1: Tight-budget HOF & lazy unused cyclic arg must propagate RecursionDetected / ExpansionStepsExceeded
  let _ = assert_err_resolve(
    "let cyc = cyc\nlet ignore = g <func> -> 1\nfrom t | select { a = ignore (cyc 1) }",
    RecursionDetected,
  )
  let tight_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 4,
  }
  let tight_src =
    #|let f1 = x -> x
    #|let f2 = f1
    #|let f3 = f2
    #|let f4 = f3
    #|let f5 = f4
    #|let ignore = g <func> -> 1
    #|from t | select { a = ignore (f5 1) }
  guard @semantic.resolve_with_limits(tight_src, tight_limits) is Err(tight_err) else {
    fail("expected tight budget error in unused HOF static check")
  }
  assert_eq(tight_err.code, ExpansionStepsExceeded)
}

///|
test "Batch 1: read_* error preservation, hand-built AST depth guard, and SemanticError::render bounds" {
  // D5: `read_csv`, `read_parquet`, `read_json` must preserve RecursionDetected & ExpansionStepsExceeded
  for fn_name in ["read_csv", "read_parquet", "read_json"] {
    let _ = assert_err_resolve(
      "let p = p\nfrom (\{fn_name} p)\nselect { id }",
      RecursionDetected,
    )
    let _ = assert_err_resolve(
      "let a = b\nlet b = a\nfrom (\{fn_name} a)\nselect { id }",
      RecursionDetected,
    )
    let tight : @rq.CompileLimits = {
      ..@rq.CompileLimits::default(),
      max_expansion_steps: 3,
    }
    let step_src = "let p1 = \"a.csv\"\nlet p2 = p1\nlet p3 = p2\nlet p4 = p3\nlet p5 = p4\nfrom (\{fn_name} p5)\nselect { id }"
    guard @semantic.resolve_with_limits(step_src, tight) is Err(step_err) else {
      fail("expected ExpansionStepsExceeded for " + fn_name)
    }
    assert_eq(step_err.code, ExpansionStepsExceeded)

    // Non-constant argument still reports InvalidArgument with reader-specific message
    let bad_err = assert_err_resolve(
      "from (\{fn_name} 123)\nselect { id }",
      InvalidArgument,
    )
    assert_true(bad_err.message.contains(fn_name))
  }
  // `read_parquet` cyclic bool option also preserves RecursionDetected
  let _ = assert_err_resolve(
    "let b = b\nfrom (read_parquet \"a.parquet\" union_by_name:b)\nselect { id }",
    RecursionDetected,
  )

  // D11: Hand-constructed super-deep `@syntax.Program` bypassing parser is rejected safely
  let z = @syntax.Span::empty(0)
  let mut deep_expr : @syntax.Expr = { kind: Literal(Int("1")), span: z, }
  for _ in 0..<200 {
    deep_expr = {
      kind: Binary(Add, deep_expr, { kind: Literal(Int("1")), span: z, }),
      span: z,
    }
  }
  let deep_prog : @syntax.Program = {
    stmts: [{ kind: Query(deep_expr), annotations: [], span: z, }],
    comments: [],
    span: z,
  }
  guard @semantic.resolve_program(deep_prog) is Err(ast_err) else {
    fail("expected resolve_program to reject hand-built deep AST")
  }
  assert_eq(ast_err.code, SyntaxError)
  assert_true(ast_err.message.contains("depth"))

  // D10: SemanticError::render clamps negative, reversed, out-of-bounds, CJK, and empty-source spans
  let edge_spans : Array[@syntax.Span] = [
    @syntax.Span::new(-10, -5),
    @syntax.Span::new(20, 5),
    @syntax.Span::new(9999, 10050),
    @syntax.Span::new(0, 0),
  ]
  for sp in edge_spans {
    let e = @semantic.SemanticError::new(InvalidArgument, "edge", sp)
    let r_empty = e.render("")
    assert_true(r_empty.contains("--> line 1, column 1"))
    let r_cjk = e.render("from 表 | select { 列 }")
    assert_true(r_cjk.contains("error[invalid_argument]: edge"))
    assert_true(r_cjk.contains("^"))
  }

  // B1: Deep scalar let expansion chains (300 & 1,000) fail cleanly with ExpansionStepsExceeded (never stack overflow)
  for count in [300, 1000] {
    let sb = StringBuilder()
    sb.write_string("let x0 = 1\n")
    for i in 1..<count {
      sb.write_string("let x\{i} = x\{i - 1} + 1\n")
    }
    sb.write_string("from t\nselect { x\{count - 1} }")
    guard @semantic.resolve(sb.to_string()) is Err(err) else {
      fail("expected ExpansionStepsExceeded for \{count}-deep let chain")
    }
    assert_eq(err.code, ExpansionStepsExceeded)
  }

  // B1: 1,000-level pure forward type alias chain resolves iteratively in O(1) stack depth
  let sb_ty = StringBuilder()
  for i in 0..<1000 {
    if i == 999 {
      sb_ty.write_string("type t\{i} = int\n")
    } else {
      sb_ty.write_string("type t\{i} = t\{i + 1}\n")
    }
  }
  sb_ty.write_string("let f = x <t0> -> x + 1\nfrom t\nselect { y = f 1 }")
  guard @semantic.resolve(sb_ty.to_string()) is Ok(_) else {
    fail(
      "expected 1,000-level forward type alias chain to resolve cleanly without stack overflow",
    )
  }

  // B1: Deeply nested compound type expansion hits structured ExpansionStepsExceeded
  let sb_cty = StringBuilder()
  for i in 0..<200 {
    if i == 199 {
      sb_cty.write_string("type c\{i} = int\n")
    } else {
      sb_cty.write_string("type c\{i} = [c\{i + 1}]\n")
    }
  }
  sb_cty.write_string("from t\nselect { id }")
  guard @semantic.resolve(sb_cty.to_string()) is Err(cty_err) else {
    fail(
      "expected ExpansionStepsExceeded for 200-deep compound array type chain",
    )
  }
  assert_eq(cty_err.code, ExpansionStepsExceeded)

  // B1: Deep read_csv path alias chain resolves iteratively in O(1) stack depth
  let sb_read = StringBuilder()
  sb_read.write_string("let p0 = \"data.csv\"\n")
  for i in 1..<400 {
    sb_read.write_string("let p\{i} = p\{i - 1}\n")
  }
  sb_read.write_string("from (read_csv p399)\nselect { id }")
  guard @semantic.resolve(sb_read.to_string()) is Ok(_) else {
    fail("expected 400-level read_csv path alias chain to resolve iteratively")
  }

  // B1: Deep scalar expansion into rank & typed function inference fails cleanly (no stack overflow)
  let sb_rank = StringBuilder()
  sb_rank.write_string("let x0 = 1\n")
  for i in 1..<300 {
    sb_rank.write_string("let x\{i} = x\{i - 1} + 1\n")
  }
  sb_rank.write_string(
    "let check_int = v <int> -> v\nfrom t\nselect { a = rank (check_int x299) }",
  )
  guard @semantic.resolve(sb_rank.to_string()) is Err(rk_err) else {
    fail(
      "expected ExpansionStepsExceeded for 300-deep scalar chain into typed fn + rank",
    )
  }
  assert_eq(rk_err.code, ExpansionStepsExceeded)

  // R2-B2: Pure scalar `let` alias chains of 300 and 1000 hops pass typed function inference & lowering iteratively
  for chain_len in [300, 1000] {
    let sb_pure = StringBuilder()
    sb_pure.write_string("let x0 = 1\n")
    for i in 1..<chain_len {
      sb_pure.write_string("let x\{i} = x\{i - 1}\n")
    }
    sb_pure.write_string(
      "let id = v <int> -> v\nfrom [{k = 1}]\nselect { a = id x\{chain_len - 1} }",
    )
    let pq = match @semantic.resolve(sb_pure.to_string()) {
      Ok(v) => v
      Err(e) =>
        fail(
          "expected \{chain_len}-level pure let chain into typed fn to succeed, got: \{e.message}",
        )
    }
    assert_eq(pq.relation.columns.length(), 1)
  }

  // R2-B2 (proactive): Deep tuple `let` alias chain passes structural tuple type validation iteratively
  let sb_tup = StringBuilder()
  sb_tup.write_string("type R = {a = int}\nlet r0 = {a = 1}\n")
  for i in 1..<400 {
    sb_tup.write_string("let r\{i} = r\{i - 1}\n")
  }
  sb_tup.write_string(
    "let take_r = r <R> -> 1\nfrom [{k = 1}]\nselect { z = take_r r399 }",
  )
  guard @semantic.resolve(sb_tup.to_string()) is Ok(_) else {
    fail(
      "expected 400-level tuple alias chain to pass structural validation iteratively",
    )
  }

  // R2-B1: `this.*` / `that.*` inside a scalar `let` alias ALWAYS binds to relation scope,
  // never `module this` / `module that`, while normal module-qualified aliases still resolve lexically.
  let this_shadow_src =
    #|module this { let v = 7 }
    #|let a = this.v
    #|from [{v = 2}]
    #|select { x = a, y = this.v }
  let this_shadow_q = match @semantic.resolve(this_shadow_src) {
    Ok(v) => v
    Err(e) => fail("unexpected error on module this shadow test: \{e.message}")
  }
  // Both `x` and `y` must reference the same table column `v` (not literal 7).
  let mut col_x_origin : @rq.ColumnOrigin? = None
  let mut col_y_origin : @rq.ColumnOrigin? = None
  for col in this_shadow_q.columns {
    if col.name == Some("x") {
      col_x_origin = Some(col.origin)
    } else if col.name == Some("y") {
      col_y_origin = Some(col.origin)
    }
  }
  guard col_x_origin is Some(Computed(ex, _)) && ex.kind is ColumnRef(x_ref) else {
    fail(
      "expected `x = a` to resolve to relation column `v`, not module literal 7",
    )
  }
  guard col_y_origin is Some(Computed(ey, _)) && ey.kind is ColumnRef(y_ref) else {
    fail("expected `y = this.v` to resolve to relation column `v`")
  }
  assert_eq(x_ref, y_ref)

  // `that.*` inside JOIN via scalar alias must also bind to right-side relation column, not `module that`
  let that_shadow_src =
    #|module that { let k = 99 }
    #|let rhs_k = that.k
    #|from l=[{k = 1, a = 10}]
    #|join r=[{k = 1, b = 20}] (this.k == rhs_k)
    #|select { l.a, r.b }
  let that_shadow_q = match @semantic.resolve(that_shadow_src) {
    Ok(v) => v
    Err(e) =>
      fail("unexpected error on module that JOIN shadow test: \{e.message}")
  }
  // Verify the join condition compares two ColumnRefs (not ColumnRef == Literal(99))
  guard that_shadow_q.relation.kind is Pipeline(trs) else {
    fail("expected Pipeline for JOIN test")
  }
  let mut checked_join = false
  for tr in trs {
    if tr is Join(_, _, cond, _) {
      guard cond.kind is Binary(Eq, lhs, rhs) &&
        lhs.kind is ColumnRef(_) &&
        rhs.kind is ColumnRef(_) else {
        fail(
          "expected JOIN condition `this.k == rhs_k` to compare two ColumnRefs",
        )
      }
      checked_join = true
    }
  }
  assert_true(checked_join)

  // Normal module-qualified alias chain still resolves lexically (and passes typed fn)
  let mod_alias_src =
    #|module cfg { let base = 42 }
    #|let a = cfg.base
    #|let b = a
    #|let id = v <int> -> v
    #|from [{k = 1}]
    #|select { z = id b }
  let mod_alias_q = match @semantic.resolve(mod_alias_src) {
    Ok(v) => v
    Err(e) =>
      fail("unexpected error on normal module-qualified alias: \{e.message}")
  }
  let mut found_lit_42 = false
  for col in mod_alias_q.columns {
    if col.name == Some("z") &&
      col.origin is Computed(e, _) &&
      e.kind is Literal(Int("42")) {
      found_lit_42 = true
    }
  }
  assert_true(found_lit_42)

  // N2: Exponential shared-DAG hand-constructed AST hits traversal step budget cleanly
  let mut dag : @syntax.Expr = { kind: Literal(Int("1")), span: z, }
  for _ in 0..<25 {
    dag = { kind: Binary(Add, dag, dag), span: z, }
  }
  let dag_prog : @syntax.Program = {
    stmts: [{ kind: Query(dag), annotations: [], span: z, }],
    comments: [],
    span: z,
  }
  guard @semantic.resolve_program(dag_prog) is Err(dag_err) else {
    fail("expected traversal budget error for exponential shared AST DAG")
  }
  assert_eq(dag_err.code, ExpansionStepsExceeded)

  // R2-N1: Wide hand-constructed AST (500,001 flat children) hits on-push traversal budget cleanly
  let leaf_lit : @syntax.Expr = { kind: Literal(Int("1")), span: z, }
  let wide_items : Array[@syntax.Expr] = Array::make(500_001, leaf_lit)
  let wide_prog : @syntax.Program = {
    stmts: [
      {
        kind: Query({ kind: Tuple(wide_items), span: z, }),
        annotations: [],
        span: z,
      },
    ],
    comments: [],
    span: z,
  }
  guard @semantic.resolve_program(wide_prog) is Err(wide_err) else {
    fail("expected on-push traversal budget error for 500,001-wide AST Tuple")
  }
  assert_eq(wide_err.code, ExpansionStepsExceeded)

  // Batch 1 R3-N1: Imported non-Var binding at end of scalar alias chain does NOT double-charge steps
  let imp_alias_src = "import std.math.pi\nlet a = pi\nfrom t | select { a }"
  let lim4 : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 4,
  }
  let lim3 : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 3,
  }
  assert_true(@semantic.resolve_with_limits(imp_alias_src, lim4) is Ok(_))
  guard @semantic.resolve_with_limits(imp_alias_src, lim3) is Err(imp_err) else {
    fail("expected ExpansionStepsExceeded at max_expansion_steps=3")
  }
  assert_eq(imp_err.code, ExpansionStepsExceeded)
}

///|
test "v0.3.1 B-5: closed Single dedup and open All same-source ambiguity fix (default vs strict)" {
  let strict_opts : @semantic.ResolveOptions = {
    ..@semantic.ResolveOptions::default(),
    policy: {
      ..@semantic.SemanticPolicy::default(),
      strict_duplicate_aliases: true,
    },
  }

  // 1. Closed table: symmetric Single(cid) dedup in default mode, DuplicateColumn in strict mode
  let closed_cases : Array[(String, Int32)] = [
    ("from [{ id = 1, x = 2 }] | select { id, * } | filter id > 0", 2),
    ("from t=[{ id = 1, x = 2 }] | select { t.id, t.* } | filter id > 0", 2),
    ("from [{ id = 1, x = 2 }] | select { *, * } | filter id > 0", 2),
    // Computed `id = id + 1` has a distinct cid from table column `id` (matches prqlc 0.13.14)
    ("from [{ id = 1, x = 2 }] | select { id = id + 1, * } | filter id > 0", 3),
  ]
  for pair in closed_cases {
    let (src, expected_cols) = pair
    guard @semantic.resolve(src) is Ok(q) else {
      fail("expected default-mode closed dedup to succeed for: \{src}")
    }
    assert_eq(q.relation.columns.length(), expected_cols)
    guard @semantic.resolve_with_options(src, strict_opts) is Err(err_s) else {
      fail("expected Strict DuplicateColumn for: \{src}")
    }
    assert_eq(err_s.code, DuplicateColumn)
  }

  // 2. Open table: repeated same-source `t.*, t.*` preserves wildcard projection count in default mode,
  //    resolves downstream unqualified & qualified refs without false ambiguity, and rejects in strict mode.
  let open_dup_unqual = "from t | select { t.*, t.* } | filter id > 0"
  guard @semantic.resolve(open_dup_unqual) is Ok(q_open_u) else {
    fail("expected open same-source t.*, t.* | filter id > 0 to succeed")
  }
  assert_eq(q_open_u.relation.columns.length(), 2)
  let open_dup_qual = "from t | select { t.*, t.* } | filter t.id > 0"
  guard @semantic.resolve(open_dup_qual) is Ok(q_open_q) else {
    fail("expected open same-source t.*, t.* | filter t.id > 0 to succeed")
  }
  assert_eq(q_open_q.relation.columns.length(), 2)
  guard @semantic.resolve_with_options(open_dup_unqual, strict_opts)
    is Err(open_strict_err) else {
    fail("expected Strict DuplicateColumn on open t.*, t.*")
  }
  assert_eq(open_strict_err.code, DuplicateColumn)

  // 3. Open table `select { t.id, t.* }` keeps both items without guessing unknown schema collisions
  guard @semantic.resolve("from t | select { t.id, t.* }") is Ok(q_open_id) else {
    fail("expected open select { t.id, t.* } to succeed")
  }
  assert_eq(q_open_id.relation.columns.length(), 2)

  // 4. Distinct table references (`a.*, b.*`) MUST STILL report AmbiguousColumn
  guard @semantic.resolve(
      "from a=t | join b=u (==id) | select { a.*, b.* } | filter id > 0",
    )
    is Err(amb_err) else {
    fail("expected AmbiguousColumn for distinct table refs a.*, b.*")
  }
  assert_eq(amb_err.code, AmbiguousColumn)
}

///|
test "v0.3.1 M-1: iterative tail-chain unwinding vs real recursion depth and Int64::MIN boundary" {
  // 1a. 350-var transform `let p_i = p_{i-1}` tail chain succeeds without hitting eval depth limit
  let sb = StringBuilder()
  sb.write_string("let p0 = (filter x > 0)\n")
  for i in 1..<=350 {
    sb.write_string("let p\{i} = p\{i - 1}\n")
  }
  sb.write_string("from t | p350 | select { id }\n")
  let tail_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 20_000,
  }
  guard @semantic.resolve_with_limits(sb.to_string(), tail_limits) is Ok(q_tail) else {
    fail("expected 350-var transform let tail chain to resolve cleanly")
  }
  assert_eq(q_tail.relation.columns.length(), 1)

  // 1b. 350-var callable `let f_i = f_{i-1}` tail chain succeeds without hitting eval depth limit
  let sb_fn = StringBuilder()
  sb_fn.write_string("let f0 = x -> x + 1\n")
  for i in 1..<=350 {
    sb_fn.write_string("let f\{i} = f\{i - 1}\n")
  }
  sb_fn.write_string("from t | select { y = f350 x }\n")
  guard @semantic.resolve_with_limits(sb_fn.to_string(), tail_limits)
    is Ok(q_fn) else {
    fail("expected 350-var callable let tail chain to resolve cleanly")
  }
  assert_eq(q_fn.relation.columns.length(), 1)

  // 2. 300-deep real Pipeline recursion (built as shallow decls/nested pipeline) hits eval depth cleanly
  //    without being blocked by default parse depth (128).
  let z = @syntax.Span::empty(0)
  let base_call : @syntax.Expr = {
    kind: FuncCall(
      { kind: Ident(["from"]), span: z, },
      [{ kind: Ident(["t"]), span: z, }],
      [],
    ),
    span: z,
  }
  let filter_stage : @syntax.Expr = {
    kind: FuncCall(
      { kind: Ident(["filter"]), span: z, },
      [{ kind: Literal(Bool(true)), span: z, }],
      [],
    ),
    span: z,
  }
  let mut deep_pipe : @syntax.Expr = base_call
  for _ in 0..<300 {
    deep_pipe = { kind: Pipeline([deep_pipe, filter_stage]), span: z, }
  }
  let deep_prog : @syntax.Program = {
    stmts: [{ kind: Query(deep_pipe), annotations: [], span: z, }],
    comments: [],
    span: z,
  }
  let deep_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    parse: { ..@syntax.ParseLimits::default(), max_parse_depth: 512, },
    max_expansion_steps: 50_000,
  }
  let deep_opts : @semantic.ResolveOptions = {
    ..@semantic.ResolveOptions::default(),
    limits: deep_limits,
  }
  guard @semantic.resolve_program_with_options(deep_prog, deep_opts)
    is Err(depth_err) else {
    fail(
      "expected ExpansionStepsExceeded on 300-deep nested Pipeline recursion",
    )
  }
  assert_eq(depth_err.code, ExpansionStepsExceeded)

  // 3. Parameter capture (curried closure) & cycle rejection & clean recovery after error
  let cap_src =
    #|let add2 = a b -> a + b
    #|let make_add = x -> (add2 x)
    #|from t | select { v = (make_add 40) 2 }
  assert_true(@semantic.resolve(cap_src) is Ok(_))
  guard @semantic.resolve("let a = b\nlet b = a\nfrom a") is Err(cyc_err) else {
    fail("expected cycle error on mutual let")
  }
  assert_eq(cyc_err.code, RecursionDetected)
  assert_true(@semantic.resolve("from t | select { id }") is Ok(_))

  // 4. Negative take / rolling window / window frame rejections remain intact (including Int64::MIN)
  guard @semantic.resolve("from t | take (-9223372036854775808)") is Err(_) else {
    fail("expected negative Int64::MIN take to be rejected")
  }
  guard @semantic.resolve("from t | window rolling:-1 (derive { s = sum x })")
    is Err(_) else {
    fail("expected negative rolling window to be rejected")
  }
}
