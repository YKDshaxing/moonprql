///|
fn resolve_and_analyze(source : String) -> @lineage.QueryLineage raise {
  match @semantic.resolve(source) {
    Ok(q) => @lineage.analyze(q)
    Err(e) => fail("unexpected semantic error: \{e.message}")
  }
}

///|
fn source_names(refs : Array[@lineage.SourceRef]) -> Array[String] {
  let out : Array[String] = []
  for r in refs {
    out.push("\{r.qualified_name()}:\{r.role.as_str()}")
  }
  out
}

///|
fn tag_names(tags : Array[@lineage.TransformTag]) -> Array[String] {
  let out : Array[String] = []
  for t in tags {
    out.push(t.as_str())
  }
  out
}

///|
test "open group key selected through a let retains the input column lineage" {
  let lin = resolve_and_analyze(
    "let q = (from t | group a (derive {a='changed'}))\nfrom q | select {a}",
  )
  guard lin.column_by_name("a") is Some(col) else { fail("missing a") }
  assert_eq(source_names(col.sources), ["t.a:direct"])
  assert_false(col.is_incomplete)
}

///|
test "basic projection, pure rename vs derived, chained overwrite, and params" {
  let src =
    #|prql target:sql.postgres
    #|from db.employees
    #|derive { bonus = salary * $rate }
    #|derive { bonus = bonus + 100 }
    #|select { id, emp_name = name, bonus, total = salary + bonus }
  let lin = resolve_and_analyze(src)
  assert_eq(lin.target, Some("sql.postgres"))
  assert_false(lin.is_incomplete)
  assert_false(lin.has_opaque_predicate)
  assert_eq(lin.source_tables.length(), 1)
  assert_eq(lin.source_tables[0].kind, ExternTable)
  assert_eq(lin.source_tables[0].path, ["db", "employees"])

  // `id`: direct pass-through, no transforms
  guard lin.column_by_name("id") is Some(col_id) else { fail("missing id") }
  assert_eq(source_names(col_id.sources), ["db.employees.id:direct"])
  assert_eq(tag_names(col_id.transforms), [])
  assert_eq(col_id.params, [])

  // `emp_name = name`: pure rename pass-through (no spurious `derived` or `renamed`)
  guard lin.column_by_name("emp_name") is Some(col_name) else {
    fail("missing emp_name")
  }
  assert_eq(source_names(col_name.sources), ["db.employees.name:direct"])
  assert_eq(tag_names(col_name.transforms), [])

  // `bonus`: chained overwrite deduplicates `derived` and tracks `$rate`
  guard lin.column_by_name("bonus") is Some(col_bonus) else {
    fail("missing bonus")
  }
  assert_eq(source_names(col_bonus.sources), ["db.employees.salary:direct"])
  assert_eq(tag_names(col_bonus.transforms), ["derived"])
  assert_eq(col_bonus.params, ["rate"])

  // `total = salary + bonus`: deduplicates `salary` on the same `TableRef`
  guard lin.column_by_name("total") is Some(col_total) else {
    fail("missing total")
  }
  assert_eq(source_names(col_total.sources), ["db.employees.salary:direct"])
  assert_eq(tag_names(col_total.transforms), ["derived"])
  assert_eq(col_total.params, ["rate"])
}

///|
test "lock-in 1: shared CTE self-join preserves distinct entering edges and aliases" {
  let src =
    #|let staff = (
    #|  from employees
    #|  select { id, name, mgr_id }
    #|)
    #|from a = staff
    #|join b = staff (a.mgr_id == b.id)
    #|select { emp = a.name, mgr = b.name, pair = f"{a.name}->{b.name}" }
  let lin = resolve_and_analyze(src)
  assert_false(lin.is_incomplete)

  guard lin.column_by_name("emp") is Some(col_emp) else { fail("missing emp") }
  guard lin.column_by_name("mgr") is Some(col_mgr) else { fail("missing mgr") }
  guard lin.column_by_name("pair") is Some(col_pair) else {
    fail("missing pair")
  }
  assert_eq(source_names(col_emp.sources), ["employees.name:direct"])
  assert_eq(tag_names(col_emp.transforms), ["joined"])
  assert_eq(source_names(col_mgr.sources), ["employees.name:direct"])
  assert_eq(tag_names(col_mgr.transforms), ["joined"])
  assert_eq(source_names(col_pair.sources), ["employees.name:direct"])
  assert_eq(tag_names(col_pair.transforms), ["derived", "joined"])

  // Verify the shared CTE column node for `staff.name` has TWO distinct incoming
  // edges with different `via_table_ref_id` and `via_table_alias` (`a` vs `b`).
  let mut saw_via_a : Int32? = None
  let mut saw_via_b : Int32? = None
  let mut shared_target_a : Int32? = None
  let mut shared_target_b : Int32? = None
  for edge in lin.edges {
    match (edge.via_table_alias, edge.via_table_ref_id) {
      (Some("a"), Some(tref_id)) => {
        let target_node = lin.nodes[edge.to_node]
        if target_node.kind == Column && target_node.name == Some("name") {
          saw_via_a = Some(tref_id)
          shared_target_a = Some(edge.to_node)
        }
      }
      (Some("b"), Some(tref_id)) => {
        let target_node = lin.nodes[edge.to_node]
        if target_node.kind == Column && target_node.name == Some("name") {
          saw_via_b = Some(tref_id)
          shared_target_b = Some(edge.to_node)
        }
      }
      _ => ()
    }
  }
  guard (saw_via_a, saw_via_b) is (Some(tid_a), Some(tid_b)) else {
    fail("expected distinct CTE entering edges for aliases `a` and `b`")
  }
  assert_true(tid_a != tid_b)
  assert_eq(shared_target_a, shared_target_b)

  // Predicate sources include `employees.mgr_id` and `employees.id`
  assert_eq(source_names(lin.predicate_sources), [
    "employees.mgr_id:predicate", "employees.id:predicate",
  ])

  // Direct external-table self-join keeps distinct `table_ref_id`s on leaf `SourceRef`s
  let direct_self =
    #|from e1 = employees
    #|join e2 = employees (e1.mgr_id == e2.id)
    #|select { pair = f"{e1.name}->{e2.name}" }
  let lin2 = resolve_and_analyze(direct_self)
  guard lin2.column_by_name("pair") is Some(p2) else { fail("missing pair") }
  assert_eq(p2.sources.length(), 2)
  assert_true(p2.sources[0].table_ref_id != p2.sources[1].table_ref_id)
  assert_eq(p2.sources[0].table_alias, Some("e1"))
  assert_eq(p2.sources[1].table_alias, Some("e2"))
}

///|
test "lock-in 2: remove/intersect trace left values only and all match keys in predicates; append traces both" {
  // 2a. Two-column `remove` followed by single-column `select { id }`
  let rem_src =
    #|from (from left_tbl | select { id, status })
    #|remove (from right_tbl | select { id, status })
    #|select { id }
  let rem_lin = resolve_and_analyze(rem_src)
  assert_false(rem_lin.is_incomplete)
  guard rem_lin.column_by_name("id") is Some(rem_id) else { fail("missing id") }
  assert_eq(source_names(rem_id.sources), ["left_tbl.id:direct"])
  assert_eq(tag_names(rem_id.transforms), ["set_op"])
  assert_eq(source_names(rem_lin.predicate_sources), [
    "left_tbl.id:predicate", "right_tbl.id:predicate", "left_tbl.status:predicate",
    "right_tbl.status:predicate",
  ])

  // 2b. Two-column `intersect` followed by single-column `select { id }`
  let int_src =
    #|from (from left_tbl | select { id, status })
    #|intersect (from right_tbl | select { id, status })
    #|select { id }
  let int_lin = resolve_and_analyze(int_src)
  guard int_lin.column_by_name("id") is Some(int_id) else { fail("missing id") }
  assert_eq(source_names(int_id.sources), ["left_tbl.id:direct"])
  assert_eq(tag_names(int_id.transforms), ["set_op"])
  assert_eq(source_names(int_lin.predicate_sources), [
    "left_tbl.id:predicate", "right_tbl.id:predicate", "left_tbl.status:predicate",
    "right_tbl.status:predicate",
  ])

  // 2c. `append` traces both arms as Direct value sources
  let app_src =
    #|from (from left_tbl | select { id, status })
    #|append (from right_tbl | select { id, status })
    #|select { id }
  let app_lin = resolve_and_analyze(app_src)
  guard app_lin.column_by_name("id") is Some(app_id) else { fail("missing id") }
  assert_eq(source_names(app_id.sources), [
    "left_tbl.id:direct", "right_tbl.id:direct",
  ])
  assert_eq(tag_names(app_id.transforms), ["set_op"])
  assert_eq(app_lin.predicate_sources, [])

  // 2d. `(A join B) append C`: graph edges isolate `Joined` to A's branch only
  let branch_src =
    #|from a
    #|join b (==id)
    #|select { x = a.val }
    #|append (from c | select { x = val })
  let branch_lin = resolve_and_analyze(branch_src)
  guard branch_lin.column_by_name("x") is Some(col_x) else { fail("missing x") }
  assert_eq(source_names(col_x.sources), ["a.val:direct", "c.val:direct"])
  assert_eq(tag_names(col_x.transforms), ["joined", "set_op"])
  // Verify on the graph that the `SetOp` -> right (`c`) branch does NOT carry `Joined`,
  // while the `SetOp` -> left (`a`) branch path DOES carry `Joined`.
  let mut right_branch_has_joined = false
  let mut left_branch_has_joined = false
  for edge in branch_lin.edges {
    let target = branch_lin.nodes[edge.to_node]
    if target.kind == Column && target.name == Some("val") {
      match target.table_id {
        Some(tid) =>
          match
            branch_lin.source_tables
            .iter()
            .find_first(fn(t) { t.table_id == Some(tid) }) {
            Some(st) if st.path == ["a"] =>
              if edge.transforms.contains(Joined) {
                left_branch_has_joined = true
              }
            Some(st) if st.path == ["c"] =>
              if edge.transforms.contains(Joined) {
                right_branch_has_joined = true
              }
            _ => ()
          }
        None => ()
      }
    }
  }
  assert_true(left_branch_has_joined)
  assert_false(right_branch_has_joined)

  // 2e. Closed left `append` open wildcard right: right stays `b.*` (never fabricated `b.id`)
  let mixed_app =
    #|from (from a | select { id, amt })
    #|append b
  let mixed_lin = resolve_and_analyze(mixed_app)
  guard mixed_lin.column_by_name("id") is Some(mid) else { fail("missing id") }
  assert_eq(source_names(mid.sources), ["a.id:direct", "b.*:direct"])
  assert_false(mid.sources[0].is_wildcard)
  assert_true(mid.sources[1].is_wildcard)
}

///|
test "lock-in 3: recursive loop closed cross-column, open initial + closed step, LoopWildcard backfill, and CTE loop" {
  // 3a. Closed cross-column recursion (`a = n + a`)
  let closed_loop =
    #|from [{n = 1, a = 10}]
    #|loop (
    #|  filter n < 5
    #|  select { n = n + 1, a = n + a }
    #|)
  let l1 = resolve_and_analyze(closed_loop)
  assert_false(l1.is_incomplete)
  guard l1.column_by_name("n") is Some(col_n) else { fail("missing n") }
  guard l1.column_by_name("a") is Some(col_a) else { fail("missing a") }
  assert_eq(source_names(col_n.sources), ["<inline>.n:direct"])
  assert_eq(tag_names(col_n.transforms), ["derived", "looped"])
  assert_eq(source_names(col_a.sources), [
    "<inline>.a:direct", "<inline>.n:direct",
  ])
  assert_eq(tag_names(col_a.transforms), ["derived", "looped"])
  assert_eq(source_names(l1.predicate_sources), ["<inline>.n:predicate"])

  // 3b. Open initial + closed cross-column step (`from nodes | loop (select { n = n + 1, a = n + a })`)
  let open_loop =
    #|from nodes
    #|loop (
    #|  filter n < 5
    #|  select { n = n + 1, a = n + a }
    #|)
  let l2 = resolve_and_analyze(open_loop)
  assert_false(l2.is_incomplete)
  guard l2.column_by_name("a") is Some(col_a2) else { fail("missing a") }
  // Initial positional wildcard arm stays `nodes.*`; step references recover `nodes.n` and `nodes.a`.
  assert_eq(source_names(col_a2.sources), [
    "nodes.*:direct", "nodes.n:direct", "nodes.a:direct",
  ])
  assert_eq(tag_names(col_a2.transforms), ["derived", "looped"])

  // 3c. `LoopWildcard` backfill regression (`semantic_test.mbt:1086`)
  let wf_loop =
    #|from nodes
    #|loop (filter id < 10)
    #|derive { node_id = id }
    #|join d = departments (this.dept_id == d.id)
    #|select { node_id, d.name }
  let l3 = resolve_and_analyze(wf_loop)
  assert_false(l3.is_incomplete)
  guard l3.column_by_name("node_id") is Some(nid) else {
    fail("missing node_id")
  }
  guard l3.column_by_name("name") is Some(dname) else { fail("missing name") }
  assert_eq(source_names(nid.sources), ["nodes.id:direct"])
  assert_eq(tag_names(nid.transforms), ["joined", "looped"])
  assert_eq(source_names(dname.sources), ["departments.name:direct"])
  assert_eq(tag_names(dname.transforms), ["joined"])
  assert_eq(source_names(l3.predicate_sources), [
    "nodes.dept_id:predicate", "departments.id:predicate", "nodes.id:predicate",
  ])

  // 3d. Loop wrapped in a CTE with outer wildcard materialization
  let cte_loop =
    #|let tree = (
    #|  from nodes
    #|  loop (filter id < 10)
    #|)
    #|from tree
    #|select { id }
  let l4 = resolve_and_analyze(cte_loop)
  assert_false(l4.is_incomplete)
  guard l4.column_by_name("id") is Some(tid) else { fail("missing id") }
  assert_eq(source_names(tid.sources), ["nodes.id:direct"])
  assert_eq(tag_names(tid.transforms), ["looped"])
}

///|
test "lock-in 4: constants before vs after join and right-side subquery constant across LEFT JOIN" {
  // 4a. Constant created AFTER join -> `Derived` ONLY (not `Joined`)
  let after_join =
    #|from a
    #|join b (==id)
    #|select { one = 1 }
  let l1 = resolve_and_analyze(after_join)
  guard l1.column_by_name("one") is Some(c1) else { fail("missing one") }
  assert_eq(c1.sources, [])
  assert_eq(tag_names(c1.transforms), ["derived"])
  assert_eq(source_names(l1.predicate_sources), [
    "a.id:predicate", "b.id:predicate",
  ])

  // 4b. Constant created BEFORE join -> crosses join -> `[Derived, Joined]`
  let before_join =
    #|from a
    #|derive { one = 1 }
    #|join side:right b (==id)
    #|select { one }
  let l2 = resolve_and_analyze(before_join)
  guard l2.column_by_name("one") is Some(c2) else { fail("missing one") }
  assert_eq(c2.sources, [])
  assert_eq(tag_names(c2.transforms), ["derived", "joined"])

  // 4c. Constant created in RIGHT subquery of LEFT JOIN (can become NULL) -> `[Derived, Joined]`
  let right_const =
    #|let r = (from b | select { id, one = 1 })
    #|from a
    #|join side:left r (==id)
    #|select { r.one }
  let l3 = resolve_and_analyze(right_const)
  guard l3.column_by_name("one") is Some(c3) else { fail("missing one") }
  assert_eq(c3.sources, [])
  assert_eq(tag_names(c3.transforms), ["derived", "joined"])
}

///|
test "duplicate names, anonymous columns, multi-layer CTE wildcard drilling, and column_by_name uniqueness" {
  // Duplicate output names (`e.name`, `d.name`) through CTE preserve positional alignment
  let dup_src =
    #|let j = (
    #|  from e = employees
    #|  join d = departments (e.dept_id == d.id)
    #|  select { e.name, d.name }
    #|)
    #|from j
  let lin = resolve_and_analyze(dup_src)
  assert_false(lin.is_incomplete)
  assert_eq(lin.columns.length(), 2)
  assert_eq(lin.column_by_name("name"), None)
  assert_eq(lin.columns_by_name("name").length(), 2)
  guard lin.column_at(0) is Some(c0) else { fail("missing col 0") }
  guard lin.column_at(1) is Some(c1) else { fail("missing col 1") }
  assert_eq(source_names(c0.sources), ["employees.name:direct"])
  assert_eq(tag_names(c0.transforms), ["joined"])
  assert_eq(source_names(c1.sources), ["departments.name:direct"])
  assert_eq(tag_names(c1.transforms), ["joined"])

  // Anonymous columns (`Single(None)`) preserved positionally through CTE
  let anon_src =
    #|let t = (
    #|  from employees
    #|  select { salary + 1, bonus + 2 }
    #|)
    #|from t
  let alin = resolve_and_analyze(anon_src)
  assert_false(alin.is_incomplete)
  assert_eq(alin.columns.length(), 2)
  assert_eq(alin.columns[0].name, None)
  assert_eq(alin.columns[1].name, None)
  assert_eq(source_names(alin.columns[0].sources), ["employees.salary:direct"])
  assert_eq(source_names(alin.columns[1].sources), ["employees.bonus:direct"])

  // Multi-layer CTE wildcard drilling recovers exact leaf column name
  let drill_src =
    #|let a = (from db.employees | filter active)
    #|let b = (from a | derive { bonus = salary * 0.1 })
    #|from b
    #|select { id, bonus }
  let dlin = resolve_and_analyze(drill_src)
  assert_false(dlin.is_incomplete)
  guard dlin.column_by_name("id") is Some(did) else { fail("missing id") }
  guard dlin.column_by_name("bonus") is Some(dbonus) else {
    fail("missing bonus")
  }
  assert_eq(source_names(did.sources), ["db.employees.id:direct"])
  assert_eq(tag_names(did.transforms), [])
  assert_eq(source_names(dbonus.sources), ["db.employees.salary:direct"])
  assert_eq(tag_names(dbonus.transforms), ["derived"])
  assert_eq(source_names(dlin.predicate_sources), [
    "db.employees.active:predicate",
  ])
}

///|
test "rank column arguments track the rowset and actual window keys" {
  let lin = resolve_and_analyze(
    "from employees | group dept (sort id | derive { r = rank (salary + 1), d = rank_dense (s\"tick()\") }) | select { r, d }",
  )
  for name in ["r", "d"] {
    guard lin.column_by_name(name) is Some(column) else {
      fail("missing rank column \{name}")
    }
    assert_eq(source_names(column.sources), [
      "employees.*:relation_level", "employees.dept:window_context", "employees.id:window_context",
    ])
    assert_eq(tag_names(column.transforms), ["windowed"])
    assert_false(column.is_opaque)
  }
  let unsorted = resolve_and_analyze(
    "from employees | derive { r = rank salary } | select { r }",
  )
  guard unsorted.column_by_name("r") is Some(rank) else { fail("missing r") }
  assert_eq(source_names(rank.sources), ["employees.*:relation_level"])
}

///|
test "aggregates, count this vs count col, windows, and rowset prefix isolation" {
  // Aggregates + group keys + `count this` vs `count salary`
  let agg_src =
    #|from employees
    #|group dept (
    #|  aggregate { total = sum salary, cnt = count this, cnt_sal = count salary }
    #|)
  let lin = resolve_and_analyze(agg_src)
  assert_false(lin.is_incomplete)
  guard lin.column_by_name("dept") is Some(c_dept) else { fail("missing dept") }
  guard lin.column_by_name("total") is Some(c_tot) else {
    fail("missing total")
  }
  guard lin.column_by_name("cnt") is Some(c_cnt) else { fail("missing cnt") }
  guard lin.column_by_name("cnt_sal") is Some(c_cs) else {
    fail("missing cnt_sal")
  }
  assert_eq(source_names(c_dept.sources), ["employees.dept:direct"])
  assert_eq(tag_names(c_dept.transforms), [])
  assert_eq(source_names(c_tot.sources), ["employees.salary:direct"])
  assert_eq(tag_names(c_tot.transforms), ["aggregated"])
  assert_eq(source_names(c_cnt.sources), ["employees.*:relation_level"])
  assert_eq(tag_names(c_cnt.transforms), ["aggregated"])
  assert_eq(source_names(c_cs.sources), ["employees.salary:direct"])
  assert_eq(tag_names(c_cs.transforms), ["aggregated"])
  assert_eq(source_names(lin.predicate_sources), ["employees.dept:predicate"])

  // `from a | append b | aggregate { n = count this }` captures BOTH branches
  let app_cnt =
    #|from a
    #|append b
    #|aggregate { n = count this }
  let aclin = resolve_and_analyze(app_cnt)
  guard aclin.column_by_name("n") is Some(c_n) else { fail("missing n") }
  assert_eq(source_names(c_n.sources), [
    "a.*:relation_level", "b.*:relation_level",
  ])
  assert_eq(tag_names(c_n.transforms), ["aggregated", "set_op"])

  // Earlier `row_number this` BEFORE a later `join b` only depends on `a.*`, NOT future `b.*`
  let pre_win =
    #|from a
    #|derive { rn = row_number this }
    #|join b (==id)
    #|select { rn }
  let pwlin = resolve_and_analyze(pre_win)
  guard pwlin.column_by_name("rn") is Some(c_rn) else { fail("missing rn") }
  assert_eq(source_names(c_rn.sources), ["a.*:relation_level"])
  assert_eq(tag_names(c_rn.transforms), ["windowed", "joined"])

  // Window with partition + sort + compound hoisted window expression (`salary - lag 1 salary`)
  let win_src =
    #|from employees
    #|group dept (
    #|  sort {-salary}
    #|  window rows:-2..0 (
    #|    derive {
    #|      rn = row_number this,
    #|      delta = salary - (lag 1 salary),
    #|      rolling = sum salary,
    #|    }
    #|  )
    #|)
    #|select { name, rn, delta, rolling }
  let wlin = resolve_and_analyze(win_src)
  assert_false(wlin.is_incomplete)
  guard wlin.column_by_name("rn") is Some(w_rn) else { fail("missing rn") }
  guard wlin.column_by_name("delta") is Some(w_delta) else {
    fail("missing delta")
  }
  guard wlin.column_by_name("rolling") is Some(w_roll) else {
    fail("missing rolling")
  }
  assert_eq(source_names(w_rn.sources), [
    "employees.*:relation_level", "employees.dept:window_context", "employees.salary:window_context",
  ])
  assert_eq(tag_names(w_rn.transforms), ["windowed"])
  // `delta` references `salary` as both Direct and WindowContext: summary promotes to Direct,
  // while graph preserves both Direct and WindowContext edges!
  assert_eq(source_names(w_delta.sources), [
    "employees.salary:direct", "employees.dept:window_context",
  ])
  assert_eq(tag_names(w_delta.transforms), ["derived", "windowed"])
  let mut saw_direct_sal_edge = false
  let mut saw_win_sal_edge = false
  for edge in wlin.edges {
    let target = wlin.nodes[edge.to_node]
    if target.kind == Column && target.name == Some("salary") {
      if edge.role == Direct {
        saw_direct_sal_edge = true
      }
      if edge.role == WindowContext {
        saw_win_sal_edge = true
      }
    }
  }
  assert_true(saw_direct_sal_edge)
  assert_true(saw_win_sal_edge)
  assert_eq(source_names(w_roll.sources), [
    "employees.salary:direct", "employees.dept:window_context",
  ])
  assert_eq(tag_names(w_roll.transforms), ["windowed"])
}

///|
test "inline literal cell isolation, scalar/relation s-strings, and opaque predicates" {
  // Inline table: only selected column `x`'s cells contribute params/opacity (not `y`'s `s"NOW()"`)
  let lit_src =
    #|from [{x = $p, y = 1}, {x = $q, y = s"NOW()"}]
    #|select { x }
  let llin = resolve_and_analyze(lit_src)
  assert_false(llin.is_incomplete)
  guard llin.column_by_name("x") is Some(cx) else { fail("missing x") }
  assert_eq(source_names(cx.sources), ["<inline>.x:direct"])
  assert_eq(cx.params, ["p", "q"])
  assert_false(cx.is_opaque)
  assert_eq(tag_names(cx.transforms), [])

  // Selecting `y` picks up the cell's `s"NOW()"` opacity without leaking `x`'s params
  let lit_y =
    #|from [{x = $p, y = 1}, {x = $q, y = s"NOW()"}]
    #|select { y }
  let lylin = resolve_and_analyze(lit_y)
  guard lylin.column_by_name("y") is Some(cy) else { fail("missing y") }
  assert_eq(source_names(cy.sources), ["<inline>.y:direct"])
  assert_eq(cy.params, [])
  assert_true(cy.is_opaque)
  assert_eq(tag_names(cy.transforms), ["s_string_opaque"])

  // Scalar s-string preserves interpolated columns + marks opaque; `filter s"..."` sets `has_opaque_predicate`
  let s_src =
    #|from employees
    #|filter s"active = 1 AND region = {$reg}"
    #|derive { raw = s"COALESCE({salary}, {bonus}, 0)" }
    #|select { raw }
  let slin = resolve_and_analyze(s_src)
  guard slin.column_by_name("raw") is Some(craw) else { fail("missing raw") }
  assert_eq(source_names(craw.sources), [
    "employees.salary:direct", "employees.bonus:direct",
  ])
  assert_true(craw.is_opaque)
  assert_eq(tag_names(craw.transforms), ["derived", "s_string_opaque"])
  assert_true(slin.has_opaque_predicate)
  assert_eq(slin.predicate_params, ["reg"])

  // Relation s-string with interpolated `$k`
  let rel_s =
    #|from s"SELECT id, amt FROM raw_orders WHERE tenant = {$k}"
    #|select { id }
  let rslin = resolve_and_analyze(rel_s)
  guard rslin.column_by_name("id") is Some(cid) else { fail("missing id") }
  assert_eq(source_names(cid.sources), ["<s_string>.id:direct"])
  assert_eq(cid.params, ["k"])
  assert_true(cid.is_opaque)
  assert_eq(tag_names(cid.transforms), ["s_string_opaque"])
}

///|
test "deterministic full JSON golden snapshot across all targets (non-ASCII, escapes, nulls, duplicates)" {
  let src = "prql target:sql.sqlite\nfrom e = `员工表`\njoin d = `部门表` (e.dept_id == d.id)\nfilter e.note == \"a\\nb\\tc\\\"\\\\\\u{0001}\"\nselect { e.`姓名`, d.`姓名`, e.salary + $bonus }"
  let lin = resolve_and_analyze(src)
  let actual = lin.to_json()
  let expected = "{\"kind\":\"query_lineage\",\"target\":\"sql.sqlite\",\"source_tables\":[{\"kind\":\"extern_table\",\"table_id\":0,\"path\":[\"员工表\"],\"name\":\"员工表\"},{\"kind\":\"extern_table\",\"table_id\":1,\"path\":[\"部门表\"],\"name\":\"部门表\"}],\"columns\":[{\"index\":0,\"node_id\":0,\"cid\":5,\"name\":\"姓名\",\"is_wildcard\":false,\"sources\":[{\"kind\":\"extern_table\",\"table_id\":0,\"table_ref_id\":0,\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"column\":\"姓名\",\"is_wildcard\":false,\"role\":\"direct\",\"qualified_name\":\"员工表.姓名\"}],\"transforms\":[\"joined\"],\"params\":[],\"is_opaque\":false,\"is_incomplete\":false,\"span\":{\"start\":133,\"end\":143}},{\"index\":1,\"node_id\":2,\"cid\":6,\"name\":\"姓名\",\"is_wildcard\":false,\"sources\":[{\"kind\":\"extern_table\",\"table_id\":1,\"table_ref_id\":1,\"table_path\":[\"部门表\"],\"table_alias\":\"d\",\"column\":\"姓名\",\"is_wildcard\":false,\"role\":\"direct\",\"qualified_name\":\"部门表.姓名\"}],\"transforms\":[\"joined\"],\"params\":[],\"is_opaque\":false,\"is_incomplete\":false,\"span\":{\"start\":145,\"end\":155}},{\"index\":2,\"node_id\":4,\"cid\":8,\"name\":null,\"is_wildcard\":false,\"sources\":[{\"kind\":\"extern_table\",\"table_id\":0,\"table_ref_id\":0,\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"column\":\"salary\",\"is_wildcard\":false,\"role\":\"direct\",\"qualified_name\":\"员工表.salary\"}],\"transforms\":[\"derived\",\"joined\"],\"params\":[\"bonus\"],\"is_opaque\":false,\"is_incomplete\":false,\"span\":{\"start\":157,\"end\":174}}],\"predicate_sources\":[{\"kind\":\"extern_table\",\"table_id\":0,\"table_ref_id\":0,\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"column\":\"dept_id\",\"is_wildcard\":false,\"role\":\"predicate\",\"qualified_name\":\"员工表.dept_id\"},{\"kind\":\"extern_table\",\"table_id\":1,\"table_ref_id\":1,\"table_path\":[\"部门表\"],\"table_alias\":\"d\",\"column\":\"id\",\"is_wildcard\":false,\"role\":\"predicate\",\"qualified_name\":\"部门表.id\"},{\"kind\":\"extern_table\",\"table_id\":0,\"table_ref_id\":0,\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"column\":\"note\",\"is_wildcard\":false,\"role\":\"predicate\",\"qualified_name\":\"员工表.note\"}],\"predicate_params\":[],\"has_opaque_predicate\":false,\"is_incomplete\":false,\"nodes\":[{\"id\":0,\"kind\":\"output_column\",\"output_index\":0,\"cid\":5,\"table_id\":null,\"table_ref_id\":null,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":1,\"kind\":\"column\",\"output_index\":null,\"cid\":5,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":2,\"kind\":\"output_column\",\"output_index\":1,\"cid\":6,\"table_id\":null,\"table_ref_id\":null,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":3,\"kind\":\"column\",\"output_index\":null,\"cid\":6,\"table_id\":1,\"table_ref_id\":1,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":4,\"kind\":\"output_column\",\"output_index\":2,\"cid\":8,\"table_id\":null,\"table_ref_id\":null,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":null,\"is_wildcard\":false},{\"id\":5,\"kind\":\"column\",\"output_index\":null,\"cid\":8,\"table_id\":null,\"table_ref_id\":null,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":null,\"is_wildcard\":false},{\"id\":6,\"kind\":\"column\",\"output_index\":null,\"cid\":7,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"salary\",\"is_wildcard\":false},{\"id\":7,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":\"extern_table\",\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"name\":\"salary\",\"is_wildcard\":false},{\"id\":8,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":1,\"table_ref_id\":1,\"source_kind\":\"extern_table\",\"table_path\":[\"部门表\"],\"table_alias\":\"d\",\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":9,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":\"extern_table\",\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"name\":\"姓名\",\"is_wildcard\":false},{\"id\":10,\"kind\":\"column\",\"output_index\":null,\"cid\":2,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"dept_id\",\"is_wildcard\":false},{\"id\":11,\"kind\":\"column\",\"output_index\":null,\"cid\":3,\"table_id\":1,\"table_ref_id\":1,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"id\",\"is_wildcard\":false},{\"id\":12,\"kind\":\"column\",\"output_index\":null,\"cid\":4,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":null,\"table_path\":[],\"table_alias\":null,\"name\":\"note\",\"is_wildcard\":false},{\"id\":13,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":\"extern_table\",\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"name\":\"note\",\"is_wildcard\":false},{\"id\":14,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":1,\"table_ref_id\":1,\"source_kind\":\"extern_table\",\"table_path\":[\"部门表\"],\"table_alias\":\"d\",\"name\":\"id\",\"is_wildcard\":false},{\"id\":15,\"kind\":\"source_column\",\"output_index\":null,\"cid\":null,\"table_id\":0,\"table_ref_id\":0,\"source_kind\":\"extern_table\",\"table_path\":[\"员工表\"],\"table_alias\":\"e\",\"name\":\"dept_id\",\"is_wildcard\":false}],\"edges\":[{\"from_node\":0,\"to_node\":1,\"role\":\"direct\",\"transforms\":[\"joined\"],\"via_table_ref_id\":null,\"via_table_alias\":null},{\"from_node\":2,\"to_node\":3,\"role\":\"direct\",\"transforms\":[\"joined\"],\"via_table_ref_id\":null,\"via_table_alias\":null},{\"from_node\":4,\"to_node\":5,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":null,\"via_table_alias\":null},{\"from_node\":5,\"to_node\":6,\"role\":\"direct\",\"transforms\":[\"derived\",\"joined\"],\"via_table_ref_id\":null,\"via_table_alias\":null},{\"from_node\":6,\"to_node\":7,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":0,\"via_table_alias\":\"e\"},{\"from_node\":3,\"to_node\":8,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":1,\"via_table_alias\":\"d\"},{\"from_node\":1,\"to_node\":9,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":0,\"via_table_alias\":\"e\"},{\"from_node\":12,\"to_node\":13,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":0,\"via_table_alias\":\"e\"},{\"from_node\":11,\"to_node\":14,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":1,\"via_table_alias\":\"d\"},{\"from_node\":10,\"to_node\":15,\"role\":\"direct\",\"transforms\":[],\"via_table_ref_id\":0,\"via_table_alias\":\"e\"}]}"
  assert_eq(actual, expected)

  // Verify control-character and quote/backslash escaping in JSON strings directly
  let ctrl_src =
    #|from `t"a\b`
    #|select { `c\n\t` }
  let clin = resolve_and_analyze(ctrl_src)
  let cjson = clin.to_json()
  assert_true(cjson.contains("\\\""))
  assert_true(cjson.contains("\\\\"))
}

///|
test "audit regression: Loop step relation-level calls, SetOpWildcard+Join epochs, and open Loop+derive" {
  // 1b-1. `row_number this` inside `loop` step `filter` captures `employees.*:predicate`
  let loop_rn_filter =
    #|from employees
    #|loop (
    #|  filter (row_number this) < 5
    #|  select { id = id + 1 }
    #|)
  let l_rf = resolve_and_analyze(loop_rn_filter)
  assert_false(l_rf.is_incomplete)
  assert_eq(source_names(l_rf.predicate_sources), ["employees.*:predicate"])

  // 1b-2. `join` + `row_number this` inside `loop` step captures BOTH `<inline>.*` and `b.*`
  let loop_join_rn =
    #|from [{n = 1}]
    #|loop (
    #|  filter n < 5
    #|  join b (==n)
    #|  derive { rn = row_number this }
    #|  select { n = rn }
    #|)
  let l_jr = resolve_and_analyze(loop_join_rn)
  assert_false(l_jr.is_incomplete)
  guard l_jr.column_by_name("n") is Some(col_n) else { fail("missing n") }
  assert_eq(source_names(col_n.sources), [
    "<inline>.n:direct", "<inline>.*:relation_level", "b.*:relation_level",
  ])
  assert_eq(tag_names(col_n.transforms), ["windowed", "joined", "looped"])

  // 2a. Open-wildcard `(A join B) append C`: `val` carries `Joined` on `a` branch only
  let open_j_app =
    #|from a
    #|join (from b | select { id }) (==id)
    #|append c
    #|select { val }
  let l_oja = resolve_and_analyze(open_j_app)
  assert_false(l_oja.is_incomplete)
  guard l_oja.column_by_name("val") is Some(v_oja) else { fail("missing val") }
  assert_eq(source_names(v_oja.sources), ["a.val:direct", "c.val:direct"])
  assert_eq(tag_names(v_oja.transforms), ["joined", "set_op"])
  let mut a_has_joined = false
  let mut c_has_joined = false
  for edge in l_oja.edges {
    let target = l_oja.nodes[edge.to_node]
    if target.kind == Column && target.name == Some("val") {
      match target.table_id {
        Some(tid) =>
          match
            l_oja.source_tables
            .iter()
            .find_first(fn(t) { t.table_id == Some(tid) }) {
            Some(st) if st.path == ["a"] =>
              if edge.transforms.contains(Joined) {
                a_has_joined = true
              }
            Some(st) if st.path == ["c"] =>
              if edge.transforms.contains(Joined) {
                c_has_joined = true
              }
            _ => ()
          }
        None => ()
      }
    }
  }
  assert_true(a_has_joined)
  assert_false(c_has_joined)

  // 2b. Open-wildcard `(A append B) join C`: `val` carries `Joined` + `SetOp`
  let open_app_j =
    #|from a
    #|append b
    #|join (from c | select { id }) (==id)
    #|select { val }
  let l_oaj = resolve_and_analyze(open_app_j)
  assert_false(l_oaj.is_incomplete)
  guard l_oaj.column_by_name("val") is Some(v_oaj) else { fail("missing val") }
  assert_eq(source_names(v_oaj.sources), ["a.val:direct", "b.val:direct"])
  assert_eq(tag_names(v_oaj.transforms), ["joined", "set_op"])

  // 2c. Open-wildcard `(A remove B) join C` + post-join `derive`: `v2` carries `Derived`, `Joined`, `SetOp`
  let open_rem_j =
    #|from a
    #|remove b
    #|join (from c | select { id }) (==id)
    #|derive { v2 = val + 1 }
    #|select { v2 }
  let l_orj = resolve_and_analyze(open_rem_j)
  assert_false(l_orj.is_incomplete)
  guard l_orj.column_by_name("v2") is Some(v_orj) else { fail("missing v2") }
  assert_eq(source_names(v_orj.sources), ["a.val:direct"])
  assert_eq(tag_names(v_orj.transforms), ["derived", "joined", "set_op"])

  // 3a. CTE-wrapped open `Loop` with `derive { score = id + 1 }` inside `step`
  let cte_open_loop_derive =
    #|let tree = (
    #|  from nodes
    #|  loop (
    #|    filter id < 5
    #|    derive { score = id + 1 }
    #|  )
    #|)
    #|from tree
    #|select { score }
  let l_cold = resolve_and_analyze(cte_open_loop_derive)
  assert_false(l_cold.is_incomplete)
  guard l_cold.column_by_name("score") is Some(c_sc1) else {
    fail("missing score")
  }
  assert_eq(source_names(c_sc1.sources), [
    "nodes.score:direct", "nodes.id:direct",
  ])
  assert_eq(tag_names(c_sc1.transforms), ["derived", "looped"])

  // 3b. Open initial with shadowed `derive { score = 0 }` updated inside `loop`
  let open_init_derive_loop =
    #|from nodes
    #|derive { score = 0 }
    #|loop (
    #|  filter id < 5
    #|  derive { score = score + id }
    #|)
    #|select { score }
  let l_oidl = resolve_and_analyze(open_init_derive_loop)
  assert_false(l_oidl.is_incomplete)
  guard l_oidl.column_by_name("score") is Some(c_sc2) else {
    fail("missing score")
  }
  assert_eq(source_names(c_sc2.sources), ["nodes.id:direct"])
  assert_eq(tag_names(c_sc2.transforms), ["derived", "looped"])

  // 4. Legitimate sourceless constant loop (`select { k = 1 } | loop (...)`) is NOT falsely marked incomplete
  let const_loop =
    #|from a
    #|select { k = 1 }
    #|loop (
    #|  filter k < 5
    #|  select { k = k + 1 }
    #|)
    #|select { k }
  let l_cl = resolve_and_analyze(const_loop)
  assert_false(l_cl.is_incomplete)
  guard l_cl.column_by_name("k") is Some(c_k) else { fail("missing k") }
  assert_eq(c_k.sources, [])
  assert_eq(tag_names(c_k.transforms), ["derived", "looped"])
}

///|
test "Case E and Case F lineage: demoted duplicate aliases and from_text inline literals" {
  // Case E: `select {z = id, z = salary}` demotes first to `None`; `column_by_name("z")` hits second
  let lin1 = resolve_and_analyze("from employees\nselect {z = id, z = salary}")
  assert_false(lin1.is_incomplete)
  assert_eq(lin1.columns.length(), 2)
  assert_eq(lin1.columns[0].name, None)
  assert_eq(source_names(lin1.columns[0].sources), ["employees.id:direct"])
  guard lin1.column_by_name("z") is Some(cz) else { fail("missing z") }
  assert_eq(cz.index, 1)
  assert_eq(source_names(cz.sources), ["employees.salary:direct"])

  // Case E: direct base column demotion `select {id, id = salary}`
  let lin2 = resolve_and_analyze("from employees\nselect {id, id = salary}")
  assert_false(lin2.is_incomplete)
  assert_eq(lin2.columns.length(), 2)
  assert_eq(lin2.columns[0].name, None)
  assert_eq(source_names(lin2.columns[0].sources), ["employees.id:direct"])
  guard lin2.column_by_name("id") is Some(cid_col) else { fail("missing id") }
  assert_eq(cid_col.index, 1)
  assert_eq(source_names(cid_col.sources), ["employees.salary:direct"])

  // Case E: duplicate aggregate aliases
  let lin3 = resolve_and_analyze(
    "from employees\naggregate {s = sum salary, s = sum bonus}",
  )
  assert_false(lin3.is_incomplete)
  assert_eq(lin3.columns.length(), 2)
  assert_eq(lin3.columns[0].name, None)
  assert_eq(source_names(lin3.columns[0].sources), ["employees.salary:direct"])
  guard lin3.column_by_name("s") is Some(cs) else { fail("missing s") }
  assert_eq(cs.index, 1)
  assert_eq(source_names(cs.sources), ["employees.bonus:direct"])

  // Case F: from_text CSV and 0-row JSON produce complete InlineLiteral lineage
  let lin_csv = resolve_and_analyze(
    "from_text \"a,b\\n1,2\"\nselect {x = a, b}",
  )
  assert_false(lin_csv.is_incomplete)
  assert_eq(lin_csv.columns.length(), 2)
  guard lin_csv.column_by_name("x") is Some(cx) else { fail("missing x") }
  assert_eq(source_names(cx.sources), ["<inline>.a:direct"])
  guard lin_csv.column_by_name("b") is Some(cb) else { fail("missing b") }
  assert_eq(source_names(cb.sources), ["<inline>.b:direct"])

  let lin_empty = resolve_and_analyze(
    "from_text format:json \"{\\\"columns\\\":[\\\"k\\\",\\\"v\\\"],\\\"data\\\":[]}\"",
  )
  assert_false(lin_empty.is_incomplete)
  assert_eq(lin_empty.columns.length(), 2)
  guard lin_empty.column_by_name("k") is Some(ck) else { fail("missing k") }
  assert_eq(source_names(ck.sources), ["<inline>.k:direct"])
}

///|
test "M2A Case C lineage: open-wildcard partitioned take, post-window filter, and group overwrite" {
  // 1. Open-wildcard partitioned take tracks wildcard output + partition/sort predicates
  let lin_ptake = resolve_and_analyze(
    "from sales | group dept (sort {-amount, id} | take 2) | sort id",
  )
  assert_false(lin_ptake.is_incomplete)
  assert_eq(lin_ptake.columns.length(), 1)
  assert_true(lin_ptake.columns[0].is_wildcard)
  assert_eq(source_names(lin_ptake.columns[0].sources), ["sales.*:direct"])
  assert_eq(source_names(lin_ptake.predicate_sources), [
    "sales.dept:predicate", "sales.amount:predicate", "sales.id:predicate",
  ])

  // 2. Open-wildcard post-window filter tracks window column + filter predicate + wildcard
  let lin_win = resolve_and_analyze(
    "from sales | group dept (sort {-amount, id} | derive { r = row_number this }) | filter r <= 2",
  )
  assert_false(lin_win.is_incomplete)
  assert_eq(lin_win.columns.length(), 2)
  assert_true(lin_win.columns[0].is_wildcard)
  guard lin_win.column_by_name("r") is Some(col_r) else { fail("missing r") }
  assert_eq(tag_names(col_r.transforms), ["windowed"])
  assert_eq(source_names(col_r.sources), [
    "sales.*:relation_level", "sales.dept:window_context", "sales.amount:window_context",
    "sales.id:window_context",
  ])
  assert_eq(source_names(lin_win.predicate_sources), [
    "sales.*:predicate", "sales.dept:predicate", "sales.amount:predicate", "sales.id:predicate",
  ])

  // 3. g6 open-wildcard group overwrite tracks overwritten derived col + window col + predicate
  let lin_g6 = resolve_and_analyze(
    "from sales | group dept (sort amount | derive { dept = amount, r = row_number amount }) | filter r == 1 | sort id",
  )
  assert_false(lin_g6.is_incomplete)
  guard lin_g6.column_by_name("r") is Some(g6_r) else { fail("missing r") }
  assert_eq(tag_names(g6_r.transforms), ["windowed"])
  assert_eq(source_names(lin_g6.predicate_sources), [
    "sales.*:predicate", "sales.dept:predicate", "sales.amount:predicate", "sales.id:predicate",
  ])
}

///|
test "Batch 3 detailed lineage D6: validated file sources, credential redaction, and opaque s-string separation" {
  let src =
    #|from (read_csv "https://user:secret@data.example.com/orders.csv?token=tok123&env=prod")
    #|select { id, amount }
  guard @semantic.resolve(src) is Ok(q) else { fail("resolve failed") }
  let base = @lineage.analyze(q)
  let det = @lineage.analyze_detailed(q)
  // Existing QueryLineage is preserved verbatim
  assert_eq(det.lineage, base)
  assert_eq(det.execution_dependencies.length(), 0)
  assert_false(det.has_opaque_execution_dependency)
  assert_eq(det.file_sources.length(), 1)
  let fs = det.file_sources[0]
  assert_eq(fs.reader, "std.read_csv")
  assert_eq(
    fs.path,
    "https://***@data.example.com/orders.csv?token=***&env=prod",
  )
  assert_true(fs.credentials_redacted)
  assert_false(fs.columns_known)
  assert_false(fs.is_opaque)

  // Opt-out redaction keeps raw URI
  let det_raw = @lineage.analyze_detailed_with_options(
    q,
    redact_credentials=false,
  )
  assert_eq(
    det_raw.file_sources[0].path,
    "https://user:secret@data.example.com/orders.csv?token=tok123&env=prod",
  )
  assert_false(det_raw.file_sources[0].credentials_redacted)

  // Deterministic JSON output
  let j1 = det.to_json()
  assert_eq(j1, det.to_json())
  assert_true(j1.contains("\"kind\":\"detailed_lineage\""))
  assert_true(j1.contains("\"credentials_redacted\":true"))
  assert_true(j1.contains("\"columns_known\":false"))
  assert_true(j1.contains("\"is_opaque\":false"))
  assert_false(j1.contains("secret"))
  assert_false(j1.contains("tok123"))

  // Arbitrary raw `s"..."` relation is NOT classified as a FileSourceInfo
  guard @semantic.resolve("from s\"SELECT id FROM raw_t\" | select { id }")
    is Ok(q_raw) else {
    fail("resolve failed")
  }
  let det_s = @lineage.analyze_detailed(q_raw)
  assert_eq(det_s.file_sources.length(), 0)
}

///|
test "Batch 3 detailed lineage D7: live rank/rank_dense nested window execution dependencies" {
  // 1. Live `rank (lag 1 (s"ABS({x})"))` captures execution dependency while keeping base lineage pure
  let live_src =
    #|from t
    #|sort id
    #|derive { r = rank (lag 1 (s"ABS({x})")) }
    #|select { id, r }
  guard @semantic.resolve(live_src) is Ok(q_live) else {
    fail("resolve failed")
  }
  let base_live = @lineage.analyze(q_live)
  let det_live = @lineage.analyze_detailed(q_live)
  assert_eq(det_live.lineage, base_live)
  // Base lineage of `r` must NOT be polluted by `x` or opaque `s"ABS(...)"`
  guard base_live.column_by_name("r") is Some(col_r) else { fail("missing r") }
  assert_false(col_r.is_opaque)
  assert_false(col_r.sources.iter().any(fn(s) { s.column == Some("x") }))
  // Detailed execution dependencies surface the nested window + `t.x` + opaque flag
  assert_eq(det_live.execution_dependencies.length(), 1)
  assert_true(det_live.has_opaque_execution_dependency)
  let dep = det_live.execution_dependencies[0]
  assert_eq(dep.kind, "rank_nested_window")
  assert_eq(dep.operator, "std.rank")
  assert_eq(dep.owner_name, Some("r"))
  assert_true(dep.has_opaque_sstring)
  assert_true(dep.sources.iter().any(fn(s) { s.qualified_name() == "t.x" }))

  // 2. Dropped `rank (lag 1 x)` produces ZERO execution dependencies
  guard @semantic.resolve(
      "from t | sort id | derive { r = rank (lag 1 x) } | select { id }",
    )
    is Ok(q_drop) else {
    fail("resolve failed")
  }
  assert_eq(
    @lineage.analyze_detailed(q_drop).execution_dependencies.length(),
    0,
  )

  // 3. `row_number (lag 1 x)` and scalar `rank (s"ABS({x})")` produce ZERO execution dependencies
  guard @semantic.resolve(
      "from t | sort id | derive { a = row_number (lag 1 x), b = rank (s\"ABS({x})\") } | select { id, a, b }",
    )
    is Ok(q_non_win) else {
    fail("resolve failed")
  }
  assert_eq(
    @lineage.analyze_detailed(q_non_win).execution_dependencies.length(),
    0,
  )

  // 4. `rank_dense (lag 1 (x + $k))` captures `$k` parameter in execution dependency
  guard @semantic.resolve(
      "from t | sort id | derive { d = rank_dense (lag 1 (x + $k)) } | select { id, d }",
    )
    is Ok(q_param) else {
    fail("resolve failed")
  }
  let deps_p = @lineage.inspect_execution_dependencies(q_param)
  assert_eq(deps_p.length(), 1)
  assert_eq(deps_p[0].operator, "std.rank_dense")
  assert_eq(deps_p[0].params, ["k"])
  assert_false(deps_p[0].has_opaque_sstring)

  // 5. Validation-only inner `rank` operand (`rank (rank $unused)` / `rank (rank (s"tick()"))`)
  //    MUST NOT leak `$unused` or `has_opaque_sstring=true` into execution_dependencies!
  guard @semantic.resolve(
      "from t | sort id | derive { r = rank (rank $unused) } | select { r }",
    )
    is Ok(q_rr_p) else {
    fail("resolve failed")
  }
  let det_rr_p = @lineage.analyze_detailed(q_rr_p)
  assert_eq(det_rr_p.execution_dependencies.length(), 1)
  assert_eq(det_rr_p.execution_dependencies[0].params, [])
  assert_false(det_rr_p.execution_dependencies[0].has_opaque_sstring)
  assert_false(det_rr_p.has_opaque_execution_dependency)

  guard @semantic.resolve(
      "from t | sort id | derive { r = rank (rank (s\"tick()\")) } | select { r }",
    )
    is Ok(q_rr_s) else {
    fail("resolve failed")
  }
  let det_rr_s = @lineage.analyze_detailed(q_rr_s)
  assert_eq(det_rr_s.execution_dependencies.length(), 1)
  assert_false(det_rr_s.execution_dependencies[0].has_opaque_sstring)
  assert_false(det_rr_s.has_opaque_execution_dependency)

  // 6. Cross-`let` consistency with SQL inlining (both directions!):
  // 6a. Inlined `let q` with unused `r = rank (lag 1 x)` -> 0 execution deps (matches 0 CTEs)
  guard @semantic.resolve(
      "let q = (from t | sort id | derive { r = rank (lag 1 x) } | select { r, id })\nfrom q | select { id }",
    )
    is Ok(q_a1) else {
    fail("resolve failed")
  }
  assert_eq(@lineage.analyze_detailed(q_a1).execution_dependencies.length(), 0)

  // 6b. Non-inlined `let q` with `r = rank (lag 1 x)` selected inside CTE -> 1 execution dep
  guard @semantic.resolve(
      "let q = (from t | derive { r = rank (lag 1 x) } | select { r, id })\nfrom q | select { id }",
    )
    is Ok(q_a2) else {
    fail("resolve failed")
  }
  assert_eq(@lineage.analyze_detailed(q_a2).execution_dependencies.length(), 1)

  // 6c. Inlined `let q` defining `v = lag 1 x`, main doing live `r = rank v` -> 1 execution dep
  guard @semantic.resolve(
      "let q = (from t | sort id | derive { v = lag 1 x } | select { id, v })\nfrom q | sort id | derive { r = rank v } | select { id, r }",
    )
    is Ok(q_b1) else {
    fail("resolve failed")
  }
  let det_b1 = @lineage.analyze_detailed(q_b1)
  assert_eq(det_b1.execution_dependencies.length(), 1)
  assert_true(
    det_b1.execution_dependencies[0].sources
    .iter()
    .any(fn(s) { s.qualified_name() == "t.x" }),
  )

  // 6d. Materialized `let q` defining `v = lag 1 x`, main doing live `r = rank v` -> 1 execution dep
  guard @semantic.resolve(
      "let q = (from t | derive { v = lag 1 x } | select { id, v })\nfrom q | sort id | derive { r = rank v } | select { id, r }",
    )
    is Ok(q_b2) else {
    fail("resolve failed")
  }
  let det_b2 = @lineage.analyze_detailed(q_b2)
  assert_eq(det_b2.execution_dependencies.length(), 1)
  assert_true(
    det_b2.execution_dependencies[0].sources
    .iter()
    .any(fn(s) { s.qualified_name() == "t.x" }),
  )

  // 7. SetOp (`append`) column mapping propagates window dependencies from BOTH arms
  //    (both cross-`let` and direct same-pipeline `append`)
  let append_cases = [
    "let q = (\n  from a | group g (sort id | derive { v = lag 1 (x + $left) }) | select { id, v }\n  append (from b | group g (sort id | derive { v = lag 1 (y + $right) }) | select { id, v })\n)\nfrom q | sort id | derive { r = rank v } | select { id, r }",
    "from a | group g (sort id | derive { v = lag 1 (x + $left) }) | select { id, v }\nappend (from b | group g (sort id | derive { v = lag 1 (y + $right) }) | select { id, v })\nsort id | derive { r = rank v } | select { id, r }",
  ]
  for append_src in append_cases {
    guard @semantic.resolve(append_src) is Ok(q_app) else {
      fail("append resolve failed")
    }
    let det_app = @lineage.analyze_detailed(q_app)
    assert_eq(det_app.execution_dependencies.length(), 1)
    let dep = det_app.execution_dependencies[0]
    assert_eq(dep.dependency_cids.length(), 2)
    assert_eq(dep.params, ["left", "right"])
    assert_true(dep.sources.iter().any(fn(s) { s.qualified_name() == "a.x" }))
    assert_true(dep.sources.iter().any(fn(s) { s.qualified_name() == "b.y" }))
  }
}

///|
test "v0.3.1 M-3: deep, wide, and shared-DAG hand-built RQ queries degrade safely in lineage and detailed lineage" {
  let z = @syntax.Span::empty(0)
  let base_tbl : @rq.TableDecl = {
    id: 0,
    name: Some("t"),
    relation: { kind: ExternRef(["t"]), columns: [Wildcard], span: z, },
    prefer_cte: false,
  }
  let mk_q = fn(expr : @rq.Expr) -> @rq.Query {
    {
      def: @rq.QueryDef::empty(),
      tables: [base_tbl],
      columns: [
        { id: 0, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
        { id: 1, name: Some("y"), origin: Computed(expr, Derived), span: z, },
      ],
      relation: {
        kind: Pipeline([
          From({
            id: 0,
            source: 0,
            columns: [(Single(Some("x")), 0)],
            name: Some("t"),
          }),
          Compute({
            id: 1,
            expr,
            window: None,
            is_aggregation: false,
            name: Some("y"),
            span: z,
          }),
          Select([1]),
        ]),
        columns: [Single(Some("y"))],
        span: z,
      },
    }
  }

  // 1. Deep (>512) expression
  let mut deep_e : @rq.Expr = { kind: ColumnRef(0), span: z, }
  for _ in 0..<520 {
    deep_e = { kind: Unary(Neg, deep_e), span: z, }
  }
  let q_deep = mk_q(deep_e)
  let lin_deep = @lineage.analyze(q_deep)
  assert_true(lin_deep.is_incomplete)
  let det_deep = @lineage.analyze_detailed(q_deep)
  assert_true(det_deep.lineage.is_incomplete)
  assert_eq(det_deep.file_sources.length(), 0)
  assert_eq(det_deep.execution_dependencies.length(), 0)

  // 2. Shared-DAG exponential expression (2^25 nodes)
  let mut dag_e : @rq.Expr = { kind: ColumnRef(0), span: z, }
  for _ in 0..<25 {
    dag_e = { kind: Binary(Add, dag_e, dag_e), span: z, }
  }
  let q_dag = mk_q(dag_e)
  assert_true(@lineage.analyze(q_dag).is_incomplete)
  let det_dag = @lineage.analyze_detailed(q_dag)
  assert_true(det_dag.lineage.is_incomplete)
  assert_eq(det_dag.file_sources.length(), 0)
  assert_eq(det_dag.execution_dependencies.length(), 0)

  // 3. Wide Select array (500,001 columns)
  let wide_cids : Array[Int32] = Array::make(500_001, 0)
  let q_wide : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: [base_tbl],
    columns: [
      { id: 0, name: Some("x"), origin: TableColumn(0, 0, "x"), span: z, },
    ],
    relation: { kind: Pipeline([Select(wide_cids)]), columns: [], span: z, },
  }
  assert_true(@lineage.analyze(q_wide).is_incomplete)
  let det_wide = @lineage.analyze_detailed(q_wide)
  assert_true(det_wide.lineage.is_incomplete)
  assert_eq(det_wide.file_sources.length(), 0)
  assert_eq(det_wide.execution_dependencies.length(), 0)

  // 4. B-2: 35-level `derive` diamond resolves and runs linearly in detailed lineage
  let sb_der = StringBuilder()
  sb_der.write_string("from t\nderive { d0 = x }\n")
  for i in 1..<=35 {
    sb_der.write_string("derive { d\{i} = d\{i - 1} + d\{i - 1} }\n")
  }
  sb_der.write_string("select { d35 }\n")
  guard @semantic.resolve(sb_der.to_string()) is Ok(der_q) else {
    fail("expected 35-level derive diamond to resolve")
  }
  let der_lin = @lineage.analyze_detailed(der_q)
  assert_false(der_lin.lineage.is_incomplete)
  assert_eq(der_lin.lineage.columns.length(), 1)
  assert_true(
    der_lin.lineage.columns[0].sources
    .iter()
    .any(fn(s) { s.qualified_name() == "t.x" }),
  )

  // 5. Astra Stage 2 R1 Blocking #4a: runtime lineage budget exhaustion clears file_sources & execution_dependencies
  let sb_1100 = StringBuilder()
  sb_1100.write_string("from (read_parquet \"https://h/file\")\n")
  for i in 0..<1100 {
    if i == 0 {
      sb_1100.write_string("derive { x0 = a + 1 }\n")
    } else {
      sb_1100.write_string("derive { x\{i} = x\{i - 1} + 1 }\n")
    }
  }
  let big_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 50_000,
  }
  guard @semantic.resolve_with_limits(sb_1100.to_string(), big_limits)
    is Ok(q_1100) else {
    fail("expected 1100-derive query to resolve")
  }
  let det_1100 = @lineage.analyze_detailed(q_1100)
  assert_true(det_1100.lineage.is_incomplete)
  assert_eq(det_1100.file_sources.length(), 0)
  assert_eq(det_1100.execution_dependencies.length(), 0)
  assert_false(det_1100.has_opaque_execution_dependency)

  // 6. Astra Stage 2 R1 Blocking #4b: structural precheck passes, but inlining budget overflows -> clears detailed deps
  let inl_n : Int32 = 250
  let inl_tables : Array[@rq.TableDecl] = [
    {
      id: 0,
      name: Some("fsrc"),
      relation: {
        kind: SString([
          Expr(
            {
              kind: BuiltinCall("std.read_parquet", [
                { kind: Literal(String("https://h/f.parquet")), span: z, },
              ]),
              span: z,
            },
            None,
          ),
        ]),
        columns: [Wildcard],
        span: z,
      },
      prefer_cte: false,
    },
  ]
  let inl_cols : Array[@rq.ColumnMeta] = [
    { id: 0, name: None, origin: TableWildcard(0, 0), span: z, },
  ]
  let pad_filter : @rq.Transform = Filter({
    kind: Literal(Bool(true)),
    span: z,
  })
  for i in 1..<=inl_n {
    let wc_cid = i * 2
    let s_cid = i * 2 + 1
    inl_cols.push({
      id: wc_cid,
      name: None,
      origin: TableWildcard(i - 1, i),
      span: z,
    })
    inl_cols.push({
      id: s_cid,
      name: Some("k"),
      origin: TableColumn(i - 1, i, "k"),
      span: z,
    })
    let trs : Array[@rq.Transform] = [
      From({
        id: i,
        source: i - 1,
        columns: if i == 1 {
          [(Wildcard, wc_cid)]
        } else {
          [(Wildcard, wc_cid), (Single(Some("k")), s_cid)]
        },
        name: None,
      }),
    ]
    for _ in 0..<25 {
      trs.push(pad_filter)
    }
    trs.push(Select([wc_cid, s_cid]))
    inl_tables.push({
      id: i,
      name: Some("m_\{i}"),
      relation: {
        kind: Pipeline(trs),
        columns: [Wildcard, Single(Some("k"))],
        span: z,
      },
      prefer_cte: false,
    })
  }
  let top_w = (inl_n + 1) * 2
  let top_k = top_w + 1
  inl_cols.push({
    id: top_w,
    name: None,
    origin: TableWildcard(inl_n, inl_n + 1),
    span: z,
  })
  inl_cols.push({
    id: top_k,
    name: Some("k"),
    origin: TableColumn(inl_n, inl_n + 1, "k"),
    span: z,
  })
  let inl_q : @rq.Query = {
    def: @rq.QueryDef::empty(),
    tables: inl_tables,
    columns: inl_cols,
    relation: {
      kind: Pipeline([
        From({
          id: inl_n + 1,
          source: inl_n,
          columns: [(Wildcard, top_w), (Single(Some("k")), top_k)],
          name: None,
        }),
        Select([top_k]),
      ]),
      columns: [Single(Some("k"))],
      span: z,
    },
  }
  let det_inl = @lineage.analyze_detailed(inl_q)
  assert_true(det_inl.lineage.is_incomplete)
  assert_eq(det_inl.file_sources.length(), 0)
  assert_eq(det_inl.execution_dependencies.length(), 0)

  // 7. Astra Stage 2 R2 Blocking #4: 100-table open wildcard chain with 105 filters per table
  //    must NOT falsely trigger inlining overflow and MUST preserve the read_parquet file source!
  let sb_open = StringBuilder()
  sb_open.write_string(
    "let a0 = (from (read_parquet \"https://h/file\") | derive { k = x + 1 })\n",
  )
  for i in 0..<100 {
    sb_open.write_string("let a\{i + 1} = (from a\{i} ")
    for _ in 0..<105 {
      sb_open.write_string("| filter true ")
    }
    sb_open.write_string("| select {*})\n")
  }
  sb_open.write_string("from a100\n")
  let open_limits : @rq.CompileLimits = {
    ..@rq.CompileLimits::default(),
    max_expansion_steps: 100_000,
  }
  guard @semantic.resolve_with_limits(sb_open.to_string(), open_limits)
    is Ok(q_open) else {
    fail("expected 100-table open wildcard chain to resolve")
  }
  let det_open = @lineage.analyze_detailed(q_open)
  assert_false(det_open.lineage.is_incomplete)
  assert_eq(det_open.file_sources.length(), 1)
  assert_eq(det_open.file_sources[0].reader, "std.read_parquet")
  assert_eq(det_open.file_sources[0].path, "https://h/file")
  assert_eq(det_open.execution_dependencies.length(), 0)
}
