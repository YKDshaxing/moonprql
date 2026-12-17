///|
/// Pre-materialized right-hand table target for a `Join` inside a recursive `loop` step
/// (emitted before the recursive CTE so topological CTE order and `max_cte_count` stay exact).
priv enum PreMatLoopJoin {
  Extern(Array[String], @syntax.Span)
  Cte(String, MaterializedTable, @rq.TableDecl)
}

///|
/// Check whether `expr` directly or transitively (through `stage.stage_computes`) references
/// any `cid` present in `target_cids` (cycle-safe, monotonic visited set).
fn expr_uses_any_cid_transitively(
  stage : StageState,
  expr : @rq.Expr,
  target_cids : Map[Int32, Bool],
  visited : Map[Int32, Bool],
) -> Bool {
  if target_cids.is_empty() {
    return false
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    if target_cids.contains(cid) {
      return true
    }
    if !visited.contains(cid) {
      match stage.stage_computes.get(cid) {
        Some(comp) => {
          visited.set(cid, true)
          if expr_uses_any_cid_transitively(
              stage,
              comp.expr,
              target_cids,
              visited,
            ) {
            return true
          }
        }
        None => ()
      }
    }
  }
  false
}

///|
/// Validate that `cid` is visible after any intermediate `Select` in a `loop` step.
fn Planner::check_loop_step_cid_visible(
  self : Planner,
  stage : StageState,
  cid : Int32,
  visible_cids : Map[Int32, Bool]?,
  visible_wc_trefs : Map[Int32, Bool]?,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  match visible_cids {
    None => Ok(())
    Some(vcids) => {
      if vcids.contains(cid) {
        return Ok(())
      }
      match visible_wc_trefs {
        Some(vwc) =>
          match self.query.column_meta(cid) {
            Some(meta) =>
              match meta.origin {
                TableColumn(_, tid, _) => {
                  let rtid = resolve_inlined_tref_id(
                    tid,
                    stage.inlined_tref_map,
                  )
                  if vwc.contains(rtid) {
                    return Ok(())
                  }
                }
                _ => ()
              }
            None => ()
          }
        None => ()
      }
      Err(
        SqlError::new(
          InvalidIr,
          "column id \{cid} is not in scope after intermediate `Select` in `loop` step",
          span,
        ),
      )
    }
  }
}

///|
/// Validate that every direct `ColumnRef` in `expr` is visible after any intermediate `Select`
/// in a `loop` step.
fn Planner::check_loop_step_expr_visible(
  self : Planner,
  stage : StageState,
  expr : @rq.Expr,
  visible_cids : Map[Int32, Bool]?,
  visible_wc_trefs : Map[Int32, Bool]?,
  span : @syntax.Span,
) -> Result[Unit, SqlError] {
  if visible_cids is None {
    return Ok(())
  }
  let refs : Array[Int32] = []
  let seen : Map[Int32, Bool] = Map([])
  collect_expr_cids(expr, refs, seen)
  for cid in refs {
    match
      self.check_loop_step_cid_visible(
        stage, cid, visible_cids, visible_wc_trefs, span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  Ok(())
}

///|
/// Check whether two `TableRef.columns` arrays are identical element-for-element.
fn tref_columns_equal(
  a : Array[(@rq.RelationColumn, Int32)],
  b : Array[(@rq.RelationColumn, Int32)],
) -> Bool {
  if a.length() != b.length() {
    return false
  }
  for i in 0..<a.length() {
    let (rc1, id1) = a[i]
    let (rc2, id2) = b[i]
    if rc1 != rc2 || id1 != id2 {
      return false
    }
  }
  true
}

///|
/// Plan and materialize a recursive `RelationKind::Loop(initial_tref, self_ref, step)` into
/// a `WITH RECURSIVE` CTE (emitting any required precursor initial CTEs and `step` `Join`
/// helper CTEs strictly before the recursive CTE).
fn Planner::materialize_loop_table_decl(
  self : Planner,
  enclosing_decl_id : Int32?,
  loop_rel_cols : Array[@rq.RelationColumn],
  initial_tref : @rq.TableRef,
  self_ref : @rq.TableRef,
  step : Array[@rq.Transform],
  span : @syntax.Span,
) -> Result[MaterializedTable, SqlError] {
  // 0. Check dialect support for recursive CTEs (`loop`).
  if !dialect_supports_recursive_cte(self.dialect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "recursive `loop` is not supported in `\{self.dialect.as_str()}`",
        span,
        hint="use a dialect with verified recursive CTE support such as `sql.postgres`, `sql.duckdb`, `sql.sqlite`, or `sql.snowflake`",
      ),
    )
  }
  // 1. Fail-fast structural validation of `step`, `self_ref`, and `initial_tref`.
  if step.length() < 2 {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must start with `From` and end with `Select`",
        span,
      ),
    )
  }
  guard step[0] is From(step_from_tref) else {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must start with `From` referencing the recursive table",
        span,
      ),
    )
  }
  let last_idx = step.length() - 1
  guard step[last_idx] is Select(step_select_cids) else {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` step pipeline must end with `Select`",
        span,
      ),
    )
  }
  match enclosing_decl_id {
    Some(tid) =>
      if self_ref.source != tid ||
        step_from_tref.source != tid ||
        step_from_tref.id != self_ref.id ||
        !tref_columns_equal(step_from_tref.columns, self_ref.columns) {
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step `From` does not match enclosing recursive `self_ref`",
            span,
          ),
        )
      }
    None =>
      if step_from_tref.id != self_ref.id ||
        step_from_tref.source != self_ref.source ||
        !tref_columns_equal(step_from_tref.columns, self_ref.columns) {
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step `From` does not match recursive `self_ref`",
            span,
          ),
        )
      }
  }
  if initial_tref.source == self_ref.source {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` initial relation cannot directly reference the recursive table itself",
        span,
      ),
    )
  }
  let initial_decl = match self.require_table_decl(initial_tref.source, span) {
    Ok(d) => d
    Err(e) => return Err(e)
  }
  for pair in initial_tref.columns {
    let (_, cid) = pair
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for pair in self_ref.columns {
    let (_, cid) = pair
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  for cid in step_select_cids {
    match self.validate_setop_origin_acyclic(cid, span) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  // 2. Fail-fast transform whitelist check across `step[1..<last_idx]`.
  for i in 1..<last_idx {
    match step[i] {
      From(_) =>
        return Err(
          SqlError::new(
            InvalidIr,
            "`loop` step cannot contain a second `From` transform",
            span,
          ),
        )
      Sort(sorts) =>
        if !sorts.is_empty() {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`sort` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              span,
              hint="apply `sort` after `loop`",
            ),
          )
        }
      Take(_) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`take` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            span,
            hint="apply `take` after `loop` or guard recursion with a `filter` condition",
          ),
        )
      Aggregate(_, _) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "`aggregate`/`group` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            span,
            hint="aggregate after `loop` or in a non-recursive helper relation",
          ),
        )
      SetOp(kind, _, _, sspan) =>
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "set operation `\{kind.as_str()}` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
            sspan,
          ),
        )
      Compute(comp) => {
        if comp.is_aggregation {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "aggregate expression inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              comp.span,
            ),
          )
        }
        if comp.window is Some(_) {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "window function inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              comp.span,
            ),
          )
        }
      }
      Join(side, right_tref, _, jspan) => {
        if side == Right || side == Full {
          let side_str = match side {
            Right => "right"
            Full => "full"
            Inner => "inner"
            Left => "left"
          }
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "`\{side_str}` join inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              jspan,
              hint="use `inner` or `left` join so the recursive relation stays on the preserved side",
            ),
          )
        }
        if right_tref.source == self_ref.source {
          return Err(
            SqlError::new(
              UnsupportedFeature,
              "self-join referencing the recursive `loop` relation inside `loop` step is not supported in SQL `WITH RECURSIVE`",
              jspan,
            ),
          )
        }
        match self.require_table_decl(right_tref.source, jspan) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
      }
      Filter(_) | Select(_) => ()
    }
  }
  // 3. Validate open vs closed schema shape strictly from `loop_rel_cols` & `initial_decl.relation.columns`.
  let mut loop_wc : Int32 = 0
  let mut loop_single : Int32 = 0
  for col in loop_rel_cols {
    match col {
      Wildcard => loop_wc += 1
      Single(_) => loop_single += 1
    }
  }
  let mut init_wc : Int32 = 0
  let mut init_single : Int32 = 0
  for col in initial_decl.relation.columns {
    match col {
      Wildcard => init_wc += 1
      Single(_) => init_single += 1
    }
  }
  if loop_rel_cols.is_empty() || initial_decl.relation.columns.is_empty() {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` relation must have at least one column",
        span,
      ),
    )
  }
  let is_closed = loop_wc == 0 &&
    loop_single >= 1 &&
    init_wc == 0 &&
    init_single == loop_single
  let is_open = loop_wc == 1 &&
    loop_single == 0 &&
    init_wc == 1 &&
    init_single == 0
  if !is_closed && !is_open {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "recursive `loop` requires either closed schemas (`select { ... }`) with matching column counts or a plain single-table wildcard (`*`) without extra derived columns",
        span,
        hint="close the schema before and inside `loop` with an explicit `select { ... }`",
      ),
    )
  }
  if is_open && requires_recursive_column_list(self.dialect) {
    return Err(
      SqlError::new(
        UnsupportedFeature,
        "open-wildcard recursive `loop` is not supported in `\{self.dialect.as_str()}` because it requires an explicit recursive CTE column list",
        span,
        hint="close the schema before and inside `loop` with an explicit `select { ... }`",
      ),
    )
  }
  let k = loop_single
  if is_closed {
    if self_ref.columns.length() != k ||
      initial_tref.columns.length() < k ||
      step_select_cids.length() != k {
      return Err(
        SqlError::new(
          InvalidIr,
          "closed `loop` column counts do not match (`initial`, `self_ref`, and `step` must all have \{k} column(s))",
          span,
        ),
      )
    }
    for idx in 0..<k {
      match (self_ref.columns[idx].0, initial_tref.columns[idx].0) {
        (Single(_), Single(_)) => ()
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "closed `loop` cannot contain wildcard column at position \{idx}",
              span,
            ),
          )
      }
      if self.is_wildcard_cid(step_select_cids[idx]) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "closed `loop` step cannot project a wildcard column",
            span,
            hint="close the `loop` step with an explicit `select { ... }`",
          ),
        )
      }
    }
  } else {
    if self_ref.columns.is_empty() || initial_tref.columns.is_empty() {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` requires wildcard columns on `initial` and `self_ref`",
          span,
        ),
      )
    }
    guard initial_tref.columns[0].0 is Wildcard else {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` initial `TableRef` must begin with `Wildcard`",
          span,
        ),
      )
    }
    guard self_ref.columns[0] is (Wildcard, self_wc_cid) else {
      return Err(
        SqlError::new(
          InvalidIr,
          "open-wildcard `loop` `self_ref` must begin with `Wildcard`",
          span,
        ),
      )
    }
    for idx in 1..<self_ref.columns.length() {
      match self_ref.columns[idx].0 {
        Single(Some(cname)) if !cname.is_empty() => ()
        _ =>
          return Err(
            SqlError::new(
              InvalidIr,
              "open-wildcard `loop` `self_ref` materialized column at index \{idx} must have a non-empty name",
              span,
            ),
          )
      }
    }
    if step_select_cids.length() != 1 || step_select_cids[0] != self_wc_cid {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "open-wildcard `loop` step cannot add, drop, or replace columns without an explicit `select { ... }`",
          span,
          hint="close the schema before and inside `loop` with an explicit `select { ... }`",
        ),
      )
    }
  }
  // 4. Plan / materialize the base (`initial`) arm, emitting any needed precursor CTE(s) first.
  let (base_select_raw, base_pos_cols, base_unmat_ss) = match
    self.plan_loop_base(initial_decl, is_open, k, span) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // 5. Pre-materialize every `Join` right-hand table inside `step` (strictly BEFORE `rec_cte`).
  let pre_mat_joins : Map[Int32, PreMatLoopJoin] = Map([])
  for i in 1..<last_idx {
    match step[i] {
      Join(_, right_tref, _, jspan) => {
        let right_decl = match
          self.require_table_decl(right_tref.source, jspan) {
          Ok(d) => d
          Err(e) => return Err(e)
        }
        match right_decl.relation.kind {
          ExternRef(parts) =>
            pre_mat_joins.set(i, Extern(parts, right_decl.relation.span))
          Literal(_, _) | SString(_) | Pipeline(_) | Loop(_, _, _) => {
            if right_decl.relation.kind is Loop(_, _, _) {
              for pair in right_tref.columns {
                let (_, cid) = pair
                match self.validate_setop_origin_acyclic(cid, jspan) {
                  Ok(_) => ()
                  Err(e) => return Err(e)
                }
              }
            }
            if self.table_decl_has_trailing_untaken_sort(right_decl) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "right-hand table of `join` inside `loop` has an unconsumed trailing `sort` without `take`",
                  jspan,
                  hint="pair `sort` with `take` inside the joined table or apply `sort` after `loop`",
                ),
              )
            }
            let right_has_wc_and_singles = table_decl_has_wildcard_and_singles(
              right_decl,
            )
            if right_has_wc_and_singles &&
              self.table_decl_has_window(right_decl) {
              return Err(
                SqlError::new(
                  UnsupportedFeature,
                  "right-hand table of `join` inside `loop` exposes wildcard plus window columns on an unknown-schema table",
                  jspan,
                  hint="close the joined table with an explicit `select { ... }`",
                ),
              )
            }
            // `step` never selects a joined right-hand table's `*`, so force-alias extra singles
            // whenever the right-hand table mixes wildcard and derived columns (preventing shadowing).
            let mat = match
              self.materialize_table_decl(
                right_decl, right_has_wc_and_singles, jspan,
              ) {
              Ok(m) => m
              Err(e) => return Err(e)
            }
            let mut join_cte_name = mat.cte_name
            if self.dialect == Sqlite && mat.unmat_sstring != NoUnmatSString {
              // Pin branch-local `AS MATERIALIZED` barrier before `rec_cte` so volatile
              // UDFs or coroutines in the joined helper execute once across all iterations.
              let q_orig = match self.quote_ident(mat.cte_name, jspan) {
                Ok(q) => q
                Err(e) => return Err(e)
              }
              let r_mat_cte = match self.alloc_cte_name(jspan) {
                Ok(n) => n
                Err(e) => return Err(e)
              }
              match
                self.push_cte(
                  r_mat_cte,
                  Select({
                    distinct_on: [],
                    items: [Wildcard],
                    from: Some(q_orig),
                    joins: [],
                    wheres: [],
                    group_by: [],
                    havings: [],
                    qualifies: [],
                    order_by: [],
                    pagination: NoPagination,
                  }),
                  true,
                  jspan,
                ) {
                Ok(_) => ()
                Err(e) => return Err(e)
              }
              join_cte_name = r_mat_cte
            }
            pre_mat_joins.set(i, Cte(join_cte_name, mat, right_decl))
          }
        }
      }
      _ => ()
    }
  }
  // 6. Allocate the recursive CTE name (enforcing exact `max_cte_count` now that all precursor
  //    and helper CTEs have been pushed) and plan the single-layer recursive `step` arm.
  let rec_cte_name = match self.alloc_cte_name(span) {
    Ok(n) => n
    Err(e) => return Err(e)
  }
  let q_rec_cte = match self.quote_ident(rec_cte_name, span) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  let (base_select_final, step_select_final, out_pos_cols, step_has_unmat_ss) = match
    self.plan_loop_step(
      rec_cte_name, q_rec_cte, self_ref, step, step_select_cids, base_select_raw,
      base_pos_cols, pre_mat_joins, is_open, k, span,
    ) {
    Ok(q) => q
    Err(e) => return Err(e)
  }
  self.has_recursive_cte = true
  let rec_col_aliases : Array[String]? = if !is_open &&
    recommends_recursive_column_list(self.dialect) {
    let cols : Array[String] = []
    for idx in 0..<out_pos_cols.length() {
      match out_pos_cols[idx] {
        Some(pcol) =>
          match self.quote_ident(pcol.phys_name, span) {
            Ok(q) => cols.push(q)
            Err(e) => return Err(e)
          }
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical column name for recursive CTE column \{idx}",
              span,
            ),
          )
      }
    }
    Some(cols)
  } else {
    None
  }
  match
    self.push_cte(
      rec_cte_name,
      Compound(
        base_select_final,
        [(UnionAll, step_select_final)],
        [],
        NoPagination,
      ),
      false,
      span,
      column_aliases=rec_col_aliases,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  // SQLite executes a recursive CTE as a coroutine: single scans never flatten/duplicate
  // volatile expressions, while outer `JOIN`s / set-ops restart it per outer row unless
  // pinned branch-locally with `AS MATERIALIZED` (`CoroutineUnmatSString`).
  let rec_unmat_ss : UnmatSStringKind = if base_unmat_ss != NoUnmatSString ||
    step_has_unmat_ss {
    CoroutineUnmatSString
  } else {
    NoUnmatSString
  }
  Ok({
    cte_name: rec_cte_name,
    pos_cols: out_pos_cols,
    unmat_sstring: rec_unmat_ss,
    wildcard_has_extra_cols: false,
  })
}

///|
/// Plan the base (`initial`) arm of a recursive `loop` CTE, inlining 1-row `Literal`,
/// `ExternRef`, and simple anonymous `Pipeline` bases directly, or emitting cached precursor
/// CTE(s) for named `let`s, multi-row `Literal`, `SString`, chained `Loop`, or pipelines
/// requiring `LIMIT`/`ORDER BY`/`Compound`/`AS MATERIALIZED` isolation.
/// Because PRQL `loop` clears sort order (consistent with `append`'s left input), base
/// pipelines pass `allow_drop_trailing_sort=true` so `sort | take N | derive/select | loop`
/// and `sort | window | loop` (including reused named `let`s via `materialized_drop_sort`)
/// materialize cleanly without losing cache sharing.
fn Planner::plan_loop_base(
  self : Planner,
  initial_decl : @rq.TableDecl,
  is_open : Bool,
  k : Int32,
  span : @syntax.Span,
) -> Result[(SqlSelect, Array[CtePosCol?], UnmatSStringKind), SqlError] {
  match initial_decl.relation.kind {
    ExternRef(parts) => {
      let q_path = match
        self.quote_table_path(parts, initial_decl.relation.span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let path_key = extern_table_path_key(parts)
      if is_open {
        return Ok(
          (
            {
              distinct_on: [],
              items: [Wildcard],
              from: Some(q_path),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            [None],
            NoUnmatSString,
          ),
        )
      }
      let reserved = self.collect_reserved_internal_names()
      let used_names : Map[String, Bool] = Map([])
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      for idx in 0..<k {
        match initial_decl.relation.columns[idx] {
          Single(Some(cname)) if !cname.is_empty() => {
            let q_src = match
              self.quote_ident(cname, initial_decl.relation.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let phys_name = if !used_names.contains(ascii_to_lower(cname)) {
              used_names.set(ascii_to_lower(cname), true)
              cname
            } else {
              self.alloc_internal_col_name(used_names, reserved)
            }
            let q_out = match
              self.quote_ident(phys_name, initial_decl.relation.span) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            if phys_name == cname {
              items.push(Expr(q_src, None))
            } else {
              items.push(Expr(q_src, Some(q_out)))
            }
            pos_cols.push(
              Some({
                phys_name,
                projected_with_wildcard_same_name: false,
                lost_affinity: false,
                affinity_prov: ExternCol(path_key, ascii_to_lower(cname)),
                collation_prov: HasCollation,
              }),
            )
          }
          _ =>
            return Err(
              SqlError::new(
                InvalidIr,
                "closed external `loop` base column must have a non-empty name",
                initial_decl.relation.span,
              ),
            )
        }
      }
      Ok(
        (
          {
            distinct_on: [],
            items,
            from: Some(q_path),
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          },
          pos_cols,
          NoUnmatSString,
        ),
      )
    }
    Literal(col_names, rows) if !is_open && rows.length() == 1 => {
      if col_names.length() != k || rows[0].length() != k {
        return Err(
          SqlError::new(
            InvalidIr,
            "inline literal `loop` base row/column count does not match expected \{k} column(s)",
            initial_decl.relation.span,
          ),
        )
      }
      let reserved = self.collect_reserved_internal_names()
      let used_names : Map[String, Bool] = Map([])
      let empty_ctx : ExprRenderCtx = {
        query: self.query,
        dialect: self.dialect,
        policy: self.policy,
        bindings: Map([]),
        qualify_source_cols: false,
        allow_aggregates: false,
        allow_windows: false,
        order_by_aliases: None,
        order_by_has_wildcard: false,
        expanding_cids: [],
        known_float_cids: self.known_float_cids,
        sstring_source_cids: self.sstring_source_cids,
        non_numeric_cids: self.non_numeric_cids,
        case_depth: 0,
        context: Scalar,
        validate_only: false,
        budget: self.budget,
      }
      let items : Array[SqlSelectItem] = []
      let pos_cols : Array[CtePosCol?] = []
      let mut any_sstring = false
      for idx in 0..<k {
        let cname = col_names[idx]
        let phys_name = if !cname.is_empty() &&
          !used_names.contains(ascii_to_lower(cname)) {
          used_names.set(ascii_to_lower(cname), true)
          cname
        } else {
          self.alloc_internal_col_name(used_names, reserved)
        }
        let q_out = match
          self.quote_ident(phys_name, initial_decl.relation.span) {
          Ok(q) => q
          Err(e) => return Err(e)
        }
        let rendered = match render_expr(rows[0][idx], empty_ctx) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        items.push(Expr(rendered.sql, Some(q_out)))
        let (aff, coll, col_has_ss, _) = literal_col_info(rows, idx)
        if col_has_ss {
          any_sstring = true
        }
        pos_cols.push(
          Some({
            phys_name,
            projected_with_wildcard_same_name: false,
            lost_affinity: false,
            affinity_prov: aff,
            collation_prov: coll,
          }),
        )
      }
      Ok(
        (
          {
            distinct_on: [],
            items,
            from: if self.dialect == Oracle {
              Some("DUAL")
            } else {
              None
            },
            joins: [],
            wheres: [],
            group_by: [],
            havings: [],
            qualifies: [],
            order_by: [],
            pagination: NoPagination,
          },
          pos_cols,
          if any_sstring {
            FlattenableUnmatSString
          } else {
            NoUnmatSString
          },
        ),
      )
    }
    Pipeline(inner_trs) if initial_decl.name is None => {
      if self.active_table_decls.contains(initial_decl.id) {
        return Err(
          SqlError::new(
            InvalidIr,
            "cyclic table declaration dependency detected for table id \{initial_decl.id}",
            span,
          ),
        )
      }
      self.active_table_decls.push(initial_decl.id)
      let plan_res = self.plan_pipeline(
        inner_trs,
        initial_decl.relation.span,
        true,
        false,
        allow_drop_trailing_sort=true,
      )
      let _ = self.active_table_decls.pop()
      let (b_body, b_pcols, b_needs_mat, b_unmat_ss, b_wc_has_extra) = match
        plan_res {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      if is_open && b_wc_has_extra {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `loop` cannot use an initial branch whose CTE projects extra hidden columns alongside `*`",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
      if !is_open {
        if b_pcols.length() != k {
          return Err(
            SqlError::new(
              InvalidIr,
              "`loop` initial pipeline returned \{b_pcols.length()} column(s), expected \{k}",
              span,
            ),
          )
        }
        for idx in 0..<k {
          if b_pcols[idx] is None {
            return Err(
              SqlError::new(
                InvalidIr,
                "missing physical CTE column name for `loop` initial column \{idx}",
                span,
              ),
            )
          }
        }
      }
      match b_body {
        Select(bsel) if bsel.pagination is NoPagination &&
          bsel.order_by.is_empty() &&
          bsel.distinct_on.is_empty() &&
          bsel.qualifies.is_empty() &&
          !b_needs_mat &&
          (if is_open {
            bsel.items.length() == 1
          } else {
            bsel.items.length() == k
          }) => Ok((bsel, if is_open { [None] } else { b_pcols }, b_unmat_ss))
        _ => {
          let init_cte_name = match self.alloc_cte_name(span) {
            Ok(n) => n
            Err(e) => return Err(e)
          }
          let q_init_cte = match self.quote_ident(init_cte_name, span) {
            Ok(q) => q
            Err(e) => return Err(e)
          }
          match self.push_cte(init_cte_name, b_body, b_needs_mat, span) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          let items : Array[SqlSelectItem] = []
          if is_open {
            items.push(Wildcard)
          } else {
            for idx in 0..<k {
              match b_pcols[idx] {
                Some(pcol) => {
                  let q_p = match self.quote_ident(pcol.phys_name, span) {
                    Ok(q) => q
                    Err(e) => return Err(e)
                  }
                  items.push(Expr(q_p, None))
                }
                None =>
                  return Err(
                    SqlError::new(
                      InvalidIr,
                      "missing physical CTE column name for `loop` initial column \{idx}",
                      span,
                    ),
                  )
              }
            }
          }
          let eff_unmat_ss : UnmatSStringKind = if b_needs_mat {
            NoUnmatSString
          } else {
            b_unmat_ss
          }
          Ok(
            (
              {
                distinct_on: [],
                items,
                from: Some(q_init_cte),
                joins: [],
                wheres: [],
                group_by: [],
                havings: [],
                qualifies: [],
                order_by: [],
                pagination: NoPagination,
              },
              if is_open {
                [None]
              } else {
                b_pcols
              },
              eff_unmat_ss,
            ),
          )
        }
      }
    }
    _ => {
      let mat = match
        self.materialize_table_decl(
          initial_decl,
          false,
          span,
          allow_drop_trailing_sort=true,
        ) {
        Ok(m) => m
        Err(e) => return Err(e)
      }
      if is_open && mat.wildcard_has_extra_cols {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "open-wildcard `loop` cannot use an initial branch whose CTE projects extra hidden columns alongside `*`",
            span,
            hint="close the schema with an explicit `select { ... }`",
          ),
        )
      }
      let q_init_cte = match self.quote_ident(mat.cte_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      let items : Array[SqlSelectItem] = []
      if is_open {
        items.push(Wildcard)
        Ok(
          (
            {
              distinct_on: [],
              items,
              from: Some(q_init_cte),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            [None],
            mat.unmat_sstring,
          ),
        )
      } else {
        if mat.pos_cols.length() != k {
          return Err(
            SqlError::new(
              InvalidIr,
              "`loop` initial table returned \{mat.pos_cols.length()} column(s), expected \{k}",
              span,
            ),
          )
        }
        for idx in 0..<k {
          match mat.pos_cols[idx] {
            Some(pcol) => {
              let q_p = match self.quote_ident(pcol.phys_name, span) {
                Ok(q) => q
                Err(e) => return Err(e)
              }
              items.push(Expr(q_p, None))
            }
            None =>
              return Err(
                SqlError::new(
                  InvalidIr,
                  "missing physical CTE column name for `loop` initial column \{idx}",
                  span,
                ),
              )
          }
        }
        Ok(
          (
            {
              distinct_on: [],
              items,
              from: Some(q_init_cte),
              joins: [],
              wheres: [],
              group_by: [],
              havings: [],
              qualifies: [],
              order_by: [],
              pagination: NoPagination,
            },
            mat.pos_cols,
            mat.unmat_sstring,
          ),
        )
      }
    }
  }
}

///|
/// Plan the single-layer recursive `step` arm of a `WITH RECURSIVE` CTE, enforcing:
/// - flat `Compute` inlining (with immediate `validate_only` validation),
/// - `Inner`/`Left` `Join` attachment against pre-materialized helpers,
/// - intermediate `Select` visibility tracking without breaking compute expansion,
/// - `SString` pre-join / multi-ref guards (B5),
/// - SQLite column affinity fixed-point (`+(...)` wrapping on both arms + `step`-internal
///   and downstream `lost_affinity` checks),
/// - `step` unmaterialized `SString` detection including `JOIN ON` predicates (N1).
fn Planner::plan_loop_step(
  self : Planner,
  rec_cte_name : String,
  q_rec_cte : String,
  self_ref : @rq.TableRef,
  step : Array[@rq.Transform],
  step_select_cids : Array[Int32],
  base_select_raw : SqlSelect,
  base_pos_cols : Array[CtePosCol?],
  pre_mat_joins : Map[Int32, PreMatLoopJoin],
  is_open : Bool,
  k : Int32,
  span : @syntax.Span,
) -> Result[(SqlSelect, SqlSelect, Array[CtePosCol?], Bool), SqlError] {
  let source_cols : Map[Int32, SourceColInfo] = Map([])
  let wildcard_cids : Map[Int32, Int32] = Map([])
  let active_tref_quals : Map[Int32, String] = Map([])
  if is_open {
    let (_, self_wc_cid) = self_ref.columns[0]
    wildcard_cids.set(self_wc_cid, self_ref.id)
    active_tref_quals.set(self_ref.id, q_rec_cte)
    for idx in 1..<self_ref.columns.length() {
      match self_ref.columns[idx] {
        (Single(Some(cname)), scid) if !cname.is_empty() =>
          source_cols.set(scid, {
            phys_name: cname,
            table_qualifier: q_rec_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: Some(self_ref.id),
            lost_affinity: false,
            affinity_prov: Unknown,
            collation_prov: HasCollation,
          })
        _ => ()
      }
    }
  } else {
    for idx in 0..<k {
      let (_, scid) = self_ref.columns[idx]
      match base_pos_cols[idx] {
        Some(pcol) =>
          source_cols.set(scid, {
            phys_name: pcol.phys_name,
            table_qualifier: q_rec_cte,
            skip_when_wildcard_selected: false,
            owner_tref_id: Some(self_ref.id),
            lost_affinity: pcol.lost_affinity,
            affinity_prov: pcol.affinity_prov,
            collation_prov: HasCollation,
          })
        None =>
          return Err(
            SqlError::new(
              InvalidIr,
              "missing physical column name for `loop` base column \{idx}",
              span,
            ),
          )
      }
    }
  }
  // Keep `unmat_sstring_source = NoUnmatSString` so `render_stage_select` never attempts to
  // emit an intermediate `AS MATERIALIZED` barrier referencing the not-yet-defined `rec_cte`.
  let step_stage = StageState::new_from_cte(
    rec_cte_name,
    q_rec_cte,
    source_cols,
    active_tref_quals,
    Map([]),
    Map([]),
    wildcard_cids,
    Map([]),
    [],
    unmat_sstring_source=NoUnmatSString,
  )
  let last_idx = step.length() - 1
  let mut visible_cids : Map[Int32, Bool]? = None
  let mut visible_wc_trefs : Map[Int32, Bool]? = None
  let mut saw_join = false
  let ss_computes_so_far : Map[Int32, Bool] = Map([])
  let pre_join_ss_computes : Map[Int32, Bool] = Map([])
  let join_cond_exprs : Array[@rq.Expr] = []
  let step_compute_order : Array[Int32] = []
  for i in 1..<last_idx {
    match step[i] {
      Compute(comp) => {
        match
          self.check_loop_step_expr_visible(
            step_stage,
            comp.expr,
            visible_cids,
            visible_wc_trefs,
            comp.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let comp_cids : Array[Int32] = []
        collect_expr_cids(comp.expr, comp_cids, Map([]))
        let vctx = {
          ..self.build_stage_expr_ctx(
            step_stage,
            comp_cids,
            None,
            false,
            true,
            false,
            false,
          ),
          validate_only: true,
        }
        match render_expr(comp.expr, vctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        step_stage.stage_computes.set(comp.id, comp)
        step_compute_order.push(comp.id)
        match visible_cids {
          Some(vcids) => vcids.set(comp.id, true)
          None => ()
        }
        if expr_contains_sstring(comp.expr, step_stage.stage_computes, [comp.id]) {
          ss_computes_so_far.set(comp.id, true)
        }
      }
      Filter(pred) => {
        match
          self.check_loop_step_expr_visible(
            step_stage,
            pred,
            visible_cids,
            visible_wc_trefs,
            pred.span,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let pred_cids : Array[Int32] = []
        collect_expr_cids(pred, pred_cids, Map([]))
        let vctx = {
          ..self.build_stage_expr_ctx(
            step_stage,
            pred_cids,
            None,
            false,
            true,
            false,
            false,
            context=Predicate,
          ),
          validate_only: true,
        }
        match render_expr(pred, vctx) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        step_stage.wheres.push(pred)
      }
      Join(side, right_tref, cond, jspan) => {
        saw_join = true
        for p in step_stage.wheres {
          if expr_contains_sstring(p, step_stage.stage_computes, []) {
            return Err(
              SqlError::new(
                UnsupportedFeature,
                "filter containing an s-string before `join` inside `loop` step is not supported in SQL `WITH RECURSIVE`",
                p.span,
                hint="move s-string filters after the join or avoid volatile s-strings before joins in `loop`",
              ),
            )
          }
        }
        for cid, _ in ss_computes_so_far {
          pre_join_ss_computes.set(cid, true)
        }
        let table_sql : String = match pre_mat_joins.get(i) {
          Some(Extern(parts, rspan)) => {
            let q_path = match self.quote_table_path(parts, rspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let path_key = extern_table_path_key(parts)
            let last_seg = parts[parts.length() - 1]
            let preferred_raw = match right_tref.name {
              Some(n) if !n.is_empty() => n
              _ => last_seg
            }
            let (raw_alias, q_alias) = match
              alloc_stage_alias(
                step_stage.used_stage_aliases,
                preferred_raw,
                self.dialect,
                rspan,
              ) {
              Ok(pair) => pair
              Err(e) => return Err(e)
            }
            let tsql = if parts.length() == 1 && raw_alias == last_seg {
              q_path
            } else {
              format_table_alias(q_path, q_alias, self.dialect)
            }
            step_stage.active_tref_quals.set(right_tref.id, q_alias)
            for pair in right_tref.columns {
              match pair {
                (Wildcard, wc_cid) =>
                  step_stage.wildcard_cids.set(wc_cid, right_tref.id)
                (Single(Some(col_name)), cid) =>
                  step_stage.source_cols.set(cid, {
                    phys_name: col_name,
                    table_qualifier: q_alias,
                    skip_when_wildcard_selected: false,
                    owner_tref_id: Some(right_tref.id),
                    lost_affinity: false,
                    affinity_prov: ExternCol(path_key, ascii_to_lower(col_name)),
                    collation_prov: HasCollation,
                  })
                (Single(None), _) =>
                  return Err(
                    SqlError::new(
                      InvalidIdentifier,
                      "external joined table column cannot have an empty/anonymous name",
                      jspan,
                    ),
                  )
              }
            }
            tsql
          }
          Some(Cte(join_cte_name, mat, right_decl)) => {
            let q_cte = match self.quote_ident(join_cte_name, jspan) {
              Ok(q) => q
              Err(e) => return Err(e)
            }
            let preferred_raw = match right_tref.name {
              Some(n) if !n.is_empty() => n
              _ => join_cte_name
            }
            let (raw_alias, q_alias) = match
              alloc_stage_alias(
                step_stage.used_stage_aliases,
                preferred_raw,
                self.dialect,
                jspan,
              ) {
              Ok(pair) => pair
              Err(e) => return Err(e)
            }
            let tsql = if raw_alias == join_cte_name {
              q_cte
            } else {
              format_table_alias(q_cte, q_alias, self.dialect)
            }
            let mut has_wildcard = false
            for rel_col in right_decl.relation.columns {
              match rel_col {
                Wildcard => has_wildcard = true
                Single(_) => ()
              }
            }
            if has_wildcard {
              step_stage.active_tref_quals.set(right_tref.id, q_alias)
            }
            let pos_count = mat.pos_cols.length()
            for col_i in 0..<right_tref.columns.length() {
              let (rel_col, cid) = right_tref.columns[col_i]
              if col_i < pos_count {
                match (rel_col, mat.pos_cols[col_i]) {
                  (Wildcard, _) =>
                    step_stage.wildcard_cids.set(cid, right_tref.id)
                  (Single(_), Some(pcol)) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: pcol.phys_name,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: pcol.projected_with_wildcard_same_name,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: pcol.lost_affinity,
                      affinity_prov: pcol.affinity_prov,
                      collation_prov: pcol.collation_prov,
                    })
                  (Single(Some(cname)), None) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: cname,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: false,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: false,
                      affinity_prov: Unknown,
                      collation_prov: HasCollation,
                    })
                  (Single(None), None) =>
                    return Err(
                      SqlError::new(
                        InvalidIr,
                        "anonymous joined CTE column at position \{col_i} has no mapped physical column name",
                        jspan,
                      ),
                    )
                }
              } else {
                match rel_col {
                  Wildcard => step_stage.wildcard_cids.set(cid, right_tref.id)
                  Single(Some(cname)) =>
                    step_stage.source_cols.set(cid, {
                      phys_name: cname,
                      table_qualifier: q_alias,
                      skip_when_wildcard_selected: false,
                      owner_tref_id: Some(right_tref.id),
                      lost_affinity: false,
                      affinity_prov: self.decl_wildcard_col_affinity(
                        right_decl, cname,
                      ),
                      collation_prov: HasCollation,
                    })
                  Single(None) =>
                    return Err(
                      SqlError::new(
                        InvalidIdentifier,
                        "wildcard-materialized joined column cannot have an empty name",
                        jspan,
                      ),
                    )
                }
              }
            }
            tsql
          }
          None =>
            return Err(
              SqlError::new(
                InvalidIr,
                "internal error: missing pre-materialized join at step index \{i}",
                jspan,
              ),
            )
        }
        match visible_cids {
          Some(vcids) =>
            for pair in right_tref.columns {
              let (rc, rcid) = pair
              vcids.set(rcid, true)
              if rc == Wildcard {
                match visible_wc_trefs {
                  Some(vwc) => vwc.set(right_tref.id, true)
                  None => ()
                }
              }
            }
          None => ()
        }
        match
          self.check_loop_step_expr_visible(
            step_stage, cond, visible_cids, visible_wc_trefs, jspan,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        match
          self.check_clickhouse_outer_join_cond(
            step_stage,
            side,
            right_tref.id,
            cond,
          ) {
          Ok(_) => ()
          Err(e) => return Err(e)
        }
        let cond_cids : Array[Int32] = []
        collect_expr_cids(cond, cond_cids, Map([]))
        let cond_ctx = self.build_stage_expr_ctx(
          step_stage,
          cond_cids,
          None,
          false,
          true,
          false,
          false,
          context=Predicate,
        )
        let cond_rendered = match render_expr(cond, cond_ctx) {
          Ok(r) => r
          Err(e) => return Err(e)
        }
        step_stage.joins.push({
          side,
          is_cross: false,
          table_sql,
          on_sql: cond_rendered.sql,
        })
        join_cond_exprs.push(cond)
      }
      Select(mid_cids) => {
        let new_vcids : Map[Int32, Bool] = Map([])
        let new_vwc : Map[Int32, Bool] = Map([])
        for cid in mid_cids {
          match
            self.check_loop_step_cid_visible(
              step_stage, cid, visible_cids, visible_wc_trefs, span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
          if self.is_wildcard_cid(cid) {
            match self.resolve_wildcard_tref_id(step_stage, cid) {
              Some(tid) => {
                new_vwc.set(tid, true)
                new_vcids.set(cid, true)
              }
              None =>
                return Err(
                  SqlError::new(
                    InvalidIr,
                    "wildcard cid \{cid} is not in scope in intermediate `Select` of `loop` step",
                    span,
                  ),
                )
            }
          } else {
            let in_scope = step_stage.source_cols.contains(cid) ||
              step_stage.stage_computes.contains(cid) ||
              self.lookup_stage_source_col(step_stage, cid) is Some(_)
            if !in_scope {
              return Err(
                SqlError::new(
                  InvalidIr,
                  "column id \{cid} is not in scope in intermediate `Select` of `loop` step",
                  span,
                ),
              )
            }
            new_vcids.set(cid, true)
          }
        }
        visible_cids = Some(new_vcids)
        visible_wc_trefs = Some(new_vwc)
      }
      _ => ()
    }
  }
  for cid in step_select_cids {
    match
      self.check_loop_step_cid_visible(
        step_stage, cid, visible_cids, visible_wc_trefs, span,
      ) {
      Ok(_) => ()
      Err(e) => return Err(e)
    }
  }
  // Enforce B5: reject any pre-join `SString` compute referenced across the join boundary,
  // and reject any `SString` compute whose dialect-weighted use count across `Select` +
  // `WHERE` + `JOIN ON` is >= 2.
  if saw_join && !pre_join_ss_computes.is_empty() {
    for cond in join_cond_exprs {
      if expr_uses_any_cid_transitively(
          step_stage,
          cond,
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be referenced in the join condition",
            cond.span,
          ),
        )
      }
    }
    for pred in step_stage.wheres {
      if expr_uses_any_cid_transitively(
          step_stage,
          pred,
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be referenced across the join",
            pred.span,
          ),
        )
      }
    }
    for cid in step_select_cids {
      if expr_uses_any_cid_transitively(
          step_stage,
          { kind: ColumnRef(cid), span, },
          pre_join_ss_computes,
          Map([]),
        ) {
        return Err(
          SqlError::new(
            UnsupportedFeature,
            "computed column containing an s-string defined before `join` inside `loop` step cannot be projected across the join",
            span,
            hint="derive s-string columns after `join` inside `loop`",
          ),
        )
      }
    }
  }
  let compute_uses : Map[Int32, Int32] = Map([])
  let compute_roots : Map[Int32, Int32] = Map([])
  for cid in step_select_cids {
    compute_roots.set(cid, sat_add_pos(compute_roots.get(cid).unwrap_or(0), 1))
  }
  for pred in step_stage.wheres {
    let ec : Map[Int32, Int32] = Map([])
    count_expr_cid_refs_in_pred(pred, self.dialect, ec)
    for rcid, mult in ec {
      compute_roots.set(
        rcid,
        sat_add_pos(compute_roots.get(rcid).unwrap_or(0), mult),
      )
    }
  }
  for cond in join_cond_exprs {
    let ec : Map[Int32, Int32] = Map([])
    count_expr_cid_refs_in_pred(cond, self.dialect, ec)
    for rcid, mult in ec {
      compute_roots.set(
        rcid,
        sat_add_pos(compute_roots.get(rcid).unwrap_or(0), mult),
      )
    }
  }
  match
    count_stage_compute_uses_batch(
      step_stage,
      self.dialect,
      compute_roots,
      compute_uses,
      span,
    ) {
    Ok(_) => ()
    Err(e) => return Err(e)
  }
  for cid, cnt in compute_uses {
    if cnt >= 2 && stage_cid_uses_sstring_compute(step_stage, cid) {
      return Err(
        SqlError::new(
          UnsupportedFeature,
          "computed column containing an s-string cannot be referenced multiple times inside a `loop` step",
          span,
          hint="avoid reusing volatile s-string derived columns multiple times inside `loop`",
        ),
      )
    }
  }
  // SQLite affinity fixed-point over closed `loop` columns + `step`-internal `lost_affinity` checks.
  let need_plus : Array[Bool] = []
  let eff_aff : Array[SqliteAffinityProv] = []
  let eff_lost : Array[Bool] = []
  if !is_open {
    for idx in 0..<k {
      need_plus.push(false)
      match base_pos_cols[idx] {
        Some(pcol) => {
          eff_aff.push(pcol.affinity_prov)
          eff_lost.push(pcol.lost_affinity)
        }
        None => {
          eff_aff.push(Unknown)
          eff_lost.push(false)
        }
      }
    }
    if self.dialect == Sqlite {
      let max_rounds = k + 2
      for _ in 0..<max_rounds {
        for idx in 0..<k {
          let (_, scid) = self_ref.columns[idx]
          match step_stage.source_cols.get(scid) {
            Some(info) =>
              step_stage.source_cols.set(scid, {
                ..info,
                affinity_prov: eff_aff[idx],
                lost_affinity: eff_lost[idx],
              })
            None => ()
          }
        }
        let mut changed = false
        for idx in 0..<k {
          let (s_aff, _, s_lost) = self.stage_col_provenance(
            step_stage,
            step_select_cids[idx],
            span,
          )
          let col_needs_plus = eff_lost[idx] ||
            s_lost ||
            !sqlite_affinities_provably_same(eff_aff[idx], s_aff)
          if col_needs_plus {
            if !need_plus[idx] {
              need_plus[idx] = true
              changed = true
            }
            if !eff_lost[idx] {
              eff_lost[idx] = true
              changed = true
            }
            match eff_aff[idx] {
              Unknown => ()
              _ => {
                eff_aff[idx] = Unknown
                changed = true
              }
            }
          }
        }
        if !changed {
          break
        }
      }
      for idx in 0..<k {
        let (_, scid) = self_ref.columns[idx]
        match step_stage.source_cols.get(scid) {
          Some(info) =>
            step_stage.source_cols.set(scid, {
              ..info,
              affinity_prov: eff_aff[idx],
              lost_affinity: eff_lost[idx],
            })
          None => ()
        }
      }
    }
  }
  // Enforce SQLite `lost_affinity` guards on ALL `step` expressions (both closed AND open-wildcard
  // `loop`s, so an open `loop` joining a `lost_affinity` helper CTE cannot bypass the check).
  if self.dialect == Sqlite {
    for cid in step_compute_order {
      match step_stage.stage_computes.get(cid) {
        Some(comp) =>
          match
            self.check_sqlite_lost_affinity_expr(
              step_stage,
              comp.expr,
              comp.span,
            ) {
            Ok(_) => ()
            Err(e) => return Err(e)
          }
        None => ()
      }
    }
    for pred in step_stage.wheres {
      match self.check_sqlite_lost_affinity_expr(step_stage, pred, pred.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
    for cond in join_cond_exprs {
      match self.check_sqlite_lost_affinity_expr(step_stage, cond, cond.span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
    }
  }
  // Render `step_select` as a single flat SQL `SELECT`.
  let (step_select_raw, _, _) = match
    self.render_stage_select(
      step_stage,
      step_select_cids,
      false,
      false,
      false,
      false,
      None,
      span,
    ) {
    Ok(t) => t
    Err(e) => return Err(e)
  }
  // Detect any unmaterialized `SString` in `step` (including `JOIN ON` predicates, N1).
  let mut step_has_unmat_ss = stage_projects_sstring(
    step_stage, step_select_cids, span,
  )
  if !step_has_unmat_ss {
    for cond in join_cond_exprs {
      if expr_contains_sstring(cond, step_stage.stage_computes, []) {
        step_has_unmat_ss = true
        break
      }
    }
  }
  if is_open {
    return Ok((base_select_raw, step_select_raw, [None], step_has_unmat_ss))
  }
  if base_select_raw.items.length() != k || step_select_raw.items.length() != k {
    return Err(
      SqlError::new(
        InvalidIr,
        "`loop` arm projection length mismatch (expected \{k} column(s))",
        span,
      ),
    )
  }
  let final_base_items : Array[SqlSelectItem] = []
  let final_step_items : Array[SqlSelectItem] = []
  let out_pos_cols : Array[CtePosCol?] = []
  for idx in 0..<k {
    let pcol = match base_pos_cols[idx] {
      Some(p) => p
      None =>
        return Err(
          SqlError::new(
            InvalidIr,
            "missing physical column name for `loop` base column \{idx}",
            span,
          ),
        )
    }
    if need_plus[idx] {
      let q_phys = match self.quote_ident(pcol.phys_name, span) {
        Ok(q) => q
        Err(e) => return Err(e)
      }
      match self.budget.charge_bytes(3, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      match self.budget.charge_bytes(3, span) {
        Ok(_) => ()
        Err(e) => return Err(e)
      }
      final_base_items.push(
        wrap_select_item_unary_plus(base_select_raw.items[idx], Some(q_phys)),
      )
      match step_select_raw.items[idx] {
        Expr(expr_sql, _) =>
          final_step_items.push(Expr("+(" + expr_sql + ")", None))
        other => final_step_items.push(other)
      }
    } else {
      final_base_items.push(base_select_raw.items[idx])
      match step_select_raw.items[idx] {
        Expr(expr_sql, _) => final_step_items.push(Expr(expr_sql, None))
        other => final_step_items.push(other)
      }
    }
    out_pos_cols.push(
      Some({
        phys_name: pcol.phys_name,
        projected_with_wildcard_same_name: false,
        lost_affinity: eff_lost[idx],
        affinity_prov: eff_aff[idx],
        // Every column of a SQLite `WITH RECURSIVE` CTE carries a non-NULL table-like
        // collation (Arm 0's collation if present, otherwise `BINARY`).
        collation_prov: HasCollation,
      }),
    )
  }
  Ok(
    (
      { ..base_select_raw, items: final_base_items, },
      { ..step_select_raw, items: final_step_items, },
      out_pos_cols,
      step_has_unmat_ss,
    ),
  )
}
